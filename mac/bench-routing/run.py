"""Run from the checkout with python3 -B mac/bench-routing/run.py on macOS."""
from hashlib import sha256
from pathlib import Path
import re
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[2]
SOURCES = Path("mac/Sources/CleanMyMic")
BASE = "e951757e1a47309f9f93e57ae2edbc3aaacb3b49"  # v0.3.0


def read(filename, baseline):
    path = SOURCES / filename
    if baseline:
        return subprocess.check_output(["git", "show", f"{BASE}:{path}"], cwd=ROOT, text=True)
    return (ROOT / path).read_text()


def declaration(source, signature):
    """Extract one declaration, requiring the original indentation and unambiguous boundaries."""
    lines = source.splitlines()
    matches = [index for index, line in enumerate(lines) if line.startswith(signature)]
    if len(matches) != 1:
        raise ValueError(f"Check changed source before measuring {signature}")
    start = matches[0]
    if lines[start].rstrip().endswith("}") or signature.startswith("nonisolated let "):
        return lines[start]
    closing = " " * (len(signature) - len(signature.lstrip())) + "}"
    end = lines.index(closing, start + 1)
    return "\n".join(lines[start:end + 1])


def controller(baseline):
    app = read("App.swift", baseline)
    routing = read("SystemInputRouting.swift", baseline)
    devices = read("Devices.swift", baseline)
    parts = [declaration(devices, signature) for signature in (
        "nonisolated struct AudioDevice:", "nonisolated func microphoneSource(",
        "nonisolated func nonBluetoothMicrophoneSource(", "nonisolated func physicalSource(",
    )]
    # Keep the observed getters, excluding application startup, setting writes and route selection.
    parts.append("""
@Observable final class SystemInputRouting {
    private let defaults: UserDefaults
    private(set) var lastNonBluetoothUID: String?
    init(defaults: UserDefaults, lastLocal: String?) {
        self.defaults = defaults
        lastNonBluetoothUID = lastLocal
    }
""")
    parts.append(declaration(routing, "    var previousUID:"))
    parts.append("""
}
@Observable final class Controller {
    var devices: [AudioDevice]
    var inputUID: String
    var avoidBluetoothInput = false
    private var lidClosed: Bool
    private var cleaning: AudioDeviceID?
    private(set) var isRunning = false
    let systemRouting: SystemInputRouting

    init(devices: [AudioDevice], defaults: UserDefaults, lastLocal: String?,
         preferred: String, closed: Bool, running: Bool) {
        self.devices = devices
        inputUID = preferred
        lidClosed = closed
        systemRouting = SystemInputRouting(defaults: defaults, lastLocal: lastLocal)
        cleaning = source(keepCurrent: false)
        isRunning = running
    }

    var selected: AudioDeviceID? { cleaning }
    var resolved: AudioDeviceID? { source() }
""")
    for signature in ("    var microphones:", "    var microphoneName:",
                      "    var usingFallback:", "    private func source("):
        parts.append(declaration(app, signature))
    if not baseline:
        parts.append(declaration(app, "    private var activeSource:"))
    parts.append("}")
    code = "\n".join(parts)
    if baseline:
        # Give the two versions separate Swift types and routing functions in one process.
        names = "Controller|SystemInputRouting|AudioDevice|physicalSource|microphoneSource|nonBluetoothMicrophoneSource"
        code = re.sub(rf"\b({names})\b", r"Legacy\1", code)
    return code


def dependencies():
    before = read("Devices.swift", True)
    after = read("Devices.swift", False)
    parts = ["import AudioToolbox\nimport CoreAudio\nimport Foundation\nimport IOKit\nimport Observation"]
    for signature in ("nonisolated let micUID ", "nonisolated func defaultDevice(",
                      "nonisolated func address(", "nonisolated func isBuiltIn(",
                      "private nonisolated func transport(", "nonisolated func macLidClosed("):
        shared = declaration(after, signature)
        if shared != declaration(before, signature):
            raise ValueError(f"Separate the two implementations of {signature}")
        parts.append(shared)
    # Only the current, read-only enumerator is used. Both versions receive the same snapshot.
    for name in ("audioDevices", "hiddenDevice", "channels", "string"):
        prefix = "" if name == "audioDevices" else "private "
        parts.append(declaration(after, prefix + "nonisolated func " + name + "("))
    parts.extend([controller(True), controller(False)])
    return "\n".join(parts)


if __name__ == "__main__":
    code = dependencies()
    main = Path(__file__).with_name("main.swift")
    print(f"base={BASE[:12]} dependencies={sha256(code.encode()).hexdigest()[:12]}", flush=True)
    with tempfile.TemporaryDirectory(prefix="cleanmymic-routing-") as temp:
        source = Path(temp) / "ReadOnly.swift"
        binary = Path(temp) / "bench-routing"
        source.write_text(code)
        subprocess.run(["swiftc", "-O", "-whole-module-optimization", "-swift-version", "6",
                        "-default-isolation", "MainActor", "-warnings-as-errors",
                        source, main, "-o", binary], check=True)
        subprocess.run([binary], check=True)
