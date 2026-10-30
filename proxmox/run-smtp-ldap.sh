#!/bin/sh
# Befehle für die Gegenseite werden bewusst lokal zusammengesetzt
# shellcheck disable=SC2029,SC2086
# E2E Minimal-Ausstattung mit vault: gemeinsames SMTP-Relay (smtp), alte
# Felder mit Warnung, LDAP-Lesekonto eines Testmoduls (ldap_accounts),
# DANE (Schlüssel des Wildcard-Zertifikats bleibt). Als root auf dem
# Proxmox der Sandbox; Muster: run-e2e.sh von havora-vault.
#
# Aufruf: run-smtp-ldap.sh <eingabe> [--keep]
#   SKIP_SETUP=1: VM und Aufbau übernehmen (Fehlersuche)
# <eingabe>: aus smtp-ldap/eingabe.sh (Pakete wie beim E2E von havora-vault,
#   Testmodul oidctest aus havora-identity, mail-e2e.py und dane-e2e.sh)
set -u
input=$(cd "$1" && pwd)
keep=${2:-}
vmid=${VMID:-9289}
ip=${IP:-10.91.0.189}
mac=${MAC:-52:54:00:91:01:89}
infra=10.91.0.20
domain=e2e.example.org
failed=0
out=/tmp/e2e-smtp-$vmid
ssh_opts="-o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5"
sut() { timeout 900 ssh $ssh_opts "root@$ip" "cd /; $*"; }
infra() { timeout 300 ssh $ssh_opts "debian@$infra" "$@"; }
check() {
	name=$1
	shift
	if "$@" >"$out-check.txt" 2>&1; then
		echo "OK     $name"
		grep '^OK ' "$out-check.txt" | sed 's/^OK /       /'
	else
		echo "FEHLER $name"
		sed 's/^/       /' "$out-check.txt" | tail -12
		failed=$((failed + 1))
	fi
}
wait_sut() {
	sleep 15
	for _ in $(seq 60); do sut true 2>/dev/null && return 0; sleep 5; done
	return 1
}
pc() { sut "E2E_DOMAIN=$domain bash /root/e2e/checks.sh $*"; }
id_e2e() { sut "python3 /root/identity-e2e.py $*"; }
mail() { sut "VAULT_ADDR=127.0.0.1 python3 /root/mail-e2e.py $*"; }
dane() { sut "E2E_DOMAIN=$domain bash /root/dane-e2e.sh $*"; }
answers() { sut "python3 -c 'import sys, yaml; p=\"/var/lib/havora/havora.yaml\"; d=yaml.safe_load(open(p)); $1; open(p, \"w\").write(yaml.safe_dump(d, allow_unicode=True, sort_keys=False))'"; }
idempotent() { sut "havora apply -n | grep -qx 'Keine Änderungen.'"; }
healthy() {
	sut "havora status --json" | python3 -c '
import json, sys
for c in json.load(sys.stdin)["containers"]:
    if c["service"] == sys.argv[1] and not c["oneshot"]:
        print(c["component"], c["active_state"], c["health"])' "$1" >"$out-containers.txt" || return 1
	cat "$out-containers.txt"
	for c in $2; do grep -q "^$c active healthy" "$out-containers.txt" || return 1; done
}
validate_warnings() { ssh $ssh_opts "root@$ip" "havora validate" 2>&1 | grep -E '^(WARNUNG|HINWEIS|FEHLER)'; }

# SKIP_SETUP=1: vorhandene VM weiterverwenden (nur zur Fehlersuche)
if [ -z "${SKIP_SETUP:-}" ]; then
echo "== VM $vmid ($ip) mit bashclub OS aus der ISO"
PORT=${PORT:-8189} sh "$input/bashclub-os-sut.sh" "$vmid" "$ip" "$mac" || { echo "Installation gescheitert"; exit 1; }
wait_sut || { echo "Testserver nicht erreichbar"; exit 1; }

thp=$(infra "sudo tang-show-keys" | head -1)
disk=$(sut "ls /dev/disk/by-id/ | grep -m1 'drive-scsi1$'")
sut "mkdir -p /root/e2e /usr/share/havora/modules/oidctest"
scp $ssh_opts -q -r "$input"/* "root@$ip:/root/e2e/"
sut "cp /root/e2e/sut-prepare.sh /root/e2e/crowdsec-apt-source.sh /root/e2e/havora-thirdparty.asc /root/e2e/identity-e2e.py /root/e2e/smtp-sink.py /root/e2e/vault-e2e.py /root/e2e/mail-e2e.py /root/e2e/dane-e2e.sh /root/ && cp /root/e2e/oidctest/module.yaml /usr/share/havora/modules/oidctest/"
check "Installer-Ersatz (rpool/hv, Tang, Test-Registry)" sut "sh /root/sut-prepare.sh /dev/disk/by-id/$disk http://$infra $thp $infra"
check "Testnetz: Pebble, Knot, Namespace extern" pc testnetz
sut "systemctl stop e2e-backend.service"
# Testmodul oidctest (OIDC-Client, LDAP-Lesekonto havora-ldap-e2e)
sut "printf 'smtp_password: e2e-platzhalter-smtp\n' >>/root/secrets.yaml && sed -e 's/__TANG_THP__/$thp/' -e 's/^backup:/modules: {optional: [oidctest]}\nbackup:/' /root/e2e/havora.yaml >/root/havora.yaml"
check "Antwortdatei mit Wurzel der ACME-CA" pc antwortdatei
check "Pakete installieren (dazu ldap-utils)" sut "DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -qq -y /root/e2e/*.deb ldap-utils"
sut "dpkg-query -W 'havora-*'" | sed 's/^/       Stand: /'
[ "$failed" -eq 0 ] || { echo "== Abbruch: Aufbau gescheitert ($failed Fehler)"; exit 1; }

fi

echo "== Einrichtung mit gemeinsamem smtp"
check "validate ohne Warnung zu smtp" sh -c "! ssh $ssh_opts root@$ip 'havora validate' 2>&1 | tee /dev/stderr | grep -E ' (smtp|identity/authelia/smtp|vault/smtp):'"
check "havora apply" sut "havora apply"
check "Idempotenz: apply -n leer" idempotent
check "Samba, Authelia, SAMADCON healthy" healthy identity "samba authelia samadcon"
check "Vaultwarden healthy" healthy vault vaultwarden
check "Caddy healthy" healthy proxy caddy
check "Zertifikat *.$domain von der ACME-CA" pc zertifikat
check "Status ohne WARN/CRIT" sut "! /usr/lib/check_mk_agent/local/havora | grep -E '^[123] '"
sut "systemd-run --unit=e2e-smtp-sink python3 /root/smtp-sink.py 10.77.0.1 1025 /root/smtp-sink" >/dev/null 2>&1
check "Wurzel der Test-CA im Host, Vaultwarden neu gestartet" sut "cp /root/e2e-acme-root.pem /usr/local/share/ca-certificates/e2e-acme.crt && update-ca-certificates >/dev/null && systemctl --user -M hv-vault@ restart havora-vault-vaultwarden.service"
check "AD-Nutzer e2e-anna, e2e-bert" id_e2e users
check "Authelia sendet über smtp (senders.identity)" mail authelia "'Anmeldung <sso@$domain>'"
check "Passwortsafe sendet über smtp (Name Passwortsafe, noreply@<domain>)" mail vault "'Passwortsafe <noreply@$domain>'"
check "vaultwarden.env: Relay aus smtp" sut "grep -qx '# SMTP-Relay aus smtp' /srv/hv/vault/vaultwarden.env && grep -qx 'SMTP_HOST=10.77.0.1' /srv/hv/vault/vaultwarden.env"

echo "== Alte Felder (identity.authelia.smtp, vault.smtp): Warnung, gelten weiter"
sut "cp /var/lib/havora/havora.yaml /root/havora.yaml.neu"
answers 's=d.pop("smtp"); s.pop("senders"); d.setdefault("identity", {}).setdefault("authelia", {})["smtp"]=dict(s, sender="Alt-SSO <alt-sso@e2e.example.org>"); d.setdefault("vault", {})["smtp"]=dict(s, sender="Alt-Tresor <alt-vault@e2e.example.org>")'
validate_warnings >"$out-warn.txt"
sed 's/^/       /' "$out-warn.txt"
check "validate: WARNUNG identity/authelia/smtp veraltet" grep -q '^WARNUNG identity/authelia/smtp: veraltet' "$out-warn.txt"
check "validate: WARNUNG vault/smtp veraltet" grep -q '^WARNUNG vault/smtp: veraltet' "$out-warn.txt"
check "validate: kein Hinweis 'kein SMTP-Relay'" sh -c "! grep -q 'kein SMTP-Relay' $out-warn.txt"
check "apply mit alten Feldern" sut "havora apply"
check "Checkmk: Konfiguration WARN (identity/authelia/smtp)" sut "/usr/lib/check_mk_agent/local/havora | grep -q '^1 \"Havora Konfiguration\".*identity/authelia/smtp'"
check "Authelia sendet über identity.authelia.smtp" mail authelia "'Alt-SSO <alt-sso@$domain>'"
check "Passwortsafe sendet über vault.smtp" mail vault "'Alt-Tresor <alt-vault@$domain>'"
# Nur identity.authelia.smtp: Passwortsafe nimmt es (Name Passwortsafe)
answers 'd["vault"].pop("smtp")'
check "apply nur mit identity.authelia.smtp" sut "havora apply"
check "Passwortsafe übernimmt identity.authelia.smtp" mail vault "'Passwortsafe <alt-sso@$domain>'"
sut "install -m 0600 /root/havora.yaml.neu /var/lib/havora/havora.yaml"
check "Gemeinsames smtp zurück, apply, Status ohne WARN" sut "havora apply && ! /usr/lib/check_mk_agent/local/havora | grep -E '^[123] '"
check "Idempotenz" idempotent

echo "== LDAP-Lesekonto des Testmoduls oidctest (ldap_accounts)"
check "Secret ldap_e2e (0600), Liste ldap-accounts (0600)" sut "test \$(stat -c %a /var/lib/havora/secrets/ldap_e2e) = 600 && test \"\$(stat -c '%a %U' /srv/hv/identity/ldap-accounts)\" = '600 hv-identity' && grep -q '^havora-ldap-e2e ' /srv/hv/identity/ldap-accounts"
check "Dienstkonto havora-authelia (Gruppe, Passwort läuft nicht ab)" id_e2e service-account
check "havora-ldap-e2e: ldapsearch ja, schreiben nein, keine Anmeldung an Authelia" id_e2e ldap-account e2e
check "module disable oidctest" sut "havora module disable oidctest"
check "havora-ldap-e2e deaktiviert, Bind abgewiesen" id_e2e ldap-disabled e2e
check "Authelia nach dem Deaktivieren healthy" healthy identity "samba authelia"
check "module enable oidctest" sut "havora module enable oidctest"
check "havora-ldap-e2e wieder aktiv, lesen ja, schreiben nein" id_e2e ldap-account e2e
check "Idempotenz" idempotent

echo "== Neustart"
sut "systemctl reboot" 2>/dev/null
check "Testserver wieder erreichbar" wait_sut
check "rpool/hv entsperrt" sut "timeout 120 sh -c 'until test \$(zfs get -H -o value keystatus rpool/hv) = available; do sleep 3; done'"
check "Alle Dienste healthy (≤ 7 min)" sut "timeout 420 sh -c 'until systemctl --user -M hv-vault@ is-active -q havora-vault-vaultwarden.service && systemctl --user -M hv-identity@ is-active -q havora-identity-authelia.service && systemctl --user -M hv-proxy@ is-active -q havora-proxy-caddy.service; do sleep 5; done'"
sut "systemd-run --unit=e2e-smtp-sink python3 /root/smtp-sink.py 10.77.0.1 1025 /root/smtp-sink" >/dev/null 2>&1
check "havora-ldap-e2e nach Neustart" id_e2e ldap-account e2e
check "Status ohne WARN/CRIT" sut "! /usr/lib/check_mk_agent/local/havora | grep -E '^[123] '"
check "apply -n nach Neustart leer" idempotent

echo "== DANE: Schlüssel des Wildcard-Zertifikats"
check "Stand: tlsa, Zertifikat und Auslieferung passen" dane stand
check "Zertifikat gelöscht, Caddy neu: neues Zertifikat, gleicher Schlüssel" dane ohne-zertifikat
check "Erneuerung (Pebble 120 s): gleicher Schlüssel" dane erneuerung
check "rotate-key prepare/activate: neuer Schlüssel nur bewusst" dane wechsel
check "Idempotenz nach dem Schlüsselwechsel" idempotent

if [ "$keep" != --keep ]; then
	qm stop "$vmid" >/dev/null 2>&1
	qm destroy "$vmid" --purge >/dev/null
	echo "== VM $vmid gelöscht"
fi
echo "== Ergebnis: $failed Fehler"
[ "$failed" -eq 0 ]
