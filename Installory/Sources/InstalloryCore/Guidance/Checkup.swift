import Foundation

/// One of the four areas the Home "Checkup" reports on.
public enum CheckupArea: String, Sendable, Equatable, Hashable, CaseIterable {
    case installedTools
    case aiTools
    case secrets
    case space
}

public enum CheckupStatus: String, Sendable, Equatable, Hashable {
    /// Nothing needs doing.
    case good
    /// Worth a look.
    case attention
    /// Not checked (yet) — the detail says what to grant or enable.
    case unknown
}

/// A plain-English status row for the Home screen.
public struct CheckupRow: Sendable, Equatable, Hashable, Identifiable {
    public let area: CheckupArea
    public let status: CheckupStatus
    /// Short summary, e.g. "122 tools, 3 duplicates".
    public let headline: String
    /// One sentence a beginner understands.
    public let detail: String
    /// Optional call to action. The app switches on this, never on the title.
    public let action: CheckupAction?

    /// Button text for `action`, e.g. "Review duplicates".
    public var actionTitle: String? { action?.title }

    public var id: CheckupArea { area }

    public init(area: CheckupArea, status: CheckupStatus, headline: String, detail: String, action: CheckupAction?) {
        self.area = area
        self.status = status
        self.headline = headline
        self.detail = detail
        self.action = action
    }
}

/// What a checkup row's button does. Typed so the app routes on the case,
/// not on display text that copy edits could change.
public enum CheckupAction: String, Sendable, Equatable, Hashable, CaseIterable {
    case grantHomeAccess
    case openSettings
    case scan
    case reviewDuplicates
    case seePossiblyUnused
    case seeThisWeeksInstalls
    case reviewAITools
    case seeAINotes
    case reviewKeys
    case reviewSpace
    case freeUpSpace

    public var title: String {
        switch self {
        case .grantHomeAccess: "Grant access"
        case .openSettings: "Open Settings"
        case .scan: "Scan now"
        case .reviewDuplicates: "Review duplicates"
        case .seePossiblyUnused: "See possibly unused"
        case .seeThisWeeksInstalls: "See this week's installs"
        case .reviewAITools: "Review AI tools"
        case .seeAINotes: "See notes"
        case .reviewKeys: "Review keys"
        case .reviewSpace: "Review"
        case .freeUpSpace: "Free up space"
        }
    }
}

/// Counts of agent / MCP-server findings by severity.
public struct CheckupFindingCounts: Sendable, Equatable, Hashable {
    public let high: Int
    public let medium: Int
    public let low: Int

    public init(high: Int = 0, medium: Int = 0, low: Int = 0) {
        self.high = high
        self.medium = medium
        self.low = low
    }

    public var total: Int { high + medium + low }
}

/// Something Installory could not look at, which limits what the Checkup can say.
public enum CheckupCoverageGap: Sendable, Equatable, Hashable {
    /// The home folder has not been granted, so per-user tools and agent config are invisible.
    case homeFolderNotGranted
    /// Anything else, such as a package manager whose scan failed. The text is
    /// a short name shown to the user, e.g. "npm".
    case other(String)
}

/// Plain values the Home screen already has; `Checkup.make(from:)` turns them into rows.
public struct CheckupInput: Sendable, Equatable {
    public var packageCount: Int
    public var duplicateGroupCount: Int
    /// Duplicate groups with `DuplicateSeverity.active` (a real PATH clash).
    public var highSeverityDuplicateCount: Int
    public var reviewCandidateCount: Int
    public var aiInstalledThisWeekCount: Int
    /// nil = agent / MCP config not scanned.
    public var agentFindings: CheckupFindingCounts?
    /// Secrets written in plain text in AI tool settings (MCP env, headers,
    /// arguments, agent settings `env`). nil = not checked. Project `.env`
    /// files are not part of this count.
    public var exposedSecretCount: Int?
    /// AI tool settings files that couldn't be read (too large, invalid or
    /// refused). Keys in them weren't checked, so "no keys" can't be claimed.
    public var unreadableSettingsFileCount: Int
    public var reclaimableBytes: Int64
    /// Tools behind `reclaimableBytes`: the measured ones Installory lists first.
    public var safeToRemoveCount: Int
    /// Every tool with a "safe" verdict, measured or not. nil when the caller
    /// only knows `safeToRemoveCount`.
    public var totalSafeToRemoveCount: Int?
    public var coverageGaps: [CheckupCoverageGap]

    public init(
        packageCount: Int,
        duplicateGroupCount: Int = 0,
        highSeverityDuplicateCount: Int = 0,
        reviewCandidateCount: Int = 0,
        aiInstalledThisWeekCount: Int = 0,
        agentFindings: CheckupFindingCounts? = nil,
        exposedSecretCount: Int? = nil,
        unreadableSettingsFileCount: Int = 0,
        reclaimableBytes: Int64 = 0,
        safeToRemoveCount: Int = 0,
        totalSafeToRemoveCount: Int? = nil,
        coverageGaps: [CheckupCoverageGap] = []
    ) {
        self.packageCount = packageCount
        self.duplicateGroupCount = duplicateGroupCount
        self.highSeverityDuplicateCount = highSeverityDuplicateCount
        self.reviewCandidateCount = reviewCandidateCount
        self.aiInstalledThisWeekCount = aiInstalledThisWeekCount
        self.agentFindings = agentFindings
        self.exposedSecretCount = exposedSecretCount
        self.unreadableSettingsFileCount = unreadableSettingsFileCount
        self.reclaimableBytes = reclaimableBytes
        self.safeToRemoveCount = safeToRemoveCount
        self.totalSafeToRemoveCount = totalSafeToRemoveCount
        self.coverageGaps = coverageGaps
    }
}

/// Builds the four Home "Checkup" rows. Pure and deterministic (apart from
/// `ByteCountFormatter`'s locale formatting of sizes).
public enum Checkup {
    /// Space at or above this is flagged `.attention`; below it is `.good`.
    public static let spaceAttentionThresholdBytes: Int64 = 1_000_000_000

    /// Rows in fixed order: installed tools, AI tools, secrets, space.
    public static func make(from input: CheckupInput) -> [CheckupRow] {
        [
            installedToolsRow(input),
            aiToolsRow(input),
            secretsRow(input),
            spaceRow(input),
        ]
    }

    /// Size formatting used by the Checkup copy.
    public static func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useKB, .useMB, .useGB, .useTB]
        return formatter.string(fromByteCount: bytes)
    }

    // MARK: - Rows

    static func installedToolsRow(_ input: CheckupInput) -> CheckupRow {
        let homeMissing = input.coverageGaps.contains(.homeFolderNotGranted)

        if input.packageCount == 0 {
            return CheckupRow(
                area: .installedTools,
                status: .unknown,
                headline: "No tools found yet",
                detail: homeMissing
                    ? "Grant access to your home folder in Settings so Installory can see the tools you've installed."
                    : "Run a scan to see the developer tools installed on this Mac.",
                action: homeMissing ? .grantHomeAccess : .scan
            )
        }

        var headline = count(input.packageCount, "tool")
        if input.duplicateGroupCount > 0 {
            headline += ", " + count(input.duplicateGroupCount, "duplicate")
        }

        if input.highSeverityDuplicateCount > 0 {
            let clashing = input.highSeverityDuplicateCount
            return CheckupRow(
                area: .installedTools,
                status: .attention,
                headline: headline,
                detail: clashing == 1
                    ? "One tool is installed twice and the copies clash, so a command might run a different version than you expect."
                    : "\(clashing) tools are installed more than once and the copies clash, so some commands might run a different version than you expect.",
                action: .reviewDuplicates
            )
        }

        // Anything that wasn't looked at could clash, so none of the rows below
        // may say "good" while there is a gap.
        if homeMissing {
            return CheckupRow(
                area: .installedTools,
                status: .unknown,
                headline: headline,
                detail: "Not fully checked: tools in your home folder aren't counted until you grant access in Settings.",
                action: .grantHomeAccess
            )
        }

        if let missed = uncheckedNames(input) {
            return CheckupRow(
                area: .installedTools,
                status: .unknown,
                headline: headline,
                detail: "Not fully checked: Installory couldn't check \(missed), so tools from there aren't counted. Scan again to retry.",
                action: .scan
            )
        }

        // The app doesn't see the PATH your Terminal uses, so it can't promise
        // that copies which look fine from here don't clash there.
        if input.duplicateGroupCount > 0 {
            return CheckupRow(
                area: .installedTools,
                status: .unknown,
                headline: headline,
                detail: "Some tools are installed more than once. Installory can't always tell which copy your Terminal runs, so check the ones you use.",
                action: .reviewDuplicates
            )
        }

        return CheckupRow(
            area: .installedTools,
            status: .good,
            headline: headline,
            detail: input.reviewCandidateCount > 0
                ? "No tool was found under two package managers, and \(count(input.reviewCandidateCount, "tool")) that nothing else needs can be reviewed when you have time."
                : "No tool was found under two package managers.",
            action: input.reviewCandidateCount > 0 ? .seePossiblyUnused : nil
        )
    }

    static func aiToolsRow(_ input: CheckupInput) -> CheckupRow {
        guard let findings = input.agentFindings else {
            if input.coverageGaps.contains(.homeFolderNotGranted) {
                return CheckupRow(
                    area: .aiTools,
                    status: .unknown,
                    headline: "Not checked yet",
                    detail: "Grant access to your home folder in Settings so Installory can check your AI agent setup and MCP servers.",
                    action: .grantHomeAccess
                )
            }
            // Nothing is blocking the check; it simply hasn't run yet (the AI
            // setup check runs as part of a scan once the home folder is granted).
            let aiWeek = input.aiInstalledThisWeekCount
            if aiWeek > 0 {
                return CheckupRow(
                    area: .aiTools,
                    status: .unknown,
                    headline: "\(count(aiWeek, "tool")) added by AI this week",
                    detail: "Your AI agent settings haven't been checked yet, but you can glance at what your agents installed this week.",
                    action: .seeThisWeeksInstalls
                )
            }
            return CheckupRow(
                area: .aiTools,
                status: .unknown,
                headline: "Not checked yet",
                detail: "Run a scan to check your AI agent settings and MCP servers.",
                action: .scan
            )
        }

        let serious = findings.high + findings.medium
        if serious > 0 {
            return CheckupRow(
                area: .aiTools,
                status: .attention,
                headline: count(serious, "problem") + " found",
                detail: findings.high > 0
                    ? "Some of your AI agent settings have problems that can stop tools from working or expose more than you intended."
                    : "Some of your AI agent settings could be tidied up so your tools behave predictably.",
                action: .reviewAITools
            )
        }

        // Results from before access was taken away, or from part of the files.
        if input.coverageGaps.contains(.homeFolderNotGranted) {
            return CheckupRow(
                area: .aiTools,
                status: .unknown,
                headline: "Not fully checked",
                detail: "Grant access to your home folder in Settings so Installory can check all of your AI agent settings.",
                action: .grantHomeAccess
            )
        }
        if input.unreadableSettingsFileCount > 0 {
            return CheckupRow(
                area: .aiTools,
                status: .unknown,
                headline: "Not fully checked",
                detail: "No problems found, but \(count(input.unreadableSettingsFileCount, "settings file")) couldn't be read completely. AI Setup lists which.",
                action: .reviewAITools
            )
        }

        let aiWeek = input.aiInstalledThisWeekCount
        if aiWeek > 0 {
            return CheckupRow(
                area: .aiTools,
                status: .good,
                headline: "\(count(aiWeek, "tool")) added by AI this week",
                detail: "Your AI agent setup looks healthy; glance at this week's installs to make sure you meant to add them.",
                action: .seeThisWeeksInstalls
            )
        }

        return CheckupRow(
            area: .aiTools,
            status: .good,
            headline: findings.low > 0 ? count(findings.low, "minor note") : "No problems found",
            detail: findings.low > 0
                ? "Your AI agent setup looks healthy, with a few small notes you can ignore for now."
                : "Your AI agent setup and MCP servers look healthy.",
            action: findings.low > 0 ? .seeAINotes : nil
        )
    }

    static func secretsRow(_ input: CheckupInput) -> CheckupRow {
        guard let exposed = input.exposedSecretCount else {
            let detail: String
            let action: CheckupAction
            if input.coverageGaps.contains(.homeFolderNotGranted) {
                detail = "Grant access to your home folder in Settings so Installory can look for API keys saved in plain text."
                action = .grantHomeAccess
            } else {
                // Not blocked, just not run yet: the check runs with a scan.
                return CheckupRow(
                    area: .secrets,
                    status: .unknown,
                    headline: "Not checked yet",
                    detail: "Run a scan to look for API keys written in plain text in your AI tools' settings.",
                    action: .scan
                )
            }
            return CheckupRow(area: .secrets, status: .unknown, headline: "Not checked yet", detail: detail, action: action)
        }

        if exposed > 0 {
            return CheckupRow(
                area: .secrets,
                status: .attention,
                headline: count(exposed, "key") + " in AI tool settings",
                detail: "Some API keys are written in plain text in your AI tools' settings, where other programs could read them; replace them with new keys and store them somewhere safer.",
                action: .reviewKeys
            )
        }

        if input.coverageGaps.contains(.homeFolderNotGranted) {
            return CheckupRow(
                area: .secrets,
                status: .unknown,
                headline: "Not fully checked",
                detail: "Grant access to your home folder in Settings so Installory can look for API keys saved in plain text.",
                action: .grantHomeAccess
            )
        }

        if input.unreadableSettingsFileCount > 0 {
            let files = count(input.unreadableSettingsFileCount, "settings file")
            return CheckupRow(
                area: .secrets,
                status: .unknown,
                headline: "Not fully checked",
                detail: "No keys found, but \(files) couldn't be read completely (too large or not valid), so some keys may have been missed. AI Setup lists which.",
                action: .reviewAITools
            )
        }

        return CheckupRow(
            area: .secrets,
            status: .good,
            headline: "No keys in AI tool settings",
            detail: "Installory found no API key written in plain text in the settings of the AI tools it checks. (It doesn't check project .env files.)",
            action: nil
        )
    }

    static func spaceRow(_ input: CheckupInput) -> CheckupRow {
        if input.packageCount == 0 {
            return CheckupRow(
                area: .space,
                status: .unknown,
                headline: "Not measured yet",
                detail: "Run a scan to see how much space your developer tools use.",
                action: nil
            )
        }

        let listed = input.safeToRemoveCount
        let total = max(input.totalSafeToRemoveCount ?? listed, listed)
        let homeMissing = input.coverageGaps.contains(.homeFolderNotGranted)
        let missed = homeMissing ? "your home folder" : uncheckedNames(input)

        if total == 0 {
            if let missed {
                return CheckupRow(
                    area: .space,
                    status: .unknown,
                    headline: "Not fully checked",
                    detail: "Nothing to free up in what was scanned, but Installory couldn't check \(missed).",
                    action: homeMissing ? .grantHomeAccess : .scan
                )
            }
            return CheckupRow(
                area: .space,
                status: .good,
                headline: "Nothing to free up",
                detail: "None of your tools are both unused by others and safe to remove right now.",
                action: nil
            )
        }

        if listed == 0 || input.reclaimableBytes <= 0 {
            return CheckupRow(
                area: .space,
                status: .unknown,
                headline: "\(count(total, "tool")) safe to remove",
                detail: "Their sizes haven't been measured, so Installory can't say how much space you'd get back.",
                action: .reviewSpace
            )
        }

        let size = formatBytes(input.reclaimableBytes)
        let isLarge = input.reclaimableBytes >= spaceAttentionThresholdBytes
        // The list Installory measures is a short "start here" list, so say
        // when there are more tools behind it.
        var detail = total > listed
            ? "Removing the top \(listed) of \(count(total, "tool")) that nothing else needs would give back about \(size)."
            : "Removing \(count(listed, "tool")) that nothing else needs would give back about \(size)."
        if let missed { detail += " Installory couldn't check \(missed), so there may be more." }
        return CheckupRow(
            area: .space,
            status: isLarge ? .attention : (missed == nil ? .good : .unknown),
            headline: total > listed ? "At least \(size) can be freed" : "\(size) can be freed",
            detail: detail,
            action: .freeUpSpace
        )
    }

    // MARK: - Helpers

    /// "npm", "npm and Homebrew" or "npm, Homebrew and pip" for whatever a scan
    /// couldn't cover, or nil when there is nothing to report.
    static func uncheckedNames(_ input: CheckupInput) -> String? {
        var names: [String] = []
        for case .other(let name) in input.coverageGaps where !name.isEmpty && !names.contains(name) {
            names.append(name)
        }
        guard let last = names.last else { return nil }
        return names.count == 1 ? last : names.dropLast().joined(separator: ", ") + " and " + last
    }

    static func count(_ n: Int, _ singular: String) -> String {
        "\(n) \(n == 1 ? singular : singular + "s")"
    }
}
