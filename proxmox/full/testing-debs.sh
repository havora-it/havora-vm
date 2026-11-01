#!/bin/sh
# Pakete aus havora-testing (neueste Version je Paket) in ein Verzeichnis
# laden, z. B. um den E2E eines Moduls (tests/vm/run-e2e.sh) mit den
# veröffentlichten statt selbst gebauten Paketen laufen zu lassen.
# Aufruf: testing-debs.sh <ziel> <paket…>
#   HAVORA_APT: Quelle (Standard havora-testing intern)
set -eu
dest=$1
shift
base=${HAVORA_APT:-http://192.168.221.6:8080/pulp/content/havora/testing}
mkdir -p "$dest"
curl -fsS "$base/dists/trixie/main/binary-all/Packages" | python3 -c '
import sys, subprocess
want = set(sys.argv[1:])
best = {}
for block in sys.stdin.read().split("\n\n"):
    f = dict(l.split(": ", 1) for l in block.splitlines() if ": " in l and not l.startswith(" "))
    p = f.get("Package")
    if p not in want:
        continue
    if p not in best or subprocess.run(["dpkg", "--compare-versions", f["Version"], "gt", best[p]["Version"]]).returncode == 0:
        best[p] = f
missing = want - set(best)
if missing:
    sys.exit("fehlt in der Quelle: " + " ".join(sorted(missing)))
for p in sorted(best):
    print(best[p]["Filename"])' "$@" | while read -r f; do
	curl -fsS -o "$dest/$(basename "$f")" "$base/$f"
	echo "$(basename "$f")"
done
