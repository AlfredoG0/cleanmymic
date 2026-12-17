import Foundation
import Testing
@testable import CleanMyMic

@Test func aSustainedWeakVoiceGetsMutedUntilTheEnrolledSpeechReturns() throws {
    var gate = SpeakerPresence()
    let raw = [Float](repeating: 0.1, count: 1280)
    let suppressed = [Float](repeating: 0.005, count: 1280)
    var calls = 0
    var last = [Float]()
    for index in 0..<12 {
        last = try gate.apply(input: raw, isolated: index == 0 ? Array(suppressed.dropLast(384)) : suppressed) { voice in
            #expect(voice.count <= 19_200)
            calls += 1
            return 0.05
        }
    }
    #expect(last.allSatisfy { $0 == 0 })
    #expect(calls >= 1 && calls <= 5)
    for _ in 0..<4 { last = try gate.apply(input: raw, isolated: raw) { _ in 0.62 } }
    #expect(last == raw)
}

@Test func silenceNeedsNoComparisonAndASoftSyllableDoesNotMuteTrustedSpeech() throws {
    var gate = SpeakerPresence()
    let voice = [Float](repeating: 0.05, count: 1280)
    let soft = [Float](repeating: 0.002, count: 1280)
    let silence = [Float](repeating: 0, count: 1280)
    for index in 0..<30 {
        let input = index < 10 ? silence : voice
        let output = index == 15 ? soft : input
        let next = try gate.apply(input: input, isolated: output) { _ in
            #expect(index >= 10 && index != 15)
            return 0.65
        }
        #expect(next == output)
    }
}

@Test func mismatchedOrNonfiniteSpeakerBuffersCannotBeRendered() throws {
    var gate = SpeakerPresence()
    func process(_ input: [Float], _ output: [Float]) throws -> [Float] {
        try gate.apply(input: input, isolated: output) { _ in 0.8 }
    }
    #expect(throws: StreamFailure.buffer) { try process([0], []) }
    #expect(throws: StreamFailure.buffer) { try process([1], [1, 1]) }
    #expect(throws: StreamFailure.processing) { try process([.nan], [1]) }
    #expect(throws: StreamFailure.processing) { try process([1], [.infinity]) }
}

@Test func theFirstStrongMatchingSyllableAfterSuppressionIsNotSilenced() throws {
    var gate = SpeakerPresence()
    let speech = [Float](repeating: 0.1, count: 1280)
    let weak = [Float](repeating: 0.005, count: 1280)
    for index in 0..<3 {
        let output = index == 0 ? Array(weak.dropLast(384)) : weak
        _ = try gate.apply(input: speech, isolated: output) { _ in 0.05 }
    }
    var comparisons = 0
    let onset = try gate.apply(input: speech, isolated: speech) { _ in
        comparisons += 1
        return 0.62
    }
    #expect(comparisons == 1)
    #expect(onset.dropFirst(64).allSatisfy { $0 == 0.1 })
}

@Test func unchangedCompetingSpeechIsCheckedEvenIfTheSeparatorKeepsItLoud() throws {
    var gate = SpeakerPresence()
    let speech = [Float](repeating: 0.1, count: 1280)
    let output = [Float](repeating: 0.108, count: 1280)
    var comparisons = 0
    for index in 0..<40 {
        let block = try gate.apply(input: speech, isolated: index == 0 ? Array(output.dropLast(384)) : output) { _ in
            comparisons += 1
            return 0.11
        }
        if index > 8 { #expect(block.allSatisfy { $0 == 0 }) }
    }
    #expect((4...15).contains(comparisons))
    var recovered: [Float] = []
    for _ in 0..<4 {
        recovered = try gate.apply(input: speech, isolated: output) { _ in 0.65 }
    }
    #expect(recovered.dropFirst(64).allSatisfy { $0 == 0.108 })
}

@Test func alreadySeparatedSpeechHasNoExtraComparisonOrDelay() throws {
    var gate = SpeakerPresence()
    let mixed = (0..<1280).map { $0.isMultiple(of: 2) ? Float(0.05) : -0.1 }
    let isolated = [Float](repeating: 0.045, count: 1280)
    for _ in 0..<50 {
        let block = try gate.apply(input: mixed, isolated: isolated) { _ in
            Issue.record("Separated speech should stay on the fast path")
            return 0
        }
        #expect(block == isolated)
    }
}

@Test func invalidComparisonFailsInsteadOfOpeningAnUncertainStream() {
    var gate = SpeakerPresence()
    let speech = [Float](repeating: 0.1, count: 1280)
    #expect(throws: StreamFailure.processing) {
        for _ in 0..<10 {
            _ = try gate.apply(input: speech, isolated: speech) { _ in .nan }
        }
    }
}

@Test func anEnrolledOnsetCanReleaseBothGatesAfterACompetingVoiceAndAWeakRun() throws {
    let loud = [Float](repeating: 0.1, count: 1280)
    let restored = [Float](repeating: 0.108, count: 1280)
    let weak = [Float](repeating: 0.005, count: 1280)
    for score: Float in [0.1, 0.3, 0.499, 0.5, 0.62] {
        var gate = SpeakerPresence()
        for index in 0..<7 {
            let block = index == 0 ? Array(restored.dropLast(384)) : restored
            _ = try gate.apply(input: loud, isolated: block) { _ in 0.11 }
        }
        for _ in 0..<3 {
            _ = try gate.apply(input: loud, isolated: weak) { _ in 0.05 }
        }
        let first = try gate.apply(input: loud, isolated: restored) { _ in score }
        let expected: Float = score >= 0.5 ? 0.108 : 0
        #expect(first.dropFirst(64).allSatisfy { $0 == expected })
    }
}

@Test func intermittentWeakPacketsCannotLockOutFutureChecks() throws {
    let voice = [Float](repeating: 0.1, count: 1280)
    let strong = [Float](repeating: 0.108, count: 1280)
    let weak = [Float](repeating: 0.005, count: 1280)
    var gate = SpeakerPresence()
    for index in 0..<7 {
        let block = index == 0 ? Array(strong.dropLast(384)) : strong
        _ = try gate.apply(input: voice, isolated: block) { _ in 0.11 }
    }
    var attempts = 0
    for index in 0..<24 {
        let isolated = index.isMultiple(of: 6) ? weak : strong
        let output = try gate.apply(input: voice, isolated: isolated) { _ in
            attempts += 1
            return 0.65
        }
        if index > 3 && !index.isMultiple(of: 6) {
            try #require(output == strong)
        }
    }
    #expect(attempts > 0)
}
