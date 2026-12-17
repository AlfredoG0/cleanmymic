import AVFoundation
import CoreAudio

nonisolated struct PlaybackWatch {
    private var lastSamples = 0
    private(set) var canRestart: Bool

    init(recovering: Bool) { canRestart = !recovering }

    mutating func advanced(to samples: Int) -> Bool {
        guard samples != lastSamples else { return false }
        lastSamples = samples
        canRestart = true
        return true
    }
}

/// A stream belongs to one pair of device UIDs. A new route gets new buffers,
/// converter state and a new model session. No shared default-device engine.
nonisolated final class Pipeline: @unchecked Sendable {
    private let capture: DeviceStream
    private let playback: DeviceStream
    private let binding: StreamBinding
    private var transport: AudioTransport { binding.transport }
    private let preview: Bool
    private let bufferMilliseconds: Int
    private var inputConverter: MonoRateConverter?
    private var outputConverter: MonoRateConverter?
    private let enhancer: Enhancer?
    private let speakerStream: SpeakerStream?
    private let echoCanceler: EchoCanceler?
    private let recorder: TakeRecorder?
    private let onError: @Sendable (String) -> Void
    private let lock = NSLock()
    private let lifecycle = NSLock()
    private var systemTap: SystemAudioTap?
    private var recovery: RecoveryResources?
    private var mix: Float
    private var studioPolish: Bool
    private var stopped = false
    private var frames = 0
    private var busy = 0.0
    private var workerStarted = false
    private let workerCompletion = DispatchGroup()
    private var takeUnavailable = false
    var recordingUnavailable: Bool { lock.withLock { takeUnavailable } }

    var framesDone: Int { lock.withLock { frames } }
    var msPerFrame: Double { lock.withLock { frames > 0 ? busy / Double(frames) * 1000 : 0 } }
    var samplesDelivered: Int { transport.stats.delivered }
    var inputRate: Double { capture.format.rate }
    var outputRate: Double { playback.format.rate }
    var stats: TransportStats { transport.stats }
    var echoTapActive: Bool { lock.withLock { systemTap != nil } }
    var onIntendedDevices: Bool { deviceMismatch == nil }
    var deviceMismatch: String? {
        if transport.stats.invalid { return StreamFailure.buffer.description }
        if !capture.isCurrent || !playback.isCurrent { return StreamFailure.route.description }
        if preview && (defaultDevice(input: false) != playback.device || !confirmedHeadphoneOutput(playback.device)) {
            return StreamFailure.route.description
        }
        return nil
    }

    // The headset supplies 20 ms packets, while the virtual cable can request
    // 512 frames (10.67 ms) at a time. Keep one additional packet available
    // across scheduling jitter, including after the drift controller settles.
    static func reserveMilliseconds(source: AudioDevice, preview: Bool, separating: Bool) -> Int {
        if separating { return SpeakerStream.burstMilliseconds }
        return source.isBluetooth && !preview ? 40 : 20
    }

    init(model: URL, input: AudioDeviceID, output: AudioDeviceID, mix: Float, studioPolish: Bool = false,
         echoCancellation: Bool = false, saveTakesDir: URL? = nil, micName: String = "mic", modelName: String = "model",
         preview: Bool = false, expectedSource: String? = nil, expectedOutput: String? = nil,
         speakerProfile: SpeakerProfile? = nil,
         onError: @escaping @Sendable (String) -> Void) throws {
        let devices = audioDevices()
        guard let source = devices.first(where: { $0.id == input && $0.isMicrophoneSource }),
              let destination = devices.first(where: { $0.id == output && $0.outputs }),
              expectedSource == nil || expectedSource == source.uid,
              expectedOutput == nil || expectedOutput == destination.uid,
              preview ? (defaultDevice(input: false) == output && headphoneTestBlocker(
                    output: destination, isSpeaker: !confirmedHeadphoneOutput(output), inCall: false) == nil)
                      : cleanMicOutput(in: devices)?.id == output
        else { throw StreamFailure.route }

        self.preview = preview
        capture = try DeviceStream(device: input, uid: source.uid, input: true)
        playback = try DeviceStream(device: output, uid: destination.uid, input: false)
        bufferMilliseconds = Self.reserveMilliseconds(source: source, preview: preview,
                                                       separating: speakerProfile != nil)
        binding = StreamBinding(input: capture.format, output: playback.format, burstMilliseconds: bufferMilliseconds)
        self.mix = mix
        self.studioPolish = studioPolish
        self.onError = onError
        if let speakerProfile {
            guard !preview, !echoCancellation else { throw StreamFailure.route }
            speakerStream = try SpeakerStream(profile: speakerProfile)
            enhancer = nil
            echoCanceler = nil
            recorder = nil
        } else {
            speakerStream = nil
            let enhancer = try Enhancer(model)
            enhancer.mix = mix
            enhancer.preamp.enabled = true
            enhancer.polish = StudioPolish(enabled: studioPolish, limitPeaks: true)
            self.enhancer = enhancer
            echoCanceler = echoCancellation && mix > 0 && !preview ? EchoCanceler() : nil
            if let saveTakesDir {
                recorder = TakeRecorder(dir: saveTakesDir, micName: micName, modelName: modelName,
                                        mix: mix, studioPolish: studioPolish, look: enhancer.look)
                if recorder == nil {
                    takeUnavailable = true
                    AppLog.shared.warn("recorder", "Cannot open optional recording. Continuing without it")
                }
            } else {
                recorder = nil
            }
        }
    }

    private func configureConverters() throws {
        let inputRate = capture.format.rate
        let processingRate = speakerStream == nil ? 48000.0 : 16000.0
        let outputRate = playback.format.rate
        inputConverter = inputRate == processingRate ? nil :
            try MonoRateConverter(from: inputRate, to: processingRate, capacity: Int(ceil(inputRate / 100)))
        outputConverter = outputRate == 48000 ? nil :
            try MonoRateConverter(from: 48000, to: outputRate, capacity: hop + 8)
    }

    func start() throws {
        let start = ProcessInfo.processInfo.systemUptime
        do {
            try lifecycle.withLock {
                guard !workerStarted, !stopped else { throw CancellationError() }
                try Task.checkCancellation()
                let bridge = binding
                // A headset can switch its profile while its microphone opens.
                // Keep the same UID pinned and negotiate the final format in place.
                if !preview {
                    try playback.start { _, _, _, output, _ in bridge.transport.render(output) }
                }
                try Task.checkCancellation()
                try capture.start(allowProfileChange: true) { _, input, _, _, _ in bridge.transport.receive(input) }
                try Task.checkCancellation()
                if preview {
                    try playback.start(allowProfileChange: true) { _, _, _, output, _ in bridge.transport.render(output) }
                }
                try bridge.bind(input: capture.format, output: playback.format)
                try configureConverters()
                let reportFailure = onError
                let invalidate: @Sendable () -> Void = {
                    guard bridge.transport.interrupt() else { return }
                    bridge.close()
                    reportFailure(StreamFailure.route.description)
                }
                capture.watchFormat(invalidate)
                playback.watchFormat(invalidate)
                try Task.checkCancellation()
                guard onIntendedDevices else { throw StreamFailure.route }
                if echoCanceler != nil {
                    let tap = SystemAudioTap.start()
                    tap?.clear()
                    lock.withLock { systemTap = tap }
                }
                try Task.checkCancellation()
                let worker = Thread {
                    defer { self.workerCompletion.leave() }
                    self.work()
                }
                worker.qualityOfService = .userInteractive
                workerStarted = true
                workerCompletion.enter()
                worker.start()
                let ms = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
                AppLog.shared.info("pipeline", "started direct in=\(capture.device) out=\(playback.device) rate=\(capture.format.rate) totalMs=\(ms)")
            }
        } catch {
            stop()
            throw error
        }
    }

    // Immediate delivery cutoff must not wait for Core Audio queries, startup or shutdown.
    func silence() { binding.close() }

    @discardableResult
    func stop(waitForWorker: Bool = false) -> Bool {
        silence()
        lifecycle.withLock {
            guard !stopped else { return }
            stopped = true
            capture.stop()
            playback.stop()
            let tap = lock.withLock {
                defer { systemTap = nil }
                return systemTap
            }
            tap?.stop()
            if !workerStarted { recorder?.close() }
            let totals = stats
            AppLog.shared.info("pipeline", "stopped frames=\(framesDone) delivered=\(totals.delivered) inputDrops=\(totals.inputDrops) outputDrops=\(totals.outputDrops) startupPadding=\(totals.startupPadding) padding=\(totals.padding)")
        }
        // Only on process teardown or in an explicit diagnostic. Ordinary
        // stop/restart must not wait for a slow inference or a file write.
        if waitForWorker && workerCompletion.wait(timeout: .now() + .milliseconds(600)) == .timedOut {
            AppLog.shared.warn("pipeline", "Worker is still finishing after audio stopped")
            return false
        }
        return true
    }

    func setMix(_ value: Float) { lock.withLock { mix = value } }
    func setStudioPolish(_ enabled: Bool) { lock.withLock { studioPolish = enabled } }
    func setRecovery(_ resources: RecoveryResources?) { lock.withLock { recovery = resources } }

    private func work() {
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "Processing live microphone input")
        defer {
            ProcessInfo.processInfo.endActivity(activity)
            recorder?.close()
        }
        let transport = binding.transport
        var chunk = [Float](repeating: 0, count: Int(ceil(capture.format.rate / 100)))
        let burstFrames = bufferMilliseconds / 10
        var staging = SampleRing(capacity: hop * (2 * burstFrames + 2))
        var raw = [Float](repeating: 0, count: hop)
        var drift = DriftResampler(targetFill: hop * burstFrames)
        var reset = false
        do {
            while let gap = transport.take(into: &chunk) {
                if gap {
                    staging.clear()
                    inputConverter?.reset()
                    outputConverter?.reset()
                    drift.reset()
                    echoCanceler?.reset()
                    lock.withLock { systemTap }?.clear()
                    recorder?.resetAlignment()
                    try speakerStream?.reset()
                    reset = true
                }
                let converted = try inputConverter?.convert(chunk) ?? chunk
                let begin = ProcessInfo.processInfo.systemUptime
                let result = try speakerStream?.process(converted) ?? converted
                guard result.withUnsafeBufferPointer({ staging.append($0) }) == 0 else { throw StreamFailure.buffer }
                var processingTime = ProcessInfo.processInfo.systemUptime - begin
                while staging.count >= hop {
                    guard !transport.isStopped else { return }
                    _ = raw.withUnsafeMutableBufferPointer { staging.read(into: $0) }
                    let clean: [Float]
                    if let enhancer {
                        let (strength, polish, resources, tap) = lock.withLock { (mix, studioPolish, recovery, systemTap) }
                        enhancer.mix = strength
                        enhancer.polish.enabled = polish
                        enhancer.setRecovery(resources, discontinuity: reset)
                        reset = false
                        var frame = raw
                        if strength > 0, let echoCanceler, let tap {
                            frame = echoCanceler.process(mic: raw, ref: tap.pop(count: hop))
                        }
                        let start = ProcessInfo.processInfo.systemUptime
                        clean = try enhancer.process(frame)
                        processingTime = ProcessInfo.processInfo.systemUptime - start
                    } else {
                        // The only data placed in this queue in speaker mode is the
                        // output of the explicitly enrolled target-speaker model.
                        guard speakerStream != nil else { throw StreamFailure.processing }
                        clean = raw
                    }
                    guard clean.count == hop, clean.allSatisfy(\.isFinite) else { throw StreamFailure.processing }
                    guard !transport.isStopped else { return }
                    if let recorder, recorder.isOpen, !recorder.append(raw: raw, clean: clean) {
                        lock.withLock { takeUnavailable = true }
                    }
                    let adjusted = drift.process(clean, currentFill: transport.queuedAt48k)
                    let samples = try outputConverter?.convert(adjusted) ?? adjusted
                    transport.enqueue(samples)
                    lock.withLock {
                        busy += processingTime
                        frames += 1
                        processingTime = 0
                    }
                }
            }
        } catch {
            // Never leak an unfiltered frame when prediction or conversion fails.
            guard transport.interrupt() else { return }
            onError((error as? StreamFailure ?? .processing).description)
        }
    }
}
