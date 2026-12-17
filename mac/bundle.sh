#!/bin/sh
# ./bundle.sh          -> build/CleanMyMic.app
# ./bundle.sh install  -> install the verified build and launch it (quit the app first)
# ./build-local.sh     -> separate, ad-hoc signed build using an installed Studio model
set -eu
unset CDPATH
cd -P "$(dirname "$0")"
fail() { echo "$*" >&2; exit 1; }
check_tree() {
  test -d "$1" && test ! -L "$1" || fail "Expected a directory: $1"
  unusual=$(find "$1" ! -type d ! -type f -print -quit)
  test -z "$unusual" || fail "Unexpected file type: $unusual"
}

stage_voxlock() {
  test -n "$recovery" || fail "VoxLock requires Recovery."
  directory="$resources/VoxLock"
  mkdir "$directory"
  for model_file in voxlock_enroll.onnx voxlock_chunk_int8_full.onnx; do
    test -f "$voxlock/$model_file" && test ! -L "$voxlock/$model_file" ||
      fail "Expected a regular VoxLock model file: $model_file"
    cp -P "$voxlock/$model_file" "$directory/"
  done
  # Verify the exact staged bytes, not a potentially mutable source directory.
  check_tree "$directory"
  cp Sherpa/VoxLock-SHA256SUMS.txt "$directory/SHA256SUMS.txt"
  (cd "$directory" && shasum -a 256 -c SHA256SUMS.txt)
  cp Sherpa/VoxLock-NOTICE.txt "$directory/NOTICE.txt"
  # Recovery's pinned notice contains the complete, unmodified Apache 2.0 text.
  cp "$recovery/Notices/sherpa-onnx-2.0.4.txt" "$directory/LICENSE.txt"
}

action=${1:-build}
voxlock=''
name=CleanMyMic
executable=CleanMyMic
identifier=dev.vaze.CleanMyMic
case "$action" in
  --local)
    [ "$#" = 3 ] || [ "$#" = 4 ] || fail "Use ./build-local.sh for a local build."
    original=$2
    recovery=$3
    voxlock=${4:-}
    name='CleanMyMic Local'
    executable=CleanMyMicLocal
    identifier=io.github.alfredog0.CleanMyMicLocal
    check_tree "$original"
    codesign --verify --strict --deep -R='anchor apple generic and identifier "dev.vaze.CleanMyMic" and certificate leaf[subject.OU] = "2FN5ZL5G56"' "$original"
    plist="$original/Contents/Info.plist"
    test "$(plutil -extract CFBundleShortVersionString raw "$plist")" = 0.3.0 &&
      test "$(plutil -extract CFBundleVersion raw "$plist")" = 2 || fail "Expected the official 0.3.0 build 2."
    model="$original/Contents/Resources/CleanMyMicStudio.mlmodelc"
    test -s "$model/model.mil" && test -s "$model/coremldata.bin" || fail "Incomplete Studio model."
    (cd "$model" && echo '19c07fee75f6fb06ecd7cc93500578c0d929f11c3eafa24be908b81fe11c1698  weights/weight.bin' | shasum -a 256 -c -)
    ;;
  build|install)
    [ "$#" -le 1 ] || fail "Usage: $0 [install]"
    model=${MODEL:-../models/CleanMyMicStudio.mlpackage}
    test -d "$model" || fail "Missing Core ML model package: $model"
    recovery="$PWD/../models/Recovery"
    if [ ! -e "$recovery" ] && [ ! -L "$recovery" ]; then recovery=''; fi
    ;;
  *) fail "Usage: $0 [install]" ;;
esac

test ! -L build || fail "Refusing a build directory symlink."
mkdir -p build
work=$(mktemp -d "$PWD/build/.app.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
trap 'exit 1' HUP INT TERM
app="$work/$name.app"
resources="$app/Contents/Resources"
mkdir -p "$app/Contents/MacOS" "$resources"
set -- swift build --jobs 2 --scratch-path "$work/swift" -c release --product CleanMyMic
if [ -n "$recovery" ]; then
  check_tree "$recovery"
  # Check the original archive, never the re-signed dylibs in an installed .app.
  manifest="$PWD/Sherpa/SHA256SUMS.txt"
  (cd "$recovery" && shasum -a 256 -c "$manifest")
  test -s "$recovery/Notices/SOURCES.txt" || fail "Missing Recovery notices."
  # Keep module.modulemap's relative header path valid for custom archive locations.
  mkdir -p "$work/mac/Sherpa" "$work/models/Recovery"
  cp Sherpa/module.modulemap "$work/mac/Sherpa/"
  cp "$recovery/c-api.h" "$work/models/Recovery/"
  set -- "$@" -Xswiftc -DRECOVERY -Xswiftc -I -Xswiftc "$work/mac/Sherpa" \
    -Xlinker -L"$recovery" -Xlinker -lsherpa-onnx-c-api \
    -Xlinker -rpath -Xlinker '@executable_path/../Frameworks'
fi
if [ -n "$voxlock" ]; then stage_voxlock; fi
"$@"
cp "$work/swift/release/CleanMyMic" "$app/Contents/MacOS/$executable"
cp Info.plist "$app/Contents/"
cp AppIcon.icns "$resources/"
if [ "$action" = --local ]; then
  cp -R "$model" "$resources/"
  plist="$app/Contents/Info.plist"
  plutil -replace CFBundleName -string "$name" "$plist"
  plutil -replace CFBundleExecutable -string "$executable" "$plist"
  plutil -replace CFBundleIdentifier -string "$identifier" "$plist"
  plutil -replace CFBundleShortVersionString -string 0.3.0 "$plist"
  plutil -replace CFBundleVersion -string 4 "$plist"
  identity=''
else
  mkdir "$work/model"
  xcrun coremlcompiler compile "$model" "$work/model" >/dev/null
  set -- "$work/model/"*.mlmodelc
  [ "$#" = 1 ] && [ -d "$1" ] || fail "Expected one compiled model."
  mv "$1" "$resources/CleanMyMicStudio.mlmodelc"
  identity=${APPLICATION_IDENTITY:-$(security find-identity -v -p codesigning | awk '/Developer ID Application/ {print $2; exit}')}
fi

if [ -n "$recovery" ]; then
  mkdir -p "$app/Contents/Frameworks" "$resources/Notices"
  cp "$recovery/QuietWords.bin" "$recovery/CAM++.onnx" ../THIRD_PARTY_NOTICES.md ../LICENSE "$resources/"
  cp "$recovery"/Notices/*.txt "$resources/Notices/"
  cp "$recovery/libonnxruntime.dylib" "$recovery/libsherpa-onnx-c-api.dylib" "$app/Contents/Frameworks/"
  for lib in "$app"/Contents/Frameworks/*.dylib; do
    lipo "$lib" -verify_arch arm64
    if [ -n "$identity" ]; then
      codesign --force --options runtime --timestamp --sign "$identity" "$lib"
    else
      codesign --force --timestamp=none --sign - "$lib"
    fi
  done
  otool -L "$app/Contents/MacOS/$executable" | grep -q '@rpath/libsherpa-onnx-c-api.dylib' ||
    fail "Recovery was not linked."
fi
if [ -n "$identity" ]; then
  codesign --force --options runtime --timestamp --entitlements installer/entitlements.plist --sign "$identity" "$app"
else
  if [ "$action" != --local ]; then
    identity=$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')
  fi
  codesign --force --timestamp=none --entitlements installer/entitlements.plist --sign "${identity:--}" "$app"
fi

check_destination() {
  test ! -L "$1" || fail "Refusing a symlink: $1"
  if [ -e "$1" ]; then
    check_tree "$1"
    test "$(plutil -extract CFBundleIdentifier raw "$1/Contents/Info.plist")" = "$identifier" ||
      fail "Refusing to replace an unexpected bundle: $1"
  fi
}

verify_app() {
  check_destination "$1"
  lipo "$1/Contents/MacOS/$executable" -verify_arch arm64
  test -s "$1/Contents/Resources/CleanMyMicStudio.mlmodelc/weights/weight.bin"
  codesign --verify --strict --deep "$1"
  test "$(codesign -d --entitlements - --xml "$1" 2>/dev/null | plutil -extract 'com\.apple\.security\.device\.audio-input' raw -)" = true
  for key in NSMicrophoneUsageDescription NSAudioCaptureUsageDescription; do
    description=$(plutil -extract "$key" raw -expect string "$1/Contents/Info.plist")
    test -n "$description"
  done
}

# Keep the previous bundle on the destination volume until activation succeeds.
publish_app() (
  parent=$1
  destination="$parent/$name.app"
  test ! -L "$parent" && test -d "$parent" || fail "Unexpected destination: $parent"
  check_destination "$destination"
  stage=$(mktemp -d "$parent/.cleanmymic.XXXXXX")
  pending="$stage/$name.app"
  previous="$stage/previous.app"
  candidate_inode=''
  finish() {
    status=$?
    trap - EXIT HUP INT TERM
    if [ "$status" != 0 ]; then
      if [ -n "${candidate_inode:-}" ] && [ "$(stat -f '%d:%i' "$destination" 2>/dev/null || true)" = "$candidate_inode" ]; then
        mv "$destination" "$stage/rejected.app" || exit 1
      fi
      if [ -d "$previous" ]; then
        [ ! -e "$destination" ] && [ ! -L "$destination" ] && mv "$previous" "$destination" ||
          fail "Restore the previous app from $previous"
      fi
    fi
    rm -rf -- "$stage"
    exit "$status"
  }
  trap finish EXIT
  trap 'exit 1' HUP INT TERM
  cp -RP "$2" "$pending"
  verify_app "$pending"
  candidate_inode=$(stat -f '%d:%i' "$pending")
  check_destination "$destination"
  if [ -d "$destination" ]; then mv "$destination" "$previous"; fi
  mv "$pending" "$destination"
  verify_app "$destination"
  if [ "$parent" = /Applications ]; then open "$destination"; fi
)

verify_app "$app"
publish_app "$PWD/build" "$app"
output="$PWD/build/$name.app"
if [ "$action" = install ]; then
  if pgrep -x CleanMyMic >/dev/null; then fail "Quit CleanMyMic before installing."; fi
  publish_app /Applications "$output"
  output=/Applications/CleanMyMic.app
fi
echo "$output"
