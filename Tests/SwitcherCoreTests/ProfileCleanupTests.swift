import Foundation
import Testing
@testable import SwitcherCore

@Suite struct ProfileCleanupTests {
    @Test func reviewedActionsRejectChangedLoginAndActiveRemoval() throws {
        let box = CLIBox(), cli = CLIProfiles(env: box.env), kc = MemoryCLIKeychain()
        let p = try cli.add(.codex, name: "work")
        let folder = try #require(cli.cleanupIdentity(p))
        box.write(p.path + "/auth.json", box.json(["OPENAI_API_KEY": "first"]))
        let first = try #require(cli.credentialFingerprint(p, keychain: kc))
        box.write(p.path + "/auth.json", box.json(["OPENAI_API_KEY": "second"]))
        let second = try #require(cli.credentialFingerprint(p, keychain: kc))
        var loggedOut = false
        #expect(throws: (any Error).self) { try cli.activate(p, keychain: kc, folder: folder, fingerprint: first) }
        #expect(cli.active(.codex).isDefault)
        #expect(throws: (any Error).self) {
            try cli.removeReviewed(folder, fingerprint: first, keychain: kc, toTrash: false) { loggedOut = true }
        }
        try cli.activate(p, keychain: kc, folder: folder, fingerprint: second)
        #expect(throws: (any Error).self) {
            try cli.removeReviewed(folder, fingerprint: second, keychain: kc, toTrash: false) { loggedOut = true }
        }
        #expect(!loggedOut)
        #expect(cli.active(.codex).path == p.path)
        try cli.setActive(cli.defaultProfile(.codex))
        #expect(throws: (any Error).self) {
            try cli.removeReviewed(folder, fingerprint: second, keychain: kc, toTrash: false) {
                box.write(p.path + "/auth.json", box.json(["OPENAI_API_KEY": "third"]))
            }
        }
        #expect(cli.cleanupIdentity(p) == folder)
        let third = try #require(cli.credentialFingerprint(p, keychain: kc))
        #expect(throws: (any Error).self) {
            try cli.removeReviewed(folder, fingerprint: third, keychain: kc, toTrash: false) {
                box.write(p.path + "/auth.json", "{")
            }
        }
        #expect(cli.cleanupIdentity(p) == folder)
        box.write(p.path + "/auth.json", box.json(["OPENAI_API_KEY": "third"]))
        try cli.removeReviewed(folder, fingerprint: third, keychain: kc, toTrash: false) {
            try? FileManager.default.removeItem(atPath: p.path + "/auth.json")
        }
        #expect(cli.cleanupIdentity(p) == nil)
    }

    @Test func storageEstimateExcludesLinkedHistoryAndReusedNames() throws {
        let box = CLIBox(), cli = CLIProfiles(env: box.env)
        let p = try cli.add(.codex, name: "size", sharing: .none)
        let identity = try #require(cli.cleanupIdentity(p))
        let initial = try #require(cli.privateFileBytes(identity))
        let shared = box.env.home + "/shared"
        box.write(shared + "/history", "not private")
        try FileManager.default.createSymbolicLink(atPath: p.path + "/linked", withDestinationPath: shared)
        try FileManager.default.linkItem(atPath: shared + "/history", toPath: p.path + "/copy")
        box.write(p.path + "/.nested/history", "12345")
        #expect(cli.privateFileBytes(identity) == initial + 5)
        try FileManager.default.moveItem(atPath: p.path, toPath: p.path + "-old")
        _ = try cli.add(.codex, name: "size")
        #expect(cli.privateFileBytes(identity) == nil)
    }

    @Test func archiveSurvivesReloadButDoesNotFollowAReusedFolder() throws {
        let box = CLIBox(), cli = CLIProfiles(env: box.env)
        let p = try cli.add(.codex, name: "work")
        let id = try #require(cli.cleanupIdentity(p))
        var archive = ProfileArchive()
        archive.set(id.archiveKey, archived: true)
        let restored = ProfileArchive(keys: archive.keys)
        #expect(restored.contains(id.archiveKey))
        #expect(!restored.contains(id.archiveKey, current: true))
        try FileManager.default.moveItem(atPath: p.path, toPath: p.path + "-saved")
        let fresh = try #require(cli.cleanupIdentity(cli.add(.codex, name: "work")))
        #expect(!restored.contains(fresh.archiveKey))
        archive.set(id.archiveKey, archived: false)
        #expect(archive.keys.isEmpty)
    }

    @Test func desktopRechecksSelectionUnderSwitchLock() throws {
        let box = Sandbox()
        let board = Switchboard(env: box.env,
            claude: .claude(env: box.env, app: FakeApp(), keychain: MemorySecrets()),
            antigravity: .antigravity(env: box.env, app: FakeApp(), keychain: MemorySecrets()))
        box.claudeSignIn(ADA)
        try board.switchTo(.claude, account: nil)
        box.claudeSignIn(GRACE)
        let rows = try #require(board.board().first { $0.provider == .claude }).rows
        let saved = try #require(rows.first { $0.id == ADA })
        let current = try #require(rows.first { $0.id == GRACE })
        var archive = ProfileArchive()
        let key = saved.slot.archiveKey(.claude)
        archive.set(key, archived: true)
        #expect(!archive.keys.joined().contains(ADA))
        #expect(!archive.contains(saved.slot.archiveKey(.antigravity)))
        #expect(board.nextAccount(.claude, excluding: archive) == nil)
        #expect(board.nextAccount(.claude)?.account == ADA)
        var stale = saved
        stale.setAsideAt = nil
        #expect(throws: (any Error).self) { try board.remove(.claude, account: ADA, expected: stale) }
        stale = saved
        stale.slot.number += 1
        #expect(throws: (any Error).self) { try board.remove(.claude, account: ADA, expected: stale) }
        #expect(throws: (any Error).self) { try board.remove(.claude, account: GRACE, expected: current) }
        #expect(board.claude.vault.isSaved(ADA))
        try board.remove(.claude, account: ADA, expected: saved)
        #expect(!board.claude.vault.isSaved(ADA))
        #expect(box.claudeOwner() == GRACE)
    }

    @Test(arguments: CLIKind.allCases) func singleRemovalRejectsReplacementDuringLogout(_ kind: CLIKind) throws {
        let box = CLIBox(), cli = CLIProfiles(env: box.env)
        let profile = try cli.add(kind, name: "work")
        let original = try #require(cli.cleanupIdentity(profile))
        try FileManager.default.moveItem(atPath: profile.path, toPath: profile.path + "-previous")
        let replacement = try cli.add(kind, name: "work")
        let fresh = try #require(cli.cleanupIdentity(replacement))
        try cli.setActive(replacement)
        #expect(throws: (any Error).self) { try cli.remove(profile, toTrash: false, expected: original) }
        #expect(cli.active(kind) == replacement)
        try #require(cli.cleanupIdentity(replacement) == fresh)
        try cli.remove(replacement, toTrash: false, expected: fresh)
        #expect(cli.active(kind).isDefault)
        #expect(cli.cleanupIdentity(replacement) == nil)
    }

    @Test func loginInProgressProtectsFolderBeforeAndAfterPromotion() throws {
        let box = CLIBox(), kc = MemoryCLIKeychain()
        let cli = CLIProfiles(env: box.env)
        let p = try cli.add(.agy, name: "new")
        let identity = try #require(cli.cleanupIdentity(p))
        let stage = try CLILoginRun.prepareAgyLoginStaging(for: p)
        #expect(throws: (any Error).self) { try cli.removeInactive(identity, keychain: kc, toTrash: false) }
        #expect(throws: (any Error).self) { try cli.discardUnsignedIn(p, keychain: kc) }
        #expect(throws: (any Error).self) { try cli.remove(p, toTrash: false) }
        try #require(cli.cleanupIdentity(p) == identity)
        box.write(stage + "/.gemini/jetski-standalone-oauth-token", box.json(["token": ["refresh_token": "r"]]))
        try CLILoginRun.finalizeAgyLoginStaging(loginHome: stage, for: p, succeeded: true)
        #expect(throws: (any Error).self) { try cli.removeInactive(identity, keychain: kc, toTrash: false) }
        #expect(cli.signIn(p, keychain: kc).state == .signedIn)
    }

    @Test(arguments: CLIKind.allCases) func onlyOriginalInactiveEmptyFolder(_ kind: CLIKind) throws {
        let box = CLIBox(), kc = MemoryCLIKeychain()
        let cli = CLIProfiles(env: box.env)
        let p = try cli.add(kind, name: "old")
        let original = try #require(cli.cleanupIdentity(p))
        #expect(cli.cleanupIdentity(cli.defaultProfile(kind)) == nil)
        try cli.setActive(p)
        #expect(throws: (any Error).self) { try cli.removeInactive(original, keychain: kc, toTrash: false) }
        #expect(cli.active(kind) == p)
        try cli.setActive(cli.defaultProfile(kind))
        try FileManager.default.moveItem(atPath: p.path, toPath: p.path + "-backup")
        let replacement = try cli.add(kind, name: "old")
        #expect(throws: (any Error).self) { try cli.removeInactive(original, keychain: kc, toTrash: false) }
        let fresh = try #require(cli.cleanupIdentity(replacement))
        switch kind {
        case .claude: kc.items[claudeKeychainService(configDir: p.path)] = "{}"
        case .codex: box.write(p.path + "/auth.json", "broken")
        case .agy: box.write(p.path + "/antigravity-cli/antigravity-oauth-token", "broken")
        }
        #expect(throws: (any Error).self) { try cli.removeInactive(fresh, keychain: kc, toTrash: false) }
        #expect(cli.list(kind).contains(p))
        try cli.removeInactive(try #require(cli.cleanupIdentity(cli.add(kind, name: "empty"))), keychain: kc, toTrash: false)
        #expect(!cli.list(kind).contains { $0.name == "empty" })
    }
}
