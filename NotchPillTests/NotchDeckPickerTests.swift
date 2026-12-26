import AppKit
import SwiftUI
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

    @Test("a drag starts from where the moving deck is")
    func dragPicksUpMovingDeck() {
        func offset(_ distance: CGFloat, from origin: CGFloat, page: Int) -> CGFloat {
            DeckSwipe.dragOffset(distance, from: origin, page: page, count: 3, width: 400)
        }
        #expect(offset(-20, from: 0, page: 1) == -20)
        #expect(offset(-20, from: -200, page: 0) == -220)
        #expect(offset(-20, from: 300, page: 1) == 280)
        #expect(offset(-390, from: -200, page: 0) == -380)
        // The last card, still arriving, moves freely until it passes centre.
        #expect(offset(-20, from: 300, page: 2) == 280)
        #expect(offset(-320, from: 300, page: 2) == -3)
        #expect(offset(-20, from: 398, page: 2) == 378)
        #expect(offset(5, from: -22, page: 2) == -17)
        #expect(offset(-20, from: -22, page: 2) == -22)
    }

    @Test("a card still in view on the far side slides out with the rest")
    func trailingCard() {
        var swipe = DeckSwipe()
        // "clock" is still arriving from the right when it is flicked on.
        swipe.drag(to: 200, side: -1, kinds: Self.deck, selected: 1)
        let token = swipe.settle(from: "clock", to: "battery", direction: 1)
        #expect(layout(swipe, Self.deck, selected: "battery")
                == ["clock": 200, "battery": 600, "media": -200])
        swipe.finish(token)
        #expect(layout(swipe, Self.deck, selected: "battery") == ["battery": 0])
    }

    @Test("turning on Reduce Motion lands a slide and stills a held drag")
    func reduceMotionMidSwipe() {
        var swipe = DeckSwipe()
        swipe.drag(to: -120, side: 1, kinds: Self.deck, selected: 0)
        swipe.stopMoving()
        #expect(swipe.isDragging)
        #expect(layout(swipe, Self.deck, selected: "media") == ["media": 0])
        #expect(interrupted(&swipe) == false)
        let token = swipe.settle(from: "media", to: "clock", direction: 1)
        swipe.offset = -400
        swipe.stopMoving()
        #expect(layout(swipe, Self.deck, selected: "clock") == ["clock": 0])
        swipe.drag(to: 30, side: -1, kinds: Self.deck, selected: 1)
        swipe.finish(token)
        #expect(swipe.offset == 30)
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

    @Test("a release only waits if its interrupted placement has yet to be drawn")
    func pendingPlacement() throws {
        let drawn = DrawnCardPositions()
        let cards = ["media", "clock"]
        var swipe = DeckSwipe()
        swipe.drag(to: -120, side: 1, kinds: cards, selected: 0)
        #expect(!swipe.needsReleasePlacement(cards: cards, drawn: drawn))

        _ = swipe.settle(from: "media", to: "clock", direction: 1)
        swipe.drag(to: 100, side: -1, kinds: cards, selected: 1, takingOver: true)
        let placement = try #require(swipe.dragPlacement)
        #expect(swipe.needsReleasePlacement(cards: cards, drawn: drawn))
        drawn.record(100, for: "clock", placement: placement, release: nil)
        #expect(swipe.needsReleasePlacement(cards: cards, drawn: drawn))
        drawn.record(-300, for: "media", placement: placement, release: nil)
        swipe.drag(to: 95, side: -1, kinds: cards, selected: 1)
        #expect(!swipe.needsReleasePlacement(cards: cards, drawn: drawn))
    }

    @Test("a quick arrow reversal replaces the queued release and a third selection discards it")
    func arrowsDuringQueuedRelease() throws {
        var swipe = DeckSwipe()
        swipe.drag(to: 100, side: -1, kinds: Self.deck, selected: 1, takingOver: true)
        let flick = swipe.settle(from: "clock", to: "battery", direction: 1, pendingVelocity: -600)
        let initialRelease = swipe.releaseAfterPlacement(flick, selected: "battery")
        #expect(initialRelease?.velocity == -600)

        let turn = swipe.turnBack(to: "clock")
        let reverse = try #require(turn)
        let stale = swipe.releaseAfterPlacement(flick, selected: "clock")
        let reversedRelease = swipe.releaseAfterPlacement(reverse, selected: "clock")
        #expect(stale == nil)
        #expect(reversedRelease?.velocity == 0)
        #expect(swipe.destination(width: 400) == 0)
        swipe.startSlide(flick, to: -400)
        swipe.finish(flick)
        #expect(swipe.offset == 100)

        swipe.selectionChanged(to: "media")
        let discarded = swipe.releaseAfterPlacement(reverse, selected: "media")
        #expect(discarded == nil)
        swipe.startSlide(reverse, to: -400)
        #expect(layout(swipe, Self.deck, selected: "media") == ["media": 0])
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

@MainActor
@Suite("Drawn deck card motion", .serialized)
struct DeckCardMotionTests {
    @Test("the pointer takes over the rendered position of a spring", arguments: [false, true])
    func dragTakesOver(reverses: Bool) async throws {
        let fixture = Fixture(x: 0)
        defer { fixture.window.close() }
        try await fixture.waitUntil { fixture.x == 0 }
        fixture.move(to: -180)
        try await fixture.waitUntil { (-140 ... -55).contains(fixture.x) }

        if reverses {
            let atTurn = fixture.x
            fixture.move(to: 0, sampleTime: 0.16)
            try await fixture.waitUntil { fixture.x > atTurn + 10 && fixture.x < -15 }
        }

        let pickup = fixture.x
        let target = DeckSwipe.dragOffset(-20, from: pickup, page: 0, count: 2, width: 400)
        withAnimation(NotchMotion.swap()) {
            fixture.model.followsDrag = true
            fixture.model.x = target
        }
        try await fixture.waitUntil { abs(fixture.x - pickup) > 1 }
        #expect(abs(fixture.x - target) < 0.1)
        try await Task.sleep(for: .milliseconds(80))
        #expect(abs(fixture.x - target) < 0.1)

        fixture.move(to: -180)
        try await fixture.waitUntil { fixture.x < target - 2 }
        #expect(fixture.model.appearances == 1)
    }

    @Test("Reduce Motion cancels an in-flight spring whose destination already equals zero")
    func reduceMotionCancelsSpring() async throws {
        let fixture = Fixture(x: -180)
        defer { fixture.window.close() }
        try await fixture.waitUntil { fixture.x == -180 }
        fixture.move(to: 0)
        try await fixture.waitUntil { (-140 ... -55).contains(fixture.x) }

        let before = fixture.x
        fixture.model.reduceMotion = true
        try await fixture.waitUntil { abs(fixture.x - before) > 1 }
        #expect(fixture.x == 0)
        fixture.model.reduceMotion = false
        try await Task.sleep(for: .milliseconds(80))
        #expect(fixture.x == 0)
        #expect(fixture.model.appearances == 1)
    }

    @Test("a one-update flick draws its pickup before releasing adjacent cards", arguments: [false, true])
    func oneUpdateFlick(reverses: Bool) async throws {
        let model = FlickModel()
        let window = Self.render(FlickDeck(model: model))
        defer { window.close() }
        try await Self.wait(in: window) { model.x("clock") == 0 }
        model.swipe.drag(to: -90, side: 1, kinds: model.cards, selected: 0)
        try await Self.wait(in: window) { model.x("clock") == -90 && model.x("media") == 310 }
        _ = model.release(velocity: -300)
        try await Self.wait(in: window) { (80 ... 240).contains(model.x("media")) }
        let pickup = model.x("media") - 20

        // Deliver the drag and its release synchronously. No drag frame can
        // have reached card placement between these two writes.
        model.swipe.drag(to: pickup, side: -1, kinds: model.cards, selected: 1, takingOver: true)
        let flick = model.release(velocity: -600)
        #expect(model.swipe.pendingRelease?.generation == flick)
        model.activities[1] = Self.track("Second")
        if reverses { model.selected -= 1 }

        try await Self.wait(in: window) {
            guard let started = model.startedGeneration, started >= flick else { return false }
            return model.x("media") < pickup - 1
        }
        #expect((model.startedGeneration == flick) == !reverses)
        #expect(model.swipe.destination(width: 400) == (reverses ? 0 : -400))
        #expect(model.acknowledged == ["clock": pickup - 400, "media": pickup, "volume": pickup + 400])
        #expect(abs(model.x("media") - model.x("clock") - 400) < 0.1)
        #expect(abs(model.x("volume") - model.x("media") - 400) < 0.1)
    }

    @Test("switching tracks replaces the song in place during a released swipe")
    func trackChangeDuringSlide() async throws {
        let model = FlickModel()
        let first = model.activities[1]
        let second = Self.track("Second")
        let third = Self.track("Third")
        let window = Self.render(FlickDeck(model: model))
        defer { window.close() }
        try await Self.wait(in: window) { model.x("clock") == 0 }
        model.swipe.drag(to: -90, side: 1, kinds: model.cards, selected: 0)
        try await Self.wait(in: window) { model.x("media") == 310 }
        let generation = model.release(velocity: -300)
        try await Self.wait(in: window) { (80 ... 240).contains(model.x("media")) }
        let approaching = model.x("media")

        model.activities[1] = second
        try await Self.wait(in: window) { model.subjectsShown.contains(second.id) && model.x("media").isFinite }
        #expect(model.swipe.isSettling)
        #expect(abs(model.x("media") - approaching) < 0.1)
        #expect(abs(model.x("media") - model.x("clock") - 400) < 0.1)

        model.reduceMotion = true
        model.swipe.finish(generation)
        try await Self.wait(in: window) { model.x("media") == 0 }
        model.reduceMotion = false
        model.activities[1] = third
        try await Self.wait(in: window) { model.subjectsShown.contains(third.id) }
        #expect(model.subjectsShown.filter { [first.id, second.id, third.id].contains($0) }
                == [first.id, second.id, third.id])
    }

    @Test("the first track change after swiping to Media crossfades the old song")
    func trackCrossfadesAfterSlide() async throws {
        let model = FlickModel(samplesRelease: false)
        let window = Self.render(FlickDeck(model: model))
        defer { window.close() }
        try await Self.wait(in: window) { model.x("clock") == 0 }
        model.swipe.drag(to: -90, side: 1, kinds: model.cards, selected: 0)
        try await Self.wait(in: window) { model.x("media") == 310 }
        _ = model.release(velocity: -300)
        try await Self.wait(in: window) { !model.swipe.isSettling && abs(model.x("media")) < 0.1 }
        let oldSong = Self.songMarkers(in: window).red
        #expect(oldSong > 0.4)

        model.activities[1] = Self.track("Second")
        try await Self.wait(in: window) { Self.songMarkers(in: window).green > 0.15 }
        let blend = Self.songMarkers(in: window)
        #expect(blend.red > 0.1)
        #expect(blend.red < oldSong * 0.9)
    }

    @Test("a track change on the outgoing Media card draws only the new song")
    func outgoingTrackSwapsImmediately() async throws {
        let model = FlickModel()
        model.selected = 1
        let window = Self.render(FlickDeck(model: model))
        defer { window.close() }
        try await Self.wait(in: window) { model.x("media") == 0 }
        model.swipe.drag(to: -90, side: 1, kinds: model.cards, selected: 1)
        try await Self.wait(in: window) { model.x("media") == -90 }
        _ = model.release(velocity: -300)
        try await Self.wait(in: window) { (-325 ... -165).contains(model.x("media")) }
        let before = model.x("media")
        #expect(Self.songMarkers(in: window).red > 0.4)

        withAnimation(NotchMotion.swap()) {
            model.activities[1] = Self.track("Second")
        }
        try await Self.wait(in: window) { Self.songMarkers(in: window).green > 0.15 }
        #expect(Self.songMarkers(in: window).red < 0.02)
        #expect(abs(model.x("media") - before) < 0.1)
    }

    private static func songMarkers(in window: NSWindow) -> (red: CGFloat, green: CGFloat) {
        guard let host = window.contentView,
              let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return (0, 0) }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        var red: CGFloat = 0
        var green: CGFloat = 0
        for x in 0..<bitmap.pixelsWide {
            guard let pixel = bitmap.colorAt(x: x, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB) else { continue }
            red = max(red, pixel.redComponent - max(pixel.greenComponent, pixel.blueComponent))
            green = max(green, pixel.greenComponent - max(pixel.redComponent, pixel.blueComponent))
        }
        return (red, green)
    }

    private static func track(_ title: String) -> ExpandedActivity {
        .media(NowPlaying(title: title, artist: "Band", isPlaying: true))
    }

    @MainActor
    private final class FlickModel: ObservableObject {
        @Published var swipe = DeckSwipe()
        @Published var selected = 0
        @Published var activities: [ExpandedActivity] = [.clock, track("First"), .volume(40)]
        @Published var reduceMotion = false
        let drawn = DrawnCardPositions()
        var startedGeneration: Int?
        var acknowledged: [String: CGFloat] = [:]
        var subjectsShown: [String] = []
        private let samplesRelease: Bool

        init(samplesRelease: Bool = true) {
            self.samplesRelease = samplesRelease
        }

        var cards: [String] { activities.map(\.kind) }

        var placements: [DeckCardPlacement] {
            swipe.placements(kinds: cards, selected: selected, width: 400).map {
                DeckCardPlacement(activity: activities[$0.index], index: $0.index, x: $0.x)
            }
        }

        func x(_ kind: String) -> CGFloat {
            guard let card = placements.first(where: { $0.activity.kind == kind }) else { return .nan }
            return drawn.position(for: card.id) ?? .nan
        }

        func release(velocity: CGFloat) -> Int {
            let queued = swipe.needsReleasePlacement(cards: placements.map(\.id), drawn: drawn)
            let generation = swipe.settle(from: cards[selected], to: cards[selected + 1], direction: 1,
                                          pendingVelocity: queued ? velocity : nil)
            selected += 1
            if !queued { slide(generation, velocity: velocity) }
            return generation
        }

        func acknowledge(_ generation: Int) {
            guard let release = swipe.releaseAfterPlacement(generation, selected: cards[selected]) else { return }
            acknowledged = Dictionary(uniqueKeysWithValues: cards.map { ($0, x($0)) })
            slide(release.generation, velocity: release.velocity)
        }

        private func slide(_ generation: Int, velocity: CGFloat) {
            let destination = swipe.destination(width: 400)
            let spring = NotchMotion.pageRelease(from: swipe.offset, to: destination,
                                                  velocity: velocity, reduceMotion: false)
            startedGeneration = generation
            let animation = samplesRelease ? Animation(AnimationFrame(base: spring, sampleTime: 0.12)) : spring
            withAnimation(animation, completionCriteria: .logicallyComplete) {
                swipe.startSlide(generation, to: destination)
            } completion: {
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) { self.swipe.finish(generation) }
            }
        }
    }

    private struct FlickDeck: View {
        @ObservedObject var model: FlickModel

        var body: some View {
            let placements = model.placements
            let ids = placements.map(\.id)
            let release = model.swipe.pendingRelease.map {
                DeckReleasePlacement(generation: $0.generation, cards: ids, onDrawn: model.acknowledge)
            }
            ZStack {
                ForEach(placements) { card in
                    subject(card.activity)
                        .frame(width: 400, height: 40, alignment: .leading)
                        .onAppear { model.subjectsShown.append(card.activity.id) }
                        .deckCardSubject(id: card.activity.id,
                                         transition: AnyTransition(SampledSongTransition()),
                                         whileSwiping: model.swipe.isDragging || model.swipe.isSettling)
                        .deckCardOffset(x: card.x, followsDrag: model.swipe.isDragging,
                                        reduceMotion: model.reduceMotion, id: card.id, drawn: model.drawn,
                                        dragPlacement: model.swipe.dragPlacement, releasePlacement: release)
                }
            }
            .frame(width: 420, height: 40)
            .background(.black)
        }

        @ViewBuilder
        private func subject(_ activity: ExpandedActivity) -> some View {
            if case .media(let track) = activity {
                let first = track.title == "First"
                (first ? Color(red: 1, green: 0, blue: 0) : Color(red: 0, green: 1, blue: 0))
                    .frame(width: 12, height: 20)
                    .offset(x: first ? 330 : 370)
            } else {
                Color.black
            }
        }
    }

    /// Sample the configured transition only when the subject's transaction
    /// actually animates. The incoming and outgoing colors remain inspectable
    /// even if the test misses a display deadline.
    private struct SampledSongTransition: Transition {
        func body(content: Content, phase: TransitionPhase) -> some View {
            content.transaction { transaction in
                if let animation = transaction.animation {
                    transaction.animation = Animation(AnimationFrame(base: animation, sampleTime: 0.03))
                }
            } body: { view in
                view.opacity(phase.isIdentity ? 1 : 0)
                    .offset(x: phase == .willAppear ? NotchMotion.swapShift : 0)
            }
        }
    }

    @MainActor
    private final class Model: ObservableObject {
        @Published var x: CGFloat
        @Published var followsDrag = false
        @Published var reduceMotion = false
        let drawn = DrawnCardPositions()
        var appearances = 0

        init(x: CGFloat) { self.x = x }
    }

    private struct Card: View {
        @ObservedObject var model: Model

        var body: some View {
            Color.red.frame(width: 20, height: 20)
                .onAppear { model.appearances += 1 }
                .deckCardOffset(x: model.x, followsDrag: model.followsDrag,
                                reduceMotion: model.reduceMotion, id: "card", drawn: model.drawn)
                .frame(width: 420, height: 40)
        }
    }

    /// Keep a frame of the real curve in flight until another transaction
    /// takes it over, even when the test resumes after a display deadline.
    private struct AnimationFrame: CustomAnimation {
        let base: Animation
        let sampleTime: TimeInterval

        func animate<Value: VectorArithmetic>(value: Value, time: TimeInterval,
                                              context: inout AnimationContext<Value>) -> Value? {
            base.animate(value: value, time: sampleTime, context: &context)
        }

        func velocity<Value: VectorArithmetic>(value: Value, time: TimeInterval,
                                               context: AnimationContext<Value>) -> Value? {
            base.velocity(value: value, time: sampleTime, context: context)
        }

        func shouldMerge<Value: VectorArithmetic>(previous: Animation, value: Value, time: TimeInterval,
                                                  context: inout AnimationContext<Value>) -> Bool {
            base.shouldMerge(previous: previous, value: value, time: time, context: &context)
        }
    }

    private static func render<Content: View>(_ content: Content) -> NSWindow {
        let left = NSScreen.screens.map(\.frame.minX).min() ?? 0
        let bottom = NSScreen.screens.map(\.frame.minY).min() ?? 0
        let window = NSWindow(contentRect: NSRect(x: left - 1000, y: bottom - 1000, width: 420, height: 40),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: content)
        window.orderFrontRegardless()
        return window
    }

    private static func wait(in window: NSWindow, until condition: () -> Bool,
                             sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        repeat {
            window.contentView?.layoutSubtreeIfNeeded()
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        } while ContinuousClock.now < deadline
        try #require(condition(), "Timed out waiting for card geometry", sourceLocation: sourceLocation)
    }

    @MainActor
    private final class Fixture {
        let model: Model
        let window: NSWindow
        var x: CGFloat { model.drawn.position(for: "card") ?? .nan }

        init(x: CGFloat) {
            model = Model(x: x)
            window = render(Card(model: model))
        }

        func move(to x: CGFloat, sampleTime: TimeInterval = 0.12) {
            let spring = NotchMotion.pageRelease(from: self.x, to: x, velocity: 0, reduceMotion: false)
            withAnimation(Animation(AnimationFrame(base: spring, sampleTime: sampleTime))) {
                model.followsDrag = false
                model.x = x
            }
        }

        func waitUntil(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
            try await wait(in: window, until: condition, sourceLocation: sourceLocation)
        }
    }
}
