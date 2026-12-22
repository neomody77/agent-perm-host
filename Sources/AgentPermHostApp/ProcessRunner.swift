import Foundation
import Darwin
import SharedProtocol

public enum ProcessRunner {
    private static var localBinDir: String {
        return (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin")
    }

    private static var defaultPathPrefix: String {
        return "\(localBinDir):/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    }

    public static func run(params: [String: JSONValue]) throws -> JSONValue {
        let timeoutSec = min(max(params["timeoutSec"]?.doubleValue ?? 120.0, 1.0), 1800.0)
        let cwd = params["cwd"]?.stringValue
        let stdinText = params["stdin"]?.stringValue
        let extraEnv = params["env"]?.objectValue

        let executable: String
        let args: [String]
        if let shellCmd = params["shell"]?.stringValue {
            executable = "/bin/zsh"
            args = ["-lc", shellCmd]
        } else if let execPath = params["executable"]?.stringValue {
            executable = resolveExecutable(execPath)
            args = params["args"]?.arrayValue?.compactMap { $0.stringValue } ?? []
        } else {
            throw NSError(domain: "ProcessRunner", code: 1, userInfo: [NSLocalizedDescriptionKey: "缺少 executable 或 shell 参数"])
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args

        if let cwd = cwd, !cwd.isEmpty {
            let expanded = (cwd as NSString).expandingTildeInPath
            proc.currentDirectoryURL = URL(fileURLWithPath: expanded)
        }

        var env = ProcessInfo.processInfo.environment
        let existingPath = env["PATH"] ?? ""
        if existingPath.isEmpty {
            env["PATH"] = defaultPathPrefix
        } else if !existingPath.contains(localBinDir) {
            env["PATH"] = "\(defaultPathPrefix):\(existingPath)"
        }
        if let extraEnv = extraEnv {
            for (k, v) in extraEnv {
                if let str = v.stringValue {
                    env[k] = str
                }
            }
        }
        proc.environment = env

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        let stdinPipe: Pipe?
        if stdinText != nil {
            let pipe = Pipe()
            proc.standardInput = pipe
            stdinPipe = pipe
        } else {
            proc.standardInput = FileHandle.nullDevice
            stdinPipe = nil
        }

        let startTime = Date()
        let lock = NSLock()
        var timedOut = false
        var stdoutData = Data()
        var stderrData = Data()

        do {
            try proc.run()
        } catch {
            return .object([
                "exitCode": .int(127),
                "stdout": .string(""),
                "stderr": .string("启动进程失败: \(error.localizedDescription)"),
                "durationMs": .int(Int(Date().timeIntervalSince(startTime) * 1000)),
                "timedOut": .bool(false),
                "responsiblePid": .int(Int(getpid()))
            ])
        }

        let pid = proc.processIdentifier

        // Drain stdout and stderr concurrently to avoid pipe buffer deadlocks.
        let ioGroup = DispatchGroup()

        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            lock.lock()
            stdoutData = data
            lock.unlock()
            ioGroup.leave()
        }

        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            lock.lock()
            stderrData = data
            lock.unlock()
            ioGroup.leave()
        }

        if let stdinPipe = stdinPipe, let stdinText = stdinText {
            DispatchQueue.global(qos: .userInitiated).async {
                if let data = stdinText.data(using: .utf8) {
                    try? stdinPipe.fileHandleForWriting.write(contentsOf: data)
                }
                try? stdinPipe.fileHandleForWriting.close()
            }
        }

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + timeoutSec)
        timer.setEventHandler {
            if proc.isRunning {
                lock.lock()
                timedOut = true
                lock.unlock()
                proc.terminate()
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2.0) {
                    if proc.isRunning {
                        Darwin.kill(pid, SIGKILL)
                    }
                }
            }
        }
        timer.resume()

        proc.waitUntilExit()
        timer.cancel()
        ioGroup.wait()

        let durationMs = Int(Date().timeIntervalSince(startTime) * 1000)
        let stdoutStr = String(data: stdoutData, encoding: .utf8) ?? String(decoding: stdoutData, as: UTF8.self)
        let stderrStr = String(data: stderrData, encoding: .utf8) ?? String(decoding: stderrData, as: UTF8.self)

        return .object([
            "exitCode": .int(Int(proc.terminationStatus)),
            "stdout": .string(stdoutStr),
            "stderr": .string(stderrStr),
            "durationMs": .int(durationMs),
            "timedOut": .bool(timedOut),
            "responsiblePid": .int(Int(getpid())),
            "childPid": .int(Int(pid))
        ])
    }

    private static func resolveExecutable(_ name: String) -> String {
        if name.contains("/") {
            return (name as NSString).expandingTildeInPath
        }
        let searchDirs = [
            localBinDir,
            "/opt/homebrew/bin",
            "/opt/homebrew/sbin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin"
        ]
        for dir in searchDirs {
            let candidate = (dir as NSString).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return name
    }
}
