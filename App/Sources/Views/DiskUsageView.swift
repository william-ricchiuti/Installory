import Charts
import InstalloryCore
import SwiftUI

/// Explains the logical package payload already measured by bounded scanners.
/// Opening this view performs no filesystem work and never treats missing sizes
/// as zero or as reclaimable disk space.
struct DiskUsageView: View {
    @Environment(AppCoordinator.self) private var coordinator

    private var analysisEmptyState: AnalysisEmptyState {
        AnalysisEmptyState.resolve(
            packageCount: coordinator.packages.count,
            isScanning: coordinator.isScanning,
            isDemoMode: coordinator.isDemoMode,
            scanStatuses: coordinator.scanStatuses
        )
    }

    var body: some View {
        let summary = coordinator.diskUsageSummary

        Group {
            if coordinator.packages.isEmpty {
                AnalysisEmptyStateView(
                    state: analysisEmptyState,
                    noResultsTitle: "No Sizes Measured",
                    noResultsSystemImage: "chart.bar.xaxis",
                    noResultsDescription: "Run a package scan to see how much space your packages use."
                )
            } else if summary.measuredPackageCount == 0 {
                sizeUnavailableState(summary)
            } else {
                usageList(summary)
            }
        }
        .navigationTitle("Disk Usage")
        .onChange(of: summary.largestPackages.map(\.id)) { _, visibleIDs in
            guard let selectedID = coordinator.selectedPackage?.id,
                  !visibleIDs.contains(selectedID) else {
                return
            }
            coordinator.selectedPackage = nil
        }
    }

    private func usageList(_ summary: DiskUsageSummary) -> some View {
        List(selection: selectedPackageID) {
            Section {
                payloadSummary(summary)
                    .selectionDisabled()
            }

            if summary.totalKnownBytes > 0 || summary.totalOverflowed {
                Section("Size on disk by package manager") {
                    managerChart(summary.managers)
                        .frame(minHeight: chartHeight(for: summary.managers.count))
                        .selectionDisabled()
                }
            } else {
                Section {
                    ContentUnavailableView {
                        Label("0 Bytes Measured", systemImage: "shippingbox")
                    } description: {
                        Text("The packages Installory could measure take up no space. Any it couldn\u{2019}t measure are left out.")
                    }
                    .selectionDisabled()
                }
            }

            Section("Largest measured packages") {
                ForEach(summary.largestPackages) { package in
                    largestPackageRow(package)
                        .tag(package.id)
                        .contextMenu {
                            PackageContextMenu(package: package)
                        }
                }
            }

            freeUpSpaceSection()
        }
        .listStyle(.inset)
    }

    private func freeUpSpaceSection() -> some View {
        let bundle = coordinator.freeUpSpaceBundle
        return Section {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Label("Could free up", systemImage: "sparkles")
                        .font(.headline)
                    Spacer(minLength: 12)
                    Text(byteLabel(bundle.totalReclaimableBytes))
                        .font(.title3.weight(.semibold))
                        .accessibilityLabel("Reclaimable, \(byteLabel(bundle.totalReclaimableBytes))")
                }
                Text(freeUpSpaceExplanation(bundle))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button {
                    enterCleanupForFreeUpSpace(bundle)
                } label: {
                    Label("Review and free up", systemImage: "checklist")
                }
                .buttonStyle(.borderedProminent)
                .disabled(bundle.isEmpty)
            }
            .padding(.vertical, 4)
            .selectionDisabled()

            ForEach(bundle.candidates, id: \.package.id) { scored in
                freeUpSpaceRow(scored)
                    .tag(scored.package.id)
                    .contextMenu {
                        PackageContextMenu(package: scored.package)
                    }
            }
        } header: {
            Text("Free up space")
        }
    }

    private func freeUpSpaceExplanation(_ bundle: FreeUpSpaceBundle) -> String {
        if bundle.isEmpty {
            return "No suggestions right now. Packages without a measured size aren\u{2019}t considered."
        }
        let count = bundle.candidates.count
        let them = count == 1 ? "it" : "them"
        return "\(count) \(packageWord(count)) to look at first. No other package Installory found depends on \(them). It can\u{2019}t tell whether you use \(them), so review before removing. There may be more in Possibly Unused."
    }

    private func enterCleanupForFreeUpSpace(_ bundle: FreeUpSpaceBundle) {
        // Search is shared by every list; an old one would hide the selection.
        coordinator.searchQuery = ""
        coordinator.sidebarSelection = .all
        let eligibleIDs = bundle.candidates
            .map(\.package.id)
            .filter { !coordinator.isHidden($0) }
        coordinator.selectedForCleanup = Set(eligibleIDs)
        coordinator.isCleanupMode = true
    }

    private func freeUpSpaceRow(_ scored: CleanupScore) -> some View {
        HStack(spacing: 8) {
            Text(scored.package.name)
                .fontWeight(.semibold)
                .lineLimit(1)
                .help(scored.package.name)
                .layoutPriority(1)
            ManagerBadge(manager: scored.package.manager)
            Spacer(minLength: 8)
            Text(byteLabel(scored.package.sizeBytes ?? 0))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .accessibilityLabel("Size on disk \(byteLabel(scored.package.sizeBytes ?? 0))")
        }
        .padding(.vertical, 2)
    }

    private var selectedPackageID: Binding<Package.ID?> {
        Binding(
            get: { coordinator.selectedPackage?.id },
            set: { id in
                coordinator.selectedPackage = id.flatMap(coordinator.package(id:))
            }
        )
    }

    private func payloadSummary(_ summary: DiskUsageSummary) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Size on disk")
                        .font(.headline)
                    Text(totalLabel(summary))
                        .font(.title2.weight(.semibold))
                        .accessibilityLabel("Size on disk, \(totalLabel(summary))")
                }
                Spacer(minLength: 12)
                if coordinator.isScanning {
                    Label("Updating", systemImage: "arrow.triangle.2.circlepath")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Package measurements are updating")
                }
            }

            Text("\(summary.measuredPackageCount) of \(coordinator.packages.count) packages measured")
                .font(.callout)
                .foregroundStyle(.secondary)

            if summary.unknownPackageCount > 0 {
                Label {
                    Text("Totals exclude \(summary.unknownPackageCount) \(packageWord(summary.unknownPackageCount)) whose size couldn\u{2019}t be measured.")
                } icon: {
                    Image(systemName: "info.circle")
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            }

            Text("Sizes are measured from package files and can differ from Finder or Disk Utility. They are not a promise of space you\u{2019}ll get back.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }

    private func sizeUnavailableState(_ summary: DiskUsageSummary) -> some View {
        ContentUnavailableView {
            Label("Size Data Unavailable", systemImage: "chart.bar.xaxis")
        } description: {
            Text("0 of \(coordinator.packages.count) packages measured. Installory couldn\u{2019}t work out how much space they use.")
        }
    }

    private func managerChart(_ usages: [ManagerDiskUsage]) -> some View {
        Chart(usages, id: \.manager) { usage in
            BarMark(
                x: .value("Measured bytes", usage.knownBytes),
                y: .value("Package manager", usage.manager.displayName)
            )
            .foregroundStyle(usage.manager.badgeColor)
            .annotation(position: .trailing, alignment: .leading) {
                Text(managerValueLabel(usage))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .accessibilityLabel(usage.manager.displayName)
            .accessibilityValue(managerAccessibilityValue(usage))
        }
        .chartYScale(domain: usages.map { $0.manager.displayName })
        .chartXAxisLabel("Size on disk (bytes)")
        .accessibilityLabel("Size on disk by package manager")
        .padding(.trailing, 130)
    }

    private func largestPackageRow(_ package: Package) -> some View {
        HStack(spacing: 8) {
            Text(package.name)
                .fontWeight(.semibold)
                .lineLimit(1)
                .help(package.name)
                .layoutPriority(1)
            ManagerBadge(manager: package.manager)
            Spacer(minLength: 8)
            Text(byteLabel(package.sizeBytes ?? 0))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .accessibilityLabel("Size on disk \(byteLabel(package.sizeBytes ?? 0))")
        }
        .padding(.vertical, 2)
    }

    private func totalLabel(_ summary: DiskUsageSummary) -> String {
        summary.totalOverflowed
            ? "Exceeds supported display range"
            : byteLabel(summary.totalKnownBytes)
    }

    private func managerValueLabel(_ usage: ManagerDiskUsage) -> String {
        usage.overflowed
            ? "Exceeds supported display range"
            : byteLabel(usage.knownBytes)
    }

    private func managerAccessibilityValue(_ usage: ManagerDiskUsage) -> String {
        "\(managerValueLabel(usage)) across \(usage.measuredPackageCount) measured \(packageWord(usage.measuredPackageCount))"
    }

    private func byteLabel(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func packageWord(_ count: Int) -> String {
        count == 1 ? "package" : "packages"
    }

    private func chartHeight(for managerCount: Int) -> CGFloat {
        max(180, CGFloat(managerCount) * 38)
    }
}

#Preview {
    let coordinator = AppCoordinator()
    coordinator.enterDemoMode()
    coordinator.sidebarSelection = .diskUsage
    return DiskUsageView()
        .environment(coordinator)
        .frame(width: 620, height: 700)
}
