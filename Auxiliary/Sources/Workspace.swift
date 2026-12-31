//
//  Workspace.swift
//  MUCE
//
//  Created by Kota on 11/9/26.
//
public enum Workspace {
    protocol `Protocol`: ~Copyable {}
}

extension Workspace {
    public struct Typed<T: BitwiseCopyable>: `Protocol` {
        @usableFromInline
        var memory: UnsafeMutableBufferPointer<T>.SubSequence

        @inlinable@_transparent@inline(__always)
        public init(base: UnsafeMutableBufferPointer<T>) {
            memory = base[...]
        }
    }
}

extension Workspace.Typed {
    @inlinable
    public var remainingCount: Int {
        memory.count
    }

    @inlinable@_transparent@inline(__always)
    public mutating func consume(prefix count: Int) -> UnsafeMutableBufferPointer<T> {
        precondition((0...memory.count) ~= count)
        defer {
            memory.removeFirst(count)
        }
        return .init(rebasing: memory.prefix(count))
    }
}

extension Workspace {
    @inlinable@_transparent@inline(__always)
    public static func alloc<T: BitwiseCopyable, E, R>(
        of type: T.Type,
        capacity: Int,
        body: (inout Typed<T>) throws (E) -> R
    ) rethrows -> R {
        try withUnsafeTemporaryAllocation(of: type, capacity: capacity) {
            var workspace = Typed(base: $0)
            return try body(&workspace)
        }
    }
}

extension Workspace {
    public struct Raw: `Protocol` {
        @usableFromInline
        var memory: UnsafeMutableRawBufferPointer.SubSequence

        @inlinable@_transparent@inline(__always)
        public init(base: UnsafeMutableRawBufferPointer) {
            memory = base[...]
        }
    }
}

extension Workspace.Raw {
    @inlinable
    public var remainingBytes: Int {
        memory.count
    }

    @inlinable@_transparent@inline(__always)
    public mutating func consume(prefix capacity: Int) -> UnsafeMutableRawBufferPointer {
        precondition((0...memory.count) ~= capacity)
        defer {
            memory.removeFirst(capacity)
        }
        return .init(rebasing: memory.prefix(capacity))
    }

    @inlinable@_transparent@inline(__always)
    public mutating func align(to alignment: Int) {
        precondition(alignment > 0 && alignment.nonzeroBitCount == 1)
        guard let baseAddr = memory.base.baseAddress else { return }
        let addr = UInt(bitPattern: baseAddr) &+ UInt(memory.startIndex)
        let remainder = Int(addr & UInt(alignment &- 1))
        if remainder != 0 {
            let pad = alignment &- remainder
            precondition(pad <= memory.count)
            memory.removeFirst(pad)
        }
    }

    @inlinable@_transparent@inline(__always)
    public mutating func consume<T: BitwiseCopyable>(
        as type: T.Type = T.self,
        capacity: Int,
        alignment: Int = 64
    ) -> UnsafeMutableBufferPointer<T> {
        let resolvedAlignment = sanitizeAlignment(alignment, minimum: MemoryLayout<T>.alignment)
        align(to: resolvedAlignment)
        return consume(prefix: capacity * MemoryLayout<T>.stride).bindMemory(to: T.self)
    }

    @inlinable@_transparent@inline(__always)
    public mutating func consume<T: BitwiseCopyable>(
        as type: T.Type = T.self,
        workspace capacity: Int,
        alignment: Int = 64
    ) -> Workspace.Typed<T> {
        .init(base: consume(as: T.self, capacity: capacity, alignment: alignment))
    }
}

extension Workspace {
    @inlinable@_transparent@inline(__always)
    public static func alloc<E, R>(
        byteCount: Int,
        alignment: Int = 64,
        body: (inout Raw) throws (E) -> R
    ) rethrows -> R {
        try withUnsafeTemporaryAllocation(byteCount: byteCount, alignment: sanitizeAlignment(alignment)) {
            var workspace = Raw(base: $0)
            return try body(&workspace)
        }
    }

    /// Reusable 64-byte-aligned scratch arena backed by `Autorelease.Memory`.
    /// Pre-allocate off-RT via `init(byteCount:)` or `ensureCapacity(_:)`, then rewind and carve
    /// scratch slices inside real-time render blocks via `withRawWorkspace(_:)` with zero heap allocation.
    public final class Arena: @unchecked Sendable {
        @usableFromInline
        var storage: Optional<Autorelease.Memory>

        public private(set) var byteCount: Int

        @inlinable
        public var baseAddress: Optional<UnsafeMutableRawPointer> {
            storage?.start
        }

        public init(byteCount: Int = 0) {
            if byteCount > 0 {
                let aligned = (byteCount + 63) & ~63
                self.storage = Autorelease.Memory(byteCount: aligned, alignment: 64, zeroed: true)
                self.byteCount = aligned
            } else {
                self.storage = .none
                self.byteCount = 0
            }
        }

        public func ensureCapacity(_ requiredBytes: Int) {
            guard requiredBytes > byteCount else { return }
            let aligned = (requiredBytes + 63) & ~63
            self.storage = Autorelease.Memory(byteCount: aligned, alignment: 64, zeroed: true)
            self.byteCount = aligned
        }

        @inlinable
        public func withRawWorkspace<R>(_ body: (inout Workspace.Raw) throws -> R) rethrows -> R {
            var workspace = Workspace.Raw(
                base: UnsafeMutableRawBufferPointer(start: storage?.start, count: byteCount)
            )
            return try body(&workspace)
        }
    }
}

extension Autorelease.Memory {
    @inlinable
    public func withRawWorkspace<R>(_ body: (inout Workspace.Raw) throws -> R) rethrows -> R {
        var workspace = Workspace.Raw(base: UnsafeMutableRawBufferPointer(start: start, count: count))
        return try body(&workspace)
    }
}
