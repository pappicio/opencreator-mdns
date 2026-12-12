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

**On the SBC** (installed from the Creator, or by running `raspberry-mdns/sbc-mdns-install.sh` with sudo)

- Sets the hostname to `opencreatorsbc` and enables mDNS in `systemd-resolved` on the physical LAN interface (service `sbc-mdns`, plus a NetworkManager dispatcher that re-applies it when the network comes up).
- Creates `~/printer_data/config/` if missing, and `config.json` in it (`{"creator_ip": "..."}`) if missing.
- Installs a timer (`sbc-creator-ip.timer`, boot + every 60 s) that checks `opencreatorsoc.local` and keeps `creator_ip` set to that hostname. If an old value (for example a numeric IP) must be replaced, it updates the config and restarts `klipper-mode-monitor` once to reload it. Later IP changes do not modify the config or restart the monitor.
- Restarts `systemd-resolved` at the end of the install so the hostname is announced again even after a reinstall.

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
5. **Always asks** about the Raspberry:
   - not detected: "Is a Raspberry/Radxa available for tunneled mode? [y/N]"
   - already detected: "Raspberry already present. Install/refresh it again over SSH? [y/N]"
   - `n` skips everything; `y` asks IP, SSH port (default 22) and user (default `pi`) and installs on the SBC.
6. Runs one `api-server.json` sync (`opencreator-mdns --sync`).

The questions use `/dev/tty`, because `oc-plugin` runs the script without a terminal on stdin/stdout. Without any terminal the installer asks nothing and just prints the result / manual instructions.

### SBC install over SSH

A single SSH connection is used: the SBC installer is sent inside the command (base64), copied to `~/printer_data/config/sbc-mdns-enabler/sbc-mdns-install.sh` and run with `sudo`. The SSH address is used only for this initial connection; no Creator IP is passed to or stored by the SBC installer. You type the SSH password, then the sudo password if asked. Nothing is stored. Afterwards the installer waits for `opencreatorsbc.local` to appear and prints both devices' IPs.

To do it by hand: copy `raspberry-mdns/sbc-mdns-install.sh` to the SBC and run `sudo sh sbc-mdns-install.sh`.

### Integrity-check limitation

This Entware `opkg` build has no installed-file checksum command. The installer verifies package registration, every file in `opkg files` and critical runtime files: it detects missing files, not altered ones.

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
| SBC | `~/printer_data/config/config.json` (`creator_ip: opencreatorsoc.local`) | SBC installer, timer |
| SBC | `/usr/local/sbin/sbc-mdns-apply.py`, `/usr/local/sbin/sbc-creator-ip-sync.py` | SBC installer |
| SBC | `sbc-mdns.service`, `sbc-creator-ip.service`, `sbc-creator-ip.timer`, `/etc/NetworkManager/dispatcher.d/90-sbc-mdns`, `/etc/systemd/resolved.conf.d/90-sbc-mdns.conf` | SBC installer |
| SBC | backups of the replaced files in `/var/backups/sbc-mdns/<date>/` | SBC installer |

## Troubleshooting

- Creator side: `avahi-resolve-host-name -4 opencreatorsbc.local` (note: it returns exit code 0 even on timeout, read the output), `ps w | grep avahi`, `tail /tmp/opencreator-mdns.log` (timestamps are UTC).
- SBC side: `resolvectl status wlan0 | grep -i mdns`, `resolvectl query -4 opencreatorsoc.local`, `systemctl list-timers | grep creator-ip`.
- If the SBC stops answering after mDNS was toggled by hand: `sudo systemctl restart systemd-resolved; sudo /usr/local/sbin/sbc-mdns-apply.py`.

## Uninstallation

Uninstalling the plugin intentionally leaves the Avahi/D-Bus packages, the Avahi configuration and everything installed on the SBC in place, because they may be shared by other software.
