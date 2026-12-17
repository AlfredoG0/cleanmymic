import Testing
@testable import CleanMyMic

private extension SampleRing {
    mutating func enqueue(_ samples: [Float]) -> Int {
        samples.withUnsafeBufferPointer { append($0) }
    }

    mutating func dequeue(_ size: Int) -> [Float] {
        var output = [Float](repeating: -1, count: size + 2)
        let copied = output.withUnsafeMutableBufferPointer { buffer in
            read(into: UnsafeMutableBufferPointer(rebasing: buffer[1..<(size + 1)]))
        }
        #expect(output[0] == -1)
        #expect(output.dropFirst(copied + 1).allSatisfy { $0 == -1 })
        return Array(output[1..<(copied + 1)])
    }
}

@Test func sampleRingEmptyBuffersAndRepeatedClear() {
    var ring = SampleRing(capacity: 3)
    #expect(ring.dequeue(4).isEmpty)
    #expect(ring.enqueue([1, 2, 3]) == 0)
    #expect(ring.append(UnsafeBufferPointer(start: nil, count: 0)) == 0)
    #expect(ring.read(into: UnsafeMutableBufferPointer(start: nil, count: 0)) == 0)
    #expect(ring.dequeue(1) == [1])
    #expect(ring.enqueue([4]) == 0)
    ring.clear()
    ring.clear()
    #expect(ring.count == 0)
    #expect(ring.dequeue(3).isEmpty)
    #expect(ring.enqueue([5, 6]) == 0)
    #expect(ring.dequeue(4) == [5, 6])
}

@Test func sampleRingWrapsAndCountsAllDroppedSamples() {
    var ring = SampleRing(capacity: 5)
    #expect(ring.enqueue([1, 2, 3, 4]) == 0)
    #expect(ring.dequeue(3) == [1, 2, 3])
    #expect(ring.enqueue([5, 6, 7, 8]) == 0)
    #expect(ring.enqueue([9]) == 1)
    #expect(ring.dequeue(3) == [5, 6, 7])
    #expect(ring.enqueue([10, 11, 12, 13, 14, 15, 16, 17]) == 5)
    #expect(ring.dequeue(8) == [13, 14, 15, 16, 17])
    #expect(ring.count == 0)
}

@Test func sampleRingPreservesSampleBits() {
    var ring = SampleRing(capacity: 4)
    let input: [Float] = [-0.0, .infinity, .leastNonzeroMagnitude, Float(bitPattern: 0x7fc01234)]
    #expect(ring.enqueue(input) == 0)
    #expect(ring.dequeue(4).map(\.bitPattern) == input.map(\.bitPattern))
}

@Test func sampleRingShrinksWrappedBacklogsWithoutLosingCapacity() {
    var ring = SampleRing(capacity: 6)
    #expect(ring.enqueue([0, 1, 2, 3, 4]) == 0)
    #expect(ring.dequeue(3) == [0, 1, 2])
    #expect(ring.enqueue([5, 6, 7, 8]) == 0)
    #expect(ring.trim(to: 3) == 3)
    #expect(ring.trim(to: 9) == 0)
    #expect(ring.enqueue([9, 10, 11]) == 0)
    #expect(ring.dequeue(6) == [6, 7, 8, 9, 10, 11])
    #expect(ring.enqueue([12, 13]) == 0)
    #expect(ring.trim(to: 0) == 2)
    #expect(ring.dequeue(1).isEmpty)
}

// Include the original 48 kHz limits and 80/65 ms queues at common device rates.
@Test(arguments: [0, 1, 3, 17, 480, 1040, 1280, 1440, 1560, 1920, 2867, 2880, 3120, 3528, 3840])
func sampleRingMatchesArrayFIFO(capacity: Int) throws {
    var ring = SampleRing(capacity: capacity)
    var reference: [Float] = []
    var seed = UInt64(capacity)
    func random(below limit: Int) -> Int {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        return Int(seed >> 32) % limit
    }
    let sizes = [0, 1, max(0, capacity - 1), capacity, capacity + 1, 3 * capacity + 7,
                 128, 256, 479, 480, 481, 512]
    let source = (0..<32_768).map(Float.init)
    for step in 0..<2_000 {
        let size = random(below: 2) == 0 ? sizes[random(below: sizes.count)] : random(below: 960)
        switch random(below: 32) {
        case 0:
            ring.clear()
            reference.removeAll(keepingCapacity: true)
        case 1...3:
            let discarded = max(0, reference.count - size)
            reference.removeFirst(discarded)
            try #require(ring.trim(to: size) == discarded, "trim at step \(step)")
        case 4...18:
            let start = random(below: source.count - size)
            let range = start..<(start + size)
            reference.append(contentsOf: source[range])
            let overflow = max(0, reference.count - capacity)
            reference.removeFirst(overflow)
            let dropped = source.withUnsafeBufferPointer { buffer in
                ring.append(UnsafeBufferPointer(rebasing: buffer[range]))
            }
            try #require(dropped == overflow, "append at step \(step)")
        default:
            let expected = Array(reference.prefix(size))
            reference.removeFirst(expected.count)
            try #require(ring.dequeue(size) == expected, "read at step \(step)")
        }
        try #require(ring.count == reference.count, "count at step \(step)")
    }
    #expect(ring.dequeue(capacity + 1) == reference)
}
