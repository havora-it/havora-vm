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
	ip netns list | grep -qw lan && exit 0
	# Internes Netz "lan" (in access.internal_networks)
	ip netns add lan
	ip link add hv-lan type veth peer name hv-lan-ns
	ip link set hv-lan-ns netns lan
	ip addr add 172.31.99.1/24 dev hv-lan
	ip link set hv-lan up
	ip -n lan addr add 172.31.99.7/24 dev hv-lan-ns
	ip -n lan link set hv-lan-ns up
	ip -n lan link set lo up
	ip -n lan route add default via 172.31.99.1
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
status-gruen)
	# havora status, --checkmk und --json ohne WARN/CRIT
	havora status >/tmp/e2e-status.txt || { cat /tmp/e2e-status.txt; exit 1; }
	! havora status --checkmk | grep -E '^[123] ' || exit 1
	! /usr/lib/check_mk_agent/local/havora | grep -E '^[123] ' || exit 1
	havora status --json | python3 -c '
import json, sys
d = json.load(sys.stdin)
bad = [c for c in d["checks"] if c["state"] != 0]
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
	# Caddy (Journal von hv-proxy) und sshd werden zerlegt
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
	# Fehlanmeldungen an Authelia von 192.0.2.7 über Caddy: Sperre durch
	# CrowdSec, der nftables-Bouncer verwirft danach die Pakete; 192.0.2.8
	# bleibt erreichbar
	py extern 192.0.2.7 bruteforce 30
	wait_for 60 sh -c "[ -n \"\$(cscli decisions list -i 192.0.2.7 -o raw | tail -n +2)\" ]" || { echo "keine Decision für 192.0.2.7"; cscli alerts list; exit 1; }
	echo "MESSUNG Sperre 192.0.2.7: $(decided 192.0.2.7)"
	wait_for 40 sh -c "nft list table ip crowdsec | grep -q '192.0.2.7'" || { echo "nicht im nft-Set"; exit 1; }
	wait_for 30 sh -c "! ip netns exec extern ping -c1 -W2 -I 192.0.2.7 192.0.2.1" || { echo "192.0.2.7 kommt noch durch"; exit 1; }
	if py extern 192.0.2.7 reachable; then echo "sso von 192.0.2.7 noch erreichbar"; exit 1; fi
	py extern 192.0.2.8 reachable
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
	cscli decisions delete -i "$2" >/dev/null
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
