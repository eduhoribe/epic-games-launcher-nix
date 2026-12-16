#!@python@
"""Seed a writable AppImage and supervise Epic's own updater and relaunches."""
import ctypes
import fcntl
import os
from pathlib import Path
import subprocess
import shutil
import sys
import signal

from autostart import Autostart, prepare_bridge
import tempfile

SEED = "@seed@"
APPIMAGE_EXEC = "@appimageExec@"
APPIMAGE_NAME = "EpicGamesLauncher-x86_64.AppImage"
PR_SET_CHILD_SUBREAPER = 36


def root():
    return Path(os.environ.get("EGL_NIX_LAUNCHER_ROOT") or
                str(Path(os.environ.get("XDG_DATA_HOME", str(Path.home() / ".local/share")))
                    / "epic-games-launcher")).absolute()


def install(package):
    state = root()
    state.mkdir(parents=True, exist_ok=True)
    with (state / "install.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        destination = state / APPIMAGE_NAME
        # Never replace a self-updated image with the Nix bootstrap, even after
        # a rebuild or rollback. The old Debian installation is left untouched.
        if destination.is_file():
            return
        with package.open("rb") as source:
            header = source.read(20)
        if (header[:7] != b"\x7fELF\x02\x01\x01" or header[8:11] != b"AI\x02"
                or header[18:20] != b"\x3e\x00"):
            raise ValueError("Expected an x86_64 type 2 AppImage")
        with tempfile.TemporaryDirectory(prefix=".install-", dir=state) as temporary:
            staged = Path(temporary) / APPIMAGE_NAME
            shutil.copyfile(package, staged)
            staged.chmod(0o755)
            staged.replace(destination)


def relaunched_pid(binary):
    # The launcher can fork a replacement during self-update. Once the old
    # process exits, Linux reparents the new launcher to this wrapper.
    children = Path(f"/proc/self/task/{os.getpid()}/children").read_text().split()
    for pid in map(int, children):
        try:
            executable = Path(f"/proc/{pid}/exe")
            if os.path.samefile(executable, binary):
                return pid
            # Relaunch can still be in the binfmt extractor or AppRun shell,
            # before exec reaches the new payload. Both keep APPIMAGE pointing
            # at our writable image; a game inheriting it is not a launcher.
            environment = dict(entry.split(b"=", 1) for entry in
                               Path(f"/proc/{pid}/environ").read_bytes().split(b"\0")
                               if b"=" in entry)
            if environment.get(b"APPIMAGE") != os.fsencode(binary):
                continue
            arguments = Path(f"/proc/{pid}/cmdline").read_bytes().split(b"\0")
            appdir = environment.get(b"APPDIR")
            entrypoints = [os.fsencode(binary)]
            if appdir:
                entrypoints.extend(appdir + suffix for suffix in
                                   (b"/AppRun", b"/AppRun.wrapped"))
            if (executable.readlink().name == "EpicGamesLauncher"
                    or any(entry in arguments for entry in entrypoints)):
                return pid
        except (FileNotFoundError, PermissionError, ProcessLookupError):
            continue
    return None


def run(binary, arguments):
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0):
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error))

    def forward(signum, _frame):
        if launcher_pid is not None:
            try:
                os.kill(launcher_pid, signum)
            except ProcessLookupError:
                pass

    with Autostart(root(), executable=binary):
        launcher_pid = os.posix_spawn(APPIMAGE_EXEC, [APPIMAGE_EXEC, binary, *arguments], os.environ,
                                      setsigdef=(signal.SIGPIPE, signal.SIGXFSZ))
        for number in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
            signal.signal(number, forward)
        while launcher_pid is not None:
            pid, status = os.waitpid(-1, 0)
            if pid == launcher_pid:
                returncode = os.waitstatus_to_exitcode(status)
                launcher_pid = relaunched_pid(binary)
        return returncode if returncode >= 0 else 128 - returncode


def main():
    command, *arguments = sys.argv[1:]
    if command == "repair-autostart" and len(arguments) == 1:
        adapter = Autostart(root())
        if adapter.entry.is_file() and not adapter.entry.is_symlink():
            root().mkdir(parents=True, exist_ok=True)
            with (root() / "install.lock").open("a") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                prepare_bridge(root(), arguments[0])
                adapter.repair()
        return 0
    if command == "init" and not arguments:
        install(Path(SEED))
        with (root() / "install.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            if wrapper := os.environ.get("EGL_NIX_WRAPPER"):
                prepare_bridge(root(), wrapper)
        print(root())
        return 0
    if command == "run":
        binary = str(root() / APPIMAGE_NAME)
        # The extractor sets APPDIR to the extracted payload. APPIMAGE must
        # remain the writable image: Epic uses it for update installation and
        # relaunch. Extraction mode also applies to self-update restarts.
        os.environ.pop("APPDIR", None)
        os.environ["APPIMAGE"] = binary
        os.environ["APPIMAGE_EXTRACT_AND_RUN"] = "1"
        return run(binary, arguments)
    raise ValueError("Unknown launcher helper command")


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print(f"Epic launcher: {error}", file=sys.stderr)
        sys.exit(1)
