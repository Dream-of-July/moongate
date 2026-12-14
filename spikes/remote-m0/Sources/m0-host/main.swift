import CoreImage
import Foundation
import ImageIO
import IrohLib
import M0Kit
import UniformTypeIdentifiers

// M0 trial host: serves a folder of videos to a paired phone over iroh.
// Usage:
//   m0-host serve <video folder>
//   m0-host probe <pairing url> [<video folder to byte-compare against>]

setvbuf(stdout, nil, _IOLBF, 0)

let stateDir = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/MoongateM0", isDirectory: true)
let logFile = stateDir.appendingPathComponent("host.log")
let reportFile = stateDir.appendingPathComponent("reports.log")

func stamp() -> String {
    let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f.string(from: Date())
}

func log(_ s: String) {
    let line = "[\(stamp())] \(s)"
    print(line)
    append(line + "\n", to: logFile)
}

func append(_ s: String, to url: URL) {
    let data = Data(s.utf8)
    if let h = try? FileHandle(forWritingTo: url) {
        h.seekToEndOfFile(); h.write(data); try? h.close()
    } else {
        FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600])
    }
}

/// Reads a secret from a 0600 file, creating it on first use.
func secret(_ name: String, bytes: Int) throws -> Data {
    try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let url = stateDir.appendingPathComponent(name)
    if let d = try? Data(contentsOf: url), d.count == bytes { return d }
    var d = Data(count: bytes)
    let ok = d.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, bytes, $0.baseAddress!) }
    guard ok == errSecSuccess else { throw M0Error.host("随机数生成失败") }
    guard FileManager.default.createFile(atPath: url.path, contents: d, attributes: [.posixPermissions: 0o600]) else {
        throw M0Error.host("无法写入 \(url.path)")
    }
    return d
}

func writeQR(_ text: String, to url: URL) {
    guard let f = CIFilter(name: "CIQRCodeGenerator") else { return }
    f.setValue(Data(text.utf8), forKey: "inputMessage")
    f.setValue("M", forKey: "inputCorrectionLevel")
    guard let img = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
          let cg = CIContext().createCGImage(img, from: img.extent),
          let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
    CGImageDestinationAddImage(dest, cg, nil)
    CGImageDestinationFinalize(dest)
}

// MARK: - Library

final class Library: @unchecked Sendable {
    let root: URL
    private let lock = NSLock()
    private var files: [(M0File, URL)] = []

    init(root: URL) { self.root = root; rescan() }

    func rescan() {
        let exts: Set<String> = ["mp4", "m4v", "mov"]
        var found: [(URL, Date, UInt64)] = []
        if let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]) {
            for case let u as URL in e where exts.contains(u.pathExtension.lowercased()) {
                let v = try? u.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey])
                guard v?.isRegularFile == true else { continue }
                found.append((u, v?.contentModificationDate ?? .distantPast, UInt64(v?.fileSize ?? 0)))
            }
        }
        found.sort { $0.1 > $1.1 }
        let list = found.prefix(200).enumerated().map { (i, f) in (M0File(id: i, name: f.0.lastPathComponent, size: f.2), f.0) }
        lock.lock(); files = list; lock.unlock()
    }

    var listing: [M0File] { lock.lock(); defer { lock.unlock() }; return files.map(\.0) }

    func lookup(_ id: Int) -> (M0File, URL)? {
        lock.lock(); defer { lock.unlock() }
        return files.indices.contains(id) ? files[id] : nil
    }
}

// MARK: - Serving

func tokensMatch(_ a: String, _ b: String) -> Bool {
    let x = Array(a.utf8), y = Array(b.utf8)
    guard x.count == y.count else { return false }
    var diff: UInt8 = 0
    for i in x.indices { diff |= x[i] ^ y[i] }
    return diff == 0
}

func handle(_ bi: BiStream, peer: String, token: String, library: Library) async {
    let send = bi.send()
    func fail(_ msg: String) async {
        try? await send.writeAll(buf: Data("ERR \(msg)".utf8))
        try? await send.finish()
    }
    let req: M0Request
    do {
        let raw = try await bi.recv().readToEnd(sizeLimit: M0.maxRequestBytes)
        req = try JSONDecoder().decode(M0Request.self, from: raw)
    } catch {
        return await fail("请求格式不对")
    }
    guard tokensMatch(req.token, token) else {
        log("\(peer) 令牌不对，拒绝 \(req.op)")
        return await fail("未配对")
    }
    do {
        switch req.op {
        case "ping":
            try await send.writeAll(buf: Data("pong".utf8))
        case "info":
            library.rescan()
            let info = M0Info(host: Host.current().localizedName ?? "Mac", files: library.listing)
            try await send.writeAll(buf: try JSONEncoder().encode(info))
        case "speed":
            let total = min(req.length ?? 0, 1 << 30)
            let zeros = Data(count: Int(M0.chunk))
            var left = total
            while left > 0 {
                let n = Int(min(left, UInt64(M0.chunk)))
                try await send.writeAll(buf: n == zeros.count ? zeros : zeros.prefix(n))
                left -= UInt64(n)
            }
        case "read":
            guard let id = req.file, let (file, url) = library.lookup(id) else { return await fail("没有这个文件") }
            let offset = req.offset ?? 0
            guard offset <= file.size else { return await fail("超出文件长度") }
            var left = min(req.length ?? file.size, file.size - offset)
            let t = Date()
            let h = try FileHandle(forReadingFrom: url)
            defer { try? h.close() }
            try h.seek(toOffset: offset)
            var sent: UInt64 = 0
            while left > 0 {
                guard let d = try h.read(upToCount: Int(min(left, UInt64(M0.chunk)))), !d.isEmpty else { break }
                do { try await send.writeAll(buf: d) } catch {
                    // The phone stopped reading (seek or closed player): normal.
                    log("\(peer) 读 #\(id) @\(offset) 被对方停止，已发 \(sent / 1024) KB")
                    return
                }
                sent += UInt64(d.count); left -= UInt64(d.count)
            }
            let secs = Date().timeIntervalSince(t)
            if sent >= 4 << 20 {
                log(String(format: "%@ 读 #%d @%llu %.1f MB 用 %.2fs (%.1f MB/s)", peer, id, offset, Double(sent) / 1_048_576, secs, Double(sent) / 1_048_576 / max(secs, 0.001)))
            }
        case "report":
            let text = req.text ?? ""
            append("===== \(Date()) from \(peer)\n\(text)\n", to: reportFile)
            log("\(peer) 发来测试报告（\(text.count) 字），已存 reports.log")
            try await send.writeAll(buf: Data("ok".utf8))
        default:
            return await fail("不认识的操作 \(req.op)")
        }
        try? await send.finish()
    } catch {
        log("\(peer) \(req.op) 出错：\(error)")
        try? await send.reset(errorCode: 2)
    }
}

func serve(folder: URL) async throws {
    let key = try secret("host.key", bytes: 32)
    let token = try secret("token", bytes: 16).map { String(format: "%02x", $0) }.joined()
    let library = Library(root: folder)
    log("资料夹 \(folder.path)，\(library.listing.count) 个视频")

    let ep = try await Endpoint.bind(options: EndpointOptions(secretKey: key, alpns: [M0.alpn]))
    log("本机 ID \(ep.id().fmtShort())，等待上线…")
    await ep.online()
    let addr = ep.addr()
    log("已上线。中转 \(addr.relayUrl() ?? "无")，直连地址 \(addr.directAddresses().count) 个")

    let ticket = try EndpointTicket.fromAddr(addr: addr).description
    let pairing = M0Pairing(ticket: ticket, token: token, host: Host.current().localizedName ?? "Mac")
    let pairingFile = stateDir.appendingPathComponent("pairing.txt")
    try pairing.url.write(to: pairingFile, atomically: true, encoding: .utf8)
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: pairingFile.path)
    let qr = stateDir.appendingPathComponent("pairing-qr.png")
    writeQR(pairing.url, to: qr)
    log("配对二维码：\(qr.path)")
    if CommandLine.arguments.contains("--open-qr") {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/open"); p.arguments = [qr.path]
        try? p.run()
    }

    while let incoming = await ep.acceptNext() {
        Task {
            do {
                let conn = try await incoming.accept().connect()
                let peer = conn.remoteId().fmtShort()
                log("\(peer) 连上：\(M0Route.of(conn))")
                let watcher = Task {
                    var last = ""
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 5_000_000_000)
                        let r = M0Route.of(conn)
                        let now = "\(r.kind) \(r.remote)"
                        if now != last { log("\(peer) 线路：\(r)"); last = now }
                    }
                }
                defer { watcher.cancel() }
                while true {
                    let bi = try await conn.acceptBi()
                    Task { await handle(bi, peer: peer, token: token, library: library) }
                }
            } catch {
                log("连接结束：\(error)")
            }
        }
    }
}

// MARK: - Probe (Mac-side self test of the client path)

func probe(url: String, compareFolder: URL?) async throws {
    guard let pairing = M0Pairing(url: url) else { throw M0Error.badPairing }
    var key = Data(count: 32)
    _ = key.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
    let t0 = Date()
    let c = try await M0Client.connect(pairing, secretKey: key, relayOnly: ProcessInfo.processInfo.environment["M0_RELAY_ONLY"] == "1")
    print(String(format: "连接用时 %.0f ms，线路 %@", Date().timeIntervalSince(t0) * 1000, c.route.description))
    let info = try await c.info()
    print("Mac「\(info.host)」，\(info.files.count) 个视频")
    var pings: [Double] = []
    for _ in 0..<10 { pings.append(try await c.ping()) }
    print(String(format: "往返 平均 %.1f ms，最慢 %.1f ms", pings.reduce(0, +) / Double(pings.count), pings.max() ?? 0))
    // Several short rounds: the first ones usually run over the relay,
    // later ones over the direct path once hole punching succeeds.
    let started = Date()
    for _ in 0..<6 {
        let before = c.route.kind
        let mbps = try await c.speed(bytes: 4 << 20)
        print(String(format: "速度 %.1f MB/s（4 MB，第 %.1f 秒，线路 %@→%@）", mbps, Date().timeIntervalSince(started), before, c.route.kind))
    }
    print("线路 \(c.route)")
    if let f = info.files.first(where: { $0.size > 8 << 20 }) {
        let off = f.size / 2, len: UInt64 = 3 << 20
        var got = Data()
        let n = try await c.read(file: f.id, offset: off, length: len) { got.append($0); return true }
        print("读 \(f.name) 中间 \(n) 字节")
        if let dir = compareFolder,
           let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil),
           let local = (e.allObjects as? [URL])?.first(where: { $0.lastPathComponent == f.name }) {
            let h = try FileHandle(forReadingFrom: local); try h.seek(toOffset: off)
            let want = try h.read(upToCount: Int(len)) ?? Data()
            print(want == got ? "字节核对：一致" : "字节核对：不一致！")
        }
        // Early stop: read 64 KB of a large range then stop, as a seek would.
        var small = 0
        _ = try await c.read(file: f.id, offset: 0, length: f.size) { small += $0.count; return small < 64 << 10 }
        print("提前停止：收到 \(small / 1024) KB 后停止，连接仍可用：\(String(format: "%.0f ms", try await c.ping()))")
    }
    try await c.report("probe from Mac: ok")
    await c.close()
}

let args = Array(CommandLine.arguments.dropFirst())
do {
    switch args.first {
    case "serve" where args.count >= 2:
        try await serve(folder: URL(fileURLWithPath: (args[1] as NSString).expandingTildeInPath))
    case "probe" where args.count >= 2:
        try await probe(url: args[1], compareFolder: args.count >= 3 ? URL(fileURLWithPath: (args[2] as NSString).expandingTildeInPath) : nil)
    default:
        print("用法：m0-host serve <视频文件夹> [--open-qr] | m0-host probe <配对链接> [<视频文件夹>]")
        exit(2)
    }
} catch {
    print("出错：\(error)")
    exit(1)
}
