import AppKit

/// What an AppleScript told us, with the one failure the user can fix kept
/// apart from the rest.
enum TerminalScriptResult: Equatable {
    case value(String)
    /// macOS Automation permission for this app was refused.
    case denied
    case failed

    /// Long enough to answer the macOS permission question the first time.
    private static let timeout: TimeInterval = 20

    /// Runs in a separate process, so a terminal that is slow to answer never
    /// freezes the notch.
    static func run(_ source: String) async -> TerminalScriptResult {
        do {
            let result = try await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/osascript"),
                arguments: ["-"], input: Data(source.utf8), timeout: timeout)
            var text = String(decoding: result.stdout, as: UTF8.self)
            if text.hasSuffix("\n") { text.removeLast() }
            return .value(text)
        } catch ProcessRunnerError.nonzeroExit(_, _, let stderr) {
            let denied = String(decoding: stderr, as: UTF8.self).contains("(-1743)")
            TerminalReplyInjector.log("AppleScript \(denied ? "denied" : "failed")")
            return denied ? .denied : .failed
        } catch {
            TerminalReplyInjector.log("AppleScript did not finish")
            return .failed
        }
    }
}

extension AgentOrigin {
    /// Start time, state and terminal of one process.
    static func processArguments(pid: Int32) -> [String] {
        ["LC_ALL=C", "TZ=UTC", "/bin/ps", "-o", "lstart=", "-o", "stat=", "-o", "tty=", "-p", String(pid)]
    }

    enum Presence: Equatable {
        /// Exited, replaced by another process, or stopped behind a shell, which
        /// would run the reply as a command.
        case gone
        /// Still there. `tty` is nil for an agent another app runs without one.
        case present(tty: String?)
    }

    /// The same check as `presence`, as an AppleScript handler `agentIsThere()`.
    /// A script asks right before it writes, because everything earlier in it can
    /// wait: for the macOS permission question, or for a busy terminal.
    var presenceHandler: String {
        // `started` and the tty come from a file, and this is a shell command.
        let started = started.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == " " || $0 == ":") }
        let ps = Self.processArguments(pid: pid).joined(separator: " ")
        return """
        on agentIsThere()
            try
                do shell script "set -- $(/usr/bin/env \(ps)); [ $# = 7 ] && [ \\"$1 $2 $3 $4 $5\\" = '\(started)' ] && case $6 in Z*) false;; *+*) true;; *) false;; esac"
                return true
            on error
                return false
            end try
        end agentIsThere

        """
    }

    func presence(in psOutput: String?) -> Presence {
        // `Sun Dec 27 03:36:09 2026 S+ ttys003`
        let words = (psOutput ?? "").split(whereSeparator: \.isWhitespace).map(String.init)
        guard words.count == 7, words[0..<5].joined(separator: " ") == started else { return .gone }
        let (state, tty) = (words[5], words[6])
        if state.hasPrefix("Z") { return .gone }
        guard tty != "??" else { return .present(tty: nil) }
        // `+` marks the foreground job, the one that reads what is typed.
        guard state.contains("+") else { return .gone }
        return .present(tty: tty.hasPrefix("/dev/") ? tty : "/dev/" + tty)
    }
}

/// The exact place a reply belongs to.
///
/// A reply in the wrong tab can run as a shell command or answer another
/// agent's prompt, so anything short of the agent's own terminal is refused.
enum TerminalSessionTarget: Equatable {
    /// An app that can't tell us about its tabs. Only the app is checked, and
    /// where the agent is known also that it is still running.
    case app
    /// A Terminal or iTerm session, named by its tty.
    case tty(bundleId: String, tty: String)
    /// A cmux terminal, named by its id.
    case cmux(terminalId: String)
    /// A tmux pane. tmux delivers to it by id, whatever window shows it.
    case tmux(socket: String, paneId: String)

    typealias Script = @MainActor (String) async -> TerminalScriptResult

    @MainActor
    static func resolve(bundleId: String, origin: AgentOrigin?, isAgentsOwnApp: Bool,
                        effects: TerminalReplyInjector.Effects) async
        -> Result<TerminalSessionTarget, ReplyError> {
        let namesItsTabs = TerminalDirectDelivery.supports(bundleId: bundleId)
        guard let origin else {
            // Any other app may be showing a terminal, and with no agent left in
            // it the shell would run the reply.
            return isAgentsOwnApp ? .success(.app) : .failure(.sessionNotFound)
        }
        guard case .present(let tty) = origin.presence(in: await effects.process(origin.pid)) else {
            return .failure(.sessionNotFound)
        }

        // Checked first: every pane in a tmux window shares one terminal tab,
        // so finding the tab would still leave the pane to chance.
        if let tty, let socket = origin.tmuxSocket, socket.hasPrefix("/"),
           let pane = origin.tmuxPane, isPaneId(pane) {
            guard let paneTTY = await effects.tmux(
                ["-S", socket, "display-message", "-p", "-t", pane, "#{pane_tty}"], nil) else {
                return .failure(.sessionNotFound)
            }
            if paneTTY.trimmingCharacters(in: .whitespacesAndNewlines) == tty {
                return .success(.tmux(socket: socket, paneId: pane))
            }
            // Otherwise the variables were inherited by a terminal opened from tmux.
        }

        guard namesItsTabs else { return .success(.app) }
        guard let tty else { return .failure(.sessionNotFound) }
        guard bundleId == TerminalDirectDelivery.cmuxBundleId else {
            return .success(.tty(bundleId: bundleId, tty: tty))
        }

        // cmux doesn't tell scripts a terminal's tty, so its own id is used, and
        // only when the agent really runs under cmux: another terminal opened
        // from a cmux tab inherits that tab's id.
        guard let surface = origin.cmuxSurface, !surface.isEmpty,
              await effects.hostApp(origin.pid) == bundleId else { return .failure(.sessionNotFound) }
        switch await effects.script(cmuxLocateScript(terminalId: surface)) {
        case .denied: return .failure(.automationDenied)
        case .failed, .value(""): return .failure(.sessionNotFound)
        case .value(let id): return .success(.cmux(terminalId: id))
        }
    }

    private static func isPaneId(_ raw: String) -> Bool {
        raw.hasPrefix("%") && raw.count > 1 && raw.dropFirst().allSatisfy { $0.isASCII && $0.isNumber }
    }

    // MARK: - Focus

    /// Brings this session's tab to the front.
    var focusScript: String? {
        switch self {
        case .tty(let bundleId, let tty):
            return bundleId == TerminalDirectDelivery.terminalBundleId
                ? AgentSessionLocator.terminalFocusScript(tty: tty)
                : AgentSessionLocator.iTermFocusScript(tty: tty)
        case .cmux(let id): return AgentSessionLocator.cmuxFocusScript(paneId: id)
        case .app, .tmux: return nil
        }
    }

    /// Asks the terminal which session would receive a key press right now, with
    /// the answer that means it is this one.
    var frontSession: (script: String, expected: String)? {
        switch self {
        case .tty(TerminalDirectDelivery.terminalBundleId, let tty):
            return ("tell application \"Terminal\" to return tty of selected tab of front window", tty)
        case .tty(_, let tty):
            return ("tell application \"iTerm2\" to return tty of current session of current window", tty)
        case .cmux(let id):
            return ("tell application \"cmux\" to return id of focused terminal of selected tab of front window", id)
        case .app, .tmux: return nil
        }
    }

    /// Returns the terminal's id if it still exists, otherwise "".
    ///
    /// Every split is looked at, not only each tab's focused one.
    static func cmuxLocateScript(terminalId: String) -> String {
        """
        tell application "cmux"
            repeat with cmuxWindow in windows
                repeat with cmuxTab in tabs of cmuxWindow
                    repeat with cmuxTerminal in terminals of cmuxTab
                        if id of cmuxTerminal is "\(TerminalDirectDelivery.escaped(terminalId))" then
                            return id of cmuxTerminal
                        end if
                    end repeat
                end repeat
            end repeat
            return ""
        end tell
        """
    }
}
