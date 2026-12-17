import AVFoundation
import CoreAudio
import Foundation

// Only the simulation thread creates, drives and stops these two callbacks.
nonisolated final class DeviceStream {
    nonisolated(unsafe) static var capture: AudioDeviceIOBlock?
    nonisolated(unsafe) static var playback: AudioDeviceIOBlock?
    let device: AudioDeviceID
    let uid: String
    let input: Bool
    var format: StreamFormat
    var isCurrent: Bool { true }

    init(device: AudioDeviceID, uid: String, input: Bool) throws {
        self.device = device
        self.uid = uid
        self.input = input
        format = try Self.description(rate: 48000, channels: input ? 1 : 2)
    }

    static func description(rate: Double, channels: UInt32) throws -> StreamFormat {
        let bytes = 4 * channels
        return try StreamFormat(AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: bytes,
                mFramesPerPacket: 1, mBytesPerFrame: bytes, mChannelsPerFrame: channels,
                mBitsPerChannel: 32, mReserved: 0))
    }

    func start(allowProfileChange: Bool = false, _ callback: @escaping AudioDeviceIOBlock) throws {
        if input {
            guard allowProfileChange else { throw StreamFailure.route }
            format = try Self.description(rate: 24000, channels: 1)
            Self.capture = callback
        } else {
            Self.playback = callback
        }
    }
    func watchFormat(_ changed: @escaping @Sendable () -> Void) {}
    func stop() {
        if input { Self.capture = nil } else { Self.playback = nil }
    }

    static func tick(input: Bool, samples: inout [Float]) throws {
        guard let callback = input ? capture : playback else { throw StreamFailure.route }
        var timestamp = AudioTimeStamp()
        samples.withUnsafeMutableBytes { bytes in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: input ? 1 : 2, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
            var empty = AudioBufferList()
            withUnsafePointer(to: &timestamp) { time in
                if input { callback(time, &list, time, &empty, time) }
                else { callback(time, &empty, time, &list, time) }
            }
        }
    }
}

nonisolated func audioDevices() -> [AudioDevice] {
    [AudioDevice(id: 1, uid: "test-headset", name: "Test", inputs: true, outputs: false,
                 transport: kAudioDeviceTransportTypeBluetooth),
     AudioDevice(id: 2, uid: cableUID, name: "Sink", inputs: false, outputs: true),
     AudioDevice(id: 3, uid: micUID, name: "Reader", inputs: true, outputs: false)]
}

@main
struct Simulation {
    static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    struct Capture {
        var samples: [Float] = []
        var sourceEnd = 0
        let label: String
    }

    static func run(model: URL, profile: SpeakerProfile?, audio: [Float], toggle: Bool = false) throws -> Capture {
        let label = profile == nil ? (toggle ? "Studio-toggle" : "Studio") : "VoxLock"
        var reception = Capture(label: label)
        let pipeline = try Pipeline(model: model, input: 1, output: 2, mix: 1,
                                    expectedSource: "test-headset", expectedOutput: cableUID,
                                    speakerProfile: profile) { print("Pipeline error", $0) }
        try pipeline.start()
        defer { pipeline.stop() }
        let start = now()
        var captured = 0
        var rendered = 0
        var first: Double?
        var firstAudible: Int?
        var firstSignal: Int?
        var lastAudible = 0
        var endSignal = 0
        var cable = [Float](repeating: 0, count: 1024)
        let padded = audio + [Float](repeating: 0, count: 24000)
        let threshold: Float = 0.002
        while captured + 480 <= padded.count {
            let nextInput = Double(captured + 480) / 24000
            let nextOutput = Double(rendered + 512) / 48000
            let remaining = start + min(nextInput, nextOutput) - now()
            if remaining > 0 { Thread.sleep(forTimeInterval: remaining) }
            if nextInput <= nextOutput {
                var packet = Array(padded[captured..<(captured + 480)])
                if toggle && captured == 48_000 { pipeline.setMix(0) }
                if toggle && captured == 96_000 { pipeline.setMix(1) }
                try DeviceStream.tick(input: true, samples: &packet)
                captured += 480
                if packet.contains(where: { abs($0) > threshold }) {
                    firstSignal = firstSignal ?? captured
                    endSignal = captured
                }
            } else {
                try DeviceStream.tick(input: false, samples: &cable)
                rendered += 512
                if first == nil && pipeline.samplesDelivered > 0 { first = now() - start }
                if cable.contains(where: { abs($0) > threshold }) {
                    firstAudible = firstAudible ?? rendered
                    lastAudible = rendered
                }
                for index in stride(from: 0, to: cable.count, by: 2) {
                    reception.samples.append(cable[index])
                    guard cable[index].isFinite, cable[index] == cable[index + 1] else { throw StreamFailure.buffer }
                }
            }
        }
        let counters = pipeline.stats
        let tail = Double(lastAudible) / 48000 - Double(endSignal) / 24000
        guard let firstAudible, let firstSignal, let first else { throw StreamFailure.buffer }
        let onset = Double(firstAudible) / 48000 - Double(firstSignal) / 24000
        print(label, String(format: "onsetDifference=%.1fms", onset * 1000),
              String(format: "firstDelivery=%.1fms tailDifference=%.1fms", first * 1000, tail * 1000),
              "captured", counters.received, "delivered", counters.delivered, "inputDrops", counters.inputDrops,
              "outputDrops", counters.outputDrops, "startupZeros", counters.startupPadding, "gapZeros", counters.padding)
        // One second of trailing input lets us *observe* discarded audio at each possible
        // release instant. Bound delays and artificial padding independently of throughput.
        guard (0...0.4).contains(first), (-0.04...0.45).contains(onset), (-0.04...0.45).contains(tail),
              counters.padding <= 2400, lastAudible > 0, !counters.invalid, counters.inputDrops == 0,
              counters.outputDrops == 0, Double(counters.delivered) / Double(rendered) > 0.9 else {
            throw StreamFailure.buffer
        }
        reception.sourceEnd = endSignal * 2
        return reception
    }

    static func main() async {
        do { try await evaluate() }
        catch {
            print("Simulation failed", error)
            exit(1)
        }
    }

    static func evaluate() async throws {
        let model = URL(fileURLWithPath: CommandLine.arguments[1])
        let directory = URL(fileURLWithPath: CommandLine.arguments[2])
        let scratch = URL(fileURLWithPath: CommandLine.arguments[3])
        let reference = try MandarinBenchmark.say(1, at: scratch.appendingPathComponent("enrollment.aiff"), enrollment: true)
        let voice = try MandarinBenchmark.say(1, at: scratch.appendingPathComponent("input.aiff"))
        let converter = try MonoRateConverter(from: 24000, to: 16000, capacity: 240)
        var pcm: [Float] = []
        for start in stride(from: 0, through: reference.count - 240, by: 240) {
            pcm += try converter.convert(Array(reference[start..<(start + 240)]))
            if pcm.count >= 48000 { break }
        }
        let profile = try SpeakerProfile(directory: directory, reference: Array(pcm.prefix(48000)))
        let audio = [Float](repeating: 0, count: 6000) + voice
        let captures = try [
            run(model: model, profile: nil, audio: audio),
            run(model: model, profile: nil, audio: audio, toggle: true),
            run(model: model, profile: profile, audio: audio),
            run(model: model, profile: profile, audio: audio)
        ]
        let expected = MandarinBenchmark.letters(MandarinBenchmark.phrases[1])
        for capture in captures {
            for milliseconds in [0, 100, 250, 500] {
                let end = capture.sourceEnd + milliseconds * 48
                guard end <= capture.samples.count else { throw StreamFailure.buffer }
                let received = Array(capture.samples.prefix(end))
                let words = try await MandarinBenchmark.transcribe(received, at: scratch.appendingPathComponent("cutoff.wav"))
                let errors = MandarinBenchmark.editDistance(expected, MandarinBenchmark.letters(words))
                print(capture.label, "releaseMS=\(milliseconds) edits=\(errors)/\(expected.count)")
            }
        }
    }
}
