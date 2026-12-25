import Foundation

/// Walks ~/.codex/sessions (date-bucketed JSONL transcripts), reads Codex
/// session logs, and returns every package install command found inside an
/// `exec_command` function call.
///
/// Codex stores sessions as `~/.codex/sessions/<YYYY>/<MM>/<DD>/rollout-*.jsonl`.
/// Each line is an event with a top-level ISO8601 `timestamp` and a `payload`.
/// The `session_meta` event carries the authoritative session id and working
/// directory; `exec_command` calls carry shell commands in `arguments.cmd`.
public struct CodexLogCollector: Sendable {
    private let directoryAccess: any DirectoryAccessProvider
    private let homeDirectory: URL
    private let detector: InstallCommandDetector
    private let limits: ProvenanceCollectionLimits
    private let cache: (any ProvenanceFileCacheStore)?
    private let redactor = ProvenanceRedactor()

    /// - Parameters:
    ///   - limits: Byte and wall-clock budgets for one collection run.
    ///   - cache: Optional per-file cache. When set, returned records are
    ///     already redacted (cache hits and fresh parses alike) so evidence is
    ///     identical whichever path produced it.
    public init(
        directoryAccess: any DirectoryAccessProvider = SystemDirectoryAccessProvider(),
        homeDirectory: URL = UserHome.directory,
        detector: InstallCommandDetector = InstallCommandDetector(),
        limits: ProvenanceCollectionLimits = .default,
        cache: (any ProvenanceFileCacheStore)? = nil
    ) {
        self.directoryAccess = directoryAccess
        self.homeDirectory = homeDirectory
        self.detector = detector
        self.limits = limits
        self.cache = cache
    }

    /// Walks ~/.codex/sessions newest first and returns every install command
    /// found inside an `exec_command` call, with session context. Stops early
    /// when the byte or time budget in ``ProvenanceCollectionLimits`` is spent.
    public func collect() -> [InstalledByCodex] {
        collectWithReport().records
    }

    /// Like ``collect()`` and also reports counters (no log content).
    public func collectWithReport() -> (records: [InstalledByCodex], report: ProvenanceCollectionReport) {
        var report = ProvenanceCollectionReport()
        guard !Task.isCancelled else {
            report.stopReason = .cancelled
            return ([], report)
        }
        let sessionsURL = homeDirectory
            .appendingPathComponent(".codex")
            .appendingPathComponent("sessions")

        let listedYears = try? directoryAccess.contentsOfDirectory(at: sessionsURL)
        if listedYears == nil, directoryAccess.fileExists(at: sessionsURL) { report.filesNotFullyRead += 1 }
        let yearDirs = listedYears ?? []

        var budget = ProvenanceScanBudget(limits: limits)
        var cacheSession = ProvenanceFileCacheSession<CachedAgentInstall<ProvenanceEvidence.CodexContext>>(
            store: cache,
            source: .codex
        )
        var results: [InstalledByCodex] = []

        // Newest first: date-bucketed directories and rollout files sort
        // lexically by time, so descending path order is recency order.
        let years = yearDirs
            .filter { isNumericName($0) }
            .sorted { $0.path > $1.path }
            .prefix(maximumCodexYears)
        // Every session file, newest first: the date-bucketed tree, then
        // ~/.codex/archived_sessions (flat, named rollout-<timestamp>-<id>).
        var candidateFiles: [URL] = []
        for yearDir in years {
            let monthDirs = ((try? directoryAccess.contentsOfDirectory(at: yearDir)) ?? [])
                .filter { isNumericName($0) }
                .sorted { $0.path > $1.path }
                .prefix(maximumCodexMonthsPerYear)
            for monthDir in monthDirs {
                let dayDirs = ((try? directoryAccess.contentsOfDirectory(at: monthDir)) ?? [])
                    .filter { isNumericName($0) }
                    .sorted { $0.path > $1.path }
                    .prefix(maximumCodexDaysPerMonth)
                for dayDir in dayDirs {
                    candidateFiles += ((try? directoryAccess.contentsOfDirectory(at: dayDir)) ?? [])
                        .filter { $0.pathExtension == "jsonl" }
                        .sorted { $0.path > $1.path }
                }
            }
        }
        let archivedURL = homeDirectory
            .appendingPathComponent(".codex")
            .appendingPathComponent("archived_sessions")
        candidateFiles += ((try? directoryAccess.contentsOfDirectory(at: archivedURL)) ?? [])
            .filter { $0.pathExtension == "jsonl" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }

        traversal: for fileURL in candidateFiles {
            if Task.isCancelled {
                report.stopReason = .cancelled
                break traversal
            }
            if results.count >= maximumCodexInstallRecords {
                report.stopReason = .recordLimit
                break traversal
            }
            if budget.isTimeExpired {
                report.stopReason = .timeBudget
                break traversal
            }
            report.filesVisited += 1
            let remaining = maximumCodexInstallRecords - results.count

            let stamp = cacheSession.isEnabled
                ? ProvenanceFileStamp.of(fileURL, using: directoryAccess)
                : nil
            if let cached = cacheSession.records(for: fileURL, stamp: stamp) {
                report.cacheHits += 1
                noteCoverage(of: fileURL, isWhole: SessionBytes.readsWhole(size: stamp?.size, maximumBytes: maximumCodexSessionBytes), in: &report)
                results.append(contentsOf: cached.prefix(remaining).map(InstalledByCodex.init(cached:)))
                continue
            }
            // Keep walking after the byte budget so cached files
            // still contribute, but read nothing new.
            if budget.isByteBudgetSpent {
                report.stopReason = .byteBudget
                report.filesSkippedForBudget += 1
                continue
            }
            guard let parsed = parseSession(at: fileURL, budget: &budget) else {
                if !Task.isCancelled { report.filesNotFullyRead += 1 }
                continue
            }
            report.filesParsed += 1
            noteCoverage(of: fileURL, isWhole: parsed.isWhole, in: &report)
            guard !Task.isCancelled else {
                report.stopReason = .cancelled
                break traversal
            }
            if cacheSession.isEnabled {
                let cachedForm = parsed.records.map(cachedRecord(from:))
                cacheSession.store(cachedForm, for: fileURL, stamp: stamp)
                results.append(contentsOf: cachedForm.prefix(remaining).map(InstalledByCodex.init(cached:)))
            } else {
                results.append(contentsOf: parsed.records.prefix(remaining))
            }
        }
        report.bytesRead = budget.bytesRead
        // Files parsed to the end are flushed even when cancelled, so a
        // restarted scan doesn't redo them. Eviction runs only for runs that
        // were not cancelled (re-checked here: cancellation can land after
        // the loop ends). A closed ``GatedProvenanceFileCacheStore`` drops
        // the write entirely once install history is turned off.
        let cancelled = report.stopReason == .cancelled || Task.isCancelled
        if cancelled { report.stopReason = .cancelled }
        cacheSession.finish(directoryAccess: directoryAccess, evictMissingFiles: !cancelled)
        return (results, report)
    }

    private func noteCoverage(of url: URL, isWhole: Bool, in report: inout ProvenanceCollectionReport) {
        if isWhole {
            report.coveredSessionIds.insert(sessionIdFromFileName(url))
        } else {
            report.filesNotFullyRead += 1
        }
    }

    /// Redacts the context for persistence and keeps the scope hints derived
    /// from the original command.
    private func cachedRecord(from record: InstalledByCodex) -> CachedAgentInstall<ProvenanceEvidence.CodexContext> {
        CachedAgentInstall(
            packageName: record.packageName,
            manager: record.manager,
            context: redactor.redact(record.context),
            qualifierHints: ProvenanceCollector.cacheableQualifierHints(record.qualifierHints, redactor: redactor)
        )
    }

    // MARK: - Per-session parsing

    /// Returns nil when the file could not be read.
    private func parseSession(at url: URL, budget: inout ProvenanceScanBudget) -> (records: [InstalledByCodex], isWhole: Bool)? {
        guard !Task.isCancelled,
              let bytes = SessionBytes.read(url, maximumBytes: maximumCodexSessionBytes, using: directoryAccess) else {
            return nil
        }
        let data = bytes.data
        budget.bytesRead += data.count

        let formatter = makeTimestampFormatter()

        // First pass: session_meta provides the authoritative session id + cwd.
        var sessionId = sessionIdFromFileName(url)
        var projectPath = ""
        findSessionMeta(in: data, formatter: formatter, sessionId: &sessionId, projectPath: &projectPath)

        // Second pass: extract exec_command install commands. Lines without
        // the tool-call marker and a package-manager token are never decoded.
        var results: [InstalledByCodex] = []
        var calls: [(id: String?, isFollowed: Bool)] = []
        var failedCalls: [String: CallFailure] = [:]

        UTF8LineReader.forEachLineBuffer(in: data) { buffer in
            guard results.count < maximumCodexInstallRecords else { return false }
            if !results.isEmpty, let failed = Self.failedCall(in: buffer) { failedCalls[failed.id] = failed.failure }
            guard ProvenanceLinePrefilter.codexToolCall.mayContainInstall(buffer),
                  let rawLine = UTF8LineReader.decode(buffer) else { return true }
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { return true }
            guard let lineData = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                return true
            }

            let timestamp = (obj["timestamp"] as? String).flatMap(formatter.date)

            guard let payload = obj["payload"] as? [String: Any] else { return true }

            for command in Self.commands(from: payload) where !command.isEmpty {
                for detection in detector.detectInstallations(command) {
                    var record = InstalledByCodex(
                        packageName: detection.name,
                        manager: detection.manager,
                        context: ProvenanceEvidence.CodexContext(
                            sessionId: sessionId,
                            projectPath: projectPath,
                            sessionSummary: nil,
                            firstUserMessage: nil,
                            bashInvocation: detection.command,
                            timestamp: timestamp
                        )
                    )
                    record.qualifierHints = [detection.qualifierHint]
                    results.append(record)
                    calls.append(((payload["call_id"] ?? payload["id"]) as? String, detection.isFollowed))
                    if results.count == maximumCodexInstallRecords { break }
                }
                if results.count == maximumCodexInstallRecords { break }
            }
            return results.count < maximumCodexInstallRecords
        }

        let kept = zip(results, calls).filter { _, call in
            guard let failure = call.id.flatMap({ failedCalls[$0] }) else { return true }
            return !failure.meansNotInstalled(isFollowed: call.isFollowed)
        }
        return (kept.map(\.0), bytes.isWhole)
    }

    /// The call id of an output event that says the command was refused or
    /// ended with an error.
    private static func failedCall(in buffer: UnsafeRawBufferPointer) -> (id: String, failure: CallFailure)? {
        guard ProvenanceLinePrefilter.contains(buffer, "call_output"),
              failureMarkers.contains(where: { ProvenanceLinePrefilter.contains(buffer, $0) }),
              let line = UTF8LineReader.decode(buffer),
              let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let payload = object["payload"] as? [String: Any],
              (payload["type"] as? String)?.hasSuffix("call_output") == true,
              let callId = payload["call_id"] as? String,
              let failure = failure(in: payload["output"]) else { return nil }
        return (callId, failure)
    }

    /// Reads the exit code Codex writes next to a command's output. Only the
    /// first one counts, because the output itself can hold any text.
    static func saysFailed(_ output: Any?) -> Bool { failure(in: output) != nil }

    static func failure(in output: Any?) -> CallFailure? {
        if let object = output as? [String: Any] {
            if let metadata = object["metadata"] as? [String: Any], let code = metadata["exit_code"] as? Int {
                return code == 0 ? nil : .endedWithError
            }
            return failure(in: object["content"]) ?? (object["success"] as? Bool == false ? .didNotRun : nil)
        }
        if let blocks = output as? [[String: Any]] {
            return failure(in: blocks.compactMap { $0["text"] as? String }.joined(separator: "\n"))
        }
        guard let text = output as? String else { return nil }
        if text.hasPrefix("{"), let object = jsonObject(text), object["metadata"] != nil { return failure(in: object) }
        let start = String(text.prefix(600))
        if start.range(of: "rejected by user", options: .caseInsensitive) != nil
            || start.hasPrefix("aborted") { return .didNotRun }
        guard let expression = try? NSRegularExpression(pattern: #"(?:exited with code|Exit code:) (-?\d+)"#),
              let match = expression.firstMatch(in: start, range: NSRange(start.startIndex..., in: start)),
              let range = Range(match.range(at: 1), in: start) else { return nil }
        return start[range] == "0" ? nil : .endedWithError
    }

    private static let failureMarkers = ["exited with code", "exit_code", "Exit code", "rejected", "aborted", "\"success\""]
        .map { Array($0.utf8) }

    // MARK: - First-pass helpers

    /// Extracts the authoritative session id and working directory from the
    /// `session_meta` event. Stops scanning once both are found.
    private func findSessionMeta(
        in data: Data,
        formatter: ISO8601DateFormatter,
        sessionId: inout String,
        projectPath: inout String
    ) {
        UTF8LineReader.forEachLineBuffer(in: data) { buffer in
            guard ProvenanceLinePrefilter.contains(buffer, "session_meta"),
                  let rawLine = UTF8LineReader.decode(buffer) else { return true }
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard let lineData = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  obj["type"] as? String == "session_meta",
                  let payload = obj["payload"] as? [String: Any] else { return true }
            if let id = payload["id"] as? String, !id.isEmpty { sessionId = id }
            if let cwd = payload["cwd"] as? String, !cwd.isEmpty { projectPath = cwd }
            return false
        }
    }

    /// Shell commands in one Codex event. Codex has recorded commands in
    /// several shapes over time:
    /// - `function_call` named `exec_command` with `{"cmd": "…"}` arguments;
    /// - the `exec` tool (`custom_tool_call`, 2026), whose `input` is a short
    ///   script calling `tools.exec_command({cmd: "…", …})`. Only string
    ///   literals are read; the script is never evaluated;
    /// - `function_call` named `shell` / `container.exec` with
    ///   `{"command": ["bash", "-lc", "…"]}`;
    /// - `local_shell_call` with `action.command` as an array.
    static func commands(from payload: [String: Any]) -> [String] {
        let type = payload["type"] as? String
        let name = payload["name"] as? String
        switch (type, name) {
        case ("function_call", "exec_command"):
            return legacyCommand(from: payload["arguments"]).map { [$0] } ?? []
        case ("custom_tool_call", "exec"):
            guard let input = payload["input"] as? String else { return [] }
            return execToolCommands(in: input)
        case ("function_call", "shell"), ("function_call", "container.exec"), ("function_call", "local_shell"):
            guard let arguments = jsonObject(payload["arguments"]),
                  let command = arguments["command"] as? [String] else { return [] }
            return [shellCommand(from: command)]
        case ("local_shell_call", _):
            guard let action = payload["action"] as? [String: Any],
                  let command = action["command"] as? [String] else { return [] }
            return [shellCommand(from: command)]
        default:
            return []
        }
    }

    /// `["bash", "-lc", "brew install x"]` → `brew install x`; other arrays
    /// are joined with spaces.
    static func shellCommand(from parts: [String]) -> String {
        let shell = parts.first?.split(whereSeparator: { $0 == "/" || $0 == " " }).last.map(String.init) ?? ""
        if ["bash", "sh", "zsh"].contains(shell),
           let flag = parts.dropFirst().firstIndex(where: { $0.hasPrefix("-") && !$0.hasPrefix("--") && $0.contains("c") }),
           parts[1..<flag].allSatisfy({ $0.hasPrefix("-") }),
           flag + 1 < parts.count {
            return parts[flag + 1]
        }
        return parts.joined(separator: " ")
    }

    /// `tools.exec_command({cmd: "…"})` calls inside an `exec` tool script.
    /// Reads `cmd` only when it is a string literal (double, single or
    /// backtick quotes without `${…}` interpolation).
    static func execToolCommands(in script: String) -> [String] {
        let pattern = #"exec_command\(\s*\{(?:[^{}]|\{[^{}]*\})*?["']?\bcmd["']?\s*:\s*("(?:[^"\\\n]|\\.)*"|'(?:[^'\\\n]|\\.)*'|`(?:[^`\\$]|\\.)*`)"#
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
        let nsScript = script as NSString
        return expression.matches(in: script, range: NSRange(location: 0, length: nsScript.length)).compactMap { match in
            unquoteLiteral(nsScript.substring(with: match.range(at: 1)))
        }
    }

    /// Turns a JS string literal into its value. Escapes are the JSON ones.
    static func unquoteLiteral(_ literal: String) -> String? {
        guard let quote = literal.first, literal.count >= 2 else { return nil }
        // Backtick strings can span lines; JSON needs those breaks escaped.
        var body = String(literal.dropFirst().dropLast())
            .replacingOccurrences(of: "\\\n", with: "")
            .replacingOccurrences(of: "\r\n", with: "\\n")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\t", with: "\\t")
        if quote != "\"" {
            body = body
                .replacingOccurrences(of: "\\\(quote)", with: String(quote))
                .replacingOccurrences(of: "\"", with: "\\\"")
        }
        guard let data = "\"\(body)\"".data(using: .utf8),
              let value = try? JSONDecoder().decode(String.self, from: data) else { return nil }
        return value
    }

    private static func jsonObject(_ value: Any?) -> [String: Any]? {
        if let dict = value as? [String: Any] { return dict }
        if let string = value as? String, let data = string.data(using: .utf8) {
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
        return nil
    }

    /// Recovers the command from a Codex `arguments` value. Codex encodes the
    /// arguments as a JSON string (`{"cmd":"…"}`); handle a decoded dict too.
    private static func legacyCommand(from arguments: Any?) -> String? {
        if let dict = arguments as? [String: Any] {
            guard let cmd = dict["cmd"] as? String, !cmd.isEmpty else { return nil }
            return cmd
        }
        if let jsonString = arguments as? String,
           let data = jsonString.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let cmd = obj["cmd"] as? String,
           !cmd.isEmpty {
            return cmd
        }
        return nil
    }

    /// Falls back to the session id encoded in the rollout filename when no
    /// `session_meta` event is present: `rollout-<timestamp>-<uuid>.jsonl`.
    /// The UUID is extracted by shape, since both the timestamp and the UUID
    /// contain dashes.
    private func sessionIdFromFileName(_ url: URL) -> String {
        let name = url.deletingPathExtension().lastPathComponent
        guard name.hasPrefix("rollout-") else { return name }
        let pattern = #"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(
                in: name,
                range: NSRange(name.startIndex..., in: name)
              ),
              let range = Range(match.range, in: name) else { return name }
        return String(name[range])
    }

    private func isNumericName(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        return !name.isEmpty && name.allSatisfy(\.isNumber)
    }

    private func makeTimestampFormatter() -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }
}

private let maximumCodexSessionBytes = 16 * 1_024 * 1_024
private let maximumCodexYears = 16
private let maximumCodexMonthsPerYear = 12
private let maximumCodexDaysPerMonth = 31
private let maximumCodexInstallRecords = 50_000

// MARK: - Public types

/// A package install command detected inside a Codex `exec_command` call.
public struct InstalledByCodex: Sendable, Equatable {
    public let packageName: String
    public let manager: PackageManager
    public let context: ProvenanceEvidence.CodexContext
    /// Scope hints from the original command line, which isn't kept.
    var qualifierHints: Set<InstallQualifierHint?>? = nil

    init(cached: CachedAgentInstall<ProvenanceEvidence.CodexContext>) {
        self.packageName = cached.packageName
        self.manager = cached.manager
        self.context = cached.context
        self.qualifierHints = Set(cached.qualifierHints)
    }

    public init(
        packageName: String,
        manager: PackageManager,
        context: ProvenanceEvidence.CodexContext
    ) {
        self.packageName = packageName
        self.manager = manager
        self.context = context
    }
}
