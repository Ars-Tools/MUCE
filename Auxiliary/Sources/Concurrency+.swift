//
//  Concurrency+.swift
//  MUCE
//
//  Created by Kota on 10/6/26.
//
import Synchronization

extension AsyncSequence {
    @inlinable@_transparent@inline(__always)
    public var enumerated: some AsyncSequence<(Int, Element), Failure> {
        let counter = Atomic<Int>(0)
        return map {
            (counter.wrappingAdd(1, ordering: .acquiringAndReleasing).oldValue, $0)
        }
    }
}

@usableFromInline
final class SharedSequence<Upstream: AsyncSequence & Sendable>: Sendable
where Upstream.Element: Sendable, Upstream.Failure == Never {
    @usableFromInline typealias Element = Upstream.Element

    @usableFromInline
    struct State {
        @usableFromInline var nextID: UInt64 = 1
        @usableFromInline var generation: UInt64 = 0
        @usableFromInline var isCompleted: Bool = false
        @usableFromInline var continuations: [(id: UInt64, cont: AsyncStream<Element>.Continuation)] = []
        @usableFromInline var pumpTask: Optional<Task<Void, Never>> = .none

        @inlinable
        init() {}
    }

    @usableFromInline let upstream: Upstream
    @usableFromInline let state = Mutex(State())

    @inlinable
    init(upstream: Upstream) {
        self.upstream = upstream
    }

    deinit {
        let task = state.withLock { $0.pumpTask }
        task?.cancel()
    }

    @usableFromInline
    func runPump(generation: UInt64) async {
        let seq = upstream
        for await element in seq {
            guard !Task.isCancelled else { break }
            let targets = state.withLock { s -> Optional<[AsyncStream<Element>.Continuation]> in
                guard s.generation == generation, !s.continuations.isEmpty else {
                    return .none
                }
                return .some(s.continuations.map(\.cont))
            }
            guard let targets else { break }
            for cont in targets {
                cont.yield(element)
            }
        }
        let finishedTargets = state.withLock { s -> [AsyncStream<Element>.Continuation] in
            guard s.generation == generation else { return [] }
            s.pumpTask = .none
            guard !Task.isCancelled else { return [] }
            s.isCompleted = true
            let copy = s.continuations.map(\.cont)
            s.continuations.removeAll()
            return copy
        }
        for cont in finishedTargets {
            cont.finish()
        }
    }

    @usableFromInline
    func removeSubscriber(id: UInt64) {
        let taskToCancel = state.withLock { s -> Optional<Task<Void, Never>> in
            s.continuations.removeAll { $0.id == id }
            guard s.continuations.isEmpty else { return .none }
            s.generation &+= 1
            let task = s.pumpTask
            s.pumpTask = .none
            return task
        }
        taskToCancel?.cancel()
    }
}

extension SharedSequence: AsyncSequence {
    @inlinable
    func makeAsyncIterator() -> AsyncStream<Upstream.Element>.AsyncIterator {
        let (stream, continuation) = AsyncStream<Upstream.Element>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let registration = state.withLock { s -> (alreadyDone: Bool, id: UInt64, startGen: Optional<UInt64>) in
            if s.isCompleted {
                return (true, 0, .none)
            }
            let id = s.nextID
            s.nextID &+= 1
            let wasEmpty = s.continuations.isEmpty
            s.continuations.append((id: id, cont: continuation))
            if wasEmpty {
                s.generation &+= 1
                return (false, id, .some(s.generation))
            }
            return (false, id, .none)
        }

        if registration.alreadyDone {
            continuation.finish()
            return stream.makeAsyncIterator()
        }

        let subID = registration.id
        continuation.onTermination = { [weak self] _ in
            self?.removeSubscriber(id: subID)
        }

        if let gen = registration.startGen {
            let task = Task<Void, Never> { [weak self] in
                await self?.runPump(generation: gen)
            }
            let orphan = state.withLock { s -> Optional<Task<Void, Never>> in
                guard s.generation == gen, !s.continuations.isEmpty else {
                    return .some(task)
                }
                s.pumpTask = .some(task)
                return .none
            }
            orphan?.cancel()
        }

        return stream.makeAsyncIterator()
    }
}

extension AsyncSequence where Self: Sendable, Element: Sendable, Failure == Never {
    @inlinable@_transparent@inline(__always)
    public var shared: some AsyncSequence<Element, Failure> & Sendable {
        SharedSequence(upstream: self)
    }
}
