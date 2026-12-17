import XCTest
import MoongateRemoteCore

final class PlaybackDiagnosticTests: XCTestCase {
    func testErrorsNeverIncludePathsAddressesOrCustomDomains() {
        let file = NSError(domain: NSCocoaErrorDomain, code: 512, userInfo: [
            NSFilePathErrorKey: "/private/Example movie.mp4",
            NSUnderlyingErrorKey: NSError(domain: "private name", code: 1)
        ])
        let network = NSError(domain: NSURLErrorDomain, code: -1001, userInfo: [
            NSURLErrorFailingURLStringErrorKey: "https://example.invalid/?private=1"
        ])
        XCTAssertEqual(PlaybackDiagnostic.errorCode(file), "Cocoa 512")
        XCTAssertEqual(PlaybackDiagnostic.errorCode(network), "URL -1001")
        XCTAssertEqual(PlaybackDiagnostic.code(domain: "https://example.invalid/", number: 408), "Other 408")
    }
}
