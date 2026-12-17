import CoreAudio
import Foundation

nonisolated enum SignalState: Sendable {
    case idle, waiting, silent, flowing
}

/// Only counters cross the worker/UI boundary. Never log levels, samples or device names.
nonisolated struct TransportStats: Sendable {
    var received = 0
    var delivered = 0
    var inputDrops = 0
    var outputDrops = 0
    var startupPadding = 0
    var padding = 0
    var stalled = false
    var lastSignal = 0
    var invalid = false
    var interrupted = false

    func continuous(since earlier: Self) -> Bool {
        !invalid && !earlier.invalid && !interrupted && !earlier.interrupted && !stalled && !earlier.stalled
            && inputDrops == earlier.inputDrops && outputDrops == earlier.outputDrops && padding == earlier.padding
    }

    func progressed(since earlier: Self) -> Bool {
        // The first check may include priming, but silence must not dominate it.
        continuous(since: earlier) && received > earlier.received && delivered > earlier.delivered
            && startupPadding - earlier.startupPadding <= delivered - earlier.delivered
    }

    /// The hardware check runs for one second per mode. A stopped device can
    /// deliver one packet, then stop calling us entirely without any underruns.
    func coversInterval(since earlier: Self, seconds: Double, inputRate: Double, outputRate: Double) -> Bool {
        guard progressed(since: earlier), seconds.isFinite, seconds > 0,
              inputRate.isFinite, inputRate > 0, outputRate.isFinite, outputRate > 0 else { return false }
        let startup = Double(startupPadding - earlier.startupPadding) / outputRate
        let required = seconds * 0.9
        return Double(received - earlier.received) / inputRate + startup >= required
            && Double(delivered - earlier.delivered) / outputRate + startup >= required
    }

    func signalState(since previous: Int, rate: Double) -> SignalState {
        guard delivered > previous else { return .waiting }
        return lastSignal > 0 && Double(delivered - lastSignal) < rate * 0.4 ? .flowing : .silent
    }
}

/// The hardware callbacks only copy bounded buffers. Conversion, inference and
/// file operations are on the worker. A stopped route can never be reopened.
nonisolated final class AudioTransport: @unchecked Sendable {
    private static let maxPacket = 8192
    private let lock = NSLock()
    private let wake = DispatchSemaphore(value: 0)
    private let inputFormat: StreamFormat
    private let outputFormat: StreamFormat
    private let inputChunk: Int
    private let inputLimit: Int
    private let outputLimit: Int
    private let primingFrames: Int
    private let outputPerInput: Double
    private var inputBurstAtOutputRate = 0
    private var renderPacket = 0
    private var input: SampleRing
    private var output: SampleRing
    private var stopped = false
    private var primed = false
    private var workerWaiting = false
    private var inputDiscontinuity = false
    private var consecutivePadding = 0
    private var counters = TransportStats()
    private var inputScratch: [Float]
    private var outputScratch: [Float]

    init(input: StreamFormat, output: StreamFormat, burstMilliseconds: Int = 20) {
        inputFormat = input
        outputFormat = output
        inputChunk = Int(ceil(input.rate / 100))
        let burst = Double(min(80, max(20, burstMilliseconds)))
        // An 80 ms separation packet can straddle a brief scheduling stall.
        // Preserve up to four packets, without priming playback with all four.
        let separation = burst == 80
        let inputMilliseconds = separation ? 4 * burst : max(80, 2.5 * burst)
        inputLimit = max(8 * inputChunk, Int(ceil(input.rate * inputMilliseconds / 1000)))
        // Studio can drain its entire input queue before playback runs again.
        // Keep its reserve and one 10 ms block for split playback callbacks.
        let outputMilliseconds = separation ? 4 * burst : inputMilliseconds + burst + 10
        outputLimit = Int(ceil(output.rate * outputMilliseconds / 1000))
        primingFrames = Int(ceil(output.rate * burst / 1000))
        outputPerInput = output.rate / input.rate
        // Reserve for the worst legal packet once. The active limits track the
        // latest hardware packet durations, not the size of these allocations.
        let largestBurst = max(Self.maxPacket, Int(ceil(Double(Self.maxPacket) * outputPerInput)))
        self.input = SampleRing(capacity: max(inputLimit, Self.maxPacket + inputChunk - 1))
        self.output = SampleRing(capacity: max(outputLimit, largestBurst + primingFrames))
        inputScratch = Array(repeating: 0, count: Self.maxPacket)
        outputScratch = Array(repeating: 0, count: Self.maxPacket)
    }

    var isStopped: Bool { lock.withLock { stopped } }
    var stats: TransportStats { lock.withLock { counters } }
    var queuedAt48k: Int { lock.withLock { Int(Double(output.count) * 48000 / outputFormat.rate) } }

    func stop() {
        lock.withLock { stopLocked() }
    }

    // Latch an unexpected end even if an earlier part of this interval was healthy.
    // A late callback after deliberate shutdown must not replace the stop reason.
    func interrupt() -> Bool {
        lock.withLock {
            guard !stopped else { return false }
            counters.interrupted = true
            stopLocked()
            return true
        }
    }

    private func stopLocked() {
        guard !stopped else { return }
        // A paused playback device calls no render callback at all. Keep an
        // indication of a late tail when closing, never deliver it after stop.
        let normalOutput = max(primingFrames, renderPacket, inputBurstAtOutputRate)
        let extraOutput = Double(max(0, output.count - normalOutput))
        let queuedInput = Double(input.count) * outputPerInput
        let threshold = outputFormat.rate * 0.1
        // Do not turn a single ordinary input callback arriving just before
        // stop into a warning. Beyond that, both queues contribute to the tail.
        let inputBacklog = queuedInput > Double(inputBurstAtOutputRate)
        if extraOutput >= threshold || (inputBacklog && extraOutput + queuedInput >= threshold) {
            counters.stalled = true
        }
        stopped = true
        input.clear()
        output.clear()
        if workerWaiting {
            workerWaiting = false
            wake.signal()
        }
    }

    private func failLocked() {
        counters.invalid = true
        stopLocked()
    }

    /// Keep channel one, as in the original 48 kHz path. Some interfaces expose
    /// unused or inverted channels that would cancel speech on a stereo downmix.
    func receive(_ list: UnsafePointer<AudioBufferList>) {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped, list.pointee.mNumberBuffers > 0 else { return }
        let buffer = list.pointee.mBuffers
        let channels = Int(buffer.mNumberChannels)
        let bytes = Int(buffer.mDataByteSize)
        guard bytes > 0 else { return }
        guard list.pointee.mNumberBuffers == (inputFormat.planar ? inputFormat.channels : 1),
              let data = buffer.mData, channels == (inputFormat.planar ? 1 : inputFormat.channels),
              bytes.isMultiple(of: channels * MemoryLayout<Float>.stride),
              Int(bitPattern: data).isMultiple(of: MemoryLayout<Float>.alignment)
        else { return failLocked() }
        let count = bytes / (channels * MemoryLayout<Float>.stride)
        guard count <= Self.maxPacket else { return failLocked() }
        let samples = data.assumingMemoryBound(to: Float.self)
        for index in 0..<count {
            let value = samples[index * channels]
            inputScratch[index] = value.isFinite ? min(1, max(-1, value)) : 0
        }
        // The worker can only consume whole chunks. Keep the unfinished tail
        // of the last packet even if the next packet alone exceeds 80 ms.
        let limit = max(inputLimit, count + input.count % inputChunk)
        let overflow = inputScratch.withUnsafeBufferPointer {
            input.append(UnsafeBufferPointer(rebasing: $0.prefix(count)))
        }
        let dropped = overflow + input.trim(to: limit)
        counters.inputDrops += dropped
        if dropped > 0 { inputDiscontinuity = true }
        inputBurstAtOutputRate = Int(ceil(Double(count) * outputPerInput))
        counters.received += count
        if input.count >= inputChunk && workerWaiting {
            workerWaiting = false
            wake.signal()
        }
    }

    /// Worker only. Drain a backlog before waiting for the next callback.
    func take(into samples: inout [Float]) -> Bool? {
        precondition(samples.count == inputChunk)
        while true {
            lock.lock()
            if stopped {
                lock.unlock()
                return nil
            }
            if input.count >= inputChunk {
                let gap = inputDiscontinuity
                inputDiscontinuity = false
                _ = samples.withUnsafeMutableBufferPointer { input.read(into: $0) }
                lock.unlock()
                return gap
            }
            workerWaiting = true
            lock.unlock()
            wake.wait()
        }
    }

    func enqueue(_ samples: [Float]) {
        lock.withLock {
            guard !stopped else { return }
            let overflow = samples.withUnsafeBufferPointer { output.append($0) }
            // Before the first render we can still preserve one full packet.
            let initial = renderPacket == 0 ? min(samples.count, Self.maxPacket) : 0
            boundOutput(overflow: overflow, initial: initial)
        }
    }

    private func boundOutput(overflow: Int = 0, initial: Int = 0) {
        // Allow the final worker block to straddle a hardware packet boundary.
        let packet = max(inputBurstAtOutputRate, renderPacket)
        let limit = max(outputLimit, packet + primingFrames, initial)
        let dropped = overflow + output.trim(to: limit)
        // The worker has already processed this audio. Trimming playback must
        // not reset the separator and discard the next, continuous input block.
        counters.outputDrops += dropped
    }

    static func silence(_ list: UnsafeMutablePointer<AudioBufferList>) {
        for buffer in UnsafeMutableAudioBufferListPointer(list) {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
        }
    }

    private func padPlayback(_ count: Int) {
        counters.padding += count
        consecutivePadding += count
        if Double(consecutivePadding) >= outputFormat.rate * 0.1 { counters.stalled = true }
    }

    func render(_ list: UnsafeMutablePointer<AudioBufferList>) {
        Self.silence(list)
        let buffers = UnsafeMutableAudioBufferListPointer(list)
        guard let first = buffers.first, first.mDataByteSize > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return }
        let channels = outputFormat.planar ? 1 : outputFormat.channels
        let stride = channels * MemoryLayout<Float>.stride
        let count = Int(first.mDataByteSize) / stride
        guard count <= outputScratch.count, count * stride == first.mDataByteSize,
              buffers.count == (outputFormat.planar ? outputFormat.channels : 1),
              buffers.allSatisfy({ buffer in
                  guard let data = buffer.mData else { return false }
                  return buffer.mNumberChannels == channels && buffer.mDataByteSize == first.mDataByteSize
                      && Int(bitPattern: data).isMultiple(of: MemoryLayout<Float>.alignment)
              }) else { return failLocked() }
        renderPacket = count
        boundOutput()
        if !primed {
            guard output.count >= max(count, primingFrames) else {
                if counters.delivered == 0 {
                    counters.startupPadding += count
                } else {
                    padPlayback(count)
                }
                return
            }
            primed = true
        }
        let copied = outputScratch.withUnsafeMutableBufferPointer { scratch in
            output.read(into: UnsafeMutableBufferPointer(rebasing: scratch.prefix(count)))
        }
        // A low-rate hardware buffer can span more than the signal indicator's
        // entire hold time. Record the last audible sample, not the packet end.
        if let last = outputScratch.prefix(copied).lastIndex(where: { abs($0) > 0.0001 }) {
            counters.lastSignal = counters.delivered + last + 1
        }
        counters.delivered += copied
        if copied > 0 { consecutivePadding = 0 }
        if copied < count {
            padPlayback(count - copied)
            primed = false
        }
        for buffer in buffers.prefix(2) {
            guard let destination = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            for index in 0..<copied {
                let value = outputScratch[index]
                destination[index * channels] = value
                if channels > 1 { destination[index * channels + 1] = value }
            }
        }
    }
}
