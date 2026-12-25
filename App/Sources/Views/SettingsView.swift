import AppKit
import InstalloryCore
import SwiftUI

struct SettingsView: View {
    @Environment(AppCoordinator.self) private var coordinator

    var body: some View {
        TabView {
            GeneralTab()
                .tabItem { Label("General", systemImage: "gearshape") }

            ScanningTab()
                .tabItem { Label("Scanning", systemImage: "magnifyingglass") }

            PrivacyTab()
                .tabItem { Label("Privacy", systemImage: "hand.raised") }

            AboutTab()
                .tabItem { Label("About", systemImage: "info.circle") }
        }
        .frame(width: 480, height: 360)
    }
}

// MARK: - General

private struct GeneralTab: View {
    @Environment(AppCoordinator.self) private var coordinator

    var body: some View {
        @Bindable var coordinator = coordinator
        Form {
            Section {
                Picker("Snapshot before removing a package", selection: $coordinator.snapshotBeforeRemoval) {
                    ForEach(SnapshotPreference.allCases, id: \.self) { pref in
                        Text(pref.displayName).tag(pref)
                    }
                }
                .pickerStyle(.inline)
                Text("Batch cleanup always captures a snapshot regardless of this setting.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Snapshots")
            }

            Section {
                if coordinator.isDemoMode {
                    Label("Demo mode is on — showing sample data.", systemImage: "wand.and.stars")
                        .foregroundStyle(.secondary)
                    Button("Exit Demo Mode") { coordinator.exitDemoMode() }
                } else {
                    Button("Load Sample Data") { coordinator.enterDemoMode() }
                    Text("Loads a pre-populated sample inventory so you can explore every feature without granting access to any folders.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Demo Mode")
            }

            Section {
                Button("Show Onboarding Again") { coordinator.resetOnboarding() }
                Text("Opens the welcome guide in the main window.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Onboarding")
            }
        }
        .formStyle(.grouped)
        .onChange(of: coordinator.snapshotBeforeRemoval) { _, _ in coordinator.persistSettings() }
    }
}

// MARK: - Scanning

private struct ScanningTab: View {
    @Environment(AppCoordinator.self) private var coordinator

    var body: some View {
        @Bindable var coordinator = coordinator
        Form {
            Section {
                Toggle("Scan on launch", isOn: $coordinator.scanOnLaunch)
                Text("When on, Installory rescans your granted folders at launch (at most once a minute) and shows the last result meanwhile. When off, it shows the last scan result; use ⌘R to scan manually.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Scanning")
            }

            Section {
                Button("Export Inventory as CSV\u{2026}") {
                    Task { await coordinator.exportInventory(format: .csv) }
                }
                .disabled(coordinator.packages.isEmpty)

                Button("Export Inventory as Markdown\u{2026}") {
                    Task { await coordinator.exportInventory(format: .markdown) }
                }
                .disabled(coordinator.packages.isEmpty)

                Button("Export Inventory as JSON\u{2026}") {
                    Task { await coordinator.exportInventory(format: .json) }
                }
                .disabled(coordinator.packages.isEmpty)

                Button("Export Environment Report\u{2026}") {
                    Task { await coordinator.exportEnvironmentReport() }
                }
                .disabled(coordinator.packages.isEmpty)

                AskAgentButton(
                    title: "Copy My Setup for My AI Assistant",
                    systemImage: "doc.on.clipboard",
                    help: "Copy a summary of your installed tools to paste into your AI assistant. Installory never sends it anywhere."
                ) { agent in
                    coordinator.setupPrompt(for: agent)
                }
                .disabled(coordinator.packages.isEmpty)

                Text("Saves a copy of the current inventory to a file you choose. The environment report includes duplicates, possibly unused packages, and a full package table. Exports never leave your Mac.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Export")
            }
        }
        .formStyle(.grouped)
        .onChange(of: coordinator.scanOnLaunch) { _, _ in coordinator.persistSettings() }
        .actionErrorAlert(coordinator: coordinator)
    }
}

// MARK: - Privacy

private struct PrivacyTab: View {
    @Environment(AppCoordinator.self) private var coordinator
    @State private var showClearEvidenceConfirmation = false

    /// Looks again when a scan, a collection or sample data starts or ends.
    private var storedHistoryCheckKey: String {
        [
            coordinator.isScanning,
            coordinator.isCollectingInstallHistory,
            coordinator.isDemoMode,
            coordinator.provenanceByPackageId.isEmpty,
        ].map { "\($0)" }.joined(separator: "|")
    }

    var body: some View {
        @Bindable var coordinator = coordinator
        Form {
            Section {
                Label("Installory has no internet code of its own.", systemImage: "network.slash")
                Label("All data stays on your Mac.", systemImage: "lock.shield")
                Label("Installory reads, never writes, your package directories.", systemImage: "eye")
                Label("Cleanup scripts are generated, never executed.", systemImage: "terminal")
            } header: {
                Text("How Installory handles your data")
            }

            // MARK: Install history section

            Section {
                Toggle("Trace how packages were installed", isOn: $coordinator.provenanceCollection)
                    .disabled(coordinator.isScanning)

                Text("When enabled, Installory reads your shell history and agent session logs (Claude Code, Codex, opencode) to identify which packages were installed when, and by what. Everything stays on your Mac \u{2014} nothing is sent anywhere.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                VStack(alignment: .leading, spacing: 4) {
                    Text("Files that will be read:")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Group {
                        Text("\u{2022} ~/.zsh_history")
                        Text("\u{2022} ~/.bash_history")
                        Text("\u{2022} ~/.local/share/fish/fish_history")
                        Text("\u{2022} ~/.claude/projects/")
                        Text("\u{2022} ~/.codex/sessions/")
                        Text("\u{2022} ~/.codex/archived_sessions/")
                        Text("\u{2022} ~/.local/share/opencode/opencode.db")
                    }
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                }

                if coordinator.provenanceCollection {
                    if coordinator.provenanceAccessGranted {
                        let homePath = UserHome.directory.path
                        let grantedPath = coordinator.folderAccess.grantedPath(forPrefix: homePath) ?? homePath
                        Label {
                            Text("Access granted to \(grantedPath)")
                                .foregroundStyle(.primary)
                        } icon: {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        }
                        .font(.callout)
                        Button("Remove Home Folder Access", role: .destructive) {
                            coordinator.revokeProvenanceAccess()
                        }
                        .disabled(coordinator.isScanning)
                        Text("This also stops AI Setup, and scans of the tools in your home folder, until you allow it again.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        // On but not running: say so plainly instead of
                        // looking active (common right after upgrading to 1.6).
                        Label {
                            Text("Paused: Installory needs read access to your home folder (\(UserHome.directory.path)) to trace installs.")
                                .foregroundStyle(.primary)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                        }
                        .font(.callout)
                        Button("Grant read access\u{2026}") {
                            Task { await coordinator.requestProvenanceAccess() }
                        }
                        .disabled(coordinator.isScanning)
                        Text("Installory will ask you to select your home folder so it can read shell history and agent session logs. You can take this access back here at any time.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if coordinator.hasStoredInstallHistory, !coordinator.isDemoMode {
                    Button("Clear Stored History\u{2026}", role: .destructive) {
                        showClearEvidenceConfirmation = true
                    }
                    Text("Erases what Installory saved about how packages were installed. Your own shell history and session logs stay as they are.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Install History")
            }

            Section {
                Button("Show Installory Data Folder\u{2026}") {
                    coordinator.revealDataFolder()
                }
                Text("Opens Finder at Installory\u{2019}s folder inside its sandbox: ~/Library/Containers/app.installory.mac/Data/Library/Application Support/Installory. Scan results and snapshots are kept there.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Local Storage")
            }

            Section {
                Link("Read the full privacy policy", destination: URL(string: "https://installory.app/privacy/")!)
            } header: {
                Text("Online")
            }
        }
        .formStyle(.grouped)
        .task(id: storedHistoryCheckKey) {
            await coordinator.checkStoredInstallHistory()
        }
        .onChange(of: coordinator.provenanceCollection) { _, newValue in
            coordinator.persistSettings()
            if !newValue {
                // User turned off provenance — offer to erase stored evidence.
                showClearEvidenceConfirmation = true
            }
        }
        .confirmationDialog(
            "Clear stored install history?",
            isPresented: $showClearEvidenceConfirmation,
            titleVisibility: .visible
        ) {
            Button("Clear History", role: .destructive) {
                Task { await coordinator.clearProvenanceEvidence() }
            }
            Button("Keep History", role: .cancel) {}
        } message: {
            Text(coordinator.provenanceCollection
                ? "Installory deletes what it saved. Tracing stays on, so the next scan reads your history again."
                : "Installory no longer traces how packages were installed. This also deletes what it saved.")
        }
    }
}

// MARK: - About

private struct AboutTab: View {
    private var version: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "\(short) (\(build))"
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("Version", value: version)
                LabeledContent("Source", value: "MIT-licensed open source")
            } header: {
                Text("Installory")
            }

            Section {
                Link("Website", destination: URL(string: "https://installory.app/")!)
                Link("GitHub repository", destination: URL(string: "https://github.com/william-ricchiuti/Installory")!)
                Link("Support", destination: URL(string: "https://installory.app/support/")!)
            } header: {
                Text("Links")
            }
        }
        .formStyle(.grouped)
    }
}

#Preview {
    SettingsView()
        .environment(AppCoordinator())
}
