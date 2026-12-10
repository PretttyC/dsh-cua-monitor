import CoreGraphics
import CoreMedia
import Foundation
import ScreenCaptureKit

/// Continuous, occluded-window capture for one CGWindowID.
///
/// Uses `SCScreenshotManager` on a timer instead of an `SCStream`: the streaming
/// path additionally requires the "bypass the window picker" consent on macOS 15+,
/// and without it `SCStream` starts successfully but never delivers a single
/// frame. One-shot captures only need the plain Screen Recording grant, and they
/// read the window's own backing store, so the mirror keeps updating while the
/// target window sits behind the user's foreground work.
final class WindowCapture {
    var onFrame: ((CGImage) -> Void)?
    var onFailure: ((String) -> Void)?
    var onRecovered: (() -> Void)?
    var onSize: ((CGSize) -> Void)?

    enum CaptureError: LocalizedError {
        case windowMissing(CGWindowID)
        case displayMissing(CGDirectDisplayID)
        case captureFailed(String)

        var errorDescription: String? {
            switch self {
            case let .windowMissing(id): return "window \(id) is not capturable"
            case let .displayMissing(id): return "display \(id) is not capturable"
            case let .captureFailed(reason): return reason
            }
        }
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "app.dsh.cua.monitor.poll", qos: .userInitiated)

    private var windowID: CGWindowID = 0
    /// Non-zero selects whole-display capture instead of a single window.
    private var displayID: CGDirectDisplayID = 0
    private var fps: Int = 10
    private var maxPixelWidth: CGFloat = 1600
    private var sourcePixelSize: CGSize = .zero
    private var filter: SCContentFilter?
    private var config: SCStreamConfiguration?
    private var timer: DispatchSourceTimer?
    private var recoveryTimer: DispatchSourceTimer?
    private var running = false
    private var inFlight = false
    private var consecutiveFailures = 0
    private(set) var frameCount: Int = 0

    // MARK: - Control

    func start(windowID: CGWindowID, fps: Int, maxPixelWidth: CGFloat) async throws -> CGSize {
        await stop()
        lock.lock()
        self.windowID = windowID
        self.displayID = 0
        self.fps = max(1, min(60, fps))
        self.maxPixelWidth = maxPixelWidth
        self.consecutiveFailures = 0
        self.frameCount = 0
        lock.unlock()

        let size = try await resolveFilter()
        lock.lock()
        running = true
        lock.unlock()
        startTimer()
        return size
    }

    /// Whole-display mirror: every window, the desktop, the Dock and the menu bar.
    func startDisplay(displayID: CGDirectDisplayID, fps: Int, maxPixelWidth: CGFloat) async throws -> CGSize {
        await stop()
        lock.lock()
        self.windowID = 0
        self.displayID = displayID
        self.fps = max(1, min(60, fps))
        self.maxPixelWidth = maxPixelWidth
        self.consecutiveFailures = 0
        self.frameCount = 0
        lock.unlock()

        let size = try await resolveFilter()
        lock.lock()
        running = true
        lock.unlock()
        startTimer()
        return size
    }

    func update(fps: Int) async {
        lock.lock()
        let wasRunning = running
        self.fps = max(1, min(60, fps))
        lock.unlock()
        if wasRunning { startTimer() }
    }

    func stop() async {
        lock.lock()
        running = false
        inFlight = false
        filter = nil
        config = nil
        let old = timer
        let recovery = recoveryTimer
        timer = nil
        recoveryTimer = nil
        lock.unlock()
        old?.cancel()
        recovery?.cancel()
    }

    // MARK: - Window resolution

    private func resolveFilter() async throws -> CGSize {
        lock.lock()
        let id = windowID
        let screen = displayID
        let budget = maxPixelWidth
        lock.unlock()

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let contentFilter: SCContentFilter
        let sourceWidth: CGFloat
        let sourceHeight: CGFloat
        if screen != 0 {
            guard let display = content.displays.first(where: { $0.displayID == screen }) else {
                throw CaptureError.displayMissing(screen)
            }
            // Excluding our own application (not just the known window ids) also
            // covers panels opened later: a display mirror that captured a mirror
            // would recurse forever.
            let own = content.applications.filter { $0.bundleIdentifier == Bundle.main.bundleIdentifier }
            contentFilter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
            sourceWidth = max(CGFloat(CGDisplayPixelsWide(screen)), 1)
            sourceHeight = max(CGFloat(CGDisplayPixelsHigh(screen)), 1)
        } else {
            guard let window = content.windows.first(where: { $0.windowID == id }) else {
                throw CaptureError.windowMissing(id)
            }
            contentFilter = SCContentFilter(desktopIndependentWindow: window)
            let scale = max(CGFloat(contentFilter.pointPixelScale), 1)
            sourceWidth = max(window.frame.width * scale, 1)
            sourceHeight = max(window.frame.height * scale, 1)
        }
        let shrink = min(1, budget / sourceWidth)
        let width = max(2, (sourceWidth * shrink).rounded())
        let height = max(2, (sourceHeight * shrink).rounded())

        let streamConfig = SCStreamConfiguration()
        streamConfig.width = Int(width)
        streamConfig.height = Int(height)
        streamConfig.showsCursor = false
        streamConfig.scalesToFit = false
        streamConfig.preservesAspectRatio = true
        streamConfig.captureResolution = .best

        lock.lock()
        filter = contentFilter
        config = streamConfig
        lock.unlock()

        lock.lock()
        sourcePixelSize = CGSize(width: sourceWidth, height: sourceHeight)
        lock.unlock()

        let size = CGSize(width: width, height: height)
        DispatchQueue.main.async { [weak self] in self?.onSize?(size) }
        return size
    }

    /// Re-derive the capture resolution when the panel is resized.
    ///
    /// SCScreenshotManager takes the configuration on every call, so the next tick
    /// simply captures at the new size — no filter re-resolution, no visible gap.
    /// Capturing at the panel's own pixel size is what keeps the mirror sharp: a
    /// small budget upscaled into a big panel is exactly what "blurry" looks like.
    func updateBudget(maxPixelWidth newValue: CGFloat) {
        lock.lock()
        maxPixelWidth = max(newValue, 320)
        let budget = maxPixelWidth
        let source = sourcePixelSize
        let streamConfig = config
        lock.unlock()

        guard source.width > 1, source.height > 1, let streamConfig else { return }
        let shrink = min(1, budget / source.width)
        let width = max(2, (source.width * shrink).rounded())
        let height = max(2, (source.height * shrink).rounded())
        guard Int(width) != streamConfig.width || Int(height) != streamConfig.height else { return }
        lock.lock()
        streamConfig.width = Int(width)
        streamConfig.height = Int(height)
        lock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.onSize?(CGSize(width: width, height: height))
        }
    }

    // MARK: - Timer

    private func startTimer() {
        lock.lock()
        timer?.cancel()
        let interval = DispatchTimeInterval.milliseconds(max(1, Int((1000.0 / Double(max(fps, 1))).rounded())))
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(1))
        source.setEventHandler { [weak self] in self?.tick() }
        timer = source
        lock.unlock()
        source.resume()
    }

    private func tick() {
        lock.lock()
        let ready = running && !inFlight && filter != nil && config != nil
        if ready { inFlight = true }
        let contentFilter = filter
        let streamConfig = config
        lock.unlock()
        guard ready, let contentFilter, let streamConfig else { return }

        Task { [weak self] in
            guard let self else { return }
            do {
                let image = try await SCScreenshotManager.captureImage(
                    contentFilter: contentFilter,
                    configuration: streamConfig
                )
                self.lock.lock()
                self.inFlight = false
                self.consecutiveFailures = 0
                self.frameCount += 1
                let alive = self.running
                self.lock.unlock()
                guard alive else { return }
                DispatchQueue.main.async { self.onFrame?(image) }
            } catch {
                self.lock.lock()
                self.inFlight = false
                self.consecutiveFailures += 1
                let failures = self.consecutiveFailures
                self.lock.unlock()
                await self.handleFailure(error.localizedDescription, attempt: failures)
            }
        }
    }

    private func handleFailure(_ reason: String, attempt: Int) async {
        // A window can disappear and come back (app relaunch, space change):
        // re-resolve twice before falling back to the slow retry loop.
        if attempt <= 2, (try? await resolveFilter()) != nil { return }

        // Never give up for good. The display going to sleep, the screen locking or
        // the window moving to another Space all fail every capture for a while, and
        // they are exactly the cases where the panel should come back by itself.
        lock.lock()
        let alreadyPaused = recoveryTimer != nil
        running = true
        filter = nil
        config = nil
        consecutiveFailures = 0
        let old = timer
        timer = nil
        lock.unlock()
        old?.cancel()

        if !alreadyPaused {
            DispatchQueue.main.async { [weak self] in self?.onFailure?(reason) }
        }
        startRecovery()
    }

    /// Every 2 s, try to re-resolve the window; on success resume the normal timer.
    private func startRecovery() {
        lock.lock()
        if recoveryTimer != nil {
            lock.unlock()
            return
        }
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + .milliseconds(2000), repeating: .milliseconds(2000), leeway: .milliseconds(250))
        source.setEventHandler { [weak self] in self?.attemptRecovery() }
        recoveryTimer = source
        lock.unlock()
        source.resume()
    }

    private func attemptRecovery() {
        lock.lock()
        let shouldRun = running
        lock.unlock()
        guard shouldRun else { return }
        Task { [weak self] in
            guard let self else { return }
            guard (try? await self.resolveFilter()) != nil else { return }
            self.lock.lock()
            let stillRunning = self.running
            let recovery = self.recoveryTimer
            self.recoveryTimer = nil
            self.lock.unlock()
            recovery?.cancel()
            guard stillRunning else { return }
            DispatchQueue.main.async { [weak self] in self?.onRecovered?() }
            self.startTimer()
        }
    }
}