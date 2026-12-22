import Foundation
import Darwin

public enum HostPaths {
    public static let bundleIdentifier = "dev.agentpermhost.app"
    public static let installedAppPath = "/Applications/AgentPermHost.app"
    public static var installedCLIPath: String {
        return (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin/agent-host")
    }

    public static var appSupportDir: String {
        let home = NSHomeDirectory()
        return (home as NSString).appendingPathComponent("Library/Application Support/AgentPermHost")
    }

    public static var socketPath: String {
        return (appSupportDir as NSString).appendingPathComponent("host.sock")
    }
}

public enum JSONValue: Codable, Equatable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case array([JSONValue])
    case object([String: JSONValue])
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolVal = try? container.decode(Bool.self) {
            self = .bool(boolVal)
        } else if let intVal = try? container.decode(Int.self) {
            self = .int(intVal)
        } else if let doubleVal = try? container.decode(Double.self) {
            self = .double(doubleVal)
        } else if let strVal = try? container.decode(String.self) {
            self = .string(strVal)
        } else if let arrVal = try? container.decode([JSONValue].self) {
            self = .array(arrVal)
        } else if let objVal = try? container.decode([String: JSONValue].self) {
            self = .object(objVal)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let v):
            try container.encode(v)
        case .int(let v):
            try container.encode(v)
        case .double(let v):
            if v.isFinite {
                try container.encode(v)
            } else {
                try container.encodeNil()
            }
        case .bool(let v):
            try container.encode(v)
        case .array(let v):
            try container.encode(v)
        case .object(let v):
            try container.encode(v)
        case .null:
            try container.encodeNil()
        }
    }

    public var stringValue: String? {
        if case .string(let v) = self { return v }
        return nil
    }

    public var intValue: Int? {
        switch self {
        case .int(let v): return v
        case .double(let v): return Int(v)
        default: return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .double(let v): return v
        case .int(let v): return Double(v)
        default: return nil
        }
    }

    public var boolValue: Bool? {
        if case .bool(let v) = self { return v }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let v) = self { return v }
        return nil
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let v) = self { return v }
        return nil
    }

    public subscript(key: String) -> JSONValue? {
        if case .object(let dict) = self {
            return dict[key]
        }
        return nil
    }

    public static func fromAny(_ value: Any?) -> JSONValue {
        guard let value = value else { return .null }
        switch value {
        case is NSNull:
            return .null
        case let v as JSONValue:
            return v
        case let v as String:
            return .string(v)
        case let v as Bool:
            return .bool(v)
        case let v as Int:
            return .int(v)
        case let v as Int64:
            return .int(Int(v))
        case let v as UInt64:
            return v <= UInt64(Int.max) ? .int(Int(v)) : .double(Double(v))
        case let v as Double:
            return .double(v)
        case let v as Float:
            return .double(Double(v))
        case let v as NSNumber:
            if CFGetTypeID(v) == CFBooleanGetTypeID() {
                return .bool(v.boolValue)
            }
            let objCType = String(cString: v.objCType)
            if ["c", "C", "s", "S", "i", "I", "l", "L", "q", "Q"].contains(objCType) {
                return .int(v.intValue)
            }
            return .double(v.doubleValue)
        case let arr as [Any]:
            return .array(arr.map { fromAny($0) })
        case let dict as [String: Any]:
            var out: [String: JSONValue] = [:]
            for (k, val) in dict {
                out[k] = fromAny(val)
            }
            return .object(out)
        default:
            return .string(String(describing: value))
        }
    }

    public func toJSONString(pretty: Bool = false) -> String {
        let encoder = JSONEncoder()
        var formatting: JSONEncoder.OutputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        if pretty {
            formatting.insert(.prettyPrinted)
        }
        encoder.outputFormatting = formatting
        guard let data = try? encoder.encode(self),
              let str = String(data: data, encoding: .utf8) else {
            return "null"
        }
        return str
    }
}

public struct HostRequest: Codable {
    public let id: String
    public let method: String
    public let params: [String: JSONValue]?

    public init(id: String = UUID().uuidString, method: String, params: [String: JSONValue]? = nil) {
        self.id = id
        self.method = method
        self.params = params
    }
}

public struct HostResponse: Codable {
    public let id: String
    public let ok: Bool
    public let result: JSONValue?
    public let error: String?

    public init(id: String, ok: Bool, result: JSONValue? = nil, error: String? = nil) {
        self.id = id
        self.ok = ok
        self.result = result
        self.error = error
    }

    public static func success(id: String, result: JSONValue) -> HostResponse {
        return HostResponse(id: id, ok: true, result: result, error: nil)
    }

    public static func failure(id: String, error: String) -> HostResponse {
        return HostResponse(id: id, ok: false, result: nil, error: error)
    }
}

public enum FramingError: LocalizedError {
    case writeFailed(Int32)
    case readFailed(Int32)
    case lineTooLarge
    case unexpectedEOF
    case encodingFailed

    public var errorDescription: String? {
        switch self {
        case .writeFailed(let err):
            return "Socket 写入失败: \(String(cString: strerror(err))) (errno=\(err))"
        case .readFailed(let err):
            return "Socket 读取失败: \(String(cString: strerror(err))) (errno=\(err))"
        case .lineTooLarge:
            return "Socket 消息超过大小上限"
        case .unexpectedEOF:
            return "Socket 连接提前关闭"
        case .encodingFailed:
            return "消息编码失败"
        }
    }
}

public enum SocketFraming {
    public static func writeLine(fd: Int32, data: Data) throws {
        var payload = data
        payload.append(0x0A)
        try payload.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var totalWritten = 0
            let totalCount = rawBuffer.count
            while totalWritten < totalCount {
                let n = Darwin.write(fd, base.advanced(by: totalWritten), totalCount - totalWritten)
                if n > 0 {
                    totalWritten += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    throw FramingError.writeFailed(errno)
                }
            }
        }
    }

    public static func readLine(fd: Int32, maxBytes: Int = 64 * 1024 * 1024) throws -> Data {
        var result = Data()
        var chunk = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = chunk.withUnsafeMutableBufferPointer { buf -> Int in
                return Darwin.read(fd, buf.baseAddress, buf.count)
            }
            if n > 0 {
                if let nlIndex = chunk[0..<n].firstIndex(of: 0x0A) {
                    result.append(contentsOf: chunk[0..<nlIndex])
                    if result.count > maxBytes {
                        throw FramingError.lineTooLarge
                    }
                    return result
                }
                result.append(contentsOf: chunk[0..<n])
                if result.count > maxBytes {
                    throw FramingError.lineTooLarge
                }
            } else if n == 0 {
                if !result.isEmpty {
                    return result
                }
                throw FramingError.unexpectedEOF
            } else {
                if errno == EINTR {
                    continue
                }
                throw FramingError.readFailed(errno)
            }
        }
    }
}

public enum SettingsURLs {
    public static let privacyRoot = "x-apple.systempreferences:com.apple.preference.security?Privacy"
    public static let privacyExtensionRoot = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension"
    public static let fullDiskAccess = "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
    public static let accessibility = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    public static let screenRecording = "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
    public static let inputMonitoring = "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"
    public static let automation = "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation"
    public static let filesAndFolders = "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders"
    public static let developerTools = "x-apple.systempreferences:com.apple.preference.security?Privacy_DevTools"
    public static let localNetwork = "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork"
    public static let appManagement = "x-apple.systempreferences:com.apple.preference.security?Privacy_AppBundles"
    public static let pasteboard = "x-apple.systempreferences:com.apple.preference.security?Privacy_Pasteboard"
    public static let camera = "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera"
    public static let microphone = "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
    public static let loginItems = "x-apple.systempreferences:com.apple.LoginItems-Settings.extension"
    public static let sharing = "x-apple.systempreferences:com.apple.Sharing-Settings.extension"

    public static func privacyAnchor(for alias: String) -> String? {
        switch alias.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) {
        case "allfiles", "fda", "full_disk_access", "fulldiskaccess":
            return "Privacy_AllFiles"
        case "accessibility", "ax", "a11y":
            return "Privacy_Accessibility"
        case "screen", "screencapture", "screen_recording", "screenrecording":
            return "Privacy_ScreenCapture"
        case "input", "listenevent", "input_monitoring", "inputmonitoring":
            return "Privacy_ListenEvent"
        case "automation", "appleevents", "apple_events":
            return "Privacy_Automation"
        case "files", "filesandfolders", "files_and_folders":
            return "Privacy_FilesAndFolders"
        case "devtools", "developer_tools", "developertools":
            return "Privacy_DevTools"
        case "localnetwork", "local_network":
            return "Privacy_LocalNetwork"
        case "appmanagement", "app_management", "appbundles":
            return "Privacy_AppBundles"
        case "pasteboard", "clipboard":
            return "Privacy_Pasteboard"
        case "camera", "video":
            return "Privacy_Camera"
        case "mic", "microphone", "audio":
            return "Privacy_Microphone"
        default:
            return nil
        }
    }

    public static func candidateURLs(for alias: String) -> [String] {
        let normalized = alias.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if let anchor = privacyAnchor(for: normalized) {
            return [
                "x-apple.systempreferences:com.apple.preference.security?\(anchor)",
                "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(anchor)",
                privacyExtensionRoot,
                privacyRoot
            ]
        }
        switch normalized {
        case "privacy", "root":
            return [privacyExtensionRoot, privacyRoot]
        case "loginitems", "login_items", "login":
            return [loginItems, "x-apple.systempreferences:com.apple.preference.users"]
        case "sharing", "remote", "ssh", "screensharing":
            return [sharing, "x-apple.systempreferences:com.apple.preferences.sharing"]
        default:
            if alias.hasPrefix("x-apple.systempreferences:") {
                return [alias, privacyExtensionRoot, privacyRoot]
            }
            return []
        }
    }

    public static func resolve(alias: String) -> String? {
        return candidateURLs(for: alias).first
    }
}
