import SwiftUI

/// Attached to the current screen, not an alert underneath the Welcome sheet.
struct ExternalFirstPairingNotice: View {
    @Environment(AppModel.self) private var model
    @AccessibilityFocusState(for: .voiceOver) private var focused: Bool
    let notice: ExternalFirstPairingFeedback.Notice
    var onWelcome = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            VStack(alignment: .leading, spacing: 5) {
                Text("未能配对").font(.headline)
                Text(verbatim: notice.message).foregroundStyle(.secondary)
                Text("在 Mac 上打开配对二维码，再扫码或打开新链接。")
                    .foregroundStyle(.secondary)
            }
            .font(.callout)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("pairing.externalFailure")
            .accessibilityFocused($focused)

            Button("关闭提示") { model.dismissExternalFirstPairingNotice(id: notice.id) }
                .font(.callout.weight(.semibold))
                .frame(minHeight: 44)
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: .rect(cornerRadius: 16))
        .task(id: notice.id) {
            if model.claimExternalFirstPairingFocus(id: notice.id, onWelcome: onWelcome) { focused = true }
        }
    }
}
