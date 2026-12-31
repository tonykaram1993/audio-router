import Foundation
import Testing
@testable import RouterCore

private let tap = RouterDevices.outputTap, feed = RouterDevices.micFeed

@MainActor @Suite struct Launching {
    @Test func changesNothingOnTheMac() {
        for output in ["speakers", "monitor", "buds", RouterDevices.output, "someone else's"] {
            let desk = Desk(output: output, input: "phone")
            #expect(desk.system.macCommands.isEmpty)
        }
    }

    @Test func doesNotAskForTheMicrophone() {
        #expect(Desk(access: .notAsked).system.commands.isEmpty)
    }

    @Test func followsWhatMacOSUses() {
        var choices = Choices()
        choices.outputs = ["jack"]
        let desk = Desk(output: "speakers", choices: choices)
        #expect(desk.outputs == ["speakers"])
    }

    @Test func picksUpWhereItStopped() {
        let first = Desk()
        first.model.combine(.monitor)
        #expect(first.system.mac.defaultOutput == RouterDevices.output)
        first.model.quit()
        #expect(first.system.finished)
        #expect(first.system.mac.defaultOutput == "speakers")

        let second = Desk(choices: first.store.choices)
        #expect(second.outputs == ["speakers", "monitor"])
        #expect(second.system.mac.defaultOutput == RouterDevices.output)
        #expect(second.store.choices.handedBack.isEmpty)

        // Not when the user chose something else in the meantime.
        let other = Desk(output: "jack", choices: first.store.choices)
        #expect(other.outputs == ["jack"])
        #expect(other.system.macCommands.isEmpty)
    }

    @Test func quittingLeavesRealDevicesAlone() {
        let desk = Desk()
        desk.model.quit()
        #expect(desk.system.macCommands.isEmpty && desk.system.finished)
    }
}

@MainActor @Suite struct Outputs {
    @Test func aDeviceWithItsOwnVolumeSkipsTheRouter() {
        let desk = Desk()
        for device in [Device.jack, .buds, .tv, .speakers] {
            desk.model.use(device, .output)
            #expect(desk.system.mac.defaultOutput == device.id)
            #expect(desk.outputs == [device.id])
        }
    }

    @Test func combinesWiredOutputs() {
        let desk = Desk()
        desk.model.combine(.monitor)
        desk.model.combine(.jack)
        #expect(desk.outputs == ["speakers", "monitor", "jack"])
        #expect(desk.system.mac.defaultOutput == RouterDevices.output)
        #expect(desk.system.routes.isEmpty)     // Nothing plays yet, so no device is kept awake.

        desk.mac { $0.routerOutputInUse = true }
        #expect(Set(desk.system.routes.map(\.destination)) == ["speakers", "monitor", "jack"])
        #expect(desk.system.routes.allSatisfy { $0.source == tap && $0.gain == 1 })

        desk.model.combine(.speakers)
        desk.model.combine(.monitor)
        #expect(desk.outputs == ["jack"])
        #expect(desk.system.mac.defaultOutput == "jack")
        desk.model.combine(.jack)               // The last one stays.
        #expect(desk.outputs == ["jack"])
    }

    @Test func bluetoothAndAirPlayPlayAlone() {
        for alone in [Device.buds, .tv] {
            let desk = Desk()
            desk.model.combine(alone)
            #expect(desk.outputs == ["speakers"])
            #expect(desk.model.notice?.text.contains(alone.name) == true)
            desk.model.use(alone, .output)
            #expect(desk.model.notice == nil)
            desk.model.combine(.speakers)
            #expect(desk.outputs == [alone.id])
            #expect(desk.system.mac.defaultOutput == alone.id)
        }
    }

    @Test func worksWithoutTheDriver() {
        let desk = Desk(driver: false)
        desk.model.combine(.jack)
        #expect(desk.outputs == ["speakers"] && desk.model.notice != nil)
        desk.model.use(.monitor, .output)
        #expect(desk.system.mac.defaultOutput == "monitor")
        #expect(!desk.model.canChangeVolume(.monitor, .output) && !desk.model.canMute(.monitor, .output))
        desk.model.setVolume(0.2, .monitor, .output)
        #expect(desk.model.volume(.monitor, .output) == 1)
        desk.model.use(.jack, .output)
        desk.model.setVolume(0.2, .jack, .output)
        #expect(desk.system.mac.devices.first { $0.id == "jack" }?.output?.volume == 0.2)
    }

    @Test func combiningAsksForThePermissionFirst() {
        let desk = Desk(access: .notAsked)
        desk.model.combine(.jack)
        #expect(desk.system.commands.contains(.askForMicrophone))
        #expect(!desk.system.commands.contains(.setDefault(.output, RouterDevices.output)))
        desk.system.publish()       // The user allows it.
        #expect(desk.system.mac.defaultOutput == RouterDevices.output)
    }

    @Test func aDeniedPermissionNeverMeansSilence() {
        let desk = Desk(access: .notAsked)
        desk.system.allowsMicrophone = false
        desk.model.combine(.jack)
        desk.system.publish()
        #expect(desk.model.notice?.action == .openMicrophoneSettings)
        #expect(desk.outputs == ["speakers"])
        #expect(desk.system.mac.defaultOutput == "speakers")
    }

    @Test func delaysApplyToCombinedOutputsOnly() {
        let desk = Desk()
        desk.model.combine(.monitor)
        desk.mac { $0.routerOutputInUse = true }
        desk.model.setDelay(0.03, .monitor)
        #expect(desk.route(tap, "monitor")?.delay == 0.03)
        desk.model.setDelay(99, .monitor)
        #expect(desk.route(tap, "monitor")?.delay == RouterModel.longestDelay)
        desk.model.use(.monitor, .output)
        #expect(desk.route(tap, "monitor")?.delay == 0)
    }
}

@MainActor @Suite struct Volumes {
    @Test func theVolumeKeysMoveAMonitorsSlider() {
        let desk = Desk()
        desk.model.use(.monitor, .output)
        #expect(desk.system.mac.defaultOutput == RouterDevices.output)
        desk.mac { $0.routerOutputInUse = true }
        desk.model.setVolume(0.5, .monitor, .output)
        #expect(desk.system.mac.routerOutput.volume == 0.5)
        #expect(desk.route(tap, "monitor")?.gain == 0.25)
        desk.mac { $0.routerOutput.volume = 0.25 }          // The volume keys.
        #expect(desk.route(tap, "monitor")?.gain == 0.0625)
        #expect(desk.model.volume(.monitor, .output) == 0.25)
        desk.mac { $0.routerOutput.muted = true }
        #expect(desk.model.isMuted(.monitor, .output) && desk.route(tap, "monitor")?.gain == 0)
        desk.model.setVolume(0.3, .monitor, .output)
        #expect(!desk.system.mac.routerOutput.muted)
    }

    @Test func aMonitorKeepsItsLevelWhenCombined() {
        let desk = Desk()
        desk.model.use(.monitor, .output)
        desk.mac { $0.routerOutputInUse = true }
        desk.model.setVolume(0.5, .monitor, .output)
        #expect(desk.model.mainVolume == nil)
        desk.model.combine(.speakers)
        #expect(desk.system.mac.routerOutput.volume == 1)
        #expect(desk.route(tap, "monitor")?.gain == 0.25)
        #expect(desk.route(tap, "speakers")?.gain == 1)

        desk.model.setMainVolume(0.4)
        #expect(desk.route(tap, "monitor")!.gain == 0.25 * RouterModel.gain(0.4))
        desk.model.setVolume(0.8, .speakers, .output)
        desk.model.combine(.jack)
        #expect(desk.model.mainVolume == 0.4)               // Adding one more keeps the main level.
        desk.model.use(.monitor, .output)
        #expect(desk.system.mac.routerOutput.volume == 0.5)
        #expect(desk.route(tap, "monitor")?.gain == 0.25)
    }

    @Test func olderSnapshotsDoNotMoveASliderBack() {
        let desk = Desk()
        let before = desk.system.mac
        desk.model.setVolume(0.9, .speakers, .output)
        desk.system.onChange?(before)
        #expect(desk.model.volume(desk.model.device("speakers")!, .output) == 0.9)
    }

    @Test func movingASliderEndsMute() {
        let desk = Desk()
        desk.model.setMuted(true, .speakers, .output)
        let muted = desk.model.device("speakers")!
        #expect(desk.model.isMuted(muted, .output))
        desk.model.setVolume(0.3, muted, .output)
        #expect(desk.system.mac.devices[0].output == Device.Side(volume: 0.3, muted: false))
    }

    @Test func volumesStayInRange() {
        let desk = Desk()
        desk.model.setVolume(7, .speakers, .output)
        #expect(desk.system.mac.devices[0].output?.volume == 1)
        desk.model.setVolume(-7, .speakers, .output)
        #expect(desk.system.mac.devices[0].output?.volume == 0)
    }
}

@MainActor @Suite struct Microphones {
    @Test func aMicrophoneWithoutALevelUsesRouterMic() {
        let desk = Desk()
        desk.model.use(.phone, .input)
        #expect(desk.system.mac.defaultInput == RouterDevices.mic)
        #expect(desk.system.routes.isEmpty)
        desk.mac { $0.routerMicInUse = true }
        desk.model.setVolume(0.5, .phone, .input)
        #expect(desk.route("phone", feed)?.gain == 0.25)
        desk.model.setMuted(true, .phone, .input)
        #expect(desk.route("phone", feed)?.gain == 0)
        desk.model.use(.mic, .input)
        #expect(desk.system.mac.defaultInput == "mic")
        #expect(desk.route("mic", feed)?.gain == 1)         // A call on Router Mic goes on.
    }

    @Test func neverClaimsAMuteThatIsNotThere() {
        var choices = Choices()
        choices.muted = [Choices.key(.input, "phone")]
        #expect(!Desk(input: "phone", driver: false, choices: choices).model.isMuted(.phone, .input))
        #expect(!Desk(input: "phone", access: .denied, choices: choices).model.isMuted(.phone, .input))
    }

    @Test func mutingAMicrophoneThatAppsReadDirectlyMovesThemToRouterMic() {
        let desk = Desk(input: "phone")
        desk.model.setMuted(true, .phone, .input)
        #expect(desk.system.mac.defaultInput == RouterDevices.mic)
        #expect(desk.model.isMuted(.phone, .input))
    }

    @Test func aBluetoothMicrophoneNeedsAYes() {
        let desk = Desk()
        desk.model.use(.budsMic, .input)
        #expect(desk.inputs == ["mic"])
        #expect(desk.model.notice?.action == .useBluetoothMic("budsMic"))
        desk.model.confirmNotice()
        #expect(desk.inputs == ["budsMic"] && desk.system.mac.defaultInput == "budsMic")
    }
}

@MainActor @Suite struct HearingTheMicrophone {
    @Test func playsInHeadphonesRightAway() {
        let desk = Desk(output: "buds")
        #expect(!desk.model.hearsMic)
        desk.model.toggleHearMic()
        let route = desk.route("mic", "buds")
        #expect(route?.guarded == true && route!.gain > 0)
        desk.model.toggleHearMic()
        #expect(desk.system.routes.isEmpty)
    }

    @Test func worksWithoutTheDriver() {
        let desk = Desk(output: "buds", driver: false)
        desk.model.toggleHearMic()
        #expect(desk.route("mic", "buds") != nil)
    }

    @Test func aSpeakerNeedsAYes() {
        let desk = Desk()
        desk.model.toggleHearMic()
        #expect(!desk.model.hearsMic && desk.system.routes.isEmpty)
        desk.model.confirmNotice()
        #expect(desk.route("mic", "speakers") != nil)
    }

    @Test func stopsWhenTheSoundMovesToASpeaker() {
        let desk = Desk(output: "buds")
        desk.model.toggleHearMic()
        desk.mac {
            $0.devices.removeAll { $0.id == "buds" }
            $0.defaultOutput = "speakers"
        }
        #expect(!desk.model.hearsMic && desk.system.routes.isEmpty && desk.model.notice != nil)
    }

    @Test func stopsAfterAHowl() {
        let desk = Desk(output: "buds")
        desk.model.toggleHearMic()
        desk.mac { $0.howled = true }
        #expect(!desk.model.hearsMic && desk.system.routes.isEmpty && desk.model.notice != nil)
    }

    @Test func canUseAnotherOutput() {
        let desk = Desk()
        desk.model.setMonitorOutput(.jack)
        desk.model.toggleHearMic()
        #expect(desk.route("mic", "jack") != nil)
        #expect(desk.outputs == ["speakers"])
    }

    @Test func asksForThePermission() {
        let desk = Desk(output: "buds", access: .notAsked)
        desk.model.toggleHearMic()
        #expect(desk.system.commands == [.askForMicrophone])
        desk.system.publish()
        #expect(desk.route("mic", "buds") != nil)

        let denied = Desk(output: "buds", access: .notAsked)
        denied.system.allowsMicrophone = false
        denied.model.toggleHearMic()
        denied.system.publish()
        #expect(!denied.model.hearsMic && denied.model.notice?.action == .openMicrophoneSettings)
    }
}

@MainActor @Suite struct SharingSound {
    @Test func othersHearTheMacAndTheMicrophone() {
        let desk = Desk()
        desk.mac { $0.routerOutputInUse = true; $0.routerMicInUse = true }
        #expect(!desk.model.sharesSound && desk.route(tap, feed) == nil)
        desk.model.toggleShareSound()
        #expect(desk.system.mac.defaultOutput == RouterDevices.output && desk.system.mac.defaultInput == RouterDevices.mic)
        #expect(desk.route(tap, feed) != nil && desk.route("mic", feed) != nil && desk.route(tap, "speakers")?.gain == 1)

        // Quieter speakers do not make it quieter for the others.
        let shared = desk.route(tap, feed)
        desk.mac { $0.routerOutput.muted = true }
        #expect(desk.route(tap, "speakers")?.gain == 0 && desk.route(tap, feed) == shared)

        desk.model.toggleShareSound()
        #expect(desk.route(tap, feed) == nil)
        #expect(desk.system.mac.defaultOutput == "speakers" && desk.system.mac.defaultInput == "mic")
    }

    @Test func worksWithBluetoothAndFollowsAChoiceInMacOS() {
        let desk = Desk(output: "buds")
        desk.mac { $0.routerOutputInUse = true; $0.routerMicInUse = true }
        desk.model.toggleShareSound()
        #expect(desk.route(tap, "buds") != nil)
        desk.mac { $0.defaultOutput = "jack" }
        #expect(desk.outputs == ["jack"] && desk.route(tap, "jack") != nil && desk.route(tap, feed) != nil)
        #expect(desk.system.mac.defaultOutput == RouterDevices.output)
    }

    @Test func needsTheDriver() {
        let desk = Desk(driver: false)
        desk.model.toggleShareSound()
        #expect(!desk.model.sharesSound && desk.model.notice != nil && desk.system.commands.isEmpty)
        let gone = Desk()
        gone.model.toggleShareSound()
        gone.mac { $0.driverInstalled = false; $0.defaultOutput = "speakers"; $0.defaultInput = "mic" }
        #expect(!gone.model.sharesSound)
    }

    @Test func isOffAfterALaunch() {
        let desk = Desk()
        desk.model.toggleShareSound()
        desk.model.quit()
        #expect(desk.system.mac.defaultOutput == "speakers" && desk.system.mac.defaultInput == "mic")
        let next = Desk(choices: desk.store.choices)
        #expect(!next.model.sharesSound && next.system.macCommands.isEmpty)
    }
}

@MainActor @Suite struct ComingAndGoing {
    @Test func aCombinedOutputIsUnpluggedAndComesBack() {
        let desk = Desk()
        desk.model.combine(.jack)
        desk.mac { $0.devices.removeAll { $0.id == "jack" } }
        #expect(desk.system.mac.defaultOutput == "speakers")
        desk.mac { $0.devices.append(.jack) }
        #expect(desk.outputs == ["speakers", "jack"])
        #expect(desk.system.mac.defaultOutput == RouterDevices.output)
    }

    @Test func headphonesDisconnectAndComeBack() {
        let desk = Desk()
        desk.model.use(.buds, .output)
        desk.mac {
            $0.devices.removeAll { $0.id == "buds" }
            $0.defaultOutput = "jack"       // What macOS picks.
        }
        #expect(desk.outputs == ["jack"] && desk.system.mac.defaultOutput == "jack")
        desk.mac { $0.devices.append(.buds) }
        #expect(desk.system.mac.defaultOutput == "buds")
    }

    @Test func aNewDeviceThatMacOSSwitchesToIsFollowed() {
        let desk = Desk(devices: [.speakers, .monitor, .mic])
        desk.model.combine(.monitor)
        desk.mac {
            $0.devices.append(.buds)
            $0.defaultOutput = "buds"
        }
        #expect(desk.outputs == ["buds"] && desk.system.mac.defaultOutput == "buds")
    }

    @Test func aChoiceInMacOSIsFollowed() {
        let desk = Desk()
        desk.model.combine(.monitor)
        let sent = desk.system.macCommands.count
        desk.mac { $0.defaultOutput = "jack"; $0.defaultInput = "phone" }
        #expect(desk.outputs == ["jack"] && desk.inputs == ["phone"])
        #expect(desk.system.macCommands.count == sent)
    }

    @Test func anotherAppsVirtualDeviceIsLeftAlone() {
        let desk = Desk()
        desk.mac { $0.defaultOutput = "someone else's" }
        desk.mac { $0.devices.removeAll { $0.id == "speakers" } }
        #expect(desk.system.macCommands.isEmpty)
    }

    @Test func noDevicesAtAll() {
        let desk = Desk(devices: [], output: "", input: "")
        desk.model.toggleHearMic()
        desk.model.combine(.speakers)
        desk.model.quit()
        #expect(desk.model.active(.output).isEmpty)
    }

    /// Thousands of random steps. Whatever happens, the rules below hold.
    @Test func randomSteps() {
        var random = SystemRandomNumberGenerator()
        let all: [Device] = [.speakers, .monitor, .jack, .buds, .tv, .mic, .phone, .budsMic]
        for _ in 0..<60 {
            let desk = Desk(driver: Bool.random(), access: [.granted, .notAsked, .denied].randomElement()!)
            desk.system.allowsMicrophone = Bool.random()
            var steps: [String] = []
            for _ in 0..<80 {
                let step = Int.random(in: 0..<12, using: &random)
                let device = all.randomElement()!, direction: Direction = device.output != nil ? .output : .input
                steps.append("\(step) \(device.id)")
                switch step {
                case 0, 1: desk.model.use(device, direction)
                case 2, 3: if direction == .output, desk.model.device(device.id) != nil { desk.model.combine(device) }
                case 4: if let now = desk.model.device(device.id) { desk.model.setVolume(.random(in: 0...1), now, direction) }
                case 5: if let now = desk.model.device(device.id) { desk.model.setMuted(.random(), now, direction) }
                case 6: desk.model.toggleHearMic()
                case 7: desk.model.confirmNotice()
                case 8: desk.mac { mac in
                    if mac.devices.contains(where: { $0.id == device.id }) {
                        mac.devices.removeAll { $0.id == device.id }
                        if mac[direction] == device.id { mac[direction] = mac.devices.first { $0[direction] != nil }?.id }
                    } else { mac.devices.append(device) }
                }
                case 9: desk.mac { $0.routerOutputInUse.toggle(); $0.routerMicInUse.toggle() }
                case 10: desk.model.toggleShareSound()
                default: desk.mac { if $0.devices.contains(where: { $0.id == device.id }) { $0[direction] = device.id } }
                }
                desk.system.publish()

                let outputs = desk.model.active(.output), present = Set(desk.system.mac.devices.map(\.id)).union(RouterDevices.all)
                #expect(outputs.count < 2 || !outputs.contains { $0.playsAlone }, "\(steps)")
                #expect(desk.system.routes.allSatisfy { present.contains($0.source) && present.contains($0.destination) }, "\(steps)")
                #expect(desk.system.routes.allSatisfy { $0.gain >= 0 && $0.gain <= 1 }, "\(steps)")
                // Nobody ends up on a Router device that cannot work.
                if !desk.system.mac.routerUsable {
                    #expect(!RouterDevices.all.contains(desk.system.mac.defaultOutput ?? "") && !RouterDevices.all.contains(desk.system.mac.defaultInput ?? ""), "\(steps)")
                    #expect(outputs.count < 2 || desk.system.mac.microphoneAccess == .notAsked, "\(steps)")
                }
                // What the app shows is what plays.
                if let first = outputs.first, desk.system.mac.defaultOutput != RouterDevices.output {
                    #expect(first.id == desk.system.mac.defaultOutput, "\(steps)")
                }
                #expect(desk.system.mac.routerOutputInUse == false || !desk.system.mac.routerUsable
                    || Set(desk.system.routes.filter { $0.source == tap && $0.destination != feed }.map(\.destination)) == Set(outputs.map(\.id)), "\(steps)")
                if !desk.model.sharesSound { #expect(desk.route(tap, feed) == nil, "\(steps)") }
                if !desk.model.hearsMic { #expect(!desk.system.routes.contains { $0.guarded }, "\(steps)") }
            }
        }
    }
}

@MainActor @Suite struct Popup {
    @Test func findsAndUsesADevice() {
        let desk = Desk()
        let popup = PopupModel(model: desk.model)
        var closed = 0
        popup.onClose = { closed += 1 }
        popup.open()
        #expect(popup.selected?.id == "speakers")
        popup.query = "DISP big"
        #expect(popup.rows.map(\.id) == ["monitor"])
        popup.handle(.use)
        #expect(desk.outputs == ["monitor"] && closed == 1)
        popup.query = "nothing like it"
        for key in [PopupKey.up, .down, .left, .right, .use, .combine, .mute] { popup.handle(key) }
        #expect(popup.selected == nil && closed == 1)
    }

    @Test func movesAroundWithTheKeyboard() {
        let desk = Desk()
        let popup = PopupModel(model: desk.model)
        popup.open()
        popup.handle(.up)
        #expect(popup.selected?.id == "tv")
        popup.handle(.down)
        popup.handle(.down)
        #expect(popup.selected?.id == "monitor")
        popup.handle(.combine)
        #expect(desk.outputs == ["speakers", "monitor"])
        popup.handle(.left)
        #expect(desk.model.volume(.monitor, .output) == 0.95)
        popup.handle(.mute)
        #expect(desk.model.isMuted(.monitor, .output))
        popup.handle(.tab)
        #expect(popup.direction == .input && popup.selected?.id == "mic")
    }

    @Test func returnAnswersAQuestion() {
        let desk = Desk()
        let popup = PopupModel(model: desk.model)
        var closed = false
        popup.onClose = { closed = true }
        popup.open()
        popup.handle(.hearMic)
        popup.handle(.close)
        #expect(!closed && !desk.model.hearsMic && desk.model.notice == nil)
        popup.handle(.hearMic)
        popup.handle(.use)
        #expect(!closed && desk.model.hearsMic)
        popup.handle(.close)
        #expect(closed)
    }
}

@MainActor @Suite struct Files {
    @Test func theDriverUsesTheSameUIDs() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let header = try String(contentsOf: root.appendingPathComponent("driver/AudioRouterDriver.h"), encoding: .utf8)
        let names = ["kRouterOutputUID": RouterDevices.output, "kRouterOutputTapUID": RouterDevices.outputTap, "kRouterMicUID": RouterDevices.mic, "kRouterMicFeedUID": RouterDevices.micFeed]
        for (name, uid) in names {
            let line = header.split(separator: "\n").first { $0.contains("\(name) ") }
            #expect(line?.hasSuffix("\"\(uid)\"") == true, "\(name)")
        }
    }

    @Test func choicesSurviveARoundTripAndOddFiles() throws {
        var choices = Choices()
        choices.outputs = ["a", "b"]
        choices.muted = ["output:a"]
        choices.monitorOutput = "c"
        #expect(try JSONDecoder().decode(Choices.self, from: JSONEncoder().encode(choices)) == choices)
        let odd = try JSONDecoder().decode(Choices.self, from: Data(#"{"outputs":["a"],"volumes":7}"#.utf8))
        #expect(odd.outputs == ["a"] && odd.volumes.isEmpty)
    }
}
