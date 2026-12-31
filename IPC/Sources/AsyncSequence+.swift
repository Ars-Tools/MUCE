//
//  AsyncSequence+.swift
//  MUCE
//
//  Created by Kota on 4/3/R7.
//
import Synchronization

extension AsyncSequence where Element == Void, Failure == Never {
	public var await: Element {
		get async {
			for await () in self where !Task.isCancelled {}
		}
	}
}
extension AsyncSequence where Element == Void {
	public var await: Element {
		get async throws (Failure) {
			for try await () in self where !Task.isCancelled {}
		}
	}
}

@usableFromInline
final class BroadcastAsyncHub<Source: AsyncSequence & Sendable>: Sendable {
	private struct Box: @unchecked Sendable {
		let value: Source.Element
	}
	private struct State {
		var nextID: UInt64 = 1
		var terminalError: (any Error)? = nil
		var isFinished: Bool = false
		var continuations: [(id: UInt64, cont: AsyncThrowingStream<Box, any Error>.Continuation)] = []
		var pumpTask: Task<Void, Never>? = nil
	}

	private let state = Mutex(State())

	@usableFromInline
	init(source: Source) {
		let task = Task { [weak self] in
			do {
				for try await value in source {
					guard let self else { break }
					self.emit(value)
				}
				self?.complete(error: nil)
			} catch {
				self?.complete(error: error)
			}
		}
		state.withLock { $0.pumpTask = task }
	}

	deinit {
		let task = state.withLock { $0.pumpTask }
		task?.cancel()
	}

	private func emit(_ value: Source.Element) {
		let boxed = Box(value: value)
		let targets = state.withLock { s in
			s.isFinished ? [] : s.continuations.map(\.cont)
		}
		for cont in targets {
			cont.yield(boxed)
		}
	}

	private func complete(error: (any Error)?) {
		let targets: [AsyncThrowingStream<Box, any Error>.Continuation] = state.withLock { s in
			guard !s.isFinished else { return [] }
			s.isFinished = true
			s.terminalError = error
			let copy = s.continuations.map(\.cont)
			s.continuations.removeAll()
			return copy
		}
		for cont in targets {
			if let error {
				cont.finish(throwing: error)
			} else {
				cont.finish()
			}
		}
	}

	@usableFromInline
	func makeStream() -> AsyncThrowingStream<Source.Element, any Error> {
		let raw = AsyncThrowingStream<Box, any Error> { continuation in
			let finishedResult: (finished: Bool, error: (any Error)?, id: UInt64) = state.withLock { s in
				if s.isFinished {
					return (true, s.terminalError, 0)
				}
				let id = s.nextID
				s.nextID &+= 1
				s.continuations.append((id: id, cont: continuation))
				return (false, nil, id)
			}
			if finishedResult.finished {
				if let err = finishedResult.error {
					continuation.finish(throwing: err)
				} else {
					continuation.finish()
				}
				return
			}
			let id = finishedResult.id

			continuation.onTermination = { [weak self] _ in
				guard let self else { return }
				let taskToCancel = self.state.withLock { s -> Task<Void, Never>? in
					s.continuations.removeAll { $0.id == id }
					return s.continuations.isEmpty ? s.pumpTask : nil
				}
				taskToCancel?.cancel()
			}
		}
		return AsyncThrowingStream { out in
			let forward = Task {
				do {
					for try await item in raw {
						nonisolated(unsafe) let v = item.value
						out.yield(v)
					}
					out.finish()
				} catch {
					out.finish(throwing: error)
				}
			}
			out.onTermination = { _ in
				forward.cancel()
			}
		}
	}
}

public struct BroadcastAsyncSequence<Source: AsyncSequence & Sendable>: AsyncSequence, Sendable {
	public typealias Element = Source.Element
	public typealias Failure = any Error
	@usableFromInline let hub: BroadcastAsyncHub<Source>

	@usableFromInline
	init(source: Source) {
		self.hub = BroadcastAsyncHub(source: source)
	}

	public func makeAsyncIterator() -> AsyncThrowingStream<Source.Element, any Error>.Iterator {
		hub.makeStream().makeAsyncIterator()
	}
}

extension AsyncSequence where Self: Sendable {
	public var broadcast: some AsyncSequence<Element, any Error> & Sendable {
		BroadcastAsyncSequence(source: self)
	}
}
