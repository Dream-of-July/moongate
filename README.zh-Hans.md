# Moongate · 月之门

[English](README.md) · **简体中文** · [繁體中文](README.zh-Hant.md)

通向视频、字幕与本地收藏的入口。

![platform](https://img.shields.io/badge/platform-macOS%20%7C%20Windows-1f1f1f?style=flat-square)
![version](https://img.shields.io/badge/version-1.0.0--beta.1-1f1f1f?style=flat-square)
![license](https://img.shields.io/badge/license-MIT-1f1f1f?style=flat-square)

粘贴视频链接，选一种字幕形态就开始下载；下好的视频放在封面网格里，点开整页播放，字幕浮在画面上。macOS 与 Windows 原生 App。

> 本产品自 0.4 版正式定名为「月之门」（Moongate）。Bundle 标识 `com.moongate.app`，安装为 `月之门.app`。

## 系统要求

- macOS 26 或更新版本（下文的 macOS 功能都以此为准）。
- 需要用 Homebrew 装 ffmpeg：`brew install ffmpeg-full`。普通的 `ffmpeg` 能下载，但把字幕压进画面要 `ffmpeg-full`，下载组件检查认的也是它。

## 怎么用（macOS）

1. **添加** — 在窗口任意位置按 ⌘V，或把链接拖进窗口，也可以点工具栏的 ＋（⌘N）。浮层里有三个选项，没有预选：
   - **只下载视频**
   - **字幕文件** — 视频不改动，播放时字幕可开关，可切原文、译文、双语
   - **字幕压进画面** — 另存一份带字幕的视频，任何播放器都能看

   按 1、2、3 选中就开始。下方可以选翻译成哪种语言（含"不翻译"）和画质，这两项记住上次的值。
2. **看进度** — 条目立刻出现在网格里，封面上显示进度；所有进行中的任务汇总在工具栏的"活动"里，Dock 图标也显示总进度。
3. **播放** — 点开条目整页播放。字幕浮在画面上，原文、译文、双语、关闭随时切；右侧的字幕稿可以搜索、点句跳转、双击改错字。
4. **导出** — 任何条目事后都能导出字幕文件（SRT、VTT、TXT），或生成一份压好字幕的视频。

## 主要功能

- **资料库** — 封面网格，可切列表；多选、排序、空格预览、拖到访达。搜索也会搜字幕内容。
- **本地视频** — 把视频文件拖进窗口，或用「文件 › 导入视频…」（⇧⌘I），也能识别、翻译、压字幕。
- **字幕来源** — 优先用平台字幕；没有时在本机识别，也可以开启云端识别（要你手动开启并同意上传）。
- **字幕翻译** — Apple 翻译，或 Anthropic / OpenAI 兼容的服务。
- **HDR / 杜比视界** — 识别 HDR 片源；HDR→H.265 保留 10-bit HDR，HDR→H.264 会转成 SDR 并提示。
- **下载组件自己管** — yt-dlp 和 deno 由 App 下载、校验、每天检查一次更新，遇到"组件过旧"会自动更新后重试。ffmpeg 仍来自 Homebrew（`ffmpeg-full`）。
- **不丢活** — 关掉主窗口任务照常进行；下载时阻止电脑休眠。App 被强制退出、崩溃或断电后，下次打开会接着做。正常退出（⌘Q）会停止并清理正在进行的任务。要重新花钱的步骤（云端识别、大模型翻译）会先问你。
- **出错给出路** — 每个失败只说一句话，配一个能解决问题的按钮（去登录、更新组件、重试等），重启后仍在。
- **按需登录** — 站点需要登录时，在 App 里打开站点登录，保存 cookies 后重试。
- **导出诊断** — 「帮助 › 导出诊断…」生成一份文本文件，不含 cookie 和密钥，方便别人帮你排查。
- **自助更新** — macOS 用 Sparkle（appcast + GitHub Releases）；Windows 走独立安装器。

## 安装

### macOS

```sh
./build.sh
```

构建产物放在 `~/Library/Caches/vdl-build`——本仓库位于 iCloud 同步的 `~/Documents` 下，产物留在项目内会破坏代码签名。App 安装到 `/Applications/月之门.app`。

版本号和构建号只写在仓库根目录的 `VERSION` 和 `BUILD_NUMBER` 里，所有打包脚本都从这里读；临时覆盖可以设 `MOONGATE_VERSION`、`MOONGATE_BUILD_NUMBER`。

App 自身仅通过 SwiftPM 引入 Sparkle 2，用于 macOS 自更新。

发布 / 更新包和本地安装构建分开：`./make-sparkle-zip.sh` 生成 Sparkle 使用的 `Moongate-macOS-v1.0.0-beta.1.zip`，上传到对应 GitHub Release 后，再用 `./make-appcast.sh` 写入签名后的 `docs/appcast.xml`。`./make-dmg.sh` 仍保留为手动拖拽安装包。

### Windows

```sh
./build-windows.sh
```

产出 `Moongate-Windows-Setup-v1.0.0-beta.1.exe`（附 `.sha256`）。双击安装、无需管理员权限，首次启动自动下载 yt-dlp / ffmpeg / deno。详见 [docs/WINDOWS.zh-Hans.md](docs/WINDOWS.zh-Hans.md)。

## iPhone

手机端用来播放 Mac 上的视频：资料库、字幕和播放进度都在，在家在外都能看。它直接连到你的 Mac，视频都留在 Mac 上。手机端没有上架 App Store，需要自己构建安装。

**需要准备**

- 一台装有 Xcode 26 或更新版本的 Mac；一部 iOS 26 或更新版本的 iPhone，和一根数据线。
- 一个 Apple ID，在 Xcode › 设置 › 账户 里添加。免费账号就能用，但 App 7 天后会打不开，要重新安装；加入付费的 Apple Developer Program 后一年有效。

**步骤**

1. 用 Xcode 打开 `companion/iOS/MoongateCompanion.xcodeproj`。第一次打开时 Xcode 会下载一个依赖包（iroh），等它下完。
2. 选中 MoongateCompanion 这个 target › Signing & Capabilities：Team 选你自己的，Bundle Identifier 改成你自己的，比如 `com.yourname.moongate`。工程里原来那个属于别的开发者团队，用不了。
3. 用数据线连上 iPhone 并解锁，在窗口顶部把运行目标选成这部手机，点运行（⌘R）。
4. 如果手机提示要打开开发者模式：设置 › 隐私与安全性 › 开发者模式，打开后手机会重启。重启后再点一次运行。
5. 第一次打开前要先信任开发者：设置 › 通用 › VPN与设备管理 › 你的 Apple ID › 信任。
6. 在 Mac 上打开月之门，点首页工具栏的手机图标，用手机上的月之门扫码。允许使用相机；允许访问本地网络，同一 Wi-Fi 下播放会更快。

配对过的手机会列在同一个弹出面板里，也在 设置 › 账号 › iPhone 里，可以在那里移除。

**常见问题**

- **用了一周打不开了。** 免费 Apple ID 的签名只有 7 天。连上手机，在 Xcode 里再点一次运行就好。
- **Xcode 说开发者模式没开，或者找不到手机。** 按第 4 步打开开发者模式；解锁手机，在"要信任此电脑吗？"的提示里点信任。
- **扫码后连不上，或者手机找不到 Mac。** 两台都要联网；Mac 上的月之门要开着，Mac 不能睡眠（笔记本合盖会睡眠）。任意一端开着代理或 VPN，都可能让连接变慢或连不上，可以先关掉试一次。二维码 10 分钟内有效，过期了就重新生成。
- **Xcode 构建卡住不动。** 不要把仓库放在 iCloud 同步的文件夹里（iCloud 云盘同步"桌面"和"文稿"时，这两个文件夹也算）。

## 翻译服务

在设置里选一种：

- **Apple 翻译**（仅 macOS）— 系统翻译框架，无需地址和凭证；设置里显示它是否可用，缺语言包时可以直接打开系统设置去下载。
- **Anthropic 兼容** — Anthropic 官方 API、公司 Claude 网关，或把 Anthropic 协议映射到其他模型的网关。
- **OpenAI 兼容** — 地址填 `https://api.openai.com`，凭证填 OpenAI API key。

API 服务填地址、模型名和凭证；凭证存在钥匙串里。

## 命令行

发布命令名是 `moongate-cli`；SwiftPM target 源码位于 `Sources/moongate-cli/`。

`run` 走和 App 相同的流程（下载 → 识别或选字幕 → 翻译 → 压字幕），设置、任务记录、下载组件和产出都放在 `--state-dir` 指定的目录里，不往 App 自己的资料文件夹里写东西（加 `--allow-paid` 时会从钥匙串读 API 密钥）：

```sh
swift run --scratch-path ~/Library/Caches/vdl-build moongate-cli run <链接或本地视频> \
    --state-dir <目录> [--choice video|subtitles|burn] [--translate <语言>|--no-translate] [--allow-paid] [--dry-run]
swift run --scratch-path ~/Library/Caches/vdl-build moongate-cli run --resume <任务ID> --state-dir <目录>
```

- 会产生费用的步骤（云端识别、大模型翻译）不加 `--allow-paid` 不运行。
- 链接只用 `--state-dir/cookies/<站点>.txt` 里的登录信息。
- 按 Ctrl-C 会取消任务并停掉它启动的子进程；被强制结束后用 `--resume` 接着做。

单步命令仍可用：

```sh
swift run --scratch-path ~/Library/Caches/vdl-build moongate-cli resolve <url>
swift run --scratch-path ~/Library/Caches/vdl-build moongate-cli analyze <url>
swift run --scratch-path ~/Library/Caches/vdl-build moongate-cli download <url> \
    --video-id <id> --format <formatID> [--subs en] [--auto-subs zh-Hans] [--dest <路径>]
```

完整用法见 `moongate-cli` 不带参数时的输出。

## 平台支持

macOS 与 Windows 是发布中的原生 App。iOS 与 Android 仍是开发中的面，**不**属于当前发布矩阵——不要把源码边界测试或本地烟测当作移动端发布就绪。播放 Mac 资料库的 iPhone 手机端需要自己构建安装，见 [iPhone](#iphone)。

## 已知限制

- 没装 Homebrew 的 Mac 要先装 ffmpeg 才能下载，要把字幕压进画面还得装 `ffmpeg-full`。
- macOS 首次写入 `~/Downloads` 会弹一次系统授权，允许即可。
- 仅下载你有权访问的公开视频；不绕过任何 DRM 或付费墙。
- 没有 Apple Developer Program 签名和公证：本机 `./build.sh` 安装时用这台 Mac 上的 Apple Development 证书签名（没有证书就用临时签名），打包给别人的 ZIP / DMG 是临时签名，首次启动可能需要手动确认。

## 许可

MIT
