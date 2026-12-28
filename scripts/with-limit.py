#!/usr/bin/env python3
"""Runs a command, and stops it with everything it started when it takes too long.

    scripts/with-limit.py <seconds> <command> [argument ...]

macOS has no `timeout`. The command gets its own process group, so that no child
process stays behind after the limit or after Ctrl-C. Ends with the command's own
exit code, or with 124 after the limit.
"""
import os
import signal
import subprocess
import sys


def stop_group(process: subprocess.Popen) -> None:
    for number, grace in ((signal.SIGTERM, 10), (signal.SIGKILL, 10)):
        try:
            os.killpg(process.pid, number)
        except (ProcessLookupError, PermissionError):
            break
        try:
            process.wait(grace)
        except subprocess.TimeoutExpired:
            continue
    # The command itself may have ended before a child that ignored the first signal.
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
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

    def interrupted(number: int, _frame: object) -> None:
        raise SystemExit(128 + number)

    for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, interrupted)
    try:
        process = subprocess.Popen(command, start_new_session=True)
    except OSError as error:
        print(f"with-limit: {command[0]}: {error.strerror}", file=sys.stderr)
        return 127
    try:
        code = process.wait(limit)
        return code if code >= 0 else 128 - code
    except subprocess.TimeoutExpired:
        print(
            f"\nwith-limit: stopped after {limit} seconds: {' '.join(command[:2])}. "
            "The last lines above say what was running. AVANEVIS_TIME_LIMIT sets another limit.",
            file=sys.stderr,
        )
        return 124
    finally:
        if process.poll() is None:
            stop_group(process)


if __name__ == "__main__":
    sys.exit(main())
