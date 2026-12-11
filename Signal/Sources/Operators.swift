//
//  Operators.swift
//  MUCE.Signal — Stateless Symbolic Combinators with Per-Instance Subscription State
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

// MARK: - Merge & CombineLatest

public struct MergeSignal<Element: Sendable>: Signal {
    @usableFromInline let sources: [AnySignal<Element>]

    public init<S: Sequence>(_ signals: S) where S.Element: Signal, S.Element.Element == Element {
        self.sources = signals.map { $0.eraseToAnySignal() }
    }

    @discardableResult
    public func subscribe(_ yield: @escaping @Sendable (Element) -> Void) -> any CancellableToken {
        let tokens = sources.map { $0.subscribe(yield) }
        return SubscriptionBag(tokens)
    }
}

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
    public func `repeat`(count: Int) -> some Signal<(Int, Element)> {
        let n = max(0, count)
        return flatMapSequence { value in
            (0..<n).map { ($0, value) }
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
public func `repeat`<Element: Sendable>(_ element: Element, count: Int) -> some Signal<(Int, Element)> {
    let n = max(0, count)
    return (0..<n).map { ($0, element) }.signal
}
