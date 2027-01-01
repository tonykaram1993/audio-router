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

    @Test func anOutputThatIgnoresItsVolumeGetsItFromTheApp() {
        let desk = Desk(output: "jack")
        let jack = { desk.model.device("jack")! }
        #expect(desk.model.outputsWithVolume.map(\.id) == ["speakers", "jack"])
        desk.model.setIgnoresVolume(true, jack())
        #expect(desk.model.volume(jack(), .output) == 0.6)      // The slider stays where it was.
        #expect(desk.system.mac.defaultOutput == RouterDevices.output)
        desk.mac { $0.routerOutputInUse = true }
        desk.model.setVolume(0.5, jack(), .output)
        #expect(desk.route(tap, "jack")?.gain == 0.25)
        #expect(desk.system.mac.devices.first { $0.id == "jack" }?.output?.volume == 0.6)
        desk.model.combine(.speakers)
        #expect(desk.route(tap, "jack")?.gain == 0.25 && desk.route(tap, "speakers")?.gain == 1)
        desk.model.use(jack(), .output)
        #expect(desk.model.outputsWithVolume.map(\.id) == ["speakers", "jack"])

        desk.model.quit()
        let next = Desk(output: "jack", choices: desk.store.choices)
        #expect(next.model.volume(next.model.device("jack")!, .output) == 0.5)
        #expect(next.system.mac.defaultOutput == RouterDevices.output)

        next.model.setIgnoresVolume(false, next.model.device("jack")!)
        #expect(next.system.mac.defaultOutput == "jack")
        #expect(next.system.mac.devices.first { $0.id == "jack" }?.output == Device.Side(volume: 0.5))
        next.system.publish()
        #expect(next.model.volume(next.model.device("jack")!, .output) == 0.5)
    }

    @Test func aMuteMovesAlongWithTheVolume() {
        let desk = Desk(output: "jack")
        desk.model.setMuted(true, .jack, .output)
        desk.model.setIgnoresVolume(true, desk.model.device("jack")!)
        #expect(desk.model.isMuted(desk.model.device("jack")!, .output))
        #expect(desk.system.mac.devices.first { $0.id == "jack" }?.output?.muted == false)
        desk.model.setIgnoresVolume(false, desk.model.device("jack")!)
        #expect(desk.system.mac.devices.first { $0.id == "jack" }?.output?.muted == true)
    }

    @Test func withoutTheDriverAnOutputKeepsItsOwnVolume() {
        var choices = Choices()
        choices.ignoresVolume = ["jack"]
        let desk = Desk(output: "jack", driver: false, choices: choices)
        #expect(desk.model.volume(desk.model.device("jack")!, .output) == 0.6)
        desk.model.setIgnoresVolume(false, .jack)
        #expect(desk.store.choices.ignoresVolume == ["jack"])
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

@MainActor @Suite struct TheLevelOfTheMicrophone {
    @Test func isMeasuredOnlyWhileSomeoneLooks() {
        let desk = Desk()
        #expect(desk.system.measured == nil && !desk.system.isWatched)
        desk.model.show(.menu, true)
        desk.model.show(.popup, true)
        #expect(desk.system.measured == "mic" && desk.system.isWatched)
        desk.system.onPeak?(0.1)
        #expect(desk.model.microphoneLevel.level != nil)
        desk.model.show(.menu, false)
        #expect(desk.system.measured == "mic")
        desk.model.show(.popup, false)
        #expect(desk.system.measured == nil && !desk.system.isWatched)
        desk.system.onPeak?(0.1)                // One that was still on its way.
        #expect(desk.model.microphoneLevel.level == nil)
        #expect(desk.system.macCommands.isEmpty)
    }

    @Test func leavesHeadsetsAndPhonesAlone() {
        let desk = Desk()
        desk.model.show(.menu, true)
        desk.model.use(.phone, .input)
        #expect(desk.system.measured == nil)
        desk.mac { $0.routerMicInUse = true }   // An app records it anyway.
        #expect(desk.system.measured == "phone")
        desk.mac { $0.routerMicInUse = false }
        #expect(desk.system.measured == nil)
        desk.model.use(.budsMic, .input)
        desk.model.confirmNotice()
        #expect(desk.inputs == ["budsMic"] && desk.system.measured == nil && desk.system.isWatched)
    }

    @Test func isMeasuredWhileAnAppUsesIt() {
        let desk = Desk()
        desk.mac { $0.inputsInUse = ["phone"] }
        #expect(desk.system.measured == nil && !desk.model.microphoneLevel.isInUse)
        for input in ["mic", RouterDevices.mic] {
            desk.mac { $0.inputsInUse = [input] }
            #expect(desk.system.measured == "mic" && desk.model.microphoneLevel.isInUse && !desk.system.isWatched)
            desk.mac { $0.inputsInUse = [] }
            #expect(desk.system.measured == nil && !desk.model.microphoneLevel.isInUse)
        }
        desk.model.toggleShareSound()
        #expect(!desk.model.microphoneLevel.isInUse)

        // A call already put the headset in call quality.
        let headset = Desk(input: "budsMic")
        headset.mac { $0.inputsInUse = ["budsMic"] }
        #expect(headset.system.measured == "budsMic")

        let denied = Desk(access: .notAsked)
        denied.mac { $0.inputsInUse = ["mic"] }
        #expect(denied.system.measured == nil && denied.system.commands.isEmpty)
    }

    @Test func notifiesNowAndThen() {
        let desk = Desk()
        var told: [String] = []
        desk.model.onMaxed = { told.append($0.id) }
        desk.mac { $0.inputsInUse = ["mic"] }
        desk.system.onPeak?(1)
        #expect(told.isEmpty)               // Off until asked for.
        desk.model.setNotifiesWhenMaxed(true)
        #expect(desk.store.choices.notifiesWhenMaxed)
        desk.system.onPeak?(0.9)
        #expect(told.isEmpty)
        desk.system.onPeak?(1)
        desk.clock.time += 20
        desk.system.onPeak?(1)
        #expect(told == ["mic"])
        desk.clock.time += 20
        desk.system.onPeak?(1)
        #expect(told == ["mic", "mic"])
    }

    @Test func neverAsksForThePermission() {
        let desk = Desk(access: .notAsked)
        desk.model.show(.menu, true)
        #expect(desk.system.measured == nil && desk.system.commands.isEmpty)
        #expect(desk.model.levelNeedsPermission)

        desk.model.askToMeasure()
        desk.system.publish()       // The user allows it.
        #expect(desk.system.measured == "mic" && !desk.model.levelNeedsPermission)

        let denied = Desk(access: .denied)
        denied.model.askToMeasure()
        #expect(denied.model.notice?.action == .openMicrophoneSettings)
    }

    @Test func showsALimitForAMoment() {
        let meter = MicrophoneLevel()
        meter.add(peak: 0.1, at: 10)
        #expect(abs(meter.level! - 2 / 3) < 0.001 && !meter.isMaxed)        // -20 dB.
        meter.add(peak: 1, at: 10.05)
        #expect(meter.level == 1 && meter.isMaxed)
        meter.add(peak: 0, at: 11)
        #expect(meter.level! > 0.3 && meter.level! < 0.6 && meter.isMaxed)
        meter.add(peak: 0.1, at: 15)
        #expect(meter.isMaxed)
        meter.add(peak: .nan, at: 15.1)
        meter.add(peak: 0, at: 17)
        #expect(!meter.isMaxed && meter.level == 0)
    }

    @Test func theKnobHasItsOwnSlider() {
        var mic = Device.mic
        mic.input?.gain = 0.22
        let desk = Desk(devices: [.speakers, mic, .phone])
        #expect(desk.model.gain(desk.model.device("mic")!) == 0.22 && desk.model.gain(.phone) == nil)
        desk.model.setGain(3, desk.model.device("mic")!)
        #expect(desk.system.mac.devices[1].input == Device.Side(volume: 0.7, gain: 1))
        desk.mac { $0.devices[1].input?.gain = 0.5 }            // Someone turned the knob.
        #expect(desk.model.gain(desk.model.device("mic")!) == 0.5)
        desk.model.setGain(0.5, .phone)
        #expect(desk.system.macCommands == [.setGain("mic", 1)])
    }

    @Test func aMicrophoneIsMutedWithItsOwnButton() {
        var mic = Device.mic
        mic.input?.ownMute = false
        let desk = Desk(devices: [.speakers, mic])
        var now: Device { desk.model.device("mic")! }
        #expect(desk.model.canMute(now, .input) && !desk.model.isMuted(now, .input))
        desk.model.setMuted(true, now, .input)
        // macOS stays out of it, so that the button alone can unmute.
        #expect(desk.system.macCommands == [.setOwnMute("mic", true)] && desk.model.isMuted(now, .input))
        desk.mac { $0.devices[1].input?.ownMute = false }       // Someone pressed the button.
        #expect(!desk.model.isMuted(now, .input))
        desk.mac { $0.devices[1].input?.ownMute = true }
        #expect(desk.model.isMuted(now, .input))
        desk.model.setVolume(0.4, now, .input)
        #expect(desk.system.mac.devices[1].input == Device.Side(volume: 0.4, ownMute: false) && !desk.model.isMuted(now, .input))
    }

    @Test func unmutingEndsTheMuteInMacOSToo() {
        var mic = Device.mic
        mic.input?.ownMute = false
        mic.input?.muted = true
        let desk = Desk(devices: [.speakers, mic])
        #expect(desk.model.isMuted(desk.model.device("mic")!, .input))
        desk.model.setMuted(false, desk.model.device("mic")!, .input)
        #expect(desk.system.macCommands == [.setOwnMute("mic", false), .setMuted(.input, "mic", false)])
        #expect(!desk.model.isMuted(desk.model.device("mic")!, .input))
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
        desk.mac { $0.defaultOutput = "jack" }
        desk.clock.time += 10
        desk.mac { $0.defaultInput = "phone" }
        #expect(desk.outputs == ["jack"] && desk.inputs == ["phone"])
        #expect(desk.system.macCommands.count == sent)
    }

    @Test func theMicrophoneStaysWhenAHeadsetConnects() {
        // macOS makes these changes in any order and with pauses in between.
        let steps: [(inout Snapshot) -> Void] = [
            { $0.devices += [.buds, .budsMic] }, { $0.defaultOutput = "buds" }, { $0.defaultInput = "budsMic" },
        ]
        for order in [[0, 1, 2], [0, 2, 1]] {
            for pause in [0, 0.5, 1.5] {
                let desk = Desk(devices: [.speakers, .mic, .phone])
                for step in order {
                    desk.clock.time += pause
                    desk.mac(steps[step])
                    desk.system.publish()
                }
                #expect(desk.outputs == ["buds"] && desk.inputs == ["mic"])
                #expect(desk.system.mac.defaultInput == "mic" && desk.system.mac.defaultOutput == "buds")
            }
        }
        let atOnce = Desk(devices: [.speakers, .mic])
        atOnce.mac { mac in steps.forEach { $0(&mac) } }
        #expect(atOnce.system.mac.defaultInput == "mic" && atOnce.outputs == ["buds"])
    }

    @Test func theMicrophoneStaysWhenTheOutputIsChosenHere() {
        let desk = Desk()
        desk.model.use(.buds, .output)
        desk.clock.time += 1
        desk.mac { $0.defaultInput = "budsMic" }
        #expect(desk.system.mac.defaultInput == "mic" && desk.inputs == ["mic"])
    }

    @Test func theMicrophoneOfAHeadsetCanStillBeChosen() {
        let inMacOS = Desk()
        inMacOS.mac { $0.defaultInput = "budsMic" }
        #expect(inMacOS.inputs == ["budsMic"])
        inMacOS.clock.time += 10
        inMacOS.mac { $0.defaultOutput = "buds" }
        #expect(inMacOS.inputs == ["budsMic"] && inMacOS.system.mac.defaultInput == "budsMic")

        let here = Desk()
        here.model.use(.buds, .output)
        here.model.use(.budsMic, .input)
        here.model.confirmNotice()
        here.system.publish()
        here.mac { $0.defaultOutput = "speakers" }
        #expect(here.inputs == ["budsMic"] && here.system.mac.defaultInput == "budsMic")
    }

    @Test func aMicrophoneThatIsGoneIsReplaced() {
        let desk = Desk()
        desk.mac {
            $0.devices.removeAll { $0.id == "mic" }
            $0.defaultInput = "phone"
        }
        #expect(desk.inputs == ["phone"] && desk.system.mac.defaultInput != "mic")
        desk.clock.time += 60
        desk.mac { $0.devices.append(.mic) }
        #expect(desk.inputs == ["mic"] && desk.system.mac.defaultInput == "mic")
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
                let step = Int.random(in: 0..<13, using: &random)
                let device = all.randomElement()!, direction: Direction = device.output != nil ? .output : .input
                steps.append("\(step) \(device.id)")
                desk.clock.time += .random(in: 0...6)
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
                case 11: desk.model.setIgnoresVolume(.random(), device)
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
        choices.ignoresVolume = ["b"]
        choices.notifiesWhenMaxed = true
        choices.monitorOutput = "c"
        #expect(try JSONDecoder().decode(Choices.self, from: JSONEncoder().encode(choices)) == choices)
        let odd = try JSONDecoder().decode(Choices.self, from: Data(#"{"outputs":["a"],"volumes":7}"#.utf8))
        #expect(odd.outputs == ["a"] && odd.volumes.isEmpty)
    }
}
