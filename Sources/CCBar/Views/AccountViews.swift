import CCBarCore
import SwiftUI

/// 新增账号：Claude/Codex 打开终端执行官方登录；Antigravity 支持原生 Google 登录和从 Antigravity Tools 导入
struct AddAccountView: View {
    @EnvironmentObject var state: AppState
    let provider: ProviderID

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    step(1, "当前账号已自动保存", done: true)
                    step(2, provider == .antigravity ? "使用 Google 登录新账号" : "在终端中登录新账号（无需先退出旧账号）")
                    step(3, "cc-bar 自动识别并保存，之后可一键切换")
                }
            }

            if provider == .antigravity {
                antigravityOptions
            } else {
                terminalOption
            }

            Text("凭据加密保存在本机（主密钥位于钥匙串），不会上传到任何地方。")
                .font(.system(size: 10)).foregroundStyle(.tertiary)
        }
    }

    private var terminalOption: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: "terminal").foregroundStyle(provider.accent)
                    Text(provider == .claude ? "claude auth login" : "codex login")
                        .font(.system(size: 12, design: .monospaced))
                    Spacer()
                }
                if state.waitingLogin == provider {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("等待登录完成…在浏览器中授权后会自动返回").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    Button("取消等待") { state.cancelLoginWatch() }
                        .buttonStyle(PillButtonStyle(color: .secondary))
                } else {
                    Button("打开终端登录") { state.startTerminalLogin(provider) }
                        .buttonStyle(PillButtonStyle(color: provider.accent, filled: true))
                }
                Text("提示：切换账号后，已在运行的 \(provider.shortName) 会话需重启才会使用新账号。")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
    }

    private var antigravityOptions: some View {
        VStack(alignment: .leading, spacing: 12) {
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    Label("使用 Google 账号登录", systemImage: "person.crop.circle.badge.plus")
                        .font(.system(size: 12, weight: .semibold))
                    Text("在浏览器中完成授权，新账号会保存到 cc-bar，不影响 agy 当前的登录。")
                        .font(.system(size: 10.5)).foregroundStyle(.secondary)
                    if state.oauthInProgress {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("等待浏览器授权…").font(.system(size: 11)).foregroundStyle(.secondary)
                            Spacer()
                            Button("取消") { state.cancelLoginWatch() }.buttonStyle(PillButtonStyle(color: .secondary))
                        }
                    } else {
                        Button("打开浏览器登录") { state.addAntigravityViaGoogle() }
                            .buttonStyle(PillButtonStyle(color: provider.accent, filled: true))
                    }
                }
            }
            let importable = state.antigravityImportCount
            if importable > 0 {
                Card {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("从 Antigravity Tools 导入").font(.system(size: 12, weight: .semibold))
                            Text("检测到 \(importable) 个账号").font(.system(size: 10.5)).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("导入") { state.importAntigravityTools() }
                            .buttonStyle(PillButtonStyle(color: provider.accent))
                    }
                }
            }
        }
    }

    private func step(_ n: Int, _ text: String, done: Bool = false) -> some View {
        HStack(spacing: 8) {
            ZStack {
                Circle().fill(done ? Color.green.opacity(0.18) : provider.accent.opacity(0.15)).frame(width: 18, height: 18)
                if done {
                    Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.green)
                } else {
                    Text("\(n)").font(.system(size: 10, weight: .bold)).foregroundStyle(provider.accent)
                }
            }
            Text(text).font(.system(size: 11.5))
        }
    }
}

/// 管理账号：备注名、删除
struct ManageAccountsView: View {
    @EnvironmentObject var state: AppState
    let provider: ProviderID
    @State private var editing: String?
    @State private var draft = ""
    @State private var confirmDelete: String?

    var body: some View {
        let accounts = state.states[provider]?.accounts ?? []
        VStack(alignment: .leading, spacing: 10) {
            if accounts.isEmpty {
                Text("还没有保存的账号").font(.system(size: 12)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 60)
            }
            ForEach(accounts) { u in
                Card(padding: 10) {
                    HStack(spacing: 8) {
                        Avatar(text: u.account.displayName, color: provider.accent, size: 24)
                        if editing == u.id {
                            TextField("备注名（留空则显示邮箱）", text: $draft)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 11.5))
                                .onSubmit { commit(u) }
                            Button("保存") { commit(u) }.buttonStyle(PillButtonStyle(color: provider.accent))
                        } else {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 5) {
                                    Text(u.account.displayName).font(.system(size: 12, weight: .medium)).lineLimit(1)
                                    if u.isActive { PlanBadge(plan: "当前", color: .green) }
                                }
                                Text([u.account.label != nil ? u.account.email : nil, u.account.plan,
                                      "添加于 \(u.account.addedAt.formatted(.dateTime.month().day()))"]
                                    .compactMap { $0 }.joined(separator: " · "))
                                    .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            IconButton(symbol: "pencil", help: "备注名") {
                                draft = u.account.label ?? ""
                                editing = u.id
                            }
                            if confirmDelete == u.id {
                                Button("确认删除") { state.remove(u.account); confirmDelete = nil }
                                    .buttonStyle(PillButtonStyle(color: .red, filled: true))
                            } else {
                                IconButton(symbol: "trash", help: u.isActive ? "当前账号无法删除（CLI 仍在使用）" : "删除") {
                                    confirmDelete = u.id
                                }
                                .disabled(u.isActive)
                                .opacity(u.isActive ? 0.35 : 1)
                            }
                        }
                    }
                }
            }
            Button("＋ 添加账号") { state.route = .addAccount(provider) }
                .buttonStyle(PillButtonStyle(color: provider.accent))
        }
    }

    private func commit(_ u: AccountUsage) {
        state.rename(u.account, to: draft)
        editing = nil
    }
}
