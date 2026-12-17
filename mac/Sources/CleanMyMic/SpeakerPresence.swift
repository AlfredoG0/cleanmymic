import Foundation

/// A separator can pass a lone competing voice almost unchanged. Check the
/// enrollment on those windows and after sustained attenuation. When it is
/// separating a mixture, keep the model's own output without a second delay.
nonisolated struct SpeakerPresence {
    private let window = 19_200  // 1.2 seconds at 16 kHz
    private var history: [Float] = []
    private var lag = SampleRing(capacity: TargetSpeaker.inputCount + TargetSpeaker.latencySamples)
    private var attenuated = 0
    private var unchanged = 0
    private var quiet = 0
    private var muted = false
    private var rejectedSingle = false
    private var trustedSingle = false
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
        var sourceEnergy: Float = 0
        var retainedEnergy: Float = 0
        var correlation: Float = 0
        for index in isolated.indices {
            let source = aligned[index]
            let output = isolated[index]
            sourceEnergy += source * source
            retainedEnergy += output * output
            correlation += source * output
        }
        guard sourceEnergy.isFinite, retainedEnergy.isFinite, correlation.isFinite else {
            throw StreamFailure.processing
        }
        let active = sourceEnergy > Float(aligned.count) * 0.000004
        let audible = retainedEnergy > Float(isolated.count) * 0.00000025
        let weak = active && retainedEnergy < sourceEnergy * 0.0631
        // Positive squared cosine makes the check insensitive to an overall gain change.
        let similarWaveform = active && !weak && correlation > 0 &&
            correlation * correlation >= 0.97 * sourceEnergy * retainedEnergy
        quiet = active ? 0 : min(window, quiet + isolated.count)
        let wasWeak = attenuated >= 2560
        attenuated = weak ? min(window, attenuated + isolated.count) : 0
        if similarWaveform {
            unchanged = min(window, unchanged + isolated.count)
        } else if active {
            unchanged = 0
        }
        if history.count + isolated.count > window {
            history.removeFirst(history.count + isolated.count - window)
        }
        history.append(contentsOf: isolated)
        untilComparison = max(0, untilComparison - isolated.count)

        if quiet >= 8000 {
            muted = false
            rejectedSingle = false
            trustedSingle = false
            history.removeAll(keepingCapacity: true)
            untilComparison = 0
            unchanged = 0
        } else if attenuated >= 2560 {
            if !muted { untilComparison = 0 }
            muted = true
            trustedSingle = false
        } else if active && !weak && !similarWaveform && rejectedSingle {
            rejectedSingle = false
            untilComparison = 0
        }

        // A strong first syllable after a weak run gets its own check immediately.
        // Continuous foreground speech can use a less frequent comparison.
        let onset = muted && wasWeak && active && !weak
        // Wait for 480 ms of unchanged sound. Hysteresis avoids reopening the
        // gate on small fluctuations and gives a matched voice more latitude.
        let checkSingle = unchanged >= 7680 && similarWaveform
        // After a rejection, even short bursts must be eligible for re-evaluation.
        // Requiring another continuous 480 ms would lock out some intermittent voices.
        let recheck = rejectedSingle && active && !weak
        let due = untilComparison == 0 && (muted || checkSingle || recheck)
        if audible && history.count >= 4480 && (onset || due) {
            let score = try similarity(history)
            guard score.isFinite else { throw StreamFailure.processing }
            if muted && score >= 0.26 {
                muted = false
                attenuated = 0
            }
            if checkSingle || recheck {
                if score >= (rejectedSingle ? 0.50 : 0.32) {
                    rejectedSingle = false
                    trustedSingle = true
                } else if score < (trustedSingle ? 0.18 : 0.30) {
                    rejectedSingle = true
                    trustedSingle = false
                }
            }
            if muted {
                untilComparison = 2560
            } else if rejectedSingle {
                untilComparison = 3840
            } else {
                untilComparison = 6400
            }
        }
        return smooth(isolated, suppress: muted || rejectedSingle)
    }

    private mutating func smooth(_ isolated: [Float], suppress: Bool) -> [Float] {
        let gain: Float = suppress ? 0 : 1
        if gain == 1 && lastGain == 1 { return isolated }
        var output = suppress ? [Float](repeating: 0, count: isolated.count) : isolated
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
