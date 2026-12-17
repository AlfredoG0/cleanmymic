import Foundation

/// The standalone app bundle has no strings catalog. Respect the user's UI language, not the region.
nonisolated struct PanelText {
    static let current = PanelText(language: Locale.preferredLanguages.first ?? "en")
    static let applicationName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
        ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String
        ?? "CleanMyMic"
    private let chinese: Bool

    init(language: String) {
        chinese = Locale(identifier: language).language.languageCode == "zh"
    }

    func callAsFunction(_ chineseText: String, _ englishText: String) -> String {
        chinese ? chineseText : englishText
    }

    /// Localize known diagnostics without discarding unexpected errors or their numeric codes.
    func message(_ original: String) -> String {
        if original == "Microphone access required." || original == "Allow the mic: System Settings > Privacy & Security > Microphone" {
            return self("请在系统设置 → 隐私与安全性 → 麦克风中允许 \(Self.applicationName) 访问",
                        "Allow \(Self.applicationName) in System Settings → Privacy & Security → Microphone")
        }
        guard chinese else { return original }
        switch original {
        case "No headphones found": return "未找到耳机"
        case "Connect headphones: speakers would echo": return "请先连接耳机，避免扬声器产生回声"
        case "Unavailable while an app uses CleanMyMic": return "应用正在使用 CleanMyMic，暂时无法试听"
        case "your headphones": return "耳机"
        case "Your chosen microphone": return "所选麦克风"
        case "No microphone found", "No microphone found.": return "未找到可用麦克风"
        case "Mac lid closed. Open it or choose an external mic.": return "请打开 Mac 屏幕或选择外接麦克风"
        case "Selected microphone disconnected. Reconnect it or choose another mic.":
            return "所选麦克风已断开，请重新连接或选择其他麦克风"
        case "Install the CleanMyMic virtual microphone to use it in calls.": return "请先安装 CleanMyMic 虚拟麦克风"
        case "Audio is stuck. Quit and reopen CleanMyMic.": return "音频无响应，请退出并重新打开 \(Self.applicationName)"
        case "CleanMyMic lost its microphone or output.": return "麦克风或输出设备已断开"
        case "Audio stopped reaching the selected output.": return "音频未送达所选输出设备"
        case "The requested microphone isn’t available.": return "目标麦克风不可用"
        case "The Mac’s input did not switch. Check Sound settings.",
             "Could not change the Mac’s input. Check Sound settings.": return "未能切换 Mac 输入，请检查系统声音设置"
        case "that mic gives no audio": return "麦克风未提供音频"
        case "Unsupported audio format. Choose a different device.": return "不支持当前音频格式，请更换设备"
        case "Audio device changed. Check the selected microphone.": return "音频设备已变更，请检查所选麦克风"
        case "Sample rate conversion failed.": return "采样率转换失败"
        case "Voice processing stopped. Check the selected model.": return "语音处理已停止，请检查所选模型"
        case "Audio device returned an unexpected buffer.": return "音频设备返回了异常数据"
        case "Quiet word recovery is unavailable. You can still use standard cleanup.":
            return "轻声增强不可用，仍可使用常规降噪"
        case "Couldn’t start speaker echo capture. Check System Audio Recording in System Settings.":
            return "无法采集扬声器声音，请检查系统音频录制权限"
        default:
            if original.hasPrefix("the "), original.hasSuffix(" model is missing from the app") {
                return "应用缺少模型 " + original.dropFirst(4).dropLast(" model is missing from the app".count)
            }
            return original
                .replacingOccurrences(of: "can't use that device (Core Audio error ", with: "设备不可用 (Core Audio 错误 ")
                .replacingOccurrences(of: "Unable to monitor microphone use (Core Audio error ", with: "无法监测麦克风使用情况 (Core Audio 错误 ")
        }
    }
}
