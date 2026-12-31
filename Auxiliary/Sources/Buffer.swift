//
//  Buffer.swift
//  MUCE
//
//  Created by Kota on 5/17/R7.
//
import struct Foundation.POSIXError
import protocol Accelerate.AccelerateBuffer
import protocol Accelerate.AccelerateMutableBuffer

public struct Buffer<Element: BitwiseCopyable>: Sendable {
    public let storage: Autorelease.Memory
    public let byteOffset: Int
    @usableFromInline let bounds: Range<Int>

    @inlinable
    init(storage: Autorelease.Memory, byteOffset: Int, bounds: Range<Int>) {
        self.storage = storage
        self.byteOffset = byteOffset
        self.bounds = bounds
    }

    @inlinable
    public init(storage: Autorelease.Memory, byteOffset: Int = 0, count: Int) {
        let safeOffset = Swift.max(0, byteOffset)
        let safeCount = Swift.max(0, count)
        let (byteLength, mulOverflow) = safeCount.multipliedReportingOverflow(by: MemoryLayout<Element>.stride)
        let (endByte, addOverflow) = safeOffset.addingReportingOverflow(byteLength)
        precondition(!mulOverflow && !addOverflow && endByte <= storage.count)
        self.storage = storage
        self.byteOffset = safeOffset
        self.bounds = 0..<safeCount
    }
}

extension Buffer {
    @inlinable
    var baseElementPointer: UnsafeMutablePointer<Element> {
        storage.start.advanced(by: byteOffset).assumingMemoryBound(to: Element.self)
    }

    /// Returns a 0-based `Buffer` view over the active slice without copying or allocating.
    @inlinable
    public var rebased: Self {
        Self(
            storage: storage,
            byteOffset: byteOffset + bounds.lowerBound * MemoryLayout<Element>.stride,
            count: bounds.count
        )
    }
}

extension Buffer {
    public init(capacity: Int, alignment: Int = 64, zeroed: Bool = true) {
        let safeCapacity = Swift.max(0, capacity)
        let resolvedAlignment = sanitizeAlignment(alignment, minimum: MemoryLayout<Element>.alignment)
        storage = Autorelease.Memory(
            byteCount: safeCapacity * MemoryLayout<Element>.stride,
            alignment: resolvedAlignment,
            zeroed: zeroed
        )
        byteOffset = 0
        bounds = 0..<safeCapacity
    }

    public init(anonymous capacity: Int) throws (POSIXError) {
        let safeCapacity = Swift.max(0, capacity)
        let mem = try Autorelease.Memory(anonymous: Swift.max(1, safeCapacity * MemoryLayout<Element>.stride))
        storage = mem
        byteOffset = 0
        bounds = 0..<safeCapacity
    }

    public init(_ sc: some Collection<Element>, alignment: Int = 64) {
        let resolvedAlignment = sanitizeAlignment(alignment, minimum: MemoryLayout<Element>.alignment)
        let count = sc.count
        let mem = Autorelease.Memory(
            byteCount: count * MemoryLayout<Element>.stride,
            alignment: resolvedAlignment,
            zeroed: false
        )
        let initialized = UnsafeMutableBufferPointer(
            start: mem.assumingMemoryBound(to: Element.self),
            count: count
        ).initialize(fromContentsOf: sc)
        storage = mem
        byteOffset = 0
        bounds = 0..<initialized
    }

    public init(
        unsafeUninitializedCapacity: Int,
        alignment: Int = 64,
        initializingWith: (inout UnsafeMutableBufferPointer<Element>, inout Int) throws -> Void
    ) rethrows {
        let safeCapacity = Swift.max(0, unsafeUninitializedCapacity)
        let resolvedAlignment = sanitizeAlignment(alignment, minimum: MemoryLayout<Element>.alignment)
        let mem = Autorelease.Memory(
            byteCount: safeCapacity * MemoryLayout<Element>.stride,
            alignment: resolvedAlignment,
            zeroed: false
        )
        var length = safeCapacity
        var buffer = UnsafeMutableBufferPointer(
            start: mem.assumingMemoryBound(to: Element.self),
            count: safeCapacity
        )
        try initializingWith(&buffer, &length)
        storage = mem
        byteOffset = 0
        bounds = 0..<Swift.min(Swift.max(0, length), safeCapacity)
    }
}

extension Buffer {
    /// Readonly / copy-on-write file mapping delegated to `Autorelease.Memory(ro:copyOnWrite:)`.
    public init(at path: String) throws {
        let mem = try Autorelease.Memory(ro: path, copyOnWrite: true)
        let elementCount = mem.count / Swift.max(1, MemoryLayout<Element>.stride)
        storage = mem
        byteOffset = 0
        bounds = 0..<elementCount
    }

    /// Writable shared file mapping delegated to `Autorelease.Memory(rw:minimum:release:)`.
    public init(at path: String, least count: Int, release: Bool = false) throws {
        let safeCount = Swift.max(0, count)
        let minBytes = safeCount * MemoryLayout<Element>.stride
        let mem = try Autorelease.Memory(rw: path, minimum: minBytes, release: release)
        storage = mem
        byteOffset = 0
        bounds = 0..<safeCount
    }
}

extension Buffer: RandomAccessCollection & MutableCollection {
    public var startIndex: Int { bounds.startIndex }
    public var endIndex: Int { bounds.endIndex }
    public var count: Int { bounds.count }

    public subscript(position: Int) -> Element {
        _read {
            yield baseElementPointer[position]
        }
        nonmutating _modify {
            yield &baseElementPointer[position]
        }
    }

    public subscript(sliceBounds: Range<Int>) -> Self {
        get {
            precondition(bounds.lowerBound <= sliceBounds.lowerBound && sliceBounds.upperBound <= bounds.upperBound)
            return .init(storage: storage, byteOffset: byteOffset, bounds: sliceBounds)
        }
        nonmutating set {
            precondition(bounds.lowerBound <= sliceBounds.lowerBound && sliceBounds.upperBound <= bounds.upperBound)
            let dest = UnsafeMutableBufferPointer(
                start: baseElementPointer.advanced(by: sliceBounds.lowerBound),
                count: sliceBounds.count
            )
            let written = dest.update(fromContentsOf: newValue)
            assert(written == sliceBounds.count)
        }
    }
}

extension Buffer {
    public var startPointer: UnsafeMutablePointer<Element> {
        baseElementPointer.advanced(by: bounds.lowerBound)
    }

    public var unsafeMutableBufferPointer: UnsafeMutableBufferPointer<Element> {
        UnsafeMutableBufferPointer(start: startPointer, count: bounds.count)
    }
}

extension Buffer: AccelerateBuffer & AccelerateMutableBuffer {
    public func withUnsafeBufferPointer<R>(_ body: (UnsafeBufferPointer<Element>) throws -> R) rethrows -> R {
        try body(UnsafeBufferPointer(start: startPointer, count: bounds.count))
    }

    public func withUnsafeMutableBufferPointer<R>(_ body: (inout UnsafeMutableBufferPointer<Element>) throws -> R) rethrows -> R {
        var view = UnsafeMutableBufferPointer(start: startPointer, count: bounds.count)
        return try body(&view)
    }
}
