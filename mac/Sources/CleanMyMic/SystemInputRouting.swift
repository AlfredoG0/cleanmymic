import CoreAudio
import Foundation
import Observation

/// By default, only the user changes the Mac input. An explicit per-headset
/// preference permits one correction after a witnessed disconnect/reconnect.
@Observable
final class SystemInputRouting {
    private let defaults: UserDefaults
    private let availableDevices: () -> [AudioDevice]
    private let currentInput: () -> AudioDeviceID?
    private let selectInput: (AudioDeviceID) throws -> Void
    private var pending: (from: AudioDeviceID, to: AudioDeviceID)?
    private var confirmation: Task<Void, Never>?
    private enum ReconnectPhase {
        case idle, connected, missing, returned(deadline: TimeInterval)
    }
    private var phase = ReconnectPhase.idle
    private(set) var reconnectUID: String?
    private(set) var lastNonBluetoothUID: String?
    private(set) var known = false
    private(set) var enabled = false
    private(set) var error: String?
    var switching: Bool { pending != nil }
    var previousUID: String? { defaults.string(forKey: "restoreInput") }

    init(defaults: UserDefaults = .standard, devices: @escaping () -> [AudioDevice] = audioDevices,
         current: @escaping () -> AudioDeviceID? = { defaultDevice(input: true) },
         select: @escaping (AudioDeviceID) throws -> Void = setDefaultInput) {
        self.defaults = defaults
        availableDevices = devices
        currentInput = current
        selectInput = select
        reconnectUID = defaults.string(forKey: "restoreOnReconnectUID")
        // An old opt-in must never cause a new write on login or wake.
        defaults.removeObject(forKey: "useSystemInput")
        defaults.removeObject(forKey: "restoringTo")
        refresh()
    }

    @discardableResult
    func refresh(snapshot: [AudioDevice]? = nil) -> AudioDeviceID? {
        let all = snapshot ?? availableDevices()
        return refresh(snapshot: all, observedInput: currentInput())
    }

    @discardableResult
    func refresh(snapshot all: [AudioDevice], observedInput: AudioDeviceID?) -> AudioDeviceID? {
        guard let id = observedInput, let current = all.first(where: { $0.id == id && !$0.uid.isEmpty && $0.inputs }) else {
            phase = .idle
            known = false
            enabled = false
            return nil
        }
        known = true
        enabled = current.uid == micUID
        noteDefaultInput(current.uid)
        if let pending {
            if id == pending.from && all.contains(where: { $0.id == pending.to }) { return id }
            self.pending = nil
            confirmation?.cancel()
        }
        if current.isMicrophoneSource && !current.isBluetooth { lastNonBluetoothUID = current.uid }
        if !enabled, current.inputs, previousUID != current.uid {
            defaults.set(current.uid, forKey: "restoreInput")
        }
        return id
    }

    func setReconnect(_ value: Bool, preferred: String, snapshot: [AudioDevice]) {
        phase = .idle
        reconnectUID = value && !preferred.isEmpty ? preferred : nil
        defaults.set(reconnectUID, forKey: "restoreOnReconnectUID")
        observeConnection(preferred: preferred, snapshot: snapshot)
    }

    func resetConnection() { phase = .idle }

    /// Retain evidence of an intervening choice before the 65 ms device-list
    /// debounce. A later snapshot must not erase a manual override.
    func noteDefaultInput(_ uid: String?) {
        guard uid != micUID else { return }
        if let uid, !uid.isEmpty, uid == reconnectUID {
            switch phase {
            case .missing, .returned: return
            case .idle, .connected: break
            }
        }
        phase = .idle
    }

    /// Device IDs can change across pairing events. Never infer eligibility from
    /// a name, an old preference at launch, an arbitrary input change or a timer.
    func observeConnection(preferred: String, snapshot: [AudioDevice],
                           now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard !preferred.isEmpty, preferred == reconnectUID, !switching,
              cleanMicOutput(in: snapshot) != nil, let current = currentInput(),
              let selected = snapshot.first(where: { $0.id == current && $0.inputs }) else {
            phase = .idle
            return
        }
        // A partial HAL snapshot does not establish a disconnect. In particular
        // the device can remain listed while the Bluetooth profile changes.
        let matches = snapshot.filter { $0.uid == preferred }
        guard !snapshot.contains(where: { $0.uid.isEmpty }),
              matches.count <= 1, matches.allSatisfy({ $0.isMicrophoneSource && $0.isBluetooth }) else {
            phase = .idle
            return
        }
        let headset = matches.first
        if selected.uid == micUID {
            switch (phase, headset != nil) {
            case (.missing, true):
                // HAL can report the new device before it moves the default input.
                phase = .returned(deadline: now + 0.75)
            case (.returned(let deadline), true) where now <= deadline:
                break
            case (_, true):
                phase = .connected
            case (.idle, false):
                break
            case (_, false):
                phase = .missing
            }
            return
        }
        let eligible: Bool
        switch phase {
        case .missing: eligible = true
        case .returned(let deadline): eligible = now <= deadline
        case .idle, .connected: eligible = false
        }
        // Consume the edge before a write. Failures do not trigger retries.
        phase = .idle
        guard eligible, let headset, headset.id == current, selected.uid == preferred else { return }
        apply(true, expectedSource: headset)
    }

    func setEnabled(_ value: Bool) {
        phase = .idle
        apply(value, expectedSource: nil)
    }

    private func apply(_ value: Bool, expectedSource: AudioDevice?) {
        guard let id = refresh(), !switching, value != enabled else { return }
        let all = availableDevices()
        guard currentInput() == id, let current = all.first(where: { $0.id == id && $0.inputs && !$0.uid.isEmpty }),
              (current.uid == micUID) != value else { return }
        if let expectedSource {
            guard current.id == expectedSource.id, current.uid == expectedSource.uid,
                  current.isBluetooth, current.isMicrophoneSource,
                  all.filter({ $0.uid == expectedSource.uid }).count == 1,
                  !all.contains(where: { $0.uid.isEmpty }) else { return }
        }
        let target: AudioDeviceID?
        if value {
            target = cleanMicOutput(in: all) == nil ? nil : all.first(where: { $0.uid == micUID })?.id
        } else {
            target = all.first { $0.uid == previousUID && $0.inputs && $0.uid != micUID && $0.uid != cableUID }?.id
                ?? microphoneSource([], in: all)
        }
        guard let target else {
            error = "The requested microphone isn’t available."
            return
        }
        guard currentInput() == id else {
            refresh()
            return
        }
        do {
            try selectInput(target)
            AppLog.shared.info("routing", "Mac input \(id) -> \(target)")
            error = nil
            pending = (id, target)
            refresh()
            guard switching else { return }
            confirmation = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self else { return }
                refresh()
                if switching {
                    pending = nil
                    error = "The Mac’s input did not switch. Check Sound settings."
                }
            }
        } catch {
            self.error = String(describing: error)
        }
    }

    /// Quit and unrecoverable failure stop the producer. Never leave the Mac
    /// listening to a dead cable or override a subsequent manual selection.
    func release(anotherProducer: Bool = false) {
        phase = .idle
        guard !anotherProducer else { return }
        refresh()
        if let pending {
            if !enabled && currentInput() == pending.from { try? selectInput(pending.from) }
            return
        }
        if enabled { setEnabled(false) }
    }
}
