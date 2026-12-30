#!/bin/sh
# Runs install.sh in a throwaway home with a fake curl. Nothing leaves this machine.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
mkdir -p "$t/bin" "$t/home" "$t/pkg/repo-main"
cat >"$t/bin/curl" <<'C'
#!/bin/sh
[ -z "${NO_NET-}" ] || exit 22
while [ $# -gt 0 ]; do [ "$1" = -o ] && out=$2; shift; done
tar -czf "$out" -C "$PKG" .
C
chmod +x "$t/bin/curl"
cp -r "$root/scripts" "$t/pkg/repo-main/scripts"
touch "$t/home/.bashrc"
fail() { echo "FAIL: $*"; cat "$t/out"; exit 1; }
# run "input" [VAR=value...]: same form as the documented one-liner
run() {
  input=$1; shift
  printf "$input" | env -i PATH="$t/bin:$PATH" HOME="$t/home" SHELL=/bin/bash PKG="$t/pkg" "$@" \
    "${SH:-sh}" -c "$(cat "$root/install.sh")" >"$t/out" 2>&1
}
env_file=$t/home/.config/homelab-scripts/env
value() { env -i PATH="$PATH" sh -c '. "$1"; eval "printf %s \"\${$2-unset}\""' _ "$env_file" "$1"; }

if run '' NO_NET=1; then fail "a failed download was accepted"; fi
[ ! -e "$env_file" ] || fail "values saved after a failed download"

# Not on Proxmox: plain questions. The VPN network is left empty, wrong values are asked again.
run "ten\n10\n12\ntraefik.local.example.com\nhttp://local.example.com\nlocal.example.com\ndev.example.com\n10.0\n10.0.0\n10.0.1\n\nhttp://10.0.0.2\n10.0.0.2 10.0.0.3\n it's \$x \"q\" \\\\ z\nbackups\n" ||
  fail "first install"
[ "$(grep -c 'cannot be used' "$t/out")" = 4 ] || fail "wrong values accepted"
[ "$(value HOMELAB_BASE_DOMAIN)" = local.example.com ] || fail "first value"
[ "$(value HOMELAB_PIHOLE_SERVERS)" = "10.0.0.2 10.0.0.3" ] || fail "value with a space"
[ "$(value PIHOLE_PASSWORD)" = " it's \$x \"q\" \\ z" ] || fail "special characters: $(value PIHOLE_PASSWORD)"
[ "$(value HOMELAB_VPN_PREFIX)" = unset ] || fail "empty value saved"
[ "$(value HOMELAB_BACKUP_STORAGE)" = backups ] || fail "last value"
[ "$(stat -c %a "$env_file")" = 600 ] || fail "env file mode"
[ -x "$t/home/scripts/add-lxc.sh" ] || fail "script missing"
[ ! -d "$t/home/scripts/.backup" ] || fail "backup on first install"
got=$(env -i HOME="$t/home" PATH="$PATH" bash -ic 'printf %s "$HOMELAB_OPENWRT_CTID"' 2>/dev/null)
[ "$got" = 10 ] || fail "a new shell does not have the value"

before=$(cat "$env_file")
# everything is set: one question, and Enter, no answer or no keeps all of it
for in in '\n' '' 'n\n' 'what\nNO\n'; do
  run "$in" || fail "keep values without questions"
  [ "$(sort "$env_file")" = "$(printf '%s\n' "$before" | sort)" ] || fail "values changed after: $in"
  grep -q 'Do you want to change them? \[y/N\]' "$t/out" || fail "first question missing"
  ! grep -q 'Press Enter to keep' "$t/out" || fail "asked for the settings after: $in"
done
run 'y\n' || fail "keep values (from file)"
grep -q 'Press Enter to keep' "$t/out" || fail "yes did not ask for the settings"
[ "$(sort "$env_file")" = "$(printf '%s\n' "$before" | sort)" ] || fail "values not kept"
grep -q 'unchanged: add-lxc.sh' "$t/out" || fail "should be unchanged"
[ "$(grep -c '# homelab-scripts' "$t/home/.bashrc")" = 1 ] || fail "loaded twice"

grep -qF 'Domain for services, e.g. local.example.com [local.example.com]' "$t/out" || fail "current value not shown"

# the saved value wins over an old one in the shell; a variable that is not saved is used
run '' HOMELAB_DEV_DOMAIN=old.example.com HOMELAB_VPN_PREFIX=10.0.9 || fail "env run"
[ "$(value HOMELAB_DEV_DOMAIN)" = dev.example.com ] || fail "old shell value replaced the saved one"
[ "$(value HOMELAB_VPN_PREFIX)" = 10.0.9 ] || fail "env value not saved"

echo old >"$t/home/scripts/add-lxc.sh"; echo mine >"$t/home/scripts/own.sh"
run 'y\n\n\n\nnew.example.com\n' || fail "update"
[ "$(value HOMELAB_BASE_DOMAIN)" = new.example.com ] || fail "value not replaced"
[ "$(value HOMELAB_DEV_DOMAIN)" = dev.example.com ] || fail "other value changed"
grep -q 'updated: add-lxc.sh' "$t/out" || fail "not updated"
[ "$(cat "$t"/home/scripts/.backup/*/add-lxc.sh)" = old ] || fail "no backup"
[ "$(cat "$t/home/scripts/own.sh")" = mine ] || fail "own file touched"

lib() { env -i HOME="$1" PATH="$PATH" bash -euo pipefail -c '. "$1/scripts/pihole-lib.sh"; printf "%s" "${#PIHOLE_SERVERS[@]} $PIHOLE_PASSWORD"' _ "$t/home" 2>&1; }
[ "$(lib "$t/home")" = "2  it's \$x \"q\" \\ z" ] || fail "pihole-lib settings: $(lib "$t/home")"
if msg=$(lib "$t/nohome"); then fail "missing settings accepted"; fi
case $msg in *"not set: HOMELAB_PIHOLE_SERVERS"*) ;; *) fail "missing settings message: $msg" ;; esac

# On Proxmox: choices from the host
cat >"$t/bin/pct" <<'C'
#!/bin/sh
cat >/dev/null # must not eat the answers
case "$1 $2" in
  "list ") printf 'VMID Status Lock Name\n200 running openwrt\n201 running backup traefik-a\n202 running web\n203 running traefik-b\n' ;;
  "config 200") printf 'net0: name=eth0,bridge=vmbr0,ip=dhcp\nnet1: name=eth1,bridge=vmbr1,ip=dhcp\n' ;;
  "exec 200") [ "${10}" = eth1 ] && echo '3: eth1    inet 10.0.1.254/24 brd 10.0.1.255 scope global eth1' ;;
  *) exit 1 ;;
esac
C
cat >"$t/bin/pvesm" <<'C'
#!/bin/sh
printf 'Name Type Status\nfirst dir active 1 2\nsecond nfs active 1 2\n'
C
cat >"$t/bin/ip" <<'C'
#!/bin/sh
echo '4: vmbr0    inet 10.0.0.9/24 scope global vmbr0'
C
chmod +x "$t"/bin/*
rm -rf "$t/home/.config"
names='traefik.local.example.com\nlocal.example.com\ndev.example.com\n'
#    openwrt: Enter  traefik: 2nd  names    lan, vmbr1: Enter  no vpn  pihole   pw   storage: 9 is wrong, then 2nd
run "\n2\n$names\n\n\n10.0.0.2\npw\n9\n2\n" || fail "install on Proxmox"
for want in HOMELAB_OPENWRT_CTID=200 HOMELAB_TRAEFIK_CTID=203 HOMELAB_LAN_PREFIX=10.0.0 HOMELAB_VMBR1_PREFIX=10.0.1 \
  HOMELAB_VPN_PREFIX=unset HOMELAB_PIHOLE_SERVERS=10.0.0.2 PIHOLE_PASSWORD=pw HOMELAB_BACKUP_STORAGE=second; do
  [ "$(value "${want%%=*}")" = "${want#*=}" ] || fail "$want expected, got $(value "${want%%=*}")"
done
! grep -qF '(web)' "$t/out" || fail "unrelated LXC offered"

# complete on this host, with no VPN network: only the first question
run '\n' || fail "third run on Proxmox"
! grep -q 'OpenWrt LXC ID' "$t/out" || fail "asked again on Proxmox with everything set"

# another ID by hand; wrong saved values are not offered again
sed -i "s/HOMELAB_LAN_PREFIX=.*/HOMELAB_LAN_PREFIX='10.9.9'/; s/HOMELAB_BACKUP_STORAGE=.*/HOMELAB_BACKUP_STORAGE='gone'/" "$env_file"
run '\n999\n202\n\n\n\n\n\n\n\n\n\nfirst\n' || fail "second run on Proxmox"
[ "$(value HOMELAB_TRAEFIK_CTID)" = 202 ] || fail "typed ID"
[ "$(value HOMELAB_LAN_PREFIX)" = 10.0.0 ] || fail "wrong network kept"
[ "$(value HOMELAB_BACKUP_STORAGE)" = first ] || fail "storage by name"
grep -qF "The current value 'gone' cannot be used" "$t/out" || fail "wrong current value not reported"
! grep -q 'Do you want to change them' "$t/out" || fail "wrong values counted as set"
grep -qF "'999' cannot be used" "$t/out" || fail "unknown LXC accepted"

# a missing setting is asked for right away
sed -i '/PIHOLE_PASSWORD/d' "$env_file"
run '' || fail "run with a missing setting"
! grep -q 'Do you want to change them' "$t/out" && grep -q 'Pi-hole web password \[not set\]' "$t/out" || fail "missing setting not asked for"
echo "all passed (${SH:-sh})"
