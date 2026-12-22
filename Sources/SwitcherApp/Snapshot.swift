import AppKit
import SwiftUI
import SwitcherCore

/// `SwitcherApp --snapshot <dir>`: draws the popover and the Settings window from fixed, made-up data
/// into PNGs, in light and dark and in English and Chinese, so the design can be judged without the
/// real apps or accounts. Nothing here reads the user's data. With `SWITCHER_SNAPSHOT_NATIVE=1` each
/// Settings page is also laid out in a real, never shown window (`…-native-<lang>.png`), to check the
/// system's own controls and the page's height.
@MainActor
enum Snapshot {
    struct Fixture {
        var name: String
        var model: AppModel
        var staged = MenuView.Staged()
        /// Set: the Settings window on this tab, instead of the popover.
        var settings: SettingsTab?
        var page = SettingsPage.Staged()
    }

    static func run(into dir: String) -> Int32 {
        // Ignore any saved UserDefaults language so `-AppleLanguages` always drives snapshot language.
        L10n.override = (Locale.preferredLanguages.first?.hasPrefix("zh") ?? false) ? .zhHans : .en
        let out = URL(fileURLWithPath: dir, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            let lang = L.zh ? "zh" : "en"
            for fixture in fixtures() {
                for scheme in [ColorScheme.light, .dark] {
                    let url = out.appendingPathComponent("\(fixture.name)-\(scheme == .dark ? "dark" : "light")-\(lang).png")
                    try render(fixture, scheme: scheme, to: url)
                    print(url.path)
                }
                // The popover with the terminal accounts as the app lays it out: measured, scrolling lists.
                if fixture.settings == nil, fixture.name.contains("cli"), ProcessInfo.processInfo.environment["SWITCHER_SNAPSHOT_NATIVE"] != nil {
                    let url = out.appendingPathComponent("\(fixture.name)-native-\(lang).png")
                    try renderInWindow(MenuView(model: fixture.model, staged: fixture.staged), to: url)
                    print(url.path)
                }
                // The same page in a real (never shown) window: the system's switch, field and scrolling.
                if let tab = fixture.settings, ProcessInfo.processInfo.environment["SWITCHER_SNAPSHOT_NATIVE"] != nil {
                    let url = out.appendingPathComponent("\(fixture.name)-native-\(lang).png")
                    try renderInWindow(SettingsPage(model: fixture.model, tab: tab, staged: fixture.page), to: url)
                    if fixture.name == "21-settings-accounts" {
                        try renderInWindow(AccountCenter(model: fixture.model).frame(width: 1040, height: 676),
                                           to: out.appendingPathComponent("center-native-\(lang).png"))
                        try renderInWindow(AddProfile(model: fixture.model, preferred: .tool(.codex)).background(Color(nsColor: .windowBackgroundColor)),
                                           to: out.appendingPathComponent("add-native-\(lang).png"))
                        for review in [false, true] {
                            let name = review ? "cleanup-review" : "cleanup"
                            try renderInWindow(ProfileCleanup(model: fixture.model, previewReview: review).background(Color(nsColor: .windowBackgroundColor)),
                                               to: out.appendingPathComponent("\(name)-native-\(lang).png"))
                        }
                    }
                    print(url.path)
                }
            }
            for scheme in [ColorScheme.light, .dark] {
                let url = out.appendingPathComponent("19-menubar-meter-\(scheme == .dark ? "dark" : "light")-\(lang).png")
                try renderMenuBar(scheme: scheme, to: url)
                print(url.path)
            }
            if ProcessInfo.processInfo.environment["SWITCHER_SNAPSHOT_NATIVE"] != nil, let last = fixtures().last {
                // The whole window's content, tabs included (as a plain tab view: there is no Settings scene here).
                let url = out.appendingPathComponent("28-settings-tabview-native-\(lang).png")
                try renderInWindow(SettingsView(model: last.model), to: url)
                print(url.path)
            }
            // `L` follows the system language, fixed at launch: draw the other one in a child run.
            if ProcessInfo.processInfo.environment["SWITCHER_SNAPSHOT_CHILD"] == nil, let exe = Bundle.main.executableURL {
                let child = Process()
                child.executableURL = exe
                child.arguments = ["--snapshot", dir, "-AppleLanguages", L.zh ? "(en)" : "(zh-Hans)"]
                child.environment = ProcessInfo.processInfo.environment.merging(["SWITCHER_SNAPSHOT_CHILD": "1"]) { $1 }
                try child.run()
                child.waitUntilExit()
                if child.terminationStatus != 0 { return child.terminationStatus }
            }
            return 0
        } catch {
            FileHandle.standardError.write(Data("snapshot failed: \(error)\n".utf8))
            return 1
        }
    }

    static func render(_ fixture: Fixture, scheme: ColorScheme, to url: URL) throws {
        let dark = scheme == .dark
        NSApplication.shared.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        // Stand-ins for what the system draws: the popover's material or the window, and the desktop behind.
        let surface: AnyView
        if let tab = fixture.settings {
            surface = AnyView(SettingsWindowStandIn(model: fixture.model, tab: tab, staged: fixture.page)
                .background(dark ? Color(white: 0.2) : Color(white: 0.925)))
        } else {
            surface = AnyView(MenuView(model: fixture.model, staged: fixture.staged)
                .background(dark ? Color(white: 0.17) : Color(white: 0.94)))
        }
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let view = surface
            .environment(\.staticRender, true)
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color.primary.opacity(0.12)))
            .compositingGroup()
            .shadow(color: .black.opacity(0.22), radius: 10, y: 4)
            .padding(16)
            .background(dark ? Color(white: 0.07) : Color(white: 0.76))
            .environment(\.colorScheme, scheme)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        guard let image = renderer.cgImage,
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try png.write(to: url)
    }

    /// The menu bar icon at a few levels, on a stand-in menu bar, at 4x.
    static func renderMenuBar(scheme: ColorScheme, to url: URL) throws {
        let dark = scheme == .dark
        NSApplication.shared.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let levels: [(Int?, Int?)] = [(12, 30), (55, 61), (88, 70), (100, 47), (0, 4), (nil, 20)]
        let view = HStack(spacing: 14) {
            Image(systemName: "person.2.circle").font(.system(size: 14))
            ForEach(levels.indices, id: \.self) { i in
                let tight = max(levels[i].0 ?? 0, levels[i].1 ?? 0) >= 90
                Image(nsImage: MeterIcon.image(five: levels[i].0, week: levels[i].1, tight: tight)).renderingMode(.template)
            }
            HStack(spacing: 4) {
                Image(nsImage: MeterIcon.image(five: 88, week: 61)).renderingMode(.template)
                Text("88%").font(.system(size: 11, weight: .medium)).monospacedDigit()
            }
            Image(systemName: "wifi").font(.system(size: 13))
            Text("Fri 9:41").font(.system(size: 13, weight: .medium))
        }
        .foregroundStyle(dark ? Color.white : Color.black)
        .padding(.horizontal, 12)
        .frame(height: 24)
        .background(dark ? Color(white: 0.16) : Color(white: 0.93))
        .environment(\.colorScheme, scheme)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 4
        guard let image = renderer.cgImage,
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try png.write(to: url)
    }

    /// Lay the view out in an offscreen window, as the app would, and copy what it draws.
    static func renderInWindow(_ view: some View, to url: URL) throws {
        NSApplication.shared.appearance = NSAppearance(named: .aqua)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Metrics.settingsWidth, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        // A few turns for SwiftUI to measure the page and settle on its height.
        for _ in 0..<6 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            window.setContentSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
        }
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw CocoaError(.fileWriteUnknown) }
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        try png.write(to: url)
        FileHandle.standardError.write(Data("native \(url.lastPathComponent): fitting \(host.fittingSize)\n".utf8))
        window.close()
    }

    // MARK: Fixtures

    static func fixtures() -> [Fixture] {
        let s = Make()
        let work = "3f1a9c52-7b1e-4c0a-9d2f-6a51e8b7c001"
        let grace = "8d2b4e17-0c3a-4f6b-b1a9-2e7c5d9f0002"
        let kat = "c47b90e2-51d8-4a3e-8f70-9b1d2c3e0003"
        let alan = "e9a05f38-6d2c-4b7a-a4e1-0f8b7a6d0004"
        let side = "1b6e3d94-a8f2-4c5d-9e03-7d4c2b1a0005"

        let claudeRows = [
            s.claude(1, work, "ada@lovelace.dev", alias: "work", current: true, usage: (42, 18, 4)),
            s.claude(2, grace, "grace@hopper.work", savedDaysAgo: 0.2, usage: (91, 64, 9)),
            s.claude(3, kat, "katherine.j@orbital.dev", savedDaysAgo: 3, usage: (8, 77, 135)),
            s.claude(4, alan, "alan@bletchley.io", canSwitch: false, usage: nil),
        ]
        let edgeRows = [
            s.claude(1, work, "ada@lovelace.dev", alias: "work", current: true, usage: (42, 18, 4)),
            s.claude(2, grace, "grace@hopper.work", savedDaysAgo: 0.2, usage: (91, 64, 9)),
            s.claude(3, kat, "katherine.j@orbital.dev", expired: true, savedDaysAgo: 41, usage: (8, 77, 135)),
            s.claude(4, side, "ada.side@lovelace.dev", alias: "side-project", sitsOut: true, savedDaysAgo: 6, usage: (0, 100, 26)),
            s.claude(5, alan, "alan@bletchley.io", canSwitch: false, usage: nil),
        ]
        let antigravityRows = [
            s.antigravity(1, "ada@lovelace.dev", current: true, quota: s.quota(
                plan: "Google AI Ultra 5x", gemini: (34, 12), claude: (78, 41), argon: 6, resetHours: 2.4, minutesAgo: 3)),
            s.antigravity(2, "studio@lovelace.dev", alias: "studio", quota: s.quota(
                plan: "Google AI Pro", gemini: (96, 58), claude: (100, 72), argon: 0, resetHours: 0.7, minutesAgo: 12,
                problem: "The quota service answered 503 (try again later).")),
        ]

        func boards(claude rows: [AccountRow] = claudeRows, claudeRunning: Bool = true, antigravityInstalled: Bool = true, interrupted: Bool = false) -> [AppBoard] {
            let theirs = antigravityInstalled ? antigravityRows : []
            return [
                AppBoard(provider: .claude, installed: true, running: claudeRunning, current: rows.first { $0.isCurrent }?.id, rows: rows, interrupted: interrupted),
                AppBoard(provider: .antigravity, installed: antigravityInstalled, running: false, current: theirs.first { $0.isCurrent }?.id, rows: theirs),
            ]
        }

        let found = CCSameImport.Found(slots: 4, logins: [grace, kat, alan], running: false, interruptedSwitch: false)
        var foundRunning = found
        foundRunning.running = true

        func model(_ boards: [AppBoard], sandboxes: [AntigravitySandbox] = [], ccSame: CCSameImport.Found? = nil, job: SwitchJob? = nil, banner: Banner? = nil,
                   selected: MenuTab = .claude, cli: [CLIBoard] = [], cliJustInstalled: Bool = false, hideEmails: Bool = false,
                   quotaMode: QuotaDisplayMode = .used, menuBarStyle: MenuBarStyle = .bars,
                   menuBarSource: MenuBarSource = .auto, globalHotkey: GlobalHotkeyPreset = .off,
                   updateResult: UpdateCheckResult? = nil, terminalStatus: TerminalSetupStatus? = nil,
                   doctorFindings: [DoctorFinding] = []) -> AppModel {
            AppModel(preview: boards, sandboxes: sandboxes, ccSame: ccSame, job: job, banner: banner, cli: cli,
                     cliJustInstalled: cliJustInstalled, hideEmails: hideEmails, selectedTab: selected,
                     quotaDisplayMode: quotaMode, menuBarStyle: menuBarStyle, menuBarSource: menuBarSource,
                     globalHotkey: globalHotkey, updateResult: updateResult,
                     terminalStatus: terminalStatus, doctorFindings: doctorFindings)
        }

        let sampleSandboxes: [AntigravitySandbox] = [
            AntigravitySandbox(
                name: "acc2",
                alias: "Work 2",
                linkPolicy: .minimal,
                path: URL(fileURLWithPath: "/Users/ada/.antigravity-sandboxes/acc2", isDirectory: true),
                homePath: URL(fileURLWithPath: "/Users/ada/.antigravity-sandboxes/acc2/home", isDirectory: true),
                dataPath: URL(fileURLWithPath: "/Users/ada/.antigravity-sandboxes/acc2/data", isDirectory: true),
                email: "ada.work2@gmail.com",
                signedIn: true,
                running: true,
                pid: 48210,
                quota: s.quota(plan: "Google AI Pro", gemini: (18, 32), claude: (12, 24), argon: 0, resetHours: 4.2, minutesAgo: 3)
            ),
            AntigravitySandbox(
                name: "acc3",
                alias: nil,
                linkPolicy: .minimal,
                path: URL(fileURLWithPath: "/Users/ada/.antigravity-sandboxes/acc3", isDirectory: true),
                homePath: URL(fileURLWithPath: "/Users/ada/.antigravity-sandboxes/acc3/home", isDirectory: true),
                dataPath: URL(fileURLWithPath: "/Users/ada/.antigravity-sandboxes/acc3/data", isDirectory: true),
                email: nil,
                signedIn: false,
                running: false,
                pid: nil,
                quota: nil
            ),
        ]

        // The terminal accounts: two of each CLI, one sign-in about to run out, one not signed in.
        func cli(installed: Bool = true, renew: Bool = false) -> [CLIBoard] {
            [
                CLIBoard(kind: .claude, shimInstalled: installed, commandFound: true, rows: [
                    s.cli(.claude, 1, "default", "ada@lovelace.dev", plan: "max", active: true, goodDays: 24,
                          usage: (42, 18, 2.4, 3), error: renew ? .signInExpired : nil),
                    s.cli(.claude, 2, "work", "ada@orbital.dev", alias: "team", plan: "pro", goodDays: 2.6, usage: (91, 64, 0.7, 48)),
                ]),
                CLIBoard(kind: .codex, shimInstalled: installed, commandFound: true, rows: [
                    s.cli(.codex, 1, "default", "ada@lovelace.dev", plan: "plus", active: true, usage: (12, 37, 3.1, 1)),
                    s.cli(.codex, 2, "side", nil, signedIn: false, usage: nil),
                ]),
                CLIBoard(kind: .agy, shimInstalled: installed, commandFound: true, rows: [
                    s.cli(.agy, 1, "default", "ada@lovelace.dev", plan: "Google AI Pro", active: true, usage: (34, 12, 2.4, 3)),
                    s.cli(.agy, 2, "studio", "studio@lovelace.dev", plan: "Google AI Ultra 5x", usage: (8, 22, 4.0, 9)),
                ]),
            ]
        }
        // The active accounts nearly out: the one with the most room is marked; a model's own limit warns.
        let tight = [
            CLIBoard(kind: .claude, shimInstalled: true, commandFound: true, rows: CLIBoard.markingBest([
                s.cli(.claude, 1, "default", "ada@lovelace.dev", plan: "max", active: true, goodDays: 24, usage: (88, 61, 1.2, 2),
                      scoped: ("week (Opus)", 93), weekResetHours: 60),
                s.cli(.claude, 2, "account2", "ada@orbital.dev", plan: "pro", goodDays: 12, usage: (12, 25, 3.5, 20), weekResetHours: 130),
                s.cli(.claude, 3, "account3", "ada@side.dev", plan: "pro", goodDays: 9, usage: (40, 70, 2, 35)),
            ])),
            CLIBoard(kind: .codex, shimInstalled: true, commandFound: true, rows: CLIBoard.markingBest([
                s.cli(.codex, 1, "default", "ada@lovelace.dev", plan: "plus", active: true, usage: (100, 47, 0.8, 1),
                      error: .unavailable("HTTP 503"), scoped: ("GPT-5.1-Codex-Max Research Preview week", 96), weekResetHours: 30),
                s.cli(.codex, 2, "account2", "ada@orbital.dev", plan: "pro", usage: (5, 9, 4, 12)),
            ])),
        ]
        let sampleTerminal = TerminalSetupStatus(
            shims: [
                .init(kind: .claude, shimInstalled: true, realBinary: "/Users/ada/.local/bin/claude"),
                .init(kind: .codex, shimInstalled: true, realBinary: "/opt/homebrew/bin/codex"),
            ],
            rcFiles: [
                .init(path: "/Users/ada/.zshrc", state: .last),
                .init(path: "/Users/ada/.bashrc", state: .absent),
            ]
        )
        let sampleDoctor: [DoctorFinding] = [
            DoctorFinding(level: .ok, message: "no problems found"),
            DoctorFinding(level: .warn, message: "Claude Code work: the sign-in runs out in 3 day(s) unless it is used"),
            DoctorFinding(level: .note, message: "/Users/ada/.bashrc: no Switcher PATH line"),
        ]

        return [
            Fixture(name: "00-overview", model: model(boards(), sandboxes: sampleSandboxes, selected: .overview, cli: tight)),
            Fixture(name: "00-search", model: model(boards(), selected: .overview, cli: cli()), staged: MenuView.Staged(search: "work")),
            Fixture(name: "01-claude", model: model(boards(), cli: cli())),
            Fixture(name: "02-antigravity", model: model(boards(), sandboxes: sampleSandboxes, selected: .antigravity, cli: cli())),
            Fixture(name: "03-ccsame-offer", model: model(boards(), ccSame: found)),
            Fixture(name: "04-ccsame-running", model: model(boards(), ccSame: foundRunning)),
            Fixture(name: "05-switching-asked", model: model(boards(), job: SwitchJob(
                provider: .claude, target: grace, targetLabel: "grace@hopper.work", phase: .quitting(app: "Claude", waited: 8)))),
            Fixture(name: "06-switching-opening", model: model(boards(), job: SwitchJob(
                provider: .claude, target: grace, targetLabel: "grace@hopper.work", phase: .opening(app: "Claude")))),
            Fixture(name: "07-adding", model: model(boards(), job: SwitchJob(
                provider: .claude, target: nil, targetLabel: nil, phase: .swapping))),
            Fixture(name: "08-error", model: model(boards(), banner: Banner(
                kind: .error, text: "Claude did not quit, so nothing was changed. Quit it yourself, then switch again."))),
            Fixture(name: "09-success", model: model(boards(), banner: Banner(
                kind: .success, text: L.switched("Claude", "work")))),
            Fixture(name: "10-states-hover", model: model(boards(claude: edgeRows, claudeRunning: false, interrupted: true)),
                    staged: MenuView.Staged(hover: grace)),
            Fixture(name: "11-remove-confirm", model: model(boards()), staged: MenuView.Staged(confirmRemove: kat)),
            Fixture(name: "11b-rename", model: model(boards()), staged: MenuView.Staged(rename: grace)),
            Fixture(name: "12-add-confirm", model: model(boards()), staged: MenuView.Staged(confirmAdd: true)),
            Fixture(name: "13-not-installed", model: model(boards(antigravityInstalled: false), selected: .antigravity)),

            Fixture(name: "14-cli-claude", model: model(boards(), selected: .claudeCode, cli: cli())),
            Fixture(name: "15-cli-not-installed", model: model(boards(), selected: .claudeCode, cli: cli(installed: false))),
            Fixture(name: "16-cli-codex", model: model(boards(), selected: .codex, cli: cli())),
            Fixture(name: "17-cli-add", model: model(boards(), selected: .claudeCode, cli: cli(renew: true), cliJustInstalled: true),
                    staged: MenuView.Staged(hover: "claude:work", addingCLI: .claude)),
            Fixture(name: "17b-cli-rename", model: model(boards(), selected: .claudeCode, cli: cli()),
                    staged: MenuView.Staged(rename: "claude:work")),
            Fixture(name: "17c-cli-remove", model: model(boards(), selected: .claudeCode, cli: cli()),
                    staged: MenuView.Staged(confirmRemove: "claude:work")),
            Fixture(name: "18-cli-headroom", model: model(boards(), selected: .claudeCode, cli: tight)),
            Fixture(name: "18b-remaining-mode", model: model(boards(), selected: .claudeCode, cli: tight, quotaMode: .remaining)),
            Fixture(name: "19-privacy", model: model(boards(), selected: .overview, cli: cli(), hideEmails: true)),

            Fixture(name: "20-settings-general", model: model(boards(), cli: cli()), settings: .general, page: .init(openAtLogin: true)),
            Fixture(name: "20-settings-general-meter", model: model(boards(), cli: tight, menuBarStyle: .barsPercent, globalHotkey: .optionShiftS),
                    settings: .general, page: .init(openAtLogin: true)),
            Fixture(name: "21-settings-accounts", model: model(boards(claude: edgeRows), cli: cli()), settings: .accounts,
                    page: .init(hover: AccountsSettings.key(.claude, grace))),
            Fixture(name: "22-settings-accounts-ccsame", model: model(boards(), ccSame: found), settings: .accounts),
            Fixture(name: "23-settings-accounts-remove", model: model(boards(antigravityInstalled: false)), settings: .accounts,
                    page: .init(confirmRemove: AccountsSettings.key(.claude, kat))),
            Fixture(name: "23b-settings-accounts-rename", model: model(boards()), settings: .accounts,
                    page: .init(rename: AccountsSettings.key(.claude, grace))),
            Fixture(name: "24-settings-terminal-doctor",
                    model: model(boards(), cli: cli(), terminalStatus: sampleTerminal, doctorFindings: sampleDoctor),
                    settings: .terminal),
            Fixture(name: "27-settings-about", model: model(boards()), settings: .about),
            Fixture(name: "27b-settings-about-update",
                    model: model(boards(), updateResult: .updateAvailable(
                        current: "1.0.0",
                        release: ReleaseInfo(tagName: "v1.1.0", name: "Switcher 1.1.0", htmlURL: URL(string: "https://github.com/raydocs/switcher/releases/tag/v1.1.0")!)
                    )),
                    settings: .about),
        ]
    }
}

/// The Settings window as the system would frame it: a title bar and the toolbar tabs over the page.
private struct SettingsWindowStandIn: View {
    let model: AppModel
    let tab: SettingsTab
    let staged: SettingsPage.Staged

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                HStack(spacing: 8) {
                    ForEach([Color.red, .yellow, .green], id: \.self) { color in
                        Circle().fill(color.opacity(0.85)).frame(width: 12, height: 12)
                    }
                    Spacer()
                }
                .padding(.leading, 13)
                Text(tab.title)
                    .font(.headline)
            }
            .frame(height: 30)
            HStack(spacing: 2) {
                ForEach(SettingsTab.allCases) { t in
                    VStack(spacing: 3) {
                        Image(systemName: t.symbol)
                            .font(.title3)
                            .frame(height: 22)
                        Text(t.title)
                            .font(.caption)
                    }
                    .foregroundStyle(t == tab ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                    .frame(minWidth: 60)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 5)
                    .background(t == tab ? Fill.card : Color.clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
            }
            .padding(.bottom, 8)
            Divider()
            SettingsPage(model: model, tab: tab, staged: staged)
        }
    }
}

/// Made-up accounts, usage and quota for the fixtures.
@MainActor
struct Make {
    func claude(_ number: Int, _ id: String, _ email: String, alias: String? = nil, current: Bool = false, canSwitch: Bool = true,
                sitsOut: Bool = false, expired: Bool = false, savedDaysAgo: Double? = nil,
                usage numbers: (five: Int?, week: Int?, minutesAgo: Double)?) -> AccountRow {
        AccountRow(
            slot: Slot(number: number, account: id, email: email, alias: alias, disabled: sitsOut),
            isCurrent: current, canSwitch: canSwitch || current,
            setAsideAt: savedDaysAgo.map { Date().addingTimeInterval(-$0 * 86400) }, probablyExpired: expired,
            usage: numbers.map { PlanUsage(fiveHour: $0.five, weekly: $0.week, sampledAt: Date().addingTimeInterval(-$0.minutesAgo * 60)) })
    }

    func antigravity(_ number: Int, _ email: String, alias: String? = nil, current: Bool = false, quota: AntigravityQuota?) -> AccountRow {
        AccountRow(
            slot: Slot(number: number, account: email, email: email, alias: alias), isCurrent: current, canSwitch: true,
            setAsideAt: current ? nil : Date().addingTimeInterval(-9 * 86400), quota: quota)
    }

    func cli(_ kind: CLIKind, _ number: Int, _ name: String, _ email: String?, alias: String? = nil, plan: String? = nil, active: Bool = false,
             signedIn: Bool = true, goodDays: Double? = nil,
             usage: (five: Double, week: Double, resetHours: Double, minutesAgo: Double)?, error: CLIQuotaError? = nil,
             scoped: (String, Double)? = nil, weekResetHours: Double = 90) -> CLIRow {
        let profile = CLIProfile(kind: kind, name: name,
                                 path: name == "default" ? "/Users/ada/\(kind.defaultFolderName)" : "/Users/ada/\(kind.profilesFolderName)/\(name)",
                                 isDefault: name == "default")
        let quota = usage.map { u in
            CLIQuota(windows: [
                CLIQuotaWindow(label: "5h", usedPercent: u.five, resetsAt: Date().addingTimeInterval(u.resetHours * 3600)),
                CLIQuotaWindow(label: "week", usedPercent: u.week, resetsAt: Date().addingTimeInterval(weekResetHours * 3600)),
            ] + (scoped.map { [CLIQuotaWindow(label: $0.0, usedPercent: $0.1, resetsAt: Date().addingTimeInterval(weekResetHours * 3600))] } ?? []),
            source: "fixture", observedAt: Date().addingTimeInterval(-u.minutesAgo * 60), plan: plan)
        }
        return CLIRow(
            kind: kind, number: number, name: name, alias: alias, isDefault: name == "default", isActive: active, email: email, plan: plan,
            signIn: signedIn ? .good(until: goodDays.map { Date().addingTimeInterval($0 * 86400) }) : .out,
            loginCommand: kind.loginCommand(profile),
            quota: quota,
            quotaError: error,
            headroom: CLIUsage.headroom(quota, signedIn: signedIn, now: Date(), lastActivity: nil))
    }

    func quota(plan: String, gemini: (Int, Int), claude: (Int, Int), argon: Int, resetHours: Double, minutesAgo: Double, problem: String? = nil) -> AntigravityQuota {
        func make(_ pool: QuotaBucket.Pool, _ used: Int, _ hours: Double) -> QuotaBucket {
            QuotaBucket(pool: pool, used: used, resetsAt: Date().addingTimeInterval(hours * 3600))
        }
        return AntigravityQuota(
            plan: plan,
            buckets: [
                make(.gemini5h, gemini.0, resetHours), make(.geminiWeekly, gemini.1, 90),
                make(.claude5h, claude.0, resetHours + 1), make(.claudeWeekly, claude.1, 90),
                make(.argonWeekly, argon, 90),
            ],
            fetchedAt: Date().addingTimeInterval(-minutesAgo * 60), problem: problem)
    }
}
