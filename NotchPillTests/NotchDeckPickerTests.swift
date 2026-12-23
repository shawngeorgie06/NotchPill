import CoreGraphics
import Testing
@testable import NotchPill

@Suite("Expanded card picker")
struct NotchDeckPickerTests {
    @Test("every configured card has a named icon entry")
    func everyKindHasPickerMetadata() {
        let kinds = ExpandedActivity.allKinds.map(\.kind)
        let items = NotchDeckPickerItem.items(for: kinds)

        #expect(items.map(\.kind) == kinds)
        #expect(items.allSatisfy { !$0.title.isEmpty && !$0.symbolName.isEmpty })
    }

    @Test("page position is bounded and omitted for a one-card deck")
    func boundedPositionLabel() {
        #expect(NotchDeckPickerItem.positionLabel(page: 0, count: 12) == "1 / 12")
        #expect(NotchDeckPickerItem.positionLabel(page: 6, count: 12) == "7 / 12")
        #expect(NotchDeckPickerItem.positionLabel(page: 40, count: 12) == "12 / 12")
        #expect(NotchDeckPickerItem.positionLabel(page: -4, count: 12) == "1 / 12")
        #expect(NotchDeckPickerItem.positionLabel(page: 0, count: 1) == nil)
    }

    @Test("stored card order removes duplicates and restores missing catalog kinds")
    func cardOrderRepairsStoredValues() {
        #expect(CardOrdering.resolving(["media", "media", "unknown", "clock"],
                                       known: ["media", "clock", "battery"])
                == ["media", "clock", "battery"])
    }
}

@Suite("Deck swipe")
struct DeckSwipeTests {
    @Test("a released swipe is drawn from the page it leaves until it lands")
    func settlesThenLands() {
        var swipe = DeckSwipe()
        swipe.drag(to: -120, side: 1, kinds: ["media", "clock"], selected: 0)
        let token = swipe.settle(from: "media", to: "clock", direction: 1)
        swipe.selectionChanged(to: "clock") // the selection made by this release
        #expect(swipe.leavingKind == "media")
        #expect(swipe.offset == -120)
        swipe.finish(token)
        #expect(!swipe.isSettling)
        #expect(swipe.offset == 0)
    }

    @Test("an arrow key during the slide drops it, and the late landing is ignored")
    func otherSelectionWins() {
        var swipe = DeckSwipe()
        swipe.drag(to: -120, side: 1, kinds: ["media", "clock"], selected: 0)
        let token = swipe.settle(from: "media", to: "clock", direction: 1)
        swipe.selectionChanged(to: "battery")
        #expect(swipe.offset == 0)
        #expect(!swipe.isSettling)
        swipe.drag(to: 40, side: -1, kinds: Self.deck, selected: 1)
        swipe.finish(token)
        #expect(swipe.offset == 40)
    }

    @Test("going back during the slide turns it around, however often")
    func turnsAround() {
        var swipe = DeckSwipe()
        swipe.drag(to: -120, side: 1, kinds: Self.deck, selected: 0)
        let first = swipe.settle(from: "media", to: "clock", direction: 1)
        #expect(swipe.destination(width: 400) == -400)
        #expect(swipe.turnBack(to: "clock") == nil)
        #expect(swipe.turnBack(to: "battery") == nil)

        let back = swipe.turnBack(to: "media")
        #expect(back != nil)
        // Both cards stay where they are; only the destination changed.
        #expect(layout(swipe, Self.deck, selected: "media") == ["media": -120, "clock": 280])
        #expect(swipe.destination(width: 400) == 0)
        swipe.finish(first)
        #expect(swipe.isSettling)

        let again = swipe.turnBack(to: "clock")
        #expect(swipe.destination(width: 400) == -400)
        if let back { swipe.finish(back) }
        #expect(swipe.isSettling)
        if let again { swipe.finish(again) }
        #expect(layout(swipe, Self.deck, selected: "clock") == ["clock": 0])
    }

    @Test("a third card picked after turning around drops the slide")
    func otherSelectionAfterTurn() {
        var swipe = DeckSwipe()
        swipe.drag(to: -120, side: 1, kinds: Self.deck, selected: 0)
        _ = swipe.settle(from: "media", to: "clock", direction: 1)
        _ = swipe.turnBack(to: "media")
        swipe.selectionChanged(to: "media")
        #expect(swipe.isSettling)
        swipe.selectionChanged(to: "battery")
        #expect(layout(swipe, Self.deck, selected: "battery") == ["battery": 0])
    }

    @Test("a second swipe takes over from the first")
    func secondSwipeTakesOver() {
        var swipe = DeckSwipe()
        swipe.drag(to: -120, side: 1, kinds: Self.deck, selected: 1)
        let first = swipe.settle(from: "media", to: "clock", direction: 1)
        swipe.drag(to: -30, side: 1, kinds: Self.deck, selected: 1)
        #expect(swipe.leavingKind == nil)
        let second = swipe.settle(from: "clock", to: "battery", direction: 1)
        swipe.finish(first)
        #expect(swipe.leavingKind == "clock")
        swipe.finish(second)
        #expect(!swipe.isSettling)
    }

    @Test("a page change mid-drag drops the drag")
    func selectionDuringDrag() {
        var swipe = DeckSwipe()
        swipe.drag(to: 60, side: -1, kinds: Self.deck, selected: 1)
        swipe.selectionChanged(to: "clock")
        #expect(swipe.offset == 0)
    }

    private static let deck = ["media", "clock", "battery"]

    private func interrupted(_ swipe: inout DeckSwipe) -> Bool { swipe.takeInterruption() }

    private func layout(_ swipe: DeckSwipe, _ kinds: [String], selected: String) -> [String: CGFloat] {
        let index = kinds.firstIndex(of: selected)!
        return Dictionary(uniqueKeysWithValues:
            swipe.placements(kinds: kinds, selected: index, width: 400).map { (kinds[$0.index], $0.x) })
    }

    @Test("a card arriving mid-slide does not replace the one sliding in")
    func insertionDuringSlide() {
        var swipe = DeckSwipe()
        swipe.drag(to: -120, side: 1, kinds: ["media", "clock"], selected: 0)
        let token = swipe.settle(from: "media", to: "clock", direction: 1)
        swipe.offset = -400
        let kinds = ["media", "ci", "clock"]
        swipe.kindsChanged(to: kinds)
        #expect(layout(swipe, kinds, selected: "clock") == ["media": -400, "clock": 0])
        // Landing leaves the arriving card exactly where it already is.
        swipe.finish(token)
        #expect(layout(swipe, kinds, selected: "clock") == ["clock": 0])
    }

    @Test("a slide ends if either of its cards goes away")
    func removalDuringSlide() {
        var swipe = DeckSwipe()
        swipe.drag(to: 120, side: -1, kinds: ["media", "clock", "battery"], selected: 1)
        _ = swipe.settle(from: "clock", to: "media", direction: -1)
        swipe.kindsChanged(to: ["clock", "battery"])
        #expect(!swipe.isSettling)
        #expect(layout(swipe, ["clock", "battery"], selected: "clock") == ["clock": 0])
    }

    @Test("a drag brings in the neighbour on the side it uncovers")
    func dragNeighbours() {
        let kinds = ["media", "clock", "battery"]
        var swipe = DeckSwipe()
        swipe.drag(to: -50, side: 1, kinds: kinds, selected: 1)
        #expect(layout(swipe, kinds, selected: "clock") == ["clock": -50, "battery": 350])
        swipe.drag(to: 50, side: -1, kinds: kinds, selected: 1)
        #expect(layout(swipe, kinds, selected: "clock") == ["clock": 50, "media": -350])
        #expect(layout(swipe, kinds, selected: "media") == ["media": 50])
    }

    @Test("only a gesture that moved the deck may put it back")
    func dragOwnership() {
        var swipe = DeckSwipe()
        #expect(!swipe.isDragging)
        swipe.drag(to: -120, side: 1, kinds: ["media", "clock"], selected: 0)
        #expect(swipe.isDragging)
        // A vertical or short second drag never calls `drag(to:)`, so at its
        // end the slide is still not its to cancel.
        _ = swipe.settle(from: "media", to: "clock", direction: 1)
        #expect(!swipe.isDragging)
        swipe.drag(to: -10, side: 1, kinds: ["media", "clock"], selected: 0)
        #expect(swipe.isDragging)
        swipe.reset()
        #expect(!swipe.isDragging)
    }

    @Test("a card arriving beside a held drag cancels it, and letting go turns nothing")
    func insertionDuringDrag() {
        var swipe = DeckSwipe()
        swipe.drag(to: -120, side: 1, kinds: ["media", "clock"], selected: 0)
        swipe.kindsChanged(to: ["media", "ci", "clock"])
        #expect(!swipe.isDragging)
        #expect(swipe.offset == 0)
        #expect(interrupted(&swipe) == true)
        // Only that release is ignored.
        #expect(interrupted(&swipe) == false)
    }

    @Test("pulling on after the interruption does not grab the new neighbour")
    func dragStaysInterrupted() {
        var swipe = DeckSwipe()
        let kinds = ["media", "ci", "clock"]
        swipe.drag(to: -120, side: 1, kinds: ["media", "clock"], selected: 0)
        swipe.kindsChanged(to: kinds)
        swipe.drag(to: -130, side: 1, kinds: kinds, selected: 0)
        #expect(!swipe.isDragging)
        #expect(layout(swipe, kinds, selected: "media") == ["media": 0])
        #expect(interrupted(&swipe) == true)
        // The next gesture is a fresh one.
        swipe.drag(to: -20, side: 1, kinds: kinds, selected: 0)
        #expect(layout(swipe, kinds, selected: "media") == ["media": -20, "ci": 380])
    }

    @Test("under reduce motion a still drag is interrupted all the same")
    func stillDragIsInterrupted() {
        var swipe = DeckSwipe()
        swipe.drag(to: 0, side: -1, kinds: ["media", "clock"], selected: 1)
        #expect(layout(swipe, ["media", "clock"], selected: "clock") == ["clock": 0])
        swipe.kindsChanged(to: ["media", "clock", "battery"])
        #expect(swipe.isDragging)
        swipe.kindsChanged(to: ["media", "ci", "clock", "battery"])
        #expect(interrupted(&swipe) == true)
    }

    @Test("a change elsewhere in the deck leaves a held drag alone")
    func distantChangeDuringDrag() {
        var swipe = DeckSwipe()
        swipe.drag(to: -120, side: 1, kinds: ["media", "clock"], selected: 0)
        swipe.kindsChanged(to: ["ci", "media", "clock", "battery"])
        #expect(swipe.isDragging)
        #expect(swipe.offset == -120)
        #expect(interrupted(&swipe) == false)
    }

    @Test("turning the page by key during a drag is not repeated on release")
    func releaseAfterSelection() {
        var swipe = DeckSwipe()
        swipe.drag(to: -120, side: 1, kinds: ["media", "clock", "battery"], selected: 0)
        swipe.selectionChanged(to: "clock")
        #expect(interrupted(&swipe) == true)
        // A drag the user simply let go of leaves nothing behind.
        swipe.drag(to: -20, side: 1, kinds: ["media", "clock", "battery"], selected: 1)
        swipe.cancel()
        #expect(interrupted(&swipe) == false)
    }
}
