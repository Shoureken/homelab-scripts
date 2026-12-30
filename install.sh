#!/bin/sh
# Installs or updates the homelab scripts for the current user. See README.md.
#   HOMELAB_SCRIPTS_DIR  where the scripts go (default: ~/scripts)
#   HOMELAB_REF          branch, tag or commit to install (default: main)
# Everything is in main(), called on the last line, so a partial download does nothing.
set -eu

REPO=Shoureken/homelab-scripts

# One "NAME|type|question" per line. To add a setting: add a line here and use $NAME in the script.
# The types are in options() and problem(). OpenWrt comes before the networks, which are read from it.
SETTINGS='HOMELAB_OPENWRT_CTID|lxc:openwrt|OpenWrt LXC ID
HOMELAB_TRAEFIK_CTID|lxc:traefik|Traefik LXC ID
HOMELAB_TRAEFIK_HOST|domain|DNS name of Traefik, e.g. traefik.local.example.com
HOMELAB_BASE_DOMAIN|domain|Domain for services, e.g. local.example.com
HOMELAB_DEV_DOMAIN|domain|Domain for device addresses, e.g. dev.example.com
HOMELAB_LAN_PREFIX|lan:vmbr0|Home LAN network (vmbr0), first three numbers of the address
HOMELAB_VMBR1_PREFIX|net:vmbr1|vmbr1 network, first three numbers of the address
HOMELAB_VPN_PREFIX|net:vmbrVPN|vmbrVPN network, first three numbers of the address (leave empty if there is none)
HOMELAB_PIHOLE_SERVERS|ips|Pi-hole IP address, without http:// (several: separate with spaces)
PIHOLE_PASSWORD|text|Pi-hole web password
HOMELAB_BACKUP_STORAGE|storage|Proxmox storage for backups before app updates'

die() { echo "Error: $*" >&2; exit 1; }

# saved NAME: value in the env file, for shells that did not load it
saved() {
  [ -f "$ENV_FILE" ] || return 0
  (unset "$1"; . "$ENV_FILE"; eval "printf '%s' \"\${$1-}\"")
}

# first three numbers of the addresses in "ip -4 -o addr" output
prefixes() { awk '{split($4, a, "."); print a[1] "." a[2] "." a[3]}' | sort -u; }

guests() { pct list 2>/dev/null </dev/null | awk 'NR > 1 {print $1 "|" $NF}'; }

# options type: what this Proxmox host offers, one "value|label" per line; nothing if unknown
options() {
  case $1 in
    lxc:*)
      # the containers with that name, or all of them if there is none
      guests | grep -i "|.*${1#*:}" || guests
      ;;
    storage) pvesm status --content backup 2>/dev/null </dev/null | awk 'NR > 1 {print $1 "|" $2 ", " $3}' ;;
    lan:*) ip -4 -o addr show dev "${1#*:}" 2>/dev/null | prefixes | sed "s/\$/|${1#*:} on this host/" ;;
    net:*)
      # OpenWrt is the gateway of these networks: read its address on that bridge
      dev=$(pct config "${HOMELAB_OPENWRT_CTID:-0}" 2>/dev/null </dev/null |
        grep -E "^net[0-9]+:.*bridge=${1#*:}(,|\$)" | sed 's/.*name=\([^,]*\).*/\1/' | head -n 1)
      [ -n "$dev" ] || return 0
      pct exec "$HOMELAB_OPENWRT_CTID" -- ip -4 -o addr show dev "$dev" 2>/dev/null </dev/null |
        prefixes | sed "s/\$/|${1#*:} on OpenWrt/"
      ;;
  esac
}

# problem type value: says what is wrong with a value; nothing if it is fine
problem() {
  case $1 in
    lxc:*)
      all=$(guests)
      if [ -n "$all" ]; then
        printf '%s\n' "$all" | grep -q "^$2|" || echo "there is no LXC with that ID on this host"
      else
        case $2 in *[!0-9]*) echo "it must be a number" ;; esac
      fi
      ;;
    lan:* | net:* | storage)
      # what the host reports is right; without it only the form can be checked
      if [ -n "$choices" ]; then
        printf '%s\n' "$choices" | cut -d'|' -f1 | grep -qxF -e "$2" || echo "this host does not have it"
      elif [ "$1" != storage ]; then
        printf '%s\n' "$2" | grep -qE '^[0-9]{1,3}(\.[0-9]{1,3}){2}$' || echo "it must be three numbers, such as 10.0.0"
      fi
      ;;
    ips)
      printf '%s\n' "$2" | grep -qE '^ *[0-9]{1,3}(\.[0-9]{1,3}){3}( +[0-9]{1,3}(\.[0-9]{1,3}){3})* *$' ||
        echo "it must be an IP address, such as 10.0.0.2"
      ;;
    domain)
      printf '%s\n' "$2" | grep -qE '^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$' ||
        echo "it must be a name such as local.example.com, without http://"
      ;;
  esac
}

# load NAME: sets it to the value in use. The saved value is the one the scripts use; this shell
# may still have an older one.
load() {
  current=$(saved "$1")
  [ -n "$current" ] || eval "current=\${$1-}"
  eval "$1=\$current"
  export "$1"
}

# all_set: does every setting have a value that can be right? Also loads them all.
all_set() {
  result=0
  while IFS='|' read -r name type question <&3; do
    load "$name"
    choices=$(options "$type" || true)
    if [ -n "$current" ]; then
      [ -z "$(problem "$type" "$current")" ] || result=1
    elif [ "$name" != HOMELAB_VPN_PREFIX ] || [ -n "$choices" ]; then
      # only the VPN network may be empty, on a host that has none
      result=1
    fi
  done 3<<EOF
$SETTINGS
EOF
  return $result
}

# wants_change: yes or no, Enter means no
wants_change() {
  while :; do
    printf 'All settings already have a value. Do you want to change them? [y/N]: '
    IFS= read -r answer || { echo; return 1; }
    case $answer in
      [Yy] | [Yy][Ee][Ss]) return 0 ;;
      '' | [Nn] | [Nn][Oo]) return 1 ;;
    esac
    echo "  please answer y or n"
  done
}

# ask NAME type "question": sets and exports NAME; an empty answer keeps the value in brackets
ask() {
  load "$1"
  choices=$(options "$2" || true)
  default=$current
  echo
  if [ -n "$current" ]; then
    wrong=$(problem "$2" "$current")
    if [ -n "$wrong" ]; then
      echo "The current value '$current' cannot be used: $wrong."
      default=
    fi
  fi
  if [ -z "$default" ] && [ -n "$choices" ] && [ "$(printf '%s\n' "$choices" | wc -l)" -eq 1 ]; then
    default=${choices%%|*}
  fi
  if [ -n "$choices" ]; then
    echo "$3:"
    printf '%s\n' "$choices" | awk -F'|' '{printf "  %d) %s  (%s)\n", NR, $1, $2}'
    question="Number from the list"
    case $2 in lxc:*) question="Number from the list, or another LXC ID" ;; esac
  else
    question=$3
  fi

  while :; do
    printf '%s [%s]: ' "$question" "${default:-not set}"
    eof=
    IFS= read -r answer || eof=1
    if [ -z "$answer" ]; then
      answer=$default
      if [ -n "$eof" ]; then
        echo
        answer=${default:-$current}
        break
      fi
      [ -n "$answer" ] || [ -z "$current" ] || { echo "  a new value is needed"; continue; }
      break
    fi
    if [ -n "$choices" ] && ! printf '%s\n' "$choices" | cut -d'|' -f1 | grep -qxF -e "$answer"; then
      # not a value from the list, so maybe its number
      picked=$(printf '%s\n' "$choices" | awk -F'|' -v n="$answer" 'NR "" == n "" {print $1}')
      answer=${picked:-$answer}
    fi
    wrong=$(problem "$2" "$answer")
    [ -n "$wrong" ] || break
    echo "  '$answer' cannot be used: $wrong"
    [ -z "$eof" ] || { answer=${default:-$current}; break; }
  done
  eval "$1=\$answer"
  export "$1"
  if [ -n "$answer" ]; then
    [ -z "$choices" ] || echo "  -> $answer"
  else
    echo "  left empty; run this again to set it"
  fi
}

# save NAME: writes NAME to the env file, replacing the old value
save() {
  eval "value=\$$1"
  [ -n "$value" ] || return 0
  new=$ENV_FILE.new
  { grep -v "^export $1=" "$ENV_FILE" || true; } >"$new"
  printf "export %s='%s'\n" "$1" "$(printf '%s' "$value" | sed "s/'/'\\\\''/g")" >>"$new"
  mv "$new" "$ENV_FILE"
}

# Make every new shell of this user load the env file
load_from() {
  if [ -f "$1" ] && grep -qF "$ENV_FILE" "$1"; then return 0; fi
  printf '\n# homelab-scripts\nif [ -f "%s" ]; then . "%s"; fi\n' "$ENV_FILE" "$ENV_FILE" >>"$1"
  echo "  added to $1"
}

main() {
  umask 077
  DEST=${HOMELAB_SCRIPTS_DIR:-$HOME/scripts}
  ENV_FILE=$HOME/.config/homelab-scripts/env
  for c in curl tar; do command -v "$c" >/dev/null || die "$c is not installed"; done
  command -v bash >/dev/null || echo "WARNING: the scripts need bash, which is not installed" >&2

  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  echo "Downloading $REPO (${HOMELAB_REF:-main})..."
  curl -fsSL -o "$tmp/repo.tar.gz" \
    "https://github.com/$REPO/archive/${HOMELAB_REF:-main}.tar.gz" || die "download failed"
  mkdir "$tmp/repo"
  tar -xzf "$tmp/repo.tar.gz" -C "$tmp/repo"
  set -- "$tmp"/repo/*/scripts
  [ -d "$1" ] || die "no scripts folder in the download"
  src=$1

  if ! all_set || wants_change; then
    echo "Press Enter to keep the value in [brackets]."
    while IFS='|' read -r name type question <&3; do
      ask "$name" "$type" "$question"
    done 3<<EOF
$SETTINGS
EOF
  fi

  mkdir -p "$(dirname "$ENV_FILE")"
  [ -f "$ENV_FILE" ] || : >"$ENV_FILE"
  chmod 600 "$ENV_FILE"
  while IFS='|' read -r name type question; do save "$name"; done <<EOF
$SETTINGS
EOF
  echo
  echo "Values saved in $ENV_FILE"
  case ${SHELL-} in
    */zsh) load_from "$HOME/.zshrc" ;;
    */bash) load_from "$HOME/.bashrc" ;;
  esac
  load_from "$HOME/.profile"

  echo "Scripts in $DEST:"
  mkdir -p "$DEST"
  backup=$DEST/.backup/$(date +%Y%m%d-%H%M%S)
  for f in "$src"/*; do
    name=${f##*/}
    if [ ! -e "$DEST/$name" ]; then
      state=new
    elif cmp -s "$f" "$DEST/$name"; then
      state=unchanged
    else
      state=updated
      mkdir -p "$backup"
      cp -p "$DEST/$name" "$backup/$name"
    fi
    # mv, so a script that is running now is not changed under it
    cp "$f" "$DEST/.$name.new"
    chmod 700 "$DEST/.$name.new"
    mv "$DEST/.$name.new" "$DEST/$name"
    echo "  $state: $name"
  done
  [ ! -d "$backup" ] || echo "Old versions kept in $backup"
  echo "Done. Open a new shell, or run: . $ENV_FILE"
}

main "$@"
