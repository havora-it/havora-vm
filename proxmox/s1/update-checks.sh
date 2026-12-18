#!/bin/sh
# Update-Pfad (run-s1.sh mit ALT=): Dienste müssen ein Paket-Update ohne
# havora apply überstehen (freehold-core#190: havora-host 0.178.2 stoppte
# havora-container-dns, das postinst startete ihn nicht wieder).
#
# Auf dem Testserver als root, über stdin: ssh … sh -s <prüfung> < update-checks.sh
#   vorher   aktive Units (System und Dienste-Manager hv-*) nach /root/update-vorher.txt
#   nachher  jede vorher aktive Unit läuft wieder (entfallene Unit-Dateien
#            ausgenommen), systemctl --failed leer, havora-container-dns
#            antwortet (wenn eingeschaltet), Container mit Healthcheck healthy
# Exit-Code 0 = OK; Meldungen auf stdout.
set -u
list=/root/update-vorher.txt

users() {
	getent passwd | awk -F: '$1 ~ /^hv-/ {print $1}' | while read -r u; do
		systemctl is-active -q "user@$(id -u "$u").service" 2>/dev/null && echo "$u"
	done
}
active() { # [-M <user>@ --user]
	systemctl "$@" list-units --state=active --type=service,socket,timer,target \
		--no-legend --plain 2>/dev/null | awk '{print $1}'
}

case ${1:-} in
vorher)
	{
		active | sed 's/^/system /'
		for u in $(users); do
			active --user -M "$u@" | sed "s/^/$u /"
		done
	} >"$list"
	echo "$(wc -l <"$list") aktive Units gemerkt"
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
	[ "$fail" -eq 0 ] && echo "alle vorher aktiven Units laufen, nichts failed, Container healthy"
	exit "$fail"
	;;
*)
	echo "Aufruf: update-checks.sh vorher|nachher" >&2
	exit 2
	;;
esac
