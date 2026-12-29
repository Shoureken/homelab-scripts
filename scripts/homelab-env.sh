# Loads the settings saved by install.sh. Source this file; do not run it.
# The file is read every time, so a script also works from cron or ssh <host> <command>,
# and a shell opened before the last change does not use old values.
HOMELAB_ENV=${HOMELAB_ENV:-$HOME/.config/homelab-scripts/env}
if [[ -f $HOMELAB_ENV ]]; then . "$HOMELAB_ENV"; fi

# need NAME...: stop if a setting is missing
need() {
  local n missing=()
  for n in "$@"; do [[ -n ${!n-} ]] || missing+=("$n"); done
  ((${#missing[@]} == 0)) || { echo "Error: not set: ${missing[*]}. Run install.sh." >&2; exit 1; }
}
