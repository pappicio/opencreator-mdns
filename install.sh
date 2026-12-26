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


# Sync SBC hostname into api-server.json on exit.
trap '"$BIN" --sync || true' EXIT

# Other side (SoC / SBC), mDNS, API Server and Mode Monitor: asks, and installs only what is missing. Never fatal.
sh "$SCRIPT_DIR/scripts/oc-peer.sh" soc "${1:-}" || true

echo
echo "===== CREATOR 5 ====="
echo "Hostname: ${HOSTNAME}.local"
echo "IP addresses:"
ip -4 -o addr show scope global 2>/dev/null | awk '{print "  " $2 ": " $4}'
exit 0
