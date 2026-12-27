import AppKit

/// What an AppleScript told us, with the one failure the user can fix kept
/// apart from the rest.
enum TerminalScriptResult: Equatable {
    case value(String)
    /// macOS Automation permission for this app was refused.
    case denied
    case failed

    @MainActor
    static func run(_ source: String) -> TerminalScriptResult {
        var error: NSDictionary?
        let result = NSAppleScript(source: source)?.executeAndReturnError(&error)
        if let error {
            let number = error[NSAppleScript.errorNumber] as? Int
            TerminalReplyInjector.log("AppleScript failed: \(number.map(String.init) ?? "?")")
            return number == -1743 ? .denied : .failed
        }
        guard let result else { return .failed }
        switch result.descriptorType {
        case typeTrue, typeFalse, typeBoolean:
            return .value(result.booleanValue ? "true" : "false")
        default:
            return .value(result.stringValue ?? "")
        }
    }
}

/// Where the agent's own process is, as far as the process table can say.
enum AgentTerminalLookup: Equatable {
    /// The one agent of this kind working in the session's directory.
    case found(tty: String)
    /// The only agent of this kind in any terminal, but in another directory.
    /// Probably the session (agents change directory), not certainly.
    case onlyOne(tty: String)
    /// Several could be it, so choosing one would be a guess.
    case ambiguous
    /// This kind of agent is in no terminal: the tab now holds something else.
    case notRunning
    /// NotchPill does not know what this agent's program is called.
    case unknownAgent

    static func find(directory: String?, agent: String?,
                     in table: [AgentSessionLocator.Entry] = AgentSessionLocator.processTable(),
                     workingDirectory: (Int32) -> String? = AgentSessionLocator.cwd(ofPid:),
                     controllingTTY: (Int32) -> String? = AgentSessionLocator.controllingTTY(for:))
        -> AgentTerminalLookup {
        guard let executable = AgentSessionLocator.executableName(for: agent) else {
            return .unknownAgent
        }
        // An agent with no terminal (run by another app) can't be the target,
        // and helpers share their parent's tty, so terminals are what we count.
        let agents = table
            .filter { AgentSessionLocator.isProcess($0.args, named: executable) }
            .compactMap { entry in controllingTTY(entry.pid).map { (pid: entry.pid, tty: $0) } }
        let everywhere = Set(agents.map(\.tty))
        guard !everywhere.isEmpty else { return .notRunning }
        guard let directory, !directory.isEmpty else {
            return everywhere.count == 1 ? .found(tty: everywhere.first!) : .ambiguous
        }
        let here = Set(agents.filter { workingDirectory($0.pid) == directory }.map(\.tty))
        if here.count == 1 { return .found(tty: here.first!) }
        if here.isEmpty, everywhere.count == 1 { return .onlyOne(tty: everywhere.first!) }
        return .ambiguous
    }
}

/// The exact terminal session a reply belongs to.
///
/// A reply in the wrong tab can run as a shell command or answer another
/// agent's prompt, so anything short of one certain match is refused.
enum TerminalSessionTarget: Equatable {
    /// A Terminal or iTerm session, named by its tty.
    case tty(bundleId: String, tty: String)
    /// A cmux terminal, named by its id.
    case cmux(terminalId: String)
    /// A tmux pane. tmux delivers to it by id, whatever window shows it.
    case tmux(paneId: String)

    typealias Script = @MainActor (String) -> TerminalScriptResult
    typealias Tmux = ([String]) -> String?

    /// Runs tmux with the given arguments; nil when it is missing or fails.
    static let liveTmux: Tmux = { arguments in
        guard let tmux = TmuxLocator.executable(),
              let data = ProcessRunner.captureForFocus(tmux, arguments) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    @MainActor
    static func resolve(bundleId: String, paneId: String?, directory: String?,
                        lookup: AgentTerminalLookup,
                        script: Script = TerminalScriptResult.run,
                        tmux: Tmux = liveTmux) -> Result<TerminalSessionTarget, ReplyError> {
        let paneId = (paneId?.isEmpty == false) ? paneId : nil

        // Checked first: every pane in a tmux window shares one terminal tab,
        // so finding the tab would still leave the pane to chance.
        switch lookup {
        case .found(let tty), .onlyOne(let tty) where paneId == nil:
            if let pane = tmuxPane(forTTY: tty, tmux: tmux) { return .success(.tmux(paneId: pane)) }
        default: break
        }

        if bundleId == TerminalDirectDelivery.cmuxBundleId {
            if let paneId {
                // cmux named the pane. If it is gone, so is the session.
                return one(script(cmuxLocateScript(terminalId: paneId))) { .cmux(terminalId: $0) }
            }
            switch lookup {
            case .ambiguous, .notRunning: return .failure(.sessionNotFound)
            case .onlyOne:
                return one(script(cmuxLocateScript(directory: nil))) { .cmux(terminalId: $0) }
            case .found, .unknownAgent:
                return one(script(cmuxLocateScript(directory: directory))) { .cmux(terminalId: $0) }
            }
        }

        switch lookup {
        case .found(let tty):
            return .success(.tty(bundleId: bundleId, tty: tty))
        case .onlyOne(let tty):
            return one(script(soleSessionScript(bundleId: bundleId))) {
                $0 == tty ? .tty(bundleId: bundleId, tty: tty) : nil
            }
        case .unknownAgent:
            return one(script(soleSessionScript(bundleId: bundleId))) { .tty(bundleId: bundleId, tty: $0) }
        case .ambiguous, .notRunning:
            return .failure(.sessionNotFound)
        }
    }

    private static func one(_ result: TerminalScriptResult,
                            _ make: (String) -> TerminalSessionTarget?)
        -> Result<TerminalSessionTarget, ReplyError> {
        switch result {
        case .denied: return .failure(.automationDenied)
        case .failed: return .failure(.sessionNotFound)
        case .value(let address):
            guard !address.isEmpty, let target = make(address) else { return .failure(.sessionNotFound) }
            return .success(target)
        }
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
        case .tmux: return nil
        }
    }

    /// Asks the terminal which session would receive a key press right now.
    var frontSessionScript: String? {
        switch self {
        case .tty(TerminalDirectDelivery.terminalBundleId, _):
            return "tell application \"Terminal\" to return tty of selected tab of front window"
        case .tty:
            return "tell application \"iTerm2\" to return tty of current session of current window"
        case .cmux:
            return "tell application \"cmux\" to return id of focused terminal of selected tab of front window"
        case .tmux: return nil
        }
    }

    @MainActor
    func isInFront(script: Script) -> Bool {
        guard let source = frontSessionScript else { return false }
        switch self {
        case .tty(_, let address), .cmux(let address): return script(source) == .value(address)
        case .tmux: return false
        }
    }

    // MARK: - Finding sessions

    static let tmuxListArguments = ["list-panes", "-a", "-F", "#{pane_tty} #{pane_id}"]

    static func tmuxPane(forTTY tty: String, tmux: Tmux) -> String? {
        for line in (tmux(tmuxListArguments) ?? "").split(separator: "\n") {
            let parts = line.split(separator: " ")
            if parts.count == 2, parts[0] == tty, parts[1].hasPrefix("%") { return String(parts[1]) }
        }
        return nil
    }

    /// Returns the terminal's id if it still exists, otherwise "".
    static func cmuxLocateScript(terminalId: String) -> String {
        cmuxLocateScript(collecting: "id of cmuxTerminal is \"\(TerminalDirectDelivery.escaped(terminalId))\"",
                         orSole: false)
    }

    /// Returns the id of the one terminal in `directory`, or of the only
    /// terminal there is, otherwise "".
    ///
    /// Every split is looked at, not only each tab's focused one: otherwise an
    /// agent in an unfocused split is missed and a shell beside it matches.
    static func cmuxLocateScript(directory: String?) -> String {
        guard let directory, !directory.isEmpty else { return cmuxLocateScript(collecting: "false", orSole: true) }
        return cmuxLocateScript(collecting:
            "working directory of cmuxTerminal is \"\(TerminalDirectDelivery.escaped(directory))\"",
            orSole: true)
    }

    private static func cmuxLocateScript(collecting condition: String, orSole: Bool) -> String {
        """
        tell application "cmux"
            set everyId to {}
            set found to {}
            repeat with cmuxWindow in windows
                repeat with cmuxTab in tabs of cmuxWindow
                    repeat with cmuxTerminal in terminals of cmuxTab
                        set end of everyId to (id of cmuxTerminal)
                        try
                            if \(condition) then set end of found to (id of cmuxTerminal)
                        end try
                    end repeat
                end repeat
            end repeat
            if (count of found) is 1 then return item 1 of found
        \(orSole ? "    if (count of everyId) is 1 then return item 1 of everyId\n" : "")    return ""
        end tell
        """
    }

    /// Returns the tty of the app's only session, otherwise "".
    static func soleSessionScript(bundleId: String) -> String {
        let terminal = bundleId == TerminalDirectDelivery.terminalBundleId
        return """
        tell application "\(terminal ? "Terminal" : "iTerm2")"
            set found to {}
            repeat with aWindow in windows
                repeat with aTab in tabs of aWindow
        \(terminal
            ? "            set end of found to (tty of aTab)"
            : """
                        repeat with aSession in sessions of aTab
                            set end of found to (tty of aSession)
                        end repeat
            """)
                end repeat
            end repeat
            if (count of found) is 1 then return item 1 of found
            return ""
        end tell
        """
    }
}
