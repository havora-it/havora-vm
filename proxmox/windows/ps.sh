#!/bin/sh
# PowerShell im Windows-Gast per qemu-guest-agent (als SYSTEM): Befehl als
# -EncodedCommand (keine Quotierung), stdin des Aufrufers geht an den Gast
# (--pass-stdin). Ausgabe stdout/stderr des Gastes, Exit-Code wie im Gast.
# Aufruf: ps.sh <vmid> <powershell-befehl> [timeout-sekunden]
set -eu
vmid=$1
cmd=$2
timeout=${3:-300}
enc=$(printf '%s' "\$ProgressPreference='SilentlyContinue'; $cmd" | iconv -f UTF-8 -t UTF-16LE | base64 -w0)
if [ -t 0 ]; then
	out=$(qm guest exec "$vmid" --timeout "$timeout" -- powershell -NoProfile -NonInteractive -EncodedCommand "$enc")
else
	out=$(qm guest exec "$vmid" --timeout "$timeout" --pass-stdin 1 -- powershell -NoProfile -NonInteractive -EncodedCommand "$enc")
fi
printf '%s' "$out" | python3 -c '
import json, sys
d = json.load(sys.stdin)
sys.stdout.write(d.get("out-data", ""))
sys.stderr.write(d.get("err-data", ""))
sys.exit(d.get("exitcode", 1) if d.get("exited") else 124)'
