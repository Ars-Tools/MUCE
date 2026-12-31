//
//  Workspace.swift
//  MUCE
//
//  Created by Kota on 11/9/26.
//
import Testing
import typealias Accelerate.vDSP
@testable import Auxiliary

@Suite("Workspace & Workspace.Arena Tests")
struct WorkspaceTestCases {
    @Test("Workspace.alloc Raw auto-aligns consumed slices to 64 bytes")
    func raw() {
        let c = Workspace.alloc(byteCount: 512, alignment: 64) {
            let a = $0.consume(as: Int.self, capacity: 4)
            let b = $0.consume(as: Int.self, capacity: 4)
            #expect(UInt(bitPattern: a.baseAddress) % 64 == 0)
            #expect(UInt(bitPattern: b.baseAddress) % 64 == 0)
            _ = a.initialize(from: 0...)
            _ = b.initialize(from: 0...)
            return zip(a, b).map(+)
        }
        #expect(c == (0..<4).map { $0 &* 2 })
    }

    @Test("Workspace.alloc Typed slices contiguous prefix buffers")
    func typed() {
        let c = Workspace.alloc(of: Float64.self, capacity: 28) {
            let a = $0.consume(prefix: 4)
            let b = $0.consume(prefix: 4)
            vDSP.formRamp(withInitialValue: 0, increment: 1, result: &a[0..<a.count])
            vDSP.formRamp(withInitialValue: 0, increment: 1, result: &b[0..<b.count])
            return vDSP.add(a, b)
        }
        #expect(c == (0..<4).map { Float64($0) * 2 })
    }

    @Test("Workspace.Arena rewinds deterministically across RT render passes with 64B alignment")
    func arenaReuseAndAlignment() {
        let arena = Workspace.Arena()
        #expect(arena.byteCount == 0)
        #expect(arena.baseAddress == nil)

        arena.ensureCapacity(1024)
        #expect(arena.byteCount == 1024)
        let initialBase = arena.baseAddress
        #expect(initialBase != nil)
        #expect(UInt(bitPattern: initialBase) % 64 == 0)

        // Calling ensureCapacity with <= current capacity must NOT reallocate
        arena.ensureCapacity(512)
        #expect(arena.baseAddress == initialBase)

        for pass in 1...4 {
            let sum = arena.withRawWorkspace { ws -> Float in
                let headerByte = ws.consume(as: UInt8.self, capacity: 1, alignment: 1)
                headerByte[0] = UInt8(pass)
                // Next consume defaults to 64-byte alignment even after 1-byte unaligned consume!
                let scratchA = ws.consume(as: Float.self, capacity: 16)
                let scratchB = ws.consume(as: Float.self, capacity: 16)
                #expect(UInt(bitPattern: scratchA.baseAddress) % 64 == 0)
                #expect(UInt(bitPattern: scratchB.baseAddress) % 64 == 0)
                for i in 0..<16 {
                    scratchA[i] = Float(pass)
                    scratchB[i] = Float(i)
                }
                return vDSP.sum(vDSP.add(scratchA, scratchB))
            }
            let expected = Float(16 * pass + (15 * 16) / 2)
            #expect(sum == expected)
        }
        #expect(arena.baseAddress == initialBase)
    }
}
