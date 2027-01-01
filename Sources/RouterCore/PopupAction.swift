import Foundation

/// Something that the text typed in the popup can do, as a sentence.
public struct PopupAction: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case setVolume(Int)
        case use(volume: Int?)
        case combine(volume: Int?)
        case stop
        case setMuted(Bool)
        case hearMic, shareSound
        /// It is in use already.
        case keep
        case nothing
    }

    public let kind: Kind
    /// Nil when it is not about one device.
    public let device: Device?
    public let direction: Direction
    /// The sentence is `start`, the name of the device and `end`.
    public let start: String
    public let end: String
    public let detail: String

    public var title: String { start + (device?.name ?? "") + end }
    public var id: String { "\(direction) \(device?.id ?? "") \(title)" }

    /// Whether it adds an output to the ones in use, or takes one away.
    var changesCombination: Bool {
        switch kind {
        case .combine, .stop: true
        default: false
        }
    }

    init(_ kind: Kind, _ device: Device? = nil, _ direction: Direction, _ start: String, _ end: String = "", detail: String = "") {
        (self.kind, self.device, self.direction) = (kind, device, direction)
        (self.start, self.end, self.detail) = (start, end, detail)
    }
}

extension PopupAction {
    /// What the text can mean, the best guess first.
    @MainActor
    static func matching(_ query: String, in model: RouterModel) -> [PopupAction] {
        let parts = query.replacing("+", with: " also ").split(separator: " ").map(String.init)
        let number = parts.lastIndex { volume($0) != nil }
        guard let number else { return matching(words(query: parts), nil, in: model) }

        // A number is a volume, and without a "%" it can be a part of a name too, like in
        // "27-inch Display".
        var others = parts
        let digits = words(others.remove(at: number))
        let isInAName = !parts[number].hasSuffix("%") && model.snapshot.devices.contains { !Set(words($0.name)).isDisjoint(with: digits) }
        let named = isInAName ? matching(words(query: parts), nil, in: model) : []
        let found = named + matching(words(query: others), volume(parts[number]), in: model).filter { !named.contains($0) }
        return found.filter { $0.kind != .keep } + found.filter { $0.kind == .keep }
    }

    private static func volume(_ part: String) -> Int? {
        let digits = part.hasSuffix("%") ? part.dropLast() : part[...]
        guard !digits.isEmpty, digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber) else { return nil }
        return Int(digits).flatMap { 0...100 ~= $0 ? $0 : nil }
    }

    private static func words(query parts: [String]) -> [String] { parts.flatMap(words) }

    private static func words(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// An action with the words that find it.
    private struct Candidate {
        let action: PopupAction
        let verbs: [String]
        /// One of these has to be typed, so that a name alone doesn't do it.
        var needed: [String] = []
        /// The name has to be typed, for devices that are not in use.
        var needsName = false

        func matches(_ typed: [String], anywhere: Bool) -> Bool {
            let name = action.device.map { PopupAction.words("\($0.name) \($0.kind.title)") } ?? []
            func finds(_ word: String, in words: [String]) -> Bool {
                if word.allSatisfy(\.isNumber) { return words.contains(word) }
                return words.contains { anywhere ? $0.contains(word) : $0.hasPrefix(word) }
            }
            return typed.allSatisfy { finds($0, in: verbs) || finds($0, in: name) }
                && (needed.isEmpty || typed.contains { word in word.count > 1 && needed.contains { $0.hasPrefix(word) } })
                && (!needsName || typed.contains { finds($0, in: name) })
        }
    }

    @MainActor
    private static func matching(_ typed: [String], _ volume: Int?, in model: RouterModel) -> [PopupAction] {
        guard !typed.isEmpty || volume != nil else { return [] }
        var all = candidates(volume, in: model)
        // A number alone is about what is in use, because nothing says where to switch to.
        if typed.isEmpty {
            all.removeAll { candidate in candidate.action.device.map { !model.isActive($0, candidate.action.direction) } ?? true }
        }
        // The start of a word counts first. Without any, "pods" still finds "AirPods".
        let exact = all.filter { $0.matches(typed, anywhere: false) }
        return (exact.isEmpty ? all.filter { $0.matches(typed, anywhere: true) } : exact).map(\.action)
    }

    @MainActor
    private static func candidates(_ volume: Int?, in model: RouterModel) -> [Candidate] {
        let inUse = Direction.allCases.flatMap { direction in model.active(direction).map { ($0, direction) } }
        let others = Direction.allCases.flatMap { direction in
            model.devices(direction).filter { !model.isActive($0, direction) }.map { ($0, direction) }
        }
        let playing = model.active(.output)
        let canUseRouter = model.snapshot.driverInstalled && model.snapshot.microphoneAccess != .denied
        let subject: [Direction: [String]] = [.output: ["sound", "output"], .input: ["mic", "microphone", "input"]]
        var found: [Candidate] = []

        /// Tells the two sides of a headset apart.
        func side(_ device: Device, _ direction: Direction) -> String {
            direction == .input && model.devices(.output).contains { $0.name == device.name } ? " (microphone)" : ""
        }
        func setVolume(_ device: Device, _ direction: Direction, isInUse: Bool) {
            guard let volume, model.canChangeVolume(device, direction) else { return }
            let now = Int((model.volume(device, direction) * 100).rounded())
            found.append(Candidate(
                action: PopupAction(.setVolume(volume), device, direction, "Set ", side(device, direction) + " to \(volume)%", detail: "Now \(now)%"),
                verbs: ["set", "volume", "level", "to", "at"] + subject[direction]!,
                needed: isInUse ? [] : ["set", "volume", "level"], needsName: !isInUse))
        }
        for (device, direction) in inUse { setVolume(device, direction, isInUse: true) }

        /// Nil when the device would play at another volume than the sentence says.
        func level(_ device: Device, _ direction: Direction) -> Int? {
            device[direction]?.hasVolume == true || canUseRouter ? volume : nil
        }
        func at(_ level: Int?) -> String { level.map { " at \($0)%" } ?? "" }
        for (device, direction) in others {
            let level = level(device, direction), isOutput = direction == .output
            found.append(Candidate(
                action: PopupAction(.use(volume: level), device, direction, isOutput ? "Play on " : "Use ", (isOutput ? "" : " as the microphone") + at(level), detail: device.kind.title),
                verbs: (isOutput ? ["play", "only", "on"] : ["as", "the"]) + ["use", "switch", "to", "at"] + subject[direction]!))
        }
        for (device, direction) in others where direction == .output {
            let canCombine = !(playing + [device]).contains { $0.playsAlone }
            let level = canCombine && canUseRouter ? level(device, .output) : nil
            found.append(Candidate(
                action: PopupAction(.combine(volume: level), device, .output, "Also play on ", at(level), detail: playing.first.map { "Keeps \($0.name)" } ?? ""),
                verbs: ["also", "add", "too", "play", "on", "at"],
                // Only who asks for it has to hear why it doesn't work.
                needed: canCombine ? [] : ["also", "add", "too"]))
        }
        for (device, direction) in others { setVolume(device, direction, isInUse: false) }
        guard volume == nil else { return found }

        if model.isCombined {
            for device in playing {
                found.append(Candidate(action: PopupAction(.use(volume: nil), device, .output, "Play only on ", detail: device.kind.title), verbs: ["play", "only", "on"]))
                found.append(Candidate(action: PopupAction(.stop, device, .output, "Stop playing on ", detail: device.kind.title), verbs: ["stop", "remove", "playing", "on"]))
            }
        }
        // The microphone first, because that is what one has to mute in a hurry.
        for (device, direction) in inUse.reversed() + others {
            let isMuted = model.isMuted(device, direction), isInUse = model.isActive(device, direction)
            let mute = ["mute", "silence"], unmute = ["unmute"]
            // "mute" must never unmute, so it says first that there is nothing to do.
            if isMuted {
                found.append(Candidate(action: PopupAction(.nothing, device, direction, "", side(device, direction) + " is already muted"), verbs: mute + subject[direction]!, needed: mute, needsName: !isInUse))
            }
            found.append(Candidate(
                action: PopupAction(.setMuted(!isMuted), device, direction, isMuted ? "Unmute " : "Mute ", side(device, direction)),
                verbs: (isMuted ? unmute + mute : mute) + subject[direction]!, needed: isMuted ? unmute + mute : mute, needsName: !isInUse))
        }
        found.append(Candidate(
            action: PopupAction(.hearMic, nil, .input, model.hearsMic ? "Stop playing my microphone" : "Hear my microphone"),
            verbs: ["hear", "listen", "to", "my", "mic", "microphone"] + (model.hearsMic ? ["stop", "playing"] : [])))
        found.append(Candidate(
            action: PopupAction(.shareSound, nil, .output, model.sharesSound ? "Stop sharing the Mac's sound" : "Share the Mac's sound in a call"),
            verbs: ["share", "sharing", "the", "mac", "s", "sound", "in", "a", "call"] + (model.sharesSound ? ["stop"] : [])))
        for (device, direction) in inUse where direction == .input || !model.isCombined {
            let isOutput = direction == .output
            found.append(Candidate(
                action: PopupAction(.keep, device, direction, isOutput ? "Already playing on " : "", isOutput ? "" : " is already the microphone"),
                verbs: (isOutput ? ["play", "on"] : ["as", "the"]) + ["use", "switch", "to"] + subject[direction]!))
        }
        return found
    }
}
