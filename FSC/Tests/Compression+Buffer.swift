import Testing
import Compression
@testable import FSC

@Suite struct BufferCompressionTests {
    func source(_ values: Array<Array<UInt8>>) -> AsyncStream<Array<UInt8>> {
        AsyncStream { continuation in
            for value in values { continuation.yield(value) }
            continuation.finish()
        }
    }
    func collect<S: AsyncSequence>(_ sequence: S) async throws -> Array<Array<UInt8>> where S.Element == Array<UInt8> {
        var result = Array<Array<UInt8>>()
        for try await value in sequence { result.append(value) }
        return result
    }
    func random(_ count: Int) -> Array<UInt8> {
        var state: UInt64 = 42
        return (0..<count).map { _ in
            state = state &* 6364136223846793005 &+ 1
            return UInt8(truncatingIfNeeded: state >> 32)
        }
    }
    // Independent byte-order oracle; it does not use Auxiliary's coder.
    func word(_ bytes: ArraySlice<UInt8>) -> UInt32 {
        bytes.reduce(UInt32.zero) { ($0 << 8) | UInt32($1) }
    }
    func header(using codec: Algorithm, size: UInt32) -> Array<UInt8> {
        var result = Array<UInt8>()
        for value in [codec.rawValue.rawValue, size] {
            for shift in [24, 16, 8, 0] { result.append(UInt8(truncatingIfNeeded: value >> shift)) }
        }
        return result
    }
    @Test func emptyElementsFollowBufferAPI() async throws {
        let encoded: some AsyncSequence<Array<UInt8>, Never> & Sendable = source([.init()]).compressed(using: .lzbitmap)
        #expect(try await collect(encoded).isEmpty)
        let decoded: some AsyncSequence<Array<UInt8>, Never> = source([.init()]).decompressed
        #expect(try await collect(decoded).isEmpty)
    }
    @Test(arguments: [Algorithm.lzbitmap, .lz4, .lzfse, .lzma, .zlib])
    func headerUsesNetworkByteOrderAndBodyIsIndependentlyDecodable(codec: Algorithm) async throws {
        let input = Array<UInt8>(repeating: 0x61, count: 4096)
        let encoded = try await collect(source([input]).compressed(using: codec))
        let packet = try #require(encoded.first)
        #expect(encoded.count == 1)
        #expect(packet.count > 8)
        #expect(word(packet.prefix(4)) == codec.rawValue.rawValue)
        #expect(word(packet.dropFirst(4).prefix(4)) == UInt32(input.count))
        let body = Array<UInt8>(packet.dropFirst(8))
        let decoded = body.withUnsafeBufferPointer { source in
            Array<UInt8>(unsafeUninitializedCapacity: input.count + 1) { destination, count in
                count = compression_decode_buffer(destination.baseAddress.unsafelyUnwrapped,
                                                  destination.count,
                                                  source.baseAddress.unsafelyUnwrapped,
                                                  source.count, .none, codec.rawValue)
            }
        }
        #expect(decoded == input)
    }
    @Test(arguments: [Algorithm.lzbitmap, .lz4, .lzfse, .lzma, .zlib])
    func multipleIndependentBuffersRoundTrip(codec: Algorithm) async throws {
        let input = [Array<UInt8>(repeating: 0, count: 1024), Array<UInt8>(repeating: 0xab, count: 4096), Array<UInt8>(repeating: 0x42, count: 8192)]
        let encoded = try await collect(source(input).compressed(using: codec))
        #expect(encoded.count == input.count)
        let decoded: some AsyncSequence<Array<UInt8>, Never> = source(encoded).decompressed
        #expect(try await collect(decoded) == input)
    }
    @Test func decoderAcceptsAnExternalBigEndianPacket() async throws {
        let input = Array<UInt8>(repeating: 0x61, count: 4096)
        let body = input.withUnsafeBufferPointer { source in
            Array<UInt8>(unsafeUninitializedCapacity: input.count) { destination, count in
                count = compression_encode_buffer(destination.baseAddress.unsafelyUnwrapped,
                                                  destination.count,
                                                  source.baseAddress.unsafelyUnwrapped,
                                                  source.count, .none, COMPRESSION_LZBITMAP)
            }
        }
        try #require(!body.isEmpty)
        let packet = header(using: .lzbitmap, size: UInt32(input.count)) + body
        #expect(try await collect(source([packet]).decompressed) == [input])
    }
    @Test func failedCompressionIsDiscardedRatherThanYieldingAHeader() async throws {
        // One byte cannot hold even the codec's framing. Random data also exercises
        // the case where compressed output is larger than the input-sized destination.
        for input in [[UInt8(1)], random(8192)] {
            let encoded = try await collect(source([input]).compressed(using: .lzbitmap))
            #expect(encoded.isEmpty)
        }
    }
    @Test func malformedPacketsAreDiscardedAndNextValidPacketRecovers() async throws {
        let input = Array<UInt8>(repeating: 0, count: 4096)
        let valid = try #require(try await collect(source([input]).compressed(using: .lzbitmap)).first)
        let invalidCodec = Array<UInt8>(repeating: 0xff, count: 4) + Array<UInt8>(valid.dropFirst(4))
        let invalidBody = header(using: .lzbitmap, size: UInt32(input.count)) + [0, 1, 2]
        let packets = [invalidCodec, invalidBody, valid]
        #expect(try await collect(source(packets).decompressed) == [input])
    }
}
