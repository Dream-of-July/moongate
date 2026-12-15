import Foundation
import MoongateCore
import MoongateMobileCore
import SwiftUI
import XCTest
@testable import Moongate

@MainActor
final class GridTests: XCTestCase {
    // MARK: Type to select

    func testTheFirstTitleShownWithThePrefixIsChosen() {
        let items = titled(["Zebra", "apple pie", "Apple", "Ápex"])
        XCTAssertEqual(TypeSelection.match("app", in: items, current: nil), items[1].id, "Order shown, any case")
        XCTAssertEqual(TypeSelection.match("APPLE", in: items, current: nil), items[1].id)
        XCTAssertEqual(TypeSelection.match("ape", in: items, current: nil), items[3].id, "Accents do not count")
        XCTAssertEqual(TypeSelection.match("z", in: items, current: items[2].id), items[0].id)
        XCTAssertNil(TypeSelection.match("q", in: items, current: nil))
        XCTAssertNil(TypeSelection.match("", in: items, current: nil))
    }

    func testTitlesMatchFromTheirStartOnly() {
        let items = titled(["  Moon", "Honeymoon", "ｍｏｏｎ２"])
        XCTAssertEqual(TypeSelection.match("moon", in: items, current: nil), items[0].id, "Leading spaces are skipped")
        XCTAssertEqual(TypeSelection.match("moon2", in: Array(items.dropFirst()), current: nil), items[2].id,
                       "Full-width letters match")
        XCTAssertNil(TypeSelection.match("ymoon", in: items, current: nil))
    }

    func testTypingOneLetterAgainGoesToTheNextTitleWithIt() {
        let items = titled(["Banana", "Berry", "Apple", "Blue"])
        XCTAssertEqual(TypeSelection.match("b", in: items, current: nil), items[0].id)
        XCTAssertEqual(TypeSelection.match("bb", in: items, current: items[0].id), items[1].id)
        XCTAssertEqual(TypeSelection.match("bbb", in: items, current: items[1].id), items[3].id)
        XCTAssertEqual(TypeSelection.match("bbbb", in: items, current: items[3].id), items[0].id, "It wraps around")
        XCTAssertEqual(TypeSelection.match("bb", in: items, current: items[2].id), items[0].id)
        let withDouble = titled(["Bob", "Bbq"])
        XCTAssertEqual(TypeSelection.match("bb", in: withDouble, current: withDouble[0].id), withDouble[1].id,
                       "A title that starts with the whole search wins")
    }

    func testAPauseStartsANewSearch() {
        let start = Date(timeIntervalSince1970: 1000)
        var typing = TypeSelection(timeout: 1)
        XCTAssertFalse(typing.isTyping(at: start))
        XCTAssertEqual(typing.type("a", at: start), "a")
        XCTAssertTrue(typing.isTyping(at: start.addingTimeInterval(0.5)))
        XCTAssertEqual(typing.type("b", at: start.addingTimeInterval(0.5)), "ab")
        XCTAssertEqual(typing.type("c", at: start.addingTimeInterval(1.4)), "abc", "Each key restarts the wait")
        XCTAssertFalse(typing.isTyping(at: start.addingTimeInterval(2.5)))
        XCTAssertEqual(typing.type("x", at: start.addingTimeInterval(2.5)), "x")
        typing.reset()
        XCTAssertEqual(typing.type("y", at: start.addingTimeInterval(2.6)), "y")
    }

    func testOnlyPrintableKeysSearchAndSpaceOnlyContinues() {
        XCTAssertTrue(TypeSelection.isSearchable("a", continuing: false))
        XCTAssertTrue(TypeSelection.isSearchable("7", continuing: false))
        XCTAssertTrue(TypeSelection.isSearchable("月", continuing: false))
        XCTAssertFalse(TypeSelection.isSearchable(" ", continuing: false), "Space is Quick Look")
        XCTAssertTrue(TypeSelection.isSearchable(" ", continuing: true), "…unless a search is being typed")
        XCTAssertFalse(TypeSelection.isSearchable("\r", continuing: true))
        XCTAssertFalse(TypeSelection.isSearchable("\u{1B}", continuing: true))
        XCTAssertFalse(TypeSelection.isSearchable("\u{F701}", continuing: true), "Arrow keys")
        XCTAssertFalse(TypeSelection.isSearchable("", continuing: true))
    }

    // MARK: Dragging out

    func testOnlyFinishedItemsWithAFileAreDraggedOut() {
        let done = card("done")
        let running = card("running", activity: .init(progress: 0.4, isPaused: false, detail: ""))
        let paused = card("paused", activity: .init(progress: 0.4, isPaused: true, detail: ""))
        let noFile = card("no file")
        let waiting = card("waiting")
        let other = card("other done")
        let files: [UUID: URL] = [
            done.id: URL(fileURLWithPath: "/tmp/done.mp4"),
            running.id: URL(fileURLWithPath: "/tmp/running.mp4"),
            paused.id: URL(fileURLWithPath: "/tmp/paused.mp4"),
            waiting.id: URL(fileURLWithPath: "/tmp/waiting.mp4"),
            other.id: URL(fileURLWithPath: "/tmp/other.srt"),
        ]
        let cards = [done, running, paused, noFile, waiting, other]
        let urls = BrowseModel.draggableFiles(
            [other.id, done.id, running.id, paused.id, noFile.id, waiting.id, UUID()],
            in: cards,
            isBusy: { $0 == waiting.id },
            fileURL: { files[$0] }
        )
        XCTAssertEqual(urls.map(\.lastPathComponent), ["other.srt", "done.mp4"], "In the order asked, several files")
    }

    // MARK: Cover size

    // MARK: Cover shape

    /// The cover takes its corner from the selection ring around it: drawn, it
    /// is the ring's radius less the gap, and the ring keeps its own radius.
    func testTheCoverIsConcentricWithItsSelectionRing() throws {
        let margin: CGFloat = 10
        let scale: CGFloat = 4
        func drawn(showsRing: Bool) throws -> NSBitmapImageRep {
            let view = Color.red
                .frame(width: 208, height: 117)
                .modifier(CoverFrame(ring: .blue, showsRing: showsRing))
                .padding(margin)
            let renderer = ImageRenderer(content: view)
            renderer.scale = scale
            let data = try XCTUnwrap(renderer.nsImage?.tiffRepresentation)
            return try XCTUnwrap(NSBitmapImageRep(data: data))
        }
        /// How far along the diagonal from `corner` the first drawn point is.
        /// A corner of radius r is first met at r × (1 − 1/√2).
        func radius(in bitmap: NSBitmapImageRep, from corner: CGFloat, where drawn: (NSColor) -> Bool) -> CGFloat {
            let start = Int(corner * scale)
            for step in 0 ..< 200 {
                if let color = bitmap.colorAt(x: start + step, y: start + step), drawn(color) {
                    return CGFloat(step) / scale / (1 - 1 / 2.0.squareRoot())
                }
            }
            return .infinity
        }

        let cover = try drawn(showsRing: false)
        XCTAssertEqual(
            radius(in: cover, from: margin) { $0.alphaComponent > 0.5 }, CoverFrame.coverRadius, accuracy: 1,
            "The cover's corner is the ring's radius less the gap"
        )
        XCTAssertEqual(CoverFrame.coverRadius, 12, "The radius the covers always had")
        XCTAssertEqual(cover.pixelsWide, Int((208 + 2 * margin) * scale), "The ring's room adds nothing to the layout")

        let selected = try drawn(showsRing: true)
        XCTAssertEqual(
            radius(in: selected, from: margin - CoverFrame.ringGap) { $0.alphaComponent > 0.5 && $0.blueComponent > 0.5 },
            CoverFrame.ringRadius, accuracy: 1, "The ring's outer corner"
        )
    }

    func testCoverSizeStepsClampAndPersist() throws {
        let suite = "GridTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(CoverSize.savedStep(in: defaults), CoverSize.defaultStep)
        XCTAssertEqual(CoverSize.minimumWidth(step: CoverSize.defaultStep), CoverCell.minimumWidth,
                       "The default keeps the size the grid always had")

        CoverSize.save(CoverSize.largestStep + 3, in: defaults)
        XCTAssertEqual(CoverSize.savedStep(in: defaults), CoverSize.largestStep)
        CoverSize.save(-2, in: defaults)
        XCTAssertEqual(CoverSize.savedStep(in: defaults), 0)
        CoverSize.save(1, in: defaults)
        XCTAssertEqual(UserDefaults(suiteName: suite)?.integer(forKey: CoverSize.defaultsKey), 1)

        defaults.set(99, forKey: CoverSize.defaultsKey)
        XCTAssertEqual(CoverSize.savedStep(in: defaults), CoverSize.largestStep, "A saved value out of range")

        let widths = (0...CoverSize.largestStep).map { CoverSize.minimumWidth(step: $0) }
        XCTAssertEqual(widths, widths.sorted())
        XCTAssertEqual(Set(widths).count, widths.count, "Every step changes the size")
        XCTAssertEqual(CoverSize.minimumWidth(step: 50), widths.last)
    }

    func testLargerCoversMeanFewerColumns() {
        let small = CoverLayout.itemSize(forWidth: 1200, spacing: 20, minimumWidth: CoverSize.minimumWidths[0])
        let large = CoverLayout.itemSize(
            forWidth: 1200, spacing: 20, minimumWidth: CoverSize.minimumWidths[CoverSize.largestStep]
        )
        XCTAssertLessThan(small.width, large.width)
        XCTAssertGreaterThanOrEqual(large.width, CoverSize.minimumWidths[CoverSize.largestStep])
    }

    // MARK: Delete key

    func testDeleteAsksAboutTheVideosMoveToTrashActsOn() {
        let a = UUID(), b = UUID()
        let entry = BrowseItemEntry(command: .moveToTrash, targets: [a, b])
        XCTAssertEqual(BrowseModel.deleteKeyRequest(BrowseItemActions(removal: [entry])), .confirm([a, b]),
                       "Delete asks first, as the menu does")
        let busy = BrowseItemEntry(command: .moveToTrash, targets: [], isEnabled: false)
        XCTAssertEqual(BrowseModel.deleteKeyRequest(BrowseItemActions(removal: [busy])), .busy,
                       "Only videos still being worked on: a notice says why")
        XCTAssertEqual(BrowseModel.deleteKeyRequest(BrowseItemActions()), .nothing)
    }

    func testDeleteSkipsVideosStillBeingWorkedOn() {
        let done = UUID(), running = UUID()
        let actions = BrowseItemActions.evaluate([done, running], facts: BrowseItemActions.Facts(
            primaryAction: { _ in nil }, offersSecondaryRetry: { _ in false }, canCancel: { $0 == running },
            hasEditableQueuedOptions: { _ in false }, canReprocess: { _ in false }, hasFile: { _ in true },
            hasSourceLink: { _ in false }, isPinned: { _ in false }, canTrash: { $0 != running }
        ))
        XCTAssertEqual(BrowseModel.deleteKeyRequest(actions), .confirm([done]))
    }

    // MARK: Records leaving

    func testSeveralRecordsLeaveTogether() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MoongateGridTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LibraryStore(directory: directory)
        let items = ["One", "Two", "Three"].map(libraryItem)
        try await store.save(LibraryEnvelope(items: items))

        let result = await LibraryWorkspaceModel.removeRecords([items[2].id, UUID(), items[0].id], from: store)
        XCTAssertNil(result.error)
        XCTAssertEqual(result.removed.map(\.id), [items[2].id, items[0].id], "An unknown id is skipped")
        let afterRemoval = try await store.load().items.map(\.id)
        XCTAssertEqual(afterRemoval, [items[1].id])
    }

    func testARecordTheCheckTurnsDownStays() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MoongateGridTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LibraryStore(directory: directory)
        let items = ["One", "Two"].map(libraryItem)
        try await store.save(LibraryEnvelope(items: items))
        let keep = items[1].id

        let result = await LibraryWorkspaceModel.removeRecords(items.map(\.id), from: store) { $0.id != keep }
        XCTAssertNil(result.error)
        XCTAssertEqual(result.removed.map(\.id), [items[0].id])
        let left = try await store.load().items.map(\.id)
        XCTAssertEqual(left, [keep], "A record that changed since it was checked is kept")
    }

    func testAFailedRemovalTakesNothingAway() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MoongateGridTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = ["One", "Two"].map(libraryItem)
        let writes = WriteCounter()
        let store = LibraryStore(directory: directory) { data, url in
            // The first save sets up the library; the removal's save fails.
            guard writes.next() <= 1 else { throw WriteFailure.injected }
            try data.write(to: url, options: .atomic)
        }
        try await store.save(LibraryEnvelope(items: items))

        let result = await LibraryWorkspaceModel.removeRecords(items.map(\.id), from: store)
        XCTAssertEqual(result.removed, [])
        XCTAssertNotNil(result.error)
        let left = try await store.load().items.map(\.id)
        XCTAssertEqual(left, items.map(\.id), "Every record is still there")
    }

    func testSeveralRecordsLeaveInOneWrite() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MoongateGridTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = ["One", "Two", "Three", "Four"].map(libraryItem)
        let writes = WriteCounter()
        let store = LibraryStore(directory: directory) { data, url in
            _ = writes.next()
            try data.write(to: url, options: .atomic)
        }
        try await store.save(LibraryEnvelope(items: items))
        let before = writes.next()

        let result = await LibraryWorkspaceModel.removeRecords([items[3].id, items[1].id, items[3].id], from: store)
        XCTAssertEqual(result.removed.map(\.id), [items[3].id, items[1].id], "Asked twice, given once")
        XCTAssertEqual(writes.next(), before + 2, "One write for the whole selection")

        let nothing = await LibraryWorkspaceModel.removeRecords([UUID()], from: store)
        XCTAssertEqual(nothing.removed, [])
        XCTAssertNil(nothing.error)
        XCTAssertEqual(writes.next(), before + 3, "Nothing to remove writes nothing")
    }

    // MARK: Trashing several

    func testTrashTakesEveryVideoThatIsNotRunning() {
        let running = UUID()
        let fileless = UUID()
        let a = UUID()
        let b = UUID()
        let files: [UUID: [URL]] = [
            a: [URL(fileURLWithPath: "/tmp/a.mp4")],
            b: [URL(fileURLWithPath: "/tmp/b.mp4"), URL(fileURLWithPath: "/tmp/b.srt")],
            running: [URL(fileURLWithPath: "/tmp/r.mp4")],
        ]
        let plan = LibraryWorkspaceModel.trashPlan(
            [a, running, fileless, b, a],
            isRunning: { $0 == running },
            files: { files[$0] ?? [] }
        )
        XCTAssertEqual(plan.targets.map(\.id), [a, b], "Asked twice, taken once")
        XCTAssertEqual(plan.targets.last?.urls.count, 2)
        XCTAssertEqual(plan.running, [running])
        XCTAssertEqual(plan.withoutFile, [fileless], "No files: only its record goes")
    }

    func testTheConfirmationSaysWhenOnlyRecordsGo() {
        typealias Wording = TrashConfirmationWording
        XCTAssertEqual(Wording.detailKey(several: false, hasFiles: true), L.Library.moveToTrashDetail)
        XCTAssertEqual(Wording.detailKey(several: true, hasFiles: true), L.Library.moveSeveralToTrashDetail)
        XCTAssertEqual(Wording.detailKey(several: false, hasFiles: false), L.Library.deleteRecordDetail)
        XCTAssertEqual(Wording.detailKey(several: true, hasFiles: false), L.Library.deleteSeveralRecordsDetail)
        XCTAssertEqual(Wording.buttonKey(hasFiles: true), L.Library.moveToTrash, "The action keeps its name")
        XCTAssertEqual(Wording.buttonKey(hasFiles: false), L.Library.deleteRecord)

        let chinese = Localizer(language: .zhHans)
        XCTAssertEqual(Wording.title(count: 1, hasFiles: true, localizer: chinese), "将文件移到废纸篓？")
        XCTAssertEqual(Wording.title(count: 1, hasFiles: false, localizer: chinese), "从资料库删除这个视频？")
        XCTAssertEqual(Wording.title(count: 3, hasFiles: false, localizer: chinese), "从资料库删除 3 个视频？")
        XCTAssertEqual(Wording.title(count: 2, hasFiles: true, localizer: Localizer(language: .en)),
                       "Move the files of 2 videos to the Trash?")

        // One video is named, so it is clear which one goes; a long title is cut.
        XCTAssertEqual(Wording.title(count: 1, hasFiles: true, name: "第 2 集", localizer: chinese), "将“第 2 集”移到废纸篓？")
        let long = String(repeating: "长", count: 60)
        XCTAssertEqual(
            Wording.title(count: 1, hasFiles: true, name: long, localizer: chinese),
            "将“" + String(repeating: "长", count: Wording.nameLimit - 1) + "…”移到废纸篓？"
        )
        XCTAssertEqual(Wording.title(count: 2, hasFiles: true, name: "x", localizer: chinese), "将 2 个视频的文件移到废纸篓？")

        // Videos a task still works on are left out, and the dialog says so.
        XCTAssertEqual(
            Wording.detail(several: true, hasFiles: true, skipped: 2, localizer: chinese),
            chinese.t(L.Library.moveSeveralToTrashDetail) + "\n另有 2 个正在处理，不会删除。"
        )
        XCTAssertEqual(
            Wording.detail(several: true, hasFiles: true, skipped: 0, localizer: chinese),
            chinese.t(L.Library.moveSeveralToTrashDetail)
        )
    }

    func testSeveralVideosGoToTheTrashAndTheirRecordsLeaveInOneWrite() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MoongateGridTests-\(UUID().uuidString)", isDirectory: true)
        let media = directory.appendingPathComponent("media", isDirectory: true)
        let trashed = directory.appendingPathComponent("trash", isDirectory: true)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: trashed, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("library", isDirectory: true), withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = ["One", "Two", "Three", "Four"].map(libraryItem)
        let writes = WriteCounter()
        let store = LibraryStore(directory: directory.appendingPathComponent("library", isDirectory: true)) { data, url in
            _ = writes.next()
            try data.write(to: url, options: .atomic)
        }
        try await store.save(LibraryEnvelope(items: items))
        let before = writes.next()

        func file(_ name: String) throws -> URL {
            let url = media.appendingPathComponent(name)
            try Data("x".utf8).write(to: url)
            return url
        }
        let files: [UUID: [URL]] = [
            items[0].id: [try file("one.mp4"), try file("one.srt")],
            items[1].id: [try file("two.mp4")],
            // Three's file cannot be moved; Four has none.
            items[2].id: [try file("three.mp4")],
        ]
        let plan = LibraryWorkspaceModel.trashPlan(items.map(\.id), isRunning: { _ in false }, files: { files[$0] ?? [] })
        let outcome = LibraryWorkspaceModel.trashFiles(of: plan.targets) { url in
            if url.lastPathComponent == "three.mp4" { throw WriteFailure.injected }
            try FileManager.default.moveItem(at: url, to: trashed.appendingPathComponent(url.lastPathComponent))
        }
        XCTAssertEqual(outcome.moved, [items[0].id, items[1].id])
        XCTAssertEqual(outcome.failed, [items[2].id])
        XCTAssertEqual(plan.withoutFile, [items[3].id])
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: trashed.path).sorted(),
            ["one.mp4", "one.srt", "two.mp4"]
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: media.appendingPathComponent("three.mp4").path),
                      "A file that could not move stays")

        // As `moveArtifactsToTrash(itemIDs:)` does: moved videos and videos without files leave.
        let removal = await LibraryWorkspaceModel.removeRecords(outcome.moved + plan.withoutFile, from: store)
        XCTAssertNil(removal.error)
        XCTAssertEqual(writes.next(), before + 2, "One write for every record that leaves")
        let left = try await store.load().items.map(\.id)
        XCTAssertEqual(left, [items[2].id], "Only the video whose file could not move keeps its record")
    }

    func testOneMessageSaysWhatHappenedToEveryVideo() {
        let ids = (0..<6).map { _ in UUID() }
        let plan = LibraryWorkspaceModel.TrashPlan(
            targets: [], running: [ids[0]], withoutFile: [ids[1], ids[2]]
        )
        let outcome = LibraryWorkspaceModel.TrashOutcome(moved: [ids[3], ids[4]], failed: [ids[5]])
        XCTAssertEqual(
            LibraryWorkspaceModel.trashSummary(plan: plan, outcome: outcome),
            [
                CoreL10n.t(L.Library.trashMovedCount, 2),
                CoreL10n.t(L.Library.trashRemovedWithoutFileCount, 2),
                CoreL10n.t(L.Library.trashSkippedRunningCount, 1),
                CoreL10n.t(L.Library.trashFailedCount, 1),
            ].joined(separator: " · ")
        )
        XCTAssertEqual(
            LibraryWorkspaceModel.trashSummary(plan: LibraryWorkspaceModel.TrashPlan(), outcome: LibraryWorkspaceModel.TrashOutcome(moved: ids)),
            CoreL10n.t(L.Library.trashMovedCount, 6)
        )
        let english = Localizer(language: .en)
        XCTAssertEqual(english.t(L.Library.trashRemovedWithoutFileCount, 2), "Deleted, no files: 2")
        XCTAssertEqual(english.t(L.Library.deletedVideosRemovedCount, 3), "Removed 3 videos whose files were deleted")
    }

    // MARK: List columns

    func testColumnsMapToTheLibraryOrder() {
        XCTAssertEqual(BrowseModel.listSortOrder(for: .recent), [])
        for order in [BrowseOrder.title, .added] {
            XCTAssertEqual(BrowseModel.browseOrder(for: BrowseModel.listSortOrder(for: order)), order)
        }
        // Clicking the sorted column again turns it around, as everywhere on the Mac.
        var reversed = BrowseModel.titleComparator
        reversed.order = .reverse
        XCTAssertEqual(BrowseModel.browseOrder(for: [reversed]), .title)
        XCTAssertEqual(BrowseModel.browseSort(for: [reversed])?.reversed, true, "Clicking again reverses")
        XCTAssertEqual(BrowseModel.browseSort(for: [BrowseModel.titleComparator])?.reversed, false)
        var oldestFirst = BrowseModel.addedComparator
        oldestFirst.order = .forward
        XCTAssertEqual(BrowseModel.browseSort(for: [oldestFirst])?.order, .added)
        XCTAssertEqual(BrowseModel.browseSort(for: [oldestFirst])?.reversed, true)
        for order in [BrowseOrder.title, .added] {
            let sort = BrowseModel.browseSort(for: BrowseModel.listSortOrder(for: order, reversed: true))
            XCTAssertEqual(sort?.order, order)
            XCTAssertEqual(sort?.reversed, true, "The arrow shows the reversed direction")
        }
        XCTAssertNil(BrowseModel.browseOrder(for: []))
        XCTAssertNil(BrowseModel.browseOrder(for: [KeyPathComparator(\ItemCard.site)]))

        let cards = [card("b", added: 1), card("a", added: 3), card("c", added: 2)]
        XCTAssertEqual(
            cards.sorted(using: BrowseModel.addedComparator).map(\.title),
            BrowseOrder.added.sorted(cards).map(\.title),
            "The column's arrow agrees with the order shown"
        )
        XCTAssertEqual(
            cards.sorted(using: BrowseModel.titleComparator).map(\.title),
            BrowseOrder.title.sorted(cards).map(\.title)
        )
        XCTAssertEqual(
            cards.sorted(using: BrowseModel.listSortOrder(for: .title, reversed: true)).map(\.title),
            BrowseOrder.title.sorted(cards, reversed: true).map(\.title),
            "Reversed, the arrow still agrees"
        )
    }

    /// A pin means the same in every order: pinned videos come first, also reversed.
    func testPinnedVideosComeFirstInEveryOrder() {
        var pinned = card("z", added: 1)
        pinned = ItemCard(
            id: pinned.id, title: pinned.title, coverURL: nil, status: pinned.status, activity: nil, failure: nil,
            isPinned: true, site: pinned.site, addedAt: pinned.addedAt
        )
        let cards = [card("b", added: 2), pinned, card("a", added: 3)]
        for order in BrowseOrder.allCases {
            for reversed in [false, true] {
                XCTAssertEqual(order.sorted(cards, reversed: reversed).first?.title, "z", "\(order) reversed: \(reversed)")
            }
        }
        XCTAssertEqual(BrowseOrder.title.sorted(cards).map(\.title), ["z", "a", "b"])
        XCTAssertEqual(BrowseOrder.title.sorted(cards, reversed: true).map(\.title), ["z", "b", "a"])
        XCTAssertEqual(BrowseOrder.added.sorted(cards).map(\.title), ["z", "a", "b"], "Newest first")
        XCTAssertEqual(BrowseOrder.added.sorted(cards, reversed: true).map(\.title), ["z", "b", "a"])
        XCTAssertTrue(BrowseOrder.title.isAscending(reversed: false))
        XCTAssertFalse(BrowseOrder.added.isAscending(reversed: false), "Newest first is descending")
        XCTAssertEqual(BrowseOrder.added.reversed(forAscending: true), true)
    }

    // MARK: Helpers

    private func titled(_ titles: [String]) -> [(id: UUID, title: String)] {
        titles.map { (UUID(), $0) }
    }

    private func card(_ title: String, added: TimeInterval = 0, activity: ItemCard.Activity? = nil) -> ItemCard {
        ItemCard(
            id: UUID(), title: title, coverURL: nil,
            status: LibraryStatusLine(text: "", symbol: "", tone: .normal),
            activity: activity, failure: nil, isPinned: false, site: "",
            addedAt: Date(timeIntervalSince1970: added)
        )
    }

    private func libraryItem(_ title: String) -> MoongateCore.LibraryItem {
        let processing = ProcessingSummary(
            state: .completed, stage: .complete, progress: 1, updatedAt: Date(timeIntervalSince1970: 100)
        )
        return LibraryItem(
            title: title,
            versions: [LibraryVersion(number: 1, processing: processing, createdAt: Date(timeIntervalSince1970: 100))],
            createdAt: Date(timeIntervalSince1970: 100),
            updatedAt: Date(timeIntervalSince1970: 100)
        )
    }

    private enum WriteFailure: Error { case injected }

    private final class WriteCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        func next() -> Int {
            lock.lock()
            defer { lock.unlock() }
            count += 1
            return count
        }
    }
}
