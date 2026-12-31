//
//  Signal.swift
//  MUCE.Signal — Symbolic, Multi-Instance Reactive Control & Event Signal Primitive
//

import Synchronization

/// Lifecycle handle for an active `Signal` subscription.
/// Automatically cancels the underlying subscription upon deallocation (`RAII`)
/// or when `cancel()` is invoked explicitly.
public protocol CancellableToken: AnyObject, Sendable {
    func cancel()
}

/// Internal subscriber entry stored inside COW `[SubscriberSlot<Element>]` arrays
/// so `send` / broadcast takes an `O(1)` refcount snapshot without heap allocation.
@usableFromInline
struct SubscriberSlot<Element: Sendable>: Sendable {
    @usableFromInline let id: UInt64
    @usableFromInline let yield: @Sendable (Element) -> Void

    @inlinable
    init(id: UInt64, yield: @escaping @Sendable (Element) -> Void) {
        self.id = id
        self.yield = yield
    }
}

/// Zero-allocation singleton token returned by synchronous one-shot or empty signals.
public final class EmptySubscriptionToken: CancellableToken {
    public static let shared = EmptySubscriptionToken()
    private init() {}
    @inlinable
    public func cancel() {}
}

/// Thread-safe, idempotent RAII subscription token executing a cleanup closure at most once.
public final class SubscriptionToken: CancellableToken {
    private let onCancel: Mutex<Optional<@Sendable () -> Void>>

    public init(_ cancel: @escaping @Sendable () -> Void) {
        self.onCancel = Mutex(.some(cancel))
    }

    public func cancel() {
        let action = onCancel.withLock { slot -> Optional<@Sendable () -> Void> in
            defer { slot = .none }
            return slot
        }
        action?()
    }

    deinit {
        cancel()
    }
}

/// Groups multiple subscription tokens into a single lifetime handle (e.g. for `combineLatest`, `merge`, or voice bags).
public final class SubscriptionBag: CancellableToken {
    private let state: Mutex<(cancelled: Bool, tokens: [any CancellableToken])>

    public init(_ tokens: [any CancellableToken] = []) {
        self.state = Mutex((false, tokens))
    }

    public func insert(_ token: any CancellableToken) {
        let shouldCancelImmediately = state.withLock { s -> Bool in
            if s.cancelled {
                return true
            }
            s.tokens.append(token)
            return false
        }
        if shouldCancelImmediately {
            token.cancel()
        }
    }

    public func cancel() {
        let extracted = state.withLock { s -> [any CancellableToken] in
            s.cancelled = true
            let copy = s.tokens
            s.tokens.removeAll()
            return copy
        }
        for token in extracted {
            token.cancel()
        }
    }

    deinit {
        cancel()
    }
}

/// A stateless/symbolic reactive signal description (`Sendable` value or multicast source)
/// that can be instantiated into arbitrarily many independent subscriptions (e.g. polyphonic DSP voices).
///
/// Sources holding a constant or current value invoke `yield` synchronously inside `subscribe(_:)`
/// before returning, guaranteeing deterministic Sample-0 initialization without async `Task` hops.
public protocol Signal<Element>: Sendable {
    associatedtype Element: Sendable

    /// Instantiate an independent live subscription and return its RAII lifetime token.
    @discardableResult
    func subscribe(_ yield: @escaping @Sendable (Element) -> Void) -> any CancellableToken
}

extension Signal {
    /// Alias matching `Combine.Publisher.sink` call-sites for ergonomic migration.
    @inlinable
    @discardableResult
    public func sink(_ receiveValue: @escaping @Sendable (Element) -> Void) -> any CancellableToken {
        subscribe(receiveValue)
    }

    /// Erase the concrete symbolic `Signal` type while preserving `Sendable` value semantics.
    @inlinable
    public func eraseToAnySignal() -> AnySignal<Element> {
        if let already = self as? AnySignal<Element> {
            return already
        }
        return AnySignal(self)
    }
}

/// Value-semantic type-erased wrapper around any `Signal<Element>`.
public struct AnySignal<Element: Sendable>: Signal {
    @usableFromInline
    let box: @Sendable (@escaping @Sendable (Element) -> Void) -> any CancellableToken

    @inlinable
    public init<S: Signal>(_ base: S) where S.Element == Element {
        self.box = { yield in base.subscribe(yield) }
    }

    @inlinable
    public init(_ subscribeImpl: @escaping @Sendable (@escaping @Sendable (Element) -> Void) -> any CancellableToken) {
        self.box = subscribeImpl
    }

    @inlinable
    @discardableResult
    public func subscribe(_ yield: @escaping @Sendable (Element) -> Void) -> any CancellableToken {
        box(yield)
    }
}
