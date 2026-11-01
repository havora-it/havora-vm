#!/bin/sh
# Eingabe für run-full.sh: nur Testdateien, keine Pakete. Die Pakete kommen
# auf dem Testserver aus havora-testing (apt), so wie bei einem Kunden; der
# Lauf prüft damit zugleich die Paketkette (CI → Pulp → apt).
#
# Aufruf: eingabe.sh <arbeitsbereich> <ziel>
#   <arbeitsbereich>: Verzeichnis mit freehold-proxy, -identity, -crowdsec,
#     -vault, -mail, -cloud, -chat und -turn (Git-Repos); Testdateien je
#     REF (Standard origin/main), freehold-vm (dieses Repo) im aktuellen Stand
set -eu
ws=$(cd "$1" && pwd)
mkdir -p "$2"
out=$(cd "$2" && pwd)
here=$(cd "$(dirname "$0")" && pwd)
proxmox=$(cd "$here/.." && pwd)
ref=${REF:-origin/main}
rm -f "$out"/*.deb "$out/staende.txt"

# take <repo> <pfad im repo> [<zielname>]
take() {
	git -C "$ws/freehold-$1" show "$ref:$2" >"$out/${3:-$(basename "$2")}"
}
take proxy tests/vm/checks.sh proxy-checks.sh
take proxy tests/vm/backend.py
take identity tests/vm/identity-e2e.py
take identity tests/vm/smtp-sink.py
take crowdsec upstream/apt-source.sh crowdsec-apt-source.sh
take crowdsec share/keyrings/havora-thirdparty.asc
take vault tests/vm/vault-e2e.py
take mail tests/vm/mail-e2e.py
take mail tests/vm/e2e-extra.sh
take cloud tests/vm/cloud-e2e.py
take chat tests/vm/chat-e2e.py
take chat tests/vm/chat-checks.sh
take turn tests/vm/turn-e2e.py
take turn tests/vm/images.sh turn-images.sh
for r in proxy identity crowdsec vault mail cloud chat turn; do
	echo "freehold-$r $(git -C "$ws/freehold-$r" rev-parse --short "$ref") (Testdateien)" >>"$out/staende.txt"
done

cp "$proxmox/sut-prepare.sh" "$proxmox/bashclub-os-sut.sh" "$proxmox/s1/crowdsec-checks.sh" "$out/"
cp "$proxmox/minimal/checks.sh" "$proxmox/minimal/minimal-e2e.py" "$out/"
# Mails von Authelia und Passwortsafe (smtp-ldap), eigener Name neben
# mail-e2e.py aus freehold-mail
cp "$proxmox/smtp-ldap/mail-e2e.py" "$out/send-e2e.py"
cp "$proxmox/smtp-ldap/smtp-e2e.py" "$out/"
cp "$here/havora.yaml" "$here/quelle.sh" "$here/full-checks.sh" "$here/full-e2e.py" "$out/"
ls "$out"
cat "$out/staende.txt"
