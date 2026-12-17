import AVFoundation
import CoreAudio
import Foundation

nonisolated enum SpeakerStage: Equatable, Sendable {
    case empty, countdown(Int), recording(Int), preparing, ready, failed

    var busy: Bool {
        switch self {
        case .countdown, .recording, .preparing: true
        case .empty, .ready, .failed: false
        }
    }
}

/// If a reader interrupts setup, do not send the rest of the enrollment cue
/// to that reader via either the ordinary pipeline or the optional recorder.
nonisolated struct EnrollmentInterlock {
    private var interrupted = false
    private var guardUntil = -Double.infinity

    mutating func cancel(now: Double, readerDetected: Bool = false) {
        interrupted = interrupted || readerDetected
        guardUntil = now + 0.5
    }

    func protecting(now: Double) -> Bool {
        interrupted || now <= guardUntil
    }

    mutating func allowsDelivery(active: Bool, now: Double) -> Bool {
        if !active {
            if interrupted { guardUntil = -Double.infinity }
            interrupted = false
        } else if now <= guardUntil {
            interrupted = true
        }
        return !interrupted
    }
}

/// The profile and all audio stay in RAM. Only the enrollment action constructs it.
/// Each new consumer resets the model and invalidates late work from older consumers.
nonisolated final class SpeakerProfile: @unchecked Sendable {
    private let lock = NSLock()
    private let engine: TargetSpeaker
    private let resources: RecoveryResources
    private let voice: [Float]
    private var generation = 0

    init(directory: URL, reference: [Float]) throws {
        guard Self.acceptable(reference) else { throw TargetSpeaker.Failure.invalidReference }
        let parent = directory.deletingLastPathComponent()
        // Installed bundles put the encoder next to the VoxLock directory.
        // A source checkout keeps the same verified assets in models/Recovery.
        let encoderPath = FileManager.default.fileExists(atPath: parent.appendingPathComponent("CAM++.onnx").path)
            ? parent : parent.appendingPathComponent("Recovery")
        guard let resources = RecoveryResources(directory: encoderPath), let voice = resources.encodeVoice(reference)
        else { throw TargetSpeaker.Failure.invalidModel }
        self.resources = resources
        self.voice = voice
        engine = try TargetSpeaker(directory: directory, reference: reference)
    }

    /// A level/duration/clipping check only. It cannot tell who spoke or whether voices overlapped.
    static func acceptable(_ reference: [Float]) -> Bool {
        guard reference.count == TargetSpeaker.referenceCount else { return false }
        var active = 0
        var clipped = 0
        let window = TargetSpeaker.sampleRate / 50
        for start in stride(from: 0, to: reference.count, by: window) {
            var energy: Float = 0
            var sum: Float = 0
            for value in reference[start..<(start + window)] {
                guard value.isFinite, abs(value) <= 1 else { return false }
                if abs(value) >= 0.999 { clipped += 1 }
                energy += value * value
                sum += value
            }
            let average = sum / Float(window)
            if energy / Float(window) - average * average > 0.000004 { active += 1 }
        }
        return active >= 50 && clipped * 100 < reference.count
    }

    func begin(replacing owner: Int? = nil) throws -> Int {
        try lock.withLock {
            if let owner, owner != generation { throw CancellationError() }
            if generation > 0 {
                try engine.reset()
            }
            generation += 1
            return generation
        }
    }

    func process(_ packet: [Float], generation requested: Int, presence: inout SpeakerPresence) throws -> [Float] {
        try lock.withLock {
            guard requested > 0, requested == generation else { throw CancellationError() }
            let isolated = try engine.process(packet)
            return try presence.apply(input: packet, isolated: isolated) { [resources, voice] samples in
                guard let current = resources.encodeVoice(samples), current.count == voice.count else {
                    throw TargetSpeaker.Failure.invalidOutput
                }
                return zip(voice, current).reduce(Float.zero) { $0 + $1.0 * $1.1 }
            }
        }
    }
}

/// Takes 10 ms input blocks, performs bounded native streaming inference and returns
/// variable-length 48 kHz blocks for the ordinary drift compensator and virtual cable.
nonisolated final class SpeakerStream {
    static let burstMilliseconds = TargetSpeaker.inputCount * 1000 / TargetSpeaker.sampleRate
    private let profile: SpeakerProfile
    private var generation: Int
    // Keep recent speech on the worker, never on the retained enrollment.
    private var presence = SpeakerPresence()
    private var input = SampleRing(capacity: TargetSpeaker.inputCount * 2)
    private var packet = [Float](repeating: 0, count: TargetSpeaker.inputCount)
    private let toCable: MonoRateConverter
    private var missingPackets = 0

    init(profile: SpeakerProfile) throws {
        self.profile = profile
        generation = try profile.begin()
        toCable = try MonoRateConverter(from: 16000, to: 48000, capacity: TargetSpeaker.inputCount * 2)
    }

    func reset() throws {
        generation = try profile.begin(replacing: generation)
        presence = SpeakerPresence()
        input.clear()
        toCable.reset()
        missingPackets = 0
    }

    func process(_ samples: [Float]) throws -> [Float] {
        guard samples.count <= TargetSpeaker.inputCount, samples.allSatisfy(\.isFinite),
              samples.withUnsafeBufferPointer({ input.append($0) }) == 0 else { throw StreamFailure.buffer }
        guard input.count >= packet.count else { return [] }
        _ = packet.withUnsafeMutableBufferPointer { input.read(into: $0) }
        for index in packet.indices { packet[index] = max(-1, min(1, packet[index])) }
        let processed = try profile.process(packet, generation: generation, presence: &presence)
        if processed.isEmpty {
            missingPackets += 1
            if missingPackets > 3 { throw StreamFailure.processing }
            return []
        }
        missingPackets = 0
        let upsampled = try toCable.convert(processed)
        guard upsampled.allSatisfy(\.isFinite) else { throw StreamFailure.processing }
        return upsampled.map { max(-1, min(1, $0)) }
    }
}

/// Capture exclusively for an explicit enrollment. This path has no file recorder,
/// playback endpoint, system tap or reference to the virtual cable's write device.
nonisolated enum SpeakerEnrollment {
    enum Interruption: Error { case reader }

    private static func requireIdle(_ publicMic: AudioDeviceID) throws {
        if try otherAppIsRecording(from: publicMic) { throw Interruption.reader }
    }

    @concurrent
    static func capture(device: AudioDeviceID, uid: String, publicMic: AudioDeviceID,
                        remaining: @escaping @Sendable (Int) -> Void) async throws -> [Float] {
        try requireIdle(publicMic)
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized, try !deviceIsRunning(device),
              audioDevices().contains(where: { $0.id == device && $0.uid == uid && $0.isMicrophoneSource })
        else { throw StreamFailure.route }
        let stream = try DeviceStream(device: device, uid: uid, input: true)
        let binding = StreamBinding(input: stream.format, output: stream.format)
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            binding.close()
        }
        defer {
            timeout.cancel()
            binding.close()
            stream.stop()
        }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try stream.start(allowProfileChange: true) { _, input, _, _, _ in binding.transport.receive(input) }
            try binding.bind(input: stream.format, output: stream.format)
            let rate = stream.format.rate
            let transport = binding.transport
            var chunk = [Float](repeating: 0, count: Int(ceil(rate / 100)))
            let converter = rate == 16000 ? nil : try MonoRateConverter(from: rate, to: 16000, capacity: chunk.count)
            var reference: [Float] = []
            reference.reserveCapacity(TargetSpeaker.referenceCount)
            var lastRemaining = 0
            var index = 0
            while reference.count < TargetSpeaker.referenceCount {
                try Task.checkCancellation()
                if index.isMultiple(of: 10) {
                    try requireIdle(publicMic)
                    guard stream.isCurrent else { throw StreamFailure.route }
                }
                let seconds = 3 - reference.count / TargetSpeaker.sampleRate
                if seconds != lastRemaining {
                    remaining(seconds)
                    lastRemaining = seconds
                }
                guard transport.take(into: &chunk) == false else { throw StreamFailure.buffer }
                let converted = try converter?.convert(chunk) ?? chunk
                let needed = TargetSpeaker.referenceCount - reference.count
                reference.append(contentsOf: converted.prefix(needed).map { max(-1, min(1, $0)) })
                index += 1
            }
            try Task.checkCancellation()
            try requireIdle(publicMic)
            guard stream.isCurrent, !transport.isStopped, transport.stats.inputDrops == 0 else { throw StreamFailure.route }
            return reference
        } onCancel: {
            binding.close()
        }
    }
}
