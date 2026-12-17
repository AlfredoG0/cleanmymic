"""Offline macOS packaging regression checks. No app launch, installation or authorization."""

import hashlib
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile
import unittest

HERE = Path(__file__).resolve().parent


def command(*arguments, **options):
    return subprocess.run(arguments, text=True, capture_output=True, check=True, **options)


def replace_once(text, before, after):
    if text.count(before) != 1:
        raise ValueError(f"Unexpected script layout: {before}")
    return text.replace(before, after)


def app_transaction():
    script = (HERE / "bundle.sh").read_text()
    start = script.index("fail() {")
    common = script[start:script.index("case ", start)]
    start = script.index("check_destination() {")
    publish = script[start:script.index('\nverify_app "$app"', start)]
    # Exercise the same verification and rollback, substituting only the launch.
    publish = replace_once(publish, 'if [ "$parent" = /Applications ]; then open "$destination"; fi', '"$test_result"')
    return 'set -eu\ntest_result=$3\n' + common + publish + '\npublish_app "$1" "$2"\n'


def driver_transaction():
    script = (HERE / "driver/install.sh").read_text()
    transaction = script.split("cat <<'TRANSACTION'\n", 1)[1].split("\nTRANSACTION\n", 1)[0]
    transaction = replace_once(transaction, "hal=/Library/Audio/Plug-Ins/HAL", "hal=$4")
    transaction = replace_once(transaction, 'chown -RP root:wheel "$pending"', ":")
    return replace_once(transaction, "killall -9 coreaudiod", '"$5"')


class PackagingChecks(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="cleanmymic test ")
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve()
        self.destination = self.root / "destination"
        self.destination.mkdir()
        self.binary = self.root / "example"
        command("clang", "-arch", "arm64", "-x", "c", "-", "-o", self.binary, input="int main(void) { return 0; }")

    def fixture(self, kind, marker):
        bundle = self.root / marker / f"CleanMyMic.{kind}"
        contents = bundle / "Contents"
        (contents / "MacOS").mkdir(parents=True)
        shutil.copyfile(self.binary, contents / "MacOS/CleanMyMic")
        (contents / "MacOS/CleanMyMic").chmod(0o755)
        metadata = plistlib.loads((HERE / "Info.plist").read_bytes())
        if kind == "driver":
            metadata.update(CFBundleIdentifier="dev.vaze.CleanMyMic.driver", CFBundlePackageType="BNDL")
        weights = contents / "Resources/CleanMyMicStudio.mlmodelc/weights"
        weights.mkdir(parents=True)
        (weights / "weight.bin").write_text(marker)
        (contents / "Info.plist").write_bytes(plistlib.dumps(metadata))
        command("codesign", "--force", "--sign", "-", "--entitlements", HERE / "installer/entitlements.plist", bundle)
        return bundle

    def exercise(self, kind):
        source = self.fixture(kind, "new")
        target = self.destination / source.name
        old = self.fixture(kind, "old")
        old.rename(target)
        original_inode = target.stat().st_ino
        if kind == "app":
            transaction = app_transaction()
            arguments = [self.destination, source]
            rename_step = 'mv "$pending" "$destination"'
        else:
            transaction = driver_transaction()
            signature = command("codesign", "-d", "--verbose=4", source).stderr
            digest = re.search(r"^CandidateCDHashFull sha256=(\w+)$", signature, re.MULTILINE).group(1)
            arguments = ["install", source, digest, self.destination]
            rename_step = 'mv "$pending" "$target"'

        def simulate(script=transaction, args=arguments, *, activation="true", success=False):
            for forbidden in ("/Applications", "/Library/Audio", "osascript", "killall", "chown", "open "):
                self.assertNotIn(forbidden, script)
            result = subprocess.run(
                ["/bin/sh", "-c", script, "test", *args, activation],
                text=True, capture_output=True, cwd=self.root,
            )
            self.assertEqual(result.returncode == 0, success, result.stderr)
            self.assertFalse(list(self.destination.glob(".cleanmymic.*")))
            if not success:
                self.assertEqual(target.stat().st_ino, original_inode)
                self.assertEqual((target / "Contents/Resources/CleanMyMicStudio.mlmodelc/weights/weight.bin").read_text(), "old")

        simulate(activation="false")
        simulate(replace_once(transaction, rename_step, "false"))
        if kind == "driver":
            simulate(args=["install", source, "wrong-hash", self.destination])
            simulate(args=["remove", "", "", self.destination], activation="false")
        target.rename(old)
        target.symlink_to(old)
        simulate()
        self.assertTrue(target.is_symlink())
        target.unlink()
        old.rename(target)
        metadata = target / "Contents/Info.plist"
        original = metadata.read_bytes()
        metadata.write_bytes(plistlib.dumps(dict(CFBundleIdentifier="unexpected")))
        simulate()
        metadata.write_bytes(original)
        with (source / "Contents/Resources/CleanMyMicStudio.mlmodelc/weights/weight.bin").open("ab") as file:
            file.write(b"corrupt")
        simulate()
        (source / "Contents/Resources/CleanMyMicStudio.mlmodelc/weights/weight.bin").write_text("new")
        simulate(success=True)
        self.assertEqual((target / "Contents/Resources/CleanMyMicStudio.mlmodelc/weights/weight.bin").read_text(), "new")
        if kind == "driver":
            simulate(args=["remove", "", "", self.destination], success=True)
            self.assertFalse(target.exists())

    def test_app(self):
        self.exercise("app")

    def test_driver(self):
        self.exercise("driver")

    def test_voxlock_options(self):
        # Replace the compiler entrypoint with an argument recorder.
        local = self.root / "build-local.sh"
        shutil.copy2(HERE / "build-local.sh", local)
        recorder = self.root / "bundle.sh"
        recorder.write_text("#!/bin/sh\nprintf '%s\\n' \"$@\"\n")
        recorder.chmod(0o755)
        base = [local, "--source-app", self.root]
        recovery = ["--recovery", self.root]
        voxlock = ["--voxlock", self.root]
        arguments = command(*base, *recovery, *voxlock).stdout.splitlines()
        self.assertEqual(arguments, ["--local", str(self.root), str(self.root), str(self.root)])
        self.assertEqual(command(*base, *recovery).stdout.splitlines()[-1], "")
        for options in (
            ["--base-only", *voxlock], [*voxlock, "--base-only"], [*voxlock, *voxlock],
            ["--voxlock"], [*recovery, "--voxlock", self.root / "missing"],
        ):
            result = subprocess.run([*base, *options], capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(result.stdout)

    def test_voxlock_resources(self):
        # Tiny deterministic fixtures exercise staging without downloading model weights.
        script = (HERE / "bundle.sh").read_text()
        helpers = script[script.index("fail() {"):script.index("action=")]
        stage = 'set -eu\nresources=$1\nrecovery=$2\nvoxlock=$3\n' + helpers + 'stage_voxlock\n'
        models = self.root / "model files"
        models.mkdir()
        notices = self.root / "Notices"
        notices.mkdir()
        (notices / "sherpa-onnx-2.0.4.txt").write_text("example license")
        metadata = self.root / "Sherpa"
        metadata.mkdir()
        shutil.copy(HERE / "Sherpa/VoxLock-NOTICE.txt", metadata)
        names = ["voxlock_enroll.onnx", "voxlock_chunk_int8_full.onnx"]
        checksums = [f"{hashlib.sha256(name.encode()).hexdigest()}  {name}\n" for name in names]
        (metadata / "VoxLock-SHA256SUMS.txt").write_text("".join(checksums))
        (models / "unrequested.onnx").write_text("ignore")
        arguments = ["/bin/sh", "-c", stage, "test", self.destination, self.root, models]
        for name in names:
            (models / name).write_text(name)
        command(*arguments, cwd=self.root)
        staged = self.destination / "VoxLock"
        self.assertEqual({item.name for item in staged.iterdir()}, {*names, "NOTICE.txt", "LICENSE.txt", "SHA256SUMS.txt"})
        self.assertEqual((staged / "LICENSE.txt").read_text(), "example license")
        shutil.rmtree(staged)

        def expect_failure():
            result = subprocess.run(arguments, cwd=self.root, capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            if staged.exists():
                shutil.rmtree(staged)

        arguments[-2] = ""
        expect_failure()
        arguments[-2] = self.root
        for name in names:
            model = models / name
            model.unlink()
            expect_failure()
            model.symlink_to(models / "unrequested.onnx")
            expect_failure()
            model.unlink()
            model.write_text("corrupt")
            expect_failure()
            model.write_text(name)

    def test_checkout_edits_are_preserved(self):
        # Git can report a clean checkout even with assume-unchanged files.
        script = (HERE / "driver/build.sh").read_text()
        start = script.index("# The installer archives")
        end = script.index("# Release source archives", start)
        source_checks = script[start:end]
        self.assertNotIn("checkout -q", source_checks)
        self.assertNotIn("fetch ", source_checks)
        shell = """set -eu
fail() { echo "$*" >&2; exit 1; }
REV=fixture
work=$1
git() {
  case "$1:$2" in
    rev-parse:HEAD) echo "$REV" ;;
    diff:*) return 0 ;;
    show:HEAD:BlackHole/BlackHole.c) echo '= kAudioDeviceTransportTypeVirtual;' ;;
    show:HEAD:BlackHole/BlackHole.icns) echo original ;;
    *) exit 10 ;;
  esac
}
""" + source_checks
        build = self.root / "mac/driver/build"
        folder = build / "BlackHole/BlackHole"
        folder.mkdir(parents=True)
        (folder.parent / ".git").mkdir()
        (self.root / "mac/AppIcon.icns").write_text("new icon")
        source = folder / "BlackHole.c"
        icon = folder / "BlackHole.icns"
        source.write_text("= kAudioDeviceTransportTypeVirtual;\n")
        icon.write_text("custom icon")
        result = subprocess.run(["/bin/sh", "-c", shell, "test", self.root], cwd=build, capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(icon.read_text(), "custom icon")
        self.assertEqual(source.read_text(), "= kAudioDeviceTransportTypeVirtual;\n")
        icon.write_text("original\n")
        for _ in range(2):
            command("/bin/sh", "-c", shell, "test", self.root, cwd=build)
            self.assertEqual(source.read_text(), "= kAudioDeviceTransportTypeUSB;\n")
            self.assertEqual(icon.read_text(), "new icon")
        source.write_text("custom driver")
        result = subprocess.run(["/bin/sh", "-c", shell, "test", self.root], cwd=build, capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(source.read_text(), "custom driver")

    def test_syntax(self):
        for name in ("build-local.sh", "bundle.sh", "driver/build.sh", "driver/install.sh"):
            command("/bin/sh", "-n", HERE / name)
        script = (HERE / "driver/install.sh").read_text()
        applescript = script.split("<<'APPLESCRIPT'\n", 1)[1].split("\nAPPLESCRIPT", 1)[0]
        command("osacompile", "-o", self.root / "check.scpt", "-", input=applescript)


if __name__ == "__main__":
    unittest.main()
