import InstalloryCore
import SwiftUI

extension PackageManager {
    var displayName: String {
        switch self {
        case .brew: "Homebrew"
        case .brewCask: "Homebrew Cask"
        case .pip: "pip"
        case .pipx: "pipx"
        case .uv: "uv tools"
        case .npm: "npm"
        case .cargo: "Cargo"
        case .gem: "RubyGems"
        case .mas: "Mac App Store"
        case .agentSkill: "Agent Skills"
        case .agentCli: "Agent CLIs"
        case .editorExtension: "Editor Extensions"
        }
    }

    var badgeLabel: String {
        switch self {
        case .brew: "brew"
        case .brewCask: "app"
        case .pip: "pip"
        case .pipx: "pipx"
        case .uv: "uv"
        case .npm: "npm"
        case .cargo: "cargo"
        case .gem: "gem"
        case .mas: "App Store"
        case .agentSkill: "skill"
        case .agentCli: "AI tool"
        case .editorExtension: "ext"
        }
    }

    // Accessible, distinct badge colors. brew/brewCask share amber (both are Homebrew).
    var badgeColor: Color {
        switch self {
        case .brew, .brewCask: Color(red: 0.85, green: 0.55, blue: 0.05)
        case .pip, .pipx, .uv: Color(red: 0.20, green: 0.45, blue: 0.90)
        case .npm: Color(red: 0.85, green: 0.15, blue: 0.15)
        case .cargo: Color(red: 0.60, green: 0.30, blue: 0.10)
        case .gem: Color(red: 0.75, green: 0.10, blue: 0.50)
        case .mas: Color(red: 0.45, green: 0.20, blue: 0.85)
        case .agentSkill: Color(red: 0.20, green: 0.70, blue: 0.60)
        case .agentCli: Color(red: 0.30, green: 0.60, blue: 0.90)
        case .editorExtension: Color(red: 0.85, green: 0.55, blue: 0.85)
        }
    }

    var sidebarSymbol: String {
        switch self {
        case .brew, .brewCask: "shippingbox"
        case .pip, .pipx, .uv: "terminal"
        case .npm: "globe"
        case .cargo: "shippingbox.fill"
        case .gem: "sparkles"
        case .mas: "app.badge"
        case .agentSkill: "wand.and.stars"
        case .agentCli: "cpu"
        case .editorExtension: "puzzlepiece.extension"
        }
    }
}

extension ScannerStatus {
    /// Plain sentence for a skipped scanner in Scan Coverage. Raw skip reasons
    /// ("pipx venv directory not granted or not found") are scanner jargon; a
    /// skip always means the same thing to a person: not here, or not shared.
    static let friendlySkipDescription = "Not found on this Mac, or Installory doesn\u{2019}t have access to its folder yet"

    /// Scan Coverage sentence when the tool is present but its folder isn't granted.
    static let friendlyAccessNeededDescription = "Allow access to its folder to include it"

    /// True when the scanner was skipped only because its folder isn't granted
    /// yet (the tool is there; Installory just can't read it).
    var isAccessNeeded: Bool {
        if case .skipped(let reason) = self { return reason == ScanCoordinator.accessNeededReason }
        return false
    }
}

// MARK: - Read-only packages

/// Says who looks after a read-only row, so tools the user installed with pnpm
/// or Bun aren't called parts of macOS.
enum PackageOwnerCopy {
    private enum Owner { case pnpm, bun, homebrew, system }

    private static func owner(of package: Package) -> Owner {
        let qualifier = package.qualifier ?? ""
        switch package.manager {
        case .npm where qualifier.contains("/.bun/"): return .bun
        case .npm where qualifier.contains("/pnpm/global/"): return .pnpm
        case .pip where isInHomebrew(qualifier) || isInHomebrew(package.installPath?.path ?? ""): return .homebrew
        default: return .system
        }
    }

    private static func isInHomebrew(_ path: String) -> Bool {
        path.hasPrefix("/opt/homebrew/") || path.hasPrefix("/usr/local/")
    }

    static func readOnlyLabel(for package: Package) -> String {
        switch owner(of: package) {
        case .pnpm: "Managed by pnpm (read-only)"
        case .bun: "Managed by Bun (read-only)"
        case .homebrew: "Managed by Homebrew (read-only)"
        case .system: "System (read-only)"
        }
    }

    static func readOnlyRemovalText(for package: Package) -> String {
        switch owner(of: package) {
        case .pnpm: "Installed with pnpm. To remove it, run in Terminal: pnpm remove -g \(package.name)"
        case .bun: "Installed with Bun. To remove it, run in Terminal: bun remove -g \(package.name)"
        case .homebrew: "Homebrew installed this for one of its own packages, so remove that package with Homebrew instead."
        case .system: "This is a system package and cannot be removed."
        }
    }

    /// One line for the tooltip of a row that can't be ticked.
    static func readOnlyTooltip(for package: Package) -> String {
        switch owner(of: package) {
        case .pnpm: "\(package.name) was installed with pnpm; remove it with pnpm"
        case .bun: "\(package.name) was installed with Bun; remove it with Bun"
        case .homebrew: "\(package.name) belongs to a Homebrew package; remove that one instead"
        case .system: "\(package.name) is a read-only system package and cannot be removed"
        }
    }
}
