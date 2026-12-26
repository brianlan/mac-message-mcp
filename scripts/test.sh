#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${REPO_ROOT}"

# When running with Xcode Command Line Tools only (without full Xcode.app),
# SwiftPM needs explicit framework search paths for Testing.framework.
CLT_FRAMEWORKS="/Library/Developer/CommandLineTools/Library/Developer/Frameworks"
if [[ -d "${CLT_FRAMEWORKS}/Testing.framework" ]] && ! xcode-select -p 2>/dev/null | grep -q "Xcode.app"; then
  exec swift test --disable-xctest \
    -Xswiftc -F -Xswiftc "${CLT_FRAMEWORKS}" \
    -Xswiftc -Xfrontend -Xswiftc -disable-cross-import-overlays \
    -Xlinker -F -Xlinker "${CLT_FRAMEWORKS}" \
    -Xlinker -rpath -Xlinker "${CLT_FRAMEWORKS}" \
    "$@"
else
  exec swift test "$@"
fi
