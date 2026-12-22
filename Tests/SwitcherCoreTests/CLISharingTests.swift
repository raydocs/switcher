import Foundation
import Testing
@testable import SwitcherCore

@Suite struct CLISharingTests {
    @Test(arguments: CLIKind.allCases)
    func repairRespectsSharing(kind: CLIKind) throws {
        let box = CLIBox()
        let base = box.env.defaultFolder(kind)
        for item in CLIProfiles.sharedItems(kind) { box.write(base + "/" + item, "default") }
        box.write(base + "/config.toml", "model_instructions_file = './extra.md'")
        box.write(base + "/extra.md", "private")
        for mode in ["tools", "none"] {
            box.write(box.env.profilesRoot(kind) + "/\(mode)/.switcher-sharing", mode)
        }
        let profiles = CLIProfiles(env: box.env)
        for p in profiles.list(kind) where !p.isDefault {
            let tools = switch kind {
            case .claude: ["agents", "commands", "skills"]
            case .codex: ["skills", "rules", "prompts"]
            case .agy: ["skills"]
            }
            let expected = p.name == "tools" ? tools : []
            #expect(try profiles.applyLinks(p) == expected)
            #expect(try profiles.applyLinks(p).isEmpty)
            #expect(profiles.checkLinks(p).map(\.item) == expected)
            if kind == .agy {
                #expect(box.mode(p.path + "/antigravity-cli/cache/antigravity-keyring-unavailable") == 0o600)
                #expect(!box.isLink(p.path + "/antigravity-cli/conversations"))
            }
            #expect(!box.isLink(p.path + "/history.jsonl"))
            #expect(!box.isLink(p.path + "/extra.md"))
        }
    }

    @Test(arguments: [CLIProfiles.Sharing.tools, .none])
    func limitedProfilesDoNotInheritProjectTrustOrHistory(mode: CLIProfiles.Sharing) throws {
        let box = CLIBox()
        box.write(box.home + "/.claude.json", #"{"projects":{"private":{}},"mcpServers":{"personal":{}}}"#)
        box.mkdir(box.home + "/.claude/skills")
        box.mkdir(box.home + "/.claude/projects")
        let profiles = CLIProfiles(env: box.env)
        let p = try profiles.add(.claude, name: "work", sharing: mode)
        #expect(box.isLink(p.path + "/skills") == (mode == .tools))
        #expect(!box.isLink(p.path + "/projects"))
        #expect(box.read(box.env.claudeJSON(p)) == nil)
        let rows = CLICommands.list(profiles, keychain: MemoryCLIKeychain(), kinds: [.claude])
        #expect(rows[0].profiles.last?.line().contains("share: \(mode.rawValue)") == true)
        let doctor = CLIDoctor(profiles: profiles, keychain: MemoryCLIKeychain(), rcFiles: [], resolve: { _ in [] })
        #expect(!doctor.run().contains { $0.message.contains("personal") })
    }

    @Test func toolsCannotLinkHistoryThroughAnAliasAndFailureAllowsRetry() throws {
        let box = CLIBox()
        let profiles = CLIProfiles(env: box.env)
        let base = box.env.defaultFolder(.claude)
        box.mkdir(base + "/agents")
        box.mkdir(base + "/projects")
        box.symlink(base + "/skills", to: base + "/projects")
        #expect(throws: (any Error).self) { try profiles.add(.claude, name: "work", sharing: .tools) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: box.env.profilesRoot(.claude)).isEmpty)
        try FileManager.default.removeItem(atPath: base + "/skills")
        box.mkdir(base + "/skills")
        let p = try profiles.add(.claude, name: "work", sharing: .tools)
        #expect(box.isLink(p.path + "/skills"))
    }

    @Test func invalidPolicyCannotEnableSharing() throws {
        let box = CLIBox()
        let profiles = CLIProfiles(env: box.env)
        let p = try profiles.add(.claude, name: "work")
        box.write(box.env.defaultFolder(.claude) + "/history.jsonl", "private")
        box.write(p.path + "/.switcher-sharing", "future-mode")
        #expect(throws: (any Error).self) { try profiles.applyLinks(p) }
        #expect(!box.isLink(p.path + "/history.jsonl"))
        let doctor = CLIDoctor(profiles: profiles, keychain: MemoryCLIKeychain(), rcFiles: [], resolve: { _ in [] })
        #expect(doctor.run().contains { $0.level == .problem && $0.message.contains(".switcher-sharing") })
        try FileManager.default.removeItem(atPath: p.path + "/.switcher-sharing")
        box.write(box.home + "/marker", "all")
        box.symlink(p.path + "/.switcher-sharing", to: box.home + "/marker")
        #expect(throws: (any Error).self) { try profiles.applyLinks(p) }
    }
}
