# iPhone 端可行性研究（2026-12-14，只读调查）

## 第二版（12-14 晚，取代下文的 iCloud 和 Tailscale 路线）

七月不要 iCloud，也不要占用手机上 VPN 名额的方案。目标是像 ChatGPT、Claude Code、Remio 那样：扫一次码配对 Mac，之后在哪儿都能连上；手机发链接和要求，Mac 做完，手机上点开就能流式播放。

**它们是怎么连的（已查证）**
- **Claude Code 远程控制**：Mac 只向外连 Anthropic 的服务器，手机通过服务器转发；扫码配对，每台设备有自己的凭证。只有传输加密。来源：https://code.claude.com/docs/en/remote-control
- **ChatGPT / Codex**：Mac 向外连到 chatgpt.com 上的 WebSocket，每 10 秒发一次心跳，断了就重连；扫码配对。单条消息最多 100 MB，所以只传文字和截图，不传视频。来源：https://learn.chatgpt.com/docs/remote-connections.md 和 openai/codex 源码里的 remote_control 目录。
- **Remio**（Remio Remote Desktop，App Store id6759306575）：扫码或设备号加 PIN 配对；默认点对点直连，连不上时走加密中转；端到端加密；不需要账号。来源：https://www.remio.net
- **Remodex**（开源，Apache-2.0）：Mac 端的桥接程序向外连一个 WebSocket 中转，iPhone App 扫码配对。

这几个产品都只传消息，没有一个传大视频。所以我们的做法是：配对和控制学它们，视频另开一条通道。

**推荐方案**
- **通道**：用 iroh（n0-computer，MIT/Apache-2.0，有 Swift 版本）。两端各有一对永久密钥，手机按 Mac 的公钥去连：
  - 先尝试点对点直连。约九成网络能直连，手机流量和公司防火墙是常见的连不上的情况。
  - 连不上就走 443 端口的中转。中转只看得到加密后的数据。
  - 命令和视频都走这一条通道。
- **配对**：Mac 的设置里显示二维码，3 分钟内有效，只能用一次。手机扫码后两边显示同一个 6 位数，在 Mac 上点"配对"确认。不需要账号，服务器上什么都不存。
- **播放**：手机 App 里开一个本机的小桥接，把播放器的"读这一段"请求转成通道上的读取。我们的成品是 H.265 的 mp4，而且索引放在文件开头，可以直接拖动，不用转码。
- **手机端**：必须做原生 App，网页做不到扫码配对、钥匙串和这种流式播放。

**挑错者纠正后的要点**
- **付费**：在 App 里新添加的任务会立刻开始付费步骤，所以手机上"添加"本身就是付费操作。
  - 手机上的付费操作要用 Face ID 签名，Mac 端核对签名；
  - Mac 端设一个开关（关 / 每次都问，默认 / 允许），外加每日上限；
  - 每笔付费都在 Mac 上弹通知；
  - 在等付费确认的任务，"继续"和"重试"一律拒绝。
- **中转**：n0 的免费公共中转只适合开发，没有保证，只支持最新版本，可能封掉滥用的 IP。
  - 开发阶段先用它；
  - 日常使用前换成自己的中转：一台香港、东京或新加坡的小服务器，配一个域名，只允许配对过的设备使用。
- **Mac 的密钥**：放在只有本人可读的文件里，不放钥匙串。我们的签名方式每次构建都会变，用钥匙串会在没人在 Mac 前时弹出授权框，服务就起不来。
- **能播什么**：只有压了字幕的任务才有成品视频。
  - 原片也要能播：手机先告诉 Mac 自己能解什么编码，Mac 按文件判断；
  - 不能播的提供"做一份手机版"；
  - 索引不在开头的文件先重新封装一次。
- **一直在线**：插着电时 Mac 不进入空闲睡眠；开机登录后自动启动。
  - 开了 FileVault 的 Mac 重启后要有人登录才能连上，手机上会显示"Mac 重启了，等待登录"。
- **代理**：手机和 Mac 上的代理可能把这条通道绕到国外，第一步要实测。中转服务器的域名可能要在代理里加一条直连规则。
- **其它安全**：
  - 只接受白名单里的视频网站；
  - 磁盘空间不够时拒绝；
  - 每日限量；
  - 每条远程命令记日志；
  - 不接受 0-RTT 重放。

**里程碑**
| 步骤 | 做什么 | 做完的标准 |
|---|---|---|
| M0 试验（2–3 天，决定做不做） | 确认 iroh 的 Swift 版本有双向流（没有就写一个很薄的 Rust 包装）；用七月真实的手机测网络组合（Wi-Fi 和流量 × 手机代理开关 × Mac 代理开关）；通过桥接播放 2 GB 的 H.265 文件和 AV1 原片；冷启动测试 | 拖动后约 2 秒内接着播；记录直连和中转各占多少、中转的速度 |
| M1 Mac 端核心 | 远程服务、文件密钥、配对界面、信任设备列表；付费开关和签名核对；拒绝继续或重试等付费的任务；网站白名单和限量；命令日志 | 没有有效签名的付费添加会被拒绝、撤销的设备连不上、0-RTT 被拒绝，都有测试 |
| M2 iPhone 最小版 | 配对；添加（付费选项需要 Face ID）；实时队列；资料库；播放；"做一份手机版" | 在手机上走完一次添加 → 完成 → 播放 |
| M3 一直在线 | 自己的中转；开机启动；插电时不睡；"视频好了"推送；分享菜单发链接 | 闲置一夜后 5 秒内连上；推送能收到；分享的链接不打开 App 也能到 Mac |
| M4 | 双语字幕层；播放位置同步；下载到手机（默认只用 Wi-Fi） | — |
| M5 可选 | 用流量时自动用手机版；有卡顿实测再做 HLS；用 AI 理解手机上输入的要求 | — |

**花费**
- 苹果开发者账号每年 99 美元。推送和免重装都需要它，免费账号每 7 天要重签一次。
- 中转：开发阶段免费；之后自己的服务器每月约 5–10 美元，加一个域名；或者用 n0 的托管中转，每月 19 美元，含 100 GB 流量，限速 5 MB/s，看 4K 不够。
- 不需要 iCloud、Tailscale 或 Cloudflare。

**还没验证的**
- iroh 的 Swift 版本有没有双向流；
- 中转端口；
- 代理下实际能不能直连；
- 用 Bark 发推送能不能直接打开 App。

调研原文（英文，含全部来源）：会话临时目录里的 `remote-pack.md`、`remote-synth.md`、`remote-critic.md`。

---

## M0 试验进展（12-14 傍晚，分支 claude/remote-m0）

**结论（到目前为止）**：iroh 的 Swift 版本够用，不需要自己包一层 Rust。Mac 和模拟器之间配对、连接、看 4K 视频、拖动都已经跑通。真手机上的网络组合还没测，要等七月在 Xcode 里登录 Apple ID。

**已确认的事实**
- iroh-ffi 1.2.0（MIT/Apache-2.0）自带预编译的 Swift 包，提供双向流、按 Mac 公钥连接、查看当前线路（直连或中转）和往返时间。要求 iOS 17.5、macOS 14.5 以上。
- 试验代码在 `spikes/remote-m0`：Mac 端是命令行程序，手机端是一个小 App。
  - 配对：扫二维码或打开配对链接。
  - 播放：手机本机开一个小网页服务，把播放器要的那一段数据通过 iroh 向 Mac 要。
  - 测试记录可以一键发回 Mac。
- 在 `~/Documents` 里构建 Xcode 工程会卡住：iCloud 同步占着文件锁。所以脚本先把代码复制到 `~/Library/Caches/m0-src` 再构建。

**实测（Mac 和同一台 Mac 上的模拟器，Wi-Fi，Mac 开着代理）**
- 首次连接先走中转，不到 1 秒（另一次约 5 秒）转成直连。
- 冷启动：从打开 App 到连上约 0.4 秒，连接本身 200–250 ms。
- 直连速度约 45 MB/s（发布版）。4K H.265 成品码率约 0.7 MB/s，余量很大。
- 3 GB 的 4K H.265 成品：
  - 开始播放用 1.2 秒；
  - 拖到 10%、50%、90%、随机位置，约 0.2 秒接着播。
- 4K AV1 原片：模拟器有声音没画面，因为模拟器解不了 AV1。真机（A17 Pro 以后的芯片有 AV1 硬解）还要测。
- 播放器拖动时会丢弃正在读的那一段，Mac 端随即停止发送，不浪费流量。

**已发现的风险**
- 中转服务器选了法兰克福。从这台 Mac 连各个公共中转，法兰克福只要 37 ms，这在物理上不可能，说明 Mac 上的代理（TUN 模式）接管了这条连接。
  - 推测：Mac 开着代理时，手机在外面用流量，大概率只能走中转，而且是经过代理绕到欧洲的中转。
  - 中转的实际速度还没测准。有一次中转阶段只有 0.5 MB/s，勉强够 4K 成品（0.7 MB/s），不够原片。
  - 这一项是真机测试的重点。不行的话，有两条路：自建香港、东京的中转，同时在代理里给中转域名加直连规则；或者在代理里给 iroh 的 UDP 直连放行。
- 免费开发者账号装的 App 7 天后要重装；收不到推送。M0 不受影响。

**接下来（真机，需要七月）**
1. Xcode › 设置 › 账户，登录 Apple ID（免费的就行）。
2. iPhone Air 已经和这台 Mac 配对，开发者模式也已打开。在 Mac 上运行 `spikes/remote-m0/run-on-phone.sh` 装上 App。第一次打开前，要在 iPhone 的 设置 › 通用 › VPN与设备管理 里信任开发者。
3. 用相机扫 Mac 上的二维码，配对。
4. 按下面 8 种组合，每种点一次"测速"，播放成品和原片各拖几下，再点"把记录发到 Mac"：Wi-Fi 或流量 × 手机代理开或关 × Mac 代理开或关。
5. 看 `reports.log` 和 `host.log`：直连占比、中转速度、拖动多久能接着播。

## 第一版（12-14 下午，iCloud 和 Tailscale 路线，已被第二版取代）

> 状态：研究结论。还没写代码。R1 及以后等七月回答"需要七月决定的"第 1、2 题后再开工，开工时另起执行计划。
> 研究方式：分四路查（以前的手机端代码、在手机上跑完整流程、GitHub 同类项目、苹果文档），合成一份推荐方案，再由挑错者逐条核对。
> 标记：【实】有来源或代码行；【推】推测，未验证。

## 结论

1. **在 iPhone 上跑同样的流程：不做。** 这条做不成产品。
2. **推荐：Mac 干活，手机当遥控器和播放器。** 手机上分享链接给 Mac，在手机上看进度、看 Mac 处理好的视频（带我们自己的双语字幕）。这和"在手机上远程用 Claude Code"是同一个思路。
3. **先便宜后贵，分三层，每层都能单独用：**
   - iCloud 收件箱和发件箱：不开服务，不碰网络；
   - Mac 自己提供的网页：在家里直接用，在外面走 Tailscale；
   - 原生 iPhone App：只在网页版确实不够用时才做。

## 一、为什么手机上跑不了完整流程

- 【实】iOS 不允许 App 启动别的程序。月之门现在调用的 yt-dlp、ffmpeg、语音识别都是作为独立程序启动的。
  - 代码位置：`Sources/MoongateCore/Components/ProcessRunner.swift`、`TaskControl.swift`；
  - `Pipeline/JobWriterLock.swift` 还用了 iOS 没有的 libproc；
  - 所以 MoongateCore 整体编不过 iOS。
- 【实】从 2025 年 11 月起，yt-dlp 下 YouTube 需要外部的 JavaScript 运行环境（Deno 或 Node），也是作为独立程序启动的（https://github.com/yt-dlp/yt-dlp/wiki/EJS）。唯一能在 App 内运行的替代是 WebKit 插件，只到 v0.1.1，没人证实在 iOS 上能用。
- 【实】App Store 审核规则 5.2.3 禁止从 YouTube 这类第三方来源下载媒体（https://developer.apple.com/app-store/review/guidelines/）。
- 【实】长时间后台任务（`BGContinuedProcessingTask`，iOS 26）有这些问题：
  - App 一被划掉就取消；
  - 锁屏后会冻住或失败，苹果承认是 bug，26.2 beta 3 仍有报告（https://developer.apple.com/forums/thread/796138）；
  - 后台用不了 GPU（https://developer.apple.com/forums/thread/816774）。
- 【实】手机上能做的部分：
  - 语音识别：`SpeechTranscriber`、WhisperKit；
  - 翻译：`TranslationSession`；
  - 画面文字识别：`RecognizeTextRequest`；
  - 压字幕：Core Animation 加导出。

  也就是说，只有"处理手机上已有的本地文件"可行，下载不可行。

**以前的教训**
- 2026 年 6 月做过 iOS 和 Android 两端，加上测试约 3 万行，从没在真机上跑过。
- 6 月 17 日在提交 `e695cc8` 中暂停并删除；12 月 12 日又在 `aa09ee9` 删掉了剩下的手机端类型。
- 根因：手机上只能下 HTTPS 直链，YouTube 和 B 站链接都进不来，产品没有真正的入口。
- 能捡回来的：
  - `IOSKeychainCredentialStore.swift`
  - 后台下载那一组（`IOSBackgroundURLSession*`、`BackgroundTransferRegistry`）

  用 `git show 'e695cc8^:<路径>'` 取回。

## 二、GitHub 上同类项目怎么做

| 项目 | 怎么连 | 配对和安全 | 借鉴什么 |
|---|---|---|---|
| Claude Code 远程控制（https://code.claude.com/docs/en/remote-control） | 电脑只向外连厂商服务器，不开入站端口；手机通过服务器转发 | 每台设备一个短期凭证，可撤销；只有传输加密，内容存在厂商服务器上 | 只向外连接、按设备撤销、扫码打开 |
| Happy（https://github.com/slopus/happy，MIT） | 两端都向外连中转服务器，中转只当"邮局"，暂存加密消息 | 扫码交换一次性公钥；端到端加密；中转可以自己搭 | 扫码配对、按游标补收断线期间的消息 |
| VibeTunnel（https://github.com/amantus-ai/vibetunnel，MIT） | Mac 菜单栏 App 加网页服务；家里走局域网，外面推荐 Tailscale | 多种登录方式，也有"不认证"模式（不该学） | Tailscale 作为外网通道，用 SSE 推送进度 |
| Jellyfin / Swiftfin、Infuse | 电脑当媒体服务器，手机直接播文件 | 用"快速连接"确认新设备 | 优先直接播放不转码，字幕自己画 |
| Plex | 连不上时走官方中转 | — | 中转只当限速的兜底（2 Mbps） |

**我们的条件**
- 【实】成品本来就是适合网络播放的 mp4：H.265，打了 `hvc1` 标签，索引放在文件开头。
  - 依据：`Transcoder.swift`、`Burner.swift` 里的 `+faststart`；
  - 所以可以按字节范围直接读取播放，不用实时转码。

## 三、挑错者纠正的、已采纳的

1. **路线太重。** 原方案一上来就做原生 App、自建 TLS 和配对、引入 SwiftNIO。对一个人用的 App 太重，改成下面的分层路线。
2. **VPN 名额冲突。**
   - 【实】iOS 同一时间只能开一个 VPN（https://tailscale.com/kb/1105/other-vpns）。
   - 这台 Mac 装了 Shadowrocket，手机上很可能也开着代理。
   - 开 Tailscale 就要先关代理，所以"在外面实时看"要做取舍。
3. **加链接必须走现有入口。**
   - 【实】`QueueManager.enqueue` 收的是已经解析好的视频信息；真正的"添加下载"入口是 `ViewModel.startNewDownloads(from:configuration:)`，它会解析、查重、选格式和字幕来源。
   - Mac 正在解析时，这个入口会返回"忙"。所以远程这边要有一个排队重试的小收件箱。
4. **付费确认不能借用"继续"。**
   - 【实】对等待付费确认的任务调用"继续"，就等于同意付费（`PipelineRunner.resume` 里先查 `awaitingPaidConfirmation`，有就走 `continueAfterConfirmation`）。
   - 手机端的"继续"在这种状态下必须拒绝，付费确认用单独的命令，命令里带上手机显示过的阶段和估价。
5. **手机能不能播要按每个文件判断。**
   - 【实】HDR 偏好下载合并出来的是 mkv（`Engine.swift`）。
   - 【推】原画质、指定格式这些选项可能直接拿到 VP9 视频或 Opus 音频。
   - 所以按容器和编码判断：手机能播的直接给；不能播的，提供"做一份手机版"，排进正常队列。
6. **服务只能放在 App 里。**
   - 【实】同一时间只有一个进程能跑任务：`JobStore.claimOwnership()` 对 `jobs.json.lock` 加了排他锁。
   - 【实】命令行工具不写资料库，用它会出现 App 里看不到的视频。
   - 【实】关掉窗口后 App 本来就不退出（`App.swift` 里的 `applicationShouldTerminateAfterLastWindowClosed` 返回 false）。

**安全要求（Mac 上的服务暴露在网络里）**
- 默认关闭。
- 只监听 127.0.0.1，外网由 Tailscale Serve 转进来。
- 每个请求都要长随机令牌。
- 检查 Host 和 Origin，防止 Mac 上打开的网页冒用本机服务。
- 媒体文件只按条目 id 在版本目录里解析，防止路径越权。
- 远程发来的付费步骤永远不自动批准。
- 只接受 http(s) 链接，防止让 Mac 去访问局域网地址。
- 每条远程命令都记日志。
- 需要在 Mac 上登录才能处理的任务（比如 B 站），手机上只显示"需要在 Mac 上处理"，不给会无限循环的重试按钮。
- 【推】Mac 是笔记本，合盖就会睡眠。在外面实时看，需要它开着盖、插着电放在家里。

## 四、分阶段路线

| 步骤 | 做什么 | 做完的标准 | 七月要做的 |
|---|---|---|---|
| R0 不用写代码 | 用"通用剪贴板"把链接粘到 Mac；在家打开文件共享（只共享月之门文件夹），用 VLC 或 Infuse 播放 | 在家用手机能播 | 可选：打开文件共享 |
| R1 小，不加依赖 | iCloud 收件箱：分享菜单里的快捷指令把链接存进 iCloud 的一个文件夹；Mac 监视它，通过 `startNewDownloads` 加入队列，付费步骤留着等确认。条目上加"发到 iPhone"，把压好字幕的 mp4 和字幕复制到 iCloud，用"文件"App 离线看。每条远程命令都记日志 | 手机上分享一个链接，几分钟内出现在 Mac 的队列；"发到 iPhone"的视频在手机上能播 | 建一个快捷指令（我写步骤）；确认 iCloud 空间够（4K 文件很大，免费只有 5 GB） |
| R2 | App 内置一个只监听本机的小网页服务，默认关闭：<br>- 资料库只读；<br>- 视频按字节范围读取（206 / `Content-Range` / `If-Range`）；<br>- 字幕 JSON 和 VTT；<br>- 用 SSE 推送队列事件；<br>- 按文件判断手机能不能播 | 用 `curl -r 0-1` 能拿到 206；4K H.265 在手机 Safari 里能拖动；路径越权、Host 和 Origin 检查都有测试 | 批准一个小依赖（如 FlyingFox），或者我用 NWListener 手写 |
| R3 | 网页播放器加双语字幕层；排队、暂停、取消、重试；单独的付费确认命令；选自带字幕还是 AI 翻译 | 在手机上走完一次添加 → 确认 → 完成 → 播放 | — |
| R4 | 在外面访问：用 `tailscale serve` 提供 HTTPS，只在自己的 Tailscale 内网，绝不开 Funnel | 用流量也能用（代理要先关）；写一页说明 VPN 取舍和合盖睡眠 | 装 Tailscale；接受切换代理，或者在外面只用 R1 |
| R5 真有需要再做 | 原生 iPhone App：共用的数据类型和字幕布局计算放进 `MoongateMobileCore`，离线后台下载，画中画也带字幕 | 网页版有一个影响日常使用的短板，并写明是什么 | 付费开发者账号（免费账号每 7 天要重装一次） |

**在 R5 之前不做：**
- Bonjour 和局域网权限弹窗；
- 自签证书和证书固定；
- 二维码配对协议；
- 签名的媒体链接；
- 引入 Hummingbird、NIOSSL；
- 单独的线上数据模型包。

## 五、需要七月决定的

1. **手机上的代理是不是一直要开？**
   - 是：在外面就用 R1，R4 可以不做。推荐这样。
   - 不是：R4 有用。
2. **先做到哪一步？** 建议先做 R1，再做 R2、R3；用一周后再决定 R4、R5。
3. **苹果开发者账号是付费的还是免费的？** 只影响 R5。
   - 【实】`build.sh` 用找到的最新一个 Apple Development 证书签名，装好的 App 带有团队 ID。
   - 但没查到是付费会员还是免费的个人团队，可以在 Xcode › 设置 › 账户里看。
4. **在外面实时看，能不能接受 Mac 开盖插电放在家里？**

## 六、还没验证的

- 只接受入站连接时，会不会触发局域网权限弹窗（TN3179 的页面没能打开）。
- iPhone Safari 全屏时用系统播放器，只显示 WebVTT 字幕，双语字幕要做成两行 VTT。
- Tailscale 在七月的网络下的连通性。
- 内嵌 TailscaleKit 能不能不占 VPN 名额。

## 来源

- 苹果：
  - App Store 审核规则 https://developer.apple.com/app-store/review/guidelines/
  - TN3179 https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy
  - TN3213 https://developer.apple.com/documentation/technotes/tn3213-moving-from-multipeer-connectivity-to-network-framework
  - CKSyncEngine https://developer.apple.com/documentation/cloudkit/cksyncengine-5sie5
  - 后台下载 https://developer.apple.com/documentation/foundation/downloading-files-in-the-background
  - RecognizeTextRequest https://developer.apple.com/documentation/vision/recognizetextrequest
  - TranslationSession https://developer.apple.com/documentation/translation/translationsession
- yt-dlp：https://github.com/yt-dlp/yt-dlp/wiki/EJS
- 同类项目：
  - https://code.claude.com/docs/en/remote-control
  - https://github.com/slopus/happy
  - https://happy.engineering/docs/how-it-works
  - https://github.com/amantus-ai/vibetunnel
  - https://github.com/jellyfin/Swiftfin
  - https://jellyfin.org/docs/general/server/quick-connect
- Tailscale：
  - https://tailscale.com/kb/1105/other-vpns
  - https://tailscale.com/kb/1153/enabling-https
  - https://tailscale.com/kb/1312/serve
- 旧代码：提交 `e695cc8`、`aa09ee9`、`9ec2f77`；归档计划在 `docs/exec-plans/archive/`。
