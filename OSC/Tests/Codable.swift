//
//  Codable.swift
//  MUCE
//
//  Created by Kota on 3/31/R7.
//
import Foundation
import Testing
@testable import OSC
@Suite
struct Codable {
	func eq(_ lhs: some Collection<Argument>, _ rhs: some Collection<Argument>) -> Bool {
		lhs.count == rhs.count && zip(lhs, rhs).allSatisfy {
			switch ($0, $1) {
			case (let l as Int32, let r as Int32):
				l == r
			case (let l as Float32, let r as Float32):
				l == r
			case (let l as String, let r as String):
				l == r
			case (let l as Blob, let r as Blob):
				l == r
			case (let l as Int64, let r as Int64):
				l == r
			case (let l as Float64, let r as Float64):
				l == r
			case (let l as Symbol, let r as Symbol):
				l == r
			case (let l as Character, let r as Character):
				l == r
			case (let l as MIDIMessage, let r as MIDIMessage):
				l == r
			case (let l as Color, let r as Color):
				l == r
			case (let l as TimeTag, let r as TimeTag):
				l == r
			case (let l as Bool, let r as Bool):
				l == r
			case (is Impulse, is Impulse):
				true
			case (is Nil, is Nil):
				true
			case (let l as Array<Argument>, let r as Array<Argument>):
				eq(l, r)
			default:
				false
			}
		}
	}
	@Test
	func bundle() {
		let bundle = Packet.Bundle(timestamp: 10000, packets: [
			.Message(address: "/1", arguments: [1] as [Int32]),
			.Message(address: "/12", arguments: [1, 2] as [Int32]),
			.Message(address: "/123", arguments: [1, 2, 3] as [Int32]),
			.Message(address: "/midi", arguments: [Color(.yellow)]),
			.Bundle(timestamp: 20000, packets: [
				.Message(address: "/a/b", arguments: [1] as [Int32]),
				.Message(address: "/a/b/c", arguments: [1] as [Int32]),
			]),
			.Message(address: "/1234", arguments: [1, [2, ["3", 4, "XY" as Symbol]]]),
		])
		switch Packet(decode: bundle.encode() as Array<UInt8>) {
		case.some(let decode):
			for ((a, b, c), (x, y, z)) in zip(bundle, decode) {
				guard a == x, eq(b, y), c == z else {
					Issue.record()
					continue
				}
			}
			break
		case.none:
			Issue.record()
		}
	}

	@Test("TimeTag Duration/Date edge cases, Blob+trailing Argument decode, and truncated Packet safety")
	func timeTagBlobAndTruncatedPacketSafety() {
		// 1. `.999999999999999999s` must not carry into seconds (`0` seconds, max fraction)
		let nearOne = TimeTag(duration: Duration(secondsComponent: 0, attosecondsComponent: 999_999_999_999_999_999))
		#expect((nearOne.rawValue >> 32) == 0)
		#expect(TimeTag(duration: .seconds(-5)) == .immediately)

		// Pre-1970 NTP date (e.g. 1950) must not trap UInt64 conversion
		let pre1970 = Date(timeIntervalSince1970: -631_152_000)
		let tag1950 = TimeTag(date: pre1970)
		#expect(Swift.abs(Date(tag1950).timeIntervalSince(pre1970)) < 1e-6)

		// 2. Blob followed by Int32 must consume exact blob payload + pad without corrupting trailing arguments
		let blobPayload = Data([0xDE, 0xAD, 0xBE, 0xEF, 0x42])
		let msg = Packet.Message(address: "/blob", arguments: [blobPayload, Int32(777)])
		let encoded: Array<UInt8> = msg.encode()
		if let decoded = Packet(decode: encoded),
		   case .Message(let addr, let args) = decoded {
			#expect(addr == "/blob")
			#expect(eq(args, [blobPayload, Int32(777)] as [any Argument]))
		} else {
			Issue.record("Failed to decode OSC Message containing Blob + trailing Int32")
		}

		// 3. Every truncated prefix of `encoded` must return `nil` or a valid partial message — never trap!
		for prefixLen in 0..<encoded.count {
			_ = Packet(decode: Array(encoded.prefix(prefixLen)))
		}
		#expect(Packet(decode: [0x2f, 0x61, 0x00]) == nil) // "/a\0" missing pad byte
		#expect(Packet(decode: [0x2f, 0x61, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]) == nil) // empty tag without ','
	}
}
