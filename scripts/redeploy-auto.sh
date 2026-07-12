#!/usr/bin/env bash
#
# redeploy-auto.sh — launchd-driven auto-refresh. Keeps the free-team-signed
# OpenCircuit app alive with ZERO user action.
#
# It NO-OPs until the signature is within ~2 days of its 7-day expiry, then
# attempts a re-sign on each run until one succeeds (i.e. whenever your phone is
# next reachable on this Mac's Wi-Fi, unlocked). Never errors out, so launchd
# stays happy. Logs to ~/.config/oc-refresh/auto.log.
#
# Paired with a launchd agent that fires it a few times a day. Normal days = a
# silent instant no-op; only the final ~2 days of the window do real work.
#
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CFG="$HOME/.config/oc-refresh"
STAMP="$CFG/last-success"
LOG="$CFG/auto.log"
mkdir -p "$CFG"

now="$(date +%s)"
# Re-sign only when the last success was more than 5 days ago (signature lasts 7),
# leaving a ~2-day window of retries before expiry.
THRESHOLD=$((5 * 24 * 3600))

if [ -f "$STAMP" ]; then
  last="$(cat "$STAMP" 2>/dev/null || echo 0)"
  age=$(( now - last ))
  if [ "$age" -lt "$THRESHOLD" ]; then
    exit 0   # not due yet — silent no-op
  fi
fi

echo "$(date '+%Y-%m-%d %H:%M')  due — attempting auto re-sign..." >> "$LOG"
if "$SCRIPT_DIR/redeploy.sh" >> "$LOG" 2>&1; then
  echo "$(date '+%Y-%m-%d %H:%M')  ✅ SUCCESS" >> "$LOG"
else
  echo "$(date '+%Y-%m-%d %H:%M')  ⚠️  failed (phone unreachable/locked?) — will retry next run" >> "$LOG"
fi
exit 0
