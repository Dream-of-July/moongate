import Foundation
import MoongateCore
import MoongateMobileCore
import XCTest
@testable import Moongate

/// Retry for a saved item whose video downloaded but whose subtitle steps failed,
/// once its task is gone (after a restart): the video on disk is reused through the
/// reprocess path and only the missing steps run. With the video gone, the link is
/// opened in New Download as before.
@MainActor
final class PartialRetryTests: XCTestCase {
    private func artifact(_ role: LibraryArtifactRole, _ path: String) throws -> LibraryArtifact {
        try LibraryArtifact(role: role, relativePath: path)
    }

    private func version(
        state: LibraryItemState = .partialSuccess,
        mode: String?,
        source: SubtitleSourceKind? = nil,
        artifacts: [LibraryArtifact]
    ) -> LibraryVersion {
        LibraryVersion(
            number: 1,
            processing: ProcessingSummary(
                state: state,
                stage: .complete,
                progress: 1,
                configuration: .init(
                    subtitleMode: mode,
                    subtitleSource: source?.rawValue,
                    translationModel: "model-a",
                    targetLanguage: "zh-Hans",
                    subtitleStyle: "classic"
                ),
                attention: state == .partialSuccess
                    ? ProcessingAttention(kind: .processingFailed, primaryAction: .retry, stage: .complete)
                    : nil
            ),
            artifacts: artifacts
        )
    }

    private func retry(_ version: LibraryVersion, missing: Set<String> = []) -> PartialRetry? {
        ReprocessPlanner.partialRetry(of: version) { !missing.contains($0.relativePath) }
    }

    // MARK: Video present: the missing steps, never a download

    func testAFailedTranslationIsRedoneFromTheSubtitleOnDisk() throws {
        let saved = version(mode: "burnIn", source: .platformAuto, artifacts: [
            try artifact(.video, "Movie.mp4"),
            try artifact(.sourceSubtitle, "Movie.en.srt"),
        ])
        let retry = try XCTUnwrap(retry(saved))
        XCTAssertEqual(retry.plan.steps, [.translate, .burn])
        XCTAssertEqual(retry.plan.sourceVersionID, saved.id)
        XCTAssertEqual(retry.configuration, saved.processing.configuration, "The recorded options are used as they are")
    }

    func testAFailedBurnOnlyBurnsAgain() throws {
        let saved = version(mode: "burnIn", source: .cloudASR, artifacts: [
            try artifact(.video, "Movie.mp4"),
            try artifact(.sourceSubtitle, "Movie.en.srt"),
            try artifact(.translatedSubtitle, "Movie.zh-Hans.srt"),
        ])
        let retry = try XCTUnwrap(retry(saved))
        XCTAssertEqual(retry.plan.steps, [.burn], "Recognition and translation are not planned again")
        XCTAssertEqual(retry.configuration, saved.processing.configuration)
    }

    func testAFailedRecognitionRunsEveryStepAfterTheDownload() throws {
        for source in [SubtitleSourceKind.localASR, .cloudASR] {
            let saved = version(mode: "burnIn", source: source, artifacts: [try artifact(.video, "Movie.mp4")])
            let retry = try XCTUnwrap(retry(saved))
            XCTAssertEqual(retry.plan.steps, [.transcribe, .translate, .burn])
            XCTAssertEqual(retry.configuration.subtitleSource, source.rawValue, "The same recognition runs")
        }
        let original = version(mode: "burnOriginal", source: .localASR, artifacts: [try artifact(.video, "Movie.mp4")])
        XCTAssertEqual(retry(original)?.plan.steps, [.transcribe, .burn])
        let fileOnly = version(mode: "srtOnly", source: .localASR, artifacts: [try artifact(.video, "Movie.mp4")])
        XCTAssertEqual(retry(fileOnly)?.plan.steps, [.transcribe, .translate])
    }

    func testRecognitionThatLeftItsSubtitleIsNotRunAgain() throws {
        let saved = version(mode: "srtOnly", source: .cloudASR, artifacts: [
            try artifact(.video, "Movie.mp4"),
            try artifact(.sourceSubtitle, "Movie.en.srt"),
        ])
        let retry = try XCTUnwrap(retry(saved))
        XCTAssertEqual(retry.plan.steps, [.translate])
        XCTAssertEqual(retry.configuration.subtitleSource, SubtitleSourceKind.importedFile.rawValue)
        var expected = saved.processing.configuration
        expected.subtitleSource = SubtitleSourceKind.importedFile.rawValue
        XCTAssertEqual(retry.configuration, expected, "Nothing else about the recorded options changes")
    }

    func testNoRetryPlanEverDownloads() throws {
        let video = try artifact(.video, "Movie.mp4")
        let sourceSubtitle = try artifact(.sourceSubtitle, "Movie.en.srt")
        let translation = try artifact(.translatedSubtitle, "Movie.zh-Hans.srt")
        for mode in ["srtOnly", "burnIn", "burnOriginal"] {
            for source in [SubtitleSourceKind.localASR, .cloudASR, .platformAuto, .manual, nil] {
                for artifacts in [[video], [video, sourceSubtitle], [video, sourceSubtitle, translation]] {
                    guard let retry = retry(version(mode: mode, source: source, artifacts: artifacts)) else { continue }
                    XCTAssertFalse(retry.plan.steps.isEmpty)
                    XCTAssertFalse(retry.plan.steps.contains(.refreshVideo), "\(mode) \(source?.rawValue ?? "-")")
                    XCTAssertFalse(retry.plan.steps.contains(.transcode))
                }
            }
        }
    }

    func testABurnUsesTheCleanVideoOfARecordThatKeptBoth() throws {
        // The burned file exists but the run still ended partly finished: nothing to burn again.
        let saved = version(mode: "burnOriginal", source: .platformAuto, artifacts: [
            try artifact(.renderedVideo, "Movie (subtitled).mp4"),
            try artifact(.video, "Movie.mp4"),
            try artifact(.sourceSubtitle, "Movie.en.srt"),
        ])
        XCTAssertNil(retry(saved), "Nothing is missing")
        XCTAssertEqual(retry(saved, missing: ["Movie (subtitled).mp4"])?.plan.steps, [.burn])
        XCTAssertNil(retry(saved, missing: ["Movie.mp4"]), "A burned video is never burned onto again")
    }

    // MARK: Video missing, or nothing to redo locally: the old path

    func testWithoutTheVideoThereIsNoLocalRetry() throws {
        let saved = version(mode: "burnIn", source: .localASR, artifacts: [
            try artifact(.video, "Movie.mp4"),
            try artifact(.sourceSubtitle, "Movie.en.srt"),
        ])
        XCTAssertNotNil(retry(saved))
        XCTAssertNil(retry(saved, missing: ["Movie.mp4"]))
        XCTAssertNil(retry(version(mode: "burnIn", source: .localASR, artifacts: [])))
    }

    func testOnlyAPartlyFinishedSubtitleRunIsRetriedThisWay() throws {
        let files = [try artifact(.video, "Movie.mp4")]
        for state in LibraryItemState.allCases where state != .partialSuccess {
            XCTAssertNil(retry(version(state: state, mode: "burnIn", source: .localASR, artifacts: files)), "\(state)")
        }
        XCTAssertNil(retry(version(mode: "off", source: .localASR, artifacts: files)))
        XCTAssertNil(retry(version(mode: nil, source: .localASR, artifacts: files)))
    }

    func testASiteSubtitleThatIsGoneNeedsTheNetwork() throws {
        for source in [SubtitleSourceKind.platformAuto, .manual, .hlsManifest, .importedFile, nil] {
            let saved = version(mode: "burnIn", source: source, artifacts: [try artifact(.video, "Movie.mp4")])
            XCTAssertNil(retry(saved), source?.rawValue ?? "automatic")
        }
    }

    // MARK: The track handed to the pipeline

    func testAReusedTranslationIsHandedOverInItsOwnLanguage() {
        let file = URL(fileURLWithPath: "/tmp/v2/Movie.en.zh-Hans.srt")
        let reburn = ReprocessWorkspace.subtitleTrack(kind: .importedFile, file: file, finishedTranslationLanguage: "zh-Hans")
        XCTAssertEqual(reburn.languageCode, "zh-Hans")
        XCTAssertTrue(TranslationLanguage.matches(source: reburn.languageCode, target: "zh-Hans"),
                      "The pipeline skips translation for a track already in the target language")
        XCTAssertEqual(reburn.sourceKind, .importedFile)
        XCTAssertEqual(reburn.metadata["path"], file.path)

        // A source subtitle, or a new recognition, is still translated.
        for language in [nil, "", "  "] as [String?] {
            let source = ReprocessWorkspace.subtitleTrack(kind: .importedFile, file: file, finishedTranslationLanguage: language)
            XCTAssertEqual(source.languageCode, "auto")
            XCTAssertFalse(TranslationLanguage.matches(source: source.languageCode, target: "zh-Hans"))
        }
        let recognized = ReprocessWorkspace.subtitleTrack(kind: .localASR, file: nil, finishedTranslationLanguage: nil)
        XCTAssertEqual(recognized.languageCode, "auto")
        XCTAssertEqual(recognized.provider, "whisper.cpp")
        XCTAssertTrue(recognized.metadata.isEmpty)
    }

    // MARK: What is checked about a stopped task

    func testStopFactsComeFromTheDiskAndFromRecognitionReadiness() {
        let video = URL(fileURLWithPath: "/tmp/a/Movie.mp4")
        let subtitle = URL(fileURLWithPath: "/tmp/a/Movie.en.srt")
        func facts(
            _ files: [URL], local: Bool = false, cloud: Bool = false, onDisk: Set<URL> = [],
            canLocal: Bool = true, canCloud: Bool = true
        ) -> ProcessingStopFacts {
            LibraryWorkspaceModel.stopFacts(
                resultFiles: files, usesLocalRecognition: local, usesCloudRecognition: cloud,
                fileExists: { onDisk.contains($0) },
                canRecognizeLocally: { canLocal }, canRecognizeInCloud: { canCloud }
            )
        }
        XCTAssertEqual(facts([video, subtitle], onDisk: [video]), ProcessingStopFacts())
        XCTAssertEqual(facts([video, subtitle], onDisk: [subtitle]), ProcessingStopFacts(videoIsMissing: true))
        XCTAssertEqual(facts([], local: true), ProcessingStopFacts(), "A download that kept nothing has no file to miss")

        // Recognition that left nothing and cannot run needs setting up.
        XCTAssertEqual(facts([video], local: true, onDisk: [video], canLocal: false),
                       ProcessingStopFacts(unavailableRecognition: .local))
        XCTAssertEqual(facts([video], cloud: true, onDisk: [video], canCloud: false),
                       ProcessingStopFacts(unavailableRecognition: .cloud))
        XCTAssertEqual(facts([video], local: true, cloud: true, onDisk: [video]), ProcessingStopFacts())
        // Not part of the task, or it already produced its subtitle: nothing to set up.
        XCTAssertEqual(facts([video], onDisk: [video], canLocal: false, canCloud: false), ProcessingStopFacts())
        XCTAssertEqual(facts([video, subtitle], local: true, cloud: true, onDisk: [video], canLocal: false, canCloud: false),
                       ProcessingStopFacts())
    }

    func testRecognitionReadinessIsOnlyAskedWhenItCouldBeTheReason() {
        let video = URL(fileURLWithPath: "/tmp/a/Movie.mp4")
        var asked = 0
        _ = LibraryWorkspaceModel.stopFacts(
            resultFiles: [video, URL(fileURLWithPath: "/tmp/a/Movie.en.srt")],
            usesLocalRecognition: true, usesCloudRecognition: true, fileExists: { _ in true },
            canRecognizeLocally: { asked += 1; return false }, canRecognizeInCloud: { asked += 1; return false }
        )
        _ = LibraryWorkspaceModel.stopFacts(
            resultFiles: [video], usesLocalRecognition: false, usesCloudRecognition: false, fileExists: { _ in true },
            canRecognizeLocally: { asked += 1; return false }, canRecognizeInCloud: { asked += 1; return false }
        )
        XCTAssertEqual(asked, 0)
    }

    // MARK: What the window is told

    func testASavedRecordRetriesInPlaceOnlyWhileItsVideoIsThere() throws {
        XCTAssertEqual(LibraryWorkspaceModel.savedRetryAction(canRedoMissingSteps: true), .retry)
        XCTAssertEqual(LibraryWorkspaceModel.savedRetryAction(canRedoMissingSteps: false), .downloadAgain)

        let saved = version(mode: "burnIn", source: .localASR, artifacts: [try artifact(.video, "Movie.mp4")])
        let item = MoongateCore.LibraryItem(title: "Movie", versions: [saved])
        let present = LibraryWorkspaceModel.savedPartialRetry(for: item) { _ in true }
        XCTAssertEqual(present?.plan.steps, [.transcribe, .translate, .burn])
        XCTAssertEqual(present?.plan.sourceVersionID, saved.id)
        XCTAssertNil(LibraryWorkspaceModel.savedPartialRetry(for: item) { _ in false })
        XCTAssertNil(LibraryWorkspaceModel.savedPartialRetry(for: MoongateCore.LibraryItem(title: "Empty", versions: [])) { _ in true })
    }

    func testRetryIsOfferedBesidePlayAndIsCalledRetry() {
        let id = UUID()
        func facts(primary: LibraryWorkspaceModel.ItemAction, secondaryRetry: Bool) -> BrowseItemActions.Facts {
            BrowseItemActions.Facts(
                primaryAction: { _ in primary },
                offersSecondaryRetry: { _ in secondaryRetry },
                canCancel: { _ in false },
                hasEditableQueuedOptions: { _ in false },
                canReprocess: { _ in true },
                hasFile: { _ in true },
                hasSourceLink: { _ in true },
                isPinned: { _ in false },
                canRemove: { _ in true },
                canTrash: { _ in true }
            )
        }
        // The video plays first; Retry finishes its subtitles; Reprocess changes options.
        let playable = BrowseItemActions.evaluate([id], facts: facts(primary: .play, secondaryRetry: true))
        XCTAssertEqual(playable.task.map(\.command), [.primary(.play), .retry, .reprocess])
        XCTAssertEqual(playable.entry(.retry)?.calls, [.perform(.retry, id)])
        // Recognition has to be set up first; Retry follows it.
        let fixFirst = BrowseItemActions.evaluate([id], facts: facts(primary: .prepareLocalRecognition, secondaryRetry: true))
        XCTAssertEqual(fixFirst.task.map(\.command), [.primary(.prepareLocalRecognition), .retry, .reprocess])
        // Video gone: the link is opened again, and no in-place Retry is promised.
        let gone = BrowseItemActions.evaluate([id], facts: facts(primary: .downloadAgain, secondaryRetry: false))
        XCTAssertEqual(gone.task.map(\.command), [.primary(.downloadAgain), .reprocess])

        for language in [AppLanguage.zhHans, .zhHant, .en] {
            let localizer = Localizer(language: language)
            XCTAssertEqual(BrowseItemCommand.retry.title(localizer: localizer), localizer.t(L.Common.retry))
            XCTAssertEqual(LibraryDisplay.actionTitle(.retry, localizer: localizer), localizer.t(L.Common.retry))
            XCTAssertNotEqual(
                LibraryDisplay.actionTitle(.retry, localizer: localizer),
                LibraryDisplay.actionTitle(.downloadAgain, localizer: localizer),
                "Retrying in place must not read as downloading again"
            )
        }
    }
}
