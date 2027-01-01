import AppKit
import RouterAudio
import RouterCore
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let model: RouterModel
    private let settings = AppSettings()
    private let notifier = Notifier()
    private var statusItem: NSStatusItem?
    private var icon: MenuBarIcon?
    private let popover = NSPopover()
    private var popup: PopupController?
    private var hotKey: HotKey?
    private var settingsWindow: NSWindow?
    private var termination: DispatchSourceSignal?

    init(isDemo: Bool) {
        let system: AudioSystem = isDemo ? DemoSystem() : CoreAudioSystem()
        let store: ChoicesStore = isDemo ? DemoStore() : DefaultsStore()
        model = RouterModel(system: system, store: store, openMicrophoneSettings: {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
        })
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.target = self
        item.button?.action = #selector(togglePopover)
        statusItem = item
        if let button = item.button {
            icon = MenuBarIcon(button: button, level: model.microphoneLevel) { [weak item] in item?.length = $0 }
        }
        notifier.start()
        model.onMaxed = { [weak self] in self?.notifier.microphoneIsMaxed($0.name) }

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

    func popoverWillShow(_ notification: Notification) { model.show(.menu, true) }
    func popoverDidClose(_ notification: Notification) { model.show(.menu, false) }

    private func showSettings() {
        popover.performClose(nil)
        if settingsWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(settings: settings, model: model, notifier: notifier)))
            window.title = "Audio Router Settings"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
        }
        if model.choices.notifiesWhenMaxed { notifier.check() }
        NSApp.activate()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }
}
