#!/usr/bin/env python3
"""Runs a command, and stops it with everything it started when it takes too long.

    scripts/with-limit.py <seconds> <command> [argument ...]

macOS has no `timeout`. The command gets its own process group, so that no child
process stays behind after the limit, after Ctrl-C or when the calling script is stopped. Ends with the command's own
exit code, or with 124 after the limit.
"""
import os
import signal
import subprocess
import sys
import time


def stop_group(process: subprocess.Popen) -> None:
    """Ends the whole group, also when the command itself has ended and a child has not."""
    for number in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(process.pid, number)
        except (ProcessLookupError, PermissionError):
            break
        try:
            process.wait(10)
        except subprocess.TimeoutExpired:
            pass


def main() -> int:
    try:
        limit = int(sys.argv[1])
        command = sys.argv[2:]
        if limit <= 0 or not command:
            raise ValueError
    except (IndexError, ValueError):
        print("usage: scripts/with-limit.py <seconds> <command> [argument ...]", file=sys.stderr)
        return 2

    # The handler only takes a note, so that no signal can cut a start or a clean-up short.
    received: list[int] = []
    for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, lambda got, _frame: received.append(got))
    parent = os.getppid()
    try:
        process = subprocess.Popen(command, start_new_session=True)
    except OSError as error:
        print(f"with-limit: {command[0]}: {error.strerror}", file=sys.stderr)
        return 127
    end = time.monotonic() + limit
    while True:
        try:
            code = process.wait(0.5)
            return code if code >= 0 else 128 - code
        except subprocess.TimeoutExpired:
            pass
        if received:
            code = 128 + received[0]
        elif os.getppid() != parent:
            # The script that started this was stopped alone.
            code = 128 + signal.SIGTERM
        elif time.monotonic() >= end:
            print(
                f"\nwith-limit: stopped after {limit} seconds: {' '.join(command[:2])}. "
                "The last lines above say what was running. AVANEVIS_TIME_LIMIT sets another limit.",
                file=sys.stderr,
            )
            code = 124
        else:
            continue
        stop_group(process)
        return code


if __name__ == "__main__":
    sys.exit(main())
