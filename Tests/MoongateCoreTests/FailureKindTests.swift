import XCTest
import MoongateMobileCore
@testable import MoongateCore

final class FailureKindTests: XCTestCase {
    func testKnownRawValuesAreStableAndUnique() {
        XCTAssertEqual(FailureKind.knownCases.map(\.rawValue), [
            "loginRequired", "rateLimited", "accessDenied", "network", "diskFull", "folderNotWritable",
            "componentMissing", "componentOutdated", "drmProtected", "unsupported", "fileMissing",
            "recognitionUnavailable", "translationUnavailable", "interrupted", "other",
        ])
        for kind in FailureKind.knownCases {
            XCTAssertEqual(FailureKind(rawValue: kind.rawValue), kind)
            XCTAssertTrue(kind.isRecognized)
        }
        XCTAssertEqual(FailureStage.knownCases.map(\.rawValue), [
            "sniff", "analyze", "download", "prepareComponents", "transcribe", "translate", "transcode", "burn",
        ])
        XCTAssertEqual(LoginVariant.knownCases.map(\.rawValue), ["signIn", "expired", "membersOnly"])
        XCTAssertEqual(
            FailureComponent.knownCases.map(\.rawValue),
            ["ytDlp", "deno", "ffmpeg", "subtitleRenderer", "preparation"]
        )
        XCTAssertEqual(RecognitionEngineKind.knownCases.map(\.rawValue), ["local", "cloud"])
    }

    func testUnknownRawValuesSurviveARoundTrip() throws {
        let json = """
        {"kind":"quotaExceeded","stage":"upload","loginVariant":"twoFactor","component":"aria2",
         "recognitionEngine":"hybrid","site":"example.com","detail":"Quota hit","occurredAt":0}
        """
        let decoded = try JSONDecoder().decode(MoongateCore.Failure.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.kind, .unrecognized("quotaExceeded"))
        XCTAssertFalse(decoded.kind.isRecognized)
        XCTAssertEqual(decoded.stage, .unrecognized("upload"))
        XCTAssertEqual(decoded.loginVariant, .unrecognized("twoFactor"))
        XCTAssertEqual(decoded.component, .unrecognized("aria2"))
        XCTAssertEqual(decoded.recognitionEngine, .unrecognized("hybrid"))

        let reencoded = try JSONEncoder().encode(decoded)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: reencoded) as? [String: Any])
        XCTAssertEqual(object["kind"] as? String, "quotaExceeded")
        XCTAssertEqual(object["stage"] as? String, "upload")
        XCTAssertEqual(object["loginVariant"] as? String, "twoFactor")
        XCTAssertEqual(object["component"] as? String, "aria2")
        XCTAssertEqual(object["recognitionEngine"] as? String, "hybrid")
        XCTAssertEqual(try JSONDecoder().decode(MoongateCore.Failure.self, from: reencoded), decoded)
    }

    func testMissingFieldsDecodeToStableDefaults() throws {
        let first = try JSONDecoder().decode(MoongateCore.Failure.self, from: Data("{}".utf8))
        let second = try JSONDecoder().decode(MoongateCore.Failure.self, from: Data("{}".utf8))
        XCTAssertEqual(first.kind, .other)
        XCTAssertNil(first.stage)
        XCTAssertEqual(first.occurredAt, Date(timeIntervalSince1970: 0))
        XCTAssertEqual(first, second)
    }

    func testKnownFailureRoundTrips() throws {
        let failure = MoongateCore.Failure(
            kind: .loginRequired,
            stage: .analyze,
            site: "bilibili.com",
            loginURL: "https://www.bilibili.com/video/BV1xx411c7mD?spm=abc",
            loginVariant: .membersOnly,
            occurredAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        XCTAssertEqual(failure.loginURL, "https://www.bilibili.com/video/BV1xx411c7mD")
        let decoded = try JSONDecoder().decode(MoongateCore.Failure.self, from: JSONEncoder().encode(failure))
        XCTAssertEqual(decoded, failure)
    }

    func testDetailIsRedactedAndShortenedWhenMade() {
        let failure = MoongateCore.Failure(
            kind: .other,
            detail: "ERROR: Cookie: SESSDATA=abc; bili_jct=def at /Users/someone/Movies/clip.mp4\nsecond line"
        )
        XCTAssertEqual(failure.detail, "Cookie …")
        let path = MoongateCore.Failure(
            kind: .other,
            detail: "ERROR: unable to write https://u:p@cdn.example.com/a?sig=1 to /Users/someone/Movies/clip.mp4"
        )
        XCTAssertEqual(path.detail, "unable to write https://[cred]@cdn.example.com/a to clip.mp4")
        XCTAssertNil(MoongateCore.Failure(kind: .other, detail: "  \n ").detail)
    }

    func testLinkFailureProjectionCoversEveryKind() {
        let expected: [FailureKind: LinkFailureKind] = [
            .loginRequired: .loginRequired,
            .rateLimited: .other,
            .accessDenied: .other,
            .network: .network,
            .diskFull: .other,
            .folderNotWritable: .other,
            .componentMissing: .componentMissing,
            .componentOutdated: .componentOutdated,
            .drmProtected: .unsupported,
            .unsupported: .unsupported,
            .fileMissing: .other,
            .recognitionUnavailable: .other,
            .translationUnavailable: .other,
            .interrupted: .other,
            .other: .other,
        ]
        XCTAssertEqual(Set(expected.keys), Set(FailureKind.knownCases))
        for kind in FailureKind.knownCases {
            XCTAssertEqual(kind.linkFailureKind, expected[kind], kind.rawValue)
        }
        XCTAssertEqual(FailureKind.unrecognized("future").linkFailureKind, .other)
        // Every LinkFailureKind is reachable, so nothing the UI handles today is lost.
        XCTAssertEqual(Set(FailureKind.knownCases.map(\.linkFailureKind)), Set(LinkFailureKind.allCases))
    }

    func testProcessingAttentionProjectionCoversEveryKind() {
        let expected: [FailureKind: ProcessingAttentionKind] = [
            .loginRequired: .loginRequired,
            .rateLimited: .processingFailed,
            .accessDenied: .processingFailed,
            .network: .processingFailed,
            .diskFull: .processingFailed,
            .folderNotWritable: .processingFailed,
            .componentMissing: .processingFailed,
            .componentOutdated: .processingFailed,
            .drmProtected: .processingFailed,
            .unsupported: .processingFailed,
            .fileMissing: .fileMissing,
            .recognitionUnavailable: .capabilityUnavailable,
            .translationUnavailable: .processingFailed,
            .interrupted: .interrupted,
            .other: .processingFailed,
        ]
        XCTAssertEqual(Set(expected.keys), Set(FailureKind.knownCases))
        for kind in FailureKind.knownCases {
            XCTAssertEqual(kind.processingAttentionKind, expected[kind], kind.rawValue)
        }
        XCTAssertEqual(FailureKind.unrecognized("future").processingAttentionKind, .needsReview)
        XCTAssertEqual(
            Set(FailureKind.knownCases.map(\.processingAttentionKind) + [FailureKind.unrecognized("x").processingAttentionKind]),
            Set(ProcessingAttentionKind.allCases)
        )
    }
}
