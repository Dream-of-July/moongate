import XCTest
@testable import MoongateRemoteCore

@MainActor
final class SavedSummaryLookupTests: XCTestCase {
    private func edition(_ title: String, revision: String? = "track") -> RemoteSummary {
        .init(cueCount: 1, overview: title, relations: [], chapters: [], sourceRevision: revision)
    }
    func testReimportedFileAndForeignOrUnknownOwnerCannotSendASummaryRPC() async throws {
        let old = RemoteFile(id:"salted-A", name:"clip", role:.original, size:20, container:"mp4")
        let new = RemoteFile(id:"salted-B", name:"clip", role:.original, size:20, container:"mp4")
        let resized = RemoteFile(id:"salted-A", name:"clip", role:.original, size:23, container:"mp4")
        let clock = Date(timeIntervalSince1970: 100)
        let item = RemoteItem(id:"same",title:"A",addedAt:clock,updatedAt:clock,files:[old])
        typealias Origin = SavedSummaryLookup.Origin
        let frozen = try XCTUnwrap(SavedSummaryLookup.Media(item: item, playing: old))
        XCTAssertNotNil(Origin.prove(host:"A",media:frozen,listing:item,kept:old,storedHost:nil))
        XCTAssertNotNil(Origin.prove(host:"A",media:frozen,listing:item,kept:nil,storedHost:nil))
        XCTAssertNil(Origin.prove(host:nil,media:frozen,listing:item,kept:nil,storedHost:nil))
        XCTAssertNil(Origin.prove(host:"A",media:nil,listing:item,kept:nil,storedHost:nil))
        for (file, host) in [(old,"B" as String?), (new,nil), (resized,nil), (new,"A")] {
            let proof = Origin.prove(host:"A",media:frozen,listing:item,kept:file,storedHost:host)
            XCTAssertNil(proof)
            let denied = try await SavedSummaryLookup.resolve(route:.mac,mayRead:true,local:nil,
                selectedRevision:nil,originVerified:proof != nil) { XCTFail("Wrong-source network read"); return self.edition("B") }
            XCTAssertEqual(denied,.differentItem)
        }
    }

    func testMountedFileAndInfoListingRefuseSameItemReplacementEvenWithIdenticalSubtitles() async throws {
        let old = RemoteFile(id:"salted-A", name:"clip", role:.original, size:20, container:"mp4")
        let proxy = RemoteFile(id:"variant", name:"proxy", role:.playbackCopy, size:18, container:"mp4")
        let next = RemoteFile(id:"salted-B", name:"clip", role:.original, size:20, container:"mp4")
        let time = Date(timeIntervalSince1970: 100)
        let item = RemoteItem(id:"same",title:"A",addedAt:time,updatedAt:time,files:[old,proxy])
        XCTAssertNil(SavedSummaryLookup.Media(item: item, playing: next))
        typealias Origin = SavedSummaryLookup.Origin
        for playing in [old, proxy, nil] {
            let proof = try XCTUnwrap(SavedSummaryLookup.Media(item: item, playing: playing))
            let before = try XCTUnwrap(Origin.prove(host:"A",media:proof,listing:item,kept:nil,storedHost:nil))
            var reordered = item
            reordered.files.reverse()
            XCTAssertEqual(Origin.prove(host:"A",media:proof,listing:reordered,kept:nil,storedHost:nil), before)

            for variant in [([next,proxy], time), ([old,proxy], time.addingTimeInterval(1)), ([old,old], time), ([], time)] {
                var current = item
                current.files = variant.0
                current.updatedAt = variant.1
                let after = Origin.prove(host:"A",media:proof,listing:current,kept:nil,storedHost:nil)
                XCTAssertNil(after, "Same item ID or subtitle edition does not prove the selected media.")
                let denied = try await SavedSummaryLookup.resolve(route:.mac,mayRead:true,local:nil,
                    selectedRevision:"same-caption-revision",originVerified:after != nil) {
                        XCTFail("Replacement requested from Mac"); return self.edition("wrong")
                    }
                XCTAssertEqual(denied,.differentItem)
            }

            do {
                _ = try await SavedSummaryLookup.resolve(route:.mac,mayRead:true,local:nil,
                    selectedRevision:"same-caption-revision",originVerified:true) {
                        var current = item
                        current.files = [next,proxy]
                        guard Origin.prove(host:"A",media:proof,listing:current,kept:nil,storedHost:nil) == before else {
                            throw CancellationError()
                        }
                        return self.edition("wrong", revision:"same-caption-revision")
                    }
                XCTFail("Mid-read replacement was rendered.")
            } catch is CancellationError {}
        }
    }

    func testOnlineSyncedCopyDoesNotMaskNewerMacReferenceOfSameTrack() async throws {
        let local = edition("A"), remote = edition("B")
        var calls = 0
        let actual = try await SavedSummaryLookup.resolve(route: .mac, mayRead: true, local: (local,.synced),
                                                          selectedRevision: "track", originVerified: true) { calls += 1; return remote }
        XCTAssertEqual(actual, .reference(remote,.mac)); XCTAssertEqual(calls,1)
    }
    func testHostReplacementUnseenByPhoneHasNoCurrentMediaOutcomeEvenWithExactCaptionEvidence() async throws {
        let old = RemoteFile(id: "A", name: "same.mp4", role: .original, size: 20, container: "mp4")
        let replacement = RemoteFile(id: "B", name: "same.mp4", role: .original, size: 20, container: "mp4")
        let date = Date(timeIntervalSince1970: 100)
        let phoneListing = RemoteItem(id: "same-id", title: "A", addedAt: date, updatedAt: date, files: [old])
        let frozen = try XCTUnwrap(SavedSummaryLookup.Media(item: phoneListing, playing: old))
        let origin = SavedSummaryLookup.Origin.prove(host: "mac", media: frozen, listing: phoneListing,
                                                     kept: nil, storedHost: nil)
        XCTAssertNotNil(origin)
        var hostListing = phoneListing
        hostListing.files = [replacement]
        // No new snapshot has reached the phone. App authorization may still
        // read the new Mac archive using the legacy item-only RPC.
        XCTAssertNil(SavedSummaryLookup.Origin.prove(host: "mac", media: frozen, listing: hostListing,
                                                    kept: nil, storedHost: nil))
        let track = RemoteSubtitles(originalLanguage: "en", targetLanguage: nil, cues: [
            .init(start: 12.25, end: 13, original: "Identical captions")
        ])
        let revision = try track.summaryRevision()
        let cue = try XCTUnwrap(RemoteSummary.CueReference(index: 0, cues: track.cues))
        let chapter = RemoteSummary.Chapter(title: "Archived chapter", lead: "Readable", seconds: cue.start,
            jpeg: Data([1]), frameSeconds: cue.start, paragraphs: [], relations: [], evidence: cue, pictureCue: cue)
        let remote = RemoteSummary(cueCount: 1, overview: "Mac B", relations: [], chapters: [chapter],
                                   sourceRevision: revision)
        XCTAssertEqual(remote.evidence(in: track)?.verified(cue), cue, "Caption-only evidence would have passed V2")
        let actual = try await SavedSummaryLookup.resolve(route: .mac, mayRead: true, local: nil,
                                                            selectedRevision: revision, originVerified: origin != nil) {
            remote
        }
        XCTAssertEqual(actual, .reference(remote, .mac))
        for local in [SavedSummaryLookup.Copy.phone, .synced] {
            let cached = try await SavedSummaryLookup.resolve(route: .offlineCopy, mayRead: false, local: (remote, local),
                selectedRevision: revision, originVerified: false) { XCTFail("Offline must not read Mac"); return remote }
            XCTAssertEqual(cached, .reference(remote, .local(local)),
                           "Neither existing on-device cache stores the file used to create the archive.")
        }
    }

    func testOfflineAndConflictUseVerifiedLocalCopyWithoutNetworkingOrOverwriting() async throws {
        let local = edition("A")
        for (route,state) in [(SummaryRoute.offlineCopy,SavedSummaryLookup.Copy.synced),
                              (.mac,.conflict), (.mac,.unsynced), (.mac,.changed), (.phone,.phone)] {
            let actual = try await SavedSummaryLookup.resolve(route: route, mayRead: true, local: (local,state),
                                                              selectedRevision: "track", originVerified: true) { XCTFail(); return self.edition("B") }
            XCTAssertEqual(actual, .reference(local,.local(state)))
        }
    }
    func testConnectionFailureCanFallBackButMissingOrMismatchedSourcesCannotMasqueradeAsCurrent() async throws {
        let local = edition("A")
        func resolve(_ saved: RemoteSummary?, _ get: @escaping () throws -> RemoteSummary) async throws -> SavedSummaryLookup.Outcome {
            try await SavedSummaryLookup.resolve(route: .mac, mayRead: true, local: saved.map { ($0,.synced) },
                                                 selectedRevision: "track", originVerified: true) { try get() }
        }
        let fallback = try await resolve(local) { throw URLError(.networkConnectionLost) }
        XCTAssertEqual(fallback, .reference(local,.connectionFallback))
        let missing = try await resolve(local) { throw RemoteFailure(.notFound, "Missing") }
        XCTAssertEqual(missing,.noRemote)
        let mismatch = try await resolve(nil) { self.edition("B",revision:"other") }
        XCTAssertEqual(mismatch,.reference(edition("B",revision:"other"),.unlinkedMacEdition))
        let mismatchFallback = try await resolve(local) { self.edition("B",revision:"other") }
        XCTAssertEqual(mismatchFallback,.reference(local,.differentMacTrack))
        let legacy = self.edition("B",revision:nil)
        let unverified = try await resolve(nil) { legacy }
        XCTAssertEqual(unverified,.reference(legacy,.legacyMac))
        do {
            _ = try await resolve(local) { throw CancellationError() }
            XCTFail("Replaced owner or cancelled lookup must not produce a cache result.")
        } catch is CancellationError {}
    }
    func testOnlyTypedArchiveSizeFailureDirectsToMacWithoutRestoringStaleCopy() async throws {
        let cached = edition("Synced copy without current file proof")
        for sample in ["Host size check", "Transport frame cap"] {
            let result = try await SavedSummaryLookup.resolve(route: .mac, mayRead: true, local: (cached, .synced),
                selectedRevision: "track", originVerified: true) { throw RemoteFailure(.outOfRange, sample) }
            XCTAssertEqual(result, .tooLargeOnMac)
        }
        let misleadingText = try await SavedSummaryLookup.resolve(route: .mac, mayRead: true, local: nil,
            selectedRevision: "track", originVerified: true) { throw RemoteFailure(.badRequest, "This archive is too large") }
        XCTAssertEqual(misleadingText, .retry, "Display text must not determine failure type.")
        let lostConnection = try await SavedSummaryLookup.resolve(route: .mac, mayRead: true, local: nil,
            selectedRevision: "track", originVerified: true) { throw URLError(.networkConnectionLost) }
        XCTAssertEqual(lostConnection, .retry)
    }

    func testNotPairedAsksForPairingWithoutShowingTheOldMacsCopy() async throws {
        let cached = edition("Synced copy")
        for local in [nil, (cached, SavedSummaryLookup.Copy.synced)] {
            var reads = 0
            let result = try await SavedSummaryLookup.resolve(route: .mac, mayRead: true, local: local,
                selectedRevision: "track", originVerified: true) { reads += 1; throw RemoteFailure(.notPaired, "检查网络") }
            XCTAssertEqual(result, .notPaired)
            XCTAssertEqual(reads, 1, "No automatic retry")
        }
    }

    func testGlossFormattingMayChangeDigestWithoutRemovingTheAuthorizedArchive() async throws {
        let original = RemoteCue(start:0,end:1,original:"A term",translation:"术语")
        let glossed = RemoteCue(start:0,end:1,original:"A term",translation:"术语（term）")
        let fileTrack = RemoteSubtitles(originalLanguage:"en",targetLanguage:"zh",cues:[original])
        let phoneTrack = RemoteSubtitles(originalLanguage:"en",targetLanguage:"zh",cues:[glossed])
        let left = try fileTrack.summaryRevision(), right = try phoneTrack.summaryRevision()
        XCTAssertNotEqual(left,right)
        let doc = edition("Saved archive",revision:left)
        let read = try await SavedSummaryLookup.resolve(route:.mac,mayRead:true,local:nil,
                    selectedRevision:right,originVerified:true) { doc }
        XCTAssertEqual(read, .reference(doc,.unlinkedMacEdition))
        let denied = try await SavedSummaryLookup.resolve(route:.mac,mayRead:true,local:nil,
                    selectedRevision:right,originVerified:false) { XCTFail("No read for another file"); return doc }
        XCTAssertEqual(denied,.differentItem)
    }
    func testUnpairedLocalAndOldHostDoNotRequestAnythingButMissingLocalTrackCanReadExactPairedArchive() async throws {
        let remote = edition("B")
        for (route,expect) in [(SummaryRoute.unavailable,SavedSummaryLookup.Outcome.reconnect),
                               (.offlineCopy,.reconnect),(.phone,.noLocal),(.mac,.unsupported)] {
            let actual = try await SavedSummaryLookup.resolve(route: route, mayRead: false, local: nil, selectedRevision: nil, originVerified: true)
            { XCTFail(); return remote }
            XCTAssertEqual(actual,expect)
        }
        let actual = try await SavedSummaryLookup.resolve(route: .mac, mayRead: true, local: nil, selectedRevision: nil, originVerified: true) { remote }
        XCTAssertEqual(actual,.reference(remote,.mac))
    }
}
