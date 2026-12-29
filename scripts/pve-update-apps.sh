#!/usr/bin/env bash
# Update all running Proxmox LXC apps via community-scripts update-apps.sh.
# Run on the Proxmox VE host as root.

set -euo pipefail

SCRIPT_URL="https://raw.githubusercontent.com/community-scripts/ProxmoxVE/main/tools/pve/update-apps.sh"
LOG_FILE="/var/log/pve-update-apps.log"
. "$(dirname "${BASH_SOURCE[0]}")/homelab-env.sh"
need HOMELAB_BACKUP_STORAGE

if [[ $EUID -ne 0 ]]; then
  echo "Run as root on the Proxmox host." >&2
  exit 1
fi

echo "=== $(date '+%F %T') starting update-apps ===" | tee -a "$LOG_FILE"

export var_container=all_running
export var_backup=yes
export var_backup_storage=$HOMELAB_BACKUP_STORAGE
export var_unattended=yes
export var_skip_confirm=yes
export var_auto_reboot=yes
export var_continue_on_error=yes
export var_tags=autoupdate

bash -c "$(curl -fsSL "$SCRIPT_URL")" 2>&1 | tee -a "$LOG_FILE"

echo "=== $(date '+%F %T') finished ===" | tee -a "$LOG_FILE"
