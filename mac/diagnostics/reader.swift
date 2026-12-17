// Run explicitly with CleanMyMic already selected as the Mac input.
// Measures the receiving side only. No audio files, app inventory or transcription.
import AVFoundation
import CoreMedia
import Foundation

final class VirtualMicMeter: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    var origin = ProcessInfo.processInfo.systemUptime
    var firstDelivery: Double?
    var firstSignal: Double?
    var previous: Double?
    var lastSignal: Double?
    var frames = 0
    var longestGap = 0.0
    var invalid = false
    var windows = Set<Int>()

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        let timestamp = ProcessInfo.processInfo.systemUptime - origin
        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let description = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              description.mSampleRate == 48000, description.mChannelsPerFrame == 1,
              description.mBitsPerChannel == 32, description.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              let data = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            invalid = true
            return
        }
        let count = CMSampleBufferGetNumSamples(sampleBuffer)
        let bytes = CMBlockBufferGetDataLength(data)
        guard count > 0, count <= 65536, bytes == count * 4 else {
            invalid = true
            return
        }
        var mono = [Float](repeating: 0, count: count)
        let status = mono.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: bytes, destination: $0.baseAddress!)
        }
        guard status == kCMBlockBufferNoErr, mono.allSatisfy(\.isFinite) else {
            invalid = true
            return
        }
        firstDelivery = firstDelivery ?? timestamp
        if let previous { longestGap = max(longestGap, timestamp - previous) }
        previous = timestamp
        frames += count
        if mono.contains(where: { abs($0) > 0.0000001 }) {
            firstSignal = firstSignal ?? timestamp
            lastSignal = timestamp
            windows.insert(Int(timestamp * 2))
        }
    }

    func report(_ duration: Double) -> Bool {
        let expected = duration * 48000
        let coverage = Double(frames) / expected
        print(String(format: "duration=%.2fs frames=%d coverage=%.3f firstBuffer=%.3fs firstSignal=%.3fs lastSignal=%.3fs longestGap=%.3fs activeHalfSeconds=%d invalid=%d",
                     duration, frames, coverage, firstDelivery ?? -1, firstSignal ?? -1, lastSignal ?? -1,
                     longestGap, windows.count, invalid ? 1 : 0))
        return !invalid && (0.9...1.1).contains(coverage) && longestGap < 0.3 && firstSignal != nil
    }
}

guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
    print("Microphone access must already be granted to the host")
    exit(2)
}
let durations = CommandLine.arguments.dropFirst().compactMap(Double.init)
guard durations.count + 1 == CommandLine.arguments.count, !durations.isEmpty,
      durations.allSatisfy({ (0.5...120).contains($0) }), durations.reduce(0, +) <= 300 else {
    print("usage: swift mac/diagnostics/reader.swift 10.5 [duration ...]")
    exit(2)
}
var successes = 0
for (index, duration) in durations.enumerated() {
    guard let device = AVCaptureDevice.default(for: .audio), device.uniqueID == "CleanMyMic_UID" else {
        print("The virtual microphone is not the default input. No capture started")
        exit(3)
    }
    let session = AVCaptureSession()
    let meter = VirtualMicMeter()
    let input = try AVCaptureDeviceInput(device: device)
    let output = AVCaptureAudioDataOutput()
    output.audioSettings = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVLinearPCMIsFloatKey: true,
        AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsNonInterleaved: false,
        AVNumberOfChannelsKey: 1,
        AVSampleRateKey: 48000
    ]
    let queue = DispatchQueue(label: "CleanMyMic.reader")
    output.setSampleBufferDelegate(meter, queue: queue)
    guard session.canAddInput(input) else { exit(4) }
    session.addInput(input)
    guard session.canAddOutput(output) else { exit(4) }
    session.addOutput(output)
    meter.origin = ProcessInfo.processInfo.systemUptime
    session.startRunning()
    Thread.sleep(forTimeInterval: duration)
    session.stopRunning()
    queue.sync {
        if meter.report(duration) { successes += 1 }
    }
    session.removeOutput(output)
    session.removeInput(input)
    if index + 1 < durations.count { Thread.sleep(forTimeInterval: 0.35) }
}
print("Windows with callbacks and at least one nonzero sample:", successes, "/", durations.count)
if successes != durations.count { exit(5) }
