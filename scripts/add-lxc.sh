#!/usr/bin/env bash
# Run on the Proxmox host. Asks once for everything, then runs
# openwrt-add-host.sh (DHCP lease + Pi-hole A record) followed by
# traefik-add-route.sh (Traefik route + Pi-hole CNAME) for one LXC.
#   add-lxc.sh [LXC ID]
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
OPENWRT_SCRIPT=$SCRIPT_DIR/openwrt-add-host.sh
TRAEFIK_SCRIPT=$SCRIPT_DIR/traefik-add-route.sh

. "$SCRIPT_DIR/homelab-env.sh"
# all of it now, so it cannot stop halfway, after OpenWrt is changed
need $OPENWRT_SETTINGS $TRAEFIK_SETTINGS
TRAEFIK_CTID=$HOMELAB_TRAEFIK_CTID
CONF_DIR=/etc/traefik/conf.d   # same as in traefik-add-route.sh
BASE_DOMAIN=$HOMELAB_BASE_DOMAIN

die() { echo "Error: $*" >&2; exit 1; }

# ask VAR "Prompt" "default"
ask() {
  local __var=$1 prompt=$2 default=${3-} reply
  if [[ -n $default ]]; then
    read -rp "$prompt [$default]: " reply
  else
    read -rp "$prompt: " reply
  fi
  printf -v "$__var" '%s' "${reply:-$default}"
}

[[ $EUID -eq 0 ]] || die "run as root on the Proxmox host"
command -v pct >/dev/null || die "pct not found; this must run on a Proxmox host"
[[ -f $OPENWRT_SCRIPT ]] || die "$OPENWRT_SCRIPT not found"
[[ -f $TRAEFIK_SCRIPT ]] || die "$TRAEFIK_SCRIPT not found"
pct status "$TRAEFIK_CTID" | grep -q running || die "Traefik LXC $TRAEFIK_CTID is not running"

# 1) LXC ID
ctid=${1-}
[[ -n $ctid ]] || ask ctid "LXC ID"
[[ $ctid =~ ^[0-9]+$ ]] || die "LXC ID must be numeric"
conf=/etc/pve/lxc/$ctid.conf
[[ -f $conf ]] || die "$conf not found"
need_vpn "$conf"
hostname=$(sed -n 's/^hostname:[[:space:]]*//p' "$conf" | head -n1)
[[ -n $hostname ]] || die "no hostname found in $conf"

# 2) OpenWrt input
ask suffix "IP suffix" "${ctid: -2}"
[[ $suffix =~ ^[0-9]{1,3}$ ]] || die "IP suffix must be numeric"

# 3) Traefik input
ask subdomain "Subdomain (<name>.$BASE_DOMAIN)" "$hostname"
[[ $subdomain =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]] || die "invalid subdomain: $subdomain"

ask proto "Internal protocol (HTTP/HTTPS)" "HTTP"
proto=${proto,,}
[[ $proto == http || $proto == https ]] || die "protocol must be HTTP or HTTPS"

ask address "Internal address" "$hostname"
[[ -n $address ]] || die "address cannot be empty"

ask port "Port (empty = default for protocol)" ""
if [[ -n $port ]]; then
  [[ $port =~ ^[0-9]+$ ]] && (( port >= 1 && port <= 65535 )) || die "invalid port: $port"
fi

# Never overwrite an existing Traefik file; fail before touching OpenWrt.
target=$CONF_DIR/$hostname.yml
if pct exec "$TRAEFIK_CTID" -- test -e "$target"; then
  die "$target already exists in LXC $TRAEFIK_CTID; remove it first or use traefik-add-route.sh"
fi

echo
echo "Plan for LXC $ctid ($hostname):"
echo "  OpenWrt: static lease(s), IP suffix $suffix"
echo "  Pi-hole: A record $hostname.$HOMELAB_DEV_DOMAIN"
echo "  Traefik: https://$subdomain.$BASE_DOMAIN -> $proto://$address${port:+:$port}"
read -rp "Apply both? [y/N]: " ok
[[ ${ok:-N} =~ ^[Yy]$ ]] || die "aborted"

export AUTO_YES=1

echo
echo "=== OpenWrt ==="
ASK_ctid=$ctid ASK_suffix=$suffix bash "$OPENWRT_SCRIPT" ||
  die "OpenWrt step failed; Traefik step not run"

echo
echo "=== Traefik ==="
ASK_ctid=$ctid ASK_subdomain=$subdomain ASK_proto=$proto \
  ASK_address=$address ASK_port=$port bash "$TRAEFIK_SCRIPT" ||
  die "Traefik step failed (OpenWrt step already applied); fix and re-run traefik-add-route.sh"

echo
echo "All done for LXC $ctid ($hostname)."
