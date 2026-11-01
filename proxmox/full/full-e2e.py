#!/usr/bin/python3
"""Gesamt-E2E (run-full.sh): Prüfungen über Modulgrenzen, als root auf dem Testserver.

Nutzt die Testskripte der Module (/root/identity-e2e.py, /root/cloud-e2e.py,
/root/chat-e2e.py) und das Test-SMTP (/root/smtp-sink, Smarthost von Stalwart).

Aufruf:
  full-e2e.py dkim <from-teil> <seit> [<sek>]
                                          neueste Mail im Test-SMTP nach <seit> (Unix-Zeit),
                                          deren From <from-teil> enthält (warten bis <sek>,
                                          Standard 120): DKIM-Signatur d=<domain>
                                          kryptografisch geprüft (Schlüssel aus havora-mail dns)
  full-e2e.py office-hold <nutzer> <sek>  docx in Collabora öffnen und <sek> offen halten
                                          (für die Speichermessung unter Last); legt
                                          /run/e2e-office-open an, solange es offen ist
  full-e2e.py chat-pusher <nutzer> <mail> E-Mail-Pusher in Synapse für <mail> (Threepid des
                                          Nutzers aus dem AD)
  full-e2e.py chat-unread <von> <an>      Raum mit <an>, Nachricht von <von>; <an> liest
                                          nicht (Synapse benachrichtigt per Mail)
"""
import email
import email.header
import email.utils
import importlib.util
import subprocess
import sys
import time
import urllib.parse
from pathlib import Path

SINK = Path("/root/smtp-sink")


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def fail(text):
    print(f"FEHLER {text}")
    sys.exit(1)


def domain():
    import yaml
    return yaml.safe_load(Path("/var/lib/havora/havora.yaml").read_text())["domain"]["primary"]


def dkim_keys():
    """TXT-Records <selektor>._domainkey.<domain> aus havora-mail dns."""
    sys.path.insert(0, "/usr/share/havora/modules/mail/lib")
    import havora_mail_dns as lib
    text = subprocess.run(["havora-mail", "dns"], capture_output=True, text=True, check=True).stdout
    return {name.rstrip(".").lower(): data for name, rtype, data in lib.parse_zone(text)
            if rtype == "TXT" and "._domainkey." in name}


def step_dkim(sender_part, since, seconds="120"):
    import dkim
    since = float(since)
    deadline = time.time() + int(seconds)
    found = None
    while time.time() < deadline and not found:
        for path in sorted(SINK.glob("*.eml"), key=lambda p: p.stat().st_mtime, reverse=True):
            if path.stat().st_mtime < since:
                break
            raw = path.read_bytes()
            msg = email.message_from_bytes(raw)
            got = str(email.header.make_header(email.header.decode_header(msg["From"] or "")))
            if sender_part in got:
                found = (path, raw, msg, got)
                break
        else:
            time.sleep(3)
    if not found:
        fail(f"keine Mail mit From „{sender_part}“ im Test-SMTP seit {time.strftime('%H:%M:%S', time.localtime(since))}")
    path, raw, msg, got = found
    print(f"OK im Test-SMTP: {path.name}, From {got}, Betreff {str(msg['Subject'])[:60]!r}")
    keys = dkim_keys()
    d = domain()

    def dnsfunc(name, timeout=5):
        value = keys.get(name.decode().rstrip(".").lower())
        return value.encode() if value else b""

    sigs = msg.get_all("DKIM-Signature") or []
    if not sigs:
        fail("keine DKIM-Signatur")
    ok = []
    for i, sig in enumerate(sigs):
        tags = dict(t.strip().split("=", 1) for t in sig.replace("\r\n", "").replace("\n", "").split(";") if "=" in t)
        sd, sel, alg = tags.get("d", "").strip(), tags.get("s", "").strip(), tags.get("a", "").strip()
        try:
            valid = dkim.DKIM(raw).verify(idx=i, dnsfunc=dnsfunc)
        except Exception as e:  # noqa: BLE001 – Bericht statt Abbruch
            valid = False
            print(f"       Signatur {i}: {type(e).__name__}: {str(e)[:120]}")
        print(f"OK Signatur {i}: d={sd} s={sel} a={alg} gültig={valid}")
        if valid and sd == d:
            ok.append(f"{sel} ({alg})")
    if not ok:
        fail(f"keine gültige DKIM-Signatur d={d} ({len(sigs)} Signaturen, Schlüssel für {sorted(keys)})")
    received = msg.get_all("Received") or []
    print(f"OK DKIM d={d} gültig: {', '.join(ok)}; über {received[0].split(';')[0].strip()[:100] if received else '-'}")


def step_office_hold(user, seconds):
    cloud = load("cloud_e2e", "/root/cloud-e2e.py")
    marker = Path("/run/e2e-office-open")
    b, _ = cloud.login(user)
    body = ('<?xml version="1.0"?><d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">'
            '<d:prop><oc:fileid/></d:prop></d:propfind>')
    import re
    status, _, data = cloud.webdav(b, "PROPFIND", "e2e.docx", body, {"Depth": "0", "Content-Type": "application/xml"})
    m = re.search(rb"<oc:fileid>([^<]+)</oc:fileid>", data)
    if status != 207 or not m:
        fail(f"PROPFIND e2e.docx: HTTP {status}")
    app = b.json("POST", f"https://{cloud.host('cloud')}/app/open?" + urllib.parse.urlencode(
        {"file_id": m.group(1).decode(), "app_name": "CollaboraOnline", "lang": "de"}))
    wopi_src = urllib.parse.parse_qs(urllib.parse.urlsplit(app["app_url"]).query)["WOPISrc"][0]
    token, ttl = app["form_parameters"]["access_token"], app["form_parameters"]["access_token_ttl"]
    doc = f"{wopi_src}?access_token={urllib.parse.quote(token)}&access_token_ttl={ttl}"
    path = (f"/cool/{urllib.parse.quote(doc, safe='')}/ws?WOPISrc={urllib.parse.quote(wopi_src, safe='')}"
            "&compat=/ws")
    ws = cloud.WebSocket(cloud.host("office"), path)
    ws.send("coolclient 0.1")
    ws.send(f"load url={urllib.parse.quote(doc, safe='')} lang=de-DE timezone=Europe/Berlin")
    cloud.wait_for(ws, lambda msg: msg.startswith("status:"), 120, "Dokument geladen (status:)")
    marker.write_text(str(time.time()))
    print(f"OK Dokument offen in Collabora, halte {seconds} s")
    end = time.time() + int(seconds)
    try:
        while time.time() < end:
            ws.send('uno .uno:InsertText {"Text":{"type":"string","value":"."}}')
            ws.sock.settimeout(10)
            try:
                ws.recv()
            except OSError:
                pass
            time.sleep(5)
    finally:
        marker.unlink(missing_ok=True)
        ws.sock.close()
    print("OK Dokument geschlossen")


def step_chat_pusher(user, address):
    chat = load("chat_e2e", "/root/chat-e2e.py")
    mx = f"https://{chat.host('matrix')}/_matrix/client/v3"
    c = chat.matrix(chat.token(user))
    tp = c.json("GET", f"{mx}/account/3pid").get("threepids", [])
    if address not in [t.get("address") for t in tp]:
        fail(f"{address} nicht unter den Threepids von {user}: {tp}")
    c.json("POST", f"{mx}/pushers/set", {"kind": "email", "app_id": "m.email", "pushkey": address,
                                          "app_display_name": "E-Mail", "device_display_name": address,
                                          "lang": "de", "data": {}})
    pushers = c.json("GET", f"{mx}/pushers").get("pushers", [])
    if not any(p.get("pushkey") == address and p.get("kind") == "email" for p in pushers):
        fail(f"Pusher fehlt: {pushers}")
    print(f"OK {user}: E-Mail-Pusher für {address} (Threepid aus dem AD)")


def step_chat_unread(sender, rcpt):
    chat = load("chat_e2e", "/root/chat-e2e.py")
    import secrets
    mx = f"https://{chat.host('matrix')}/_matrix/client/v3"
    a, b = chat.matrix(chat.token(sender)), chat.matrix(chat.token(rcpt))
    room = a.json("POST", f"{mx}/createRoom", {"name": "E2E Mail " + secrets.token_hex(3), "preset": "private_chat",
                                                "invite": [chat.mxid(rcpt)], "is_direct": True})["room_id"]
    b.json("POST", f"{mx}/join/{urllib.parse.quote(room)}", {})
    for i in range(2):
        a.json("PUT", f"{mx}/rooms/{urllib.parse.quote(room)}/send/m.room.message/{secrets.token_hex(8)}",
               {"msgtype": "m.text", "body": f"Ungelesen {i} {secrets.token_hex(3)}"})
    print(f"OK {sender} → {rcpt}: Raum {room}, 2 Nachrichten, ungelesen")


def main():
    steps = {"dkim": step_dkim, "office-hold": step_office_hold, "chat-pusher": step_chat_pusher,
             "chat-unread": step_chat_unread}
    steps[sys.argv[1]](*sys.argv[2:])


if __name__ == "__main__":
    main()
