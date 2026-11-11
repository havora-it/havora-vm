#!/bin/sh
# Läuft im Gast (virt-customize --run-command, ohne laufendes systemd):
# Havora-Schicht des Cloud-Images (ADR 0043). Keine Antwortdatei, keine
# Secrets, keine Host-Schlüssel, leere machine-id: Alles Kundenspezifische
# entsteht beim ersten Start (cloud-init, havora apply).
set -eu
# shellcheck source=/dev/null
. /root/havora-image/env
export DEBIAN_FRONTEND=noninteractive
if [ -n "$APT_PROXY" ]; then
	printf 'Acquire::http::Proxy "%s";\n' "$APT_PROXY" >/etc/apt/apt.conf.d/00havora-image-proxy
fi
apt-get update -qq
apt-get -o Dpkg::Options::=--force-confold -qq -y full-upgrade >/dev/null
# havora-host zieht podman, unbound, chrony, wireguard-tools, bashclub-updates …;
# keine Empfehlungen (Suggests/Recommends wie bashclub-boot-env bleiben draußen)
set -- havora-core havora-host qemu-guest-agent bashclub-archive-keyring
for deb in /root/havora-image/extra/*.deb; do
	[ -e "$deb" ] && set -- "$@" "$deb"
done
apt-get -qq -y --no-install-recommends install "$@" >/dev/null
# Kein ZFS im Image (Speicher vom Hypervisor)
if dpkg-query -W -f '${Status}\n' 'openzfs-zfsutils' 'zfsutils-linux' 2>/dev/null | grep -q '^install ok'; then
	echo "ZFS im Image: Abhängigkeit prüfen (bashclub-updates ohne bashclub-boot-env?)" >&2
	exit 1
fi

mkdir -p /usr/share/havora-image
{
	echo "# $NAME (ADR 0043), Debian genericcloud $DEBIAN_BUILD"
	dpkg-query -W -f '${Package} ${Version}\n'
} >/usr/share/havora-image/manifest
printf 'NAME=%s\nDEBIAN_BUILD=%s\n' "$NAME" "$DEBIAN_BUILD" >/etc/havora-image-release

# Aufräumen: Proxy, Paketlisten, Host-Schlüssel, machine-id, cloud-init-Zustand
rm -f /etc/apt/apt.conf.d/00havora-image-proxy /etc/ssh/ssh_host_*
apt-get clean
rm -rf /var/lib/apt/lists/*
: >/etc/machine-id
rm -f /var/lib/dbus/machine-id
cloud-init clean --logs --seed >/dev/null 2>&1 || true
