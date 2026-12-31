import AppKit
import RouterAudio
import RouterCore
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let model: RouterModel
    private let settings = AppSettings()
    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private var popup: PopupController?
    private var hotKey: HotKey?
    private var settingsWindow: NSWindow?
    private var termination: DispatchSourceSignal?

    init(isDemo: Bool) {
        let system: AudioSystem = isDemo ? DemoSystem() : CoreAudioSystem()
        let store: ChoicesStore = isDemo ? DemoStore() : DefaultsStore()
        model = RouterModel(system: system, store: store) {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
        }
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "hifispeaker.and.homepod.fill", accessibilityDescription: "Audio Router")
        item.button?.target = self
        item.button?.action = #selector(togglePopover)
        statusItem = item

        popover.behavior = .transient
        popover.delegate = self
        popover.contentViewController = NSHostingController(rootView: MenuView(model: model, openSettings: { [weak self] in self?.showSettings() }))

        popup = PopupController(model: model)
        hotKey = HotKey { [weak self] in self?.popup?.toggle() }
        settings.onShortcutChange = { [weak self] in self?.registerShortcut() }
        registerShortcut()

        // `kill` and logging out should also leave macOS on real devices.
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { NSApp.terminate(nil) }
        source.resume()
        termination = source

        model.start()
    }

    func applicationWillTerminate(_ notification: Notification) { model.quit() }

    private func registerShortcut() {
        settings.shortcutWorks = hotKey?.register(settings.shortcut) ?? false
    }

    @objc private func togglePopover() {
        guard let button = statusItem?.button else { return }
        if popover.isShown { return popover.performClose(nil) }
        NSApp.activate()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    private func showSettings() {
        popover.performClose(nil)
        if settingsWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(settings: settings, model: model)))
            window.title = "Audio Router Settings"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
        }
        NSApp.activate()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }
}
