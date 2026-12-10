import AppKit
import CoreGraphics
import ScreenCaptureKit

/// One floating mirror: a non-activating panel that shows a live window image,
/// a synthetic pointer, and a small heads-up strip.
final class MonitorPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// The yellow button collapses the panel into its title bar instead of
    /// dropping it in the Dock: an accessory app has no Dock icon, so a real
    /// miniaturize would put the mirror somewhere the user cannot click it.
    var onCollapse: (() -> Void)?

    override func performMiniaturize(_ sender: Any?) {
        if let onCollapse {
            onCollapse()
        } else {
            super.performMiniaturize(sender)
        }
    }

    /// Clicking the yellow button goes through `miniaturize:` on some paths.
    override func miniaturize(_ sender: Any?) {
        if let onCollapse {
            onCollapse()
        } else {
            super.miniaturize(sender)
        }
    }
}

/// Draws the pointer and the heads-up strip over the captured image. The image
/// itself lives in a layer below, so frames never trigger a Core Graphics redraw
/// of this view.
final class MonitorOverlay: NSView {
    var cursor: CGPoint?            // normalized 0…1 inside the captured image
    var cursorVisible = false
    var rippleStart: CFTimeInterval?
    var caption = ""
    var status = ""
    var message: String?
    var imageAspect: CGFloat = 1.6

    var imageRect: CGRect {
        let bounds = self.bounds
        guard bounds.width > 1, bounds.height > 1, imageAspect > 0 else { return bounds }
        let scale = min(bounds.width / imageAspect, bounds.height)
        let width = imageAspect * scale
        return CGRect(x: (bounds.width - width) / 2, y: (bounds.height - scale) / 2, width: width, height: scale)
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let rect = imageRect

        context.setFillColor(NSColor.black.cgColor)
        if message == nil {
            // Punch the image rect out of the letterbox fill so the captured
            // frame (a layer behind this view) stays visible.
            context.addRect(bounds)
            context.addRect(rect)
            context.fillPath(using: .evenOdd)
        } else {
            context.fill(bounds)
        }

        if let message {
            draw(centered: message, in: bounds)
        }

        if cursorVisible, let cursor {
            let point = CGPoint(x: rect.minX + cursor.x * rect.width, y: rect.minY + cursor.y * rect.height)
            drawCursor(at: point)
            drawRipple(at: point)
        }
        drawHeadsUp()
    }

    private func drawCursor(at point: CGPoint) {
        let path = NSBezierPath()
        path.move(to: CGPoint(x: 0, y: 0))
        path.line(to: CGPoint(x: 0, y: 17.4))
        path.line(to: CGPoint(x: 4.5, y: 13.4))
        path.line(to: CGPoint(x: 7.6, y: 20.4))
        path.line(to: CGPoint(x: 10.4, y: 19.1))
        path.line(to: CGPoint(x: 7.4, y: 12.5))
        path.line(to: CGPoint(x: 12.8, y: 12.5))
        path.close()
        path.lineWidth = 1.2

        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.45)
        shadow.shadowBlurRadius = 3
        shadow.shadowOffset = CGSize(width: 1, height: 1)
        shadow.set()
        let transform = AffineTransform(translationByX: point.x, byY: point.y)
        path.transform(using: transform)
        NSColor.white.setFill()
        path.fill()
        NSGraphicsContext.restoreGraphicsState()

        NSColor.black.withAlphaComponent(0.85).setStroke()
        path.stroke()
    }

    private func drawRipple(at point: CGPoint) {
        guard let rippleStart else { return }
        let elapsed = CACurrentMediaTime() - rippleStart
        guard elapsed >= 0, elapsed < 0.55 else { return }
        let progress = CGFloat(elapsed / 0.55)
        let radius = 7 + 22 * progress
        let alpha = 0.85 * (1 - progress)
        let circle = NSBezierPath(ovalIn: CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2))
        circle.lineWidth = 2
        NSColor.systemBlue.withAlphaComponent(alpha).setStroke()
        circle.stroke()
    }

    private func drawHeadsUp() {
        let text = caption.isEmpty ? status : caption
        guard !text.isEmpty else { return }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.92),
        ]
        let attributed = NSAttributedString(string: text, attributes: attributes)
        let size = attributed.size()
        let padding = CGSize(width: 8, height: 5)
        let box = CGRect(
            x: bounds.minX + 8,
            y: bounds.maxY - size.height - padding.height * 2 - 8,
            width: size.width + padding.width * 2,
            height: size.height + padding.height * 2
        )
        NSColor.black.withAlphaComponent(0.55).setFill()
        NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
        attributed.draw(at: CGPoint(x: box.minX + padding.width, y: box.minY + padding.height))
    }

    private func draw(centered message: String, in rect: CGRect) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: paragraph,
        ]
        let attributed = NSAttributedString(string: message, attributes: attributes)
        let height = attributed.boundingRect(with: CGSize(width: rect.width - 32, height: .greatestFiniteMagnitude),
                                             options: [.usesLineFragmentOrigin]).height
        attributed.draw(with: CGRect(x: rect.minX + 16, y: rect.midY - height / 2, width: rect.width - 32, height: height),
                        options: [.usesLineFragmentOrigin])
    }
}

/// Owns one panel, its overlay, its capture stream, and its frame-rate preset.
final class MonitorController: NSObject, NSWindowDelegate {
    struct Spec {
        let mid: String
        let windowId: CGWindowID
        /// Non-zero selects a whole-display mirror; `windowId` is then unused.
        let displayId: CGDirectDisplayID
        let appName: String
        let title: String
        let session: String
        let fps: Int
        let maxPixelWidth: CGFloat
    }

    static let presets = [5, 10, 15, 24, 30]

    private(set) var mid: String
    private let spec: Spec
    private let panel: MonitorPanel
    private let overlay = MonitorOverlay()
    private let imageHost = NSView()
    private let capture = WindowCapture()
    private let fpsPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let displayName: String
    private var imageAspect: CGFloat = 1.6
    private var fps: Int
    private var rippleTimer: Timer?
    private var closed = false
    private var collapsed = false
    private var expandedFrame: CGRect = .zero

    var onClose: ((String) -> Void)?

    init(spec: Spec, index: Int) {
        self.spec = spec
        self.mid = spec.mid
        self.fps = max(1, min(spec.fps, 30))

        let mirroredDisplay = spec.displayId != 0
        let meta = mirroredDisplay
            ? (size: CGDisplayBounds(spec.displayId).size, owner: "整屏", title: "")
            : MonitorController.windowMeta(windowId: spec.windowId)
        self.displayName = mirroredDisplay ? "整屏" : (spec.appName.isEmpty ? meta.owner : spec.appName)
        // A whole-screen mirror starts deliberately small — it is a thumbnail you
        // glance at, and resizing up is one drag away. A window mirror starts at the
        // window's own size, capped to a comfortable share.
        let visible = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let size: CGSize
        if mirroredDisplay {
            let width: CGFloat = 320
            let aspect = max(meta.size.width / max(meta.size.height, 1), 0.5)
            size = CGSize(width: width, height: max(180, (width / aspect).rounded()))
        } else {
            let fit = min(1, min(visible.width * 0.6 / max(meta.size.width, 1),
                                 visible.height * 0.68 / max(meta.size.height, 1)))
            size = CGSize(width: (meta.size.width * fit).rounded(),
                          height: (meta.size.height * fit).rounded())
        }
        panel = MonitorPanel(contentRect: CGRect(origin: .zero, size: size),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .nonactivatingPanel, .utilityWindow],
                             backing: .buffered,
                             defer: false)
        super.init()

        panel.delegate = self
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.title = mirroredDisplay ? "CUA · 整屏" : "CUA · \(displayName)"
        panel.subtitle = spec.session
        panel.minSize = CGSize(width: 260, height: 180)
        panel.isMovableByWindowBackground = true
        panel.animationBehavior = .utilityWindow

        panel.onCollapse = { [weak self] in self?.toggleCollapsed() }
        buildContent()
        if let saved = PanelFrames.load(mid: spec.mid) {
            panel.setFrame(MonitorController.onScreen(saved), display: false)
        } else {
            position(index: index)
        }
        installTitleAccessory()
        startCapture()
    }

    // MARK: - Public commands

    func show() {
        panel.orderFrontRegardless()
    }

    /// Global, top-left-origin point in the same space as `CGWindowListCopyWindowInfo`
    /// bounds. A display mirror normalizes against the display frame instead of the
    /// panel's own bounds.
    var pendingGlobal: CGPoint?

    func updateCursor(nx: Double, ny: Double, visible: Bool, action: String?, click: Bool) {
        var point = CGPoint(x: clamp(nx), y: clamp(ny))
        if spec.displayId != 0 {
            if let global = pendingGlobal {
                let bounds = CGDisplayBounds(spec.displayId)
                if bounds.width > 1, bounds.height > 1 {
                    point = CGPoint(x: clamp((global.x - bounds.minX) / bounds.width),
                                    y: clamp((global.y - bounds.minY) / bounds.height))
                }
            } else {
                // No absolute point (an action without a window): keep the pointer
                // where it was instead of teleporting it with window coordinates.
                point = overlay.cursor ?? point
            }
        }
        overlay.cursor = point
        overlay.cursorVisible = visible
        if let action { overlay.caption = "\(displayName) · \(action)" }
        overlay.needsDisplay = true
        if click { pulse() }
    }

    func update(fps newValue: Int) {
        let value = max(1, min(newValue, 30))
        guard value != fps else { return }
        fps = value
        selectPreset(value)
        overlay.status = "\(value) fps"
        overlay.caption = "\(displayName) · \(value) fps"
        overlay.needsDisplay = true
        Task { await capture.update(fps: value) }
    }

    func closePanel() {
        guard !closed else { return }
        // windowWillClose performs the teardown; closing here would skip it.
        panel.close()
    }

    // MARK: - Build

    private func buildContent() {
        let container = NSView(frame: panel.contentLayoutRect)
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.black.cgColor

        imageHost.wantsLayer = true
        imageHost.layer?.backgroundColor = NSColor.black.cgColor
        imageHost.layer?.contentsGravity = .resizeAspect
        // Trilinear keeps downscales from shimmering and upscales from going soft;
        // the layer must also know the real backing scale or every frame is drawn
        // at 1x and stretched by the compositor.
        imageHost.layer?.minificationFilter = .trilinear
        imageHost.layer?.magnificationFilter = .trilinear
        imageHost.layer?.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        imageHost.translatesAutoresizingMaskIntoConstraints = false

        overlay.wantsLayer = true
        overlay.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(imageHost)
        container.addSubview(overlay)
        NSLayoutConstraint.activate([
            imageHost.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            imageHost.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            imageHost.topAnchor.constraint(equalTo: container.topAnchor),
            imageHost.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            overlay.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            overlay.topAnchor.constraint(equalTo: container.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])

        panel.contentView = container
        overlay.caption = "\(displayName) · \(fps) fps"
        overlay.message = Permissions.screenRecordingGranted ? "正在连接窗口…" : "需要「屏幕录制」权限才能显示画面"
    }

    private func installTitleAccessory() {
        let holder = NSView(frame: CGRect(x: 0, y: 0, width: 92, height: 24))
        fpsPopup.frame = CGRect(x: 0, y: 0, width: 92, height: 22)
        fpsPopup.controlSize = .small
        fpsPopup.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        fpsPopup.addItems(withTitles: MonitorController.presets.map { "\($0) fps" })
        fpsPopup.target = self
        fpsPopup.action = #selector(presetChanged(_:))
        selectPreset(fps)
        holder.addSubview(fpsPopup)
        let accessory = NSTitlebarAccessoryViewController()
        accessory.view = holder
        accessory.layoutAttribute = .right
        panel.addTitlebarAccessoryViewController(accessory)
    }

    private func selectPreset(_ value: Int) {
        if let index = MonitorController.presets.firstIndex(of: value) {
            fpsPopup.selectItem(at: index)
        } else if let near = MonitorController.presets.min(by: { abs($0 - value) < abs($1 - value) }) {
            fpsPopup.selectItem(at: MonitorController.presets.firstIndex(of: near) ?? 0)
        }
    }

    @objc private func presetChanged(_ sender: NSPopUpButton) {
        let index = max(sender.indexOfSelectedItem, 0)
        let value = MonitorController.presets[min(index, MonitorController.presets.count - 1)]
        update(fps: value)
        NotificationCenter.default.post(name: .dshCuaMonitorFPSChanged, object: nil, userInfo: ["fps": value])
    }

    /// Capture at the panel's own device-pixel width, so one captured pixel lands on
    /// one display pixel. `maxPixelWidth` from the request is only a floor for old
    /// clients; SCK is capped at 3840 and floored at 480 so a small panel stays cheap.
    private var pixelBudget: CGFloat {
        let scale = panel.backingScaleFactor > 0 ? panel.backingScaleFactor : 2
        let auto = (panel.contentLayoutRect.width * scale).rounded()
        let requested = spec.maxPixelWidth
        let wanted = requested > 0 ? max(requested, auto) : auto
        return min(3840, max(480, wanted))
    }

    private var lastFrameAt: CFTimeInterval = 0
    private(set) var frameCount: Int = 0
    private(set) var captureSize: CGSize = .zero
    private var resizeWorkItem: DispatchWorkItem?

    private func startCapture() {
        if !Permissions.screenRecordingGranted {
            Permissions.requestScreenRecording()
        }
        capture.onFrame = { [weak self] image in
            guard let self, !self.closed else { return }
            self.lastFrameAt = CACurrentMediaTime()
            self.frameCount += 1
            let previous = self.imageAspect
            self.imageAspect = image.width > 0 ? CGFloat(image.width) / CGFloat(image.height) : self.imageAspect
            self.imageHost.layer?.contents = image
            if self.overlay.message != nil || abs(previous - self.imageAspect) > 0.001 {
                self.overlay.message = nil
                self.overlay.imageAspect = self.imageAspect
                self.overlay.needsDisplay = true
            }
        }
        capture.onRecovered = { [weak self] in
            guard let self else { return }
            self.overlay.message = nil
        }
        capture.onFailure = { [weak self] reason in
            guard let self else { return }
            self.overlay.message = "画面暂停，正在重试：\(reason)"
            self.overlay.needsDisplay = true
        }
        capture.onSize = { [weak self] size in
            guard let self else { return }
            self.captureSize = size
            let target = self.spec.displayId != 0 ? "display \(self.spec.displayId)" : "window \(self.spec.windowId)"
            NSLog("dsh-cua-monitor: capture \(Int(size.width))x\(Int(size.height)) for \(target)")
        }
        // Read the panel geometry on the main thread: touching contentLayoutRect from
        // the task below runs Auto Layout off-main and aborts the process.
        let budget = pixelBudget
        Task {
            do {
                if spec.displayId != 0 {
                    _ = try await capture.startDisplay(displayID: spec.displayId, fps: fps, maxPixelWidth: budget)
                } else {
                    _ = try await capture.start(windowID: spec.windowId, fps: fps, maxPixelWidth: budget)
                }
                await MainActor.run {
                    self.overlay.message = nil
                    self.overlay.status = "\(self.fps) fps"
                    self.overlay.needsDisplay = true
                }
            } catch {
                await MainActor.run {
                    self.overlay.message = "\(spec.displayId != 0 ? "无法捕获屏幕" : "无法捕获窗口")：\(error.localizedDescription)"
                    self.overlay.needsDisplay = true
                }
            }
        }
    }

    /// Called when the Screen Recording grant appears while panels are already open.
    func retryCapture() {
        guard !closed else { return }
        overlay.message = "正在连接窗口…"
        overlay.needsDisplay = true
        startCapture()
    }

    private func pulse() {
        overlay.rippleStart = CACurrentMediaTime()
        overlay.needsDisplay = true
        rippleTimer?.invalidate()
        rippleTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            guard let start = self.overlay.rippleStart, CACurrentMediaTime() - start < 0.6 else {
                timer.invalidate()
                self.overlay.rippleStart = nil
                self.overlay.needsDisplay = true
                return
            }
            self.overlay.needsDisplay = true
        }
    }

    private func position(index: Int) {
        guard let screen = NSScreen.main else { return }
        let visible = screen.visibleFrame
        let offset = CGFloat(index % 6) * 34
        let origin = CGPoint(
            x: visible.maxX - panel.frame.width - 24 - offset,
            y: visible.maxY - panel.frame.height - 24 - offset
        )
        panel.setFrameOrigin(origin)
    }

    private func clamp(_ value: Double) -> CGFloat {
        CGFloat(min(max(value, 0), 1))
    }

    /// Collapse to a title-bar strip / expand back. Keeps the panel on screen at
    /// all times so it can never be lost behind an app without a Dock icon.
    func toggleCollapsed() {
        guard !closed else { return }
        let barHeight = panel.frame.height - panel.contentLayoutRect.height + 2
        if collapsed {
            collapsed = false
            panel.styleMask.insert(.resizable)
            imageHost.isHidden = false
            overlay.isHidden = false
            let target = expandedFrame.width > 100 ? expandedFrame : panel.frame
            panel.setFrame(target, display: true, animate: true)
            startCapture()
        } else {
            expandedFrame = panel.frame
            PanelFrames.save(mid: mid, frame: panel.frame)
            Task { await capture.stop() }
            collapsed = true
            panel.styleMask.remove(.resizable)
            imageHost.isHidden = true
            overlay.isHidden = true
            let frame = CGRect(x: panel.frame.minX, y: panel.frame.maxY - barHeight,
                               width: panel.frame.width, height: barHeight)
            panel.setFrame(frame, display: true, animate: true)
        }
    }

    var isCollapsed: Bool { collapsed }

    func expandIfCollapsed() {
        if collapsed { toggleCollapsed() }
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        guard !closed else { return }
        closed = true
        rippleTimer?.invalidate()
        Task { await capture.stop() }
        onClose?(mid)
    }

    func windowDidResize(_ notification: Notification) {
        guard !closed, !collapsed else { return }
        PanelFrames.save(mid: mid, frame: panel.frame)
        imageHost.layer?.contentsScale = panel.backingScaleFactor
        // Debounced so a drag does not reconfigure the capture on every pixel.
        resizeWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.closed else { return }
            let budget = self.pixelBudget
            Task { await self.capture.updateBudget(maxPixelWidth: budget) }
        }
        resizeWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: item)
    }

    func windowDidChangeBackingProperties(_ notification: Notification) {
        guard !closed else { return }
        imageHost.layer?.contentsScale = panel.backingScaleFactor
        let budget = pixelBudget
        Task { await capture.updateBudget(maxPixelWidth: budget) }
    }

    func windowDidMove(_ notification: Notification) {
        guard !closed else { return }
        PanelFrames.save(mid: mid, frame: panel.frame)
    }

    /// Last line of defence: if something still manages to miniaturize the panel
    /// (Cmd-M, an automation script), bring it straight back and collapse it
    /// instead. An accessory app has no Dock icon, so a miniaturized panel would
    /// be unreachable.
    func windowDidMiniaturize(_ notification: Notification) {
        guard !closed else { return }
        Task { await capture.stop() }
        if !collapsed {
            panel.deminiaturize(nil)
            toggleCollapsed()
        }
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        guard !closed else { return }
        if overlay.message != nil {
            overlay.message = nil
            overlay.needsDisplay = true
        }
        startCapture()
    }

    var frameDescription: String {
        let f = panel.frame
        let c = panel.contentLayoutRect
        return "\(Int(f.origin.x)),\(Int(f.origin.y)),\(Int(f.width))x\(Int(f.height))|content \(Int(c.width))x\(Int(c.height))"
    }

    /// A saved frame can drift off-screen when the display layout changes; bring it
    /// back so the resize handles are always reachable.
    static func onScreen(_ frame: CGRect) -> CGRect {
        guard let screen = NSScreen.screens.first(where: { $0.frame.intersects(frame) }) ?? NSScreen.main else { return frame }
        let visible = screen.visibleFrame
        var f = frame
        f.size.width = min(f.width, max(260, visible.width - 16))
        f.size.height = min(f.height, max(180, visible.height - 16))
        f.origin.x = min(max(f.origin.x, visible.minX + 8), visible.maxX - f.width - 8)
        f.origin.y = min(max(f.origin.y, visible.minY + 8), visible.maxY - f.height - 8)
        return f
    }

    var windowId: CGWindowID { spec.windowId }
    var displayID: CGDirectDisplayID { spec.displayId }
    var currentFPS: Int { fps }
    var titleText: String { displayName }

    static func windowMeta(windowId: CGWindowID) -> (size: CGSize, owner: String, title: String) {
        var aspect: CGFloat = 16.0 / 10.0
        var owner = "窗口"
        var title = ""
        if let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowId) as? [[String: Any]],
           let entry = info.first {
            if let raw = entry[kCGWindowBounds as String] as? [String: Any],
               let rect = CGRect(dictionaryRepresentation: raw as CFDictionary),
               rect.width > 32, rect.height > 32 {
                aspect = rect.width / rect.height
            }
            if let name = entry[kCGWindowOwnerName as String] as? String, !name.isEmpty {
                owner = name
            }
            if let name = entry[kCGWindowName as String] as? String {
                title = name
            }
        }
        let maxWidth: CGFloat = 760
        let maxHeight: CGFloat = 560
        var width = maxWidth
        var height = width / aspect
        if height > maxHeight {
            height = maxHeight
            width = height * aspect
        }
        let size = CGSize(width: max(width, 360), height: max(height, 240))
        return (size, owner, title)
    }
}

/// Owns every floating panel. One panel per `mid`, independent capture streams.
final class MonitorManager {
    static let shared = MonitorManager()

    var onEvent: (([String: Any]) -> Void)?

    private var monitors: [String: MonitorController] = [:]
    private var order: [String] = []

    /// One-shot capture probe: distinguishes "no permission" from "stream stalled".
    func probe(windowID: CGWindowID) -> [String: Any] {
        let sem = DispatchSemaphore(value: 0)
        var payload: [String: Any] = ["ok": false, "error": "timeout"]
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
                    payload = ["ok": false, "error": "window-missing"]; sem.signal(); return
                }
                let filter = SCContentFilter(desktopIndependentWindow: window)
                let config = SCStreamConfiguration()
                config.width = Int(max(window.frame.width, 1))
                config.height = Int(max(window.frame.height, 1))
                config.showsCursor = false
                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                let rep = NSBitmapImageRep(cgImage: image)
                var total = 0.0
                var samples = 0
                for y in stride(from: 0, to: min(rep.pixelsHigh, 400), by: 17) {
                    for x in stride(from: 0, to: min(rep.pixelsWide, 600), by: 17) {
                        if let color = rep.colorAt(x: x, y: y) {
                            total += color.brightnessComponent
                            samples += 1
                        }
                    }
                }
                payload = [
                    "ok": true,
                    "width": image.width,
                    "height": image.height,
                    "brightness": samples > 0 ? total / Double(samples) : 0,
                ]
                sem.signal()
            } catch {
                payload = ["ok": false, "error": error.localizedDescription]
                sem.signal()
            }
        }
        _ = sem.wait(timeout: .now() + 6)
        return payload
    }

    func list() -> [[String: Any]] {
        order.compactMap { mid in
            guard let controller = monitors[mid] else { return nil }
            return [
                "mid": mid,
                "windowId": Int(controller.windowId),
                "displayId": Int(controller.displayID),
                "fps": controller.currentFPS,
                "title": controller.titleText,
                "frames": controller.frameCount,
                "pixels": "\(Int(controller.captureSize.width))x\(Int(controller.captureSize.height))",
                "frame": controller.frameDescription,
            ]
        }
    }

    func open(_ spec: MonitorController.Spec) -> [String: Any] {
        if let existing = monitors[spec.mid] {
            existing.show()
            return ["mid": spec.mid, "created": false, "windowId": Int(spec.windowId)]
        }
        let controller = MonitorController(spec: spec, index: order.count)
        controller.onClose = { [weak self] mid in
            guard let self else { return }
            self.monitors.removeValue(forKey: mid)
            self.order.removeAll { $0 == mid }
            self.onEvent?(["event": "closed", "mid": mid])
        }
        monitors[spec.mid] = controller
        order.append(spec.mid)
        controller.show()
        onEvent?(["event": "opened", "mid": spec.mid, "windowId": Int(spec.windowId)])
        return ["mid": spec.mid, "created": true, "windowId": Int(spec.windowId)]
    }

    func close(_ mid: String) {
        monitors[mid]?.closePanel()
    }

    func expandAll() {
        for controller in monitors.values { controller.expandIfCollapsed() }
    }

    func retryAll() {
        for controller in monitors.values { controller.retryCapture() }
    }

    func closeAll() {
        for mid in order { monitors[mid]?.closePanel() }
        monitors.removeAll()
        order.removeAll()
    }

    func cursor(_ mid: String, nx: Double, ny: Double, global: CGPoint?, visible: Bool, action: String?, click: Bool) -> Bool {
        guard let controller = monitors[mid] else { return false }
        controller.pendingGlobal = global
        controller.updateCursor(nx: nx, ny: ny, visible: visible, action: action, click: click)
        return true
    }

    func setFPS(_ mid: String, fps: Int) -> Bool {
        guard let controller = monitors[mid] else { return false }
        controller.update(fps: fps)
        return true
    }
}

extension Notification.Name {
    static let dshCuaMonitorFPSChanged = Notification.Name("dshCuaMonitorFPSChanged")
}
