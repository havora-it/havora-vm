#!/bin/sh
# Teil von image/build.sh im Container debian:<SUITE> (als root, Wegwerf).
# /image (dieses Verzeichnis, nur lesen), /out, /cache, optional /extra.
set -eu
# shellcheck source=/dev/null
. /image/debian.lock
name="havora-$SUITE-$ARCH-$VERSION"
base="debian-$DEBIAN_VERSION-genericcloud-$ARCH-$DEBIAN_BUILD.qcow2"
sha512=
eval "sha512=\${SHA512_$ARCH:?keine Prüfsumme für $ARCH in debian.lock}"
case $CHANNEL in testing | release) ;; *) echo "CHANNEL=$CHANNEL: testing oder release" >&2; exit 2 ;; esac
havora_uri=${HAVORA_APT_URI:-https://apt.havora-it.de/$CHANNEL}

echo "== Werkzeuge"
apt-get update -qq
# Kernel für die libguestfs-Appliance (supermin baut sie aus den Paketen des
# Containers). Gast und Container haben dieselbe Architektur: arm64 baut ein
# arm64-Runner (ADR 0011, zurückgestellt)
DEBIAN_FRONTEND=noninteractive apt-get install -qq -y --no-install-recommends \
	libguestfs-tools "linux-image-$(dpkg --print-architecture)" qemu-utils curl ca-certificates gpg >/dev/null

echo "== Debian-Image $base"
if ! echo "$sha512  /cache/$base" | sha512sum -c --quiet >/dev/null 2>&1; then
	# cloud.debian.org leitet auf einen Spiegel um (-L); erst nach der Prüfung in den Cache
	curl -fsSL -o "/cache/$base.neu" "https://cloud.debian.org/images/cloud/$SUITE/$DEBIAN_BUILD/$base"
	(cd /cache && echo "$sha512  $base.neu" | sha512sum -c --quiet) || { echo "SHA512 von $base passt nicht" >&2; exit 1; }
	mv "/cache/$base.neu" "/cache/$base"
fi

echo "== Schlüssel der Paketquellen"
work=$(mktemp -d)
curl -fsSL -o "$work/bashclub.asc" https://apt.bashclub.org/gpg/bashclub.asc
fpr=$(gpg --show-keys --with-colons "$work/bashclub.asc" | awk -F: '$1 == "fpr" { print $10; exit }')
[ "$fpr" = "$APT_KEY_FPR" ] || { echo "Schlüssel $fpr passt nicht zu debian.lock ($APT_KEY_FPR)" >&2; exit 1; }
gpg --dearmor <"$work/bashclub.asc" >"$work/bashclub-archive-keyring.gpg"

# Dateien für das Image unter $work/layer, Skript im Gast unter /root/havora-image
layer=$work/layer
mkdir -p "$layer/etc/apt/sources.list.d" "$layer/usr/share/keyrings" "$layer/root/havora-image/extra"
cp "$work/bashclub-archive-keyring.gpg" "$layer/usr/share/keyrings/"
cat >"$layer/etc/apt/sources.list.d/bashclub.sources" <<S
# bashclub, Kanal $CHANNEL (bashclub-updates, Werkzeuge)
Types: deb
URIs: https://apt.bashclub.org/$CHANNEL/
Suites: $SUITE
Components: main
Signed-By: /usr/share/keyrings/bashclub-archive-keyring.gpg
S
cat >"$layer/etc/apt/sources.list.d/havora.sources" <<S
# Havora Workspace (Schlüssel vorerst von bashclub mitbenutzt)
Types: deb
URIs: $havora_uri
Suites: $SUITE
Components: main
Signed-By: /usr/share/keyrings/bashclub-archive-keyring.gpg
S
if [ -d /extra ]; then cp /extra/*.deb "$layer/root/havora-image/extra/" 2>/dev/null || true; fi
cp /image/customize.sh "$layer/root/havora-image/"
printf 'APT_PROXY=%s\nNAME=%s\nDEBIAN_BUILD=%s\n' "$APT_PROXY" "$name" "$DEBIAN_BUILD" >"$layer/root/havora-image/env"

echo "== Havora-Schicht (virt-customize)"
cp "/cache/$base" "$work/$name.qcow2"
# Der Root im genericcloud-Image hat genug Platz (3 GiB); beim ersten Start
# vergrößert cloud-init (growpart) ihn auf die Plattengröße.
virt-customize -q -a "$work/$name.qcow2" --network --no-selinux-relabel \
	--copy-in "$layer/etc/apt:/etc" --copy-in "$layer/usr/share/keyrings:/usr/share" \
	--copy-in "$layer/root/havora-image:/root" \
	--run-command "sh /root/havora-image/customize.sh" \
	--delete /root/havora-image
virt-copy-out -a "$work/$name.qcow2" /usr/share/havora-image/manifest "$work"
cp "$work/manifest" "/out/$name.manifest"

echo "== Ausgabe"
virt-sparsify -q --in-place "$work/$name.qcow2"
qemu-img convert -c -O qcow2 "$work/$name.qcow2" "/out/$name.qcow2"
qemu-img convert -O raw "$work/$name.qcow2" "/out/$name.raw"
rm -rf "${work:?}"
cd /out
sha256sum "$name.qcow2" "$name.raw" "$name.manifest" >SHA256SUMS
ls -l /out
echo "== fertig: $name"
