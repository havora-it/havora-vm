#!/bin/sh
# Testserver (Quelle) für die Wiederherstellungs-Tests (ADR 0025) einrichten,
# als root auf einer frischen VM aus der Vorlage (Debian 13 mit ZFS) mit
# zweiter Platte: Ersatz für den Installer wie sut-prepare.sh, aber mit
# keyformat=passphrase und zwei Tang (Dienstleister: Infra-VM, Kunde: tangd
# auf diesem Rechner), wie es tests/vm/recovery.sh aus freehold-core erwartet.
# Aufruf: quelle-einrichten.sh <verzeichnis mit havora-core_*.deb, havora-host_*.deb> [<platte>] [<tang-url>]
set -eu
dir=$1
disk=${2:-/dev/sdb}
op=${3:-http://10.91.0.20}
port=7500
# wiederholbar: Reste eines früheren Laufs entfernen
systemctl stop havora-unlock.service 2>/dev/null || true
zpool destroy rpool 2>/dev/null || true
rm -rf /etc/havora /var/lib/havora /run/havora
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -qq -y clevis tang age poppler-utils zbar-tools python3-yaml python3-jsonschema python3-jinja2 \
	python3-qrcode curl openssl jose nftables chrony >/dev/null
dpkg -i "$dir"/havora-core_*.deb >/dev/null
# havora-host nur teilweise: havora-unlock (Entsperren beim Start), nicht
# Firewall, Updates usw. des ganzen Hosts
rm -rf /tmp/havora-host
dpkg-deb -x "$(ls "$dir"/havora-host_*.deb)" /tmp/havora-host
install -D -m 0755 /tmp/havora-host/usr/libexec/havora/unlock /usr/libexec/havora/unlock
install -m 0644 "$(find /tmp/havora-host -name havora-unlock.service | head -1)" /etc/systemd/system/havora-unlock.service
mkdir -p /etc/systemd/system/tangd.socket.d
printf '[Socket]\nListenStream=\nListenStream=%s\n' "$port" >/etc/systemd/system/tangd.socket.d/port.conf
systemctl daemon-reload
systemctl enable -q tangd.socket
systemctl restart tangd.socket
curl -fsS "http://127.0.0.1:$port/adv" >/dev/null
thp() { curl -fsS "$1/adv" | jose fmt -j- -g payload -y -o- | jose jwk use -i- -r -u verify -o- | jose jwk thp -i-; }
thp_op=$(thp "$op")
thp_cu=$(thp "http://127.0.0.1:$port")
wipefs -qa "$disk" || true   # frische Platte: kann kurz belegt sein (udev), zpool create -f genügt
zpool create -f -o cachefile=/etc/zfs/zpool.cache -O mountpoint=none rpool "$disk"
w=$(openssl rand -hex 32)
printf '%s\n' "$w" | zfs create -o canmount=off -o encryption=on -o keyformat=passphrase -o pbkdf2iters=100000 \
	-o keylocation=prompt rpool/hv
zfs create -o mountpoint=/var/lib/havora rpool/hv/havora
mkdir -p /etc/havora/secrets
chmod 700 /etc/havora/secrets
openssl rand -base64 32 >/etc/havora/secrets/wireguard_key
policy="{\"t\":1,\"pins\":{\"tang\":[{\"url\":\"$op\",\"thp\":\"$thp_op\"},{\"url\":\"http://127.0.0.1:$port\",\"thp\":\"$thp_cu\"}]}}"
printf '%s\n' "$w" | clevis encrypt sss "$policy" >/etc/havora/key.jwe
chmod 600 /etc/havora/key.jwe
unset w
printf 'POOL=rpool\nMETHOD=tang-sss\n' >/etc/havora/unlock.conf
printf 'POOL=rpool\nKEEP=30\nAUTO=no\n' >/etc/havora/update.conf
cat >/var/lib/havora/havora.yaml <<Y
customer: {name: Testkunde}
operator: {name: Spille IT Solutions}
storage:
  pool: rpool
  encryption:
    method: tang-sss
    tang:
      threshold: 1
      servers:
        - {url: "$op", thp: "$thp_op", owner: operator}
        - {url: "http://127.0.0.1:$port", thp: "$thp_cu", owner: customer}
Y
python3 -c 'import json, yaml; t = yaml.safe_load(open("/var/lib/havora/havora.yaml"))["storage"]["encryption"]["tang"]; print(json.dumps({"servers": t["servers"], "threshold": t["threshold"]}))' >/etc/havora/tang.json
rm -f /root/age-id
age-keygen -o /root/age-id 2>/dev/null
systemctl enable -q havora-unlock.service
systemctl start havora-unlock.service
echo "eingerichtet: $(zfs get -H -o value keystatus,keyformat,pbkdf2iters rpool/hv | paste -sd' ')"
