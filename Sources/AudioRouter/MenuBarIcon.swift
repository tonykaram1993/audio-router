import AppKit
import Combine
import RouterCore

/// The icon in the menu bar. While an app uses the microphone, its level stands next to the
/// icon, and the icon turns red when the microphone is at its limit.
@MainActor
final class MenuBarIcon {
    private static let symbol = "hifispeaker.and.homepod.fill"
    private static let meterSize = NSSize(width: 5, height: 15), gap: CGFloat = 4

    private let button: NSButton
    private let setLength: (CGFloat) -> Void
    private let meter = MeterBar()
    private let position: NSLayoutConstraint
    private var watching: Set<AnyCancellable> = []

    init(button: NSButton, level: MicrophoneLevel, setLength: @escaping (CGFloat) -> Void) {
        self.button = button
        self.setLength = setLength
        position = meter.centerXAnchor.constraint(equalTo: button.centerXAnchor)
        button.imagePosition = .imageOnly
        meter.translatesAutoresizingMaskIntoConstraints = false
        button.addSubview(meter)
        NSLayoutConstraint.activate([
            position, meter.centerYAnchor.constraint(equalTo: button.centerYAnchor),
            meter.widthAnchor.constraint(equalToConstant: Self.meterSize.width),
            meter.heightAnchor.constraint(equalToConstant: Self.meterSize.height),
        ])
        level.$isInUse.removeDuplicates().combineLatest(level.$isMaxed.removeDuplicates())
            .sink { [weak self] in self?.show(meter: $0, isMaxed: $1) }.store(in: &watching)
        level.$level.combineLatest(level.$isMaxed)
            .sink { [weak self] in self?.meter.set($0 ?? 0, isMaxed: $1) }.store(in: &watching)
    }

    private func show(meter isShown: Bool, isMaxed: Bool) {
        let text = isMaxed ? "Audio Router, the microphone is at its limit" : "Audio Router"
        guard let image = Self.image(isMaxed: isMaxed, space: isShown ? Self.gap + Self.meterSize.width : 0, text) else { return }
        button.image = image
        button.setAccessibilityLabel(text)
        button.toolTip = isMaxed ? "The microphone is at its limit. Turn it down." : nil
        setLength(image.size.width + 10)
        // The image is in the middle of the button, and the meter at its right end.
        position.constant = (image.size.width - Self.meterSize.width) / 2
        meter.isHidden = !isShown
    }

    /// The symbol with room for the meter on its right.
    private static func image(isMaxed: Bool, space: CGFloat, _ text: String) -> NSImage? {
        guard var symbol = NSImage(systemSymbolName: symbol, accessibilityDescription: text) else { return nil }
        if isMaxed { symbol = symbol.withSymbolConfiguration(.init(paletteColors: [.systemRed])) ?? symbol }
        let size = symbol.size
        let image = NSImage(size: NSSize(width: size.width + space, height: size.height), flipped: false) { _ in
            symbol.draw(in: NSRect(origin: .zero, size: size))
            return true
        }
        // macOS colors a template for a light or dark menu bar.
        image.isTemplate = !isMaxed
        image.accessibilityDescription = text
        return image
    }
}

private final class MeterBar: NSView {
    private var level: Float = 0
    private var isMaxed = false

    func set(_ level: Float, isMaxed: Bool) {
        guard level != self.level || isMaxed != self.isMaxed else { return }
        (self.level, self.isMaxed) = (level, isMaxed)
        needsDisplay = true
    }

    /// Clicks are for the button.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds, xRadius: bounds.width / 2, yRadius: bounds.width / 2)
        NSColor.labelColor.withAlphaComponent(0.25).setFill()
        shape.fill()
        shape.addClip()
        NSColor(MicrophoneMeter.color(level, isMaxed: isMaxed)).setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: bounds.height * CGFloat(level)).fill()
    }
}
