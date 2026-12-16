#!/bin/sh
# Copied to the SBC and run there (as the normal user) by the Creator's install.sh:
#   sh sbc-bootstrap.sh [CREATOR_IP]
# 1. installs the OC plugin manager for SBC (oc-plugin) if missing
# 2. installs (or re-applies) the oc-tunneled-mdns plugin through oc-plugin
set -eu

PM_URL="${OC_PM_URL:-https://github.com/pappicio/oc-plugin-manager-for-SBC-.git}"
PM_DIR="$HOME/oc-plugin-manager-for-SBC"
PLUGIN_URL="${OC_MDNS_SBC_URL:-https://github.com/pappicio/oc-tunneled-mdns.git}"
PLUGIN_ID="oc-tunneled-mdns"

# the plugin must not offer to install on the Creator again: we come from there
OC_MDNS_NO_PEER=1
OC_MDNS_CREATOR_IP="${1:-}"
export OC_MDNS_NO_PEER OC_MDNS_CREATOR_IP
PATH="/usr/local/bin:$PATH"; export PATH

[ "$(id -u)" != 0 ] || { echo "ERROR: log in as the normal user (e.g. pi), not root"; exit 1; }

if ! command -v oc-plugin >/dev/null 2>&1; then
    echo ">>> oc-plugin not found: installing OC plugin manager for SBC"
    command -v git >/dev/null 2>&1 || { echo ">>> installing git"; sudo apt-get update; sudo apt-get install -y git; }
    if [ -d "$PM_DIR/.git" ]; then
        git -C "$PM_DIR" pull --ff-only
    else
        rm -rf "$PM_DIR"
        git clone "$PM_URL" "$PM_DIR"
    fi
    sh "$PM_DIR/install.sh"
    command -v oc-plugin >/dev/null 2>&1 || { echo "ERROR: oc-plugin install failed"; exit 1; }
fi

PDIR="${OC_PLUGINS_DIR:-$HOME/printer_data/plugins}/$PLUGIN_ID"
if [ -d "$PDIR" ]; then
    echo ">>> $PLUGIN_ID already installed: updating and re-applying"
    before="$(git -C "$PDIR" rev-parse HEAD 2>/dev/null || true)"
    oc-plugin update "$PLUGIN_ID" || true
    # a real update already ran update.sh; otherwise re-apply by hand
    [ "$before" != "$(git -C "$PDIR" rev-parse HEAD 2>/dev/null || true)" ] || sh "$PDIR/install.sh"
else
    echo ">>> installing $PLUGIN_ID"
    oc-plugin install "$PLUGIN_URL"
fi
echo ">>> SBC done"
