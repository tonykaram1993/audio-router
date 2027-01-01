import AppKit
import RouterCore
import SwiftUI

/// The keyboard popup in the middle of the screen: a text that says what to do, and under it
/// either the devices or what the text matches.
struct PopupView: View {
    static let width: CGFloat = 688
    private static let rowHeight: CGFloat = 38

    @ObservedObject var popup: PopupModel

    var body: some View {
        VStack(spacing: 0) {
            field
            Divider()
            if let notice = popup.model.notice {
                NoticeView(notice: notice, confirm: popup.confirmNotice, dismiss: popup.dismissNotice).padding([.horizontal, .top], 12)
            }
            if popup.isTyping { actions } else { devices }
        }
        .frame(width: Self.width)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(.primary.opacity(0.12)))
    }

    private var field: some View {
        HStack(spacing: 12) {
            Image(systemName: "magnifyingglass").font(.title3).foregroundStyle(.secondary)
            SearchField(text: $popup.query, placeholder: "Say it: “earbuds 40”, “mute mic”, “+ display”")
            if !popup.query.isEmpty {
                Button { popup.query = "" } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Clear")
            }
        }
        .padding(.horizontal, 20).frame(height: 54)
    }

    // MARK: Devices

    private var devices: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                column("Sound", .output)
                column("Microphone", .input)
            }
            .overlay { Rectangle().fill(.separator).frame(width: 1) }
            Divider()
            HStack(spacing: 26) {
                toggle("Hear my microphone", "⌘L", isOn: popup.model.hearsMic, action: { popup.handle(.hearMic) })
                toggle("Share the Mac's sound", "⌘S", isOn: popup.model.sharesSound, action: { popup.handle(.shareSound) })
                Spacer()
            }
            .padding(.horizontal, 18).frame(height: 42)
        }
    }

    private func column(_ title: String, _ direction: Direction) -> some View {
        let model = popup.model, active = model.active(direction), others = popup.rows(direction).dropFirst(active.count)
        let selected = popup.direction == direction ? popup.selected?.id : nil
        return VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline).foregroundStyle(popup.direction == direction ? .primary : .secondary).padding(.horizontal, 6)
            ForEach(active) { card($0, direction, isSelected: $0.id == selected) }
            if active.isEmpty {
                Text("Nothing connected").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 30)
            }
            if !others.isEmpty {
                Text("Switch to").font(.caption).foregroundStyle(.secondary).padding(.horizontal, 6).padding(.top, 2)
                // Shorter when several outputs in use already take up the room.
                list(Array(others), selected: selected, longest: max(3, 7 - active.count)) { row($0, direction, isSelected: $0.id == selected) }
            }
        }
        .padding(12)
        .frame(width: Self.width / 2)
    }

    /// A device in use, with its volume.
    private func card(_ device: Device, _ direction: Direction, isSelected: Bool) -> some View {
        let model = popup.model
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                DeviceIcon(symbol: device.symbol(direction), isActive: true, size: 34)
                VStack(alignment: .leading, spacing: 1) {
                    Text(device.name).fontWeight(.semibold).lineLimit(1)
                    Text(device.detail(direction)).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if direction == .output, model.isCombined {
                    textButton("Stop", help: "Stop playing on \(device.name) (⌘↩)") { popup.combine(device) }
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { if model.active(direction).count > 1 { popup.select(device, direction) } else { popup.use(device, direction) } }
            if model.canChangeVolume(device, direction) {
                LevelView(
                    volume: model.volume(device, direction), isMuted: model.isMuted(device, direction),
                    symbol: direction == .output ? "speaker.wave.2.fill" : "mic.fill",
                    mutedSymbol: direction == .output ? "speaker.slash.fill" : "mic.slash.fill",
                    label: device.name,
                    setVolume: {
                        popup.select(device, direction)
                        model.setVolume($0, device, direction)
                    },
                    toggleMute: model.canMute(device, direction) ? { model.setMuted(!model.isMuted(device, direction), device, direction) } : nil)
            } else {
                Text("No volume control").font(.caption).foregroundStyle(.secondary)
            }
            if direction == .input {
                if model.levelNeedsPermission {
                    Button("Show level…", action: model.askToMeasure).buttonStyle(.link).font(.caption).padding(.leading, 26)
                        .help("macOS asks whether Audio Router may use the microphone")
                } else {
                    MicrophoneMeter(level: model.microphoneLevel).padding(.leading, 26)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(isSelected ? Color.accentColor : .primary.opacity(0.1), lineWidth: isSelected ? 2 : 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(device.name), in use")
    }

    /// A device to switch to.
    private func row(_ device: Device, _ direction: Direction, isSelected: Bool) -> some View {
        let model = popup.model
        return HStack(spacing: 9) {
            Button { popup.use(device, direction) } label: {
                HStack(spacing: 9) {
                    DeviceIcon(symbol: device.symbol(direction), isActive: false)
                    Text(device.name).lineLimit(1)
                    Text(device.kind.title).font(.caption).foregroundStyle(.secondary).fixedSize()
                    Spacer(minLength: 0)
                    if model.isMuted(device, direction) {
                        Image(systemName: direction == .output ? "speaker.slash.fill" : "mic.slash.fill").font(.caption).foregroundStyle(.red)
                            .accessibilityLabel("Muted")
                    }
                    // What ← → change.
                    if isSelected, model.canChangeVolume(device, direction) {
                        Text("\(Int((model.volume(device, direction) * 100).rounded()))%").font(.caption).monospacedDigit().foregroundStyle(.secondary).fixedSize()
                    }
                }
                .frame(maxHeight: .infinity).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(direction == .output ? "Play only on \(device.name)" : "Use \(device.name)")
            if direction == .output, !(model.active(.output) + [device]).contains(where: \.playsAlone) {
                textButton("Add", symbol: "plus", help: "Also play on \(device.name) (⌘↩)") { popup.combine(device) }
            }
        }
        .padding(.horizontal, 8).frame(height: Self.rowHeight)
        .modifier(Highlight(color: isSelected ? .primary.opacity(0.12) : nil))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func textButton(_ title: String, symbol: String? = nil, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let symbol { Image(systemName: symbol) }
                Text(title)
            }
            .font(.caption.weight(.medium)).foregroundStyle(Color.accentColor).padding(6).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(help).accessibilityLabel(help)
    }

    private func toggle(_ title: String, _ keys: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Toggle(title, isOn: Binding(get: { isOn }, set: { _ in action() })).toggleStyle(.switch).controlSize(.mini).labelsHidden()
            Text(title).onTapGesture(perform: action).accessibilityHidden(true)
        }
        .help("\(title) (\(keys))")
    }

    // MARK: Actions

    @ViewBuilder private var actions: some View {
        let actions = popup.actions, marked = popup.marked(in: actions)?.id
        if actions.isEmpty {
            Text("Nothing matches “\(popup.query)”. Try a device name, a number or “mute”.")
                .foregroundStyle(.secondary).lineLimit(2).frame(maxWidth: .infinity).padding(28)
        } else {
            list(actions, selected: marked, longest: 9) { row($0, isMarked: $0.id == marked) }.padding(8)
        }
    }

    private func row(_ action: PopupAction, isMarked: Bool) -> some View {
        Button { popup.run(action) } label: {
            HStack(spacing: 11) {
                Image(systemName: action.symbol).frame(width: 22).foregroundStyle(isMarked ? Color.white : .secondary)
                (Text(action.start) + Text(action.device?.name ?? "").bold() + Text(action.end)).lineLimit(1)
                Spacer(minLength: 0)
                Text(isMarked ? "↩" : action.detail).font(.caption).foregroundStyle(isMarked ? Color.white : .secondary).lineLimit(1).fixedSize()
            }
            .foregroundStyle(isMarked ? Color.white : .primary)
            .padding(.horizontal, 10).frame(height: Self.rowHeight).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(Highlight(color: isMarked ? .accentColor : nil))
        .accessibilityAddTraits(isMarked ? .isSelected : [])
    }

    // MARK: Lists

    /// As high as its rows, up to a length from which it scrolls and shows half a row, so that
    /// one can see that there is more.
    private func list<Item: Identifiable>(_ items: [Item], selected: Item.ID?, longest: Int, @ViewBuilder row: @escaping (Item) -> some View) -> some View {
        let rows = items.count > longest ? CGFloat(longest) - 0.5 : CGFloat(items.count)
        return ScrollViewReader { scroll in
            ScrollView {
                VStack(spacing: 0) { ForEach(items) { row($0).id($0.id) } }
            }
            .frame(height: rows * Self.rowHeight)
            .onChange(of: selected) { _, id in
                // Back to the top once the selected device is in use, and no longer in the list.
                if let id { scroll.scrollTo(items.contains { $0.id == id } ? id : items[0].id) }
            }
        }
    }
}

/// The background of a row that is selected or under the mouse.
private struct Highlight: ViewModifier {
    final class Hover: ObservableObject { @Published var isOver = false }

    let color: Color?
    @StateObject private var hover = Hover()

    func body(content: Content) -> some View {
        content
            .background(color ?? .primary.opacity(hover.isOver ? 0.06 : 0), in: RoundedRectangle(cornerRadius: 9))
            .onHover { hover.isOver = $0 }
    }
}

private extension PopupAction {
    var symbol: String {
        switch kind {
        case .setMuted(let muted):
            direction == .output ? (muted ? "speaker.slash.fill" : "speaker.wave.2.fill") : (muted ? "mic.slash.fill" : "mic.fill")
        case .hearMic: "ear"
        case .shareSound: "person.wave.2.fill"
        default: device?.symbol(direction) ?? "questionmark"
        }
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
    private let popup: PopupModel
    private let panel: NSPanel
    private var monitor: Any?
    /// Where the popup hangs from. Its height follows what is in it.
    private var top = NSPoint.zero
    private var bottom: CGFloat = 0

    init(model: RouterModel) {
        popup = PopupModel(model: model)
        panel = PopupPanel(contentRect: NSRect(x: 0, y: 0, width: PopupView.width, height: 400), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        super.init()
        let content = PopupView(popup: popup)
            .fixedSize()
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { [weak self] in self?.resize(to: $0) }
            .frame(maxHeight: .infinity, alignment: .top)
        let hosting = NSHostingView(rootView: content)
        hosting.sizingOptions = []
        panel.contentView = hosting
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.allowsToolTipsWhenApplicationIsInactive = true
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
            top = NSPoint(x: screen.midX - PopupView.width / 2, y: screen.maxY - screen.height * 0.2)
            bottom = screen.minY
        }
        resize(to: panel.frame.height)
        panel.makeKeyAndOrderFront(nil)
        if let field = Self.textField(in: panel.contentView) { panel.makeFirstResponder(field) }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.panel, let key = Self.key(event, in: self.panel) else { return event }
            return self.popup.handle(key) ? nil : event
        }
    }

    private func resize(to height: CGFloat) {
        panel.setFrame(NSRect(x: top.x, y: max(top.y - height, bottom), width: PopupView.width, height: height), display: true)
        panel.invalidateShadow()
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
