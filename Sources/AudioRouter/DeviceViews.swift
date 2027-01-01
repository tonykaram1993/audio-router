import RouterCore
import SwiftUI

extension Device {
    func symbol(_ direction: Direction) -> String {
        if direction == .input {
            switch kind {
            case .phone: return "iphone"
            case .bluetooth: return "airpods.pro"
            default: return "mic.fill"
            }
        }
        if isHeadphones { return "headphones" }
        switch kind {
        case .builtIn: return "hifispeaker.fill"
        case .display: return "display"
        case .bluetooth: return "airpods.pro"
        case .airPlay: return "airplay.audio"
        case .usb, .phone, .other: return "cable.connector"
        }
    }

    func detail(_ direction: Direction) -> String {
        direction == .output && playsAlone ? "\(kind.title) · plays alone" : kind.title
    }
}

/// The round icon of a device, blue while it is in use.
struct DeviceIcon: View {
    let symbol: String
    let isActive: Bool
    var size: CGFloat = 26

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size / 2))
            .foregroundStyle(isActive ? Color.white : Color.secondary)
            .frame(width: size, height: size)
            .background(isActive ? Color.accentColor : Color.secondary.opacity(0.18), in: Circle())
    }
}

/// A mute button, a slider and the level.
struct LevelView: View {
    let volume: Float
    let isMuted: Bool
    var symbol = "speaker.wave.2.fill"
    var mutedSymbol = "speaker.slash.fill"
    let label: String
    let setVolume: (Float) -> Void
    var toggleMute: (() -> Void)?

    var body: some View {
        HStack(spacing: 8) {
            Button { toggleMute?() } label: {
                Image(systemName: isMuted ? mutedSymbol : symbol)
                    .foregroundStyle(isMuted ? Color.red : Color.secondary)
                    .frame(width: 18)
            }
            .buttonStyle(.plain)
            .disabled(toggleMute == nil)
            .accessibilityLabel(isMuted ? "Unmute \(label)" : "Mute \(label)")
            Slider(value: Binding(get: { volume }, set: setVolume), in: 0...1)
                .controlSize(.small)
                .accessibilityLabel("\(label) volume")
            Text("\(Int((volume * 100).rounded()))%")
                .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                .frame(width: 34, alignment: .trailing)
        }
        .opacity(isMuted ? 0.6 : 1)
    }
}

/// How loud the microphone is, in red while it is at its limit.
struct MicrophoneMeter: View {
    @ObservedObject var level: MicrophoneLevel

    var body: some View {
        if let value = level.level {
            HStack(spacing: 8) {
                GeometryReader { space in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.secondary.opacity(0.2))
                        Capsule().fill(Self.color(value, isMaxed: level.isMaxed)).frame(width: space.size.width * CGFloat(value))
                    }
                }
                .frame(height: 5)
                Text(level.isMaxed ? "Max" : "").font(.caption.weight(.semibold)).foregroundStyle(.red)
                    .frame(width: 34, alignment: .trailing)
            }
            .help(level.isMaxed ? "The microphone is at its limit, so you sound distorted. Turn it down." : "How loud your microphone is")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Microphone level")
            .accessibilityValue(level.isMaxed ? "At its limit" : "\(Int((value * 100).rounded())) percent")
        }
    }

    static func color(_ value: Float, isMaxed: Bool) -> Color {
        // -12 and -3 dB.
        isMaxed ? .red : value > 0.95 ? .orange : value > 0.8 ? .yellow : .green
    }
}

struct NoticeView: View {
    let notice: Notice
    let confirm: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "info.circle.fill").foregroundStyle(.orange)
            Text(notice.text).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if let title = notice.actionTitle {
                Button(title, action: confirm).controlSize(.small)
            }
            Button(action: dismiss) { Image(systemName: "xmark") }
                .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Dismiss")
        }
        .padding(10)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }
}
