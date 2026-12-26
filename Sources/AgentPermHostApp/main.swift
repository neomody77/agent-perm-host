import Foundation
import AppKit
import Combine
import Darwin
import SwiftUI
import SharedProtocol

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: NSWindow?
    private var statusItem: NSStatusItem?
    private var statusMenuItem: NSMenuItem?
    private var lastStatusSignature: String = ""
    private var permissionManager: PermissionManager!
    private var serverState: HostServerState!
    private var hostServer: HostServer!
    private var cancellables = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)

        permissionManager = PermissionManager()
        serverState = HostServerState()
        hostServer = HostServer(permissionManager: permissionManager, serverState: serverState)
        hostServer.start()

        setupWindow()
        setupStatusItem()
        bindStatusUpdates()

        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.permissionManager.refreshAll(includeActiveProbes: true)
            }
        }

        // Launch cleanly: if launched with -g (background via `open -g`), don't steal focus aggressively.
        showWindow(activate: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        hostServer?.stop()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            showWindow(activate: true)
        }
        return true
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        return false
    }

    private func setupWindow() {
        let rootView = ContentView(permissionManager: permissionManager, serverState: serverState)
        let hostingController = NSHostingController(rootView: rootView)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "AgentPermHost — macOS Agent 权限宿主"
        win.contentViewController = hostingController
        win.minSize = NSSize(width: 880, height: 640)
        win.center()
        win.delegate = self
        win.isReleasedWhenClosed = false
        self.window = win
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        let menu = NSMenu()
        let statusHeader = NSMenuItem(title: "状态：检测中...", action: nil, keyEquivalent: "")
        statusHeader.isEnabled = false
        menu.addItem(statusHeader)
        self.statusMenuItem = statusHeader
        menu.addItem(NSMenuItem.separator())

        let openItem = NSMenuItem(title: "打开控制面板", action: #selector(menuOpenWindow), keyEquivalent: "o")
        openItem.target = self
        menu.addItem(openItem)

        let refreshItem = NSMenuItem(title: "刷新权限检测", action: #selector(menuRefresh), keyEquivalent: "r")
        refreshItem.target = self
        menu.addItem(refreshItem)

        menu.addItem(NSMenuItem.separator())

        let restartItem = NSMenuItem(title: "重启生效", action: #selector(menuRestart), keyEquivalent: "")
        restartItem.target = self
        menu.addItem(restartItem)

        let quitItem = NSMenuItem(title: "退出 AgentPermHost", action: #selector(menuQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        item.menu = menu
        self.statusItem = item
        updateStatusIcon(item: item)
    }

    private func bindStatusUpdates() {
        permissionManager.$items
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self = self, let item = self.statusItem else { return }
                self.updateStatusIcon(item: item)
            }
            .store(in: &cancellables)
    }

    private func updateStatusIcon(item: NSStatusItem) {
        let granted = permissionManager.coreGrantedCount
        let total = permissionManager.coreTotalCount
        let ready = permissionManager.allCoreGranted
        let sig = "\(ready)-\(granted)-\(total)"
        guard sig != lastStatusSignature else { return }
        lastStatusSignature = sig

        let symbolName = ready ? "checkmark.shield.fill" : "exclamationmark.shield"
        if let button = item.button {
            let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "AgentPermHost")
            img?.isTemplate = true
            button.image = img
            button.toolTip = nil
        }
        statusMenuItem?.title = ready
            ? "状态：核心权限已就绪 (\(granted)/\(total))"
            : "状态：尚有核心权限待开启 (\(granted)/\(total))"
    }

    @objc private func menuOpenWindow() {
        showWindow(activate: true)
    }

    @objc private func menuRefresh() {
        permissionManager.refreshAll(includeActiveProbes: true)
    }

    @objc private func menuRestart() {
        permissionManager.restartApp()
    }

    @objc private func menuQuit() {
        NSApp.terminate(nil)
    }

    private func showWindow(activate: Bool) {
        guard let window = self.window else { return }
        window.makeKeyAndOrderFront(nil)
        if activate {
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

// Entry point
signal(SIGPIPE, SIG_IGN)

// Single-instance guard: if another instance is already running, activate it and exit cleanly.
let myPID = getpid()
let myBundleId = Bundle.main.bundleIdentifier ?? HostPaths.bundleIdentifier
let existing = NSRunningApplication.runningApplications(withBundleIdentifier: myBundleId)
    .first(where: { $0.processIdentifier != myPID })
if let existing = existing {
    existing.activate(options: [.activateAllWindows])
    exit(0)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
