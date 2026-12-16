import MoongateRemoteCore
import MoongateRemoteKit
import SwiftUI

/// Shared toolbar: the Mac's state; a menu with the host, how it is
/// connected and the two things one can do about it: reconnect while it is
/// away, and unpair, which sits alone at the bottom and asks first.
struct MacToolbar: ToolbarContent {
    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) { MacMenu() }
    }
}

private struct MacMenu: View {
    @Environment(AppModel.self) private var model
    @State private var confirmForget = false

    var body: some View {
        Menu {
            Section {
                // A menu row takes its first text as the title, the second
                // as the line under it, and the image as its icon.
                if isAway {
                    // The way back, with why it is needed under it.
                    Button { model.connect() } label: {
                        Text("重新连接")
                        Text(stateText)
                        Image(systemName: "arrow.clockwise")
                    }
                } else {
                    // A state, not an action. A greyed row read as
                    // "unavailable", so it is drawn like its neighbours and
                    // a tap leaves the menu open with nothing changed.
                    Button {} label: {
                        Text(stateText)
                        if let hint { Text(hint) }
                        Image(systemName: model.link == .connecting ? "ellipsis.circle" : "checkmark.circle")
                    }
                    .menuActionDismissBehavior(.disabled)
                }
            } header: {
                Text(model.pairing?.hostName ?? "Mac")
            }
            // Alone at the bottom, and it asks first.
            Section {
                Button("解除配对", systemImage: "minus.circle", role: .destructive) { confirmForget = true }
                    .disabled(model.isForgetting)
            }
        } label: {
            // Nothing extra while all is well; the shape changes when the
            // Mac is away, so the state never rests on colour alone.
            Image(systemName: isAway ? "laptopcomputer.slash" : "laptopcomputer")
                .overlay(alignment: .bottomTrailing) {
                    // Inside the symbol's own box: pushed past it, the dot
                    // sat on the rim of the glass circle.
                    if model.link == .connecting {
                        Circle()
                            .fill(.orange)
                            .frame(width: 7, height: 7)
                    }
                }
        }
        .accessibilityLabel("Mac")
        .accessibilityValue(stateText)
        .confirmationDialog("解除和这台 Mac 的配对？", isPresented: $confirmForget, titleVisibility: .visible) {
            Button("解除配对", role: .destructive) { model.forgetMac() }
        } message: {
            Text("之后要再扫一次 Mac 上的二维码。")
        }
    }

    private var isAway: Bool {
        switch model.link {
        case .offline, .unpaired: return true
        case .online, .connecting: return false
        }
    }

    private var stateText: String { model.macStateText }
    private var hint: String? { model.macHint }
}

/// One line at the top when the Mac cannot be reached; the cached library
/// stays browsable under it. The whole capsule is the retry button.
struct OfflineNotice: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if case .offline = model.link {
            // Retrying cannot help a phone app that is too old: then it is
            // only the sentence, not a button.
            Button { if model.canRetry { model.connect() } } label: {
                HStack(spacing: 10) {
                    Image(systemName: "laptopcomputer.slash")
                    // Two lines at the largest text sizes rather than "Mac 未…".
                    Text(model.offlineTitle)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    if model.isRetrying {
                        ProgressView()
                    } else if model.canRetry {
                        Text("重试").fontWeight(.semibold)
                    }
                }
                .font(.subheadline)
                .padding(.horizontal, 6)
                .frame(minHeight: 30)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.capsule)
            .allowsHitTesting(model.canRetry)
            .padding(.horizontal, Theme.margin)
            // The cards' own gap, so the first row does not touch it.
            .padding(.bottom, Theme.cardSpacing)
            .accessibilityLabel(model.offlineTitle)
            .accessibilityHint(model.canRetry ? "重试" : "")
            .accessibilityRemoveTraits(model.canRetry ? [] : .isButton)
        }
    }
}

/// Under a grey Play button: why it is grey, and the one thing to do about
/// it. Used where the top-of-page notice would cover a picture.
struct OfflineLine: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 6) {
            if model.link == .connecting {
                Text("正在连接 Mac…")
                    .foregroundStyle(.secondary)
            } else {
                Text(model.offlineTitle)
                    .foregroundStyle(.secondary)
                if model.isRetrying {
                    ProgressView().controlSize(.small)
                } else if model.canRetry {
                    Button("重试") { model.connect() }
                        .buttonStyle(.borderless)
                        .fontWeight(.semibold)
                        .foregroundStyle(.primary)
                        // 44 pt to tap without making the line taller.
                        .padding(.vertical, 13)
                        .padding(.horizontal, 8)
                        .contentShape(.rect)
                        .padding(.vertical, -13)
                        .padding(.horizontal, -8)
                }
            }
        }
        .font(.footnote)
    }
}

private extension AppModel {
    var macStateText: String {
        switch link {
        case .online: return route?.kind == .relay ? "连接较慢" : "已连接"
        case .connecting: return "正在连接…"
        case let .offline(reason): return reason
        case .unpaired: return "未配对"
        }
    }

    /// At most one extra line, and only when there is something to do.
    var macHint: String? {
        guard isOnline else { return nil }
        if macNeedsUpdate { return "请更新 Mac 上的月之门" }
        if route?.kind == .relay { return "Mac 和手机连同一个 Wi-Fi 会更快" }
        return nil
    }
}
