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
                Image(systemName: "laptopcomputer")
                    .overlay(alignment: .bottomTrailing) {
                        Circle()
                            .fill(dotColor)
                            .frame(width: 7, height: 7)
                            .offset(x: 3, y: 2)
                    }
            }
            .accessibilityLabel(accessibilityText)
        }
    }

    private var dotColor: Color {
        switch model.link {
        case .online: return .green
        case .connecting: return .orange
        case .offline, .unpaired: return .gray
        }
    }

    private var accessibilityText: String {
        switch model.link {
        case .online: return "Mac 已连接"
        case .connecting: return "正在连接 Mac"
        case .offline, .unpaired: return "Mac 不在线"
        }
    }
}

/// One line at the top when the Mac cannot be reached; the cached library
/// stays browsable under it.
struct OfflineNotice: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if case .offline = model.link {
            HStack(spacing: 10) {
                Image(systemName: "wifi.slash")
                Text("Mac 未连接").lineLimit(1)
                Spacer(minLength: 4)
                Button("重试") { model.connect() }
                    .buttonStyle(.glass)
                    .controlSize(.small)
            }
            .font(.footnote)
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .padding(.vertical, 8)
            .glassEffect(.regular, in: .capsule)
            .padding(.horizontal, 16)
            .padding(.bottom, 4)
        }
    }
}

/// The paired Mac, in plain words: is it there, and a way out.
struct MacSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var confirmForget = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 22) {
                VStack(spacing: 10) {
                    Image(systemName: "laptopcomputer")
                        .font(.system(size: 52, weight: .light))
                        .foregroundStyle(.secondary)
                    Text(model.pairing?.hostName ?? "Mac")
                        .font(.title2.bold())
                    HStack(spacing: 6) {
                        Circle().fill(dotColor).frame(width: 8, height: 8)
                        Text(stateText)
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    if model.route?.kind == .relay, model.isOnline {
                        Text("Mac 和手机连在同一个 Wi-Fi 时会更快。")
                            .font(.footnote)
                            .foregroundStyle(.tertiary)
                            .multilineTextAlignment(.center)
                    }
                }
                .padding(.top, 8)

                VStack(spacing: 10) {
                    if !model.isOnline {
                        Button { model.connect() } label: {
                            Text("重新连接").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glassProminent)
                        .controlSize(.large)
                        .disabled(model.link == .connecting)
                    }
                    Button(role: .destructive) { confirmForget = true } label: {
                        Text("解除配对").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glass)
                    .controlSize(.large)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 24)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .confirmationDialog("解除和这台 Mac 的配对？", isPresented: $confirmForget, titleVisibility: .visible) {
                Button("解除配对", role: .destructive) {
                    model.forgetMac()
                    dismiss()
                }
            } message: {
                Text("之后要再扫一次 Mac 上的二维码。")
            }
        }
        .presentationDetents([.height(360), .large])
    }

    private var dotColor: Color {
        switch model.link {
        case .online: return .green
        case .connecting: return .orange
        default: return .gray
        }
    }

    private var stateText: String {
        switch model.link {
        case .online: return model.route?.kind == .relay ? "已连接 · 较慢" : "已连接"
        case .connecting: return "正在连接…"
        case .offline: return "未连接"
        case .unpaired: return "未配对"
        }
    }
}
