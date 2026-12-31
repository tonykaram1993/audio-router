/// The UIDs of the driver's devices. driver/AudioRouterDriver.h holds the same strings, and a
/// test compares the two files.
public enum RouterDevices {
    /// The output that apps play to.
    public static let output = "local.audio-router.output"
    /// Hidden. The app reads here what apps play to `output`.
    public static let outputTap = "local.audio-router.output.tap"
    /// The microphone that apps record from.
    public static let mic = "local.audio-router.mic"
    /// Hidden. What the app plays here comes out of `mic`.
    public static let micFeed = "local.audio-router.mic.feed"

    public static let all: Set<String> = [output, outputTap, mic, micFeed]
}
