import AppKit

// DSH CUA Monitor: an agent-style helper app that mirrors windows operated by the
// DSH computer-use provider into floating panels. It never posts input events and
// never steals focus from the frontmost application.
let delegate = AppDelegate()
let app = NSApplication.shared
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()