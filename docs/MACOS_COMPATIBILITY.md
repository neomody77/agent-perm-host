# macOS 跨版本 TCC 权限与兼容参考

本文档整理了 **AgentPermHost** 支持 **macOS 14 (Sonoma) / 15 (Sequoia) / 26 (Tahoe) / 27.0+ / 27.3+** 所依据的 Apple 官方文档与 GitHub 社区资料。

## 1. 设计目标
- 日常工作流以 **SSH + CLI** 为主；`AgentPermHost.app` 仅作为极简、签名固定的 **UI 授权宿主**（Responsible Process），解决 SSH 下无法绕过的 macOS TCC 权限墙。
- 不依赖单一版本的私有磁盘路径（例如用户 `TCC.db`），采用 **4 级降级检测链**：
  1. `public_api`：官方公开 API
  2. `tcc_preflight`：动态 `dlopen/dlsym` 调用 `TCC.framework` 的 `TCCAccessPreflight`（符号缺失时自动降级，绝不崩溃）
  3. `file_probe` / `lan_probe` / `tcc_db`：无破坏性真实行为探测或系统 `TCC.db` 只读回退
  4. `manual_check`：无法探测时诚实标记，引导用户点击设置快捷入口确认

## 2. 跨版本权限与设置面板对照矩阵

| 权限项 | URL Anchor | macOS 14 (Sonoma) | macOS 15 (Sequoia) | macOS 26 (Tahoe) | macOS 27.0 | macOS 27.3+ (预期) | 当前检测方式 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| 完全磁盘访问 | `Privacy_AllFiles` | Full Disk Access | Full Disk Access | Full Disk Access | Full Disk Access | Full Disk Access | `tcc_preflight` → `file_probe` |
| 辅助功能 | `Privacy_Accessibility` | Accessibility | Accessibility | Accessibility | **Device Control and Data Access** | 拆分为 Accessibility & **System & App Protection Override** | `public_api` (`AXIsProcessTrusted`) |
| 录屏与系统录音 | `Privacy_ScreenCapture` | Screen Recording | 新增周期性二次确认 | Screen & System Audio Recording | Screen & System Audio Recording（另有独立 Remote Desktop） | 同左 | `public_api` (`CGPreflightScreenCaptureAccess`) |
| 输入监控 | `Privacy_ListenEvent` | Input Monitoring | Input Monitoring | Input Monitoring | Input Monitoring | Input Monitoring | `public_api` (`CGPreflightListenEventAccess`) |
| 自动化 | `Privacy_Automation` | 按目标 App 授权 | 同左 | 同左 | 用户 `TCC.db` 迁入 ProtectedSystem 容器 | 按目标细粒度管控 | `public_api` + 缓存 + 静默启动 `System Events` |
| 开发者工具 | `Privacy_DevTools` | Developer Tools | Developer Tools | Developer Tools | Developer Tools | Developer Tools | `tcc_preflight` → `tcc_db` → `manual_check` |
| App 管理 | `Privacy_AppBundles` | App Management | App Management | App Management | 存放在受保护用户 TCC 容器 | 同左 | `tcc_preflight` → `tcc_db` → `manual_check` |
| 本地网络 | `Privacy_LocalNetwork` | 无需授权 | 新增 Local Network | Local Network | Local Network | Local Network | `<15`: `os_not_required`；`≥15`: `lan_probe` |
| 粘贴板 | `Privacy_Pasteboard` | 无限制 | 15.4+ 引入 `NSPasteboard.accessBehavior` | Paste from Other Apps | 默认隐藏未触发 App 列表 | 同左 | `<15.4`: `os_not_required`；`≥15.4`: `public_api` |
| 相机 / 麦克风 | `Privacy_Camera` / `Privacy_Microphone` | Camera / Microphone | 同左 | 同左 | 同左 | 同左 | `public_api` (`AVCaptureDevice`) |

## 3. URL Scheme 多级回退策略
参考 `bvanpeski/SystemPreferences` 与本机/远程 `SecurityPrivacyExtension.appex` 实测，所有快捷入口按以下顺序尝试打开：
1. `x-apple.systempreferences:com.apple.preference.security?<Anchor>`
2. `x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?<Anchor>`
3. `x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension`
4. `x-apple.systempreferences:com.apple.preference.security?Privacy`

升级新 macOS 后可自查新面板标识：
```bash
plutil -p "/System/Applications/System Settings.app/Contents/Resources/Sidebar.plist"
strings /System/Library/ExtensionKit/Extensions/SecurityPrivacyExtension.appex/Contents/MacOS/SecurityPrivacyExtension | grep -E "^Privacy_|^privacy-" | sort -u
```

## 4. 官方文档参考
- macOS Release Notes: `https://developer.apple.com/documentation/macos-release-notes`
- TN3179 Understanding local network privacy: `https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy`
- Protected Resources (`Info.plist`): `https://developer.apple.com/documentation/bundleresources/information-property-list/protected_resources`
- Privacy Preferences Policy Control (PPPC): `https://developer.apple.com/documentation/devicemanagement/privacypreferencespolicycontrol`
- ScreenCaptureKit: `https://developer.apple.com/documentation/screencapturekit`
- Pasteboard privacy preview: `defaults write <bundleId> EnablePasteboardPrivacyDeveloperPreview -bool yes`

## 5. GitHub 社区参考
- `bvanpeski/SystemPreferences` — macOS 系统设置 URL Scheme 跨版本对照库
- `openclaw/Peekaboo`（`PeekabooBridge`）— GUI 宿主持权 + Unix Socket 权限代理架构
- `openclaw/AXorcist` — Swift `AXUIElement` 封装与 `AXPermissionHelpers`
- `tomacco/agents-mission-control` — 菜单栏宿主 spawn 子进程继承 TCC 权限模式
- `inket/FullDiskAccess` / `MacPaw/PermissionsKit` — Swift 权限探测包
- `jamf/PPPC-Utility` / `carlashley/tccprofile` / `micromdm/nanomdm` — PPPC 预授权与 MDM 工具链
- `cirruslabs/tart` / `trycua/lume` — Apple Silicon 自动化 macOS VM 沙盒方案
- `pqrs-org/Karabiner-DriverKit-VirtualHIDDevice` / `promptctl/vhid` — DriverKit 虚拟键鼠 HID
