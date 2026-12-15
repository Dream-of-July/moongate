#!/bin/zsh
# Builds the M0 iPhone app and installs it on a connected iPhone.
# Needs: an Apple ID in Xcode › Settings › Accounts (a free one is fine),
# the phone connected and unlocked, Developer Mode on. Building for the
# phone itself (not generic iOS) registers it in the free team's profile;
# otherwise the install fails with 0xe8008012.
# Usage: zsh run-on-phone.sh [device name or UDID]   (TEAM=XXXXXXXXXX to pick a team)
set -euo pipefail
here=${0:A:h}
src="$HOME/Library/Caches/m0-src"
rsync -a --delete --exclude .build "$here/" "$src/"
team=${TEAM:-$(defaults read com.apple.dt.Xcode IDEProvisioningTeamByIdentifier 2>/dev/null | grep -oE 'teamID = [A-Z0-9]{10}' | head -1 | awk '{print $3}')}
if [[ -z "$team" ]]; then
  echo "Xcode 里还没有登录 Apple ID：Xcode › 设置 › 账户 › 左下角＋ › Apple 账户。" >&2
  exit 1
fi
device=${1:-$(xcrun devicectl list devices 2>/dev/null | awk '/iPhone/ && /available|connected/ && !/simulated/ {for(i=1;i<=NF;i++) if ($i ~ /^[0-9A-F]{8}-[0-9A-F]{16}$/) {print $i; exit}}')}
[[ -n "$device" ]] || { echo "没找到连着的 iPhone。" >&2; exit 1; }
cd "$src/App"
xcodebuild -project M0Phone.xcodeproj -scheme M0Phone -configuration Release \
  -destination "id=$device" -derivedDataPath "$HOME/Library/Caches/vdl-build-m0-ios-device" \
  -allowProvisioningUpdates -allowProvisioningDeviceRegistration DEVELOPMENT_TEAM="$team" build | grep -E "error:|warning: .*[Pp]rovision|BUILD"
app="$HOME/Library/Caches/vdl-build-m0-ios-device/Build/Products/Release-iphoneos/M0Phone.app"
xcrun devicectl device install app --device "$device" "$app"
xcrun devicectl device process launch --device "$device" com.moongate.m0.qy7 || echo "已装好。第一次打开前要在 iPhone 的 设置 › 通用 › VPN与设备管理 里信任开发者。"
