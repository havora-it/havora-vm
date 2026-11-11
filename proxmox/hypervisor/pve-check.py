"""E2E (run-hypervisor.sh): Proxmox-Client von havora gegen die API des Hosts mit
falschem Token. Prüft nur Verbindung, Zertifikat (fingerprint) und Fehlermeldung;
braucht keine Rechte. Aufruf: pve-check.py <fingerprint> <vmid>; Ausgabe: Meldung."""
import sys

sys.path.insert(0, "/usr/share/havora-core")     # wie /usr/bin/havora
from havora import hypervisor  # noqa: E402

TOKEN = "falsch-e2e-0000"
settings = hypervisor.settings({
    "SNAPSHOT_HOOK": "proxmox", "SNAPSHOT_URL": "https://10.91.0.1:8006", "SNAPSHOT_NODE": "e2e",
    "SNAPSHOT_VMID": sys.argv[2], "SNAPSHOT_TOKEN_ID": "havora@pve!e2e", "SNAPSHOT_FINGERPRINT": sys.argv[1],
    "SNAPSHOT_TIMEOUT": "20"})
try:
    hypervisor.Proxmox(settings, TOKEN).list()
    print("unerwartet: ohne Fehler")
except Exception as e:      # noqa: BLE001 – jede Meldung zählt
    text = str(e)
    print(text)
    if TOKEN in text:
        print("FEHLER Token in der Meldung")
        sys.exit(1)
