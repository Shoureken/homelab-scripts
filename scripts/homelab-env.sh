# Loads the settings saved by install.sh. Source this file; do not run it.
# The file is read every time, so a script also works from cron or ssh <host> <command>,
# and a shell opened before the last change does not use old values.
HOMELAB_ENV=${HOMELAB_ENV:-$HOME/.config/homelab-scripts/env}
if [[ -f $HOMELAB_ENV ]]; then . "$HOMELAB_ENV"; fi

# What each script needs. A script checks all of it before it does anything.
PIHOLE_SETTINGS="HOMELAB_PIHOLE_SERVERS HOMELAB_DEV_DOMAIN PIHOLE_PASSWORD"
OPENWRT_SETTINGS="HOMELAB_OPENWRT_CTID HOMELAB_LAN_PREFIX HOMELAB_VMBR1_PREFIX $PIHOLE_SETTINGS"
TRAEFIK_SETTINGS="HOMELAB_TRAEFIK_CTID HOMELAB_BASE_DOMAIN HOMELAB_TRAEFIK_HOST $PIHOLE_SETTINGS"

# need NAME...: stop if a setting is missing, naming all the missing ones
need() {
  local n missing=
  for n in "$@"; do
    [[ -n ${!n-} || " $missing " == *" $n "* ]] || missing+="${missing:+ }$n"
  done
  [[ -z $missing ]] || { echo "Error: not set: $missing. Run install.sh." >&2; exit 1; }
}

# need_vpn <guest config>: the VPN network is only needed for a guest on vmbrVPN.
# Snapshot sections ([name]) are skipped; they repeat the net lines.
need_vpn() {
  if grep -qE '^net[0-9]+:.*bridge=vmbrVPN(,|$)' <<<"$(sed '/^\[/,$d' "$1")"; then
    need HOMELAB_VPN_PREFIX
  fi
}
