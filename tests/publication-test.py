#!/usr/bin/env python3
"""Offline regressions for stale Pages responses and premature release success."""
import hashlib
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1]


class Publication(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.site = Path(tmp.name)

    def shell(self, script, **env):
        return subprocess.run(["bash", "-c", script], cwd=ROOT, timeout=10,
                              env={**os.environ, "SITE": str(self.site), **env},
                              text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)

    def test_public_indexes(self):
        rpm = "rpm/x86_64/repodata/repomd.xml"
        files = {path: (ROOT / path).read_bytes() for path in ("install-repo.sh", "tp.sh")}
        files.update({path: b"index" for path in (
            rpm, rpm + ".asc", "apt/dists/stable/InRelease",
            "apt/dists/stable/main/binary-amd64/Packages.gz",
            "signing-fingerprint.txt", "teleport-repo.asc")})
        files["current-release.txt"] = b"19.1.0\n"
        files["current-connect-release.txt"] = b"unavailable\n"
        files["selected-packages.tsv"] = b"teleport\t19.1.0\t19.1.0\tt.rpm\tt.deb\ta\tb\n"
        manifest = ""
        for path, data in files.items():
            dest = self.site / path
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_bytes(data)
            manifest += f"{hashlib.sha256(data).hexdigest()}  {path}\n"
        (self.site / "publication.sha256").write_text(manifest)
        (self.site / "expected").write_bytes(files["selected-packages.tsv"])
        sha = hashlib.sha256(manifest.encode()).hexdigest()
        check = r"""
            curl() {
                if [[ $* == *' -I '* ]]; then
                    [[ ${!#} == */rpm/x86_64/t.rpm || ${!#} == */apt/pool/main/t.deb ]]
                else
                    cp "$SITE/${!#}" "${!#}"
                fi
            }
            # A second failed attempt ends the test immediately.
            sleep() {
                [[ $FIX == yes && ! -f $SITE/retried ]] || exit 75
                touch "$SITE/retried"
                printf index > "$SITE/rpm/x86_64/repodata/repomd.xml"
            }
            export -f curl sleep
            bash tests/verify-public.sh "$SITE/expected" "$SHA"
        """
        for digest in ("", sha):
            result = self.shell(check, SHA=digest, FIX="no")
            self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.shell(check, SHA="0"*64, FIX="no").returncode, 75)
        (self.site / rpm).write_text("stale")
        self.assertEqual(self.shell(check, SHA="", FIX="no").returncode, 75)
        recovered = self.shell(check, SHA=sha, FIX="yes")
        self.assertEqual(recovered.returncode, 0, recovered.stdout)
        self.assertTrue((self.site / "retried").exists())
        (self.site / "expected").write_bytes(files["selected-packages.tsv"].replace(b"19.1.0", b"19.1.1"))
        self.assertEqual(self.shell(check, SHA="", FIX="no").returncode, 75)

    def test_release_waits_for_exact_run_and_propagates_failures(self):
        workflow = yaml.safe_load((ROOT / ".github/workflows/teleport-packages.yml").read_text())
        relay = workflow["jobs"]["release-relay"]["steps"][-1]["run"]
        stub = r"""
            sleep() { :; }
            gh() {
                case "$*" in
                    *'/dispatches'*'ref=main'*) echo 1024 ;;
                    *'/runs/1024 '*)
                        if [[ -f $SITE/"$OUTCOME" ]]; then echo "$OUTCOME"
                        else touch "$SITE/$OUTCOME"; echo pending; fi ;;
                    *) return 1 ;;
                esac
            }
        """
        for outcome in ("success", "failure", "cancelled"):
            result = self.shell(stub + relay, GITHUB_REPOSITORY="example/test",
                                GITHUB_SERVER_URL="https://github.com", OUTCOME=outcome,
                                GITHUB_STEP_SUMMARY=str(self.site / "summary"))
            self.assertTrue((self.site / outcome).exists(), result.stdout)
            self.assertEqual(result.returncode == 0, outcome == "success", result.stdout)


if __name__ == "__main__":
    unittest.main()
