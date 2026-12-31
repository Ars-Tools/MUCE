//
//  Realtime.swift
//  MUCE.Auxiliary — Wait-Free Scalar & Triple-Buffer Mailboxes and Re-Entrant Cycle Gate
//

import Darwin.POSIX.pthread
import Synchronization

// MARK: - Wait-Free Scalar Mailbox (`<= 8` Bytes)

/// Wait-free, zero-allocation single-slot atomic mailbox for `BitwiseCopyable` scalars/structs up to 8 bytes
/// (`Float`, `Double`, `Int64`, `UInt64`, `Int32`, `Bool`, small packed parameter structs).
public final class ScalarMailbox<Element: BitwiseCopyable>: Sendable {
    @usableFromInline
    let slot: Atomic<UInt64>

    @inlinable
    @inline(__always)
    static func pack(_ value: Element) -> UInt64 {
        precondition(
            MemoryLayout<Element>.size <= MemoryLayout<UInt64>.size,
            "ScalarMailbox requires MemoryLayout<Element>.size <= 8; use TripleBufferMailbox for larger payloads."
        )
        var raw: UInt64 = 0
        withUnsafeMutableBytes(of: &raw) { dst in
            withUnsafeBytes(of: value) { src in
                dst.copyMemory(from: src)
            }
        }
        return raw
    }

    @inlinable
    @inline(__always)
    static func unpack(_ raw: UInt64) -> Element {
        var copy = raw
        return withUnsafeBytes(of: &copy) { src in
            src.loadUnaligned(as: Element.self)
        }
    }

    @inlinable
    public init(_ initial: Element) {
        self.slot = Atomic(Self.pack(initial))
    }

    @inlinable
    public func write(_ value: Element) {
        slot.store(Self.pack(value), ordering: .releasing)
    }

    @inlinable
    public func read() -> Element {
        Self.unpack(slot.load(ordering: .acquiring))
    }

    @inlinable
    public var value: Element {
        get { read() }
        set { write(newValue) }
    }
}

// MARK: - Wait-Free Triple-Buffer Mailbox (Arbitrary Array / Struct Payloads)

/// Lock-free / wait-free real-time reader mailbox backed by 64-byte cache-line-isolated `Autorelease.Memory`
/// slots (`front`, `middle`, `back` + persistent writer `staging`).
///
/// - **Writers** serialize through an internal `Synchronization.Mutex`, mutate the persistent `staging` mirror
///   (supporting incremental single-element updates as well as full-buffer writes), copy into `back`, and publish
///   to `middle` via an atomic `exchange`.
/// - **Real-time reader** (`acquireLatest()` / `readPointer()`) is **100% wait-free, zero-lock, zero-allocation,
///   and zero-ARC**, holding exclusive read ownership of the active `front` slot until its next `acquireLatest()`.
public final class TripleBufferMailbox<Element: BitwiseCopyable>: @unchecked Sendable {
    @usableFromInline static var dirtyBit: UInt8 { 0x80 }
    @usableFromInline static var indexMask: UInt8 { 0x03 }

    public let count: Int
    @usableFromInline let slotStrideBytes: Int
    @usableFromInline let payloadBytes: Int
    @usableFromInline let storage: Autorelease.Memory
    @usableFromInline let middleState: Atomic<UInt8>
    @usableFromInline let readerFront: Atomic<UInt8>
    private let writerBack: Mutex<UInt8>

    public init(count: Int) {
        let safeCount = Swift.max(0, count)
        let rawBytes = Swift.max(1, safeCount * MemoryLayout<Element>.stride)
        let strideBytes = (rawBytes + 63) & ~63
        self.count = safeCount
        self.slotStrideBytes = strideBytes
        self.payloadBytes = safeCount * MemoryLayout<Element>.stride
        // 4 cache-line-isolated slots: 0 (initial front), 1 (initial middle), 2 (initial back), 3 (writer staging)
        self.storage = Autorelease.Memory(byteCount: strideBytes * 4, alignment: 64, zeroed: true)
        self.readerFront = Atomic<UInt8>(0)
        self.middleState = Atomic<UInt8>(1)
        self.writerBack = Mutex<UInt8>(2)
    }

    public convenience init(repeating initial: Element, count: Int) {
        self.init(count: count)
        guard self.count > 0 else { return }
        for slotIdx in 0..<4 {
            mutableSlotPointer(UInt8(slotIdx)).initialize(repeating: initial, count: self.count)
        }
    }

    public convenience init(_ initialValues: some Collection<Element>) {
        self.init(count: initialValues.count)
        guard self.count > 0 else { return }
        for slotIdx in 0..<4 {
            let buf = UnsafeMutableBufferPointer(start: mutableSlotPointer(UInt8(slotIdx)), count: self.count)
            _ = buf.initialize(fromContentsOf: initialValues)
        }
    }

    @usableFromInline
    @inline(__always)
    func slotPointer(_ slotIndex: UInt8) -> UnsafePointer<Element> {
        UnsafePointer(
            storage.start
                .advanced(by: Int(slotIndex) * slotStrideBytes)
                .assumingMemoryBound(to: Element.self)
        )
    }

    @usableFromInline
    @inline(__always)
    func mutableSlotPointer(_ slotIndex: UInt8) -> UnsafeMutablePointer<Element> {
        storage.start
            .advanced(by: Int(slotIndex) * slotStrideBytes)
            .assumingMemoryBound(to: Element.self)
    }

    /// Mutate the persistent writer staging buffer in place and publish a coherent snapshot to the RT reader.
    public func write(_ body: (UnsafeMutableBufferPointer<Element>) -> Void) {
        writerBack.withLock { backIdx in
            let stagingPtr = mutableSlotPointer(3)
            body(UnsafeMutableBufferPointer(start: stagingPtr, count: count))
            if payloadBytes > 0 {
                let backPtr = mutableSlotPointer(backIdx)
                UnsafeMutableRawPointer(backPtr).copyMemory(
                    from: UnsafeRawPointer(stagingPtr),
                    byteCount: payloadBytes
                )
            }
            let prevMiddle = middleState.exchange(
                backIdx | Self.dirtyBit,
                ordering: .acquiringAndReleasing
            )
            backIdx = prevMiddle & Self.indexMask
        }
    }

    /// Copy up to `min(count, values.count)` elements into the mailbox and publish atomically.
    public func write(_ values: UnsafeBufferPointer<Element>) {
        let copyCount = Swift.min(count, values.count)
        guard copyCount > 0, let srcBase = values.baseAddress else {
            write { _ in }
            return
        }
        write { staging in
            guard let dstBase = staging.baseAddress else { return }
            UnsafeMutableRawPointer(dstBase).copyMemory(
                from: UnsafeRawPointer(srcBase),
                byteCount: copyCount * MemoryLayout<Element>.stride
            )
        }
    }

    /// Copy elements from an `Array<Element>` into the mailbox and publish atomically.
    public func write(_ values: [Element]) {
        values.withUnsafeBufferPointer { write($0) }
    }

    /// Update a single element in place while preserving all other previously published elements.
    public func writeElement(at index: Int, _ value: Element) {
        precondition((0..<count).contains(index))
        write { staging in
            staging[index] = value
        }
    }

    /// Wait-free RT reader entry point: rotates `middle` into `front` if a newer snapshot was published,
    /// returning the immutable `front` pointer and whether an update occurred since the last `acquireLatest()`.
    @inlinable
    public func acquireLatest() -> (pointer: UnsafePointer<Element>, updated: Bool) {
        let currentFront = readerFront.load(ordering: .relaxed)
        let observed = middleState.load(ordering: .acquiring)
        guard (observed & Self.dirtyBit) != 0 else {
            return (slotPointer(currentFront), false)
        }
        let swapped = middleState.exchange(currentFront, ordering: .acquiringAndReleasing)
        let nextFront = swapped & Self.indexMask
        readerFront.store(nextFront, ordering: .relaxed)
        return (slotPointer(nextFront), true)
    }

    /// Wait-free RT reader convenience returning the latest published `Element` pointer.
    @inlinable
    public func readPointer() -> UnsafePointer<Element> {
        acquireLatest().pointer
    }

    /// Wait-free RT reader returning the currently held `front` pointer without rotating `middle`.
    @inlinable
    public func peekPointer() -> UnsafePointer<Element> {
        slotPointer(readerFront.load(ordering: .relaxed))
    }

    /// Wait-free RT reader returning an `UnsafeBufferPointer<Element>` over the latest published snapshot.
    @inlinable
    public func readBuffer() -> UnsafeBufferPointer<Element> {
        UnsafeBufferPointer(start: readPointer(), count: count)
    }
}

// MARK: - Re-Entrant Cycle Gate (`Synchronization.Mutex` + Thread-Owner Token)

/// Mutual-exclusion & cycle-detection gate combining `Synchronization.Mutex` with an atomic `pthread_self()`
/// owner token (`0` when unlocked).
///
/// Prevents self-deadlocks when evaluating closed-loop feedback / cyclic graphs on a single thread while
/// maintaining strict `os_unfair_lock` mutual exclusion across distinct threads.
public final class ReentrantGate: Sendable {
    @usableFromInline
    let mutex = Mutex<Void>(())

    @usableFromInline
    let ownerThread = Atomic<UInt>(0)

    public init() {}

    @inlinable
    @inline(__always)
    static func currentThreadToken() -> UInt {
        UInt(bitPattern: pthread_self())
    }

    /// `true` iff the calling thread currently holds the outer gate.
    @inlinable
    public var isCurrentThreadOwner: Bool {
        ownerThread.load(ordering: .acquiring) == Self.currentThreadToken()
    }

    /// Executes `body` exclusively across threads; if the calling thread is already inside this gate,
    /// returns `.none` immediately instead of deadlocking (breaking cyclic graph evaluation).
    @discardableResult
    public func withLockIfNotReentering<R, E: Error>(
        _ body: () throws (E) -> R
    ) throws (E) -> Optional<R> {
        let tid = Self.currentThreadToken()
        guard ownerThread.load(ordering: .acquiring) != tid else {
            return .none
        }
        nonisolated(unsafe) var outcome: Optional<Result<R, E>> = .none
        mutex.withLock { _ in
            ownerThread.store(tid, ordering: .releasing)
            defer { ownerThread.store(0, ordering: .releasing) }
            outcome = .some(Result { () throws (E) -> R in
                try body()
            })
        }
        return .some(try outcome.unsafelyUnwrapped.get())
    }

    /// Executes `body` when entering the gate for the first time on this thread, or `fallback` upon re-entry.
    public func withLockIfNotReentering<R, E: Error>(
        onReentry fallback: () throws (E) -> R,
        _ body: () throws (E) -> R
    ) throws (E) -> R {
        switch try withLockIfNotReentering(body) {
        case .some(let result):
            return result
        case .none:
            return try fallback()
        }
    }

    /// Executes `body` passing `isReentering == true` if the calling thread already holds the gate,
    /// or acquires the `Mutex` and passes `isReentering == false` for the outermost call.
    public func withGate<R, E: Error>(
        _ body: (_ isReentering: Bool) throws (E) -> R
    ) throws (E) -> R {
        let tid = Self.currentThreadToken()
        if ownerThread.load(ordering: .acquiring) == tid {
            return try body(true)
        }
        nonisolated(unsafe) var outcome: Optional<Result<R, E>> = .none
        mutex.withLock { _ in
            ownerThread.store(tid, ordering: .releasing)
            defer { ownerThread.store(0, ordering: .releasing) }
            outcome = .some(Result { () throws (E) -> R in
                try body(false)
            })
        }
        return try outcome.unsafelyUnwrapped.get()
    }

    /// Recursive mutual-exclusion lock: acquires `Mutex` on outermost entry for a thread and allows nested calls
    /// on the same thread to proceed without deadlocking.
    public func withLock<R, E: Error>(
        _ body: () throws (E) -> R
    ) throws (E) -> R {
        try withGate { (_: Bool) throws (E) -> R in
            try body()
        }
    }
}
