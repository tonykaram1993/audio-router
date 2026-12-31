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

struct NoticeView: View {
    let notice: Notice
    @ObservedObject var model: RouterModel

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "info.circle.fill").foregroundStyle(.orange)
            Text(notice.text).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if let title = notice.actionTitle {
                Button(title) { model.confirmNotice() }.controlSize(.small)
            }
            Button { model.dismissNotice() } label: { Image(systemName: "xmark") }
                .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Dismiss")
        }
        .padding(10)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }
}
