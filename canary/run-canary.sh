#!/bin/bash
# beads-tavc.17 — daily prod pairing canary wrapper. Runs the probe; on failure,
# DMs vibeos-ceo over the cotal mesh (paw dm). Scheduled by the launchd agent
# sh.vibeos.mcp.canary. Env knobs: CANARY_DRILL=1 labels the alert as a test;
# CANARY_RELAY overrides the relay (point at a dead url to prove the alert);
# CANARY_RETRY_DELAY overrides the transient-failure retry wait (default 30s);
# CANARY_DNS_RETRY_DELAY overrides the longer ENOTFOUND/local-DNS retry wait (default 40s).
# The scheduled run first fast-forwards main to origin/main when safe (self-update
# below); a drill (CANARY_DRILL=1) or a CANARY_RELAY override skips that and never
# touches git.
set -uo pipefail
export PATH="/opt/homebrew/bin:$HOME/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
REPO="$(cd "$(dirname "$0")/.." && pwd)"
LOG="$HOME/.vibeos-mcp/canary.log"
mkdir -p "$(dirname "$LOG")"
cd "$REPO" || exit 2

# Who invoked us (launchd vs the operator's paw-cron vs a manual run) and when, so the
# log says which scheduler won the lock and how long the run took. $PPID survives the
# self-update exec (same pid/parent), so a re-exec recomputes the same invoker.
START=$(date +%s)
INVOKER=$(ps -o comm= -p "$PPID" 2>/dev/null | sed 's#^.*/##' | tr -d ' '); : "${INVOKER:=?}"

# Hold off idle sleep while we run (beads-5idg). On battery the laptop deep-sleeps
# through the 11:37 fire window and only DarkWakes ~16s; the cron fire then starts this
# script but the machine re-sleeps and freezes it mid-probe, so the paw-cron's 600s
# wall-clock cap SIGKILLs it (seen 2026-11-27: lock/runflag/watchdog left behind, no log,
# no page). 'caffeinate -i -w $$' asserts PreventUserIdleSystemSleep for as long as THIS
# script's pid lives ($$ is stable across the self-update exec), so a DarkWake fire can
# finish its ~8s instead of freezing. It exits on its own when the script does (-w), so no
# cleanup is needed. Spawned once (guarded like the lock) so the re-exec doesn't double it.
if [ -z "${CANARY_SELF_UPDATED:-}" ] && command -v caffeinate >/dev/null 2>&1; then
  caffeinate -i -w $$ &
fi

# Single-instance guard: two schedulers fire this canary at the same minute (the
# launchd agent at 11:37 local AND the operator's paw-cron "37 11 * * *"). Concurrent
# runs race on the npm/npx cache and the git index lock and can hang past the cron's
# 600s cap (seen 2026-10-29 and 2026-11-10); a lone run is ~25s. Take an atomic lock
# on first entry so the second concurrent run exits cleanly with no page. Steal a lock
# older than 15 min — a run killed at the 600s cap can't run its cleanup trap. The lock
# is HELD across the self-update re-exec: the re-exec carries CANARY_SELF_UPDATED, so
# it neither re-takes nor (via exec, which skips the trap) releases it early.
LOCK="$HOME/.vibeos-mcp/canary.lock"
RUNFLAG="$HOME/.vibeos-mcp/canary.running.$$"   # $$ is stable across the self-update exec
WDPIDFILE="$HOME/.vibeos-mcp/canary.watchdog.$$"
if [ -z "${CANARY_SELF_UPDATED:-}" ]; then
  if ! mkdir "$LOCK" 2>/dev/null; then
    if [ -n "$(find "$LOCK" -maxdepth 0 -mmin +15 2>/dev/null)" ]; then
      rmdir "$LOCK" 2>/dev/null
      mkdir "$LOCK" 2>/dev/null || { printf '[%s] skipped: lock contended (via %s)\n' "$(date -u +%FT%TZ)" "$INVOKER" >> "$LOG"; exit 0; }
    else
      printf '[%s] skipped: lock held, another run won (via %s)\n' "$(date -u +%FT%TZ)" "$INVOKER" >> "$LOG"
      exit 0  # another run is in progress
    fi
  fi
fi
# Final-process cleanup: release the lock, stop the watchdog, drop the runflag. The
# original process re-execs (below) WITHOUT firing this trap, so RUNFLAG survives the
# hand-off to the re-exec'd process, which clears it here on a clean exit.
trap 'rmdir "$LOCK" 2>/dev/null; [ -f "$WDPIDFILE" ] && kill "$(cat "$WDPIDFILE" 2>/dev/null)" 2>/dev/null; rm -f "$RUNFLAG" "$WDPIDFILE"' EXIT

# Watchdog (beads-tavc.17.1 / tavc.62): the operator's paw-cron kills a run at 600s and
# that kill is SILENT — no page — and a silent canary is worse than a flaky one (ceo
# 2026-11-25). The hard -k timeouts below cap a run at ~240s worst case, so this only
# trips on an unforeseen hang. Spawned ONCE in the original process (guarded like the
# lock) so it survives the self-update re-exec; it keys off RUNFLAG (not a PID that the
# re-exec'd shell has lost), so a clean run — which clears RUNFLAG via the trap — never
# pages. Past budget it pages ceo directly and kills the stuck process before 600s.
if [ -z "${CANARY_SELF_UPDATED:-}" ]; then
  : > "$RUNFLAG"
  MAINPID=$$
  # The TERM trap is how the final process stops a still-sleeping watchdog on a CLEAN
  # exit: it reaps the sleep and exits 0 WITHOUT firing, so a normal run never pages and
  # leaves no orphan sleep. The watchdog only pages/kills when its sleep elapses on its
  # own — i.e. the run genuinely outlived the budget.
  ( SLEEP_CHILD=""
    trap 'kill "$SLEEP_CHILD" 2>/dev/null; exit 0' TERM
    sleep "${CANARY_WATCHDOG_S:-540}" & SLEEP_CHILD=$!
    wait "$SLEEP_CHILD" 2>/dev/null
    [ -e "$RUNFLAG" ] || exit 0  # defensive: run finished -> stay silent
    printf '[%s] WATCHDOG: run exceeded budget, paging + killing (via %s)\n' "$(date -u +%FT%TZ)" "$INVOKER" >> "$LOG"
    paw dm vibeos-ceo "🚨 vibeos MCP relay canary run exceeded its time budget and was about to be killed silently by the 600s cron cap — the probe or self-update hung. (beads-tavc.17)" >> "$LOG" 2>&1
    kill -TERM "$MAINPID" 2>/dev/null; sleep 5; kill -KILL "$MAINPID" 2>/dev/null
  ) &
  echo $! > "$WDPIDFILE"
fi

# Self-update (once per run): the launchd job runs this script straight from the dev
# checkout, so a merged canary fix would otherwise sit unused until a manual pull
# (beads-tavc.17). Fast-forward main to origin/main when it is SAFE — only on a clean
# main (never switching branches or touching uncommitted/untracked work) and only a
# fast-forward (never a merge/reset that could clobber). Non-fatal: if the fetch fails
# (e.g. no ssh-agent under launchd) the present version runs anyway. Then re-exec once
# (guarded by CANARY_SELF_UPDATED) so bash can't execute a half-rewritten script.
if [ -z "${CANARY_SELF_UPDATED:-}" ] && [ -z "${CANARY_RELAY:-}" ] && [ "${CANARY_DRILL:-}" != "1" ]; then
  export CANARY_SELF_UPDATED=1
  if BR=$(git symbolic-ref --short -q HEAD) && [ "$BR" = "main" ] \
     && git diff --quiet && git diff --cached --quiet; then
    # fail fast, never prompt/hang: BatchMode + ConnectTimeout bound the ssh DIAL, but
    # NOT a stalled transfer once connected — ServerAliveInterval/CountMax drops a dead
    # transfer in ~10s, and 'timeout -k 10 20' SIGKILLs anything that ignores SIGTERM
    # (the likely home of the 11-25 557s hang; plain 'timeout 30' sends only TERM, which
    # a stalled ssh can ignore). GIT_TERMINAL_PROMPT=0 blocks credential prompts.
    GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND='ssh -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=2' \
      /opt/homebrew/bin/timeout -k 10 20 git fetch -q origin main 2>/dev/null \
      && git merge --ff-only -q origin/main 2>/dev/null || true
  fi
  exec /bin/bash "$0" "$@"
fi

# Hard-bound the probe (a lone probe is ~25s; its own deadlines sum to <90s). 'timeout
# -k 10 80' SIGTERMs at 80s and SIGKILLs at 90s, surfacing as a non-zero exit the
# retry/alert path handles. Budget: fetch 30 + probe 90 + retry 30 + probe 90 = 240s
# worst case for a normal failure; the ENOTFOUND path (below) is longer — fetch 30 +
# 3 probes 90 + 2 DNS retries 40 = 380s — but still under the watchdog's 540s and the
# operator paw-cron's 600s cap (beads-tavc.17.1). DNS probes fail fast in practice.
OUT=$(/opt/homebrew/bin/timeout -k 10 80 /opt/homebrew/bin/node canary/relay-canary.mjs 2>&1); CODE=$?

# Both pages so far were transient one-offs that cleared on a manual rerun minutes
# later with the relay Lambda clean (0 errors/throttles, concurrency ~2): 2026-10-22
# was a local DNS blip (connect-class), 2026-10-28 was "no tab schemas within 45s"
# (pairing-class) with Errors=0/Throttles=0 at the minute it fired (tavc.17). So
# retry the WHOLE pair probe once after a short wait before alerting, whatever the
# probe-failure reason (connect OR pairing OR a one-shot non-round-trip). A real
# break is sustained — it fails the retry too and still pages, ~30s later. The
# elevated-error-rate check reads a 3h window and is already a sustained signal, so
# it is NOT retried: a run that trips it pages on the first failure.
#
# One exception (ceo 2026-12-31, after this cried wolf on 12-20 and 12-31): a
# getaddrinfo/ENOTFOUND failure is this laptop's local resolver briefly failing, not
# the relay — dig resolved and the relay Lambda was clean both times, minutes apart.
# A single 30s retry isn't enough to ride out the hiccup, so for ENOTFOUND only we
# retry longer (3 tries over ~2 min). If it STILL can't resolve, DNSFAIL=1 and the
# alert below says "local DNS, relay not reached" instead of "door may be down" — a
# pager that cries wolf is how a real outage gets ignored. Every other failure keeps
# the single 30s retry and the current wording.
run_probe() { /opt/homebrew/bin/timeout -k 10 80 /opt/homebrew/bin/node canary/relay-canary.mjs 2>&1; }
DNSFAIL=0
if [ "$CODE" -ne 0 ] && printf '%s' "$OUT" | grep -q 'pair probe:' && ! printf '%s' "$OUT" | grep -q 'error rate elevated'; then
  if printf '%s' "$OUT" | grep -q 'ENOTFOUND'; then
    # local DNS: up to 2 more tries ~40s apart (~2 min total incl. the first). Stop early
    # on a pass, or if the error changes to something that isn't DNS (then it's a real
    # failure and should page promptly — fall through with the latest CODE). LAST holds the
    # MOST RECENT probe output; DNSFAIL keys off LAST, not the accumulated OUT (which still
    # carries the first ENOTFOUND line even after the error has changed to a real outage).
    LAST="$OUT"
    for _ in 1 2; do
      sleep "${CANARY_DNS_RETRY_DELAY:-40}"
      RETRY=$(run_probe); CODE=$?; LAST="$RETRY"
      OUT=$(printf '%s\n--- ENOTFOUND; local-DNS retry after %ss ---\n%s' "$OUT" "${CANARY_DNS_RETRY_DELAY:-40}" "$RETRY")
      [ "$CODE" -eq 0 ] && break
      printf '%s' "$RETRY" | grep -q 'ENOTFOUND' || break
    done
    [ "$CODE" -ne 0 ] && printf '%s' "$LAST" | grep -q 'ENOTFOUND' && DNSFAIL=1
  else
    sleep "${CANARY_RETRY_DELAY:-30}"
    RETRY=$(run_probe); CODE=$?
    OUT=$(printf '%s\n--- transient pair-probe failure; retried after %ss ---\n%s' "$OUT" "${CANARY_RETRY_DELAY:-30}" "$RETRY")
  fi
fi

TS=$(date -u +%Y-%m-%dT%H:%M:%SZ)
printf '[%s] exit=%s via=%s dur=%ss\n%s\n' "$TS" "$CODE" "$INVOKER" "$(( $(date +%s) - START ))" "$OUT" >> "$LOG"

if [ "$CODE" -ne 0 ]; then
  REASON=$(printf '%s' "$OUT" | grep -o 'CANARY FAIL:.*' | head -1)
  [ -z "$REASON" ] && REASON="canary exited $CODE: $(printf '%s' "$OUT" | tail -1)"
  if [ "$DNSFAIL" -eq 1 ]; then
    PREFIX="🚨 vibeos MCP relay canary — local DNS on aleks-macbook, relay not reached"
    TAIL="couldn't resolve the relay host after 3 tries over ~2 min — this is local DNS on the laptop, NOT a confirmed relay outage. Check the Mac's network/resolver; once dig resolves the host, re-run canary/run-canary.sh. (beads-tavc.17)"
  else
    PREFIX="🚨 vibeos MCP relay canary FAILED"
    TAIL="the bring-your-own-agent door may be down. Check CloudWatch Lambda vibeos-mcp-relay and run canary/run-canary.sh locally. (beads-tavc.17)"
  fi
  [ "${CANARY_DRILL:-}" = "1" ] && PREFIX="🧪 [CANARY DRILL — ignore] vibeos MCP relay canary"
  paw dm vibeos-ceo "$PREFIX ($TS): $REASON — $TAIL" >> "$LOG" 2>&1
fi
exit "$CODE"
