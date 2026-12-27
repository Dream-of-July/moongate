import MoongateCore
import SwiftUI

struct ImportReceiptSheet: View {
    let receipt: MacImportReceipt
    let close: () -> Void
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(receipt.summary(language: localizer.resolved))
                .font(.title3.bold())
                .accessibilityAddTraits(.isHeader)
                .fixedSize(horizontal: false, vertical: true)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let fallback = receipt.fallbackMessageKey {
                        Text(localizer.t(fallback))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(receipt.failures, id: \.position) { failure in
                        if failure.position != receipt.failures.first?.position { Divider() }
                        failureRow(failure)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 12)
            }
            .defaultScrollAnchor(.top)

            HStack {
                Spacer()
                Button(localizer.t(L.Common.close), action: close)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(minWidth: 360, idealWidth: 520, minHeight: 240, idealHeight: 390)
        .onExitCommand(perform: close)
    }

    private func failureRow(_ failure: MacImportReceipt.Failure) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(localizer.t(L.Import.receiptFilePosition, failure.position))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            Text(verbatim: failure.name.isEmpty ? localizer.t(L.Import.unnamedFile) : failure.name)
                .font(.body.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Text(localizer.t(failure.reason.messageKey))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}
