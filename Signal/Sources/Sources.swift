//
//  Sources.swift
//  MUCE.Signal — Synchronous Constants, Sequences, Multicast Relay & Stateful Property
//

import Synchronization

/// A symbolic signal that emits nothing and completes immediately with zero allocation.
public struct EmptySignal<Element: Sendable>: Signal {
    @inlinable
    public init() {}

    @inlinable
    @discardableResult
    public func subscribe(_ yield: @escaping @Sendable (Element) -> Void) -> any CancellableToken {
        EmptySubscriptionToken.shared
    }
}

/// A symbolic signal that synchronously emits a single constant value upon every `subscribe` call.
public struct JustSignal<Element: Sendable>: Signal {
    public let value: Element

    @inlinable
    public init(_ value: Element) {
        self.value = value
    }

    @inlinable
    @discardableResult
    public func subscribe(_ yield: @escaping @Sendable (Element) -> Void) -> any CancellableToken {
        yield(value)
        return EmptySubscriptionToken.shared
    }
}

/// A symbolic signal that synchronously emits every element of `elements` upon each `subscribe` call.
public struct SequenceSignal<Elements: Sequence & Sendable>: Signal where Elements.Element: Sendable {
    public typealias Element = Elements.Element
    public let elements: Elements

    @inlinable
    public init(_ elements: Elements) {
        self.elements = elements
    }

    @inlinable
    @discardableResult
    public func subscribe(_ yield: @escaping @Sendable (Element) -> Void) -> any CancellableToken {
        for element in elements {
            yield(element)
        }
        return EmptySubscriptionToken.shared
    }
}

extension Sequence where Self: Sendable, Element: Sendable {
    /// View this `Sendable` sequence as a synchronous `Signal` that replays its elements to every subscriber.
    @inlinable
    public var signal: SequenceSignal<Self> {
        SequenceSignal(self)
    }
}

/// Thread-safe, zero-backpressure multicast event emitter (replaces `Combine.PassthroughSubject<Element, Never>`).
/// Safe to share across polyphonic voice instances, UI controls, MIDI/OSC routers, and DSP triggers.
public final class Relay<Element: Sendable>: Signal {
    private struct State {
        var nextID: UInt64 = 1
        var isFinished: Bool = false
        var subscribers: [(id: UInt64, yield: @Sendable (Element) -> Void)] = []
    }

    private let state = Mutex(State())

    public init() {}

    /// Broadcast `element` synchronously to all active subscribers in registration order.
    public func send(_ element: Element) {
        let targets = state.withLock { s -> [@Sendable (Element) -> Void] in
            guard !s.isFinished else { return [] }
            return s.subscribers.map(\.yield)
        }
        for listener in targets {
            listener(element)
        }
    }

    /// Permanently close the relay and release all subscriber closures.
    public func finish() {
        state.withLock { s in
            s.isFinished = true
            s.subscribers.removeAll()
        }
    }

    public var subscriberCount: Int {
        state.withLock { $0.subscribers.count }
    }

    @discardableResult
    public func subscribe(_ yield: @escaping @Sendable (Element) -> Void) -> any CancellableToken {
        let assignedID: UInt64? = state.withLock { s in
            guard !s.isFinished else { return nil }
            let id = s.nextID
            s.nextID &+= 1
            s.subscribers.append((id: id, yield: yield))
            return id
        }
        guard let id = assignedID else {
            return EmptySubscriptionToken.shared
        }
        return SubscriptionToken { [weak self] in
            self?.state.withLock { s in
                s.subscribers.removeAll { $0.id == id }
            }
        }
    }
}

/// Thread-safe multicast observable value box (replaces `Combine.CurrentValueSubject<Element, Never>`).
/// Synchronously delivers its current `value` inside `subscribe(_:)` before returning, guaranteeing
/// Sample-0 readiness for newly spawned DSP render closures, then multicasts all subsequent updates.
public final class Property<Element: Sendable>: Signal {
    private struct State {
        var current: Element
        var nextID: UInt64 = 1
        var subscribers: [(id: UInt64, yield: @Sendable (Element) -> Void)] = []
    }

    private let state: Mutex<State>

    public init(_ initialValue: Element) {
        self.state = Mutex(State(current: initialValue))
    }

    /// Read or update the current value (setting broadcasts to all active subscribers).
    public var value: Element {
        get {
            state.withLock { $0.current }
        }
        set {
            send(newValue)
        }
    }

    /// Store `newValue` and broadcast synchronously to all active subscribers.
    public func send(_ newValue: Element) {
        let targets = state.withLock { s -> [@Sendable (Element) -> Void] in
            s.current = newValue
            return s.subscribers.map(\.yield)
        }
        for listener in targets {
            listener(newValue)
        }
    }

    /// Atomically mutate the stored value and broadcast the resulting value.
    @discardableResult
    public func modify(_ body: (inout Element) -> Void) -> Element {
        let (updated, targets) = state.withLock { s -> (Element, [@Sendable (Element) -> Void]) in
            body(&s.current)
            return (s.current, s.subscribers.map(\.yield))
        }
        for listener in targets {
            listener(updated)
        }
        return updated
    }

    @discardableResult
    public func subscribe(_ yield: @escaping @Sendable (Element) -> Void) -> any CancellableToken {
        let (initial, id) = state.withLock { s -> (Element, UInt64) in
            let id = s.nextID
            s.nextID &+= 1
            s.subscribers.append((id: id, yield: yield))
            return (s.current, id)
        }
        yield(initial)
        return SubscriptionToken { [weak self] in
            self?.state.withLock { s in
                s.subscribers.removeAll { $0.id == id }
            }
        }
    }
}
