#!/bin/zsh
# Builds the companion iPhone app and installs it on a connected iPhone.
# Needs: an Apple ID in Xcode › Settings › Accounts (a free one is fine),
# the phone connected and unlocked, Developer Mode on. Building for the
# phone itself requires its profile to include this device. To provision,
# set PROVISION=1 or, to also register a new device, REGISTER_DEVICE=1.
# otherwise the install fails with 0xe8008012. A free team's app stops
# opening after 7 days: run this again.
# Usage: zsh run-on-phone.sh [device name or UDID]   (TEAM=XXXXXXXXXX to pick a team,
#        BUNDLE_ID=com.example.moongate for your own ID instead of the project's)
set -euo pipefail
src=$(zsh "${0:A:h}/sync.sh")
team=${TEAM:-$(defaults read com.apple.dt.Xcode IDEProvisioningTeamByIdentifier 2>/dev/null | grep -oE 'teamID = [A-Z0-9]{10}' | head -1 | awk '{print $3}')}
if [[ -z "$team" ]]; then
  echo "Xcode 里还没有登录 Apple ID：Xcode › 设置 › 账户 › 左下角＋ › Apple 账户。" >&2
  exit 1
fi
device=${1:-$(xcrun devicectl list devices 2>/dev/null | awk '/iPhone/ && /available|connected/ && !/simulated/ {for(i=1;i<=NF;i++) if ($i ~ /^[0-9A-F]{8}-[0-9A-F]{16}$/) {print $i; exit}}')}
[[ -n "$device" ]] || { echo "没找到连着的 iPhone。" >&2; exit 1; }
derived="$HOME/Library/Caches/vdl-build-companion-ios-device"
cd "$src/iOS"
# The ID signed and launched is the same one: the project's, or BUNDLE_ID.
bundle=${BUNDLE_ID:-$(grep -m1 -oE 'MOONGATE_APP_ID = "?[^";]+' MoongateCompanion.xcodeproj/project.pbxproj | sed -E 's/.*= "?//')}
[[ -n "$bundle" ]] || { echo "读不到项目里的 Bundle Identifier，请用 BUNDLE_ID=… 指定。" >&2; exit 1; }
provision=()
if [[ ${REGISTER_DEVICE:-0} == 1 ]]; then
  provision=(-allowProvisioningUpdates -allowProvisioningDeviceRegistration)
elif [[ ${PROVISION:-0} == 1 ]]; then
  provision=(-allowProvisioningUpdates)
fi
xcodebuild -project MoongateCompanion.xcodeproj -scheme MoongateCompanion -configuration Release \
  -destination "id=$device" -derivedDataPath "$derived" \
  "${provision[@]}" DEVELOPMENT_TEAM="$team" \
  MOONGATE_APP_ID="$bundle" build | grep -E "error:|warning: .*[Pp]rovision|BUILD"
app="$derived/Build/Products/Release-iphoneos/MoongateCompanion.app"
xcrun devicectl device install app --device "$device" "$app"
xcrun devicectl device process launch --device "$device" "$bundle" || echo "已装好。第一次打开前要在 iPhone 的 设置 › 通用 › VPN与设备管理 里信任开发者。"
