import SwiftUI

/// The ordinary cleanup preferences stay intact while the speaker model has the microphone.
enum SpeakerControlMode: Equatable {
    case unavailable, ordinary, enrolling, enabled

    init(available: Bool, enrolling: Bool, enabled: Bool) {
        if !available {
            self = .unavailable
        } else if enrolling {
            self = .enrolling
        } else {
            self = enabled ? .enabled : .ordinary
        }
    }

    init(_ controller: Controller) {
        self.init(available: controller.speakerAvailable, enrolling: controller.isEnrollingSpeaker,
                  enabled: controller.speakerEnabled)
    }

    var usesOrdinaryControls: Bool { self == .unavailable || self == .ordinary }
}

struct SpeakerCue {
    let instruction: String
    let sample: String?
    let recording: Bool

    init?(_ stage: SpeakerStage, text: PanelText) {
        let phrase = text("现在我在测试语音输入，请只听我的声音",
                          "I'm testing voice input. Please listen only to my voice")
        switch stage {
        case .countdown(let seconds):
            instruction = text("\(seconds) 秒后开口", "Start speaking in \(seconds) s")
            sample = phrase
            recording = false
        case .recording(let seconds):
            instruction = text("现在请读 · 还剩 \(seconds) 秒", "Speak now · \(seconds) s left")
            sample = phrase
            recording = true
        case .preparing:
            instruction = text("录入结束，正在处理…", "Recording complete · Preparing…")
            sample = nil
            recording = false
        case .empty, .failed, .ready:
            return nil
        }
    }
}

enum EnrollmentSurface {
    case menu, settings
}

struct SpeakerControls: View {
    @Bindable var controller: Controller
    var inSettings = false
    private let text = PanelText.current

    private var title: String { text("只听我说（实验）", "My voice only (beta)") }
    private var enrollmentFailure: String? {
        guard case .failed = controller.speakerStage else { return nil }
        return controller.speakerFailure ?? text("未能录入，请在安静处重试", "Setup failed. Try again in a quiet place")
    }
    private var limitations: String {
        text("按下听写键后等约 1 秒开口，读完等半秒再松开，仍可能漏词或混入旁人声音",
             "Wait about 1 second before speaking and half a second before stopping. Words may be missed or other voices may get through")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let cue = SpeakerCue(controller.speakerStage, text: text) {
                progress(cue)
            } else if case .ready = controller.speakerStage {
                ready
            } else {
                enrollment
            }
            if inSettings && !controller.isEnrollingSpeaker {
                note(text("用你录入的声音作参考，尽量压低旁人的说话声",
                          "Uses your voice as a reference to reduce other voices"))
                note(text("启用后会暂停普通降噪和耳机试听，关闭后恢复原设置，清除后需重新录入",
                          "Replaces standard cleanup and pauses mic check. Turn it off to restore your settings. Clearing removes your voice sample"))
                note(text("录入资料仅保留在内存中，不写入磁盘，不上传，退出应用后清空",
                          "Enrollment stays in memory. Nothing is saved to disk or uploaded. Quitting clears the sample"))
                note(limitations)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var enrollment: some View {
        let failure = enrollmentFailure
        let canEnroll = controller.canEnrollSpeaker
        HStack {
            Text(title).fontWeight(.medium)
            Spacer(minLength: 4)
            Button(failure == nil ? text("录入 3 秒", "Record 3 s") : text("重新录入", "Try again")) {
                guard controller.canEnrollSpeaker && !controller.isEnrollingSpeaker else { return }
                controller.enrollSpeaker(from: inSettings ? .settings : .menu)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("speaker-enrollment")
            .controlSize(.regular)
            .disabled(!canEnroll)
        }
        if let failure {
            Text(failure).font(.caption).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        if canEnroll {
            note(inSettings
                 ? text("保持设置页打开，倒计时后在安静处独自朗读，录好后自动启用",
                        "Keep Settings open and speak alone after the countdown. Turns on when ready")
                 : text("请保持菜单打开，独自朗读，录好后自动启用",
                        "Keep this menu open and speak alone. Turns on when ready"))
            if !inSettings {
                note(text("仅存内存，不上传，退出应用后清空",
                          "Memory only · No uploads · Cleared on quit"))
                note(limitations)
            }
        } else if controller.needsAttention || controller.inputUnavailable {
            if inSettings { note(text.message(controller.status)) }
        } else {
            note(text("请结束听写或试听，待命时再录入", "Stop dictation or mic check and wait for Ready"))
        }
    }

    @ViewBuilder private var ready: some View {
        HStack {
            Toggle(title, isOn: $controller.speakerEnabled)
                .toggleStyle(.switch)
                .controlSize(.small)
            Spacer(minLength: 4)
            Button(text("清除", "Clear")) { controller.clearSpeaker() }
                .controlSize(.small)
                .help(text("关闭此模式并清除录入的声音资料", "Turn off this mode and clear your voice sample"))
        }
        if !inSettings {
            note(controller.speakerEnabled
                 ? text("已录入 · 普通降噪和试听已暂停", "Voice ready · Standard cleanup and mic check paused")
                 : text("已录入 · 仅保留至退出应用", "Voice ready · Cleared on quit"))
            if controller.speakerEnabled { note(limitations) }
        }
    }

    @ViewBuilder private func progress(_ cue: SpeakerCue) -> some View {
        HStack {
            Label(cue.instruction, systemImage: cue.recording ? "record.circle" : "hourglass")
                .monospacedDigit()
                .fontWeight(.medium)
                .foregroundStyle(cue.recording ? Color.red : .primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(text("取消", "Cancel")) { controller.clearSpeaker() }
                .controlSize(.small)
        }
        if let sample = cue.sample {
            Text(sample).fixedSize(horizontal: false, vertical: true)
        }
        note(controller.enrollmentSurface == .settings
             ? text("离开设置页会取消录入", "Leaving Settings cancels setup")
             : text("关闭菜单会取消录入", "Closing the menu cancels setup"))
    }

    private func note(_ message: String) -> some View {
        Text(message).font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
