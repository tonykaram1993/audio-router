import Foundation
@testable import RouterCore

/// A Mac made of plain values. It does what macOS does with each command.
@MainActor
final class FakeSystem: AudioSystem {
    var onChange: ((Snapshot) -> Void)?
    var onPeak: ((Float) -> Void)?
    var mac: Snapshot
    var commands: [Command] = []
    var routes: Set<Route> = []
    var allowsMicrophone = true
    var finished = false
    var isWatched = false
    var measured: String?

    init(_ mac: Snapshot) { self.mac = mac }

    func start() { publish() }
    func publish() { onChange?(mac) }
    func finish() { finished = true }
    func watch(_ isVisible: Bool, measuring microphone: String?) { (isWatched, measured) = (isVisible, microphone) }

    func send(_ command: Command, revision: Int) {
        commands.append(command)
        mac.revision = revision
        switch command {
        case .setDefault(let direction, let id): mac[direction] = id
        case .setVolume(let direction, let id, let value): change(id, direction) { $0.volume = value }
        case .setMuted(let direction, let id, let value): change(id, direction) { $0.muted = value }
        case .setGain(let id, let value): change(id, .input) { $0.gain = value }
        case .setOwnMute(let id, let value): change(id, .input) { $0.ownMute = value }
        case .setRoutes(let new): routes = new
        case .askForMicrophone: mac.microphoneAccess = allowsMicrophone ? .granted : .denied
        }
    }

    private func change(_ id: String, _ direction: Direction, _ edit: (inout Device.Side) -> Void) {
        if id == RouterDevices.output { return edit(&mac.routerOutput) }
        let index = mac.devices.firstIndex { $0.id == id }!
        edit(&mac.devices[index][direction]!)
    }

    /// Commands that change something on the Mac, as opposed to the app's own routes.
    var macCommands: [Command] {
        commands.filter { if case .setRoutes = $0 { false } else { true } }
    }
}

@MainActor
final class FakeStore: ChoicesStore {
    var choices = Choices()
}

extension Device {
    static let none = Side(hasVolume: false, hasMute: false)
    static let speakers = Device(id: "speakers", name: "Desk Speakers", kind: .builtIn, output: Side(volume: 0.5))
    static let monitor = Device(id: "monitor", name: "Big Display", kind: .display, output: none)
    static let jack = Device(id: "jack", name: "Interface", kind: .usb, output: Side(volume: 0.6))
    static let buds = Device(id: "buds", name: "Earbuds", kind: .bluetooth, output: Side(volume: 0.4))
    static let budsMic = Device(id: "budsMic", name: "Earbuds", kind: .bluetooth, input: Side())
    static let tv = Device(id: "tv", name: "Living Room", kind: .airPlay, output: Side())
    static let mic = Device(id: "mic", name: "Studio Mic", kind: .usb, input: Side(volume: 0.7))
    static let phone = Device(id: "phone", name: "Phone Mic", kind: .phone, input: none)
}

/// The app's logic on a made up Mac.
@MainActor
struct Desk {
    let system: FakeSystem
    let store: FakeStore
    let model: RouterModel
    let clock = Clock()

    final class Clock { var time: TimeInterval = 100 }

    init(devices: [Device] = [.speakers, .monitor, .jack, .buds, .tv, .mic, .phone, .budsMic], output: String = "speakers", input: String = "mic", driver: Bool = true, access: MicrophoneAccess = .granted, choices: Choices = Choices()) {
        system = FakeSystem(Snapshot(devices: devices, defaultOutput: output, defaultInput: input, driverInstalled: driver, microphoneAccess: access))
        store = FakeStore()
        store.choices = choices
        model = RouterModel(system: system, store: store, now: { [clock] in clock.time })
        model.start()
    }

    /// Something happens on the Mac.
    func mac(_ change: (inout Snapshot) -> Void) {
        change(&system.mac)
        system.publish()
    }

    var outputs: [String] { model.active(.output).map(\.id) }
    var inputs: [String] { model.active(.input).map(\.id) }
    func route(_ source: String, _ destination: String) -> Route? {
        system.routes.first { $0.source == source && $0.destination == destination }
    }
}
