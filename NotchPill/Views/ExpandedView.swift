import SwiftUI
import os

struct ExpandedView: View {
    @ObservedObject var settings = AppSettings.shared
    @ObservedObject var state: NotchState
    @ObservedObject var shelf: ShelfStore
    @ObservedObject var tokens: TokenUsageStore = .shared
    /// Observed for its side effect on the deck: `expandedActivities` reads
    /// `ClipboardStore.shared`, and without a dependency here a new copy
    /// never redraws the card.
    @ObservedObject var clipboard: ClipboardStore = .shared
    @ObservedObject var timer: TimerStore
    let actions: NotchActions
    let activities: [ExpandedActivity]
    var readability: CGFloat = 1.0
    var textScale: CGFloat = 1.0
    /// Optional test/preview control. Nil follows the system accessibility setting.
    var reduceMotionOverride: Bool?
    @State private var swipe = DeckSwipe()
    /// Where the cards are drawn right now, and where the selected one was
    /// when the drag in progress began.
    @State private var drawnPositions = DrawnCardPositions()
    @State private var dragOrigin: CGFloat?
    @State private var showingDeckPicker = false
    /// Resets however a gesture ends, including when `onEnded` never comes.
    @GestureState private var isSwiping = false
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    private var reduceMotion: Bool { reduceMotionOverride ?? systemReduceMotion }

    var body: some View {
        Group {
            if activities.isEmpty {
                NotchEmptyState(symbol: "square.grid.2x2", title: "Your island is ready",
                                detail: "Choose which cards appear in Settings.",
                                actionTitle: "Open Settings", action: actions.openSettings,
                                scale: readability, textScale: textScale, reduceMotion: reduceMotion)
            } else {
                activityDeck
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .clipped()
        .animation(NotchMotion.page(reduceMotion: reduceMotion), value: activities.isEmpty)
        .animation(NotchMotion.page(reduceMotion: reduceMotion), value: activities.count > 1)
        .onChange(of: activityKinds) { _, kinds in
            drawnPositions.retain(kinds)
            swipe.kindsChanged(to: kinds)
            state.reconcileExpandedDeck(kinds: kinds)
            if kinds.isEmpty, showingDeckPicker { closeDeckPicker() }
        }
        .onChange(of: selectedKind) {
            // A field on the card being left cannot keep the keyboard.
            actions.endCardCapture()
        }
        .onChange(of: isSwiping) { _, swiping in
            guard !swiping else { return }
            // Next turn: SwiftUI does not promise that `onEnded` has run by
            // now, and a release has to see the drag as the pointer left it.
            DispatchQueue.main.async {
                guard !isSwiping else { return }
                cancelDrag(velocity: 0)
                _ = swipe.takeInterruption()
            }
        }
        .onChange(of: showingDeckPicker) { _, showing in
            if showing, swipe.pendingRelease != nil { swipe.reset() }
            actions.showingDeckOverview(showing)
        }
        .onChange(of: state.isExpanded) { _, expanded in
            // Hovering back before the pill finished closing. The overview
            // closed with it, and no longer has the keyboard that Esc needs.
            if expanded, showingDeckPicker { closeDeckPicker() }
        }
        .onDisappear {
            if swipe.pendingRelease != nil { swipe.reset() }
            if showingDeckPicker { actions.showingDeckOverview(false) }
        }
    }

    /// Keep one full-width stage for every page. Each tray card gets its own
    /// insets, while media paints edge to edge; this lets a neighboring page
    /// follow a drag without changing its size at the end of the swipe.
    private var activityDeck: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottom) {
                if showingDeckPicker {
                    deckPickerOverview(width: geo.size.width, height: geo.size.height)
                        .transition(reduceMotion ? .opacity
                                    : .opacity.combined(with: .scale(scale: NotchMotion.pageScale)))
                } else {
                    pageCard(width: geo.size.width, height: geo.size.height)
                        .transition(.opacity)
                }
                if !showingDeckPicker && NotchContentLayout.showsDeckChrome(for: activities) {
                    deckChrome
                        .padding(.horizontal, NotchSpace.base * readability)
                        .padding(.bottom, NotchSpace.base * readability)
                        .transition(.opacity)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .contentShape(Rectangle())
            .gesture(pageSwipeGesture(width: geo.size.width))
            .onChange(of: selectedKind) { _, kind in
                if let turn = swipe.turnBack(to: kind) {
                    if swipe.pendingRelease == nil { slide(turn, width: geo.size.width, velocity: 0) }
                } else {
                    swipe.selectionChanged(to: kind)
                }
            }
            .onChange(of: reduceMotion) { _, reduced in
                guard reduced else { return }
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    dragOrigin = nil
                    swipe.stopMoving()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func pageCard(width: CGFloat, height: CGFloat) -> some View {
        let page = displayedPage
        let cards = visibleCards(width: width)
        let placement = swipe.pendingRelease.map { release in
            DeckReleasePlacement(generation: release.generation,
                                 cards: cards.map(\.id)) { generation in
                guard let release = swipe.releaseAfterPlacement(generation, selected: selectedKind) else { return }
                slide(release.generation, width: width, velocity: release.velocity)
            }
        }
        ZStack(alignment: .top) {
            // One list, so the incoming card is the same view while it slides
            // and once it lands. Moving it between branches would rebuild it
            // and play its entrance again.
            ForEach(cards) { card in
                activityCard(at: card.index, width: width, height: height)
                    .deckCardSubject(id: card.activity.id, transition: pageTransition,
                                     whileSwiping: swipe.isDragging || swipe.isSettling)
                    .deckCardOffset(x: card.x, followsDrag: swipe.isDragging,
                                    reduceMotion: reduceMotion, id: card.id, drawn: drawnPositions,
                                    dragPlacement: swipe.dragPlacement, releasePlacement: placement)
                    .allowsHitTesting(card.index == clampedPage)
                    .accessibilityHidden(card.index != clampedPage)
                    .transition(pageTransition)
            }
        }
        .frame(width: width, height: height, alignment: .top)
        .animation(NotchMotion.swap(),
                   value: activities.indices.contains(page) ? activities[page].kind : nil)
    }

    private func visibleCards(width: CGFloat) -> [DeckCardPlacement] {
        swipe.placements(kinds: activityKinds, selected: clampedPage, width: width).map {
            DeckCardPlacement(activity: activities[$0.index], index: $0.index, x: $0.x)
        }
    }

    private func activityCard(at index: Int, width: CGFloat, height: CGFloat) -> some View {
        let isMedia: Bool = {
            if case .media = activities[index] { return true }
            return false
        }()
        let horizontalInset = isMedia ? 0 : NotchSpace.section * readability
        let topInset = isMedia ? 0 : NotchSpace.base * readability
        let bottomInset = isMedia ? 0 : NotchSpace.base * readability
            + NotchContentLayout.deckChromeHeight
        return ExpandedActivityCard(
                activity: activities[index],
                appIcon: state.frontmostAppIcon,
                actions: actions,
                onCancelTimer: { timer.cancel() },
                readability: readability,
                textScale: textScale,
                expandToFill: true,
                reduceMotionOverride: reduceMotionOverride,
                bottomChromeHeight: isMedia
                    ? NotchContentLayout.deckChromeHeight + NotchSpace.base * 2 : 0,
                tokenUsage: settings.showTokenUsage ? tokens.summary : nil,
                tokenPeriod: settings.resolvedTokenPeriod
            )
            .frame(width: max(0, width - horizontalInset * 2),
                   height: max(0, height - topInset - bottomInset), alignment: .top)
            .padding(.horizontal, horizontalInset)
            .padding(.top, topInset)
            .padding(.bottom, bottomInset)
            .frame(width: width, height: height, alignment: .top)
            // Only this card responds to its data. Playback state already has
            // local symbol motion and must not animate the whole media layout.
            .animation(isMedia ? nil : NotchMotion.settle(reduceMotion: reduceMotion),
                       value: activities[index].contentKey)
            .background {
                // The root paints the selected media page. A page entering
                // during a drag needs its own wash (or black tray) until it
                // settles, so the background follows the card.
                if index != clampedPage || swipe.isSettling {
                    if case .media(let nowPlaying) = activities[index] {
                        MediaBackdrop(nowPlaying: nowPlaying,
                                      size: CGSize(width: width, height: height))
                        .transition(.identity)
                    } else {
                        Color.black.transition(.identity)
                    }
                }
            }
    }

    private func pageSwipeGesture(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 18)
            .updating($isSwiping) { _, swiping, _ in swiping = true }
            .onChanged { value in
                guard !showingDeckPicker, activities.count > 1,
                      abs(value.translation.width) > abs(value.translation.height) * 1.1 else { return }
                followDrag(value.translation.width, width: width)
            }
            .onEnded { value in
                // The deck changed under this drag and was put back. Whatever
                // is beside the card now is not what the pointer was pulling.
                if swipe.takeInterruption() { return }
                guard !showingDeckPicker, activities.count > 1,
                      abs(value.translation.width) > abs(value.translation.height) * 1.1 else {
                    cancelDrag(velocity: value.velocity.width)
                    return
                }
                let direction = value.translation.width < 0 ? 1 : -1
                let target = clampedPage + direction
                let projected = value.predictedEndTranslation.width
                let commits = abs(value.translation.width) > width * 0.22 ||
                    abs(projected) > width * 0.42
                guard activities.indices.contains(target), commits else {
                    cancelDrag(velocity: value.velocity.width)
                    return
                }
                if reduceMotion {
                    swipe.cancel()
                    state.selectExpandedDeckPage(target, kinds: activityKinds)
                    return
                }
                // A flick quick enough to skip `onChanged` still takes over from
                // the slide in flight, rather than from that slide's offset.
                if !swipe.isDragging { followDrag(value.translation.width, width: width) }
                // The page is chosen on release and the slide only catches up
                // to it, so a key or another swipe during the slide acts on
                // the page the user has already turned to.
                // A coalesced drag and release needs a placement update to
                // clear the previous spring before starting the next one.
                let needsPlacement = swipe.needsReleasePlacement(cards: visibleCards(width: width).map(\.id),
                                                                 drawn: drawnPositions)
                let generation = swipe.settle(from: activities[clampedPage].kind,
                                              to: activities[target].kind,
                                              direction: direction,
                                              pendingVelocity: needsPlacement ? value.velocity.width : nil)
                state.selectExpandedDeckPage(target, kinds: activityKinds)
                if !needsPlacement { slide(generation, width: width, velocity: value.velocity.width) }
            }
    }

    /// Runs the settling pair to whichever of its cards is selected. A spring
    /// already in flight is retargeted from where the cards are.
    private func slide(_ generation: Int, width: CGFloat, velocity: CGFloat) {
        let destination = swipe.destination(width: width)
        let release = NotchMotion.pageRelease(from: swipe.offset, to: destination,
                                              velocity: velocity, reduceMotion: reduceMotion)
        withAnimation(release, completionCriteria: .logicallyComplete) {
            swipe.startSlide(generation, to: destination)
        } completion: {
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) { swipe.finish(generation) }
        }
    }

    /// A drag that starts while the deck is still moving picks the selected
    /// card up from where it is drawn. Under Reduce Motion the cards stay put,
    /// but which one is being pulled in is still followed.
    private func followDrag(_ distance: CGFloat, width: CGFloat) {
        if !swipe.isDragging {
            dragOrigin = reduceMotion ? nil : drawnPositions.position(for: activities[clampedPage].kind) ?? 0
        }
        let offset = dragOrigin.map { origin in
            DeckSwipe.dragOffset(distance, from: origin, page: clampedPage,
                                 count: activities.count, width: width)
        }
        let takingOver = !swipe.isDragging && !reduceMotion
            && (swipe.isSettling || abs(dragOrigin ?? 0) > 0.1)
        swipe.drag(to: offset ?? 0, side: (offset ?? distance) < 0 ? 1 : -1,
                   kinds: activityKinds, selected: clampedPage, takingOver: takingOver)
    }

    /// Returns a drag that did not turn the page. A gesture that never moved
    /// the deck leaves it alone: the slide in flight belongs to an earlier
    /// swipe, whose page is already selected.
    private func cancelDrag(velocity: CGFloat) {
        guard swipe.isDragging else { return }
        withAnimation(NotchMotion.pageRelease(from: swipe.offset, to: 0,
                                             velocity: velocity, reduceMotion: reduceMotion)) {
            swipe.cancel()
        }
    }

    /// A compact route to the in-canvas overview keeps every page reachable
    /// without adding a control for every card to the footer.
    private var deckChrome: some View {
        let items = NotchDeckPickerItem.items(for: activityKinds)
        let selected = items.first { $0.kind == activities[clampedPage].kind }
        return HStack(spacing: NotchSpace.snug * readability) {
            Button {
                withAnimation(NotchMotion.swap()) { showingDeckPicker = true }
            } label: {
                HStack(spacing: NotchSpace.tight * readability) {
                    if let selected {
                        Image(systemName: selected.symbolName)
                            .font(.system(size: NotchType.caption * textScale, weight: .semibold))
                            .accessibilityHidden(true)
                        Text(selected.title)
                            .font(.system(size: NotchType.caption * textScale, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Image(systemName: "square.grid.2x2")
                        .font(.system(size: NotchType.caption * textScale, weight: .medium))
                        .foregroundStyle(.white.opacity(NotchOpacity.tertiary))
                        .accessibilityHidden(true)
                }
                .foregroundStyle(.white.opacity(NotchOpacity.secondary))
                .padding(.horizontal, NotchSpace.base * readability)
                .frame(height: NotchSpace.mark * readability)
                .contentShape(Capsule())
            }
            .buttonStyle(NotchObjectButtonStyle(cornerRadius: NotchSpace.mark * readability / 2,
                                                reduceMotion: reduceMotion))
            .frame(maxWidth: 210 * readability, alignment: .leading)
            .accessibilityLabel("Choose card")
            .accessibilityValue(selected?.title ?? "")
            .accessibilityHint("Card \(clampedPage + 1) of \(activities.count). Opens all cards.")

            if let position = NotchDeckPickerItem.positionLabel(page: clampedPage,
                                                                 count: activities.count) {
                Text(position)
                    .font(.system(size: NotchType.mono * textScale, weight: .medium, design: .rounded).monospacedDigit())
                    .foregroundStyle(.white.opacity(NotchOpacity.tertiary))
                    .padding(.horizontal, NotchSpace.bar * readability)
                    .frame(height: NotchSpace.mark * readability)
                    .background(.white.opacity(0.06), in: Capsule())
                    .accessibilityLabel("Card \(clampedPage + 1) of \(activities.count)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .frame(height: NotchSpace.mark * readability)
        .contentShape(Rectangle())
        .animation(NotchMotion.page(reduceMotion: reduceMotion), value: clampedPage)
        .animation(NotchMotion.page(reduceMotion: reduceMotion), value: activities.count)
    }

    /// Scrollable overview inside the existing deck canvas. The frame is
    /// shared with every card, so opening the picker never changes the notch
    /// size or creates a floating panel that can be clipped by the display.
    /// Being inside the pill, it needs no hold: leaving closes it like any card.
    private func deckPickerOverview(width: CGFloat, height: CGFloat) -> some View {
        NotchCardPicker(items: NotchDeckPickerItem.items(for: activityKinds),
                        selectedKind: activities.indices.contains(clampedPage) ? activities[clampedPage].kind : nil,
                        scale: readability, textScale: textScale, reduceMotion: reduceMotion,
                        onSelect: { kind in
                            guard let index = activityKinds.firstIndex(of: kind) else { return }
                            state.selectExpandedDeckPage(index, kinds: activityKinds)
                            closeDeckPicker()
                        }, onClose: closeDeckPicker)
            .frame(width: width, height: height, alignment: .top)
    }

    private func closeDeckPicker() {
        withAnimation(NotchMotion.swap()) { showingDeckPicker = false }
    }

    private var clampedPage: Int {
        state.resolvedExpandedDeckPage(for: activityKinds)
    }

    /// The card drawn at the centre of the deck: the selected one, except
    /// while a released swipe is still sliding away from the page before it.
    private var displayedPage: Int {
        swipe.leavingKind.flatMap { activityKinds.firstIndex(of: $0) } ?? clampedPage
    }

    private var selectedKind: String? {
        activities.indices.contains(clampedPage) ? activities[clampedPage].kind : nil
    }

    private var activityKinds: [String] { activities.map(\.kind) }

    /// A card arriving by key or because something else chose it. Only the
    /// arrival moves: a leaving card keeps the direction it was drawn with, so
    /// after a quick reversal it would slide off the wrong way.
    private var pageTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        let shift = NotchMotion.swapShift * readability * (state.expandedDeckDirection >= 0 ? 1 : -1)
        return .asymmetric(insertion: .offset(x: shift).combined(with: .opacity),
                           removal: .opacity)
    }
}

/// The moving page keeps its placement when its song, app, or meeting changes.
struct DeckCardPlacement: Identifiable {
    let activity: ExpandedActivity
    let index: Int
    let x: CGFloat

    var id: String { activity.kind }
}

/// Where each card was last drawn. Deliberately not observed: it changes on
/// every frame of a slide.
final class DrawnCardPositions: Sendable {
    private struct Sample {
        let x: CGFloat
        let placement: Int?
    }

    private struct Frame {
        var cards: [String: Sample] = [:]
        var acknowledgedGeneration = 0
    }

    private let frame = OSAllocatedUnfairLock(initialState: Frame())

    func position(for id: String) -> CGFloat? {
        frame.withLock { $0.cards[id]?.x }
    }

    func hasPlaced(_ cards: [String], generation: Int) -> Bool {
        frame.withLock { snapshot in
            cards.allSatisfy { snapshot.cards[$0]?.placement == generation }
        }
    }

    func record(_ x: CGFloat, for id: String, placement: Int?, release: DeckReleasePlacement?) {
        let acknowledgement = frame.withLock { snapshot -> DeckReleasePlacement? in
            snapshot.cards[id] = Sample(x: x, placement: placement)
            guard let release, placement == release.generation,
                  release.generation > snapshot.acknowledgedGeneration,
                  release.cards.allSatisfy({ snapshot.cards[$0]?.placement == release.generation })
            else { return nil }
            snapshot.acknowledgedGeneration = release.generation
            return release
        }
        if let acknowledgement {
            // Geometry may be evaluated off the main thread. Start the spring
            // after SwiftUI has applied this immediate placement update.
            DispatchQueue.main.async {
                acknowledgement.onDrawn(acknowledgement.generation)
            }
        }
    }

    func retain(_ ids: [String]) {
        let activeIDs = Set(ids)
        frame.withLock { $0.cards = $0.cards.filter { activeIDs.contains($0.key) } }
    }
}

struct DeckReleasePlacement: Sendable {
    let generation: Int
    let cards: [String]
    let onDrawn: @MainActor @Sendable (Int) -> Void
}

extension View {
    func deckCardSubject(id: String, transition: AnyTransition, whileSwiping: Bool) -> some View {
        ZStack(alignment: .top) {
            self.id(id)
                .transition(transition)
        }
        .animation(whileSwiping ? nil : NotchMotion.swap(), value: id)
    }

    func deckCardOffset(x: CGFloat, followsDrag: Bool, reduceMotion: Bool,
                        id: String, drawn: DrawnCardPositions, dragPlacement: Int? = nil,
                        releasePlacement: DeckReleasePlacement? = nil) -> some View {
        let placement = reduceMotion ? nil : releasePlacement?.generation ?? dragPlacement
        let marker = CGFloat(placement ?? (reduceMotion ? -2 : followsDrag ? -1 : 0))
        let position = reduceMotion ? 0 : x
        return transaction { transaction in
            if marker != 0 { transaction.animation = Animation(ImmediateCardPlacement()) }
        } body: { content in
            content.modifier(CardOffset(x: position, snapMarker: marker, requestedX: position,
                                        requestedMarker: marker, id: id, drawn: drawn,
                                        placement: placement, release: releasePlacement))
        }
    }
}

/// A nil transaction still adds the running spring's residual to a new
/// position. An animation that completes immediately applies the new position.
private struct ImmediateCardPlacement: CustomAnimation {
    func shouldMerge<Value: VectorArithmetic>(previous: Animation, value: Value, time: TimeInterval,
                                              context: inout AnimationContext<Value>) -> Bool { true }

    func animate<Value: VectorArithmetic>(value: Value, time: TimeInterval,
                                          context: inout AnimationContext<Value>) -> Value? { nil }
}

private struct CardOffset: GeometryEffect {
    var x: CGFloat
    // Switching to immediate placement must replace the spring even when the
    // requested position happens to equal its destination.
    var snapMarker: CGFloat
    let requestedX: CGFloat
    let requestedMarker: CGFloat
    let id: String
    let drawn: DrawnCardPositions
    let placement: Int?
    let release: DeckReleasePlacement?

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(x, snapMarker) }
        set {
            x = newValue.first
            snapMarker = newValue.second
        }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        let appliedPlacement = x == requestedX && snapMarker == requestedMarker ? placement : nil
        drawn.record(x, for: id, placement: appliedPlacement, release: release)
        return ProjectionTransform(CGAffineTransform(translationX: x, y: 0))
    }
}

/// Where a page swipe has got to, separate from which page is selected.
struct DeckSwipe: Equatable {
    var offset: CGFloat = 0
    /// The page a released swipe is sliding away from. The deck is drawn
    /// around it until the slide lands, although its successor is selected.
    private(set) var leavingKind: String?
    private var targetKind: String?
    /// The slide was turned around and is heading back to the page it left.
    private var isReturning = false
    /// A third card still in view when a new swipe set off the other way from
    /// a deck in motion. Drawn until it has slid out.
    private var trailingKind: String?
    /// Which side the target comes from: 1 for the next page, -1 for the last.
    private var direction = 1
    private var generation = 0
    /// A drag that took over a spring keeps one placement stamp across samples.
    private(set) var dragPlacement: Int?
    private(set) var pendingRelease: PendingRelease?

    struct PendingRelease: Equatable {
        let generation: Int
        let velocity: CGFloat
    }
    /// Whether the gesture in progress has moved the deck, and so may put it back.
    private(set) var isDragging = false
    /// The dragged card and the one it uncovers, if there is one.
    private var dragPair: [String] = []
    /// Which side of the dragged card that is: 1 for the next page, -1 for the last.
    private var dragSide = 1
    /// Something other than the pointer ended the drag in progress. The rest
    /// of that gesture does nothing: pulling on would grab a different card.
    private var isInterrupted = false

    var isSettling: Bool { leavingKind != nil }

    /// How far a drag puts the selected card from the centre, given where the
    /// drag found it. Past either end of the deck a small resistant movement
    /// acknowledges the gesture without suggesting that another page exists.
    static func dragOffset(_ distance: CGFloat, from origin: CGFloat, page: Int,
                           count: Int, width: CGFloat) -> CGFloat {
        let offset = origin + distance
        let side = offset < 0 ? 1 : -1
        if (0..<count).contains(page + side) {
            let limit = width * 0.95
            return min(max(limit, origin), max(min(-limit, origin), offset))
        }
        // If the spring overshot the end, only a further pull is resisted.
        let sign = CGFloat(-side)
        let edgeOrigin = max(0, sign * origin)
        let outwardPull = abs(offset) - edgeOrigin
        guard outwardPull > 0 else { return offset }
        return sign * (edgeOrigin + min(max(0, 18 - edgeOrigin), outwardPull * 0.15))
    }

    /// Reduce Motion was turned on. A slide lands now; a held drag stays held,
    /// with its cards at rest.
    mutating func stopMoving() {
        if isDragging {
            offset = 0
            dragPlacement = nil
        } else {
            clear()
        }
    }

    /// Follows the pointer, taking over from any slide still in flight.
    mutating func drag(to offset: CGFloat, side: Int, kinds: [String], selected: Int, takingOver: Bool = false) {
        guard !isInterrupted else { return }
        let placement = dragPlacement
        clear()
        self.offset = offset
        dragPlacement = placement ?? (takingOver ? generation : nil)
        isDragging = true
        dragSide = side
        dragPair = Self.pair(kinds: kinds, selected: selected, side: side)
    }

    /// Ends a drag that did not turn the page.
    mutating func cancel() {
        clear()
        isInterrupted = false
    }

    /// Whether the drag now being released was already ended by a change to
    /// the deck. Asking clears it, so the next gesture starts clean.
    mutating func takeInterruption() -> Bool {
        defer { isInterrupted = false }
        return isInterrupted
    }

    private static func pair(kinds: [String], selected: Int, side: Int) -> [String] {
        [selected, selected + side].filter(kinds.indices.contains).map { kinds[$0] }
    }

    /// Begins the slide to a page that is being selected now. Returns the
    /// token its completion must present to `finish`.
    mutating func settle(from leaving: String, to target: String, direction: Int,
                         pendingVelocity: CGFloat? = nil) -> Int {
        generation += 1
        isDragging = false
        dragPlacement = nil
        pendingRelease = pendingVelocity.map { PendingRelease(generation: generation, velocity: $0) }
        self.direction = direction
        leavingKind = leaving
        targetKind = target
        isReturning = false
        trailingKind = dragPair.last.flatMap { $0 == leaving || $0 == target ? nil : $0 }
        return generation
    }

    /// Selecting the slide's other card turns it around where it is, instead
    /// of dropping it and jumping that card to the centre. Returns the new
    /// token for `finish`, or nil if there is no slide to turn.
    mutating func turnBack(to kind: String?) -> Int? {
        guard isSettling, kind == (isReturning ? targetKind : leavingKind) else { return nil }
        generation += 1
        isReturning.toggle()
        if pendingRelease != nil { pendingRelease = PendingRelease(generation: generation, velocity: 0) }
        return generation
    }

    func needsReleasePlacement(cards: [String], drawn: DrawnCardPositions) -> Bool {
        guard let dragPlacement else { return false }
        return !drawn.hasPlaced(cards, generation: dragPlacement)
    }

    mutating func releaseAfterPlacement(_ generation: Int, selected: String?) -> PendingRelease? {
        guard let release = pendingRelease, release.generation == generation else { return nil }
        if selected == (isReturning ? leavingKind : targetKind) { return release }
        // An arrow can undo the release's selection before SwiftUI observes
        // either change. The cards are already placed, so reverse from here.
        if turnBack(to: selected) != nil { return pendingRelease }
        reset()
        return nil
    }

    mutating func startSlide(_ generation: Int, to offset: CGFloat) {
        guard generation == self.generation else { return }
        pendingRelease = nil
        self.offset = offset
    }

    /// The offset that puts the card this slide is heading for at the centre.
    func destination(width: CGFloat) -> CGFloat {
        isSettling && !isReturning ? CGFloat(-direction) * width : 0
    }

    /// Ends the slide, unless something has taken over since it began.
    mutating func finish(_ token: Int) {
        guard token == generation else { return }
        reset()
    }

    /// Selecting any page but the one being slid to abandons the slide.
    mutating func selectionChanged(to kind: String?) {
        guard !isSettling || kind != (isReturning ? leavingKind : targetKind) else { return }
        reset()
    }

    /// Live data added or removed a card. A slide carries on while both its
    /// pages exist, and a drag while the card it uncovers is still the
    /// neighbour. Otherwise the deck goes back to rest.
    mutating func kindsChanged(to kinds: [String]) {
        if let leavingKind, let targetKind,
           kinds.contains(leavingKind), kinds.contains(targetKind) { return }
        if isDragging, let dragged = dragPair.first, let index = kinds.firstIndex(of: dragged),
           Self.pair(kinds: kinds, selected: index, side: dragSide) == dragPair { return }
        reset()
    }

    /// The cards to draw and how far each sits from the centre. A slide's two
    /// pages are found by kind, so a card inserted between them mid-slide
    /// does not take the place of the one arriving.
    func placements(kinds: [String], selected: Int, width: CGFloat) -> [(index: Int, x: CGFloat)] {
        guard kinds.indices.contains(selected) else { return [] }
        if let leavingKind, let targetKind,
           let leaving = kinds.firstIndex(of: leavingKind),
           let target = kinds.firstIndex(of: targetKind) {
            var cards = [(index: leaving, x: offset), (index: target, x: CGFloat(direction) * width + offset)]
            if let trailing = trailingKind.flatMap({ kinds.firstIndex(of: $0) }) {
                cards.append((index: trailing, x: CGFloat(-direction) * width + offset))
            }
            return cards
        }
        let side = offset > 0 ? -1 : 1
        guard offset != 0, kinds.indices.contains(selected + side) else { return [(selected, offset)] }
        return [(selected, offset), (selected + side, CGFloat(side) * width + offset)]
    }

    mutating func reset() {
        if isDragging { isInterrupted = true }
        clear()
    }

    private mutating func clear() {
        generation += 1
        isDragging = false
        dragPair = []
        offset = 0
        leavingKind = nil
        targetKind = nil
        isReturning = false
        trailingKind = nil
        dragPlacement = nil
        pendingRelease = nil
    }
}
