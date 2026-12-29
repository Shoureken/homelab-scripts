#!/bin/sh
# Installs or updates the homelab scripts for the current user. See README.md.
#   HOMELAB_SCRIPTS_DIR  where the scripts go (default: ~/scripts)
#   HOMELAB_REF          branch, tag or commit to install (default: main)
# Everything is in main(), called on the last line, so a partial download does nothing.
set -eu

REPO=Shoureken/homelab-scripts

# One "NAME|question" per line. To add a setting: add a line here and use $NAME in the script.
SETTINGS='HOMELAB_BASE_DOMAIN|Domain for services, e.g. local.example.com
HOMELAB_DEV_DOMAIN|Domain for device addresses, e.g. dev.example.com
HOMELAB_TRAEFIK_CTID|Traefik LXC ID
HOMELAB_TRAEFIK_HOST|DNS name of Traefik, e.g. traefik.local.example.com
HOMELAB_OPENWRT_CTID|OpenWrt LXC ID
HOMELAB_LAN_PREFIX|Home LAN network (vmbr0), first three numbers, e.g. 192.168.0
HOMELAB_VMBR1_PREFIX|vmbr1 network, first three numbers
HOMELAB_VPN_PREFIX|vmbrVPN network, first three numbers (empty if there is none)
HOMELAB_PIHOLE_SERVERS|Pi-hole address (several: separate with spaces)
PIHOLE_PASSWORD|Pi-hole web password
HOMELAB_BACKUP_STORAGE|Proxmox storage for backups before app updates'

die() { echo "Error: $*" >&2; exit 1; }

# saved NAME: value in the env file, for shells that did not load it
saved() {
  [ -f "$ENV_FILE" ] || return 0
  (unset "$1"; . "$ENV_FILE"; eval "printf '%s' \"\${$1-}\"")
}

# ask NAME "question": sets and exports NAME; an empty answer keeps the current value
ask() {
  eval "current=\${$1-}"
  [ -n "$current" ] || current=$(saved "$1")
  if [ -n "$current" ]; then
    printf '%s [%s]: ' "$2" "$current"
  else
    printf '%s (not set): ' "$2"
  fi
  answer=
  IFS= read -r answer || echo
  [ -n "$answer" ] || answer=$current
  eval "$1=\$answer"
  export "$1"
  [ -n "$answer" ] || echo "  $1 left empty; run this again to set it" >&2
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

  echo "Press Enter to keep the value in [brackets]."
  while IFS='|' read -r name question <&3; do
    ask "$name" "$question"
  done 3<<EOF
$SETTINGS
EOF

  mkdir -p "$(dirname "$ENV_FILE")"
  [ -f "$ENV_FILE" ] || : >"$ENV_FILE"
  chmod 600 "$ENV_FILE"
  while IFS='|' read -r name question; do save "$name"; done <<EOF
$SETTINGS
EOF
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
