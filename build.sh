#!/bin/zsh
# Builds ./Fisch from Sources/*.swift (whole-module, optimised) and signs it ad hoc.
#   ./build.sh            -> ./Fisch.new   (then: ./Fisch.new --self-test, back up ./Fisch, rm -f Fisch && cp Fisch.new Fisch)
#   ./build.sh out/path   -> that path
# Never build straight over a running binary.
cd "${0:A:h}" || exit 1
out=${1:-Fisch.new}
swiftc -O -wmo Sources/*.swift -o "$out" && codesign --force -s - "$out" 2>/dev/null && echo "built $out"
