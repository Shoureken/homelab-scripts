#!/usr/bin/env bash
# Run on the Proxmox host. Restores an LXC from HOMELAB_BACKUP_STORAGE as a new LXC:
# finds its backups by LXC ID or guest name, asks which one and under which ID,
# restores it, and then offers to run add-lxc.sh for it. It never overwrites an LXC.
#   restore-lxc.sh [LXC ID or guest name]
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$SCRIPT_DIR/homelab-env.sh"
# also what add-lxc.sh needs, so that cannot fail after the restore
need HOMELAB_BACKUP_STORAGE $OPENWRT_SETTINGS $TRAEFIK_SETTINGS
STORAGE=$HOMELAB_BACKUP_STORAGE

die() { echo "Error: $*" >&2; exit 1; }
leave() { echo "Nothing restored."; exit 0; }
# Only question() reads what you type; other commands would otherwise take it
exec 3<&0 </dev/null
question() { read -u 3 -rp "$1" "$2" || { echo; leave; }; }

[[ $EUID -eq 0 ]] || die "run as root on the Proxmox host"
for c in pct pvesh pvesm perl; do command -v "$c" >/dev/null || die "$c not found; this must run on a Proxmox host"; done

# 1) The backups of this ID or name, newest first
wanted=${1-}
[[ -n $wanted ]] || question "LXC ID or guest name to restore (Enter to exit): " wanted
[[ -n $wanted ]] || leave

# "volume|ID|date|size|protected" of the LXC backups that can match. For a name the notes say
# which to open; the real name is inside the backup, because an ID can be used again.
found=$(pvesh get "/nodes/$(hostname -s)/storage/$STORAGE/content" --content backup --output-format json |
  WANTED=$wanted perl -MJSON::PP -MPOSIX=strftime -0777 -ne '
    my $w = lc $ENV{WANTED};
    for (sort { $b->{ctime} <=> $a->{ctime} } @{decode_json($_)}) {
      next unless ($_->{subtype} // "") eq "lxc" || $_->{volid} =~ /vzdump-lxc-/;
      my $note = lc($_->{notes} // "");
      next unless $w =~ /^\d+$/ ? $_->{vmid} == $w : ($note eq "" || index($note, $w) >= 0);
      print join("|", $_->{volid}, $_->{vmid}, strftime("%Y-%m-%d %H:%M", localtime $_->{ctime}),
        sprintf("%.1f GiB", $_->{size} / 2**30), $_->{protected} ? "protected" : ""), "\n";
    }') || die "cannot list the backups on $STORAGE"

# main_section < CONFIG: without the snapshots, which repeat its lines
main_section() { sed '/^\[/,$d'; }
backups=() names=() unreadable=0
while IFS='|' read -r volid id rest; do
  [[ -n $volid ]] || continue
  if ! config=$(pvesm extractconfig "$volid" 2>/dev/null); then unreadable=$((unreadable + 1)); continue; fi
  name=$(main_section <<<"$config" | sed -n 's/^hostname:[[:space:]]*//p' | head -n1)
  [[ $wanted =~ ^[0-9]+$ || ${name,,} == *"${wanted,,}"* ]] || continue
  backups+=("$volid|$id|$rest"); names+=("${name:-(no name)}")
done <<<"$found"
((unreadable == 0)) || echo "NOTE: $unreadable backup(s) cannot be read and are not listed."
((${#backups[@]})) || die "no LXC backup of $wanted found on $STORAGE"

# 2) Which one? Enter exits
line() { # line INDEX: ID, name, date, size
  local v id date size prot
  IFS='|' read -r v id date size prot <<<"${backups[$1]}"
  printf 'ID %-5s %-26s %s  %10s  %s' "$id" "${names[$1]}" "$date" "$size" "$prot"
}
echo
if ((${#backups[@]} == 1)); then
  echo "One backup found on $STORAGE:"
  echo "  $(line 0)"
  IFS='|' read -r _ id _ <<<"${backups[0]}"
  while :; do
    question "Restore ID $id (${names[0]})? [y/N]: " answer
    case $answer in
      [Yy] | [Yy][Ee][Ss]) pick=0; break ;;
      '' | [Nn] | [Nn][Oo]) leave ;;
    esac
    echo "  please answer y or n"
  done
else
  echo "Backups found on $STORAGE, newest first:"
  for i in "${!backups[@]}"; do printf '%4d) %s\n' $((i + 1)) "$(line "$i")"; done
  while :; do
    question "Number of the backup to restore (Enter to exit): " answer
    [[ -n $answer ]] || leave
    if [[ $answer =~ ^[1-9][0-9]{0,3}$ ]] && ((answer <= ${#backups[@]})); then pick=$((answer - 1)); break; fi
    echo "  please type a number from 1 to ${#backups[@]}"
  done
fi
IFS='|' read -r volid old_id _ <<<"${backups[pick]}"
name=${names[pick]}
config=$(pvesm extractconfig "$volid" | main_section) || die "cannot read $volid"
need_vpn <(echo "$config")

# 3) The new ID. Proxmox knows which ones are taken, also by VMs and on other nodes
is_free() { pvesh get /cluster/nextid --vmid "$1" >/dev/null 2>&1; }
echo
default=
if is_free "$old_id"; then
  default=$old_id
else
  echo "The previous ID $old_id is not available anymore."
fi
while :; do
  question "ID for the restored LXC${default:+ [$default]}: " new_id
  new_id=${new_id:-$default}
  if [[ ! $new_id =~ ^[1-9][0-9]{2,8}$ ]]; then echo "  please type an ID of 100 or higher"
  elif ! is_free "$new_id"; then echo "  ID $new_id is not available"
  else break; fi
done

# 4) Where the disks go: the same storage as before, if it is still there
mapfile -t storages < <(pvesm status --content rootdir | awk 'NR > 1 && $3 == "active" { print $1 }')
((${#storages[@]})) || die "no storage for LXC disks found"
target=$(sed -n 's/^rootfs:[[:space:]]*\([^:,]*\):.*/\1/p' <<<"$config")
if [[ " ${storages[*]} " != *" $target "* ]]; then
  echo "The previous disk storage ${target:-(unknown)} is not available anymore."
  if ((${#storages[@]} == 1)); then
    target=${storages[0]}
  else
    for i in "${!storages[@]}"; do echo "  $((i + 1))) ${storages[i]}"; done
    while :; do
      question "Number of the storage for the disks (Enter to exit): " answer
      [[ -n $answer ]] || leave
      if [[ $answer =~ ^[1-9][0-9]?$ ]] && ((answer <= ${#storages[@]})); then target=${storages[answer - 1]}; break; fi
    done
  fi
fi

# 5) Restore. Two guests must not have the same MAC address
unique=()
while read -r mac; do
  if grep -rqiF --include='*.conf' "$mac" /etc/pve/nodes; then unique=(--unique 1); fi
done < <(grep -E '^net[0-9]+:' <<<"$config" | grep -oP '(?<=hwaddr=)[^,]+' || true)

echo
echo "=== Restoring $name as LXC $new_id on $target ==="
((${#unique[@]} == 0)) || echo "NOTE: another guest uses its MAC address, so it gets a new one."
while IFS= read -r l; do
  echo "NOTE: it has a fixed address, check that it is free: $l"
done < <(grep -E '^net[0-9]+:' <<<"$config" | grep -oP '(?<=,ip=)[0-9.]+' || true)
while IFS= read -r l; do
  echo "NOTE: this disk was not in the backup and comes back empty: $l"
done < <(grep -E '^mp[0-9]+: [^/]' <<<"$config" | grep -vE ',backup=1(,|$)' || true)
while IFS= read -r l; do
  [[ -e $l ]] || echo "WARNING: this folder of the host is missing, the LXC may not start: $l"
done < <(sed -nE 's/^mp[0-9]+: (\/[^,]*),.*/\1/p' <<<"$config")

pct restore "$new_id" "$volid" --storage "$target" "${unique[@]}" || die "the restore failed; see the messages above"
[[ -f /etc/pve/lxc/$new_id.conf ]] || die "the restore ended but LXC $new_id is not there"
echo
echo "Restored LXC $new_id ($name)."

# 6) Address, DNS names and route
while :; do
  read -u 3 -rp "Run add-lxc.sh for LXC $new_id now? [Y/n]: " answer || { echo; answer=n; }
  case ${answer:-Y} in
    [Yy] | [Yy][Ee][Ss])
      echo
      bash "$SCRIPT_DIR/add-lxc.sh" "$new_id" <&3 ||
        { echo "LXC $new_id is restored, but add-lxc.sh did not finish. To try again: $SCRIPT_DIR/add-lxc.sh $new_id" >&2; exit 1; }
      break ;;
    [Nn] | [Nn][Oo]) break ;;
  esac
  echo "  please answer y or n"
done
pct status "$new_id" | grep -q running || echo "The LXC is not running. To start it: pct start $new_id"
