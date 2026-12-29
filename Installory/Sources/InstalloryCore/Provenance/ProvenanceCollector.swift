import Foundation

/// Aggregates the provenance signals — filesystem timestamps, shell history,
/// and agent session logs (Claude Code, Codex, opencode) — into one
/// ``ProvenanceEvidence`` per package.
///
/// **Matching algorithm (O(n) per package):**
/// Both collectors' records are bucketed by manager and normalized package name
/// before any per-package work begins. When an install command identifies a Python
/// interpreter, that scope must match the package qualifier. Unqualified commands
/// remain conservative fallback evidence for any same-manager, same-name scope.
///
/// A command only counts when it started before the package appeared on disk, and
/// the closest one wins whether a person or an agent ran it. Agent records with
/// no timestamp are ignored. A shell command with no timestamp (plain zsh or bash
/// history) is kept only when nothing with a time matches.
///
/// `nearbyProjects` remains empty because Installory does not perform an extra
/// repository walk while collecting provenance.
public struct ProvenanceCollector: Sendable {
    private let shellCollector: ShellHistoryCollector
    private let claudeCodeCollector: ClaudeCodeLogCollector
    private let codexCollector: CodexLogCollector
    private let opencodeCollector: OpenCodeLogCollector
    private let detector: InstallCommandDetector
    private let redactor: ProvenanceRedactor

    public init(
        shellCollector: ShellHistoryCollector = ShellHistoryCollector(),
        claudeCodeCollector: ClaudeCodeLogCollector = ClaudeCodeLogCollector(),
        codexCollector: CodexLogCollector = CodexLogCollector(),
        opencodeCollector: OpenCodeLogCollector = OpenCodeLogCollector()
    ) {
        self.shellCollector = shellCollector
        self.claudeCodeCollector = claudeCodeCollector
        self.codexCollector = codexCollector
        self.opencodeCollector = opencodeCollector
        self.detector = InstallCommandDetector()
        self.redactor = ProvenanceRedactor()
    }

    /// Builds ``ProvenanceEvidence`` for every package by combining filesystem
    /// timestamps, shell-history install commands, and agent Bash invocations.
    ///
    /// This method is synchronous; file I/O occurs inside both sub-collectors.
    /// Dispatch to a background thread when calling from an actor or async context.
    public func collect(packages: [Package]) -> [ProvenanceEvidence] {
        collectWithOutcome(packages: packages).evidence
    }

    /// Like ``collect(packages:)`` and also says whether the agent-log
    /// collectors covered every session file. A budget-stopped run is not
    /// complete: older logs were not read, so absence of attribution in it
    /// is not evidence that an older attribution was wrong.
    public func collectWithOutcome(packages: [Package]) -> ProvenanceCollectionOutcome {
        guard !Task.isCancelled else { return .cancelled }
        let shellRecords = shellCollector.collect()
        guard !Task.isCancelled else { return .cancelled }
        let (claudeRecords, claudeReport) = claudeCodeCollector.collectWithReport()
        guard !Task.isCancelled else { return .cancelled }
        let (codexRecords, codexReport) = codexCollector.collectWithReport()
        guard !Task.isCancelled else { return .cancelled }
        let (opencodeRecords, opencodeReport) = opencodeCollector.collectWithReport()
        guard !Task.isCancelled else { return .cancelled }

        // Bucket shell records by manager and normalized name. Scope hints are
        // retained separately so unqualified records can remain fallback evidence.
        var shellByKey: [PackageKey: [ScopedCandidate<ProvenanceEvidence.InstallCommandRecord>]] = [:]
        for record in shellRecords {
            guard !Task.isCancelled else { return .cancelled }
            for detection in detector.detectInstallations(record.command) {
                let key = PackageKey(manager: detection.manager, name: detection.name)
                shellByKey[key, default: []].append(ScopedCandidate(
                    // Only the install itself is kept, never the rest of the
                    // line, which can hold passwords.
                    value: ProvenanceEvidence.InstallCommandRecord(
                        timestamp: record.timestamp,
                        command: detection.command,
                        shell: record.shell,
                        cwd: record.cwd
                    ),
                    qualifierHint: detection.qualifierHint
                ))
            }
        }

        // Agent records expose the original Bash invocation, so recover the same
        // scope hints without changing their persisted/public representation.
        let claudeByKey = bucketAgentRecords(claudeRecords, detector: detector)
        let codexByKey = bucketAgentRecords(codexRecords, detector: detector)
        let opencodeByKey = bucketAgentRecords(opencodeRecords, detector: detector)

        // Pre-build bounded co-install summaries with a sorted sliding window.
        // This avoids an O(n²) full-array filter for every package and prevents
        // dense installs from creating unbounded persistence payloads.
        let timedPackages: [TimedPackage] = packages.compactMap { pkg in
            guard let t = pkg.installedAt else { return nil }
            return TimedPackage(id: pkg.id, time: t.timeIntervalSince1970, isListed: pkg.isExplicit)
        }
        let coInstalledByPackageId = coInstalledSummaries(from: timedPackages)
        guard !Task.isCancelled else { return .cancelled }

        var evidence: [ProvenanceEvidence] = []
        evidence.reserveCapacity(packages.count)
        for package in packages {
            guard !Task.isCancelled else { return .cancelled }
            evidence.append(buildEvidence(
                for: package,
                shellByKey: shellByKey,
                claudeByKey: claudeByKey,
                codexByKey: codexByKey,
                opencodeByKey: opencodeByKey,
                coInstalled: coInstalledByPackageId[package.id] ?? .empty
            ))
        }
        return ProvenanceCollectionOutcome(
            evidence: evidence,
            isComplete: claudeReport.coveredEverything
                && codexReport.coveredEverything
                && opencodeReport.coveredEverything,
            coveredSessionIds: claudeReport.coveredSessionIds
                .union(codexReport.coveredSessionIds)
                .union(opencodeReport.coveredSessionIds)
        )
    }

    // MARK: - Per-package evidence assembly

    private func buildEvidence(
        for package: Package,
        shellByKey: [PackageKey: [ScopedCandidate<ProvenanceEvidence.InstallCommandRecord>]],
        claudeByKey: [PackageKey: [ScopedCandidate<InstalledByClaudeCode>]],
        codexByKey: [PackageKey: [ScopedCandidate<InstalledByCodex>]],
        opencodeByKey: [PackageKey: [ScopedCandidate<InstalledByOpenCode>]],
        coInstalled: CoInstalledSummary
    ) -> ProvenanceEvidence {
        let fsTime = package.installedAt
        let shellCandidates = candidateGroups(for: package, from: shellByKey)
        let claudeCandidates = candidateGroups(for: package, from: claudeByKey)
        let codexCandidates = candidateGroups(for: package, from: codexByKey)
        let opencodeCandidates = candidateGroups(for: package, from: opencodeByKey)

        // Commands that name this package's own scope beat unscoped ones;
        // within each group the closest command wins, whoever ran it.
        let match = nearestMatch(
            fsTime: fsTime,
            shell: shellCandidates.qualified,
            claude: claudeCandidates.qualified,
            codex: codexCandidates.qualified,
            opencode: opencodeCandidates.qualified
        ) ?? nearestMatch(
            fsTime: fsTime,
            shell: shellCandidates.unqualified,
            claude: claudeCandidates.unqualified,
            codex: codexCandidates.unqualified,
            opencode: opencodeCandidates.unqualified
        ) ?? untimedShellMatch(
            fsTime: fsTime,
            candidates: shellCandidates.qualified + shellCandidates.unqualified
        )

        return redactor.redact(ProvenanceEvidence(
            packageId: package.id,
            fsInstallTime: fsTime,
            fsInstallTimeSource: fsTime != nil ? installTimeSource(for: package.manager) : nil,
            installCommand: match?.shell,
            claudeCodeContext: match?.claude,
            codexContext: match?.codex,
            opencodeContext: match?.opencode,
            nearbyProjects: [],
            coInstalledWithin1h: coInstalled.sampleIds,
            coInstalledWithin1hTotalCount: coInstalled.totalCount,
            overallConfidence: InstallMatchRules.confidence(
                fsInstallTime: fsTime,
                hasCommand: match != nil,
                commandTime: match?.timestamp
            ),
            collectedAt: Date()
        ))
    }

    // MARK: - Nearest-match helpers

    /// Separates candidates whose encoded scope matches this package from generic
    /// evidence. Callers first try qualified records, then fall back if none is
    /// usable in the time window. A command for another scope is never downgraded.
    private func candidateGroups<Value>(
        for package: Package,
        from buckets: [PackageKey: [ScopedCandidate<Value>]]
    ) -> CandidateGroups<Value> {
        let key = PackageKey(manager: package.manager, name: package.name)
        var candidates = buckets[key] ?? []
        if package.manager == .brewCask {
            // `brew install docker-desktop` installs the cask without `--cask`.
            candidates += buckets[PackageKey(manager: .brew, name: package.name)] ?? []
        }
        let qualified = candidates.compactMap { candidate -> Value? in
            guard let hint = candidate.qualifierHint,
                  hint.matches(package.qualifier, redactor: redactor) else { return nil }
            return candidate.value
        }
        let unqualified = candidates.compactMap { candidate in
            candidate.qualifierHint == nil ? candidate.value : nil
        }
        return CandidateGroups(qualified: qualified, unqualified: unqualified)
    }

    /// Returns the command that started closest before the package's install
    /// time, across the shell and every agent, or nil when none qualifies.
    private func nearestMatch(
        fsTime: Date?,
        shell: [ProvenanceEvidence.InstallCommandRecord],
        claude: [InstalledByClaudeCode],
        codex: [InstalledByCodex],
        opencode: [InstalledByOpenCode]
    ) -> InstallMatch? {
        guard let fsTime else { return nil }
        var best: (distance: TimeInterval, match: InstallMatch)?
        func consider(_ timestamp: Date?, _ match: @autoclosure () -> InstallMatch) {
            guard let distance = InstallMatchRules.distance(command: timestamp, install: fsTime),
                  best == nil || distance < best!.distance else { return }
            best = (distance, match())
        }
        for record in claude { consider(record.timestamp, InstallMatch(timestamp: record.timestamp, claude: record.context)) }
        for record in codex { consider(record.timestamp, InstallMatch(timestamp: record.timestamp, codex: record.context)) }
        for record in opencode { consider(record.timestamp, InstallMatch(timestamp: record.timestamp, opencode: record.context)) }
        for record in shell { consider(record.timestamp, InstallMatch(timestamp: record.timestamp, shell: record)) }
        return best?.match
    }

    /// The latest matching command from a shell history that records no times.
    private func untimedShellMatch(
        fsTime: Date?,
        candidates: [ProvenanceEvidence.InstallCommandRecord]
    ) -> InstallMatch? {
        guard fsTime != nil, let record = candidates.last(where: { $0.timestamp == nil }) else { return nil }
        return InstallMatch(timestamp: nil, shell: record)
    }

    /// Buckets agent-session records by manager and normalized package name,
    /// recovering the same scope hints as shell records from the original Bash
    /// invocation. Applies to Claude Code, Codex, and opencode records alike.
    ///
    /// A collector record remains useful even if its original command can no
    /// longer be classified in detail. Treat that case as unqualified, never as
    /// guessed scope information.
    private func bucketAgentRecords<Record: AgentInstallRecord>(
        _ records: [Record],
        detector: InstallCommandDetector
    ) -> [PackageKey: [ScopedCandidate<Record>]] {
        var byKey: [PackageKey: [ScopedCandidate<Record>]] = [:]
        var hintsByCommand: [String: [PackageKey: Set<InstallQualifierHint?>]] = [:]
        for record in records where record.timestamp != nil {
            guard !Task.isCancelled else { return [:] }
            let key = PackageKey(manager: record.manager, name: record.packageName)
            // Cached records carry hints derived from the original command,
            // because their stored command text has already been redacted.
            if let precomputed = record.qualifierHints {
                let hints: Set<InstallQualifierHint?> = precomputed.isEmpty ? [nil] : precomputed
                for hint in hints {
                    byKey[key, default: []].append(ScopedCandidate(
                        value: record,
                        qualifierHint: hint
                    ))
                }
                continue
            }
            let command = record.bashInvocation
            if hintsByCommand[command] == nil {
                var hintsByKey: [PackageKey: Set<InstallQualifierHint?>] = [:]
                for detection in detector.detectInstallations(command) {
                    let detectionKey = PackageKey(
                        manager: detection.manager,
                        name: detection.name
                    )
                    hintsByKey[detectionKey, default: []].insert(detection.qualifierHint)
                }
                hintsByCommand[command] = hintsByKey
            }
            let matchingHints = hintsByCommand[command]?[key] ?? []
            let hints: Set<InstallQualifierHint?> = matchingHints.isEmpty ? [nil] : matchingHints
            for hint in hints {
                byKey[key, default: []].append(ScopedCandidate(
                    value: record,
                    qualifierHint: hint
                ))
            }
        }
        return byKey
    }

    /// Hints safe to persist in the file cache: absolute paths go through the
    /// same home-path redaction as evidence (`/Users/me/…` → `~/…`).
    /// ``InstallQualifierHint/matches(_:redactor:)`` compares such a hint with
    /// the equally redacted package qualifier, so scope matching still works.
    static func cacheableQualifierHints(
        _ hints: Set<InstallQualifierHint?>?,
        redactor: ProvenanceRedactor
    ) -> [InstallQualifierHint?] {
        guard let hints, !hints.isEmpty else { return [nil] }
        return hints.map { hint in
            switch hint {
            case .exactPath(let path):
                return .exactPath(InstallQualifierHint.redactedExactPath(path, redactor: redactor))
            case .environment(let path):
                return .environment(redactor.redactPath(path))
            case .executableName, nil:
                return hint
            }
        }
    }

    // MARK: - Co-installed computation

    /// Builds a deterministic, bounded sample for every timestamped package.
    ///
    /// Entries are sorted by install time and then id. Two monotonic pointers
    /// identify each package's ±1-hour window in O(n log n) overall; collecting
    /// at most `coInstalledSampleLimit` ids per package keeps the remaining work
    /// O(n * sampleLimit), even when thousands of packages share a timestamp.
    private func coInstalledSummaries(
        from timedPackages: [TimedPackage]
    ) -> [String: CoInstalledSummary] {
        let sorted = timedPackages.sorted {
            if $0.time == $1.time { return $0.id < $1.id }
            return $0.time < $1.time
        }
        guard !sorted.isEmpty else { return [:] }

        // listedBefore[i]: how many of the first i packages may be listed.
        var listedBefore = [0]
        listedBefore.reserveCapacity(sorted.count + 1)
        for package in sorted { listedBefore.append(listedBefore.last! + (package.isListed ? 1 : 0)) }
        // Positions of listed packages, so runs of dependencies are skipped.
        let listed = sorted.indices.filter { sorted[$0].isListed }

        var summaries: [String: CoInstalledSummary] = [:]
        summaries.reserveCapacity(sorted.count)
        var left = 0
        var right = 0

        for index in sorted.indices {
            guard !Task.isCancelled else { return [:] }
            let package = sorted[index]
            while package.time - sorted[left].time > coInstalledWindow {
                left += 1
            }
            if right < index { right = index }
            while right + 1 < sorted.count,
                  sorted[right + 1].time - package.time <= coInstalledWindow {
                right += 1
            }

            var sampleIds: [String] = []
            let listedInWindow = listed[listedBefore[left]..<listedBefore[right + 1]]
            sampleIds.reserveCapacity(min(coInstalledSampleLimit, listedInWindow.count))
            for candidateIndex in listedInWindow where candidateIndex != index {
                sampleIds.append(sorted[candidateIndex].id)
                if sampleIds.count == coInstalledSampleLimit { break }
            }

            summaries[package.id] = CoInstalledSummary(
                sampleIds: sampleIds,
                totalCount: listedInWindow.count - (package.isListed ? 1 : 0)
            )
        }
        return summaries
    }

    // MARK: - Install-time source label

    private func installTimeSource(for manager: PackageManager) -> String {
        switch manager {
        case .brew, .brewCask:
            return "INSTALL_RECEIPT.json"
        case .pip, .uv:
            return "dist-info mtime"
        case .npm:
            return "package.json mtime"
        default:
            return "directory mtime"
        }
    }
}

private let coInstalledWindow: TimeInterval = 3600
private let coInstalledSampleLimit = 20

private struct TimedPackage {
    let id: String
    let time: TimeInterval
    /// Dependencies come along by themselves; naming dozens of them says
    /// nothing about what the person was doing, so only chosen packages count.
    let isListed: Bool
}

private struct CoInstalledSummary {
    let sampleIds: [String]
    let totalCount: Int

    static let empty = CoInstalledSummary(sampleIds: [], totalCount: 0)
}

private struct ScopedCandidate<Value> {
    let value: Value
    let qualifierHint: InstallQualifierHint?
}

private struct CandidateGroups<Value> {
    let qualified: [Value]
    let unqualified: [Value]
}

private extension InstallQualifierHint {
    func matches(_ packageQualifier: String?, redactor: ProvenanceRedactor) -> Bool {
        guard let packageQualifier else { return false }

        switch self {
        case .exactPath(let commandPath):
            guard packageQualifier.hasPrefix("/") else { return false }
            if !commandPath.hasPrefix("/") {
                // A cached hint whose home prefix was redacted to `~`.
                return commandPath == Self.redactedExactPath(packageQualifier, redactor: redactor)
            }
            return standardizedPath(commandPath) == standardizedPath(packageQualifier)
        case .executableName(let commandName):
            let parts = packageQualifier.split(separator: "/").map(String.init)
            if parts.last == commandName { return true }
            // pyenv and uv keep the version in a folder name:
            // `~/.pyenv/versions/3.12.4/bin/python`.
            let version = commandName.drop { !$0.isNumber }
            guard version.contains(".") else { return false }
            return parts.dropLast().contains { part in
                let folderVersion = part.drop { !$0.isNumber }
                return folderVersion == version
                    || folderVersion.hasPrefix(version + ".")
                    || folderVersion.hasPrefix(version + "-")
            }
        case .environment(let folder):
            let environment = URL(fileURLWithPath: packageQualifier)
                .deletingLastPathComponent().deletingLastPathComponent().path
            if folder.hasPrefix("/") { return standardizedPath(folder) == environment }
            if folder.hasPrefix("~") {
                return folder == redactor.redactPath(environment)
                    || environment.hasSuffix(folder.dropFirst())
            }
            // Relative: the working directory isn't known, so match by name.
            let relative = folder.split(separator: "/").filter { $0 != "." && $0 != ".." }.joined(separator: "/")
            return !relative.isEmpty && environment.hasSuffix("/" + relative)
        }
    }

    private func standardizedPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }
}

/// The one command credited with an install.
private struct InstallMatch {
    var timestamp: Date?
    var shell: ProvenanceEvidence.InstallCommandRecord?
    var claude: ProvenanceEvidence.ClaudeCodeContext?
    var codex: ProvenanceEvidence.CodexContext?
    var opencode: ProvenanceEvidence.OpenCodeContext?
}

// MARK: - Private key type

private struct PackageKey: Hashable {
    let manager: PackageManager
    let name: String

    init(manager: PackageManager, name: String) {
        self.manager = manager
        self.name = PackageIdentity.normalizedName(name, manager: manager)
    }
}

// MARK: - Agent-session record abstraction

/// Uniform view over the three agent session record types so the collector can
/// bucket and match them with a single implementation.
fileprivate protocol AgentInstallRecord {
    var packageName: String { get }
    var manager: PackageManager { get }
    var bashInvocation: String { get }
    var timestamp: Date? { get }
    var qualifierHints: Set<InstallQualifierHint?>? { get }
}

extension InstalledByClaudeCode: AgentInstallRecord {
    var bashInvocation: String { context.bashInvocation }
    var timestamp: Date? { context.timestamp }
}

extension InstalledByCodex: AgentInstallRecord {
    var bashInvocation: String { context.bashInvocation }
    var timestamp: Date? { context.timestamp }
}

extension InstalledByOpenCode: AgentInstallRecord {
    var bashInvocation: String { context.bashInvocation }
    var timestamp: Date? { context.timestamp }
}

extension InstallQualifierHint {
    /// Standardizes an absolute interpreter path, then applies the evidence
    /// path redaction. Used for cached hints and for the qualifier they are
    /// compared with, so both sides are transformed identically.
    static func redactedExactPath(_ path: String, redactor: ProvenanceRedactor) -> String {
        redactor.redactPath(URL(fileURLWithPath: path).standardizedFileURL.path)
    }
}

