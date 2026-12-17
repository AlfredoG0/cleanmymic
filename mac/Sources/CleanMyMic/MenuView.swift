import SwiftUI

/// Compact native menu bar panel. The switch is a preference, not evidence of a live signal.
struct MenuView: View {
    @Bindable var controller: Controller
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss
    private let text = PanelText.current

    var body: some View {
        let speakerMode = SpeakerControlMode(controller)
        VStack(alignment: .leading, spacing: 0) {
            ViewThatFits(in: .vertical) {
                controls(for: speakerMode).fixedSize(horizontal: false, vertical: true)
                ScrollView { controls(for: speakerMode) }
            }
            .frame(maxHeight: 440)
            Divider()
            VStack(spacing: 0) {
                MenuRow(text("设置…", "Settings…")) {
                    dismiss()
                    openWindow(id: "settings")
                    NSApp.activate()  // a menu bar app's window opens behind others otherwise
                }
                .keyboardShortcut(",")
                .disabled(speakerMode == .enrolling)
                MenuRow(text("退出", "Quit")) { controller.quit() }
                    .keyboardShortcut("q")
            }
            .padding(5)
        }
        .font(.callout)
        .frame(width: 298)
        .onAppear {
            controller.refresh()
            controller.panelVisible = true
        }
        .onDisappear {
            if controller.isEnrollingSpeaker { controller.clearSpeaker() }
            controller.panelVisible = false
            controller.testing = false  // never leave headphone monitoring running unseen
        }
    }

    /// Keep Settings and Quit reachable even with long localized diagnostics.
    private func controls(for speakerMode: SpeakerControlMode) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(PanelText.applicationName).font(.headline)
                    Spacer()
                    Toggle(text("降噪", "Cleanup"),
                           isOn: speakerMode.usesOrdinaryControls ? $controller.noiseRemoval : .constant(false))
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .disabled(!speakerMode.usesOrdinaryControls)
                        .help(speakerMode.usesOrdinaryControls
                              ? text("关闭后仍通过同一麦克风传输原声", "Off passes your original voice through the same mic")
                              : text("只听我说已暂停普通降噪", "Voice setup and filtering pause standard cleanup"))
                }
                if speakerMode != .enrolling || controller.needsAttention || controller.preferredMissing {
                    PanelActivityView(controller: controller)
                }
                if speakerMode.usesOrdinaryControls {
                    if !controller.noiseRemoval {
                        Text(text("原声模式 · 降噪已关闭", "Original audio · Cleanup off"))
                            .font(.caption).foregroundStyle(.secondary)
                    } else if controller.strength <= 0 {
                        Text(text("降噪强度为零，当前为原声模式", "Strength is zero · Original audio"))
                            .font(.caption).foregroundStyle(.orange)
                    }
                    if controller.recordingUnavailable {
                        Label(text("本地录音失败，听写仍可用", "Take recording failed. Dictation can continue"),
                              systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                    } else if controller.saveTakesDir != nil {
                        Label(text("已开启本地录音", "Local take recording enabled"), systemImage: "record.circle")
                            .font(.caption).foregroundStyle(.red)
                    }
                }
            }
            .padding(12)

            Divider()
            VStack(alignment: .leading, spacing: 7) {
                PanelRouteView(controller: controller)
                    .disabled(speakerMode == .enrolling)
                if speakerMode != .enrolling && controller.status == "Ready"
                    && controller.systemRouting.known && !controller.systemRouting.switching {
                    Text(controller.systemRouting.enabled
                         ? text("在应用中选择系统默认输入或 CleanMyMic",
                                "Choose System Default or CleanMyMic in your app")
                         : text("跟随系统的应用不会使用 CleanMyMic，也可在应用中单独选择它",
                                "Apps set to System Default use another mic. You can also select CleanMyMic in one app"))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 9)

            Divider()
            microphone
                .disabled(speakerMode == .enrolling)
                .padding(.horizontal, 12).padding(.vertical, 9)

            if speakerMode != .unavailable {
                Divider()
                SpeakerControls(controller: controller)
                    .padding(.horizontal, 12).padding(.vertical, 9)
            }

            if controller.noiseRemoval && speakerMode.usesOrdinaryControls {
                Divider()
                MicCheckView(controller: controller)
                    .padding(.horizontal, 12).padding(.vertical, 9)
            }
        }
    }

    private var microphone: some View {
        VStack(alignment: .leading, spacing: 5) {
            Picker(text("麦克风", "Mic"), selection: $controller.inputUID) {
                Text(text("自动选择", "Automatic")).tag("")
                if controller.preferredMissing {
                    let name = text.message(controller.preferredName)
                    Text(text("\(name)（已断开）", "\(name) (offline)")).tag(controller.inputUID)
                }
                ForEach(controller.microphones) { Text($0.name).tag($0.uid) }
            }
            .controlSize(.small)
            .help(text("选择为 CleanMyMic 提供声音的麦克风", "Choose the physical mic feeding CleanMyMic"))
            if !controller.inputUnavailable && (controller.isRunning || controller.status == "Ready") {
                let name = controller.microphoneName
                let label = microphoneLabel
                let fallback = controller.usingFallback
                Text("\(label)  \(name)")
                    .font(.caption)
                    .foregroundStyle(fallback ? Color.orange : .secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .help(name)
                if fallback {
                    Text(text("当前来源与所选麦克风不同", "The source differs from your selection"))
                        .font(.caption).foregroundStyle(.orange)
                }
            }
        }
    }

    private var microphoneLabel: String {
        if case .recording = controller.speakerStage { return text("录入来源", "Recording mic") }
        return controller.isRunning ? text("实际来源", "Active mic") : text("待用来源", "Next mic")
    }
}

/// Keep signal changes local so the meter doesn't re-query device and headphone properties.
private struct PanelActivityView: View {
    let controller: Controller
    private let text = PanelText.current

    var body: some View {
        let activity = PanelActivity(disconnected: controller.preferredMissing, attention: controller.needsAttention,
                                     starting: controller.status == "Starting…", running: controller.isRunning,
                                     testing: controller.testing, signal: controller.signalState)
        Label(activity.title(text), systemImage: activity.icon)
            .foregroundStyle(activity == .disconnected || activity == .attention ? Color.orange : .primary)
            .fixedSize(horizontal: false, vertical: true)
        if controller.needsAttention {
            let disconnected = "Selected microphone disconnected. Reconnect it or choose another mic."
            Text(activity == .disconnected && controller.status == disconnected
                 ? text("请重新连接或选择其他麦克风", "Reconnect it or choose another microphone")
                 : text.message(controller.status))
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        } else if let message = controller.deliveryWarning.message(running: controller.isRunning, text: text) {
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct MicCheckView: View {
    @Bindable var controller: Controller
    private let text = PanelText.current

    var body: some View {
        let blocked = controller.inputUnavailable || controller.needsAttention || controller.status == "Starting…"
        let blocker = blocked || controller.testing ? nil : controller.testBlocker
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(text("耳机试听", "Mic check"))
                Spacer()
                Toggle(text("耳机试听", "Mic check"), isOn: $controller.testing)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(!controller.testing && (blocked || blocker != nil))
                    .help(text("在耳机中对比原声和降噪效果", "Compare original and cleaned audio in headphones"))
            }
            if controller.testing && !blocked {
                Picker(text("试听模式", "Compare"), selection: $controller.testCleaned) {
                    Text(text("原声", "Original")).tag(false)
                    Text(text("降噪", "Cleaned")).tag(true)
                }
                .pickerStyle(.segmented)
                .controlSize(.small)
                .labelsHidden()
            }
            if let blocker {
                Text(text.message(blocker))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !blocked {
                let output = text.message(controller.headphoneName)
                Text(text("试听输出  \(output)", "Mic check output  \(output)"))
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle)
                    .help(output)
            }
        }
    }
}

/// A full-width menu item with the system's hover highlight.
private struct MenuRow: View {
    let title: String
    let action: () -> Void
    @State private var hovered = false

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(.fill.tertiary.opacity(hovered ? 1 : 0), in: .rect(cornerRadius: 5))
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}
