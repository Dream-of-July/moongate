import Foundation
import M0Kit
import Network
import UIKit

/// Holds the trial's state: pairing, connection, test log.
@MainActor
final class Model: ObservableObject {
    enum Phase: Equatable { case unpaired, connecting, connected, failed(String) }

    @Published var phase: Phase = .unpaired
    @Published var pairing: M0Pairing?
    @Published var route: M0Route?
    @Published var files: [M0File] = []
    @Published var log: [String] = []
    @Published var busy = false
    @Published var network = "未知"
    // Test conditions the phone cannot see for itself; set by the person testing.
    @Published var phoneProxy = false
    @Published var macProxy = true

    private var client: M0Client?
    private var routeTimer: Timer?
    private var lastRouteKind = ""
    private var connectedAt = Date()
    private let monitor = NWPathMonitor()
    let bridge: LoopbackBridge?
    private var bridgeStarted = false
    private let launchedAt = Date()
    private var firstConnect = true

    init() {
        bridge = try? LoopbackBridge()
        if let data = UserDefaults.standard.data(forKey: "pairing"),
           let p = try? JSONDecoder().decode(M0Pairing.self, from: data) { pairing = p }
        bridge?.onEvent = { [weak self] s in Task { @MainActor in self?.note(s) } }
        monitor.pathUpdateHandler = { [weak self] path in
            var kind = path.usesInterfaceType(.wifi) ? "Wi-Fi" : (path.usesInterfaceType(.cellular) ? "流量" : "其它")
            if path.status != .satisfied { kind = "无网络" }
            Task { @MainActor in
                guard let self, self.network != kind else { return }
                if self.network != "未知" { self.note("网络变为 \(kind)") }
                self.network = kind
            }
        }
        monitor.start(queue: DispatchQueue(label: "m0.monitor"))
    }

    var conditions: String { "\(network)｜手机代理\(phoneProxy ? "开" : "关")｜Mac 代理\(macProxy ? "开" : "关")" }

    func note(_ s: String) {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        log.append("\(f.string(from: Date())) \(s)")
    }

    // MARK: Pairing

    func accept(pairingText text: String) {
        guard let p = M0Pairing(url: text) else { note("二维码不是月之门试验的配对码"); return }
        pairing = p
        UserDefaults.standard.set(try? JSONEncoder().encode(p), forKey: "pairing")
        note("已配对「\(p.host)」")
        Task { await connect() }
    }

    func forget() {
        Task { await client?.close() }
        client = nil
        pairing = nil
        files = []
        UserDefaults.standard.removeObject(forKey: "pairing")
        phase = .unpaired
    }

    private var secretKey: Data {
        if let k = UserDefaults.standard.data(forKey: "key"), k.count == 32 { return k }
        var k = Data(count: 32)
        _ = k.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        UserDefaults.standard.set(k, forKey: "key")
        return k
    }

    // MARK: Connection

    var isAlive: Bool { client != nil && client?.connection.closeReason() == nil }

    func connect() async {
        guard let pairing, phase != .connecting else { return }
        if isAlive { return }
        phase = .connecting
        await client?.close()
        client = nil
        let cold = firstConnect
        firstConnect = false
        let t = Date()
        do {
            let c = try await M0Client.connect(pairing, secretKey: secretKey)
            client = c
            connectedAt = Date()
            let ms = Date().timeIntervalSince(t) * 1000
            let sinceLaunch = Date().timeIntervalSince(launchedAt)
            route = c.route
            lastRouteKind = route?.kind ?? ""
            note(String(format: "%@连接 %.0f ms（%@）%@", cold ? "冷启动" : "重新", ms, conditions, cold ? String(format: "，从打开 App 算 %.1f s", sinceLaunch) : ""))
            note("线路：\(c.route)")
            phase = .connected
            startRouteTimer()
            files = try await c.info().files
            try await startBridge()
            bridge?.update(client: c, files: files)
        } catch {
            phase = .failed("\(error)")
            note("连接失败：\(error)")
        }
    }

    private func startBridge() async throws {
        guard let bridge, !bridgeStarted else { return }
        try await bridge.start()
        bridgeStarted = true
    }

    private func startRouteTimer() {
        routeTimer?.invalidate()
        routeTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tickRoute() }
        }
    }

    private func tickRoute() {
        guard let c = client else { return }
        if let reason = c.connection.closeReason() {
            routeTimer?.invalidate()
            note("连接断开：\(reason)")
            client = nil
            bridge?.update(client: nil, files: files)
            phase = .failed("连接断开")
            return
        }
        let r = c.route
        route = r
        if r.kind != lastRouteKind {
            note(String(format: "线路变为%@（连上后 %.1f s）：%@", r.kind, Date().timeIntervalSince(connectedAt), r.description))
            lastRouteKind = r.kind
        }
    }

    // MARK: Tests

    func runTests() async {
        guard let c = client else { return }
        busy = true
        defer { busy = false }
        note("—— 测速开始（\(conditions)）")
        do {
            var pings: [Double] = []
            for _ in 0..<10 { pings.append(try await c.ping()) }
            pings.sort()
            note(String(format: "往返：中位 %.0f ms，最慢 %.0f ms（%@）", pings[pings.count / 2], pings.last ?? 0, c.route.kind))
            for size in [8, 32] {
                let mbps = try await c.speed(bytes: UInt64(size) << 20)
                note(String(format: "下载 %d MB：%.1f MB/s（%@）", size, mbps, c.route.kind))
            }
        } catch {
            note("测速出错：\(error)")
        }
    }

    func sendReport() async {
        guard let c = client else { note("没连上，报告发不出去"); return }
        let device = "\(UIDevice.current.model) iOS \(UIDevice.current.systemVersion)"
        let text = (["设备：\(device)", "条件：\(conditions)"] + log).joined(separator: "\n")
        do {
            try await c.report(text)
            note("报告已发到 Mac")
        } catch {
            note("报告发送失败：\(error)")
        }
    }

    func url(for file: M0File) -> URL? { bridgeStarted ? bridge?.url(for: file) : nil }
}
