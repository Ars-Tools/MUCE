//
//  IO.swift
//  MUCE
//
//  Created by Kota on 4/6/R7.
//
import func Darwin.open
import func Darwin.pipe
import func Darwin.read
import func Darwin.write
import func Darwin.dup
import func Darwin.close
import let Darwin.errno
import let Darwin.STDIN_FILENO
import let Darwin.STDOUT_FILENO
import let Darwin.STDERR_FILENO
import enum Darwin.POSIXErrorCode
import typealias Network.NWError
import typealias Synchronization.Mutex
@preconcurrency import typealias Dispatch.DispatchQueue
@preconcurrency import typealias Dispatch.DispatchSource
@preconcurrency import typealias Dispatch.DispatchSemaphore
protocol Com: Sendable, Identifiable, Hashable, AnyObject {
	var handle: Int32 { get }
	init(handle: Int32)
}
extension Com {
	public init(_ object: Self) throws (NWError) { // same behavior and different object
		switch dup(object.handle) {
		case ..<0:
			throw.posix(.init(rawValue: errno).unsafelyUnwrapped)
		case let fileDescriptor:
			self.init(handle: fileDescriptor)
		}
	}
	public static func==(lhs: Self, rhs: Self) -> Bool {
		lhs.handle == rhs.handle
	}
	public func hash(into hasher: inout Hasher) {
		handle.hash(into: &hasher)
	}
	public var id: Int32 { handle }
}
public enum IO {
	public final class Reader: Com {
		@usableFromInline
		let handle: Int32
		@usableFromInline
		let closeOnDeinit: Bool
		public init(handle fileDescriptor: Int32) {
			handle = fileDescriptor
			closeOnDeinit = true
		}
		public init(handle fileDescriptor: Int32, closeOnDeinit: Bool) {
			handle = fileDescriptor
			self.closeOnDeinit = closeOnDeinit
		}
		deinit {
			guard closeOnDeinit else { return }
			switch close(handle) {
			case.zero:
				break
			default:
				if let code = POSIXErrorCode(rawValue: errno) {
					log(debug: .posix(code))
				}
			}
		}
	}
	public final class Writer: Com {
		@usableFromInline
		let handle: Int32
		@usableFromInline
		let closeOnDeinit: Bool
		public init(handle fileDescriptor: Int32) {
			handle = fileDescriptor
			closeOnDeinit = true
		}
		public init(handle fileDescriptor: Int32, closeOnDeinit: Bool) {
			handle = fileDescriptor
			self.closeOnDeinit = closeOnDeinit
		}
		deinit {
			guard closeOnDeinit else { return }
			switch close(handle) {
			case.zero:
				break
			default:
				if let code = POSIXErrorCode(rawValue: errno) {
					log(debug: .posix(code))
				}
			}
		}
	}
}
extension IO.Reader {
	@_disfavoredOverload
	@inlinable
	public func recv(count: Int) -> Result<Array<UInt8>, NWError> {
		var readErrno: Int32 = 0
		var failed = false
		let data = Array<UInt8>(unsafeUninitializedCapacity: Swift.max(0, count)) {
			let n = Darwin.read(handle, $0.baseAddress, $0.count)
			if n < 0 {
				readErrno = errno
				failed = true
				$1 = 0
			} else {
				$1 = n
			}
		}
		return failed
			? .failure(.posix(POSIXErrorCode(rawValue: readErrno) ?? .EIO))
			: .success(data)
	}
	public func recv(count: Int) throws(NWError) -> Array<UInt8> {
		try recv(count: count).get()
	}
	public func recv(on queue: Optional<DispatchQueue> = .none) -> some AsyncSequence<Array<UInt8>, any Error> & Sendable {
		AsyncThrowingStream { future in
			let source = DispatchSource.makeReadSource(fileDescriptor: handle, queue: queue)
			future.onTermination = {
				switch $0 {
				case.cancelled:
					break
				case.finished:
					break
				@unknown default:
					break
				}
				source.cancel() // strong capture
			}
			source.setEventHandler { [weak source] in
				do throws (NWError) {
					guard let source else { throw NWError.posix(.ENOENT) }
					switch source.data {
					case ...0:
						future.finish()
					case let count:
						try future.yield(self.recv(count: .init(count)))
					}
				} catch {
					future.finish(throwing: error)
				}
			}
			source.resume()
		}
	}
}
extension IO.Writer {
	@_disfavoredOverload
	@inlinable
	@discardableResult
	public func send(data: UnsafeBufferPointer<UInt8>) -> Result<Int, NWError> {
		switch write(handle, data.baseAddress, data.count) {
		case ..<0:
			.failure(.posix(.init(rawValue: errno).unsafelyUnwrapped))
		case let count:
			.success(count)
		}
	}
	@discardableResult
	public func send(data: UnsafeBufferPointer<UInt8>) throws(NWError) -> Int {
		try send(data: data).get()
	}
	@_disfavoredOverload
	@inlinable
	@discardableResult
	public func send(data: Array<UInt8>) -> Result<Int, NWError> {
		switch write(handle, data, data.count) {
		case ..<0:
			.failure(.posix(.init(rawValue: errno).unsafelyUnwrapped))
		case let count:
			.success(count)
		}
	}
	@discardableResult
	public func send(data: Array<UInt8>) throws(NWError) -> Int {
		try send(data: data).get()
	}
	public func send(stream: some AsyncSequence<some RangeReplaceableCollection<UInt8> & Sendable, any Error> & Sendable, on queue: Optional<DispatchQueue> = .none) -> some AsyncSequence<Void, any Error> & Sendable {
		AsyncThrowingStream { future in
			let state = Mutex<(buffer: ArraySlice<UInt8>, isSuspended: Bool, isCancelled: Bool, upstreamFinished: Bool)>((.init(), true, false, false))
			let source = DispatchSource.makeWriteSource(fileDescriptor: handle, queue: queue)
			let cancelSource: @Sendable () -> Void = {
				let shouldCancel = state.withLock { s -> Bool in
					guard !s.isCancelled else { return false }
					s.isCancelled = true
					s.buffer.removeAll()
					if s.isSuspended {
						s.isSuspended = false
						source.resume()
					}
					return true
				}
				if shouldCancel {
					source.cancel()
				}
			}
			future.onTermination = { _ in
				cancelSource()
			}
			source.setEventHandler(flags: .barrier) { [weak source] in
				var finishAfterUnlock = false
				var failureAfterUnlock: Optional<any Error> = .none
				state.withLock { s in
					guard let source, !s.isCancelled, 0 < source.data else { return }
					switch s.buffer.isEmpty {
					case true:
						switch (s.upstreamFinished, s.isSuspended) {
						case (true, _):
							finishAfterUnlock = true
						case (false, false):
							s.isSuspended = true
							source.suspend()
						case (false, true):
							break
						}
					case false:
						do {
							let written = try s.buffer.prefix(Int(source.data)).withUnsafeBufferPointer(self.send(data:))
							s.buffer.removeFirst(written)
							future.yield()
							if s.buffer.isEmpty && s.upstreamFinished {
								finishAfterUnlock = true
							}
						} catch {
							failureAfterUnlock = .some(error)
						}
					}
				}
				switch (failureAfterUnlock, finishAfterUnlock) {
				case (.some(let err), _):
					future.finish(throwing: err)
				case (.none, true):
					future.finish()
				case (.none, false):
					break
				}
			}
			source.setCancelHandler(flags: .barrier) { [self] in
				_ = self
				state.withLock { s in
					s.buffer.removeAll()
				}
			}
			Task {
				do {
					for try await packet in stream where [!packet.isEmpty, !Task.isCancelled].allSatisfy(\.self) {
						state.withLock { s in
							guard !s.isCancelled else { return }
							s.buffer.append(contentsOf: packet)
							if s.isSuspended {
								s.isSuspended = false
								source.resume()
							}
						}
					}
					let finishImmediately = state.withLock { s -> Bool in
						s.upstreamFinished = true
						return s.buffer.isEmpty || s.isCancelled
					}
					if finishImmediately {
						future.finish()
					}
				} catch {
					future.finish(throwing: error)
				}
			}
		}
	}
}
extension IO {
	public enum Std {
		public static let In = Reader(handle: STDIN_FILENO, closeOnDeinit: false)
		public static let Out = Writer(handle: STDOUT_FILENO, closeOnDeinit: false)
		public static let Err = Writer(handle: STDERR_FILENO, closeOnDeinit: false)
	}
	@_disfavoredOverload
	@inlinable
	public static func Pipe() -> Result<(Reader, Writer), NWError> {
		withUnsafeTemporaryAllocation(of: Int32.self, capacity: 2) {
			if pipe($0.baseAddress) == 0,
			   case.some(let reader) = $0.first.map(Reader.init(handle:)),
			   case.some(let writer) = $0.last.map(Writer.init(handle:)) {
				.success((reader, writer))
			} else {
				.failure(.posix(.init(rawValue: errno).unsafelyUnwrapped))
			}
		}
	}
	public static func Pipe() throws (NWError) -> (Reader, Writer) {
		try Pipe().get()
	}
}
