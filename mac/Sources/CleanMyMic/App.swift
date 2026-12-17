// CleanMyMic stays ready in the menu bar, capturing only while another app opens its virtual microphone.
import AVFoundation
import CoreAudio
import SwiftUI

@main
struct CleanMyMicApp: App {
    @State private var controller: Controller

    init() {
        let args = CommandLine.arguments
        // Launch via LaunchServices to check the installed app's own consent before
        // replacing a working copy. No prompt, audio stream, settings or route change.
        if args.count == 2, args[1] == "--microphone-status" {
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: print("authorized")
            case .notDetermined: print("notDetermined")
            case .denied: print("denied")
            case .restricted: print("restricted")
            @unknown default: print("unknown")
            }
            exit(0)
        }
        if args.count == 4, args[1] == "--check" { check(mic: args[2], output: args[3]) }
        _controller = State(initialValue: Controller())
    }

    var body: some Scene {
        MenuBarExtra {
            MenuView(controller: controller)
        } label: {
            Image(systemName: controller.menuBarSymbol)
                .accessibilityLabel("CleanMyMic")
        }
        .menuBarExtraStyle(.window)

        Window("CleanMyMic Settings", id: "settings") {
            SettingsView(controller: controller)
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(CommandLine.arguments.contains("--settings") ? .presented : .suppressed)
    }
}

nonisolated func normalizedStrength(_ value: Double) -> Double {
    value.isFinite ? min(1, max(0, value)) : 1
}

private nonisolated let studioModel = "CleanMyMicStudio"
private nonisolated let defaultModel = "Hold-10k"

/// The models the app bundles, by resource name.
nonisolated func bundledModels(_ bundle: Bundle = .main) -> [String] {
    (bundle.urls(forResourcesWithExtension: "mlmodelc", subdirectory: nil) ?? [])
        .map { $0.deletingPathExtension().lastPathComponent }.sorted()
}

nonisolated func preferredDefaultModel(in models: [String]) -> String {
    if models.contains(studioModel) { return studioModel }
    if models.contains(defaultModel) { return defaultModel }
    return models.first ?? studioModel
}

nonisolated func modelDisplayName(_ resource: String) -> String {
    switch resource {
    case studioModel: "CleanMyMic Studio"
    case defaultModel: "CleanMyMic Base"
    default: resource
    }
}

@Observable
final class Controller {
    private let speakerDirectory = Bundle.main.resourceURL?.appendingPathComponent("VoxLock", isDirectory: true)
    private(set) var speakerStage: SpeakerStage = .empty
    private(set) var speakerFailure: String?
    private var speakerProfile: SpeakerProfile?
    private var enrollmentTask: Task<Void, Never>?
    private var enrollmentID = 0
    private(set) var enrollmentSurface: EnrollmentSurface?
    private var enrollmentInterlock = EnrollmentInterlock()
    private var retiringEnrollment: Task<Void, Never>?
    private var useSpeaker = false

    var speakerAvailable: Bool {
        isEnrollingSpeaker || speakerProfile != nil || (speakerDirectory.map(TargetSpeaker.isAvailable(in:)) ?? false)
    }
    var isEnrollingSpeaker: Bool { speakerStage.busy }
    var canEnrollSpeaker: Bool {
        speakerAvailable && speakerProfile == nil && !isEnrollingSpeaker &&
            !producerConflict && !consumerActive && !testing && status == "Ready" &&
            cleaning != nil && observedMic != nil && !preferredMissing
    }
    var speakerEnabled: Bool {
        get { useSpeaker }
        set {
            guard useSpeaker != newValue, !newValue || speakerProfile != nil else { return }
            useSpeaker = newValue
            if testing { testing = false } else { restart() }
        }
    }

    func clearSpeaker() {
        if isEnrollingSpeaker {
            enrollmentInterlock.cancel(now: ProcessInfo.processInfo.systemUptime,
                                       readerDetected: consumerActive || observedMic.map { (try? otherAppIsRecording(from: $0)) != false } == true)
            retiringEnrollment = enrollmentTask
        }
        enrollmentID += 1
        enrollmentSurface = nil
        enrollmentTask?.cancel()
        enrollmentTask = nil
        speakerFailure = nil
        speakerStage = .empty
        speakerProfile = nil
        speakerEnabled = false
    }

    @concurrent
    private nonisolated static func prepareSpeaker(_ directory: URL, reference: [Float]) async throws -> SpeakerProfile {
        try Task.checkCancellation()
        return try SpeakerProfile(directory: directory, reference: reference)
    }

    func closeEnrollmentSurface(_ surface: EnrollmentSurface) {
        if isEnrollingSpeaker && surface == enrollmentSurface { clearSpeaker() }
    }

    func enrollSpeaker(from surface: EnrollmentSurface) {
        guard canEnrollSpeaker, let device = cleaning, let publicMic = observedMic, let directory = speakerDirectory,
              let uid = devices.first(where: { $0.id == device && $0.isMicrophoneSource })?.uid else { return }
        clearSpeaker()
        let id = enrollmentID
        enrollmentSurface = surface
        speakerStage = .countdown(2)
        let previousEnrollment = retiringEnrollment
        enrollmentTask = Task { [weak self] in
            await previousEnrollment?.value
            guard let self, !Task.isCancelled, self.enrollmentID == id else { return }
            do {
                guard id == enrollmentID else { return }
                retiringEnrollment = nil
                try await Task.sleep(for: .seconds(1))
                guard enrollmentID == id else { return }
                speakerStage = .countdown(1)
                try await Task.sleep(for: .seconds(1))
                guard enrollmentID == id, cleaning == device, !consumerActive, !Self.anotherProducer else {
                    throw StreamFailure.route
                }
                let reference = try await SpeakerEnrollment.capture(device: device, uid: uid, publicMic: publicMic) {
                    [weak self] seconds in
                    Task { @MainActor in
                        guard let self, self.enrollmentID == id else { return }
                        switch self.speakerStage {
                        case .countdown, .recording: self.speakerStage = .recording(seconds)
                        default: break
                        }
                    }
                }
                try Task.checkCancellation()
                guard enrollmentID == id, cleaning == device, !consumerActive else { throw StreamFailure.route }
                speakerStage = .preparing
                let prepared = try await Self.prepareSpeaker(directory, reference: reference)
                try Task.checkCancellation()
                guard enrollmentID == id, cleaning == device, !consumerActive, !Self.anotherProducer,
                      try !otherAppIsRecording(from: publicMic) else { throw StreamFailure.route }
                speakerProfile = prepared
                enrollmentSurface = nil
                speakerStage = .ready
                speakerEnabled = true
            } catch {
                guard enrollmentID == id, !Task.isCancelled else { return }
                let reading = (try? otherAppIsRecording(from: publicMic)) != false
                enrollmentInterlock.cancel(now: ProcessInfo.processInfo.systemUptime,
                                           readerDetected: reading || consumerActive || error is SpeakerEnrollment.Interruption)
                if reading { micUseChanged() }
                else { _ = enrollmentInterlock.allowsDelivery(active: false, now: ProcessInfo.processInfo.systemUptime) }
                guard enrollmentID == id else { return }
                enrollmentSurface = nil
                speakerStage = .failed
                let text = PanelText.current
                if error as? TargetSpeaker.Failure == .invalidReference {
                    speakerFailure = text("声音太轻、过短或过响，请在安静处重新录入",
                                          "Sample too quiet, short or clipped. Try speaking alone again")
                } else if error is TargetSpeaker.Failure {
                    speakerFailure = text("无法准备说话人模型，请检查应用资源", "Cannot load the speaker model. Check app resources")
                } else {
                    speakerFailure = text("录入中断，请确认麦克风空闲后重试", "Setup interrupted. Try again with the mic idle")
                }
            }
        }
    }

    private let defaults = UserDefaults.standard
    var noiseRemoval: Bool {
        didSet {
            defaults.set(noiseRemoval, forKey: "enabled")
            if !noiseRemoval { testing = false }  // off ends the headphone test (its didSet restarts)
            let updatingTap = shouldRestartTap(previousStrength: oldValue ? strength : 0)
            if updatingTap { restart() } else { pipeline?.setMix(mix) }
            if oldValue != noiseRemoval {
                AppLog.shared.info("app", "noiseRemoval=\(noiseRemoval)")
                if noiseRemoval && needsAttention { restart() }
            }
        }
    }
    let systemRouting = SystemInputRouting()
    var avoidBluetoothInput: Bool {
        didSet {
            defaults.set(avoidBluetoothInput, forKey: "avoidBluetoothInput")
            if inputUID.isEmpty && source(keepCurrent: false) != cleaning { restart() }
        }
    }
    var inputUID: String {  // "": automatic
        didSet {
            guard inputUID != oldValue else { return }
            defaults.set(inputUID, forKey: "input")
            systemRouting.resetConnection()
            systemRouting.observeConnection(preferred: inputUID, snapshot: devices)
            let name = devices.first { $0.uid == inputUID }?.name
            defaults.set(name, forKey: "inputName")  // to name it while it's away
            AppLog.shared.info("routing", "explicitSource=\(!inputUID.isEmpty)")
            if source(keepCurrent: false) != cleaning { restart() }
        }
    }
    var inputUnavailable: Bool { preferredMissing || (cleaning == nil && needsAttention) }
    var preferredMissing: Bool { !inputUID.isEmpty && !microphones.contains { $0.uid == inputUID } }
    var usingFallback: Bool { !inputUID.isEmpty && cleaning != nil && activeSource?.uid != inputUID }
    private var activeSource: AudioDevice? { devices.first { $0.id == cleaning } }
    var preferredName: String { defaults.string(forKey: "inputName") ?? "Your chosen microphone" }
    private var storedStrength: Double
    var strength: Double {
        get { storedStrength }
        set {
            let previous = storedStrength
            let next = normalizedStrength(newValue)
            guard next != previous else { return }
            storedStrength = next
            defaults.set(next, forKey: "strength")
            if shouldRestartTap(previousStrength: noiseRemoval ? previous : 0) {
                restart()
            } else {
                pipeline?.setMix(mix)
            }
        }
    }
    private func shouldRestartTap(previousStrength: Double) -> Bool {
        echoCancellation && !testing && (isRunning || startingSince != nil) && ((previousStrength > 0) != (mix > 0))
    }
    var studioPolish: Bool { didSet { defaults.set(studioPolish, forKey: "studioPolish"); pipeline?.setStudioPolish(studioPolish) } }
    var quietWords: Bool {
        didSet {
            guard quietWords != oldValue else { return }
            defaults.set(quietWords, forKey: "quietWords")
            prepareRecovery()
        }
    }
    private var preparation: Task<Void, Never>?
    private var recovery: RecoveryResources?
    private(set) var recoveryWarning: String?

    private func prepareRecovery() {
        preparation?.cancel()
        recoveryWarning = nil
        recovery = nil
        pipeline?.setRecovery(nil)
        guard quietWords else { return }
        preparation = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let resources = await Matcher.load()
            guard let self, !Task.isCancelled else { return }
            recovery = resources
            pipeline?.setRecovery(resources)
            if resources == nil { recoveryWarning = "Quiet word recovery is unavailable. You can still use standard cleanup." }
            AppLog.shared.info("app", "quietWordsReady=\(resources != nil)")
        }
    }
    /// Opt-in speaker echo cancellation using macOS Core Audio Process Taps (off by default so headphone users never get a System Audio prompt).
    var echoCancellation: Bool {
        didSet {
            defaults.set(echoCancellation, forKey: "echoCancellation")
            if !echoCancellation { echoWarning = nil }
            if oldValue != echoCancellation {
                AppLog.shared.info("app", "echoCancellation=\(echoCancellation)")
                if (consumerActive || isRunning || status == "Starting…") && !testing { restart() }
            }
        }
    }
    private(set) var echoWarning: String?
    var model: String { didSet { if model != oldValue { defaults.set(model, forKey: "model"); restart() } } }
    let models = bundledModels()
    /// Mic check: hear yourself through headphones, to compare original and cleaned. A call app opening the mic ends it.
    var testing = false {
        didSet {
            guard testing != oldValue else { return }
            previewDestination = testing ? devices.first { $0.id == headphones }?.uid : nil
            testCleaned = true
            restart()
        }
    }
    /// The test's own comparison: never changes `noiseRemoval`, which is what calls get.
    var testCleaned = true { didSet { pipeline?.setMix(mix) } }
    var devices = audioDevices()
    private var lidClosed = macLidClosed()
    private(set) var headphones = defaultDevice(input: false)  // where a test plays: the system output
    private(set) var status = "Starting…" {
        didSet { startingSince = status == "Starting…" ? startingSince ?? Date() : nil }
    }
    private var startingSince: Date?  // how long the app has been trying to start, for the stuck check
    private var lastHealthy = Date()  // the last pass of the running pipeline's health loop
    private(set) var isRunning = false
    private var pipeline: Pipeline?
    private var cleaning: AudioDeviceID?  // the mic in use, or being started
    private var destination: AudioDeviceID?
    private var previewDestination: String?
    private var observedMic: AudioDeviceID?
    private var activityListener: AudioObjectPropertyListenerBlock?
    private var consumerActive = false
    private var generation = 0  // a newer restart() makes an older, still-awaiting start() give up
    private var startTask: Task<Void, Never>?
    private var lastDeviceSnapshot = ""
    private var pendingTopology: Task<Void, Never>?
    private var awaitingPermission = false
    private(set) var producerConflict = false

    static var anotherProducer: Bool {
        let current = ProcessInfo.processInfo.processIdentifier
        for identifier in ["dev.vaze.CleanMyMic", "io.github.alfredog0.CleanMyMicLocal"] {
            let instances = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
            if instances.contains(where: { !$0.isTerminated && $0.processIdentifier != current }) {
                return true
            }
        }
        return false
    }

    private func producerChanged() {
        let conflict = Self.anotherProducer
        guard conflict != producerConflict else { return }
        producerConflict = conflict
        systemRouting.resetConnection()
        if conflict && testing {
            testing = false
        } else {
            restart()
        }
    }

    private var signalTask: Task<Void, Never>?
    private(set) var signalState: SignalState = .idle
    private(set) var deliveryWarning = DeliveryWarning()
    var panelVisible = false {
        didSet {
            signalTask?.cancel()
            signalState = .idle
            guard panelVisible else { return }
            signalTask = Task { [weak self] in
                var previous = 0
                while !Task.isCancelled {
                    if let self, let current = self.pipeline?.stats {
                        self.signalState = current.signalState(since: previous, rate: 48000)
                        previous = current.delivered
                    } else {
                        self?.signalState = .idle
                        previous = 0
                    }
                    try? await Task.sleep(for: .milliseconds(150))
                }
            }
        }
    }

    init() {
        noiseRemoval = defaults.object(forKey: "enabled") as? Bool ?? true
        avoidBluetoothInput = defaults.bool(forKey: "avoidBluetoothInput")
        inputUID = defaults.string(forKey: "input") ?? ""
        storedStrength = normalizedStrength(defaults.object(forKey: "strength") as? Double ?? 1)
        studioPolish = defaults.object(forKey: "studioPolish") as? Bool ?? false
        quietWords = defaults.bool(forKey: "quietWords")
        echoCancellation = defaults.object(forKey: "echoCancellation") as? Bool ?? false
        let fallback = preferredDefaultModel(in: models)
        let saved = defaults.string(forKey: "model") ?? fallback
        model = models.contains(saved) ? saved : fallback  // a model dropped from the app falls back cleanly
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let systemInput = defaultDevice(input: true)
        let defIn = devices.first { $0.id == systemInput }
        let defOut = devices.first { $0.id == headphones }
        let micList = devices.filter(\.isMicrophoneSource).map { deviceSummary($0) }.joined(separator: ", ")
        AppLog.shared.info("app", "launch v=\(version) model=\(model) enabled=\(noiseRemoval) polish=\(studioPolish) aec=\(echoCancellation) useSystemInput=\(systemRouting.enabled) avoidBT=\(avoidBluetoothInput) defaultIn=\(deviceSummary(defIn)) defaultOut=\(deviceSummary(defOut)) mics=[\(micList)]")
        watch(kAudioHardwarePropertyDefaultInputDevice) { [weak self] in
            // The listener runs on the main queue. Record the choice now and
            // coalesce only the more expensive device scan and pipeline work.
            MainActor.assumeIsolated {
                self?.systemRouting.noteDefaultInput(defaultDevice(input: true).map(deviceUID))
                self?.topologyChanged()
            }
        }
        watch(kAudioHardwarePropertyDevices) { [weak self] in Task { @MainActor in self?.topologyChanged() } }
        watch(kAudioHardwarePropertyDefaultOutputDevice) { [weak self] in Task { @MainActor in self?.outputChanged() } }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                AppLog.shared.info("app", "willTerminate")
                self?.enrollmentTask?.cancel()
                self?.pipeline?.silence()
                self?.startTask?.cancel()
                self?.pendingTopology?.cancel()
                self?.pipeline?.stop(waitForWorker: true)
                if let self { self.systemRouting.release(anotherProducer: Controller.anotherProducer) }
                self?.preparation?.cancel()
                Matcher.shutDown()
                AppLog.shared.flush()
            }
        }
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.producerChanged() }
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.woken() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.checkLid() }
        }
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkStuck() }
        }
        prepareRecovery()
        systemRouting.observeConnection(preferred: inputUID, snapshot: devices)
        restart()
    }

    // Permission dialogs can legitimately outlive the watchdog. Unattended
    // relaunches risk duplicate writers or exiting before a replacement exists.
    private func checkStuck() {
        guard !awaitingPermission,
              audioIsStuck(startingSince: startingSince, running: isRunning, lastHealthy: lastHealthy, now: Date())
        else { return }
        failed("Audio is stuck. Quit and reopen CleanMyMic.", generation)
    }

    var needsAttention: Bool { !isRunning && !["Starting…", "Ready"].contains(status) }
    var menuBarSymbol: String {
        if needsAttention || (isRunning && deliveryWarning.needsAttention) { return "exclamationmark.triangle" }
        if isEnrollingSpeaker { return "mic.circle.fill" }
        if !speakerEnabled && (!noiseRemoval || strength == 0) { return "waveform.slash" }
        if isRunning { return "waveform.circle.fill" }
        return systemRouting.enabled ? "waveform" : "mic.badge.xmark"
    }

    var headphoneName: String { devices.first { $0.id == headphones }?.name ?? "your headphones" }
    var testBlocker: String? {
        headphoneTestBlocker(output: devices.first { $0.id == headphones },
                             isSpeaker: headphones.map { !confirmedHeadphoneOutput($0) } ?? true, inCall: consumerActive)
    }

    private func outputChanged() {
        devices = audioDevices()
        let nextOut = defaultDevice(input: false)
        let changed = nextOut != headphones
        if changed {
            AppLog.shared.info("routing", "defaultOut changed -> \(deviceSummary(devices.first { $0.id == nextOut }))")
        }
        headphones = nextOut
        guard testing else { return }
        if changed || previewDestination != devices.first(where: { $0.id == headphones })?.uid || testBlocker != nil {
            testing = false
        }
    }

    var microphones: [AudioDevice] { devices.filter(\.isMicrophoneSource) }
    var microphoneName: String { activeSource?.name ?? "No microphone found" }
    private(set) var recordingUnavailable = false
    var saveTakesDir: String? {
        guard let s = defaults.string(forKey: "saveTakesDir"), !s.isEmpty else { return nil }
        return (s as NSString).expandingTildeInPath
    }
    private var mix: Float { (testing ? testCleaned : noiseRemoval) ? Float(strength) : 0 }

    private func source(keepCurrent: Bool = true) -> AudioDeviceID? {
        var candidates: [String?] = []
        if inputUID.isEmpty {
            let systemInput = defaultDevice(input: true)
            let system = devices.first { $0.id == systemInput }?.uid
            candidates = [system, systemRouting.previousUID, systemRouting.lastNonBluetoothUID]
        }
        return physicalSource(in: devices, preferred: inputUID, current: keepCurrent && isRunning ? cleaning : nil,
                              candidates: candidates,
                              avoidBluetooth: avoidBluetoothInput, lidClosed: lidClosed)
    }

    private func checkLid() {
        if macLidClosed() != lidClosed { devicesChanged() }
    }

    private func woken() {
        AppLog.shared.info("app", "didWakeNotification")
        devices = audioDevices()
        headphones = defaultDevice(input: false)
        systemRouting.resetConnection()
        systemRouting.refresh(snapshot: devices)
        systemRouting.observeConnection(preferred: inputUID, snapshot: devices)
        if testing { testing = false } else { restart() }
    }

    // Bluetooth profile changes emit several device-list and default-input
    // events in one burst. Never coalesce reader start/stop events here.
    private func topologyChanged() {
        pendingTopology?.cancel()
        pendingTopology = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(65)) } catch { return }
            self?.devicesChanged()
        }
    }

    /// A device came or went: the mic in use, or the one we've been waiting for.
    private func devicesChanged() {
        lidClosed = macLidClosed()
        devices = audioDevices()
        let oldHeadphones = headphones
        headphones = defaultDevice(input: false)
        if testing && (oldHeadphones != headphones || previewDestination != devices.first(where: { $0.id == headphones })?.uid || testBlocker != nil) {
            testing = false
            return
        }
        let systemInput = defaultDevice(input: true)
        let defIn = devices.first { $0.id == systemInput }
        let defOut = devices.first { $0.id == headphones }
        let micList = devices.filter(\.isMicrophoneSource).map { deviceSummary($0) }.joined(separator: ", ")
        let snapshot = "defaultIn=\(deviceSummary(defIn)) defaultOut=\(deviceSummary(defOut)) mics=[\(micList)]"
        if snapshot != lastDeviceSnapshot {
            lastDeviceSnapshot = snapshot
            AppLog.shared.info("routing", "devicesChanged \(snapshot)")
        }
        systemRouting.refresh(snapshot: devices, observedInput: systemInput)
        if !testing && !isEnrollingSpeaker && !producerConflict &&
            AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
            systemRouting.observeConnection(preferred: inputUID, snapshot: devices)
        } else {
            systemRouting.resetConnection()
        }
        let nextSource = source()
        let nextDest = cleanMicOutput(in: devices)?.id
        let nextObserved = devices.first(where: { $0.uid == micUID })?.id
        if nextSource != cleaning || nextDest != destination || nextObserved != observedMic {
            AppLog.shared.info("routing", "restarting pipeline: source \(cleaning.map(String.init) ?? "nil")->\(nextSource.map(String.init) ?? "nil") dest \(destination.map(String.init) ?? "nil")->\(nextDest.map(String.init) ?? "nil")")
            restart()
        }
    }

    /// The public input and hidden output are separate devices: our writer must not count as a consumer.
    private func observeMic(_ device: AudioDeviceID?) throws {
        guard observedMic != device else { return }
        var property = address(kAudioDevicePropertyDeviceIsRunningSomewhere)
        if let old = observedMic, let listener = activityListener {
            AudioObjectRemovePropertyListenerBlock(old, &property, .main, listener)
        }
        observedMic = nil
        activityListener = nil
        consumerActive = false
        guard let device else { return }
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in self?.micUseChanged() }
        }
        let result = AudioObjectAddPropertyListenerBlock(device, &property, .main, listener)
        guard result == noErr else { throw AudioError.activity(result) }
        observedMic = device
        activityListener = listener
    }

    private func micUseChanged() {
        guard let device = observedMic else { return }
        do {
            let active = try otherAppIsRecording(from: device)
            if !active { _ = enrollmentInterlock.allowsDelivery(active: false, now: ProcessInfo.processInfo.systemUptime) }
            guard active != consumerActive else { return }
            consumerActive = active
            if active && isEnrollingSpeaker { clearSpeaker() }
            _ = enrollmentInterlock.allowsDelivery(active: active, now: ProcessInfo.processInfo.systemUptime)
            AppLog.shared.info("mic", "consumerActive=\(active)")
            restart()
        } catch {
            AppLog.shared.error("mic", "micUseChanged error: \(error)")
            failed(String(describing: error), generation)
        }
    }

    func quit() {
        try? observeMic(nil)
        NSApplication.shared.terminate(nil)
    }

    func refresh() {
        devicesChanged()
        if needsAttention && !preferredMissing { restart() }
    }

    private func restart(recovering: Bool = false) {
        if isEnrollingSpeaker { clearSpeaker() }
        generation += 1
        let previous = startTask
        pipeline?.silence()
        previous?.cancel()
        let gen = generation, old = pipeline
        if let old { deliveryWarning.observe(old.stats) }
        pipeline = nil
        isRunning = false
        status = "Starting…"
        startTask = Task {
            await Self.stop(old)
            await previous?.value  // opening another stream still waits for a superseded start
            await retiringEnrollment?.value
            guard gen == generation else { return }
            retiringEnrollment = nil
            await start(gen, recovering: recovering)
        }
    }

    private func start(_ gen: Int, recovering: Bool) async {
        do {
            playbackWatch = PlaybackWatch(recovering: recovering)
            lidClosed = macLidClosed()
            devices = audioDevices()
            guard let output = cleanMicOutput(in: devices), let mic = devices.first(where: { $0.uid == micUID }) else {
                try observeMic(nil)
                failed("Install the CleanMyMic virtual microphone to use it in calls.", gen)
                return
            }
            try observeMic(mic.id)
            destination = output.id
            // Only one app may produce samples for the shared virtual cable.
            producerConflict = Self.anotherProducer
            if producerConflict {
                status = PanelText.current("请退出另一个 CleanMyMic，随后会自动重试", "Quit the other CleanMyMic. This instance will retry")
                cleaning = nil
                return
            }
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                awaitingPermission = true
                _ = await AVCaptureDevice.requestAccess(for: .audio)
                awaitingPermission = false
                guard gen == generation else { return }
                devices = audioDevices()
                guard cleanMicOutput(in: devices)?.id == output.id,
                      devices.contains(where: { $0.id == mic.id && $0.uid == micUID }) else {
                    restart()
                    return
                }
            }
            guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
                failed("Microphone access required.", gen)
                return
            }
            guard let input = source() else {
                cleaning = nil
                let message = preferredMissing ? "Selected microphone disconnected. Reconnect it or choose another mic."
                    : (lidClosed ? "Mac lid closed. Open it or choose an external mic." : "No microphone found.")
                failed(message, gen)
                return
            }
            guard let model = Bundle.main.url(forResource: model, withExtension: "mlmodelc") else {
                failed(AudioError.noModel(modelDisplayName(self.model)).description, gen)
                return
            }
            cleaning = input
            consumerActive = try otherAppIsRecording(from: mic.id)
            guard enrollmentInterlock.allowsDelivery(active: consumerActive, now: ProcessInfo.processInfo.systemUptime) else {
                status = PanelText.current("录入被占用打断，请结束这次听写后重试",
                                           "Voice setup interrupted. End this dictation and try again")
                return
            }
            if testing && (consumerActive || testBlocker != nil || previewDestination == nil ||
                previewDestination != devices.first(where: { $0.id == headphones })?.uid) {
                testing = false
                return
            }
            guard consumerActive || testing else {
                status = "Ready"
                AppLog.shared.info("mic", "ready gen=\(gen) source=\(deviceSummary(devices.first { $0.id == input }))")
                if !speakerEnabled { Task { await Self.preload(model) } }
                return
            }
            guard consumerActive || testing, let target = testing ? headphones : output.id else {
                status = "Ready"
                return
            }
            let onError: @Sendable (String) -> Void = { [weak self] message in
                Task { @MainActor in self?.recover(message, gen) }
            }
            let takesURL = saveTakesDir.map { URL(fileURLWithPath: $0) }
            let micDev = devices.first { $0.id == input }
            let outDev = devices.first { $0.id == target }
            let micLabel = transportTag(micDev?.transport)
            let aecOn = !testing && !speakerEnabled && echoCancellation && mix > 0
            guard !speakerEnabled || speakerProfile != nil else { throw StreamFailure.processing }
            AppLog.shared.info("mic", "starting pipeline gen=\(gen) mode=\(speakerEnabled ? "speaker" : (testing ? "test" : "call")) in=\(deviceSummary(micDev)) out=\(deviceSummary(outDev)) mix=\(mix) polish=\(studioPolish) aec=\(aecOn)")
            let p = try await Self.makePipeline(model: model, input: input, output: target, mix: mix,
                                                studioPolish: studioPolish, echoCancellation: aecOn,
                                                saveTakesDir: takesURL, micName: micLabel, modelName: self.model,
                                                preview: testing, expectedSource: micDev?.uid, expectedOutput: outDev?.uid,
                                                speakerProfile: speakerEnabled ? speakerProfile : nil, onError: onError)
            guard gen == generation else { return await Self.stop(p) }  // switched again while this one loaded
            pipeline = p
            deliveryWarning = DeliveryWarning()
            deliveryWarning.observe(p.stats)
            recordingUnavailable = p.recordingUnavailable
            p.setMix(mix)
            p.setStudioPolish(studioPolish)
            p.setRecovery(speakerEnabled ? nil : recovery)
            AppLog.shared.info("mic", "quietWords=\(!speakerEnabled && recovery != nil && mix > 0)")
            echoWarning = (aecOn && !p.echoTapActive)
                ? "Couldn’t start speaker echo capture. Check System Audio Recording in System Settings."
                : nil
            lastHealthy = Date()
            isRunning = true
            status = testing ? "Testing" : "In use"
            while !Task.isCancelled {
                try await Task.sleep(for: .seconds(1))
                checkLid()
                guard gen == generation else { return }
                if !testing, let observedMic, try !otherAppIsRecording(from: observedMic) {
                    AppLog.shared.info("mic", "consumer gone on health poll; returning to Ready")
                    restart()
                    return
                }
                let mismatch = await Self.deviceMismatch(p)
                guard gen == generation, !Task.isCancelled else { return }
                if let mismatch {
                    AppLog.shared.error("mic", "device drift detected: \(mismatch)")
                    recover("CleanMyMic lost its microphone or output.", gen)
                    return
                }
                lastHealthy = Date()
                if !deliveryWarning.dropped { deliveryWarning.observe(p.stats) }
                if recordingUnavailable != p.recordingUnavailable { recordingUnavailable = p.recordingUnavailable }
                if !playbackWatch.advanced(to: p.samplesDelivered) {
                    AppLog.shared.error("mic", "playback stall: delivered=\(p.samplesDelivered) frames=\(p.framesDone) msPerFrame=\(String(format: "%.2f", p.msPerFrame)) canRestart=\(playbackWatch.canRestart)")
                    recover("Audio stopped reaching the selected output.", gen)
                    return
                }
            }
        } catch {
            if error is CancellationError { return }
            if error is TargetSpeaker.Failure {
                failed(PanelText.current("声音分离已停止，请先结束听写，再清除样本并重新录入",
                                         "Voice isolation stopped. End dictation before clearing the sample and setting it up again"), gen)
            } else if error is StreamFailure || error is AudioError {
                recover(String(describing: error), gen)
            } else {
                failed(String(describing: error), gen)
            }
        }
    }

    /// Loading a Core ML model (the Neural Engine compiles it on first use) and starting or stopping the audio
    /// engines takes up to seconds: never on the main actor, or the menu freezes.
    @concurrent
    private nonisolated static func makePipeline(model: URL, input: AudioDeviceID, output: AudioDeviceID, mix: Float,
                                                 studioPolish: Bool, echoCancellation: Bool = false,
                                                 saveTakesDir: URL? = nil, micName: String = "mic", modelName: String = "model",
                                                 preview: Bool, expectedSource: String?, expectedOutput: String?,
                                                 speakerProfile: SpeakerProfile?,
                                                 onError: @escaping @Sendable (String) -> Void) async throws -> Pipeline {
        let p = try Pipeline(model: model, input: input, output: output, mix: mix, studioPolish: studioPolish,
                             echoCancellation: echoCancellation, saveTakesDir: saveTakesDir,
                             micName: micName, modelName: modelName, preview: preview,
                             expectedSource: expectedSource, expectedOutput: expectedOutput,
                             speakerProfile: speakerProfile, onError: onError)
        return try await withTaskCancellationHandler {
            try p.start()
            if Task.isCancelled {
                p.stop()
                throw CancellationError()
            }
            return p
        } onCancel: {
            p.silence()
        }
    }

    /// Loading a Core ML model takes up to seconds: never on the main actor.
    @concurrent
    private nonisolated static func preload(_ model: URL) async { try? Enhancer.preload(model) }

    @concurrent
    private nonisolated static func deviceMismatch(_ p: Pipeline) async -> String? { p.deviceMismatch }

    private var playbackWatch = PlaybackWatch(recovering: false)

    private func recover(_ message: String, _ gen: Int) {
        guard gen == generation else { return }
        AppLog.shared.warn("mic", "recover gen=\(gen) canRestart=\(playbackWatch.canRestart) msg=\(message)")
        if playbackWatch.canRestart { restart(recovering: true) }
        else { failed(message, gen) }
    }

    /// The running pipeline gave up on a device change.
    private func failed(_ message: String, _ gen: Int) {
        guard gen == generation else { return }
        if isEnrollingSpeaker { clearSpeaker() }
        AppLog.shared.error("mic", "failed gen=\(gen) msg=\(message)")
        generation += 1
        let previous = startTask
        pipeline?.silence()
        previous?.cancel()
        let old = pipeline
        if let old { deliveryWarning.observe(old.stats) }
        pipeline = nil
        status = message
        isRunning = false
        cleaning = nil  // the next device change tries again
        destination = nil
        // An explicitly selected headset must not silently turn into a room mic
        // mid-dictation. The panel offers Restore Input even when the source is gone.
        if inputUID.isEmpty && !speakerEnabled && !enrollmentInterlock.protecting(now: ProcessInfo.processInfo.systemUptime) {
            systemRouting.release(anotherProducer: Self.anotherProducer)
        }
        startTask = Task {
            await Self.stop(old)
            await previous?.value
        }
    }

    @concurrent
    private nonisolated static func stop(_ p: Pipeline?) async { p?.stop() }
}

/// Internal routing test: --check "<mic>" "<output>" switches cleanup off/on in each of two four-second runs.
func check(mic: String, output: String) -> Never {
    let devices = audioDevices()
    guard !Controller.anotherProducer,
          let virtual = devices.first(where: { $0.uid == micUID }),
          let input = devices.first(where: { $0.isMicrophoneSource && $0.name == mic }),
          let out = devices.first(where: { $0.outputs && $0.name == output }),
          (try? deviceIsRunning(virtual.id)) == false, (try? deviceIsRunning(input.id)) == false,
          (try? deviceIsRunning(out.id)) == false else {
        print("Check requires an unused source, destination and virtual mic. Quit other copies first")
        exit(1)
    }
    let chosen = preferredDefaultModel(in: bundledModels())
    let modelName = modelDisplayName(chosen)
    guard let model = Bundle.main.url(forResource: chosen, withExtension: "mlmodelc") else {
        print(AudioError.noModel(modelName))
        exit(1)
    }
    for _ in 0..<2 {
        do {
            let p = try Pipeline(model: model, input: input.id, output: out.id, mix: 1,
                                 preview: out.uid != cableUID, expectedSource: input.uid, expectedOutput: out.uid) { print("pipeline error:", $0) }
            try p.start()
            var perSecond = [Int]()
            var previous = TransportStats()
            var previousTime = ProcessInfo.processInfo.systemUptime
            for mix: Float in [1, 0, 1, 0] {
                p.setMix(mix)
                for _ in 0..<20 {
                    Thread.sleep(forTimeInterval: 0.05)
                    guard !Controller.anotherProducer, (try? deviceIsRunning(virtual.id)) == false else {
                        p.stop(waitForWorker: true)
                        AppLog.shared.flush()
                        print("Stopped check because the virtual mic is in use")
                        exit(1)
                    }
                }
                let current = p.stats
                let now = ProcessInfo.processInfo.systemUptime
                let intended = p.onIntendedDevices
                guard current.coversInterval(since: previous, seconds: now - previousTime,
                                             inputRate: p.inputRate, outputRate: p.outputRate), intended else {
                    p.stop(waitForWorker: true)
                    AppLog.shared.flush()
                    print("Audio check failed at second", perSecond.count + 1, "duration", now - previousTime,
                          "intendedRoute", intended, "invalid", current.invalid, "interrupted", current.interrupted,
                          "received", current.received - previous.received,
                          "delivered", current.delivered - previous.delivered,
                          "inputDrops", current.inputDrops - previous.inputDrops,
                          "outputDrops", current.outputDrops - previous.outputDrops,
                          "startupPadding", current.startupPadding - previous.startupPadding,
                          "padding", current.padding - previous.padding)
                    exit(1)
                }
                perSecond.append(current.delivered - previous.delivered)
                previousTime = now
                previous = current
            }
            let finished = p.stop(waitForWorker: true)
            AppLog.shared.flush()
            guard finished, p.stats.continuous(since: previous) else {
                print("Audio check failed during shutdown", "workerFinished", finished, "interrupted", p.stats.interrupted,
                      "stalled", p.stats.stalled, "invalid", p.stats.invalid)
                exit(1)
            }
            print(modelName, p.framesDone, "frames in 4 s, delivered samples (on/off/on/off)", perSecond,
                  String(format: "%.2f ms per frame", p.msPerFrame))
        } catch {
            AppLog.shared.flush()
            print(modelName, "failed:", error)
            exit(1)
        }
    }
    exit(0)
}
