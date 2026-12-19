#!/bin/sh
# ssh_opts wird bewusst aufgeteilt, Befehle für die Gegenseite bewusst
# lokal zusammengesetzt
# shellcheck disable=SC2029,SC2086
# Szenario Minimal-Ausstattung: havora-core/-host, -firewall, -crowdsec,
# -identity und -proxy (optional -admin) zusammen auf bashclub OS (Muster run-s1.sh). Als root
# auf dem Proxmox-Host: frische VM aus der testing-ISO, Pakete und
# Antwortdatei aus <eingabe> (minimal/eingabe.sh), Prüfungen des
# Zusammenspiels, danach VM löschen (--keep: behalten).
#
# Aufruf: run-minimal.sh <eingabe> [--keep]
#   VMID, IP, MAC, PORT: Test-VM und Port des Antwortdatei-Servers
#   CROWDSEC_APT_URI: Kanal des Spiegels (Vorgabe testing)
#   LAN2: zweites internes Netz (/24, Vorgabe 10.92.<VMID mod 100>) an der
#     zweiten Netzwerkkarte der VM (net1 an vmbr1); der Server bekommt .1,
#     ein Client im Netz-Namespace e2e<VMID> auf dem Proxmox-Host .7
#   <eingabe>/desec.env (optional, nie ins Repo): zum Schluss echtes
#     Wildcard von Let's Encrypt Staging per DNS-01 über deSEC (ADR 0016);
#     DESEC_DOMAIN, DESEC_ZONE, DESEC_TOKEN (eingeschränkter Server-Token)
set -u
input=$(cd "$1" && pwd)
keep=${2:-}
vmid=${VMID:-9280}
ip=${IP:-10.91.0.180}
mac=${MAC:-52:54:00:91:01:80}
infra=10.91.0.20
domain=e2e.example.org
apt_uri=${CROWDSEC_APT_URI:-https://repo.bashclub.org/havora/thirdparty-testing}
lan2=${LAN2:-10.92.$((vmid % 100))}
mac2=$(printf '52:54:00:92:%02x:%02x' $((vmid / 100 % 256)) $((vmid % 100)))
ns2=e2e$vmid
failed=0
out=/tmp/e2e-minimal-$vmid
: >"$out-messung.txt"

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
	grep '^MESSUNG ' "$out-check.txt" | sed 's/^MESSUNG //' >>"$out-messung.txt"
}
# Prüfungen aus minimal/checks.sh auf dem Testserver
mc() { sut "E2E_DOMAIN=$domain bash /root/e2e/checks.sh $*"; }
cs() { sut "sh /root/e2e/crowdsec-checks.sh $*"; }
wait_sut() {
	sleep 15
	for _ in $(seq 60); do sut true 2>/dev/null && return 0; sleep 5; done
	return 1
}
idempotent() { sut "havora apply -n | grep -qx 'Keine Änderungen.'"; }
# require_sso False: identity.samadcon.require_sso in der Antwortdatei
# abschalten (Original nach /root/havora.yaml.vor-notfall); require_sso True:
# Original zurück (Vorgabe true, Format bleibt für spätere sed-Prüfungen)
require_sso() {
	if [ "$1" = False ]; then
		echo "cp -p /var/lib/havora/havora.yaml /root/havora.yaml.vor-notfall && python3 -c 'import yaml; p=\"/var/lib/havora/havora.yaml\"; d=yaml.safe_load(open(p)); d.setdefault(\"identity\", {}).setdefault(\"samadcon\", {})[\"require_sso\"]=False; open(p, \"w\").write(yaml.safe_dump(d, allow_unicode=True, sort_keys=False))'"
	else
		echo "cp -p /root/havora.yaml.vor-notfall /var/lib/havora/havora.yaml"
	fi
}
# Client im zweiten internen Netz: Netz-Namespace auf dem Proxmox-Host, per
# veth an vmbr1 (nur für die Dauer des Tests)
lan2_up() {
	lan2_down
	ip netns add "$ns2" &&
		ip link add "${ns2}h" type veth peer name "${ns2}n" &&
		ip link set "${ns2}n" netns "$ns2" &&
		ip link set "${ns2}h" master vmbr1 up &&
		ip -n "$ns2" addr add "$lan2.7/24" dev "${ns2}n" &&
		ip -n "$ns2" link set "${ns2}n" up &&
		ip -n "$ns2" link set lo up
}
lan2_down() {
	ip link del "${ns2}h" 2>/dev/null
	ip netns del "$ns2" 2>/dev/null
	return 0
}
# lan2_samba: Samba-Ports von .7 aus auf der zweiten Netzwerkkarte des Servers
lan2_samba() {
	ip netns exec "$ns2" sh -c "for p in 53 88 389 445 636 3268; do timeout 3 bash -c \"</dev/tcp/$lan2.1/\$p\" || { echo \"Port \$p zu\"; exit 1; }; done"
}
trap lan2_down EXIT

echo "== VM $vmid ($ip) mit bashclub OS aus der ISO"
PORT=${PORT:-8280} sh "$input/bashclub-os-sut.sh" "$vmid" "$ip" "$mac" || { echo "Installation gescheitert"; exit 1; }
wait_sut || { echo "Testserver nicht erreichbar"; exit 1; }

# Zweite Netzwerkkarte im laufenden Betrieb (virtio, Hotplug)
qm set "$vmid" --net1 "virtio=$mac2,bridge=vmbr1" >/dev/null
lan2_up || { echo "Namespace $ns2 auf dem Proxmox-Host gescheitert"; exit 1; }
thp=$(infra "sudo tang-show-keys" | head -1)
disk=$(sut "ls /dev/disk/by-id/ | grep -m1 'drive-scsi1$'")
sut "mkdir -p /root/e2e"
# desec.env erst am Ende und nur bei Bedarf (0600)
set --
for f in "$input"/*; do [ "${f##*/}" = desec.env ] || set -- "$@" "$f"; done
scp $ssh_opts -q -r "$@" "root@$ip:/root/e2e/"
sut "cp /root/e2e/crowdsec-apt-source.sh /root/e2e/havora-thirdparty.asc /root/"
check "Installer-Ersatz (rpool/hv, Tang, Test-Registry, Spiegel $apt_uri)" sut "CROWDSEC_APT_URI='$apt_uri' sh /root/e2e/sut-prepare.sh /dev/disk/by-id/$disk http://$infra $thp $infra"
check "Testnetz: Pebble, Knot, Namespaces extern und lan" mc testnetz
sut "sed -e 's/__TANG_THP__/$thp/' -e 's|^crowdsec:\$|crowdsec:\\n  apt: {uri: \"$apt_uri\"}|' -e 's|^  internal_networks: \\[\\(.*\\)\\]|  internal_networks: [\\1, $lan2.0/24]|' /root/e2e/havora.yaml >/root/havora.yaml"
check "Zweite Netzwerkkarte: $lan2.1/24" mc lan2 "$mac2" "$lan2.1/24"
check "Antwortdatei (Wurzel der ACME-CA)" mc antwortdatei
check "Pakete installieren" sut "DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -qq -y /root/e2e/*.deb"
check "Test-Modul oidctest" mc modul
sut "cat /root/e2e/staende.txt" | sed 's/^/       Stand: /'
[ "$failed" -eq 0 ] || { echo "== Abbruch: Aufbau gescheitert ($failed Fehler)"; exit 1; }

echo "== Installation"
check "havora validate" sut "havora validate"
check "havora apply (Exit-Code 0)" sut "havora apply"
check "Idempotenz: zweites apply ändert nichts (apply -n leer)" idempotent
check "Idempotenz: zweiter Lauf von apply ändert nichts" sut "havora apply | grep -qx 'Keine Änderungen.'"
check "Samba, Authelia, SAMADCON, Caddy healthy (status --json)" mc healthy
mc smtp >/dev/null 2>&1
check "Zertifikat *.$domain von der ACME-CA an sso und admin" mc cert

echo "== Signaturprüfung der Images (policy.json, ADR 0019)"
check "Policy erzwungen: unsigniert (havora-test/unsigned:1) und andere Registry abgewiesen, root und rootless" mc signatur
check "Eigene Policy eines Dienstnutzers: status WARN, apply warnt" mc signatur-locker

echo "== Anmeldung über Caddy (sso.$domain, von außen)"
check "sso: Anmeldeseite, HSTS, ohne Server-Kennung" mc e2e extern 192.0.2.8 headers
check "OIDC-Discovery: issuer, Endpunkte, JWKS" mc e2e extern 192.0.2.8 discovery
check "AD-Nutzer e2e-anna (Domain Admins), e2e-bert" mc e2e extern 192.0.2.8 users
check "Erste Anmeldung: Passwort, Code per Mail, TOTP einrichten, Anmeldung mit TOTP" mc e2e extern 192.0.2.8 totp
check "TOTP für e2e-bert" mc e2e extern 192.0.2.8 totp-bert
check "OIDC: Code-Flow mit PKCE über Caddy" mc e2e extern 192.0.2.8 oidc

echo "== Verwaltung admin.$domain (SAMADCON) nur intern"
check "Von außen: 403, auch mit 2FA" mc e2e extern 192.0.2.8 admin-extern
check "Aus internal_networks (lan): Anmeldung, SAMADCON nur für Admins" mc e2e lan 172.31.99.7 admin-intern
check "Von der Infra-VM (10.91.0.20, intern): 302 zur Anmeldung" infra "curl -sk -o /dev/null -w '%{http_code} %{redirect_url}' --resolve admin.$domain:443:$ip https://admin.$domain/ | grep -q '^302 https://sso.$domain/'"
check "SAMADCON über Authelia (lan): Header-Fälschung, Nutzer anlegen, Passwort zurücksetzen, Audit, Abmelden, 9443 zu" mc e2e lan 172.31.99.7 samadcon-sso
check "SAMADCON direkt auf 127.0.0.1:9443: nur mit Remote-User (require_sso)" sut "python3 /root/e2e/identity-e2e.py samadcon"
if sut "test -f /usr/share/havora/modules/admin/module.yaml"; then
	echo "== Verwaltungsoberfläche havora-admin an der Wurzel von admin.$domain (ADR 0033)"
	check "Von außen: 403 für /, /module, /ad/, /api/v1 (auch mit 2FA)" mc e2e extern 192.0.2.8 havora-admin-extern
	check "Aus lan: alle Ansichten 200, apply mit Audit-Eintrag, ohne Token 403, Nicht-Admin 403" mc e2e lan 172.31.99.7 havora-admin
	check "Direkt am Proxy vorbei (Unix-Socket, kein TCP 9480): gefälschter Remote-User 401" mc admin-direkt
	check "Sandbox unter systemd: ohne Neustart, keine Seccomp-Verstöße, Läufer ohne Fehler" mc admin-sandbox
	check "Idempotenz danach" idempotent
fi
echo "== Reservierte Namen havora-* (havora-identity 0.21.0, SAMADCON 0.6.27)"
check "Dienstkonten (havora-authelia, havora-ldap-*) in OU Havora-System, Schreibschutz und Reset-Deny mitgezogen" sut "python3 /root/e2e/identity-e2e.py system-ou"
check "Platzhalter havora: deaktiviert in Havora-System, samba-tool doppelt abgewiesen, Löschschutz über LDAP" sut "python3 /root/e2e/identity-e2e.py reserved-placeholder havora"
check "SAMADCON (lan): havora-test, Havora-Test2, havora abgewiesen; Havora-System nur lesbar" mc e2e lan 172.31.99.7 samadcon-reserved
check "Fremde Konten havora-e2e und e2e-havx (Mail havora-x@): Authelia ohne sie, Status CRIT" sut "python3 /root/e2e/identity-e2e.py reserved-conflict"
check "Aufräumen: Status wieder OK, nichts automatisch gelöscht" sut "python3 /root/e2e/identity-e2e.py reserved-cleanup"
echo "== Notfallweg SAMADCON ohne Authelia (identity.samadcon.require_sso)"
check "require_sso: false, apply" sut "$(require_sso False) && havora apply"
check "SAMADCON wieder healthy" sut "timeout 300 sh -c 'until bash /root/e2e/checks.sh healthy; do sleep 10; done'"
check "Anmeldung direkt ohne Authelia möglich" sut "python3 /root/e2e/identity-e2e.py samadcon-without-sso"
check "require_sso: true, apply" sut "$(require_sso True) && havora apply"
check "SAMADCON wieder healthy" sut "timeout 300 sh -c 'until bash /root/e2e/checks.sh healthy; do sleep 10; done'"
check "Anmeldung direkt wieder nur mit Remote-User" sut "python3 /root/e2e/identity-e2e.py samadcon"
check "Idempotenz danach" idempotent

echo "== Firewall"
check "nmap von außen: nur 80/443 (TCP), UDP nichts offen" mc nmap
check "Aus lan: SSH erreichbar" mc ssh-lan
# Samba auf allen internen Schnittstellen: nftables leitet per DNAT auf die
# Dienst-Adresse um, Podman veröffentlicht nur dort und auf 127.0.0.1
check "Aus internal_networks (Infra-VM): DNS, Kerberos, LDAP, LDAPS, SMB" infra "for p in 53 88 389 636 445; do timeout 3 bash -c \"</dev/tcp/$ip/\$p\" || { echo \"Port \$p zu\"; exit 1; }; done"
check "Zweite Netzwerkkarte ($lan2.1, Client $lan2.7): DNS, Kerberos, LDAP, SMB, GC" lan2_samba
check "Aus lan (veth) erreichbar; aus extern weder öffentlich noch intern" mc samba-netze "$ip" "$lan2.1"
check "forward-Policy drop: Container auf 0.0.0.0 von außen nicht erreichbar" mc forward-drop

echo "== CrowdSec"
check "Engine, Bouncer, sync, Import-Timer aktiv" cs dienste
check "Zugriffe von Caddy und sshd werden zerlegt" mc erfassung
check "Fehlanmeldungen an Authelia (192.0.2.7) → Sperrseite von CrowdSec, 192.0.2.8 und intern frei" mc bruteforce-authelia
check "Szenario havora/identity-login-bf aus dem Journal von Authelia" mc authelia-szenario
check "Anmeldesperre läuft ab (2 min), 192.0.2.7 wieder frei" mc sperre-ablauf 192.0.2.7
mc entsperren 192.0.2.7 >/dev/null 2>&1
check "CrowdSec-Status grün" cs status

echo "== Status"
check "Wiederherstellungsschlüssel ausdrucken und bestätigen" mc recovery-ausdruck
check "havora status, --checkmk, --json grün" mc status-gruen
sut "havora status" >"$out-status.txt" 2>&1
sed 's/^/       /' "$out-status.txt"
check "Idempotenz nach den Prüfungen" idempotent

echo "== Domain und Realm nach der Einrichtung fest"
check "validate und apply weisen neue Domain bzw. neuen Realm ab" mc realm-fest
check "Idempotenz danach" idempotent

echo "== Neustart, Entsperren über Tang"
sut "systemctl reboot" 2>/dev/null
check "Testserver wieder erreichbar" wait_sut
check "rpool/hv entsperrt" sut "timeout 120 sh -c 'until test \$(zfs get -H -o value keystatus rpool/hv) = available; do sleep 3; done'"
check "Alle Container healthy (≤ 7 min)" sut "timeout 420 sh -c 'until bash /root/e2e/checks.sh healthy; do sleep 10; done'"
mc netze >/dev/null 2>&1
mc smtp >/dev/null 2>&1
check "havora status, --checkmk, --json grün" mc status-gruen
check "apply -n nach Neustart leer" idempotent
check "Anmeldung mit TOTP über Caddy (Zertifikat und SQLite erhalten)" mc e2e extern 192.0.2.8 login
check "OIDC-Discovery nach Neustart" mc e2e extern 192.0.2.8 discovery
check "admin intern nach Neustart" mc e2e lan 172.31.99.7 admin-intern
check "SAMADCON über Authelia nach Neustart" mc e2e lan 172.31.99.7 samadcon-sso
check "Samba über die zweite Netzwerkkarte nach Neustart" lan2_samba
check "CrowdSec nach Neustart aktiv" cs dienste

if [ -f "$input/desec.env" ]; then
	echo "== Let's Encrypt Staging über deSEC"
	scp $ssh_opts -q "$input/desec.env" "root@$ip:/root/e2e/desec.env"
	sut "chmod 0600 /root/e2e/desec.env"
	ddomain=$(sed -n 's/^DESEC_DOMAIN=//p' "$input/desec.env")
	dzone=$(sed -n 's/^DESEC_ZONE=//p' "$input/desec.env")
	check "Antwortdatei auf $ddomain, deSEC, letsencrypt-staging" sut "python3 /root/e2e/minimal-desec.py /root/e2e/desec.env"
	check "havora apply mit deSEC" sut "havora apply"
	check "Zertifikat *.$ddomain von Let's Encrypt (STAGING)" sut "E2E_DOMAIN=$ddomain bash /root/e2e/proxy-checks.sh zertifikat-staging"
	check "Server-Token darf nur _acme-challenge schreiben (ADR 0016)" sut "E2E_DOMAIN=$ddomain bash /root/e2e/proxy-checks.sh desec-nur-acme $dzone"
	check "Erneuerung: Caddy verwaltet das Zertifikat (ACME-Konto, Ablauf)" sut "E2E_DOMAIN=$ddomain bash /root/e2e/checks.sh erneuerung"
	check "Idempotenz mit deSEC" idempotent
	sut "rm -f /root/e2e/desec.env"
fi

if [ "$keep" != --keep ]; then
	qm stop "$vmid" >/dev/null 2>&1
	qm destroy "$vmid" --purge >/dev/null
	echo "== VM $vmid gelöscht"
fi
if [ -s "$out-messung.txt" ]; then
	echo "== Messwerte"
	sed 's/^/       /' "$out-messung.txt"
fi
echo "== Ergebnis: $failed Fehler"
[ "$failed" -eq 0 ]
