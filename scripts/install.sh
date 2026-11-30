#!/bin/zsh
# Build a release VMac.app, copy it to ~/Applications and link `vmac` into ~/.local/bin.
set -euo pipefail

ROOT="${0:A:h:h}"
"$ROOT/scripts/build.sh" release

mkdir -p "$HOME/Applications" "$HOME/.local/bin"
rm -rf "$HOME/Applications/VMac.app"
cp -R "$HOME/Library/Caches/vmac-build/dist/VMac.app" "$HOME/Applications/VMac.app"
ln -sf "$HOME/Applications/VMac.app/Contents/MacOS/vmac" "$HOME/.local/bin/vmac"

echo "installed: $HOME/.local/bin/vmac -> $HOME/Applications/VMac.app"
