//
//  Operators.swift
//  MUCE.Signal — Stateless Symbolic Combinators, Ref-Counted Share & Multi-Input CombineLatest / Merge
//

import Synchronization

// MARK: - Map / CompactMap / Filter / RemoveDuplicates

public struct MapSignal<Upstream: Signal, Output: Sendable>: Signal {
    public typealias Element = Output
    @usableFromInline let upstream: Upstream
    @usableFromInline let transform: @Sendable (Upstream.Element) -> Output

    @inlinable
    public init(upstream: Upstream, transform: @escaping @Sendable (Upstream.Element) -> Output) {
        self.upstream = upstream
        self.transform = transform
    }

    @inlinable
    @discardableResult
    public func subscribe(_ yield: @escaping @Sendable (Output) -> Void) -> any CancellableToken {
        let fn = transform
        return upstream.subscribe { value in
            yield(fn(value))
        }
    }
}

public struct CompactMapSignal<Upstream: Signal, Output: Sendable>: Signal {
    public typealias Element = Output
    @usableFromInline let upstream: Upstream
    @usableFromInline let transform: @Sendable (Upstream.Element) -> Optional<Output>

    @inlinable
    public init(upstream: Upstream, transform: @escaping @Sendable (Upstream.Element) -> Optional<Output>) {
        self.upstream = upstream
        self.transform = transform
    }

    @inlinable
    @discardableResult
    public func subscribe(_ yield: @escaping @Sendable (Output) -> Void) -> any CancellableToken {
        let fn = transform
        return upstream.subscribe { value in
            if let mapped = fn(value) {
                yield(mapped)
            }
        }
    }
}

public struct FilterSignal<Upstream: Signal>: Signal {
    public typealias Element = Upstream.Element
    @usableFromInline let upstream: Upstream
    @usableFromInline let isIncluded: @Sendable (Element) -> Bool

    @inlinable
    public init(upstream: Upstream, isIncluded: @escaping @Sendable (Element) -> Bool) {
        self.upstream = upstream
        self.isIncluded = isIncluded
    }

    @inlinable
    @discardableResult
    public func subscribe(_ yield: @escaping @Sendable (Element) -> Void) -> any CancellableToken {
        let pred = isIncluded
        return upstream.subscribe { value in
            if pred(value) {
                yield(value)
            }
        }
    }
}

public struct RemoveDuplicatesSignal<Upstream: Signal>: Signal {
    public typealias Element = Upstream.Element
    @usableFromInline let upstream: Upstream
    @usableFromInline let predicate: @Sendable (Element, Element) -> Bool

    @inlinable
    public init(upstream: Upstream, by predicate: @escaping @Sendable (Element, Element) -> Bool) {
        self.upstream = upstream
        self.predicate = predicate
    }

    @discardableResult
    public func subscribe(_ yield: @escaping @Sendable (Element) -> Void) -> any CancellableToken {
        let previous = Mutex<Optional<Element>>(.none)
        let eq = predicate
        return upstream.subscribe { next in
            let shouldEmit = previous.withLock { prev -> Bool in
                if let last = prev, eq(last, next) {
                    return false
                }
                prev = .some(next)
                return true
            }
            if shouldEmit {
                yield(next)
            }
        }
    }
}

// MARK: - Scan (Per-Subscription Isolated State for Polyphony)

public struct ScanSignal<Upstream: Signal, State: Sendable>: Signal {
    public typealias Element = State
    @usableFromInline let upstream: Upstream
    @usableFromInline let initialResult: State
    @usableFromInline let nextPartialResult: @Sendable (State, Upstream.Element) -> State

    @inlinable
    public init(
        upstream: Upstream,
        initialResult: State,
        nextPartialResult: @escaping @Sendable (State, Upstream.Element) -> State
    ) {
        self.upstream = upstream
        self.initialResult = initialResult
        self.nextPartialResult = nextPartialResult
    }

    @discardableResult
    public func subscribe(_ yield: @escaping @Sendable (State) -> Void) -> any CancellableToken {
        let accumulator = Mutex<State>(initialResult)
        let step = nextPartialResult
        return upstream.subscribe { element in
            let updated = accumulator.withLock { current -> State in
                let next = step(current, element)
                current = next
                return next
            }
            yield(updated)
        }
    }
}

// MARK: - FlatMap (Inner Signal & Inner Sequence) & SwitchLatest

public struct FlatMapSequenceSignal<Upstream: Signal, Segment: Sequence & Sendable>: Signal where Segment.Element: Sendable {
    public typealias Element = Segment.Element
    @usableFromInline let upstream: Upstream
    @usableFromInline let transform: @Sendable (Upstream.Element) -> Segment

    @inlinable
    public init(upstream: Upstream, transform: @escaping @Sendable (Upstream.Element) -> Segment) {
        self.upstream = upstream
        self.transform = transform
    }

    @inlinable
    @discardableResult
    public func subscribe(_ yield: @escaping @Sendable (Element) -> Void) -> any CancellableToken {
        let fn = transform
        return upstream.subscribe { element in
            for item in fn(element) {
                yield(item)
            }
        }
    }
}

public struct FlatMapSignal<Upstream: Signal, Inner: Signal>: Signal {
    public typealias Element = Inner.Element
    @usableFromInline let upstream: Upstream
    @usableFromInline let maxConcurrent: Int
    @usableFromInline let transform: @Sendable (Upstream.Element) -> Inner

    @inlinable
    public init(
        upstream: Upstream,
        maxConcurrent: Int = .max,
        transform: @escaping @Sendable (Upstream.Element) -> Inner
    ) {
        self.upstream = upstream
        self.maxConcurrent = max(1, maxConcurrent)
        self.transform = transform
    }

    @discardableResult
    public func subscribe(_ yield: @escaping @Sendable (Inner.Element) -> Void) -> any CancellableToken {
        let bag = SubscriptionBag()
        let activeInner = Mutex<[any CancellableToken]>([])
        let limit = maxConcurrent
        let fn = transform

        let outerToken = upstream.subscribe { outerVal in
            let inner = fn(outerVal)
            let evicted = activeInner.withLock { list -> Optional<any CancellableToken> in
                if list.count >= limit {
                    return list.removeFirst()
                }
                return .none
            }
            evicted?.cancel()
            let innerToken = inner.subscribe(yield)
            activeInner.withLock { list in
                list.append(innerToken)
            }
            bag.insert(innerToken)
        }
        bag.insert(outerToken)
        return bag
    }
}

/// Subscribes to the most recently emitted inner `Signal`, automatically cancelling the prior inner subscription.
public struct SwitchLatestSignal<Upstream: Signal, Inner: Signal>: Signal {
    public typealias Element = Inner.Element
    @usableFromInline let upstream: Upstream
    @usableFromInline let transform: @Sendable (Upstream.Element) -> Inner

    @inlinable
    public init(upstream: Upstream, transform: @escaping @Sendable (Upstream.Element) -> Inner) {
        self.upstream = upstream
        self.transform = transform
    }

    @discardableResult
    public func subscribe(_ yield: @escaping @Sendable (Inner.Element) -> Void) -> any CancellableToken {
        let state = Mutex<(cancelled: Bool, currentInner: Optional<any CancellableToken>)>((false, .none))
        let fn = transform

        let outerToken = upstream.subscribe { outerVal in
            let nextInner = fn(outerVal)
            let prev = state.withLock { s -> Optional<any CancellableToken> in
                let old = s.currentInner
                s.currentInner = .none
                return old
            }
            prev?.cancel()

            let newToken = nextInner.subscribe(yield)
            let cancelNewImmediately = state.withLock { s -> Bool in
                if s.cancelled {
                    return true
                }
                s.currentInner = .some(newToken)
                return false
            }
            if cancelNewImmediately {
                newToken.cancel()
            }
        }

        return SubscriptionToken {
            outerToken.cancel()
            let inner = state.withLock { s -> Optional<any CancellableToken> in
                s.cancelled = true
                let cur = s.currentInner
                s.currentInner = .none
                return cur
            }
            inner?.cancel()
        }
    }
}

// MARK: - Ref-Counted `0 <-> N` Multicast Share (`SharedSignal`)

@usableFromInline
final class SharedBroadcastHub<Upstream: Signal>: Sendable {
    @usableFromInline typealias Element = Upstream.Element

    private struct State {
        var nextID: UInt64 = 1
        var generation: UInt64 = 0
        var subscribers: [SubscriberSlot<Element>] = []
        var upstreamToken: Optional<any CancellableToken> = .none
        var latest: Optional<Element> = .none
        var emittedInGeneration: Bool = false
    }

    private let upstream: Upstream
    private let replay: Bool
    private let state = Mutex(State())

    @usableFromInline
    init(upstream: Upstream, replay: Bool) {
        self.upstream = upstream
        self.replay = replay
    }

    deinit {
        let token = state.withLock { $0.upstreamToken }
        token?.cancel()
    }

    @usableFromInline
    var subscriberCount: Int {
        state.withLock { $0.subscribers.count }
    }

    private final class SeedDeliveryGate: Sendable {
        let delivered = Mutex(false)
    }

    @usableFromInline
    func subscribe(_ yield: @escaping @Sendable (Element) -> Void) -> any CancellableToken {
        // When `replay == true`, guard initial seed delivery with `seedGate` so a concurrent live emission
        // can never be followed out-of-order by an older cached seed.
        let seedGate: Optional<SeedDeliveryGate> = replay ? SeedDeliveryGate() : .none
        let effectiveYield: @Sendable (Element) -> Void
        if let seedGate {
            effectiveYield = { element in
                seedGate.delivered.withLock { flag in
                    flag = true
                }
                yield(element)
            }
        } else {
            effectiveYield = yield
        }

        let registration = state.withLock { s -> (
            id: UInt64,
            startGen: Optional<UInt64>,
            cachedForJoiner: Optional<Element>,
            priorSeed: Optional<Element>
        ) in
            let id = s.nextID
            s.nextID &+= 1
            let wasEmpty = s.subscribers.isEmpty
            s.subscribers.append(SubscriberSlot(id: id, yield: effectiveYield))
            if wasEmpty {
                s.generation &+= 1
                s.emittedInGeneration = false
                return (id, .some(s.generation), .none, replay ? s.latest : .none)
            }
            return (id, .none, replay ? s.latest : .none, .none)
        }

        let token = SubscriptionToken { [weak self] in
            self?.unsubscribe(id: registration.id)
        }

        switch registration.startGen {
        case .some(let gen):
            let upToken = upstream.subscribe { [weak self] element in
                self?.broadcast(element, generation: gen)
            }
            let (orphanToken, fallbackSeed) = state.withLock { s -> (Optional<any CancellableToken>, Optional<Element>) in
                guard s.generation == gen, !s.subscribers.isEmpty else {
                    return (.some(upToken), .none)
                }
                s.upstreamToken = .some(upToken)
                let seed: Optional<Element> = (!s.emittedInGeneration && replay) ? registration.priorSeed : .none
                return (.none, seed)
            }
            orphanToken?.cancel()
            if let fallbackSeed, let seedGate {
                let shouldEmitFallback = seedGate.delivered.withLock { flag -> Bool in
                    guard !flag else { return false }
                    flag = true
                    return true
                }
                if shouldEmitFallback {
                    yield(fallbackSeed)
                }
            }
        case .none:
            if let cached = registration.cachedForJoiner {
                if let seedGate {
                    let shouldEmitCached = seedGate.delivered.withLock { flag -> Bool in
                        guard !flag else { return false }
                        flag = true
                        return true
                    }
                    if shouldEmitCached {
                        yield(cached)
                    }
                } else {
                    yield(cached)
                }
            }
        }

        return token
    }

    private func broadcast(_ element: Element, generation: UInt64) {
        let snapshot = state.withLock { s -> Optional<[SubscriberSlot<Element>]> in
            guard s.generation == generation, !s.subscribers.isEmpty else {
                return .none
            }
            if replay {
                s.latest = .some(element)
            }
            s.emittedInGeneration = true
            return .some(s.subscribers)
        }
        guard let snapshot else { return }
        for sub in snapshot {
            sub.yield(element)
        }
    }

    private func unsubscribe(id: UInt64) {
        let tokenToCancel = state.withLock { s -> Optional<any CancellableToken> in
            s.subscribers.removeAll { $0.id == id }
            guard s.subscribers.isEmpty else { return .none }
            s.generation &+= 1
            s.emittedInGeneration = false
            let token = s.upstreamToken
            s.upstreamToken = .none
            return token
        }
        tokenToCancel?.cancel()
    }
}

/// Multicast wrapper sharing a single ref-counted (`0 <-> N`) subscription to `Upstream` across all subscribers.
/// When `replay` is `true`, late/re-joining subscribers synchronously receive the latest cached value inside `subscribe(_:)`.
public struct SharedSignal<Upstream: Signal>: Signal {
    public typealias Element = Upstream.Element
    public let upstream: Upstream
    public let replay: Bool
    @usableFromInline let hub: SharedBroadcastHub<Upstream>

    @inlinable
    public init(upstream: Upstream, replay: Bool = false) {
        self.upstream = upstream
        self.replay = replay
        self.hub = SharedBroadcastHub(upstream: upstream, replay: replay)
    }

    public var subscriberCount: Int {
        hub.subscriberCount
    }

    @inlinable
    @discardableResult
    public func subscribe(_ yield: @escaping @Sendable (Element) -> Void) -> any CancellableToken {
        hub.subscribe(yield)
    }
}

// MARK: - Merge (2-Arity & Homogeneous Collection)

public struct MergeSignal<Element: Sendable>: Signal {
    @usableFromInline let sources: [AnySignal<Element>]

    public init<S: Sequence>(_ signals: S) where S.Element: Signal, S.Element.Element == Element {
        self.sources = signals.map { $0.eraseToAnySignal() }
    }

    @discardableResult
    public func subscribe(_ yield: @escaping @Sendable (Element) -> Void) -> any CancellableToken {
        guard !sources.isEmpty else {
            return EmptySubscriptionToken.shared
        }
        let tokens = sources.map { $0.subscribe(yield) }
        return SubscriptionBag(tokens)
    }
}

@inlinable
public func merge<A: Signal, B: Signal>(
    _ a: A,
    _ b: B
) -> MergeSignal<A.Element> where A.Element == B.Element {
    MergeSignal([a.eraseToAnySignal(), b.eraseToAnySignal()])
}

@inlinable
public func merge<C: Collection>(
    _ signals: C
) -> MergeSignal<C.Element.Element> where C.Element: Signal {
    MergeSignal(signals)
}

// MARK: - CombineLatest (2-Arity, 3-Arity, 4-Arity & Homogeneous Collection)

public struct CombineLatest2Signal<A: Signal, B: Signal>: Signal {
    public typealias Element = (A.Element, B.Element)
    @usableFromInline let a: A
    @usableFromInline let b: B

    @inlinable
    public init(_ a: A, _ b: B) {
        self.a = a
        self.b = b
    }

    @discardableResult
    public func subscribe(_ yield: @escaping @Sendable ((A.Element, B.Element)) -> Void) -> any CancellableToken {
        let latest = Mutex<(Optional<A.Element>, Optional<B.Element>)>((.none, .none))
        let tokA = a.subscribe { va in
            let pair = latest.withLock { s -> Optional<(A.Element, B.Element)> in
                s.0 = .some(va)
                if let vb = s.1 { return (va, vb) }
                return .none
            }
            if let pair { yield(pair) }
        }
        let tokB = b.subscribe { vb in
            let pair = latest.withLock { s -> Optional<(A.Element, B.Element)> in
                s.1 = .some(vb)
                if let va = s.0 { return (va, vb) }
                return .none
            }
            if let pair { yield(pair) }
        }
        return SubscriptionBag([tokA, tokB])
    }
}

public struct CombineLatest3Signal<A: Signal, B: Signal, C: Signal>: Signal {
    public typealias Element = (A.Element, B.Element, C.Element)
    @usableFromInline let a: A
    @usableFromInline let b: B
    @usableFromInline let c: C

    @inlinable
    public init(_ a: A, _ b: B, _ c: C) {
        self.a = a
        self.b = b
        self.c = c
    }

    @discardableResult
    public func subscribe(_ yield: @escaping @Sendable ((A.Element, B.Element, C.Element)) -> Void) -> any CancellableToken {
        let latest = Mutex<(Optional<A.Element>, Optional<B.Element>, Optional<C.Element>)>((.none, .none, .none))
        let tokA = a.subscribe { va in
            let triple = latest.withLock { s -> Optional<(A.Element, B.Element, C.Element)> in
                s.0 = .some(va)
                if let vb = s.1, let vc = s.2 { return (va, vb, vc) }
                return .none
            }
            if let triple { yield(triple) }
        }
        let tokB = b.subscribe { vb in
            let triple = latest.withLock { s -> Optional<(A.Element, B.Element, C.Element)> in
                s.1 = .some(vb)
                if let va = s.0, let vc = s.2 { return (va, vb, vc) }
                return .none
            }
            if let triple { yield(triple) }
        }
        let tokC = c.subscribe { vc in
            let triple = latest.withLock { s -> Optional<(A.Element, B.Element, C.Element)> in
                s.2 = .some(vc)
                if let va = s.0, let vb = s.1 { return (va, vb, vc) }
                return .none
            }
            if let triple { yield(triple) }
        }
        return SubscriptionBag([tokA, tokB, tokC])
    }
}

public struct CombineLatest4Signal<A: Signal, B: Signal, C: Signal, D: Signal>: Signal {
    public typealias Element = (A.Element, B.Element, C.Element, D.Element)
    @usableFromInline let a: A
    @usableFromInline let b: B
    @usableFromInline let c: C
    @usableFromInline let d: D

    @inlinable
    public init(_ a: A, _ b: B, _ c: C, _ d: D) {
        self.a = a
        self.b = b
        self.c = c
        self.d = d
    }

    @discardableResult
    public func subscribe(
        _ yield: @escaping @Sendable ((A.Element, B.Element, C.Element, D.Element)) -> Void
    ) -> any CancellableToken {
        let latest = Mutex<(
            Optional<A.Element>,
            Optional<B.Element>,
            Optional<C.Element>,
            Optional<D.Element>
        )>((.none, .none, .none, .none))
        let tokA = a.subscribe { va in
            let quad = latest.withLock { s -> Optional<(A.Element, B.Element, C.Element, D.Element)> in
                s.0 = .some(va)
                if let vb = s.1, let vc = s.2, let vd = s.3 { return (va, vb, vc, vd) }
                return .none
            }
            if let quad { yield(quad) }
        }
        let tokB = b.subscribe { vb in
            let quad = latest.withLock { s -> Optional<(A.Element, B.Element, C.Element, D.Element)> in
                s.1 = .some(vb)
                if let va = s.0, let vc = s.2, let vd = s.3 { return (va, vb, vc, vd) }
                return .none
            }
            if let quad { yield(quad) }
        }
        let tokC = c.subscribe { vc in
            let quad = latest.withLock { s -> Optional<(A.Element, B.Element, C.Element, D.Element)> in
                s.2 = .some(vc)
                if let va = s.0, let vb = s.1, let vd = s.3 { return (va, vb, vc, vd) }
                return .none
            }
            if let quad { yield(quad) }
        }
        let tokD = d.subscribe { vd in
            let quad = latest.withLock { s -> Optional<(A.Element, B.Element, C.Element, D.Element)> in
                s.3 = .some(vd)
                if let va = s.0, let vb = s.1, let vc = s.2 { return (va, vb, vc, vd) }
                return .none
            }
            if let quad { yield(quad) }
        }
        return SubscriptionBag([tokA, tokB, tokC, tokD])
    }
}

/// Combines a homogeneous collection of `Signal`s, emitting a complete `[Upstream.Element]` snapshot
/// whenever all signals have produced at least one value and any upstream subsequently updates.
public struct CombinedCollectionSignal<Upstream: Signal>: Signal {
    public typealias Element = [Upstream.Element]
    @usableFromInline let sources: [Upstream]

    @inlinable
    public init<C: Collection>(_ signals: C) where C.Element == Upstream {
        self.sources = Array(signals)
    }

    @discardableResult
    public func subscribe(_ yield: @escaping @Sendable ([Upstream.Element]) -> Void) -> any CancellableToken {
        let count = sources.count
        guard count > 0 else {
            yield([])
            return EmptySubscriptionToken.shared
        }
        let state = Mutex<(values: [Optional<Upstream.Element>], filled: Int)>((
            Array(repeating: .none, count: count),
            0
        ))
        var tokens: [any CancellableToken] = []
        tokens.reserveCapacity(count)
        for (index, source) in sources.enumerated() {
            let tok = source.subscribe { value in
                let snapshot = state.withLock { s -> Optional<[Upstream.Element]> in
                    if s.values[index] == nil {
                        s.filled += 1
                    }
                    s.values[index] = .some(value)
                    guard s.filled == count else { return .none }
                    return s.values.compactMap { $0 }
                }
                if let snapshot {
                    yield(snapshot)
                }
            }
            tokens.append(tok)
        }
        return SubscriptionBag(tokens)
    }
}

@inlinable
public func combineLatest<A: Signal, B: Signal>(
    _ a: A,
    _ b: B
) -> CombineLatest2Signal<A, B> {
    CombineLatest2Signal(a, b)
}

@inlinable
public func combineLatest<A: Signal, B: Signal, C: Signal>(
    _ a: A,
    _ b: B,
    _ c: C
) -> CombineLatest3Signal<A, B, C> {
    CombineLatest3Signal(a, b, c)
}

@inlinable
public func combineLatest<A: Signal, B: Signal, C: Signal, D: Signal>(
    _ a: A,
    _ b: B,
    _ c: C,
    _ d: D
) -> CombineLatest4Signal<A, B, C, D> {
    CombineLatest4Signal(a, b, c, d)
}

@inlinable
public func combineLatest<C: Collection>(
    _ signals: C
) -> CombinedCollectionSignal<C.Element> where C.Element: Signal {
    CombinedCollectionSignal(signals)
}

// MARK: - HandleEvents (Voice Slot Lifecycle & Telemetry Hooks)

public struct HandleEventsSignal<Upstream: Signal>: Signal {
    public typealias Element = Upstream.Element
    @usableFromInline let upstream: Upstream
    @usableFromInline let onSubscribe: Optional<@Sendable () -> Void>
    @usableFromInline let onValue: Optional<@Sendable (Element) -> Void>
    @usableFromInline let onCancel: Optional<@Sendable () -> Void>

    @inlinable
    public init(
        upstream: Upstream,
        onSubscribe: Optional<@Sendable () -> Void> = .none,
        onValue: Optional<@Sendable (Element) -> Void> = .none,
        onCancel: Optional<@Sendable () -> Void> = .none
    ) {
        self.upstream = upstream
        self.onSubscribe = onSubscribe
        self.onValue = onValue
        self.onCancel = onCancel
    }

    @discardableResult
    public func subscribe(_ yield: @escaping @Sendable (Element) -> Void) -> any CancellableToken {
        onSubscribe?()
        let valueHook = onValue
        let cancelHook = onCancel
        let innerToken = upstream.subscribe { element in
            valueHook?(element)
            yield(element)
        }
        guard let cancelHook else {
            return innerToken
        }
        return SubscriptionToken {
            innerToken.cancel()
            cancelHook()
        }
    }
}

// MARK: - Allocation-Free Indexed Repeat Sequence

public struct IndexedRepeatSequence<Element: Sendable>: Sequence, Sendable {
    public let element: Element
    public let count: Int

    @inlinable
    public init(element: Element, count: Int) {
        self.element = element
        self.count = Swift.max(0, count)
    }

    public struct Iterator: IteratorProtocol {
        @usableFromInline let element: Element
        @usableFromInline let count: Int
        @usableFromInline var index: Int = 0

        @inlinable
        init(element: Element, count: Int) {
            self.element = element
            self.count = count
        }

        @inlinable
        public mutating func next() -> Optional<(Int, Element)> {
            guard index < count else { return .none }
            defer { index += 1 }
            return (index, element)
        }
    }

    @inlinable
    public func makeIterator() -> Iterator {
        Iterator(element: element, count: count)
    }
}

// MARK: - Fluent Combinator Extensions (Including MUTE Channel Broadcast & Keyed Subscript)

extension Signal {
    @inlinable
    public func map<Output: Sendable>(
        _ transform: @escaping @Sendable (Element) -> Output
    ) -> MapSignal<Self, Output> {
        MapSignal(upstream: self, transform: transform)
    }

    @inlinable
    public func compactMap<Output: Sendable>(
        _ transform: @escaping @Sendable (Element) -> Optional<Output>
    ) -> CompactMapSignal<Self, Output> {
        CompactMapSignal(upstream: self, transform: transform)
    }

    @inlinable
    public func filter(
        _ isIncluded: @escaping @Sendable (Element) -> Bool
    ) -> FilterSignal<Self> {
        FilterSignal(upstream: self, isIncluded: isIncluded)
    }

    @inlinable
    public func removeDuplicates(
        by predicate: @escaping @Sendable (Element, Element) -> Bool
    ) -> RemoveDuplicatesSignal<Self> {
        RemoveDuplicatesSignal(upstream: self, by: predicate)
    }

    @inlinable
    public func scan<State: Sendable>(
        _ initialResult: State,
        _ nextPartialResult: @escaping @Sendable (State, Element) -> State
    ) -> ScanSignal<Self, State> {
        ScanSignal(upstream: self, initialResult: initialResult, nextPartialResult: nextPartialResult)
    }

    @inlinable
    public func flatMap<Inner: Signal>(
        maxConcurrent: Int = .max,
        _ transform: @escaping @Sendable (Element) -> Inner
    ) -> FlatMapSignal<Self, Inner> {
        FlatMapSignal(upstream: self, maxConcurrent: maxConcurrent, transform: transform)
    }

    @inlinable
    public func flatMapSequence<Segment: Sequence & Sendable>(
        _ transform: @escaping @Sendable (Element) -> Segment
    ) -> FlatMapSequenceSignal<Self, Segment> where Segment.Element: Sendable {
        FlatMapSequenceSignal(upstream: self, transform: transform)
    }

    @inlinable
    public func switchLatest<Inner: Signal>(
        _ transform: @escaping @Sendable (Element) -> Inner
    ) -> SwitchLatestSignal<Self, Inner> {
        SwitchLatestSignal(upstream: self, transform: transform)
    }

    /// Share a single ref-counted (`0 <-> N`) subscription to this signal across multiple downstream subscribers.
    @inlinable
    public func share(replay: Bool = false) -> SharedSignal<Self> {
        SharedSignal(upstream: self, replay: replay)
    }

    @inlinable
    public func combineLatest<Other: Signal>(
        _ other: Other
    ) -> CombineLatest2Signal<Self, Other> {
        CombineLatest2Signal(self, other)
    }

    @inlinable
    public func combineLatest<B: Signal, C: Signal>(
        _ b: B,
        _ c: C
    ) -> CombineLatest3Signal<Self, B, C> {
        CombineLatest3Signal(self, b, c)
    }

    @inlinable
    public func combineLatest<B: Signal, C: Signal, D: Signal>(
        _ b: B,
        _ c: C,
        _ d: D
    ) -> CombineLatest4Signal<Self, B, C, D> {
        CombineLatest4Signal(self, b, c, d)
    }

    @inlinable
    public func merge<Other: Signal>(
        with other: Other
    ) -> MergeSignal<Element> where Other.Element == Element {
        MergeSignal([self.eraseToAnySignal(), other.eraseToAnySignal()])
    }

    @inlinable
    public func handleEvents(
        onSubscribe: Optional<@Sendable () -> Void> = .none,
        onValue: Optional<@Sendable (Element) -> Void> = .none,
        onCancel: Optional<@Sendable () -> Void> = .none
    ) -> HandleEventsSignal<Self> {
        HandleEventsSignal(upstream: self, onSubscribe: onSubscribe, onValue: onValue, onCancel: onCancel)
    }

    /// Broadcast each emitted value across `0..<count` indexed channels `(channelIndex, element)`.
    @inlinable
    public func `repeat`(count: Int) -> FlatMapSequenceSignal<Self, IndexedRepeatSequence<Element>> {
        let n = max(0, count)
        return flatMapSequence { value in
            IndexedRepeatSequence(element: value, count: n)
        }
    }

    /// Demultiplex a `(Key, Value)` control bus down to a single key/voice index.
    @inlinable
    public subscript<Key: Equatable & Sendable, Value: Sendable>(
        _ key: Key
    ) -> CompactMapSignal<Self, Value> where Element == (Key, Value) {
        compactMap { k, v in
            k == key ? .some(v) : .none
        }
    }
}

extension Signal where Element: Equatable {
    @inlinable
    public func removeDuplicates() -> RemoveDuplicatesSignal<Self> {
        RemoveDuplicatesSignal(upstream: self, by: { $0 == $1 })
    }
}

/// Synchronously broadcast a static element across `0..<count` indexed channels `(channelIndex, element)`.
@inlinable
public func `repeat`<Element: Sendable>(
    _ element: Element,
    count: Int
) -> SequenceSignal<IndexedRepeatSequence<Element>> {
    SequenceSignal(IndexedRepeatSequence(element: element, count: count))
}
