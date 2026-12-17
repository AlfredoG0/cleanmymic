#!/bin/bash
# Exercise the production Pipeline with synthetic hardware and the installed local speech assets.
set -euo pipefail
cd "$(dirname "$0")/.."
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
source_dir=Sources/CleanMyMic
# Replace only the hardware endpoints. Refuse to build if their declarations move.
grep -qx 'nonisolated final class DeviceStream {' "$source_dir/DeviceStream.swift"
grep -Fqx 'nonisolated func audioDevices() -> [AudioDevice] {' "$source_dir/Devices.swift"
sed '/^nonisolated final class DeviceStream {$/,/^}$/d' "$source_dir/DeviceStream.swift" > "$scratch/DeviceStream.swift"
sed '/^nonisolated func audioDevices()/,/^}$/d' "$source_dir/Devices.swift" > "$scratch/Devices.swift"
sed '/^@main$/d' diagnostics/mandarin.swift > "$scratch/Speech.swift"
if grep -q 'AudioDeviceStart(' "$scratch/DeviceStream.swift"; then exit 2; fi
swiftc -parse-as-library -O -target arm64-apple-macosx26.0 -swift-version 6 \
  -DRECOVERY -I Sherpa -L ../models/Recovery -lsherpa-onnx-c-api \
  -Xlinker -rpath -Xlinker "$PWD/../models/Recovery" \
  diagnostics/simulate.swift "$scratch"/*.swift \
  "$source_dir"/{AudioTransport,EchoCanceler,Enhancer,Log,Pipeline,SampleRing,SpeakerPresence,SpeakerProfile,StudioPolish,SystemAudioTap,TakeRecorder}.swift \
  "$source_dir"/Recovery/*.swift -o "$scratch/simulate"
"$scratch/simulate" "${MODEL:-/Applications/CleanMyMic.app/Contents/Resources/CleanMyMicStudio.mlmodelc}" \
  "${VOXLOCK:-$PWD/../models/VoxLock}" "$scratch"
