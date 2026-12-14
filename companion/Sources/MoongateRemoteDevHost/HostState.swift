import CoreImage
import Foundation
import ImageIO
import MoongateRemoteCore
import Security
import UniformTypeIdentifiers

/// Where the development host keeps its key and paired devices: a 0700
/// folder of 0600 files. The app will keep these in the Keychain.
public struct HostState: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public static var `default`: HostState {
        HostState(directory: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MoongateRemoteHost", isDirectory: true))
    }

    public func prepare() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    /// The host's iroh secret key, created on first use.
    public func secretKey() throws -> Data {
        try prepare()
        let url = directory.appendingPathComponent("host.key")
        if let d = try? Data(contentsOf: url), d.count == 32 { return d }
        var d = Data(count: 32)
        let status = d.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        guard status == errSecSuccess else { throw RemoteFailure(.hostError, "随机数生成失败") }
        guard FileManager.default.createFile(atPath: url.path, contents: d, attributes: [.posixPermissions: 0o600]) else {
            throw RemoteFailure(.hostError, "无法写入密钥文件")
        }
        return d
    }

    public var devices: FileDeviceStore { FileDeviceStore(url: directory.appendingPathComponent("devices.json")) }
    public var log: URL { directory.appendingPathComponent("host.log") }
    public var pid: URL { directory.appendingPathComponent("host.pid") }
    public var qr: URL { directory.appendingPathComponent("pairing-qr.png") }
    /// The same invite as text, for pasting on the phone or for `probe`.
    public var inviteLink: URL { directory.appendingPathComponent("pairing.txt") }
}

public final class FileDeviceStore: DeviceStore, @unchecked Sendable {
    let url: URL
    public init(url: URL) { self.url = url }

    public func load() -> [PairedDevice] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? RemoteJSON.decoder.decode([PairedDevice].self, from: data)) ?? []
    }

    public func save(_ devices: [PairedDevice]) {
        guard let data = try? RemoteJSON.encoder.encode(devices) else { return }
        let tmp = url.appendingPathExtension("tmp")
        FileManager.default.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600])
        _ = try? FileManager.default.replaceItemAt(url, withItemAt: tmp)
        if !FileManager.default.fileExists(atPath: url.path) { try? FileManager.default.moveItem(at: tmp, to: url) }
    }
}

public enum QRCode {
    /// A PNG of `text`, 8 pixels per module.
    public static func write(_ text: String, to url: URL) throws {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { throw RemoteFailure(.hostError, "无法生成二维码") }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let image = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let cg = CIContext().createCGImage(image, from: image.extent),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw RemoteFailure(.hostError, "无法生成二维码") }
        CGImageDestinationAddImage(dest, cg, nil)
        guard CGImageDestinationFinalize(dest) else { throw RemoteFailure(.hostError, "无法写入二维码") }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
