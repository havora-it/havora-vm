#!/bin/sh
# Szenario Entsperren mit Pins (storage.unlock, ADR 0005 Nachtrag
# 2026-11-04) auf dem Proxmox der Sandbox, als root auf dem Proxmox-Host.
# Zwei frische VMs aus der Vorlage (Debian 13 mit ZFS), Pool auf der zweiten
# Platte (unlock/vm.sh setup, Ersatz für den Installer):
#   A ohne TPM:  keyfile → Neustart; manual → Neustart (bleibt zu) →
#                Entsperren mit dem Wiederherstellungsschlüssel; tang (Regression,
#                Tang der Infra-VM) per unlock --recovery --rebind → Neustart.
#   B mit vTPM (tpmstate0, v2.0): keyfile → Neustart; auto (= tpm) → Neustart;
#                rotate-key → Neustart; tpm_pcrs [7] → Neustart.
# Aufruf: run-unlock.sh <eingabe> [--keep]
#   <eingabe>: havora-core_*.deb, havora-host_*.deb, vm.sh (unlock/eingabe.sh)
#   VMID_A/IP_A (9270, 10.91.0.170), VMID_B/IP_B (9271, 10.91.0.171), TEMPLATE (9201), TANG (http://10.91.0.20)
# Ergebnis: <eingabe>/ergebnis.txt (OK/FEHLER je Prüfung, letzte Zeile ERGEBNIS)
set -eu
in=$(cd "$1" && pwd)
keep=${2:-}
vmid_a=${VMID_A:-9270}
ip_a=${IP_A:-10.91.0.170}
vmid_b=${VMID_B:-9271}
ip_b=${IP_B:-10.91.0.171}
template=${TEMPLATE:-9201}
tang=${TANG:-http://10.91.0.20}
log=$in/lauf.log
result=$in/ergebnis.txt
: >"$log"
: >"$result"
ssh_opts="-o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR"
# shellcheck disable=SC2086,SC2029 # Befehle laufen auf der VM
on() { ip=$1; shift; ssh $ssh_opts "root@$ip" "$@"; }
wait_ssh() { i=0; until on "$1" true 2>/dev/null; do i=$((i + 1)); [ $i -lt 100 ] || { echo "$1 nicht erreichbar" >&2; return 1; }; sleep 3; done; }
say() { echo "### $*" | tee -a "$log"; }
failed=0
# expect <name> <ip> <Muster> [<Muster> …]: vm.sh state, jedes Muster muss vorkommen
expect() {
	name=$1 ip=$2
	shift 2
	out=$(on "$ip" "sh /root/in/vm.sh state" 2>&1 || true)
	echo "$out" | sed 's/^/    /' >>"$log"
	for pattern in "$@"; do
		if ! echo "$out" | grep -qE -- "$pattern"; then
			echo "FEHLER $name: fehlt „$pattern“" | tee -a "$result"
			failed=$((failed + 1))
			return
		fi
	done
	echo "OK     $name" | tee -a "$result"
}
# check <name> <Befehl …>: Exit-Code 0 = OK
check() {
	name=$1
	shift
	if "$@" >>"$log" 2>&1; then echo "OK     $name" | tee -a "$result"; else echo "FEHLER $name" | tee -a "$result"; failed=$((failed + 1)); fi
}
reboot_vm() { on "$1" reboot || true; sleep 15; wait_ssh "$1"; sleep 5; }
cleanup() {
	[ "$keep" = --keep ] && { echo "VMs bleiben: $vmid_a ($ip_a), $vmid_b ($ip_b)"; return; }
	for v in $vmid_a $vmid_b; do qm stop "$v" >/dev/null 2>&1 || true; qm destroy "$v" --purge >/dev/null 2>&1 || true; done
}
trap cleanup EXIT

create_vm() {
	qm status "$1" >/dev/null 2>&1 && { echo "VM $1 existiert bereits" >&2; exit 1; }
	qm clone "$template" "$1" --name "havora-unlock-$1" >/dev/null
	qm set "$1" --ipconfig0 "ip=$2/24,gw=10.91.0.1" --scsi1 local-lvm:4,discard=on >/dev/null
	[ "${3:-}" = tpm ] && qm set "$1" --tpmstate0 local-lvm:1,version=v2.0 >/dev/null
	qm start "$1"
}
create_vm "$vmid_a" "$ip_a"
create_vm "$vmid_b" "$ip_b" tpm
wait_ssh "$ip_a"
wait_ssh "$ip_b"
for ip in $ip_a $ip_b; do
	# shellcheck disable=SC2086
	on "$ip" "cloud-init status --wait >/dev/null 2>&1 || true; mkdir -p /root/in" && scp -q $ssh_opts "$in"/*.deb "$in"/vm.sh "root@$ip:/root/in/"
	on "$ip" "sh /root/in/vm.sh setup /root/in" 2>&1 | tail -2 | tee -a "$log"
done
thp=$(on "$ip_a" "curl -fsS $tang/adv | jose fmt -j- -g payload -y -o- | jose jwk use -i- -r -u verify -o- | jose jwk thp -i-")

say "A1 keyfile, Neustart"
reboot_vm "$ip_a"
expect "A1 keyfile entsperrt nach Neustart" "$ip_a" "keystatus available" "unit active" "hv.key 400" "key.jwe nein" \
	'status 0 "Havora Entsperren Pins" pins=keyfile'
say "A2 manual, Neustart"
on "$ip_a" "sh /root/in/vm.sh pins '{\"pins\": [\"manual\"]}'" | tee -a "$log"
reboot_vm "$ip_a"
expect "A2 manual bleibt gesperrt, Unit ohne Fehler" "$ip_a" "keystatus unavailable" "unit active" "hv.key nein" \
	"journal .*bleibt gesperrt" "pins manual"
check "A2 Entsperren mit dem Wiederherstellungsschlüssel" on "$ip_a" \
	"havora unlock --recovery --code-file - </root/test-schluessel && test \$(zfs get -H -o value keystatus rpool/hv) = available"
say "A3 tang (Regression): apply ohne Quelle meldet --rebind, dann unlock --recovery --rebind"
check "A3 apply verweist ohne Ablage auf --rebind" on "$ip_a" \
	"sh /root/in/vm.sh pins '{\"pins\": [\"tang\"]}' '{\"tang\": {\"servers\": [{\"url\": \"$tang\", \"thp\": \"$thp\"}]}}' | grep -q 'MELDUNG.*--rebind'"
check "A3 unlock --recovery --rebind bindet an Tang" on "$ip_a" \
	"havora unlock --recovery --rebind --code-file - </root/test-schluessel && test -e /etc/havora/key.jwe"
on "$ip_a" "sh /root/in/vm.sh pins '{\"pins\": [\"tang\"]}' '{\"tang\": {\"servers\": [{\"url\": \"$tang\", \"thp\": \"$thp\"}]}}'" | tee -a "$log"
reboot_vm "$ip_a"
# WARN in Wiederherstellung: Die Schlüsseldatei von A1 steckt noch in Sicherungen bzw. Snapshots (keyfile-retired)
expect "A3 tang entsperrt nach Neustart" "$ip_a" "keystatus available" "unit active" "key.jwe ja" "hv.key nein" \
	'status 0 "Havora Entsperren Pins" pins=tang Tang$' 'status 1 "Havora Wiederherstellung" .*Sicherungen.*rotate-key.*verify'

say "B1 keyfile mit vTPM, Neustart"
reboot_vm "$ip_b"
expect "B1 keyfile entsperrt nach Neustart" "$ip_b" "keystatus available" "hv.key 400"
say "B2 auto = tpm: Wechsel keyfile → tpm, Neustart"
check "B2 apply wechselt auf TPM2" on "$ip_b" "sh /root/in/vm.sh pins '{\"pins\": \"auto\"}' | tee /dev/stderr | grep -q '^PINS tpm '"
reboot_vm "$ip_b"
expect "B2 TPM2 entsperrt nach Neustart, Schlüsseldatei weg" "$ip_b" "keystatus available" "unit active" "key.jwe ja" \
	"hv.key nein" 'status 0 "Havora Entsperren Pins" pins=tpm TPM2$' 'status 1 "Havora Wiederherstellung" .*Sicherungen.*rotate-key'
say "B3 rotate-key mit TPM2, Neustart"
check "B3 rotate-key" on "$ip_b" "printf 'customer: {name: Test}\n' >>/var/lib/havora/havora.yaml; havora recovery rotate-key -o /dev/shm/neu.pdf"
reboot_vm "$ip_b"
expect "B3 neuer Schlüssel per TPM2 nach Neustart, WARN bis verify" "$ip_b" "keystatus available" \
	'status 0 "Havora Entsperren Pins" pins=tpm TPM2$' 'status 1 "Havora Wiederherstellung" .*verify'
say "B4 tpm_pcrs [7], Neustart"
check "B4 apply bindet an PCR 7" on "$ip_b" "sh /root/in/vm.sh pins '{\"pins\": [\"tpm\"], \"tpm_pcrs\": [7]}' | grep -q 'PCRS \[7\]'"
reboot_vm "$ip_b"
expect "B4 TPM2 mit PCR 7 entsperrt nach Neustart" "$ip_b" "keystatus available" "TPM2 \(PCR 7\)|pins=tpm"

if [ "$failed" -eq 0 ]; then echo "ERGEBNIS OK" | tee -a "$result"; else echo "ERGEBNIS FEHLER ($failed)" | tee -a "$result"; fi
