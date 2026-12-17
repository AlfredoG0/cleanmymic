#!/bin/sh
# Builds the CleanMyMic virtual mic: BlackHole (GPL-3.0, (c) Existential Audio, github.com/ExistentialAudio/BlackHole)
# under our name, at a pinned commit. A separate program from the app (MIT), which only talks to it through Core Audio.
# ./build.sh -> build/CleanMyMic.driver, then ./install.sh
#
# What differs from BlackHole, all below:
#   a mic called CleanMyMic with no output, and a hidden output behind it that only the app writes to
#   48 kHz only, no volume control (call apps ride mic volume)
#   it reports USB, not virtual: some apps hide virtual mics (eqMac does the same)
set -eu
unset CDPATH
cd -P "$(dirname "$0")"
REV=574029f0d3175ccf29a826d74be4da3967b1cb92
fail() { echo "$*" >&2; exit 1; }
test ! -L build || fail "Refusing a build directory symlink."
mkdir -p build
cd -P build
output="$PWD/CleanMyMic.driver"
work=$(mktemp -d "$PWD/.driver.XXXXXX")
previous="$work/previous.driver"
candidate_inode=''
finish() {
  status=$?
  trap - EXIT HUP INT TERM
  if [ "$status" != 0 ]; then
    if [ -n "$candidate_inode" ] && [ "$(stat -f '%d:%i' "$output" 2>/dev/null || true)" = "$candidate_inode" ]; then
      mv "$output" "$work/rejected.driver" || exit 1
    fi
    if [ -d "$previous" ]; then
      [ ! -e "$output" ] && [ ! -L "$output" ] && mv "$previous" "$output" ||
        fail "Restore the previous driver from $previous"
    fi
  fi
  rm -rf -- "$work"
  exit "$status"
}
trap finish EXIT
trap 'exit 1' HUP INT TERM

test ! -L BlackHole || fail "Refusing a BlackHole symlink."
if [ ! -e BlackHole ]; then
  git init -q "$work/checkout"
  git -C "$work/checkout" fetch -q --depth 1 https://github.com/ExistentialAudio/BlackHole "$REV"
  git -C "$work/checkout" checkout -q --detach "$REV"
  mv "$work/checkout" BlackHole
fi
# The installer archives the tracked files from this checkout. Only apply our
# two reproducible edits to pristine files, never reset a developer's changes.
source_dir="$PWD/BlackHole"
unusual=$(find "$source_dir" ! -type d ! -type f -print -quit)
test -z "$unusual" || fail "Unexpected file type: $unusual"
driver_source=BlackHole/BlackHole.c
driver_icon=BlackHole/BlackHole.icns
if [ -e "$source_dir/.git" ]; then
  (
    cd "$source_dir"
    test "$(git rev-parse HEAD)" = "$REV" || fail "Unexpected BlackHole revision."
    git diff --quiet --cached && git diff --quiet -- . ":(exclude)$driver_source" ":(exclude)$driver_icon" ||
      fail "Local BlackHole changes detected. Leaving the checkout untouched."
    git show "HEAD:$driver_source" > "$work/original.c"
    git show "HEAD:$driver_icon" > "$work/original.icns"
    sed 's/= kAudioDeviceTransportTypeVirtual;/= kAudioDeviceTransportTypeUSB;/' "$work/original.c" > "$work/patched.c"
    cp ../../../AppIcon.icns "$work/BlackHole.icns"
    # Compare bytes even if git was told to assume an edited file is unchanged.
    cmp -s "$work/original.c" "$driver_source" || cmp -s "$work/patched.c" "$driver_source" ||
      fail "Unexpected local changes to $driver_source. Leaving the checkout untouched."
    cmp -s "$work/original.icns" "$driver_icon" || cmp -s "$work/BlackHole.icns" "$driver_icon" ||
      fail "Unexpected local changes to $driver_icon. Leaving the checkout untouched."
    cmp -s "$work/patched.c" "$driver_source" || mv "$work/patched.c" "$driver_source"
    cmp -s "$work/BlackHole.icns" "$driver_icon" || mv "$work/BlackHole.icns" "$driver_icon"
  )
fi
# Release source archives already include these edits and have no Git metadata.
grep -q '= kAudioDeviceTransportTypeUSB;' "$source_dir/$driver_source" ||
  fail "Missing USB transport patch."
cmp -s "$source_dir/$driver_icon" ../../AppIcon.icns || fail "Unexpected driver icon."
xcodebuild -project "$source_dir/BlackHole.xcodeproj" -target BlackHole -configuration Release -quiet -jobs 2 \
  OBJROOT="$work/obj" SYMROOT="$work/products" CONFIGURATION_BUILD_DIR="$work/out" \
  PRODUCT_NAME=CleanMyMic PRODUCT_BUNDLE_IDENTIFIER=dev.vaze.CleanMyMic.driver \
  CODE_SIGNING_ALLOWED=NO GCC_PREPROCESSOR_DEFINITIONS='$GCC_PREPROCESSOR_DEFINITIONS
  kDriver_Name=\"CleanMyMic\" kPlugIn_BundleID=\"dev.vaze.CleanMyMic.driver\" kManufacturer_Name=\"CleanMyMic\"
  kHas_Driver_Name_Format=false kDevice_Name=\"CleanMyMic\" kDevice2_Name=\"CleanMyMicCable\"
  kDevice_HasOutput=false kDevice2_HasInput=false kDevice2_HasOutput=true kDevice2_IsHidden=true
  kSampleRates=48000 kEnableVolumeControl=false'
# Give the plug-in its own id so it can live beside BlackHole.
driver="$work/out/CleanMyMic.driver"
plist="$driver/Contents/Info.plist"
sed -i '' 's/e395c745-4eea-4d94-bb92-46224221047c/3dacaa64-832f-4c78-b018-5d1886119242/' "$plist"
test "$(plutil -extract CFBundleIdentifier raw "$plist")" = dev.vaze.CleanMyMic.driver
test "$(plutil -extract CFPlugInFactories.3dacaa64-832f-4c78-b018-5d1886119242 raw "$plist")" = BlackHole_Create
lipo "$driver/Contents/MacOS/CleanMyMic" -verify_arch arm64
identity=$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')
codesign --force --sign "${identity:--}" "$driver"
codesign --verify --deep --strict "$driver"
test ! -L "$output" || fail "Refusing a driver symlink."
candidate_inode=$(stat -f '%d:%i' "$driver")
if [ -e "$output" ]; then
  unusual=$(find "$output" ! -type d ! -type f -print -quit)
  test -z "$unusual" || fail "Unexpected file type: $unusual"
  test "$(plutil -extract CFBundleIdentifier raw "$output/Contents/Info.plist")" = dev.vaze.CleanMyMic.driver ||
    fail "Refusing to replace an unexpected driver."
  mv "$output" "$previous"
fi
mv "$driver" "$output"
codesign --verify --deep --strict "$output"
echo "$output"
