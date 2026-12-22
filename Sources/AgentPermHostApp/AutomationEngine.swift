import Foundation
import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers
import SharedProtocol

public enum AutomationError: LocalizedError {
    case message(String)

    public var errorDescription: String? {
        switch self {
        case .message(let msg): return msg
        }
    }
}

public enum AutomationEngine {
    // MARK: - Screenshot (ScreenCaptureKit)

    public static func screenshot(params: [String: JSONValue]) throws -> JSONValue {
        guard CGPreflightScreenCaptureAccess() else {
            let os = MacOSVersionInfo.current
            let reminder = os.isSequoiaOrLater ? "（macOS 15+ 可能周期性要求重新确认）" : ""
            throw AutomationError.message("缺少「\(os.screenRecordingEnglishName)」权限\(reminder)，请运行 `agent-host open-settings screen` 勾选本 App 后重启生效。")
        }

        let displayIndex = params["display"]?.intValue ?? 0
        let windowIdParam = params["windowId"]?.intValue
        let maxWidth = params["maxWidth"]?.intValue
        let format = (params["format"]?.stringValue ?? "png").lowercased()
        let returnBase64 = params["returnBase64"]?.boolValue ?? false
        let outPathParam = params["outPath"]?.stringValue

        let sem = DispatchSemaphore(value: 0)
        var capturedImage: CGImage?
        var captureError: Error?

        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                let filter: SCContentFilter
                let config = SCStreamConfiguration()

                if let wid = windowIdParam {
                    guard let win = content.windows.first(where: { Int($0.windowID) == wid }) else {
                        throw AutomationError.message("未找到 windowId=\(wid) 的可见窗口")
                    }
                    filter = SCContentFilter(desktopIndependentWindow: win)
                    config.width = max(1, Int(win.frame.width * 2))
                    config.height = max(1, Int(win.frame.height * 2))
                } else {
                    guard !content.displays.isEmpty else {
                        throw AutomationError.message("未检测到可用显示器")
                    }
                    let idx = max(0, min(displayIndex, content.displays.count - 1))
                    let display = content.displays[idx]
                    filter = SCContentFilter(display: display, excludingWindows: [])
                    config.width = display.width * 2
                    config.height = display.height * 2
                }

                config.showsCursor = params["showCursor"]?.boolValue ?? true
                capturedImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            } catch {
                captureError = error
            }
            sem.signal()
        }

        if sem.wait(timeout: .now() + 15) == .timedOut {
            throw AutomationError.message("ScreenCaptureKit 截图超时")
        }
        if let err = captureError {
            throw AutomationError.message("截图失败: \(err.localizedDescription)")
        }
        guard var image = capturedImage else {
            throw AutomationError.message("未能生成截图图像")
        }

        if let maxWidth = maxWidth, maxWidth > 0, image.width > maxWidth {
            let scale = Double(maxWidth) / Double(image.width)
            let newW = maxWidth
            let newH = max(1, Int(Double(image.height) * scale))
            if let ctx = CGContext(
                data: nil,
                width: newW,
                height: newH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) {
                ctx.interpolationQuality = .high
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: newW, height: newH))
                if let resized = ctx.makeImage() {
                    image = resized
                }
            }
        }

        let isJPEG = (format == "jpg" || format == "jpeg")
        let utType: UTType = isJPEG ? .jpeg : .png
        let ext = isJPEG ? "jpg" : "png"
        let outData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(outData, utType.identifier as CFString, 1, nil) else {
            throw AutomationError.message("创建图像编码器失败")
        }
        let props: CFDictionary? = isJPEG ? ([kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary) : nil
        CGImageDestinationAddImage(dest, image, props)
        guard CGImageDestinationFinalize(dest) else {
            throw AutomationError.message("编码截图失败")
        }

        let finalData = outData as Data
        let outPath: String
        if let provided = outPathParam, !provided.isEmpty {
            outPath = (provided as NSString).expandingTildeInPath
        } else {
            let filename = "agent-host-shot-\(Int(Date().timeIntervalSince1970 * 1000)).\(ext)"
            outPath = (NSTemporaryDirectory() as NSString).appendingPathComponent(filename)
        }
        try finalData.write(to: URL(fileURLWithPath: outPath))

        var result: [String: JSONValue] = [
            "path": .string(outPath),
            "width": .int(image.width),
            "height": .int(image.height),
            "bytes": .int(finalData.count),
            "format": .string(ext)
        ]
        if returnBase64 {
            result["base64"] = .string(finalData.base64EncodedString())
        }
        return .object(result)
    }

    // MARK: - Windows & Apps

    public static func listWindows(params: [String: JSONValue]) -> JSONValue {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let infoList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return .array([])
        }
        var results: [JSONValue] = []
        for info in infoList {
            let layer = (info[kCGWindowLayer as String] as? Int) ?? 0
            let includeAllLayers = params["allLayers"]?.boolValue ?? false
            if !includeAllLayers && layer != 0 { continue }

            let boundsDict = info[kCGWindowBounds as String] as? [String: Any] ?? [:]
            let w = (boundsDict["Width"] as? Double) ?? 0
            let h = (boundsDict["Height"] as? Double) ?? 0
            if w < 1 || h < 1 { continue }

            results.append(.object([
                "windowId": .int((info[kCGWindowNumber as String] as? Int) ?? 0),
                "ownerName": .string((info[kCGWindowOwnerName as String] as? String) ?? ""),
                "pid": .int((info[kCGWindowOwnerPID as String] as? Int) ?? 0),
                "title": .string((info[kCGWindowName as String] as? String) ?? ""),
                "layer": .int(layer),
                "bounds": .object([
                    "x": .double((boundsDict["X"] as? Double) ?? 0),
                    "y": .double((boundsDict["Y"] as? Double) ?? 0),
                    "width": .double(w),
                    "height": .double(h)
                ])
            ]))
        }
        return .array(results)
    }

    public static func listApps(params: [String: JSONValue]) -> JSONValue {
        let includeAll = params["all"]?.boolValue ?? false
        let apps = NSWorkspace.shared.runningApplications.filter { app in
            includeAll || app.activationPolicy == .regular
        }
        let arr: [JSONValue] = apps.map { app in
            .object([
                "name": .string(app.localizedName ?? ""),
                "bundleId": .string(app.bundleIdentifier ?? ""),
                "pid": .int(Int(app.processIdentifier)),
                "isActive": .bool(app.isActive),
                "isHidden": .bool(app.isHidden)
            ])
        }
        return .array(arr)
    }

    public static func findRunningApp(params: [String: JSONValue]) -> NSRunningApplication? {
        if let pidVal = params["pid"]?.intValue {
            return NSRunningApplication(processIdentifier: pid_t(pidVal))
        }
        if let bundleId = params["bundleId"]?.stringValue, !bundleId.isEmpty {
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first {
                return app
            }
        }
        if let query = (params["app"]?.stringValue ?? params["name"]?.stringValue), !query.isEmpty {
            let lower = query.lowercased()
            let all = NSWorkspace.shared.runningApplications
            if let exactBundle = all.first(where: { ($0.bundleIdentifier ?? "").lowercased() == lower }) {
                return exactBundle
            }
            if let exactName = all.first(where: { ($0.localizedName ?? "").lowercased() == lower }) {
                return exactName
            }
            if let partial = all.first(where: {
                ($0.localizedName ?? "").lowercased().contains(lower) ||
                ($0.bundleIdentifier ?? "").lowercased().contains(lower)
            }) {
                return partial
            }
        }
        return NSWorkspace.shared.frontmostApplication
    }

    public static func activateApp(params: [String: JSONValue]) throws -> JSONValue {
        guard let app = findRunningApp(params: params) else {
            throw AutomationError.message("未找到匹配的目标应用")
        }
        if app.isHidden {
            app.unhide()
        }
        let ok = app.activate(options: [.activateAllWindows])
        return .object([
            "activated": .bool(ok),
            "name": .string(app.localizedName ?? ""),
            "bundleId": .string(app.bundleIdentifier ?? ""),
            "pid": .int(Int(app.processIdentifier))
        ])
    }

    public static func openApp(params: [String: JSONValue]) throws -> JSONValue {
        guard let target = params["target"]?.stringValue ?? params["app"]?.stringValue ?? params["name"]?.stringValue,
              !target.isEmpty else {
            throw AutomationError.message("缺少 target/app 参数")
        }
        let expanded = (target as NSString).expandingTildeInPath
        let config = NSWorkspace.OpenConfiguration()
        config.activates = params["activate"]?.boolValue ?? true

        let appURL: URL?
        if FileManager.default.fileExists(atPath: expanded) {
            appURL = URL(fileURLWithPath: expanded)
        } else if let byBundle = NSWorkspace.shared.urlForApplication(withBundleIdentifier: target) {
            appURL = byBundle
        } else {
            appURL = nil
        }

        if let url = appURL {
            let sem = DispatchSemaphore(value: 0)
            var launchedApp: NSRunningApplication?
            var launchErr: Error?
            NSWorkspace.shared.openApplication(at: url, configuration: config) { app, err in
                launchedApp = app
                launchErr = err
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 10)
            if let err = launchErr {
                throw AutomationError.message("启动应用失败: \(err.localizedDescription)")
            }
            return .object([
                "opened": .bool(true),
                "path": .string(url.path),
                "name": .string(launchedApp?.localizedName ?? url.lastPathComponent),
                "pid": .int(Int(launchedApp?.processIdentifier ?? 0))
            ])
        } else {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            proc.arguments = config.activates ? ["-a", target] : ["-g", "-a", target]
            let errPipe = Pipe()
            proc.standardError = errPipe
            try proc.run()
            proc.waitUntilExit()
            if proc.terminationStatus != 0 {
                let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                throw AutomationError.message("open -a \(target) 失败: \(errText.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
            return .object([
                "opened": .bool(true),
                "target": .string(target)
            ])
        }
    }

    // MARK: - Accessibility UI Tree & Actions

    private static func copyAXAttribute(_ element: AXUIElement, _ attr: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attr as CFString, &value)
        return err == .success ? value : nil
    }

    private static func copyAXString(_ element: AXUIElement, _ attr: String) -> String? {
        guard let val = copyAXAttribute(element, attr) else { return nil }
        if let str = val as? String {
            return str
        }
        return String(describing: val)
    }

    private static func copyAXBool(_ element: AXUIElement, _ attr: String) -> Bool? {
        guard let val = copyAXAttribute(element, attr) else { return nil }
        return val as? Bool
    }

    private static func copyAXFrame(_ element: AXUIElement) -> [String: JSONValue]? {
        guard let posVal = copyAXAttribute(element, kAXPositionAttribute),
              let sizeVal = copyAXAttribute(element, kAXSizeAttribute),
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID() else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &pt),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &sz) else {
            return nil
        }
        return [
            "x": .double(pt.x),
            "y": .double(pt.y),
            "width": .double(sz.width),
            "height": .double(sz.height)
        ]
    }

    private static func copyAXActions(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        if AXUIElementCopyActionNames(element, &names) == .success,
           let list = names as? [String] {
            return list
        }
        return []
    }

    private static func copyAXChildren(_ element: AXUIElement) -> [AXUIElement] {
        guard let val = copyAXAttribute(element, kAXChildrenAttribute),
              let list = val as? [AXUIElement] else {
            return []
        }
        return list
    }

    public static func uiTree(params: [String: JSONValue]) throws -> JSONValue {
        guard AXIsProcessTrusted() else {
            throw AutomationError.message("缺少「辅助功能」权限，无法读取 UI 树。")
        }
        guard let app = findRunningApp(params: params) else {
            throw AutomationError.message("未找到目标应用")
        }
        let maxDepth = min(max(params["depth"]?.intValue ?? params["maxDepth"]?.intValue ?? 6, 1), 12)
        let maxNodes = min(max(params["maxNodes"]?.intValue ?? 400, 10), 2000)

        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 2.0)

        var nodeCount = 0
        func dump(_ el: AXUIElement, path: String, depth: Int) -> JSONValue? {
            if nodeCount >= maxNodes || depth > maxDepth { return nil }
            nodeCount += 1

            let role = copyAXString(el, kAXRoleAttribute) ?? ""
            let subrole = copyAXString(el, kAXSubroleAttribute)
            let title = copyAXString(el, kAXTitleAttribute)
            let desc = copyAXString(el, kAXDescriptionAttribute)
            let ident = copyAXString(el, kAXIdentifierAttribute)
            let rawVal = copyAXString(el, kAXValueAttribute)
            let value = rawVal.map { $0.count > 160 ? String($0.prefix(160)) + "..." : $0 }
            let enabled = copyAXBool(el, kAXEnabledAttribute)
            let focused = copyAXBool(el, kAXFocusedAttribute)
            let frame = copyAXFrame(el)
            let actions = copyAXActions(el)

            var obj: [String: JSONValue] = [
                "path": .string(path),
                "role": .string(role)
            ]
            if let subrole = subrole, !subrole.isEmpty { obj["subrole"] = .string(subrole) }
            if let title = title, !title.isEmpty { obj["title"] = .string(title) }
            if let desc = desc, !desc.isEmpty { obj["description"] = .string(desc) }
            if let ident = ident, !ident.isEmpty { obj["identifier"] = .string(ident) }
            if let value = value, !value.isEmpty { obj["value"] = .string(value) }
            if let enabled = enabled { obj["enabled"] = .bool(enabled) }
            if let focused = focused { obj["focused"] = .bool(focused) }
            if let frame = frame { obj["frame"] = .object(frame) }
            if !actions.isEmpty { obj["actions"] = .array(actions.map { .string($0) }) }

            if depth < maxDepth && nodeCount < maxNodes {
                let children = copyAXChildren(el)
                var childNodes: [JSONValue] = []
                for (idx, child) in children.enumerated() {
                    if nodeCount >= maxNodes { break }
                    let childPath = path.isEmpty ? "\(idx)" : "\(path).\(idx)"
                    if let node = dump(child, path: childPath, depth: depth + 1) {
                        childNodes.append(node)
                    }
                }
                if !childNodes.isEmpty {
                    obj["children"] = .array(childNodes)
                }
            }
            return .object(obj)
        }

        let tree = dump(appEl, path: "", depth: 0) ?? .null
        return .object([
            "app": .string(app.localizedName ?? ""),
            "bundleId": .string(app.bundleIdentifier ?? ""),
            "pid": .int(Int(app.processIdentifier)),
            "nodeCount": .int(nodeCount),
            "tree": tree
        ])
    }

    private static func findElementByPath(root: AXUIElement, path: String) -> AXUIElement? {
        if path.isEmpty { return root }
        let parts = path.split(separator: ".").compactMap { Int($0) }
        var current = root
        for idx in parts {
            let children = copyAXChildren(current)
            guard idx >= 0 && idx < children.count else { return nil }
            current = children[idx]
        }
        return current
    }

    private static func findElementMatching(
        root: AXUIElement,
        title: String?,
        role: String?,
        identifier: String?,
        description: String?,
        maxNodes: Int = 1200
    ) -> (AXUIElement, String)? {
        var visited = 0
        var queue: [(AXUIElement, String)] = [(root, "")]
        while !queue.isEmpty && visited < maxNodes {
            let (el, path) = queue.removeFirst()
            visited += 1

            let elRole = copyAXString(el, kAXRoleAttribute) ?? ""
            let elTitle = copyAXString(el, kAXTitleAttribute) ?? ""
            let elDesc = copyAXString(el, kAXDescriptionAttribute) ?? ""
            let elIdent = copyAXString(el, kAXIdentifierAttribute) ?? ""

            var matches = true
            if let r = role, !r.isEmpty, elRole.lowercased() != r.lowercased() {
                matches = false
            }
            if let t = title, !t.isEmpty, !elTitle.localizedCaseInsensitiveContains(t) {
                matches = false
            }
            if let d = description, !d.isEmpty, !elDesc.localizedCaseInsensitiveContains(d) {
                matches = false
            }
            if let id = identifier, !id.isEmpty, elIdent != id {
                matches = false
            }

            if matches && (title != nil || role != nil || identifier != nil || description != nil) {
                return (el, path)
            }

            let children = copyAXChildren(el)
            for (idx, child) in children.enumerated() {
                let childPath = path.isEmpty ? "\(idx)" : "\(path).\(idx)"
                queue.append((child, childPath))
            }
        }
        return nil
    }

    public static func uiAction(params: [String: JSONValue]) throws -> JSONValue {
        guard AXIsProcessTrusted() else {
            let os = MacOSVersionInfo.current
            throw AutomationError.message("缺少「\(os.accessibilityEnglishName)」权限，无法执行 UI 动作。")
        }
        guard let app = findRunningApp(params: params) else {
            throw AutomationError.message("未找到目标应用")
        }
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 2.0)

        let targetEl: AXUIElement
        let matchedPath: String

        if let path = params["path"]?.stringValue, !path.isEmpty {
            guard let found = findElementByPath(root: appEl, path: path) else {
                throw AutomationError.message("未找到路径 path=\(path) 对应的控件")
            }
            targetEl = found
            matchedPath = path
        } else {
            let title = params["title"]?.stringValue
            let role = params["role"]?.stringValue
            let ident = params["identifier"]?.stringValue
            let desc = params["description"]?.stringValue
            guard title != nil || role != nil || ident != nil || desc != nil else {
                throw AutomationError.message("请提供 path 或 title/role/identifier/description 匹配条件")
            }
            guard let (found, path) = findElementMatching(root: appEl, title: title, role: role, identifier: ident, description: desc) else {
                throw AutomationError.message("未找到符合条件的 UI 控件")
            }
            targetEl = found
            matchedPath = path
        }

        let action = params["action"]?.stringValue ?? (kAXPressAction as String)
        if action == "set_value" {
            let newValue = params["value"]?.stringValue ?? ""
            let err = AXUIElementSetAttributeValue(targetEl, kAXValueAttribute as CFString, newValue as CFTypeRef)
            if err != .success {
                let hint = Self.axErrorHint(err, appName: app.localizedName ?? "")
                throw AutomationError.message("设置控件值失败: AXError=\(err.rawValue)\(hint)")
            }
        } else {
            let err = AXUIElementPerformAction(targetEl, action as CFString)
            if err != .success {
                let hint = Self.axErrorHint(err, appName: app.localizedName ?? "")
                throw AutomationError.message("执行动作 \(action) 失败: AXError=\(err.rawValue)\(hint)")
            }
        }

        return .object([
            "ok": .bool(true),
            "app": .string(app.localizedName ?? ""),
            "path": .string(matchedPath),
            "action": .string(action),
            "title": .string(copyAXString(targetEl, kAXTitleAttribute) ?? ""),
            "role": .string(copyAXString(targetEl, kAXRoleAttribute) ?? "")
        ])
    }

    private static func axErrorHint(_ err: AXError, appName: String) -> String {
        if err == .apiDisabled || err == .cannotComplete {
            let os = MacOSVersionInfo.current
            let targetHint = appName.isEmpty ? "" : "目标应用「\(appName)」"
            let extra = os.isMacOS27_3OrLater ? "，macOS 27.3+ 请检查是否需单独放行该目标应用" : ""
            return "（请确认「\(os.accessibilityEnglishName)」已授权\(targetHint)\(extra)）"
        }
        return ""
    }

    // MARK: - Dismiss Non-TCC App Dialogs

    public static func dismissDialog(params: [String: JSONValue]) throws -> JSONValue {
        guard AXIsProcessTrusted() else {
            throw AutomationError.message("缺少「辅助功能」权限，无法检测或点击弹窗。")
        }
        guard let app = findRunningApp(params: params) else {
            throw AutomationError.message("未找到目标应用")
        }
        let defaultLabels = ["好", "确定", "允许", "继续", "信任", "打开", "是", "OK", "Allow", "Continue", "Trust", "Open", "Yes"]
        let labels = params["buttons"]?.arrayValue?.compactMap { $0.stringValue } ?? defaultLabels

        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 2.0)

        // Collect candidate dialog/sheet roots
        var dialogRoots: [(AXUIElement, String)] = []
        let windows = copyAXChildren(appEl)
        for (wIdx, win) in windows.enumerated() {
            let role = copyAXString(win, kAXRoleAttribute) ?? ""
            let subrole = copyAXString(win, kAXSubroleAttribute) ?? ""
            let modal = copyAXBool(win, kAXModalAttribute) ?? false
            if role == "AXSheet" || subrole == "AXDialog" || subrole == "AXSystemDialog" || modal {
                dialogRoots.append((win, "\(wIdx)"))
            } else {
                // Search direct children for attached AXSheet
                for (cIdx, child) in copyAXChildren(win).enumerated() {
                    let cRole = copyAXString(child, kAXRoleAttribute) ?? ""
                    let cSub = copyAXString(child, kAXSubroleAttribute) ?? ""
                    if cRole == "AXSheet" || cSub == "AXDialog" {
                        dialogRoots.append((child, "\(wIdx).\(cIdx)"))
                    }
                }
            }
        }

        for (root, rootPath) in dialogRoots {
            var queue: [(AXUIElement, String)] = [(root, rootPath)]
            var visited = 0
            while !queue.isEmpty && visited < 200 {
                let (el, path) = queue.removeFirst()
                visited += 1
                let role = copyAXString(el, kAXRoleAttribute) ?? ""
                if role == "AXButton" {
                    let title = (copyAXString(el, kAXTitleAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if labels.contains(where: { $0.caseInsensitiveCompare(title) == .orderedSame }) {
                        let err = AXUIElementPerformAction(el, kAXPressAction as CFString)
                        if err == .success {
                            return .object([
                                "dismissed": .bool(true),
                                "app": .string(app.localizedName ?? ""),
                                "buttonTitle": .string(title),
                                "path": .string(path)
                            ])
                        }
                    }
                }
                for (i, ch) in copyAXChildren(el).enumerated() {
                    queue.append((ch, "\(path).\(i)"))
                }
            }
        }

        return .object([
            "dismissed": .bool(false),
            "app": .string(app.localizedName ?? ""),
            "note": .string("未发现可点击的应用内弹窗（提示：macOS 系统级 TCC 权限弹窗禁止合成点击）")
        ])
    }

    // MARK: - Synthetic Mouse & Keyboard Input

    private static func parseModifiers(_ list: [String]?) -> CGEventFlags {
        var flags: CGEventFlags = []
        guard let list = list else { return flags }
        for item in list {
            switch item.lowercased() {
            case "cmd", "command", "meta", "super":
                flags.insert(.maskCommand)
            case "shift":
                flags.insert(.maskShift)
            case "opt", "option", "alt":
                flags.insert(.maskAlternate)
            case "ctrl", "control":
                flags.insert(.maskControl)
            default:
                break
            }
        }
        return flags
    }

    public static func inputClick(params: [String: JSONValue]) throws -> JSONValue {
        guard AXIsProcessTrusted() else {
            throw AutomationError.message("缺少「辅助功能」权限，无法发送鼠标点击。")
        }
        guard let x = params["x"]?.doubleValue, let y = params["y"]?.doubleValue else {
            throw AutomationError.message("缺少 x, y 坐标参数")
        }
        let point = CGPoint(x: x, y: y)
        let buttonStr = (params["button"]?.stringValue ?? "left").lowercased()
        let clicks = max(1, min(params["clicks"]?.intValue ?? 1, 3))
        let flags = parseModifiers(params["modifiers"]?.arrayValue?.compactMap { $0.stringValue })

        let (downType, upType, cgButton): (CGEventType, CGEventType, CGMouseButton)
        switch buttonStr {
        case "right":
            downType = .rightMouseDown
            upType = .rightMouseUp
            cgButton = .right
        case "center", "middle":
            downType = .otherMouseDown
            upType = .otherMouseUp
            cgButton = .center
        default:
            downType = .leftMouseDown
            upType = .leftMouseUp
            cgButton = .left
        }

        let source = CGEventSource(stateID: .hidSystemState)
        if let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
            move.post(tap: .cghidEventTap)
        }
        usleep(15_000)

        for count in 1...clicks {
            if let down = CGEvent(mouseEventSource: source, mouseType: downType, mouseCursorPosition: point, mouseButton: cgButton),
               let up = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: point, mouseButton: cgButton) {
                down.setIntegerValueField(.mouseEventClickState, value: Int64(count))
                up.setIntegerValueField(.mouseEventClickState, value: Int64(count))
                if !flags.isEmpty {
                    down.flags = flags
                    up.flags = flags
                }
                down.post(tap: .cghidEventTap)
                usleep(25_000)
                up.post(tap: .cghidEventTap)
                if count < clicks {
                    usleep(40_000)
                }
            }
        }
        return .object([
            "ok": .bool(true),
            "x": .double(x),
            "y": .double(y),
            "button": .string(buttonStr),
            "clicks": .int(clicks)
        ])
    }

    public static func inputMove(params: [String: JSONValue]) throws -> JSONValue {
        guard AXIsProcessTrusted() else {
            throw AutomationError.message("缺少「辅助功能」权限。")
        }
        guard let x = params["x"]?.doubleValue, let y = params["y"]?.doubleValue else {
            throw AutomationError.message("缺少 x, y 坐标参数")
        }
        let point = CGPoint(x: x, y: y)
        let source = CGEventSource(stateID: .hidSystemState)
        CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
        return .object(["ok": .bool(true), "x": .double(x), "y": .double(y)])
    }

    public static func inputDrag(params: [String: JSONValue]) throws -> JSONValue {
        guard AXIsProcessTrusted() else {
            throw AutomationError.message("缺少「辅助功能」权限。")
        }
        guard let x1 = params["x1"]?.doubleValue,
              let y1 = params["y1"]?.doubleValue,
              let x2 = params["x2"]?.doubleValue,
              let y2 = params["y2"]?.doubleValue else {
            throw AutomationError.message("缺少 x1, y1, x2, y2 坐标参数")
        }
        let steps = max(4, min(params["steps"]?.intValue ?? 12, 60))
        let source = CGEventSource(stateID: .hidSystemState)
        let start = CGPoint(x: x1, y: y1)
        let end = CGPoint(x: x2, y: y2)

        CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: start, mouseButton: .left)?.post(tap: .cghidEventTap)
        usleep(20_000)
        CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: start, mouseButton: .left)?.post(tap: .cghidEventTap)
        for i in 1...steps {
            let t = Double(i) / Double(steps)
            let p = CGPoint(x: x1 + (x2 - x1) * t, y: y1 + (y2 - y1) * t)
            CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
            usleep(12_000)
        }
        CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: end, mouseButton: .left)?.post(tap: .cghidEventTap)
        return .object(["ok": .bool(true), "x1": .double(x1), "y1": .double(y1), "x2": .double(x2), "y2": .double(y2)])
    }

    public static func inputScroll(params: [String: JSONValue]) throws -> JSONValue {
        guard AXIsProcessTrusted() else {
            throw AutomationError.message("缺少「辅助功能」权限。")
        }
        let dx = Int32(params["dx"]?.intValue ?? 0)
        let dy = Int32(params["dy"]?.intValue ?? 0)
        let source = CGEventSource(stateID: .hidSystemState)
        if let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) {
            event.post(tap: .cghidEventTap)
        }
        return .object(["ok": .bool(true), "dx": .int(Int(dx)), "dy": .int(Int(dy))])
    }

    public static func inputType(params: [String: JSONValue]) throws -> JSONValue {
        guard AXIsProcessTrusted() else {
            throw AutomationError.message("缺少「辅助功能」权限，无法输入文本。")
        }
        guard let text = params["text"]?.stringValue else {
            throw AutomationError.message("缺少 text 参数")
        }
        let hasNonASCII = text.unicodeScalars.contains { $0.value > 127 }
        let hasNewline = text.contains("\n") || text.contains("\r")
        let usePaste = params["usePaste"]?.boolValue ?? (hasNonASCII || hasNewline)

        if usePaste {
            var previous: String?
            DispatchQueue.main.sync {
                let pb = NSPasteboard.general
                previous = pb.string(forType: .string)
                pb.clearContents()
                pb.setString(text, forType: .string)
            }
            postKeyCombo(keyCode: CGKeyCode(kVK_ANSI_V), flags: [.maskCommand])
            usleep(180_000)
            DispatchQueue.main.async {
                let pb = NSPasteboard.general
                if let prev = previous {
                    pb.clearContents()
                    pb.setString(prev, forType: .string)
                }
            }
        } else {
            let source = CGEventSource(stateID: .hidSystemState)
            let utf16 = Array(text.utf16)
            let chunkSize = 20
            var offset = 0
            while offset < utf16.count {
                let end = min(offset + chunkSize, utf16.count)
                let slice = Array(utf16[offset..<end])
                if let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                   let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) {
                    slice.withUnsafeBufferPointer { buf in
                        down.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: buf.baseAddress)
                        up.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: buf.baseAddress)
                    }
                    down.post(tap: .cghidEventTap)
                    usleep(5_000)
                    up.post(tap: .cghidEventTap)
                }
                offset = end
                usleep(8_000)
            }
        }

        return .object([
            "ok": .bool(true),
            "length": .int(text.count),
            "usedPaste": .bool(usePaste)
        ])
    }

    private static func postKeyCombo(keyCode: CGKeyCode, flags: CGEventFlags) {
        let source = CGEventSource(stateID: .hidSystemState)
        if let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
           let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) {
            down.flags = flags
            up.flags = flags
            down.post(tap: .cghidEventTap)
            usleep(20_000)
            up.post(tap: .cghidEventTap)
        }
    }

    public static func inputKey(params: [String: JSONValue]) throws -> JSONValue {
        guard AXIsProcessTrusted() else {
            throw AutomationError.message("缺少「辅助功能」权限，无法发送快捷键。")
        }
        guard let combo = params["combo"]?.stringValue ?? params["key"]?.stringValue, !combo.isEmpty else {
            throw AutomationError.message("缺少 combo/key 参数")
        }
        let parts = combo.lowercased().split(separator: "+").map { String($0).trimmingCharacters(in: .whitespaces) }
        guard let keyName = parts.last else {
            throw AutomationError.message("无效快捷键组合: \(combo)")
        }
        let modParts = Array(parts.dropLast())
        let flags = parseModifiers(modParts)
        guard let code = keyCodeMap[keyName] else {
            throw AutomationError.message("不支持的键名: \(keyName)")
        }
        postKeyCombo(keyCode: CGKeyCode(code), flags: flags)
        return .object([
            "ok": .bool(true),
            "combo": .string(combo)
        ])
    }

    // MARK: - AppleScript & Clipboard

    public static func runAppleScript(params: [String: JSONValue]) throws -> JSONValue {
        guard let scriptSource = params["script"]?.stringValue, !scriptSource.isEmpty else {
            throw AutomationError.message("缺少 script 参数")
        }
        guard let appleScript = NSAppleScript(source: scriptSource) else {
            throw AutomationError.message("无法编译 AppleScript")
        }
        var errInfo: NSDictionary?
        let descriptor = appleScript.executeAndReturnError(&errInfo)
        if let errInfo = errInfo {
            let msg = (errInfo[NSAppleScript.errorMessage] as? String) ?? "\(errInfo)"
            let num = (errInfo[NSAppleScript.errorNumber] as? Int) ?? -1
            throw AutomationError.message("AppleScript 错误 (\(num)): \(msg)")
        }
        return .object([
            "ok": .bool(true),
            "output": .string(descriptor.stringValue ?? "")
        ])
    }

    public static func clipboardGet() -> JSONValue {
        var text = ""
        DispatchQueue.main.sync {
            text = NSPasteboard.general.string(forType: .string) ?? ""
        }
        return .object(["text": .string(text)])
    }

    public static func clipboardSet(params: [String: JSONValue]) throws -> JSONValue {
        guard let text = params["text"]?.stringValue else {
            throw AutomationError.message("缺少 text 参数")
        }
        DispatchQueue.main.sync {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(text, forType: .string)
        }
        return .object(["ok": .bool(true), "length": .int(text.count)])
    }

    // MARK: - Keycode Map (US ANSI)

    private static let keyCodeMap: [String: Int] = [
        "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D,
        "e": kVK_ANSI_E, "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H,
        "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
        "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P,
        "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
        "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
        "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
        "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3,
        "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7,
        "8": kVK_ANSI_8, "9": kVK_ANSI_9,
        "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "[": kVK_ANSI_LeftBracket,
        "]": kVK_ANSI_RightBracket, "\\": kVK_ANSI_Backslash, ";": kVK_ANSI_Semicolon,
        "'": kVK_ANSI_Quote, ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period,
        "/": kVK_ANSI_Slash, "`": kVK_ANSI_Grave,
        "return": kVK_Return, "enter": kVK_Return, "tab": kVK_Tab,
        "space": kVK_Space, "delete": kVK_Delete, "backspace": kVK_Delete,
        "forwarddelete": kVK_ForwardDelete, "escape": kVK_Escape, "esc": kVK_Escape,
        "left": kVK_LeftArrow, "right": kVK_RightArrow, "up": kVK_UpArrow, "down": kVK_DownArrow,
        "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
        "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4,
        "f5": kVK_F5, "f6": kVK_F6, "f7": kVK_F7, "f8": kVK_F8,
        "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12
    ]
}
