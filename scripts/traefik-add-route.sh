#!/usr/bin/env bash
# Run on the Proxmox host. Creates a Traefik dynamic-config file inside the
# Traefik LXC for another LXC, based on its hostname.
set -euo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/homelab-env.sh"
need HOMELAB_TRAEFIK_CTID HOMELAB_BASE_DOMAIN HOMELAB_TRAEFIK_HOST
TRAEFIK_CTID=$HOMELAB_TRAEFIK_CTID
CONF_DIR=/etc/traefik/conf.d
BASE_DOMAIN=$HOMELAB_BASE_DOMAIN
. "$(dirname "${BASH_SOURCE[0]}")/pihole-lib.sh"
CNAME_TARGET=$HOMELAB_TRAEFIK_HOST

die(){ echo "Error: $*" >&2; exit 1; }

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

[[ $EUID -eq 0 ]] || die "run as root on the Proxmox host"
command -v pct >/dev/null || die "pct not found; this must run on a Proxmox host"
pct status "$TRAEFIK_CTID" | grep -q running || die "Traefik LXC $TRAEFIK_CTID is not running"

# 1) LXC ID
ask ctid "LXC ID"
[[ $ctid =~ ^[0-9]+$ ]] || die "LXC ID must be numeric"
conf=/etc/pve/lxc/$ctid.conf
[[ -f $conf ]] || die "$conf not found"
hostname=$(sed -n 's/^hostname:[[:space:]]*//p' "$conf" | head -n1)
[[ -n $hostname ]] || die "no hostname found in $conf"

# 2) Subdomain
ask subdomain "Subdomain (<name>.$BASE_DOMAIN)" "$hostname"
[[ $subdomain =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]] || die "invalid subdomain: $subdomain"

# 3) Protocol
ask proto "Internal protocol (HTTP/HTTPS)" "HTTP"
proto=${proto,,}
[[ $proto == http || $proto == https ]] || die "protocol must be HTTP or HTTPS"

# 4) Address
ask address "Internal address" "$hostname"
[[ -n $address ]] || die "address cannot be empty"

# 5) Port
ask port "Port (empty = default for protocol)" ""
if [[ -n $port ]]; then
  [[ $port =~ ^[0-9]+$ ]] && (( port >= 1 && port <= 65535 )) || die "invalid port: $port"
  url="$proto://$address:$port"
else
  url="$proto://$address"
fi

target=$CONF_DIR/$hostname.yml
tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT

cat >"$tmp" <<EOF
http:
  routers:
    $hostname:
      rule: Host(\`$subdomain.$BASE_DOMAIN\`)
      service: $hostname
      tls:
        certResolver: letsencrypt
        domains:
          - main: "$BASE_DOMAIN"
            sans:
              - "*.$BASE_DOMAIN"
      entryPoints:
        - "websecure"

  services:
    $hostname:
      loadBalancer:
        servers:
          - url: $url
EOF

echo
echo "Will create $target in LXC $TRAEFIK_CTID:"
echo "------------------------------------------"
cat "$tmp"
echo "------------------------------------------"
echo "Pi-hole CNAME: $subdomain.$BASE_DOMAIN -> $CNAME_TARGET"
if [[ ${AUTO_YES:-} != 1 ]]; then
  read -rp "Create? [Y/n]: " ok
  [[ ${ok:-Y} =~ ^[Yy]$ ]] || die "aborted"
fi

if pct exec "$TRAEFIK_CTID" -- test -e "$target"; then
  # Non-interactive runs never overwrite.
  [[ ${AUTO_YES:-} != 1 ]] || die "$target already exists; not overwriting"
  read -rp "$target already exists. Overwrite? [y/N]: " ow
  [[ ${ow:-N} =~ ^[Yy]$ ]] || die "aborted, existing file kept"
fi

pct push "$TRAEFIK_CTID" "$tmp" "$target"
echo "Traefik file created; it is picked up automatically if the file provider has watch: true."

# Add a local CNAME on the primary Pi-hole (v6 REST API). Idempotent.
if ! pihole_add cnameRecords "$subdomain.$BASE_DOMAIN,$CNAME_TARGET"; then
  echo "WARNING: Traefik route is in place, but check the Pi-hole CNAME: $subdomain.$BASE_DOMAIN -> $CNAME_TARGET" >&2
  exit 1
fi

# Confirm Pi-hole answers with the CNAME and resolves it to an address.
dns_check() {
  local name=$1 server=$2 out ips t
  if ! command -v dig >/dev/null; then
    echo "WARNING: DNS check skipped; 'dig' is not installed (apt install dnsutils)." >&2
    return 0
  fi
  for ((t = 0; t < 10; t++)); do
    out=$(dig +short +time=2 +tries=1 "@$server" "$name" A 2>/dev/null) || out=
    ips=$(grep -E '^[0-9]+(\.[0-9]+){3}$' <<<"$out" || true)
    if grep -qix "$CNAME_TARGET\.\?" <<<"$out" && [[ -n $ips ]]; then
      echo "DNS OK: $name -> $CNAME_TARGET -> $(tr '\n' ' ' <<<"$ips")"
      return 0
    fi
    sleep 1
  done
  echo "DNS check FAILED: @$server did not resolve $name via $CNAME_TARGET (got: ${out:-nothing})" >&2
  return 1
}

for s in "${PIHOLE_SERVERS[@]}"; do
  dns_check "$subdomain.$BASE_DOMAIN" "$s" || exit 1
done
echo "Done."
