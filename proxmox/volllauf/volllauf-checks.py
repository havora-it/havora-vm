#!/usr/bin/env python3
"""Volllauf: Hilfsprüfungen auf dem Testserver (als root).

apply-auto-wait <seit (Unix-Zeit)> <sekunden>: wartet, bis ein Lauf von
  havora-apply-auto nach <seit> fertig ist (Historie, kind != running) und
  kein apply mehr ausstehend ist; Erfolg nur bei kind applied.
"""

import json
import subprocess
import sys
import time


def history():
    out = subprocess.run(["havora", "apply-auto", "history", "--json"], capture_output=True, text=True)
    if out.returncode != 0:
        return []
    return json.loads(out.stdout).get("entries") or []


def apply_auto_wait(since, seconds):
    deadline = time.time() + seconds
    seen = None
    while time.time() < deadline:
        runs = [e for e in history() if (e.get("start") or 0) >= since - 60]
        if runs:
            seen = runs[0]
            # bis havora-core 0.127.2: ein laufender oneshot erscheint als aborted, Sperre entscheidet
            busy = subprocess.run(["flock", "-n", "/run/havora/apply.lock", "true"]).returncode != 0
            if seen["kind"] != "running" and not busy:
                runs = [e for e in history() if (e.get("start") or 0) >= since - 60]
                seen = runs[0]
                break
        time.sleep(10)
    show = subprocess.run(["havora", "apply-auto", "show"], capture_output=True, text=True).stdout.strip()
    print("apply-auto show:", show.replace("\n", " | ")[:400])
    if not seen:
        print(f"kein Lauf von apply-auto nach {seconds} s")
        sys.exit(1)
    took = (seen.get("end") or time.time()) - seen["start"]
    print(f"Lauf {seen['id']}: {seen['kind']} ({seen.get('change')}) {seen.get('text') or ''}")
    print(f"MESSUNG apply-auto: Start {int(seen['start'] - since)} s nach dem Upgrade, Dauer {int(took)} s")
    if seen["kind"] != "applied":
        detail = subprocess.run(["havora", "apply-auto", "history", "--id", seen["id"]],
                                capture_output=True, text=True).stdout
        print("\n".join(detail.splitlines()[-30:]))
        sys.exit(1)
    print(f"OK apply-auto: applied, {int(took)} s")


if __name__ == "__main__":
    if sys.argv[1] == "apply-auto-wait":
        apply_auto_wait(int(sys.argv[2]), int(sys.argv[3]))
    else:
        sys.exit(f"unbekannt: {sys.argv[1]}")
