#!/bin/bash
# Release tests with the same optional libraries and real models as the local app.
# No hardware access, recording, download, privilege prompt or app launch.
set -euo pipefail
cd "$(dirname "$0")/.."
export CLEANMYMIC_TEST_MODEL="${CLEANMYMIC_TEST_MODEL:-/Applications/CleanMyMic.app/Contents/Resources/CleanMyMicStudio.mlmodelc}"
export CLEANMYMIC_TEST_VOXLOCK="${CLEANMYMIC_TEST_VOXLOCK:-$PWD/models/VoxLock}"
sherpa="$PWD/mac/Sherpa"
runtime="$PWD/models/Recovery"
test -d "$CLEANMYMIC_TEST_MODEL"
(cd "$runtime" && shasum -a 256 -c "$sherpa/SHA256SUMS.txt")
(cd "$CLEANMYMIC_TEST_VOXLOCK" && shasum -a 256 -c "$sherpa/VoxLock-SHA256SUMS.txt")
swift test --package-path mac --scratch-path "$PWD/mac/.build/with-recovery" -c release --jobs 2 \
  -Xswiftc -DRECOVERY -Xswiftc -I -Xswiftc "$sherpa" \
  -Xlinker -L"$runtime" -Xlinker -lsherpa-onnx-c-api \
  -Xlinker -rpath -Xlinker "$runtime" "$@"
