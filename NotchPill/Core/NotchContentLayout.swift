import AppKit
import CoreGraphics

/// Render metrics for the notch pill — size and readability scale derived from
/// how many chips/cards are actually visible.
struct NotchContentLayoutMetrics {
    var size: CGSize
    /// Scales spacing, icons, and pill chrome.
    var readability: CGFloat
    /// Scales typography — grows faster than `readability` when items are few.
    var textScale: CGFloat
}

/// Computes pill dimensions and readability scaling from visible chips/cards.
/// The expanded deck keeps one size while its pages change.
enum NotchContentLayout {
    // MARK: - Collapsed

    /// Width of each wing the agent strip adds beside the camera. Both wings
    /// are the same width so the hardware notch stays centred in the pill.
    /// Barely wider than the logo or the reading, so the pill hugs the camera.
    static let agentStripWingWidth: CGFloat = 38
    static let agentStripPlanWingWidth: CGFloat = 60

    /// Transparent host space must also fit the unscaled collapsed readings.
    static func hostSize(expanded: CGSize, metrics: NotchMetrics, reservesAgentStrip: Bool) -> CGSize {
        guard reservesAgentStrip else { return expanded }
        return CGSize(width: max(expanded.width, metrics.notchWidth + 2 * agentStripPlanWingWidth),
                      height: max(expanded.height, agentStripHeight(metrics: metrics)))
    }

    /// The strip runs a little past the reported notch height: macOS reports
    /// the menu bar's height, and the camera housing reaches slightly lower.
    static let agentStripExtraHeight: CGFloat = 2

    static func agentStripHeight(metrics: NotchMetrics) -> CGFloat {
        metrics.notchHeight + agentStripExtraHeight
    }

    /// The closed pill when the agent strip is up: the notch plus a wing on
    /// each side, at the notch's own height. With chips below as well, the
    /// pill takes whichever is wider and the chips' own height and scale.
    static func collapsedLayout(metrics: NotchMetrics, chips: [CollapsedChip],
                                showsAgentStrip: Bool, showsPlanWindows: Bool = false) -> NotchContentLayoutMetrics {
        var layout = collapsedLayout(metrics: metrics, chips: chips)
        guard showsAgentStrip else { return layout }
        let wing = showsPlanWindows ? agentStripPlanWingWidth : agentStripWingWidth
        let stripWidth = metrics.notchWidth + 2 * wing
        layout.size.width = max(layout.size.width, stripWidth)
        layout.size.height = max(layout.size.height, agentStripHeight(metrics: metrics))
        return layout
    }

    static func collapsedLayout(metrics: NotchMetrics, chips: [CollapsedChip]) -> NotchContentLayoutMetrics {
        guard !chips.isEmpty else {
            return NotchContentLayoutMetrics(size: metrics.collapsedSize, readability: 1, textScale: 1)
        }

        // Two 4pt gaps around each 2pt separator in CollapsedIndicatorsRow.
        let spacing: CGFloat = 10
        let padding: CGFloat = 20
        let maxW = min(metrics.maxExpandedRenderedWidth, metrics.notchWidth + 280)
        let minW = metrics.notchWidth + 16

        let baseWidths = chips.map { collapsedChipBaseWidth($0) }
        let baseRowWidth = baseWidths.reduce(0, +)
            + spacing * CGFloat(max(0, chips.count - 1))
            + padding

        let readability = fitReadability(
            itemCount: chips.count,
            baseRowWidth: baseRowWidth,
            maxWidth: maxW,
            fewItemBoost: (2.1, 1.75, 1.45)
        )
        let rowHeight: CGFloat = 30 * readability
        let width = min(maxW, max(minW, baseRowWidth * readability))
        return NotchContentLayoutMetrics(
            size: CGSize(width: width, height: metrics.notchHeight + rowHeight),
            readability: readability,
            textScale: textScale(forLayoutScale: readability)
                * textCompensation(forUserScale: metrics.userScale)
        )
    }

    static func collapsedSize(metrics: NotchMetrics, chips: [CollapsedChip]) -> CGSize {
        collapsedLayout(metrics: metrics, chips: chips).size
    }

    // MARK: - Expanded

    /// Clearance below the hardware/menu-bar height, spent once by the root
    /// and every expanded surface's height budget. Content begins below the
    /// hardware bottom with a small inner margin. These are rendered points:
    /// user width scaling must not shrink the clearance into the silhouette.
    static func surfaceTopInset(metrics: NotchMetrics) -> CGFloat {
        let clearance = metrics.hasPhysicalNotch
            ? 12
            : ExpandedNotchShape.floatingGap + 12
        return max(metrics.topGap, clearance)
    }

    /// The remaining body/footer canvas after the root's single top spacer.
    static func surfaceContentHeight(metrics: NotchMetrics, surfaceSize: CGSize) -> CGFloat {
        max(0, surfaceSize.height - metrics.notchHeight - surfaceTopInset(metrics: metrics))
    }

    /// The attached island is a deck, not a dashboard. Every activity gets a
    /// readable full-width page, so adding media, quota, CI, or another agent
    /// never turns the notch into a wider or denser strip of tiny cards.
    static func expandedDeckLayout(metrics: NotchMetrics, activities: [ExpandedActivity]) -> NotchContentLayoutMetrics {
        let maxW = metrics.maxExpandedRenderedWidth
        let preferredWidth = 400 * metrics.userScale
        let width = min(maxW, max(metrics.notchWidth + 112, preferredWidth))
        // Every page uses the same canvas. Reserve the full card budget and
        // footer even when there is only one visible card, so swipes and live
        // changes in the deck never resize the island around its contents.
        return NotchContentLayoutMetrics(
            size: CGSize(width: width,
                         height: metrics.notchHeight + surfaceTopInset(metrics: metrics) + expandedContentCeiling
                            + deckChromeHeight + expandedTrayInset),
            readability: 1,
            textScale: textCompensation(forUserScale: metrics.userScale)
        )
    }

    /// Top + bottom padding the expanded deck spends to keep content off the
    /// silhouette rim (`NotchSpace.base` each). Shared by the height budget
    /// and `ExpandedView` so the dots cannot be pushed past the lower edge.
    static let expandedTrayInset: CGFloat = NotchSpace.base * 2

    static func expandedDeckSize(metrics: NotchMetrics, activities: [ExpandedActivity]) -> CGSize {
        expandedDeckLayout(metrics: metrics, activities: activities).size
    }

    /// The footer is a navigation control, so one-page decks do not need it.
    /// Shared by layout and the view so its space is always budgeted correctly.
    static func showsDeckChrome(for activities: [ExpandedActivity]) -> Bool {
        activities.count > 1
    }

    // MARK: - Dev ready peek

    /// What one peek row actually renders (`DevReadyPeekRow.tapRow`): a ~16pt
    /// title line, 3pt of `VStack` spacing, a ~16pt badge capsule (10pt text plus
    /// 2pt padding each side), and 7pt of vertical padding top and bottom.
    ///
    /// Was 42, which under-budgeted by roughly the padding — invisible while
    /// peeks were one row of a short title, then clipping the bottom row once
    /// several stacked up. A single-alert peek isn't in a ScrollView, so an
    /// under-budgeted row is cut off by the window rather than scrolled to.
    static let devReadyRowHeight: CGFloat = 52
    /// Answer capsule size. Also the minimum *width*, so a one-character label
    /// ("1") is still a square target rather than a sliver. 32 rather than the
    /// old ~24: these are the primary action on a waiting peek and were the
    /// smallest thing on it.
    static let answerButtonHeight: CGFloat = 32
    static let answerButtonSpacing: CGFloat = 8
    /// Width the per-row ✕ occupies: a 28pt target plus its 8pt trailing padding.
    static let dismissControlWidth: CGFloat = 36
    /// The reply (↰) control: a 28pt circle plus its 8pt trailing padding.
    static let replyControlWidth: CGFloat = 36
    static let devReadyMaxVisibleRows = 3
    static let devReadyHeaderHeight: CGFloat = 18
    static let devReadyBottomInset: CGFloat = 4

    static func peekViewportHeight(contentHeight: CGFloat, rowCount: Int) -> CGFloat {
        max(0, contentHeight - (rowCount > 1 ? devReadyHeaderHeight : 0) - devReadyBottomInset)
    }
    /// Wider than collapsed/hover chips so agent names and subtitles fit
    /// comfortably.
    ///
    /// Do not raise this to buy room for new controls: the peek is capped at
    /// `maxExpandedRenderedWidth` (`designExpandedWidth * scale`, ~416pt on real
    /// hardware), so a larger minimum is silently clamped away and only breaks
    /// the invariant that a peek is at least this wide. Controls have to be paid
    /// for out of the title, which truncates — never out of the badges, which
    /// would wrap and push the row past its budgeted height.
    static let devReadyMinWidth: CGFloat = 380

    static func devReadyListHeight(rowCount: Int) -> CGFloat {
        let visible = min(max(1, rowCount), devReadyMaxVisibleRows)
        let dividers = max(0, visible - 1)
        return devReadyRowHeight * CGFloat(visible) + CGFloat(dividers)
    }

    /// Ceiling on how tall a caption may push the peek.
    ///
    /// Was four, which still truncated ordinary dictation: the peek is capped
    /// near 416pt wide, so a line holds roughly 47 characters and four lines
    /// ran out inside two spoken sentences — the ellipsis was back. Eight
    /// covers a paragraph (~375 characters) and still leaves the peek shorter
    /// than the screen.
    ///
    /// A ceiling stays, rather than growing without limit: past a paragraph the
    /// notch stops being a glance and becomes a document, and the full text is
    /// already on the clipboard. Where the estimate falls short the title
    /// shrinks to fit instead of truncating — see `titleMinimumScale`.
    static let baseTitleMaxLines = 12

    /// The ceiling after the user's caption-size preference is applied.
    static func titleMaxLines(scale: Double = 1) -> Int {
        max(1, Int((Double(baseTitleMaxLines) * scale).rounded()))
    }

    /// Kept for callers that do not scale (and for the default argument below).
    static var titleMaxLines: Int { baseTitleMaxLines }

    /// How far a wrapped title may shrink to avoid an ellipsis.
    ///
    /// The line estimate is a character-count approximation — real glyph widths
    /// vary, so a caption that needs 8.2 lines by measurement would truncate at
    /// an 8-line limit no matter how carefully the constant is tuned. Allowing
    /// the type to drop to 80% (13pt → ~10.4pt, still comfortably readable)
    /// turns that class of near-miss into slightly smaller text rather than
    /// lost words, which is the better trade for something you enabled in order
    /// to read.
    ///
    /// It also absorbs the estimator's error in the one direction the height
    /// budget cannot: shrinking never needs more height than was reserved.
    static let titleMinimumScale: CGFloat = 0.8

    /// Height of one wrapped title line at the peek's 13pt semibold, including
    /// the `VStack(spacing: 3)` the row draws between lines.
    static let titleLineHeight: CGFloat = 17

    /// Width a peek gets when its title wraps.
    ///
    /// Ordinary peeks are capped at `maxExpandedRenderedWidth` — 720 × 0.54 ≈
    /// 389pt here — which with `devReadyMinWidth` at 380 leaves them barely a
    /// character of slack. That is right for an agent peek, whose title is a
    /// label and whose job is to stay notch-shaped.
    ///
    /// It is the wrong ceiling for a caption. At ~389pt a line holds about 47
    /// characters, so a spoken paragraph needs eight of them and anything
    /// longer truncates no matter how the height budget is tuned. Height was
    /// never the scarce resource; **width** was. Doubling the width halves the
    /// lines, which is the only change here with real headroom in it.
    ///
    /// Bounded by the actual screen rather than a constant, so this cannot
    /// produce a peek wider than the display on hardware I cannot test. 60% of
    /// the screen keeps it recognisably a notch element rather than a banner,
    /// and it never returns less than the ordinary cap.
    static func peekWidthCeiling(metrics: NotchMetrics, wrapping: Bool,
                                 scale: Double = 1) -> CGFloat {
        let ordinary = metrics.maxExpandedRenderedWidth
        guard wrapping else { return ordinary }
        let fraction = min(0.94, 0.72 * scale)
        guard metrics.screenWidth > 0 else {
            return max(ordinary, min(760 * CGFloat(scale), 1200))
        }
        // Never wider than the screen, whatever the preference says: the peek
        // is centred on the notch, so an over-wide one would hang off both
        // edges rather than simply looking large.
        return max(ordinary, min(metrics.screenWidth * CGFloat(fraction),
                                 metrics.screenWidth - 24))
    }

    /// Characters that fit on one line of the 13pt semibold title at `width`.
    ///
    /// Kept for the height *estimate* only. Text is not monospaced, so this
    /// average is wrong for any individual sentence — see `measuredTitleLines`.
    static func titleCharactersPerLine(width: CGFloat) -> Int {
        // The row spends width on the status dot, the source icon and controls.
        let textWidth = width - (dismissControlWidth + 70)
        return max(8, Int(textWidth / 6.6))
    }

    /// The exact font `DevReadyPeekRow` renders a title in. Measuring against
    /// anything else is guesswork, and guessing low is what puts an ellipsis on
    /// a sentence that was supposed to fit.
    static let titleFont = NSFont.systemFont(ofSize: 13, weight: .semibold)

    /// Width left for the title once the row's furniture is paid for: status
    /// dot, source icon, and the ✕ (plus ↰ where a row can reply).
    static func titleTextWidth(inPeekOfWidth width: CGFloat, replyable: Bool) -> CGFloat {
        max(60, width - (dismissControlWidth + (replyable ? replyControlWidth : 0) + 70))
    }

    /// Lines this exact string needs at this exact width, by measuring it.
    ///
    /// The old character-count estimate divided length by an average glyph
    /// width. That average is wrong for every real sentence — "Will" and "MMMM"
    /// are the same four characters and nowhere near the same width — and when
    /// it guessed low the row was given `lineLimit(1)` for text that needed
    /// 1.2 lines, so the tail was replaced by "…". A short sentence truncating
    /// while a long one wrapped fine was exactly this: the estimate only has to
    /// be wrong by one line, and it is wrongest near the boundary.
    ///
    /// TextKit answers the same question the renderer will ask, so the count is
    /// right by construction rather than by tuning a constant.
    static func measuredTitleLines(for text: String, width: CGFloat,
                                   maxLines: Int, replyable: Bool = false) -> Int {
        guard !text.isEmpty else { return 1 }
        let textWidth = titleTextWidth(inPeekOfWidth: width, replyable: replyable)
        let bounds = NSAttributedString(string: text, attributes: [.font: titleFont])
            .boundingRect(with: CGSize(width: textWidth, height: .greatestFiniteMagnitude),
                          options: [.usesLineFragmentOrigin, .usesFontLeading])
        let lines = Int(ceil(bounds.height / titleLineHeight - 0.01))
        return min(maxLines, max(1, lines))
    }

    /// Lines a title of this length needs.
    ///
    /// Estimated from `devReadyMinWidth` rather than the peek's final width,
    /// and that choice is deliberate: the real peek is never *narrower* than
    /// the minimum, so a wider one needs fewer lines than this predicts. The
    /// error therefore only ever runs toward reserving height that goes unused,
    /// never toward text drawn outside the window.
    static func titleLines(for text: String,
                           width: CGFloat = devReadyMinWidth,
                           maxLines: Int = baseTitleMaxLines) -> Int {
        let perLine = titleCharactersPerLine(width: width)
        let needed = Int(ceil(Double(text.count) / Double(perLine)))
        return min(maxLines, max(1, needed))
    }

    /// Extra height the wrapped titles add, over the one line already inside
    /// `devReadyRowHeight`. Summed over the rows actually shown, largest first,
    /// on the same reasoning as `waitingExtraHeight`.
    static func titleExtraHeight(alerts: [DevReadyAlert],
                                 lines: [String: Int] = [:]) -> CGFloat {
        alerts
            .map { CGFloat(max(1, lines[$0.id] ?? $0.titleLines ?? 1) - 1) * titleLineHeight }
            .sorted(by: >)
            .prefix(devReadyMaxVisibleRows)
            .reduce(0, +)
    }

    /// The shape a caption should settle into before it is worth getting wider.
    ///
    /// Width is spent only to keep a caption from becoming a tall column. Below
    /// this many lines the peek has a sensible shape already and taking more of
    /// the screen buys nothing; above it, widening is what stops the pill from
    /// running down the display.
    static let captionTargetLines = 4

    /// The narrowest width that shows the text, rather than the widest allowed.
    ///
    /// The ceiling is a *limit*, and using it as the answer made every caption
    /// the same enormous width: a short sentence became a 1050pt ribbon two
    /// lines tall, which is a worse shape than the one it replaced. Extra width
    /// is only worth taking when the alternative is running out of lines.
    ///
    /// So: grow only until the text fits inside the line budget, then take back
    /// whatever the last line did not use. That second step is what removes the
    /// dead space after a short caption — wrapped text almost never fills its
    /// final line, and a box sized to the width you *offered* rather than the
    /// width the text *used* has a blank tail by construction.
    static func fittedCaptionWidth(titles: [String], ordinary: CGFloat, ceiling: CGFloat,
                                   targetLines: Int, replyable: Bool) -> CGFloat {
        guard ceiling > ordinary else { return ordinary }
        func linesNeeded(at width: CGFloat) -> Int {
            titles.map {
                measuredTitleLines(for: $0, width: width, maxLines: .max, replyable: replyable)
            }.max() ?? 1
        }
        // Binary search the narrowest width inside the budget. Widths are
        // continuous and the line count falls monotonically with width, so a
        // handful of probes lands within a point of the boundary.
        var low = ordinary
        var high = ceiling
        if linesNeeded(at: ordinary) <= targetLines {
            high = ordinary
        } else if linesNeeded(at: ceiling) > targetLines {
            // Even the widest peek cannot hold it. Take the ceiling; the line
            // cap and `minimumScaleFactor` absorb the remainder.
            return ceiling
        } else {
            for _ in 0..<12 {
                let mid = (low + high) / 2
                if linesNeeded(at: mid) <= targetLines { high = mid } else { low = mid }
            }
        }
        let fitted = high
        // Reclaim the unused tail of the last line.
        let furniture = fitted - titleTextWidth(inPeekOfWidth: fitted, replyable: replyable)
        let ink = titles.map { title -> CGFloat in
            guard !title.isEmpty else { return 0 }
            return NSAttributedString(string: title, attributes: [.font: titleFont])
                .boundingRect(with: CGSize(width: titleTextWidth(inPeekOfWidth: fitted,
                                                                replyable: replyable),
                                           height: .greatestFiniteMagnitude),
                              options: [.usesLineFragmentOrigin, .usesFontLeading])
                .width
        }.max() ?? 0
        // +2 for the rounding TextKit does between measuring and drawing. Never
        // narrower than an ordinary peek, and never wider than what we fitted.
        let tightened = min(fitted, max(ordinary, ceil(ink) + furniture + 2))
        // Taking width back must not cost a line — a word pushed onto a new row
        // would trade the blank tail for a taller pill.
        return linesNeeded(at: tightened) <= linesNeeded(at: fitted) ? tightened : fitted
    }

    /// One answer for "how wide is the peek, and how many lines does each row
    /// get", so the window, the height budget and the renderer cannot disagree.
    ///
    /// They used to. `titleLines` was baked into the alert at ~380pt, the width
    /// was then clamped by a character-count heuristic that could land anywhere
    /// between 380 and the ceiling, and the row was given a `lineLimit` computed
    /// for neither. A short caption came out at ~494pt with `lineLimit(1)` and
    /// truncated; only text long enough to push the heuristic past the ceiling
    /// got the wide peek it needed.
    struct PeekTitleLayout {
        var width: CGFloat
        var lines: [String: Int]
        func lines(for alert: DevReadyAlert) -> Int { lines[alert.id] ?? 1 }
    }

    /// Last computed answer, kept because this is called from a view body.
    ///
    /// Sizing a peek now measures text rather than counting characters, and
    /// `fittedCaptionWidth` probes a dozen widths to find the narrowest fit —
    /// so one call can lay out a long caption fifteen times. SwiftUI re-renders
    /// this view on hover ticks, which run at display rate, and the peek's
    /// contents almost never change while it is on screen. A single-entry memo
    /// therefore removes essentially all of the repeat work; without it the
    /// cost scales with the length of what you dictated, on every frame.
    @MainActor private static var memo: (key: PeekTitleKey, value: PeekTitleLayout)?

    private struct PeekTitleKey: Equatable {
        var titles: [String]
        var ids: [String]
        var ordinary: CGFloat
        var ceiling: CGFloat
        var maxLines: Int
        var replyable: Bool
    }

    @MainActor
    static func peekTitleLayout(metrics: NotchMetrics, alerts: [DevReadyAlert],
                                answerEnabled: Bool? = nil) -> PeekTitleLayout {
        let replyEnabled = answerEnabled ?? AppSettings.shared.agentReplyEnabled
        let anyReplyable = alerts.contains { $0.canReplyFromNotch(replyEnabled: replyEnabled) }
        let controls = dismissControlWidth + (anyReplyable ? replyControlWidth : 0)
        let labelLen = CGFloat(alerts.map { ($0.agent ?? $0.source ?? $0.title).count }.max() ?? 16)
        let titleLen = CGFloat(alerts.map(\.title.count).max() ?? 16)
        let contentWidth = 300 + controls + max(labelLen, titleLen) * 2.5
        let maxLines = titleMaxLines(scale: AppSettings.shared.captionScale)

        // What the peek would be if nothing wrapped — an agent ping's width.
        let ordinary = min(
            peekWidthCeiling(metrics: metrics, wrapping: false),
            max(metrics.notchWidth + 168, devReadyMinWidth, contentWidth)
        )
        let ceilingForKey = peekWidthCeiling(metrics: metrics, wrapping: true,
                                             scale: AppSettings.shared.captionScale)
        let key = PeekTitleKey(titles: alerts.map(\.displayTitle), ids: alerts.map(\.id),
                               ordinary: ordinary, ceiling: ceilingForKey,
                               maxLines: maxLines, replyable: anyReplyable)
        if let memo, memo.key == key { return memo.value }

        // Wrapping is decided by measuring at that width, not by guessing from
        // length. Anything that does not fit on one line there is content
        // rather than a label, and content gets the wider ceiling outright —
        // *not* `min`'d against the character heuristic, which is what used to
        // strand a short caption at a width its own text did not fit in.
        let wrapping = alerts.contains {
            measuredTitleLines(for: $0.displayTitle, width: ordinary,
                               maxLines: maxLines, replyable: anyReplyable) > 1
        }
        let ceiling = ceilingForKey
        let width = wrapping
            ? fittedCaptionWidth(titles: alerts.map(\.displayTitle),
                                 ordinary: ordinary, ceiling: ceiling,
                                 targetLines: captionTargetLines, replyable: anyReplyable)
            : ordinary
        // Measured again at the width actually used: a caption that needed six
        // lines at 389pt may need two at 1058pt, and reserving six would leave
        // four lines of empty pill under it.
        var lines: [String: Int] = [:]
        for alert in alerts {
            lines[alert.id] = measuredTitleLines(for: alert.displayTitle, width: width,
                                                 maxLines: maxLines, replyable: anyReplyable)
        }
        let result = PeekTitleLayout(width: width, lines: lines)
        memo = (key, result)
        return result
    }

    @MainActor
    static func devReadyLayout(metrics: NotchMetrics, alerts: [DevReadyAlert],
                               answerEnabled: Bool? = nil) -> NotchContentLayoutMetrics {
        let count = max(1, alerts.count)
        let headerHeight: CGFloat = count > 1 ? devReadyHeaderHeight : 0
        let listHeight = devReadyListHeight(rowCount: count)
        let title = peekTitleLayout(metrics: metrics, alerts: alerts, answerEnabled: answerEnabled)
        let height = metrics.notchHeight + surfaceTopInset(metrics: metrics) + headerHeight + listHeight + devReadyBottomInset
            + titleExtraHeight(alerts: alerts, lines: title.lines)
        return NotchContentLayoutMetrics(
            size: CGSize(width: title.width, height: height),
            readability: 1.05,
            textScale: 1.08
        )
    }

    /// Extra height `.waiting` rows need on top of `devReadyRowHeight`, budgeted
    /// against what `DevReadyPeekRow` actually renders (Tiles.swift). Per row:
    ///
    /// - `6`  — the row's outer `VStack(spacing: 6)` between the tap row and the
    ///          waiting section (the section is always present for `.waiting`).
    /// - `30` — the two-line `.lineLimit(2)` message at 11pt (2 × ~14pt leading
    ///          plus a little slack), when that alert carries one.
    /// - the answer button row: the inner `VStack(spacing: 6)` gap, the capsule
    ///   (`answerButtonHeight`), and the row's `.padding(.bottom, 6)`.
    ///
    /// Under-budgeting here is not cosmetic: a single-alert peek skips the
    /// `ScrollView` and `devReadyContent` pins the list to the window height, so
    /// anything past it draws outside the NSWindow — clipped *and* not
    /// hit-testable, i.e. the answer capsules stop taking clicks.
    ///
    /// The allowance is **per row**, summed over the rows the peek actually shows.
    /// A single flat allowance was enough only while two waiting peeks could not
    /// coexist; once alerts are keyed on `sessionId`, several sessions on one
    /// project stay on screen together, and one allowance stretched across them
    /// left every row after the first without room for its own question line —
    /// its answer buttons rendered under the previous row's text with the
    /// question scrolled out of view, so you could not tell what you were
    /// answering.
    ///
    /// `devReadyLayout` shows at most `devReadyMaxVisibleRows`, so only that many
    /// allowances are budgeted — the **largest** ones, since any row can be
    /// scrolled to and none of them may clip when it is.
    /// - Parameter answerEnabled: overrides `AppSettings.shared.agentReplyEnabled`.
    ///   Tests pass it explicitly so they never read (or write) the developer's
    ///   real UserDefaults. (It is `Bool?` rather than a defaulted `Bool` because
    ///   a default argument is evaluated in a nonisolated context and cannot
    ///   touch the main-actor singleton.)
    @MainActor
    static func waitingExtraHeight(
        alerts: [DevReadyAlert],
        answerEnabled: Bool? = nil
    ) -> CGFloat {
        let enabled = answerEnabled ?? AppSettings.shared.agentReplyEnabled
        return alerts
            .map { waitingRowExtra(for: $0, answerEnabled: enabled) }
            .sorted(by: >)
            .prefix(devReadyMaxVisibleRows)
            .reduce(0, +)
    }

    /// One `.waiting` row's extra height over `devReadyRowHeight`, budgeted
    /// against what that row renders — evaluated per alert, because two waiting
    /// rows can differ (one carries a question, one is stale and so draws no
    /// buttons).
    @MainActor
    private static func waitingRowExtra(
        for alert: DevReadyAlert,
        answerEnabled: Bool
    ) -> CGFloat {
        guard alert.kind == .waiting else { return 0 }
        // Same rule the row draws by — shared rather than mirrored, because
        // when these two drifted the peek reserved space for buttons it never
        // drew.
        let canAnswer = alert.canAnswerFromNotch(replyEnabled: answerEnabled)
        let canReply = alert.canReplyFromNotch(replyEnabled: answerEnabled)
        let parsed = alert.parsedQuestion
        let hasFetchOptions = parsed.map { !$0.options.isEmpty } ?? false
        let sectionSpacing: CGFloat = 6
        // A permission request draws its own body — a summary line plus up to
        // four diff lines — in place of the one-line question. Fetch option
        // rows can still sit under that body (Allow/Deny, Approve/Revise).
        var extra: CGFloat = sectionSpacing
        let hasWaitingBody = alert.permissionRequest != nil || hasFetchOptions || alert.questionText != nil
        if let request = alert.permissionRequest {
            let lines = request.isPlan ? request.planPreview.count
                : max(request.previewLines.count, request.commandPreviewLineLimit)
            extra += 18 + CGFloat(lines) * 14 + 6
        } else if hasFetchOptions {
            extra += fetchQuestionHeadlineHeight
        } else if alert.questionText != nil {
            extra += 30
        }
        var renderedControls = false
        if hasFetchOptions, let parsed {
            if canAnswer {
                extra += fetchOptionsHeight(parsed, includeOther: parsed.hasOther && canReply)
                renderedControls = true
            } else if parsed.hasOther && canReply {
                extra += fetchOtherRowHeight + 6
                renderedControls = true
            }
        } else if canAnswer {
            extra += 6 + answerButtonHeight + 6
            renderedControls = true
        }
        if hasWaitingBody, !renderedControls {
            extra += waitingMessageBottomPadding
        }
        return extra
    }

    /// Breathing room beneath a waiting row's message when no button controls follow it.
    static let waitingMessageBottomPadding: CGFloat = 8

    /// Headline above Fetch option rows (`12.5pt` bold, one wrapped line).
    static let fetchQuestionHeadlineHeight: CGFloat = 22
    /// Compact "Other…" row under the numbered choices.
    static let fetchOtherRowHeight: CGFloat = 28
    /// Option row with only a label and keycap.
    static let fetchOptionRowHeight: CGFloat = 36
    /// Option row that also draws a two-line description.
    static let fetchOptionRowWithDescriptionHeight: CGFloat = 54
    /// Gap between Fetch option rows (`VStack(spacing: 5)`).
    static let fetchOptionRowSpacing: CGFloat = 5

    /// Height of the numbered option stack the waiting peek actually draws.
    static func fetchOptionsHeight(_ parsed: ParsedQuestion, includeOther: Bool) -> CGFloat {
        let rows = parsed.options.reduce(CGFloat(0)) { total, option in
            let hasDesc = !(option.description?.isEmpty ?? true)
            return total + (hasDesc ? fetchOptionRowWithDescriptionHeight : fetchOptionRowHeight)
        }
        let count = parsed.options.count + (includeOther ? 1 : 0)
        let gaps = fetchOptionRowSpacing * CGFloat(max(0, count - 1))
        let other = includeOther ? fetchOtherRowHeight : 0
        return rows + gaps + other + 6
    }

    /// Taller peek for `.waiting` alerts — adds room for the question message line
    /// and (when answerable) the Yes/No/1/2/3 button row. See
    /// `waitingExtraHeight` for the per-component budget.
    @MainActor
    static func waitingLayout(
        metrics: NotchMetrics,
        alerts: [DevReadyAlert],
        answerEnabled: Bool? = nil
    ) -> NotchContentLayoutMetrics {
        let base = devReadyLayout(metrics: metrics, alerts: alerts, answerEnabled: answerEnabled)
        let extra = waitingExtraHeight(alerts: alerts, answerEnabled: answerEnabled)
        return NotchContentLayoutMetrics(
            size: CGSize(width: base.size.width, height: base.size.height + extra),
            readability: base.readability,
            textScale: base.textScale
        )
    }

    /// Fixed-size peek for the in-app update progress bar.
    static func updateLayout(metrics: NotchMetrics) -> NotchContentLayoutMetrics {
        let width = min(metrics.designExpandedWidth * metrics.scale,
                        max(metrics.notchWidth + 240, 380))
        let height = metrics.notchHeight + surfaceTopInset(metrics: metrics) + 78
        return NotchContentLayoutMetrics(
            size: CGSize(width: width, height: height),
            readability: 1.05,
            textScale: 1.05
        )
    }

    /// Room for the agent's question above the field: two 11pt lines plus the
    /// VStack's spacing. Must match what `ReplyComposeView` renders.
    static let replyQuestionExtra: CGFloat = 36

    /// Composer panel for the in-notch reply field. Grows when the target is a
    /// question, so the user can read what was asked while typing the answer
    /// instead of switching back to the terminal to re-read it.
    static func replyComposeLayout(metrics: NotchMetrics,
                                   hasQuestion: Bool = false) -> NotchContentLayoutMetrics {
        let width = min(metrics.designExpandedWidth * metrics.scale,
                        max(metrics.notchWidth + 240, 380))
        let height = metrics.notchHeight + surfaceTopInset(metrics: metrics) + 92
            + (hasQuestion ? replyQuestionExtra : 0)
        return NotchContentLayoutMetrics(
            size: CGSize(width: width, height: height),
            readability: 1.05,
            textScale: 1.05
        )
    }

    /// Typography grows faster than layout when there is extra room.
    static func textScale(forLayoutScale scale: CGFloat) -> CGFloat {
        guard scale > 1 else { return max(0.82, scale) }
        return scale + (scale - 1) * 0.9
    }

    /// Type compensation for the user's size preference.
    ///
    /// The whole pill is shrunk uniformly, type included — so at 70% the text
    /// would render at 70% and become the first thing that stops being
    /// readable. This gives most of that back: shrinking to 70% still yields
    /// ~86% type, so the pill gets meaningfully smaller while the words stay
    /// legible. Growing is left alone; nobody enlarges the pill and then
    /// complains the text is too big.
    static func textCompensation(forUserScale userScale: CGFloat) -> CGFloat {
        guard userScale > 0, userScale < 1 else { return 1 }
        return 1 / pow(userScale, 0.55)
    }

    // MARK: - Fit math

    /// Fits the collapsed chip row to its display, with a modest readability
    /// boost when a short row has room to grow.
    private static func fitReadability(
        itemCount: Int,
        baseRowWidth: CGFloat,
        maxWidth: CGFloat,
        fewItemBoost: (CGFloat, CGFloat, CGFloat)
    ) -> CGFloat {
        guard baseRowWidth > 0, maxWidth > 0 else { return 1 }
        let fitScale = maxWidth / baseRowWidth
        if baseRowWidth <= maxWidth {
            switch itemCount {
            case 1: return min(fewItemBoost.0, max(1.6, fitScale * 0.95))
            case 2: return min(fewItemBoost.1, max(1.35, fitScale * 0.92))
            case 3: return min(fewItemBoost.2, max(1.1, fitScale * 0.9))
            default: return min(1.05, fitScale)
            }
        }
        return max(0.68, fitScale)
    }

    private static func collapsedChipBaseWidth(_ chip: CollapsedChip) -> CGFloat {
        switch chip {
        case .command: return 130
        case .media: return 136
        case .systemStats: return 132
        case .calendar: return 96
        case .timer: return 56
        case .shelf: return 52
        case .appSwitch: return 72
        case .battery: return 44
        case .agent: return 118
        case .clock: return 72
        }
    }

    /// Fixed content canvas shared by every expanded page.
    static let expandedContentCeiling: CGFloat = 168

    /// Height of the footer navigation controls.
    static let deckChromeHeight: CGFloat = 20


}

private extension NotchMetrics {
    var maxExpandedRenderedWidth: CGFloat {
        designExpandedWidth * scale
    }
}
