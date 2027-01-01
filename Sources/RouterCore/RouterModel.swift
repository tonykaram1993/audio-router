import Combine
import Foundation

/// Something the app tells the user, with an optional button.
public struct Notice: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case hearMicThroughSpeakers
        case useBluetoothMic(String)
        case openMicrophoneSettings
    }

    public var text: String
    public var action: Action?

    public init(_ text: String, action: Action? = nil) {
        self.text = text
        self.action = action
    }

    public var actionTitle: String? {
        switch action {
        case .hearMicThroughSpeakers: "Turn on anyway"
        case .useBluetoothMic: "Use it anyway"
        case .openMicrophoneSettings: "Open Settings"
        case nil: nil
        }
    }
}

/// All decisions of the app: which devices are in use, which one macOS should use by default
/// and which routes have to run.
///
/// The Mac's settings change only after something the user did, after a chosen device came or
/// went, to keep the microphone when macOS changes it along with the output, or to undo and
/// redo the app's own changes when it quits and starts.
@MainActor
public final class RouterModel: ObservableObject {
    @Published public private(set) var snapshot = Snapshot()
    @Published public private(set) var choices: Choices
    @Published public private(set) var hearsMic = false
    /// The Mac's sound also goes into Router Mic.
    @Published public private(set) var sharesSound = false
    @Published public private(set) var notice: Notice?

    public let microphoneLevel = MicrophoneLevel()

    public static let longestDelay = 0.5
    static let driverMissing = "The Router driver isn't installed, so "

    private let system: AudioSystem
    private let store: ChoicesStore
    private let openMicrophoneSettings: () -> Void
    private let now: () -> TimeInterval
    private var started = false
    private var revision = 0
    private var routes: Set<Route> = []
    /// What the outputs themselves report, by UID.
    private var hardware: [String: Device.Side] = [:]
    /// The speaker for which the user accepted the risk of a howl.
    private var acceptedSpeaker: String?
    private var asked = false
    private var visible: Set<Surface> = []
    private var watched: (isVisible: Bool, microphone: String?) = (false, nil)

    public init(system: AudioSystem, store: ChoicesStore, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }, openMicrophoneSettings: @escaping () -> Void = {}) {
        self.system = system
        self.store = store
        self.now = now
        self.openMicrophoneSettings = openMicrophoneSettings
        choices = store.choices
        system.onChange = { [weak self] in self?.receive($0) }
        system.onPeak = { [weak self] in self?.receive(peak: $0) }
    }

    public func start() { system.start() }

    // MARK: Reading

    public func devices(_ direction: Direction) -> [Device] {
        snapshot.devices.filter { $0[direction] != nil }
    }

    public func device(_ id: String) -> Device? {
        snapshot.devices.first { $0.id == id }
    }

    /// The devices in use: the chosen ones that are there, or else a stand in.
    public func active(_ direction: Direction) -> [Device] {
        let present = devices(direction)
        let chosen = choices[direction].compactMap { id in present.first { $0.id == id } }
        if !chosen.isEmpty {
            // Without the Router only one of them can play.
            let canCombine = snapshot.driverInstalled && snapshot.microphoneAccess != .denied
            return canCombine ? chosen : [chosen[0]]
        }
        let standIn = present.first { $0.id == snapshot[direction] } ?? present.first { $0.kind == .builtIn } ?? present.first
        return standIn.map { [$0] } ?? []
    }

    public func isActive(_ device: Device, _ direction: Direction) -> Bool {
        active(direction).contains { $0.id == device.id }
    }

    public var isCombined: Bool { active(.output).count > 1 }

    /// Whether the volume of the device can be changed at all.
    public func canChangeVolume(_ device: Device, _ direction: Direction) -> Bool {
        device[direction]?.hasVolume == true || snapshot.driverInstalled
    }

    public func canMute(_ device: Device, _ direction: Direction) -> Bool {
        guard let side = device[direction] else { return false }
        if side.ownMute != nil { return true }
        return side.hasVolume ? side.hasMute : snapshot.driverInstalled
    }

    public func volume(_ device: Device, _ direction: Direction) -> Float {
        guard let side = device[direction] else { return 0 }
        if side.hasVolume { return side.volume }
        // Without the Router the device plays at its full level, whatever was chosen before.
        return snapshot.routerUsable ? choices.volumes[Choices.key(direction, device.id)] ?? 1 : 1
    }

    public func isMuted(_ device: Device, _ direction: Direction) -> Bool {
        guard let side = device[direction] else { return false }
        if side.ownMute == true { return true }
        return side.hasVolume ? side.muted : snapshot.routerUsable && choices.muted.contains(Choices.key(direction, device.id))
    }

    public func delay(_ device: Device) -> Double { choices.delays[device.id] ?? 0 }

    /// Where the microphone is heard.
    public var monitorDevice: Device? {
        if let id = choices.monitorOutput, let device = device(id), device.output != nil { return device }
        let outputs = active(.output)
        return outputs.first { !$0.isSpeaker } ?? outputs.first
    }

    // MARK: Choosing devices

    /// Uses only this device.
    public func use(_ device: Device, _ direction: Direction) {
        if direction == .input, device.kind == .bluetooth, !isActive(device, .input) {
            notice = Notice("While an app uses the microphone of \(device.name), macOS plays everything there in call quality.", action: .useBluetoothMic(device.id))
            return
        }
        choose([device.id], direction)
    }

    /// Adds an output to the ones in use, or takes it away.
    public func combine(_ device: Device) {
        notice = nil
        var outputs = active(.output)
        if outputs.contains(where: { $0.id == device.id }) {
            guard outputs.count > 1 else { return }
            outputs.removeAll { $0.id == device.id }
        } else {
            if let alone = ([device] + outputs).first(where: { $0.playsAlone }) {
                notice = Notice("\(alone.name) always plays alone, because \(alone.kind == .airPlay ? "AirPlay" : "Bluetooth") lags behind.")
                return
            }
            guard snapshot.driverInstalled else {
                notice = Notice(Self.driverMissing + "outputs can't be combined yet.")
                return
            }
            guard allowedToListen() else { return }
            outputs.append(device)
        }
        choose(outputs.map(\.id), .output)
    }

    private func choose(_ ids: [String], _ direction: Direction) {
        notice = nil
        if direction == .input { microphoneBefore = nil }
        choices[direction] = ids
        apply(direction)
        refresh()
    }

    // MARK: Volume

    public func setVolume(_ value: Float, _ device: Device, _ direction: Direction) {
        let volume = min(max(value, 0), 1)
        guard device[direction] != nil, canChangeVolume(device, direction) else { return }
        if device[direction]?.hasVolume == true {
            send(.setVolume(direction, device.id, volume))
            change(device.id, direction) { $0.volume = volume }
            if volume > 0, isMuted(device, direction) { setMuted(false, device, direction) }
            return
        }
        guard allowedToListen() else { return }
        choices.volumes[Choices.key(direction, device.id)] = volume
        if volume > 0 { choices.muted.remove(Choices.key(direction, device.id)) }
        softwareLevelChanged(device, direction)
    }

    public func setMuted(_ muted: Bool, _ device: Device, _ direction: Direction) {
        guard canMute(device, direction) else {
            notice = Notice("\(device.name) has no mute of its own.")
            return
        }
        if device[direction]?.ownMute != nil {
            send(.setOwnMute(device.id, muted))
            change(device.id, direction) { $0.ownMute = muted }
            // The mute in macOS stays off, because with both on, pressing the button would not
            // unmute. When something else turned it on, unmuting here turns it off too.
            guard !muted, let now = self.device(device.id), isMuted(now, direction) else { return }
        }
        if device[direction]?.hasVolume == true {
            send(.setMuted(direction, device.id, muted))
            change(device.id, direction) { $0.muted = muted }
            return
        }
        guard allowedToListen() else { return }
        let key = Choices.key(direction, device.id)
        if muted { choices.muted.insert(key) } else { choices.muted.remove(key) }
        softwareLevelChanged(device, direction)
    }

    /// The gain on the microphone itself, when it has a knob that the app can read.
    public func gain(_ device: Device) -> Float? { device.input?.gain }

    public func setGain(_ value: Float, _ device: Device) {
        guard device.input?.gain != nil else { return }
        let gain = min(max(value, 0), 1)
        send(.setGain(device.id, gain))
        change(device.id, .input) { $0.gain = gain }
    }

    /// The outputs with a volume control, which may or may not work.
    public var outputsWithVolume: [Device] {
        devices(.output).filter { hardware[$0.id]?.hasVolume == true && !$0.playsAlone }
    }

    /// Some outputs accept a volume and then ignore it. Nothing tells them apart, so the user
    /// does, and the app changes their volume as if they had no control at all.
    public func setIgnoresVolume(_ ignores: Bool, _ device: Device) {
        guard snapshot.driverInstalled, var side = hardware[device.id], side.hasVolume,
              ignores != choices.ignoresVolume.contains(device.id) else { return }
        notice = nil
        let key = Choices.key(.output, device.id)
        let current = self.device(device.id) ?? device
        let volume = volume(current, .output), muted = isMuted(current, .output)
        if ignores {
            guard allowedToListen() else { return }
            choices.ignoresVolume.insert(device.id)
            choices.volumes[key] = volume
            if muted {
                choices.muted.insert(key)
                send(.setMuted(.output, device.id, false))
            }
            change(device.id, .output) { $0 = Self.withoutControls }
        } else {
            choices.ignoresVolume.remove(device.id)
            choices.volumes[key] = nil
            choices.muted.remove(key)
            send(.setVolume(.output, device.id, volume))
            if side.hasMute { send(.setMuted(.output, device.id, muted)) }
            side.volume = volume
            side.muted = side.hasMute && muted
            change(device.id, .output) { $0 = side }
        }
        softwareLevelChanged(device, .output)
    }

    private static let withoutControls = Device.Side(hasVolume: false, hasMute: false)

    private func softwareLevelChanged(_ device: Device, _ direction: Direction) {
        if isActive(device, direction) { apply(direction) }
        refresh()
    }

    /// The level of everything that plays through Router Output, on top of the levels of the
    /// outputs. The volume keys move it. Nil while there is no such level.
    public var mainVolume: Float? {
        snapshot.defaultOutput == RouterDevices.output && outputOnRouterVolume == nil ? snapshot.routerOutput.volume : nil
    }

    public var isMainMuted: Bool { mainVolume != nil && snapshot.routerOutput.muted }

    public func setMainVolume(_ value: Float) {
        setRouterOutput(volume: min(max(value, 0), 1), muted: false)
        refresh()
    }

    public func setMainMuted(_ muted: Bool) {
        setRouterOutput(volume: snapshot.routerOutput.volume, muted: muted)
        refresh()
    }

    public func setDelay(_ seconds: Double, _ device: Device) {
        choices.delays[device.id] = min(max(seconds, 0), Self.longestDelay)
        refresh()
    }

    // MARK: The level of the microphone

    public enum Surface: Sendable { case menu, popup }

    /// The microphone is measured while an app uses it, and while someone looks. Not all the
    /// time, because macOS would then always show that the microphone is on.
    public func show(_ surface: Surface, _ isVisible: Bool) {
        if isVisible { visible.insert(surface) } else { visible.remove(surface) }
        watch()
    }

    /// Measuring would switch a headset to call quality, and wake up a phone.
    private static func isFreeToMeasure(_ mic: Device) -> Bool { mic.kind != .bluetooth && mic.kind != .phone }

    /// Whether only the permission is missing to show a level.
    public var levelNeedsPermission: Bool {
        snapshot.microphoneAccess != .granted && active(.input).first.map(Self.isFreeToMeasure) == true
    }

    /// Called when the user wants a notification that the microphone is at its limit.
    public var onMaxed: ((Device) -> Void)?
    private var notified = -TimeInterval.infinity
    static let notifiesEvery: TimeInterval = 30

    public func setNotifiesWhenMaxed(_ notifies: Bool) {
        choices.notifiesWhenMaxed = notifies
        refresh()
    }

    private func receive(peak: Float) {
        guard let id = watched.microphone else { return }
        let time = now()
        microphoneLevel.add(peak: peak, at: time)
        if choices.notifiesWhenMaxed, peak >= MicrophoneLevel.maxed, time - notified >= Self.notifiesEvery, let mic = device(id) {
            notified = time
            onMaxed?(mic)
        }
    }

    public func askToMeasure() {
        notice = nil
        _ = allowedToListen()
    }

    private func watch() {
        var microphone: String?, isInUse = false
        if snapshot.microphoneAccess == .granted, let mic = active(.input).first {
            isInUse = hearsMic || !snapshot.inputsInUse.isDisjoint(with: [mic.id, RouterDevices.mic])
            let isOpen = isInUse || routes.contains { $0.source == mic.id }
            if isInUse || !visible.isEmpty && (isOpen || Self.isFreeToMeasure(mic)) { microphone = mic.id }
        }
        microphoneLevel.use(isInUse)
        guard watched != (!visible.isEmpty, microphone) else { return }
        if watched.microphone != microphone { microphoneLevel.clear() }
        watched = (!visible.isEmpty, microphone)
        system.watch(watched.isVisible, measuring: microphone)
    }

    // MARK: Hearing the microphone

    public func toggleHearMic() {
        notice = nil
        if hearsMic {
            stopHearingMic()
            return
        }
        guard let output = monitorDevice, !active(.input).isEmpty else {
            notice = Notice("There is no microphone or no output to hear it on.")
            return
        }
        if output.isSpeaker, acceptedSpeaker != output.id {
            notice = Notice("The microphone would pick itself up from \(output.name) and could howl. Headphones are safer.", action: .hearMicThroughSpeakers)
            return
        }
        guard allowedToListen() else { return }
        hearsMic = true
        refresh()
    }

    private func stopHearingMic() {
        hearsMic = false
        acceptedSpeaker = nil
        refresh()
    }

    public func setMonitorOutput(_ device: Device?) {
        choices.monitorOutput = device?.id
        refresh()
    }

    public func setMonitorVolume(_ value: Float) {
        choices.monitorVolume = min(max(value, 0), 1)
        refresh()
    }

    // MARK: Sharing the Mac's sound

    /// Lets everyone who listens to Router Mic hear what the Mac plays.
    public func toggleShareSound() {
        notice = nil
        if sharesSound {
            sharesSound = false
        } else {
            guard snapshot.driverInstalled else {
                notice = Notice(Self.driverMissing + "the Mac's sound can't be shared yet.")
                return
            }
            guard allowedToListen() else { return }
            sharesSound = true
            notice = Notice("Sharing. Pick Router Mic as the microphone in your call, and a real device as its speaker, or the others hear themselves.")
        }
        Direction.allCases.forEach(apply)
        refresh()
    }

    public func setShareVolume(_ value: Float) {
        choices.shareVolume = min(max(value, 0), 1)
        refresh()
    }

    // MARK: Notices

    public func dismissNotice() { notice = nil }

    public func confirmNotice() {
        guard let action = notice?.action else { return }
        notice = nil
        switch action {
        case .hearMicThroughSpeakers:
            acceptedSpeaker = monitorDevice?.id
            toggleHearMic()
        case .useBluetoothMic(let id):
            if device(id) != nil { choose([id], .input) }
        case .openMicrophoneSettings:
            openMicrophoneSettings()
        }
    }

    /// Asks for the microphone permission when it is still missing.
    private func allowedToListen() -> Bool {
        switch snapshot.microphoneAccess {
        case .granted:
            return true
        case .notAsked:
            if !asked { send(.askForMicrophone) }
            asked = true
            return true
        case .denied:
            hearsMic = false
            sharesSound = false
            notice = Notice("Audio Router needs the Microphone permission, also to pass on the sound of other apps.", action: .openMicrophoneSettings)
            return false
        }
    }

    // MARK: The Mac's settings

    /// What macOS should use by default. A real device whenever that is enough.
    func wantedDefault(_ direction: Direction) -> String? {
        let router = direction == .output ? RouterDevices.output : RouterDevices.mic
        if sharesSound, snapshot.routerUsable { return router }
        let active = active(direction)
        guard let first = active.first else { return nil }
        let needsRouter = active.count > 1 || first[direction]?.hasVolume == false
        guard needsRouter, snapshot.routerUsable else { return first.id }
        return router
    }

    private func apply(_ direction: Direction) {
        guard let wanted = wantedDefault(direction) else { return }
        if wanted == RouterDevices.output { setRouterLevel() }
        if snapshot[direction] != wanted {
            send(.setDefault(direction, wanted))
            snapshot[direction] = wanted
            if direction == .output { outputChanged = now() }
        }
    }

    /// The one output without a volume control that plays through the Router. Its level is the
    /// volume of Router Output itself, so that the volume keys work.
    private var outputOnRouterVolume: Device? {
        let active = active(.output)
        guard active.count == 1, let only = active.first, only.output?.hasVolume == false,
              snapshot.defaultOutput == RouterDevices.output || wantedDefault(.output) == RouterDevices.output else { return nil }
        return only
    }

    private func setRouterLevel() {
        if let only = outputOnRouterVolume {
            setRouterOutput(volume: volume(only, .output), muted: isMuted(only, .output))
        } else if snapshot.defaultOutput != RouterDevices.output || wasOnRouterVolume {
            setRouterOutput(volume: 1, muted: false)
        }
        wasOnRouterVolume = outputOnRouterVolume != nil
    }
    private var wasOnRouterVolume = false

    private func setRouterOutput(volume: Float, muted: Bool) {
        if snapshot.routerOutput.volume != volume {
            send(.setVolume(.output, RouterDevices.output, volume))
            snapshot.routerOutput.volume = volume
        }
        if snapshot.routerOutput.muted != muted {
            send(.setMuted(.output, RouterDevices.output, muted))
            snapshot.routerOutput.muted = muted
        }
    }

    // MARK: Following the Mac

    /// When an output was chosen or a device came or went. macOS often changes the microphone
    /// along with that, for example to the one of a headset.
    private var outputChanged = -TimeInterval.infinity
    /// The microphone before the last change that came from macOS, and when that was.
    private var microphoneBefore: (id: String, time: TimeInterval)?
    static let microphoneFollowsWithin: TimeInterval = 4

    /// Undoes a change of the microphone that nobody asked for. Someone who picks one in
    /// System Settings does not touch the output at the same moment.
    private func keepsMicrophone(_ old: Snapshot) -> Bool {
        let time = now()
        if snapshot.defaultOutput != old.defaultOutput || Set(snapshot.devices.map(\.id)) != Set(old.devices.map(\.id)) {
            outputChanged = time
        }
        guard time - outputChanged < Self.microphoneFollowsWithin else { return false }
        if snapshot.defaultInput == old.defaultInput {
            // The microphone may also have changed just before the output.
            guard let before = microphoneBefore, outputChanged == time, time - before.time < Self.microphoneFollowsWithin,
                  device(before.id)?.input != nil else { return false }
            choices.inputs = [before.id]
        } else {
            guard let chosen = choices.inputs.first, device(chosen)?.input != nil else { return false }
        }
        microphoneBefore = nil
        apply(.input)
        return true
    }

    private func receive(_ new: Snapshot) {
        // Made before our latest command, so it would undo that on the screen.
        guard new.revision >= revision else { return }
        let old = snapshot
        let oldActive = Direction.allCases.map { active($0).map(\.id) }
        snapshot = new
        hardware = Dictionary(uniqueKeysWithValues: new.devices.compactMap { device in device.output.map { (device.id, $0) } })
        if new.driverInstalled, new.microphoneAccess != .denied {
            for id in choices.ignoresVolume where hardware[id] != nil { change(id, .output) { $0 = Self.withoutControls } }
        }

        if !started {
            started = true
            Direction.allCases.forEach(launch)
        } else {
            let keepsMicrophone = keepsMicrophone(old)
            for (direction, before) in zip(Direction.allCases, oldActive) where direction == .output || !keepsMicrophone {
                follow(direction, old: old, activeBefore: before)
            }
        }
        if let only = outputOnRouterVolume, snapshot.defaultOutput == RouterDevices.output {
            wasOnRouterVolume = true
            let key = Choices.key(.output, only.id)
            choices.volumes[key] = snapshot.routerOutput.volume
            if snapshot.routerOutput.muted { choices.muted.insert(key) } else { choices.muted.remove(key) }
        }
        if asked, old.microphoneAccess == .notAsked, new.microphoneAccess == .denied { _ = allowedToListen() }
        if hearsMic, new.howled {
            stopHearingMic()
            notice = Notice("Stopped playing your microphone, because it picked itself up.")
        }
        if sharesSound, new.microphoneAccess != .notAsked, !new.routerUsable {
            sharesSound = false
            if notice == nil { notice = Notice("Stopped sharing the Mac's sound, because the Router driver is gone.") }
        }
        refresh()
    }

    private func launch(_ direction: Direction) {
        let handedBack = choices.handedBack.removeValue(forKey: direction.rawValue)
        guard let current = snapshot[direction], device(current) != nil else { return }
        if handedBack == current, active(direction).contains(where: { $0.id == current }) {
            apply(direction)
        } else {
            adopt(current, direction)
        }
    }

    /// Goes along with a device that was chosen in macOS. Apps play to it directly, so it is
    /// at its full level.
    private func adopt(_ id: String, _ direction: Direction) {
        choices[direction] = [id]
        choices.volumes[Choices.key(direction, id)] = nil
        choices.muted.remove(Choices.key(direction, id))
    }

    private func follow(_ direction: Direction, old: Snapshot, activeBefore: [String]) {
        let current = snapshot[direction]
        let sameDevices = Set(old.devices.map(\.id)) == Set(snapshot.devices.map(\.id))
        let nothingMissing = choices[direction].allSatisfy { device($0) != nil }

        // Someone chose another device in macOS. When a chosen device just went away, macOS
        // picked a replacement by itself, and the choice stays for when the device is back.
        if current != old[direction], let current, let device = device(current), device[direction] != nil,
           sameDevices || nothingMissing, choices[direction] != [current] {
            if direction == .input, let before = choices.inputs.first { microphoneBefore = (before, now()) }
            adopt(current, direction)
            // Shared sound has to pass through the Router, on to the device just chosen.
            if sharesSound { apply(direction) }
            return
        }
        // Another app's virtual device is the default. That is not ours to change.
        let ours = current.map { device($0) != nil || RouterDevices.all.contains($0) } ?? true
        if ours, active(direction).map(\.id) != activeBefore || old.routerUsable != snapshot.routerUsable {
            apply(direction)
        }
    }

    /// Brings the routes in line with everything else, and saves the choices.
    private func refresh() {
        if hearsMic, let output = monitorDevice, output.isSpeaker, acceptedSpeaker != output.id {
            hearsMic = false
            notice = Notice("Stopped playing your microphone, because the sound moved to \(output.name).")
        }
        let wanted = wantedRoutes()
        if wanted != routes {
            routes = wanted
            send(.setRoutes(wanted))
        }
        watch()
        if store.choices != choices { store.choices = choices }
    }

    func wantedRoutes() -> Set<Route> {
        guard snapshot.microphoneAccess == .granted else { return [] }
        var routes: Set<Route> = []
        if snapshot.driverInstalled, snapshot.routerOutputInUse {
            let outputs = active(.output)
            let main = snapshot.routerOutput.muted ? 0 : Self.gain(snapshot.routerOutput.volume)
            for output in outputs {
                let gain = output.id == outputOnRouterVolume?.id ? main : main * softwareGain(output, .output)
                routes.insert(Route(source: RouterDevices.outputTap, destination: output.id, gain: gain, delay: outputs.count > 1 ? delay(output) : 0))
            }
        }
        if sharesSound, snapshot.routerUsable, snapshot.routerOutputInUse, snapshot.routerMicInUse {
            routes.insert(Route(source: RouterDevices.outputTap, destination: RouterDevices.micFeed, gain: Self.gain(choices.shareVolume)))
        }
        if let mic = active(.input).first {
            if snapshot.driverInstalled, snapshot.routerMicInUse {
                routes.insert(Route(source: mic.id, destination: RouterDevices.micFeed, gain: softwareGain(mic, .input)))
            }
            if hearsMic, let output = monitorDevice {
                routes.insert(Route(source: mic.id, destination: output.id, gain: Self.gain(choices.monitorVolume) * softwareGain(mic, .input), guarded: true))
            }
        }
        return routes
    }

    private func softwareGain(_ device: Device, _ direction: Direction) -> Float {
        guard device[direction]?.hasVolume == false else { return 1 }
        return isMuted(device, direction) ? 0 : Self.gain(volume(device, direction))
    }

    /// The same curve as in the driver.
    static func gain(_ volume: Float) -> Float { volume * volume }

    // MARK: Quitting

    /// Leaves macOS on real devices, because the Router devices are silent without the app.
    public func quit() {
        for direction in Direction.allCases {
            guard let current = snapshot[direction], RouterDevices.all.contains(current), let real = active(direction).first else { continue }
            choices.handedBack[direction.rawValue] = real.id
            send(.setDefault(direction, real.id))
        }
        store.choices = choices
        system.finish()
    }

    // MARK: Helpers

    private func send(_ command: Command) {
        revision += 1
        system.send(command, revision: revision)
    }

    private func change(_ id: String, _ direction: Direction, _ edit: (inout Device.Side) -> Void) {
        guard let index = snapshot.devices.firstIndex(where: { $0.id == id }), var side = snapshot.devices[index][direction] else { return }
        edit(&side)
        snapshot.devices[index][direction] = side
    }
}
