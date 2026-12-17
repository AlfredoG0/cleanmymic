#!/bin/bash
# Run from any directory. Example: FRAMES=2000 ROUNDS=4 bash mac/bench-dsp/run.sh
set -euo pipefail
cd "$(dirname "$0")/../.."
model="${MODEL:-/Applications/CleanMyMic.app/Contents/Resources/CleanMyMicStudio.mlmodelc}"
revision="${BASE:-e951757}"
frames="${FRAMES:-1200}"
rounds="${ROUNDS:-2}"
profile="${PROFILE:-default}"
[[ -d "$model" && "$model" == *.mlmodelc ]] || { echo "Set MODEL to a local .mlmodelc" >&2; exit 1; }
[[ "$profile" == default || "$profile" == polish || "$profile" == resume || "$profile" == all ]] || { echo "Expected PROFILE=default, polish, resume or all" >&2; exit 1; }
[[ "$frames" =~ ^[1-9][0-9]*$ && "$rounds" =~ ^[1-9][0-9]*$ ]] || { echo "FRAMES and ROUNDS must be positive integers" >&2; exit 1; }
scratch="$(mktemp -d "${TMPDIR:-/tmp}/cleanmymic-dsp.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
sources=mac/Sources/CleanMyMic
git archive "$revision" "$sources/Enhancer.swift" "$sources/StudioPolish.swift" "$sources/Recovery" | tar -x -C "$scratch"
flags=(-O -whole-module-optimization -swift-version 6 -default-isolation MainActor -target "$(uname -m)-apple-macosx15.0")
build() {
    local folder="$1" name="$2"
    xcrun swiftc "${flags[@]}" -enable-testing -emit-library -emit-module -module-name "$name" \
        -emit-module-path "$scratch/$name.swiftmodule" "$folder/Enhancer.swift" \
        "$folder/StudioPolish.swift" "$folder"/Recovery/*.swift -o "$scratch/lib$name.dylib"
}
build "$scratch/$sources" Baseline
build "$sources" Candidate
xcrun swiftc "${flags[@]}" -I "$scratch" -L "$scratch" -lBaseline -lCandidate mac/bench-dsp/main.swift -o "$scratch/bench"
profiles=("$profile")
if [[ "$profile" == all ]]; then profiles=(default polish resume); fi
for scenario in "${profiles[@]}"; do
    for (( round=1; round<=rounds; round++ )); do
        "$scratch/bench" "$model" "$frames" "$scenario" "$round"
    done
done
