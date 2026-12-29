#!/usr/bin/env bash
# Run on the Proxmox host. For one LXC, adds to the OpenWrt LXC:
#   - a static DHCP lease per net on vmbr1 / vmbrVPN
#   - one SSH port forward (prefers the vmbr1 net)
# and adds <hostname>.<dev domain> to the primary Pi-hole. A guest on the
# home LAN gets its home address there.
set -euo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/homelab-env.sh"
need HOMELAB_OPENWRT_CTID HOMELAB_LAN_PREFIX HOMELAB_VMBR1_PREFIX
OPENWRT_CTID=$HOMELAB_OPENWRT_CTID
NET_VMBR1_PREFIX=$HOMELAB_VMBR1_PREFIX
NET_VPN_PREFIX=${HOMELAB_VPN_PREFIX-}   # only needed for guests on vmbrVPN
LAN_RE=${HOMELAB_LAN_PREFIX//./\\.}

die() { echo "Error: $*" >&2; exit 1; }

# ask VAR "Prompt" "default"
ask() {
  local __var=$1 prompt=$2 default=${3-} reply preset=ASK_$1
  # ASK_<var> (even if empty) answers the prompt non-interactively
  if [[ -n ${!preset+x} ]]; then
    printf -v "$__var" '%s' "${!preset}"
    return
  fi
  if [[ -n $default ]]; then
    read -rp "$prompt [$default]: " reply
  else
    read -rp "$prompt: " reply
  fi
  printf -v "$__var" '%s' "${reply:-$default}"
}

. "$(dirname "${BASH_SOURCE[0]}")/pihole-lib.sh"

owrt() { pct exec "$OPENWRT_CTID" -- "$@"; }

[[ $EUID -eq 0 ]] || die "run as root on the Proxmox host"
command -v pct >/dev/null || die "pct not found; this must run on a Proxmox host"
pct status "$OPENWRT_CTID" | grep -q running || die "OpenWrt LXC $OPENWRT_CTID is not running"

# 1) LXC ID
ask ctid "LXC ID"
[[ $ctid =~ ^[0-9]+$ ]] || die "LXC ID must be numeric"
conf=/etc/pve/lxc/$ctid.conf
[[ -f $conf ]] || die "$conf not found"

# Only the main section; snapshot sections ([name]) repeat the net lines.
main=$(sed '/^\[/,$d' "$conf")
hostname=$(sed -n 's/^hostname:[[:space:]]*//p' <<<"$main" | head -n1)
[[ -n $hostname ]] || die "no hostname found in $conf"

# Home LAN address, if the guest has a net on vmbr0: static from the config,
# otherwise what the running guest has now.
home_ip=
if grep -qE '^net[0-9]+:.*bridge=vmbr0(,|$)' <<<"$main"; then
  home_ip=$(grep -E '^net[0-9]+:.*bridge=vmbr0(,|$)' <<<"$main" |
    grep -oP "(?<=,ip=)$LAN_RE\.[0-9]+" | head -n1 || true)
  [[ -n $home_ip ]] || home_ip=$(lxc-info -n "$ctid" -iH 2>/dev/null |
    grep -m1 "^$LAN_RE\." || true)
  [[ -n $home_ip ]] || echo "WARNING: $hostname is on vmbr0 but its home address is unknown (stopped?)." >&2
fi

# add_dev_record <ip>: a failure only warns, so the other steps still run
add_dev_record() {
  pihole_add hosts "$1 $hostname.$DEV_DOMAIN" ||
    echo "WARNING: add the A record by hand: $hostname.$DEV_DOMAIN -> $1" >&2
}

# Collect nets on vmbr1 / vmbrVPN as "bridge mac"
nets=()
while IFS= read -r line; do
  bridge=$(grep -oP '(?<=bridge=)[^,]+' <<<"$line" || true)
  mac=$(grep -oP '(?<=hwaddr=)[^,]+' <<<"$line" || true)
  [[ $bridge == vmbr1 || $bridge == vmbrVPN ]] || continue
  [[ -n $mac ]] || continue
  nets+=("$bridge $mac")
done < <(grep -E '^net[0-9]+:' <<<"$main" || true)

if ((${#nets[@]} == 0)); then
  echo "No nets on vmbr1/vmbrVPN found in $conf; no lease or forward needed."
  if [[ -n $home_ip ]]; then
    echo "Pi-hole A record: $hostname.$DEV_DOMAIN -> $home_ip"
    if [[ ${AUTO_YES:-} != 1 ]]; then
      ask ok "Apply? (y/N)" "N"
      [[ $ok =~ ^[Yy]$ ]] || die "aborted"
    fi
    add_dev_record "$home_ip"
  fi
  exit 0
fi

# 2) IP suffix
ask suffix "IP suffix" "${ctid: -2}"
[[ $suffix =~ ^[0-9]{1,3}$ ]] || die "IP suffix must be numeric"

# Build plan: dhcp hosts + SSH target (prefer vmbr1)
ssh_ip=
hosts=()   # "name ip mac"
for n in "${nets[@]}"; do
  read -r bridge mac <<<"$n"
  if [[ $bridge == vmbr1 ]]; then
    ip=$NET_VMBR1_PREFIX.$suffix; name=$hostname
    ssh_ip=$ip
  else
    need HOMELAB_VPN_PREFIX
    ip=$NET_VPN_PREFIX.$suffix; name=$hostname-vpn
    [[ -n $ssh_ip ]] || ssh_ip=$ip
  fi
  hosts+=("$name $ip $mac")
done
# vmbr1 wins even if vmbrVPN was listed first
for h in "${hosts[@]}"; do
  read -r name ip _ <<<"$h"
  [[ $ip == $NET_VMBR1_PREFIX.* ]] && ssh_ip=$ip
done
ssh_port=22$suffix
dev_ip=${home_ip:-$ssh_ip}

echo
echo "Plan for LXC $ctid ($hostname) on OpenWrt $OPENWRT_CTID:"
for h in "${hosts[@]}"; do
  read -r name ip mac <<<"$h"
  echo "  static lease: $name  $ip  $mac"
done
echo "  ssh forward:  wan:$ssh_port -> $ssh_ip:22 (${hostname}-ssh)"
echo "  A record:     $hostname.$DEV_DOMAIN -> $dev_ip"
if [[ ${AUTO_YES:-} != 1 ]]; then
  ask ok "Apply? (y/N)" "N"
  [[ $ok =~ ^[Yy]$ ]] || die "aborted"
fi

# 3) Apply, skipping entries that already exist
dhcp_dump=$(owrt uci show dhcp)
fw_dump=$(owrt uci show firewall)
changed_dhcp=0
changed_fw=0

for h in "${hosts[@]}"; do
  read -r name ip mac <<<"$h"
  if grep -qiF "'$mac'" <<<"$dhcp_dump"; then
    echo "skip: lease for $mac already exists"
    continue
  fi
  owrt uci add dhcp host >/dev/null
  owrt uci set "dhcp.@host[-1].name=$name"
  owrt uci set "dhcp.@host[-1].dns=1"
  owrt uci set "dhcp.@host[-1].ip=$ip"
  owrt uci set "dhcp.@host[-1].leasetime=7d"
  owrt uci add_list "dhcp.@host[-1].mac=$mac"
  changed_dhcp=1
done

if grep -qF "name='${hostname}-ssh'" <<<"$fw_dump"; then
  echo "skip: firewall redirect ${hostname}-ssh already exists"
else
  owrt uci add firewall redirect >/dev/null
  owrt uci set "firewall.@redirect[-1].dest=lan"
  owrt uci set "firewall.@redirect[-1].target=DNAT"
  owrt uci set "firewall.@redirect[-1].name=${hostname}-ssh"
  owrt uci set "firewall.@redirect[-1].family=ipv4"
  owrt uci add_list "firewall.@redirect[-1].proto=tcp"
  owrt uci set "firewall.@redirect[-1].src=wan"
  owrt uci set "firewall.@redirect[-1].src_dport=$ssh_port"
  owrt uci set "firewall.@redirect[-1].dest_ip=$ssh_ip"
  owrt uci set "firewall.@redirect[-1].dest_port=22"
  changed_fw=1
fi

if ((changed_dhcp)); then
  owrt uci commit dhcp
  owrt /etc/init.d/dnsmasq reload
fi
if ((changed_fw)); then
  owrt uci commit firewall
  owrt /etc/init.d/firewall reload
fi

echo "Entries applied."
add_dev_record "$dev_ip"

# 4) Restart the LXC so it picks up its lease, then verify the assignments.
#    Only needed when a lease was added; firewall changes don't affect the guest.
if ((! changed_dhcp)); then
  echo "No new leases; skipping LXC restart."
  exit 0
fi

ADDR_TIMEOUT=90

echo "Restarting LXC $ctid..."
if pct status "$ctid" | grep -q running; then
  pct reboot "$ctid"
else
  pct start "$ctid"
fi

# pct reboot returns before the guest is down; give it a moment, then wait for running.
sleep 3
for ((t = 0; t < ADDR_TIMEOUT; t++)); do
  pct status "$ctid" | grep -q running && break
  sleep 1
done
pct status "$ctid" | grep -q running || die "LXC $ctid did not come back up within ${ADDR_TIMEOUT}s"

# Retry briefly: pct exec can fail right after the guest reports running.
have_ip=0
for ((t = 0; t < 10; t++)); do
  if pct exec "$ctid" -- sh -c 'command -v ip' >/dev/null 2>&1; then
    have_ip=1
    break
  fi
  sleep 1
done
if ((! have_ip)); then
  echo "WARNING: address check skipped; 'ip' is not available in LXC $ctid." >&2
  echo "Done (addresses not verified)."
  exit 0
fi

# ct_ip <mac>: IPv4 address on the guest interface with that MAC (empty if none)
ct_ip() {
  local mac=${1,,} ifname
  ifname=$(pct exec "$ctid" -- ip -o link 2>/dev/null |
    awk -v m="$mac" 'tolower($0) ~ "link/ether " m {sub(/@.*/, "", $2); sub(/:$/, "", $2); print $2; exit}') || true
  [[ -n $ifname ]] || return 0
  pct exec "$ctid" -- ip -4 -o addr show dev "$ifname" 2>/dev/null |
    awk '{split($4, a, "/"); print a[1]; exit}' || true
}

echo "Waiting up to ${ADDR_TIMEOUT}s for the LXC to get its addresses..."
failed=0
for h in "${hosts[@]}"; do
  read -r name ip mac <<<"$h"
  got=
  for ((t = 0; t < ADDR_TIMEOUT; t++)); do
    got=$(ct_ip "$mac")
    [[ $got == "$ip" ]] && break
    sleep 1
  done
  if [[ $got == "$ip" ]]; then
    echo "OK:   $name $mac -> $got"
  else
    echo "FAIL: $name $mac expected $ip, got ${got:-no address}" >&2
    failed=1
  fi
done

((failed == 0)) || die "some addresses do not match the expected ones"
echo "Done. All assigned addresses are correct."
