#!/bin/bash
# Prüfungen des Gesamt-E2E (run-full.sh) auf dem Testserver, als root:
# full-checks.sh <prüfung> [args]. Zeilen mit MESSUNG sind Messwerte.
set -u
export LC_ALL=C
mib() { echo $((${1:-0} / 1048576)); }
# Dienste-Manager der Modulnutzer (hv-*), deren Container laufen
hv_users() { ls /var/lib/systemd/linger 2>/dev/null | grep '^hv-' | sort; }

case $1 in
healthy-all)
	# Alle Container (ohne Einmal-Units) aktiv und healthy; $2: erwartete Anzahl (optional)
	havora status --json | python3 -c '
import json, sys
want = int(sys.argv[1]) if len(sys.argv) > 1 and sys.argv[1] else 0
cs = [c for c in json.load(sys.stdin)["containers"] if not c["oneshot"]]
bad = [c for c in cs if not (c["active_state"] == "active" and c["health"] == "healthy")]
for c in cs:
    print(c["service"], c["component"], c["active_state"], c["health"])
names = [(c["service"], c["component"]) for c in bad]
print(len(cs), "Container, nicht healthy:", names)
sys.exit(1 if bad or len(cs) < want else 0)' "${2:-}"
	;;
memory)
	# memory <phase>: Speicher je Container-Unit (MemoryCurrent, MemoryPeak), je
	# Modulnutzer (user-<uid>.slice), Host-Dienste, gesamt, Swap (zram), ARC;
	# zusätzlich als Tabelle in /root/speicher.tsv
	phase=$2
	tsv=/root/speicher.tsv
	[ -f $tsv ] || printf 'phase\tnutzer\tunit\tcurrent_mib\tpeak_mib\tmax_mib\n' >$tsv
	for u in $(hv_users); do
		uid=$(id -u "$u")
		for unit in $(systemctl --user -M "$u@" list-units --type=service --state=active --no-legend --plain 'havora-*' 2>/dev/null | awk '{print $1}'); do
			eval "$(systemctl --user -M "$u@" show -P MemoryCurrent,MemoryPeak,MemoryMax "$unit" 2>/dev/null | paste -sd' ' | awk '{printf "cur=%s peak=%s max=%s\n", $1, $2, $3}')"
			[ "$cur" = "[not set]" ] && cur=0
			[ "$peak" = "[not set]" ] && peak=0
			case $max in infinity|'[not set]') maxm=- ;; *) maxm=$(mib "$max") ;; esac
			printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$phase" "$u" "${unit%.service}" "$(mib "$cur")" "$(mib "$peak")" "$maxm" >>$tsv
			echo "MESSUNG Speicher $phase $u/${unit%.service}: $(mib "$cur") MiB (Spitze $(mib "$peak"), Grenze $maxm)"
		done
		s=$(systemctl show -P MemoryCurrent "user-$uid.slice" 2>/dev/null)
		printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$phase" "$u" "(gesamt)" "$(mib "$s")" - - >>$tsv
	done
	for unit in crowdsec crowdsec-firewall-bouncer unbound chrony; do
		s=$(systemctl show -P MemoryCurrent "$unit.service" 2>/dev/null)
		case $s in ''|'[not set]') continue ;; esac
		printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$phase" host "$unit" "$(mib "$s")" "$(mib "$(systemctl show -P MemoryPeak "$unit.service")")" - >>$tsv
		echo "MESSUNG Speicher $phase host/$unit: $(mib "$s") MiB"
	done
	arc=$(awk '/^size/ {print $3}' /proc/spl/kstat/zfs/arcstats)
	arcmax=$(awk '/^c_max/ {print $3}' /proc/spl/kstat/zfs/arcstats)
	read -r total used avail <<<"$(free -m | awk '/^Mem:/ {print $2, $3, $7}')"
	read -r stotal sused <<<"$(free -m | awk '/^Swap:/ {print $2, $3}')"
	psi=$(sed -n 's/^some avg10=\([0-9.]*\) avg60=\([0-9.]*\).*/avg10 \1, avg60 \2/p' /proc/pressure/memory)
	printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$phase" system "belegt (free)" "$used" - "$total" >>$tsv
	printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$phase" system "verfügbar (free)" "$avail" - "$total" >>$tsv
	printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$phase" system "Swap (zram)" "$sused" - "$stotal" >>$tsv
	printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$phase" system "ARC" "$(mib "$arc")" - "$(mib "$arcmax")" >>$tsv
	echo "MESSUNG Speicher $phase gesamt: $used MiB belegt, $avail MiB verfügbar von $total; Swap $sused/$stotal MiB; ARC $(mib "$arc")/$(mib "$arcmax") MiB; PSI some $psi; OOM seit Start: $(journalctl -k -b -q | grep -c 'Out of memory')"
	echo "MESSUNG Container $phase: $(havora status --json | python3 -c 'import json,sys; print(len([c for c in json.load(sys.stdin)["containers"] if not c["oneshot"]]))')"
	;;
status)
	# status <ausnahme…>: havora status (Checkmk-Format) ohne WARN/CRIT außer
	# den genannten Diensten; zeigt alles, was nicht OK ist. Immer
	# ausgenommen: Havora Backup (Testserver ohne Replikation, CRIT nach
	# Entscheidung 7d, havora-core >= 0.90.0)
	shift
	set -- "$@" "Havora Backup"
	/usr/lib/check_mk_agent/local/havora >/tmp/full-status.txt
	grep -E '^[123] ' /tmp/full-status.txt | cut -c1-220
	bad=$(grep -E '^[123] ' /tmp/full-status.txt)
	for x in "$@"; do bad=$(printf '%s\n' "$bad" | grep -v -F "\"$x\""); done
	echo "Dienste: $(wc -l </tmp/full-status.txt), nicht OK: $(grep -cE '^[123] ' /tmp/full-status.txt), ausgenommen: ${*:-keine}"
	[ -z "$(printf '%s' "$bad" | tr -d '[:space:]')" ]
	;;
wait-healthy)
	# wait-healthy <start (Unix-Zeit)> <sekunden>: bis alle Container healthy;
	# Zeit seit <start>
	start=$2
	end=$(($(date +%s) + $3))
	while [ "$(date +%s)" -lt "$end" ]; do
		if bash "$0" healthy-all >/tmp/full-healthy.txt 2>&1; then
			now=$(date +%s)
			tail -1 /tmp/full-healthy.txt
			echo "MESSUNG Neustart bis alles healthy: $((now - start)) s (Kernel bis jetzt: $(awk '{print int($1)}' /proc/uptime) s)"
			exit 0
		fi
		sleep 5
	done
	cat /tmp/full-healthy.txt
	exit 1
	;;
arc)
	# arc <phase>: wirksame ARC-Grenzen wie in /etc/modprobe.d/havora-zfs.conf
	# (storage.arc_min/arc_max): Modulparameter und c_min/c_max der arcstats;
	# min immer unter max (sonst ignoriert ZFS den Deckel)
	conf=/etc/modprobe.d/havora-zfs.conf
	want_max=$(sed -n 's/.*zfs_arc_max=\([0-9]*\).*/\1/p' $conf)
	want_min=$(sed -n 's/.*zfs_arc_min=\([0-9]*\).*/\1/p' $conf)
	p_max=$(cat /sys/module/zfs/parameters/zfs_arc_max)
	p_min=$(cat /sys/module/zfs/parameters/zfs_arc_min)
	c_max=$(awk '/^c_max/ {print $3}' /proc/spl/kstat/zfs/arcstats)
	c_min=$(awk '/^c_min/ {print $3}' /proc/spl/kstat/zfs/arcstats)
	echo "MESSUNG ARC $2: Soll min ${want_min:+$(mib "$want_min")} max $(mib "$want_max") MiB; Parameter min $(mib "$p_min") max $(mib "$p_max") MiB; arcstats c_min $(mib "$c_min") c_max $(mib "$c_max") MiB; RAM $(free -m | awk '/^Mem:/ {print $2}') MiB"
	rc=0
	[ "$p_max" = "$want_max" ] && [ "$c_max" = "$want_max" ] || { echo "max wirkt nicht"; rc=1; }
	if [ -n "$want_min" ]; then
		[ "$p_min" = "$want_min" ] && [ "$c_min" = "$want_min" ] || { echo "min wirkt nicht"; rc=1; }
	else
		echo "zfs_arc_min nicht in $conf (havora-core < 0.15.1)"
	fi
	[ "$c_min" -lt "$c_max" ] || { echo "c_min nicht unter c_max"; rc=1; }
	exit $rc
	;;
dkim-tools)
	DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -qq -y python3-dkim python3-nacl >/dev/null
	;;
reserved-mail)
	# reserved-mail <domain>: Stalwart kennt havora-x@<domain> nicht (AD-Konto
	# e2e-havx mit dieser Mail aus identity-e2e.py reserved-conflict;
	# ldap_user_filter in filterRecipient), anna@ bzw. e2e-anna@ zur Kontrolle schon
	python3 - "$2" <<'PY'
import smtplib, sys
domain = sys.argv[1]
s = smtplib.SMTP("127.0.0.1", 25, timeout=30)
s.ehlo("e2e.test")
s.mail("<>")
code_x, text_x = s.rcpt(f"havora-x@{domain}")
s.rset()
s.mail("<>")
code_a, _ = s.rcpt(f"e2e-anna@{domain}")
s.quit()
print(f"RCPT havora-x@{domain}: {code_x} {text_x.decode(errors='replace')[:120]}")
print(f"RCPT e2e-anna@{domain}: {code_a}")
if code_a != 250:
    sys.exit("Kontrolle e2e-anna@ nicht angenommen")
if code_x < 500:
    sys.exit("havora-x@ angenommen: Stalwart liest das AD-Konto (ldap_user_filter fehlt?)")
print(f"OK Stalwart kennt havora-x@{domain} nicht ({code_x}), e2e-anna@ schon")
PY
	ldbsearch_mail=$(havora-samba-exec ldbsearch -H /var/lib/samba/private/sam.ldb "(mail=havora-x@$2)" sAMAccountName | grep -c '^sAMAccountName')
	[ "$ldbsearch_mail" = 1 ] || { echo "AD-Konto mit havora-x@$2 fehlt (Reihenfolge der Prüfungen?)"; exit 1; }
	;;
*)
	echo "unbekannte Prüfung: $1" >&2
	exit 2
	;;
esac
