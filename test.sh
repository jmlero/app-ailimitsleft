#!/bin/bash
# Runs the tests. With only the Command Line Tools installed, swift test must be told where the Testing library is.
set -euo pipefail
cd "$(dirname "$0")"
D="$(xcode-select -p)/Library/Developer"
if [[ -d "$D/Frameworks/Testing.framework" ]]; then
  exec swift test -Xswiftc -F -Xswiftc "$D/Frameworks" -Xlinker -F -Xlinker "$D/Frameworks" \
    -Xlinker -rpath -Xlinker "$D/Frameworks" -Xlinker -rpath -Xlinker "$D/usr/lib" "$@"
fi
exec swift test "$@"
