// Offline 48 kHz synthetic workload only. Build with run.sh, never opens an audio device.
import Foundation
@testable import Baseline
@testable import Candidate

let hop = Baseline.hop

func syntheticFrames(_ count: Int) -> [[Float]] {
    var seed: UInt32 = 0xc0ffee
    return (0..<count).map { frame in
        (0..<hop).map { offset -> Float in
            seed = seed &* 1_664_525 &+ 1_013_904_223
            let noise = Double(seed) / Double(UInt32.max) - 0.5
            let time = Double(frame * hop + offset) / 48_000
            let phase = 2 * Double.pi * time
            let envelope = 0.5 + 0.45 * sin(3 * phase)
            let harmonic = sin(145 * phase + 2 * sin(4 * phase)) + 0.45 * sin(290 * phase)
            switch frame % 400 {
            case 0..<25: return 0
            case 25..<150: return Float(0.001 * harmonic + 0.0001 * noise)
            case 150..<275: return Float(0.16 * envelope * harmonic + 0.015 * noise)
            case 275..<370: return Float(0.16 * envelope * harmonic + 0.08 * sin(237 * phase) + 0.08 * noise)
            default: return offset == 240 ? 0.95 : Float(0.01 * noise)
            }
        }
    }
}

struct Timing {
    var frames = [Double]()
    var resumed = [Double]()
    var cpuTicks: clock_t = 0

    mutating func measure(resume: Bool, process: () throws -> [Float]) rethrows -> [Float] {
        let cpuStart = clock()
        let start = DispatchTime.now().uptimeNanoseconds
        let output = try process()
        let end = DispatchTime.now().uptimeNanoseconds
        cpuTicks += clock() - cpuStart
        let milliseconds = Double(end - start) / 1_000_000
        frames.append(milliseconds)
        if resume { resumed.append(milliseconds) }
        return output
    }

    func report(_ name: String) {
        func percentile(_ sorted: [Double], _ fraction: Double) -> Double {
            sorted[Int(ceil(fraction * Double(sorted.count))) - 1]
        }
        let sorted = frames.sorted()
        let mean = frames.reduce(0, +) / Double(frames.count)
        let cpu = Double(cpuTicks) / Double(CLOCKS_PER_SEC) * 1_000 / Double(frames.count)
        var summary = String(format: "rtf=%.5f meanMS=%.4f p50=%.4f p95=%.4f p99=%.4f max=%.4f cpuMS=%.4f",
                             mean / 10, mean, percentile(sorted, 0.5), percentile(sorted, 0.95),
                             percentile(sorted, 0.99), sorted.last!, cpu)
        if !resumed.isEmpty {
            let transitions = resumed.sorted()
            summary += String(format: " resumeN=%d resumeP50=%.4f resumeP95=%.4f",
                              resumed.count, percentile(transitions, 0.5), percentile(transitions, 0.95))
        }
        print("\(name) \(summary) over10MS=\(frames.count { $0 >= 10 })")
    }
}

let arguments = CommandLine.arguments
guard arguments.count == 5, let frameCount = Int(arguments[2]), frameCount > 0,
      let round = Int(arguments[4]) else {
    fatalError("Expected MODEL FRAMES default|polish|resume ROUND")
}
precondition(hop == Candidate.hop && hop == 480)
let profile = arguments[3]
let frames = syntheticFrames(frameCount)
let model = URL(fileURLWithPath: arguments[1])
// Preloading is off the critical path. Measure only checkout through the first returned hop.
try Baseline.Enhancer.preload(model)
try Candidate.Enhancer.preload(model)
let baselineStart = DispatchTime.now().uptimeNanoseconds
let baseline = try Baseline.Enhancer(model)
baseline.preamp.enabled = true
baseline.polish = Baseline.StudioPolish(enabled: profile == "polish", limitPeaks: true)
let baselineFirst = try baseline.process(frames[0])
let baselineReady = Double(DispatchTime.now().uptimeNanoseconds - baselineStart) / 1_000_000
let candidateStart = DispatchTime.now().uptimeNanoseconds
let candidate = try Candidate.Enhancer(model)
candidate.preamp.enabled = true
candidate.polish = Candidate.StudioPolish(enabled: profile == "polish", limitPeaks: true)
let candidateFirst = try candidate.process(frames[0])
let candidateReady = Double(DispatchTime.now().uptimeNanoseconds - candidateStart) / 1_000_000
precondition(candidateFirst == baselineFirst)
for _ in 1..<50 {
    _ = try baseline.process(frames[0])
    _ = try candidate.process(frames[0])
}

var before = Timing(), after = Timing()
var different = 0, peakError = 0.0, squaredError = 0.0
for (index, frame) in frames.enumerated() {
    // Eight bypassed hops and twelve active hops, including the crossfade and fresh wet audio.
    if profile == "resume" {
        baseline.mix = index % 20 < 8 ? 0 : 1
        candidate.mix = baseline.mix
    }
    let resume = profile == "resume" && index % 20 == 8
    let expected, actual: [Float]
    // Alternate first mover for adjacent frames, consecutive resumes and repeated rounds.
    if (index + index / 20 + round).isMultiple(of: 2) {
        expected = try before.measure(resume: resume) { try baseline.process(frame) }
        actual = try after.measure(resume: resume) { try candidate.process(frame) }
    } else {
        actual = try after.measure(resume: resume) { try candidate.process(frame) }
        expected = try before.measure(resume: resume) { try baseline.process(frame) }
    }
    precondition(expected.count == hop && actual.count == hop)
    for (reference, value) in zip(expected, actual) {
        precondition(reference.isFinite && value.isFinite)
        if reference.bitPattern != value.bitPattern {
            different += 1
            let delta = Double(value) - Double(reference)
            peakError = max(peakError, abs(delta))
            squaredError += delta * delta
        }
    }
}
let changes = zip(after.frames, before.frames).map(-).sorted()
print("profile=\(profile) round=\(round) frames=\(frameCount) samples=\(frameCount * hop) changed=\(different) maxError=\(peakError) rmsError=\(sqrt(squaredError / Double(frameCount * hop)))")
print(String(format: "preloadedFirstHopMS=%.4f/%.4f pairedMedianDeltaMS=%.5f",
             baselineReady, candidateReady, changes[(frameCount - 1) / 2]))
before.report("baseline")
after.report("candidate")
if different != 0 { exit(1) }
