// Loads AudioRouter.driver in this process the way coreaudiod does, through CFPlugIn and the
// factory that Info.plist names, and drives it with a stub host. Nothing is installed and
// coreaudiod is never involved.
//
// Usage: driver_test path/to/AudioRouter.driver
//
// Adapted from the loopback test of Orra Microphone, Copyright (c) 2026 Orra contributors,
// MIT License. See THIRD_PARTY.md.

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>

#include "../AudioRouterDriver.h"

enum { kOutput = 10, kTap = 20, kMic = 30, kFeed = 40 };
enum { kStream = 1, kVolume = 2, kMute = 3 };
enum { kChannels = 2, kRing = 16384, kCycle = 512, kMaxFrames = 4096 };
static const AudioObjectPropertyScope kGlobal = kAudioObjectPropertyScopeGlobal;
static const AudioObjectPropertyScope kIn = kAudioObjectPropertyScopeInput;
static const AudioObjectPropertyScope kOut = kAudioObjectPropertyScopeOutput;

static int gChecks = 0, gFailures = 0;
#define CHECK(condition, ...) \
    do { gChecks++; if (!(condition)) { gFailures++; fprintf(stderr, "FAIL line %d: ", __LINE__); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); } } while (0)

#pragma mark Stub host

static int gNotifications = 0;
static Float32 gStoredVolume = -1.0f;

static OSStatus HostPropertiesChanged(AudioServerPlugInHostRef h, AudioObjectID o, UInt32 n, const AudioObjectPropertyAddress* a)
{
    (void)h; (void)o; (void)n; (void)a;
    gNotifications++;
    return 0;
}
static OSStatus HostCopyFromStorage(AudioServerPlugInHostRef h, CFStringRef key, CFPropertyListRef* outData)
{
    (void)h;
    *outData = NULL;
    // The mic starts with a stored volume, the output without one.
    if (CFStringCompare(key, CFSTR("volume.mic"), 0) == kCFCompareEqualTo) {
        Float32 stored = 0.5f;
        *outData = CFNumberCreate(NULL, kCFNumberFloat32Type, &stored);
    }
    return 0;
}
static OSStatus HostWriteToStorage(AudioServerPlugInHostRef h, CFStringRef key, CFPropertyListRef data)
{
    (void)h; (void)key;
    CFNumberGetValue((CFNumberRef)data, kCFNumberFloat32Type, &gStoredVolume);
    return 0;
}
static OSStatus HostDelete(AudioServerPlugInHostRef h, CFStringRef key) { (void)h; (void)key; return 0; }
static OSStatus HostRequestChange(AudioServerPlugInHostRef h, AudioObjectID o, UInt64 a, void* i) { (void)h; (void)o; (void)a; (void)i; return 0; }
static AudioServerPlugInHostInterface gHost = { HostPropertiesChanged, HostCopyFromStorage, HostWriteToStorage, HostDelete, HostRequestChange };

#pragma mark Property helpers

static AudioServerPlugInDriverRef gDriver;

static OSStatus Get(AudioObjectID object, AudioObjectPropertySelector selector, AudioObjectPropertyScope scope, UInt32 qualifierSize, const void* qualifier, UInt32 size, UInt32* outSize, void* outData)
{
    AudioObjectPropertyAddress address = { selector, scope, kAudioObjectPropertyElementMain };
    return (*gDriver)->GetPropertyData(gDriver, object, 0, &address, qualifierSize, qualifier, size, outSize, outData);
}
static OSStatus Set(AudioObjectID object, AudioObjectPropertySelector selector, UInt32 size, const void* data)
{
    AudioObjectPropertyAddress address = { selector, kGlobal, kAudioObjectPropertyElementMain };
    return (*gDriver)->SetPropertyData(gDriver, object, 0, &address, 0, NULL, size, data);
}
static UInt32 GetUInt32(AudioObjectID object, AudioObjectPropertySelector selector, AudioObjectPropertyScope scope)
{
    UInt32 value = 0xFFFFFFFF, size = 0;
    OSStatus status = Get(object, selector, scope, 0, NULL, sizeof(value), &size, &value);
    CHECK(status == 0 && size == sizeof(value), "property %u of object %u: status %d", selector, object, (int)status);
    return value;
}
static Float32 GetFloat(AudioObjectID object, AudioObjectPropertySelector selector)
{
    Float32 value = NAN;
    UInt32 size = 0;
    CHECK(Get(object, selector, kGlobal, 0, NULL, sizeof(value), &size, &value) == 0, "float property of %u", object);
    return value;
}
static bool StringIs(AudioObjectID object, AudioObjectPropertySelector selector, const char* expected)
{
    CFStringRef value = NULL;
    UInt32 size = 0;
    if (Get(object, selector, kGlobal, 0, NULL, sizeof(value), &size, &value) != 0 || value == NULL) {
        return false;
    }
    char buffer[256];
    bool ok = CFStringGetCString(value, buffer, sizeof(buffer), kCFStringEncodingUTF8) && strcmp(buffer, expected) == 0;
    CFRelease(value);
    return ok;
}
static UInt32 IDList(AudioObjectID object, AudioObjectPropertySelector selector, AudioObjectPropertyScope scope, AudioObjectID ids[8])
{
    UInt32 size = 0;
    CHECK(Get(object, selector, scope, 0, NULL, 8 * sizeof(AudioObjectID), &size, ids) == 0, "ID list of %u", object);
    AudioObjectPropertyAddress address = { selector, scope, kAudioObjectPropertyElementMain };
    UInt32 announced = 0;
    CHECK((*gDriver)->GetPropertyDataSize(gDriver, object, 0, &address, 0, NULL, &announced) == 0 && announced == size, "announced size of the ID list of %u", object);
    return size / (UInt32)sizeof(AudioObjectID);
}

#pragma mark Tests

static void CheckDevices(void)
{
    static const struct { AudioObjectID id; const char* name; const char* uid; bool input, hidden; } expected[4] = {
        { kOutput, "Router Output",     kRouterOutputUID,    false, false },
        { kTap,    "Router Output Tap", kRouterOutputTapUID, true,  true  },
        { kMic,    "Router Mic",        kRouterMicUID,       true,  false },
        { kFeed,   "Router Mic Feed",   kRouterMicFeedUID,   false, true  },
    };
    AudioObjectID ids[8] = { 0 };
    CHECK(IDList(kAudioObjectPlugInObject, kAudioPlugInPropertyDeviceList, kGlobal, ids) == 4, "four devices");
    CHECK(IDList(kAudioObjectPlugInObject, kAudioObjectPropertyOwnedObjects, kGlobal, ids) == 4, "the plug in owns four devices");

    for (int i = 0; i < 4; i++) {
        AudioObjectID device = expected[i].id;
        AudioObjectPropertyScope mine = expected[i].input ? kIn : kOut, other = expected[i].input ? kOut : kIn;
        CHECK(ids[i] == device, "device %d has ID %u", i, device);
        CHECK(StringIs(device, kAudioObjectPropertyName, expected[i].name), "name of %s", expected[i].name);
        CHECK(StringIs(device, kAudioDevicePropertyDeviceUID, expected[i].uid), "UID of %s", expected[i].name);
        CHECK(GetUInt32(device, kAudioDevicePropertyIsHidden, kGlobal) == (expected[i].hidden ? 1 : 0), "hidden flag of %s", expected[i].name);
        CHECK(GetUInt32(device, kAudioDevicePropertyDeviceCanBeDefaultDevice, mine) == (expected[i].hidden ? 0 : 1), "%s as the default", expected[i].name);
        CHECK(GetUInt32(device, kAudioDevicePropertyDeviceCanBeDefaultDevice, other) == 0, "%s as the default of the other side", expected[i].name);

        CFStringRef uid = CFStringCreateWithCString(NULL, expected[i].uid, kCFStringEncodingUTF8);
        AudioObjectID translated = 0;
        UInt32 size = 0;
        CHECK(Get(kAudioObjectPlugInObject, kAudioPlugInPropertyTranslateUIDToDevice, kGlobal, sizeof(uid), &uid, sizeof(translated), &size, &translated) == 0 && translated == device, "UID lookup of %s", expected[i].name);
        CFRelease(uid);

        AudioObjectID list[8];
        CHECK(IDList(device, kAudioDevicePropertyStreams, mine, list) == 1 && list[0] == device + kStream, "stream of %s", expected[i].name);
        CHECK(IDList(device, kAudioDevicePropertyStreams, other, list) == 0, "%s has one direction", expected[i].name);
        CHECK(GetUInt32(device + kStream, kAudioStreamPropertyDirection, kGlobal) == (expected[i].input ? 1 : 0), "direction of %s", expected[i].name);
        CHECK(IDList(device, kAudioObjectPropertyControlList, kGlobal, list) == (expected[i].hidden ? 0 : 2), "controls of %s", expected[i].name);
        CHECK(IDList(device, kAudioObjectPropertyOwnedObjects, kGlobal, list) == (expected[i].hidden ? 1 : 3), "objects of %s", expected[i].name);

        AudioStreamBasicDescription format;
        CHECK(Get(device + kStream, kAudioStreamPropertyVirtualFormat, kGlobal, 0, NULL, sizeof(format), &size, &format) == 0
              && format.mSampleRate == 48000.0 && format.mChannelsPerFrame == 2 && format.mBitsPerChannel == 32
              && (format.mFormatFlags & kAudioFormatFlagIsFloat), "format of %s", expected[i].name);
    }

    CFStringRef unknown = CFSTR("some.other.device");
    AudioObjectID translated = 1;
    UInt32 size = 0;
    CHECK(Get(kAudioObjectPlugInObject, kAudioPlugInPropertyTranslateUIDToDevice, kGlobal, sizeof(unknown), &unknown, sizeof(translated), &size, &translated) == 0 && translated == 0, "an unknown UID finds nothing");
}

// Asks every object for a wide set of properties. What HasProperty promises must have a size
// that matches the data, and a buffer one byte short must never be written past.
static void CheckEveryProperty(void)
{
    static const AudioObjectPropertySelector selectors[] = {
        'bcls', 'clas', 'stdv', 'lnam', 'lmak', 'ownd', 'dev#', 'uidd', 'rsrc', 'ctrl', 'uid ', 'muid', 'tran', 'akin', 'clkd',
        'livn', 'goin', 'stm#', 'nsrt', 'nsr#', 'hidn', 'ring', 'dflt', 'sflt', 'ltnc', 'saft', 'dch2', 'sact', 'sdir', 'term',
        'schn', 'sfmt', 'pft ', 'sfma', 'pfta', 'cscp', 'celm', 'lcsv', 'lcdv', 'lcdr', 'lcsd', 'lcds', 'bcvl', 'zzzz', 'icon',
    };
    const AudioObjectPropertyScope scopes[3] = { kGlobal, kIn, kOut };
    int found = 0;
    for (AudioObjectID object = 0; object < 60; object++) {
        for (size_t s = 0; s < sizeof(selectors) / sizeof(selectors[0]); s++) {
            for (int c = 0; c < 3; c++) {
                AudioObjectPropertyAddress address = { selectors[s], scopes[c], kAudioObjectPropertyElementMain };
                UInt32 size = 0, written = 0;
                UInt8 data[256];
                memset(data, 0, sizeof(data));
                OSStatus sizeStatus = (*gDriver)->GetPropertyDataSize(gDriver, object, 0, &address, 0, NULL, &size);
                if (!(*gDriver)->HasProperty(gDriver, object, 0, &address)) {
                    CHECK(sizeStatus != 0, "object %u has a size for a property it does not have", object);
                    continue;
                }
                found++;
                CFStringRef uid = CFSTR("x");
                OSStatus status = (*gDriver)->GetPropertyData(gDriver, object, 0, &address, sizeof(uid), &uid, size, &written, data);
                CHECK(sizeStatus == 0 && status == 0 && written == size, "object %u property %u: %d, %u of %u bytes", object, selectors[s], (int)status, written, size);
                bool isString = selectors[s] == 'lnam' || selectors[s] == 'lmak' || selectors[s] == 'uid ' || selectors[s] == 'muid' || selectors[s] == 'rsrc';
                if (isString && status == 0) {
                    CFTypeRef value;
                    memcpy(&value, data, sizeof(value));
                    CFRelease(value);
                }
                if (size > 0) {
                    memset(data, 0xAA, sizeof(data));
                    written = 0;
                    (void)(*gDriver)->GetPropertyData(gDriver, object, 0, &address, sizeof(uid), &uid, size - 1, &written, data);
                    CHECK(written < size && data[size - 1] == 0xAA, "object %u property %u writes past a short buffer", object, selectors[s]);
                }
            }
        }
    }
    CHECK(found > 200, "only %d properties answered", found);
}

static float gBuffer[kMaxFrames * kChannels];

static OSStatus IO(AudioObjectID device, SInt64 start, UInt32 frames)
{
    AudioServerPlugInIOCycleInfo cycle;
    memset(&cycle, 0, sizeof(cycle));
    cycle.mOutputTime.mSampleTime = (Float64)start;
    cycle.mInputTime.mSampleTime = (Float64)start;
    bool input = device == kTap || device == kMic;
    return (*gDriver)->DoIOOperation(gDriver, device, device + kStream, 1, input ? kAudioServerPlugInIOOperationReadInput : kAudioServerPlugInIOOperationWriteMix, frames, &cycle, gBuffer, NULL);
}

static float Sample(SInt64 frame, int channel)
{
    return (float)((frame % 100000) + 1) * (channel == 0 ? 1.0f : -1.0f);
}
static void Write(AudioObjectID device, SInt64 start, UInt32 frames)
{
    for (UInt32 f = 0; f < frames; f++) {
        for (int c = 0; c < kChannels; c++) {
            gBuffer[f * kChannels + c] = Sample(start + f, c);
        }
    }
    CHECK(IO(device, start, frames) == 0, "write to %u", device);
}
// Counts samples that differ from the signal in [from, to) and silence elsewhere.
static int Wrong(AudioObjectID device, SInt64 start, UInt32 frames, SInt64 from, SInt64 to)
{
    for (UInt32 i = 0; i < frames * kChannels; i++) {
        gBuffer[i] = 12345.0f;
    }
    CHECK(IO(device, start, frames) == 0, "read from %u", device);
    int wrong = 0;
    for (UInt32 f = 0; f < frames; f++) {
        SInt64 frame = start + f;
        for (int c = 0; c < kChannels; c++) {
            float expected = frame >= from && frame < to ? Sample(frame, c) : 0.0f;
            wrong += gBuffer[f * kChannels + c] != expected;
        }
    }
    return wrong;
}

static void CheckCable(AudioObjectID writer, AudioObjectID reader)
{
    CHECK((*gDriver)->StartIO(gDriver, reader, 1) == 0 && (*gDriver)->StartIO(gDriver, writer, 1) == 0, "start IO");
    CHECK(Wrong(reader, 0, kCycle, 0, 0) == 0, "silence before the first write");

    // IO cycles as the HAL runs them, output a cycle ahead of now and input a cycle behind.
    int wrong = 0;
    SInt64 first = 2 * kCycle;
    for (SInt64 now = kCycle; now < 3 * kRing; now += kCycle) {
        Write(writer, now + kCycle, kCycle);
        wrong += Wrong(reader, now - kCycle, kCycle, first, now + 2 * kCycle);
    }
    CHECK(wrong == 0, "sound across the ring: %d wrong samples", wrong);

    SInt64 straddle = 4 * kRing - 100, end = straddle + 300;
    Write(writer, straddle, 300);
    CHECK(Wrong(reader, straddle, 300, straddle, end) == 0, "copy across the wrap");
    CHECK(Wrong(reader, end, kCycle, 0, 0) == 0, "silence after playback stops");
    CHECK(Wrong(reader, end + 2 * kRing, kCycle, 0, 0) == 0, "silence long after playback stops");

    SInt64 resume = end + 3000;
    Write(writer, resume, kCycle);
    CHECK(Wrong(reader, end, 3000, 0, 0) == 0, "the gap is silent");
    CHECK(Wrong(reader, resume, kCycle, resume, resume + kCycle) == 0, "sound after the gap");

    // The writer restarts while the reader keeps running, as when a call app comes and goes.
    // The timeline goes on and what the reader already has stays valid.
    Float64 before = 0, after = 0;
    UInt64 host = 0, seed = 0;
    CHECK((*gDriver)->GetZeroTimeStamp(gDriver, reader, 1, &before, &host, &seed) == 0 && host <= mach_absolute_time() && fmod(before, kRing) == 0, "zero time stamp");
    CHECK((*gDriver)->StopIO(gDriver, writer, 1) == 0 && (*gDriver)->StartIO(gDriver, writer, 1) == 0, "restart the writer");
    CHECK(Wrong(reader, resume, kCycle, resume, resume + kCycle) == 0, "a restart of one side keeps the ring");
    CHECK((*gDriver)->GetZeroTimeStamp(gDriver, writer, 1, &after, &host, &seed) == 0 && after >= before, "both sides share the clock");

    CHECK((*gDriver)->StopIO(gDriver, writer, 1) == 0 && (*gDriver)->StopIO(gDriver, reader, 1) == 0, "stop IO");
    CHECK((*gDriver)->StopIO(gDriver, writer, 1) != 0, "stop without start is refused");

    // A new start has nothing left over from before.
    CHECK((*gDriver)->StartIO(gDriver, reader, 1) == 0, "start again");
    CHECK(Wrong(reader, resume, kCycle, 0, 0) == 0, "no old sound after a restart");
    CHECK((*gDriver)->StopIO(gDriver, reader, 1) == 0, "stop again");
}

static void CheckCablesAreSeparate(void)
{
    const AudioObjectID devices[4] = { kOutput, kTap, kMic, kFeed };
    for (int i = 0; i < 4; i++) { (*gDriver)->StartIO(gDriver, devices[i], 1); }
    Write(kOutput, 1024, kCycle);
    CHECK(Wrong(kMic, 1024, kCycle, 0, 0) == 0, "system sound never reaches the mic");
    Write(kFeed, 4096, kCycle);
    CHECK(Wrong(kTap, 4096, kCycle, 0, 0) == 0, "the mic never reaches the system output");
    for (int i = 0; i < 4; i++) { (*gDriver)->StopIO(gDriver, devices[i], 1); }
}

static void SetVolume(AudioObjectID device, Float32 scalar)
{
    CHECK(Set(device + kVolume, kAudioLevelControlPropertyScalarValue, sizeof(scalar), &scalar) == 0, "set the volume of %u", device);
}

// Plays a constant 1.0 through a cable and returns the first and last sample that come out.
static void Constant(AudioObjectID writer, AudioObjectID reader, SInt64 start, float* outFirst, float* outLast)
{
    for (int i = 0; i < kCycle * kChannels; i++) { gBuffer[i] = 1.0f; }
    IO(writer, start, kCycle);
    IO(reader, start, kCycle);
    *outFirst = gBuffer[0];
    *outLast = gBuffer[kCycle * kChannels - 1];
}

// Router Mic applies its volume. Router Output only keeps it for the app.
static void CheckVolume(AudioObjectID device, AudioObjectID writer, AudioObjectID reader, bool applies)
{
    float first, last;
    const float half = applies ? 0.25f : 1.0f, silent = applies ? 0.0f : 1.0f;
    SetVolume(device, 1.0f);
    (*gDriver)->StartIO(gDriver, writer, 1);
    (*gDriver)->StartIO(gDriver, reader, 1);
    Constant(writer, reader, 0, &first, &last);
    CHECK(first == 1.0f && last == 1.0f, "full volume changes nothing");

    int notified = gNotifications;
    SetVolume(device, 0.5f);
    CHECK(gNotifications == notified + 1 && gStoredVolume == 0.5f, "a change is announced and stored");
    SetVolume(device, 0.5f);
    CHECK(gNotifications == notified + 1, "no change, no announcement");
    CHECK(fabsf(GetFloat(device + kVolume, kAudioLevelControlPropertyDecibelValue) + 12.04f) < 0.01f, "half the slider is -12 dB");
    Constant(writer, reader, kCycle, &first, &last);
    CHECK(first > 0.99f && fabsf(last - half) < 1e-4f, "the volume moves over a buffer: %f to %f", first, last);
    Constant(writer, reader, 2 * kCycle, &first, &last);
    CHECK(fabsf(first - half) < 1e-4f && fabsf(last - half) < 1e-4f, "then it stays");

    UInt32 on = 1, off = 0;
    CHECK(Set(device + kMute, kAudioBooleanControlPropertyValue, sizeof(on), &on) == 0, "mute");
    Constant(writer, reader, 3 * kCycle, &first, &last);
    Constant(writer, reader, 4 * kCycle, &first, &last);
    CHECK(first == silent && last == silent, "muted is silent where the volume applies");
    CHECK(Set(device + kMute, kAudioBooleanControlPropertyValue, sizeof(off), &off) == 0, "unmute");

    SetVolume(device, NAN);
    CHECK(GetFloat(device + kVolume, kAudioLevelControlPropertyScalarValue) == 0.0f, "a NaN volume becomes 0");
    SetVolume(device, 7.0f);
    CHECK(GetFloat(device + kVolume, kAudioLevelControlPropertyScalarValue) == 1.0f, "a volume above 1 becomes 1");
    Float32 decibels = -200.0f;
    CHECK(Set(device + kVolume, kAudioLevelControlPropertyDecibelValue, sizeof(decibels), &decibels) == 0
          && GetFloat(device + kVolume, kAudioLevelControlPropertyScalarValue) == 0.0f, "below the range is 0");
    SetVolume(device, 1.0f);
    (*gDriver)->StopIO(gDriver, writer, 1);
    (*gDriver)->StopIO(gDriver, reader, 1);
}

#pragma mark Two threads on one cable

static _Atomic(SInt64) gNow;
static _Atomic(bool) gStop;

static void* ReaderThread(void* result)
{
    float buffer[kCycle * kChannels];
    int wrong = 0;
    SInt64 last = -1;
    while (!atomic_load(&gStop)) {
        SInt64 start = atomic_load(&gNow) - 4 * kCycle;
        if (start < 4 * kCycle || start == last) {
            continue;
        }
        last = start;
        AudioServerPlugInIOCycleInfo cycle;
        memset(&cycle, 0, sizeof(cycle));
        cycle.mInputTime.mSampleTime = (Float64)start;
        (*gDriver)->DoIOOperation(gDriver, kTap, kTap + kStream, 1, kAudioServerPlugInIOOperationReadInput, kCycle, &cycle, buffer, NULL);
        // Skip the check when this thread fell so far behind that the ring moved on.
        if (atomic_load(&gNow) - start > kRing - 8 * kCycle) {
            continue;
        }
        for (UInt32 f = 0; f < kCycle; f++) {
            wrong += buffer[f * kChannels] != Sample(start + f, 0);
        }
    }
    *(int*)result = wrong;
    return NULL;
}

static void CheckThreads(void)
{
    (*gDriver)->StartIO(gDriver, kTap, 1);
    (*gDriver)->StartIO(gDriver, kOutput, 1);
    atomic_store(&gNow, 0);
    int wrong = -1;
    pthread_t reader;
    pthread_create(&reader, NULL, ReaderThread, &wrong);
    for (SInt64 now = 0; now < 20000 * (SInt64)kCycle; now += kCycle) {
        Write(kOutput, now, kCycle);
        atomic_store(&gNow, now + kCycle);
        for (volatile int spin = 0; spin < 2000; spin++) { }
    }
    atomic_store(&gStop, true);
    pthread_join(reader, NULL);
    CHECK(wrong == 0, "%d wrong samples with two threads", wrong);
    (*gDriver)->StopIO(gDriver, kOutput, 1);
    (*gDriver)->StopIO(gDriver, kTap, 1);
}

int main(int argc, const char* argv[])
{
    if (argc != 2) {
        fprintf(stderr, "usage: %s path/to/AudioRouter.driver\n", argv[0]);
        return 2;
    }
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8*)argv[1], (CFIndex)strlen(argv[1]), true);
    CFPlugInRef plugIn = url != NULL ? CFPlugInCreate(NULL, url) : NULL;
    CFArrayRef factories = plugIn != NULL ? CFPlugInFindFactoriesForPlugInType(kAudioServerPlugInTypeUUID) : NULL;
    if (factories == NULL || CFArrayGetCount(factories) != 1) {
        fprintf(stderr, "FAIL: %s does not open as an Audio Server plug in\n", argv[1]);
        return 1;
    }
    IUnknownVTbl** unknown = (IUnknownVTbl**)CFPlugInInstanceCreate(NULL, (CFUUIDRef)CFArrayGetValueAtIndex(factories, 0), kAudioServerPlugInTypeUUID);
    void* driver = NULL;
    if (unknown == NULL || (*unknown)->QueryInterface(unknown, CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID), &driver) != S_OK || driver == NULL) {
        fprintf(stderr, "FAIL: no driver interface\n");
        return 1;
    }
    gDriver = (AudioServerPlugInDriverRef)driver;
    CHECK((*gDriver)->Initialize(gDriver, &gHost) == 0, "initialize");
    CHECK(GetFloat(kMic + kVolume, kAudioLevelControlPropertyScalarValue) == 0.5f, "the stored volume comes back");
    CHECK(GetFloat(kOutput + kVolume, kAudioLevelControlPropertyScalarValue) == 1.0f, "full volume without a stored one");
    SetVolume(kMic, 1.0f);

    CheckDevices();
    CheckEveryProperty();
    CheckCable(kOutput, kTap);
    CheckCable(kFeed, kMic);
    CheckCablesAreSeparate();
    CheckVolume(kOutput, kOutput, kTap, false);
    CheckVolume(kMic, kFeed, kMic, true);
    CheckThreads();

    if (gFailures > 0) {
        fprintf(stderr, "driver_test: %d of %d checks failed\n", gFailures, gChecks);
        return 1;
    }
    printf("driver_test: all %d checks passed\n", gChecks);
    return 0;
}
