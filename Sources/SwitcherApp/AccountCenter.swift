import SwiftUI
import SwitcherCore

// A Window scene opens at launch on Sonoma. Create the window only on request instead.
@MainActor final class AccountWindow: NSObject, NSWindowDelegate {
    private static let shared = AccountWindow()
    private var current: NSWindow?

    func windowWillClose(_ notification: Notification) { current = nil }

    static func show(_ model: AppModel, settings: OpenSettingsAction) {
        NSApp.activate(ignoringOtherApps: true)
        if let current = shared.current { current.makeKeyAndOrderFront(nil); return }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 676),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Switcher"
        window.contentViewController = NSHostingController(rootView: AccountCenter(model: model, settings: { settings() }))
        window.setContentSize(NSSize(width: 1040, height: 676))
        window.center()
        window.setFrameAutosaveName("AccountCenter")
        window.isReleasedWhenClosed = false
        window.delegate = shared
        shared.current = window
        window.makeKeyAndOrderFront(nil)
    }
}

/// The window owns selection. Refreshing a board must not select a replacement with the same name.
struct AccountCenter: View {
    let model: AppModel
    var settings: () -> Void = {}
    @State private var section: LibrarySection = .all
    @State private var selection = Set<String>()
    @State private var query = ""
    @State private var initialSelection = true
    @State private var adding = false
    @State private var review: [CleanupItem] = []
    @State private var undoArchive: [CleanupItem] = []
    @FocusState private var searching: Bool

    var body: some View {
        let _ = model.language
        let items = model.cleanupItems
        let groups = Set(items.compactMap { $0.libraryKey.flatMap { model.profileGroups[$0] } }).sorted()
        let rows = model.accounts(in: section, query: query, from: items)
        let chosen = rows.filter { selection.contains($0.archiveKey) }
        HSplitView {
            sidebar(items, groups: groups).frame(minWidth: 188, idealWidth: 210, maxWidth: 224)
            directory(rows, count: chosen.count).frame(minWidth: 330, idealWidth: 400)
            VStack(spacing: 0) {
                if let job = model.job {
                    SwitchProgress(job: job, cancel: model.cancelSwitch).padding()
                }
                if let banner = model.banner {
                    BannerView(banner: banner) { model.banner = nil }.padding(12)
                }
                if let kind = CLIKind.allCases.first(where: { model.cliSigningIn[$0] != nil }) {
                    ScrollView { CLISigningInCard(model: model, kind: kind).padding(20) }
                } else if !chosen.isEmpty {
                    AccountInspector(model: model, items: chosen, groups: groups, archived: section == .archived,
                        organize: { archive(chosen) }, review: { review = chosen })
                        .id(chosen.map(\.archiveKey)).disabled(model.isBusy)
                } else {
                    ContentUnavailableView(L.t("Select an account", "选择账号"), systemImage: "person.crop.rectangle.stack",
                        description: Text(L.t("Shift-click a range or ⌘-click individual accounts.", "按住 Shift 连选，或按住 ⌘ 选择多个账号。")))
                }
            }
            .frame(minWidth: 330, idealWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(minWidth: 870, minHeight: 540)
        .onAppear { model.surfaceAppeared(); model.refreshCLI() }
        .onDisappear { model.surfaceDisappeared() }
        .onChange(of: groups) {
            if case .group(let name) = section, !groups.contains(name) { section = .all }
        }
        .onChange(of: section) {
            query = ""
            let first = model.accounts(in: section).first
            selection = first.map { [$0.archiveKey] } ?? []
            initialSelection = first == nil
        }
        .onChange(of: model.hideEmails) { query = "" }
        .onChange(of: rows.map(\.archiveKey), initial: true) { _, keys in
            selection.formIntersection(keys)
            if initialSelection, let first = keys.first { selection = [first]; initialSelection = false }
        }
        .disabled(adding || !review.isEmpty)
        .accessibilityHidden(adding || !review.isEmpty)
        .overlay {
            if adding || !review.isEmpty {
                Color.black.opacity(0.25)
                Group {
                    if adding {
                        AddProfile(model: model, preferred: section) { adding = false }
                    } else {
                        ProfileCleanup(model: model, reviewing: review, close: { review = [] })
                    }
                }
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                .shadow(color: .black.opacity(0.18), radius: 24, y: 8)
            }
        }
        .task(id: model.banner?.id) {
            guard let banner = model.banner, banner.kind == .success else { return }
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled, model.banner?.id == banner.id { model.banner = nil }
        }
    }

    private func sidebar(_ items: [CleanupItem], groups: [String]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Label(L.t("Account Center", "账号中心"), systemImage: "person.crop.square")
                .font(.title3.weight(.semibold)).padding(.horizontal, 18).frame(height: 56)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    links([.all, .favorites, .attention, .missing, .duplicates, .idle, .archived], items)
                    heading(L.t("Applications", "应用"))
                    links(ToolID.allCases.map(LibrarySection.tool), items)
                    if !groups.isEmpty {
                        heading(L.t("Groups", "分组"))
                        links(groups.map(LibrarySection.group), items)
                    }
                }.padding(.horizontal, 10).padding(.bottom, 12)
            }
            Divider()
            HStack(spacing: 14) {
                Button(action: settings) { Label(L.t("Settings", "设置"), systemImage: "gearshape") }
                    .keyboardShortcut(",")
                Spacer()
                Button { model.hideEmails.toggle() } label: {
                    Image(systemName: model.hideEmails ? "eye.slash" : "eye")
                }.help(model.hideEmails ? L.t("Show emails", "显示邮箱") : L.t("Hide emails", "隐藏邮箱"))
                Button { if !model.isPreview { model.refreshAllNow() } } label: {
                    if model.isRefreshing { Spinner(size: 13) } else { Image(systemName: "arrow.clockwise") }
                }.keyboardShortcut("r").disabled(model.isRefreshing || model.isBusy).help(L.t("Refresh", "刷新"))
            }.buttonStyle(.plain).foregroundStyle(.secondary).padding(.horizontal, 16).frame(height: 44)
        }.background(.regularMaterial)
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            .padding(.leading, 10).padding(.top, 16).padding(.bottom, 4)
    }

    private func links(_ sections: [LibrarySection], _ items: [CleanupItem]) -> some View {
        ForEach(sections, id: \.self) { link in
            let count = items.filter { model.matches($0, section: link) }.count
            Button { section = link } label: {
                HStack(spacing: 8) {
                    Image(systemName: link.symbol).frame(width: 18).foregroundStyle(Color.accentColor)
                    Text(model.visibleText(link.title)).lineLimit(1)
                    Spacer(minLength: 0)
                    if count > 0 { Text(String(count)).monospacedDigit().font(.callout).foregroundStyle(.secondary) }
                }.padding(.horizontal, 10).frame(height: 32).contentShape(Rectangle())
                    .background(section == link ? Fill.tint : .clear, in: RoundedRectangle(cornerRadius: 8))
            }.buttonStyle(.plain).accessibilityAddTraits(section == link ? .isSelected : [])
        }
    }

    private func directory(_ rows: [CleanupItem], count: Int) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(model.visibleText(section.title)).font(.title2.bold()).lineLimit(1)
                Text("\(rows.count)").monospacedDigit().foregroundStyle(.secondary)
                Spacer()
                Button { adding = true } label: { Label(L.t("Add", "添加"), systemImage: "plus") }
                    .keyboardShortcut("n").disabled(model.isBusy).buttonStyle(.borderedProminent)
            }.frame(height: 56).padding(.horizontal, 16)
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(L.t("Search accounts, apps or groups", "搜索账号、应用或分组"), text: $query)
                    .textFieldStyle(.plain).focused($searching)
                if query.isEmpty {
                    Button("⌘F") { searching = true }.keyboardShortcut("f").buttonStyle(.plain).foregroundStyle(.secondary)
                } else {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
                        .help(L.t("Clear search", "清除搜索"))
                }
            }
            .padding(.horizontal, 10).frame(height: 31).background(Fill.card, in: RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal, 16).padding(.bottom, 10)
            if section == .idle {
                Text(L.t("Only recorded switches in this app count. Unknown dates are excluded.", "只统计在本应用里选用过的账号，不含时间未知的账号。"))
                    .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 16).padding(.bottom, 10)
            }
            List(selection: $selection) {
                ForEach(rows, id: \.archiveKey) { item in
                    directoryRow(item).tag(item.archiveKey)
                }
            }
            .listStyle(.inset)
            .overlay {
                if rows.isEmpty {
                    ContentUnavailableView(query.isEmpty ? L.t("No accounts here", "这里还没有账号") : L.t("No matches", "没有匹配的账号"),
                                           systemImage: query.isEmpty ? section.symbol : "magnifyingglass")
                }
            }
            Divider()
            HStack {
                if !undoArchive.isEmpty {
                    Text(L.t("\(undoArchive.count) archived", "已归档 \(undoArchive.count) 个"))
                    Button(L.t("Undo", "撤销")) { model.setArchived(undoArchive, archived: false); undoArchive = [] }.buttonStyle(.link)
                } else {
                    Text(L.t("\(count) selected", "已选 \(count) 个"))
                }
                Spacer()
                if section != .archived, rows.contains(where: \.protected) {
                    Button(L.t("Select Unprotected", "仅选未保护项")) {
                        selection = Set(rows.filter { !$0.protected }.map(\.archiveKey))
                    }.buttonStyle(.link).disabled(rows.allSatisfy(\.protected))
                }
                Button(L.t("Select All", "全选")) { selection = Set(rows.map(\.archiveKey)) }
                    .buttonStyle(.link).disabled(rows.isEmpty)
            }.foregroundStyle(.secondary).padding(.horizontal, 16).frame(height: 44)
        }.background(Color(nsColor: .controlBackgroundColor))
    }

    private func directoryRow(_ item: CleanupItem) -> some View {
        let label = model.cleanupLabel(item)
        let pinned = item.libraryKey.map(model.favorites.contains) == true
        return HStack(spacing: 10) {
            Avatar(label: label.title, seed: item.id)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(label.title).font(.body.weight(.medium))
                    if pinned { Image(systemName: "star.fill").font(.caption).foregroundStyle(.yellow) }
                }
                Text(label.detail).foregroundStyle(.secondary).font(.callout)
            }.lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 2)
            if item.health != .ready {
                Text(item.health.title).font(.caption).foregroundStyle(.orange).fixedSize()
            } else if item.current {
                Label(L.t("Active", "使用中"), systemImage: "checkmark").font(.caption.weight(.medium)).fixedSize()
            } else if let percent = item.usedPercent {
                Text("\(model.quotaDisplayMode.shownPercent(used: percent))%" ).monospacedDigit().font(.callout).foregroundStyle(.secondary)
            }
        }.frame(height: 46).contentShape(Rectangle()).help("\(label.title) · \(label.detail)")
    }

    private func archive(_ items: [CleanupItem]) {
        let archiving = section != .archived
        model.setArchived(items, archived: archiving)
        undoArchive = archiving ? items.filter { model.archive.contains($0.archiveKey) } : []
        selection.removeAll()
    }
}
