// The real time part of the app: moves sound from capture devices to playback devices.
//
//   source (one capture device)  -> routes ->  sink (one playback device)
//
// Every device runs on its own clock and in its own thread. A route sits between the two: a
// buffer plus a resampler that keeps the buffer at a steady level, so two devices never
// drift apart. A source can feed several routes and a sink mixes the routes it has.
//
// Functions marked [io] run on real time threads. They never allocate, lock or log. All
// others belong to one control thread.

#ifndef router_rt_h
#define router_rt_h

#include <CoreAudio/CoreAudio.h>
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

#pragma mark Route

typedef struct rt_route rt_route;

rt_route* _Nullable rt_route_create(double source_rate, double sink_rate);
void      rt_route_destroy(rt_route* route);

/// Linear gain. Changes are smoothed.
void      rt_route_set_gain(rt_route* route, float gain);
/// Extra delay on top of the buffering, up to one second.
void      rt_route_set_delay(rt_route* route, double seconds);
/// With the guard on, the route falls silent when it stays loud for half a second, which is
/// what a microphone in front of its own speaker does. It stays silent until reset.
void      rt_route_set_guard(rt_route* route, bool enabled);
bool      rt_route_guard_tripped(const rt_route* route);
void      rt_route_reset_guard(rt_route* route);

typedef struct {
    uint64_t underruns;     // Times the buffer ran dry.
    uint64_t jumps;         // Times the read position moved, such as after a delay change.
    double   buffered;      // Seconds in the buffer at the last pull.
    double   correction;    // Speed change against clock drift, 0.0001 is 100 ppm.
    bool     playing;
} rt_route_stats;
rt_route_stats rt_route_get_stats(const rt_route* route);

/// [io] Adds interleaved stereo frames. Called by the source's thread only.
/// `time` is when the callback ran, in seconds, on the same clock as for rt_route_pull.
void      rt_route_push(rt_route* route, const float* stereo, uint32_t frames, double time);
/// [io] Mixes interleaved stereo frames into `mix`. Called by the sink's thread only.
void      rt_route_pull(rt_route* route, float* mix, uint32_t frames, double time);

#pragma mark Source and sink

enum { RT_MAX_ROUTES = 8 };

typedef struct rt_source rt_source;
typedef struct rt_sink rt_sink;

rt_source* _Nullable rt_source_create(void);
void       rt_source_destroy(rt_source* source);
/// False when all slots are taken.
bool       rt_source_add(rt_source* source, rt_route* route);
/// Returns once the device's thread no longer uses the route.
void       rt_source_remove(rt_source* source, rt_route* route);
/// The loudest sample since the last call, before any gain.
float      rt_source_take_peak(rt_source* source);

/// The channels, counted from 0, that carry left and right.
rt_sink* _Nullable   rt_sink_create(uint32_t left_channel, uint32_t right_channel);
void       rt_sink_destroy(rt_sink* sink);
bool       rt_sink_add(rt_sink* sink, rt_route* route);
void       rt_sink_remove(rt_sink* sink, rt_route* route);

/// [io] Core Audio callbacks. The client data is the rt_source or rt_sink.
OSStatus   rt_source_io(AudioObjectID device, const AudioTimeStamp* _Nullable now, const AudioBufferList* _Nullable input, const AudioTimeStamp* _Nullable input_time, AudioBufferList* _Nullable output, const AudioTimeStamp* _Nullable output_time, void* _Nullable client);
OSStatus   rt_sink_io(AudioObjectID device, const AudioTimeStamp* _Nullable now, const AudioBufferList* _Nullable input, const AudioTimeStamp* _Nullable input_time, AudioBufferList* _Nullable output, const AudioTimeStamp* _Nullable output_time, void* _Nullable client);

/// The callbacks above in the form that AudioDeviceCreateIOProcID takes.
AudioDeviceIOProc rt_source_proc(void);
AudioDeviceIOProc rt_sink_proc(void);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#endif
