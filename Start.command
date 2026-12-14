#!/bin/zsh
# Runs the macro and keeps a log in logs/ (useful when it runs for hours).
[ -n "$FISCH_ALLOW_RECORD" ] || unset FISCH_RECORD FISCH_DEBUG   # recording only when the overnight daemon asks for it (it is ~1.5 GB/min)
cd "${0:A:h}" && mkdir -p logs
./Fisch "$@" 2>&1 | tee -a "logs/fisch-$(date +%Y%m%d).log"
