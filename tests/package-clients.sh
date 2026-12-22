#!/usr/bin/env bash
# Query the real public repository from disposable clients. No packages from
# Teleport are installed. Only the checked-out installer runs as container root.
set -Eeuo pipefail
expected=$(realpath "${1:?expected a release selection TSV}")
cd "$(dirname "$0")/.."
grep -q $'^teleport\t' "$expected"
fingerprint=$(sed -n 's/^FPR=//p' tp.sh)
[[ $fingerprint =~ ^[A-F0-9]{40}$ ]]

probe() {
    docker run --rm -i \
        -v "$PWD/install-repo.sh:/install-repo.sh:ro" \
        -v "$expected:/selected.tsv:ro" \
        -e "TELEPORT_REPO_EXPECTED_FPR=$fingerprint" \
        -e LC_ALL=C -e DEBIAN_FRONTEND=noninteractive \
        "$1" bash -seuo pipefail <<'CLIENT'
if [[ -f /etc/debian_version ]]; then
    apt-get -o Acquire::Retries=3 -qq update
fi
bash /install-repo.sh
while IFS=$'\t' read -r package _ version _; do
    [[ $package == teleport || $package == teleport-connect ]]
    [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
    if [[ -f /etc/redhat-release ]]; then
        grep -Fxq 'metadata_expire=0' /etc/yum.repos.d/flex0id-teleport.repo
        actual=$(dnf -q --repo=flex0id-teleport repoquery --available \
            --latest-limit=1 --qf '%{version}.%{arch}' "$package")
        wanted="$version.x86_64"
    else
        actual=$(apt-cache policy "$package" | awk '$1=="Candidate:" {print $2}')
        wanted="$version"
    fi
    printf '%s: expected %s, client sees %s\n' "$package" "$wanted" "${actual:-nothing}"
    [[ $actual == "$wanted" ]] || exit 1
done < /selected.tsv
CLIENT
}

for image in rockylinux/rockylinux:10 ubuntu:24.04; do
    for attempt in 1 2 3; do
        echo "Checking $image (attempt $attempt)"
        if probe "$image"; then
            echo "PASS $image"
            break
        fi
        if [[ $attempt == 3 ]]; then
            echo "::error::Failed to verify signed Teleport repository from $image"
            exit 1
        fi
        sleep 20
    done
done
