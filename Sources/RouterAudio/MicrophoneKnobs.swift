import Foundation
import IOKit
import IOKit.hid

/// The gain of a microphone that has a knob of its own. macOS does not know it: the volume it
/// offers is a second level, after the knob.
///
/// This is Logitech's HID++ protocol. The numbers for the Yeti X come from OpenLogi, where
/// jvelie found them by watching a microphone:
/// https://github.com/AprilNEA/OpenLogi/pull/2726
struct MicrophoneKnob: Equatable {
    let serial: String?
    let location: String?
    var gain: Float

    /// The UID of a USB audio device holds its serial number, or else where it is plugged in.
    func belongs(to uid: String) -> Bool {
        let parts = uid.split(separator: ":")
        return parts.contains { $0 == serial ?? "" } || parts.contains { $0 == location ?? "" }
    }
}

/// Talks to the microphones on a queue of its own, because an answer can take a while.
final class MicrophoneKnobs: @unchecked Sendable {
    private static let vendor = 0x046d
    /// Yeti X and Yeti X World of Warcraft Edition.
    private static let products = [0x0aaf, 0x0ad1]

    private let queue = DispatchQueue(label: "audio-router.knobs", qos: .userInitiated)
    private let onChange: ([MicrophoneKnob]) -> Void
    private var timer: DispatchSourceTimer?
    private let lock = NSLock()
    private var wanted: [String: Float] = [:]

    init(onChange: @escaping ([MicrophoneKnob]) -> Void) { self.onChange = onChange }

    /// Keeps reading, because the microphone does not tell when someone turns its knob.
    func follow(_ follow: Bool) {
        queue.async { [self] in
            guard follow != (timer != nil) else { return }
            timer?.cancel()
            timer = nil
            guard follow else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: 0.4, leeway: .milliseconds(50))
            timer.setEventHandler { [weak self] in self?.update() }
            timer.resume()
            self.timer = timer
        }
    }

    func readOnce() { queue.async { [self] in update() } }

    func set(_ gain: Float, uid: String) {
        lock.withLock { wanted[uid] = gain }
        queue.async { [self] in
            // A later step of the slider may have been sent already.
            if lock.withLock({ !wanted.isEmpty }) { update() }
        }
    }

    private func update() {
        let wanted = lock.withLock {
            defer { self.wanted = [:] }
            return self.wanted
        }
        let knobs = Self.exchange { knob in wanted.first { knob.belongs(to: $0.key) }?.value }
        // What was read before the slider moved on would make it jump back.
        if lock.withLock({ self.wanted.isEmpty }) { onChange(knobs) }
    }

    /// Reads every knob, after setting the ones that `change` has a gain for.
    static func exchange(_ change: (MicrophoneKnob) -> Float? = { _ in nil }) -> [MicrophoneKnob] {
        products.flatMap(services).compactMap { service in
            defer { IOObjectRelease(service) }
            guard let connection = Connection(service) else { return nil }
            defer { connection.close() }
            guard let settings = connection.feature(0x8370) else { return nil }
            var knob = MicrophoneKnob(serial: connection.serial, location: connection.location, gain: 0)
            if let gain = change(knob), gain.isFinite {
                let percent = UInt8((min(max(gain, 0), 1) * 100).rounded())
                _ = connection.call(settings, function: 3, [0, 2, percent])
            }
            // The answer is 0, the field (1 is the gain), its type (2 is a level) and the value.
            guard let answer = connection.call(settings, function: 2, [0, 1, 0]),
                  answer.count >= 4, answer[1] == 1, answer[2] == 2, answer[3] <= 100 else { return nil }
            knob.gain = Float(answer[3]) / 100
            return knob
        }
    }

    private static func services(_ product: Int) -> [io_service_t] {
        guard let matching = IOServiceMatching(kIOHIDDeviceKey) as NSMutableDictionary? else { return [] }
        matching[kIOHIDVendorIDKey] = vendor
        matching[kIOHIDProductIDKey] = product
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var found: [io_service_t] = []
        while case let service = IOIteratorNext(iterator), service != 0 { found.append(service) }
        return found
    }

    /// Questions and answers with one microphone. Lives within one block on one thread.
    private final class Connection {
        private static let mode = CFRunLoopMode("audio-router.knobs" as CFString)
        private static let shortReport = 0x10, direct: UInt8 = 0xff
        /// Comes back in the answer, so that answers for other apps are not mixed up with ours.
        private static let ourID: UInt8 = 0x0a

        private let device: IOHIDDevice
        private let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
        private var question: [UInt8] = []
        private var answer: [UInt8]?
        private var refused = false

        init?(_ service: io_service_t) {
            guard let device = IOHIDDeviceCreate(kCFAllocatorDefault, service),
                  IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else {
                buffer.deallocate()
                return nil
            }
            self.device = device
            IOHIDDeviceRegisterInputReportCallback(device, buffer, 64, { context, _, _, _, _, report, length in
                guard let context else { return }
                Unmanaged<Connection>.fromOpaque(context).takeUnretainedValue()
                    .receive(Array(UnsafeBufferPointer(start: report, count: length)))
            }, Unmanaged.passUnretained(self).toOpaque())
            IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetCurrent(), Self.mode.rawValue)
        }

        func close() {
            IOHIDDeviceUnscheduleFromRunLoop(device, CFRunLoopGetCurrent(), Self.mode.rawValue)
            IOHIDDeviceRegisterInputReportCallback(device, buffer, 64, nil, nil)
            IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        }

        deinit { buffer.deallocate() }

        var serial: String? { IOHIDDeviceGetProperty(device, kIOHIDSerialNumberKey as CFString) as? String }
        var location: String? {
            (IOHIDDeviceGetProperty(device, kIOHIDLocationIDKey as CFString) as? Int).map { String($0, radix: 16) }
        }

        /// Where the microphone keeps a feature. Nil when it does not have it.
        func feature(_ id: UInt16) -> UInt8? {
            call(0, function: 0, [UInt8(id >> 8), UInt8(id & 0xff), 0])?.first.flatMap { $0 == 0 ? nil : $0 }
        }

        func call(_ feature: UInt8, function: UInt8, _ values: [UInt8]) -> [UInt8]? {
            question = [Self.direct, feature, function << 4 | Self.ourID]
            answer = nil
            refused = false
            let report = [UInt8(Self.shortReport)] + question + values
            guard IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, Self.shortReport, report, report.count) == kIOReturnSuccess else { return nil }
            let end = Date().addingTimeInterval(0.5)
            while answer == nil, !refused, Date() < end { CFRunLoopRunInMode(Self.mode, 0.05, true) }
            return answer
        }

        private func receive(_ report: [UInt8]) {
            guard report.count >= 7, report[0] == 0x10 || report[0] == 0x11 else { return }
            if Array(report[1...3]) == question {
                answer = Array(report[4...])
            } else if report[1] == Self.direct, report[2] == 0xff || report[2] == 0x8f, Array(report[3...4]) == Array(question[1...2]) {
                refused = true
            }
        }
    }
}
