import CoreAudio
import Foundation
import Testing
@testable import CleanMyMic

@Test func onlyThePairedVirtualOutputCanReceiveCleanAudio() {
    let mic = AudioDevice(id: 1, uid: micUID, name: "CleanMyMic", inputs: true, outputs: false)
    let cable = AudioDevice(id: 2, uid: cableUID, name: "Hidden cable", inputs: false, outputs: true)
    let headphones = AudioDevice(id: 3, uid: "headphones", name: "Headphones", inputs: false, outputs: true)
    let impostor = AudioDevice(id: 4, uid: "other", name: "CleanMyMic", inputs: true, outputs: true)
    #expect(cleanMicOutput(in: [headphones, impostor, mic, cable]) == cable)
    #expect(cleanMicOutput(in: [headphones, impostor, mic]) == nil)
    #expect(cleanMicOutput(in: [headphones, impostor, cable]) == nil)
    #expect(cleanMicOutput(in: [mic, AudioDevice(id: 2, uid: cableUID, name: "Wrong direction",
                                               inputs: true, outputs: false)]) == nil)
}

@Test func headphoneTestNeedsHeadphonesAndNoCall() {
    let headphones = AudioDevice(id: 3, uid: "airpods", name: "AirPods", inputs: true, outputs: true)
    let cable = AudioDevice(id: 2, uid: cableUID, name: "Hidden cable", inputs: false, outputs: true)
    #expect(headphoneTestBlocker(output: headphones, isSpeaker: false, inCall: false) == nil)
    #expect(headphoneTestBlocker(output: headphones, isSpeaker: true, inCall: false) != nil)  // feedback
    #expect(headphoneTestBlocker(output: headphones, isSpeaker: false, inCall: true) != nil)  // the call keeps the mic
    #expect(headphoneTestBlocker(output: cable, isSpeaker: false, inCall: false) != nil)  // would reach the call app
    #expect(headphoneTestBlocker(output: nil, isSpeaker: false, inCall: false) != nil)
}

@Test func microphoneChoicesExcludeLoopbackAndOutputDevices() {
    let devices = [
        AudioDevice(id: 1, uid: "physical", name: "Mac microphone", inputs: true, outputs: false),
        AudioDevice(id: 2, uid: micUID, name: "CleanMyMic", inputs: true, outputs: false),
        AudioDevice(id: 3, uid: cableUID, name: "Cable", inputs: true, outputs: true),
        AudioDevice(id: 4, uid: "blackhole", name: "BlackHole 2ch", inputs: true, outputs: true),
        AudioDevice(id: 5, uid: "speakers", name: "Speakers", inputs: false, outputs: true),
        AudioDevice(id: 6, uid: "CADefaultDeviceAggregate-123-1", name: "CADefaultDeviceAggregate-123-1",
                    inputs: true, outputs: true),
        AudioDevice(id: 7, uid: "zoom", name: "ZoomAudioDevice", inputs: true, outputs: true, isVirtual: true),
    ]
    #expect(devices.filter(\.isMicrophoneSource).map(\.uid) == ["physical"])
}

@Test func automaticMicrophoneRemembersThePhysicalInputAndHonorsOverrides() {
    let builtIn = AudioDevice(id: 1, uid: "builtin", name: "Mac microphone", inputs: true, outputs: false)
    let headset = AudioDevice(id: 2, uid: "headset", name: "AirPods", inputs: true, outputs: true)
    let virtual = AudioDevice(id: 3, uid: micUID, name: "CleanMyMic", inputs: true, outputs: false)
    #expect(microphoneSource(["", "headset", micUID], in: [virtual, builtIn, headset]) == headset.id)
    #expect(microphoneSource(["builtin", "headset", micUID], in: [virtual, builtIn, headset]) == builtIn.id)
    #expect(microphoneSource(["headset", "builtin", micUID], in: [virtual, builtIn]) == builtIn.id)
    #expect(microphoneSource([micUID], in: [virtual]) == nil)
}

@Test func explicitSourcesRejectRecycledIDsAndVirtualMicrophones() {
    let headset = AudioDevice(id: 107, uid: "headset", name: "BT", inputs: true, outputs: false)
    let recycled = AudioDevice(id: 107, uid: "different", name: "USB", inputs: true, outputs: false)
    let aggregate = AudioDevice(id: 231, uid: "aggregate", name: "Mix", inputs: true, outputs: true,
                                transport: kAudioDeviceTransportTypeAggregate)
    let unknown = AudioDevice(id: 6, uid: "", name: "Unresolved", inputs: true, outputs: false)
    #expect(!aggregate.isMicrophoneSource && !unknown.isMicrophoneSource)
    #expect(physicalSource(in: [recycled, aggregate], preferred: headset.uid, current: headset.id,
                           candidates: [recycled.uid], avoidBluetooth: false, lidClosed: false) == nil)
    #expect(physicalSource(in: [headset, aggregate], preferred: headset.uid, current: aggregate.id,
                           candidates: [], avoidBluetooth: false, lidClosed: false) == headset.id)
}

@Test func aHungAudioPathIsNoticedWhetherStartingOrRunning() {
    let now = Date()
    func stuck(_ starting: TimeInterval?, running: Bool = false, healthy: TimeInterval = 0) -> Bool {
        audioIsStuck(startingSince: starting.map { now.addingTimeInterval(-$0) }, running: running,
                     lastHealthy: now.addingTimeInterval(-healthy), now: now)
    }
    #expect(!stuck(5) && stuck(16))  // a slow first model load is fine, a start that never ends is not
    #expect(!stuck(nil, running: true, healthy: 6) && stuck(nil, running: true, healthy: 16))
    #expect(!stuck(nil, running: false, healthy: 600))  // idle and ready is not stuck
}

@Test func stalledPlaybackRetriesOnceUntilSamplesFlowAgain() {
    var watch = PlaybackWatch(recovering: false)
    let firstInterval = watch.advanced(to: 0)
    #expect(!firstInterval && watch.canRestart)
    watch = PlaybackWatch(recovering: true)
    let afterRestart = watch.advanced(to: 0)
    #expect(!afterRestart && !watch.canRestart)
    let advanced = watch.advanced(to: 480)  // queued silence counts as delivered audio
    #expect(advanced && watch.canRestart)
    let stalled = !watch.advanced(to: 480)
    #expect(stalled)
}

@MainActor struct RoutingTests {
    let mic = AudioDevice(id: 1, uid: micUID, name: "CleanMyMic", inputs: true, outputs: false)
    let cable = AudioDevice(id: 2, uid: cableUID, name: "Cable", inputs: false, outputs: true)
    let usb = AudioDevice(id: 3, uid: "usb", name: "USB mic", inputs: true, outputs: false,
                          transport: kAudioDeviceTransportTypeUSB)
    let headset = AudioDevice(id: 4, uid: "bt", name: "Headset", inputs: true, outputs: false,
                              transport: kAudioDeviceTransportTypeBluetooth)
    var devices: [AudioDevice] { [mic, cable, usb, headset] }
    let suite = "dev.vaze.CleanMyMic.tests." + UUID().uuidString

    @Test func onlyTheReturningPinnedHeadsetCanRestoreThePreviouslySelectedVirtualMicOnce() {
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let returned = AudioDevice(id: 81, uid: headset.uid, name: "Renamed", inputs: true, outputs: false,
                                   transport: kAudioDeviceTransportTypeBluetooth)
        var all = devices
        var current = mic.id
        var writes: [AudioDeviceID] = []
        let router = SystemInputRouting(defaults: prefs, devices: { all }, current: { current },
                                        select: { writes.append($0); current = $0 })
        router.setReconnect(true, preferred: headset.uid, snapshot: all)
        func observe(_ time: TimeInterval) {
            router.observeConnection(preferred: headset.uid, snapshot: all, now: time)
        }
        all.removeAll { $0 == headset }
        observe(1)
        observe(180)
        all.append(returned)
        observe(181)
        current = returned.id
        observe(181.15)
        #expect(current == mic.id && writes == [mic.id])
        observe(181.18)
        current = returned.id
        observe(181.20)
        observe(186)
        #expect(current == returned.id && writes == [mic.id])
        // A second disconnect starts with the user's direct selection.
        all.removeAll { $0 == returned }
        current = mic.id
        observe(190)
        all.append(returned)
        current = returned.id
        observe(191)
        #expect(writes == [mic.id])
    }

    @Test func reconnectGuardDoesNotActOnStartupOtherInputsOrLateChanges() {
        for scenario in ["launch", "late", "usb", "old-id", "opt-out", "missing-cable", "different-selection", "wake"] {
            let prefs = UserDefaults(suiteName: suite)!
            defer { prefs.removePersistentDomain(forName: suite) }
            var all = devices
            var current = mic.id
            var writes: [AudioDeviceID] = []
            let router = SystemInputRouting(defaults: prefs, devices: { all }, current: { current },
                                            select: { writes.append($0) })
            if scenario == "launch" { all.removeAll { $0 == headset } }
            router.setReconnect(true, preferred: headset.uid, snapshot: all)
            all.removeAll { $0 == headset }
            router.observeConnection(preferred: headset.uid, snapshot: all, now: 1)
            if scenario == "usb" {
                current = usb.id
                router.observeConnection(preferred: headset.uid, snapshot: all, now: 2)
            }
            if scenario == "opt-out" { router.setReconnect(false, preferred: headset.uid, snapshot: all) }
            if scenario == "wake" { router.resetConnection() }
            if scenario == "old-id" {
                all.append(AudioDevice(id: headset.id, uid: "other", name: headset.name, inputs: true,
                                       outputs: false, transport: kAudioDeviceTransportTypeBluetooth))
            } else {
                all.append(headset)
            }
            if scenario == "missing-cable" { all.removeAll { $0 == cable } }
            if scenario == "late" { router.observeConnection(preferred: headset.uid, snapshot: all, now: 3) }
            current = headset.id
            router.observeConnection(preferred: scenario == "different-selection" ? usb.uid : headset.uid,
                                     snapshot: all, now: 4)
            #expect(writes.isEmpty, "unexpected change in \(scenario)")
        }
    }

    @Test func incompleteHeadsetMetadataDoesNotEstablishADisconnect() {
        let unknownTransport = AudioDevice(id: headset.id, uid: headset.uid, name: headset.name,
                                           inputs: true, outputs: false)
        let noInput = AudioDevice(id: headset.id, uid: headset.uid, name: headset.name,
                                  inputs: false, outputs: true, transport: headset.transport)
        let unknownUID = AudioDevice(id: headset.id, uid: "", name: headset.name,
                                     inputs: true, outputs: false, transport: headset.transport)
        let duplicate = AudioDevice(id: 82, uid: headset.uid, name: headset.name,
                                    inputs: true, outputs: false, transport: headset.transport)
        for incomplete in [[unknownTransport], [noInput], [unknownUID], [headset, duplicate]] {
            let prefs = UserDefaults(suiteName: suite)!
            defer { prefs.removePersistentDomain(forName: suite) }
            var current = mic.id
            var writes: [AudioDeviceID] = []
            let router = SystemInputRouting(defaults: prefs, devices: { devices }, current: { current },
                                            select: { writes.append($0) })
            router.setReconnect(true, preferred: headset.uid, snapshot: devices)
            router.observeConnection(preferred: headset.uid, snapshot: [mic, cable, usb] + incomplete, now: 1)
            current = headset.id
            router.observeConnection(preferred: headset.uid, snapshot: devices, now: 2)
            #expect(writes.isEmpty)
        }
    }

    @Test func intermediateInputOverrideOrUnknownInputCancelsReconnect() {
        for intermediate in [usb.id, nil, AudioDeviceID(900)] {
            let prefs = UserDefaults(suiteName: suite)!
            defer { prefs.removePersistentDomain(forName: suite) }
            var current: AudioDeviceID? = mic.id
            var writes: [AudioDeviceID] = []
            let router = SystemInputRouting(defaults: prefs, devices: { devices }, current: { current },
                                            select: { writes.append($0) })
            router.setReconnect(true, preferred: headset.uid, snapshot: devices)
            router.observeConnection(preferred: headset.uid, snapshot: [mic, cable, usb], now: 1)
            current = intermediate
            router.refresh(snapshot: devices)
            current = headset.id
            router.observeConnection(preferred: headset.uid, snapshot: devices, now: 2)
            #expect(writes.isEmpty)
        }
    }

    @Test func ambiguousReturnCannotRestoreTheMacInput() {
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        var current = mic.id
        var writes: [AudioDeviceID] = []
        let router = SystemInputRouting(defaults: prefs, devices: { devices }, current: { current },
                                        select: { writes.append($0) })
        router.setReconnect(true, preferred: headset.uid, snapshot: devices)
        router.observeConnection(preferred: headset.uid, snapshot: [mic, cable, usb], now: 1)
        let duplicate = AudioDevice(id: 82, uid: headset.uid, name: headset.name,
                                    inputs: true, outputs: false, transport: headset.transport)
        current = headset.id
        router.observeConnection(preferred: headset.uid, snapshot: devices + [duplicate], now: 2)
        router.observeConnection(preferred: headset.uid, snapshot: devices, now: 2.05)
        #expect(writes.isEmpty)
    }

    @Test func transientManualSelectionOnAnyReadPreventsAnAutomaticWrite() {
        for badRead in 0...4 {
            let prefs = UserDefaults(suiteName: suite)!
            defer { prefs.removePersistentDomain(forName: suite) }
            var returned = false
            var readIndex = 0
            var writes: [AudioDeviceID] = []
            let router = SystemInputRouting(defaults: prefs, devices: { devices }, current: {
                guard returned else { return mic.id }
                readIndex += 1
                return readIndex == badRead ? usb.id : headset.id
            }, select: { writes.append($0) })
            router.setReconnect(true, preferred: headset.uid, snapshot: devices)
            router.observeConnection(preferred: headset.uid, snapshot: [mic, cable, usb], now: 1)
            returned = true
            router.refresh(snapshot: devices, observedInput: badRead == 0 ? usb.id : headset.id)
            router.observeConnection(preferred: headset.uid, snapshot: devices, now: 2)
            router.observeConnection(preferred: headset.uid, snapshot: devices, now: 2.1)
            #expect(writes.isEmpty, "overrode selection on read \(badRead)")
        }
    }

    @Test func inputNotificationsSurviveDeviceListDebounce() {
        for alreadyListed in [false, true] {
            for earlierChoice in [usb.uid, "", nil, mic.uid, headset.uid] {
                let prefs = UserDefaults(suiteName: suite)!
                defer { prefs.removePersistentDomain(forName: suite) }
                var current = mic.id
                var writes: [AudioDeviceID] = []
                let router = SystemInputRouting(defaults: prefs, devices: { devices }, current: { current },
                                                select: { writes.append($0); current = $0 })
                router.setReconnect(true, preferred: headset.uid, snapshot: devices)
                router.observeConnection(preferred: headset.uid, snapshot: [mic, cable, usb], now: 1)
                if alreadyListed {
                    router.observeConnection(preferred: headset.uid, snapshot: devices, now: 2)
                }
                router.noteDefaultInput(earlierChoice)
                router.noteDefaultInput(headset.uid)
                current = headset.id
                router.observeConnection(preferred: headset.uid, snapshot: devices, now: 2.05)
                let eligible = earlierChoice == mic.uid || earlierChoice == headset.uid
                #expect(writes == (eligible ? [mic.id] : []))
            }
        }
    }

    @Test func reconnectConsumesOneAttemptEvenWhenTheWriteFailsOrTheSourceChanges() {
        for selectionChanged in [false, true] {
            let prefs = UserDefaults(suiteName: suite)!
            defer { prefs.removePersistentDomain(forName: suite) }
            var current = mic.id
            var all = devices
            var attempts = 0
            var reads = 0
            let router = SystemInputRouting(defaults: prefs, devices: { all }, current: {
                reads += 1
                if selectionChanged && reads == 2 { current = usb.id }
                return current
            }, select: { _ in
                attempts += 1
                throw AudioError.defaultInput
            })
            router.setReconnect(true, preferred: headset.uid, snapshot: devices)
            all.removeAll { $0 == headset }
            router.observeConnection(preferred: headset.uid, snapshot: all, now: 1)
            all = devices
            current = headset.id
            reads = 0
            for index in 2...10 {
                router.observeConnection(preferred: headset.uid, snapshot: all, now: Double(index))
            }
            #expect(attempts == (selectionChanged ? 0 : 1))
            #expect(current == (selectionChanged ? usb.id : headset.id))
        }
    }

    @Test func upgradeAndBluetoothChangesNeverClaimTheMacInput() {
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        prefs.set(true, forKey: "useSystemInput")
        prefs.set(true, forKey: "avoidBluetoothInput")
        prefs.set(usb.uid, forKey: "restoreInput")
        var current = headset.id
        var writes: [AudioDeviceID] = []
        let router = SystemInputRouting(defaults: prefs, devices: { devices },
                                        current: { current }, select: { writes.append($0) })
        for device in [usb, headset, mic, headset] {
            current = device.id
            router.refresh()
            #expect(router.enabled == (device == mic))
        }
        router.release()
        #expect(writes.isEmpty)
        #expect(router.lastNonBluetoothUID == usb.uid)
    }

    @Test func quittingABlockedInstanceNeverChangesTheOtherProducersRoute() {
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        var writes: [AudioDeviceID] = []
        let router = SystemInputRouting(defaults: prefs, devices: { devices },
                                        current: { mic.id }, select: { writes.append($0) })
        router.release(anotherProducer: true)
        #expect(writes.isEmpty)
        #expect(router.enabled)
    }

    @Test func delayedSelectionIsOneShotAndAnOverrideWins() {
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        var current = usb.id
        var writes: [AudioDeviceID] = []
        let router = SystemInputRouting(defaults: prefs, devices: { devices },
                                        current: { current }, select: { writes.append($0) })
        router.setEnabled(true)
        router.refresh()
        router.setEnabled(true)
        #expect(router.switching && writes == [mic.id])
        current = mic.id
        router.refresh()
        #expect(router.enabled && !router.switching)
        #expect(router.previousUID == usb.uid)
        current = headset.id
        router.refresh()
        router.release()
        #expect(!router.enabled && writes == [mic.id])
    }

    @Test func quitDuringPendingSelectionReversesIt() {
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        var writes: [AudioDeviceID] = []
        let router = SystemInputRouting(defaults: prefs, devices: { devices },
                                        current: { usb.id }, select: { writes.append($0) })
        router.setEnabled(true)
        router.release()
        #expect(writes == [mic.id, usb.id])
    }

    @Test func onlyAnExplicitRestoreOrStoppingTheProducerLeavesTheVirtualMic() {
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        var current = usb.id
        var all = devices
        var writes: [AudioDeviceID] = []
        let router = SystemInputRouting(defaults: prefs, devices: { all },
                                        current: { current }, select: { writes.append($0); current = $0 })
        router.setEnabled(true)
        router.refresh()
        #expect(writes == [mic.id])
        router.setEnabled(false)
        #expect(writes == [mic.id, usb.id])
        current = mic.id
        all.removeAll { $0 == usb }
        router.refresh()
        #expect(router.enabled && writes.count == 2)
        router.release()
        #expect(writes == [mic.id, usb.id, headset.id])
    }

    @Test func keepTheActiveMicUntilItDisappears() {
        func source(_ all: [AudioDevice], _ current: AudioDeviceID?, _ preferred: String = "") -> AudioDeviceID? {
            physicalSource(in: all, preferred: preferred, current: current, candidates: [headset.uid],
                           avoidBluetooth: true, lidClosed: false)
        }
        #expect(source(devices, nil) == usb.id)
        #expect(source(devices, nil, headset.uid) == headset.id)
        #expect(source(devices, usb.id, headset.uid) == headset.id)
        #expect(source(devices, headset.id) == headset.id)
        #expect(source([mic, cable, usb], headset.id, headset.uid) == nil)
        #expect(source([mic, cable, headset], usb.id) == headset.id)
        #expect(source([mic, cable], mic.id) == nil)
    }

    @Test func aClosedLidMakesTheInternalMicUnavailableEvenWhenItIsTheSystemDefault() {
        let builtIn = AudioDevice(id: 5, uid: "internal", name: "Internal", inputs: true, outputs: false,
                                  transport: kAudioDeviceTransportTypeBuiltIn)
        func source(_ all: [AudioDevice], _ current: AudioDeviceID?, closed: Bool, preferred: String = "") -> AudioDeviceID? {
            physicalSource(in: all, preferred: preferred, current: current, candidates: [builtIn.uid],
                           avoidBluetooth: true, lidClosed: closed)
        }
        let docked = devices + [builtIn]
        #expect(source(docked, nil, closed: false) == builtIn.id)
        #expect(source(docked, nil, closed: true) == usb.id)
        #expect(source(docked, builtIn.id, closed: true) == usb.id)
        #expect(source(docked, usb.id, closed: false) == usb.id)
        #expect(source(docked, builtIn.id, closed: true, preferred: builtIn.uid) == nil)
        #expect(source(docked, nil, closed: true, preferred: headset.uid) == headset.id)
        #expect(source([mic, cable, builtIn], nil, closed: true) == nil)
    }
}

@Test func bluetoothAndBuiltinHaveTheSameDirectStreamContract() throws {
    for rate in [16000.0, 24000.0, 44100.0, 48000.0] {
        let format = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 4,
            mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
        let stream = try StreamFormat(format)
        #expect(stream.rate == rate)
        #expect(stream.channels == 1)
    }
}

@Test func nonBluetoothFallbackPrefersWiredOverBuiltInOverContinuity() {
    let airpods = AudioDevice(id: 1, uid: "airpods", name: "AirPods Pro", inputs: true, outputs: false,
                              transport: kAudioDeviceTransportTypeBluetooth)
    let bleHeadset = AudioDevice(id: 2, uid: "ble", name: "BLE Headset", inputs: true, outputs: false,
                                 transport: kAudioDeviceTransportTypeBluetoothLE)
    let iphone = AudioDevice(id: 3, uid: "iphone", name: "iPhone Microphone", inputs: true, outputs: false,
                             transport: kAudioDeviceTransportTypeContinuityCaptureWireless)
    let macMic = AudioDevice(id: 4, uid: "mac", name: "MacBook Pro Microphone", inputs: true, outputs: false,
                             transport: kAudioDeviceTransportTypeBuiltIn)
    let studioDisplay = AudioDevice(id: 5, uid: "xdr", name: "Studio Display XDR Microphone", inputs: true, outputs: false,
                                    transport: kAudioDeviceTransportTypeUSB)
    let virtual = AudioDevice(id: 6, uid: micUID, name: "CleanMyMic", inputs: true, outputs: false,
                              transport: kAudioDeviceTransportTypeUSB)
    let all = [virtual, airpods, bleHeadset, iphone, macMic, studioDisplay]

    #expect(nonBluetoothMicrophoneSource([], in: all) == studioDisplay.id)
    #expect(nonBluetoothMicrophoneSource(["airpods"], in: all) == studioDisplay.id)
    #expect(nonBluetoothMicrophoneSource(["mac"], in: all) == macMic.id)
    #expect(nonBluetoothMicrophoneSource([], in: [virtual, airpods, bleHeadset, iphone, macMic]) == macMic.id)
    #expect(nonBluetoothMicrophoneSource([], in: [virtual, airpods, bleHeadset, iphone]) == iphone.id)
    #expect(nonBluetoothMicrophoneSource([], in: [virtual, airpods, bleHeadset]) == nil)
}

@Test func appLogWritesAndRotatesAtSizeLimit() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cmm-log-test-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("cleanmymic.log")
    let backup = URL(fileURLWithPath: file.path + ".1")

    let log = AppLog(fileURL: file, maxBytes: 180)
    log.info("routing", "first-event-padding-for-rotation-check-0123456789")
    log.warn("pipeline", "second-event-padding-for-rotation-check-0123456789")
    log.error("mic", "third-event-triggers-rotation-0123456789")
    log.flush()

    let current = try String(contentsOf: file, encoding: .utf8)
    let rotated = try String(contentsOf: backup, encoding: .utf8)
    #expect(rotated.contains("[INFO] [routing] first-event"))
    #expect(current.contains("[ERROR] [mic] third-event"))
    #expect(transportTag(kAudioDeviceTransportTypeBluetooth) == "blue")
    #expect(transportTag(kAudioDeviceTransportTypeUSB) == "usb")
    #expect(transportTag(kAudioDeviceTransportTypeBuiltIn) == "bltn")
    #expect(transportTag(nil) == "none")
}

@Test func headphonePreviewRequiresPositiveEvidenceForEveryStream() {
    #expect(confirmedHeadphoneTerminals([kAudioStreamTerminalTypeHeadphones]))
    #expect(confirmedHeadphoneTerminals([0x0302]))
    #expect(!confirmedHeadphoneTerminals([0x0301]))
    #expect(!confirmedHeadphoneTerminals([kAudioStreamTerminalTypeHeadphones, kAudioStreamTerminalTypeSpeaker]))
    #expect(!confirmedHeadphoneTerminals([0]))
    #expect(!confirmedHeadphoneTerminals([]))
}
