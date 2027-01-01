#include "router_rt.h"

#include <mach/mach_time.h>
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

enum {
    CHANNELS    = 2,
    RING_FRAMES = 1 << 18,      // 1.3 s at 192 kHz, 5.4 s at 48 kHz.
    TAPS        = 48,           // Length of the resampling filter.
    HALF_TAPS   = TAPS / 2,
    PHASES      = 256,          // Steps between two samples, interpolated further.
    MARGIN      = 128,          // Spare frames against uneven callbacks.
    CHUNK       = 512,          // Frames handled at a time.
    MAX_CALLBACK = RING_FRAMES / 16,
};

#define MAX_DELAY           1.0
// How much of the buffer error is made up for per second. An error halves in about 3 seconds.
#define CORRECTION_GAIN     0.24
// 0.3 %, about a twentieth of a semitone and far above the drift between real devices.
#define MAX_CORRECTION      0.003
#define GAIN_SECONDS        0.005
#define GUARD_LEVEL         0.35f
#define GUARD_SECONDS       0.5
#define GUARD_SMOOTHING     0.05

struct rt_route {
    // Set before the route is in use.
    double source_rate, sink_rate, step;
    float  gain_coefficient, guard_coefficient;
    float  filter[(PHASES + 1) * TAPS];

    // Written by the control thread.
    _Atomic(float)  gain;
    _Atomic(double) delay_frames;
    _Atomic(bool)   guard_enabled;

    // Written by the source's thread.
    _Atomic(uint64_t) written;
    _Atomic(uint32_t) largest_push;
    // When the source would have made its first frame, going by its latest callback. This
    // tells how many frames there are at any moment, between two callbacks as well.
    _Atomic(double)   start_time;

    // Used by the sink's thread only.
    uint64_t read_frame;
    double   read_fraction;
    uint32_t largest_pull;
    uint64_t dry_at;            // Sound from before this frame is not played any more.
    double   smoothed_error, active_delay;
    float    current_gain, loudness;
    double   loud_seconds;
    bool     playing, fade_in;

    // Written by the sink's thread, read by the control thread.
    _Atomic(bool)     guard_tripped, is_playing;
    _Atomic(uint64_t) underruns, jumps;
    _Atomic(double)   buffered, correction;

    float ring[RING_FRAMES * CHANNELS];
};

#pragma mark Resampling filter

static double bessel_i0(double x)
{
    double sum = 1.0, term = 1.0;
    for (int k = 1; k < 40; k++) {
        term *= (x / (2.0 * k)) * (x / (2.0 * k));
        sum += term;
    }
    return sum;
}

// A windowed sinc. When the sink runs slower than the source, the cutoff drops so that what
// the sink cannot play does not fold back as noise.
static void build_filter(rt_route* route)
{
    const double beta = 8.0;
    const double cutoff = route->step > 1.0 ? 1.0 / route->step : 1.0;
    for (int phase = 0; phase <= PHASES; phase++) {
        float* taps = route->filter + phase * TAPS;
        double sum = 0.0, values[TAPS];
        for (int tap = 0; tap < TAPS; tap++) {
            // Tap HALF_TAPS - 1 is the sample at the read position.
            double x = (double)(tap - (HALF_TAPS - 1)) - (double)phase / PHASES;
            double sinc = fabs(x) < 1e-12 ? 1.0 : sin(M_PI * x * cutoff) / (M_PI * x * cutoff);
            double edge = x / HALF_TAPS;
            double window = fabs(edge) >= 1.0 ? 0.0 : bessel_i0(beta * sqrt(1.0 - edge * edge)) / bessel_i0(beta);
            values[tap] = sinc * window;
            sum += values[tap];
        }
        for (int tap = 0; tap < TAPS; tap++) {
            taps[tap] = (float)(values[tap] / sum);
        }
    }
}

#pragma mark Route control

rt_route* rt_route_create(double source_rate, double sink_rate)
{
    if (!(source_rate >= 4000.0 && source_rate <= 400000.0 && sink_rate >= 4000.0 && sink_rate <= 400000.0)) {
        return NULL;
    }
    rt_route* route = calloc(1, sizeof(rt_route));
    if (route == NULL) {
        return NULL;
    }
    route->source_rate = source_rate;
    route->sink_rate = sink_rate;
    route->step = source_rate / sink_rate;
    route->gain_coefficient = (float)(1.0 - exp(-1.0 / (sink_rate * GAIN_SECONDS)));
    route->guard_coefficient = (float)(1.0 - exp(-1.0 / (sink_rate * GUARD_SMOOTHING)));
    atomic_init(&route->gain, 1.0f);
    route->current_gain = 1.0f;
    build_filter(route);
    return route;
}

void rt_route_destroy(rt_route* route)
{
    free(route);
}

void rt_route_set_gain(rt_route* route, float gain)
{
    // Written so that a NaN becomes 0. 4 is +12 dB.
    float safe = gain > 0.0f ? (gain < 4.0f ? gain : 4.0f) : 0.0f;
    atomic_store_explicit(&route->gain, safe, memory_order_relaxed);
}

void rt_route_set_delay(rt_route* route, double seconds)
{
    double safe = seconds > 0.0 ? (seconds < MAX_DELAY ? seconds : MAX_DELAY) : 0.0;
    double frames = safe * route->source_rate;
    double most = RING_FRAMES * 0.6;
    atomic_store_explicit(&route->delay_frames, frames < most ? frames : most, memory_order_relaxed);
}

void rt_route_set_guard(rt_route* route, bool enabled)
{
    atomic_store(&route->guard_enabled, enabled);
}

bool rt_route_guard_tripped(const rt_route* route)
{
    return atomic_load(&route->guard_tripped);
}

void rt_route_reset_guard(rt_route* route)
{
    atomic_store(&route->guard_tripped, false);
}

rt_route_stats rt_route_get_stats(const rt_route* route)
{
    rt_route_stats stats = {
        .underruns  = atomic_load(&route->underruns),
        .jumps      = atomic_load(&route->jumps),
        .buffered   = atomic_load(&route->buffered),
        .correction = atomic_load(&route->correction),
        .playing    = atomic_load(&route->is_playing),
    };
    return stats;
}

#pragma mark Route IO

static void append(rt_route* route, const float* stereo, uint32_t frames)
{
    uint64_t written = atomic_load_explicit(&route->written, memory_order_relaxed);
    uint32_t offset = (uint32_t)(written % RING_FRAMES);
    uint32_t first = RING_FRAMES - offset < frames ? RING_FRAMES - offset : frames;
    memcpy(route->ring + (size_t)offset * CHANNELS, stereo, (size_t)first * CHANNELS * sizeof(float));
    memcpy(route->ring, stereo + (size_t)first * CHANNELS, (size_t)(frames - first) * CHANNELS * sizeof(float));
    atomic_store_explicit(&route->written, written + frames, memory_order_release);
}

static void note_callback(rt_route* route, uint32_t frames, double time)
{
    if (frames > atomic_load_explicit(&route->largest_push, memory_order_relaxed)) {
        atomic_store_explicit(&route->largest_push, frames, memory_order_relaxed);
    }
    double written = (double)atomic_load_explicit(&route->written, memory_order_relaxed);
    atomic_store_explicit(&route->start_time, time - written / route->source_rate, memory_order_relaxed);
}

void rt_route_push(rt_route* route, const float* stereo, uint32_t frames, double time)
{
    if (frames == 0 || frames > MAX_CALLBACK) {
        return;
    }
    append(route, stereo, frames);
    note_callback(route, frames, time);
}

// Resamples and mixes `frames` frames. `fade` changes by `fade_step` with every frame.
static void render(rt_route* route, float* mix, uint32_t frames, double step, float fade, float fade_step)
{
    const float target = atomic_load_explicit(&route->guard_tripped, memory_order_relaxed)
        ? 0.0f : atomic_load_explicit(&route->gain, memory_order_relaxed);
    float gain = route->current_gain;
    float loudness = route->loudness;

    for (uint32_t frame = 0; frame < frames; frame++) {
        double position = route->read_fraction * PHASES;
        int phase = (int)position;
        float between = (float)(position - phase);
        const float* near = route->filter + phase * TAPS;
        const float* far = near + TAPS;

        float left = 0.0f, right = 0.0f;
        uint64_t start = route->read_frame - (HALF_TAPS - 1);
        for (int tap = 0; tap < TAPS; tap++) {
            const float* sample = route->ring + ((start + (uint64_t)tap) % RING_FRAMES) * CHANNELS;
            float weight = near[tap] + between * (far[tap] - near[tap]);
            left += weight * sample[0];
            right += weight * sample[1];
        }

        gain += (target - gain) * route->gain_coefficient;
        float level = gain * fade;
        fade += fade_step;
        left *= level;
        right *= level;
        mix[frame * CHANNELS] += left;
        mix[frame * CHANNELS + 1] += right;
        float power = left * left > right * right ? left * left : right * right;
        loudness += (power - loudness) * route->guard_coefficient;

        double next = route->read_fraction + step;
        double whole = floor(next);
        route->read_frame += (uint64_t)whole;
        route->read_fraction = next - whole;
    }
    // Let a gain on its way to silence arrive there.
    route->current_gain = target == 0.0f && gain < 1e-6f ? 0.0f : gain;
    route->loudness = loudness < 1e-12f ? 0.0f : loudness;
}

static void update_guard(rt_route* route, uint32_t frames)
{
    if (!atomic_load_explicit(&route->guard_enabled, memory_order_relaxed) || route->loudness < GUARD_LEVEL * GUARD_LEVEL) {
        route->loud_seconds = 0.0;
        return;
    }
    route->loud_seconds += frames / route->sink_rate;
    if (route->loud_seconds >= GUARD_SECONDS) {
        atomic_store_explicit(&route->guard_tripped, true, memory_order_relaxed);
        route->loud_seconds = 0.0;
    }
}

static void begin_at(rt_route* route, double position)
{
    double whole = floor(position);
    route->read_frame = (uint64_t)whole;
    route->read_fraction = position - whole;
    route->smoothed_error = 0.0;
    route->fade_in = true;
}

void rt_route_pull(rt_route* route, float* mix, uint32_t frames, double time)
{
    if (frames == 0 || frames > MAX_CALLBACK) {
        return;
    }
    if (frames > route->largest_pull) {
        route->largest_pull = frames;
    }
    const uint64_t written = atomic_load_explicit(&route->written, memory_order_acquire);
    const double delay = atomic_load_explicit(&route->delay_frames, memory_order_relaxed);
    const double largest_push = atomic_load_explicit(&route->largest_push, memory_order_relaxed);
    // Enough for the largest callback on either side to come at the worst moment.
    const double target = largest_push + route->largest_pull * route->step + HALF_TAPS + MARGIN + delay;

    // The frames the source has made by now. The newest of them are still on their way.
    double made = (time - atomic_load_explicit(&route->start_time, memory_order_relaxed)) * route->source_rate;
    made = made > (double)written ? made : (double)written;
    made = made < (double)written + largest_push ? made : (double)written + largest_push;

    // Where to read to be on target, and whether there is sound for that yet.
    const double wanted = made - target;
    const bool can_start = wanted >= (double)route->dry_at + HALF_TAPS;

    // After a very long pause the ring has gone round and what was next is gone.
    if (route->playing && written - route->read_frame > RING_FRAMES - 2 * MAX_CALLBACK) {
        route->playing = false;
    }
    if (!route->playing) {
        if (!can_start) {
            return;
        }
        begin_at(route, wanted);
        route->active_delay = delay;
        route->playing = true;
        atomic_store_explicit(&route->is_playing, true, memory_order_relaxed);
    }

    const double buffered = (double)(int64_t)(written - route->read_frame) - route->read_fraction;
    const double error = made - (double)route->read_frame - route->read_fraction - target;
    route->smoothed_error += (error - route->smoothed_error) * (1.0 - exp(-(double)frames / (route->sink_rate * 0.5)));
    double correction = route->smoothed_error * CORRECTION_GAIN / route->source_rate;
    correction = correction > MAX_CORRECTION ? MAX_CORRECTION : (correction < -MAX_CORRECTION ? -MAX_CORRECTION : correction);
    const double step = route->step * (1.0 + correction);
    atomic_store_explicit(&route->buffered, buffered / route->source_rate, memory_order_relaxed);
    atomic_store_explicit(&route->correction, correction, memory_order_relaxed);

    // Frames that can be made from what is in the buffer.
    double possible = floor((buffered - HALF_TAPS - 1.0) / step);
    uint32_t ready = possible <= 0.0 ? 0 : (possible < frames ? (uint32_t)possible : frames);

    if (ready < frames) {
        // Ran dry: fade out what is left and wait for the buffer to fill again.
        if (ready > 0) {
            float start = route->fade_in ? 0.0f : 1.0f;
            render(route, mix, ready, step, start, -start / (float)ready);
        }
        route->playing = false;
        route->dry_at = written;
        atomic_store_explicit(&route->is_playing, false, memory_order_relaxed);
        atomic_fetch_add_explicit(&route->underruns, 1, memory_order_relaxed);
        return;
    }

    // Move the read position after a delay change, or when the sink paused and the buffer
    // is far too full. Fade out in this callback, move, and fade in with the next one.
    const bool delay_changed = fabs(delay - route->active_delay) >= 1.0;
    const bool too_full = error > route->source_rate * 0.1 + 4.0 * largest_push;
    const bool jump = (delay_changed || too_full) && can_start;

    float from = route->fade_in ? 0.0f : 1.0f;
    float to = jump ? 0.0f : 1.0f;
    render(route, mix, frames, step, from, (to - from) / (float)frames);
    route->fade_in = false;
    update_guard(route, frames);

    if (jump) {
        // The next callback expects its frames on top of the ones just played.
        begin_at(route, wanted + frames * route->step);
        route->active_delay = delay;
        atomic_fetch_add_explicit(&route->jumps, 1, memory_order_relaxed);
    }
}

#pragma mark Slots

// The routes of a source or a sink. The control thread changes a slot at any time. To take a
// route away it clears the slot and then waits until the IO thread is outside the callback:
// the IO thread raises `inside` before it reads the slots, so after that it cannot hold the
// route any more.
typedef struct {
    _Atomic(rt_route*) routes[RT_MAX_ROUTES];
    _Atomic(uint32_t)  inside;
} slots;

static bool slots_add(slots* slots, rt_route* route)
{
    for (int index = 0; index < RT_MAX_ROUTES; index++) {
        rt_route* empty = NULL;
        if (atomic_compare_exchange_strong(&slots->routes[index], &empty, route)) {
            return true;
        }
    }
    return false;
}

static void slots_remove(slots* slots, rt_route* route)
{
    for (int index = 0; index < RT_MAX_ROUTES; index++) {
        rt_route* expected = route;
        atomic_compare_exchange_strong(&slots->routes[index], &expected, NULL);
    }
    while (atomic_load(&slots->inside) != 0) {
        usleep(200);
    }
}

static double callback_time(const AudioTimeStamp* now)
{
    static _Atomic(double) seconds_per_tick;
    double scale = atomic_load_explicit(&seconds_per_tick, memory_order_relaxed);
    if (scale == 0.0) {
        mach_timebase_info_data_t base;
        mach_timebase_info(&base);
        scale = 1e-9 * base.numer / base.denom;
        atomic_store_explicit(&seconds_per_tick, scale, memory_order_relaxed);
    }
    bool valid = now != NULL && (now->mFlags & kAudioTimeStampHostTimeValid) != 0;
    return (double)(valid ? now->mHostTime : mach_absolute_time()) * scale;
}

#pragma mark Source

struct rt_source {
    slots slots;
    _Atomic(float) peak;
    float stereo[CHUNK * CHANNELS];
};

rt_source* rt_source_create(void)
{
    return calloc(1, sizeof(rt_source));
}

void rt_source_destroy(rt_source* source)
{
    free(source);
}

bool rt_source_add(rt_source* source, rt_route* route)
{
    return slots_add(&source->slots, route);
}

void rt_source_remove(rt_source* source, rt_route* route)
{
    slots_remove(&source->slots, route);
}

float rt_source_take_peak(rt_source* source)
{
    return atomic_exchange_explicit(&source->peak, 0.0f, memory_order_relaxed);
}

typedef struct {
    float*   data;
    uint32_t stride;
} channel;

// Finds a channel, counted across all buffers of the list.
static channel find_channel(const AudioBufferList* list, uint32_t wanted)
{
    uint32_t first = 0;
    for (UInt32 index = 0; index < list->mNumberBuffers; index++) {
        const AudioBuffer* buffer = &list->mBuffers[index];
        if (wanted < first + buffer->mNumberChannels) {
            channel found = { buffer->mData == NULL ? NULL : (float*)buffer->mData + (wanted - first), buffer->mNumberChannels };
            return found;
        }
        first += buffer->mNumberChannels;
    }
    channel none = { NULL, 0 };
    return none;
}

static uint32_t frames_in(const AudioBufferList* list)
{
    uint32_t frames = 0;
    for (UInt32 index = 0; index < list->mNumberBuffers; index++) {
        const AudioBuffer* buffer = &list->mBuffers[index];
        if (buffer->mNumberChannels == 0 || buffer->mData == NULL) {
            continue;
        }
        uint32_t count = buffer->mDataByteSize / (buffer->mNumberChannels * (uint32_t)sizeof(float));
        frames = frames == 0 || count < frames ? count : frames;
    }
    return frames;
}

OSStatus rt_source_io(AudioObjectID device, const AudioTimeStamp* now, const AudioBufferList* input, const AudioTimeStamp* input_time, AudioBufferList* output, const AudioTimeStamp* output_time, void* client)
{
    (void)device; (void)input_time; (void)output; (void)output_time;
    rt_source* source = client;
    const double time = callback_time(now);
    atomic_fetch_add(&source->slots.inside, 1);
    channel left = input == NULL ? (channel){ NULL, 0 } : find_channel(input, 0);
    if (left.data != NULL) {
        channel right = find_channel(input, 1);
        if (right.data == NULL) {
            right = left;       // A mono microphone plays on both sides.
        }
        uint32_t frames = frames_in(input);
        float peak = 0.0f;
        for (uint32_t done = 0; done < frames && frames <= MAX_CALLBACK; ) {
            uint32_t count = frames - done < CHUNK ? frames - done : CHUNK;
            for (uint32_t frame = 0; frame < count; frame++) {
                float l = left.data[(size_t)(done + frame) * left.stride];
                float r = right.data[(size_t)(done + frame) * right.stride];
                // Drops NaN and infinity, which would stay in the filters for good.
                source->stereo[frame * CHANNELS] = fabsf(l) < 64.0f ? l : 0.0f;
                source->stereo[frame * CHANNELS + 1] = fabsf(r) < 64.0f ? r : 0.0f;
                peak = fmaxf(peak, fmaxf(fabsf(source->stereo[frame * CHANNELS]), fabsf(source->stereo[frame * CHANNELS + 1])));
            }
            for (int index = 0; index < RT_MAX_ROUTES; index++) {
                rt_route* route = atomic_load(&source->slots.routes[index]);
                if (route != NULL) {
                    append(route, source->stereo, count);
                    if (done + count == frames) {
                        note_callback(route, frames, time);
                    }
                }
            }
            done += count;
        }
        // Tries again only when the control thread has just taken the old peak.
        float before = atomic_load_explicit(&source->peak, memory_order_relaxed);
        while (peak > before && !atomic_compare_exchange_weak_explicit(&source->peak, &before, peak, memory_order_relaxed, memory_order_relaxed)) { }
    }
    atomic_fetch_sub(&source->slots.inside, 1);
    return noErr;
}

#pragma mark Sink

struct rt_sink {
    slots    slots;
    uint32_t left_channel, right_channel;
    float    limiter_gain;
    float    mix[MAX_CALLBACK * CHANNELS];
};

rt_sink* rt_sink_create(uint32_t left_channel, uint32_t right_channel)
{
    rt_sink* sink = calloc(1, sizeof(rt_sink));
    if (sink != NULL) {
        sink->left_channel = left_channel;
        sink->right_channel = right_channel;
        sink->limiter_gain = 1.0f;
    }
    return sink;
}

void rt_sink_destroy(rt_sink* sink)
{
    free(sink);
}

bool rt_sink_add(rt_sink* sink, rt_route* route)
{
    return slots_add(&sink->slots, route);
}

void rt_sink_remove(rt_sink* sink, rt_route* route)
{
    slots_remove(&sink->slots, route);
}

// Turns the mix down for as long as it would clip, for example when music and the microphone
// add up. A mix below the ceiling passes through unchanged.
static void limit(rt_sink* sink, uint32_t frames)
{
    const float ceiling = 0.99f, release = 0.0002f;
    float gain = sink->limiter_gain;
    for (uint32_t frame = 0; frame < frames; frame++) {
        float* sample = sink->mix + (size_t)frame * CHANNELS;
        float peak = fmaxf(fabsf(sample[0]), fabsf(sample[1]));
        gain += (1.0f - gain) * release;
        if (gain > 0.99999f) {
            gain = 1.0f;
        }
        if (peak * gain > ceiling) {
            gain = ceiling / peak;
        }
        sample[0] *= gain;
        sample[1] *= gain;
    }
    sink->limiter_gain = gain;
}

OSStatus rt_sink_io(AudioObjectID device, const AudioTimeStamp* now, const AudioBufferList* input, const AudioTimeStamp* input_time, AudioBufferList* output, const AudioTimeStamp* output_time, void* client)
{
    (void)device; (void)input; (void)input_time; (void)output_time;
    rt_sink* sink = client;
    if (output == NULL) {
        return noErr;
    }
    uint32_t channels = 0;
    for (UInt32 index = 0; index < output->mNumberBuffers; index++) {
        channels += output->mBuffers[index].mNumberChannels;
        if (output->mBuffers[index].mData != NULL) {
            memset(output->mBuffers[index].mData, 0, output->mBuffers[index].mDataByteSize);
        }
    }
    uint32_t frames = frames_in(output);
    if (frames == 0 || frames > MAX_CALLBACK) {
        return noErr;
    }

    const double time = callback_time(now);
    atomic_fetch_add(&sink->slots.inside, 1);
    memset(sink->mix, 0, (size_t)frames * CHANNELS * sizeof(float));
    for (int index = 0; index < RT_MAX_ROUTES; index++) {
        rt_route* route = atomic_load(&sink->slots.routes[index]);
        if (route != NULL) {
            rt_route_pull(route, sink->mix, frames, time);
        }
    }
    atomic_fetch_sub(&sink->slots.inside, 1);
    limit(sink, frames);

    if (channels == 1) {
        channel only = find_channel(output, 0);
        for (uint32_t frame = 0; only.data != NULL && frame < frames; frame++) {
            only.data[(size_t)frame * only.stride] = 0.5f * (sink->mix[frame * CHANNELS] + sink->mix[frame * CHANNELS + 1]);
        }
        return noErr;
    }
    channel sides[CHANNELS] = { find_channel(output, sink->left_channel), find_channel(output, sink->right_channel) };
    for (int side = 0; side < CHANNELS; side++) {
        for (uint32_t frame = 0; sides[side].data != NULL && frame < frames; frame++) {
            sides[side].data[(size_t)frame * sides[side].stride] = sink->mix[frame * CHANNELS + (uint32_t)side];
        }
    }
    return noErr;
}

AudioDeviceIOProc rt_source_proc(void)
{
    return rt_source_io;
}

AudioDeviceIOProc rt_sink_proc(void)
{
    return rt_sink_io;
}
