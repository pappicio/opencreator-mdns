#!/usr/bin/env python3
"""Foreground mDNS supervisor for OpenCreator Creator 5."""
import ipaddress
import json
import os
import signal
import subprocess
import sys
import time

DBUS = "/opt/bin/dbus-daemon"
AVAHI = "/opt/sbin/avahi-daemon"
PLUGIN_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
AVAHI_CONFIG = os.path.join(PLUGIN_DIR, "config", "avahi-daemon.conf")
EXPECTED_HOSTNAME = "opencreatorsoc"
LOG_PATH = "/tmp/opencreator-mdns.log"
CHECK_INTERVAL = 60
SBC_HOSTNAME = "opencreatorsbc.local"
RESOLVER = "/opt/bin/avahi-resolve-host-name"
API_CONFIG = "/usr/data/opencreator/api-server.json"
running = True


def log(message):
    try:
        if os.path.exists(LOG_PATH) and os.path.getsize(LOG_PATH) > 512 * 1024:
            backup = LOG_PATH + ".1"
            try:
                if os.path.exists(backup):
                    os.remove(backup)
                os.rename(LOG_PATH, backup)
            except OSError:
                pass
        with open(LOG_PATH, "a") as stream:
            stream.write("%s %s\n" % (time.strftime("%Y-%m-%d %H:%M:%S"), message))
    except OSError:
        pass


def run(command, timeout=10):
    return subprocess.run(
        command,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
        timeout=timeout,
        check=False,
    )


def process_running(name):
    try:
        result = subprocess.run(
            ["pidof", name],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=5,
            check=False,
        )
        return result.returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


def avahi_running():
    try:
        return run([AVAHI, "-c"], timeout=5).returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


def ensure_hostname_config():
    if not os.path.isfile(AVAHI_CONFIG):
        raise RuntimeError("Plugin Avahi configuration file is missing")

    section = ""
    active = []
    with open(AVAHI_CONFIG, "r") as stream:
        for line in stream:
            value = line.strip()
            if value.startswith("[") and value.endswith("]"):
                section = value[1:-1].strip().lower()
            elif section == "server" and value.startswith("host-name="):
                active.append(value)

    if active != ["host-name=" + EXPECTED_HOSTNAME]:
        raise RuntimeError(
            "Avahi hostname must be configured in [server] as " + EXPECTED_HOSTNAME
        )


def ensure_services():
    for executable in (DBUS, AVAHI):
        if not os.path.isfile(executable) or not os.access(executable, os.X_OK):
            raise RuntimeError("Required executable is missing: " + executable)

    ensure_hostname_config()

    for d in ("/opt/var/run/dbus", "/opt/var/lib/dbus"):
        os.makedirs(d, exist_ok=True)
    if not os.path.isfile("/opt/var/lib/dbus/machine-id"):
        run(["/opt/bin/dbus-uuidgen", "--ensure"], timeout=10)

    if not process_running("dbus-daemon"):
        log("D-Bus is not running; starting system bus")
        result = run([DBUS, "--system", "--fork"], timeout=15)
        if result.returncode != 0:
            detail = result.stderr.decode("utf-8", "replace").strip()
            raise RuntimeError("D-Bus start failed: " + detail)
        time.sleep(1)

    if not process_running("dbus-daemon"):
        raise RuntimeError("D-Bus process did not appear")

    avahi_was_running = avahi_running()
    if not avahi_was_running:
        log("Avahi is not running; starting daemon")
        result = run([AVAHI, "-D", "-f", AVAHI_CONFIG], timeout=15)
        if result.returncode != 0:
            detail = result.stderr.decode("utf-8", "replace").strip()
            raise RuntimeError("Avahi start failed: " + detail)

    for unused in range(10):
        if avahi_running():
            if not avahi_was_running:
                log("mDNS recovered and is operational: opencreatorsoc.local")
            return
        time.sleep(1)

    raise RuntimeError("Avahi did not become operational")


def resolve_sbc():
    """Return the SBC IPv4 via mDNS, or None when it does not answer."""
    try:
        result = subprocess.run(
            [RESOLVER, "-4", SBC_HOSTNAME],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            timeout=10,
            universal_newlines=True,
            check=False,
        )
        parts = result.stdout.split()
        if result.returncode == 0 and len(parts) >= 2:
            return str(ipaddress.IPv4Address(parts[1]))
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    return None


def sync_remote_host():
    """Keep remote_host in api-server.json equal to the SBC mDNS name.

    Only touches remote_host (other keys are preserved) and only writes when
    the SBC name resolves and the value actually changed.
    """
    if not resolve_sbc():
        return False

    if os.path.isfile(API_CONFIG):
        try:
            with open(API_CONFIG, "r") as stream:
                data = json.load(stream)
            if not isinstance(data, dict):
                raise ValueError("not a JSON object")
        except (OSError, ValueError) as exc:
            log("api-server.json unreadable, not touching it: " + str(exc))
            return False
    else:
        data = {"sync_firmware_res": True}

    if data.get("remote_host") == SBC_HOSTNAME:
        return False

    data["remote_host"] = SBC_HOSTNAME
    tmp = API_CONFIG + ".tmp"
    with open(tmp, "w") as stream:
        json.dump(data, stream, indent=4)
        stream.write("\n")
    os.replace(tmp, API_CONFIG)
    log("api-server.json: remote_host set to " + SBC_HOSTNAME)
    return True


def stop_handler(signum, frame):
    global running
    running = False
    log("Supervisor received shutdown signal")


def main():
    signal.signal(signal.SIGTERM, stop_handler)
    signal.signal(signal.SIGINT, stop_handler)

    if "--sync" in sys.argv:
        try:
            changed = sync_remote_host()
            print("remote_host updated" if changed else "remote_host unchanged (or SBC not reachable)")
            return 0
        except Exception as exc:
            print("ERROR: " + str(exc))
            return 1

    if "--once" in sys.argv:
        try:
            ensure_services()
            return 0
        except Exception as exc:
            log("ERROR: " + str(exc))
            print("ERROR: " + str(exc))
            return 1

    log("OpenCreator mDNS supervisor started")
    while running:
        try:
            ensure_services()
        except Exception as exc:
            log("ERROR: " + str(exc))

        try:
            sync_remote_host()
        except Exception as exc:
            log("ERROR syncing remote_host: " + str(exc))

        # Wait in short increments so service-manager stop is responsive.
        for unused in range(CHECK_INTERVAL):
            if not running:
                break
            time.sleep(1)

    log("OpenCreator mDNS supervisor stopped")
    return 0


if __name__ == "__main__":
    sys.exit(main())
