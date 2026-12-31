//
//  Bridges.swift
//  MUCE.Signal — Ref-Counted (`0 <-> N`) `AsyncSequence` & `Observation` Multicast Bridges
//

import Observation
import Synchronization

// MARK: - `Signal` -> `AsyncStream` (Swift Concurrency Consumer Bridge)

extension Signal {
    /// Convert this `Signal` into an `AsyncStream` for consumption with `for await`.
    /// Defaults to `.bufferingNewest(1)` (conflating intermediate control values); pass `.unbounded` for discrete note/trigger events.
    public func values(
        bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .bufferingNewest(1)
    ) -> AsyncStream<Element> {
        AsyncStream(Element.self, bufferingPolicy: bufferingPolicy) { continuation in
            let token = self.subscribe { element in
                continuation.yield(element)
            }
            continuation.onTermination = { _ in
                token.cancel()
            }
        }
    }
}

// MARK: - `AsyncSequence` -> `Signal` (Ref-Counted `0 <-> N` Single-Pump Hub)

@usableFromInline
final class AsyncSequenceBroadcastHub<Base: AsyncSequence & Sendable>: Sendable
where Base.Element: Sendable, Base.Failure == Never {
    @usableFromInline typealias Element = Base.Element

    private struct State {
        var nextID: UInt64 = 1
        var generation: UInt64 = 0
        var subscribers: [SubscriberSlot<Element>] = []
        var pumpTask: Optional<Task<Void, Never>> = .none
        var latest: Optional<Element> = .none
    }

    private let base: Base
    private let priority: Optional<TaskPriority>
    private let replayLatest: Bool
    private let state = Mutex(State())

    @usableFromInline
    init(base: Base, priority: Optional<TaskPriority>, replayLatest: Bool) {
        self.base = base
        self.priority = priority
        self.replayLatest = replayLatest
    }

    deinit {
        let task = state.withLock { $0.pumpTask }
        task?.cancel()
    }

    @usableFromInline
    var subscriberCount: Int {
        state.withLock { $0.subscribers.count }
    }

    @usableFromInline
    func subscribe(_ yield: @escaping @Sendable (Element) -> Void) -> any CancellableToken {
        let (id, replayed, startGen) = state.withLock { s -> (UInt64, Optional<Element>, Optional<UInt64>) in
            let id = s.nextID
            s.nextID &+= 1
            let wasEmpty = s.subscribers.isEmpty
            let cached: Optional<Element> = replayLatest ? s.latest : .none
            s.subscribers.append(SubscriberSlot(id: id, yield: yield))
            if wasEmpty {
                s.generation &+= 1
                return (id, cached, .some(s.generation))
            }
            return (id, cached, .none)
        }

        let token = SubscriptionToken { [weak self] in
            self?.unsubscribe(id: id)
        }

        if let replayed {
            yield(replayed)
        }

        if let gen = startGen {
            let task = Task<Void, Never>(priority: priority) { [weak self] in
                await self?.runPump(generation: gen)
            }
            let orphan = state.withLock { s -> Optional<Task<Void, Never>> in
                guard s.generation == gen, !s.subscribers.isEmpty else {
                    return .some(task)
                }
                s.pumpTask = .some(task)
                return .none
            }
            orphan?.cancel()
        }

        return token
    }

    private func runPump(generation: UInt64) async {
        let seq = base
        for await element in seq {
            guard !Task.isCancelled else { break }
            let snapshot = state.withLock { s -> Optional<[SubscriberSlot<Element>]> in
                guard s.generation == generation, !s.subscribers.isEmpty else {
                    return .none
                }
                if replayLatest {
                    s.latest = .some(element)
                }
                return .some(s.subscribers)
            }
            guard let snapshot else { break }
            for sub in snapshot {
                sub.yield(element)
            }
        }
        state.withLock { s in
            if s.generation == generation {
                s.pumpTask = .none
            }
        }
    }

    private func unsubscribe(id: UInt64) {
        let taskToCancel = state.withLock { s -> Optional<Task<Void, Never>> in
            s.subscribers.removeAll { $0.id == id }
            guard s.subscribers.isEmpty else { return .none }
            s.generation &+= 1
            if !replayLatest {
                s.latest = .none
            }
            let task = s.pumpTask
            s.pumpTask = .none
            return task
        }
        taskToCancel?.cancel()
    }
}

/// Symbolic `Signal` backed by a ref-counted (`0 <-> N`) single-pump broadcast hub over `Base`.
/// Starts 1 upstream `Task` on `0 -> 1` subscribers, shares it across `1..N` subscribers via COW snapshots,
/// cancels immediately on `1 -> 0`, and restarts cleanly on subsequent `0 -> 1` re-subscriptions.
public struct AsyncSequenceSignal<Base: AsyncSequence & Sendable>: Signal
where Base.Element: Sendable, Base.Failure == Never {
    public typealias Element = Base.Element
    public let base: Base
    public let priority: Optional<TaskPriority>
    public let replayLatest: Bool
    @usableFromInline let hub: AsyncSequenceBroadcastHub<Base>

    public init(
        _ base: Base,
        priority: Optional<TaskPriority> = .none,
        replayLatest: Bool = false
    ) {
        self.base = base
        self.priority = priority
        self.replayLatest = replayLatest
        self.hub = AsyncSequenceBroadcastHub(base: base, priority: priority, replayLatest: replayLatest)
    }

    public var subscriberCount: Int {
        hub.subscriberCount
    }

    @discardableResult
    public func subscribe(_ yield: @escaping @Sendable (Element) -> Void) -> any CancellableToken {
        hub.subscribe(yield)
    }
}

extension AsyncSequence where Self: Sendable, Element: Sendable, Failure == Never {
    /// Bridge an `AsyncSequence` into a symbolic `Signal` sharing a single ref-counted (`0 <-> N`) pump task.
    public var signal: AsyncSequenceSignal<Self> {
        AsyncSequenceSignal(self)
    }

    /// Bridge an `AsyncSequence` into a symbolic `Signal` with configurable priority and latest-value replay.
    public func signal(
        priority: Optional<TaskPriority> = .none,
        replayLatest: Bool = false
    ) -> AsyncSequenceSignal<Self> {
        AsyncSequenceSignal(self, priority: priority, replayLatest: replayLatest)
    }
}

// MARK: - `@Observable` (`Observation.Observations`) -> `Signal` (Ref-Counted `0 <-> N` Hub)

@usableFromInline
final class ObservingBroadcastHub<Element: Sendable>: Sendable {
    private struct State {
        var nextID: UInt64 = 1
        var generation: UInt64 = 0
        var subscribers: [SubscriberSlot<Element>] = []
        var pumpTask: Optional<Task<Void, Never>> = .none
        var latest: Optional<Element> = .none
    }

    private enum FastRegistration {
        case joinedActive(id: UInt64, initial: Element)
        case needsColdRead
    }

    private let read: @Sendable () -> Element
    private let state = Mutex(State())

    @usableFromInline
    init(read: @escaping @Sendable () -> Element) {
        self.read = read
    }

    deinit {
        let task = state.withLock { $0.pumpTask }
        task?.cancel()
    }

    @usableFromInline
    var subscriberCount: Int {
        state.withLock { $0.subscribers.count }
    }

    @usableFromInline
    func subscribe(_ yield: @escaping @Sendable (Element) -> Void) -> any CancellableToken {
        let fast = state.withLock { s -> FastRegistration in
            if !s.subscribers.isEmpty, let cached = s.latest {
                let id = s.nextID
                s.nextID &+= 1
                s.subscribers.append(SubscriberSlot(id: id, yield: yield))
                return .joinedActive(id: id, initial: cached)
            }
            return .needsColdRead
        }

        switch fast {
        case .joinedActive(let id, let initial):
            yield(initial)
            return SubscriptionToken { [weak self] in
                self?.unsubscribe(id: id)
            }

        case .needsColdRead:
            let sampled = read()
            let (id, seed, startGen) = state.withLock { s -> (UInt64, Element, Optional<UInt64>) in
                let id = s.nextID
                s.nextID &+= 1
                let wasEmpty = s.subscribers.isEmpty
                s.subscribers.append(SubscriberSlot(id: id, yield: yield))
                if wasEmpty {
                    s.generation &+= 1
                    s.latest = .some(sampled)
                    return (id, sampled, .some(s.generation))
                }
                let effective = s.latest ?? sampled
                if s.latest == nil {
                    s.latest = .some(sampled)
                }
                return (id, effective, .none)
            }

            let token = SubscriptionToken { [weak self] in
                self?.unsubscribe(id: id)
            }

            // 1. Synchronous Sample-0 delivery before `subscribe` returns
            yield(seed)

            // 2. Single shared `Observation.Observations` pump task on `0 -> 1`
            if let gen = startGen {
                let task = Task<Void, Never> { [weak self] in
                    await self?.runPump(generation: gen)
                }
                let orphan = state.withLock { s -> Optional<Task<Void, Never>> in
                    guard s.generation == gen, !s.subscribers.isEmpty else {
                        return .some(task)
                    }
                    s.pumpTask = .some(task)
                    return .none
                }
                orphan?.cancel()
            }

            return token
        }
    }

    private func runPump(generation: UInt64) async {
        let reader = read
        var isFirst = true
        for await next in Observations(reader) {
            guard !Task.isCancelled else { break }
            if isFirst {
                isFirst = false
                let stillActive = state.withLock { s -> Bool in
                    guard s.generation == generation, !s.subscribers.isEmpty else {
                        return false
                    }
                    s.latest = .some(next)
                    return true
                }
                if !stillActive { break }
                continue
            }
            let snapshot = state.withLock { s -> Optional<[SubscriberSlot<Element>]> in
                guard s.generation == generation, !s.subscribers.isEmpty else {
                    return .none
                }
                s.latest = .some(next)
                return .some(s.subscribers)
            }
            guard let snapshot else { break }
            for sub in snapshot {
                sub.yield(next)
            }
        }
        state.withLock { s in
            if s.generation == generation {
                s.pumpTask = .none
            }
        }
    }

    private func unsubscribe(id: UInt64) {
        let taskToCancel = state.withLock { s -> Optional<Task<Void, Never>> in
            s.subscribers.removeAll { $0.id == id }
            guard s.subscribers.isEmpty else { return .none }
            s.generation &+= 1
            s.latest = .none
            let task = s.pumpTask
            s.pumpTask = .none
            return task
        }
        taskToCancel?.cancel()
    }
}

/// Observes an `@Observable` expression via a shared ref-counted (`0 <-> N`) broadcast hub,
/// delivering the current value **synchronously** upon `subscribe(_:)` (`latest` if active, otherwise `read()`)
/// for Sample-0 DSP readiness and driving at most **one** `Observation.Observations` task across all active subscribers.
public struct ObservingSignal<Element: Sendable>: Signal {
    public let read: @Sendable () -> Element
    @usableFromInline let hub: ObservingBroadcastHub<Element>

    public init(_ read: @escaping @Sendable () -> Element) {
        self.read = read
        self.hub = ObservingBroadcastHub(read: read)
    }

    public var subscriberCount: Int {
        hub.subscriberCount
    }

    @discardableResult
    public func subscribe(_ yield: @escaping @Sendable (Element) -> Void) -> any CancellableToken {
        hub.subscribe(yield)
    }
}
