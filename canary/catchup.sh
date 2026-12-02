#!/bin/bash
# beads-5idg catch-up: heal a MISSED daily canary run. The 19:37Z paw-cron gets skipped
# when the laptop only DarkWakes ~2s on battery (seen 2026-11-29: DarkWake 11:37:04 for 2s,
# back to sleep 11:37:06, no log entry) — too brief to launch run-canary.sh before the
# machine re-sleeps. caffeinate (beads-5idg, PR #9) only holds sleep off ONCE the script is
# running, so it cannot save a run that never starts. A paw-cron keeper runs this every few
# hours with --run (silent unless it prints); it does real work ONLY when the last green
# pass is over 24h old, so a genuine gap — a brief-DarkWake miss, a closed-lid weekend, the
# 10-19 launch-day hole this bead was filed for — is healed on the next wake the machine
# actually stays up for (a full wake gives minutes, not 2s). It no-ops during a healthy
# stretch, so firing it often is harmless.
set -uo pipefail
export PATH="/opt/homebrew/bin:$HOME/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
LOG="$HOME/.vibeos-mcp/canary.log"
REPO="$(cd "$(dirname "$0")/.." && pwd)"

last=$(grep -E '^\[[^]]+\] exit=0 ' "$LOG" 2>/dev/null | tail -1 | sed -E 's/^\[([^]]+)\].*/\1/')
if [ -z "$last" ]; then
  reason="no prior green pass logged"
else
  # BSD date parse; on failure last_s=0 so age is huge -> we catch up (fail toward running,
  # never toward silence).
  last_s=$(date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$last" +%s 2>/dev/null || echo 0)
  age=$(( $(date -u +%s) - last_s ))
  [ "$age" -lt 86400 ] && exit 0   # a green pass within 24h -> nothing to heal, stay silent
  reason="last green pass $(( age / 3600 ))h ago (>24h)"
fi

# A real gap. Print one line (the keeper forwards it, so the agent learns a catch-up fired
# and can verify + close the bead) and hand off to the canary, which has its own lock,
# self-update, timeouts and watchdog.
printf 'canary catch-up (beads-5idg): %s — running run-canary.sh now\n' "$reason"
printf '[%s] CATCHUP: %s, healing a missed run\n' "$(date -u +%FT%TZ)" "$reason" >> "$LOG"
exec /bin/bash "$REPO/canary/run-canary.sh"
