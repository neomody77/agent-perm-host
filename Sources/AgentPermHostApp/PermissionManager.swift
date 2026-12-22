import Foundation
import AppKit
import ApplicationServices
import AVFoundation
import Carbon
import CoreGraphics
import Darwin
import Network
import ServiceManagement
import SQLite3
import SharedProtocol

public enum PermissionState: String, Codable {
    case granted
    case denied
    case notDetermined
    case partial
    case manualCheck

    public var label: String {
        switch self {
        case .granted: return "已授权"
        case .denied: return "未授权"
        case .notDetermined: return "待触发"
        case .partial: return "部分授权"
        case .manualCheck: return "需手动确认"
        }
    }
}

public enum PermissionCategory: String, Codable {
    case core = "核心接管权限（建议全部开启）"
    case enhanced = "扩展与系统权限（按需开启）"
}

public struct AutomationTargetStatus: Identifiable, Codable {
    public var id: String { bundleId }
    public let bundleId: String
    public let name: String
    public let state: PermissionState
    public let detail: String
}

public struct PermissionItem: Identifiable, Codable {
    public let id: String
    public let title: String
    public let englishName: String
    public let category: PermissionCategory
    public let description: String
    public let state: PermissionState
    public let detail: String
    public let settingsURL: String
    public let settingsAlias: String
    public let detectionMethod: String
    public let canTriggerPrompt: Bool
    public let needsRestartHint: Bool
}

public struct QuickLinkItem: Identifiable {
    public let id: String
    public let title: String
    public let icon: String
    public let alias: String
    public let url: String
}

@MainActor
public final class PermissionManager: ObservableObject {
    public let osInfo = MacOSVersionInfo.current
    @Published public private(set) var items: [PermissionItem] = []
    @Published public private(set) var automationTargets: [AutomationTargetStatus] = []
    @Published public private(set) var signingSummary: String = "检测签名中..."
    @Published public private(set) var signingTeamId: String = ""
    @Published public private(set) var signingAuthority: String = ""
    @Published public private(set) var lastCheckedAt: Date = Date()
    @Published public private(set) var loginItemEnabled: Bool = false
    @Published public private(set) var devToolsSecurityText: String = "检测中..."
    @Published public private(set) var localNetworkState: PermissionState = .manualCheck
    @Published public private(set) var localNetworkDetail: String = "macOS 无只读探测 API，点击「触发授权」可弹出系统确认框并在设置中登记"
    @Published public var actionBanner: String?

    private var refreshTimer: Timer?
    private var nwBrowser: NWBrowser?
    private var localNetworkWorkItem: DispatchWorkItem?
    private var didCheckDevTools = false
    private var isProbingLocalNetwork = false
    private var didRunSilentSystemEventsCheck = false
    private static let cachedAutomationKey = "cachedGrantedAutomationTargets"
    private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private typealias TCCAccessPreflightFunc = @convention(c) (CFString, CFDictionary?) -> Int32
    private static let tccPreflightFn: TCCAccessPreflightFunc? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/TCC.framework/TCC", RTLD_LAZY),
              let sym = dlsym(handle, "TCCAccessPreflight") else {
            return nil
        }
        return unsafeBitCast(sym, to: TCCAccessPreflightFunc.self)
    }()

    private func tccPreflight(service: String) -> Int32? {
        guard let fn = Self.tccPreflightFn else { return nil }
        return fn(service as CFString, nil)
    }

    public let automationTargetDefinitions: [(bundleId: String, name: String)] = [
        ("com.apple.systemevents", "System Events"),
        ("com.apple.finder", "Finder"),
        ("com.apple.Terminal", "Terminal"),
        ("com.google.Chrome", "Google Chrome"),
        ("com.apple.Safari", "Safari"),
        ("com.apple.systempreferences", "系统设置")
    ]

    public let quickLinks: [QuickLinkItem] = [
        QuickLinkItem(id: "privacy", title: "隐私与安全性总览", icon: "hand.raised.fill", alias: "privacy", url: SettingsURLs.privacyExtensionRoot),
        QuickLinkItem(id: "loginitems", title: "登录项与扩展", icon: "power.circle.fill", alias: "loginitems", url: SettingsURLs.loginItems),
        QuickLinkItem(id: "sharing", title: "共享（SSH / 屏幕共享）", icon: "network", alias: "sharing", url: SettingsURLs.sharing)
    ]

    public var coreItems: [PermissionItem] {
        items.filter { $0.category == .core }
    }

    public var enhancedItems: [PermissionItem] {
        items.filter { $0.category == .enhanced }
    }

    public var coreGrantedCount: Int {
        coreItems.filter { $0.state == .granted }.count
    }

    public var coreTotalCount: Int {
        coreItems.count
    }

    public var allCoreGranted: Bool {
        coreTotalCount > 0 && coreGrantedCount == coreTotalCount
    }

    public init() {
        refreshAll()
        loadSigningInfo()
        checkDevToolsSecurityAsync()
        startAutoRefresh()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.probeLocalNetworkLANAsync()
        }
        ensureSystemEventsRunningForSilentCheck()
    }

    deinit {
        refreshTimer?.invalidate()
        localNetworkWorkItem?.cancel()
        nwBrowser?.cancel()
    }

    public func startAutoRefresh() {
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshAll()
            }
        }
    }

    public func refreshAll(includeActiveProbes: Bool = false) {
        if includeActiveProbes && osInfo.isSequoiaOrLater {
            probeLocalNetworkLANAsync()
        }

        let bundleId = Bundle.main.bundleIdentifier ?? HostPaths.bundleIdentifier
        let fda = checkFullDiskAccess()
        let fdaGranted = (fda.state == .granted)
        let ax = checkAccessibility()
        let screen = checkScreenRecording()
        let input = checkInputMonitoring()
        let autoStatuses = checkAutomationTargets(fdaGranted: fdaGranted, clientBundleId: bundleId)
        self.automationTargets = autoStatuses
        let autoAggregate = aggregateAutomationStatus(autoStatuses)

        let filesItem: PermissionItem
        if fdaGranted {
            filesItem = PermissionItem(
                id: "files_and_folders",
                title: "文件与文件夹",
                englishName: "Files & Folders",
                category: .enhanced,
                description: "访问桌面、文稿、下载等受保护目录。",
                state: .granted,
                detail: "已由「完全磁盘访问」全面覆盖，无需逐个目录授权",
                settingsURL: SettingsURLs.filesAndFolders,
                settingsAlias: "files",
                detectionMethod: "inherited_fda",
                canTriggerPrompt: false,
                needsRestartHint: false
            )
        } else {
            filesItem = PermissionItem(
                id: "files_and_folders",
                title: "文件与文件夹",
                englishName: "Files & Folders",
                category: .enhanced,
                description: "访问桌面、文稿、下载等受保护目录。",
                state: .notDetermined,
                detail: "建议直接开启上方「完全磁盘访问」以一次覆盖所有目录",
                settingsURL: SettingsURLs.filesAndFolders,
                settingsAlias: "files",
                detectionMethod: "manual_check",
                canTriggerPrompt: false,
                needsRestartHint: false
            )
        }

        let devToolsItem: PermissionItem
        if let preflight = tccPreflight(service: "kTCCServiceDeveloperTool") {
            switch preflight {
            case 0:
                devToolsItem = PermissionItem(
                    id: "developer_tools",
                    title: "开发者工具",
                    englishName: "Developer Tools",
                    category: .enhanced,
                    description: "允许无额外安全提示地运行本地未签名/开发态构建产物。",
                    state: .granted,
                    detail: "TCC 预检已授权 (kTCCServiceDeveloperTool) · \(devToolsSecurityText)",
                    settingsURL: SettingsURLs.developerTools,
                    settingsAlias: "devtools",
                    detectionMethod: "tcc_preflight",
                    canTriggerPrompt: false,
                    needsRestartHint: false
                )
            case 1:
                devToolsItem = PermissionItem(
                    id: "developer_tools",
                    title: "开发者工具",
                    englishName: "Developer Tools",
                    category: .enhanced,
                    description: "允许无额外安全提示地运行本地未签名/开发态构建产物。",
                    state: .denied,
                    detail: "\(devToolsSecurityText) · 未在「Developer Tools」中勾选本 App",
                    settingsURL: SettingsURLs.developerTools,
                    settingsAlias: "devtools",
                    detectionMethod: "tcc_preflight",
                    canTriggerPrompt: false,
                    needsRestartHint: false
                )
            default:
                devToolsItem = PermissionItem(
                    id: "developer_tools",
                    title: "开发者工具",
                    englishName: "Developer Tools",
                    category: .enhanced,
                    description: "允许无额外安全提示地运行本地未签名/开发态构建产物。",
                    state: .notDetermined,
                    detail: "\(devToolsSecurityText) · 尚未在「Developer Tools」中勾选本 App",
                    settingsURL: SettingsURLs.developerTools,
                    settingsAlias: "devtools",
                    detectionMethod: "tcc_preflight",
                    canTriggerPrompt: false,
                    needsRestartHint: false
                )
            }
        } else if fdaGranted {
            switch querySystemTCC(service: "kTCCServiceDeveloperTool", client: bundleId) {
            case 2:
                devToolsItem = PermissionItem(
                    id: "developer_tools",
                    title: "开发者工具",
                    englishName: "Developer Tools",
                    category: .enhanced,
                    description: "允许无额外安全提示地运行本地未签名/开发态构建产物。",
                    state: .granted,
                    detail: "TCC.db 已确认授权 (kTCCServiceDeveloperTool=2) · \(devToolsSecurityText)",
                    settingsURL: SettingsURLs.developerTools,
                    settingsAlias: "devtools",
                    detectionMethod: "tcc_db",
                    canTriggerPrompt: false,
                    needsRestartHint: false
                )
            case 0:
                devToolsItem = PermissionItem(
                    id: "developer_tools",
                    title: "开发者工具",
                    englishName: "Developer Tools",
                    category: .enhanced,
                    description: "允许无额外安全提示地运行本地未签名/开发态构建产物。",
                    state: .denied,
                    detail: "TCC.db 状态为拒绝 · 请在「Developer Tools」中勾选本 App",
                    settingsURL: SettingsURLs.developerTools,
                    settingsAlias: "devtools",
                    detectionMethod: "tcc_db",
                    canTriggerPrompt: false,
                    needsRestartHint: false
                )
            default:
                devToolsItem = PermissionItem(
                    id: "developer_tools",
                    title: "开发者工具",
                    englishName: "Developer Tools",
                    category: .enhanced,
                    description: "允许无额外安全提示地运行本地未签名/开发态构建产物。",
                    state: .notDetermined,
                    detail: "\(devToolsSecurityText) · 尚未在「Developer Tools」中勾选本 App",
                    settingsURL: SettingsURLs.developerTools,
                    settingsAlias: "devtools",
                    detectionMethod: "tcc_db",
                    canTriggerPrompt: false,
                    needsRestartHint: false
                )
            }
        } else {
            devToolsItem = PermissionItem(
                id: "developer_tools",
                title: "开发者工具",
                englishName: "Developer Tools",
                category: .enhanced,
                description: "允许无额外安全提示地运行本地未签名/开发态构建产物。",
                state: .manualCheck,
                detail: "\(devToolsSecurityText) · 开启完全磁盘访问后可自动检测，或点右侧打开设置确认",
                settingsURL: SettingsURLs.developerTools,
                settingsAlias: "devtools",
                detectionMethod: "manual_check",
                canTriggerPrompt: false,
                needsRestartHint: false
            )
        }

        let appManagementItem: PermissionItem
        if let preflight = tccPreflight(service: "kTCCServiceSystemPolicyAppBundles") {
            switch preflight {
            case 0:
                appManagementItem = PermissionItem(
                    id: "app_management",
                    title: "App 管理",
                    englishName: "App Management",
                    category: .enhanced,
                    description: "允许 Agent 更新或替换 /Applications 下的其他应用（按需开启）。",
                    state: .granted,
                    detail: "TCC 预检已授权 (kTCCServiceSystemPolicyAppBundles)",
                    settingsURL: SettingsURLs.appManagement,
                    settingsAlias: "appmanagement",
                    detectionMethod: "tcc_preflight",
                    canTriggerPrompt: false,
                    needsRestartHint: false
                )
            case 1:
                appManagementItem = PermissionItem(
                    id: "app_management",
                    title: "App 管理",
                    englishName: "App Management",
                    category: .enhanced,
                    description: "允许 Agent 更新或替换 /Applications 下的其他应用（按需开启）。",
                    state: .denied,
                    detail: "未授权 · 请在「App Management」中勾选本 App",
                    settingsURL: SettingsURLs.appManagement,
                    settingsAlias: "appmanagement",
                    detectionMethod: "tcc_preflight",
                    canTriggerPrompt: false,
                    needsRestartHint: false
                )
            default:
                appManagementItem = PermissionItem(
                    id: "app_management",
                    title: "App 管理",
                    englishName: "App Management",
                    category: .enhanced,
                    description: "允许 Agent 更新或替换 /Applications 下的其他应用（按需开启）。",
                    state: .notDetermined,
                    detail: "尚未授权（仅在需要自动替换 /Applications 下其他 App 时开启）",
                    settingsURL: SettingsURLs.appManagement,
                    settingsAlias: "appmanagement",
                    detectionMethod: "tcc_preflight",
                    canTriggerPrompt: false,
                    needsRestartHint: false
                )
            }
        } else if fdaGranted {
            switch querySystemTCC(service: "kTCCServiceSystemPolicyAppBundles", client: bundleId) {
            case 2:
                appManagementItem = PermissionItem(
                    id: "app_management",
                    title: "App 管理",
                    englishName: "App Management",
                    category: .enhanced,
                    description: "允许 Agent 更新或替换 /Applications 下的其他应用（按需开启）。",
                    state: .granted,
                    detail: "TCC.db 已确认授权 (kTCCServiceSystemPolicyAppBundles=2)",
                    settingsURL: SettingsURLs.appManagement,
                    settingsAlias: "appmanagement",
                    detectionMethod: "tcc_db",
                    canTriggerPrompt: false,
                    needsRestartHint: false
                )
            case 0:
                appManagementItem = PermissionItem(
                    id: "app_management",
                    title: "App 管理",
                    englishName: "App Management",
                    category: .enhanced,
                    description: "允许 Agent 更新或替换 /Applications 下的其他应用（按需开启）。",
                    state: .denied,
                    detail: "TCC.db 状态为拒绝 · 请在「App Management」中勾选本 App",
                    settingsURL: SettingsURLs.appManagement,
                    settingsAlias: "appmanagement",
                    detectionMethod: "tcc_db",
                    canTriggerPrompt: false,
                    needsRestartHint: false
                )
            default:
                appManagementItem = PermissionItem(
                    id: "app_management",
                    title: "App 管理",
                    englishName: "App Management",
                    category: .enhanced,
                    description: "允许 Agent 更新或替换 /Applications 下的其他应用（按需开启）。",
                    state: .notDetermined,
                    detail: "未授权（仅在需要自动替换 /Applications 下其他 App 时开启）",
                    settingsURL: SettingsURLs.appManagement,
                    settingsAlias: "appmanagement",
                    detectionMethod: "tcc_db",
                    canTriggerPrompt: false,
                    needsRestartHint: false
                )
            }
        } else {
            appManagementItem = PermissionItem(
                id: "app_management",
                title: "App 管理",
                englishName: "App Management",
                category: .enhanced,
                description: "允许 Agent 更新或替换 /Applications 下的其他应用（按需开启）。",
                state: .manualCheck,
                detail: "开启完全磁盘访问后可自动检测，或在设置中手动确认",
                settingsURL: SettingsURLs.appManagement,
                settingsAlias: "appmanagement",
                detectionMethod: "manual_check",
                canTriggerPrompt: false,
                needsRestartHint: false
            )
        }

        let localNetItem: PermissionItem
        if !osInfo.isSequoiaOrLater {
            localNetItem = PermissionItem(
                id: "local_network",
                title: "本地网络",
                englishName: "Local Network",
                category: .enhanced,
                description: "允许 Agent 访问局域网设备、内网服务和 mDNS。",
                state: .granted,
                detail: "macOS \(osInfo.shortVersion) 无需本地网络隐私授权",
                settingsURL: SettingsURLs.localNetwork,
                settingsAlias: "localnetwork",
                detectionMethod: "os_not_required",
                canTriggerPrompt: false,
                needsRestartHint: false
            )
        } else {
            let method = (localNetworkState == .granted || localNetworkState == .denied) ? "lan_probe" : "manual_check"
            localNetItem = PermissionItem(
                id: "local_network",
                title: "本地网络",
                englishName: "Local Network",
                category: .enhanced,
                description: "允许 Agent 访问局域网设备、内网服务和 mDNS。",
                state: localNetworkState,
                detail: localNetworkDetail,
                settingsURL: SettingsURLs.localNetwork,
                settingsAlias: "localnetwork",
                detectionMethod: method,
                canTriggerPrompt: true,
                needsRestartHint: false
            )
        }

        let pasteboardItem = checkPasteboardPermission()

        let camera = checkAVPermission(mediaType: .video, id: "camera", title: "相机", english: "Camera", desc: "按需授权摄像头访问（MDM 不可静默开启）。", alias: "camera", url: SettingsURLs.camera)
        let mic = checkAVPermission(mediaType: .audio, id: "microphone", title: "麦克风", english: "Microphone", desc: "按需授权麦克风录音（MDM 不可静默开启）。", alias: "mic", url: SettingsURLs.microphone)

        self.items = [
            fda,
            ax,
            screen,
            input,
            autoAggregate,
            filesItem,
            devToolsItem,
            appManagementItem,
            localNetItem,
            pasteboardItem,
            camera,
            mic
        ]

        self.loginItemEnabled = (SMAppService.mainApp.status == .enabled)
        self.lastCheckedAt = Date()
    }

    // MARK: - Individual Checks

    private func checkFullDiskAccess() -> PermissionItem {
        if tccPreflight(service: "kTCCServiceSystemPolicyAllFiles") == 0 {
            return PermissionItem(
                id: "full_disk_access",
                title: "完全磁盘访问",
                englishName: "Full Disk Access",
                category: .core,
                description: "核心！开启后覆盖桌面/文稿/下载/Mail/Safari 等目录，大幅减少弹窗。",
                state: .granted,
                detail: "TCC 预检已授权 (kTCCServiceSystemPolicyAllFiles)",
                settingsURL: SettingsURLs.fullDiskAccess,
                settingsAlias: "allfiles",
                detectionMethod: "tcc_preflight",
                canTriggerPrompt: false,
                needsRestartHint: true
            )
        }

        let home = NSHomeDirectory()
        let probes = [
            (home as NSString).appendingPathComponent("Library/Application Support/com.apple.TCC/TCC.db"),
            "/Library/Application Support/com.apple.TCC/TCC.db",
            (home as NSString).appendingPathComponent("Library/Safari/Bookmarks.plist"),
            "/Library/Preferences/com.apple.TimeMachine.plist"
        ]
        var granted = false
        var lastErrno: Int32 = 0
        for path in probes {
            let fd = Darwin.open(path, O_RDONLY)
            if fd >= 0 {
                Darwin.close(fd)
                granted = true
                break
            } else if errno != ENOENT {
                lastErrno = errno
            }
        }
        let detail = granted
            ? "受保护路径只读探测通过（已授权或系统已关闭 SIP）"
            : "受保护路径探测被拒 (errno=\(lastErrno))，请在「Full Disk Access」中勾选本 App"
        return PermissionItem(
            id: "full_disk_access",
            title: "完全磁盘访问",
            englishName: "Full Disk Access",
            category: .core,
            description: "核心！开启后覆盖桌面/文稿/下载/Mail/Safari 等目录，大幅减少弹窗。",
            state: granted ? .granted : .denied,
            detail: detail,
            settingsURL: SettingsURLs.fullDiskAccess,
            settingsAlias: "allfiles",
            detectionMethod: "file_probe",
            canTriggerPrompt: false,
            needsRestartHint: true
        )
    }

    private func checkAccessibility() -> PermissionItem {
        let trusted = AXIsProcessTrusted()
        let note = osInfo.isMacOS27_3OrLater
            ? " · macOS 27.3+ 如遇单 App 被拒，请在 System & App Protection Override 中放行目标"
            : ""
        return PermissionItem(
            id: "accessibility",
            title: "辅助功能",
            englishName: osInfo.accessibilityEnglishName,
            category: .core,
            description: "允许读取 UI 树、点击按钮、发送键盘鼠标事件、关闭普通 App 弹窗。",
            state: trusted ? .granted : .denied,
            detail: (trusted ? "AXIsProcessTrusted() == true" : "未授权：点击「触发授权」或打开设置勾选本 App") + note,
            settingsURL: SettingsURLs.accessibility,
            settingsAlias: "accessibility",
            detectionMethod: "public_api",
            canTriggerPrompt: true,
            needsRestartHint: false
        )
    }

    private func checkScreenRecording() -> PermissionItem {
        let ok = CGPreflightScreenCaptureAccess()
        let seqNote = osInfo.isSequoiaOrLater ? "（macOS 15+ 系统可能周期性要求重新确认）" : ""
        return PermissionItem(
            id: "screen_recording",
            title: "录屏与系统录音",
            englishName: osInfo.screenRecordingEnglishName,
            category: .core,
            description: "允许 ScreenCaptureKit 截图与读取窗口标题，授权后通常需重启生效。\(seqNote)",
            state: ok ? .granted : .denied,
            detail: ok ? "CGPreflightScreenCaptureAccess() == true" : "未授权：开启后请点击顶部「重启生效」\(seqNote)",
            settingsURL: SettingsURLs.screenRecording,
            settingsAlias: "screen",
            detectionMethod: "public_api",
            canTriggerPrompt: true,
            needsRestartHint: true
        )
    }

    private func checkInputMonitoring() -> PermissionItem {
        let ok = CGPreflightListenEventAccess()
        return PermissionItem(
            id: "input_monitoring",
            title: "输入监控",
            englishName: "Input Monitoring",
            category: .core,
            description: "部分键盘监听/事件注射场景需要，建议一并授权。",
            state: ok ? .granted : .denied,
            detail: ok ? "CGPreflightListenEventAccess() == true" : "未授权：可触发弹窗或在设置中勾选本 App",
            settingsURL: SettingsURLs.inputMonitoring,
            settingsAlias: "input",
            detectionMethod: "public_api",
            canTriggerPrompt: true,
            needsRestartHint: true
        )
    }

    private func checkPasteboardPermission() -> PermissionItem {
        if #available(macOS 15.4, *) {
            let behavior = NSPasteboard.general.accessBehavior
            let state: PermissionState
            let detail: String
            switch behavior {
            case .alwaysAllow:
                state = .granted
                detail = "已设为始终允许 (NSPasteboard.accessBehavior == .alwaysAllow)"
            case .alwaysDeny:
                state = .denied
                detail = "已设为拒绝 (.alwaysDeny)，请在「Paste from Other Apps」中修改"
            case .ask:
                state = .partial
                detail = "当前为「每次询问」(.ask)，建议在「Paste from Other Apps」设为始终允许"
            case .default:
                state = .notDetermined
                detail = "当前为系统默认 (.default)，尚未触发剪贴板限制（设置列表在首次触发后出现）"
            @unknown default:
                state = .manualCheck
                detail = "未知剪贴板策略，请在设置中确认"
            }
            return PermissionItem(
                id: "pasteboard",
                title: "粘贴板",
                englishName: osInfo.pasteboardEnglishName,
                category: .enhanced,
                description: "macOS 15.4+ 剪贴板访问控制，减少粘贴文本时的确认弹窗。",
                state: state,
                detail: detail,
                settingsURL: SettingsURLs.pasteboard,
                settingsAlias: "pasteboard",
                detectionMethod: "public_api",
                canTriggerPrompt: false,
                needsRestartHint: false
            )
        } else {
            return PermissionItem(
                id: "pasteboard",
                title: "粘贴板",
                englishName: osInfo.pasteboardEnglishName,
                category: .enhanced,
                description: "macOS 15.4+ 剪贴板访问控制。",
                state: .granted,
                detail: "macOS 15.4 之前无剪贴板隐私限制",
                settingsURL: SettingsURLs.pasteboard,
                settingsAlias: "pasteboard",
                detectionMethod: "os_not_required",
                canTriggerPrompt: false,
                needsRestartHint: false
            )
        }
    }

    private func loadCachedAutomationTargets() -> Set<String> {
        let arr = UserDefaults.standard.stringArray(forKey: Self.cachedAutomationKey) ?? []
        return Set(arr)
    }

    private func saveCachedAutomationTargets(_ set: Set<String>) {
        UserDefaults.standard.set(Array(set).sorted(), forKey: Self.cachedAutomationKey)
    }

    private func querySystemTCC(service: String, client: String) -> Int32? {
        let path = "/Library/Application Support/com.apple.TCC/TCC.db"
        var db: OpaquePointer?
        if sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) != SQLITE_OK {
            if db != nil { sqlite3_close(db); db = nil }
            let uri = "file:/Library/Application%20Support/com.apple.TCC/TCC.db?mode=ro&immutable=1"
            guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
                if db != nil { sqlite3_close(db) }
                return nil
            }
        }
        guard let handle = db else { return nil }
        defer { sqlite3_close(handle) }

        var stmt: OpaquePointer?
        let sql = "SELECT auth_value FROM access WHERE service = ? AND client = ? LIMIT 1"
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else {
            return nil
        }
        defer { sqlite3_finalize(s) }

        sqlite3_bind_text(s, 1, service, -1, sqliteTransient)
        sqlite3_bind_text(s, 2, client, -1, sqliteTransient)

        if sqlite3_step(s) == SQLITE_ROW {
            return sqlite3_column_int(s, 0)
        }
        return nil
    }

    private func queryUserAppleEventsTCC(client: String, targetBundleId: String) -> Int32? {
        let path = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Application Support/com.apple.TCC/TCC.db")
        guard FileManager.default.fileExists(atPath: path) else { return nil }

        var db: OpaquePointer?
        if sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) != SQLITE_OK {
            if db != nil { sqlite3_close(db); db = nil }
            let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
            let uri = "file:\(encoded)?mode=ro&immutable=1"
            guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
                if db != nil { sqlite3_close(db) }
                return nil
            }
        }
        guard let handle = db else { return nil }
        defer { sqlite3_close(handle) }

        var stmt: OpaquePointer?
        let sql = "SELECT auth_value FROM access WHERE service = 'kTCCServiceAppleEvents' AND client = ? AND indirect_object_identifier = ? LIMIT 1"
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else {
            return nil
        }
        defer { sqlite3_finalize(s) }

        sqlite3_bind_text(s, 1, client, -1, sqliteTransient)
        sqlite3_bind_text(s, 2, targetBundleId, -1, sqliteTransient)

        if sqlite3_step(s) == SQLITE_ROW {
            return sqlite3_column_int(s, 0)
        }
        return nil
    }

    private func checkAutomationTargets(fdaGranted: Bool, clientBundleId: String) -> [AutomationTargetStatus] {
        var results: [AutomationTargetStatus] = []
        var cachedGranted = loadCachedAutomationTargets()
        var cacheDirty = false

        for target in automationTargetDefinitions {
            let desc = NSAppleEventDescriptor(bundleIdentifier: target.bundleId)
            guard let aeDesc = desc.aeDesc else {
                results.append(AutomationTargetStatus(
                    bundleId: target.bundleId,
                    name: target.name,
                    state: .notDetermined,
                    detail: "无法创建描述符"
                ))
                continue
            }
            let status = AEDeterminePermissionToAutomateTarget(aeDesc, AEEventClass(typeWildCard), AEEventID(typeWildCard), false)
            switch status {
            case noErr:
                if cachedGranted.insert(target.bundleId).inserted {
                    cacheDirty = true
                }
                results.append(AutomationTargetStatus(
                    bundleId: target.bundleId,
                    name: target.name,
                    state: .granted,
                    detail: "已授权"
                ))
            case OSStatus(errAEEventNotPermitted):
                if cachedGranted.remove(target.bundleId) != nil {
                    cacheDirty = true
                }
                results.append(AutomationTargetStatus(
                    bundleId: target.bundleId,
                    name: target.name,
                    state: .denied,
                    detail: "被拒绝 (-1743)"
                ))
            case OSStatus(errAEEventWouldRequireUserConsent):
                if cachedGranted.remove(target.bundleId) != nil {
                    cacheDirty = true
                }
                results.append(AutomationTargetStatus(
                    bundleId: target.bundleId,
                    name: target.name,
                    state: .notDetermined,
                    detail: "待授权 (-1744)"
                ))
            case OSStatus(procNotFound):
                if fdaGranted, let tccVal = queryUserAppleEventsTCC(client: clientBundleId, targetBundleId: target.bundleId) {
                    if tccVal == 2 {
                        if cachedGranted.insert(target.bundleId).inserted { cacheDirty = true }
                        results.append(AutomationTargetStatus(
                            bundleId: target.bundleId,
                            name: target.name,
                            state: .granted,
                            detail: "已授权（目标未运行，TCC.db 已确认）"
                        ))
                        continue
                    } else if tccVal == 0 {
                        if cachedGranted.remove(target.bundleId) != nil { cacheDirty = true }
                        results.append(AutomationTargetStatus(
                            bundleId: target.bundleId,
                            name: target.name,
                            state: .denied,
                            detail: "被拒绝（TCC.db）"
                        ))
                        continue
                    }
                }
                if cachedGranted.contains(target.bundleId) {
                    results.append(AutomationTargetStatus(
                        bundleId: target.bundleId,
                        name: target.name,
                        state: .granted,
                        detail: "已授权（目标当前未运行，沿用上次验证状态）"
                    ))
                } else {
                    results.append(AutomationTargetStatus(
                        bundleId: target.bundleId,
                        name: target.name,
                        state: .notDetermined,
                        detail: "目标未运行，触发后可检测"
                    ))
                }
            default:
                results.append(AutomationTargetStatus(
                    bundleId: target.bundleId,
                    name: target.name,
                    state: .notDetermined,
                    detail: "OSStatus=\(status)"
                ))
            }
        }
        if cacheDirty {
            saveCachedAutomationTargets(cachedGranted)
        }
        return results
    }

    private func ensureSystemEventsRunningForSilentCheck() {
        guard !didRunSilentSystemEventsCheck else { return }
        didRunSilentSystemEventsCheck = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let bundleId = "com.apple.systemevents"
            let alreadyRunning = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first != nil
            if !alreadyRunning {
                let sysEventsURL = URL(fileURLWithPath: "/System/Library/CoreServices/System Events.app")
                if FileManager.default.fileExists(atPath: sysEventsURL.path) {
                    let config = NSWorkspace.OpenConfiguration()
                    config.activates = false
                    config.hides = true
                    let sem = DispatchSemaphore(value: 0)
                    NSWorkspace.shared.openApplication(at: sysEventsURL, configuration: config) { _, _ in
                        sem.signal()
                    }
                    _ = sem.wait(timeout: .now() + 4.0)
                    usleep(400_000)
                }
            }
            Task { @MainActor in
                self?.refreshAll()
            }
        }
    }

    private func aggregateAutomationStatus(_ targets: [AutomationTargetStatus]) -> PermissionItem {
        let grantedCount = targets.filter { $0.state == .granted }.count
        let deniedCount = targets.filter { $0.state == .denied }.count
        let sysEventsGranted = targets.first(where: { $0.bundleId == "com.apple.systemevents" })?.state == .granted
        let finderGranted = targets.first(where: { $0.bundleId == "com.apple.finder" })?.state == .granted

        let state: PermissionState
        if sysEventsGranted && finderGranted && deniedCount == 0 {
            state = .granted
        } else if grantedCount > 0 {
            state = .partial
        } else if deniedCount > 0 {
            state = .denied
        } else {
            state = .notDetermined
        }

        let detail = "已授权 \(grantedCount)/\(targets.count) 个常用目标（关键：System Events & Finder）；可点下方标签逐个触发"
        return PermissionItem(
            id: "automation",
            title: "自动化 (AppleEvents)",
            englishName: "Automation",
            category: .core,
            description: "按目标 App 成对授权，允许通过 AppleScript / System Events 控制其他应用。",
            state: state,
            detail: detail,
            settingsURL: SettingsURLs.automation,
            settingsAlias: "automation",
            detectionMethod: "public_api",
            canTriggerPrompt: true,
            needsRestartHint: false
        )
    }

    private func checkAVPermission(
        mediaType: AVMediaType,
        id: String,
        title: String,
        english: String,
        desc: String,
        alias: String,
        url: String
    ) -> PermissionItem {
        let status = AVCaptureDevice.authorizationStatus(for: mediaType)
        let state: PermissionState
        let detail: String
        switch status {
        case .authorized:
            state = .granted
            detail = "已授权"
        case .denied:
            state = .denied
            detail = "已被拒绝，请前往系统设置开启"
        case .restricted:
            state = .denied
            detail = "受系统策略限制"
        case .notDetermined:
            state = .notDetermined
            detail = "尚未请求过"
        @unknown default:
            state = .manualCheck
            detail = "未知状态"
        }
        return PermissionItem(
            id: id,
            title: title,
            englishName: english,
            category: .enhanced,
            description: desc,
            state: state,
            detail: detail,
            settingsURL: url,
            settingsAlias: alias,
            detectionMethod: "public_api",
            canTriggerPrompt: true,
            needsRestartHint: false
        )
    }

    // MARK: - Triggers & Actions

    public func openSettings(alias: String) {
        let candidates = SettingsURLs.candidateURLs(for: alias)
        for candidate in candidates {
            if let url = URL(string: candidate), NSWorkspace.shared.open(url) {
                return
            }
        }
        if let fallback = URL(string: SettingsURLs.privacyRoot) {
            NSWorkspace.shared.open(fallback)
        }
    }

    public func openSettings(urlString: String) {
        if let url = URL(string: urlString), NSWorkspace.shared.open(url) {
            return
        }
        openSettings(alias: "privacy")
    }

    public func triggerPermission(id: String) {
        switch id {
        case "accessibility":
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
            setBanner("已触发「辅助功能」权限请求，请在弹出的提示或系统设置中勾选")
        case "screen_recording":
            _ = CGRequestScreenCaptureAccess()
            setBanner("已触发「录屏与系统录音」权限请求，勾选后请点击「重启生效」")
        case "input_monitoring":
            _ = CGRequestListenEventAccess()
            setBanner("已触发「输入监控」权限请求")
        case "automation":
            triggerAutomationTarget(bundleId: "com.apple.systemevents", name: "System Events")
            triggerAutomationTarget(bundleId: "com.apple.finder", name: "Finder")
            setBanner("已在后台触发 System Events 与 Finder 的「自动化」授权请求")
        case "local_network":
            triggerLocalNetworkProbe()
            setBanner("已发起本地网络 Bonjour 探测以触发权限确认")
        case "camera":
            AVCaptureDevice.requestAccess(for: .video) { [weak self] _ in
                Task { @MainActor in self?.refreshAll() }
            }
        case "microphone":
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                Task { @MainActor in self?.refreshAll() }
            }
        case "full_disk_access":
            openSettings(alias: "allfiles")
        default:
            if let item = items.first(where: { $0.id == id }) {
                openSettings(alias: item.settingsAlias)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.refreshAll()
        }
    }

    public func triggerAllPromptablePermissions() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        _ = CGRequestScreenCaptureAccess()
        _ = CGRequestListenEventAccess()
        triggerLocalNetworkProbe()
        triggerAutomationTarget(bundleId: "com.apple.systemevents", name: "System Events")
        triggerAutomationTarget(bundleId: "com.apple.finder", name: "Finder")
        setBanner("已批量触发辅助功能、录屏、输入监控、本地网络和自动化(System Events/Finder)授权；完全磁盘访问需手动打开设置添加本 App")
    }

    public func triggerAutomationTarget(bundleId: String, name: String) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // Ensure target app is launched if it's System Events or Finder (or user explicitly clicked)
            let isRunning = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first != nil
            if !isRunning {
                if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) {
                    let config = NSWorkspace.OpenConfiguration()
                    config.activates = false
                    config.hides = true
                    let sem = DispatchSemaphore(value: 0)
                    NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in
                        sem.signal()
                    }
                    _ = sem.wait(timeout: .now() + 4.0)
                    usleep(400_000)
                }
            }
            let desc = NSAppleEventDescriptor(bundleIdentifier: bundleId)
            if let aeDesc = desc.aeDesc {
                _ = AEDeterminePermissionToAutomateTarget(aeDesc, AEEventClass(typeWildCard), AEEventID(typeWildCard), true)
            }
            Task { @MainActor in
                self?.refreshAll()
            }
        }
    }

    public func triggerLocalNetworkProbe() {
        localNetworkWorkItem?.cancel()
        nwBrowser?.cancel()

        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjour(type: "_http._tcp", domain: nil), using: params)
        self.nwBrowser = browser

        browser.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self = self else { return }
                switch state {
                case .ready:
                    self.localNetworkState = .granted
                    self.localNetworkDetail = "本地网络探测成功（NWBrowser 已就绪）"
                    self.refreshAll()
                case .waiting(let error), .failed(let error):
                    let desc = error.localizedDescription
                    if desc.contains("PolicyDenied") || "\(error)".contains("-65570") {
                        self.localNetworkState = .denied
                        self.localNetworkDetail = "本地网络访问被拒绝，请在设置中开启"
                    } else {
                        self.localNetworkDetail = "探测状态：\(desc)"
                    }
                    self.refreshAll()
                default:
                    break
                }
            }
        }
        browser.start(queue: .global(qos: .utility))

        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.nwBrowser?.cancel()
                self?.nwBrowser = nil
            }
        }
        self.localNetworkWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
        probeLocalNetworkLANAsync()
    }

    public func probeLocalNetworkLANAsync() {
        guard !isProbingLocalNetwork else { return }
        isProbingLocalNetwork = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            defer {
                Task { @MainActor in
                    self?.isProbingLocalNetwork = false
                }
            }

            guard let gateway = Self.detectDefaultGatewayIPv4(), Self.isPrivateIPv4(gateway) else {
                Task { @MainActor in
                    guard let self = self else { return }
                    if self.localNetworkState == .manualCheck {
                        self.localNetworkDetail = "未检测到局域网默认网关，可点击「触发授权」探测"
                        self.refreshAll()
                    }
                }
                return
            }

            let fd = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
            guard fd >= 0 else { return }
            defer { Darwin.close(fd) }

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = UInt16(53).bigEndian
            guard inet_pton(AF_INET, gateway, &addr.sin_addr) == 1 else { return }

            let connectRC = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if connectRC != 0 {
                let err = errno
                if err == EHOSTUNREACH || err == EPERM || err == EACCES {
                    Task { @MainActor in
                        self?.localNetworkState = .denied
                        self?.localNetworkDetail = "局域网访问被拒 (errno=\(err))，请在「Local Network」中开启"
                        self?.refreshAll()
                    }
                }
                return
            }

            var payload: UInt8 = 0
            let sent = Darwin.send(fd, &payload, 1, 0)
            if sent >= 0 {
                var localAddr = sockaddr_in()
                var localLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                var localIP = "local"
                let nameRC = withUnsafeMutablePointer(to: &localAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        Darwin.getsockname(fd, sockPtr, &localLen)
                    }
                }
                if nameRC == 0, inet_ntop(AF_INET, &localAddr.sin_addr, &ipBuf, socklen_t(ipBuf.count)) != nil {
                    localIP = String(cString: ipBuf)
                }
                let detail = "局域网探测通过 (\(localIP) → \(gateway))"
                Task { @MainActor in
                    self?.localNetworkState = .granted
                    self?.localNetworkDetail = detail
                    self?.refreshAll()
                }
            } else {
                let err = errno
                if err == EHOSTUNREACH || err == EPERM || err == EACCES {
                    Task { @MainActor in
                        self?.localNetworkState = .denied
                        self?.localNetworkDetail = "局域网访问被拒 (errno=\(err))，请在「Local Network」中开启"
                        self?.refreshAll()
                    }
                }
            }
        }
    }

    nonisolated private static func detectDefaultGatewayIPv4() -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/sbin/route")
        proc.arguments = ["-n", "get", "default"]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = Pipe()
        do {
            try proc.run()
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard let text = String(data: data, encoding: .utf8) else { return nil }
            for line in text.split(separator: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("gateway:") {
                    let ip = trimmed.dropFirst("gateway:".count).trimmingCharacters(in: .whitespaces)
                    if !ip.isEmpty { return ip }
                }
            }
        } catch {
            return nil
        }
        return nil
    }

    nonisolated private static func isPrivateIPv4(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ $0 >= 0 && $0 <= 255 }) else { return false }
        if parts[0] == 10 { return true }
        if parts[0] == 192 && parts[1] == 168 { return true }
        if parts[0] == 172 && (16...31).contains(parts[1]) { return true }
        return false
    }

    public func setLoginItemEnabled(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
                setBanner("已开启登录时自动启动 AgentPermHost")
            } else {
                try SMAppService.mainApp.unregister()
                setBanner("已关闭登录时自动启动")
            }
        } catch {
            setBanner("设置开机自启失败：\(error.localizedDescription)")
        }
        self.loginItemEnabled = (SMAppService.mainApp.status == .enabled)
    }

    public func revealAppInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }

    public func restartApp() {
        let bundlePath = Bundle.main.bundlePath
        let escaped = bundlePath.replacingOccurrences(of: "'", with: "'\\''")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", "sleep 0.5 && open -a '\(escaped)'"]
        try? proc.run()
        NSApp.terminate(nil)
    }

    private func setBanner(_ text: String) {
        self.actionBanner = text
    }

    private func loadSigningInfo() {
        let bundlePath = Bundle.main.bundlePath
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            proc.arguments = ["-dv", "--verbose=2", bundlePath]
            let errPipe = Pipe()
            proc.standardOutput = Pipe()
            proc.standardError = errPipe
            var output = ""
            do {
                try proc.run()
                let data = errPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                output = String(data: data, encoding: .utf8) ?? ""
            } catch {
                output = "无法读取签名: \(error.localizedDescription)"
            }

            var authority = ""
            var teamId = ""
            for line in output.split(separator: "\n") {
                if line.hasPrefix("Authority=") && authority.isEmpty {
                    authority = String(line.dropFirst("Authority=".count))
                } else if line.hasPrefix("TeamIdentifier=") {
                    teamId = String(line.dropFirst("TeamIdentifier=".count))
                }
            }
            let summary: String
            if !authority.isEmpty {
                summary = teamId.isEmpty ? authority : "\(authority) [\(teamId)]"
            } else {
                summary = "未检测到签名信息"
            }

            Task { @MainActor in
                self?.signingAuthority = authority
                self?.signingTeamId = teamId
                self?.signingSummary = summary
            }
        }
    }

    private func checkDevToolsSecurityAsync() {
        guard !didCheckDevTools else { return }
        didCheckDevTools = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/sbin/DevToolsSecurity")
            proc.arguments = ["-status"]
            let outPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = Pipe()
            var statusText = "无法读取 DevToolsSecurity"
            do {
                try proc.run()
                let data = outPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                let raw = (String(data: data, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if raw.contains("enabled") {
                    statusText = "系统开发者模式已启用"
                } else if raw.contains("disabled") {
                    statusText = "系统开发者模式未启用"
                } else if !raw.isEmpty {
                    statusText = raw
                }
            } catch {
                statusText = "DevToolsSecurity 检测失败"
            }
            Task { @MainActor in
                self?.devToolsSecurityText = statusText
                self?.refreshAll()
            }
        }
    }

    public func exportStatusJSON(socketPath: String, requestCount: Int) -> JSONValue {
        let permArray: [JSONValue] = items.map { item in
            .object([
                "id": .string(item.id),
                "title": .string(item.title),
                "englishName": .string(item.englishName),
                "category": .string(item.category == .core ? "core" : "enhanced"),
                "state": .string(item.state.rawValue),
                "label": .string(item.state.label),
                "detail": .string(item.detail),
                "detectionMethod": .string(item.detectionMethod),
                "settingsAlias": .string(item.settingsAlias),
                "settingsURL": .string(item.settingsURL),
                "canTriggerPrompt": .bool(item.canTriggerPrompt),
                "needsRestartHint": .bool(item.needsRestartHint)
            ])
        }

        let targetArray: [JSONValue] = automationTargets.map { target in
            .object([
                "bundleId": .string(target.bundleId),
                "name": .string(target.name),
                "state": .string(target.state.rawValue),
                "detail": .string(target.detail)
            ])
        }

        return .object([
            "host": .object([
                "name": .string("AgentPermHost"),
                "bundleId": .string(Bundle.main.bundleIdentifier ?? HostPaths.bundleIdentifier),
                "bundlePath": .string(Bundle.main.bundlePath),
                "pid": .int(Int(getpid())),
                "socketPath": .string(socketPath),
                "signingSummary": .string(signingSummary),
                "signingAuthority": .string(signingAuthority),
                "signingTeamId": .string(signingTeamId),
                "loginItemEnabled": .bool(loginItemEnabled),
                "handledRequests": .int(requestCount),
                "macosVersion": .string(ProcessInfo.processInfo.operatingSystemVersionString),
                "os": osInfo.toJSONValue()
            ]),
            "summary": .object([
                "coreGranted": .int(coreGrantedCount),
                "coreTotal": .int(coreTotalCount),
                "allCoreGranted": .bool(allCoreGranted)
            ]),
            "permissions": .array(permArray),
            "automationTargets": .array(targetArray)
        ])
    }
}
