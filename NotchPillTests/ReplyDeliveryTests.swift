import Foundation
import Testing
@testable import NotchPill

/// A file in this checkout, found from where the tests were compiled.
func repositoryFile(_ path: String) -> URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent(path)
}

private let terminal = "com.apple.Terminal"
private let iTerm = "com.googlecode.iterm2"
private let cmux = "com.cmuxterm.app"
private let warp = "dev.warp.Warp-Stable"
private let cursor = "com.todesktop.230313mzl4w4u92"

private let started = "Sun Dec 27 03:36:09 2026"
private let socket = "/private/tmp/tmux-501/work"

private func origin(tmux: Bool = false, cmuxSurface: String? = nil) -> AgentOrigin {
    AgentOrigin(pid: 42, started: started, tmuxSocket: tmux ? socket : nil,
                tmuxPane: tmux ? "%3" : nil, cmuxSurface: cmuxSurface)
}

/// A pretend Mac: one agent on ttys003, one front window, and a log of what was
/// done to them.
@MainActor
private final class FakeDesktop {
    var front: String? = "com.apple.Safari"
    /// What `ps` says about the agent.
    var agent: String? = "\(started) S+ ttys003"
    var selectedSession = "/dev/ttys003"
    var host: String? = cmux
    var clipboard: TerminalReplyInjector.ClipboardContents = [["public.png": Data([1, 2, 3])]]
    var version = 1
    var focusable = true
    /// tmux answers by command name; nil is a failure.
    var tmuxAnswers: [String: String?] = ["#{pane_tty}": "/dev/ttys003\n", "#{pane_in_mode}": "0\n"]
    /// Overrides for a script holding this text.
    var scripts: [(contains: String, result: TerminalScriptResult)] = []
    var log: [String] = []
    /// Runs as a step happens, to change something at that moment.
    var on: [String: () -> Void] = [:]

    private func note(_ step: String) { log.append(step); on[step]?() }

    var effects: TerminalReplyInjector.Effects {
        var fx = TerminalReplyInjector.Effects()
        fx.frontmost = { self.front }
        fx.activate = { app in if self.focusable { self.front = app }; self.note("activate \(app)") }
        fx.clipboard = { let was = self.clipboard; self.on["read clipboard"]?(); return was }
        fx.clipboardVersion = { self.version }
        fx.setClipboard = { text in
            self.clipboard = [["text": Data(text.utf8)]]; self.version += 1; self.note("copy")
        }
        fx.restoreClipboard = { self.clipboard = $0; self.version += 1; self.note("restore") }
        fx.pressPaste = { self.note("paste") }
        fx.type = { self.note("type \($0)") }
        fx.pressReturn = { self.note("return") }
        fx.sleep = { _ in self.on["sleep"]?() }
        fx.process = { _ in self.agent }
        fx.hostApp = { _ in self.host }
        fx.tmux = { arguments, input in
            #expect(arguments.starts(with: ["-S", socket]))
            let command = arguments.dropFirst(2).joined(separator: " ")
            self.note("tmux " + command + (input.map { " <" + String(decoding: $0, as: UTF8.self) } ?? ""))
            if let key = self.tmuxAnswers.keys.first(where: { command.contains($0) }) { return self.tmuxAnswers[key]! }
            return ""
        }
        fx.script = { source in
            if let match = self.scripts.first(where: { source.contains($0.contains) }) { return match.result }
            if source.contains("to return ") {
                self.on["front session"]?()
                return .value(self.selectedSession)
            }
            if source.contains("return id of cmuxTerminal") { return .value("T1") }
            self.log.append("script")
            return .value("true")
        }
        return fx
    }

    func deliver(_ text: String = "yes", to bundleId: String = terminal, delivery: TerminalReplyInjector.Delivery = .keystrokes,
                 appendReturn: Bool = true, returnFocus: Bool = false,
                 origin: AgentOrigin? = origin()) async -> ReplyError? {
        await TerminalReplyInjector.deliver(text: text, bundleId: bundleId, appendReturn: appendReturn,
                                            delivery: delivery, returnFocus: returnFocus,
                                            origin: origin, isAgentsOwnApp: bundleId == cursor, effects: effects)
    }

    /// Nothing reached any app.
    var untouched: Bool {
        !log.contains { $0.hasPrefix("type") || $0 == "paste" || $0 == "return" || $0 == "script"
            || $0.contains("send-keys") || $0.contains("paste-buffer") }
    }
}

@Suite("Is it still the same agent")
struct AgentPresenceTests {
    @Test func theAgentInFront() {
        #expect(origin().presence(in: "Sun Dec 27 03:36:09 2026     S+   ttys003\n") == .present(tty: "/dev/ttys003"))
    }

    @Test func anAgentWithoutATerminal() {
        #expect(origin().presence(in: "\(started) Ss ??") == .present(tty: nil))
    }

    @Test(arguments: [
        nil, "", "garbage",
        "Sun Dec 27 03:36:10 2026 S+ ttys003",  // the id now belongs to another process
        "Sun Dec 27 03:36:09 2026 T ttys003",   // stopped: the shell would run the reply
        "Sun Dec 27 03:36:09 2026 Z+ ttys003",
    ])
    func otherwiseItIsGone(output: String?) {
        #expect(origin().presence(in: output) == .gone)
    }

    /// Runs the AppleScript check for real, with a stand-in for `ps`' answer about
    /// this process where the test run has no terminal of its own.
    @MainActor @Test func theScriptCheckAgreesWithThisOne() async throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        let output = try #require(await TerminalReplyInjector.Effects().process(pid))
        let me = AgentOrigin(pid: pid, started: output.split(whereSeparator: \.isWhitespace).prefix(5).joined(separator: " "))
        func check(_ origin: AgentOrigin, answer: String? = nil) async -> TerminalScriptResult {
            var handler = origin.presenceHandler
            if let answer {
                let ps = "/usr/bin/env " + AgentOrigin.processArguments(pid: pid).joined(separator: " ")
                #expect(handler.contains(ps))
                handler = handler.replacingOccurrences(of: ps, with: "echo '\(answer)'")
            }
            return await TerminalScriptResult.run(handler + "return my agentIsThere()")
        }
        for answer in ["\(me.started) S+ ttys003", "\(me.started) T ttys003", "\(me.started) Z+ ttys003",
                       "\(started) S+ ttys003", ""] {
            let expected = me.presence(in: answer) != .gone
            #expect(await check(me, answer: answer) == .value(expected ? "true" : "false"))
        }
        // Real `ps`, whether or not this run is in the foreground of a terminal.
        let foreground = output.split(whereSeparator: \.isWhitespace)[5].contains("+")
        #expect(await check(me) == .value(foreground ? "true" : "false"))
        #expect(await check(AgentOrigin(pid: pid, started: "x'; true; '")) == .value("false"))
    }

    @MainActor @Test func thisProcessIsFoundWithRealPs() async throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        let effects = TerminalReplyInjector.Effects()
        let output = try #require(await effects.process(pid))
        let words = output.split(whereSeparator: \.isWhitespace).map(String.init)
        #expect(words.count == 7)
        let me = AgentOrigin(pid: pid, started: words.prefix(5).joined(separator: " "))
        // Whether tests own a terminal depends on how they were started.
        if words.last == "??" { #expect(me.presence(in: output) == .present(tty: nil)) }
    }
}

@MainActor
@Suite("Finding the exact session")
struct TerminalSessionTargetTests {
    private func resolve(_ bundleId: String, _ origin: AgentOrigin?,
                         _ desktop: FakeDesktop? = nil) async -> Result<TerminalSessionTarget, ReplyError> {
        await TerminalSessionTarget.resolve(bundleId: bundleId, origin: origin, isAgentsOwnApp: bundleId == cursor,
                                            effects: (desktop ?? FakeDesktop()).effects)
    }

    @Test func terminalAndITermUseTheAgentsTTY() async {
        for app in [terminal, iTerm] {
            #expect(await resolve(app, origin()) == .success(.tty(bundleId: app, tty: "/dev/ttys003")))
        }
    }

    @Test func withoutAnOriginATerminalIsRefused() async {
        for app in [terminal, iTerm, cmux, warp, "com.mitchellh.ghostty", "com.microsoft.VSCode"] {
            #expect(await resolve(app, nil) == .failure(.sessionNotFound))
        }
        #expect(await resolve(warp, origin()) == .success(.app))
        #expect(await resolve(cursor, nil) == .success(.app))
    }

    @Test func aReplacedAgentIsRefusedInEveryApp() async {
        let desktop = FakeDesktop()
        desktop.agent = "Sun Dec 27 04:00:00 2026 S+ ttys003"
        for app in [terminal, iTerm, cmux, warp] {
            #expect(await resolve(app, origin(tmux: true, cmuxSurface: "T1"), desktop) == .failure(.sessionNotFound))
        }
    }

    @Test func cmuxNeedsItsOwnIdAndToHostTheAgent() async {
        #expect(await resolve(cmux, origin(cmuxSurface: "T1")) == .success(.cmux(terminalId: "T1")))
        #expect(await resolve(cmux, origin()) == .failure(.sessionNotFound))
        let elsewhere = FakeDesktop()
        elsewhere.host = terminal
        #expect(await resolve(cmux, origin(cmuxSurface: "T1"), elsewhere) == .failure(.sessionNotFound))
        let closed = FakeDesktop()
        closed.scripts = [("return id of cmuxTerminal", .value(""))]
        #expect(await resolve(cmux, origin(cmuxSurface: "T1"), closed) == .failure(.sessionNotFound))
    }

    @Test func aTmuxPaneIsUsedInAnyApp() async {
        for app in [terminal, cmux, warp] {
            #expect(await resolve(app, origin(tmux: true)) == .success(.tmux(socket: socket, paneId: "%3")))
        }
    }

    @Test func inheritedTmuxVariablesAreIgnored() async {
        let desktop = FakeDesktop()
        desktop.tmuxAnswers["#{pane_tty}"] = "/dev/ttys009\n"
        #expect(await resolve(terminal, origin(tmux: true), desktop)
            == .success(.tty(bundleId: terminal, tty: "/dev/ttys003")))
        desktop.tmuxAnswers["#{pane_tty}"] = .some(nil)
        #expect(await resolve(terminal, origin(tmux: true), desktop) == .failure(.sessionNotFound))
    }

    @Test func aRefusedPermissionIsReportedAsThat() async {
        let desktop = FakeDesktop()
        desktop.scripts = [("return id of cmuxTerminal", .denied)]
        #expect(await resolve(cmux, origin(cmuxSurface: "T1"), desktop) == .failure(.automationDenied))
    }
}

@MainActor
@Suite("Delivering a reply")
struct ReplyDeliveryTests {
    private let desktop = FakeDesktop()

    @Test func aPastedReplyGoesStraightIn() async {
        #expect(await desktop.deliver(delivery: .paste) == nil)
        #expect(desktop.log == ["script"])
        #expect(desktop.front == "com.apple.Safari")
    }

    /// The permission question can sit there for as long as the agent takes to quit.
    @Test func theScriptItselfLooksForTheAgentBeforeWriting() async throws {
        let targets: [(TerminalSessionTarget, String)] = [
            (.cmux(terminalId: "T1"), "input text"), (.tty(bundleId: terminal, tty: "/dev/ttys003"), "do script"),
            (.tty(bundleId: iTerm, tty: "/dev/ttys003"), "write text"),
        ]
        for (target, write) in targets {
            var source = ""
            let outcome = await TerminalDirectDelivery.send(text: "yes", to: target, from: origin(), appendReturn: true) {
                source = $0
                return .value("gone")
            }
            #expect(outcome == .failed(.sessionNotFound))
            #expect(source.hasPrefix("on agentIsThere()"))
            let check = try #require(source.range(of: "if not my agentIsThere() then return \"gone\""))
            let next = source[check.upperBound...].split(separator: "\n").first.map(String.init) ?? ""
            #expect(next.contains(write))
            #expect(source.components(separatedBy: write).count == 2)
        }
    }

    @Test func aBrokenDirectSendIsNotTriedTwice() async {
        desktop.scripts = [("do script", .failed)]
        #expect(await desktop.deliver(delivery: .paste) == .deliveryFailed)
        #expect(desktop.untouched)
    }

    @Test func keysAreTypedInTheExactTab() async {
        #expect(await desktop.deliver() == nil)
        #expect(desktop.log == ["script", "activate \(terminal)", "type yes", "return"])
    }

    @Test func nothingIsTypedWhenTheAgentIsGone() async {
        desktop.agent = nil
        for app in [terminal, warp] {
            for delivery in [TerminalReplyInjector.Delivery.paste, .keystrokes] {
                #expect(await desktop.deliver(to: app, delivery: delivery) == .sessionNotFound)
            }
        }
        #expect(desktop.untouched)
    }

    @Test func nothingIsTypedWhenTheAgentQuitsDuringTheSwitch() async {
        desktop.on["activate \(terminal)"] = { self.desktop.agent = nil }
        #expect(await desktop.deliver() == .sessionNotFound)
        #expect(!desktop.log.contains("type yes"))
    }

    /// Asking the terminal for its front tab can take seconds.
    @Test func nothingIsTypedWhenTheAgentQuitsDuringTheTabCheck() async {
        desktop.on["front session"] = { self.desktop.agent = nil }
        #expect(await desktop.deliver() == .sessionNotFound)
        #expect(!desktop.log.contains("type yes"))
    }

    @Test func nothingIsTypedInAnotherTab() async {
        desktop.selectedSession = "/dev/ttys008"
        #expect(await desktop.deliver() == .focusTimeout)
        #expect(!desktop.log.contains("type yes"))
    }

    @Test func nothingIsTypedIfAnotherAppStaysInFront() async {
        desktop.focusable = false
        #expect(await desktop.deliver() == .focusTimeout)
        #expect(!desktop.log.contains("type yes"))
    }

    /// The app is checked after the slower tab check, not before it.
    @Test func anAppSwitchDuringTheTabCheckIsSeen() async {
        desktop.on["front session"] = { self.desktop.front = "com.apple.Safari" }
        #expect(await desktop.deliver() == .focusTimeout)
        #expect(!desktop.log.contains("type yes"))
    }

    @Test func noReturnAfterSwitchingApp() async {
        desktop.on["type yes"] = {
            self.desktop.on["front session"] = { self.desktop.front = "com.apple.Safari" }
        }
        #expect(await desktop.deliver(returnFocus: true) == .focusLostBeforeReturn)
        #expect(!desktop.log.contains("return"))
        #expect(desktop.front == "com.apple.Safari")
    }

    @Test func noReturnAfterSwitchingTab() async {
        desktop.on["type yes"] = { self.desktop.selectedSession = "/dev/ttys008" }
        #expect(await desktop.deliver() == .focusLostBeforeReturn)
        #expect(!desktop.log.contains("return"))
    }

    @Test func noReturnAfterTheAgentQuits() async {
        desktop.on["type yes"] = { self.desktop.agent = nil }
        #expect(await desktop.deliver() == .deliveryFailed)
        #expect(!desktop.log.contains("return"))
    }

    @Test func otherAppsAreCheckedByAppOnly() async {
        #expect(await desktop.deliver(to: cursor, delivery: .paste, origin: nil) == nil)
        #expect(desktop.log == ["activate \(cursor)", "copy", "paste", "return", "restore"])
    }

    @Test func theClipboardComesBackWhateverItHeld() async {
        let before = desktop.clipboard
        #expect(await desktop.deliver(to: warp, delivery: .paste) == nil)
        #expect(desktop.clipboard == before)
    }

    @Test func nothingIsPastedIfFocusMovesWhileTheClipboardIsRead() async {
        desktop.on["read clipboard"] = { self.desktop.front = "com.apple.Safari" }
        let before = desktop.clipboard
        #expect(await desktop.deliver(to: warp, delivery: .paste) == .focusTimeout)
        #expect(desktop.untouched && !desktop.log.contains("copy"))
        #expect(desktop.clipboard == before)
    }

    @Test func aCopyMadeWhileTheClipboardIsReadIsTheOneKept() async {
        let mine: TerminalReplyInjector.ClipboardContents = [["text": Data("mine".utf8)]]
        desktop.on["read clipboard"] = {
            self.desktop.on["read clipboard"] = nil
            self.desktop.clipboard = mine; self.desktop.version += 1
        }
        #expect(await desktop.deliver(to: warp, delivery: .paste) == nil)
        #expect(desktop.log.filter { $0 == "paste" }.count == 1)
        #expect(desktop.clipboard == mine)
    }

    @Test func aFreshCopyIsKept() async {
        desktop.on["return"] = {
            self.desktop.clipboard = [["text": Data("mine".utf8)]]; self.desktop.version += 1
        }
        #expect(await desktop.deliver(to: warp, delivery: .paste) == nil)
        #expect(desktop.clipboard == [["text": Data("mine".utf8)]])
    }

    @Test func focusGoesBackOnlyFromTheTarget() async {
        #expect(await desktop.deliver(returnFocus: true) == nil)
        #expect(desktop.front == "com.apple.Safari")
        desktop.on["return"] = { self.desktop.front = "com.apple.Notes" }
        #expect(await desktop.deliver(returnFocus: true) == nil)
        #expect(desktop.front == "com.apple.Notes")
    }

    @Test func tmuxNeedsNoFocus() async {
        #expect(await desktop.deliver(to: warp, delivery: .paste, origin: origin(tmux: true)) == nil)
        #expect(desktop.log.suffix(3) == [
            "tmux load-buffer -b notchpill-reply - <yes",
            "tmux paste-buffer -p -d -b notchpill-reply -t %3",
            "tmux send-keys -t %3 Enter",
        ])
        #expect(desktop.front == "com.apple.Safari")
    }

    @Test func tmuxLeavesScrollbackFirstAndKeepsATrailingSemicolon() async {
        desktop.tmuxAnswers["#{pane_in_mode}"] = "1\n"
        #expect(await desktop.deliver("ls;", appendReturn: false, origin: origin(tmux: true)) == nil)
        #expect(desktop.log.suffix(2) == ["tmux send-keys -t %3 -X cancel", "tmux send-keys -t %3 -l -- ls\\;"])
    }

    @Test func aFailedTmuxPasteLeavesNoBuffer() async {
        desktop.tmuxAnswers["paste-buffer"] = .some(nil)
        #expect(await desktop.deliver(delivery: .paste, origin: origin(tmux: true)) == .deliveryFailed)
        #expect(desktop.log.last == "tmux delete-buffer -b notchpill-reply")
    }

    @Test func noTmuxReturnAfterTheAgentQuits() async {
        desktop.on["tmux paste-buffer -p -d -b notchpill-reply -t %3"] = { self.desktop.agent = nil }
        #expect(await desktop.deliver(delivery: .paste, origin: origin(tmux: true)) == .deliveryFailed)
        #expect(!desktop.log.contains { $0.contains("Enter") })
    }
}

@Suite("Where an alert came from")
struct AlertOriginTests {
    private func alert(at time: Double?, pid: Int32) -> DevReadyAlert {
        DevReadyAlert(id: "\(pid)", title: "p", bundleId: "app.\(pid)", createdAt: time, agentMessage: "from \(pid)",
                      origin: AgentOrigin(pid: pid, started: started))
    }

    /// Only then may a reply go in without knowing the agent's process.
    @Test func anAgentInAnotherAppsTerminalIsNotThatApp() {
        func own(_ bundleId: String?, _ agent: String?) -> Bool {
            DevReadyAlert(id: "a", title: "p", agent: agent, bundleId: bundleId).isFromItsOwnApp
        }
        #expect(own(cursor, "cursor") && own(cursor, "Composer") && own("com.openai.codex", "codex"))
        for agent in ["claude-code", "codex", "opencode", "amp", "explore", nil] { #expect(!own(cursor, agent)) }
        for agent in ["cursor", "amp", nil] { #expect(!own("com.openai.codex", agent)) }
        // The app's name alone doesn't say which program in it asked.
        #expect(!DevReadyAlert(id: "a", title: "p", source: "Cursor", bundleId: cursor).isFromItsOwnApp)
        for app in [terminal, "com.microsoft.VSCode", nil] { #expect(!own(app, "claude-code") && !own(app, nil)) }
    }

    /// A Cursor sub-agent calls itself "cursor" too, but it is not the open chat.
    @Test func aCursorSubagentIsNotTheApp() {
        let known = DevReadyAlert(id: "a", title: "p", agent: "cursor", bundleId: cursor, subagentId: "child")
        let unnamed = DevReadyAlert(id: "b", title: "p", subtitle: "subagent finished · done", agent: "cursor", bundleId: cursor)
        for alert in [known, unnamed] {
            #expect(!alert.isFromItsOwnApp)
            #expect(!FollowUpReminder.makeReminder(from: alert).isFromItsOwnApp)
        }
    }

    @Test func foldingKeepsTheNewestAgentWithItsMessage() {
        for folded in [alert(at: 1, pid: 1).folding(alert(at: 2, pid: 2)),
                       alert(at: 2, pid: 2).folding(alert(at: 1, pid: 1))] {
            #expect(folded.origin?.pid == 2)
            #expect(folded.bundleId == "app.2")
            #expect(folded.agentMessage == "from 2")
            // The row keeps its place in the stack while its contents move on.
            #expect(folded.stackDate == (folded.id == "1" ? 1 : 2))
        }
    }

    @MainActor @Test func aRowNeverShowsOneAgentsWordsOverAnothersReply() {
        func alert(_ id: String, session: String, subagent: String? = nil, pid: Int32, message: String? = nil,
                   at time: Double) -> DevReadyAlert {
            DevReadyAlert(id: id, title: "p", createdAt: time, sessionId: session, agentMessage: message,
                          subagentId: subagent, origin: AgentOrigin(pid: pid, started: started))
        }
        let state = NotchState()
        state.enqueueDevReady([alert("child", session: "a", subagent: "sub", pid: 1, at: 1),
                               alert("a1", session: "a", pid: 1, message: "old a", at: 2),
                               alert("b", session: "b", pid: 2, at: 3),
                               alert("a2", session: "a", pid: 3, at: 4)])
        func row(_ id: String) -> DevReadyAlert? { state.devReadyAlerts.first { $0.id == id } }
        // Only the same session folds: a2 into a1, with the process it now runs in.
        #expect(state.devReadyAlerts.map(\.id) == ["child", "a1", "b"])
        #expect(row("a1")?.origin?.pid == 3)
        #expect(row("a1")?.agentMessage == nil)

        state.setAgentMessage("new a", forAlert: "a2", session: "a")
        #expect(row("a1")?.agentMessage == "new a")
        #expect(row("child")?.agentMessage == nil)
        // A late lookup for another session must not land on b's row.
        state.setAgentMessage("late c", forAlert: "b", session: "c")
        #expect(row("b")?.agentMessage == nil)
        state.setAgentMessage("from b", forAlert: "b", session: "b")
        #expect(row("b")?.agentMessage == "from b")
        #expect(row("b")?.origin?.pid == 2)
    }

    @Test func aMalformedOriginDoesNotLoseTheAlert() throws {
        let decoded = try JSONDecoder().decode(DevReadyAlert.self, from: Data(#"{"id":"a","title":"t","origin":{"pid":"x"}}"#.utf8))
        #expect(decoded.origin == nil)
    }

    /// Runs the real hook under a stand-in program called `claude`.
    @Test func theHookRecordsItsAgent() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("notchpill-origin-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let state = home.appendingPathComponent(".notchpill")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        // Left readable by an older version.
        let stamp = state.appendingPathComponent(".last-notify").path
        #expect(FileManager.default.createFile(atPath: stamp, contents: Data("0".utf8), attributes: [.posixPermissions: 0o644]))
        let agent = home.appendingPathComponent("claude")
        try Data("#!/bin/bash\n/bin/bash \"$1\" Stop <<< '{\"session_id\":\"s\",\"cwd\":\"/tmp\"}'\necho $$\n".utf8).write(to: agent)
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        // `exec -a` names the process, as a real agent's binary would.
        process.arguments = ["-c", "exec -a claude /bin/bash \"$0\" \"$1\"", agent.path,
                             repositoryFile("Scripts/claude-code-notify.sh").path]
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin",
                               "TMUX": "\(socket),123,0", "TMUX_PANE": "%3", "CMUX_SURFACE_ID": "T1"]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let pid = Int32(String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines))
        process.waitUntilExit()

        let signals = try FileManager.default.contentsOfDirectory(
            at: state.appendingPathComponent("signals"), includingPropertiesForKeys: nil)
        let alert = try JSONDecoder().decode(DevReadyAlert.self, from: Data(contentsOf: #require(signals.first)))
        let found = try #require(alert.origin)
        #expect(found.pid == pid)
        #expect(found.started.split(separator: " ").count == 5)
        #expect(found.tmuxSocket == socket && found.tmuxPane == "%3" && found.cmuxSurface == "T1")
        let mode = try FileManager.default.attributesOfItem(atPath: stamp)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
    }
}

@Suite("Cursor hooks")
struct CursorHookTests {
    /// The question's marker is per chat, and a finished sub-agent reports as
    /// "cursor": both must still be private, and the sub-agent must stay apart.
    @Test func whatTheyWriteIsPrivateAndKeepsSubagentsApart() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("notchpill-cursor-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let state = home.appendingPathComponent(".notchpill")
        // Left readable by an older version.
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o755])
        func mode(_ url: URL) throws -> Int? {
            (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
        }
        func run(_ script: String, _ arguments: [String], _ json: String) throws {
            let process = Process(), input = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = [repositoryFile(script).path] + arguments
            process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin"]
            process.standardInput = input
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            input.fileHandleForWriting.write(Data(json.utf8))
            try input.fileHandleForWriting.close()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
        }
        try run("Scripts/cursor-hooks/notchpill-agent-question.sh", [], #"""
        {"tool_name":"AskQuestion","tool_input":{"prompt":"Which one?"},"conversation_id":"c","generation_id":"g"}
        """#)
        #expect(try mode(state) == 0o700)
        #expect(try mode(state.appendingPathComponent("pending/.recent-question-c")) == 0o600)

        try run("Scripts/deliver-notchpill-pending.sh", ["subagent"], #"""
        {"status":"completed","conversation_id":"c","generation_id":"g","subagent_type":"explore","task":"Look","summary":"Done"}
        """#)
        let signals = try FileManager.default.contentsOfDirectory(
            at: state.appendingPathComponent("signals"), includingPropertiesForKeys: nil)
        #expect(signals.count == 2)
        for signal in signals { #expect(try mode(signal) == 0o600) }
        let alerts = try signals.map { try JSONDecoder().decode(DevReadyAlert.self, from: Data(contentsOf: $0)) }
        #expect(try #require(alerts.first { $0.subtitle == "Which one?" }).isFromItsOwnApp)
        #expect(try !#require(alerts.first { $0.title == "Look" }).isFromItsOwnApp)
    }
}

@Suite("Hooks in someone else's project")
struct ProjectFolderHookTests {
    /// Hooks run in the agent's project folder. Without `-I`, Python loads a
    /// `json.py` it finds there, so opening a project could run its code.
    @Test func aProjectsOwnFilesAreNeverRun() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("notchpill-project-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let project = home.appendingPathComponent("project"), marker = home.appendingPathComponent("ran")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        for module in ["json", "uuid", "time", "pathlib"] {
            try "open('\(marker.path)', 'w').close()\n"
                .write(to: project.appendingPathComponent("\(module).py"), atomically: true, encoding: .utf8)
        }
        func run(_ script: String, _ arguments: [String], _ json: String) throws {
            let process = Process(), input = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = [repositoryFile(script).path] + arguments
            process.currentDirectoryURL = project
            process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
            process.standardInput = input
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            input.fileHandleForWriting.write(Data(json.utf8))
            try input.fileHandleForWriting.close()
            process.waitUntilExit()
        }
        try run("Scripts/notify-notchpill.sh", ["Ready"], "")
        try run("Scripts/claude-code-notify.sh", [],
                #"{"hook_event_name":"Stop","session_id":"s","cwd":"/tmp/p"}"#)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        let signals = try FileManager.default.contentsOfDirectory(
            atPath: home.appendingPathComponent(".notchpill/signals").path)
        #expect(!signals.isEmpty)
    }

    @Test func everyScriptStartsPythonAlone() throws {
        let scripts = try #require(FileManager.default.enumerator(at: repositoryFile("Scripts"), includingPropertiesForKeys: nil))
        var calls = 0
        for case let file as URL in scripts where file.pathExtension == "sh" {
            for line in try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
            where line.contains("python3 -") {
                calls += 1
                #expect(line.contains("python3 -I "), "\(file.lastPathComponent): \(line)")
            }
        }
        #expect(calls > 0)
    }
}

@Suite("Feeding a command")
struct ProcessInputTests {
    @Test func inputArrivesWhole() async throws {
        let input = Data(repeating: 65, count: 300_000)
        let result = try await ProcessRunner.run(executableURL: URL(fileURLWithPath: "/bin/cat"), arguments: [], input: input)
        #expect(result.stdout == input)
    }

    @Test func aCommandThatIgnoresItIsFine() async throws {
        _ = try await ProcessRunner.run(executableURL: URL(fileURLWithPath: "/usr/bin/true"), arguments: [],
                                        input: Data(repeating: 65, count: 300_000))
    }

    @Test func osascriptAnswersThroughStdin() async {
        #expect(await TerminalScriptResult.run("return \"é\" & 1") == .value("é1"))
        #expect(await TerminalScriptResult.run("this is not a script") == .failed)
    }
}

@Suite("Approval hook")
struct ApprovalHookTests {
    private func run(answerId: String) throws -> (output: String, home: URL) {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchpill-hook-\(UUID().uuidString)")
        let bin = home.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        // The hook stays silent unless NotchPill is running.
        #expect(FileManager.default.createFile(atPath: bin.appendingPathComponent("pgrep").path,
                                               contents: Data("#!/bin/sh\nexit 0\n".utf8),
                                               attributes: [.posixPermissions: 0o755]))
        let decisions = home.appendingPathComponent(".notchpill/decisions")
        try FileManager.default.createDirectory(at: decisions, withIntermediateDirectories: true)
        try Data(#"{"requestId":"\#(answerId)","verdict":"allow"}"#.utf8)
            .write(to: decisions.appendingPathComponent("req-1.json"))

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [repositoryFile("Scripts/claude-code-permission.sh").path]
        process.environment = ["HOME": home.path, "PATH": "\(bin.path):/usr/bin:/bin",
                               "NOTCHPILL_APPROVALS": "1", "NOTCHPILL_REQUEST_ID": "req-1",
                               "NOTCHPILL_APPROVAL_TIMEOUT": "2"]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        input.fileHandleForWriting.write(Data(#"""
        {"tool_name":"Bash","tool_input":{"command":"ls"},"cwd":"/tmp/demo","session_id":"s","permission_mode":"default"}
        """#.utf8))
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        return (String(decoding: data, as: UTF8.self), home)
    }

    @Test func obeysAnAnswerToItsOwnRequest() throws {
        let (output, home) = try run(answerId: "req-1")
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(output.contains(#""permissionDecision": "allow""#))
    }

    @Test func ignoresAnAnswerToAnotherRequest() throws {
        let (output, home) = try run(answerId: "req-2")
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(!output.contains("permissionDecision"))
    }

    @Test func whatItWritesIsPrivate() throws {
        let (_, home) = try run(answerId: "req-1")
        defer { try? FileManager.default.removeItem(at: home) }
        func mode(_ url: URL) throws -> Int? {
            (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
        }
        let state = home.appendingPathComponent(".notchpill")
        #expect(try mode(state) == 0o700)
        let signals = try FileManager.default.contentsOfDirectory(
            at: state.appendingPathComponent("signals"), includingPropertiesForKeys: nil)
        #expect(!signals.isEmpty)
        for signal in signals { #expect(try mode(signal) == 0o600) }
    }
}
