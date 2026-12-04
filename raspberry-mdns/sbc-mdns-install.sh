#!/bin/sh
set -eu

HOSTNAME="opencreatorsbc"
BACKUP="/var/backups/sbc-mdns/$(date +%Y%m%d-%H%M%S)"
HELPER="/usr/local/sbin/sbc-mdns-apply.py"
SERVICE="/etc/systemd/system/sbc-mdns.service"
DISPATCHER="/etc/NetworkManager/dispatcher.d/90-sbc-mdns"
RESOLVED_CONF="/etc/systemd/resolved.conf.d/90-sbc-mdns.conf"

log() { echo "[INFO] $*"; }
fail() { echo "[ERROR] $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || fail "Run this installer with sudo."

log "Checking required packages..."

PACKAGES="systemd-resolved dbus network-manager iproute2 python3"
MISSING=""

for package in $PACKAGES; do
    if ! dpkg-query -W -f='${Status}' "$package" 2>/dev/null |
        grep -q "install ok installed"; then
        MISSING="$MISSING $package"
    fi
done

if [ -n "$MISSING" ]; then
    log "Installing missing packages:$MISSING"
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y $MISSING
fi

for command in ip python3 resolvectl hostnamectl systemctl; do
    command -v "$command" >/dev/null 2>&1 ||
        fail "Required command unavailable: $command"
done

mkdir -p "$BACKUP"
mkdir -p /etc/systemd/resolved.conf.d
mkdir -p /etc/NetworkManager/dispatcher.d

backup_file() {
    file="$1"
    if [ -e "$file" ]; then
        mkdir -p "$BACKUP$(dirname "$file")"
        cp -a "$file" "$BACKUP$file"
    fi
}

log "Backing up existing configuration..."

for file in \
    /etc/hostname \
    /etc/hosts \
    "$RESOLVED_CONF" \
    "$HELPER" \
    "$SERVICE" \
    "$DISPATCHER" \
    /usr/local/sbin/sbc-creator-ip-sync.py \
    /etc/systemd/system/sbc-creator-ip.service \
    /etc/systemd/system/sbc-creator-ip.timer
do
    backup_file "$file"
done

log "Configuring hostname..."
hostnamectl set-hostname "$HOSTNAME"

if grep -q '^127\.0\.1\.1[[:space:]]' /etc/hosts; then
    sed -i \
        's/^127\.0\.1\.1[[:space:]].*/127.0.1.1\topencreatorsbc/' \
        /etc/hosts
else
    printf '\n127.0.1.1\topencreatorsbc\n' >> /etc/hosts
fi

log "Configuring systemd-resolved mDNS..."

cat > "$RESOLVED_CONF" <<'EOF'
[Resolve]
MulticastDNS=yes
EOF

systemctl enable --now systemd-resolved.service
systemctl restart systemd-resolved.service

log "Creating physical LAN interface detector..."

cat > "$HELPER" <<'PYTHON'
#!/usr/bin/python3
import fcntl
import ipaddress
import json
import os
import re
import signal
import subprocess
import sys
import time
import threading

HOSTNAME = "opencreatorsbc.local"
CHECK_INTERVAL = 60
RETRY_INTERVAL = 10
RETRY_DURATION = 180
RESTART_DELAY = 3
LOCK_FILE = "/run/sbc-mdns-supervisor.lock"

running = True
stop_event = threading.Event()


def log(message):
    print(time.strftime("%Y-%m-%d %H:%M:%S"), message, flush=True)


def run(args, timeout=8):
    return subprocess.run(
        args, text=True, stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT, timeout=timeout
    )


def stop_handler(signum, frame):
    global running
    running = False
    stop_event.set()


def get_interfaces():
    links = json.loads(run(["ip", "-j", "link", "show"]).stdout)
    addresses = json.loads(run(["ip", "-j", "addr", "show"]).stdout)
    addr_by_name = {item["ifname"]: item for item in addresses}

    interfaces = []
    local_ips = set()

    for link in links:
        name = link.get("ifname", "")
        flags = link.get("flags", [])
        kind = (link.get("linkinfo") or {}).get("info_kind")

        if name == "lo" or "UP" not in flags or kind:
            continue

        sys_path = "/sys/class/net/" + name
        device = os.path.exists(sys_path + "/device")
        wireless = os.path.exists(sys_path + "/wireless")

        if not (device or wireless) or link.get("link_type") != "ether":
            continue

        global_addresses = []

        for info in addr_by_name.get(name, {}).get("addr_info", []):
            if info.get("scope") != "global" or info.get("family") != "inet":
                continue
            try:
                address = ipaddress.ip_interface(
                    info["local"] + "/" + str(info["prefixlen"])
                )
                global_addresses.append(address)
                local_ips.add(str(address.ip))
            except (ValueError, KeyError):
                continue

        if global_addresses:
            interfaces.append((name, global_addresses))

    return interfaces, local_ips


def apply_mdns():
    interfaces, local_ips = get_interfaces()

    if not interfaces:
        log("[WARN] No active physical LAN interface with a global IPv4 address")
        return local_ips

    for name, addresses in interfaces:
        for address in addresses:
            log(f"[INFO] LAN interface {name}: {address}")

        result = run(["resolvectl", "mdns", name, "yes"])
        if result.returncode == 0:
            log(f"[OK] mDNS enabled on {name}")
        else:
            log(f"[ERROR] Cannot enable mDNS on {name}: {result.stdout.strip()}")

    return local_ips


def hostname_is_correct(local_ips):
    if not local_ips:
        return False

    run(["resolvectl", "flush-caches"])

    result = run([
        "resolvectl", "query", "--protocol=mdns", "-4", HOSTNAME
    ])

    if result.returncode != 0:
        log(f"[WARN] mDNS query failed: {result.stdout.strip()}")
        return False

    resolved_ips = set(re.findall(
        r"(?<![\d.])(?:\d{1,3}\.){3}\d{1,3}(?![\d.])",
        result.stdout
    ))

    log(f"[INFO] {HOSTNAME} resolved to: {sorted(resolved_ips)}")

    if resolved_ips & local_ips:
        log("[OK] Hostname resolves to this SBC")
        return True

    log(f"[WARN] Hostname does not resolve to this SBC (local IPs: {sorted(local_ips)})")
    return False


def check_once():
    local_ips = apply_mdns()
    return hostname_is_correct(local_ips)


def recover():
    deadline = time.monotonic() + RETRY_DURATION
    attempt = 0

    log("[WARN] Starting mDNS recovery sequence (maximum 180 seconds)")

    while running and time.monotonic() < deadline:
        attempt += 1
        log(f"[INFO] Recovery attempt {attempt}")

        if check_once():
            log("[OK] mDNS recovered")
            return True

        if not running or time.monotonic() >= deadline:
            break

        log("[WARN] Restarting systemd-resolved")
        result = run(
            ["systemctl", "restart", "systemd-resolved.service"],
            timeout=20
        )

        if result.returncode != 0:
            log(f"[ERROR] Restart failed: {result.stdout.strip()}")

        remaining = deadline - time.monotonic()
        if stop_event.wait(min(RESTART_DELAY, max(0, remaining))):
            return False

        if not running or time.monotonic() >= deadline:
            break

        if check_once():
            log("[OK] mDNS recovered")
            return True

        remaining = deadline - time.monotonic()
        if remaining > 0 and stop_event.wait(min(RETRY_INTERVAL, remaining)):
            return False

    log("[ERROR] mDNS recovery failed: 180-second deadline reached")
    return False


def main():
    signal.signal(signal.SIGTERM, stop_handler)
    signal.signal(signal.SIGINT, stop_handler)

    os.makedirs("/run/lock", exist_ok=True)

    lock = open(LOCK_FILE, "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        log("[INFO] Another supervisor instance is already running")
        return 0

    if "--once" in sys.argv:
        return 0 if check_once() else 1

    log("[INFO] OpenCreator SBC mDNS supervisor started")

    while running:
        if not check_once():
            recover()

        if running:
            stop_event.wait(CHECK_INTERVAL)

    log("[INFO] mDNS supervisor stopped")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:
        log(f"[ERROR] Supervisor exception: {exc}")
        sys.exit(1)
PYTHON

chmod 755 "$HELPER"

log "Creating systemd service..."

cat > "$SERVICE" <<'EOF'
[Unit]
Description=OpenCreator SBC mDNS Supervisor
After=systemd-resolved.service network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/sbin/sbc-mdns-apply.py
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF

log "Creating NetworkManager dispatcher..."

cat > "$DISPATCHER" <<'EOF'
#!/bin/sh
case "${2:-}" in
    up|dhcp4-change|dhcp6-change)
        sleep 2
        /bin/systemctl try-restart sbc-mdns.service
        ;;
esac
exit 0
EOF

chmod 755 "$DISPATCHER"

log "Creating Creator IP sync (mode monitor config.json)..."

TARGET_USER="${SUDO_USER:-pi}"
TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
[ -n "$TARGET_HOME" ] || TARGET_HOME="/home/$TARGET_USER"
MONITOR_CONFIG="$TARGET_HOME/printer_data/config/klipper_mode_monitor/config.json"
MONITOR_DIR="$(dirname "$MONITOR_CONFIG")"
CREATOR_IP_ARG="${1:-}"

# Create the folder (owned by the normal user, not root) if it does not exist.
if [ ! -d "$MONITOR_DIR" ]; then
    log "Creating $MONITOR_DIR"
    su -s /bin/sh "$TARGET_USER" -c "mkdir -p '$MONITOR_DIR'" ||
        fail "Cannot create $MONITOR_DIR"
fi

# Create config.json if missing, using the Creator IP passed by the Creator
# installer ($1) or, failing that, resolved through mDNS.
if [ ! -f "$MONITOR_CONFIG" ]; then
    CREATOR_IP_INIT="$CREATOR_IP_ARG"
    if ! echo "$CREATOR_IP_INIT" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}$'; then
        CREATOR_IP_INIT="$(resolvectl query -4 --legend=no opencreatorsoc.local 2>/dev/null |
            grep -Eo '[0-9]{1,3}(\.[0-9]{1,3}){3}' | head -n 1 || true)"
    fi
    if [ -n "$CREATOR_IP_INIT" ]; then
        printf '{\n    "creator_ip": "%s"\n}\n' "$CREATOR_IP_INIT" > "$MONITOR_CONFIG"
        chown "$TARGET_USER": "$MONITOR_CONFIG"
        log "Created $MONITOR_CONFIG (creator_ip $CREATOR_IP_INIT)"
    else
        log "WARNING: Creator IP unknown: config.json not created (the sync timer will not create it)"
    fi
fi

cat > /usr/local/sbin/sbc-creator-ip-sync.py <<'PYSYNC'
#!/usr/bin/python3
"""Write the Creator 5 IPv4 (found via mDNS) into the mode monitor config.json.

Only touches creator_ip, only when it changed; then restarts the monitor
(it reads config.json once, at startup).
"""
import json
import os
import re
import subprocess
import sys

NAME = "opencreatorsoc.local"
SERVICE = "klipper-mode-monitor"
config = sys.argv[1]


def resolve():
    for cmd in (["resolvectl", "query", "-4", "--legend=no", NAME],
                ["getent", "ahostsv4", NAME]):
        try:
            out = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                 universal_newlines=True, timeout=15).stdout
        except (OSError, subprocess.SubprocessError):
            continue
        match = re.search(r"\b(\d{1,3}(?:\.\d{1,3}){3})\b", out)
        if match:
            return match.group(1)
    return None


if not os.path.isfile(config):
    sys.exit(0)

ip = resolve()
if not ip:
    print("Creator not reachable via mDNS, nothing changed")
    sys.exit(0)

with open(config) as stream:
    data = json.load(stream)

if data.get("creator_ip") == NAME:
    sys.exit(0)

if data.get("creator_ip") == ip:
    sys.exit(0)

data["creator_ip"] = ip
st = os.stat(config)
tmp = config + ".tmp"
with open(tmp, "w") as stream:
    json.dump(data, stream, indent=4)
    stream.write("\n")
os.chown(tmp, st.st_uid, st.st_gid)
os.chmod(tmp, st.st_mode & 0o777)
os.replace(tmp, config)
print("creator_ip set to " + ip)

if subprocess.call(["systemctl", "is-active", "--quiet", SERVICE]) == 0:
    subprocess.call(["systemctl", "restart", SERVICE])
    print(SERVICE + " restarted")
PYSYNC

chmod 755 /usr/local/sbin/sbc-creator-ip-sync.py

cat > /etc/systemd/system/sbc-creator-ip.service <<UNIT_END
[Unit]
Description=OpenCreator: sync Creator 5 IP into mode monitor config
After=sbc-mdns.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/sbc-creator-ip-sync.py $MONITOR_CONFIG
UNIT_END

cat > /etc/systemd/system/sbc-creator-ip.timer <<'UNIT_END'
[Unit]
Description=OpenCreator: periodic Creator 5 IP sync

[Timer]
OnBootSec=30
OnUnitActiveSec=60

[Install]
WantedBy=timers.target
UNIT_END

log "Enabling mDNS service..."

systemctl daemon-reload
systemctl enable --now sbc-mdns.service
systemctl enable --now sbc-creator-ip.timer

# Force resolved to re-announce the hostname (needed when mDNS was toggled
# off/on before, e.g. on a reinstall): restart, then re-apply per-link mDNS.
log "Re-announcing hostname over mDNS..."
systemctl restart systemd-resolved.service
sleep 3
systemctl restart sbc-mdns.service
sleep 2

log "Verifying installation..."

systemctl is-active --quiet systemd-resolved.service ||
    fail "systemd-resolved is not active"

systemctl is-active --quiet sbc-mdns.service ||
    fail "sbc-mdns service is not active"

echo
echo "===== RASPBERRY INSTALLATION RESULT ====="
echo "Hostname: $(hostname -f 2>/dev/null || hostname).local"
echo "Addresses:"

ip -o addr show scope global |
    awk '{print "  " $2 " " $4}'

echo
echo "Service:"
systemctl is-active sbc-mdns.service

echo
echo "mDNS status:"
resolvectl status

echo
echo "Backup directory: $BACKUP"
echo "[OK] Raspberry mDNS installation completed."
