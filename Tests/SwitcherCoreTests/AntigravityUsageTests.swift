import Foundation
import Testing
@testable import SwitcherCore

@Suite struct AntigravityUsageTests {
    static let summary = #"""
    {"response":{"groups":[
      {"displayName":"Gemini","buckets":[
        {"bucketId":"gemini-5h","remainingFraction":0.75,"resetTime":"2026-11-10T03:00:00Z"},
        {"bucketId":"gemini-weekly","remainingFraction":0.4}]},
      {"displayName":"Gemini 4 Argon","buckets":[{"bucketId":"argon-w","window":"weekly","remainingFraction":0.9}]},
      {"displayName":"Third party","buckets":[
        {"bucketId":"3p-5h","remainingFraction":1},
        {"bucketId":"3p-weekly","remainingFraction":0.005},
        {"bucketId":"mystery","remainingFraction":0.1}]}
    ]}}
    """#

    @Test func parsesEveryPool() {
        let b = AntigravityUsage.parseBuckets(Data(Self.summary.utf8))
        #expect(b.map(\.pool) == [.gemini5h, .geminiWeekly, .argonWeekly, .claude5h, .claudeWeekly])
        #expect(b.map(\.used) == [25, 60, 10, 0, 100])
        #expect(b.first?.resetsAt != nil)
        #expect(AntigravityUsage.parsePlan(Data(#"{"paidTier":{"id":"g1-ultra-tier"},"cloudaicompanionProject":"p-1"}"#.utf8)) == "Google AI Ultra 20x")
        #expect(AntigravityUsage.parseProject(Data(#"{"cloudaicompanionProject":"p-1"}"#.utf8)) == "p-1")
    }

    @Test func parsesBucketIdArgonUltraVariantsFreeTierProjectObjectAndIneligibility() async throws {
        // bucketId-based Argon inside Gemini Models, plus disabled bucket skipped.
        let dailySummary = #"""
        {"groups":[
          {"displayName":"Gemini Models","buckets":[
            {"bucketId":"gemini-5h","remainingFraction":0.5},
            {"bucketId":"gemini-weekly","remainingFraction":1},
            {"bucketId":"gemini-argon-wtu-weekly","remainingFraction":0.6,"disabled":false},
            {"bucketId":"3p-5h","remainingFraction":0.2,"disabled":true}
          ]},
          {"displayName":"Claude and GPT models","buckets":[
            {"bucketId":"3p-5h","remainingFraction":0.8},
            {"bucketId":"3p-weekly","remainingFraction":0.4}
          ]}
        ]}
        """#
        let buckets = AntigravityUsage.parseBuckets(Data(dailySummary.utf8))
        #expect(buckets.map(\.pool) == [.gemini5h, .geminiWeekly, .argonWeekly, .claude5h, .claudeWeekly])
        #expect(buckets.map(\.used) == [50, 0, 40, 20, 60])

        // Ultra 5x vs 20x, Free, Paid, without duplicating existing 5x/20x suffix.
        #expect(AntigravityUsage.parsePlan(Data(#"{"currentTier":{"id":"free-tier"},"paidTier":{"id":"g1-ultra-lite-tier","name":"Google AI Ultra"}}"#.utf8)) == "Google AI Ultra 5x")
        #expect(AntigravityUsage.parsePlan(Data(#"{"currentTier":{"id":"free-tier"},"paidTier":{"id":"g1-ultra-tier","name":"Google AI Ultra"}}"#.utf8)) == "Google AI Ultra 20x")
        #expect(AntigravityUsage.parsePlan(Data(#"{"paidTier":{"id":"g1-ultra-tier","name":"Google AI Ultra 20x"}}"#.utf8)) == "Google AI Ultra 20x")
        #expect(AntigravityUsage.parsePlan(Data(#"{"currentTier":{"id":"free-tier","name":"Gemini Code Assist"}}"#.utf8)) == "Free")
        #expect(AntigravityUsage.parsePlan(Data(#"{"currentTier":{"id":"standard-tier","name":"Gemini Code Assist"}}"#.utf8)) == "Paid")

        // cloudaicompanionProject object forms.
        #expect(AntigravityUsage.parseProject(Data(#"{"cloudaicompanionProject":{"id":"proj-obj"}}"#.utf8)) == "proj-obj")
        #expect(AntigravityUsage.parseProject(Data(#"{"cloudaicompanionProject":{"projectId":"proj-pid"}}"#.utf8)) == "proj-pid")

        // Ineligibility reasons: region lock even with standard-tier/paidTier, age restriction, and eligible nil.
        let regionLocked = Data(#"{"currentTier":{"id":"standard-tier"},"allowedTiers":[{"id":"standard-tier"}],"ineligibleTiers":[{"tierId":"free-tier","reasonCode":"UNSUPPORTED_LOCATION","reasonMessage":"Not available in this region."}]}"#.utf8)
        #expect(AntigravityUsage.parseIneligibleReason(regionLocked) == "Not available in this region.")
        let ageRestricted = Data(#"{"ineligibleTiers":[{"tierId":"free-tier","reasonMessage":"Restricted age."}]}"#.utf8)
        #expect(AntigravityUsage.parseIneligibleReason(ageRestricted) == "Restricted age.")
        let eligible = Data(#"{"currentTier":{"id":"free-tier"},"ineligibleTiers":[{"tierId":"g1-pro-tier","reasonMessage":"ignored"}]}"#.utf8)
        #expect(AntigravityUsage.parseIneligibleReason(eligible) == nil)

        // Endpoints: daily-cloudcode-pa tried first with antigravity/cli UA; falls back to cloudcode-pa when incomplete.
        let box = Sandbox()
        let calls = Calls()
        let usage = AntigravityUsage(env: box.env) { req in
            let url = req.url!.absoluteString
            let ua = req.value(forHTTPHeaderField: "User-Agent") ?? ""
            #expect(ua.hasPrefix("antigravity/cli/"))
            calls.add(url)
            let ok = { (s: String) in (Data(s.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!) }
            if url.hasSuffix("loadCodeAssist") { return ok(#"{"paidTier":{"id":"g1-ultra-lite-tier","name":"Google AI Ultra"},"cloudaicompanionProject":{"id":"p-obj"}}"#) }
            if url.contains("daily-cloudcode-pa") {
                return ok(#"{"groups":[{"buckets":[{"bucketId":"3p-5h","remainingFraction":0.5}]}]}"#)
            }
            return ok(dailySummary)
        }
        let payload = #"{"token":{"access_token":"live","refresh_token":"r-1","expiry":"2099-01-01T00:00:00Z"}}"#
        let q = await usage.refresh(account: "u", keyring: payload)
        #expect(q.problem == nil)
        #expect(q.plan == "Google AI Ultra 5x")
        #expect(q.bucket(.gemini5h)?.used == 50)
        #expect(calls.log[0].hasPrefix("https://daily-cloudcode-pa.googleapis.com/"))
        #expect(calls.log.contains { $0.hasPrefix("https://cloudcode-pa.googleapis.com/") })

        // Ineligibility from loadCodeAssist aborts without calling retrieveUserQuotaSummary or refreshing OAuth token.
        let ineligibleCalls = Calls()
        let blocked = AntigravityUsage(env: box.env) { req in
            let url = req.url!.absoluteString
            ineligibleCalls.add(url)
            return (regionLocked, HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let qBlocked = await blocked.refresh(account: "u2", keyring: payload)
        #expect(qBlocked.problem == "Not available in this region.")
        #expect(ineligibleCalls.log.count == 1)
        #expect(ineligibleCalls.log[0].hasSuffix("loadCodeAssist"))
    }

    final class Calls: @unchecked Sendable {
        var log: [String] = []
        let lock = NSLock()
        func add(_ s: String) { lock.lock(); log.append(s); lock.unlock() }
    }

    @Test func renewsAnExpiredTokenInMemoryAndCaches() async throws {
        let box = Sandbox()
        let calls = Calls()
        let summary = Self.summary
        let usage = AntigravityUsage(env: box.env) { req in
            let url = req.url!.absoluteString
            let auth = req.value(forHTTPHeaderField: "Authorization") ?? ""
            calls.add("\(url.components(separatedBy: "/").last!) \(auth)")
            let ok = { (body: String) in (Data(body.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!) }
            if url.hasSuffix("/token") {
                #expect(String(decoding: req.httpBody!, as: UTF8.self).contains("refresh_token=r-1"))
                return ok(#"{"access_token":"fresh","expires_in":3599}"#)
            }
            #expect(auth == "Bearer fresh")
            if url.hasSuffix("loadCodeAssist") { return ok(#"{"paidTier":{"id":"g1-pro-tier"},"cloudaicompanionProject":"proj"}"#) }
            #expect(String(decoding: req.httpBody!, as: UTF8.self).contains("proj"))
            return ok(summary)
        }
        let payload = #"{"token":{"access_token":"old","refresh_token":"r-1","expiry":"2020-01-01T00:00:00.000000Z"},"id_token_email":"ada@example.com"}"#
        let value = "go-keyring-base64:" + Data(payload.utf8).base64EncodedString()
        let q = await usage.refresh(account: "ada@example.com", keyring: value)
        #expect(q.problem == nil)
        #expect(q.plan == "Google AI Pro")
        #expect(q.bucket(.geminiWeekly)?.used == 60)
        #expect(calls.log.first?.hasPrefix("token") == true)
        #expect(usage.cached()["ada@example.com"]?.buckets == q.buckets)
        #expect(usage.cached()["ada@example.com"]?.plan == q.plan)
        // The cache holds numbers only, never a token.
        let cache = String(decoding: try Data(contentsOf: usage.cacheURL), as: UTF8.self)
        #expect(!cache.contains("fresh") && !cache.contains("r-1"))
    }

    @Test func aRefusedSignInKeepsTheLastNumbers() async {
        let box = Sandbox()
        let usage = AntigravityUsage(env: box.env) { req in
            (Data(#"{"error":"invalid_grant"}"#.utf8), HTTPURLResponse(url: req.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!)
        }
        let old = AntigravityQuota(plan: "Google AI Pro", buckets: [QuotaBucket(pool: .gemini5h, used: 5)], fetchedAt: Date(timeIntervalSince1970: 1), problem: nil)
        usage.store("a", old)
        let value = #"{"token":{"refresh_token":"r"}}"#
        let q = await usage.refresh(account: "a", keyring: value)
        #expect(q.buckets == old.buckets)
        #expect(q.problem != nil)
    }

    @Test func weeklyPaceHeadroomAndBestAccount() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let weekLen: TimeInterval = 7 * 86400
        // 30% of the week elapsed -> 70% of week left until reset.
        let weeklyBucket = QuotaBucket(pool: .geminiWeekly, used: 45, resetsAt: now.addingTimeInterval(weekLen * 0.7))
        let fiveHourBucket = QuotaBucket(pool: .gemini5h, used: 20, resetsAt: now.addingTimeInterval(3600))
        let expiredBucket = QuotaBucket(pool: .claude5h, used: 99, resetsAt: now.addingTimeInterval(-60))
        let argonBucket = QuotaBucket(pool: .argonWeekly, used: 100, resetsAt: now.addingTimeInterval(weekLen * 0.5))

        #expect(Int((weeklyBucket.pace(now: now) ?? -1).rounded()) == 30)
        #expect(fiveHourBucket.pace(now: now) == nil)
        #expect(expiredBucket.pace(now: now) == nil)

        let q1 = AntigravityQuota(plan: "Pro", buckets: [fiveHourBucket, weeklyBucket, expiredBucket, argonBucket], fetchedAt: now)
        // Expired Claude 5h and Argon are excluded from tightest core bucket.
        #expect(q1.tightest(now: now)?.pool == .geminiWeekly)
        #expect(q1.percentLeft(now: now) == 55)
        #expect(q1.status(now: now) == .ok)

        let qLow = AntigravityQuota(plan: "Pro", buckets: [QuotaBucket(pool: .claude5h, used: 85, resetsAt: now.addingTimeInterval(3600))], fetchedAt: now)
        #expect(qLow.status(now: now) == .low)
        #expect(qLow.percentLeft(now: now) == 15)

        let qOut = AntigravityQuota(plan: "Pro", buckets: [QuotaBucket(pool: .gemini5h, used: 100, resetsAt: now.addingTimeInterval(3600))], fetchedAt: now)
        #expect(qOut.status(now: now) == .out)
        #expect(qOut.percentLeft(now: now) == 0)

        let qRoomy = AntigravityQuota(plan: "Ultra", buckets: [QuotaBucket(pool: .gemini5h, used: 12, resetsAt: now.addingTimeInterval(3600))], fetchedAt: now)
        let best = AntigravityQuota.bestAccount([
            ("out", qOut),
            ("nil", nil),
            ("low", qLow),
            ("roomy", qRoomy),
            ("tie", qRoomy),
        ], now: now)
        #expect(best == "roomy")
        #expect(AntigravityQuota.bestAccount([("out", qOut), ("nil", nil)], now: now) == nil)
    }

    @Test func unusedPoolsSuppressResetTimeAndPassedResetsReconcile() {
        let unusedJSON = #"""
        {"groups":[{"displayName":"Gemini","buckets":[
          {"bucketId":"gemini-5h","remainingFraction":1,"resetTime":"2026-11-10T03:00:00Z"},
          {"bucketId":"gemini-weekly","remainingFraction":0.999,"resetTime":"2026-11-17T03:00:00Z"}
        ]}]}
        """#
        let parsed = AntigravityUsage.parseBuckets(Data(unusedJSON.utf8))
        #expect(parsed.count == 2)
        #expect(parsed[0].used == 0 && parsed[0].resetsAt == nil)
        #expect(parsed[1].used == 0 && parsed[1].resetsAt != nil)

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cached = AntigravityQuota(
            plan: "Google AI Pro",
            buckets: [
                QuotaBucket(pool: .gemini5h, used: 95, resetsAt: now.addingTimeInterval(-30)),
                QuotaBucket(pool: .geminiWeekly, used: 40, resetsAt: now.addingTimeInterval(3600)),
            ],
            fetchedAt: now.addingTimeInterval(-600),
            problem: nil)
        // Idle / saved account zeroes passed bucket.
        let idle = cached.current(now: now, activeInRunningApp: false)
        #expect(idle.buckets == [
            QuotaBucket(pool: .gemini5h, used: 0, resetsAt: nil),
            QuotaBucket(pool: .geminiWeekly, used: 40, resetsAt: now.addingTimeInterval(3600)),
        ])
        // Current account in a running Desktop app drops passed bucket until re-queried.
        let activeRunning = cached.current(now: now, activeInRunningApp: true)
        #expect(activeRunning.buckets == [QuotaBucket(pool: .geminiWeekly, used: 40, resetsAt: now.addingTimeInterval(3600))])

        let box = Sandbox()
        let usage = AntigravityUsage(env: box.env)
        usage.store("a@example.com", cached)
        #expect(usage.crossedReset(now: now) == now.addingTimeInterval(-30))
        #expect(usage.crossedReset(now: now.addingTimeInterval(-28)) == nil)
    }
}
