#!/bin/sh
# Eingabe für run-smtp-ldap.sh: Pakete und Testdateien wie beim E2E von
# havora-vault (tests/vm/eingabe.sh), dazu havora-cloud, havora-mail (in
# mail/, erst im zweiten Teil installiert), das Testmodul oidctest aus
# havora-identity und die Prüfungen aus diesem Verzeichnis.
#
# Aufruf: eingabe.sh <arbeitsbereich> <ziel>
#   <arbeitsbereich>: Verzeichnis mit freehold-core, -firewall, -crowdsec,
#     -proxy, -identity, -vault, -cloud, -mail und -vm; REF_<REPO> wie bei
#     havora-vault (dazu REF_CLOUD, REF_MAIL), havora-vault selbst im
#     aktuellen Stand des Checkouts
set -eu
ws=$(cd "$1" && pwd)
out=$2
here=$(cd "$(dirname "$0")" && pwd)
sh "$ws/freehold-vault/tests/vm/eingabe.sh" "$ws" "$out"
out=$(cd "$out" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
build() {
	src=$1
	dest=$2
	mkdir -p "$work/out" "$dest"
	podman run --rm -v "$src:/src:ro,Z" -v "$work/out:/out:Z" docker.io/library/debian:trixie sh -c '
		set -e
		apt-get update -qq >/dev/null
		DEBIAN_FRONTEND=noninteractive apt-get install -qq -y --no-install-recommends build-essential debhelper fakeroot dh-python python3 python3-jinja2 python3-jsonschema python3-yaml >/dev/null
		cp -a /src /b && cd /b && dpkg-buildpackage -us -uc -b >/tmp/bau.log 2>&1 || { tail -20 /tmp/bau.log; exit 1; }; rm -f /out/*.deb; cp ../*.deb /out/'
	cp "$work/out"/*.deb "$dest/"
}
for repo in cloud mail; do
	ref=$(eval "echo \${REF_$(echo "$repo" | tr a-z A-Z):-origin/main}")
	mkdir -p "$work/src-$repo"
	git -C "$ws/freehold-$repo" archive "$ref" | tar -x -C "$work/src-$repo"
	if [ "$repo" = mail ]; then build "$work/src-$repo" "$out/mail"; else build "$work/src-$repo" "$out"; fi
done
mkdir -p "$out/oidctest"
git -C "$ws/freehold-identity" show "${REF_IDENTITY:-origin/main}:tests/vm/oidctest/module.yaml" >"$out/oidctest/module.yaml"
cp "$here/mail-e2e.py" "$here/smtp-e2e.py" "$here/dane-e2e.sh" "$out/"
ls "$out" "$out/mail"
