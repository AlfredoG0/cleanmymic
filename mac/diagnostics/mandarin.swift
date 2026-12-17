// macOS 26+, installed zh_CN SpeechTranscriber asset. No microphone access.
import AVFoundation
import Foundation
import Speech

@main
struct MandarinBenchmark {
    static let rate = 24_000
    static let dataset = ProcessInfo.processInfo.environment["CORPUS"] ?? "default"
    static var voices: [String] {
        switch dataset {
        case "extra": ["Reed (中文（中国大陆）)", "Flo (中文（中国大陆）)"]
        case "male": ["Reed (中文（中国大陆）)", "Eddy (中文（中国大陆）)"]
        default: ["Eddy (中文（中国大陆）)", "Tingting"]
        }
    }
    static var phrases: [String] {
        switch dataset {
        case "extra": ["明天下午三点，请把文件放在我桌上", "天气预报说明天有雨，出门的时候记得带伞"]
        case "male": ["麻烦核对一下今天收到的所有订单，再告诉我最后的数量", "我在楼下等你，我们一起去附近的餐厅吃饭"]
        default: [
            "请帮我整理昨天上午的直播数据，按时间顺序列出每个小时的订单量",
            "下午开会的地点改了，大家记得带上电脑，去楼上的会议室集合"
        ]
        }
    }

    static func say(_ index: Int, at url: URL, enrollment: Bool = false) throws -> [Float] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        let reference = "现在我在测试语音输入，请只听我的声音，今天外面天气不错，适合出门散步"
        process.arguments = ["-v", voices[index], "-o", url.path, enrollment ? reference : phrases[index]]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
        return try normalizedAudio(at: url)
    }

    static func normalizedAudio(at url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        guard file.length > 0,
              Double(file.length) <= file.processingFormat.sampleRate * 30 else {
            throw StreamFailure.conversion
        }
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buffer)
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1)!
        let converter = AVAudioConverter(from: file.processingFormat, to: format)!
        let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate * 30))!
        nonisolated(unsafe) var consumed = false
        nonisolated(unsafe) let pcm = buffer
        let status = converter.convert(to: output, error: nil) { _, state in
            if consumed { state.pointee = .endOfStream; return nil }
            state.pointee = .haveData
            consumed = true
            return pcm
        }
        guard status != .error, output.frameLength > rate else { throw StreamFailure.conversion }
        let samples = Array(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength)))
        let rms = sqrt(samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count))
        guard rms > 0 else { throw StreamFailure.conversion }
        return samples.map { $0 * (0.04 / rms) }
    }

    static func run(_ recording: [Float], engine: Enhancer) throws -> [[Float]] {
        let converter = try MonoRateConverter(from: Double(rate), to: 48000, capacity: 240)
        var original: [Float] = []
        for start in stride(from: 0, through: recording.count - 240, by: 240) {
            original += try converter.convert(Array(recording[start..<(start + 240)]))
        }
        var cleaned: [Float] = []
        engine.preamp.enabled = true
        engine.polish = StudioPolish(enabled: false, limitPeaks: true)
        for start in stride(from: 0, through: original.count - hop, by: hop) {
            cleaned += try engine.process(Array(original[start..<(start + hop)]))
        }
        return [original, cleaned]
    }

    static func speakerOutput(_ recording: [Float], profile: SpeakerProfile) throws -> [Float] {
        let converter = try MonoRateConverter(from: Double(rate), to: 16000, capacity: 240)
        let stream = try SpeakerStream(profile: profile)
        var result = [Float]()
        let startTime = ProcessInfo.processInfo.systemUptime
        for start in stride(from: 0, through: recording.count - 240, by: 240) {
            let input = try converter.convert(Array(recording[start..<(start + 240)]))
            result += try stream.process(input)
        }
        let seconds = Double(recording.count) / Double(rate)
        let elapsed = ProcessInfo.processInfo.systemUptime - startTime
        guard result.count > Int((seconds - 0.4) * 48000) else { throw StreamFailure.processing }
        print(String(format: "speakerRTF=%.4f", elapsed / seconds))
        return result
    }

    static func transcribe(_ samples: [Float], at url: URL) async throws -> String {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = buffer.frameCapacity
        buffer.floatChannelData![0].update(from: samples, count: samples.count)
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        let module = SpeechTranscriber(locale: Locale(identifier: "zh_CN"), preset: .transcription)
        let analyzer = SpeechAnalyzer(modules: [module])
        let read = Task {
            var result = ""
            for try await item in module.results where item.isFinal {
                result += String(item.text.characters)
            }
            return result
        }
        try await analyzer.start(inputAudioFile: AVAudioFile(forReading: url), finishAfterFile: true)
        return try await read.value
    }

    static func editDistance(_ expected: [Character], _ actual: [Character]) -> Int {
        var row = Array(0...actual.count)
        for (i, reference) in expected.enumerated() {
            var next = [i + 1]
            for (j, item) in actual.enumerated() {
                next.append(min(next[j] + 1, row[j + 1] + 1, row[j] + (item == reference ? 0 : 1)))
            }
            row = next
        }
        return row.last!
    }

    static func letters(_ string: String) -> [Character] {
        Array(string.filter { $0.isLetter || $0.isNumber })
    }

    static func main() async {
        do { try await evaluate() }
        catch {
            print("Mandarin evaluation failed", error)
            exit(1)
        }
    }

    static func evaluate() async throws {
        guard ["default", "extra", "male", "aishell"].contains(dataset) else {
            print("CORPUS must be default, extra, male or aishell")
            exit(2)
        }
        print("CORPUS", dataset)
        // -100 denotes the target alone, +100 the competing voice alone.
        // For +100 count inserted characters separately, never divide by zero.
        guard await SpeechTranscriber.installedLocales.contains(where: { $0.identifier == "zh_CN" }),
              CommandLine.arguments.count == 2 else {
            print("Requires an installed zh_CN transcription model and a path to CleanMyMicStudio.mlmodelc")
            exit(2)
        }
        let model = URL(fileURLWithPath: CommandLine.arguments[1])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        if dataset == "aishell" {
            try await evaluateAIShell(model: model, scratch: directory)
            return
        }
        let tracks = try voices.indices.map { try say($0, at: directory.appendingPathComponent("\($0).aiff")) }
        let targetPath = ProcessInfo.processInfo.environment["VOXLOCK"]
        let speakerOnly = ProcessInfo.processInfo.environment["SPEAKER_ONLY"] == "1"
        if speakerOnly && targetPath == nil { throw TargetSpeaker.Failure.unavailable }
        for speaker in voices.indices {
            let profile = try targetPath.map { path in
                let sample = try say(speaker, at: directory.appendingPathComponent("enroll.aiff"), enrollment: true)
                let converter = try MonoRateConverter(from: Double(rate), to: 16000, capacity: 240)
                var reference = [Float]()
                for start in stride(from: 0, through: sample.count - 240, by: 240) {
                    reference += try converter.convert(Array(sample[start..<(start + 240)]))
                    if reference.count >= TargetSpeaker.referenceCount { break }
                }
                return try SpeakerProfile(directory: URL(fileURLWithPath: path),
                                          reference: Array(reference.prefix(TargetSpeaker.referenceCount)))
            }
            let reference = letters(phrases[speaker])
            for (offset, db) in [(0, 100), (0, -100), (2, -6), (2, 0), (2, 6), (0, 0), (-2, 0), (0, 6)] {
                var signal = [Float](repeating: 0, count: tracks.map(\.count).max()! + rate * 4)
                for (track, delay, scale) in [(speaker, max(0, -offset), db == 100 ? Float(0) : Float(1)),
                                               (1 - speaker, max(0, offset), db == -100 ? 0 : pow(10, Float(db == 100 ? 0 : db) / 20))] {
                    for (index, value) in tracks[track].enumerated() {
                        signal[index + delay * rate + rate / 4] += value * scale
                    }
                }
                let input = signal.map { max(-1, min(1, $0)) }
                var outputs: [(Int, [Float])] = []
                if !speakerOnly {
                    let standard = try run(input, engine: Enhancer(model))
                    outputs.append((0, standard[0]))
                    outputs.append((1, standard[1]))
                }
                if let profile { outputs.append((2, try speakerOutput(input, profile: profile))) }
                for (index, samples) in outputs {
                    let words = try await transcribe(samples, at: directory.appendingPathComponent("input.wav"))
                    let expected = db == 100 ? [] : reference
                    let errors = editDistance(expected, letters(words))
                    print("target=\(speaker) offset=\(offset) competingDB=\(db) cleaned=\(index) errors=\(errors)/\(expected.count) \(words)")
                }
            }
        }
    }
}

// Two different utterances per speaker from the public AISHELL-3 test split.
// Same-group pairings form a cycle. Cross-group pairings use a different voice.
// The enrollment utterance is never mixed into the evaluation signal.
extension MandarinBenchmark {
    struct Scores {
        var cases = 0
        var characters = 0
        var errors = [0, 0, 0]

        mutating func add(_ values: [Int], length: Int) {
            cases += 1
            characters += length
            for index in values.indices {
                errors[index] += values[index]
            }
        }
    }

    static func evaluateAIShell(model: URL, scratch: URL) async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let folder = environment["AISHELL_INPUT"], let assets = environment["VOXLOCK"] else {
            throw TargetSpeaker.Failure.unavailable
        }
        let directory = URL(fileURLWithPath: folder)
        let validation = environment["AISHELL_SPLIT"] == "validation"
        let pairs = validation ? [
            ("00730202", "00730450"), ("05440038", "05440247"),
            ("07170091", "07170014"), ("07490091", "07490047")
        ] : [
            ("07360015", "07360022"), ("01390432", "01390359"),
            ("05350009", "05350209"), ("05900043", "05900401"),
            ("06930024", "06930029"), ("07020075", "07020017"),
            ("07110066", "07110083"), ("07160020", "07160086")
        ]
        let groupSize = pairs.count / 2
        print("AISHELL-3", validation ? "validation" : "development")
        func filename(_ identifier: String) -> String { "SSB\(identifier).wav" }
        let labels = try String(contentsOf: directory.appendingPathComponent("content.txt"), encoding: .utf8)
        let names = Set(pairs.map { filename($0.0) })
        var transcripts: [String: [Character]] = [:]
        for line in labels.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard let name = fields.first, names.contains(String(name)) else { continue }
            let text = stride(from: 1, to: fields.count, by: 2).map { fields[$0] }.joined()
            guard transcripts[String(name)] == nil else { throw StreamFailure.buffer }
            transcripts[String(name)] = letters(text)
        }
        let speakers = try String(contentsOf: directory.appendingPathComponent("spk-info.txt"), encoding: .utf8)
        var groups: [String: String] = [:]
        for line in speakers.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            if fields.count >= 3 && fields[0].hasPrefix("SSB") {
                groups[String(fields[0])] = String(fields[2])
            }
        }
        guard Set(pairs.map { $0.0.prefix(4) }).count == pairs.count else { throw StreamFailure.buffer }
        for (index, pair) in pairs.enumerated() {
            let key = String(filename(pair.0).prefix(7))
            guard groups[key] == (index < groupSize ? "male" : "female") else { throw StreamFailure.buffer }
        }
        let tracks = try pairs.map { try normalizedAudio(at: directory.appendingPathComponent(filename($0.0))) }
        var scores: [String: Scores] = [:]
        for speaker in pairs.indices {
            let (test, enrollment) = pairs[speaker]
            guard test != enrollment, test.prefix(4) == enrollment.prefix(4),
                  let words = transcripts[filename(test)], !words.isEmpty else {
                throw StreamFailure.buffer
            }
            let reference = try normalizedAudio(at: directory.appendingPathComponent(filename(enrollment)))
            let converter = try MonoRateConverter(from: Double(rate), to: 16000, capacity: 240)
            var converted: [Float] = []
            for start in stride(from: 0, through: reference.count - 240, by: 240) {
                converted += try converter.convert(Array(reference[start..<(start + 240)]))
                if converted.count >= TargetSpeaker.referenceCount { break }
            }
            let profile = try SpeakerProfile(directory: URL(fileURLWithPath: assets),
                                             reference: Array(converted.prefix(TargetSpeaker.referenceCount)))
            let sameGroup = speaker / groupSize * groupSize + (speaker + 1) % groupSize
            let otherGroup = (speaker + groupSize) % pairs.count
            for (scenario, competitor, decibels) in [
                ("alone", sameGroup, 0), ("other-only", sameGroup, 0),
                ("same", sameGroup, 0), ("same", sameGroup, 6),
                ("cross", otherGroup, 0), ("cross", otherGroup, 6)
            ] {
                let target = tracks[speaker]
                let other = tracks[competitor]
                let gain = pow(10, Float(decibels) / 20)
                var signal = [Float](repeating: 0, count: max(target.count, other.count) + rate * 5 / 4)
                if scenario != "other-only" {
                    for index in target.indices { signal[index + rate / 4] += target[index] }
                }
                if scenario != "alone" {
                    for index in other.indices { signal[index + rate / 4] += other[index] * gain }
                }
                signal = signal.map { max(-1, min(1, $0)) }
                var outputs = try run(signal, engine: Enhancer(model))
                outputs.append(try speakerOutput(signal, profile: profile))
                let expected = scenario == "other-only" ? [] : words
                var errors: [Int] = []
                for samples in outputs {
                    let transcription = try await transcribe(samples, at: scratch.appendingPathComponent("test.wav"))
                    errors.append(editDistance(expected, letters(transcription)))
                }
                var categories = [scenario]
                // Do not silently lose long number strings to ASR text formatting.
                // Keep every sample in the totals and report this subset separately.
                let numerals = Set("零一二三四五六七八九十百千万亿点")
                let numeric = words.filter { numerals.contains($0) }.count * 2 > words.count
                if numeric && scenario == "alone" { categories.append("numeric-alone") }
                if scenario == "same" || scenario == "cross" {
                    if numeric { categories.append("numeric-overlap") }
                    categories += ["overlap", "overlap-\(decibels)dB", "overlap-target-\(speaker)"]
                    if scenario == "same" { categories.append(speaker < groupSize ? "two-male" : "two-female") }
                }
                for name in categories {
                    scores[name, default: Scores()].add(errors, length: expected.count)
                }
                print("target=\(speaker) scenario=\(scenario) competingDB=\(decibels) chars=\(expected.count) edits=\(errors)")
            }
        }
        guard scores["overlap"]?.cases == pairs.count * 4,
              scores["other-only"]?.cases == pairs.count,
              scores["alone"]?.cases == pairs.count else { throw StreamFailure.buffer }
        for (name, score) in scores.sorted(by: { $0.key < $1.key }) {
            print("total \(name) cases=\(score.cases) chars=\(score.characters) raw/studio/speaker=\(score.errors)")
        }
    }
}
