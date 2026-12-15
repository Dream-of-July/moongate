# iPhone 端：每个界面元素为什么在那里

七月问"为什么有这个、为什么放这、为什么长这样"时从这里回答。由各块实现者在 12-14 写下，原文保留（英文）；界面改动时同步更新。


## 播放器

**竖屏**
- 顶栏“向下箭头”（关闭）：随时都能退出，不用先点画面。向下箭头和下滑关闭是一个意思，跟 Apple Music 一样。
- 顶栏“画中画”：系统播放器的惯例。设备不支持时不显示。
- 顶栏“全屏”：锁了方向的人也能进全屏。放在顶栏而不放在画面角上，是为了让画面干净，字幕也不会被按钮挡住。
- 标题（两行）和站点（一行灰字）：说明在看什么、来自哪里，像 Music 的歌名和歌手。不放时长和字幕语言，因为进度条和字幕切换已经表达了这两样。
- 进度条：拖动时变粗并有轻触感，下面是已播和“−剩余”，照 TV App 的样子。
- 后退 10 秒 / 播放·暂停 / 前进 10 秒：跟系统播放器同样的步长，中间的播放键最大。
- 字幕分段切换（双语 / 日语 / 中文 / 关闭）：七月要的“不全屏也能直接改字幕”，一下就能切，按语言命名跟 Apple TV 一样。没有字幕时不显示。
- “Aa”圆钮：字号和播放速度不常改，收在后面一层。用拉丁字母 Aa（跟“图书”App 一样），因为系统的字号图标在中文下会显示成“大小”。视频没有字幕时，这个按钮换成速度表图标，里面只有速度。
- 滚动字幕：像 Music 的歌词，正在说的那句最亮、稍大，其它变暗；点一句就跳过去，有轻触感；手动滑开就不再自动跟随。原文在上、译文在下，跟 Music 显示歌词翻译的方式一致。
- “回到当前”：只在滑开以后出现，点一下回到正在说的那句。
- “接下来”：没有字幕或字幕关了的时候，下面不留空，最多列 6 个能播的视频：看了一半的在前，然后是最新没看过的；点一下直接换着播。
- 模糊封面背景：让页面有这个视频的颜色，像 Music 的“正在播放”。

**横屏**
- 关闭和标题：在全屏里也能一眼知道在看什么，一下就能退出。
- 画中画：跟竖屏同一个开关。
- 后退 / 播放 / 前进：放在屏幕中间，大小 34/52/34，跟系统一样。加载时播放键变成转圈，不和它叠在一起。
- 字幕气泡：右下角，跟 Apple TV 的位置一样，一个菜单里有字幕、字号、播放速度三项，菜单顺序固定。
- 退出全屏：在气泡旁边，不用转手机也能回竖屏。
- 底部整条进度条：横屏最宽的地方留给拖动。
- 上下渐暗：让白色按钮在亮的画面上也看得清。
- 控件 3.5 秒后自动隐藏：看视频时画面不被挡；开着旁白时不隐藏。
- 双指捏合在“适应 / 填满”之间切换：系统手势。
- 画面上的字幕：最小 16/13 点，留在看得到的画面里，离底部至少 16 点；控件出现时字幕自动往上让。

**两个方向都有**
- 双击左半边或右半边快退 / 快进 10 秒，并闪一下提示：跟系统播放器一样。
- 转圈：等超过 0.4 秒才出现，一开播的短暂等待不会闪。
- 失败提示：画面变暗，一句话加“重试”。之前已经先悄悄重连过一次，所以只有真的不行才打扰人。
- 加载时显示封面：第一帧出来之前不是一块黑屏。
- “正在画中画播放”：说明画面为什么是黑的。
- 页面一直是深色：跟 Apple TV 和 Infuse 的播放器一样。


## 配对与 Mac 状态

- **`iOS/MoongateCompanion/Views/MacStatus.swift`**: rewritten (details in the rationale below).
- **`Sources/MoongateRemoteKit/RemoteClient.swift`**
  - `connect` races the ticket and discovery attempts with one 8 s cap. The signature is the same; only the default timeout went from 15 to 8. A connection that arrives late is closed.
  - Additive: `hello(_:within:)` and `withHardDeadline`.

## Audit items
- **Done:** all of Pairing (P0 camera permission, ScrollView, PasteButton, rescanning, start once on screen), all AppModel connection items, the two Stores items, and the pairing strings.
- **Rescanning the same code:** a code counts each time it comes into view, or when tapped. I did not auto-retry a code that stays in frame, because that would loop the error message.
- **Skipped, not my files:**
  - `MainTabs.swift` Home empty state still shows a fixed description instead of the `.offline(reason)` text, so the "update the phone" case reads as a generic offline there.
  - `App.swift` `onOpenURL` while already paired: failures go to `pairingMessage`, which no main screen shows.
  - Compact-height two-column pairing layout: browse screens are portrait only now.
  - Per-chunk stall timeout in `LoopbackBridge` / `RemoteClient.read`: player territory.

## Things the lead should know
- **`withDeadline` in Transport.swift does not actually time out iroh calls.** The generated iroh binding has no cancellation handler, and a structured task group waits for its body before returning. That is why I added `withHardDeadline` and used it for connect, hello, pair and unpair. Every other call (`library`, `cover`, `subtitles`, `read`, `add`…) still uses the soft one and can hang longer than its stated timeout on a stalled link. Whoever owns Transport.swift could make `withDeadline` call `withHardDeadline`.
- **`describe` now hides the Mac's specific reasons, as instructed.** In the add flow, `.badRequest` (for example "一次最多添加 50 个链接") becomes "这次没成功，请再试一次". If the add screens need the specific reason, they should handle those codes themselves or the lead should relax the rule for that case.
- **`macNeedsUpdate` is true whenever the Mac lacks any `HostCapability`.** The dev host, or a Mac host that does not yet advertise all six, will show "请更新 Mac 上的月之门" in the Mac sheet.
- A newer Mac that sends an unknown capability fails decoding as `badReply`, which reads "请把手机和 Mac 上的月之门都更新到最新". A tolerant decoder in Messages.swift would let the proper "update the phone" path run.

## Build
- iOS build, last line: `** BUILD SUCCEEDED **`. No errors in files I don't own.
- `swift test`: `Executed 36 tests, with 0 failures`.

## Needed from other workstreams
- Nothing is required for my work to function. `LoopbackBridge.restartIfNeeded()` already exists and is called.
- Optional: the Home and Activity empty states could show `model.isRetrying` or the offline reason.

## RATIONALE

**Pairing screen**
- **Glyph `laptopcomputer.and.iphone`, tinted, 52 pt:** says without words what is being joined. It is a system symbol, so it matches the rest of iOS; I did not use the app icon because the `.icon` asset cannot be drawn as an image in-app.
- **Title "连接你的 Mac":** the one thing this screen is for, in large title like Apple onboarding.
- **One instruction line, "在 Mac 的月之门里打开 设置 › iPhone，扫描那里的二维码":** the only thing a person cannot guess is where the code is. If the Mac removed this phone, the same line says so first.
- **Square viewfinder, 300 pt, 28 pt corners, directly under the text:** the camera is the primary action, so it is live as soon as permission exists and no "start scanning" button is needed. The system highlights the code.
- **Spinner over a dimmed viewfinder while pairing:** feedback sits where the eyes already are.
- **Permission-denied state:** stock `ContentUnavailableView` in the viewfinder's place with "需要相机权限来扫码" and one "打开设置" button, the only prominent button on the screen.
- **Red message line under the viewfinder:** one sentence, shown only after a failure.
- **System `PasteButton`, capsule, at the bottom:** the fallback when the camera cannot be used. It is the system control, so there is no paste prompt, it disables itself when the clipboard has no text, and its label is the system's "粘贴". It is last and small because it is secondary.
- **ScrollView that bounces only when needed:** large text never clips.

**Toolbar Mac button**
- **Laptop symbol at top trailing:** the Mac is the source of everything on screen, so its state is always one glance away. Tapping opens the Mac sheet.
- **Symbol changes to `laptopcomputer.slash` when away:** state is readable without colour.
- **Dot, green when connected and orange while connecting, none when away:** the slash already says "away", so a grey dot would be redundant.
- **VoiceOver:** label "Mac", value "已连接 / 正在连接 / 未连接".

**Offline notice**
- **Single glass capsule under the navigation bar:** the library below is a cached copy, and the person should know before tapping play. Glass because it is a control layer, not content.
- **Whole capsule is the button:** a 44 pt target instead of a small inner button.
- **Left: slashed laptop + "Mac 未连接":** same symbol as the toolbar, three words.
- **Right: "重试" in tint, or a small spinner while a background retry runs:** shows that the app is already trying. In the "update the phone" case the text says that and "重试" is hidden, because retrying cannot help.

**Mac sheet**
- **Medium detent, stock inset `List`:** looks like a system device sheet (Bluetooth / AirPods detail) and has room for large text, unlike the old fixed height.
- **Navigation title = the Mac's name:** answers "which Mac" without a custom header.
- **Status row (symbol + one sentence):** "已连接", "连接较慢", "正在连接…", or the real offline reason in plain words. A spinner sits at the trailing edge while connecting or retrying.
- **"重新连接" row:** shown only when not connected, directly under the reason it addresses.
- **Section footer, at most one line:** "Mac 和手机连同一个 Wi-Fi 会更快" on a slow path, or "请更新 Mac 上的月之门". It is absent when there is nothing to do.
- **"解除配对" in its own section, red:** destructive and rare, so it is separated. It asks for confirmation in a system dialog, then shows a spinner in the row and the sheet closes itself; the sheet cannot be swiped away meanwhile.
- **System close button (X) at top trailing:** standard iOS 26 sheet dismissal with no extra word on screen.


## 首页、资料库、搜索

**Tab bar**
- 首页 / 资料库 / 搜索 → three jobs: pick up where you left off, find a known video, look something up. Stock `TabView` with the system search tab; it shrinks on scroll so pictures get the screen.
- Task bar above the tabs → progress is visible from any tab without a fourth tab.

**Toolbar (首页, 资料库)**
- "+" → the one way to send a new link to the Mac; top right where iOS puts "new". Hidden when the Mac cannot take links, so it is never a dead button.
- Mac icon → the single place that says whether the Mac is there. It has its own capsule because it is status, not an action on videos.
- Offline line under the bar → appears only when offline and something is cached, so a person knows why Play is greyed.

**Home**
- Hero → answers "what do I watch now" with one video and one button. The picture is shown whole because covers carry text. The blurred copy behind ties it to the page instead of sitting as a box.
- Title and grey line (站点 · 时长 · 字幕) → enough to recognise the video and know how long it is; nothing else.
- Play button → the only tinted button on the page. It reads 继续播放 with the time left when there is a resume point, because that is the decision being made.
- "Mac 未连接" under Play → explains a disabled button in three words.
- Round "i" button → the visible way to the detail page; glass because it is a control over content.
- 继续观看 → unfinished videos, most recent first; the grey line says how much is left.
- 正在处理 → what the Mac is working on, with a status word and progress on the picture, so nobody opens the Mac to check.
- 最近添加 → the newest 12, the default way to browse.
- 置顶, tag shelves → only with 3 or more videos; a one-card shelf is clutter.
- Shelf title with chevron → the title is the button to the full list; no separate "查看全部" text.
- No page title when the hero shows → the hero is the title.

**Card**
- 16:9 picture → the cover as made, never cropped.
- Two-line title, one grey line → two lines fit most titles; space is reserved so rows stay level.
- White line at the bottom of the picture → how far watched (or how far the Mac is), on a dark fade so it shows on bright covers.
- 1.75 cards per row → the cut-off card shows the row scrolls, with no arrows or dots.
- Long-press menu → 播放, 从头播放 (only with a resume point), 标为已看 / 标为未看, 从继续观看中移除 (only on that shelf), 查看详情. Play items are hidden for videos that cannot play, so nothing in the menu can fail.
- Press shrink and zoom into detail → the page grows out of the card that was touched; with Reduce Motion the card dims instead of shrinking.

**资料库**
- Two-column grid → large enough to read cover text, dense enough to scan.
- 今天 / 本周 / 本月 / 更早 headings → shown only when sorted by date and more than one group exists.
- One filter-and-sort menu → two system pickers in one place. The icon fills while a filter is on, so a short list explains itself.
- "没有…的视频" plus 清除筛选 → one line, one way out.

**搜索**
- Prompt 搜索视频 → says what is searched.
- 最近添加 before typing → something to tap instead of an empty page.
- "没有找到“…”" → one line, in Chinese rather than the system's possibly English text.

**Empty states (all tabs)**
- 正在连接 Mac (spinner), Mac 未连接 with 重试, 还没有视频 with 添加视频 → one line and at most one action each, using the system's `ContentUnavailableView`.


## 详情页

- **Blurred dark backdrop behind the artwork** → lets the cover sit whole at 16:9 without a hard edge under the navigation bar. It is dark only there so the cover reads like a screen; it fades so the page below stays the system background.
- **Artwork, full width, uncropped** → the one thing that identifies the video. Thumbnails often carry burned-in text, so cropping would cut words.
- **Title (title2 bold, up to 3 lines, leading)** → confirms what you opened. Video titles are long, and three lines avoid truncating most of them.
- **Info line (站点 · 时长 · 添加日期)** → the three facts people use to recognise a video and decide whether they have time for it. Secondary colour so it never competes with the title.
- **Badges (at most 3, outlined capsules)** → what you get when you press Play: which subtitle languages, whether it is sharper than usual, whether on-screen text is translated. Outlined and small so they read as labels, not buttons.
- **Play button (the only tinted control, full width up to 360)** → the one thing most people come here to do. It says 继续播放 plus the time left when there is a resume point, so nobody has to guess where it will start.
- **Thin progress line under Play** → shows how far in you are at a glance. Stock ProgressView in a neutral tint, so it is not mistaken for a second control.
- **"…" menu (glass circle beside Play)** → holds the rare actions (从头播放, 标为已看 / 未看, 查看字幕全文) so they don't take screen space. It is a stock Menu in the place the TV app puts it.
- **Line under Play (cannot play / Mac 未连接 + 重试)** → appears only when Play is grey, says why in one sentence and offers the one useful action.
- **正在处理 card** → when the Mac is still working, this replaces guessing: the stage word, percent, time left, and the same controls as the task list. It is a plain filled card (no glass) because it is content.
- **信息 list** → for looking something up (来源, 时长, 添加时间, 字幕, 画质, 标签). Footnote size with stock LabeledContent rows and dividers; unknown rows are left out so there are no blanks.
- **更多视频 shelf** → gives the page somewhere to go next, as in the TV app. Same site first because that is the most likely next pick; it is hidden when there is nothing to show.
- **Transcript sheet (medium / large detents, behind the menu)** → 七月 asked for the text to stay off the page. As a sheet it can be skimmed at half height, and tapping a line plays from there.
- **Time column in the transcript** → tells you where a line sits. Monospaced digits and a fixed minimum width keep the text column aligned.
- **"这个视频已不在 Mac 上"** → stock ContentUnavailableView for the case where the video was deleted while the page was open.


## 添加视频与进度

**添加视频（半屏面板）**
- **右上角"+"**：加视频是仅次于播放的动作，放在每页都在的位置；Mac 不能接收时不显示。
- **系统粘贴按钮**：剪贴板里有链接时才出现，用系统控件就不会弹"允许粘贴"。
- **链接输入框 + 每条链接一行**：一眼确认认出了几条、来自哪个站；认不出的只在底部说一句。
- **字幕三选一（分段控件）**：唯一必须做的决定，默认用 Mac 上次的选择，所以多数时候不用碰。
- **"更多选项"收起**：画质、翻译语言、压进画面是少数人才改的，不该占首屏。
- **"发送到 Mac"**：唯一的主按钮，说清楚东西去哪。
- **付费单独一页**：花钱必须是独立的一次点击；列出步骤和服务商，旁边给不花钱的出路。

**进度**
- **标签栏上方的一条**：有任务时才出现，不占页面；封面、标题、状态、圆环，点开看全部。
- **列表每行**：封面认视频，一行状态说到哪一步、还剩多久，进度条只在真的在动时出现。
- **暂停、取消两个圆按钮**：只显示 Mac 允许的动作；取消要再确认，因为会丢已下载的部分。
- **需要你处理的排最前、用橙色**：这是唯一需要人回来的情况。
- **"确认付费"独立于"继续"**：继续和重试永远不算同意付费。
