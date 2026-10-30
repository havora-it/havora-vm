#!/bin/sh
# Eingabe für run-smtp-ldap.sh: Pakete und Testdateien wie beim E2E von
# havora-vault (tests/vm/eingabe.sh), dazu das Testmodul oidctest aus
# havora-identity und die Prüfungen aus diesem Verzeichnis.
#
# Aufruf: eingabe.sh <arbeitsbereich> <ziel>
#   <arbeitsbereich>: Verzeichnis mit freehold-core, -firewall, -crowdsec,
#     -proxy, -identity, -vault und -vm; REF_<REPO> wie bei havora-vault,
#     havora-vault selbst im aktuellen Stand des Checkouts
set -eu
ws=$(cd "$1" && pwd)
out=$2
here=$(cd "$(dirname "$0")" && pwd)
sh "$ws/freehold-vault/tests/vm/eingabe.sh" "$ws" "$out"
mkdir -p "$out/oidctest"
git -C "$ws/freehold-identity" show "${REF_IDENTITY:-origin/main}:tests/vm/oidctest/module.yaml" >"$out/oidctest/module.yaml"
cp "$here/mail-e2e.py" "$here/dane-e2e.sh" "$out/"
