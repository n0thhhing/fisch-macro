#!/bin/zsh
# SAFE restart of just the macro (recording on, 30-minute clips, --verbose). Never kills it mid-reel: it waits for a moment between reels, asks it to
# stop (SIGTERM = finish what it is doing, release the keys, close the clip, exit), waits for it to exit, and only then starts the new one.
# Use after installing a new build. Killing the macro in the middle of a reel loses the fish and the catch streak.
cd "${0:A:h}" || exit 1
LOGF="logs/fisch-$(date +%Y%m%d).log"
pid=$(pgrep -x Fisch | head -1)
if [ -n "$pid" ]; then
  for i in $(seq 1 90); do   # wait (up to 90 s) until it is not in a reel or holding the cast
    last=$(grep -E "^\[v [0-9:]+\] stage " "$LOGF" 2>/dev/null | tail -1)
    case "$last" in *"-> settle"*) break ;; *) sleep 1 ;; esac   # only between a catch and the next cast: a cast waiting for its bite can lose the fish at any moment
  done
  kill -TERM "$pid" 2>/dev/null
  for i in $(seq 1 100); do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
  kill -0 "$pid" 2>/dev/null && { kill -9 "$pid"; echo "$(date '+%F %T') macro did not exit in 100 s: killed" >> logs/overnight.log; }
fi
pkill -f 'sleep 31536000'; sleep 1
if [ -e logs/norecord ]; then rec=""; else rec="recordings/live"; fi
[ -e logs/background ] && export FISCH_BACKGROUND=1   # background mode: the macro leaves your Mac alone (see docs/HANDOFF-OVERNIGHT.md)
( sleep 3; echo; exec sleep 31536000 ) | FISCH_RECORD=$rec FISCH_CLIP_MINUTES=30 FISCH_ALLOW_RECORD=1 ./Start.command --verbose >/dev/null 2>&1 &
disown
echo "$(date '+%F %T') macro restarted safely via restart-macro.sh (recording=${rec:-off})" >> logs/overnight.log
