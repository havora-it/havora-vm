#!/usr/bin/python3
"""E2E: Mails von Authelia und Passwortsafe (Test-SMTP bzw. über Stalwart).

Aufruf (als root auf dem Testserver, VAULT_ADDR=127.0.0.1):
  mail-e2e.py authelia <erwarteter From-Kopf>   Code per Mail für e2e-bert
  mail-e2e.py vault <erwarteter From-Kopf> [<empfänger>]
                                                Test-Mail der Admin-Seite (Standard
                                                admin.test@<domain>); mit Empfänger
                                                außerhalb: über Stalwart zum Test-SMTP
  mail-e2e.py authelia-trigger                  nur Code per Mail für e2e-bert anstoßen
                                                (mit havora-mail: Zustellung im
                                                Postfach, smtp-e2e.py imap)
"""
import email
import email.header
import importlib.util
import sys
import time
import urllib.parse
from pathlib import Path

spec = importlib.util.spec_from_file_location("vault_e2e", "/root/vault-e2e.py")
vault = importlib.util.module_from_spec(spec)
spec.loader.exec_module(vault)
identity = vault.identity
SINK = identity.SINK


def fail(text):
    print(f"FEHLER {text}")
    sys.exit(1)


def newest_after(since, timeout=60):
    deadline = time.time() + timeout
    while time.time() < deadline:
        new = sorted((p for p in SINK.glob("*.eml") if p.stat().st_mtime > since), key=lambda p: p.stat().st_mtime)
        if new:
            return email.message_from_bytes(new[-1].read_bytes())
        time.sleep(1)
    fail("keine neue Mail im Test-SMTP")


def sender(message):
    return str(email.header.make_header(email.header.decode_header(message["From"] or "")))


def check(message, expected, what):
    """Vergleich nach Name und Adresse (Authelia setzt den Namen in Anführungszeichen)."""
    import email.utils
    got = sender(message)
    if email.utils.parseaddr(got) != email.utils.parseaddr(expected):
        fail(f"{what}: From {got!r}, erwartet {expected!r}")
    print(f"OK {what} über das Relay, From: {got}")


def authelia(expected):
    since = time.time() - 1
    session = identity.login("e2e-bert")
    session.api("POST", "/api/user/session/elevation")
    check(newest_after(since), expected, "Authelia (Einmal-Code an e2e-bert)")


def authelia_trigger():
    session = identity.login("e2e-bert")
    session.api("POST", "/api/user/session/elevation")
    print("OK Einmal-Code für e2e-bert angefordert")


def vaultwarden(expected, rcpt=None):
    base = f"https://{vault.host('vault')}"
    token = Path("/var/lib/havora/secrets/vault_admin_token").read_text().strip()
    browser = vault.Browser()
    browser.request("POST", f"{base}/admin", urllib.parse.urlencode({"token": token}),
                    {"Content-Type": "application/x-www-form-urlencoded"})
    if "VW_ADMIN" not in browser.cookies:
        fail("Anmeldung an /admin gescheitert")
    since = time.time() - 1
    status, _, data = browser.request("POST", f"{base}/admin/test/smtp", {"email": rcpt or f"admin.test@{vault.domain()}"})
    if status != 200:
        fail(f"Test-Mail: HTTP {status} {data[:200]!r}")
    check(newest_after(since), expected, "Passwortsafe (Test-Mail)")


{"authelia": authelia, "vault": vaultwarden, "authelia-trigger": authelia_trigger}[sys.argv[1]](*sys.argv[2:])
