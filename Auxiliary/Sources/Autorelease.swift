//
//  Autorelease.swift
//  MUCE
//
//  Created by Kota on 8/13/R7.
//
@preconcurrency import Darwin
@preconcurrency import Darwin.Mach
import Darwin.POSIX
import typealias Foundation.FileManager
import typealias Foundation.POSIXError

@usableFromInline
@inline(__always)
func roundUpToPageSize(_ minimumBytes: Int) -> Int {
    let page = SystemTopology.pageSize
    let clamped = Swift.max(page, minimumBytes)
    let remainder = clamped % page
    return remainder == 0 ? clamped : clamped + (page - remainder)
}

public enum SystemTopology {
    /// Hardware coherence cache-line size in bytes (`128` on Apple Silicon, `64` on x86_64).
    public static let cacheLineSize: Int = {
        var value: Int = 0
        var size = MemoryLayout<Int>.size
        if sysctlbyname("hw.cachelinesize", &value, &size, nil, 0) == 0,
           value > 0, value.nonzeroBitCount == 1 {
            return value
        }
        #if arch(arm64)
        return 128
        #else
        return 64
        #endif
    }()

    /// Virtual memory page size in bytes (`16384` on Apple Silicon, `4096` on x86_64).
    public static let pageSize: Int = {
        let page = Int(Darwin.getpagesize())
        return page > 0 && page.nonzeroBitCount == 1 ? page : 4096
    }()
}

@usableFromInline
@inline(__always)
func sanitizeAlignment(_ requested: Int, minimum: Int = MemoryLayout<UInt64>.alignment) -> Int {
    let raw = Swift.max(requested, minimum)
    guard raw.nonzeroBitCount != 1 else { return raw }
    return 1 << (Int.bitWidth - (raw - 1).leadingZeroBitCount)
}

public enum Autorelease {
    public final class Memory: @unchecked Sendable {
        public let start: UnsafeMutableRawPointer
        public let count: Int
        @usableFromInline let deallocator: @convention(c) (UnsafeMutableRawPointer, Int) -> Void

        @inlinable
        public init(
            start: UnsafeMutableRawPointer,
            count: Int,
            deallocator: @convention(c) (UnsafeMutableRawPointer, Int) -> Void
        ) {
            self.start = start
            self.count = count
            self.deallocator = deallocator
        }

        deinit {
            deallocator(start, count)
        }
    }

    public final class Opaque: @unchecked Sendable {
        public let pointer: OpaquePointer
        @usableFromInline let release: @convention(c) (OpaquePointer) -> Void

        @inlinable
        public init(pointer address: OpaquePointer, release closure: @convention(c) (OpaquePointer) -> Void) {
            pointer = address
            release = closure
        }

        deinit {
            release(pointer)
        }
    }

    public final class Object<Pointee>: @unchecked Sendable {
        public let reference: UnsafeMutablePointer<Pointee>
        @usableFromInline let finalizer: @convention(thin) (UnsafeMutablePointer<Pointee>) -> Void

        @inlinable
        public init(object address: UnsafeMutablePointer<Pointee>, free closure: @convention(thin) (UnsafeMutablePointer<Pointee>) -> Void) {
            reference = address
            finalizer = closure
        }

        deinit {
            finalizer(reference)
        }
    }

    public final class Task: Sendable {
        @usableFromInline
        let co: Swift.Task<Void, Never>

        @inlinable
        init(_ task: Swift.Task<Void, Never>) {
            co = task
        }

        deinit {
            if !co.isCancelled {
                co.cancel()
            }
        }
    }
}

// MARK: - Aligned Heap & Repeating Allocation

extension Autorelease.Memory {
    @inlinable
    public convenience init(byteCount: Int, alignment: Int = 64, zeroed: Bool = true) {
        let safeCount = Swift.max(0, byteCount)
        let allocBytes = Swift.max(1, safeCount)
        let align = sanitizeAlignment(alignment)
        let ptr = UnsafeMutableRawPointer.allocate(byteCount: allocBytes, alignment: align)
        if zeroed {
            ptr.initializeMemory(as: UInt8.self, repeating: 0, count: allocBytes)
        }
        self.init(start: ptr, count: safeCount) { addr, _ in
            addr.deallocate()
        }
    }

    @inlinable
    public convenience init<T: BitwiseCopyable>(repeating element: T, count: Int, alignment: Int = 64) {
        let safeCount = Swift.max(0, count)
        let byteCount = MemoryLayout<T>.stride * safeCount
        let align = sanitizeAlignment(alignment, minimum: MemoryLayout<T>.alignment)
        self.init(byteCount: byteCount, alignment: align, zeroed: false)
        if safeCount > 0 {
            start.initializeMemory(as: T.self, repeating: element, count: safeCount)
        }
    }
}

// MARK: - Anonymous `mmap`, Mirrored VM Ring (`vm_remap`), and File-Backed `mmap`

extension Autorelease.Memory {
    /// Allocates page-aligned, demand-zeroed anonymous virtual memory via `mmap(MAP_PRIVATE | MAP_ANON)`.
    @inlinable
    public convenience init(anonymous byteCount: Int) throws (POSIXError) {
        let mappedSize = roundUpToPageSize(byteCount)
        switch mmap(.none, mappedSize, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0) {
        case .none, MAP_FAILED:
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOMEM)
        case .some(let ptr):
            self.init(start: ptr, count: mappedSize) { addr, len in
                _ = munmap(addr, len)
            }
        }
    }

    /// Allocates a hardware-mirrored virtual ring buffer via Mach `vm_allocate` + `vm_remap`.
    /// `count` holds the single-turn byte capacity (`>= vm_page_size`), while `[start ..< start + 2 * count)`
    /// maps two adjacent virtual copies of the exact same physical pages for wrap-free contiguous slices.
    public convenience init(mirroredRing minimumByteCount: Int) throws (POSIXError) {
        let ringBytes = roundUpToPageSize(minimumByteCount)
        let ringSize = vm_size_t(ringBytes)
        let totalSize = vm_size_t(ringBytes * 2)
        var baseAddress: vm_address_t = 0
        guard vm_allocate(mach_task_self_, &baseAddress, totalSize, VM_FLAGS_ANYWHERE) == KERN_SUCCESS else {
            throw POSIXError(.ENOMEM)
        }
        var mirrorAddress: vm_address_t = baseAddress &+ ringSize
        var curProt: vm_prot_t = 0
        var maxProt: vm_prot_t = 0
        let remapStatus = vm_remap(
            mach_task_self_,
            &mirrorAddress,
            ringSize,
            0,
            VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE,
            mach_task_self_,
            baseAddress,
            0,
            &curProt,
            &maxProt,
            VM_INHERIT_DEFAULT
        )
        guard
            remapStatus == KERN_SUCCESS,
            mirrorAddress == baseAddress &+ ringSize,
            (curProt & (VM_PROT_READ | VM_PROT_WRITE)) == (VM_PROT_READ | VM_PROT_WRITE),
            let ptr = UnsafeMutableRawPointer(bitPattern: UInt(baseAddress))
        else {
            _ = vm_deallocate(mach_task_self_, baseAddress, totalSize)
            throw POSIXError(.ENOMEM)
        }
        self.init(start: ptr, count: ringBytes) { addr, singleTurnBytes in
            _ = vm_deallocate(
                mach_task_self_,
                vm_address_t(UInt(bitPattern: addr)),
                vm_size_t(singleTurnBytes * 2)
            )
        }
    }

    /// Maps an existing file read-only (`PROT_READ`, `MAP_PRIVATE`), or copy-on-write (`PROT_READ | PROT_WRITE`)
    /// when `copyOnWrite == true` (falling back to `PROT_READ` if writable private mapping is disallowed).
    @inlinable
    public convenience init(ro path: String, copyOnWrite: Bool = false) throws (POSIXError) {
        let descriptor = switch open(path, O_RDONLY) {
        case ..<0:
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
        case let descriptor:
            descriptor
        }
        defer {
            close(descriptor)
        }
        var st = stat()
        let capacity = switch fstat(descriptor, &st) {
        case 0:
            Int(st.st_size)
        default:
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard capacity > 0 else {
            self.init(byteCount: 0, alignment: 64, zeroed: true)
            return
        }
        let requestedProt = copyOnWrite ? (PROT_READ | PROT_WRITE) : PROT_READ
        let mapped: UnsafeMutableRawPointer? = switch mmap(.none, capacity, requestedProt, MAP_PRIVATE, descriptor, 0) {
        case .none, MAP_FAILED:
            copyOnWrite ? mmap(.none, capacity, PROT_READ, MAP_PRIVATE, descriptor, 0) : MAP_FAILED
        case .some(let ptr):
            ptr
        }
        guard let ptr = mapped, ptr != MAP_FAILED else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOMEM)
        }
        self.init(start: ptr, count: capacity) { addr, len in
            _ = munmap(addr, len)
        }
    }

    /// Maps a file read-write (`MAP_SHARED`), preserving existing file bytes when `st_size >= minimum`
    /// and growing via `ftruncate` only when smaller than `max(1, minimum)`.
    @inlinable
    public convenience init(rw path: String, minimum capacity: Int = 0, release: Bool = false) throws (POSIXError) {
        let descriptor = switch open(path, O_RDWR | O_CREAT, S_IWUSR | S_IRUSR | S_IRGRP | S_IROTH) {
        case ..<0:
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        case let descriptor:
            descriptor
        }
        defer {
            close(descriptor)
            if release {
                Darwin.unlink(path)
            }
        }
        var st = stat()
        guard fstat(descriptor, &st) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let existingSize = Int(st.st_size)
        let mappedSize = Swift.max(1, Swift.max(capacity, existingSize))
        if existingSize < mappedSize {
            guard ftruncate(descriptor, off_t(mappedSize)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        switch mmap(.none, mappedSize, PROT_READ | PROT_WRITE, MAP_SHARED, descriptor, 0) {
        case .none, MAP_FAILED:
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOMEM)
        case .some(let ptr):
            self.init(start: ptr, count: mappedSize) { addr, len in
                _ = munmap(addr, len)
            }
        }
    }
}

// MARK: - Raw & Typed Buffer Accessors

extension Autorelease.Memory {
    @inlinable
    public func withUnsafeBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        try body(.init(start: start, count: count))
    }

    @inlinable
    public func withUnsafeMutableBytes<R>(_ body: (UnsafeMutableRawBufferPointer) throws -> R) rethrows -> R {
        try body(.init(start: start, count: count))
    }

    @inlinable
    public func assumingMemoryBound<T>(to type: T.Type) -> UnsafeMutablePointer<T> {
        start.assumingMemoryBound(to: T.self)
    }

    @inlinable
    public func withUnsafeBufferPointer<T, R>(
        of type: T.Type = T.self,
        count elementCount: Optional<Int> = .none,
        _ body: (UnsafeBufferPointer<T>) throws -> R
    ) rethrows -> R {
        let stride = Swift.max(1, MemoryLayout<T>.stride)
        let maxCount = count / stride
        let resolved = elementCount.map { Swift.min(Swift.max(0, $0), maxCount) } ?? maxCount
        return try body(UnsafeBufferPointer(start: start.assumingMemoryBound(to: T.self), count: resolved))
    }

    @inlinable
    public func withUnsafeMutableBufferPointer<T, R>(
        of type: T.Type = T.self,
        count elementCount: Optional<Int> = .none,
        _ body: (UnsafeMutableBufferPointer<T>) throws -> R
    ) rethrows -> R {
        let stride = Swift.max(1, MemoryLayout<T>.stride)
        let maxCount = count / stride
        let resolved = elementCount.map { Swift.min(Swift.max(0, $0), maxCount) } ?? maxCount
        return try body(UnsafeMutableBufferPointer(start: start.assumingMemoryBound(to: T.self), count: resolved))
    }
}

// MARK: - `Autorelease.Task`

extension Autorelease.Task {
    @inlinable@_disfavoredOverload
    public convenience init(
        name: Optional<String> = .none,
        executorPreference: Optional<any TaskExecutor> = .none,
        priority: Optional<TaskPriority> = .none,
        operation: @escaping () async -> Void
    ) {
        self.init(.detached(
            name: name,
            executorPreference: executorPreference,
            priority: priority,
            operation: unsafeBitCast(operation, to: (@Sendable () async -> Void).self)
        ))
    }

    @inlinable@_disfavoredOverload
    public convenience init(
        name: Optional<String> = .none,
        priority: Optional<TaskPriority> = .none,
        operation: @escaping () async -> Void
    ) {
        self.init(.detached(
            name: name,
            priority: priority,
            operation: unsafeBitCast(operation, to: (@Sendable () async -> Void).self)
        ))
    }
}

extension Task where Success == Void, Failure == Never {
    @inlinable@_disfavoredOverload
    public static func gc(
        name: Optional<String> = .none,
        executorPreference: Optional<any TaskExecutor> = .none,
        priority: Optional<TaskPriority> = .none,
        operation: @escaping () async -> Void
    ) -> some Sendable {
        Autorelease.Task(.detached(
            name: name,
            executorPreference: executorPreference,
            priority: priority,
            operation: unsafeBitCast(operation, to: (@Sendable () async -> Void).self)
        ))
    }

    @inlinable
    public static func gc(
        name: Optional<String> = .none,
        priority: Optional<TaskPriority> = .none,
        operation: @escaping () async -> Void
    ) -> some Sendable {
        Autorelease.Task(.detached(
            name: name,
            priority: priority,
            operation: unsafeBitCast(operation, to: (@Sendable () async -> Void).self)
        ))
    }

    @inlinable
    public var gc: some Sendable {
        Autorelease.Task(self)
    }
}
