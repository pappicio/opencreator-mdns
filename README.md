# OpenCreator mDNS

OpenCreator plugin that gives the Creator 5 and the external SBC (Raspberry Pi / Radxa / Orange Pi used for tunneled mode) stable mDNS names. Both devices store peer hostnames in their configuration, not numeric IP addresses.

| Device | Hostname |
|---|---|
| Creator 5 | `opencreatorsoc.local` |
| Raspberry / Radxa (SBC) | `opencreatorsbc.local` |

Hostnames are case-insensitive; the configured ones are lowercase.

## What it does

**On the Creator 5**

- Installs and checks the Entware Avahi/D-Bus packages.
- Runs a supervisor (compiled C binary `bin/opencreator-mdns`, source in `src/mdns_service.c`; no Python resident in RAM) that keeps D-Bus and Avahi alive and announces `opencreatorsoc.local`.
- Every 60 seconds checks that `opencreatorsbc.local` resolves and keeps `remote_host` in `/usr/data/opencreator/api-server.json` set to that hostname (never its numeric IP).
- During install, optionally installs the mDNS part on the SBC over SSH (see below).

**On the SBC**: handled by the separate plugin [oc-tunneled-mdns](https://github.com/pappicio/oc-tunneled-mdns) (installed through the [OC plugin manager for SBC](https://github.com/pappicio/oc-plugin-manager-for-SBC-)). See its README.

Both sync jobs only touch their own key (`remote_host` / `creator_ip`), preserve other keys, and store the peer's mDNS hostname only when it resolves and the configured value differs. Numeric IP addresses are not persisted. An unavailable peer never overwrites a good value.

## Build (Creator 5 side)

The SoC part is C (`src/mdns_service.c`, libc only). Build it on the Ubuntu VM with the Ingenic xburst2 toolchain:

```
make CROSS_COMPILE=/path/to/mips-xburst2-linux-gnu-     # static, stripped, MIPS32r2 / nan2008
```

This produces `bin/opencreator-mdns`. Copy the plugin folder (with the binary) to the printer; `install.sh` refuses to run if the binary is missing. `scp` strips the executable bit; the loader and the installer restore it.

## Installation

```
oc-plugin install /usr/data/opencreator/opencreator-mdns
```

The installer:

1. Checks the eight Avahi/D-Bus packages (`avahi-dbus-daemon`, `avahi-utils`, `dbus`, `libavahi-client`, `libavahi-dbus-support`, `libdaemon`, `libdbus`, `libexpat`), their dependencies and every file listed by `opkg files`; installs or reinstalls what is missing.
2. Verifies critical executables and libraries.
3. Starts Avahi once (`opencreator-mdns --once`) to check that it works.
4. Looks for `opencreatorsbc.local` (one attempt, up to 5 s).
5. If `opencreatorsbc.local` already answers, the SBC part is skipped (it is already set up). Otherwise asks "Is a ... SBC available? [y/N]"; on `y` it asks IP, SSH port (default 22) and user (default `pi`), then over SSH:
   - installs the OC plugin manager for SBC (`oc-plugin`) if missing (git clone + its `install.sh`);
   - installs `oc-tunneled-mdns` with `oc-plugin install` (or re-applies it if already there).
   The bootstrap (`sbc-remote/sbc-bootstrap.sh`) is copied over stdin and run with a tty: you type the SSH password (twice) and the sudo password if asked. Nothing is stored.
6. Runs one `api-server.json` sync (`opencreator-mdns --sync`).

Set `OC_MDNS_NO_PEER=1` to skip the SBC part (used automatically by `update.sh` and when this plugin is installed from the SBC).
The questions use `/dev/tty`, because `oc-plugin` runs the script without a terminal on stdout. Without a terminal it asks nothing and prints the manual steps.

### Installing from the SBC instead

`oc-plugin install https://github.com/pappicio/oc-tunneled-mdns.git` on the SBC configures the SBC and then offers to install this plugin on the Creator over SSH (user default `opencreator`).

## Runtime

The plugin manager starts `bin/mdns-service.sh` (a tiny loader), which `exec`s `bin/opencreator-mdns` in the foreground. The supervisor:

- starts D-Bus (creating its runtime dirs and machine-id if needed) and Avahi when they are not running;
- checks health every 60 s and recovers;
- syncs `remote_host` (see above);
- logs to `/tmp/opencreator-mdns.log` (rotated at 512 KB);
- exits cleanly on SIGTERM/SIGINT.

Manual commands:

```
bin/opencreator-mdns --once   # start/verify Avahi once and exit
bin/opencreator-mdns --sync   # update api-server.json once and exit
```

No scripts or services are added to `/etc/init.d`.

## Files written

| Where | File | By |
|---|---|---|
| Creator | `/usr/data/opencreator/api-server.json` (`remote_host: opencreatorsbc.local`; created with `sync_firmware_res: true` if missing) | supervisor, installer |

## Troubleshooting

- Creator side: `avahi-resolve-host-name -4 opencreatorsbc.local` (note: it returns exit code 0 even on timeout, read the output), `ps w | grep avahi`, `tail /tmp/opencreator-mdns.log` (timestamps are UTC).
- SBC side: `resolvectl status wlan0 | grep -i mdns`, `resolvectl query -4 opencreatorsoc.local`, `systemctl list-timers | grep creator-ip`.
- If the SBC stops answering after mDNS was toggled by hand: `sudo systemctl restart systemd-resolved; sudo /usr/local/sbin/sbc-mdns-apply.py`.

## Uninstallation

Uninstalling the plugin intentionally leaves the Avahi/D-Bus packages, the Avahi configuration and everything installed on the SBC in place, because they may be shared by other software.
