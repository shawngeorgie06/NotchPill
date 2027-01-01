import AppKit
import SQLite3
import SwiftUI
import Testing
@testable import NotchPill

@Suite("Agent notification regressions")
struct NotificationRegressionTests {
    private let threadID = "thread:delegated-task:command%3Amcp%3Afixture%3Adelegate-task%3A9bb23573-8096-416f-96f6-c3561d052768"
    private let task = "Fix subagent notification names and stacking"
    private let generatedWorktree = "t3-1d047c2a-a4d7c896c839c718"
    private let followUp = "keep going and make sure the names show the actual task, not the internal id"
    private let provenance = "[T3 Code: the agent in T3 thread \"mcp:launch:fixture\" sent this message, not the user.]"

    private func withT3Store(_ body: (URL, (String) throws -> Void) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("statev2.sqlite")
        var db: OpaquePointer?
        try #require(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        func execute(_ sql: String) throws {
            try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        }
        try execute("""
            CREATE TABLE orchestration_v2_projection_threads (thread_id TEXT, title TEXT, payload_json TEXT, deleted_at TEXT);
            CREATE TABLE orchestration_v2_projection_provider_threads (thread_id TEXT, driver TEXT, payload_json TEXT);
            CREATE TABLE orchestration_v2_projection_provider_turns (provider_turn_id TEXT, payload_json TEXT);
            CREATE TABLE orchestration_v2_projection_runtime_requests (
                provider_turn_id TEXT, thread_id TEXT, kind TEXT, status TEXT, created_at TEXT
            );
            INSERT INTO orchestration_v2_projection_threads VALUES
                ('\(threadID)', '\(task)', '{"lineage":{"relationshipToParent":"subagent"}}', NULL);
            INSERT INTO orchestration_v2_projection_provider_threads VALUES
                ('\(threadID)', 'codex', '{"nativeThreadRef":{"nativeId":"provider-id"}}');
            INSERT INTO orchestration_v2_projection_provider_turns VALUES
                ('app-turn', '{"nativeTurnRef":{"nativeId":"native-turn"}}');
            """)
        try body(url, execute)
    }

    @Test("T3's exact provider binding names a repeat, child or generated worktree")
    func taskResolvesThroughSignalAndLiveRow() throws {
        try withT3Store { url, _ in
            let metadata = try #require(T3ThreadMetadata.resolve(sessionID: "provider-id", agent: .codex, database: url))
            #expect(metadata.threadID == threadID)
            #expect(metadata.isSubagent)
            #expect(T3ThreadMetadata.resolve(sessionID: threadID, agent: nil, database: url)?.title == task)
            #expect(T3ThreadMetadata.resolve(sessionID: "provider-id", agent: .claudeCode, database: url) == nil)
            for legacyTitle in [followUp, generatedWorktree, threadID, provenance + "\nRead the message"] {
                let json = try JSONSerialization.data(withJSONObject: [
                    "title": legacyTitle, "agent": "codex", "sessionId": "provider-id"
                ])
                let alert = try #require(DevReadyAlert.parse(from: json)).named(using: metadata)
                #expect(alert.displayTitle == task)
                #expect(alert.displayIdentity.lead == "codex")
                #expect(alert.sessionId == "provider-id")
            }
            let row = AgentSession(id: threadID, agent: "codex", project: generatedWorktree,
                                   state: .working, lastActivity: Date(),
                                   subagent: "delegate-task-9bb23573", task: followUp,
                                   sessionTitle: metadata.title)
            #expect(row.displayName == task)
            #expect(row.displayContext != generatedWorktree)
        }
    }

    @Test("transport strings are rejected before truncation")
    func missingTitleHasReadableFallback() {
        let internalLabels = [
            threadID,
            "delegate-task-9bb23573",
            "Delegate Task",
            "Delegate Task 9bb23573",
            generatedWorktree,
            provenance,
            "[T3 Code: this message came through another channel]",
            "[T3 Code: scheduled task daily-audit]"
        ]
        for internalLabel in internalLabels {
            let alert = DevReadyAlert(title: internalLabel, agent: "codex")
            #expect(!AgentSession.isHumanTitle(internalLabel))
            #expect(alert.displayTitle == "Codex")
            let row = AgentSession(id: threadID, agent: "codex", project: generatedWorktree,
                                   state: .working, lastActivity: Date(),
                                   subagent: internalLabel, task: provenance, sessionTitle: internalLabel)
            #expect(row.displayName == "Codex")
        }
        // Legitimate human titles that begin with "Delegate task ..." stay intact.
        let realTitle = "Delegate task routing to cheaper models"
        #expect(AgentSession.isHumanTitle(realTitle))
        #expect(DevReadyAlert(title: realTitle, agent: "codex").displayTitle == realTitle)
    }

    @Test("malformed thread payload_json does not hide a valid T3 title")
    func malformedStoreHandledGracefully() throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite")
        #expect(T3ThreadMetadata.resolve(sessionID: "provider-id", agent: .codex, database: missing) == nil)
        #expect(!FileManager.default.fileExists(atPath: missing.path))
        try withT3Store { url, execute in
            try execute("UPDATE orchestration_v2_projection_threads SET payload_json = 'not json'")
            let resolved = try #require(T3ThreadMetadata.resolve(sessionID: "provider-id", agent: .codex, database: url))
            #expect(resolved.title == task)
            #expect(T3ThreadMetadata.resolve(sessionID: threadID, agent: nil, database: url)?.title == task)
            #expect(T3ThreadMetadata.resolve(sessionID: "x' OR '1'='1", agent: .codex, database: url) == nil)
        }
    }

    @Test("Claude mid-turn tool_use records are not completions; final end_turn is")
    func claudeToolUseNotFinished() throws {
        let toolUseTail = #"{"timestamp":"2026-12-25T00:00:01.000Z","type":"assistant","uuid":"u-tool","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","name":"Bash"}]}}"#
        #expect(AgentTranscriptProvider.turnEnded(inTail: toolUseTail) == false)
        #expect(AgentTranscriptProvider.completion(in: toolUseTail, isCodex: false).id == nil)

        let finalTail = toolUseTail + "\n"
            + #"{"timestamp":"2026-12-25T00:00:02.000Z","type":"user","message":{"role":"user","content":[{"type":"tool_result"}]}}"# + "\n"
            + #"{"timestamp":"2026-12-25T00:00:05.000Z","type":"assistant","uuid":"u-final","message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"All done."}]}}"#
        #expect(AgentTranscriptProvider.turnEnded(inTail: finalTail) == true)
        #expect(AgentTranscriptProvider.completion(in: finalTail, isCodex: false).id == "u-final")

        // Two-turn boundary: a lagging second turn must never borrow turn 1's uuid.
        let laggingTurnTwo = [
            #"{"type":"assistant","uuid":"u-turn1","message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"Turn 1 done."}]}}"#,
            #"{"type":"user","message":{"role":"user","content":"Start turn 2"}}"#,
            #"{"type":"assistant","uuid":"u-turn2-tool","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","name":"Bash"}]}}"#,
            #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"ok"}]}}"#
        ].joined(separator: "\n")
        #expect(AgentTranscriptProvider.completion(in: laggingTurnTwo, isCodex: false).id == nil)
    }

    @Test("the bundled Claude Stop hook never reuses the previous turn's uuid when the transcript lags")
    func bundledClaudeHookStopsAtCurrentTurn() async throws {
        let hook = try #require(Bundle.main.resourceURL?
            .appendingPathComponent("Scripts/claude-code-notify.sh"))
        #expect(FileManager.default.isExecutableFile(atPath: hook.path))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let signals = directory.appendingPathComponent(".notchpill/signals")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let transcript = directory.appendingPathComponent("claude.jsonl")

        func runStop() throws {
            let stdin = Pipe()
            let process = Process()
            process.executableURL = hook
            process.arguments = ["Stop"]
            process.environment = ["HOME": directory.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
            process.standardInput = stdin
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            let payload = try JSONSerialization.data(withJSONObject: [
                "hook_event_name": "Stop", "cwd": directory.path,
                "session_id": "claude-two-turn", "transcript_path": transcript.path
            ])
            try process.run()
            try stdin.fileHandleForWriting.write(contentsOf: payload)
            try stdin.fileHandleForWriting.close()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
        }

        // Turn 1 completes normally.
        let turn1 = #"{"type":"user","message":{"role":"user","content":"Turn 1"}}"# + "\n"
            + #"{"type":"assistant","uuid":"u-turn1","message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"Done 1"}]}}"# + "\n"
        try turn1.write(to: transcript, atomically: true, encoding: .utf8)
        try runStop()

        // Turn 2 stops before its final end_turn record is flushed to disk.
        let turn2Lagging = turn1
            + #"{"type":"user","message":{"role":"user","content":"Turn 2"}}"# + "\n"
            + #"{"type":"assistant","uuid":"u-turn2-tool","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","name":"Bash"}]}}"# + "\n"
            + #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"x","content":"ok"}]}}"# + "\n"
        try turn2Lagging.write(to: transcript, atomically: true, encoding: .utf8)
        try runStop()

        let files = try FileManager.default.contentsOfDirectory(
            at: signals, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        try #require(files.count == 2)
        let alerts = try files
            .map { try #require(DevReadyAlert.parse(from: Data(contentsOf: $0))) }
            .sorted { ($0.createdAt ?? 0) < ($1.createdAt ?? 0) }
        #expect(alerts[0].eventId == "u-turn1")
        #expect(alerts[1].eventId == nil)

        // Turn 2 120s later must NOT be suppressed as a duplicate of Turn 1.
        var dedup = DevReadyDedup()
        let now = Date()
        #expect(dedup.shouldSuppress(alerts[0], origin: "signal", now: now) == false)
        #expect(dedup.shouldSuppress(alerts[1], origin: "signal", now: now.addingTimeInterval(120)) == false)
    }

    @Test("T3 MCP approval sanitizes raw tool names even when metadata is nil and resolves store states")
    func nilMetadataSanitizationAndResolveState() throws {
        let raw = DevReadyAlert(title: provenance, agent: "codex",
                                bundleId: T3ThreadMetadata.hostBundleID, kind: .waiting,
                                message: "mcp__t3_code__t3_thread_send", sessionId: "missing-session",
                                toolName: "mcp__t3_code__t3_thread_send", turnId: "native-turn")
        let sanitized = raw.named(using: nil)
        #expect(sanitized.displayTitle == "Codex")
        #expect(sanitized.questionText == "Review the tool request in T3 Code")

        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite")
        #expect(T3ThreadMetadata.resolveState(sessionID: "missing-session", agent: .codex, database: missing) == .unavailable)
        try withT3Store { url, _ in
            #expect(T3ThreadMetadata.resolveState(sessionID: "not-yet-projected", agent: .codex, database: url) == .notFound)
            if case .found(let meta) = T3ThreadMetadata.resolveState(sessionID: "provider-id", agent: .codex, database: url) {
                #expect(meta.title == task)
            } else {
                Issue.record("expected .found for existing T3 provider session")
            }
        }
    }

    @Test("a three-source Cursor turn (Cursor hook, Claude hook, cursordb) shows only once in any order")
    func threeSourceCursorTurnDedup() {
        let cursorHost = "com.todesktop.230313mzl4w4u92"
        let now = Date()
        let cursor = DevReadyAlert(title: "bid", agent: "cursor", bundleId: cursorHost,
                                   sessionId: "s", eventId: "generation")
        let claude = DevReadyAlert(title: "bid", agent: "claude-code", bundleId: cursorHost,
                                   sessionId: "s", eventId: "uuid")
        let db = DevReadyAlert(title: "bid", agent: "cursor", bundleId: cursorHost,
                               sessionId: "s")

        var orderA = DevReadyDedup()
        #expect(orderA.shouldSuppress(cursor, origin: "signal", now: now) == false)
        #expect(orderA.shouldSuppress(claude, origin: "signal", now: now.addingTimeInterval(1)) == true)
        #expect(orderA.shouldSuppress(db, origin: "cursordb", now: now.addingTimeInterval(4)) == true)

        var orderB = DevReadyDedup()
        #expect(orderB.shouldSuppress(db, origin: "cursordb", now: now) == false)
        #expect(orderB.shouldSuppress(cursor, origin: "signal", now: now.addingTimeInterval(1)) == true)
        #expect(orderB.shouldSuppress(claude, origin: "signal", now: now.addingTimeInterval(2)) == true)

        var orderC = DevReadyDedup()
        #expect(orderC.shouldSuppress(claude, origin: "signal", now: now) == false)
        #expect(orderC.shouldSuppress(cursor, origin: "signal", now: now.addingTimeInterval(1)) == true)
        #expect(orderC.shouldSuppress(db, origin: "cursordb", now: now.addingTimeInterval(4)) == true)
    }

    @Test("repeated completions in one delegated thread fold while distinct children stay separate")
    func delegatedThreadFolding() {
        let meta = T3ThreadMetadata(threadID: threadID, title: task, isSubagent: true)
        let first = DevReadyAlert(title: "x", agent: "codex", createdAt: 1, sessionId: "n", eventId: "t1").named(using: meta)
        let second = DevReadyAlert(title: "x", agent: "codex", createdAt: 2, sessionId: "n", eventId: "t2").named(using: meta)
        #expect(first.completionGroupKey != nil)
        #expect(first.completionGroupKey == second.completionGroupKey)

        let waiting = DevReadyAlert(title: "x", agent: "codex", kind: .waiting, createdAt: 1, sessionId: "n").named(using: meta)
        #expect(waiting.isSameSession(as: second))

        let childOne = DevReadyAlert(title: task, agent: "codex", createdAt: 1, sessionId: "parent", subagentId: "child-1")
        let childTwo = DevReadyAlert(title: task, agent: "codex", createdAt: 2, sessionId: "parent", subagentId: "child-2")
        let parent = DevReadyAlert(title: task, agent: "codex", createdAt: 3, sessionId: "parent")
        #expect(childOne.completionGroupKey != childTwo.completionGroupKey)
        #expect(childOne.completionGroupKey != parent.completionGroupKey)
    }

    @Test("follow-up reminders bypass dedup, keep reminder wording, and preserve task context")
    func followUpRemindersSurviveDedupAndNaming() throws {
        let meta = T3ThreadMetadata(threadID: threadID, title: task, isSubagent: true)
        var dedup = DevReadyDedup()
        let now = Date()

        let finished = DevReadyAlert(title: task, subtitle: "finished · main", agent: "codex",
                                     createdAt: 1, sessionId: "s", eventId: "t1").named(using: meta)
        let finishedReminder = FollowUpReminder.makeReminder(from: finished).named(using: meta)
        #expect(finishedReminder.title == FollowUpReminder.title(for: .finished))
        #expect(finishedReminder.subtitle?.contains(task) == true)
        #expect(dedup.shouldSuppress(finished, origin: "signal", now: now) == false)
        #expect(dedup.shouldSuppress(finishedReminder, origin: "followup", now: now.addingTimeInterval(300)) == false)
        #expect(dedup.shouldSuppress(finishedReminder, origin: "followup", now: now.addingTimeInterval(301)) == true)

        let waiting = DevReadyAlert(title: task, subtitle: "waiting · main", agent: "codex",
                                    kind: .waiting, message: "Approve?", createdAt: 2,
                                    sessionId: "s2", deliverySpec: "decision", requestId: "r1").named(using: meta)
        let waitingReminder = FollowUpReminder.makeReminder(from: waiting).named(using: meta)
        #expect(waitingReminder.title == "Still waiting on you")
        #expect(waitingReminder.subtitle?.contains(task) == true)
        #expect(waitingReminder.requestId == "r1")
        #expect(dedup.shouldSuppress(waiting, origin: "signal", now: now) == false)
        #expect(dedup.shouldSuppress(waitingReminder, origin: "followup", now: now.addingTimeInterval(300)) == false)

        // Screen-locked replay: an alert held while quiet returns via reminder cleanly.
        var reminderQueue = FollowUpReminder()
        reminderQueue.recordUnattended(id: finished.id, kind: finished.kind, at: now)
        let due = reminderQueue.due(now: now.addingTimeInterval(300), delay: 300)
        #expect(due.map(\.id) == [finished.id])
    }

    @MainActor
    @Test("delayed T3 MCP approval survives past 3 polls, fails open on unavailable store, and drops on timeout")
    func t3ApprovalPollingLifecycle() async throws {
        // 1. Delayed projection (including a prior .resolved row on polls 1-2,
        //    then .absent on 3-4, then .pending on 5th poll past old 3-poll cutoff).
        var pollCount = 0
        var shownWatch: Bool?
        var droppedReason: String?
        NotchController.pollT3Approval(
            attempts: 6, interval: 0.01, isCancelled: { false },
            check: {
                pollCount += 1
                if pollCount <= 2 { return .resolved }
                return pollCount >= 5 ? .pending : .absent
            },
            onShow: { shownWatch = $0 },
            onDrop: { droppedReason = $0 }
        )
        for _ in 0..<40 where shownWatch == nil && droppedReason == nil {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(shownWatch == true)
        #expect(droppedReason == nil)
        #expect(pollCount == 5)

        // 2. Storage unavailable fails open immediately without suppressing.
        var unavailableShown: Bool?
        NotchController.pollT3Approval(
            attempts: 6, interval: 0.01, isCancelled: { false },
            check: { .unavailable },
            onShow: { unavailableShown = $0 },
            onDrop: { _ in Issue.record("unavailable storage must not drop approval") }
        )
        for _ in 0..<20 where unavailableShown == nil {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(unavailableShown == false)

        // 3. Timeout drops cleanly and forget() allows a genuine later replay.
        var timeoutReason: String?
        NotchController.pollT3Approval(
            attempts: 2, interval: 0.01, isCancelled: { false },
            check: { .absent },
            onShow: { _ in Issue.record("absent approval should not show") },
            onDrop: { timeoutReason = $0 }
        )
        for _ in 0..<20 where timeoutReason == nil {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(timeoutReason == "timeout")

        var dedup = DevReadyDedup()
        let slowApproval = DevReadyAlert(id: "slow-1", title: task, agent: "codex",
                                         bundleId: T3ThreadMetadata.hostBundleID, kind: .waiting,
                                         message: "mcp__t3_code__t3_thread_send", sessionId: "s",
                                         eventId: "tool-1", toolName: "mcp__t3_code__t3_thread_send")
        #expect(dedup.shouldSuppress(slowApproval, origin: "signal") == false)
        dedup.forget(id: slowApproval.id)
        var replay = slowApproval
        replay.id = "slow-2"
        #expect(dedup.shouldSuppress(replay, origin: "signal") == false)
    }

    @Test("the bundled Codex hook delivers a durable title and a repeatable turn identity")
    func bundledCodexHook() async throws {
        let hook = try #require(Bundle.main.resourceURL?
            .appendingPathComponent("Scripts/codex-notify.sh"))
        #expect(FileManager.default.isExecutableFile(atPath: hook.path))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let worktree = directory.appendingPathComponent(generatedWorktree)
        let signals = directory.appendingPathComponent(".notchpill/signals")
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = directory.appendingPathComponent("session_index.jsonl")
        try JSONSerialization.data(withJSONObject: ["id": "provider-id", "thread_name": task])
            .write(to: index)
        let rollout = directory.appendingPathComponent("rollout.jsonl")
        let userMessage = try JSONSerialization.data(withJSONObject: [
            "type": "event_msg", "payload": ["type": "user_message", "message": followUp]
        ])
        var rolloutData = userMessage
        rolloutData.append(0x0A)
        rolloutData.append(Data(#"{"type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-1"}}"#.utf8))
        try rolloutData.write(to: rollout)

        func runHook() throws {
            let stdin = Pipe()
            let process = Process()
            process.executableURL = hook
            process.environment = ["HOME": directory.path, "CODEX_HOME": directory.path,
                                   "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
            process.standardInput = stdin
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            let payload = try JSONSerialization.data(withJSONObject: [
                "hook_event_name": "Stop", "cwd": worktree.path, "session_id": "provider-id",
                "transcript_path": rollout.path
            ])
            try process.run()
            try stdin.fileHandleForWriting.write(contentsOf: payload)
            try stdin.fileHandleForWriting.close()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
        }

        try runHook()
        try runHook()
        var files: [URL] = []
        for _ in 0..<80 {
            files = (try? FileManager.default.contentsOfDirectory(
                at: signals, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
            if files.count == 2 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        try #require(files.count == 2)
        let alerts = try files.map { try #require(DevReadyAlert.parse(from: Data(contentsOf: $0))) }
        #expect(alerts.allSatisfy { $0.title == task && $0.eventId == "turn-1" })
        #expect(alerts[0].id != alerts[1].id)
        var dedup = DevReadyDedup()
        #expect(dedup.shouldSuppress(alerts[0], origin: "signal") == false)
        #expect(dedup.shouldSuppress(alerts[1], origin: "signal") == true)
    }

    @Test("only the matching pending T3 request proves an MCP approval is actionable")
    func approvalTracksRequestLifecycle() throws {
        try withT3Store { url, execute in
            let metadata = try #require(T3ThreadMetadata.resolve(sessionID: "provider-id", agent: .codex, database: url))
            for tool in ["mcp__t3_code__t3_thread_send", "mcp__t3_code__t3_thread_read"] {
                let raw = DevReadyAlert(title: provenance, agent: "codex",
                                        bundleId: T3ThreadMetadata.hostBundleID, kind: .waiting,
                                        message: tool, sessionId: "provider-id", toolName: tool, turnId: "native-turn")
                #expect(raw.isT3MCPApproval)
                #expect(raw.named(using: metadata).displayTitle == task)
                #expect(raw.named(using: metadata).questionText == "Review the tool request in T3 Code")
                var terminalAlert = raw
                terminalAlert.bundleId = "com.apple.Terminal"
                #expect(!terminalAlert.isT3MCPApproval)
                var stale = raw
                stale.createdAt = 1
                #expect(DevReadyProvider.alertForDelivery(stale, now: Date(timeIntervalSince1970: 301)) != nil)
                #expect(DevReadyProvider.alertForDelivery(stale, now: Date(timeIntervalSince1970: 302)) == nil)
            }
            #expect(metadata.pendingMCPApproval(turnID: "native-turn", receivedAt: nil, database: url) == false)
            try execute("""
                INSERT INTO orchestration_v2_projection_runtime_requests VALUES
                    ('app-turn', '\(threadID)', 'mcp-elicitation', 'pending', '2026-12-25T00:00:00.000Z');
                """)
            #expect(metadata.pendingMCPApproval(turnID: "other-turn", receivedAt: nil, database: url) == false)
            #expect(metadata.pendingMCPApproval(turnID: "native-turn", receivedAt: 1_900_000_000, database: url) == false)
            #expect(metadata.pendingMCPApproval(turnID: "native-turn", receivedAt: nil, database: url) == true)
            try execute("UPDATE orchestration_v2_projection_runtime_requests SET status = 'resolved'")
            #expect(metadata.pendingMCPApproval(turnID: "native-turn", receivedAt: nil, database: url) == false)
            let shell = DevReadyAlert(title: "Codex needs your approval", agent: "codex",
                                      kind: .waiting, message: "ls", toolName: "Bash")
            #expect(!shell.isT3MCPApproval)
            #expect(shell.named(using: metadata).questionText == "ls")
        }
    }

    @Test("duplicate hook, notification transport and transcript produce one completion")
    func repeatedEventSurvivesOnlyOnce() throws {
        let tail = #"{"timestamp":"2026-12-25T00:00:00.470Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-1"}}"#
        let completion = AgentTranscriptProvider.completion(in: tail, isCodex: true)
        let observedID = try #require(completion.id)
        #expect(completion.timestamp != nil)
        let signal = DevReadyAlert(id: "signal-id", title: followUp, source: "T3CodeNightly",
                                   agent: "codex", sessionId: "provider-id", eventId: "turn-1")
        let duplicatedHook = DevReadyAlert(title: followUp, agent: "codex",
                                          sessionId: "provider-id", eventId: "turn-1")
        let transcript = DevReadyAlert(title: generatedWorktree, source: "Codex",
                                       agent: "codex", sessionId: "provider-id", eventId: observedID)
        var dedup = DevReadyDedup()
        #expect(dedup.shouldSuppress(signal, origin: "signal") == false)
        #expect(dedup.shouldSuppress(signal, origin: "signal") == true)
        #expect(dedup.shouldSuppress(duplicatedHook, origin: "signal") == true)
        #expect(dedup.shouldSuppress(transcript, origin: "transcript") == true)
        var next = duplicatedHook
        next.id = "next-signal"
        next.eventId = "turn-2"
        #expect(dedup.shouldSuppress(next, origin: "signal") == false)
        next.id = "separate-child"
        next.eventId = "turn-1"
        next.subagentId = "child-2"
        #expect(dedup.shouldSuppress(next, origin: "signal") == false)
    }

    @MainActor
    @Test("a replayed question cannot rearm a timer and a child cannot retire a parent question")
    func waitingLifecycle() {
        var dedup = DevReadyDedup()
        let question = DevReadyAlert(title: task, agent: "claude-code", kind: .waiting,
                                     message: "Proceed?", createdAt: 2, sessionId: "parent", requestId: "request-1")
        var next = question
        next.id = "new-question"
        next.requestId = "request-2"
        next.createdAt = 3
        #expect(dedup.shouldSuppress(question) == false)
        #expect(dedup.shouldSuppress(question) == true)
        #expect(dedup.shouldSuppress(next) == false)
        let state = NotchState()
        state.enqueueWaiting(question)
        state.enqueueWaiting(next)
        state.enqueueDevReady([
            DevReadyAlert(title: "Review", agent: "claude-code", createdAt: 4,
                          sessionId: "parent", eventId: "child-turn", subagentId: "child"),
            DevReadyAlert(title: task, agent: "claude-code", createdAt: 1,
                          sessionId: "parent", eventId: "old-parent-turn")
        ])
        #expect(state.questionOnScreen?.id == next.id)
        state.enqueueDevReady([DevReadyAlert(title: task, agent: "claude-code", createdAt: 5,
                                             sessionId: "parent", eventId: "new-parent-turn")])
        #expect(state.questionOnScreen == nil)
    }

    @MainActor
    @Test("an arrival during exit cancels the departing stack and reverses the reveal")
    func newBurstInterruptsExit() {
        let state = NotchState()
        let departing = DevReadyAlert(id: "departing", title: task, agent: "codex")
        state.enqueueDevReady([departing])
        state.beginDevReadyDismissal()
        state.removeDevReady(id: departing.id)
        #expect(state.renderedDevReadyAlerts.map(\.id) == [departing.id])
        let arriving = DevReadyAlert(id: "arriving", title: task, agent: "codex")
        state.enqueueDevReady([arriving])
        #expect(state.renderedDevReadyAlerts.map(\.id) == [arriving.id])
        #expect(state.devReadyPresentation == 1)
        #expect(!state.isDismissingDevReady)
    }

    @MainActor
    @Test("the AppKit-hosted stack grows and clears wrapped rows in normal and reduced motion",
          arguments: [false, true])
    func offscreenStack(reduceMotion: Bool) throws {
        let state = NotchState()
        let host = NSHostingView(rootView: StackFixture(state: state, reduceMotion: reduceMotion))
        let size = NSSize(width: 800, height: 420)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.setFrameSize(size)
        defer { window.close() }

        func snapshot() throws -> NSBitmapImageRep {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            return bitmap
        }
        func marks(in image: NSBitmapImageRep) -> Int {
            var count = 0
            var previous = false
            for y in 0..<image.pixelsHigh {
                // The left status dots are green or amber. The stack header
                // also has an icon in this gutter, so include it in the count.
                let scale = Double(image.pixelsWide) / size.width
                let found = (Int(10 * scale)..<Int(35 * scale)).contains { x in
                    guard let pixel = image.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return false }
                    return pixel.greenComponent > 0.40 && pixel.greenComponent > pixel.blueComponent * 1.15
                }
                if found && !previous { count += 1 }
                previous = found
            }
            return count
        }

        let one = DevReadyAlert(id: "one",
                                title: "Fix subagent notification titles, completion identity, and stacked rows",
                                agent: "codex", createdAt: 2, sessionId: "one")
        let two = DevReadyAlert(id: "two",
                                title: "Exercise the stack with two independently completed agent tasks",
                                agent: "codex", createdAt: 1, sessionId: "two")
        let waiting = DevReadyAlert(id: "waiting", title: task + " in a separate approval flow",
                                    agent: "codex", kind: .waiting,
                                    message: "Review the proposed tool invocation in T3 Code before continuing.",
                                    createdAt: 3, sessionId: "waiting", titleLines: 4)
        state.enqueueDevReady([one])
        RunLoop.main.run(until: Date().addingTimeInterval(0.26))
        let before = marks(in: try snapshot())
        state.enqueueDevReady([two])
        state.enqueueWaiting(waiting)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        _ = try snapshot()
        RunLoop.main.run(until: Date().addingTimeInterval(0.32))
        let image = try snapshot()
        if let folder = ProcessInfo.processInfo.environment["NOTCHPILL_VISUAL_FIXTURE_DIR"],
           let data = image.representation(using: .png, properties: [:]) {
            let path = URL(fileURLWithPath: folder, isDirectory: true)
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            try data.write(to: path.appendingPathComponent("stack-reduce-motion-\(reduceMotion).png"))
        }
        let stacked = marks(in: image)
        #expect(before == 1)
        #expect(stacked >= 3)
        #expect(DevReadyAlert.focusOrdered(state.devReadyAlerts).map(\.id) == ["waiting", "one", "two"])
        state.removeDevReady(id: "waiting")
        state.removeDevReady(id: "two")
        RunLoop.main.run(until: Date().addingTimeInterval(0.32))
        #expect(marks(in: try snapshot()) == before)
    }
}

private struct StackFixture: View {
    @ObservedObject var state: NotchState
    let reduceMotion: Bool

    var body: some View {
        let alerts = state.devReadyAlerts
        let metrics = VisualFixtureHarness.Display.builtIn.metrics
        let layout = NotchContentLayout.waitingLayout(metrics: metrics, alerts: alerts, answerEnabled: false)
        let height = NotchContentLayout.surfaceContentHeight(metrics: metrics, surfaceSize: layout.size)
        DevReadyPeekListView(alerts: alerts, actions: .noop,
                             maxScrollHeight: NotchContentLayout.peekViewportHeight(contentHeight: height, rowCount: alerts.count),
                             titleLines: NotchContentLayout.peekTitleLayout(metrics: metrics, alerts: alerts, answerEnabled: false).lines,
                             reduceMotion: reduceMotion)
            .frame(width: layout.size.width, height: height, alignment: .topLeading)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(.black)
    }
}
