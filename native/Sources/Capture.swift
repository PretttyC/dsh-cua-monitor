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
    var onSize: ((CGSize) -> Void)?

    enum CaptureError: LocalizedError {
        case windowMissing(CGWindowID)
        case captureFailed(String)

        var errorDescription: String? {
            switch self {
            case let .windowMissing(id): return "window \(id) is not capturable"
            case let .captureFailed(reason): return reason
            }
        }
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "app.dsh.cua.monitor.poll", qos: .userInitiated)

    private var windowID: CGWindowID = 0
    private var fps: Int = 10
    private var maxPixelWidth: CGFloat = 1600
    private var filter: SCContentFilter?
    private var config: SCStreamConfiguration?
    private var timer: DispatchSourceTimer?
    private var running = false
    private var inFlight = false
    private var consecutiveFailures = 0
    private(set) var frameCount: Int = 0

    // MARK: - Control

    func start(windowID: CGWindowID, fps: Int, maxPixelWidth: CGFloat) async throws -> CGSize {
        await stop()
        lock.lock()
        self.windowID = windowID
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
        timer = nil
        lock.unlock()
        old?.cancel()
    }

    // MARK: - Window resolution

    private func resolveFilter() async throws -> CGSize {
        lock.lock()
        let id = windowID
        let budget = maxPixelWidth
        lock.unlock()

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let window = content.windows.first(where: { $0.windowID == id }) else {
            throw CaptureError.windowMissing(id)
        }
        let contentFilter = SCContentFilter(desktopIndependentWindow: window)
        let scale = max(CGFloat(contentFilter.pointPixelScale), 1)
        let sourceWidth = max(window.frame.width * scale, 1)
        let sourceHeight = max(window.frame.height * scale, 1)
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

        let size = CGSize(width: width, height: height)
        DispatchQueue.main.async { [weak self] in self?.onSize?(size) }
        return size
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
        // re-resolve twice before giving up on the panel.
        if attempt <= 2, (try? await resolveFilter()) != nil { return }
        lock.lock()
        running = false
        let old = timer
        timer = nil
        lock.unlock()
        old?.cancel()
        DispatchQueue.main.async { [weak self] in self?.onFailure?(reason) }
    }
}