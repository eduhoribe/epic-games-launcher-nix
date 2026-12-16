"""Integration tests for local installation; no GUI or network required.

Run: python3 tests/test_launcher.py /nix/store/...-user-updater/libexec/launcher.py
"""
import concurrent.futures
import os
import re
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
import time

INSTALLED_HELPER = Path(sys.argv.pop(1)).resolve()
# Drive supervision with a small executable fixture, bypassing SquashFS only
# in this test copy. Image decoding is checked with the real runtime separately.
TEST_RUNTIME = tempfile.TemporaryDirectory(prefix="epic-test-runtime-")
HELPER = Path(TEST_RUNTIME.name) / "launcher.py"
dispatch = Path(TEST_RUNTIME.name) / "dispatch"
dispatch.write_text('#!' + shutil.which("bash") + '\nexec "$@"\n')
dispatch.chmod(0o755)
HELPER.write_text(re.sub(r'^APPIMAGE_EXEC = .*$', 'APPIMAGE_EXEC = ' + repr(str(dispatch)),
                         INSTALLED_HELPER.read_text(), flags=re.MULTILINE))
HELPER.chmod(0o755)
shutil.copyfile(INSTALLED_HELPER.parent / "autostart.py", HELPER.parent / "autostart.py")
sys.path.insert(0, str(HELPER.parent))
from autostart import Autostart, desktop_quote, prepare_bridge
from launcher import APPIMAGE_NAME, SEED, install


class UserUpdates(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="epic-user-tests-")
        self.work = Path(self.temporary.name)
        # Exercise AppImage, state, and restart paths containing spaces.
        self.state = self.work / "user data"
        self.env = dict(os.environ, APPDIR="/inherited/outer-AppImage",
                        EGL_NIX_LAUNCHER_ROOT=str(self.state),
                        XDG_CONFIG_HOME=str(self.work / "config"),
                        EGL_NIX_WRAPPER="/runtime with spaces/bin/epic-games-launcher")
        self.binary = self.state / APPIMAGE_NAME

    def tearDown(self):
        self.temporary.cleanup()

    def call(self, *args, check=True):
        return subprocess.run([str(HELPER), *map(str, args)], env=self.env,
                              capture_output=True, text=True, check=check)

    def fixture(self):
        # Stand in for the AppImage runtime with an executable we can drive
        # without a display. Replacement by rename models the upstream updater.
        staged = self.work / "replacement"
        shutil.copyfile(shutil.which("bash"), staged)
        staged.chmod(0o755)
        staged.replace(self.binary)

    def test_update_is_preserved_by_bootstrap_and_is_writable(self):
        self.call("init")
        self.assertEqual(self.binary.read_bytes(), Path(SEED).read_bytes())
        self.assertTrue(os.access(self.binary, os.W_OK | os.X_OK))
        self.fixture()
        updated = self.binary.read_bytes()
        self.call("init")
        self.assertEqual(self.binary.read_bytes(), updated)
        result = self.call("run", "-c", 'printf "%s\\n" "$APPIMAGE" "$APPIMAGE_EXTRACT_AND_RUN" "${APPDIR-unset}" "$1"',
                           "fixture", "argument with spaces")
        self.assertEqual(result.stdout.splitlines(), [str(self.binary), "1", "unset", "argument with spaces"])
        self.assertFalse((self.work / "config/autostart/epic-games-launcher.desktop").exists())
        self.assertTrue((self.state / "launch").is_file())

    def test_migrates_debian_installation_without_touching_it(self):
        previous = self.state / "installation/usr/bin/EpicGamesLauncher"
        previous.parent.mkdir(parents=True)
        previous.write_text("previous Debian installation")
        self.call("init")
        self.assertEqual(self.binary.read_bytes(), Path(SEED).read_bytes())
        self.assertEqual(previous.read_text(), "previous Debian installation")

    def test_invalid_seed_does_not_leave_partial_installation(self):
        import unittest.mock
        invalid = self.work / "invalid.AppImage"
        invalid.write_bytes(b"not an AppImage")
        with unittest.mock.patch.dict(os.environ, self.env):
            with self.assertRaises(ValueError):
                install(invalid)
        self.assertFalse(self.binary.exists())
        self.assertEqual(list(self.state.glob(".install-*")), [])

    def test_concurrent_first_launch_is_safe(self):
        with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
            results = list(pool.map(lambda _: self.call("init"), range(3)))
        self.assertTrue(self.binary.is_file())
        self.assertEqual({result.stdout.strip() for result in results}, {str(self.state)})
        self.assertEqual(list(self.state.glob(".install-*")), [])

    def test_bridge_uses_installed_runtime_and_preserves_arguments(self):
        self.call("init")
        bridge = self.state / "launch"
        self.assertTrue(os.access(bridge, os.X_OK))
        commands = self.work / "commands"
        commands.mkdir()
        installed = commands / "epic-games-launcher"
        installed.write_text('#!/bin/sh\nprintf "%s\\n" "$@"\n')
        installed.chmod(0o755)
        result = subprocess.check_output([str(bridge), "--autostart", "argument with spaces"],
                                         env=dict(self.env, PATH=str(commands)), text=True)
        self.assertEqual(result.splitlines(), ["--autostart", "argument with spaces"])

    def test_bridge_falls_back_to_last_runtime_without_installed_command(self):
        self.state.mkdir(parents=True)
        fallback = self.work / "runtime with spaces"
        fallback.write_text('#!/bin/sh\nprintf "%s\\n" "$@"\n')
        fallback.chmod(0o755)
        bridge = prepare_bridge(self.state, str(fallback))
        result = subprocess.check_output([str(bridge), "--autostart", "epic://test"],
                                         env=dict(self.env, PATH="/nonexistent"), text=True)
        self.assertEqual(result.splitlines(), ["--autostart", "epic://test"])

    def test_autostart_enable_disable_and_reenable_remain_app_owned(self):
        self.call("init")
        # Pass the config location explicitly without changing the host environment.
        adapter = Autostart(self.state, executable=str(self.binary), config_home=self.env["XDG_CONFIG_HOME"])
        raw = "[Desktop Entry]\nType=Application\nExec=" + desktop_quote(self.binary) + ' --autostart "a b" %u\nHidden=false\n'
        expected = raw.replace(desktop_quote(self.binary), desktop_quote(self.state / "launch"))

        def wait_for_expected():
            deadline = time.monotonic() + 3
            while time.monotonic() < deadline:
                if adapter.entry.read_text() == expected:
                    return
                time.sleep(0.01)
            self.fail("Autostart entry was not adapted")

        with adapter:
            self.assertFalse(adapter.entry.exists())
            adapter.entry.write_text(raw)
            wait_for_expected()
            self.assertFalse(adapter.entry.is_symlink())
            adapter.entry.unlink()
            time.sleep(0.15)
            self.assertFalse(adapter.entry.exists())
            # Also handle the app replacing its entry by rename.
            temporary = adapter.directory / "entry.tmp"
            temporary.write_text(raw)
            temporary.replace(adapter.entry)
            wait_for_expected()
            adapter.entry.unlink()
        self.assertFalse(adapter.entry.exists())

    def test_autostart_migrates_existing_entry_but_leaves_other_commands(self):
        adapter = Autostart(self.state, config_home=self.env["XDG_CONFIG_HOME"])
        adapter.directory.mkdir(parents=True)
        # Migrate both previous Debian paths and current AppImage commands.
        for executable in (self.binary,
                           self.state / "installation/usr/bin/EpicGamesLauncher",
                           Path("/usr/epic-games-launcher/installation/usr/bin/EpicGamesLauncher")):
            adapter.entry.write_text("[Desktop Entry]\nExec=" + str(executable) + " --autostart\n")
            adapter.repair()
            self.assertEqual(adapter.entry.read_text(), "[Desktop Entry]\nExec=" +
                             desktop_quote(self.state / "launch") + " --autostart\n")
        other = "[Desktop Entry]\nExec=/some/other/launcher --autostart\nHidden=true\n"
        adapter.entry.write_text(other)
        adapter.repair()
        self.assertEqual(adapter.entry.read_text(), other)

    def test_activation_repairs_direct_login_without_installing_appimage(self):
        args = ("repair-autostart", self.env["EGL_NIX_WRAPPER"])
        self.call(*args)
        self.assertFalse(self.state.exists())
        entry = Path(self.env["XDG_CONFIG_HOME"]) / "autostart/epic-games-launcher.desktop"
        entry.parent.mkdir(parents=True)
        entry.write_text(f"[Desktop Entry]\nExec={self.binary} --autostart\nHidden=true\n")
        self.call(*args)
        self.call(*args)
        bridge = self.state / "launch"
        self.assertTrue(os.access(bridge, os.X_OK))
        self.assertEqual(entry.read_text(),
                         f"[Desktop Entry]\nExec={desktop_quote(bridge)} --autostart\nHidden=true\n")
        self.assertFalse(self.binary.exists())

    def test_autostart_is_repaired_after_launcher_restarts(self):
        self.call("init")
        self.fixture()
        entry = Path(self.env["XDG_CONFIG_HOME"]) / "autostart/epic-games-launcher.desktop"
        successor = self.work / "successor"
        successor.write_text(
            'while kill -0 "$1" 2>/dev/null; do sleep 0.01; done\n'
            'printf "[Desktop Entry]\\nExec=%s --autostart\\n" "$2" > "$3"\n'
            'exit 7\n'
        )
        result = self.call(
            "run", "-c", '"$1" "$2" "$$" "$1" "$3" &', "original",
            self.binary, successor, entry, check=False,
        )
        self.assertEqual(entry.read_text(), "[Desktop Entry]\nExec=" +
                         desktop_quote(self.state / "launch") + " --autostart\n")
        self.assertEqual(result.returncode, 7, result.stderr)

    def test_restart_with_new_extracted_binary_is_supervised(self):
        self.call("init")
        self.fixture()
        extracted = self.work / "new appdir/usr/bin/EpicGamesLauncher"
        extracted.parent.mkdir(parents=True)
        shutil.copyfile(shutil.which("bash"), extracted)
        extracted.chmod(0o755)
        successor = self.work / "new launcher"
        successor.write_text(
            'touch "$2"\n'
            'while kill -0 "$1" 2>/dev/null; do sleep 0.01; done\n'
            'sleep 0.1\n'
            'exit 9\n')
        # The new launcher's inode differs from both the image and old payload.
        result = self.call("run", "-c",
                           '"$1" "$2" "$$" "$3" & while [ ! -f "$3" ]; do sleep 0.01; done',
                           "original", extracted, successor, self.work / "ready", check=False)
        self.assertEqual(result.returncode, 9, result.stderr)

    def test_restart_through_appimage_extractor_is_supervised(self):
        self.call("init")
        self.fixture()
        extractor = self.work / "appimage extractor"
        # A script interpreter has a different inode and name from the image.
        extractor.write_text(
            '#!' + shutil.which("bash") + '\n'
            'touch "$2"\n'
            'while kill -0 "$3" 2>/dev/null; do sleep 0.01; done\n'
            'exit 11\n')
        extractor.chmod(0o755)
        result = self.call("run", "-c",
                           '\"$1\" \"$APPIMAGE\" \"$2\" \"$$\" & while [ ! -f \"$2\" ]; do sleep 0.01; done',
                           "original", extractor, self.work / "ready", check=False)
        self.assertEqual(result.returncode, 11, result.stderr)



if __name__ == "__main__":
    unittest.main()
