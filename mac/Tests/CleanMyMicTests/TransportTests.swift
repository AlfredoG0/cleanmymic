import AVFoundation
import CoreAudio
import Foundation
import Testing
@testable import CleanMyMic

private nonisolated func description(_ rate: Double, channels: UInt32 = 1, planar: Bool = false) -> AudioStreamBasicDescription {
    let stride = (planar ? 1 : channels) * 4
    return AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | (planar ? kAudioFormatFlagIsNonInterleaved : 0),
        mBytesPerPacket: stride, mFramesPerPacket: 1, mBytesPerFrame: stride,
        mChannelsPerFrame: channels, mBitsPerChannel: 32, mReserved: 0)
}

private nonisolated func bridge(input: Double = 24000, channels: UInt32 = 1,
                                output: Double = 48000, burst: Int = 20) throws -> AudioTransport {
    try AudioTransport(input: StreamFormat(description(input, channels: channels)),
                       output: StreamFormat(description(output, channels: 2)), burstMilliseconds: burst)
}

private nonisolated func stereoRender(_ transport: AudioTransport, frames: Int) -> [Float] {
    var output = [Float](repeating: -1, count: frames * 2)
    withBuffer(&output, channels: 2) { transport.render($0) }
    return output
}

private nonisolated func withBuffer(_ samples: inout [Float], channels: UInt32 = 1,
                                     _ body: (UnsafeMutablePointer<AudioBufferList>) -> Void) {
    samples.withUnsafeMutableBytes { raw in
        var list = AudioBufferList(mNumberBuffers: 1,
            mBuffers: AudioBuffer(mNumberChannels: channels, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress))
        body(&list)
    }
}

@Test func transportRejectsInvalidFormatsBeforeStartingIO() throws {
    for rate in [Double.nan, .infinity, -.infinity, 0, 7999, 384001] {
        #expect(throws: StreamFailure.unsupported) { try StreamFormat(description(rate)) }
    }
    for channels: UInt32 in [0, 129] {
        #expect(throws: StreamFailure.unsupported) { try StreamFormat(description(48000, channels: channels)) }
    }
    var signedInt = description(24000)
    signedInt.mFormatFlags = kAudioFormatFlagIsSignedInteger
    signedInt.mBitsPerChannel = 16
    #expect(throws: StreamFailure.unsupported) { try StreamFormat(signedInt) }
    var truncated = description(48000, channels: 2)
    truncated.mBytesPerFrame = 4
    #expect(throws: StreamFailure.unsupported) { try StreamFormat(truncated) }
    #expect(throws: StreamFailure.conversion) { try MonoRateConverter(from: 0, to: 48000, capacity: 10) }
}

@Test func corruptInputAndAnUnexpectedChannelNeverReachTheWorker() throws {
    let transport = try bridge()
    var invalid = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
        mNumberChannels: 1, mDataByteSize: 2, mData: nil))
    transport.receive(&invalid)
    #expect(transport.stats.invalid)
    #expect(transport.stats.received == 0)
    var stereo = [Float](repeating: 0.25, count: 480)
    let changed = try bridge()
    withBuffer(&stereo, channels: 2) { changed.receive($0) }
    #expect(changed.stats.invalid)
    #expect(changed.stats.received == 0)
}

@Test func monoSelectionSanitizesAndPreservesAlignment() throws {
    let transport = try bridge(channels: 2)
    var stereo = [Float](repeating: 0.6, count: 480)
    stereo[0] = .nan
    stereo[2] = .infinity
    stereo[4] = -.infinity
    stereo[6] = -10
    stereo[8] = 10
    for index in stride(from: 1, to: stereo.count, by: 2) { stereo[index] = -0.5 }
    withBuffer(&stereo, channels: 2) { transport.receive($0) }
    var result = [Float](repeating: -2, count: 240)
    #expect(transport.take(into: &result) == false)
    #expect(result.prefix(5).elementsEqual([0, 0, 0, -1, 1]))
    #expect(result.dropFirst(5).allSatisfy { $0 == 0.6 })
}

@Test func backlogKeepsLatestSamplesAndSignalsOneDiscontinuity() throws {
    let transport = try bridge()
    let input = (0..<12_000).map { Float($0) / 12_000 }
    for start in stride(from: 0, to: input.count, by: 480) {
        var packet = Array(input[start..<(start + 480)])
        withBuffer(&packet) { transport.receive($0) }
    }
    try #require(transport.stats.inputDrops == input.count - 1920)
    var result = [Float](repeating: 0, count: 240)
    for offset in 0..<8 {
        #expect(transport.take(into: &result) == (offset == 0))
        #expect(result.elementsEqual(input.dropFirst(10080 + offset * 240).prefix(240)))
    }
}

@Test func transportKeepsWholePacketsAndPartialWorkerFramesAcrossRates() throws {
    for (rate, size) in [(8000, 8192), (16000, 2048), (24000, 2048), (44100, 4096),
                         (48000, 4096), (48000, 8192), (384000, 8192)] {
        let transport = try bridge(input: Double(rate))
        let chunk = rate / 100
        let remainder = (1 + 2 * size) % chunk
        let lengths = [1, size, size, chunk - remainder]
        let source = (0..<lengths.reduce(0, +)).map { Float($0) / 65_536 }
        var output = [Float](repeating: 0, count: chunk)
        var sent = 0
        var consumed = 0
        for length in lengths {
            var packet = Array(source[sent..<(sent + length)])
            withBuffer(&packet) { transport.receive($0) }
            sent += length
            try #require(!transport.isStopped && transport.stats.received == sent)
            try #require(transport.stats.inputDrops == 0)
            while consumed + chunk <= sent {
                #expect(transport.take(into: &output) == false)
                #expect(output.elementsEqual(source[consumed..<(consumed + chunk)]))
                consumed += chunk
            }
        }
        #expect(consumed == source.count)
    }
}

@Test func transportRejectsOversizedInputAndReleasesWaitingWorker() throws {
    let transport = try bridge()
    let started = DispatchSemaphore(value: 0)
    let finished = DispatchSemaphore(value: 0)
    let worker = Thread {
        var buffer = [Float](repeating: 0, count: 240)
        started.signal()
        if transport.take(into: &buffer) == nil { finished.signal() }
    }
    worker.start()
    defer { transport.stop() }
    try #require(started.wait(timeout: .now() + 2) == .success)
    transport.enqueue([Float](repeating: 0.5, count: 960))
    var packet = [Float](repeating: 0.25, count: 8193)
    withBuffer(&packet) { transport.receive($0) }
    #expect(transport.isStopped && transport.stats.invalid)
    #expect(transport.stats.received == 0)
    #expect(transport.queuedAt48k == 0)
    #expect(stereoRender(transport, frames: 480).allSatisfy { $0 == 0 })
    #expect(finished.wait(timeout: .now() + 2) == .success)
}

@Test func stereoUnderflowSilenceAndStopAreExplicit() throws {
    let transport = try bridge()
    var output = [Float](repeating: -0.9, count: 1024)
    let render = {
        withBuffer(&output, channels: 2) { transport.render($0) }
    }
    render()
    #expect(output.allSatisfy { $0 == 0 })
    #expect(transport.stats.signalState(since: 0, rate: 48000) == .waiting)
    transport.enqueue([Float](repeating: 0, count: 1024))
    render()
    #expect(transport.stats.signalState(since: 0, rate: 48000) == .silent)
    render()
    transport.enqueue([Float](repeating: 0.33, count: 1000))
    render()
    #expect(output.allSatisfy { $0 == 0.33 })
    #expect(transport.stats.signalState(since: 1024, rate: 48000) == .flowing)
    render()
    #expect(output.prefix(976).allSatisfy { $0 == 0.33 })
    #expect(output.suffix(48).allSatisfy { $0 == 0 })
    #expect(transport.stats.padding == 24)
    transport.enqueue([Float](repeating: 0.5, count: 1024))
    transport.stop()
    transport.stop()
    render()
    #expect(output.allSatisfy { $0 == 0 })
    #expect(transport.stats.delivered == 2024)
}

@Test func transportCountsEverySilencedFrameDuringStartupAndRepriming() throws {
    let transport = try bridge()
    for _ in 0..<2 {
        #expect(stereoRender(transport, frames: 512).allSatisfy { $0 == 0 })
    }
    #expect(transport.stats.startupPadding == 1024)
    #expect(transport.stats.padding == 0)
    transport.enqueue([Float](repeating: 0.5, count: 1024))
    _ = stereoRender(transport, frames: 1024)
    transport.enqueue([Float](repeating: 0.25, count: 20))
    let partial = stereoRender(transport, frames: 512)
    #expect(partial.prefix(40).allSatisfy { $0 == 0.25 })
    #expect(partial.dropFirst(40).allSatisfy { $0 == 0 })
    for _ in 0..<2 {
        #expect(stereoRender(transport, frames: 512).allSatisfy { $0 == 0 })
    }
    transport.enqueue([Float](repeating: 0.5, count: 512))
    #expect(stereoRender(transport, frames: 512).allSatisfy { $0 == 0 })
    transport.enqueue([Float](repeating: 0.5, count: 448))
    #expect(stereoRender(transport, frames: 512).allSatisfy { $0 == 0.5 })
    #expect(transport.stats.startupPadding == 1024)
    #expect(transport.stats.padding == 492 + 3 * 512)
    #expect(transport.stats.delivered == 1024 + 20 + 512)
}

@Test func transportTracksTheActualLastSignalWithinLargePackets() throws {
    let transport = try bridge(output: 8000)
    var packet = [Float](repeating: 0, count: 8192)
    packet[0] = 0.5
    transport.enqueue(packet)
    _ = stereoRender(transport, frames: 8192)
    #expect(transport.stats.lastSignal == 1)
    #expect(transport.stats.signalState(since: 0, rate: 8000) == .silent)
    packet[8191] = 0.5
    transport.enqueue(packet)
    _ = stereoRender(transport, frames: 8192)
    #expect(transport.stats.lastSignal == 16384)
    #expect(transport.stats.signalState(since: 8192, rate: 8000) == .flowing)
}

@Test func transportHandlesPlanarStereoAndRejectsAMissingPlane() throws {
    let format = try StreamFormat(description(24000, channels: 2, planar: true))
    let transport = AudioTransport(input: format, output: format)
    let pcm = try #require(AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 2))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: 480))
    buffer.frameLength = 480
    let channels = try #require(buffer.floatChannelData)
    channels[0].update(repeating: 0.25, count: 480)
    channels[1].update(repeating: -0.25, count: 480)
    transport.receive(buffer.audioBufferList)
    try #require(transport.stats.received == 480)
    var frame = [Float](repeating: 0, count: 240)
    for _ in 0..<2 {
        #expect(transport.take(into: &frame) == false)
        #expect(frame.allSatisfy { $0 == 0.25 })
        transport.enqueue(frame)
    }
    transport.render(buffer.mutableAudioBufferList)
    for channel in 0..<2 {
        #expect(UnsafeBufferPointer(start: channels[channel], count: 480).allSatisfy { $0 == 0.25 })
    }
    withBuffer(&frame) { transport.receive($0) }
    #expect(transport.isStopped && transport.stats.invalid)
}

@Test(arguments: [24_000, 44_100, 48_000], [false, true])
func studioPreservesShortHeadsetBacklogInOrder(_ rate: Int, _ splitBlock: Bool) throws {
    let transport = try bridge(output: Double(rate))
    let blockSize = rate / 100
    // A 512-frame callback at 48 kHz can leave a partial block above the
    // two-block reserve. Accept four 20 ms packets before the worker catches up.
    let queuedBlocks = splitBlock ? 4 : 3
    let rendered = splitBlock ? (512 * rate + 47_999) / 48_000 : blockSize
    let reserve = blockSize * queuedBlocks - rendered
    for _ in 0..<queuedBlocks {
        transport.enqueue([Float](repeating: 0.125, count: blockSize))
    }
    try #require(stereoRender(transport, frames: rendered).allSatisfy { $0 == 0.125 })
    var input = [Float](repeating: 0.25, count: 480)
    for _ in 0..<4 { withBuffer(&input) { transport.receive($0) } }
    try #require(transport.stats.inputDrops == 0)
    var taken = [Float](repeating: 0, count: 240)
    var markedGap = false
    for index in 1...8 {
        guard let gap = transport.take(into: &taken) else {
            Issue.record("worker stopped before the accepted input was drained")
            return
        }
        if gap { markedGap = true }
        transport.enqueue([Float](repeating: Float(index) / 10, count: blockSize))
    }
    #expect(!markedGap)
    let dropped = transport.stats.outputDrops
    try #require(dropped == 0, "discarded \(dropped) samples")
    try #require(stereoRender(transport, frames: reserve).allSatisfy { $0 == 0.125 })
    for index in 1...8 {
        let block = stereoRender(transport, frames: blockSize)
        try #require(block.allSatisfy { $0 == Float(index) / 10 })
    }
    #expect(transport.stats.padding == 0)
    #expect(transport.queuedAt48k == 0)
}

@Test func extraStudioReserveAppliesOnlyToBluetoothDictation() {
    for transport in [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE,
                      kAudioDeviceTransportTypeBuiltIn, kAudioDeviceTransportTypeUSB] {
        let source = AudioDevice(id: 1, uid: "test", name: "Test", inputs: true, outputs: false, transport: transport)
        let expected = source.isBluetooth ? 40 : 20
        #expect(Pipeline.reserveMilliseconds(source: source, preview: false, separating: false) == expected)
        #expect(Pipeline.reserveMilliseconds(source: source, preview: true, separating: false) == 20)
        #expect(Pipeline.reserveMilliseconds(source: source, preview: false, separating: true) == 80)
    }
}

@Test func bluetoothResumeToleratesOneLatePacketAcrossPlaybackPhases() throws {
    let source = AudioDevice(id: 1, uid: "headset", name: "Headset", inputs: true, outputs: false,
                             transport: kAudioDeviceTransportTypeBluetooth)
    let reserve = Pipeline.reserveMilliseconds(source: source, preview: false, separating: false)
    // Simulated clock in 48 kHz frames. Two 10 ms worker blocks per Bluetooth packet,
    // except the initial partial resampler block. One packet is late on re-enabling
    // cleanup. Playback must continue even when callbacks split a 10 ms block.
    let block = [Float](repeating: 0.25, count: 480)
    for phase in stride(from: 0, to: 512, by: 8) {
        let transport = try bridge(burst: reserve)
        var drift = DriftResampler(targetFill: 48 * reserve)
        var nextPlayback = phase
        var workerClock = 0
        for packet in 1...25 {
            let delay = packet == 21 ? 960 : 0
            let processing = (11...20).contains(packet) ? 1 : 36
            workerClock = max(packet * 960 + delay, workerClock)
            let blocks = packet == 1 ? 1 : 2
            for _ in 0..<blocks {
                workerClock += processing
                while nextPlayback <= workerClock {
                    _ = stereoRender(transport, frames: 512)
                    nextPlayback += 512
                }
                transport.enqueue(drift.process(block, currentFill: transport.queuedAt48k))
            }
        }
        let stats = transport.stats
        try #require(!stats.invalid && stats.delivered > 0)
        try #require(stats.startupPadding <= 75 * 48)
        try #require(stats.padding == 0 && stats.outputDrops == 0, "playback phase \(phase)")
    }
}

@Test func bluetoothStudioPreservesItsReserveWhileDrainingTheFullInputQueue() throws {
    let transport = try bridge(burst: 40)
    let block = [Float](repeating: 0.25, count: 480)
    for _ in 0..<6 { transport.enqueue(block) }
    try #require(stereoRender(transport, frames: 512).allSatisfy { $0 == 0.25 })
    var packet = [Float](repeating: 0.125, count: 480)
    for _ in 0..<5 { withBuffer(&packet) { transport.receive($0) } }
    var chunk = [Float](repeating: 0, count: 240)
    for _ in 0..<10 {
        try #require(transport.take(into: &chunk) == false)
        transport.enqueue(block)
    }
    #expect(transport.stats.inputDrops == 0 && transport.stats.outputDrops == 0)
    #expect(transport.queuedAt48k == 16 * 480 - 512)
}

@Test func speakerCanCatchUpAfterAQuarterSecondStallWithoutDiscardingAcceptedSpeech() throws {
    let transport = try bridge(burst: 80)
    var input = [Float](repeating: 0.25, count: 480)
    for _ in 0..<13 { withBuffer(&input) { transport.receive($0) } }
    try #require(transport.stats.inputDrops == 0)
    var taken = [Float](repeating: 0, count: 240)
    for _ in 0..<26 {
        try #require(transport.take(into: &taken) == false)
        try #require(taken == [Float](repeating: 0.25, count: 240))
    }
    // One queued packet plus three completed packets before playback runs.
    for index in 1...4 {
        transport.enqueue([Float](repeating: Float(index) / 8, count: 3840))
    }
    try #require(transport.stats.outputDrops == 0)
    for index in 1...4 {
        let block = stereoRender(transport, frames: 3840)
        try #require(block.allSatisfy { $0 == Float(index) / 8 })
    }
    #expect(transport.stats.padding == 0)
}

@Test func outputBackpressureDoesNotInvalidateContinuousMicrophoneHistory() throws {
    let transport = try bridge(burst: 80)
    var input = [Float](repeating: 0.25, count: 480)
    withBuffer(&input) { transport.receive($0) }
    for _ in 0..<6 { transport.enqueue([Float](repeating: 0.25, count: 3840)) }
    try #require(transport.stats.outputDrops > 0)
    try #require(transport.stats.inputDrops == 0)
    var taken = [Float](repeating: 0, count: 240)
    #expect(transport.take(into: &taken) == false)
    #expect(transport.take(into: &taken) == false)
    #expect(taken.allSatisfy { $0 == 0.25 })
    _ = stereoRender(transport, frames: 512)
    #expect(transport.stats.delivered == 512)
    #expect(!transport.stats.progressed(since: TransportStats()))
}

@Test(arguments: [24_000, 44_100, 48_000])
func transportFlagsOnlySustainedPlaybackPaddingAfterStartup(_ rate: Int) throws {
    let transport = try bridge(output: Double(rate))
    let threshold = rate / 10
    _ = stereoRender(transport, frames: threshold)
    #expect(!transport.stats.stalled)
    #expect(transport.stats.startupPadding == threshold)
    for _ in 0..<3 {
        transport.enqueue([Float](repeating: 0, count: rate / 50))
        _ = stereoRender(transport, frames: rate / 50)
        _ = stereoRender(transport, frames: threshold - 1)
        #expect(!transport.stats.stalled)
    }
    _ = stereoRender(transport, frames: 1)
    #expect(transport.stats.stalled)
    #expect(transport.stats.inputDrops == 0 && transport.stats.outputDrops == 0)
    transport.enqueue([Float](repeating: 0.5, count: rate / 50))
    #expect(stereoRender(transport, frames: rate / 50).allSatisfy { $0 == 0.5 })
    #expect(transport.stats.stalled)
}

@Test func stoppingWithALateTailWarnsWithoutSendingAnyMoreSpeech() throws {
    for queuedPackets in 1...3 {
        let transport = try bridge(burst: 80)
        let packet = [Float](repeating: 0.25, count: 3840)
        transport.enqueue(packet)
        _ = stereoRender(transport, frames: packet.count)
        for _ in 0..<queuedPackets { transport.enqueue(packet) }
        try #require(transport.stats.outputDrops == 0)
        transport.stop()
        #expect(transport.stats.stalled == (queuedPackets == 3))
        #expect(transport.queuedAt48k == 0)
        #expect(stereoRender(transport, frames: 512).allSatisfy { $0 == 0 })
    }
    let delayedInput = try bridge(burst: 80)
    var smallPacket = [Float](repeating: 0.125, count: 480)
    for _ in 0..<6 { withBuffer(&smallPacket) { delayedInput.receive($0) } }
    delayedInput.stop()
    #expect(delayedInput.stats.stalled && delayedInput.stats.inputDrops == 0)
}

@Test func stopCountsTheCombinedBluetoothTailWithoutFlaggingOneNormalInputCallback() throws {
    for packets in [1, 4, 5] {
        let transport = try bridge(burst: 40)
        transport.enqueue([Float](repeating: 0.25, count: 2880))
        _ = stereoRender(transport, frames: 512)
        var input = [Float](repeating: 0.125, count: 480)
        for _ in 0..<packets { withBuffer(&input) { transport.receive($0) } }
        #expect(transport.stats.inputDrops == 0 && transport.stats.outputDrops == 0)
        transport.stop()
        #expect(transport.stats.stalled == (packets == 5))
    }
    let speaker = try bridge(burst: 80)
    speaker.enqueue([Float](repeating: 0.25, count: 7680))
    var input = [Float](repeating: 0.125, count: 480)
    withBuffer(&input) { speaker.receive($0) }
    speaker.stop()
    #expect(!speaker.stats.stalled)
}

@Test func intervalCoverageRejectsADeviceThatFallsSilentAfterOneCallback() {
    let prior = TransportStats(received: 24000, delivered: 48000)
    func covers(_ current: TransportStats) -> Bool {
        current.coversInterval(since: prior, seconds: 1, inputRate: 24000, outputRate: 48000)
    }
    #expect(!covers(TransportStats(received: 24480, delivered: 48512)))
    #expect(!covers(TransportStats(received: 24480, delivered: 96000)))
    #expect(!covers(TransportStats(received: 48000, delivered: 48512)))
    #expect(covers(TransportStats(received: 48000, delivered: 96000)))
    let first = TransportStats(received: 21120, delivered: 41856, startupPadding: 6144)
    #expect(first.coversInterval(since: TransportStats(), seconds: 1, inputRate: 24000, outputRate: 48000))
}

@Test func transportBoundsNormalQueuesAndPrimesForTheProcessingBlock() throws {
    for (burst, inputBlocks, outputMilliseconds) in [(20, 8, 110), (40, 10, 150), (80, 32, 320)] {
        for rate in [24000, 48000] {
            let transport = try bridge(output: Double(rate), burst: burst)
            let framesPerMillisecond = rate / 1000
            let prime = burst * framesPerMillisecond
            transport.enqueue([Float](repeating: 0.25, count: prime - 1))
            #expect(stereoRender(transport, frames: 1) == [0, 0])
            #expect(transport.stats.startupPadding == 1)
            transport.enqueue([0.25])
            #expect(stereoRender(transport, frames: 1) == [0.25, 0.25])
            let chunk = [Float](repeating: 0.5, count: rate / 100)
            for _ in 0..<40 { transport.enqueue(chunk) }
            #expect(transport.queuedAt48k == outputMilliseconds * 48)
            let expectedDrops = prime - 1 + 40 * chunk.count - outputMilliseconds * framesPerMillisecond
            #expect(transport.stats.outputDrops == expectedDrops)
            #expect(stereoRender(transport, frames: chunk.count).allSatisfy { $0 == 0.5 })

            var input = [Float](repeating: 0.125, count: 240)
            for _ in 0..<inputBlocks {
                withBuffer(&input) { transport.receive($0) }
            }
            #expect(transport.stats.inputDrops == 0)
            var taken = [Float](repeating: 0, count: 240)
            #expect(transport.take(into: &taken) == false)  // capture is still continuous
            #expect(transport.take(into: &taken) == false)
            for _ in 0..<3 { withBuffer(&input) { transport.receive($0) } }
            #expect(transport.stats.inputDrops == 240)
            #expect(transport.take(into: &taken) == true)
            #expect(transport.take(into: &taken) == false)
        }
    }
}

@Test func transportAdaptsToHardwareBurstsWithoutPermanentlyIncreasingLatency() throws {
    let transport = try bridge(input: 8000, output: 384000)
    _ = stereoRender(transport, frames: 8192)
    var input = [Float](repeating: 0.25, count: 8192)
    withBuffer(&input) { transport.receive($0) }
    var worker = [Float](repeating: 0, count: 80)
    let converted = [Float](repeating: 0.25, count: 3840)
    for _ in 0..<(8192 / 80) {
        #expect(transport.take(into: &worker) == false)
        transport.enqueue(converted)
    }
    #expect(transport.stats.inputDrops == 0)
    #expect(transport.stats.outputDrops == 0)
    #expect(stereoRender(transport, frames: 8192).allSatisfy { $0 == 0.25 })
    var small = [Float](repeating: 0.1, count: 80)
    withBuffer(&small) { transport.receive($0) }
    _ = stereoRender(transport, frames: 3840)
    #expect(transport.queuedAt48k == 48 * (110 - 10))
    #expect(transport.stats.outputDrops == (8192 / 80) * 3840 - 8192 - 110 * 384)
    #expect(transport.take(into: &worker) == false)
}

@Test func transportAccumulatesLargeRenderPacketsFromSmallWorkerBlocks() throws {
    let transport = try bridge(output: 24000)
    let chunk = [Float](repeating: 0.25, count: 240)
    #expect(stereoRender(transport, frames: 8192).allSatisfy { $0 == 0 })
    for _ in 0..<35 { transport.enqueue(chunk) }
    #expect(stereoRender(transport, frames: 8192).allSatisfy { $0 == 0.25 })
    #expect(transport.stats.outputDrops == 0)
    #expect(transport.stats.padding == 0)
    #expect(transport.stats.startupPadding == 8192)
    _ = stereoRender(transport, frames: 240)
    let startingFrames = transport.queuedAt48k / 2
    for _ in 0..<12 { transport.enqueue(chunk) }
    #expect(transport.queuedAt48k == 110 * 48)
    #expect(transport.stats.outputDrops == startingFrames + 12 * chunk.count - 110 * 24)
}

@Test func largeHardwareBuffersNeverWaitForAnImpossibleQueueDepth() throws {
    for size in [4096, 8192, 8193] {
        let transport = try bridge()
        transport.enqueue([Float](repeating: 0.125, count: size))
        var output = [Float](repeating: 1, count: size * 2)
        withBuffer(&output, channels: 2) { transport.render($0) }
        if size > 8192 {
            #expect(transport.stats.invalid)
            #expect(output.allSatisfy { $0 == 0 })
        } else {
            #expect(transport.stats.delivered == size)
            #expect(output.allSatisfy { $0 == 0.125 })
        }
    }
}

@Test func workerWakeupsSurviveBurstsIdleAndCancellation() throws {
    let transport = try bridge()
    let ready = DispatchSemaphore(value: 0)
    let finished = DispatchSemaphore(value: 0)
    let worker = Thread {
        var buffer = [Float](repeating: 0, count: 240)
        while transport.take(into: &buffer) != nil { ready.signal() }
        finished.signal()
    }
    worker.start()
    var input = [Float](repeating: 0.25, count: 480)
    for _ in 0..<200 {
        withBuffer(&input) { transport.receive($0) }
        guard ready.wait(timeout: .now() + 1) == .success,
              ready.wait(timeout: .now() + 1) == .success else {
            Issue.record("Missed microphone wakeup")
            break
        }
    }
    transport.stop()
    #expect(finished.wait(timeout: .now() + 2) == .success)
    #expect(transport.stats.received == 96000)
    #expect(transport.stats.inputDrops == 0)
}

@Test func streamConverterMaintainsFrequencyAcrossChunkBoundaries() throws {
    for rate in [8000.0, 16000.0, 24000.0, 44100.0, 96000.0, 192000.0] {
        let size = Int(rate / 100)
        let converter = try MonoRateConverter(from: rate, to: 48000, capacity: size)
        var result = [Float]()
        for offset in 0..<100 {
            let samples = (0..<size).map { index in
                Float(sin(Double(index + offset * size) * 2 * Double.pi * 440 / rate)) * 0.2
            }
            result.append(contentsOf: try converter.convert(samples))
        }
        let crossings = zip(result, result.dropFirst()).filter { $0 <= 0 && $1 > 0 }.count
        #expect(abs(crossings - 440) <= 4)
        #expect(abs(result.count - 48000) <= 480)
        #expect(result.allSatisfy { $0.isFinite && abs($0) <= 0.25 })
        converter.reset()
        #expect(throws: StreamFailure.conversion) { try converter.convert([]) }
        #expect(throws: StreamFailure.conversion) { try converter.convert(Array(repeating: 0, count: size + 1)) }
    }
}

@Test func recordingsCannotDeleteAnotherTakeFromTheSameSecond() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let frame = [Float](repeating: 0, count: hop)
    for count in [25, 1, 25] {
        let take = try #require(TakeRecorder(dir: directory, micName: "sensitive", modelName: "studio",
                                            mix: 1, studioPolish: false, look: 2))
        for _ in 0..<count { take.append(raw: frame, clean: frame) }
        take.close()
    }
    let filenames = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    #expect(filenames.count == 6)
    #expect(filenames.allSatisfy { !$0.contains("sensitive") })
    for name in filenames where name.hasSuffix(".json") {
        let metadata = try String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
        #expect(!metadata.contains("sensitive"))
    }
}

@Test func cachedDeviceStatusNeverLogsPersonalDeviceNames() {
    let device = AudioDevice(id: 107, uid: "personal-BT-id", name: "private-name", inputs: true, outputs: false)
    #expect(!deviceSummary(device).contains("personal"))
    #expect(!deviceSummary(device).contains("private"))
    #expect(normalizedStrength(.nan) == 1)
    #expect(normalizedStrength(-2) == 0)
    #expect(normalizedStrength(3) == 1)
}

@Test func progressBeforeALastSecondFailureCannotPassTheCheck() throws {
    let transport = try bridge()
    let baseline = transport.stats
    var packet = [Float](repeating: 0.125, count: 480)
    withBuffer(&packet) { transport.receive($0) }
    transport.enqueue([Float](repeating: 0.125, count: 960))
    _ = stereoRender(transport, frames: 512)
    let active = transport.stats
    try #require(active.progressed(since: baseline))
    let failed = transport.interrupt()
    try #require(failed && transport.isStopped)
    transport.stop()
    let final = transport.stats
    #expect(final.interrupted && !final.invalid)
    #expect(!final.progressed(since: baseline))
    #expect(!final.continuous(since: active))
    #expect(stereoRender(transport, frames: 512).allSatisfy { $0 == 0 })
}

@Test func aLateCallbackAfterAnIntentionalStopCannotReportAnInterruption() throws {
    let transport = try bridge()
    let active = transport.stats
    transport.stop()
    let interrupted = transport.interrupt()
    #expect(!interrupted && !transport.stats.interrupted)
    #expect(transport.stats.continuous(since: active))
}

@Test func aRunningWorkerAloneCannotPassTheDeliveryCheck() {
    let initial = TransportStats()
    var next = TransportStats(received: 24000, delivered: 0)
    #expect(!next.progressed(since: initial))
    next.delivered = 47000
    #expect(next.progressed(since: initial))
    next.outputDrops = 1
    #expect(!next.progressed(since: initial))
    next.outputDrops = 0
    next.inputDrops = 1
    #expect(!next.progressed(since: initial))
    next.inputDrops = 0
    next.padding = 1
    #expect(!next.progressed(since: initial))
    next.padding = 0
    next.startupPadding = 960
    #expect(next.progressed(since: initial))
    next.startupPadding = 48000
    #expect(!next.progressed(since: initial))
    next.startupPadding = 0
    next.invalid = true
    #expect(!next.progressed(since: initial))
}

@Test func stoppingDeliveryCutsOffBothCallbacksDuringDelayedTeardown() throws {
    let transport = try bridge()
    var samples = [Float](repeating: 0.25, count: 960)
    transport.enqueue(samples)
    withBuffer(&samples) { transport.receive($0) }
    let before = transport.stats.received
    transport.stop()
    transport.enqueue(samples)
    withBuffer(&samples) { transport.receive($0) }
    withBuffer(&samples, channels: 2) { transport.render($0) }
    #expect(transport.isStopped)
    #expect(transport.stats.delivered == 0)
    #expect(transport.stats.received == before)
    #expect(samples.allSatisfy { $0 == 0 })
}

@Test func pairedWavFilesDropOldMarkersAndStayAlignedAcrossOverruns() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let take = try #require(TakeRecorder(dir: directory, micName: "mic", modelName: "studio",
                                        mix: 0, studioPolish: false, look: 2))
    let silence = [Float](repeating: 0, count: hop)
    let tone = [Float](repeating: 0.25, count: hop)
    for index in 0..<12 {
        try #require(take.append(raw: tone, clean: index < 3 ? silence : tone))
    }
    take.resetAlignment()
    for _ in 0..<12 {
        try #require(take.append(raw: silence, clean: silence))
    }
    take.close()
    let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    let audio = files.filter { $0.pathExtension == "wav" }
    try #require(audio.count == 2)
    for url in audio {
        let file = try AVAudioFile(forReading: url)
        try #require(file.length == 24 * hop)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 24 * AVAudioFrameCount(hop)))
        try file.read(into: buffer)
        let channel = try #require(buffer.floatChannelData?[0])
        let samples = UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))
        #expect(samples.prefix(3 * hop).allSatisfy { $0 == 0 })
        #expect(samples[(3 * hop)..<(12 * hop)].allSatisfy { $0 == 0.25 })
        #expect(samples.suffix(12 * hop).allSatisfy { $0 == 0 })
    }
}
