// Tests the real time part with simulated devices. No audio device is opened.
//
// Usage: rt_test [threads]     "threads" runs only the test with real threads.

#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "router_rt.h"

static int gChecks = 0, gFailures = 0;
#define CHECK(condition, ...) \
    do { gChecks++; if (!(condition)) { gFailures++; fprintf(stderr, "FAIL line %d: ", __LINE__); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); } } while (0)

enum { MAX_FRAMES = 8192 };

// Two devices with their own rate, clock error and buffer size, run in the order in which
// their callbacks would come.
typedef struct {
    double source_rate, sink_rate, source_ppm, sink_ppm;
    uint32_t source_frames, sink_frames;
} setup;

typedef struct {
    rt_route* route;
    setup     setup;
    double    source_time, sink_time, tone, amplitude;
    uint64_t  source_position;
    float*    output;           // Left channel of what the sink played.
    size_t    count, capacity;
    long      impulse_at;       // Source frame of a single click, or -1 for a tone.
} simulation;

static simulation make(setup s)
{
    simulation sim = { .route = rt_route_create(s.source_rate, s.sink_rate), .setup = s, .tone = 1000.0, .amplitude = 0.5, .impulse_at = -1 };
    return sim;
}

// Real callbacks come up to a tenth of a millisecond late.
static double jitter(void)
{
    static uint32_t state = 1;
    state = state * 1664525u + 1013904223u;
    return (state >> 16) / 65536.0 * 1e-4;
}

static void run(simulation* sim, double seconds)
{
    static float in[MAX_FRAMES * 2], out[MAX_FRAMES * 2];
    const setup* s = &sim->setup;
    double source_period = s->source_frames / (s->source_rate * (1.0 + s->source_ppm * 1e-6));
    double sink_period = s->sink_frames / (s->sink_rate * (1.0 + s->sink_ppm * 1e-6));
    double end = fmin(sim->source_time, sim->sink_time) + seconds;
    while (fmin(sim->source_time, sim->sink_time) < end) {
        if (sim->source_time <= sim->sink_time) {
            for (uint32_t f = 0; f < s->source_frames; f++) {
                uint64_t position = sim->source_position + f;
                float value = sim->impulse_at >= 0 ? (position == (uint64_t)sim->impulse_at ? 1.0f : 0.0f)
                    : (float)(sim->amplitude * sin(2.0 * M_PI * sim->tone * (double)position / s->source_rate));
                in[f * 2] = in[f * 2 + 1] = value;
            }
            sim->source_position += s->source_frames;
            rt_route_push(sim->route, in, s->source_frames, sim->source_time + jitter());
            sim->source_time += source_period;
        } else {
            memset(out, 0, s->sink_frames * 2 * sizeof(float));
            rt_route_pull(sim->route, out, s->sink_frames, sim->sink_time + jitter());
            if (sim->count + s->sink_frames > sim->capacity) {
                sim->capacity = (sim->capacity + s->sink_frames) * 2;
                sim->output = realloc(sim->output, sim->capacity * sizeof(float));
            }
            for (uint32_t f = 0; f < s->sink_frames; f++) {
                sim->output[sim->count++] = out[f * 2];
            }
            sim->sink_time += sink_period;
        }
    }
}

static void finish(simulation* sim)
{
    rt_route_destroy(sim->route);
    free(sim->output);
}

// Power of the tone against everything else, in dB. The best frequency near the expected one
// is searched, because clock drift moves the tone a little.
static double tone_quality(const float* x, size_t n, double frequency, double rate)
{
    double best = -200.0;
    for (int ppm = -1000; ppm <= 1000; ppm += 4) {
        double w = 2.0 * M_PI * frequency * (1.0 + ppm * 1e-6) / rate;
        double ss = 0, cc = 0, sc = 0, xs = 0, xc = 0, xx = 0;
        for (size_t i = 0; i < n; i++) {
            double s = sin(w * (double)i), c = cos(w * (double)i);
            ss += s * s; cc += c * c; sc += s * c;
            xs += x[i] * s; xc += x[i] * c; xx += (double)x[i] * x[i];
        }
        double det = ss * cc - sc * sc;
        double a = (xs * cc - xc * sc) / det, b = (xc * ss - xs * sc) / det;
        double fit = a * xs + b * xc;
        best = fmax(best, 10.0 * log10(fit / fmax(xx - fit, 1e-20)));
    }
    return best;
}

// The largest bend between three samples. For a clean tone it has a known limit, and any
// click goes far above it.
static double roughness(const float* x, size_t n)
{
    double worst = 0;
    for (size_t i = 1; i + 1 < n; i++) {
        worst = fmax(worst, fabs((double)x[i + 1] - 2.0 * x[i] + x[i - 1]));
    }
    return worst;
}
static double clean_tone_roughness(double amplitude, double frequency, double rate)
{
    return amplitude * pow(2.0 * sin(M_PI * frequency / rate), 2);
}

static void test_clocks(void)
{
    static const setup setups[] = {
        { 48000, 48000,    0,    0,  512,  512 },
        { 48000, 48000,  200, -200,  512,  512 },
        { 48000, 48000, -200,  200,  512,  512 },
        { 48000, 44100,   80,  -60,  512,  512 },
        { 44100, 48000,  -50,  100,  512,  471 },
        { 48000, 96000,  100,    0,  512, 1024 },
        { 96000, 48000,    0,  100,  512,  128 },
        { 16000, 48000,   30,  -30,  160,  512 },   // A Bluetooth headset's microphone.
        { 24000, 48000,   30,  -30,  480,  256 },
        { 48000, 48000,  100, -100,   64, 4096 },
        { 48000, 48000, -100,  100, 4096,   64 },
        { 48000, 192000, 100, -100,  480, 2048 },
    };
    for (size_t i = 0; i < sizeof(setups) / sizeof(setups[0]); i++) {
        setup s = setups[i];
        simulation sim = make(s);
        run(&sim, 40.0);
        rt_route_stats stats = rt_route_get_stats(sim.route);
        size_t skip = (size_t)(s.sink_rate * 20.0), window = (size_t)(s.sink_rate * 0.1);
        double drift = (s.source_ppm - s.sink_ppm) * 1e-6;
        double limit = clean_tone_roughness(0.5, 1000.0, s.sink_rate);
        double quality = tone_quality(sim.output + skip, window, 1000.0, s.sink_rate);
        double rough = roughness(sim.output + skip, sim.count - skip) / limit;
        CHECK(stats.playing && stats.underruns == 0 && stats.jumps == 0, "setup %zu: %llu underruns, %llu jumps", i, stats.underruns, stats.jumps);
        CHECK(quality > 60.0, "setup %zu: tone quality %.1f dB", i, quality);
        CHECK(rough < 1.05, "setup %zu: a click, %.2f times a clean tone", i, rough);
        CHECK(fabs(stats.correction - drift) < 2.5e-5, "setup %zu: correction %.0f ppm for a drift of %.0f ppm", i, stats.correction * 1e6, drift * 1e6);
        printf("  %6.0f/%-4u -> %6.0f/%-4u drift %+4.0f ppm: quality %5.1f dB, buffered %5.1f ms\n",
               s.source_rate, s.source_frames, s.sink_rate, s.sink_frames, drift * 1e6, quality, stats.buffered * 1000);
        finish(&sim);
    }
}

static long click_position(double delay)
{
    simulation sim = make((setup){ 48000, 48000, 0, 0, 512, 512 });
    sim.impulse_at = 96000;
    rt_route_set_delay(sim.route, delay);
    run(&sim, 4.0);
    long best = 0;
    for (size_t i = 0; i < sim.count; i++) {
        if (fabsf(sim.output[i]) > fabsf(sim.output[best])) { best = (long)i; }
    }
    // A click that falls halfway between two samples peaks at 2 / pi.
    CHECK(fabsf(sim.output[best]) > 0.6f, "the click comes through at %f", (double)sim.output[best]);
    finish(&sim);
    return best;
}

static void test_delay(void)
{
    long base = click_position(0.0);
    CHECK(base - 96000 > 0 && base - 96000 < 1600, "plain latency is %ld frames", base - 96000);
    printf("  plain latency %.1f ms\n", (double)(base - 96000) / 48.0);
    for (int ms = 5; ms <= 500; ms *= 10) {
        long moved = click_position(ms / 1000.0) - base;
        CHECK(labs(moved - ms * 48L) <= 2, "a delay of %d ms gives %.2f ms", ms, (double)moved / 48.0);
    }

    // Changes while playing move the sound without a click and without running dry.
    simulation sim = make((setup){ 48000, 48000, 50, -50, 512, 512 });
    run(&sim, 2.0);
    size_t from = sim.count;
    const double delays[] = { 0.1, 0.5, 0.02, 0.0, 0.003 };
    for (int i = 0; i < 5; i++) {
        rt_route_set_delay(sim.route, delays[i]);
        run(&sim, 1.0);
    }
    rt_route_stats stats = rt_route_get_stats(sim.route);
    CHECK(stats.jumps == 5 && stats.underruns == 0, "%llu jumps, %llu underruns", stats.jumps, stats.underruns);
    double rough = roughness(sim.output + from, sim.count - from) / clean_tone_roughness(0.5, 1000.0, 48000.0);
    CHECK(rough < 1.1, "a delay change clicks: %.2f", rough);
    finish(&sim);
}

static void test_gain(void)
{
    simulation sim = make((setup){ 48000, 48000, 0, 0, 512, 512 });
    run(&sim, 1.0);
    size_t from = sim.count;
    rt_route_set_gain(sim.route, 0.1f);
    run(&sim, 0.5);
    rt_route_set_gain(sim.route, 1.0f);
    run(&sim, 0.5);
    double rough = roughness(sim.output + from, sim.count - from) / clean_tone_roughness(0.5, 1000.0, 48000.0);
    CHECK(rough < 1.15, "a volume change clicks: %.2f", rough);
    rt_route_set_gain(sim.route, NAN);
    run(&sim, 0.5);
    float left = 0;
    for (size_t i = sim.count - 4800; i < sim.count; i++) { left = fmaxf(left, fabsf(sim.output[i])); }
    CHECK(left == 0.0f, "volume 0 is silent, not %g", (double)left);
    finish(&sim);
}

static void test_interruptions(void)
{
    // The source stops for a while, as a device does when it is unplugged for a moment.
    simulation sim = make((setup){ 48000, 48000, 0, 0, 512, 512 });
    run(&sim, 1.0);
    sim.source_time += 0.5;
    run(&sim, 3.0);
    rt_route_stats stats = rt_route_get_stats(sim.route);
    CHECK(stats.underruns == 1 && stats.playing, "one underrun, then it plays again: %llu", stats.underruns);
    // The sink stops. The buffer must not keep the extra delay.
    sim.sink_time += 1.0;
    run(&sim, 3.0);
    stats = rt_route_get_stats(sim.route);
    CHECK(stats.playing && stats.buffered < 0.04, "%.0f ms stay in the buffer after a pause", stats.buffered * 1000);
    // Longer than the whole ring.
    sim.sink_time += 12.0;
    run(&sim, 14.0);
    stats = rt_route_get_stats(sim.route);
    CHECK(stats.playing && stats.buffered < 0.04, "%.0f ms stay in the buffer after a long pause", stats.buffered * 1000);
    finish(&sim);
}

static void test_guard(void)
{
    simulation quiet = make((setup){ 48000, 48000, 0, 0, 512, 512 });
    quiet.amplitude = 0.2;
    rt_route_set_guard(quiet.route, true);
    run(&quiet, 3.0);
    CHECK(!rt_route_guard_tripped(quiet.route), "a normal level does not trip the guard");
    finish(&quiet);

    simulation loud = make((setup){ 48000, 48000, 0, 0, 512, 512 });
    loud.amplitude = 0.9;
    run(&loud, 2.0);
    CHECK(!rt_route_guard_tripped(loud.route), "the guard is off by default");
    rt_route_set_guard(loud.route, true);
    run(&loud, 0.3);
    CHECK(!rt_route_guard_tripped(loud.route), "a short loud sound passes");
    run(&loud, 0.7);
    CHECK(rt_route_guard_tripped(loud.route), "a howl trips the guard");
    CHECK(loud.output[loud.count - 1] == 0.0f || fabsf(loud.output[loud.count - 1]) < 1e-4f, "and it falls silent");
    rt_route_set_guard(loud.route, false);
    rt_route_reset_guard(loud.route);
    run(&loud, 0.5);
    float peak = 0;
    for (size_t i = loud.count - 480; i < loud.count; i++) { peak = fmaxf(peak, fabsf(loud.output[i])); }
    CHECK(peak > 0.85f, "it plays again after a reset");
    finish(&loud);
}

typedef struct { AudioBufferList list; AudioBuffer more[7]; } buffers;

static void test_devices(void)
{
    enum { N = 256 };
    static float in[2][N * 8], out[8][N * 8];
    // Input and output layouts: channels per buffer.
    static const struct { int buffers, channels; } inputs[] = { { 1, 1 }, { 1, 2 }, { 2, 1 }, { 1, 6 } };
    static const struct { int buffers, channels; uint32_t left, right; } outputs[] = { { 1, 2, 0, 1 }, { 2, 1, 0, 1 }, { 1, 8, 2, 3 }, { 1, 1, 0, 1 } };
    for (int i = 0; i < 4; i++) {
        for (int o = 0; o < 4; o++) {
            rt_source* source = rt_source_create();
            rt_sink* sink = rt_sink_create(outputs[o].left, outputs[o].right);
            rt_route* route = rt_route_create(48000, 48000);
            CHECK(rt_source_add(source, route) && rt_sink_add(sink, route), "add a route");
            buffers bi = { 0 }, bo = { 0 };
            bool mono = inputs[i].buffers * inputs[i].channels == 1;
            for (int cycle = 0; cycle < 40; cycle++) {
                bi.list.mNumberBuffers = (UInt32)inputs[i].buffers;
                for (int b = 0; b < inputs[i].buffers; b++) {
                    for (int f = 0; f < N; f++) {
                        for (int c = 0; c < inputs[i].channels; c++) {
                            int index = b + c;
                            in[b][f * inputs[i].channels + c] = index == 0 ? 0.5f : (index == 1 ? -0.25f : 0.9f);
                        }
                    }
                    bi.list.mBuffers[b] = (AudioBuffer){ (UInt32)inputs[i].channels, (UInt32)(N * inputs[i].channels * 4), in[b] };
                }
                bo.list.mNumberBuffers = (UInt32)outputs[o].buffers;
                for (int b = 0; b < outputs[o].buffers; b++) {
                    for (int f = 0; f < N * outputs[o].channels; f++) { out[b][f] = 77.0f; }
                    bo.list.mBuffers[b] = (AudioBuffer){ (UInt32)outputs[o].channels, (UInt32)(N * outputs[o].channels * 4), out[b] };
                }
                rt_source_io(0, NULL, &bi.list, NULL, NULL, NULL, source);
                rt_sink_io(0, NULL, NULL, NULL, &bo.list, NULL, sink);
            }
            float left = 0.5f, right = mono ? 0.5f : -0.25f;
            int channels = outputs[o].channels;
            for (int c = 0; c < outputs[o].buffers * channels; c++) {
                float got = outputs[o].buffers > 1 ? out[c][N - 1] : out[0][(N - 1) * channels + c];
                float want = outputs[o].buffers * channels == 1 ? 0.5f * (left + right)
                    : (c == (int)outputs[o].left ? left : (c == (int)outputs[o].right ? right : 0.0f));
                CHECK(fabsf(got - want) < 0.001f, "layout %d to %d channel %d: %f, not %f", i, o, c, (double)got, (double)want);
            }
            rt_source_remove(source, route);
            rt_sink_remove(sink, route);
            rt_route_destroy(route);
            rt_source_destroy(source);
            rt_sink_destroy(sink);
        }
    }

    // Two loud routes on one sink stay below full scale, and a NaN never gets through.
    rt_sink* sink = rt_sink_create(0, 1);
    rt_source* source = rt_source_create();
    rt_route* routes[RT_MAX_ROUTES + 1];
    for (int r = 0; r <= RT_MAX_ROUTES; r++) { routes[r] = rt_route_create(48000, 48000); }
    for (int r = 0; r < RT_MAX_ROUTES; r++) { CHECK(rt_sink_add(sink, routes[r]) && rt_source_add(source, routes[r]), "slot %d", r); }
    CHECK(!rt_sink_add(sink, routes[RT_MAX_ROUTES]), "a full sink refuses more");
    float worst = 0;
    bool finite = true;
    for (int cycle = 0; cycle < 100; cycle++) {
        for (int f = 0; f < N; f++) {
            in[0][f * 2] = in[0][f * 2 + 1] = cycle == 50 && f == 9 ? NAN : (float)(0.8 * sin(0.05 * (cycle * N + f)));
        }
        buffers bi = { 0 }, bo = { 0 };
        bi.list.mNumberBuffers = bo.list.mNumberBuffers = 1;
        bi.list.mBuffers[0] = (AudioBuffer){ 2, N * 8, in[0] };
        bo.list.mBuffers[0] = (AudioBuffer){ 2, N * 8, out[0] };
        rt_source_io(0, NULL, &bi.list, NULL, NULL, NULL, source);
        rt_sink_io(0, NULL, NULL, NULL, &bo.list, NULL, sink);
        for (int f = 0; f < N * 2; f++) { finite = finite && isfinite(out[0][f]); worst = fmaxf(worst, fabsf(out[0][f])); }
    }
    CHECK(finite && worst > 0.9f && worst <= 0.9901f, "limiter: peak %f", (double)worst);
    float peak = rt_source_take_peak(source);
    CHECK(fabsf(peak - 0.8f) < 0.001f, "the source's peak: %f", (double)peak);
    CHECK(rt_source_take_peak(source) == 0.0f, "a peak is taken once");
    for (int r = 0; r <= RT_MAX_ROUTES; r++) { rt_source_remove(source, routes[r]); rt_sink_remove(sink, routes[r]); rt_route_destroy(routes[r]); }
    rt_source_destroy(source);
    rt_sink_destroy(sink);

    CHECK(rt_route_create(0, 48000) == NULL && rt_route_create(48000, NAN) == NULL, "a rate that makes no sense is refused");
}

#pragma mark Real threads

static _Atomic(bool) gStop;

static void* source_thread(void* client)
{
    float data[512] = { 0 };
    AudioBufferList list = { 1, { { 2, sizeof(data), data } } };
    while (!atomic_load(&gStop)) { rt_source_io(0, NULL, &list, NULL, NULL, NULL, client); usleep(300); }
    return NULL;
}
static void* sink_thread(void* client)
{
    float data[512];
    AudioBufferList list = { 1, { { 2, sizeof(data), data } } };
    while (!atomic_load(&gStop)) { rt_sink_io(0, NULL, NULL, NULL, &list, NULL, client); usleep(300); }
    return NULL;
}

// Adds, changes and frees routes while both IO threads run. The sanitizers catch any use of
// a freed route and any data race.
static void test_threads(void)
{
    rt_source* source = rt_source_create();
    rt_sink* sink = rt_sink_create(0, 1);
    pthread_t threads[2];
    pthread_create(&threads[0], NULL, source_thread, source);
    pthread_create(&threads[1], NULL, sink_thread, sink);
    bool played = false;
    for (int round = 0; round < 60; round++) {
        rt_route* a = rt_route_create(48000, 48000);
        rt_route* b = rt_route_create(48000, 44100);
        CHECK(rt_sink_add(sink, a) && rt_source_add(source, a) && rt_sink_add(sink, b) && rt_source_add(source, b), "add");
        for (int i = 0; i < 10; i++) {
            rt_route_set_gain(a, (float)i / 10.0f);
            rt_route_set_delay(b, i * 0.001);
            played = played || rt_route_get_stats(a).playing;
            usleep(1500);
        }
        rt_source_remove(source, a); rt_sink_remove(sink, a); rt_route_destroy(a);
        rt_source_remove(source, b); rt_sink_remove(sink, b); rt_route_destroy(b);
    }
    atomic_store(&gStop, true);
    pthread_join(threads[0], NULL);
    pthread_join(threads[1], NULL);
    CHECK(played, "routes played while they changed");
    rt_source_destroy(source);
    rt_sink_destroy(sink);
}

int main(int argc, const char* argv[])
{
    bool threads = argc > 1 && strcmp(argv[1], "threads") == 0;
    if (!threads) {
        test_clocks();
        test_delay();
        test_gain();
        test_interruptions();
        test_guard();
        test_devices();
    } else {
        test_threads();
    }
    if (gFailures > 0) {
        fprintf(stderr, "rt_test: %d of %d checks failed\n", gFailures, gChecks);
        return 1;
    }
    printf("rt_test: all %d checks passed\n", gChecks);
    return 0;
}
