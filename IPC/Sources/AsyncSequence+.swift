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
final class BroadcastAsyncHub<Source: AsyncSequence & Sendable>: @unchecked Sendable {
	private struct Box: @unchecked Sendable {
		let value: Source.Element
	}
	private struct State {
		var nextID: UInt64 = 1
		var terminalError: (any Error)? = nil
		var isFinished: Bool = false
		var continuations: [(id: UInt64, cont: AsyncThrowingStream<Box, any Error>.Continuation)] = []
	}

	private let lock = NSLock()
	private var state = State()
	private var pumpTask: Task<Void, Never>?

	@usableFromInline
	init(source: Source) {
		self.pumpTask = Task { [weak self] in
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
	}

	deinit {
		pumpTask?.cancel()
	}

	private func emit(_ value: Source.Element) {
		let boxed = Box(value: value)
		lock.lock()
		let targets = state.isFinished ? [] : state.continuations.map(\.cont)
		lock.unlock()
		for cont in targets {
			cont.yield(boxed)
		}
	}

	private func complete(error: (any Error)?) {
		lock.lock()
		guard !state.isFinished else {
			lock.unlock()
			return
		}
		state.isFinished = true
		state.terminalError = error
		let targets = state.continuations.map(\.cont)
		state.continuations.removeAll()
		lock.unlock()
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
			lock.lock()
			if state.isFinished {
				let err = state.terminalError
				lock.unlock()
				if let err {
					continuation.finish(throwing: err)
				} else {
					continuation.finish()
				}
				return
			}
			let id = state.nextID
			state.nextID &+= 1
			state.continuations.append((id: id, cont: continuation))
			lock.unlock()

			continuation.onTermination = { [weak self] _ in
				guard let self else { return }
				self.lock.lock()
				self.state.continuations.removeAll { $0.id == id }
				let empty = self.state.continuations.isEmpty
				self.lock.unlock()
				if empty {
					self.pumpTask?.cancel()
				}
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

import class Foundation.NSLock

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
