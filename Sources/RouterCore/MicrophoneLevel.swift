import Combine
import Foundation

/// How loud the microphone is right now. Apart from the model, because it changes many times
/// a second.
@MainActor
public final class MicrophoneLevel: ObservableObject {
    /// From 0 at -60 dB to 1 at the loudest a device can pass on. Nil while nothing is measured.
    @Published public private(set) var level: Float?
    /// The microphone was at its limit a moment ago, where sound gets distorted.
    @Published public private(set) var isMaxed = false

    /// An app uses the microphone right now, or the user hears it.
    @Published public private(set) var isInUse = false

    static let maxed: Float = 0.99
    /// Long enough to notice while talking.
    static let hold: TimeInterval = 5
    /// Falls slowly enough to read.
    static let fallPerSecond = 0.6

    private var last: TimeInterval = 0
    private var maxedUntil: TimeInterval = 0

    public init() {}

    func add(peak: Float, at time: TimeInterval) {
        let peak = peak.isFinite ? peak : 0
        let decibels = 20 * log10(Double(max(peak, 1e-6)))
        let new = min(max((decibels + 60) / 60, 0), 1)
        let fallen = Double(level ?? 0) - max(time - last, 0) * Self.fallPerSecond
        last = time
        level = Float(max(new, fallen))
        if peak >= Self.maxed { maxedUntil = time + Self.hold }
        let isMaxed = time < maxedUntil
        if isMaxed != self.isMaxed { self.isMaxed = isMaxed }
    }

    func use(_ isInUse: Bool) {
        if isInUse != self.isInUse { self.isInUse = isInUse }
    }

    func clear() {
        maxedUntil = 0
        if level != nil { level = nil }
        if isMaxed { isMaxed = false }
    }
}
