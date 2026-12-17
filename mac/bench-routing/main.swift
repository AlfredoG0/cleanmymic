// Built by run.py with the checked-out getters and their v0.3.0 counterparts.
// Only a snapshot of device properties is read. No audio streams or app lifecycle.
import CoreAudio
import Foundation

private let iterations = 16
private let rounds = 101
private enum Failure: Error { case preferences, routeChanged, differentResult }

// The getter is opaque to the timing loop and every result is checked on both sides.
@inline(never)
private func readValue(_ getter: () -> String) -> String {
    getter()
}

@inline(never)
private func sample(_ getter: () -> String, expected: String) throws -> Double {
    let start = DispatchTime.now().uptimeNanoseconds
    for _ in 0..<iterations {
        guard readValue(getter) == expected else { throw Failure.differentResult }
    }
    return Double(DispatchTime.now().uptimeNanoseconds - start) / Double(iterations)
}

private func compare(_ label: String, expected: String, before: () -> String,
                     after: () -> String, validate: () throws -> Void) throws {
    var old: [Double] = []
    var new: [Double] = []
    for trial in -4..<rounds {
        try autoreleasepool {
            try validate()
            let firstOld = trial.isMultiple(of: 2)
            let first = try sample(firstOld ? before : after, expected: expected)
            let second = try sample(firstOld ? after : before, expected: expected)
            try validate()
            if trial >= 0 {
                old.append(firstOld ? first : second)
                new.append(firstOld ? second : first)
            }
        }
    }
    old.sort()
    new.sort()
    for percentile in [50, 95] {
        let index = (rounds * percentile + 99) / 100 - 1
        let share = 100 * new[index] / old[index]
        print(label, "P\(percentile)", String(format: "old=%.1f new=%.1f ns/call new/old=%.3f%%",
                                              old[index], new[index], share))
    }
}

private func run() throws {
    let devices = audioDevices()
    let closed = macLidClosed()
    let originalDefault = defaultDevice(input: true)
    let current = devices.first { $0.id == originalDefault && $0.isMicrophoneSource }
    let available = devices.filter { $0.isMicrophoneSource && !(closed && $0.isBuiltIn) }
    guard let previous = current ?? available.first else {
        print("SKIP no eligible physical input in the snapshot")
        return
    }
    let lastLocal = current.flatMap { $0.isBluetooth ? nil : $0.uid }
    let oldDevices = devices.map {
        LegacyAudioDevice(id: $0.id, uid: $0.uid, name: $0.name, inputs: $0.inputs, outputs: $0.outputs,
                          isVirtual: $0.isVirtual, transport: $0.transport)
    }
    // The process-local argument domain exercises UserDefaults.string without saving a device UID.
    let suite = "routing-bench." + UUID().uuidString
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure.preferences }
    let domain = UserDefaults.argumentDomain
    let prior = defaults.volatileDomain(forName: domain)
    defaults.setVolatileDomain(["restoreInput": previous.uid], forName: domain)
    defer {
        defaults.setVolatileDomain(prior, forName: domain)
        precondition(defaults.volatileDomain(forName: domain) as NSDictionary == prior as NSDictionary)
        precondition(defaults.persistentDomain(forName: suite)?.isEmpty ?? true)
    }
    guard defaults.string(forKey: "restoreInput") == previous.uid else { throw Failure.preferences }
    print("Snapshot devices=\(devices.count) batches=\(rounds) calls/batch=\(iterations) warmups=4 excluded")
    var modes = [("automatic", "")]
    if let bluetooth = available.first(where: \.isBluetooth) {
        modes.append(("explicit-Bluetooth", bluetooth.uid))
    } else {
        print("SKIP explicit-Bluetooth no eligible Bluetooth input in the snapshot")
    }
    for (mode, preferred) in modes {
        for running in [false, true] {
            let label = mode + (running ? " running" : " ready")
            let old = LegacyController(devices: oldDevices, defaults: defaults, lastLocal: lastLocal,
                                       preferred: preferred, closed: closed, running: running)
            let new = Controller(devices: devices, defaults: defaults, lastLocal: lastLocal,
                                 preferred: preferred, closed: closed, running: running)
            guard let selected = old.selected, selected == new.selected,
                  let target = available.first(where: { $0.id == selected }),
                  preferred.isEmpty || target.uid == preferred else {
                print("SKIP", label, "source choices do not match")
                continue
            }
            func validate() throws {
                guard defaultDevice(input: true) == originalDefault,
                      old.resolved == selected, new.resolved == selected else { throw Failure.routeChanged }
            }
            try compare(label + " microphoneName", expected: target.name,
                        before: { old.microphoneName }, after: { new.microphoneName }, validate: validate)
            // The old panel checks this instead of reading the name for a present explicit input.
            if !preferred.isEmpty {
                try compare(label + " usingFallback", expected: "direct",
                            before: { old.usingFallback ? "fallback" : "direct" },
                            after: { new.usingFallback ? "fallback" : "direct" }, validate: validate)
            }
        }
    }
}

do {
    try run()
    print("Completed with matching values for measured cases and no saved preferences")
} catch {
    print("Discard this run. Validation failed:", error)
    exit(1)
}
