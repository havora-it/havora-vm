#!/bin/sh
# Schritte auf der Test-VM für run-unlock.sh (storage.unlock, ADR 0005
# Nachtrag 2026-11-04), als root. Ersetzt den Installer wie
# recovery/quelle-einrichten.sh: Pool auf der zweiten Platte, havora-core,
# von havora-host nur havora-unlock. Den Pin-Wechsel macht derselbe Code wie
# havora apply (plan._key_binding), ohne die übrigen Module.
#   vm.sh setup <verzeichnis mit debs>   Pool, Schlüssel, hv.key (Pin keyfile)
#   vm.sh pins '<storage.unlock als JSON>' ['<storage.encryption als JSON>']
#   vm.sh state                          Zustand nach dem Neustart (eine Zeile je Prüfung)
#   vm.sh recovery                       mit dem Testschlüssel entsperren (wie vom Ausdruck)
# Der Schlüssel liegt NUR für den Test in /root/test-schluessel.
set -eu
data=rpool/hv
yaml=/var/lib/havora/havora.yaml
case "$1" in
setup)
	dir=$2
	export DEBIAN_FRONTEND=noninteractive
	apt-get update -qq
	apt-get install -qq -y clevis clevis-tpm2 age python3-yaml python3-jsonschema python3-jinja2 \
		python3-qrcode curl openssl jose >/dev/null
	dpkg -i "$dir"/havora-core_*.deb >/dev/null
	rm -rf /tmp/havora-host
	dpkg-deb -x "$(ls "$dir"/havora-host_*.deb)" /tmp/havora-host
	install -D -m 0755 /tmp/havora-host/usr/libexec/havora/unlock /usr/libexec/havora/unlock
	install -m 0644 "$(find /tmp/havora-host -name havora-unlock.service | head -1)" /etc/systemd/system/havora-unlock.service
	systemctl daemon-reload
	wipefs -qa /dev/sdb || true
	zpool create -f -o cachefile=/etc/zfs/zpool.cache -O mountpoint=none rpool /dev/sdb
	w=$(openssl rand -hex 32)
	printf '%s\n' "$w" >/root/test-schluessel
	printf '%s\n' "$w" | zfs create -o canmount=off -o encryption=on -o keyformat=passphrase -o pbkdf2iters=100000 \
		-o keylocation=prompt $data
	zfs create -o mountpoint=/var/lib/havora $data/havora
	mkdir -p /etc/havora
	# wie havora-einrichten mit Pin keyfile
	(umask 077; printf '%s\n' "$w" >/etc/havora/hv.key)
	chmod 0400 /etc/havora/hv.key
	printf 'POOL=rpool\nPINS="keyfile"\n' >/etc/havora/unlock.conf
	printf 'storage:\n  pool: rpool\n  unlock: {pins: [keyfile]}\n' >$yaml
	systemctl enable -q havora-unlock.service
	echo "eingerichtet, TPM: $(test -e /dev/tpmrm0 && echo ja || echo nein)"
	;;
pins)
	PYTHONPATH=/usr/share/havora-core python3 - "$2" "${3:-}" <<'P'
import json, sys, yaml
from pathlib import Path
from havora import plan, unlock
from havora.system import System
path = "/var/lib/havora/havora.yaml"
cfg = yaml.safe_load(open(path))
cfg["storage"]["unlock"] = json.loads(sys.argv[1])
if sys.argv[2]:
    cfg["storage"]["encryption"] = json.loads(sys.argv[2])
else:
    cfg["storage"].pop("encryption", None)
open(path, "w").write(yaml.safe_dump(cfg))
facts = {"tpm": unlock.has_tpm(), "secure_boot": unlock.secure_boot()}
facts["unlock"] = unlock.resolve(cfg["storage"], facts["tpm"], facts["secure_boot"])
findings = []
change = plan._key_binding(cfg, facts, Path("/"), System(), findings)
for f in findings:
    print("MELDUNG", f)
if change:
    print("ÄNDERUNG", change.detail)
    change.action()
# wie modules/host/templates/unlock.conf.j2
Path("/etc/havora/unlock.conf").write_text(f'POOL=rpool\nPINS="{" ".join(facts["unlock"]["pins"])}"\n')
print("PINS", " ".join(facts["unlock"]["pins"]), "PCRS", facts["unlock"]["tpm_pcrs"])
P
	;;
state)
	echo "keystatus $(zfs get -H -o value keystatus $data)"
	echo "unit $(systemctl is-active havora-unlock.service)"
	echo "key.jwe $(test -e /etc/havora/key.jwe && echo ja || echo nein)"
	echo "hv.key $(test -e /etc/havora/hv.key && stat -c %a /etc/havora/hv.key || echo nein)"
	echo "pins $(. /etc/havora/unlock.conf; echo "$PINS")"
	journalctl -b -u havora-unlock.service -o cat --no-pager | grep -E 'entsperrt|gesperrt|nicht entsperrt' | tail -2 | sed 's/^/journal /'
	PYTHONPATH=/usr/share/havora-core python3 -c 'from havora import status; from havora.system import System; s = System(); print("status", status._pins("rpool", s, cache="/run/unlock-e2e-tpm.json").line()); print("status", status._recovery("rpool", s, "/etc/havora/key.jwe", cache="/run/unlock-e2e-key.json").line())'
	;;
recovery)
	havora unlock --recovery --code-file - --no-start </root/test-schluessel 2>&1 | tail -1
	echo "keystatus $(zfs get -H -o value keystatus $data)"
	;;
*)
	echo "unbekannt: $1" >&2
	exit 1
	;;
esac
