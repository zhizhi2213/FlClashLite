import AppKit
import Darwin
import Foundation

public struct HostBundlePaths {
    public let corePath: String
    public let uiExecutablePath: String?
    public let uiAppBundleURL: URL?

    public static func resolve() -> HostBundlePaths {
        let env = ProcessInfo.processInfo.environment
        let fm = FileManager.default
        let bundleURL = Bundle.main.bundleURL

        // 1. Resolve FlClashCore
        let coreCandidates: [String] = [
            env["FLCLASH_LITE_CORE_PATH"],
            bundleURL.appendingPathComponent("Contents/Helpers/FlClashCore").path,
            bundleURL.appendingPathComponent("Contents/MacOS/FlClashCore").path,
            "/Applications/FlClash.app/Contents/MacOS/FlClashCore",
        ].compactMap { $0 }
        let corePath = coreCandidates.first(where: { fm.isExecutableFile(atPath: $0) })
            ?? coreCandidates.last!

        // 2. Resolve FlClashUI.app
        let uiAppCandidates: [URL] = [
            env["FLCLASH_LITE_UI_APP"].map { URL(fileURLWithPath: $0) },
            bundleURL.appendingPathComponent("Contents/Helpers/FlClashUI.app"),
            URL(fileURLWithPath: "/Applications/FlClash.app"),
        ].compactMap { $0 }
        let uiApp = uiAppCandidates.first(where: { fm.fileExists(atPath: $0.path) })
        let uiExec = uiApp.flatMap { appURL -> String? in
            let bundle = Bundle(url: appURL)
            if let path = bundle?.executablePath, fm.isExecutableFile(atPath: path) {
                return path
            }
            let fallback = appURL.appendingPathComponent("Contents/MacOS/FlClash").path
            return fm.isExecutableFile(atPath: fallback) ? fallback : nil
        }

        return HostBundlePaths(
            corePath: corePath,
            uiExecutablePath: uiExec,
            uiAppBundleURL: uiApp
        )
    }
}

/// Native macOS menu bar host (`LSUIElement`) that keeps `FlClashCore` alive continuously
/// and spawns/terminates `FlClashUI.app` on demand for true zero-RAM lightweight mode.
public final class MenuBarAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, CoreBrokerDelegate {
    private let paths = HostBundlePaths.resolve()
    private let store = SessionStore()
    private let systemProxy = SystemProxyManager()
    private lazy var broker = CoreBroker(
        corePath: paths.corePath,
        store: store,
        systemProxy: systemProxy
    )

    private var lockFd: Int32 = -1
    private var statusItem: NSStatusItem?
    private var uiProcess: Process?
    private var autoLightweightTimer: Timer?
    private var latestState = BrokerRuntimeState()
    private var preferences = HostPreferences()
    private var sigtermSource: DispatchSourceSignal?
    private var sigintSource: DispatchSourceSignal?
    private var isQuitting = false
    private var isMenuOpen = false
    private var pendingMenuRebuild = false

    public override init() {
        super.init()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        preferences = store.loadPreferences()

        if !acquireSingleInstanceLock() {
            _ = CoreBroker.notifyExistingInstanceOpenUI(socketPath: broker.hostSocketPath)
            NSApp.terminate(nil)
            return
        }

        setupStatusItem()
        setupShutdownObservers()

        broker.delegate = self
        do {
            try broker.start(replayLastSession: true)
            latestState = broker.currentState()
            rebuildMenu()
        } catch {
            showAlert(title: "FlClashCore 启动失败", message: "\(error)\n\nCore 路径: \(paths.corePath)")
        }

        // If no saved session exists yet or user disabled silent launch, open UI immediately
        // so the user can select/apply a profile on first run.
        let hasSavedSession = store.loadSnapshot().applyParamsJSON != nil
        if !preferences.silentLaunch || !hasSavedSession {
            openUI()
        }
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openUI()
        return false
    }

    public func applicationWillTerminate(_ notification: Notification) {
        if !isQuitting {
            isQuitting = true
            terminateUI(wait: true)
            broker.shutdown()
            releaseLock()
        }
    }

    private func releaseLock() {
        if lockFd >= 0 {
            close(lockFd)
            lockFd = -1
        }
    }

    // MARK: - Single Instance Lock

    private func acquireSingleInstanceLock() -> Bool {
        let lockPath = store.baseDir.appendingPathComponent("host.lock").path
        let fd = open(lockPath, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return true }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            return false
        }
        lockFd = fd
        return true
    }

    // MARK: - Shutdown & Power-Off Guards

    private func setupShutdownObservers() {
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleSystemWillPowerOff),
            name: NSWorkspace.willPowerOffNotification,
            object: nil
        )

        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler { [weak self] in
            self?.quitCompletely()
        }
        term.resume()
        sigtermSource = term

        signal(SIGINT, SIG_IGN)
        let intr = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intr.setEventHandler { [weak self] in
            self?.quitCompletely()
        }
        intr.resume()
        sigintSource = intr
    }

    @objc private func handleSystemWillPowerOff() {
        quitCompletely()
    }

    // MARK: - Status Item & Menu

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateStatusIcon()
        rebuildMenu()
    }

    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        let running = latestState.engineState == "running"
        let symbolName: String
        if !running {
            symbolName = "bolt.slash"
        } else if latestState.tunEnabled {
            symbolName = "shield.lefthalf.filled"
        } else {
            symbolName = "paperplane.fill"
        }
        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "FlClash") {
            img.isTemplate = true
            button.image = img
            button.title = ""
        } else {
            button.title = running ? "FC" : "FC×"
        }
        button.toolTip = running
            ? "FlClash (\(latestState.mode)\(latestState.uiAttached ? "" : " · 轻量模式"))"
            : "FlClash (已停止)"
    }

    private func rebuildMenu() {
        guard !isQuitting else { return }
        updateStatusIcon()
        if isMenuOpen {
            pendingMenuRebuild = true
            return
        }
        pendingMenuRebuild = false
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false

        let running = latestState.engineState == "running"
        let statusLine = running
            ? (latestState.uiAttached ? "运行中 · 完整界面" : "运行中 · 轻量模式")
            : "核心已停止"
        let header = NSMenuItem(title: statusLine, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let openItem = NSMenuItem(
            title: latestState.uiAttached ? "显示主界面" : "打开主界面",
            action: #selector(menuOpenUI),
            keyEquivalent: ""
        )
        openItem.target = self
        menu.addItem(openItem)

        if latestState.uiAttached {
            let liteItem = NSMenuItem(
                title: "进入轻量模式（关闭界面释放内存）",
                action: #selector(menuEnterLightweight),
                keyEquivalent: ""
            )
            liteItem.target = self
            menu.addItem(liteItem)
        }

        let toggleRunItem = NSMenuItem(
            title: running ? "停止代理" : "启动代理",
            action: #selector(menuToggleRunning),
            keyEquivalent: ""
        )
        toggleRunItem.target = self
        menu.addItem(toggleRunItem)

        menu.addItem(.separator())

        // Routing modes
        for (value, label) in [("rule", "规则模式"), ("global", "全局模式"), ("direct", "直连模式")] {
            let item = NSMenuItem(title: label, action: #selector(menuSelectMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = value
            item.state = (latestState.mode.lowercased() == value) ? .on : .off
            menu.addItem(item)
        }

        // Dynamic proxy groups (aligned with FlClash's `_shownGroups` and `trayGroupItemLimit = 100`)
        let visibleGroups: [ProxyGroupSummary]
        switch latestState.mode.lowercased() {
        case "direct":
            visibleGroups = []
        case "global":
            visibleGroups = latestState.groups
        default: // "rule"
            visibleGroups = latestState.groups.filter { !$0.hidden && $0.name != "GLOBAL" }
        }
        if !visibleGroups.isEmpty {
            menu.addItem(.separator())
            for group in visibleGroups {
                let title = group.now.map { "\(group.name)  [\($0)]" } ?? group.name
                let groupItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                let sub = NSMenu()
                for node in group.all.prefix(100) {
                    let nodeItem = NSMenuItem(title: node, action: #selector(menuSelectProxy(_:)), keyEquivalent: "")
                    nodeItem.target = self
                    nodeItem.representedObject = [group.name, node]
                    nodeItem.state = (node == group.now) ? .on : .off
                    sub.addItem(nodeItem)
                }
                groupItem.submenu = sub
                menu.addItem(groupItem)
            }
        }

        menu.addItem(.separator())

        let sysProxyItem = NSMenuItem(title: "系统代理", action: #selector(menuToggleSystemProxy), keyEquivalent: "")
        sysProxyItem.target = self
        sysProxyItem.state = latestState.systemProxyEnabled ? .on : .off
        menu.addItem(sysProxyItem)

        let tunItem = NSMenuItem(title: "TUN 模式", action: #selector(menuToggleTun), keyEquivalent: "")
        tunItem.target = self
        tunItem.state = latestState.tunEnabled ? .on : .off
        menu.addItem(tunItem)

        menu.addItem(.separator())

        // Lightweight settings submenu
        let liteSettingsItem = NSMenuItem(title: "轻量模式设置", action: nil, keyEquivalent: "")
        let liteMenu = NSMenu()

        let silentItem = NSMenuItem(title: "启动时静默进入轻量模式", action: #selector(menuToggleSilentLaunch), keyEquivalent: "")
        silentItem.target = self
        silentItem.state = preferences.silentLaunch ? .on : .off
        liteMenu.addItem(silentItem)
        liteMenu.addItem(.separator())

        for (minutes, label) in [
            (0, "关闭窗口立即进入轻量模式"),
            (1, "关闭窗口 1 分钟后自动进入"),
            (5, "关闭窗口 5 分钟后自动进入"),
            (15, "关闭窗口 15 分钟后自动进入"),
            (-1, "仅手动进入轻量模式"),
        ] {
            let item = NSMenuItem(title: label, action: #selector(menuSetAutoLightweight(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = minutes
            item.state = (preferences.autoLightweightMinutes == minutes) ? .on : .off
            liteMenu.addItem(item)
        }
        liteSettingsItem.submenu = liteMenu
        menu.addItem(liteSettingsItem)

        let refreshItem = NSMenuItem(title: "刷新状态", action: #selector(menuRefresh), keyEquivalent: "")
        refreshItem.target = self
        menu.addItem(refreshItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "彻底退出 FlClash", action: #selector(menuQuitAll), keyEquivalent: "")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem?.menu = menu
    }

    // MARK: - NSMenuDelegate

    public func menuWillOpen(_ menu: NSMenu) {
        isMenuOpen = true
    }

    public func menuDidClose(_ menu: NSMenu) {
        isMenuOpen = false
        if pendingMenuRebuild {
            pendingMenuRebuild = false
            DispatchQueue.main.async { [weak self] in
                self?.rebuildMenu()
            }
        }
    }

    // MARK: - UI Process Management

    private func openUI() {
        cancelAutoLightweightTimer()

        if let proc = uiProcess, proc.isRunning {
            if let runningApp = NSRunningApplication(processIdentifier: proc.processIdentifier) {
                runningApp.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
            }
            return
        }

        guard let execPath = paths.uiExecutablePath else {
            showAlert(title: "未找到 FlClash UI", message: "请先构建并合包 FlClashUI.app，或设置环境变量 FLCLASH_LITE_UI_APP。")
            return
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: execPath)
        var env = ProcessInfo.processInfo.environment
        env["FLCLASH_LITE_HOST_SOCK"] = broker.hostSocketPath
        env["FLCLASH_LITE_CORE_PATH"] = paths.corePath
        env["FLCLASH_LITE_CLOSE_DETACH"] = (preferences.autoLightweightMinutes == 0) ? "1" : "0"
        proc.environment = env
        proc.terminationHandler = { [weak self] terminated in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if self.uiProcess?.processIdentifier == terminated.processIdentifier {
                    self.uiProcess = nil
                }
                self.cancelAutoLightweightTimer()
                self.broker.detachUI()
                self.rebuildMenu()
            }
        }

        do {
            try proc.run()
            uiProcess = proc
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                if let app = NSRunningApplication(processIdentifier: proc.processIdentifier) {
                    app.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
                }
            }
        } catch {
            showAlert(title: "启动主界面失败", message: "\(error)")
        }
    }

    private func enterLightweightMode() {
        cancelAutoLightweightTimer()
        terminateUI(wait: false)
    }

    private func terminateUI(wait: Bool) {
        guard let proc = uiProcess, proc.isRunning else {
            uiProcess = nil
            return
        }
        // SIGTERM triggers Flutter's `detachToLightweight` so preferences & window geometry are saved.
        proc.terminate()
        if wait {
            let deadline = Date().addingTimeInterval(1.2)
            while proc.isRunning && Date() < deadline {
                usleep(20_000)
            }
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
            }
            uiProcess = nil
        }
    }

    private func scheduleAutoLightweightIfNeeded() {
        cancelAutoLightweightTimer()
        let minutes = preferences.autoLightweightMinutes
        guard minutes > 0 else {
            if minutes == 0 {
                enterLightweightMode()
            }
            return
        }
        autoLightweightTimer = Timer.scheduledTimer(
            withTimeInterval: TimeInterval(minutes * 60),
            repeats: false
        ) { [weak self] _ in
            self?.enterLightweightMode()
        }
    }

    private func cancelAutoLightweightTimer() {
        autoLightweightTimer?.invalidate()
        autoLightweightTimer = nil
    }

    // MARK: - CoreBrokerDelegate

    public func brokerDidUpdateState(_ state: BrokerRuntimeState) {
        latestState = state
        rebuildMenu()
    }

    public func brokerDidReceiveOpenUIRequest() {
        openUI()
    }

    public func brokerDidReceiveWindowVisibility(_ visible: Bool) {
        if visible {
            cancelAutoLightweightTimer()
        } else {
            scheduleAutoLightweightIfNeeded()
        }
    }

    // MARK: - Menu Actions

    @objc private func menuOpenUI() { openUI() }
    @objc private func menuEnterLightweight() { enterLightweightMode() }
    @objc private func menuToggleRunning() { broker.toggleEngineRunning() }
    @objc private func menuToggleSystemProxy() { broker.setSystemProxyEnabled(!latestState.systemProxyEnabled) }
    @objc private func menuToggleTun() { broker.setTunEnabled(!latestState.tunEnabled) }
    @objc private func menuRefresh() { broker.refreshRuntimeStateAsync() }
    @objc private func menuQuitAll() {
        DispatchQueue.main.async { [weak self] in
            self?.quitCompletely()
        }
    }

    @objc private func menuSelectMode(_ sender: NSMenuItem) {
        guard let mode = sender.representedObject as? String else { return }
        broker.setMode(mode)
    }

    @objc private func menuSelectProxy(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [String], pair.count == 2 else { return }
        broker.selectProxy(group: pair[0], proxy: pair[1])
    }

    @objc private func menuToggleSilentLaunch() {
        preferences.silentLaunch.toggle()
        store.savePreferences(preferences)
        rebuildMenu()
    }

    @objc private func menuSetAutoLightweight(_ sender: NSMenuItem) {
        guard let minutes = sender.representedObject as? Int else { return }
        preferences.autoLightweightMinutes = minutes
        store.savePreferences(preferences)
        rebuildMenu()
    }

    private func quitCompletely() {
        guard !isQuitting else { return }
        isQuitting = true
        cancelAutoLightweightTimer()

        // Immediately hide status bar icon so user gets instant feedback.
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }

        // Hard watchdog guarantees the process always terminates even if a child hangs.
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 3.5) {
            HostLogger.log("Shutdown watchdog fired; forcing exit(0)")
            Darwin.exit(0)
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else {
                Darwin.exit(0)
            }
            self.terminateUI(wait: true)
            self.broker.shutdown()
            self.releaseLock()
            Darwin.exit(0)
        }
    }

    private func showAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.runModal()
    }
}

public enum MenuBarApp {
    private static var retainedDelegate: MenuBarAppDelegate?

    public static func run() {
        let app = NSApplication.shared
        let delegate = MenuBarAppDelegate()
        retainedDelegate = delegate
        app.delegate = delegate
        app.run()
    }
}
