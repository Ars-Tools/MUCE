//
//  SignalTests.swift
//  MUCE.SignalTests — Verification of COW Snapshots, 0<->N Single-Pump Broadcast Hubs, Sample-0 Seed & Combinators
//

import Observation
import Signal
import Synchronization
import Testing

@Observable
final class SynthModel: @unchecked Sendable {
    var cutoffHz: Double = 1_200.0
}

private final class PumpCounters: Sendable {
    let iteratorCreations = Atomic<Int>(0)
    let activePumps = Atomic<Int>(0)
    let cancellationCount = Atomic<Int>(0)
}

/// Test `AsyncSequence` that counts `makeAsyncIterator()` invocations (one per pump generation),
/// yields values pushed through a `Relay<Int>`, and records deterministic cancellation on `1 -> 0`.
private struct TrackedAsyncSequence: AsyncSequence, Sendable {
    typealias Element = Int
    typealias Failure = Never

    let counters: PumpCounters
    let driver: Relay<Int>

    struct AsyncIterator: AsyncIteratorProtocol {
        var streamIterator: AsyncStream<Int>.Iterator

        mutating func next() async -> Optional<Int> {
            await streamIterator.next()
        }
    }

    func makeAsyncIterator() -> AsyncIterator {
        _ = counters.iteratorCreations.wrappingAdd(1, ordering: .acquiringAndReleasing)
        _ = counters.activePumps.wrappingAdd(1, ordering: .acquiringAndReleasing)
        let countersRef = counters
        let upstream = driver
        let stream = AsyncStream<Int>(bufferingPolicy: .unbounded) { continuation in
            let tok = upstream.subscribe { value in
                continuation.yield(value)
            }
            continuation.onTermination = { termination in
                tok.cancel()
                _ = countersRef.activePumps.wrappingSubtract(1, ordering: .acquiringAndReleasing)
                switch termination {
                case .cancelled:
                    _ = countersRef.cancellationCount.wrappingAdd(1, ordering: .acquiringAndReleasing)
                case .finished:
                    break
                @unknown default:
                    break
                }
            }
        }
        return AsyncIterator(streamIterator: stream.makeAsyncIterator())
    }
}

@Suite("MUCE.Signal Symbolic Reactive Primitive Tests")
struct SignalTests {

    @Test("1-Symbol -> N-Polyphonic Instances: Independent Scan State & Synchronous Sample-0 Seed")
    func polyphonicMultiInstanceAndSampleZeroSeed() {
        let globalPitchBend = Property<Double>(1.0)
        let noteEvents = Relay<(Int, Double)>()

        let perVoiceStepCounter = globalPitchBend.scan(0) { count, _ in count + 1 }

        let voiceOutputs = Mutex<[Double]>([0.0, 0.0, 0.0, 0.0])
        let voiceCounts = Mutex<[Int]>([0, 0, 0, 0])
        var bag: [any CancellableToken] = []

        for voiceIdx in 0..<4 {
            let cTok = perVoiceStepCounter.subscribe { c in
                voiceCounts.withLock { $0[voiceIdx] = c }
            }
            #expect(voiceCounts.withLock { $0[voiceIdx] } == 1)
            bag.append(cTok)

            let fTok = noteEvents[voiceIdx]
                .combineLatest(globalPitchBend)
                .map { hz, bend in hz * bend }
                .subscribe { hz in
                    voiceOutputs.withLock { $0[voiceIdx] = hz }
                }
            bag.append(fTok)
        }

        noteEvents.send((0, 440.0))
        noteEvents.send((2, 660.0))
        #expect(abs(voiceOutputs.withLock { $0[0] } - 440.0) < 1e-9)
        #expect(abs(voiceOutputs.withLock { $0[1] } - 0.0) < 1e-9)
        #expect(abs(voiceOutputs.withLock { $0[2] } - 660.0) < 1e-9)

        globalPitchBend.send(2.0)
        #expect(abs(voiceOutputs.withLock { $0[0] } - 880.0) < 1e-9)
        #expect(abs(voiceOutputs.withLock { $0[2] } - 1_320.0) < 1e-9)
        for v in 0..<4 {
            #expect(voiceCounts.withLock { $0[v] } == 2)
        }

        bag.removeAll()
        #expect(globalPitchBend.subscriberCount == 0)
        #expect(noteEvents.subscriberCount == 0)
    }

    @Test("Relay & Property COW Snapshot Safety Under Re-Entrant Cancellation During Emission")
    func cowBroadcastAndCancellationDuringEmission() {
        let relay = Relay<Int>()
        let prop = Property<Int>(100)
        let relayLog = Mutex<[String]>([])
        let propLog = Mutex<[Int]>([])

        let tokBBox = Mutex<Optional<any CancellableToken>>(.none)

        let tokA = relay.subscribe { v in
            relayLog.withLock { $0.append("A:\(v)") }
            if v == 1 {
                // Cancel subscriber B mid-emission; COW snapshot for current send stays intact
                tokBBox.withLock { $0?.cancel() }
            }
        }
        let tokB = relay.subscribe { v in
            relayLog.withLock { $0.append("B:\(v)") }
        }
        tokBBox.withLock { $0 = .some(tokB) }
        let tokC = relay.subscribe { v in
            relayLog.withLock { $0.append("C:\(v)") }
        }

        #expect(relay.subscriberCount == 3)
        relay.send(1)
        #expect(relay.subscriberCount == 2)
        relay.send(2)
        #expect(relayLog.withLock { $0 } == ["A:1", "B:1", "C:1", "A:2", "C:2"])
        tokA.cancel()
        tokC.cancel()
        #expect(relay.subscriberCount == 0)

        // Property COW snapshot + re-entrant self-cancel during emission
        let propSelfTok = Mutex<Optional<any CancellableToken>>(.none)
        let pTok1 = prop.subscribe { v in
            propLog.withLock { $0.append(v) }
            if v == 200 {
                propSelfTok.withLock { $0?.cancel() }
            }
        }
        propSelfTok.withLock { $0 = .some(pTok1) }
        #expect(propLog.withLock { $0 } == [100])
        prop.send(200)
        #expect(prop.subscriberCount == 0)
        prop.send(300)
        #expect(propLog.withLock { $0 } == [100, 200])
    }

    @Test("AsyncSequenceSignal: 16-Subscriber Single-Pump Broadcast, N->0 Deinit Cancel & 0->1->0->1 Re-Subscription")
    func asyncSequenceSinglePumpAndResubscriptionLifecycle() async throws {
        let counters = PumpCounters()
        let driver = Relay<Int>()

        let tracked = TrackedAsyncSequence(
            counters: counters,
            driver: driver
        )
        let signal = tracked.signal(replayLatest: true)

        let received = Mutex<[[Int]]>(Array(repeating: [], count: 16))

        // Phase 1: Subscribe 16 polyphonic consumers across copies of `signal` (`0 -> 1..16`)
        do {
            var tokens: [any CancellableToken] = []
            for voice in 0..<16 {
                let signalCopy = signal
                let tok = signalCopy.subscribe { value in
                    received.withLock { $0[voice].append(value) }
                }
                tokens.append(tok)
            }
            #expect(signal.subscriberCount == 16)

            // Wait briefly for the single pump task to invoke `makeAsyncIterator()`
            for _ in 0..<50 where counters.iteratorCreations.load(ordering: .acquiring) == 0 {
                try await Task.sleep(for: .milliseconds(2))
            }
            #expect(counters.iteratorCreations.load(ordering: .acquiring) == 1)
            #expect(counters.activePumps.load(ordering: .acquiring) == 1)
            #expect(driver.subscriberCount == 1)

            driver.send(42)
            driver.send(84)

            for _ in 0..<50 where (received.withLock { $0[15].count }) < 2 {
                try await Task.sleep(for: .milliseconds(2))
            }
            for voice in 0..<16 {
                #expect(received.withLock { $0[voice] } == [42, 84])
            }

            // Leaving `do` scope drops all 16 tokens (`deinit` -> `16 -> 0` deterministic cancel!)
            _ = tokens.count
        }

        // Verify `16 -> 0` deallocation terminated the single pump task
        #expect(signal.subscriberCount == 0)
        for _ in 0..<50 where counters.activePumps.load(ordering: .acquiring) > 0 {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(counters.activePumps.load(ordering: .acquiring) == 0)
        #expect(counters.cancellationCount.load(ordering: .acquiring) == 1)
        #expect(driver.subscriberCount == 0)

        // Phase 2: Re-subscribe (`0 -> 1`) on the exact same `signal` value
        let resubValues = Mutex<[Int]>([])
        let resubTok = signal.subscribe { v in
            resubValues.withLock { $0.append(v) }
        }
        // `replayLatest: true` synchronously replays `84` before `subscribe` returns
        #expect(resubValues.withLock { $0 } == [84])

        for _ in 0..<50 where counters.iteratorCreations.load(ordering: .acquiring) < 2 {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(counters.iteratorCreations.load(ordering: .acquiring) == 2)
        #expect(counters.activePumps.load(ordering: .acquiring) == 1)

        driver.send(168)
        for _ in 0..<50 where (resubValues.withLock { $0.count }) < 2 {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(resubValues.withLock { $0 } == [84, 168])

        resubTok.cancel()
        for _ in 0..<50 where counters.activePumps.load(ordering: .acquiring) > 0 {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(counters.activePumps.load(ordering: .acquiring) == 0)
        #expect(counters.cancellationCount.load(ordering: .acquiring) == 2)
    }

    @Test("ObservingSignal: 16-Subscriber Single-Pump Broadcast, Sample-0 Seed & 0->1->0->1 Lifecycle")
    func observingSignalSinglePumpAndResubscription() async throws {
        let model = SynthModel()
        let readCalls = Atomic<Int>(0)

        let cutoffSignal = ObservingSignal { () -> Double in
            _ = readCalls.wrappingAdd(1, ordering: .acquiringAndReleasing)
            return model.cutoffHz
        }

        let voiceValues = Mutex<[[Double]]>(Array(repeating: [], count: 16))

        // Phase 1: 16 polyphonic voices subscribe; all 16 get Sample-0 synchronously with 1 cold read
        do {
            var tokens: [any CancellableToken] = []
            for v in 0..<16 {
                let copy = cutoffSignal
                let tok = copy.subscribe { hz in
                    voiceValues.withLock { $0[v].append(hz) }
                }
                // Sample-0 must already be populated synchronously BEFORE `subscribe` returns!
                #expect(voiceValues.withLock { $0[v] } == [1_200.0])
                tokens.append(tok)
            }
            #expect(cutoffSignal.subscriberCount == 16)

            // Let the single `Observations` pump arm tracking
            try await Task.sleep(for: .milliseconds(25))
            let readsAfterArm = readCalls.load(ordering: .acquiring)
            // 1 cold read on `0 -> 1` + 1 tracking-arm read in `Observations` = 2 (never 16 or 32!)
            #expect(readsAfterArm <= 3)

            model.cutoffHz = 4_800.0
            for _ in 0..<50 where (voiceValues.withLock { $0[15].count }) < 2 {
                try await Task.sleep(for: .milliseconds(2))
            }
            for v in 0..<16 {
                #expect(voiceValues.withLock { $0[v] } == [1_200.0, 4_800.0])
            }
            _ = tokens.count
        }

        // All 16 tokens dropped (`16 -> 0`)
        #expect(cutoffSignal.subscriberCount == 0)
        try await Task.sleep(for: .milliseconds(20))

        // Mutate while idle (`0` subscribers): zero `Observations` tasks should wake
        let readsWhileIdleStart = readCalls.load(ordering: .acquiring)
        model.cutoffHz = 9_600.0
        try await Task.sleep(for: .milliseconds(20))
        #expect(readCalls.load(ordering: .acquiring) == readsWhileIdleStart)

        // Phase 2: Re-subscribe (`0 -> 1`) on the same `ObservingSignal` — must seed fresh `9_600.0` synchronously
        let reopened = Mutex<[Double]>([])
        let tok2 = cutoffSignal.subscribe { hz in
            reopened.withLock { $0.append(hz) }
        }
        #expect(reopened.withLock { $0 } == [9_600.0])

        try await Task.sleep(for: .milliseconds(25))
        model.cutoffHz = 2_400.0
        for _ in 0..<50 where (reopened.withLock { $0.count }) < 2 {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(reopened.withLock { $0 } == [9_600.0, 2_400.0])
        tok2.cancel()
        #expect(cutoffSignal.subscriberCount == 0)
    }

    @Test("SharedSignal (.share(replay:)): 0<->N Upstream Ref-Counting & Late-Joiner Replay")
    func sharedSignalRefCountingAndReplay() {
        let upstreamSubscribes = Atomic<Int>(0)
        let upstreamCancels = Atomic<Int>(0)
        let source = Relay<Int>()

        let shared = source
            .handleEvents(
                onSubscribe: { _ = upstreamSubscribes.wrappingAdd(1, ordering: .acquiringAndReleasing) },
                onCancel: { _ = upstreamCancels.wrappingAdd(1, ordering: .acquiringAndReleasing) }
            )
            .map { $0 * 10 }
            .share(replay: true)

        let out1 = Mutex<[Int]>([])
        let out2 = Mutex<[Int]>([])

        let t1 = shared.subscribe { v in out1.withLock { $0.append(v) } }
        #expect(upstreamSubscribes.load(ordering: .acquiring) == 1)
        #expect(shared.subscriberCount == 1)

        source.send(3)
        #expect(out1.withLock { $0 } == [30])

        // Second subscriber joins (`1 -> 2`): receives replayed `30` synchronously, no second upstream subscribe!
        let t2 = shared.subscribe { v in out2.withLock { $0.append(v) } }
        #expect(out2.withLock { $0 } == [30])
        #expect(upstreamSubscribes.load(ordering: .acquiring) == 1)
        #expect(shared.subscriberCount == 2)

        source.send(7)
        #expect(out1.withLock { $0 } == [30, 70])
        #expect(out2.withLock { $0 } == [30, 70])

        // `2 -> 1` keeps upstream alive; `1 -> 0` cancels upstream immediately
        t1.cancel()
        #expect(upstreamCancels.load(ordering: .acquiring) == 0)
        t2.cancel()
        #expect(upstreamCancels.load(ordering: .acquiring) == 1)
        #expect(shared.subscriberCount == 0)

        // `0 -> 1` re-subscription on `share(replay: true)` replays `70` synchronously & re-subscribes upstream (`1 -> 2`)
        let out3 = Mutex<[Int]>([])
        let t3 = shared.subscribe { v in out3.withLock { $0.append(v) } }
        #expect(out3.withLock { $0 } == [70])
        #expect(upstreamSubscribes.load(ordering: .acquiring) == 2)
        source.send(9)
        #expect(out3.withLock { $0 } == [70, 90])
        t3.cancel()
        #expect(upstreamCancels.load(ordering: .acquiring) == 2)
    }

    @Test("CombineLatest (2, 3, 4 & Collection) + Merge Synchronous Sample-0 & Multi-Arity Updates")
    func combineLatestAndMergeAllArities() {
        let pA = Property<Int>(1)
        let pB = Property<Int>(2)
        let pC = Property<Int>(3)
        let pD = Property<Int>(4)

        // 1. 2-arity top-level `combineLatest(pA, pB)`: synchronous Sample-0 `(1, 2)` without lock deadlock
        let pairs = Mutex<[(Int, Int)]>([])
        let tok2 = combineLatest(pA, pB).subscribe { pair in
            pairs.withLock { $0.append(pair) }
        }
        #expect(pairs.withLock { $0.count } == 1)
        #expect(pairs.withLock { $0[0] == (1, 2) })

        // 2. 3-arity & 4-arity `combineLatest`
        let quads = Mutex<[Int]>([])
        let tok4 = combineLatest(pA, pB, pC, pD)
            .map { a, b, c, d in a + b + c + d }
            .subscribe { sum in
                quads.withLock { $0.append(sum) }
            }
        #expect(quads.withLock { $0 } == [10])
        pD.send(14)
        #expect(quads.withLock { $0 } == [10, 20])

        // 3. Homogeneous collection `combineLatest([pA, pB, pC, pD])` -> `CombinedCollectionSignal`
        let bands = Mutex<[[Int]]>([])
        let tokColl = combineLatest([pA, pB, pC, pD]).subscribe { snapshot in
            bands.withLock { $0.append(snapshot) }
        }
        #expect(bands.withLock { $0 } == [[1, 2, 3, 14]])
        pB.send(20)
        #expect(bands.withLock { $0 } == [[1, 2, 3, 14], [1, 20, 3, 14]])

        // Empty collection `combineLatest([])` synchronously yields `[]`
        let emptyBands = Mutex<[[Int]]>([])
        let emptySpecs: [Property<Int>] = []
        let tokEmpty = combineLatest(emptySpecs).subscribe { snapshot in
            emptyBands.withLock { $0.append(snapshot) }
        }
        #expect(emptyBands.withLock { $0 } == [[]])

        // 4. `merge` (2-arity & collection)
        let r1 = Relay<String>()
        let r2 = Relay<String>()
        let r3 = Relay<String>()
        let merged = Mutex<[String]>([])
        let tokMerge2 = merge(r1, r2).subscribe { s in
            merged.withLock { $0.append("m2:\(s)") }
        }
        let tokMergeColl = merge([r1, r2, r3]).subscribe { s in
            merged.withLock { $0.append("mc:\(s)") }
        }
        r1.send("A")
        r3.send("C")
        #expect(merged.withLock { $0 } == ["m2:A", "mc:A", "mc:C"])

        tok2.cancel()
        tok4.cancel()
        tokColl.cancel()
        tokEmpty.cancel()
        tokMerge2.cancel()
        tokMergeColl.cancel()
    }

    @Test("Synchronous Sequence, Allocation-Free Repeat Broadcast, Keyed Subscript & SwitchLatest")
    func combinatorsAndSwitchLatest() {
        let collected = Mutex<[Double]>([])
        let broadcast = JustSignal(0.75).repeat(count: 3)
        let ch2Only = broadcast[2]
        let tok = ch2Only.subscribe { v in
            collected.withLock { $0.append(v) }
        }
        #expect(collected.withLock { $0 } == [0.75])
        tok.cancel()

        let innerA = Relay<Int>()
        let innerB = Relay<Int>()
        let selector = Property<Int>(0)
        let cancelCountA = Atomic<Int>(0)

        let switched = selector.switchLatest { which -> AnySignal<Int> in
            switch which {
            case 0:
                return innerA
                    .handleEvents(onCancel: { _ = cancelCountA.wrappingAdd(1, ordering: .relaxed) })
                    .eraseToAnySignal()
            default:
                return innerB.eraseToAnySignal()
            }
        }

        let log = Mutex<[Int]>([])
        let swTok = switched.subscribe { v in
            log.withLock { $0.append(v) }
        }

        innerA.send(10)
        selector.send(1)
        #expect(cancelCountA.load(ordering: .relaxed) == 1)
        innerA.send(99)
        innerB.send(20)
        #expect(log.withLock { $0 } == [10, 20])
        swTok.cancel()

        // Signal -> AsyncStream (`values(bufferingPolicy: .unbounded)`)
        let relay = Relay<Int>()
        let stream = relay.values(bufferingPolicy: .unbounded)
        let collectedStream = Mutex<[Int]>([])
        let streamTok = stream.signal.subscribe { v in
            collectedStream.withLock { $0.append(v) }
        }
        #expect(streamTok is SubscriptionToken)
        streamTok.cancel()
    }
}
