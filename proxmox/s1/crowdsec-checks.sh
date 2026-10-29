#!/bin/sh
# Prüfungen von havora-crowdsec auf dem Testserver, als root; Aufruf durch
# run-s1.sh: crowdsec-checks.sh <prüfung> [argumente]. Exit-Code 0 = OK.
# Messwerte gehen mit "MESSUNG" nach stdout (run-s1.sh zeigt sie an).
set -eu
# apt-cache und Co. übersetzen ihre Ausgabe
export LC_ALL=C
cmd=$1
shift

ns=hv-e2e-att          # Netz-Namespace des simulierten Angreifers
host_ip=192.0.2.1      # TEST-NET-1: weder privat noch reserviert gefiltert

# Elemente eines Sets des Bouncers (Name enthält die Herkunft)
set_count() {
	nft -j list table "$1" | python3 -c '
import json, sys
d = json.load(sys.stdin)["nftables"]
print(sum(len(x["set"].get("elem", [])) for x in d if "set" in x and sys.argv[1] in x["set"]["name"]))' "$2"
}

# Decisions in der Datenbank je Grund (zählt auch Doppelte, cscli
# decisions list zeigt jede Adresse nur einmal)
active() {
	curl -fsS http://127.0.0.1:6060/metrics | awk -v r="$1" '
		/^cs_active_decisions\{/ && index($0, "reason=\"" r) { n += $NF } END { print n + 0 }'
}

decided() {
	cscli decisions list -i "$1" -o json | python3 -c '
import json, sys
alerts = json.load(sys.stdin) or []
print(" ".join(sorted({d["scenario"] for a in alerts for d in a.get("decisions") or []})))'
}

list_state() {
	python3 -c 'import json, sys; s = json.load(open(sys.argv[1])); print(s.get(sys.argv[2], ""))' \
		"/srv/hv/crowdsec/lists/$1.json" "$2"
}

wait_for() {
	# wait_for <sekunden> <befehl…>
	t=$1
	shift
	while ! "$@" >/dev/null 2>&1; do
		t=$((t - 2))
		[ "$t" -gt 0 ] || return 1
		sleep 2
	done
}

case "$cmd" in
set-count)
	set_count "$1" blacklists
	;;
dienste)
	systemctl is-active -q crowdsec.service crowdsec-firewall-bouncer.service \
		havora-crowdsec-sync.service havora-crowdsec-import.timer
	;;
lapi-lokal)
	test "$(ss -Hltn 'sport = :8180' | awk '{print $4}' | sort -u)" = 127.0.0.1:8180
	test "$(ss -Hltn 'sport = :6060' | awk '{print $4}' | sort -u)" = 127.0.0.1:6060
	;;
capi-aus)
	test ! -s /etc/crowdsec/online_api_credentials.yaml
	test ! -s /etc/havora/crowdsec/online_api_credentials.yaml
	! cscli capi status >/dev/null 2>&1
	journalctl -b -u crowdsec.service | grep -q "push and pull to Central API disabled"
	! journalctl -b -u crowdsec.service | grep -q "api.crowdsec.net"
	;;
bouncer)
	# Genau ein Bouncer (der von havora), Abruf vor höchstens 2 Minuten
	cscli bouncers list -o json | python3 -c '
import calendar, json, sys, time
b = json.load(sys.stdin)
assert [x["name"] for x in b] == ["havora-firewall"], b
pulled = calendar.timegm(time.strptime(b[0]["last_pull"][:19], "%Y-%m-%dT%H:%M:%S"))
assert time.time() - pulled < 120, b[0]["last_pull"]'
	;;
tabellen)
	tables=$(nft list tables)
	echo "$tables" | grep -qx "table inet host"
	echo "$tables" | grep -qx "table ip crowdsec"
	echo "$tables" | grep -qx "table ip6 crowdsec6"
	;;
spamhaus)
	systemctl start havora-crowdsec-import@spamhaus-drop.service havora-crowdsec-import@spamhaus-dropv6.service
	v4=$(list_state spamhaus-drop count)
	v6=$(list_state spamhaus-dropv6 count)
	echo "MESSUNG Spamhaus DROP: $v4 Netze in $(list_state spamhaus-drop seconds) s, DROPv6: $v6 Netze in $(list_state spamhaus-dropv6 seconds) s; verworfen v4: $(list_state spamhaus-drop dropped)"
	echo "MESSUNG $(list_state spamhaus-drop copyright)"
	test "$v4" -gt 1000 && test "$v6" -gt 20
	test "$(active havora-list:spamhaus-drop:)" -eq "$v4"
	# Das Intervall-Set fasst benachbarte Netze zusammen: etwas weniger Elemente
	wait_for 40 sh -c "test \$(sh $0 set-count 'ip crowdsec') -ge $((v4 - 50))"
	wait_for 40 sh -c "test \$(sh $0 set-count 'ip6 crowdsec6') -ge $((v6 - 5))"
	;;
doppelte)
	# Zweiter Import: neue Generation, alte gelöscht, keine Doppelten
	before=$(active havora-list:spamhaus-drop:)
	gen1=$(list_state spamhaus-drop generation)
	systemctl start havora-crowdsec-import@spamhaus-drop.service
	after=$(active havora-list:spamhaus-drop:)
	gen2=$(list_state spamhaus-drop generation)
	# Ohne Wechsel (gleicher Grund) legt cscli alles neu an: zum Vergleich
	f=$(mktemp)
	python3 -c 'import json; [print(json.loads(l)["cidr"]) for l in open("/srv/hv/crowdsec/lists/spamhaus-drop.data") if "cidr" in l]' | sort -u >"$f"
	cscli decisions import -i "$f" --format values --scope range --duration 1h --reason e2e-doppelt >/dev/null 2>&1
	cscli decisions import -i "$f" --format values --scope range --duration 1h --reason e2e-doppelt >/dev/null 2>&1
	naive=$(active e2e-doppelt)
	cscli decisions delete --scenario e2e-doppelt >/dev/null 2>&1
	rm -f "$f"
	echo "MESSUNG Decisions spamhaus-drop vor/nach erneutem Import: $before/$after (Generation $gen1 → $gen2); ohne Wechsel nach zwei Importen: $naive"
	test "$before" -eq "$after" && test "$gen1" != "$gen2"
	;;
e2e-liste)
	systemctl start havora-crowdsec-import@e2e.service
	echo "MESSUNG e2e-Liste: verworfen $(list_state e2e dropped)"
	test "$(decided 203.0.113.7)" = "havora-list:e2e:$(list_state e2e generation)"
	cscli decisions list -r 198.51.100.0/24 -o json | grep -q 'havora-list:e2e:'
	for a in 127.0.0.1 10.77.0.10 192.0.2.200 10.91.0.20; do
		test -z "$(decided "$a")" || { echo "$a gesperrt"; exit 1; }
	done
	! cscli decisions list -r 10.0.0.0/8 -o json | grep -q 'havora-list'
	wait_for 30 sh -c "nft list set ip crowdsec crowdsec-blacklists-cscli-import | grep -q 203.0.113.7"
	;;
allowlist)
	# WireGuard-Peer, internes Netz, crowdsec.allowlist: cscli weist ab
	for a in "-i 10.77.0.10" "-i 10.91.0.20" "-r 10.91.0.0/24" "-i 192.0.2.200"; do
		# shellcheck disable=SC2086 # -i/-r und Wert
		if cscli decisions add $a -d 1h >/dev/null 2>&1; then
			echo "angenommen: $a"
			exit 1
		fi
	done
	cscli allowlists inspect havora -o json | grep -q '"10.77.0.0/24"'
	;;
firewall-reload)
	before=$(set_count "ip crowdsec" blacklists)
	systemctl reload havora-firewall.service
	sleep 2
	test "$(set_count "ip crowdsec" blacklists)" -eq "$before"
	nft list tables | grep -qx "table inet host"
	echo "MESSUNG Elemente in ip crowdsec vor und nach reload havora-firewall: $before"
	;;
angreifer)
	# Netz-Namespace mit 192.0.2.7 und 192.0.2.200 am Testserver (192.0.2.1).
	# SSH ist nur intern erreichbar: 192.0.2.0/24 vorübergehend in
	# internal_v4, damit sshd die Versuche sieht (reload havora-firewall
	# stellt den Stand wieder her)
	ip netns add "$ns"
	ip link add hv-e2e type veth peer name hv-e2e-ns
	ip link set hv-e2e-ns netns "$ns"
	ip addr add "$host_ip/24" dev hv-e2e
	ip link set hv-e2e up
	ip -n "$ns" addr add 192.0.2.7/24 dev hv-e2e-ns
	ip -n "$ns" addr add 192.0.2.200/24 dev hv-e2e-ns
	ip -n "$ns" link set hv-e2e-ns up
	ip -n "$ns" link set lo up
	nft add element inet host internal_v4 "{ 192.0.2.0/24 }"
	ip netns exec "$ns" ping -c1 -W2 -I 192.0.2.7 "$host_ip" >/dev/null
	ip netns exec "$ns" ping -c1 -W2 -I 192.0.2.200 "$host_ip" >/dev/null
	;;
bruteforce)
	# 12 Anmeldeversuche mit unbekannten Nutzern von <quelle>
	for i in $(seq 12); do
		ip netns exec "$ns" ssh -b "$1" -o BatchMode=yes -o StrictHostKeyChecking=no \
			-o UserKnownHostsFile=/dev/null -o ConnectTimeout=3 -o LogLevel=ERROR \
			"e2e-angreifer$i@$host_ip" true 2>/dev/null || true
	done
	;;
gesperrt)
	wait_for 30 sh -c "cscli decisions list -i $1 -o json | grep -q 'crowdsecurity/ssh'"
	echo "MESSUNG Sperre für $1: $(decided "$1"), Dauer $(cscli decisions list -i "$1" -o json | python3 -c 'import json,sys; print(json.load(sys.stdin)[0]["decisions"][0]["duration"])')"
	# Der Bouncer holt alle 10 s; danach kommt von dort nichts mehr an
	wait_for 30 sh -c "! ip netns exec $ns ping -c1 -W2 -I $1 $host_ip"
	;;
nicht-gesperrt)
	test -z "$(decided "$1")"
	if [ "${2:-}" = ping ]; then
		ip netns exec "$ns" ping -c1 -W2 -I "$1" "$host_ip" >/dev/null
	fi
	;;
angreifer-weg)
	cscli decisions delete -i 192.0.2.7 >/dev/null 2>&1 || true
	ip netns del "$ns" 2>/dev/null || true
	ip link del hv-e2e 2>/dev/null || true
	systemctl reload havora-firewall.service
	! nft list set inet host internal_v4 | grep -q 192.0.2
	;;
status)
	out=$(/usr/lib/check_mk_agent/local/havora-crowdsec)
	echo "MESSUNG $out"
	echo "$out" | grep -q '^0 "Havora CrowdSec"'
	echo "$out" | grep -q "The Spamhaus Project"
	;;
neustart)
	systemctl is-active -q crowdsec.service crowdsec-firewall-bouncer.service havora-crowdsec-sync.service
	test "$(active havora-list:spamhaus-drop:)" -gt 1000
	wait_for 40 sh -c "nft list set ip crowdsec crowdsec-blacklists-cscli-import | grep -q 203.0.113.7"
	;;
spiegel)
	# Kandidat und installierte Version kommen aus dem Spiegel (Pinning 990)
	apt-cache policy crowdsec crowdsec-firewall-bouncer-nftables
	apt-cache policy crowdsec | grep -A1 '^ \*\*\*' | grep -q 'havora/thirdparty' ||
		apt-cache policy crowdsec | grep -q '990 https://repo.bashclub.org/havora/thirdparty'
	test -f /etc/apt/apt.conf.d/51havora-thirdparty
	;;
vorversionen)
	# Vorletzte Version von crowdsec im Spiegel, für apt-get install
	# paket=version. Den Bouncer nicht: havora-crowdsec verlangt die
	# neueste Version (>= 0.0.36), das Update läuft auf demselben Weg
	apt-get -o DPkg::Lock::Timeout=300 update -qq
	v=$(apt-cache madison crowdsec | awk -F'|' '/havora\/thirdparty/ { gsub(/ /, "", $2); print $2 }' | sed -n 2p)
	test -n "$v" || { echo "keine Vorversion von crowdsec im Spiegel" >&2; exit 1; }
	printf 'crowdsec=%s ' "$v"
	;;
update-gemeldet)
	out=$(/usr/lib/check_mk_agent/local/havora-crowdsec)
	echo "MESSUNG vor dem Update: $out"
	echo "$out" | grep -q "Update bereit: crowdsec "
	;;
update)
	before=$(dpkg-query -W -f '${Package}=${Version} ' crowdsec crowdsec-firewall-bouncer-nftables)
	apt-get -o DPkg::Lock::Timeout=300 update -qq
	unattended-upgrade --dry-run -v 2>&1 | grep -E "Allowed origins|Checking: crowdsec" | head -5
	unattended-upgrade -v >/tmp/uu.log 2>&1 || { tail -30 /tmp/uu.log; exit 1; }
	after=$(dpkg-query -W -f '${Package}=${Version} ' crowdsec crowdsec-firewall-bouncer-nftables)
	echo "MESSUNG Update per unattended-upgrades: $before→ $after"
	for p in crowdsec crowdsec-firewall-bouncer-nftables; do
		inst=$(dpkg-query -W -f '${Version}' "$p")
		cand=$(apt-cache policy "$p" | awk '/Candidate:/ { print $2 }')
		test "$inst" = "$cand" || { echo "$p: $inst statt $cand"; exit 1; }
	done
	test "$before" != "$after"
	;;
vor-update)
	printf '%s %s %s\n' "$(active havora-list:spamhaus-drop:)" "$(set_count 'ip crowdsec' blacklists)" \
		"$(set_count 'ip6 crowdsec6' blacklists)" >/root/vor-update.txt
	echo "MESSUNG vor dem Update (Decisions spamhaus-drop, Elemente v4, v6): $(cat /root/vor-update.txt)"
	;;
nach-update)
	# Der Bouncer muss nach dem Update von selbst wieder laufen (prerm
	# stoppt crowdsec und damit den Bouncer, postinst startet nur crowdsec)
	wait_for 60 systemctl is-active -q crowdsec.service crowdsec-firewall-bouncer.service
	read -r decisions v4 v6 </root/vor-update.txt
	test "$(active havora-list:spamhaus-drop:)" -eq "$decisions"
	wait_for 60 sh -c "test \$(sh $0 set-count 'ip crowdsec') -ge $((v4 - 5)) && test \$(sh $0 set-count 'ip6 crowdsec6') -ge $((v6 - 5))"
	echo "MESSUNG nach dem Update: $(active havora-list:spamhaus-drop:) $(set_count 'ip crowdsec' blacklists) $(set_count 'ip6 crowdsec6' blacklists); $(/usr/lib/check_mk_agent/local/havora-crowdsec | cut -c1-160)"
	;;
mitschnitt-start)
	setsid nohup tcpdump -i any -nn -l -s0 port 53 >/root/dns.log 2>/dev/null </dev/null &
	sleep 1
	;;
mitschnitt)
	# Hub und Datendateien von CrowdSec sind erlaubt, die Central API
	# (crowdsec.central_api: false) nicht
	names=$(grep -oE '[A-Za-z0-9.-]*crowdsec\.net' /root/dns.log | tr '[:upper:]' '[:lower:]' | sort | uniq -c | tr '\n' ' ')
	echo "MESSUNG DNS-Anfragen *.crowdsec.net seit der Installation: ${names:-keine}"
	test -s /root/dns.log
	! grep -qiE '(^|[ .])(api|papi\.api)\.crowdsec\.net' /root/dns.log
	;;
gesperrte-daten)
	! systemctl is-active -q crowdsec.service
	! systemctl is-active -q crowdsec-firewall-bouncer.service
	;;
*)
	echo "unbekannte Prüfung: $cmd" >&2
	exit 2
	;;
esac
