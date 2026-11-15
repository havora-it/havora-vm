#!/bin/sh
# Auf pvebuild: run.sh unter der gemeinsamen Sperre (flock -w 3600, nie -n in
# einer Schleife), höchstens 12 Versuche; Sperre belegt 75, RAM/Pool zu voll 98
# (dann 1 min Pause)
dir=$(cd "$(dirname "$0")" && pwd)
lauf=$1
for i in $(seq 12); do
	flock -w 3600 -E 75 /run/havora-e2e-vm.lock sh "$dir/run.sh" "$lauf"
	rc=$?
	case $rc in
	75 | 98) [ $((i % 15)) -eq 1 ] && echo "$(date +%H:%M) wartet (rc $rc)" >>"$dir/$lauf-warte.txt"; sleep 60 ;;
	*) echo "== run.sh Exit $rc $(date +%H:%M)" >>"$dir/$lauf-warte.txt"; exit "$rc" ;;
	esac
done
echo "== aufgegeben nach 8 h" >>"$dir/$lauf-warte.txt"
