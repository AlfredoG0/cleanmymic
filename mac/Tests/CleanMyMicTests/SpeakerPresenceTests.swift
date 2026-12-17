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
            #expect(voice.count <= 10240)
            calls += 1
            return 0.05
        }
    }
    #expect(last.allSatisfy { $0 == 0 })
    #expect(calls >= 1 && calls <= 5)
    for _ in 0..<4 { last = try gate.apply(input: raw, isolated: raw) { _ in 0.62 } }
    #expect(last == raw)
}

@Test func aSingleSoftSyllableOrQuietRoomDoesNotTriggerSpeakerComparison() throws {
    var gate = SpeakerPresence()
    let voice = [Float](repeating: 0.05, count: 1280)
    let soft = [Float](repeating: 0.002, count: 1280)
    let silence = [Float](repeating: 0, count: 1280)
    for index in 0..<30 {
        let input = index < 10 ? silence : voice
        let output = index == 15 ? soft : input
        let next = try gate.apply(input: input, isolated: output) { _ in
            Issue.record("Strong speech and silence must avoid an extra model call")
            return 0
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
