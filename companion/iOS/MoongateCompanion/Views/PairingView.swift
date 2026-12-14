import AVFoundation
import MoongateRemoteCore
import SwiftUI
import UIKit
import VisionKit

/// The first screen: scan the code the Mac shows. One thing to do, and the
/// camera is already looking for it.
struct PairingView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    private enum Camera {
        /// Not asked yet, or the answer is on its way.
        case asking
        case ready
        case denied
        /// No camera this app may use (parental controls, or no scanner).
        case unavailable
    }

    @State private var camera = Camera.asking
    /// Said by this screen itself, about what was pasted.
    @State private var pasteMessage: String?

    private static let viewfinderRadius: CGFloat = 28
    private static let viewfinderWidth: CGFloat = 300

    var body: some View {
        ScrollView {
            VStack(spacing: Theme.sectionSpacing) {
                header
                viewfinder
                if let message = pasteMessage ?? model.pairingMessage {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // The system's own paste button reads the clipboard without
                // the "allow paste" prompt.
                PasteButton(payloadType: String.self) { strings in
                    Task { @MainActor in paste(strings) }
                }
                .labelStyle(.titleAndIcon)
                .buttonBorderShape(.capsule)
                .disabled(model.isPairing)
            }
            .padding(.horizontal, Theme.margin)
            .padding(.vertical, Theme.sectionSpacing)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .task { await prepareCamera() }
        .onChange(of: scenePhase) { _, phase in
            // Back from Settings with the camera switched on.
            if phase == .active, camera != .ready { Task { await prepareCamera() } }
        }
        .onChange(of: model.isPairing) { _, pairing in
            if pairing { pasteMessage = nil }
        }
        .onChange(of: model.pairingMessage) { _, message in
            if message != nil { pasteMessage = nil }
        }
    }

    private var header: some View {
        VStack(spacing: 12) {
            Image(systemName: "laptopcomputer.and.iphone")
                .font(.system(size: 52))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text("连接你的 Mac")
                .font(.largeTitle.bold())
                .multilineTextAlignment(.center)
            Text(model.wasForgotten
                ? "这台 Mac 已移除这部手机。在 Mac 的月之门里打开 设置 › iPhone，重新扫描二维码"
                : "在 Mac 的月之门里打开 设置 › iPhone，扫描那里的二维码")
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var viewfinder: some View {
        switch camera {
        case .ready:
            QRScanner(isPaused: model.isPairing) { model.pair(with: $0) }
                .frame(maxWidth: Self.viewfinderWidth)
                .aspectRatio(1, contentMode: .fit)
                .clipShape(.rect(cornerRadius: Self.viewfinderRadius))
                .overlay {
                    if model.isPairing {
                        RoundedRectangle(cornerRadius: Self.viewfinderRadius).fill(.black.opacity(0.45))
                        ProgressView()
                            .controlSize(.large)
                            .tint(.white)
                            .accessibilityLabel("正在配对")
                    }
                }
                .accessibilityLabel("二维码扫描框")
        case .asking:
            placeholder { ProgressView() }
        case .denied:
            placeholder {
                ContentUnavailableView {
                    Label("需要相机权限来扫码", systemImage: "camera")
                } actions: {
                    Button("打开设置") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                    .buttonStyle(.glassProminent)
                }
            }
        case .unavailable:
            placeholder {
                ContentUnavailableView("这部手机现在不能扫码", systemImage: "qrcode.viewfinder")
            }
        }
    }

    /// Holds the viewfinder's place, and grows when large text needs room.
    private func placeholder(@ViewBuilder _ content: () -> some View) -> some View {
        content()
            .frame(maxWidth: Self.viewfinderWidth, minHeight: Self.viewfinderWidth)
            .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: Self.viewfinderRadius))
    }

    /// Asks for the camera on a fresh install: the scanner reports itself
    /// unavailable until the person has said yes.
    private func prepareCamera() async {
        guard DataScannerViewController.isSupported else {
            camera = .unavailable
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            camera = !granted ? .denied : (DataScannerViewController.isAvailable ? .ready : .unavailable)
        case .authorized:
            camera = DataScannerViewController.isAvailable ? .ready : .unavailable
        case .denied:
            camera = .denied
        case .restricted:
            camera = .unavailable
        @unknown default:
            camera = .unavailable
        }
    }

    private func paste(_ strings: [String]) {
        let candidates = strings.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let link = candidates.first(where: { PairingInvite(url: $0) != nil }) else {
            pasteMessage = "剪贴板里没有配对链接"
            return
        }
        pasteMessage = nil
        model.pair(with: link)
    }
}

/// The camera, looking for a Moongate pairing code.
private struct QRScanner: UIViewControllerRepresentable {
    /// A pairing is under way: codes are ignored until it ends.
    let isPaused: Bool
    let onFound: (String) -> Void

    func makeUIViewController(context: Context) -> ScannerHost {
        let host = ScannerHost()
        host.scanner.delegate = context.coordinator
        return host
    }

    func updateUIViewController(_ host: ScannerHost, context: Context) {
        context.coordinator.isPaused = isPaused
        context.coordinator.onFound = onFound
    }

    func makeCoordinator() -> Coordinator { Coordinator(onFound: onFound) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        var onFound: (String) -> Void
        var isPaused = false
        private var lastRead = Date.distantPast
        init(onFound: @escaping (String) -> Void) { self.onFound = onFound }

        // A code counts each time it comes into view, so after a failure
        // the same code works again: aim at it once more, or tap it.
        func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            items.forEach(read)
        }

        func dataScanner(_ scanner: DataScannerViewController, didTapOn item: RecognizedItem) {
            read(item)
        }

        private func read(_ item: RecognizedItem) {
            guard !isPaused, case let .barcode(code) = item,
                  let text = code.payloadStringValue, text.hasPrefix("\(PairingInvite.scheme)://") else { return }
            // The scanner can report one code twice in a row.
            let now = Date()
            guard now.timeIntervalSince(lastRead) > 1 else { return }
            lastRead = now
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            onFound(text)
        }
    }
}

/// Starts the camera only once it is on screen, and stops it when it leaves:
/// a scanner started before it has a window may never begin.
private final class ScannerHost: UIViewController {
    let scanner = DataScannerViewController(
        recognizedDataTypes: [.barcode(symbologies: [.qr])],
        qualityLevel: .balanced,
        isHighlightingEnabled: true
    )

    override func viewDidLoad() {
        super.viewDidLoad()
        addChild(scanner)
        scanner.view.frame = view.bounds
        scanner.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(scanner.view)
        scanner.didMove(toParent: self)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        try? scanner.startScanning()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        scanner.stopScanning()
    }
}
