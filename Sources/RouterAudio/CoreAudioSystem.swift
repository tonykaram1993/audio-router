import AppKit
import AVFoundation
import AudioToolbox
import CoreAudio
import RouterCore

/// The Mac's real audio devices. All calls to Core Audio happen on one background queue,
/// because some take long, for example while a Bluetooth device wakes up. Everything that is
/// not marked @MainActor belongs to that queue, except `waiting`, which has a lock.
public final class CoreAudioSystem: AudioSystem, @unchecked Sendable {
    @MainActor public var onChange: ((Snapshot) -> Void)?
    @MainActor public var onPeak: ((Float) -> Void)?

    /// How long the outputs stay open after the last sound, so that the start of the next one
    /// is not cut off. They do not stay open for good, because that keeps the Mac awake.
    private static let linger: TimeInterval = 30

    private struct Listener {
        let object: AudioObjectID
        let address: AudioObjectPropertyAddress
        let block: AudioObjectPropertyListenerBlock
    }

    private let queue = DispatchQueue(label: "audio-router.core-audio", qos: .userInitiated)
    private let engine: Engine
    private var systemListeners: [Listener] = []
    private var deviceListeners: [Listener] = []
    private var listenedDevices: [AudioObjectID] = []
    private var processListeners: [Listener] = []
    private var listenedProcesses: [AudioObjectID] = []
    private var revision = 0
    private var last: Snapshot?
    private var updateIsPlanned = false
    private var outputLastUsed = Date.distantPast
    private var micLastUsed = Date.distantPast
    private var guardTimer: DispatchSourceTimer?
    private var finished = false
    private var knobs: [MicrophoneKnob] = []
    private var levelTimer: DispatchSourceTimer?
    private lazy var knobReader = MicrophoneKnobs(onChange: { [weak self] knobs in
        guard let self else { return }
        self.queue.async {
            guard knobs != self.knobs else { return }
            self.knobs = knobs
            self.planUpdate()
        }
    }, onMuteFailed: { [weak self] uid in
        guard let self else { return }
        self.queue.async {
            guard !self.finished else { return }
            self.run(.setMuted(.input, uid, true))
            self.planUpdate()
        }
    })

    /// Commands wait here, so that a slow device skips the steps of a slider in between.
    private let lock = NSLock()
    private var waiting: [(command: Command, revision: Int)] = []

    public init() { engine = Engine(queue: queue) }

    // MARK: From the app

    @MainActor public func start() {
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.queue.asyncAfter(deadline: .now() + 1) {
                guard !self.finished else { return }
                self.engine.restart()
                self.update()
            }
        }
        // The permission can change in System Settings.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.planUpdate() }
        }
        queue.async { [self] in
            // Listener blocks come on our queue rather than on the main thread.
            for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyProcessObjectList] {
                listen(HAL.system, HAL.address(selector), &systemListeners) { $0.planUpdate() }
            }
            listen(HAL.system, HAL.address(kAudioHardwarePropertyServiceRestarted), &systemListeners) {
                $0.listenedDevices = []
                $0.listenedProcesses = []
                $0.engine.restart()
                $0.planUpdate()
            }
            knobReader.readOnce()
            update()
        }
    }

    @MainActor public func watch(_ isVisible: Bool, measuring microphone: String?) {
        queue.async { [self] in
            guard !finished else { return }
            knobReader.follow(isVisible)
            engine.measure(microphone)
            if engine.isIncomplete { planUpdate() }
            levelTimer?.cancel()
            levelTimer = nil
            guard microphone != nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 0.05, repeating: 0.05, leeway: .milliseconds(10))
            timer.setEventHandler { [weak self] in
                guard let self, let peak = self.engine.takePeak() else { return }
                DispatchQueue.main.async { MainActor.assumeIsolated { self.onPeak?(peak) } }
            }
            timer.resume()
            levelTimer = timer
        }
    }

    @MainActor public func send(_ command: Command, revision: Int) {
        lock.withLock { waiting.append((command, revision)) }
        queue.async { [self] in runWaiting() }
    }

    @MainActor public func finish() {
        let done = DispatchSemaphore(value: 0)
        queue.async { [self] in
            runWaiting()
            levelTimer?.cancel()
            knobReader.follow(false)
            engine.measure(nil)
            engine.apply([])
            // A mute may still be on its way to the microphone. If that fails, macOS has to mute it.
            // No sound starts again meanwhile: the engine has nothing left to play, and new
            // commands come only from the main thread, which waits below.
            knobReader.whenDone { [self] in
                queue.async { [self] in
                    finished = true
                    done.signal()
                }
            }
        }
        // A device that does not answer must not keep the app from quitting.
        _ = done.wait(timeout: .now() + 4)
    }

    /// What the app would see, without starting anything.
    public static func currentSnapshot() -> Snapshot {
        let system = CoreAudioSystem()
        system.knobs = MicrophoneKnobs.exchange()
        return system.makeSnapshot()
    }

    // MARK: Commands

    private func runWaiting() {
        guard !finished else { return }
        let commands = lock.withLock {
            defer { waiting = [] }
            return waiting
        }
        guard !commands.isEmpty else { return }
        for (index, item) in commands.enumerated() {
            let later = commands[(index + 1)...]
            switch item.command {
            case .setVolume(let direction, let id, _):
                let replaced = later.contains { if case .setVolume(direction, id, _) = $0.command { true } else { false } }
                if !replaced { run(item.command) }
            case .setGain(let id, _):
                let replaced = later.contains { if case .setGain(id, _) = $0.command { true } else { false } }
                if !replaced { run(item.command) }
            case .setRoutes:
                let replaced = later.contains { if case .setRoutes = $0.command { true } else { false } }
                if !replaced { run(item.command) }
            default: run(item.command)
            }
            revision = item.revision
        }
        update()
    }

    private func run(_ command: Command) {
        switch command {
        case .setDefault(let direction, let id): setDefault(direction, id)
        case .setVolume(let direction, let id, let volume):
            guard let device = HAL.device(id) else { return }
            HAL.set(device, HAL.address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope(direction)), Float32(volume))
        case .setMuted(let direction, let id, let muted):
            guard let device = HAL.device(id) else { return }
            HAL.set(device, HAL.address(kAudioDevicePropertyMute, scope(direction)), UInt32(muted ? 1 : 0))
        case .setGain(let id, let gain):
            guard let index = knobs.firstIndex(where: { $0.belongs(to: id) }) else { return }
            knobs[index].gain = gain
            knobReader.set(uid: id, gain: gain)
        case .setOwnMute(let id, let muted):
            if let index = knobs.firstIndex(where: { $0.belongs(to: id) }) { knobs[index].muted = muted }
            knobReader.set(uid: id, muted: muted)
        case .setRoutes(let routes): engine.apply(routes)
        case .askForMicrophone:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                guard let self else { return }
                self.queue.async { self.planUpdate() }
            }
        }
    }

    private func setDefault(_ direction: Direction, _ id: String) {
        guard let device = HAL.device(id) else { return }
        let address = HAL.address(direction == .output ? kAudioHardwarePropertyDefaultOutputDevice : kAudioHardwarePropertyDefaultInputDevice)
        guard HAL.set(HAL.system, address, device) == noErr else { return }
        // macOS switches a moment later. Without the wait, the next snapshot would still show
        // the old device and look as if someone had switched back.
        for _ in 0..<100 where HAL.value(HAL.system, address, AudioObjectID(0)) != device { usleep(10_000) }
    }

    private func scope(_ direction: Direction) -> AudioObjectPropertyScope { direction == .output ? HAL.output : HAL.input }

    // MARK: Changes

    private func listen(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress, _ list: inout [Listener], _ action: @escaping (CoreAudioSystem) -> Void) {
        var address = address
        guard AudioObjectHasProperty(object, &address) else { return }
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            if let self, !self.finished { action(self) }
        }
        if AudioObjectAddPropertyListenerBlock(object, &address, queue, block) == noErr {
            list.append(Listener(object: object, address: address, block: block))
        }
    }

    private func listenToDevices() {
        let hidden = [RouterDevices.outputTap, RouterDevices.micFeed].compactMap(HAL.device)
        let devices = HAL.list(HAL.system, HAL.address(kAudioHardwarePropertyDevices), AudioObjectID(0)) + hidden
        guard devices != listenedDevices else { return }
        stopListening(&deviceListeners)
        listenedDevices = devices
        for device in devices {
            for scope in [HAL.output, HAL.input] {
                for selector in [kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyMute, kAudioDevicePropertyStreams] {
                    listen(device, HAL.address(selector, scope), &deviceListeners) { $0.planUpdate() }
                }
            }
            for selector in [kAudioDevicePropertyNominalSampleRate, kAudioDevicePropertyDeviceIsRunningSomewhere, kAudioDevicePropertyDeviceIsAlive] {
                listen(device, HAL.address(selector), &deviceListeners) { $0.planUpdate() }
            }
        }
    }

    private func listenToProcesses() {
        let processes = HAL.list(HAL.system, HAL.address(kAudioHardwarePropertyProcessObjectList), AudioObjectID(0))
        guard processes != listenedProcesses else { return }
        stopListening(&processListeners)
        listenedProcesses = processes
        for process in processes {
            listen(process, HAL.address(kAudioProcessPropertyIsRunningInput), &processListeners) { $0.planUpdate() }
            listen(process, HAL.address(kAudioProcessPropertyDevices, HAL.input), &processListeners) { $0.planUpdate() }
        }
    }

    private func stopListening(_ list: inout [Listener]) {
        for listener in list {
            var address = listener.address
            AudioObjectRemovePropertyListenerBlock(listener.object, &address, queue, listener.block)
        }
        list = []
    }

    /// What other apps record from. Without our own recording, which would never end if it
    /// counted as a reason to go on.
    private func inputsInUse() -> Set<String> {
        let processes = HAL.list(HAL.system, HAL.address(kAudioHardwarePropertyProcessObjectList), AudioObjectID(0))
        return Set(processes.flatMap { process -> [String] in
            guard HAL.value(process, HAL.address(kAudioProcessPropertyIsRunningInput), UInt32(0)) == 1,
                  HAL.value(process, HAL.address(kAudioProcessPropertyPID), pid_t(0)) != getpid() else { return [] }
            return HAL.list(process, HAL.address(kAudioProcessPropertyDevices, HAL.input), AudioObjectID(0)).compactMap(HAL.uid)
        })
    }

    /// Changes often come in groups.
    private func planUpdate(after delay: TimeInterval = 0.05) {
        guard !updateIsPlanned else { return }
        updateIsPlanned = true
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.updateIsPlanned = false
            self.update()
        }
    }

    private func update() {
        guard !finished else { return }
        listenToDevices()
        listenToProcesses()
        engine.update()
        if engine.isIncomplete {
            queue.asyncAfter(deadline: .now() + 2) { [weak self] in self?.planUpdate() }
        }
        watchGuards()
        let snapshot = makeSnapshot()
        guard snapshot != last else { return }
        last = snapshot
        DispatchQueue.main.async { MainActor.assumeIsolated { self.onChange?(snapshot) } }
    }

    private func watchGuards() {
        guard engine.hasGuards else {
            guardTimer?.cancel()
            guardTimer = nil
            return
        }
        guard guardTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25, leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            if let self, self.engine.howled, self.last?.howled == false { self.update() }
        }
        timer.resume()
        guardTimer = timer
    }

    // MARK: Snapshots

    private func makeSnapshot() -> Snapshot {
        let ids = HAL.list(HAL.system, HAL.address(kAudioHardwarePropertyDevices), AudioObjectID(0))
        let router = HAL.device(RouterDevices.output), mic = HAL.device(RouterDevices.mic)
        let installed = router != nil && mic != nil && HAL.device(RouterDevices.outputTap) != nil && HAL.device(RouterDevices.micFeed) != nil
        let access: MicrophoneAccess = switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: .granted
        case .notDetermined: .notAsked
        default: .denied
        }
        return Snapshot(
            devices: ids.compactMap(device),
            defaultOutput: defaultDevice(kAudioHardwarePropertyDefaultOutputDevice),
            defaultInput: defaultDevice(kAudioHardwarePropertyDefaultInputDevice),
            driverInstalled: installed,
            routerOutput: router.map { side($0, HAL.output) } ?? .init(),
            routerOutputInUse: isInUse(router, &outputLastUsed),
            routerMicInUse: isInUse(mic, &micLastUsed),
            inputsInUse: inputsInUse(),
            microphoneAccess: access,
            howled: engine.howled,
            revision: revision)
    }

    private func defaultDevice(_ selector: AudioObjectPropertySelector) -> String? {
        HAL.value(HAL.system, HAL.address(selector), AudioObjectID(0)).flatMap(HAL.uid)
    }

    private func isInUse(_ device: AudioObjectID?, _ lastUsed: inout Date) -> Bool {
        guard let device else { return false }
        if HAL.value(device, HAL.address(kAudioDevicePropertyDeviceIsRunningSomewhere), UInt32(0)) == 1 {
            lastUsed = Date()
            return true
        }
        let left = Self.linger - Date().timeIntervalSince(lastUsed)
        guard left > 0 else { return false }
        queue.asyncAfter(deadline: .now() + left + 0.1) { [weak self] in self?.planUpdate() }
        return true
    }

    private func device(_ id: AudioObjectID) -> Device? {
        guard let uid = HAL.uid(id), !RouterDevices.all.contains(uid),
              let transport = HAL.value(id, HAL.address(kAudioDevicePropertyTransportType), UInt32(0)), let kind = Self.kind(transport),
              HAL.value(id, HAL.address(kAudioDevicePropertyIsHidden), UInt32(0)) != 1,
              HAL.value(id, HAL.address(kAudioDevicePropertyDeviceIsAlive), UInt32(0)) != 0 else { return nil }
        let plays = canBeDefault(id, HAL.output), records = canBeDefault(id, HAL.input)
        guard plays || records else { return nil }
        return Device(
            id: uid,
            name: HAL.string(id, kAudioObjectPropertyName) ?? "Unnamed device",
            kind: kind,
            isHeadphones: plays && isHeadphones(id),
            output: plays ? side(id, HAL.output) : nil,
            input: records ? side(id, HAL.input, knob: knobs.first { $0.belongs(to: uid) }) : nil)
    }

    /// Nil for devices that are made of software.
    private static func kind(_ transport: UInt32) -> Device.Kind? {
        switch transport {
        case kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeAutoAggregate: nil
        case kAudioDeviceTransportTypeBuiltIn: .builtIn
        case kAudioDeviceTransportTypeUSB: .usb
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: .display
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: .bluetooth
        case kAudioDeviceTransportTypeAirPlay: .airPlay
        case kAudioDeviceTransportTypeContinuityCaptureWired, kAudioDeviceTransportTypeContinuityCaptureWireless: .phone
        default: .other
        }
    }

    private func canBeDefault(_ id: AudioObjectID, _ scope: AudioObjectPropertyScope) -> Bool {
        !HAL.streams(id, scope).isEmpty && HAL.value(id, HAL.address(kAudioDevicePropertyDeviceCanBeDefaultDevice, scope), UInt32(0)) != 0
    }

    private func isHeadphones(_ id: AudioObjectID) -> Bool {
        let headphoneSource: UInt32 = 0x6864706e    // 'hdpn'
        if HAL.value(id, HAL.address(kAudioDevicePropertyDataSource, HAL.output), UInt32(0)) == headphoneSource { return true }
        return HAL.streams(id, HAL.output).contains {
            let terminal = HAL.value($0, HAL.address(kAudioStreamPropertyTerminalType), UInt32(0))
            return terminal == kAudioStreamTerminalTypeHeadphones || terminal == kAudioStreamTerminalTypeHeadsetMicrophone
        }
    }

    private func side(_ id: AudioObjectID, _ scope: AudioObjectPropertyScope, knob: MicrophoneKnob? = nil) -> Device.Side {
        let volume = HAL.address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope)
        let mute = HAL.address(kAudioDevicePropertyMute, scope)
        let hasVolume = HAL.isSettable(id, volume), hasMute = HAL.isSettable(id, mute)
        // A device at -infinity dB, which USB devices use for silence, reads as +infinity.
        let level = hasVolume ? HAL.value(id, volume, Float32(0)) ?? 1 : 1
        return Device.Side(
            hasVolume: hasVolume,
            hasMute: hasMute,
            volume: level.isFinite ? min(max(level, 0), 1) : 0,
            muted: hasMute && HAL.value(id, mute, UInt32(0)) == 1,
            gain: knob?.gain,
            ownMute: knob?.muted)
    }
}
