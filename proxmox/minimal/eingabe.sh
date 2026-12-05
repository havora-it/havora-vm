#!/bin/sh
# Eingabe für run-minimal.sh zusammenstellen (lokal, mit podman): Pakete der
# Minimal-Ausstattung aus den Repos bauen wie die CI (dpkg-buildpackage in
# debian:trixie), havora-archive-keyring und havora-schema aus
# havora-testing laden, Testdateien aus den Repos dazulegen.
#
# Aufruf: eingabe.sh <arbeitsbereich> <ziel>
#   <arbeitsbereich>: Verzeichnis mit freehold-core, freehold-firewall,
#     freehold-crowdsec, freehold-valkey, freehold-identity, freehold-proxy
#     (Git-Repos; havora-identity braucht havora-valkey),
#     optional freehold-admin (Verwaltungsoberfläche, ADR 0033);
#     gebaut wird je REF_<REPO> (Standard origin/main)
#   REF_CORE, REF_FIREWALL, REF_CROWDSEC, REF_VALKEY, REF_IDENTITY, REF_PROXY,
#   REF_ADMIN:
#     andere Stände
#   freehold-vm (dieses Repo) im aktuellen Stand
set -eu
ws=$(cd "$1" && pwd)
mkdir -p "$2"
out=$(cd "$2" && pwd)
here=$(cd "$(dirname "$0")" && pwd)
proxmox=$(cd "$here/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# Neuer Tag, sobald sich die Pakete ändern: ein vorhandenes Image wird
# nicht neu gebaut (Build-Depends von havora-core: jinja2, jsonschema, yaml)
image=localhost/havora-debbuild:trixie-2

# Bau-Image einmal anlegen (spart apt bei jedem Paket)
if ! podman image exists "$image"; then
	printf 'FROM docker.io/library/debian:trixie\nRUN apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -qq -y --no-install-recommends build-essential debhelper fakeroot dh-python python3 python3-jinja2 python3-jsonschema python3-yaml >/dev/null\n' |
		podman build -q -t "$image" -f - "$work" >/dev/null
fi

# export_ref <repo> <ref>: Stand als Verzeichnis (git archive, ohne den
# Checkout anzufassen)
export_ref() {
	d="$work/src-$1"
	mkdir -p "$d"
	git -C "$ws/$1" archive "$2" | tar -x -C "$d"
	echo "$d"
}
build() {
	mkdir -p "$work/deb-$1"
	podman run --rm -v "$2:/src:ro,Z" -v "$work/deb-$1:/out:Z" "$image" sh -c '
		set -e
		cp -a /src /b && cd /b && dpkg-buildpackage -us -uc -b >/tmp/bau.log 2>&1 || { tail -20 /tmp/bau.log; exit 1; }
		cp ../*.deb /out/'
	cp "$work/deb-$1"/*.deb "$out/"
}

rm -f "$out"/*.deb
repos="core firewall crowdsec valkey identity proxy"
[ -d "$ws/freehold-admin" ] && repos="$repos admin"
for r in $repos; do
	case $r in
	core) ref=${REF_CORE:-origin/main} ;;
	firewall) ref=${REF_FIREWALL:-origin/main} ;;
	crowdsec) ref=${REF_CROWDSEC:-origin/main} ;;
	identity) ref=${REF_IDENTITY:-origin/main} ;;
	proxy) ref=${REF_PROXY:-origin/main} ;;
	valkey) ref=${REF_VALKEY:-origin/main} ;;
	admin) ref=${REF_ADMIN:-origin/main} ;;
	esac
	src=$(export_ref "freehold-$r" "$ref")
	echo "freehold-$r $(git -C "$ws/freehold-$r" rev-parse --short "$ref")" >>"$out/staende.txt.neu"
	build "$r" "$src"
	case $r in
	crowdsec)
		cp "$src/upstream/apt-source.sh" "$out/crowdsec-apt-source.sh"
		cp "$src/share/keyrings/havora-thirdparty.asc" "$out/"
		;;
	identity)
		cp "$src/tests/vm/identity-e2e.py" "$src/tests/vm/smtp-sink.py" "$out/"
		rm -rf "$out/oidctest" && cp -r "$src/tests/vm/oidctest" "$out/"
		;;
	proxy)
		cp "$src/tests/vm/checks.sh" "$out/proxy-checks.sh"
		cp "$src/tests/vm/backend.py" "$out/"
		;;
	esac
done
# Abhängigkeiten von havora-host ohne eigenen Bau hier (havora-archive-keyring,
# havora-schema) aus havora-testing, signiert geprüft von apt im Bau-Image.
# HAVORA_TESTING: Quelle (Standard Pulp; vom Laptop aus nicht erreichbar,
# gebaut wird auf pvebuild)
testing=${HAVORA_TESTING:-http://192.168.221.6:8080/pulp/content/havora/testing}
curl -fsSL -o "$work/testing.asc" https://apt.bashclub.org/gpg/bashclub.asc
mkdir -p "$work/deb-testing"
rm -f "$out"/havora-archive-keyring_*.deb "$out"/havora-schema_*.deb
podman run --rm -v "$work/testing.asc:/testing.asc:ro,Z" -v "$work/deb-testing:/out:Z" "$image" sh -c "
	set -e
	echo 'deb [signed-by=/testing.asc] $testing trixie main' >/etc/apt/sources.list.d/havora-testing.list
	apt-get update -qq >/dev/null
	cd /out && apt-get download -qq havora-archive-keyring havora-schema"
cp "$work/deb-testing"/*.deb "$out/"
for f in "$work/deb-testing"/*.deb; do
	echo "havora-testing $(dpkg-deb -f "$f" Package) $(dpkg-deb -f "$f" Version)" >>"$out/staende.txt.neu"
done
mv "$out/staende.txt.neu" "$out/staende.txt"
cp "$proxmox/sut-prepare.sh" "$proxmox/bashclub-os-sut.sh" "$proxmox/s1/crowdsec-checks.sh" "$out/"
cp "$here/havora.yaml" "$here/checks.sh" "$here/minimal-e2e.py" "$here/minimal-desec.py" "$out/"
ls "$out"
cat "$out/staende.txt"
