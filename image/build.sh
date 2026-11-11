#!/bin/sh
# Havora-Cloud-Image bauen (ADR 0043): offizielles Debian-genericcloud-Image
# (image/debian.lock) plus Havora-Schicht (Paketquellen, havora-core,
# havora-host, qemu-guest-agent), angepasst mit virt-customize (libguestfs)
# in einem Wegwerf-Container debian:<SUITE>. Mit /dev/kvm schnell, ohne
# langsam (TCG). Nur in der CI bzw. auf einem Build-Host, nicht lokal.
#
# Aufruf: image/build.sh <ausgabe> [<verzeichnis mit zusätzlichen .deb>]
#   ARCH            amd64 (Standard) oder arm64 (ADR 0011: zurückgestellt)
#   VERSION         Version des Images (Standard JJJJMMTT.0)
#   CHANNEL         testing (Standard) oder release: Kanal von apt.bashclub.org
#   HAVORA_APT_URI  Havora-Paketquelle (Standard https://apt.havora-it.de/<CHANNEL>);
#                   E2E/CI: http://192.168.221.6:8080/pulp/content/havora/testing
#   APT_PROXY       optional, z. B. http://10.91.0.20:3142 (nur während des Baus)
#   CACHE           Ablage für das Debian-Image (Standard <ausgabe>/../cache)
#
# Ergebnis in <ausgabe>: havora-<suite>-<arch>-<version>.qcow2 und .raw,
# .manifest (Debian-Build, Paketversionen), SHA256SUMS. Signatur über
# havora-sign und Ablage in Pulp macht havora-release (Workflow, vorbereitet).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
out=${1:?Ausgabeverzeichnis fehlt}
mkdir -p "$out"
out=$(cd "$out" && pwd)
extra=${2:-}
if [ -n "$extra" ]; then extra=$(cd "$extra" && pwd); fi
# shellcheck source=/dev/null
. "$here/debian.lock"
arch=${ARCH:-amd64}
cache=${CACHE:-$out/../cache}
mkdir -p "$cache"
cache=$(cd "$cache" && pwd)
kvm=
[ -e /dev/kvm ] && kvm="--device /dev/kvm"

# shellcheck disable=SC2086 # kvm leer oder eine Option
exec podman run --rm --name "havora-image-build-$$" $kvm \
	-v "$here:/image:ro,z" -v "$out:/out:z" -v "$cache:/cache:z" \
	${extra:+-v "$extra:/extra:ro,z"} \
	-e ARCH="$arch" -e VERSION="${VERSION:-$(date -u +%Y%m%d).0}" -e CHANNEL="${CHANNEL:-testing}" \
	-e HAVORA_APT_URI="${HAVORA_APT_URI:-}" -e APT_PROXY="${APT_PROXY:-}" \
	-e LIBGUESTFS_BACKEND=direct \
	"docker.io/library/debian:$SUITE" sh /image/build-in-container.sh
