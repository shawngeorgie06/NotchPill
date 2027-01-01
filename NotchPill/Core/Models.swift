import AppKit

/// Now-playing snapshot. Equatable ignores artwork bitmap identity so that
/// unrelated artwork object churn does not register as a state change.
struct NowPlaying {
    var title: String
    var artist: String
    var isPlaying: Bool
    var artwork: NSImage?
    var elapsed: TimeInterval?
    var duration: TimeInterval?
    var playbackRate: Double = 1
    var timestamp: Date?

    var isEmpty: Bool { title.isEmpty && artist.isEmpty }

    /// What makes this a *different song*, as opposed to the same song in a
    /// different playback state.
    ///
    /// Pausing changes `NowPlaying`, so anything animating on the whole value
    /// treats a pause exactly like a track change. It is the same reason the
    /// pill used to slide sideways when you hit pause: the deck animated a
    /// reflow that only a new track should ever cause.
    var trackKey: String { title + "\u{1}" + artist }

    var hasProgress: Bool {
        guard let duration, duration > 0, elapsed != nil else { return false }
        return true
    }

    /// Interpolates playback position between stream updates while playing.
    func interpolatedElapsed(at date: Date = Date()) -> TimeInterval? {
        guard let elapsed else { return nil }
        guard isPlaying, let timestamp, playbackRate > 0 else { return elapsed }
        let projected = elapsed + date.timeIntervalSince(timestamp) * playbackRate
        if let duration { return min(max(0, projected), duration) }
        return max(0, projected)
    }
}

extension NowPlaying: Equatable {
    static func == (lhs: NowPlaying, rhs: NowPlaying) -> Bool {
        guard lhs.title == rhs.title, lhs.artist == rhs.artist,
              lhs.isPlaying == rhs.isPlaying else { return false }
        // Position has to count, or a seek never reaches the view: the track,
        // artist and play state are all unchanged, so the update is dropped as
        // a duplicate and the bar keeps interpolating from the old anchor —
        // drifting further from the truth the longer you listen.
        //
        // Compared against where the older reading *would* be by now rather
        // than for exact equality, so a player that reports a continuously
        // advancing position does not republish on every poll for a bar that
        // is already moving on its own.
        //
        // Ordered by timestamp, not by argument position. Projecting whichever
        // value happened to be on the left made this asymmetric — measured at
        // the duration cap, where interpolation clamps in one direction only:
        // `a == b` was true while `b == a` was false. Equatable requires
        // symmetry, and both `removeDuplicates` and SwiftUI's diffing assume
        // it, so an asymmetric answer is a bug wherever it is believed.
        if lhs.timestamp == rhs.timestamp { return true }
        let leftIsOlder = (lhs.timestamp ?? .distantPast) <= (rhs.timestamp ?? .distantPast)
        let older = leftIsOlder ? lhs : rhs
        let newer = leftIsOlder ? rhs : lhs
        let projected = older.interpolatedElapsed(at: newer.timestamp ?? Date()) ?? 0
        return abs(projected - (newer.elapsed ?? 0)) < 1.5
    }
}

struct CalendarEvent: Equatable {
    var title: String
    var start: Date
    var location: String?
    var isAllDay: Bool
}

/// A transient "task finished" ping from a terminal, IDE, or automation hook.
/// The process an alert came from, as its hook saw it. A reply goes to this
/// process or nowhere: a tab outlives its agent, so the tab alone proves nothing.
struct AgentOrigin: Equatable, Codable, Sendable {
    var pid: Int32
    /// `ps -o lstart=` in UTC. Process ids are reused; an id and its start
    /// time together are not.
    var started: String
    var tmuxSocket: String?
    var tmuxPane: String?
    var cmuxSurface: String?
}

struct DevReadyAlert: Equatable, Codable, Identifiable {
    var id: String
    var title: String
    var subtitle: String?
    /// Host app or tool, e.g. Cursor, Terminal, Claude Code.
    var source: String?
    /// Specific agent identity, e.g. Composer, claude-opus-4, Worker 2.
    var agent: String?
    var bundleId: String?
    var kind: AlertKind = .finished
    var message: String?
    /// When the signal was written, as Unix epoch seconds. Optional: signals from
    /// older hook scripts have none, and a missing value means "unknown age",
    /// never "stale".
    var createdAt: TimeInterval?
    /// The agent's own session identifier (Claude Code's `session_id`), when the
    /// hook passes one. This is the only field that distinguishes two agent
    /// sessions running in the *same project* from the *same terminal app*.
    var sessionId: String?
    /// Producer turn or request identity, shared with a transcript when available.
    var eventId: String?
    /// An agent run within the session. The session id still locates its host.
    var subagentId: String?
    /// Tool identity used to verify T3 Codex MCP approvals.
    var toolName: String?
    var turnId: String?
    /// How this agent wants to be answered, e.g. `Yes:y|No:n|1|2|3`. See
    /// `AgentAnswer.parse`. Absent means Claude Code's set — what every hook
    /// written before this sent implicitly.
    var answerSpec: String?
    /// How an answer should reach the agent: `keystrokes` (default), `paste`, or
    /// `none` for an agent that cannot be answered from the notch at all.
    var deliverySpec: String?
    /// Identifies a blocked `PreToolUse` hook waiting on a verdict. Present only
    /// on an approval request; it names the file the hook is watching, so
    /// without it there is nowhere to send an answer.
    var requestId: String?
    /// The raw `PreToolUse` payload, so the peek can show the change itself
    /// rather than the sentence "Claude needs your permission to use Edit".
    var permissionPayload: String?
    /// What the agent last said, for the reply composer to show above the
    /// field. Set for finished peeks, where there is no question but there is
    /// still something you are replying *to*.
    var agentMessage: String?
    /// Where a reply has to go. nil from a hook that doesn't record it.
    var origin: AgentOrigin?
    /// How many completions this row stands for.
    ///
    /// A session and each of its subagents send their own `finished` signal, so
    /// one round of work in one repo across a few terminals arrives as a dozen
    /// peeks for two or three things the user actually did. Completions for the
    /// same project fold into one row and count up instead.
    ///
    /// Optional rather than defaulted: Swift's synthesized `Codable` ignores
    /// default values, so a stored history written before this field existed
    /// would fail to decode. Read it through `completionCount`.
    var groupedCount: Int?
    /// The first event that placed a folded row stays its stack sort key.
    /// The completion date can advance without moving a row across its neighbors.
    var stackDate: TimeInterval?

    /// How many lines the title may wrap to, when one is not enough.
    ///
    /// Peek titles are a single line because an agent's is a short label —
    /// "Tests passed", "Permission needed". A dictated caption is a *sentence*,
    /// as long as the user cared to speak, and one line truncated it to a
    /// fragment ending in an ellipsis: the thing you turned the feature on to
    /// read is exactly the part that got cut.
    ///
    /// This is the single number the row's `lineLimit` and the layout's height
    /// budget both read. Deliberately stored rather than recomputed on each
    /// side — `waitingRowExtra` documents what happens when a budget mirrors a
    /// view instead of sharing with it: the peek reserved space for buttons it
    /// never drew. Under-budgeting is worse than cosmetic here, because a
    /// single-alert peek pins its list to the window height and anything past
    /// it draws outside the NSWindow, clipped and not hit-testable.
    ///
    /// Optional so signals written by older hooks — which carry no such key —
    /// still decode, and nil means the one-line behaviour everything else has.
    var titleLines: Int?

    /// A missing timestamp comes from an older hook. Treat it as arriving now:
    /// it must remain visible rather than sorting beneath every dated session.
    var date: Date { Date(timeIntervalSince1970: createdAt ?? Date().timeIntervalSince1970) }

    static let notificationName = Notification.Name("com.shawngeorgie06.NotchPill.devReady")

    /// The agent's question, when this alert is one. Single source of truth for
    /// "is there a question to show" — the peek row, the composer, and both
    /// height budgets read it, so they can't disagree about whether the space is
    /// reserved and whether anything fills it.
    var isT3MCPApproval: Bool {
        kind == .waiting && knownAgent == .codex && bundleId == T3ThreadMetadata.hostBundleID
            && (toolName ?? message)?.hasPrefix("mcp__") == true
    }

    var questionText: String? {
        guard kind == .waiting, let message, !message.isEmpty else { return nil }
        // The question is quoted from the agent, and for a permission request
        // it is the command it wants to run — which is exactly where a token
        // ends up on a command line. The peek floats above every window.
        return SecretRedactor.redact(message)
    }

    /// What to show above the reply field: the question when there is one,
    /// otherwise whatever the agent last said.
    ///
    /// Replying with nothing on screen means answering a question you cannot
    /// see — and a finished peek's subtitle is "finished · branch", which says
    /// an agent stopped but not what it said. Every agent gets this, not just
    /// the ones that send a `waiting` signal.
    var replyContextText: String? {
        if let questionText { return questionText }
        guard let agentMessage, !agentMessage.isEmpty else { return nil }
        return SecretRedactor.redact(agentMessage)
    }

    /// Structured question and option choices when this alert is waiting.
    var parsedQuestion: ParsedQuestion? {
        QuestionParser.parse(alert: self)
    }

    /// The change or command this alert is asking permission for, ready to draw.
    ///
    /// Nil unless the alert came from the `PreToolUse` hook *and* names a live
    /// request — a payload with no `requestId` has nowhere to send a verdict,
    /// and offering Allow/Deny that go nowhere is worse than not offering them.
    var permissionRequest: PermissionRequest? {
        guard kind == .waiting, requestId != nil,
              let permissionPayload,
              let request = PermissionRequest.parse(payload: Data(permissionPayload.utf8))
        else { return nil }
        return request.redacted
    }

    /// Title and subtitle as they should appear on screen. Both are carried
    /// through from hook payloads, so neither is ours to trust.
    var displayTitle: String {
        if AgentSession.isTransportLabel(title) {
            return fallbackTaskTitle
        }
        return SecretRedactor.redact(title)
    }

    private var fallbackTaskTitle: String {
        switch knownAgent {
        case .codex: return "Codex"
        case .claudeCode: return "Claude Code"
        case .cursor: return "Cursor"
        case .openCode: return "OpenCode"
        case nil: return agentLabel.map(SecretRedactor.redact) ?? "Agent"
        }
    }

    func named(using metadata: T3ThreadMetadata?) -> DevReadyAlert {
        var alert = self
        if isT3MCPApproval, let message, message == toolName || message.hasPrefix("mcp__") {
            alert.message = "Review the tool request in T3 Code"
        }
        guard let metadata else {
            if !FollowUpReminder.isReminder(id: alert.id), AgentSession.isTransportLabel(alert.title) {
                alert.title = alert.fallbackTaskTitle
            }
            return alert
        }
        if metadata.isSubagent, alert.subagentId == nil {
            alert.subagentId = alert.sessionId
        }
        if FollowUpReminder.isReminder(id: alert.id) {
            // Keep the reminder headline ("Still waiting on you" / "You have not looked at this"),
            // while ensuring the task context is visible in the subtitle if not already there.
            if AgentSession.isHumanTitle(metadata.title),
               let task = AgentSession.summarize(metadata.title, limit: 140) {
                let existing = alert.subtitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if existing.isEmpty {
                    alert.subtitle = task
                } else if !existing.hasPrefix(task) {
                    alert.subtitle = "\(task) · \(existing)"
                }
            }
            return alert
        }
        if AgentSession.isHumanTitle(metadata.title),
           let task = AgentSession.summarize(metadata.title, limit: 140) {
            alert.title = task
        } else if AgentSession.isTransportLabel(alert.title) {
            alert.title = alert.fallbackTaskTitle
        }
        return alert
    }

    /// Redaction first, always: the count is folded into the *redacted* text,
    /// so a grouped row can never become the one path that prints a secret a
    /// single row would have hidden.
    var displaySubtitle: String? {
        let redacted = subtitle.map(SecretRedactor.redact)
        guard completionCount > 1 else { return redacted }
        // Keep whatever trailing context the hook supplied — the branch in
        // "finished · main" — because that is the part that says *where*.
        let suffix = redacted.flatMap { text -> String? in
            guard let range = text.range(of: " · ") else { return nil }
            return String(text[range.upperBound...])
        }
        let head = "\(completionCount) finished"
        guard let suffix, !suffix.isEmpty else { return head }
        return "\(head) · \(suffix)"
    }

    /// Whether two alerts came from the same agent session.
    ///
    /// `sessionId` wins whenever both alerts carry one — it is the only key that
    /// can tell apart two agent sessions in the *same project* and the *same*
    /// terminal app, which is the ordinary case when you run several Claude Code
    /// windows on one repo. Without it, one session's question replaces the
    /// other's and either session finishing retires both.
    ///
    /// The `bundleId` + `title` (project) fallback covers signals that carry no
    /// session id: an older hook script, or anything else invoking
    /// `notify-notchpill.sh` directly. Those keep the previous behaviour rather
    /// than being treated as distinct sessions — a waiting peek that nothing can
    /// ever supersede would sit there offering to answer a question that is long
    /// gone.
    func isSameSession(as other: DevReadyAlert) -> Bool {
        if hasUnknownSubagent || other.hasUnknownSubagent { return false }
        if let mine = sessionId, !mine.isEmpty,
           let theirs = other.sessionId, !theirs.isEmpty {
            if let agent = knownAgent, let otherAgent = other.knownAgent, agent != otherAgent {
                let cursorHost = "com.todesktop.230313mzl4w4u92"
                guard bundleId == cursorHost, other.bundleId == cursorHost,
                      agent == .cursor || otherAgent == .cursor else { return false }
            }
            return mine == theirs && subagentId == other.subagentId
        }
        return subagentId == other.subagentId && bundleId == other.bundleId && title == other.title
    }

    init(
        id: String = UUID().uuidString,
        title: String,
        subtitle: String? = nil,
        source: String? = nil,
        agent: String? = nil,
        bundleId: String? = nil,
        kind: AlertKind = .finished,
        message: String? = nil,
        createdAt: TimeInterval? = nil,
        sessionId: String? = nil,
        answerSpec: String? = nil,
        deliverySpec: String? = nil,
        requestId: String? = nil,
        permissionPayload: String? = nil,
        agentMessage: String? = nil,
        titleLines: Int? = nil,
        eventId: String? = nil,
        subagentId: String? = nil,
        toolName: String? = nil,
        turnId: String? = nil,
        origin: AgentOrigin? = nil
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.source = source
        self.agent = agent
        self.bundleId = bundleId
        self.kind = kind
        self.message = message
        self.agentMessage = agentMessage
        self.createdAt = createdAt
        self.sessionId = Self.normalized(sessionId)
        self.answerSpec = Self.normalized(answerSpec)
        self.deliverySpec = Self.normalized(deliverySpec)
        self.requestId = Self.normalized(requestId)
        self.permissionPayload = Self.normalized(permissionPayload)
        self.titleLines = titleLines
        self.eventId = Self.normalized(eventId)
        self.subagentId = Self.normalized(subagentId)
        self.toolName = Self.normalized(toolName)
        self.turnId = Self.normalized(turnId)
        self.origin = origin
    }

    enum CodingKeys: String, CodingKey {
        case id, title, subtitle, source, agent, bundleId, kind, message, createdAt, sessionId
        case answerSpec = "answers", deliverySpec = "delivery"
        case requestId, permissionPayload = "permission"
        case groupedCount, eventId, subagentId, toolName, turnId, origin
    }

    /// Blank/whitespace-only ids are the same as absent — the shell writers omit
    /// the key entirely, but a caller passing "" must not read as a session.
    private static func normalized(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        title = try c.decode(String.self, forKey: .title)
        subtitle = try? c.decode(String.self, forKey: .subtitle)
        source = try? c.decode(String.self, forKey: .source)
        agent = try? c.decode(String.self, forKey: .agent)
        bundleId = try? c.decode(String.self, forKey: .bundleId)
        kind = (try? c.decode(AlertKind.self, forKey: .kind)) ?? .finished
        message = try? c.decode(String.self, forKey: .message)
        // Tolerate a number, a numeric string, or nothing at all — a malformed
        // timestamp must never drop an alert (matching the fields above).
        createdAt = Self.epochSeconds(
            (try? c.decode(Double.self, forKey: .createdAt))
                ?? (try? c.decode(String.self, forKey: .createdAt))
        )
        sessionId = Self.normalized(try? c.decode(String.self, forKey: .sessionId))
        answerSpec = Self.normalized(try? c.decode(String.self, forKey: .answerSpec))
        deliverySpec = Self.normalized(try? c.decode(String.self, forKey: .deliverySpec))
        requestId = Self.normalized(try? c.decode(String.self, forKey: .requestId))
        permissionPayload = Self.normalized(try? c.decode(String.self, forKey: .permissionPayload))
        // Absent in every signal a hook writes and in any history stored before
        // folding existed; both mean "one completion".
        eventId = Self.normalized(try? c.decode(String.self, forKey: .eventId))
        subagentId = Self.normalized(try? c.decode(String.self, forKey: .subagentId))
        toolName = Self.normalized(try? c.decode(String.self, forKey: .toolName))
        turnId = Self.normalized(try? c.decode(String.self, forKey: .turnId))
        groupedCount = try? c.decode(Int.self, forKey: .groupedCount)
        origin = try? c.decode(AgentOrigin.self, forKey: .origin)
    }

    /// Normalises a JSON `createdAt` (number or numeric string) to epoch seconds.
    /// Non-positive and unparseable values become nil = "unknown age".
    static func epochSeconds(_ raw: Any?) -> TimeInterval? {
        let value: TimeInterval?
        switch raw {
        case let d as Double: value = d
        case let i as Int: value = TimeInterval(i)
        case let s as String: value = TimeInterval(s.trimmingCharacters(in: .whitespaces))
        default: value = nil
        }
        guard let value, value > 0, value.isFinite else { return nil }
        return value
    }

    /// Age in seconds, or nil when the signal carries no usable timestamp.
    func age(at now: Date = Date()) -> TimeInterval? {
        guard let createdAt else { return nil }
        return now.timeIntervalSince1970 - createdAt
    }

    func shortAgeText(at now: Date = Date()) -> String {
        guard let age = age(at: now), age >= 0 else { return "Earlier" }
        if age < 60 { return "Now" }
        if age < 3_600 { return "\(Int(age / 60))m" }
        return "\(Int(age / 3_600))h"
    }

    /// Short label for the agent or source shown in the peek row.
    var agentLabel: String? {
        if let agent, !agent.isEmpty, !AgentSession.isTransportLabel(agent) { return agent }
        if let source, !source.isEmpty, !AgentSession.isTransportLabel(source) { return source }
        return nil
    }

    var appIcon: NSImage? {
        guard let bundleId else { return nil }
        return AppIconCache.shared.icon(bundleId: bundleId)
    }

    /// Ordered applications that can safely receive a tap-to-jump request.
    /// The hook-provided bundle wins: a Codex CLI notification belongs back in
    /// its terminal, not in ChatGPT. When a hook has no host (or an older hook
    /// sent a stale host), fall back only to apps whose identity is certain.
    var jumpTargetBundleIds: [String] {
        var targets: [String] = []
        func append(_ value: String?) {
            guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty, !targets.contains(value) else { return }
            targets.append(value)
        }
        append(bundleId)

        let sourceName = source?.lowercased() ?? ""
        switch sourceName {
        case let value where value.contains("cmux"): append("com.cmuxterm.app")
        case let value where value.contains("cursor"): append("com.todesktop.230313mzl4w4u92")
        case let value where value.contains("iterm"): append("com.googlecode.iterm2")
        case let value where value.contains("terminal"): append("com.apple.Terminal")
        case let value where value.contains("ghostty"): append("com.mitchellh.ghostty")
        case let value where value.contains("warp"): append("dev.warp.Warp-Stable")
        default: break
        }

        switch knownAgent {
        case .codex: append("com.openai.codex") // ChatGPT desktop's bundle id.
        case .cursor: append("com.todesktop.230313mzl4w4u92")
        default: break
        }
        return targets
    }

    var canJumpToSource: Bool { !jumpTargetBundleIds.isEmpty }

    /// Which agent this alert came from, when it is one we recognise.
    enum KnownAgent { case claudeCode, codex, cursor, openCode }
    var knownAgent: KnownAgent? {
        switch (agent ?? source ?? "").lowercased() {
        case "claude-code", "claude", "claude code": return .claudeCode
        case "codex", "openai-codex": return .codex
        case "cursor", "composer": return .cursor
        case "opencode", "open-code": return .openCode
        default: return nil
        }
    }

    /// Which app the peek should *present* as, which is not always the agent
    /// that produced it.
    ///
    /// Cursor runs Claude Code as a backend. Finish a task in Cursor and the
    /// Claude Code hook fires, carrying `agent=claude-code` with `source=cursor`
    /// — both true, and shown side by side they read as two different agents
    /// arguing about who did the work. You did it in Cursor; that is the window
    /// you would switch back to, so that is what it is called and whose icon it
    /// wears. The engine stays visible, just not in the lead.
    ///
    /// Kept separate from `knownAgent` on purpose: that one decides *behaviour*
    /// (whether typed answers can reach it), which still depends on the agent
    /// rather than on the window it happens to be hosted in.
    var displayAgent: KnownAgent? {
        if let host = source?.lowercased(), host.contains("cursor") { return .cursor }
        return knownAgent
    }

    /// The name to lead with, and the one to keep as a footnote. Nil second
    /// element when there is nothing distinct left to say.
    var displayIdentity: (lead: String, secondary: String?) {
        let agentName = agent.flatMap { AgentSession.isTransportLabel($0) ? nil : $0 }?
            .trimmingCharacters(in: .whitespaces)
        let hostName = source?.trimmingCharacters(in: .whitespaces)
        // Host in the lead only when it is a recognised app that is genuinely
        // hosting a different agent — otherwise the agent's own name is best.
        if displayAgent == .cursor, knownAgent != .cursor,
           let hostName, !hostName.isEmpty {
            return (hostName, agentName)
        }
        if let agentName, !agentName.isEmpty {
            let second = (hostName?.caseInsensitiveCompare(agentName) == .orderedSame)
                ? nil : hostName
            return (agentName, second?.isEmpty == true ? nil : second)
        }
        return (hostName ?? "agent", nil)
    }

    /// Whether an answer typed at this alert would actually reach the agent.
    ///
    /// Delivery is synthetic key events posted to the target app's frontmost
    /// window (`TerminalReplyInjector`), which only means anything when that
    /// window is a terminal running a TUI that reads keypresses — and when the
    /// keys we send are the ones that agent's prompt expects.
    ///
    /// - Claude Code: yes. The Yes/No/1/2/3 set is its permission prompt, and it
    ///   runs in a terminal.
    /// - Codex: no. It has its own approval keymap (`approval.approve_for_session`,
    ///   `approval.deny`, …), so those keys are wrong, and in the desktop app
    ///   there is no TUI to type into at all.
    /// - Cursor: no. A GUI app — keystrokes land in whatever holds focus, which
    ///   may be the editor rather than the chat box.
    ///
    /// Unrecognised producers keep the previous behaviour: someone wiring their
    /// own terminal agent to `notify-notchpill.sh` opted in by sending
    /// `kind=waiting`, and silently dropping their buttons would be a regression.
    ///
    /// A signal that *declares* how to answer it overrides all of this — the
    /// guesswork above only exists for hooks that say nothing.
    /// Agents that run as an ordinary Mac app with their own composer.
    static let desktopAgentBundleIds: Set<String> = [
        "com.openai.codex", "com.openai.chat",          // Codex / ChatGPT
        "com.todesktop.230313mzl4w4u92",                // Cursor
    ]

    /// Whether the app is the agent itself, rather than one showing a terminal the
    /// agent runs in. Claude Code in Cursor's terminal has Cursor's bundle id too.
    var isFromItsOwnApp: Bool {
        guard let bundleId = bundleId?.trimmingCharacters(in: .whitespaces),
              Self.desktopAgentBundleIds.contains(bundleId),
              agent != nil else { return false }  // `source` only names the app it was in.
        switch knownAgent {
        case .codex: return bundleId.hasPrefix("com.openai.")
        case .cursor: return !bundleId.hasPrefix("com.openai.") && !isSubagentCompletion
        // An agent we don't know could be any program in the app's terminal.
        case .claudeCode, .openCode, nil: return false
        }
    }

    /// Cursor's sub-agents now report as "cursor", so the agent name no longer
    /// sets them apart from the chat you would be replying to. A sub-agent without
    /// an id still says so in its subtitle, which a reminder puts after the task.
    private var isSubagentCompletion: Bool {
        subagentId != nil || subtitle?.lowercased().contains("subagent finished") == true
    }

    /// Whether delivering a reply also sends it.
    ///
    /// A terminal agent is a prompt waiting on a line: text plus Return is the
    /// whole interaction. A desktop app is not — whatever holds keyboard focus
    /// receives the paste, and in an editor-shaped app that can be a source
    /// file rather than the chat box. Pressing Return there would commit a
    /// stray line into someone's code; pasting alone leaves something visible
    /// and undoable.
    ///
    /// So the reply is delivered but not submitted for these, and the composer
    /// says so.
    var submitsOnDelivery: Bool {
        guard let bundleId = bundleId?.trimmingCharacters(in: .whitespaces) else { return true }
        return !Self.desktopAgentBundleIds.contains(bundleId)
    }

    var supportsTypedAnswers: Bool {
        if deliverySpec?.lowercased() == "none" { return false }
        if AgentAnswer.parse(answerSpec) != nil { return true }
        switch knownAgent {
        case .claudeCode, nil: return true
        // OpenCode's prompt format is unknown to us, and buttons that send the
        // wrong keys are worse than no buttons — the same reason Codex and
        // Cursor are excluded. A signal that declares its own answers still
        // wins above.
        case .codex, .cursor, .openCode: return false
        }
    }

    /// The option a typed character picks. A key answers only when the row
    /// draws the buttons it stands for, so turning answers off covers both.
    @MainActor
    func typedOption(for characters: String, replyEnabled: Bool) -> QuestionOptionChoice? {
        guard canAnswerFromNotch(replyEnabled: replyEnabled) else { return nil }
        return parsedQuestion?.options.first { $0.keycap.lowercased() == characters }
    }

    /// Whether the row should draw answer buttons at all.
    ///
    /// Lives here rather than in the view because the height budget has to make
    /// the identical decision — when the two disagreed, the peek reserved space
    /// for buttons it never drew, or drew them into space it never reserved.
    @MainActor
    func canAnswerFromNotch(replyEnabled: Bool) -> Bool {
        guard replyEnabled, supportsTypedAnswers else { return false }
        // A stale question is not a live one: its answer would land somewhere
        // that has long since moved on.
        guard DevReadyProvider.demotingStaleWaiting(self).kind == kind else { return false }
        // A verdict goes to a waiting hook, so there is no terminal to target
        // and nothing to type — the one path that needs no window at all.
        // Permission prompts (Allow/Deny) and plan reviews (Approve/Revise)
        // keep their buttons: they are a decision the notch exists to collect.
        if answersByDecision { return true }
        // An agent that *states* its options gets them. This is the case the
        // removal below was never aimed at: nothing is being guessed, the
        // signal said `answers=Yes:y|No:n` and those are its keys.
        if AgentAnswer.parse(answerSpec) != nil { return true }
        // Numbered AskUser menus (Fetch's mid-plan question peek): the
        // keycaps *are* the keystrokes, parsed from the question text rather
        // than guessed. Same "don't fire into nowhere" rule as a typed reply.
        if let parsed = parsedQuestion, !parsed.options.isEmpty {
            return TerminalReplyInjector.canTarget(self)
        }
        // The generic capsules — Yes / No / 1 / 2 / 3 — are gone by request.
        // Those were inferred from nothing but the agent's name, and guessing
        // wrong put a wrong keystroke into someone's terminal. The ↰ composer
        // answers the same prompts without guessing.
        return false
    }

    /// Apps that host a terminal, and so can receive a pasted reply.
    ///
    /// Membership is about the *window*, not the agent: whatever CLI is running
    /// inside, a bracketed paste followed by Return reaches its prompt. This is
    /// why it is a separate question from `supportsTypedAnswers`, which asks
    /// whether a specific agent's *keymap* matches the buttons we would draw.
    static let terminalHostBundleIds: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "com.mitchellh.ghostty",
        "dev.warp.Warp-Stable",
        "dev.warp.Warp",
        "com.cmuxterm.app",
        "net.kovidgoyal.kitty",
        "io.alacritty",
        "com.github.wez.wezterm",
        "co.zeit.hyper",
        "com.raphaelamorim.rio",
    ]

    /// Whether a **free-text** reply typed in the notch would reach this agent.
    ///
    /// Deliberately a looser test than `supportsTypedAnswers`. That one gates
    /// the quick-answer capsules, which fire specific keys at a specific prompt
    /// — send Claude Code's `y` at Codex's approval keymap and you press the
    /// wrong thing. A free-text reply has no such problem: it is a bracketed
    /// paste plus Return, which every terminal-hosted CLI routes to its input
    /// box, Codex and OpenCode included.
    ///
    /// Conflating the two is why a finished Codex peek had no reply button at
    /// all. The exclusion that belongs to the *buttons* silently took the
    /// composer with it, so the one thing you actually wanted to do from a
    /// finished notification — say the next thing — was unreachable.
    ///
    /// Still excluded, and for the original reasons:
    /// - **Cursor** and the **ChatGPT/Codex desktop app**: GUI windows with no
    ///   TUI. Keystrokes land in whatever view holds focus, which may be the
    ///   editor rather than the chat box.
    /// - Any signal that declared `delivery=none`.
    var supportsTypedReply: Bool {
        if deliverySpec?.lowercased() == "none" { return false }
        if let bundleId = bundleId?.trimmingCharacters(in: .whitespaces),
           Self.terminalHostBundleIds.contains(bundleId) {
            return true
        }
        // Desktop agents have a text box like any other app, so a typed reply
        // can reach them the same way a person would send it. They were
        // excluded by a rule about *answer capsules* — buttons that guess an
        // agent's keys — which never applied to free text, and those capsules
        // are gone now anyway.
        if let bundleId = bundleId?.trimmingCharacters(in: .whitespaces),
           Self.desktopAgentBundleIds.contains(bundleId) {
            return true
        }
        // No recognised terminal host. Fall back to what we know about the
        // agent, which is what decided this before terminals were considered.
        return supportsTypedAnswers
    }

    /// Whether the row should draw the reply (↰) control.
    ///
    /// Same shape as `canAnswerFromNotch` and for the same reason — the view and
    /// the width budget must not disagree — but it never short-circuits on
    /// `answersByDecision`: a verdict unblocks the hook without a window, while
    /// a typed reply has nowhere to go without one.
    @MainActor
    func canReplyFromNotch(replyEnabled: Bool) -> Bool {
        guard replyEnabled, supportsTypedReply else { return false }
        guard DevReadyProvider.demotingStaleWaiting(self).kind == kind else { return false }
        return TerminalReplyInjector.canTarget(self)
    }

    /// The buttons to offer.
    ///
    /// Only ever what the signal declared: the inferred default set is no
    /// longer drawn, so falling back to it here would put back the capsules
    /// that were removed — reachable, since `canAnswerFromNotch` also passes
    /// permission decisions through.
    var answers: [AgentAnswer] {
        AgentAnswer.parse(answerSpec) ?? []
    }

    /// How to deliver an answer. Keystrokes by default: a permission prompt in a
    /// TUI selects on keypress, and a clipboard paste arrives as a bracketed
    /// paste, which such a prompt routes to its text field instead.
    var answerDelivery: TerminalReplyInjector.Delivery {
        deliverySpec?.lowercased() == "paste" ? .paste : .keystrokes
    }

    /// Whether this alert is answered by handing a verdict to a blocked hook
    /// rather than by typing into a terminal. Requires a `requestId`, because
    /// that names the file the hook is watching — a `decision` delivery without
    /// one would silently answer nothing.
    var answersByDecision: Bool {
        deliverySpec?.lowercased() == "decision" && requestId != nil
    }

    /// Icon of the *agent's own* app, preferred over the host terminal's: the
    /// row already carries a badge naming the terminal, so showing its icon too
    /// spends the only graphical slot on the least distinguishing fact. Nil when
    /// the agent has no app installed — Claude Code is usually a CLI with no
    /// bundle to look up, which is what `ClaudeMark` draws instead.
    var agentAppIcon: NSImage? {
        // Cursor included: a `cursor-agent` turn run in a terminal carries the
        // terminal's bundle id, not Cursor's.
        displayAgent?.appIcon
    }

    static func parse(from data: Data) -> DevReadyAlert? {
        guard var alert = try? JSONDecoder().decode(DevReadyAlert.self, from: data) else { return nil }
        alert.id = Self.normalized(alert.id) ?? UUID().uuidString
        guard !alert.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return alert
    }

    static func parse(userInfo: [AnyHashable: Any]) -> DevReadyAlert? {
        let title = (userInfo["title"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !title.isEmpty else { return nil }
        let id = (userInfo["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let kindRaw = userInfo["kind"] as? String
        return DevReadyAlert(
            id: (id?.isEmpty == false) ? id! : UUID().uuidString,
            title: title,
            subtitle: userInfo["subtitle"] as? String,
            source: userInfo["source"] as? String,
            agent: userInfo["agent"] as? String,
            bundleId: userInfo["bundleId"] as? String,
            kind: AlertKind(rawValue: kindRaw ?? "") ?? .finished,
            message: userInfo["message"] as? String,
            createdAt: epochSeconds(userInfo["createdAt"]),
            sessionId: userInfo["sessionId"] as? String,
            answerSpec: userInfo["answers"] as? String,
            deliverySpec: userInfo["delivery"] as? String,
            requestId: userInfo["requestId"] as? String,
            permissionPayload: userInfo["permission"] as? String,
            eventId: userInfo["eventId"] as? String,
            subagentId: userInfo["subagentId"] as? String,
            toolName: userInfo["toolName"] as? String,
            turnId: userInfo["turnId"] as? String
        )
    }
}

/// Whether an agent alert is a completed task (finished) or a pending question (waiting).
enum AlertKind: String, Codable { case finished, waiting }

extension DevReadyAlert {
    private var hasUnknownSubagent: Bool {
        kind == .finished && subagentId == nil && subtitle?.lowercased().hasPrefix("subagent finished") == true
    }

    var completionCount: Int { max(1, groupedCount ?? 1) }

    /// Repeated completions in the same session or delegated thread share a row.
    /// Distinct child agents keep their own rows, even with the same task title.
    var completionGroupKey: String? {
        guard kind == .finished, !hasUnknownSubagent else { return nil }
        guard let title = title.isEmpty ? nil : title else { return nil }
        return "\(source ?? "")\u{1}\(agent ?? "")\u{1}\(sessionId ?? "")\u{1}\(subagentId ?? "")\u{1}\(title)"
    }

    /// Folds `other` into this row, keeping this row's identity so anything
    /// already pointing at it — dismissal, pinning, the focus tap — still
    /// resolves. Carries the newest timestamp so ordering stays honest, and
    /// the newest session together with its own message, even when that is still
    /// missing, so a reply never goes to one agent under another's words.
    func folding(_ other: DevReadyAlert) -> DevReadyAlert {
        var merged = self
        merged.groupedCount = completionCount + other.completionCount
        merged.stackDate = stackDate ?? createdAt ?? 0
        guard (other.createdAt ?? .infinity) >= (createdAt ?? 0) else { return merged }
        merged.createdAt = other.createdAt ?? createdAt
        merged.bundleId = other.bundleId
        merged.origin = other.origin
        merged.sessionId = other.sessionId
        merged.agentMessage = other.agentMessage
        return merged
    }

    /// Orders a burst of activity into the one thing that merits attention
    /// first, followed by the quiet backlog. A blocked agent always outranks a
    /// completion. Among equal kinds, the newest row takes focus.
    static func focusOrdered(_ alerts: [DevReadyAlert]) -> [DevReadyAlert] {
        alerts.sorted { lhs, rhs in
            let lhsPriority = lhs.kind == .waiting ? 0 : 1
            let rhsPriority = rhs.kind == .waiting ? 0 : 1
            if lhsPriority != rhsPriority { return lhsPriority < rhsPriority }
            return (lhs.stackDate ?? lhs.createdAt ?? 0) > (rhs.stackDate ?? rhs.createdAt ?? 0)
        }
    }

    /// The question drawn at the top, which is the one a typed digit answers.
    /// Never a queued one: two questions often offer the same digits.
    static func focusedQuestion(in alerts: [DevReadyAlert]) -> DevReadyAlert? {
        focusOrdered(alerts).first { $0.kind == .waiting }
    }
}

extension Notification.Name {
    static let notchPillTestDevReady = Notification.Name("com.shawngeorgie06.NotchPill.testDevReady")
    static let notchPillTestMultipleDevReady = Notification.Name("com.shawngeorgie06.NotchPill.testMultipleDevReady")
}

/// Compact chip shown in the collapsed pill preview.
enum CollapsedChip: Equatable, Identifiable {
    case command(title: String, state: DevCommand.State)
    case media(NowPlaying)
    case calendar(CalendarEvent)
    case shelf(count: Int)
    case appSwitch(String)
    case timer(ActiveTimer)
    case systemStats(SystemStats)
    case battery(BatteryStatus)
    case agent(name: String, state: String, count: Int)
    case clock

    var id: String {
        switch self {
        case .command(let title, let state): return "command-\(title)-\(state)"
        case .media(let np): return "media-\(np.title)-\(np.artist)"
        case .calendar(let e): return "cal-\(e.title)-\(e.start.timeIntervalSince1970)"
        case .shelf(let count): return "shelf-\(count)"
        case .appSwitch(let name): return "app-\(name)"
        case .timer(let t): return "timer-\(t.endDate.timeIntervalSince1970)"
        case .systemStats(let s): return "stats-\(s.cpuPercent)-\(s.memoryPercent)"
        case .battery(let b): return "battery-\(b.level)-\(b.isCharging)-\(b.isLowPower)"
        case .agent(let name, let state, let count): return "agent-\(name)-\(state)-\(count)"
        case .clock: return "clock"
        }
    }
}

/// Live activity shown in the expanded pill (status cards, not utility panels).
struct ShelfCardItem: Identifiable, Equatable, Hashable {
    let id: UUID
    let name: String
    let url: URL
}

/// Live agents own this page. Sessions only — media, quota and CI are their
/// own swipes when you want them.
struct AgentHomeTray: Equatable {
    var sessions: [AgentSession]

    init(_ sessions: [AgentSession]) {
        self.sessions = sessions
    }
}

enum ExpandedActivity: Equatable, Identifiable {
    case commands([DevCommand])
    case media(NowPlaying)
    case appSwitch(String)
    case activeApp(name: String)
    case volume(Int)
    case clock
    case calendar(CalendarEvent)
    case timer(ActiveTimer)
    case systemStats(SystemStats)
    case battery(BatteryStatus)
    case shelf(items: [ShelfCardItem], receipt: ShelfFilingReceipt?, error: String?,
               isDropTargeted: Bool = false)
    case agents(AgentHomeTray)
    case openCodeUsage(OpenCodeUsage)
    case codexQuota(CodexQuota)
    case claudeQuota(ClaudeQuota)
    case cursorQuota(CursorQuota)
    case usageHistory(UsageHistory)
    case ci([CIRun])
    case recentAlerts([DevReadyAlert])
    case clipboard([ClipboardEntry], searching: Bool)
    /// A live shell. The grid is carried as rendered lines rather than the
    /// emulator itself so the card stays a value, like every other one.
    case terminal(TerminalSnapshot)

    /// Stable identity for the *kind* of card, unlike `id`, which changes with
    /// the content. Weights are stored against this.
    var kind: String {
        switch self {
        case .commands: return "commands"
        case .media: return "media"
        case .appSwitch, .activeApp: return "activeApp"
        case .volume: return "volume"
        case .clock: return "clock"
        case .calendar: return "calendar"
        case .timer: return "timer"
        case .systemStats: return "systemStats"
        case .battery: return "battery"
        case .shelf: return "shelf"
        case .agents: return "agents"
        case .openCodeUsage: return "openCodeUsage"
        case .codexQuota: return "codexQuota"
        case .claudeQuota: return "claudeQuota"
        case .cursorQuota: return "cursorQuota"
        case .usageHistory: return "usageHistory"
        case .ci: return "ci"
        case .recentAlerts: return "recentAlerts"
        case .clipboard: return "clipboard"
        case .terminal: return "terminal"
        }
    }

    /// What is *inside* the card right now — the counterpart to `id`.
    ///
    /// Splitting these is what lets the deck animate smoothly without
    /// rebuilding anything. `id` answers "is this a different card?" and drives
    /// the slide; this answers "did the contents move?" and drives a plain
    /// interpolation of whatever changed size. Collapsing the two is what made
    /// a pause look like a skipped track.
    ///
    /// Timestamps are deliberately excluded. A quota's `updatedAt` advances on
    /// every poll while nothing on screen differs, and animating on it spends a
    /// transaction per poll to redraw an identical card.
    var contentKey: String {
        switch self {
        case .commands(let commands):
            return "commands-" + commands.map { "\($0.id):\($0.state)" }.joined(separator: ",")
        case .media(let np): return "media-\(np.title)-\(np.artist)-\(np.isPlaying)"
        case .appSwitch(let name): return "switch-\(name)"
        case .activeApp(let name): return "app-\(name)"
        case .volume(let level): return "vol-\(level)"
        case .clock: return "clock"
        case .calendar(let e): return "cal-\(e.title)-\(e.start.timeIntervalSince1970)"
        case .timer(let t): return "timer-\(t.endDate.timeIntervalSince1970)"
        case .systemStats(let s): return "stats-\(s.cpuPercent)-\(s.memoryPercent)"
        case .battery(let b): return "battery-\(b.level)-\(b.isCharging)-\(b.isLowPower)"
        case .shelf(let items, let receipt, let error, let targeted):
            return "shelf-\(items.map(\.name).joined(separator: "|"))-\(receipt?.itemName ?? "")-\(error ?? "")-\(targeted)"
        case .agents(let tray):
            return "agents-" + tray.sessions.map(\.id).joined(separator: ",")
        case .openCodeUsage(let usage): return "opencode-\(usage.totalTokens)-\(usage.cost)"
        case .codexQuota(let quota):
            return "codex-quota-\(quota.usedPercent)-\(quota.weeklyPercent ?? -1)"
        case .claudeQuota(let quota):
            return "claude-quota-\(quota.sessionPercent)-\(quota.weeklyPercent)"
        case .cursorQuota(let quota): return "cursor-quota-\(quota.used)-\(quota.limit)"
        case .usageHistory(let history):
            return "history-" + history.daily.keys.sorted().map {
                "\($0):\(history.daily[$0]?.values.reduce(0, +) ?? 0)"
            }.joined(separator: ",")
        case .ci(let runs): return "ci-" + runs.map { $0.id + $0.statusLabel }.joined(separator: ",")
        case .recentAlerts(let alerts): return "recent-" + alerts.map(\.id).joined(separator: ",")
        case .clipboard(let items, let searching):
            // The pin marker and the search flag both belong here: each one
            // redraws the card without changing which card it is.
            return "clip-\(searching)-" + items.map {
                $0.id.uuidString + ($0.isPinned ? "P" : "")
            }.joined(separator: ",")
        // Deliberately excludes the grid. `TerminalGridView` observes the
        // store and redraws itself, so output must not move this key: doing so
        // asked the deck to animate a card transition for every frame the
        // shell printed.
        case .terminal(let snapshot):
            return "term-\(snapshot.isFocused)-\(snapshot.exitStatus.map(String.init) ?? "live")"
        }
    }

    /// Every card kind, in the order the deck uses when the user has not said
    /// otherwise. The settings list is built from this, so a card can be
    /// reordered before it has ever had content to show.
    static let allKinds: [(kind: String, label: String)] = [
        ("agents", "Live agents"),
        ("commands", "Builds & tests"),
        ("shelf", "File shelf"),
        ("clipboard", "Clipboard"),
        ("terminal", "Terminal"),
        ("openCodeUsage", "OpenCode usage"),
        ("codexQuota", "Codex quota"),
        ("claudeQuota", "Claude quota"),
        ("cursorQuota", "Cursor quota"),
        ("usageHistory", "Usage history"),
        ("ci", "CI status"),
        ("recentAlerts", "Recent activity"),
        ("media", "Now playing"),
        ("activeApp", "Active app"),
        ("calendar", "Calendar"),
        ("timer", "Timer"),
        ("volume", "Volume"),
        ("systemStats", "CPU & memory"),
        ("battery", "Battery"),
        ("clock", "Clock"),
    ]

    /// Human label for the settings row.
    var kindLabel: String {
        switch self {
        case .commands: return "Builds & tests"
        case .media: return "Now playing"
        case .appSwitch, .activeApp: return "Active app"
        case .volume: return "Volume"
        case .clock: return "Clock"
        case .calendar: return "Calendar"
        case .timer: return "Timer"
        case .systemStats: return "CPU & memory"
        case .battery: return "Battery"
        case .terminal: return "Terminal"
        case .shelf: return "File shelf"
        case .agents: return "Live agents"
        case .openCodeUsage: return "OpenCode usage"
        case .codexQuota: return "Codex quota"
        case .claudeQuota: return "Claude quota"
        case .cursorQuota: return "Cursor quota"
        case .usageHistory: return "Usage history"
        case .ci: return "CI status"
        case .recentAlerts: return "Recent activity"
        case .clipboard: return "Clipboard"
        }
    }

    /// Which card this *is* — never what is currently inside it.
    ///
    /// The deck applies this as the visible card's SwiftUI `.id`, and a card
    /// whose id changes is not updated but destroyed and replaced, playing the
    /// page-turn slide on the way in. So anything volatile encoded here becomes
    /// an animation the user did not ask for.
    ///
    /// That is exactly what pausing did. `isPlaying` used to be part of this
    /// string, so hitting pause replaced the media card and slid the deck
    /// sideways — indistinguishable from skipping to the next song, and immune
    /// to fixing the animation curves, because the card was genuinely a new
    /// view each time. The same bug ran on a timer everywhere else: a CPU
    /// reading or a quota's `updatedAt` moved on every poll, so the card on
    /// screen was tossed out and slid back in several times a minute.
    ///
    /// The subject still counts. A different song, a different app, a
    /// different meeting *is* a different card, and sliding to it is right.
    /// Everything else is content, and content animates in place.
    var id: String {
        switch self {
        case .commands: return "commands"
        case .media(let np): return "media-\(np.title)-\(np.artist)"
        case .appSwitch(let name): return "switch-\(name)"
        case .activeApp(let name): return "app-\(name)"
        case .volume: return "volume"
        // Always one card: the shell persists, so its output must never slide
        // the deck sideways as if a different card had arrived.
        case .terminal: return "terminal"
        case .clock: return "clock"
        case .calendar(let e): return "cal-\(e.title)-\(e.start.timeIntervalSince1970)"
        case .timer(let t): return "timer-\(t.endDate.timeIntervalSince1970)"
        case .systemStats: return "systemStats"
        case .battery: return "battery"
        case .shelf: return "shelf"
        case .agents: return "agents"
        case .openCodeUsage: return "openCodeUsage"
        case .codexQuota: return "codexQuota"
        case .claudeQuota: return "claudeQuota"
        case .cursorQuota: return "cursorQuota"
        case .usageHistory: return "usageHistory"
        case .ci: return "ci"
        case .recentAlerts: return "recentAlerts"
        case .clipboard: return "clipboard"
        }
    }
}

/// What the collapsed notch is presenting right now. Resolved by the single
/// state manager from priority + debounce logic.
enum NotchActivity: Equatable {
    case idle
    case media(NowPlaying)
    case appSwitch(String)

    var priority: Int {
        switch self {
        // A frontmost-app switch is transient and briefly overrides media so the
        // switch is visible as a crossfade, then reverts to media/idle.
        case .appSwitch: return 3
        case .media: return 2
        case .idle: return 0
        }
    }

    /// Stable identity used to key SwiftUI crossfade transitions.
    var transitionKey: String {
        switch self {
        case .idle: return "idle"
        case .media: return "media"
        case .appSwitch: return "appSwitch"
        }
    }
}

/// One frame of the terminal card.
///
/// The emulator is a mutable struct the store owns; the deck wants a value it
/// can compare. `revision` is what makes that cheap — comparing two grids cell
/// by cell on every layout pass would cost more than drawing them.
struct TerminalSnapshot: Equatable {
    var lines: [[TerminalEmulator.Cell]] = []
    var cursor: (row: Int, column: Int) = (0, 0)
    var cursorVisible = true
    var isFocused = false
    var isLive = false
    /// Set once the shell has exited, so the card can offer a fresh one.
    var exitStatus: Int32?
    /// Bumped by the store on every change. Identity for the content key.
    var revision: Int = 0

    static func == (lhs: TerminalSnapshot, rhs: TerminalSnapshot) -> Bool {
        lhs.revision == rhs.revision && lhs.isFocused == rhs.isFocused
            && lhs.isLive == rhs.isLive && lhs.exitStatus == rhs.exitStatus
    }
}
