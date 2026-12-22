import AVFoundation
import MoongateRemoteCore
import SwiftUI
import UIKit
import VisionKit

/// Connect Mac: scan the code the Mac shows. One thing to do, and the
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
                if !model.isPairing, let message = pasteMessage ?? model.pairingMessage {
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
        .onAppear { model.setInlinePairingVisible(true) }
        .onDisappear { model.setInlinePairingVisible(false) }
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

    /// One sentence; the viewfinder under it is the instruction.
    private var header: some View {
        VStack(spacing: 8) {
            Text(model.wasForgotten ? "重新连接 Mac" : "连接你的 Mac")
                .font(.largeTitle.bold())
                .multilineTextAlignment(.center)
            Text("在 Mac 的月之门首页点 iPhone 按钮")
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var viewfinder: some View {
        switch (camera, model.isPairing) {
        case (.ready, _):
            QRScanner(isPaused: model.isPairing) { model.pair(with: $0) }
                .frame(maxWidth: Self.viewfinderWidth)
                .aspectRatio(1, contentMode: .fit)
                .clipShape(.rect(cornerRadius: Self.viewfinderRadius))
                .accessibilityLabel("二维码扫描框")
                .accessibilityHidden(model.isPairing)
                .overlay {
                    if model.isPairing {
                        RoundedRectangle(cornerRadius: Self.viewfinderRadius).fill(.black.opacity(0.45))
                        pairingProgress
                            .foregroundStyle(.white)
                            .tint(.white)
                    }
                }
        case (_, true):
            placeholder { pairingProgress }
        case (.asking, false):
            placeholder { ProgressView() }
        case (.denied, false):
            placeholder {
                ContentUnavailableView {
                    Label("允许使用相机后才能扫码", systemImage: "camera")
                } actions: {
                    Button("打开设置") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                    .primaryButton()
                }
            }
        case (.unavailable, false):
            placeholder {
                // Pasting is the only way in then, so it says what to paste;
                // "拷贝配对链接" is the Mac's own button.
                ContentUnavailableView(
                    "本机暂时无法扫码",
                    systemImage: "qrcode.viewfinder",
                    description: Text("在 Mac 上点“拷贝配对链接”，再点下面的粘贴")
                )
            }
        }
    }

    private var pairingProgress: some View {
        VStack(spacing: 10) {
            ProgressView()
                .controlSize(.large)
                .accessibilityHidden(true)
            Text("正在连接 Mac")
                .font(.callout)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding()
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("pairing.connecting")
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
        guard !model.isPairing else { return }
        guard let link = PairingInvite.firstPastedURL(in: strings) else {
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
