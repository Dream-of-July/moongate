import MoongateStream
import SwiftUI

struct WelcomeGuide: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var model
    let add: (() -> Void)?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    Image(systemName: "moon.stars.fill")
                        .font(.system(size: 56))
                        .symbolRenderingMode(.hierarchical)
                        .accessibilityHidden(true)
                        .padding(.bottom, 22)
                    Text("欢迎使用月之门")
                        .font(.largeTitle.bold())
                        .multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                    Text("从一个视频链接开始")
                        .font(.title3).foregroundStyle(.secondary).padding(.top, 6)
                    VStack(alignment: .leading, spacing: 25) {
                        step("link", "粘贴视频链接", "点首页右上角的 ＋，添加视频。")
                        step("captions.bubble", "选择字幕", "可看原文或用系统翻译。在线翻译会先确认费用。")
                        step("play.rectangle.on.rectangle", "在资料库播放", "在线观看无需配对。下载视频时再连接 Mac。")
                    }
                    .padding(.vertical, 36)
                }
                .frame(maxWidth: 470)
                .padding(.horizontal, 28)
                .padding(.top, 20)
                .frame(maxWidth: .infinity)
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if add != nil, let notice = model.externalFirstPairingFeedback.welcomeNotice {
                    ExternalFirstPairingNotice(notice: notice, onWelcome: true)
                        .id(notice.id)
                        .padding(.horizontal, 24)
                        .padding(.bottom, 8)
                }
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 14) {
                    if let add {
                        Button {
                            add()
                            dismiss()
                        } label: {
                            Text("添加第一个视频")
                                .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
                        }
                        .buttonStyle(.glassProminent).tint(.white).foregroundStyle(.black)
                    }
                    NavigationLink {
                        SubtitleServiceEditor { _ in }
                    } label: {
                        Label("设置在线翻译", systemImage: "key")
                            .font(.callout.weight(.medium))
                            .frame(minHeight: 44)
                    }
                }
                .padding(.top, 8)
                .frame(maxWidth: 450)
                .padding(.horizontal, 24)
                .padding(.bottom, 14)
                .frame(maxWidth: .infinity)
                .background(.bar)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(add == nil ? "关闭" : "跳过") { dismiss() }
                }
            }
        }
        .tint(.primary)
    }

    private func step(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 16) {
            Image(systemName: symbol).font(.title2).frame(width: 32, height: 28).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.headline)
                Text(detail).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
