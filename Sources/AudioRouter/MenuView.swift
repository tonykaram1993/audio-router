import AppKit
import RouterCore
import SwiftUI

/// What opens from the menu bar icon.
struct MenuView: View {
    @ObservedObject var model: RouterModel
    let openSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let notice = model.notice { NoticeView(notice: notice, model: model) }
            section("Output", .output)
            if let volume = model.mainVolume {
                titled("Everything") {
                    LevelView(volume: volume, isMuted: model.isMainMuted, label: "Everything", setVolume: model.setMainVolume) {
                        model.setMainMuted(!model.isMainMuted)
                    }
                }
            }
            Divider()
            section("Microphone", .input)
            Divider()
            hearMic
            shareSound
            Divider()
            HStack {
                Button("Settings…", action: openSettings)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
            .buttonStyle(.plain).foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(width: 340)
    }

    private func section(_ title: String, _ direction: Direction) -> some View {
        titled(title) {
            let devices = model.devices(direction)
            if devices.isEmpty { Text("Nothing connected").font(.callout).foregroundStyle(.secondary) }
            ForEach(devices) { DeviceRow(device: $0, direction: direction, model: model) }
        }
    }

    private func titled(_ title: String, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            content()
        }
    }

    private var hearMic: some View {
        VStack(alignment: .leading, spacing: 8) {
            toggle("Hear my microphone", isOn: model.hearsMic, action: model.toggleHearMic)
            if model.hearsMic {
                Picker("On", selection: Binding(get: { model.choices.monitorOutput ?? "" }, set: { id in model.setMonitorOutput(model.device(id)) })) {
                    Text("Same as output").tag("")
                    ForEach(model.devices(.output)) { Text($0.name).tag($0.id) }
                }
                .controlSize(.small)
                LevelView(volume: model.choices.monitorVolume, isMuted: false, symbol: "ear", label: "Microphone in your ears", setVolume: model.setMonitorVolume)
            }
        }
    }

    private var shareSound: some View {
        VStack(alignment: .leading, spacing: 8) {
            toggle("Share the Mac's sound through Router Mic", isOn: model.sharesSound, action: model.toggleShareSound)
            if model.sharesSound {
                LevelView(volume: model.choices.shareVolume, isMuted: false, symbol: "person.wave.2.fill", label: "Shared sound", setVolume: model.setShareVolume)
            }
        }
    }

    private func toggle(_ title: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Toggle(isOn: Binding(get: { isOn }, set: { _ in action() })) {
            Text(title).frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch).controlSize(.mini)
    }
}

private struct DeviceRow: View {
    let device: Device
    let direction: Direction
    @ObservedObject var model: RouterModel

    var body: some View {
        let isActive = model.isActive(device, direction)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Button { model.use(device, direction) } label: {
                    HStack(spacing: 8) {
                        Image(systemName: device.symbol(direction))
                            .foregroundStyle(isActive ? Color.white : Color.secondary)
                            .frame(width: 26, height: 26)
                            .background(isActive ? Color.accentColor : Color.secondary.opacity(0.18), in: Circle())
                        VStack(alignment: .leading, spacing: 0) {
                            Text(device.name).lineLimit(1)
                            Text(device.detail(direction)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Use only \(device.name)")
                .accessibilityAddTraits(isActive ? .isSelected : [])
                if direction == .output, !device.playsAlone, !isActive || model.isCombined {
                    Button { model.combine(device) } label: {
                        Image(systemName: isActive ? "minus.circle" : "plus.circle").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(isActive ? "Stop playing on \(device.name)" : "Also play on \(device.name)")
                    .accessibilityLabel(isActive ? "Remove \(device.name)" : "Add \(device.name)")
                }
            }
            if model.canChangeVolume(device, direction) {
                LevelView(
                    volume: model.volume(device, direction), isMuted: model.isMuted(device, direction),
                    symbol: direction == .output ? "speaker.wave.2.fill" : "mic.fill",
                    mutedSymbol: direction == .output ? "speaker.slash.fill" : "mic.slash.fill",
                    label: device.name,
                    setVolume: { model.setVolume($0, device, direction) },
                    toggleMute: model.canMute(device, direction) ? { model.setMuted(!model.isMuted(device, direction), device, direction) } : nil)
                    .padding(.leading, 34)
                    .opacity(isActive ? 1 : 0.55)
            }
            if direction == .input, let gain = model.gain(device) {
                extra("Knob", "\(Int((gain * 100).rounded()))%", device, value: Binding(get: { Double(gain) }, set: { model.setGain(Float($0), device) }), in: 0...1)
                    .help("The gain on the microphone itself, which its own knob changes too")
                    .opacity(isActive ? 1 : 0.55)
            }
            if isActive, direction == .input {
                if model.levelNeedsPermission {
                    Button("Show level…", action: model.askToMeasure)
                        .buttonStyle(.link).font(.caption).padding(.leading, 34)
                        .help("macOS asks whether Audio Router may use the microphone")
                } else {
                    MicrophoneMeter(level: model.microphoneLevel).padding(.leading, 60)
                }
            }
            if isActive, direction == .output, model.isCombined {
                extra("Delay", "\(Int((model.delay(device) * 1000).rounded())) ms", device, value: Binding(get: { model.delay(device) }, set: { model.setDelay($0, device) }), in: 0...RouterModel.longestDelay)
            }
        }
    }

    private func extra(_ title: String, _ text: String, _ device: Device, value: Binding<Double>, in range: ClosedRange<Double>) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Slider(value: value, in: range).controlSize(.mini).accessibilityLabel("\(device.name) \(title.lowercased())")
            Text(text).font(.caption).monospacedDigit().foregroundStyle(.secondary).frame(width: 46, alignment: .trailing)
        }
        .padding(.leading, 34)
    }
}
