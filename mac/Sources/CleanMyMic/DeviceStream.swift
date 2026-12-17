import AudioToolbox
import AVFoundation
import CoreAudio

/// Capture and render on the requested device itself. No default-device audio unit,
/// no aggregate to follow during Bluetooth profile changes, no speaker fallback.
nonisolated struct StreamFormat: Equatable, Sendable {
    let rate: Double
    let channels: Int
    let planar: Bool

    init(_ stream: AudioStreamBasicDescription) throws {
        let flags = stream.mFormatFlags
        let planar = flags & kAudioFormatFlagIsNonInterleaved != 0
        let channels = Int(stream.mChannelsPerFrame)
        guard stream.mFormatID == kAudioFormatLinearPCM,
              flags & kAudioFormatFlagIsFloat != 0,
              flags & kAudioFormatFlagIsBigEndian == 0,
              stream.mBitsPerChannel == 32, (1...128).contains(channels),
              stream.mBytesPerFrame == (planar ? 4 : 4 * channels),
              (8_000...384_000).contains(stream.mSampleRate) else { throw StreamFailure.unsupported }
        self.rate = stream.mSampleRate
        self.channels = channels
        self.planar = planar
    }

    static func read(_ device: AudioDeviceID, input: Bool) throws -> Self {
        var property = address(kAudioDevicePropertyStreamFormat,
                               input ? kAudioDevicePropertyScopeInput : kAudioDevicePropertyScopeOutput)
        var stream = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout.size(ofValue: stream))
        let status = AudioObjectGetPropertyData(device, &property, 0, nil, &size, &stream)
        guard status == noErr, size == MemoryLayout.size(ofValue: stream) else { throw AudioError.device(status) }
        return try Self(stream)
    }
}

nonisolated enum StreamFailure: Error, CustomStringConvertible {
    case unsupported, route, conversion, processing, buffer
    var description: String {
        switch self {
        case .unsupported: "Unsupported audio format. Choose a different device."
        case .route: "Audio device changed. Check the selected microphone."
        case .conversion: "Sample rate conversion failed."
        case .processing: "Voice processing stopped. Check the selected model."
        case .buffer: "Audio device returned an unexpected buffer."
        }
    }
}

/// Lifecycle is serialized by Pipeline. The callback owns no reference to the endpoint.
nonisolated final class DeviceStream {
    let device: AudioDeviceID
    let uid: String
    let input: Bool
    private(set) var format: StreamFormat
    private var registration: AudioDeviceIOProcID?
    private var formatListener: AudioObjectPropertyListenerBlock?
    private static let formatQueue = DispatchQueue(label: "CleanMyMic.device-format", qos: .userInitiated)

    init(device: AudioDeviceID, uid: String, input: Bool) throws {
        guard !uid.isEmpty, deviceUID(device) == uid else { throw StreamFailure.route }
        self.device = device
        self.uid = uid
        self.input = input
        self.format = try StreamFormat.read(device, input: input)
    }

    var isCurrent: Bool {
        deviceUID(device) == uid && (try? StreamFormat.read(device, input: input)) == format
    }

    func start(allowProfileChange: Bool = false, _ callback: @escaping AudioDeviceIOBlock) throws {
        guard registration == nil, deviceUID(device) == uid, allowProfileChange || isCurrent else {
            throw StreamFailure.route
        }
        var token: AudioDeviceIOProcID?
        var status = AudioDeviceCreateIOProcIDWithBlock(&token, device, nil, callback)
        guard status == noErr, let token else { throw AudioError.device(status) }
        registration = token
        status = AudioDeviceStart(device, token)
        guard status == noErr else {
            stop()
            throw AudioError.device(status)
        }
        do {
            format = try Self.startedFormat(expected: format, reported: StreamFormat.read(device, input: input),
                                            sameDevice: deviceUID(device) == uid, adaptable: allowProfileChange)
        } catch {
            stop()
            throw error
        }
    }

    /// The Bluetooth profile can be negotiated by AudioDeviceStart itself.
    /// Keep the device open while rebuilding the converter for its new format.
    static func startedFormat(expected: StreamFormat, reported: StreamFormat,
                              sameDevice: Bool, adaptable: Bool) throws -> StreamFormat {
        guard sameDevice, adaptable || reported == expected else { throw StreamFailure.route }
        return reported
    }

    /// Some headsets negotiate asynchronously, with no device-list change.
    /// Reject the old sample clock immediately instead of waiting for the health poll.
    func watchFormat(_ changed: @escaping @Sendable () -> Void) {
        guard registration != nil, formatListener == nil else { return }
        let device = device
        let uid = uid
        let input = input
        let expected = format
        var property = address(kAudioDevicePropertyStreamFormat,
                               input ? kAudioDevicePropertyScopeInput : kAudioDevicePropertyScopeOutput)
        let listener: AudioObjectPropertyListenerBlock = { _, _ in
            if deviceUID(device) != uid || (try? StreamFormat.read(device, input: input)) != expected {
                changed()
            }
        }
        if AudioObjectAddPropertyListenerBlock(device, &property, Self.formatQueue, listener) == noErr {
            formatListener = listener
        }
    }

    func stop() {
        if let listener = formatListener {
            var property = address(kAudioDevicePropertyStreamFormat,
                                   input ? kAudioDevicePropertyScopeInput : kAudioDevicePropertyScopeOutput)
            AudioObjectRemovePropertyListenerBlock(device, &property, Self.formatQueue, listener)
            formatListener = nil
        }
        guard let registration else { return }
        self.registration = nil
        let stopped = AudioDeviceStop(device, registration)
        let destroyed = AudioDeviceDestroyIOProcID(device, registration)
        if stopped != noErr || destroyed != noErr {
            AppLog.shared.warn("device", "release device=\(device) stop=\(stopped) destroy=\(destroyed)")
        }
    }

    deinit { stop() }
}

/// Only used by the worker, never allocated or called on the Core Audio I/O thread.
nonisolated final class MonoRateConverter {
    private let converter: AVAudioConverter
    private let source: AVAudioPCMBuffer
    private let target: AVAudioPCMBuffer

    init(from: Double, to: Double, capacity: Int) throws {
        guard (8_000...384_000).contains(from), (8_000...384_000).contains(to),
              (1...8192).contains(capacity),
              let input = AVAudioFormat(standardFormatWithSampleRate: from, channels: 1),
              let output = AVAudioFormat(standardFormatWithSampleRate: to, channels: 1),
              let converter = AVAudioConverter(from: input, to: output),
              let source = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(capacity)),
              let target = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: AVAudioFrameCount(ceil(Double(capacity) * to / from)) + 256)
        else { throw StreamFailure.conversion }
        self.converter = converter
        self.source = source
        self.target = target
    }

    func reset() { converter.reset() }

    func convert(_ samples: [Float]) throws -> [Float] {
        guard !samples.isEmpty, samples.count <= source.frameCapacity,
              let input = source.floatChannelData?[0], let output = target.floatChannelData?[0]
        else { throw StreamFailure.conversion }
        source.frameLength = AVAudioFrameCount(samples.count)
        input.update(from: samples, count: samples.count)
        target.frameLength = 0
        nonisolated(unsafe) var fed = false
        nonisolated(unsafe) let buffer = source
        var error: NSError?
        let status = converter.convert(to: target, error: &error) { _, status in
            guard !fed else {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard fed, error == nil, status == .haveData || status == .inputRanDry else {
            throw StreamFailure.conversion
        }
        return Array(UnsafeBufferPointer(start: output, count: Int(target.frameLength)))
    }
}


/// Swaps the whole buffer pair after a profile negotiation, before the worker
/// starts. An in-flight callback can only write to the retired, silenced pair.
nonisolated final class StreamBinding: @unchecked Sendable {
    private let lock = NSLock()
    private var active: AudioTransport
    private var closed = false
    private var inputFormat: StreamFormat
    private var outputFormat: StreamFormat
    private let burst: Int

    init(input: StreamFormat, output: StreamFormat, burstMilliseconds: Int = 20) {
        self.burst = burstMilliseconds
        inputFormat = input
        outputFormat = output
        active = AudioTransport(input: input, output: output, burstMilliseconds: burstMilliseconds)
    }

    var transport: AudioTransport { lock.withLock { active } }

    func bind(input: StreamFormat, output: StreamFormat) throws {
        guard input != inputFormat || output != outputFormat else {
            guard !transport.isStopped else { throw StreamFailure.buffer }
            return
        }
        let replacement = AudioTransport(input: input, output: output, burstMilliseconds: burst)
        let old = try lock.withLock {
            guard !closed else { throw CancellationError() }
            let old = active
            active = replacement
            inputFormat = input
            outputFormat = output
            return old
        }
        old.stop()
    }

    func close() {
        let current = lock.withLock {
            closed = true
            return active
        }
        current.stop()
    }
}
