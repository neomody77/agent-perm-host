import Foundation
import AppKit
import Darwin
import SharedProtocol

public struct HostLogEntry: Identifiable {
    public let id = UUID()
    public let timestamp: Date
    public let method: String
    public let summary: String
    public let ok: Bool
    public let durationMs: Int
    public let error: String?
}

@MainActor
public final class HostServerState: ObservableObject {
    @Published public var isListening: Bool = false
    @Published public var lastError: String?
    @Published public var totalHandled: Int = 0
    @Published public var recentLogs: [HostLogEntry] = []

    public func record(method: String, summary: String, ok: Bool, durationMs: Int, error: String?) {
        totalHandled += 1
        let entry = HostLogEntry(
            timestamp: Date(),
            method: method,
            summary: summary,
            ok: ok,
            durationMs: durationMs,
            error: error
        )
        recentLogs.insert(entry, at: 0)
        if recentLogs.count > 100 {
            recentLogs.removeLast(recentLogs.count - 100)
        }
    }

    public func clearLogs() {
        recentLogs.removeAll()
    }
}

public final class HostServer {
    public let socketPath: String
    public let serverState: HostServerState
    private let permissionManager: PermissionManager
    private var listenFD: Int32 = -1
    private var shouldStop = false
    private let acceptQueue = DispatchQueue(label: "dev.agentpermhost.app.accept", qos: .userInitiated)

    public init(permissionManager: PermissionManager, serverState: HostServerState) {
        self.socketPath = HostPaths.socketPath
        self.permissionManager = permissionManager
        self.serverState = serverState
    }

    public func start() {
        let dirPath = HostPaths.appSupportDir
        do {
            try FileManager.default.createDirectory(
                atPath: dirPath,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            Darwin.chmod(dirPath, 0o700)
        } catch {
            let msg = "创建目录失败: \(error.localizedDescription)"
            Task { @MainActor in
                self.serverState.isListening = false
                self.serverState.lastError = msg
            }
            return
        }

        Darwin.unlink(socketPath)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            let msg = "创建 socket 失败: \(String(cString: strerror(errno)))"
            Task { @MainActor in
                self.serverState.isListening = false
                self.serverState.lastError = msg
            }
            return
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(socketPath.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard utf8.count < maxLen else {
            Darwin.close(fd)
            Task { @MainActor in
                self.serverState.isListening = false
                self.serverState.lastError = "Socket 路径过长"
            }
            return
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            for i in 0..<utf8.count {
                raw[i] = utf8[i]
            }
        }

        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRC == 0 else {
            let msg = "绑定 socket 失败: \(String(cString: strerror(errno)))"
            Darwin.close(fd)
            Task { @MainActor in
                self.serverState.isListening = false
                self.serverState.lastError = msg
            }
            return
        }

        Darwin.chmod(socketPath, 0o600)

        guard Darwin.listen(fd, 64) == 0 else {
            let msg = "监听 socket 失败: \(String(cString: strerror(errno)))"
            Darwin.close(fd)
            Task { @MainActor in
                self.serverState.isListening = false
                self.serverState.lastError = msg
            }
            return
        }

        self.listenFD = fd
        self.shouldStop = false

        Task { @MainActor in
            self.serverState.isListening = true
            self.serverState.lastError = nil
        }

        acceptQueue.async { [weak self] in
            self?.acceptLoop()
        }
    }

    public func stop() {
        shouldStop = true
        if listenFD >= 0 {
            Darwin.close(listenFD)
            listenFD = -1
        }
        Darwin.unlink(socketPath)
        Task { @MainActor in
            self.serverState.isListening = false
        }
    }

    private func acceptLoop() {
        while !shouldStop && listenFD >= 0 {
            var clientAddr = sockaddr()
            var clientLen = socklen_t(MemoryLayout<sockaddr>.size)
            let clientFD = Darwin.accept(listenFD, &clientAddr, &clientLen)
            if clientFD < 0 {
                if errno == EINTR { continue }
                if shouldStop { break }
                usleep(50_000)
                continue
            }

            // Peer UID check: only accept connections from current user.
            var euid: uid_t = 0
            var egid: gid_t = 0
            if Darwin.getpeereid(clientFD, &euid, &egid) != 0 || euid != Darwin.getuid() {
                Darwin.close(clientFD)
                continue
            }

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleClient(fd: clientFD)
            }
        }
    }

    private func handleClient(fd: Int32) {
        defer { Darwin.close(fd) }

        let reqData: Data
        do {
            reqData = try SocketFraming.readLine(fd: fd)
        } catch {
            return
        }

        let req: HostRequest
        do {
            req = try JSONDecoder().decode(HostRequest.self, from: reqData)
        } catch {
            let resp = HostResponse.failure(id: "unknown", error: "无效请求 JSON: \(error.localizedDescription)")
            if let data = try? JSONEncoder().encode(resp) {
                try? SocketFraming.writeLine(fd: fd, data: data)
            }
            return
        }

        let startTime = Date()
        let params = req.params ?? [:]
        let summary = summarize(method: req.method, params: params)

        let resp: HostResponse
        do {
            let result = try dispatch(method: req.method, params: params)
            resp = HostResponse.success(id: req.id, result: result)
        } catch {
            resp = HostResponse.failure(id: req.id, error: error.localizedDescription)
        }

        let durationMs = Int(Date().timeIntervalSince(startTime) * 1000)
        Task { @MainActor in
            self.serverState.record(
                method: req.method,
                summary: summary,
                ok: resp.ok,
                durationMs: durationMs,
                error: resp.error
            )
        }

        if let data = try? JSONEncoder().encode(resp) {
            try? SocketFraming.writeLine(fd: fd, data: data)
        }
    }

    private func summarize(method: String, params: [String: JSONValue]) -> String {
        switch method {
        case "shell":
            let cmd = params["shell"]?.stringValue ?? ""
            return cmd.count > 72 ? String(cmd.prefix(72)) + "..." : cmd
        case "run":
            let exe = params["executable"]?.stringValue ?? ""
            let args = params["args"]?.arrayValue?.compactMap { $0.stringValue }.joined(separator: " ") ?? ""
            let full = "\(exe) \(args)".trimmingCharacters(in: .whitespaces)
            return full.count > 72 ? String(full.prefix(72)) + "..." : full
        case "screenshot":
            if let wid = params["windowId"]?.intValue { return "windowId=\(wid)" }
            return "display=\(params["display"]?.intValue ?? 0)"
        case "activate", "open_app", "ui_tree", "dismiss_dialog":
            return params["app"]?.stringValue ?? params["name"]?.stringValue ?? params["target"]?.stringValue ?? params["bundleId"]?.stringValue ?? "frontmost"
        case "ui_action":
            let target = params["path"]?.stringValue ?? params["title"]?.stringValue ?? params["identifier"]?.stringValue ?? ""
            return "\(params["action"]?.stringValue ?? "AXPress") \(target)"
        case "input_click", "input_move":
            return "(\(params["x"]?.doubleValue ?? 0), \(params["y"]?.doubleValue ?? 0))"
        case "input_key":
            return params["combo"]?.stringValue ?? params["key"]?.stringValue ?? ""
        case "input_type":
            let len = params["text"]?.stringValue?.count ?? 0
            return "text(\(len) chars)"
        case "open_settings":
            return params["target"]?.stringValue ?? ""
        case "applescript":
            let s = params["script"]?.stringValue ?? ""
            return s.count > 60 ? String(s.prefix(60)) + "..." : s
        default:
            return ""
        }
    }

    private func fetchStatusJSON() -> JSONValue {
        let sem = DispatchSemaphore(value: 0)
        var out: JSONValue = .null
        let sock = self.socketPath
        Task { @MainActor in
            if self.permissionManager.localNetworkState == .manualCheck {
                self.permissionManager.probeLocalNetworkLANAsync()
            }
            self.permissionManager.refreshAll()
            out = self.permissionManager.exportStatusJSON(
                socketPath: sock,
                requestCount: self.serverState.totalHandled
            )
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 5.0)
        return out
    }

    private func dispatch(method: String, params: [String: JSONValue]) throws -> JSONValue {
        switch method {
        case "ping":
            return .object(["pong": .bool(true), "pid": .int(Int(getpid()))])
        case "status", "permissions":
            return fetchStatusJSON()
        case "run":
            return try ProcessRunner.run(params: params)
        case "shell":
            var p = params
            if p["shell"] == nil, let cmd = p["command"]?.stringValue {
                p["shell"] = .string(cmd)
            }
            return try ProcessRunner.run(params: p)
        case "screenshot":
            return try AutomationEngine.screenshot(params: params)
        case "windows":
            return AutomationEngine.listWindows(params: params)
        case "apps":
            return AutomationEngine.listApps(params: params)
        case "activate":
            return try AutomationEngine.activateApp(params: params)
        case "open_app":
            return try AutomationEngine.openApp(params: params)
        case "ui_tree":
            return try AutomationEngine.uiTree(params: params)
        case "ui_action":
            return try AutomationEngine.uiAction(params: params)
        case "input_click":
            return try AutomationEngine.inputClick(params: params)
        case "input_move":
            return try AutomationEngine.inputMove(params: params)
        case "input_drag":
            return try AutomationEngine.inputDrag(params: params)
        case "input_scroll":
            return try AutomationEngine.inputScroll(params: params)
        case "input_type":
            return try AutomationEngine.inputType(params: params)
        case "input_key":
            return try AutomationEngine.inputKey(params: params)
        case "applescript":
            return try AutomationEngine.runAppleScript(params: params)
        case "clipboard_get":
            return AutomationEngine.clipboardGet()
        case "clipboard_set":
            return try AutomationEngine.clipboardSet(params: params)
        case "dismiss_dialog":
            return try AutomationEngine.dismissDialog(params: params)
        case "open_settings":
            let target = params["target"]?.stringValue ?? "privacy"
            let candidates = SettingsURLs.candidateURLs(for: target)
            guard let primaryURL = candidates.first else {
                throw AutomationError.message("未知设置页面标识: \(target)")
            }
            DispatchQueue.main.async {
                for candidate in candidates {
                    if let u = URL(string: candidate), NSWorkspace.shared.open(u) {
                        return
                    }
                }
            }
            return .object([
                "opened": .bool(true),
                "target": .string(target),
                "url": .string(primaryURL),
                "fallbacks": .array(candidates.map { .string($0) })
            ])
        default:
            throw AutomationError.message("未知方法: \(method)")
        }
    }
}
