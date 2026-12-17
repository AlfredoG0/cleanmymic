// From mac/, build with swiftc -O -whole-module-optimization Sources/CleanMyMic/SampleRing.swift bench-ring/main.swift -o /tmp/bench-ring
// Synthetic queue work only. No model, locks, audio devices, or wall-clock scheduling.
import Foundation

private let frameSize = 480
private let inputLimit = 6 * frameSize
private let outputLimit = 3 * frameSize

// Reproduce the queue operations from Pipeline.swift at e951757e1a47.
private struct ArrayFIFO {
    private var samples: [Float] = []
    private let limit: Int
    var count: Int { samples.count }

    init(limit: Int) {
        self.limit = limit
        samples.reserveCapacity(limit + 4096)
    }

    mutating func receive(_ buffer: UnsafeBufferPointer<Float>) {
        samples.append(contentsOf: buffer)
        if samples.count > limit { samples.removeFirst(samples.count - limit) }
    }

    mutating func takeFrame() -> [Float] {
        defer { samples.removeFirst(frameSize) }
        return Array(samples.prefix(frameSize))
    }

    mutating func publish(_ frame: [Float]) {
        samples += frame
        if samples.count > limit { samples.removeFirst(samples.count - limit) }
    }

    mutating func render(into output: UnsafeMutableBufferPointer<Float>) -> Int {
        let copied = min(output.count, samples.count)
        for index in output.indices { output[index] = index < copied ? samples[index] : 0 }
        samples.removeFirst(copied)
        return copied
    }
}

private func measure(blocks: [[Float]], useRing: Bool, cycles: Int) -> (nanoseconds: Double, checksum: UInt64) {
    var input = SampleRing(capacity: inputLimit)
    var output = SampleRing(capacity: outputLimit)
    var oldInput = ArrayFIFO(limit: inputLimit)
    var oldOutput = ArrayFIFO(limit: outputLimit)
    var worker = [Float](repeating: 0, count: frameSize)
    var rendered = [Float](repeating: 0, count: blocks.map(\.count).max()!)
    let driftFrames = [480, 481, 480, 479].map { size in (0..<size).map(Float.init) }
    let initialFill = [Float](repeating: -1, count: 720)
    initialFill.withUnsafeBufferPointer { _ = output.append($0) }
    oldOutput.publish(initialFill)
    var frames = 0
    var checksum: UInt64 = 0
    let start = DispatchTime.now().uptimeNanoseconds
    for cycle in 0..<cycles {
        for block in blocks {
            block.withUnsafeBufferPointer { samples in
                if useRing { input.append(samples) } else { oldInput.receive(samples) }
            }
            while (useRing ? input.count : oldInput.count) >= frameSize {
                let resampled = driftFrames[frames % driftFrames.count]
                if useRing {
                    worker.withUnsafeMutableBufferPointer { _ = input.read(into: $0) }
                    resampled.withUnsafeBufferPointer { _ = output.append($0) }
                } else {
                    worker = oldInput.takeFrame()
                    oldOutput.publish(resampled)
                }
                checksum &+= UInt64(worker[frames % frameSize].bitPattern)
                frames += 1
            }
            let copied = rendered.withUnsafeMutableBufferPointer { storage in
                let destination = UnsafeMutableBufferPointer(rebasing: storage.prefix(block.count))
                if !useRing { return oldOutput.render(into: destination) }
                let delivered = output.read(into: destination)
                if delivered < destination.count {
                    UnsafeMutableBufferPointer(rebasing: destination[delivered...]).update(repeating: 0)
                }
                return delivered
            }
            checksum &+= UInt64(rendered[cycle % block.count].bitPattern) + UInt64(copied)
        }
    }
    let elapsed = DispatchTime.now().uptimeNanoseconds - start
    return (Double(elapsed) / Double(frames), checksum)
}

for sizes in [[480], [128, 256, 512, 384, 640], [4096, 256, 224]] {
    let blocks = sizes.map { size in (0..<size).map(Float.init) }
    var arrayTimes: [Double] = []
    var ringTimes: [Double] = []
    for trial in 0...11 {
        let ringFirst = trial.isMultiple(of: 2)
        let cycles = trial == 0 ? 1_000 : 100_000 / sizes.count
        let first = measure(blocks: blocks, useRing: ringFirst, cycles: cycles)
        let second = measure(blocks: blocks, useRing: !ringFirst, cycles: cycles)
        precondition(first.checksum == second.checksum)
        if trial == 0 { continue }
        arrayTimes.append(ringFirst ? second.nanoseconds : first.nanoseconds)
        ringTimes.append(ringFirst ? first.nanoseconds : second.nanoseconds)
    }
    let arrayMedian = arrayTimes.sorted()[arrayTimes.count / 2]
    let ringMedian = ringTimes.sorted()[ringTimes.count / 2]
    print(sizes, String(format: "median ns / processed frame: array %.1f, ring %.1f, %.2fx",
                        arrayMedian, ringMedian, arrayMedian / ringMedian))
}
