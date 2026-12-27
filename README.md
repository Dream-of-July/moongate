# Moongate · 月之门

**English** · [简体中文](README.zh-Hans.md) · [繁體中文](README.zh-Hant.md)

A gateway to video, subtitles, and your local collection.

![platform](https://img.shields.io/badge/platform-macOS%20%7C%20iPhone%20%7C%20Windows-1f1f1f?style=flat-square)
![version](https://img.shields.io/badge/version-1.0.0--beta.5-1f1f1f?style=flat-square)
![license](https://img.shields.io/badge/license-MIT-1f1f1f?style=flat-square)

Paste a video link, pick how you want subtitles, and the download starts. Finished videos sit in a cover grid; open one to play it full-window with subtitles drawn over the picture. Native apps for macOS and Windows.

> Officially named 「月之门」 (Moongate) since 0.4. Bundle identifier `com.moongate.app`, installs as `月之门.app`.

## Requirements

- macOS 26 or later (all macOS features below assume it).
- ffmpeg from Homebrew: `brew install ffmpeg-full`. Plain `ffmpeg` is enough to download, but burning subtitles into the picture needs `ffmpeg-full`, and component setup looks for it.

## How it works (macOS)

1. **Add** — Paste a link with ⌘V or click ＋ (⌘N). Leave **Save video on Mac** on to choose the quality and subtitle options next to **Add**. Turn it off to keep a supported link in the library and stream it from the website.
2. **Watch progress** — Open Activity in the toolbar to follow downloads and processing.
3. **Play** — Open a saved video in its own window. Click the picture to hide or show the controls and double-click for full screen. Space plays or pauses, ← and → skip 10 seconds, ↑ and ↓ change the volume, M mutes, and F or Esc leaves full screen. Point at the timeline to see the picture and subtitle there. Embedded websites handle their own gestures. When a transcript is available, click a line to jump to it.
4. **Export** — Export available subtitles as SRT, VTT or TXT, or save a copy of the video with subtitles burned in.

## Features

- **Library** — cover grid or list; multi-select, sorting, Quick Look with Space, drag to Finder. Search also matches subtitle text.
- **Local videos** — drag a video file into the window or use File › Import Videos… (⇧⌘I) to recognise, translate, or burn subtitles for it.
- **Subtitle sources** — platform subtitles first; otherwise on-device recognition, or cloud recognition if you turn it on and agree to the upload.
- **Subtitle translation** — Apple Translation, or Anthropic / OpenAI-compatible services.
- **HDR / Dolby Vision** — detects HDR sources; HDR→H.265 keeps 10-bit HDR, HDR→H.264 tonemaps to SDR and says so.
- **Managed download components** — the app downloads, verifies, and checks daily for updates to yt-dlp and deno, and on a "component too old" failure updates and retries once. ffmpeg still comes from Homebrew (`ffmpeg-full`).
- **Work isn't lost** — closing the main window keeps tasks running, and the Mac stays awake while downloading. After a force quit, crash, or power loss, the next launch picks the tasks back up. A normal quit (⌘Q) stops and cleans up running tasks. Steps that would cost money again (cloud recognition, LLM translation) ask first.
- **Failures come with a fix** — each failure is one sentence with one button that addresses it (sign in, update components, retry…), and it survives a restart.
- **Sign in when needed** — when a site needs a login, sign in inside the app, save cookies, and retry.
- **Export Diagnostics** — Help › Export Diagnostics… writes a text file without cookies or keys for someone helping you debug.
- **Self-update** — Sparkle on macOS (appcast + GitHub Releases); a standalone installer on Windows.

## Install

### macOS

```sh
./build.sh
```

Build output lives in `~/Library/Caches/vdl-build` — this repo sits under iCloud-synced `~/Documents`, and leaving products in-project breaks code signing. The app installs to `/Applications/月之门.app`.

The version and build number are written once, in `VERSION` and `BUILD_NUMBER` at the repository root; every packaging script reads them from there. Set `MOONGATE_VERSION` / `MOONGATE_BUILD_NUMBER` to override for one run.

The Mac app uses Sparkle 2 for updates and iroh for the iPhone connection. SwiftPM resolves both dependencies.

Release/update packaging is separate from the local install build: `./make-sparkle-zip.sh` creates `Moongate-macOS-v1.0.0-beta.5.zip` for Sparkle, then `./make-appcast.sh` signs that ZIP into `docs/appcast.xml` after it is uploaded to the matching GitHub Release. `./make-dmg.sh` remains the manual drag-install fallback.

### Windows

```sh
./build-windows.sh
```

Produces `Moongate-Windows-Setup-v1.0.0-beta.5.exe` (plus a `.sha256`). Double-click to install — no admin rights — and the first launch auto-downloads yt-dlp / ffmpeg / deno. Details in [docs/WINDOWS.md](docs/WINDOWS.md).

## iPhone

The iPhone app is still in development and isn’t on the App Store. You can build and install it yourself with Xcode.

To watch without pairing a Mac, tap **+** on Home, paste a supported YouTube link or a direct HTTPS video URL, then play it from your library. Your phone saves the link and streams the video. Playback and captions depend on what the site makes available.

**You need**

- A Mac with Xcode 26 or later, and an iPhone on iOS 26 or later with a cable.
- An Apple ID, added in Xcode › Settings › Accounts. A free one works, but the app stops opening after 7 days and has to be installed again; with a paid Apple Developer Program membership it lasts a year.

**Steps**

1. Open `companion/iOS/MoongateCompanion.xcodeproj` in Xcode and wait for the dependencies, including iroh and whisper.cpp, to download.
2. Select `MoongateCompanion` under **PROJECT**. In **Build Settings**, set `MOONGATE_APP_ID` to a unique identifier such as `com.yourname.moongate` for both Debug and Release.

   Under **TARGETS**, open **Signing & Capabilities** for `MoongateCompanion` and `DownloadWidget`. Use the same Team and automatic signing for both. Keep the bundle identifiers as configured. The widget adds `.download` to your app ID automatically.
3. Connect and unlock the iPhone, pick it as the run destination at the top of the window, and press Run (⌘R).
4. If the iPhone asks for Developer Mode, turn it on in Settings › Privacy & Security › Developer Mode; the phone restarts. Then press Run again.
5. The first time, the app won't open until you trust it: Settings › General › VPN & Device Management › your Apple ID › Trust.

**Optional · Connect your Mac**

To play your Mac’s library with subtitles and synced progress, or download videos to your Mac, click the iPhone button on the Mac’s Home toolbar. On your phone, open 月之门, go to Settings › Connect Mac (设置 › 连接 Mac) and scan the code. Allow camera access to scan and local network access for faster playback on the same Wi-Fi.

Paired phones are listed in the same popover and in Settings › Accounts › iPhone, where you can remove one.

**Common problems**

- **The app stopped opening after a week.** A free Apple ID signs it for 7 days. Connect the phone and press Run in Xcode again.
- **Xcode says Developer Mode is off, or the phone isn't listed.** Turn on Developer Mode as in step 4, unlock the phone, and tap Trust on the "Trust This Computer?" prompt.
- **Scanning the code doesn't connect, or the app can't reach the Mac.** Both need to be online, and Moongate must be open on the Mac and the Mac awake (a closed laptop lid puts it to sleep). A proxy or VPN on either side can slow the connection or block it; try once with it off. A code lasts 10 minutes; if it ran out, make a new one.
- **Xcode stalls while building.** Keep the repository outside an iCloud-synced folder (Desktop and Documents when iCloud Drive syncs them).

## Translation services

Pick one in Settings:

- **Apple Translation** (macOS only) — the system translation framework, no address or credentials; Settings shows whether it is ready and can open System Settings to get a missing language pack.
- **Anthropic-compatible** — the official Anthropic API, a company Claude gateway, or a gateway that maps the Anthropic protocol onto other models.
- **OpenAI-compatible** — set the address to `https://api.openai.com` and the credential to an OpenAI API key.

API services take an address, a model name, and a credential; credentials are stored in the Keychain.

## Command line

The published command name is `moongate-cli`; the SwiftPM target sources live in `Sources/moongate-cli/`.

`run` follows the same pipeline as the app (download → recognise or pick subtitles → translate → burn). Settings, the task record, download components, and output all live in the `--state-dir` directory; it does not write to the app's own data folder (with `--allow-paid`, API keys are read from the Keychain):

```sh
swift run --scratch-path ~/Library/Caches/vdl-build moongate-cli run <link-or-local-video> \
    --state-dir <dir> [--choice video|subtitles|burn] [--translate <lang>|--no-translate] [--allow-paid] [--dry-run]
swift run --scratch-path ~/Library/Caches/vdl-build moongate-cli run --resume <task-id> --state-dir <dir>
```

- Paid steps (cloud recognition, LLM translation) don't run without `--allow-paid`.
- Links only use logins from `--state-dir/cookies/<site>.txt`.
- Ctrl-C cancels the task and stops the processes it started; after a force kill, continue with `--resume`.

The single-step commands still work:

```sh
swift run --scratch-path ~/Library/Caches/vdl-build moongate-cli resolve <url>
swift run --scratch-path ~/Library/Caches/vdl-build moongate-cli analyze <url>
swift run --scratch-path ~/Library/Caches/vdl-build moongate-cli download <url> \
    --video-id <id> --format <formatID> [--subs en] [--auto-subs zh-Hans] [--dest <path>]
```

Run `moongate-cli` with no arguments for the full usage.

## Platform support

macOS and Windows are the released native apps. iOS and Android are still in development. To build and install the iPhone app yourself, see [iPhone](#iphone).

## Known limitations

- A Mac without Homebrew needs ffmpeg installed before it can download, and `ffmpeg-full` to burn subtitles in.
- macOS asks once for permission the first time the app writes to `~/Downloads`; allow it.
- Download only public videos you're entitled to access; Moongate doesn't bypass DRM or paywalls.
- No Apple Developer Program signing or notarization: a local `./build.sh` install is signed with this Mac's Apple Development certificate (ad-hoc if there is none), while ZIP / DMG packages for others are ad-hoc signed and may need a manual confirmation on first launch.

## License

MIT
