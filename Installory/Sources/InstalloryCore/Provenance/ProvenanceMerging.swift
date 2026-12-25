import Foundation

/// When a command can count as the cause of an install.
enum InstallMatchRules {
    /// A command must start before the package appears on disk, by at most an
    /// hour. A few seconds are allowed for clocks that round differently.
    static let window: TimeInterval = 3_600
    static let clockSlack: TimeInterval = 5

    /// Seconds between a command and the install it may have caused, or nil
    /// when it can't have caused it.
    static func distance(command: Date?, install: Date?) -> TimeInterval? {
        guard let command, let install else { return nil }
        let delta = install.timeIntervalSince(command)
        guard delta >= -clockSlack, delta <= window else { return nil }
        return abs(delta)
    }

    /// | install time | command                | result  |
    /// |--------------|------------------------|---------|
    /// | nil          | any                    | unknown |
    /// | present      | none                   | low     |
    /// | present      | present, no time       | medium  |
    /// | present      | more than 5 min before | medium  |
    /// | present      | at most 5 min before   | high    |
    static func confidence(fsInstallTime: Date?, hasCommand: Bool, commandTime: Date?) -> Confidence {
        guard fsInstallTime != nil else { return .unknown }
        guard hasCommand else { return .low }
        guard let distance = distance(command: commandTime, install: fsInstallTime) else { return .medium }
        return distance <= 300 ? .high : .medium
    }
}

/// Why an agent's command counts as failed.
enum CallFailure {
    /// It was refused or interrupted.
    case didNotRun
    /// It ran, and the last part of the line ended with an error.
    case endedWithError

    /// `brew install jq && jq . broken.json` installs jq and then fails, so an
    /// error only rules out an install that nothing came after.
    func meansNotInstalled(isFollowed: Bool) -> Bool {
        self == .didNotRun || !isFollowed
    }
}

/// Result of one aggregate provenance run.
public struct ProvenanceCollectionOutcome: Sendable {
    public let evidence: [ProvenanceEvidence]
    /// True when every agent session file was covered (no budget or record
    /// limit stop, nothing unreadable, not cancelled).
    public let isComplete: Bool
    /// Agent sessions whose whole log was read in this run.
    public let coveredSessionIds: Set<String>

    public init(
        evidence: [ProvenanceEvidence],
        isComplete: Bool,
        coveredSessionIds: Set<String> = []
    ) {
        self.evidence = evidence
        self.isComplete = isComplete
        self.coveredSessionIds = coveredSessionIds
    }

    static let cancelled = ProvenanceCollectionOutcome(evidence: [], isComplete: false)

    /// Combines this run's evidence with what was known before.
    public func merged(with previous: [String: ProvenanceEvidence]) -> [ProvenanceEvidence] {
        Self.merged(
            previous: previous,
            fresh: evidence,
            isComplete: isComplete,
            coveredSessionIds: coveredSessionIds
        )
    }

    /// Combines a run's evidence with what was known before.
    ///
    /// Only packages in `fresh` (the current inventory) are kept, so evidence
    /// for removed packages is dropped. Agents delete old logs (Claude Code
    /// after 30 days) and shells trim their history, so finding nothing now
    /// doesn't undo what was found earlier: a package keeps its earlier
    /// attribution while its install time is unchanged, unless this run found a
    /// closer command. The exception is an earlier attribution to a session in
    /// `coveredSessionIds`: that log is still there, was read in full and no
    /// longer supports it.
    ///
    /// `isComplete` no longer decides anything here, because a finished run
    /// can't see deleted logs either. It stays for existing callers.
    public static func merged(
        previous: [String: ProvenanceEvidence],
        fresh: [ProvenanceEvidence],
        isComplete: Bool,
        coveredSessionIds: Set<String> = []
    ) -> [ProvenanceEvidence] {
        fresh.map { evidence in
            guard let prior = previous[evidence.packageId],
                  prior.hasAttribution,
                  sameInstall(prior.fsInstallTime, evidence.fsInstallTime),
                  !prior.agentAttributions.contains(where: { coveredSessionIds.contains($0.sessionId) })
            else { return evidence }
            if evidence.hasAttribution {
                guard let priorDistance = prior.attributionDistance else { return evidence }
                if let freshDistance = evidence.attributionDistance, freshDistance <= priorDistance {
                    return evidence
                }
            }
            return evidence.replacingAttribution(with: prior)
        }
    }

    private static func sameInstall(_ lhs: Date?, _ rhs: Date?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return true
        case let (lhs?, rhs?): return abs(lhs.timeIntervalSince(rhs)) < 1
        default: return false
        }
    }
}

extension ProvenanceEvidence {
    /// True when any signal says how the package was installed.
    var hasAttribution: Bool {
        installCommand != nil
            || claudeCodeContext != nil
            || codexContext != nil
            || opencodeContext != nil
    }

    /// Seconds between the closest recorded command and the install, or nil
    /// when no recorded command has a usable time.
    var attributionDistance: TimeInterval? {
        (agentAttributions.map(\.timestamp) + [installCommand?.timestamp])
            .compactMap { InstallMatchRules.distance(command: $0, install: fsInstallTime) }
            .min()
    }

    /// This evidence with the install command or agent session of `other`.
    func replacingAttribution(with other: ProvenanceEvidence) -> ProvenanceEvidence {
        ProvenanceEvidence(
            packageId: packageId,
            fsInstallTime: fsInstallTime,
            fsInstallTimeSource: fsInstallTimeSource,
            installCommand: other.installCommand,
            claudeCodeContext: other.claudeCodeContext,
            codexContext: other.codexContext,
            opencodeContext: other.opencodeContext,
            nearbyProjects: nearbyProjects,
            coInstalledWithin1h: coInstalledWithin1h,
            coInstalledWithin1hTotalCount: coInstalledWithin1hTotalCount,
            overallConfidence: other.overallConfidence,
            collectedAt: collectedAt
        )
    }

    /// Applies today's rules to evidence stored by an older version: keeps only
    /// the install command itself instead of the whole command line, drops
    /// commands that ran after the package was already there or that install
    /// nothing, and keeps the closest command when several were stored.
    func cleanedForStorage(packageName: String, manager: PackageManager) -> ProvenanceEvidence {
        func keepable(_ command: String, _ timestamp: Date?) -> (command: String, distance: TimeInterval)? {
            if fsInstallTime != nil, timestamp != nil,
               InstallMatchRules.distance(command: timestamp, install: fsInstallTime) == nil { return nil }
            guard let command = StoredCommandCleaner.installCommand(
                in: command, packageName: packageName, manager: manager
            ) else { return nil }
            return (command, InstallMatchRules.distance(command: timestamp, install: fsInstallTime) ?? .infinity)
        }
        let claude = claudeCodeContext.flatMap { keepable($0.bashInvocation, $0.timestamp) }
        let codex = codexContext.flatMap { keepable($0.bashInvocation, $0.timestamp) }
        let opencode = opencodeContext.flatMap { keepable($0.bashInvocation, $0.timestamp) }
        let shell = installCommand.flatMap { keepable($0.command, $0.timestamp) }
        // First of the closest, in this order: agents before the shell on a tie.
        let kept = [claude, codex, opencode, shell]
        var winner: Int?
        for (index, candidate) in kept.enumerated() {
            guard let candidate else { continue }
            if winner == nil || candidate.distance < kept[winner!]!.distance { winner = index }
        }
        let timestamps = [claudeCodeContext?.timestamp, codexContext?.timestamp, opencodeContext?.timestamp, installCommand?.timestamp]
        return ProvenanceEvidence(
            packageId: packageId,
            fsInstallTime: fsInstallTime,
            fsInstallTimeSource: fsInstallTimeSource,
            installCommand: winner == 3 ? installCommand.map {
                InstallCommandRecord(timestamp: $0.timestamp, command: shell!.command, shell: $0.shell, cwd: $0.cwd)
            } : nil,
            claudeCodeContext: winner == 0 ? claudeCodeContext.map {
                ClaudeCodeContext(
                    sessionId: $0.sessionId, projectPath: $0.projectPath, sessionSummary: $0.sessionSummary,
                    firstUserMessage: nil, bashInvocation: claude!.command, timestamp: $0.timestamp
                )
            } : nil,
            codexContext: winner == 1 ? codexContext.map {
                CodexContext(
                    sessionId: $0.sessionId, projectPath: $0.projectPath, sessionSummary: $0.sessionSummary,
                    firstUserMessage: nil, bashInvocation: codex!.command, timestamp: $0.timestamp
                )
            } : nil,
            opencodeContext: winner == 2 ? opencodeContext.map {
                OpenCodeContext(
                    sessionId: $0.sessionId, projectPath: $0.projectPath, sessionSummary: $0.sessionSummary,
                    firstUserMessage: nil, bashInvocation: opencode!.command, timestamp: $0.timestamp
                )
            } : nil,
            nearbyProjects: nearbyProjects,
            coInstalledWithin1h: coInstalledWithin1h,
            coInstalledWithin1hTotalCount: coInstalledWithin1hTotalCount,
            overallConfidence: InstallMatchRules.confidence(
                fsInstallTime: fsInstallTime,
                hasCommand: winner != nil,
                commandTime: winner.flatMap { timestamps[$0] }
            ),
            collectedAt: collectedAt
        )
    }
}

/// Cuts a stored command line down to the part that installed a package.
enum StoredCommandCleaner {
    /// Returns nil when the line can be read and holds no install of the package.
    static func installCommand(
        in command: String,
        packageName: String,
        manager: PackageManager
    ) -> String? {
        let name = PackageIdentity.normalizedName(packageName, manager: manager)
        let match = InstallCommandDetector().detectInstallations(command).first {
            $0.manager == manager && PackageIdentity.normalizedName($0.name, manager: manager) == name
        }
        if let match { return match.command }
        // Older versions shortened long lines and masked parts of them, so the
        // install may be there but no longer readable. They did find it, so
        // keep the fact and drop the text.
        let isDamaged = command.contains("…") || command.contains("[REDACTED]")
            || ShellCommandSplitter.split(command) == nil
        return isDamaged ? "\(verb(for: manager)) \(packageName) …" : nil
    }

    private static func verb(for manager: PackageManager) -> String {
        switch manager {
        case .brewCask: return "brew install --cask"
        case .npm: return "npm install -g"
        case .uv: return "uv tool install"
        default: return "\(manager.rawValue) install"
        }
    }
}
