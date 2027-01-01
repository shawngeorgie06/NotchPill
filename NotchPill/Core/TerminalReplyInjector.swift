import AppKit

enum ReplyError: Error, Equatable {
    case emptyText, noTarget, targetNotRunning, accessibilityDenied
    /// The target app never became frontmost within the focus window, so the
    /// paste was aborted rather than fired into whatever else was focused.
    case focusTimeout
    /// The agent that asked is gone, or its terminal can't be told for certain.
    /// Nothing was sent.
    case sessionNotFound
    /// macOS won't let NotchPill control the terminal. Nothing was sent.
    case automationDenied
    /// The text went in, but the session stopped being in front before Return.
    case focusLostBeforeReturn
    /// Delivery broke part-way, so the text may or may not have arrived.
    case deliveryFailed
}

/// Delivers a reply to the agent process that asked (`AgentOrigin`). In a terminal
/// that can name its sessions the agent's own one is found first, and a reply with
/// no certain match is refused; other apps get a paste into their front window.
/// Everything that touches the system goes through `Effects`, so the order of steps
/// is unit-tested; the key events themselves are validated manually.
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

    /// Everything on the clipboard: for each item, its data by type.
    typealias ClipboardContents = [[String: Data]]

    /// The system calls a delivery makes, replaceable in tests. Whatever can be
    /// slow is async, so a terminal that doesn't answer never freezes the notch.
    @MainActor
    struct Effects {
        var frontmost: @MainActor () -> String? = {
            NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        }
        var activate: @MainActor (String) -> Void = { AppActivator.activate(bundleId: $0) }
        var clipboard: @MainActor () -> ClipboardContents = {
            (NSPasteboard.general.pasteboardItems ?? []).map { item in
                Dictionary(item.types.compactMap { type in item.data(forType: type).map { (type.rawValue, $0) } },
                           uniquingKeysWith: { first, _ in first })
            }
        }
        /// Goes up with every change to the clipboard, whoever makes it.
        var clipboardVersion: @MainActor () -> Int = { NSPasteboard.general.changeCount }
        var setClipboard: @MainActor (String) -> Void = { text in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
        var restoreClipboard: @MainActor (ClipboardContents) -> Void = { contents in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects(contents.filter { !$0.isEmpty }.map { types in
                let item = NSPasteboardItem()
                for (type, data) in types { item.setData(data, forType: .init(type)) }
                return item
            })
        }
        var pressPaste: @MainActor () -> Void = { postCommandV() }
        var type: @MainActor (String) -> Void = { postCharacters($0) }
        var pressReturn: @MainActor () -> Void = { postReturn() }
        var sleep: @MainActor (TimeInterval) async -> Void = { seconds in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
        var script: TerminalSessionTarget.Script = { await TerminalScriptResult.run($0) }
        /// Runs tmux, with optional stdin; nil when it is missing or fails.
        var tmux: @MainActor ([String], Data?) async -> String? = { arguments, input in
            guard let tmux = TmuxLocator.executable() else { return nil }
            return await tool(tmux, arguments, input: input)
        }
        /// One process, as `AgentOrigin.presence` reads it.
        var process: @MainActor (Int32) async -> String? = { pid in
            await tool("/usr/bin/env", AgentOrigin.processArguments(pid: pid))
        }
        /// The app a process runs under.
        var hostApp: @MainActor (Int32) async -> String? = { pid in
            guard let table = await tool("/bin/ps", ["-eo", "pid=,ppid=,args="]) else { return nil }
            return AgentSessionLocator.bundleId(walkingUpFrom: pid, in: AgentSessionLocator.parse(table))
        }

        private static func tool(_ path: String, _ arguments: [String], input: Data? = nil) async -> String? {
            let result = try? await ProcessRunner.run(executableURL: URL(fileURLWithPath: path),
                                                      arguments: arguments, input: input, timeout: 2)
            return result.map { String(decoding: $0.stdout, as: UTF8.self) }
        }
    }

    /// The delivery in progress. Replies go one at a time: two at once would
    /// fight over the clipboard and the front window.
    @MainActor private static var lastDelivery: Task<Void, Never>?

    /// Sends `text` to the agent an alert came from.
    ///
    /// The synchronous return reports **pre-flight** failures only (`validate`);
    /// `nil` means "accepted". Everything found out later, including that the
    /// agent is gone, comes through `completion`, which fires exactly once for
    /// an accepted reply.
    /// - Parameter returnFocus: hand focus back to whatever was frontmost when
    ///   the reply was sent. The target *has* to take focus to receive the
    ///   paste, so this cannot mean "never leave" — it means "come straight
    ///   back", which is the difference between a reply interrupting your work
    ///   and a reply being sent from it.
    @MainActor
    @discardableResult
    static func send(text: String, bundleId: String?, appendReturn: Bool = true,
                     delivery: Delivery = .paste, returnFocus: Bool = false,
                     origin: AgentOrigin?, isAgentsOwnApp: Bool,
                     completion: @escaping @MainActor (ReplyError?) -> Void) -> ReplyError? {
        let app = (bundleId?.isEmpty == false)
            ? NSRunningApplication.runningApplications(withBundleIdentifier: bundleId!).first
            : nil
        let granted = AccessibilityAuthorization.isGranted
        log("send text=\(text.debugDescription) bundleId=\(bundleId ?? "nil") "
            + "appRunning=\(app != nil) accessibilityGranted=\(granted) appendReturn=\(appendReturn)")
        if let err = validate(text: text, bundleId: bundleId,
                              isRunning: app != nil,
                              accessibilityGranted: granted) {
            log("REJECTED pre-flight: \(err)")
            return err
        }
        let previous = lastDelivery
        lastDelivery = Task { @MainActor in
            await previous?.value
            let error = await deliver(text: text, bundleId: bundleId ?? "", appendReturn: appendReturn,
                                      delivery: delivery, returnFocus: returnFocus, origin: origin,
                                      isAgentsOwnApp: isAgentsOwnApp, effects: Effects())
            log(error.map { "FAILED: \($0)" } ?? "delivered")
            completion(error)
        }
        return nil
    }

    /// Everything after the pre-flight checks. nil when the reply went in.
    @MainActor
    static func deliver(text: String, bundleId: String, appendReturn: Bool, delivery: Delivery,
                        returnFocus: Bool, origin: AgentOrigin?, isAgentsOwnApp: Bool,
                        effects: Effects) async -> ReplyError? {
        let target: TerminalSessionTarget
        switch await TerminalSessionTarget.resolve(bundleId: bundleId, origin: origin,
                                                  isAgentsOwnApp: isAgentsOwnApp, effects: effects) {
        case .failure(let error): return error
        case .success(let found): target = found
        }
        if case .tmux(let socket, let pane) = target {
            return await sendToTmux(text: text, socket: socket, pane: pane, appendReturn: appendReturn,
                                    delivery: delivery, origin: origin, effects: effects)
        }

        // Preferred: writes into the session without moving focus. Only for
        // pasted text, because these commands paste and a prompt that waits
        // for a key press ignores a paste.
        if delivery == .paste, target != .app, let origin {
            switch await TerminalDirectDelivery.send(text: text, to: target, from: origin,
                                                     appendReturn: appendReturn, script: effects.script) {
            case .delivered: return nil
            case .failed(let error): return error
            case .unsupported: break
            }
        }

        // Captured before activation, or it would just be the target.
        // NotchPill itself is an accessory app and never frontmost, so this is
        // the real app the user was looking at.
        let previousApp = returnFocus ? effects.frontmost() : nil

        if let source = target.focusScript {
            switch await effects.script(source) {
            case .value("true"): break
            case .denied: return .automationDenied
            case .value, .failed: return .sessionNotFound
            }
        }
        // `app.activate()` alone reports success without moving focus when the
        // caller is a background accessory app, which is what NotchPill always
        // is. Every reply then hit the abort below and nothing was ever sent.
        effects.activate(bundleId)

        // Condition-based wait: only paste once the target is actually in
        // front, so a slow cross-app switch never drops the paste into whatever
        // happened to be focused. On timeout we *abort* — never blind-fire: a
        // stray ⏎ into a frontmost modal confirms its default button.
        // 125 × 20ms ≈ 2.5s. Generous on purpose: a terminal on another Space
        // routinely costs more than 600ms, and overrunning this discards the send.
        for _ in 0..<125 where effects.frontmost() != bundleId { await effects.sleep(0.02) }
        // Then briefly for the tab itself, which can switch a moment later. The
        // deadline is for a terminal that takes seconds over each answer. It stops
        // new tries only: a slow answer is followed by fresh checks, so it can be used.
        let deadline = Date().addingTimeInterval(3)
        var saved: (contents: ClipboardContents, version: Int)?
        var ready = Readiness.elsewhere
        for attempt in 0..<10 where attempt == 0 || Date() < deadline {
            // Reading the clipboard can be slow, as the app that owns it may have
            // to produce the data, so it comes before the check, not after.
            if delivery == .paste, saved?.version != effects.clipboardVersion() {
                let version = effects.clipboardVersion()
                saved = (effects.clipboard(), version)
            }
            ready = await readiness(of: target, bundleId: bundleId, origin: origin, effects: effects)
            // Something copied meanwhile would be lost by pasting now.
            let copied = saved.map { $0.version != effects.clipboardVersion() } ?? false
            if ready == .ready, copied { ready = .elsewhere }
            guard ready == .elsewhere, effects.frontmost() == bundleId else { break }
            await effects.sleep(0.05)
        }
        switch ready {
        case .ready: break
        case .agentGone: return .sessionNotFound
        case .denied: return .automationDenied
        case .elsewhere:
            log("ABORT: \(bundleId) not ready (front: \(effects.frontmost() ?? "nil"))")
            return .focusTimeout
        }

        // Nothing below may wait between `readiness` and the key press.
        var restore: (contents: ClipboardContents, version: Int)?
        switch delivery {
        case .paste:
            effects.setClipboard(text)
            restore = saved.map { ($0.contents, effects.clipboardVersion()) }
            effects.pressPaste()
            await effects.sleep(pasteToReturn)
        case .keystrokes:
            // Never touches the clipboard — nothing to save or restore.
            effects.type(text)
            await effects.sleep(keystrokeToReturn)
        }

        var failure: ReplyError?
        if appendReturn {
            // Focus can move during that pause, and a Return in another window
            // would press whatever button is waiting there.
            switch await readiness(of: target, bundleId: bundleId, origin: origin, effects: effects) {
            case .ready: effects.pressReturn()
            case .agentGone: failure = .deliveryFailed
            case .elsewhere, .denied: failure = .focusLostBeforeReturn
            }
        }
        await effects.sleep(restoreDelay)
        // Not when something was copied since: that is newer than what we saved.
        if let restore, effects.clipboardVersion() == restore.version {
            effects.restoreClipboard(restore.contents)
        }
        // After the ⏎, never before: taking focus away mid-paste would drop the
        // rest of the reply into the wrong window. And only from the target, so
        // a user who has already moved on is not pulled back.
        if failure == nil, let previousApp, previousApp != bundleId, effects.frontmost() == bundleId {
            log("returning focus to \(previousApp)")
            effects.activate(previousApp)
        }
        return failure
    }

    // MARK: - Checks

    private enum Readiness: Equatable { case ready, agentGone, elsewhere, denied }

    /// Whether a key pressed now would reach the agent.
    ///
    /// Slowest first, so what the later ones find is fresh: asking for the front
    /// tab can take seconds, long enough for the agent to quit. The front app is
    /// last, as it is what decides where a key goes.
    @MainActor
    private static func readiness(of target: TerminalSessionTarget, bundleId: String,
                                  origin: AgentOrigin?, effects: Effects) async -> Readiness {
        var tab = Readiness.ready
        if let front = target.frontSession {
            switch await effects.script(front.script) {
            case .value(front.expected): break
            case .value, .failed: tab = .elsewhere
            case .denied: tab = .denied
            }
        }
        guard await isPresent(origin, effects: effects) else { return .agentGone }
        guard tab == .ready else { return tab }
        return effects.frontmost() == bundleId ? .ready : .elsewhere
    }

    /// True without an origin: `resolve` has already refused where one is needed.
    @MainActor
    private static func isPresent(_ origin: AgentOrigin?, effects: Effects) async -> Bool {
        guard let origin else { return true }
        return origin.presence(in: await effects.process(origin.pid)) != .gone
    }

    // MARK: - tmux

    /// tmux writes to a pane by id, so no window has to be in front.
    @MainActor
    private static func sendToTmux(text: String, socket: String, pane: String, appendReturn: Bool,
                                   delivery: Delivery, origin: AgentOrigin?,
                                   effects: Effects) async -> ReplyError? {
        @MainActor func tmux(_ arguments: [String], input: Data? = nil) async -> String? {
            await effects.tmux(["-S", socket] + arguments, input)
        }
        // While someone scrolls back, tmux takes keys as scroll commands.
        guard let mode = await tmux(["display-message", "-p", "-t", pane, "#{pane_in_mode}"]) else {
            return .sessionNotFound
        }
        if mode.trimmingCharacters(in: .whitespacesAndNewlines) != "0",
           await tmux(["send-keys", "-t", pane, "-X", "cancel"]) == nil {
            return .sessionNotFound
        }
        switch delivery {
        case .keystrokes:
            guard await isPresent(origin, effects: effects) else { return .sessionNotFound }
            // tmux reads a `;` at the end of an argument as the end of the command.
            let safe = text.hasSuffix(";") ? text.dropLast() + "\\;" : text
            guard await tmux(["send-keys", "-t", pane, "-l", "--", safe]) != nil else { return .deliveryFailed }
        case .paste:
            // Over stdin, so the reply never shows in the process list.
            let buffer = "notchpill-reply"
            guard await tmux(["load-buffer", "-b", buffer, "-"], input: Data(text.utf8)) != nil else {
                return .sessionNotFound
            }
            guard await isPresent(origin, effects: effects) else {
                _ = await tmux(["delete-buffer", "-b", buffer])
                return .sessionNotFound
            }
            // `-p` brackets the paste when the program asked for that; `-d`
            // drops the buffer, so the reply isn't left in tmux's history.
            guard await tmux(["paste-buffer", "-p", "-d", "-b", buffer, "-t", pane]) != nil else {
                _ = await tmux(["delete-buffer", "-b", buffer])
                return .deliveryFailed
            }
        }
        guard appendReturn else { return nil }
        await effects.sleep(delivery == .paste ? pasteToReturn : keystrokeToReturn)
        guard await isPresent(origin, effects: effects) else { return .deliveryFailed }
        return await tmux(["send-keys", "-t", pane, "Enter"]) == nil ? .deliveryFailed : nil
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
