#!/bin/bash
# Prüfungen zum Podman-Speicher der Dienstnutzer (havora-core ≥ 0.27.0:
# <pool>/hv/containers/<name>, sync=disabled) auf dem Testserver, als root.
# Aufruf aus run-podmanspeicher.sh: checks.sh <prüfung> [args]. Zeilen mit
# MESSUNG sind Messwerte, Zeilen mit OK Teilergebnisse.
set -u
export LC_ALL=C
pool=$(sed -n 's/^POOL=//p' /etc/havora/unlock.conf 2>/dev/null)
pool=${pool:-rpool}
parent="$pool/hv/containers"

users() {
	for f in /var/lib/systemd/linger/hv-*; do [ -e "$f" ] && echo "${f##*/}"; done
}
home_of() { getent passwd "$1" | cut -d: -f6; }
# as <nutzer> <befehl…>: als Dienstnutzer mit dessen Umgebung
as() {
	local u=$1 uid
	shift
	uid=$(id -u "$u")
	runuser -u "$u" -- env -C / XDG_RUNTIME_DIR="/run/user/$uid" HOME="$(home_of "$u")" "$@"
}
fail() {
	echo "$*"
	exit 1
}

case "${1:-}" in
messen)
	# Erststart des größten Images mit UserNS=keep-id: podman create mit
	# einer neuen Zuordnung (keep-id:uid=<n>) erzwingt die Kopie mit
	# geänderten Eigentümern (storage-chown-by-maps), ohne die laufenden
	# Container anzufassen
	label=${2:-messung}
	best="" best_size=0
	for u in $(users); do
		uid=$(id -u "$u")
		for q in /etc/containers/systemd/users/"$uid"/*.container; do
			[ -e "$q" ] || continue
			grep -q '^UserNS=keep-id' "$q" || continue
			image=$(sed -n 's/^Image=//p' "$q" | head -n 1)
			[ -n "$image" ] || continue
			size=$(as "$u" podman image inspect --format '{{.Size}}' "$image" 2>/dev/null)
			if [ -n "$size" ] && [ "$size" -gt "$best_size" ]; then
				best="$u $image" best_size=$size
			fi
		done
	done
	[ -n "$best" ] || fail "kein Image mit UserNS=keep-id gefunden"
	u=${best%% *} image=${best#* }
	home=$(home_of "$u")
	source=$(findmnt -n -o SOURCE -T "$home/.local/share/containers")
	sync=$(zfs get -H -o value sync "$source")
	n=$((20000 + RANDOM % 30000))
	start=$(date +%s.%N)
	id=$(as "$u" podman create --userns="keep-id:uid=$n,gid=$n" "$image") || fail "podman create gescheitert"
	end=$(date +%s.%N)
	as "$u" podman rm -f "$id" >/dev/null
	secs=$(awk -v a="$start" -v b="$end" 'BEGIN { printf "%.1f", b - a }')
	echo "MESSUNG $label: Erststart keep-id $image ($((best_size / 1048576)) MiB, $u) ${secs} s auf $source (sync=$sync)"
	;;
datasets)
	[ "$(zfs get -H -o value canmount "$parent")" = off ] || fail "$parent: canmount nicht off"
	for prop in sync=disabled bashclub:zsync=false com.sun:auto-snapshot=false atime=off; do
		[ "$(zfs get -H -o value "${prop%%=*}" "$parent")" = "${prop#*=}" ] || fail "$parent: $prop fehlt"
	done
	echo "OK $parent: canmount=off sync=disabled bashclub:zsync=false com.sun:auto-snapshot=false"
	for u in $(users); do
		home=$(home_of "$u")
		name=${home#/srv/hv/}
		ds="$parent/$name"
		path="$home/.local/share/containers"
		[ "$(zfs get -H -o value mounted "$ds")" = yes ] || fail "$ds nicht eingehängt"
		[ "$(findmnt -n -o SOURCE -T "$path")" = "$ds" ] || fail "$path liegt nicht auf $ds"
		[ "$(zfs get -H -o value sync "$ds")" = disabled ] || fail "$ds: sync nicht disabled"
		[ "$(zfs get -H -o value bashclub:zsync "$ds")" = false ] || fail "$ds: bashclub:zsync nicht false"
		[ "$(stat -c '%U %a' "$path")" = "$u 700" ] || fail "$path: $(stat -c '%U %a' "$path") statt $u 700"
		[ "$(stat -c %U "$home/.local/share")" = "$u" ] || fail "$home/.local/share gehört nicht $u"
		# Images liegen auf dem neuen Dataset
		[ -d "$path/storage/overlay" ] || fail "$path/storage/overlay fehlt"
		echo "OK $ds ($u): $(zfs get -H -o value used "$ds") belegt, Home $(zfs get -H -o value usedbydataset "$(findmnt -n -o SOURCE -T "$home")")"
	done
	;;
dropin)
	for u in $(users); do
		uid=$(id -u "$u")
		f=/etc/systemd/system/user@$uid.service.d/10-havora.conf
		grep -qx "ConditionPathIsMountPoint=$(home_of "$u")/.local/share/containers" "$f" || fail "$f: Bedingung fehlt"
		grep -qx 'ExecStartPre=-+/usr/libexec/havora/storage-check %i' "$f" || fail "$f: storage-check fehlt"
	done
	echo "OK Drop-ins mit Bedingung und storage-check"
	;;
replikation)
	# Ausschluss: bashclub-zsync lässt Datasets mit bashclub:zsync=false aus,
	# auch unter einem mit all ausgewählten Eltern-Dataset; Snapshots vor
	# Updates lassen com.sun:auto-snapshot=false aus
	zfs get -H -r -o name,value,source bashclub:zsync "$parent" | while read -r n v s; do
		[ "$v" = false ] || fail "$n: bashclub:zsync=$v ($s)"
	done || exit 1
	out=$(havora snapshot manuell) || fail "havora snapshot gescheitert"
	snap=$(printf '%s\n' "$out" | sed -n '1s/^Snapshot //p')
	snap=${snap##*@}
	[ -n "$snap" ] || fail "havora snapshot nannte keinen Namen"
	snaps=$(zfs list -H -t snapshot -o name -r "$parent" | grep -c "@$snap\$")
	[ "$snaps" -eq 0 ] || fail "$snaps Update-Snapshot(s) unter $parent"
	zfs list -H -t snapshot -o name "$pool/hv" | grep -q "@$snap\$" || fail "kein Snapshot von $pool/hv"
	echo "OK bashclub:zsync=false geerbt, kein Update-Snapshot unter $parent"
	;;
storagecheck)
	# erlaubt: Ergebnisse, die nicht fehler sind (nach Stromausfall auch repariert/zurückgesetzt)
	allowed=${2:-ok}
	for u in $(users); do
		f=/var/lib/havora/storage-check/$u
		[ -r "$f" ] || fail "$f fehlt (storage-check lief nicht)"
		result=$(sed -n 's/^ergebnis=//p' "$f")
		echo "MESSUNG storage-check $u: $(tr '\n' ' ' <"$f")"
		case " $allowed " in *" $result "*) ;; *) fail "$u: ergebnis=$result" ;; esac
	done
	echo "OK storage-check für alle Dienstnutzer"
	;;
healthy)
	# erst in eine Datei: Bricht python ab, endet havora sonst mit BrokenPipeError
	json=$(mktemp)
	havora status --json >"$json" || { rm -f "$json"; fail "havora status gescheitert"; }
	python3 -c '
import json, sys
doc = json.load(sys.stdin)
bad = ["%s-%s: %s/%s" % (c["service"], c["component"], c["active_state"], c["health"]) for c in doc["containers"]
       if not c.get("oneshot") and (c["active_state"] != "active" or c["health"] not in (None, "healthy"))]
storage = [c for c in doc["checks"] if c["id"] == "storage"]
print("MESSUNG Podman-Speicher:", storage[0]["text"] if storage else "keine Prüfung")
if bad:
    print("nicht healthy:", ", ".join(bad)); sys.exit(1)
print("OK", len(doc["containers"]), "Container healthy")' <"$json"
	rc=$?
	rm -f "$json"
	exit $rc
	;;
stromausfall)
	# Image ziehen und mitten im Schreiben hart zurücksetzen (sysrq b: kein
	# sync, kein Unmount). Ein Dienstnutzer zieht ein großes Image neu
	u=$(users | head -n 1)
	image=${2:-docker.io/library/debian:trixie}
	as "$u" podman rmi -f "$image" >/dev/null 2>&1
	as "$u" podman pull -q "$image" >/dev/null 2>&1 &
	sleep "${3:-4}"
	echo 1 >/proc/sys/kernel/sysrq
	echo b >/proc/sysrq-trigger
	;;
*)
	echo "unbekannte Prüfung: ${1:-}" >&2
	exit 2
	;;
esac
