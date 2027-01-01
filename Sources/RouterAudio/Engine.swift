import CoreAudio
import Foundation
import RouterCore
import RouterRT

/// Keeps the wanted routes running. Belongs to one serial queue.
final class Engine {
    /// A device that this app plays to or records from.
    private final class Endpoint {
        let uid: String
        let device: AudioObjectID
        let direction: Direction
        let rate: Double
        let streams: [AudioObjectID]
        /// An rt_source for a microphone, an rt_sink for an output.
        let client: OpaquePointer
        private let proc: AudioDeviceIOProcID

        init?(uid: String, direction: Direction, queue: DispatchQueue) {
            let scope = direction == .input ? HAL.input : HAL.output
            guard let device = HAL.device(uid) else { return nil }
            let streams = HAL.streams(device, scope), rate = HAL.sampleRate(device)
            guard !streams.isEmpty, rate > 0, streams.allSatisfy(Self.isFloat) else { return nil }

            Self.shortenBuffer(device)
            let client: OpaquePointer
            if direction == .input {
                guard let source = rt_source_create() else { return nil }
                client = source
            } else {
                let stereo = HAL.list(device, HAL.address(kAudioDevicePropertyPreferredChannelsForStereo, scope), UInt32(0))
                let left = stereo.count == 2 && stereo[0] > 0 ? stereo[0] - 1 : 0
                let right = stereo.count == 2 && stereo[1] > 0 ? stereo[1] - 1 : 1
                guard let sink = rt_sink_create(left, right) else { return nil }
                client = sink
            }

            var proc: AudioDeviceIOProcID?
            let callback = direction == .input ? rt_source_proc() : rt_sink_proc()
            guard AudioDeviceCreateIOProcID(device, callback, UnsafeMutableRawPointer(client), &proc) == noErr, let proc else {
                Self.free(client, direction)
                return nil
            }
            Self.turnOffOtherStreams(device, proc, direction)
            guard AudioDeviceStart(device, proc) == noErr else {
                AudioDeviceDestroyIOProcID(device, proc)
                Self.free(client, direction)
                return nil
            }
            self.uid = uid
            self.device = device
            self.direction = direction
            self.rate = rate
            self.streams = streams
            self.client = client
            self.proc = proc
        }

        /// Call after all routes are gone from it.
        func stop(_ queue: DispatchQueue) {
            AudioDeviceStop(device, proc)
            AudioDeviceDestroyIOProcID(device, proc)
            // A last callback may still be on its way out.
            let client = client, direction = direction
            queue.asyncAfter(deadline: .now() + 1) { Self.free(client, direction) }
        }

        var isCurrent: Bool {
            let scope = direction == .input ? HAL.input : HAL.output
            return HAL.device(uid) == device && HAL.sampleRate(device) == rate && HAL.streams(device, scope) == streams
        }

        private static func free(_ client: OpaquePointer, _ direction: Direction) {
            if direction == .input { rt_source_destroy(client) } else { rt_sink_destroy(client) }
        }

        private static func isFloat(_ stream: AudioObjectID) -> Bool {
            guard let format = HAL.value(stream, HAL.address(kAudioStreamPropertyVirtualFormat), AudioStreamBasicDescription()) else { return false }
            return format.mFormatID == kAudioFormatLinearPCM && format.mFormatFlags & kAudioFormatFlagIsFloat != 0 && format.mBitsPerChannel == 32
        }

        /// Shorter callbacks mean less delay. This counts for our app only.
        private static func shortenBuffer(_ device: AudioObjectID) {
            guard let range = HAL.value(device, HAL.address(kAudioDevicePropertyBufferFrameSizeRange), AudioValueRange()) else { return }
            let frames = min(max(256, range.mMinimum), max(range.mMinimum, range.mMaximum))
            HAL.set(device, HAL.address(kAudioDevicePropertyBufferFrameSize), UInt32(frames))
        }

        /// Without this, playing to a headset would also open its microphone, and macOS would
        /// switch a Bluetooth headset to call quality.
        private static func turnOffOtherStreams(_ device: AudioObjectID, _ proc: AudioDeviceIOProcID, _ direction: Direction) {
            var address = HAL.address(kAudioDevicePropertyIOProcStreamUsage, direction == .input ? HAL.output : HAL.input)
            var size: UInt32 = 0
            guard AudioObjectHasProperty(device, &address), AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr,
                  Int(size) >= MemoryLayout<AudioHardwareIOProcStreamUsage>.size else { return }
            let memory = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment)
            defer { memory.deallocate() }
            memory.initializeMemory(as: UInt8.self, repeating: 0, count: Int(size))
            let usage = memory.assumingMemoryBound(to: AudioHardwareIOProcStreamUsage.self)
            usage.pointee.mIOProc = unsafeBitCast(proc, to: UnsafeMutableRawPointer.self)
            guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, memory) == noErr, usage.pointee.mNumberStreams > 0 else { return }
            let first = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn)!
            for index in 0..<Int(usage.pointee.mNumberStreams) {
                memory.storeBytes(of: 0, toByteOffset: first + index * MemoryLayout<UInt32>.stride, as: UInt32.self)
            }
            AudioObjectSetPropertyData(device, &address, 0, nil, size, memory)
        }
    }

    private struct Path: Hashable {
        let source, destination: String
    }

    private struct Link {
        let route: OpaquePointer
        let source, sink: Endpoint
    }

    private let queue: DispatchQueue
    private var wanted: [Path: Route] = [:]
    private var links: [Path: Link] = [:]
    private var sources: [String: Endpoint] = [:]
    private var sinks: [String: Endpoint] = [:]

    init(queue: DispatchQueue) { self.queue = queue }

    /// The microphone whose level is wanted, also when no route uses it.
    private var measured: String?

    /// A route that should run does not, for example because its device is just waking up.
    var isIncomplete: Bool { links.count < wanted.count || measured.map { sources[$0] == nil } == true }
    var hasGuards: Bool { wanted.values.contains { $0.guarded } }
    var howled: Bool { links.values.contains { rt_route_guard_tripped($0.route) } }

    func apply(_ routes: Set<Route>) {
        wanted = Dictionary(routes.map { (Path(source: $0.source, destination: $0.destination), $0) }, uniquingKeysWith: { first, _ in first })
        update()
    }

    func measure(_ microphone: String?) {
        guard microphone != measured else { return }
        measured = microphone
        update()
        _ = takePeak()
    }

    /// The loudest sample of the measured microphone since the last call.
    func takePeak() -> Float? {
        measured.flatMap { sources[$0] }.map { rt_source_take_peak($0.client) }
    }

    /// Brings what runs in line with what is wanted and with the state of the devices.
    func update() {
        let stale = Set((Array(sources.values) + Array(sinks.values)).filter { !$0.isCurrent }.map(ObjectIdentifier.init))
        for (path, link) in links {
            if wanted[path] == nil || stale.contains(ObjectIdentifier(link.source)) || stale.contains(ObjectIdentifier(link.sink)) {
                remove(path, link)
            }
        }
        stopUnused()

        for (path, route) in wanted {
            guard let link = links[path] ?? connect(path) else { continue }
            rt_route_set_gain(link.route, route.gain)
            rt_route_set_delay(link.route, route.delay)
            rt_route_set_guard(link.route, route.guarded)
        }
        if let measured, sources[measured] == nil {
            sources[measured] = Endpoint(uid: measured, direction: .input, queue: queue)
        }
        stopUnused()
    }

    func restart() {
        let routes = wanted, microphone = measured
        wanted = [:]
        measured = nil
        update()
        wanted = routes
        measured = microphone
        update()
    }

    private func connect(_ path: Path) -> Link? {
        // The output first, so that nothing piles up while it starts.
        guard let sink = sinks[path.destination] ?? Endpoint(uid: path.destination, direction: .output, queue: queue) else { return nil }
        sinks[path.destination] = sink
        guard let source = sources[path.source] ?? Endpoint(uid: path.source, direction: .input, queue: queue) else { return nil }
        sources[path.source] = source
        guard let route = rt_route_create(source.rate, sink.rate) else { return nil }
        // Silent until the gain is set, which then fades in.
        rt_route_set_gain(route, wanted[path]?.gain ?? 0)
        guard rt_sink_add(sink.client, route) else {
            rt_route_destroy(route)
            return nil
        }
        guard rt_source_add(source.client, route) else {
            rt_sink_remove(sink.client, route)
            rt_route_destroy(route)
            return nil
        }
        let link = Link(route: route, source: source, sink: sink)
        links[path] = link
        return link
    }

    private func remove(_ path: Path, _ link: Link) {
        rt_source_remove(link.source.client, link.route)
        rt_sink_remove(link.sink.client, link.route)
        rt_route_destroy(link.route)
        links[path] = nil
    }

    private func stopUnused() {
        for (uid, source) in sources where !links.values.contains(where: { $0.source === source }) {
            if uid == measured, source.isCurrent { continue }
            source.stop(queue)
            sources[uid] = nil
        }
        for (uid, sink) in sinks where !links.values.contains(where: { $0.sink === sink }) {
            sink.stop(queue)
            sinks[uid] = nil
        }
    }
}
