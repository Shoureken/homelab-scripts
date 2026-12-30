# homelab-scripts

Scripts for a Proxmox host with OpenWrt, Traefik and Pi-hole v6 in LXCs. Create an LXC, for
example with a script from [community-scripts.org](https://community-scripts.org/), then run
`add-lxc.sh` to give it an address, DNS names and an HTTPS route.

| Script | Does |
|---|---|
| `add-lxc.sh` | Asks everything once, then runs the next two |
| `openwrt-add-host.sh` | Static DHCP lease on OpenWrt, `<name>.<device domain>` record on Pi-hole |
| `traefik-add-route.sh` | Traefik route and `<name>.<service domain>` record on Pi-hole |
| `remove-lxc.sh` | Makes a last protected backup, deletes the records above and then the LXC |
| `restore-lxc.sh` | Restores an LXC from a backup, found by ID or name, then offers to run `add-lxc.sh` |
| `pve-update-apps.sh` | Updates the running LXCs tagged `autoupdate` with community-scripts |
| `homelab-env.sh`, `pihole-lib.sh` | Shared by the others, not run directly |

## Install or update

As root on the Proxmox host:

```sh
sh -c "$(curl -fsSL https://raw.githubusercontent.com/Shoureken/homelab-scripts/main/install.sh)"
```

It asks for each setting, shows the current value in brackets, and keeps it if you press Enter.
When all of them are set already, it first asks whether you want to change them (Enter means no).
On a Proxmox host it lists the containers, networks and backup storages it finds, so you can
pick a number. A value that cannot be right, such as a storage the host does not have, is
asked again.
Scripts go to `~/scripts` (`HOMELAB_SCRIPTS_DIR` changes that). Replaced ones are kept in
`~/scripts/.backup/`; your other files there are not touched. `HOMELAB_REF` installs a
certain commit or tag instead of `main`.

## Removing an LXC

```sh
~/scripts/remove-lxc.sh --dry-run 150   # only shows what it would do
~/scripts/remove-lxc.sh 150
```

It finds the entries of the LXC by MAC, address and name. Then it asks these questions, each with the
details above it (Enter means yes), and starts after the last answer:

1. Delete the Pi-hole DNS records?
2. Delete the Traefik files?
3. Delete the OpenWrt static IPs, DNS entries and port forwards? (Older LXCs still have a forward.)
4. Delete the LXC?
5. Make a last backup before removal? Asked when the LXC is deleted. It is protected and made before
   anything is deleted; if it fails, nothing is deleted.

Copies of the Traefik files and the LXC's settings go to `~/removed-lxc/`.

- Folders of the host mounted in the LXC are neither backed up nor deleted. They are listed.
- A Traefik file that also points to something else is left alone and listed.
- It refuses the OpenWrt, Traefik and Pi-hole LXCs in the settings, a protected LXC, and an LXC
  with a disk that is not in its backup.
- Protected backups are never pruned. Delete them yourself when you no longer need them.

## Restoring an LXC

```sh
~/scripts/restore-lxc.sh 150    # or a guest name, or part of one
```

It lists the backups of that LXC on the backup storage with ID, name and date. After you pick one, it
asks for the new ID (the previous one is suggested if it is free), restores it, and asks whether to run
`add-lxc.sh` for it. Enter at the list exits.

- It never overwrites an existing LXC.
- The disks go to the storage they were on, or you are asked when that is gone.
- If another guest has the same MAC address, the restored LXC gets a new one.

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
- No port forwards are added. To reach a guest directly, for example with SSH, the home LAN needs a
  route to the internal networks through OpenWrt, and OpenWrt has to allow that traffic.

## Changing the scripts

```sh
git config core.hooksPath .githooks   # once per clone
sh tests/install_test.sh
bash tests/settings_test.sh
bash tests/add_test.sh
bash tests/remove_test.sh
bash tests/restore_test.sh
```

The hook stops commits that contain a password or a line from `.private-values`, a file you
keep outside git with your own domain and addresses. To add a setting, add a line with
its type to `SETTINGS` in `install.sh`, and to the script's `need` line or its list in `homelab-env.sh`.
