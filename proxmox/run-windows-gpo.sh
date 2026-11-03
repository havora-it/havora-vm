#!/bin/sh
# Befehle für die Gegenseite werden bewusst lokal zusammengesetzt
# shellcheck disable=SC2016,SC2029,SC2086
# Windows-Client im AD eines laufenden Havora-Testservers (als root auf dem
# Proxmox): Windows-11-VM mit windows-vm.sh (DNS = Testserver), Beitritt,
# gpupdate, verwaltete GPOs von havora-identity („Havora Root-CA“ von
# havora-pki, „Havora Zeit“), Root im Speicher „Vertrauenswürdige
# Stammzertifizierungsstellen“, HTTPS ohne Warnung, ADMX-Vorlagen im Central
# Store, neue Root ersetzt die alte auf dem Client. Danach Windows-VM
# löschen (--keep: behalten). Der Testserver bleibt, wie er ist.
#
# Voraussetzung: Testserver mit havora-identity >= 0.28.0 und havora-pki
# >= 0.4.0 eingerichtet (z. B. freehold-pki tests/vm/run-e2e.sh --keep),
# erreichbar per SSH als root, access.internal_networks enthält das Netz
# der Windows-VM.
#
# Aufruf: run-windows-gpo.sh <server-ip> [--keep]
#   VMID (Vorgabe 9277), IP (10.91.0.177/24), GATEWAY (10.91.0.1), WIN_ISO
#   REUSE=1: vorhandene, fertig installierte Windows-VM weiterverwenden
#   SITE: HTTPS-Adresse für die Prüfung der Root (Vorgabe vault.<domain>)
set -u
server=$1
keep=${2:-}
vmid=${VMID:-9277}
cidr=${IP:-10.91.0.177/24}
gateway=${GATEWAY:-10.91.0.1}
here=$(cd "$(dirname "$0")" && pwd)
ps="$here/windows/ps.sh"
failed=0
out=/tmp/e2e-win-$vmid
ssh_opts="-o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5"
sut() { timeout 900 ssh $ssh_opts "root@$server" "cd /; $*"; }
win() { "$ps" "$vmid" "$@"; }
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
}
wait_agent() {
	sleep 20
	for _ in $(seq 120); do
		qm guest cmd "$vmid" ping >/dev/null 2>&1 && win 'exit 0' >/dev/null 2>&1 && return 0
		sleep 5
	done
	return 1
}

realm=$(sut "python3 -c 'import json; print(json.load(open(\"/etc/havora/identity-gpo.json\"))[\"realm\"])'")
domain=${realm#ad.}
netbios=$(sut "sed -n 's/^domain = //p' /srv/hv/identity/etc/havora-gpo.auth")
site=${SITE:-vault.$domain}
thumb=$(sut "openssl x509 -in /etc/havora/pki/root.pem -outform DER | sha1sum | cut -d' ' -f1 | tr a-f A-F")
echo "== Testserver $server: Realm $realm ($netbios), Root $thumb"

echo "== Server: verwaltete GPOs und ADMX-Vorlagen"
check "Abgleich der GPOs (Havora Root-CA, Havora Zeit), Status grün" sut "systemctl start havora-identity-gpo.service && /usr/share/havora/modules/identity/scripts/gpo status | tee /dev/stderr | grep -q '^0 .*Havora Root-CA' && /usr/share/havora/modules/identity/scripts/gpo status | grep -q 'Havora Zeit'"
check "ADMX-Vorlagen von download.microsoft.com im Central Store (Status grün)" sut "systemctl start havora-identity-admx.service; /usr/share/havora/modules/identity/scripts/admx status | tee /dev/stderr | grep -q '^0 '"
check "Central Store: Windows.admx, de-DE und en-US" sut "d=/srv/hv/identity/lib/sysvol/$realm/Policies/PolicyDefinitions; test -f \$d/Windows.admx && test -f \$d/de-DE/Windows.adml && test -f \$d/en-US/Windows.adml && echo OK \$(ls \$d/*.admx | wc -l) ADMX"
check "ADMX: zweiter Lauf lädt nichts" sut "/usr/share/havora/modules/identity/scripts/admx sync | grep -q 'schon im Central Store'"

echo "== Windows-VM $vmid"
if [ -n "${REUSE:-}" ] && qm status "$vmid" >/dev/null 2>&1; then
	echo "       vorhandene VM $vmid (REUSE)"
else
	qm stop "$vmid" >/dev/null 2>&1; qm destroy "$vmid" --purge >/dev/null 2>&1
	check "Unbeaufsichtigte Installation (windows-vm.sh)" sh "$here/windows-vm.sh" "$vmid" "$cidr" "$gateway" "$server" havora-win-e2e
fi
win '[Environment]::OSVersion.VersionString; (Get-CimInstance Win32_OperatingSystem).Caption' 2>/dev/null | sed 's/^/       Stand: /'
check "DNS: SRV des DC über den Testserver" win "Resolve-DnsName -Type SRV _ldap._tcp.dc._msdcs.$realm -ErrorAction Stop | Out-String"

echo "== Domänenbeitritt"
pw_join() { sut "cat /var/lib/havora/secrets/samba_admin" | win "\$pw = [Console]::In.ReadLine(); \$c = New-Object PSCredential('$netbios\\Administrator', (ConvertTo-SecureString \$pw -AsPlainText -Force)); Add-Computer -DomainName '$realm' -Credential \$c -Force -ErrorAction Stop; 'OK beigetreten'" 600; }
check "Add-Computer $realm" pw_join
win 'Restart-Computer -Force' >/dev/null 2>&1
check "Neustart, Gastagent wieder da" wait_agent
check "Mitglied der Domäne" win "if ((Get-CimInstance Win32_ComputerSystem).Domain -ne '$realm') { exit 1 }; 'OK ' + (Get-CimInstance Win32_ComputerSystem).Domain"

echo "== Gruppenrichtlinien"
check "gpupdate /force" win 'gpupdate /target:computer /force; if ($LASTEXITCODE -ne 0) { exit 1 }' 600
check "Root $thumb in den vertrauenswürdigen Stammzertifizierungsstellen (Computer)" win "\$c = Get-ChildItem Cert:\\LocalMachine\\Root | Where-Object Thumbprint -eq '$thumb'; if (-not \$c) { exit 1 }; 'OK ' + \$c.Subject; certutil -store -grouppolicy Root $thumb | Select-Object -First 4"
check "gpresult: Havora Root-CA und Havora Zeit angewendet" win "\$r = gpresult /scope computer /r | Out-String; \$r; if (\$r -notmatch 'Havora Root-CA' -or \$r -notmatch 'Havora Zeit') { exit 1 }"
check "Havora Zeit: NtpServer dc.$realm,0x1, Type AllSync" win "\$p = Get-ItemProperty HKLM:\\SOFTWARE\\Policies\\Microsoft\\W32Time\\Parameters; if (\$p.NtpServer -ne 'dc.$realm,0x1' -or \$p.Type -ne 'AllSync') { \$p; exit 1 }; 'OK ' + \$p.NtpServer"
win 'Restart-Service w32time; Start-Sleep 5; w32tm /resync /nowait | Out-Null; Start-Sleep 10; w32tm /query /source' 2>/dev/null | sed 's/^/       Zeitquelle: /'
check "HTTPS https://$site ohne Zertifikatsfehler (Windows-Speicher)" win "\$r = Invoke-WebRequest -UseBasicParsing -TimeoutSec 30 -MaximumRedirection 0 -ErrorAction SilentlyContinue https://$site/; if (-not \$r) { try { Invoke-WebRequest -UseBasicParsing -TimeoutSec 30 https://$site/ | Out-Null } catch { \$_.Exception.Message; exit 1 } }; 'OK ' + \$r.StatusCode"
check "Central Store sichtbar: \\\\$realm\\SYSVOL\\$realm\\Policies\\PolicyDefinitions" win "\$d = '\\\\$realm\\SYSVOL\\$realm\\Policies\\PolicyDefinitions'; \$n = (Get-ChildItem \$d -Filter *.admx).Count; if (\$n -lt 200 -or -not (Test-Path \"\$d\\de-DE\\Windows.adml\")) { \$n; exit 1 }; 'OK ' + \$n + ' ADMX, ' + ((Get-ChildItem \$d -Directory).Name -join ', ')"

echo "== Neue Root ersetzt die alte (GPO-Inhalt vollständig ersetzt)"
rotate() {
	sut "cp /etc/havora/gpo.d/pki-root.json /root/e2e-pki-root.json && openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout /dev/null -subj '/CN=Havora E2E Ersatz-Root' -days 2 -outform DER -out /root/e2e-ersatz.der 2>/dev/null && python3 -c '
import hashlib, json, sys
der = open(\"/root/e2e-ersatz.der\", \"rb\").read()
d = json.load(open(\"/root/e2e-pki-root.json\"))
t = hashlib.sha1(der).hexdigest().upper()
blob = (0x20).to_bytes(4, \"little\") + (1).to_bytes(4, \"little\") + len(der).to_bytes(4, \"little\") + der
d[\"policies\"] = [dict(d[\"policies\"][0], keyname=\"Software\\\\Policies\\\\Microsoft\\\\SystemCertificates\\\\Root\\\\Certificates\\\\\" + t, data=list(blob))]
json.dump(d, open(\"/etc/havora/gpo.d/pki-root.json\", \"w\"))
print(t)' >/root/e2e-ersatz.thumb && systemctl start havora-identity-gpo.service && /usr/share/havora/modules/identity/scripts/gpo status | grep -q '^0 '"
}
check "Server: Ersatz-Root in die Definition, Abgleich" rotate
new=$(sut "cat /root/e2e-ersatz.thumb")
check "Client: gpupdate, neue Root da, alte $thumb weg" win "gpupdate /target:computer /force | Out-Null; \$t = (Get-ChildItem Cert:\\LocalMachine\\Root).Thumbprint; if (\$t -notcontains '$new' -or \$t -contains '$thumb') { exit 1 }; 'OK $new statt $thumb'" 600
check "Server: havora-pki trust stellt die echte Root wieder her" sut "rm -f /root/e2e-ersatz.* && havora-pki trust && cmp /etc/havora/gpo.d/pki-root.json /root/e2e-pki-root.json && systemctl start havora-identity-gpo.service"
check "Client: echte Root wieder da, Ersatz weg" win "gpupdate /target:computer /force | Out-Null; \$t = (Get-ChildItem Cert:\\LocalMachine\\Root).Thumbprint; if (\$t -notcontains '$thumb' -or \$t -contains '$new') { exit 1 }; 'OK $thumb'" 600

if [ "$keep" != --keep ]; then
	sut "samba-tool computer delete havora-win-e2e" >/dev/null 2>&1
	qm stop "$vmid" >/dev/null 2>&1
	qm destroy "$vmid" --purge >/dev/null 2>&1
	rm -f "/root/windows-$vmid.passwort"
	echo "== Windows-VM $vmid gelöscht"
fi
echo "== Ergebnis: $failed Fehler"
[ "$failed" -eq 0 ]
