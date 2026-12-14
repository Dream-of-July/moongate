#!/bin/zsh
# Builds and starts the M0 host on this Mac, serving the Moongate downloads.
# Usage: zsh run-host.sh [video folder]
set -euo pipefail
here=${0:A:h}
src="$HOME/Library/Caches/m0-src"   # built outside ~/Documents: iCloud file locks stall builds
rsync -a --delete --exclude .build "$here/" "$src/"
swift build -c release --package-path "$src" --scratch-path "$HOME/Library/Caches/vdl-build-m0" --product m0-host
exec "$HOME/Library/Caches/vdl-build-m0/release/m0-host" serve "${1:-$HOME/Downloads/Moongate}" --open-qr
