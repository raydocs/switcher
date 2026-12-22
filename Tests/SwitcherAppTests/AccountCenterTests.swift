import Testing
@testable import SwitcherApp

@MainActor @Suite struct AccountCenterTests {
    private func sample() throws -> AppModel {
        try #require(Snapshot.fixtures().first { $0.name == "21-settings-accounts" }).model
    }

    @Test func toolbarUsesOnlyVisibleAccountsAndKeepsRemovalGuards() throws {
        let model = try sample()
        let all = model.accounts(in: .all)
        let keys = Set(all.map(\.archiveKey))
        let mixed = LibrarySelection(rows: all, keys: keys)
        #expect(!mixed.canArchive && !mixed.canReview)
        let missing = LibrarySelection(rows: model.accounts(in: .missing), keys: keys)
        #expect(missing.items.count == 2)
        #expect(missing.canArchive && missing.canReview)
        let empty = LibrarySelection(rows: [], keys: keys)
        #expect(!empty.canArchive && !empty.canReview)
        let cli = LibrarySelection(rows: model.accounts(in: .tool(.claudeCode)).filter { !$0.protected }, keys: keys)
        #expect(cli.canArchive && !cli.canReview)
    }

    @Test func groupAndFavoriteFollowIdentityThroughArchive() throws {
        let model = try sample()
        let grace = try #require(model.accounts(in: .all, query: "HOPPER").first)
        model.organize([grace], group: "  Studio  ")
        model.favorite([grace], enabled: true)
        #expect(model.accounts(in: .all).first?.id == grace.id)
        #expect(model.accounts(in: .group("Studio")).map(\.id) == [grace.id])
        model.setArchived([grace], archived: true)
        #expect(model.accounts(in: .favorites).isEmpty)
        #expect(model.accounts(in: .tool(.claude), query: "hopper").isEmpty)
        #expect(model.accounts(in: .archived).map(\.id) == [grace.id])
        model.setArchived([grace], archived: false)
        #expect(model.accounts(in: .favorites).map(\.id) == [grace.id])
        model.organize([grace], group: "")
        #expect(model.accounts(in: .group("Studio")).isEmpty)
        model.hideEmails = true
        #expect(model.accounts(in: .all, query: "grace@hopper.work").isEmpty)
    }

    @Test func attentionSeparatesMissingSignInAndQuotaProblems() throws {
        let model = try sample()
        let attention = model.accounts(in: .attention)
        #expect(attention.filter(\.needsLogin).count == 2)
        #expect(model.accounts(in: .missing).map(\.id) == attention.filter(\.needsLogin).map(\.id))
        #expect(attention.filter(\.possiblyExpired).count == 1)
        #expect(attention.contains { $0.health == .readFailed && !$0.needsLogin })
        #expect(attention.contains { $0.health == .exhausted && !$0.needsLogin })
        #expect(model.accounts(in: .tool(.claudeCode)).count == 2)
        #expect(model.accounts(in: .tool(.claude)).count == 5)
    }

    @Test func privacyCoversExistingAndLateMessagesAndGroups() throws {
        let model = try sample()
        let address = "private@example.org"
        let item = try #require(model.accounts(in: .all).first)
        model.organize([item], group: address)
        model.banner = Banner(kind: .info, text: "Ready: \(address)")
        model.hideEmails = true
        #expect(model.banner?.text.contains(address) == false)
        #expect(model.accounts(in: .all, query: address).isEmpty)
        model.banner = Banner(kind: .success, text: "Removed \(address)")
        #expect(model.banner?.text.contains(address) == false)
    }
}
