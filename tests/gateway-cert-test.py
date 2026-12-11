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
    def test_registration_and_embedded_modules(self):
        root = Path(__file__).resolve().parents[1]
        spec = importlib.util.spec_from_file_location("register", root / "gateway" / "register.py")
        register = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(register)
        cfg, route = register.payload("hytr-server", ["vpn.example.com", "www.example.com"])
        self.assertEqual(cfg["sans"], ["www.example.com"])
        self.assertEqual(route["http"]["routers"]["cert-hytr-server"]["tls"]["domains"][0]["main"], "vpn.example.com")
        for bad in ("teleport", "../bad", "name;id"):
            with self.assertRaises(ValueError):
                register.payload(bad, ["example.com"])
        for bad in ("https://example.com", "example.com;id", "example.com:443"):
            with self.assertRaises(ValueError):
                register.payload("hytr-server", [bad])
        source = (root / "tp.sh").read_text()
        for file in ("cert-sync.py", "register.py"):
            self.assertIn((root / "gateway" / file).read_text().strip(), source)
        generator = source.split("<<'TP_GATEWAY_CONFIG' || return 1\n", 1)[1].split("\nTP_GATEWAY_CONFIG", 1)[0]
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)
            (path / "dynamic").mkdir()
            (path / "consumers.d").mkdir()
            subprocess.run(["python3", "-c", generator, "tp.example.com", "example.com", "a@example.com", temp], check=True)
            static = json.loads((path / "traefik.yml").read_text())
            self.assertEqual(static["entryPoints"], {"websecure": {"address": ":443"}})
            self.assertEqual(static["certificatesResolvers"]["public"]["acme"]["tlsChallenge"], {})
            config = json.loads((path / "dynamic" / "teleport.yml").read_text())
            self.assertEqual(config["tcp"]["routers"]["tp"]["tls"], {"passthrough": True})
            self.assertEqual(config["tcp"]["services"]["tp"]["loadBalancer"]["servers"][0]["address"], "127.0.0.1:10443")
            self.assertNotIn("http3", static["entryPoints"]["websecure"])
            self.assertTrue((path / "dynamic" / "website.yml").is_file())
            subprocess.run(["python3", "-c", generator, "tp.example.com", "-", "a@example.com", temp], check=True)
            self.assertFalse((path / "dynamic" / "website.yml").exists())
            config = json.loads((path / "dynamic" / "teleport.yml").read_text())
            self.assertEqual(config["http"]["routers"]["tp-certificate"]["tls"]["certResolver"], "public")
            self.assertEqual(config["tcp"]["routers"]["tp"]["tls"], {"passthrough": True})
            self.assertEqual(json.loads((path / "consumers.d" / "teleport.json").read_text())["domain"], "tp.example.com")
        main_install = source.split("\nmain_install(){", 1)[1].split("\nagent_install(){", 1)[0]
        self.assertLess(main_install.index('gateway_prepare "$CLUSTER"'), main_install.index("install_package || return 1"))
        self.assertIn('args+=(--cert-file="$cert" --key-file="$key")', main_install)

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
