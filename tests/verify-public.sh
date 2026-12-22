#!/usr/bin/env bash
# After deployment the build pins the full manifest. The periodic check can
# compare public files with Releases and main even without the original runner.
set -Eeuo pipefail
selection=$(realpath "${1:?expected a release selection TSV}")
root=$(cd "$(dirname "$0")/.." && pwd)
manifest_sha=${2:-}
base=https://flex0id.github.io/teleport
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
cd "$tmp"
grep -q $'^teleport\t' "$selection"
curl_args=(-4fsSL --proto '=https' --connect-timeout 10 --max-time 30 -H 'Cache-Control: no-cache')

fetch() {
    curl "${curl_args[@]}" --max-filesize 5242880 "$base/$1" -o "$1"
}

verify() {
    fetch publication.sha256 || return 1
    if [[ -n $manifest_sha ]]; then
        printf '%s  publication.sha256\n' "$manifest_sha" | sha256sum -c - || return 1
    fi
    local path hash rpm deb
    # Never use a remote manifest as an unrestricted file list.
    while read -r hash path; do
        [[ $hash =~ ^[0-9a-f]{64}$ && $path =~ ^[A-Za-z0-9_./-]+$ && $path != /* && $path != *..* ]] || return 1
        case "$path" in
            tp.sh|install-repo.sh|current-release.txt|current-connect-release.txt|selected-packages.tsv|\
            teleport-repo.asc|signing-fingerprint.txt|apt/dists/stable/*|rpm/x86_64/repodata/*) ;;
            *) return 1 ;;
        esac
        mkdir -p "$(dirname "$path")" || return 1
        fetch "$path" || return 1
        printf '%s  %s\n' "$hash" "$path" | sha256sum -c - || return 1
    done < publication.sha256
    for path in apt/dists/stable/InRelease apt/dists/stable/main/binary-amd64/Packages.gz \
                rpm/x86_64/repodata/repomd.xml{,.asc} tp.sh install-repo.sh selected-packages.tsv \
                current-release.txt current-connect-release.txt signing-fingerprint.txt teleport-repo.asc; do
        [[ -s $path ]] || return 1
    done
    cmp "$selection" selected-packages.tsv || return 1
    cmp "$root/install-repo.sh" install-repo.sh || return 1
    cmp "$root/tp.sh" tp.sh || return 1
    while IFS=$'\t' read -r _ _ _ rpm deb _; do
        curl "${curl_args[@]}" -I "$base/rpm/x86_64/$rpm" >/dev/null || return 1
        curl "${curl_args[@]}" -I "$base/apt/pool/main/$deb" >/dev/null || return 1
    done < "$selection"
}

# Leave room for Pages to propagate before failing or requesting a rebuild.
deadline=$((SECONDS + 60))
if [[ -n $manifest_sha ]]; then
    [[ $manifest_sha =~ ^[0-9a-f]{64}$ ]]
    deadline=$((SECONDS + 600))
fi
while :; do
    attempt=$(mktemp -d "$tmp/check.XXXXXXXX")
    cd "$attempt"
    if verify; then
        echo "Public repository verified"
        cut -f1-3 selected-packages.tsv
        exit 0
    fi
    if (( SECONDS >= deadline )); then
        echo "Public repository does not match the release selection or build" >&2
        exit 1
    fi
    echo "Waiting for GitHub Pages to serve consistent metadata..."
    sleep 10
done
