import Foundation
import Darwin

public enum HostClientError: LocalizedError {
    case socketPathTooLong
    case socketCreateFailed(Int32)
    case connectFailed(String, Int32)
    case hostNotRunning(String)
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .socketPathTooLong:
            return "Unix socket 路径过长"
        case .socketCreateFailed(let err):
            return "创建 Unix socket 失败: \(String(cString: strerror(err)))"
        case .connectFailed(let path, let err):
            return "连接 \(path) 失败: \(String(cString: strerror(err)))"
        case .hostNotRunning(let path):
            return "AgentPermHost 未运行且无法自动拉起（未找到 socket: \(path)）"
        case .invalidResponse(let detail):
            return "响应解析失败: \(detail)"
        }
    }
}

public enum HostSocketClient {
    public static func resolveHostAppPath() -> String {
        let exeURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        // If running from inside AgentPermHost.app/Contents/MacOS/agent-host
        let contentsMacOS = exeURL.deletingLastPathComponent()
        let contents = contentsMacOS.deletingLastPathComponent()
        let appBundle = contents.deletingLastPathComponent()
        if appBundle.pathExtension == "app" && FileManager.default.fileExists(atPath: appBundle.path) {
            return appBundle.path
        }
        return HostPaths.installedAppPath
    }

    public static func launchHostAppInBackground() {
        let appPath = resolveHostAppPath()
        guard FileManager.default.fileExists(atPath: appPath) else { return }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-g", "-a", appPath]
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()
        try? proc.run()
        proc.waitUntilExit()
    }

    private struct ErrnoWrapper: Error {
        let code: Int32
    }

    private static func connectOnce(path: String) -> Result<Int32, ErrnoWrapper> {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        if fd < 0 {
            return .failure(ErrnoWrapper(code: errno))
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(path.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        if utf8.count >= maxLen {
            Darwin.close(fd)
            return .failure(ErrnoWrapper(code: ENAMETOOLONG))
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            for i in 0..<utf8.count {
                raw[i] = utf8[i]
            }
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, len)
            }
        }
        if rc != 0 {
            let err = errno
            Darwin.close(fd)
            return .failure(ErrnoWrapper(code: err))
        }
        return .success(fd)
    }

    private static func setSocketTimeout(fd: Int32, seconds: Double) {
        let sec = max(1, Int(ceil(seconds)))
        var tv = timeval(tv_sec: sec, tv_usec: 0)
        withUnsafePointer(to: &tv) { ptr in
            _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
            _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
        }
    }

    public static func send(
        method: String,
        params: [String: JSONValue]? = nil,
        autoLaunch: Bool = true,
        timeoutSec: Double = 120
    ) throws -> HostResponse {
        let path = HostPaths.socketPath
        var fd: Int32 = -1

        switch connectOnce(path: path) {
        case .success(let connectedFD):
            fd = connectedFD
        case .failure(let errWrap):
            let err = errWrap.code
            if autoLaunch && (err == ENOENT || err == ECONNREFUSED) {
                launchHostAppInBackground()
                let deadline = Date().addingTimeInterval(4.5)
                var lastErr = err
                while Date() < deadline {
                    usleep(150_000)
                    switch connectOnce(path: path) {
                    case .success(let connectedFD):
                        fd = connectedFD
                    case .failure(let retryWrap):
                        lastErr = retryWrap.code
                    }
                    if fd >= 0 { break }
                }
                if fd < 0 {
                    if lastErr == ENOENT || lastErr == ECONNREFUSED {
                        throw HostClientError.hostNotRunning(path)
                    }
                    throw HostClientError.connectFailed(path, lastErr)
                }
            } else if err == ENAMETOOLONG {
                throw HostClientError.socketPathTooLong
            } else {
                throw HostClientError.connectFailed(path, err)
            }
        }

        defer { Darwin.close(fd) }

        let effectiveTimeout = max(timeoutSec, (params?["timeoutSec"]?.doubleValue ?? 0) + 15)
        setSocketTimeout(fd: fd, seconds: effectiveTimeout)

        let req = HostRequest(method: method, params: params)
        let encoder = JSONEncoder()
        let reqData = try encoder.encode(req)
        try SocketFraming.writeLine(fd: fd, data: reqData)

        let respData = try SocketFraming.readLine(fd: fd)
        do {
            return try JSONDecoder().decode(HostResponse.self, from: respData)
        } catch {
            let preview = String(data: respData.prefix(300), encoding: .utf8) ?? "<binary>"
            throw HostClientError.invalidResponse("\(error.localizedDescription) | \(preview)")
        }
    }
}
