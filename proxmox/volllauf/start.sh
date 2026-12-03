#!/bin/sh
# Lokal: Eingabe bauen (eingabe.sh), nach pvebuild kopieren und den Lauf dort
# losgelöst starten. Er wartet (warte.sh, höchstens 12 × 1 h) auf die
# gemeinsame VM-Sperre /run/havora-e2e-vm.lock, run.sh prüft RAM und Pool.
# Aufruf: start.sh <arbeitsbereich> <lauf> [upgrade|fresh]   Ergebnis: hole.sh <lauf>
#   PVE (Standard root@192.168.200.249), BASE (Standard /root/volllauf) auf pvebuild,
#   DEBS_PVE: Verzeichnis auf pvebuild mit Branch-Debs (landen in eingabe/debs),
#   VMID: VM auf pvebuild (Standard 9481), KEEP_MIN: Minuten, die eine VM nach Fehlern zur Diagnose stehen bleibt (45)
set -eu
here=$(cd "$(dirname "$0")" && pwd)
ws=$1
lauf=$2
mode=${3:-fresh}
h=${PVE:-root@192.168.200.249}
d=${BASE:-/root/volllauf}/$lauf
tmp=$(mktemp -d)
sh "$here/eingabe.sh" "$ws" "$tmp/eingabe" >/dev/null
ssh -o BatchMode=yes "$h" "mkdir -p $d && rm -rf $d/eingabe && mkdir -p $d/eingabe"
scp -q -r "$tmp"/eingabe/* "$h:$d/eingabe/"
rm -rf "${tmp:?}"
[ -z "${DEBS_PVE:-}" ] || ssh -o BatchMode=yes "$h" "mkdir -p $d/eingabe/debs && cp $DEBS_PVE/*.deb $d/eingabe/debs/ && ls $d/eingabe/debs"
scp -q "$here/run.sh" "$here/warte.sh" "$h:$d/"
ssh -o BatchMode=yes "$h" "cd $d && VMID=${VMID:-9481} MODE=$mode KEEP_MIN=${KEEP_MIN:-45} setsid -f timeout 54000 sh warte.sh $lauf >/dev/null 2>&1 </dev/null; echo gestartet"
