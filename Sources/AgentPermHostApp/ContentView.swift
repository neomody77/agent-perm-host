import SwiftUI
import AppKit
import SharedProtocol

private enum HostTab: String, CaseIterable, Identifiable {
    case permissions = "权限总览 & 快捷入口"
    case integration = "Agent 接入"
    case logs = "调用日志"

    var id: String { rawValue }
}

public struct ContentView: View {
    @ObservedObject var permissionManager: PermissionManager
    @ObservedObject var serverState: HostServerState

    @State private var selectedTab: HostTab = .permissions
    @State private var copiedTag: String?
    @State private var selfTestOutput: String = ""
    @State private var isRunningSelfTest: Bool = false

    private var mcpSnippet: String {
        return """
{
  "mcpServers": {
    "macos-agent-host": {
      "command": "\(HostPaths.installedCLIPath)",
      "args": ["mcp"]
    }
  }
}
"""
    }

    private let cliSnippet = """
# 查看权限状态
agent-host status

# 通过宿主进程继承 TCC 权限执行命令
agent-host shell "ls -la ~/Library/Safari"
agent-host run -- /usr/bin/python3 script.py

# 截图 / 窗口 / UI 树 / 点击 / 快捷键 / 关闭应用弹窗
agent-host screenshot --out /tmp/screen.png --max-width 1440
agent-host windows
agent-host ui-tree --app "Google Chrome" --depth 5
agent-host ui-click --app "Finder" --title "好"
agent-host click 500 320
agent-host type "你好 Antigravity"
agent-host key "cmd+shift+p"
agent-host dismiss-dialog
"""

    private var promptSnippet: String {
        return """
When running on macOS and encountering TCC permission prompts, Desktop/Documents/Safari access errors, or needing GUI automation (screenshots, Accessibility UI tree, clicks, typing, AppleScript, dismissing app dialogs), use `\(HostPaths.installedCLIPath)` (or the `macos-agent-host` MCP tools) so commands execute under `AgentPermHost.app`'s pre-authorized Responsible Process identity.
- Run privileged CLI commands via: `agent-host shell "<cmd>"` or `agent-host run -- <exe> <args...>`
- Check permissions via: `agent-host status --json`
- Note: macOS system TCC security dialogs cannot be synthetically clicked; if a permission is missing, call `agent-host open-settings <pane>` and notify the user to toggle it once.
"""
    }

    public init(permissionManager: PermissionManager, serverState: HostServerState) {
        self.permissionManager = permissionManager
        self.serverState = serverState
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            if let banner = permissionManager.actionBanner {
                bannerView(banner)
            }

            HStack {
                Picker("", selection: $selectedTab) {
                    ForEach(HostTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 460)
                Spacer()
                Text("自动检测：每 2 秒 · 上次刷新 \(timeString(permissionManager.lastCheckedAt))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)

            Divider()

            Group {
                switch selectedTab {
                case .permissions:
                    permissionsTabView
                case .integration:
                    integrationTabView
                case .logs:
                    logsTabView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 880, minHeight: 680)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Header

    private var headerBar: some View {
        VStack(spacing: 12) {
            HStack(alignment: .center, spacing: 14) {
                Image(systemName: permissionManager.allCoreGranted ? "checkmark.shield.fill" : "shield.lefthalf.filled")
                    .font(.system(size: 38))
                    .foregroundStyle(permissionManager.allCoreGranted ? Color.green : Color.orange)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 10) {
                        Text("AgentPermHost")
                            .font(.title2.bold())
                        Text("macOS Agent 权限宿主")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        readinessPill
                        Text("macOS \(permissionManager.osInfo.shortVersion) · 兼容 14–27+")
                            .font(.caption2)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.blue.opacity(0.12))
                            .foregroundStyle(Color.blue)
                            .clipShape(Capsule())
                    }
                    HStack(spacing: 12) {
                        Label(permissionManager.signingSummary, systemImage: "signature")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Divider().frame(height: 12)
                        HStack(spacing: 5) {
                            Circle()
                                .fill(serverState.isListening ? Color.green : Color.red)
                                .frame(width: 7, height: 7)
                            Text(serverState.isListening
                                 ? "host.sock 运行中 · 已处理 \(serverState.totalHandled) 次"
                                 : (serverState.lastError ?? "host.sock 未启动"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Spacer()
            }

            HStack(spacing: 10) {
                Button {
                    permissionManager.refreshAll(includeActiveProbes: true)
                } label: {
                    Label("刷新检测", systemImage: "arrow.clockwise")
                }

                Button {
                    permissionManager.triggerAllPromptablePermissions()
                } label: {
                    Label("一键触发可弹窗权限", systemImage: "bolt.shield.fill")
                }
                .buttonStyle(.borderedProminent)

                Button {
                    permissionManager.restartApp()
                } label: {
                    Label("重启生效", systemImage: "arrow.triangle.2.circlepath")
                }

                Spacer()

                Toggle(isOn: Binding(
                    get: { permissionManager.loginItemEnabled },
                    set: { permissionManager.setLoginItemEnabled($0) }
                )) {
                    Text("开机自启")
                        .font(.callout)
                }
                .toggleStyle(.switch)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private var readinessPill: some View {
        let ok = permissionManager.allCoreGranted
        return Text(ok
                    ? "核心权限 \(permissionManager.coreGrantedCount)/\(permissionManager.coreTotalCount) 已就绪"
                    : "核心权限 \(permissionManager.coreGrantedCount)/\(permissionManager.coreTotalCount)")
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(ok ? Color.green.opacity(0.16) : Color.orange.opacity(0.18))
            .foregroundStyle(ok ? Color.green : Color.orange)
            .clipShape(Capsule())
    }

    private func bannerView(_ text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(.blue)
            Text(text)
                .font(.caption)
                .lineLimit(2)
            Spacer()
            Button {
                permissionManager.actionBanner = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(Color.blue.opacity(0.08))
    }

    // MARK: - Tab 1: Permissions

    private var permissionsTabView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                sectionHeader(
                    title: PermissionCategory.core.rawValue,
                    subtitle: "一次授权给 AgentPermHost 后，通过 agent-host 执行的 Antigravity / Claude Code / Codex / OpenCode / pi-agent 命令将自动继承这些权限。"
                )

                VStack(spacing: 10) {
                    ForEach(permissionManager.coreItems) { item in
                        permissionCard(item)
                    }
                }

                sectionHeader(
                    title: PermissionCategory.enhanced.rawValue,
                    subtitle: "根据实际工作流按需开启；部分权限（如开发者工具、粘贴板）macOS 不提供只读检测 API。"
                )

                VStack(spacing: 10) {
                    ForEach(permissionManager.enhancedItems) { item in
                        permissionCard(item)
                    }
                }

                // Bottom quick links bar
                VStack(alignment: .leading, spacing: 10) {
                    Text("系统设置全部快捷入口")
                        .font(.headline)
                    HStack(spacing: 10) {
                        ForEach(permissionManager.quickLinks) { link in
                            Button {
                                permissionManager.openSettings(alias: link.alias)
                            } label: {
                                Label(link.title, systemImage: link.icon)
                            }
                        }
                        Spacer()
                        Button {
                            permissionManager.revealAppInFinder()
                        } label: {
                            Label("在 Finder 中显示本 App", systemImage: "folder")
                        }
                    }
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                            .font(.caption)
                        Text("说明：macOS 禁止任何程序用模拟点击操作「系统 TCC 权限弹窗」，因此首次需在此一次性开通。之后远程 Agent 即可免弹窗接管 CLI 与常规桌面操作；「完全磁盘访问」请点左侧「打开设置」并手动勾选本 App。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(14)
                .background(Color(nsColor: .controlBackgroundColor))
                .cornerRadius(10)
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(Color.gray.opacity(0.18), lineWidth: 1)
                )
            }
            .padding(20)
        }
    }

    private func sectionHeader(title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.headline)
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func permissionCard(_ item: PermissionItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                Circle()
                    .fill(statusColor(item.state))
                    .frame(width: 10, height: 10)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(item.title)
                            .font(.system(size: 14, weight: .semibold))
                        Text(item.englishName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        stateBadge(item.state)
                        if item.needsRestartHint && item.state != .granted {
                            Text("开启后需重启")
                                .font(.caption2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.orange.opacity(0.14))
                                .foregroundStyle(.orange)
                                .clipShape(Capsule())
                        }
                    }
                    Text(item.description)
                        .font(.caption)
                        .foregroundStyle(.primary.opacity(0.85))
                    Text(item.detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                HStack(spacing: 8) {
                    if item.canTriggerPrompt {
                        Button("触发授权") {
                            permissionManager.triggerPermission(id: item.id)
                        }
                        .controlSize(.small)
                    }
                    Button("打开设置") {
                        permissionManager.openSettings(alias: item.settingsAlias)
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .tint(item.state == .granted ? .gray : .accentColor)
                }
            }

            if item.id == "automation" {
                Divider()
                HStack(spacing: 6) {
                    Text("常用目标（点击触发该 App 授权）：")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 145), spacing: 8)], alignment: .leading, spacing: 8) {
                    ForEach(permissionManager.automationTargets) { target in
                        Button {
                            permissionManager.triggerAutomationTarget(bundleId: target.bundleId, name: target.name)
                        } label: {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(statusColor(target.state))
                                    .frame(width: 7, height: 7)
                                Text(target.name)
                                    .font(.caption)
                                    .lineLimit(1)
                                Spacer()
                                Text(target.state.label)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color(nsColor: .textBackgroundColor))
                            .cornerRadius(6)
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(statusColor(target.state).opacity(0.35), lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                        .help("\(target.bundleId) — \(target.detail)")
                    }
                }
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor))
        .cornerRadius(10)
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.gray.opacity(0.18), lineWidth: 1)
        )
    }

    // MARK: - Tab 2: Agent Integration

    private var integrationTabView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("统一接入 Antigravity / Claude Code / Codex / OpenCode / pi-agent")
                            .font(.headline)
                        Text("所有 Agent 共享同一个已签名宿主（\(HostPaths.installedCLIPath)），既支持 CLI 继承权限执行，也支持标准 MCP 工具直连。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        runSelfTest()
                    } label: {
                        Label(isRunningSelfTest ? "自检中..." : "运行本机自检", systemImage: "play.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isRunningSelfTest)
                }

                if !selfTestOutput.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("自检结果")
                            .font(.caption.weight(.semibold))
                        Text(selfTestOutput)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(Color(nsColor: .textBackgroundColor))
                            .cornerRadius(8)
                    }
                }

                snippetCard(
                    title: "MCP 配置（Antigravity / Claude Code / Codex / OpenCode 通用）",
                    tag: "mcp",
                    code: mcpSnippet
                )

                snippetCard(
                    title: "CLI 命令速查（pi-agent / Shell / 任意脚本直接调用）",
                    tag: "cli",
                    code: cliSnippet
                )

                snippetCard(
                    title: "写入 AGENTS.md / CLAUDE.md 的系统提示片段",
                    tag: "prompt",
                    code: promptSnippet
                )
            }
            .padding(20)
        }
    }

    private func snippetCard(title: String, tag: String, code: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(code, forType: .string)
                    copiedTag = tag
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        if copiedTag == tag { copiedTag = nil }
                    }
                } label: {
                    Label(copiedTag == tag ? "已复制" : "复制", systemImage: copiedTag == tag ? "checkmark" : "doc.on.doc")
                }
                .controlSize(.small)
            }
            Text(code)
                .font(.system(size: 12, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(Color(nsColor: .textBackgroundColor))
                .cornerRadius(8)
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor))
        .cornerRadius(10)
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.gray.opacity(0.18), lineWidth: 1)
        )
    }

    private func runSelfTest() {
        isRunningSelfTest = true
        selfTestOutput = ""
        DispatchQueue.global(qos: .userInitiated).async {
            var lines: [String] = []
            do {
                let ping = try HostSocketClient.send(method: "ping", autoLaunch: false, timeoutSec: 5)
                lines.append("1. ping: ok=\(ping.ok) \(ping.result?.toJSONString() ?? ping.error ?? "")")

                let run = try HostSocketClient.send(
                    method: "shell",
                    params: ["shell": .string("id -un; echo responsible_test_ok; sw_vers -productVersion")],
                    autoLaunch: false,
                    timeoutSec: 10
                )
                let out = run.result?["stdout"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let exitCode = run.result?["exitCode"]?.intValue ?? -1
                lines.append("2. shell (via host): exit=\(exitCode) output=[\(out.replacingOccurrences(of: "\n", with: " | "))]")

                let apps = try HostSocketClient.send(method: "apps", autoLaunch: false, timeoutSec: 5)
                let count = apps.result?.arrayValue?.count ?? 0
                lines.append("3. apps: 检测到 \(count) 个运行中的桌面应用")
            } catch {
                lines.append("自检失败: \(error.localizedDescription)")
            }
            let summary = lines.joined(separator: "\n")
            DispatchQueue.main.async {
                self.selfTestOutput = summary
                self.isRunningSelfTest = false
            }
        }
    }

    // MARK: - Tab 3: Logs

    private var logsTabView: some View {
        VStack(spacing: 0) {
            HStack {
                Text("最近调用记录（共 \(serverState.totalHandled) 次，显示最新 \(serverState.recentLogs.count) 条）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("清空") {
                    serverState.clearLogs()
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)

            Divider()

            if serverState.recentLogs.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "tray")
                        .font(.largeTitle)
                        .foregroundStyle(.tertiary)
                    Text("暂无外部 Agent 调用记录")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Text("尝试在终端执行 `agent-host status` 或在「Agent 接入」点击「运行本机自检」。")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(serverState.recentLogs) { entry in
                        HStack(spacing: 10) {
                            Text(timeString(entry.timestamp))
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .frame(width: 64, alignment: .leading)
                            Circle()
                                .fill(entry.ok ? Color.green : Color.red)
                                .frame(width: 7, height: 7)
                            Text(entry.method)
                                .font(.system(.caption, design: .monospaced).weight(.semibold))
                                .frame(width: 120, alignment: .leading)
                            Text(entry.ok ? entry.summary : (entry.error ?? entry.summary))
                                .font(.caption)
                                .foregroundStyle(entry.ok ? Color.primary : Color.red)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer()
                            Text("\(entry.durationMs) ms")
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
    }

    // MARK: - Helpers

    private func statusColor(_ state: PermissionState) -> Color {
        switch state {
        case .granted: return .green
        case .denied: return .red
        case .partial: return .orange
        case .notDetermined: return .yellow
        case .manualCheck: return .blue
        }
    }

    private func stateBadge(_ state: PermissionState) -> some View {
        let color = statusColor(state)
        return Text(state.label)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.16))
            .foregroundStyle(color)
            .clipShape(Capsule())
    }

    private func timeString(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        return fmt.string(from: date)
    }
}
