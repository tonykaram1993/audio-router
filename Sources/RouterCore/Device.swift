public enum Direction: String, Codable, Sendable, CaseIterable {
    case output, input

    public var other: Direction { self == .output ? .input : .output }
}

/// A real audio device.
public struct Device: Identifiable, Equatable, Sendable {
    public enum Kind: Sendable {
        case builtIn, usb, display, bluetooth, airPlay, phone, other
    }

    /// The hardware controls of a device in one direction.
    public struct Side: Equatable, Sendable {
        public var hasVolume: Bool
        public var hasMute: Bool
        public var volume: Float
        public var muted: Bool
        /// The gain that the knob on a microphone sets, on top of the volume.
        public var gain: Float?
        /// Whether the mute button on a microphone is on. macOS does not know about it, and
        /// keeps `muted` apart from it. Nil when there is no such button.
        public var ownMute: Bool?

        public init(hasVolume: Bool = true, hasMute: Bool = true, volume: Float = 1, muted: Bool = false, gain: Float? = nil, ownMute: Bool? = nil) {
            self.hasVolume = hasVolume
            self.hasMute = hasMute
            self.volume = volume
            self.muted = muted
            self.gain = gain
            self.ownMute = ownMute
        }
    }

    /// The Core Audio UID.
    public let id: String
    public var name: String
    public var kind: Kind
    /// Set when the device says that it is a pair of headphones.
    public var isHeadphones: Bool
    public var output: Side?
    public var input: Side?

    public init(id: String, name: String, kind: Kind, isHeadphones: Bool = false, output: Side? = nil, input: Side? = nil) {
        self.id = id
        self.name = name
        self.kind = kind
        self.isHeadphones = isHeadphones
        self.output = output
        self.input = input
    }

    public subscript(direction: Direction) -> Side? {
        get { direction == .output ? output : input }
        set { if direction == .output { output = newValue } else { input = newValue } }
    }

    /// Bluetooth and AirPlay outputs lag too far behind to be combined with others.
    public var playsAlone: Bool { kind == .bluetooth || kind == .airPlay }

    /// A microphone played here is likely to pick itself up.
    public var isSpeaker: Bool {
        !isHeadphones && (kind == .builtIn || kind == .display || kind == .airPlay)
    }
}
