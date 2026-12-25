import Foundation

/// Renders a package inventory as CSV, Markdown, or JSON.
///
/// Pure formatter — no filesystem access. The caller persists the returned
/// string. CSV is RFC 4180 quoting: fields containing comma, quote, or newline
/// are wrapped in double quotes with internal `"` doubled. Cells beginning with
/// a spreadsheet formula prefix are neutralized with a leading apostrophe, except
/// scoped npm names (`@scope/name`), which can't be a formula.
/// Markdown uses GitHub pipe tables; characters with a meaning in Markdown are
/// escaped so the table stays well-formed and names stay plain text.
/// Sign-in details in recorded addresses are left out of every format.
public struct InventoryExporter: Sendable {
    public enum Format: String, Sendable, CaseIterable {
        case csv
        case markdown
        case json

        public var fileExtension: String {
            switch self {
            case .csv:      "csv"
            case .markdown: "md"
            case .json:     "json"
            }
        }
    }

    public init() {}

    public func export(_ packages: [Package], format: Format) -> String {
        let packages = packages.map(\.withoutCredentials)
        return switch format {
        case .csv:      renderCSV(packages)
        case .markdown: renderMarkdown(packages)
        case .json:     renderJSON(packages)
        }
    }

    // MARK: - JSON

    private func renderJSON(_ packages: [Package]) -> String {
        guard !packages.isEmpty else { return "[]\n" }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970

        // Package IDs are the inventory's stable primary keys. Sorting here
        // keeps exports reproducible even when scanner completion order differs.
        let orderedPackages = packages.sorted { $0.id < $1.id }
        guard let data = try? encoder.encode(orderedPackages) else {
            // Package's shipped Codable shape contains only Foundation JSON
            // primitives. Keep the existing non-throwing exporter contract if
            // that model changes incompatibly in the future.
            return "[]\n"
        }
        return String(decoding: data, as: UTF8.self) + "\n"
    }

    // MARK: - CSV

    private func renderCSV(_ packages: [Package]) -> String {
        let header = "manager,name,version,qualifier,install_path,installed_at,confidence,is_explicit,is_read_only,dependencies,size_bytes"
        let iso = ISO8601DateFormatter()
        let rows = packages.map { pkg -> String in
            let installedAt: String = pkg.installedAt.map { iso.string(from: $0) } ?? ""
            let size: String = pkg.sizeBytes.map { String($0) } ?? ""
            let fields: [String] = [
                pkg.manager.rawValue,
                pkg.name,
                pkg.version,
                pkg.qualifier ?? "",
                pkg.installPath?.path ?? "",
                installedAt,
                pkg.installedAtConfidence.rawValue,
                pkg.isExplicit ? "true" : "false",
                pkg.isReadOnly ? "true" : "false",
                pkg.dependencies.joined(separator: ";"),
                size,
            ]
            return fields.map(csvCell).joined(separator: ",")
        }
        return ([header] + rows).joined(separator: "\n") + "\n"
    }

    private func csvCell(_ field: String) -> String {
        let safeField: String
        let firstSignificant = field.first { !$0.isWhitespace && $0 != "\u{FEFF}" }
        if let first = field.first, first == "\t" || first == "\r" || first == "\n" {
            safeField = "'\(field)"
        } else if let firstSignificant, "=+-@＝＋－＠".contains(firstSignificant), !isScopedNpmName(field) {
            safeField = "'\(field)"
        } else {
            safeField = field
        }

        return csvQuote(safeField)
    }

    /// `@scope/name`, or several joined with `;`. Nothing in that shape can call
    /// a function or reach another program, and an apostrophe in front would
    /// stop scripts that read the file from matching the name.
    private func isScopedNpmName(_ field: String) -> Bool {
        field.range(
            of: #"^@[A-Za-z0-9._~-]+/[A-Za-z0-9._~-]+(?:;@?[A-Za-z0-9._~/-]+)*$"#,
            options: .regularExpression
        ) != nil
    }

    private func csvQuote(_ field: String) -> String {
        if field.contains(",") || field.contains("\"")
            || field.contains("\n") || field.contains("\r") {
            let escaped = field.replacingOccurrences(of: "\"", with: "\"\"")
            return "\"\(escaped)\""
        }
        return field
    }

    // MARK: - Markdown

    private func renderMarkdown(_ packages: [Package]) -> String {
        let grouped = Dictionary(grouping: packages, by: \.manager)
            .sorted { $0.key.rawValue < $1.key.rawValue }

        var lines: [String] = [
            "# Installory Inventory",
            "",
            "Exported \(Date().formatted(date: .abbreviated, time: .shortened)).",
            "",
            "| Manager | Packages |",
            "| --- | ---: |",
        ]
        for (manager, pkgs) in grouped {
            lines.append("| \(manager.rawValue) | \(pkgs.count) |")
        }
        lines.append("| **Total** | **\(packages.count)** |")
        lines.append("")

        for (manager, pkgs) in grouped {
            lines.append("## \(manager.rawValue) (\(pkgs.count))")
            lines.append("")
            lines.append("| Name | Version | Installed | Path |")
            lines.append("| --- | --- | --- | --- |")
            for pkg in pkgs.sorted(by: { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }) {
                let installed = pkg.installedAt.map {
                    $0.formatted(date: .abbreviated, time: .omitted)
                } ?? "—"
                lines.append("| \(mdCell(pkg.name)) | \(mdCell(pkg.version)) | \(installed) | \(mdCell(pkg.installPath?.path ?? "—")) |")
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    private func mdCell(_ text: String) -> String {
        ExportText.markdownCell(text)
    }
}

private extension Package {
    var withoutCredentials: Package {
        guard let qualifier else { return self }
        let cleaned = ExportText.withoutCredentials(qualifier)
        guard cleaned != qualifier else { return self }
        return Package(
            id: ExportText.withoutCredentials(id),
            manager: manager,
            qualifier: cleaned,
            name: name,
            version: version,
            installPath: installPath,
            installedAt: installedAt,
            installedAtConfidence: installedAtConfidence,
            sizeBytes: sizeBytes,
            isExplicit: isExplicit,
            isReadOnly: isReadOnly,
            dependencies: dependencies,
            artifactPaths: artifactPaths,
            lastSeen: lastSeen,
            summary: summary
        )
    }
}
