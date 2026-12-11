#!/bin/zsh
set -euo pipefail

INFO_PLIST="${1:?Info.plist path is required}"
MANIFEST="${2:?source manifest path is required}"
APP_VERSION="${MOONGATE_VERSION:?MOONGATE_VERSION is required}"
APP_BUILD_NUMBER="${MOONGATE_BUILD_NUMBER:?MOONGATE_BUILD_NUMBER is required}"
BUILD_REVISION="${MOONGATE_BUILD_REVISION:?MOONGATE_BUILD_REVISION is required}"
BUILD_DIRTY="${MOONGATE_BUILD_DIRTY:?MOONGATE_BUILD_DIRTY is required}"
BUILD_TIMESTAMP="${MOONGATE_BUILD_TIMESTAMP:?MOONGATE_BUILD_TIMESTAMP is required}"

if [[ ! "$APP_VERSION" =~ '^[0-9]+\.[0-9]+\.[0-9]+([.-][A-Za-z0-9]+)*$' ]]; then
    print -u2 -- "Invalid MOONGATE_VERSION"
    exit 2
fi
if [[ ! "$APP_BUILD_NUMBER" =~ '^[0-9]+$' ]]; then
    print -u2 -- "Invalid MOONGATE_BUILD_NUMBER"
    exit 2
fi
if [[ "$BUILD_REVISION" != "unknown" && ! "$BUILD_REVISION" =~ '^[0-9a-fA-F]{7,64}$' ]]; then
    print -u2 -- "Invalid MOONGATE_BUILD_REVISION"
    exit 2
fi
if [[ "$BUILD_DIRTY" != "true" && "$BUILD_DIRTY" != "false" ]]; then
    print -u2 -- "Invalid MOONGATE_BUILD_DIRTY"
    exit 2
fi
if [[ ! "$BUILD_TIMESTAMP" =~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$' ]]; then
    print -u2 -- "Invalid MOONGATE_BUILD_TIMESTAMP"
    exit 2
fi
if [[ ! -f "$INFO_PLIST" ]]; then
    print -u2 -- "Info.plist does not exist"
    exit 2
fi

/usr/bin/plutil -replace CFBundleShortVersionString -string "$APP_VERSION" "$INFO_PLIST"
/usr/bin/plutil -replace CFBundleVersion -string "$APP_BUILD_NUMBER" "$INFO_PLIST"
/usr/bin/plutil -replace MoongateBuildRevision -string "$BUILD_REVISION" "$INFO_PLIST"
/usr/bin/plutil -replace MoongateBuildDirty -bool "$BUILD_DIRTY" "$INFO_PLIST"
/usr/bin/plutil -replace MoongateBuildTimestamp -string "$BUILD_TIMESTAMP" "$INFO_PLIST"

mkdir -p "${MANIFEST:h}"
/usr/bin/plutil -create xml1 "$MANIFEST"
/usr/bin/plutil -insert version -string "$APP_VERSION" "$MANIFEST"
/usr/bin/plutil -insert build -string "$APP_BUILD_NUMBER" "$MANIFEST"
/usr/bin/plutil -insert revision -string "$BUILD_REVISION" "$MANIFEST"
/usr/bin/plutil -insert dirty -bool "$BUILD_DIRTY" "$MANIFEST"
/usr/bin/plutil -insert builtAt -string "$BUILD_TIMESTAMP" "$MANIFEST"
/usr/bin/plutil -convert json "$MANIFEST"
