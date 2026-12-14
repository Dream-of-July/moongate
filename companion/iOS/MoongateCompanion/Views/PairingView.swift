import SwiftUI
import UIKit
import VisionKit

struct PairingView: View {
    @Environment(AppModel.self) private var model
    @State private var scanning = QRScanner.available

    var body: some View {
        VStack(spacing: 24) {
            Spacer(minLength: 12)
            VStack(spacing: 10) {
                Image(systemName: "laptopcomputer.and.iphone")
                    .font(.system(size: 44, weight: .regular))
                    .foregroundStyle(.secondary)
                Text("连接你的 Mac")
                    .font(.largeTitle.bold())
                Text(model.wasForgotten ? "这台 Mac 已移除了这部手机，请重新配对。" : "在 Mac 上打开月之门的配对二维码，用这部手机扫一下。")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 32)

            Group {
                if scanning {
                    QRScanner { model.pair(with: $0) }
                } else {
                    Color(.secondarySystemBackground)
                        .overlay {
                            Image(systemName: "qrcode.viewfinder")
                                .font(.system(size: 56))
                                .foregroundStyle(.tertiary)
                        }
                }
            }
            .frame(maxWidth: 320)
            .aspectRatio(1, contentMode: .fit)
            .clipShape(.rect(cornerRadius: 28))
            .overlay {
                if model.isPairing {
                    RoundedRectangle(cornerRadius: 28).fill(.black.opacity(0.35))
                    ProgressView().controlSize(.large).tint(.white)
                }
            }
            .padding(.horizontal, 32)

            if let message = model.pairingMessage {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }

            Spacer()

            Button {
                if let text = UIPasteboard.general.string { model.pair(with: text) }
            } label: {
                Label("粘贴配对链接", systemImage: "doc.on.clipboard")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
            .controlSize(.large)
            .disabled(model.isPairing)
            .padding(.horizontal, 32)
            .padding(.bottom, 16)
        }
    }
}

struct QRScanner: UIViewControllerRepresentable {
    static var available: Bool { DataScannerViewController.isSupported && DataScannerViewController.isAvailable }
    let onFound: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let vc = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], qualityLevel: .balanced, isHighlightingEnabled: true)
        vc.delegate = context.coordinator
        try? vc.startScanning()
        return vc
    }

    func updateUIViewController(_ vc: DataScannerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(onFound: onFound) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let onFound: (String) -> Void
        private var last: String?
        init(onFound: @escaping (String) -> Void) { self.onFound = onFound }

        func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            for case let .barcode(code) in items {
                guard let text = code.payloadStringValue, text.hasPrefix("moongate://"), text != last else { continue }
                last = text
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                onFound(text)
            }
        }
    }
}
