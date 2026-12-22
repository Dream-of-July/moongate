#!/bin/zsh
# Offline regression: actual iPhone store, resume policy and Home classification.
# Run on macOS with Xcode. No Simulator, app launch, video or existing defaults.
set -eu
qa=${0:A:h}
root=${qa:h:h}
work=$(mktemp -d "${TMPDIR:-/tmp}/moongate-continue-qa.XXXXXXXX")
suite="org.moongate.qa.continue.$(/usr/bin/uuidgen)"
trap 'if [[ -x "$work/check" ]]; then "$work/check" "$suite" clean || true; fi; rm -rf "$work"' EXIT
phone="$root/companion/iOS/MoongateCompanion"
types="$root/companion/Sources/MoongateRemoteCore"
cards="$phone/Views/Cards.swift"
tabs="$phone/Views/MainTabs.swift"
cp "$qa/PositionStoreSmoke.swift" "$work/Smoke.swift"
{
  printf '\n'
  sed -n '/^enum ShelfKind: Hashable {$/,/^\/\/ MARK: - Tapping a video$/p' "$cards"
  sed -n '/^private struct HomeShelves {$/,/^struct HomeView: View {$/p' "$tabs" | sed '$d'
  printf 'extension AppModel {\n'
  sed -n '/^    func resumePoint(for item: RemoteItem) -> Double? {$/,/^    }$/p' "$cards"
  printf '}\n'
} >> "$work/Smoke.swift"
# Keep the real menu implementation connected to the isolated store behavior.
sed -n '/Button("从继续观看中移除"/,/^                    }$/p' "$cards" |
  grep -Fq 'model.history(for: item).dismissFromContinueWatching(item.id)'
xcrun swiftc -emit-library -emit-module -module-name MoongateRemoteCore \
  -module-cache-path "$work/cache" "$types"/*.swift -o "$work/libMoongateRemoteCore.dylib"
xcrun swiftc -parse-as-library -module-cache-path "$work/cache" -I "$work" -L "$work" \
  -lMoongateRemoteCore -Xlinker -rpath -Xlinker "$work" \
  "$phone/Model/PositionStore.swift" "$work/Smoke.swift" -o "$work/check"
for phase in dismiss relaunch moved; do
  "$work/check" "$suite" "$phase"
done
