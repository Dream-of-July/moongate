# 画中画里的字幕（Mac）

2026-12-15，1.0 前的打磨轮。

## 结论

1.0 的 Mac 播放器关掉画中画。所有文件都关，系统能解码的和 App 自己画的（AV1 软解）都一样。播放条上不再有画中画按钮。

七月的原话：画中画里确实没有字幕；能做就做完，做不了先关掉。下面说明为什么这一轮做不了，以后怎么做。

## 现状和原因

- 窗口里的字幕是 App 自己画的：一层 SwiftUI 盖在 `AVPlayerView.contentOverlayView` 上（`SubtitleOverlay.swift`）。描边、双语两行字号不同、颜色、名词注释、躲播放条，都靠这一层。
- 画中画是系统另开的小窗，只显示 AVPlayer 的画面，不显示 contentOverlayView，所以字幕不会跟过去。AVKit 也没有往画中画小窗里加自定义图层的接口（macOS 27.3 SDK 的 `AVPlayerView.h`、`AVPictureInPictureController.h`）。
- 想让画中画有字幕，只剩两条路，这一轮都不够稳：

### 路线 A：自己合成画面，交给画中画

用 `AVPictureInPictureController(contentSource: .init(sampleBufferDisplayLayer:playbackDelegate:))`（macOS 12 起可用）。用 `AVPlayerItemVideoOutput` 取每一帧，用 Core Image 把当前字幕画上去，塞进自己的 `AVSampleBufferDisplayLayer`。

做不了的地方：
- `AVPlayerView` 自带的画中画按钮只管它自己的画中画，管不到这个控制器。得在系统播放条外面另放一个按钮，和"系统组件优先"、"不打架"的要求冲突。
- 每帧都要拷贝和合成。4K60 和 HDR 很容易掉帧、丢 HDR 或者偏色，要专门处理 10-bit 和 EDR。
- 播放、暂停、拖动、倍速都要靠 playbackDelegate 和 timebase 自己同步，出错就是音画不同步。
- AV1 软解本来就是 App 自己出帧（`SoftwareVideoRenderer`），还得再接一遍。
- 这一轮不能启动 App 实测（打磨轮的规则），这种量级的改动没法不看效果就上 1.0。

### 路线 B：给播放器一条真正的字幕轨，让系统自己画

做法：生成 WebVTT 或 tx3g，用 HLS 封装（手机计划 C5 本来就要做 HLS + WebVTT），或者用 `AVMutableComposition` 拼进一条文字轨。AVKit 会自己画这条轨，画中画和 AirPlay 里也会显示。

做不了的地方：
- 【没验证】macOS 的画中画会不会显示这条轨。12-14 的设计文档（`docs/design/2026-12-14-appletv-style-plan.md` D6）也记成没试过。
- 要换掉播放器的 item。续播位置、HDR、AV1 软解的计时都挂在现在的 item 上，等于把窗口里的播放器也改了。
- 样式归系统字幕设置管，没有现在的描边，双语两行也没法用两种字号。
- 字幕方式、名词注释一变，或者翻译在播放中更新了，都要重新生成这条轨。

## 以后的做法（建议）

先做 B，只在画中画里打开这条轨：

1. 和手机 C5 共用一套 WebVTT 生成：一个 cue 一段。双语是原文、译文两行；名词注释跟着字幕方式走。生成是纯函数，要有测试：cue 怎么对上时间，模式怎么切，空 cue 怎么处理。
2. 窗口里照旧用自己画的字幕层。在 `AVPlayerViewPictureInPictureDelegate` 的 `playerViewWillStartPictureInPicture` 里选中这条字幕轨，在 `playerViewDidStopPictureInPicture` 里取消选中，窗口里就不会出现两份字幕。
3. 字幕方式或翻译变了，只重建字幕轨，不重建视频，续播位置不丢。
4. AV1 软解的文件继续不开画中画，系统那条路没有画面。

开工前先用一个 30 秒的 H.264 文件加一条手写 WebVTT，在 macOS 上实测画中画显不显示。不显示的话，B 就不能用，换 A，并且先决定那个画中画按钮放哪儿、怎么不和系统播放条打架。

## 重新打开画中画的验收标准

- 原文、译文、双语三种方式，在画中画里都显示，并且跟着切换。
- 暂停、拖动、倍速之后，字幕时间准（误差在一帧以内）。
- 窗口里的字幕样式、躲播放条的行为不变，没有双份字幕。
- HDR 文件画中画不偏色。AV1 软解文件没有画中画按钮。
- 4K60 播放时 CPU 占用和关着画中画时差不多。

## 回滚

`NativeVideoPlayer.configure` 里把 `allowsPictureInPicturePlayback` 改回 true，并在 `configureSoftwarePicture` 里恢复"软解时关、其他时开"的判断，测试 `testPictureInPictureIsOffForEveryFile` 跟着改回来。

## 手机

手机的画中画（`companion/iOS/MoongateCompanion/Player/PlayerController.swift`）也一样：软字幕是 SwiftUI 画的，进不了画中画，只有烧录版会带字幕。这一轮没改手机，要不要跟 Mac 一样，交给负责手机的那一组或七月决定。见 C5。

## 手机端（12-16）

手机播放器的字幕也是 App 自己画在画面上的一层，系统画中画小窗同样只显示视频（12-16 播放页大改时核实）。照七月的原话，1.0 的手机端也关掉画中画：`PlayerController.offersPictureInPicture = false`，不创建画中画控制器，"…"里没有画中画，离开 App 时也不会自动弹小窗。

重新打开的条件和上面一样：路线 B 的 WebVTT 字幕轨两端共用，在 iPhone 上实测小窗里显示字幕后，把这个开关改回 true。
