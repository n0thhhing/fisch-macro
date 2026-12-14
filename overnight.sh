#!/bin/zsh
# Overnight daemon: keeps the macro fishing, records it in 30-minute clips, analyses each finished clip from the
# --verbose log, keeps short evidence clips only around incidents, deletes everything else, and raises logs/alert.
# If nobody answers an alert within DEADMAN seconds it does the safe default itself (restart / rejoin).
#   ./overnight.sh            # run in a terminal app that has the macro's permissions (it starts the macro)
cd "${0:A:h}" || exit 1
mkdir -p logs recordings/live evidence
LOG=logs/overnight.log; ALERT=logs/alert
INTERVAL=${INTERVAL:-1800}; DEADMAN=${DEADMAN:-900}; UNTIL=${WATCH_UNTIL:-0930}
say() { echo "$(date '+%F %T') $*" >> "$LOG"; }
alert() { echo "$(date +%H:%M) $*" >> "$ALERT"; say "ALERT: $*"; }
free_gb() { df -g / | awk 'NR==2{print $4}'; }

start_macro() {   # $1 = why. Recording on unless the disk is short (logs/norecord).
  pkill -x Fisch; pkill -f 'sleep 31536000'; sleep 2
  if [ -e logs/norecord ]; then rec=""; else rec="recordings/live"; fi
  ( sleep 3; echo; exec sleep 31536000 ) | FISCH_RECORD=$rec FISCH_CLIP_MINUTES=30 FISCH_ALLOW_RECORD=1 ./Start.command --verbose >/dev/null 2>&1 &
  disown; say "macro started ($1; recording=${rec:-off})"
}
rejoin() {
  pkill -x Fisch; pkill -f 'sleep 31536000'; sleep 2; say "rejoining (./Fisch --reconnect)"
  timeout 600 ./Fisch --reconnect 2>&1 | tail -3 | while read -r l; do say "  reconnect: $l"; done
  sleep 20; start_macro "after rejoin"
}

health() {   # report-only: the existing watchdog logic decides, never acts
  out=$(DRY=1 ./watchdog.sh once 2>&1); say "health: $(echo "$out" | tail -1)"
  if echo "$out" | grep -q "DRY: would"; then alert "HEALTH: $(echo "$out" | grep -E 'NOT running|no fishing|gave up' | head -2 | tr '\n' ' ')| $(echo "$out" | grep 'DRY' | head -1)"; fi
}

harvest() {   # every finished clip (all but the newest) is analysed, then deleted; evidence is kept only for incidents
  local clips; clips=(${(f)"$(ls -1 recordings/live/clip-*.fclip 2>/dev/null | sort)"})
  [ ${#clips} -le 1 ] && return
  for c in ${clips[1,-2]}; do
    local ev="evidence/$(basename "$c" .fclip)"
    python3 tools/analyze.py "$c" --evidence "$ev" > "$LOG.tmp" 2>&1; rc=$?
    case $rc in
      0) say "clean window $(basename "$c"): $(sed -n 2,3p "$LOG.tmp" | tr '\n' ' ')"; rm -f "$c" ;;
      3) alert "TUNE: incidents in $(basename "$c"), report $ev/report.md"; rm -f "$c" ;;
      *) alert "ANALYSIS ERROR (rc=$rc) on $(basename "$c"): $(tail -2 "$LOG.tmp" | tr '\n' ' ') (clip kept)" ;;
    esac
  done
  # keep at most 6 evidence folders (oldest go first)
  ls -1dt evidence/clip-* 2>/dev/null | tail -n +7 | xargs rm -rf 2>/dev/null
}

deadman() {   # an alert nobody handled: do the safe default for health problems, leave tuning evidence for later
  [ -s "$ALERT" ] || return
  age=$(( $(date +%s) - $(stat -f %m "$ALERT") ))
  [ $age -lt $DEADMAN ] && return
  say "alert unanswered for ${age}s; deadman acting"
  if grep -q "HEALTH" "$ALERT"; then
    if pgrep -x RobloxPlayer >/dev/null; then start_macro "deadman"; else rejoin; fi
  fi
  cat "$ALERT" >> logs/alert.unhandled; rm -f "$ALERT"
}

guard_disk() {
  if [ "$(free_gb)" -lt 60 ] && [ ! -e logs/norecord ]; then touch logs/norecord; rm -f recordings/live/*.fclip; alert "DISK: under 60 GB free, recording switched off"; start_macro "disk low"; fi
}

say "overnight daemon started (every ${INTERVAL}s until $UNTIL)"
start_macro "begin recording"
deadline=$(date -j -f "%H%M" "$UNTIL" +%s); [ "$deadline" -le "$(date +%s)" ] && deadline=$((deadline + 86400))
sleep 120   # let the first reels happen before the first health check
while [ "$(date +%s)" -lt "$deadline" ]; do
  health; harvest; guard_disk; deadman
  # the full cycle runs every INTERVAL; an unanswered alert is checked every minute (cheap)
  for i in $(seq 1 $(( INTERVAL / 60 ))); do sleep 60; deadman; done
done
say "overnight daemon finished"
