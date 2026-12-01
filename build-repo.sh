#!/usr/bin/env bash
# Produce signed RPM and APT repositories from the newest approved Teleport Release.
# Runs only in trusted GitHub Actions on the repository's default branch.
set -Eeuo pipefail
trap 'printf "[ERROR] build-repo.sh line %s: %s\n" "$LINENO" "$BASH_COMMAND" >&2' ERR
umask 077

: "${GITHUB_REPOSITORY:?missing GitHub repository}"
: "${GH_TOKEN:?missing read-only GitHub token}"
: "${TELEPORT_REPO_GPG_PRIVATE_KEY:?set the repository Actions secret}"
: "${TELEPORT_REPO_GPG_PASSPHRASE:?set the repository Actions secret}"

out="${1:?usage: build-repo.sh OUTPUT_DIR}"
case "$out" in /*) ;; *) echo 'Output directory must be absolute' >&2; exit 1;; esac
work="$(mktemp -d)"
cleanup() {
    gpgconf --kill all >/dev/null 2>&1 || :
    rm -rf -- "$work"
}
trap cleanup EXIT
mkdir -p "$work/downloads" "$out"
export GNUPGHOME="$work/gnupg"
mkdir -m 700 "$GNUPGHOME"
printf '%s\n' "$TELEPORT_REPO_GPG_PRIVATE_KEY" | gpg --batch --quiet --import
printf '%s' "$TELEPORT_REPO_GPG_PASSPHRASE" > "$work/signing.pass"
chmod 600 "$work/signing.pass"

# Primary key fingerprints only: subkeys also have "fpr" records.
mapfile -t fingerprints < <(gpg --batch --with-colons --list-secret-keys |
    awk -F: '$1 == "sec" {p=1} $1 == "ssb" {p=0} $1 == "fpr" && p {print $10; p=0}')
if (( ${#fingerprints[@]} != 1 )); then
  echo 'Expected exactly one GPG private signing key' >&2
  exit 1
fi
fingerprint="${fingerprints[0]}"
expires="$(gpg --batch --with-colons --list-secret-keys "$fingerprint" | awk -F: '$1 == "sec" {print $7; exit}')"
if [[ -n "$expires" ]] && (( expires - $(date +%s) < 60 * 86400 )); then
  echo "::warning::Repository signing key expires on $(date -u -d "@$expires" +%F); renew it (see README)"
fi

echo 'Discovering published Server and Connect releases independently ...'
gh api --paginate --slurp "repos/${GITHUB_REPOSITORY}/releases?per_page=100" > "$work/releases.json"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
python3 -I "$script_dir/select-releases.py" "$work/releases.json" "$work/selected.tsv"

rpm_dir="$out/rpm/x86_64"
apt_dir="$out/apt"
mkdir -p "$rpm_dir" "$apt_dir/pool/main" "$apt_dir/dists/stable/main/binary-amd64"

validate_and_copy() {
    local package="$1" version="$2" rpm_name="$3" deb_name="$4"
    local rpm_file="$work/downloads/$rpm_name" deb_file="$work/downloads/$deb_name"
    [[ "$(rpm -qp --qf '%{NAME}' "$rpm_file")" == "$package" ]]
    [[ "$(rpm -qp --qf '%{VERSION}' "$rpm_file")" == "$version" ]]
    [[ "$(rpm -qp --qf '%{ARCH}' "$rpm_file")" == x86_64 ]]
    [[ "$(dpkg-deb -f "$deb_file" Package)" == "$package" ]]
    [[ "$(dpkg-deb -f "$deb_file" Version)" == "$version" ]]
    [[ "$(dpkg-deb -f "$deb_file" Architecture)" == amd64 ]]
    install -m 0644 "$rpm_file" "$rpm_dir/$rpm_name"
    install -m 0644 "$deb_file" "$apt_dir/pool/main/$deb_name"
}
tag=
connect_tag=unavailable
while IFS=

createrepo_c --quiet "$rpm_dir"
(
    cd "$apt_dir"
    dpkg-scanpackages --arch amd64 pool/main /dev/null > dists/stable/main/binary-amd64/Packages
    gzip -9 -c dists/stable/main/binary-amd64/Packages > dists/stable/main/binary-amd64/Packages.gz
    apt-ftparchive \
        -o 'APT::FTPArchive::Release::Origin=fLex0id' \
        -o 'APT::FTPArchive::Release::Label=Teleport Managed Packages' \
        -o 'APT::FTPArchive::Release::Suite=stable' \
        -o 'APT::FTPArchive::Release::Codename=stable' \
        -o 'APT::FTPArchive::Release::Architectures=amd64' \
        -o 'APT::FTPArchive::Release::Components=main' \
        release dists/stable > "$work/Release"
    # Written outside the scanned directory so it does not list its own hash.
    mv "$work/Release" dists/stable/Release
)

sign() {
    gpg --batch --yes --pinentry-mode loopback --passphrase-file "$work/signing.pass" \
        --local-user "$fingerprint" "$@"
}
sign --armor --detach-sign \
    --output "$rpm_dir/repodata/repomd.xml.asc" "$rpm_dir/repodata/repomd.xml"
sign --clearsign \
    --output "$apt_dir/dists/stable/InRelease" "$apt_dir/dists/stable/Release"
sign --armor --detach-sign \
    --output "$apt_dir/dists/stable/Release.gpg" "$apt_dir/dists/stable/Release"
gpg --armor --export "$fingerprint" > "$out/teleport-repo.asc"
printf '%s\n' "$fingerprint" > "$out/signing-fingerprint.txt"
printf '%s\n' "$tag" > "$out/current-release.txt"
printf '%s\n' "$connect_tag" > "$out/current-connect-release.txt"
install -m 0644 "$(dirname "${BASH_SOURCE[0]}")/LICENSE-TELEPORT" "$out/LICENSE-TELEPORT"
bash -n "$(dirname "${BASH_SOURCE[0]}")/deploy-teleport.sh"
install -m 0644 "$(dirname "${BASH_SOURCE[0]}")/deploy-teleport.sh" "$out/tp.sh"
bash -n "$(dirname "${BASH_SOURCE[0]}")/install-repo.sh"
install -m 0644 "$(dirname "${BASH_SOURCE[0]}")/install-repo.sh" "$out/install-repo.sh"
touch "$out/.nojekyll"
cat > "$out/index.html" <<HTML
<!doctype html><html lang="en"><meta charset="utf-8"><title>Teleport packages</title>
<h1>fLex0id Teleport package repository</h1>
<p>Teleport Server: <strong>${tag}</strong></p>
<p>Teleport Connect: <strong>${connect_tag}</strong></p>
<p>Available Linux x86_64 / amd64 packages are indexed independently.</p>
<p><a href="tp.sh">Interactive deployment script (tp.sh)</a>.</p>
<p>Signed metadata: <a href="apt/dists/stable/InRelease">APT InRelease</a>,
<a href="rpm/x86_64/repodata/repomd.xml">RPM repomd.xml</a>.</p>
<p><a href="teleport-repo.asc">Public signing key</a> and
<a href="signing-fingerprint.txt">its fingerprint</a>.</p>
<p><a href="LICENSE-TELEPORT">Teleport Community Edition License (reference)</a>.</p></html>
HTML

# Keep only the latest packages to remain below the 1 GiB Pages deployment limit.
bytes="$(du -sb "$out" | awk '{print $1}')"
(( bytes < 850 * 1024 * 1024 )) || { echo "Refusing oversized Pages site: $bytes bytes" >&2; exit 1; }
gpg --batch --verify "$rpm_dir/repodata/repomd.xml.asc" "$rpm_dir/repodata/repomd.xml"
gpg --batch --verify "$apt_dir/dists/stable/Release.gpg" "$apt_dir/dists/stable/Release"
gpg --batch --verify "$apt_dir/dists/stable/InRelease"
echo "Signed Teleport repository for $tag; public key $fingerprint; site bytes=$bytes"
\t' read -r package release_tag version rpm_name deb_name rpm_sha deb_sha; do
    gh release download "$release_tag" --repo "$GITHUB_REPOSITORY" \
        --pattern "$rpm_name" --pattern "$deb_name" --dir "$work/downloads"
    printf '%s  %s\n' "$rpm_sha" "$rpm_name" "$deb_sha" "$deb_name" > "$work/sha256.txt"
    (cd "$work/downloads" && sha256sum --check "$work/sha256.txt")
    validate_and_copy "$package" "$version" "$rpm_name" "$deb_name"
    case "$package" in
      teleport) tag="$release_tag";;
      teleport-connect) connect_tag="$release_tag";;
      *) exit 1;;
    esac
done < "$work/selected.tsv"
[[ -n "$tag" ]] || { echo 'No Server release selected' >&2; exit 1; }

createrepo_c --quiet "$rpm_dir"
(
    cd "$apt_dir"
    dpkg-scanpackages --arch amd64 pool/main /dev/null > dists/stable/main/binary-amd64/Packages
    gzip -9 -c dists/stable/main/binary-amd64/Packages > dists/stable/main/binary-amd64/Packages.gz
    apt-ftparchive \
        -o 'APT::FTPArchive::Release::Origin=fLex0id' \
        -o 'APT::FTPArchive::Release::Label=Teleport Managed Packages' \
        -o 'APT::FTPArchive::Release::Suite=stable' \
        -o 'APT::FTPArchive::Release::Codename=stable' \
        -o 'APT::FTPArchive::Release::Architectures=amd64' \
        -o 'APT::FTPArchive::Release::Components=main' \
        release dists/stable > "$work/Release"
    # Written outside the scanned directory so it does not list its own hash.
    mv "$work/Release" dists/stable/Release
)

sign() {
    gpg --batch --yes --pinentry-mode loopback --passphrase-file "$work/signing.pass" \
        --local-user "$fingerprint" "$@"
}
sign --armor --detach-sign \
    --output "$rpm_dir/repodata/repomd.xml.asc" "$rpm_dir/repodata/repomd.xml"
sign --clearsign \
    --output "$apt_dir/dists/stable/InRelease" "$apt_dir/dists/stable/Release"
sign --armor --detach-sign \
    --output "$apt_dir/dists/stable/Release.gpg" "$apt_dir/dists/stable/Release"
gpg --armor --export "$fingerprint" > "$out/teleport-repo.asc"
printf '%s\n' "$fingerprint" > "$out/signing-fingerprint.txt"
printf '%s\n' "$tag" > "$out/current-release.txt"
install -m 0644 "$(dirname "${BASH_SOURCE[0]}")/LICENSE-TELEPORT" "$out/LICENSE-TELEPORT"
bash -n "$(dirname "${BASH_SOURCE[0]}")/deploy-teleport.sh"
install -m 0644 "$(dirname "${BASH_SOURCE[0]}")/deploy-teleport.sh" "$out/tp.sh"
bash -n "$(dirname "${BASH_SOURCE[0]}")/install-repo.sh"
install -m 0644 "$(dirname "${BASH_SOURCE[0]}")/install-repo.sh" "$out/install-repo.sh"
touch "$out/.nojekyll"
cat > "$out/index.html" <<HTML
<!doctype html><html lang="en"><meta charset="utf-8"><title>Teleport packages</title>
<h1>fLex0id Teleport package repository</h1>
<p>Currently published release: <strong>${tag}</strong></p>
<p>Teleport Server and Teleport Connect are indexed for Linux x86_64 / amd64.</p>
<p><a href="tp.sh">Interactive deployment script (tp.sh)</a>.</p>
<p>Signed metadata: <a href="apt/dists/stable/InRelease">APT InRelease</a>,
<a href="rpm/x86_64/repodata/repomd.xml">RPM repomd.xml</a>.</p>
<p><a href="teleport-repo.asc">Public signing key</a> and
<a href="signing-fingerprint.txt">its fingerprint</a>.</p>
<p><a href="LICENSE-TELEPORT">Teleport Community Edition License (reference)</a>.</p></html>
HTML

# Keep only the latest packages to remain below the 1 GiB Pages deployment limit.
bytes="$(du -sb "$out" | awk '{print $1}')"
(( bytes < 850 * 1024 * 1024 )) || { echo "Refusing oversized Pages site: $bytes bytes" >&2; exit 1; }
gpg --batch --verify "$rpm_dir/repodata/repomd.xml.asc" "$rpm_dir/repodata/repomd.xml"
gpg --batch --verify "$apt_dir/dists/stable/Release.gpg" "$apt_dir/dists/stable/Release"
gpg --batch --verify "$apt_dir/dists/stable/InRelease"
echo "Signed Teleport repository for $tag; public key $fingerprint; site bytes=$bytes"
