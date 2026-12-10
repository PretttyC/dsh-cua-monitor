import AppKit

/// One `apply` surface for the whole helper: menu bar item, IPC server, and the
/// monitor manager. Nothing here takes focus away from the user's application.
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var server: IPCServer?
    private var statusItem: NSStatusItem?
    private var permissionTimer: Timer?
    private var lastPermission = Permissions.screenRecordingGranted
    private var defaultFPS: Int = 5

    func applicationDidFinishLaunching(_ notification: Notification) {
        loadSettings()
        installStatusItem()
        watchForPermission()
        MonitorManager.shared.onEvent = { [weak self] event in
            self?.server?.emit(event)
            self?.refreshStatusItem()
        }

        let server = IPCServer(path: Permissions.socketPath) { [weak self] request in
            self?.handle(request) ?? ["error": "helper is not ready"]
        }
        do {
            try server.start()
            self.server = server
        } catch {
            NSLog("dsh-cua-monitor: IPC unavailable — \(error)")
            presentFatal("控制通道启动失败：\(error)")
        }

        if !Permissions.screenRecordingGranted {
            Permissions.requestScreenRecording()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MonitorManager.shared.closeAll()
        server?.stop()
    }

    // MARK: - Commands

    /// AppKit windows may only be created and mutated on the main thread, and the
    /// IPC server reads on its own queue.
    private func handle(_ request: [String: Any]) -> [String: Any] {
        if Thread.isMainThread { return perform(request) }
        return DispatchQueue.main.sync { perform(request) }
    }

    private func perform(_ request: [String: Any]) -> [String: Any] {
        let op = request["op"] as? String ?? ""
        switch op {
        case "ping":
            let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
            let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
            return ["data": ["version": "\(short) (\(build))", "monitors": MonitorManager.shared.list().count,
                             "screenRecording": Permissions.screenRecordingGranted]]
        case "list":
            return ["data": ["monitors": MonitorManager.shared.list()]]
        case "open":
            guard let mid = request["mid"] as? String, !mid.isEmpty else { return ["error": "mid is required"] }
            // A display mirror needs no window; `display: true` means the main display.
            var displayId = (request["displayId"] as? NSNumber)?.uint32Value ?? 0
            if displayId == 0, (request["display"] as? NSNumber)?.boolValue == true
                || (request["display"] as? Bool) == true {
                displayId = CGMainDisplayID()
            }
            let windowId = (request["windowId"] as? NSNumber)?.uint32Value ?? 0
            if windowId == 0 && displayId == 0 {
                return ["error": "windowId or displayId is required"]
            }
            let fps = (request["fps"] as? NSNumber)?.intValue ?? defaultFPS
            let spec = MonitorController.Spec(
                mid: mid,
                windowId: windowId,
                displayId: displayId,
                appName: request["appName"] as? String ?? "",
                title: request["title"] as? String ?? "",
                session: request["session"] as? String ?? "",
                fps: fps,
                maxPixelWidth: CGFloat((request["maxPixelWidth"] as? NSNumber)?.doubleValue ?? 0)
            )
            let result = MonitorManager.shared.open(spec)
            refreshStatusItem()
            return ["data": result]
        case "close":
            guard let mid = request["mid"] as? String else { return ["error": "mid is required"] }
            MonitorManager.shared.close(mid)
            refreshStatusItem()
            return ["data": ["mid": mid]]
        case "cursor":
            guard let mid = request["mid"] as? String else { return ["error": "mid is required"] }
            let nx = (request["nx"] as? NSNumber)?.doubleValue ?? 0
            let ny = (request["ny"] as? NSNumber)?.doubleValue ?? 0
            let visible = (request["visible"] as? NSNumber)?.boolValue ?? (request["visible"] as? Bool) ?? true
            var global: CGPoint?
            if let gx = (request["gx"] as? NSNumber)?.doubleValue,
               let gy = (request["gy"] as? NSNumber)?.doubleValue {
                global = CGPoint(x: gx, y: gy)
            }
            let ok = MonitorManager.shared.cursor(
                mid,
                nx: nx,
                ny: ny,
                global: global,
                visible: visible,
                action: request["action"] as? String,
                click: (request["click"] as? NSNumber)?.boolValue ?? (request["click"] as? Bool) ?? false
            )
            return ok ? ["data": ["mid": mid]] : ["error": "no-monitor", "code": "NO_MONITOR"]
        case "fps":
            if let mid = request["mid"] as? String {
                let fps = (request["fps"] as? NSNumber)?.intValue ?? defaultFPS
                return MonitorManager.shared.setFPS(mid, fps: fps)
                    ? ["data": ["mid": mid, "fps": fps]]
                    : ["error": "no-monitor", "code": "NO_MONITOR"]
            }
            defaultFPS = max(1, min((request["fps"] as? NSNumber)?.intValue ?? defaultFPS, 30))
            saveSettings()
            rebuildMenu()
            return ["data": ["fps": defaultFPS]]
        case "closeAll":
            MonitorManager.shared.closeAll()
            refreshStatusItem()
            return ["data": ["closed": true]]
        case "permission":
            let granted = Permissions.screenRecordingGranted
            if !granted {
                Permissions.requestScreenRecording()
                Permissions.openScreenRecordingSettings()
            }
            return ["data": ["granted": granted]]
        case "probe":
            guard let raw = (request["windowId"] as? NSNumber)?.uint32Value else {
                return ["error": "windowId required", "code": "BAD_ARGS"]
            }
            return ["data": MonitorManager.shared.probe(windowID: raw)]
        case "quit":
            // Let the reply reach the client before the process goes away.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                NSApplication.shared.terminate(nil)
            }
            return ["data": ["bye": true]]
        default:
            return ["error": "unknown op: \(op)", "code": "UNKNOWN_OP"]
        }
    }

    // MARK: - Status item

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "macwindow.on.rectangle", accessibilityDescription: "DSH CUA Monitor")
        item.button?.image?.isTemplate = true
        statusItem = item
        rebuildMenu()
    }

    private func refreshStatusItem() {
        rebuildMenu()
    }

    private func rebuildMenu() {
        guard let statusItem else { return }
        let menu = NSMenu()
        let count = MonitorManager.shared.list().count
        menu.addItem(withTitle: "DSH CUA Monitor", action: nil, keyEquivalent: "")
        let summary = NSMenuItem(title: count == 0 ? "暂无悬浮窗" : "\(count) 个悬浮窗", action: nil, keyEquivalent: "")
        summary.isEnabled = false
        menu.addItem(summary)
        menu.addItem(.separator())

        let expand = NSMenuItem(title: "展开全部面板", action: #selector(expandAllPanels), keyEquivalent: "e")
        expand.target = self
        menu.addItem(expand)
        menu.addItem(.separator())

        let fpsItem = NSMenuItem(title: "默认帧率", action: nil, keyEquivalent: "")
        let fpsMenu = NSMenu()
        for preset in MonitorController.presets {
            let entry = NSMenuItem(title: "\(preset) fps", action: #selector(chooseDefaultFPS(_:)), keyEquivalent: "")
            entry.target = self
            entry.tag = preset
            entry.state = preset == defaultFPS ? .on : .off
            fpsMenu.addItem(entry)
        }
        fpsItem.submenu = fpsMenu
        menu.addItem(fpsItem)

        let permission = NSMenuItem(title: Permissions.screenRecordingGranted ? "屏幕录制：已授权" : "屏幕录制：去授权…",
                                    action: #selector(openPermission), keyEquivalent: "")
        permission.target = self
        menu.addItem(permission)

        menu.addItem(.separator())
        let closeAll = NSMenuItem(title: "关闭全部悬浮窗", action: #selector(closeAll), keyEquivalent: "")
        closeAll.target = self
        closeAll.isEnabled = count > 0
        menu.addItem(closeAll)
        let retry = NSMenuItem(title: "重试录制", action: #selector(retryCapture), keyEquivalent: "r")
        retry.target = self
        menu.addItem(retry)
        let quit = NSMenuItem(title: "退出", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        statusItem.menu = menu
    }

    @objc private func chooseDefaultFPS(_ sender: NSMenuItem) {
        defaultFPS = max(1, min(sender.tag, 30))
        saveSettings()
        rebuildMenu()
    }

    @objc private func openPermission() {
        if !Permissions.screenRecordingGranted { Permissions.requestScreenRecording() }
        Permissions.openScreenRecordingSettings()
    }

    @objc private func closeAll() {
        MonitorManager.shared.closeAll()
        rebuildMenu()
    }

    /// Panels opened before the grant would otherwise stay on the error screen.
    private func watchForPermission() {
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            let granted = Permissions.screenRecordingGranted
            if granted, !self.lastPermission { MonitorManager.shared.retryAll() }
            self.lastPermission = granted
        }
    }

    @objc private func expandAllPanels() {
        MonitorManager.shared.expandAll()
    }

    @objc private func retryCapture() {
        MonitorManager.shared.retryAll()
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }

    // MARK: - Settings

    private func loadSettings() {
        guard let data = FileManager.default.contents(atPath: Permissions.settingsPath),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let fps = object["defaultFPS"] as? Int else { return }
        defaultFPS = max(1, min(fps, 30))
    }

    private func saveSettings() {
        let object: [String: Any] = ["defaultFPS": defaultFPS]
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        try? data.write(to: URL(fileURLWithPath: Permissions.settingsPath))
    }

    private func presentFatal(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "DSH CUA Monitor"
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "好")
        alert.runModal()
    }
}