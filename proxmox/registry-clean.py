#!/usr/bin/python3
"""Test-Registry auf der Infra-VM aufräumen (installiert von infra-registry.sh
als /usr/local/sbin/e2e-registry-clean, Timer e2e-registry-clean.timer).

Die Registry (registry:2) löscht nie etwas: Jeder Push lässt alte Stände und
Signaturen liegen. Ablauf, als root auf der Infra-VM:

1. Sperre /run/e2e-registry-clean.lock; läuft gerade ein Push (schreibende
   Anfragen im Journal der letzten --quiet-minutes Minuten), wird
   übersprungen.
2. Registry nur lesend: e2e-registry.service stoppen und denselben Container
   mit REGISTRY_STORAGE_MAINTENANCE={readonly: {enabled: true}} auf 443
   starten. Ziehen geht weiter, Pushes bekommen 405.
3. Je Repo behalten (Stand = Digest mit allen seinen Tags):
   - die neuesten --keep Stände (nach letztem Push eines ihrer Tags),
   - jeden Stand, dessen Tag jünger als --min-age-days ist,
   - jeden Stand mit einem Tag aus --images-yaml (line und version) oder
     aus --keep-file (Zeilen <repo>:<tag>),
   - dazu alles, worauf diese verweisen (Plattform-Manifeste eines Index)
     und ihre cosign-Signaturen (Tag sha256-<hex>.sig/.att/.sbom).
   Alle übrigen Tags und Manifest-Revisionen werden aus dem Speicher
   entfernt. Repos unter --drop (Glob auf den ersten Pfadteil, Vorgabe
   *-e2e) ohne Push seit --min-age-days fallen ganz weg; --drop-now
   ignoriert dabei das Alter. Manifeste ohne Tag, die jünger als
   --grace-hours sind, bleiben.
4. registry garbage-collect ohne --delete-untagged: Das Markieren übernimmt
   Schritt 3. --delete-untagged von registry 2.8 löscht die Plattform-
   Manifeste von Multi-Arch-Images mit (sie tragen keinen Tag) und macht
   gespiegelte Images unbrauchbar.
5. Lese-Container weg, e2e-registry.service wieder starten (auch bei
   Fehlern); der Neustart leert den Blob-Cache der Registry.

Aufruf: e2e-registry-clean [--dry-run] [--keep 3] [--images-yaml <datei>] …
"""
import argparse
import fcntl
import fnmatch
import json
import os
import shutil
import subprocess
import sys
import time
import urllib.request
import ssl

DATA = "/srv/e2e-registry/data"
CERTS = "/srv/e2e-registry/certs"
IMAGE = "docker.io/library/registry:2.8.3"
UNIT = "e2e-registry.service"
RO_NAME = "e2e-registry-ro"
LOCK = "/run/e2e-registry-clean.lock"
REPOS = os.path.join(DATA, "docker/registry/v2/repositories")
BLOBS = os.path.join(DATA, "docker/registry/v2/blobs/sha256")
SIG_SUFFIXES = (".sig", ".att", ".sbom")
WRITE_METHODS = ("PUT", "PATCH", "POST", "DELETE")


def log(msg):
    print(msg, flush=True)


def run(cmd, check=True, capture=False):
    return subprocess.run(cmd, check=check, text=True,
                          stdout=subprocess.PIPE if capture else None,
                          stderr=subprocess.STDOUT if capture else None)


def du(path):
    out = run(["du", "-sb", path], capture=True, check=False).stdout.split()
    return int(out[0]) if out else 0


def human(n):
    for unit in ("B", "KiB", "MiB", "GiB"):
        if n < 1024 or unit == "GiB":
            return f"{n:.1f} {unit}" if unit != "B" else f"{n} B"
        n /= 1024


def read_link(path):
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return None


def find_repos(base=REPOS, prefix=""):
    """Repos: Verzeichnisse mit _manifests (Name mit Schrägstrichen)."""
    for entry in sorted(os.listdir(base)):
        path = os.path.join(base, entry)
        if entry.startswith("_") or not os.path.isdir(path):
            continue
        if os.path.isdir(os.path.join(path, "_manifests")):
            yield prefix + entry, path
        yield from find_repos(path, prefix + entry + "/")


def manifest_children(digest):
    """Digests, auf die ein Index bzw. eine Manifest-Liste verweist."""
    algo, _, hexd = digest.partition(":")
    if algo != "sha256":
        return []
    try:
        with open(os.path.join(BLOBS, hexd[:2], hexd, "data"), "rb") as f:
            doc = json.loads(f.read())
    except (OSError, ValueError):
        return []
    return [m["digest"] for m in doc.get("manifests", []) if "digest" in m]


def sig_subject(tag):
    for suffix in SIG_SUFFIXES:
        if tag.startswith("sha256-") and tag.endswith(suffix):
            return "sha256:" + tag[len("sha256-"):-len(suffix)]
    return None


def load_pins(images_yaml, keep_file):
    pins = set()
    if images_yaml:
        import yaml
        with open(images_yaml) as f:
            lock = yaml.safe_load(f)
        for name, img in (lock.get("images") or {}).items():
            for key in ("line", "version"):
                if img.get(key):
                    pins.add(f"{name}:{img[key]}")
    if keep_file and os.path.exists(keep_file):
        with open(keep_file) as f:
            for line in f:
                line = line.split("#", 1)[0].strip()
                if line:
                    pins.add(line)
    return pins


def plan_repo(name, path, args, pins, now):
    """Liefert (zu löschende Tag-Verzeichnisse, Revisions-Verzeichnisse, Info)."""
    tagdir = os.path.join(path, "_manifests/tags")
    revdir = os.path.join(path, "_manifests/revisions/sha256")
    tags = {}
    for t in (os.listdir(tagdir) if os.path.isdir(tagdir) else []):
        link = os.path.join(tagdir, t, "current/link")
        digest = read_link(link)
        if digest:
            tags[t] = (digest, os.path.getmtime(link))
    revs = {"sha256:" + h for h in (os.listdir(revdir) if os.path.isdir(revdir) else [])}

    states = {}  # Digest -> neuester Push eines seiner (Nicht-Signatur-)Tags
    for t, (digest, mtime) in tags.items():
        if sig_subject(t) is None:
            states[digest] = max(states.get(digest, 0), mtime)
    ordered = sorted(states, key=states.get, reverse=True)
    roots = set(ordered[:args.keep])
    roots |= {d for d, m in states.items() if now - m < args.min_age_days * 86400}
    roots |= {tags[t][0] for t in tags if f"{name}:{t}" in pins}

    keep, todo = set(), list(roots)
    while todo:
        d = todo.pop()
        if d not in keep:
            keep.add(d)
            todo += manifest_children(d)
    # Signaturen der behaltenen Stände (auch die der Plattform-Manifeste)
    for t, (digest, _) in tags.items():
        subject = sig_subject(t)
        if subject and subject in keep:
            keep.add(digest)
            todo.append(digest)
    while todo:
        d = todo.pop()
        for c in manifest_children(d):
            if c not in keep:
                keep.add(c)
                todo.append(c)

    drop_tags = sorted(t for t, (digest, _) in tags.items()
                       if (sig_subject(t) is None and digest not in roots)
                       or (sig_subject(t) is not None and sig_subject(t) not in keep))
    # Junge Revisionen ohne Tag bleiben (Push gerade erst, Test per Digest)
    grace = args.grace_hours * 3600
    drop_revs = sorted(d for d in revs - keep
                       if now - os.path.getmtime(os.path.join(revdir, d.split(":", 1)[1], "link")) >= grace)
    kept_tags = sorted(t for t in tags if t not in drop_tags and sig_subject(t) is None)
    info = (f"{name}: Tags {len(tags)} -> {len(tags) - len(drop_tags)}, "
            f"Revisionen {len(revs)} -> {len(revs) - len(drop_revs)}; "
            f"bleibt: {' '.join(kept_tags) or '-'}")
    if drop_tags:
        info += f"; weg: {' '.join(t for t in drop_tags if sig_subject(t) is None) or '-'}"
        nsig = sum(1 for t in drop_tags if sig_subject(t) is not None)
        if nsig:
            info += f" (+{nsig} Signaturen)"
    return ([os.path.join(tagdir, t) for t in drop_tags],
            [os.path.join(revdir, d.split(":", 1)[1]) for d in drop_revs], info)


def newest_push(path):
    newest = 0
    for root, _, files in os.walk(path):
        if os.path.basename(root) == "current" and "link" in files:
            newest = max(newest, os.path.getmtime(os.path.join(root, "link")))
    return newest


def recent_writes(minutes):
    out = run(["journalctl", "-u", UNIT, "--since", f"-{minutes}min", "-o", "cat", "--no-pager"],
              capture=True, check=False).stdout
    return [line for line in out.splitlines()
            if any(f"http.request.method={m} " in line for m in WRITE_METHODS)
            and "/v2/" in line]


def http_status(method, url):
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    req = urllib.request.Request(url, method=method)
    try:
        return urllib.request.urlopen(req, context=ctx, timeout=5).status
    except urllib.error.HTTPError as e:
        return e.code
    except OSError:
        return 0


def wait_up(seconds=60):
    for _ in range(seconds * 2):
        if http_status("GET", "https://127.0.0.1/v2/") == 200:
            return True
        time.sleep(0.5)
    return False


def start_readonly():
    run(["systemctl", "stop", UNIT])
    run(["podman", "run", "-d", "--rm", "--name", RO_NAME, "--log-driver", "journald",
         "-p", "443:443",
         "-v", f"{DATA}:/var/lib/registry", "-v", f"{CERTS}:/certs:ro",
         "-e", "REGISTRY_HTTP_ADDR=0.0.0.0:443",
         "-e", "REGISTRY_HTTP_TLS_CERTIFICATE=/certs/registry.crt",
         "-e", "REGISTRY_HTTP_TLS_KEY=/certs/registry.key",
         "-e", "REGISTRY_STORAGE_MAINTENANCE={readonly: {enabled: true}}",
         IMAGE], capture=True)
    if not wait_up():
        raise RuntimeError("Lese-Registry startet nicht")
    # Gegenprobe: Schreiben muss abgewiesen werden
    code = http_status("POST", "https://127.0.0.1/v2/e2e-registry-clean-probe/blobs/uploads/")
    if code != 405:
        raise RuntimeError(f"Registry nicht nur lesend (POST -> {code})")


def stop_readonly():
    run(["podman", "stop", "-i", "-t", "10", RO_NAME], check=False, capture=True)
    run(["podman", "rm", "-i", "-f", RO_NAME], check=False, capture=True)
    run(["systemctl", "start", UNIT], check=False)
    if not wait_up():
        log("FEHLER: e2e-registry antwortet nach dem Aufräumen nicht")
        return False
    return True


def main():
    p = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    p.add_argument("--dry-run", action="store_true", help="nur anzeigen, nichts ändern")
    p.add_argument("--keep", type=int, default=3, help="neueste Stände je Repo (3)")
    p.add_argument("--min-age-days", type=float, default=7,
                   help="jüngere Stände und *-e2e-Repos bleiben immer (7)")
    p.add_argument("--grace-hours", type=float, default=24,
                   help="Manifeste ohne Tag, die jünger sind, bleiben (24)")
    p.add_argument("--images-yaml", help="images.yaml: Tags aus line/version bleiben")
    p.add_argument("--keep-file", default="/etc/e2e-registry/keep.txt",
                   help="weitere Tags <repo>:<tag>, eine Zeile je Tag")
    p.add_argument("--drop", action="append", default=None,
                   help="Glob auf den ersten Pfadteil, Repos fallen ganz weg (*-e2e)")
    p.add_argument("--drop-now", action="store_true", help="--drop ohne Altersgrenze")
    p.add_argument("--quiet-minutes", type=int, default=15,
                   help="ohne Schreibzugriff seit so vielen Minuten (15)")
    args = p.parse_args()
    drops = args.drop if args.drop is not None else ["*-e2e"]

    os.makedirs(os.path.dirname(LOCK), exist_ok=True)
    lockf = open(LOCK, "w")
    try:
        fcntl.flock(lockf, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        log("Aufräumen läuft schon, übersprungen")
        return 0

    busy = recent_writes(args.quiet_minutes)
    if busy and not args.dry_run:
        log(f"Push läuft (Schreibzugriffe in den letzten {args.quiet_minutes} min), übersprungen")
        return 0

    pins = load_pins(args.images_yaml, args.keep_file)
    before = du(DATA)
    log(f"Belegung vorher: {human(before)} ({DATA})")
    ok = True
    try:
        if not args.dry_run:
            start_readonly()
        now = time.time()
        top_drop, tag_dirs, rev_dirs = [], [], []
        for top in sorted(os.listdir(REPOS)):
            path = os.path.join(REPOS, top)
            if os.path.isdir(path) and any(fnmatch.fnmatch(top, g) for g in drops):
                age = (now - newest_push(path)) / 86400
                if args.drop_now or age >= args.min_age_days:
                    top_drop.append(path)
                    log(f"{top}: ganzes Repo weg (letzter Push vor {age:.1f} Tagen)")
                else:
                    log(f"{top}: bleibt (letzter Push vor {age:.1f} Tagen)")
        for name, path in find_repos():
            if any(path == d or path.startswith(d + "/") for d in top_drop):
                continue
            t, r, info = plan_repo(name, path, args, pins, now)
            tag_dirs += t
            rev_dirs += r
            log(info)
        log(f"Plan: {len(top_drop)} Repos, {len(tag_dirs)} Tags, {len(rev_dirs)} Revisionen entfernen")
        if args.dry_run:
            return 0
        for d in top_drop + tag_dirs + rev_dirs:
            if not d.startswith(REPOS + "/"):
                raise RuntimeError(f"Pfad außerhalb der Registry: {d}")
            shutil.rmtree(d)
        # Repos ohne Tags und Revisionen (nach dem Löschen leer) entfernen
        # (nur, wenn darunter keine weiteren Repos liegen)
        for name, path in list(find_repos()):
            revdir = os.path.join(path, "_manifests/revisions/sha256")
            tagdir = os.path.join(path, "_manifests/tags")
            empty = not (os.path.isdir(revdir) and os.listdir(revdir)) and \
                not (os.path.isdir(tagdir) and os.listdir(tagdir))
            if empty and all(e.startswith("_") for e in os.listdir(path)):
                log(f"{name}: leer, entfernt")
                shutil.rmtree(path)
        gc = run(["podman", "exec", RO_NAME, "registry", "garbage-collect",
                  "/etc/docker/registry/config.yml"], capture=True, check=False)
        lines = gc.stdout.splitlines()
        deleted = sum(1 for line in lines if "Deleting blob" in line or "deleting blob" in line)
        log(f"garbage-collect: Exit {gc.returncode}, {deleted} Blobs gelöscht")
        if gc.returncode != 0:
            ok = False
            log("\n".join(lines[-20:]))
    finally:
        if not args.dry_run:
            ok = stop_readonly() and ok
    log(f"Belegung nachher: {human(du(DATA))} (vorher {human(before)})")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
