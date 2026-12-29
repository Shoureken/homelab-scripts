# homelab-scripts

Scripts for a Proxmox host with OpenWrt, Traefik and Pi-hole v6 in LXCs. Create an LXC, for
example with a script from [community-scripts.org](https://community-scripts.org/), then run
`add-lxc.sh` to give it an address, an SSH forward, DNS names and an HTTPS route.

| Script | Does |
|---|---|
| `add-lxc.sh` | Asks everything once, then runs the next two |
| `openwrt-add-host.sh` | Static DHCP lease and SSH forward on OpenWrt, `<name>.<device domain>` record on Pi-hole |
| `traefik-add-route.sh` | Traefik route and `<name>.<service domain>` record on Pi-hole |
| `pve-update-apps.sh` | Updates the running LXCs tagged `autoupdate` with community-scripts |
| `homelab-env.sh`, `pihole-lib.sh` | Shared by the others, not run directly |

## Install or update

As root on the Proxmox host:

```sh
sh -c "$(curl -fsSL https://raw.githubusercontent.com/Shoureken/homelab-scripts/main/install.sh)"
```

It asks for each setting, shows the current value in brackets, and keeps it if you press Enter.
On a Proxmox host it lists the containers, networks and backup storages it finds, so you can
pick a number. A value that cannot be right, such as a storage the host does not have, is
asked again.
Scripts go to `~/scripts` (`HOMELAB_SCRIPTS_DIR` changes that). Replaced ones are kept in
`~/scripts/.backup/`; your other files there are not touched. `HOMELAB_REF` installs a
certain commit or tag instead of `main`.

## Settings

Saved for the current user in `~/.config/homelab-scripts/env`, which only that user can read.
`.profile` and `.bashrc` or `.zshrc` load it. The password is stored as plain text.
Every script checks that all the settings it needs are there before it does anything.

| Variable | Example |
|---|---|
| `HOMELAB_BASE_DOMAIN` | `local.example.com` |
| `HOMELAB_DEV_DOMAIN` | `dev.example.com` |
| `HOMELAB_TRAEFIK_CTID` | `102` |
| `HOMELAB_TRAEFIK_HOST` | `traefik.local.example.com` |
| `HOMELAB_OPENWRT_CTID` | `100` |
| `HOMELAB_LAN_PREFIX` | `192.168.0` |
| `HOMELAB_VMBR1_PREFIX` | `10.0.1` |
| `HOMELAB_VPN_PREFIX` | `10.0.2`, or empty |
| `HOMELAB_PIHOLE_SERVERS` | `192.168.0.2` |
| `PIHOLE_PASSWORD` | |
| `HOMELAB_BACKUP_STORAGE` | `backups` |

## What the scripts expect

- `vmbr0` is the home LAN, `vmbr1` an internal network behind OpenWrt, `vmbrVPN` an optional second one.
- Traefik reads `/etc/traefik/conf.d` and has a certificate resolver named `letsencrypt`.
- The SSH forward of a guest uses port `22` followed by the last part of its address.

## Changing the scripts

```sh
git config core.hooksPath .githooks   # once per clone
sh tests/install_test.sh
bash tests/settings_test.sh
```

The hook stops commits that contain a password or a line from `.private-values`, a file you
keep outside git with your own domain and addresses. To add a setting, add a line with
its type to `SETTINGS` in `install.sh`, and to the script's `need` line or its list in `homelab-env.sh`.
