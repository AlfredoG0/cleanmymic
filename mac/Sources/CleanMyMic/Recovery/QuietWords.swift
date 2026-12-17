import CoreML

/// A comparison spans the 80 hops ending at `end` (exclusive). Sample the matcher
/// exactly once, five 10 ms hops after submission. Publish only on the following
/// controller tick so the policy never mixes new scores with an old decision.
nonisolated struct ComparisonDeadline {
    private static let missing = [Float](repeating: 0, count: 14)
    private static let delay = 5
    private var pending = Self.missing
    private(set) var scores = Self.missing

    static func isWindowEnd(_ end: Int) -> Bool {
        end >= 80 && (end - 80).isMultiple(of: 15)
    }

    mutating func advance(frame: Int, result: (Int) -> [Float]?) {
        let end = frame + 1 - Self.delay
        if Self.isWindowEnd(end) {
            if let match = result(end), match.count == Self.missing.count, match.allSatisfy(\.isFinite) {
                pending = match
            } else {
                pending = Self.missing
            }
        } else if Self.isWindowEnd(end - 1) {
            scores = pending
            pending = Self.missing
        }
    }
}

/// One continuous stretch of cleaned speech. The comparison sees at most the
/// last 800 ms of input. It never delays the outgoing audio for a result.
nonisolated final class QuietWords {
    private let resources: RecoveryResources
    private var controller, verifier: Recurrent
    private var policy: RecoveryPolicy
    private let matcher = Matcher()
    private var t = 0
    private var input = Delay(2, [Float](repeating: 0, count: 2 * bins))
    private var acoustic = Acoustics()
    private var mic = OverlapAdd(), base = OverlapAdd(), relaxed = OverlapAdd()
    private var window = [AudioSlice]()
    private var bands = [Float](), decision = [Float]()
    private var comparison = ComparisonDeadline()

    static func supports(_ engine: Enhancer) -> Bool {
        let s = engine.state
        return engine.look == 2 && engine.c == 1 && s["g_erb"]?.count == 32
            && s["g_bb"]?.count == 1 && s["w_res"]?.count == 1 && s["g_bin"] != nil
            && (s["h_enc_d"]?.count ?? 0) + (s["h_enc_g"]?.count ?? 0) == 512
            && s["h_enc_d"] != nil && s["h_enc_g"] != nil
    }

    init(_ resources: RecoveryResources) {
        self.resources = resources
        controller = resources.weights.controller
        verifier = resources.weights.verifier
        policy = RecoveryPolicy(edges: resources.weights.edges)
        window.reserveCapacity(80)
    }

    func process(_ x: [Float], _ y: [Float], engine: Enhancer) -> [Float] {
        defer { t += 1 }
        let weights = resources.weights
        let f = Spectra(x: input.push(x), y: y, state: engine.state, erb: weights.erb)
        if window.count == 80 { window.removeFirst() }
        window.append(AudioSlice(mic: mic.synth(f.mic, engine: engine),
                                 accepted: base.synth(f.accepted, engine: engine),
                                 relaxed: relaxed.synth(f.relaxed, engine: engine)))
        if ComparisonDeadline.isWindowEnd(t + 1) {
            matcher.submit(window, end: t + 1, resources: resources)
        }
        comparison.advance(frame: t, result: matcher.result)
        let scores = comparison.scores
        if let features = acoustic.update(f, edges: weights.edges, engine: engine, tick: t.isMultiple(of: 5)) {
            bands = controller.predict(features + scores.prefix(6))
            decision = verifier.predict(Array(features.prefix(119)) + bands + scores)
        }
        return policy.apply(f, bands, scores, decision, t)
    }
}
