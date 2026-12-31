import AppKit
import RouterCore
import SwiftUI

/// Made up devices, to try the interface without touching the Mac's audio.
@MainActor
final class DemoSystem: AudioSystem {
    var onChange: ((Snapshot) -> Void)?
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
                Device(id: "mic", name: "Studio Microphone", kind: .usb, input: .init(volume: 0.65)),
                Device(id: "webcam", name: "Webcam", kind: .usb, input: .init(volume: 0.8, muted: true)),
                Device(id: "phone", name: "Phone Microphone", kind: .phone, input: none),
            ],
            defaultOutput: "speakers", defaultInput: "mic", driverInstalled: driver, microphoneAccess: .granted)
    }

    func start() { onChange?(mac) }
    func finish() {}

    func send(_ command: Command, revision: Int) {
        mac.revision = revision
        switch command {
        case .setDefault(let direction, let id): mac[direction] = id
        case .setVolume(let direction, let id, let volume): change(id, direction) { $0.volume = volume }
        case .setMuted(let direction, let id, let muted): change(id, direction) { $0.muted = muted }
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
            save(MenuView(model: simple, openSettings: {}), "menu-\(suffix)", appearance, folder)

            let busy = model()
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
            popup.handle(.down)
            save(PopupView(popup: popup), "popup-\(suffix)", appearance, folder)
            popup.handle(.hearMic)
            save(PopupView(popup: popup), "popup-question-\(suffix)", appearance, folder)
            popup.handle(.close)
            popup.show(.input)
            save(PopupView(popup: popup), "popup-mics-\(suffix)", appearance, folder)

            save(SettingsView(settings: AppSettings(), model: model(driver: false)), "settings-\(suffix)", appearance, folder)
        }
    }

    private static func model(driver: Bool = true) -> RouterModel {
        let model = RouterModel(system: DemoSystem(driver: driver), store: DemoStore())
        model.start()
        return model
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
