//
//  TimeTag.swift
//  MUCE
//
//  Created by Kota on 3/31/R7.
//
import typealias Foundation.Date
import typealias Foundation.TimeInterval
import typealias CoreMedia.CMTime
import protocol Synchronization.AtomicRepresentable
import func Darwin.modf
import func Auxiliary.gcd
@frozen public struct TimeTag: RawRepresentable & Sendable & BitwiseCopyable & Codable {
	public typealias RawValue = UInt64
	public let rawValue: RawValue
	public init(rawValue: RawValue) {
		self.rawValue = rawValue
	}
}
extension TimeTag: ExpressibleByIntegerLiteral {
	public static let immediately: Self = 0
	public static let distantFuture: Self = .init(rawValue: ~0)
	@inlinable
	public init(integerLiteral value: UInt64) {
		rawValue = value << 32
	}
}
extension TimeTag: ExpressibleByFloatLiteral {
	public init(floatLiteral value: TimeInterval) {
		guard value.isFinite else {
			rawValue = value > 0 ? ~0 : 0
			return
		}
		if value <= 0 {
			rawValue = 0
			return
		}
		if value >= TimeInterval(UInt32.max) {
			rawValue = ~0
			return
		}
		let (integer, fraction) = modf(value)
		let sec = RawValue(integer)
		let frac = RawValue((fraction * TimeInterval(1 << 32)).rounded(.down))
		rawValue = (sec << 32) &+ frac
	}
}
extension TimeTag {
	public var seconds: TimeInterval {
		let integer = rawValue >> 32
		let fraction = rawValue % ( 1 << 32 )
		return.init(integer) + .init(fraction) / .init(1 << 32)
	}
}
extension TimeTag: Hashable {
	
}
extension TimeTag: Comparable {
	@inlinable
	public static func<(lhs: TimeTag, rhs: TimeTag) -> Bool {
		lhs.rawValue<rhs.rawValue
	}
	@inlinable
	public static func>(lhs: TimeTag, rhs: TimeTag) -> Bool {
		lhs.rawValue>rhs.rawValue
	}
	@inlinable
	public static func<=(lhs: TimeTag, rhs: TimeTag) -> Bool {
		lhs.rawValue<=rhs.rawValue
	}
	@inlinable
	public static func>=(lhs: TimeTag, rhs: TimeTag) -> Bool {
		lhs.rawValue>=rhs.rawValue
	}
}
extension TimeTag: AtomicRepresentable {}
extension TimeTag: CustomStringConvertible {
	@inlinable
	public var description: String {
		switch self {
		case.immediately:
			"immediately"
		case.distantFuture:
			"distantFuture"
		default:
			Duration(self).description
		}
	}
}
// with Date, offset 2_208_988_800 in RFC 868
extension TimeTag {
	public init(date: Date) {
		assert(MemoryLayout<RawValue>.size == 8)
		let ntpSeconds = date.timeIntervalSince1970 + 2_208_988_800.0
		guard ntpSeconds.isFinite, ntpSeconds > 0 else {
			rawValue = ntpSeconds.isInfinite && ntpSeconds > 0 ? ~0 : 0
			return
		}
		if ntpSeconds >= TimeInterval(UInt32.max) {
			rawValue = ~0
			return
		}
		let (integer, fraction) = modf(ntpSeconds)
		let sec = RawValue(integer)
		let frac = RawValue((fraction * TimeInterval(1 << 32)).rounded(.toNearestOrAwayFromZero))
		rawValue = (sec << 32) &+ frac
	}
}
extension Date {
	public init(_ time: TimeTag) {
		assert(MemoryLayout<TimeTag.RawValue>.size == 8)
		let ntpInteger = Int64(time.rawValue >> 32) - 2_208_988_800
		let fraction = time.rawValue & 0xFFFF_FFFF
		self.init(timeIntervalSince1970: TimeInterval(ntpInteger) + TimeInterval(fraction) / TimeInterval(1 << 32))
	}
}
// with Duration (exact UInt128 conversion without 2^32 carry overflow)
extension TimeTag {
	public init(duration: Duration) {
		let (seconds, attoseconds) = duration.components
		if seconds < 0 || (seconds == 0 && attoseconds <= 0) {
			rawValue = 0
			return
		}
		if seconds > Int64(UInt32.max) {
			rawValue = ~0
			return
		}
		let fraction = (UInt128(attoseconds) << 32) / 1_000_000_000_000_000_000
		rawValue = (RawValue(seconds) << 32) &+ RawValue(fraction)
	}
}
extension Duration {
	public init(_ time: TimeTag) {
		let integer = Int64(time.rawValue >> 32)
		let fraction = UInt128(time.rawValue & 0xFFFF_FFFF)
		let atto = Int64((fraction * 1_000_000_000_000_000_000) >> 32)
		self.init(secondsComponent: integer, attosecondsComponent: atto)
	}
}
// with CMTime
extension TimeTag {
	public init(time: CMTime) {
		let adjust = time.convertScale(1<<30, method: .default)
		let integer = adjust.value / .init(adjust.timescale)
		let fraction = adjust.value % .init(adjust.timescale)
		rawValue = .init(integer) << 32 + .init(fraction) << 2
	}
}
extension CMTime {
	public init(_ time: TimeTag) { // 31 -> (2), 32 -> (1), 33 -> (1)
		let factor = max(3, gcd(time.rawValue, 1 << 32))
		self.init(value: .init(time.rawValue / factor), timescale: .init((1 << 32) / factor))
	}
}
