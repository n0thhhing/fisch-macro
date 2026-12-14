#!/bin/zsh
# Overnight watchdog: every 30 minutes check that Roblox is up and the macro is actually fishing; if not, fix it.
# Plain shell. Writes logs/watchdog.log. Run it from a terminal app that has the macro's permissions:
#   ./watchdog.sh            # runs until 09:00 (or WATCH_UNTIL=HHMM), checking every 30 minutes
#   DRY=1 ./watchdog.sh once # one check, no actions (report only)
#   ./watchdog.sh start      # restart just the macro;  ./watchdog.sh rejoin  # rejoin the game, then restart the macro
cd "${0:A:h}" || exit 1
mkdir -p logs
LOG=logs/watchdog.log
INTERVAL=${INTERVAL:-1800}
UNTIL=${WATCH_UNTIL:-0900}
say() { echo "$(date '+%F %T') $*" | tee -a "$LOG"; }
macro_log() { echo "logs/fisch-$(date +%Y%m%d).log"; }

start_macro() {
  [ -n "$DRY" ] && { say "DRY: would start the macro"; return; }
  ./restart-macro.sh   # same start as the overnight daemon: --verbose, recording on, 30-minute clips
  say "macro started"
}

rejoin() {
  [ -n "$DRY" ] && { say "DRY: would rejoin the game"; return; }
  pkill -x Fisch; pkill -f 'sleep 31536000'; sleep 2
  say "rejoining Fisch (./Fisch --reconnect)"
  timeout 600 ./Fisch --reconnect 2>&1 | tail -3 | while read -r l; do say "  reconnect: $l"; done
  sleep 20
}

STATE=logs/.watchdog-state
stalls=0; lastfile=""; lastlines=0
[ -f "$STATE" ] && source "$STATE"   # lets `./watchdog.sh once` carry the stall count between separate runs
save() { echo "stalls=$stalls; lastfile=$lastfile; lastlines=$lastlines" > "$STATE"; }

check() {
  local f=$(macro_log) lines new
  [ -e logs/hold ] && { say "HOLD file present ($(head -c 120 logs/hold | tr '\n' ' ')): checks paused"; return; }
  if ! pgrep -x RobloxPlayer >/dev/null; then
    say "Roblox is NOT running"; rejoin; start_macro; stalls=0; lastfile=""; return
  fi
  if ! pgrep -x Fisch >/dev/null; then
    say "macro is NOT running"; start_macro; stalls=0; lastfile=""; return
  fi
  lines=$(wc -l < "$f" 2>/dev/null | tr -d " " || echo 0)
  [ "$f" != "$lastfile" ] && lastlines=0
  # Fishing progress since the last check: finished reels, releases at the cast meter, shake clicks.
  new=$(tail -n +$((lastlines + 1)) "$f" 2>/dev/null | grep -cE "Reel ended|Released at")
  say "check: Roblox up, macro up, $new fishing events in the last interval (stalls=$stalls)"
  # Only the most recent start/stop marker counts: an old "Fishing stopped" before a later restart is not a problem.
  last=$(tail -n +$((lastlines + 1)) "$f" 2>/dev/null | grep -E "Fishing started|Restarted\.|Fishing stopped|could not get back|Halted" | tail -1)
  case "$last" in
    *"Fishing stopped"*|*"could not get back"*|*Halted*) say "macro log shows it gave up or stopped: $last"; new=0 ;;
  esac
  if [ "$new" -gt 0 ]; then
    stalls=0
  else
    stalls=$((stalls + 1))
    if [ $stalls -eq 1 ]; then
      say "no fishing progress: restarting the macro"; start_macro
    else
      say "still no fishing progress: rejoining the game, then restarting the macro"; rejoin; start_macro
    fi
    lastfile=$f; lastlines=$(wc -l < "$f" 2>/dev/null | tr -d " " || echo 0); return
  fi
  lastfile=$f; lastlines=$lines
}

if [ "$1" = wait ]; then
  # Report-only loop to run in the background: silent while healthy, exits (with the reason) on the first problem.
  export DRY=1
  deadline=$(date -j -f "%H%M" "$UNTIL" +%s); [ "$deadline" -le "$(date +%s)" ] && deadline=$((deadline + 86400))
  tmp=$(mktemp)
  while true; do
    check > "$tmp" 2>&1; save
    if grep -q "DRY: would" "$tmp"; then echo "PROBLEM at $(date '+%H:%M'):"; cat "$tmp"; exit 2; fi
    [ "$(date +%s)" -ge "$deadline" ] && { echo "WATCH WINDOW OVER at $(date '+%H:%M'): healthy"; exit 0; }
    sleep "$INTERVAL"
  done
fi
case "$1" in
  start) start_macro; exit 0 ;;                # restart just the macro
  rejoin) rejoin; start_macro; exit 0 ;;       # leave, rejoin Fisch, walk the route, then restart the macro
esac
[ "$1" = once ] || { caffeinate -dimsu -t 36000 & }   # keep the Mac and display awake while a long run lasts
[ "$1" = once ] || say "watchdog started (every ${INTERVAL}s until $UNTIL)"
check; save
[ "$1" = once ] && exit 0
deadline=$(date -j -f "%H%M" "$UNTIL" +%s); [ "$deadline" -le "$(date +%s)" ] && deadline=$((deadline + 86400))
while [ "$(date +%s)" -lt "$deadline" ]; do
  sleep "$INTERVAL"
  check; save
done
say "watchdog finished"
