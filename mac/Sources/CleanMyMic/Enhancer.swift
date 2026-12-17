// One Core ML engine (from train/export.py) run the way model.stream() / dfn3.stream() do: 960-sample window,
// 480-sample hop, 48 kHz mono, 480 samples in and 480 out. Shared by the app and the mac/live.swift test tool.
// The window and spectrum compression come from the package's metadata: ours or DeepFilterNet3.
import Accelerate
import CoreML
import Synchronization

nonisolated let win = 960, hop = 480, bins = 481

nonisolated final class Enhancer {
    /// A model loaded ahead of use (about 17 MB while it waits). Loading takes 40 ms, or 300 ms when the file has
    /// not been read for a while, and all of that is silence at the start of a call or dictation.
    /// Unchecked: a Core ML model is for one thread at a time, so it is handed over whole and never shared. The
    /// next Enhancer for that file takes it out of `ready`.
    private struct Loaded: @unchecked Sendable {
        let url: URL, model: MLModel
    }

    private static let ready = Mutex<Loaded?>(nil)

    /// Loads the model at `url` and runs it once, for the next `Enhancer(url)` to pick up.
    static func preload(_ url: URL) throws {
        if ready.withLock({ $0?.url == url }) { return }
        let model = try Enhancer(url).model  // that Enhancer is gone after this line: nothing else holds the model
        ready.withLock { $0 = Loaded(url: url, model: model) }
    }

    enum FrameError: LocalizedError, Equatable {
        case wrongSampleCount, metadata(String), feature(String), transform

        var errorDescription: String? {
            switch self {
            case .wrongSampleCount: "Expected a \(hop)-sample audio frame"
            case .metadata(let key): "Invalid audio model metadata: \(key)"
            case .feature(let name): "Missing or incompatible audio model feature: \(name)"
            case .transform: "Unable to create audio transforms"
            }
        }
    }

    /// The exported models have one fixed spectrum plus recurrent input/output pairs.
    struct Layout {
        static let spectrumShape: [NSNumber] = [1, 1, NSNumber(value: 2 * bins)]
        let feedback: [(input: String, output: String, shape: [NSNumber])]
        let compression: Float
        let look: Int

        init(inputs: [String: [NSNumber]], outputs: [String: [NSNumber]], metadata: [String: String]) throws {
            guard inputs["x"] == Self.spectrumShape else { throw FrameError.feature("x") }
            guard outputs["y"] == Self.spectrumShape else { throw FrameError.feature("y") }
            guard let exponent = Float(metadata["compress"] ?? "0.3"), exponent > 0, exponent <= 1,
                  (1 / exponent).isFinite else { throw FrameError.metadata("compress") }
            // Bound the dry delay and preamp history before allocating either. One second is already
            // well beyond the two-hop lookahead of the bundled models.
            guard let frames = Int(metadata["look"] ?? "0"), (0...100).contains(frames) else {
                throw FrameError.metadata("look")
            }
            compression = exponent
            look = frames
            var pairs = [(String, String, [NSNumber])]()
            // Bound even malformed shape products before allocating the Float32 state (64 MiB total).
            var remaining = 64 * 1024 * 1024 / MemoryLayout<Float>.stride
            for (name, shape) in inputs where name != "x" {
                let output = "\(name)_out"
                guard !shape.isEmpty else { throw FrameError.feature(name) }
                var count = 1
                for dimension in shape {
                    let width = dimension.intValue
                    guard width > 0, width <= remaining / count else { throw FrameError.feature(name) }
                    count *= width
                }
                remaining -= count
                guard outputs[output] == shape else { throw FrameError.feature(output) }
                pairs.append((name, output, shape))
            }
            feedback = pairs
        }

        static func shapes(_ features: [String: MLFeatureDescription]) throws -> [String: [NSNumber]] {
            var result = [String: [NSNumber]]()
            for (name, feature) in features {
                guard let array = feature.multiArrayConstraint,
                      [.float16, .float32, .double].contains(array.dataType) else { throw FrameError.feature(name) }
                result[name] = array.shape
            }
            return result
        }

        /// Verify the actual prediction too, including flexible outputs. Only publish a complete state.
        func read(_ prediction: MLFeatureProvider) throws -> (estimate: [Float], state: [String: MLMultiArray]) {
            guard let y = prediction.featureValue(for: "y")?.multiArrayValue,
                  y.shape == Self.spectrumShape else { throw FrameError.feature("y") }
            let estimate = MLShapedArray<Float>(converting: y).scalars
            guard estimate.count == 2 * bins, estimate.allSatisfy(\.isFinite) else { throw FrameError.feature("y") }
            var next = [String: MLMultiArray](minimumCapacity: feedback.count)
            for pair in feedback {
                guard let value = prediction.featureValue(for: pair.output)?.multiArrayValue,
                      value.shape == pair.shape else { throw FrameError.feature(pair.output) }
                next[pair.input] = value
            }
            return (estimate, next)
        }
    }

    let model: MLModel
    private(set) var state: [String: MLMultiArray] = [:]
    private let initialState: [String: MLMultiArray]
    private let layout: Layout
    private let spectrum: MLMultiArray
    let window: [Float], c: Float  // c: the model's spectrum exponent (1: plain spectrum)
    let look: Int  // frames the model looks ahead: its output lags by 1 + look hops
    var mix: Float = 1  // strength: 1 = the model's output, 0 = the raw input, time-aligned with it
    var preamp: InputPreamp  // Pipeline turns this on so quiet mics (-60 dBFS) never starve DFN3's running norms
    var polish = StudioPolish(enabled: false, limitPeaks: false)  // Pipeline turns peak limiting + optional polish on
    private var recovery: QuietWords?
    private var resumeHops = 0
    private var wasBypassed = false
    private var previous = [Float](repeating: 0, count: hop)
    private var tail = [Float](repeating: 0, count: hop)
    private var dry: Delay<[Float]>
    private let fwd: vDSP_DFT_Setup
    private let inv: vDSP_DFT_Setup

    private static func zeroed(_ shape: [NSNumber]) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: shape, dataType: .float32)
        array.withUnsafeMutableBytes { bytes, _ in
            _ = bytes.initializeMemory(as: Float.self, repeating: 0)
        }
        return array
    }

    /// A compiled .mlmodelc (the app bundles these) or an .mlpackage (compiled here).
    init(_ url: URL) throws {
        let waiting = Self.ready.withLock { kept in
            guard kept?.url == url else { return Loaded?.none }
            defer { kept = nil }
            return kept
        }
        model = try waiting?.model
            ?? MLModel(contentsOf: url.pathExtension == "mlmodelc" ? url : try MLModel.compileModel(at: url))
        let meta = model.modelDescription.metadata[.creatorDefinedKey] as? [String: String] ?? [:]
        let schema = try Layout(inputs: Layout.shapes(model.modelDescription.inputDescriptionsByName),
                                outputs: Layout.shapes(model.modelDescription.outputDescriptionsByName), metadata: meta)
        layout = schema
        for pair in schema.feedback {
            state[pair.input] = try Self.zeroed(pair.shape)
        }
        initialState = state
        c = schema.compression
        look = schema.look
        preamp = InputPreamp(enabled: false, look: look)
        dry = Delay(1 + look, [Float](repeating: 0, count: hop))
        window = meta["window"] == "vorbis"  // libDF's: sin(pi/2 sin^2(pi (n + 0.5) / N))
            ? (0..<win).map { Float(sin(0.5 * Double.pi * pow(sin(Double.pi * (Double($0) + 0.5) / Double(win)), 2))) }
            : (0..<win).map { sqrt(0.5 - 0.5 * cos(2 * Float.pi * Float($0) / Float(win))) }
        spectrum = try Self.zeroed(Layout.spectrumShape)
        if waiting == nil {  // a preloaded model already passed its warmup prediction
            let warmup = try MLDictionaryFeatureProvider(dictionary: state.merging(["x": spectrum]) { $1 })
            let loaded = model
            try autoreleasepool { _ = try schema.read(loaded.prediction(from: warmup)) }
        }
        guard let forward = vDSP_DFT_zrop_CreateSetup(nil, vDSP_Length(win), .FORWARD) else {
            throw FrameError.transform
        }
        guard let inverse = vDSP_DFT_zrop_CreateSetup(nil, vDSP_Length(win), .INVERSE) else {
            vDSP_DFT_DestroySetup(forward)
            throw FrameError.transform
        }
        fwd = forward
        inv = inverse
    }

    deinit {
        vDSP_DFT_DestroySetup(fwd)
        vDSP_DFT_DestroySetup(inv)
    }

    /// Standard (numpy-scaled) real DFT of 960 samples -> 481 bins. vDSP's zrop output is 2x and packs Nyquist in im[0].
    func rfft(_ x: [Float]) -> ([Float], [Float]) {
        let inR = (0..<hop).map { x[2 * $0] }, inI = (0..<hop).map { x[2 * $0 + 1] }
        var oR = [Float](repeating: 0, count: hop), oI = oR
        vDSP_DFT_Execute(fwd, inR, inI, &oR, &oI)
        var re = [Float](repeating: 0, count: bins), im = re
        re[0] = oR[0] / 2
        re[hop] = oI[0] / 2
        for k in 1..<hop { re[k] = oR[k] / 2; im[k] = oI[k] / 2 }
        return (re, im)
    }

    func irfft(_ re: [Float], _ im: [Float]) -> [Float] {
        let inR = Array(re.prefix(hop))
        var inI = Array(im.prefix(hop))
        inI[0] = re[hop]
        var oR = [Float](repeating: 0, count: hop), oI = oR
        vDSP_DFT_Execute(inv, inR, inI, &oR, &oI)
        var y = [Float](repeating: 0, count: win)
        for k in 0..<hop { y[2 * k] = oR[k] / Float(win); y[2 * k + 1] = oI[k] / Float(win) }
        return y
    }

    /// Called by the worker, never by the UI or the device callback.
    func setRecovery(_ resources: RecoveryResources?, discontinuity: Bool = false) {
        if discontinuity {
            // Audio on either side of an overrun is not adjacent. Discard the raw
            // delay and overlap as well as the recurrent and post-processing state.
            let silence = [Float](repeating: 0, count: hop)
            dry = Delay(1 + look, silence)
            previous = silence
            tail = silence
            state = initialState
            preamp.reset()
            polish.reset()
            wasBypassed = false
            resumeHops = 0
            recovery = nil
        }
        if resources == nil || mix == 0 { recovery = nil }
        if let resources, mix > 0, recovery == nil, QuietWords.supports(self) {
            recovery = QuietWords(resources)
        }
    }

    /// Invalid samples poison the whole spectrum and the model's recurrent state.
    /// The sum of a full window must also fit a half-precision spectrum.
    static func checkedFrame(_ input: [Float]) throws -> [Float] {
        guard input.count == hop else { throw FrameError.wrongSampleCount }
        let bound = Float(Float16.greatestFiniteMagnitude) / Float(win)
        if input.allSatisfy({ abs($0) <= bound }) { return input }
        return input.map { abs($0) <= bound ? $0 : 0 }
    }

    /// 480 samples in, 480 out.
    func process(_ input: [Float]) throws -> [Float] {
        let input = try Self.checkedFrame(input)
        let raw = dry.push(input)  // unscaled raw input delayed by (1 + look) hops to match the model's output
        if mix == 0 {
            recovery = nil
            previous = input
            wasBypassed = true
            return raw
        }
        if wasBypassed {  // don't replay stale overlap or recurrent state when cleanup resumes
            state = initialState  // predictions replace arrays, never mutate the zero inputs
            tail = [Float](repeating: 0, count: hop)
            preamp.reset()
            polish.reset()
            // Keep passing aligned dry audio until the fresh model has caught up.
            resumeHops = look + 2
            wasBypassed = false
        }
        let (scaledInput, outGain) = preamp.scaleInput(input)
        var analysis = [Float](repeating: 0, count: win)
        for i in 0..<hop {
            analysis[i] = previous[i] * window[i]
            analysis[hop + i] = scaledInput[i] * window[hop + i]
        }
        previous = scaledInput
        let (re, im) = rfft(analysis)
        spectrum.withUnsafeMutableBufferPointer(ofType: Float.self) { values, _ in
            if c == 1 {  // Studio uses a plain spectrum, so both magnitude powers are exactly 1
                _ = values.update(fromContentsOf: re)
                _ = values[bins...].update(fromContentsOf: im)
            } else {
                for k in 0..<bins {
                    let m = pow(hypot(re[k], im[k]) + 1e-8, c - 1)
                    values[k] = re[k] * m
                    values[bins + k] = im[k] * m
                }
            }
        }
        // Core ML hands its outputs (IOSurface-backed) out autoreleased: drained per frame, or a stream with no run
        // loop draining for it (the app's worker thread, file mode) runs out of IOSurfaces after a few minutes
        let estimate = try autoreleasepool {
            let out = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: state.merging(["x": spectrum]) { $1 }))
            let result = try layout.read(out)
            state = result.state
            return result.estimate
        }
        let y = recovery?.process(re + im, estimate, engine: self) ?? estimate
        var yr = Array(y.prefix(bins)), yi = Array(y.suffix(bins))
        if c != 1 {
            for k in 0..<bins {
                let m = pow(hypot(y[k], y[bins + k]) + 1e-8, 1 / c - 1)
                yr[k] *= m
                yi[k] *= m
                guard yr[k].isFinite, yi[k].isFinite else { throw FrameError.feature("y") }
            }
        }
        let frame = irfft(yr, yi)
        var wet = [Float](repeating: 0, count: hop)
        for i in 0..<hop {
            wet[i] = tail[i] + frame[i] * window[i]
            tail[i] = frame[hop + i] * window[hop + i]
        }
        preamp.restoreOutput(&wet, outGain: outGain)
        polish.process(&wet)
        if resumeHops > 0 {
            resumeHops -= 1
            if resumeHops > 0 { return raw }
            return (0..<hop).map { raw[$0] + (wet[$0] - raw[$0]) * mix * Float($0) / Float(hop) }
        }
        return mix == 1 ? wet : (0..<hop).map { mix * wet[$0] + (1 - mix) * raw[$0] }
    }

    /// Checks the DFT scaling/sign against numpy conventions; everything downstream depends on it.
    func selfTest() {
        let x = (0..<win).map { sin(2 * Float.pi * 5 * Float($0) / Float(win)) + 0.3 }
        let (re, im) = rfft(x)
        assert(abs(im[5] + 480) < 0.01 && abs(re[0] - 288) < 0.01, "rfft scaling/sign wrong: \(re[0]) \(im[5])")
        let back = irfft(re, im)
        assert(zip(back, x).map { abs($0 - $1) }.max()! < 1e-4, "irfft(rfft(x)) != x")
    }
}
