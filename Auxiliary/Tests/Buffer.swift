//
//  Buffer.swift
//  MUCE
//
//  Created by Kota on 5/17/R7.
//
import Foundation
import Testing
@testable import Auxiliary

@Suite("Autorelease.Memory & Auxiliary.Buffer Tests")
struct BufferTests {
    @Test("File-backed mmap Buffer & Autorelease.Memory preserve existing file size without truncation")
    func mmap() throws {
        let value = Int.random(in: .min ... .max)
        let tailSentinel = 0x5A5A_1234_5678_9ABC
        let info = ProcessInfo.processInfo
        let path = "/tmp/\(info.processName)-\(info.processIdentifier)-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: path) }

        do {
            let buf = try Buffer<Int>(at: path, least: 32)
            buf[0] = value
            buf[31] = tailSentinel
        }
        // Re-opening `rw` with a smaller `minimum` (e.g. 0 or 4) must NOT truncate existing 32-Int file!
        do {
            let rwAgain = try Autorelease.Memory(rw: path, minimum: 0)
            #expect(rwAgain.count == 32 * MemoryLayout<Int>.stride)
            rwAgain.withUnsafeBufferPointer(of: Int.self) { span in
                #expect(span.count == 32)
                #expect(span[0] == value)
                #expect(span[31] == tailSentinel)
            }
        }
        do {
            let restore = try Buffer<Int>(at: path)
            #expect(restore.count == 32)
            #expect(restore.first == value)
            #expect(restore[31] == tailSentinel)
        }
    }

    @Test("Autorelease.Memory & Buffer default to 64-byte alignment, zero-fill, anonymous mmap & slab slicing")
    func alignmentAnonymousAndSlicing() throws {
        let mem = Autorelease.Memory(byteCount: 300) // default alignment = 64, zeroed = true
        #expect(UInt(bitPattern: mem.start) % 64 == 0)
        mem.withUnsafeBytes { raw in
            #expect(raw.count == 300)
            #expect(raw.allSatisfy { $0 == 0 })
        }

        let rep = Autorelease.Memory(repeating: Float(0.25), count: 19)
        #expect(UInt(bitPattern: rep.start) % 64 == 0)
        rep.withUnsafeBufferPointer(of: Float.self) { floats in
            #expect(floats.count == 19)
            #expect(floats.allSatisfy { $0 == 0.25 })
        }

        let anon = try Autorelease.Memory(anonymous: 1024)
        #expect(anon.count >= 4096)
        #expect(UInt(bitPattern: anon.start) % 4096 == 0)
        anon.withUnsafeMutableBufferPointer(of: Double.self, count: 8) { span in
            for i in 0..<8 { span[i] = Double(i * 3) }
        }
        anon.withUnsafeBufferPointer(of: Double.self, count: 8) { span in
            #expect(Array(span) == (0..<8).map { Double($0 * 3) })
        }

        // Planar 2-channel Buffer views carved out of a single 64B-aligned Autorelease.Memory slab
        let channelFrames = 64
        let channelBytes = channelFrames * MemoryLayout<Float>.stride
        let slab = Autorelease.Memory(byteCount: channelBytes * 2, alignment: 64, zeroed: true)
        let ch0 = Buffer<Float>(storage: slab, byteOffset: 0, count: channelFrames)
        let ch1 = Buffer<Float>(storage: slab, byteOffset: channelBytes, count: channelFrames)
        #expect(UInt(bitPattern: ch0.startPointer) % 64 == 0)
        #expect(UInt(bitPattern: ch1.startPointer) % 64 == 0)

        ch1[10] = 0.875
        let slice = ch1[8..<16]
        #expect(slice.startIndex == 8)
        #expect(slice[10] == 0.875)
        let rebased = slice.rebased
        #expect(rebased.startIndex == 0)
        #expect(rebased.count == 8)
        #expect(rebased[2] == 0.875)
    }

    @Test("Autorelease.Memory(mirroredRing:) maps contiguous wrap-around virtual pages via vm_remap")
    func mirroredVirtualRing() throws {
        let ring = try Autorelease.Memory(mirroredRing: 1)
        let ringFloats = ring.count / MemoryLayout<Float>.stride
        #expect(ringFloats >= 1024)

        let ptr = ring.assumingMemoryBound(to: Float.self)
        // Write into the tail of turn 0 and across the boundary into turn 1 (mirrored alias!)
        let tailStart = ringFloats - 8
        for k in 0..<16 {
            ptr[tailStart + k] = Float(100 + k)
        }

        // Verify turn-0 tail `[ringFloats - 8 ..< ringFloats)` and turn-0 head `[0 ..< 8)`
        // physically alias `[ringFloats - 8 ..< ringFloats + 8)` without modulo or memcpy!
        for k in 0..<8 {
            #expect(ptr[tailStart + k] == Float(100 + k))
            #expect(ptr[ringFloats + tailStart + k] == Float(100 + k))
            #expect(ptr[k] == Float(108 + k))
            #expect(ptr[ringFloats + k] == Float(108 + k))
        }

        // Mutate primary `[0]` and verify mirrored `[ringFloats]` reflects it instantaneously
        ptr[0] = -42.5
        #expect(ptr[ringFloats] == -42.5)
    }
}
