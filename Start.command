#!/bin/zsh
# Runs the macro and keeps a log in logs/ (useful when it runs for hours).
cd "${0:A:h}" && mkdir -p logs
./Fisch "$@" 2>&1 | tee -a "logs/fisch-$(date +%Y%m%d).log"
