#!/bin/sh
# Auf pvebuild als root, unter flock -w /run/havora-e2e-vm.lock (aus warte.sh), RAM ≤ 80 % zum Start, Abbruch ≥ 90 %:
# Volllauf <lauf> (MODE upgrade|fresh). Pool ≤ 75 % zum Start, Abbruch
# ≥ 90 %. Bei Fehlern bleibt die VM höchstens KEEP_MIN min (Standard 45) zur
# Diagnose stehen, bis <dir>/<lauf>-freigabe existiert; danach immer gelöscht.
# Ergebnis: <dir>/<lauf>-ergebnis.txt, Log <dir>/<lauf>.log
set -u
dir=$(cd "$(dirname "$0")" && pwd)
lauf=$1
vmid=${VMID:-9481}
ip=${IP:-10.91.0.181}
res=$dir/$lauf-ergebnis.txt
log=$dir/$lauf.log
# Test-VMs auf dem ZFS-Speicher e2e (ab 2026-11-11 abends); local-lvm nur zusätzlich beim Start
pool() { zpool list -H -o cap e2e | tr -d '% '; }
lvm() { LVM_SUPPRESS_FD_WARNINGS=1 lvs --noheadings -o data_percent pve/data | tr -d ' ' | cut -d. -f1; }
cleanup() {
	qm stop "$vmid" --skiplock 1 >/dev/null 2>&1
	qm destroy "$vmid" --purge 1 >/dev/null 2>&1 && echo "== VM $vmid gelöscht $(date +%H:%M)" >>"$res"
}
ram() { awk '/MemTotal/ {t=$2} /MemAvailable/ {a=$2} END {print int((t-a)*100/t)}' /proc/meminfo; }
r=$(ram)
[ "$r" -le 80 ] || { echo "$(date +%H:%M) RAM $r % > 80 %, warte" >>"$dir/$lauf-warte.txt"; exit 98; }
p=$(pool)
[ "$p" -le "${POOL_START:-80}" ] && [ "$(lvm)" -le 80 ] || { echo "$(date +%H:%M) Pool $p % > ${POOL_START:-80} %, warte" >>"$dir/$lauf-warte.txt"; exit 98; }
qm status "$vmid" >/dev/null 2>&1 && { echo "FEHLER VM $vmid existiert" >>"$res"; exit 97; }
ping -c1 -W1 "$ip" >/dev/null 2>&1 && { echo "FEHLER $ip belegt" >>"$res"; exit 97; }
# Zweite Adresse des Dateiservers (files.address in havora.yaml)
ping -c1 -W1 10.91.0.182 >/dev/null 2>&1 && { echo "FEHLER 10.91.0.182 belegt" >>"$res"; exit 97; }
echo "== Start $(date '+%F %H:%M'), Pool $p %, MODE=${MODE:-upgrade}" >"$res"
STORAGE=${STORAGE:-e2e} VMID=$vmid IP=$ip MAC=${MAC:-52:54:00:91:04:81} PORT=${PORT:-8481} KEEP=1 timeout 18000 sh "$dir/eingabe/${SCRIPT:-volllauf-e2e.sh}" "$dir/eingabe" >"$log" 2>&1 &
pid=$!
max=0
while kill -0 "$pid" 2>/dev/null; do
	p=$(pool)
	[ "$p" -gt "$max" ] && max=$p
	echo "$(date +%H:%M) pool $p% ram $(ram)%" >>"$dir/$lauf-pool.txt"
	r=$(ram)
	if [ "$r" -ge 90 ]; then
		echo "== Abbruch: RAM $r % ≥ 90 %" >>"$res"
		kill "$pid"
		cleanup
		exit 1
	fi
	if [ "$p" -ge 90 ]; then
		echo "== Abbruch: Pool $p % ≥ 90 %" >>"$res"
		kill "$pid"
		cleanup
		exit 1
	fi
	sleep 20
done
wait "$pid"
rc=$?
grep -E '^(OK|FEHLER|BEFUND|== )' "$log" >>"$res"
echo "== Pool höchstens $max %, e2e rc $rc, Ende $(date +%H:%M)" >>"$res"
if [ "$rc" -ne 0 ] && [ "${KEEP_MIN:-45}" -gt 0 ]; then
	echo "== VM $vmid bleibt bis ${KEEP_MIN:-45} min (Freigabe: touch $dir/$lauf-freigabe)" >>"$res"
	i=0
	while [ "$i" -lt $((${KEEP_MIN:-45} * 3)) ] && [ ! -e "$dir/$lauf-freigabe" ]; do
		[ "$(pool)" -ge 90 ] && break
		sleep 20
		i=$((i + 1))
	done
fi
cleanup
exit "$rc"
