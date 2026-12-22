import Foundation

public struct MacOSVersionInfo: Codable, Equatable {
    public let major: Int
    public let minor: Int
    public let patch: Int

    public static var current: MacOSVersionInfo {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return MacOSVersionInfo(major: v.majorVersion, minor: v.minorVersion, patch: v.patchVersion)
    }

    public init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    public var isSonomaOrLater: Bool {
        return major >= 14
    }

    public var isSequoiaOrLater: Bool {
        return major >= 15
    }

    public var isPasteboardAPIAvailable: Bool {
        return major > 15 || (major == 15 && minor >= 4)
    }

    public var isTahoeOrLater: Bool {
        return major >= 26
    }

    public var isMacOS27OrLater: Bool {
        return major >= 27
    }

    public var isMacOS27_3OrLater: Bool {
        return major > 27 || (major == 27 && minor >= 3)
    }

    public var codename: String {
        switch major {
        case 14: return "Sonoma"
        case 15: return "Sequoia"
        case 26: return "Tahoe"
        case 27: return "macOS 27"
        default: return "macOS \(major)"
        }
    }

    public var shortVersion: String {
        if patch == 0 {
            return "\(major).\(minor)"
        }
        return "\(major).\(minor).\(patch)"
    }

    public var accessibilityEnglishName: String {
        if isMacOS27_3OrLater {
            return "System & App Protection Override / Accessibility"
        } else if isMacOS27OrLater {
            return "Device Control and Data Access (旧称 Accessibility)"
        } else {
            return "Accessibility"
        }
    }

    public var screenRecordingEnglishName: String {
        return "Screen & System Audio Recording"
    }

    public var pasteboardEnglishName: String {
        return isPasteboardAPIAvailable ? "Paste from Other Apps" : "Pasteboard"
    }

    public func toJSONValue() -> JSONValue {
        return .object([
            "major": .int(major),
            "minor": .int(minor),
            "patch": .int(patch),
            "codename": .string(codename),
            "shortVersion": .string(shortVersion)
        ])
    }
}
