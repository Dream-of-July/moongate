#!/bin/zsh
# Builds and starts the development host for the iPhone companion.
#   zsh companion/run-host.sh [folder]      default ~/Downloads/Moongate
set -e
src=$(zsh "${0:A:h}/sync.sh")
build=$HOME/Library/Caches/vdl-build-companion
(cd "$src" && swift build -c release --product moongate-remote-host --scratch-path "$build")
exec "$build/release/moongate-remote-host" serve "${1:-$HOME/Downloads/Moongate}" "${@:2}"
