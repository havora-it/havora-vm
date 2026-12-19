#!/bin/sh
# Befehle für die Gegenseite werden bewusst lokal zusammengesetzt
# shellcheck disable=SC2029,SC2086
# Gesamt-E2E: alle bisherigen Havora-Module zusammen auf einer VM, so wie ein
# Kunde Havora bekommt. bashclub OS aus der testing-ISO, 16 GB RAM
# (Referenz-Hardware), Pakete ausschließlich aus havora-testing (apt, nicht
# selbst gebaut: Test der Paketkette), Images aus der Test-Registry.
# Ausstattung: Minimal (identity, proxy, firewall, crowdsec, vault,
# antivirus) plus db, mail, cloud, chat und turn.
#
# Geprüft: Einrichtung in einem apply (zweites apply -n leer), Status ohne
# WARN/CRIT, Kernprüfungen jedes Moduls (Anmeldung, Grundfunktion), alle
# Module senden über Stalwart (DKIM bei Passwortsafe und Chat geprüft),
# Speicher je Dienst nach Start, nach Anmeldung und unter leichter Last,
# nmap von außen, CrowdSec-Sperre, Föderation an und aus, Neustart mit Tang
# (Zeit bis alles healthy). Danach VM löschen (--keep: behalten).
#
# Aufruf als root auf dem Proxmox-Host: run-full.sh <eingabe> [--keep]
#   <eingabe>: aus full/eingabe.sh (nur Testdateien)
#   VMID, IP, MAC, PORT: Test-VM (Standard 9295, 10.91.0.195) und Port des
#     Antwortdatei-Servers
#   HAVORA_APT: Quelle der Havora-Pakete (Standard havora-testing intern);
#     das Testnetz erreicht sie nur über den apt-Cache der Infra-VM als
#     HTTP-Proxy (APT_PROXY, Standard http://10.91.0.20:3142, nur für diesen
#     Rechner)
#   EXTRA_DEBS: Pakete aus Branches eigener Fixes (Pfade auf dem
#     Proxmox-Host, durch Leerzeichen getrennt), nach havora-testing per apt
#     eingespielt und im Log als Branch-Stand gekennzeichnet
#   SKIP_SETUP=1: VM aus einem früheren Lauf (--keep) weiterverwenden, ab
#     der Einrichtung (Fehlersuche)
set -u
input=$(cd "$1" && pwd)
keep=${2:-}
vmid=${VMID:-9295}
ip=${IP:-10.91.0.195}
mac=${MAC:-52:54:00:91:01:95}
infra=10.91.0.20
domain=e2e.example.org
havora_apt=${HAVORA_APT:-http://192.168.221.6:8080/pulp/content/havora/testing}
apt_proxy=${APT_PROXY:-http://10.91.0.20:3142}
packages="havora-host havora-firewall havora-crowdsec havora-identity havora-proxy havora-vault havora-antivirus havora-db havora-mail havora-cloud havora-chat havora-turn"
failed=0
out=/tmp/e2e-full-$vmid
: >"$out-messung.txt"
ssh_opts="-o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5"
sut() { timeout 900 ssh $ssh_opts "root@$ip" "cd /; $*"; }
sut_long() { timeout 3600 ssh $ssh_opts "root@$ip" "cd /; $*"; }
infra() { timeout 300 ssh $ssh_opts "debian@$infra" "$@"; }
check() {
	name=$1
	shift
	if "$@" >"$out-check.txt" 2>&1; then
		echo "OK     $name"
		grep '^OK ' "$out-check.txt" | sed 's/^OK /       /'
	else
		echo "FEHLER $name"
		sed 's/^/       /' "$out-check.txt" | tail -15
		failed=$((failed + 1))
	fi
	grep '^MESSUNG ' "$out-check.txt" | sed 's/^MESSUNG //' >>"$out-messung.txt"
}
wait_sut() {
	sleep 15
	for _ in $(seq 60); do sut true 2>/dev/null && return 0; sleep 5; done
	return 1
}
# Prüfungen der Minimal-Ausstattung (minimal/checks.sh), Testnetz und
# Zertifikat aus freehold-proxy (proxy-checks.sh), Gesamt (full/full-checks.sh)
mc() { sut "E2E_DOMAIN=$domain bash /root/e2e/checks.sh $*"; }
pc() { sut "E2E_DOMAIN=$domain bash /root/e2e/proxy-checks.sh $*"; }
fc() { sut "bash /root/e2e/full-checks.sh $*"; }
cs() { sut "sh /root/e2e/crowdsec-checks.sh $*"; }
fe() { sut "python3 /root/e2e/full-e2e.py $*"; }
# Testskripte der Module, aus dem Namespace extern (öffentlicher Client
# 192.0.2.7) bzw. vom Server selbst
id_e2e() { sut "python3 /root/identity-e2e.py $*"; }
mail_ext() { sut "ip netns exec extern env MAIL_ADDR=192.0.2.1 python3 /root/mail-e2e.py $*"; }
# Aus dem internen Netz lan (access.internal_networks), z. B. Einlieferung 587 (immer intern, ADR 0042)
mail_lan() { sut "ip netns exec lan env MAIL_ADDR=172.31.99.1 python3 /root/mail-e2e.py $*"; }
# Ports aus einem Namespace: ports_ns <namespace> <adresse> offen|zu <port…>
ports_ns() {
	ns=$1 addr=$2 want=$3
	shift 3
	sut "ip netns exec $ns python3 - $addr $want $*" <<'PY'
import socket, sys
addr, want, ports = sys.argv[1], sys.argv[2], sys.argv[3:]
bad = []
for p in ports:
    try:
        socket.create_connection((addr, int(p)), 5).close()
        state = "offen"
    except OSError:
        state = "zu"
    print(f"OK {addr}:{p} {state}" if state == want else f"{addr}:{p} {state}, erwartet {want}")
    bad += [p] if state != want else []
sys.exit(1 if bad else 0)
PY
}
mail_loc() { sut "MAIL_ADDR=127.0.0.1 python3 /root/mail-e2e.py $*"; }
vault_ext() { sut "ip netns exec extern env VAULT_ADDR=192.0.2.1 python3 /root/vault-e2e.py $*"; }
vault_loc() { sut "VAULT_ADDR=127.0.0.1 python3 /root/vault-e2e.py $*"; }
cloud_ext() { sut "ip netns exec extern env CLOUD_ADDR=192.0.2.1 python3 /root/cloud-e2e.py $*"; }
cloud_loc() { sut "CLOUD_ADDR=127.0.0.1 python3 /root/cloud-e2e.py $*"; }
chat_ext() { sut "ip netns exec extern env CHAT_ADDR=192.0.2.1 python3 /root/chat-e2e.py $*"; }
chat_loc() { sut "CHAT_ADDR=127.0.0.1 python3 /root/chat-e2e.py $*"; }
turn_ext() { sut "ip netns exec extern env TURN_ADDR=192.0.2.1 E2E_DOMAIN=$domain python3 /root/e2e/turn-e2e.py $*"; }
turn_loc() { sut "TURN_ADDR=127.0.0.1 E2E_DOMAIN=$domain python3 /root/e2e/turn-e2e.py $*"; }
smtp_e2e() { sut "python3 /root/smtp-e2e.py $*"; }
send_e2e() { sut "VAULT_ADDR=127.0.0.1 python3 /root/send-e2e.py $*"; }
idempotent() { sut "havora apply -n | grep -qx 'Keine Änderungen.'"; }
now() { sut "date +%s"; }
# Ausdruck des Wiederherstellungsschlüssels (ADR 0025) macht der Test nicht
status_ok() { fc status "'Havora Wiederherstellung'" "$@"; }
# Nach dem Neustart: Namespaces, Test-SMTP, Soll-Records in Knot (Testaufbau,
# übersteht den Neustart nicht)
testnetz_neu() {
	mc netze >/dev/null 2>&1
	mc smtp >/dev/null 2>&1
	mail_loc dns-publish "$domain" >/dev/null 2>&1
	sut "havora-mail dns --check >/dev/null 2>&1"
}
# Speicher je Dienst; Tabelle am Ende
memory() { fc memory "'$1'"; }
nmap_extern() {
	sut "ip netns exec extern nmap -n -Pn -sS -p- --min-rate 5000 -oG - -S 192.0.2.7 192.0.2.1 >/tmp/nmap4.txt 2>&1
		ip netns exec extern nmap -n -Pn -6 -sS -p- --min-rate 5000 -oG - 2001:db8:e2e::1 >/tmp/nmap6.txt 2>&1
		ip netns exec extern nmap -n -Pn -sU -p 53,88,123,137,389,464,500,5353,5432,51820,3478,5349,5766,7882,8008,20000,22000 -oG - -S 192.0.2.7 192.0.2.1 >/tmp/nmapu.txt 2>&1
		rc=0
		for f in 4 6; do
			open=\$(grep -o '[0-9]*/open/tcp' /tmp/nmap\$f.txt | cut -d/ -f1 | sort -n | xargs)
			echo \"MESSUNG nmap IPv\$f TCP offen: \$open\"
			# ADR 0042: 80 (proxy.http) und 587 (mail.submission) nur intern
			[ \"\$open\" = '25 443 465 993 3478 5349 7881' ] || rc=1
		done
		udp=\$(grep -o '[0-9]*/[a-z|]*/udp' /tmp/nmapu.txt | xargs)
		echo \"MESSUNG nmap IPv4 UDP (Auswahl): \$udp\"
		# offen (mit Antwort): STUN/TURN 3478 sicher, LiveKit 7882 je nach
		# Probe (sonst open|filtered); WireGuard und die Relay-Ports antworten
		# Fremden nicht (open|filtered bzw. closed ohne Allocation)
		open=\$(echo \"\$udp\" | tr ' ' '\\n' | grep '/open/' | cut -d/ -f1 | sort -n | xargs)
		case \"\$open\" in '3478'|'3478 7882') ;; *) echo \"UDP offen: \$open\"; rc=1 ;; esac
		echo \"\$udp\" | grep -Eq '7882/open' || { echo 'UDP 7882 (LiveKit) nicht offen'; rc=1; }
		exit \$rc"
}
# Zeit vom Neustart bis alle Container healthy (vom Proxmox-Host gemessen)
reboot_healthy() {
	start=$1
	for _ in $(seq 180); do
		if fc healthy-all >"$out-healthy.txt" 2>&1; then
			tail -1 "$out-healthy.txt"
			echo "MESSUNG Neustart bis alle Container healthy: $(($(date +%s) - start)) s"
			return 0
		fi
		sleep 5
	done
	cat "$out-healthy.txt"
	return 1
}

if [ -z "${SKIP_SETUP:-}" ]; then
	echo "== VM $vmid ($ip) mit bashclub OS aus der ISO (16 GB RAM, 4 vCPU)"
	MEMORY=16384 DISK=40 PORT=${PORT:-8195} sh "$input/bashclub-os-sut.sh" "$vmid" "$ip" "$mac" || { echo "Installation gescheitert"; exit 1; }
	wait_sut || { echo "Testserver nicht erreichbar"; exit 1; }

	thp=$(infra "sudo tang-show-keys" | head -1)
	disk=$(sut "ls /dev/disk/by-id/ | grep -m1 'drive-scsi1$'")
	sut "mkdir -p /root/e2e"
	scp $ssh_opts -q -r "$input"/* "root@$ip:/root/e2e/"
	sut "cd /root/e2e && cp crowdsec-apt-source.sh havora-thirdparty.asc identity-e2e.py smtp-sink.py vault-e2e.py send-e2e.py smtp-e2e.py mail-e2e.py cloud-e2e.py chat-e2e.py /root/"
	sut "cat /root/e2e/staende.txt" | sed 's/^/       Stand: /'
	check "Installer-Ersatz (rpool/hv, Tang, Test-Registry)" sut "sh /root/e2e/sut-prepare.sh /dev/disk/by-id/$disk http://$infra $thp $infra"
	check "Paketquellen: havora-testing ($havora_apt), apt.bashclub.org testing" sut "APT_PROXY=$apt_proxy sh /root/e2e/quelle.sh $havora_apt"
	check "Testnetz: Pebble, Knot, Namespaces extern und lan" mc testnetz
	check "Testnetz: DNSSEC für $domain (Knot)" sut "E2E_DOMAIN=$domain bash /root/e2e/e2e-extra.sh testnetz2"
	sut "sed 's/__TANG_THP__/$thp/' /root/e2e/havora.yaml >/root/havora.yaml"
	check "Antwortdatei mit Wurzel der ACME-CA" mc antwortdatei
	# Ein in Pulp neu veröffentlichtes Paket gleicher Version liegt im apt-Cache
	# womöglich noch in der alten Fassung (Größe/Hash passen nicht). Dann ein
	# zweiter Versuch mit Cache-Control: no-cache; apt lädt dabei nur, was
	# noch nicht in /var/cache/apt/archives liegt.
	check "Pakete aus havora-testing installieren" sut_long "export DEBIAN_FRONTEND=noninteractive; apt-get -o DPkg::Lock::Timeout=300 install -qq -y $packages || { echo 'zweiter Versuch ohne apt-Cache (No-Cache)'; apt-get -o DPkg::Lock::Timeout=300 -o Acquire::http::No-Cache=true install -qq -y $packages; }"
	extra_pkgs=""
	if [ -n "${EXTRA_DEBS:-}" ]; then
		extra_pkgs=$(for d in $EXTRA_DEBS; do dpkg-deb -f "$d" Package; done | tr '\n' ' ')
		sut "rm -rf /root/extra-debs; mkdir -p /root/extra-debs"
		scp $ssh_opts -q $EXTRA_DEBS "root@$ip:/root/extra-debs/"
		check "BRANCH-STAND (nicht aus havora-testing): $extra_pkgs" sut "export DEBIAN_FRONTEND=noninteractive; apt-get -o DPkg::Lock::Timeout=300 install -qq -y /root/extra-debs/*.deb && for d in /root/extra-debs/*.deb; do echo \"OK Branch-Deb \$(basename \$d)\"; done"
	fi
	check "Alle Havora-Pakete aus havora-testing, havora-mail >= 0.4.0" sut "for p in havora-core $packages; do case ' $extra_pkgs ' in *\" \$p \"*) echo \"OK \$p Branch-Stand\"; continue;; esac; v=\$(dpkg-query -W -f '\${Version}' \$p) || exit 1; apt-cache madison \$p | grep -F \" \$v \" | grep -qF '$havora_apt' || { echo \"\$p \$v nicht aus havora-testing\"; exit 1; }; echo \"OK \$p \$v\"; done; dpkg --compare-versions \$(dpkg-query -W -f '\${Version}' havora-mail) ge 0.4.0"
	sut "dpkg-query -W 'havora-*' 'crowdsec*' 'bashclub-*'" | sed 's/^/       Stand: /'
	check "Werkzeuge für die DKIM-Prüfung (python3-dkim)" fc dkim-tools
	[ "$failed" -eq 0 ] || { echo "== Abbruch: Aufbau gescheitert ($failed Fehler)"; exit 1; }
fi

echo "== Einrichtung in einem apply"
check "havora validate (ohne FEHLER)" sh -c "ssh $ssh_opts root@$ip 'havora validate' 2>&1 | tee /dev/stderr | grep -q '^OK'"
ssh $ssh_opts "root@$ip" "havora validate" 2>&1 | grep -E '^(WARNUNG|HINWEIS)' | sed 's/^/       validate: /'
t0=$(date +%s)
check "havora apply (ein Lauf)" sut_long "havora apply >/root/apply.txt 2>&1; rc=\$?; grep -v '^  ' /root/apply.txt | tail -8; test \$rc = 0"
echo "MESSUNG Dauer des ersten apply: $(($(date +%s) - t0)) s" >>"$out-messung.txt"
check "Zweites apply -n leer" sh -c "ssh $ssh_opts root@$ip 'havora apply -n' | tee /dev/stderr | grep -qx 'Keine Änderungen.'"
check "Alle Container healthy (≤ 10 min)" fc wait-healthy "$(now)" 600
check "Zertifikat *.$domain von der ACME-CA" pc zertifikat
# Nur Test: Wurzel der Test-CA im Zertifikatsspeicher des Hosts (wie eine
# eigene CA beim Selfhosting); die Dienste lesen sie beim Start
check "Wurzel der Test-CA im Host, Dienste neu gestartet, certsync" sut "cp /root/e2e-acme-root.pem /usr/local/share/ca-certificates/e2e-acme.crt && update-ca-certificates >/dev/null && systemctl --user -M hv-identity@ restart havora-identity-authelia.service && systemctl --user -M hv-vault@ restart havora-vault-vaultwarden.service && systemctl --user -M hv-chat@ restart havora-chat-mas.service havora-chat-lk-jwt.service && systemctl --user -M hv-cloud@ restart havora-cloud-collabora.service havora-cloud-opencloud.service && havora-mail certsync && systemctl --user -M hv-mail@ restart havora-mail-bulwark.service && systemctl start havora-turn-certsync-refresh.service && test ! -e /srv/hv/mail/tls/placeholder && test ! -e /srv/hv/turn/tls/placeholder"
check "Alle Container healthy nach dem Neustart der Dienste" fc wait-healthy "$(now)" 300
mc smtp >/dev/null 2>&1
check "Mail: Soll-Records per RFC 2136 in Knot (Testaufbau)" mail_loc dns-publish "$domain"
# Den Stand für havora status schreibt erst die nächste Prüfung
sut "havora-mail dns --check >/dev/null 2>&1"
# Der erste Abgleich des Chats läuft oft, bevor MAS bereit ist (nur WARN,
# nächster Lauf in 15 min): jetzt nachholen
sut "havora-chat sync >/dev/null 2>&1; systemctl start havora-mail-addressbook.service havora-mail-blocklists.service >/dev/null 2>&1"
check "Status ohne WARN/CRIT (außer Wiederherstellung)" status_ok
# storage.arc_min/arc_max (auto: RAM/32 bzw. 1 GiB je TiB Pool, mindestens
# 1 GiB) müssen im laufenden System gelten, nicht nur in modprobe.d
check "ARC-Grenzen wirken (zfs_arc_min/max, arcstats c_min/c_max wie in havora-zfs.conf)" fc arc "'nach Start'"
sut "havora status" >"$out-status.txt" 2>&1
sed 's/^/       /' "$out-status.txt"
check "Speicher nach dem Start" memory "nach Start"

echo "== Anmeldung (Authelia über Caddy, von außen)"
check "AD-Nutzer e2e-anna (Domain Admins), e2e-bert, mit Mailadresse" id_e2e users
check "sso: Anmeldeseite, HSTS, ohne Server-Kennung" mc e2e extern 192.0.2.8 headers
check "OIDC-Discovery" mc e2e extern 192.0.2.8 discovery
# TOTP direkt an Authelia (identity-e2e.py): Den Code holt die Prüfung per
# IMAP von 127.0.0.1 des Hosts, aus dem Namespace extern ginge das nicht
check "TOTP für e2e-anna (Code per Mail über Stalwart, IMAP)" id_e2e totp
check "TOTP für e2e-bert" id_e2e totp-bert
check "admin von außen 403, auch mit 2FA" mc e2e extern 192.0.2.8 admin-extern
check "admin aus internal_networks (lan): SAMADCON nur für Admins" mc e2e lan 172.31.99.7 admin-intern

echo "== Alle Module senden über Stalwart"
check "App-Passwörter der Module (identity, vault, cloud, chat)" smtp_e2e accounts identity vault cloud chat
check "Konfigurationen: mail.$domain:4587 mit eigenem Konto (Authelia, Passwortsafe, Dateiablage, Synapse, MAS)" sut "grep -q 'submission://mail.$domain:4587' /srv/hv/identity/authelia/configuration.yml && grep -qx 'SMTP_HOST=mail.$domain' /srv/hv/vault/vaultwarden.env && grep -qx 'SMTP_USERNAME=havora-smtp-vault@$domain' /srv/hv/vault/vaultwarden.env && grep -qx 'NOTIFICATIONS_SMTP_USERNAME=havora-smtp-cloud@$domain' /srv/hv/cloud/opencloud.env && grep -q 'smtp_host: \"mail.$domain\"' /srv/hv/chat/synapse.yaml && grep -q 'smtp_user: \"havora-smtp-chat@$domain\"' /srv/hv/chat/synapse.yaml && grep -q 'hostname: \"mail.$domain\"' /srv/hv/chat/mas.yaml"
s=$(now)
check "Authelia über Stalwart: Code im Postfach von e2e-bert" sh -c "ssh $ssh_opts root@$ip 'VAULT_ADDR=127.0.0.1 python3 /root/send-e2e.py authelia-trigger' && ssh $ssh_opts root@$ip \"python3 /root/smtp-e2e.py imap e2e-bert 'Anmeldung <sso@$domain>' $s\""
s=$(now)
check "Passwortsafe über Stalwart zum Smarthost" send_e2e vault "'Passwortsafe <noreply@$domain>'" pruefung@extern.example
check "   DKIM-Signatur der Mail des Passwortsafes gültig" fe dkim Passwortsafe "$s"
check "Dateiablage über Stalwart zum Smarthost, DKIM" sh -c "x=\$(ssh $ssh_opts root@$ip 'python3 /root/smtp-e2e.py cloud-send pruefung@extern.example') && ssh $ssh_opts root@$ip \"python3 /root/smtp-e2e.py sink \$x 'Dateiablage <noreply@$domain>' dkim\""
check "Modulkonto: fremder Absender abgewiesen" smtp_e2e foreign-sender

echo "== Mail (havora-mail)"
check "Zustellung anna → bert über 587 (STARTTLS, Anmeldung, aus lan; 587 ist immer intern)" mail_lan submission e2e-anna e2e-bert
check "IMAP-Abruf (993, extern)" mail_ext imap e2e-bert
check "Geräte-Passwort im Webmailer: IMAP, SMTP, CardDAV; keine weiteren Zugänge" mail_loc device-password e2e-bert
check "Eingehend über 25 (extern), kein offenes Relay" mail_ext inbound e2e-bert
check "EICAR abgewiesen (clamav-milter)" mail_ext eicar e2e-bert
check "Webmailer per SSO (Authelia, Passwort + TOTP)" mail_loc webmail e2e-bert

echo "== Passwortsafe (havora-vault)"
check "Erste Anmeldung per SSO (extern): Konto, Master-Passwort" vault_ext sso e2e-bert
check "Erneute Anmeldung per SSO" vault_ext sso-again e2e-bert
check "Registrierung ohne SSO abgewiesen" vault_ext signup
check "/admin von außen 403" vault_ext admin-extern
# Die Abfrage von /admin von außen gilt CrowdSec zu Recht als Abtasten
# (http-admin-interface-probing): Sperre für die weiteren Prüfungen aufheben
check "   CrowdSec sperrt 192.0.2.7 nach /admin von außen (Abtasten)" sut "timeout 60 sh -c 'until cscli decisions list -i 192.0.2.7 -o raw | grep -q admin-interface-probing; do sleep 5; done'"
mc entsperren 192.0.2.7 >/dev/null 2>&1

echo "== Dateiablage und Office (havora-cloud)"
check "e2e-bert: Anmeldung per SSO (extern), Rolle user" cloud_ext login e2e-bert user
check "e2e-anna: Anmeldung per SSO (extern), Rolle admin" cloud_ext login e2e-anna admin
check "Dateien hoch- und herunterladen (WebDAV)" cloud_ext files e2e-bert
check "EICAR in Quarantäne, saubere Datei geht durch (havora-antivirus)" cloud_ext virus e2e-bert on
check "Quarantäne leeren" cloud_loc quarantine clear
check "docx in Collabora öffnen, bearbeiten, speichern (WOPI, extern)" cloud_ext office e2e-bert

echo "== Chat (havora-chat, havora-db)"
check "Abgleich legt havora-chat-users und havora-chat-bots an" sut "havora-chat sync >/dev/null; samba-tool group show havora-chat-users >/dev/null && samba-tool group show havora-chat-bots >/dev/null"
check "e2e-anna in havora-chat-users; e2e-carl neu (TOTP)" sh -c "ssh $ssh_opts root@$ip 'samba-tool group addmembers havora-chat-users e2e-anna' && ssh $ssh_opts root@$ip 'cd /; CHAT_ADDR=127.0.0.1 python3 /root/chat-e2e.py aduser e2e-carl havora-chat-users'"
check "e2e-bert (nicht in der Gruppe): Chat verweigert" chat_ext denied e2e-bert
check "Element Web, .well-known, keine Passwort-Anmeldung (extern)" chat_ext element
check "e2e-anna: SSO wie Element Web mit TOTP (extern)" chat_ext login e2e-anna
check "e2e-carl: SSO (extern)" chat_ext login e2e-carl
check "Zwei AD-Nutzer chatten in einem Raum" chat_ext chat e2e-carl
check "Element Call: LiveKit-JWT über lk-jwt-service (extern)" chat_ext call
check "LiveKit TCP 7881 von außen" chat_ext tcp 7881
# Synapse sendet über Stalwart: Benachrichtigung über ungelesene Nachrichten
# an eine Adresse außerhalb (Smarthost), frühestens nach 10 min
check "AD: Mail von e2e-carl nach außen, Abgleich zieht sie nach" sh -c "ssh $ssh_opts root@$ip 'samba-tool user rename e2e-carl --mail-address=carl@extern.example' && ssh $ssh_opts root@$ip \"bash /root/e2e/chat-checks.sh sync '@e2e-carl'\""
check "e2e-carl: E-Mail-Pusher für carl@extern.example" fe chat-pusher e2e-carl carl@extern.example
s_chat=$(now)
check "e2e-anna schreibt e2e-carl, ungelesen" fe chat-unread e2e-anna e2e-carl

echo "== Föderation kurz an und aus (havora-chat federation)"
check "Föderation off (Standard): von außen zu" chat_ext federation off
check "havora-chat federation open --yes" sut "havora-chat federation open --yes >/tmp/fed.log 2>&1 || { tail -20 /tmp/fed.log; exit 1; }"
check "Föderation open: von außen erreichbar" chat_ext federation open
check "havora-chat federation off --yes" sut "havora-chat federation off --yes >/tmp/fed.log 2>&1 || { tail -20 /tmp/fed.log; exit 1; }"
check "Föderation wieder off: von außen zu" chat_ext federation off
check "Idempotenz nach dem Umschalten" idempotent

echo "== TURN (havora-turn)"
check "Allocate über UDP, Weiterleitung zum Peer 192.0.2.8" turn_ext allocate udp --peer 192.0.2.8
check "Allocate über TLS 443 (caddy-l4), Weiterleitung" turn_ext allocate tls443 --peer 192.0.2.8
check "Keine Weiterleitung in private Netze und Loopback" turn_ext denied udp 127.0.0.1 "$ip" 10.91.0.1 10.77.0.1 169.254.1.3
check "Bot-Konto e2e-bot, Token" sut "samba-tool user add e2e-bot --random-password >/dev/null && samba-tool group addmembers havora-chat-bots e2e-bot >/dev/null && havora-chat sync >/dev/null 2>&1; havora-chat bot token e2e-bot --label E2E >/tmp/bot.txt; sed -n 's/^Token: *//p' /tmp/bot.txt >/root/bot-token; chmod 600 /root/bot-token; test -s /root/bot-token"
check "Synapse /voip/turnServer, Zugang gilt über UDP" turn_ext synapse udp /root/bot-token --peer 192.0.2.8

echo "== Speicher nach Anmeldung in allen Diensten"
check "Speicher nach Anmeldung" memory "nach Anmeldung"

echo "== Leichte Last: Office-Dokument offen, Chat, Mail"
sut "rm -f /run/e2e-office-open; systemd-run --unit=e2e-office-hold python3 /root/e2e/full-e2e.py office-hold e2e-bert 240" >/dev/null 2>&1
check "Dokument in Collabora offen" sut "timeout 180 sh -c 'until test -e /run/e2e-office-open; do sleep 3; done'"
check "Chat unter Last" chat_ext chat e2e-carl
check "Mail unter Last (587 → IMAP)" sh -c "ssh $ssh_opts root@$ip 'cd /; ip netns exec lan env MAIL_ADDR=172.31.99.1 python3 /root/mail-e2e.py submission e2e-bert e2e-anna && ip netns exec extern env MAIL_ADDR=192.0.2.1 python3 /root/mail-e2e.py imap e2e-anna'"
# e2e.docx ist von Collabora gesperrt (WOPI): nur Anmeldung, kein Hochladen
check "Dateiablage unter Last (Anmeldung per SSO)" cloud_ext login e2e-anna admin
check "Speicher unter leichter Last (Dokument noch offen)" sh -c "ssh $ssh_opts root@$ip 'test -e /run/e2e-office-open' && ssh $ssh_opts root@$ip \"bash /root/e2e/full-checks.sh memory 'unter Last'\""
check "Office-Sitzung beendet ohne Fehler" sut "timeout 300 sh -c 'while systemctl is-active -q e2e-office-hold.service; do sleep 5; done'; journalctl -q -u e2e-office-hold.service | tail -3; test \"\$(systemctl show -P Result e2e-office-hold.service)\" = success || ! systemctl status e2e-office-hold.service >/dev/null 2>&1"

echo "== Chat sendet über Stalwart (Benachrichtigung über ungelesene Nachrichten)"
check "Mail von Synapse im Test-SMTP, DKIM-Signatur gültig" fe dkim Chat "$s_chat" 1200

echo "== Firewall"
check "nmap von außen: TCP 25/443/465/993/3478/5349/7881, UDP 3478/7882 (80, 587 intern)" nmap_extern
check "Aus lan (intern): 80, 587, 443 offen" ports_ns lan 172.31.99.1 offen 80 587 443
check "exposure list --live: Caddy und Ports wie Soll" sut "havora exposure list --live >/tmp/exposure-live.txt 2>&1; grep -E 'ABWEICHUNG|Caddy|Regelsatz' /tmp/exposure-live.txt; ! grep -q ABWEICHUNG /tmp/exposure-live.txt && grep -q 'Namen in Caddy wie Soll' /tmp/exposure-live.txt"
check "SSH aus lan erreichbar" mc ssh-lan
check "Samba aus lan erreichbar, von außen nicht" mc samba-netze "$ip"
check "forward-Policy drop: Container auf 0.0.0.0 von außen nicht erreichbar" mc forward-drop

echo "== CrowdSec"
check "Engine, Bouncer, sync, Import-Timer aktiv" cs dienste
check "Keine Sperre für die normalen Nutzer (192.0.2.7) nach allen Prüfungen" sut "! cscli decisions list -o raw | grep -q '192.0.2.7'"
check "Fehlanmeldungen an Authelia (192.0.2.7) → Sperrseite von CrowdSec, 192.0.2.8 und intern frei" mc bruteforce-authelia
mc entsperren 192.0.2.7 >/dev/null 2>&1
check "CrowdSec-Status grün" cs status

echo "== Reservierte Namen havora-* (Platzhalter, Filter, Überwachung)"
check "Firmenadressbuch-Abgleich (legt bzw. verschiebt havora-adressbuch)" sut "systemctl start havora-mail-addressbook.service"
check "Dienstkonten havora-authelia, havora-ldap-*, havora-adressbuch in OU Havora-System, ACEs mitgezogen" id_e2e system-ou havora-adressbuch
check "Platzhalter havora-admin: deaktiviert in Havora-System, samba-tool doppelt abgewiesen, Löschschutz über LDAP" id_e2e reserved-placeholder havora-admin
check "Platzhalter havora, havora-sso-issuer und havora-smtp-chat" sh -c "ssh $ssh_opts root@$ip 'cd /; for n in havora havora-sso-issuer havora-smtp-chat; do python3 /root/identity-e2e.py reserved-placeholder \$n || exit 1; done'"
check "SAMADCON (lan): havora-* abgewiesen, Platzhalter und Havora-System nicht änderbar" mc e2e lan 172.31.99.7 samadcon-reserved
check "Fremde Konten havora-e2e und e2e-havx (Mail havora-x@): Authelia ohne sie, Status CRIT" id_e2e reserved-conflict
check "Stalwart kennt havora-x@ nicht (ldap_user_filter), e2e-anna@ schon" fc reserved-mail "$domain"
check "Aufräumen: Status wieder OK" id_e2e reserved-cleanup

echo "== Status"
sut "havora-chat sync >/dev/null 2>&1"
check "Status ohne WARN/CRIT (außer Wiederherstellung)" status_ok
check "Idempotenz nach den Prüfungen" idempotent

echo "== Neustart, Entsperren über Tang"
t0=$(date +%s)
sut "systemctl reboot" 2>/dev/null
check "Testserver wieder erreichbar" wait_sut
echo "MESSUNG Neustart bis SSH: $(($(date +%s) - t0)) s" >>"$out-messung.txt"
check "rpool/hv entsperrt (Tang)" sut "timeout 120 sh -c 'until test \$(zfs get -H -o value keystatus rpool/hv) = available; do sleep 3; done'"
check "Alle Container healthy (≤ 15 min)" reboot_healthy "$t0"
testnetz_neu
sut "havora-chat sync >/dev/null 2>&1"
check "Status nach Neustart ohne WARN/CRIT (außer Wiederherstellung)" sh -c "for i in \$(seq 18); do ssh $ssh_opts root@$ip \"bash /root/e2e/full-checks.sh status 'Havora Wiederherstellung'\" >/dev/null 2>&1 && exit 0; sleep 10; done; ssh $ssh_opts root@$ip \"bash /root/e2e/full-checks.sh status 'Havora Wiederherstellung'\""
check "apply -n nach Neustart leer" idempotent
check "Anmeldung mit TOTP über Caddy" mc e2e extern 192.0.2.8 login
check "Mail nach Neustart: Zustellung und IMAP" sh -c "ssh $ssh_opts root@$ip 'cd /; MAIL_ADDR=127.0.0.1 python3 /root/mail-e2e.py submission e2e-bert e2e-anna && MAIL_ADDR=127.0.0.1 python3 /root/mail-e2e.py imap e2e-anna'"
check "Passwortsafe: SSO nach Neustart" vault_ext sso-again e2e-bert
check "Dateiablage: SSO und Office nach Neustart" sh -c "ssh $ssh_opts root@$ip 'cd /; ip netns exec extern env CLOUD_ADDR=192.0.2.1 python3 /root/cloud-e2e.py login e2e-bert user && ip netns exec extern env CLOUD_ADDR=192.0.2.1 python3 /root/cloud-e2e.py office e2e-bert'"
check "Chat: Anmeldung und Nachricht nach Neustart" sh -c "ssh $ssh_opts root@$ip 'cd /; rm -f /root/chat-e2e.json; ip netns exec extern env CHAT_ADDR=192.0.2.1 python3 /root/chat-e2e.py login e2e-anna && ip netns exec extern env CHAT_ADDR=192.0.2.1 python3 /root/chat-e2e.py chat e2e-carl'"
check "TURN nach Neustart: Allocate über TLS 443" turn_ext allocate tls443 --peer 192.0.2.8
s=$(now)
check "Passwortsafe nach Neustart über Stalwart, DKIM" sh -c "ssh $ssh_opts root@$ip \"VAULT_ADDR=127.0.0.1 python3 /root/send-e2e.py vault 'Passwortsafe <noreply@$domain>' pruefung@extern.example\" && ssh $ssh_opts root@$ip 'python3 /root/e2e/full-e2e.py dkim Passwortsafe $s'"
check "ARC-Grenzen nach Neustart (zfs_arc_min/max, c_min/c_max)" fc arc "'nach Neustart'"
check "Speicher nach Neustart und Anmeldung" memory "nach Neustart"

if [ "$keep" != --keep ]; then
	sut "cat /root/speicher.tsv" >"$out-speicher.tsv" 2>/dev/null
	qm stop "$vmid" >/dev/null 2>&1
	qm destroy "$vmid" --purge >/dev/null
	echo "== VM $vmid gelöscht"
else
	sut "cat /root/speicher.tsv" >"$out-speicher.tsv" 2>/dev/null
fi
echo "== Messwerte"
sed 's/^/       /' "$out-messung.txt"
if [ -s "$out-speicher.tsv" ]; then
	echo "== Speicher je Dienst in MiB (MemoryCurrent; Tabelle $out-speicher.tsv)"
	python3 - "$out-speicher.tsv" <<'PY'
import csv, sys
rows = list(csv.DictReader(open(sys.argv[1]), delimiter="\t"))
phases = list(dict.fromkeys(r["phase"] for r in rows))
keys = list(dict.fromkeys((r["nutzer"], r["unit"]) for r in rows))
val = {(r["phase"], r["nutzer"], r["unit"]): r for r in rows}
print("       " + "Dienst".ljust(46) + "".join(p.rjust(16) for p in phases) + "  Spitze  Grenze")
for n, u in keys:
    cells = [val.get((p, n, u), {}).get("current_mib", "") for p in phases]
    last = next((val[(p, n, u)] for p in reversed(phases) if (p, n, u) in val), {})
    print("       " + f"{n}/{u}"[:46].ljust(46) + "".join(c.rjust(16) for c in cells)
          + f"  {last.get('peak_mib', '-'):>6}  {last.get('max_mib', '-'):>6}")
PY
fi
echo "== Ergebnis: $failed Fehler"
[ "$failed" -eq 0 ]
