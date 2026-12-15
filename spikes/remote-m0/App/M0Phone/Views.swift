import AVKit
import Combine
import M0Kit
import SwiftUI
import VisionKit

struct ContentView: View {
    @EnvironmentObject var model: Model
    @State private var scanning = false

    var body: some View {
        NavigationStack {
            Group {
                if model.pairing == nil { pairView } else { mainList }
            }
            .navigationTitle("月之门 M0")
            .sheet(isPresented: $scanning) {
                QRScanner { text in
                    scanning = false
                    model.accept(pairingText: text)
                }
                .ignoresSafeArea()
            }
        }
    }

    private var pairView: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "qrcode.viewfinder").font(.system(size: 64)).foregroundStyle(.secondary)
            Text("扫 Mac 上的配对二维码").font(.title3)
            if QRScanner.available {
                Button("扫码") { scanning = true }.buttonStyle(.borderedProminent)
            }
            Button("从剪贴板粘贴配对链接") {
                model.accept(pairingText: UIPasteboard.general.string ?? "")
            }
            Text("也可以用相机 App 扫码。").font(.footnote).foregroundStyle(.secondary)
            Spacer()
            logList.frame(maxHeight: 160)
        }
        .padding()
    }

    private var mainList: some View {
        List {
            Section {
                LabeledContent("Mac", value: model.pairing?.host ?? "")
                LabeledContent("状态", value: phaseText)
                if let r = model.route {
                    LabeledContent("线路", value: "\(r.kind) · \(r.rttMs) ms")
                }
                LabeledContent("网络", value: model.network)
                Toggle("手机开着代理", isOn: $model.phoneProxy)
                Toggle("Mac 开着代理", isOn: $model.macProxy)
            } footer: {
                Text("两个代理开关只用于记录测试条件，不会改动代理。")
            }
            Section {
                Button("测速") { Task { await model.runTests() } }
                    .disabled(model.phase != .connected || model.busy)
                Button("把记录发到 Mac") { Task { await model.sendReport() } }
                    .disabled(model.phase != .connected)
                if model.phase != .connected && model.phase != .connecting {
                    Button("重新连接") { Task { await model.connect() } }
                }
            }
            if !model.files.isEmpty {
                Section("视频") {
                    ForEach(model.files) { f in
                        if let url = model.url(for: f) {
                            NavigationLink(value: f) {
                                VStack(alignment: .leading) {
                                    Text(f.name).lineLimit(2)
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(f.size), countStyle: .file))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .id(url)
                        }
                    }
                }
            }
            Section("记录") { logList }
        }
        .navigationDestination(for: M0File.self) { f in
            if let url = model.url(for: f) { PlayerView(file: f, url: url) }
        }
        .toolbar {
            Menu {
                Button("忘记这台 Mac", role: .destructive) { model.forget() }
            } label: { Image(systemName: "ellipsis.circle") }
        }
    }

    private var phaseText: String {
        switch model.phase {
        case .unpaired: return "未配对"
        case .connecting: return "连接中…"
        case .connected: return "已连接"
        case let .failed(m): return "失败：\(m)"
        }
    }

    private var logList: some View {
        ForEach(Array(model.log.enumerated().reversed()), id: \.offset) { _, line in
            Text(line).font(.caption.monospaced()).textSelection(.enabled)
        }
    }
}

struct PlayerView: View {
    @EnvironmentObject var model: Model
    let file: M0File
    let url: URL
    @State private var player = AVPlayer()
    @State private var observer: Any?
    @State private var bag = Set<AnyCancellable>()
    // A measurement is open from `pendingSince` until playback has moved
    // `margin` seconds past `pendingTarget`, i.e. frames are really showing.
    @State private var pendingSince: Date?
    @State private var pendingTarget: Double = 0
    @State private var pendingLabel = ""
    private let margin = 0.25

    var body: some View {
        VStack(spacing: 12) {
            VideoPlayer(player: player).aspectRatio(16 / 9, contentMode: .fit)
            HStack {
                ForEach([10, 50, 90], id: \.self) { p in
                    Button("\(p)%") { seek(fraction: Double(p) / 100) }.buttonStyle(.bordered)
                }
                Button("随机") { seek(fraction: Double.random(in: 0.05...0.95)) }.buttonStyle(.bordered)
            }
            List { ForEach(Array(model.log.suffix(12).enumerated().reversed()), id: \.offset) { _, l in Text(l).font(.caption.monospaced()) } }
        }
        .navigationTitle(file.name)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: start)
        .onDisappear {
            if let observer { player.removeTimeObserver(observer) }
            player.pause(); player.replaceCurrentItem(with: nil)
        }
    }

    private func start() {
        let item = AVPlayerItem(url: url)
        player.replaceCurrentItem(with: item)
        model.note("打开 \(file.name)（\(model.route?.kind ?? "?")）")
        pendingSince = Date(); pendingTarget = 0; pendingLabel = "开始播放"
        item.publisher(for: \.status).receive(on: RunLoop.main).sink { s in
            if s == .failed { model.note("播放失败：\(item.error?.localizedDescription ?? "未知")") }
        }.store(in: &bag)
        NotificationCenter.default.publisher(for: AVPlayerItem.playbackStalledNotification, object: item)
            .receive(on: RunLoop.main).sink { _ in
                guard pendingSince == nil else { return }
                pendingSince = Date(); pendingTarget = player.currentTime().seconds; pendingLabel = "卡顿后恢复"
            }.store(in: &bag)
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 20), queue: .main) { t in
            guard let since = pendingSince, t.seconds >= pendingTarget + margin, t.seconds < pendingTarget + margin + 3 else { return }
            let secs = max(0, Date().timeIntervalSince(since) - margin)
            var picture = ""
            if pendingLabel == "开始播放" {
                let size = player.currentItem?.presentationSize ?? .zero
                picture = size == .zero ? "，没有画面（这台设备可能解不了这种编码）" : String(format: "，画面 %.0f×%.0f", size.width, size.height)
            }
            model.note(String(format: "%@用 %.1f s（%@）%@", pendingLabel, secs, model.route?.kind ?? "?", picture))
            pendingSince = nil
        }
        player.play()
    }

    private func seek(fraction: Double) {
        guard let d = player.currentItem?.duration, d.isNumeric else { return }
        let target = d.seconds * fraction
        pendingSince = Date(); pendingTarget = target
        pendingLabel = String(format: "拖到 %.0f%% 后接着播", fraction * 100)
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        player.play()
    }
}

/// VisionKit QR scanner; unavailable in the simulator.
struct QRScanner: UIViewControllerRepresentable {
    static var available: Bool { DataScannerViewController.isSupported && DataScannerViewController.isAvailable }
    let onFound: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let vc = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], isHighlightingEnabled: true)
        vc.delegate = context.coordinator
        try? vc.startScanning()
        return vc
    }

    func updateUIViewController(_ vc: DataScannerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(onFound: onFound) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let onFound: (String) -> Void
        var done = false
        init(onFound: @escaping (String) -> Void) { self.onFound = onFound }
        func dataScanner(_ s: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            for case let .barcode(b) in items {
                if !done, let text = b.payloadStringValue, text.hasPrefix("moongate-m0://") {
                    done = true
                    s.stopScanning()
                    onFound(text)
                }
            }
        }
    }
}
