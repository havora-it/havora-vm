#!/bin/sh
# Baut freehold-samba aus freehold-images und legt es in die Test-Registry.
# Aufruf auf der Infra-VM als root: infra-push-samba.sh <Containerfile> [reihe]
set -eu
containerfile=$1
series=${2:-4.24}
tag=registry.freehold-office.de/freehold-samba:$series
build=$(mktemp -d)
trap 'rm -rf "$build"' EXIT
cp "$containerfile" "$build/Containerfile"
podman build -q --build-arg SAMBA_SERIES="$series" -t "$tag" "$build" >/dev/null
podman push -q --tls-verify=false "$tag" "docker://127.0.0.1/freehold-samba:$series"
echo "$tag in der Test-Registry"
