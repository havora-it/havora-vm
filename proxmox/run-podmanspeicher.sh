#!/bin/sh
# ssh_opts wird bewusst aufgeteilt
# shellcheck disable=SC2086
# Podman-Speicher der Dienstnutzer auf eigenen Datasets (havora-core ≥ 0.27.0,
# Entscheidung Thorsten 2026-11-02). Als root auf dem Proxmox-Host gegen
# einen laufenden Testserver mit älterem havora-core, z. B. aus
#   run-minimal.sh <eingabe> --keep
# Ablauf: Erststart des größten keep-id-Images messen (vorher, Speicher im
# Home), neue Pakete installieren, havora apply (Umzug), Datasets,
# Replikationsausschluss, Drop-ins, Messung nachher, Neustart,
# Stromausfall (sysrq b während eines Pulls) und storage-check.
#
# Aufruf: run-podmanspeicher.sh <deb-verzeichnis>
#   <deb-verzeichnis>: havora-core_*.deb und havora-host_*.deb (neu)
#   IP: Testserver (Vorgabe 10.91.0.180), VMID nur für den Namen der Ausgabe
# Ergebnis: /tmp/e2e-podmanspeicher-<VMID>/ergebnis.txt (OK/FEHLER-Zeilen,
# MESSUNG-Zeilen, Zusammenfassung); Log daneben in lauf.log.
set -u
debs=$(cd "$1" && pwd)
vmid=${VMID:-9280}
ip=${IP:-10.91.0.180}
out=/tmp/e2e-podmanspeicher-$vmid
mkdir -p "$out"
result="$out/ergebnis.txt"
: >"$result"
failed=0
here=$(cd "$(dirname "$0")" && pwd)

ssh_opts="-o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5"
sut() { timeout 1800 ssh $ssh_opts "root@$ip" "cd /; $*"; }
ps_check() { sut "bash /root/e2e-ps/checks.sh $*"; }
check() {
	name=$1
	shift
	if "$@" >"$out/check.txt" 2>&1; then
		echo "OK     $name" | tee -a "$result"
	else
		echo "FEHLER $name" | tee -a "$result"
		tail -n 12 "$out/check.txt" | sed 's/^/       /' | tee -a "$result"
		failed=$((failed + 1))
	fi
	grep '^OK ' "$out/check.txt" | sed 's/^OK /       /' | tee -a "$result"
	grep '^MESSUNG ' "$out/check.txt" | tee -a "$result"
}
wait_sut() {
	sleep 20
	for _ in $(seq 90); do sut true 2>/dev/null && return 0; sleep 5; done
	return 1
}
# Nach dem Boot: Entsperren (Tang), Dienste-Manager mit storage-check, Container healthy
wait_healthy() {
	for _ in $(seq 90); do ps_check healthy >/dev/null 2>&1 && return 0; sleep 10; done
	ps_check healthy
}
timed() {
	start=$(date +%s)
	"$@"
	rc=$?
	echo "MESSUNG Dauer $(($(date +%s) - start)) s: $*"
	return $rc
}

{
	echo "== Testserver $ip"
	sut true || { echo "FEHLER Testserver nicht erreichbar" | tee -a "$result"; exit 1; }
	sut "mkdir -p /root/e2e-ps"
	scp $ssh_opts -q "$here/podmanspeicher/checks.sh" "$debs"/havora-core_*.deb "$debs"/havora-host_*.deb "root@$ip:/root/e2e-ps/"
	echo "Stand vorher: $(sut "dpkg-query -W havora-core havora-host | tr '\n' ' '")" | tee -a "$result"

	echo "== Vorher (Speicher im Home)"
	check "Erststart keep-id messen (vorher)" ps_check messen vorher

	echo "== Umzug"
	check "Pakete installieren" sut "DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -qq -y /root/e2e-ps/*.deb"
	echo "Stand nachher: $(sut "dpkg-query -W havora-core havora-host | tr '\n' ' '")" | tee -a "$result"
	check "havora apply -n zeigt den Umzug" sut "havora apply -n | grep -E 'containers/.*bisherigen Speicher im Home löschen'"
	check "havora apply (Umzug, Images neu gezogen)" timed sut "havora apply >/root/e2e-ps/apply.log 2>&1"
	sut "grep -E 'Dataset .*/containers' /root/e2e-ps/apply.log" | sed 's/^/       /' | tee -a "$result"
	check "Container healthy nach dem Umzug" wait_healthy
	check "Idempotenz: apply -n ändert nichts" sut "havora apply -n | grep -qx 'Keine Änderungen.'"
	check "Datasets: sync=disabled, Mountpoint, Eigentümer" ps_check datasets
	check "Drop-in: ConditionPathIsMountPoint, storage-check" ps_check dropin
	check "Replikationsausschluss und keine Update-Snapshots" ps_check replikation

	echo "== Nachher (eigenes Dataset)"
	check "Erststart keep-id messen (nachher)" ps_check messen nachher

	echo "== Neustart"
	sut "systemctl reboot" >/dev/null 2>&1
	check "Testserver nach Neustart erreichbar" wait_sut
	check "Container healthy nach Neustart" timed wait_healthy
	check "Datasets nach Neustart eingehängt" ps_check datasets
	check "storage-check nach Neustart: ok" ps_check storagecheck ok

	echo "== Stromausfall (sysrq b während eines Pulls)"
	ps_check stromausfall >/dev/null 2>&1
	check "Testserver nach Stromausfall erreichbar" wait_sut
	check "Container healthy nach Stromausfall" timed wait_healthy
	check "storage-check nach Stromausfall: ok, repariert oder zurückgesetzt" ps_check storagecheck "'ok repariert zurückgesetzt'"
	check "Datasets nach Stromausfall eingehängt" ps_check datasets
	check "Idempotenz nach Stromausfall" sut "havora apply -n | grep -qx 'Keine Änderungen.'"
} >"$out/lauf.log" 2>&1

if [ "$failed" -eq 0 ]; then
	echo "Ergebnis: OK (alle Prüfungen bestanden)" >>"$result"
else
	echo "Ergebnis: FEHLER ($failed Prüfung(en) gescheitert)" >>"$result"
fi
grep -E '^Ergebnis|^MESSUNG (vorher|nachher)' "$result"
[ "$failed" -eq 0 ]
