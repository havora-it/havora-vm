# freehold-vm

VM-Images, Provisioning, E2E-Szenarien
## Übergangsweg: Proxmox der Sandbox (`proxmox/`)

Bis der Forgejo-Runner mit KVM und die Infra-VM (`planung/test-strategie.md`) stehen, laufen Szenarien auf dem Proxmox der Sandbox. Jeder Lauf beginnt mit einer frischen VM aus der Vorlage und löscht sie am Ende.

| Skript | Wo | Zweck |
|---|---|---|
| `base.sh [vmid]` | Proxmox-Host | Vorlage 9200: Debian-13-Cloud-Image, aktualisiert, ZFS aus Debian (contrib, DKMS; nur Test, im Produkt `bashclub-zfs-kernel`). Einmalig, ~6 min |
| `infra-registry.sh` | Infra-VM (`spike-client`) | Test-Registry `registry:2` mit selbst signiertem Zertifikat auf 443 und täglichem Aufräumen (`registry-clean.py`, siehe unten) |
| `infra-push-samba.sh <Containerfile>` | Infra-VM | baut `havora-identity/samba` aus `freehold-images` und legt es in die Test-Registry (nur nötig, wenn die CI von `freehold-images` es nicht schon dort hat) |
| `bashclub-os-sut.sh <vmid> <ip> <mac>` | Proxmox-Host | Testserver mit **bashclub OS** statt Vorlage: unbeaufsichtigte Installation aus der aktuellen testing-ISO (Root auf ZFS in `rpool`, ZBM, Boot Environments, `bashclub-updates`), ~5 min; von `run-s1.sh` mit `BASE=bashclub-os` |
| `sut-prepare.sh` | Testserver | Ersatz für den Installer: Pool `rpool` auf der zweiten Platte (bei bashclub OS schon vorhanden, dann nur `rpool/hv`), `rpool/hv` verschlüsselt mit `key.jwe` (Clevis/Tang), `rpool/hv/havora` unter `/var/lib/havora`; Test-Registry in `/etc/hosts` und als `insecure` |
| `run-s1.sh <eingabe> [--keep]` | Proxmox-Host | Szenario S1 und Teile von S10; mit `ALT=<verzeichnis>` zuerst der alte Stand (Umstieg) |
| `minimal/eingabe.sh <arbeitsbereich> <ziel>` | lokal (podman) | Eingabe für `run-minimal.sh`: baut havora-core/-host, -firewall, -crowdsec, -identity, -proxy wie die CI (`dpkg-buildpackage` in `debian:trixie`, je `REF_<REPO>`, Standard `origin/main`) und legt die Testdateien der Repos dazu |
| `run-minimal.sh <eingabe> [--keep]` | Proxmox-Host | Szenario **Minimal-Ausstattung**: alle Basismodule zusammen auf bashclub OS (Standard VM 9280, 10.91.0.180) |
| `smtp-ldap/eingabe.sh <arbeitsbereich> <ziel>`, `run-smtp-ldap.sh <eingabe> [--keep]` | lokal bzw. Proxmox-Host | Szenario **SMTP, Lesekonten, DANE** (Minimal-Ausstattung mit vault und cloud, Standard VM 9289, 10.91.0.189): ohne havora-mail senden Authelia, Passwortsafe und Dateiablage direkt über `smtp` (Absender je Modul); die entfernten Felder `identity.authelia.smtp`, `vault.smtp`, `cloud.smtp` ergeben einen Fehler mit Verweis auf `smtp`; LDAP-Lesekonto `havora-ldap-e2e` des Testmoduls `oidctest` (lesen ja, schreiben nein, keine Anmeldung an Authelia, nach `module disable` deaktiviert, nach `enable` wieder aktiv, nach Neustart); DANE: Zertifikat gelöscht bzw. erneuert (Pebble mit 120 s Laufzeit) mit gleichem Schlüssel, Wechsel nur mit `havora-proxy rotate-key`; zuletzt mit havora-mail: alle drei senden über Stalwart (Konto `havora-smtp-<modul>`, App-Passwort nur von 127.0.0.1, fremder Absender abgewiesen), Stalwart über `smtp` als Smarthost zum Test-SMTP mit DKIM-Signatur der eigenen Domain |
| `image/build.sh <ausgabe> [<debs>]` | CI (Runner `bashclub-kvm`) bzw. Build-Host, im Container `debian:trixie` | **Havora-Cloud-Image** (ADR 0043): offizielles Debian-genericcloud-Image aus `image/debian.lock` (Build-Kennung, SHA512, Fingerabdruck des apt-Schlüssels) plus Havora-Schicht per `virt-customize` (`image/customize.sh`: Paketquellen, `havora-core`, `havora-host`, `qemu-guest-agent`, kein ZFS, leere machine-id, keine Host-Schlüssel); Ausgabe qcow2, raw, Manifest, SHA256SUMS. Workflow `.forgejo/workflows/image.yml` (Signatur und Pulp über havora-release, vorbereitet). Beispiel für den ersten Start: `image/cloud-init/user-data.example.yaml` |
| `run-hypervisor.sh <image.qcow2> [--keep]` | Proxmox-Host, unter `flock -n /run/havora-e2e-vm.lock` | Szenario **Hypervisor-Modus** (ADR 0043, Standard VM 9496, 10.91.0.196): VM aus dem Image mit NoCloud-Laufwerk, Datenplatte ext4 (scsi1) unter `/srv/hv`, Antwortdatei `hypervisor/havora.yaml` per `write_files`, erstes `havora apply` aus `runcmd`; Einhängepunkte, kein ZFS, validate, Idempotenz, Status, Snapshot-Hook (Attrappe `hypervisor/e2e-snapshot-hook.sh`, APT-Hook, Aufräumen), Proxmox-Client gegen die API des Hosts mit falschem Token (`hypervisor/pve-check.py`), Neustart, Start ohne Datenplatte; Ergebnis in `/root/hv-e2e-<VMID>/ergebnis.txt` |
| `recovery/eingabe.sh <arbeitsbereich> <ziel>`, `run-recovery.sh <eingabe> [--keep]` | lokal bzw. Proxmox-Host | Szenario **Wiederherstellung** (ADR 0025), zwei frische VMs aus der Vorlage (Standard Quelle 9283/10.91.0.183, Backupziel 9293/10.91.0.193): Quelle ohne Installer (`recovery/quelle-einrichten.sh`: `rpool/hv` mit `keyformat=passphrase`, Tang der Infra-VM und eigener `tangd`), dort `freehold-core/tests/vm/recovery.sh` und Neustart; Rettungssystem (Platte der Quelle an die zweite VM, nur ZFS und der Ausdruck, `recovery-rescue.sh`); echte Replikation mit bashclub-zsync aus apt.bashclub.org (`ZSYNC_APT`, Vorgabe testing) mit `rotate-key` und `key_change` block/rename/transfer (`recovery-zsync.sh`); Restore nach `freehold-docs/kunden/restore-aus-backup.md` mit `bashclub-zsync-restore` und von Hand, danach Neustart (`recovery-restore.sh`) |

`<eingabe>` enthält die Pakete (`havora-core`, `-host`, `-firewall`, `-identity`, `-crowdsec`), `s1/havora.yaml`, `s1/secrets.yaml` (nur Platzhalter), `s1/crowdsec-checks.sh`, `sut-prepare.sh`, `tools/mssntp.py` und aus `freehold-crowdsec` `upstream/apt-source.sh` (als `crowdsec-apt-source.sh`) und `share/keyrings/havora-thirdparty.asc`. `crowdsec` und der Bouncer kommen aus dem Spiegel von Spille IT (Kanal stable; `CROWDSEC_APT_URI=https://repo.bashclub.org/havora/thirdparty-testing` für testing, auch in die Antwortdatei übernommen). Mit `CROWDSEC_UPGRADE_FROM=previous` installiert der Lauf zuerst die Vorversion von `crowdsec` und prüft nach den CrowdSec-Prüfungen das Update per unattended-upgrades (Workflow „Spiegel“ in `freehold-crowdsec`). Eine andere Test-VM wählen `VMID`, `IP`, `MAC` und (mit `BASE=bashclub-os`) `PORT`, z. B. `VMID=9240 IP=10.91.0.140 MAC=52:54:00:91:01:40 PORT=8098`, damit zwei Läufe parallel laufen können. Prüfungen von `run-s1.sh`:

- **S1:** `validate`, `apply` (Exit-Code 0), Idempotenz (`apply -n` leer), Checkmk-Status ohne WARN/CRIT; Namensschema: einziger Container von `hv-identity` ist `havora-identity-samba`, `havora status` zeigt `identity samba` aktiv und healthy mit Image `havora-identity/samba:4.24`, `havora logs identity-samba` liefert Zeilen des Containers und des Dienste-Managers, `samba-tool` (Wrapper) antwortet; Neustart mit Entsperren über Tang, DC healthy, Status grün, `apply -n` leer; Gegenprobe ohne Tang (Tang stumm: der Testserver verwirft die Pakete, wie bei einem Ausfall hinter WireGuard; Pool bleibt zu, kein Dienste-Manager, Status meldet gesperrte Daten), nach Tang-Start Entsperren ≤ 60 s und DC wieder healthy.
- **CrowdSec (ADR 0023):** Engine, Bouncer, sync und Import-Timer aktiv; LAPI und Metriken nur auf `127.0.0.1`, von `infra` nicht erreichbar; CAPI aus; Tabellen `ip crowdsec`/`ip6 crowdsec6` neben `inet host`; genau ein Bouncer; Spamhaus DROP v4/v6 importiert und im nft-Set; erneuter Import ohne doppelte Decisions (Messung zum Vergleich ohne Generationswechsel); Testliste ohne reservierte Netze, WireGuard-Peer, internes Netz und `crowdsec.allowlist`; Allowlist weist `cscli decisions add` ab; `reload havora-firewall` lässt die Sets stehen; Fehlanmeldungen von `infra` (internes Netz) sperren nicht; SSH-Bruteforce aus einem Netz-Namespace auf dem Testserver (192.0.2.7, TEST-NET-1, für die Dauer der Prüfung in `internal_v4`) führt zur Sperre, Ping von dort wird verworfen, von 192.0.2.200 (`crowdsec.allowlist`) nicht; Checkmk-Status grün mit Namensnennung; `apt policy` zeigt den Spiegel; mit `CROWDSEC_UPGRADE_FROM=previous`: Status meldet das Update, unattended-upgrades installiert es, danach Dienste, Decisions, nft-Set, ein Bouncer, Tabellen, Allowlist, Sperre per SSH-Bruteforce und `apply -n` wie zuvor; DNS-Mitschnitt ab der Installation ohne Anfrage an `api.crowdsec.net` (Hub-Zugriffe als Messwert); nach dem Neustart Decisions erhalten; ohne Daten läuft CrowdSec nicht, nach dem Entsperren schon. Messwerte stehen am Ende des Laufs.
- **Umstieg (`ALT=<verzeichnis>`):** Das Verzeichnis enthält die Pakete des alten Stands (z. B. `main` vom Vortag). Erst diese installieren, `apply`, DC `samba-dc` healthy, AD-Nutzer `e2e-umstieg` anlegen und seine `objectGUID` merken. Dann die Pakete aus `<eingabe>`: Vor `apply` läuft der alte DC weiter und der Wrapper findet ihn, `apply -n` zeigt das Entfernen von `samba-dc.container` und das neue `havora-identity-samba.container`. Nach `apply` keine alten Quadlets und Units mehr, genau ein Container, der Nutzer mit derselben `objectGUID`. Direkt nach dem Paket-Update und noch vor `apply` (`s1/update-checks.sh`, freehold-core#190): Jede vorher aktive Unit (System und Dienste-Manager `hv-*`) läuft wieder, sofern ihre Unit-Datei nicht entfallen ist, kein Dienst ist dabei neu gestartet (Startzeitpunkt und MainPID wie vorher, System und Dienste-Manager `hv-*`, freehold-core#231; Ausnahmen über `UPDATE_NEUSTART_ERLAUBT`), `systemctl --failed` ist leer, `havora-container-dns` beantwortet einen Namen des Servers mit 169.254.1.3, und kein Container ist `unhealthy`. Danach läuft S1 wie sonst weiter.
- **S10 (Teile):** DNS-SRV und Weiterleitung über unbound, LDAPS-Bind, SMB2 abgewiesen, signiertes NTP (MS-SNTP) vom Client.

Mit `BASE=bashclub-os` zusätzlich: `/etc/bashclub/updates.conf` aus der Antwortdatei geschrieben und übernommen, keine eigene Neustart-Mechanik von havora, der erste Neustart nach der Installation ist ein bestätigter Probe-Boot (geprüft erst, wenn `bashclub-be-confirm.service` fertig ist: SSH ist vor `multi-user.target` erreichbar), und auch die Gegenprobe ohne Tang ist ein bestätigter Probe-Boot: Die VM hat einen Watchdog (i6300esb), das Entsperren darf den Start nicht über das Probe-Fenster (ab 120 s) aufhalten.

**Test-Registry und Image-Namen:** Der Testserver löst `registry.havora-it.de` per `/etc/hosts` zur Infra-VM auf (`sut-prepare.sh`) und zieht `registry.havora-it.de/havora-identity/samba:<reihe>` (Schema `havora-<dienst>/<komponente>`, seit 2026-10-29; vorher `havora-samba`, das für Umstiegstests mit altem Stand weiter in der Registry liegt). Die Images kommen aus der CI von `freehold-images` (signiert mit Wegwerf-Testschlüsseln, der Testserver erzwingt keine Signatur); fehlt eins, `infra-push-samba.sh` mit dem Containerfile aus `freehold-images/samba/` auf der Infra-VM. Das Zertifikat der Test-Registry muss nicht zum Namen passen (`insecure`).

**Aufräumen der Test-Registry:** `registry:2` löscht nie etwas; jeder Push lässt alte Stände und Signaturen liegen (November 2026: 18 GB, Platte voll). `infra-registry.sh` installiert `registry-clean.py` als `/usr/local/sbin/e2e-registry-clean` mit Timer `e2e-registry-clean.timer` (täglich 02:15 UTC, vor dem Nachtlauf von `freehold-images`). Je Repo bleiben die neuesten 3 Stände (Digest mit allen Tags), jeder Stand mit einem Tag jünger als 7 Tage, Pins aus `/etc/e2e-registry/keep.txt` bzw. `--images-yaml`, dazu deren Plattform-Manifeste und cosign-Signaturen; Manifeste ohne Tag bleiben 24 h. Repos `*-e2e` (Testrepos der Agenten) fallen ohne Push seit 7 Tagen ganz weg. Gegen laufende Pushes: Sperre, kein Lauf bei Schreibzugriffen in den letzten 15 min (Journal), und während des Löschens und der Garbage Collection läuft die Registry nur lesend (eigener Container `e2e-registry-ro`, Pushes bekommen 405, Ziehen geht weiter). `garbage-collect` läuft ohne `--delete-untagged`, weil registry 2.8 damit die Plattform-Manifeste von Multi-Arch-Images löscht; das Auswählen übernimmt das Skript. Probelauf: `e2e-registry-clean --dry-run`; von Hand mit dem aktuellen Stand z. B. `e2e-registry-clean --images-yaml images.yaml --grace-hours 0 --drop-now`.

Abweichungen vom Produktweg, bis Installer, apt-Repo und Registry stehen: Root nicht auf ZFS (ohne `BASE=bashclub-os`), Pakete als Dateien statt aus dem apt-Repo, Test-Registry statt `registry.havora-it.de`.

## Szenario Minimal-Ausstattung (`run-minimal.sh`)

Prüft das Zusammenspiel von havora-core, -host, -firewall, -crowdsec (Engine aus dem Spiegel, Kanal `CROWDSEC_APT_URI`, Vorgabe testing), -identity und -proxy auf einer frischen VM mit bashclub OS. Testnetz auf dem Server: Pebble als ACME-CA, Knot für DNS-01 per RFC 2136 (aus `freehold-proxy/tests/vm/checks.sh`), Test-SMTP auf wg0, Test-Modul `oidctest` (OIDC-Client aus `freehold-identity/tests/vm`). Zwei Netz-Namespaces: `extern` (192.0.2.0/24, 2001:db8:e2e::/64) spielt das Internet, `lan` (172.31.99.0/24) ein Netz aus `access.internal_networks`.

- **Installation:** `validate`, `apply`, zweiter Lauf ändert nichts, Samba, Authelia, SAMADCON und Caddy healthy, Wildcard von der ACME-CA.
- **Anmeldung über Caddy** (alle Anfragen per HTTPS über Port 443, von außen): Anmeldeseite mit HSTS ohne Server-Kennung, OIDC-Discovery (issuer, Endpunkte, JWKS), AD-Nutzer mit Code per Mail und TOTP, OIDC-Code-Flow mit PKCE.
- **Verwaltung `admin.<domain>`:** von außen 403 (auch mit 2FA), aus `lan` Weiterleitung zur Anmeldung, SAMADCON nur für Domain Admins mit 2FA, von der Infra-VM 302.
- **SAMADCON hinter Authelia** (ab 0.6.26): aus `lan` über Caddy Anmeldung mit Passwort + TOTP, dann AD-Konto; ein vom Browser gefälschter `Remote-User` wird verworfen (`idp_user` = angemeldeter Nutzer), Nicht-Admin an der API 403, Nutzer anlegen und Passwort zurücksetzen (neues gilt, altes nicht), Audit-Eintrag mit `idp_user`, Abmelden (401), Port 9443 aus `lan` zu; direkt auf 127.0.0.1:9443 ohne `Remote-User` abgewiesen. Notfallweg `identity.samadcon.require_sso: false`: Anmeldung direkt möglich, danach wieder abgewiesen. Nach dem Neustart erneut.
- **Firewall:** nmap aus `extern` (IPv4/IPv6 alle TCP-Ports, UDP-Auswahl): offen nur 80 und 443; SSH aus `lan`; Samba-Ports von der Infra-VM; ein rootful Container auf `0.0.0.0` ist lokal erreichbar, von außen nicht (forward-Policy drop).
- **CrowdSec:** Zugriffe von Caddy und sshd werden zerlegt; Fehlanmeldungen an Authelia (über Caddy) von 192.0.2.7 führen zur Sperre, der nftables-Bouncer verwirft danach die Pakete, 192.0.2.8 bleibt erreichbar.
- **Status:** `havora status`, `--checkmk`, `--json` und der Checkmk-Agent ohne WARN/CRIT, außer „Havora Backup“: Der Testserver repliziert nicht, das ist CRIT (Entscheidung 7d, havora-core >= 0.90.0) und wird mit dem genauen Text in Tabelle, `--checkmk` und `--json` geprüft.
- **Neustart:** Entsperren über Tang (Infra-VM 9103), alle Container healthy, Status grün, `apply -n` leer, Anmeldung mit TOTP, Discovery, admin intern.
- **Optional Let's Encrypt Staging über deSEC** (`<eingabe>/desec.env` mit `DESEC_DOMAIN`, `DESEC_ZONE`, `DESEC_TOKEN`; nur der eingeschränkte Server-Token nach ADR 0016, nie ins Repo): Domain umstellen (Realm des DC bleibt), Wildcard mit Aussteller „(STAGING)“, Konto und Zertifikat im Speicher von Caddy (Erneuerung), Token darf nur `_acme-challenge` schreiben. Die Datei liegt nur während der Prüfung auf dem Testserver.

```sh
sh proxmox/minimal/eingabe.sh ~/code/freehold-office /tmp/minimal-in   # lokal
scp -r /tmp/minimal-in proxmox/run-minimal.sh root@pvebuild:/root/minimal/
ssh root@pvebuild sh /root/minimal/run-minimal.sh /root/minimal/minimal-in
```


## Szenario Volllauf (`volllauf/`)

Regression aller Basismodule plus cloud, dms, meet und files aus havora-testing, so wie ein Kundenserver sie bekäme. Die Testdateien sind die des Gesamt-E2E, dazu `files-e2e.sh`, `exposure-e2e.sh` und `admin-e2e.py`.

- `MODE=fresh` installiert gleich den neuesten Stand.
- `MODE=upgrade` installiert erst die gepinnte Linie havora-core 0.109.0, hebt dann per `apt full-upgrade` an und erwartet apply-auto vom Timer.
- Danach in beiden Modi:
  - apply, `apply -n` leer, alles healthy;
  - Firewall, `exposure list --live`, Status, Container-DNS;
  - AD, TOTP, Mail;
  - Dateiserver mit LAN-Adresse 10.91.0.182 (ARP, DNS-Eintrag);
  - „Anwenden“ über havora-admin, zweites apply;
  - Neustart mit Tang und dieselben Prüfungen erneut;
  - zuletzt: kein Busfehler „Message recipient disconnected“ in apply bzw. apply-auto.
- Die Antwortdatei legt Neustarts nach Updates in ein Wartungsfenster im Jahr 2099. Ein neuer Kernel aus bashclub testing startet den Server also nicht mitten im Lauf neu.

Rahmen auf pvebuild:
- VM 9481 / 10.91.0.181, Storage `e2e` (`STORAGE`);
- `warte.sh` holt die gemeinsame Sperre `/run/havora-e2e-vm.lock` mit `flock -w`;
- `run.sh` startet nur bei RAM ≤ 80 % und Pool ≤ 80 %, bricht ab 90 % ab und löscht die VM immer. Nach Fehlern bleibt sie höchstens `KEEP_MIN` Minuten stehen (Freigabe: `touch <lauf>-freigabe`).

```sh
sh proxmox/volllauf/start.sh <arbeitsbereich> v1 fresh   # lokal: Eingabe bauen, auf pvebuild einreihen
sh proxmox/volllauf/hole.sh v1 /tmp                      # Ergebnis und Log holen
```

## Szenario Wiederherstellung (`run-recovery.sh`)

ADR 0025 auf zwei frischen VMs (Quelle und Backupziel), Tests aus `freehold-core/tests/vm` (siehe Tabelle oben). bashclub-zsync kommt aus `ZSYNC_APT` (Vorgabe `https://apt.bashclub.org/testing`). Das Log enthält die Testschlüssel der Wegwerf-VMs.

```sh
REF_CORE=origin/main sh proxmox/recovery/eingabe.sh ~/code/freehold-office /tmp/recovery-in   # lokal
scp -r /tmp/recovery-in proxmox/run-recovery.sh root@pvebuild:/root/recovery/
ssh root@pvebuild sh /root/recovery/run-recovery.sh /root/recovery/recovery-in
```

Lauf 2026-10-31 (havora-core 0.13.3, bashclub-zsync 1.0.19+git212.4d90a08): 167 OK, 0 Fehler, ~15 min.

## Zielgruppe und bestimmungsgemäße Verwendung

Havora Workspace ist eine Software für Unternehmen, Selbstständige und Organisationen (Unternehmer im Sinne von § 14 BGB). Sie ist dafür bestimmt, von fachkundigem Personal oder einem IT-Dienstleister auf einem eigenen Server installiert und betrieben zu werden, und ausschließlich für berufliche Zwecke gedacht. Ein Angebot an Verbraucher besteht nicht.

Der Quellcode in diesem Repository wird unentgeltlich unter der AGPL-3.0-or-later veröffentlicht, ohne Gewährleistung im Rahmen dieser Lizenz. Wer die Software aus diesem Repository selbst installiert und betreibt, tut das in eigener Verantwortung; Support, Updates und Betrieb sind nur Gegenstand eines gesonderten Vertrags mit Spille IT Solutions oder einem anderen Dienstleister.

Eine Haftung ist ausgeschlossen, soweit dies gesetzlich zulässig ist; die zwingende gesetzliche Haftung, insbesondere nach dem Produkthaftungsgesetz, bleibt unberührt.

### Sicherheitsregeln

Der Betrieb setzt voraus, dass der Betreiber diese Regeln einhält:

- Betrieb nur mit eingerichteter und regelmäßig geprüfter Datensicherung.
- Automatische Updates und Snapshots nicht abschalten.
- Dienste nur bewusst nach außen freigeben.

Einzelheiten stehen im Handbuch für Administratoren unter „Sicherheitskonzept“ (freehold-docs: `handbuch/admin/sicherheitskonzept.md`).

### Sicherheitslücken melden

Vermutete Sicherheitslücken bitte vertraulich an security@havora-it.de melden, nicht als öffentliches Ticket. Ablauf und unterstützte Versionen stehen in [SECURITY.md](SECURITY.md).

### Intended use

Havora Workspace is intended for businesses, self-employed professionals and organisations, for professional use only, installed and operated by qualified staff or an IT service provider. It is not offered to consumers. The source code is published free of charge under AGPL-3.0-or-later without warranty as set out in that licence; self-installation from this repository is at your own responsibility. Liability is excluded to the extent permitted by law; mandatory statutory liability, in particular under product liability law, remains unaffected.

Security rules for operators: run the server only with a configured and regularly tested backup; do not disable automatic updates and snapshots; expose services to the internet only deliberately. Details: administrator handbook, “Security concept” (freehold-docs: `handbuch/admin/sicherheitskonzept.md`).

Please report suspected vulnerabilities privately to security@havora-it.de, not as a public issue; see [SECURITY.md](SECURITY.md).
