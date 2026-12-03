import AppKit

@main
struct MacScreenOffApp {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = ApplicationController()
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
