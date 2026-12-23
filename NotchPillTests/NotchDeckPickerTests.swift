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
        let token = swipe.settle(from: "media", to: "clock")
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
        let token = swipe.settle(from: "media", to: "clock")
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
        let first = swipe.settle(from: "media", to: "clock")
        swipe.drag(to: -30)
        #expect(swipe.leavingKind == nil)
        let second = swipe.settle(from: "clock", to: "battery")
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
}
