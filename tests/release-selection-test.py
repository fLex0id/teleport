#!/usr/bin/env python3
import importlib.util
import pathlib
import unittest

spec = importlib.util.spec_from_file_location("selector", pathlib.Path(__file__).resolve().parents[1] / "select-releases.py")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)

def release(version, server=True, connect=False, **kwargs):
    assets = []
    for package, include in (("teleport", server), ("teleport-connect", connect)):
        if include:
            rpm = f"{package}-{version}" + ("-1" if package == "teleport" else "") + ".x86_64.rpm"
            for name in (rpm, f"{package}_{version}_amd64.deb"):
                assets.append(dict(name=name, digest="sha256:"+"a"*64, state="uploaded", size=2048))
    return dict(tag_name=version, published_at="2026-12-01T00:00:00Z", assets=assets, **kwargs)

class TestSelection(unittest.TestCase):
    def versions(self, *releases):
        return {r[0]:r[2] for r in module.select([list(releases)])}
    def test_server_only(self):
        self.assertEqual(self.versions(release("19.0.2")), {"teleport":"19.0.2"})
    def test_independent(self):
        self.assertEqual(self.versions(release("19.0.1",connect=True),release("19.0.2")), {"teleport":"19.0.2","teleport-connect":"19.0.1"})
    def test_connect_only(self):
        self.assertEqual(self.versions(release("19.0.2"),release("19.0.3",server=False,connect=True)), {"teleport":"19.0.2","teleport-connect":"19.0.3"})
    def test_numeric(self):
        self.assertEqual(self.versions(release("19.0.9"),release("19.0.10")), {"teleport":"19.0.10"})
    def test_prerelease_draft(self):
        self.assertEqual(self.versions(release("19.0.1"),release("19.0.2",prerelease=True),release("19.0.3",draft=True)), {"teleport":"19.0.1"})
    def test_partial_pair(self):
        r=release("19.0.2",connect=True)
        r["assets"].pop()
        with self.assertRaises(ValueError): self.versions(release("19.0.1",connect=True),r)
    def test_invalid_digest(self):
        r=release("19.0.2")
        r["assets"][0]["digest"]=""
        with self.assertRaises(ValueError): self.versions(r)
    def test_no_server(self):
        with self.assertRaises(ValueError): self.versions(release("19.0.2",server=False,connect=True))
    def test_duplicate(self):
        r=release("19.0.2")
        r["assets"].append(r["assets"][0])
        with self.assertRaises(ValueError): self.versions(r)
    def test_mistagged_linux_release(self):
        r=release("19.0.3")
        r["tag_name"]="19.02.3"
        with self.assertRaisesRegex(ValueError, "Invalid release tag"):
            self.versions(release("19.0.2"),r)
    def test_valid_tag_wrong_package_version(self):
        r=release("19.0.3")
        r["tag_name"]="19.2.3"
        with self.assertRaisesRegex(ValueError, "do not match tag"):
            self.versions(release("19.0.2"),r)
    def test_unrelated_release(self):
        r=release("tp-v2.3.0",server=False)
        self.assertEqual(self.versions(release("19.0.3"),r), {"teleport":"19.0.3"})
    def test_corrected_tag(self):
        self.assertEqual(self.versions(release("19.0.2"),release("19.0.3")), {"teleport":"19.0.3"})
    def test_prefixed_paginated(self):
        r=release("19.0.2")
        r["tag_name"]="teleport-v19.0.2"
        rows=module.select([[release("19.0.1",connect=True)],[r]])
        self.assertEqual(rows[0][1:3],("teleport-v19.0.2","19.0.2"))
        self.assertEqual(rows[1][2],"19.0.1")

if __name__ == "__main__":
    unittest.main()
