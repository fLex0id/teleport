#!/usr/bin/env bash
# Runs only inside the disposable systemd nodes created by tp-gateway.yml.
set -Eeuo pipefail
[[ $EUID = 0 && -f /.dockerenv && ${TP_LAB:-} = yes ]]
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
host=tp-ci.test
mkdir -p /run/tp-check
cd /run/tp-check
trap 'rc=$?; echo "Failure line $LINENO"; tail -n 12 pebble.log /var/log/teleport-deploy.log 2>/dev/null || :; journalctl -b -u traefik -u tp-gateway-cert-sync -u teleport --no-pager -n 28; exit "$rc"' ERR
cat /etc/os-release | head -3
# A private ACME directory with the actual TLS-ALPN-01 validator on TCP/443.
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=localhost \
  -addext 'subjectAltName=DNS:localhost,IP:127.0.0.1' -keyout pebble.key -out pebble.crt 2>/dev/null
cat >pebble.json <<'JSON'
{"pebble":{"listenAddress":"127.0.0.1:14000","managementListenAddress":"127.0.0.1:15000",
"certificate":"pebble.crt","privateKey":"pebble.key","httpPort":5002,"tlsPort":443,
"retryAfter":{"authz":1,"order":1},"profiles":{"default":{"description":"TP CI","validityPeriod":7776000}}}}
JSON
PEBBLE_VA_NOSLEEP=1 PEBBLE_WFE_NONCEREJECT=0 /ci/pebble -config pebble.json >pebble.log 2>&1 &
curl -qfsS --retry 5 --retry-connrefused --cacert pebble.crt https://127.0.0.1:15000/roots/0 -o root.crt
if [[ -d /etc/pki/ca-trust/source/anchors ]]; then
  cp root.crt pebble.crt /etc/pki/ca-trust/source/anchors/
  update-ca-trust extract
else
  cp root.crt pebble.crt /usr/local/share/ca-certificates/
  update-ca-certificates >/dev/null
fi

# Hold both UDP listeners across installation, update and rollback.
cat >udp.py <<'PY'
import socket,selectors,sys
sel=selectors.DefaultSelector()
for family,address in [(socket.AF_INET,'127.0.0.1'),(socket.AF_INET6,'::1')]:
    s=socket.socket(family,socket.SOCK_DGRAM)
    if len(sys.argv)>1:
        s.settimeout(3)
        s.sendto(b'tp-udp',(address,443))
        assert s.recv(64)==b'tp-udp'
    else:
        s.bind((address,443))
        sel.register(s,selectors.EVENT_READ)
while len(sys.argv)==1:
    for key,_ in sel.select():
        b,a=key.fileobj.recvfrom(1024)
        key.fileobj.sendto(b,a)
PY
python3 udp.py &
udp_pid=$!
first=/ci/tp.sh
if [[ $1 == upgrade ]]; then first=/ci/previous.sh; fi
(
  source "$first"
  mkdir -p "$STATE"; chmod 700 "$STATE"; touch "$LOG"
  TMP=$(mktemp -d)
  detect
  # The only DNS authority for .test lives in this network namespace.
  public_dns_preflight(){ [[ $1 == tp-ci.test && $2 == dual ]]; }
  systemctl(){
    if [[ $* == 'enable --now traefik.service' ]]; then
      python3 - <<'PY'
import json,pathlib
p=pathlib.Path('/etc/traefik/traefik.yml')
c=json.loads(p.read_bytes())
a=c['certificatesResolvers']['public']['acme']
assert a['tlsChallenge']=={} and c['entryPoints']=={'websecure':{'address':':443'}}
a['caServer']='https://127.0.0.1:14000/dir'
p.write_text(json.dumps(c))
PY
    fi
    command systemctl "$@"
  }
  ask(){
    case $1 in
      'Cluster FQDN'*) ANSWER=tp-ci.test ;;
      'Node name'*) ANSWER=tp-ci ;;
      'ACME email:'*) ANSWER=ci@example.com ;;
      *) echo "Unexpected input: $1" >&2; exit 1 ;;
    esac
  }
  yesno(){ case $1 in 'Install shared'*|'Install cluster'*|'Continue only'*) return 0;; *) return 1;; esac; }
  main_install
  [[ $(<"$STATE/role") == cluster ]]
  echo "PASS TP $VERSION clean cluster via managed $PM and local ACME"
)
teleport version | grep -F '19.1.0'
systemctl is-active --quiet tp-gateway-cert-sync.timer
systemctl is-active --quiet tp-gateway-cert-sync.path
tctl users add tp-admin --roles=editor,access --logins=root >/dev/null
tctl auth sign --user=tp-admin --format=file --out="$PWD/identity" --ttl=30m >/dev/null
ssh_check(){
  TELEPORT_HOME="$PWD/tsh-home" tsh --proxy="$host:443" --user=tp-admin -i "$PWD/identity" ssh root@tp-ci /bin/true
  echo 'PASS authenticated fresh tsh SSH'
}
check(){
  local pid ip
  pid=$(systemctl show -p MainPID --value traefik)
  [[ $pid -gt 0 && /proc/$pid/exe -ef /usr/local/bin/traefik ]]
  echo "$1  /proc/$pid/exe" | sha256sum -c -
  traefik version | head -1
  for ip in 127.0.0.1 '[::1]'; do
    local -a req=(curl -qfsS --max-time 8 --noproxy '*' --resolve "$host:443:$ip")
    "${req[@]}" "https://$host/webapi/ping" | python3 -c 'import json,sys; assert json.load(sys.stdin)["server_version"]=="19.1.0"'
    "${req[@]}" -L "https://$host/web/" -o web.html
    test -s web.html
    if [[ -f /etc/traefik/dynamic/hytr-website.yml ]]; then
      "${req[@]}" "https://$host/" | grep -Fxq 'HYTR site'
      "${req[@]}" "https://$host/independent" | grep -Fxq 'preserved'
    fi
  done
  kill -0 "$udp_pid"
  python3 udp.py probe
  echo 'PASS HTTPS 443 IPv4 + IPv6, UDP 443 IPv4 + IPv6'
  ssh_check
}
old=3a727a823053b5bbe3a6d2a3dff4c6cc29d267f326f9d8fad8b7c81a202de2e7
new=7cf1b1e1abfae88f3786b3e3aad80360d9924d181e4aae49002dc9333148a95d
if [[ $1 == upgrade ]]; then check "$old"; else check "$new"; fi
# Use the actual root-only public certificate consumer and a separate route.
dir=/etc/traefik
printf '#!/bin/sh\nopenssl x509 -in "$1" -noout -serial >>/run/tp-check/hooks\n' >"$dir/hooks.d/independent"
chmod 700 "$dir/hooks.d/independent"
tp-gateway-cert register independent extra-ci.test
test -s hooks
mkdir site
echo 'HYTR site' >site/index.html
echo preserved >site/independent
python3 -m http.server 8008 --bind 127.0.0.1 --directory site >site.log 2>&1 &
cat >"$dir/dynamic/independent.yml" <<'JSON'
{"http":{"routers":{"independent":{"entryPoints":["websecure"],"priority":50,"rule":"Host(`tp-ci.test`) && Path(`/independent`)","tls":{},"service":"other"}},"services":{"other":{"loadBalancer":{"servers":[{"url":"http://127.0.0.1:8008"}]}}}}}
JSON
hytr(){
  (
    source <(sed '$d' "/ci/$1.sh")
    hytr_traefik_available
    [[ $(hytr_default_tt_port) == 8443 ]]
    if hytr_traefik_tt_port_check 443; then exit 1; fi
    hytr_traefik_tt_port_check 8443
    for consumer in hytr-ingress hytr-server; do
      path=$(hytr_traefik_cert "$consumer" tp-ci.test)
      cmp "$path/fullchain.pem" /etc/traefik/certificates/teleport/current/fullchain.pem
    done
    hytr_traefik_site tp-ci.test
    echo "PASS $1 actual HYTR consumers, shared hostname and reserved ports"
  )
}
hytr 0.4.6
sleep 4
files(){
  sha256sum /etc/teleport.yaml /var/lib/tp-gateway/managed /etc/systemd/system/traefik.service \
    "$dir"/{traefik.yml,dynamic/*.yml,consumers.d/*.json,hooks.d/*,certificates/*/current/*.pem}
}
files >before
menu(){
  printf '%s\ny\n0\n' "$1" | timeout 300 script -qec 'TP_UI=ascii bash /ci/tp.sh' /dev/null >session
  tr -d '\r' <session | grep -F "$2" || { tail -n 30 session; return 1; }
}
if [[ $1 == upgrade ]]; then
  # Reject a failed activation at the systemd boundary, only for the new ELF.
  mkdir -p /run/systemd/system/traefik.service.d
  cat >/run/tp-check/start-gate <<'GATE'
#!/bin/bash
sha256sum /usr/local/bin/traefik | grep -q '^3a727a823053b5bbe3a6d2a3dff4c6cc29d267f326f9d8fad8b7c81a202de2e7 '
GATE
  chmod 755 /run/tp-check/start-gate
  printf '[Service]\nExecStartPre=/bin/bash /run/tp-check/start-gate\n' >/run/systemd/system/traefik.service.d/gate.conf
  systemctl daemon-reload
  menu 10 'Activation failed. Restoring previous Traefik.'
  rm /run/systemd/system/traefik.service.d/gate.conf
  systemctl daemon-reload
  check "$old"
  sha256sum -c --quiet before
  echo 'PASS automatic recovery after refused 3.8.3 activation'
  menu 10 'Traefik update complete'
  sha256sum -c --quiet before
  check "$new"
  backup=/var/lib/tp-gateway/traefik-3.8.1
  mv "$backup" "$backup.good"
  printf '%s' broken >"$backup"
  pid=$(systemctl show -p MainPID --value traefik)
  menu 11 'Traefik operation failed'
  test "$pid" = "$(systemctl show -p MainPID --value traefik)"
  mv -f "$backup.good" "$backup"
  echo 'PASS corrupt rollback copy refused without restart'
  menu 11 'Traefik rollback complete'
  sha256sum -c --quiet before
  check "$old"
  menu 10 'Traefik update complete'
  echo 'PASS managed update, explicit rollback, reapply'
fi
check "$new"
pid=$(systemctl show -p MainPID --value traefik)
menu 10 'Requested Traefik already running'
test "$pid" = "$(systemctl show -p MainPID --value traefik)"
sha256sum -c --quiet before
hytr 0.4.7
sleep 4
check "$new"
sha256sum -c --quiet before
tp-gateway-cert unregister hytr-ingress
tp-gateway-cert unregister hytr-server
rm "$dir/dynamic/hytr-website.yml"
sleep 4
check "$new"
curl -qfsS "https://$host/independent" | grep -Fxq preserved
test "$(wc -l <hooks)" = 1
echo 'PASS unchanged independent route, consumer and hooks, no-op PID, HYTR removal'
