import AppKit
import CoreGraphics

/// Screen Recording is the only system permission this helper needs: it reads
/// window pixels through ScreenCaptureKit and never synthesizes input.
enum Permissions {
    static var screenRecordingGranted: Bool {
        CGPreflightScreenCaptureAccess()
    }

    /// Triggers the system prompt the first time; later calls only open the pane.
    @discardableResult
    static func requestScreenRecording() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    static func openScreenRecordingSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
        if let url {
            NSWorkspace.shared.open(url)
        }
    }

    static var framesPath: String {
        supportDirectory.appendingPathComponent("window-frames.json").path
    }

    static var supportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let dir = base.appendingPathComponent("DSH CUA Monitor", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var socketPath: String {
        supportDirectory.appendingPathComponent("control.sock").path
    }

    /// `~/Library/Preferences` style scratch file used to keep the last preset.
    static var settingsPath: String {
        supportDirectory.appendingPathComponent("settings.json").path
    }
}

/// Remembers where the user put each panel and how big they made it.
enum PanelFrames {
    private static let lock = NSLock()

    private static func read() -> [String: [Double]] {
        lock.lock()
        defer { lock.unlock() }
        guard let data = FileManager.default.contents(atPath: Permissions.framesPath),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: [Double]] else {
            return [:]
        }
        return object
    }

    private static func write(_ object: [String: [Double]]) {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        try? data.write(to: URL(fileURLWithPath: Permissions.framesPath))
    }

    static func load(mid: String) -> CGRect? {
        guard let values = read()[mid], values.count == 4 else { return nil }
        let rect = CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
        guard rect.width >= 320, rect.height >= 220 else { return nil }
        // Drop frames that no longer intersect any screen (monitor unplugged).
        let visible = NSScreen.screens.contains { $0.visibleFrame.intersects(rect) }
        return visible ? rect : nil
    }

    static func save(mid: String, frame: CGRect) {
        var object = read()
        object[mid] = [frame.origin.x, frame.origin.y, frame.size.width, frame.size.height]
        write(object)
    }

    static func forget(mid: String) {
        var object = read()
        object.removeValue(forKey: mid)
        write(object)
    }
}
