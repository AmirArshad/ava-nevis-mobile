#!/usr/bin/env python3
"""Runs a command with a folder on a RAM disk for the test files.

    scripts/with-test-disk.py <command> [argument ...]

The tests of AVCaptureTests and AVLibraryTests force their files to disk very
often, and on a real disk they mostly wait. The command finds the folder in
AVANEVIS_TEST_FOLDER, and a simulator test run in TEST_RUNNER_AVANEVIS_TEST_FOLDER.
The disk takes memory only as it is used. Without a disk the command runs all the
same. Run it inside with-limit.py, which stops everything that was started here.

A second process, the keeper, makes the disk and removes it when this one ends, in
whatever way: it has a session of its own, so stopping the tests does not stop it.
It only ever removes the disk it made, and never by force. So no run has to look
for the disks of others.

AVANEVIS_TEST_DISK=0   no RAM disk
AVANEVIS_PERF          set: no RAM disk either, as the speed of a real one is measured
"""
from __future__ import annotations

import multiprocessing
import os
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile
import time

# In sectors of 512 bytes: 2 GB, of which the tests use about a tenth.
SECTORS = 4 * 1024 * 1024
FOLDERS = ("AVANEVIS_TEST_FOLDER", "TEST_RUNNER_AVANEVIS_TEST_FOLDER")
# Found once, at the start: a later change of PATH or its folders changes nothing.
TOOLS = {name: shutil.which(name) for name in ("hdiutil", "diskutil", "newfs_apfs")}


# The keeper.

def tool(name: str, *arguments: str) -> bytes:
    """Runs a disk tool. No time limit: a tool that is cut short can leave a disk nobody knows."""
    done = subprocess.run([TOOLS[name] or name, *arguments], stdin=subprocess.DEVNULL, capture_output=True)
    if done.returncode != 0:
        said = (done.stderr.strip() or done.stdout.strip()).decode(errors="replace")
        last = said.splitlines()[-1] if said else f"exit {done.returncode}"
        raise OSError(f"{name} {arguments[0]}: {last}")
    return done.stdout


def is_ours(device: str, name: str) -> bool:
    """Whether the volume with this run's own name is on this device. Numbers are used again."""
    volume = plistlib.loads(tool("diskutil", "info", "-plist", name))
    return volume.get("VolumeName") == name and \
        [store.get("APFSPhysicalStore") for store in volume.get("APFSPhysicalStores", [])] == [device.rsplit("/", 1)[-1]]


def keep(parent) -> None:
    """Makes the disk, waits for the end of the run, and removes the disk."""
    def say(*message: str) -> None:
        try:
            parent.send(message)
        except OSError:
            pass

    device = ""
    named = False
    folder = tempfile.mkdtemp(prefix="avanevis-test-")
    name = os.path.basename(folder)
    try:
        words = tool("hdiutil", "attach", "-nomount", f"ram://{SECTORS}").decode().split()
        if not words or not words[0].startswith("/dev/"):
            raise OSError("hdiutil attach: no device")
        device = words[0]
        tool("newfs_apfs", "-v", name, device)
        named = True
        # nobrowse: neither Finder nor Spotlight looks at it.
        tool("diskutil", "mount", "nobrowse", "-mountPoint", folder, name)
        say("ready", folder)
        try:
            parent.recv()
        except (EOFError, OSError):
            pass
    except Exception as error:
        say("failed", str(error))

    # Something may still use the disk, so try again for half an hour. A disk without
    # a name could not be told from another one later: a single try, straight away.
    end = time.monotonic() + 1800
    tries = 0
    while device:
        tries += 1
        try:
            if named and not is_ours(device, name):
                break
            tool("hdiutil", "detach", device)
            break
        except Exception as error:
            if tries == 4 or not named:
                say("stays", device, str(error))
            if not named or time.monotonic() > end:
                return
        time.sleep(min(tries, 10) * 0.5)
    try:
        # Only when it is empty, so never the files of a disk that is still there.
        os.rmdir(folder)
    except OSError:
        pass
    say("gone")


def start_keeper():
    """A connection to a new keeper. The keeper notices when it is closed, or this process is gone."""
    ours, its = multiprocessing.Pipe()
    if os.fork() != 0:
        its.close()
        return ours
    try:
        os.setsid()
        ours.close()
        # Whoever reads the output of the tests does not wait for the keeper.
        nowhere = os.open(os.devnull, os.O_RDWR)
        for number in (0, 1, 2):
            os.dup2(nowhere, number)
        keep(its)
    finally:
        os._exit(0)


# The run.

def answer(keeper, limit: float, received: list[int]) -> tuple[str, ...]:
    """The keeper's next message, or () after the limit or a new signal."""
    known = len(received)
    end = time.monotonic() + limit
    while time.monotonic() < end and len(received) == known:
        if keeper.poll(0.1):
            try:
                return keeper.recv()
            except (EOFError, OSError):
                break
    return ()


def main() -> int:
    command = sys.argv[1:]
    if not command:
        print("usage: scripts/with-test-disk.py <command> [argument ...]", file=sys.stderr)
        return 2

    # The handler only takes a note, so that no signal can cut the clean-up short.
    signals = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
    received: list[int] = []
    for number in signals:
        signal.signal(number, lambda got, _frame: received.append(got))

    environment = {key: value for key, value in os.environ.items() if key not in FOLDERS}
    measuring = "AVANEVIS_PERF" in environment or "TEST_RUNNER_AVANEVIS_PERF" in environment
    keeper = None
    if environment.get("AVANEVIS_TEST_DISK") != "0" and not measuring:
        try:
            keeper = start_keeper()
            said = answer(keeper, 60, received)
            if not said:
                # The keeper removes the disk as soon as it is there.
                keeper.close()
                keeper = None
                said = ("failed", "the disk tools did not answer")
        except OSError as error:
            said = ("failed", str(error))
        if said[0] == "ready":
            environment.update(dict.fromkeys(FOLDERS, said[1]))
        elif not received:
            print(f"with-test-disk: no RAM disk, the tests run on the normal disk ({said[1]})", file=sys.stderr)

    code = 0 if received else run(command, environment, received)

    if keeper:
        try:
            keeper.send("done")
        except OSError:
            pass
        said = answer(keeper, 60, received)
        if said and said[0] == "stays":
            print(f"with-test-disk: the RAM disk {said[1]} is still there ({said[2]}). It is tried again for half an hour; after that `hdiutil detach {said[1]}` removes it", file=sys.stderr)
        keeper.close()

    # From here on a signal ends this process at once, and no earlier one is lost.
    for number in signals:
        signal.signal(number, signal.SIG_DFL)
    return 128 + received[0] if received else code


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
            return code if code >= 0 else 128 - code
        except subprocess.TimeoutExpired:
            pass
        if not received:
            continue
        if not passed_on:
            process.send_signal(received[0])
            passed_on = True
        # with-limit.py ends everything 10 seconds after it asks. Being earlier
        # leaves time to wait for the keeper.
        waited += 0.2
        if waited >= 5:
            process.kill()


if __name__ == "__main__":
    sys.exit(main())
