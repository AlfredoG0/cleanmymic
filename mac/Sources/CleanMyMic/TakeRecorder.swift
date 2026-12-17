import AVFoundation

/// Optional local raw+clean paired WAV recorder (worker thread only; off I/O threads; disabled unless `dir` is set).
/// Writes sample-aligned 48 kHz mono float32 WAVs (`*_raw.wav` and `*_clean.wav`) plus a JSON metadata sidecar.
nonisolated final class TakeRecorder {
    private let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
    private var rawFile: AVAudioFile?
    private var cleanFile: AVAudioFile?
    private var rawDelay: [[Float]]
    private let rawURL: URL
    private let cleanURL: URL
    private let metaURL: URL
    private var framesWritten = 0
    var isOpen: Bool { rawFile != nil && cleanFile != nil }

    init?(dir: URL, micName: String, modelName: String, mix: Float, studioPolish: Bool, look: Int) {
        let fm = FileManager.default
        var incomplete = [URL]()
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let df = DateFormatter()
            df.dateFormat = "yyyyMMdd-HHmmss"
            let ts = df.string(from: Date())
            let slug: (String) -> String = { s in
                let kept = s.lowercased().map { ($0.isLetter || $0.isNumber) ? $0 : "-" }
                return String(kept).replacingOccurrences(of: "--+", with: "-", options: .regularExpression)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            }
            let stem = "\(ts)_\(slug(modelName))_\(UUID().uuidString)"
            rawURL = dir.appendingPathComponent("\(stem)_raw.wav")
            cleanURL = dir.appendingPathComponent("\(stem)_clean.wav")
            metaURL = dir.appendingPathComponent("\(stem).json")
            rawFile = try AVAudioFile(forWriting: rawURL, settings: format.settings,
                                      commonFormat: .pcmFormatFloat32, interleaved: false)
            incomplete.append(rawURL)
            cleanFile = try AVAudioFile(forWriting: cleanURL, settings: format.settings,
                                        commonFormat: .pcmFormatFloat32, interleaved: false)
            incomplete.append(cleanURL)
            rawDelay = [[Float]](repeating: [Float](repeating: 0, count: hop), count: max(0, look) + 1)
            let meta: [String: Any] = [
                "startedAt": ISO8601DateFormatter().string(from: Date()),
                "source": "selected microphone",
                "model": modelName,
                "mix": mix,
                "studioPolish": studioPolish,
                "sampleRate": 48000,
                "lookHops": look,
            ]
            let data = try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: metaURL, options: .withoutOverwriting)
        } catch {
            for url in incomplete { try? fm.removeItem(at: url) }
            return nil
        }
    }

    func resetAlignment() {
        rawDelay = Array(repeating: [Float](repeating: 0, count: hop), count: rawDelay.count)
    }

    @discardableResult
    func append(raw: [Float], clean: [Float]) -> Bool {
        guard let rawFile, let cleanFile, raw.count == hop, clean.count == hop else { return false }
        rawDelay.append(raw)
        let alignedRaw = rawDelay.removeFirst()
        guard write(alignedRaw, to: rawFile), write(clean, to: cleanFile) else {
            AppLog.shared.error("recorder", "Could not write take. Recording stopped.")
            close()
            return false
        }
        framesWritten += 1
        return true
    }

    private func write(_ samples: [Float], to file: AVAudioFile) -> Bool {
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else { return false }
        buf.frameLength = AVAudioFrameCount(samples.count)
        guard let destination = buf.floatChannelData?[0] else { return false }
        destination.update(from: samples, count: samples.count)
        do {
            try file.write(from: buf)
            return true
        } catch {
            return false
        }
    }

    func close() {
        rawFile = nil
        cleanFile = nil
        if framesWritten < 20 {  // drop accidental <0.2 s empty opens
            let fm = FileManager.default
            try? fm.removeItem(at: rawURL)
            try? fm.removeItem(at: cleanURL)
            try? fm.removeItem(at: metaURL)
        }
    }
}
