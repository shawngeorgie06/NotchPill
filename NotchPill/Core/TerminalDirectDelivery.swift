import AppKit

/// Delivers a reply into a terminal **without taking focus**.
///
/// The normal path pastes into the frontmost window, which means the terminal
/// has to become frontmost — you see it flash forward and back, and for a
/// second you are somewhere you did not ask to be. Some terminals expose
/// scripting that writes straight into a specific panel, and where that exists
/// there is no reason to touch focus at all.
///
/// cmux is the first: `input text … to <terminal>` pastes into a named panel
/// and `perform action "text:\r"` submits it, both while another app stays
/// frontmost — verified end to end, with the reply arriving while FaceTime held
/// focus throughout.
///
/// The session is worked out first, by `TerminalSessionTarget`. Text this path
/// cannot carry is left to the focus path, which uses the same session.
enum TerminalDirectDelivery {
    /// Terminals that can be written to without being focused.
    ///
    /// Terminal and iTerm both expose a write-to-a-specific-session command,
    /// so they get the same treatment as cmux — which matters because most
    /// people are not on cmux, and everyone else was still watching their
    /// screen flick away and back on every reply.
    static let supportedBundleIds: Set<String> = [
        "com.cmuxterm.app", "com.apple.Terminal", "com.googlecode.iterm2",
    ]

    static let cmuxBundleId = "com.cmuxterm.app"
    static let terminalBundleId = "com.apple.Terminal"

    static func supports(bundleId: String?) -> Bool {
        guard let bundleId else { return false }
        return supportedBundleIds.contains(bundleId)
    }

    /// True when `text` can be carried inside an AppleScript string literal.
    ///
    /// A raw newline cannot: AppleScript has no line continuation inside
    /// quotes, so a multi-line reply would be a syntax error rather than a
    /// wrong result. Those fall back to the paste path, which handles them
    /// fine.
    static func canRepresent(_ text: String) -> Bool {
        !text.isEmpty && !text.contains(where: \.isNewline)
    }

    static func escaped(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    // The three scripts below need `AgentOrigin.presenceHandler` in front of them;
    // `send` adds it.

    /// Writes to the cmux terminal with this id, and submits it when asked.
    static func cmuxScript(text: String, terminalId: String, appendReturn: Bool) -> String? {
        guard canRepresent(text), !terminalId.isEmpty else { return nil }
        let submit = appendReturn
            ? "\n                    perform action \"text:\\\\r\" on target" : ""
        return """
        tell application "cmux"
            repeat with cmuxWindow in windows
                repeat with cmuxTab in tabs of cmuxWindow
                    repeat with target in terminals of cmuxTab
                        if id of target is "\(escaped(terminalId))" then
                            if not my agentIsThere() then return "gone"
                            input text "\(escaped(text))" to target\(submit)
                            return true
                        end if
                    end repeat
                end repeat
            end repeat
            return false
        end tell
        """
    }

    /// Terminal.app addresses a tab by its tty and `do script … in` writes to
    /// it without focusing anything.
    ///
    /// `do script` with no target opens a *new window*, so the tab clause is
    /// not optional here — it is the difference between answering an agent and
    /// spawning a window with your reply typed into a fresh shell.
    static func terminalScript(text: String, tty: String, appendReturn: Bool) -> String? {
        guard canRepresent(text), !tty.isEmpty else { return nil }
        // Terminal submits what `do script` sends; there is no way to type
        // without a return, so a reply that must not submit cannot use it.
        guard appendReturn else { return nil }
        return """
        tell application "Terminal"
            repeat with aWindow in windows
                repeat with aTab in tabs of aWindow
                    if tty of aTab is "\(escaped(tty))" then
                        if not my agentIsThere() then return "gone"
                        do script "\(escaped(text))" in aTab
                        return true
                    end if
                end repeat
            end repeat
            return false
        end tell
        """
    }

    /// iTerm2's `write text` goes to one session, chosen by tty, and does not
    /// bring the window forward.
    static func iTermScript(text: String, tty: String, appendReturn: Bool) -> String? {
        guard canRepresent(text), !tty.isEmpty else { return nil }
        // `write text` always ends with a newline; `write text … newline no`
        // is the form that does not.
        let newline = appendReturn ? "" : " newline no"
        return """
        tell application "iTerm2"
            repeat with aWindow in windows
                repeat with aTab in tabs of aWindow
                    repeat with aSession in sessions of aTab
                        if tty of aSession is "\(escaped(tty))" then
                            if not my agentIsThere() then return "gone"
                            tell aSession to write text "\(escaped(text))"\(newline)
                            return true
                        end if
                    end repeat
                end repeat
            end repeat
            return false
        end tell
        """
    }

    enum Outcome: Equatable {
        case delivered
        /// This text or terminal can't be served this way. Nothing was sent.
        case unsupported
        /// `deliveryFailed` when the script broke part-way: some of the text
        /// may have arrived, so sending it again another way could double it.
        case failed(ReplyError)
    }

    @MainActor
    static func send(text: String, to target: TerminalSessionTarget, from origin: AgentOrigin, appendReturn: Bool,
                     script: TerminalSessionTarget.Script) async -> Outcome {
        let source: String?
        switch target {
        case .cmux(let id):
            source = cmuxScript(text: text, terminalId: id, appendReturn: appendReturn)
        case .tty(terminalBundleId, let tty):
            source = terminalScript(text: text, tty: tty, appendReturn: appendReturn)
        case .tty(_, let tty):
            source = iTermScript(text: text, tty: tty, appendReturn: appendReturn)
        case .app, .tmux:
            source = nil
        }
        guard let source else { return .unsupported }
        switch await script(origin.presenceHandler + source) {
        case .value("true"): return .delivered
        case .value: return .failed(.sessionNotFound)
        case .denied: return .failed(.automationDenied)
        case .failed: return .failed(.deliveryFailed)
        }
    }
}
