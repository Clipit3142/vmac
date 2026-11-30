#!/bin/zsh
# Run unit tests. Builds outside the repo because Desktop/iCloud metadata (com.apple.provenance,
# FinderInfo) on files under ~/Desktop makes codesign reject the test bundle.
set -euo pipefail
ROOT="${0:A:h:h}"
cd "$ROOT"
exec swift test --scratch-path "$HOME/Library/Caches/vmac-build/build" "$@"
