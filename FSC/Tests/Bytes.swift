import Testing
import CryptoKit
@testable import FSC

@Suite struct ByteLayerTests {
    let key = SymmetricKey(data: Array<UInt8>(repeating: 42, count: 32))
    func source(_ values: Array<Array<UInt8>>) -> AsyncThrowingStream<Array<UInt8>, any Swift.Error> {
        AsyncThrowingStream { c in values.forEach { c.yield($0) }; c.finish() }
    }
    func collect<S: AsyncSequence>(_ sequence: S) async throws -> Array<Array<UInt8>> where S.Element == Array<UInt8> {
        var values: Array<Array<UInt8>> = .init()
        for try await value in sequence { values.append(value) }
        return values
    }
    func random(_ count: Int) -> Array<UInt8> {
        var state: UInt64 = 42
        return (0..<count).map { _ in state = state &* 6364136223846793005 &+ 1; return UInt8(truncatingIfNeeded: state >> 32) }
    }
    func packed(_ input: Array<Array<UInt8>>, capacity: Int = 1104) async throws -> Array<Array<UInt8>> {
        try await collect(source(input).packed(capacity: capacity))
    }
    func integer(_ bytes: Array<UInt8>, at offset: Int, count: Int = 8) -> UInt64 {
        bytes[offset..<(offset + count)].reduce(0) { ($0 << 8) | UInt64($1) }
    }
    @Test func compressionWorksWithoutAnyOtherLayer() async throws {
        let input: Array<Array<UInt8>> = [[], [1], random(200_000)]
        for codec in [Codec.lz4, .lzfse, .lzma] {
            #expect(try await collect(source(input).compressed(using: codec).decompressed) == input)
        }
    }
    @Test func tinyCompressionChunksRetainState() async throws {
        for codec in [Codec.lz4, .lzfse, .lzma] {
            let input = [random(300)]
            #expect(try await collect(source(input).compressed(using: codec, capacity: 1).decompressed) == input)
        }
    }
    @Test func compressionMissingChunkDiscardsOnlyItsUnit() async throws {
        let input = [random(5000), [9,8,7]]
        let encoded = try await collect(source(input).compressed())
        let broken = encoded.filter { !(integer($0, at: 8) == 0 && integer($0, at: 16) == 1) }
        #expect(try await collect(source(broken).decompressed) == [input[1]])
    }
    @Test func orderingWorksWithoutCompressionOrAuthentication() async throws {
        let input: Array<Array<UInt8>> = [[], [1], random(200_000)]
        let packets = try await packed(input, capacity: 1000)
        #expect(try await collect(source(packets.reversed().flatMap { [$0,$0] }).ordered) == input)
    }
    @Test func orderingReassemblesReversedFragments() async throws {
        let input = [random(300_000)]
        let packets = try await packed(input)
        #expect(try await collect(source(Array(packets.reversed())).ordered) == input)
    }
    @Test func orderingSkipsMissingUnit() async throws {
        let input = [random(5000), [2], [3]]
        let packets = try await packed(input, capacity: 1000)
        let broken = packets.filter { !(integer($0, at: 20) == 0 && integer($0, at: 36, count: 4) == 1) }
        #expect(try await collect(source(broken).ordered) == Array(input.dropFirst()))
    }
    @Test func orderingDeadlineRecoversWithoutUpstreamFinishing() async throws {
        let packets = try await packed([[1],[2]])
        let (stream, continuation) = AsyncThrowingStream<Array<UInt8>, any Swift.Error>.makeStream()
        continuation.yield(packets[1])
        var iterator = stream.ordered(wait: .milliseconds(5)).makeAsyncIterator()
        #expect(try await iterator.next() == [2])
        continuation.finish()
        #expect(try await iterator.next() == .none)
    }
    @Test func authenticationWorksWithoutFSCFormats() async throws {
        let input: Array<Array<UInt8>> = [[], [1,2], random(4096)]
        let never = AsyncStream<Array<UInt8>> { c in input.forEach { c.yield($0) }; c.finish() }
        let recovered: some AsyncSequence<Array<UInt8>, Never> & Sendable = never.signed(with: key).verified(with: key)
        #expect(try await collect(recovered) == input)
        var signed = try await collect(source(input).signed(with: key)); signed[1][0] ^= 1
        #expect(try await collect(source(signed).verified(with: key)) == [input[0],input[2]])
        #expect(try await collect(source(signed).verified(with: SymmetricKey(data: [9]))).isEmpty)
    }
    @Test func fullPipelineSupportsEveryCodec() async throws {
        let input: Array<Array<UInt8>> = [[], [1,2], random(200_000)]
        for codec in [Codec.lz4, .lzfse, .lzma] {
            let sender = source(input).compressed(using: codec).packed.signed(with: key)
            #expect(try await collect(sender.verified(with: key).ordered.decompressed) == input)
        }
    }
    @Test func fullPipelineRejectsHeaderAndBodyTampering() async throws {
        let packets = try await collect(source([random(5000)]).compressed().packed.signed(with: key))
        #expect(packets.allSatisfy { $0.count <= 1200 })
        for offset in [0,4,20,28,36,40,44,48,packets[0].count - 1] {
            var broken = packets; broken[0][offset] ^= 1
            #expect(try await collect(source(broken).verified(with: key).ordered.decompressed).isEmpty)
        }
    }
    @Test func fullPipelineRecoversAtNextCompressionUnit() async throws {
        let input = [random(5000), [9], [8]]
        var packets = try await collect(source(input).compressed().packed.signed(with: key))
        packets.remove(at: 1)
        #expect(try await collect(source(packets).verified(with: key).ordered.decompressed) == Array(input.dropFirst()))
    }
    @Test func sessionReplacementRejectsOldSessionReplay() async throws {
        let first = try await packed([[1],[2]])
        let replacement = try await packed([[3]])
        #expect(try await collect(source([first[0]] + replacement + [first[1], first[0]]).ordered) == [[1],[3]])
    }
    @Test func everyLayerPropagatesUpstreamErrors() async throws {
        enum Failure: Swift.Error { case upstream }
        func failed() -> AsyncThrowingStream<Array<UInt8>, any Swift.Error> { AsyncThrowingStream { $0.finish(throwing: Failure.upstream) } }
        do {
            _ = try await collect(failed().compressed().packed.signed(with: key))
            Issue.record("Expected upstream failure")
        } catch Failure.upstream {}
        do {
            _ = try await collect(failed().verified(with: key).ordered.decompressed)
            Issue.record("Expected upstream failure")
        } catch Failure.upstream {}
    }
    @Test func videoSizedUnitStreamsThroughAllLayers() async throws {
        let input = [random(3840 * 2160)]
        let sender = source(input).compressed().packed.signed(with: key)
        #expect(try await collect(sender.verified(with: key).ordered.decompressed) == input)
    }
}
