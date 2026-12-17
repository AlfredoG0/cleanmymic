import CoreML
import Foundation
import Testing
@testable import CleanMyMic

@Test func enhancerRejectsIncompleteHops() {
    for count in [0, hop - 1, hop + 1, win] {
        #expect(throws: Enhancer.FrameError.wrongSampleCount) {
            try Enhancer.checkedFrame([Float](repeating: 0, count: count))
        }
    }
}

@Test func enhancerRepairsOnlyUnrepresentableSamples() throws {
    let valid = (0..<hop).map { Float($0 - hop / 2) / 100 }
    #expect(try Enhancer.checkedFrame(valid) == valid)
    var damaged = valid
    let invalid: [Float] = [.nan, .infinity, -.infinity, .greatestFiniteMagnitude, -.greatestFiniteMagnitude]
    damaged.replaceSubrange(0..<invalid.count, with: invalid)
    let repaired = try Enhancer.checkedFrame(damaged)
    #expect(repaired.prefix(invalid.count).allSatisfy { $0 == 0 })
    #expect(repaired.dropFirst(invalid.count) == valid.dropFirst(invalid.count))
}

// Opt in to local integration tests without making CI download a model.
private let testModel = ProcessInfo.processInfo.environment["CLEANMYMIC_TEST_MODEL"]

@Suite(.enabled(if: testModel != nil), .serialized)
struct EnhancerModelTests {
    private func makeEngine() throws -> Enhancer {
        let path = try #require(testModel)
        return try Enhancer(URL(fileURLWithPath: path))
    }

    @Test func preloadedAndFreshEnginesHaveTheSameInitialState() throws {
        let path = try #require(testModel)
        let fresh = try makeEngine()
        try Enhancer.preload(URL(fileURLWithPath: path))
        let preloaded = try makeEngine()
        #expect(QuietWords.supports(fresh) == QuietWords.supports(preloaded))
        for index in 0..<24 {
            let input = (0..<hop).map { 0.15 * sin(0.05 * Float(index * hop + $0)) }
            let expected = try fresh.process(input)
            let actual = try preloaded.process(input)
            #expect(zip(actual, expected).allSatisfy { abs($0 - $1) < 1e-5 })
        }
    }

    @Test func forwardAndInverseKeepDCNyquistAndPhase() throws {
        let engine = try makeEngine()
        let signal = (0..<win).map { index -> Float in
            let sine = sin(2 * Float.pi * 5 * Float(index) / Float(win))
            return sine + 0.3 + (index.isMultiple(of: 2) ? 0.2 : -0.2)
        }
        let (real, imaginary) = engine.rfft(signal)
        #expect(abs(real[0] - 288) < 0.01)
        #expect(abs(real[hop] - 192) < 0.01)
        #expect(abs(imaginary[5] + 480) < 0.01)
        let reconstructed = engine.irfft(real, imaginary)
        #expect(zip(reconstructed, signal).allSatisfy { abs($0 - $1) < 1e-4 })
    }

    @Test func invalidAudioDoesNotPoisonLaterFramesOrAdvanceTheDelay() throws {
        let engine = try makeEngine()
        let control = try makeEngine()
        let tone = (0..<hop).map { 0.1 * sin(0.04 * Float($0)) }
        var damaged = tone
        damaged[10] = .nan
        damaged[100] = .infinity
        damaged[200] = -.greatestFiniteMagnitude
        var repaired = tone
        for index in [10, 100, 200] { repaired[index] = 0 }
        for mix: Float in [0, 1, 0.35] {
            engine.mix = mix
            control.mix = mix
            #expect(throws: Enhancer.FrameError.wrongSampleCount) { try engine.process([]) }
            for index in 0..<20 {
                let actual = try engine.process(index == 6 ? damaged : tone)
                let expected = try control.process(index == 6 ? repaired : tone)
                #expect(actual.count == hop)
                #expect(zip(actual, expected).allSatisfy { abs($0 - $1) < 1e-5 })
            }
        }
    }

    @Test func overflowDropsPreGapSpeechInDryWetAndBlendedModes() throws {
        let marker = (0..<hop).map { 0.12 * sin(0.04 * Float($0)) }
        let silence = [Float](repeating: 0, count: hop)
        for strength: Float in [0, 0.5, 1] {
            let engine = try makeEngine()
            let control = try makeEngine()
            for instance in [engine, control] {
                instance.mix = strength
                instance.preamp.enabled = true
                instance.polish = StudioPolish(enabled: true, limitPeaks: true)
            }
            for _ in 0..<(engine.look + 10) { _ = try engine.process(marker) }
            engine.setRecovery(nil, discontinuity: true)
            for index in 0..<(engine.look + 12) {
                let input = index <= engine.look + 2 ? silence : marker
                let actual = try engine.process(input)
                let expected = try control.process(input)
                let maximum = zip(actual, expected).map { abs($0 - $1) }.max() ?? 1
                try #require(maximum < 1e-5, "mix=\(strength), frame=\(index), error=\(maximum)")
            }
        }
    }

    @Test func bypassKeepsAlignmentAndRestartsFromZeroOnEveryCycle() throws {
        let engine = try makeEngine()
        engine.preamp.enabled = true
        engine.polish = StudioPolish(enabled: true, limitPeaks: true)
        let tone = (0..<hop).map { 0.12 * sin(0.06 * Float($0)) }
        for _ in 0..<25 { _ = try engine.process(tone) }
        var reference: [[Float]]?
        for _ in 0..<3 {
            engine.mix = 0
            for index in 0..<12 {
                let marker = [Float](repeating: Float(index) / 100, count: hop)
                let actual = try engine.process(marker)
                if index > engine.look {
                    let expected = Float(index - 1 - engine.look) / 100
                    #expect(actual.allSatisfy { $0 == expected })
                }
            }
            engine.mix = 1
            let resumed = try (0..<16).map { _ in try engine.process(tone) }
            if let reference {
                for (actual, expected) in zip(resumed, reference) {
                    #expect(zip(actual, expected).allSatisfy { abs($0 - $1) < 1e-5 })
                }
            }
            reference = resumed
        }
    }
}

@Test func enhancerRejectsInvalidModelMetadata() throws {
    let shape = Enhancer.Layout.spectrumShape
    func layout(_ metadata: [String: String]) throws -> Enhancer.Layout {
        try Enhancer.Layout(inputs: ["x": shape], outputs: ["y": shape], metadata: metadata)
    }
    let legacy = try layout([:])
    #expect(legacy.look == 0)
    #expect(legacy.compression == 0.3)
    for value in ["-1", "2.5", "101", String(Int.max), "bad", ""] {
        #expect(throws: Enhancer.FrameError.metadata("look")) { try layout(["look": value]) }
    }
    for value in ["0", "-0.2", "1.2", "nan", "inf", "1e-44", "bad", ""] {
        #expect(throws: Enhancer.FrameError.metadata("compress")) { try layout(["compress": value]) }
    }
}

@Test func enhancerRejectsMissingIncompatibleOrOversizedModelFeatures() {
    let shape = Enhancer.Layout.spectrumShape
    let inputs: [String: [NSNumber]] = ["x": shape, "history": [2, 4]]
    let outputs: [String: [NSNumber]] = ["y": shape, "history_out": [2, 4]]
    for wrong: [NSNumber]? in [nil, [962], [1, 1, 961], [1, 2, 481]] {
        var badInputs = inputs
        badInputs["x"] = wrong
        #expect(throws: Enhancer.FrameError.feature("x")) {
            try Enhancer.Layout(inputs: badInputs, outputs: outputs, metadata: [:])
        }
        var badOutputs = outputs
        badOutputs["y"] = wrong
        #expect(throws: Enhancer.FrameError.feature("y")) {
            try Enhancer.Layout(inputs: inputs, outputs: badOutputs, metadata: [:])
        }
        badOutputs = outputs
        badOutputs["history_out"] = wrong
        #expect(throws: Enhancer.FrameError.feature("history_out")) {
            try Enhancer.Layout(inputs: inputs, outputs: badOutputs, metadata: [:])
        }
    }
    for wrong: [NSNumber] in [[], [-1], [0, 1], [2, NSNumber(value: Int.max)]] {
        #expect(throws: Enhancer.FrameError.feature("history")) {
            try Enhancer.Layout(inputs: ["x": shape, "history": wrong], outputs: outputs, metadata: [:])
        }
    }
}

@Test func enhancerChecksActualPredictionBeforePublishingState() throws {
    let shape = Enhancer.Layout.spectrumShape
    let layout = try Enhancer.Layout(inputs: ["x": shape, "history": [2, 4]],
                                     outputs: ["y": shape, "history_out": [2, 4]], metadata: [:])
    let valid = try MLMultiArray(shape: shape, dataType: .float32)
    valid.withUnsafeMutableBytes { bytes, _ in
        _ = bytes.initializeMemory(as: Float.self, repeating: 0)
    }
    let history = try MLMultiArray(shape: [2, 4], dataType: .float32)
    let wrong = try MLMultiArray(shape: [4, 2], dataType: .float32)
    let validResult = try layout.read(MLDictionaryFeatureProvider(dictionary: ["y": valid, "history_out": history]))
    #expect(validResult.state["history"] === history)
    #expect(validResult.estimate.count == 2 * bins)
    for invalid: Any? in [nil, "not an array", wrong] {
        var features: [String: Any] = ["y": valid]
        features["history_out"] = invalid
        #expect(throws: Enhancer.FrameError.feature("history_out")) {
            try layout.read(MLDictionaryFeatureProvider(dictionary: features))
        }
        features = ["history_out": history]
        features["y"] = invalid
        #expect(throws: Enhancer.FrameError.feature("y")) {
            try layout.read(MLDictionaryFeatureProvider(dictionary: features))
        }
    }
    valid[0] = NSNumber(value: Float.nan)
    #expect(throws: Enhancer.FrameError.feature("y")) {
        try layout.read(MLDictionaryFeatureProvider(dictionary: ["y": valid, "history_out": history]))
    }
}
