#!/bin/sh
# Volllauf, auf dem Testserver als root (aus volllauf-e2e.sh):
#   volllauf-checks.sh container-dns   havora status "Container-DNS" OK (havora-core
#                                      >= 0.135.0); nennt die Resolver einiger
#                                      Container (resolv.conf aus Podmans runroot)
#   volllauf-checks.sh bus-wobble      Wackler "Message recipient disconnected from
#                                      message bus" bei systemctl --user -M in apply,
#                                      apply-auto bzw. havora-Units; systemd-logind
#                                      beim Herunterfahren zählt nicht
#   volllauf-checks.sh reboot-window   Neustart nach Updates nur im Fenster der
#                                      Antwortdatei (bashclub-reboot.timer)
#   volllauf-checks.sh protection      Prüfung Schutzfunktionen OK, kein Hinweis
#                                      „Schutz abgeschaltet“ (havora-core >= 0.142.0)
#   volllauf-checks.sh checklist       havora rules ack, Punkt rules erledigt, keine
#                                      notices (havora-core >= 0.145.0)
#   volllauf-checks.sh security-txt    /.well-known/security.txt von außen auf einer
#                                      öffentlichen Site, Expires in der Zukunft
#                                      (havora-proxy >= 0.28.0)
#   volllauf-checks.sh answers-history havora answers set hin und zurück, Verlauf
#                                      nennt Pfad, alt und neu (havora-core >= 0.145.0)
#   volllauf-checks.sh turn-cert       coturn liefert auf 5349 das Zertifikat aus
#                                      /srv/hv/turn/tls, nicht den Platzhalter
#                                      (havora-turn >= 0.2.1, wartet bis 7 min)
cd /
case $1 in
container-dns)
	/usr/lib/check_mk_agent/local/havora >/tmp/volllauf-status.txt
	line=$(grep 'Container-DNS' /tmp/volllauf-status.txt | cut -c1-400)
	echo "OK Status: $line"
	for u in hv-mail hv-chat hv-cloud hv-identity hv-dms hv-vault; do
		uid=$(id -u "$u" 2>/dev/null) || continue
		for c in $(runuser -u "$u" -- env XDG_RUNTIME_DIR=/run/user/$uid podman ps --format '{{.Names}}' 2>/dev/null | head -2); do
			f=$(runuser -u "$u" -- env XDG_RUNTIME_DIR=/run/user/$uid podman inspect --format '{{.ResolvConfPath}}' "$c" 2>/dev/null)
			r=$(awk '/^nameserver/ {printf "%s ", $2}' "$f" 2>/dev/null)
			echo "OK $u/$c: nameserver ${r:-(keine resolv.conf, z. B. Netz eines Pods)}"
		done
	done
	printf '%s\n' "$line" | grep -q '^0 '
	;;
bus-wobble)
	f=0
	journalctl --no-pager -q -o short-iso 2>/dev/null | grep -i 'recipient disconnected' | grep -v 'systemd-logind' | head -10 | grep . && f=1
	grep -H -i 'recipient disconnected' /root/apply-*.txt 2>/dev/null | head -5 | grep . && f=1
	for h in $(havora apply-auto history --json 2>/dev/null | python3 -c 'import json,sys; print(" ".join(str(e["id"]) for e in json.load(sys.stdin)["entries"]))' 2>/dev/null); do
		havora apply-auto history --id "$h" 2>/dev/null | grep -i 'recipient disconnected' && f=1
	done
	test "$f" = 0
	;;
reboot-window)
	t=$(systemctl show bashclub-reboot.timer -p TimersCalendar --value 2>/dev/null)
	echo "OK bashclub-reboot.timer: $t"
	grep -rh -i 'reboot' /etc/bashclub/updates.conf 2>/dev/null | sed 's/^/OK updates.conf: /'
	printf '%s\n' "$t" | grep -q '2099'
	;;
protection)
	havora status --json >/tmp/volllauf-status.json 2>/dev/null
	python3 - <<'P' || exit 1
import json
d = json.load(open("/tmp/volllauf-status.json"))
c = [x for x in d["checks"] if x["id"] == "protection"]
if not c:
    raise SystemExit("keine Prüfung protection in havora status --json")
print(f"OK Schutzfunktionen: {c[0]['state_text']} {c[0]['text'][:200]}")
raise SystemExit(0 if c[0]["state"] == 0 else 1)
P
	havora status >/tmp/volllauf-status-tabelle.txt 2>&1
	! grep -n 'Schutz abgeschaltet' /tmp/volllauf-status-tabelle.txt
	;;
checklist)
	havora rules ack --name Test --by e2e || exit 1
	havora rules show 2>&1 | head -3 | sed 's/^/OK rules show: /'
	ls -l /var/lib/havora/rules-ack.json | sed 's/^/OK /'
	havora checklist --json >/tmp/volllauf-checklist.json || exit 1
	python3 - <<'P'
import json
d = json.load(open("/tmp/volllauf-checklist.json"))
rc = 0
rules = [i for i in d["items"] if i["id"] == "rules"]
if not rules or rules[0]["state"] != "erledigt":
    print(f"Punkt rules nicht erledigt: {rules}")
    rc = 1
for i in d["items"]:
    print(f"OK Checkliste {i['state']}: {i['id']} – {i['title']}" + (f" ({i['text'][:120]})" if i["state"] != "erledigt" else ""))
if d.get("notices"):
    print(f"dauerhafte Hinweise (erwartet keine): {d['notices']}")
    rc = 1
raise SystemExit(rc)
P
	;;
security-txt)
	domain=${E2E_DOMAIN:-e2e.example.org}
	found=0
	for h in start auth cloud chat mail; do
		c=$(ip netns exec extern curl -sS --max-time 10 --cacert /root/e2e-acme-root.pem \
			--resolve "$h.$domain:443:192.0.2.1" -D /tmp/volllauf-sectxt-h.txt -o /tmp/volllauf-sectxt.txt \
			-w '%{http_code}' "https://$h.$domain/.well-known/security.txt" 2>/dev/null)
		echo "OK $h.$domain: HTTP $c"
		[ "$c" = 200 ] || continue
		grep -i '^content-type: text/plain' /tmp/volllauf-sectxt-h.txt >/dev/null || { echo "$h: Content-Type nicht text/plain"; exit 1; }
		sed 's/^/OK   /' /tmp/volllauf-sectxt.txt
		grep -q '^Contact: ' /tmp/volllauf-sectxt.txt || { echo "$h: kein Contact"; exit 1; }
		grep -qx "Canonical: https://$h.$domain/.well-known/security.txt" /tmp/volllauf-sectxt.txt || { echo "$h: Canonical falsch"; exit 1; }
		exp=$(sed -n 's/^Expires: //p' /tmp/volllauf-sectxt.txt)
		e=$(date -d "$exp" +%s 2>/dev/null) || { echo "$h: Expires unlesbar: $exp"; exit 1; }
		[ "$e" -gt $(($(date +%s) + 86400 * 30)) ] || { echo "$h: Expires nicht in der Zukunft: $exp"; exit 1; }
		found=1
		break
	done
	test "$found" = 1
	;;
answers-history)
	f=/var/lib/havora/.havora.yaml.changes
	old=$(python3 -c 'import yaml; print((yaml.safe_load(open("/var/lib/havora/havora.yaml")).get("mail") or {}).get("log_level", "info"))')
	[ "$old" = debug ] && new=info || new=debug
	for pair in "$old $new" "$new $old"; do
		set -- $pair
		echo "{\"values\": {\"mail.log_level\": \"$2\"}}" | havora answers set --json >/tmp/volllauf-set.txt 2>&1 || { cat /tmp/volllauf-set.txt; exit 1; }
		python3 - "$f" "$1" "$2" <<'P' || exit 1
import json, sys
path, old, new = sys.argv[1:]
e = json.load(open(path))[-1]
ch = [c for c in e.get("changes", []) if c.get("path") == "mail.log_level"]
print(f"OK Verlauf: {e.get('command')} von {e.get('by')}: {e.get('changes')}")
if not ch or ch[0].get("old") != old or ch[0].get("new") != new:
    raise SystemExit(f"Eintrag ohne mail.log_level {old} -> {new}")
P
	done
	;;
turn-cert)
	domain=${E2E_DOMAIN:-e2e.example.org}
	t0=$(date +%s)
	for _ in $(seq 42); do
		file=$(openssl x509 -noout -fingerprint -sha256 -in /srv/hv/turn/tls/fullchain.pem 2>/dev/null)
		served=$(openssl s_client -connect 127.0.0.1:5349 -servername "turn.$domain" </dev/null 2>/dev/null | openssl x509 -noout -fingerprint -sha256 2>/dev/null)
		[ ! -e /srv/hv/turn/tls/placeholder ] && [ -n "$served" ] && [ "$served" = "$file" ] && break
		sleep 10
	done
	echo "OK gewartet $(($(date +%s) - t0)) s"
	openssl s_client -connect 127.0.0.1:5349 -servername "turn.$domain" </dev/null 2>/dev/null | openssl x509 -noout -subject -issuer 2>&1 | sed 's/^/OK coturn: /'
	[ -e /srv/hv/turn/tls/placeholder ] && { echo "Platzhalter noch da"; exit 1; }
	[ -n "$served" ] && [ "$served" = "$file" ] || { echo "coturn liefert nicht die Datei: $served / $file"; exit 1; }
	;;
*)
	echo "Aufruf: volllauf-checks.sh container-dns|bus-wobble|reboot-window|protection|checklist|security-txt|answers-history|turn-cert" >&2
	exit 2
	;;
esac
