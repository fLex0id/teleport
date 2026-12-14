#!/usr/bin/env bash
set -Eeuo pipefail
cd "$(dirname "$0")/.."
source ./tp.sh
count=0
ok(){ count=$((count+1)); printf 'PASS %s\n' "$1"; }
accept(){ local fn=$1 value=$2; "$fn" "$value" || { echo "Unexpected rejection: $value"; exit 1; }; ok "$fn accepts $value"; }
reject(){ local fn=$1 value=$2; if "$fn" "$value"; then echo "Unexpected acceptance: $value"; exit 1; fi; ok "$fn rejects $value"; }
for d in teleport.example.com a.b example.co.uk a-1.example.com; do accept domain_ok "$d"; done
for d in '' localhost 'https://example.com' 'example.com:443' 'a..b' '-a.example.com' 'a-.example.com' 'a.example.com/path' 'a.example.com;id'; do reject domain_ok "$d"; done
for a in 0.0.0.0 9.9.9.9 255.255.255.255 149.112.112.112; do accept ip_ok "$a"; done
for a in '' 256.1.1.1 1.2.3 1.2.3.4.5 1.2.3.-1 '1.2.3.4;id'; do reject ip_ok "$a"; done
for p in 1 443 8443 10443 65535; do accept port_ok "$p"; done
for p in '' 0 000 065536 65536 443x -1 22/tcp; do reject port_ok "$p"; done
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
LOG=$scratch/log

# Public DNS preflight: synthetic dig responses, no network or host changes.
(
  dig(){
    local resolver=$1 rr=$3 status=NOERROR addr=''
    case "$DNS_CASE" in
      nx) status=NXDOMAIN;;
      ipv4) [[ $rr != A ]] || addr=192.0.2.10;;
      ipv6) [[ $rr != AAAA ]] || addr=2001:db8::10;;
      dual) if [[ $rr == A ]]; then addr=192.0.2.10; else addr=2001:db8::10; fi;;
      mismatch) if [[ $resolver == @1.1.1.1 && $rr == A ]]; then addr=192.0.2.10; fi;;
      servfail) if [[ $resolver == @1.1.1.1 ]]; then status=SERVFAIL; elif [[ $rr == A ]]; then addr=192.0.2.10; fi;;
      unreachable) return 9;;
      fallback) [[ $resolver != @1.1.1.1 ]] || return 9; [[ $rr != A ]] || addr=192.0.2.10;;
      tcp) [[ $* == *+tcp ]] || return 9; [[ $rr != A ]] || addr=192.0.2.10;;
      empty) :;;
    esac
    printf ';; ->>HEADER<<- opcode: QUERY, status: %s, id: 1\n' "$status"
    if [[ -n $addr ]]; then printf 'example.test. 60 IN %s %s\n' "$rr" "$addr"; fi
    return 0
  }
  getent(){ printf '127.0.0.1 example.test\n'; }
  DNS_CASE=nx; if public_dns_check example.test dual; then echo 'Unexpected success: public_dns_check example.test dual' >&2; exit 1; fi
  DNS_CASE=empty; if public_dns_check example.test dual; then echo 'Unexpected success: public_dns_check example.test dual' >&2; exit 1; fi
  DNS_CASE=ipv4; public_dns_check example.test dual
  DNS_CASE=ipv6; public_dns_check example.test dual
  if public_dns_check example.test ipv4; then echo 'Unexpected success' >&2; exit 1; fi
  DNS_CASE=dual; public_dns_check example.test dual
  DNS_CASE=mismatch; if public_dns_check example.test dual; then echo 'Unexpected success: public_dns_check example.test dual' >&2; exit 1; fi
  DNS_CASE=servfail; if public_dns_check example.test dual; then echo 'Unexpected success: public_dns_check example.test dual' >&2; exit 1; fi
  DNS_CASE=unreachable; if public_dns_check example.test dual; then echo 'Unexpected success: public_dns_check example.test dual' >&2; exit 1; fi
  DNS_CASE=fallback; public_dns_check example.test dual
  DNS_CASE=tcp; public_dns_check example.test dual
  DNS_CASE=nx
  yesno(){ DNS_CASE=ipv4; return 0; }
  public_dns_preflight example.test dual
)
ok 'public DNS preflight: NXDOMAIN despite hosts, NODATA, IPv4/IPv6/dual, disagreement, SERVFAIL, transport fallback and retry'
(
  systemctl(){ return 0; }
  gateway_cert_ready(){ [[ $CERT_CASE == ready ]]; }
  gateway_acme_error(){ [[ $CERT_CASE == failed ]] && printf 'Unable to obtain ACME certificate for example.test\n'; }
  sleep(){ :; }
  CERT_CASE=ready; gateway_wait_certificate /unused example.test
  CERT_CASE=failed; if gateway_wait_certificate /unused example.test; then echo 'Unexpected success: gateway_wait_certificate /unused example.test' >&2; exit 1; fi
  CERT_CASE=pending; journalctl(){ printf 'mock journal\n'; }; if gateway_wait_certificate /unused example.test; then echo 'Unexpected success: gateway_wait_certificate /unused example.test' >&2; exit 1; fi
)
ok 'ACME wait distinguishes exported certificate, explicit failure and timeout'
(
  tmpcert="$scratch/cert-check/certificates/teleport/current"
  mkdir -p "$tmpcert"
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=example.test \
    -keyout "$tmpcert/privkey.pem" -out "$tmpcert/fullchain.pem" >/dev/null 2>&1
  gateway_cert_ready "$scratch/cert-check" example.test
  if gateway_cert_ready "$scratch/cert-check" other.test; then echo 'Unexpected success' >&2; exit 1; fi
  openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$tmpcert/privkey.pem" >/dev/null 2>&1
  if gateway_cert_ready "$scratch/cert-check" example.test; then echo 'Unexpected success' >&2; exit 1; fi
)
ok 'exported PEM readiness checks hostname and private key match'

STATE=$scratch/port-state
mkdir -p "$STATE"
deployment_begin agent teleport.example.com 8443
[[ $(deployment_port) == 8443 ]]
rm "$STATE/deployment.pending"
deployment_begin agent teleport.example.com
[[ $(deployment_port) == 443 ]]
rm -rf "$STATE"
ok 'pending deployment stores custom proxy port and supports legacy default'
UI_RESET= UI_BOLD= UI_CYAN= UI_BLUE= UI_GREEN= UI_YELLOW= UI_MAGENTA=
ui_init
[[ -z $UI_CYAN && -z $UI_RESET ]]
ok 'menu supports no-color/non-interactive terminal'
(
  TERM=linux TP_ORIGINAL_LOCALE=C.UTF-8 TP_UI=auto
  ui_init
  [[ $UI_ASCII == 1 ]]
  [[ $(ui_text 'Установка' 'Installation') == Installation ]]
  [[ $(ui_header) == *TELEPORT* ]]
  if ui_header | grep -q '[^[:print:][:space:]]'; then exit 1; fi
  TP_UI=utf8
  ui_init
  [[ $UI_ASCII == 0 && $(ui_text 'Установка' 'Installation') == 'Установка' ]]
  TP_UI=ascii
  ui_init
  [[ $UI_ASCII == 1 ]]
)
ok 'console ASCII and explicit UTF-8/ASCII menu modes'
( run(){ printf '%s\n' "$*"; }; PM=apt; [[ $(deps) == *'tar gzip'* ]]; PM=dnf; [[ $(deps) == *'tar gzip'* ]] )
ok 'tar and gzip installed on APT and DNF'
# The installer version must survive reading OS metadata.
if [[ -d /run/systemd/system && -r /etc/os-release ]]; then
  detect
  [[ $VERSION == 2.3.4 ]]
  ok 'installer version survives os-release detection'
fi
run 'Success status' true; ok 'run preserves successful status'
if run 'Failure status' false; then exit 1; fi; ok 'run preserves failed status'
responses=(bad 8 2); idx=0
ask(){ ANSWER=${responses[idx]}; idx=$((idx+1)); }
choice 'menu' 0 7
[[ $ANSWER == 2 && $idx == 3 ]]; ok 'invalid menu input retries'
responses=(''); idx=0
choice 'menu' 3 7
[[ $ANSWER == 3 ]]; ok 'empty menu input uses default'
responses=(bad yes); idx=0
yesno 'confirmation'; [[ $idx == 2 ]]; ok 'invalid confirmation retries'
responses=(''); idx=0
if yesno 'confirmation'; then exit 1; fi; ok 'confirmation defaults to no'
stamp=$(dns_stamp 9.9.9.9 dns.quad9.net /dns-query)
python3 - "$stamp" <<'PY'
import base64,sys,struct
s=sys.argv[1].removeprefix('sdns://')
b=base64.urlsafe_b64decode(s+'='*(-len(s)%4))
assert b[0]==2 and struct.unpack('<Q',b[1:9])[0]==0
i=9
def field():
    global i
    n=b[i];i+=1
    v=b[i:i+n];i+=n
    return v
assert field()==b'9.9.9.9'
assert b[i]==0;i+=1
assert field()==b'dns.quad9.net'
assert field()==b'/dns-query'
assert i==len(b)
PY
ok 'DoH stamp binary layout'
CONF=$scratch/existing.yaml
touch "$CONF"
if existing_guard; then exit 1; fi
ok 'existing configuration protected'
# Mock network calls; no live DNS, root privileges or host modifications.
calls=$scratch/calls
TMP=$scratch
MODE=normal
curl(){
  printf '%s\n' "$*" >>"$calls"
  case "$MODE" in
    normal) return 0;;
    tls) return 60;;
    dns)
      case "$*" in *--resolve*185.199.109.153*) return 0;; *--resolve*) return 7;; *) return 6;; esac;;
    dead) case "$*" in *--resolve*) return 7;; *) return 6;; esac;;
    dynamic) case "$*" in *--resolve*192.0.2.10*) return 0;; *--resolve*) return 7;; *) return 6;; esac;;
  esac
}
dig(){ if [[ $MODE == dynamic ]]; then printf '%s\n' 'not-an-ip' '192.0.2.10'; fi; }
: >"$calls"
repo_probe
[[ -z $REPO_FALLBACK_IP && $(wc -l <"$calls") == 1 ]]
if grep -q -- --resolve "$calls"; then echo 'Negative assertion failed' >&2; exit 1; fi
[[ $REPO_DNS_MODE == NORMAL* ]]
grep -q 'Repository access: NORMAL' "$LOG"
ok 'normal DNS never uses fallback'
: >"$calls"; MODE=tls
if repo_probe; then exit 1; fi
[[ -z $REPO_FALLBACK_IP && $(wc -l <"$calls") == 1 ]]
[[ $REPO_DNS_MODE == FAILED*'emergency fallback not used.' ]]
ok 'TLS errors never trigger fallback'
: >"$calls"; MODE=dns
repo_probe
[[ $REPO_FALLBACK_IP == 185.199.109.153 ]]
grep -q -- '185.199.108.153' "$calls"
[[ $REPO_DNS_MODE == 'EMERGENCY - static GitHub Pages IP; verified HTTPS to 185.199.109.153.' ]]
grep -q 'Repository access: EMERGENCY - static GitHub Pages IP' "$LOG"
ok 'DNS failure tries another documented Pages address'
repo_fetch "$BASE/install-repo.sh" "$scratch/download"
grep -q -- "--resolve $REPO_HOST:443:185.199.109.153" "$calls"
ok 'fallback applies only to repository fetch'
if repo_fetch 'https://example.com/file' "$scratch/download"; then exit 1; fi
ok 'fallback rejects unrelated domains'
MODE=dead
if repo_probe; then exit 1; fi
[[ -z $REPO_FALLBACK_IP ]]
[[ $REPO_DNS_MODE == FAILED* ]]
ok 'all failed addresses stop safely'
MODE=dynamic
repo_probe
[[ $REPO_FALLBACK_IP == 192.0.2.10 ]]
[[ $REPO_DNS_MODE == 'EMERGENCY - alternate DNS 9.9.9.9; verified HTTPS to 192.0.2.10.' ]]
grep -q 'Repository access: EMERGENCY - alternate DNS' "$LOG"
ok 'alternate DNS result tried before static addresses'
MODE=normal
repo_probe
[[ -z $REPO_FALLBACK_IP ]]
ok 'normal DNS recovery clears fallback'
repo_run true
if repo_run false; then exit 1; fi
ok 'normal package execution preserves command result'
# The DNS menu never calls repo_probe/repo_fetch and DNS tests remain real NSS tests.
declare -f dns_change dns_test dns_restore >"$scratch/dns-functions"
if grep -Eq 'repo_probe|repo_fetch|repo_run|--resolve' "$scratch/dns-functions"; then exit 1; fi
ok 'DNS management is independent of repository fallback'


# OpenSSH tests: all system commands mocked; use only scratch state.
STATE=$scratch/state
mkdir -p "$STATE"
SSH_PENDING=0
ssh_ready(){ return 0; }
ssh_units(){ printf '%s\n' ssh.socket ssh.service; }
ssh_ports(){ printf '%s\n' 22 2222; }
ask(){ ANSWER=y; }
ss(){ :; }
systemctl(){
  printf '%s\n' "$*" >>"$scratch/systemctl"
  case "$1" in
    is-enabled) if [[ -f "$scratch/masked-$2" ]]; then echo masked; else echo enabled; fi;;
    is-active) if [[ $2 == --quiet && $3 == firewalld ]]; then return 1; elif [[ -f "$scratch/stopped-$2" ]]; then echo inactive; else echo active; fi;;
    stop) touch "$scratch/stopped-$2";;
    start) rm -f "$scratch/stopped-$2";;
    mask) touch "$scratch/masked-$2";;
    unmask) rm -f "$scratch/masked-$2";;
    *) :;;
  esac
}
ufw(){ if [[ $1 == status ]]; then echo 'Status: inactive'; else return 1; fi; }
ssh_lockdown
[[ $SSH_PENDING == 0 && -f $(ssh_state)/units ]]
grep -Fqx 'stop ssh.socket' "$scratch/systemctl"
grep -Fqx 'mask ssh.service' "$scratch/systemctl"
ok 'OpenSSH socket and service disabled'
ssh_lockdown
[[ $(cat "$(ssh_state)/phase") == complete ]]
ssh_restore
[[ ! -e $(ssh_state) ]]
grep -Fqx 'unmask ssh.service' "$scratch/systemctl"
grep -Fqx 'start ssh.socket' "$scratch/systemctl"
ok 'OpenSSH original service state restored'
ssh_ports(){ printf '%s\n' 443; }
if ssh_lockdown; then exit 1; fi
[[ ! -e $(ssh_state) ]]
ok 'Teleport port overlap rejected'
ssh_ports(){ printf '%s\n' 22; }
ssh_ready(){ return 1; }
if ssh_lockdown; then exit 1; fi
[[ ! -e $(ssh_state) ]]
ok 'OpenSSH changes blocked without access confirmation'

# Managed UFW blocks preserve existing rules and later administrator edits.
rules=$scratch/before.rules
cat >"$rules" <<'RULES'
*filter
:ufw-before-input - [0:0]
-A ufw-before-input -p tcp -m tcp --dport 22 -j ACCEPT
COMMIT
RULES
cp "$rules" "$scratch/original"
ufw_edit add "$rules" ufw-before-input 22 2222
grep -Fq -- '-A ufw-before-input -p tcp -m tcp --dport 22 -m conntrack --ctstate NEW -m comment --comment teleport-deploy-openssh -j DROP' "$rules"
[[ $(grep -m1 '^-A ' "$rules") == *'-j DROP' ]]
ok 'UFW blocks precede allow rules'
sed -i '/^# END TELEPORT-DEPLOY OPENSSH/i -A ufw-before-input -p tcp --dport 80 -j ACCEPT' "$rules"
ufw_edit remove "$rules" unused
grep -Fq -- '--dport 80 -j ACCEPT' "$rules"
grep -Fq -- '--dport 22 -j ACCEPT' "$rules"
if grep -q 'TELEPORT-DEPLOY' "$rules"; then echo 'Negative assertion failed' >&2; exit 1; fi
ufw_edit remove "$rules" unused
ok 'UFW restore preserves original and newly added rules; repeat is safe'
ufw_edit add "$rules" ufw-before-input 22
sed -i 's/ -m conntrack --ctstate NEW -m comment/ -m comment/' "$rules"
ufw_edit remove "$rules" unused
if grep -q 'teleport-deploy-openssh' "$rules"; then echo 'Legacy rule remains' >&2; exit 1; fi
ok 'UFW restore removes legacy 2.2.2 blocks'
mock_iptables(){ printf '%s\n' '-N ufw-before-input' '-A ufw-before-input -p tcp -m tcp --dport 22 -m conntrack --ctstate NEW -m comment --comment teleport-deploy-openssh -j DROP' '-A ufw-before-input -p tcp -m tcp --dport 2222 -m conntrack --ctstate NEW -m comment --comment teleport-deploy-openssh -j DROP'; }
ufw_verify_chain mock_iptables ufw-before-input 22 2222
if ufw_verify_chain mock_iptables ufw-before-input 2222; then exit 1; fi
ok 'UFW verifies actual rule ordering'
CONF=$scratch/missing.yaml
deployment_begin agent old.example.com
deployment_prepare agent new.example.com
grep -Fxq new.example.com "$STATE/deployment.pending"
touch "$CONF"
if deployment_prepare agent other.example.com; then exit 1; fi
rm -f "$CONF" "$STATE/deployment.pending"
ok 'pending endpoint can change only before config exists'
sleep(){ :; }
timeout(){ shift; "$@"; }
teleport(){ printf '%s\n' 'not ready (PID:1234): starting' >&2; return 1; }
if wait_agent; then exit 1; fi
teleport(){ printf '%s\n' 'ready (PID:1234)'; return 0; }
wait_agent
ok 'agent requires confirmed heartbeat, not merely active systemd'
grep -q 'Refresh APT for DoH' <<<"$(declare -f dns_change)"
ok 'DoH refreshes APT indexes even with dig installed'
# Real node-name validation, including a bad default and explicit underscore.
accept node_name_ok main-node
accept node_name_ok Main.Node
reject node_name_ok main_node
reject node_name_ok _main
responses=(main_node main-node); idx=0
ask(){ ANSWER=${responses[idx]}; idx=$((idx+1)); }
ask_node_name default-node
[[ $ANSWER == main-node && $idx == 2 ]]
ok 'invalid entered node name rejected'
responses=(''); idx=0
ask_node_name main_node
[[ $ANSWER == main-node ]]
ok 'invalid default node name normalized'
# Exercise recovery using scratch state only, with real YAML parsing.
CONF=$scratch/agent.yaml
DATA=$scratch/agent-data
TOKEN_FILE=$scratch/token-dir/join-token
mkdir -p "$DATA" "${TOKEN_FILE%/*}"
printf '%s' old-token >"$TOKEN_FILE"
printf '%s' identity >"$DATA/host_uuid"
deployment_begin agent example.com
cat >"$CONF" <<EOF
teleport:
  proxy_server: example.com:443
  data_dir: $DATA
  auth_token: $TOKEN_FILE
auth_service:
  enabled: "no"
proxy_service:
  enabled: "no"
ssh_service:
  enabled: "yes"
EOF
agent_config_safe example.com
if agent_config_safe other.example.com; then exit 1; fi
ok 'agent recovery validates endpoint and SSH-only config'
# Recovery must validate the exact custom Proxy port, not silently revert to 443.
printf '8443\n' >>"$STATE/deployment.pending"
if agent_config_safe example.com; then echo 'Unexpectedly accepted incorrect saved proxy port' >&2; exit 1; fi
sed -i 's/example.com:443/example.com:8443/' "$CONF"
agent_config_safe example.com
[[ $(deployment_port) == 8443 ]]
ok 'agent recovery validates custom Proxy TCP port'
read_join_token(){ printf '%s' fresh-token >"$TMP/join-token"; }
agent_retry_token example.com
[[ $(cat "$TOKEN_FILE") == fresh-token && $(cat "$DATA/host_uuid") == identity ]]
grep -Fxq 'restart teleport' "$scratch/systemctl"
ok 'token retry preserves agent identity'
# Never reset an auth backend or a completed deployment.
mkdir "$DATA/backend"
if agent_archive_pending; then exit 1; fi
[[ -d $DATA/backend && -f $CONF ]]
rmdir "$DATA/backend"
printf '%s\n' agent >"$STATE/role"
if agent_archive_pending; then exit 1; fi
rm "$STATE/role"
ok 'auth backend and completed deployment protected'
systemctl(){
  if [[ $1 == is-active ]]; then return 1; fi
  printf '%s\n' "$*" >>"$scratch/systemctl"
}
ask(){ ANSWER=y; }
agent_archive_pending
[[ ! -e $CONF && ! -e $DATA && ! -e $TOKEN_FILE ]]
archives=("$STATE"/agent-recovery.*)
[[ ${#archives[@]} == 1 && -f ${archives[0]}/config.yaml && -f ${archives[0]}/data/host_uuid && -f ${archives[0]}/join-token ]]
ok 'pending agent archive preserves configuration token and data'
# Reproduce the user's manually deleted configuration case.
mkdir "$DATA"
touch "$DATA/host_uuid"
agent_archive_pending
[[ ! -e $DATA ]]
archives=("$STATE"/agent-recovery.*)
[[ ${#archives[@]} == 2 ]]
pending_agent
ok 'pending agent can recover with missing config and residual data'
printf '%s tests passed\n' "$count"
