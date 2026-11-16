#!/bin/sh
# Eingabe für den Volllauf (volllauf-e2e.sh): Testdateien des Gesamt-E2E
# (full/eingabe.sh) plus Dateiserver, Erreichbarkeit und havora-admin. Die
# Pakete kommen auf dem Testserver aus havora-testing (apt).
#
# Aufruf: eingabe.sh <arbeitsbereich> <ziel>
#   <arbeitsbereich>: wie full/eingabe.sh, dazu freehold-files und
#     freehold-admin (Git-Repos); Testdateien je REF (Standard origin/main)
set -eu
ws=$(cd "$1" && pwd)
here=$(cd "$(dirname "$0")" && pwd)
ref=${REF:-origin/main}
sh "$here/../full/eingabe.sh" "$ws" "$2" >/dev/null
out=$(cd "$2" && pwd)
git -C "$ws/freehold-files" show "$ref:tests/vm/files-e2e.sh" >"$out/files-e2e.sh"
git -C "$ws/freehold-mail" show "$ref:tests/vm/exposure-e2e.sh" >"$out/exposure-e2e.sh"
git -C "$ws/freehold-admin" show "$ref:tests/vm/admin-e2e.py" >"$out/admin-e2e.py"
for r in files admin; do
	echo "freehold-$r $(git -C "$ws/freehold-$r" rev-parse --short "$ref") (Testdateien)" >>"$out/staende.txt"
done
# Antwortdatei des Volllaufs statt der des Gesamt-E2E
cp "$here/havora.yaml" "$here/volllauf-e2e.sh" "$here/volllauf-checks.sh" "$here/volllauf-checks.py" \
	"$here/volllauf-admin.py" "$out/"
ls "$out"
cat "$out/staende.txt"
