import Foundation
import IrohLib
import MoongateRemoteCore
import MoongateRemoteDevHost
import MoongateRemoteKit

// Development host for the iPhone companion. Serves a folder of Moongate
// outputs, read-only, to paired phones.
//
//   moongate-remote-host serve [folder] [--demo]   start serving (default ~/Downloads/Moongate);
//                                       --demo pretends to run links added from the phone
//   moongate-remote-host pair             show a new pairing QR in the running host
//   moongate-remote-host devices          list paired phones
//   moongate-remote-host forget <id>      remove a phone (prefix of its id)
//   moongate-remote-host probe <url>      pair as a test device and exercise every request
//
// With MOONGATE_HOST_NO_PREVIEW=1, a new invite is only written (pairing-qr.png and
// pairing.txt) and Preview isn't opened: for simulator runs, which read pairing.txt.

setvbuf(stdout, nil, _IOLBF, 0)
let state = HostState.default
let hostName = Host.current().localizedName ?? "Mac"

func stamp() -> String {
    let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f.string(from: Date())
}

let logLock = NSLock()
func log(_ s: String) {
    let line = "[\(stamp())] \(s)\n"
    print(line, terminator: "")
    logLock.lock(); defer { logLock.unlock() }
    let data = Data(line.utf8)
    if let h = try? FileHandle(forWritingTo: state.log) {
        h.seekToEndOfFile(); h.write(data); try? h.close()
    } else {
        FileManager.default.createFile(atPath: state.log.path, contents: data, attributes: [.posixPermissions: 0o600])
    }
}

func showInvite(_ server: RemoteServer, open: Bool) {
    do {
        let invite = try server.invite(hostName: hostName)
        try QRCode.write(invite.url, to: state.qr)
        FileManager.default.createFile(atPath: state.inviteLink.path, contents: Data(invite.url.utf8), attributes: [.posixPermissions: 0o600])
        let until = DateFormatter.localizedString(from: invite.expiresAt, dateStyle: .none, timeStyle: .short)
        log("配对二维码已更新（\(until) 前有效，用一次作废）：\(state.qr.path)")
        if open {
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/open"); p.arguments = [state.qr.path]
            try? p.run()
        }
    } catch {
        log("无法生成配对码：\(error)")
    }
}

func serve(folder: URL) async throws {
    try state.prepare()
    let source = FolderSource(
        root: folder, hostName: hostName,
        cacheDir: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("MoongateRemoteHost")
    )
    let snapshot = await source.rescan()
    log("资料夹 \(folder.path)：\(snapshot.items.count) 个视频")
    source.startWatching()
    // `--demo` pretends to run added links, to check the phone's task screens.
    let served: RemoteHostSource = CommandLine.arguments.contains("--demo") ? DemoTaskSource(base: source) : source
    if served is DemoTaskSource { log("演示模式：手机添加的链接只模拟进度，不会下载") }

    let gate = PairingGate(store: state.devices)
    let server = RemoteServer(secretKey: try state.secretKey(), handler: RemoteRequestHandler(source: served, gate: gate), log: log)
    let id = try await server.start()
    log("本机 ID \(id.prefix(10))，中转 \(server.relayURL ?? "无")，已配对 \(gate.pairedDevices.count) 台手机")
    try "\(ProcessInfo.processInfo.processIdentifier)".write(to: state.pid, atomically: true, encoding: .utf8)

    // `moongate-remote-host pair` and `forget` signal the running host.
    signal(SIGUSR1, SIG_IGN)
    signal(SIGUSR2, SIG_IGN)
    let pairSignal = DispatchSource.makeSignalSource(signal: SIGUSR1)
    let opensPreview = ProcessInfo.processInfo.environment["MOONGATE_HOST_NO_PREVIEW"] != "1"
    pairSignal.setEventHandler { showInvite(server, open: opensPreview) }
    pairSignal.resume()
    let reloadSignal = DispatchSource.makeSignalSource(signal: SIGUSR2)
    reloadSignal.setEventHandler {
        gate.reload()
        log("已重新读取配对设备：\(gate.pairedDevices.count) 台")
    }
    reloadSignal.resume()

    if gate.pairedDevices.isEmpty || CommandLine.arguments.contains("--pair") {
        showInvite(server, open: opensPreview)
    }
    while true { try await Task.sleep(nanoseconds: 3_600_000_000_000) }
}

/// Signals the host that wrote host.pid, and only a host: a pid file left by
/// one that has quit can name some other program by now, which the signal
/// would end.
func signalRunningHost(_ sig: Int32) -> Bool {
    guard let text = try? String(contentsOf: state.pid, encoding: .utf8),
          let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)),
          isRemoteHost(pid) else {
        return false
    }
    return kill(pid, sig) == 0
}

/// Whether `pid` is a running moongate-remote-host.
func isRemoteHost(_ pid: Int32) -> Bool {
    var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return false }
    let executable = path.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    return URL(fileURLWithPath: executable).lastPathComponent == "moongate-remote-host"
}

// MARK: - Probe: the Mac plays the phone

func probe(url: String) async throws {
    guard let invite = PairingInvite(url: url) else { throw RemoteFailure(.badRequest, "配对链接无法识别") }
    var key = Data(count: 32)
    _ = key.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
    let endpoint = try await RemoteClient.bindEndpoint(secretKey: key)
    let t0 = Date()
    let client = try await RemoteClient.connect(endpoint: endpoint, ticket: invite.ticket)
    print(String(format: "连接 %.0f ms，线路 %@", Date().timeIntervalSince(t0) * 1000, client.route.description))

    let hello = Hello(appVersion: "probe", deviceName: "probe", deviceModel: "Mac", decoders: [.h264, .hevc])
    let first = try await client.hello(hello)
    print("hello：\(first.hostName)，已配对 \(first.paired)，能力 \(first.capabilities.map(\.rawValue).sorted())")
    do {
        _ = try await client.library()
        print("✗ 未配对也读到了资料库")
    } catch let f as RemoteFailure {
        print("未配对读资料库被拒：\(f.code.rawValue) ✓")
    }
    _ = try await client.pair(PairRequest(code: invite.code, deviceName: "probe", deviceModel: "Mac"))
    print("配对成功 ✓")
    do {
        _ = try await client.pair(PairRequest(code: invite.code, deviceName: "probe2", deviceModel: "Mac"))
        print("✗ 配对码用了两次")
    } catch let f as RemoteFailure {
        print("配对码第二次被拒：\(f.code.rawValue) ✓")
    }

    let lib = try await client.library()
    print("资料库 \(lib.items.count) 项")
    for item in lib.items {
        let files = item.files.map { "\($0.role.rawValue):\($0.container):\($0.video?.codec.rawValue ?? "?")" }.joined(separator: " ")
        print("  · \(item.title.prefix(30)) \(item.site ?? "") 时长 \(Int(item.duration ?? 0))s 字幕 \(item.subtitleTracks.count) [\(files)]")
        let choice = PlaybackChoice.choose(files: item.files, decoders: [.h264, .hevc, .av1])
        if case let .play(f, soft) = choice { print("    iPhone Air 会播：\(f.role.rawValue) \(f.container)，叠字幕 \(soft)") }
    }
    if let item = lib.items.first(where: { !$0.subtitleTracks.isEmpty }) {
        let subs = try await client.subtitles(itemID: item.id)
        let bilingual = subs.cues.filter { $0.translation != nil }.count
        print("字幕 \(subs.cues.count) 句（\(bilingual) 句有译文），\(subs.originalLanguage ?? "?")→\(subs.targetLanguage ?? "无")")
    }
    if let item = lib.items.first(where: { $0.coverRevision != nil }) {
        let t = Date()
        let jpeg = try await client.cover(itemID: item.id, maxPixelWidth: 1280)
        print(String(format: "封面 %d KB，%.0f ms", jpeg.count / 1024, Date().timeIntervalSince(t) * 1000))
    }
    if let file = lib.items.flatMap(\.files).max(by: { $0.size < $1.size }) {
        let size = try await client.fileSize(fileID: file.id)
        var got = 0
        let t = Date()
        try await client.read(fileID: file.id, offset: size / 2, length: 8 << 20) { got += $0.count; return true }
        print(String(format: "读最大文件中间 %d MB：%.1f MB/s", got >> 20, Double(got) / 1_048_576 / max(Date().timeIntervalSince(t), 0.001)))
        var small = 0
        try await client.read(fileID: file.id, offset: 0, length: size) { small += $0.count; return small < 64 << 10 }
        print("提前停止：\(small / 1024) KB 后停下 ✓")
        do {
            try await client.read(fileID: file.id, offset: size + 1, length: 1) { _ in true }
            print("✗ 越界读取没被拒")
        } catch let f as RemoteFailure {
            print("越界读取被拒：\(f.code.rawValue) ✓")
        }
    }
    do {
        try await client.read(fileID: "../../etc/passwd", offset: 0, length: 10) { _ in true }
        print("✗ 路径读取没被拒")
    } catch let f as RemoteFailure {
        print("用路径读文件被拒：\(f.code.rawValue) ✓")
    }
    do {
        _ = try await client.add(AddRequest(links: ["https://youtu.be/x"], output: .videoOnly, targetLanguage: nil))
        print("✗ 开发版居然能添加")
    } catch let f as RemoteFailure {
        print("开发版不支持添加：\(f.code.rawValue) ✓")
    }
    var events = 0
    for try await event in client.events() {
        events += 1
        if case .tasks = event { print("订阅收到任务列表 ✓"); break }
    }
    try await client.unpair()
    print("解除配对 ✓")
    client.close()
    try? await endpoint.close()
}

let args = Array(CommandLine.arguments.dropFirst())
do {
    switch args.first {
    case "serve":
        let folder = args.dropFirst().first(where: { !$0.hasPrefix("--") }) ?? "~/Downloads/Moongate"
        try await serve(folder: URL(fileURLWithPath: (folder as NSString).expandingTildeInPath, isDirectory: true))
    case "pair":
        print(signalRunningHost(SIGUSR1) ? "已让正在运行的 Mac 端显示新的配对二维码" : "Mac 端没有在运行：先运行 serve")
    case "devices":
        let devices = state.devices.load()
        if devices.isEmpty { print("还没有配对的手机") }
        for d in devices {
            let seen = d.lastSeenAt.map { DateFormatter.localizedString(from: $0, dateStyle: .short, timeStyle: .short) } ?? "从未"
            print("\(d.id.prefix(10))  \(d.name)（\(d.model)）  最近连接 \(seen)")
        }
    case "forget" where args.count == 2:
        let store = state.devices
        var devices = store.load()
        let before = devices.count
        devices.removeAll { $0.id.hasPrefix(args[1]) }
        store.save(devices)
        _ = signalRunningHost(SIGUSR2)
        print("移除了 \(before - devices.count) 台")
    case "probe" where args.count == 2:
        try await probe(url: args[1])
    default:
        print("用法：moongate-remote-host serve [文件夹] [--pair] | pair | devices | forget <id> | probe <配对链接>")
        exit(2)
    }
} catch {
    print("出错：\(error)")
    exit(1)
}
