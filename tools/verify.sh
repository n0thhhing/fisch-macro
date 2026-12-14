#!/bin/zsh
# Prints "ALL OK" or a list of FAIL lines: is the overnight machinery actually doing its job? (cheap)
cd "${0:A:h}/.." || exit 1
fails=()
if [ -e logs/hold ]; then echo "HOLD (macro deliberately stopped): $(head -c 300 logs/hold | tr '\n' ' ')"; exit 0; fi
now=$(date +%s)
age() { echo $(( now - $(stat -f %m "$1" 2>/dev/null || echo 0) )); }
pgrep -x Fisch >/dev/null || fails+=("macro not running")
pgrep -x RobloxPlayer >/dev/null || fails+=("Roblox not running")
pgrep -f overnight.sh >/dev/null || fails+=("overnight daemon not running")
# fishing is happening: the macro log grew in the last 3 minutes
f="logs/fisch-$(date +%Y%m%d).log"; [ -f "$f" ] && [ "$(age $f)" -lt 180 ] || fails+=("macro log silent for 3+ min")
# recording: a clip is being written, and rotation works (no clip older than 40 min is still being the newest)
newest=$(ls -1t recordings/live/clip-*.fclip 2>/dev/null | head -1)
if [ -z "$newest" ]; then fails+=("no clip in recordings/live (recording off?) unless logs/norecord exists: $(ls logs/norecord 2>/dev/null)")
else
  [ "$(age $newest)" -lt 120 ] || fails+=("newest clip not growing: $newest")
  started=$(echo $newest | sed -E 's/.*clip-([0-9]{8})-([0-9]{6}).*/\1\2/'); st=$(date -j -f "%Y%m%d%H%M%S" "$started" +%s 2>/dev/null)
  [ -n "$st" ] && [ $(( now - st )) -lt 2400 ] || fails+=("newest clip is older than 40 min: rotation (FISCH_CLIP_MINUTES=30) is not working")
fi
# harvest: finished clips must not pile up (daemon deletes them within ~35 min)
old=$(find recordings/live -name 'clip-*.fclip' -mmin +75 2>/dev/null | wc -l | tr -d ' ')
[ "$old" -eq 0 ] || fails+=("$old finished clip(s) older than 75 min were not harvested (daemon cycle broken?)")
# the daemon's own health lines keep coming every ~30 min
last=$(grep -E "health:|clean window" logs/overnight.log | tail -1 | cut -c1-19)
if [ -n "$last" ]; then ls=$(date -j -f "%Y-%m-%d %H:%M:%S" "$last" +%s 2>/dev/null); [ -n "$ls" ] && [ $(( now - ls )) -lt 2400 ] || fails+=("no daemon health/clean-window line in 40 min (last: $last)"); else fails+=("no daemon health lines at all"); fi
[ -s logs/alert ] && fails+=("alert pending: $(head -c 200 logs/alert | tr '\n' ' ')")
[ -s logs/alert.unhandled ] && fails+=("unhandled alerts exist: $(head -c 200 logs/alert.unhandled | tr '\n' ' ')")
free=$(df -g / | awk 'NR==2{print $4}'); [ "$free" -gt 60 ] || fails+=("disk low: ${free} GB")
if [ ${#fails} -eq 0 ]; then echo "ALL OK  (free ${free} GB, newest clip $(basename ${newest:-none}), $(ls evidence 2>/dev/null | wc -l | tr -d ' ') evidence folders)"; else printf 'FAIL: %s\n' "${fails[@]}"; fi
