import Testing
@testable import InstalloryCore

@Suite("AgentConfig – broad allow rules")
struct BroadRuleClassifierTests {
    @Test("allow rules that let nearly anything through", arguments: [
        "Bash(rm -rf *)", "Bash(rm -rf:*)", "Bash(sudo rm *)", "Bash(curl -s *)", "Bash(curl -X POST *)", "Bash(curl https://*)", "Bash(bash -c *)",
        "Bash(python3 -c:*)", "Bash(python3.12 *)", "Bash(node -e *)", "Bash(/bin/rm *)", "Bash(git push origin *)",
        "Bash(* --version)", "Bash(git * main)", "Bash(git *)", "Bash(npx *)", "Bash(npx -y *)", "Bash(osascript *)",
        "Bash(ssh *)", "Bash(env *)", "Bash(FOO=1 rm *)", "Bash(timeout 60 bash *)", "Bash(xargs *)", "Bash(perl *)",
        "Bash(docker *)", "Bash(docker run *)", "Bash(uv run *)", "Bash(rm*)", "PowerShell", "PowerShell(*)",
        "WebFetch(domain:*)", "Edit(//**)", "Edit(~/**)",
    ])
    func broadRules(rule: String) {
        #expect(AgentConfigFindingRules.broadRuleExplanation(rule) != nil)
    }

    @Test("allow rules that are limited to one thing", arguments: [
        "Bash(npm run test:*)", "Bash(python3 scripts/x.py *)", "Bash(git log *)", "Bash(git status:*)", "Bash(npx prettier *)",
        "Bash(uv run pytest *)", "Bash(docker ps *)", "Bash(rm build/tmp.txt)", "Bash(curl http://localhost:3000/*)",
        "Bash(NODE_ENV=test npm test *)", "Bash(timeout 60 npm test *)", "Bash(ls *)", "Bash(bun run *)", "Bash(bash scripts/build.sh *)",
        // Claude Code still asks before `find -delete` and `find -exec`.
        "Bash(find *)", "PowerShell(Get-ChildItem *)", "Edit(/src/**)", "Edit", "Read(//**)", "mcp__github", "Bash()", "Bash( )", "",
    ])
    func narrowRules(rule: String) {
        #expect(AgentConfigFindingRules.broadRuleExplanation(rule) == nil)
    }
}
