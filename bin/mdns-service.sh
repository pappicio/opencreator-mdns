#!/bin/sh
PATH="/opt/bin:/opt/sbin:$PATH"; export PATH
BASE="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
PYTHON="/usr/data/python-hf/bin/python3"
[ -x "$PYTHON" ] || PYTHON="/usr/prog/Python-3.8.2/bin/python3"

if [ ! -x "$PYTHON" ]; then
    echo "ERROR: Python interpreter not found." >&2
    exit 1
fi

exec "$PYTHON" "$BASE/bin/mdns_service.py"
