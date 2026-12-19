#!/bin/bash
# Prüfungen der Minimal-Ausstattung auf dem Testserver, als root (Aufruf
# aus run-minimal.sh: checks.sh <prüfung> [args]). Zeilen mit MESSUNG sind
# Messwerte. Testnetz (Pebble, Knot, Namespace "extern") aus
# freehold-proxy/tests/vm/checks.sh (hier proxy-checks.sh).
#
# Netze aus Sicht des Servers:
#   extern  192.0.2.7, 192.0.2.8, 2001:db8:e2e::7 (öffentlich), Server 192.0.2.1
#   lan     172.31.99.7 (access.internal_networks), Server 172.31.99.1
set -u
export LC_ALL=C
domain=${E2E_DOMAIN:-e2e.example.org}
dir=$(cd "$(dirname "$0")" && pwd)

wait_for() {
	local secs=$1
	shift
	for _ in $(seq "$secs"); do
		"$@" >/dev/null 2>&1 && return 0
		sleep 1
	done
	"$@"
}
# py <namespace> <quelle> <schritt…>: minimal-e2e.py aus einem Namespace
py() {
	local ns=$1 src=$2 connect=192.0.2.1
	shift 2
	[ "$ns" = lan ] && connect=172.31.99.1
	ip netns exec "$ns" env E2E_CONNECT=$connect E2E_SOURCE="$src" python3 "$dir/minimal-e2e.py" "$@"
}
# dns_udp <namespace> <server> <name>: DNS-Anfrage (SOA) über UDP, Exit-Code 0 bei Antwort
dns_udp() {
	ip netns exec "$1" python3 - "$2" "$3" <<'PY'
import socket, struct, sys
server, name = sys.argv[1], sys.argv[2]
q = struct.pack(">HHHHHH", 0x4e32, 0x0100, 1, 0, 0, 0)
q += b"".join(bytes([len(p)]) + p.encode() for p in name.split(".")) + b"\0" + struct.pack(">HH", 6, 1)
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.settimeout(3)
s.sendto(q, (server, 53))
try:
    data = s.recv(512)
except OSError:
    sys.exit(1)
sys.exit(0 if data[:2] == q[:2] else 1)
PY
}
decided() {
	cscli decisions list -i "$1" -o json | python3 -c '
import json, sys
alerts = json.load(sys.stdin) or []
print(" ".join(sorted({d["scenario"] for a in alerts for d in a.get("decisions") or []})))'
}
# parsed <quelle>: Zeilen einer Erfassung, die CrowdSec zerlegt hat
parsed() {
	cscli metrics show acquisition -o json | python3 -c '
import json, sys
d = json.load(sys.stdin)
d = d.get("acquisition", d)
print(sum(v.get("parsed", 0) for k, v in d.items() if sys.argv[1] in k))' "$1"
}

case $1 in
testnetz)
	set -e
	bash "$dir/proxy-checks.sh" testnetz
	# Das Test-Backend von freehold-proxy belegt 127.0.0.1:9091 (dort
	# lauscht hier das echte Authelia)
	systemctl stop e2e-backend
	# Platzhalter-Passwort des Test-SMTP (proxy-checks.sh legt secrets.yaml an)
	echo 'smtp_password: e2e-platzhalter-smtp' >>/root/secrets.yaml
	bash "$0" netze
	DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -qq -y nmap >/dev/null
	;;
netze)
	# Nach einem Neustart: Namespaces neu ("extern" wie in proxy-checks.sh)
	set -e
	if ! ip netns list | grep -qw extern; then
		ip netns add extern
		ip link add hv-e2e type veth peer name hv-e2e-ns
		ip link set hv-e2e-ns netns extern
		ip addr add 192.0.2.1/24 dev hv-e2e
		ip addr add 2001:db8:e2e::1/64 dev hv-e2e nodad
		ip link set hv-e2e up
		for a in 192.0.2.7/24 192.0.2.8/24; do ip -n extern addr add "$a" dev hv-e2e-ns; done
		ip -n extern addr add 2001:db8:e2e::7/64 dev hv-e2e-ns nodad
		ip -n extern link set hv-e2e-ns up
		ip -n extern link set lo up
		ip -n extern route add default via 192.0.2.1
		ip -n extern -6 route add default via 2001:db8:e2e::1
	fi
	# Internes Netz "lan": Seit freehold-proxy (tests/vm/checks.sh testnetz →
	# lannetz) gibt es ihn schon mit 192.168.77.0/24 an hv-lan; früher hörte
	# netze dann hier auf, und 172.31.99.0/24 (access.internal_networks)
	# fehlte bis zum ersten Neustart (Volllauf 2026-11-12: alle Prüfungen aus
	# lan liefen ins Leere). Jetzt: lan wie bei freehold-proxy (auch nach
	# einem Neustart, sonst fehlt 192.168.77.1 in den Fakten und das Caddyfile
	# weicht ab), dazu 172.31.99.0/24 auf derselben Leitung
	ip netns list | grep -qw lan || bash "$dir/proxy-checks.sh" lannetz
	ip -n lan -4 addr show dev hv-lan-ns | grep -q ' 172\.31\.99\.7/' && exit 0
	ip addr add 172.31.99.1/24 dev hv-lan
	ip -n lan addr add 172.31.99.7/24 dev hv-lan-ns
	;;
antwortdatei)
	bash "$dir/proxy-checks.sh" antwortdatei
	;;
modul)
	# Test-Modul oidctest (OIDC-Client) wie ein installiertes Modulpaket
	mkdir -p /usr/share/havora/modules/oidctest
	cp "$dir/oidctest/module.yaml" /usr/share/havora/modules/oidctest/
	;;
smtp)
	systemctl is-active -q e2e-smtp-sink ||
		systemd-run --unit=e2e-smtp-sink python3 "$dir/smtp-sink.py" 10.77.0.1 1025 /root/smtp-sink >/dev/null
	;;
healthy)
	# Alle Container der Minimal-Ausstattung aktiv und healthy (status --json)
	havora status --json | python3 -c '
import json, sys
want = {("identity", "samba"), ("identity", "authelia"), ("identity", "samadcon"), ("proxy", "caddy")}
seen = set()
for c in json.load(sys.stdin)["containers"]:
    if c["oneshot"]:
        continue
    print(c["service"], c["component"], c["active_state"], c["health"])
    if c["active_state"] == "active" and c["health"] == "healthy":
        seen.add((c["service"], c["component"]))
missing = want - seen
if missing:
    print("nicht healthy:", sorted(missing))
    sys.exit(1)'
	;;
recovery-ausdruck)
	# Ausdruck des Wiederherstellungsschlüssels wie beim Kunden (ADR 0025):
	# PDF in tmpfs, Zeilen abtippen (pdftotext), verify; sonst bleibt
	# "Havora Wiederherstellung" auf WARN
	command -v pdftotext >/dev/null || DEBIAN_FRONTEND=noninteractive apt-get install -qq -y poppler-utils >/dev/null
	pdf=/dev/shm/e2e-ausdruck.pdf
	rm -f "$pdf" /dev/shm/e2e-zeilen
	havora recovery print -o "$pdf" || exit 1
	pdftotext -layout "$pdf" - | sed -nE 's/^ *[1-4] +(([0-9a-f]{4} +){3}[0-9a-f]{4}) +([0-9a-f]{2}) *$/\1 \3/p' >/dev/shm/e2e-zeilen
	rc=0
	havora recovery verify --code-file /dev/shm/e2e-zeilen || rc=1
	rm -f "$pdf" /dev/shm/e2e-zeilen
	exit $rc
	;;
signatur)
	# policy.json von havora-host (ADR 0019): Umleitung, Symlink, Standard
	# reject; als root und rootless (hv-identity) wird ein unsigniertes Image
	# abgewiesen, ein signiertes gezogen
	unsigned=registry.havora-it.de/havora-test/unsigned:1
	signed=registry.havora-it.de/havora-proxy/caddy:2.11
	dpkg-divert --list /etc/containers/policy.json | grep -q 'by havora-host' || { echo "keine Umleitung"; exit 1; }
	[ "$(readlink /etc/containers/policy.json)" = /usr/share/havora/containers/policy.json ] || { echo "kein Symlink"; exit 1; }
	python3 -c 'import json; p=json.load(open("/etc/containers/policy.json")); assert p["default"] == [{"type": "reject"}], p["default"]' || exit 1
	echo "OK Policy von havora-host, Standard reject"
	uid=$(id -u hv-identity)
	as_user() { runuser -u hv-identity -- env HOME="$(getent passwd hv-identity | cut -d: -f6)" XDG_RUNTIME_DIR=/run/user/$uid sh -c "cd /tmp && $*"; }
	for who in root hv-identity; do
		if [ $who = root ]; then pull() { podman pull -q "$1"; }; else pull() { as_user "podman pull -q $1"; }; fi
		if pull $unsigned >/tmp/e2e-unsigned.txt 2>&1; then
			echo "FEHLER $who: unsigniertes Image gezogen"; exit 1
		fi
		grep -qiE 'signature|rejected' /tmp/e2e-unsigned.txt || { tail -3 /tmp/e2e-unsigned.txt; echo "$who: abgewiesen, aber nicht wegen der Signatur"; exit 1; }
		echo "OK $who: unsigniert abgewiesen ($(grep -oiE -m1 'A signature was required[^"]*|[^:]*signature[^:]*' /tmp/e2e-unsigned.txt | head -1))"
		pull $signed >/dev/null 2>/tmp/e2e-signed.txt || { tail -3 /tmp/e2e-signed.txt; echo "$who: signiertes Image nicht gezogen"; exit 1; }
		echo "OK $who: signiert gezogen"
	done
	# Andere Registry (hier dieselbe Test-Registry unter ihrer Adresse, also
	# ohne Internet): Standard reject, auch für ein von uns signiertes Image
	if podman pull -q --tls-verify=false 10.91.0.20/havora-proxy/caddy:2.11 >/tmp/e2e-foreign.txt 2>&1; then
		echo "Image aus fremder Registry gezogen"; exit 1
	fi
	grep -q 'rejected by policy' /tmp/e2e-foreign.txt || { tail -2 /tmp/e2e-foreign.txt; echo "nicht von der Policy abgewiesen"; exit 1; }
	echo "OK andere Registry (10.91.0.20 direkt): rejected by policy"
	havora status --checkmk | grep -q '^0 "Havora Signaturprüfung"' || { havora status --checkmk | grep Signatur; exit 1; }
	echo "OK status: Signaturprüfung grün"
	;;
signatur-locker)
	# Lockerere Policy eines Dienstnutzers: status WARN, apply -n warnt;
	# danach aufräumen
	home=$(getent passwd hv-identity | cut -d: -f6)
	install -d -o hv-identity -g hv-identity "$home/.config" "$home/.config/containers"
	echo '{"default": [{"type": "insecureAcceptAnything"}]}' >"$home/.config/containers/policy.json"
	rc=0
	havora status --checkmk | grep -q '^1 "Havora Signaturprüfung".*hv-identity' || { echo "status ohne WARN"; rc=1; }
	havora apply -n 2>&1 | grep -q 'podman/policy: hv-identity' || { echo "apply ohne Warnung"; rc=1; }
	rm -f "$home/.config/containers/policy.json"
	havora status --checkmk | grep -q '^0 "Havora Signaturprüfung"' || { echo "nach dem Aufräumen nicht grün"; rc=1; }
	exit $rc
	;;
status-gruen)
	# havora status, --checkmk und --json ohne WARN/CRIT; ausgenommen
	# Havora Backup: Der Testserver repliziert nicht, das ist CRIT
	# (Entscheidung 7d, havora-core >= 0.90.0) und wird hier gezielt geprüft
	havora status >/tmp/e2e-status.txt || { cat /tmp/e2e-status.txt; exit 1; }
	backup='keine Replikation eingerichtet (backup.zsync.enabled: false): die Daten liegen nur auf diesem Server, kein Backup'
	grep -qxF "CRIT Backup: $backup" /tmp/e2e-status.txt || { echo "Tabelle ohne CRIT Backup"; exit 1; }
	havora status --checkmk | grep -qxF "2 \"Havora Backup\" replication=0 $backup" || { echo "--checkmk ohne CRIT Backup"; exit 1; }
	! havora status --checkmk | grep -v '"Havora Backup"' | grep -E '^[123] ' || exit 1
	! /usr/lib/check_mk_agent/local/havora | grep -v '"Havora Backup"' | grep -E '^[123] ' || exit 1
	havora status --json | python3 -c '
import json, sys
d = json.load(sys.stdin)
backup = [c for c in d["checks"] if c["id"] == "backup"]
if not backup or backup[0]["state"] != 2:
    sys.exit("--json ohne CRIT backup: %r" % backup)
bad = [c for c in d["checks"] if c["state"] != 0 and c["id"] != "backup"]
print("Prüfungen:", len(d["checks"]), "nicht OK:", [(c["id"], c["state"]) for c in bad])
sys.exit(1 if bad else 0)'
	;;
cert)
	# Wildcard von Pebble an sso und admin
	for n in sso admin; do
		wait_for 180 sh -c "echo | openssl s_client -connect 127.0.0.1:10443 -servername $n.$domain 2>/dev/null | openssl x509 -noout -issuer | grep -q Pebble" || exit 1
	done
	curl -sk https://127.0.0.1:15000/roots/0 >/root/e2e-acme-root.pem
	;;
nmap)
	# Portscan aus "extern" (IPv4 und IPv6): offen nur 80 und 443 (TCP)
	# bzw. WireGuard (UDP); alles andere gefiltert (Policy drop)
	ip netns exec extern nmap -n -Pn -sS -p- --min-rate 5000 -oG - -S 192.0.2.7 192.0.2.1 >/tmp/e2e-nmap4.txt 2>&1
	ip netns exec extern nmap -n -Pn -6 -sS -p- --min-rate 5000 -oG - 2001:db8:e2e::1 >/tmp/e2e-nmap6.txt 2>&1
	ip netns exec extern nmap -n -Pn -sU -p 53,88,123,137,389,464,500,51820,3478,5353 -oG - -S 192.0.2.7 192.0.2.1 >/tmp/e2e-nmapu.txt 2>&1
	rc=0
	for f in 4 6; do
		open=$(grep -o '[0-9]*/open/tcp' /tmp/e2e-nmap$f.txt | cut -d/ -f1 | sort -n | xargs)
		echo "MESSUNG nmap IPv$f TCP offen: $open"
		[ "$open" = "80 443" ] || rc=1
	done
	# UDP: "open|filtered" heißt keine Antwort; offen darf nur WireGuard sein
	# (antwortet auf Fremdes nicht, erscheint also auch als open|filtered)
	u=$(grep -o '[0-9]*/open/udp' /tmp/e2e-nmapu.txt | cut -d/ -f1 | xargs)
	echo "MESSUNG nmap UDP offen: ${u:-keiner}"
	[ -z "$u" ] || rc=1
	exit $rc
	;;
ssh-lan)
	# SSH aus "lan" (internal_networks) erreichbar, von außen nicht (nmap)
	ip netns exec lan timeout 3 bash -c "</dev/tcp/172.31.99.1/22"
	;;
forward-drop)
	# Rootful Container auf 0.0.0.0 veröffentlicht (Netavark: DNAT + forward):
	# lokal erreichbar, von außen nicht (forward-Policy drop), aus lan nicht
	img=registry.havora-it.de/havora-proxy/caddy:2.11
	podman run -d --rm --name e2e-forward -p 18099:8080 "$img" caddy respond --listen :8080 e2e-forward >/dev/null || exit 1
	rc=0
	wait_for 20 sh -c "curl -s --max-time 3 http://127.0.0.1:18099/ | grep -q e2e-forward" || { echo "lokal nicht erreichbar"; rc=1; }
	if ip netns exec extern curl -s --max-time 5 http://192.0.2.1:18099/ | grep -q e2e-forward; then echo "von außen erreichbar"; rc=1; fi
	if ip netns exec lan curl -s --max-time 5 http://172.31.99.1:18099/ | grep -q e2e-forward; then echo "aus lan erreichbar"; rc=1; fi
	nft list chain inet host forward | grep -q 'policy drop' || { echo "forward ohne policy drop"; rc=1; }
	podman stop -t 1 e2e-forward >/dev/null
	exit $rc
	;;
erfassung)
	# Caddy (Journal von hv-proxy) und sshd werden zerlegt. Eigene Zugriffe
	# auf Caddy: Die Metriken der Engine zählen erst seit ihrem letzten
	# Start, frühere Zugriffe reichen nicht immer
	for i in 1 2 3; do
		ip netns exec lan curl -sk -o /dev/null --max-time 5 --resolve "sso.$domain:443:172.31.99.1" \
			"https://sso.$domain/e2e-erfassung$i" || true
	done
	for i in 1 2 3; do
		ip netns exec lan ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
			-o ConnectTimeout=3 -o LogLevel=ERROR "e2e-erfassung$i@172.31.99.1" true 2>/dev/null
	done
	wait_for 60 sh -c "[ \$(cscli metrics show acquisition -o json | python3 -c '
import json, sys
d = json.load(sys.stdin); d = d.get(\"acquisition\", d)
print(sum(v.get(\"parsed\", 0) for k, v in d.items() if \"havora-proxy-caddy\" in k))') -gt 0 ]" || { echo "Caddy nicht zerlegt"; cscli metrics show acquisition; exit 1; }
	wait_for 60 sh -c "[ \$(cscli metrics show acquisition -o json | python3 -c '
import json, sys
d = json.load(sys.stdin); d = d.get(\"acquisition\", d)
print(sum(v.get(\"parsed\", 0) for k, v in d.items() if \"ssh.service\" in k))') -gt 0 ]" || { echo "sshd nicht zerlegt"; cscli metrics show acquisition; exit 1; }
	echo "MESSUNG zerlegt: Caddy $(parsed havora-proxy-caddy), sshd $(parsed ssh.service)"
	;;
bruteforce-authelia)
	# Anmeldesperre (havora-identity >= 0.61.0, havora-crowdsec >= 0.7.0,
	# havora-proxy >= 0.36.0): 6 Fehlanmeldungen an Authelia von 192.0.2.7
	# über Caddy sperren die Adresse über das Szenario
	# havora/identity-login-bf, nur im Caddy-Bouncer (Sperrseite), nicht in
	# der Firewall; 192.0.2.8 bleibt erreichbar, das interne Netz (lan) wird
	# auch nach 8 Fehlanmeldungen nicht gesperrt
	# Menschentempo (alle 3 s): Schnelles Feuer sperrt zusätzlich das
	# Hub-Szenario LePresidente/http-generic-401-bf (4 h, auch nftables)
	py extern 192.0.2.7 bruteforce 6 3
	wait_for 60 sh -c "cscli decisions list -i 192.0.2.7 -o raw | grep -q 'havora/identity-login-bf'" || { echo "keine Decision havora/identity-login-bf für 192.0.2.7"; cscli alerts list; exit 1; }
	echo "MESSUNG Sperre 192.0.2.7: $(decided 192.0.2.7)"
	gesperrt() {
		[ "$(ip netns exec extern curl -sk -o /tmp/e2e-sperrseite.html -w '%{http_code}' --max-time 5 \
			--interface 192.0.2.7 --resolve "sso.$domain:443:192.0.2.1" "https://sso.$domain/")" = 403 ]
	}
	wait_for 40 gesperrt || { echo "192.0.2.7 bekommt von Caddy kein 403"; exit 1; }
	# Sperrseite ab havora-proxy 0.36.0 (enable_caddy_error), vorher leeres 403
	if dpkg --compare-versions "$(dpkg-query -W -f '${Version}' havora-proxy)" ge 0.36.0; then
		grep -q 'Zugang vorübergehend gesperrt' /tmp/e2e-sperrseite.html || { echo "keine Sperrseite"; head -c 300 /tmp/e2e-sperrseite.html; exit 1; }
		grep -q '<strong>192.0.2.7</strong>' /tmp/e2e-sperrseite.html || { echo "Sperrseite ohne Adresse"; exit 1; }
		echo "OK Sperrseite: $(grep -o '<h1>[^<]*</h1>' /tmp/e2e-sperrseite.html)"
	else
		echo "MESSUNG Sperre ohne Sperrseite (havora-proxy < 0.36.0)"
	fi
	# Firewall-Bouncer übernimmt Anmeldesperren nicht (scenarios_not_containing),
	# sonst sähe der Browser nur eine Zeitüberschreitung
	if nft list set inet havora-crowdsec crowdsec-blacklists 2>/dev/null | grep -q '192\.0\.2\.7'; then
		echo "192.0.2.7 im nft-Set (Anmeldesperre gehört nur in Caddy)"; exit 1
	fi
	py extern 192.0.2.8 reachable
	py lan 172.31.99.7 bruteforce 8 3
	sleep 20
	if cscli decisions list -i 172.31.99.7 -o raw | tail -n +2 | grep -q .; then echo "internes Netz gesperrt"; exit 1; fi
	py lan 172.31.99.7 reachable
	echo "OK intern (172.31.99.7) nach 8 Fehlanmeldungen nicht gesperrt"
	;;
sperre-ablauf)
	# Nach Ablauf der Sperre (crowdsec.login_ban_duration, hier 2m) geht es
	# von allein wieder: Decision weg, sso antwortet ohne Sperrseite
	wait_for 240 sh -c "! cscli decisions list -i '$2' -o raw | grep -q 'havora/identity-login-bf'" || { echo "Sperre für $2 läuft nicht ab"; exit 1; }
	wait_for 40 py extern "$2" reachable || { echo "$2 nach Ablauf nicht erreichbar"; exit 1; }
	echo "OK Sperre von $2 abgelaufen, wieder erreichbar"
	;;
erneuerung)
	# Caddy verwaltet das Zertifikat selbst (Erneuerung ab 2/3 der Laufzeit):
	# Konto und Zertifikat von Staging im Speicher von hv-proxy, gültig > 30 Tage
	d="/srv/hv/proxy/data/caddy/certificates/acme-staging-v02.api.letsencrypt.org-directory/wildcard_.$domain"
	[ -d "$d" ] || { echo "kein verwaltetes Zertifikat"; exit 1; }
	ls /srv/hv/proxy/data/caddy/acme/acme-staging-v02.api.letsencrypt.org-directory/users/*/*.json >/dev/null || { echo "kein ACME-Konto"; exit 1; }
	openssl x509 -in "$d/wildcard_.$domain.crt" -noout -checkend $((30 * 86400)) || exit 1
	echo "MESSUNG Staging-Zertifikat: $(openssl x509 -in "$d/wildcard_.$domain.crt" -noout -issuer -enddate | tr '\n' ' ')"
	;;
entsperren)
	# Der Caddy-Bouncer holt Entscheidungen nur alle 15 s (ticker_interval):
	# warten, bis die Adresse sso wieder erreicht (sonst 403 aus dem Cache bzw.
	# Zeitüberschreitung über nftables)
	cscli decisions delete -i "$2" >/dev/null
	case $2 in
	192.0.2.*)
		wait_for 60 sh -c "ip netns exec extern curl -sk -o /dev/null -w '%{http_code}' --max-time 3 \
			--interface '$2' --resolve 'sso.$domain:443:192.0.2.1' 'https://sso.$domain/' | grep -q '^[23]'"
		;;
	esac
	;;
lan2)
	# Zweite Netzwerkkarte (net1, MAC $2) im zweiten internen Netz $3 (CIDR),
	# dauerhaft über NetworkManager
	dev=$(ip -o link | awk -v m="$2" 'tolower($0) ~ m { sub(":", "", $2); print $2 }')
	[ -n "$dev" ] || { echo "Netzwerkkarte $2 fehlt"; exit 1; }
	nmcli -t -f NAME con show | grep -qx e2e-lan2 ||
		nmcli con add type ethernet ifname "$dev" con-name e2e-lan2 ipv4.method manual \
			ipv4.addresses "$3" ipv6.method disabled >/dev/null
	nmcli con up e2e-lan2 >/dev/null
	echo "OK $dev: $(ip -4 -o addr show dev "$dev" | awk '{print $4}')"
	;;
samba-netze)
	# Samba aus "lan" (veth, internal_networks) über 172.31.99.1 erreichbar,
	# aus "extern" weder über die öffentliche noch über interne Adressen
	# ($@: weitere eigene Adressen, z. B. zweite Netzwerkkarte)
	shift
	rc=0
	for p in 53 88 389 445 636 3268; do
		ip netns exec lan timeout 3 bash -c "</dev/tcp/172.31.99.1/$p" 2>/dev/null || { echo "lan: Port $p zu"; rc=1; }
	done
	dns_udp lan 172.31.99.1 "ad.$domain" || { echo "lan: DNS (UDP) ohne Antwort"; rc=1; }
	for a in 192.0.2.1 "$@"; do
		for p in 53 88 389 445 636; do
			if ip netns exec extern timeout 3 bash -c "</dev/tcp/$a/$p" 2>/dev/null; then echo "extern: $a:$p offen"; rc=1; fi
		done
		if dns_udp extern "$a" "ad.$domain"; then echo "extern: DNS auf $a antwortet"; rc=1; fi
	done
	# Podman veröffentlicht nie auf einer öffentlichen Adresse
	if ss -Hltnu | awk '{print $5}' | grep -E '^(192\.0\.2\.1|0\.0\.0\.0|\[::\]|\*):1(0053|0088|0389|0445|0636)$'; then echo "Samba auf öffentlicher Adresse"; rc=1; fi
	[ $rc -eq 0 ] && echo "OK lan erreicht Samba, extern nicht ($*)"
	exit $rc
	;;
authelia-szenario)
	# Die Fehlanmeldungen (bruteforce-authelia) erkennt das Szenario
	# havora/identity-login-bf (Parser havora/identity-login-logs) aus dem
	# Journal von Authelia; die Collection LePresidente/authelia ist entfernt
	wait_for 60 sh -c "cscli alerts list -o json | grep -q 'havora/identity-login-bf'" || { cscli alerts list; exit 1; }
	if cscli collections list -o raw | grep -q 'LePresidente/authelia'; then echo "LePresidente/authelia noch installiert"; exit 1; fi
	cscli alerts list -o json | python3 -c '
import json, sys
alerts = json.load(sys.stdin) or []
seen = sorted({(a["scenario"], a["source"]["value"]) for a in alerts if "login" in a["scenario"] or "authelia" in a["scenario"]})
print("MESSUNG Authelia-Szenarien:", seen)'
	echo "MESSUNG Authelia zerlegt: $(parsed havora-identity-authelia)"
	;;
realm-fest)
	# Domain bzw. Realm nach der Einrichtung: validate und apply weisen ab,
	# smb.conf und Antwortdatei bleiben unverändert
	live=/var/lib/havora/havora.yaml
	cp -p "$live" /root/havora.yaml.vorher
	sum=$(sha256sum /srv/hv/identity/etc/smb.conf)
	msg="Die Domain kann nach der Einrichtung nicht geändert werden, der Server muss neu aufgesetzt werden."
	realm=AD.${domain^^}
	sed "s/^domain: {primary: $domain}/domain: {primary: neu.example.org}/" "$live" >/root/havora-neu.yaml
	grep -q 'primary: neu.example.org' /root/havora-neu.yaml || { echo "Domain nicht ersetzt"; exit 1; }
	rc=0
	havora validate -c /root/havora-neu.yaml >/tmp/e2e-realm.txt 2>&1 || rc=$?
	cat /tmp/e2e-realm.txt
	[ $rc -eq 1 ] || { echo "validate: Exit-Code $rc"; exit 1; }
	grep -qF "FEHLER identity/realm: $msg" /tmp/e2e-realm.txt || exit 1
	grep -qF "Realm eingerichtet $realm (sam.ldb)" /tmp/e2e-realm.txt || exit 1
	# Realm ausdrücklich geändert, Domain gleich
	# Abschnitt identity fehlt in der Antwortdatei der Minimal-Ausstattung meist
	if grep -q '^identity:$' "$live"; then
		sed "s/^identity:\$/identity:\\n  realm: dc.$domain/" "$live" >/root/havora-realm.yaml
	else
		{ cat "$live"; printf 'identity:\n  realm: dc.%s\n' "$domain"; } >/root/havora-realm.yaml
	fi
	grep -q "realm: dc.$domain" /root/havora-realm.yaml || { echo "Realm nicht eingefügt"; exit 1; }
	rc=0
	havora validate -c /root/havora-realm.yaml >/tmp/e2e-realm2.txt 2>&1 || rc=$?
	cat /tmp/e2e-realm2.txt
	[ $rc -eq 1 ] || { echo "Realm-Änderung nicht abgewiesen (Exit-Code $rc)"; exit 1; }
	grep -qF "$msg" /tmp/e2e-realm2.txt || exit 1
	# apply mit der geänderten Antwortdatei: abgewiesen, nichts geändert
	install -m 0600 /root/havora-neu.yaml "$live"
	rc=0
	havora apply >/tmp/e2e-realm3.txt 2>&1 || rc=$?
	install -m 0600 /root/havora.yaml.vorher "$live"
	cat /tmp/e2e-realm3.txt
	[ $rc -ne 0 ] || { echo "apply nicht abgewiesen"; exit 1; }
	grep -qF "$msg" /tmp/e2e-realm3.txt || exit 1
	[ "$(sha256sum /srv/hv/identity/etc/smb.conf)" = "$sum" ] || { echo "smb.conf geändert"; exit 1; }
	echo "OK validate und apply weisen die Änderung ab (Exit-Code $rc), smb.conf unverändert"
	;;
admin-direkt)
	# havora-admin am Proxy vorbei. Ab havora-admin 0.5.0 nur noch über den
	# Unix-Socket /run/havora-proxy/admin.sock (root:hv-proxy 0660), kein
	# TCP-Port 9480; ältere Pakete weiter über 127.0.0.1:9480
	sock=/run/havora-proxy/admin.sock
	if [ -S "$sock" ]; then
		if ss -Hltn 'sport = :9480' | grep -q .; then
			echo "TCP-Port 9480 offen:"; ss -Hltnp 'sport = :9480'; exit 1
		fi
		perm=$(stat -c '%A %U %G' "$sock")
		[ "$perm" = "srw-rw---- root hv-proxy" ] || { echo "Socket $sock: $perm, erwartet srw-rw---- root hv-proxy"; exit 1; }
		# fremder lokaler Nutzer kommt nicht an den Socket (curl: Exit-Code 7)
		rc=0
		runuser -u nobody -- curl -s -o /dev/null --unix-socket "$sock" http://admin/healthz || rc=$?
		[ "$rc" = 7 ] || { echo "nobody erreicht den Socket (curl Exit-Code $rc)"; exit 1; }
		cu() { curl --unix-socket "$sock" "$@"; }
		base=http://admin
		where="Socket $sock (kein TCP 9480, nobody abgewiesen)"
	else
		cu() { curl "$@"; }
		base=http://127.0.0.1:9480
		where="127.0.0.1:9480"
	fi
	# gefälschter Remote-User ohne Cookie zählt nicht (401), healthz ohne Anmeldung
	test "$(cu -s "$base/healthz")" = ok
	code=$(cu -s -o /dev/null -w '%{http_code}' -H 'Remote-User: e2e-anna' -H 'Remote-Groups: Domain Admins' "$base/")
	[ "$code" = 401 ] || { echo "gefälschter Remote-User: HTTP $code, erwartet 401"; exit 1; }
	code=$(cu -s -o /dev/null -w '%{http_code}' -H 'Cookie: havora_session=gefaelscht' "$base/module")
	[ "$code" = 302 ] || [ "$code" = 401 ] || { echo "falsches Cookie: HTTP $code, erwartet 302/401"; exit 1; }
	echo "OK $where: Remote-User ohne Cookie 401, falsches Cookie $code"
	;;
admin-sandbox)
	# Sandbox unter echtem systemd: Webdienst läuft ohne Neustart, Läufer hat
	# mindestens einmal gearbeitet, keine Seccomp-Abbrüche (SIGSYS) im Journal
	for u in havora-admin-web.service havora-admin-run.socket; do
		systemctl is-active -q "$u" || { echo "$u nicht aktiv"; systemctl status --no-pager "$u" | tail -5; exit 1; }
	done
	restarts=$(systemctl show -P NRestarts havora-admin-web.service)
	[ "$restarts" = 0 ] || { echo "havora-admin-web neu gestartet: $restarts"; exit 1; }
	[ "$(systemctl show -P User havora-admin-web.service)" = hv-admin ] || { echo "Webdienst nicht als hv-admin"; exit 1; }
	for p in NoNewPrivileges MemoryDenyWriteExecute ProtectSystem PrivateDevices RestrictAddressFamilies SystemCallFilter; do
		echo "OK havora-admin-web $p=$(systemctl show -P "$p" havora-admin-web.service | cut -c1-60)"
	done
	echo "MESSUNG havora-admin-web Speicher $(($(systemctl show -P MemoryCurrent havora-admin-web.service) / 1024 / 1024)) MiB"
	exposure=$(systemd-analyze security havora-admin-web.service 2>/dev/null | sed -n 's/.*Overall exposure level for .*: \([0-9.]*\).*/\1/p')
	echo "OK systemd-analyze security havora-admin-web: $exposure"
	# Seccomp-Verstöße meldet der Kernel als audit type=1326 (comm python3)
	if journalctl -k -b --no-pager -o cat 2>/dev/null | grep 'type=1326' | grep -q 'comm="havora-admin\|comm="python3'; then
		journalctl -k -b --no-pager -o cat | grep 'type=1326' | tail -3
		echo "Seccomp-Verstoß im Kernel-Log"; exit 1
	fi
	if journalctl -b --no-pager -u havora-admin-web.service -u 'havora-admin-run@*' -p err -o cat | grep -q .; then
		journalctl -b --no-pager -u havora-admin-web.service -u 'havora-admin-run@*' -p err -o cat | tail -5
		exit 1
	fi
	runs=$(journalctl -b --no-pager -o cat -u 'havora-admin-run@*' | wc -l)
	echo "OK Läufer (havora-admin-run@): $runs Zeilen, keine Fehler; Webdienst ohne Neustart"
	;;
e2e)
	# e2e <namespace> <quelle> <schritt…>
	shift
	py "$@"
	;;
*)
	echo "unbekannte Prüfung: $1" >&2
	exit 2
	;;
esac
