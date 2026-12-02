import Foundation

// agy reads the macOS Keychain item (service `gemini`, account `antigravity`) before any file, so
// switching the agy account means rewriting that one item. Nothing else in the keychain is touched.

extension CLIProfiles {
    static let agyKeychainService = "gemini"
    static let agyKeychainAccount = "antigravity"

    /// Where the default account's keychain value is kept while another account is loaded.
    var agyDefaultBackupPath: String { env.config + "/agy-keychain-backup-default.txt" }

    /// Point new processes at `profile`. For agy this also loads that account's sign-in into the keychain item.
    public func activate(_ profile: CLIProfile, keychain: CLIKeychain) throws {
        if profile.kind == .agy { try switchAgyKeychain(to: profile, keychain: keychain) }
        try setActive(profile)
    }

    func agyEmail(inRaw raw: String) -> String? {
        guard let body = AntigravityFiles.decodeKeyringBody(raw),
              let o = (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any] else { return nil }
        return Self.nonEmpty(o["id_token_email"])?.lowercased()
    }

    func switchAgyKeychain(to target: CLIProfile, keychain: CLIKeychain) throws {
        let service = Self.agyKeychainService, account = Self.agyKeychainAccount
        let current = keychain.read(service: service, account: account)
        let from = active(.agy)

        // 1. Keep what the keychain holds now (it may be newer than the saved copy) with the account it belongs to.
        if let current, from.path != target.path {
            let currentEmail = agyEmail(inRaw: current)
            if from.isDefault {
                if let saved = (try? String(contentsOfFile: agyDefaultBackupPath, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) {
                    if saved != current, currentEmail == nil || currentEmail == agyEmail(inRaw: saved) { try writeAgyBackup(current) }
                } else {
                    try writeAgyBackup(current)
                }
            } else if let savedData = Self.regularFileContents(from.path + "/antigravity-cli/antigravity-oauth-token"),
                      let currentEmail, currentEmail == agyEmail(inRaw: String(decoding: savedData, as: UTF8.self)) {
                try FS.atomicWrite(Data(current.utf8), to: URL(fileURLWithPath: from.path + "/antigravity-cli/antigravity-oauth-token"))
            }
        }

        // 2. Load the target.
        let payload: String
        if target.isDefault {
            guard let saved = (try? String(contentsOfFile: agyDefaultBackupPath, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines), !saved.isEmpty else {
                if from.isDefault { return }
                throw SwitcherError.message("no saved default agy sign-in to switch back to")
            }
            payload = saved
        } else {
            guard let data = Self.regularFileContents(target.path + "/antigravity-cli/antigravity-oauth-token") else {
                throw SwitcherError.message("\(target.name) has no agy sign-in yet")
            }
            payload = try Self.consumerKeychainValue(String(decoding: data, as: UTF8.self))
        }
        if payload != current { try keychain.write(service: service, account: account, value: payload) }
    }

    func writeAgyBackup(_ value: String) throws {
        try FS.makePrivateDir(URL(fileURLWithPath: env.config, isDirectory: true))
        try FS.atomicWrite(Data(value.utf8), to: URL(fileURLWithPath: agyDefaultBackupPath))
        chmod(agyDefaultBackupPath, 0o600)
    }

    /// The keychain form of a token file: agy only trusts `auth_method: "consumer"` there.
    static func consumerKeychainValue(_ raw: String) throws -> String {
        guard let body = AntigravityFiles.decodeKeyringBody(raw),
              var o = (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any],
              o["token"] is [String: Any] else { throw SwitcherError.message("the saved agy sign-in is unreadable") }
        o["auth_method"] = "consumer"
        let data = try JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])
        return "go-keyring-base64:" + data.base64EncodedString()
    }
}
