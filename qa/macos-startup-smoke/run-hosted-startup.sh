#!/bin/bash
# Only the existing read-only GitHub-hosted macOS job may call this script.
set -euo pipefail
umask 077

hold() {
  printf 'Mac stock startup HOLD: %s\n' "$1" >&2
  exit 1
}

[[ "${GITHUB_ACTIONS:-}" == true &&
   "${RUNNER_ENVIRONMENT:-}" == github-hosted &&
   "${RUNNER_OS:-}" == macOS &&
   "${GITHUB_REPOSITORY:-}" == Dream-of-July/moongate &&
   "${GITHUB_EVENT_NAME:-}" == push &&
   "${GITHUB_REF:-}" == refs/heads/beta3/integration ]] ||
  hold 'not the admitted hosted beta branch push'
[[ -z "${GITHUB_TOKEN:-}" && -z "${GH_TOKEN:-}" ]] || hold 'unexpected job token in environment'
case "$(/usr/bin/sw_vers -productVersion)" in
  26.*) ;;
  *) hold 'not the macos-26 job image' ;;
esac

uid="$(/usr/bin/id -u)"
[[ "$uid" != 0 && "$(/usr/bin/stat -f %u /dev/console)" == "$uid" ]] || hold 'no matching non-root console session'
/bin/launchctl print "gui/$uid" >/dev/null 2>&1 || hold 'no matching Aqua bootstrap session'
automation="$(command -v automationmodetool)" || hold 'no provider automation status tool'
"$automation" 2>/dev/null | /usr/bin/grep -F 'DOES NOT REQUIRE' >/dev/null ||
  hold 'existing provider UI automation authorization was not verified'
# Keep the exact admission check; only expose fixed diagnostic labels.
sip="$(/usr/bin/csrutil status 2>/dev/null && printf x)" || hold 'could not read System Integrity Protection status'
case "$sip" in
  $'System Integrity Protection status: enabled.\nx') ;;
  $'System Integrity Protection status: disabled.\n'*) hold 'runner reported System Integrity Protection disabled' ;;
  $'System Integrity Protection status: unknown.'*|$'System Integrity Protection status: unknown ('*) hold 'runner reported unknown System Integrity Protection configuration' ;;
  $'System Integrity Protection status: enabled.\n'*) hold 'runner reported System Integrity Protection enabled with unexpected output format' ;;
  *) hold 'runner returned unrecognized System Integrity Protection status' ;;
esac
gatekeeper="$(/usr/sbin/spctl --status 2>/dev/null && printf x)" || hold 'could not read Gatekeeper status'
[[ "$gatekeeper" == $'assessments enabled\nx' ]] ||
  hold 'stock Gatekeeper assessment was not verified'

src="$(cd "${GITHUB_WORKSPACE:?missing workspace}" && pwd -P)"
cd "$src"
revision="$(git rev-parse --verify HEAD)"
[[ "$revision" =~ ^[0-9a-f]{40}$ && "$revision" == "${GITHUB_SHA:-}" ]] || hold 'not the precise push checkout'
before_status="$(git status --porcelain --untracked-files=normal 2>/dev/null && printf x)" ||
  hold 'could not verify checkout status before staging'
[[ "$before_status" == x ]] || hold 'checkout not clean after normal tests'
version="$(cat VERSION)"
build="$(cat BUILD_NUMBER)"
[[ "$version" =~ ^[0-9]+[.][0-9]+[.][0-9]+([.-][A-Za-z0-9]+)*$ && "$build" =~ ^[0-9]+$ ]] ||
  hold 'invalid version metadata'

for app_state in "$HOME/Library/Application Support/月之门" \
    "$HOME/Library/Application Support/视频下载器" \
    "$HOME/Library/Preferences/com.moongate.app.plist" \
    "$HOME/Library/Saved Application State/com.moongate.app.savedState"; do
  [[ ! -e "$app_state" && ! -L "$app_state" ]] || hold 'not a fresh app default/support directory'
done
if /usr/bin/pgrep -x Moongate >/dev/null; then
  hold 'an application process already exists'
else
  status=$?
  [[ "$status" == 1 ]] || hold 'could not verify an idle application'
fi

root="$(mktemp -d "${RUNNER_TEMP:?missing disposable runner temp}/moongate-mac-startup.XXXXXXXX")"
root="$(cd "$root" && pwd -P)"
[[ -O "$root" && "$(/usr/bin/stat -f '%Lp' "$root")" == 700 ]] || hold 'stage is not private'
stage="$root/staged"
mkdir "$stage"
# Preserve the stock Release packaging recipe; reuse this job's Debug-era
# SwiftPM checkouts and binary artifacts, not the Debug app binary itself.
[[ -d "$src/.build" && -O "$src/.build" && ! -L "$src/.build" ]] ||
  hold 'the ordinary same-job Swift package scratch is unavailable'
developer="$(/usr/bin/xcode-select -p)" || hold 'no default developer tools'
env -i HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" PATH="$PATH" DEVELOPER_DIR="$developer" \
    INSTALL_DIR="$stage" MOONGATE_SWIFT_SCRATCH="$src/.build" MOONGATE_SIGN_IDENTITY=- \
    /bin/zsh "$src/build.sh" >"$root/package.log" 2>&1 ||
  hold 'ordinary Release app staging did not succeed'
after_status="$(git status --porcelain --untracked-files=normal 2>/dev/null && printf x)" ||
  hold 'could not verify checkout status after staging'
[[ "$after_status" == x ]] || hold 'staging changed checkout provenance'

app="$stage/月之门.app"
plist="$app/Contents/Info.plist"
manifest="$app/Contents/Resources/source-manifest.json"
[[ -d "$app" && ! -L "$app" && -x "$app/Contents/MacOS/Moongate" &&
   -f "$manifest" && ! -L "$manifest" ]] || hold 'staged stock app or its provenance is missing'
/usr/bin/codesign --verify --deep --strict "$app" >"$root/signature.log" 2>&1 ||
  hold 'staged bundle signature did not verify'
raw() { /usr/bin/plutil -extract "$1" raw -o - "$2"; }
[[ "$(raw CFBundleIdentifier "$plist")" == com.moongate.app &&
   "$(raw CFBundleExecutable "$plist")" == Moongate &&
   "$(raw CFBundleShortVersionString "$plist")" == "$version" &&
   "$(raw CFBundleVersion "$plist")" == "$build" &&
   "$(raw MoongateBuildRevision "$plist")" == "$revision" &&
   "$(raw MoongateBuildDirty "$plist")" == false &&
   "$(raw version "$manifest")" == "$version" &&
   "$(raw build "$manifest")" == "$build" &&
   "$(raw revision "$manifest")" == "$revision" &&
   "$(raw dirty "$manifest")" == false ]] || hold 'stock app and manifest do not match the clean checkout'

derived="$root/DerivedData"
xcode=(env -i "HOME=$HOME" "TMPDIR=${TMPDIR:-/tmp}" PATH=/usr/bin:/bin:/usr/sbin:/sbin
       "DEVELOPER_DIR=$developer" "TEST_RUNNER_MOONGATE_ADMITTED_GITHUB_MAC_SMOKE=1"
       "TEST_RUNNER_MOONGATE_SMOKE_ROOT=$root" "TEST_RUNNER_MOONGATE_SMOKE_REVISION=$revision"
       /usr/bin/xcodebuild)
"${xcode[@]}" -project "$src/qa/macos-startup-smoke/MoongateMacStartupSmoke.xcodeproj" \
  -scheme MoongateMacStartupSmoke -destination 'platform=macOS' -derivedDataPath "$derived" \
  -disableAutomaticPackageResolution -skipPackageUpdates -parallel-testing-enabled NO \
  build-for-testing >"$root/ui-build.log" 2>&1 || hold 'Mac XCUI test bundle could not build'

shopt -s nullglob
plans=("$derived/Build/Products"/MoongateMacStartupSmoke_*.xctestrun)
[[ "${#plans[@]}" == 1 && -f "${plans[0]}" && ! -L "${plans[0]}" ]] ||
  hold 'expected one fresh XCTest run plan'
result="$root/MacStockStartup.xcresult"
# Bound the ordinary Xcode test attempt; don't interact with a modal, retry, or
# kill unrelated processes. The private sandbox is discarded normally with the job.
target=MacStockStartupUITests/MacStockLibraryStartupTests/testStagedStockAppSelectsLibraryAndItsListLayout
if ! python3 - "$root/ui-run.log" "${xcode[@]}" test-without-building \
  -xctestrun "${plans[0]}" -destination 'platform=macOS' -parallel-testing-enabled NO \
  "-only-testing:$target" -resultBundlePath "$result" <<'PY'
import subprocess
import sys

with open(sys.argv[1], "xb") as log:
    try:
        response = subprocess.run(sys.argv[2:], timeout=180, stdout=log, stderr=subprocess.STDOUT)
    except subprocess.TimeoutExpired:
        raise SystemExit(124)
    raise SystemExit(response.returncode)
PY
then
  hold 'Mac XCUI launch or native Library selection did not complete'
fi

env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin DEVELOPER_DIR="$developer" \
  /usr/bin/xcrun xcresulttool get test-results summary --path "$result" \
  >"$root/result-summary.json" 2>"$root/result-summary.log" || hold 'Mac XCUI result unavailable'
if ! python3 - "$root/result-summary.json" "$revision" "$version" "$build" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as source:
    result = json.load(source)
keys = ("totalTestCount", "passedTests", "failedTests", "skippedTests")
if tuple(result.get(key) for key in keys) != (1, 1, 0, 0):
    raise SystemExit(1)
print(f"One stock Mac XCUI Library startup passed: {sys.argv[2]}, {sys.argv[3]} ({sys.argv[4]}).")
PY
then
  hold 'expected exactly one executed Mac XCUI pass, no failures or skips'
fi
