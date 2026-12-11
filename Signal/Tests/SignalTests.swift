//
//  SignalTests.swift
//  MUCE.SignalTests — Verification of Polyphonic Multi-Instance Isolation, Sample-0 Sync Seed & Bridges
//

import AudioToolbox
import Observation
import Signal
import Synchronization
import Testing

@Observable
final class SynthModel: @unchecked Sendable {
    var cutoffHz: Double = 1_200.0
}

@Suite("MUCE.Signal Symbolic Reactive Primitive Tests")
struct SignalTests {

    @Test("1-Symbol -> N-Polyphonic Instances: Independent Scan State & Synchronous Sample-0 Seed")
    func polyphonicMultiInstanceAndSampleZeroSeed() {
        let globalPitchBend = Property<Double>(1.0) // Initial bend = 1.0 (unbent)
        let noteEvents = Relay<(Int, Double)>()     // (voiceIndex, freqHz)

        // Per-voice stateful accumulator symbol (`scan` must isolate state per `subscribe`)
        let perVoiceStepCounter = globalPitchBend.scan(0) { count, _ in count + 1 }

        let voiceOutputs = Mutex<[Double]>([0.0, 0.0, 0.0, 0.0])
        let voiceCounts = Mutex<[Int]>([0, 0, 0, 0])
        var bag: [any CancellableToken] = []

        for voiceIdx in 0..<4 {
            // 1. Sample-0 check: `Property` + `scan` must synchronously seed count = 1 BEFORE `subscribe` returns!
            let cTok = perVoiceStepCounter.subscribe { c in
                voiceCounts.withLock { $0[voiceIdx] = c }
            }
            #expect(voiceCounts.withLock { $0[voiceIdx] } == 1)
            bag.append(cTok)

            // 2. Keyed subscript demuxes `(voiceIndex, freq)` per voice BEFORE combining with global pitch bend
            let fTok = noteEvents[voiceIdx]
                .combineLatest(globalPitchBend)
                .map { hz, bend in hz * bend }
                .subscribe { hz in
                    voiceOutputs.withLock { $0[voiceIdx] = hz }
                }
            bag.append(fTok)
        }

        // Trigger Voice 0 (440 Hz) and Voice 2 (660 Hz)
        noteEvents.send((0, 440.0))
        noteEvents.send((2, 660.0))
        #expect(abs(voiceOutputs.withLock { $0[0] } - 440.0) < 1e-9)
        #expect(abs(voiceOutputs.withLock { $0[1] } - 0.0) < 1e-9)
        #expect(abs(voiceOutputs.withLock { $0[2] } - 660.0) < 1e-9)

        // Global Pitch Bend multicast updates ALL active voices simultaneously
        globalPitchBend.send(2.0)
        #expect(abs(voiceOutputs.withLock { $0[0] } - 880.0) < 1e-9)
        #expect(abs(voiceOutputs.withLock { $0[2] } - 1_320.0) < 1e-9)
        for v in 0..<4 {
            #expect(voiceCounts.withLock { $0[v] } == 2)
        }

        bag.removeAll()
    }

    @Test("Synchronous Sequence, Repeat Broadcast, Keyed Subscript, SwitchLatest & HandleEvents")
    func combinatorsAndSwitchLatest() {
        // 1. Synchronous sequence + repeat(count:) + keyed subscript
        let collected = Mutex<[Double]>([])
        let broadcast = JustSignal(0.75).repeat(count: 3)
        let ch2Only = broadcast[2]
        let tok = ch2Only.subscribe { v in
            collected.withLock { $0.append(v) }
        }
        // Must already be populated synchronously before next line!
        #expect(collected.withLock { $0 } == [0.75])
        tok.cancel()

        // 2. SwitchLatest cancels previous inner subscription cleanly (e.g. dynamic filter swap)
        let innerA = Relay<Int>()
        let innerB = Relay<Int>()
        let selector = Property<Int>(0)
        let cancelCountA = Atomic<Int>(0)

        let switched = selector.switchLatest { which -> AnySignal<Int> in
            if which == 0 {
                return innerA
                    .handleEvents(onCancel: { _ = cancelCountA.wrappingAdd(1, ordering: .relaxed) })
                    .eraseToAnySignal()
            } else {
                return innerB.eraseToAnySignal()
            }
        }

        let log = Mutex<[Int]>([])
        let swTok = switched.subscribe { v in
            log.withLock { $0.append(v) }
        }

        innerA.send(10)
        selector.send(1) // Switches to innerB and cancels innerA!
        #expect(cancelCountA.load(ordering: .relaxed) == 1)
        innerA.send(99)  // Ignored because innerA was cancelled
        innerB.send(20)
        #expect(log.withLock { $0 } == [10, 20])
        swTok.cancel()
    }

    @Test("AUParameter Canonical Signal Conformance: Sample-0 Seed, Multicast & Cancellation")
    func auParameterSignalBridge() async throws {
        let templateParam = AUParameterTree.createParameter(
            withIdentifier: "cutoff",
            name: "Cutoff",
            address: 100,
            min: 20.0,
            max: 20_000.0,
            unit: .hertz,
            unitName: nil,
            flags: [.flag_IsReadable, .flag_IsWritable],
            valueStrings: nil,
            dependentParameters: nil
        )
        let tree = AUParameterTree.createTree(withChildren: [templateParam])
        let param = try #require(tree.parameter(withAddress: 100))
        param.value = 880.0

        let received1 = Mutex<[AUValue]>([])
        let received2 = Mutex<[AUValue]>([])

        let t1 = param.subscribe { v in received1.withLock { $0.append(v) } }
        let t2 = param.subscribe { v in received2.withLock { $0.append(v) } }

        // Sample-0 synchronous seed
        #expect(received1.withLock { $0 } == [880.0])
        #expect(received2.withLock { $0 } == [880.0])

        // Mutate AUParameter -> AudioToolbox coalesces & dispatches observer (~100ms coalescing timer)
        param.setValue(2_400.0, originator: nil)
        try await Task.sleep(for: .milliseconds(150))
        #expect(received1.withLock { $0.last } == 2_400.0)
        #expect(received2.withLock { $0.last } == 2_400.0)

        // Cancel t1 -> only t2 receives subsequent updates
        t1.cancel()
        param.setValue(5_000.0, originator: nil)
        try await Task.sleep(for: .milliseconds(150))
        #expect(received1.withLock { $0.last } == 2_400.0)
        #expect(received2.withLock { $0.last } == 5_000.0)
        t2.cancel()
        _ = tree
    }

    @Test("Observation.Observations & AsyncSequence Bi-Directional Bridges")
    func observationAndAsyncSequenceBridges() async throws {
        let model = SynthModel()
        let observed = Mutex<[Double]>([])

        let obsToken = ObservingSignal { model.cutoffHz }
            .removeDuplicates()
            .subscribe { hz in
                observed.withLock { $0.append(hz) }
            }

        // Initial value synchronously seeded before any async suspension!
        #expect(observed.withLock { $0 } == [1_200.0])

        // Give `Observations` task a turn to arm tracking, then mutate `@Observable` property
        try await Task.sleep(for: .milliseconds(20))
        model.cutoffHz = 3_600.0
        try await Task.sleep(for: .milliseconds(40))
        #expect(observed.withLock { $0 } == [1_200.0, 3_600.0])
        obsToken.cancel()

        // Signal -> AsyncStream (`values(bufferingPolicy: .unbounded)`)
        let relay = Relay<String>()
        let stream = relay.values(bufferingPolicy: .unbounded)
        let readerTask = Task { () -> [String] in
            var out: [String] = []
            for await item in stream {
                out.append(item)
                if out.count == 2 { break }
            }
            return out
        }
        try await Task.sleep(for: .milliseconds(10))
        relay.send("NoteOn C4")
        relay.send("NoteOff C4")
        let items = await readerTask.value
        #expect(items == ["NoteOn C4", "NoteOff C4"])
    }
}
