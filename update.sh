#!/bin/sh
# Re-run the checks after an update; no questions about the SBC.
set -eu
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
OC_MDNS_NO_PEER=1 exec sh "$SCRIPT_DIR/install.sh"
