import Foundation
import Testing
@testable import SwitcherCore

@Suite struct CLIAgySwitchTests {
    static func value(email: String, method: String, tag: String) -> String {
        let o: [String: Any] = ["token": ["access_token": "a-\(tag)", "refresh_token": "r-\(tag)", "token_type": "Bearer"],
                                "auth_method": method, "id_token_email": email]
        let d = try! JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])
        return "go-keyring-base64:" + d.base64EncodedString()
    }

    func setup() throws -> (CLIProfiles, CLIProfile, MemoryCLIKeychain, String) {
        let home = NSTemporaryDirectory() + "agyswitch-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        let env = CLIEnv(home: home, fallbackSearchDirs: [])
        let profiles = CLIProfiles(env: env)
        let root = env.profilesRoot(.agy)
        try FileManager.default.createDirectory(atPath: root + "/two/antigravity-cli", withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let two = CLIProfile(kind: .agy, name: "two", path: root + "/two", isDefault: false)
        // The login flow's token says "gcp"; only "consumer" is trusted in the keychain.
        try Self.value(email: "two@x.com", method: "gcp", tag: "two")
            .write(toFile: two.path + "/antigravity-cli/antigravity-oauth-token", atomically: true, encoding: .utf8)
        let kc = MemoryCLIKeychain()
        kc.items["gemini/antigravity"] = Self.value(email: "one@x.com", method: "consumer", tag: "one")
        kc.items["other/item"] = "untouched"
        return (profiles, two, kc, home)
    }

    @Test func switchesToNamedAndBackWithoutTouchingOtherItems() throws {
        let (profiles, two, kc, home) = try setup()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let original = kc.items["gemini/antigravity"]!

        try profiles.activate(two, keychain: kc)
        let now = kc.items["gemini/antigravity"]!
        #expect(profiles.agyEmail(inRaw: now) == "two@x.com")
        let body = AntigravityFiles.decodeKeyringBody(now)!
        #expect(body.contains("\"auth_method\":\"consumer\""))
        #expect(profiles.active(.agy).name == "two")
        #expect(try String(contentsOfFile: profiles.agyDefaultBackupPath, encoding: .utf8) == original)

        try profiles.activate(profiles.defaultProfile(.agy), keychain: kc)
        #expect(kc.items["gemini/antigravity"] == original)
        #expect(profiles.active(.agy).isDefault)
        #expect(kc.items["other/item"] == "untouched")
    }

    @Test func refreshedTokenIsKeptWithItsOwnAccount() throws {
        let (profiles, two, kc, home) = try setup()
        defer { try? FileManager.default.removeItem(atPath: home) }
        try profiles.activate(two, keychain: kc)
        // agy refreshed account two's token while it ran.
        kc.items["gemini/antigravity"] = Self.value(email: "two@x.com", method: "consumer", tag: "two-new")
        try profiles.activate(profiles.defaultProfile(.agy), keychain: kc)
        let saved = try String(contentsOfFile: two.path + "/antigravity-cli/antigravity-oauth-token", encoding: .utf8)
        #expect(AntigravityFiles.decodeKeyringBody(saved)!.contains("r-two-new") || AntigravityFiles.decodeKeyringBody(saved)!.contains("a-two-new"))
    }

    @Test func aForeignKeychainValueIsNotSavedIntoAnotherAccount() throws {
        let (profiles, two, kc, home) = try setup()
        defer { try? FileManager.default.removeItem(atPath: home) }
        try profiles.activate(two, keychain: kc)
        // Someone signed in as a third account behind our back.
        kc.items["gemini/antigravity"] = Self.value(email: "three@x.com", method: "consumer", tag: "three")
        try profiles.activate(profiles.defaultProfile(.agy), keychain: kc)
        let saved = try String(contentsOfFile: two.path + "/antigravity-cli/antigravity-oauth-token", encoding: .utf8)
        #expect(profiles.agyEmail(inRaw: saved) == "two@x.com")
    }

    @Test func noSignInMeansNoChange() throws {
        let (profiles, two, kc, home) = try setup()
        defer { try? FileManager.default.removeItem(atPath: home) }
        try FileManager.default.removeItem(atPath: two.path + "/antigravity-cli/antigravity-oauth-token")
        let before = kc.items["gemini/antigravity"]
        #expect(throws: (any Error).self) { try profiles.activate(two, keychain: kc) }
        #expect(kc.items["gemini/antigravity"] == before)
        #expect(profiles.active(.agy).isDefault)
    }
}
