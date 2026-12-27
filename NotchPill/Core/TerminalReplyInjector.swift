import AppKit

enum ReplyError: Error, Equatable {
    case emptyText, noTarget, targetNotRunning, accessibilityDenied
    /// The target app never became frontmost within the focus window, so the
    /// paste was aborted rather than fired into whatever else was focused.
    case focusTimeout
    /// No single terminal session could be matched. Nothing was sent.
    case sessionNotFound
    /// macOS won't let NotchPill control the terminal. Nothing was sent.
    case automationDenied
    /// The text went in, but the session stopped being in front before Return.
    case focusLostBeforeReturn
    /// Delivery broke part-way, so the text may or may not have arrived.
    case deliveryFailed
}

/// Delivers a reply to an agent. In a terminal that can name its sessions the
/// exact one is found first, and a reply with no certain match is refused; other
/// apps get a paste into their front window. Everything that touches the system
/// goes through `Effects`, so the order of steps is unit-tested; the key events
/// themselves are validated manually.
enum TerminalReplyInjector {
    /// Traces the whole delivery path (NOTCHPILL_LOG_REPLY=1). Every failure mode
    /// here — a denied TCC grant, a target that isn't running, a focus handoff
    /// that never lands — looks identical from the outside: "the answer just
    /// didn't arrive". Without this you are guessing.
    static let logReply = ProcessInfo.processInfo.environment["NOTCHPILL_LOG_REPLY"] == "1"
    static func log(_ msg: @autoclosure () -> String) {
        guard logReply else { return }
        print("REPLY \(msg())")
    }

    /// Delay after a *paste* before pressing Return. Deliberately generous: a
    /// TUI receives a bracketed paste as one chunk, and a Return arriving inside
    /// that window is treated as a newline *within* the pasted text rather than
    /// "submit" — the reply then sits in the composer, typed but never sent.
    private static let pasteToReturn: TimeInterval = 0.35
    /// Delay after *typed* characters before Return. These are already discrete
    /// key events, so Return only has to land after the last one.
    private static let keystrokeToReturn: TimeInterval = 0.08
    /// Delay after Return before restoring the previous clipboard.
    private static let restoreDelay: TimeInterval = 0.30

    static func canTarget(_ alert: DevReadyAlert) -> Bool {
        !(alert.bundleId ?? "").trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// Pure precondition check. nil = ok to send.
    static func validate(text: String, bundleId: String?,
                         isRunning: Bool, accessibilityGranted: Bool) -> ReplyError? {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .emptyText }
        if (bundleId ?? "").trimmingCharacters(in: .whitespaces).isEmpty { return .noTarget }
        if !accessibilityGranted { return .accessibilityDenied }
        if !isRunning { return .targetNotRunning }
        return nil
    }

    /// How the text reaches the terminal.
    enum Delivery {
        /// Clipboard + ⌘V. Right for free-text replies: the terminal emits it as a
        /// *bracketed paste*, which a TUI routes to its text input.
        case paste
        /// Synthetic key events, one per character. Required for answering a TUI
        /// prompt: Claude Code's permission prompt selects on **keypress**, and a
        /// bracketed paste is not a keypress — verified end-to-end, where a pasted
        /// `y` landed in the composer and submitted as a chat message while the
        /// prompt sat untouched.
        case keystrokes
    }

    /// The system calls a delivery makes, replaceable in tests.
    struct Effects {
        var frontmost: @MainActor () -> String? = {
            NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        }
        var activate: @MainActor (String) -> Void = { AppActivator.activate(bundleId: $0) }
        var clipboard: @MainActor () -> String? = { NSPasteboard.general.string(forType: .string) }
        var setClipboard: @MainActor (String?) -> Void = { text in
            NSPasteboard.general.clearContents()
            if let text { NSPasteboard.general.setString(text, forType: .string) }
        }
        var pressPaste: @MainActor () -> Void = { postCommandV() }
        var type: @MainActor (String) -> Void = { postCharacters($0) }
        var pressReturn: @MainActor () -> Void = { postReturn() }
        var after: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, body in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated(body) }
        }
        var script: TerminalSessionTarget.Script = TerminalScriptResult.run
        var tmux: TerminalSessionTarget.Tmux = TerminalSessionTarget.liveTmux
        var lookup: @MainActor (_ directory: String?, _ agent: String?) -> AgentTerminalLookup = {
            AgentTerminalLookup.find(directory: $0, agent: $1)
        }
    }

    /// Sends `text` to the session an alert came from.
    ///
    /// The synchronous return reports **pre-flight** failures only (`validate`,
    /// or no certain session)
    /// — Phase 1's `performReply` and Phase 2's `performAnswer` both rely on
    /// `nil` meaning "accepted". Failures that can only be discovered later (the
    /// target never taking focus) are reported through `completion`, which fires
    /// at most once and only for the async outcome.
    /// - Parameter returnFocus: hand focus back to whatever was frontmost when
    ///   the reply was sent. The target *has* to take focus to receive the
    ///   paste, so this cannot mean "never leave" — it means "come straight
    ///   back", which is the difference between a reply interrupting your work
    ///   and a reply being sent from it.
    @MainActor
    @discardableResult
    static func send(text: String, bundleId: String?, appendReturn: Bool = true,
                     delivery: Delivery = .paste, returnFocus: Bool = false,
                     directory: String? = nil, agent: String? = nil,
                     paneId: String? = nil,
                     completion: ((ReplyError?) -> Void)? = nil) -> ReplyError? {
        let app = (bundleId?.isEmpty == false)
            ? NSRunningApplication.runningApplications(withBundleIdentifier: bundleId!).first
            : nil
        let granted = AccessibilityAuthorization.isGranted
        log("send text=\(text.debugDescription) bundleId=\(bundleId ?? "nil") "
            + "appRunning=\(app != nil) accessibilityGranted=\(granted) appendReturn=\(appendReturn)")
        log("frontmost at entry=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil")")
        if let err = validate(text: text, bundleId: bundleId,
                              isRunning: app != nil,
                              accessibilityGranted: granted) {
            log("REJECTED pre-flight: \(err)")
            return err
        }
        return deliver(text: text, bundleId: bundleId ?? "", appendReturn: appendReturn,
                       delivery: delivery, returnFocus: returnFocus, directory: directory,
                       agent: agent, paneId: paneId, completion: completion)
    }

    /// Everything after the pre-flight checks.
    @MainActor
    static func deliver(text: String, bundleId: String, appendReturn: Bool, delivery: Delivery,
                        returnFocus: Bool, directory: String?, agent: String?, paneId: String?,
                        effects: Effects = Effects(),
                        completion: ((ReplyError?) -> Void)?) -> ReplyError? {
        // nil for an app that can't tell us about its tabs. There the checks
        // below cover the app only, as SECURITY.md says.
        var session: TerminalSessionTarget?
        if TerminalDirectDelivery.supports(bundleId: bundleId) {
            switch TerminalSessionTarget.resolve(bundleId: bundleId, paneId: paneId,
                                                 directory: directory,
                                                 lookup: effects.lookup(directory, agent),
                                                 script: effects.script, tmux: effects.tmux) {
            case .failure(let error):
                log("REJECTED: no certain session (\(error))")
                return error
            case .success(.tmux(let pane)):
                return sendToTmux(text: text, pane: pane, appendReturn: appendReturn,
                                  delivery: delivery, effects: effects, completion: completion)
            case .success(let found):
                session = found
            }
        }

        if let session {
            // Preferred: writes into the session without moving focus. Only for
            // pasted text, because these commands paste and a prompt that waits
            // for a key press ignores a paste.
            if delivery == .paste {
                switch TerminalDirectDelivery.send(text: text, to: session,
                                                   appendReturn: appendReturn, script: effects.script) {
                case .delivered:
                    log("delivered without taking focus")
                    completion?(nil)
                    return nil
                case .failed(let error):
                    log("direct delivery failed: \(error)")
                    return error
                case .unsupported:
                    break
                }
            }
        }

        // Captured before activation, or it would just be the target.
        // NotchPill itself is an accessory app and never frontmost, so this is
        // the real app the user was looking at.
        let previousApp = returnFocus ? effects.frontmost() : nil

        if let source = session?.focusScript {
            switch effects.script(source) {
            case .value("true"): break
            case .denied: return .automationDenied
            case .value, .failed: return .sessionNotFound
            }
        }
        // `app.activate()` alone reports success without moving focus when the
        // caller is a background accessory app, which is what NotchPill always
        // is. Every reply then hit the abort below and nothing was ever sent.
        effects.activate(bundleId)

        /// Whether a key pressed now would reach the right place.
        let targetIsInFront: @MainActor () -> Bool = {
            effects.frontmost() == bundleId
                && (session?.isInFront(script: effects.script) ?? true)
        }

        // Condition-based wait: only paste once the target is actually in
        // front, so a slow cross-app switch never drops the paste into whatever
        // happened to be focused. On timeout we *abort* — never blind-fire: a
        // stray ⏎ into a frontmost modal confirms its default button.
        // 125 × 20ms ≈ 2.5s. Generous on purpose: exceeding this now *discards*
        // the send rather than firing it blind, and the case this feature exists
        // for — the terminal is on another Space — routinely costs more than the
        // 600ms that was fine back when overrunning it was harmless.
        poll(attemptsLeft: 125, every: 0.02, effects: effects,
             until: { effects.frontmost() == bundleId }) { appInFront in
            // Then briefly for the tab itself, which can switch a moment later.
            poll(attemptsLeft: appInFront ? 10 : 0, every: 0.05, effects: effects,
                 until: targetIsInFront) { ready in
                guard ready else {
                    log("ABORT: \(bundleId) never came to the front "
                        + "(still \(effects.frontmost() ?? "nil"))")
                    completion?(.focusTimeout)
                    return
                }
                // Keystroke delivery never touches the clipboard — nothing to
                // save or restore.
                let saved = delivery == .paste ? effects.clipboard() : nil
                let settle: TimeInterval
                switch delivery {
                case .paste:
                    log("focused \(bundleId) — posting ⌘V")
                    effects.setClipboard(text)
                    effects.pressPaste()
                    settle = pasteToReturn
                case .keystrokes:
                    log("focused \(bundleId) — typing \(text.debugDescription) as key events")
                    effects.type(text)
                    settle = keystrokeToReturn
                }
                effects.after(settle) {
                    // Focus can move during that pause, and a Return in another
                    // window would press whatever button is waiting there.
                    let lost = appendReturn && !targetIsInFront()
                    if lost {
                        log("ABORT before ⏎: \(bundleId) is no longer in front")
                    } else if appendReturn {
                        log("posting ⏎")
                        effects.pressReturn()
                    }
                    effects.after(restoreDelay) {
                        if delivery == .paste { effects.setClipboard(saved) }
                        // After the ⏎, never before: taking focus away mid-paste
                        // would drop the rest of the reply into the wrong window.
                        // Not when focus was lost: the user has moved on.
                        if !lost, let previousApp, previousApp != bundleId {
                            log("returning focus to \(previousApp)")
                            effects.activate(previousApp)
                        }
                        completion?(lost ? .focusLostBeforeReturn : nil)
                    }
                }
            }
        }
        return nil
    }

    // MARK: - tmux

    /// tmux writes to a pane by id, so no window has to be in front.
    @MainActor
    private static func sendToTmux(text: String, pane: String, appendReturn: Bool,
                                   delivery: Delivery, effects: Effects,
                                   completion: ((ReplyError?) -> Void)?) -> ReplyError? {
        // While someone scrolls back, tmux takes keys as scroll commands.
        if effects.tmux(["display-message", "-p", "-t", pane, "#{pane_in_mode}"])?
            .trimmingCharacters(in: .whitespacesAndNewlines) != "0" {
            guard effects.tmux(["send-keys", "-t", pane, "-X", "cancel"]) != nil else {
                return .sessionNotFound
            }
        }
        for arguments in tmuxArguments(text: text, pane: pane, delivery: delivery) {
            guard effects.tmux(arguments) != nil else { return .deliveryFailed }
        }
        guard appendReturn else { completion?(nil); return nil }
        effects.after(delivery == .paste ? pasteToReturn : keystrokeToReturn) {
            let sent = effects.tmux(["send-keys", "-t", pane, "Enter"]) != nil
            completion?(sent ? nil : .deliveryFailed)
        }
        return nil
    }

    static func tmuxArguments(text: String, pane: String, delivery: Delivery) -> [[String]] {
        // tmux reads a `;` at the end of an argument as the end of the command.
        let safe = text.hasSuffix(";") ? text.dropLast() + "\\;" : text
        switch delivery {
        case .keystrokes:
            return [["send-keys", "-t", pane, "-l", "--", safe]]
        case .paste:
            // `-p` brackets the paste when the program asked for that; `-d`
            // drops the buffer, so the reply isn't left in tmux's history.
            return [["set-buffer", "-b", "notchpill-reply", "--", safe],
                    ["paste-buffer", "-p", "-d", "-b", "notchpill-reply", "-t", pane]]
        }
    }

    /// Checks `condition` until it holds or `attemptsLeft` runs out, and passes
    /// on which it was — it never assumes focus it didn't observe.
    @MainActor
    private static func poll(attemptsLeft: Int, every interval: TimeInterval, effects: Effects,
                             until condition: @escaping @MainActor () -> Bool,
                             then body: @escaping @MainActor (Bool) -> Void) {
        if condition() { body(true); return }
        if attemptsLeft <= 0 { body(false); return }
        effects.after(interval) {
            poll(attemptsLeft: attemptsLeft - 1, every: interval, effects: effects,
                 until: condition, then: body)
        }
    }

    // MARK: - CGEvent posting (virtual keycodes: v = 9, return = 36)

    @MainActor private static func postCommandV() {
        postKey(9, flags: .maskCommand)
    }

    /// Types `text` as individual key events. Uses `keyboardSetUnicodeString`
    /// rather than a character→virtual-keycode table so it doesn't depend on the
    /// user's keyboard layout — the terminal writes these straight through to the
    /// pty as ordinary input, with none of the bracketed-paste framing that makes
    /// a TUI treat the payload as text instead of a keypress.
    @MainActor private static func postCharacters(_ text: String) {
        let src = CGEventSource(stateID: .combinedSessionState)
        for char in text.unicodeScalars {
            var utf16 = Array(String(char).utf16)
            guard let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false)
            else { log("CGEvent creation FAILED for \(char.debugDescription)"); continue }
            down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
            up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
    }
    @MainActor private static func postReturn() {
        postKey(36, flags: [])
    }
    @MainActor private static func postKey(_ keyCode: CGKeyCode, flags: CGEventFlags) {
        let src = CGEventSource(stateID: .combinedSessionState)
        guard let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false)
        else { log("CGEvent creation FAILED for keyCode \(keyCode)"); return }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }
}
