import AVFoundation
import CoreAudio
import Foundation
import Testing
@testable import CleanMyMic

private func monoFormat(_ rate: Double) throws -> StreamFormat {
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
    return try StreamFormat(format.streamDescription.pointee)
}

@Test func headsetProfileChangeBindsToNegotiatedFormatWithoutClosingTheDevice() throws {
    let before = try monoFormat(48000)
    let after = try monoFormat(24000)
    let changed = try DeviceStream.startedFormat(expected: before, reported: after,
                                                  sameDevice: true, adaptable: true)
    #expect(changed == after)
    #expect(throws: StreamFailure.route) {
        try DeviceStream.startedFormat(expected: before, reported: after, sameDevice: true, adaptable: false)
    }
    #expect(throws: StreamFailure.route) {
        try DeviceStream.startedFormat(expected: before, reported: before, sameDevice: false, adaptable: true)
    }

    let binding = StreamBinding(input: before, output: before)
    let old = binding.transport
    old.enqueue([Float](repeating: 0.25, count: 960))
    try binding.bind(input: changed, output: before)
    #expect(old.isStopped)
    #expect(old.queuedAt48k == 0)
    #expect(!binding.transport.isStopped)
    #expect(binding.transport.queuedAt48k == 0)
    let current = binding.transport
    try binding.bind(input: changed, output: before)
    #expect(binding.transport === current)
    binding.close()
    #expect(current.isStopped)
    #expect(throws: CancellationError.self) {
        try binding.bind(input: before, output: before)
    }
    #expect(binding.transport.isStopped)
}

@Test func enrollmentRejectsSilenceClippingAndTooLittleActiveSpeech() {
    let length = TargetSpeaker.referenceCount
    let reference = (0..<length).map { Float(0.04 * sin(0.052 * Double($0))) }
    #expect(SpeakerProfile.acceptable(reference))
    #expect(!SpeakerProfile.acceptable([]))
    #expect(!SpeakerProfile.acceptable(Array(reference.dropFirst())))
    for value: Float in [0, 0.7, .infinity, .nan] {
        #expect(!SpeakerProfile.acceptable([Float](repeating: value, count: length)))
    }
    var clipped = reference
    for index in 0..<500 { clipped[index] = 1 }
    #expect(!SpeakerProfile.acceptable(clipped))
    let short = Array(reference.prefix(8000)) + [Float](repeating: 0, count: length - 8000)
    #expect(!SpeakerProfile.acceptable(short))
}

@Test func onlyExplicitSetupStagesCanReadTheMicrophoneForEnrollment() {
    for stage in [SpeakerStage.empty, .failed, .ready] { #expect(!stage.busy) }
    for stage in [SpeakerStage.countdown(2), .recording(3), .preparing] { #expect(stage.busy) }
    #expect((40...80).contains(SpeakerStream.burstMilliseconds))
}

#if RECOVERY
private let speakerPath = ProcessInfo.processInfo.environment["CLEANMYMIC_TEST_VOXLOCK"]

@Test(.enabled(if: speakerPath != nil))
func staleWorkersCannotContaminateANewEnrolledStream() throws {
    let directory = URL(fileURLWithPath: try #require(speakerPath))
    let reference = (0..<TargetSpeaker.referenceCount).map { Float(0.04 * sin(0.052 * Double($0))) }
    let profile = try SpeakerProfile(directory: directory, reference: reference)
    let old = try profile.begin()
    var oldPresence = SpeakerPresence()
    let superseded = try SpeakerStream(profile: profile)
    let session = try SpeakerStream(profile: profile)
    #expect(throws: CancellationError.self) { try superseded.reset() }
    #expect(throws: CancellationError.self) {
        try profile.process(Array(reference.prefix(TargetSpeaker.inputCount)), generation: old, presence: &oldPresence)
    }
    let packet = Array(reference.prefix(160))
    var output: [Float] = []
    for _ in 0..<100 { output += try session.process(packet) }
    #expect(output.allSatisfy { $0.isFinite && abs($0) <= 1 })
    #expect(output.count > 42000 && output.count < 48000)
    try session.reset()
    #expect(try session.process(packet).isEmpty)
    #expect(throws: StreamFailure.buffer) { try session.process([.nan]) }
}
#endif

@Test func anInterruptedEnrollmentMustNotResumeWhileTheSameReaderRemainsOpen() {
    var gate = EnrollmentInterlock()
    #expect(gate.allowsDelivery(active: true, now: 12) == true)
    gate.cancel(now: 13)
    #expect(gate.allowsDelivery(active: true, now: 13.1) == false)
    #expect(gate.allowsDelivery(active: true, now: 25) == false)
    #expect(gate.allowsDelivery(active: false, now: 30) == true)
    #expect(gate.allowsDelivery(active: true, now: 30.05) == true)
    gate.cancel(now: 31)
    #expect(gate.allowsDelivery(active: false, now: 31) == true)
    #expect(gate.allowsDelivery(active: true, now: 33) == true)
}

@Test func detectionInsideAnEnrollmentLocksOutEvenADelayedReaderNotification() {
    var gate = EnrollmentInterlock()
    gate.cancel(now: 10, readerDetected: true)
    #expect(gate.allowsDelivery(active: true, now: 30) == false)
    #expect(gate.allowsDelivery(active: false, now: 31) == true)
    #expect(gate.allowsDelivery(active: true, now: 31.01) == true)
}
