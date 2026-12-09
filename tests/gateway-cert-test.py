#!/usr/bin/env python3
import base64
import grp
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

spec = importlib.util.spec_from_file_location("sync", Path(__file__).resolve().parents[1] / "gateway" / "cert-sync.py")
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

class ExportTest(unittest.TestCase):
    def test_export_and_retry(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            out = root / "certificates"
            for d in (out, root / "consumers.d", root / "hooks.d"):
                d.mkdir(mode=0o700)
            source = root / "acme.json"
            key, cert = root / "key", root / "cert"
            subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2",
                            "-subj", "/CN=example.com", "-addext", "subjectAltName=DNS:example.com",
                            "-keyout", str(key), "-out", str(cert)], check=True,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            data = {"public": {"Certificates": [{"domain": {"main": "example.com"},
                     "certificate": base64.b64encode(cert.read_bytes()).decode(),
                     "key": base64.b64encode(key.read_bytes()).decode()}]}}
            source.write_text(json.dumps(data))
            source.chmod(0o600)
            registration = root / "consumers.d" / "test.json"
            registration.write_text(json.dumps({"domain": "example.com", "group": grp.getgrgid(os.getgid()).gr_name}))
            hook = root / "hooks.d" / "test"
            hook.write_text("#!/bin/sh\nexit 1\n")
            hook.chmod(0o700)
            self.assertEqual(mod.sync(root, source, out), 1)
            current = out / "test" / "current"
            self.assertEqual((current / "fullchain.pem").read_bytes(), cert.read_bytes())
            self.assertEqual((current / "privkey.pem").stat().st_mode & 0o777, 0o640)
            self.assertFalse((out / "test" / ".applied").exists())
            hook.write_text("#!/bin/sh\nexit 0\n")
            self.assertEqual(mod.sync(root, source, out), 0)
            hook.write_text("#!/bin/sh\nexit 1\n")
            self.assertEqual(mod.sync(root, source, out), 0)
            registration.write_text(json.dumps({"domain": "other.example.com", "group": grp.getgrgid(os.getgid()).gr_name}))
            self.assertEqual(mod.sync(root, source, out), 1)
            self.assertEqual((current / "fullchain.pem").read_bytes(), cert.read_bytes())

if __name__ == "__main__":
    unittest.main()
