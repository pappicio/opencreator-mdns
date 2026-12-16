#!/bin/sh
set -eu

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
OPKG="${OPKG:-/opt/bin/opkg}"

BIN="$SCRIPT_DIR/bin/opencreator-mdns"
PATH="/opt/bin:/opt/sbin:$PATH"
export PATH

AVAHI_CONFIG="$SCRIPT_DIR/config/avahi-daemon.conf"
HOSTNAME="opencreatorsoc"

# Creator 5 only (also in tunneled mode, where oc-plugin reports mode "sbc": no "modes" in the manifest)
[ -d /usr/data/opencreator ] ||
    { echo "ERROR: opencreator-mdns is for the Creator 5; on the SBC install oc-tunneled-mdns"; exit 1; }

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
    files="$("$OPKG" files "$package" 2>/dev/null |
        sed -n 's/^\(\/.*\)$/\1/p')"

    [ -n "$files" ] || return 1

    printf '%s\n' "$files" | while IFS= read -r file; do
        [ -e "$file" ] || [ -L "$file" ] || {
            echo "Missing file from $package: $file"
            exit 1
        }
    done
}

dependencies_missing() {
    _status="$("$OPKG" status "$1" 2>/dev/null)" || _status=""
    [ -n "$_status" ] || {
        echo "CHECK_ERROR:opkg status failed for $1"
        return 0
    }
    printf '%s\n' "$_status" | OPKG="$OPKG" awk '
        BEGIN {
            cmd = ENVIRON["OPKG"] " list-installed 2>/dev/null"
            while ((cmd | getline l) > 0) { split(l, p, " "); have[p[1]] = 1 }
            close(cmd)
        }
        /^Depends:/ {
            sub(/^Depends:[ \t]*/, "")
            ng = split($0, g, ",")
            for (i = 1; i <= ng; i++) {
                na = split(g[i], alt, "|"); ok = 0; names = ""
                for (j = 1; j <= na; j++) {
                    t = alt[j]; sub(/^[ \t]+/, "", t)
                    if (match(t, /^[A-Za-z0-9+_.-]+/)) {
                        nm = substr(t, RSTART, RLENGTH)
                        names = (names == "" ? nm : names "|" nm)
                        if (nm in have) ok = 1
                    }
                }
                if (names != "" && !ok) print names
            }
            exit
        }'
}

MISSING=""
DAMAGED=""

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

if [ ! -f "$BIN" ]; then
    echo "ERROR: compiled supervisor not found: $BIN"
    echo "Build it with 'make' (see README) and copy it into bin/ before installing."
    exit 1
fi
chmod 755 "$BIN"

echo "Starting Avahi once to verify it works..."
"$BIN" --once ||
    echo "WARNING: Avahi did not start now; see /tmp/opencreator-mdns.log"

echo "OpenCreator mDNS installation checks completed."
echo "mDNS hostname: ${HOSTNAME}.local"
echo "The service starts automatically through the OpenCreator plugin manager."


# ------------------------------------------------------------------
# SBC (Raspberry / Radxa / Orange Pi, tunneled mode) over SSH:
# installs oc-plugin (OC plugin manager for SBC) if missing, then the
# oc-tunneled-mdns plugin through it. Skipped with OC_MDNS_NO_PEER=1
# (set when this install is started from the SBC, and by update.sh).
# ------------------------------------------------------------------

BOOTSTRAP="$SCRIPT_DIR/sbc-remote/sbc-bootstrap.sh"
SBC_HOSTNAME="opencreatorsbc.local"
CREATOR_HOSTNAME="opencreatorsoc.local"
AVAHI_RESOLVER="/opt/bin/avahi-resolve-host-name"
SBC_DEFAULT_USER="${OC_MDNS_SBC_USER:-pi}"

# Sync SBC hostname into api-server.json on exit.
trap '"$BIN" --sync || true' EXIT

if ( : < /dev/tty ) 2>/dev/null; then HAVE_TTY=1; else HAVE_TTY=0; fi

# oc-plugin captures stdout and prints it at the end: what the user must see now goes to the tty
say() { if [ "$HAVE_TTY" = 1 ]; then printf '%s\n' "$*" > /dev/tty; fi; printf '%s\n' "$*"; }
ask() {
    printf '%s' "$1" > /dev/tty
    ANSWER=""
    read -r ANSWER < /dev/tty || ANSWER=""
    [ -n "$ANSWER" ] || ANSWER="${2:-}"
}

resolve_sbc() {   # $1 = timeout seconds
    [ -x "$AVAHI_RESOLVER" ] || return 0
    if command -v timeout >/dev/null 2>&1; then
        timeout "$1" "$AVAHI_RESOLVER" -4 "$SBC_HOSTNAME" 2>/dev/null | awk 'NR == 1 {print $2}'
    else
        "$AVAHI_RESOLVER" -4 "$SBC_HOSTNAME" 2>/dev/null | awk 'NR == 1 {print $2}'
    fi
}

show_creator_result() {
    echo
    echo "===== CREATOR 5 ====="
    echo "Hostname: $CREATOR_HOSTNAME"
    echo "IP addresses:"
    ip -4 -o addr show scope global 2>/dev/null | awk '{print "  " $2 ": " $4}'
}

show_manual_instructions() {
    echo
    echo "===== SBC INSTALLATION (manual) ====="
    echo "On the SBC, as your normal user:"
    echo "  1. OC plugin manager for SBC (if 'oc-plugin' is missing):"
    echo "     git clone https://github.com/pappicio/oc-plugin-manager-for-SBC-.git ~/oc-plugin-manager-for-SBC"
    echo "     sh ~/oc-plugin-manager-for-SBC/install.sh"
    echo "  2. oc-plugin install https://github.com/pappicio/oc-tunneled-mdns.git"
    show_creator_result
}

if [ "${OC_MDNS_NO_PEER:-}" = 1 ]; then
    show_creator_result
    exit 0
fi

echo
echo "===== SBC (tunneled mode) ====="
trap 'stty echo < /dev/tty 2>/dev/null || true; echo; show_manual_instructions; exit 0' INT

if [ ! -f "$BOOTSTRAP" ]; then
    echo "WARNING: SBC bootstrap not found: $BOOTSTRAP"
    show_manual_instructions
    exit 0
fi

if [ "$HAVE_TTY" != 1 ]; then
    echo "No interactive terminal available."
    show_manual_instructions
    exit 0
fi

say "Looking for $SBC_HOSTNAME (up to 5s)..."
SBC_IP="$(resolve_sbc 5)"
if [ -n "$SBC_IP" ]; then
    say "[OK] SBC already answering: $SBC_HOSTNAME ($SBC_IP), nothing to install there."
    show_creator_result
    exit 0
fi
say "No SBC answering as $SBC_HOSTNAME."
ask "Is a Raspberry/Radxa/Orange/Linux SBC available for tunneled mode? [y/N]: " "n"
case "$ANSWER" in
    y|Y|yes|YES|Yes) ;;
    *) say "SBC part skipped."; show_creator_result; exit 0 ;;
esac

ask "SBC IP address: " ""
SSH_HOST="$ANSWER"
[ -n "$SSH_HOST" ] || { say "ERROR: IP address is required."; show_manual_instructions; exit 0; }
ask "SSH port [22]: " "22"
SSH_PORT="$ANSWER"
ask "SSH username [$SBC_DEFAULT_USER]: " "$SBC_DEFAULT_USER"
SSH_USER="$ANSWER"

if ! echo "$SSH_PORT" | grep -Eq '^[0-9]+$' || [ "$SSH_PORT" -lt 1 ] || [ "$SSH_PORT" -gt 65535 ]; then
    say "ERROR: invalid SSH port."; show_manual_instructions; exit 0
fi
command -v ssh >/dev/null 2>&1 || { say "ERROR: SSH client unavailable."; show_manual_instructions; exit 0; }

# Creator address as seen from the SBC (used only if config.json must be created there)
CREATOR_IP="$(ip -4 route get "$SSH_HOST" 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n 1)"

# Copy the bootstrap via stdin (dropbear can't take a huge command line), then run it with a tty
REMOTE_DIR='.cache/opencreator-mdns'
COPY_CMD="mkdir -p $REMOTE_DIR && cat > $REMOTE_DIR/sbc-bootstrap.sh"
RUN_CMD="sh $REMOTE_DIR/sbc-bootstrap.sh $CREATOR_IP"

say "Connecting to $SSH_USER@$SSH_HOST:$SSH_PORT (password is not stored)"
say ">>> SSH: enter the SBC password (twice: copy + run), then sudo password if asked"

if ssh -p "$SSH_PORT" -l "$SSH_USER" "$SSH_HOST" "$COPY_CMD" < "$BOOTSTRAP" &&
   ssh -tt -p "$SSH_PORT" -l "$SSH_USER" "$SSH_HOST" "$RUN_CMD" < /dev/tty > /dev/tty 2>&1; then
    say "[OK] SBC installation completed."
    say "Waiting for $SBC_HOSTNAME..."
    _n=0; SBC_IP=""
    while [ "$_n" -lt 8 ] && [ -z "$SBC_IP" ]; do
        SBC_IP="$(resolve_sbc 4)"; [ -n "$SBC_IP" ] || sleep 2; _n=$((_n + 1))
    done
    if [ -n "$SBC_IP" ]; then
        say "[OK] SBC visible through mDNS: $SBC_HOSTNAME ($SBC_IP)"
    else
        say "WARNING: SBC not yet visible through mDNS. Retry later: avahi-resolve-host-name -4 $SBC_HOSTNAME"
    fi
    show_creator_result
else
    say "ERROR: SBC installation failed (SSH, sudo or oc-plugin error)."
    show_manual_instructions
fi

exit 0
