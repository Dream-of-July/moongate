# Moongate · 月之门

[English](README.md) · [简体中文](README.zh-Hans.md) · **繁體中文**

通向影片、字幕與本地收藏的入口。

![platform](https://img.shields.io/badge/platform-macOS%20%7C%20Windows-1f1f1f?style=flat-square)
![version](https://img.shields.io/badge/version-1.0.0--beta.1-1f1f1f?style=flat-square)
![license](https://img.shields.io/badge/license-MIT-1f1f1f?style=flat-square)

貼上影片連結，選一種字幕形態就開始下載；下好的影片放在封面格狀檢視裡，點開整頁播放，字幕浮在畫面上。macOS 與 Windows 原生 App。

> 本產品自 0.4 版正式定名為「月之门」（Moongate）。Bundle 識別碼 `com.moongate.app`，安裝為 `月之门.app`。

## 系統需求

- macOS 26 或更新版本（下文的 macOS 功能都以此為準）。
- 需要用 Homebrew 裝 ffmpeg：`brew install ffmpeg-full`。一般的 `ffmpeg` 能下載，但把字幕壓進畫面要 `ffmpeg-full`，下載元件檢查認的也是它。

## 怎麼用（macOS）

1. **新增** — 在視窗任意位置按 ⌘V，或把連結拖進視窗，也可以點工具列的 ＋（⌘N）。浮層裡有三個選項，沒有預選：
   - **只下載影片**
   - **字幕檔案** — 影片不改動，播放時字幕可開關，可切原文、譯文、雙語
   - **字幕壓進畫面** — 另存一份帶字幕的影片，任何播放器都能看

   按 1、2、3 選中就開始。下方可以選翻譯成哪種語言（含「不翻譯」）和畫質，這兩項記住上次的值。
2. **看進度** — 項目立刻出現在格狀檢視裡，封面上顯示進度；所有進行中的任務彙整在工具列的「活動」裡，Dock 圖像也顯示總進度。
3. **播放** — 點開項目整頁播放。字幕浮在畫面上，原文、譯文、雙語、關閉隨時切；右側的字幕稿可以搜尋、點句跳轉、雙擊改錯字。
4. **匯出** — 任何項目事後都能匯出字幕檔案（SRT、VTT、TXT），或產生一份壓好字幕的影片。

## 主要功能

- **資料庫** — 封面格狀檢視，可切列表；多選、排序、空白鍵預覽、拖到 Finder。搜尋也會搜字幕內容。
- **本機影片** — 把影片檔案拖進視窗，或用「檔案 › 匯入影片…」（⇧⌘I），也能辨識、翻譯、壓字幕。
- **字幕來源** — 優先用平台字幕；沒有時在本機辨識，也可以開啟雲端辨識（要你手動開啟並同意上傳）。
- **字幕翻譯** — Apple 翻譯，或 Anthropic / OpenAI 相容的服務。
- **HDR / 杜比視界** — 辨識 HDR 片源；HDR→H.265 保留 10-bit HDR，HDR→H.264 會轉成 SDR 並提示。
- **下載元件自己管** — yt-dlp 和 deno 由 App 下載、校驗、每天檢查一次更新，遇到「元件過舊」會自動更新後重試。ffmpeg 仍來自 Homebrew（`ffmpeg-full`）。
- **不丟工作** — 關掉主視窗任務照常進行；下載時阻止電腦睡眠。App 被強制結束、當機或斷電後，下次打開會接著做。正常結束（⌘Q）會停止並清理正在進行的任務。要重新花錢的步驟（雲端辨識、大模型翻譯）會先問你。
- **出錯給出路** — 每個失敗只說一句話，配一個能解決問題的按鈕（去登入、更新元件、重試等），重新啟動後仍在。
- **按需登入** — 網站需要登入時，在 App 裡打開網站登入，儲存 cookies 後重試。
- **匯出診斷** — 「輔助說明 › 匯出診斷…」產生一份文字檔，不含 cookie 和密鑰，方便別人幫你排查。
- **自助更新** — macOS 用 Sparkle（appcast + GitHub Releases）；Windows 走獨立安裝器。

## 安裝

### macOS

```sh
./build.sh
```

建置產物放在 `~/Library/Caches/vdl-build`——本儲存庫位於 iCloud 同步的 `~/Documents` 下，產物留在專案內會破壞程式碼簽章。App 安裝到 `/Applications/月之门.app`。

版本號和建置號只寫在儲存庫根目錄的 `VERSION` 和 `BUILD_NUMBER` 裡，所有打包腳本都從這裡讀；臨時覆寫可以設 `MOONGATE_VERSION`、`MOONGATE_BUILD_NUMBER`。

App 本身僅透過 SwiftPM 引入 Sparkle 2，用於 macOS 自更新。

發布 / 更新包和本機安裝建置分開：`./make-sparkle-zip.sh` 產生 Sparkle 使用的 `Moongate-macOS-v1.0.0-beta.1.zip`，上傳到對應 GitHub Release 後，再用 `./make-appcast.sh` 寫入簽名後的 `docs/appcast.xml`。`./make-dmg.sh` 仍保留為手動拖曳安裝包。

### Windows

```sh
./build-windows.sh
```

產出 `Moongate-Windows-Setup-v1.0.0-beta.1.exe`（附 `.sha256`）。雙擊安裝、無需系統管理員權限，首次啟動自動下載 yt-dlp / ffmpeg / deno。詳見 [docs/WINDOWS.zh-Hant.md](docs/WINDOWS.zh-Hant.md)。

## iPhone

手機端用來播放 Mac 上的影片：資料庫、字幕和播放進度都在，在家在外都能看。它直接連到你的 Mac，影片都留在 Mac 上。手機端沒有上架 App Store，需要自己建置安裝。

**需要準備**

- 一台裝有 Xcode 26 或更新版本的 Mac；一部 iOS 26 或更新版本的 iPhone，和一條傳輸線。
- 一個 Apple ID，在 Xcode › 設定 › 帳號 裡加入。免費帳號就能用，但 App 7 天後會打不開，要重新安裝；加入付費的 Apple Developer Program 後一年有效。

**步驟**

1. 用 Xcode 打開 `companion/iOS/MoongateCompanion.xcodeproj`。第一次打開時 Xcode 會下載一個依賴套件（iroh），等它下載完。
2. 選取 MoongateCompanion 這個 target › Signing & Capabilities：Team 選你自己的，Bundle Identifier 改成你自己的，例如 `com.yourname.moongate`。專案裡原本那個屬於別的開發者團隊，無法使用。
3. 用傳輸線連上 iPhone 並解鎖，在視窗上方把執行目標選成這部手機，按執行（⌘R）。
4. 如果手機提示要打開開發者模式：設定 › 隱私權與安全性 › 開發者模式，打開後手機會重新開機。重開後再按一次執行。
5. 第一次打開前要先信任開發者：設定 › 一般 › VPN 與裝置管理 › 你的 Apple ID › 信任。
6. 在 Mac 上打開月之門，按首頁工具列的手機圖示，用手機上的 App 掃碼（它在手機上叫「月之门」）。允許使用相機；允許取用區域網路，同一 Wi-Fi 下播放會更快。

配對過的手機會列在同一個彈出面板裡，也在 設定 › 帳號 › iPhone 裡，可以在那裡移除。

**常見問題**

- **用了一週打不開了。** 免費 Apple ID 的簽名只有 7 天。連上手機，在 Xcode 裡再按一次執行就好。
- **Xcode 說開發者模式沒開，或找不到手機。** 照第 4 步打開開發者模式；解鎖手機，在「要信任這部電腦嗎？」的提示裡按信任。
- **掃碼後連不上，或手機找不到 Mac。** 兩台都要連上網路；Mac 上的月之門要開著，Mac 不能睡眠（筆電闔上螢幕會睡眠）。任一端開著代理或 VPN，都可能讓連線變慢或連不上，可以先關掉試一次。QR 碼 10 分鐘內有效，過期了就重新產生。
- **Xcode 建置卡住不動。** 不要把儲存庫放在 iCloud 同步的資料夾裡（iCloud 雲碟同步「桌面」和「文件」時，這兩個資料夾也算）。

## 翻譯服務

在設定裡選一種：

- **Apple 翻譯**（僅 macOS）— 系統翻譯框架，無需位址和憑證；設定裡顯示它是否可用，缺語言包時可以直接打開系統設定去下載。
- **Anthropic 相容** — Anthropic 官方 API、公司 Claude 閘道，或把 Anthropic 協定對應到其他模型的閘道。
- **OpenAI 相容** — 位址填 `https://api.openai.com`，憑證填 OpenAI API key。

API 服務填位址、模型名和憑證；憑證存在鑰匙圈裡。

## 命令列

發布命令名是 `moongate-cli`；SwiftPM target 原始碼位於 `Sources/moongate-cli/`。

`run` 走和 App 相同的流程（下載 → 辨識或選字幕 → 翻譯 → 壓字幕），設定、任務紀錄、下載元件和產出都放在 `--state-dir` 指定的目錄裡，不往 App 自己的資料夾裡寫東西（加 `--allow-paid` 時會從鑰匙圈讀 API 金鑰）：

```sh
swift run --scratch-path ~/Library/Caches/vdl-build moongate-cli run <連結或本機影片> \
    --state-dir <目錄> [--choice video|subtitles|burn] [--translate <語言>|--no-translate] [--allow-paid] [--dry-run]
swift run --scratch-path ~/Library/Caches/vdl-build moongate-cli run --resume <任務ID> --state-dir <目錄>
```

- 會產生費用的步驟（雲端辨識、大模型翻譯）不加 `--allow-paid` 不執行。
- 連結只用 `--state-dir/cookies/<網站>.txt` 裡的登入資訊。
- 按 Ctrl-C 會取消任務並停掉它啟動的子行程；被強制結束後用 `--resume` 接著做。

單步命令仍可用：

```sh
swift run --scratch-path ~/Library/Caches/vdl-build moongate-cli resolve <url>
swift run --scratch-path ~/Library/Caches/vdl-build moongate-cli analyze <url>
swift run --scratch-path ~/Library/Caches/vdl-build moongate-cli download <url> \
    --video-id <id> --format <formatID> [--subs en] [--auto-subs zh-Hans] [--dest <路徑>]
```

完整用法見 `moongate-cli` 不帶參數時的輸出。

## 平台支援

macOS 與 Windows 是發行中的原生 App。iOS 與 Android 仍是開發中的面，**不**屬於目前發行矩陣——不要把原始碼邊界測試或本地煙霧測試當作行動端發行就緒。播放 Mac 資料庫的 iPhone 手機端需要自己建置安裝，見 [iPhone](#iphone)。

## 已知限制

- 沒裝 Homebrew 的 Mac 要先裝 ffmpeg 才能下載，要把字幕壓進畫面還得裝 `ffmpeg-full`。
- macOS 首次寫入 `~/Downloads` 會彈一次系統授權，允許即可。
- 僅下載你有權存取的公開影片；不繞過任何 DRM 或付費牆。
- 沒有 Apple Developer Program 簽章和公證：本機 `./build.sh` 安裝時用這台 Mac 上的 Apple Development 憑證簽章（沒有憑證就用臨時簽章），打包給別人的 ZIP / DMG 是臨時簽章，首次啟動可能需要手動確認。

## 授權

MIT
