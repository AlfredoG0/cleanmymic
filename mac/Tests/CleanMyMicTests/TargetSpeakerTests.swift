import Foundation
import Testing
@testable import CleanMyMic

private func syntheticSpeaker(_ index: Int, alternate: Bool = false) -> Float {
    let turn = 2 * Double.pi * Double(index) / 16_000
    let phase = (alternate ? 233.0 : 123.0) * turn + (alternate ? 2.8 : 1.4) * sin(turn * (alternate ? 1.3 : 3.4))
    let envelope = 0.55 + 0.45 * sin((alternate ? 3.4 : 4.1) * turn)
    let harmonics = sin(phase) + 0.52 * sin(phase * 2) + 0.24 * sin(phase * 4) + 0.18 * sin(phase * 7)
    return Float(0.16 * envelope * harmonics)
}

@Test func targetSpeakerRejectsMissingModelsAndInvalidReference() {
    let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    #expect(!TargetSpeaker.isAvailable(in: missing))
    var reference = (0..<48_000).map { syntheticSpeaker($0) }
    #expect(throws: TargetSpeaker.Failure.unavailable) {
        try TargetSpeaker(directory: missing, reference: reference)
    }
    for invalid in [[], Array(reference.dropLast()), reference + [0], [Float](repeating: 0, count: 48_000),
                    [Float](repeating: 0.01, count: 48_000)] {
        #expect(throws: TargetSpeaker.Failure.invalidReference) {
            try TargetSpeaker(directory: missing, reference: invalid)
        }
    }
    for value: Float in [.nan, .infinity, -.infinity, 1.01, -1.01] {
        reference[512] = value
        #expect(throws: TargetSpeaker.Failure.invalidReference) {
            try TargetSpeaker(directory: missing, reference: reference)
        }
    }
}

@Test func targetSpeakerRejectsRawPassThroughAndMalformedPackets() throws {
    let count = TargetSpeaker.inputCount
    let firstCount = count - TargetSpeaker.latencySamples
    let input = (0..<count).map { syntheticSpeaker($0) }
    func check(_ output: [Float], first: Bool) throws -> [Float] {
        try output.withUnsafeBufferPointer { try TargetSpeaker.checkedOutput($0, input: input, first: first) }
    }
    for first in [true, false] {
        let expected = first ? firstCount : count
        let valid = input.prefix(expected).map { $0 * 0.5 }
        #expect(try check(valid, first: first) == valid)
        for packet in [[], Array(input.prefix(expected)), Array(valid.dropLast()), valid + [0],
                       [Float](repeating: .nan, count: expected), [Float](repeating: .infinity, count: expected)] {
            #expect(throws: TargetSpeaker.Failure.invalidOutput) { try check(packet, first: first) }
        }
    }
    #expect(throws: TargetSpeaker.Failure.invalidOutput) { try check(input, first: true) }
    let silence = [Float](repeating: 0, count: count)
    let processed = try silence.withUnsafeBufferPointer {
        try TargetSpeaker.checkedOutput($0, input: silence, first: false)
    }
    #expect(processed == silence)
}

#if RECOVERY
// Supply a local model directory explicitly. Ordinary package tests need no model, library or device.
private let targetSpeakerPath = ProcessInfo.processInfo.environment["CLEANMYMIC_TEST_VOXLOCK"]

@Test(.enabled(if: targetSpeakerPath != nil))
func targetSpeakerMeasuresPacedAudioAndRetainsOnlyTheExplicitEnrollment() throws {
    let path = try #require(targetSpeakerPath)
    let directory = URL(fileURLWithPath: path)
    try #require(TargetSpeaker.isAvailable(in: directory))
    let reference = (0..<48_000).map { syntheticSpeaker($0) }
    let alternate = (0..<48_000).map { syntheticSpeaker($0, alternate: true) }
    let frameLength = TargetSpeaker.inputCount
    let frames = (0..<100).map { frame in
        (0..<frameLength).map { offset -> Float in
            let index = frame * frameLength + offset
            return syntheticSpeaker(index) + 0.8 * syntheticSpeaker(index, alternate: true)
        }
    }
    func nowMS() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000 }
    let start = nowMS()
    let engine = try TargetSpeaker(directory: directory, reference: reference)
    let initialization = nowMS() - start
    for invalid in [[], Array(frames[0].dropLast()), frames[0] + [0], [Float](repeating: .nan, count: frameLength),
                    [Float](repeating: .infinity, count: frameLength), [Float](repeating: 1.01, count: frameLength)] {
        #expect(throws: TargetSpeaker.Failure.invalidInput) { try engine.process(invalid) }
    }

    let interval = Double(frameLength) / 16
    var durations = [Double]()
    var output = [[Float]]()
    let streamStart = nowMS()
    let cpuStart = clock()
    for (index, frame) in frames.enumerated() {
        let remaining = streamStart + Double(index) * interval - nowMS()
        if remaining > 0 { Thread.sleep(forTimeInterval: remaining / 1_000) }
        let before = nowMS()
        let result = try engine.process(frame)
        durations.append(nowMS() - before)
        output.append(result)
    }
    let cpu = Double(clock() - cpuStart) / Double(CLOCKS_PER_SEC) * 100_000 / (Double(frames.count) * interval)
    let sorted = durations.sorted()
    let factor = durations.reduce(0, +) / (interval * Double(frames.count))
    print(String(format: "TargetSpeaker frames=%d inputMS=%.1f initMS=%.2f firstComputeMS=%.2f rtf=%.4f p95MS=%.2f p99MS=%.2f maxMS=%.2f cpuPercent=%.1f",
                 frames.count, interval, initialization, durations[0], factor, sorted[94], sorted[98], sorted[99], cpu))
    #expect(output.first?.count == frameLength - TargetSpeaker.latencySamples)
    #expect(output.dropFirst().allSatisfy { $0.count == frameLength })
    #expect(output.allSatisfy { $0.allSatisfy(\.isFinite) })
    #expect(output.contains { $0.contains { abs($0) > 1e-6 } })
    #expect(zip(output, frames).allSatisfy { $0 != $1 })
    #expect(factor < 1)

    let resetStart = nowMS()
    let didReset = try engine.reset()
    #expect(didReset)
    print(String(format: "TargetSpeaker resetMS=%.2f", nowMS() - resetStart))
    // The old worker could spend every callback resetting the same fresh
    // model and never reach the next input packet under sustained load.
    for _ in 0..<64 {
        let repeatedReset = try engine.reset()
        try #require(!repeatedReset)
    }
    let comparisonFrames = frames.prefix(20)
    let replay = try comparisonFrames.map { try engine.process($0) }
    let other = try TargetSpeaker(directory: directory, reference: alternate)
    let changed = try comparisonFrames.map { try other.process($0) }
    let original = output.prefix(comparisonFrames.count).flatMap { $0 }
    let replayed = replay.flatMap { $0 }
    let nextGap = try engine.reset()
    #expect(nextGap)
    let replaced = changed.flatMap { $0 }
    try #require(replayed.count == original.count && replaced.count == original.count)
    #expect(zip(replayed, original).allSatisfy { abs($0 - $1) < 1e-5 })
    #expect(zip(replaced, original).contains { abs($0 - $1) > 1e-4 })
}
#endif
