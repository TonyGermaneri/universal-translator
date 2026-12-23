#!/usr/bin/env python3
"""Mutation check for tier1: break each decision in turn, run the tests that should notice, expect them to fail (not
merely fail to compile), and restore the file. A mutation that passes is a decision no test guards.

usage: Tests/tier1/mutate.py SPEC.json
  SPEC: {"filter": "<swift test --filter>", "mutations": [{"name": ..., "file": ..., "from": ..., "to": ...}, ...]}
  "from" must occur exactly once in "file". Exits 1 unless every mutation is caught.
"""
import json
import os
import signal
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))


# The file being mutated and its original text, written before each mutation: a run killed outright (SIGKILL) can't
# restore it, so the next run does. Stopping a run with SIGTERM once left a mutation in the source (2026-12-22),
# because Python skips `finally` on a signal it doesn't handle; SIGTERM and SIGHUP now end the run cleanly.
PENDING = os.path.join(ROOT, ".build", "mutate-pending.json")


def restore_pending():
    if not os.path.exists(PENDING):
        return
    pending = json.load(open(PENDING, encoding="utf-8"))
    open(pending["path"], "w", encoding="utf-8").write(pending["original"])
    os.remove(PENDING)
    print(f"restored {os.path.relpath(pending['path'], ROOT)}, left mutated by a run that was killed", flush=True)


def stopped(signum, frame):
    raise SystemExit(f"stopped by signal {signum}")


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    for sig in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, stopped)
    restore_pending()
    spec = json.load(open(sys.argv[1], encoding="utf-8"))
    caught = 0
    for m in spec["mutations"]:
        path = os.path.join(ROOT, m["file"])
        original = open(path, encoding="utf-8").read()
        if original.count(m["from"]) != 1:
            sys.exit(f"{m['name']}: the text to replace isn't in {m['file']} exactly once")
        os.makedirs(os.path.dirname(PENDING), exist_ok=True)
        json.dump({"path": path, "original": original}, open(PENDING, "w", encoding="utf-8"))
        open(path, "w", encoding="utf-8").write(original.replace(m["from"], m["to"]))
        try:
            r = subprocess.run([os.path.join(ROOT, "Tests", "tier1", "run.sh"), "--filter", spec["filter"]],
                               capture_output=True, text=True, cwd=ROOT)
            compiled = "error:" not in r.stdout + r.stderr
            ok = compiled and r.returncode != 0
            caught += ok
            print(f"{'caught' if ok else ('DID NOT COMPILE' if not compiled else 'MISSED')}: {m['name']}", flush=True)
        finally:
            open(path, "w", encoding="utf-8").write(original)
            os.remove(PENDING)
    print(f"{caught}/{len(spec['mutations'])} caught")
    sys.exit(0 if caught == len(spec["mutations"]) else 1)


if __name__ == "__main__":
    main()
