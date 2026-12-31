//
//  Realtime.swift
//  MUCE.AuxiliaryTests — Verification of ScalarMailbox, TripleBufferMailbox & ReentrantGate
//

import Auxiliary
import Dispatch
import Synchronization
import Testing

private struct PackedFilterCoeff: BitwiseCopyable, Equatable, Sendable {
    var cutoff: Float
    var q: Float
}

@Suite("Real-Time Mailboxes & ReentrantGate Tests")
struct RealtimePrimitiveTests {
    @Test("ScalarMailbox supports Float, Double, Bool & 8-byte BitwiseCopyable structs")
    func scalarMailboxRoundTripAndConcurrency() {
        let gainBox = ScalarMailbox<Float>(0.5)
        #expect(gainBox.read() == 0.5)
        gainBox.write(0.875)
        #expect(gainBox.value == 0.875)

        let flagBox = ScalarMailbox<Bool>(false)
        #expect(flagBox.read() == false)
        flagBox.value = true
        #expect(flagBox.read() == true)

        let coeffBox = ScalarMailbox(PackedFilterCoeff(cutoff: 440.0, q: 0.707))
        #expect(coeffBox.read() == PackedFilterCoeff(cutoff: 440.0, q: 0.707))

        DispatchQueue.concurrentPerform(iterations: 8) { worker in
            for step in 0..<500 {
                let f = Float(worker * 1000 + step)
                coeffBox.write(PackedFilterCoeff(cutoff: f, q: f * 0.5))
                let snap = coeffBox.read()
                // Verify 8-byte atomic store/load never tears `cutoff` vs `q`!
                #expect(snap.q == snap.cutoff * 0.5)
            }
        }
    }

    @Test("TripleBufferMailbox preserves tear-free snapshots under concurrent writers & wait-free RT reader")
    func tripleBufferMailboxCoherency() async {
        #expect(SystemTopology.cacheLineSize >= 64)
        #if arch(arm64)
        #expect(SystemTopology.cacheLineSize == 128)
        #endif

        let mailbox = TripleBufferMailbox<Int>(repeating: 7, count: 8)
        #expect(mailbox.slotStrideBytes >= SystemTopology.cacheLineSize)
        #expect(mailbox.slotStrideBytes % SystemTopology.cacheLineSize == 0)

        let firstAcquire = mailbox.acquireLatest()
        #expect(firstAcquire.updated == false)
        for i in 0..<8 {
            #expect(firstAcquire.pointer[i] == 7)
        }

        // Incremental single-element update preserves other elements via persistent staging slot
        mailbox.writeElement(at: 3, 99)
        mailbox.withLatestValue { ptr in
            #expect(ptr[0] == 7)
            #expect(ptr[3] == 99)
            // Even if writer publishes twice while `withLatestValue` holds `ptr`, `peekPointer()` stays on `ptr`
            mailbox.writeElement(at: 3, 111)
            mailbox.writeElement(at: 3, 222)
            #expect(mailbox.peekPointer() == ptr)
            #expect(ptr[3] == 99)
        }
        #expect(mailbox.readPointer()[3] == 222)
        #expect(mailbox.acquireLatest().updated == false)

        // Concurrent multi-writer + single wait-free RT reader tear-freedom stress test
        let vecLen = 32
        let stressBox = TripleBufferMailbox<Int>(0..<vecLen)
        let writersDone = Atomic<Bool>(false)

        let readerTask = Task.detached {
            var checks = 0
            while !writersDone.load(ordering: .acquiring) || checks < 100 {
                let ptr = stressBox.readPointer()
                let base = ptr[0]
                for k in 1..<vecLen {
                    // Writer writes `base + k` across all 32 slots; a torn read would mismatch!
                    #expect(ptr[k] == base + k)
                }
                checks += 1
                await Task.yield()
            }
            return checks
        }

        DispatchQueue.concurrentPerform(iterations: 4) { worker in
            for iter in 1...1_500 {
                let seed = worker * 100_000 + iter * 10
                stressBox.write { buf in
                    for k in 0..<vecLen {
                        buf[k] = seed + k
                    }
                }
            }
        }
        writersDone.store(true, ordering: .releasing)
        let totalReads = await readerTask.value
        #expect(totalReads >= 100)
    }

    @Test("ReentrantGate breaks same-thread DAG feedback cycles while enforcing cross-thread mutual exclusion")
    func reentrantGateCycleAndExclusion() {
        let gate = ReentrantGate()
        #expect(gate.isCurrentThreadOwner == false)

        // 1. Simulate closed-loop feedback cycle A -> B -> A on the same thread
        var evaluationTrace: [String] = []
        func evaluateNodeA() -> Int {
            gate.withLockIfNotReentering(onReentry: {
                evaluationTrace.append("cycle-broken")
                return -1
            }) {
                #expect(gate.isCurrentThreadOwner == true)
                evaluationTrace.append("enter-A")
                let nested = evaluateNodeA()
                #expect(nested == -1)
                evaluationTrace.append("exit-A")
                return 42
            }
        }

        let outer = evaluateNodeA()
        #expect(outer == 42)
        #expect(gate.isCurrentThreadOwner == false)
        #expect(evaluationTrace == ["enter-A", "cycle-broken", "exit-A"])

        // 2. Recursive `withLock` & `withGate`
        let gateResult = gate.withGate { outerReentry -> Int in
            #expect(outerReentry == false)
            return gate.withGate { innerReentry -> Int in
                #expect(innerReentry == true)
                return 100
            }
        }
        #expect(gateResult == 100)

        // 3. Cross-thread mutual exclusion check (no two threads hold outer gate simultaneously)
        let activeInside = Atomic<Int>(0)
        let overlapDetected = Atomic<Bool>(false)
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            for _ in 0..<400 {
                gate.withLock {
                    let prev = activeInside.wrappingAdd(1, ordering: .acquiringAndReleasing).oldValue
                    if prev != 0 {
                        overlapDetected.store(true, ordering: .releasing)
                    }
                    _ = activeInside.wrappingSubtract(1, ordering: .acquiringAndReleasing)
                }
            }
        }
        #expect(overlapDetected.load(ordering: .acquiring) == false)
    }

    @Test("SharedSequence (.shared) cancels upstream pump task cleanly on 1->0 termination without leaking")
    func sharedSequenceCancellation() async throws {
        let pumpCancelled = Atomic<Bool>(false)
        let source = AsyncStream<Int> { continuation in
            continuation.yield(10)
            continuation.onTermination = { term in
                if case .cancelled = term {
                    pumpCancelled.store(true, ordering: .releasing)
                }
            }
        }
        let shared = source.shared
        let t = Task {
            for await val in shared {
                if val == 10 { break }
            }
        }
        await t.value
        for _ in 0..<50 where !pumpCancelled.load(ordering: .acquiring) {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(pumpCancelled.load(ordering: .acquiring) == true)
    }
}
