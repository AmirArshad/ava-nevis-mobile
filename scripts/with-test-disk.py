#!/usr/bin/env python3
"""Runs a command with a folder on a RAM disk for the test files.

    scripts/with-test-disk.py <command> [argument ...]

The tests of AVCaptureTests and AVLibraryTests force their files to disk very
often, and on a real disk they mostly wait. The command finds the folder in
AVANEVIS_TEST_FOLDER, and a simulator test run in TEST_RUNNER_AVANEVIS_TEST_FOLDER.
The disk takes memory only as it is used, and is removed when the command ends,
also when it fails or is stopped. A disk left by a run that was killed outright
is removed by the next run. Without a disk the command runs all the same.
Run it inside with-limit.py, which stops everything that was started here.

AVANEVIS_TEST_DISK=0   no RAM disk
"""
import os
import plistlib
import re
import secrets
import signal
import subprocess
import sys
import tempfile

# In sectors of 512 bytes: 2 GB, of which the tests use about a tenth.
SECTORS = 4 * 1024 * 1024
# The name of the volume says which process made it.
NAME = re.compile(r"avanevis-test-(\d+)-[0-9a-f]+")


def tool(*command: str) -> str:
    """Runs a disk tool in a session of its own, so that stopping the tests does not cut it short."""
    done = subprocess.run(command, capture_output=True, timeout=60, start_new_session=True)
    if done.returncode != 0:
        said = done.stderr.decode(errors="replace").strip() or done.stdout.decode(errors="replace").strip()
        last = said.splitlines()[-1] if said else f"exit {done.returncode}"
        raise OSError(f"{command[0]} {command[1]}: {last}")
    return done.stdout.decode(errors="replace")


def facts(*command: str) -> dict:
    return plistlib.loads(tool(*command).encode())


def running(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except OSError:
        pass
    return True


def remove_left_over() -> None:
    """Removes the disks of runs that are gone. Only a `ram://` image that holds a volume of our name."""
    try:
        images = facts("hdiutil", "info", "-plist")["images"]
    except Exception:
        return
    for image in images:
        if not str(image.get("image-path", "")).startswith("ram://"):
            continue
        devices = [entity.get("dev-entry", "") for entity in image.get("system-entities", [])]
        for device in devices:
            # A look that fails, for a part that is no volume, proves nothing.
            try:
                volume = facts("diskutil", "info", "-plist", device)
                match = NAME.fullmatch(volume.get("VolumeName", ""))
                if not match or running(int(match.group(1))):
                    continue
                store = "/dev/" + volume["APFSPhysicalStores"][0]["APFSPhysicalStore"]
                if store in devices:
                    # Without -force: a disk that something still uses stays.
                    tool("hdiutil", "detach", store)
                    remove_folder(volume.get("MountPoint", ""))
                    break
            except Exception:
                continue


def remove_folder(folder: str) -> None:
    """Removes the folder a disk was mounted on, if it is empty."""
    try:
        os.rmdir(folder)
    except OSError:
        pass


def remove(device: str, folder: str) -> None:
    for force in ((), ("-force",)):
        try:
            tool("hdiutil", "detach", device, *force)
            break
        except (OSError, subprocess.TimeoutExpired) as error:
            problem = error
    else:
        print(f"with-test-disk: the RAM disk {device} is still there, `hdiutil detach -force {device}` removes it ({problem})", file=sys.stderr)
        return
    remove_folder(folder)


def make() -> tuple[str, str]:
    """The device of a new disk and the folder it is mounted on."""
    name = f"avanevis-test-{os.getpid()}-{secrets.token_hex(4)}"
    device = folder = ""
    try:
        words = tool("hdiutil", "attach", "-nomount", f"ram://{SECTORS}").split()
        if not words or not words[0].startswith("/dev/"):
            raise OSError("hdiutil attach: no device")
        device = words[0]
        tool("newfs_apfs", "-v", name, device)
        folder = tempfile.mkdtemp(prefix=name + ".")
        # nobrowse: neither Finder nor Spotlight looks at it.
        tool("diskutil", "mount", "nobrowse", "-mountPoint", folder, name)
    except BaseException:
        if device:
            remove(device, folder)
        raise
    return device, folder


def main() -> int:
    command = sys.argv[1:]
    if not command:
        print("usage: scripts/with-test-disk.py <command> [argument ...]", file=sys.stderr)
        return 2

    # The handler only takes a note, so that no signal can cut the clean-up short.
    received: list[int] = []
    for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, lambda got, _frame: received.append(got))

    disk = None
    environment = dict(os.environ)
    if environment.get("AVANEVIS_TEST_DISK") != "0":
        remove_left_over()
        try:
            disk = make()
        except Exception as error:
            print(f"with-test-disk: no RAM disk, the tests run on the normal disk ({error})", file=sys.stderr)
        else:
            environment["AVANEVIS_TEST_FOLDER"] = disk[1]
            environment["TEST_RUNNER_AVANEVIS_TEST_FOLDER"] = disk[1]
    try:
        if received:
            return 128 + received[0]
        return run(command, environment, received)
    finally:
        if disk:
            remove(*disk)


def run(command: list[str], environment: dict, received: list[int]) -> int:
    try:
        process = subprocess.Popen(command, env=environment)
    except OSError as error:
        print(f"with-test-disk: {command[0]}: {error.strerror}", file=sys.stderr)
        return 127
    waited = 0.0
    passed_on = False
    while True:
        try:
            code = process.wait(0.2)
            break
        except subprocess.TimeoutExpired:
            pass
        if not received:
            continue
        if not passed_on:
            process.send_signal(received[0])
            passed_on = True
        # with-limit.py kills everything 10 seconds after it asks, this script
        # too, and the disk would stay.
        waited += 0.2
        if waited >= 5:
            process.kill()
    if received:
        return 128 + received[0]
    return code if code >= 0 else 128 - code


if __name__ == "__main__":
    sys.exit(main())
