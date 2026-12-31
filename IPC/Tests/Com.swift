//
//  Std.swift
//  MUCE
//
//  Created by Kota on 4/2/R7.
//
import Testing
@testable import IPC
@Suite
struct Com {
	@Test(.timeLimit(.minutes(1)))
	func pipe() async throws {
		let (r, w) = try IO.Pipe()
		async let res = r.recv(on: .none).prefix(1).map { $0.reduce(0, &+) }.reduce(0, &+)
		let req = repeatElement(.min ... .max, count: 256).map(UInt8.random(in:))
		try w.send(data: req)
		try await #expect(res == req.reduce(0, &+))
	}

	@Test(.timeLimit(.minutes(1)))
	func writeStreamBurstEmptyStreamAndInvalidRecvSafety() async throws {
		// 1. Negative POSIX read return on invalid fd (-1) must return `.failure` rather than trapping `$1 = -1`
		let badReader = IO.Reader(handle: -1, closeOnDeinit: false)
		switch badReader.recv(count: 16) as Result<Array<UInt8>, _> {
		case .success:
			Issue.record("Expected failure reading from fd -1")
		case .failure:
			break
		}
		#expect(IO.Std.In.closeOnDeinit == false)
		#expect(IO.Std.Out.closeOnDeinit == false)
		#expect(IO.Std.Err.closeOnDeinit == false)

		// 2. Empty 0-packet `send(stream:)` must finish cleanly without hanging on suspended DispatchSource cancel
		let (rEmpty, wEmpty) = try IO.Pipe()
		_ = rEmpty
		let emptyInput = AsyncThrowingStream<Array<UInt8>, any Error> { $0.finish() }
		try await wEmpty.send(stream: emptyInput).await

		// 3. Multi-packet rapid burst on `send(stream:)` must not over-resume DispatchSource
		let (rBurst, wBurst) = try IO.Pipe()
		let packets: [[UInt8]] = (1...8).map { [UInt8($0), UInt8($0 &* 2)] }
		let burstInput = AsyncThrowingStream<Array<UInt8>, any Error> { cont in
			for p in packets { cont.yield(p) }
			cont.finish()
		}
		try await wBurst.send(stream: burstInput).await
		let received = try rBurst.recv(count: 16)
		#expect(received == packets.flatMap { $0 })
	}
}
