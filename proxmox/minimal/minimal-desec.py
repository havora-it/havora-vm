#!/usr/bin/python3
"""Antwortdatei des Testservers auf deSEC und Let's Encrypt Staging umstellen.

Aufruf: minimal-desec.py <desec.env> (DESEC_DOMAIN, DESEC_TOKEN). Der Token
ist der eingeschränkte Server-Token (ADR 0016) und landet nur in
/var/lib/havora/secrets.yaml, nie auf der Befehlszeile.
"""
import sys

import yaml

env = dict(line.strip().split("=", 1) for line in open(sys.argv[1]) if "=" in line and not line.startswith("#"))
path = "/var/lib/havora/havora.yaml"
d = yaml.safe_load(open(path))
# Realm des schon eingerichteten DC bleibt (Standard wäre ad.<neue Domain>;
# havora warnt bei einer Änderung bisher nicht, Samba passte nicht mehr)
d.setdefault("identity", {}).update(realm="ad." + d["domain"]["primary"], certificates="internal-ca")
d["domain"]["primary"] = env["DESEC_DOMAIN"]
d["dns"] = {"mode": "delegated", "provider": "desec", "credentials": "secret:desec_token"}
# Let's Encrypt lehnt Kontakte unter example.org ab
d["proxy"]["acme"] = {"ca": "letsencrypt-staging", "email": "it@" + env["DESEC_DOMAIN"]}
yaml.safe_dump(d, open(path, "w"), allow_unicode=True, sort_keys=False)
path = "/var/lib/havora/secrets.yaml"
s = yaml.safe_load(open(path))
s["desec_token"] = env["DESEC_TOKEN"]
yaml.safe_dump(s, open(path, "w"))
print(f"OK Antwortdatei: {env['DESEC_DOMAIN']}, deSEC, letsencrypt-staging")
