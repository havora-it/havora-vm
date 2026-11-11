#!/bin/sh
# Attrappe für storage.hypervisor.snapshot type command (E2E, ADR 0043):
# merkt sich Snapshots in einer Datei statt beim Hypervisor.
#   create <name> <beschreibung> | list | delete <name>
set -eu
list=/var/lib/e2e-snapshot-hook/list
log=/var/log/e2e-snapshot-hook.log
mkdir -p "${list%/*}"
touch "$list"
echo "$(date -u +%FT%TZ) $* token=${HAVORA_SNAPSHOT_TOKEN:+gesetzt}" >>"$log"
case $1 in
create) echo "$2" >>"$list" ;;
list) cat "$list" ;;
delete) grep -vx "$2" "$list" >"$list.neu" || true; mv "$list.neu" "$list" ;;
*) exit 2 ;;
esac
