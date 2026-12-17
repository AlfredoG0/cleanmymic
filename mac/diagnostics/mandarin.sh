#!/bin/bash
set -eo pipefail
cd "$(dirname "$0")/.."
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
source_dir=Sources/CleanMyMic
flags=()
if [[ -n "${VOXLOCK:-}" ]]; then
  flags=(-DRECOVERY -I Sherpa -L ../models/Recovery -lsherpa-onnx-c-api
         -Xlinker -rpath -Xlinker "$PWD/../models/Recovery")
fi
swiftc "${flags[@]}" -parse-as-library -O -target arm64-apple-macosx26.0 -swift-version 6 \
  diagnostics/mandarin.swift "$source_dir"/{AudioTransport,DeviceStream,Devices,EchoCanceler,Enhancer,Log,SampleRing,SpeakerPresence,SpeakerProfile,StudioPolish}.swift \
  "$source_dir"/Recovery/*.swift -o "$scratch/mandarin"
for corpus in ${CORPUS:-default}; do
  CORPUS="$corpus" "$scratch/mandarin" "${MODEL:-/Applications/CleanMyMic.app/Contents/Resources/CleanMyMicStudio.mlmodelc}"
done
