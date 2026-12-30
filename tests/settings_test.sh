#!/usr/bin/env bash
# Every script must stop before doing anything when a setting it needs is missing, and name
# all the missing ones. Uses fake commands; nothing leaves this machine.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
mkdir "$t/bin" "$t/conf"
for c in pct curl dig lxc-info tee vzdump pvesh pvesm; do
  printf '#!/bin/sh\necho "%s $*" >>"%s/calls"\necho "status: running"\n' "$c" "$t" >"$t/bin/$c"
done
chmod +x "$t"/bin/*
# copies that accept any user and read guest configs from the test folder
cp -r "$root/scripts" "$t/scripts"
sed -i "s#/etc/pve/lxc#$t/conf#; s#\[\[ \$EUID -eq 0 \]\]#true#" "$t"/scripts/*.sh
printf 'hostname: vpn\nnet0: name=eth0,bridge=vmbrVPN,hwaddr=AA:BB:CC:00:00:01,ip=dhcp\n' >"$t/conf/150.conf"

pihole='HOMELAB_PIHOLE_SERVERS HOMELAB_DEV_DOMAIN PIHOLE_PASSWORD'
openwrt="HOMELAB_OPENWRT_CTID HOMELAB_LAN_PREFIX HOMELAB_VMBR1_PREFIX $pihole"
traefik="HOMELAB_TRAEFIK_CTID HOMELAB_BASE_DOMAIN HOMELAB_TRAEFIK_HOST $pihole"
declare -A needs=(
  [openwrt-add-host.sh]=$openwrt
  [traefik-add-route.sh]=$traefik
  [add-lxc.sh]="$openwrt $traefik"
  [remove-lxc.sh]="$openwrt $traefik HOMELAB_BACKUP_STORAGE"
  [restore-lxc.sh]="$openwrt $traefik HOMELAB_BACKUP_STORAGE"
  [pve-update-apps.sh]=HOMELAB_BACKUP_STORAGE
)
failed=0
fail() { echo "FAIL: $*"; failed=1; }
# run script input [NAME=value...]
run() {
  local s=$1 input=$2; shift 2
  rm -f "$t/calls"
  printf "$input" | env -i PATH="$t/bin:$PATH" HOME="$t" "$@" bash "$t/scripts/$s" >"$t/out" 2>&1
}

for f in "$root"/scripts/*.sh; do
  s=${f##*/}
  case $s in homelab-env.sh | pihole-lib.sh) continue ;; esac
  [[ -n ${needs[$s]-} ]] || { fail "$s is not in this test; add the settings it needs"; continue; }
  names=$(tr ' ' '\n' <<<"${needs[$s]}" | sort -u)

  if run "$s" ''; then fail "$s ran with nothing set"; fi
  for n in $names; do grep -qw "$n" "$t/out" || fail "$s does not report $n when nothing is set"; done
  [[ ! -e $t/calls ]] || fail "$s did something with nothing set: $(head -n1 "$t/calls")"

  for missing in $names; do
    vars=()
    for n in $names; do [[ $n == "$missing" ]] || vars+=("$n=1"); done
    if run "$s" '' "${vars[@]}"; then fail "$s ran without $missing"; fi
    grep -q "not set: $missing\." "$t/out" || fail "$s does not stop on missing $missing"
    [[ ! -e $t/calls ]] || fail "$s did something without $missing: $(head -n1 "$t/calls")"
  done
done

# The VPN network is only needed for a guest on vmbrVPN, so it is checked once the guest is known
for s in openwrt-add-host.sh add-lxc.sh remove-lxc.sh; do
  vars=()
  for n in ${needs[$s]}; do vars+=("$n=1"); done
  if run "$s" '150\n50\n\n\n\n\ny\n' "${vars[@]}"; then fail "$s ran without the VPN network"; fi
  grep -q 'not set: HOMELAB_VPN_PREFIX\.' "$t/out" || fail "$s does not report HOMELAB_VPN_PREFIX"
  ! grep -qE 'uci|push' "$t/calls" || fail "$s changed something without the VPN network"
  ! grep -q 'Plan for' "$t/out" || fail "$s showed a plan without the VPN network"
done
((failed == 0)) || exit 1
echo "all passed"
