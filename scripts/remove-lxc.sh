#!/usr/bin/env bash
# Run on the Proxmox host. Removes one LXC and what points to it:
#   1. a last backup, protected, on HOMELAB_BACKUP_STORAGE
#   2. its Pi-hole records, Traefik routes, and OpenWrt leases, forwards and DNS entries
#   3. the LXC itself
# It first checks and shows everything, then asks yes or no for each step, and only then starts.
# If the backup fails, nothing is deleted.
#   remove-lxc.sh [--dry-run] [LXC ID]     --dry-run only shows the plan
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$SCRIPT_DIR/homelab-env.sh"
need $OPENWRT_SETTINGS $TRAEFIK_SETTINGS HOMELAB_BACKUP_STORAGE
. "$SCRIPT_DIR/pihole-lib.sh"
CONF_DIR=/etc/traefik/conf.d   # same as in traefik-add-route.sh
STORAGE=$HOMELAB_BACKUP_STORAGE

die() { echo "Error: $*" >&2; exit 1; }
# has WORD LIST...: is WORD one of LIST?
has() { local w=$1 x; shift; for x in "$@"; do [[ $x == "$w" ]] && return 0; done; return 1; }
show() { local x; (($#)) || echo "    (none)"; for x in "$@"; do echo "    $x"; done; }
owrt() { pct exec "$HOMELAB_OPENWRT_CTID" -- "$@"; }
traefik() { pct exec "$HOMELAB_TRAEFIK_CTID" -- "$@"; }
# Only question() reads what you type; pct exec and others would otherwise take it
exec 3<&0 </dev/null
question() { read -u 3 -rp "$1" "$2" || die "no answer, nothing changed"; }
# yes "question" [N]: yes or no, Enter means yes (or no with N)
yes() {
  local a
  while :; do
    question "$1 $([[ ${2:-Y} == Y ]] && echo '[Y/n]' || echo '[y/N]'): " a
    case ${a:-${2:-Y}} in
      [Yy] | [Yy][Ee][Ss]) return 0 ;;
      [Nn] | [Nn][Oo]) return 1 ;;
    esac
    echo "  please answer y or n"
  done
}

dry= ctid=
for a in "$@"; do
  case $a in
    --dry-run) dry=1 ;;
    -*) die "unknown option $a" ;;
    *) ctid=$a ;;
  esac
done

[[ $EUID -eq 0 ]] || die "run as root on the Proxmox host"
for c in pct vzdump pvesh pvesm curl perl; do command -v "$c" >/dev/null || die "$c not found; this must run on a Proxmox host"; done
for c in "$HOMELAB_OPENWRT_CTID" "$HOMELAB_TRAEFIK_CTID"; do
  pct status "$c" | grep -q running || die "LXC $c (OpenWrt or Traefik) is not running"
done

# 1) The LXC, and reasons not to remove it
[[ -n $ctid ]] || question "LXC ID to remove: " ctid
[[ $ctid =~ ^[0-9]+$ ]] || die "LXC ID must be numeric"
conf=/etc/pve/lxc/$ctid.conf
[[ -f $conf ]] || die "$conf not found"
need_vpn "$conf"
[[ $ctid != "$HOMELAB_OPENWRT_CTID" && $ctid != "$HOMELAB_TRAEFIK_CTID" ]] ||
  die "LXC $ctid is the OpenWrt or Traefik these scripts depend on"
main=$(sed '/^\[/,$d' "$conf")
hostname=$(sed -n 's/^hostname:[[:space:]]*//p' <<<"$main" | head -n1)
[[ -n $hostname ]] || die "no hostname found in $conf"
! grep -q '^protection: 1' <<<"$main" || die "LXC $ctid is protected; first run: pct set $ctid --protection 0"
! grep -q '^template: 1' <<<"$main" || die "LXC $ctid is a template"
! grep -q '^lock:' <<<"$main" || die "LXC $ctid is locked; another task is using it"
# Disks that would be deleted with the LXC but are not in its backup
lost=$(grep -E '^(mp[0-9]+: [^/]|unused[0-9]+:)' <<<"$main" | grep -vE '^mp.*,backup=1(,|$)' || true)
[[ -z $lost ]] || die "these disks would be deleted but are not in the backup:
$lost
For mpN add backup=1 to it; for unusedN attach or delete it first."
binds=$(grep -E '^mp[0-9]+: /' <<<"$main" | sed -E 's/^mp[0-9]+: ([^,]*),.*/\1/' || true)
snapshots=$(grep -E '^\[.+\]' "$conf" | grep -cv '^.pve:' || true)
running=
if pct status "$ctid" | grep -q running; then running=1; fi

# 2) Its MACs, addresses and names
mapfile -t macs < <(grep -E '^net[0-9]+:' <<<"$main" | grep -oP '(?<=hwaddr=)[^,]+' | tr '[:lower:]' '[:upper:]')
ips=() names=()
add_ip() { [[ -z $1 ]] || has "$1" "${ips[@]}" || ips+=("$1"); }
while read -r ip; do add_ip "$ip"; done < <(grep -E '^net[0-9]+:' <<<"$main" | grep -oP '(?<=,ip=)[0-9.]+' || true)
if [[ -n $running ]]; then
  # only the known networks: Docker addresses inside the LXC say nothing
  while read -r ip; do
    has "${ip%.*}" "$HOMELAB_LAN_PREFIX" "$HOMELAB_VMBR1_PREFIX" "${HOMELAB_VPN_PREFIX:--}" && add_ip "$ip"
  done < <(lxc-info -n "$ctid" -iH 2>/dev/null || true)
fi

# uci_sections: "section|type|name|mac|ip|dest_ip|src_dport" per section of "uci show" output
uci_sections() {
  awk '{
    i = index($0, "="); v = substr($0, i + 1); gsub(/[\047|]/, "", v)
    n = split(substr($0, 1, i - 1), p, "."); s = p[1] "." p[2]
    if (n == 2) { type[s] = v; order[++c] = s } else val[s, p[3]] = v
  } END { for (i = 1; i <= c; i++) { s = order[i]
    print s "|" type[s] "|" val[s, "name"] "|" val[s, "mac"] "|" val[s, "ip"] "|" val[s, "dest_ip"] "|" val[s, "src_dport"] } }'
}

# find_openwrt: fills owrt_del ("section|what it is") and adds the addresses of the leases
find_openwrt() {
  local dhcp fw s type name mac ip dest port m mine other
  owrt_del=() owrt_note=()
  dhcp=$(owrt uci show dhcp) && fw=$(owrt uci show firewall) || die "cannot read the OpenWrt settings"
  [[ -z $(owrt uci changes dhcp)$(owrt uci changes firewall) ]] ||
    die "OpenWrt has unsaved changes in dhcp or firewall; save or revert them first"
  dhcp=$(uci_sections <<<"$dhcp"); fw=$(uci_sections <<<"$fw")
  while IFS='|' read -r s type name mac ip _; do
    [[ $type == host && -n $mac ]] || continue
    mine= other=
    for m in ${mac^^}; do if has "$m" "${macs[@]}"; then mine=1; else other=1; fi; done
    [[ -n $mine ]] || continue
    if [[ -n $other ]]; then owrt_note+=("OpenWrt lease $name also has another MAC"); continue; fi
    owrt_del+=("$s|static IP    ${ip:-none}  ${name:-(no name)}  ($mac)")
    add_ip "$ip"
    [[ -z $name ]] || has "$name" "${lease_names[@]}" || lease_names+=("$name")
  done <<<"$dhcp"
  while IFS='|' read -r s type name mac ip _; do
    [[ $type == domain ]] && has "$ip" "${ips[@]}" && owrt_del+=("$s|DNS entry    $name -> $ip")
  done <<<"$dhcp"
  while IFS='|' read -r s type name mac ip dest port; do
    [[ -n $dest ]] && has "$dest" "${ips[@]}" || continue
    if [[ $type == redirect ]]; then
      owrt_del+=("$s|port forward ${name:-(no name)}  (port $port -> $dest)")
    else
      owrt_note+=("OpenWrt firewall $type $name mentions $dest")
    fi
  done <<<"$fw"
  return 0
}
lease_names=()
find_openwrt
for s in "${PIHOLE_SERVERS[@]}"; do
  ! has "$s" "${ips[@]}" || die "LXC $ctid is the Pi-hole these scripts write to"
done
# Another LXC with this name: then only the addresses say what belongs to this one
if grep -lE "^hostname:[[:space:]]*$hostname\$" /etc/pve/lxc/*.conf | grep -qvxF "$conf"; then
  echo "NOTE: another LXC is also called $hostname, so entries are matched by address only."
else
  names=("$hostname" "${lease_names[@]}")
fi

# is_mine HOST: does this address or name (short or with one of the domains) belong to the LXC?
is_mine() {
  local h=${1%.}
  has "$h" "${ips[@]}" && return 0
  h=${h%."$HOMELAB_DEV_DOMAIN"}; h=${h%."$HOMELAB_BASE_DOMAIN"}
  has "$h" "${names[@]}"
}

# 3) Traefik: files where every server is this LXC. A file that also has others is only reported.
find_traefik() {
  local lines f line h file_mine file_other files hosts
  route_del=() route_info=() route_note=() route_hosts=() kept_hosts=()
  lines=$(traefik sh -c "cd $CONF_DIR && for f in *.yml *.yaml; do [ -f \"\$f\" ] && sed \"s/^/\$f|/\" \"\$f\"; done | grep -E 'Host|url:|address:'; true") ||
    die "cannot read the Traefik files"
  lines=$(grep -vE '^[^|]*\|[[:space:]]*#' <<<"$lines" || true)
  mapfile -t files < <(cut -d'|' -f1 <<<"$lines" | sort -u)
  for f in "${files[@]}"; do
    [[ -n $f ]] || continue
    file_mine= file_other= hosts=()
    while IFS= read -r line; do
      [[ $line == "$f|"* ]] || continue
      line=${line#*|}
      if [[ $line =~ ^[[:space:]-]*(url|address):[[:space:]]*(.*)$ ]]; then
        h=${BASH_REMATCH[2]//[\"\' ]/}; h=${h#*://}; h=${h%%/*}; h=${h%%:*}
        if is_mine "$h"; then file_mine=1; else file_other=1; fi
      fi
      [[ $line == *Host* ]] || continue
      while read -r h; do [[ -z $h ]] || hosts+=("$h"); done < <(
        grep -oE 'Host(SNI)?\([^)]*\)' <<<"$line" | grep -oE '[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+' || true)
    done <<<"$lines"
    if [[ -n $file_mine && -z $file_other ]]; then
      route_del+=("$f"); route_info+=("$f  (${hosts[*]:-no name})"); route_hosts+=("${hosts[@]}")
    else
      kept_hosts+=("${hosts[@]}")
      [[ -z $file_mine ]] || route_note+=("Traefik file $f also points to something else")
    fi
  done
  return 0
}

# 4) Pi-hole: "server|key|entry"
find_pihole() {
  local s list entry ip name target
  dns_del=()
  for s in "${PIHOLE_SERVERS[@]}"; do
    list=$(pihole_list "$s" hosts) || die "cannot read the Pi-hole records on $s"
    while read -r ip name; do
      [[ -n $ip ]] || continue
      if has "$ip" "${ips[@]}" || { [[ $name != *" "* ]] && is_mine "$name"; }; then
        dns_del+=("$s|hosts|$ip $name")
      fi
    done <<<"$list"
    list=$(pihole_list "$s" cnameRecords) || die "cannot read the Pi-hole records on $s"
    while IFS= read -r entry; do
      IFS=, read -r name target _ <<<"$entry"
      [[ -n $name && $target == "$HOMELAB_TRAEFIK_HOST" ]] || continue
      # a name that a remaining route uses stays
      ! has "$name" "${kept_hosts[@]}" || continue
      if has "$name" "${route_hosts[@]}" || is_mine "$name"; then dns_del+=("$s|cnameRecords|$entry"); fi
    done <<<"$list"
  done
  return 0
}
find_traefik
find_pihole
plan() { printf '%s\n' "${owrt_del[@]}" -- "${route_del[@]}" -- "${dns_del[@]}"; }
planned=$(plan)
[[ -n $(tr -d ' \n-' <<<"$planned") ]] || echo "NOTE: nothing points to this LXC in OpenWrt, Traefik or Pi-hole."

# protected_backup SINCE: newest protected backup of this LXC made at or after that time
protected_backup() {
  pvesh get "/nodes/$(hostname -s)/storage/$STORAGE/content" --content backup --vmid "$ctid" --output-format json |
    perl -MJSON::PP -0777 -ne 'my @b = grep { $_->{protected} && $_->{size} > 0 && $_->{ctime} >= '"$1"' } @{decode_json($_)};
      print +(sort { $b->{ctime} <=> $a->{ctime} } @b)[0]->{volid} if @b'
}

# Is there room and a place for the backup?
free=$(pvesm status --storage "$STORAGE" --content backup | awk 'NR == 2 && $3 == "active" {printf "%.0f", $6 / 1048576}') || free=
[[ -n $free ]] || die "storage $STORAGE is not active or does not accept backups"
recent=$(protected_backup $(($(date +%s) - 86400))) || die "cannot list the backups on $STORAGE"

# "how many|how many protected|date of the newest" of the backups this LXC already has there
existing=$(pvesh get "/nodes/$(hostname -s)/storage/$STORAGE/content" --content backup --vmid "$ctid" --output-format json |
  perl -MJSON::PP -MPOSIX=strftime -0777 -ne 'my @b = sort { $b->{ctime} <=> $a->{ctime} } @{decode_json($_)};
    print scalar(@b), "|", scalar(grep { $_->{protected} } @b), "|", @b ? strftime("%Y-%m-%d %H:%M", localtime $b[0]->{ctime}) : ""')
IFS='|' read -r n_backups n_protected newest <<<"$existing"

# What each step is about, shown right above its question
about_backup() {
  echo "1. LAST BACKUP, protected, on $STORAGE ($free GiB free)"
  if ((n_backups)); then
    echo "  NOTICE: $n_backups backup(s) of this LXC already exist there, $n_protected protected. The newest is from $newest."
    echo "  They are kept."
    [[ -z $recent ]] || echo "  A protected one from the last 24 hours: $recent"
  else
    echo "  NOTICE: there is no backup of this LXC on $STORAGE yet."
  fi
  echo "  In the backup:"
  grep -E '^(rootfs|mp[0-9]+: [^/])' <<<"$main" | sed 's/^/    /'
  if [[ -n $binds ]]; then
    echo "  NOT in the backup, and not deleted either (folders on this host):"
    sed 's/^/    /' <<<"$binds"
  fi
}
about_dns() {
  local r s key entry
  echo "2. PI-HOLE DNS RECORDS"
  ((${#dns_del[@]})) || show
  for r in "${dns_del[@]}"; do
    IFS='|' read -r s key entry <<<"$r"
    if [[ $key == hosts ]]; then r="A      ${entry#* } -> ${entry%% *}"; else r="CNAME  ${entry%%,*} -> ${entry#*,}"; fi
    ((${#PIHOLE_SERVERS[@]} == 1)) || r+="  (on $s)"
    show "$r"
  done
}
about_routes() { echo "3. TRAEFIK FILES"; show "${route_info[@]}"; }
about_owrt() { echo "4. OPENWRT STATIC IPS, DNS ENTRIES AND FIREWALL RULES"; show "${owrt_del[@]#*|}"; }
about_lxc() {
  echo "5. LXC $ctid ($hostname), with its disks"
  grep -E '^(rootfs|mp[0-9]+: [^/])' <<<"$main" | sed 's/^/    /'
  ((snapshots == 0)) || echo "    and its $snapshots snapshot(s), which are not in the backup"
}

echo
echo "LXC $ctid ($hostname), $([[ -n $running ]] && echo running || echo stopped), addresses: ${ips[*]:-unknown}"
[[ ${#ips[@]} -gt 0 ]] || echo "NOTE: no address found, so entries that use only an address are not listed."
if ((${#owrt_note[@]} + ${#route_note[@]})); then
  echo "Not touched, check by hand:"
  show "${owrt_note[@]}" "${route_note[@]}"
fi
echo
if [[ -n $dry ]]; then
  for a in about_backup about_dns about_routes about_owrt about_lxc; do $a; echo; done
  echo "Dry run: nothing changed."
  exit 0
fi

# 5) All the questions; nothing changes before the last answer
do_backup= do_dns= do_route= do_owrt= do_lxc=
about_backup
if yes "  Make this backup?"; then do_backup=1; fi
echo; about_dns
if ((${#dns_del[@]})) && yes "  Delete these DNS records (${#dns_del[@]})?"; then do_dns=1; fi
echo; about_routes
if ((${#route_del[@]})) && yes "  Delete these files (${#route_del[@]})?"; then do_route=1; fi
echo; about_owrt
if ((${#owrt_del[@]})) && yes "  Delete these entries (${#owrt_del[@]})?"; then do_owrt=1; fi
echo; about_lxc
if [[ -n $do_backup$recent ]]; then
  if yes "  Delete LXC $ctid ($hostname)?"; then do_lxc=1; fi
elif yes "  Delete LXC $ctid ($hostname) WITHOUT a last backup (newest: ${newest:-none})?" N; then
  do_lxc=1
fi
[[ -n $do_backup$do_dns$do_route$do_owrt$do_lxc ]] || { echo "Nothing to do."; exit 0; }

# 6) Backup. If the LXC goes too, it is stopped first so nothing is written after the backup.
restart() { [[ -z $do_lxc || -z $running ]] || pct start "$ctid" || echo "WARNING: LXC $ctid is stopped" >&2; }
echo
if [[ -n $do_lxc && -n $running ]]; then
  echo "=== Stopping LXC $ctid ==="
  pct shutdown "$ctid" --timeout 120 --forceStop 1 || { restart; die "could not stop LXC $ctid; nothing deleted"; }
fi
backup=
if [[ -n $do_backup ]]; then
  echo "=== Backup ==="
  start=$(date +%s)
  vzdump "$ctid" --storage "$STORAGE" --mode stop --compress zstd --protected 1 --remove 0 \
    --notes-template '{{vmid}} {{guestname}}: last backup before removal' ||
    { restart; die "backup failed; nothing deleted"; }
  backup=$(protected_backup "$start") || backup=
  [[ -n $backup ]] || { restart; die "no protected backup found on $STORAGE; nothing deleted"; }
elif [[ -n $do_lxc ]]; then
  backup=$recent
fi
if [[ -n $backup ]]; then
  file=$(pvesm path "$backup" 2>/dev/null || true)
  if [[ $file == *.zst && -f $file ]]; then
    echo "Checking $file..."
    zstd -tq "$file" || { restart; die "the backup is damaged; nothing deleted"; }
  fi
  echo "Backup is good: $backup"
fi
if [[ -z $do_dns$do_route$do_owrt$do_lxc ]]; then echo "Done."; exit 0; fi

# 7) Records. The plan was made before the backup; stop if something changed since.
stopped_msg="Fix the problem and run this again."
[[ -z $do_lxc ]] || stopped_msg="LXC $ctid still exists and is stopped. $stopped_msg"
find_openwrt; find_traefik; find_pihole
[[ $(plan) == "$planned" ]] || { restart; die "the records changed during the backup; nothing deleted, run this again"; }

# Copies of what is not in the backup of the LXC
saved=$HOME/removed-lxc/$ctid-$hostname-$(date +%Y%m%d-%H%M%S)
(umask 077; mkdir -p "$saved")
cp "$conf" "$saved/"
printf 'backup: %s\n%s\n' "${backup:-none}" "$planned" >"$saved/records.txt"
# Only what was answered with yes
[[ -n $do_dns ]] || dns_del=()
[[ -n $do_route ]] || route_del=()
[[ -n $do_owrt ]] || owrt_del=()
for f in "${route_del[@]}"; do
  pct pull "$HOMELAB_TRAEFIK_CTID" "$CONF_DIR/$f" "$saved/$f" && [[ -s $saved/$f ]] ||
    { restart; die "could not copy $f from Traefik; nothing deleted"; }
done
echo "Copies of the settings are in $saved"

# Pi-hole first and leases last: a second run still finds everything it needs
echo
[[ -z $do_dns ]] || echo "=== Pi-hole ==="
for r in "${dns_del[@]}"; do
  IFS='|' read -r s key entry <<<"$r"
  pihole_remove "$s" "$key" "$entry" || die "Pi-hole step failed. $stopped_msg"
done
[[ -z $do_route ]] || echo "=== Traefik ==="
for f in "${route_del[@]}"; do
  traefik rm "$CONF_DIR/$f" || die "Traefik step failed. $stopped_msg"
  echo "deleted: $f"
done
[[ -z $do_owrt ]] || echo "=== OpenWrt ==="
# from the last to the first: deleting one changes the numbers of those after it
for ((i = ${#owrt_del[@]} - 1; i >= 0; i--)); do
  owrt uci delete "${owrt_del[i]%%|*}" ||
    { owrt uci revert dhcp; owrt uci revert firewall; die "OpenWrt step failed, nothing changed there. $stopped_msg"; }
done
if ((${#owrt_del[@]})); then
  owrt uci commit firewall && owrt uci commit dhcp || die "OpenWrt step failed. $stopped_msg"
  owrt /etc/init.d/firewall reload || echo "WARNING: OpenWrt firewall did not reload" >&2
  owrt /etc/init.d/dnsmasq reload || echo "WARNING: OpenWrt dnsmasq did not reload" >&2
  for r in "${owrt_del[@]#*|}"; do echo "deleted: $r"; done
fi

if [[ -z $do_lxc ]]; then echo; echo "Done. LXC $ctid ($hostname) was kept."; exit 0; fi
echo "=== LXC ==="
# purge: also from backup jobs, replication and HA
pct destroy "$ctid" --purge 1 || die "the records are gone but LXC $ctid was not deleted; run: pct destroy $ctid --purge 1"
[[ ! -e $conf ]] || die "$conf still exists"
echo
echo "Removed LXC $ctid ($hostname)."
[[ -z $backup ]] || echo "To bring it back: pct restore $ctid $backup --storage <storage>, then add-lxc.sh"
