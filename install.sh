#!/bin/sh
set -eu

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
OPKG="${OPKG:-/opt/bin/opkg}"
PYTHON="/usr/data/python-hf/bin/python3"
[ -x "$PYTHON" ] || PYTHON="/usr/prog/Python-3.8.2/bin/python3"
[ -x "$PYTHON" ] || PYTHON="$(command -v python3 || true)"
[ -n "$PYTHON" ] || { echo "ERROR: Python interpreter not found."; exit 1; }
PATH="/opt/bin:/opt/sbin:$PATH"; export PATH
AVAHI_CONFIG="$SCRIPT_DIR/config/avahi-daemon.conf"
HOSTNAME="opencreatorsoc"

# All direct Avahi/D-Bus packages previously verified on Creator 5.
REQUIRED_PACKAGES="avahi-dbus-daemon avahi-utils dbus libavahi-client libavahi-dbus-support libdaemon libdbus libexpat"

echo "OpenCreator mDNS: checking Entware and required packages..."

if [ ! -x "$OPKG" ]; then
    echo "ERROR: Entware opkg not found at $OPKG"
    exit 1
fi

is_installed() {
    "$OPKG" list-installed 2>/dev/null |
        awk -v name="$1" '$1 == name { found=1 } END { exit !found }'
}

package_files_ok() {
    package="$1"
    files="$("$OPKG" files "$package" 2>/dev/null | sed -n 's/^\(\/.*\)$/\1/p')"
    [ -n "$files" ] || return 1

    printf '%s\n' "$files" | while IFS= read -r file; do
        [ -e "$file" ] || [ -L "$file" ] || {
            echo "Missing file from $package: $file"
            exit 1
        }
    done
}

MISSING=""
DAMAGED=""

# Inspect Depends metadata from Entware and verify every dependency group.
# Alternative dependencies (foo | bar) are accepted when any alternative exists.
dependencies_missing() {
    "$PYTHON" - "$OPKG" "$1" <<'PYDEPS'
import re
import subprocess
import sys

opkg, package = sys.argv[1:3]
try:
    installed_output = subprocess.check_output(
        [opkg, "list-installed"], stderr=subprocess.DEVNULL, text=True
    )
    installed = {line.split()[0] for line in installed_output.splitlines() if line.split()}

    status = subprocess.check_output(
        [opkg, "status", package], stderr=subprocess.DEVNULL, text=True
    )
    depends = ""
    for line in status.splitlines():
        if line.startswith("Depends:"):
            depends = line.split(":", 1)[1].strip()
            break

    missing = []
    for group in depends.split(","):
        alternatives = []
        for alternative in group.split("|"):
            match = re.match(r"\s*([A-Za-z0-9+_.-]+)", alternative)
            if match:
                alternatives.append(match.group(1))
        if alternatives and not any(name in installed for name in alternatives):
            missing.append("|".join(alternatives))

    print("\n".join(missing))
except Exception as exc:
    print("CHECK_ERROR:" + str(exc))
    sys.exit(2)
PYDEPS
}

for package in $REQUIRED_PACKAGES; do
    if ! is_installed "$package"; then
        echo "Missing package: $package"
        MISSING="$MISSING $package"
    elif ! package_files_ok "$package"; then
        echo "Incomplete package: $package"
        DAMAGED="$DAMAGED $package"
    else
        missing_dependencies="$(dependencies_missing "$package")"
        case "$missing_dependencies" in
            CHECK_ERROR:*)
                echo "ERROR: Could not inspect dependencies for $package: $missing_dependencies"
                exit 1
                ;;
            "")
                echo "Package and dependencies OK: $package"
                ;;
            *)
                echo "Missing dependencies for $package: $missing_dependencies"
                DAMAGED="$DAMAGED $package"
                ;;
        esac
    fi
done

if [ -n "$MISSING$DAMAGED" ]; then
    echo "Updating Entware package indexes..."
    "$OPKG" update

    if [ -n "$MISSING" ]; then
        echo "Installing missing packages:$MISSING"
        "$OPKG" install $MISSING
    fi

    for package in $DAMAGED; do
        echo "Reinstalling incomplete package: $package"
        "$OPKG" install --force-reinstall "$package"
    done
fi

echo "Verifying package installation and file inventory..."
for package in $REQUIRED_PACKAGES; do
    if ! is_installed "$package"; then
        echo "ERROR: Required package is still missing: $package"
        exit 1
    fi
    if ! package_files_ok "$package"; then
        echo "ERROR: Package file verification failed: $package"
        exit 1
    fi
done

# Verify critical runtime files independently of the package file lists.
for path in \
    /opt/bin/dbus-daemon \
    /opt/sbin/avahi-daemon \
    /opt/bin/avahi-resolve-host-name \
    /opt/lib/libavahi-client.so.3 \
    /opt/lib/libdbus-1.so.3 \
    /opt/lib/libexpat.so.1
do
    if [ ! -e "$path" ]; then
        echo "ERROR: Required runtime component is missing: $path"
        exit 1
    fi
done

if [ ! -f "$AVAHI_CONFIG" ]; then
    echo "ERROR: Plugin Avahi configuration not found: $AVAHI_CONFIG"
    exit 1
fi

if ! awk '
    /^\[server\][[:space:]]*$/ { server=1; next }
    /^\[/ { server=0 }
    server && /^[[:space:]]*host-name[[:space:]]*=[[:space:]]*opencreatorsoc[[:space:]]*$/ { found=1 }
    END { exit !found }
' "$AVAHI_CONFIG"; then
    echo "ERROR: Invalid hostname configuration in plugin config."
    exit 1
fi

chmod 755 "$SCRIPT_DIR/bin/mdns-service.sh"

echo "Starting Avahi once to verify it works..."
"$PYTHON" "$SCRIPT_DIR/bin/mdns_service.py" --once || echo "WARNING: Avahi did not start now; see /tmp/opencreator-mdns.log"

echo "OpenCreator mDNS installation checks completed."
echo "mDNS hostname: ${HOSTNAME}.local"
echo "The service starts automatically through the OpenCreator plugin manager."

# ------------------------------------------------------------------
# Raspberry / Radxa mDNS association (tunneled mode)
# ------------------------------------------------------------------

RASPBERRY_SCRIPT="$SCRIPT_DIR/raspberry-mdns/sbc-mdns-install.sh"

# Whatever happens below, if the SBC is visible write its IP into api-server.json.
trap '"$PYTHON" "$SCRIPT_DIR/bin/mdns_service.py" --sync || true' EXIT
RASPBERRY_HOSTNAME="opencreatorsbc.local"
CREATOR_HOSTNAME="opencreatorsoc.local"
AVAHI_RESOLVER="/opt/bin/avahi-resolve-host-name"

# oc-plugin runs this script without a TTY on stdin/stdout, so talk to the
# terminal directly through /dev/tty.
if ( : < /dev/tty ) 2>/dev/null; then HAVE_TTY=1; else HAVE_TTY=0; fi

tty_say() { if [ "$HAVE_TTY" = 1 ]; then printf '%s\n' "$*" > /dev/tty; else printf '%s\n' "$*"; fi; }
tty_ask() { # $1 = prompt, $2 = default
    printf '%s' "$1" > /dev/tty
    ANSWER=""
    read -r ANSWER < /dev/tty || ANSWER=""
    [ -n "$ANSWER" ] || ANSWER="${2:-}"
}

creator_addresses() {
    ip -4 -o addr show scope global 2>/dev/null | awk '{print "  " $2 ": " $4}'
}

show_creator_result() {
    echo
    echo "===== CREATOR 5 ====="
    echo "Hostname: $CREATOR_HOSTNAME"
    echo "IP addresses:"
    creator_addresses
}

show_manual_instructions() {
    echo
    echo "===== RASPBERRY INSTALLATION ====="
    echo "Automatic association was not completed."
    echo "Copy this script to the Raspberry/Radxa and run it with sudo:"
    echo "$RASPBERRY_SCRIPT"
    show_creator_result
}

resolve_sbc() {
    # Avahi needs a few seconds after startup before it answers: retry, but
    # cap every attempt (a missing host otherwise blocks for a long time).
    [ -x "$AVAHI_RESOLVER" ] || return 0
    _try=0
    while [ "$_try" -lt "${1:-1}" ]; do
        if command -v timeout >/dev/null 2>&1; then
            _ip="$(timeout 4 "$AVAHI_RESOLVER" -4 "$RASPBERRY_HOSTNAME" 2>/dev/null | awk 'NR == 1 {print $2}')"
        else
            _ip="$("$AVAHI_RESOLVER" -4 "$RASPBERRY_HOSTNAME" 2>/dev/null | awk 'NR == 1 {print $2}')"
        fi
        if [ -n "$_ip" ]; then echo "$_ip"; return 0; fi
        _try=$((_try + 1))
    done
    return 0
}

echo
echo "===== RASPBERRY mDNS DISCOVERY ====="

if [ ! -f "$RASPBERRY_SCRIPT" ]; then
    echo "WARNING: Raspberry installer not found: $RASPBERRY_SCRIPT"
    show_creator_result
    exit 0
fi

echo "Looking for $RASPBERRY_HOSTNAME (up to ~12s)..."
RASPBERRY_IP="$(resolve_sbc 3)"

if [ -n "$RASPBERRY_IP" ]; then
    echo "[OK] Raspberry already detected through mDNS."
    echo "Hostname: $RASPBERRY_HOSTNAME"
    echo "IP: $RASPBERRY_IP"
    SBC_DETECTED=1
else
    echo "No Raspberry responding as $RASPBERRY_HOSTNAME was detected."
    SBC_DETECTED=0
fi

if [ "$HAVE_TTY" != 1 ]; then
    echo "No interactive terminal available."
    if [ "$SBC_DETECTED" = 1 ]; then show_creator_result; else show_manual_instructions; fi
    exit 0
fi

# Always ask: answering "n" keeps whatever is already there, "y" (re)installs
# on the Raspberry over SSH.
if [ "$SBC_DETECTED" = 1 ]; then
    tty_ask "Raspberry already present. Install/refresh it again over SSH? [y/N]: " "n"
else
    tty_ask "Is a Raspberry/Radxa available for tunneled mode? [y/N]: " "n"
fi
case "$ANSWER" in
    y|Y|yes|YES|Yes) ;;
    *)
        echo "Raspberry association skipped."
        if [ "$SBC_DETECTED" = 1 ]; then show_creator_result; else show_manual_instructions; fi
        exit 0
        ;;
esac

tty_ask "Raspberry IP address: " ""
SSH_HOST="$ANSWER"
tty_ask "SSH port [22]: " "22"
SSH_PORT="$ANSWER"
tty_ask "SSH username [pi]: " "pi"
SSH_USER="$ANSWER"

if [ -z "$SSH_HOST" ]; then
    echo "ERROR: IP address is required."
    show_manual_instructions
    exit 0
fi
if ! echo "$SSH_PORT" | grep -Eq '^[0-9]+$' || [ "$SSH_PORT" -lt 1 ] || [ "$SSH_PORT" -gt 65535 ]; then
    echo "ERROR: Invalid SSH port."
    show_manual_instructions
    exit 0
fi
if ! command -v ssh >/dev/null 2>&1; then
    echo "ERROR: ssh client unavailable."
    show_manual_instructions
    exit 0
fi

# Ship the installer inside the ssh command itself (base64): a single SSH
# connection, so the password is asked once (plus sudo's own prompt).
B64="$("$PYTHON" -c 'import base64,sys;print(base64.b64encode(open(sys.argv[1],"rb").read()).decode())' "$RASPBERRY_SCRIPT")"
CREATOR_IP="$(ip -4 -o addr show scope global 2>/dev/null | awk 'NR == 1 {print $4}' | cut -d/ -f1)"
echo "$CREATOR_IP" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' || CREATOR_IP=""
REMOTE_CMD='D="$HOME/printer_data/config/sbc-mdns-enabler"; mkdir -p "$D" && echo '"$B64"' | base64 -d > "$D/sbc-mdns-install.sh" && echo "Installer copied to $D" && sudo /bin/sh "$D/sbc-mdns-install.sh" '"$CREATOR_IP"

echo "Connecting to $SSH_USER@$SSH_HOST:$SSH_PORT (password is not stored)"
tty_say ""
tty_say ">>> SSH: enter the Raspberry password (then sudo password if asked)"

if ssh -tt -p "$SSH_PORT" -l "$SSH_USER" "$SSH_HOST" "$REMOTE_CMD" < /dev/tty > /dev/tty 2>&1; then
    echo "[OK] Remote installation completed."
    COUNT=0
    while [ "$COUNT" -lt 8 ]; do
        RASPBERRY_IP="$(resolve_sbc)"
        [ -n "$RASPBERRY_IP" ] && break
        COUNT=$((COUNT + 1))
        sleep 2
    done
    show_creator_result
    echo
    echo "===== RASPBERRY ====="
    echo "Hostname: $RASPBERRY_HOSTNAME"
    if [ -n "$RASPBERRY_IP" ]; then
        echo "IP: $RASPBERRY_IP"
        echo "[OK] Both devices are visible through mDNS."
    else
        echo "WARNING: installed, but not visible through mDNS yet (retry in a minute:"
        echo "  avahi-resolve-host-name $RASPBERRY_HOSTNAME)"
    fi
else
    echo "ERROR: remote installation failed (ssh/sudo error)."
    show_manual_instructions
fi
exit 0
