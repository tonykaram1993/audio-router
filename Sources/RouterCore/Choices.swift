import Foundation

/// What the user chose. This is all the app remembers between launches.
public struct Choices: Codable, Equatable, Sendable {
    /// Device UIDs. They stay chosen while a device is unplugged.
    public var outputs: [String] = []
    /// At most one.
    public var inputs: [String] = []
    /// Levels for devices without a volume control of their own, by `key`.
    public var volumes: [String: Float] = [:]
    public var muted: Set<String> = []
    /// Outputs that have a volume control but ignore it, so the app does their volume.
    public var ignoresVolume: Set<String> = []
    /// Extra delay per output in seconds, for combined outputs.
    public var delays: [String: Double] = [:]
    /// Where to hear the microphone. Nil follows the output.
    public var monitorOutput: String?
    public var monitorVolume: Float = 0.7
    /// How loud others hear the Mac's sound when it is shared.
    public var shareVolume: Float = 0.7
    /// Sends a notification when the microphone is at its limit.
    public var notifiesWhenMaxed = false
    /// The real devices that took over from the Router devices when the app quit. When they
    /// are still the default at the next launch, the app picks up where it stopped.
    public var handedBack: [String: String] = [:]

    public init() {}

    public static func key(_ direction: Direction, _ id: String) -> String { "\(direction.rawValue):\(id)" }

    public subscript(direction: Direction) -> [String] {
        get { direction == .output ? outputs : inputs }
        set { if direction == .output { outputs = newValue } else { inputs = newValue } }
    }

    // Written by hand so that a file from another version of the app still loads.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        outputs = (try? values.decode([String].self, forKey: .outputs)) ?? []
        inputs = (try? values.decode([String].self, forKey: .inputs)) ?? []
        volumes = (try? values.decode([String: Float].self, forKey: .volumes)) ?? [:]
        muted = (try? values.decode(Set<String>.self, forKey: .muted)) ?? []
        ignoresVolume = (try? values.decode(Set<String>.self, forKey: .ignoresVolume)) ?? []
        delays = (try? values.decode([String: Double].self, forKey: .delays)) ?? [:]
        monitorOutput = try? values.decode(String.self, forKey: .monitorOutput)
        monitorVolume = (try? values.decode(Float.self, forKey: .monitorVolume)) ?? 0.7
        shareVolume = (try? values.decode(Float.self, forKey: .shareVolume)) ?? 0.7
        notifiesWhenMaxed = (try? values.decode(Bool.self, forKey: .notifiesWhenMaxed)) ?? false
        handedBack = (try? values.decode([String: String].self, forKey: .handedBack)) ?? [:]
    }
}

@MainActor
public protocol ChoicesStore: AnyObject {
    var choices: Choices { get set }
}

@MainActor
public final class DefaultsStore: ChoicesStore {
    private let defaults: UserDefaults
    private let key = "choices"

    public init(_ defaults: UserDefaults = .standard) { self.defaults = defaults }

    public var choices: Choices {
        get { defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Choices.self, from: $0) } ?? Choices() }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: key) }
    }
}
