#!/bin/sh
# Eingabe für run-recovery.sh zusammenstellen (lokal, mit podman): havora-core
# und -host aus freehold-core bauen wie die CI (dpkg-buildpackage in
# debian:trixie), die VM-Tests aus freehold-core tests/vm und die Einrichtung
# der Quelle dazulegen.
# Aufruf: eingabe.sh <arbeitsbereich> <ziel>
#   <arbeitsbereich>: Verzeichnis mit freehold-core (Git-Repo)
#   REF_CORE: anderer Stand (Standard origin/main)
set -eu
ws=$(cd "$1" && pwd)
mkdir -p "$2"
out=$(cd "$2" && pwd)
here=$(cd "$(dirname "$0")" && pwd)
ref=${REF_CORE:-origin/main}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# Neuer Tag, sobald sich die Pakete ändern: ein vorhandenes Image wird
# nicht neu gebaut (Build-Depends von havora-core: jinja2, jsonschema, yaml)
image=localhost/havora-debbuild:trixie-2
if ! podman image exists "$image"; then
	printf 'FROM docker.io/library/debian:trixie\nRUN apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -qq -y --no-install-recommends build-essential debhelper fakeroot dh-python python3 python3-jinja2 python3-jsonschema python3-yaml >/dev/null\n' |
		podman build -q -t "$image" -f - "$work" >/dev/null
fi
mkdir -p "$work/src" "$work/deb"
git -C "$ws/freehold-core" archive "$ref" | tar -x -C "$work/src"
podman run --rm -v "$work/src:/src:ro,Z" -v "$work/deb:/out:Z" "$image" sh -c '
	set -e
	cp -a /src /b && cd /b && dpkg-buildpackage -us -uc -b >/tmp/bau.log 2>&1 || { tail -20 /tmp/bau.log; exit 1; }
	cp ../*.deb /out/'
rm -f "$out"/*.deb "$out"/*.sh
cp "$work/deb"/havora-core_*.deb "$work/deb"/havora-host_*.deb "$out/"
for t in recovery recovery-reboot recovery-rescue recovery-zsync recovery-restore; do
	cp "$work/src/tests/vm/$t.sh" "$out/"
done
cp "$here/quelle-einrichten.sh" "$out/"
echo "freehold-core $(git -C "$ws/freehold-core" rev-parse --short "$ref")" >"$out/staende.txt"
ls "$out"
