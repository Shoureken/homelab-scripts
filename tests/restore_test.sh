#!/usr/bin/env bash
# Runs restore-lxc.sh against fake Proxmox tools. Nothing leaves this machine.
set -uo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
t=$(mktemp -d); trap 'rm -rf "${t:?}"' EXIT
mkdir "$t/bin" "$t/home"
cp -r "$root/scripts" "$t/scripts"
sed -i "s#/etc/pve/lxc#$t/s/nodes/a/lxc#g; s#/etc/pve/nodes#$t/s/nodes#g; s#\[\[ \$EUID -eq 0 \]\]#true#" "$t"/scripts/*.sh
mv "$t/scripts/add-lxc.sh" "$t/real-add"

cat >"$t/bin/pvesh" <<'C'
#!/bin/sh
case "$*" in
  *nextid*) for id; do :; done; [ ! -e "$T/s/nodes/a/lxc/$id.conf" ] && [ "$id" != 900 ] ;;
  *) cat "$T/s/backups" ;;
esac
C
cat >"$t/bin/pvesm" <<'C'
#!/bin/sh
case "$1" in
  status) echo "Name Type Status"; cat "$T/s/storages" ;;
  extractconfig) cat "$T/s/cfg/${2##*/}" ;;
esac
C
cat >"$t/bin/pct" <<'C'
#!/bin/sh
[ "$1" = status ] || cat >/dev/null # a real pct exec may read stdin
case "$1" in
  status) if [ "$2" = 10 ] || [ "$2" = 12 ]; then echo "status: running"; else echo "status: stopped"; fi; exit ;;
  exec) exit 1 ;;
esac
echo "pct $*" >>"$T/s/log"
[ "$1" != restore ] || { [ ! -e "$T/s/fail" ] && cp "$T/s/cfg/${3##*/}" "$T/s/nodes/a/lxc/$2.conf"; }
C
chmod +x "$t"/bin/*

entry() { # entry FILE ID CTIME NOTE [MORE]
  echo "{\"volid\":\"store:backup/$1\",\"vmid\":$2,\"ctime\":$3,\"size\":1610612736,\"subtype\":\"lxc\",\"notes\":\"$4\"${5-}}"
}
cfg() { printf 'arch: amd64\nhostname: %s\nnet0: name=eth0,bridge=%s,hwaddr=AA:00:00:00:00:%s,ip=dhcp\nrootfs: fast:vm-1-disk-0,size=4G\n' "$2" "$3" "$4" >"$t/s/cfg/$1"; }
setup() {
  rm -rf "${t:?}/s"; mkdir -p "$t/s/nodes/a/lxc" "$t/s/cfg"; : >"$t/s/log"
  printf 'fast lvm active\nslow dir active\n' >"$t/s/storages"
  cfg one app vmbr1 01; cfg new immich vmbr1 02; cfg mid immich vmbr1 02; cfg old valheim vmbr1 03; cfg vpn tunnel vmbrVPN 04
  { echo "["; entry one 150 1750000000 "150 app last backup before removal" ',"protected":1'; echo ,
    entry old 218 1600000000 "218 valheim"; echo ,; entry new 218 1790000000 "218 immich"; echo ,
    entry mid 218 1780000000 ""; echo ,; entry vpn 160 1750000000 "160 tunnel"; echo ,
    echo '{"volid":"store:backup/vm","vmid":170,"ctime":1750000000,"size":1,"subtype":"qemu","notes":"170 app"}]'; } >"$t/s/backups"
  printf '#!/bin/sh\nread -r a; echo "add-lxc $1 got $a" >>"$T/s/log"\nexit ${ADD_FAILS:-0}\n' >"$t/scripts/add-lxc.sh"
}
run() { # run INPUT [ARG]
  local input=$1; shift
  printf "$input" | PATH="$t/bin:$PATH" HOME="$t/home" T="$t" HOMELAB_BACKUP_STORAGE=store HOMELAB_OPENWRT_CTID=10 \
    HOMELAB_TRAEFIK_CTID=12 HOMELAB_LAN_PREFIX=10.0.0 HOMELAB_VMBR1_PREFIX=10.0.1 HOMELAB_PIHOLE_SERVERS=10.0.0.2 \
    PIHOLE_PASSWORD=x HOMELAB_BASE_DOMAIN=local.example.com HOMELAB_DEV_DOMAIN=dev.example.com \
    HOMELAB_TRAEFIK_HOST=t.local.example.com bash "$t/scripts/restore-lxc.sh" "$@" >"$t/out" 2>&1
}
bad=0
fail() { echo "FAIL: $*"; sed 's/^/    /' "$t/out" "$t/s/log"; bad=1; }
said() { grep -qF -- "$1" "$t/out" || fail "not shown: $1"; }
logged() { grep -qxF -- "$1" "$t/s/log" || fail "not done: $1"; }
nothing() { [[ ! -s $t/s/log ]] || fail "$1: did something"; }

# one backup: confirm, suggested ID, add-lxc.sh, which gets the ID and the next answers
setup; run 'y\n\n\nhello\n' 150 || fail "one backup"
said 'One backup found'; said 'ID 150   app '; said '2025-06-15'; said '1.5 GiB  protected'
logged 'pct restore 150 store:backup/one --storage fast'; logged 'add-lxc 150 got hello'
said 'To start it: pct start 150'
setup; run '150\nyes\n\nn\n' || fail "ID typed"
logged 'pct restore 150 store:backup/one --storage fast'; ! grep -q add-lxc "$t/s/log" || fail "ran add-lxc.sh after no"

# Enter, no, no answer and nothing found: nothing happens. A VM is never offered
for in in '\n' 'n\n' '' 'what\nn\n' 'y\n'; do setup; run "$in" APP || fail "exit on '$in'"; nothing "exit on '$in'"; done
said 'One backup found'
for in in '\n' '9\n\n' '0\nx\n\n'; do setup; run "$in" 218 || fail "exit on '$in'"; nothing "list, '$in'"; done
setup; run '\n' || fail "Enter at the first question"; nothing "first question"
for w in 999 nosuch 170; do setup; ! run 'y\n\n\n' "$w" && nothing "$w" || fail "$w found"; said "no LXC backup of $w"; done

# several backups of an ID that was used twice: newest first, with the names from inside
setup; run '3\n\nn\n' 218 || fail "list"
[[ $(grep -oE '^ +[0-9]\) ID 218 +[a-z]+' "$t/out" | tr -s ' ' | paste -sd,) == ' 1) ID 218 immich, 2) ID 218 immich, 3) ID 218 valheim' ]] || fail "wrong list"
logged 'pct restore 218 store:backup/old --storage fast'
# by a part of the name; also finds the one without a note
setup; run '2\n\nn\n' immi || fail "by name"
! grep -q valheim "$t/out" || fail "listed another name"; logged 'pct restore 218 store:backup/mid --storage fast'

# the previous ID is taken: said, no default, other taken or wrong IDs refused; same MAC gets a new one
setup; cfg one app vmbr1 01; cp "$t/s/cfg/one" "$t/s/nodes/a/lxc/150.conf"
run 'y\n\n150\n900\n12\nabc\n151\nn\n' 150 || fail "taken ID"
said 'The previous ID 150 is not available anymore.'; said 'ID 150 is not available'; said 'ID 900 is not available'
logged 'pct restore 151 store:backup/one --storage fast --unique 1'

# the previous storage is gone: choose, or the only one left
setup; printf 'x lvm active\nslow dir active\ndown dir inactive\n' >"$t/s/storages"
run 'y\n\n3\n2\nn\n' 150 || fail "storage choice"; logged 'pct restore 150 store:backup/one --storage slow'
setup; echo 'x lvm active' >"$t/s/storages"
run 'y\n\nn\n' 150 || fail "one storage"; logged 'pct restore 150 store:backup/one --storage x'

# notes about what does not come back by itself
setup; printf 'mp0: /no/such/folder,mp=/media\nmp1: fast:vm-1-disk-1,mp=/data,size=1G\n' >>"$t/s/cfg/one"; sed -i 's/ip=dhcp/ip=10.0.1.9\/24/' "$t/s/cfg/one"
run 'y\n\nn\n' 150 || fail "notes"; said 'may not start: /no/such/folder'; said 'comes back empty: mp1'; said 'check that it is free: 10.0.1.9'

# failures: no add-lxc.sh after a failed restore; a missing setting stops it before the restore
setup; touch "$t/s/fail"; ! run 'y\n\n\nx\n' 150 && ! grep -q add-lxc "$t/s/log" || fail "failed restore"
setup; ! run 'y\n\n\n' tunnel && nothing "vpn" || fail "vpn"; said 'not set: HOMELAB_VPN_PREFIX'
setup; rm "$t/s/cfg/new"; run '\n' 218; said '1 backup(s) cannot be read'
setup; export ADD_FAILS=1; ! run 'y\n\n\nx\n' 150 && grep -q 'is restored, but add-lxc.sh did not finish' "$t/out" || fail "add-lxc.sh failed"; unset ADD_FAILS

# the real add-lxc.sh takes the ID and does not ask for it
setup; cp "$t/real-add" "$t/scripts/add-lxc.sh"
run 'y\n\n\n\n\n\n\n8080\nn\n' 150; said 'Plan for LXC 150 (app)'; said 'IP suffix 50'; said 'http://app:8080'
((bad == 0)) || exit 1
echo "all passed"
