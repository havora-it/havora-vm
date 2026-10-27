# freehold-vm

VM-Images, Provisioning, E2E-Szenarien
## Übergangsweg: Proxmox der Sandbox (`proxmox/`)

Bis der Forgejo-Runner mit KVM und die Infra-VM (`planung/test-strategie.md`) stehen, laufen Szenarien auf dem Proxmox der Sandbox. Jeder Lauf beginnt mit einer frischen VM aus der Vorlage und löscht sie am Ende.

| Skript | Wo | Zweck |
|---|---|---|
| `base.sh [vmid]` | Proxmox-Host | Vorlage 9200: Debian-13-Cloud-Image, aktualisiert, ZFS aus Debian (contrib, DKMS; nur Test, im Produkt `bashclub-zfs-kernel`). Einmalig, ~6 min |
| `infra-registry.sh` | Infra-VM (`spike-client`) | Test-Registry `registry:2` mit selbst signiertem Zertifikat auf 443 |
| `infra-push-samba.sh <Containerfile>` | Infra-VM | baut `havora-samba` aus `freehold-images` und legt es in die Test-Registry |
| `bashclub-os-sut.sh <vmid> <ip> <mac>` | Proxmox-Host | Testserver mit **bashclub OS** statt Vorlage: unbeaufsichtigte Installation aus der aktuellen testing-ISO (Root auf ZFS in `rpool`, ZBM, Boot Environments, `bashclub-updates`), ~5 min; von `run-s1.sh` mit `BASE=bashclub-os` |
| `sut-prepare.sh` | Testserver | Ersatz für den Installer: Pool `rpool` auf der zweiten Platte (bei bashclub OS schon vorhanden, dann nur `rpool/hv`), `rpool/hv` verschlüsselt mit `key.jwe` (Clevis/Tang), `rpool/hv/havora` unter `/var/lib/havora`; Test-Registry in `/etc/hosts` und als `insecure` |
| `run-s1.sh <eingabe> [--keep]` | Proxmox-Host | Szenario S1 und Teile von S10 |

`<eingabe>` enthält die Pakete (`havora-core`, `-host`, `-firewall`, `-identity`, `-crowdsec`), `s1/havora.yaml`, `s1/secrets.yaml` (nur Platzhalter), `s1/crowdsec-checks.sh`, `sut-prepare.sh`, `tools/mssntp.py` und aus `freehold-crowdsec/upstream` `apt-source.sh` (als `crowdsec-apt-source.sh`) und `crowdsec-packagecloud.asc`. Eine andere Test-VM wählen `VMID`, `IP`, `MAC` und (mit `BASE=bashclub-os`) `PORT`, z. B. `VMID=9240 IP=10.91.0.140 MAC=52:54:00:91:01:40 PORT=8098`, damit zwei Läufe parallel laufen können. Prüfungen von `run-s1.sh`:

- **S1:** `validate`, `apply` (Exit-Code 0), Idempotenz (`apply -n` leer), Checkmk-Status ohne WARN/CRIT; Neustart mit Entsperren über Tang, DC healthy, Status grün, `apply -n` leer; Gegenprobe ohne Tang (Pool bleibt zu, kein Dienste-Manager, Status meldet gesperrte Daten), nach Tang-Start Entsperren ≤ 60 s und DC wieder healthy.
- **CrowdSec (ADR 0023):** Engine, Bouncer, sync und Import-Timer aktiv; LAPI und Metriken nur auf `127.0.0.1`, von `infra` nicht erreichbar; CAPI aus; Tabellen `ip crowdsec`/`ip6 crowdsec6` neben `inet host`; genau ein Bouncer; Spamhaus DROP v4/v6 importiert und im nft-Set; erneuter Import ohne doppelte Decisions (Messung zum Vergleich ohne Generationswechsel); Testliste ohne reservierte Netze, WireGuard-Peer, internes Netz und `crowdsec.allowlist`; Allowlist weist `cscli decisions add` ab; `reload havora-firewall` lässt die Sets stehen; Fehlanmeldungen von `infra` (internes Netz) sperren nicht; SSH-Bruteforce aus einem Netz-Namespace auf dem Testserver (192.0.2.7, TEST-NET-1, für die Dauer der Prüfung in `internal_v4`) führt zur Sperre, Ping von dort wird verworfen, von 192.0.2.200 (`crowdsec.allowlist`) nicht; Checkmk-Status grün mit Namensnennung; nach dem Neustart Decisions erhalten; ohne Daten läuft CrowdSec nicht, nach dem Entsperren schon. Messwerte stehen am Ende des Laufs.
- **S10 (Teile):** DNS-SRV und Weiterleitung über unbound, LDAPS-Bind, SMB2 abgewiesen, signiertes NTP (MS-SNTP) vom Client.

Mit `BASE=bashclub-os` zusätzlich: `/etc/bashclub/updates.conf` aus der Antwortdatei geschrieben und übernommen, keine eigene Neustart-Mechanik von havora, der erste Neustart nach der Installation ist ein bestätigter Probe-Boot.

**Test-Registry und Image-Namen:** Der Testserver löst `registry.havora-it.de` per `/etc/hosts` zur Infra-VM auf (`sut-prepare.sh`) und zieht `registry.havora-it.de/havora-samba:<reihe>`. Nach einer Umbenennung des Images (zuletzt `freehold-samba` → `havora-samba`, 2026-10-27) einmal `infra-push-samba.sh` mit dem Containerfile aus `freehold-images/samba/` auf der Infra-VM laufen lassen; das Zertifikat der Test-Registry muss nicht zum Namen passen (`insecure`).

Abweichungen vom Produktweg, bis Installer, apt-Repo und Registry stehen: Root nicht auf ZFS (ohne `BASE=bashclub-os`), Pakete als Dateien statt aus dem apt-Repo, Test-Registry statt `registry.havora-it.de`.
