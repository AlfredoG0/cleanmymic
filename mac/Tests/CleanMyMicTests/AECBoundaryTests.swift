import CoreAudio
import Foundation
import Testing
@testable import CleanMyMic

@Test func aTrainedEchoFilterNeverPlaysTheReferenceIntoAMutedMic() {
    let canceller = EchoCanceler()
    var state: UInt64 = 4521
    func playback() -> [Float] {
        (0..<hop).map { _ in
            state = state &* 6364136223846793005 &+ 1
            return Float(Int32(truncatingIfNeeded: state >> 32)) / Float(Int32.max) * 0.25
        }
    }
    for _ in 0..<180 {
        let reference = playback()
        _ = canceller.process(mic: reference.map { $0 * 0.4 }, ref: reference)
    }
    #expect(canceller.promotions > 0)
    #expect(canceller.peakERLEdB > 10)
    let current = playback()
    var interrupted = current.map { $0 * 0.4 }
    for index in (hop / 2)..<hop { interrupted[index] = 0 }
    let partial = canceller.process(mic: interrupted, ref: current)
    #expect(partial.suffix(hop / 2).allSatisfy { $0 == 0 })

    let muted = [Float](repeating: 0, count: hop)
    var peak: Float = 0
    for _ in 0..<30 {
        let output = canceller.process(mic: muted, ref: playback())
        peak = max(peak, output.map(abs).max() ?? 0)
    }
    #expect(peak == 0)
}

private func submit(_ values: [Float], rate: Double, channels: UInt32 = 1,
                    to reference: PlaybackReference) -> Bool {
    values.withUnsafeBytes { bytes in
        let buffer = AudioBuffer(mNumberChannels: channels, mDataByteSize: UInt32(bytes.count),
                                 mData: UnsafeMutableRawPointer(mutating: bytes.baseAddress))
        var list = AudioBufferList(mNumberBuffers: 1, mBuffers: buffer)
        return reference.receive(&list, rate: rate)
    }
}

private func pop(_ reference: PlaybackReference, count: Int) -> [Float] {
    var values = [Float]()
    reference.ring.pop(into: &values, count: count)
    return values
}

@Test func playbackRequiresSelfExclusionAndNativeFloatPCM() throws {
    #expect(throws: Error.self) { try SystemAudioTap.excludedProcesses(nil) }
    #expect(throws: Error.self) { try SystemAudioTap.excludedProcesses(kAudioObjectUnknown) }
    #expect(try SystemAudioTap.excludedProcesses(42) == [42])

    var format = AudioStreamBasicDescription()
    format.mSampleRate = 48_000
    format.mFormatID = kAudioFormatLinearPCM
    format.mFormatFlags = kAudioFormatFlagsNativeFloatPacked
    format.mChannelsPerFrame = 2
    format.mBytesPerFrame = 8
    format.mBitsPerChannel = 32
    #expect(PlaybackReference.supports(format: format))
    format.mBytesPerFrame = 4
    #expect(!PlaybackReference.supports(format: format))
    format.mFormatFlags |= kAudioFormatFlagIsNonInterleaved
    #expect(PlaybackReference.supports(format: format))
    format.mFormatFlags = kAudioFormatFlagIsSignedInteger
    #expect(!PlaybackReference.supports(format: format))
}

@Test func playbackHandlesLongCallbacksWithoutTruncatingTheirEnd() {
    let reference = PlaybackReference()
    let signal = (0..<5_103).map { Float($0) / 6_000 }
    #expect(submit(signal, rate: 48_000, to: reference))
    #expect(pop(reference, count: signal.count) == signal)
    #expect(reference.ring.snapshotStats().dropped == 0)

    let large = (0..<4_096).map { Float($0) / 4_096 }
    #expect(submit(large, rate: 16_000, to: reference))
    let retained = pop(reference, count: ReferenceRingBuffer.capacity)
    #expect(reference.ring.snapshotStats().dropped == 4_096)
    for index in [0, 1, retained.count - 2, retained.count - 1] {
        let expected = (Float(index + 4_096) / 3 - 1) / 4_096
        #expect(abs(retained[index] - expected) < 1e-6)
    }
    #expect(submit([0, 0], rate: 16_000, to: reference))
    let next = pop(reference, count: 6)
    #expect(next[0] == large.last)
    #expect(next.suffix(3).allSatisfy { $0 == 0 })
    #expect(reference.ring.snapshotStats().underruns == 0)
}

@Test func playbackPhaseIsIndependentOfHowCallbacksAreSplit() {
    let signal = (0..<7_019).map { Float(sin(Double($0) * 0.17)) }
    for rate in [8_000, 16_000, 44_100, 48_000, 96_000, 384_000] {
        let big = PlaybackReference()
        let chunked = PlaybackReference()
        #expect(submit(signal, rate: Double(rate), to: big))
        var continuous = [Float]()
        var offset = 0
        var index = 0
        let lengths = [1, 7, 113, 5, 441, 512, 997]
        while offset < signal.count {
            let end = min(signal.count, offset + lengths[index % lengths.count])
            let chunk = Array(signal[offset..<end])
            #expect(submit(chunk, rate: Double(rate), to: chunked))
            let total = (end * 48_000 + rate - 1) / rate
            continuous += pop(chunked, count: total - continuous.count)
            offset = end
            index += 1
        }
        let retained = min(continuous.count, ReferenceRingBuffer.capacity)
        #expect(pop(big, count: retained) == Array(continuous.suffix(retained)))
        #expect(big.ring.snapshotStats().dropped == continuous.count - retained)
        #expect(chunked.ring.snapshotStats().underruns == 0)
        #expect(chunked.ring.snapshotStats().dropped == 0)
        let tail = Array(signal.prefix(80))
        #expect(submit(tail, rate: Double(rate), to: big))
        #expect(submit(tail, rate: Double(rate), to: chunked))
        let total = ((signal.count + tail.count) * 48_000 + rate - 1) / rate
        let remaining = total - continuous.count
        #expect(pop(big, count: remaining) == pop(chunked, count: remaining))
    }
}

@Test func playbackRejectsBadBuffersAndClearsInterpolationHistory() {
    let reference = PlaybackReference()
    for rate: Double in [0, -1, 1, .nan, .infinity, 1e100] {
        #expect(!submit([1], rate: rate, to: reference))
    }
    #expect(!submit([], rate: 48_000, to: reference))
    #expect(!submit([1, 2, 3], rate: 48_000, channels: 2, to: reference))
    #expect(!submit([1], rate: 48_000, channels: 0, to: reference))
    #expect(!submit([1], rate: 48_000, channels: .max, to: reference))
    let empty = AudioBuffer(mNumberChannels: 1, mDataByteSize: 4, mData: nil)
    var list = AudioBufferList(mNumberBuffers: 1, mBuffers: empty)
    #expect(!reference.receive(&list, rate: 16_000))
    list.mNumberBuffers = 0
    #expect(!reference.receive(&list, rate: 16_000))
    list.mNumberBuffers = .max
    #expect(!reference.receive(&list, rate: 16_000))
    #expect(reference.ring.snapshotStats().callbacks == 0)

    #expect(submit([.nan, .infinity, -.infinity, .greatestFiniteMagnitude, -1], rate: 48_000, to: reference))
    #expect(pop(reference, count: 5) == [0, 0, 0, 2, -1])
    #expect(submit([1, -1, 1, 0], rate: 48_000, channels: 2, to: reference))
    #expect(pop(reference, count: 2) == [0, 0.5])
    #expect(submit([1], rate: 16_000, to: reference))
    reference.clear()
    #expect(submit([0], rate: 16_000, to: reference))
    #expect(pop(reference, count: 3) == [0, 0, 0])
}

@Test func playbackConcurrentCallbacksCannotInterleaveScratchBuffers() {
    let reference = PlaybackReference()
    let count = 256
    let attempts = 256
    DispatchQueue.concurrentPerform(iterations: attempts) { index in
        let values = [Float](repeating: Float(index + 1) / Float(attempts), count: count)
        _ = submit(values, rate: 48_000, to: reference)
    }
    let stats = reference.ring.snapshotStats()
    #expect(stats.callbacks > 0)
    #expect(stats.callbacks + reference.rejectedCallbacks == attempts)
    let received = pop(reference, count: min(stats.callbacks * count, ReferenceRingBuffer.capacity))
    for start in stride(from: 0, to: received.count, by: count) {
        let frame = received[start..<(start + count)]
        #expect(frame.allSatisfy { $0 > 0 && $0 == frame.first })
    }
}

@Test func playbackMixesPlanarAudioOnlyWhenEveryChannelIsComplete() {
    let reference = PlaybackReference()
    let buffers = AudioBufferList.allocate(maximumBuffers: 2)
    defer { buffers.unsafeMutablePointer.deallocate() }
    let left: [Float] = [-1, 0.5, .nan, 1]
    let right: [Float] = [1, 0.5, -0.5, 0]
    left.withUnsafeBytes { leftBytes in
        right.withUnsafeBytes { rightBytes in
            buffers[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(leftBytes.count),
                                     mData: UnsafeMutableRawPointer(mutating: leftBytes.baseAddress))
            buffers[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(rightBytes.count),
                                     mData: UnsafeMutableRawPointer(mutating: rightBytes.baseAddress))
            #expect(reference.receive(buffers.unsafeMutablePointer, rate: 48_000))
            #expect(pop(reference, count: 4) == [0, 0.5, -0.25, 0.5])
            buffers[1].mDataByteSize -= 4
            #expect(!reference.receive(buffers.unsafeMutablePointer, rate: 48_000))
            buffers[1].mDataByteSize = 15
            #expect(!reference.receive(buffers.unsafeMutablePointer, rate: 48_000))
            buffers[1].mDataByteSize = 16
            buffers[1].mData = nil
            #expect(!reference.receive(buffers.unsafeMutablePointer, rate: 48_000))
        }
    }
    #expect(reference.ring.snapshotStats().callbacks == 1)
}

@Test func playbackWorkerTrimsALargeBacklogFromTheOldestEnd() {
    let reference = PlaybackReference()
    let input = (0..<12_345).map { Float($0) / 16_384 }
    #expect(submit(input, rate: 48_000, to: reference))
    let current = pop(reference, count: hop)
    let following = pop(reference, count: hop)
    #expect(current + following == Array(input.suffix(hop * 2)))
    #expect(reference.ring.snapshotStats().dropped == input.count - hop * 2)
    #expect(reference.ring.snapshotStats().underruns == 0)
}
