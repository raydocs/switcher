import SwiftUI
import SwitcherCore

extension CLIProfiles.Sharing {
    var title: String {
        switch self {
        case .all: L.t("Tools, settings and history", "工具、设置和历史记录")
        case .tools: L.t("Tools only", "仅工具")
        case .none: L.t("No shared files", "不共享文件")
        }
    }
}

struct AddProfile: View {
    let model: AppModel
    @State private var tool: ToolID
    @State private var sharing = CLIProfiles.Sharing.all
    private let dismiss: () -> Void

    init(model: AppModel, preferred: LibrarySection, dismiss: @escaping () -> Void = {}) {
        self.model = model
        self.dismiss = dismiss
        if case .tool(let tool) = preferred { _tool = State(initialValue: tool) }
        else { _tool = State(initialValue: model.selectedTab.tool ?? .claude) }
    }

    private var available: Bool {
        if let kind = tool.cliKind { return model.cliBoard(kind)?.commandFound == true }
        return tool.desktopProvider.flatMap { model.board($0) }?.installed == true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L.t("Add Account", "添加账号")).font(.title2.bold())
            Picker(L.t("Application", "应用"), selection: $tool) {
                ForEach(ToolID.allCases) { Text($0.displayName).tag($0) }
            }
            if let kind = tool.cliKind {
                Picker(L.t("Share with the default profile", "与默认配置共享"), selection: $sharing) {
                    ForEach([CLIProfiles.Sharing.all, .tools, .none], id: \.self) { Text($0.title).tag($0) }
                }.pickerStyle(.radioGroup)
                let tools = switch kind {
                case .claude: "agents, commands, skills"
                case .codex: "skills, rules, prompts"
                case .agy: "skills"
                }
                Text(sharing == .tools ? L.t("Shared folders: \(tools).", "共享目录：\(tools)。") :
                     L.t("Sign-ins stay separate. Continue in your browser.", "登录凭据独立保存。接下来请在浏览器中登录。"))
                    .foregroundStyle(.secondary)
            } else {
                Text(L.t("Save your work. Switcher will quit and reopen \(tool.displayName) for sign-in.", "请先保存工作。Switcher 将退出并重新打开 \(tool.displayName)，供你登录新账号。"))
            }
            if !available { Label(L.t("Application not found", "未找到此应用或命令"), systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button(L.t("Cancel", "取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(tool.cliKind == nil ? L.t("Restart and Sign In", "重启并登录") : L.t("Sign In", "登录")) {
                    dismiss()
                    if let kind = tool.cliKind { model.addCLIAccount(kind, sharing: sharing) }
                    else if let provider = tool.desktopProvider { model.addAccount(provider) }
                }.keyboardShortcut(.defaultAction)
                    .disabled(!available || model.isBusy || !model.cliStarting.isEmpty || !model.cliSigningIn.isEmpty)
            }
        }.padding(24).frame(width: 430)
    }
}
