import Testing
import Foundation
import Auxiliary
@testable import FSC

@Suite struct SequentialCodingTests {
    func isAbsent<T>(_ value: Optional<T>) -> Bool {
        switch value { case .none: true; case .some: false }
    }
    func append<T: FixedWidthInteger>(_ value: T, to bytes: inout Array<UInt8>) {
        withUnsafeBytes(of: value.bigEndian) { bytes.append(contentsOf: $0) }
    }
    @Test func orderRecordMatchesExistingWireBytes() throws {
        let session = Array<UInt8>(0..<16)
        let record = OrderRecord(session: session, unit: 0x0102030405060708, size: 3, index: 2, last: true, data: [0xaa,0xbb,0xcc])
        var expected: Array<UInt8> = [0x46,0x53,0x43,0x4f]
        expected += session
        append(UInt64(0x0102030405060708), to: &expected)
        append(UInt64(3), to: &expected); append(UInt32(2), to: &expected)
        append(UInt32(1), to: &expected); append(UInt32(3), to: &expected)
        expected += [0xaa,0xbb,0xcc]
        #expect(try Auxiliary.Encoder.encode(record) == expected)
        let decoded = try Auxiliary.Decoder.decode(OrderRecord.self, from: expected)
        #expect(decoded.session == session && decoded.unit == record.unit && decoded.size == 3)
        #expect(decoded.index == 2 && decoded.last && decoded.data == record.data)
    }
    @Test func compressionRecordMatchesExistingWireBytes() throws {
        let record = CompressionRecord(codec: .lz4, unit: 3, index: 1, size: 1024, last: false, data: [1,2,3])
        var expected: Array<UInt8> = [0x46,0x53,0x43,0x43,0x4c,0x5a,0x34,0]
        append(UInt64(3), to: &expected); append(UInt64(1), to: &expected)
        append(UInt64(1024), to: &expected); append(UInt32(0), to: &expected)
        append(UInt32(3), to: &expected); expected += [1,2,3]
        #expect(try Auxiliary.Encoder.encode(record) == expected)
        let decoded = try Auxiliary.Decoder.decode(CompressionRecord.self, from: expected)
        #expect(decoded.codec == .lz4 && decoded.unit == 3 && decoded.index == 1)
        #expect(decoded.size == 1024 && !decoded.last && decoded.data == record.data)
    }
    @Test func truncatedAndInvalidRecordsAreRejected() throws {
        let record = OrderRecord(session: Array<UInt8>(0..<16), unit: 0, size: 3, index: 0, last: true, data: [1,2,3])
        let bytes = try Auxiliary.Encoder.encode(record)
        for count in 0..<bytes.count { #expect(isAbsent((try? Auxiliary.Decoder.decode(OrderRecord.self, from: Array<UInt8>(bytes.prefix(count)))))) }
        for offset in [0,28,40,44] {
            var invalid = bytes; invalid[offset] ^= 0xff
            #expect(isAbsent((try? Auxiliary.Decoder.decode(OrderRecord.self, from: invalid))))
        }
        var trailing = bytes; trailing += [0]
        #expect(isAbsent((try? Auxiliary.Decoder.decode(OrderRecord.self, from: trailing))))
        let compressed = try Auxiliary.Encoder.encode(CompressionRecord(codec: .lz4, unit: 0, index: 0, size: 3, last: true, data: [1,2,3]))
        for count in 0..<compressed.count { #expect(isAbsent((try? Auxiliary.Decoder.decode(CompressionRecord.self, from: Array<UInt8>(compressed.prefix(count)))))) }
    }
    @Test func recordsUseStandardCodableContainers() throws {
        let order = OrderRecord(session: Array<UInt8>(0..<16), unit: 17, size: 2, index: 0, last: true, data: [1,2])
        let json = try JSONEncoder().encode(order)
        let decoded = try JSONDecoder().decode(OrderRecord.self, from: json)
        #expect(try Auxiliary.Encoder.encode(decoded) == Auxiliary.Encoder.encode(order))
        let compressed = CompressionRecord(codec: .lzfse, unit: 5, index: 0, size: 100, last: true, data: [8,9])
        let decodedCompression = try JSONDecoder().decode(CompressionRecord.self, from: JSONEncoder().encode(compressed))
        #expect(try Auxiliary.Encoder.encode(decodedCompression) == Auxiliary.Encoder.encode(compressed))
    }
    @Test func emptyPayloadAndIntegerBoundaries() throws {
        let order = OrderRecord(session: Array<UInt8>(repeating: 0xff, count: 16), unit: .max, size: 0, index: 0, last: true, data: .init())
        let decoded = try Auxiliary.Decoder.decode(OrderRecord.self, from: Auxiliary.Encoder.encode(order))
        #expect(decoded.unit == .max && decoded.data.isEmpty)
        let compressed = CompressionRecord(codec: .lzma, unit: .max, index: .max, size: 0, last: true, data: .init())
        let decodedCompression = try Auxiliary.Decoder.decode(CompressionRecord.self, from: Auxiliary.Encoder.encode(compressed))
        #expect(decodedCompression.unit == .max && decodedCompression.index == .max && decodedCompression.data.isEmpty)
    }
    struct Pair: Codable, Equatable {
        let integer: UInt16
        let floating: Float
        init(integer: UInt16, floating: Float) { self.integer = integer; self.floating = floating }
        init(from decoder: any Swift.Decoder) throws {
            var values = try decoder.unkeyedContainer()
            integer = try values.decode(UInt16.self)
            floating = try values.decode(Float.self)
        }
        func encode(to encoder: any Swift.Encoder) throws {
            var values = encoder.unkeyedContainer()
            try values.encode(integer)
            try values.encode(floating)
        }
    }
    struct Envelope: Codable, Equatable {
        let pair: Pair
        let tail: UInt8
        init(pair: Pair, tail: UInt8) { self.pair = pair; self.tail = tail }
        init(from decoder: any Swift.Decoder) throws {
            var values = try decoder.unkeyedContainer()
            pair = try values.decode(Pair.self)
            tail = try values.decode(UInt8.self)
        }
        func encode(to encoder: any Swift.Encoder) throws {
            var values = encoder.unkeyedContainer()
            try values.encode(pair)
            try values.encode(tail)
        }
    }
    @Test func arbitrarySequentialRecordsComposeWithoutSpecialCases() throws {
        let value = Envelope(pair: Pair(integer: 0x1234, floating: 1), tail: 0xab)
        let bytes = try Auxiliary.Encoder.encode(value)
        #expect(bytes == [0x12, 0x34, 0x3f, 0x80, 0, 0, 0xab])
        #expect(try Auxiliary.Decoder.decode(Envelope.self, from: bytes) == value)
        #expect(try Auxiliary.Decoder.decode(UInt16.self, from: Auxiliary.Encoder.encode(UInt16(0x1234))) == 0x1234)
    }
    struct RecordEnvelope: Codable {
        let record: OrderRecord
        let tail: UInt8
        init(record: OrderRecord, tail: UInt8) { self.record = record; self.tail = tail }
        init(from decoder: any Swift.Decoder) throws {
            var values = try decoder.unkeyedContainer()
            record = try values.decode(OrderRecord.self)
            tail = try values.decode(UInt8.self)
        }
        func encode(to encoder: any Swift.Encoder) throws {
            var values = encoder.unkeyedContainer()
            try values.encode(record)
            try values.encode(tail)
        }
    }
    @Test func recordReadsOnlyItsOwnFields() throws {
        let value = RecordEnvelope(record: OrderRecord(session: Array<UInt8>(0..<16), unit: 0, size: 3, index: 0, last: true, data: [1,2,3]), tail: 0xab)
        let bytes = try Auxiliary.Encoder.encode(value)
        let decoded = try Auxiliary.Decoder.decode(RecordEnvelope.self, from: bytes)
        #expect(decoded.record.data == value.record.data && decoded.tail == value.tail)
        #expect(isAbsent(try? Auxiliary.Decoder.decode(OrderRecord.self, from: bytes)))
    }
}
