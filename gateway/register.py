#!/usr/bin/env python3
"""Root-only public interface to the TP gateway's per-service certificates."""
import fcntl
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time

ROOT = Path("/etc/traefik")
STORE = Path("/var/lib/tp-gateway")
ID = re.compile(r"[a-z0-9][a-z0-9_-]{0,62}\Z")
DOMAIN = re.compile(r"(?=.{1,253}\Z)(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\Z")

def payload(name, domains):
    if not ID.fullmatch(name) or name == "teleport":
        raise ValueError("invalid or reserved consumer name")
    domains = list(dict.fromkeys(d.lower() for d in domains))
    if not domains or len(domains) > 10 or any(not DOMAIN.fullmatch(d) for d in domains):
        raise ValueError("provide one to ten valid DNS names")
    main, *sans = domains
    q = chr(96)
    router = {
        "rule": f"Host({q}{main}{q}) && Path({q}/.well-known/tp-gateway-cert-{name}{q})",
        "entryPoints": ["websecure"], "service": "noop@internal",
        "tls": {"certResolver": "public", "domains": [{"main": main, "sans": sans}]}
    }
    return {"domain": main, "sans": sans, "group": "root", "resolver": "public"}, {"http": {"routers": {"cert-"+name: router}}}

def write(path, data):
    fd, tmp = tempfile.mkstemp(prefix=".tp-", dir=path.parent)
    try:
        with os.fdopen(fd, "w") as f:
            json.dump(data, f)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)

def trusted_directory(path):
    st = path.lstat()
    if not stat.S_ISDIR(st.st_mode) or st.st_uid != 0 or st.st_mode & 0o022:
        raise ValueError(f"untrusted directory: {path}")

def run():
    if os.geteuid() != 0:
        sys.exit("run as root")
    if len(sys.argv) < 3 or sys.argv[1] not in ("register", "unregister"):
        sys.exit("usage: tp-gateway-cert register NAME DOMAIN [SAN...] | unregister NAME")
    action, name, *domains = sys.argv[1:]
    if not ID.fullmatch(name) or name == "teleport":
        sys.exit("invalid or reserved consumer name")
    if not (STORE / "managed").is_file():
        sys.exit("TP-managed Traefik is not installed")
    for path in (ROOT, ROOT/"dynamic", ROOT/"consumers.d", ROOT/"hooks.d", ROOT/"certificates", STORE):
        trusted_directory(path)
    reg = ROOT/"consumers.d"/(name+".json")
    route = ROOT/"dynamic"/("cert-"+name+".yml")
    dest = ROOT/"certificates"/name
    fd = os.open(STORE/"registration.lock", os.O_CREAT|os.O_RDWR|os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if action == "unregister":
            if domains:
                sys.exit("unregister accepts only a consumer name")
            fd2 = os.open(ROOT/"certificates"/".lock", os.O_CREAT|os.O_RDWR|os.O_NOFOLLOW, 0o600)
            with os.fdopen(fd2, "w") as lock2:
                fcntl.flock(lock2, fcntl.LOCK_EX)
                for path in (reg, route, ROOT/"hooks.d"/name):
                    path.unlink(missing_ok=True)
                if dest.exists():
                    trusted_directory(dest)
                    shutil.rmtree(dest)
            return
        cfg, router = payload(name, domains)
        if reg.exists() and json.loads(reg.read_text()) != cfg:
            sys.exit("consumer already registered with different names; unregister only after stopping its service")
        write(route, router)
        write(reg, cfg)
    for _ in range(60):
        subprocess.run(["systemctl", "start", "tp-gateway-cert-sync.service"],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=90)
        cert = dest/"current"/"fullchain.pem"
        key = dest/"current"/"privkey.pem"
        if cert.is_file() and key.is_file():
            marker = dest/".applied"
            if marker.is_file() and marker.read_text() == (dest/"current").readlink().name:
                print(dest/"current")
                return
        time.sleep(3)
    sys.exit("certificate not ready; check A/AAAA, inbound TCP/443 and journalctl -u traefik")

if __name__ == "__main__":
    try:
        run()
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        sys.exit(str(exc))
