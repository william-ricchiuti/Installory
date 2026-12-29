import Foundation
import GRDB
import Testing
@testable import InstalloryCore

/// How session logs and shell history are read: refused calls, big files,
/// unreadable files and commands over several lines.
@Suite("Install History log reading")
struct HistoryLogReadingTests {
    private let home = URL(fileURLWithPath: "/fake-home")
    private let session = "6a5d6ccf-3620-464c-a381-45adafc7fc20"

    private func claude(_ lines: [String]) -> ClaudeCodeLogCollector {
        let url = home.appendingPathComponent(".claude/projects/-tmp/\(session).jsonl")
        let provider = InMemoryDirectoryAccessProvider.make {
            $0.addFile(at: url, data: Data(lines.joined(separator: "\n").utf8))
        }
        return ClaudeCodeLogCollector(directoryAccess: provider, homeDirectory: home)
    }

    private func call(_ id: String, _ command: String) -> String {
        #"{"sessionId":"\#(session)","timestamp":"2026-03-01T10:00:00.000Z","cwd":"/tmp","message":{"role":"assistant","content":[{"type":"tool_use","id":"\#(id)","name":"Bash","input":{"command":"\#(command)"}}]}}"#
    }

    private func result(_ id: String, isError: Bool) -> String {
        #"{"timestamp":"2026-03-01T10:00:05.000Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"\#(id)","is_error":\#(isError),"content":"text"}]}}"#
    }

    @Test("a refused or failed Claude Code call is not an install")
    func refusedClaudeCall() {
        let (records, report) = claude([
            call("a", "brew install jq"), result("a", isError: true),
            call("b", "brew install wget"), result("b", isError: false),
        ]).collectWithReport()
        #expect(records.map(\.packageName) == ["wget"])
        #expect(report.coveredSessionIds == [session])
    }

    @Test("a subagent's log has an id of its own")
    func subagentLog() {
        let folder = home.appendingPathComponent(".claude/projects/-tmp")
        let provider = InMemoryDirectoryAccessProvider.make {
            $0.addFile(at: folder.appendingPathComponent("\(session).jsonl"), data: Data("{}".utf8))
            $0.addFile(at: folder.appendingPathComponent("\(session)/subagents/agent-1.jsonl"),
                       data: Data(call("a", "brew install jq").utf8))
        }
        let (records, report) = ClaudeCodeLogCollector(directoryAccess: provider, homeDirectory: home).collectWithReport()
        #expect(records.map(\.context.sessionId) == ["\(session)/agent-1"])
        #expect(report.coveredSessionIds == [session, "\(session)/agent-1"])
    }

    private func codex(_ payloads: [String]) -> [InstalledByCodex] {
        let url = home.appendingPathComponent(".codex/sessions/2026/03/01/rollout-2026-03-01T10-00-00-\(session).jsonl")
        let lines = payloads.map { #"{"timestamp":"2026-03-01T10:00:00.000Z","type":"response_item","payload":\#($0)}"# }
        let provider = InMemoryDirectoryAccessProvider.make {
            $0.addFile(at: url, data: Data(lines.joined(separator: "\n").utf8))
        }
        return CodexLogCollector(directoryAccess: provider, homeDirectory: home).collect()
    }

    @Test("a refused or failed Codex call is not an install", arguments: [
        #""Chunk ID: 1\nProcess exited with code 1\nOutput: x""#,
        #""{\"output\":\"x\",\"metadata\":{\"exit_code\":1}}""#,
        #""exec command rejected by user""#,
    ])
    func failedCodexCall(output: String) {
        let run = #"{"type":"function_call","name":"exec_command","call_id":"c1","arguments":"{\"cmd\":\"brew install jq\"}"}"#
        #expect(codex([run, #"{"type":"function_call_output","call_id":"c1","output":\#(output)}"#]).isEmpty)
        let fine = #"{"type":"function_call_output","call_id":"c1","output":"Process exited with code 0\nexited with code 1"}"#
        #expect(codex([run, fine]).count == 1)
    }

    @Test("Codex command shapes")
    func codexShapes() {
        #expect(CodexLogCollector.execToolCommands(in: "tools.exec_command({cmd: `brew install jq\nnode -v`})") == ["brew install jq\nnode -v"])
        #expect(CodexLogCollector.execToolCommands(in: #"tools.exec_command({env: {A: "1"}, cmd: "brew install jq"})"#) == ["brew install jq"])
        #expect(CodexLogCollector.shellCommand(from: ["bash", "-l", "-c", "brew install jq"]) == "brew install jq")
        #expect(CodexLogCollector.shellCommand(from: ["/opt/homebrew/bin/bash", "-lc", "brew install jq"]) == "brew install jq")
        #expect(CodexLogCollector.shellCommand(from: ["brew", "install", "jq"]) == "brew install jq")
    }

    @Test("a log over 16 MB keeps the installs at its beginning and end")
    func bigCodexLog() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("installory-big-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let day = dir.appendingPathComponent(".codex/sessions/2026/03/01")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        func run(_ name: String) -> String {
            #"{"timestamp":"2026-03-01T10:00:00.000Z","type":"response_item","payload":{"type":"function_call","name":"exec_command","arguments":"{\"cmd\":\"brew install \#(name)\"}"}}"#
        }
        var data = Data((#"{"type":"session_meta","payload":{"id":"s","cwd":"/work/app"}}"# + "\n" + run("early") + "\n").utf8)
        let filler = Data((#"{"x":""# + String(repeating: "a", count: 1_000_000) + "\"}\n").utf8)
        for _ in 0..<18 { data.append(filler) }
        data.append(Data(run("late").utf8))
        try data.write(to: day.appendingPathComponent("rollout-x.jsonl"))
        let (records, report) = CodexLogCollector(homeDirectory: dir).collectWithReport()
        #expect(records.map(\.packageName) == ["early", "late"])
        #expect(records.allSatisfy { $0.context.projectPath == "/work/app" })
        #expect(report.coveredEverything)
    }

    @Test("an opencode database that can't be read makes the run incomplete")
    func brokenOpenCode() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("installory-oc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("opencode.db")
        try Data("not a database, just some text that is long enough".utf8).write(to: url)
        let broken = OpenCodeLogCollector(databasePath: url).collectWithReport()
        #expect(broken.records.isEmpty)
        #expect(!broken.report.coveredEverything)
        let missing = OpenCodeLogCollector(databasePath: dir.appendingPathComponent("none.db")).collectWithReport()
        #expect(missing.report.coveredEverything)
    }

    @Test("a refused opencode call is not an install")
    func refusedOpenCodeCall() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("installory-oc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("opencode.db")
        let queue = try DatabaseQueue(path: url.path)
        try queue.write { db in
            try db.execute(sql: "CREATE TABLE session (id TEXT PRIMARY KEY, directory TEXT, title TEXT)")
            try db.execute(sql: "CREATE TABLE part (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT)")
            try db.execute(sql: "INSERT INTO session VALUES ('s1', '/tmp', 'T')")
            try db.execute(sql: "INSERT INTO part VALUES ('later', 's1', 1600000000000, ?)", arguments: [
                #"{"type":"tool","tool":"bash","state":{"status":"completed","metadata":{"exit":1},"input":{"command":"brew install bat && false"}}}"#,
            ])
            for (id, state) in [
                ("jq", #""status":"error","#),
                ("fd", #""status":"completed","metadata":{"exit":1},"#),
                ("wget", #""status":"completed","metadata":{"exit":0},"#),
            ] {
                try db.execute(sql: "INSERT INTO part VALUES (?, 's1', 1700000000000, ?)", arguments: [
                    id, #"{"type":"tool","tool":"bash","state":{\#(state)"input":{"command":"brew install \#(id)"}}}"#,
                ])
            }
        }
        let (records, report) = OpenCodeLogCollector(databasePath: url).collectWithReport()
        #expect(records.map(\.packageName) == ["wget", "bat"])
        #expect(report.coveredSessionIds == ["s1"])
    }

    @Test("commands over several lines are read from zsh and fish history")
    func multiLineHistory() {
        let provider = InMemoryDirectoryAccessProvider.make {
            $0.addFile(at: home.appendingPathComponent(".zsh_history"),
                       data: Data(": 1700000000:0;brew install \\\\\n  jq\n: 1700000001:0;ls\n".utf8))
            $0.addFile(at: home.appendingPathComponent(".local/share/fish/fish_history"),
                       data: Data("- cmd: cd /tmp\\nbrew install fd\n  when: 1700000002\n".utf8))
        }
        let records = ShellHistoryCollector(directoryAccess: provider, homeDirectory: home).collect()
        let names = records.flatMap { InstallCommandDetector().detect($0.command).map(\.name) }
        #expect(names == ["jq", "fd"])
        #expect(records.map { $0.timestamp?.timeIntervalSince1970 } == [1_700_000_000, 1_700_000_002])
    }

    @Test("an error after the install doesn't take the credit away; a refusal does")
    func laterCommandFails() {
        func failed(_ id: String, _ text: String) -> String {
            result(id, isError: true).replacingOccurrences(of: #""content":"text""#, with: #""content":"\#(text)""#)
        }
        let records = claude([
            call("a", "brew install jq && jq . broken.json"), failed("a", "Exit code 5\\njq: parse error"),
            call("b", "cd /tmp && brew install fd"), failed("b", "Exit code 1\\nError"),
            call("c", "brew install eza && eza"), failed("c", "The user doesn't want to proceed with this tool use."),
        ]).collect()
        #expect(records.map(\.packageName) == ["jq"])

        let run = #"{"type":"function_call","name":"exec_command","call_id":"c1","arguments":"{\"cmd\":\"brew install jq && false\"}"}"#
        func output(_ text: String) -> String { #"{"type":"function_call_output","call_id":"c1","output":"\#(text)"}"# }
        #expect(codex([run, output("Process exited with code 1")]).count == 1)
        #expect(codex([run, output("exec command rejected by user")]).isEmpty)
    }
}
