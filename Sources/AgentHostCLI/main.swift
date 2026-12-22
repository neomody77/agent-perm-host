import Foundation
import Darwin
import SharedProtocol

signal(SIGPIPE, SIG_IGN)

func fail(_ message: String, code: Int32 = 1) -> Never {
    let data = (message + "\n").data(using: .utf8) ?? Data()
    FileHandle.standardError.write(data)
    exit(code)
}

func printUsage() {
    let help = """
agent-host — AgentPermHost CLI & MCP Bridge

用法:
  agent-host status [--json]
  agent-host run [--cwd DIR] [--timeout SEC] [--json] -- <cmd> [args...]
  agent-host shell [--cwd DIR] [--timeout SEC] [--json] "<command>"
  agent-host screenshot [--out PATH] [--display N] [--window ID] [--max-width PX] [--format png|jpeg] [--base64]
  agent-host windows [--all-layers]
  agent-host apps [--all]
  agent-host activate <nameOrBundleId>
  agent-host open-app <nameOrPath>
  agent-host ui-tree [--app NAME_OR_BUNDLE] [--depth N] [--max-nodes N]
  agent-host ui-click [--app NAME] [--path PATH] [--title TEXT] [--role ROLE] [--id IDENT] [--action AXPress] [--value TEXT]
  agent-host click <x> <y> [--right|--double|--triple]
  agent-host move <x> <y>
  agent-host drag <x1> <y1> <x2> <y2>
  agent-host scroll <dx> <dy>
  agent-host type "<text>" [--paste]
  agent-host key "<combo>"
  agent-host applescript "<script>"
  agent-host clipboard get | set "<text>"
  agent-host dismiss-dialog [--app NAME] [--buttons "OK,Allow,好,允许,继续"]
  agent-host open-settings <allfiles|accessibility|screen|input|automation|files|devtools|localnetwork|appmanagement|pasteboard|camera|mic|privacy|loginitems|sharing>
  agent-host mcp
  agent-host help
"""
    print(help)
}

func sendOrFail(method: String, params: [String: JSONValue]? = nil, timeoutSec: Double = 120) -> JSONValue {
    do {
        let resp = try HostSocketClient.send(method: method, params: params, autoLaunch: true, timeoutSec: timeoutSec)
        if resp.ok {
            return resp.result ?? .null
        } else {
            fail("错误: \(resp.error ?? "未知错误")")
        }
    } catch {
        fail("连接 AgentPermHost 失败: \(error.localizedDescription)")
    }
}

func printStatusHuman(_ result: JSONValue) {
    if let host = result["host"]?.objectValue {
        print("宿主: \(host["name"]?.stringValue ?? "AgentPermHost") (PID \(host["pid"]?.intValue ?? 0))")
        if let os = host["os"]?.objectValue {
            print("系统: macOS \(os["shortVersion"]?.stringValue ?? "") (\(os["codename"]?.stringValue ?? ""))")
        }
        print("签名: \(host["signingSummary"]?.stringValue ?? "未知")")
        print("路径: \(host["bundlePath"]?.stringValue ?? "")")
        print("Socket: \(host["socketPath"]?.stringValue ?? "")")
        print("开机自启: \((host["loginItemEnabled"]?.boolValue ?? false) ? "已开启" : "未开启") · 已处理请求: \(host["handledRequests"]?.intValue ?? 0)")
    }
    if let summary = result["summary"]?.objectValue {
        print("核心权限: \(summary["coreGranted"]?.intValue ?? 0)/\(summary["coreTotal"]?.intValue ?? 0)")
    }
    print("")
    if let perms = result["permissions"]?.arrayValue {
        for p in perms {
            let state = p["state"]?.stringValue ?? ""
            let mark: String
            switch state {
            case "granted": mark = "[OK]  "
            case "denied": mark = "[NO]  "
            case "partial": mark = "[PART]"
            case "manualCheck": mark = "[INFO]"
            default: mark = "[WAIT]"
            }
            let title = p["title"]?.stringValue ?? ""
            let label = p["label"]?.stringValue ?? state
            let detail = p["detail"]?.stringValue ?? ""
            let method = p["detectionMethod"]?.stringValue ?? ""
            let methodTag = method.isEmpty ? "" : " [\(method)]"
            print("  \(mark) \(title) (\(label))\(methodTag) — \(detail)")
        }
    }
}

let args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else {
    printUsage()
    exit(0)
}
let rest = Array(args.dropFirst())

switch cmd {
case "help", "-h", "--help":
    printUsage()

case "mcp":
    MCPServer.run()

case "status", "permissions":
    let asJSON = rest.contains("--json")
    let result = sendOrFail(method: "status")
    if asJSON {
        print(result.toJSONString(pretty: true))
    } else {
        printStatusHuman(result)
    }

case "run":
    var cwd: String?
    var timeoutSec: Double = 120
    var asJSON = false
    var cmdStart = rest.count
    var i = 0
    while i < rest.count {
        let a = rest[i]
        if a == "--" {
            cmdStart = i + 1
            break
        } else if a == "--cwd", i + 1 < rest.count {
            cwd = rest[i + 1]; i += 2
        } else if a == "--timeout", i + 1 < rest.count {
            timeoutSec = Double(rest[i + 1]) ?? 120; i += 2
        } else if a == "--json" {
            asJSON = true; i += 1
        } else {
            cmdStart = i
            break
        }
    }
    guard cmdStart < rest.count else {
        fail("用法: agent-host run [--cwd DIR] [--timeout SEC] [--json] -- <cmd> [args...]")
    }
    let exec = rest[cmdStart]
    let execArgs = Array(rest[(cmdStart + 1)...])
    var params: [String: JSONValue] = [
        "executable": .string(exec),
        "args": .array(execArgs.map { .string($0) }),
        "timeoutSec": .double(timeoutSec)
    ]
    if let cwd = cwd { params["cwd"] = .string(cwd) }
    let res = sendOrFail(method: "run", params: params, timeoutSec: timeoutSec + 15)
    if asJSON {
        print(res.toJSONString(pretty: true))
        exit(0)
    } else {
        if let out = res["stdout"]?.stringValue, !out.isEmpty, let data = out.data(using: .utf8) {
            FileHandle.standardOutput.write(data)
        }
        if let err = res["stderr"]?.stringValue, !err.isEmpty, let data = err.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
        exit(Int32(res["exitCode"]?.intValue ?? 0))
    }

case "shell":
    var cwd: String?
    var timeoutSec: Double = 120
    var asJSON = false
    var parts: [String] = []
    var i = 0
    while i < rest.count {
        let a = rest[i]
        if a == "--cwd", i + 1 < rest.count {
            cwd = rest[i + 1]; i += 2
        } else if a == "--timeout", i + 1 < rest.count {
            timeoutSec = Double(rest[i + 1]) ?? 120; i += 2
        } else if a == "--json" {
            asJSON = true; i += 1
        } else {
            parts.append(a); i += 1
        }
    }
    let shellCmd = parts.joined(separator: " ")
    guard !shellCmd.isEmpty else {
        fail("用法: agent-host shell [--cwd DIR] [--timeout SEC] [--json] \"<command>\"")
    }
    var params: [String: JSONValue] = [
        "shell": .string(shellCmd),
        "timeoutSec": .double(timeoutSec)
    ]
    if let cwd = cwd { params["cwd"] = .string(cwd) }
    let res = sendOrFail(method: "shell", params: params, timeoutSec: timeoutSec + 15)
    if asJSON {
        print(res.toJSONString(pretty: true))
        exit(0)
    } else {
        if let out = res["stdout"]?.stringValue, !out.isEmpty, let data = out.data(using: .utf8) {
            FileHandle.standardOutput.write(data)
        }
        if let err = res["stderr"]?.stringValue, !err.isEmpty, let data = err.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
        exit(Int32(res["exitCode"]?.intValue ?? 0))
    }

case "screenshot":
    var params: [String: JSONValue] = [:]
    var i = 0
    while i < rest.count {
        let a = rest[i]
        if a == "--out", i + 1 < rest.count {
            params["outPath"] = .string(rest[i + 1]); i += 2
        } else if a == "--display", i + 1 < rest.count {
            params["display"] = .int(Int(rest[i + 1]) ?? 0); i += 2
        } else if a == "--window", i + 1 < rest.count {
            params["windowId"] = .int(Int(rest[i + 1]) ?? 0); i += 2
        } else if a == "--max-width", i + 1 < rest.count {
            params["maxWidth"] = .int(Int(rest[i + 1]) ?? 0); i += 2
        } else if a == "--format", i + 1 < rest.count {
            params["format"] = .string(rest[i + 1]); i += 2
        } else if a == "--base64" {
            params["returnBase64"] = .bool(true); i += 1
        } else {
            i += 1
        }
    }
    print(sendOrFail(method: "screenshot", params: params).toJSONString(pretty: true))

case "windows":
    let params: [String: JSONValue] = ["allLayers": .bool(rest.contains("--all-layers"))]
    print(sendOrFail(method: "windows", params: params).toJSONString(pretty: true))

case "apps":
    let params: [String: JSONValue] = ["all": .bool(rest.contains("--all"))]
    print(sendOrFail(method: "apps", params: params).toJSONString(pretty: true))

case "activate":
    guard let target = rest.first else { fail("用法: agent-host activate <nameOrBundleId>") }
    print(sendOrFail(method: "activate", params: ["app": .string(target)]).toJSONString(pretty: true))

case "open-app":
    guard let target = rest.first else { fail("用法: agent-host open-app <nameOrPath>") }
    print(sendOrFail(method: "open_app", params: ["target": .string(target)]).toJSONString(pretty: true))

case "ui-tree":
    var params: [String: JSONValue] = [:]
    var i = 0
    while i < rest.count {
        let a = rest[i]
        if a == "--app", i + 1 < rest.count {
            params["app"] = .string(rest[i + 1]); i += 2
        } else if a == "--pid", i + 1 < rest.count {
            params["pid"] = .int(Int(rest[i + 1]) ?? 0); i += 2
        } else if a == "--depth", i + 1 < rest.count {
            params["depth"] = .int(Int(rest[i + 1]) ?? 6); i += 2
        } else if a == "--max-nodes", i + 1 < rest.count {
            params["maxNodes"] = .int(Int(rest[i + 1]) ?? 400); i += 2
        } else {
            i += 1
        }
    }
    print(sendOrFail(method: "ui_tree", params: params).toJSONString(pretty: true))

case "ui-click":
    var params: [String: JSONValue] = [:]
    var i = 0
    while i < rest.count {
        let a = rest[i]
        if a == "--app", i + 1 < rest.count {
            params["app"] = .string(rest[i + 1]); i += 2
        } else if a == "--path", i + 1 < rest.count {
            params["path"] = .string(rest[i + 1]); i += 2
        } else if a == "--title", i + 1 < rest.count {
            params["title"] = .string(rest[i + 1]); i += 2
        } else if a == "--role", i + 1 < rest.count {
            params["role"] = .string(rest[i + 1]); i += 2
        } else if a == "--id", i + 1 < rest.count {
            params["identifier"] = .string(rest[i + 1]); i += 2
        } else if a == "--action", i + 1 < rest.count {
            params["action"] = .string(rest[i + 1]); i += 2
        } else if a == "--value", i + 1 < rest.count {
            params["value"] = .string(rest[i + 1]); i += 2
        } else {
            i += 1
        }
    }
    print(sendOrFail(method: "ui_action", params: params).toJSONString(pretty: true))

case "click":
    guard rest.count >= 2, let x = Double(rest[0]), let y = Double(rest[1]) else {
        fail("用法: agent-host click <x> <y> [--right|--double|--triple]")
    }
    let button = rest.contains("--right") ? "right" : (rest.contains("--center") ? "center" : "left")
    let clicks = rest.contains("--triple") ? 3 : (rest.contains("--double") ? 2 : 1)
    let params: [String: JSONValue] = [
        "x": .double(x), "y": .double(y),
        "button": .string(button), "clicks": .int(clicks)
    ]
    print(sendOrFail(method: "input_click", params: params).toJSONString(pretty: true))

case "move":
    guard rest.count >= 2, let x = Double(rest[0]), let y = Double(rest[1]) else {
        fail("用法: agent-host move <x> <y>")
    }
    print(sendOrFail(method: "input_move", params: ["x": .double(x), "y": .double(y)]).toJSONString(pretty: true))

case "drag":
    guard rest.count >= 4,
          let x1 = Double(rest[0]), let y1 = Double(rest[1]),
          let x2 = Double(rest[2]), let y2 = Double(rest[3]) else {
        fail("用法: agent-host drag <x1> <y1> <x2> <y2>")
    }
    print(sendOrFail(method: "input_drag", params: [
        "x1": .double(x1), "y1": .double(y1), "x2": .double(x2), "y2": .double(y2)
    ]).toJSONString(pretty: true))

case "scroll":
    guard rest.count >= 2, let dx = Int(rest[0]), let dy = Int(rest[1]) else {
        fail("用法: agent-host scroll <dx> <dy>")
    }
    print(sendOrFail(method: "input_scroll", params: ["dx": .int(dx), "dy": .int(dy)]).toJSONString(pretty: true))

case "type":
    let usePaste = rest.contains("--paste")
    let filtered = rest.filter { $0 != "--paste" }
    guard !filtered.isEmpty else { fail("用法: agent-host type \"<text>\" [--paste]") }
    var params: [String: JSONValue] = ["text": .string(filtered.joined(separator: " "))]
    if usePaste { params["usePaste"] = .bool(true) }
    print(sendOrFail(method: "input_type", params: params).toJSONString(pretty: true))

case "key":
    guard let combo = rest.first else { fail("用法: agent-host key \"<combo>\"") }
    print(sendOrFail(method: "input_key", params: ["combo": .string(combo)]).toJSONString(pretty: true))

case "applescript":
    guard !rest.isEmpty else { fail("用法: agent-host applescript \"<script>\"") }
    print(sendOrFail(method: "applescript", params: ["script": .string(rest.joined(separator: " "))]).toJSONString(pretty: true))

case "clipboard":
    guard let op = rest.first else { fail("用法: agent-host clipboard get | set \"<text>\"") }
    if op == "get" {
        print(sendOrFail(method: "clipboard_get").toJSONString(pretty: true))
    } else if op == "set" {
        let text = rest.dropFirst().joined(separator: " ")
        print(sendOrFail(method: "clipboard_set", params: ["text": .string(text)]).toJSONString(pretty: true))
    } else {
        fail("用法: agent-host clipboard get | set \"<text>\"")
    }

case "dismiss-dialog":
    var params: [String: JSONValue] = [:]
    var i = 0
    while i < rest.count {
        let a = rest[i]
        if a == "--app", i + 1 < rest.count {
            params["app"] = .string(rest[i + 1]); i += 2
        } else if a == "--buttons", i + 1 < rest.count {
            let btns = rest[i + 1].split(separator: ",").map { JSONValue.string(String($0).trimmingCharacters(in: .whitespaces)) }
            params["buttons"] = .array(btns); i += 2
        } else {
            i += 1
        }
    }
    print(sendOrFail(method: "dismiss_dialog", params: params).toJSONString(pretty: true))

case "open-settings":
    guard let target = rest.first else {
        fail("用法: agent-host open-settings <allfiles|accessibility|screen|input|automation|files|devtools|localnetwork|appmanagement|pasteboard|camera|mic|privacy|loginitems|sharing>")
    }
    print(sendOrFail(method: "open_settings", params: ["target": .string(target)]).toJSONString(pretty: true))

default:
    fail("未知子命令: \(cmd)\n运行 `agent-host help` 查看帮助。")
}
