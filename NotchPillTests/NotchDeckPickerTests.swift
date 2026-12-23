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
        swipe.drag(to: -120)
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
        swipe.drag(to: -120)
        let token = swipe.settle(from: "media", to: "clock", direction: 1)
        swipe.selectionChanged(to: "battery")
        #expect(swipe.offset == 0)
        #expect(!swipe.isSettling)
        swipe.drag(to: 40)
        swipe.finish(token)
        #expect(swipe.offset == 40)
    }

    @Test("a second swipe takes over from the first")
    func secondSwipeTakesOver() {
        var swipe = DeckSwipe()
        swipe.drag(to: -120)
        let first = swipe.settle(from: "media", to: "clock", direction: 1)
        swipe.drag(to: -30)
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
        swipe.drag(to: 60)
        swipe.selectionChanged(to: "clock")
        #expect(swipe.offset == 0)
    }

    private func layout(_ swipe: DeckSwipe, _ kinds: [String], selected: String) -> [String: CGFloat] {
        let index = kinds.firstIndex(of: selected)!
        return Dictionary(uniqueKeysWithValues:
            swipe.placements(kinds: kinds, selected: index, width: 400).map { (kinds[$0.index], $0.x) })
    }

    @Test("a card arriving mid-slide does not replace the one sliding in")
    func insertionDuringSlide() {
        var swipe = DeckSwipe()
        swipe.drag(to: -120)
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
        swipe.drag(to: 120)
        _ = swipe.settle(from: "clock", to: "media", direction: -1)
        swipe.kindsChanged(to: ["clock", "battery"])
        #expect(!swipe.isSettling)
        #expect(layout(swipe, ["clock", "battery"], selected: "clock") == ["clock": 0])
    }

    @Test("a drag brings in the neighbour on the side it uncovers")
    func dragNeighbours() {
        let kinds = ["media", "clock", "battery"]
        var swipe = DeckSwipe()
        swipe.drag(to: -50)
        #expect(layout(swipe, kinds, selected: "clock") == ["clock": -50, "battery": 350])
        swipe.drag(to: 50)
        #expect(layout(swipe, kinds, selected: "clock") == ["clock": 50, "media": -350])
        #expect(layout(swipe, kinds, selected: "media") == ["media": 50])
    }

    @Test("only a gesture that moved the deck may put it back")
    func dragOwnership() {
        var swipe = DeckSwipe()
        #expect(!swipe.isDragging)
        swipe.drag(to: -120)
        #expect(swipe.isDragging)
        // A vertical or short second drag never calls `drag(to:)`, so at its
        // end the slide is still not its to cancel.
        _ = swipe.settle(from: "media", to: "clock", direction: 1)
        #expect(!swipe.isDragging)
        swipe.drag(to: -10)
        #expect(swipe.isDragging)
        swipe.reset()
        #expect(!swipe.isDragging)
    }
}
