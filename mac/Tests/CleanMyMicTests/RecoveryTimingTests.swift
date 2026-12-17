import Testing
@testable import CleanMyMic

@Test func comparisonDeadlineNeverRetriesALateResultOrKeepsAnOlderMatch() {
    var deadline = ComparisonDeadline()
    let missing = [Float](repeating: 0, count: 14)
    let first = [Float](repeating: 0.1, count: 14)
    let late = [Float](repeating: 0.2, count: 14)
    let next = [Float](repeating: 0.3, count: 14)
    var lookups: [Int] = []

    for frame in 0..<130 {
        deadline.advance(frame: frame) { end in
            lookups.append(frame)
            switch end {
            case 80: return first
            case 95: return frame >= 100 ? late : nil
            case 110: return next
            default: return nil
            }
        }
        switch frame {
        case 85..<100: #expect(deadline.scores == first)
        case 115..<130: #expect(deadline.scores == next)
        default: #expect(deadline.scores == missing)
        }
    }
    #expect(lookups == [84, 99, 114, 129])
}

@Test func comparisonHasFiveHopsFromSubmissionAndRejectsMalformedScores() {
    var deadline = ComparisonDeadline()
    let valid = [Float](repeating: 1, count: 14)
    let missing = [Float](repeating: 0, count: 14)
    var submissions: [Int: Int] = [:]
    for frame in 0...115 {
        if ComparisonDeadline.isWindowEnd(frame + 1) {
            submissions[frame + 1] = frame
        }
        deadline.advance(frame: frame) { end in
            #expect(submissions[end] == frame - 5)
            switch end {
            case 80: return valid
            case 95: return Array(valid.dropLast())
            default: return [Float](repeating: .nan, count: 14)
            }
        }
        if frame == 85 { #expect(deadline.scores == valid) }
        if frame >= 100 { #expect(deadline.scores == missing) }
    }
    #expect(submissions == [80: 79, 95: 94, 110: 109])
}
