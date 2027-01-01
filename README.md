# OpenCreator mDNS

> **Not needed any more.** The OpenCreator plugins find each other with OpenCreator's own link (`oc-plugin link`). When all of them are up to date on both machines they remove this plugin.

OpenCreator plugin that gives the Creator 5 and the external SBC (Raspberry Pi / Radxa / Orange Pi used for tunneled mode) stable mDNS names. Both devices store peer hostnames in their configuration, not numeric IP addresses.

> **Disclaimer**
>
> This plugin is provided "as is", without warranty of any kind, express or implied. Whoever installs or uses it does so entirely at
> their own risk and under their own full responsibility. To the maximum extent permitted by law, the author accepts no
> liability of any kind for any damage, loss or injury, direct or indirect, to the printer, to prints, to property, to data or
> to people, arising from installing it, using it or not being able to use it. By installing it you accept these terms.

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
- During install and update, completes the other plugins it works with, here and on the SBC (see "What it installs or checks").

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
4. Runs `scripts/oc-peer.sh`: API Server here, and the plugins of the SBC over SSH, if missing (see "What it installs or checks").
5. Runs one `api-server.json` sync (`opencreator-mdns --sync`).

`OC_NO_PEER=1` skips step 4: it is set when this plugin is installed by another one, so installers never call each other in a loop.
The questions use `/dev/tty`, because `oc-plugin` runs the script without a terminal on stdout. Without a terminal it asks nothing.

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

## What it installs or checks

The OpenCreator plugins work together, so installing or updating any of them checks that these are present on both
machines, and installs the missing ones:

| Machine | Plugin | What it is for |
|---|---|---|
| Creator 5 (SoC) | `opencreator-mdns` (this plugin) | the name `opencreatorsoc.local` |
| Creator 5 (SoC) | [api-server](https://github.com/pappicio/api-server) | dashboard of the Creator, SoC / tunneled switch, sync with the SBC |
| SBC | [oc-plugin manager for SBC](https://github.com/pappicio/oc-plugin-manager-for-SBC-) | `oc-plugin` on the SBC: installs and starts its plugins |
| SBC | [oc-tunneled-mode-monitor](https://github.com/pappicio/oc-tunneled-mode-monitor) | dashboard of the SBC, SoC / tunneled switch, sync with the Creator |
| SBC | [oc-tunneled-mdns](https://github.com/pappicio/oc-tunneled-mdns) | the name `opencreatorsbc.local` |

For itself, this plugin also installs or checks:

- Entware packages: `avahi-dbus-daemon`, `avahi-utils`, `dbus`, `libavahi-client`, `libavahi-dbus-support`, `libdaemon`, `libdbus`, `libexpat`

- **At install** it asks if an SBC is connected. If yes, it asks IP address (suggested when `opencreatorsbc.local` answers), user `[pi]`,
  SSH port `[22]` and password. Without an SBC, only the Creator side is installed.
- What is already there is updated only when its repository has a newer version; its settings stay. The password goes to `ssh` only and is not stored.
- **An update** asks for the other machine only if something is missing there or too old.
- If the other machine is off or the password is wrong, this plugin is installed all the same.
- During a print nothing of this is installed. To run the check later, from the plugin folder: `sh scripts/oc-peer.sh`
- **Uninstalling** removes only this plugin, never the ones in the table.
