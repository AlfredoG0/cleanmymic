import ServiceManagement
import SwiftUI

/// Keep registration and approval separate. Opening Settings must never register the app.
struct PanelLogin {
    private(set) var status: SMAppService.Status = .notFound
    private(set) var error: String?

    mutating func refresh(_ current: SMAppService.Status) {
        if current != status { error = nil }
        status = current
    }

    mutating func setEnabled(_ enabled: Bool, read: () -> SMAppService.Status,
                             register: () throws -> Void, unregister: () throws -> Void) {
        refresh(read())
        let canRemove = status == .enabled || status == .requiresApproval
        guard enabled ? status == .notRegistered : canRemove else { return }
        error = nil
        do {
            if enabled {
                try register()
            } else {
                try unregister()
            }
        } catch {
            self.error = error.localizedDescription
        }
        status = read()
        if status == (enabled ? .enabled : .notRegistered) || (enabled && status == .requiresApproval) {
            error = nil
        } else if error == nil {
            error = PanelText.current("未能确认登录项变更，请检查系统设置", "Change unconfirmed. Check Login Items in System Settings")
        }
    }
}

struct PanelLoginView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var login = PanelLogin()
    private let text = PanelText.current

    var body: some View {
        Section {
            Toggle(text("登录时启动 \(PanelText.applicationName)", "Open \(PanelText.applicationName) at login"),
                   isOn: Binding(get: { login.status == .enabled }, set: update))
                .disabled(login.status != .enabled && login.status != .notRegistered)
            if login.status == .requiresApproval {
                HStack {
                    Button(text("打开系统登录项设置", "Open Login Items")) {
                        SMAppService.openSystemSettingsLoginItems()
                    }
                    Button(text("移除登录项", "Remove Login Item")) { update(false) }
                }
            }
        } footer: {
            if let error = login.error {
                Text(error).foregroundStyle(.orange)
            } else if login.status == .requiresApproval {
                Text(text("登录项尚未获准，请在系统设置中允许启动", "Allow \(PanelText.applicationName) in Login Items to enable it"))
            } else if login.status == .notFound {
                Text(text("暂时无法设置登录时启动，仍可手动打开应用",
                          "Login item unavailable. You can still open the app manually"))
            }
        }
        .onAppear { login.refresh(SMAppService.mainApp.status) }
        .onChange(of: scenePhase) {
            if scenePhase == .active { login.refresh(SMAppService.mainApp.status) }
        }
    }

    private func update(_ enabled: Bool) {
        let service = SMAppService.mainApp
        login.setEnabled(enabled, read: { service.status }, register: { try service.register() },
                         unregister: { try service.unregister() })
    }
}
