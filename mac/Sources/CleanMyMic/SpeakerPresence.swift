import Foundation

/// A separated stream can contain quiet but intelligible traces when only another
/// person speaks. Require sustained attenuation before consulting the enrollment.
/// No speaker comparison runs on the usual, clearly retained path.
nonisolated struct SpeakerPresence {
    private let window = 10_240 // 640 ms at 16 kHz
    private var history: [Float] = []
    private var lag = SampleRing(capacity: TargetSpeaker.inputCount + TargetSpeaker.latencySamples)
    private var attenuated = 0
    private var quiet = 0
    private var muted = false
    private var untilComparison = 0
    private var lastGain: Float = 1

    init() { history.reserveCapacity(window) }

    mutating func apply(input: [Float], isolated: [Float],
                        similarity: ([Float]) throws -> Float) throws -> [Float] {
        guard !isolated.isEmpty, isolated.count <= input.count,
              input.withUnsafeBufferPointer({ lag.append($0) }) == 0 else { throw StreamFailure.buffer }
        var aligned = [Float](repeating: 0, count: isolated.count)
        guard aligned.withUnsafeMutableBufferPointer({ lag.read(into: $0) }) == isolated.count else {
            throw StreamFailure.buffer
        }
        let sourceEnergy = aligned.reduce(Float.zero) { $0 + $1 * $1 }
        let retainedEnergy = isolated.reduce(Float.zero) { $0 + $1 * $1 }
        guard sourceEnergy.isFinite, retainedEnergy.isFinite else { throw StreamFailure.processing }
        let active = sourceEnergy > Float(aligned.count) * 0.000004
        let weak = active && retainedEnergy < sourceEnergy * 0.0631  // about -12 dB
        quiet = active ? 0 : min(window, quiet + isolated.count)
        attenuated = weak ? min(window, attenuated + isolated.count) : 0
        if history.count + isolated.count > window {
            history.removeFirst(history.count + isolated.count - window)
        }
        history.append(contentsOf: isolated)

        if quiet >= 8_000 {
            muted = false
            history.removeAll(keepingCapacity: true)
            untilComparison = 0
        } else if !muted && attenuated >= 2_560 {
            muted = true
            untilComparison = 0
        }
        if muted {
            untilComparison -= isolated.count
            if history.count >= 6_400 && untilComparison <= 0 &&
                retainedEnergy > Float(isolated.count) * 0.00000025 {
                let score = try similarity(history)
                guard score.isFinite else { throw StreamFailure.processing }
                if score >= 0.26 {
                    muted = false
                    attenuated = 0
                }
                untilComparison = 2_560
            }
        }
        let gain: Float = muted ? 0 : 1
        if gain == 1 && lastGain == 1 { return isolated }
        var output = gain == 0 ? [Float](repeating: 0, count: isolated.count) : isolated
        let ramp = min(64, isolated.count)
        if gain != lastGain {
            for index in 0..<ramp {
                let fraction = Float(index + 1) / Float(ramp)
                output[index] = isolated[index] * (lastGain + (gain - lastGain) * fraction)
            }
            lastGain = gain
        }
        return output
    }
}
