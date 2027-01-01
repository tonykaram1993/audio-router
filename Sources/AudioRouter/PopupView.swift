import AppKit
import RouterCore
import SwiftUI

/// The keyboard popup in the middle of the screen.
struct PopupView: View {
    @ObservedObject var popup: PopupModel

    var body: some View {
        let model = popup.model
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").font(.title3).foregroundStyle(.secondary)
                SearchField(text: $popup.query, placeholder: popup.direction == .output ? "Search outputs" : "Search microphones")
                hint("Tab", "")
                Picker("", selection: Binding(get: { popup.direction }, set: { popup.show($0) })) {
                    Text("Outputs").tag(Direction.output)
                    Text("Mics").tag(Direction.input)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            .padding(.horizontal, 16).frame(height: 54)
            Divider()
            if let notice = model.notice { NoticeView(notice: notice, model: model).padding([.horizontal, .top], 10) }
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(popup.rows) { row($0, model).id($0.id) }
                        if popup.rows.isEmpty { Text("No match").foregroundStyle(.secondary).padding(30) }
                    }
                    .padding(8)
                }
                .onChange(of: popup.selected?.id) { _, id in if let id { scroll.scrollTo(id) } }
            }
            Divider()
            HStack(spacing: 14) {
                hint("↩", "Use")
                if popup.direction == .output { hint("⌘↩", removes ? "Remove" : "Add") }
                hint("←→", "Volume")
                hint("⌘M", "Mute")
                Spacer()
                hint("⌘L", "Hear mic", isOn: model.hearsMic)
                hint("⌘S", "Share sound", isOn: model.sharesSound)
            }
            .padding(.horizontal, 16).frame(height: 36)
        }
        .frame(width: PopupController.size.width, height: PopupController.size.height)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.primary.opacity(0.12)))
    }

    /// Whether combining takes the selected output away.
    private var removes: Bool {
        popup.model.isCombined && popup.selected.map { popup.model.isActive($0, .output) } == true
    }

    private func row(_ device: Device, _ model: RouterModel) -> some View {
        let direction = popup.direction, isActive = model.isActive(device, direction)
        return HStack(spacing: 12) {
            Image(systemName: device.symbol(direction)).font(.title3).frame(width: 26)
                .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(device.name).lineLimit(1)
                Text(device.detail(direction)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if isActive, direction == .input { MicrophoneMeter(level: model.microphoneLevel).frame(width: 130) }
            if model.isMuted(device, direction) {
                Image(systemName: direction == .output ? "speaker.slash.fill" : "mic.slash.fill").foregroundStyle(.red)
            }
            if model.canChangeVolume(device, direction) {
                ProgressView(value: model.volume(device, direction)).frame(width: 90)
                Text("\(Int((model.volume(device, direction) * 100).rounded()))%")
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary).frame(width: 34, alignment: .trailing)
            } else {
                Text("No volume control").font(.caption).foregroundStyle(.secondary)
            }
            Image(systemName: "checkmark").foregroundStyle(Color.accentColor).opacity(isActive ? 1 : 0)
        }
        .padding(.horizontal, 10).frame(height: 44)
        .background(popup.selected?.id == device.id ? Color.primary.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .onTapGesture {
            popup.select(device)
            popup.handle(.use)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isActive ? [.isButton, .isSelected] : .isButton)
    }

    private func hint(_ keys: String, _ text: String, isOn: Bool = false) -> some View {
        HStack(spacing: 4) {
            Text(keys).font(.caption.weight(.semibold)).padding(.horizontal, 5).padding(.vertical, 2)
                .background(.primary.opacity(0.1), in: RoundedRectangle(cornerRadius: 4))
            if !text.isEmpty { Text(text).font(.caption) }
        }
        .foregroundStyle(isOn ? Color.accentColor : Color.secondary)
    }
}

/// A text field that has the keyboard as soon as the popup opens.
struct SearchField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: text)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 18)
        field.delegate = context.coordinator
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        field.placeholderString = placeholder
        if field.stringValue != text { field.stringValue = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: SearchField
        init(_ parent: SearchField) { self.parent = parent }
        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { parent.text = field.stringValue }
        }
    }
}

private final class PopupPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor
final class PopupController: NSObject, NSWindowDelegate {
    static let size = NSSize(width: 620, height: 380)

    private let popup: PopupModel
    private let panel: NSPanel
    private var monitor: Any?

    init(model: RouterModel) {
        popup = PopupModel(model: model)
        panel = PopupPanel(contentRect: NSRect(origin: .zero, size: Self.size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        super.init()
        panel.contentView = NSHostingView(rootView: PopupView(popup: popup))
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        popup.onClose = { [weak self] in self?.close() }
    }

    func toggle() { panel.isVisible ? close() : open() }

    private func open() {
        popup.open()
        popup.model.show(.popup, true)
        let mouse = NSEvent.mouseLocation
        if let screen = (NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main)?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: screen.midX - Self.size.width / 2, y: screen.midY - Self.size.height / 2 + screen.height * 0.08))
        }
        panel.makeKeyAndOrderFront(nil)
        if let field = Self.textField(in: panel.contentView) { panel.makeFirstResponder(field) }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.panel, let key = Self.key(event, in: self.panel) else { return event }
            self.popup.handle(key)
            return nil
        }
    }

    private func close() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        panel.orderOut(nil)
        popup.model.show(.popup, false)
    }

    func windowDidResignKey(_ notification: Notification) { close() }

    private static func textField(in view: NSView?) -> NSTextField? {
        guard let view else { return nil }
        if let field = view as? NSTextField, field.isEditable { return field }
        return view.subviews.lazy.compactMap(textField).first
    }

    private static func key(_ event: NSEvent, in panel: NSPanel) -> PopupKey? {
        // Text that is still being put together, for example in Japanese, needs these keys.
        if let editor = panel.firstResponder as? NSTextView, editor.hasMarkedText() { return nil }
        let command = event.modifierFlags.contains(.command)
        switch event.keyCode {
        case 36, 76: return command ? .combine : .use
        case 48: return .tab
        case 53: return .close
        case 123: return .left
        case 124: return .right
        case 125: return .down
        case 126: return .up
        default:
            guard command else { return nil }
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "m": return .mute
            case "l": return .hearMic
            case "s": return .shareSound
            default: return nil
            }
        }
    }
}
