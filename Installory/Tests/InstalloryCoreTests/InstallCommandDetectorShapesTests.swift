import Testing
import Foundation
@testable import InstalloryCore

/// Command shapes people and agents really type, and what each one installs.
@Suite("InstallCommandDetector: everyday command shapes")
struct InstallCommandDetectorShapesTests {
    private func found(_ command: String) -> [String] {
        InstallCommandDetector().detect(command).map { "\($0.manager.rawValue):\($0.name)" }
    }

    @Test("installs are found inside longer command lines", arguments: [
        (#"cd "$HOME/x" && brew install jq"#, ["brew:jq"]),
        (#"brew install jq; echo "exit $?""#, ["brew:jq"]),
        (#"brew install jq && echo "$(jq --version)""#, ["brew:jq"]),
        ("brew install \\\n  jq \\\n  ripgrep", ["brew:jq", "brew:ripgrep"]),
        ("(cd /tmp && brew install jq)", ["brew:jq"]),
        ("if ! command -v jq; then brew install jq; fi", ["brew:jq"]),
        ("sh -c 'brew install jq'", ["brew:jq"]),
        ("/bin/bash -lc 'cd /tmp && npm i -g tsx'", ["npm:tsx"]),
        ("brew install jq 2>&1 | tail -5", ["brew:jq"]),
        ("brew install jq > install.log 2>&1 & wait", ["brew:jq"]),
        ("git commit -m \"$(cat <<'EOF'\ndon't run brew install nope\nEOF\n)\" && brew install jq", ["brew:jq"]),
    ])
    func longerLines(command: String, expected: [String]) {
        #expect(found(command) == expected)
    }

    @Test("words before the command are skipped", arguments: [
        ("sudo npm i -g x", ["npm:x"]),
        ("sudo -u me npm i -g x", ["npm:x"]),
        ("HOMEBREW_NO_AUTO_UPDATE=1 brew install jq", ["brew:jq"]),
        ("env FOO=1 brew install jq", ["brew:jq"]),
        ("time brew install jq", ["brew:jq"]),
        ("arch -arm64 brew install jq", ["brew:jq"]),
        ("/opt/homebrew/bin/brew install jq", ["brew:jq"]),
        ("timeout 60 brew install jq", ["brew:jq"]),
    ])
    func prefixes(command: String, expected: [String]) {
        #expect(found(command) == expected)
    }

    @Test("manager spellings and options", arguments: [
        ("npm -g install x", ["npm:x"]),
        ("npm add -g x", ["npm:x"]),
        ("npm install --location=global x", ["npm:x"]),
        ("pip3.12 install rich", ["pip:rich"]),
        ("cargo +nightly install foo", ["cargo:foo"]),
        ("cargo binstall foo", ["cargo:foo"]),
        ("cargo install ripgrep@14.1.1 --features pcre2", ["cargo:ripgrep"]),
        ("gem install rails:7.0.0", ["gem:rails"]),
        ("brew install firefox --cask", ["brewCask:firefox"]),
        ("brew install -q --cask docker-desktop", ["brewCask:docker-desktop"]),
        ("uv tool install -p 3.12 ruff", ["uv:ruff"]),
        ("uv tool install --prerelease allow ruff", ["uv:ruff"]),
        ("pip install -i https://index.test/simple rich", ["pip:rich"]),
    ])
    func spellings(command: String, expected: [String]) {
        #expect(found(command) == expected)
    }

    @Test("nothing is installed by these", arguments: [
        "brew install --dry-run jq", "brew install -n jq", "brew install jq --help",
        "pip install --dry-run rich", "npm install -g --dry-run x",
        "npm install -g --prefix ./x typescript", "pip install --target ./vendor rich",
        "command -v brew install jq",
        "cat > setup.sh <<'EOF'\n#!/bin/bash\nbrew install jq\nnpm install -g typescript\nEOF",
        "cat <<EOF > a.md\nbrew install jq\nEOF",
        "cat <<-EOF\n\tbrew install jq\n\tEOF",
        "setup() { brew install jq; }",
        "TOOLS=(brew install jq)",
        "ssh host brew install jq", "docker run x brew install jq",
        "echo 'brew install jq'",
    ])
    func installsNothing(command: String) {
        #expect(found(command).isEmpty)
    }

    @Test("commands after a heredoc are still read")
    func afterHeredoc() {
        #expect(found("cat > a.txt <<'EOF'\nbrew install nope\nEOF\nbrew install jq") == ["brew:jq"])
    }

    @Test("the kept command holds nothing from the rest of the line", arguments: [
        ("TOKEN=abc123 pip install rich", "pip install rich"),
        ("mysqldump -pabc123 db; pip install 'rich>=13'", "pip install 'rich>=13'"),
        ("pip install -i https://me:p@abc123@corp.test/simple rich", "pip install -i https://[REDACTED]@corp.test/simple rich"),
        (#"pip install --index-url "https://$TOKEN@corp.test" rich"#, "pip install --index-url … rich"),
        ("sudo -p abc123 npm i -g x <<< abc123", "npm i -g x"),
    ])
    func keptCommand(command: String, expected: String) {
        let kept = InstallCommandDetector().detectInstallations(command).map(\.command)
        #expect(kept == [expected])
    }

    @Test("sign-in details elsewhere on the line are never kept", arguments: [
        "curl -H 'Authorization: ApiKey SECRETVALUE' https://x.test",
        "echo SECRETVALUE | sudo -S true",
        "aws configure set aws_secret_access_key SECRETVALUE",
        "set -gx MY_API_KEY SECRETVALUE",
        "twine upload -u me -p SECRETVALUE",
        "mysqldump -uroot -pSECRETVALUE",
        "export JWT=SECRETVALUE",
        "curl -u 'me:SECRETVALUE' https://x.test",
        "curl -d \"{\\\"api_key\\\": \\\"SECRETVALUE\\\"}\" https://x.test",
        "cat > k.pem <<'EOF'\nSECRETVALUE\nEOF\ntrue",
    ])
    func neighboursAreNotKept(neighbour: String) {
        for line in ["\(neighbour) && pip install requests", "pip install requests; \(neighbour)"] {
            let kept = InstallCommandDetector().detectInstallations(line)
            #expect(kept.map(\.command) == ["pip install requests"])
        }
    }

    @Test("reading a kept command again gives the same result")
    func keptCommandIsStable() {
        let detector = InstallCommandDetector()
        let once = detector.detectInstallations("cd /x && pip install 'requests[security]>=2' -i https://a:b@c.test")
        let twice = detector.detectInstallations(once[0].command)
        #expect(once.map(\.name) == twice.map(\.name))
        #expect(once.map(\.command) == twice.map(\.command))
    }

    @Test("a version after a Git address stays; a sign-in in front of the host goes", arguments: [
        ("uv tool install --from git+https://github.com/github/spec-kit.git@v1.2 specify-cli",
         "uv tool install --from git+https://github.com/github/spec-kit.git@v1.2 specify-cli"),
        ("uv tool install --from git+https://me:SECRETVALUE@github.com/a/b.git@v1 b",
         "uv tool install --from 'git+https://[REDACTED]@github.com/a/b.git@v1' b"),
        ("uv tool install --from git+ssh://git@github.com/a/b.git@v1 b",
         "uv tool install --from git+ssh://git@github.com/a/b.git@v1 b"),
        ("pip install -i https://me:SECRET/VAL@UE@pypi.example.com:8443/simple b",
         "pip install -i 'https://[REDACTED]@pypi.example.com:8443/simple' b"),
        ("pip install -i https://SECRET/VALUE@pypi.example.com/simple b",
         "pip install -i 'https://[REDACTED]@pypi.example.com/simple' b"),
    ])
    func signInOrVersion(command: String, expected: String) {
        let kept = InstallCommandDetector().detectInstallations(command).map(\.command)
        #expect(kept.map { $0.replacingOccurrences(of: "'", with: "") } == [expected.replacingOccurrences(of: "'", with: "")])
    }

    @Test("deeply nested text in a log is given up on, not followed until the app crashes")
    func deepNesting() async {
        let hostile = "echo " + String(repeating: "$(\"", count: 100_000) + " && brew install jq"
        // A thread like the ones collection runs on, with a small stack.
        let found = await Task.detached { InstallCommandDetector().detect(hostile).count }.value
        #expect(found == 0)
    }
}
