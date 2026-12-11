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
