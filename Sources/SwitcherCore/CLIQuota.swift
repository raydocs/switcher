import Foundation

// Quota of CLI profiles: Claude Code (statusline copy, else the OAuth usage endpoint) and Codex
// (`codex app-server` over stdio). Ported from token-arcade's remaining-range.
//
// Nothing here refreshes a token, prints one or stores one. Reads never change a profile; the
// only thing that can (`ClaudeCodeQuota.renewLogin`) runs the real CLI and is called explicitly.

public struct CLIQuotaWindow: Equatable, Codable, Sendable {
    /// `5h`, `week`, `week (Opus)`, `<n>m`, …
    public var label: String
    public var usedPercent: Double
    public var resetsAt: Date?

    public init(label: String, usedPercent: Double, resetsAt: Date?) {
        self.label = label
        self.usedPercent = usedPercent
        self.resetsAt = resetsAt
    }
}

public struct CLIResetPass: Equatable, Codable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case session, weekly, fable, full, credit
    }

    public var kind: Kind
    public var count: Int
    /// Earliest expiration among active grants of this kind, if any expires.
    public var expiresAt: Date?

    public init(kind: Kind, count: Int, expiresAt: Date? = nil) {
        self.kind = kind
        self.count = count
        self.expiresAt = expiresAt
    }
}

public struct CLIQuota: Equatable, Codable, Sendable {
    public var windows: [CLIQuotaWindow]
    /// `statusline`, `usage endpoint` or `codex app-server`.
    public var source: String
    public var observedAt: Date
    public var plan: String?
    /// Accumulated rate-limit reset passes (Claude Code `cedar_ember` or Codex `wham/rate-limit-reset-credits`).
    /// `nil` means the reading did not include reset info; `[]` means known to hold none.
    public var resetPasses: [CLIResetPass]?
    /// Fallback signal from `.claude.json` (`unusedLimitResetStatusCache`) when exact counts weren't fetched yet.
    public var unusedResetValidUntil: Date?

    public init(windows: [CLIQuotaWindow], source: String, observedAt: Date, plan: String? = nil,
                resetPasses: [CLIResetPass]? = nil, unusedResetValidUntil: Date? = nil) {
        self.windows = windows
        self.source = source
        self.observedAt = observedAt
        self.plan = plan
        self.resetPasses = resetPasses
        self.unusedResetValidUntil = unusedResetValidUntil
    }
}

public enum CLIQuotaError: Error, LocalizedError, Equatable {
    /// No usable sign-in for this profile.
    case signedOut
    /// The stored access token has run out. Switcher never refreshes it; renew it with the CLI.
    case signInExpired
    case unavailable(String)

    /// The service said too many requests (HTTP 429): wait the longest before asking again.
    public var isRateLimited: Bool {
        if case .unavailable(let m) = self { return m.contains("HTTP 429") }
        return false
    }

    public var errorDescription: String? {
        switch self {
        case .signedOut: "not signed in"
        case .signInExpired: "the sign-in has expired; renew it with the CLI"
        case .unavailable(let m): m
        }
    }
}

// MARK: - HTTP

public protocol HTTPGetter: Sendable {
    /// The status code and body. Throws only when no response arrived.
    func get(_ url: URL, headers: [String: String]) async throws -> (Int, Data)
}

/// URLSession with a 15 s timeout, no redirects followed and no cookies.
public final class URLSessionHTTPGetter: HTTPGetter, Sendable {
    final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static let sharedSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 15
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }()

    public init() {}

    public func get(_ url: URL, headers: [String: String]) async throws -> (Int, Data) {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.httpMethod = "GET"
        req.httpShouldHandleCookies = false
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let (data, response) = try await Self.sharedSession.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (http.statusCode, data)
    }
}

// MARK: - JSON helpers

enum QuotaJSON {
    /// A finite JSON number (not a boolean).
    static func number(_ v: Any?) -> Double? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        return d.isFinite ? d : nil
    }

    static func percent(_ v: Any?) -> Double? {
        guard let d = number(v), d >= 0, d <= 100 else { return nil }
        return d
    }
}

// MARK: - Claude Code

public enum ClaudeCodeQuota {
    public static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage?cedar_ember=1&skip_spend=1")!
    public static let fallbackClaudeVersion = "2.1.325"
    public static let userAgent = "claude-cli/\(fallbackClaudeVersion) (external, cli)"
    /// A statusline reading younger than this answers without any request.
    public static let statuslineFresh: TimeInterval = 5 * 60
    /// When the usage request fails, a statusline reading up to this old still answers.
    public static let statuslineFallback: TimeInterval = 15 * 60
    /// Maximum trust window Claude Code sets on `unusedLimitResetStatusCache` (3 days).
    static let unusedResetMaxAge: TimeInterval = 3 * 86_400
    /// Attempts to auto-renew a profile's login are at least this far apart (measured from last success).
    public static let renewInterval: TimeInterval = 10 * 60
    static let renewTimeout: TimeInterval = 45
    private static let renewLock = NSLock()

    public static func read(profile: CLIProfile, profiles: CLIProfiles, keychain: CLIKeychain, http: HTTPGetter,
                            preferEndpoint: Bool = false, now: Date = Date()) async throws -> CLIQuota {
        guard profile.kind == .claude else { throw CLIQuotaError.unavailable("not a Claude Code profile") }
        let statusline = readStatusline(profile: profile, now: now)
        let oauth = profiles.claudeOAuth(profile, keychain: keychain)
        let plan = CLIProfiles.claudePlan(from: oauth, account: profiles.claudeOAuthAccount(profile))

        if !preferEndpoint, var p = statusline, now.timeIntervalSince(p.observedAt) < statuslineFresh {
            p.plan = plan
            applyUnusedResetHint(&p, profile: profile, profiles: profiles, now: now)
            return p
        }

        // A sign-in problem is reported as such; a passive reading never hides it.
        guard let oauth, let token = oauth["accessToken"] as? String, !token.isEmpty else {
            if var p = statusline, now.timeIntervalSince(p.observedAt) < statuslineFresh {
                p.plan = plan
                applyUnusedResetHint(&p, profile: profile, profiles: profiles, now: now)
                return p
            }
            throw CLIQuotaError.signedOut
        }
        if let expiresMs = QuotaJSON.number(oauth["expiresAt"]), Date(timeIntervalSince1970: expiresMs / 1000) <= now {
            throw CLIQuotaError.signInExpired
        }

        let cached = readCachedUsage(profile: profile, profiles: profiles, now: now)
        let passive: CLIQuota? = switch (statusline, cached) {
        case let (s?, c?): s.observedAt >= c.observedAt ? s : c
        case let (s?, nil): s
        case let (nil, c?): c
        case (nil, nil): nil
        }

        if !preferEndpoint, var p = passive, now.timeIntervalSince(p.observedAt) < statuslineFresh {
            p.plan = plan
            applyUnusedResetHint(&p, profile: profile, profiles: profiles, now: now)
            return p
        }

        // Who this read is for: the account and a fingerprint of the token, compared again after
        // the response. The fingerprint stays in memory; it is never stored.
        let before = identityStamp(profile: profile, profiles: profiles, token: token)
        let result: CLIQuota
        do {
            var quota = try await requestUsage(token: token, http: http, now: now)
            quota.plan = plan
            result = quota
        } catch {
            let message = (error as? CLIQuotaError)?.errorDescription ?? "Claude usage request failed or timed out."
            guard var p = passive else {
                throw error is CLIQuotaError ? error : CLIQuotaError.unavailable(message)
            }
            guard now.timeIntervalSince(p.observedAt) <= statuslineFallback else {
                throw CLIQuotaError.unavailable("\(message) The last statusline reading (\(ISO8601DateFormatter().string(from: p.observedAt))) is too old to stand in for current quota.")
            }
            p.plan = plan
            applyUnusedResetHint(&p, profile: profile, profiles: profiles, now: now)
            result = p
        }
        guard identityStamp(profile: profile, profiles: profiles, keychain: keychain) == before else {
            throw CLIQuotaError.unavailable("the account changed during the read; try again")
        }
        return result
    }

    struct IdentityStamp: Equatable {
        var accountKey: String?
        var tokenPrefix: String?
    }

    static func identityStamp(profile: CLIProfile, profiles: CLIProfiles, token: String?) -> IdentityStamp {
        IdentityStamp(accountKey: profiles.identity(profile)?.accountKey,
                      tokenPrefix: token.map { String(SHA256.hex(Data($0.utf8)).prefix(16)) })
    }

    static func identityStamp(profile: CLIProfile, profiles: CLIProfiles, keychain: CLIKeychain) -> IdentityStamp {
        identityStamp(profile: profile, profiles: profiles,
                      token: profiles.claudeOAuth(profile, keychain: keychain)?["accessToken"] as? String)
    }

    static func requestUsage(token: String, http: HTTPGetter, now: Date) async throws -> CLIQuota {
        let status: Int, data: Data
        let headers = [
            "Authorization": "Bearer \(token)",
            "anthropic-beta": "oauth-2025-04-20",
            "Content-Type": "application/json",
            "User-Agent": userAgent,
        ]
        do {
            (status, data) = try await http.get(usageURL, headers: headers)
        } catch {
            throw CLIQuotaError.unavailable("Claude usage request failed or timed out.")
        }
        guard (200..<300).contains(status) else {
            throw CLIQuotaError.unavailable("Claude usage HTTP \(status)\(status == 429 ? "; do not poll or retry now" : "").")
        }
        guard let raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw CLIQuotaError.unavailable("Claude usage returned invalid JSON.")
        }
        let windows = normalize(raw)
        guard !windows.isEmpty else { throw CLIQuotaError.unavailable("Claude usage returned no usable windows.") }
        return CLIQuota(windows: windows, source: "usage endpoint", observedAt: now, resetPasses: parseResetPasses(raw, now: now))
    }

    /// Accumulated `/limit-reset` passes (`cedar_ember`) returned by `/api/oauth/usage?cedar_ember=1&skip_spend=1`.
    /// Nil when `cedar_ember` is absent/null (caller did not ask or server omitted it); `[]` when known empty/ineligible.
    static func parseResetPasses(_ raw: [String: Any], now: Date) -> [CLIResetPass]? {
        guard let rawCE = raw["cedar_ember"], !(rawCE is NSNull),
              let ce = rawCE as? [String: Any] else { return nil }
        guard (ce["eligible"] as? Bool) == true else {
            if CLIProfiles.nonEmpty(ce["ineligible_reason"]) == "unavailable" { return nil }
            return []
        }
        var counts: [CLIResetPass.Kind: Int] = [:]
        var expiries: [CLIResetPass.Kind: Date] = [:]
        for g in ce["grants"] as? [[String: Any]] ?? [] {
            guard (g["paused"] as? Bool) != true else { continue }
            let left = max(0, Int((QuotaJSON.number(g["resets_left"]) ?? 0).rounded(.down)))
            let usableNow = (g["usable_now"] as? Bool) == true
            guard left > 0 || usableNow else { continue }
            let count = max(left, usableNow ? 1 : 0)
            var endsAt: Date?
            if let ends = g["ends_at"], !(ends is NSNull) {
                guard let s = CLIProfiles.nonEmpty(ends),
                      let d = ISO8601DateFormatter.lenient(s), d > now else { continue }
                endsAt = d
            }
            let kind: CLIResetPass.Kind
            if (g["gives_back_weekly"] as? Bool) == true {
                kind = .fable
            } else if let t = CLIProfiles.nonEmpty(g["type"])?.lowercased(),
                      let parsed = CLIResetPass.Kind(rawValue: t) {
                kind = parsed
            } else {
                let clears = (g["clears"] as? [Any])?.compactMap { CLIProfiles.nonEmpty($0) } ?? []
                let hasFive = clears.contains("five_hour")
                let hasOther = clears.contains { $0 != "five_hour" }
                kind = (hasFive && !hasOther) ? .session : (hasOther && !hasFive ? .weekly : .full)
            }
            counts[kind, default: 0] += count
            if let endsAt {
                expiries[kind] = expiries[kind].map { min($0, endsAt) } ?? endsAt
            }
        }
        return CLIResetPass.Kind.allCases.compactMap { kind in
            counts[kind].map { CLIResetPass(kind: kind, count: $0, expiresAt: expiries[kind]) }
        }
    }

    /// Both response shapes: `limits[]` (session / weekly_all / weekly_scoped) or `five_hour`,
    /// `seven_day`, `seven_day_opus`, `seven_day_sonnet`. Windows with a value outside 0…100 or an
    /// unreadable reset time are dropped.
    static func normalize(_ raw: [String: Any]) -> [CLIQuotaWindow] {
        var out: [CLIQuotaWindow] = []
        func add(_ label: String, _ percent: Any?, _ reset: Any?) {
            guard let p = QuotaJSON.percent(percent) else { return }
            var date: Date?
            if let reset, !(reset is NSNull) {
                guard let s = reset as? String, let d = ISO8601DateFormatter.lenient(s) else { return }
                date = d
            }
            out.append(CLIQuotaWindow(label: label, usedPercent: p, resetsAt: date))
        }
        if let limits = raw["limits"] as? [Any], !limits.isEmpty {
            for case let limit as [String: Any] in limits {
                switch limit["kind"] as? String {
                case "session": add("5h", limit["percent"], limit["resets_at"])
                case "weekly_all": add("week", limit["percent"], limit["resets_at"])
                case "weekly_scoped":
                    let scope = limit["scope"] as? [String: Any]
                    if CLIProfiles.nonEmpty(scope?["surface"]) != nil { continue }
                    let model = scope?["model"] as? [String: Any]
                    let name = CLIProfiles.nonEmpty(model?["display_name"]) ?? CLIProfiles.nonEmpty(model?["id"])
                    add(name.map { "week (\($0))" } ?? "week (scoped)", limit["percent"], limit["resets_at"])
                default: break
                }
            }
        } else {
            for (key, label) in [
                ("five_hour", "5h"),
                ("seven_day", "week"),
                ("seven_day_fable", "week (Fable)"),
                ("seven_day_opus", "week (Opus)"),
                ("seven_day_sonnet", "week (Sonnet)"),
            ] {
                if let v = raw[key] as? [String: Any] { add(label, v["utilization"], v["resets_at"]) }
            }
        }
        return out
    }

    /// `<profile>/rate-limits.json`, the statusline's copy of Claude Code's `rate_limits`. Nil when
    /// absent, malformed, dated in the future or with every window past its reset (a window that
    /// has reset no longer describes current usage; it is never extrapolated).
    static func readStatusline(profile: CLIProfile, now: Date) -> CLIQuota? {
        guard let data = FileManager.default.contents(atPath: profile.path + "/rate-limits.json"),
              let snap = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let captured = (snap["capturedAt"] as? String).flatMap(ISO8601DateFormatter.lenient),
              captured <= now.addingTimeInterval(60),
              let limits = snap["rate_limits"] as? [String: Any] else { return nil }
        var windows: [CLIQuotaWindow] = []
        for (key, label) in [("five_hour", "5h"), ("seven_day", "week")] {
            guard let w = limits[key] as? [String: Any], let reset = QuotaJSON.number(w["resets_at"]),
                  let used = QuotaJSON.percent(w["used_percentage"]) else { continue }
            let resetsAt = Date(timeIntervalSince1970: reset)
            if resetsAt > now { windows.append(CLIQuotaWindow(label: label, usedPercent: used, resetsAt: resetsAt)) }
        }
        guard !windows.isEmpty else { return nil }
        return CLIQuota(windows: windows, source: "statusline", observedAt: captured)
    }

    /// `<claudeJSON>`'s `cachedUsageUtilization`, written by Claude Code (including `claude -p /usage`).
    /// Trusted only when its `accountUuid` matches `oauthAccount.accountUuid`.
    static func readCachedUsage(profile: CLIProfile, profiles: CLIProfiles, now: Date) -> CLIQuota? {
        guard let data = FileManager.default.contents(atPath: profiles.env.claudeJSON(profile)),
              let doc = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let account = doc["oauthAccount"] as? [String: Any],
              let accountUUID = CLIProfiles.nonEmpty(account["accountUuid"]),
              let cached = doc["cachedUsageUtilization"] as? [String: Any],
              CLIProfiles.nonEmpty(cached["accountUuid"]) == accountUUID,
              let fetchedAtMs = QuotaJSON.number(cached["fetchedAtMs"]), fetchedAtMs > 0,
              let utilization = cached["utilization"] as? [String: Any] else { return nil }
        let captured = Date(timeIntervalSince1970: fetchedAtMs / 1000)
        guard captured <= now.addingTimeInterval(60) else { return nil }
        let windows = normalize(utilization).filter { $0.resetsAt.map { $0 > now } ?? true }
        guard !windows.isEmpty else { return nil }
        return CLIQuota(windows: windows, source: "claude cache", observedAt: captured)
    }

    enum UnusedResetState: Equatable {
        case holds(Date)
        case none
        case unknown
    }

    /// Reads Claude Code's `unusedLimitResetStatusCache` from `.claude.json` when it matches `oauthAccount.accountUuid`.
    static func readUnusedResetCache(profile: CLIProfile, profiles: CLIProfiles, now: Date) -> UnusedResetState {
        guard let data = FileManager.default.contents(atPath: profiles.env.claudeJSON(profile)),
              let doc = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let account = doc["oauthAccount"] as? [String: Any],
              let accountUUID = CLIProfiles.nonEmpty(account["accountUuid"]),
              let entry = doc["unusedLimitResetStatusCache"] as? [String: Any],
              CLIProfiles.nonEmpty(entry["accountUuid"]) == accountUUID,
              let holds = entry["holdsUnusedReset"] as? Bool,
              let checkedMs = QuotaJSON.number(entry["checkedAt"]), checkedMs > 0 else { return .unknown }
        let checkedAt = Date(timeIntervalSince1970: checkedMs / 1000)
        guard checkedAt <= now.addingTimeInterval(60), now.timeIntervalSince(checkedAt) < unusedResetMaxAge else {
            return .unknown
        }
        if !holds { return .none }
        guard let validMs = QuotaJSON.number(entry["validUntil"]), validMs > 0 else { return .unknown }
        let validUntil = min(checkedAt.addingTimeInterval(unusedResetMaxAge), Date(timeIntervalSince1970: validMs / 1000))
        return validUntil > now ? .holds(validUntil) : .unknown
    }

    private static func applyUnusedResetHint(_ quota: inout CLIQuota, profile: CLIProfile, profiles: CLIProfiles, now: Date) {
        switch readUnusedResetCache(profile: profile, profiles: profiles, now: now) {
        case .holds(let until):
            quota.unusedResetValidUntil = until
        case .none:
            quota.resetPasses = []
            quota.unusedResetValidUntil = nil
        case .unknown:
            break
        }
    }

    // MARK: Keep-alive

    /// Runs one executable: `(file, arguments, cwd, environment, timeout)`. Throws on a failed run.
    public typealias Run = (_ file: String, _ arguments: [String], _ cwd: String, _ environment: [String: String], _ timeout: TimeInterval) throws -> Void

    /// True when this Claude profile holds a refresh token whose sign-in has not expired yet,
    /// so `claude -p /usage` can renew an expired access token without re-authenticating.
    public static func canAutoRenew(profile: CLIProfile, profiles: CLIProfiles, keychain: CLIKeychain, now: Date = Date()) -> Bool {
        guard profile.kind == .claude,
              let oauth = profiles.claudeOAuth(profile, keychain: keychain),
              let refresh = oauth["refreshToken"] as? String, !refresh.isEmpty else { return false }
        if let refreshMs = QuotaJSON.number(oauth["refreshTokenExpiresAt"]) {
            return Date(timeIntervalSince1970: refreshMs / 1000) > now
        }
        return true
    }

    public static func shouldAttemptAutoRenew(error: CLIQuotaError) -> Bool {
        if case .signInExpired = error { return true }
        if case .unavailable(let message) = error { return message.contains("HTTP 401") }
        return false
    }

    /// Claude Code renews the access token only while it runs, so a profile nobody used for hours
    /// has an expired token. Running built-in `/usage` (no tools, MCP or user settings) makes the
    /// CLI renew its OAuth token under its own lock without calling a model or starting a 5h window.
    /// Serialized across profiles; successful runs are throttled per profile unless `force` is true.
    /// Failed runs never lock out retries.
    public static func renewLoginResult(profile: CLIProfile, claudeBinary: String, stateDir: String, now: Date = Date(),
                                        force: Bool = false,
                                        environment: [String: String] = ProcessInfo.processInfo.environment,
                                        run: Run = ClaudeCodeQuota.defaultRun) -> Result<Void, CLIQuotaError> {
        guard profile.kind == .claude else { return .failure(.unavailable("not a Claude Code profile")) }
        return renewLock.withLock {
            let marker = stateDir + "/" + SHA256.hex(Data(profile.path.utf8)).prefix(16)
            if !force, let last = FS.mtime(URL(fileURLWithPath: marker)) {
                let elapsed = now.timeIntervalSince(last)
                if elapsed >= 0, elapsed < renewInterval {
                    return .failure(.unavailable("renewed recently"))
                }
            }

            var env = environment
            CLIBrowserCapture.cleanClaudeAmbientEnv(&env)
            env.removeValue(forKey: "CLAUDE_CONFIG_DIR")
            env.removeValue(forKey: "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC")
            if let dir = profile.envValue { env["CLAUDE_CONFIG_DIR"] = dir }
            env["SWITCHER_BYPASS"] = "1"
            env["CLAUDE_CODE_DISABLE_AUTO_MEMORY"] = "1"
            env["DISABLE_TELEMETRY"] = "1"
            env["DISABLE_ERROR_REPORTING"] = "1"
            env["DISABLE_AUTOUPDATER"] = "1"
            do {
                try run(claudeBinary, renewArguments, NSTemporaryDirectory(), env, renewTimeout)
                try? FS.makePrivateDir(URL(fileURLWithPath: stateDir, isDirectory: true))
                try? FS.atomicWrite(Data(), to: URL(fileURLWithPath: marker))
                try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: marker)
                return .success(())
            } catch let error as CLIQuotaError {
                return .failure(error)
            } catch {
                return .failure(.unavailable(error.localizedDescription))
            }
        }
    }

    /// Returns true when the run finished, so the caller reads the quota once more.
    public static func renewLogin(profile: CLIProfile, claudeBinary: String, stateDir: String, now: Date = Date(),
                                  force: Bool = false,
                                  environment: [String: String] = ProcessInfo.processInfo.environment,
                                  run: Run = ClaudeCodeQuota.defaultRun) -> Bool {
        if case .success = renewLoginResult(profile: profile, claudeBinary: claudeBinary, stateDir: stateDir,
                                            now: now, force: force, environment: environment, run: run) {
            return true
        }
        return false
    }

    static let renewArguments = ["-p", "/usage", "--output-format", "json", "--no-session-persistence",
                                 "--setting-sources", "", "--strict-mcp-config", "--tools", ""]

    static func sanitizeRenewError(_ raw: String) -> String {
        let redacted = raw.replacingOccurrences(of: #"sk-ant-[A-Za-z0-9_-]+"#, with: "[redacted]", options: .regularExpression)
        let collapsed = redacted.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        if collapsed.count <= 200 { return collapsed }
        return String(collapsed.prefix(200)) + "…"
    }

    static func parseRenewError(in data: Data) -> String? {
        func extract(_ obj: [String: Any]) -> String? {
            guard (obj["is_error"] as? Bool) == true else { return nil }
            return CLIProfiles.nonEmpty(obj["result"] as? String) ?? "claude /usage reported an error"
        }
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return extract(obj)
        }
        if let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            for obj in arr.reversed() {
                if let msg = extract(obj) { return msg }
            }
        }
        let text = String(decoding: data, as: UTF8.self)
        for line in text.split(whereSeparator: \.isNewline).reversed() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("{"), let d = trimmed.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
               let msg = extract(obj) {
                return msg
            }
        }
        return nil
    }

    static func lastNonEmptyLine(in text: String) -> String {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .last { !$0.isEmpty } ?? ""
    }

    public static let defaultRun: Run = { file, args, cwd, env, timeout in
        let p = Process()
        p.executableURL = URL(fileURLWithPath: file)
        p.arguments = args
        p.currentDirectoryURL = URL(fileURLWithPath: cwd, isDirectory: true)
        p.environment = env
        let out = Pipe()
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = out
        p.standardError = out
        let readHandle = out.fileHandleForReading
        let readFD = readHandle.fileDescriptor
        _ = fcntl(readFD, F_SETFL, fcntl(readFD, F_GETFL) | O_NONBLOCK)
        let lock = NSLock()
        var buffer = Data()
        var closed = false
        @discardableResult
        func drain() -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !closed else { return true }
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(readFD, &chunk, chunk.count)
                if n > 0 {
                    buffer.append(contentsOf: chunk[0..<n])
                    if buffer.count > 65536 { buffer = Data(buffer.suffix(32768)) }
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
        readHandle.readabilityHandler = { h in
            if drain() { h.readabilityHandler = nil }
        }
        defer {
            readHandle.readabilityHandler = nil
            lock.withLock { closed = true }
            withExtendedLifetime(out) {}
        }
        try p.run()
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning, Date() < deadline {
            _ = drain()
            usleep(50_000)
        }
        if p.isRunning {
            // SIGTERM first; a Claude that ignores it must not outlive the timeout and keep
            // requesting or writing credentials, so SIGKILL after a short grace and wait for it.
            p.terminateAndWait(grace: 2)
            readHandle.readabilityHandler = nil
            _ = drain()
            throw CLIQuotaError.unavailable("claude did not finish within \(Int(timeout)) s")
        }
        p.waitUntilExit()
        readHandle.readabilityHandler = nil
        _ = drain()
        let rawData = lock.withLock {
            closed = true
            return buffer
        }
        if let jsonErr = parseRenewError(in: rawData) {
            throw CLIQuotaError.unavailable(sanitizeRenewError(jsonErr))
        }
        guard p.terminationStatus == 0 else {
            let tail = lastNonEmptyLine(in: String(decoding: rawData, as: UTF8.self))
            let msg = tail.isEmpty ? "claude exited with \(p.terminationStatus)" : "claude exited with \(p.terminationStatus): \(sanitizeRenewError(tail))"
            throw CLIQuotaError.unavailable(msg)
        }
    }
}

// MARK: - Codex

/// A running `codex app-server` (or a stand-in): lines in, lines out, always killable.
public final class CodexServer: @unchecked Sendable {
    private let process = Process()
    private let stdin = Pipe()
    private let stdout = Pipe()
    private let continuation: AsyncStream<String>.Continuation
    public let lines: AsyncStream<String>
    private let lock = NSLock()
    private var buffer = Data()
    private var killed = false

    public var isRunning: Bool { process.isRunning }
    public var processIdentifier: Int32 { process.processIdentifier }

    public init(executable: String, arguments: [String], environment: [String: String]) throws {
        (lines, continuation) = AsyncStream<String>.makeStream()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        stdout.fileHandleForReading.readabilityHandler = { [weak self] h in
            guard let self else { h.readabilityHandler = nil; return }
            let chunk = h.availableData
            if chunk.isEmpty { h.readabilityHandler = nil }
            self.received(chunk)
        }
        do {
            try process.run()
        } catch {
            stdout.fileHandleForReading.readabilityHandler = nil
            continuation.finish()
            throw error
        }
    }

    private func received(_ chunk: Data) {
        lock.lock()
        if chunk.isEmpty {
            let rest = buffer
            buffer = Data()
            lock.unlock()
            if !rest.isEmpty { continuation.yield(String(decoding: rest, as: UTF8.self)) }
            continuation.finish()
            return
        }
        buffer.append(chunk)
        var out: [String] = []
        while let nl = buffer.firstIndex(of: 0x0A) {
            out.append(String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self))
            buffer = Data(buffer[buffer.index(after: nl)...])
        }
        lock.unlock()
        out.forEach { continuation.yield($0) }
    }

    public func send(_ line: String) throws {
        try stdin.fileHandleForWriting.write(contentsOf: Data((line + "\n").utf8))
    }

    /// Stops the process (SIGTERM, then SIGKILL after a second) and ends `lines`. Safe to repeat.
    public func kill() {
        lock.lock()
        let first = !killed
        killed = true
        lock.unlock()
        guard first else { return }
        stdout.fileHandleForReading.readabilityHandler = nil
        try? stdin.fileHandleForWriting.close()
        if process.isRunning {
            process.terminateAndWait(grace: 1)
        }
        continuation.finish()
    }

    deinit { kill() }
}

public enum CodexQuota {
    public static let resetCreditsURL = URL(string: "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits")!
    public static let defaultTimeout: TimeInterval = 25

    public typealias Spawn = (_ executable: String, _ arguments: [String], _ environment: [String: String]) throws -> CodexServer

    public static let defaultSpawn: Spawn = { exe, args, env in try CodexServer(executable: exe, arguments: args, environment: env) }

    public static func read(profile: CLIProfile, codexBinary: String, profiles: CLIProfiles? = nil, keychain: CLIKeychain? = nil,
                            http: HTTPGetter? = nil,
                            now: Date = Date(),
                            environment: [String: String] = ProcessInfo.processInfo.environment,
                            timeout: TimeInterval = CodexQuota.defaultTimeout,
                            spawn: Spawn = CodexQuota.defaultSpawn) async throws -> CLIQuota {
        guard profile.kind == .codex else { throw CLIQuotaError.unavailable("not a Codex profile") }
        guard let accountID = accountID(profile, profiles: profiles, keychain: keychain) else { throw CLIQuotaError.signedOut }

        let initialToken = http != nil ? accessToken(profile, profiles: profiles, keychain: keychain) : nil
        async let initialReset: (status: Int?, passes: [CLIResetPass]?)? = {
            guard let http, let initialToken else { return nil }
            return await fetchResetPasses(token: initialToken, accountID: accountID, http: http, now: now)
        }()

        var env = environment
        env.removeValue(forKey: "OPENAI_API_KEY")
        if let home = profile.envValue { env["CODEX_HOME"] = home } else { env.removeValue(forKey: "CODEX_HOME") }
        let server: CodexServer
        do { server = try spawn(codexBinary, ["app-server"], env) } catch {
            _ = await initialReset
            throw CLIQuotaError.unavailable("Unable to launch codex app-server.")
        }
        defer { server.kill() }

        let timedOut = Flag()
        let timer = DispatchWorkItem { timedOut.set(); server.kill() }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        defer { timer.cancel() }

        var iterator = server.lines.makeAsyncIterator()
        var next = 0
        func call(_ method: String, _ params: [String: Any]) async throws -> [String: Any] {
            next += 1
            let id = next
            do { try server.send(json(["id": id, "method": method, "params": params])) }
            catch { throw CLIQuotaError.unavailable(timedOut.value ? timeoutMessage(timeout) : "Codex app-server input closed.") }
            while let line = await iterator.next() {
                guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                      let got = QuotaJSON.number(obj["id"]), Int(exactly: got) == id else { continue }
                if let err = obj["error"] as? [String: Any] {
                    let code = QuotaJSON.number(err["code"]).flatMap { Int(exactly: $0) }.map(String.init) ?? "unknown"
                    throw CLIQuotaError.unavailable("Codex RPC failed (code \(code)).")
                }
                return obj["result"] as? [String: Any] ?? [:]
            }
            throw CLIQuotaError.unavailable(timedOut.value ? timeoutMessage(timeout) : "Codex app-server exited before returning quota.")
        }

        _ = try await call("initialize", ["clientInfo": ["name": "switcher", "title": "Switcher", "version": "1"]])
        try? server.send(json(["method": "initialized", "params": [String: Any]()]))
        let account = try await call("account/read", ["refreshToken": false])["account"] as? [String: Any]
        guard account?["type"] as? String == "chatgpt" else {
            throw CLIQuotaError.unavailable("This Codex profile is not signed in with a ChatGPT subscription.")
        }
        let result = try await call("account/rateLimits/read", [:])
        guard self.accountID(profile, profiles: profiles, keychain: keychain) == accountID else {
            throw CLIQuotaError.unavailable("Account changed during quota read; rerun.")
        }

        let initialOutcome = await initialReset
        var resetPasses = initialOutcome?.passes
        if let http, resetPasses == nil,
           initialToken == nil || initialOutcome?.status == 401 || initialOutcome?.status == 403,
           let latestToken = accessToken(profile, profiles: profiles, keychain: keychain),
           latestToken != initialToken,
           self.accountID(profile, profiles: profiles, keychain: keychain) == accountID
        {
            resetPasses = await fetchResetPasses(token: latestToken, accountID: accountID, http: http, now: now).passes
        }

        guard self.accountID(profile, profiles: profiles, keychain: keychain) == accountID else {
            throw CLIQuotaError.unavailable("Account changed during quota read; rerun.")
        }
        return CLIQuota(windows: try windows(result), source: "codex app-server", observedAt: now,
                        plan: CLIProfiles.nonEmpty(account?["planType"]), resetPasses: resetPasses)
    }

    static func timeoutMessage(_ t: TimeInterval) -> String { "Quota read timed out after \(Int(t)) seconds." }

    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var v = false
        func set() { lock.lock(); v = true; lock.unlock() }
        var value: Bool { lock.lock(); defer { lock.unlock() }; return v }
    }

    static func json(_ obj: [String: Any]) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8), as: UTF8.self)
    }

    static func rawAuth(_ profile: CLIProfile, profiles: CLIProfiles? = nil, keychain: CLIKeychain? = nil) -> [String: Any]? {
        if let profiles {
            return profiles.codexAuth(profile, keychain: keychain)
        }
        guard let d = FileManager.default.contents(atPath: profile.path + "/auth.json") else { return nil }
        return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
    }

    static func accessToken(_ profile: CLIProfile, profiles: CLIProfiles? = nil, keychain: CLIKeychain? = nil) -> String? {
        guard let auth = rawAuth(profile, profiles: profiles, keychain: keychain),
              let tokens = auth["tokens"] as? [String: Any] else { return nil }
        return CLIProfiles.nonEmpty(tokens["access_token"])
    }

    /// `tokens.account_id` (or `id_token`'s `chatgpt_account_id`) of a signed-in profile's auth credentials.
    static func accountID(_ profile: CLIProfile, profiles: CLIProfiles? = nil, keychain: CLIKeychain? = nil) -> String? {
        guard let auth = rawAuth(profile, profiles: profiles, keychain: keychain),
              let tokens = auth["tokens"] as? [String: Any],
              CLIProfiles.nonEmpty(tokens["refresh_token"]) != nil else { return nil }
        if let id = CLIProfiles.nonEmpty(tokens["account_id"]) { return id }
        let claims = CLIProfiles.nonEmpty(tokens["id_token"]).flatMap(CLIProfiles.jwtClaims) ?? [:]
        let openai = claims["https://api.openai.com/auth"] as? [String: Any] ?? [:]
        return CLIProfiles.nonEmpty(openai["chatgpt_account_id"])
    }

    /// Best-effort read of saved ChatGPT limit-reset credits (`wham/rate-limit-reset-credits`).
    static func fetchResetPasses(token: String, accountID: String, http: HTTPGetter, now: Date) async -> (status: Int?, passes: [CLIResetPass]?) {
        let headers = [
            "Authorization": "Bearer \(token)",
            "User-Agent": "codex-cli",
            "Accept": "application/json",
            "OpenAI-Beta": "codex-1",
            "ChatGPT-Account-Id": accountID,
        ]
        guard let (status, data) = try? await http.get(resetCreditsURL, headers: headers) else { return (nil, nil) }
        guard (200..<300).contains(status) else { return (status, nil) }
        return (status, parseResetPasses(data, now: now))
    }

    /// Counts entries with `status == "available"` that have not expired yet.
    static func parseResetPasses(_ data: Data, now: Date) -> [CLIResetPass]? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let credits = obj["credits"] as? [[String: Any]] else { return nil }
        var count = 0
        var expiries: [Date] = []
        for entry in credits {
            guard CLIProfiles.nonEmpty(entry["status"])?.lowercased() == "available" else { continue }
            if let rawExpiry = entry["expires_at"], !(rawExpiry is NSNull),
               let s = CLIProfiles.nonEmpty(rawExpiry),
               let d = ISO8601DateFormatter.lenient(s)
            {
                guard d > now else { continue }
                expiries.append(d)
            }
            count += 1
        }
        guard count > 0 else { return [] }
        return [CLIResetPass(kind: .credit, count: count, expiresAt: expiries.min())]
    }

    /// `rateLimitsByLimitId` (every bucket) or the single `rateLimits`; primary and secondary windows.
    static func windows(_ result: [String: Any]) throws -> [CLIQuotaWindow] {
        var buckets: [(id: String, bucket: [String: Any])] = []
        if let by = result["rateLimitsByLimitId"] as? [String: Any] {
            for key in by.keys.sorted(by: { ($0 == "codex" ? "" : $0) < ($1 == "codex" ? "" : $1) }) {
                if let b = by[key] as? [String: Any] { buckets.append((CLIProfiles.nonEmpty(key) ?? "codex", b)) }
            }
        } else if let b = result["rateLimits"] as? [String: Any] {
            buckets.append((CLIProfiles.nonEmpty(b["limitId"]) ?? "codex", b))
        }
        var out: [CLIQuotaWindow] = []
        for (id, bucket) in buckets {
            let prefix = id == "codex" ? "" : (CLIProfiles.nonEmpty(bucket["limitName"]) ?? id) + " "
            for slot in ["primary", "secondary"] {
                guard let w = bucket[slot] as? [String: Any] else { continue }
                guard let used = QuotaJSON.percent(w["usedPercent"]),
                      let rawMinutes = QuotaJSON.number(w["windowDurationMins"]),
                      rawMinutes >= 1, rawMinutes <= 10_000_000 else {
                    throw CLIQuotaError.unavailable("Unsupported quota window schema.")
                }
                let minutes = Int(rawMinutes.rounded())
                // Unused 0 % windows carry a rolling placeholder `resetsAt` upstream; hide it until used.
                let reset = used > 0 ? QuotaJSON.number(w["resetsAt"]).map { Date(timeIntervalSince1970: $0) } : nil
                out.append(CLIQuotaWindow(label: prefix + windowLabel(minutes: minutes), usedPercent: used, resetsAt: reset))
            }
        }
        guard !out.isEmpty else { throw CLIQuotaError.unavailable("No percentage quota windows returned.") }
        return out
    }

    static func windowLabel(minutes: Int) -> String {
        switch minutes {
        case 300: "5h"
        case 10080: "week"
        case 43200: "30d"
        default: "\(minutes)m"
        }
    }
}

// MARK: - Antigravity CLI

public enum AgyCLIQuota {
    private static let lock = NSLock()
    private static var renewedTokens: [String: (fingerprint: String, token: String, expires: Date)] = [:]
    private static var projects: [String: (fingerprint: String, project: String)] = [:]

    struct IdentityStamp: Equatable {
        var accountKey: String?
        var tokenPrefix: String
    }

    public static func read(profile: CLIProfile, profiles: CLIProfiles, keychain: CLIKeychain,
                            send: AntigravityUsage.Send? = nil, now: Date = Date()) async throws -> CLIQuota {
        guard profile.kind == .agy else { throw CLIQuotaError.unavailable("not an Antigravity CLI profile") }
        guard let record = profiles.agyTokenRecord(profile, keychain: keychain),
              CLIProfiles.isUsableAgyCredential(record.credential, now: now) else {
            throw CLIQuotaError.signedOut
        }
        let before = identityStamp(profile: profile, profiles: profiles, record: record, keychain: keychain)
        let transport = send ?? AntigravityUsage.defaultSend

        var access = try await accessToken(profile: profile, credential: record.credential,
                                           fingerprint: before.tokenPrefix, now: now, forceRenew: false, send: transport)
        let fetched: (plan: String?, buckets: [QuotaBucket])
        do {
            fetched = try await queryCloudCode(profile: profile, fingerprint: before.tokenPrefix, token: access, send: transport)
        } catch is AntigravityUsage.Refused {
            access = try await accessToken(profile: profile, credential: record.credential,
                                           fingerprint: before.tokenPrefix, now: now, forceRenew: true, send: transport)
            do {
                fetched = try await queryCloudCode(profile: profile, fingerprint: before.tokenPrefix, token: access, send: transport)
            } catch is AntigravityUsage.Refused {
                throw CLIQuotaError.unavailable(L10n.t("Google no longer accepts this sign-in. Sign in again.", "Google 已不接受这个登录，请重新登录。"))
            }
        }

        guard let currentRecord = profiles.agyTokenRecord(profile, keychain: keychain),
              identityStamp(profile: profile, profiles: profiles, record: currentRecord, keychain: keychain) == before else {
            throw CLIQuotaError.unavailable("the account changed during the read; try again")
        }

        let windows = fetched.buckets.map { b in
            CLIQuotaWindow(label: windowLabel(b.pool), usedPercent: Double(b.used), resetsAt: b.resetsAt)
        }
        guard !windows.isEmpty else {
            throw CLIQuotaError.unavailable("Antigravity quota returned no usable windows.")
        }
        let plan = fetched.plan ?? profiles.identity(profile, keychain: keychain)?.plan
        return CLIQuota(windows: windows, source: "google cloud code", observedAt: now, plan: plan)
    }

    static func windowLabel(_ pool: QuotaBucket.Pool) -> String {
        switch pool {
        case .gemini5h: "5h"
        case .geminiWeekly: "week"
        case .claude5h: "Claude 5h"
        case .claudeWeekly: "Claude week"
        case .argonWeekly: "Argon week"
        }
    }

    static func bucketPool(_ label: String) -> QuotaBucket.Pool? {
        switch label {
        case "5h": .gemini5h
        case "week": .geminiWeekly
        case "Claude 5h": .claude5h
        case "Claude week": .claudeWeekly
        case "Argon week": .argonWeekly
        default: nil
        }
    }

    static func identityStamp(profile: CLIProfile, profiles: CLIProfiles, record: CLIProfiles.AgyTokenRecord, keychain: CLIKeychain) -> IdentityStamp {
        let secret = record.credential.refreshToken ?? record.credential.accessToken ?? ""
        return IdentityStamp(accountKey: profiles.identity(profile, keychain: keychain)?.accountKey,
                             tokenPrefix: String(SHA256.hex(Data(secret.utf8)).prefix(16)))
    }

    private static func accessToken(profile: CLIProfile, credential: AntigravityUsage.Credential,
                                    fingerprint: String, now: Date, forceRenew: Bool,
                                    send: AntigravityUsage.Send) async throws -> String {
        if !forceRenew {
            let cached = lock.withLock { renewedTokens[profile.path] }
            if let cached, cached.fingerprint == fingerprint, cached.expires > now.addingTimeInterval(60) {
                return cached.token
            }
            if let access = credential.accessToken {
                if let expiry = credential.expiry {
                    if expiry > now.addingTimeInterval(60) { return access }
                } else {
                    return access
                }
            }
        }
        guard let refresh = credential.refreshToken else {
            throw CLIQuotaError.unavailable(L10n.t("Google no longer accepts this sign-in. Sign in again.", "Google 已不接受这个登录，请重新登录。"))
        }
        var req = URLRequest(url: AntigravityUsage.tokenURL, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let form = [
            "client_id": AntigravityUsage.clientID,
            "client_secret": AntigravityUsage.clientSecret,
            "refresh_token": refresh,
            "grant_type": "refresh_token",
        ]
        req.httpBody = Data(form.map { "\($0.key)=\(AntigravityUsage.formEncode($0.value))" }.joined(separator: "&").utf8)
        let data: Data, response: HTTPURLResponse
        do {
            (data, response) = try await send(req)
        } catch {
            throw CLIQuotaError.unavailable("Antigravity token request failed or timed out.")
        }
        if response.statusCode == 429 {
            throw CLIQuotaError.unavailable("Antigravity quota HTTP 429; do not poll or retry now.")
        }
        if response.statusCode == 400 || response.statusCode == 401 {
            throw CLIQuotaError.unavailable(L10n.t("Google no longer accepts this sign-in. Sign in again.", "Google 已不接受这个登录，请重新登录。"))
        }
        guard (200..<300).contains(response.statusCode),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let token = CLIProfiles.nonEmpty(obj["access_token"]) else {
            throw CLIQuotaError.unavailable("Antigravity token HTTP \(response.statusCode).")
        }
        let expires = now.addingTimeInterval(QuotaJSON.number(obj["expires_in"]) ?? 3600)
        lock.withLock { renewedTokens[profile.path] = (fingerprint, token, expires) }
        return token
    }

    private static func queryCloudCode(profile: CLIProfile, fingerprint: String, token: String,
                                       send: AntigravityUsage.Send) async throws -> (plan: String?, buckets: [QuotaBucket]) {
        var plan: String?
        var project: String? = lock.withLock {
            guard let cached = projects[profile.path], cached.fingerprint == fingerprint else { return nil }
            return cached.project
        }
        let assistBody = Data(#"{"metadata":{"ideType":"ANTIGRAVITY","platform":"PLATFORM_UNSPECIFIED","pluginType":"GEMINI"}}"#.utf8)
        if let data = try await post(AntigravityUsage.loadCodeAssistPath, token: token, body: assistBody, send: send) {
            if let reason = AntigravityUsage.parseIneligibleReason(data) {
                throw CLIQuotaError.unavailable(reason)
            }
            plan = AntigravityUsage.parsePlan(data)
            if let p = AntigravityUsage.parseProject(data) {
                project = p
                lock.withLock { projects[profile.path] = (fingerprint, p) }
            }
        }
        let payload = try JSONSerialization.data(withJSONObject: project.map { ["project": $0] } ?? [:])
        guard let quotaData = try await post(AntigravityUsage.quotaPath, token: token, body: payload, wantComplete: true, send: send) else {
            throw CLIQuotaError.unavailable(L10n.t("Antigravity's quota is unavailable right now.", "暂时读不到 Antigravity 额度。"))
        }
        return (plan, AntigravityUsage.parseBuckets(quotaData))
    }

    private static func post(_ path: String, token: String, body: Data, wantComplete: Bool = false,
                             send: AntigravityUsage.Send) async throws -> Data? {
        var good: Data?
        var lastError: (status: Int, message: String?)?
        for base in AntigravityUsage.bases {
            var req = URLRequest(url: URL(string: base + path)!, timeoutInterval: 15)
            req.httpMethod = "POST"
            req.httpBody = body
            for (k, v) in [
                "Accept": "application/json",
                "Content-Type": "application/json",
                "Authorization": "Bearer \(token)",
                "User-Agent": AntigravityUsage.userAgent,
            ] {
                req.setValue(v, forHTTPHeaderField: k)
            }
            guard let (data, response) = try? await send(req) else { continue }
            if response.statusCode == 401 { throw AntigravityUsage.Refused() }
            if response.statusCode == 429 {
                throw CLIQuotaError.unavailable("Antigravity quota HTTP 429; do not poll or retry now.")
            }
            guard (200..<300).contains(response.statusCode) else {
                lastError = (response.statusCode, AntigravityUsage.parseErrorMessage(data))
                continue
            }
            if good == nil { good = data }
            if !wantComplete || AntigravityUsage.parseBuckets(data).filter({ $0.pool != .argonWeekly }).count == 4 {
                return data
            }
        }
        if good == nil, wantComplete, let err = lastError {
            if let msg = err.message, !msg.isEmpty {
                throw CLIQuotaError.unavailable("Antigravity quota HTTP \(err.status): \(msg)")
            }
            throw CLIQuotaError.unavailable("Antigravity quota HTTP \(err.status).")
        }
        return good
    }
}

// MARK: - Cache

/// The last good quota per profile id, in `<CLIEnv.config>/quota-cache.json` (0600). A quota holds
/// percentages, reset times, a plan name and a source label: no tokens, no emails. Each disk entry
/// requires a non-empty `accountKey` (the opaque account id, never a token or a hash of one): when
/// a profile is signed in as someone else, or has no stable `accountKey`, disk entries are never
/// reused across logins (unattributed readings live only in memory, bound to `credentialFingerprint`).
public struct CLIQuotaCache {
    struct Entry: Codable, Sendable {
        var quota: CLIQuota
        var accountKey: String?
    }

    struct File: Codable {
        var version = 2
        var profiles: [String: Entry] = [:]
    }

    /// One in-memory read of `quota-cache.json`, avoiding repeated disk I/O across profiles.
    public struct Snapshot: Sendable {
        let entries: [String: Entry]

        public func quota(for profile: CLIProfile, accountKey: String?) -> CLIQuota? {
            guard let accountKey, !accountKey.isEmpty, let e = entries[profile.id], e.accountKey == accountKey else { return nil }
            return e.quota
        }
    }

    private static let memoryLock = NSLock()
    private static nonisolated(unsafe) var ephemeral: [String: (fingerprint: String, quota: CLIQuota)] = [:]

    public let url: URL

    public init(env: CLIEnv) { url = URL(fileURLWithPath: env.config + "/quota-cache.json") }

    private func memoryKey(for profile: CLIProfile) -> String { "\(url.path)\n\(profile.id)" }

    public func snapshot() -> Snapshot { Snapshot(entries: readFile().profiles) }

    public func load() -> [String: CLIQuota] {
        readFile().profiles.compactMapValues { entry in
            guard let k = entry.accountKey, !k.isEmpty else { return nil }
            return entry.quota
        }
    }

    /// The cached quota, only when it was read for `accountKey` (or, when `accountKey` is nil,
    /// in-memory for the exact `credentialFingerprint` of this session).
    public func quota(for profile: CLIProfile, accountKey: String?, credentialFingerprint: String? = nil) -> CLIQuota? {
        if let accountKey, !accountKey.isEmpty {
            return snapshot().quota(for: profile, accountKey: accountKey)
        }
        guard let fp = credentialFingerprint, !fp.isEmpty else { return nil }
        let key = memoryKey(for: profile)
        return Self.memoryLock.withLock {
            guard let hit = Self.ephemeral[key], hit.fingerprint == fp else { return nil }
            return hit.quota
        }
    }

    private func merged(_ incoming: CLIQuota, over previous: CLIQuota?) -> CLIQuota {
        guard incoming.resetPasses == nil, let prevPasses = previous?.resetPasses else { return incoming }
        var out = incoming
        out.resetPasses = prevPasses.filter { $0.count > 0 && ($0.expiresAt.map { $0 > incoming.observedAt } ?? true) }
        return out
    }

    /// Read, merge and write under one lock (the app reads Claude, Codex and Agy at the same time,
    /// and the CLI may run too), so one writer never drops another's entry. Readings without a
    /// stable `accountKey` stay in memory only (bound to `credentialFingerprint`) and clear any
    /// older disk entry for `profile`.
    public func store(_ quota: CLIQuota, for profile: CLIProfile, accountKey: String?, credentialFingerprint: String? = nil) throws {
        let memKey = memoryKey(for: profile)
        guard let accountKey, !accountKey.isEmpty else {
            Self.memoryLock.withLock {
                if let fp = credentialFingerprint, !fp.isEmpty {
                    let prev = Self.ephemeral[memKey]
                    let next = merged(quota, over: prev?.fingerprint == fp ? prev?.quota : nil)
                    Self.ephemeral[memKey] = (fp, next)
                } else {
                    Self.ephemeral.removeValue(forKey: memKey)
                }
            }
            if FileManager.default.fileExists(atPath: url.path) {
                try removeDiskEntry(for: profile)
            }
            return
        }
        Self.memoryLock.withLock { _ = Self.ephemeral.removeValue(forKey: memKey) }
        try FS.makePrivateDir(url.deletingLastPathComponent())
        let lock = try FileLock(url.appendingPathExtension("lock"), timeout: 10)
        defer { withExtendedLifetime(lock) {} }
        var file = readFile()
        let prev = file.profiles[profile.id]
        let next = merged(quota, over: prev?.accountKey == accountKey ? prev?.quota : nil)
        file.profiles[profile.id] = Entry(quota: next, accountKey: accountKey)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        try FS.atomicWrite(try enc.encode(file), to: url)
    }

    public func remove(for profile: CLIProfile) {
        let memKey = memoryKey(for: profile)
        Self.memoryLock.withLock { _ = Self.ephemeral.removeValue(forKey: memKey) }
        if FileManager.default.fileExists(atPath: url.path) {
            try? removeDiskEntry(for: profile)
        }
    }

    /// Backfills signed-in `agy` CLI profiles whose email matches an Antigravity Desktop reading when newer.
    public func syncFromAntigravity(_ quotas: [String: AntigravityQuota], profiles: CLIProfiles, keychain: CLIKeychain) {
        var byEmail: [String: AntigravityQuota] = [:]
        for (rawEmail, q) in quotas {
            let key = rawEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard key.contains("@") else { continue }
            if let existing = byEmail[key], existing.fetchedAt >= q.fetchedAt { continue }
            byEmail[key] = q
        }
        guard !byEmail.isEmpty else { return }
        for p in profiles.list(.agy) {
            guard profiles.signIn(p, keychain: keychain).state == .signedIn,
                  let id = profiles.identity(p, keychain: keychain),
                  let key = id.accountKey?.lowercased(), key.contains("@"), !key.hasPrefix("sub:"),
                  let ag = byEmail[key],
                  let cliQuota = ag.asCLIQuota() else { continue }
            let fp = profiles.credentialFingerprint(p, keychain: keychain)
            let prev = quota(for: p, accountKey: id.accountKey, credentialFingerprint: fp)
            if let prev, prev.observedAt >= cliQuota.observedAt { continue }
            try? store(cliQuota, for: p, accountKey: id.accountKey, credentialFingerprint: fp)
        }
    }

    private func removeDiskEntry(for profile: CLIProfile) throws {
        try FS.makePrivateDir(url.deletingLastPathComponent())
        let lock = try FileLock(url.appendingPathExtension("lock"), timeout: 10)
        defer { withExtendedLifetime(lock) {} }
        var file = readFile()
        guard file.profiles.removeValue(forKey: profile.id) != nil else { return }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        try FS.atomicWrite(try enc.encode(file), to: url)
    }

    func readFile() -> File {
        guard let data = FileManager.default.contents(atPath: url.path) else { return File() }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode(File.self, from: data)) ?? File()
    }
}
