import Combine

public enum PopupKey: Sendable {
    case up, down, left, right, tab, use, combine, mute, hearMic, shareSound, close
}

/// The keyboard popup: outputs and microphones side by side, and a text that says what to do.
/// While there is a text, the actions it matches take the place of the devices.
@MainActor
public final class PopupModel: ObservableObject {
    @Published public var query = "" {
        didSet {
            guard query != oldValue else { return }
            selectedAction = nil
            // Return is about the new text now, and no longer answers the question.
            if isTyping { dropQuestion() }
        }
    }
    /// The column that the keys work in.
    @Published public private(set) var direction = Direction.output
    @Published private var selectedDevice: String?
    @Published private var selectedAction: String?

    public let model: RouterModel
    public var onClose: () -> Void = {}
    private var changes: AnyCancellable?
    /// The open question came from the text, so the popup closes after a yes.
    private var closesAfterAnswer = false
    /// The volume that a device gets after a yes.
    private var volumeAfterAnswer: (volume: Int, device: String)?

    public init(model: RouterModel) {
        self.model = model
        changes = model.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
    }

    /// Starts afresh, with the output in use selected.
    public func open() {
        query = ""
        show(.output)
        dismissNotice()
    }

    public var isTyping: Bool { query.contains { !$0.isWhitespace } }

    // MARK: Devices

    /// The devices in use come first.
    public func rows(_ direction: Direction) -> [Device] {
        model.active(direction) + model.devices(direction).filter { !model.isActive($0, direction) }
    }

    /// The device that the keys work on.
    public var selected: Device? {
        if isTyping { return nil }
        let rows = rows(direction)
        return rows.first { $0.id == selectedDevice } ?? rows.first
    }

    public func show(_ direction: Direction) {
        self.direction = direction
        selectedDevice = nil
    }

    public func select(_ device: Device, _ direction: Direction) {
        self.direction = direction
        selectedDevice = device.id
    }

    /// Uses only this device. The popup stays open, to set the volume next.
    public func use(_ device: Device, _ direction: Direction) {
        dismissNotice()
        select(device, direction)
        useOnly(device, direction)
    }

    private func useOnly(_ device: Device, _ direction: Direction) {
        // Choosing the only output in use again would forget the unplugged ones that play along
        // when they come back. It still has to be chosen when it only stands in for another one,
        // or when macOS plays somewhere else.
        if direction == .output, model.active(.output).map(\.id) == [device.id], model.choices.outputs.contains(device.id),
           model.snapshot.defaultOutput == model.wantedDefault(.output) { return }
        model.use(device, direction)
    }

    public func combine(_ device: Device) {
        dismissNotice()
        select(device, .output)
        model.combine(device)
    }

    // MARK: Actions

    public var actions: [PopupAction] { isTyping ? PopupAction.matching(query, in: model) : [] }

    /// The action that Return does.
    public var marked: PopupAction? { marked(in: actions) }

    public func marked(in actions: [PopupAction]) -> PopupAction? {
        actions.first { $0.id == selectedAction } ?? actions.first
    }

    /// Does it and closes the popup, unless there is something to ask or to tell.
    public func run(_ action: PopupAction) {
        dismissNotice()
        selectedAction = action.id
        let direction = action.direction
        switch (action.kind, action.device) {
        case (.setVolume(let volume), let device?):
            setVolume(volume, device, direction)
        case (.use(let volume), let device?):
            // An output gets its volume first, so that it never starts too loud.
            if direction == .output { setVolume(volume, device, direction) }
            useOnly(device, direction)
            if direction == .input {
                if let volume, model.notice?.action != nil { volumeAfterAnswer = (volume, device.id) } else { setVolume(volume, device, direction) }
            }
        case (.combine(let volume), let device?):
            setVolume(volume, device, direction)
            model.combine(device)
        case (.stop, let device?):
            model.combine(device)
        case (.keep, let device?):
            useOnly(device, direction)
        case (.setMuted(let muted), let device?):
            model.setMuted(muted, device, direction)
        case (.hearMic, _): model.toggleHearMic()
        case (.shareSound, _): model.toggleShareSound()
        default: break
        }
        closesAfterAnswer = model.notice?.action != nil
        closeUnlessThereIsANotice()
    }

    private func setVolume(_ volume: Int?, _ device: Device, _ direction: Direction) {
        if let volume { model.setVolume(Float(volume) / 100, device, direction) }
    }

    private func closeUnlessThereIsANotice() {
        guard let notice = model.notice else { return onClose() }
        // It is done, so the devices are what there is to see next to the message.
        if notice.action == nil { query = "" }
    }

    // MARK: Notices

    public func confirmNotice() {
        let closes = closesAfterAnswer, volume = volumeAfterAnswer
        (closesAfterAnswer, volumeAfterAnswer) = (false, nil)
        model.confirmNotice()
        if let volume, let device = model.device(volume.device), model.isActive(device, .input) {
            setVolume(volume.volume, device, .input)
        }
        if closes { closeUnlessThereIsANotice() }
    }

    public func dismissNotice() {
        (closesAfterAnswer, volumeAfterAnswer) = (false, nil)
        if model.notice != nil { model.dismissNotice() }
    }

    private func dropQuestion() {
        if model.notice?.action != nil { dismissNotice() }
    }

    // MARK: Keys

    /// False when the key is for the text field.
    @discardableResult
    public func handle(_ key: PopupKey) -> Bool {
        if key == .use, model.notice?.action != nil {
            confirmNotice()
            return true
        }
        if key == .close {
            if model.notice != nil { dismissNotice() } else if !query.isEmpty { query = "" } else { onClose() }
            return true
        }
        if isTyping, key == .left || key == .right { return false }
        dropQuestion()

        // While typing, the device that the marked action is about.
        let action = marked
        let device = selected ?? action?.device, direction = action?.direction ?? direction
        switch key {
        case .close: break
        case .tab:
            if !isTyping { show(direction.other) }
        case .up, .down:
            if isTyping {
                selectedAction = Self.step(actions.map(\.id), from: action?.id, key)
            } else {
                selectedDevice = Self.step(rows(direction).map(\.id), from: device?.id, key)
            }
        case .use:
            if let action {
                run(action)
            } else if let device {
                let isOnlyOne = model.active(direction).map(\.id) == [device.id]
                // Also then, because macOS can play to a device that the app doesn't show.
                use(device, direction)
                if isOnlyOne { closeUnlessThereIsANotice() }
            }
        case .combine:
            if let action {
                run(action.combining(in: model))
            } else if let device {
                if direction == .input { use(device, .input) } else { combine(device) }
            }
        case .mute:
            if let device { model.setMuted(!model.isMuted(device, direction), device, direction) }
        case .left, .right:
            guard let device else { break }
            let steps = (model.volume(device, direction) * 20).rounded() + (key == .left ? -1 : 1)
            model.setVolume(steps / 20, device, direction)
        case .hearMic: model.toggleHearMic()
        case .shareSound: model.toggleShareSound()
        }
        return true
    }

    /// The next one up or down, and around at the ends.
    private static func step(_ ids: [String], from id: String?, _ key: PopupKey) -> String? {
        guard !ids.isEmpty else { return nil }
        let index = ids.firstIndex { $0 == id } ?? 0
        return ids[(index + (key == .up ? ids.count - 1 : 1)) % ids.count]
    }
}

extension Device.Kind {
    public var title: String {
        switch self {
        case .builtIn: "Built in"
        case .usb: "USB"
        case .display: "Display"
        case .bluetooth: "Bluetooth"
        case .airPlay: "AirPlay"
        case .phone: "iPhone"
        case .other: "Other"
        }
    }
}
