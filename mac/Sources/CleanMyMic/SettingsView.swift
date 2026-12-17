import SwiftUI

/// The Settings window: a sidebar of panes, like System Settings.
struct SettingsView: View {
    @Bindable var controller: Controller
    @State private var pane: Pane? = .cleanup
    private let text = PanelText.current

    private enum Pane: CaseIterable, Identifiable {
        case cleanup, model, about
        var id: Self { self }
        var title: String {
            switch self {
            case .cleanup: PanelText.current("降噪", "Cleanup")
            case .model: PanelText.current("模型", "Model")
            case .about: PanelText.current("关于", "About")
            }
        }
        var icon: String {
            switch self {
            case .cleanup: "slider.horizontal.3"
            case .model: "cpu"
            case .about: "info.circle"
            }
        }
    }

    private var visiblePanes: [Pane] {
        controller.models.count > 1 ? Pane.allCases : [.cleanup, .about]
    }

    var body: some View {
        NavigationSplitView {
            List(visiblePanes, selection: $pane) { Label($0.title, systemImage: $0.icon) }
                .navigationSplitViewColumnWidth(170)
                .toolbar(removing: .sidebarToggle)
        } detail: {
            Form {
                switch pane ?? .cleanup {
                case .cleanup: cleanup
                case .model: model
                case .about: about
                }
            }
            .formStyle(.grouped)
            .navigationTitle((pane ?? .cleanup).title)
        }
        .frame(width: 600, height: 520)
    }

    @ViewBuilder private var cleanup: some View {
        let speakerMode = SpeakerControlMode(controller)
        if speakerMode != .unavailable {
            Section {
                SpeakerControls(controller: controller, inSettings: true)
                    .onDisappear { controller.closeEnrollmentSurface(.settings) }
            }
        }
        Section {
            PanelRouteView(controller: controller)
                .disabled(speakerMode == .enrolling)
        } footer: {
            Text(text("这项设置只影响跟随系统输入的应用，也可以在应用内单独选择 CleanMyMic，菜单中的降噪开关不会切换麦克风",
                      "Applies to apps set to System Default. You can also select CleanMyMic directly in one app. The cleanup switch leaves your input device unchanged"))
        }
        Section {
            Toggle(text("自动选择时优先使用非蓝牙麦克风", "Prefer non-Bluetooth mics in Automatic"),
                   isOn: $controller.avoidBluetoothInput)
                .disabled(speakerMode == .enrolling)
        } footer: {
            Text(text("有助于保持耳机的立体声效果，下次自动选择时生效，仍可在菜单中手动选择蓝牙麦克风",
                      "Helps keep headphone audio in stereo. Only affects the next automatic mic choice. You can still pick a Bluetooth mic in the menu"))
        }
        ordinaryCleanup
            .disabled(!speakerMode.usesOrdinaryControls)
        PanelLoginView()
    }

    @ViewBuilder private var ordinaryCleanup: some View {
        Section {
            LabeledContent(controller.speakerAvailable ? text("普通降噪强度", "Standard cleanup") : text("降噪强度", "Strength")) {
                HStack {
                    Slider(value: $controller.strength, in: 0...1)
                        .labelsHidden()
                        .accessibilityLabel(text("降噪强度", "Cleanup strength"))
                    Text(controller.strength, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 44, alignment: .trailing)
                }
            }
        } footer: {
            Text(text("强度越低，保留的原声越多，设为零时不降噪",
                      "Lower values retain more of your original voice. Zero bypasses cleanup"))
        }
#if RECOVERY
        Section {
            Toggle(text("轻声增强（测试版）", "Keep quiet words audible (beta)"), isOn: $controller.quietWords)
        } footer: {
            if let warning = controller.recoveryWarning {
                Text(text.message(warning)).foregroundStyle(.orange)
            } else {
                Text(text("在本机分析最近几秒的声音，帮助听清轻声说出的词，也可能放大旁人的声音",
                          "Checks the last few seconds of speech on this Mac to help when your voice fades. It can also make nearby voices louder"))
            }
        }
#endif
        Section {
            Toggle(text("人声润色", "Studio polish"), isOn: $controller.studioPolish)
        } footer: {
            Text(text("降噪后微调音色、平衡说话音量并减少低频杂音，始终启用峰值保护",
                      "Adds gentle broadcast EQ, speech-gated leveling and low-rumble filtering after cleanup. Peak protection always stays on"))
        }
        Section {
            Toggle(text("消除扬声器回声", "Cancel speaker echo"), isOn: $controller.echoCancellation)
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(text("减少 Mac 或显示器扬声器传回麦克风的声音，需要系统音频录制权限",
                          "Reduces sound picked up from your Mac or display speakers. Requires System Audio Recording permission"))
                if let warning = controller.echoWarning {
                    Text(text.message(warning)).foregroundStyle(.orange)
                }
            }
        }
    }

    @ViewBuilder private var model: some View {
        Section {
            Picker(text("模型", "Model"), selection: $controller.model) {
                ForEach(controller.models, id: \.self) { Text(modelDisplayName($0)).tag($0) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            .disabled(!SpeakerControlMode(controller).usesOrdinaryControls)
        } footer: {
            Text(text("使用 Core ML 在本机运行，切换模型会短暂重启麦克风",
                      "Runs on this Mac with Core ML. Switching restarts the microphone for a moment"))
        }
    }

    @ViewBuilder private var about: some View {
        Section {
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "–"
            let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "–"
            LabeledContent(text("版本", "Version"), value: "\(PanelText.applicationName) \(version) (\(build))")
            LabeledContent(controller.speakerAvailable ? text("普通降噪模型", "Standard model") : text("模型", "Model"),
                           value: modelDisplayName(controller.model))
            LabeledContent(text("处理方式", "Processing"), value: text("仅在本机处理，无需账号或云端", "On-device, no account or cloud"))
            LabeledContent(text("诊断", "Diagnostics")) {
                Button(text("在访达中显示日志", "Show Log in Finder")) {
                    let url = AppLog.defaultFileURL
                    if FileManager.default.fileExists(atPath: url.path) {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    } else {
                        NSWorkspace.shared.open(AppLog.defaultDirectory)
                    }
                }
            }
            Link(text("在 GitHub 查看 CleanMyMic", "CleanMyMic on GitHub"),
                 destination: URL(string: "https://github.com/thisisvaze/cleanmymic")!)
        }
    }
}
