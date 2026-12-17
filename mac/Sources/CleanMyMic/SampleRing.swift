/// Fixed-size mono FIFO. The caller serializes access and keeps a single owner
/// so writes can reuse the array's storage on the audio thread.
nonisolated struct SampleRing {
    private var storage: [Float]
    private var head = 0
    private(set) var count = 0

    init(capacity: Int) {
        storage = [Float](repeating: 0, count: capacity)
    }

    mutating func clear() {
        head = 0
        count = 0
    }

    /// Lower the latency bound without resizing storage or moving retained samples.
    @discardableResult
    mutating func trim(to limit: Int) -> Int {
        let discarded = max(0, count - max(0, limit))
        guard discarded > 0 else { return 0 }
        count -= discarded
        head = count == 0 ? 0 : wrapped(head + discarded)
        return discarded
    }

    // Each operation moves at most one lap, even for oversized input.
    private func wrapped(_ index: Int) -> Int {
        index < storage.count ? index : index - storage.count
    }

    /// Keeps the newest samples. Returns the total discarded from both the
    /// existing queue and the incoming buffer.
    @discardableResult
    mutating func append(_ samples: UnsafeBufferPointer<Float>) -> Int {
        let capacity = storage.count
        let incoming = samples.suffix(capacity)
        guard !incoming.isEmpty else { return samples.count }
        let dropped = max(0, samples.count - (capacity - count))
        let tail = wrapped(head + count)
        let firstCount = min(incoming.count, capacity - tail)
        storage.withUnsafeMutableBufferPointer { destination in
            let end = UnsafeMutableBufferPointer(rebasing: destination[tail...])
            _ = end.update(fromContentsOf: incoming.prefix(firstCount))
            if firstCount < incoming.count {
                _ = destination.update(fromContentsOf: incoming.dropFirst(firstCount))
            }
        }
        if dropped > 0 {
            head = wrapped(tail + incoming.count)
            count = capacity
        } else {
            count += incoming.count
        }
        return dropped
    }

    /// Consumes up to destination.count samples and leaves any unused space untouched.
    @discardableResult
    mutating func read(into destination: UnsafeMutableBufferPointer<Float>) -> Int {
        let copied = min(count, destination.count)
        guard copied > 0 else { return 0 }
        let firstCount = min(copied, storage.count - head)
        _ = destination.update(fromContentsOf: storage[head..<(head + firstCount)])
        if firstCount < copied {
            let rest = UnsafeMutableBufferPointer(rebasing: destination[firstCount...])
            _ = rest.update(fromContentsOf: storage.prefix(copied - firstCount))
        }
        count -= copied
        head = count == 0 ? 0 : wrapped(head + copied)
        return copied
    }
}
