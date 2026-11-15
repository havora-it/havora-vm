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
*)
	echo "Aufruf: volllauf-checks.sh container-dns|bus-wobble|reboot-window" >&2
	exit 2
	;;
esac
