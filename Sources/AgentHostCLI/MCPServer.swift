import Foundation
import Darwin
import SharedProtocol

enum MCPServer {
    static func run() {
        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            guard let data = trimmed.data(using: .utf8),
                  let req = try? JSONDecoder().decode(JSONValue.self, from: data),
                  let obj = req.objectValue else {
                writeResponse([
                    "jsonrpc": .string("2.0"),
                    "id": .null,
                    "error": .object([
                        "code": .int(-32700),
                        "message": .string("Parse error")
                    ])
                ])
                continue
            }

            let method = obj["method"]?.stringValue ?? ""
            let idVal = obj["id"]
            let params = obj["params"]?.objectValue ?? [:]

            // Notifications do not have an id and must not receive a response.
            if idVal == nil || method.hasPrefix("notifications/") {
                continue
            }
            let id = idVal ?? .null

            switch method {
            case "initialize":
                let clientProtocol = params["protocolVersion"]?.stringValue ?? "2024-11-05"
                writeResponse([
                    "jsonrpc": .string("2.0"),
                    "id": id,
                    "result": .object([
                        "protocolVersion": .string(clientProtocol.isEmpty ? "2024-11-05" : clientProtocol),
                        "capabilities": .object([
                            "tools": .object([:])
                        ]),
                        "serverInfo": .object([
                            "name": .string("macos-agent-host"),
                            "version": .string("1.0.0")
                        ])
                    ])
                ])

            case "ping":
                writeResponse([
                    "jsonrpc": .string("2.0"),
                    "id": id,
                    "result": .object([:])
                ])

            case "tools/list":
                writeResponse([
                    "jsonrpc": .string("2.0"),
                    "id": id,
                    "result": .object([
                        "tools": .array(toolDefinitions())
                    ])
                ])

            case "tools/call":
                let toolName = params["name"]?.stringValue ?? ""
                let args = params["arguments"]?.objectValue ?? [:]
                let (text, isError) = callTool(name: toolName, args: args)
                writeResponse([
                    "jsonrpc": .string("2.0"),
                    "id": id,
                    "result": .object([
                        "content": .array([
                            .object([
                                "type": .string("text"),
                                "text": .string(text)
                            ])
                        ]),
                        "isError": .bool(isError)
                    ])
                ])

            default:
                writeResponse([
                    "jsonrpc": .string("2.0"),
                    "id": id,
                    "error": .object([
                        "code": .int(-32601),
                        "message": .string("Method not found: \(method)")
                    ])
                ])
            }
        }
    }

    private static func writeResponse(_ dict: [String: JSONValue]) {
        let str = JSONValue.object(dict).toJSONString(pretty: false)
        if let data = (str + "\n").data(using: .utf8) {
            FileHandle.standardOutput.write(data)
            fflush(stdout)
        }
    }

    private static func callTool(name: String, args: [String: JSONValue]) -> (String, Bool) {
        do {
            let method: String
            var params = args

            switch name {
            case "macos_permissions_status":
                method = "status"
            case "macos_run_command":
                if args["shell"] != nil || args["command"] != nil {
                    method = "shell"
                    if params["shell"] == nil, let cmd = args["command"] {
                        params["shell"] = cmd
                    }
                } else {
                    method = "run"
                }
            case "macos_screenshot":
                method = "screenshot"
            case "macos_list_windows":
                method = "windows"
            case "macos_list_apps":
                method = "apps"
            case "macos_activate_app":
                method = "activate"
            case "macos_ui_tree":
                method = "ui_tree"
            case "macos_ui_action":
                method = "ui_action"
            case "macos_mouse":
                let op = (args["action"]?.stringValue ?? "click").lowercased()
                switch op {
                case "move": method = "input_move"
                case "drag": method = "input_drag"
                case "scroll": method = "input_scroll"
                default: method = "input_click"
                }
            case "macos_keyboard":
                if args["combo"] != nil || args["key"] != nil {
                    method = "input_key"
                } else {
                    method = "input_type"
                }
            case "macos_applescript":
                method = "applescript"
            case "macos_clipboard":
                let op = (args["action"]?.stringValue ?? (args["text"] != nil ? "set" : "get")).lowercased()
                method = (op == "set") ? "clipboard_set" : "clipboard_get"
            case "macos_dismiss_dialog":
                method = "dismiss_dialog"
            case "macos_open_settings":
                method = "open_settings"
            default:
                return ("未知工具: \(name)", true)
            }

            let resp = try HostSocketClient.send(method: method, params: params, autoLaunch: true)
            if resp.ok {
                return ((resp.result ?? .null).toJSONString(pretty: true), false)
            } else {
                return (resp.error ?? "未知错误", true)
            }
        } catch {
            return (error.localizedDescription, true)
        }
    }

    private static func schema(
        properties: [String: JSONValue],
        required: [String] = []
    ) -> JSONValue {
        var obj: [String: JSONValue] = [
            "type": .string("object"),
            "properties": .object(properties)
        ]
        if !required.isEmpty {
            obj["required"] = .array(required.map { .string($0) })
        }
        return .object(obj)
    }

    private static func prop(_ type: String, _ desc: String) -> JSONValue {
        return .object([
            "type": .string(type),
            "description": .string(desc)
        ])
    }

    private static func tool(name: String, description: String, inputSchema: JSONValue) -> JSONValue {
        return .object([
            "name": .string(name),
            "description": .string(description),
            "inputSchema": inputSchema
        ])
    }

    private static func toolDefinitions() -> [JSONValue] {
        return [
            tool(
                name: "macos_permissions_status",
                description: "检测 AgentPermHost 当前持有的 macOS TCC 权限状态（完全磁盘访问、辅助功能、录屏、输入监控、自动化目标、相机、麦克风等）及签名信息。",
                inputSchema: schema(properties: [:])
            ),
            tool(
                name: "macos_run_command",
                description: "在 AgentPermHost.app 进程内通过 posix_spawn 执行 shell 命令或可执行文件，子进程自动继承宿主已获得的 macOS TCC 权限（Responsible Process）。",
                inputSchema: schema(properties: [
                    "shell": prop("string", "要通过 /bin/zsh -lc 执行的 shell 命令（与 executable 二选一）"),
                    "executable": prop("string", "可执行文件路径或名称（与 shell 二选一）"),
                    "args": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("string")]),
                        "description": .string("传给 executable 的参数列表")
                    ]),
                    "cwd": prop("string", "工作目录"),
                    "timeoutSec": prop("number", "超时时间（秒，默认 120）"),
                    "stdin": prop("string", "可选标准输入")
                ])
            ),
            tool(
                name: "macos_screenshot",
                description: "使用 ScreenCaptureKit 截取全屏或指定窗口，返回文件路径、尺寸与可选 base64。",
                inputSchema: schema(properties: [
                    "display": prop("integer", "显示器索引（默认 0）"),
                    "windowId": prop("integer", "可选：只截取指定 windowId 的窗口"),
                    "maxWidth": prop("integer", "可选：缩放最大宽度像素"),
                    "format": prop("string", "png 或 jpeg（默认 png）"),
                    "outPath": prop("string", "可选：输出文件路径"),
                    "returnBase64": prop("boolean", "是否返回 base64 编码")
                ])
            ),
            tool(
                name: "macos_list_windows",
                description: "列出当前可见的 macOS 窗口（windowId、ownerName、pid、title、bounds）。",
                inputSchema: schema(properties: [
                    "allLayers": prop("boolean", "是否包含非标准层级窗口")
                ])
            ),
            tool(
                name: "macos_list_apps",
                description: "列出当前运行中的桌面应用。",
                inputSchema: schema(properties: [
                    "all": prop("boolean", "是否包含后台进程")
                ])
            ),
            tool(
                name: "macos_activate_app",
                description: "前置并激活指定的 macOS 应用。",
                inputSchema: schema(properties: [
                    "app": prop("string", "应用名称或 Bundle ID"),
                    "bundleId": prop("string", "可选 Bundle ID"),
                    "pid": prop("integer", "可选 PID")
                ])
            ),
            tool(
                name: "macos_ui_tree",
                description: "读取指定应用（默认前台应用）的 Accessibility UI 控件树。",
                inputSchema: schema(properties: [
                    "app": prop("string", "应用名称或 Bundle ID"),
                    "pid": prop("integer", "可选 PID"),
                    "depth": prop("integer", "遍历最大深度（默认 6）"),
                    "maxNodes": prop("integer", "最多返回节点数（默认 400）")
                ])
            ),
            tool(
                name: "macos_ui_action",
                description: "对指定 UI 元素执行 AX 动作（默认 AXPress），支持按 path 或 title/role/identifier 定位。",
                inputSchema: schema(properties: [
                    "app": prop("string", "应用名称或 Bundle ID"),
                    "path": prop("string", "ui_tree 返回的控件路径，如 0.2.1"),
                    "title": prop("string", "标题模糊匹配"),
                    "role": prop("string", "AXRole 精确匹配，如 AXButton"),
                    "identifier": prop("string", "AXIdentifier 精确匹配"),
                    "description": prop("string", "AXDescription 模糊匹配"),
                    "action": prop("string", "动作名，默认 AXPress，或 set_value"),
                    "value": prop("string", "action=set_value 时写入的文本")
                ])
            ),
            tool(
                name: "macos_mouse",
                description: "发送鼠标点击、移动、拖拽或滚动事件。",
                inputSchema: schema(properties: [
                    "action": prop("string", "click / move / drag / scroll（默认 click）"),
                    "x": prop("number", "目标 X 坐标"),
                    "y": prop("number", "目标 Y 坐标"),
                    "x1": prop("number", "drag 起点 X"),
                    "y1": prop("number", "drag 起点 Y"),
                    "x2": prop("number", "drag 终点 X"),
                    "y2": prop("number", "drag 终点 Y"),
                    "dx": prop("integer", "scroll 水平像素"),
                    "dy": prop("integer", "scroll 垂直像素"),
                    "button": prop("string", "left / right / center"),
                    "clicks": prop("integer", "点击次数 1-3")
                ])
            ),
            tool(
                name: "macos_keyboard",
                description: "输入文本（中文/换行自动走剪贴板粘贴并恢复）或发送快捷键组合（如 cmd+shift+p）。",
                inputSchema: schema(properties: [
                    "text": prop("string", "要输入的文本"),
                    "usePaste": prop("boolean", "强制使用粘贴模式"),
                    "combo": prop("string", "快捷键组合，如 cmd+c、return、escape、cmd+shift+p")
                ])
            ),
            tool(
                name: "macos_applescript",
                description: "在宿主进程内执行 AppleScript。",
                inputSchema: schema(properties: [
                    "script": prop("string", "AppleScript 源码")
                ], required: ["script"])
            ),
            tool(
                name: "macos_clipboard",
                description: "读取或写入系统剪贴板文本。",
                inputSchema: schema(properties: [
                    "action": prop("string", "get 或 set"),
                    "text": prop("string", "set 时写入的文本")
                ])
            ),
            tool(
                name: "macos_dismiss_dialog",
                description: "检测并点击普通第三方应用内的确认弹窗/Sheet（提示：macOS 系统级 TCC 权限弹窗禁止合成点击）。",
                inputSchema: schema(properties: [
                    "app": prop("string", "可选目标应用名，默认前台应用"),
                    "buttons": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("string")]),
                        "description": .string("按钮匹配文本列表")
                    ])
                ])
            ),
            tool(
                name: "macos_open_settings",
                description: "打开指定的 macOS 系统设置隐私与安全性面板，方便用户一次性手动授权。",
                inputSchema: schema(properties: [
                    "target": prop("string", "allfiles / accessibility / screen / input / automation / files / devtools / localnetwork / appmanagement / pasteboard / camera / mic / privacy / loginitems / sharing")
                ], required: ["target"])
            )
        ]
    }
}
