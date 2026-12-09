#!/usr/bin/env bash
set -Eeuo pipefail
cd "$(dirname "$0")/.."
source ./tp-test.sh
scratch=$(mktemp -d); trap 'rm -rf "$scratch"' EXIT
LOG=$scratch/log; mkdir "$scratch/backup"; : >"$scratch/backup/firewall"
# Simulate two zones in both scopes, multiple ports, partial failure and resume.
for scope in runtime permanent; do
  for zone in public home; do
    printf '%s\n' ssh >"$scratch/$scope-$zone.services"
    printf '%s\n' 22/tcp 2222/tcp 443/tcp >"$scratch/$scope-$zone.ports"
    : >"$scratch/$scope-$zone.rich"
  done
done
firewall-cmd(){
  local scope=runtime zone arg file value
  local -a actions=()
  printf '%s\n' "$*" >>"$scratch/calls"
  for arg in "$@"; do case "$arg" in --permanent) scope=permanent;; --zone=*) zone=${arg#*=};; *) actions+=("$arg");; esac; done
  if [[ ${actions[0]} == --list-all-zones ]]; then
    for zone in home public; do
      printf '%s' "$zone"; [[ $zone != public ]] || printf ' (default, active)'; printf '\n'
      printf '  services: %s\n' "$(xargs <"$scratch/$scope-$zone.services")"
      printf '  ports: %s\n' "$(xargs <"$scratch/$scope-$zone.ports")"
      printf '  rich rules:\n'; sed 's/^/        /' "$scratch/$scope-$zone.rich"
    done
    return 0
  fi
  for arg in "${actions[@]}"; do
    value=${arg#*=}
    case "$arg" in
      --add-rich-rule=*) file=rich;;
      --remove-rich-rule=*) file=rich;;
      --add-service=*|--remove-service=*) file=services;;
      --add-port=*|--remove-port=*) file=ports;;
      *) return 1;;
    esac
    file="$scratch/$scope-$zone.$file"
    case "$arg" in
      --add-*) grep -Fxq "$value" "$file" || printf '%s\n' "$value" >>"$file";;
      --remove-*) grep -Fxv "$value" "$file" >"$file.new" || :; mv "$file.new" "$file";;
    esac
    if [[ -e $scratch/fail ]]; then rm "$scratch/fail"; return 1; fi
  done
}
touch "$scratch/fail"
if fw_apply "$scratch/backup" 22 2222; then exit 1; fi
fw_apply "$scratch/backup" 22 2222
fw_verify 22 2222
cp "$scratch/backup/firewall" "$scratch/journal"
: >"$scratch/calls"
fw_apply "$scratch/backup" 22 2222
cmp "$scratch/journal" "$scratch/backup/firewall"
[[ $(wc -l <"$scratch/calls") == 4 ]]
for scope in runtime permanent; do for zone in public home; do grep -Fxq 443/tcp "$scratch/$scope-$zone.ports"; done; done
fw_restore "$scratch/backup/firewall"
fw_restore "$scratch/backup/firewall"
for scope in runtime permanent; do for zone in public home; do
  grep -Fxq ssh "$scratch/$scope-$zone.services"
  grep -Fxq 22/tcp "$scratch/$scope-$zone.ports"
  grep -Fxq 2222/tcp "$scratch/$scope-$zone.ports"
  grep -Fxq 443/tcp "$scratch/$scope-$zone.ports"
  [[ ! -s $scratch/$scope-$zone.rich ]]
done; done
# A custom sshd port must NOT leave the firewalld SSH service allowed on port 22.
if fw_verify 2222; then echo 'Unexpected SSH service allowance with a custom port' >&2; exit 1; fi
fw_apply "$scratch/backup" 2222
fw_verify 2222
for scope in runtime permanent; do for zone in public home; do
  if grep -Fxq ssh "$scratch/$scope-$zone.services"; then
    echo "SSH service still allowed: $zone ($scope)" >&2; exit 1
  fi
done; done
fw_restore "$scratch/backup/firewall"
for scope in runtime permanent; do for zone in public home; do
  grep -Fxq ssh "$scratch/$scope-$zone.services"
done; done
echo 'PASS firewalld custom-port-only lockdown also removes ssh service in every zone/scope'
echo 'PASS firewalld partial failure, resume, no-op, multi-port batches and selective restore'
