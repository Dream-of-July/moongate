#!/bin/zsh
# Builds run from a copy outside ~/Documents: iCloud's Desktop & Documents
# sync holds file locks there that stall swift build and xcodebuild.
set -e
here=${0:A:h}
dest=${MOONGATE_SYNC_DEST:-$HOME/Library/Caches/moongate-companion-src}
mkdir -p "$dest"
rsync -a --delete --exclude .build --exclude '*.xcuserstate' --exclude xcuserdata "$here/" "$dest/"
echo "$dest"
