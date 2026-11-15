#!/usr/bin/env python3
"""Volllauf: „Anwenden“ über havora-admin auslösen (auf dem Testserver als root).

Anmeldung e2e-anna (Domain Admins, Passwort + TOTP) wie admin-e2e.py, GET
/anwenden, POST /anwenden mit dem Formular-Token; die Antwort kommt als
Live-Ausgabe (chunked) bis zum Ende des Laufs. Danach: Ergebnis der Seite,
Sperre frei, Journal von havora-admin (HAVORA_ACTION=apply).
Aufruf: E2E_CONNECT=<interne Adresse> volllauf-admin.py
"""

import importlib.util
import os
import re
import sys
import time

spec = importlib.util.spec_from_file_location(
    "ae", os.path.join(os.path.dirname(os.path.abspath(__file__)), "admin-e2e.py"))
ae = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ae)


def main():
    ae.wait_apply_idle()
    s = ae.anna()
    text = ae.get(s, "/anwenden")
    if 'id="anwenden-form"' not in text:
        shown = re.sub(r"\s+", " ", re.sub(r"<[^>]+>", " ", text.split('id="inhalt"', 1)[-1]))
        ae.fail(f"Knopf „Jetzt anwenden“ fehlt (Angaben offen?): {shown[:800]!r}")
    t0 = ae.since()
    start = time.time()
    try:
        status, out = ae.https("POST", "/anwenden", s, f"csrf={ae.csrf(text)}",
                               {"Content-Type": "application/x-www-form-urlencoded"})
    except Exception as e:  # Verbindung während apply abgebrochen (z. B. Caddy neu gestartet)
        status, out = None, f"Verbindung abgebrochen: {e!r}"
    took = int(time.time() - start)
    plain = re.sub(r"<[^>]+>", "", out)
    print("Ende der Ausgabe:", re.sub(r"\s+", " ", plain[-700:]))
    ae.wait_apply_idle()
    entries = ae.journal(t0, HAVORA_ACTION="apply")
    results = [e.get("HAVORA_RESULT") for e in entries]
    print(f"Journal havora-admin apply: {results}, Dauer {took} s, HTTP {status}")
    if status == 200 and "Fertig, ohne Fehler." in out:
        print(f"OK Anwenden über havora-admin: Fertig, ohne Fehler ({took} s), Journal {results}")
        return
    if "ok" in results:
        # Seite brach ab (Caddy/Oberfläche neu gestartet), der Lauf selbst war erfolgreich
        print(f"BEFUND Live-Ausgabe abgebrochen (HTTP {status}), Lauf laut Journal ok")
        print(f"OK Anwenden über havora-admin: laut Journal ok ({took} s)")
        return
    ae.fail(f"Anwenden über die Oberfläche nicht erfolgreich (HTTP {status}, Journal {results})")


if __name__ == "__main__":
    main()
