import Combine

public enum PopupKey: Sendable {
    case up, down, left, right, tab, use, combine, mute, hearMic, shareSound, close
}

/// The keyboard popup: a list of devices, a search text and a selected row.
@MainActor
public final class PopupModel: ObservableObject {
    @Published public var query = "" { didSet { if query != oldValue { selection = 0 } } }
    @Published public private(set) var direction = Direction.output
    @Published public private(set) var selection = 0

    public let model: RouterModel
    public var onClose: () -> Void = {}
    private var changes: AnyCancellable?

    public init(model: RouterModel) {
        self.model = model
        changes = model.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
    }

    /// Starts afresh, with the device in use selected.
    public func open() {
        query = ""
        show(.output)
        model.dismissNotice()
    }

    public func show(_ direction: Direction) {
        self.direction = direction
        selection = rows.firstIndex { model.isActive($0, direction) } ?? 0
    }

    public var rows: [Device] { Self.filter(model.devices(direction), query) }

    public var selected: Device? {
        let rows = rows
        return rows.isEmpty ? nil : rows[min(selection, rows.count - 1)]
    }

    static func filter(_ devices: [Device], _ query: String) -> [Device] {
        let words = query.lowercased().split(separator: " ")
        guard !words.isEmpty else { return devices }
        return devices.filter { device in
            let text = "\(device.name) \(device.kind.title)".lowercased()
            return words.allSatisfy { text.contains($0) }
        }
    }

    public func select(_ device: Device) {
        selection = rows.firstIndex { $0.id == device.id } ?? selection
    }

    public func handle(_ key: PopupKey) {
        // Return and Esc answer a question first.
        if model.notice?.action != nil {
            if key == .use { return model.confirmNotice() }
            if key == .close { return model.dismissNotice() }
        }
        switch key {
        case .close: onClose()
        case .tab:
            query = ""
            show(direction.other)
        case .up, .down:
            guard !rows.isEmpty else { return }
            selection = (min(selection, rows.count - 1) + (key == .up ? rows.count - 1 : 1)) % rows.count
        case .hearMic: model.toggleHearMic()
        case .shareSound: model.toggleShareSound()
        case .use:
            guard let device = selected else { return }
            model.use(device, direction)
            if model.notice == nil { onClose() }
        case .combine:
            guard let device = selected else { return }
            if direction == .output { model.combine(device) } else { model.use(device, .input) }
        case .mute:
            guard let device = selected else { return }
            model.setMuted(!model.isMuted(device, direction), device, direction)
        case .left, .right:
            guard let device = selected else { return }
            let steps = (model.volume(device, direction) * 20).rounded() + (key == .left ? -1 : 1)
            model.setVolume(steps / 20, device, direction)
        }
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
