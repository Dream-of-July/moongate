import MoongateCore
import MoongateMobileCore
import XCTest
@testable import Moongate

@MainActor
final class BrowsePresentationTests: XCTestCase {
    // MARK: Failure

    func testItemsThatAreFineWorkingOrCancelledHaveNoFailure() {
        for state in LibraryItemState.allCases {
            let kind = Failure.kind(state: state, attention: nil, linkFailure: nil)
            switch state {
            case .needsAttention, .failed, .partialSuccess, .interrupted:
                XCTAssertNotNil(kind, "\(state)")
            default:
                XCTAssertNil(kind, "\(state)")
            }
        }
        XCTAssertNil(Failure.kind(state: .completed, attention: .fileMissing, linkFailure: .network))
        XCTAssertNil(Failure.kind(state: nil, attention: nil, linkFailure: nil))
    }

    func testTheLiveReasonWinsOverTheSavedOne() {
        XCTAssertEqual(
            Failure.kind(state: .failed, attention: .processingFailed, linkFailure: .componentOutdated),
            .componentOutdated
        )
        XCTAssertEqual(
            Failure.kind(state: .needsAttention, attention: .loginRequired, linkFailure: .other),
            .signInRequired,
            "An unexplained live failure must not hide a saved reason"
        )
    }

    func testUnfinishedSubtitlesAndInterruptionsAreNamed() {
        XCTAssertEqual(
            Failure.kind(state: .partialSuccess, attention: .processingFailed, linkFailure: nil),
            .subtitlesUnfinished
        )
        XCTAssertEqual(Failure.kind(state: .interrupted, attention: nil, linkFailure: nil), .interrupted)
        XCTAssertEqual(Failure.kind(state: .failed, attention: nil, linkFailure: nil), .other)
    }

    // MARK: Note

    func testAnUntouchedNoteFollowsTheSavedOneAndIsNeverWrittenBack() {
        var note = NoteDraft(saved: "old")
        note.savedNoteChanged(to: "written elsewhere")
        XCTAssertEqual(note.text, "written elsewhere")
        XCTAssertFalse(note.isEdited)
    }

    func testTypingSurvivesASaveThatArrivesLate() {
        var note = NoteDraft(saved: nil)
        note.text = "a"
        XCTAssertTrue(note.isEdited)
        note.text = "ab"
        note.savedNoteChanged(to: "a")
        XCTAssertEqual(note.text, "ab")
        XCTAssertTrue(note.isEdited)
        note.text = ""
        XCTAssertTrue(note.isEdited, "Clearing it again has to remove the saved text")
    }

    func testB5F1RevertingWhileSaveInFlightPreservesLastInput() throws {
        var note = NoteDraft(saved: "old")
        note.text = "new"
        XCTAssertTrue(note.isEdited)
        let first = try XCTUnwrap(note.takeEdit())
        // The save of "new" is already in flight when the user retypes "old".
        note.text = "old"
        note.savedNoteChanged(to: "new")
        XCTAssertEqual(note.text, "old")
        XCTAssertTrue(note.isEdited)
        note.saveFinished(first, saved: "new", succeeded: true)
        let last = try XCTUnwrap(note.takeEdit())
        XCTAssertEqual(last.text, "old")
        note.saveFinished(last, saved: "old", succeeded: true)
        XCTAssertFalse(note.isEdited)
    }

    func testAPauseInTypingKeepsTheLineBreakJustTyped() throws {
        var note = NoteDraft(saved: "old")
        note.text = "first\n"
        let edit = try XCTUnwrap(note.takeEdit())
        note.savedNoteChanged(to: "first")
        note.saveFinished(edit, saved: "first", succeeded: true)
        note.savedNoteChanged(to: "first")
        XCTAssertEqual(note.text, "first\n")
        XCTAssertFalse(note.isEdited)
        note.savedNoteChanged(to: "from another inspector")
        XCTAssertEqual(note.text, "from another inspector")
    }

    func testB5F1SaveRevertedToOldAfterEarlierWrite() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LibraryStore(directory: directory)
        var item = LibraryItem(title: "Video")
        item.note = "old"
        let id = item.id
        try await store.save(LibraryEnvelope(items: [item]))
        var draft = NoteDraft(saved: item.note)
        let queue = NoteSaveQueue()
        draft.text = "new"
        let first = try XCTUnwrap(draft.takeEdit())
        var unblock: CheckedContinuation<Void, Never>?
        queue.enqueue {
            await withCheckedContinuation { unblock = $0 }
            do { try await store.setNote(first.text, itemID: id) }
            catch { XCTFail("Save failed: \(error)") }
            draft.savedNoteChanged(to: first.text)
            draft.saveFinished(first, saved: first.text, succeeded: true)
        }
        while unblock == nil { await Task.yield() }
        draft.text = "old"
        let closing = try XCTUnwrap(draft.takeEdit())
        let last = queue.enqueue {
            do { try await store.setNote(closing.text, itemID: id) }
            catch { XCTFail("Save failed: \(error)") }
            draft.savedNoteChanged(to: closing.text)
            draft.saveFinished(closing, saved: closing.text, succeeded: true)
        }
        unblock?.resume()
        await last.value
        let loaded = try await store.load()
        XCTAssertEqual(loaded.items.first?.note, "old")
        XCTAssertEqual(draft.text, "old")
        XCTAssertFalse(draft.isEdited)
    }

    func testB5F1ThirdValueAndCloseSaveInOrderOnDifferentItems() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LibraryStore(directory: directory)
        var first = LibraryItem(title: "First")
        first.note = "old"
        let second = LibraryItem(title: "Second")
        try await store.save(LibraryEnvelope(items: [first, second]))
        let queue = NoteSaveQueue()
        var draft = NoteDraft(saved: first.note)
        draft.text = "new"
        let initial = try XCTUnwrap(draft.takeEdit())
        let firstID = first.id
        var unblock: CheckedContinuation<Void, Never>?
        queue.enqueue {
            await withCheckedContinuation { unblock = $0 }
            do { try await store.setNote(initial.text, itemID: firstID) }
            catch { XCTFail("Save failed: \(error)") }
            draft.savedNoteChanged(to: initial.text)
            draft.saveFinished(initial, saved: initial.text, succeeded: true)
        }
        while unblock == nil { await Task.yield() }
        draft.text = "old"
        let reverted = try XCTUnwrap(draft.takeEdit())
        queue.enqueue {
            do { try await store.setNote(reverted.text, itemID: firstID) }
            catch { XCTFail("Save failed: \(error)") }
            draft.savedNoteChanged(to: reverted.text)
            draft.saveFinished(reverted, saved: reverted.text, succeeded: true)
        }
        draft.text = "third"
        // Disappearance flushes even when the debounce has not fired yet.
        let closing = try XCTUnwrap(draft.takeEdit())
        queue.enqueue {
            do { try await store.setNote(closing.text, itemID: firstID) }
            catch { XCTFail("Save failed: \(error)") }
            draft.savedNoteChanged(to: closing.text)
            draft.saveFinished(closing, saved: closing.text, succeeded: true)
        }
        // A different item starts with its own saved text and follows an
        // external edit without producing a local write.
        var other = NoteDraft(saved: second.note)
        other.savedNoteChanged(to: "external")
        XCTAssertNil(other.takeEdit())
        other.text = "second edit"
        let changed = try XCTUnwrap(other.takeEdit())
        let last = queue.enqueue {
            do { try await store.setNote(changed.text, itemID: second.id) }
            catch { XCTFail("Save failed: \(error)") }
            other.saveFinished(changed, saved: changed.text, succeeded: true)
        }
        XCTAssertTrue(queue.hasPending)
        unblock?.resume()
        await last.value
        let loaded = try await store.load()
        XCTAssertEqual(loaded.items.first { $0.id == firstID }?.note, "third")
        XCTAssertEqual(loaded.items.first { $0.id == second.id }?.note, "second edit")
        XCTAssertEqual(draft.text, "third")
        XCTAssertFalse(draft.isEdited)
        XCTAssertFalse(other.isEdited)
        XCTAssertFalse(queue.hasPending)
    }

    func testB5F1UntouchedNoteWithWhitespaceFollowsExternalChanges() {
        var draft = NoteDraft(saved: " old ")
        XCTAssertNil(draft.takeEdit())
        draft.savedNoteChanged(to: "external")
        XCTAssertEqual(draft.text, "external")
        XCTAssertNil(draft.takeEdit())
    }

    func testB5F1PendingSelectionWiring() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Moongate")
        let shell = try String(contentsOf: root.appendingPathComponent("Shell/BrowseShell.swift"), encoding: .utf8)
        XCTAssertTrue(shell.contains("adds.selected.formIntersection"), "Changing the visible cards must prune selection")
        let commands = try XCTUnwrap(shell.components(separatedBy: "private var pendingAddCommands:").last)
            .components(separatedBy: "private func openPendingAdd").first ?? ""
        XCTAssertTrue(commands.contains("visiblePendingSelection"), "Commands must independently filter hidden cards")
        XCTAssertTrue(shell.contains("adds.visibleSelection(in: addCards)"))
        XCTAssertTrue(shell.contains("let pending = visiblePendingSelection"))
    }

    func testB5F1NoteFlushAndTagFallbackWiring() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Moongate")
        let inspector = try String(contentsOf: root.appendingPathComponent("LibraryInspector.swift"), encoding: .utf8)
        XCTAssertTrue(inspector.contains(".onDisappear {\n            flushNote()"))
        let shell = try String(contentsOf: root.appendingPathComponent("Shell/BrowseShell.swift"), encoding: .utf8)
        XCTAssertTrue(shell.contains(".id(item.id)"))
        let workspace = try String(contentsOf: root.appendingPathComponent("LibraryWorkspaceModel.swift"), encoding: .utf8)
        XCTAssertTrue(workspace.contains("if !noteSaves.hasPending {"))
        XCTAssertTrue(workspace.contains("oldValue.tags.contains(where: { LibraryTag.isSameName($0.name, name) })"))
        XCTAssertTrue(workspace.contains("!envelope.tags.contains(where: { LibraryTag.isSameName($0.name, name) }) {\n                sidebarDestination = .all"))
    }

    func testB5F1ActiveSidebarCountWiring() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Moongate")
        let sidebar = try String(contentsOf: root.appendingPathComponent("LibrarySidebar.swift"), encoding: .utf8)
        XCTAssertTrue(sidebar.contains("workspace.activeCount"), "The active sidebar badge includes pending links")
        let workspace = try String(contentsOf: root.appendingPathComponent("LibraryWorkspaceModel.swift"), encoding: .utf8)
        XCTAssertTrue(workspace.contains("sidebarCount(for: .active) + adds.inFlight.count"))
        XCTAssertTrue(workspace.contains("sidebarCounts[filter] ?? 0"))
    }

    func testB5F1PopoverPasteUsesSameEntryAsWindowDropAndCommands() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Moongate")
        let shell = try String(contentsOf: root.appendingPathComponent("Shell/BrowseShell.swift"), encoding: .utf8)
        let popover = try String(contentsOf: root.appendingPathComponent("Add/AddPopover.swift"), encoding: .utf8)
        XCTAssertTrue(shell.contains("receiveLinks: presentAdd(with:)"))
        XCTAssertTrue(popover.contains("receiveLinks(links)"))
    }

    // MARK: Order

    func testOrders() {
        let cards = [card("第 10 集", added: 2), card("第 2 集", added: 3), card("Apple", added: 1)]
        XCTAssertEqual(BrowseOrder.recent.sorted(cards), cards, "The library already put these in order")
        XCTAssertEqual(BrowseOrder.added.sorted(cards).map(\.title), ["第 2 集", "第 10 集", "Apple"])
        let byTitle = BrowseOrder.title.sorted(cards).map(\.title)
        XCTAssertLessThan(
            byTitle.firstIndex(of: "第 2 集")!, byTitle.firstIndex(of: "第 10 集")!,
            "Numbers sort as numbers, as in Finder"
        )
    }

    private func card(_ title: String, added: TimeInterval) -> ItemCard {
        ItemCard(
            id: UUID(), title: title, coverURL: nil,
            status: LibraryStatusLine(text: "", symbol: "", tone: .normal),
            activity: nil, failure: nil, isPinned: false, site: "",
            addedAt: Date(timeIntervalSince1970: added)
        )
    }

    // MARK: Grid

    func testCoversFillTheRowAtEveryWidth() {
        let spacing: CGFloat = 20
        for width in stride(from: CGFloat(CoverCell.minimumWidth), through: 2400, by: 37) {
            let item = CoverLayout.itemSize(forWidth: width, spacing: spacing).width
            XCTAssertGreaterThanOrEqual(item, CoverCell.minimumWidth)
            let columns = ((width + spacing) / (item + spacing)).rounded(.down)
            let used = columns * item + (columns - 1) * spacing
            XCTAssertLessThanOrEqual(used, width)
            XCTAssertLessThan(width - used, columns, "Only rounding may be left over at \(width)")
        }
        XCTAssertEqual(
            CoverLayout.itemSize(forWidth: 50, spacing: spacing).width, CoverCell.minimumWidth,
            "A window that is being set up has no width yet"
        )
    }
}
