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

# the VPN network is left empty
run "local.example.com\ndev.example.com\n12\ntraefik.local.example.com\n10\n10.0.0\n10.0.1\n\n10.0.0.2 10.0.0.3\n it's \$x \"q\" \\\\ z\nbackups\n" ||
  fail "first install"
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
run '' || fail "keep values (from file)"
[ "$(sort "$env_file")" = "$(printf '%s\n' "$before" | sort)" ] || fail "values not kept"
grep -q 'unchanged: add-lxc.sh' "$t/out" || fail "should be unchanged"
[ "$(grep -c '# homelab-scripts' "$t/home/.bashrc")" = 1 ] || fail "loaded twice"

run '' PIHOLE_PASSWORD=fromenv || fail "env run"
grep -qF 'Pi-hole web password [fromenv]' "$t/out" || fail "current value not shown"
[ "$(value PIHOLE_PASSWORD)" = fromenv ] || fail "env value not saved"

echo old >"$t/home/scripts/add-lxc.sh"; echo mine >"$t/home/scripts/own.sh"
run 'new.example.com\n' || fail "update"
[ "$(value HOMELAB_BASE_DOMAIN)" = new.example.com ] || fail "value not replaced"
[ "$(value HOMELAB_DEV_DOMAIN)" = dev.example.com ] || fail "other value changed"
grep -q 'updated: add-lxc.sh' "$t/out" || fail "not updated"
[ "$(cat "$t"/home/scripts/.backup/*/add-lxc.sh)" = old ] || fail "no backup"
[ "$(cat "$t/home/scripts/own.sh")" = mine ] || fail "own file touched"

lib() { env -i HOME="$1" PATH="$PATH" bash -euo pipefail -c '. "$1/scripts/pihole-lib.sh"; printf "%s" "${#PIHOLE_SERVERS[@]} $PIHOLE_PASSWORD"' _ "$t/home" 2>&1; }
[ "$(lib "$t/home")" = "2 fromenv" ] || fail "pihole-lib settings: $(lib "$t/home")"
if msg=$(lib "$t/nohome"); then fail "missing settings accepted"; fi
case $msg in *"not set: HOMELAB_PIHOLE_SERVERS"*) ;; *) fail "missing settings message: $msg" ;; esac
echo "all passed (${SH:-sh})"
