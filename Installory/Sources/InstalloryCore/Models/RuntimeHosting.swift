import Foundation

/// Finds Homebrew formulae that other package managers' packages run on.
///
/// Package metadata only records dependencies within one manager, so a
/// formula such as `node@22`, `ruby`, `pyenv`, `uv` or `pipx` looks unused
/// even when npm globals, gems, Python packages or uv/pipx tools live inside
/// it. Removing it would break those tools. The same goes for libraries such as
/// `graphviz` that a Python package calls, and for editors with extensions.
/// This index links each such package to the ones that need it, using only paths already in the
/// inventory (no filesystem access).
enum RuntimeHosting {
    /// Maps a brew formula's package id to the ids of packages it hosts.
    static func hostedPackageIDs(in packages: [Package]) -> [String: [String]] {
        // Only a handful of formula names can host other managers' packages,
        // so the pairwise check stays cheap even with thousands of rows.
        let formulae = packages.filter {
            ($0.manager == .brew && isRuntimeName($0.name))
                || ($0.manager == .brewCask && editorFolder(ofCask: $0.name) != nil)
        }
        guard !formulae.isEmpty else { return [:] }
        var result: [String: [String]] = [:]
        for formula in formulae {
            let prefixes = homebrewPrefixes(for: formula)
            let hosted = packages.filter { candidate in
                candidate.id != formula.id
                    && candidate.manager != .brew
                    && candidate.manager != .brewCask
                    && hosts(formula: formula, prefixes: prefixes, candidate: candidate)
            }
            if !hosted.isEmpty {
                result[formula.id] = hosted.map(\.id)
            }
        }
        return result
    }

    private static let runtimeNames: Set<String> = [
        "node", "ruby", "pyenv", "rbenv", "nodenv", "nvm", "volta", "fnm", "asdf", "mise", "uv", "pipx",
        "pnpm", "bun",
    ]

    private static func isRuntimeName(_ name: String) -> Bool {
        runtimeNames.contains(name) || name.hasPrefix("node@") || name.hasPrefix("ruby@")
            || neededLibraries[baseName(name)] != nil
    }

    /// `postgresql@16` -> `postgresql`.
    private static func baseName(_ name: String) -> String {
        name.split(separator: "@").first.map(String.init) ?? name
    }

    /// Homebrew formulae that well-known packages from other managers call or
    /// load, though neither side records it. Python names are PEP 503 spelled.
    private static let neededLibraries: [String: (python: Set<String>, gem: Set<String>, npm: Set<String>)] = [
        "graphviz": (["graphviz", "pygraphviz", "pydot"], ["ruby-graphviz"], []),
        "poppler": (["pdf2image", "pdftotext"], [], []),
        "tesseract": (["pytesseract", "tesserocr", "ocrmypdf"], ["rtesseract"], []),
        "portaudio": (["pyaudio", "sounddevice"], [], []),
        "libpq": (["psycopg2", "psycopg"], ["pg"], ["pg-native"]),
        "postgresql": (["psycopg2", "psycopg"], ["pg"], ["pg-native"]),
        "mysql": (["mysqlclient"], ["mysql2"], []),
        "mysql-client": (["mysqlclient"], ["mysql2"], []),
        "imagemagick": (["wand"], ["rmagick", "mini-magick"], []),
        "vips": (["pyvips"], ["ruby-vips"], []),
        "pandoc": (["pypandoc"], ["pandoc-ruby"], []),
        "libmagic": (["python-magic"], ["ruby-filemagic"], []),
        "cairo": (["pycairo", "cairocffi", "cairosvg"], ["cairo"], []),
    ]

    /// The home folder an editor's cask keeps its extensions in.
    private static func editorFolder(ofCask name: String) -> String? {
        switch name {
        case "visual-studio-code": "/.vscode/"
        case "visual-studio-code@insiders": "/.vscode-insiders/"
        case "cursor": "/.cursor/"
        case "windsurf": "/.windsurf/"
        case "vscodium": "/.vscode-oss/"
        default: nil
        }
    }

    /// The Homebrew prefix a formula lives in, read from its Cellar install
    /// path. Falls back to both standard prefixes when the path is unknown.
    private static func homebrewPrefixes(for formula: Package) -> [String] {
        if let path = formula.installPath?.path, let range = path.range(of: "/Cellar/") {
            return [String(path[..<range.lowerBound])]
        }
        return ["/opt/homebrew", "/usr/local"]
    }

    private static func hosts(formula: Package, prefixes: [String], candidate: Package) -> Bool {
        let name = formula.name
        let location = candidate.qualifier ?? candidate.installPath?.path ?? ""
        if formula.manager == .brewCask {
            guard candidate.manager == .editorExtension, let folder = editorFolder(ofCask: name) else { return false }
            return location.contains(folder)
        }
        if let library = neededLibraries[baseName(name)] {
            let wanted = PackageIdentity.normalizedName(candidate.name, manager: .pip)
            switch candidate.manager {
            case .pip, .pipx, .uv: return library.python.contains(wanted)
            case .gem: return library.gem.contains(wanted)
            case .npm: return library.npm.contains(wanted)
            default: return false
            }
        }
        let inThisKeg = location.contains("/Cellar/\(name)/") || location.contains("/opt/\(name)/")

        switch name {
        case _ where name == "node" || name.hasPrefix("node@"):
            guard candidate.manager == .npm else { return false }
            return inThisKeg || prefixes.contains { location.hasPrefix("\($0)/lib/node_modules") }
        case _ where name == "ruby" || name.hasPrefix("ruby@"):
            guard candidate.manager == .gem else { return false }
            // Gems in the home folder belong to the Ruby with the same
            // major.minor version (`~/.gem/ruby/3.4.0` for Ruby 3.4.x).
            if let folder = PackageIdentity.gemFolder(of: candidate), folder.isHome {
                return folder.rubyVersion.split(separator: ".").prefix(2)
                    == formula.version.split(separator: ".").prefix(2)
            }
            return inThisKeg || prefixes.contains { location.hasPrefix("\($0)/lib/ruby/gems/") }
        case "pyenv":
            return candidate.manager == .pip && location.contains("/.pyenv/versions/")
        case "rbenv":
            return candidate.manager == .gem && location.contains("/.rbenv/versions/")
        case "nodenv":
            return candidate.manager == .npm && location.contains("/.nodenv/versions/")
        case "nvm":
            return candidate.manager == .npm
                && (location.contains("/.nvm/versions/") || location.contains("/nvm/versions/"))
        case "pnpm":
            return candidate.manager == .npm && location.contains("/pnpm/global/")
        case "bun":
            return candidate.manager == .npm && location.contains("/.bun/install/global/")
        case "volta":
            return candidate.manager == .npm && location.contains("/.volta/")
        case "fnm":
            return candidate.manager == .npm
                && (location.contains("/fnm/node-versions/") || location.contains("/fnm_multishells/"))
        case "asdf":
            return location.contains("/.asdf/installs/")
        case "mise":
            return location.contains("/mise/installs/")
        case "uv":
            return candidate.manager == .uv
                || (candidate.manager == .pip && location.contains("/uv/python/"))
        case "pipx":
            return candidate.manager == .pipx
        default:
            return false
        }
    }
}
