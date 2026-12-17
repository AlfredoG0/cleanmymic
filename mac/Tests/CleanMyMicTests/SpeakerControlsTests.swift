import Testing
@testable import CleanMyMic

@MainActor struct SpeakerControlsTests {
    private let chinese = PanelText(language: "zh-Hans-CN")
    private let english = PanelText(language: "en-US")

    @Test func onlyAnAvailableSpeakerModeCanReplaceOrdinaryControls() {
        for enrolling in [false, true] {
            for enabled in [false, true] {
                let unavailable = SpeakerControlMode(available: false, enrolling: enrolling, enabled: enabled)
                #expect(unavailable == .unavailable)
                #expect(unavailable.usesOrdinaryControls)
                let mode = SpeakerControlMode(available: true, enrolling: enrolling, enabled: enabled)
                #expect(mode.usesOrdinaryControls == (!enrolling && !enabled))
                #expect((mode == .enrolling) == enrolling)
                #expect((mode == .enabled) == (enabled && !enrolling))
            }
        }
    }

    @Test func cueSeparatesCountdownFromRecordingAndKeepsThePhraseVisible() throws {
        let phrase = "现在我在测试语音输入，请只听我的声音"
        for seconds in [2, 1] {
            let cue = try #require(SpeakerCue(.countdown(seconds), text: chinese))
            #expect(!cue.recording && cue.sample == phrase)
            #expect(cue.instruction == "\(seconds) 秒后开口")
        }
        for seconds in [3, 2, 1] {
            let cue = try #require(SpeakerCue(.recording(seconds), text: chinese))
            let translated = try #require(SpeakerCue(.recording(seconds), text: english))
            #expect(cue.recording && cue.sample == phrase)
            #expect(cue.instruction.contains("还剩 \(seconds) 秒"))
            #expect(translated.instruction.contains("\(seconds) s left"))
            #expect(translated.sample?.contains("voice") == true)
        }
    }

    @Test func preparationAndInactiveStagesNeverAskForMoreAudio() throws {
        for text in [chinese, english] {
            let cue = try #require(SpeakerCue(.preparing, text: text))
            #expect(!cue.recording && cue.sample == nil)
            for stage in [SpeakerStage.empty, .failed, .ready] {
                #expect(SpeakerCue(stage, text: text) == nil)
            }
        }
    }
}
