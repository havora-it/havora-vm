#!/usr/bin/python3
"""Anmeldung über havora-proxy (Caddy) statt direkt an Authelia.

Nutzt die Schritte aus freehold-identity/tests/vm/identity-e2e.py, schickt
aber jede Anfrage per HTTPS an Port 443 des Servers, so wie ein Browser von
außen bzw. aus dem internen Netz. Läuft auf dem Testserver als root, im
Netz-Namespace der Quelle (checks.sh: "extern" 192.0.2.0/24 oder "lan"
172.31.99.0/24).

Umgebung:
  E2E_CONNECT  Adresse des Servers aus Sicht der Quelle (192.0.2.1, 172.31.99.1)
  E2E_SOURCE   Quelladresse (z. B. 192.0.2.8)
  E2E_CA       Wurzel der ACME-CA (Pebble), Standard /root/e2e-acme-root.pem

Aufruf: minimal-e2e.py <schritt> [args], Schritte siehe main().
"""
import http.client
import importlib.util
import json
import os
import socket
import ssl
import sys
import time
import urllib.parse

spec = importlib.util.spec_from_file_location(
    "ie", os.path.join(os.path.dirname(os.path.abspath(__file__)), "identity-e2e.py"))
ie = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ie)

CONNECT = os.environ.get("E2E_CONNECT", "192.0.2.1")
SOURCE = os.environ.get("E2E_SOURCE")
CA = os.environ.get("E2E_CA", "/root/e2e-acme-root.pem")
fail = ie.fail


class Connection(http.client.HTTPSConnection):
    """HTTPS an CONNECT:443, SNI und Zertifikatsprüfung für den Namen <host>."""

    def connect(self):
        sock = socket.create_connection((CONNECT, 443), self.timeout, self.source_address)
        self.sock = self._context.wrap_socket(sock, server_hostname=self.host)


def https(method, host, path, body=None, headers=None, cookies=None):
    """Eine Anfrage an <host> über Port 443 des Servers (gegen die ACME-Wurzel geprüft)."""
    ctx = ssl.create_default_context(cafile=CA)
    conn = Connection(host, 443, timeout=30, context=ctx, source_address=(SOURCE, 0) if SOURCE else None)
    h = {"Host": host, "Accept": "application/json"}
    if cookies:
        h["Cookie"] = "; ".join(f"{k}={v}" for k, v in cookies.items())
    h.update(headers or {})
    conn.request(method, path, body=body, headers=h)
    response = conn.getresponse()
    data = response.read()
    return response, data


def request(self, method, path, body=None, headers=None, host=None, port=None):
    """Ersatz für identity-e2e.Session.request: über Caddy, ohne eigene X-Forwarded-*."""
    if body is not None and not isinstance(body, (bytes, str)):
        body = json.dumps(body)
        headers = dict(headers or {}, **{"Content-Type": "application/json"})
    headers = {k: v for k, v in (headers or {}).items() if not k.lower().startswith("x-forwarded-")}
    response, data = https(method, host or self.host, path, body, headers, self.cookies)
    for name, value in response.getheaders():
        if name.lower() == "set-cookie":
            key, _, rest = value.partition("=")
            self.cookies[key] = rest.split(";", 1)[0]
    return response.status, dict((k.lower(), v) for k, v in response.getheaders()), data


ie.Session.request = request


def step_discovery():
    """OIDC-Discovery über Caddy: issuer und alle Endpunkte unter https://sso.<domain>."""
    d = ie.domain()
    issuer = f"https://sso.{d}"
    response, data = https("GET", f"sso.{d}", "/.well-known/openid-configuration")
    if response.status != 200:
        fail(f"Discovery: HTTP {response.status}")
    conf = json.loads(data)
    if conf.get("issuer") != issuer:
        fail(f"issuer {conf.get('issuer')}, erwartet {issuer}")
    endpoints = {k: v for k, v in conf.items() if k.endswith("_endpoint") or k == "jwks_uri"}
    wrong = {k: v for k, v in endpoints.items() if not v.startswith(issuer + "/")}
    if wrong or "authorization_endpoint" not in endpoints or "token_endpoint" not in endpoints:
        fail(f"Endpunkte nicht unter {issuer}: {wrong or endpoints}")
    if "S256" not in conf.get("code_challenge_methods_supported", []):
        fail("PKCE S256 fehlt in der Discovery")
    path = conf["jwks_uri"][len(issuer):]
    response, data = https("GET", f"sso.{d}", path)
    keys = json.loads(data).get("keys", []) if response.status == 200 else []
    if not any(k.get("kid") == "havora" and k.get("alg") == "RS256" for k in keys):
        fail(f"JWKS: HTTP {response.status}, Schlüssel {[k.get('kid') for k in keys]}")
    print(f"OK Discovery {issuer}: {len(endpoints)} Endpunkte unter dem issuer, JWKS mit Schlüssel havora (RS256)")


def step_headers():
    """sso.<domain> über Caddy: Anmeldeseite, HSTS, keine Server-Kennung."""
    d = ie.domain()
    response, data = https("GET", f"sso.{d}", "/", headers={"Accept": "text/html"})
    h = {k.lower(): v for k, v in response.getheaders()}
    if response.status != 200 or b"authelia" not in data.lower():
        fail(f"sso.{d}/: HTTP {response.status}")
    if not h.get("strict-transport-security", "").startswith("max-age=") or "server" in h:
        fail(f"Header: HSTS {h.get('strict-transport-security')}, Server {h.get('server')}")
    print(f"OK https://sso.{d}/: Anmeldeseite, HSTS, ohne Server-Kennung")


def admin_get(session=None):
    d = ie.domain()
    response, data = https("GET", f"admin.{d}", "/", headers={"Accept": "text/html"},
                           cookies=session.cookies if session else None)
    return response.status, {k.lower(): v for k, v in response.getheaders()}, data


def step_admin_extern():
    """admin.<domain> von außen: 403, auch mit gültiger Anmeldung (2FA, Domain Admins)."""
    status, _, data = admin_get()
    if status != 403 or "Kein Zugriff".encode() not in data:
        fail(f"ohne Anmeldung: HTTP {status}, erwartet 403 (Fehlerseite)")
    anna = ie.second_factor("e2e-anna")
    status, _, _ = admin_get(anna)
    if status != 403:
        fail(f"e2e-anna mit 2FA von außen: HTTP {status}, erwartet 403")
    print("OK admin von außen: 403 ohne und mit Anmeldung (e2e-anna, 2FA)")


def step_admin_intern():
    """admin.<domain> aus internal_networks: Anmeldung über Authelia, dann SAMADCON."""
    d = ie.domain()
    status, headers, _ = admin_get()
    location = headers.get("location", "")
    if status != 302 or not location.startswith(f"https://sso.{d}/"):
        fail(f"ohne Anmeldung: HTTP {status} {location[:100]}, erwartet 302 nach sso")
    print(f"OK admin intern ohne Anmeldung: 302 nach {location.split('?')[0]}")
    one = ie.login("e2e-anna")
    status, _, _ = admin_get(one)
    if status not in (302, 401):
        fail(f"e2e-anna nur mit Passwort: HTTP {status}, erwartet 302/401 (2FA Pflicht)")
    anna = ie.second_factor("e2e-anna")
    status, _, data = admin_get(anna)
    if status != 200 or b"<html" not in data.lower():
        fail(f"e2e-anna (2FA, Domain Admins): HTTP {status}, erwartet SAMADCON")
    print("OK admin intern: e2e-anna mit 2FA erreicht SAMADCON (200), nur Passwort nicht")
    bert = ie.second_factor("e2e-bert")
    status, _, _ = admin_get(bert)
    if status != 403:
        fail(f"e2e-bert (keine Admin-Gruppe): HTTP {status}, erwartet 403")
    print("OK admin intern: e2e-bert (keine Admin-Gruppe) 403")


def samadcon(session, method, path, body=None, headers=None):
    """Anfrage an SAMADCON über Caddy (admin.<domain>), Cookies von Authelia und SAMADCON."""
    h = {"Content-Type": "application/json"}
    if getattr(session, "csrf", None):
        h["X-CSRF-Token"] = session.csrf
    h.update(headers or {})
    response, data = https(method, f"admin.{ie.domain()}", path, json.dumps(body) if body is not None else None,
                           h, session.cookies)
    for name, value in response.getheaders():
        if name.lower() == "set-cookie":
            key, _, rest = value.partition("=")
            session.cookies[key] = rest.split(";", 1)[0]
    return response.status, data


def audit_entries(action):
    """Einträge des Audit-Logs von SAMADCON (Host: /srv/hv/identity/samadcon/logs) zu <action>."""
    path = "/srv/hv/identity/samadcon/logs/audit.jsonl"
    with open(path) as f:
        return [e for e in map(json.loads, filter(str.strip, f)) if e.get("action") == action]


def step_samadcon_reserved():
    """SAMADCON 0.6.27 (havora-identity: SAMADCON_RESERVED_*, SAMADCON_PROTECTED_OUS): havora-* abgewiesen, Havora-System nur lesbar."""
    user = "e2e-anna"
    ou = f"OU=Havora-System,{ie.base_dn()}"
    anna = ie.second_factor(user)
    status, data = samadcon(anna, "POST", "/api/v1/auth/login",
                            {"username": user, "password": ie.state()["users"][user]})
    if status != 200:
        fail(f"SAMADCON-Anmeldung {user}: HTTP {status} {data[:300]!r}")
    anna.csrf = json.loads(data)["csrf_token"]
    before = ie.samba("user", "list").lower()
    for name in ("havora-test", "Havora-Test2", "havora"):
        status, data = samadcon(anna, "POST", "/api/v1/users",
                                {"parent_dn": f"CN=Users,{ie.base_dn()}", "sam_account_name": name,
                                 "password": ie.new_password(), "enabled": True})
        # havora gibt es als Platzhalter: SAMADCON prüft "Name vergeben" vor "reserviert"
        expected = (b"reserved_name", b"sam_account_name_taken") if name == "havora" else (b"reserved_name",)
        if status < 400 or not any(e in data for e in expected):
            fail(f"Nutzer {name} über SAMADCON: HTTP {status} {data[:300]!r}, erwartet {' bzw. '.join(e.decode() for e in expected)}")
        # havora steht als Platzhalter schon vorher im AD
        if name.lower() in ie.samba("user", "list").lower().split() and name.lower() not in before.split():
            fail(f"{name} steht trotzdem im AD")
    print("OK SAMADCON weist havora-test, Havora-Test2 (reserved_name) und havora (Platzhalter) ab")
    # Geschützte OU: nichts darin anlegen bzw. ändern
    status, data = samadcon(anna, "POST", "/api/v1/users",
                            {"parent_dn": ou, "sam_account_name": "e2e-in-ou", "password": ie.new_password(),
                             "enabled": True})
    if status < 400 or b"protected_ou" not in data:
        fail(f"Nutzer in {ou} über SAMADCON: HTTP {status} {data[:300]!r}, erwartet protected_ou")
    placeholders = [line for line in ie.samba("user", "list").split() if line.lower() == "havora-admin"]
    if placeholders:
        dn = f"CN=havora-admin,{ou}"
        status, data = samadcon(anna, "POST", "/api/v1/users/password?" + urllib.parse.urlencode({"dn": dn}),
                                {"password": ie.new_password(), "must_change": False})
        if status < 400 or b"protected_ou" not in data:
            fail(f"Passwort des Platzhalters über SAMADCON: HTTP {status} {data[:300]!r}, erwartet protected_ou")
        print("OK SAMADCON ändert den Platzhalter havora-admin nicht (protected_ou)")
    if ie.samba("user", "list").lower() != before:
        fail("Nutzerliste im AD hat sich geändert")
    print(f"OK SAMADCON legt in {ou} nichts an (protected_ou)")
    samadcon(anna, "POST", "/api/v1/auth/logout")


def step_samadcon_sso():
    """SAMADCON über Caddy nach Authelia: Header-Fälschung, Verwaltung, Abmelden, nur intern."""
    user, new_user = "e2e-anna", "e2e-samadcon"
    dn = f"CN={new_user},CN=Users,{ie.base_dn()}"
    try:
        ie.samba("user", "delete", new_user)
    except Exception:
        pass
    # Admin-Gruppe fehlt: schon die Anmeldung an SAMADCON kommt nicht durch Authelia
    bert = ie.second_factor("e2e-bert")
    status, _ = samadcon(bert, "POST", "/api/v1/auth/login",
                         {"username": "e2e-bert", "password": ie.state()["users"]["e2e-bert"]})
    if status != 403:
        fail(f"e2e-bert (keine Admin-Gruppe) an der SAMADCON-API: HTTP {status}, erwartet 403")
    print("OK e2e-bert (keine Admin-Gruppe): SAMADCON-API über Caddy 403")
    # Gefälschter Remote-User vom Browser: Caddy ersetzt ihn durch den von Authelia
    anna = ie.second_factor(user)
    status, data = samadcon(anna, "POST", "/api/v1/auth/login",
                            {"username": user, "password": ie.state()["users"][user]},
                            {"Remote-User": "e2e-mallory", "X-Samadcon-Idp-User": "e2e-mallory"})
    if status != 200:
        fail(f"SAMADCON-Anmeldung {user} über Caddy: HTTP {status} {data[:300]!r}")
    answer = json.loads(data)
    anna.csrf = answer["csrf_token"]
    if answer.get("idp_user") != user:
        fail(f"idp_user {answer.get('idp_user')!r}, erwartet {user} (gefälschter Header durchgekommen?)")
    print(f"OK SAMADCON über Authelia (Passwort + TOTP), dann AD-Konto: {answer.get('principal')}, "
          f"idp_user {answer['idp_user']} (gefälschter Remote-User verworfen)")
    status, data = samadcon(anna, "GET", "/api/v1/auth/session")
    if status != 200 or json.loads(data).get("idp_user") != user:
        fail(f"Sitzung: HTTP {status} {data[:200]!r}")
    # Verwaltung: Nutzer anlegen, Passwort zurücksetzen
    first = ie.new_password()
    status, data = samadcon(anna, "POST", "/api/v1/users",
                            {"parent_dn": f"CN=Users,{ie.base_dn()}", "sam_account_name": new_user,
                             "password": first, "enabled": True})
    if status != 200:
        fail(f"Nutzer anlegen: HTTP {status} {data[:300]!r}")
    if new_user not in ie.samba("user", "list"):
        fail(f"{new_user} fehlt im AD")
    print(f"OK Nutzer {new_user} über SAMADCON angelegt (samba-tool user list)")
    second = ie.new_password()
    status, data = samadcon(anna, "POST", "/api/v1/users/password?" + urllib.parse.urlencode({"dn": dn}),
                            {"password": second, "must_change": False})
    if status != 200:
        fail(f"Passwort zurücksetzen: HTTP {status} {data[:300]!r}")
    if not ie.firstfactor_ok(new_user, second) or ie.firstfactor_ok(new_user, first):
        fail("neues Passwort gilt nicht bzw. altes gilt noch (Bind über Authelia)")
    print("OK Passwort über SAMADCON zurückgesetzt: neues gilt, altes nicht (Bind über Authelia)")
    created = [e for e in audit_entries("user.create") if (e.get("target") or "").lower() == dn.lower()]
    if not created or created[-1].get("idp_user") != user or created[-1].get("result") != "ok":
        fail(f"Audit-Log user.create: {created[-1:]!r}")
    if SOURCE and created[-1].get("client_ip") != SOURCE:
        fail(f"Audit-Log client_ip {created[-1].get('client_ip')!r}, erwartet {SOURCE} (Proxy nicht vertraut?)")
    print(f"OK Audit-Log: user.create von {created[-1].get('actor')}, idp_user {created[-1]['idp_user']}, "
          f"client_ip {created[-1].get('client_ip')}")
    # Abmelden: Sitzung in SAMADCON weg, Authelia bleibt angemeldet
    status, _ = samadcon(anna, "POST", "/api/v1/auth/logout")
    if status not in (200, 204):
        fail(f"Abmelden: HTTP {status}")
    status, data = samadcon(anna, "GET", "/api/v1/auth/session")
    if status != 401 or b"error" not in data:
        fail(f"nach dem Abmelden: HTTP {status} {data[:200]!r}, erwartet 401 von SAMADCON")
    print("OK Abmelden: SAMADCON-Sitzung beendet (401), Anmeldung bei Authelia gilt weiter")
    # Am Proxy vorbei: Port 9443 von hier (lan) nicht erreichbar
    try:
        socket.create_connection((CONNECT, 9443), 5, (SOURCE, 0) if SOURCE else None).close()
        fail(f"SAMADCON direkt auf {CONNECT}:9443 erreichbar")
    except OSError as e:
        print(f"OK SAMADCON direkt ({CONNECT}:9443) nicht erreichbar: {type(e).__name__}")
    ie.samba("user", "delete", new_user)


def step_bruteforce(count="30"):
    """Falsche Passwörter an /api/firstfactor (über Caddy); Antworten zählen."""
    d = ie.domain()
    codes = {}
    for i in range(int(count)):
        try:
            response, _ = https("POST", f"sso.{d}", "/api/firstfactor",
                                json.dumps({"username": "e2e-opfer", "password": f"falsch-{i}",  # gitleaks:allow
                                            "keepMeLoggedIn": False}),
                                {"Content-Type": "application/json"})
            codes[response.status] = codes.get(response.status, 0) + 1
        except OSError as e:
            codes[type(e).__name__] = codes.get(type(e).__name__, 0) + 1
            break
        time.sleep(0.2)
    print(f"OK {sum(codes.values())} Fehlanmeldungen an sso: {codes}")


def step_reachable():
    """sso über Caddy erreichbar (Exit-Code 0/1, für Sperr-Prüfungen)."""
    d = ie.domain()
    try:
        response, _ = https("GET", f"sso.{d}", "/api/health")
    except OSError as e:
        fail(f"nicht erreichbar: {type(e).__name__}")
    print(f"OK erreichbar: HTTP {response.status}")


def main():
    steps = {"discovery": step_discovery, "headers": step_headers, "admin-extern": step_admin_extern,
             "admin-intern": step_admin_intern, "samadcon-sso": step_samadcon_sso,
             "samadcon-reserved": step_samadcon_reserved, "bruteforce": step_bruteforce, "reachable": step_reachable,
             # Schritte aus identity-e2e.py, hier über Caddy
             "users": ie.step_users, "totp": ie.step_totp, "totp-bert": lambda: ie.step_totp("e2e-bert"),
             "oidc": ie.step_oidc,
             "login": lambda: print("OK Anmeldung mit TOTP über Caddy: Stufe "
                                    f"{ie.second_factor('e2e-anna').api('GET', '/api/state')['authentication_level']}")}
    steps[sys.argv[1]](*sys.argv[2:])


if __name__ == "__main__":
    main()
