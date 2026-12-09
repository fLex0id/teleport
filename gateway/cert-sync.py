#!/usr/bin/env python3
"""Export ACME certificates to explicitly registered local consumers."""
import base64
import fcntl
import grp
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile

ROOT = Path("/etc/traefik")
STORE = Path("/var/lib/tp-gateway/acme.json")
OUT = ROOT / "certificates"
ID = re.compile(r"[a-z0-9][a-z0-9_-]{0,62}\Z")
DOMAIN = re.compile(r"(?=.{1,253}\Z)(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\Z")

def trusted(path, directory=False):
    st = path.lstat()
    kind = stat.S_ISDIR if directory else stat.S_ISREG
    if not kind(st.st_mode) or st.st_uid != os.geteuid() or st.st_mode & 0o022:
        raise ValueError(f"untrusted path: {path}")

def openssl(*args, data):
    return subprocess.run(["openssl", *args], input=data, check=True,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          timeout=15).stdout

def validated_pair(item, domain):
    cert = base64.b64decode(item["certificate"], validate=True)
    key = base64.b64decode(item["key"], validate=True)
    if len(cert) > 1024 * 1024 or len(key) > 65536:
        raise ValueError("certificate or key too large")
    result = openssl("x509", "-noout", "-checkhost", domain, data=cert)
    if b"does match certificate" not in result:
        raise ValueError("certificate hostname mismatch")
    openssl("x509", "-noout", "-checkend", "0", data=cert)
    if openssl("x509", "-pubkey", "-noout", data=cert) != openssl("pkey", "-pubout", data=key):
        raise ValueError("certificate and key mismatch")
    return cert, key

def atomic_write(path, data, mode=0o600):
    fd, tmp = tempfile.mkstemp(prefix=".new-", dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as stream:
            os.fchmod(stream.fileno(), mode)
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)

def export_one(registry, store, out, hooks):
    trusted(registry)
    name = registry.stem
    if not ID.fullmatch(name):
        raise ValueError("invalid consumer name")
    config = json.loads(registry.read_text())
    domain = config["domain"].lower()
    if not DOMAIN.fullmatch(domain):
        raise ValueError("invalid DNS name")
    gid = grp.getgrnam(config.get("group", "root")).gr_gid
    sans = config.get("sans", [])
    if not isinstance(sans, list) or any(not isinstance(d, str) or not DOMAIN.fullmatch(d) for d in sans):
        raise ValueError("invalid alternate DNS names")
    names = {domain, *sans}
    resolver = config.get("resolver", "public")
    records = store.get(resolver, {}).get("Certificates") or []
    def record_names(record):
        d = record.get("domain", {})
        return {d.get("main"), *(d.get("sans") or [])}
    found = [r for r in records if names <= record_names(r)]
    found.sort(key=lambda r: len(record_names(r)))
    for candidate in found:
        try:
            cert, key = validated_pair(candidate, domain)
            for alternate in sans:
                validated_pair(candidate, alternate)
            break
        except (ValueError, KeyError, subprocess.SubprocessError):
            continue
    else:
        raise ValueError(f"no valid certificate covering all names for {domain}")
    digest = hashlib.sha256(cert + b"\0" + key).hexdigest()
    dest = out / name
    dest.mkdir(mode=0o750, exist_ok=True)
    trusted(dest, True)
    os.chown(dest, -1, gid)
    os.chmod(dest, 0o750)
    generation = dest / digest
    if not generation.exists():
        stage = Path(tempfile.mkdtemp(prefix=".stage-", dir=dest))
        try:
            os.chown(stage, -1, gid)
            atomic_write(stage / "fullchain.pem", cert, 0o640)
            atomic_write(stage / "privkey.pem", key, 0o640)
            for path in stage.iterdir():
                os.chown(path, -1, gid)
            os.chmod(stage, 0o750)
            stage.rename(generation)
        finally:
            if stage.exists():
                for path in stage.iterdir():
                    path.unlink()
                stage.rmdir()
    trusted(generation, True)
    for filename, expected in (("fullchain.pem", cert), ("privkey.pem", key)):
        path = generation / filename
        trusted(path)
        if path.read_bytes() != expected:
            raise ValueError("existing generation integrity mismatch")
        os.chown(path, -1, gid)
        os.chmod(path, 0o640)
    os.chown(generation, -1, gid)
    current = dest / "current"
    if not current.is_symlink() or os.readlink(current) != digest:
        pending = dest / ".current-new"
        pending.unlink(missing_ok=True)
        pending.symlink_to(digest)
        os.replace(pending, current)
    marker = dest / ".applied"
    if marker.is_file() and marker.read_text() == digest:
        return
    hook = hooks / name
    if hook.exists() or hook.is_symlink():
        trusted(hook)
        if not hook.stat().st_mode & stat.S_IXUSR:
            raise ValueError("hook is not executable")
        subprocess.run([str(hook), str(current / "fullchain.pem"), str(current / "privkey.pem")],
                       check=True, timeout=60, env={"PATH": "/usr/sbin:/usr/bin:/sbin:/bin", "LANG": "C"})
    atomic_write(marker, digest.encode("ascii"))
    # Keep the current generation and the most recent predecessor.
    older = sorted((p for p in dest.iterdir() if re.fullmatch(r"[a-f0-9]{64}", p.name)
                    and p.name != digest and p.is_dir() and not p.is_symlink()),
                   key=lambda p: p.stat().st_mtime, reverse=True)
    for path in older[1:]:
        trusted(path, True)
        for filename in ("fullchain.pem", "privkey.pem"):
            (path / filename).unlink()
        path.rmdir()

def sync(root=ROOT, source=STORE, out=OUT):
    registry = root / "consumers.d"
    hooks = root / "hooks.d"
    for path in (root, registry, hooks, out):
        trusted(path, True)
    lock = out / ".lock"
    fd = os.open(lock, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "w") as stream:
        fcntl.flock(stream, fcntl.LOCK_EX)
        entries = sorted(registry.glob("*.json"))
        if not entries:
            return 0
        # Traefik's file may briefly be incomplete while being updated. Timer retries.
        if source.is_symlink() or not source.is_file() or source.stat().st_mode & 0o077:
            raise ValueError("ACME storage must be a private regular file")
        data = json.loads(source.read_text())
        failed = False
        for entry in entries:
            try:
                export_one(entry, data, out, hooks)
            except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as exc:
                # Do not log openssl output, certificate bytes, or private keys.
                print(f"certificate export failed for {entry.stem}: {type(exc).__name__}", file=sys.stderr)
                failed = True
        return int(failed)

if __name__ == "__main__":
    if os.geteuid() != 0:
        sys.exit("run as root")
    sys.exit(sync())
