#!/bin/sh
# Update-Pfad (run-s1.sh mit ALT=): Dienste müssen ein Paket-Update ohne
# havora apply überstehen (freehold-core#190: havora-host 0.178.2 stoppte
# havora-container-dns, das postinst startete ihn nicht wieder).
#
# Auf dem Testserver als root, über stdin: ssh … sh -s <prüfung> < update-checks.sh
#   vorher   aktive Units (System und Dienste-Manager hv-*) nach /root/update-vorher.txt
#            und Startzeitpunkt jedes aktiven Diensts nach /root/update-vorher-dienste.txt
#   nachher  jede vorher aktive Unit läuft wieder (entfallene Unit-Dateien
#            ausgenommen), kein Dienst neu gestartet (ActiveEnterTimestamp bzw.
#            MainPID anders, freehold-core#231: Updates stoppen keine Dienste),
#            systemctl --failed leer, havora-container-dns antwortet (wenn
#            eingeschaltet), Container mit Healthcheck healthy
# UPDATE_NEUSTART_ERLAUBT: Dienste, die neu starten dürfen, getrennt durch
# Leerzeichen, als <manager>/<unit> (manager: system bzw. hv-…), z. B. weil
# das Update sie bewusst ersetzt. Exit-Code 0 = OK; Meldungen auf stdout.
set -u
list=/root/update-vorher.txt
services=/root/update-vorher-dienste.txt

users() {
	getent passwd | awk -F: '$1 ~ /^hv-/ {print $1}' | while read -r u; do
		systemctl is-active -q "user@$(id -u "$u").service" 2>/dev/null && echo "$u"
	done
}
active() { # [-M <user>@ --user]
	# ohne die kurzlebigen Healthcheck-Units von Podman (<container-id>-<zufall>.service/.timer):
	# Ein gerade laufender Healthcheck ist danach zu Recht weg (rel1224 Lauf 4)
	systemctl "$@" list-units --state=active --type=service,socket,timer,target \
		--no-legend --plain 2>/dev/null | awk '{print $1}' | grep -Ev '^[0-9a-f]{64}-[0-9a-f]{16}\.(service|timer)$'
}

# <manager> <unit> <ActiveEnterTimestampMonotonic> <MainPID> je aktivem Dienst
# (Vorlage .koordinator/uebergaben/off108/sv.sh)
started() { # <manager> [systemctl-Optionen]
	m=$1
	shift
	systemctl "$@" list-units --type=service --state=active --no-legend --plain 2>/dev/null | awk '{print $1}' |
		while read -r u; do
			printf '%s %s %s\n' "$m" "$u" "$(systemctl "$@" show -p ActiveEnterTimestampMonotonic,MainPID --value "$u" |
				tr '\n' ' ' | sed 's/ *$//')"
		done
}
all_started() {
	started system
	for u in $(users); do
		started "$u" --user -M "$u@"
	done
}

case ${1:-} in
vorher)
	{
		active | sed 's/^/system /'
		for u in $(users); do
			active --user -M "$u@" | sed "s/^/$u /"
		done
	} >"$list"
	all_started >"$services"
	echo "$(wc -l <"$list") aktive Units gemerkt, $(wc -l <"$services") Dienste mit Startzeitpunkt"
	;;
nachher)
	[ -s "$list" ] || { echo "$list fehlt (vorher nicht gelaufen)"; exit 1; }
	fail=0
	# Units dürfen nach dem Update kurz neu starten
	for _ in $(seq 1 24); do
		missing=""
		while read -r who unit; do
			if [ "$who" = system ]; then
				args="--system"
			else
				args="--user -M $who@"
			fi
			# shellcheck disable=SC2086
			systemctl $args is-active -q "$unit" 2>/dev/null && continue
			# Unit-Datei mit dem Update entfallen (Übergang, z. B. Timer abgelöst)
			# shellcheck disable=SC2086
			[ "$(systemctl $args show -p LoadState --value "$unit" 2>/dev/null)" = not-found ] && continue
			missing="$missing $who:$unit"
		done <"$list"
		[ -z "$missing" ] && break
		sleep 5
	done
	if [ -n "$missing" ]; then
		echo "nach dem Update nicht mehr aktiv:$missing"
		fail=1
	fi
	# In beiden Listen aktiv, Startzeitpunkt oder MainPID anders: neu gestartet
	if [ -s "$services" ]; then
		now=$(mktemp)
		all_started >"$now"
		restarted=$(awk 'NR == FNR {b[$1 " " $2] = $3 " " $4; next}
			(($1 " " $2) in b) && b[$1 " " $2] != ($3 " " $4) {print $1 "/" $2}' "$services" "$now" |
			while read -r s; do
				case " ${UPDATE_NEUSTART_ERLAUBT:-} " in *" $s "*) ;; *) echo "$s" ;; esac
			done | xargs)
		echo "MESSUNG durch das Update neu gestartete Dienste: $(echo "$restarted" | wc -w) von $(wc -l <"$now")${restarted:+: $restarted}"
		rm -f "$now"
		if [ -n "$restarted" ]; then
			echo "Dienste neu gestartet: $restarted"
			fail=1
		fi
	else
		echo "$services fehlt (vorher mit altem Skript): Neustarts nicht gemessen"
	fi
	failed=$(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}')
	for u in $(users); do
		failed="$failed $(systemctl --user -M "$u@" --failed --no-legend --plain 2>/dev/null | awk -v u="$u" '{print u ":" $1}')"
	done
	failed=$(echo "$failed" | xargs)
	if [ -n "$failed" ]; then
		echo "systemctl --failed: $failed"
		fail=1
	fi
	if systemctl is-enabled -q havora-container-dns.service 2>/dev/null; then
		name=$(sed -n 's/^[[:space:]]*local-data: "\([^ ]*\)\. [0-9]* IN A 169\.254\.1\.3"$/\1/p' \
			/etc/unbound/havora-containers.conf 2>/dev/null | head -n 1)
		if [ -z "$name" ]; then
			echo "havora-container-dns: kein Name in /etc/unbound/havora-containers.conf"
			fail=1
		elif [ "$(dig +short +time=2 +tries=3 @127.0.1.53 "$name" A)" != 169.254.1.3 ]; then
			echo "havora-container-dns: $name ohne Antwort 169.254.1.3"
			fail=1
		fi
	fi
	for _ in $(seq 1 24); do
		bad=""
		for u in $(users); do
			bad="$bad $(runuser -u "$u" -- env XDG_RUNTIME_DIR="/run/user/$(id -u "$u")" \
				podman ps --format '{{.Names}} {{.Status}}' 2>/dev/null |
				awk -v u="$u" '/\((unhealthy|starting)\)/ {print u ":" $1}')"
		done
		bad=$(echo "$bad" | xargs)
		[ -z "$bad" ] && break
		sleep 5
	done
	if [ -n "$bad" ]; then
		echo "Container nicht healthy: $bad"
		fail=1
	fi
	[ "$fail" -eq 0 ] && echo "alle vorher aktiven Units laufen, kein Dienst neu gestartet, nichts failed, Container healthy"
	exit "$fail"
	;;
*)
	echo "Aufruf: update-checks.sh vorher|nachher" >&2
	exit 2
	;;
esac
