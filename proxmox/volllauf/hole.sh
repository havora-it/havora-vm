#!/bin/sh
# Ergebnis eines Laufs nach <ziel> holen: hole.sh <lauf> [<ziel>]
# PVE, BASE wie start.sh
lauf=$1
dst=${2:-.}
h=${PVE:-root@192.168.200.249}
d=${BASE:-/root/volllauf}/$lauf
scp -q "$h:$d/$lauf-ergebnis.txt" "$dst/$lauf-ergebnis.txt" 2>/dev/null
scp -q "$h:$d/$lauf.log" "$dst/$lauf.log" 2>/dev/null
ssh -o BatchMode=yes "$h" "tail -3 $d/$lauf-warte.txt 2>/dev/null; tail -1 $d/$lauf-pool.txt 2>/dev/null"
grep -E '^(FEHLER|== )' "$dst/$lauf-ergebnis.txt" 2>/dev/null
