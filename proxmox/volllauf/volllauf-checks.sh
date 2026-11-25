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
#   MODE=upgrade:
#   volllauf-checks.sh data-before     Ausgangsdaten in /root/e2e-upgrade: AD-Nutzer
#                                      e2e-upgrade, Liste der AD-Nutzer, Betreff der
#                                      Mail aus mail-e2e.json, Markierungsdatei in der
#                                      Freigabe Projekte, Datasets, Container
#   volllauf-checks.sh data-after      dasselbe nach dem Upgrade: nichts verloren
#   volllauf-checks.sh apt-snapshots T Snapshot <pool>/hv@update-apt-* seit T
#                                      (APT-Hook vor dem dpkg-Lauf); BE als Hinweis
#   volllauf-checks.sh migration-pending   havora answers migrate --check: ausstehend
#   volllauf-checks.sh migration-done      keine Migration mehr ausstehend, validate
#                                          ohne „veraltet“, Verlauf nennt die Migration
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
data-before|data-after)
	d=/root/e2e-upgrade
	mkdir -p "$d"
	tag=${1#data-}
	containers() {
		for u in $(awk -F: '$1 ~ /^hv-/ {print $1}' /etc/passwd); do
			uid=$(id -u "$u")
			[ -d "/run/user/$uid" ] || continue
			runuser -u "$u" -- env XDG_RUNTIME_DIR=/run/user/$uid podman ps --format "$u/{{.Names}}" 2>/dev/null
		done | sort
	}
	share=$(zfs get -H -o value mountpoint rpool/hv/files/shares/Projekte 2>/dev/null)
	if [ "$tag" = before ]; then
		samba-tool user show e2e-upgrade >/dev/null 2>&1 || samba-tool user add e2e-upgrade --random-password >/dev/null || exit 1
		python3 -c 'import json; print(json.load(open("/root/mail-e2e.json")).get("submission_subject", ""))' >"$d/mail-subject" 2>/dev/null
		[ -n "$share" ] && [ -d "$share" ] && head -c 4096 /dev/urandom >"$share/upgrade-marker.bin" && sha256sum "$share/upgrade-marker.bin" >"$d/marker.sha256"
	fi
	samba-tool user list | sort >"$d/ad-$tag.txt"
	zfs list -H -o name -r rpool/hv | sort >"$d/datasets-$tag.txt"
	containers >"$d/containers-$tag.txt"
	echo "OK $(wc -l <"$d/ad-$tag.txt") AD-Nutzer, $(wc -l <"$d/datasets-$tag.txt") Datasets, $(wc -l <"$d/containers-$tag.txt") Container"
	[ "$tag" = before ] && {
		echo "OK Mail-Betreff: $(cat "$d/mail-subject")"
		[ -s "$d/marker.sha256" ] && echo "OK Markierung in $share" || echo "OK keine Freigabe Projekte ($share)"
		exit 0
	}
	rc=0
	lost=$(comm -23 "$d/ad-before.txt" "$d/ad-after.txt")
	[ -z "$lost" ] && echo "OK alle AD-Nutzer von vorher da (e2e-upgrade: $(grep -cx e2e-upgrade "$d/ad-after.txt"))" || { echo "AD-Nutzer fehlen: $lost"; rc=1; }
	lost=$(comm -23 "$d/datasets-before.txt" "$d/datasets-after.txt")
	[ -z "$lost" ] && echo "OK alle Datasets von vorher da" || { echo "Datasets fehlen: $lost"; rc=1; }
	lost=$(comm -23 "$d/containers-before.txt" "$d/containers-after.txt")
	[ -z "$lost" ] && echo "OK alle Container von vorher laufen" || echo "OK Hinweis, Container von vorher laufen nicht (umbenannt?): $(echo $lost)"
	comm -13 "$d/containers-before.txt" "$d/containers-after.txt" | tr '\n' ' ' | sed 's/^/OK neu: /;s/$/\n/'
	if [ -s "$d/marker.sha256" ]; then
		sha256sum -c --quiet "$d/marker.sha256" && echo "OK Markierungsdatei in der Freigabe unverändert" || { echo "Markierungsdatei fehlt bzw. verändert"; rc=1; }
	else
		echo "keine Markierungsdatei von vorher"; rc=1
	fi
	[ -s "$d/mail-subject" ] || { echo "kein Mail-Betreff von vorher"; rc=1; }
	exit $rc
	;;
apt-snapshots)
	t0=$2
	pool=$(zfs list -H -o name rpool/hv >/dev/null 2>&1 && echo rpool)
	n=0
	for s in $(zfs list -H -p -t snapshot -o name,creation -d1 "$pool/hv" | awk -v t="$t0" '$1 ~ /@update-apt-/ && $2 >= t {print $1}'); do
		echo "OK $s"
		n=$((n + 1))
	done
	echo "OK $n Snapshots update-apt-* auf $pool/hv seit dem Start des Upgrades"
	zfs list -H -p -t snapshot -o name,creation -r "$pool/ROOT" 2>/dev/null | awk -v t="$t0" '$2 >= t {print "OK Boot Environment: " $1}' | head -5
	test "$n" -gt 0
	;;
migration-pending)
	havora answers migrate --check 2>&1 | cut -c1-250
	havora answers migrate --check 2>&1 | grep -q 'AUSSTEHEND'
	;;
migration-done)
	havora answers migrate --check 2>&1 | cut -c1-250 | tee /tmp/volllauf-mig.txt
	grep -q '^OK .*keine Migration nötig' /tmp/volllauf-mig.txt || exit 1
	havora validate >/tmp/volllauf-validate.txt 2>&1
	! grep -n 'veraltet' /tmp/volllauf-validate.txt || exit 1
	ls /var/lib/havora/havora.yaml.* 2>/dev/null | head -3 | sed 's/^/OK Sicherung: /'
	grep -n 'modules' /var/lib/havora/havora.yaml | cut -c1-200 | sed 's/^/OK Antwortdatei: /'
	;;
*)
	echo "Aufruf: volllauf-checks.sh container-dns|bus-wobble|reboot-window|protection|checklist|security-txt|answers-history|turn-cert|data-before|data-after|apt-snapshots|migration-pending|migration-done" >&2
	exit 2
	;;
esac
