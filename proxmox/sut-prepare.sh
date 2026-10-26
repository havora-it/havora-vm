#!/bin/sh
# Auf dem frischen Testserver als root: das, was später der Installer
# (freehold-iso) erledigt, plus Testeinstellungen. Debian-Vorlage: Pool rpool
# auf <platte>; bashclub OS: rpool (Root auf ZFS) gibt es schon, nur
# rpool/fo kommt dazu.
#
# Aufruf: sut-prepare.sh <platte> <tang-url> <tang-thp> <registry-ip>
set -eu
disk=$1
tang_url=$2
tang_thp=$3
registry_ip=$4

# Frische VM: cloud-init und apt-daily können dpkg noch sperren
cloud-init status --wait >/dev/null 2>&1 || true
DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -qq -y clevis >/dev/null

# Pool und Datasets wie im Produkt (ADR 0005, repos.md); nie über einen
# vorhandenen Pool (bashclub OS: <platte> ist die Systemplatte)
if zpool list rpool >/dev/null 2>&1; then
	echo "rpool vorhanden (bashclub OS), nur rpool/fo"
else
	zpool create -f -o ashift=12 -O compression=lz4 -O xattr=sa -O acltype=posixacl \
		-O dnodesize=auto -O atime=off -O mountpoint=none rpool "$disk"
fi
# Strenge umask nur für Schlüssel: Sonst entstünde z. B. /etc/containers
# mit 0700, und Dienstnutzer kämen nicht an ihre Quadlets (im ersten Lauf so)
(
	umask 077
	key=$(mktemp)
	openssl rand -hex 32 >"$key"
	zfs create -o encryption=aes-256-gcm -o keyformat=hex -o keylocation=prompt \
		-o mountpoint=/srv/fo rpool/fo <"$key"
	mkdir -p /etc/freehold
	clevis encrypt sss "{\"t\":1,\"pins\":{\"tang\":[{\"url\":\"$tang_url\",\"thp\":\"$tang_thp\"}]}}" \
		<"$key" >/etc/freehold/key.jwe
	# Hinterlegung des Rohschlüssels: im Test nur auf dem Server selbst
	mv "$key" /root/e2e-rohschluessel.hex
)
zfs create -o mountpoint=/var/lib/freehold rpool/fo/freehold
chmod 0700 /var/lib/freehold

# Nur Test: eigene Registry statt registry.freehold-office.de
echo "$registry_ip registry.freehold-office.de" >>/etc/hosts
mkdir -p /etc/containers/registries.conf.d
cat >/etc/containers/registries.conf.d/99-e2e.conf <<C
# Nur E2E-Test (freehold-vm): Test-Registry mit selbst signiertem Zertifikat
[[registry]]
location = "registry.freehold-office.de"
insecure = true
C
echo "vorbereitet: rpool/fo (Tang $tang_url), /var/lib/freehold, Test-Registry $registry_ip"
