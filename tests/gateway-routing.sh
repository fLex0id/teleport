#!/usr/bin/env bash
# Real Teleport and Traefik binaries on disposable CI runner.
set -Eeuo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
host=tp-ci.test
tp_pid= tr_pid=
cleanup() {
  local rc=$?
  trap - EXIT
  if ((rc)); then
    for log in "$tmp/teleport.log" "$tmp/traefik.log"; do
      [[ ! -f $log ]] || tail -n 80 "$log" >&2
    done
  fi
  for pid in "$tr_pid" "$tp_pid"; do
    [[ -z $pid ]] || { kill "$pid" 2>/dev/null || :; wait "$pid" 2>/dev/null || :; }
  done
  rm -rf "$tmp"
  exit "$rc"
}
trap cleanup EXIT
curl -q -fsSL --retry 3 --connect-timeout 15 --max-time 240 \
  https://github.com/fLex0id/teleport/releases/download/19.1.0/teleport_19.1.0_amd64.deb -o "$tmp/tp.deb"
printf '5bdd86fc668bf73117a77edff510d3680a30846a8fe5df4bf026d60611add50a  %s\n' "$tmp/tp.deb" | sha256sum -c -
dpkg-deb -x "$tmp/tp.deb" "$tmp/pkg"
teleport=$(find "$tmp/pkg" -type f -name teleport -print -quit)
[[ -x $teleport ]]
curl -q -fsSL --retry 3 --connect-timeout 15 --max-time 180 \
  https://github.com/traefik/traefik/releases/download/v3.8.3/traefik_v3.8.3_linux_amd64.tar.gz -o "$tmp/tr.tgz"
printf '363fd1d499dd6a17b9acab8650a254f9d3581f115c0d46c8f6ad21fc98743cd1  %s\n' "$tmp/tr.tgz" | sha256sum -c -
tar -xzf "$tmp/tr.tgz" -C "$tmp" traefik
# Test-only CA; public ACME is deliberately not simulated.
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=tp-ci-ca \
  -keyout "$tmp/ca.key" -out "$tmp/ca.pem" >/dev/null 2>&1
openssl req -new -newkey rsa:2048 -nodes -subj "/CN=$host" \
  -keyout "$tmp/key.pem" -out "$tmp/request" >/dev/null 2>&1
printf 'subjectAltName=DNS:%s\nextendedKeyUsage=serverAuth\n' "$host" >"$tmp/ext"
openssl x509 -req -in "$tmp/request" -CA "$tmp/ca.pem" -CAkey "$tmp/ca.key" \
  -CAcreateserial -days 2 -extfile "$tmp/ext" -out "$tmp/cert.pem"
"$teleport" configure --cluster-name="$host" --public-addr="$host:443" --roles=auth,proxy,node \
  --cert-file="$tmp/cert.pem" --key-file="$tmp/key.pem" -o stdout >"$tmp/tp.yaml"
python3 - "$tmp" <<'PY'
import sys,yaml,json,subprocess
from pathlib import Path
p=Path(sys.argv[1])
c=yaml.safe_load((p/"tp.yaml").read_text())
c["teleport"]["data_dir"]=str(p/"data")
c["auth_service"]["listen_addr"]="127.0.0.1:3025"
c["auth_service"]["proxy_listener_mode"]="multiplex"
c["ssh_service"]["listen_addr"]="127.0.0.1:3022"
c["proxy_service"]["web_listen_addr"]="127.0.0.1:10443"
(p/"tp.yaml").write_text(yaml.safe_dump(c))
(p/"dynamic").mkdir()
(p/"consumers.d").mkdir()
source=Path("tp.sh").read_text()
gen=source.split("<<'TP_GATEWAY_CONFIG' || return 1\n",1)[1].split("\nTP_GATEWAY_CONFIG",1)[0]
subprocess.run(["python3","-c",gen,"tp-ci.test","a@example.com",str(p)],check=True)
static=json.loads((p/"traefik.yml").read_text())
static.pop("certificatesResolvers")
static["providers"]["file"]["directory"]=str(p/"dynamic")
(p/"traefik.yml").write_text(json.dumps(static))
route=json.loads((p/"dynamic/teleport.yml").read_text())
route["http"]["routers"]["tp-web"]["tls"]={}
route["http"]["serversTransports"]["tp-verified"]["rootCAs"]=[str(p/"ca.pem")]
route["tls"]={"certificates":[{"certFile":str(p/"cert.pem"),"keyFile":str(p/"key.pem")}]}
(p/"dynamic/teleport.yml").write_text(json.dumps(route))
PY
SSL_CERT_FILE="$tmp/ca.pem" "$teleport" start --config="$tmp/tp.yaml" >"$tmp/teleport.log" 2>&1 & tp_pid=$!
"$tmp/traefik" --configFile="$tmp/traefik.yml" >"$tmp/traefik.log" 2>&1 & tr_pid=$!
req=(curl -q --noproxy '*' --cacert "$tmp/ca.pem" --resolve "$host:443:127.0.0.1" --max-time 5)
for i in {1..60}; do
  kill -0 "$tp_pid" && kill -0 "$tr_pid" || { echo "Test service exited before readiness" >&2; exit 1; }
  if "${req[@]}" -fsS "https://$host/webapi/ping" >"$tmp/ping.json"; then break; fi
  sleep 2
done
python3 - "$tmp/ping.json" <<'PY'
import json,sys
assert json.load(open(sys.argv[1]))["server_version"].startswith("19.")
PY
"${req[@]}" -fsSL "https://$host/web/" -o "$tmp/web.html"
test -s "$tmp/web.html"
test "$("${req[@]}" -s -o /dev/null -w '%{http_code}' "https://$host/")" = 404
# Official Teleport TLS-routing WebSocket upgrade check. Curl may time out
# after the successful upgrade because no inner TLS client follows.
"${req[@]}" --http1.1 -sS -D "$tmp/headers" -o /dev/null \
  -H 'Connection: Upgrade' -H 'Upgrade: websocket' \
  -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' -H 'Sec-WebSocket-Version: 13' \
  "https://$host/webapi/connectionupgrade" || :
grep -Eq '^HTTP/1\.[01] 101 ' "$tmp/headers"
echo 'PASS: Teleport web UI, API, verified backend TLS, WebSocket upgrade and unclaimed root.'
