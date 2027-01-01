import Foundation

/// Peeks when an agent finishes a turn, with **no hooks installed** — by
/// watching the transcripts Claude Code and Codex already write to disk.
///
/// The point is that NotchPill should do something useful the moment you
/// install it. Hooks remain worth installing, but they are now an upgrade
/// rather than a prerequisite:
///
/// | | watching | hook |
/// |---|---|---|
/// | "finished" peek | yes | yes |
/// | "waiting for approval" peek | **no** | yes |
/// | tap to focus the right terminal | **no** | yes |
///
/// The two gaps are not oversights. A pending permission prompt is not written
/// to the transcript until it has been answered, so a blocked agent is
/// invisible here — which is exactly why the `Notification`/`PermissionRequest`
/// hooks exist. And a transcript records no terminal, so there is no bundle id
/// to focus or type into.
///
/// Hooks and observers report the same producer turn identity when available.
/// The hook usually wins because it fires while this observer waits for quiet.
@MainActor
final class AgentTranscriptProvider {
    var onDevReady: ((DevReadyAlert) -> Void)?

    /// How long a transcript must stop growing before the turn counts as over.
    /// Long enough to not fire between two tool calls, short enough to still
    /// feel like a notification.
    private let quietPeriod: TimeInterval = 2.5
    private let pollInterval: TimeInterval = 1.5

    private struct FileState {
        var size: Int64
        var lastChange: Date
        var pinged: Bool
    }

    private var states: [String: FileState] = [:]
    private var timer: Timer?
    private var primed = false
    /// Cached result of walking the transcript trees; see `transcripts()`.
    private var activeFiles: [URL]?
    private var lastDiscovery = Date.distantPast
    /// cmux's name for each session, so a peek can say what finished rather
    /// than which folder it happened in.
    private var cmux = CmuxIndex()
    private var lastCmuxLoad = Date.distantPast
    private let rediscoverInterval: TimeInterval = 15

    private var roots: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [home.appendingPathComponent(".claude/projects"),
                home.appendingPathComponent(".codex/sessions")]
    }

    func start() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.scan() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        states.removeAll()
        primed = false
    }

    private func scan() {
        guard AppSettings.shared.showDevReadyPings,
              AppSettings.shared.watchAgentTranscripts else { return }

        let now = Date()
        for url in transcripts() {
            guard let size = fileSize(url) else { continue }
            let key = url.path

            guard var state = states[key] else {
                // First sighting. Never ping for it: at launch every existing
                // transcript looks "recently finished", which would dump a peek
                // per session you have ever run.
                states[key] = FileState(size: size, lastChange: now, pinged: true)
                continue
            }

            if size != state.size {
                state.size = size
                state.lastChange = now
                // A finished transcript can still grow — token tallies, world
                // state, rate-limit snapshots. Clearing `pinged` on every byte
                // let those trailers re-fire the same "done" peek after the
                // dedup window, so a Codex completion looked like it would
                // never dismiss. Only reopen the gate when the file no longer
                // looks finished (a new user turn / task_started).
                if state.pinged, !endsWithAgentTurn(url) {
                    state.pinged = false
                }
                states[key] = state
                continue
            }

            guard !state.pinged, now.timeIntervalSince(state.lastChange) >= quietPeriod else {
                continue
            }
            state.pinged = true
            states[key] = state
            // Quiet is not the same as finished. A transcript also stops growing
            // while the agent waits on *you*, and every line you type appends to
            // it — so without this the notch peeks "finished" at the person who
            // just pressed Return.
            guard primed, endsWithAgentTurn(url) else { continue }
            if let alert = alert(for: url) {
                onDevReady?(alert)
            }
        }
        // One full pass to learn the world before anything is allowed to fire.
        primed = true
    }

    /// Live transcripts, cached.
    ///
    /// Walking both trees costs hundreds of `stat` calls — several hundred
    /// transcripts accumulate quickly — and almost none of them are live. So the
    /// walk runs every `rediscoverInterval`, and the polls in between only look
    /// at the handful it found. A session that starts mid-interval is noticed
    /// within a few seconds, which is well inside how long a turn takes.
    private func transcripts() -> [URL] {
        if let cached = activeFiles, Date().timeIntervalSince(lastDiscovery) < rediscoverInterval {
            return cached
        }
        var found: [URL] = []
        let fm = FileManager.default
        for root in roots {
            guard let e = fm.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey],
                                        options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in e where url.pathExtension == "jsonl" {
                // Anything untouched for an hour is history, not a live session.
                if let m = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate, Date().timeIntervalSince(m) < 3600 {
                    found.append(url)
                }
            }
        }
        activeFiles = found
        lastDiscovery = Date()
        // Forget files that dropped out, so `states` doesn't grow all session.
        let live = Set(found.map(\.path))
        states = states.filter { live.contains($0.key) }
        return found
    }

    /// Whether the transcript's last substantive record is the agent speaking.
    ///
    /// Claude Code tags records `{"type":"assistant"|"user"}`; Codex nests a
    /// `payload` and marks a finished turn with `task_complete` (or, on older
    /// rollouts, an `agent_message`). Bookkeeping records (attachments,
    /// file-history snapshots, token counts) are skipped — they trail a turn
    /// and would otherwise mask it.
    private func endsWithAgentTurn(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let window: UInt64 = 262_144
        try? handle.seek(toOffset: size > window ? size - window : 0)
        guard let data = try? handle.readToEnd(),
              let text = String(data: data, encoding: .utf8) else { return false }
        return Self.turnEnded(inTail: text)
    }

    /// The decision itself, separated from reading the file so it can be tested
    /// against real transcript shapes. Both bugs shipped in 1.8.x lived here.
    nonisolated static func turnEnded(inTail text: String) -> Bool {
        let ignored: Set<String> = ["attachment", "file-history-snapshot", "summary",
                                    "system", "token_count", "event", "turn_context",
                                    "token_usage_record"]
        for line in text.split(separator: "\n").reversed() {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            else { continue }
            let payload = obj["payload"] as? [String: Any]
            // Codex's lifecycle events say outright where the turn is. A
            // `task_complete` is the strongest evidence there is — it even
            // carries `last_agent_message` — and it trails the assistant
            // record, so without this it was read as "unrecognised" and every
            // Codex turn since the format grew it went unannounced. Every
            // other event (`item_completed`, `thread_settings_applied`, …) is
            // bookkeeping and is skipped like the rest.
            if obj["type"] as? String == "event_msg" {
                switch (payload?["type"] as? String)?.lowercased() {
                case "task_complete": return true
                case "task_started": return false
                default: continue
                }
            }
            let kind = ((payload?["type"] ?? obj["type"]) as? String)?.lowercased() ?? ""
            if kind.isEmpty || ignored.contains(kind) { continue }
            let role = ((payload?["role"] ?? (obj["message"] as? [String: Any])?["role"]) as? String)?
                .lowercased()
            if kind.contains("user") || role == "user" { return false }
            // Legacy Codex: before `task_complete` existed, an `agent_message`
            // was the turn's last word. Keep recognising it so old rollouts
            // still peek.
            if kind == "agent_message" { return true }
            // Codex nests every record under `payload`. In that shape, a plain
            // assistant `message` is *not* the end of the turn — Codex writes
            // one, pauses, then runs tools, then writes another. Treating those
            // as "finished" re-armed the dismiss timer on every tool pause, so
            // the Codex "done" peek never cleared the way Claude's does.
            // Completion is `task_complete` (handled above) or legacy
            // `agent_message`.
            if payload != nil { return false }
            if kind.contains("assistant") || kind.contains("agent") || role == "assistant" {
                let stopReason = ((obj["message"] as? [String: Any])?["stop_reason"] as? String)?.lowercased()
                if stopReason == "tool_use" { return false }
                return true
            }
            // An unrecognised record type is not evidence of a finished turn.
            return false
        }
        return false
    }

    /// Recovers the working directory from a Claude Code project folder name.
    ///
    /// Claude Code writes the cwd with every slash turned into a dash, which is
    /// lossy: `-Users-me-bid-no-bid` could be `/Users/me/bid/no/bid` or
    /// `/Users/me/bid-no-bid`. The only way to tell is to ask the filesystem, so
    /// this walks down from `/` taking the longest run of segments that actually
    /// exists at each level. `exists` is injected so the decision can be tested
    /// against a fixed tree rather than this machine's.
    nonisolated static func claudePath(
        fromDirectory dir: String,
        exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> String? {
        let parts = dir.split(separator: "-").map(String.init)
        guard !parts.isEmpty else { return nil }
        var path = ""
        var i = 0
        while i < parts.count {
            // Longest first: prefer the real `bid-no-bid` over a `bid` that
            // happens to also exist.
            var taken = 0
            for end in stride(from: parts.count, to: i, by: -1) {
                let candidate = path + "/" + parts[i..<end].joined(separator: "-")
                if exists(candidate) { path = candidate; taken = end - i; break }
            }
            if taken == 0 {
                // Nothing below here exists any more — the directory was renamed
                // or deleted. Keep the rest verbatim rather than losing it.
                return path + "/" + parts[i...].joined(separator: "-")
            }
            i += taken
        }
        return path.isEmpty ? nil : path
    }

    /// The label shown on the peek.
    nonisolated static func claudeProjectName(
        fromDirectory dir: String,
        home: String = FileManager.default.homeDirectoryForCurrentUser.path,
        exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> String? {
        guard let path = claudePath(fromDirectory: dir, exists: exists) else { return nil }
        // A session started in the home directory would otherwise peek as your
        // account name, which reads like a project that doesn't exist.
        return displayName(forPath: path, home: home)
    }

    private func fileSize(_ url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? nil
    }

    /// The same bounded window the session scanner reads for Codex's newest
    /// request. A notification title must never require loading an entire
    /// multi-megabyte transcript on the main actor.
    private func tailText(of url: URL, limit: UInt64 = 262_144) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > limit ? size - limit : 0)
        guard let data = try? handle.readToEnd() else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// "finished · main", or "Code Reviewer finished · main" for a sub-agent.
    ///
    /// An unnamed sidechain still says "subagent" rather than borrowing the
    /// orchestrator's wording, matching what `claude-code-notify.sh` emits on
    /// the hook path so the two dedup against each other instead of
    /// double-peeking.
    nonisolated static func finishedSubtitle(identity: AgentSessionScanner.SidechainIdentity,
                                             branch: String?) -> String {
        let suffix = branch.map { " · \($0)" } ?? ""
        guard identity.isSidechain else { return "finished" + suffix }
        guard let type = identity.agentType, !type.isEmpty else {
            return "subagent finished" + suffix
        }
        return AgentSession.prettifyAgentType(type) + " finished" + suffix
    }

    /// cmux's name for a session, cached on the same cadence as the walk.
    ///
    /// Re-read rather than held forever: cmux renames a session as its work
    /// changes, and a peek carrying last hour's name is worse than none.
    private func cmuxTitle(forSession id: String) -> String? {
        if Date().timeIntervalSince(lastCmuxLoad) >= 15 {
            cmux = CmuxIndex.load()
            lastCmuxLoad = Date()
        }
        return cmux.pane(forSession: id)?.title
    }

    /// Carries the same producer event identity as the hook.
    private func alert(for url: URL) -> DevReadyAlert? {
        let isCodex = url.path.contains("/.codex/")
        // Codex's filename is `rollout-<timestamp>-<id>`; the hooks send the bare
        // id, and these two must match or the peeks won't dedup against each
        // other. Claude Code's filename *is* the session id.
        // A sub-agent's transcript lives under the session it belongs to, and
        // this walk is recursive — so every Explore and reviewer that finished
        // used to fire a peek indistinguishable from the whole turn ending.
        // Four sub-agents meant four "finished" pings before the orchestrator
        // had done anything, and each carried its own `agent-…` filename as the
        // session id, which no window can be resolved from.
        let tail = tailText(of: url) ?? ""
        let identity = isCodex
            ? AgentSessionScanner.SidechainIdentity()
            // The tail rather than the head: every record carries `isSidechain`,
            // `agentId` and the parent's `sessionId`, so the newest ones answer
            // this as well as the first and are already being read here.
            : AgentSessionScanner.sidechainIdentity(in: tail)
        let nativeID = isCodex ? firstValue(in: url, key: "id") : nil
        let codexChild = isCodex ? headText(of: url).flatMap(AgentSessionScanner.codexSubagent(in:)) : nil
        let pathAgent = AgentSessionScanner.subagentId(from: url)
        let childID = identity.isSidechain || pathAgent != nil ? (identity.agentId ?? pathAgent) : nil
        let sessionId = codexChild?.parentID ?? nativeID
            ?? (childID != nil ? identity.parentSessionId ?? AgentSessionScanner.parentSessionId(ofPath: url.path) : nil)
            ?? url.deletingPathExtension().lastPathComponent
        guard let project = projectName(for: url, isCodex: isCodex) else { return nil }
        let branch = gitBranch(for: url, isCodex: isCodex)
        let completion = Self.completion(in: tail, isCodex: isCodex)
        return DevReadyAlert(
            // The project folder was the whole title, and for a session run
            // from a home directory that is the word "home" — which says
            // nothing about what just finished. cmux names each session after
            // its work, so prefer that when it has one.
            title: codexChild.map { $0.name ?? "Codex subagent" }
                ?? (isCodex ? Self.codexFinishedTitle(project: project)
                    : (childID == nil ? cmuxTitle(forSession: sessionId) ?? project
                       : childTitle(for: url, identity: identity))),
            // Both fire, but they must never read the same. A sub-agent says
            // which one it was — "Code Reviewer finished" — so a ping mid-run
            // is not mistaken for the turn being over.
            subtitle: Self.finishedSubtitle(
                identity: codexChild.map { .init(isSidechain: true, agentType: $0.name) } ?? identity,
                branch: branch),
            source: isCodex ? "Codex" : "Claude Code",
            agent: isCodex ? "codex" : "claude-code",
            // Deliberately no bundleId: nothing here says which terminal the
            // session runs in, and guessing would focus the wrong window.
            bundleId: nil,
            kind: .finished,
            createdAt: completion.timestamp ?? Date().timeIntervalSince1970,
            sessionId: sessionId,
            agentMessage: AgentSessionScanner.lastAgentMessage(in: tail, isCodex: isCodex),
            eventId: completion.id,
            subagentId: codexChild == nil ? childID : nativeID
        )
    }

    private func childTitle(for url: URL, identity: AgentSessionScanner.SidechainIdentity) -> String {
        if let handle = try? FileHandle(forReadingFrom: url) {
            defer { try? handle.close() }
            if let data = try? handle.read(upToCount: 262_144),
               let prompt = AgentSessionScanner.sidechainPrompt(in: String(decoding: data, as: UTF8.self)),
               AgentSession.isHumanTitle(prompt) {
                return String(prompt.prefix(140))
            }
        }
        if let type = identity.agentType, AgentSession.isHumanTitle(type) {
            return AgentSession.prettifyAgentType(type)
        }
        return "Claude subagent"
    }

    nonisolated static func completion(in tail: String, isCodex: Bool)
        -> (id: String?, timestamp: TimeInterval?) {
        for line in tail.split(separator: "\n").reversed() {
            guard let row = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            else { continue }
            let id: String?
            if isCodex, let payload = row["payload"] as? [String: Any] {
                if payload["type"] as? String == "task_started" { break }
                guard payload["type"] as? String == "task_complete" else { continue }
                id = payload["turn_id"] as? String
            } else if !isCodex, row["type"] as? String == "user" {
                if Self.isRealClaudeUserPrompt(row) { break }
                continue
            } else if !isCodex, row["type"] as? String == "assistant" {
                if ((row["message"] as? [String: Any])?["stop_reason"] as? String)?.lowercased() == "tool_use" {
                    continue
                }
                id = row["uuid"] as? String
            } else {
                continue
            }
            let date = (row["timestamp"] as? String).flatMap {
                (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse($0))
                    ?? (try? Date.ISO8601FormatStyle().parse($0))
            }
            return (id, date?.timeIntervalSince1970)
        }
        return (nil, nil)
    }

    private nonisolated static func isRealClaudeUserPrompt(_ row: [String: Any]) -> Bool {
        if row["isMeta"] as? Bool == true { return false }
        let content = (row["message"] as? [String: Any])?["content"]
        if let text = content as? String {
            return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if let blocks = content as? [[String: Any]] {
            return !blocks.isEmpty && blocks.contains { ($0["type"] as? String) != "tool_result" }
        }
        return false
    }

    nonisolated static func codexFinishedTitle(project: String) -> String {
        let cleanedProject = project.trimmingCharacters(in: .whitespacesAndNewlines)
        let unhelpfulProjects = ["w", "tmp", "work"]
        if cleanedProject.count >= 3, !AgentSession.isTransportLabel(cleanedProject),
           !unhelpfulProjects.contains(cleanedProject.lowercased()) {
            return cleanedProject
        }
        return "Codex finished"
    }

    /// Claude Code encodes the working directory in the *directory* name with
    /// slashes turned into dashes (`-Users-me-Projects-NotchPill`). Codex keeps
    /// the cwd inside the transcript instead.
    private func projectName(for url: URL, isCodex: Bool) -> String? {
        if !isCodex {
            let dir = url.deletingLastPathComponent()
            let project = dir.lastPathComponent == "subagents"
                ? dir.deletingLastPathComponent().deletingLastPathComponent() : dir
            return Self.claudeProjectName(fromDirectory: project.lastPathComponent)
        }
        guard let cwd = firstValue(in: url, key: "cwd") else { return nil }
        return Self.displayName(forPath: cwd)
    }

    /// Same home-directory rule as the Claude side; Codex records a real path so
    /// it needs no un-mangling, only the label.
    nonisolated static func displayName(
        forPath path: String,
        home: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> String? {
        if path == home { return "Home" }
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? nil : name
    }

    private func gitBranch(for url: URL, isCodex: Bool) -> String? {
        let cwd: String?
        if isCodex {
            cwd = firstValue(in: url, key: "cwd")
        } else {
            cwd = Self.claudePath(fromDirectory: url.deletingLastPathComponent().lastPathComponent)
        }
        guard let cwd, FileManager.default.fileExists(atPath: cwd) else { return nil }
        let head = URL(fileURLWithPath: cwd).appendingPathComponent(".git/HEAD")
        guard let text = try? String(contentsOf: head, encoding: .utf8) else { return nil }
        guard let ref = text.split(separator: "/").last else { return nil }
        return ref.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Reads the first occurrence of a top-level string key. Only the head of
    /// the file is scanned — session metadata is written up front, and these
    /// transcripts run to megabytes.
    private func firstValue(in url: URL, key: String) -> String? {
        headText(of: url).flatMap { AgentSessionScanner.firstValue(in: $0, key: key) }
    }

    private func headText(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 32_768) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
