#!/usr/bin/env bash
# Runs remove-lxc.sh against fake Proxmox tools. Nothing leaves this machine.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
mkdir "$t/bin" "$t/home"
cp -r "$root/scripts" "$t/scripts"
sed -i "s#/etc/pve/lxc#$t/s/conf#g; s#\[\[ \$EUID -eq 0 \]\]#true#" "$t"/scripts/*.sh

cat >"$t/bin/pct" <<'C'
#!/usr/bin/env bash
cat >/dev/null # a real pct exec may read stdin
case "$1" in
  status) [[ -e $T/s/stopped && $2 == 150 ]] && echo "status: stopped" || echo "status: running"; exit ;;
  exec)
    shift 3
    case "$*" in
      "uci show "*) cat "$T/s/$3"; exit ;;
      "uci changes "*) [[ ! -e $T/s/pending ]] || echo x; exit ;;
      sh*) cd "$T/s/traefik"; sh -c "${3#*&& }"; exit ;;
      "uci delete "*) [[ ! -e $T/s/fail-uci ]] || { echo "uci failed" >>$T/s/log; exit 1; } ;;
      rm*) rm "$T/s/traefik/${2##*/}" ;;
    esac
    echo "exec $*" >>$T/s/log; exit ;;
  pull) cp "$T/s/traefik/${3##*/}" "$4"; exit ;;
  shutdown) touch $T/s/stopped ;;
  start) rm -f $T/s/stopped ;;
  destroy) rm $T/s/conf/$2.conf ;;
esac
echo "pct $*" >>$T/s/log
C
cat >"$t/bin/vzdump" <<'C'
#!/usr/bin/env bash
echo "vzdump $*" >>$T/s/log
[[ ! -e $T/s/fail-vzdump ]] || exit 1
[[ ! -e $T/s/change-during ]] || sed -i 's/@host.1./@host[3]/' $T/s/dhcp
p=1; [[ ! -e $T/s/unprotected ]] || p=0
echo "[{\"volid\":\"store:backup/new\",\"size\":5,\"ctime\":$(date +%s),\"protected\":$p}]" >$T/s/backups
C
cat >"$t/bin/pvesh" <<'C'
#!/bin/sh
cat $T/s/backups
C
cat >"$t/bin/pvesm" <<'C'
#!/bin/sh
if [ "$1" = status ]; then
  [ ! -e $T/s/no-storage ] || { echo "Name Type Status Total Used Available"; echo "store dir inactive 0 0 0"; exit; }
  printf 'Name Type Status Total Used Available\nstore dir active 9 9 104857600\n'; exit
fi
echo "$T/s/file.tar.zst"
C
cat >"$t/bin/zstd" <<'C'
#!/bin/sh
[ ! -e $T/s/damaged ]
C
cat >"$t/bin/lxc-info" <<'C'
#!/bin/sh
printf '10.0.1.50\n172.17.0.1\n'
C
cat >"$t/bin/curl" <<'C'
#!/usr/bin/env bash
a="$*"
[[ $a != *"@-"* ]] || cat >/dev/null
[[ ! -e $T/s/no-pihole ]] || exit 7
case "$a" in
  *POST*) echo '{"session":{"sid":"abc"}}' ;;
  *DELETE*api/auth*) ;;
  *DELETE*) echo "pihole ${a##*/api/config/}" >>$T/s/log; echo -n 204 ;;
  *hosts | *cnameRecords) [[ -z ${HIDE-} ]] || { echo '{}'; exit; } ;;&
  *hosts) echo '{"config":{"dns":{"hosts":["10.0.1.50 app.dev.example.com","10.0.1.50 old-name.local.example.com","10.0.1.5 other.dev.example.com","10.0.0.9 app-two.dev.example.com"]}},"took":0.1}' ;;
  *cnameRecords) echo '{"config":{"dns":{"cnameRecords":["web.local.example.com,traefik.local.example.com","app.local.example.com,traefik.local.example.com","app.dev2.example.com,elsewhere.example.com","shared.local.example.com,traefik.local.example.com","other.local.example.com,traefik.local.example.com"]}},"took":0.1}' ;;
esac
C
chmod +x "$t"/bin/*

setup() {
  rm -rf "$t/s" "$t/home/removed-lxc"; mkdir -p "$t/s/conf" "$t/s/traefik"; : >"$t/s/log"; echo '[]' >"$t/s/backups"; : >"$t/s/file.tar.zst"
  cat >"$t/s/conf/150.conf" <<'C'
hostname: app
mp0: /tank/media,mp=/mnt/media
net0: name=eth0,bridge=vmbr1,hwaddr=aa:bb:cc:00:00:01,ip=dhcp,type=veth
rootfs: local-lvm:vm-150-disk-0,size=4G
[snap1]
hostname: app
C
  echo 'hostname: other' >"$t/s/conf/105.conf"
  cat >"$t/s/dhcp" <<'C'
dhcp.lan=dhcp
dhcp.@host[0]=host
dhcp.@host[0].name='other'
dhcp.@host[0].mac='AA:BB:CC:00:00:05'
dhcp.@host[0].ip='10.0.1.5'
dhcp.@host[1]=host
dhcp.@host[1].name='app'
dhcp.@host[1].mac='AA:BB:CC:00:00:01'
dhcp.@host[1].ip='10.0.1.50'
dhcp.@host[2]=host
dhcp.@host[2].name='nomac'
dhcp.@host[2].ip='10.0.1.60'
dhcp.@domain[0]=domain
dhcp.@domain[0].name='app.dev.example.com'
dhcp.@domain[0].ip='10.0.1.50'
C
  cat >"$t/s/firewall" <<'C'
firewall.@redirect[0]=redirect
firewall.@redirect[0].name='app-ssh'
firewall.@redirect[0].src_dport='2250'
firewall.@redirect[0].dest_ip='10.0.1.50'
firewall.@redirect[1]=redirect
firewall.@redirect[1].name='other-ssh'
firewall.@redirect[1].src_dport='2205'
firewall.@redirect[1].dest_ip='10.0.1.5'
firewall.@redirect[2]=redirect
firewall.@redirect[2].name='web'
firewall.@redirect[2].src_dport='8000'
firewall.@redirect[2].dest_ip='10.0.1.50'
firewall.@rule[0]=rule
firewall.@rule[0].name='allow'
firewall.@rule[0].dest_ip='10.0.1.50'
C
  route() { # file host url...
    printf 'http:\n  routers:\n    x:\n      rule: Host(`%s.local.example.com`)\n  services:\n    x:\n      loadBalancer:\n        servers:\n' "$2" >"$t/s/traefik/$1"
    local f=$1 u; shift 2; for u in "$@"; do echo "          - url: $u" >>"$t/s/traefik/$f"; done
  }
  route files.yml web http://10.0.1.50:8080
  route app.yml app '"http://app"'
  route shared.yml shared http://app:1 http://other:2
  route other.yml other http://other
  route my-app.yml my-app http://my-app
  echo '#   - url: http://other' >>"$t/s/traefik/app.yml"
}
bad=0
fail() { echo "FAIL: $*"; sed 's/^/    /' "$t/out"; echo "    -- log"; sed 's/^/    /' "$t/s/log"; bad=1; }
run() { # input args...
  local in=$1; shift
  printf "$in" | env -i PATH="$t/bin:$PATH" HOME="$t/home" T="$t" HIDE="${HIDE-}" HOMELAB_OPENWRT_CTID=10 HOMELAB_TRAEFIK_CTID=12 \
    HOMELAB_LAN_PREFIX=10.0.0 HOMELAB_VMBR1_PREFIX=10.0.1 HOMELAB_PIHOLE_SERVERS="${PH:-10.0.0.2}" PIHOLE_PASSWORD=x \
    HOMELAB_BASE_DOMAIN=local.example.com HOMELAB_DEV_DOMAIN=dev.example.com HOMELAB_TRAEFIK_HOST=traefik.local.example.com \
    HOMELAB_BACKUP_STORAGE=store bash "$t/scripts/remove-lxc.sh" "$@" >"$t/out" 2>&1
}
# nothing deleted: no delete of any kind in the log, the LXC and its files are there
untouched() { ! grep -qE 'delete|destroy|pihole|rm ' "$t/s/log" && [[ -e $t/s/conf/150.conf && $(ls "$t/s/traefik" | wc -l) == 5 ]]; }

setup; run '150\n\n\n\n\n\n' || fail "normal run"
cat >"$t/want" <<'C'
pct shutdown 150 --timeout 120 --forceStop 1
vzdump 150 --storage store --mode stop --compress zstd --protected 1 --remove 0 --notes-template {{vmid}} {{guestname}} last backup before removal
pihole dns/hosts/10.0.1.50%20app.dev.example.com
pihole dns/hosts/10.0.1.50%20old-name.local.example.com
pihole dns/cnameRecords/web.local.example.com%2Ctraefik.local.example.com
pihole dns/cnameRecords/app.local.example.com%2Ctraefik.local.example.com
exec rm /etc/traefik/conf.d/app.yml
exec rm /etc/traefik/conf.d/files.yml
exec uci delete firewall.@redirect[2]
exec uci delete firewall.@redirect[0]
exec uci delete dhcp.@domain[0]
exec uci delete dhcp.@host[1]
exec uci commit firewall
exec uci commit dhcp
exec /etc/init.d/firewall reload
exec /etc/init.d/dnsmasq reload
pct destroy 150 --purge 1
C
diff "$t/want" "$t/s/log" || fail "wrong actions or order"
[[ $(ls "$t/s/traefik" | xargs) == "my-app.yml other.yml shared.yml" ]] || fail "wrong Traefik files deleted"
grep -q 'shared.yml also points' "$t/out" || fail "shared route not reported"
grep -q 'rule allow mentions' "$t/out" || fail "firewall rule not reported"
grep -q '100 GiB free' "$t/out" || fail "free space not shown"
grep -q '^    rootfs: local-lvm' "$t/out" || fail "disk in the backup not shown"
grep -q '^    /tank/media' "$t/out" || fail "host folder not reported"
grep -q '1 snapshot' "$t/out" || fail "snapshots not reported"
d=$(echo "$t"/home/removed-lxc/150-app-*); [[ -s $d/files.yml && -s $d/150.conf && -s $d/records.txt ]] || fail "no copies kept"

for want in 'NOTICE: there is no backup' 'A      app.dev.example.com -> 10.0.1.50' \
  'CNAME  web.local.example.com -> traefik.local.example.com' 'files.yml  (web.local.example.com)' \
  'static IP    10.0.1.50  app  (AA:BB:CC:00:00:01)' 'port forward app-ssh  (port 2250 -> 10.0.1.50)' \
  'DNS entry    app.dev.example.com -> 10.0.1.50'; do
  grep -qF -- "$want" "$t/out" || fail "not shown: $want"
done

# backups that already exist are counted
setup; echo '[{"volid":"a","size":5,"ctime":1700000000,"protected":1},{"volid":"b","size":5,"ctime":1750000000},{"volid":"c","size":5,"ctime":1600000000}]' >"$t/s/backups"
run '' --dry-run 150 && grep -q 'NOTICE: 3 backup(s).*1 protected.*from 2025-06-15' "$t/out" || fail "existing backups"

setup; run '' --dry-run 150 && untouched && [[ ! -s $t/s/log ]] || fail "dry run changed something"
# an unfinished set of answers changes nothing
for in in '' '\n' '\n\n\n\n' 'maybe\n\n\n\n\n'; do setup; ! run "$in" 150 && [[ ! -s $t/s/log ]] || fail "started after: $in"; done
setup; run 'n\nNo\nn\nn\n' 150 && [[ ! -s $t/s/log ]] || fail "all no"

# each step can be left out
did() { grep -qE "$1" "$t/s/log"; }
setup; run '\nn\nn\nn\n' 150 && did pihole && ! did 'vzdump|shutdown|rm |uci|destroy' || fail "only Pi-hole"
setup; run 'n\nYES\nn\nn\n' 150 && did 'rm ' && ! did 'vzdump|shutdown|pihole|uci|destroy' || fail "only Traefik"
setup; run 'n\nn\ny\nn\n' 150 && did 'uci commit' && ! did 'vzdump|shutdown|pihole|rm |destroy' || fail "only OpenWrt"
setup; run 'n\nn\nn\n\n\n' 150 && did vzdump && did destroy && ! did 'pihole|rm |uci' || fail "only the LXC"
setup; run '\n\n\n\nn\n' 150 && did pihole && did 'rm ' && did 'uci commit' && did destroy && ! did vzdump || fail "no backup"
setup; for f in "$t"/s/traefik/*; do echo 'x: 1' >"$f"; done
echo >"$t/s/dhcp"; echo >"$t/s/firewall"; sed -i 's/^hostname: .*/hostname: lonely/' "$t/s/conf/150.conf"
HIDE=1 run '\n\n' 150 && did destroy && ! did 'pihole|rm |uci' || fail "asked about records when there are none"

# problems with the backup: nothing deleted, LXC running again
for p in fail-vzdump unprotected damaged change-during; do
  setup; touch "$t/s/$p"
  ! run '\n\n\n\n\n' 150 && untouched && [[ ! -e $t/s/stopped ]] || fail "$p"
done
setup; touch "$t/s/stopped" "$t/s/fail-vzdump"
! run '\n\n\n\n\n' 150 && ! grep -q 'pct start' "$t/s/log" || fail "started an LXC that was stopped"

# refused before anything changes
for p in no-pihole pending no-storage; do
  setup; touch "$t/s/$p"; ! run '\n\n\n\n\n' 150 && [[ ! -s $t/s/log ]] || fail "$p"
done
for line in 'protection: 1' 'template: 1' 'lock: backup' 'mp1: local-lvm:vm-150-disk-1,mp=/data,size=1G' 'unused0: local-lvm:vm-150-disk-9'; do
  setup; sed -i "1i $line" "$t/s/conf/150.conf"; ! run '\n\n\n\n\n' 150 && [[ ! -s $t/s/log ]] || fail "accepted $line"
done
setup; sed -i '1i mp1: local-lvm:vm-150-disk-1,mp=/data,backup=1,size=1G' "$t/s/conf/150.conf"; run '' --dry-run 150 || fail "refused a disk that is in the backup"
for id in 10 12; do setup; cp "$t/s/conf/150.conf" "$t/s/conf/$id.conf"; ! run '\n\n\n\n\n' $id && [[ ! -s $t/s/log ]] || fail "accepted LXC $id"; done
setup; ! PH=10.0.1.50 run '\n\n\n\n\n' 150 && [[ ! -s $t/s/log ]] || fail "accepted the Pi-hole"
setup; ! run '\n\n\n\n\n' 999 && [[ ! -s $t/s/log ]] || fail "accepted a missing LXC"

# OpenWrt fails halfway: reverted, LXC kept; a second run finishes
setup; touch "$t/s/fail-uci"
! run '\n\n\n\n\n' 150 && grep -q 'uci revert dhcp' "$t/s/log" && ! grep -qE 'commit|destroy' "$t/s/log" || fail "OpenWrt failure"
rm "$t/s/fail-uci"; : >"$t/s/log"
# the Traefik files are gone already, so that question is not asked again
run '\n\n\nn\n' 150 && ! grep -q vzdump "$t/s/log" && grep -q 'pct destroy 150' "$t/s/log" || fail "second run"

# an LXC without port forwards: the firewall is left alone
setup; echo >"$t/s/firewall"
run '\n\n\n\n\n' 150 && did 'uci commit dhcp' && did 'dnsmasq reload' && did destroy && ! did 'firewall' || fail "touched the firewall without a forward"

# a Traefik file without a port and without a newline at its end, or with Windows line ends
setup; printf 'x: Host(`last.local.example.com`)\n  - url: http://10.0.1.50' >"$t/s/traefik/b-last.yml"
printf 'x: Host(`dos.local.example.com`)\r\n  - url: http://10.0.1.50\r\n' >"$t/s/traefik/b-dos.yml"
run '\n\n\n\n\n' 150 || fail "line ends"
[[ ! -e $t/s/traefik/b-last.yml && ! -e $t/s/traefik/b-dos.yml ]] || fail "missed a Traefik file because of its line ends"

# another LXC with the same name: only addresses count
setup; echo 'hostname: app' >"$t/s/conf/151.conf"
run '\n\n\n\n\n' 150 || fail "same name"
[[ -e $t/s/traefik/app.yml && ! -e $t/s/traefik/files.yml ]] || fail "same name: wrong Traefik files"
! grep -q 'cnameRecords/app.local' "$t/s/log" || fail "same name: record of the other LXC deleted"
((bad == 0)) || exit 1
echo "all passed"
