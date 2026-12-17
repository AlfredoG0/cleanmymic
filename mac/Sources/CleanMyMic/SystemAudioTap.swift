// Captures system speaker playback via macOS Core Audio Process Taps (macOS 14.2+) as a local echo-cancellation
// reference — no extra audio driver needed. Excludes CleanMyMic's own process so there is never self-feedback.
import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

/// Bounded lock-protected circular reference FIFO shared between the Core Audio tap callback and worker thread.
/// Tracks the minimum buffer fill over sliding 250 ms windows so matched-clock callback bursts (512/960/1024 samples)
/// never trigger spurious sample drops or zero-pads, while genuine sustained clock drift is trimmed 1 sample at a time.
nonisolated final class ReferenceRingBuffer: Sendable {
    static let capacity = 8192           // power of 2 (~170 ms at 48 kHz)
    private static let mask = capacity - 1
    private static let hardLagLimit = 5 * hop    // 50 ms hard ceiling on startup/stall backlog
    private static let driftWindowHops = 25      // 250 ms window to distinguish real clock drift from I/O burst cadence
    private static let driftTrimFloor = hop + 96 // trim 1 sample/hop only if minimum fill stays > 12 ms for a full window

    struct Stats: Sendable {
        var callbacks = 0
        var nonZeroCallbacks = 0
        var dropped = 0
        var underruns = 0
    }

    private struct State {
        var buffer = [Float](repeating: 0, count: capacity)
        var readIdx = 0
        var writeIdx = 0
        var count = 0
        var stats = Stats()
        var firstAudioPeak: Float = 0
        var loggedFirstAudio = false
        var minFillInWindow = Int.max
        var hopsInWindow = 0
        var sustainedExcess = false

        mutating func dropOldest(_ n: Int) {
            let k = min(n, count)
            readIdx = (readIdx + k) & mask
            count -= k
            stats.dropped += k
        }

        mutating func clear() {
            readIdx = 0
            writeIdx = 0
            count = 0
            minFillInWindow = Int.max
            hopsInWindow = 0
            sustainedExcess = false
        }
    }

    private let state = Mutex(State())

    func push(_ samples: UnsafeBufferPointer<Float>, peak: Float) {
        _ = push(samples, peak: peak, skipped: 0)
    }

    /// Never wait behind the worker on the I/O thread. A wrap needs at most two copies.
    func push(_ samples: UnsafeBufferPointer<Float>, peak: Float, skipped: Int) -> Bool {
        state.withLockIfAvailable { st in
            st.stats.callbacks += 1
            if peak > 1e-6 {
                st.stats.nonZeroCallbacks += 1
                if st.firstAudioPeak == 0 { st.firstAudioPeak = peak }
            }
            let length = min(samples.count, Self.capacity)
            st.stats.dropped += skipped + samples.count - length
            guard length > 0, let base = samples.baseAddress else { return true }
            st.dropOldest(max(0, st.count + length - Self.capacity))
            let source = base.advanced(by: samples.count - length)
            let first = min(length, Self.capacity - st.writeIdx)
            st.buffer.withUnsafeMutableBufferPointer { buffer in
                let destination = buffer.baseAddress!
                destination.advanced(by: st.writeIdx).update(from: source, count: first)
                if length > first {
                    destination.update(from: source.advanced(by: first), count: length - first)
                }
            }
            st.writeIdx = (st.writeIdx + length) & Self.mask
            st.count += length
            return true
        } ?? false
    }

    func clear() {
        state.withLock { $0.clear() }
    }

    func snapshotStats() -> Stats {
        state.withLock { $0.stats }
    }

    /// Worker thread: pops `count` 48 kHz samples into `out`, zero-padding on underrun.
    /// Returns first non-zero playback peak once (for off-I/O-thread diagnostic logging), or 0 otherwise.
    @discardableResult
    func pop(into out: inout [Float], count: Int) -> Float {
        guard count > 0 else {
            out.removeAll(keepingCapacity: true)
            return 0
        }
        if out.count != count { out = [Float](repeating: 0, count: count) }
        return state.withLock { st in
            var firstPeakToLog: Float = 0
            if st.firstAudioPeak > 0 && !st.loggedFirstAudio {
                st.loggedFirstAudio = true
                firstPeakToLog = st.firstAudioPeak
            }

            // Hard trim only if backlog genuinely exceeds 50 ms (e.g. worker stalled or startup burst)
            if st.count > Self.hardLagLimit + count {
                st.dropOldest(st.count - (count + hop))
                st.minFillInWindow = Int.max
                st.hopsInWindow = 0
                st.sustainedExcess = false
            }

            // Track post-pop residual fill over 250 ms windows so 512/960/1024-sample callback cadence never trims
            let residualAfterPop = max(0, st.count - count)
            st.minFillInWindow = min(st.minFillInWindow, residualAfterPop)
            st.hopsInWindow += 1
            if st.hopsInWindow >= Self.driftWindowHops {
                st.sustainedExcess = st.minFillInWindow > Self.driftTrimFloor
                st.minFillInWindow = Int.max
                st.hopsInWindow = 0
            }
            if st.sustainedExcess && st.count > count + hop / 2 {
                st.dropOldest(1)
            }

            let length = min(count, st.count)
            let first = min(length, Self.capacity - st.readIdx)
            out.withUnsafeMutableBufferPointer { output in
                let destination = output.baseAddress!
                st.buffer.withUnsafeBufferPointer { buffer in
                    let source = buffer.baseAddress!
                    destination.update(from: source.advanced(by: st.readIdx), count: first)
                    if length > first {
                        destination.advanced(by: first).update(from: source, count: length - first)
                    }
                }
                if length < count {
                    destination.advanced(by: length).update(repeating: 0, count: count - length)
                }
            }
            st.readIdx = (st.readIdx + length) & Self.mask
            st.count -= length
            if length < count && st.stats.nonZeroCallbacks > 0 { st.stats.underruns += 1 }
            return firstPeakToLog
        }
    }
}

/// Validate the entire buffer list before reading any sample. The callback owns
/// one converter, including its phase and interpolation history, at a time.
nonisolated final class PlaybackReference: Sendable {
    private static let maxChannels = 32
    private static let maxFrames = 65_536
    private static let rateScale = 1_000_000
    private static let target = 48_000 * rateScale

    private struct Converter {
        var mono = [Float](repeating: 0, count: maxFrames)
        var output = [Float](repeating: 0, count: ReferenceRingBuffer.capacity)
        var phase = 0
        var previous: Float = 0
        var step = 0

        mutating func reset() {
            phase = 0
            previous = 0
            step = 0
        }

        mutating func process(_ list: UnsafePointer<AudioBufferList>, rate: Double,
                              ring: ReferenceRingBuffer) -> Bool {
            guard PlaybackReference.supports(rate: rate),
                  (1...maxChannels).contains(Int(list.pointee.mNumberBuffers)) else { return false }
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
            var channels = 0
            var frames = 0
            for buffer in buffers {
                let width = Int(buffer.mNumberChannels)
                let bytes = Int(buffer.mDataByteSize)
                guard width > 0, channels + width <= maxChannels,
                      let data = buffer.mData, Int(bitPattern: data).isMultiple(of: MemoryLayout<Float>.alignment),
                      bytes.isMultiple(of: width * MemoryLayout<Float>.stride) else { return false }
                let count = bytes / (width * MemoryLayout<Float>.stride)
                guard (1...maxFrames).contains(count), frames == 0 || frames == count else { return false }
                frames = count
                channels += width
            }

            let source = Int((rate * Double(rateScale)).rounded())
            if source != step {
                reset()
                step = source
            }
            // Integer microhertz avoid accumulated phase drift at 44.1/16 kHz.
            // Skip only the oldest samples the FIFO cannot retain. Advance phase
            // over the entire callback, even when a 16 kHz block expands past 8192.
            let duration = frames * target
            let produced = max(0, (duration - phase + step - 1) / step)
            let skipped = max(0, produced - output.count)
            phase += skipped * step
            let first = max(0, min(frames - 1, phase / target - 1))
            let gain = 1 / Float(channels)
            for (index, buffer) in buffers.enumerated() {
                let samples = buffer.mData!.assumingMemoryBound(to: Float.self)
                let width = Int(buffer.mNumberChannels)
                for frame in first..<frames {
                    var sum: Float = 0
                    for channel in 0..<width {
                        let value = samples[frame * width + channel]
                        if value.isFinite { sum += min(2, max(-2, value)) }
                    }
                    mono[frame] = (index == 0 ? 0 : mono[frame]) + sum * gain
                }
            }

            var peak: Float = 0
            let count = produced - skipped
            for index in 0..<count {
                let frame = phase / target
                let current = mono[frame]
                if step == target {
                    output[index] = current
                } else {
                    let prior = frame == 0 ? previous : mono[frame - 1]
                    let fraction = Float(phase % target) / Float(target)
                    output[index] = prior + fraction * (current - prior)
                }
                peak = max(peak, abs(output[index]))
                phase += step
            }
            phase -= duration
            previous = mono[frames - 1]
            return output.withUnsafeBufferPointer { samples in
                ring.push(UnsafeBufferPointer(rebasing: samples.prefix(count)), peak: peak, skipped: skipped)
            }
        }
    }

    let ring = ReferenceRingBuffer()
    private let converter = Mutex(Converter())
    private let interrupted = Atomic(false)
    private let rejected = Atomic(0)

    var rejectedCallbacks: Int { rejected.load(ordering: .relaxed) }

    static func supports(rate: Double) -> Bool {
        rate.isFinite && (8_000...384_000).contains(rate)
    }

    static func supports(format: AudioStreamBasicDescription) -> Bool {
        let channels = Int(format.mChannelsPerFrame)
        let planar = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        return supports(rate: format.mSampleRate) && (1...maxChannels).contains(channels)
            && format.mFormatID == kAudioFormatLinearPCM && format.mBitsPerChannel == 32
            && format.mFormatFlags & kAudioFormatFlagIsFloat != 0
            && format.mFormatFlags & kAudioFormatFlagIsBigEndian == kAudioFormatFlagsNativeEndian
            && Int(format.mBytesPerFrame) == MemoryLayout<Float>.stride * (planar ? 1 : channels)
    }

    @discardableResult
    func receive(_ list: UnsafePointer<AudioBufferList>, rate: Double) -> Bool {
        let accepted = converter.withLockIfAvailable { state in
            if interrupted.exchange(false, ordering: .acquiringAndReleasing) { state.reset() }
            return state.process(list, rate: rate, ring: ring)
        } ?? false
        if !accepted {
            interrupted.store(true, ordering: .releasing)
            rejected.wrappingAdd(1, ordering: .relaxed)
        }
        return accepted
    }

    func clear() {
        converter.withLock { state in
            state.reset()
            ring.clear()
        }
    }
}

/// Live system-audio playback tap delivering 48 kHz mono reference frames to `EchoCanceler`.
nonisolated final class SystemAudioTap: @unchecked Sendable {
    private let reference = PlaybackReference()
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    // Worker-thread-only output scratch
    private var popScratch = [Float](repeating: 0, count: hop)

    /// Starts a private global playback tap excluding CleanMyMic's own process.
    /// Returns nil (with a diagnostic log) if Core Audio rejects tap creation, so the mic path still runs cleanly.
    static func start() -> SystemAudioTap? {
        let tap = SystemAudioTap()
        do {
            try tap.open()
            return tap
        } catch {
            AppLog.shared.warn("aec", "SystemAudioTap failed to start: \(error)")
            tap.stop()
            return nil
        }
    }

    static func excludedProcesses(_ process: AudioObjectID?) throws -> [AudioObjectID] {
        guard let process, process != kAudioObjectUnknown else {
            throw NSError(domain: "CleanMyMic.AEC", code: Int(kAudioHardwareBadObjectError),
                          userInfo: [NSLocalizedDescriptionKey: "Cannot exclude CleanMyMic from the playback tap"])
        }
        return [process]
    }

    private func open() throws {
        let excluded = try Self.excludedProcesses(processObjectID(for: getpid()))
        let desc = CATapDescription(monoGlobalTapButExcludeProcesses: excluded)
        desc.name = "CleanMyMic Echo Reference"
        desc.isPrivate = true
        desc.muteBehavior = .unmuted

        var createdTap = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(desc, &createdTap)
        guard tapStatus == noErr, createdTap != kAudioObjectUnknown else {
            throw NSError(domain: "CleanMyMic.AEC", code: Int(tapStatus),
                          userInfo: [NSLocalizedDescriptionKey: "AudioHardwareCreateProcessTap status=\(tapStatus)"])
        }
        tapID = createdTap

        let tapUID = tapStringProperty(tapID, selector: kAudioTapPropertyUID) ?? desc.uuid.uuidString
        var asbd = AudioStreamBasicDescription()
        var fmtSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var fmtAddr = address(kAudioTapPropertyFormat)
        guard AudioObjectGetPropertyData(tapID, &fmtAddr, 0, nil, &fmtSize, &asbd) == noErr,
              fmtSize == MemoryLayout<AudioStreamBasicDescription>.size,
              PlaybackReference.supports(format: asbd) else {
            throw NSError(domain: "CleanMyMic.AEC", code: Int(kAudioDeviceUnsupportedFormatError),
                          userInfo: [NSLocalizedDescriptionKey: "Unsupported system audio tap format"])
        }

        let aggUID = "dev.vaze.CleanMyMic.echo-tap.\(UUID().uuidString)"
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "CleanMyMic Echo Tap",
            kAudioAggregateDeviceUIDKey: aggUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            // Must be false: Core Audio documents that tapautostart=true blocks AudioDeviceStart until a tapped app plays audio.
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUID,
                    kAudioSubTapDriftCompensationKey: true,
                ]
            ],
        ]

        var createdAgg = AudioObjectID(kAudioObjectUnknown)
        let aggStatus = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &createdAgg)
        guard aggStatus == noErr, createdAgg != kAudioObjectUnknown else {
            throw NSError(domain: "CleanMyMic.AEC", code: Int(aggStatus),
                          userInfo: [NSLocalizedDescriptionKey: "AudioHardwareCreateAggregateDevice status=\(aggStatus)"])
        }
        aggregateID = createdAgg

        var nomRate: Float64 = 0
        var rateSize = UInt32(MemoryLayout<Float64>.size)
        var rateAddr = address(kAudioDevicePropertyNominalSampleRate)
        let hasRate = AudioObjectGetPropertyData(aggregateID, &rateAddr, 0, nil, &rateSize, &nomRate) == noErr
        let sourceRate = hasRate ? nomRate : asbd.mSampleRate
        guard PlaybackReference.supports(rate: sourceRate) else {
            throw NSError(domain: "CleanMyMic.AEC", code: Int(kAudioDeviceUnsupportedFormatError),
                          userInfo: [NSLocalizedDescriptionKey: "Unsupported system audio tap sample rate"])
        }

        var procID: AudioDeviceIOProcID?
        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, nil) { [reference] _, input, _, _, _ in
            reference.receive(input, rate: sourceRate)
        }
        guard ioStatus == noErr, let procID else {
            throw NSError(domain: "CleanMyMic.AEC", code: Int(ioStatus),
                          userInfo: [NSLocalizedDescriptionKey: "AudioDeviceCreateIOProcIDWithBlock status=\(ioStatus)"])
        }
        ioProcID = procID

        let startStatus = AudioDeviceStart(aggregateID, procID)
        guard startStatus == noErr else {
            throw NSError(domain: "CleanMyMic.AEC", code: Int(startStatus),
                          userInfo: [NSLocalizedDescriptionKey: "AudioDeviceStart status=\(startStatus)"])
        }

        AppLog.shared.info("aec", "SystemAudioTap started tap=\(tapID) agg=\(aggregateID) rate=\(Int(sourceRate))Hz ch=\(asbd.mChannelsPerFrame) excluded=\(excluded.count)")
    }

    /// Drops buffered startup samples so speaker reference starts time-aligned with the mic.
    func clear() {
        reference.clear()
    }

    /// Worker thread: pops `count` 48 kHz mono speaker-reference samples (zero-padded on underrun).
    func pop(count: Int) -> [Float] {
        let firstPeak = reference.ring.pop(into: &popScratch, count: count)
        if firstPeak > 0 {
            AppLog.shared.info("aec", "SystemAudioTap receiving playback audio (peak=\(String(format: "%.4f", firstPeak)))")
        }
        return popScratch
    }

    func stop() {
        if aggregateID != kAudioObjectUnknown {
            if let procID = ioProcID {
                AudioDeviceStop(aggregateID, procID)
                AudioDeviceDestroyIOProcID(aggregateID, procID)
                ioProcID = nil
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        let stats = reference.ring.snapshotStats()
        let rejected = reference.rejectedCallbacks
        if stats.callbacks > 0 || rejected > 0 {
            AppLog.shared.info("aec", "SystemAudioTap stopped callbacks=\(stats.callbacks) rejected=\(rejected) nonZero=\(stats.nonZeroCallbacks) dropped=\(stats.dropped) underruns=\(stats.underruns)")
        }
    }

    deinit { stop() }

    private func processObjectID(for pid: pid_t) -> AudioObjectID? {
        var pid = pid
        var objID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        let status = withUnsafePointer(to: &pid) {
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                       UInt32(MemoryLayout<pid_t>.size), $0, &size, &objID)
        }
        guard status == noErr, size == MemoryLayout<AudioObjectID>.size, objID != kAudioObjectUnknown else {
            return nil
        }
        return objID
    }

    private func tapStringProperty(_ id: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }
}
