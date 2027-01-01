public enum MicrophoneAccess: Sendable {
    case notAsked, granted, denied
}

/// Moves sound from one device to another.
public struct Route: Hashable, Sendable {
    public var source: String
    public var destination: String
    public var gain: Float
    /// In seconds.
    public var delay: Double
    /// Falls silent when the sound turns into a howl.
    public var guarded: Bool

    public init(source: String, destination: String, gain: Float = 1, delay: Double = 0, guarded: Bool = false) {
        self.source = source
        self.destination = destination
        self.gain = gain
        self.delay = delay
        self.guarded = guarded
    }
}

/// What the Mac's audio looks like at one moment.
public struct Snapshot: Equatable, Sendable {
    /// Real devices only: neither the Router's nor other virtual ones.
    public var devices: [Device]
    public var defaultOutput: String?
    public var defaultInput: String?
    public var driverInstalled: Bool
    /// The volume control of Router Output, which the volume keys move while it is the default.
    /// The driver only keeps it; the routes apply it.
    public var routerOutput: Device.Side
    /// Whether an app plays to Router Output or records from Router Mic right now.
    public var routerOutputInUse: Bool
    public var routerMicInUse: Bool
    /// The inputs, Router Mic included, that other apps record from right now.
    public var inputsInUse: Set<String>
    public var microphoneAccess: MicrophoneAccess
    /// A guarded route heard a howl and is silent now.
    public var howled: Bool
    /// The last command that is part of this snapshot.
    public var revision: Int

    public init(devices: [Device] = [], defaultOutput: String? = nil, defaultInput: String? = nil, driverInstalled: Bool = false, routerOutput: Device.Side = .init(), routerOutputInUse: Bool = false, routerMicInUse: Bool = false, inputsInUse: Set<String> = [], microphoneAccess: MicrophoneAccess = .notAsked, howled: Bool = false, revision: Int = 0) {
        self.devices = devices
        self.defaultOutput = defaultOutput
        self.defaultInput = defaultInput
        self.driverInstalled = driverInstalled
        self.routerOutput = routerOutput
        self.routerOutputInUse = routerOutputInUse
        self.routerMicInUse = routerMicInUse
        self.inputsInUse = inputsInUse
        self.microphoneAccess = microphoneAccess
        self.howled = howled
        self.revision = revision
    }

    public subscript(direction: Direction) -> String? {
        get { direction == .output ? defaultOutput : defaultInput }
        set { if direction == .output { defaultOutput = newValue } else { defaultInput = newValue } }
    }

    /// The Router devices work only when the app may read from them, which macOS counts as
    /// using a microphone.
    public var routerUsable: Bool { driverInstalled && microphoneAccess == .granted }
}

public enum Command: Equatable, Sendable {
    case setDefault(Direction, String)
    case setVolume(Direction, String, Float)
    case setMuted(Direction, String, Bool)
    /// Turns the knob of a microphone.
    case setGain(String, Float)
    /// Mutes a microphone as its own button does. If it does not go along, macOS mutes it.
    case setOwnMute(String, Bool)
    /// All routes that should run from now on.
    case setRoutes(Set<Route>)
    case askForMicrophone
}

/// The Mac's audio. The app talks to Core Audio through this, the tests use a made up one.
public protocol AudioSystem: AnyObject {
    /// Called with a new snapshot after every change and after every command.
    @MainActor var onChange: ((Snapshot) -> Void)? { get set }
    /// Called many times a second with the loudest sample of the measured microphone.
    @MainActor var onPeak: ((Float) -> Void)? { get set }
    @MainActor func start()
    /// Runs commands in order, in the background. `revision` comes back in the snapshots.
    @MainActor func send(_ command: Command, revision: Int)
    /// Whether the user is looking, and which microphone to measure for them.
    @MainActor func watch(_ isVisible: Bool, measuring microphone: String?)
    /// Waits until everything sent so far is done, then stops all sound.
    @MainActor func finish()
}
