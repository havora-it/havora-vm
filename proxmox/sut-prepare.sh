#!/bin/sh
# Auf dem frischen Testserver als root: das, was später der Installer
# (havora-iso) erledigt, plus Testeinstellungen. Debian-Vorlage: Pool rpool
# auf <platte>; bashclub OS: rpool (Root auf ZFS) gibt es schon, nur
# rpool/hv kommt dazu.
#
# Aufruf: sut-prepare.sh <platte> <tang-url> <tang-thp> <registry-ip>
set -eu
disk=$1
tang_url=$2
tang_thp=$3
registry_ip=$4

# Frische VM: cloud-init und apt-daily können dpkg noch sperren
cloud-init status --wait >/dev/null 2>&1 || true
# tcpdump: DNS-Mitschnitt (crowdsec-checks.sh), unattended-upgrades wie
# auf bashclub OS
DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -qq -y clevis tcpdump unattended-upgrades >/dev/null

# Paketquelle für crowdsec und den Bouncer (Spiegel von Spille IT, Kanal aus
# CROWDSEC_APT_URI, Vorgabe stable) und debconf crowdsec/capi=false, wie
# später der Installer; Skript und Schlüssel aus freehold-crowdsec
if [ -f /root/crowdsec-apt-source.sh ]; then
	sh /root/crowdsec-apt-source.sh /root/havora-thirdparty.asc
	apt-get -o DPkg::Lock::Timeout=300 update -qq
fi

# Pool und Datasets wie im Produkt (ADR 0005, repos.md); nie über einen
# vorhandenen Pool (bashclub OS: <platte> ist die Systemplatte)
if zpool list rpool >/dev/null 2>&1; then
	echo "rpool vorhanden (bashclub OS), nur rpool/hv"
else
	zpool create -f -o ashift=12 -O compression=lz4 -O xattr=sa -O acltype=posixacl \
		-O dnodesize=auto -O atime=off -O mountpoint=none rpool "$disk"
fi
# Strenge umask nur für Schlüssel: Sonst entstünde z. B. /etc/containers
# mit 0700, und Dienstnutzer kämen nicht an ihre Quadlets (im ersten Lauf so)
(
	umask 077
	key=$(mktemp)
	# keyformat=passphrase (ADR 0025, Entscheidung d): zsync erkennt einen
	# Schlüsselwechsel am pbkdf2salt; die Passphrase sind die 64 Hex-Zeichen
	openssl rand -hex 32 >"$key"
	zfs create -o encryption=aes-256-gcm -o keyformat=passphrase -o pbkdf2iters=100000 -o keylocation=prompt \
		-o mountpoint=/srv/hv rpool/hv <"$key"
	mkdir -p /etc/havora
	clevis encrypt sss "{\"t\":1,\"pins\":{\"tang\":[{\"url\":\"$tang_url\",\"thp\":\"$tang_thp\"}]}}" \
		<"$key" >/etc/havora/key.jwe
	# Hinterlegung des Rohschlüssels: im Test nur auf dem Server selbst
	mv "$key" /root/e2e-rohschluessel.hex
)
zfs create -o mountpoint=/var/lib/havora rpool/hv/havora
chmod 0700 /var/lib/havora

# Nur Test: eigene Registry statt registry.havora-it.de
echo "$registry_ip registry.havora-it.de" >>/etc/hosts
mkdir -p /etc/containers/registries.conf.d
cat >/etc/containers/registries.conf.d/99-e2e.conf <<C
# Nur E2E-Test (freehold-vm): Test-Registry mit selbst signiertem Zertifikat
[[registry]]
location = "registry.havora-it.de"
insecure = true
C
# Nur Test: Signatur-Ablage auch unter den Adressen der Test-Registry, falls
# sie als Spiegel eingetragen wird (havora-host liefert nur
# registry.havora-it.de, ADR 0019)
mkdir -p /etc/containers/registries.d
cat >/etc/containers/registries.d/99-e2e.yaml <<Y
# Nur E2E-Test (freehold-vm): Test-Registry
docker:
  10.91.0.20:
    use-sigstore-attachments: true
  192.168.200.20:
    use-sigstore-attachments: true
Y
echo "vorbereitet: rpool/hv (Tang $tang_url), /var/lib/havora, Test-Registry $registry_ip"
