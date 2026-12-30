#!/usr/bin/env bash
# Runs openwrt-add-host.sh with fake Proxmox tools: which entries does it add?
# SRC=<folder> tests the scripts of another folder.
root=$(cd "$(dirname "$0")/.." && pwd)
src=${SRC:-$root/scripts}
t=$(mktemp -d); trap 'rm -rf "${t:?}"' EXIT
bad=0
fail() { echo "FAIL: $*"; sed 's/^/    /' "$t/out" "$t/log"; bad=1; }

mkdir -p "$t/bin" "$t/scripts" "$t/conf" "$t/home"
sed -e "s#/etc/pve/lxc#$t/conf#" -e '/EUID -eq 0/d' "$src/openwrt-add-host.sh" >"$t/scripts/openwrt-add-host.sh"
cp "$src/homelab-env.sh" "$t/scripts/"
sed -i "s#/etc/pve/lxc#$t/conf#" "$t/scripts/homelab-env.sh"
echo 'DEV_DOMAIN=$HOMELAB_DEV_DOMAIN; pihole_add() { echo "pihole $*" >>"$T/log"; }' >"$t/scripts/pihole-lib.sh"
printf '#!/bin/sh\n' >"$t/bin/sleep"
printf '#!/bin/sh\necho 10.0.0.77\n' >"$t/bin/lxc-info"
cat >"$t/bin/pct" <<'P'
#!/bin/bash
case "$*" in
  status*) echo "status: running" ;;
  "exec 10 -- uci show dhcp") cat "$T/dhcp" ;;
  "exec 10 -- uci show"*) ;;
  "exec 10 -- "*) shift 3; echo "$*" >>"$T/log" ;;
  *"ip -o link") printf '2: eth0@if9: <UP> link/ether aa:00:00:00:00:01 x\n3: eth1@if9: <UP> link/ether aa:00:00:00:00:02 x\n' ;;
  *"show dev eth0") echo "2: eth0 inet 10.0.1.50/24 x" ;;
  *"show dev eth1") echo "3: eth1 inet 10.0.2.50/24 x" ;;
  exec*) ;;
  *) echo "pct $*" >>"$T/log" ;;
esac
P
chmod +x "$t"/bin/*

run() {
  : >"$t/log"
  PATH="$t/bin:$PATH" HOME="$t/home" T="$t" AUTO_YES=1 ASK_ctid=150 ASK_suffix=50 \
    HOMELAB_OPENWRT_CTID=10 HOMELAB_TRAEFIK_CTID=12 HOMELAB_LAN_PREFIX=10.0.0 HOMELAB_VMBR1_PREFIX=10.0.1 \
    HOMELAB_VPN_PREFIX=10.0.2 HOMELAB_PIHOLE_SERVERS=10.0.0.2 PIHOLE_PASSWORD=x \
    HOMELAB_BASE_DOMAIN=local.example.com HOMELAB_DEV_DOMAIN=dev.example.com HOMELAB_TRAEFIK_HOST=t.local.example.com \
    bash "$t/scripts/openwrt-add-host.sh" >"$t/out" 2>&1 </dev/null
}
logged() { grep -qF -- "$1" "$t/log" || fail "$name: missing: $1"; }

one='net0: name=eth0,bridge=vmbr1,hwaddr=AA:00:00:00:00:01,ip=dhcp'
vpn='net1: name=eth1,bridge=vmbrVPN,hwaddr=AA:00:00:00:00:02,ip=dhcp'
home='net2: name=eth2,bridge=vmbr0,hwaddr=AA:00:00:00:00:03,ip=dhcp'

# check NAME ADDRESS NET...: the expected DNS address, and never a change to the firewall
check() {
  name=$1 want=$2; shift 2
  { echo 'hostname: app'; printf '%s\n' "$@"; } >"$t/conf/150.conf"
  run || fail "$name: failed"
  logged "pihole hosts $want app.dev.example.com"
  ! grep -qE 'firewall|redirect' "$t/log" || fail "$name: changed the firewall"
  ! grep -qi 'forward' "$t/out" || fail "$name: mentions a forward"
}
: >"$t/dhcp"
check vmbr1 10.0.1.50 "$one"
logged 'uci set dhcp.@host[-1].ip=10.0.1.50'; logged 'uci commit dhcp'; logged 'pct reboot 150'
check vpn 10.0.2.50 "$vpn"
logged 'uci set dhcp.@host[-1].name=app-vpn'; logged 'uci set dhcp.@host[-1].ip=10.0.2.50'
check "vpn first" 10.0.1.50 "$vpn" "$one"
check "home and vmbr1" 10.0.0.77 "$home" "$one"
check "home only" 10.0.0.77 "$home"
! grep -q uci "$t/log" || fail "home only: changed OpenWrt"
echo "dhcp.@host[0].mac='AA:00:00:00:00:01'" >"$t/dhcp"
check "lease exists" 10.0.1.50 "$one"
! grep -qE 'uci|reboot' "$t/log" || fail "lease exists: changed OpenWrt or restarted"
((bad == 0)) || exit 1
echo "all passed"
