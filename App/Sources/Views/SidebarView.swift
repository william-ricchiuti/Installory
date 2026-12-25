import InstalloryCore
import SwiftUI

struct SidebarView: View {
    @Environment(AppCoordinator.self) private var coordinator

    var body: some View {
        @Bindable var coordinator = coordinator

        List(selection: $coordinator.sidebarSelection) {
            homeSection
            packageManagerSection
            scanCoverageSection
            directoryAccessSection
            snapshotsSection
        }
        .listStyle(.sidebar)
        .navigationSplitViewColumnWidth(min: 220, ideal: 240, max: 360)
        .navigationTitle("Installory")
        .safeAreaInset(edge: .bottom) {
            bottomBar
        }
    }

    // MARK: - Home section

    private var homeSection: some View {
        Section {
            NavigationLink(value: SidebarSelection.dashboard) {
                Label("Home", systemImage: "house")
            }
            // No .badge or other modifiers on this NavigationLink: on macOS they
            // broke List selection, so clicking the row never opened AI Setup.
            // The count is drawn inside the label instead.
            NavigationLink(value: SidebarSelection.aiSetup) {
                HStack(spacing: 4) {
                    Label("AI Setup", systemImage: "cpu")
                    Spacer(minLength: 0)
                    if coordinator.aiSetupAttentionCount > 0 {
                        Text("\(coordinator.aiSetupAttentionCount)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .help("Your MCP servers, AI instruction files and agent permissions (\u{2318}3)")
                .accessibilityElement(children: .combine)
                .accessibilityValue(aiSetupBadgeAccessibilityValue)
            }
            if !coordinator.projectWorkspaces.isEmpty {
                NavigationLink(value: SidebarSelection.projects) {
                    Label("Projects (\(coordinator.projectWorkspaces.count))", systemImage: "folder")
                }
            }
        }
    }

    private var aiSetupBadgeAccessibilityValue: String {
        let count = coordinator.aiSetupAttentionCount
        switch count {
        case 0: return ""
        case 1: return "1 thing to look at"
        default: return "\(count) things to look at"
        }
    }

    // MARK: - Package Managers section (Task F)

    private var packageManagerSection: some View {
        let inventoryIndex = coordinator.inventoryIndex
        return Section("Package Managers") {
            NavigationLink(value: SidebarSelection.all) {
                Label("All packages (\(coordinator.packages.count))", systemImage: "tray.full")
            }

            ForEach(visibleManagers, id: \.self) { manager in
                let count = inventoryIndex.managerCounts[manager, default: 0]
                NavigationLink(value: SidebarSelection.manager(manager)) {
                    Label {
                        HStack(spacing: 4) {
                            Text("\(manager.displayName) (\(count))")
                            Spacer(minLength: 0)
                            managerStatusBadge(manager: manager)
                        }
                    } icon: {
                        Image(systemName: manager.sidebarSymbol)
                    }
                }
            }

            let readOnlyCount = inventoryIndex.readOnlyCount
            if readOnlyCount > 0 {
                NavigationLink(value: SidebarSelection.readOnly) {
                    Label("Read-only (\(readOnlyCount))", systemImage: "lock")
                }
            }

            // The number counts tools under two package managers. The row also
            // shows for one package in several places, which has no number.
            let duplicateCount = coordinator.duplicateGroups.count
            if duplicateCount > 0 || !coordinator.multiLocationGroups.isEmpty {
                NavigationLink(value: SidebarSelection.duplicates) {
                    Label(
                        duplicateCount > 0 ? "Duplicates (\(duplicateCount))" : "Duplicates",
                        systemImage: "doc.on.doc"
                    )
                }
            }

            let orphanCount = coordinator.orphanedPackages.count
            if orphanCount > 0 {
                NavigationLink(value: SidebarSelection.orphans) {
                    Label("Possibly Unused (\(orphanCount))", systemImage: "leaf.circle")
                }
            }

            let skillCount = coordinator.agentSkillPackages.count
            if skillCount > 0 {
                NavigationLink(value: SidebarSelection.skills) {
                    Label("Skills (\(skillCount))", systemImage: "wand.and.stars")
                }
            }

            if !coordinator.packages.isEmpty {
                NavigationLink(value: SidebarSelection.diskUsage) {
                    Label("Disk Usage", systemImage: "chart.bar.xaxis")
                }
            }

            if coordinator.isDemoMode || coordinator.provenanceCollection {
                let aiCount = coordinator.aiInstalledPackages.count
                if aiCount > 0 {
                    NavigationLink(value: SidebarSelection.aiInstalled) {
                        Label("AI Installed (\(aiCount))", systemImage: "sparkles")
                    }
                }
            }
        }
    }

    // MARK: - Directory Access section (Tasks F + G)

    @ViewBuilder
    private var directoryAccessSection: some View {
        Section("Directory Access") {
            // Task G: stale bookmarks with Re-grant affordance
            let stalePaths = coordinator.folderAccess.staleBookmarkPaths.sorted()
            ForEach(stalePaths, id: \.self) { path in
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(URL(fileURLWithPath: path).lastPathComponent)
                            .lineLimit(1)
                        HStack(spacing: 4) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                                .accessibilityHidden(true)
                            Text("Access lost — directory moved or revoked")
                                .foregroundStyle(.secondary)
                        }
                        .font(.caption)
                    }
                    Spacer(minLength: 0)
                    Button("Re-grant") {
                        Task { await coordinator.grantDirectory(suggestedPath: path) }
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .help("Re-open the access panel for \(path)")
                }
                .selectionDisabled()
                .contextMenu { removeAccessButton(path: path) }
            }

            // Active grants
            let granted = coordinator.grantedDirectories
            if granted.isEmpty && stalePaths.isEmpty {
                Text("No directories granted")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .selectionDisabled()
            } else {
                ForEach(granted) { dir in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(dir.displayPath)
                            .lineLimit(1)
                            .truncationMode(.head)
                        Text(dir.managersUnlocked)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .selectionDisabled()
                    .help("\(dir.path)\nControl-click to remove access.")
                    .contextMenu { removeAccessButton(path: dir.path) }
                }
            }
        }
    }

    private func removeAccessButton(path: String) -> some View {
        Button("Remove Access", systemImage: "minus.circle", role: .destructive) {
            // The grant that covers the home folder also feeds install history,
            // so take the route that stops a running history read first.
            let homeGrant = coordinator.folderAccess.grantedPath(covering: UserHome.directory.path)
            if path == homeGrant {
                coordinator.revokeProvenanceAccess()
            } else {
                coordinator.folderAccess.remove(path: path)
            }
        }
        .disabled(coordinator.isScanning)
    }

    // MARK: - Snapshots section

    @ViewBuilder
    private var snapshotsSection: some View {
        Section("Snapshots") {
            if coordinator.snapshots.isEmpty {
                Text("No snapshots yet")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .selectionDisabled()
            } else {
                ForEach(coordinator.snapshots) { snapshot in
                    NavigationLink(value: SidebarSelection.snapshot(snapshot.id)) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(snapshotReasonLabel(snapshot.reason))
                                .fontWeight(.medium)
                                .lineLimit(1)
                            Text(relativeDate(snapshot.createdAt))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private func snapshotReasonLabel(_ reason: SnapshotReason) -> String {
        reason.displayName
    }

    // MARK: - Scan coverage section

    @ViewBuilder
    private var scanCoverageSection: some View {
        let coverage = coordinator.scanCoverage
        if !coverage.isEmpty {
            Section("Scan Coverage") {
                ForEach(coverage, id: \.manager) { entry in
                    HStack(spacing: 6) {
                        Image(systemName: coverageIcon(entry.status))
                            .foregroundStyle(coverageColor(entry.status))
                            .imageScale(.small)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(entry.manager.displayName)
                                .font(.caption)
                            Text(coverageDetail(entry.status))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        // On the text only, so VoiceOver can still reach the
                        // Add Folder menu in the same row.
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(entry.manager.displayName): \(coverageDetail(entry.status))")
                        Spacer(minLength: 0)
                        if entry.status.isAccessNeeded {
                            addFolderMenu {
                                Text("Add Folder")
                                    .font(.caption2)
                            }
                            .accessibilityLabel("Add a folder for \(entry.manager.displayName)")
                        }
                    }
                    .selectionDisabled()
                    .help(coverageDetail(entry.status))
                }
            }
        }
    }

    private func coverageIcon(_ status: ScannerStatus) -> String {
        switch status {
        case .succeeded:  return "checkmark.circle.fill"
        case .skipped where status.isAccessNeeded: return "lock.circle"
        case .skipped:    return "minus.circle"
        case .failed:     return "xmark.octagon.fill"
        case .timedOut:   return "clock.badge.exclamationmark"
        }
    }

    private func coverageColor(_ status: ScannerStatus) -> Color {
        switch status {
        case .succeeded: return .green
        case .skipped where status.isAccessNeeded: return .orange
        case .skipped:   return .secondary
        case .failed:    return .red
        case .timedOut:  return .orange
        }
    }

    private func coverageDetail(_ status: ScannerStatus) -> String {
        switch status {
        case .succeeded(let count, _):
            return "\(count) package\(count == 1 ? "" : "s")"
        case .skipped where status.isAccessNeeded:
            return ScannerStatus.friendlyAccessNeededDescription
        case .skipped:
            return ScannerStatus.friendlySkipDescription
        case .failed(let reason, _):
            return reason
        case .timedOut:
            return "Scan took too long and was stopped"
        }
    }

    private func relativeDate(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    // MARK: - Bottom bar

    private var bottomBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            if coordinator.isDemoMode {
                HStack(spacing: 6) {
                    Label("Demo data", systemImage: "wand.and.stars")
                        .font(.caption.weight(.medium))
                    Spacer(minLength: 0)
                    Button("Exit") {
                        coordinator.exitDemoMode()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .help("Exit demo mode and scan your own Mac")
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.accentColor.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }

            Text(coordinator.statusSummary)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)

            if coordinator.isCollectingInstallHistory {
                HStack(spacing: 4) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("Updating install history\u{2026}")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
            }

            // Re-evaluated every 30 seconds so "Last scanned 1 minute ago"
            // doesn't freeze while the window stays open.
            TimelineView(.periodic(from: .now, by: 30)) { context in
                if let summary = coordinator.lastScanSummary(relativeTo: context.date) {
                    Text(summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            addFolderMenu {
                Label("Add Folder", systemImage: "folder.badge.plus")
                    .font(.callout)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.bar)
    }

    /// "Add Folder" menu: recommended grants plus a custom folder picker.
    private func addFolderMenu<MenuLabel: View>(@ViewBuilder label: () -> MenuLabel) -> some View {
        Menu {
            Section("Recommended") {
                DirectoryGrantsView()
            }
            Divider()
            Button("Custom Folder\u{2026}", systemImage: "folder") {
                Task { await coordinator.grantCustomDirectory() }
            }
        } label: {
            label()
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Grant read access to a recommended or custom folder")
    }

    // MARK: - Helpers (Task F)

    /// Managers to show in the sidebar.
    ///
    /// Rule: show if the manager has ≥1 package from the current scan, OR its status
    /// is `.failed`/`.timedOut` (surfacing errors even when N=0). Managers with
    /// `.succeeded(count: 0)` or `.skipped` stay hidden — clean noise reduction.
    private var visibleManagers: [PackageManager] {
        let hasPackages = coordinator.inventoryIndex.packageManagers
        return PackageManager.allCases.filter { manager in
            if hasPackages.contains(manager) { return true }
            if let status = coordinator.scanStatuses[manager] {
                switch status {
                case .failed, .timedOut: return true
                default: return false
                }
            }
            return false
        }
    }

    /// Returns a non-nil warning message when the manager's last scan failed or timed out.
    private func scanWarning(for manager: PackageManager) -> String? {
        guard let status = coordinator.scanStatuses[manager] else { return nil }
        switch status {
        case .failed(let reason, _): return reason
        case .timedOut: return "Scan timed out"
        default: return nil
        }
    }

    @ViewBuilder
    private func managerStatusBadge(manager: PackageManager) -> some View {
        if let warning = scanWarning(for: manager) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .imageScale(.small)
                .help(warning)
                .accessibilityLabel("\(manager.displayName) scan warning: \(warning)")
        }
    }
}

#Preview {
    NavigationSplitView {
        SidebarView()
    } content: {
        Text("List")
    } detail: {
        Text("Detail")
    }
    .environment(AppCoordinator())
    .frame(width: 900, height: 600)
}
