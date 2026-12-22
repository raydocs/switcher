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
    @State private var inspecting = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorScheme) private var scheme
    @State private var adding = false
    @State private var review: [CleanupItem] = []
    @State private var undoArchive: [CleanupItem] = []
    @FocusState private var searching: Bool

    var body: some View {
        let _ = model.language
        let items = model.cleanupItems
        let groups = Set(items.compactMap { $0.libraryKey.flatMap { model.profileGroups[$0] } }).sorted()
        let rows = model.accounts(in: section, query: query, from: items)
        let chosen = LibrarySelection(rows: rows, keys: selection)
        let signingIn = CLIKind.allCases.first { model.cliSigningIn[$0] != nil }
        let showingDetails = signingIn != nil || (inspecting && !chosen.items.isEmpty)
        HStack(spacing: 0) {
            sidebar(items, groups: groups).frame(width: 204)
            directory(rows, chosen: chosen)
        }
        .frame(minWidth: 900, minHeight: 556)
        .disabled(showingDetails).accessibilityHidden(showingDetails)
        .overlay {
            if showingDetails {
                Color.black.opacity(0.18).onTapGesture { inspecting = false }.transition(.opacity)
            }
        }
        .overlay(alignment: .trailing) {
            if showingDetails {
                VStack(spacing: 0) {
                    if let kind = signingIn {
                        ScrollView { CLISigningInCard(model: model, kind: kind).padding(20) }
                    } else {
                        AccountInspector(model: model, items: chosen.items, groups: groups, archived: section == .archived,
                            organize: { archive(chosen.items) }, review: { review = chosen.items }, close: { inspecting = false })
                            .id(chosen.items.map(\.archiveKey))
                    }
                }
                .frame(width: 388).frame(maxHeight: .infinity)
                .background(panelMaterial).shadow(color: .black.opacity(0.16), radius: 18, x: -5)
                .transition(reduceMotion ? .identity : .move(edge: .trailing))
            }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: showingDetails)
        .disabled(model.isBusy)
        .overlay(alignment: .top) {
            if let job = model.job {
                SwitchProgress(job: job, cancel: model.cancelSwitch).padding().frame(width: 400)
                    .background(panelMaterial, in: RoundedRectangle(cornerRadius: 14)).padding(12)
            } else if let banner = model.banner {
                BannerView(banner: banner) { model.banner = nil }.frame(maxWidth: 440)
                    .background(panelMaterial, in: RoundedRectangle(cornerRadius: 10)).padding(12)
            }
        }
        .onAppear { model.surfaceAppeared(); model.refreshCLI() }
        .onDisappear { model.surfaceDisappeared() }
        .onChange(of: groups) {
            if case .group(let name) = section, !groups.contains(name) { section = .all }
        }
        .onChange(of: section) { query = ""; selection.removeAll() }
        .onChange(of: model.hideEmails) { query = "" }
        .onChange(of: rows.map(\.archiveKey), initial: true) { _, keys in
            selection.formIntersection(keys)
            if selection.isEmpty { inspecting = false }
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
                .background(panelMaterial, in: RoundedRectangle(cornerRadius: 16))
                .shadow(color: .black.opacity(0.18), radius: 24, y: 8)
                .transition(reduceMotion ? .identity : .scale(scale: 0.98).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.16), value: adding || !review.isEmpty)
        .accentColor(.libraryAccent)
        .tint(.libraryAccent)
        .task(id: model.banner?.id) {
            guard let banner = model.banner, banner.kind == .success else { return }
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled, model.banner?.id == banner.id { model.banner = nil }
        }
    }

    private var panelMaterial: AnyShapeStyle {
        solid ? AnyShapeStyle(Color(nsColor: .windowBackgroundColor)) : AnyShapeStyle(.thickMaterial)
    }

    private func sidebar(_ items: [CleanupItem], groups: [String]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    links([.all, .favorites, .missing, .archived], items)
                    heading(L.t("Smart filters", "智能筛选"))
                    links([.attention, .duplicates, .idle], items)
                    heading(L.t("Applications", "应用"))
                    links(ToolID.allCases.map(LibrarySection.tool), items)
                    if !groups.isEmpty {
                        heading(L.t("Groups", "分组"))
                        links(groups.map(LibrarySection.group), items)
                    }
                }.padding(.horizontal, 10).padding(.vertical, 14)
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
            }.buttonStyle(LibraryButton()).foregroundStyle(.secondary).padding(.horizontal, 16).frame(height: 50)
        }.background(panelMaterial)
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
                    Image(systemName: link.symbol).frame(width: 18)
                    Text(model.visibleText(link.title)).lineLimit(1)
                    Spacer(minLength: 0)
                    if count > 0 { Text(String(count)).monospacedDigit().font(.callout).foregroundStyle(.secondary) }
                }.padding(.horizontal, 10).frame(height: 34)
                    .foregroundStyle(section == link ? Color.libraryAccent : Color.primary.opacity(0.84))
                    .fontWeight(section == link ? .semibold : .regular)
            }.buttonStyle(LibraryButton(selected: section == link)).accessibilityAddTraits(section == link ? .isSelected : [])
        }
    }

    private func directory(_ rows: [CleanupItem], chosen: LibrarySelection) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(model.visibleText(section.title)).font(.system(size: 23, weight: .bold)).lineLimit(1)
                Text("\(rows.count)").monospacedDigit().foregroundStyle(.secondary)
                Spacer()
                Button { adding = true } label: {
                    Label(L.t("Add Account", "添加账号"), systemImage: "plus")
                        .fontWeight(.medium).padding(.horizontal, 14).frame(height: 32)
                        .foregroundStyle(scheme == .dark ? Color.black : .white)
                }.keyboardShortcut("n").buttonStyle(LibraryButton())
                    .background(Color.libraryAccent, in: RoundedRectangle(cornerRadius: 8))
            }.frame(height: 70).padding(.horizontal, 24)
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
            .padding(.horizontal, 12).frame(height: 35).background(Fill.card, in: RoundedRectangle(cornerRadius: 9))
            .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(Color.libraryAccent.opacity(searching ? 0.75 : 0)) }
            .padding(.horizontal, 24).padding(.bottom, 8)
            if section == .idle {
                Text(L.t("Only recorded switches in this app count. Unknown dates are excluded.", "只统计在本应用里选用过的账号，不含时间未知的账号。"))
                    .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 16).padding(.bottom, 10)
            }
            HStack(spacing: 12) {
                Text(L.t("Account", "账号")).frame(maxWidth: .infinity, alignment: .leading)
                Text(L.t("Application", "应用")).frame(width: 116, alignment: .leading)
                Text(model.quotaDisplayMode == .used ? L.t("Quota used", "已用额度") : L.t("Remaining", "剩余额度"))
                    .frame(width: 110, alignment: .leading)
                Text(L.t("Status", "状态")).frame(width: 125, alignment: .leading)
                Color.clear.frame(width: 28, height: 1)
            }.font(.callout.weight(.medium)).foregroundStyle(.secondary).frame(height: 32)
                .padding(.leading, 64).padding(.trailing, 38)
            Divider().padding(.horizontal, 24)
            List(selection: $selection) {
                ForEach(rows, id: \.archiveKey) { item in
                    LibraryRow(model: model, item: item, selection: $selection) {
                        selection = [item.archiveKey]
                        inspecting = true
                    }.tag(item.archiveKey).listRowInsets(EdgeInsets())
                }
            }
            .listStyle(.inset).scrollContentBackground(.hidden).padding(.horizontal, 12)
            .contextMenu(forSelectionType: String.self) { keys in
                Button(L.t("Show Details", "显示详情")) { selection = keys; inspecting = true }.disabled(keys.isEmpty)
            } primaryAction: { keys in
                if !keys.isEmpty { selection = keys; inspecting = true }
            }
            .overlay {
                if rows.isEmpty {
                    ContentUnavailableView(query.isEmpty ? L.t("No accounts here", "这里还没有账号") : L.t("No matches", "没有匹配的账号"),
                                           systemImage: query.isEmpty ? section.symbol : "magnifyingglass")
                }
            }
            Divider()
            toolbar(rows, chosen: chosen)
        }.background(scheme == .dark ? Color(white: 0.115) : Color(nsColor: .controlBackgroundColor))
    }

    private func toolbar(_ rows: [CleanupItem], chosen: LibrarySelection) -> some View {
        HStack(spacing: 12) {
            if chosen.items.isEmpty {
                if !undoArchive.isEmpty {
                    Text(L.t("\(undoArchive.count) archived", "已归档 \(undoArchive.count) 个"))
                    Button(L.t("Undo", "撤销")) { model.setArchived(undoArchive, archived: false); undoArchive = [] }.buttonStyle(.link)
                } else {
                    Text(L.t("Double-click for details or check rows to organize.", "双击查看详情，勾选可批量整理。"))
                        .foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
            } else {
                Button { selection.removeAll() } label: {
                    Label(L.t("\(chosen.items.count) selected", "已选 \(chosen.items.count) 个"), systemImage: "xmark.circle")
                }.help(L.t("Clear selection", "取消选择"))
                Spacer()
                Button { inspecting = true } label: { Label(L.t("Details", "详情"), systemImage: "sidebar.right") }
                Button { archive(chosen.items) } label: {
                    Label(section == .archived ? L.t("Restore", "恢复") : L.t("Archive", "归档"), systemImage: "archivebox")
                }.disabled(section != .archived && !chosen.canArchive)
                if section != .archived {
                    Button {
                        if chosen.canReview { review = chosen.items } else { inspecting = true }
                    } label: { Label(L.t("Remove…", "移除…"), systemImage: "trash").foregroundStyle(.red) }
                        .disabled(!chosen.canReview && !(chosen.canArchive && chosen.items.count == 1))
                        .help(L.t("Current and default accounts are protected. Remove signed-in CLI profiles individually.", "当前和默认账号受保护，已登录的终端账号请单独移除。"))
                }
            }
            if section != .archived, rows.contains(where: \.protected) {
                Button(L.t("Select Unprotected", "仅选未保护项")) {
                    selection = Set(rows.filter { !$0.protected }.map(\.archiveKey))
                }.disabled(rows.allSatisfy(\.protected))
            }
            Button(L.t("Select All", "全选")) { selection = Set(rows.map(\.archiveKey)) }.disabled(rows.isEmpty)
        }.buttonStyle(LibraryButton(padded: true)).padding(.horizontal, 20).frame(height: 50).background(panelMaterial)
    }

    private func archive(_ items: [CleanupItem]) {
        inspecting = false
        let archiving = section != .archived
        model.setArchived(items, archived: archiving)
        undoArchive = archiving ? items.filter { model.archive.contains($0.archiveKey) } : []
        selection.removeAll()
    }
}
