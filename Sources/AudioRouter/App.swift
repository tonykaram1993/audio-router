import AppKit
import RouterAudio
import RouterCore

@main
@MainActor
enum App {
    static func main() {
        let arguments = CommandLine.arguments
        if arguments.contains("--list-devices") {
            // Only reads. Nothing starts and nothing changes.
            dump(CoreAudioSystem.currentSnapshot())
            return
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        if let index = arguments.firstIndex(of: "--render-snapshots"), arguments.count > index + 1 {
            Snapshots.render(to: URL(fileURLWithPath: arguments[index + 1]))
            return
        }
        // With --demo the app runs on made up devices and leaves the Mac's audio alone.
        let delegate = AppDelegate(isDemo: arguments.contains("--demo"))
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
