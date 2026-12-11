//
//  Bridges.swift
//  MUCE.Signal — Swift Concurrency (`AsyncSequence`), `Observation`, and `AudioToolbox` Bridges
//

import Observation
import Synchronization

#if canImport(AudioToolbox)
@preconcurrency import AudioToolbox
#endif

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

// MARK: - `AsyncSequence` -> `Signal`

public struct AsyncSequenceSignal<Base: AsyncSequence & Sendable>: Signal where Base.Element: Sendable, Base.Failure == Never {
    public typealias Element = Base.Element
    public let base: Base
    public let priority: Optional<TaskPriority>

    public init(_ base: Base, priority: Optional<TaskPriority> = .none) {
        self.base = base
        self.priority = priority
    }

    @discardableResult
    public func subscribe(_ yield: @escaping @Sendable (Element) -> Void) -> any CancellableToken {
        let seq = base
        let task = Task(priority: priority) {
            for await element in seq {
                guard !Task.isCancelled else { break }
                yield(element)
            }
        }
        return SubscriptionToken {
            task.cancel()
        }
    }
}

extension AsyncSequence where Self: Sendable, Element: Sendable, Failure == Never {
    /// Bridge an `AsyncSequence` into a symbolic `Signal` (each `subscribe` starts an independent task).
    public var signal: AsyncSequenceSignal<Self> {
        AsyncSequenceSignal(self)
    }
}

// MARK: - `@Observable` (`Observation.Observations`) -> `Signal`

/// Observes an `@Observable` expression, delivering the current value **synchronously** upon `subscribe(_:)`
/// (ensuring Sample-0 DSP readiness) followed by transactional updates via `Observation.Observations`.
public struct ObservingSignal<Element: Sendable>: Signal {
    public let read: @Sendable () -> Element

    public init(_ read: @escaping @Sendable () -> Element) {
        self.read = read
    }

    @discardableResult
    public func subscribe(_ yield: @escaping @Sendable (Element) -> Void) -> any CancellableToken {
        let reader = read
        // 1. Synchronous initial seed for Sample-0 determinism
        yield(reader())

        // 2. Transactional push updates via Swift stdlib `Observation.Observations`
        let skippedFirst = Mutex(false)
        let task = Task {
            for await next in Observations(reader) {
                guard !Task.isCancelled else { break }
                let shouldEmit = skippedFirst.withLock { seen -> Bool in
                    if !seen {
                        seen = true
                        return false
                    }
                    return true
                }
                if shouldEmit {
                    yield(next)
                }
            }
        }
        return SubscriptionToken {
            task.cancel()
        }
    }
}

// MARK: - `AudioToolbox.AUParameter` Canonical `Signal<AUValue>` Conformance

#if canImport(AudioToolbox)
extension AUParameter: @retroactive @unchecked Sendable {}

/// Multiplexes a single `AUParameterObserverToken` across arbitrarily many `Signal` subscribers
/// (e.g. 88 polyphonic DSP voices + UI controls) and removes the CoreAudio observer when the last subscriber cancels.
private final class AUParameterSignalHub: Sendable {
    private struct Entry {
        weak var parameter: AUParameter?
        var tokenBits: Int = 0
        var nextSubID: UInt64 = 1
        var subscribers: [(id: UInt64, yield: @Sendable (AUValue) -> Void)] = []
    }

    static let shared = AUParameterSignalHub()
    private let table = Mutex<[ObjectIdentifier: Entry]>([:])

    func addSubscriber(
        to param: AUParameter,
        yield: @escaping @Sendable (AUValue) -> Void
    ) -> any CancellableToken {
        let key = ObjectIdentifier(param)
        let subID: UInt64 = table.withLock { map in
            if var existing = map[key], existing.parameter != nil {
                let id = existing.nextSubID
                existing.nextSubID &+= 1
                existing.subscribers.append((id: id, yield: yield))
                map[key] = existing
                return id
            } else {
                let id: UInt64 = 1
                var fresh = Entry(parameter: param, tokenBits: 0, nextSubID: 2, subscribers: [(id: id, yield: yield)])
                let tok = param.token(byAddingParameterObserver: { [weak self] _, newValue in
                    self?.broadcast(key: key, value: newValue)
                })
                fresh.tokenBits = Int(bitPattern: tok)
                map[key] = fresh
                return id
            }
        }

        return SubscriptionToken { [weak self] in
            self?.removeSubscriber(key: key, subID: subID)
        }
    }

    private func broadcast(key: ObjectIdentifier, value: AUValue) {
        let listeners = table.withLock { map -> [@Sendable (AUValue) -> Void] in
            guard let entry = map[key] else { return [] }
            return entry.subscribers.map(\.yield)
        }
        for fn in listeners {
            fn(value)
        }
    }

    private func removeSubscriber(key: ObjectIdentifier, subID: UInt64) {
        let toRemove: (AUParameter, Int)? = table.withLock { map in
            guard var entry = map[key] else { return nil }
            entry.subscribers.removeAll { $0.id == subID }
            if entry.subscribers.isEmpty {
                map.removeValue(forKey: key)
                if let p = entry.parameter, entry.tokenBits != 0 {
                    return (p, entry.tokenBits)
                }
                return nil
            } else {
                map[key] = entry
                return nil
            }
        }
        if let pair = toRemove, let tok = AUParameterObserverToken(bitPattern: pair.1) {
            pair.0.removeParameterObserver(tok)
        }
    }
}

extension AUParameter: Signal {
    public typealias Element = AUValue

    /// Subscribes to `AUParameter` changes via a shared multiplexed `AUParameterObserverToken` with zero KVO or `Combine`.
    /// Synchronously delivers `self.value` first so newly instantiated DSP voices start with exact Sample-0 values.
    @discardableResult
    public func subscribe(_ yield: @escaping @Sendable (AUValue) -> Void) -> any CancellableToken {
        yield(self.value)
        return AUParameterSignalHub.shared.addSubscriber(to: self, yield: yield)
    }
}
#endif
