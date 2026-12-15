import MoongateRemoteCore
import MoongateRemoteKit
import SwiftUI

/// Shared toolbar: the Mac's state, which opens the device sheet.
struct MacToolbar: ToolbarContent {
    @Environment(AppModel.self) private var model
    @Binding var showingMac: Bool

    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button { showingMac = true } label: {
                // The shape changes with the state, not only the dot's
                // colour, for people who cannot tell the colours apart.
                Image(systemName: isAway ? "laptopcomputer.slash" : "laptopcomputer")
                    .overlay(alignment: .bottomTrailing) {
                        if let dotColor {
                            Circle()
                                .fill(dotColor)
                                .frame(width: 7, height: 7)
                                .offset(x: 3, y: 2)
                        }
                    }
            }
            .accessibilityLabel("Mac")
            .accessibilityValue(stateText)
        }
    }

    private var isAway: Bool {
        switch model.link {
        case .offline, .unpaired: return true
        case .online, .connecting: return false
        }
    }

    private var dotColor: Color? {
        switch model.link {
        case .online: return .green
        case .connecting: return .orange
        case .offline, .unpaired: return nil
        }
    }

    private var stateText: String {
        switch model.link {
        case .online: return "已连接"
        case .connecting: return "正在连接"
        case .offline, .unpaired: return "未连接"
        }
    }
}

/// One line at the top when the Mac cannot be reached; the cached library
/// stays browsable under it. The whole capsule is the retry button.
struct OfflineNotice: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if case .offline = model.link {
            Button { model.connect() } label: {
                HStack(spacing: 10) {
                    Image(systemName: "laptopcomputer.slash")
                    Text(model.phoneNeedsUpdate ? "请更新手机上的月之门" : "Mac 未连接")
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    if model.isRetrying {
                        ProgressView()
                    } else if !model.phoneNeedsUpdate {
                        Text("重试").foregroundStyle(.tint)
                    }
                }
                .font(.subheadline)
                .padding(.horizontal, 6)
                .frame(minHeight: 30)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.capsule)
            .padding(.horizontal, Theme.margin)
            .padding(.bottom, 4)
            .accessibilityLabel(model.phoneNeedsUpdate ? "请更新手机上的月之门" : "Mac 未连接")
            .accessibilityHint("重试")
        }
    }
}

/// The paired Mac, in plain words: is it there, why not, and a way out.
struct MacSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var confirmForget = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        Label(stateText, systemImage: model.isOnline ? "laptopcomputer" : "laptopcomputer.slash")
                        Spacer(minLength: 0)
                        if model.link == .connecting || model.isRetrying { ProgressView() }
                    }
                    if !model.isOnline {
                        Button("重新连接") { model.connect() }
                            .disabled(model.link == .connecting)
                    }
                } footer: {
                    if let hint { Text(hint) }
                }

                Section {
                    Button(role: .destructive) { confirmForget = true } label: {
                        HStack {
                            Text("解除配对")
                            Spacer(minLength: 0)
                            if model.isForgetting { ProgressView() }
                        }
                    }
                    .disabled(model.isForgetting)
                    .confirmationDialog("解除和这台 Mac 的配对？", isPresented: $confirmForget, titleVisibility: .visible) {
                        // The sheet stays up with a spinner until the Mac
                        // has been told, then closes.
                        Button("解除配对", role: .destructive) { model.forgetMac() }
                    } message: {
                        Text("之后要再扫一次 Mac 上的二维码。")
                    }
                }
            }
            .navigationTitle(model.pairing?.hostName ?? "Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .close) { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
        .interactiveDismissDisabled(model.isForgetting)
        .onChange(of: model.pairing == nil) { _, gone in
            if gone { dismiss() }
        }
    }

    private var stateText: String {
        switch model.link {
        case .online: return model.route?.kind == .relay ? "连接较慢" : "已连接"
        case .connecting: return "正在连接…"
        case let .offline(reason): return reason
        case .unpaired: return "未配对"
        }
    }

    /// At most one extra line, and only when there is something to do.
    private var hint: String? {
        guard model.isOnline else { return nil }
        if model.macNeedsUpdate { return "请更新 Mac 上的月之门" }
        if model.route?.kind == .relay { return "Mac 和手机连同一个 Wi-Fi 会更快" }
        return nil
    }
}
