import Foundation

// Adding and removing CLI accounts: the folder name Switcher picks, who an account is, and the
// CLI's own sign-in run without a terminal.

extension CLIKind {
    /// The CLI's own sign-out, run inside the profile's folder before it is removed, so the
    /// sign-in it holds (Claude's keychain item) does not outlive the folder.
    public var logoutArguments: [String] {
        switch self {
        case .claude: ["auth", "logout"]
        case .codex: ["logout"]
        case .agy: []
        }
    }
}

extension CLIProfiles {
    /// The folder name for a new account when none is given: `account2`, `account3`, … (the
    /// default account is number 1). The folder never changes after sign-in (Claude's keychain
    /// item is named after its path), so rows show the email and this name only as a tag.
    public func suggestedName(_ kind: CLIKind, keychain: CLIKeychain? = nil, reserved: Set<String> = []) -> String {
        let taken = Set(list(kind).map { $0.name.lowercased() }).union(reserved.map { $0.lowercased() })
        let root = env.profilesRoot(kind)
        var n = 2
        while true {
            let name = "account\(n)"
            let path = root + "/" + name
            let orphanedKeychain = kind == .claude && keychain?.exists(service: claudeKeychainService(configDir: path)) == true
            if !taken.contains(name), !FS.exists(URL(fileURLWithPath: path)), !orphanedKeychain { return name }
            n += 1
        }
    }

    /// Other accounts of the same kind signed in as the same account (same account and
    /// organization for Claude, same ChatGPT account for Codex, same Google email for agy),
    /// falling back to a credential digest when the credentials carry no account identifier.
    public func duplicates(of profile: CLIProfile, keychain: CLIKeychain? = nil) -> [CLIProfile] {
        if let key = identity(profile, keychain: keychain)?.accountKey {
            return list(profile.kind).filter { $0.path != profile.path && identity($0, keychain: keychain)?.accountKey == key }
        }
        guard let kc = keychain, let fp = credentialFingerprint(profile, keychain: kc) else { return [] }
        return list(profile.kind).filter { $0.path != profile.path && credentialFingerprint($0, keychain: kc) == fp }
    }

    /// Undo `add` after a sign-in that did not finish: only a folder this run made, never the
    /// default one, and only while it holds no sign-in. Removes the folder itself; the shared
    /// items in it are links, removed as links (their targets in the default folder stay).
    public func discardUnsignedIn(_ profile: CLIProfile, keychain: CLIKeychain) throws {
        guard !profile.isDefault else { return }
        guard let identity = cleanupIdentity(profile) else { throw SwitcherError.message("Profile changed") }
        try removeInactive(identity, keychain: keychain, toTrash: false)
    }

    private func lockForRemoval(_ p: CLIProfile) throws -> FileHandle {
        let folder = try CLILoginRun.lockFolder(p)
        if p.kind == .agy {
            let dir = p.path + "/antigravity-cli"
            guard Self.isRealDirectory(dir),
                  try !fm.contentsOfDirectory(atPath: dir).contains(where: { $0.hasPrefix(".login-home-") }) else {
                throw SwitcherError.message("Check the agy login folder before removal")
            }
        }
        return folder
    }

    public struct CleanupIdentity: Equatable, Sendable {
        public let profile: CLIProfile
        fileprivate let device: dev_t
        fileprivate let inode: ino_t
        fileprivate let birth: Date

        public var archiveKey: String {
            ProfileArchive.key("cli/\(profile.id)/\(inode)/\(birth.timeIntervalSinceReferenceDate.bitPattern)")
        }
    }

    public func cleanupIdentity(_ p: CLIProfile) -> CleanupIdentity? {
        var st = stat()
        guard !p.isDefault, folderProblem(p) == nil, lstat(p.path, &st) == 0,
              st.st_mode & S_IFMT == S_IFDIR else { return nil }
        let birth = Date(timeIntervalSince1970: Double(st.st_birthtimespec.tv_sec) + Double(st.st_birthtimespec.tv_nsec) / 1e9)
        return CleanupIdentity(profile: p, device: st.st_dev, inode: st.st_ino, birth: birth)
    }

    /// Logical size, not reclaimable blocks: APFS clones can still share physical storage.
    public func privateFileBytes(_ expected: CleanupIdentity) -> Int64? {
        let root = expected.profile.path
        guard cleanupIdentity(expected.profile) == expected,
              let entries = fm.enumerator(atPath: root) else { return nil }
        var total: Int64 = 0
        for case let name as String in entries {
            var info = stat()
            guard !Task.isCancelled, lstat(root + "/" + name, &info) == 0 else { return nil }
            if info.st_dev != expected.device {
                entries.skipDescendants()
            } else if info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 {
                total += info.st_size
            }
        }
        return cleanupIdentity(expected.profile) == expected ? total : nil
    }

    /// Batch removal never runs logout or redirects the active pointer. Treat unreadable,
    /// malformed and partial credentials as protected, even when signIn reports signedOut.
    public func removeInactive(_ expected: CleanupIdentity, keychain: CLIKeychain, toTrash: Bool = true) throws {
        let p = expected.profile
        let lock = try pointerLock(p.kind)
        defer { withExtendedLifetime(lock) {} }
        let changed = SwitcherError.message("Profile changed or still holds credentials")
        guard cleanupIdentity(p) == expected else { throw changed }
        let folder = try lockForRemoval(p)
        defer { try? folder.close() }
        let current = active(p.kind)
        guard current.isDefault || (current.path != p.path && cleanupIdentity(current)?.inode != expected.inode),
              credentialsAbsent(p, keychain: keychain), cleanupIdentity(p) == expected else { throw changed }
        try dispose(p, toTrash: toTrash)
        CLIQuotaCache(env: env).remove(for: p)
    }

    private func credentialsAbsent(_ p: CLIProfile, keychain: CLIKeychain) -> Bool {
        let credential: String
        switch p.kind {
        case .claude:
            guard keychain.confirmedAbsent(service: claudeKeychainService(configDir: p.path), account: nil) else { return false }
            credential = "/.credentials.json"
        case .codex:
            guard keychain.confirmedAbsent(service: codexKeychainService, account: codexKeychainAccount(path: p.path)) else { return false }
            credential = "/auth.json"
        case .agy:
            credential = "/antigravity-cli/antigravity-oauth-token"
        }
        var st = stat()
        return lstat(p.path + credential, &st) != 0 && errno == ENOENT
    }

    /// A confirmation in Account Center names a particular inactive login. Keep the pointer
    /// locked across logout so another Switcher process cannot select it in the meantime.
    public func removeReviewed(_ expected: CleanupIdentity, fingerprint: String, keychain: CLIKeychain,
                               toTrash: Bool = true, logout: () -> Void) throws {
        let p = expected.profile
        let lock = try pointerLock(p.kind)
        defer { withExtendedLifetime(lock) {} }
        let changed = SwitcherError.message(L10n.t("Profile changed. Refresh and review it again.", "配置已变化，请刷新后重新核对。"))
        func inactive() -> Bool {
            let current = active(p.kind)
            return cleanupIdentity(p) == expected && (current.isDefault || (current.path != p.path && cleanupIdentity(current)?.inode != expected.inode))
        }
        guard inactive() else { throw changed }
        let folder = try lockForRemoval(p)
        defer { try? folder.close() }
        guard inactive(), credentialFingerprint(p, keychain: keychain) == fingerprint else { throw changed }
        logout()
        guard credentialFingerprint(p, keychain: keychain) == fingerprint || credentialsAbsent(p, keychain: keychain),
              inactive() else { throw changed }
        try dispose(p, toTrash: toTrash)
    }

    /// Remove an account: never the default one. When it is the active account, new processes go
    /// back to the default account first. The folder goes to the Trash (its sessions are shared
    /// links, so nothing of the default account goes with it). Sign the CLI out first
    /// (`kind.logoutArguments`) so its keychain item goes too.
    public func remove(_ profile: CLIProfile, toTrash: Bool = true, expected: CleanupIdentity? = nil) throws {
        let lock = try pointerLock(profile.kind)
        defer { withExtendedLifetime(lock) {} }
        guard !profile.isDefault else { throw SwitcherError.message("the default account stays; sign it out with the CLI itself") }
        guard folderProblem(profile) == nil else {
            throw SwitcherError.message("\(profile.path) is not one of Switcher's account folders")
        }
        let folder = try lockForRemoval(profile)
        defer { try? folder.close() }
        if let expected, cleanupIdentity(profile) != expected {
            throw SwitcherError.message(L10n.t("This profile changed. Check it before removing it again.", "配置已更改，请重新核对后再移除。"))
        }
        if active(profile.kind).path == profile.path { try setActiveLocked(defaultProfile(profile.kind)) }
        try dispose(profile, toTrash: toTrash)
    }

    private func dispose(_ profile: CLIProfile, toTrash: Bool) throws {
        if toTrash {
            try FileManager.default.trashItem(at: URL(fileURLWithPath: profile.path, isDirectory: true), resultingItemURL: nil)
        } else {
            try removeFolder(profile)
        }
        try? CLIMeta.edit(env) { $0.remove(kind: profile.kind, name: profile.name) }
    }

    private func removeFolder(_ profile: CLIProfile) throws {
        guard !profile.isDefault, folderProblem(profile) == nil else {
            throw SwitcherError.message("\(profile.path) is not one of Switcher's account folders")
        }
        // FileManager removes symlinks as links; it never follows them into the default folder.
        try FileManager.default.removeItem(atPath: profile.path)
    }
}

/// Intercepts `BROWSER` for CLI OAuth sign-ins so Switcher captures the loopback-callback URL
/// without automatically opening the user's default browser.
public enum CLIBrowserCapture {
    public static let openedURLEnv = "SWITCHER_OPENED_URL"

    public struct Session: Sendable {
        public let directory: String
        public let openerScript: String
        public let openedURLFile: String

        public func cleanup() {
            try? FileManager.default.removeItem(atPath: directory)
        }
    }

    public static func prepare() throws -> Session {
        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("switcher-browser-\(UUID().uuidString)")
        try FS.makePrivateDir(URL(fileURLWithPath: dir, isDirectory: true))
        let opener = (dir as NSString).appendingPathComponent("opener.sh")
        let urlFile = (dir as NSString).appendingPathComponent("opened-url")
        let script = "#!/bin/sh\n[ -n \"${\(openedURLEnv):-}\" ] && printf '%s' \"$1\" > \"${\(openedURLEnv)}\"\nexit 0\n"
        do {
            try FS.atomicWrite(Data(script.utf8), to: URL(fileURLWithPath: opener))
            guard chmod(opener, 0o700) == 0 else {
                throw POSIXError.current("making \(opener) executable")
            }
        } catch {
            try? FileManager.default.removeItem(atPath: dir)
            throw error
        }
        return Session(directory: dir, openerScript: opener, openedURLFile: urlFile)
    }

    public static func readCapturedURL(at path: String) -> URL? {
        guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return CLILoginRun.authorizationURL(in: trimmed)
    }

    /// Remove ambient variables that could redirect a Claude CLI child to another login or endpoint.
    public static func cleanClaudeAmbientEnv(_ env: inout [String: String]) {
        for key in Array(env.keys) where key.hasPrefix("ANTHROPIC_") || key.hasPrefix("CLAUDE_CODE_USE_") {
            env.removeValue(forKey: key)
        }
        for key in [
            "CLAUDE_CODE_OAUTH_TOKEN", "CLAUDE_CODE_OAUTH_REFRESH_TOKEN", "CLAUDE_CODE_OAUTH_SCOPES",
            "CLAUDE_SECURESTORAGE_CONFIG_DIR", "CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT",
        ] {
            env.removeValue(forKey: key)
        }
    }
}

/// The CLI's own sign-in (`claude auth login`, `codex login`, `AGY_CLI_CDE_AUTH_ACTION=login agy`)
/// run in a profile's folder with no terminal: it prints or intercepts the browser sign-in URL and
/// waits for the callback. Output is kept (last 8 KiB) for an error message. `cancel()` interrupts
/// it the way Ctrl-C would.
public final class CLILoginRun: @unchecked Sendable {
    public let profile: CLIProfile
    public let autoOpenBrowser: Bool
    private let isLoginRun: Bool
    private let process = Process()
    private var readFD: Int32 = -1
    private let lock = NSLock()
    private var buffer = Data()
    private var pipe: Pipe?
    private var inputPipe: Pipe?
    private var codeSent = false
    private var agyLoginStage: String?
    private var loginFolder: FileHandle?
    private var browserCapture: CLIBrowserCapture.Session?
    private var finalized = false
    private var finalizeError: String?

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static let loopbackSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 20
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.connectionProxyDictionary = [:]
        return URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }()

    public var promotionError: String? {
        lock.withLock { finalizeError }
    }

    public init(profile: CLIProfile, binary: String, arguments: [String]? = nil,
                workingDirectory: String? = nil, autoOpenBrowser: Bool = false,
                baseEnvironment: [String: String] = ProcessInfo.processInfo.environment) {
        self.profile = profile
        self.autoOpenBrowser = autoOpenBrowser
        self.isLoginRun = (arguments == nil)
        let cwd = workingDirectory ?? Self.inferredHome(for: profile)
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = arguments ?? profile.kind.loginArguments
        var env = CLICommands.environment(base: baseEnvironment, profile: profile)
        if env["HOME"] == nil { env["HOME"] = cwd }
        process.environment = env
        process.currentDirectoryURL = URL(fileURLWithPath: cwd, isDirectory: true)
    }

    static func inferredHome(for profile: CLIProfile) -> String {
        let parent = (profile.path as NSString).deletingLastPathComponent
        return profile.isDefault ? parent : (parent as NSString).deletingLastPathComponent
    }

    /// Coordinate Switcher's GUI and terminal sign-ins with cleanup without blocking other profiles.
    public static func lockFolder(_ profile: CLIProfile) throws -> FileHandle {
        let fd = open(profile.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError.current("opening profile folder") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var opened = stat(), current = stat()
        let deadline = Date().addingTimeInterval(1)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK, Date() < deadline else { throw SwitcherError.message("Profile is busy") }
            usleep(20_000)
        }
        guard fstat(fd, &opened) == 0, lstat(profile.path, &current) == 0,
              opened.st_dev == current.st_dev, opened.st_ino == current.st_ino else {
            throw SwitcherError.message("Profile is busy or changed")
        }
        return handle
    }

    /// Stage a temporary `HOME` inside `<profile>/antigravity-cli/.login-home-<uuid>` with
    /// `.gemini/cache/antigravity-keyring-unavailable` so `AGY_CLI_CDE_AUTH_ACTION=login` writes
    /// `<stage>/.gemini/jetski-standalone-oauth-token` instead of touching the login keychain.
    public static func prepareAgyLoginStaging(for profile: CLIProfile) throws -> String {
        guard profile.kind == .agy, !profile.isDefault else {
            throw SwitcherError.message("staging is only for named Antigravity CLI profiles")
        }
        let folder = try lockFolder(profile)
        defer { try? folder.close() }
        let root = (profile.path as NSString).deletingLastPathComponent
        if let p = CLIPath.problem(profile.path, root: root) { throw SwitcherError.message("\(profile.path): \(p)") }
        guard CLIProfiles.isRealDirectory(root), CLIProfiles.isRealDirectory(profile.path) else {
            throw SwitcherError.message("\(profile.path) is not a real folder")
        }
        let fd = open(profile.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw POSIXError.current("opening \(profile.path)") }
        defer { close(fd) }
        try CLIProfiles.prepareAgyProfile(dirFD: fd, profilePath: profile.path)

        let cliFD = openat(fd, "antigravity-cli", O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard cliFD >= 0 else { throw SwitcherError.message("\(profile.path)/antigravity-cli is not a real folder") }
        defer { close(cliFD) }

        let stageName = ".login-home-\(UUID().uuidString)"
        guard mkdirat(cliFD, stageName, 0o700) == 0 else {
            throw POSIXError.current("creating \(profile.path)/antigravity-cli/\(stageName)")
        }
        let stagePath = profile.path + "/antigravity-cli/" + stageName
        let stageFD = openat(cliFD, stageName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard stageFD >= 0 else {
            try? FileManager.default.removeItem(atPath: stagePath)
            throw SwitcherError.message("\(stagePath) is not a real folder")
        }
        defer { close(stageFD) }

        guard mkdirat(stageFD, ".gemini", 0o700) == 0 else {
            try? FileManager.default.removeItem(atPath: stagePath)
            throw POSIXError.current("creating \(stagePath)/.gemini")
        }
        let geminiFD = openat(stageFD, ".gemini", O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard geminiFD >= 0 else {
            try? FileManager.default.removeItem(atPath: stagePath)
            throw SwitcherError.message("\(stagePath)/.gemini is not a real folder")
        }
        defer { close(geminiFD) }

        guard mkdirat(geminiFD, "cache", 0o700) == 0 else {
            try? FileManager.default.removeItem(atPath: stagePath)
            throw POSIXError.current("creating \(stagePath)/.gemini/cache")
        }
        let cacheFD = openat(geminiFD, "cache", O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard cacheFD >= 0 else {
            try? FileManager.default.removeItem(atPath: stagePath)
            throw SwitcherError.message("\(stagePath)/.gemini/cache is not a real folder")
        }
        defer { close(cacheFD) }

        let markerFD = openat(cacheFD, "antigravity-keyring-unavailable", O_WRONLY | O_CREAT | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard markerFD >= 0 else {
            try? FileManager.default.removeItem(atPath: stagePath)
            throw SwitcherError.message("\(stagePath)/.gemini/cache/antigravity-keyring-unavailable could not be created")
        }
        var mst = stat()
        let okMarker = fstat(markerFD, &mst) == 0
            && (mst.st_mode & S_IFMT) == S_IFREG
            && ftruncate(markerFD, 0) == 0
            && fchmod(markerFD, 0o600) == 0
        _ = futimens(markerFD, nil)
        close(markerFD)
        guard okMarker else {
            try? FileManager.default.removeItem(atPath: stagePath)
            throw SwitcherError.message("\(stagePath)/.gemini/cache/antigravity-keyring-unavailable could not be secured")
        }
        return stagePath
    }

    /// Move `<loginHome>/.gemini/jetski-standalone-oauth-token` into `<profile>/antigravity-cli/antigravity-oauth-token`
    /// via `renameat` (never copying) and remove `loginHome`. Throws when `succeeded` is true and the
    /// staged token cannot be verified and moved into place.
    public static func finalizeAgyLoginStaging(loginHome: String, for profile: CLIProfile, succeeded: Bool) throws {
        let folder = try lockFolder(profile)
        defer { try? folder.close() }
        defer { try? FileManager.default.removeItem(atPath: loginHome) }
        guard succeeded, profile.kind == .agy, !profile.isDefault else { return }
        let root = (profile.path as NSString).deletingLastPathComponent
        if let problem = CLIPath.problem(profile.path, root: root) {
            throw SwitcherError.message("\(profile.path): \(problem)")
        }
        guard CLIProfiles.isRealDirectory(root), CLIProfiles.isRealDirectory(profile.path) else {
            throw SwitcherError.message("\(profile.path) is not a real folder")
        }
        let profileFD = open(profile.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard profileFD >= 0 else { throw POSIXError.current("opening \(profile.path)") }
        defer { close(profileFD) }

        let cliFD = openat(profileFD, "antigravity-cli", O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard cliFD >= 0 else { throw SwitcherError.message("\(profile.path)/antigravity-cli is not a real folder") }
        defer { close(cliFD) }

        let dest = profile.path + "/antigravity-cli/antigravity-oauth-token"
        var dst = stat()
        if fstatat(cliFD, "antigravity-oauth-token", &dst, AT_SYMLINK_NOFOLLOW) == 0 {
            guard (dst.st_mode & S_IFMT) == S_IFREG else {
                throw SwitcherError.message("\(dest) exists and is not a regular file")
            }
        } else if errno != ENOENT {
            throw POSIXError.current("checking \(dest)")
        }

        let stageFD = open(loginHome, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard stageFD >= 0 else { throw SwitcherError.message("Antigravity CLI staging folder is missing") }
        defer { close(stageFD) }

        let geminiFD = openat(stageFD, ".gemini", O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard geminiFD >= 0 else { throw SwitcherError.message("Antigravity CLI finished without writing a sign-in token") }
        defer { close(geminiFD) }

        let tokenFD = openat(geminiFD, "jetski-standalone-oauth-token", O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard tokenFD >= 0 else {
            throw SwitcherError.message("Antigravity CLI finished without writing a sign-in token")
        }
        defer { close(tokenFD) }
        var sst = stat()
        guard fstat(tokenFD, &sst) == 0, (sst.st_mode & S_IFMT) == S_IFREG else {
            throw SwitcherError.message("staged Antigravity CLI token is not a regular file")
        }
        let file = FileHandle(fileDescriptor: tokenFD, closeOnDealloc: false)
        guard let data = try file.readToEnd(), let raw = String(data: data, encoding: .utf8),
              let credential = AntigravityUsage.Credential(keyring: raw),
              CLIProfiles.isUsableAgyCredential(credential) else {
            throw SwitcherError.message("Antigravity CLI finished without a usable sign-in token")
        }
        guard fchmod(tokenFD, 0o600) == 0 else {
            throw POSIXError.current("setting permissions on staged Antigravity CLI token")
        }

        guard renameat(geminiFD, "jetski-standalone-oauth-token", cliFD, "antigravity-oauth-token") == 0 else {
            throw POSIXError.current("moving Antigravity CLI token into \(dest)")
        }
    }

    public func start() throws {
        var staged: String?
        var capture: CLIBrowserCapture.Session?
        var env = process.environment ?? [:]
        if isLoginRun {
            if profile.kind == .claude {
                CLIBrowserCapture.cleanClaudeAmbientEnv(&env)
            }
            if profile.kind == .agy {
                env.removeValue(forKey: CLIKind.agy.envVar)
                env["AGY_CLI_CDE_AUTH_ACTION"] = "login"
                env["SWITCHER_BYPASS"] = "1"
                if !profile.isDefault {
                    let path = try Self.prepareAgyLoginStaging(for: profile)
                    staged = path
                    agyLoginStage = path
                    env["HOME"] = path
                }
            }
            if !autoOpenBrowser, profile.kind == .claude || profile.kind == .codex {
                env.removeValue(forKey: "BROWSER")
                do {
                    let session = try CLIBrowserCapture.prepare()
                    capture = session
                    lock.withLock { browserCapture = session }
                    env["BROWSER"] = session.openerScript
                    env[CLIBrowserCapture.openedURLEnv] = session.openedURLFile
                } catch {
                    if let staged {
                        agyLoginStage = nil
                        try? Self.finalizeAgyLoginStaging(loginHome: staged, for: profile, succeeded: false)
                    }
                    throw error
                }
            }
            process.environment = env
        }
        let out = Pipe()
        if (profile.kind.signInReadsCode || profile.kind == .claude), isLoginRun {
            // agy reads the code from stdin; Claude Code also accepts code#state on stdin if browser callback fails.
            let input = Pipe()
            inputPipe = input
            process.standardInput = input
        } else {
            process.standardInput = FileHandle.nullDevice
        }
        process.standardOutput = out
        process.standardError = out
        // Never wait for end-of-file: a process started elsewhere at the same moment can inherit
        // the pipe's write end and hold it open. Read what is there, as it comes and at the end.
        readFD = out.fileHandleForReading.fileDescriptor
        _ = fcntl(readFD, F_SETFL, fcntl(readFD, F_GETFL) | O_NONBLOCK)
        pipe = out
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            guard let self else { h.readabilityHandler = nil; return }
            if self.drain() { h.readabilityHandler = nil }
        }
        do {
            if isLoginRun, !profile.isDefault, profile.kind != .agy { loginFolder = try Self.lockFolder(profile) }
            try process.run()
        } catch {
            try? loginFolder?.close()
            loginFolder = nil
            out.fileHandleForReading.readabilityHandler = nil
            pipe = nil
            if let capture {
                lock.withLock { browserCapture = nil }
                capture.cleanup()
            }
            if let staged {
                agyLoginStage = nil
                try? Self.finalizeAgyLoginStaging(loginHome: staged, for: profile, succeeded: false)
            }
            throw error
        }
    }

    /// Everything readable now, without blocking. Returns true at EOF so the read-source is cleared.
    @discardableResult
    private func drain() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard readFD >= 0 else { return true }
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(readFD, &chunk, chunk.count)
            if n > 0 {
                buffer.append(contentsOf: chunk[0..<n])
                if buffer.count > 16384 { buffer = buffer.suffix(8192) }
            } else if n == 0 {
                return true
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                return false
            } else {
                return true
            }
        }
    }

    private func finishAfterExit(succeeded: Bool) {
        pipe?.fileHandleForReading.readabilityHandler = nil
        drain()
        let (stage, capture, input): (String?, CLIBrowserCapture.Session?, Pipe?) = lock.withLock {
            guard !finalized else { return (nil, nil, nil) }
            finalized = true
            try? loginFolder?.close()
            loginFolder = nil
            let s = agyLoginStage
            agyLoginStage = nil
            let c = browserCapture
            browserCapture = nil
            let inp = inputPipe
            inputPipe = nil
            return (s, c, inp)
        }
        try? input?.fileHandleForWriting.close()
        capture?.cleanup()
        if let stage {
            do {
                try Self.finalizeAgyLoginStaging(loginHome: stage, for: profile, succeeded: succeeded)
            } catch {
                let msg = error.localizedDescription
                lock.withLock {
                    finalizeError = msg
                    if !buffer.isEmpty, buffer.last != UInt8(ascii: "\n") {
                        buffer.append(UInt8(ascii: "\n"))
                    }
                    buffer.append(contentsOf: msg.utf8)
                    buffer.append(UInt8(ascii: "\n"))
                    if buffer.count > 16384 { buffer = buffer.suffix(8192) }
                }
            }
        }
    }

    public var isRunning: Bool { process.isRunning }

    /// Blocks until the sign-in ends. Returns its exit status (or `1` if staging promotion failed).
    @discardableResult
    public func wait() -> Int32 {
        process.waitUntilExit()
        let rawStatus = process.terminationStatus
        finishAfterExit(succeeded: rawStatus == 0)
        return (rawStatus == 0 && promotionError != nil) ? 1 : rawStatus
    }

    /// Waits up to `timeout` seconds for the process to exit without killing it.
    public func wait(timeout: TimeInterval) -> (exited: Bool, status: Int32) {
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning, Date() < deadline { usleep(20_000) }
        guard !process.isRunning else { return (false, -1) }
        let rawStatus = process.terminationStatus
        finishAfterExit(succeeded: rawStatus == 0)
        let status: Int32 = (rawStatus == 0 && promotionError != nil) ? 1 : rawStatus
        return (true, status)
    }

    /// Interrupt (SIGINT), then terminate and kill if it does not stop within `grace` seconds.
    public func cancel(grace: TimeInterval = 3) {
        if !process.isRunning {
            finishAfterExit(succeeded: process.terminationStatus == 0)
            return
        }
        process.interrupt()
        let deadline = Date().addingTimeInterval(grace)
        while process.isRunning, Date() < deadline { usleep(20_000) }
        process.terminateAndWait(grace: 1)
        finishAfterExit(succeeded: false)
    }

    /// The URL captured from the `BROWSER` interception script (contains loopback `redirect_uri`),
    /// or nil if not captured yet.
    public var capturedBrowserURL: URL? {
        guard let path = lock.withLock({ browserCapture?.openedURLFile }) else { return nil }
        return CLIBrowserCapture.readCapturedURL(at: path)
    }

    /// The authorization URL the CLI printed or passed to `BROWSER` (prefers the intercepted
    /// browser URL so loopback callback works automatically).
    public var authorizationURL: URL? {
        capturedBrowserURL ?? Self.authorizationURL(in: output())
    }

    /// The loopback callback port parsed from `authorizationURL`'s `redirect_uri`, if any.
    public var callbackPort: Int? {
        guard let authURL = authorizationURL,
              let comps = URLComponents(url: authURL, resolvingAgainstBaseURL: false),
              let redirect = comps.queryItems?.first(where: { $0.name == "redirect_uri" })?.value,
              let redirComps = URLComponents(string: redirect),
              let host = redirComps.host?.lowercased(),
              host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]",
              let port = redirComps.port else { return nil }
        return port
    }

    /// Forward a pasted loopback callback URL to the waiting CLI listener, or submit a pasted
    /// `code#state` / authorization code to the running CLI's stdin.
    public func submitPaste(_ raw: String) async throws {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SwitcherError.message("paste the authorization code or callback URL")
        }
        if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https"
        {
            if profile.kind == .agy {
                guard submitAuthorizationCode(trimmed) else {
                    throw SwitcherError.message("that address does not carry a code")
                }
                return
            }
            guard let expectedPort = callbackPort,
                  let host = url.host?.lowercased(),
                  host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]",
                  url.port == expectedPort,
                  let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  comps.queryItems?.contains(where: { $0.name == "code" && !($0.value ?? "").isEmpty }) == true
            else {
                throw SwitcherError.message("that address isn't from this sign-in (expected localhost:\(callbackPort.map(String.init) ?? "?") with code=)")
            }
            var target = comps
            target.scheme = "http"
            target.host = "127.0.0.1"
            target.port = expectedPort
            guard let targetURL = target.url else {
                throw SwitcherError.message("invalid callback URL")
            }
            let req = URLRequest(url: targetURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
            let (_, response) = try await Self.loopbackSession.data(for: req)
            if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                throw SwitcherError.message("CLI callback listener returned HTTP \(http.statusCode)")
            }
            return
        }
        if profile.kind == .claude {
            let parts = trimmed.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty,
                  !trimmed.contains(where: { $0.isWhitespace }) else {
                throw SwitcherError.message("paste the code#state shown on the page, or the full localhost callback URL")
            }
            let handle: FileHandle? = lock.withLock {
                guard process.isRunning, let input = inputPipe else { return nil }
                return input.fileHandleForWriting
            }
            guard let handle else { throw SwitcherError.message("this sign-in has ended") }
            try handle.write(contentsOf: Data((trimmed + "\n").utf8))
            return
        }
        if profile.kind == .agy {
            guard submitAuthorizationCode(trimmed) else {
                throw SwitcherError.message("invalid authorization code")
            }
            return
        }
        throw SwitcherError.message("paste the full localhost callback URL")
    }

    /// The first OAuth authorization URL in `text` (agy, Claude Code or Codex).
    public static func authorizationURL(in text: String) -> URL? {
        let plain = text.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression)
        for token in plain.split(whereSeparator: { $0.isWhitespace }) {
            let t = String(token).trimmingCharacters(in: CharacterSet(charactersIn: "\"'<>()[]"))
            guard t.hasPrefix("https://"), let url = URL(string: t),
                  url.scheme == "https", let host = url.host?.lowercased() else { continue }
            if host == "accounts.google.com" { return url }
            if url.path.hasSuffix("/oauth/authorize"),
               host == "claude.ai" || host == "claude.com" || host == "platform.claude.com" || host == "auth.openai.com" {
                return url
            }
        }
        return nil
    }

    /// What the user pasted, as the code agy asks for: either the code itself or the whole
    /// callback address that carries `code=`. nil when it is empty or has whitespace inside.
    public static func normalizedAuthorizationCode(_ pasted: String) -> String? {
        let t = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        if let comps = URLComponents(string: t), comps.scheme != nil,
           let code = comps.queryItems?.first(where: { $0.name == "code" })?.value, !code.isEmpty {
            return code
        }
        return t.contains(where: { $0.isWhitespace }) ? nil : t
    }

    /// Hand the authorization code to agy. True when it was written; only the first call counts.
    @discardableResult
    public func submitAuthorizationCode(_ pasted: String) -> Bool {
        guard let code = Self.normalizedAuthorizationCode(pasted) else { return false }
        let handle: FileHandle? = lock.withLock {
            guard !codeSent, process.isRunning, let input = inputPipe else { return nil }
            codeSent = true
            return input.fileHandleForWriting
        }
        guard let handle else { return false }
        do {
            try handle.write(contentsOf: Data((code + "\n").utf8))
            try? handle.close()
            return true
        } catch {
            return false
        }
    }

    /// The last of what the CLI printed, for an error message.
    public func output() -> String {
        drain()
        lock.lock(); defer { lock.unlock() }
        return String(decoding: buffer.suffix(8192), as: UTF8.self)
    }

    deinit {
        pipe?.fileHandleForReading.readabilityHandler = nil
        browserCapture?.cleanup()
        if let stage = agyLoginStage {
            try? FileManager.default.removeItem(atPath: stage)
        }
    }
}
