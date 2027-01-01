import AppKit
import RouterCore
import SwiftUI

/// Made up devices, to try the interface without touching the Mac's audio.
@MainActor
final class DemoSystem: AudioSystem {
    var onChange: ((Snapshot) -> Void)?
    var onPeak: ((Float) -> Void)?
    /// What the made up microphone hears.
    var peak: Float = 0.2
    private var mac: Snapshot

    init(driver: Bool = true) {
        let none = Device.Side(hasVolume: false, hasMute: false)
        mac = Snapshot(
            devices: [
                Device(id: "speakers", name: "Desk Speakers", kind: .builtIn, output: .init(volume: 0.55)),
                Device(id: "display", name: "27-inch Display", kind: .display, output: none),
                Device(id: "interface", name: "USB Headphone Amp", kind: .usb, isHeadphones: true, output: .init(volume: 0.7)),
                Device(id: "earbuds", name: "Earbuds", kind: .bluetooth, output: .init(volume: 0.4)),
                Device(id: "tv", name: "Living Room", kind: .airPlay, output: .init(volume: 0.3)),
                Device(id: "mic", name: "Studio Microphone", kind: .usb, input: .init(volume: 0.65, gain: 0.4, ownMute: false)),
                Device(id: "webcam", name: "Webcam", kind: .usb, input: .init(volume: 0.8, muted: true)),
                Device(id: "phone", name: "Phone Microphone", kind: .phone, input: none),
            ],
            defaultOutput: "speakers", defaultInput: "mic", driverInstalled: driver, microphoneAccess: .granted)
    }

    func start() { onChange?(mac) }
    func finish() {}
    func watch(_ isVisible: Bool, measuring microphone: String?) {
        if microphone != nil { onPeak?(peak) }
    }

    func send(_ command: Command, revision: Int) {
        mac.revision = revision
        switch command {
        case .setDefault(let direction, let id): mac[direction] = id
        case .setVolume(let direction, let id, let volume): change(id, direction) { $0.volume = volume }
        case .setMuted(let direction, let id, let muted): change(id, direction) { $0.muted = muted }
        case .setGain(let id, let gain): change(id, .input) { $0.gain = gain }
        case .setOwnMute(let id, let muted): change(id, .input) { $0.ownMute = muted }
        case .setRoutes, .askForMicrophone: break
        }
        DispatchQueue.main.async { self.onChange?(self.mac) }
    }

    private func change(_ id: String, _ direction: Direction, _ edit: (inout Device.Side) -> Void) {
        if id == RouterDevices.output { return edit(&mac.routerOutput) }
        guard let index = mac.devices.firstIndex(where: { $0.id == id }), var side = mac.devices[index][direction] else { return }
        edit(&side)
        mac.devices[index][direction] = side
    }
}

@MainActor
final class DemoStore: ChoicesStore {
    var choices = Choices()
}

/// Draws the interface with made up devices into image files, without showing a window.
@MainActor
enum Snapshots {
    static func render(to folder: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let suffix = appearance == .aqua ? "light" : "dark"

            let simple = model()
            simple.show(.menu, true)
            save(MenuView(model: simple, openSettings: {}), "menu-\(suffix)", appearance, folder)

            let busy = model(peak: 1)
            busy.show(.menu, true)
            busy.combine(busy.device("display")!)
            busy.setVolume(0.45, busy.device("display")!, .output)
            busy.setMonitorOutput(busy.device("interface"))
            busy.toggleHearMic()
            busy.toggleShareSound()
            save(MenuView(model: busy, openSettings: {}), "menu-notice-\(suffix)", appearance, folder)
            busy.dismissNotice()
            save(MenuView(model: busy, openSettings: {}), "menu-busy-\(suffix)", appearance, folder)

            let popup = PopupModel(model: model())
            popup.open()
            popup.model.show(.popup, true)
            popup.handle(.down)
            save(PopupView(popup: popup), "popup-\(suffix)", appearance, folder)
            popup.handle(.combine)
            popup.handle(.hearMic)
            save(PopupView(popup: popup), "popup-question-\(suffix)", appearance, folder)
            popup.handle(.close)
            for text in ["earbuds 40", "mute", "xyz"] {
                popup.query = text
                save(PopupView(popup: popup), "popup-typed-\(text.prefix { $0 != " " })-\(suffix)", appearance, folder)
            }

            for (name, peak) in [("quiet", nil), ("talking", 0.2), ("loud", 0.6), ("maxed", 1)] as [(String, Float?)] {
                saveIcon("icon-\(name)-\(suffix)", peak, appearance, folder)
            }

            save(SettingsView(settings: AppSettings(), model: model(driver: false), notifier: Notifier()), "settings-\(suffix)", appearance, folder)
            save(SettingsView(settings: AppSettings(), model: model(), notifier: Notifier()), "settings-driver-\(suffix)", appearance, folder)
        }
    }

    private static func model(driver: Bool = true, peak: Float = 0.2) -> RouterModel {
        let system = DemoSystem(driver: driver)
        system.peak = peak
        let model = RouterModel(system: system, store: DemoStore())
        model.start()
        return model
    }

    private static func saveIcon(_ name: String, _ peak: Float?, _ appearance: NSAppearance.Name, _ folder: URL) {
        let model = model(peak: peak ?? 0)
        let button = NSButton(frame: NSRect(x: 0, y: 0, width: 24, height: 24))
        button.isBordered = false
        let icon = MenuBarIcon(button: button, level: model.microphoneLevel) { button.setFrameSize(NSSize(width: $0, height: 24)) }
        if peak != nil { model.toggleHearMic(); model.confirmNotice() }
        withExtendedLifetime(icon) { save(Holder(view: button).frame(width: button.frame.width, height: 24).padding(6), name, appearance, folder) }
    }

    private struct Holder: NSViewRepresentable {
        let view: NSView
        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ view: NSView, context: Context) {}
    }

    private static func save(_ view: some View, _ name: String, _ appearance: NSAppearance.Name, _ folder: URL) {
        let hosting = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)).clipShape(RoundedRectangle(cornerRadius: 14)))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: hosting.fittingSize), styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: appearance)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.contentView = hosting
        // Lets SwiftUI finish its layout.
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        window.setContentSize(hosting.fittingSize)
        hosting.layoutSubtreeIfNeeded()
        guard let image = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return }
        hosting.cacheDisplay(in: hosting.bounds, to: image)
        // The image would otherwise hold the color profile of the display, with its name.
        guard let neutral = image.converting(to: .sRGB, renderingIntent: .default) else { return }
        try? neutral.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("\(name).png"))
    }
}
