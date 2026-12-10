#!/usr/bin/env python3
"""Select the highest complete, published release independently for each package."""
import json
import re
import sys
from pathlib import Path

def select(raw):
    releases = [r for batch in raw for r in (batch if isinstance(batch, list) else [batch])]
    valid = []
    for r in releases:
        if r.get("draft") or r.get("prerelease") or not r.get("published_at"):
            continue
        tag = r.get("tag_name", "")
        m = re.fullmatch(r"(?:teleport-v|v)?(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)", tag)
        # Ignore unrelated releases, but never silently skip a mistagged Linux package.
        linux = [a["name"] for a in r["assets"]
                 if re.fullmatch(r"teleport(?:-connect)?[-_].+(?:\.x86_64\.rpm|_amd64\.deb)", a["name"])]
        if not m:
            if linux:
                raise ValueError(f"Invalid release tag {tag!r} for Linux packages: {', '.join(linux)}; use X.Y.Z without leading zeros")
            continue
        version = ".".join(m.groups())
        expected = {f"{p}-{version}{'-1' if p == 'teleport' else ''}.x86_64.rpm"
                    for p in ("teleport", "teleport-connect")}
        expected.update(f"{p}_{version}_amd64.deb" for p in ("teleport", "teleport-connect"))
        if any(n not in expected for n in linux):
            raise ValueError(f"Release {tag!r}: Linux package filenames do not match tag version {version}: {', '.join(linux)}")
        valid.append((tuple(map(int, m.groups())), r))
    valid.sort(key=lambda item: item[0], reverse=True)
    selected = []
    for package in ("teleport", "teleport-connect"):
        for _, r in valid:
            tag = r["tag_name"]
            version = tag.removeprefix("teleport-v").removeprefix("v")
            rpm = f"{package}-{version}" + ("-1" if package == "teleport" else "") + ".x86_64.rpm"
            deb = f"{package}_{version}_amd64.deb"
            by_name = {}
            for a in r["assets"]:
                by_name.setdefault(a["name"], []).append(a)
            if not any(n in by_name for n in (rpm, deb)):
                continue
            if any(len(by_name.get(n, [])) != 1 for n in (rpm, deb)):
                raise ValueError(f"{package}: incomplete or duplicate package pair in {tag}; expected {rpm} and {deb}")
            checksums = []
            for n in (rpm, deb):
                a = by_name[n][0]
                digest = a.get("digest") or ""
                if not re.fullmatch(r"sha256:[0-9a-f]{64}", digest) or a.get("state") != "uploaded" or a.get("size", 0) < 1024:
                    raise ValueError(f"Invalid digest / upload state for {n} in {tag}")
                checksums.append(digest.split(":", 1)[1])
            selected.append((package, tag, version, rpm, deb, *checksums))
            break
        else:
            if package == "teleport":
                raise ValueError("No complete published Teleport Server release found")
            print("::notice::No published Linux Teleport Connect pair found; publishing Server only", file=sys.stderr)
    return selected

def main():
    raw = json.loads(Path(sys.argv[1]).read_text())
    rows = select(raw)
    Path(sys.argv[2]).write_text("".join("\t".join(row)+"\n" for row in rows))
    for package, tag, *_ in rows:
        print(f"Selected {package} release: {tag}")

if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, TypeError) as exc:
        sys.exit(str(exc))
