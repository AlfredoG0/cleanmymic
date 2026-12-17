// Core Audio devices: physical microphones and the hidden output feeding our virtual microphone.
import AudioToolbox
import CoreAudio
import Foundation
import IOKit

nonisolated struct AudioDevice: Identifiable, Hashable, Sendable {
    let id: AudioDeviceID
    let uid: String  // stable across reboots, unlike id: what settings store
    let name: String
    let inputs: Bool, outputs: Bool
    var isVirtual = false  // software audio (Zoom's and Teams' devices, loopback cables), not a microphone
    var transport: UInt32? = nil

    var isBluetooth: Bool {
        transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    var isBuiltIn: Bool { transport == kAudioDeviceTransportTypeBuiltIn }

    /// Wired external audio (USB displays/mics, Thunderbolt interfaces, etc.), excluding Continuity Camera / AirPlay.
    var isWiredExternal: Bool {
        switch transport {
        case kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeThunderbolt,
             kAudioDeviceTransportTypeFireWire, kAudioDeviceTransportTypePCI,
             kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeHDMI,
             kAudioDeviceTransportTypeAVB:
            true
        default:
            false
        }
    }

    var isMicrophoneSource: Bool {
        inputs && !uid.isEmpty && !isVirtual && uid != micUID && uid != cableUID && !name.localizedCaseInsensitiveContains("BlackHole")
            && transport != kAudioDeviceTransportTypeAggregate
            && !uid.hasPrefix("CADefaultDeviceAggregate")  // Core Audio's private helper for our own audio engine
    }
}

/// Our virtual mic (driver/): apps see the mic, and only we write to the hidden cable behind it.
nonisolated let micUID = "CleanMyMic_UID", cableUID = "CleanMyMic_2_UID"

nonisolated func microphoneSource(_ uids: [String?], in devices: [AudioDevice]) -> AudioDeviceID? {
    let real = devices.filter(\.isMicrophoneSource)
    for uid in uids { if let d = real.first(where: { $0.uid == uid }) { return d.id } }
    return (real.first { $0.transport != nil ? $0.isBuiltIn : isBuiltIn($0.id) } ?? real.first)?.id
}

/// Best non-Bluetooth microphone: explicit preferences, then wired external (e.g. Studio Display / USB), then built-in.
nonisolated func nonBluetoothMicrophoneSource(_ uids: [String?], in devices: [AudioDevice]) -> AudioDeviceID? {
    let local = devices.filter { $0.isMicrophoneSource && !$0.isBluetooth }
    for uid in uids where uid?.isEmpty == false {
        if let d = local.first(where: { $0.uid == uid }) { return d.id }
    }
    return (local.first(where: \.isWiredExternal)
        ?? local.first { $0.transport != nil ? $0.isBuiltIn : isBuiltIn($0.id) }
        ?? local.first)?.id
}

/// Core Audio can report a live, running built-in mic that only delivers
/// digital zeros with the lid closed. An unknown lid state is not a reason to switch.
nonisolated func macLidClosed() -> Bool {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    guard service != 0 else { return false }
    defer { IOObjectRelease(service) }
    let state = IORegistryEntryCreateCFProperty(service, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)
    return state?.takeRetainedValue() as? Bool ?? false
}

/// The physical source is independent of the public virtual input. Don't interrupt an
/// open stream just because macOS picked a new default or a headset reconnected.
nonisolated func physicalSource(in devices: [AudioDevice], preferred: String, current: AudioDeviceID?,
                                candidates: [String?], avoidBluetooth: Bool, lidClosed: Bool) -> AudioDeviceID? {
    let mics = devices.filter { $0.isMicrophoneSource && !(lidClosed && $0.isBuiltIn) }
    // Never start capturing the room when an explicitly selected headset disappears.
    if !preferred.isEmpty { return mics.first { $0.uid == preferred }?.id }
    if let current, mics.contains(where: { $0.id == current }) { return current }
    if avoidBluetooth, let local = nonBluetoothMicrophoneSource(candidates, in: mics) { return local }
    return microphoneSource(candidates, in: mics)
}

nonisolated func cleanMicOutput(in devices: [AudioDevice]) -> AudioDevice? {
    guard devices.contains(where: { $0.uid == micUID && $0.inputs }) else { return nil }
    return devices.first { $0.uid == cableUID && $0.outputs }
}

nonisolated func deviceIsRunning(_ device: AudioDeviceID) throws -> Bool {
    var property = address(kAudioDevicePropertyDeviceIsRunningSomewhere)
    var running: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    let result = AudioObjectGetPropertyData(device, &property, 0, nil, &size, &running)
    guard result == noErr else { throw AudioError.activity(result) }
    return running != 0
}

/// The direct device callbacks never read our public mic. The driver exposes a
/// separate hidden output, so its running state is sufficient, even for apps
/// recording through a private aggregate. No per-process inventory is needed.
nonisolated func otherAppIsRecording(from device: AudioDeviceID) throws -> Bool {
    guard deviceUID(device) == micUID else { throw StreamFailure.route }
    return try deviceIsRunning(device)
}

nonisolated func audioDevices() -> [AudioDevice] {
    var size: UInt32 = 0
    var addr = address(kAudioHardwarePropertyDevices)
    let system = AudioObjectID(kAudioObjectSystemObject)
    guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr else { return [] }
    guard size > 0, size.isMultiple(of: UInt32(MemoryLayout<AudioDeviceID>.size)) else { return [] }
    var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }
    ids = Array(ids.prefix(Int(size) / MemoryLayout<AudioDeviceID>.size)).filter { $0 != 0 }
    let cable = hiddenDevice(uid: cableUID)  // hidden devices aren't listed
    if let cable, !ids.contains(cable) { ids.append(cable) }
    return ids.map {
        let deviceTransport = transport($0)
        return AudioDevice(id: $0, uid: string($0, kAudioDevicePropertyDeviceUID),
                           name: $0 == cable ? "CleanMyMic (for calls)" : string($0, kAudioObjectPropertyName),
                           inputs: channels($0, kAudioObjectPropertyScopeInput) > 0,
                           outputs: channels($0, kAudioObjectPropertyScopeOutput) > 0,
                           isVirtual: deviceTransport == kAudioDeviceTransportTypeVirtual,
                           transport: deviceTransport)
    }
}

private nonisolated func hiddenDevice(uid: String) -> AudioDeviceID? {
    var addr = address(kAudioHardwarePropertyTranslateUIDToDevice)
    var uid = uid as CFString
    var id = AudioDeviceID(0)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    let ok = withUnsafePointer(to: &uid) {
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                   UInt32(MemoryLayout<CFString>.size), $0, &size, &id) == noErr
    }
    return ok && id != 0 ? id : nil
}

nonisolated func isBuiltIn(_ id: AudioDeviceID) -> Bool { transport(id) == kAudioDeviceTransportTypeBuiltIn }

private nonisolated func transport(_ id: AudioDeviceID) -> UInt32? {
    var addr = address(kAudioDevicePropertyTransportType)
    var transport = UInt32(0)
    var size = UInt32(MemoryLayout<UInt32>.size)
    return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &transport) == noErr ? transport : nil
}

/// Never infer headphones from a display name or from "not built in".
/// Terminals are hardware stream properties. Reject unclear or mixed routes.
nonisolated func confirmedHeadphoneTerminals(_ terminals: [UInt32]) -> Bool {
    !terminals.isEmpty && terminals.allSatisfy {
        $0 == kAudioStreamTerminalTypeHeadphones || $0 == 0x0302 || $0 == 0x0402
    }
}

nonisolated func confirmedHeadphoneOutput(_ device: AudioDeviceID) -> Bool {
    var query = address(kAudioDevicePropertyStreams, kAudioDevicePropertyScopeOutput)
    var size = UInt32(0)
    guard AudioObjectGetPropertyDataSize(device, &query, 0, nil, &size) == noErr,
          size > 0, size <= 128 * 4, size.isMultiple(of: 4) else { return false }
    var streams = [AudioStreamID](repeating: 0, count: Int(size) / 4)
    guard AudioObjectGetPropertyData(device, &query, 0, nil, &size, &streams) == noErr,
          size == streams.count * 4 else { return false }
    let terminals = streams.map { stream -> UInt32 in
        var property = address(kAudioStreamPropertyTerminalType)
        var terminal: UInt32 = 0
        var bytes: UInt32 = 4
        guard AudioObjectGetPropertyData(stream, &property, 0, nil, &bytes, &terminal) == noErr,
              bytes == 4 else { return 0 }
        return terminal
    }
    return confirmedHeadphoneTerminals(terminals)
}

/// Why "Mic check" can't start now, or nil.
nonisolated func headphoneTestBlocker(output: AudioDevice?, isSpeaker: Bool, inCall: Bool) -> String? {
    if inCall { return "Unavailable while an app uses CleanMyMic" }
    guard let output, output.outputs, output.uid != cableUID, output.uid != micUID, !output.isVirtual, output.transport != kAudioDeviceTransportTypeAggregate else { return "No headphones found" }
    return isSpeaker ? "Connect headphones: speakers would echo" : nil
}

/// Calls action, on the main queue, whenever a property of the audio system changes.
nonisolated func watch(_ selector: AudioObjectPropertySelector, _ action: @escaping @Sendable () -> Void) {
    var addr = address(selector)
    AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, .main) { _, _ in action() }
}

/// The system's default mic or output.
nonisolated func defaultDevice(input: Bool) -> AudioDeviceID? {
    var addr = address(input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice)
    var id = AudioDeviceID(0)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    let ok = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr
    return ok && id != 0 ? id : nil
}

/// Makes a device the system's default mic: what apps that follow the system use.
nonisolated func setDefaultInput(_ id: AudioDeviceID) throws {
    var addr = address(kAudioHardwarePropertyDefaultInputDevice)
    var id = id
    let result = AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil,
                               UInt32(MemoryLayout<AudioDeviceID>.size), &id)
    guard result == noErr else { throw AudioError.defaultInput }
}

/// The audio path has hung: starting for too long, or running with no health check getting through.
/// Seen live with AirPods changing mode: a recovery blocked inside AVAudioEngine and every restart queued behind it.
nonisolated func audioIsStuck(startingSince: Date?, running: Bool, lastHealthy: Date, now: Date, limit: TimeInterval = 15) -> Bool {
    if let startingSince { return now.timeIntervalSince(startingSince) > limit }
    return running && now.timeIntervalSince(lastHealthy) > limit
}

nonisolated enum AudioError: Error, CustomStringConvertible {
    case device(OSStatus), activity(OSStatus), defaultInput, noInput, noModel(String)
    var description: String {
        switch self {
        case .device(let s): "can't use that device (Core Audio error \(s))"
        case .activity(let s): "Unable to monitor microphone use (Core Audio error \(s))."
        case .defaultInput: "Could not change the Mac’s input. Check Sound settings."
        case .noInput: "that mic gives no audio"
        case .noModel(let n): "the \(n) model is missing from the app"
        }
    }
}

nonisolated func address(_ selector: AudioObjectPropertySelector,
                                 _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

nonisolated func deviceUID(_ id: AudioDeviceID) -> String {
    string(id, kAudioDevicePropertyDeviceUID)
}

private nonisolated func string(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String {
    var addr = address(selector)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr, let value else { return "" }
    return value.takeRetainedValue() as String
}

private nonisolated func channels(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> Int {
    var addr = address(kAudioDevicePropertyStreamConfiguration, scope)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
    let list = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
    defer { list.deallocate() }
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, list) == noErr else { return 0 }
    guard size >= MemoryLayout<AudioBufferList>.size else { return 0 }
    let buffers = list.assumingMemoryBound(to: AudioBufferList.self)
    let extra = (Int(size) - MemoryLayout<AudioBufferList>.size) / MemoryLayout<AudioBuffer>.stride
    guard buffers.pointee.mNumberBuffers <= 1 + extra else { return 0 }
    return UnsafeMutableAudioBufferListPointer(buffers).reduce(0) {
        $0 + Int($1.mNumberChannels)
    }
}
