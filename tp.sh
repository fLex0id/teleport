#!/usr/bin/env bash
# Package-managed Teleport deployment, Linux x86_64, systemd.
# SPDX-License-Identifier: MIT
set -Eeuo pipefail
umask 077
TP_ORIGINAL_LOCALE=${LC_ALL:-${LC_CTYPE:-${LANG:-C}}}
export LC_ALL=C
VERSION=2.3.5
TRAEFIK_VERSION=3.8.3
TRAEFIK_ARCHIVE=363fd1d499dd6a17b9acab8650a254f9d3581f115c0d46c8f6ad21fc98743cd1
TRAEFIK_ELF=7cf1b1e1abfae88f3786b3e3aad80360d9924d181e4aae49002dc9333148a95d
TRAEFIK_381_ELF=3a727a823053b5bbe3a6d2a3dff4c6cc29d267f326f9d8fad8b7c81a202de2e7
BASE=https://flex0id.github.io/teleport
REPO_HOST=flex0id.github.io
REPO_IPS=(185.199.108.153 185.199.109.153 185.199.110.153 185.199.111.153)
REPO_FALLBACK_IP=
REPO_DNS_MODE='NOT CHECKED'
FPR=95AB1A0D022288C96B135E395D6220FDB9C74356
CONF=/etc/teleport.yaml
DATA=/var/lib/teleport
TOKEN_FILE=/etc/teleport/join-token
STATE=/var/lib/teleport-deploy
LOG=/var/log/teleport-deploy.log
DNSUNIT=teleport-doh.service
DNSCONF=/etc/teleport-doh.toml
DNSBACK=$STATE/dns-original
NMCONF=/etc/NetworkManager/conf.d/95-teleport-deploy-dns.conf
say(){ printf '%s\n' "$*"; }
ui_init(){
  UI_RESET= UI_BOLD= UI_CYAN= UI_BLUE= UI_GREEN= UI_YELLOW= UI_MAGENTA=
  UI_ASCII=1
  case ${TP_UI:-auto} in
    utf8) UI_ASCII=0 ;;
    ascii) ;;
    auto)
      local terminal locale_name
      terminal=$(tty 2>/dev/null || :)
      locale_name=${TP_ORIGINAL_LOCALE,,}
      case "${TERM:-dumb}:$terminal" in
        linux:*|dumb:*|vt100:*|vt102:*|vt220:*|*:/dev/tty[0-9]*|*:/dev/ttyS*|*:/dev/hvc*|*:/dev/console) ;;
        *) if [[ -t 1 && ( $locale_name == *utf-8* || $locale_name == *utf8* ) ]]; then UI_ASCII=0; fi ;;
      esac ;;
    *) say '[WARN] Unknown TP_UI; using ASCII.' ;;
  esac
  if [[ -t 1 && ${TERM:-dumb} != dumb && -z ${NO_COLOR:-} ]]; then
    UI_RESET=$'\033[0m'; UI_BOLD=$'\033[1m'; UI_CYAN=$'\033[36m'
    UI_BLUE=$'\033[34m'; UI_GREEN=$'\033[32m'; UI_YELLOW=$'\033[33m'
    UI_MAGENTA=$'\033[35m'
  fi
}
ui_text(){ if [[ ${UI_ASCII:-1} == 1 ]]; then printf '%s' "$2"; else printf '%s' "$1"; fi; }
ui_header(){
  if [[ ${UI_ASCII:-1} == 1 ]]; then
    printf '\n%s+----------------------------------------------------------+%s\n' "$UI_CYAN" "$UI_RESET"
    printf '%s|%s  %sTELEPORT %s%s  %sMain / Agent / Security%s\n' "$UI_CYAN" "$UI_RESET" "$UI_BOLD$UI_MAGENTA" "$VERSION" "$UI_RESET" "$UI_BLUE" "$UI_RESET"
    printf '%s+----------------------------------------------------------+%s\n' "$UI_CYAN" "$UI_RESET"
    return
  fi
  printf '\n%s╭──────────────────────────────────────────────────────────╮%s\n' "$UI_CYAN" "$UI_RESET"
  printf '%s│%s  %s◆ TELEPORT %s%s  %sMain / Agent / Security%s\n' "$UI_CYAN" "$UI_RESET" "$UI_BOLD$UI_MAGENTA" "$VERSION" "$UI_RESET" "$UI_BLUE" "$UI_RESET"
  printf '%s╰──────────────────────────────────────────────────────────╯%s\n' "$UI_CYAN" "$UI_RESET"
}
ui_section(){ printf '\n%s%s  %s%s\n' "$UI_BOLD" "$UI_BLUE" "$1" "$UI_RESET"; }
ui_item(){ printf ' %s%2s%s  %s%s%s\n' "$UI_GREEN" "$1" "$UI_RESET" "$UI_BOLD" "$2" "$UI_RESET"; }
ui_hint(){ printf '     %s%s%s\n' "$UI_YELLOW" "$1" "$UI_RESET"; }
ui_prompt(){ printf '%s%s%s' "$UI_CYAN" "$1" "$UI_RESET"; }
fail(){ say "[ERROR] $*" >&2; return 1; }
ask(){ local v; IFS= read -r -p "$1 " v </dev/tty || exit 130; ANSWER=$v; }
yesno(){ while :; do ask "$1 [y/N]"; case "$ANSWER" in y|Y|yes|YES) return 0;; ''|n|N|no|NO) return 1;; *) say 'Enter y or n.';; esac; done; }
choice(){ while :; do ask "$1"; case "$ANSWER" in '') ANSWER=$2;; esac; if [[ $ANSWER =~ ^([0-9]|1[01])$ ]] && (( ANSWER <= $3 )); then return; fi; say 'Invalid choice. Try again.'; done; }
port_ok(){ [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$1 <= 65535 )); }
ask_proxy_port(){
  local default=${1:-443}
  while :; do
    ask "Teleport Proxy TCP port [$default]:"
    ANSWER=${ANSWER:-$default}
    if port_ok "$ANSWER" && (( 10#$ANSWER == 443 || 10#$ANSWER >= 1024 )) &&
       [[ ! " 3022 3023 3024 3025 3080 " == *" $ANSWER "* ]]; then
      return 0
    fi
    say 'Use TCP/443 or a free TCP port 1024..65535; 3022-3025 and 3080 are reserved for Teleport internals.'
  done
}
domain_ok(){ ! ip_ok "$1" && [[ $1 =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ && $(printf %s "$1" | wc -c) -le 253 ]]; }
ip_ok(){ local a b c d x; [[ $1 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1; IFS=. read -r a b c d <<<"$1"; for x in "$a" "$b" "$c" "$d"; do (( 10#$x <= 255 )) || return 1; done; }
ask_domain(){ while :; do ask "$1"; if domain_ok "$ANSWER"; then return; fi; say 'Enter a valid FQDN, without https:// or port.'; done; }
ask_name(){ while :; do ask "$1 [$2]"; ANSWER=${ANSWER:-$2}; [[ $ANSWER =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,62}$ ]] && return; say 'Use ASCII letters, digits, dots, hyphens or underscores.'; done; }
node_name_ok(){ [[ $1 =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]{0,62}$ ]]; }
ask_node_name(){
  local default=${1//_/-}
  node_name_ok "$default" || default=teleport-node
  while :; do
    ask "Node name [$default]"
    ANSWER=${ANSWER:-$default}
    node_name_ok "$ANSWER" && return 0
    say 'Use ASCII letters, digits, dots and hyphens; underscores cause Teleport to display a UUID.'
  done
}
read_join_token(){
  local token
  while :; do
    IFS= read -r -s -p 'Join token (empty to cancel): ' token </dev/tty || return 1
    echo
    [[ -n $token ]] || return 1
    if [[ $token =~ ^[A-Za-z0-9_-]{16,256}$ ]]; then
      printf '%s' "$token" >"$TMP/join-token" || return 1
      return 0
    fi
    say 'Invalid token, try again.'
  done
}
run(){ local desc=$1; shift; say "$desc ..."; if "$@" >>"$LOG" 2>&1; then say '[OK]'; else say "[ERROR] See $LOG"; tail -n 12 "$LOG" >&2; return 1; fi; }
fetch(){ curl -4fsSL --retry 3 --connect-timeout 15 --max-time 120 "$1" -o "$2"; }
repo_report(){
  REPO_DNS_MODE=$1
  local message="[DNS] Repository access: $REPO_DNS_MODE"
  say "$message"
  printf '[%s] %s\n' "$(date -Is)" "$message" >>"$LOG" || say '[WARN] Could not write DNS status to log.'
}
# Only GitHub Pages downloads use this fallback. Never modify system DNS or /etc/hosts.
# curl exit 6 means the target hostname could not be resolved.
repo_probe(){
  local rc ip resolver candidate
  local -a candidates=() sources=()
  local idx source
  REPO_FALLBACK_IP=
  REPO_DNS_MODE='CHECKING'
  if curl -4fsS --connect-timeout 8 --max-time 15 "$BASE/current-release.txt" -o /dev/null; then
    repo_report 'NORMAL - system resolver; emergency fallback not used.'
    return 0
  else rc=$?; fi
  if ((rc != 6 && rc != 28)); then
    repo_report "FAILED - normal HTTPS error (curl $rc); emergency fallback not used."
    fail "Repository HTTPS failed (curl $rc); DNS fallback not applicable."
    return 1
  fi
  say '[WARN] Repository DNS failed or HTTPS timed out. Trying temporary fallback.'
  if command -v dig >/dev/null 2>&1; then
    for resolver in 9.9.9.9 1.1.1.1 8.8.8.8; do
      while IFS= read -r candidate; do
        if ip_ok "$candidate"; then candidates+=("$candidate"); sources+=("alternate DNS $resolver"); fi
      done < <(dig @"$resolver" "$REPO_HOST" A +time=2 +tries=1 +short 2>/dev/null || :)
      (("${#candidates[@]}" > 0)) && break
    done
  fi
  for ip in "${REPO_IPS[@]}"; do candidates+=("$ip"); sources+=("static GitHub Pages IP"); done
  local seen=' '
  for idx in "${!candidates[@]}"; do
    ip=${candidates[idx]}; source=${sources[idx]}
    [[ $seen != *" $ip "* ]] || continue
    seen+="$ip "
    if curl -4fsS --noproxy "$REPO_HOST" --connect-timeout 5 --max-time 12 \
      --resolve "$REPO_HOST:443:$ip" "$BASE/current-release.txt" -o /dev/null; then
      REPO_FALLBACK_IP=$ip
      repo_report "EMERGENCY - $source; verified HTTPS to $ip."
      return 0
    fi
  done
  repo_report 'FAILED - normal DNS and emergency fallback unsuccessful.'
  fail 'No reachable GitHub Pages address with valid TLS.'
}
repo_fetch(){
  local url=$1 dest=$2
  [[ $url == "$BASE/"* ]] || { fail 'Unexpected repository URL.'; return 1; }
  if [[ -n $REPO_FALLBACK_IP ]]; then
    curl -4fsSL --noproxy "$REPO_HOST" --resolve "$REPO_HOST:443:$REPO_FALLBACK_IP" \
      --retry 2 --connect-timeout 10 --max-time 120 "$url" -o "$dest"
  else
    fetch "$url" "$dest"
  fi
}
repo_run(){
  if [[ -z $REPO_FALLBACK_IP ]]; then "$@"; return $?; fi
  # A private mount namespace makes the mapping visible only to the child
  # installer and package manager; DNS tests and the host remain untouched.
  local hosts="$TMP/repository.hosts"
  command -v unshare >/dev/null && command -v mount >/dev/null || {
    fail 'Private mount namespace unavailable; restore working DNS first.'; return 1; }
  {
    printf '%s %s\n' "$REPO_FALLBACK_IP" "$REPO_HOST"
    # Remove only the exact repository alias from copied hosts entries.
    awk -v h="$REPO_HOST" '{if ($0 ~ /^[[:space:]]*#/ || NF<2) {print;next} s=$1; n=0; for(i=2;i<=NF;i++){if($i~/^#/)break; if(tolower($i)!=h){s=s" "$i;n++}} if(n) print s}' /etc/hosts
  } >"$hosts" || return 1
  chmod 644 "$hosts" || return 1
  unshare --mount --propagation private bash -c '
    mount --bind "$1" /etc/hosts || exit 1
    shift
    exec "$@"
  ' bash "$hosts" "$@"
}
detect(){
  [[ $(uname -m) == x86_64 ]] || { fail 'Only x86_64 / amd64 packages are published.'; return 1; }
  [[ -d /run/systemd/system ]] || { fail 'systemd is required.'; return 1; }
  [[ -r /etc/os-release ]] || return 1
  # /etc/os-release defines VERSION too; keep the installer version intact.
  local VERSION
  . /etc/os-release
  case "$ID" in ubuntu|debian) PM=apt;; rocky|almalinux|rhel|centos) PM=dnf;; *) fail "Unsupported distribution: $ID"; return 1;; esac
  command -v "$PM" >/dev/null || return 1
  say "OS: ${PRETTY_NAME:-$ID} ($PM)"
}
deps(){
  if [[ $PM == apt ]]; then
    run 'Refresh APT' apt-get -o DPkg::Lock::Timeout=120 update &&
    run 'Install prerequisites' env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120 install -y ca-certificates curl gnupg python3 python3-yaml iproute2 openssl util-linux dnsutils tar gzip
  else
    local -a packages=(ca-certificates gnupg2 python3 python3-pyyaml iproute openssl util-linux bind-utils tar gzip)
    command -v curl >/dev/null || packages+=(curl)
    run 'Install prerequisites' dnf -y install "${packages[@]}"
  fi
}
dns_test(){ local h; for h in github.com raw.githubusercontent.com flex0id.github.io; do timeout 10 getent ahostsv4 "$h" >/dev/null || return 1; done; }
dns_restore(){
  [[ -d $DNSBACK ]] || { say 'No saved DNS configuration.'; return 0; }
  cp -a "$DNSBACK/resolv.conf" /etc/.teleport-resolv-restore.$$ || return 1
  mv -Tf /etc/.teleport-resolv-restore.$$ /etc/resolv.conf || return 1
  rm -f "$NMCONF" || return 1
  if [[ -f $DNSBACK/nm ]]; then systemctl reload NetworkManager || return 1; fi
  systemctl disable --now "$DNSUNIT" >/dev/null 2>&1 || :
  rm -f "/etc/systemd/system/$DNSUNIT" "$DNSCONF" || return 1
  systemctl daemon-reload || return 1
  rm -rf "$DNSBACK" || return 1
  if dns_test; then say '[OK] Original DNS restored.'; else say '[WARN] Original DNS restored, but DNS resolution still fails.'; fi
  return 0
}
dns_stamp(){
  python3 -I - "$@" <<'PY'
import base64,struct,sys
ip,host,path=sys.argv[1:]
def lp(s):
    b=s.encode('ascii')
    if len(b)>255: raise ValueError('field too long')
    return bytes([len(b)])+b
raw=b'\x02'+struct.pack('<Q',0)+lp(ip)+b'\x00'+lp(host)+lp(path)
print('sdns://'+base64.urlsafe_b64encode(raw).decode().rstrip('='))
PY
}
dns_change(){
  [[ ! -e $DNSBACK ]] || { say 'Restore previous DNS configuration first (menu 4).'; return 1; }
  say '1 Quad9   2 Cloudflare   3 Google   4 Cisco OpenDNS'
  say '5 NextDNS (UDP / DoH profile)   6 AdGuard   7 Custom UDP   0 Keep current'
  choice 'DNS provider [0]:' 0 7
  local p=$ANSWER ips host path=/dns-query mode ip stamp names='' i=0 bin apt_refreshed=0
  case "$p" in
    0) return 0;;
    1) ips='9.9.9.9 149.112.112.112'; host=dns.quad9.net;;
    2) ips='1.1.1.1 1.0.0.1'; host=cloudflare-dns.com;;
    3) ips='8.8.8.8 8.8.4.4'; host=dns.google;;
    4) ips='208.67.222.222 208.67.220.220'; host=doh.opendns.com;;
    5) ips='45.90.28.0 45.90.30.0'; host=dns.nextdns.io;;
    6) ips='94.140.14.14 94.140.15.15'; host=dns.adguard-dns.com;;
    7) while :; do ask 'One or two IPv4 addresses, separated by space:'; ips=$ANSWER; local valid=1 count=0; for ip in $ips; do ip_ok "$ip" || valid=0; count=$((count+1)); done; ((valid && count>=1 && count<=2)) && break; say 'Invalid addresses.'; done; host='';;
  esac
  if [[ $p == 5 ]]; then
    choice '1 UDP (linked IP), 2 DoH (profile ID), 0 Cancel [2]:' 2 2; mode=$ANSWER
    if [[ $mode == 2 ]]; then
      while :; do ask 'NextDNS profile ID (6 hex characters):'; [[ $ANSWER =~ ^[a-fA-F0-9]{6}$ ]] && break; say 'Invalid profile ID.'; done
      path="/$ANSWER"
    elif [[ $mode == 1 ]]; then
      say 'Use the two IPv4 addresses listed in your NextDNS Linked IP setup.'
      while :; do ask 'Primary IPv4:'; ip_ok "$ANSWER" && { ips=$ANSWER; break; }; say 'Invalid IPv4.'; done
      while :; do ask 'Secondary IPv4:'; ip_ok "$ANSWER" && { ips="$ips $ANSWER"; break; }; say 'Invalid IPv4.'; done
    fi
  elif [[ $p == 7 ]]; then mode=1
  else choice '1 UDP DNS, 2 DNS over HTTPS, 0 Cancel [1]:' 1 2; mode=$ANSWER; fi
  [[ $mode != 0 ]] || return 0
  say 'This changes system-wide DNS and may affect private DNS names.'
  yesno 'Apply DNS configuration?' || return 0
  [[ ! -e $NMCONF && ! -e $DNSCONF && ! -e /etc/systemd/system/$DNSUNIT ]] || { fail 'Existing resolver configuration; refusing overwrite.'; return 1; }
  mkdir -m 700 "$DNSBACK" || return 1
  cp -a /etc/resolv.conf "$DNSBACK/resolv.conf" || { rmdir "$DNSBACK"; return 1; }
  DNS_PENDING=1
  # Bootstrap the selected UDP resolver before installing any missing DNS tools.
  # DoH uses these addresses temporarily only with explicit consent.
  if ! command -v dig >/dev/null || { [[ $mode == 2 ]] && ! command -v dnscrypt-proxy >/dev/null; }; then
    if [[ $mode == 2 ]]; then yesno 'Allow temporary UDP DNS for installing DoH dependencies?' || return 1; fi
    local bootstrap
    bootstrap=$(mktemp /etc/.teleport-bootstrap.XXXXXX) || return 1
    { for ip in $ips; do say "nameserver $ip"; done; say "options timeout:2 attempts:2"; } >"$bootstrap" || return 1
    chmod 644 "$bootstrap" && mv -Tf "$bootstrap" /etc/resolv.conf || return 1
    if ! command -v dig >/dev/null; then
      if [[ $PM == apt ]]; then run "Refresh APT" apt-get -o DPkg::Lock::Timeout=120 update && run "Install DNS tools" env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120 install -y dnsutils || return 1; apt_refreshed=1
      else run "Install DNS tools" dnf -y install bind-utils || return 1; fi
    fi
    if [[ $mode == 2 && $PM == apt ]]; then if (( ! apt_refreshed )); then run "Refresh APT for DoH" apt-get -o DPkg::Lock::Timeout=120 update || return 1; apt_refreshed=1; fi; run "Install DoH prerequisites" env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120 install -y python3 ca-certificates || return 1; fi
  fi
  if [[ $mode == 2 ]]; then
    if ! command -v dnscrypt-proxy >/dev/null; then
      if [[ $PM == apt ]]; then
        if (( ! apt_refreshed )); then run 'Refresh APT for DoH' apt-get -o DPkg::Lock::Timeout=120 update || return 1; fi
        run 'Install DNSCrypt proxy' env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120 install -y dnscrypt-proxy || return 1
      else
        if ! run 'Install DNSCrypt proxy' dnf -y install dnscrypt-proxy; then
          if [[ $ID == rocky || $ID == almalinux ]] && yesno 'Enable EPEL to install DNSCrypt proxy?'; then
            run 'Install EPEL' dnf -y install epel-release && run 'Install DNSCrypt proxy' dnf -y install dnscrypt-proxy || return 1
          else say 'DoH unavailable; current DNS unchanged.'; return 1; fi
        fi
      fi
    fi
    bin=$(command -v dnscrypt-proxy) || return 1
  fi
  if [[ $mode == 2 ]]; then
    # Use the explicit endpoint IPs, no unencrypted bootstrap fallback.
    {
      say "listen_addresses = ['127.0.2.53:53']"
      say 'ipv4_servers = true'; say 'ipv6_servers = false'
      say 'dnscrypt_servers = false'; say 'doh_servers = true'
      say 'ignore_system_dns = true'; say 'timeout = 5000'; say 'cache = true'
      for ip in $ips; do i=$((i+1)); names="${names:+$names, }'up$i'"; done
      say "server_names = [$names]"
      say '[static]'
      i=0; for ip in $ips; do i=$((i+1)); stamp=$(dns_stamp "$ip" "$host" "$path") || return 1; say "[static.up$i]"; say "stamp = '$stamp'"; done
    } >"$DNSCONF" || return 1
    run 'Check DoH configuration' "$bin" -config "$DNSCONF" -check || { dns_restore || :; DNS_PENDING=0; return 1; }
    cat >"/etc/systemd/system/$DNSUNIT" <<EOF
[Unit]
Description=Local Teleport deployment DoH resolver
After=network-online.target
Wants=network-online.target
[Service]
ExecStart=$bin -config $DNSCONF
Restart=on-failure
RestartSec=3
NoNewPrivileges=true
[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload || return 1
    run 'Start local DoH' systemctl enable --now "$DNSUNIT" || { dns_restore || :; DNS_PENDING=0; return 1; }
    local ready=0 n
    for n in {1..10}; do if dig @127.0.2.53 github.com A +time=2 +tries=1 +short | grep -Eq '^[0-9]+\.'; then ready=1; break; fi; sleep 1; done
    ((ready)) || { fail 'DoH lookup failed'; dns_restore || :; DNS_PENDING=0; return 1; }
    ips=127.0.2.53
  else
    local ready=0
    for ip in $ips; do if dig @"$ip" github.com A +time=3 +tries=1 +short | grep -Eq '^[0-9]+\.'; then ready=1; break; fi; done
    ((ready)) || { fail 'UDP DNS unavailable'; dns_restore || :; DNS_PENDING=0; return 1; }
  fi
  if systemctl is-active --quiet NetworkManager; then
    touch "$DNSBACK/nm"
    mkdir -p /etc/NetworkManager/conf.d || return 1
    printf '[main]\ndns=none\n' >"$NMCONF" || return 1
    systemctl reload NetworkManager || return 1
  fi
  # Detach from systemd-resolved stub; do not stop other network services.
  local tmp; tmp=$(mktemp /etc/.teleport-resolv.XXXXXX) || return 1
  { say '# Managed by deploy-teleport.sh'; for ip in $ips; do say "nameserver $ip"; done; say 'options timeout:2 attempts:2'; } >"$tmp" || return 1
  chmod 644 "$tmp" && mv -Tf "$tmp" /etc/resolv.conf || return 1
  if command -v restorecon >/dev/null; then restorecon /etc/resolv.conf || :; fi
  if dns_test; then DNS_PENDING=0; say '[OK] DNS configured. Use menu 4 to restore.'; say 'Check NSS/systemd-resolved and DHCP configuration if applications use another resolver or DNS changes after reboot.'; else dns_restore || :; DNS_PENDING=0; return 1; fi
}
install_package(){
  repo_probe || return 1
  repo_fetch "$BASE/install-repo.sh" "$TMP/install-repo.sh" || return 1
  run 'Configure signed Teleport repository' repo_run env TELEPORT_REPO_EXPECTED_FPR="$FPR" bash "$TMP/install-repo.sh" || return 1
  if [[ $PM == apt ]]; then
    local version; repo_fetch "$BASE/current-release.txt" "$TMP/current-release.txt" || return 1
    version=$(cat "$TMP/current-release.txt") || return 1
    version=$(printf '%s' "$version" | sed -E 's/^(teleport-v|v)//')
    apt-cache madison teleport | awk -F'|' -v v="$version" '{gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); if ($2==v && $3 ~ /https:\/\/flex0id[.]github[.]io\/teleport\/apt/) found=1} END{exit !found}' || { fail "Version $version is missing from the managed APT repository"; return 1; }
    [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { fail 'No valid package candidate'; return 1; }
    run "Install Teleport $version" repo_run env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120 install -y "teleport=$version"
  else
    run 'Install Teleport from managed repository' repo_run dnf -y install teleport --setopt=flex0id-teleport.priority=1
  fi
}
time_check(){
  if [[ $(timedatectl show -p NTPSynchronized --value 2>/dev/null || :) == yes ]]; then return 0; fi
  say "NTP synchronization is not confirmed. Current time: $(date -Is)"
  if yesno 'Enable system NTP?'; then timedatectl set-ntp true || :; fi
  local n; for n in {1..5}; do [[ $(timedatectl show -p NTPSynchronized --value 2>/dev/null || :) == yes ]] && return 0; sleep 2; done
  yesno 'Continue only if the displayed time is accurate?'
}
# Resume only deployments explicitly started by this installer.
wait_agent(){
  local n
  for n in {1..45}; do
    if systemctl is-active --quiet teleport &&
      timeout 5 teleport debug readyz >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  fail 'Agent readiness not confirmed. Deployment remains pending. Check teleport debug readyz and journalctl -u teleport.'
}
deployment_begin(){
  local role=$1 endpoint=$2
  [[ ! -e $STATE/role && ! -e $STATE/deployment.pending ]] || return 1
  if [[ ${3+x} ]]; then
    port_ok "$3" || return 1
    printf '%s\n%s\n%s\n' "$role" "$endpoint" "$3" >"$STATE/deployment.pending"
  else
    printf '%s\n%s\n' "$role" "$endpoint" >"$STATE/deployment.pending"
  fi
}
# Third pending-file line stores proxy TCP port; older backups without it use 443.
deployment_port(){
  local port
  port=$(sed -n '3p' "$STATE/deployment.pending" 2>/dev/null) || return 1
  port=${port:-443}
  port_ok "$port" || { fail "Invalid pending Teleport port: $port"; return 1; }
  printf '%s\n' "$port"
}
deployment_finish(){
  printf '%s\n' "$1" >"$STATE/role" || return 1
  rm -f "$STATE/deployment.pending"
}
pending_agent(){
  [[ ! -e $STATE/role && ! -L $STATE/role && -f $STATE/deployment.pending && ! -L $STATE/deployment.pending ]] || return 1
  local role endpoint
  { IFS= read -r role && IFS= read -r endpoint; } <"$STATE/deployment.pending" || return 1
  [[ $role == agent ]] && domain_ok "$endpoint"
}
agent_config_safe(){
  # Only an SSH-only configuration generated by this installer is eligible.
  [[ -f $CONF && ! -L $CONF ]] || return 1
  python3 -I - "$CONF" "$DATA" "$TOKEN_FILE" "$1" "$(deployment_port)" <<'PYAGENT'
import sys,yaml
p,data,token,endpoint,port=sys.argv[1:]
with open(p) as f: c=yaml.safe_load(f)
t=c.get("teleport",{})
def enabled(service,default=False):
    v=c.get(service,{}).get("enabled",default)
    return v is True or str(v).lower() in ("yes","true","on")
assert "auth_service" in c and "proxy_service" in c
assert not enabled("auth_service",True) and not enabled("proxy_service",True)
assert enabled("ssh_service",True)
assert t.get("data_dir",data)==data
assert t.get("proxy_server")==endpoint+":"+port
assert t.get("auth_token")==token or t.get("join_params",{}).get("token_name")==token
PYAGENT
}
agent_store_token(){
  [[ -f $TMP/join-token && ! -L $TMP/join-token && ! -L $TOKEN_FILE && ! -L ${TOKEN_FILE%/*} ]] || return 1
  install -d -m 0700 "${TOKEN_FILE%/*}" || return 1
  local next
  next=$(mktemp "${TOKEN_FILE%/*}/.join-token.XXXXXX") || return 1
  if ! install -m 0600 "$TMP/join-token" "$next" || ! mv -Tf "$next" "$TOKEN_FILE"; then
    rm -f "$next" "$TMP/join-token"; return 1
  fi
  rm -f "$TMP/join-token"
  if command -v restorecon >/dev/null; then restorecon "$TOKEN_FILE" || :; fi
}
agent_retry_token(){
  pending_agent && agent_config_safe "$1" || { fail 'Not a verified pending SSH-only agent; refusing changes.'; return 1; }
  say 'Generate a fresh node enrollment token on the main cluster.'
  read_join_token || return 1
  agent_store_token || return 1
  run 'Restart Teleport agent with new token' systemctl restart teleport || return 1
  wait_agent
}
agent_archive_pending(){
  pending_agent || { fail 'Only an unfinished agent may be reset.'; return 1; }
  local endpoint backup path dest
  endpoint=$(sed -n '2p' "$STATE/deployment.pending") || return 1
  if [[ -e $CONF || -L $CONF ]]; then
    agent_config_safe "$endpoint" || { fail 'Configuration is not a verified SSH-only agent; refusing reset.'; return 1; }
  fi
  [[ ! -L $DATA && ! -L $TOKEN_FILE && ! -L ${TOKEN_FILE%/*} ]] || { fail 'Unexpected symlink; refusing reset.'; return 1; }
  # The auth backend must never be moved, even if a stale pending marker exists.
  [[ ! -e $DATA/backend && ! -L $DATA/backend ]] || { fail 'Auth backend detected; refusing agent reset.'; return 1; }
  say 'Reset unfinished agent identity and configuration? Existing data will be archived, not deleted.'
  say 'If it was already enrolled, the old resource may remain until its heartbeat expires.'
  yesno 'Archive pending agent and restart enrollment?' || return 1
  run 'Stop unfinished agent' systemctl stop teleport || return 1
  if systemctl is-active --quiet teleport; then fail 'Teleport is still active; refusing reset.'; return 1; fi
  backup=$(mktemp -d "$STATE/agent-recovery.XXXXXX") || return 1
  say "Recovery archive: $backup"
  # Move each item independently; interrupted recovery can be retried without deleting any data.
  for path in "$CONF" "$TOKEN_FILE" "$DATA"; do
    [[ -e $path ]] || continue
    case "$path" in "$CONF") dest=config.yaml;; "$TOKEN_FILE") dest=join-token;; "$DATA") dest=data;; esac
    mv -T -- "$path" "$backup/$dest" || return 1
  done
  say '[OK] Pending agent archived. Enrollment can be restarted.'
}
deployment_resume(){
  local role endpoint proxy_port
  [[ -f $STATE/deployment.pending && ! -f $STATE/role ]] || { fail 'No interrupted deployment recorded.'; return 1; }
  { IFS= read -r role && IFS= read -r endpoint; } <"$STATE/deployment.pending" || return 1
  [[ $role == cluster || $role == agent ]] && domain_ok "$endpoint" || return 1
  proxy_port=$(deployment_port) || return 1
  if [[ $role == agent ]]; then
    if [[ -e $CONF || -L $CONF ]]; then
      agent_config_safe "$endpoint" || { fail 'Existing configuration is not a verified pending SSH-only agent.'; return 1; }
      say '1 Retry existing configuration  2 Replace join token  3 Archive and restart enrollment  0 Cancel'
      choice 'Recovery [2]:' 2 3
      case "$ANSWER" in
        0) return 0;;
        2) agent_retry_token "$endpoint" || return 1
           deployment_finish agent || return 1
           say '[OK] Agent enrollment recovered.'
           ssh_offer
           return 0;;
        3) agent_archive_pending || return 1; agent_install; return $?;;
      esac
    elif [[ -e $DATA || -L $DATA ]]; then
      agent_archive_pending || return 1
      agent_install
      return $?
    fi
  fi
  if [[ ! -f $CONF ]]; then
    [[ ! -L $CONF ]] || { fail 'Unexpected configuration symlink.'; return 1; }
    say 'Configuration was not installed. Retry the original deployment; the endpoint can be corrected.'
    deps || return 1
    if [[ $role == cluster ]]; then main_install; else agent_install; fi
    return $?
  fi
  [[ ! -L $CONF ]] || { fail 'Unexpected configuration symlink.'; return 1; }
  teleport configure --test="$CONF" || return 1
  yesno "Resume $role deployment for $endpoint with existing configuration?" || return 0
  if [[ $role == cluster ]]; then
    CLUSTER=$endpoint; CLUSTER_PORT=$proxy_port
    open_proxy_port "$CLUSTER_PORT" || return 1
  fi
  run 'Enable Teleport' systemctl enable --now teleport || return 1
  if [[ $role == cluster ]]; then
    wait_cluster || return 1
  else
    wait_agent || return 1
  fi
  deployment_finish "$role" || return 1
  say '[OK] Deployment resumed.'
  ssh_offer
}
deployment_prepare(){
  local role=$1 endpoint=$2 port=${3:-443} oldrole oldendpoint oldport
  port_ok "$port" || return 1
  if [[ -f $STATE/deployment.pending ]]; then
    { IFS= read -r oldrole && IFS= read -r oldendpoint; } <"$STATE/deployment.pending" || return 1
    oldport=$(deployment_port) || return 1
    [[ $role == "$oldrole" ]] || { fail 'Interrupted deployment has a different role.'; return 1; }
    if [[ $endpoint != "$oldendpoint" || $port != "$oldport" ]]; then
      [[ ! -e $CONF && ! -L $CONF ]] || { fail 'Existing configuration prevents endpoint or port change.'; return 1; }
      if [[ -d $DATA && -n $(ls -A "$DATA") ]]; then fail 'Existing Teleport data prevents endpoint or port change.'; return 1; fi
      local pending
      pending=$(mktemp "$STATE/.pending.XXXXXX") || return 1
      printf '%s\n%s\n%s\n' "$role" "$endpoint" "$port" >"$pending" && mv -Tf "$pending" "$STATE/deployment.pending" || { rm -f "$pending"; return 1; }
    fi
    return 0
  fi
  deployment_begin "$role" "$endpoint" "$port"
}
existing_guard(){
  [[ ! -e $CONF && ! -L $CONF ]] || { fail "$CONF already exists; refusing overwrite."; return 1; }
  if [[ -d $DATA && -n $(ls -A "$DATA") ]]; then fail 'Existing Teleport data; refusing overwrite.'; return 1; fi
  if [[ -f $STATE/deployment.pending && ! -f $STATE/role ]]; then say 'Interrupted installation found; retry with the same role; endpoint may be corrected before configuration exists.'; return 0; fi
  if command -v teleport >/dev/null || systemctl cat teleport.service >/dev/null 2>&1; then fail 'Existing Teleport installation; use normal package updates or manual recovery.'; return 1; fi
}
open_proxy_port(){
  local port=${1:-443}
  port_ok "$port" || return 1
  if systemctl is-active --quiet firewalld; then
    local iface zone
    local -a zones=()
    local -A seen=()
    while read -r iface; do
      [[ -n $iface ]] || continue
      zone=$(firewall-cmd --get-zone-of-interface="$iface" 2>/dev/null) || zone=
      [[ -n $zone && $zone != 'no zone' ]] || zone=$(firewall-cmd --get-default-zone) || return 1
      if [[ -z ${seen[$zone]:-} ]]; then seen[$zone]=1; zones+=("$zone"); fi
    done < <({ ip -4 route show default; ip -6 route show default; } | awk '{for(i=1;i<NF;i++)if($i=="dev"){print $(i+1);break}}' | sort -u)
    if ((${#zones[@]}==0)); then zone=$(firewall-cmd --get-default-zone) || return 1; zones+=("$zone"); fi
    for zone in "${zones[@]}"; do
      if [[ $port == 443 ]]; then
        run "Allow HTTPS in firewalld zone $zone" firewall-cmd --zone="$zone" --add-service=https &&
        run "Persist HTTPS in $zone" firewall-cmd --permanent --zone="$zone" --add-service=https || return 1
      else
        run "Allow TCP/$port in firewalld zone $zone" firewall-cmd --zone="$zone" --add-port="$port/tcp" &&
        run "Persist TCP/$port in $zone" firewall-cmd --permanent --zone="$zone" --add-port="$port/tcp" || return 1
      fi
    done
  elif command -v ufw >/dev/null && ufw status | grep -q '^Status: active'; then
    run "Allow Teleport TCP/$port in UFW" ufw allow "$port/tcp"
  else say "Ensure TCP/$port is allowed by host/provider firewall."; fi
}
# For custom proxy ports use ACME HTTP-01 on TCP/80; built-in Teleport ACME needs 443.
open_acme_http_port(){
  # HTTP-01 renewal needs incoming TCP/80 every time, not only at issuance.
  if systemctl is-active --quiet firewalld; then
    local iface zone
    iface=$(ip -4 route show default | awk 'NR==1{for(i=1;i<NF;i++)if($i=="dev"){print $(i+1);exit}}')
    zone=$(firewall-cmd --get-zone-of-interface="$iface" 2>/dev/null || firewall-cmd --get-default-zone)
    run 'Allow HTTP-01 TCP/80 in firewalld' firewall-cmd --zone="$zone" --add-service=http &&
    run 'Persist HTTP-01 TCP/80 in firewalld' firewall-cmd --permanent --zone="$zone" --add-service=http
  elif command -v ufw >/dev/null && ufw status | grep -q '^Status: active'; then
    run 'Allow HTTP-01 TCP/80 in UFW' ufw allow 80/tcp
  else
    say 'Ensure TCP/80 is allowed by provider firewall for issuance and renewal.'
  fi
}
certbot_issue(){
  local host=$1 email=$2 unit certbot_bin hook
  open_acme_http_port || return 1
  if [[ $PM == apt ]]; then
    run 'Install certbot' env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120 install -y certbot || return 1
  else
    run 'Ensure EPEL is available for certbot' dnf -y install epel-release || return 1
    run 'Install certbot' dnf -y install certbot || return 1
  fi
  certbot_bin=$(command -v certbot) || return 1
  run 'Issue/renew TLS certificate through HTTP-01 on TCP/80' \
    "$certbot_bin" certonly --standalone --non-interactive --agree-tos --email "$email" \
      --preferred-challenges http --http-01-port 80 --keep-until-expiring -d "$host" || return 1
  [[ -r /etc/letsencrypt/live/$host/fullchain.pem && -r /etc/letsencrypt/live/$host/privkey.pem ]] ||
    { fail 'Certbot certificate files missing.'; return 1; }
  mkdir -p /etc/letsencrypt/renewal-hooks/deploy || return 1
  hook="/etc/letsencrypt/renewal-hooks/deploy/90-teleport-$host.sh"
  cat >"$hook" <<'HOOK'
#!/usr/bin/env bash
# Restart only after renewal of this Teleport certificate; unrelated renewals are ignored.
case " ${RENEWED_DOMAINS:-} " in
  *" __CLUSTER_DOMAIN__ "*) systemctl try-restart teleport;;
esac
HOOK
  sed -i "s/__CLUSTER_DOMAIN__/$host/g" "$hook" || return 1
  chmod 750 "$hook" || return 1
  if [[ $(systemctl show certbot.timer -p LoadState --value 2>/dev/null) == loaded ]]; then
    unit=certbot.timer
  elif [[ $(systemctl show certbot-renew.timer -p LoadState --value 2>/dev/null) == loaded ]]; then
    unit=certbot-renew.timer
  else
    cat >/etc/systemd/system/teleport-certbot-renew.service <<'SERVICE'
[Unit]
Description=Renew Let's Encrypt certificates used by Teleport
[Service]
Type=oneshot
ExecStart=/usr/bin/certbot renew --quiet
SERVICE
    cat >/etc/systemd/system/teleport-certbot-renew.timer <<'TIMER'
[Unit]
Description=Schedule certificate renewal for Teleport
[Timer]
OnCalendar=daily
RandomizedDelaySec=1h
Persistent=true
[Install]
WantedBy=timers.target
TIMER
    systemctl daemon-reload || return 1
    unit=teleport-certbot-renew.timer
  fi
  run "Enable certificate renewal ($unit)" systemctl enable --now "$unit" || return 1
}
wait_cluster(){
  local n
  for n in {1..45}; do
    if systemctl is-active --quiet teleport && tctl status >/dev/null 2>&1 &&
      curl -4fsS --max-time 5 --resolve "$CLUSTER:$CLUSTER_PORT:127.0.0.1" "https://$CLUSTER:$CLUSTER_PORT/webapi/ping" >/dev/null 2>&1; then return 0; fi
    sleep 2
  done
  fail 'Cluster not healthy or trusted HTTPS not ready. Check journalctl -u teleport.'
}
admin(){
  local u login
  ask_name 'Teleport administrator' admin; u=$ANSWER
  while :; do ask 'Existing Linux login [root]:'; login=${ANSWER:-root}; if [[ $login =~ ^[a-z_][a-z0-9_.-]{0,31}$ ]] && id "$login" >/dev/null 2>&1; then break; fi; say 'Enter an existing local account.'; done
  # The invitation URL is displayed only in the console, not in the log.
  tctl users add "$u" --roles=editor,access --logins="$login"
}
token_menu(){
  say 'One-hour node enrollment token. Keep it private.'
  tctl tokens add --type=node --ttl=1h --format=text
}
# Query public recursive DNS directly, bypassing NSS, /etc/hosts and local caches.
# A transport failure is distinct from a DNS response (including negative answers).
public_dns_query(){
  local resolver=$1 host=$2 rr=$3 reply status addresses transport
  for transport in +notcp +tcp; do
    reply=$(dig @"$resolver" "$host." "$rr" +time=2 +tries=1 +noall +comments +answer "$transport" 2>/dev/null) || continue
    status=$(printf '%s\n' "$reply" | sed -n 's/.*status: \([A-Z0-9_]*\),.*/\1/p' | head -n 1)
    [[ -n $status ]] || continue
    if [[ $status == NOERROR ]]; then
      addresses=$(printf '%s\n' "$reply" | awk -v rr="$rr" '$3=="IN" && $4==rr {print $5}' | sort -u | paste -sd, -)
      [[ -n $addresses ]] || status=NODATA
      printf '%s|%s\n' "$status" "$addresses"
    else
      printf '%s|\n' "$status"
    fi
    return 0
  done
  printf 'UNREACHABLE|\n'
}
dns_report(){ printf '%s\n' "$*" | tee -a "$LOG"; }
public_dns_check(){
  local host=$1 mode=$2 resolver a aaaa s4 s6 v4 v6 signature baseline='' count=0 bad=0
  domain_ok "$host" || return 1
  command -v dig >/dev/null || { fail 'Missing dig (dnsutils/bind-utils).'; return 1; }
  dns_report "Public DNS check: $host (independent of /etc/hosts)"
  for resolver in 1.1.1.1 8.8.8.8; do
    a=$(public_dns_query "$resolver" "$host" A)
    aaaa=$(public_dns_query "$resolver" "$host" AAAA)
    IFS='|' read -r s4 v4 <<<"$a"
    IFS='|' read -r s6 v6 <<<"$aaaa"
    dns_report "  $resolver A: $s4 ${v4:-} / AAAA: $s6 ${v6:-}"
    case "$s4" in NOERROR|NODATA|UNREACHABLE) ;; *) bad=1;; esac
    case "$s6" in NOERROR|NODATA|UNREACHABLE) ;; *) bad=1;; esac
    if [[ $s4 == UNREACHABLE || $s6 == UNREACHABLE ]]; then
      dns_report "  [WARN] Incomplete DNS response from $resolver."
      continue
    fi
    [[ $s4 == NOERROR || $s4 == NODATA ]] && [[ $s6 == NOERROR || $s6 == NODATA ]] || continue
    signature="$s4/$s6"
    if [[ -n $baseline && $baseline != "$signature" ]]; then
      dns_report '[WARN] Public resolvers disagree on address-family availability.'
      bad=1
    fi
    baseline=$signature
    count=$((count+1))
    if [[ $s4 != NOERROR && $s6 != NOERROR ]]; then bad=1; fi
    if [[ $mode == ipv4 && $s4 != NOERROR ]]; then
      dns_report '[ERROR] Direct Teleport mode requires a public A record.'
      bad=1
    fi
    if [[ $mode == ipv4 && $s6 == NOERROR ]]; then
      dns_report '[WARN] AAAA is published but direct Teleport listens on IPv4. Ensure IPv6 validation is served externally or remove the stale record.'
    fi
  done
  if (( bad || count == 0 )); then
    dns_report '[ERROR] Public DNS is not ready. Check records, negative-cache TTL and DNS reachability; ACME request not submitted by this attempt.'
    return 1
  fi
  dns_report '[OK] Public DNS records available. Verify every published address reaches the ACME listener.'
}
public_dns_preflight(){
  local host=$1 mode=$2
  until public_dns_check "$host" "$mode"; do
    yesno 'Retry public DNS verification (no new ACME request)?' || return 1
  done
}

# TP gateway owns TCP/443 only; independent services may use UDP/443.
gateway_cert_ready(){
  local dir=$1 host=$2 cert key cert_pub key_pub
  cert="$dir/certificates/teleport/current/fullchain.pem"
  key="$dir/certificates/teleport/current/privkey.pem"
  [[ -s $cert && -s $key ]] || return 1
  openssl x509 -in "$cert" -noout -checkend 0 >/dev/null 2>&1 || return 1
  openssl x509 -in "$cert" -noout -checkhost "$host" 2>/dev/null | grep -Fq 'does match certificate' || return 1
  cert_pub=$(openssl x509 -in "$cert" -noout -pubkey 2>/dev/null) || return 1
  key_pub=$(openssl pkey -in "$key" -pubout 2>/dev/null) || return 1
  [[ -n $cert_pub && $cert_pub == "$key_pub" ]]
}
gateway_acme_error(){
  local host=$1 invocation
  invocation=$(systemctl show -p InvocationID --value traefik.service 2>/dev/null) || return 1
  [[ $invocation =~ ^[0-9a-f]{32}$ && $invocation != 00000000000000000000000000000000 ]] || return 1
  journalctl "_SYSTEMD_INVOCATION_ID=$invocation" --no-pager -o cat 2>/dev/null |
    grep -F 'Unable to obtain ACME certificate' | grep -Fi -- "$host" | tail -n 1
}
gateway_wait_certificate(){
  local dir=$1 host=$2 n error
  for n in {1..60}; do
    if systemctl start tp-gateway-cert-sync.service >/dev/null 2>&1 && gateway_cert_ready "$dir" "$host"; then
      dns_report '[OK] ACME certificate exported; hostname, expiry and key match verified.'
      return 0
    fi
    if error=$(gateway_acme_error "$host") && [[ -n $error ]]; then
      dns_report "[ERROR] Traefik ACME failure: $error"
      fail 'Resolve the ACME error, then resume installation (menu 9).'
      return 1
    fi
    sleep 3
  done
  dns_report '[ERROR] Certificate not ready: inspect ACME and certificate-export journals below.'
  journalctl -u traefik -b -n 20 --no-pager -o cat 2>&1 | tee -a "$LOG" || :
  journalctl -u tp-gateway-cert-sync.service -b -n 15 --no-pager -o cat 2>&1 | tee -a "$LOG" || :
  fail 'ACME issuance or certificate export incomplete. Resume installation (menu 9) after resolving the error.'
}

gateway_download(){
  local version=$TRAEFIK_VERSION
  curl -fsSL --proto '=https' --proto-redir '=https' --retry 3 --connect-timeout 15 --max-time 180 "https://github.com/traefik/traefik/releases/download/v$version/traefik_v${version}_linux_amd64.tar.gz" -o "$TMP/traefik.tar.gz" || return 1
  printf '%s  %s\n' "$TRAEFIK_ARCHIVE" "$TMP/traefik.tar.gz" | sha256sum -c - || return 1
  tar -xOzf "$TMP/traefik.tar.gz" traefik >"$TMP/traefik" || return 1
  printf '%s  %s\n' "$TRAEFIK_ELF" "$TMP/traefik" | sha256sum -c -
}
gateway_running(){
  local pid
  pid=$(systemctl show -p MainPID --value traefik.service) || return 1
  [[ $pid =~ ^[1-9][0-9]*$ && /proc/$pid/exe -ef /usr/local/bin/traefik ]]
}
gateway_activate(){
  local next
  next=$(mktemp /usr/local/bin/.traefik.XXXXXXXX) || return 1
  if ! install -m 0755 "$1" "$next" || ! printf '%s  %s\n' "$2" "$next" | sha256sum -c - ||
     ! mv -Tf "$next" /usr/local/bin/traefik; then
    rm -f -- "$next"
    return 1
  fi
  systemctl restart traefik.service && wait_cluster && gateway_running
}
# Only the managed executable changes. Keep the existing unit, routes and ACME store.
gateway_change(){
  local bin=/usr/local/bin/traefik state=/var/lib/tp-gateway current wanted source previous
  local CLUSTER CLUSTER_PORT=443 site email extra
  [[ -f $state/managed && ! -L $state/managed && ! -L $state &&
     -f $STATE/role && $(<"$STATE/role") == cluster && ! -e $STATE/deployment.pending &&
     -f $bin && ! -L $bin && $(stat -c '%u:%a' "$bin") == 0:755 &&
     $(systemctl show -p FragmentPath --value traefik.service) == /etc/systemd/system/traefik.service ]] ||
    { fail 'Expected a completed TP-managed gateway.'; return 1; }
  read -r CLUSTER site email extra <"$state/managed" || return 1
  domain_ok "$CLUSTER" && [[ -n $site && -n $email && -z $extra ]] || return 1
  current=$(sha256sum "$bin") || return 1
  current=${current%% *}
  [[ $current == "$TRAEFIK_381_ELF" || $current == "$TRAEFIK_ELF" ]] ||
    { fail 'Unknown Traefik binary. Refusing replacement.'; return 1; }
  if systemctl is-active --quiet traefik.service; then
    gateway_running || { fail 'Running Traefik differs from the managed file.'; return 1; }
  elif [[ $1 != rollback ]]; then
    fail 'Managed Traefik is not running.'; return 1
  fi
  case $1 in
    update) wanted=$TRAEFIK_ELF; source=$TMP/traefik ;;
    rollback) wanted=$TRAEFIK_381_ELF; source=$state/traefik-3.8.1 ;;
    *) return 1 ;;
  esac
  if [[ $current == "$wanted" ]]; then
    gateway_running && say '[OK] Requested Traefik already running.'
    return $?
  fi
  if [[ $1 == update ]]; then
    previous=$state/traefik-3.8.1
    if [[ -e $previous || -L $previous ]]; then
      [[ -f $previous && ! -L $previous ]] && cmp -s "$bin" "$previous" ||
        { fail 'Unexpected file in Traefik backup location.'; return 1; }
    else
      install -m 0600 "$bin" "$previous" || return 1
    fi
    gateway_download || return 1
  else
    [[ -f $source && ! -L $source ]] || { fail 'No saved Traefik 3.8.1.'; return 1; }
    previous=$TMP/traefik.before
    install -m 0600 "$bin" "$previous" || return 1
  fi
  if gateway_activate "$source" "$wanted"; then
    say "[OK] Traefik $1 complete. Teleport HTTPS verified."
    return 0
  fi
  if ! cmp -s "$previous" "$bin"; then
    say '[ERROR] Activation failed. Restoring previous Traefik.'
    gateway_activate "$previous" "$current" || fail 'Recovery failed. Inspect traefik.service from the console.'
  fi
  return 1
}

gateway_prepare(){
  local host=$1 email=$2 dir=/etc/traefik state=/var/lib/tp-gateway
  domain_ok "$host" || return 1
  command -v tar >/dev/null && command -v gzip >/dev/null || { fail 'Missing tar or gzip; install prerequisites first.'; return 1; }
  if [[ -e $dir && ! -f $state/managed ]]; then fail 'Unmanaged Traefik configuration exists; refusing overwrite.'; return 1; fi
  if [[ -f $state/managed ]]; then
    local old_host old_site old_email extra pending_role pending_host
    read -r old_host old_site old_email extra <"$state/managed" || return 1
    [[ -z $extra && $old_host == "$host" && $old_email == "$email" ]] || { fail 'Gateway was initialized with different host or email; reuse the original values.'; return 1; }
    if [[ $old_site != - ]]; then
      # An unfinished cluster may drop its previously selected optional website.
      [[ ! -e $CONF && ! -L $CONF && ! -e $STATE/role && -f $STATE/deployment.pending ]] || { fail 'Existing gateway website differs; refusing to alter a configured cluster.'; return 1; }
      { IFS= read -r pending_role && IFS= read -r pending_host; } <"$STATE/deployment.pending" || return 1
      [[ $pending_role == cluster && $pending_host == "$host" ]] || return 1
      if [[ -f /etc/systemd/system/tp-gateway-site.service ]]; then
        run 'Stop optional website' systemctl disable --now tp-gateway-site.service || return 1
      fi
      printf '%s - %s\n' "$host" "$email" >"$state/managed" || return 1
    fi
  else
    [[ -z $(ss -Hlt '( sport = :443 or sport = :10443 )') ]] || { fail 'TCP/443 or 10443 is occupied.'; return 1; }
    [[ ! -e /usr/local/bin/traefik && ! -e /etc/systemd/system/traefik.service ]] || { fail 'Existing Traefik installation; refusing overwrite.'; return 1; }
    install -d -m 0700 "$state" || return 1
    printf '%s - %s\n' "$host" "$email" >"$state/managed" || return 1
  fi
  install -d -m 0755 "$dir" "$dir/dynamic" "$dir/certificates" /usr/local/lib/tp-gateway || return 1
  install -d -m 0700 "$dir/consumers.d" "$dir/hooks.d" || return 1
  gateway_download || return 1
  install -C -m 0755 "$TMP/traefik" /usr/local/bin/traefik || return 1
  cat >"$TMP/cert-sync.py" <<'TP_CERT_SYNC_PY'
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
TP_CERT_SYNC_PY
  install -m 0755 "$TMP/cert-sync.py" /usr/local/lib/tp-gateway/cert-sync.py || return 1
  cat >"$TMP/register.py" <<'TP_CERT_REGISTER_PY'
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
TP_CERT_REGISTER_PY
  install -m 0755 "$TMP/register.py" /usr/local/sbin/tp-gateway-cert || return 1
  [[ -e $state/acme.json ]] || install -m 0600 /dev/null "$state/acme.json" || return 1
  # JSON is a valid YAML subset; avoid interpolation of YAML or rule syntax.
  python3 -I - "$host" "$email" "$dir" <<'TP_GATEWAY_CONFIG' || return 1
import json, os, sys, tempfile
from pathlib import Path
host, email, path = sys.argv[1:]
root = Path(path)
def write(path, obj):
    fd, name = tempfile.mkstemp(dir=path.parent, prefix=".tp-")
    with os.fdopen(fd, "w") as f:
        json.dump(obj, f, indent=2)
    os.replace(name, path)
q = chr(96)
host_rule = f"Host({q}{host}{q})"
write(root/"traefik.yml", {
    "entryPoints":{"websecure":{"address":":443"}},
    "providers":{"file":{"directory":"/etc/traefik/dynamic","watch":True}},
    "certificatesResolvers":{"public":{"acme":{"email":email,
        "storage":"/var/lib/tp-gateway/acme.json","tlsChallenge":{}}}},
    "log":{"level":"INFO"}})
# Reserve native Teleport paths only. Root and unrelated paths belong to the site.
paths = r"^/(web|webapi|scripts|enterprise|workload-identity)(/|$)|^/v[0-9]+/(web|webapi|scripts|enterprise|workload-identity|\.well-known)(/|$)|^/\.well-known/(jwks\.json|openid-configuration)$"
write(root/"dynamic"/"teleport.yml", {"http":{
    "routers":{"tp-web":{"rule":host_rule+f" && PathRegexp({q}{paths}{q})",
        "entryPoints":["websecure"],"service":"tp","priority":1000,
        "tls":{"certResolver":"public"}}},
    "services":{"tp":{"loadBalancer":{"servers":[{"url":"https://127.0.0.1:10443"}],
        "serversTransport":"tp-verified","passHostHeader":True}}},
    "serversTransports":{"tp-verified":{"serverName":host}}}})
(root/"dynamic"/"website.yml").unlink(missing_ok=True)
write(root/"consumers.d"/"teleport.json", {"domain":host,"group":"root","resolver":"public"})
TP_GATEWAY_CONFIG
  cat >"$dir/hooks.d/teleport" <<'TP_HOOK'
#!/bin/sh
if systemctl is-active --quiet teleport.service; then
    systemctl restart teleport.service
fi
TP_HOOK
  chmod 0700 "$dir/hooks.d/teleport" || return 1
  cat >/etc/systemd/system/traefik.service <<'TP_UNIT'
[Unit]
Description=TP TLS gateway (TCP only)
After=network-online.target
Wants=network-online.target
[Service]
ExecStart=/usr/local/bin/traefik --configFile=/etc/traefik/traefik.yml
Restart=on-failure
RestartSec=3
NoNewPrivileges=true
ProtectHome=true
ProtectSystem=strict
ReadWritePaths=/var/lib/tp-gateway
PrivateTmp=true
[Install]
WantedBy=multi-user.target
TP_UNIT
  cat >/etc/systemd/system/tp-gateway-cert-sync.service <<'TP_UNIT'
[Unit]
Description=Export Traefik ACME certificates to registered consumers
[Service]
Type=oneshot
ExecStart=/usr/bin/python3 -I /usr/local/lib/tp-gateway/cert-sync.py
UMask=0077
TP_UNIT
  cat >/etc/systemd/system/tp-gateway-cert-sync.path <<'TP_UNIT'
[Unit]
Description=Watch Traefik ACME storage
[Path]
PathChanged=/var/lib/tp-gateway/acme.json
Unit=tp-gateway-cert-sync.service
[Install]
WantedBy=multi-user.target
TP_UNIT
  cat >/etc/systemd/system/tp-gateway-cert-sync.timer <<'TP_UNIT'
[Unit]
Description=Retry pending certificate export
[Timer]
OnBootSec=30s
OnUnitInactiveSec=2min
Unit=tp-gateway-cert-sync.service
[Install]
WantedBy=timers.target
TP_UNIT
  systemctl daemon-reload || return 1
  open_proxy_port 443 || return 1
  local was_active=0
  if systemctl is-active --quiet traefik.service; then was_active=1; fi
  run 'Start Traefik HTTPS gateway' systemctl enable --now traefik.service || return 1
  run 'Enable certificate synchronization' systemctl enable --now tp-gateway-cert-sync.path tp-gateway-cert-sync.timer || return 1
  # enable --now does not restart an already running failed ACME resolver.
  # Only an unfinished deployment enters gateway_prepare; retain ACME storage.
  if ((was_active)); then
    systemctl start tp-gateway-cert-sync.service >/dev/null 2>&1 || :
    if ! gateway_running || ! gateway_cert_ready "$dir" "$host"; then
      run 'Restart managed Traefik for resumed deployment' systemctl restart traefik.service || return 1
    fi
  fi
  gateway_wait_certificate "$dir" "$host"
}

main_install(){
  existing_guard || return 1
  ask_domain 'Cluster FQDN (public DNS points to this host):'; CLUSTER=$ANSWER
  ask_node_name "$(hostname -s)"; local node=$ANSWER email cert key mode
  local gateway=0 listen_host=0.0.0.0 listen_port
  if yesno 'Install shared Traefik TCP/443 gateway (ACME without port 80)?'; then
    gateway=1; CLUSTER_PORT=443; listen_host=127.0.0.1; listen_port=10443
  else
    [[ ! -f /var/lib/tp-gateway/managed ]] || { fail 'Existing managed gateway; choose gateway mode to resume.'; return 1; }
    ask_proxy_port 443; CLUSTER_PORT=$ANSWER; listen_port=$CLUSTER_PORT
  fi
  if ((gateway)); then
    say 'Traefik owns public TCP/443 and obtains the ACME certificate first.'
    say 'Teleport will use the exported PEM on 127.0.0.1:10443; UDP/443 remains free.'
    say 'Teleport web UI: /web/. Root / is reserved for an independent website.'
  else
    say "Teleport will listen on TCP/$CLUSTER_PORT; TCP/443 stays untouched when another port is selected."
  fi
  if ((gateway)); then
    mode=4
  elif [[ $CLUSTER_PORT == 443 ]]; then
    say 'TLS: 1 built-in ACME (443 only)  2 existing PEM  3 certbot HTTP-01 (80/tcp)'
    choice 'Certificate source [1]:' 1 3; mode=$ANSWER
  else
    say 'Built-in Teleport ACME requires public TCP/443 and is unavailable on custom ports.'
    say 'TLS: 1 certbot HTTP-01 (80/tcp, automatic renewal)  2 existing PEM'
    choice 'Certificate source [1]:' 1 2; mode=$ANSWER
    [[ $mode != 1 ]] || mode=3
  fi
  [[ $mode != 0 ]] || return 0
  if [[ $mode == 1 || $mode == 3 || $mode == 4 ]]; then
    while :; do ask 'ACME email:'; [[ $ANSWER =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] && { email=$ANSWER; break; }; say 'Invalid email.'; done
  else
    while :; do ask 'Absolute fullchain PEM path:'; cert=$ANSWER; [[ $cert == /* && -r $cert ]] && break; say 'File not readable.'; done
    while :; do ask 'Absolute private key PEM path:'; key=$ANSWER; [[ $key == /* && -r $key ]] && break; say 'File not readable.'; done
    openssl x509 -in "$cert" -noout -checkhost "$CLUSTER" | grep -q "does match certificate" || { fail "Certificate does not match $CLUSTER"; return 1; }
  fi
  if (( ! gateway )); then
    [[ -z $(ss -Hlt "( sport = :$CLUSTER_PORT )") ]] || { fail "TCP $CLUSTER_PORT is already in use."; return 1; }
  fi
  if [[ $mode == 3 ]]; then
    [[ -z $(ss -Hlt '( sport = :80 )') ]] || { fail 'TCP/80 is occupied: certbot standalone HTTP-01 cannot issue or renew. Use existing PEM certificates.'; return 1; }
    say 'Certbot HTTP-01 requires TCP/80 reachable from the Internet for issuance and renewal.'
  fi
  if ((gateway)); then
    public_dns_preflight "$CLUSTER" dual || return 1
  elif [[ $mode == 1 || $mode == 3 ]]; then
    public_dns_preflight "$CLUSTER" ipv4 || return 1
  else
    getent ahosts "$CLUSTER" || { fail 'Cluster domain does not resolve.'; return 1; }
  fi
  time_check || return 1
  yesno "Install cluster $CLUSTER:$CLUSTER_PORT with node $node?" || return 0
  deployment_prepare cluster "$CLUSTER" "$CLUSTER_PORT" || return 1
  if ((gateway)); then
    say 'Phase 1: install Traefik and obtain its ACME certificate.'
    gateway_prepare "$CLUSTER" "$email" || return 1
    cert=/etc/traefik/certificates/teleport/current/fullchain.pem
    key=/etc/traefik/certificates/teleport/current/privkey.pem
    say 'Phase 2: install Teleport using the Traefik certificate.'
  fi
  install_package || return 1
  if [[ $mode == 3 ]]; then
    certbot_issue "$CLUSTER" "$email" || return 1
    cert="/etc/letsencrypt/live/$CLUSTER/fullchain.pem"
    key="/etc/letsencrypt/live/$CLUSTER/privkey.pem"
  fi
  local -a args=(configure --cluster-name="$CLUSTER" --public-addr="$CLUSTER:$CLUSTER_PORT" --roles=auth,proxy,node -o stdout)
  if [[ $mode == 1 ]]; then args+=(--acme --acme-email="$email"); else args+=(--cert-file="$cert" --key-file="$key"); fi
  teleport "${args[@]}" >"$TMP/cluster.yaml" || return 1
  # Use PyYAML from the distribution to edit structured configuration.
  python3 -I - "$TMP/cluster.yaml" "$node" "$CLUSTER" "$CLUSTER_PORT" "$listen_host" "$listen_port" <<'PY' || return 1
import sys,yaml
p,node,host,port,listen_host,listen_port=sys.argv[1:]
with open(p) as f: c=yaml.safe_load(f)
c.setdefault('teleport',{})['nodename']=node
c.setdefault('auth_service',{})['listen_addr']='127.0.0.1:3025'
c['auth_service']['proxy_listener_mode']='multiplex'
c.setdefault('ssh_service',{})['listen_addr']='127.0.0.1:3022'
c.setdefault('proxy_service',{})['web_listen_addr']=listen_host+':'+listen_port
c['proxy_service']['public_addr']=host+':'+port
with open(p,'w') as f: yaml.safe_dump(c,f,sort_keys=False)
PY
  [[ ! -e $CONF ]] || { fail 'Package created a configuration; inspect manually.'; return 1; }
  teleport configure --test="$TMP/cluster.yaml" || return 1
  install -m 0600 "$TMP/cluster.yaml" "$CONF" || return 1
  if command -v restorecon >/dev/null; then restorecon "$CONF" || :; fi
  open_proxy_port "$CLUSTER_PORT" || return 1
  run 'Enable Teleport' systemctl enable --now teleport || return 1
  wait_cluster || return 1
  deployment_finish cluster || return 1
  if ((gateway)); then say "[OK] Cluster ready: https://$CLUSTER/web/"; else say "[OK] Cluster ready: https://$CLUSTER:$CLUSTER_PORT"; fi
  say "Use: tsh --proxy=$CLUSTER:$CLUSTER_PORT login"
  yesno 'Create administrator now?' && admin || :
  yesno 'Create enrollment token now?' && token_menu || :
  ssh_offer
}
agent_install(){
  if pending_agent && { [[ -e $CONF || -L $CONF || -L $DATA ]] || [[ -d $DATA && -n $(ls -A "$DATA") ]]; }; then
    deployment_resume
    return $?
  fi
  existing_guard || return 1
  ask_domain 'Main cluster FQDN:'; local proxy=$ANSWER node proxy_port
  ask_proxy_port 443; proxy_port=$ANSWER
  ask_node_name "$(hostname -s)"; node=$ANSWER
  curl -fsS --max-time 15 "https://$proxy:$proxy_port/webapi/ping" >"$TMP/ping.json" || { fail 'Trusted HTTPS to cluster unavailable.'; return 1; }
  local cluster_version repo_version
  cluster_version=$(python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("server_version", ""))' <"$TMP/ping.json") || return 1
  repo_probe || return 1
  repo_fetch "$BASE/current-release.txt" "$TMP/current-release.txt" || return 1
  repo_version=$(cat "$TMP/current-release.txt") || return 1
  cluster_version=$(printf '%s' "$cluster_version" | sed 's/^v//')
  repo_version=$(printf '%s' "$repo_version" | sed -E 's/^(teleport-v|v)//')
  if [[ ! $cluster_version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || ! $repo_version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then fail 'Could not verify cluster and repository versions.'; return 1; fi
  if [[ ${cluster_version%%.*} != ${repo_version%%.*} ]]; then fail "Cluster $cluster_version and repository $repo_version have different major versions. Align them before joining."; return 1; fi
  say "Cluster version: $cluster_version; repository version: $repo_version"
  say 'Enter a short-lived node token generated on the main server.'
  read_join_token || return 1
  time_check || return 1
  yesno "Join $proxy:$proxy_port as $node?" || return 0
  deployment_prepare agent "$proxy" "$proxy_port" || return 1
  install_package || return 1
  agent_store_token || return 1
  teleport node configure --output="file://$TMP/agent.yaml" --proxy="$proxy:$proxy_port" --token="$TOKEN_FILE" >/dev/null || return 1
  python3 -I - "$TMP/agent.yaml" "$node" <<'PY' || return 1
import sys,yaml
p,node=sys.argv[1:]
with open(p) as f:c=yaml.safe_load(f)
c.setdefault('teleport',{})['nodename']=node
with open(p,'w') as f:yaml.safe_dump(c,f,sort_keys=False)
PY
  [[ ! -e $CONF ]] || return 1
  teleport configure --test="$TMP/agent.yaml" || return 1
  install -m 0600 "$TMP/agent.yaml" "$CONF" || return 1
  if command -v restorecon >/dev/null; then restorecon "$CONF" "$TOKEN_FILE" || :; fi
  run 'Enable Teleport agent' systemctl enable --now teleport || return 1
  if ! wait_agent; then
    say 'Use menu 2 or 9 to replace the token or archive the unfinished agent and retry.'
    return 1
  fi
  deployment_finish agent || return 1
  say '[OK] Agent readiness confirmed by Auth Service heartbeat.'
  say 'Verify node visibility with tctl nodes ls on the main cluster.'
  say 'No inbound SSH port has been opened.'
  ssh_offer
}
# OpenSSH lockdown is opt-in, reversible, and never changes Teleport ports.
ssh_state(){ printf '%s/openssh-backup\n' "$STATE"; }
ssh_units(){
  local u name
  for u in ssh.socket sshd.socket ssh.service sshd.service; do
    name=$(systemctl show "$u" -p Id --value 2>/dev/null) || continue
    case "$(systemctl show "$u" -p LoadState --value 2>/dev/null)" in loaded|masked) :;; *) continue;; esac
    [[ $name =~ ^(ssh|sshd)\.(service|socket)$ ]] && printf '%s\n' "$name"
  done | awk '!seen[$0]++'
}
ssh_ports(){
  local bin
  bin=$(command -v sshd || :) 
  [[ -n $bin ]] || { [[ ! -x /usr/sbin/sshd ]] || bin=/usr/sbin/sshd; }
  if [[ -n $bin ]]; then "$bin" -T 2>/dev/null | awk '$1=="port"{print $2}' || :; fi
  # Include actual OpenSSH listeners, including systemd socket activation.
  ss -Hltpn | awk '/"sshd"/{n=split($4,a,":");print a[n]}'
  local u
  for u in ssh.socket sshd.socket; do
    [[ $(systemctl show "$u" -p LoadState --value 2>/dev/null) == loaded ]] || continue
    systemctl show "$u" -p Listen --value | grep -oE ':[0-9]+ \(Stream\)|^[0-9]+ \(Stream\)' | grep -oE '[0-9]+' || :
  done
}
# Own a marked block in UFW's before-input chain, ahead of user rules.
# No user rules are removed or rewritten. Restore removes only our block.
ufw_ipv6(){
  [[ -d /proc/sys/net/ipv6 ]] && grep -Eq '^[[:space:]]*IPV6=yes([[:space:]]|$)' /etc/default/ufw &&
    [[ $(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 1) == 0 ]]
}
ufw_edit(){
  python3 -I - "$@" <<'PYUFW'
import os, re, stat, sys, tempfile
from pathlib import Path
action, filename, chain, *ports = sys.argv[1:]
p = Path(filename)
if p.is_symlink() or not p.is_file():
    sys.exit("Unexpected UFW rules file: " + filename)
original = p.read_text()
begin = "# BEGIN TELEPORT-DEPLOY OPENSSH"
end = "# END TELEPORT-DEPLOY OPENSSH"
if action in ("remove", "ensure"):
    # Remove only our marker lines and exact tagged rules, not administrator edits.
    owned = re.compile(r"^-A (?:ufw|ufw6)-before-input -p tcp -m tcp --dport [0-9]+(?: -m conntrack --ctstate NEW)? -m comment --comment teleport-deploy-openssh -j DROP$")
    lines = original.splitlines(keepends=True)
    updated = "".join(line for line in lines if line.rstrip("\r\n") not in (begin, end) and not owned.fullmatch(line.rstrip("\r\n")))
    if action == "remove" and updated == original:
        sys.exit(0)
    if action == "ensure":
        original_for_compare = original
        original = updated
if action != "remove":
    if begin in original or end in original or "teleport-deploy-openssh" in original:
        sys.exit("Managed UFW block already exists: " + filename)
    if not ports or not all(v.isdigit() and 0 < int(v) <= 65535 for v in ports):
        sys.exit("Invalid ports")
    lines = original.splitlines(keepends=True)
    start = next((i for i, line in enumerate(lines) if line.strip() == "*filter"), None)
    if start is None:
        sys.exit("Missing filter table")
    finish = next((i for i in range(start+1,len(lines)) if lines[i].strip() == "COMMIT"), None)
    if finish is None or not any(line.startswith(":"+chain+" ") for line in lines[start+1:finish]):
        sys.exit("Missing UFW before-input chain")
    # Place after chain declarations, before any filter rules.
    pos = next((i for i in range(start+1,finish) if lines[i].lstrip().startswith(("-A ","-I "))), finish)
    block = begin+"\n"+"".join("-A "+chain+" -p tcp -m tcp --dport "+v+" -m conntrack --ctstate NEW -m comment --comment teleport-deploy-openssh -j DROP\n" for v in ports)+end+"\n"
    lines.insert(pos, block)
    updated = "".join(lines)
if updated == locals().get("original_for_compare", original):
    sys.exit(0)
st = p.stat()
fd, name = tempfile.mkstemp(prefix=".teleport-ufw-", dir=p.parent)
try:
    with os.fdopen(fd,"w") as f:
        f.write(updated)
        f.flush()
        os.fsync(f.fileno())
        os.fchown(f.fileno(),st.st_uid,st.st_gid)
        os.fchmod(f.fileno(),stat.S_IMODE(st.st_mode))
    os.replace(name,p)
finally:
    if os.path.exists(name):
        os.unlink(name)
PYUFW
}
ufw_verify_chain(){
  local tool=$1 chain=$2; shift 2
  local rules port line i=0
  rules=$("$tool" -S "$chain") || return 1
  local -a actual=()
  mapfile -t actual < <(printf '%s\n' "$rules" | grep -F -- "-A $chain " || :)
  for port in "$@"; do
    line=${actual[i]:-}
    [[ $line == "-A $chain -p tcp -m tcp --dport $port -m conntrack --ctstate NEW -m comment --comment teleport-deploy-openssh -j DROP" || $line == "-A $chain -p tcp -m tcp --dport $port -m conntrack --ctstate NEW -m comment --comment \"teleport-deploy-openssh\" -j DROP" ]] || { fail "UFW priority block not verified for TCP $port ($chain)."; return 1; }
    i=$((i+1))
  done
}
ssh_note(){ say "$*"; printf '%s %s\n' "$(date -Is)" "$*" >>"$LOG" || :; }
ssh_journal(){
  local file=$1 entry tmp
  shift
  local -a missing=()
  [[ -f $file ]] || return 1
  for entry in "$@"; do
    if ! grep -Fxq -- "$entry" "$file"; then missing+=("$entry"); fi
  done
  ((${#missing[@]})) || return 0
  # Persist a whole batch of intents before any firewall mutation.
  # Atomic rename prevents partial journal lines after an interrupted write.
  tmp=$(mktemp "$file.new.XXXXXX") || return 1
  if ! { cat "$file" >"$tmp" && printf '%s\n' "${missing[@]}" >>"$tmp" &&
         sync "$tmp" && mv -f "$tmp" "$file" && sync "$(dirname "$file")"; }; then
    rm -f "$tmp"; return 1
  fi
}
ssh_phase(){
  local backup=$1 value=$2
  printf '%s\n' "$value" >"$backup/phase.new" &&
    sync "$backup/phase.new" &&
    mv -f "$backup/phase.new" "$backup/phase" && sync "$backup"
}
ufw_lockdown(){
  local backup=$1; shift
  local file chain tool before after need_reload=0
  [[ -f $backup/ufw.managed ]] || : >"$backup/ufw.managed" || return 1
  for file in /etc/ufw/before.rules /etc/ufw/before6.rules; do
    if [[ $file == */before6.rules ]]; then
      ufw_ipv6 || continue
      chain=ufw6-before-input; tool=ip6tables
    else chain=ufw-before-input; tool=iptables; fi
    if ! grep -Fxq "$file" "$backup/ufw.managed"; then
      if grep -Eq 'TELEPORT-DEPLOY OPENSSH|teleport-deploy-openssh' "$file"; then
        fail "Unowned UFW block in $file; manual review required."; return 1
      fi
      [[ -e $backup/$(basename "$file") ]] || cp -a "$file" "$backup/$(basename "$file")" || return 1
      ssh_journal "$backup/ufw.managed" "$file" || return 1
    fi
    before=$(sha256sum "$file") || return 1
    ufw_edit ensure "$file" "$chain" "$@" || return 1
    after=$(sha256sum "$file") || return 1
    [[ $before == "$after" ]] || need_reload=1
    if ! ufw_verify_chain "$tool" "$chain" "$@" >/dev/null 2>&1; then need_reload=1; fi
  done
  if ((need_reload)); then
    ssh_note '[UFW] Loading IPv4/IPv6 rules once'
    ufw reload || return 1
  else ssh_note '[UFW] Rules already applied; no reload'; fi
  ufw_verify_chain iptables ufw-before-input "$@" || return 1
  if ufw_ipv6; then ufw_verify_chain ip6tables ufw6-before-input "$@" || return 1; fi
  ssh_note '[OK] UFW priority blocks verified; existing user rules preserved.'
}
# One inventory per scope, no per-rule query process. Active/default zones first.
fw_snapshot(){
  local scope=$1 raw
  local -a opts=()
  [[ $scope != permanent ]] || opts+=(--permanent)
  raw=$(firewall-cmd "${opts[@]}" --list-all-zones) || return 1
  printf '%s\n' "$raw" | awk -v scope="$scope" '
    /^[^[:space:]]/ {z=$1; rank=($0~/\(.*(active|default).*\)/?0:1); rich=0; n++; print scope,z,rank,"zone","-"; next}
    /^[[:space:]]+services:/ {rich=0; for(i=2;i<=NF;i++) print scope,z,rank,"service",$i; next}
    /^[[:space:]]+ports:/ {rich=0; for(i=2;i<=NF;i++) print scope,z,rank,"port",$i; next}
    /^[[:space:]]+rich rules:/ {rich=1; next}
    rich && /^[[:space:]]+rule priority="-100" port port="[0-9]+" protocol="tcp" reject[[:space:]]*$/ {
      p=$4; gsub(/[^0-9]/,"",p); print scope,z,rank,"reject",p
    }
    END {if(!n) exit 1}'
}
fw_rule(){ printf 'rule priority="-100" port port="%s" protocol="tcp" reject' "$1"; }
fw_apply(){
  local backup=$1; shift
  local snapshot scope zone rank kind value port
  local -A present=()
  local -a zones=() opts=() adds=() removes=() journal=()
  local remove_ssh
  snapshot=$(fw_snapshot runtime && fw_snapshot permanent) || return 1
  while read -r scope zone rank kind value; do
    [[ -n $scope && $zone =~ ^[a-zA-Z0-9_-]+$ ]] || return 1
    present["$scope $zone $kind $value"]=1
    if [[ $kind == zone ]]; then zones+=("$rank $zone $scope"); fi
  done <<<"$snapshot"
  local total=${#zones[@]} index=0
  while read -r rank zone scope; do
    index=$((index+1))
    opts=("--zone=$zone"); [[ $scope != permanent ]] || opts+=(--permanent)
    adds=(); removes=(); journal=(); remove_ssh=0
    ssh_note "[firewalld $index/$total] $zone ($scope)"
    for port in "$@"; do
      if [[ ! ${present["$scope $zone reject $port"]+yes} ]]; then
        journal+=("rich $zone $port $scope")
        adds+=("--add-rich-rule=$(fw_rule "$port")")
      fi
      if [[ ${present["$scope $zone port $port/tcp"]+yes} ]]; then
        journal+=("firewalld $zone $port $scope")
        removes+=("--remove-port=$port/tcp")
      fi
    done
    # Firewalld SSH service is independent of the sshd configured port.
    # Remove it from every zone (runtime and permanent), even for custom ports.
    if [[ ${present["$scope $zone service ssh"]+yes} ]]; then
      journal+=("firewalld $zone service:ssh $scope"); remove_ssh=1
    fi
    if ((${#journal[@]}==0)); then continue; fi
    ssh_journal "$backup/firewall" "${journal[@]}" || return 1
    if ((${#adds[@]})); then firewall-cmd "${opts[@]}" "${adds[@]}" || return 1; fi
    if ((remove_ssh)); then firewall-cmd "${opts[@]}" --remove-service=ssh || return 1; fi
    if ((${#removes[@]})); then firewall-cmd "${opts[@]}" "${removes[@]}" || return 1; fi
  done < <(printf '%s\n' "${zones[@]}" | sort -k1,1n -k2,2 -k3,3r)
  fw_verify "$@" || return 1
  ssh_note '[OK] All firewalld zones verified (runtime and permanent).'
  ssh_note 'Custom higher-priority rules, policies, direct rules and provider firewalls are outside this verification.'
}
fw_verify(){
  local snapshot scope zone rank kind value port key
  local -A present=()
  local -a zones=()
  snapshot=$(fw_snapshot runtime && fw_snapshot permanent) || return 1
  while read -r scope zone rank kind value; do
    present["$scope $zone $kind $value"]=1
    [[ $kind != zone ]] || zones+=("$scope $zone")
  done <<<"$snapshot"
  for key in "${zones[@]}"; do
    for port in "$@"; do
      if [[ ! ${present["$key reject $port"]+yes} || ${present["$key port $port/tcp"]+yes} ]]; then
        fail "Firewalld verification failed: $key TCP $port"; return 1
      fi
    done
    if [[ ${present["$key service ssh"]+yes} ]]; then
      fail "Firewalld verification failed: $key SSH service allowed"; return 1
    fi
  done
}
# Restore journaled changes only; do not overwrite unrelated rules or reload firewalld.
fw_restore(){
  local journal=$1 snapshot scope zone rank kind value port key item
  local -A present=() wanted=() pairs=()
  local -a opts=() services=() ports=() rejects=()
  [[ -s $journal ]] || return 0
  if grep -Eq '^(rich|firewalld) ' "$journal"; then
    snapshot=$(fw_snapshot runtime && fw_snapshot permanent) || return 1
    while read -r scope zone rank kind value; do present["$scope $zone $kind $value"]=1; done <<<"$snapshot"
    while read -r kind zone port scope; do
      case "$kind" in rich|firewalld)
        [[ $zone =~ ^[a-zA-Z0-9_-]+$ && $scope =~ ^(runtime|permanent)$ ]] || return 1
        [[ $port =~ ^[0-9]+$ || ( $kind == firewalld && $port == service:ssh ) ]] || return 1
        [[ ${present["$scope $zone zone -"]+yes} ]] || { fail "Missing saved zone: $zone ($scope)"; return 1; }
        wanted["$scope $zone $kind $port"]=1; pairs["$scope $zone"]=1;;
      esac
    done <"$journal"
    for key in "${!pairs[@]}"; do
      read -r scope zone <<<"$key"
      opts=("--zone=$zone"); [[ $scope != permanent ]] || opts+=(--permanent)
      services=(); ports=(); rejects=()
      ssh_note "[Restore firewalld] $zone ($scope)"
      for item in "${!wanted[@]}"; do
        [[ $item == "$key "* ]] || continue
        read -r _ _ kind port <<<"$item"
        if [[ $kind == rich ]]; then
          [[ ! ${present["$key reject $port"]+yes} ]] || rejects+=("--remove-rich-rule=$(fw_rule "$port")")
        elif [[ $port == service:ssh ]]; then
          [[ ${present["$key service ssh"]+yes} ]] || services+=(--add-service=ssh)
        else
          [[ ${present["$key port $port/tcp"]+yes} ]] || ports+=("--add-port=$port/tcp")
        fi
      done
      if ((${#services[@]})); then firewall-cmd "${opts[@]}" "${services[@]}" || return 1; fi
      if ((${#ports[@]})); then firewall-cmd "${opts[@]}" "${ports[@]}" || return 1; fi
      if ((${#rejects[@]})); then firewall-cmd "${opts[@]}" "${rejects[@]}" || return 1; fi
    done
    snapshot=$(fw_snapshot runtime && fw_snapshot permanent) || return 1
    present=()
    while read -r scope zone rank kind value; do present["$scope $zone $kind $value"]=1; done <<<"$snapshot"
    for item in "${!wanted[@]}"; do
      read -r scope zone kind port <<<"$item"; key="$scope $zone"
      case "$kind:$port" in
        rich:*) [[ ! ${present["$key reject $port"]+yes} ]] || return 1;;
        firewalld:service:ssh) [[ ${present["$key service ssh"]+yes} ]] || return 1;;
        firewalld:*) [[ ${present["$key port $port/tcp"]+yes} ]] || return 1;;
      esac
    done
  fi
  while read -r kind zone port scope; do
    if [[ $kind == ufw ]]; then ufw delete deny in proto tcp to any port "$port" || return 1; fi
  done <"$journal"
  return 0
}
ufw_restore_snapshot(){
  local backup=$1 file
  if [[ -f $backup/ufw.managed ]]; then
    while IFS= read -r file; do
      case "$file" in /etc/ufw/before.rules|/etc/ufw/before6.rules) :;; *) return 1;; esac
      ufw_edit remove "$file" unused || return 1
    done <"$backup/ufw.managed"
    ufw reload || return 1
    return 0
  fi
  # Compatibility with backups created by versions <= 2.2.1.
  [[ -f $backup/ufw.before ]] || return 0
  if [[ -f $backup/ufw.after ]] && ! sha256sum -c "$backup/ufw.after" >/dev/null 2>&1; then
    fail "Legacy UFW backup differs from current rules. Manual merge required: $backup"
    return 1
  fi
  cp -a "$backup/user.rules" /etc/ufw/user.rules && cp -a "$backup/user6.rules" /etc/ufw/user6.rules && ufw reload
}
ssh_restore(){
  local backup u enabled active kind zone port scope
  backup=$(ssh_state)
  [[ -f $backup/units ]] || { say 'No OpenSSH changes saved by this installer.'; return 0; }
  local failed=0
  ufw_restore_snapshot "$backup" || failed=1
  if [[ -f $backup/firewall ]]; then
    fw_restore "$backup/firewall" || failed=1
  fi
  if ((failed)); then fail "Firewall restore incomplete. Backup retained: $backup"; return 1; fi
  # Restore enablement first, then the original running state.
  while read -r u enabled active; do
    if [[ $(systemctl is-enabled "$u" 2>/dev/null || :) == masked ]]; then systemctl unmask "$u" || failed=1; fi
    case "$enabled" in
      enabled) systemctl enable "$u" || failed=1;;
      enabled-runtime) systemctl enable --runtime "$u" || failed=1;;
      disabled|static|indirect|generated|alias) :;;
      *) say "Unexpected original state for $u: $enabled"; failed=1;;
    esac
  done <"$backup/units"
  while read -r u enabled active; do
    [[ $active != active ]] || systemctl start "$u" || failed=1
  done <"$backup/units"
  if ((failed)); then fail "Restore incomplete. Backup retained: $backup"; return 1; fi
  while read -r u enabled active; do
    if [[ $(systemctl is-enabled "$u" 2>/dev/null || :) != "$enabled" ||
          $(systemctl is-active "$u" 2>/dev/null || :) != "$active" ]]; then
      fail "Original systemd state not verified for $u. Backup retained."; return 1
    fi
  done <"$backup/units"
  rm -rf -- "$backup" || return 1
  say '[OK] Saved OpenSSH service and owned firewall settings restored.'
  say 'Manual or pre-existing firewall rules were not removed.'
}
ssh_ready(){
  systemctl is-active --quiet teleport || { fail 'Teleport is not running.'; return 1; }
  [[ -f $STATE/role ]] || { fail 'No successful deployment recorded by this installer.'; return 1; }
  local role; role=$(cat "$STATE/role") || return 1
  case "$role" in
    cluster) tctl status >/dev/null 2>&1 || { fail 'Teleport Auth Service is not healthy.'; return 1; };;
    agent) wait_agent || return 1; say 'Confirm the node is registered in the cluster (tctl nodes ls).';;
    *) fail 'Unknown deployment role.'; return 1;;
  esac
  say 'Test an actual NEW Teleport SSH session to this node from your workstation.'
  say 'Keep the VNC console available. This does not disable Teleport SSH.'
  yesno 'Confirmed working Teleport SSH login and VNC recovery?'
}
ssh_restore_guarded(){
  local backup rc=0
  backup=$(ssh_state)
  # A second Ctrl+C must not interrupt recovery.
  trap '' INT TERM
  if [[ -f $backup/units ]]; then ssh_phase "$backup" restoring || rc=1; fi
  if ((rc==0)); then ssh_restore || rc=$?; fi
  trap 'exit 130' INT; trap 'exit 143' TERM
  SSH_PENDING=0
  return "$rc"
}
ssh_lockdown(){
  local backup u enabled active port phase stage listeners
  backup=$(ssh_state)
  ssh_ready || return 1
  local -a units=() ports=()
  if [[ -e $backup ]]; then
    [[ -s $backup/units && -f $backup/firewall ]] || { fail "Incomplete backup: $backup; do not overwrite."; return 1; }
    phase=$(cat "$backup/phase" 2>/dev/null || echo legacy)
    if [[ $phase == restoring ]]; then fail 'Restore interrupted; finish menu 8 -> 2 first.'; return 1; fi
    if [[ $phase == legacy && -f $backup/ufw.before && ! -f $backup/ufw.managed ]]; then
      fail 'Legacy UFW snapshot requires restore before a new lockdown.'; return 1
    fi
    mapfile -t units < <(awk '{print $1}' "$backup/units")
    if [[ -s $backup/ports ]]; then mapfile -t ports <"$backup/ports"
    else
      mapfile -t ports < <({ ssh_ports; awk '$1=="rich" || ($1=="firewalld" && $3~/^[0-9]+$/){print $3}' "$backup/firewall"; } | awk '/^[0-9]+$/ && $1>0 && $1<=65535' | sort -nu)
      say 'Legacy backup retained. Ports inferred from current config and journal; pre-existing/manual rules remain unowned.'
    fi
    say "Existing OpenSSH backup ($phase) will be retained. Resume/reconcile lockdown."
  else
    mapfile -t units < <(ssh_units)
    mapfile -t ports < <(ssh_ports | awk '/^[0-9]+$/ && $1>0 && $1<=65535' | sort -nu)
  fi
  (("${#units[@]}")) || { fail 'No installed OpenSSH systemd units found.'; return 1; }
  (("${#ports[@]}")) || { fail 'Could not determine OpenSSH ports; no changes made.'; return 1; }
  for u in "${units[@]}"; do [[ $u =~ ^(ssh|sshd)\.(service|socket)$ ]] || return 1; done
  for port in "${ports[@]}"; do
    [[ $port =~ ^[0-9]+$ ]] && ((10#$port>0 && 10#$port<=65535)) || return 1
    case "$port" in 443|3022|3023|3024|3025|3080) fail "OpenSSH port $port overlaps a Teleport port; no changes made."; return 1;; esac
    listeners=$(ss -Hltpn "( sport = :$port )") || return 1
    if grep -vE '"sshd"|"systemd"' <<<"$listeners" | grep -q '[^[:space:]]'; then
      fail "TCP $port has another listener; no changes made."; return 1
    fi
  done
  say "OpenSSH units: ${units[*]}"
  say "OpenSSH TCP ports: ${ports[*]}"
  yesno 'Disable OpenSSH and close these ports?' || return 0
  ssh_note '[1/5] Save or reuse recovery backup'
  if [[ ! -e $backup ]]; then
    stage=$(mktemp -d "$STATE/.openssh-backup.XXXXXX") || return 1
    : >"$stage/units" && : >"$stage/firewall" || return 1
    for u in "${units[@]}"; do
      enabled=$(systemctl is-enabled "$u" 2>/dev/null || :)
      active=$(systemctl is-active "$u" 2>/dev/null || :)
      case "$enabled" in enabled|enabled-runtime|disabled|static|indirect|generated|alias) :;; *) fail "Unsupported original state $enabled for $u; no changes made."; rm -rf "$stage"; return 1;; esac
      case "$active" in active|inactive) :;; *) fail "Unstable original state $active for $u"; rm -rf "$stage"; return 1;; esac
      printf '%s %s %s\n' "$u" "$enabled" "$active" >>"$stage/units" || return 1
    done
    printf '%s\n' "${ports[@]}" >"$stage/ports" || return 1
    ssh_phase "$stage" pending || return 1
    sync "$stage/units" "$stage/ports" "$stage/firewall" &&
      mv -T "$stage" "$backup" && sync "$STATE" || return 1
  elif [[ ! -s $backup/ports ]]; then
    printf '%s\n' "${ports[@]}" >"$backup/ports.new" && mv "$backup/ports.new" "$backup/ports" || return 1
  fi
  ssh_phase "$backup" pending || return 1
  SSH_PENDING=1
  ssh_note '[2/5] Stop, disable and mask OpenSSH units'
  for u in "${units[@]}"; do
    if [[ $(systemctl is-active "$u" 2>/dev/null || :) != inactive ]]; then systemctl stop "$u" || return 1; fi
    case "$(systemctl is-enabled "$u" 2>/dev/null || :)" in
      enabled|enabled-runtime) systemctl disable "$u" || return 1;;
    esac
    if [[ $(systemctl is-enabled "$u" 2>/dev/null || :) != masked ]]; then systemctl mask "$u" || return 1; fi
  done
  ssh_note '[3/5] Reconcile firewall rules'
  local backend=none ufw_status
  if systemctl is-active --quiet firewalld; then
    backend=firewalld
    fw_apply "$backup" "${ports[@]}" || return 1
  elif command -v ufw >/dev/null; then
    ufw_status=$(ufw status) || return 1
    if grep -q '^Status: active' <<<"$ufw_status"; then
      backend=ufw
      ufw_lockdown "$backup" "${ports[@]}" || return 1
    fi
  fi
  if [[ $backend == none ]]; then
    say '[WARN] No active supported firewall; only OpenSSH units will be disabled.'
  fi
  ssh_note '[4/5] Verify systemd units, listeners and Teleport'
  for u in "${units[@]}"; do
    [[ $(systemctl is-enabled "$u" 2>/dev/null || :) == masked &&
       $(systemctl is-active "$u" 2>/dev/null || :) == inactive ]] || { fail "Unit not locked: $u"; return 1; }
  done
  for port in "${ports[@]}"; do
    listeners=$(ss -Hlt "( sport = :$port )") || return 1
    [[ -z $listeners ]] || { fail "TCP $port still listening."; return 1; }
  done
  systemctl is-active --quiet teleport || { fail 'Teleport is not active; use VNC recovery.'; return 1; }
  ssh_active_sessions
  ssh_phase "$backup" complete || return 1
  SSH_PENDING=0
  ssh_note "[5/5] [OK] OpenSSH disabled; firewall backend: $backend"
  say 'Test a NEW Teleport session. Recovery: menu 8 -> 2. Repeat 8 -> 1 to reconcile.'
}
# Established sshd sessions may outlive a stopped listener; preserve and report them.
ssh_active_sessions(){
  local count
  # Newer OpenSSH may expose sshd-session instead of sshd as the process name.
  count=$(ss -Htnp state established 2>/dev/null | awk '/"sshd(-session)?"/ { n++ } END { print n+0 }') || {
    ssh_note '[WARN] Could not inspect established OpenSSH sessions.'
    return 0
  }
  if ((count > 0)); then
    ssh_note "[WARN] $count existing OpenSSH TCP session(s) remain active. Close them separately; new SSH listeners stay disabled."
  else
    ssh_note '[OK] No established OpenSSH TCP sessions detected.'
  fi
}
ssh_status(){
  local backup unit port phase ufw_status
  local -a units=() ports=()
  backup=$(ssh_state)
  if [[ -d $backup ]]; then
    phase=$(cat "$backup/phase" 2>/dev/null || echo legacy)
    say "Recovery backup: $backup ($phase)"
    if [[ -s $backup/units ]]; then mapfile -t units < <(awk '{print $1}' "$backup/units"); fi
    if [[ -s $backup/ports ]]; then mapfile -t ports <"$backup/ports"; fi
  else say 'Recovery backup: none'; fi
  if ((${#units[@]}==0)); then mapfile -t units < <(ssh_units); fi
  if ((${#ports[@]}==0)); then mapfile -t ports < <(ssh_ports | awk '/^[0-9]+$/ && $1>0 && $1<=65535' | sort -nu); fi
  for unit in "${units[@]}" teleport; do
    say "$unit: $(systemctl is-enabled "$unit" 2>/dev/null || :) / $(systemctl is-active "$unit" 2>/dev/null || :)"
  done
  say "Detected OpenSSH ports: ${ports[*]:-unknown}"
  for port in "${ports[@]}"; do
    [[ $port =~ ^[0-9]+$ ]] || continue
    ss -Hltpn "( sport = :$port )" || :
  done
  if ((${#ports[@]})); then
    if systemctl is-active --quiet firewalld; then
      if fw_verify "${ports[@]}"; then say 'Firewalld: PASS (all zones, runtime and permanent)'
      else say 'Firewalld: incomplete or not configured by this installer'; fi
    elif command -v ufw >/dev/null; then
      ufw_status=$(ufw status 2>/dev/null || :)
      if grep -q '^Status: active' <<<"$ufw_status"; then
        if ufw_verify_chain iptables ufw-before-input "${ports[@]}" &&
          { ! ufw_ipv6 || ufw_verify_chain ip6tables ufw6-before-input "${ports[@]}"; }; then
          say 'UFW: PASS (active managed chains)'
        else say 'UFW: incomplete or not configured by this installer'; fi
      else say 'UFW: inactive or unavailable'; fi
    else say 'Firewall: no active supported backend'; fi
  fi
  ssh_active_sessions
  say 'All TCP listeners:'
  ss -Hltpn || :
}
ssh_menu(){
  while :; do
    ui_header
    ui_section "$(ui_text 'OpenSSH · управление доступом' 'OpenSSH - access management')"
    ui_item 1 "$(ui_text 'Отключить OpenSSH и закрыть порты' 'Disable OpenSSH and close ports')"
    ui_item 2 "$(ui_text 'Восстановить OpenSSH из резервной копии' 'Restore OpenSSH from backup')"
    ui_item 3 "$(ui_text 'Проверить зоны firewall, сервисы и соединения' 'Check firewall zones, services and connections')"
    ui_item 0 "$(ui_text 'Назад' 'Back')"
    ui_hint "$(ui_text 'Teleport не отключается. Сохраняйте доступ к VNC.' 'Teleport remains active. Keep VNC access available.')"
    choice "$(ui_prompt "$(ui_text 'Выбор [0]:' 'Choice [0]:')")" 0 3
    case "$ANSWER" in
      0) return 0;;
      1) ssh_lockdown || say 'OpenSSH lockdown incomplete. Backup retained; repeat 1 or choose 2 from VNC.'
         SSH_PENDING=0;;
      2) yesno 'Restore saved OpenSSH settings?' && ssh_restore_guarded || :;;
      3) ssh_status;;
    esac
  done
}
ssh_offer(){
  say 'Optional: disable direct OpenSSH after testing Teleport access.'
  yesno 'Open OpenSSH management menu?' && ssh_menu || :
}
cleanup(){ local rc=$?; if [[ ${SSH_PENDING:-0} == 1 ]]; then say "Interrupted OpenSSH transaction. Backup retained; menu 8 -> 1 resumes, 8 -> 2 restores."; fi; if [[ ${DNS_PENDING:-0} == 1 ]]; then dns_restore || :; fi; [[ -z ${TMP:-} ]] || rm -rf "$TMP"; exit "$rc"; }
main(){
  [[ $EUID == 0 ]] || { say 'Run as root (sudo bash tp.sh).'; exit 1; }
  [[ -r /dev/tty ]] || exit 1
  mkdir -p "$STATE"; chmod 700 "$STATE"; touch "$LOG"; chmod 600 "$LOG"
  command -v flock >/dev/null || { fail "Install util-linux first."; exit 1; }
  exec 9>/run/lock/teleport-deploy.lock; flock -n 9 || { fail 'Installer already running'; exit 1; }
  TMP=$(mktemp -d); DNS_PENDING=0; SSH_PENDING=0
  trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
  detect || exit 1
  ui_init
  while :; do
    ui_header
    ui_section "$(ui_text 'Установка' 'Installation')"
    ui_item 1 "$(ui_text 'Основной кластер (Auth / Proxy / SSH)' 'Main cluster (Auth / Proxy / SSH)')"
    ui_item 2 "$(ui_text 'SSH-агент (присоединить к кластеру)' 'SSH agent (join a cluster)')"
    ui_hint "$(ui_text 'Кластер: standalone или Traefik TCP/443; агент: порт кластера.' 'Cluster: standalone or Traefik TCP/443; agent: cluster port.')"
    ui_section 'DNS'
    ui_item 3 "$(ui_text 'Настроить DNS' 'Configure DNS')"
    ui_item 4 "$(ui_text 'Восстановить прежний DNS' 'Restore previous DNS')"
    ui_section "$(ui_text 'Управление' 'Management')"
    ui_item 5 "$(ui_text 'Создать администратора' 'Create administrator')"
    ui_item 6 "$(ui_text 'Сгенерировать токен агента' 'Generate agent token')"
    ui_item 7 "$(ui_text 'Состояние и проверка репозитория' 'Status and repository check')"
    ui_item 8 "$(ui_text 'OpenSSH: отключение и восстановление' 'OpenSSH: disable and restore')"
    ui_item 9 "$(ui_text 'Продолжить прерванную установку' 'Resume interrupted installation')"
    local last=9
    if [[ -f /var/lib/tp-gateway/managed && -f $STATE/role && $(<"$STATE/role") == cluster ]]; then
      last=11
      ui_item 10 "$(ui_text 'Обновить Traefik' 'Update Traefik') $TRAEFIK_VERSION"
      ui_item 11 "$(ui_text 'Откатить Traefik к сохранённой 3.8.1' 'Restore saved Traefik 3.8.1')"
    fi
    ui_item 0 "$(ui_text 'Выход' 'Exit')"
    ui_hint "$(ui_text 'Доступ к репозиторию:' 'Repository access:') $REPO_DNS_MODE"
    choice "$(ui_prompt "$(ui_text 'Выбор [0]:' 'Choice [0]:')")" 0 "$last"
    case "$ANSWER" in
      0) return 0;;
      3) dns_change || say "DNS change unsuccessful."; if ((DNS_PENDING)); then dns_restore || :; DNS_PENDING=0; fi;;
      1|2)
        local action=$ANSWER
        if deps; then
          case "$action" in 1) main_install || say 'Installation stopped; inspect log before retrying.';; 2) agent_install || say 'Installation stopped; inspect log before retrying.';; esac
        fi;;
      4) dns_restore || :;;
      5) admin || say 'Could not create user.';;
      6) token_menu || say 'Could not create token.';;
      8) ssh_menu;;
      9) deployment_resume || say 'Resume unsuccessful; inspect the log.';;
      10|11)
        local operation=update
        [[ $ANSWER == 10 ]] || operation=rollback
        if yesno "Traefik $operation restarts TCP/443 and may disconnect this session. Continue from an independent console?"; then
          gateway_change "$operation" || say 'Traefik operation failed. Check service status.'
        fi;;
      7) repo_probe || :; teleport version || :; systemctl status teleport --no-pager || :; journalctl -u teleport -n 15 --no-pager || :; if [[ -f /var/lib/tp-gateway/managed ]]; then systemctl status traefik tp-gateway-cert-sync.timer --no-pager || :; fi;;
    esac
  done
}
[[ ${BASH_SOURCE[0]:-} != "$0" && -n ${BASH_SOURCE[0]:-} ]] || main "$@"
