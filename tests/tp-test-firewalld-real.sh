#!/usr/bin/env bash
# Destructive to test firewall configuration: use only an ephemeral GitHub-hosted VM.
set -Eeuo pipefail
[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted ]] || { echo 'Requires disposable hosted CI runner'; exit 1; }
cd "$(dirname "$0")/.."
source ./tp-test.sh
scratch=$(mktemp -d)
LOG=$scratch/log
server_pid=
cleanup_test(){
  [[ -z $server_pid ]] || kill "$server_pid" 2>/dev/null || :
  ip netns del tp-fw-peer 2>/dev/null || :
  ip link del tp-fw-host 2>/dev/null || :
  rm -rf "$scratch"
}
trap cleanup_test EXIT
systemctl start firewalld
firewall-cmd --state
firewall-cmd --version
mkdir "$scratch/backup"
: >"$scratch/backup/firewall"
# Use isolated test veth interfaces; runner is disposable.
ip netns add tp-fw-peer
ip link add tp-fw-host type veth peer name tp-fw-client
ip link set tp-fw-client netns tp-fw-peer
ip addr add 192.0.2.1/24 dev tp-fw-host
ip link set tp-fw-host up
ip netns exec tp-fw-peer ip addr add 192.0.2.10/24 dev tp-fw-client
ip netns exec tp-fw-peer ip link set tp-fw-client up
firewall-cmd --zone=public --change-interface=tp-fw-host
for scope in runtime permanent; do
  opts=(--zone=public); [[ $scope != permanent ]] || opts+=(--permanent)
  firewall-cmd "${opts[@]}" --add-service=ssh
  firewall-cmd "${opts[@]}" --add-port=22222/tcp --add-port=22223/tcp
done
# A rule present before the installer must remain unowned.
firewall-cmd --zone=home --add-rich-rule="$(fw_rule 22222)"
(fw_snapshot runtime; fw_snapshot permanent) | sort >"$scratch/original"
cat >"$scratch/server.py" <<'PY'
import socket
with socket.socket() as s:
    s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
    s.bind(("192.0.2.1",22222)); s.listen()
    while True:
        c,_=s.accept()
        with c:
            c.settimeout(3)
            try:
                c.sendall(b"ok")
            except OSError:
                pass
PY
python3 "$scratch/server.py" &
server_pid=$!
cat >"$scratch/client.py" <<'PY'
import socket,sys
expected=sys.argv[1]
try:
    with socket.create_connection(("192.0.2.1",22222),timeout=2) as c:
        assert c.recv(2)==b"ok"
        actual="allow"
except OSError:
    actual="block"
assert actual==expected,(actual,expected)
PY
sleep 1
ip netns exec tp-fw-peer python3 "$scratch/client.py" allow
fw_apply "$scratch/backup" 22 22222
ip netns exec tp-fw-peer python3 "$scratch/client.py" block
fw_verify 22 22222
cp "$scratch/backup/firewall" "$scratch/journal"
fw_apply "$scratch/backup" 22 22222
cmp "$scratch/journal" "$scratch/backup/firewall"
echo 'PASS real firewalld: all zones, both scopes, new TCP blocked, idempotent resume'
fw_restore "$scratch/backup/firewall"
fw_restore "$scratch/backup/firewall"
(fw_snapshot runtime; fw_snapshot permanent) | sort >"$scratch/restored"
cmp "$scratch/original" "$scratch/restored"
ip netns exec tp-fw-peer python3 "$scratch/client.py" allow
echo 'PASS real firewalld: exact managed state restored, prior rich rule and unrelated port preserved, TCP allowed'
# A custom sshd port must still remove the firewalld SSH service in both scopes.
fw_apply "$scratch/backup" 22222
fw_verify 22222
for scope in runtime permanent; do
  opts=(--zone=public); [[ $scope != permanent ]] || opts+=(--permanent)
  if firewall-cmd "${opts[@]}" --query-service=ssh; then
    echo "SSH service still enabled in $scope despite custom sshd port" >&2; exit 1
  fi
done
fw_restore "$scratch/backup/firewall"
(fw_snapshot runtime; fw_snapshot permanent) | sort >"$scratch/restored"
cmp "$scratch/original" "$scratch/restored"
echo 'PASS real firewalld: no ssh service in runtime or permanent with custom SSH port'
