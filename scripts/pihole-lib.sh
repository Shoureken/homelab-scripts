# Shared Pi-hole v6 helpers. Source this file; do not run it.
# Records are written to every server in HOMELAB_PIHOLE_SERVERS. If your Pi-holes are kept
# in sync (nebula-sync for example), list only the primary.
. "$(dirname "${BASH_SOURCE[0]}")/homelab-env.sh"
need HOMELAB_PIHOLE_SERVERS HOMELAB_DEV_DOMAIN PIHOLE_PASSWORD
read -ra PIHOLE_SERVERS <<<"$HOMELAB_PIHOLE_SERVERS"
DEV_DOMAIN=$HOMELAB_DEV_DOMAIN

# pihole_add_one <server> <hosts|cnameRecords> <entry>
pihole_add_one() {
  local server=$1 key=$2 entry=$3 url="http://$1" pw body sid list code enc old rc=0
  pw=${PIHOLE_PASSWORD-}
  [[ -n $pw ]] || { echo "no password for $server; set PIHOLE_PASSWORD or run install.sh" >&2; return 1; }
  pw=${pw//\\/\\\\}; pw=${pw//\"/\\\"}

  # the password goes through stdin so it does not show in the process list
  body=$(printf '{"password":"%s"}' "$pw" | curl -sS --max-time 10 -X POST "$url/api/auth" \
    -H 'Content-Type: application/json' --data-binary @-) ||
    { echo "cannot reach Pi-hole at $server" >&2; return 1; }
  sid=$(sed -n 's/.*"sid":"\([^"]*\)".*/\1/p' <<<"$body")
  [[ -n $sid ]] || { echo "Pi-hole login failed on $server" >&2; return 1; }

  if list=$(curl -sSf --max-time 10 -H "sid: $sid" "$url/api/config/dns/$key"); then
    old=
    if [[ $key == hosts ]]; then
      # same name already pointing somewhere else?
      old=$(grep -oE '"[0-9a-fA-F.:]+ [^"]+"' <<<"$list" | tr -d '"' |
        awk -v n="${entry#* }" '{for (i = 2; i <= NF; i++) if ($i == n) print $1}' || true)
    fi
    if grep -qF "\"$entry\"" <<<"$list"; then
      echo "skip: $server already has $entry"
    elif [[ -n $old ]]; then
      echo "$server already maps ${entry#* } to $old; not changed" >&2
      rc=1
    else
      enc=${entry// /%20}; enc=${enc//,/%2C}
      code=$(curl -sS --max-time 10 -o /dev/null -w '%{http_code}' -X PUT \
        -H "sid: $sid" "$url/api/config/dns/$key/$enc") || code=000
      if [[ $code == 2?? ]]; then
        echo "$server added: $entry"
      else
        echo "$server rejected '$entry' (HTTP $code)" >&2
        rc=1
      fi
    fi
  else
    echo "could not read the record list on $server" >&2
    rc=1
  fi

  curl -sS --max-time 10 -o /dev/null -X DELETE -H "sid: $sid" "$url/api/auth" || true
  return $rc
}

# pihole_add <hosts|cnameRecords> <entry>
pihole_add() {
  local s rc=0
  for s in "${PIHOLE_SERVERS[@]}"; do
    pihole_add_one "$s" "$1" "$2" || rc=1
  done
  return $rc
}
