import Foundation
import Testing
@testable import SwitcherCore

final class QuotaFakeHTTP: HTTPGetter, @unchecked Sendable {
    var status = 200
    var body = Data()
    var fail = false
    var calls: [(url: URL, headers: [String: String])] = []
    /// Runs while the request is "in flight" (an account switch mid-read).
    var onGet: (() -> Void)?

    func get(_ url: URL, headers: [String: String]) async throws -> (Int, Data) {
        calls.append((url, headers))
        onGet?()
        if fail { throw URLError(.timedOut) }
        return (status, body)
    }
}

final class QuotaBox {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("switcher-quota-\(UUID().uuidString)", isDirectory: true)
    let env: CLIEnv
    let profiles: CLIProfiles
    let keychain = MemoryCLIKeychain()
    let http = QuotaFakeHTTP()
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let token = "sk-ant-oat01-TOPSECRET"

    init() {
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        env = CLIEnv(home: root.path, fallbackSearchDirs: [])
        profiles = CLIProfiles(env: env)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func claude(_ name: String? = "work") -> CLIProfile {
        guard let name else { return profiles.defaultProfile(.claude) }
        return try! profiles.add(.claude, name: name)
    }

    func codex(_ name: String = "work") -> CLIProfile { try! profiles.add(.codex, name: name) }

    func write(_ path: String, _ text: String) {
        try! FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try! Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }

    func account(_ p: CLIProfile, _ uuid: String) {
        write(p.path + "/.claude.json", #"{"oauthAccount":{"accountUuid":"\#(uuid)","organizationUuid":"o","emailAddress":"x@example.com"}}"#)
    }

    func credentials(_ p: CLIProfile, expiresIn: TimeInterval = 3600, rateLimitTier: String? = nil) {
        let ms = Int((now.timeIntervalSince1970 + expiresIn) * 1000)
        var oauth: [String: Any] = [
            "accessToken": Self.token,
            "refreshToken": "rt-SECRET",
            "expiresAt": ms,
            "subscriptionType": "max",
        ]
        if let rateLimitTier { oauth["rateLimitTier"] = rateLimitTier }
        let data = try! JSONSerialization.data(withJSONObject: ["claudeAiOauth": oauth])
        keychain.items[claudeKeychainService(configDir: p.envValue)] = String(decoding: data, as: UTF8.self)
    }

    func claudeCache(_ p: CLIProfile, accountUUID: String, cachedUUID: String? = nil, age: TimeInterval, five: TimeInterval = 3600, seven: TimeInterval = 86_400) {
        let ms = Int(now.addingTimeInterval(-age).timeIntervalSince1970 * 1000)
        let f = ISO8601DateFormatter()
        let doc: [String: Any] = [
            "oauthAccount": ["accountUuid": accountUUID, "organizationUuid": "o", "emailAddress": "x@example.com"],
            "cachedUsageUtilization": [
                "accountUuid": cachedUUID ?? accountUUID,
                "fetchedAtMs": ms,
                "utilization": [
                    "five_hour": ["utilization": 28, "resets_at": f.string(from: now.addingTimeInterval(five))],
                    "seven_day": ["utilization": 14, "resets_at": f.string(from: now.addingTimeInterval(seven))],
                ],
            ],
        ]
        let data = try! JSONSerialization.data(withJSONObject: doc)
        write(profiles.env.claudeJSON(p), String(decoding: data, as: UTF8.self))
    }

    /// A statusline copy captured `age` seconds ago; windows reset `five`/`seven` seconds from now.
    func statusline(_ p: CLIProfile, age: TimeInterval, five: TimeInterval = 3600, seven: TimeInterval = 86_400) {
        let captured = ISO8601DateFormatter().string(from: now.addingTimeInterval(-age))
        let t = now.timeIntervalSince1970
        write(p.path + "/rate-limits.json", """
        {"capturedAt":"\(captured)","rate_limits":{
         "five_hour":{"used_percentage":42.5,"resets_at":\(Int(t + five))},
         "seven_day":{"used_percentage":10,"resets_at":\(Int(t + seven))}}}
        """)
    }

    func read(_ p: CLIProfile, preferEndpoint: Bool = false) async throws -> CLIQuota {
        try await ClaudeCodeQuota.read(profile: p, profiles: profiles, keychain: keychain, http: http, preferEndpoint: preferEndpoint, now: now)
    }
}

@Suite struct ClaudeQuotaTests {
    static let limitsShape = """
    {"limits":[
      {"kind":"session","percent":30,"resets_at":"2026-11-12T05:00:00Z"},
      {"kind":"weekly_all","percent":55.5,"resets_at":"2026-11-15T00:00:00.000Z"},
      {"kind":"weekly_scoped","percent":80,"resets_at":"2026-11-15T00:00:00Z","scope":{"model":{"id":"opus","display_name":"Opus"}}},
      {"kind":"weekly_scoped","percent":101,"resets_at":null},
      {"kind":"mystery","percent":1}]}
    """
    static let namedShape = """
    {"five_hour":{"utilization":12,"resets_at":"2026-11-12T05:00:00Z"},
     "seven_day":{"utilization":34,"resets_at":null},
     "seven_day_opus":{"utilization":56,"resets_at":"2026-11-15T00:00:00Z"},
     "seven_day_sonnet":{"utilization":-3,"resets_at":"2026-11-15T00:00:00Z"}}
    """

    @Test func freshStatuslineAnswersWithoutARequest() async throws {
        let b = QuotaBox(), p = b.claude()
        b.statusline(p, age: 60)
        b.credentials(p)
        let q = try await b.read(p)
        #expect(q.source == "statusline")
        #expect(q.plan == "max")
        #expect(q.windows.map(\.label) == ["5h", "week"])
        #expect(q.windows[0].usedPercent == 42.5)
        #expect(q.windows[0].resetsAt == b.now.addingTimeInterval(3600).roundedToSecond)
        #expect(q.observedAt == b.now.addingTimeInterval(-60).roundedToSecond)
        #expect(b.http.calls.isEmpty)
    }

    @Test func freshStatuslineNeedsNoCredentials() async throws {
        let b = QuotaBox(), p = b.claude()
        b.statusline(p, age: 10)
        let q = try await b.read(p)
        #expect(q.source == "statusline" && q.plan == nil)
        #expect(b.http.calls.isEmpty)
    }

    @Test func staleStatuslineIsReplacedByTheEndpoint() async throws {
        let b = QuotaBox(), p = b.claude()
        b.statusline(p, age: 600)
        b.credentials(p)
        b.http.body = Data(Self.namedShape.utf8)
        let q = try await b.read(p)
        #expect(q.source == "usage endpoint")
        #expect(b.http.calls.count == 1)
    }

    @Test func windowsPastTheirResetAreDropped() async throws {
        let b = QuotaBox(), p = b.claude()
        b.statusline(p, age: 60, five: -10, seven: 86_400)
        let q = try await b.read(p)
        #expect(q.windows.map(\.label) == ["week"])
        // Every window past its reset: no statusline reading at all.
        b.statusline(p, age: 60, five: -10, seven: -1)
        await #expect(throws: CLIQuotaError.signedOut) { try await b.read(p) }
        #expect(b.http.calls.isEmpty)
    }

    @Test func futureDatedStatuslineIsIgnored() async throws {
        let b = QuotaBox(), p = b.claude()
        b.statusline(p, age: -3600)
        await #expect(throws: CLIQuotaError.signedOut) { try await b.read(p) }
    }

    @Test func endpointLimitsShape() async throws {
        let b = QuotaBox(), p = b.claude()
        b.credentials(p)
        b.http.body = Data(Self.limitsShape.utf8)
        let q = try await b.read(p)
        #expect(q.source == "usage endpoint" && q.observedAt == b.now && q.plan == "max")
        // 101 % and the unknown kind are rejected.
        #expect(q.windows.map(\.label) == ["5h", "week", "week (Opus)"])
        #expect(q.windows.map(\.usedPercent) == [30, 55.5, 80])
        #expect(q.windows[0].resetsAt == ISO8601DateFormatter().date(from: "2026-11-12T05:00:00Z"))
        #expect(q.windows[1].resetsAt == ISO8601DateFormatter.lenient("2026-11-15T00:00:00.000Z"))

        // Finding #20: empty or whitespace model display_name falls back to "week (scoped)", never "week ()".
        b.http.body = Data(#"{"limits":[{"kind":"weekly_scoped","percent":40,"scope":{"model":{"id":"  ","display_name":""}}}]}"#.utf8)
        #expect(try await b.read(p).windows.map(\.label) == ["week (scoped)"])

        // Surface sub-limits are excluded while model-scoped Fable limits (new & named shapes) are kept.
        b.http.body = Data(#"""
        {"limits":[
          {"kind":"session","percent":10,"resets_at":"2026-11-12T05:00:00Z"},
          {"kind":"weekly_scoped","percent":99,"scope":{"surface":"claude_code_review","model":{"display_name":"Sonnet"}}},
          {"kind":"weekly_scoped","percent":25,"scope":{"model":{"id":"fable","display_name":"Fable"}}}
        ]}
        """#.utf8)
        #expect(try await b.read(p).windows.map(\.label) == ["5h", "week (Fable)"])
    }

    @Test func claudeCacheAndMaxRateLimitTiers() async throws {
        let b = QuotaBox(), p = b.claude()
        b.credentials(p, rateLimitTier: "default_claude_max_5x")
        b.claudeCache(p, accountUUID: "acct-A", age: 60)
        let fresh = try await b.read(p)
        #expect(fresh.source == "claude cache")
        #expect(fresh.plan == "max 5x")
        #expect(fresh.windows.map(\.label) == ["5h", "week"])
        #expect(fresh.windows[0].usedPercent == 28)
        #expect(b.http.calls.isEmpty)

        // Stale cache falls back only when HTTP fails; mismatched accountUuid is ignored.
        b.credentials(p, rateLimitTier: "default_claude_max_20x")
        b.claudeCache(p, accountUUID: "acct-A", age: 600)
        b.http.fail = true
        let fallback = try await b.read(p)
        #expect(fallback.source == "claude cache")
        #expect(fallback.plan == "ultra")

        b.claudeCache(p, accountUUID: "acct-A", cachedUUID: "acct-OTHER", age: 60)
        await #expect(throws: CLIQuotaError.self) { try await b.read(p) }

        // Expired token is still reported even with fresh .claude.json cache.
        b.credentials(p, expiresIn: -1)
        b.claudeCache(p, accountUUID: "acct-A", age: 10)
        await #expect(throws: CLIQuotaError.signInExpired) { try await b.read(p) }
    }

    @Test func endpointNamedShape() async throws {
        let b = QuotaBox(), p = b.claude()
        b.credentials(p)
        b.http.body = Data(Self.namedShape.utf8)
        let q = try await b.read(p)
        // -3 % is rejected.
        #expect(q.windows.map(\.label) == ["5h", "week", "week (Opus)"])
        #expect(q.windows[1].resetsAt == nil)
    }

    @Test func endpointRequestCarriesTheTokenAndBetaHeader() async throws {
        let b = QuotaBox(), p = b.claude()
        b.credentials(p)
        b.http.body = Data(Self.namedShape.utf8)
        _ = try await b.read(p)
        #expect(b.http.calls.count == 1)
        #expect(b.http.calls[0].url.absoluteString == "https://api.anthropic.com/api/oauth/usage?cedar_ember=1&skip_spend=1")
        #expect(b.http.calls[0].headers["Authorization"] == "Bearer \(QuotaBox.token)")
        #expect(b.http.calls[0].headers["anthropic-beta"] == "oauth-2025-04-20")
        #expect(b.http.calls[0].headers["Content-Type"] == "application/json")
        #expect(b.http.calls[0].headers["User-Agent"] == ClaudeCodeQuota.userAgent)
    }

    @Test func parsesCedarEmberResetPassesAndUnusedResetCache() async throws {
        let b = QuotaBox(), p = b.claude()
        b.credentials(p)
        let f = ISO8601DateFormatter()
        let expLater = f.string(from: b.now.addingTimeInterval(5 * 86_400))
        let expEarlier = f.string(from: b.now.addingTimeInterval(2 * 86_400))
        let expired = f.string(from: b.now.addingTimeInterval(-60))
        b.http.body = Data("""
        {
          "five_hour": {"utilization": 40, "resets_at": null},
          "cedar_ember": {
            "eligible": true,
            "grants": [
              {"id": "g1", "type": "session", "resets_left": 2, "ends_at": "\(expLater)", "paused": false, "usable_now": true},
              {"id": "g2", "clears": ["five_hour"], "resets_left": 0, "usable_now": true, "ends_at": "\(expEarlier)"},
              {"id": "g3", "gives_back_weekly": true, "resets_left": 1, "usable_now": true},
              {"id": "g4", "type": "weekly", "resets_left": 1, "paused": true},
              {"id": "g5", "type": "full", "resets_left": 3, "ends_at": "\(expired)"}
            ]
          }
        }
        """.utf8)
        let q = try await b.read(p)
        #expect(q.resetPasses == [
            CLIResetPass(kind: .session, count: 3, expiresAt: b.now.addingTimeInterval(2 * 86_400).roundedToSecond),
            CLIResetPass(kind: .fable, count: 1, expiresAt: nil),
        ])

        // Eligible false / missing grants -> authoritatively empty ([]), while "unavailable" or absent cedar_ember -> nil.
        b.http.body = Data(#"{"five_hour":{"utilization":10,"resets_at":null},"cedar_ember":{"eligible":false,"ineligible_reason":"no_grant","grants":[{"id":"g1","type":"session","resets_left":2}]}}"#.utf8)
        #expect(try await b.read(p).resetPasses == [])
        b.http.body = Data(#"{"five_hour":{"utilization":10,"resets_at":null},"cedar_ember":{"eligible":false,"ineligible_reason":"unavailable"}}"#.utf8)
        #expect(try await b.read(p).resetPasses == nil)
        b.http.body = Data(#"{"five_hour":{"utilization":10,"resets_at":null}}"#.utf8)
        #expect(try await b.read(p).resetPasses == nil)

        // Passive statusline read picks up unusedLimitResetStatusCache from .claude.json only when UUID & dates match.
        b.statusline(p, age: 60)
        let checkedMs = Int(b.now.addingTimeInterval(-30).timeIntervalSince1970 * 1000)
        let validUntil = b.now.addingTimeInterval(2 * 86_400).roundedToSecond
        let cacheDoc: [String: Any] = [
            "oauthAccount": ["accountUuid": "acct-A", "organizationUuid": "o", "emailAddress": "x@example.com"],
            "unusedLimitResetStatusCache": [
                "accountUuid": "acct-A",
                "holdsUnusedReset": true,
                "checkedAt": checkedMs,
                "validUntil": Int(validUntil.timeIntervalSince1970 * 1000),
            ],
        ]
        b.write(b.profiles.env.claudeJSON(p), String(decoding: try JSONSerialization.data(withJSONObject: cacheDoc), as: UTF8.self))
        let passiveHolds = try await b.read(p)
        #expect(passiveHolds.resetPasses == nil)
        #expect(passiveHolds.unusedResetValidUntil == validUntil)

        let noneDoc: [String: Any] = [
            "oauthAccount": ["accountUuid": "acct-A", "organizationUuid": "o", "emailAddress": "x@example.com"],
            "unusedLimitResetStatusCache": ["accountUuid": "acct-A", "holdsUnusedReset": false, "checkedAt": checkedMs],
        ]
        b.write(b.profiles.env.claudeJSON(p), String(decoding: try JSONSerialization.data(withJSONObject: noneDoc), as: UTF8.self))
        let passiveNone = try await b.read(p)
        #expect(passiveNone.resetPasses == [])
        #expect(passiveNone.unusedResetValidUntil == nil)

        // Mismatched accountUuid -> unknown (neither holds nor authoritatively empty).
        let wrongDoc: [String: Any] = [
            "oauthAccount": ["accountUuid": "acct-B", "organizationUuid": "o", "emailAddress": "x@example.com"],
            "unusedLimitResetStatusCache": ["accountUuid": "acct-A", "holdsUnusedReset": true, "checkedAt": checkedMs, "validUntil": Int(validUntil.timeIntervalSince1970 * 1000)],
        ]
        b.write(b.profiles.env.claudeJSON(p), String(decoding: try JSONSerialization.data(withJSONObject: wrongDoc), as: UTF8.self))
        let passiveWrong = try await b.read(p)
        #expect(passiveWrong.resetPasses == nil && passiveWrong.unusedResetValidUntil == nil)

        // preferEndpoint queries cedar_ember directly even when statusline is fresh, and falls back if HTTP fails.
        b.credentials(p)
        b.statusline(p, age: 30)
        b.http.calls.removeAll()
        b.http.body = Data(#"{"five_hour":{"utilization":20,"resets_at":null},"cedar_ember":{"eligible":true,"grants":[{"id":"g1","type":"session","resets_left":1,"usable_now":true}]}}"#.utf8)
        let skippedEndpoint = try await b.read(p, preferEndpoint: false)
        #expect(skippedEndpoint.source == "statusline")
        #expect(b.http.calls.isEmpty)

        let forcedEndpoint = try await b.read(p, preferEndpoint: true)
        #expect(forcedEndpoint.source == "usage endpoint")
        #expect(forcedEndpoint.resetPasses == [CLIResetPass(kind: .session, count: 1, expiresAt: nil)])
        #expect(b.http.calls.count == 1)

        b.http.fail = true
        let fallbackToFresh = try await b.read(p, preferEndpoint: true)
        #expect(fallbackToFresh.source == "statusline")
    }

    // Review finding 6: a response for an account that changed mid-read is not accepted.
    @Test func anAccountChangeDuringTheReadIsRejected() async throws {
        let b = QuotaBox(), p = b.claude()
        b.credentials(p)
        b.account(p, "A")
        b.http.body = Data(Self.namedShape.utf8)
        b.http.onGet = { b.account(p, "B") }
        await #expect(throws: CLIQuotaError.unavailable("the account changed during the read; try again")) { try await b.read(p) }
    }

    @Test func aTokenChangeDuringTheReadIsRejected() async throws {
        let b = QuotaBox(), p = b.claude()
        b.credentials(p)
        b.account(p, "A")
        b.http.body = Data(Self.namedShape.utf8)
        b.http.onGet = { b.keychain.items[claudeKeychainService(configDir: p.envValue)] = #"{"claudeAiOauth":{"accessToken":"other","expiresAt":9999999999999}}"# }
        await #expect(throws: CLIQuotaError.unavailable("the account changed during the read; try again")) { try await b.read(p) }
        // Unchanged credentials still read.
        b.http.onGet = nil
        b.credentials(p)
        #expect(try await b.read(p).windows.isEmpty == false)
    }

    @Test func tokenFromThePlaintextFileFallbackWorksToo() async throws {
        let b = QuotaBox(), p = b.claude()
        let ms = Int((b.now.timeIntervalSince1970 + 3600) * 1000)
        b.write(p.path + "/.credentials.json", #"{"claudeAiOauth":{"accessToken":"file-token","expiresAt":\#(ms)}}"#)
        b.http.body = Data(Self.namedShape.utf8)
        _ = try await b.read(p)
        #expect(b.http.calls[0].headers["Authorization"] == "Bearer file-token")
    }

    @Test func http429WithoutFallbackThrowsAClearError() async throws {
        let b = QuotaBox(), p = b.claude()
        b.credentials(p)
        b.http.status = 429
        do {
            _ = try await b.read(p)
            Issue.record("expected an error")
        } catch let e as CLIQuotaError {
            #expect(e.errorDescription?.contains("429") == true)
            #expect(e.errorDescription?.contains("do not poll or retry") == true)
        }
        #expect(b.http.calls.count == 1)
    }

    @Test func http429FallsBackToAStatuslineUpTo15MinutesOld() async throws {
        let b = QuotaBox(), p = b.claude()
        b.credentials(p)
        b.http.status = 429
        b.statusline(p, age: 10 * 60)
        let q = try await b.read(p)
        #expect(q.source == "statusline" && q.plan == "max")
        #expect(q.observedAt == b.now.addingTimeInterval(-600).roundedToSecond)
    }

    @Test func tooOldStatuslineDoesNotStandInForCurrentQuota() async throws {
        let b = QuotaBox(), p = b.claude()
        b.credentials(p)
        b.http.status = 429
        b.statusline(p, age: 16 * 60)
        do {
            _ = try await b.read(p)
            Issue.record("expected an error")
        } catch let e as CLIQuotaError {
            #expect(e.errorDescription?.contains("too old") == true)
        }
    }

    @Test func transportFailureAndBadBodyFallBackOrThrow() async throws {
        let b = QuotaBox(), p = b.claude()
        b.credentials(p)
        b.http.fail = true
        await #expect(throws: CLIQuotaError.self) { try await b.read(p) }
        b.http.fail = false
        b.http.body = Data("not json".utf8)
        await #expect(throws: CLIQuotaError.self) { try await b.read(p) }
        b.statusline(p, age: 400)
        #expect(try await b.read(p).source == "statusline")
    }

    @Test func expiredTokenThrowsSignInExpiredWithoutARequest() async throws {
        let b = QuotaBox(), p = b.claude()
        b.credentials(p, expiresIn: -1)
        await #expect(throws: CLIQuotaError.signInExpired) { try await b.read(p) }
        // Even with an older statusline: the sign-in problem is not hidden.
        b.statusline(p, age: 400)
        await #expect(throws: CLIQuotaError.signInExpired) { try await b.read(p) }
        #expect(b.http.calls.isEmpty)
    }

    @Test func noCredentialsIsSignedOut() async throws {
        let b = QuotaBox(), p = b.claude()
        await #expect(throws: CLIQuotaError.signedOut) { try await b.read(p) }
        #expect(b.http.calls.isEmpty)
    }

    @Test func defaultProfileUsesTheUnsuffixedKeychainItem() async throws {
        let b = QuotaBox(), p = b.claude(nil)
        b.credentials(p)
        b.http.body = Data(Self.namedShape.utf8)
        _ = try await b.read(p)
        #expect(b.keychain.items.keys.contains("Claude Code-credentials"))
        #expect(b.http.calls.count == 1)
    }
}

@Suite struct ClaudeRenewTests {
    final class Runs {
        var calls: [(file: String, args: [String], cwd: String, env: [String: String], timeout: TimeInterval)] = []
        var fail = false
        var run: ClaudeCodeQuota.Run {
            { f, a, c, e, t in
                self.calls.append((f, a, c, e, t))
                if self.fail { throw CLIQuotaError.unavailable("boom") }
            }
        }
    }

    static let ambient = [
        "PATH": "/usr/bin",
        "CLAUDE_CODE_OAUTH_TOKEN": "x",
        "CLAUDE_CODE_OAUTH_REFRESH_TOKEN": "rt",
        "CLAUDE_CODE_OAUTH_SCOPES": "user:profile",
        "CLAUDE_SECURESTORAGE_CONFIG_DIR": "/sec",
        "CLAUDECODE": "1",
        "CLAUDE_CODE_ENTRYPOINT": "cli",
        "ANTHROPIC_API_KEY": "y",
        "ANTHROPIC_BASE_URL": "https://proxy.example",
        "CLAUDE_CODE_USE_BEDROCK": "1",
        "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
        "CLAUDE_CONFIG_DIR": "/elsewhere",
        "HOME": "/h",
    ]

    @Test func profileRunsWithItsOwnConfigDirAndACleanEnvironment() {
        let b = QuotaBox(), p = b.claude(), runs = Runs()
        let ok = ClaudeCodeQuota.renewLogin(profile: p, claudeBinary: "/bin/claude", stateDir: b.root.path + "/state", now: b.now,
                                            environment: Self.ambient, run: runs.run)
        #expect(ok)
        #expect(runs.calls.count == 1)
        let c = runs.calls[0]
        #expect(c.file == "/bin/claude")
        #expect(c.args == ["-p", "/usage", "--output-format", "json", "--no-session-persistence", "--setting-sources", "",
                           "--strict-mcp-config", "--tools", ""])
        #expect(c.env["CLAUDE_CONFIG_DIR"] == p.path)
        #expect(c.env["CLAUDE_CODE_OAUTH_TOKEN"] == nil && c.env["CLAUDE_CODE_OAUTH_REFRESH_TOKEN"] == nil)
        #expect(c.env["CLAUDE_CODE_OAUTH_SCOPES"] == nil && c.env["CLAUDE_SECURESTORAGE_CONFIG_DIR"] == nil)
        #expect(c.env["CLAUDECODE"] == nil && c.env["CLAUDE_CODE_ENTRYPOINT"] == nil)
        #expect(c.env["ANTHROPIC_API_KEY"] == nil && c.env["ANTHROPIC_BASE_URL"] == nil && c.env["CLAUDE_CODE_USE_BEDROCK"] == nil)
        #expect(c.env["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] == nil)
        #expect(c.env["SWITCHER_BYPASS"] == "1")
        #expect(c.env["CLAUDE_CODE_DISABLE_AUTO_MEMORY"] == "1")
        #expect(c.env["PATH"] == "/usr/bin" && c.env["HOME"] == "/h")
        #expect(c.cwd == NSTemporaryDirectory())
        #expect(c.timeout == 45)
    }

    @Test func defaultProfileLeavesTheVariableUnset() {
        let b = QuotaBox(), p = b.claude(nil), runs = Runs()
        #expect(ClaudeCodeQuota.renewLogin(profile: p, claudeBinary: "/bin/claude", stateDir: b.root.path + "/state", now: b.now,
                                           environment: Self.ambient, run: runs.run))
        #expect(runs.calls[0].env["CLAUDE_CONFIG_DIR"] == nil)
        #expect(runs.calls[0].env["CLAUDE_CODE_OAUTH_TOKEN"] == nil)
    }

    @Test func throttledPerProfileForTenMinutesUnlessForced() {
        let b = QuotaBox(), p = b.claude("a"), other = b.claude("b"), runs = Runs()
        let state = b.root.path + "/state"
        func renew(_ p: CLIProfile, at: TimeInterval, force: Bool = false) -> Bool {
            ClaudeCodeQuota.renewLogin(profile: p, claudeBinary: "/bin/claude", stateDir: state, now: b.now.addingTimeInterval(at),
                                       force: force, environment: [:], run: runs.run)
        }
        #expect(renew(p, at: 0))
        #expect(!renew(p, at: 9 * 60))
        #expect(renew(other, at: 9 * 60))
        #expect(renew(p, at: 11 * 60))
        #expect(!renew(p, at: 15 * 60))
        #expect(renew(p, at: 15 * 60, force: true))
        #expect(runs.calls.count == 4)
    }

    @Test func failedRunDoesNotLockOutRetries() {
        let b = QuotaBox(), p = b.claude(), runs = Runs()
        runs.fail = true
        let state = b.root.path + "/state"
        #expect(!ClaudeCodeQuota.renewLogin(profile: p, claudeBinary: "/bin/claude", stateDir: state, now: b.now, environment: [:], run: runs.run))
        runs.fail = false
        // Retrying immediately after a failed run succeeds without waiting 10 minutes.
        #expect(ClaudeCodeQuota.renewLogin(profile: p, claudeBinary: "/bin/claude", stateDir: state, now: b.now.addingTimeInterval(1), environment: [:], run: runs.run))
        #expect(runs.calls.count == 2)
        // Backward clock jump (future marker on disk) also does not lock out renewLogin.
        #expect(ClaudeCodeQuota.renewLogin(profile: p, claudeBinary: "/bin/claude", stateDir: state, now: b.now.addingTimeInterval(-3600), environment: [:], run: runs.run))
        #expect(runs.calls.count == 3)
    }

    @Test func canAutoRenewChecksRefreshTokenAndExpiry() {
        let b = QuotaBox(), p = b.claude()
        // Valid refresh token (no expiry field) -> true
        let validNoExp = #"{"claudeAiOauth":{"accessToken":"a","refreshToken":"r","expiresAt":100}}"#
        b.keychain.items[claudeKeychainService(configDir: p.envValue)] = validNoExp
        #expect(ClaudeCodeQuota.canAutoRenew(profile: p, profiles: b.profiles, keychain: b.keychain, now: b.now))

        // Valid refresh token with future refreshTokenExpiresAt -> true
        let futureMs = Int((b.now.timeIntervalSince1970 + 86_400) * 1000)
        b.keychain.items[claudeKeychainService(configDir: p.envValue)] = #"{"claudeAiOauth":{"accessToken":"a","refreshToken":"r","expiresAt":100,"refreshTokenExpiresAt":\#(futureMs)}}"#
        #expect(ClaudeCodeQuota.canAutoRenew(profile: p, profiles: b.profiles, keychain: b.keychain, now: b.now))

        // Expired refreshTokenExpiresAt -> false
        let pastMs = Int((b.now.timeIntervalSince1970 - 60) * 1000)
        b.keychain.items[claudeKeychainService(configDir: p.envValue)] = #"{"claudeAiOauth":{"accessToken":"a","refreshToken":"r","expiresAt":100,"refreshTokenExpiresAt":\#(pastMs)}}"#
        #expect(!ClaudeCodeQuota.canAutoRenew(profile: p, profiles: b.profiles, keychain: b.keychain, now: b.now))

        // Missing refreshToken -> false
        b.keychain.items[claudeKeychainService(configDir: p.envValue)] = #"{"claudeAiOauth":{"accessToken":"a","expiresAt":100}}"#
        #expect(!ClaudeCodeQuota.canAutoRenew(profile: p, profiles: b.profiles, keychain: b.keychain, now: b.now))
    }
}

@Suite struct CodexQuotaTests {
    static let limits = """
    {"rateLimits":{"limitId":"codex","primary":{"usedPercent":25,"windowDurationMins":300,"resetsAt":1800003600},\
    "secondary":{"usedPercent":60.5,"windowDurationMins":10080,"resetsAt":1800090000}}}
    """

    /// A fake `codex app-server`: canned answers to each request, one line each.
    func script(in b: QuotaBox, account: String = #"{"type":"chatgpt","planType":"plus"}"#, limits: String = CodexQuotaTests.limits,
                afterLimits: String = "", hangOnLimits: Bool = false) -> String {
        let path = b.root.path + "/fake-app-server-\(UUID().uuidString).sh"
        b.write(path, """
        #!/bin/sh
        while IFS= read -r line; do
          case "$line" in
            *'"initialize"'*) echo '{"id":1,"result":{"userAgent":"fake"}}' ;;
            *'"account/read"'*) echo '{"id":2,"result":{"account":\(account)}}' ;;
            *'"account/rateLimits/read"'*)
              \(hangOnLimits ? "exec sleep 60" : "")
              \(afterLimits)
              echo '{"id":3,"result":\(limits)}' ;;
          esac
        done
        """)
        return path
    }

    final class Spawns {
        var servers: [CodexServer] = []
        var seen: [(exe: String, args: [String], env: [String: String])] = []
        func spawn(script: String) -> CodexQuota.Spawn {
            { exe, args, env in
                self.seen.append((exe, args, env))
                let s = try CodexServer(executable: "/bin/sh", arguments: [script], environment: env)
                self.servers.append(s)
                return s
            }
        }
    }

    func signIn(_ p: CLIProfile, accountID: String = "acct-1", box: QuotaBox) {
        box.write(p.path + "/auth.json", #"{"auth_mode":"chatgpt","tokens":{"account_id":"\#(accountID)","refresh_token":"rt-SECRET"}}"#)
    }

    @Test func happyPath() async throws {
        let b = QuotaBox(), p = b.codex(), spawns = Spawns()
        signIn(p, box: b)
        let q = try await CodexQuota.read(profile: p, codexBinary: "/opt/codex", now: b.now, environment: ["PATH": "/usr/bin", "CODEX_HOME": "/other"],
                                          timeout: 10, spawn: spawns.spawn(script: script(in: b)))
        #expect(q.source == "codex app-server" && q.plan == "plus" && q.observedAt == b.now)
        #expect(q.windows == [CLIQuotaWindow(label: "5h", usedPercent: 25, resetsAt: Date(timeIntervalSince1970: 1_800_003_600)),
                              CLIQuotaWindow(label: "week", usedPercent: 60.5, resetsAt: Date(timeIntervalSince1970: 1_800_090_000))])
        #expect(spawns.seen[0].exe == "/opt/codex" && spawns.seen[0].args == ["app-server"])
        #expect(spawns.seen[0].env["CODEX_HOME"] == p.path && spawns.seen[0].env["PATH"] == "/usr/bin")
        #expect(!spawns.servers[0].isRunning)
    }

    @Test func defaultProfileLeavesCodexHomeUnset() async throws {
        let b = QuotaBox(), p = b.profiles.defaultProfile(.codex), spawns = Spawns()
        signIn(p, box: b)
        _ = try await CodexQuota.read(profile: p, codexBinary: "codex", now: b.now, environment: ["CODEX_HOME": "/other"],
                                      timeout: 10, spawn: spawns.spawn(script: script(in: b)))
        #expect(spawns.seen[0].env["CODEX_HOME"] == nil)
    }

    @Test func bucketsByLimitIdAndOddWindowLengths() async throws {
        let b = QuotaBox(), p = b.codex(), spawns = Spawns()
        signIn(p, box: b)
        let limits = """
        {"rateLimitsByLimitId":{"codex":{"primary":{"usedPercent":1,"windowDurationMins":300,"resetsAt":1800003600}},\
        "spark":{"limitName":"Spark","primary":{"usedPercent":2,"windowDurationMins":45,"resetsAt":1800003600}}}}
        """
        let q = try await CodexQuota.read(profile: p, codexBinary: "codex", now: b.now, timeout: 10,
                                          spawn: spawns.spawn(script: script(in: b, limits: limits)))
        #expect(q.windows.map(\.label) == ["5h", "Spark 45m"])

        let blankLimit = #"{"rateLimits":{"limitId":"  ","limitName":"  ","primary":{"usedPercent":3,"windowDurationMins":60,"resetsAt":1800003600}}}"#
        let q2 = try await CodexQuota.read(profile: p, codexBinary: "codex", now: b.now, timeout: 10,
                                           spawn: spawns.spawn(script: script(in: b, limits: blankLimit)))
        #expect(q2.windows.map(\.label) == ["60m"])

        let thirtyDay = #"{"rateLimits":{"limitId":"codex","primary":{"usedPercent":15,"windowDurationMins":43200,"resetsAt":1802592000}}}"#
        let q3 = try await CodexQuota.read(profile: p, codexBinary: "codex", now: b.now, timeout: 10,
                                           spawn: spawns.spawn(script: script(in: b, limits: thirtyDay)))
        #expect(q3.windows.map(\.label) == ["30d"])
    }

    @Test func readsKeyringBackedProfile() async throws {
        let b = QuotaBox(), p = b.codex(), spawns = Spawns()
        b.write(p.path + "/config.toml", "cli_auth_credentials_store = \"keyring\"\n")
        let key = "\(codexKeychainService)/\(codexKeychainAccount(path: p.path))"
        b.keychain.items[key] = #"{"auth_mode":"chatgpt","tokens":{"account_id":"acct-kc","refresh_token":"rt-SECRET"}}"#
        let q = try await CodexQuota.read(profile: p, codexBinary: "codex", profiles: b.profiles, keychain: b.keychain,
                                          now: b.now, timeout: 10, spawn: spawns.spawn(script: script(in: b, account: #"{"type":"chatgpt","planType":"free"}"#)))
        #expect(q.plan == "free")
        #expect(q.windows.count == 2)
    }

    @Test func accountIDFromJWTClaimAndOpenAIAPIKeyStripped() async throws {
        let b = QuotaBox(), p = b.codex(), spawns = Spawns()
        let jwt1 = fakeJWT(["https://api.openai.com/auth": ["chatgpt_account_id": "acct-jwt-1"]])
        let jwt2 = fakeJWT(["https://api.openai.com/auth": ["chatgpt_account_id": "acct-jwt-2"]])
        b.write(p.path + "/auth.json", b.profiles.env.home.isEmpty ? "" :
            #"{"auth_mode":"chatgpt","tokens":{"id_token":"\#(jwt1)","refresh_token":"rt-1"}}"#)
        let q = try await CodexQuota.read(
            profile: p, codexBinary: "codex", now: b.now,
            environment: ["PATH": "/usr/bin", "OPENAI_API_KEY": "sk-ambient"],
            timeout: 10, spawn: spawns.spawn(script: script(in: b)))
        #expect(q.windows.count == 2)
        #expect(spawns.seen[0].env["OPENAI_API_KEY"] == nil)

        // Mid-read swap when only id_token carries chatgpt_account_id is still rejected.
        let swap = #"printf '%s' '{"auth_mode":"chatgpt","tokens":{"id_token":"\#(jwt2)","refresh_token":"rt-2"}}' > "$CODEX_HOME/auth.json""#
        await #expect(throws: CLIQuotaError.unavailable("Account changed during quota read; rerun.")) {
            try await CodexQuota.read(profile: p, codexBinary: "codex", now: b.now, timeout: 10, spawn: spawns.spawn(script: self.script(in: b, afterLimits: swap)))
        }
    }

    @Test func zeroOrNegativeMinutesWindowIsRejected() async throws {
        let b = QuotaBox(), p = b.codex(), spawns = Spawns()
        signIn(p, box: b)
        let limits = #"{"rateLimits":{"primary":{"usedPercent":10,"windowDurationMins":0,"resetsAt":1800003600}}}"#
        await #expect(throws: CLIQuotaError.unavailable("Unsupported quota window schema.")) {
            try await CodexQuota.read(profile: p, codexBinary: "codex", now: b.now, timeout: 10, spawn: spawns.spawn(script: self.script(in: b, limits: limits)))
        }
    }

    @Test func outOfRangeWindowIsRejected() async throws {
        let b = QuotaBox(), p = b.codex(), spawns = Spawns()
        signIn(p, box: b)
        let limits = #"{"rateLimits":{"primary":{"usedPercent":140,"windowDurationMins":300,"resetsAt":1800003600}}}"#
        await #expect(throws: CLIQuotaError.unavailable("Unsupported quota window schema.")) {
            try await CodexQuota.read(profile: p, codexBinary: "codex", now: b.now, timeout: 10, spawn: spawns.spawn(script: self.script(in: b, limits: limits)))
        }
        #expect(!spawns.servers[0].isRunning)
    }

    @Test func nonChatGPTAccountIsRefused() async throws {
        let b = QuotaBox(), p = b.codex(), spawns = Spawns()
        signIn(p, box: b)
        let s = script(in: b, account: #"{"type":"apiKey"}"#)
        do {
            _ = try await CodexQuota.read(profile: p, codexBinary: "codex", now: b.now, timeout: 10, spawn: spawns.spawn(script: s))
            Issue.record("expected an error")
        } catch let e as CLIQuotaError {
            #expect(e.errorDescription?.contains("ChatGPT") == true)
        }
        #expect(!spawns.servers[0].isRunning)
    }

    @Test func accountChangedDuringTheReadIsAnError() async throws {
        let b = QuotaBox(), p = b.codex(), spawns = Spawns()
        signIn(p, box: b)
        let swap = #"printf '%s' '{"tokens":{"account_id":"acct-2"}}' > "$CODEX_HOME/auth.json""#
        let s = script(in: b, afterLimits: swap)
        await #expect(throws: CLIQuotaError.unavailable("Account changed during quota read; rerun.")) {
            try await CodexQuota.read(profile: p, codexBinary: "codex", now: b.now, timeout: 10, spawn: spawns.spawn(script: s))
        }
        #expect(!spawns.servers[0].isRunning)
    }

    @Test func notSignedInNeverSpawnsAnything() async throws {
        let b = QuotaBox(), p = b.codex(), spawns = Spawns()
        await #expect(throws: CLIQuotaError.signedOut) {
            try await CodexQuota.read(profile: p, codexBinary: "codex", now: b.now, timeout: 10, spawn: spawns.spawn(script: self.script(in: b)))
        }
        #expect(spawns.seen.isEmpty)
    }

    @Test func timeoutKillsTheServer() async throws {
        let b = QuotaBox(), p = b.codex(), spawns = Spawns()
        signIn(p, box: b)
        let s = script(in: b, hangOnLimits: true)
        let started = Date()
        do {
            _ = try await CodexQuota.read(profile: p, codexBinary: "codex", now: b.now, timeout: 1.5, spawn: spawns.spawn(script: s))
            Issue.record("expected a timeout")
        } catch let e as CLIQuotaError {
            #expect(e.errorDescription?.contains("timed out") == true)
        }
        // Loose on purpose (CI runners are slow): a hang would never return at all.
        #expect(Date().timeIntervalSince(started) < 30)
        #expect(!spawns.servers[0].isRunning)
    }

    @Test func serverThatExitsEarlyIsAnError() async throws {
        let b = QuotaBox(), p = b.codex(), spawns = Spawns()
        signIn(p, box: b)
        let path = b.root.path + "/dies.sh"
        b.write(path, "#!/bin/sh\nexit 3\n")
        await #expect(throws: CLIQuotaError.self) {
            try await CodexQuota.read(profile: p, codexBinary: "codex", now: b.now, timeout: 10, spawn: spawns.spawn(script: path))
        }
    }

    @Test func unusedZeroPercentWindowDropsPlaceholderResetWhileNonZeroKeepsIt() async throws {
        let b = QuotaBox(), p = b.codex(), spawns = Spawns()
        signIn(p, box: b)
        let limits = """
        {"rateLimits":{"limitId":"codex","primary":{"usedPercent":0,"windowDurationMins":300,"resetsAt":1800003600},\
        "secondary":{"usedPercent":0.4,"windowDurationMins":10080,"resetsAt":1800090000}}}
        """
        let q = try await CodexQuota.read(profile: p, codexBinary: "codex", now: b.now, timeout: 10,
                                          spawn: spawns.spawn(script: script(in: b, limits: limits)))
        #expect(q.windows == [
            CLIQuotaWindow(label: "5h", usedPercent: 0, resetsAt: nil),
            CLIQuotaWindow(label: "week", usedPercent: 0.4, resetsAt: Date(timeIntervalSince1970: 1_800_090_000)),
        ])
    }

    final class ScriptedHTTP: HTTPGetter, @unchecked Sendable {
        let lock = NSLock()
        var handler: ((URL, [String: String]) async throws -> (Int, Data))?
        var calls: [(url: URL, headers: [String: String])] = []

        func get(_ url: URL, headers: [String: String]) async throws -> (Int, Data) {
            lock.withLock { calls.append((url, headers)) }
            guard let handler else { return (500, Data()) }
            return try await handler(url, headers)
        }
    }

    @Test func accountChangeDuringResetRetryDiscardsQuota() async throws {
        let b = QuotaBox(), p = b.codex(), spawns = Spawns()
        let auth = p.path + "/auth.json"
        b.write(auth, #"{"tokens":{"account_id":"A","access_token":"first","refresh_token":"r"}}"#)
        let refresh = #"printf '%s' '{"tokens":{"account_id":"A","access_token":"second","refresh_token":"r"}}' > "$CODEX_HOME/auth.json""#
        let http = ScriptedHTTP()
        http.handler = { _, headers in
            if headers["Authorization"] == "Bearer first" { return (401, Data()) }
            b.write(auth, #"{"tokens":{"account_id":"B","refresh_token":"new"}}"#)
            return (200, Data())
        }
        await #expect(throws: CLIQuotaError.unavailable("Account changed during quota read; rerun.")) {
            try await CodexQuota.read(profile: p, codexBinary: "codex", http: http, now: b.now,
                                      environment: ["PATH": "/usr/bin:/bin"], timeout: 10,
                                      spawn: spawns.spawn(script: self.script(in: b, afterLimits: refresh)))
        }
        #expect(http.calls.count == 2)
    }

    @Test func savedResetCreditsAreReadRefreshedOn401AndNonFatalOnError() async throws {
        let b = QuotaBox(), p = b.codex(), spawns = Spawns()
        b.write(p.path + "/auth.json", #"{"auth_mode":"chatgpt","tokens":{"account_id":"acct-1","access_token":"at-initial","refresh_token":"rt-SECRET"}}"#)

        let f = ISO8601DateFormatter()
        let expLater = f.string(from: b.now.addingTimeInterval(5 * 86_400))
        let expSoon = f.string(from: b.now.addingTimeInterval(2 * 86_400))
        let expired = f.string(from: b.now.addingTimeInterval(-60))

        let http = ScriptedHTTP()
        http.handler = { url, headers in
            if headers["Authorization"] == "Bearer at-initial" {
                return (401, Data())
            }
            return (200, Data("""
            {"available_count":99,"credits":[
              {"status":"available","expires_at":"\(expLater)"},
              {"status":"available","expires_at":"\(expSoon)"},
              {"status":"available","expires_at":"\(expired)"},
              {"status":"used","expires_at":"\(expSoon)"},
              {"status":"available","expires_at":null}
            ]}
            """.utf8))
        }
        // App-server refreshes access_token in auth.json mid-read, triggering one retry with the new token.
        let refreshAuth = #"printf '%s' '{"auth_mode":"chatgpt","tokens":{"account_id":"acct-1","access_token":"at-refreshed","refresh_token":"rt-SECRET"}}' > "$CODEX_HOME/auth.json""#
        let q = try await CodexQuota.read(profile: p, codexBinary: "codex", profiles: b.profiles, keychain: b.keychain, http: http,
                                          now: b.now, timeout: 10, spawn: spawns.spawn(script: script(in: b, afterLimits: refreshAuth)))
        #expect(http.calls.count == 2)
        #expect(http.calls[0].url == CodexQuota.resetCreditsURL)
        #expect(http.calls[0].headers["ChatGPT-Account-Id"] == "acct-1")
        #expect(http.calls[0].headers["OpenAI-Beta"] == "codex-1")
        #expect(http.calls[1].headers["Authorization"] == "Bearer at-refreshed")
        #expect(q.resetPasses == [CLIResetPass(kind: .credit, count: 3, expiresAt: b.now.addingTimeInterval(2 * 86_400).roundedToSecond)])

        // Transient failure on reset credits never fails CodexQuota.read itself (yields resetPasses == nil).
        let failing = ScriptedHTTP()
        failing.handler = { _, _ in throw URLError(.timedOut) }
        let qNoCredits = try await CodexQuota.read(profile: p, codexBinary: "codex", profiles: b.profiles, keychain: b.keychain, http: failing,
                                                   now: b.now, timeout: 10, spawn: spawns.spawn(script: script(in: b)))
        #expect(qNoCredits.resetPasses == nil)
        #expect(qNoCredits.windows.count == 2)

        // Authoritatively redeemed empty list clears previously stored resetPasses in CLIQuotaCache.
        let cache = CLIQuotaCache(env: b.env)
        try cache.store(q, for: p, accountKey: "acct-1")
        try cache.store(qNoCredits, for: p, accountKey: "acct-1")
        #expect(cache.quota(for: p, accountKey: "acct-1")?.resetPasses == q.resetPasses)

        failing.handler = { _, _ in (200, Data(#"{"credits":[{"status":"used"}]}"#.utf8)) }
        let redeemed = try await CodexQuota.read(profile: p, codexBinary: "codex", profiles: b.profiles, keychain: b.keychain, http: failing,
                                                 now: b.now, timeout: 10, spawn: spawns.spawn(script: script(in: b)))
        #expect(redeemed.resetPasses == [])
        try cache.store(redeemed, for: p, accountKey: "acct-1")
        #expect(cache.quota(for: p, accountKey: "acct-1")?.resetPasses == [])
    }
}

@Suite struct CLIQuotaCacheTests {
    @Test func roundTripPerProfileAndNoSecrets() async throws {
        let b = QuotaBox(), p = b.claude(), c = b.codex()
        b.credentials(p)
        b.http.body = Data(ClaudeQuotaTests.namedShape.utf8)
        let quota = try await b.read(p)
        let cache = CLIQuotaCache(env: b.env)
        #expect(cache.load().isEmpty)
        try cache.store(quota, for: p, accountKey: "A:o")
        let other = CLIQuota(windows: [CLIQuotaWindow(label: "week", usedPercent: 7, resetsAt: nil)], source: "codex app-server",
                             observedAt: Date(timeIntervalSince1970: 1_800_000_000), plan: "pro")
        try cache.store(other, for: c, accountKey: "acct-1")

        let again = CLIQuotaCache(env: b.env)
        #expect(again.quota(for: p, accountKey: "A:o") == quota)
        #expect(again.quota(for: c, accountKey: "acct-1") == other)
        // Another account in the same profile does not see the old entry.
        #expect(again.quota(for: p, accountKey: "B:o") == nil)
        #expect(again.quota(for: p, accountKey: nil) == nil)
        #expect(again.load().count == 2)

        let path = b.env.config + "/quota-cache.json"
        let text = try String(contentsOfFile: path, encoding: .utf8)
        #expect(!text.contains(QuotaBox.token))
        #expect(!text.contains("rt-SECRET"))
        #expect(!text.contains("@"))
        var st = stat()
        #expect(stat(path, &st) == 0 && (st.st_mode & 0o777) == 0o600)
    }

    @Test func cachePreservesResetPassesAcrossPassiveReadsOnlyForSameAccount() throws {
        let b = QuotaBox(), p = b.claude()
        let cache = CLIQuotaCache(env: b.env)
        let activePass = CLIResetPass(kind: .session, count: 2, expiresAt: b.now.addingTimeInterval(3600))
        let expiredPass = CLIResetPass(kind: .weekly, count: 1, expiresAt: b.now.addingTimeInterval(-10))
        let fromEndpoint = CLIQuota(windows: [CLIQuotaWindow(label: "5h", usedPercent: 30, resetsAt: nil)],
                                    source: "usage endpoint", observedAt: b.now, plan: "max 5x",
                                    resetPasses: [activePass, expiredPass])
        try cache.store(fromEndpoint, for: p, accountKey: "A:o")

        // A passive statusline reading (`resetPasses: nil`) for the same account preserves active passes and drops expired ones.
        let fromStatusline = CLIQuota(windows: [CLIQuotaWindow(label: "5h", usedPercent: 35, resetsAt: nil)],
                                      source: "statusline", observedAt: b.now.addingTimeInterval(60), plan: "max 5x")
        try cache.store(fromStatusline, for: p, accountKey: "A:o")
        #expect(cache.quota(for: p, accountKey: "A:o")?.resetPasses == [activePass])

        // An authoritatively empty read (`resetPasses: []`) clears previously stored passes.
        let cleared = CLIQuota(windows: [CLIQuotaWindow(label: "5h", usedPercent: 0, resetsAt: nil)],
                               source: "usage endpoint", observedAt: b.now.addingTimeInterval(120), plan: "max 5x", resetPasses: [])
        try cache.store(cleared, for: p, accountKey: "A:o")
        #expect(cache.quota(for: p, accountKey: "A:o")?.resetPasses == [])

        // Switching to another account in the same profile never inherits old passes.
        try cache.store(fromEndpoint, for: p, accountKey: "A:o")
        try cache.store(fromStatusline, for: p, accountKey: "B:o")
        #expect(cache.quota(for: p, accountKey: "B:o")?.resetPasses == nil)
    }

    // Review 2 finding 3: the app reads Claude and Codex at once; no writer drops another's entry.
    @Test func concurrentStoresKeepEveryEntry() throws {
        let b = QuotaBox()
        let ps = (0..<24).map { b.claude("p\($0)") }
        let q = CLIQuota(windows: [], source: "statusline", observedAt: b.now)
        let env = b.env
        DispatchQueue.concurrentPerform(iterations: ps.count) { i in
            try? CLIQuotaCache(env: env).store(q, for: ps[i], accountKey: "k\(i)")
        }
        let cache = CLIQuotaCache(env: b.env)
        #expect(cache.load().count == ps.count)
        for (i, p) in ps.enumerated() { #expect(cache.quota(for: p, accountKey: "k\(i)") == q) }
    }

    @Test func aCorruptFileReadsAsEmptyAndIsReplaced() throws {
        let b = QuotaBox(), p = b.claude()
        b.write(b.env.config + "/quota-cache.json", "{nope")
        let cache = CLIQuotaCache(env: b.env)
        #expect(cache.load().isEmpty)
        let q = CLIQuota(windows: [], source: "statusline", observedAt: b.now)
        try cache.store(q, for: p, accountKey: "acct-ok")
        #expect(cache.quota(for: p, accountKey: "acct-ok") == q)
        #expect(cache.quota(for: p, accountKey: "A") == nil)
    }

    @Test func snapshotServesMultipleProfilesFromOneRead() throws {
        let b = QuotaBox(), p1 = b.claude("a"), p2 = b.codex("b")
        let q1 = CLIQuota(windows: [CLIQuotaWindow(label: "5h", usedPercent: 10, resetsAt: nil)], source: "statusline", observedAt: b.now)
        let q2 = CLIQuota(windows: [CLIQuotaWindow(label: "week", usedPercent: 20, resetsAt: nil)], source: "codex app-server", observedAt: b.now)
        let cache = CLIQuotaCache(env: b.env)
        try cache.store(q1, for: p1, accountKey: "acc-1")
        try cache.store(q2, for: p2, accountKey: "acc-2")

        let snap = cache.snapshot()
        #expect(snap.quota(for: p1, accountKey: "acc-1") == q1)
        #expect(snap.quota(for: p1, accountKey: "other") == nil)
        #expect(snap.quota(for: p2, accountKey: "acc-2") == q2)
        #expect(snap.quota(for: b.claude("missing"), accountKey: nil) == nil)
    }

    @Test func unattributedAccountsDoNotShareDiskCacheAcrossRelogins() throws {
        let b = QuotaBox()
        let p = try b.profiles.add(.agy, name: "work")
        let tokenPath = p.path + "/antigravity-cli/antigravity-oauth-token"
        let cache = CLIQuotaCache(env: b.env)
        let q = CLIQuota(windows: [CLIQuotaWindow(label: "5h", usedPercent: 12, resetsAt: nil)],
                         source: "google cloud code", observedAt: b.now)

        // Account A without email/sub (accountKey == nil): cached in memory for A's fingerprint only, never on disk.
        b.write(tokenPath, #"{"token":{"refresh_token":"r-account-A"}}"#)
        let fpA = try #require(b.profiles.credentialFingerprint(p, keychain: b.keychain))
        #expect(b.profiles.identity(p, keychain: b.keychain) == nil)
        try cache.store(q, for: p, accountKey: nil, credentialFingerprint: fpA)
        #expect(cache.quota(for: p, accountKey: nil, credentialFingerprint: fpA) == q)
        #expect(cache.quota(for: p, accountKey: nil) == nil)
        #expect(cache.load()[p.id] == nil)
        let current = CLIUsageReport.build(profiles: b.profiles, kinds: [.agy], now: b.now, keychain: b.keychain)
        #expect(current.clis.first?.accounts.first { $0.name == "work" }?.windows.first?.usedPercent == 12)

        // Re-login to another no-email account B: neither in-memory nor `--cached` report attributes A's quota to B.
        b.write(tokenPath, #"{"token":{"refresh_token":"r-account-B"}}"#)
        let fpB = try #require(b.profiles.credentialFingerprint(p, keychain: b.keychain))
        #expect(fpA != fpB)
        #expect(cache.quota(for: p, accountKey: nil, credentialFingerprint: fpB) == nil)
        let report = CLIUsageReport.build(profiles: b.profiles, kinds: [.agy], now: b.now, keychain: b.keychain)
        let workEntry = try #require(report.clis.first?.accounts.first { $0.name == "work" })
        #expect(workEntry.windows.isEmpty)
    }

    @Test func syncsFreshQuotaBetweenAntigravityDesktopAndAgyCLIByEmail() async throws {
        let b = QuotaBox()
        let named = try b.profiles.add(.agy, name: "work")
        b.write(named.path + "/antigravity-cli/antigravity-oauth-token",
                #"{"token":{"access_token":"a","refresh_token":"r-1"},"id_token_email":"Ada@Example.com"}"#)
        let def = b.profiles.defaultProfile(.agy)
        b.keychain.items["gemini/antigravity"] = #"{"token":{"access_token":"b","refresh_token":"r-2"},"id_token_email":"other@example.com"}"#

        let cache = CLIQuotaCache(env: b.env)
        let newer = b.now
        let older = b.now.addingTimeInterval(-600)
        let desktopQuotas: [String: AntigravityQuota] = [
            "ada@example.com": AntigravityQuota(
                plan: "Google AI Pro",
                buckets: [QuotaBucket(pool: .gemini5h, used: 33, resetsAt: newer.addingTimeInterval(3600))],
                fetchedAt: newer,
                problem: nil),
            "other@example.com": AntigravityQuota(
                plan: "Free",
                buckets: [QuotaBucket(pool: .gemini5h, used: 10, resetsAt: nil)],
                fetchedAt: older,
                problem: "HTTP 503"),
        ]
        cache.syncFromAntigravity(desktopQuotas, profiles: b.profiles, keychain: b.keychain)
        #expect(cache.quota(for: named, accountKey: "ada@example.com")?.windows.first?.usedPercent == 33)
        // Errored desktop reading does not overwrite or create CLI quota.
        #expect(cache.quota(for: def, accountKey: "other@example.com") == nil)

        // AntigravityUsage.syncFromCLI skips creating desktop cache when Desktop has neither cache nor roster.
        let desktopEnv = Env(home: b.root)
        let agyUsage = AntigravityUsage(env: desktopEnv)
        let cliFresh = CLIQuota(
            windows: [CLIQuotaWindow(label: "5h", usedPercent: 12, resetsAt: newer.addingTimeInterval(7200))],
            source: "google cloud code",
            observedAt: newer.addingTimeInterval(120),
            plan: "Google AI Pro")
        agyUsage.syncFromCLI(email: "ada@example.com", quota: cliFresh)
        #expect(!FileManager.default.fileExists(atPath: agyUsage.cacheURL.path))

        // Once Desktop tracks an account or cache, fresher CLI quota backfills it; older CLI quota never downgrades it.
        try Roster.edit(desktopEnv) { $0.join(.antigravity, account: "ada@example.com", email: "ada@example.com") }
        agyUsage.syncFromCLI(email: "ada@example.com", quota: cliFresh)
        #expect(agyUsage.cached()["ada@example.com"]?.bucket(.gemini5h)?.used == 12)
        let cliOlder = CLIQuota(
            windows: [CLIQuotaWindow(label: "5h", usedPercent: 99, resetsAt: nil)],
            source: "google cloud code",
            observedAt: older,
            plan: "Free")
        agyUsage.syncFromCLI(email: "ada@example.com", quota: cliOlder)
        #expect(agyUsage.cached()["ada@example.com"]?.bucket(.gemini5h)?.used == 12)
    }
}

private extension Date {
    /// The cache and the statusline keep whole seconds.
    var roundedToSecond: Date { Date(timeIntervalSince1970: timeIntervalSince1970.rounded()) }
}

@Suite struct ClaudeRenewProcessTests {
    // Review finding 7: a timed-out renew run that ignores SIGTERM is still killed and reaped.
    @Test func aTimedOutRunThatIgnoresSIGTERMIsKilled() throws {
        let box = CLIBox()
        let pidFile = box.top + "/pid"
        let script = box.top + "/fake-claude"
        box.write(script, "#!/bin/sh\ntrap '' TERM\necho $$ > '\(pidFile)'\nexec /bin/sleep 30\n", mode: 0o755)
        let start = Date()
        #expect(throws: CLIQuotaError.self) {
            try ClaudeCodeQuota.defaultRun(script, [], box.top, ["PATH": "/usr/bin:/bin"], 3)
        }
        #expect(Date().timeIntervalSince(start) < 9)
        let pid = try #require(box.read(pidFile).flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) })
        let alive = kill(pid, 0) == 0
        if alive { kill(pid, SIGKILL) }
        #expect(!alive)
    }

    @Test func defaultRunCapturesJSONErrorAndSanitizesStderr() throws {
        let box = CLIBox()
        let jsonErrScript = box.top + "/fake-json-err"
        box.write(jsonErrScript, """
        #!/bin/sh
        printf '{"type":"result","is_error":true,"result":"OAuth token revoked for sk-ant-oat01-SECRET123"}\\n'
        exit 0
        """, mode: 0o755)
        do {
            try ClaudeCodeQuota.defaultRun(jsonErrScript, [], box.top, ["PATH": "/usr/bin:/bin"], 5)
            Issue.record("expected JSON is_error to throw")
        } catch let err as CLIQuotaError {
            let desc = err.errorDescription ?? ""
            #expect(desc.contains("OAuth token revoked"))
            #expect(!desc.contains("SECRET123"))
            #expect(desc.contains("[redacted]"))
        }

        let stderrScript = box.top + "/fake-stderr-err"
        box.write(stderrScript, """
        #!/bin/sh
        echo "connection failed to api.anthropic.com" >&2
        exit 1
        """, mode: 0o755)
        do {
            try ClaudeCodeQuota.defaultRun(stderrScript, [], box.top, ["PATH": "/usr/bin:/bin"], 5)
            Issue.record("expected non-zero exit to throw")
        } catch let err as CLIQuotaError {
            let desc = err.errorDescription ?? ""
            #expect(desc.contains("connection failed to api.anthropic.com"))
        }
    }
}

@Suite struct AgyCLIQuotaTests {
    @Test func readsNamedAndDefaultProfilesRenewsInMemoryAndHandles429AndMidReadSwaps() async throws {
        let b = QuotaBox()
        let named = try b.profiles.add(.agy, name: "work")
        let tokenPath = named.path + "/antigravity-cli/antigravity-oauth-token"
        let initialPayload = #"{"token":{"access_token":"old-acc","refresh_token":"r-work","expiry":"2020-01-01T00:00:00Z"},"id_token_email":"work@example.com"}"#
        b.write(tokenPath, initialPayload)

        let summary = AntigravityUsageTests.summary
        let q = try await AgyCLIQuota.read(profile: named, profiles: b.profiles, keychain: b.keychain, send: { req in
            let url = req.url!.absoluteString
            let ok = { (body: String) in (Data(body.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!) }
            if url.hasSuffix("/token") { return ok(#"{"access_token":"fresh-acc","expires_in":3600}"#) }
            #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer fresh-acc")
            if url.hasSuffix("loadCodeAssist") { return ok(#"{"paidTier":{"id":"g1-pro-tier"},"cloudaicompanionProject":"proj-1"}"#) }
            return ok(summary)
        }, now: b.now)
        #expect(q.source == "google cloud code" && q.plan == "Google AI Pro" && q.observedAt == b.now)
        #expect(q.windows.map(\.label) == ["5h", "week", "Argon week", "Claude 5h", "Claude week"])
        #expect(q.windows.map(\.usedPercent) == [25, 60, 10, 0, 100])
        // In-memory refresh leaves the token file untouched on disk.
        #expect(try String(contentsOfFile: tokenPath, encoding: .utf8) == initialPayload)

        // Default profile reads Keychain ("gemini", "antigravity").
        let def = b.profiles.defaultProfile(.agy)
        b.keychain.items["gemini/antigravity"] = "go-keyring-base64:" + Data(initialPayload.utf8).base64EncodedString()
        let qDef = try await AgyCLIQuota.read(profile: def, profiles: b.profiles, keychain: b.keychain, send: { req in
            let url = req.url!.absoluteString
            let ok = { (body: String) in (Data(body.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!) }
            if url.hasSuffix("/token") { return ok(#"{"access_token":"fresh-def","expires_in":3600}"#) }
            if url.hasSuffix("loadCodeAssist") { return ok(#"{"cloudaicompanionProject":"proj-1"}"#) }
            return ok(summary)
        }, now: b.now)
        #expect(qDef.windows.count == 5)

        // HTTP 429 surfaces a rate-limited CLIQuotaError so 1-hour backoff kicks in.
        do {
            _ = try await AgyCLIQuota.read(profile: named, profiles: b.profiles, keychain: b.keychain, send: { req in
                let url = req.url!.absoluteString
                if url.hasSuffix("/token") {
                    return (Data(#"{"access_token":"fresh","expires_in":3600}"#.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                }
                if url.hasSuffix("loadCodeAssist") {
                    return (Data(#"{"cloudaicompanionProject":"proj-1"}"#.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                }
                return (Data(), HTTPURLResponse(url: req.url!, statusCode: 429, httpVersion: nil, headerFields: nil)!)
            }, now: b.now)
            Issue.record("expected HTTP 429 error")
        } catch let e as CLIQuotaError {
            #expect(e.isRateLimited)
        }

        // Ineligibility from loadCodeAssist surfaces the reason directly without querying quota.
        final class Flag: @unchecked Sendable {
            let lock = NSLock()
            var value = false
            func set() { lock.withLock { value = true } }
        }
        let quotaQueried = Flag()
        await #expect(throws: CLIQuotaError.unavailable("Antigravity is not available in your country.")) {
            try await AgyCLIQuota.read(profile: named, profiles: b.profiles, keychain: b.keychain, send: { req in
                let url = req.url!.absoluteString
                if url.hasSuffix("/token") {
                    return (Data(#"{"access_token":"fresh","expires_in":3600}"#.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                }
                if url.hasSuffix("loadCodeAssist") {
                    let body = #"{"currentTier":{"id":"standard-tier"},"ineligibleTiers":[{"tierId":"free-tier","reasonMessage":"Antigravity is not available in your country."}]}"#
                    return (Data(body.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                }
                quotaQueried.set()
                return (Data(), HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!)
            }, now: b.now)
        }
        #expect(!quotaQueried.lock.withLock { quotaQueried.value })

        // Token swap mid-read is rejected.
        await #expect(throws: CLIQuotaError.unavailable("the account changed during the read; try again")) {
            try await AgyCLIQuota.read(profile: named, profiles: b.profiles, keychain: b.keychain, send: { req in
                b.write(tokenPath, #"{"token":{"access_token":"swapped","refresh_token":"r-other"}}"#)
                let url = req.url!.absoluteString
                let body = url.hasSuffix("/token") ? #"{"access_token":"fresh","expires_in":3600}"#
                    : (url.hasSuffix("loadCodeAssist") ? #"{"cloudaicompanionProject":"p"}"# : summary)
                return (Data(body.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }, now: b.now)
        }
    }
}
