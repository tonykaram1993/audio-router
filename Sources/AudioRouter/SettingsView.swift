import AppKit
import RouterCore
import ServiceManagement
import SwiftUI

@MainActor
final class AppSettings: ObservableObject {
    @Published private(set) var shortcut: Shortcut
    @Published private(set) var isRecording = false
    @Published var shortcutWorks = true
    @Published private(set) var loginProblem: String?
    var onShortcutChange: () -> Void = {}
    private var monitor: Any?

    init() {
        shortcut = UserDefaults.standard.data(forKey: "shortcut").flatMap { try? JSONDecoder().decode(Shortcut.self, from: $0) } ?? .standard
    }

    func use(_ shortcut: Shortcut) {
        self.shortcut = shortcut
        UserDefaults.standard.set(try? JSONEncoder().encode(shortcut), forKey: "shortcut")
        onShortcutChange()
    }

    func toggleRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        isRecording.toggle()
        guard isRecording else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if let shortcut = Shortcut(event) {
                self.toggleRecording()
                self.use(shortcut)
            } else if event.keyCode == 53 {     // Esc
                self.toggleRecording()
            } else {
                NSSound.beep()
            }
            return nil
        }
    }

    var opensAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            objectWillChange.send()
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                loginProblem = nil
            } catch {
                loginProblem = error.localizedDescription
            }
        }
    }
}

struct SettingsView: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var model: RouterModel

    var body: some View {
        Form {
            LabeledContent("Shortcut") {
                HStack {
                    Button(settings.isRecording ? "Type a shortcut…" : settings.shortcut.title) { settings.toggleRecording() }
                    if settings.shortcut != .standard {
                        Button("Reset") { settings.use(.standard) }
                    }
                }
            }
            if !settings.shortcutWorks {
                note("Another app already uses this shortcut. Choose a different one.")
            }
            Toggle("Open at login", isOn: Binding(get: { settings.opensAtLogin }, set: { settings.opensAtLogin = $0 }))
            if let problem = settings.loginProblem { note(problem) }
            LabeledContent("Router driver", value: model.snapshot.driverInstalled ? "Installed" : "Not installed")
            if !model.snapshot.driverInstalled {
                note("Combined outputs, sharing sound, Router Mic and the volume of devices without a volume control need it. Run scripts/install-driver.sh to install it.")
            }
            LabeledContent("Microphone permission", value: permission)
        }
        .formStyle(.grouped)
        .frame(width: 440)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var permission: String {
        switch model.snapshot.microphoneAccess {
        case .granted: "Allowed"
        case .denied: "Not allowed"
        case .notAsked: "Asked for when needed"
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
