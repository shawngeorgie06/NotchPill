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

@Suite("Which terminal the agent is in")
struct AgentTerminalLookupTests {
    private func find(directory: String? = "/one", agent: String? = "claude-code",
                      cwds: [Int32: String], ttys: [Int32: String]) -> AgentTerminalLookup {
        let table = cwds.keys.sorted().map {
            AgentSessionLocator.Entry(pid: $0, ppid: 1, args: "/opt/homebrew/bin/claude")
        }
        return .find(directory: directory, agent: agent, in: table,
                     workingDirectory: { cwds[$0] }, controllingTTY: { ttys[$0] })
    }

    @Test func theAgentInTheDirectory() {
        #expect(find(cwds: [1: "/one", 2: "/two"], ttys: [1: "/dev/ttys1", 2: "/dev/ttys2"])
                == .found(tty: "/dev/ttys1"))
    }

    @Test func helpersOnOneTerminalAreOneAgent() {
        #expect(find(cwds: [1: "/one", 2: "/one"], ttys: [1: "/dev/ttys1", 2: "/dev/ttys1"])
                == .found(tty: "/dev/ttys1"))
    }

    @Test func twoInOneDirectoryIsAGuess() {
        #expect(find(cwds: [1: "/one", 2: "/one"], ttys: [1: "/dev/ttys1", 2: "/dev/ttys2"]) == .ambiguous)
        #expect(find(directory: nil, cwds: [1: "/one", 2: "/two"],
                     ttys: [1: "/dev/ttys1", 2: "/dev/ttys2"]) == .ambiguous)
    }

    @Test func aLoneAgentElsewhereIsOnlyProbable() {
        #expect(find(cwds: [1: "/two"], ttys: [1: "/dev/ttys1"]) == .onlyOne(tty: "/dev/ttys1"))
        #expect(find(cwds: [1: "/two", 2: "/three"],
                     ttys: [1: "/dev/ttys1", 2: "/dev/ttys2"]) == .ambiguous)
    }

    @Test func anAgentWithoutATerminalDoesNotCount() {
        #expect(find(cwds: [1: "/one"], ttys: [:]) == .notRunning)
        #expect(find(cwds: [:], ttys: [:]) == .notRunning)
    }

    @Test func anUnfamiliarAgent() {
        #expect(find(agent: "something-new", cwds: [1: "/one"], ttys: [1: "/dev/ttys1"]) == .unknownAgent)
    }
}

@MainActor
@Suite("Finding the exact session")
struct TerminalSessionTargetTests {
    private func resolve(_ bundleId: String, paneId: String? = nil, _ lookup: AgentTerminalLookup,
                         script: @escaping TerminalSessionTarget.Script = { _ in .value("") },
                         panes: String? = nil) -> Result<TerminalSessionTarget, ReplyError> {
        TerminalSessionTarget.resolve(bundleId: bundleId, paneId: paneId, directory: "/one",
                                      lookup: lookup, script: script, tmux: { _ in panes })
    }

    @Test func terminalAndITermUseTheAgentsTTY() {
        for app in [terminal, iTerm] {
            #expect(resolve(app, .found(tty: "/dev/ttys1"))
                    == .success(.tty(bundleId: app, tty: "/dev/ttys1")))
        }
    }

    @Test func refusesWhenItWouldBeAGuess() {
        for app in [terminal, iTerm, cmux] {
            #expect(resolve(app, .ambiguous, script: { _ in .value("T1") }) == .failure(.sessionNotFound))
            // The tab now holds a shell: a reply would run as a command.
            #expect(resolve(app, .notRunning, script: { _ in .value("T1") }) == .failure(.sessionNotFound))
        }
    }

    @Test func aProbableAgentCountsOnlyInTheSoleSession() {
        #expect(resolve(terminal, .onlyOne(tty: "/dev/ttys1"), script: { _ in .value("/dev/ttys1") })
                == .success(.tty(bundleId: terminal, tty: "/dev/ttys1")))
        #expect(resolve(terminal, .onlyOne(tty: "/dev/ttys1"), script: { _ in .value("/dev/ttys9") })
                == .failure(.sessionNotFound))
        #expect(resolve(terminal, .onlyOne(tty: "/dev/ttys1")) == .failure(.sessionNotFound))
    }

    @Test func aNamedCmuxPaneIsNeverReplacedByAnother() {
        var asked: [String] = []
        let result = resolve(cmux, paneId: "P1", .found(tty: "/dev/ttys1")) { asked.append($0); return .value("") }
        #expect(result == .failure(.sessionNotFound))
        #expect(asked.count == 1)
        #expect(asked[0].contains(#"id of cmuxTerminal is "P1""#))
        #expect(!asked[0].contains("item 1 of everyId"))
        #expect(resolve(cmux, paneId: "P1", .ambiguous, script: { _ in .value("P1") })
                == .success(.cmux(terminalId: "P1")))
    }

    @Test func cmuxLooksAtEverySplit() {
        let script = TerminalSessionTarget.cmuxLocateScript(directory: #"/a"b"#)
        #expect(script.contains("terminals of cmuxTab"))
        #expect(!script.contains("focused terminal"))
        #expect(script.contains(#"working directory of cmuxTerminal is "/a\"b""#))
    }

    @Test func aTmuxPaneIsAddressedDirectly() {
        let panes = "/dev/ttys10 %4\n/dev/ttys1 %3\n"
        for app in [terminal, iTerm, cmux] {
            #expect(resolve(app, .found(tty: "/dev/ttys1"), panes: panes) == .success(.tmux(paneId: "%3")))
        }
        #expect(resolve(terminal, .found(tty: "/dev/ttys7"), panes: panes)
                == .success(.tty(bundleId: terminal, tty: "/dev/ttys7")))
    }

    @Test func aRefusedPermissionIsReportedAsThat() {
        #expect(resolve(cmux, .found(tty: "/dev/ttys1"), script: { _ in .denied }) == .failure(.automationDenied))
        #expect(resolve(cmux, .found(tty: "/dev/ttys1"), script: { _ in .failed }) == .failure(.sessionNotFound))
    }
}

/// Stands in for the Mac: records each step and lets a test move focus.
@MainActor
private final class FakeDesktop {
    var steps: [String] = []
    var front: String? = "com.apple.Safari"
    var frontSession = "/dev/ttys9"
    var clipboard: String? = "old"
    var lookup = AgentTerminalLookup.found(tty: "/dev/ttys1")
    var panes = ""
    var refusesTmux: String?
    var directResult = TerminalScriptResult.value("true")
    var focusResult = TerminalScriptResult.value("true")
    var activates = true
    var afterTyping: () -> Void = {}
    var finished: [ReplyError?] = []

    func effects() -> TerminalReplyInjector.Effects {
        var effects = TerminalReplyInjector.Effects()
        effects.frontmost = { self.front }
        effects.activate = { self.steps.append("activate \($0)"); if self.activates { self.front = $0 } }
        effects.clipboard = { self.clipboard }
        effects.setClipboard = { self.clipboard = $0 }
        effects.pressPaste = { self.steps.append("paste \(self.clipboard ?? "")"); self.afterTyping() }
        effects.type = { self.steps.append("type \($0)"); self.afterTyping() }
        effects.pressReturn = { self.steps.append("return") }
        effects.after = { _, body in body() }
        effects.lookup = { _, _ in self.lookup }
        effects.tmux = { arguments in
            if arguments == TerminalSessionTarget.tmuxListArguments { return self.panes }
            if arguments.first == "display-message" { return "0\n" }
            if arguments.first == self.refusesTmux { return nil }
            self.steps.append(arguments.joined(separator: " "))
            return ""
        }
        effects.script = { source in
            if source.contains("return tty of") { return .value(self.frontSession) }
            if source.contains("do script") || source.contains("write text") {
                self.steps.append("direct"); return self.directResult
            }
            self.steps.append("focus tab")
            if self.focusResult == .value("true") { self.frontSession = "/dev/ttys1" }
            return self.focusResult
        }
        return effects
    }

    func send(_ text: String = "1", to app: String = terminal, appendReturn: Bool = true,
              delivery: TerminalReplyInjector.Delivery) -> ReplyError? {
        TerminalReplyInjector.deliver(text: text, bundleId: app, appendReturn: appendReturn,
                                      delivery: delivery, returnFocus: true, directory: "/one",
                                      agent: "claude-code", paneId: nil, effects: effects(),
                                      completion: { self.finished.append($0) })
    }
}

@MainActor
@Suite("Delivering a reply")
struct ReplyDeliveryTests {
    private let mac = FakeDesktop()

    @Test func aPastedReplyGoesStraightIn() {
        #expect(mac.send("hello", delivery: .paste) == nil)
        #expect(mac.steps == ["direct"])
        #expect(mac.finished == [nil])
    }

    @Test func aBrokenDirectSendIsNotTriedTwice() {
        mac.directResult = .failed
        #expect(mac.send("hello", delivery: .paste) == .deliveryFailed)
        #expect(mac.steps == ["direct"])
        #expect(mac.finished.isEmpty)
    }

    @Test func keysAreTypedInTheExactTab() {
        #expect(mac.send(delivery: .keystrokes) == nil)
        #expect(mac.steps == ["focus tab", "activate \(terminal)", "type 1", "return", "activate com.apple.Safari"])
        #expect(mac.finished == [nil])
        #expect(mac.clipboard == "old")
    }

    @Test func textAScriptCannotCarryIsPastedInTheExactTab() {
        #expect(mac.send("two\nlines", delivery: .paste) == nil)
        #expect(mac.steps == ["focus tab", "activate \(terminal)", "paste two\nlines", "return",
                              "activate com.apple.Safari"])
        #expect(mac.clipboard == "old")
    }

    @Test func nothingIsTypedWhenTheTabIsUncertain() {
        mac.lookup = .ambiguous
        #expect(mac.send(delivery: .keystrokes) == .sessionNotFound)
        mac.lookup = .found(tty: "/dev/ttys1")
        mac.focusResult = .value("false")
        #expect(mac.send(delivery: .keystrokes) == .sessionNotFound)
        mac.focusResult = .denied
        #expect(mac.send(delivery: .keystrokes) == .automationDenied)
        #expect(mac.steps == ["focus tab", "focus tab"])
    }

    @Test func nothingIsTypedIfAnotherAppStaysInFront() {
        mac.activates = false
        #expect(mac.send(delivery: .keystrokes) == nil)
        #expect(mac.finished == [.focusTimeout])
        #expect(!mac.steps.contains("type 1"))
    }

    @Test func noReturnAfterSwitchingApp() {
        mac.afterTyping = { mac.front = "com.apple.finder" }
        #expect(mac.send("two\nlines", delivery: .paste) == nil)
        #expect(mac.finished == [.focusLostBeforeReturn])
        #expect(!mac.steps.contains("return"))
        #expect(mac.clipboard == "old")
        // The user moved on, so they are not pulled back.
        #expect(mac.front == "com.apple.finder")
    }

    @Test func noReturnAfterSwitchingTab() {
        mac.afterTyping = { mac.frontSession = "/dev/ttys9" }
        #expect(mac.send(delivery: .keystrokes) == nil)
        #expect(mac.finished == [.focusLostBeforeReturn])
        #expect(!mac.steps.contains("return"))
    }

    @Test func losingFocusDoesNotMatterWithoutAReturn() {
        mac.afterTyping = { mac.front = "com.apple.finder" }
        #expect(mac.send(appendReturn: false, delivery: .keystrokes) == nil)
        #expect(mac.finished == [nil])
    }

    @Test func otherAppsAreCheckedByAppOnly() {
        #expect(mac.send(to: warp, delivery: .keystrokes) == nil)
        #expect(mac.steps == ["activate \(warp)", "type 1", "return", "activate com.apple.Safari"])
        mac.steps = []
        mac.afterTyping = { mac.front = "com.apple.finder" }
        #expect(mac.send(to: warp, delivery: .keystrokes) == nil)
        #expect(!mac.steps.contains("return"))
    }

    @Test func tmuxNeedsNoFocus() {
        mac.panes = "/dev/ttys1 %3"
        #expect(mac.send(delivery: .keystrokes) == nil)
        #expect(mac.steps == ["send-keys -t %3 -l -- 1", "send-keys -t %3 Enter"])
        mac.steps = []
        #expect(mac.send("a\nb", delivery: .paste) == nil)
        #expect(mac.steps == ["set-buffer -b notchpill-reply -- a\nb",
                              "paste-buffer -p -d -b notchpill-reply -t %3", "send-keys -t %3 Enter"])
        #expect(mac.finished == [nil, nil])
        mac.refusesTmux = "paste-buffer"
        #expect(mac.send("x", delivery: .paste) == .deliveryFailed)
    }

    @Test func tmuxKeepsATrailingSemicolon() {
        #expect(TerminalReplyInjector.tmuxArguments(text: "done;", pane: "%3", delivery: .keystrokes)
                == [["send-keys", "-t", "%3", "-l", "--", #"done\;"#]])
    }
}

/// Runs the real hook against a temporary home, answering its request.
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
