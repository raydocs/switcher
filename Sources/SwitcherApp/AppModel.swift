import AppKit
import ServiceManagement
import Foundation
import Observation
import SwitcherCore

/// What a switch in progress is doing, for the progress view.
enum SwitchPhase: Equatable {
    case quitting(app: String, waited: Int)
    case swapping
    case opening(app: String)
}

struct SwitchJob: Equatable {
    var provider: ProviderID
    /// nil: adding an account (the app opens signed out).
    var target: String?
    var targetLabel: String?
    var phase: SwitchPhase
}

struct Banner: Equatable, Identifiable {
    enum Kind { case success, error, info }
    var id = UUID()
    var kind: Kind
    var text: String
}

/// Desktop apps and terminal CLIs managed by the menu.
enum ToolID: String, CaseIterable, Identifiable, Hashable, Sendable {
    case claude
    case antigravity
    case claudeCode
    case codex
    case agy

    var id: String { rawValue }

    var desktopProvider: ProviderID? {
        switch self {
        case .claude: .claude
        case .antigravity: .antigravity
        case .claudeCode, .codex, .agy: nil
        }
    }

    var cliKind: CLIKind? {
        switch self {
        case .claudeCode: .claude
        case .codex: .codex
        case .agy: .agy
        case .claude, .antigravity: nil
        }
    }

    var displayName: String {
        switch self {
        case .claude: ProviderID.claude.displayName
        case .antigravity: ProviderID.antigravity.displayName
        case .claudeCode: CLIKind.claude.displayName
        case .codex: CLIKind.codex.displayName
        case .agy: CLIKind.agy.displayName
        }
    }

    var symbol: String {
        switch self {
        case .claude: ProviderID.claude.symbol
        case .antigravity: ProviderID.antigravity.symbol
        case .claudeCode: "terminal"
        case .codex: "chevron.right.square"
        case .agy: "terminal.fill"
        }
    }
}

/// Unified top tabs in the popover: Overview plus each visible desktop or CLI tool.
enum MenuTab: String, CaseIterable, Identifiable, Hashable, Sendable {
    case overview
    case claude
    case antigravity
    case claudeCode
    case codex
    case agy

    var id: String { rawValue }

    var tool: ToolID? {
        switch self {
        case .overview: nil
        case .claude: .claude
        case .antigravity: .antigravity
        case .claudeCode: .claudeCode
        case .codex: .codex
        case .agy: .agy
        }
    }

    init(_ tool: ToolID) {
        switch tool {
        case .claude: self = .claude
        case .antigravity: self = .antigravity
        case .claudeCode: self = .claudeCode
        case .codex: self = .codex
        case .agy: self = .agy
        }
    }

    init(_ provider: ProviderID) {
        switch provider {
        case .claude: self = .claude
        case .antigravity: self = .antigravity
        }
    }

    init(_ kind: CLIKind) {
        switch kind {
        case .claude: self = .claudeCode
        case .codex: self = .codex
        case .agy: self = .agy
        }
    }

    var title: String {
        switch self {
        case .overview: L.t("Overview", "概览")
        case .claude: "Claude"
        case .antigravity: "Antigravity"
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .agy: "agy"
        }
    }

    var symbol: String {
        switch self {
        case .overview: "square.grid.2x2"
        case .claude: ToolID.claude.symbol
        case .antigravity: ToolID.antigravity.symbol
        case .claudeCode: ToolID.claudeCode.symbol
        case .codex: ToolID.codex.symbol
        case .agy: ToolID.agy.symbol
        }
    }
}

/// Snapshot of shell shims and rc files for Settings → Terminal & Doctor.
struct TerminalSetupStatus: Equatable, Sendable {
    struct ShimInfo: Equatable, Sendable, Identifiable {
        var kind: CLIKind
        var shimInstalled: Bool
        var realBinary: String?
        var id: String { kind.rawValue }
    }

    struct RCInfo: Equatable, Sendable, Identifiable {
        var path: String
        var state: CLIShim.RCState
        var id: String { path }
    }

    var shims: [ShimInfo]
    var rcFiles: [RCInfo]
}

/// Counter shared with `AppModel.queue` so CLI state reads never overwrite newer ones out of order.
private final class CLISeqBox: @unchecked Sendable {
    private let lock = NSLock()
    private var current: UInt64 = 0
    func next() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        current &+= 1
        return current
    }
}

/// The app's state over SwitcherCore. Every call into the core that can block (quitting an app,
/// moving files, the keychain) runs off the main thread; results come back here.
@MainActor
@Observable
final class AppModel {
    static let hideEmailsKey = "hideEmails"
    static let selectedTabKey = "selectedMenuTab"
    static let hiddenToolsKey = "hiddenTools"

    private(set) var archive = ProfileArchive()
    private(set) var favorites = Set<String>()
    private(set) var profileGroups = [String: String]()
    private(set) var lastChosen = [String: Date]()
    private(set) var allBoards: [AppBoard] = []
    var boards: [AppBoard] {
        guard !archive.keys.isEmpty else { return allBoards }
        return allBoards.map { board in
            var visible = board
            visible.rows.removeAll { archive.contains($0.slot.archiveKey(board.provider), current: $0.isCurrent) }
            return visible
        }
    }
    /// Parallel Antigravity sandboxes (independent App windows & concurrent `agy` CLI profiles).
    private(set) var sandboxes: [AntigravitySandbox] = []
    /// Names of sandboxes currently launching, stopping, or healing.
    private(set) var sandboxBusy: Set<String> = []
    private var switchJob: SwitchJob?
    private(set) var job: SwitchJob? {
        get {
            var value = switchJob
            if let label = value?.targetLabel { value?.targetLabel = visibleText(label) }
            return value
        }
        set { switchJob = newValue }
    }
    private(set) var ccSame: CCSameImport.Found?
    /// Claude Code, Codex and Antigravity CLI in the terminal: their accounts, apart from the desktop apps.
    private(set) var allCLIBoards: [CLIBoard] = []
    var cliBoards: [CLIBoard] {
        guard !archive.keys.isEmpty else { return allCLIBoards }
        return allCLIBoards.map { board in
            var visible = board
            visible.rows.removeAll { archive.contains($0.archiveKey, current: $0.isActive) }
            for i in visible.rows.indices { visible.rows[i].isBest = false }
            visible.rows = CLIBoard.markingBest(visible.rows)
            return visible
        }
    }
    /// The CLIs whose usage is being read, and the accounts whose sign-in is being renewed or removed.
    private(set) var cliReading: Set<CLIKind> = []
    private(set) var cliRenewing: Set<String> = []
    private(set) var cliRemoving: Set<String> = []
    /// Reserved synchronously before `addCLIAccount` hops to `queue`, closing the double-click gap.
    private(set) var cliStarting: Set<CLIKind> = []
    /// A sign-in running in the background (the browser is open), per CLI: the account's name.
    private(set) var cliSigningIn: [CLIKind: String] = [:]
    /// True while the running sign-in is for a brand-new folder (`addCLIAccount`), hidden until done.
    private(set) var cliSignInCreatedNow: Set<CLIKind> = []
    /// True while the background sign-in process is still live and can be handed off to Terminal.
    private(set) var cliCanHandoff: Set<CLIKind> = []
    /// The authorization address printed or intercepted for the sign-in that is running,
    /// whether Switcher already copied it, and whether an agy code was submitted.
    private(set) var cliAuthURL: [CLIKind: URL] = [:]
    private(set) var cliAuthURLAutoCopied: Set<CLIKind> = []
    private(set) var cliAuthCodeSent: Set<CLIKind> = []
    /// True once "Install" has run here: what is left is to open a new terminal.
    private(set) var cliJustInstalled = false
    private(set) var readingQuotas = false
    static let notifyQuotaWarningKey = "notifyQuotaWarning"
    static let notifyQuotaResetKey = "notifyQuotaReset"
    static let notifySignInExpiryKey = "notifySignInExpiry"

    /// Terminal setup and Doctor results for Settings → Terminal & Doctor.
    private(set) var terminalStatus: TerminalSetupStatus?
    private(set) var doctorFindings: [DoctorFinding] = []
    private(set) var runningDoctor = false
    private(set) var doctorLastRun: Date?
    /// Manual GitHub Release update check state in Settings → About.
    private(set) var checkingUpdate = false
    private(set) var updateResult: UpdateCheckResult?
    private var message: Banner?
    var banner: Banner? {
        get {
            guard var result = message else { return nil }
            result.text = visibleText(result.text)
            return result
        }
        set { message = newValue }
    }
    /// The active tab in the unified popover switcher.
    var selectedTab: MenuTab = .claude {
        didSet {
            guard oldValue != selectedTab, !isPreview else { return }
            UserDefaults.standard.set(selectedTab.rawValue, forKey: Self.selectedTabKey)
            if let kind = selectedTab.tool?.cliKind {
                loadCLIQuota(kind)
            }
        }
    }
    /// Display language preference, synced with `UserDefaults.standard` and observed by views.
    var language: AppLanguage = .system {
        didSet {
            guard oldValue != language, !isPreview else { return }
            UserDefaults.standard.set(language.rawValue, forKey: L10n.settingKey)
        }
    }
    /// Privacy mode: masks email addresses in the UI for screenshots and screen sharing.
    var hideEmails: Bool = false {
        didSet {
            guard oldValue != hideEmails, !isPreview else { return }
            UserDefaults.standard.set(hideEmails, forKey: Self.hideEmailsKey)
        }
    }
    /// Whether quota meters display used % or remaining %.
    var quotaDisplayMode: QuotaDisplayMode = .used {
        didSet {
            guard oldValue != quotaDisplayMode, !isPreview else { return }
            UserDefaults.standard.set(quotaDisplayMode.rawValue, forKey: QuotaDisplayMode.settingKey)
        }
    }
    /// How the menu bar icon renders: classic icon, dual bars, or dual bars + compact percentage.
    var menuBarStyle: MenuBarStyle = .bars {
        didSet {
            guard oldValue != menuBarStyle, !isPreview else { return }
            UserDefaults.standard.set(menuBarStyle.rawValue, forKey: MenuBarStyle.settingKey)
            UserDefaults.standard.set(menuBarStyle != .icon, forKey: MenuBarLabel.settingKey)
        }
    }
    /// Which tool drives the menu bar meter (Auto across Antigravity + Claude Code + Codex, or pinned).
    var menuBarSource: MenuBarSource = .auto {
        didSet {
            guard oldValue != menuBarSource, !isPreview else { return }
            UserDefaults.standard.set(menuBarSource.rawValue, forKey: MenuBarSource.settingKey)
        }
    }
    /// Proactive local notifications (only delivered inside a `.app` bundle).
    var notifyQuotaWarning: Bool = true {
        didSet {
            guard oldValue != notifyQuotaWarning, !isPreview else { return }
            UserDefaults.standard.set(notifyQuotaWarning, forKey: Self.notifyQuotaWarningKey)
            if notifyQuotaWarning { NotificationBridge.requestAuthorizationIfNeeded() }
        }
    }
    var notifyQuotaReset: Bool = true {
        didSet {
            guard oldValue != notifyQuotaReset, !isPreview else { return }
            UserDefaults.standard.set(notifyQuotaReset, forKey: Self.notifyQuotaResetKey)
            if notifyQuotaReset { NotificationBridge.requestAuthorizationIfNeeded() }
        }
    }
    var notifySignInExpiry: Bool = true {
        didSet {
            guard oldValue != notifySignInExpiry, !isPreview else { return }
            UserDefaults.standard.set(notifySignInExpiry, forKey: Self.notifySignInExpiryKey)
            if notifySignInExpiry { NotificationBridge.requestAuthorizationIfNeeded() }
        }
    }
    /// Global hotkey to summon/dismiss the popover from any app (Carbon, zero Accessibility needed).
    var globalHotkey: GlobalHotkeyPreset = .off {
        didSet {
            guard oldValue != globalHotkey, !isPreview else { return }
            UserDefaults.standard.set(globalHotkey.rawValue, forKey: GlobalHotkeyPreset.settingKey)
            hotkeyController.apply(globalHotkey)
        }
    }
    /// Tools explicitly hidden from the popover tab bar by the user.
    var hiddenTools: Set<ToolID> = [] {
        didSet {
            guard oldValue != hiddenTools, !isPreview else { return }
            let raw = ToolID.allCases.filter(hiddenTools.contains).map(\.rawValue).joined(separator: ",")
            UserDefaults.standard.set(raw, forKey: Self.hiddenToolsKey)
        }
    }

    private struct PendingQuotaRequest {
        var force: Bool
        var respectRateLimit: Bool
        var names: Set<String>?
    }

    @ObservationIgnored let board: Switchboard
    @ObservationIgnored private let queue = DispatchQueue(label: "switcher.core", qos: .userInitiated)
    @ObservationIgnored private let cliSeqBox = CLISeqBox()
    @ObservationIgnored private var appliedCLISeq: UInt64 = 0
    @ObservationIgnored private var cancel: CancelToken?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private(set) var isPreview = false
    @ObservationIgnored private let cli: CLIProfiles
    @ObservationIgnored private let cliKeychain: CLIKeychain
    @ObservationIgnored private var cliQuotaErrors: [String: CLIQuotaError] = [:]
    @ObservationIgnored private var cliErrorContext: [String: (accountKey: String?, fingerprint: String?)] = [:]
    @ObservationIgnored private var cliQuotaGen: [String: UInt64] = [:]
    @ObservationIgnored private var cliPendingQuota: [CLIKind: PendingQuotaRequest] = [:]
    @ObservationIgnored private var cliSignInTokens: [CLIKind: UUID] = [:]
    @ObservationIgnored private var cliLoginRuns: [CLIKind: CLILoginRun] = [:]
    @ObservationIgnored private var cliCancelled: Set<CLIKind> = []
    /// Per account id: when its usage was last read (or tried) and how many reads in a row failed.
    @ObservationIgnored private var cliAttempt: [String: Date] = [:]
    @ObservationIgnored private var cliFailures: [String: Int] = [:]
    /// A sign-in moved to Terminal: the account and its command, opened once the background run ends.
    @ObservationIgnored private var cliHandoff: [CLIKind: (name: String, command: String)] = [:]
    @ObservationIgnored private var usageScheduler: NSBackgroundActivityScheduler?
    @ObservationIgnored private var screensAsleep = false
    @ObservationIgnored private let hotkeyController = GlobalHotkeyController()

    /// Fixed data for previews and screenshots: touches nothing on disk.
    init(preview boards: [AppBoard], sandboxes: [AntigravitySandbox] = [], ccSame: CCSameImport.Found? = nil, job: SwitchJob? = nil, banner: Banner? = nil,
         cli cliBoards: [CLIBoard] = [], cliJustInstalled: Bool = false, hideEmails: Bool = false,
         selectedTab: MenuTab = .claude, quotaDisplayMode: QuotaDisplayMode = .used,
         menuBarStyle: MenuBarStyle = .bars, menuBarSource: MenuBarSource = .auto,
         globalHotkey: GlobalHotkeyPreset = .off, updateResult: UpdateCheckResult? = nil,
         hiddenTools: Set<ToolID> = [], terminalStatus: TerminalSetupStatus? = nil,
         doctorFindings: [DoctorFinding] = []) {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("switcher-preview", isDirectory: true)
        let env = Env(home: home)
        self.cli = CLIProfiles(env: CLIEnv(home: home.path))
        self.cliKeychain = MemoryCLIKeychain()
        self.allCLIBoards = cliBoards
        self.cliJustInstalled = cliJustInstalled
        self.board = Switchboard(
            env: env,
            claude: .claude(env: env, app: FakeApp(), keychain: MemorySecrets()),
            antigravity: .antigravity(env: env, app: FakeApp(), keychain: MemorySecrets()),
            sandboxes: AntigravitySandboxes(env: env, processControl: FakeSandboxProcessControl())
        )
        self.allBoards = boards
        self.sandboxes = sandboxes
        self.ccSame = ccSame
        self.switchJob = job
        self.message = banner
        self.isPreview = true
        self.language = L10n.language
        self.hideEmails = hideEmails
        self.quotaDisplayMode = quotaDisplayMode
        self.menuBarStyle = menuBarStyle
        self.menuBarSource = menuBarSource
        self.globalHotkey = globalHotkey
        self.updateResult = updateResult
        self.hiddenTools = hiddenTools
        self.selectedTab = selectedTab
        self.terminalStatus = terminalStatus
        self.doctorFindings = doctorFindings
        if !doctorFindings.isEmpty { self.doctorLastRun = Date() }
    }

    init(board: Switchboard = Switchboard()) {
        self.board = board
        self.cli = CLIProfiles(env: .live)
        self.cliKeychain = LiveCLIKeychain()
        self.language = L10n.language
        let defaults = UserDefaults.standard
        self.archive = ProfileArchive(keys: Set(defaults.stringArray(forKey: "archivedProfiles") ?? []))
        self.favorites = Set(defaults.stringArray(forKey: "favoriteProfiles") ?? [])
        self.profileGroups = defaults.dictionary(forKey: "profileGroups") as? [String: String] ?? [:]
        self.lastChosen = defaults.dictionary(forKey: "lastChosen") as? [String: Date] ?? [:]
        self.hideEmails = defaults.bool(forKey: Self.hideEmailsKey)
        if let raw = defaults.string(forKey: QuotaDisplayMode.settingKey),
           let mode = QuotaDisplayMode(rawValue: raw) {
            self.quotaDisplayMode = mode
        }
        if let raw = defaults.string(forKey: MenuBarStyle.settingKey),
           let style = MenuBarStyle(rawValue: raw) {
            self.menuBarStyle = style
        } else if defaults.object(forKey: MenuBarLabel.settingKey) != nil {
            self.menuBarStyle = defaults.bool(forKey: MenuBarLabel.settingKey) ? .bars : .icon
        }
        if let raw = defaults.string(forKey: MenuBarSource.settingKey),
           let source = MenuBarSource(rawValue: raw) {
            self.menuBarSource = source
        }
        if defaults.object(forKey: Self.notifyQuotaWarningKey) != nil {
            self.notifyQuotaWarning = defaults.bool(forKey: Self.notifyQuotaWarningKey)
        }
        if defaults.object(forKey: Self.notifyQuotaResetKey) != nil {
            self.notifyQuotaReset = defaults.bool(forKey: Self.notifyQuotaResetKey)
        }
        if defaults.object(forKey: Self.notifySignInExpiryKey) != nil {
            self.notifySignInExpiry = defaults.bool(forKey: Self.notifySignInExpiryKey)
        }
        if let raw = defaults.string(forKey: GlobalHotkeyPreset.settingKey),
           let preset = GlobalHotkeyPreset(rawValue: raw) {
            self.globalHotkey = preset
        }
        if let raw = defaults.string(forKey: Self.hiddenToolsKey) {
            self.hiddenTools = Set(raw.split(separator: ",").compactMap { ToolID(rawValue: String($0)) })
        }
        if let raw = defaults.string(forKey: Self.selectedTabKey),
           let tab = MenuTab(rawValue: raw) {
            self.selectedTab = tab
        }
        if self.globalHotkey != .off {
            self.hotkeyController.apply(self.globalHotkey)
        }
        if self.notifyQuotaWarning || self.notifyQuotaReset || self.notifySignInExpiry {
            NotificationBridge.requestAuthorizationIfNeeded()
        }
        queue.async { board.recoverIfIdle() }
        refresh()
        refreshCLI()
        startUsageRefresh()
    }

    @ObservationIgnored private var surfacesShown = 0

    /// The menu or the Settings window opened: re-read now, and every 15 seconds while one is open.
    /// While both are closed nothing shows the apps' state, so nothing re-reads it (the timer scans
    /// every process, so it is not left running for nobody).
    func surfaceAppeared() {
        surfacesShown += 1
        refresh()
        guard timer == nil, !isPreview else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        // Let the system fold this wake-up into others.
        timer?.tolerance = 5
    }

    func surfaceDisappeared() {
        surfacesShown = max(0, surfacesShown - 1)
        guard surfacesShown == 0 else { return }
        timer?.invalidate()
        timer = nil
    }

    /// Keep the active CLI accounts' usage current while the menu is closed, at the least cost:
    /// the system schedules the check (it defers it on battery, when hot or busy), the check itself
    /// is a few `stat`s, and a read (a request, or a `codex app-server` process) happens only when
    /// `CLIRefreshPlan` says the numbers can have changed. Nothing runs while the screens sleep.
    private func startUsageRefresh() {
        let scheduler = NSBackgroundActivityScheduler(identifier: "dev.switcher.app.cli-usage")
        scheduler.repeats = true
        scheduler.interval = CLIRefreshPlan.minSpacing
        scheduler.tolerance = CLIRefreshPlan.minSpacing / 2
        scheduler.qualityOfService = .utility
        scheduler.schedule { [weak self] done in
            Task { @MainActor in self?.backgroundUsageCheck() }
            done(.finished)
        }
        usageScheduler = scheduler
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.screensAsleep = true }
        }
        center.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.screensAsleep = false }
        }
    }

    private func backgroundUsageCheck() {
        if isPreview || screensAsleep || cliBoards.isEmpty { return }
        let cli = self.cli, boards = allCLIBoards, attempts = cliAttempt, failures = cliFailures
        let visibleIDs = Set(cliBoards.flatMap(\.rows).map(\.id))
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        DispatchQueue.global(qos: .utility).async {
            let now = Date()
            let cache = CLIQuotaCache(env: cli.env)
            var needsBoardRefresh = false
            var due: [(CLIKind, [String])] = []
            for b in boards where b.commandFound {
                let listed = cli.list(b.kind)
                let activePath = cli.active(b.kind).path
                let activity = CLIUsage.lastActivity(b.kind, env: cli.env, now: now)
                let switchedAt = CLIUsage.pointerChangedAt(b.kind, env: cli.env)
                let byName = Dictionary(b.rows.map { ($0.name, $0) }) { a, _ in a }
                if listed.map(\.name) != b.rows.map(\.name) || listed.first(where: { $0.path == activePath })?.name != b.active?.name {
                    needsBoardRefresh = true
                }
                var activeStatus: CLIHeadroom.Status = .unknown
                let states = listed.compactMap { p -> CLIRefreshState? in
                    let isActive = p.path == activePath
                    guard isActive || visibleIDs.contains(p.id) else { return nil }
                    let known = byName[p.name]
                    let signedIn: Bool
                    if p.kind == .codex || (p.kind == .agy && !p.isDefault) {
                        let s = cli.signIn(p, keychain: MemoryCLIKeychain())
                        if s.state == .signedIn {
                            signedIn = s.refreshExpiresAt.map { $0 > now } ?? true
                        } else if p.kind == .codex, s.state == .signedOut,
                                  !FileManager.default.fileExists(atPath: p.path + "/auth.json") {
                            signedIn = known?.signIn.isGood(at: now) ?? false
                        } else {
                            signedIn = false
                        }
                    } else {
                        signedIn = known?.signIn.isGood(at: now) ?? false
                    }
                    let accountKey = known?.accountKey ?? cli.identity(p)?.accountKey
                    let quota = signedIn ? cache.quota(for: p, accountKey: accountKey) : nil
                    let head = CLIUsage.headroom(quota, signedIn: signedIn, now: now, lastActivity: activity,
                                                 isActive: isActive, switchedAt: switchedAt)
                    if isActive { activeStatus = head.status }
                    return CLIRefreshState(id: p.id, isActive: isActive, signedIn: signedIn,
                                           observedAt: quota?.observedAt, lastAttempt: attempts[p.id],
                                           failures: failures[p.id] ?? 0,
                                           crossedResetAt: CLIRefreshPlan.crossedReset(in: quota, now: now))
                }
                let ids = Set(CLIRefreshPlan.due(states, activeStatus: activeStatus,
                                                 lastActivity: activity, lowPower: lowPower, now: now))
                let names = listed.filter { ids.contains($0.id) }.map(\.name)
                if !names.isEmpty { due.append((b.kind, names)) }
            }
            let plan = due
            let shouldRefresh = needsBoardRefresh
            Task { @MainActor in
                if shouldRefresh { self.refreshCLI() }
                for (kind, names) in plan { self.loadCLIQuota(kind, only: names) }
            }
        }
    }

    func board(_ p: ProviderID) -> AppBoard? { boards.first { $0.provider == p } }

    var isBusy: Bool { job != nil }
    var isRefreshing: Bool { readingQuotas || !cliReading.isEmpty }

    // MARK: Visible tools & unified tab navigation

    func isToolVisible(_ tool: ToolID) -> Bool {
        if hiddenTools.contains(tool) { return false }
        if let kind = tool.cliKind {
            return cliBoard(kind).map { !$0.isAbsent } ?? false
        }
        return true
    }

    var visibleTools: [ToolID] {
        let shown = ToolID.allCases.filter(isToolVisible)
        return shown.isEmpty ? [.claude] : shown
    }

    var visibleTabs: [MenuTab] {
        let tools = visibleTools
        return tools.count > 1 ? ([.overview] + tools.map(MenuTab.init)) : tools.map(MenuTab.init)
    }

    /// Ensures `selectedTab` always refers to a currently visible tab.
    var activeTab: MenuTab {
        let tabs = visibleTabs
        if tabs.contains(selectedTab) { return selectedTab }
        return tabs.first ?? .claude
    }

    func toggleToolVisibility(_ tool: ToolID, visible: Bool) {
        if visible {
            hiddenTools.remove(tool)
        } else {
            let currentlyVisible = ToolID.allCases.filter { !hiddenTools.contains($0) && ($0.cliKind == nil || (cliBoard($0.cliKind!).map { !$0.isAbsent } ?? false)) }
            guard currentlyVisible.count > 1 else { return }
            hiddenTools.insert(tool)
            if selectedTab.tool == tool {
                selectedTab = visibleTabs.first ?? .claude
            }
        }
    }

    func stepTab(delta: Int) {
        let tabs = visibleTabs
        guard tabs.count > 1, let idx = tabs.firstIndex(of: activeTab) else { return }
        let next = (idx + delta % tabs.count + tabs.count) % tabs.count
        selectedTab = tabs[next]
    }

    /// The Antigravity account with the most remaining room when the active account is low or exhausted.
    var bestAntigravityAccount: String? {
        guard let board = board(.antigravity),
              let current = board.currentRow?.quota else { return nil }
        let status = current.status()
        guard status == .low || status == .out else { return nil }
        let others = board.rows.filter { !$0.isCurrent && $0.canSwitch && !$0.slot.disabled }
        return AntigravityQuota.bestAccount(others.map { ($0.id, $0.quota) })
    }

    /// Reference usage from a signed-in Claude Code CLI account sharing the exact same email (within 2h).
    func matchingCLIQuota(forDesktopEmail email: String?) -> CLIQuota? {
        guard let email = email?.lowercased(), !email.isEmpty,
              let claudeCLI = cliBoard(.claude) else { return nil }
        let now = Date()
        for row in claudeCLI.rows where row.signIn.isGood {
            guard row.email?.lowercased() == email,
                  let quota = row.quota,
                  !quota.windows.isEmpty,
                  now.timeIntervalSince(quota.observedAt) < 2 * 3600 else { continue }
            return quota
        }
        return nil
    }

    // MARK: Display helpers (aliases & privacy mode)

    func visibleText(_ text: String) -> String {
        hideEmails && text.contains("@") ? Privacy.redactDiagnostic(text, home: "") : text
    }

    func displayEmail(_ email: String?) -> String? {
        Privacy.displayEmail(email, masked: hideEmails)
    }

    func displayLabel(_ slot: Slot) -> (title: String, subtitle: String?) {
        if let alias = slot.alias, !alias.isEmpty {
            return (visibleText(alias), displayEmail(slot.email))
        }
        if let email = displayEmail(slot.email) {
            return (email, nil)
        }
        return (slot.label, nil)
    }

    func displayTabLabel(_ slot: Slot) -> String {
        displayLabel(slot).title
    }

    func displayCLILabel(_ row: CLIRow) -> (title: String, subtitle: String?) {
        let folderTag = row.isDefault ? L.t("default", "默认") : row.name
        let shownEmail = displayEmail(row.email)
        if let alias = row.alias, !alias.isEmpty {
            let showFolder = alias.lowercased() != row.name.lowercased() && (!row.isDefault || alias.lowercased() != folderTag.lowercased())
            if let shownEmail {
                return (visibleText(alias), showFolder ? "\(shownEmail) · \(folderTag)" : shownEmail)
            }
            return (visibleText(alias), showFolder ? folderTag : nil)
        }
        if let shownEmail {
            return (shownEmail, folderTag)
        }
        return (row.name, nil)
    }

    func displayCLIActiveLabel(_ row: CLIRow) -> String {
        displayCLILabel(row).title
    }

    var runningSandboxCount: Int { sandboxes.filter(\.running).count }

    func displaySandboxLabel(_ sandbox: AntigravitySandbox) -> (title: String, subtitle: String?) {
        let shownEmail = displayEmail(sandbox.email)
        if let alias = sandbox.alias, !alias.isEmpty {
            let showFolder = alias.lowercased() != sandbox.name.lowercased()
            if let shownEmail {
                return (alias, showFolder ? "\(shownEmail) · \(sandbox.name)" : shownEmail)
            }
            return (alias, showFolder ? sandbox.name : nil)
        }
        return (sandbox.name, shownEmail)
    }

    func suggestedSandboxName() -> String {
        let taken = Set(sandboxes.map { $0.name.lowercased() })
        var n = 2
        while taken.contains("acc\(n)") { n += 1 }
        return "acc\(n)"
    }

    /// Re-read every app. Cheap: run when the menu opens and every 15 seconds while it is open.
    func refresh() {
        if isPreview { return }
        let board = self.board
        queue.async {
            let now = Date()
            let boards = board.board(now: now)
            let sandboxes = board.sandboxBoard()
            let found = board.ccSameImport()
            let crossed = board.antigravityUsage.crossedReset(now: now)
            Task { @MainActor in
                // Assign only what changed, so a quiet 15-second tick redraws nothing.
                if self.allBoards != boards { self.allBoards = boards }
                if self.sandboxes != sandboxes { self.sandboxes = sandboxes }
                if self.ccSame != found { self.ccSame = found }
                self.refreshQuotasIfDue(crossedResetAt: crossed)
            }
        }
    }

    /// Force-refresh desktop state, Antigravity quotas, and CLI accounts/quotas now.
    func refreshAllNow() {
        if isPreview { return }
        refresh()
        refreshQuotasIfDue(force: true)
        let cli = self.cli, keychain = self.cliKeychain, seqBox = cliSeqBox
        queue.async {
            let boards = Self.readCLI(cli, keychain)
            let seq = seqBox.next()
            Task { @MainActor in
                self.setCLI(boards, seq: seq)
                for b in boards where b.commandFound {
                    self.loadCLIQuota(b.kind, force: true, respectRateLimit: true)
                }
            }
        }
    }

    @ObservationIgnored private var quotasReadAt: Date?

    /// Antigravity quotas come from Google: read them at most every 5 minutes (sooner with `force` or crossed reset).
    func refreshQuotasIfDue(force: Bool = false, crossedResetAt: Date? = nil) {
        if isPreview || readingQuotas { return }
        let now = Date()
        let resetReady = CLIRefreshPlan.resetReady(crossedResetAt: crossedResetAt, lastAttempt: quotasReadAt, now: now)
        if !force, !resetReady, let at = quotasReadAt, max(0, now.timeIntervalSince(at)) < 300 { return }
        readingQuotas = true
        let board = self.board, cli = self.cli, keychain = self.cliKeychain, coreQueue = self.queue, seqBox = self.cliSeqBox
        Task.detached {
            let refreshed = await board.refreshAntigravityUsage()
            let result = await withCheckedContinuation { (cont: CheckedContinuation<(boards: [AppBoard], cliBoards: [CLIBoard], seq: UInt64), Never>) in
                coreQueue.async {
                    CLIQuotaCache(env: cli.env).syncFromAntigravity(refreshed, profiles: cli, keychain: keychain)
                    let boards = board.board()
                    let cliBoards = Self.readCLI(cli, keychain)
                    let seq = seqBox.next()
                    cont.resume(returning: (boards, cliBoards, seq))
                }
            }
            await MainActor.run {
                self.readingQuotas = false
                self.quotasReadAt = Date()
                if self.allBoards != result.boards { self.allBoards = result.boards }
                self.setCLI(result.cliBoards, seq: result.seq)
            }
        }
    }

    /// Switch `p` to `row`'s account.
    func switchTo(_ p: ProviderID, _ row: AccountRow) {
        guard !row.isCurrent, row.canSwitch else { return }
        start(p, target: row.slot.account, label: displayLabel(row.slot).title)
    }

    func next(_ p: ProviderID) {
        guard job == nil, !isPreview else { return }
        let board = self.board, archive = self.archive
        // Reading who is signed in asks the keychain: keep it off the main thread.
        queue.async {
            let slot = board.nextAccount(p, excluding: archive)
            Task { @MainActor in
                guard let slot, !self.archive.contains(slot.archiveKey(p)) else {
                    self.banner = Banner(kind: .info, text: L.noOtherAccount(p.displayName))
                    return
                }
                self.start(p, target: slot.account, label: self.displayLabel(slot).title)
            }
        }
    }

    /// Restart the app signed out so the user can sign in to another account.
    func addAccount(_ p: ProviderID) { start(p, target: nil, label: nil) }

    func cancelSwitch() { cancel?.cancel() }

    // MARK: Settings

    /// Open at login, through the system's login items.
    var openAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                banner = Banner(kind: .error, text: error.localizedDescription)
            }
        }
    }

    private func start(_ p: ProviderID, target: String?, label: String?) {
        guard job == nil, !isPreview else { return }
        let token = CancelToken()
        cancel = token
        let name = board.provider(p).app.name
        let initial: SwitchPhase = (board(p)?.running == true) ? .quitting(app: name, waited: 0) : .swapping
        job = SwitchJob(provider: p, target: target, targetLabel: label, phase: initial)
        let board = self.board
        queue.async {
            let result: Result<SwitchResult, Error>
            do {
                let r = try board.switchTo(p, account: target, alwaysLaunch: true, cancel: token, phase: { stage in
                    let mapped: SwitchPhase
                    switch stage {
                    case .quitting: mapped = .quitting(app: name, waited: 0)
                    case .swapping: mapped = .swapping
                    case .opening: mapped = .opening(app: name)
                    }
                    Task { @MainActor in self.job?.phase = mapped }
                }, waiting: { waited in
                    Task { @MainActor in self.job?.phase = .quitting(app: name, waited: Int(waited)) }
                })
                result = .success(r)
            } catch {
                result = .failure(error)
            }
            Task { @MainActor in
                self.job = nil
                self.cancel = nil
                switch result {
                case .success:
                    if let target, let slot = self.board(p)?.rows.first(where: { $0.id == target })?.slot {
                        self.recordChoice(slot.archiveKey(p))
                    }
                    self.banner = Banner(kind: .success, text: target == nil ? L.signInToAdd(name) : L.switched(name, label ?? ""))
                case .failure(let error):
                    if (error as? QuitError) == .cancelled {
                        self.banner = Banner(kind: .info, text: L.switchCancelled(name))
                    } else {
                        self.banner = Banner(kind: .error, text: error.localizedDescription)
                    }
                }
                self.refresh()
            }
        }
    }

    // MARK: Claude Code, Codex and Antigravity CLI in the terminal

    func cliBoard(_ kind: CLIKind) -> CLIBoard? { cliBoards.first { $0.kind == kind } }

    /// Re-read the CLI accounts (folders, pointers, who is signed in). Run when the popover opens and
    /// after each action, not on the timer: it asks the keychain once per Claude Code account.
    /// `quotaFor`: the CLIs whose usage is read afterwards, if it is due.
    func refreshCLI(quotaFor kinds: Set<CLIKind> = []) {
        if isPreview { return }
        let cli = self.cli, keychain = self.cliKeychain, seqBox = self.cliSeqBox
        queue.async {
            let boards = Self.readCLI(cli, keychain)
            let seq = seqBox.next()
            Task { @MainActor in
                self.setCLI(boards, seq: seq)
                let now = Date()
                for kind in CLIKind.allCases {
                    if kinds.contains(kind) {
                        self.loadCLIQuota(kind)
                    } else if let b = self.cliBoard(kind), b.commandFound {
                        let activeStatus = b.active?.headroom.status ?? .unknown
                        let names = b.rows.filter { row in
                            row.signIn.isGood(at: now)
                                && (row.isActive || activeStatus == .low || activeStatus == .out)
                                && CLIRefreshPlan.resetReady(crossedResetAt: row.crossedResetAt, lastAttempt: self.cliAttempt[row.id], now: now)
                        }.map(\.name)
                        if !names.isEmpty { self.loadCLIQuota(kind, only: names) }
                    }
                }
            }
        }
    }

    /// Manual refresh from the popover: re-reads folders/credentials first so Terminal sign-ins or
    /// renewals clear stale errors, then reads usage for every signed-in account not in 429 lockout.
    func refreshCLIUsage(_ kind: CLIKind) {
        if isPreview { return }
        let cli = self.cli, keychain = self.cliKeychain, seqBox = self.cliSeqBox
        queue.async {
            let boards = Self.readCLI(cli, keychain)
            let seq = seqBox.next()
            Task { @MainActor in
                self.setCLI(boards, seq: seq)
                self.loadCLIQuota(kind, force: true, respectRateLimit: true)
            }
        }
    }

    private func clearCLIQuotaState(_ id: String, clearAttempt: Bool) {
        cliQuotaErrors[id] = nil
        cliFailures[id] = nil
        cliErrorContext[id] = nil
        if clearAttempt { cliAttempt[id] = nil }
        cliQuotaGen[id, default: 0] &+= 1
    }

    private func setCLI(_ read: [CLIBoard], seq: UInt64) {
        guard seq >= appliedCLISeq else { return }
        appliedCLISeq = seq
        let now = Date()
        var boards = read
        for b in boards.indices {
            for r in boards[b].rows.indices {
                let row = boards[b].rows[r]
                let id = row.id
                if !row.signIn.isGood(at: now) {
                    clearCLIQuotaState(id, clearAttempt: true)
                } else if let ctx = cliErrorContext[id],
                          ctx.accountKey != row.accountKey || ctx.fingerprint != row.credentialFingerprint
                {
                    clearCLIQuotaState(id, clearAttempt: true)
                } else if cliQuotaErrors[id] != nil,
                          let seen = row.quota?.observedAt, let tried = cliAttempt[id], seen > tried
                {
                    clearCLIQuotaState(id, clearAttempt: false)
                }
                boards[b].rows[r].quotaError = cliQuotaErrors[id]
            }
        }
        if allCLIBoards != boards { allCLIBoards = boards }
        evaluateAlerts()
    }

    // MARK: Proactive alerts & manual release check

    /// Evaluates active accounts' quota and sign-in expiry against `AlertLedger` and delivers new local
    /// notifications (only when running inside a `.app` bundle and at least one alert toggle is on).
    private func evaluateAlerts() {
        guard !isPreview, NotificationBridge.isBundledApp else { return }
        let prefs = AlertPreferences(
            quotaWarning: notifyQuotaWarning,
            quotaReset: notifyQuotaReset,
            signInExpiry: notifySignInExpiry
        )
        guard prefs.quotaWarning || prefs.quotaReset || prefs.signInExpiry else { return }

        let now = Date()
        var windowSamples: [AlertWindowSample] = []
        var expirySamples: [AlertExpirySample] = []

        // Active Antigravity account windows + saved sign-ins approaching 28 days.
        if let ag = board(.antigravity) {
            let bestLabel: String? = bestAntigravityAccount.flatMap { bestID in
                ag.rows.first(where: { $0.id == bestID }).map { displayTabLabel($0.slot) }
            }
            if let cur = ag.currentRow, let quota = cur.quota {
                let label = displayLabel(cur.slot).title
                for bucket in quota.buckets where bucket.pool.isCore {
                    if let reset = bucket.resetsAt, reset <= now { continue }
                    windowSamples.append(AlertWindowSample(
                        tool: "Antigravity",
                        accountID: cur.id,
                        accountLabel: label,
                        windowLabel: L.poolName(bucket.pool),
                        usedPercent: bucket.used,
                        resetsAt: bucket.resetsAt,
                        bestFallback: bestLabel
                    ))
                }
            }
        }

        // Desktop saved sign-ins aged >= 25 days.
        for b in boards {
            for row in b.rows where !row.isCurrent && row.canSwitch && !row.probablyExpired {
                guard let savedAt = row.setAsideAt else { continue }
                let ageDays = Int(now.timeIntervalSince(savedAt) / 86_400)
                if ageDays >= 25 {
                    expirySamples.append(AlertExpirySample(
                        kind: .desktopSaved,
                        tool: b.provider.displayName,
                        accountID: row.id,
                        accountLabel: displayLabel(row.slot).title,
                        daysLeft: max(0, 28 - ageDays),
                        stamp: Int(savedAt.timeIntervalSince1970)
                    ))
                }
            }
        }

        // Active CLI accounts' main windows + expiring CLI refresh tokens.
        for b in cliBoards where !b.isAbsent {
            let bestLabel = b.rows.first(where: \.isBest).map { displayCLIActiveLabel($0) }
            if let active = b.active, active.signIn.isGood, let quota = active.quota {
                let label = displayCLIActiveLabel(active)
                for w in quota.windows where CLIUsage.isMain(w) {
                    windowSamples.append(AlertWindowSample(
                        tool: b.kind.displayName,
                        accountID: active.id,
                        accountLabel: label,
                        windowLabel: L.cliWindow(w.label),
                        usedPercent: Int(w.usedPercent.rounded()),
                        resetsAt: w.resetsAt,
                        bestFallback: bestLabel
                    ))
                }
            }
            for row in b.rows {
                if case .good(let until?) = row.signIn {
                    let daysLeft = Int((until.timeIntervalSince(now) / 86_400).rounded(.up))
                    if daysLeft <= 4 {
                        expirySamples.append(AlertExpirySample(
                            kind: .cliRefresh,
                            tool: b.kind.displayName,
                            accountID: row.id,
                            accountLabel: displayCLIActiveLabel(row),
                            daysLeft: daysLeft,
                            stamp: Int(until.timeIntervalSince1970)
                        ))
                    }
                }
            }
        }

        let env = board.env
        let wSamples = windowSamples
        let eSamples = expirySamples
        queue.async {
            var ledger = AlertLedger.load(env)
            let before = ledger
            let events = AlertEngine.evaluate(
                windows: wSamples,
                expiries: eSamples,
                preferences: prefs,
                ledger: &ledger,
                now: now
            )
            if ledger != before { try? ledger.save(env) }
            if !events.isEmpty {
                Task { @MainActor in NotificationBridge.deliver(events) }
            }
        }
    }

    /// Manually check GitHub Releases for a newer Switcher version (never runs automatically).
    func checkForUpdates() {
        guard !isPreview, !checkingUpdate else { return }
        checkingUpdate = true
        let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        Task.detached(priority: .userInitiated) {
            let result = await UpdateChecker.check(currentVersion: current)
            await MainActor.run {
                self.checkingUpdate = false
                self.updateResult = result
            }
        }
    }

    private nonisolated static func readCLI(_ cli: CLIProfiles, _ keychain: CLIKeychain, retry: Bool = true) -> [CLIBoard] {
        let cache = CLIQuotaCache(env: cli.env)
        let snapshot = cache.snapshot()
        // Bracket the display read: a concurrent login must not pair A's label with B's action.
        let original = Dictionary(CLIKind.allCases.flatMap { cli.list($0) }.map { p in
            (p.path, (folder: cli.cleanupIdentity(p), fingerprint: cli.credentialFingerprint(p, keychain: keychain)))
        }, uniquingKeysWith: { first, _ in first })
        var changed = false
        let groups = Dictionary(uniqueKeysWithValues: CLICommands.list(cli, keychain: keychain).map { ($0.cli, $0) })
        let now = Date()
        let boards = CLIKind.allCases.compactMap { kind -> CLIBoard? in
            let activity = CLIUsage.lastActivity(kind, env: cli.env, now: now)
            let switchedAt = CLIUsage.pointerChangedAt(kind, env: cli.env)
            guard let group = groups[kind.rawValue] else { return nil }
            let listed = cli.list(kind)
            let launches = Dictionary(listed.map { ($0.path, kind.launchCommand($0)) }) { a, _ in a }
            let commands = Dictionary(listed.map { ($0.path, kind.loginCommand($0)) }) { a, _ in a }
            let meta = Dictionary(listed.map { p -> (String, (accountKey: String?, fingerprint: String?, quota: CLIQuota?)) in
                let key = cli.identity(p, keychain: keychain)?.accountKey
                let fp = cli.credentialFingerprint(p, keychain: keychain)
                let quota = key == nil ? cache.quota(for: p, accountKey: nil, credentialFingerprint: fp)
                                       : snapshot.quota(for: p, accountKey: key)
                return (p.id, (key, fp, quota))
            }) { a, _ in a }
            var rows = group.profiles.compactMap { e -> CLIRow? in
                let signIn: CLIRow.SignIn
                switch e.signIn {
                case "signedIn": signIn = .good(until: e.signInGoodUntil)
                case "other": signIn = .other(e.signInMode ?? "")
                default: signIn = .out
                }
                let id = "\(kind.rawValue):\(e.name)"
                let info = meta[id]
                let good = signIn.isGood(at: now)
                // A window that reset since the reading shows 0 % (or goes) instead of the old number.
                var quota = signIn == .out ? nil : info?.quota
                let crossedResetAt = CLIRefreshPlan.crossedReset(in: quota, now: now)
                if let read = quota {
                    quota?.windows = CLIUsage.current(read, now: now, lastActivity: activity, isActive: e.active, switchedAt: switchedAt)
                    if let passes = read.resetPasses {
                        quota?.resetPasses = passes.filter { $0.count > 0 && ($0.expiresAt.map { $0 > now } ?? true) }
                    }
                    if let until = read.unusedResetValidUntil, until <= now {
                        quota?.unusedResetValidUntil = nil
                    }
                }
                guard let before = original[e.path], let info, before.fingerprint == info.fingerprint,
                      before.folder.map({ cli.cleanupIdentity($0.profile) == $0 }) != false else {
                    changed = true
                    return nil
                }
                let candidate = before.folder
                return CLIRow(kind: kind, number: e.number, name: e.name, alias: e.alias, isDefault: e.isDefault, isActive: e.active,
                              email: e.email, plan: e.plan ?? info.quota?.plan, signIn: signIn,
                              loginCommand: commands[e.path] ?? "", launchCommand: launches[e.path] ?? "", quota: quota,
                              headroom: CLIUsage.headroom(quota, signedIn: good, now: now, lastActivity: activity, isActive: e.active, switchedAt: switchedAt),
                              accountKey: info.accountKey, credentialFingerprint: info.fingerprint,
                              cleanupIdentity: candidate,
                              sharing: candidate.flatMap { try? cli.sharing($0.profile) },
                              crossedResetAt: crossedResetAt)
            }
            rows = CLIBoard.markingBest(rows)
            let found = group.shimInstalled || CLIShim.findRealBinary(kind, env: cli.env) != nil
            return CLIBoard(kind: kind, shimInstalled: group.shimInstalled, commandFound: found, rows: rows)
        }
        return changed && retry ? readCLI(cli, keychain, retry: false) : boards
    }

    private nonisolated static func profile(_ cli: CLIProfiles, _ kind: CLIKind, _ name: String) throws -> CLIProfile {
        guard let p = cli.list(kind).first(where: { $0.name == name }) else { throw SwitcherError.message(L.cliGone(name)) }
        return p
    }

    private nonisolated static func realBinary(_ cli: CLIProfiles, _ kind: CLIKind) -> String? {
        if let fromShim = CLIShim.realBinary(ofShim: cli.env.shim(kind)),
           fromShim.hasPrefix("/"), CLIShim.isRegularExecutable(fromShim), !CLIShim.isShim(fromShim)
        {
            return fromShim
        }
        return CLIShim.findRealBinary(kind, env: cli.env)
    }

    func isCLIProfileBusy(_ kind: CLIKind, name: String) -> Bool {
        let id = "\(kind.rawValue):\(name)"
        return cliRemoving.contains(id) || cliRenewing.contains(id) || cliSigningIn[kind] == name
    }

    /// New `claude` / `codex` / `agy` processes use this account from now on. Nothing quits.
    func useCLI(_ row: CLIRow) {
        guard !isPreview, !row.isActive, !cliRemoving.contains(row.id), cliSigningIn[row.kind] != row.name else { return }
        let cli = self.cli, keychain = self.cliKeychain, seqBox = self.cliSeqBox
        queue.async {
            let result = Result {
                let p = try Self.profile(cli, row.kind, row.name)
                try cli.activate(p, keychain: keychain, folder: row.cleanupIdentity, fingerprint: row.credentialFingerprint)
            }
            let boards = Self.readCLI(cli, keychain)
            let seq = seqBox.next()
            Task { @MainActor in
                self.setCLI(boards, seq: seq)
                switch result {
                case .success:
                    self.recordChoice(row.libraryKey)
                    let ready = self.cliBoard(row.kind)?.shimInstalled ?? false
                    self.banner = ready
                        ? Banner(kind: .success, text: L.cliNowUses(row.kind, self.displayCLIActiveLabel(row)))
                        : Banner(kind: .info, text: L.cliChosenNoEffect(row.kind, self.displayCLIActiveLabel(row)))
                    if let updated = self.cliBoard(row.kind)?.rows.first(where: { $0.name == row.name }), updated.signIn.isGood {
                        let staleOrTight = updated.quota.map { Date().timeIntervalSince($0.observedAt) >= 60 } ?? true
                        if staleOrTight || updated.crossedResetAt != nil || updated.headroom.status != .ok {
                            self.loadCLIQuota(row.kind, only: [row.name])
                        }
                    }
                case .failure(let error):
                    self.banner = Banner(kind: .error, text: error.localizedDescription)
                }
            }
        }
    }

    /// Set or clear a display alias for a CLI account (stored in `cli-meta.json`; never renames its folder).
    func setCLIAlias(_ row: CLIRow, _ alias: String?) {
        if isPreview { return }
        let cli = self.cli, keychain = self.cliKeychain, seqBox = cliSeqBox
        queue.async {
            let result = Result {
                try CLIMeta.edit(cli.env) { try $0.setAlias(kind: row.kind, name: row.name, alias) }
            }
            let boards = Self.readCLI(cli, keychain)
            let seq = seqBox.next()
            Task { @MainActor in
                self.setCLI(boards, seq: seq)
                if case .failure(let error) = result {
                    self.banner = Banner(kind: .error, text: error.localizedDescription)
                }
            }
        }
    }

    /// Open a Terminal window running one session as this CLI account without changing the global pointer.
    func openTerminalForCLI(_ row: CLIRow) {
        if isPreview { return }
        let bundled = Bundle.main.url(forAuxiliaryExecutable: "switcher-cli")?.path
        let command: String
        if let bundled, FileManager.default.isExecutableFile(atPath: bundled) {
            command = "exec \(shellQuote(bundled)) cli exec \(row.kind.command) \(shellQuote(row.name))"
        } else if !row.launchCommand.isEmpty {
            command = row.launchCommand
        } else {
            return
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("switcher-terminal", isDirectory: true)
        let url = dir.appendingPathComponent("launch-\(row.kind.command)-\(UUID().uuidString.prefix(8)).command")
        do {
            try FS.makePrivateDir(dir)
            let pathExport = "export PATH=\(shellQuote(CLIShim.enrichedPath(env: cli.env)))\n"
            try FS.atomicWrite(Data("#!/bin/sh\nrm -f \"$0\"\nclear\n\(pathExport)\(command)\n".utf8), to: url)
            guard chmod(url.path, 0o700) == 0 else { throw SwitcherError.message("cannot make \(url.path) executable") }
            NSWorkspace.shared.open(url)
        } catch {
            banner = Banner(kind: .error, text: error.localizedDescription)
        }
    }

    /// Add an account with one click: Switcher names the folder (`account2`, …), and the CLI's own
    /// sign-in runs in the background and opens the browser. If it ends without a sign-in, the
    /// new folder is removed again, so a cancelled add leaves nothing behind.
    func addCLIAccount(_ kind: CLIKind, sharing: CLIProfiles.Sharing = .all) {
        if isPreview || cliStarting.contains(kind) || cliSigningIn[kind] != nil { return }
        cliStarting.insert(kind)
        let prefix = kind.rawValue + ":"
        let reserved = Set(cliRemoving.union(cliRenewing).compactMap { id in
            id.hasPrefix(prefix) ? String(id.dropFirst(prefix.count)) : nil
        })
        let cli = self.cli, keychain = self.cliKeychain
        queue.async {
            let result = Result { try cli.add(kind, name: cli.suggestedName(kind, keychain: keychain, reserved: reserved), sharing: sharing) }
            Task { @MainActor in
                self.cliStarting.remove(kind)
                switch result {
                case .success(let p): self.startCLISignIn(p, createdNow: true)
                case .failure(let error): self.banner = Banner(kind: .error, text: error.localizedDescription)
                }
            }
        }
    }

    /// Sign an existing account in (again), in the background.
    func signInCLI(_ row: CLIRow) {
        if isPreview || cliStarting.contains(row.kind) || cliSigningIn[row.kind] != nil || isCLIProfileBusy(row.kind, name: row.name) { return }
        guard let p = try? Self.profile(cli, row.kind, row.isDefault ? "default" : row.name) else { return }
        startCLISignIn(p, createdNow: false)
    }

    func cancelCLISignIn(_ kind: CLIKind) {
        // Accepted until the sign-in's last step, even when its process already ended. A Cancel after
        // "in Terminal" takes that back too: nothing opens and a just-added account goes.
        guard cliSigningIn[kind] != nil else { return }
        cliHandoff[kind] = nil
        cliCancelled.insert(kind)
        if let run = cliLoginRuns[kind] {
            DispatchQueue.global(qos: .userInitiated).async { run.cancel() }
        }
    }

    /// Watch for the CLI's authorization URL (preferring the intercepted `BROWSER` URL so the
    /// loopback callback works seamlessly). Opens or copies it based on `openInBrowser`.
    private func watchForCLIAuthURL(_ kind: CLIKind, run: CLILoginRun, token: UUID, openInBrowser: Bool) {
        Task { @MainActor in
            var firstFallback: (url: URL, at: Date)?
            for _ in 0..<200 {
                guard self.cliSignInTokens[kind] == token, self.cliLoginRuns[kind] === run else { return }
                let chosen: URL?
                if let captured = run.capturedBrowserURL {
                    chosen = captured
                } else if !openInBrowser && (kind == .claude || kind == .codex), let printed = run.authorizationURL {
                    if let first = firstFallback {
                        chosen = Date().timeIntervalSince(first.at) >= 1.5 ? first.url : nil
                    } else {
                        firstFallback = (printed, Date())
                        chosen = nil
                    }
                } else {
                    chosen = run.authorizationURL
                }
                if let url = chosen {
                    self.cliAuthURL[kind] = url
                    if openInBrowser {
                        if kind.signInReadsCode { NSWorkspace.shared.open(url) }
                    } else {
                        self.copy(url.absoluteString)
                        self.cliAuthURLAutoCopied.insert(kind)
                    }
                    return
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }

    /// Hand the code the user pasted to the sign-in that is running. False when it is not usable.
    @discardableResult
    func submitCLIAuthCode(_ kind: CLIKind, _ pasted: String) -> Bool {
        guard let run = cliLoginRuns[kind], !cliAuthCodeSent.contains(kind),
              run.submitAuthorizationCode(pasted) else { return false }
        cliAuthCodeSent.insert(kind)
        return true
    }

    /// Submit a pasted loopback callback URL or `code#state` to a waiting CLI login run.
    func submitCLIPaste(_ kind: CLIKind, _ raw: String) {
        guard !isPreview, let run = cliLoginRuns[kind] else { return }
        Task { @MainActor in
            do {
                try await run.submitPaste(raw)
            } catch {
                self.banner = Banner(kind: .error, text: error.localizedDescription)
            }
        }
    }

    func reopenCLIAuthURL(_ kind: CLIKind) {
        if let url = cliAuthURL[kind] { NSWorkspace.shared.open(url) }
    }

    func copyCLIAuthURL(_ kind: CLIKind) {
        if let url = cliAuthURL[kind] { copy(url.absoluteString) }
    }

    /// The sign-in that is running, in Terminal instead (when the browser flow does not work here).
    func continueCLISignInInTerminal(_ kind: CLIKind) {
        guard let name = cliSigningIn[kind], let run = cliLoginRuns[kind] else { return }
        // The account stays (a cancel would remove a just-added one), and Terminal opens once the
        // background sign-in has ended, so the two never run in the same folder at once.
        cliHandoff[kind] = (name, kind.loginCommand(run.profile))
        cliCancelled.insert(kind)
        DispatchQueue.global(qos: .userInitiated).async { run.cancel() }
    }

    private nonisolated static func waitOffPool(_ run: CLILoginRun) async -> Int32 {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: run.wait())
            }
        }
    }

    private func startCLISignIn(_ p: CLIProfile, createdNow: Bool) {
        let cli = self.cli, keychain = self.cliKeychain, coreQueue = self.queue, seqBox = self.cliSeqBox
        guard !cliStarting.contains(p.kind), cliSigningIn[p.kind] == nil, !isCLIProfileBusy(p.kind, name: p.name) else {
            if createdNow { coreQueue.async { try? cli.discardUnsignedIn(p, keychain: keychain) } }
            return
        }
        let token = UUID()
        cliSignInTokens[p.kind] = token
        cliLoginRuns[p.kind] = nil
        cliCanHandoff.remove(p.kind)
        cliCancelled.remove(p.kind)
        cliHandoff[p.kind] = nil
        cliAuthURL[p.kind] = nil
        cliAuthURLAutoCopied.remove(p.kind)
        cliAuthCodeSent.remove(p.kind)
        cliSigningIn[p.kind] = p.name
        let autoOpenBrowser = UserDefaults.standard.bool(forKey: "cliAutoOpenBrowser")
        if createdNow {
            cliSignInCreatedNow.insert(p.kind)
        } else {
            cliSignInCreatedNow.remove(p.kind)
        }

        struct StartedRun: Sendable {
            var run: CLILoginRun
            var wasSignedOut: Bool
            var beforeExpired: Bool
            var beforeFingerprint: String?
            var initialBoards: ([CLIBoard], UInt64)?
        }

        coreQueue.async {
            let launch: Result<StartedRun, Error> = Result {
                guard let binary = Self.realBinary(cli, p.kind) else {
                    throw SwitcherError.message(L.cliNotFound(p.kind))
                }
                let startedAt = Date()
                let beforeSignIn = cli.signIn(p, keychain: keychain)
                let beforeFingerprint = cli.credentialFingerprint(p, keychain: keychain)
                let wasSignedOut = createdNow || beforeSignIn.state == .signedOut
                let beforeExpired = beforeSignIn.refreshExpiresAt.map { $0 <= startedAt } ?? false
                let run = CLILoginRun(profile: p, binary: binary, workingDirectory: cli.env.home,
                                      autoOpenBrowser: autoOpenBrowser,
                                      baseEnvironment: cli.env.augmentedEnvironment())
                try run.start()
                let initialBoards: ([CLIBoard], UInt64)? = createdNow ? (Self.readCLI(cli, keychain), seqBox.next()) : nil
                return StartedRun(run: run, wasSignedOut: wasSignedOut, beforeExpired: beforeExpired,
                                  beforeFingerprint: beforeFingerprint, initialBoards: initialBoards)
            }
            let failureBoards: ([CLIBoard], UInt64)?
            if case .failure = launch {
                if createdNow { try? cli.discardUnsignedIn(p, keychain: keychain) }
                failureBoards = (Self.readCLI(cli, keychain), seqBox.next())
            } else {
                failureBoards = nil
            }

            Task { @MainActor in
                guard self.cliSignInTokens[p.kind] == token else {
                    if case .success(let s) = launch {
                        let orphan = s.run
                        DispatchQueue.global(qos: .userInitiated).async { orphan.cancel() }
                    }
                    return
                }
                switch launch {
                case .failure(let error):
                    let cancelled = self.cliCancelled.remove(p.kind) != nil
                    self.cliHandoff[p.kind] = nil
                    self.cliSignInTokens[p.kind] = nil
                    self.cliSigningIn[p.kind] = nil
                    self.cliSignInCreatedNow.remove(p.kind)
                    if let (boards, seq) = failureBoards { self.setCLI(boards, seq: seq) }
                    if !cancelled {
                        self.banner = Banner(kind: .error, text: error.localizedDescription)
                    }
                case .success(let started):
                    let run = started.run
                    let wasSignedOut = started.wasSignedOut
                    let beforeExpired = started.beforeExpired
                    let beforeFingerprint = started.beforeFingerprint
                    if let (boards, seq) = started.initialBoards { self.setCLI(boards, seq: seq) }
                    self.cliLoginRuns[p.kind] = run
                    self.cliCanHandoff.insert(p.kind)
                    self.watchForCLIAuthURL(p.kind, run: run, token: token, openInBrowser: autoOpenBrowser)
                    if self.cliCancelled.contains(p.kind) {
                        DispatchQueue.global(qos: .userInitiated).async { run.cancel() }
                    }

                    Task.detached {
                        let status = await Self.waitOffPool(run)
                        // One step on the main actor closes the run: after it no move to Terminal can arrive.
                        let closed: (cancelled: Bool, handoff: (name: String, command: String)?)? = await MainActor.run {
                            guard self.cliLoginRuns[p.kind] === run else { return nil }
                            self.cliLoginRuns[p.kind] = nil
                            self.cliCanHandoff.remove(p.kind)
                            return (self.cliCancelled.remove(p.kind) != nil, self.cliHandoff.removeValue(forKey: p.kind))
                        }
                        guard let (cancelled, handoff) = closed else { return }

                        let inspected = await withCheckedContinuation { (cont: CheckedContinuation<(afterPresent: Bool, completedNew: Bool, completedRelogin: Bool, email: String?, twin: CLIProfile?, output: String, boards: [CLIBoard], seq: UInt64), Never>) in
                            coreQueue.async {
                                let now = Date()
                                let afterSignIn = cli.signIn(p, keychain: keychain)
                                let afterFingerprint = cli.credentialFingerprint(p, keychain: keychain)
                                let afterPresent = afterSignIn.state != .signedOut
                                let afterUsable = afterPresent && (afterSignIn.refreshExpiresAt.map { $0 > now } ?? true)
                                let changed = afterFingerprint != nil && afterFingerprint != beforeFingerprint
                                if changed { CLIQuotaCache(env: cli.env).remove(for: p) }
                                let completedNew = wasSignedOut && afterUsable && changed
                                let completedRelogin = !wasSignedOut && status == 0 && !cancelled && afterUsable && (changed || !beforeExpired)
                                if !afterPresent, createdNow, handoff == nil {
                                    try? cli.discardUnsignedIn(p, keychain: keychain)
                                }
                                let email = cli.identity(p, keychain: keychain)?.email
                                let twin = (completedNew || completedRelogin) ? cli.duplicates(of: p, keychain: keychain).first : nil
                                let output = (completedNew || completedRelogin) ? "" : run.output()
                                let boards = Self.readCLI(cli, keychain)
                                let seq = seqBox.next()
                                cont.resume(returning: (afterPresent, completedNew, completedRelogin, email, twin, output, boards, seq))
                            }
                        }

                        await MainActor.run {
                            let cancelledLate = self.cliCancelled.remove(p.kind) != nil
                            let signedIn = inspected.completedNew || (inspected.completedRelogin && !cancelledLate)

                            func discardNewAndClear() {
                                coreQueue.async {
                                    try? cli.discardUnsignedIn(p, keychain: keychain)
                                    let after = Self.readCLI(cli, keychain)
                                    let seq2 = seqBox.next()
                                    Task { @MainActor in
                                        self.cliSignInTokens[p.kind] = nil
                                        self.cliSigningIn[p.kind] = nil
                                        self.cliSignInCreatedNow.remove(p.kind)
                                        self.setCLI(after, seq: seq2)
                                    }
                                }
                            }

                            if !signedIn, handoff != nil, cancelledLate {
                                guard createdNow, !inspected.afterPresent else {
                                    self.cliSignInTokens[p.kind] = nil
                                    self.cliSigningIn[p.kind] = nil
                                    self.cliSignInCreatedNow.remove(p.kind)
                                    self.setCLI(inspected.boards, seq: inspected.seq)
                                    return
                                }
                                discardNewAndClear()
                                return
                            }

                            self.clearCLIQuotaState(p.id, clearAttempt: true)
                            self.cliSignInTokens[p.kind] = nil
                            self.cliSigningIn[p.kind] = nil
                            self.cliSignInCreatedNow.remove(p.kind)
                            self.setCLI(inspected.boards, seq: inspected.seq)

                            if signedIn {
                                if let twin = inspected.twin {
                                    self.banner = Banner(kind: .info, text: L.cliDuplicate(inspected.email ?? p.name, twin.isDefault ? "1" : twin.name))
                                } else {
                                    self.banner = Banner(kind: .success, text: L.cliSignedIn(p.kind, inspected.email ?? p.name))
                                }
                                self.loadCLIQuota(p.kind, force: true, only: [p.name])
                            } else if let handoff {
                                let opened = self.openSignIn(p.kind, name: handoff.name, loginCommand: handoff.command, createdNow: createdNow)
                                if !opened, createdNow, !inspected.afterPresent {
                                    discardNewAndClear()
                                }
                            } else if !cancelled, !cancelledLate {
                                let last = inspected.output.split(separator: "\n").last.map(String.init) ?? ""
                                self.banner = Banner(kind: .error, text: L.cliSignInFailed(status: status, detail: last))
                            }
                        }
                    }
                }
            }
        }
    }

    func canRemoveCLI(_ row: CLIRow) -> Bool {
        !row.isDefault && (row.cleanupIdentity != nil || isPreview) && !isCLIProfileBusy(row.kind, name: row.name)
    }

    /// Sign a CLI account out (bounded wait) and move its profile folder to the Trash.
    func removeCLI(_ row: CLIRow, reviewed: Bool = false, completion: @escaping @MainActor () -> Void) {
        guard !isPreview, canRemoveCLI(row), let expected = row.cleanupIdentity else { completion(); return }
        cliRemoving.insert(row.id)
        clearCLIQuotaState(row.id, clearAttempt: true)
        let cli = self.cli, keychain = self.cliKeychain, coreQueue = self.queue, seqBox = self.cliSeqBox
        let kind = row.kind, name = row.name, rowID = row.id, label = displayCLIActiveLabel(row)
        DispatchQueue.global(qos: .userInitiated).async {
            var keychainLeft = false
            func logout() {
                let p = expected.profile
                if !kind.logoutArguments.isEmpty, cli.signIn(p, keychain: keychain).state != .signedOut,
                   let real = Self.realBinary(cli, kind)
                {
                    let run = CLILoginRun(profile: p, binary: real, arguments: kind.logoutArguments,
                                          workingDirectory: cli.env.home, baseEnvironment: cli.env.augmentedEnvironment())
                    if (try? run.start()) != nil {
                        let (exited, _) = run.wait(timeout: 15)
                        if !exited { run.cancel(grace: 2) }
                    }
                }
                if kind == .claude, keychain.exists(service: claudeKeychainService(configDir: p.envValue)) {
                    keychainLeft = true
                }
            }
            let checked = Result {
                if reviewed {
                    guard let fingerprint = row.credentialFingerprint else { throw SwitcherError.message(L.t("Refresh and review this account.", "请刷新并重新核对账号。")) }
                    try cli.removeReviewed(expected, fingerprint: fingerprint, keychain: keychain, logout: logout)
                } else if cli.cleanupIdentity(expected.profile) == expected { logout() }
            }
            let leftOver = keychainLeft
            coreQueue.async {
                let result = Result {
                    try checked.get()
                    if !reviewed {
                        let p = try Self.profile(cli, kind, name)
                        try cli.remove(p, expected: expected)
                    }
                    CLIQuotaCache(env: cli.env).remove(for: expected.profile)
                }
                let boards = Self.readCLI(cli, keychain)
                let seq = seqBox.next()
                Task { @MainActor in
                    self.cliRemoving.remove(rowID)
                    self.clearCLIQuotaState(rowID, clearAttempt: true)
                    self.setCLI(boards, seq: seq)
                    completion()
                    switch result {
                    case .success:
                        self.banner = leftOver
                            ? Banner(kind: .info, text: L.cliRemovedKeychainLeft(label))
                            : Banner(kind: .success, text: L.cliRemoved(label))
                    case .failure(let error):
                        self.banner = Banner(kind: .error, text: error.localizedDescription)
                    }
                }
            }
        }
    }

    /// Switch new CLI sessions to the account with the most room (when active is low/out), else next signed-in account.
    func nextCLI(_ kind: CLIKind) {
        guard !isPreview, let board = cliBoard(kind) else { return }
        if let best = board.rows.first(where: { $0.isBest && !$0.isActive && $0.signIn.isGood }) {
            useCLI(best)
            return
        }
        let usable = board.rows.filter { $0.signIn.isGood }
        guard usable.count > 1 || (usable.count == 1 && !usable[0].isActive) else {
            banner = Banner(kind: .info, text: L.noOtherAccount(kind.displayName))
            return
        }
        if let activeIdx = board.rows.firstIndex(where: \.isActive) {
            let ordered = Array(board.rows[(activeIdx + 1)...]) + Array(board.rows[..<activeIdx])
            if let target = ordered.first(where: { !$0.isActive && $0.signIn.isGood }) {
                useCLI(target)
                return
            }
        }
        if let target = usable.first(where: { !$0.isActive }) {
            useCLI(target)
        }
    }

    private nonisolated static func readTerminalStatus(_ env: CLIEnv) -> TerminalSetupStatus {
        let shims = CLIKind.allCases.map { kind in
            let shimPath = env.shim(kind)
            let installed = CLIShim.isShim(shimPath)
            let real = installed ? CLIShim.realBinary(ofShim: shimPath) : CLIShim.findRealBinary(kind, env: env)
            return TerminalSetupStatus.ShimInfo(kind: kind, shimInstalled: installed, realBinary: real)
        }
        let rcFiles = CLICommands.rcFiles(env).map { rc in
            let text = (try? String(contentsOfFile: rc, encoding: .utf8)) ?? ""
            return TerminalSetupStatus.RCInfo(path: rc, state: CLIShim.rcState(text))
        }
        return TerminalSetupStatus(shims: shims, rcFiles: rcFiles)
    }

    func refreshTerminalStatus() {
        if isPreview { return }
        let env = cli.env
        queue.async {
            let status = Self.readTerminalStatus(env)
            Task { @MainActor in
                if self.terminalStatus != status { self.terminalStatus = status }
            }
        }
    }

    /// Run `CLIDoctor` off the main thread and populate Settings → Terminal & Doctor.
    func runDoctor() {
        if isPreview || runningDoctor { return }
        runningDoctor = true
        let cli = self.cli, keychain = self.cliKeychain
        Task.detached(priority: .userInitiated) {
            let status = Self.readTerminalStatus(cli.env)
            let findings = CLIDoctor(
                profiles: cli,
                keychain: keychain,
                rcFiles: CLICommands.rcFiles(cli.env),
                resolve: CLIDoctor.zshResolve
            ).run()
            await MainActor.run {
                self.terminalStatus = status
                self.doctorFindings = findings
                self.doctorLastRun = Date()
                self.runningDoctor = false
            }
        }
    }

    /// Install the PATH shims and the line in the shell's rc files. Only ever on the user's click.
    func installCLIShims() {
        if isPreview { return }
        let cli = self.cli, keychain = self.cliKeychain, seqBox = self.cliSeqBox
        queue.async {
            let result = Result {
                try CLIShim.installShims(env: cli.env)
                for rc in CLICommands.rcFiles(cli.env) { try CLIShim.installRC(rc, env: cli.env) }
            }
            let boards = Self.readCLI(cli, keychain)
            let status = Self.readTerminalStatus(cli.env)
            let seq = seqBox.next()
            Task { @MainActor in
                self.setCLI(boards, seq: seq)
                self.terminalStatus = status
                switch result {
                case .success:
                    self.cliJustInstalled = true
                    self.banner = Banner(kind: .success, text: L.shimsInstalled)
                case .failure(let error):
                    self.banner = Banner(kind: .error, text: error.localizedDescription)
                }
            }
        }
    }

    /// Uninstall the PATH shims and rc blocks safely without touching any account folders or credentials.
    func uninstallCLIShims() {
        if isPreview { return }
        let cli = self.cli, keychain = self.cliKeychain, seqBox = cliSeqBox
        queue.async {
            let result = Result {
                CLIShim.uninstallShims(env: cli.env)
                for rc in CLICommands.rcFiles(cli.env) { try CLIShim.uninstallRC(rc) }
            }
            let boards = Self.readCLI(cli, keychain)
            let status = Self.readTerminalStatus(cli.env)
            let seq = seqBox.next()
            Task { @MainActor in
                self.setCLI(boards, seq: seq)
                self.terminalStatus = status
                self.cliJustInstalled = false
                switch result {
                case .success:
                    self.banner = Banner(kind: .success, text: L.shimsUninstalled)
                case .failure(let error):
                    self.banner = Banner(kind: .error, text: error.localizedDescription)
                }
            }
        }
    }

    /// Re-create missing shared configuration symlinks across every non-default CLI profile.
    func repairCLILinks() {
        if isPreview { return }
        let cli = self.cli, keychain = self.cliKeychain, seqBox = cliSeqBox
        queue.async {
            let result = Result<Int, Error> {
                var linked = 0
                for kind in CLIKind.allCases {
                    for p in cli.list(kind) where !p.isDefault {
                        linked += try cli.applyLinks(p).count
                    }
                }
                return linked
            }
            let boards = Self.readCLI(cli, keychain)
            let seq = seqBox.next()
            Task { @MainActor in
                self.setCLI(boards, seq: seq)
                switch result {
                case .success(let count):
                    self.banner = count > 0
                        ? Banner(kind: .success, text: L.linksRepaired(count))
                        : Banner(kind: .info, text: L.linksAlreadyGood)
                case .failure(let error):
                    self.banner = Banner(kind: .error, text: error.localizedDescription)
                }
            }
        }
    }

    /// Copy a privacy-redacted Doctor report (home path -> `~`, emails masked) to the clipboard.
    func copyDoctorReport() {
        guard !doctorFindings.isEmpty else { return }
        let report = CLIDoctor.formattedReport(doctorFindings, home: cli.env.home, redacted: true)
        copy(report)
        banner = Banner(kind: .success, text: L.doctorReportCopied)
    }

    /// Read the usage of signed-in accounts of `kind`, at most every 5 minutes per account (sooner
    /// with `force`). Never renews a sign-in: an expired one is reported on its row without entering
    /// failure backoff. `only`: restrict to these profile names.
    func loadCLIQuota(_ kind: CLIKind, force: Bool = false, only: [String]? = nil, respectRateLimit: Bool = false) {
        if isPreview { return }
        if cliReading.contains(kind) {
            if force || only != nil {
                if let cur = cliPendingQuota[kind] {
                    let combinedNames: Set<String>? = (cur.names == nil || only == nil) ? nil : cur.names!.union(only!)
                    let combinedForce = cur.force || force
                    let combinedRespect = combinedNames == nil
                        ? (cur.respectRateLimit || respectRateLimit)
                        : (cur.respectRateLimit && respectRateLimit)
                    cliPendingQuota[kind] = PendingQuotaRequest(force: combinedForce, respectRateLimit: combinedRespect, names: combinedNames)
                } else {
                    cliPendingQuota[kind] = PendingQuotaRequest(force: force, respectRateLimit: respectRateLimit, names: only.map(Set.init))
                }
            }
            return
        }

        let now = Date()
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let minWait = CLIRefreshPlan.minSpacing * (lowPower ? 2 : 1)
        struct Target: Sendable {
            var name: String
            var id: String
            var gen: UInt64
        }
        let targets: [Target] = (cliBoard(kind)?.rows ?? []).compactMap { row in
            guard !isCLIProfileBusy(kind, name: row.name),
                  row.signIn.isGood(at: now), only?.contains(row.name) ?? true else { return nil }
            let isBackingOff = CLIRefreshPlan.backingOff(lastAttempt: cliAttempt[row.id], failures: cliFailures[row.id] ?? 0,
                                                         lowPower: lowPower, now: now)
            if !force, isBackingOff { return nil }
            if force, respectRateLimit, isBackingOff, cliQuotaErrors[row.id]?.isRateLimited == true { return nil }
            let resetReady = CLIRefreshPlan.resetReady(crossedResetAt: row.crossedResetAt, lastAttempt: cliAttempt[row.id], now: now)
            if !force, !resetReady, only == nil, let last = cliAttempt[row.id], max(0, now.timeIntervalSince(last)) < minWait { return nil }
            return Target(name: row.name, id: row.id, gen: cliQuotaGen[row.id] ?? 0)
        }
        guard !targets.isEmpty else { return }

        cliReading.insert(kind)
        for t in targets { cliAttempt[t.id] = now }
        let board = self.board, cli = self.cli, keychain = self.cliKeychain, coreQueue = self.queue, seqBox = self.cliSeqBox
        let augmentedEnv = cli.env.augmentedEnvironment()

        struct ReadRecord: Sendable {
            var profile: CLIProfile
            var beforeKey: String?
            var beforeFP: String?
            var afterKey: String?
            var afterFP: String?
            var afterSignedOut: Bool
            var outcome: Result<CLIQuota, CLIQuotaError>
        }

        Task.detached {
            var records: [ReadRecord] = []
            for t in targets {
                guard let p = try? Self.profile(cli, kind, t.name) else { continue }
                var beforeKey = cli.identity(p, keychain: keychain)?.accountKey
                var beforeFP = cli.credentialFingerprint(p, keychain: keychain)
                let outcome: Result<CLIQuota, CLIQuotaError>
                do {
                    let quota: CLIQuota
                    switch kind {
                    case .claude:
                        do {
                            quota = try await ClaudeCodeQuota.read(profile: p, profiles: cli, keychain: keychain, http: URLSessionHTTPGetter(), preferEndpoint: force)
                        } catch let err as CLIQuotaError where ClaudeCodeQuota.shouldAttemptAutoRenew(error: err) {
                            if ClaudeCodeQuota.canAutoRenew(profile: p, profiles: cli, keychain: keychain),
                               let binary = Self.realBinary(cli, .claude),
                               case .success = ClaudeCodeQuota.renewLoginResult(
                                   profile: p, claudeBinary: binary, stateDir: cli.env.config + "/renew",
                                   force: false, environment: augmentedEnv
                               )
                            {
                                if let renewedKey = cli.identity(p, keychain: keychain)?.accountKey {
                                    if beforeKey == nil || renewedKey == beforeKey {
                                        beforeKey = renewedKey
                                        beforeFP = cli.credentialFingerprint(p, keychain: keychain)
                                    }
                                } else if beforeKey == nil {
                                    beforeFP = cli.credentialFingerprint(p, keychain: keychain)
                                }
                                quota = try await ClaudeCodeQuota.read(profile: p, profiles: cli, keychain: keychain, http: URLSessionHTTPGetter(), preferEndpoint: force)
                            } else {
                                throw err
                            }
                        }
                    case .codex:
                        guard let binary = Self.realBinary(cli, .codex) else { throw CLIQuotaError.unavailable(L.cliNotFound(.codex)) }
                        quota = try await CodexQuota.read(profile: p, codexBinary: binary, profiles: cli, keychain: keychain,
                                                          http: URLSessionHTTPGetter(), environment: augmentedEnv)
                    case .agy:
                        quota = try await AgyCLIQuota.read(profile: p, profiles: cli, keychain: keychain)
                    }
                    outcome = .success(quota)
                } catch let error as CLIQuotaError {
                    outcome = .failure(error)
                } catch {
                    outcome = .failure(.unavailable(error.localizedDescription))
                }
                let afterKey = cli.identity(p, keychain: keychain)?.accountKey
                let afterFP = cli.credentialFingerprint(p, keychain: keychain)
                let afterSignedOut = cli.signIn(p, keychain: keychain).state == .signedOut
                records.append(ReadRecord(profile: p, beforeKey: beforeKey, beforeFP: beforeFP,
                                          afterKey: afterKey, afterFP: afterFP, afterSignedOut: afterSignedOut,
                                          outcome: outcome))
            }

            let collected = records
            let finished = await withCheckedContinuation { (cont: CheckedContinuation<(boards: [CLIBoard], desktopBoards: [AppBoard]?, seq: UInt64, validOutcomes: [String: CLIQuotaError?], staleIDs: Set<String>, contexts: [String: (accountKey: String?, fingerprint: String?)]), Never>) in
                coreQueue.async {
                    let cache = CLIQuotaCache(env: cli.env)
                    var validOutcomes: [String: CLIQuotaError?] = [:]
                    var staleIDs: Set<String> = []
                    var contexts: [String: (accountKey: String?, fingerprint: String?)] = [:]
                    var agySynced = false
                    for r in collected {
                        let p = r.profile
                        let nowKey = cli.identity(p, keychain: keychain)?.accountKey
                        let nowFP = cli.credentialFingerprint(p, keychain: keychain)
                        let sameDuringRead = (r.beforeKey == r.afterKey) && (r.beforeKey != nil || r.beforeFP == r.afterFP)
                        let sameUntilCommit = (nowKey == r.afterKey) && (nowFP == r.afterFP)
                        guard sameDuringRead, sameUntilCommit else {
                            staleIDs.insert(p.id)
                            continue
                        }
                        switch r.outcome {
                        case .success(let q):
                            guard !r.afterSignedOut else {
                                staleIDs.insert(p.id)
                                continue
                            }
                            try? cache.store(q, for: p, accountKey: r.afterKey, credentialFingerprint: r.afterFP)
                            if p.kind == .agy, let email = r.afterKey, email.contains("@"), !email.hasPrefix("sub:") {
                                board.antigravityUsage.syncFromCLI(email: email, quota: q)
                                agySynced = true
                            }
                            validOutcomes[p.id] = .some(nil)
                        case .failure(let err):
                            validOutcomes[p.id] = err
                            contexts[p.id] = (r.afterKey, r.afterFP)
                        }
                    }
                    let desktopBoards = agySynced ? board.board() : nil
                    let boards = Self.readCLI(cli, keychain)
                    let seq = seqBox.next()
                    cont.resume(returning: (boards, desktopBoards, seq, validOutcomes, staleIDs, contexts))
                }
            }

            await MainActor.run {
                for t in targets {
                    guard (self.cliQuotaGen[t.id] ?? 0) == t.gen else { continue }
                    if finished.staleIDs.contains(t.id) {
                        self.cliAttempt[t.id] = nil
                        continue
                    }
                    guard let outcome = finished.validOutcomes[t.id] else { continue }
                    self.cliQuotaErrors[t.id] = outcome
                    switch outcome {
                    case nil:
                        self.cliFailures[t.id] = nil
                        self.cliErrorContext[t.id] = nil
                    case let e?:
                        self.cliErrorContext[t.id] = finished.contexts[t.id] ?? (nil, nil)
                        switch e {
                        case .signedOut, .signInExpired:
                            self.cliFailures[t.id] = nil
                        case .unavailable:
                            self.cliFailures[t.id] = e.isRateLimited
                                ? CLIRefreshPlan.rateLimitedFailures
                                : (self.cliFailures[t.id] ?? 0) + 1
                        }
                    }
                }
                self.cliReading.remove(kind)
                if let desktopBoards = finished.desktopBoards, self.allBoards != desktopBoards {
                    self.allBoards = desktopBoards
                }
                self.setCLI(finished.boards, seq: finished.seq)
                if let pending = self.cliPendingQuota.removeValue(forKey: kind) {
                    self.loadCLIQuota(kind, force: pending.force, only: pending.names.map(Array.init),
                                      respectRateLimit: pending.respectRateLimit)
                }
            }
        }
    }

    /// Have Claude Code renew this account's sign-in (one minimal run of the real CLI), then read
    /// its usage again. Always attempts immediately when triggered from the row's button.
    func renewCLISignIn(_ row: CLIRow) {
        guard !isPreview, row.kind == .claude, !isCLIProfileBusy(row.kind, name: row.name) else { return }
        cliRenewing.insert(row.id)
        let cli = self.cli, keychain = self.cliKeychain, coreQueue = self.queue, seqBox = self.cliSeqBox
        let rowID = row.id, rowName = row.name, rowLabel = row.label
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome: Result<Void, CLIQuotaError>
            if let p = try? Self.profile(cli, .claude, rowName) {
                if let binary = Self.realBinary(cli, .claude) {
                    outcome = ClaudeCodeQuota.renewLoginResult(
                        profile: p, claudeBinary: binary,
                        stateDir: cli.env.config + "/renew", force: true,
                        environment: cli.env.augmentedEnvironment()
                    )
                } else {
                    outcome = .failure(.unavailable(L.cliNotFound(.claude)))
                }
            } else {
                outcome = .failure(.unavailable(L.cliGone(rowName)))
            }
            coreQueue.async {
                let boards = Self.readCLI(cli, keychain)
                let seq = seqBox.next()
                Task { @MainActor in
                    self.cliRenewing.remove(rowID)
                    switch outcome {
                    case .success:
                        self.clearCLIQuotaState(rowID, clearAttempt: true)
                        self.setCLI(boards, seq: seq)
                        self.loadCLIQuota(.claude, force: true, only: [rowName])
                    case .failure(let error):
                        self.setCLI(boards, seq: seq)
                        self.banner = Banner(kind: .info, text: L.cliRenewFailed(rowLabel, detail: error.errorDescription))
                    }
                }
            }
        }
    }

    private nonisolated static func sameFile(_ a: String, _ b: String) -> Bool {
        var sa = stat(), sb = stat()
        guard stat(a, &sa) == 0, stat(b, &sb) == 0 else { return false }
        return sa.st_dev == sb.st_dev && sa.st_ino == sb.st_ino
    }

    /// Sign an account in, in Terminal: a one-shot `.command` script (private temp folder, deleted as
    /// it starts) runs `switcher cli login`, which runs the CLI's own sign-in in the account's folder.
    /// The menu picks the sign-in up the next time it opens.
    @discardableResult
    func openSignIn(_ kind: CLIKind, name: String, loginCommand: String?, createdNow: Bool = false) -> Bool {
        if isPreview { return false }
        let mainExec = Bundle.main.executableURL?.path
        let macosDir = Bundle.main.executableURL?.deletingLastPathComponent()
        let helper = macosDir?.appendingPathComponent("switcher-cli").path
        let devSibling = macosDir?.appendingPathComponent("switcher").path
        let bundled = [helper, devSibling].compactMap { $0 }.first { candidate in
            guard CLIShim.isRegularExecutable(candidate) else { return false }
            if let mainExec, Self.sameFile(candidate, mainExec) { return false }
            return true
        }
        let command: String
        if let bundled {
            let flag = createdNow ? " --rollback-if-unsigned" : ""
            command = "exec \(shellQuote(bundled)) cli login \(kind.command) \(shellQuote(name))\(flag)"
        } else if let loginCommand, !loginCommand.isEmpty {
            command = loginCommand
        } else {
            return false
        }
        let exportPath = "export PATH=\(shellQuote(cli.env.augmentedPath()))"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("switcher-sign-in", isDirectory: true)
        let url = dir.appendingPathComponent("sign-in-\(kind.command)-\(UUID().uuidString.prefix(8)).command")
        do {
            try FS.makePrivateDir(dir)
            try FS.atomicWrite(Data("#!/bin/sh\nrm -f \"$0\"\n\(exportPath)\nclear\n\(command)\n".utf8), to: url)
            guard chmod(url.path, 0o700) == 0 else { throw SwitcherError.message("cannot make \(url.path) executable") }
            guard NSWorkspace.shared.open(url) else {
                try? FileManager.default.removeItem(at: url)
                banner = Banner(kind: .error, text: L.cliTerminalOpenFailed)
                return false
            }
            return true
        } catch {
            try? FileManager.default.removeItem(at: url)
            banner = Banner(kind: .error, text: error.localizedDescription)
            return false
        }
    }

    func copy(_ text: String) {
        if isPreview { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: Antigravity parallel sandboxes

    func createSandbox(name: String, alias: String?, linkPolicy: SandboxLinkPolicy, inheritHostConfig: Bool, launchImmediately: Bool) {
        if isPreview { return }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetName = trimmedName.isEmpty ? suggestedSandboxName() : trimmedName
        sandboxBusy.insert(targetName)
        let board = self.board
        queue.async {
            let result = Result<(AntigravitySandbox, pid_t?), Error> {
                let sb = try board.sandboxes.create(
                    name: targetName,
                    alias: alias,
                    linkPolicy: linkPolicy,
                    inheritHostConfig: inheritHostConfig
                )
                let pid = launchImmediately ? try board.sandboxes.launch(sb.name) : nil
                return (sb, pid)
            }
            let updated = board.sandboxBoard()
            Task { @MainActor in
                self.sandboxBusy.remove(targetName)
                self.sandboxes = updated
                switch result {
                case .success(let (sb, pid)):
                    if pid != nil {
                        self.banner = Banner(kind: .success, text: L.sandboxLaunched(sb.label))
                    } else {
                        self.banner = Banner(kind: .success, text: L.sandboxCreated(sb.label))
                    }
                case .failure(let error):
                    self.banner = Banner(kind: .error, text: error.localizedDescription)
                }
            }
        }
    }

    func launchSandbox(_ sandbox: AntigravitySandbox, workspace: String? = nil) {
        if isPreview || sandboxBusy.contains(sandbox.name) { return }
        sandboxBusy.insert(sandbox.name)
        let board = self.board
        let label = displaySandboxLabel(sandbox).title
        let name = sandbox.name
        queue.async {
            let result = Result { try board.sandboxes.launch(name, workspace: workspace) }
            let updated = board.sandboxBoard()
            Task { @MainActor in
                self.sandboxBusy.remove(name)
                self.sandboxes = updated
                switch result {
                case .success:
                    self.banner = Banner(kind: .success, text: L.sandboxLaunched(label))
                case .failure(let error):
                    self.banner = Banner(kind: .error, text: error.localizedDescription)
                }
            }
        }
    }

    func stopSandbox(_ sandbox: AntigravitySandbox, force: Bool = false) {
        if isPreview || sandboxBusy.contains(sandbox.name) { return }
        sandboxBusy.insert(sandbox.name)
        let board = self.board
        let label = displaySandboxLabel(sandbox).title
        let name = sandbox.name
        queue.async {
            let result = Result { try board.sandboxes.stop(name, force: force) }
            let updated = board.sandboxBoard()
            Task { @MainActor in
                self.sandboxBusy.remove(name)
                self.sandboxes = updated
                switch result {
                case .success(let stopped):
                    self.banner = Banner(kind: stopped ? .success : .info, text: stopped ? L.sandboxStopped(label) : L.sandboxAlreadyStopped(label))
                case .failure(let error):
                    self.banner = Banner(kind: .error, text: error.localizedDescription)
                }
            }
        }
    }

    /// Prompts for a project folder (e.g. a dedicated `git worktree`) and launches the sandbox on it.
    func openSandboxFolderPicker(_ sandbox: AntigravitySandbox) {
        if isPreview { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = L.t(
            "Choose a project folder or git worktree to open in \(displaySandboxLabel(sandbox).title).",
            "选择要在 \(displaySandboxLabel(sandbox).title) 中打开的项目目录（建议独立 git worktree）。")
        panel.prompt = L.t("Open", "打开")
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            launchSandbox(sandbox, workspace: url.path)
        }
    }

    /// Opens a fresh macOS Terminal window running `agy` inside this sandbox's isolated environment.
    func openSandboxAgyInTerminal(_ sandbox: AntigravitySandbox) {
        if isPreview { return }
        let board = self.board
        let cliEnv = self.cli.env
        let name = sandbox.name
        let bundled = Bundle.main.url(forAuxiliaryExecutable: "switcher-cli")?.path
        queue.async {
            let result = Result<URL, Error> {
                // Ensure keyring-bypass markers and symlinks are current before Terminal starts.
                _ = try board.sandboxes.agyEnvironment(for: name)
                let command: String
                if let bundled, FileManager.default.isExecutableFile(atPath: bundled) {
                    command = "exec \(shellQuote(bundled)) agy \(shellQuote(name))"
                } else {
                    command = "exec " + board.sandboxes.standaloneAgyCommand(for: name)
                }
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent("switcher-agy", isDirectory: true)
                let url = dir.appendingPathComponent("agy-\(name)-\(UUID().uuidString.prefix(8)).command")
                try FS.makePrivateDir(dir)
                let pathExport = "export PATH=\(shellQuote(CLIShim.enrichedPath(env: cliEnv)))\n"
                let script = "#!/bin/sh\nrm -f \"$0\"\nclear\n\(pathExport)\(command)\n"
                try FS.atomicWrite(Data(script.utf8), to: url)
                guard chmod(url.path, 0o700) == 0 else {
                    throw SwitcherError.message("cannot make \(url.path) executable")
                }
                return url
            }
            Task { @MainActor in
                switch result {
                case .success(let url):
                    NSWorkspace.shared.open(url)
                case .failure(let error):
                    self.banner = Banner(kind: .error, text: error.localizedDescription)
                }
            }
        }
    }

    /// Copies a self-contained `agy` launch command for this sandbox to the clipboard (after ensuring markers exist).
    func copySandboxAgyCommand(_ sandbox: AntigravitySandbox) {
        if isPreview { return }
        let board = self.board
        let name = sandbox.name
        let label = displaySandboxLabel(sandbox).title
        queue.async {
            do {
                _ = try board.sandboxes.agyEnvironment(for: name)
            } catch {
                Task { @MainActor in self.banner = Banner(kind: .error, text: error.localizedDescription) }
                return
            }
            let cmd = board.sandboxes.standaloneAgyCommand(for: name)
            Task { @MainActor in
                self.copy(cmd)
                self.banner = Banner(kind: .success, text: L.sandboxAgyCopied(label))
            }
        }
    }

    func renameSandbox(_ sandbox: AntigravitySandbox, alias: String?) {
        edit { try $0.sandboxes.setAlias(sandbox.name, alias) }
    }

    func setSandboxLinkPolicy(_ sandbox: AntigravitySandbox, policy: SandboxLinkPolicy) {
        let label = displaySandboxLabel(sandbox).title
        let name = sandbox.name
        let board = self.board
        queue.async {
            let result = Result { try board.sandboxes.setLinkPolicy(name, policy) }
            let updated = board.sandboxBoard()
            Task { @MainActor in
                self.sandboxes = updated
                switch result {
                case .success:
                    self.banner = Banner(kind: .success, text: L.sandboxPolicyUpdated(label, policy))
                case .failure(let error):
                    self.banner = Banner(kind: .error, text: error.localizedDescription)
                }
            }
        }
    }

    func healSandbox(_ sandbox: AntigravitySandbox, force: Bool = true) {
        if isPreview || sandboxBusy.contains(sandbox.name) { return }
        sandboxBusy.insert(sandbox.name)
        let board = self.board
        let label = displaySandboxLabel(sandbox).title
        let name = sandbox.name
        queue.async {
            let result = Result { try board.sandboxes.heal(name, force: force) }
            let updated = board.sandboxBoard()
            Task { @MainActor in
                self.sandboxBusy.remove(name)
                self.sandboxes = updated
                switch result {
                case .success(let report):
                    self.banner = Banner(kind: .success, text: L.sandboxHealed(label, locks: report.locksCleaned.count, caches: report.cachesPurged.count))
                case .failure(let error):
                    self.banner = Banner(kind: .error, text: error.localizedDescription)
                }
            }
        }
    }

    func revealSandboxInFinder(_ sandbox: AntigravitySandbox) {
        if isPreview { return }
        NSWorkspace.shared.activateFileViewerSelecting([sandbox.path])
    }

    func removeSandbox(_ sandbox: AntigravitySandbox) {
        if isPreview || sandboxBusy.contains(sandbox.name) { return }
        sandboxBusy.insert(sandbox.name)
        let board = self.board
        let label = displaySandboxLabel(sandbox).title
        let name = sandbox.name
        queue.async {
            let result = Result { try board.sandboxes.remove(name) }
            let updated = board.sandboxBoard()
            Task { @MainActor in
                self.sandboxBusy.remove(name)
                self.sandboxes = updated
                switch result {
                case .success:
                    self.banner = Banner(kind: .success, text: L.sandboxRemoved(label))
                case .failure(let error):
                    self.banner = Banner(kind: .error, text: error.localizedDescription)
                }
            }
        }
    }

    // MARK: Account list

    func favorite(_ items: [CleanupItem], enabled: Bool) {
        let keys = items.compactMap(\.libraryKey)
        if enabled { favorites.formUnion(keys) } else { favorites.subtract(keys) }
        if !isPreview { UserDefaults.standard.set(favorites.sorted(), forKey: "favoriteProfiles") }
    }

    func organize(_ items: [CleanupItem], group: String) {
        let name = group.trimmingCharacters(in: .whitespacesAndNewlines)
        for key in items.compactMap(\.libraryKey) { profileGroups[key] = name.isEmpty ? nil : name }
        if !isPreview { UserDefaults.standard.set(profileGroups, forKey: "profileGroups") }
    }

    private func recordChoice(_ key: String?) {
        guard let key, !isPreview else { return }
        lastChosen[key] = Date()
        UserDefaults.standard.set(lastChosen, forKey: "lastChosen")
    }

    func privateBytes(_ identities: [CLIProfiles.CleanupIdentity]) async -> Int64? {
        guard !isPreview, !identities.isEmpty else { return nil }
        let cli = self.cli
        let work = Task.detached(priority: .utility) { () -> Int64? in
            var total: Int64 = 0
            for identity in identities {
                guard let size = cli.privateFileBytes(identity) else { return nil }
                total += size
            }
            return total
        }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }

    func setAlias(_ p: ProviderID, _ account: String, _ alias: String?) {
        edit { try Roster.edit($0.env) { try $0.setAlias(p, account, alias) } }
    }

    func setDisabled(_ p: ProviderID, _ account: String, _ disabled: Bool) {
        edit { try Roster.edit($0.env) { $0.setDisabled(p, account, disabled) } }
    }

    func move(_ p: ProviderID, _ account: String, to number: Int) {
        edit { try Roster.edit($0.env) { try $0.move(p, account, to: number) } }
    }

    func reorder(_ p: ProviderID, _ account: String, toIndex: Int) {
        guard let rows = board(p)?.rows, rows.indices.contains(toIndex),
              let fullIndex = allBoards.first(where: { $0.provider == p })?.rows.firstIndex(where: { $0.id == rows[toIndex].id }) else { return }
        edit { try Roster.edit($0.env) { try $0.reorder(p, account, toIndex: fullIndex) } }
    }

    func remove(_ p: ProviderID, _ row: AccountRow, completion: @escaping @MainActor () -> Void) {
        guard !isPreview, !isBusy, !row.isCurrent else { completion(); return }
        let board = self.board
        queue.async {
            let result = Result { try board.remove(p, account: row.id, expected: row) }
            let boards = board.board()
            Task { @MainActor in
                self.allBoards = boards
                if case .failure(let error) = result { self.banner = Banner(kind: .error, text: error.localizedDescription) }
                completion()
            }
        }
    }

    func setArchived(_ items: [CleanupItem], archived: Bool) {
        let available = Set(cleanupItems.filter { !archived || !$0.protected }.map(\.archiveKey))
        for key in items.map(\.archiveKey) where available.contains(key) {
            archive.set(key, archived: archived)
        }
        if !isPreview { UserDefaults.standard.set(archive.keys.sorted(), forKey: "archivedProfiles") }
    }

    func cleanUp(_ items: [CleanupItem], completion: @escaping @MainActor ([CleanupItem]) -> Void) {
        guard !isPreview, !isBusy else { completion(items); return }
        let board = self.board, cli = self.cli, keychain = cliKeychain
        var reserved = Set<String>()
        for item in items {
            if case .terminal(let row) = item.target, row.signIn == .out, !row.isActive, !row.isDefault,
               !cliReading.contains(row.kind), !cliStarting.contains(row.kind), !isCLIProfileBusy(row.kind, name: row.name) {
                reserved.insert(row.id)
            }
        }
        let ids = reserved
        cliRemoving.formUnion(ids)
        let seqBox = cliSeqBox
        queue.async {
            let failed = items.filter { item in
                do {
                    switch item.target {
                    case let .desktop(provider, row):
                        try board.remove(provider, account: row.id, lockTimeout: 0, expected: row)
                    case let .terminal(row):
                        guard ids.contains(row.id), let identity = row.cleanupIdentity else { return true }
                        try cli.removeInactive(identity, keychain: keychain)
                    }
                    return false
                } catch { return true }
            }
            // Publish the refreshed lists and the result together so dismissed sheets never show stale rows.
            let boards = board.board()
            let cliBoards = ids.isEmpty ? nil : Self.readCLI(cli, keychain)
            let seq = seqBox.next()
            Task { @MainActor in
                self.cliRemoving.subtract(ids)
                for id in ids { self.clearCLIQuotaState(id, clearAttempt: true) }
                self.allBoards = boards
                if let cliBoards { self.setCLI(cliBoards, seq: seq) }
                completion(failed)
            }
        }
    }

    func importCCSame() {
        let board = self.board
        queue.async {
            let result = Result { try board.importCCSame() }
            Task { @MainActor in
                switch result {
                case .success(let r): self.banner = Banner(kind: .success, text: L.imported(r.logins))
                case .failure(let e): self.banner = Banner(kind: .error, text: e.localizedDescription)
                }
                self.refresh()
            }
        }
    }

    /// List edits take file locks (removing waits up to 30 s for a switch): run them on the core queue.
    private func edit(_ body: @escaping @Sendable (Switchboard) throws -> Void) {
        let board = self.board
        queue.async {
            let result = Result { try body(board) }
            Task { @MainActor in
                if case .failure(let error) = result { self.banner = Banner(kind: .error, text: error.localizedDescription) }
                self.refresh()
            }
        }
    }
}

/// The words on screen, in English and Simplified Chinese, following the user's preference or the system language.
enum L {
    static var zh: Bool { L10n.zh }

    static func t(_ en: String, _ cn: String) -> String { zh ? cn : en }

    static func noOtherAccount(_ app: String) -> String {
        t("No other \(app) account has a saved sign-in yet.", "还没有其他已保存登录的 \(app) 账号。")
    }

    static func signInToAdd(_ app: String) -> String {
        t("\(app) is open on its sign-in page. Sign in to the account to add.", "\(app) 已打开登录页，登录要添加的账号即可。")
    }

    static func switched(_ app: String, _ who: String) -> String {
        t("\(app) is now signed in to \(who).", "\(app) 已切换到 \(who)。")
    }

    static func switchCancelled(_ app: String) -> String {
        t("Cancelled. \(app) was left as it is.", "已取消，\(app) 保持原样。")
    }

    static func imported(_ n: Int) -> String {
        t("Imported \(n) saved sign-in(s) from CC Same.", "已从 CC Same 导入 \(n) 个已保存登录。")
    }

    static func cliRemoveExplained(_ kind: CLIKind) -> String {
        t("Signs this \(kind.displayName) account out and moves its folder to the Trash. Shared sessions and settings stay.",
          "会先退出这个 \(kind.displayName) 账号的登录，再把它的配置文件夹移入废纸篓。共享的会话和设置保持不变。")
    }

    static var shimsInstalled: String {
        t("Terminal shims installed. Open a new terminal for them to take effect.",
          "终端启动器已安装，打开新终端窗口即可生效。")
    }

    static var shimsUninstalled: String {
        t("Terminal shims removed. Your accounts and settings were not touched.",
          "已移除终端启动器，账号与设置均未受影响。")
    }

    static func linksRepaired(_ count: Int) -> String {
        count == 1
            ? t("Restored 1 missing shared link.", "已修复 1 个缺失的共享软链。")
            : t("Restored \(count) missing shared links.", "已修复 \(count) 个缺失的共享软链。")
    }

    static var linksAlreadyGood: String {
        t("All shared configuration links are already in place.", "所有共享配置软链都已就绪，无需修复。")
    }

    static var doctorReportCopied: String {
        t("Copied redacted diagnostic report to clipboard.", "已复制脱敏诊断报告到剪贴板。")
    }

    static func sandboxLinkPolicyName(_ policy: SandboxLinkPolicy) -> String {
        switch policy {
        case .minimal: t("Minimal", "精简")
        case .full: t("Full", "完整")
        case .none: t("None", "无")
        }
    }

    static func sandboxCreated(_ label: String) -> String {
        t("Created sandbox \(label).", "已创建并行分身 \(label)。")
    }

    static func sandboxLaunched(_ label: String) -> String {
        t("Launched Antigravity window for \(label).", "已启动 \(label) 的独立 Antigravity 窗口。")
    }

    static func sandboxStopped(_ label: String) -> String {
        t("Stopped Antigravity window for \(label).", "已停止 \(label) 的独立 Antigravity 窗口。")
    }

    static func sandboxAlreadyStopped(_ label: String) -> String {
        t("\(label) is already stopped.", "\(label) 当前未运行。")
    }

    static func sandboxAgyCopied(_ label: String) -> String {
        t("Copied `agy` launch command for \(label).", "已复制 \(label) 的 agy 启动命令。")
    }

    static func sandboxPolicyUpdated(_ label: String, _ policy: SandboxLinkPolicy) -> String {
        t("Updated link policy for \(label) to \(sandboxLinkPolicyName(policy)).",
          "已将 \(label) 的软链策略更新为「\(sandboxLinkPolicyName(policy))」。")
    }

    static func sandboxHealed(_ label: String, locks: Int, caches: Int) -> String {
        if locks == 0 && caches == 0 {
            return t("Checked \(label): locks and markers look good.", "已检查 \(label)：锁文件与隔离标记均正常。")
        }
        return t("Healed \(label) (cleaned \(locks) lock(s), \(caches) cache(s)).",
                 "已自愈 \(label)（清理 \(locks) 个锁文件、\(caches) 个缓存）。")
    }

    static func sandboxRemoved(_ label: String) -> String {
        t("Moved sandbox \(label) to the Trash.", "已将分身 \(label) 移入废纸篓。")
    }
}
