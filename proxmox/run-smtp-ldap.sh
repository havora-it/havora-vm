#!/bin/sh
# Befehle für die Gegenseite werden bewusst lokal zusammengesetzt
# shellcheck disable=SC2029,SC2086
# E2E Minimal-Ausstattung mit vault und cloud: SMTP (smtp() von havora-core
# 0.13.2) ohne havora-mail direkt über smtp, entfernte Felder als Fehler,
# LDAP-Lesekonto eines Testmoduls (ldap_accounts), DANE (Schlüssel des
# Wildcard-Zertifikats bleibt), zuletzt mit havora-mail: alle Module über
# Stalwart (Konto je Modul, 127.0.0.1), Stalwart über smtp als Smarthost mit
# DKIM. Als root auf dem Proxmox der Sandbox; Muster: run-e2e.sh von
# havora-vault.
#
# Aufruf: run-smtp-ldap.sh <eingabe> [--keep]
#   SKIP_SETUP=1: VM und Aufbau übernehmen (Fehlersuche)
# <eingabe>: aus smtp-ldap/eingabe.sh (Pakete wie beim E2E von havora-vault,
#   dazu havora-cloud und in mail/ havora-mail, Testmodul oidctest aus
#   havora-identity, mail-e2e.py, smtp-e2e.py und dane-e2e.sh)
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
smtp_e2e() { sut "python3 /root/smtp-e2e.py $*"; }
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
sut "cp /root/e2e/sut-prepare.sh /root/e2e/crowdsec-apt-source.sh /root/e2e/havora-thirdparty.asc /root/e2e/identity-e2e.py /root/e2e/smtp-sink.py /root/e2e/vault-e2e.py /root/e2e/mail-e2e.py /root/e2e/smtp-e2e.py /root/e2e/dane-e2e.sh /root/ && cp /root/e2e/oidctest/module.yaml /usr/share/havora/modules/oidctest/"
check "Installer-Ersatz (rpool/hv, Tang, Test-Registry)" sut "sh /root/sut-prepare.sh /dev/disk/by-id/$disk http://$infra $thp $infra"
check "Testnetz: Pebble, Knot, Namespace extern" pc testnetz
sut "systemctl stop e2e-backend.service"
# Testmodul oidctest (OIDC-Client, LDAP-Lesekonto havora-ldap-e2e), dazu
# havora-cloud ohne Office
sut "printf 'smtp_password: e2e-platzhalter-smtp\n' >>/root/secrets.yaml && sed -e 's/__TANG_THP__/$thp/' -e 's/^backup:/modules: {optional: [oidctest, cloud]}\ncloud: {office: {edition: \"off\"}}\nbackup:/' /root/e2e/havora.yaml >/root/havora.yaml"
check "Antwortdatei mit Wurzel der ACME-CA" pc antwortdatei
check "Pakete installieren (dazu ldap-utils)" sut "DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -qq -y /root/e2e/*.deb ldap-utils"
sut "dpkg-query -W 'havora-*'" | sed 's/^/       Stand: /'
[ "$failed" -eq 0 ] || { echo "== Abbruch: Aufbau gescheitert ($failed Fehler)"; exit 1; }

fi

echo "== Ohne havora-mail: Module senden direkt über smtp"
check "validate ohne Warnung zu smtp" sh -c "! ssh $ssh_opts root@$ip 'havora validate' 2>&1 | tee /dev/stderr | grep -E ' (smtp|identity/authelia/smtp|vault/smtp|cloud/smtp):'"
check "havora apply" sut "havora apply"
check "Idempotenz: apply -n leer" idempotent
check "Samba, Authelia, SAMADCON healthy" healthy identity "samba authelia samadcon"
check "Vaultwarden healthy" healthy vault vaultwarden
check "OpenCloud healthy" healthy cloud opencloud
check "Caddy healthy" healthy proxy caddy
check "Zertifikat *.$domain von der ACME-CA" pc zertifikat
sut "systemd-run --unit=e2e-smtp-sink python3 /root/smtp-sink.py 10.77.0.1 1025 /root/smtp-sink" >/dev/null 2>&1
check "Wurzel der Test-CA im Host, Vaultwarden neu gestartet" sut "cp /root/e2e-acme-root.pem /usr/local/share/ca-certificates/e2e-acme.crt && update-ca-certificates >/dev/null && systemctl --user -M hv-vault@ restart havora-vault-vaultwarden.service"
check "AD-Nutzer e2e-anna, e2e-bert" id_e2e users
check "Authelia sendet über smtp (senders.identity)" mail authelia "'Anmeldung <sso@$domain>'"
check "Passwortsafe sendet über smtp (Name Passwortsafe, noreply@<domain>)" mail vault "'Passwortsafe <noreply@$domain>'"
check "vaultwarden.env, opencloud.env: Relay aus smtp, kein AddHost für mail" sut "grep -qx 'SMTP_HOST=10.77.0.1' /srv/hv/vault/vaultwarden.env && grep -qx 'NOTIFICATIONS_SMTP_HOST=10.77.0.1' /srv/hv/cloud/opencloud.env && ! grep -rq 'AddHost=mail' /etc/containers/systemd/users/"
check "Dateiablage: Absender Dateiablage <noreply@$domain>, Zugang aus opencloud.env" sh -c "s=\$(ssh $ssh_opts root@$ip 'python3 /root/smtp-e2e.py cloud-send pruefung@extern.example') && ssh $ssh_opts root@$ip \"python3 /root/smtp-e2e.py sink \$s 'Dateiablage <noreply@$domain>'\""

echo "== Entfernte Felder: Fehler mit klarer Meldung"
sut "cp /var/lib/havora/havora.yaml /root/havora.yaml.neu"
answers 's=dict(d["smtp"]); s.pop("senders"); d.setdefault("identity", {}).setdefault("authelia", {})["smtp"]=s; d.setdefault("vault", {})["smtp"]=s; d.setdefault("cloud", {})["smtp"]=s'
ssh $ssh_opts "root@$ip" "havora validate" >"$out-alt.txt" 2>&1
echo "Exit $?" >>"$out-alt.txt"
sed 's/^/       /' "$out-alt.txt"
for f in identity/authelia/smtp vault/smtp cloud/smtp; do
	check "validate: FEHLER $f (gemeinsamer Abschnitt smtp)" grep -q "^FEHLER $f: entfernt: SMTP-Zugang nur noch im gemeinsamen Abschnitt smtp" "$out-alt.txt"
done
check "validate: Exit ungleich 0, keine Meldung zu additionalProperties" sh -c "! grep -qx 'Exit 0' $out-alt.txt && ! grep -q 'Additional properties' $out-alt.txt"
check "apply bricht ab" sh -c "! ssh $ssh_opts root@$ip 'havora apply -n' >/dev/null 2>&1"
sut "install -m 0600 /root/havora.yaml.neu /var/lib/havora/havora.yaml"
check "Antwortdatei zurück, Idempotenz" idempotent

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

# Vor Neustart und DANE: Der DANE-Teil lässt Pebble Zertifikate mit 120 s
# Laufzeit ausstellen, die Stalwart als abgelaufen verwirft
echo "== Mit havora-mail: Module über Stalwart, smtp ist Smarthost"
check "havora-mail installieren" sut "DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -qq -y /root/e2e/mail/*.deb"
answers 'd["mail"]={"log_level": "info", "dns_check": {"resolvers": ["127.0.1.53:53"]}}'
check "havora apply (zweiter Durchlauf mit den App-Passwörtern)" sut "havora apply >/root/apply-mail.txt 2>&1; rc=\$?; tail -5 /root/apply-mail.txt; test \$rc = 0"
check "Idempotenz: apply -n leer" idempotent
check "Stalwart healthy" healthy mail "stalwart"
check "Authelia healthy" healthy identity "authelia"
check "Vaultwarden healthy (mit mail)" healthy vault vaultwarden
check "OpenCloud healthy (mit mail)" healthy cloud opencloud
check "App-Passwörter der Module (0600 hv-mail)" smtp_e2e accounts identity vault cloud
check "Konfigurationen: mail.$domain:4587, eigenes Konto, AddHost" sut "grep -qx 'SMTP_HOST=mail.$domain' /srv/hv/vault/vaultwarden.env && grep -qx 'SMTP_PORT=4587' /srv/hv/vault/vaultwarden.env && grep -qx 'SMTP_USERNAME=havora-smtp-vault@$domain' /srv/hv/vault/vaultwarden.env && grep -qx 'NOTIFICATIONS_SMTP_USERNAME=havora-smtp-cloud@$domain' /srv/hv/cloud/opencloud.env && grep -q 'submission://mail.$domain:4587' /srv/hv/identity/authelia/configuration.yml && grep -rq 'AddHost=mail.$domain:169.254.1.3' /etc/containers/systemd/users/ && ! grep -rq '«secret:smtp_' /srv/hv/vault/vaultwarden.env /srv/hv/cloud/opencloud.env /srv/hv/identity/authelia/configuration.yml"
check "Stalwart: Smarthost aus smtp (Route smarthost 10.77.0.1:1025)" sut "python3 -c 'import json,sys; o=[x for x in json.load(open(\"/srv/hv/mail/etc/plan.json\"))[\"objects\"] if x[\"object\"]==\"MtaRoute\"]; v=o[0][\"value\"]; sys.exit(not (v[\"host\"]==\"10.77.0.1\" and v[\"port\"]==1025 and v.get(\"authUsername\")==\"havora\"))'"
since=$(sut "date +%s")
check "Authelia sendet über Stalwart (Code im Postfach von e2e-bert)" sh -c "ssh $ssh_opts root@$ip 'VAULT_ADDR=127.0.0.1 python3 /root/mail-e2e.py authelia-trigger' && ssh $ssh_opts root@$ip \"python3 /root/smtp-e2e.py imap e2e-bert 'Anmeldung <sso@$domain>' $since\""
check "Passwortsafe sendet über Stalwart zum Smarthost (Test-Mail nach außen)" mail vault "'Passwortsafe <noreply@$domain>'" pruefung@extern.example
check "Dateiablage über Stalwart zum Smarthost, DKIM d=$domain" sh -c "s=\$(ssh $ssh_opts root@$ip 'python3 /root/smtp-e2e.py cloud-send pruefung@extern.example') && ssh $ssh_opts root@$ip \"python3 /root/smtp-e2e.py sink \$s 'Dateiablage <noreply@$domain>' dkim\""
check "Modulkonto: fremder Absender abgewiesen" smtp_e2e foreign-sender
check "Modulkonto: Anmeldung nur von 127.0.0.1 (nicht von $ip)" smtp_e2e remote-login "$ip"
check "Neuladen von Stalwart legt keine neuen App-Passwörter an" sut "a=\$(cat /srv/hv/mail/smtp/vault) && systemctl --user -M hv-mail@ reload havora-mail-stalwart.service && test \"\$a\" = \"\$(cat /srv/hv/mail/smtp/vault)\""
check "Idempotenz" idempotent

echo "== Neustart"
sut "systemctl reboot" 2>/dev/null
check "Testserver wieder erreichbar" wait_sut
check "rpool/hv entsperrt" sut "timeout 120 sh -c 'until test \$(zfs get -H -o value keystatus rpool/hv) = available; do sleep 3; done'"
check "Alle Dienste healthy (≤ 7 min)" sut "timeout 420 sh -c 'until systemctl --user -M hv-mail@ is-active -q havora-mail-stalwart.service && systemctl --user -M hv-vault@ is-active -q havora-vault-vaultwarden.service && systemctl --user -M hv-identity@ is-active -q havora-identity-authelia.service && systemctl --user -M hv-proxy@ is-active -q havora-proxy-caddy.service; do sleep 5; done'"
sut "systemd-run --unit=e2e-smtp-sink python3 /root/smtp-sink.py 10.77.0.1 1025 /root/smtp-sink" >/dev/null 2>&1
check "havora-ldap-e2e nach Neustart" id_e2e ldap-account e2e
check "Nach Neustart: Dateiablage über Stalwart zum Smarthost (DKIM)" sh -c "s=\$(ssh $ssh_opts root@$ip 'python3 /root/smtp-e2e.py cloud-send pruefung@extern.example') && ssh $ssh_opts root@$ip \"python3 /root/smtp-e2e.py sink \$s 'Dateiablage <noreply@$domain>' dkim\""
# Ausdruck des Wiederherstellungsschlüssels (ADR 0025) gehört nicht zu diesem Szenario
check "Status ohne WARN/CRIT (außer Wiederherstellung, Backup, Mail-DNS/-Adressbuch, Hinweis ohne Virenscanner)" sut "! /usr/lib/check_mk_agent/local/havora | grep -v -e 'Havora Wiederherstellung' -e 'Havora Backup' -e 'Havora Mail' -e 'Havora Konfiguration\" changes=0 ' | grep -E '^[123] '"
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
