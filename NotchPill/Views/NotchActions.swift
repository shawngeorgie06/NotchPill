import Foundation

/// Transport actions the UI invokes, wired to the now-playing provider.
struct NotchActions {
    var togglePlayPause: () -> Void
    var next: () -> Void
    var previous: () -> Void
    var focusApp: (String) -> Void
    /// Foreground an alert's actual host, with safe app-specific fallbacks for
    /// old hooks that did not carry a bundle identifier.
    var focusAlert: (DevReadyAlert) -> Void = { _ in }
    var dismissDevReady: (String) -> Void
    /// Explicit dismissal that also clears `.waiting` peeks, which never time out.
    var dismissPeek: (String) -> Void
    /// Hold a peek open until it is unpinned. Offered only on rows with nowhere
    /// to jump — for those, a tap used to dismiss the very text you clicked on.
    var togglePeekPin: (DevReadyAlert) -> Void = { _ in }
    var beginReply: (DevReadyAlert) -> Void
    var sendReply: (DevReadyAlert, String) -> Void
    /// Open a feedback field that returns a plan for revision through the
    /// waiting PreToolUse hook, rather than typing into a terminal.
    var beginPlanRevision: (DevReadyAlert) -> Void
    var submitPlanRevision: (DevReadyAlert, String) -> Void
    var answer: (DevReadyAlert, AgentAnswer) -> Void
    var openSettings: () -> Void = {}
    var clearRecentActivity: () -> Void = {}
    /// Bring forward the app this agent session is running in.
    var focusAgentSession: (AgentSession) -> Void = { _ in }
    /// Jump to the command's exact recorded TTY when its terminal supports it.
    /// Reports whether the exact target was found on main when lookup ends.
    var focusDevCommand: (DevCommand, @escaping (Bool) -> Void) -> Void = { _, done in done(false) }
    /// Dismiss one completed or active developer activity.
    var dismissDevCommand: (String) -> Void = { _ in }
    /// Open a URL (a CI run) in the default browser.
    var openURL: (String) -> Void = { _ in }
    /// Move a shelf item into a folder.
    var fileShelfItem: (UUID, URL) -> Void = { _, _ in }
    /// Drop a shelf item without filing it.
    var removeShelfItem: (UUID) -> Void = { _ in }
    /// Put the most recently filed item back where it came from.
    var undoShelfFiling: () -> Void = {}
    /// Hold the pill open while a popover owns the pointer. A popover is its
    /// own window sitting *below* the notch, so reaching for it leaves the
    /// hover region, collapses the pill, and takes the popover's anchor view
    /// with it — the menu vanishes before it can be clicked.
    var holdNotchOpen: (Bool) -> Void = { _ in }
    /// Let a field in the pill accept typing: takes key focus without
    /// activating the app, holds the pill open, and suspends the hot-zone
    /// shortcuts so space and the arrows reach the field instead of skipping
    /// tracks and changing the volume.
    var captureKeyboard: (Bool) -> Void = { _ in }
    /// Ends a capture whose card is no longer the one showing.
    var endCardCapture: () -> Void = {}
    /// The overview of all cards opened or closed. It needs Esc while open.
    var showingDeckOverview: (Bool) -> Void = { _ in }

    static let noop = NotchActions(
        togglePlayPause: {}, next: {}, previous: {},
        focusApp: { _ in }, focusAlert: { _ in }, dismissDevReady: { _ in },
        dismissPeek: { _ in },
        beginReply: { _ in }, sendReply: { _, _ in },
        beginPlanRevision: { _ in }, submitPlanRevision: { _, _ in },
        answer: { _, _ in },
        clearRecentActivity: {},
        focusAgentSession: { _ in },
        focusDevCommand: { _, done in done(false) },
        dismissDevCommand: { _ in },
        openURL: { _ in },
        fileShelfItem: { _, _ in },
        removeShelfItem: { _ in },
        undoShelfFiling: {}
    )
}
