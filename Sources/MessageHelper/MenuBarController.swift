import AppKit
import Foundation
import MessageMCPCore

@MainActor
final class MenuBarAppDelegate: NSObject, NSApplicationDelegate {
    private let handler: HelperRequestHandler
    private let server: UnixSocketServer
    private let dbPath: String
    private let explicitPolicyPath: String?
    private let logStderr: @Sendable (String) -> Void

    private var statusItem: NSStatusItem?
    private let menu = NSMenu()
    private var statusMenuItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private var toggleMenuItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private var policyMenuItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private var dbAccessMenuItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")

    private var hasDBAccess = false

    init(
        handler: HelperRequestHandler,
        server: UnixSocketServer,
        dbPath: String,
        explicitPolicyPath: String?,
        logStderr: @escaping @Sendable (String) -> Void
    ) {
        self.handler = handler
        self.server = server
        self.dbPath = dbPath
        self.explicitPolicyPath = explicitPolicyPath
        self.logStderr = logStderr
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        refreshDBAccessStatus()
        setupStatusItem()
        updateUI()
    }

    func applicationWillTerminate(_ notification: Notification) {
        logStderr("Shutting down...")
        server.stop()
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem = item

        if let button = item.button {
            button.target = self
            button.action = #selector(handleStatusItemClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        statusMenuItem.isEnabled = false
        policyMenuItem.isEnabled = false
        dbAccessMenuItem.isEnabled = false

        toggleMenuItem = NSMenuItem(
            title: "暂停读取",
            action: #selector(toggleReadingAction),
            keyEquivalent: ""
        )
        toggleMenuItem.target = self

        let reloadItem = NSMenuItem(
            title: "重新加载策略 (policy.json)",
            action: #selector(reloadPolicyAction),
            keyEquivalent: ""
        )
        reloadItem.target = self

        let openPolicyItem = NSMenuItem(
            title: "打开策略配置文件",
            action: #selector(openPolicyFileAction),
            keyEquivalent: ""
        )
        openPolicyItem.target = self

        let openFDASettingsItem = NSMenuItem(
            title: "打开完全磁盘访问权限设置…",
            action: #selector(openFDASettingsAction),
            keyEquivalent: ""
        )
        openFDASettingsItem.target = self

        let openLogsItem = NSMenuItem(
            title: "查看日志目录",
            action: #selector(openLogsAction),
            keyEquivalent: ""
        )
        openLogsItem.target = self

        let quitItem = NSMenuItem(
            title: "退出 MacMessageHelper",
            action: #selector(quitAction),
            keyEquivalent: "q"
        )
        quitItem.target = self

        menu.addItem(statusMenuItem)
        menu.addItem(toggleMenuItem)
        menu.addItem(.separator())
        menu.addItem(policyMenuItem)
        menu.addItem(dbAccessMenuItem)
        menu.addItem(.separator())
        menu.addItem(reloadItem)
        menu.addItem(openPolicyItem)
        menu.addItem(openFDASettingsItem)
        menu.addItem(openLogsItem)
        menu.addItem(.separator())
        menu.addItem(quitItem)
    }

    @objc private func handleStatusItemClick(_ sender: AnyObject?) {
        let event = NSApp.currentEvent
        // Option-click directly toggles Active / Paused without opening the menu.
        if let event, event.modifierFlags.contains(.option) {
            toggleReadingAction()
            return
        }

        refreshDBAccessStatus()
        updateUI()

        guard let item = statusItem, let button = item.button else { return }
        item.menu = menu
        button.performClick(nil)
        // Clear menu reference immediately after popup closes so custom click/Option-click handling stays active.
        item.menu = nil
    }

    @objc private func toggleReadingAction() {
        let enabled = handler.toggleReading()
        logStderr(enabled ? "Reading RESUMED via menu bar." : "Reading PAUSED via menu bar.")
        updateUI()
    }

    @objc private func reloadPolicyAction() {
        do {
            let loaded = try Policy.load(explicitPath: explicitPolicyPath)
            let newStore = MessagesStore(
                dbPath: dbPath,
                policy: loaded.policy,
                policySource: loaded.source
            )
            handler.updateStore(newStore)
            refreshDBAccessStatus()
            logStderr("Reloaded policy from \(loaded.source) (max_lookback_days=\(loaded.policy.maxLookbackDays), filter_otp=\(loaded.policy.filterOTP), filter_short_codes=\(loaded.policy.filterShortCodes))")
        } catch {
            logStderr("Failed to reload policy: \(error.localizedDescription)")
        }
        updateUI()
    }

    @objc private func openPolicyFileAction() {
        let summary = handler.currentPolicySummary()
        let path: String
        if FileManager.default.fileExists(atPath: summary.policySource) {
            path = summary.policySource
        } else {
            path = Policy.defaultUserPolicyURL.path
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    @objc private func openFDASettingsAction() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openLogsAction() {
        let logDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/MacMessageMCP")
        NSWorkspace.shared.open(logDir)
    }

    @objc private func quitAction() {
        NSApp.terminate(nil)
    }

    private func refreshDBAccessStatus() {
        do {
            try handler.currentStore.checkAccess()
            hasDBAccess = true
        } catch {
            hasDBAccess = false
        }
    }

    private func updateUI() {
        let summary = handler.currentPolicySummary()
        let enabled = summary.readingEnabled

        if let button = statusItem?.button {
            button.image = Self.makeStatusIcon(enabled: enabled)
            button.appearsDisabled = !enabled
            button.toolTip = enabled
                ? "MacMessageHelper：读取已开启（点击菜单 / ⌥+点击快速暂停）"
                : "MacMessageHelper：读取已暂停（点击菜单 / ⌥+点击快速开启）"
        }

        statusMenuItem.title = enabled ? "状态：● 读取已开启（只读）" : "状态：○ 读取已暂停"
        toggleMenuItem.title = enabled ? "暂停读取" : "开启读取"
        toggleMenuItem.image = NSImage(
            systemSymbolName: enabled ? "pause.fill" : "play.fill",
            accessibilityDescription: toggleMenuItem.title
        )

        let otpLabel = summary.filterOTP ? "拦截验证码" : "不过滤验证码"
        let shortCodeLabel = summary.filterShortCodes ? " · 拦截短号" : ""
        policyMenuItem.title = "策略：最近 \(summary.maxLookbackDays) 天 · \(otpLabel)\(shortCodeLabel)"
        dbAccessMenuItem.title = hasDBAccess
            ? "数据库权限：已授予完全磁盘访问权限"
            : "数据库权限：未授权（需在系统设置中开启 FDA）"
    }

    /// Renders a crisp Apple-native template status bar icon:
    /// - Active: solid `message.fill` SF Symbol
    /// - Paused: hollow `message` SF Symbol overlaid with a clean diagonal slash
    private static func makeStatusIcon(enabled: Bool) -> NSImage {
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        if enabled {
            if let img = NSImage(systemSymbolName: "message.fill", accessibilityDescription: "Messages Helper Active")?
                .withSymbolConfiguration(config) {
                img.isTemplate = true
                return img
            }
        }

        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { rect in
            if let base = NSImage(systemSymbolName: "message", accessibilityDescription: "Messages Helper Paused")?
                .withSymbolConfiguration(config) {
                let imgSize = base.size
                let drawRect = NSRect(
                    x: (rect.width - imgSize.width) / 2,
                    y: (rect.height - imgSize.height) / 2,
                    width: imgSize.width,
                    height: imgSize.height
                )
                base.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 0.9)
            }

            // Draw a clean diagonal slash across the bubble
            let path = NSBezierPath()
            path.lineWidth = 1.6
            path.lineCapStyle = .round
            path.move(to: NSPoint(x: 3.0, y: 3.0))
            path.line(to: NSPoint(x: 15.0, y: 15.0))
            NSColor.black.setStroke()
            path.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }
}
