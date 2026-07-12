#!/usr/bin/env bash
#
# redeploy.sh — one-command weekly refresh of the OpenCircuit fork onto the iPhone.
#
# WHY: the app is signed with a FREE Apple personal team, whose provisioning
# profile expires after 7 days. When the app stops launching, run this. It
# re-signs and reinstalls — your data is preserved (it's an update, not a wipe).
#
# PHONE MUST BE REACHABLE, either:
#   - plugged in via USB (unlocked + "Trust This Computer"), or
#   - on the SAME Wi-Fi as this Mac, unlocked, with "Connect via network"
#     enabled once in Xcode ▸ Window ▸ Devices and Simulators ▸ (your iPhone).
#
# Uses DEVELOPER_DIR so it works even if `xcode-select` still points at the
# Command Line Tools (no sudo needed).
#
# Usage:  ~/dev/OpenRingConn/scripts/redeploy.sh
# Tip:    add to ~/.zshrc →  alias oc-refresh='~/dev/OpenRingConn/scripts/redeploy.sh'
#
set -euo pipefail

# Resolve the repo root from this script's location (portable, no hardcoded $HOME).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/.." && pwd)"
IOS="$REPO/ios"
SCHEME="OpenCircuit"
DERIVED="$IOS/build"

# --- locate Xcode (prefer a full Xcode.app over the CLT) ---
if [ -d "/Applications/Xcode.app/Contents/Developer" ]; then
  export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
fi
if ! xcrun --find xcodebuild >/dev/null 2>&1; then
  echo "❌ Full Xcode not found. Install Xcode.app (not just Command Line Tools)."; exit 1
fi

# --- locate xcodegen (Homebrew, Intel or Apple-silicon path) ---
XCODEGEN="$(command -v xcodegen || echo /opt/homebrew/bin/xcodegen)"
[ -x "$XCODEGEN" ] || XCODEGEN="/usr/local/bin/xcodegen"
if [ ! -x "$XCODEGEN" ]; then
  echo "❌ xcodegen not found. Install with:  brew install xcodegen"; exit 1
fi

echo "==> Regenerating the Xcode project..."
cd "$IOS"
"$XCODEGEN" generate >/dev/null

echo "==> Looking for a reachable iPhone..."
DEVJSON="$(mktemp)"
xcrun devicectl list devices --json-output "$DEVJSON" >/dev/null 2>&1 || true
UDID="$(/usr/bin/python3 - "$DEVJSON" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    print(""); sys.exit(0)
devs = d.get("result", {}).get("devices", [])
def is_iphone(x):
    hp = x.get("hardwareProperties", {})
    nm = (x.get("deviceProperties", {}) or {}).get("name", "") or ""
    return hp.get("platform") == "iOS" or hp.get("deviceType") == "iPhone" or "iPhone" in nm
def connected(x):
    return (x.get("connectionProperties", {}) or {}).get("tunnelState") in ("connected", "available")
ip = [x for x in devs if is_iphone(x)]
ip.sort(key=connected, reverse=True)          # prefer a device we can reach now
print(ip[0]["identifier"] if ip else "")
PY
)"
rm -f "$DEVJSON"

if [ -z "$UDID" ]; then
  echo "❌ No iPhone found."
  echo "   Plug it in via USB (unlock + Trust), or put it on this Mac's Wi-Fi,"
  echo "   unlock it, and make sure 'Connect via network' is enabled for it in"
  echo "   Xcode ▸ Window ▸ Devices and Simulators. Then re-run."
  exit 1
fi
echo "    device id: $UDID"

echo "==> Building + re-signing (free team, auto-refreshes the profile)..."
xcodebuild \
  -project "$IOS/OpenCircuit.xcodeproj" \
  -scheme "$SCHEME" \
  -configuration Debug \
  -destination "id=$UDID" \
  -derivedDataPath "$DERIVED" \
  -allowProvisioningUpdates \
  build >/dev/null

APP="$DERIVED/Build/Products/Debug-iphoneos/$SCHEME.app"
if [ ! -d "$APP" ]; then
  echo "❌ Build succeeded but no .app at: $APP"; exit 1
fi

echo "==> Installing to the iPhone..."
xcrun devicectl device install app --device "$UDID" "$APP" >/dev/null

# Stamp the successful re-sign so the auto-refresh agent knows the 7-day clock reset.
mkdir -p "$HOME/.config/oc-refresh"
date +%s > "$HOME/.config/oc-refresh/last-success"

echo ""
echo "✅ OpenCircuit re-signed for another ~7 days — your data was preserved."
echo "   Open the app once so it re-syncs the ring. If HRV/sleep go stale >3 days,"
echo "   the dashboard freshness alarm will remind you to run this again."
