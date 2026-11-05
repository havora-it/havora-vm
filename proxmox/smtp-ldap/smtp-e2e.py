#!/usr/bin/python3
"""E2E: Wer sendet worüber (smtp() von havora-core 0.13.2).

Ohne havora-mail senden die Module direkt über smtp (Test-SMTP auf
10.77.0.1:1025), mit havora-mail über Stalwart (Konto havora-smtp-<modul>,
App-Passwort nur von 127.0.0.1); Stalwart reicht an smtp als Smarthost
weiter und signiert per DKIM. Als root auf dem Testserver.

Aufruf:
  smtp-e2e.py cloud-send <rcpt>        Test-Mail mit den Werten aus opencloud.env
                                       (Host, Port, Konto, Passwort, Absender)
  smtp-e2e.py sink <betreff> <from> [dkim]
                                       Mail im Test-SMTP mit From; dkim: Signatur
                                       d=<domain> von Stalwart
  smtp-e2e.py accounts <modul> …       App-Passwörter /srv/hv/mail/smtp/<modul>
                                       (0600 hv-mail), Konten in Stalwart
  smtp-e2e.py foreign-sender           Konto der Dateiablage mit fremdem Absender: abgewiesen
  smtp-e2e.py remote-login <ip>        Konto der Dateiablage nicht von <ip> (nur 127.0.0.1)
  smtp-e2e.py imap <nutzer> <from> <seit>
                                       Nachricht von <from> im Postfach (nach <seit>, Unix-Zeit),
                                       Anmeldung mit Geräte-Passwort
"""
import email
import email.header
import email.message
import email.utils
import imaplib
import json
import secrets
import smtplib
import socket
import ssl
import sys
import time
from pathlib import Path

SINK = Path("/root/smtp-sink")


def fail(text):
    print(f"FEHLER {text}")
    sys.exit(1)


def domain():
    import yaml
    return yaml.safe_load(Path("/var/lib/havora/havora.yaml").read_text())["domain"]["primary"]


def env(path):
    values = {}
    for line in Path(path).read_text().splitlines():
        if line and not line.startswith("#") and "=" in line:
            key, _, value = line.partition("=")
            values[key] = value
    return values


def cloud():
    e = env("/srv/hv/cloud/opencloud.env")
    return {"host": e["NOTIFICATIONS_SMTP_HOST"], "port": int(e["NOTIFICATIONS_SMTP_PORT"]),
            "encryption": e["NOTIFICATIONS_SMTP_ENCRYPTION"], "username": e.get("NOTIFICATIONS_SMTP_USERNAME"),
            "password": e.get("NOTIFICATIONS_SMTP_PASSWORD"), "sender": e["NOTIFICATIONS_SMTP_SENDER"]}


def connect(relay, address=None):
    """Wie der Container: mail.<domain> zeigt per AddHost auf 127.0.0.1 des Hosts."""
    local = relay["host"] == f"mail.{domain()}"
    target = address or ("127.0.0.1" if local else relay["host"])
    s = smtplib.SMTP(target, relay["port"], local_hostname="e2e.havora", timeout=30)
    if relay["encryption"] == "starttls":
        s._host = relay["host"]   # SNI und Zertifikatsprüfung auf den Namen
        s.starttls(context=ssl.create_default_context())
    return s


def message(sender, rcpt, subject):
    m = email.message.EmailMessage()
    m["From"], m["To"], m["Subject"] = sender, rcpt, subject
    m["Date"], m["Message-ID"] = email.utils.formatdate(), email.utils.make_msgid(domain=domain())
    m.set_content("Test von smtp-e2e.py\n")
    return m


def cloud_send(rcpt):
    relay = cloud()
    subject = f"e2e-cloud-{secrets.token_hex(4)}"
    s = connect(relay)
    if relay["username"]:
        s.login(relay["username"], relay["password"])
    s.send_message(message(relay["sender"], rcpt, subject))
    s.quit()
    print(subject)


def sink(subject, sender, dkim=None):
    deadline = time.time() + 90
    while time.time() < deadline:
        for path in sorted(SINK.glob("*.eml"), key=lambda p: p.stat().st_mtime, reverse=True):
            msg = email.message_from_bytes(path.read_bytes())
            if subject not in str(msg["Subject"] or ""):
                continue
            got = str(email.header.make_header(email.header.decode_header(msg["From"] or "")))
            if email.utils.parseaddr(got) != email.utils.parseaddr(sender):
                fail(f"From {got!r}, erwartet {sender!r}")
            print(f"OK im Test-SMTP: {subject}, From {got}")
            if dkim:
                sig = msg.get_all("DKIM-Signature") or []
                tags = [dict(t.strip().split("=", 1) for t in s.replace("\r\n", "").replace("\n", "").split(";")
                             if "=" in t) for s in sig]
                if not any(t.get("d", "").strip() == domain() for t in tags):
                    fail(f"keine DKIM-Signatur d={domain()} ({len(sig)} Signaturen)")
                print(f"OK DKIM-Signatur d={domain()} s={tags[0].get('s', '').strip()}")
                received = msg.get_all("Received") or []
                print(f"OK über Stalwart: {received[0].split(';')[0].strip()[:120] if received else '-'}")
            return
        time.sleep(2)
    fail(f"{subject} nicht im Test-SMTP")


def accounts(*modules):
    import pwd
    for module in modules:
        path = Path(f"/srv/hv/mail/smtp/{module}")
        st = path.stat()
        if (oct(st.st_mode & 0o777), pwd.getpwuid(st.st_uid).pw_name) != ("0o600", "hv-mail"):
            fail(f"{path}: {oct(st.st_mode & 0o777)} {pwd.getpwuid(st.st_uid).pw_name}")
        if not path.read_text().startswith("app"):
            fail(f"{path}: kein App-Passwort")
    print(f"OK App-Passwörter (0600 hv-mail): {', '.join(modules)}")


def foreign_sender():
    relay = cloud()
    s = connect(relay)
    s.login(relay["username"], relay["password"])
    code, text = s.mail(f"chef@{domain()}")
    s.quit()
    if code < 500:
        fail(f"fremder Absender angenommen: {code} {text!r}")
    print(f"OK fremder Absender abgewiesen: {code} {text.decode(errors='replace')}")


def remote_login(address):
    relay = cloud()
    s = connect(relay, address)
    try:
        s.login(relay["username"], relay["password"])
    except smtplib.SMTPAuthenticationError as e:
        print(f"OK Anmeldung von {address} abgewiesen: {e.smtp_code}")
        return
    except smtplib.SMTPServerDisconnected:
        print(f"OK Anmeldung von {address} abgewiesen (Stalwart trennt die Verbindung)")
        return
    finally:
        s.close()
    fail(f"Anmeldung des Modulkontos von {address} angenommen")


def mail_password(user):
    """Passwort für IMAP: Geräte-Passwort (havora-mail device-password, geteilt
    mit mail-e2e.py und identity-e2e.py über /root/mail-e2e.json). Das
    AD-Passwort gilt ab havora-mail 0.5 nicht mehr an IMAP; nur ältere Stände
    ohne den Befehl nehmen es noch."""
    import subprocess
    state = Path("/root/mail-e2e.json")
    data = json.loads(state.read_text()) if state.exists() else {}
    devices = data.get("devices", {})
    if user in devices:
        return devices[user]
    if "device-password" not in subprocess.run(["havora-mail", "--help"], capture_output=True,
                                               text=True).stdout:
        return json.loads(Path("/root/identity-e2e.json").read_text())["users"][user]
    out = subprocess.run(["havora-mail", "device-password", f"{user}@{domain()}", "--name", f"E2E {user}"],
                         capture_output=True, text=True)
    secret = next((line.split(":", 1)[1].strip() for line in out.stdout.splitlines()
                   if line.strip().startswith("Passwort:")), None)
    if out.returncode != 0 or not secret:
        fail(f"havora-mail device-password {user}: {out.returncode} {out.stdout[-300:]} {out.stderr[-300:]}")
    devices[user] = secret
    data["devices"] = devices
    state.write_text(json.dumps(data))
    return secret


def imap(user, sender, since):
    password = mail_password(user)
    ctx = ssl.create_default_context()
    host = f"mail.{domain()}"

    class Conn(imaplib.IMAP4):
        def open(self, host_="", port=4993, timeout=None):
            self.host, self.port = host_, port
            self.sock = ctx.wrap_socket(socket.create_connection(("127.0.0.1", 4993), timeout=30),
                                        server_hostname=host)
            self.file = self.sock.makefile("rb")

    deadline = time.time() + 90
    while time.time() < deadline:
        m = Conn(host, 4993)
        m.login(f"{user}@{domain()}", password)
        m.select("INBOX", readonly=True)
        _, ids = m.search(None, "ALL")
        for i in reversed(ids[0].split()[-10:]):
            _, data = m.fetch(i, "(BODY.PEEK[HEADER.FIELDS (FROM DATE)])")
            head = email.message_from_bytes(data[0][1])
            got = str(email.header.make_header(email.header.decode_header(head["From"] or "")))
            when = email.utils.parsedate_to_datetime(head["Date"]).timestamp() if head["Date"] else 0
            if email.utils.parseaddr(got) == email.utils.parseaddr(sender) and when >= float(since) - 5:
                m.logout()
                print(f"OK im Postfach {user}: From {got}")
                return
        m.logout()
        time.sleep(3)
    fail(f"keine Nachricht von {sender} im Postfach {user}")


steps = {"cloud-send": cloud_send, "sink": sink, "accounts": accounts, "foreign-sender": foreign_sender,
         "remote-login": remote_login, "imap": imap}
steps[sys.argv[1]](*sys.argv[2:])
