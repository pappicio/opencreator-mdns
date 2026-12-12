#!/bin/sh
# Loader: runs the compiled supervisor (src/mdns_service.c -> bin/opencreator-mdns).
PATH="/opt/bin:/opt/sbin:$PATH"; export PATH
BASE="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
BIN="$BASE/bin/opencreator-mdns"

# scp/unzip may drop the executable bit
[ -f "$BIN" ] && [ ! -x "$BIN" ] && chmod 755 "$BIN" 2>/dev/null

if [ ! -x "$BIN" ]; then
    echo "ERROR: $BIN not found. Build it first (make) and copy it into bin/." >&2
    exit 1
fi

exec "$BIN" "$@"
