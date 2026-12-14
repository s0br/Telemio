"""Run a test command in its own process group and bound its entire lifetime."""
import os
import signal
import subprocess
import sys


def run(argv, seconds, **options):
    if not 0 < seconds <= 86400:
        raise ValueError("invalid deadline")
    with subprocess.Popen(argv, start_new_session=True, **options) as proc:
        try:
            output, error = proc.communicate(timeout=seconds)
        except (subprocess.TimeoutExpired, KeyboardInterrupt):
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            proc.wait()
            raise
        return subprocess.CompletedProcess(argv, proc.returncode, output, error)


if __name__ == "__main__":
    try:
        sys.exit(run(sys.argv[2:], int(sys.argv[1])).returncode)
    except subprocess.TimeoutExpired:
        print("Test deadline exceeded. Terminated the isolated command group.", file=sys.stderr)
        sys.exit(124)
