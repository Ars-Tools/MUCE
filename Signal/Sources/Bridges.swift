//
//  Bridges.swift
//  MUCE.Signal — Pure Swift Concurrency (`AsyncSequence`) & `Observation` Bridges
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
