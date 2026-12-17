import SwiftUI

/// A short dictation can finish before the first health poll. Retain a loss
/// warning until another stream starts, without retaining the audio.
struct DeliveryWarning {
    private(set) var dropped = false
    private(set) var delayed = false
    var needsAttention: Bool { dropped || delayed }

    mutating func observe(_ stats: TransportStats) {
        if stats.inputDrops > 0 || stats.outputDrops > 0 { dropped = true }
        if stats.stalled { delayed = true }
    }

    func message(running: Bool, text: PanelText) -> String? {
        if delayed && !dropped {
            return running
                ? text("收音有延迟，读完请稍等再松开", "Audio delay detected. Wait a moment before stopping")
                : text("上次收音有延迟，请核对最后几个字", "Audio was delayed in the last session. Check the last words")
        }
        guard dropped else { return nil }
        return running
            ? text("音频有丢失，可能漏字，请核对这次听写", "Audio dropped. Check this dictation for missing words")
            : text("上次收音有丢失，请核对听写结果", "Audio dropped during the last session. Check your text")
    }
}

/// Audio delivery and the system default are independent. An app can select the virtual mic directly.
enum PanelActivity: Equatable {
    case disconnected, attention, starting, standby
    case waiting(testing: Bool)
    case delivering(testing: Bool, silent: Bool)

    init(disconnected: Bool, attention: Bool, starting: Bool, running: Bool, testing: Bool, signal: SignalState) {
        if disconnected {
            self = .disconnected
        } else if attention {
            self = .attention
        } else if starting {
            self = .starting
        } else if !running {
            self = .standby
        } else {
            switch signal {
            case .idle, .waiting: self = .waiting(testing: testing)
            case .silent: self = .delivering(testing: testing, silent: true)
            case .flowing: self = .delivering(testing: testing, silent: false)
            }
        }
    }

    func title(_ text: PanelText) -> String {
        switch self {
        case .disconnected: text("所选麦克风已断开", "Selected mic disconnected")
        case .attention: text("需要处理", "Needs attention")
        case .starting: text("正在启动…", "Starting…")
        case .standby: text("待命 · 暂无应用使用", "Ready · No app using this mic")
        case .waiting(false): text("应用已接入 · 等待音频", "App connected · Waiting for audio")
        case .waiting(true): text("耳机试听 · 等待音频", "Mic check · Waiting for audio")
        case .delivering(false, true): text("传输中 · 当前安静", "Streaming · Quiet")
        case .delivering(false, false): text("传输中 · 有声音", "Streaming · Signal detected")
        case .delivering(true, true): text("耳机试听 · 当前安静", "Mic check · Quiet")
        case .delivering(true, false): text("耳机试听 · 有声音", "Mic check · Signal detected")
        }
    }

    var icon: String {
        switch self {
        case .disconnected: "mic.slash"
        case .attention: "exclamationmark.triangle"
        case .starting, .waiting: "hourglass"
        case .standby: "pause.circle"
        case .delivering(true, _): "headphones"
        case .delivering(false, true): "speaker"
        case .delivering(false, false): "waveform"
        }
    }
}

enum PanelRoute: Equatable {
    case switching, unknown, selected, unselected

    init(known: Bool, enabled: Bool, switching: Bool) {
        if switching {
            self = .switching
        } else if !known {
            self = .unknown
        } else {
            self = enabled ? .selected : .unselected
        }
    }

    func title(_ text: PanelText) -> String {
        switch self {
        case .switching: text("正在切换 Mac 输入…", "Switching Mac input…")
        case .unknown: text("Mac 默认输入未知", "Mac input unknown")
        case .selected: text("已设为 Mac 默认输入", "Mac default input")
        case .unselected: text("未设为 Mac 默认输入", "Not the Mac default input")
        }
    }

    func canChange(blocked: Bool) -> Bool {
        // A broken producer must never prevent a return to a working physical input.
        self == .selected || (self == .unselected && !blocked)
    }
}

struct PanelRouteView: View {
    let controller: Controller
    private let text = PanelText.current

    var body: some View {
        let routing = controller.systemRouting
        let route = PanelRoute(known: routing.known, enabled: routing.enabled, switching: routing.switching)
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(route.title(text))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                switch route {
                case .unknown:
                    Button(text("刷新", "Refresh")) { controller.refresh() }
                case .switching:
                    ProgressView().controlSize(.small)
                case .selected, .unselected:
                    let selected = route == .selected
                    Button(selected ? text("还原输入", "Restore input") : text("设为默认", "Set as default")) {
                        routing.setEnabled(!selected)
                    }
                    .disabled(controller.producerConflict || !route.canChange(blocked: controller.needsAttention || controller.inputUnavailable || controller.status == "Starting…"))
                    .help(selected
                          ? text("切回上次的输入设备，若不可用则选择其他麦克风", "Return to the previous Mac input or an available microphone")
                          : text("让跟随系统默认输入的应用使用 CleanMyMic", "Use CleanMyMic in apps set to System Default"))
                }
            }
            .controlSize(.small)
            if !controller.inputUID.isEmpty && (routing.reconnectUID == controller.inputUID ||
                controller.microphones.contains(where: { $0.uid == controller.inputUID && $0.isBluetooth })) {
                Toggle(text("耳机重连时恢复 CleanMyMic", "Restore CleanMyMic on reconnect"),
                       isOn: Binding(get: { routing.reconnectUID == controller.inputUID }, set: { desired in
                           routing.setReconnect(desired, preferred: controller.inputUID, snapshot: controller.devices)
                       }))
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .disabled(controller.producerConflict || routing.switching)
                    .help(text("仅限断开前已设为默认，重连瞬间改回这副耳机原声时，只恢复一次",
                               "Only if CleanMyMic was the default before this headset disconnected. Restore once if the headset takes over on reconnect"))
            }
            if let error = routing.error {
                Text(text.message(error)).font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
