// Audio Router driver: two virtual audio cables for macOS.
//
// An Audio Server plug in that coreaudiod loads. It publishes four devices in two pairs.
// What is played to the output device of a pair comes back on its input device.
//
//   Router Output       (apps play here)     -> Router Output Tap  (hidden, the app reads it)
//   Router Mic Feed     (hidden, app writes) -> Router Mic         (apps record from here)
//
// The hidden devices do not show up in any list. The app finds them by their UID. All the
// routing happens in the app; the driver only carries sound. It applies the volume and mute of
// Router Mic. Those of Router Output are for the app to read and apply, because the app may
// also pass the sound on at full level.
//
// The IO functions run on the real time threads of coreaudiod. They never allocate, never
// lock and never log. They use only atomics and buffers in static storage.
//
// Adapted from the Orra Microphone driver, Copyright (c) 2026 Orra contributors, MIT
// License. See THIRD_PARTY.md. Changes Copyright (c) 2026 audio-router contributors, MIT
// License.

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <string.h>

#include "AudioRouterDriver.h"

#pragma mark Configuration

#define kManufacturer       "Audio Router"
#define kSampleRate         48000.0
#define kChannelCount       2u
#define kBytesPerFrame      (kChannelCount * (UInt32)sizeof(Float32))

// The ring holds 16384 frames, about 340 ms. The zero time stamp period is the same length,
// so one zero time stamp marks one trip around the ring.
#define kRingFrames         16384u

#define kMinimumDecibels    (-64.0f)

enum { kCableCount = 2, kDeviceCount = 4 };

// Every device owns a block of ten object IDs: 10 is the first device, 11 its stream, 12 its
// volume and 13 its mute. kAudioObjectPlugInObject (1) is the plug in itself.
enum { kPart_Device = 0, kPart_Stream = 1, kPart_Volume = 2, kPart_Mute = 3, kPart_Count = 4 };

typedef struct {
    CFStringRef name;
    CFStringRef uid;
    CFStringRef streamName;
    CFStringRef storageKey;     // Where coreaudiod keeps the volume. NULL without controls.
    UInt32      cable;
    bool        isInput;
    bool        isHidden;
} DeviceInfo;

static const DeviceInfo kDevices[kDeviceCount] = {
    { CFSTR("Router Output"),     CFSTR(kRouterOutputUID),    CFSTR("Router Output"),     CFSTR("volume.output"), 0, false, false },
    { CFSTR("Router Output Tap"), CFSTR(kRouterOutputTapUID), CFSTR("Router Output Tap"), NULL,                   0, true,  true  },
    { CFSTR("Router Mic"),        CFSTR(kRouterMicUID),       CFSTR("Router Mic"),        CFSTR("volume.mic"),    1, true,  false },
    { CFSTR("Router Mic Feed"),   CFSTR(kRouterMicFeedUID),   CFSTR("Router Mic Feed"),   NULL,                   1, false, true  },
};

#pragma mark State

// The control threads change this state under gStateMutex. The IO threads never take the
// mutex, they read only the atomics.
static pthread_mutex_t          gStateMutex = PTHREAD_MUTEX_INITIALIZER;
static AudioServerPlugInHostRef gHost = NULL;
static UInt32                   gRunningCount[kDeviceCount];
static bool                     gStreamActive[kDeviceCount] = { true, true, true, true };
static Float64                  gHostTicksPerPeriod = 0.0;
static _Atomic(ULONG)           gRefCount = 0;

static _Atomic(Float32)         gScalar[kDeviceCount] = { 1.0f, 1.0f, 1.0f, 1.0f };
static _Atomic(bool)            gMuted[kDeviceCount];
// The gain at the end of the last buffer. Only the IO thread of the device touches it.
static Float32                  gAppliedGain[kDeviceCount] = { 1.0f, 1.0f, 1.0f, 1.0f };

// One cable. Its two devices share the clock and the ring. Frame f of the timeline lives at
// index f modulo kRingFrames. writeEnd is one past the last sample time written. Frames at
// or past it, or a whole ring or more before it, read as silence.
typedef struct {
    _Atomic(UInt64) anchorHostTime;
    _Atomic(SInt64) writeEnd;
    Float32         ring[kRingFrames * kChannelCount];
} Cable;
static Cable gCables[kCableCount];

#pragma mark Object IDs

static AudioObjectID ObjectID(UInt32 inDevice, UInt32 inPart)
{
    return 10 * (inDevice + 1) + inPart;
}

static bool HasControls(UInt32 inDevice)
{
    return kDevices[inDevice].storageKey != NULL;
}

static bool FindObject(AudioObjectID inObjectID, UInt32* outDevice, UInt32* outPart)
{
    if (inObjectID < 10) {
        return false;
    }
    UInt32 device = inObjectID / 10 - 1;
    UInt32 part = inObjectID % 10;
    if (device >= kDeviceCount || part >= kPart_Count) {
        return false;
    }
    if (part >= kPart_Volume && !HasControls(device)) {
        return false;
    }
    *outDevice = device;
    *outPart = part;
    return true;
}

static bool FindDevice(AudioObjectID inObjectID, UInt32* outDevice)
{
    UInt32 part;
    return FindObject(inObjectID, outDevice, &part) && part == kPart_Device;
}

#pragma mark Volume

// The slider position squared is the gain, which feels even to the ear.
static Float32 GainFromScalar(Float32 inScalar)
{
    return inScalar * inScalar;
}

static Float32 DecibelsFromScalar(Float32 inScalar)
{
    if (inScalar <= 0.0f) {
        return kMinimumDecibels;
    }
    Float32 decibels = 40.0f * log10f(inScalar);
    return decibels < kMinimumDecibels ? kMinimumDecibels : (decibels > 0.0f ? 0.0f : decibels);
}

static Float32 ScalarFromDecibels(Float32 inDecibels)
{
    if (!(inDecibels > kMinimumDecibels)) {
        return 0.0f;
    }
    return inDecibels >= 0.0f ? 1.0f : powf(10.0f, inDecibels / 40.0f);
}

static Float32 ClampScalar(Float32 inScalar)
{
    // Written so that a NaN becomes 0.
    if (!(inScalar > 0.0f)) {
        return 0.0f;
    }
    return inScalar > 1.0f ? 1.0f : inScalar;
}

static Float32 TargetGain(UInt32 inDevice)
{
    if (atomic_load_explicit(&gMuted[inDevice], memory_order_relaxed)) {
        return 0.0f;
    }
    return GainFromScalar(atomic_load_explicit(&gScalar[inDevice], memory_order_relaxed));
}

// Applies the volume of a device to a buffer, moving over the length of the buffer from the
// last gain to the new one so that a volume change does not click.
static void ApplyGain(UInt32 inDevice, Float32* ioBuffer, UInt32 inFrames)
{
    Float32 from = gAppliedGain[inDevice];
    Float32 to = TargetGain(inDevice);
    gAppliedGain[inDevice] = to;
    if (inFrames == 0 || (from == 1.0f && to == 1.0f)) {
        return;
    }
    Float32 step = (to - from) / (Float32)inFrames;
    for (UInt32 frame = 0; frame < inFrames; frame++) {
        Float32 gain = from + step * (Float32)(frame + 1);
        for (UInt32 channel = 0; channel < kChannelCount; channel++) {
            ioBuffer[frame * kChannelCount + channel] *= gain;
        }
    }
}

#pragma mark Forward declarations

static HRESULT  Router_QueryInterface(void* inDriver, REFIID inUUID, LPVOID* outInterface);
static ULONG    Router_AddRef(void* inDriver);
static ULONG    Router_Release(void* inDriver);
static OSStatus Router_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost);
static OSStatus Router_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription, const AudioServerPlugInClientInfo* inClientInfo, AudioObjectID* outDeviceObjectID);
static OSStatus Router_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID);
static OSStatus Router_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo);
static OSStatus Router_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo);
static OSStatus Router_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo);
static OSStatus Router_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo);
static Boolean  Router_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress);
static OSStatus Router_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, Boolean* outIsSettable);
static OSStatus Router_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32* outDataSize);
static OSStatus Router_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, UInt32* outDataSize, void* outData);
static OSStatus Router_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, const void* inData);
static OSStatus Router_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus Router_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus Router_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, Float64* outSampleTime, UInt64* outHostTime, UInt64* outSeed);
static OSStatus Router_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, Boolean* outWillDo, Boolean* outWillDoInPlace);
static OSStatus Router_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo);
static OSStatus Router_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo, void* ioMainBuffer, void* ioSecondaryBuffer);
static OSStatus Router_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo);

static AudioServerPlugInDriverInterface gDriverInterface = {
    ._reserved                          = NULL,
    .QueryInterface                     = Router_QueryInterface,
    .AddRef                             = Router_AddRef,
    .Release                            = Router_Release,
    .Initialize                         = Router_Initialize,
    .CreateDevice                       = Router_CreateDevice,
    .DestroyDevice                      = Router_DestroyDevice,
    .AddDeviceClient                    = Router_AddDeviceClient,
    .RemoveDeviceClient                 = Router_RemoveDeviceClient,
    .PerformDeviceConfigurationChange   = Router_PerformDeviceConfigurationChange,
    .AbortDeviceConfigurationChange     = Router_AbortDeviceConfigurationChange,
    .HasProperty                        = Router_HasProperty,
    .IsPropertySettable                 = Router_IsPropertySettable,
    .GetPropertyDataSize                = Router_GetPropertyDataSize,
    .GetPropertyData                    = Router_GetPropertyData,
    .SetPropertyData                    = Router_SetPropertyData,
    .StartIO                            = Router_StartIO,
    .StopIO                             = Router_StopIO,
    .GetZeroTimeStamp                   = Router_GetZeroTimeStamp,
    .WillDoIOOperation                  = Router_WillDoIOOperation,
    .BeginIOOperation                   = Router_BeginIOOperation,
    .DoIOOperation                      = Router_DoIOOperation,
    .EndIOOperation                     = Router_EndIOOperation,
};
static AudioServerPlugInDriverInterface* gDriverInterfacePtr = &gDriverInterface;
static AudioServerPlugInDriverRef gDriverRef = &gDriverInterfacePtr;

#pragma mark Factory

// Info.plist names this function under CFPlugInFactories. coreaudiod calls it and gets the
// one driver object back.
__attribute__((visibility("default")))
void* AudioRouterDriver_Create(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID);

void* AudioRouterDriver_Create(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID)
{
    (void)inAllocator;
    if (inRequestedTypeUUID != NULL && CFEqual(inRequestedTypeUUID, kAudioServerPlugInTypeUUID)) {
        return gDriverRef;
    }
    return NULL;
}

#pragma mark Helpers

static AudioStreamBasicDescription StreamFormat(void)
{
    AudioStreamBasicDescription format;
    memset(&format, 0, sizeof(format));
    format.mSampleRate       = kSampleRate;
    format.mFormatID         = kAudioFormatLinearPCM;
    format.mFormatFlags      = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    format.mBytesPerPacket   = kBytesPerFrame;
    format.mFramesPerPacket  = 1;
    format.mBytesPerFrame    = kBytesPerFrame;
    format.mChannelsPerFrame = kChannelCount;
    format.mBitsPerChannel   = 32;
    return format;
}

static bool FormatIsSupported(const AudioStreamBasicDescription* inFormat)
{
    AudioStreamBasicDescription supported = StreamFormat();
    return inFormat->mSampleRate == supported.mSampleRate
        && inFormat->mFormatID == supported.mFormatID
        && inFormat->mFormatFlags == supported.mFormatFlags
        && inFormat->mBytesPerPacket == supported.mBytesPerPacket
        && inFormat->mFramesPerPacket == supported.mFramesPerPacket
        && inFormat->mBytesPerFrame == supported.mBytesPerFrame
        && inFormat->mChannelsPerFrame == supported.mChannelsPerFrame
        && inFormat->mBitsPerChannel == supported.mBitsPerChannel;
}

static bool ScopeMatches(UInt32 inDevice, AudioObjectPropertyScope inScope)
{
    return inScope == kAudioObjectPropertyScopeGlobal
        || inScope == (kDevices[inDevice].isInput ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput);
}

static UInt32 StreamIDs(UInt32 inDevice, AudioObjectPropertyScope inScope, AudioObjectID outIDs[1])
{
    if (!ScopeMatches(inDevice, inScope)) {
        return 0;
    }
    outIDs[0] = ObjectID(inDevice, kPart_Stream);
    return 1;
}

static UInt32 ControlIDs(UInt32 inDevice, AudioObjectPropertyScope inScope, AudioObjectID outIDs[2])
{
    if (!HasControls(inDevice) || !ScopeMatches(inDevice, inScope)) {
        return 0;
    }
    outIDs[0] = ObjectID(inDevice, kPart_Volume);
    outIDs[1] = ObjectID(inDevice, kPart_Mute);
    return 2;
}

static UInt32 OwnedIDs(UInt32 inDevice, AudioObjectPropertyScope inScope, AudioObjectID outIDs[3])
{
    UInt32 count = StreamIDs(inDevice, inScope, outIDs);
    return count + ControlIDs(inDevice, inScope, outIDs + count);
}

static void DeviceIDs(AudioObjectID outIDs[kDeviceCount])
{
    for (UInt32 device = 0; device < kDeviceCount; device++) {
        outIDs[device] = ObjectID(device, kPart_Device);
    }
}

// Copies as many object IDs as fit in the caller's buffer, which is how the HAL expects list
// properties to behave.
static OSStatus CopyIDs(const AudioObjectID* inIDs, UInt32 inCount, UInt32 inDataSize, UInt32* outDataSize, void* outData)
{
    UInt32 fit = inDataSize / (UInt32)sizeof(AudioObjectID);
    if (fit > inCount) {
        fit = inCount;
    }
    if (fit > 0) {
        memcpy(outData, inIDs, fit * sizeof(AudioObjectID));
    }
    *outDataSize = fit * (UInt32)sizeof(AudioObjectID);
    return kAudioHardwareNoError;
}

#define REQUIRE_SIZE(type) \
    do { if (inDataSize < sizeof(type)) { return kAudioHardwareBadPropertySizeError; } } while (0)

#define RETURN_VALUE(type, value) \
    do { REQUIRE_SIZE(type); *((type*)outData) = (value); *outDataSize = (UInt32)sizeof(type); return kAudioHardwareNoError; } while (0)

// The HAL releases the strings it gets.
#define RETURN_STRING(value) RETURN_VALUE(CFStringRef, (CFStringRef)CFRetain(value))

#pragma mark IUnknown

static HRESULT Router_QueryInterface(void* inDriver, REFIID inUUID, LPVOID* outInterface)
{
    if (inDriver != gDriverRef || outInterface == NULL) {
        return kAudioHardwareBadObjectError;
    }
    CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
    if (requested == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    HRESULT result = E_NOINTERFACE;
    if (CFEqual(requested, IUnknownUUID) || CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID)) {
        atomic_fetch_add(&gRefCount, 1);
        *outInterface = gDriverRef;
        result = S_OK;
    } else {
        *outInterface = NULL;
    }
    CFRelease(requested);
    return result;
}

static ULONG Router_AddRef(void* inDriver)
{
    if (inDriver != gDriverRef) {
        return 0;
    }
    return atomic_fetch_add(&gRefCount, 1) + 1;
}

static ULONG Router_Release(void* inDriver)
{
    if (inDriver != gDriverRef) {
        return 0;
    }
    // The driver object is static, so nothing is freed when the count reaches zero.
    ULONG current = atomic_load(&gRefCount);
    while (current > 0 && !atomic_compare_exchange_weak(&gRefCount, &current, current - 1)) {
    }
    return current > 0 ? current - 1 : 0;
}

#pragma mark Basic operations

static void RestoreVolume(AudioServerPlugInHostRef inHost, UInt32 inDevice)
{
    CFPropertyListRef stored = NULL;
    if (inHost->CopyFromStorage(inHost, kDevices[inDevice].storageKey, &stored) != 0 || stored == NULL) {
        return;
    }
    Float32 scalar;
    if (CFGetTypeID(stored) == CFNumberGetTypeID() && CFNumberGetValue((CFNumberRef)stored, kCFNumberFloat32Type, &scalar)) {
        atomic_store(&gScalar[inDevice], ClampScalar(scalar));
    }
    CFRelease(stored);
}

static OSStatus Router_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost)
{
    if (inDriver != gDriverRef) {
        return kAudioHardwareBadObjectError;
    }
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    Float64 hostTicksPerSecond = 1.0e9 * (Float64)timebase.denom / (Float64)timebase.numer;

    pthread_mutex_lock(&gStateMutex);
    gHost = inHost;
    gHostTicksPerPeriod = hostTicksPerSecond / kSampleRate * (Float64)kRingFrames;
    pthread_mutex_unlock(&gStateMutex);

    for (UInt32 device = 0; inHost != NULL && device < kDeviceCount; device++) {
        if (HasControls(device)) {
            RestoreVolume(inHost, device);
        }
    }
    return kAudioHardwareNoError;
}

static OSStatus Router_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription, const AudioServerPlugInClientInfo* inClientInfo, AudioObjectID* outDeviceObjectID)
{
    (void)inDriver; (void)inDescription; (void)inClientInfo; (void)outDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus Router_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID)
{
    (void)inDriver; (void)inDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus CheckDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID)
{
    UInt32 device;
    return inDriver == gDriverRef && FindDevice(inDeviceObjectID, &device) ? kAudioHardwareNoError : kAudioHardwareBadObjectError;
}

static OSStatus Router_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo)
{
    (void)inClientInfo;
    return CheckDevice(inDriver, inDeviceObjectID);
}

static OSStatus Router_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo)
{
    (void)inClientInfo;
    return CheckDevice(inDriver, inDeviceObjectID);
}

// The devices never ask for a configuration change, so the host never calls these with one
// of ours.
static OSStatus Router_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo)
{
    (void)inChangeAction; (void)inChangeInfo;
    return CheckDevice(inDriver, inDeviceObjectID);
}

static OSStatus Router_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo)
{
    (void)inChangeAction; (void)inChangeInfo;
    return CheckDevice(inDriver, inDeviceObjectID);
}

#pragma mark Properties

static Boolean PlugInHasProperty(AudioObjectPropertySelector inSelector)
{
    switch (inSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyManufacturer:
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList:
        case kAudioPlugInPropertyTranslateUIDToDevice:
        case kAudioPlugInPropertyResourceBundle:
            return true;
        default:
            return false;
    }
}

static Boolean DeviceHasProperty(AudioObjectPropertySelector inSelector, AudioObjectPropertyScope inScope)
{
    switch (inSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyName:
        case kAudioObjectPropertyManufacturer:
        case kAudioObjectPropertyOwnedObjects:
        case kAudioObjectPropertyControlList:
        case kAudioDevicePropertyDeviceUID:
        case kAudioDevicePropertyModelUID:
        case kAudioDevicePropertyTransportType:
        case kAudioDevicePropertyRelatedDevices:
        case kAudioDevicePropertyClockDomain:
        case kAudioDevicePropertyDeviceIsAlive:
        case kAudioDevicePropertyDeviceIsRunning:
        case kAudioDevicePropertyStreams:
        case kAudioDevicePropertyNominalSampleRate:
        case kAudioDevicePropertyAvailableNominalSampleRates:
        case kAudioDevicePropertyIsHidden:
        case kAudioDevicePropertyZeroTimeStampPeriod:
            return true;
        // These have a meaning only for the input or the output side.
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertySafetyOffset:
        case kAudioDevicePropertyPreferredChannelsForStereo:
            return inScope == kAudioObjectPropertyScopeInput || inScope == kAudioObjectPropertyScopeOutput;
        default:
            return false;
    }
}

static Boolean StreamHasProperty(AudioObjectPropertySelector inSelector)
{
    switch (inSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyName:
        case kAudioObjectPropertyOwnedObjects:
        case kAudioStreamPropertyIsActive:
        case kAudioStreamPropertyDirection:
        case kAudioStreamPropertyTerminalType:
        case kAudioStreamPropertyStartingChannel:
        case kAudioStreamPropertyLatency:
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:
            return true;
        default:
            return false;
    }
}

static Boolean ControlHasProperty(UInt32 inPart, AudioObjectPropertySelector inSelector)
{
    switch (inSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyOwnedObjects:
        case kAudioControlPropertyScope:
        case kAudioControlPropertyElement:
            return true;
        case kAudioLevelControlPropertyScalarValue:
        case kAudioLevelControlPropertyDecibelValue:
        case kAudioLevelControlPropertyDecibelRange:
        case kAudioLevelControlPropertyConvertScalarToDecibels:
        case kAudioLevelControlPropertyConvertDecibelsToScalar:
            return inPart == kPart_Volume;
        case kAudioBooleanControlPropertyValue:
            return inPart == kPart_Mute;
        default:
            return false;
    }
}

static Boolean Router_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress)
{
    (void)inClientProcessID;
    if (inDriver != gDriverRef || inAddress == NULL) {
        return false;
    }
    if (inObjectID == kAudioObjectPlugInObject) {
        return PlugInHasProperty(inAddress->mSelector);
    }
    UInt32 device, part;
    if (!FindObject(inObjectID, &device, &part)) {
        return false;
    }
    switch (part) {
        case kPart_Device:
            return DeviceHasProperty(inAddress->mSelector, inAddress->mScope);
        case kPart_Stream:
            return StreamHasProperty(inAddress->mSelector);
        default:
            return ControlHasProperty(part, inAddress->mSelector);
    }
}

static OSStatus Router_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, Boolean* outIsSettable)
{
    if (inDriver != gDriverRef) {
        return kAudioHardwareBadObjectError;
    }
    if (inAddress == NULL || outIsSettable == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    if (!Router_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) {
        return kAudioHardwareUnknownPropertyError;
    }
    // Streams can be turned off and on, and the controls can move. The devices have one rate
    // and one format, so nothing else changes.
    switch (inAddress->mSelector) {
        case kAudioStreamPropertyIsActive:
        case kAudioLevelControlPropertyScalarValue:
        case kAudioLevelControlPropertyDecibelValue:
        case kAudioBooleanControlPropertyValue:
            *outIsSettable = true;
            break;
        default:
            *outIsSettable = false;
            break;
    }
    return kAudioHardwareNoError;
}

static OSStatus Router_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32* outDataSize)
{
    (void)inQualifierDataSize; (void)inQualifierData;
    if (inDriver != gDriverRef) {
        return kAudioHardwareBadObjectError;
    }
    if (inAddress == NULL || outDataSize == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    if (!Router_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) {
        return kAudioHardwareUnknownPropertyError;
    }
    UInt32 device = 0, part = kPart_Count;
    if (inObjectID != kAudioObjectPlugInObject) {
        FindObject(inObjectID, &device, &part);
    }

    AudioObjectID ids[3];
    UInt32 size;
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyName:
        case kAudioObjectPropertyManufacturer:
        case kAudioDevicePropertyDeviceUID:
        case kAudioDevicePropertyModelUID:
        case kAudioPlugInPropertyResourceBundle:
            size = sizeof(CFStringRef);
            break;
        case kAudioObjectPropertyOwnedObjects:
            if (part == kPart_Count) {
                size = kDeviceCount * sizeof(AudioObjectID);
            } else {
                size = part == kPart_Device ? OwnedIDs(device, inAddress->mScope, ids) * (UInt32)sizeof(AudioObjectID) : 0;
            }
            break;
        case kAudioPlugInPropertyDeviceList:
            size = kDeviceCount * sizeof(AudioObjectID);
            break;
        case kAudioDevicePropertyStreams:
            size = StreamIDs(device, inAddress->mScope, ids) * (UInt32)sizeof(AudioObjectID);
            break;
        case kAudioObjectPropertyControlList:
            size = ControlIDs(device, inAddress->mScope, ids) * (UInt32)sizeof(AudioObjectID);
            break;
        case kAudioDevicePropertyNominalSampleRate:
            size = sizeof(Float64);
            break;
        case kAudioDevicePropertyAvailableNominalSampleRates:
        case kAudioLevelControlPropertyDecibelRange:
            size = sizeof(AudioValueRange);
            break;
        case kAudioDevicePropertyPreferredChannelsForStereo:
            size = 2 * sizeof(UInt32);
            break;
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
            size = sizeof(AudioStreamBasicDescription);
            break;
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:
            size = sizeof(AudioStreamRangedDescription);
            break;
        default:
            // Everything else is a UInt32, a Float32, a class ID or an object ID.
            size = sizeof(UInt32);
            break;
    }
    *outDataSize = size;
    return kAudioHardwareNoError;
}

static OSStatus GetPlugInPropertyData(const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, UInt32* outDataSize, void* outData)
{
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
            RETURN_VALUE(AudioClassID, kAudioObjectClassID);
        case kAudioObjectPropertyClass:
            RETURN_VALUE(AudioClassID, kAudioPlugInClassID);
        case kAudioObjectPropertyOwner:
            RETURN_VALUE(AudioObjectID, kAudioObjectUnknown);
        case kAudioObjectPropertyManufacturer:
            RETURN_STRING(CFSTR(kManufacturer));
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList: {
            AudioObjectID devices[kDeviceCount];
            DeviceIDs(devices);
            return CopyIDs(devices, kDeviceCount, inDataSize, outDataSize, outData);
        }
        case kAudioPlugInPropertyTranslateUIDToDevice: {
            REQUIRE_SIZE(AudioObjectID);
            if (inQualifierDataSize != sizeof(CFStringRef) || inQualifierData == NULL) {
                return kAudioHardwareBadPropertySizeError;
            }
            CFStringRef uid = *((const CFStringRef*)inQualifierData);
            AudioObjectID found = kAudioObjectUnknown;
            for (UInt32 device = 0; uid != NULL && device < kDeviceCount; device++) {
                if (CFEqual(uid, kDevices[device].uid)) {
                    found = ObjectID(device, kPart_Device);
                }
            }
            RETURN_VALUE(AudioObjectID, found);
        }
        case kAudioPlugInPropertyResourceBundle:
            // The path of the resources relative to the bundle. There are none.
            RETURN_STRING(CFSTR(""));
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus GetDevicePropertyData(UInt32 inDevice, const AudioObjectPropertyAddress* inAddress, UInt32 inDataSize, UInt32* outDataSize, void* outData)
{
    const DeviceInfo* info = &kDevices[inDevice];
    AudioObjectID ids[3];
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
            RETURN_VALUE(AudioClassID, kAudioObjectClassID);
        case kAudioObjectPropertyClass:
            RETURN_VALUE(AudioClassID, kAudioDeviceClassID);
        case kAudioObjectPropertyOwner:
            RETURN_VALUE(AudioObjectID, kAudioObjectPlugInObject);
        case kAudioObjectPropertyName:
            RETURN_STRING(info->name);
        case kAudioObjectPropertyManufacturer:
            RETURN_STRING(CFSTR(kManufacturer));
        case kAudioDevicePropertyDeviceUID:
            RETURN_STRING(info->uid);
        case kAudioDevicePropertyModelUID:
            RETURN_STRING(CFSTR(kRouterModelUID));
        case kAudioObjectPropertyOwnedObjects:
            return CopyIDs(ids, OwnedIDs(inDevice, inAddress->mScope, ids), inDataSize, outDataSize, outData);
        case kAudioDevicePropertyStreams:
            return CopyIDs(ids, StreamIDs(inDevice, inAddress->mScope, ids), inDataSize, outDataSize, outData);
        case kAudioObjectPropertyControlList:
            return CopyIDs(ids, ControlIDs(inDevice, inAddress->mScope, ids), inDataSize, outDataSize, outData);
        case kAudioDevicePropertyTransportType:
            RETURN_VALUE(UInt32, kAudioDeviceTransportTypeVirtual);
        case kAudioDevicePropertyRelatedDevices:
            ids[0] = ObjectID(inDevice, kPart_Device);
            return CopyIDs(ids, 1, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyClockDomain:
            RETURN_VALUE(UInt32, 0);
        case kAudioDevicePropertyDeviceIsAlive:
            RETURN_VALUE(UInt32, 1);
        case kAudioDevicePropertyDeviceIsRunning: {
            pthread_mutex_lock(&gStateMutex);
            UInt32 running = gRunningCount[inDevice] > 0 ? 1 : 0;
            pthread_mutex_unlock(&gStateMutex);
            RETURN_VALUE(UInt32, running);
        }
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
            RETURN_VALUE(UInt32, !info->isHidden && ScopeMatches(inDevice, inAddress->mScope) ? 1 : 0);
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertySafetyOffset:
            RETURN_VALUE(UInt32, 0);
        case kAudioDevicePropertyNominalSampleRate:
            RETURN_VALUE(Float64, kSampleRate);
        case kAudioDevicePropertyAvailableNominalSampleRates: {
            AudioValueRange range = { kSampleRate, kSampleRate };
            RETURN_VALUE(AudioValueRange, range);
        }
        case kAudioDevicePropertyIsHidden:
            RETURN_VALUE(UInt32, info->isHidden ? 1 : 0);
        case kAudioDevicePropertyPreferredChannelsForStereo:
            if (inDataSize < 2 * sizeof(UInt32)) {
                return kAudioHardwareBadPropertySizeError;
            }
            ((UInt32*)outData)[0] = 1;
            ((UInt32*)outData)[1] = 2;
            *outDataSize = 2 * sizeof(UInt32);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyZeroTimeStampPeriod:
            RETURN_VALUE(UInt32, kRingFrames);
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus GetStreamPropertyData(UInt32 inDevice, const AudioObjectPropertyAddress* inAddress, UInt32 inDataSize, UInt32* outDataSize, void* outData)
{
    const DeviceInfo* info = &kDevices[inDevice];
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
            RETURN_VALUE(AudioClassID, kAudioObjectClassID);
        case kAudioObjectPropertyClass:
            RETURN_VALUE(AudioClassID, kAudioStreamClassID);
        case kAudioObjectPropertyOwner:
            RETURN_VALUE(AudioObjectID, ObjectID(inDevice, kPart_Device));
        case kAudioObjectPropertyName:
            RETURN_STRING(info->streamName);
        case kAudioObjectPropertyOwnedObjects:
            *outDataSize = 0;
            return kAudioHardwareNoError;
        case kAudioStreamPropertyIsActive: {
            pthread_mutex_lock(&gStateMutex);
            UInt32 active = gStreamActive[inDevice] ? 1 : 0;
            pthread_mutex_unlock(&gStateMutex);
            RETURN_VALUE(UInt32, active);
        }
        case kAudioStreamPropertyDirection:
            // 1 means input, 0 means output.
            RETURN_VALUE(UInt32, info->isInput ? 1 : 0);
        case kAudioStreamPropertyTerminalType:
            RETURN_VALUE(UInt32, info->isInput ? kAudioStreamTerminalTypeMicrophone : kAudioStreamTerminalTypeSpeaker);
        case kAudioStreamPropertyStartingChannel:
            RETURN_VALUE(UInt32, 1);
        case kAudioStreamPropertyLatency:
            RETURN_VALUE(UInt32, 0);
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
            RETURN_VALUE(AudioStreamBasicDescription, StreamFormat());
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats: {
            AudioStreamRangedDescription ranged;
            ranged.mFormat = StreamFormat();
            ranged.mSampleRateRange.mMinimum = kSampleRate;
            ranged.mSampleRateRange.mMaximum = kSampleRate;
            RETURN_VALUE(AudioStreamRangedDescription, ranged);
        }
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus GetControlPropertyData(UInt32 inDevice, UInt32 inPart, const AudioObjectPropertyAddress* inAddress, UInt32 inDataSize, UInt32* outDataSize, void* outData)
{
    bool isVolume = inPart == kPart_Volume;
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
            RETURN_VALUE(AudioClassID, isVolume ? kAudioLevelControlClassID : kAudioBooleanControlClassID);
        case kAudioObjectPropertyClass:
            RETURN_VALUE(AudioClassID, isVolume ? kAudioVolumeControlClassID : kAudioMuteControlClassID);
        case kAudioObjectPropertyOwner:
            RETURN_VALUE(AudioObjectID, ObjectID(inDevice, kPart_Device));
        case kAudioObjectPropertyOwnedObjects:
            *outDataSize = 0;
            return kAudioHardwareNoError;
        case kAudioControlPropertyScope:
            RETURN_VALUE(AudioObjectPropertyScope, kDevices[inDevice].isInput ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput);
        case kAudioControlPropertyElement:
            RETURN_VALUE(AudioObjectPropertyElement, kAudioObjectPropertyElementMain);
        case kAudioLevelControlPropertyScalarValue:
            RETURN_VALUE(Float32, atomic_load(&gScalar[inDevice]));
        case kAudioLevelControlPropertyDecibelValue:
            RETURN_VALUE(Float32, DecibelsFromScalar(atomic_load(&gScalar[inDevice])));
        case kAudioLevelControlPropertyDecibelRange: {
            AudioValueRange range = { kMinimumDecibels, 0.0 };
            RETURN_VALUE(AudioValueRange, range);
        }
        // These two convert the value the caller passes in the same buffer.
        case kAudioLevelControlPropertyConvertScalarToDecibels:
            REQUIRE_SIZE(Float32);
            RETURN_VALUE(Float32, DecibelsFromScalar(ClampScalar(*((Float32*)outData))));
        case kAudioLevelControlPropertyConvertDecibelsToScalar:
            REQUIRE_SIZE(Float32);
            RETURN_VALUE(Float32, ScalarFromDecibels(*((Float32*)outData)));
        case kAudioBooleanControlPropertyValue:
            RETURN_VALUE(UInt32, atomic_load(&gMuted[inDevice]) ? 1 : 0);
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Router_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, UInt32* outDataSize, void* outData)
{
    if (inDriver != gDriverRef) {
        return kAudioHardwareBadObjectError;
    }
    if (inAddress == NULL || outDataSize == NULL || (outData == NULL && inDataSize > 0)) {
        return kAudioHardwareIllegalOperationError;
    }
    if (!Router_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) {
        return kAudioHardwareUnknownPropertyError;
    }
    if (inObjectID == kAudioObjectPlugInObject) {
        return GetPlugInPropertyData(inAddress, inQualifierDataSize, inQualifierData, inDataSize, outDataSize, outData);
    }
    UInt32 device, part;
    if (!FindObject(inObjectID, &device, &part)) {
        return kAudioHardwareBadObjectError;
    }
    switch (part) {
        case kPart_Device:
            return GetDevicePropertyData(device, inAddress, inDataSize, outDataSize, outData);
        case kPart_Stream:
            return GetStreamPropertyData(device, inAddress, inDataSize, outDataSize, outData);
        default:
            return GetControlPropertyData(device, part, inAddress, inDataSize, outDataSize, outData);
    }
}

static AudioServerPlugInHostRef CurrentHost(void)
{
    pthread_mutex_lock(&gStateMutex);
    AudioServerPlugInHostRef host = gHost;
    pthread_mutex_unlock(&gStateMutex);
    return host;
}

static void NotifyChanged(AudioObjectID inObjectID, const AudioObjectPropertySelector* inSelectors, UInt32 inCount)
{
    AudioServerPlugInHostRef host = CurrentHost();
    if (host == NULL) {
        return;
    }
    AudioObjectPropertyAddress addresses[2];
    for (UInt32 index = 0; index < inCount && index < 2; index++) {
        addresses[index].mSelector = inSelectors[index];
        addresses[index].mScope = kAudioObjectPropertyScopeGlobal;
        addresses[index].mElement = kAudioObjectPropertyElementMain;
    }
    host->PropertiesChanged(host, inObjectID, inCount, addresses);
}

static void SetVolume(UInt32 inDevice, Float32 inScalar)
{
    Float32 scalar = ClampScalar(inScalar);
    if (atomic_exchange(&gScalar[inDevice], scalar) == scalar) {
        return;
    }
    static const AudioObjectPropertySelector changed[2] = {
        kAudioLevelControlPropertyScalarValue, kAudioLevelControlPropertyDecibelValue
    };
    NotifyChanged(ObjectID(inDevice, kPart_Volume), changed, 2);

    AudioServerPlugInHostRef host = CurrentHost();
    CFNumberRef number = CFNumberCreate(NULL, kCFNumberFloat32Type, &scalar);
    if (host != NULL && number != NULL) {
        host->WriteToStorage(host, kDevices[inDevice].storageKey, number);
    }
    if (number != NULL) {
        CFRelease(number);
    }
}

static OSStatus Router_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, const void* inData)
{
    (void)inQualifierDataSize; (void)inQualifierData;
    if (inDriver != gDriverRef) {
        return kAudioHardwareBadObjectError;
    }
    if (inAddress == NULL || inData == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    if (!Router_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) {
        return kAudioHardwareUnknownPropertyError;
    }
    UInt32 device, part;
    if (!FindObject(inObjectID, &device, &part)) {
        return kAudioHardwareUnsupportedOperationError;
    }

    switch (inAddress->mSelector) {
        case kAudioStreamPropertyIsActive: {
            if (inDataSize != sizeof(UInt32)) {
                return kAudioHardwareBadPropertySizeError;
            }
            bool active = *((const UInt32*)inData) != 0;
            pthread_mutex_lock(&gStateMutex);
            bool changed = gStreamActive[device] != active;
            gStreamActive[device] = active;
            pthread_mutex_unlock(&gStateMutex);
            if (changed) {
                static const AudioObjectPropertySelector selector[1] = { kAudioStreamPropertyIsActive };
                NotifyChanged(inObjectID, selector, 1);
            }
            return kAudioHardwareNoError;
        }
        case kAudioLevelControlPropertyScalarValue:
            if (inDataSize != sizeof(Float32)) {
                return kAudioHardwareBadPropertySizeError;
            }
            SetVolume(device, *((const Float32*)inData));
            return kAudioHardwareNoError;
        case kAudioLevelControlPropertyDecibelValue:
            if (inDataSize != sizeof(Float32)) {
                return kAudioHardwareBadPropertySizeError;
            }
            SetVolume(device, ScalarFromDecibels(*((const Float32*)inData)));
            return kAudioHardwareNoError;
        case kAudioBooleanControlPropertyValue: {
            if (inDataSize != sizeof(UInt32)) {
                return kAudioHardwareBadPropertySizeError;
            }
            bool muted = *((const UInt32*)inData) != 0;
            if (atomic_exchange(&gMuted[device], muted) != muted) {
                static const AudioObjectPropertySelector selector[1] = { kAudioBooleanControlPropertyValue };
                NotifyChanged(inObjectID, selector, 1);
            }
            return kAudioHardwareNoError;
        }
        // A client may set the one rate or the one format the device already has.
        case kAudioDevicePropertyNominalSampleRate:
            if (inDataSize != sizeof(Float64)) {
                return kAudioHardwareBadPropertySizeError;
            }
            return *((const Float64*)inData) == kSampleRate ? kAudioHardwareNoError : kAudioDeviceUnsupportedFormatError;
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
            if (inDataSize != sizeof(AudioStreamBasicDescription)) {
                return kAudioHardwareBadPropertySizeError;
            }
            return FormatIsSupported((const AudioStreamBasicDescription*)inData) ? kAudioHardwareNoError : kAudioDeviceUnsupportedFormatError;
        default:
            return kAudioHardwareUnsupportedOperationError;
    }
}

#pragma mark IO control

// True while a device of the cable other than inDevice runs. Call with gStateMutex held.
static bool PartnerIsRunning(UInt32 inDevice)
{
    for (UInt32 device = 0; device < kDeviceCount; device++) {
        if (device != inDevice && kDevices[device].cable == kDevices[inDevice].cable && gRunningCount[device] > 0) {
            return true;
        }
    }
    return false;
}

static OSStatus Router_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID)
{
    (void)inClientID;
    UInt32 device;
    if (inDriver != gDriverRef || !FindDevice(inDeviceObjectID, &device)) {
        return kAudioHardwareBadObjectError;
    }
    OSStatus status = kAudioHardwareNoError;
    pthread_mutex_lock(&gStateMutex);
    if (gRunningCount[device] == UINT32_MAX) {
        status = kAudioHardwareIllegalOperationError;
    } else {
        if (gRunningCount[device] == 0) {
            gAppliedGain[device] = TargetGain(device);
            if (!PartnerIsRunning(device)) {
                // The first device starts the clock of the cable. No IO thread uses the ring
                // yet, so it can be cleared without racing one.
                Cable* cable = &gCables[kDevices[device].cable];
                memset(cable->ring, 0, sizeof(cable->ring));
                atomic_store(&cable->writeEnd, 0);
                atomic_store(&cable->anchorHostTime, mach_absolute_time());
            }
        }
        gRunningCount[device] += 1;
    }
    pthread_mutex_unlock(&gStateMutex);
    return status;
}

static OSStatus Router_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID)
{
    (void)inClientID;
    UInt32 device;
    if (inDriver != gDriverRef || !FindDevice(inDeviceObjectID, &device)) {
        return kAudioHardwareBadObjectError;
    }
    OSStatus status = kAudioHardwareNoError;
    pthread_mutex_lock(&gStateMutex);
    if (gRunningCount[device] == 0) {
        status = kAudioHardwareIllegalOperationError;
    } else {
        gRunningCount[device] -= 1;
    }
    pthread_mutex_unlock(&gStateMutex);
    return status;
}

#pragma mark IO (real time threads)

static OSStatus Router_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, Float64* outSampleTime, UInt64* outHostTime, UInt64* outSeed)
{
    (void)inClientID;
    UInt32 device;
    if (inDriver != gDriverRef || !FindDevice(inDeviceObjectID, &device)) {
        return kAudioHardwareBadObjectError;
    }
    // The clock of a cable is the host clock. Zero time stamps fall every kRingFrames frames
    // after the anchor, and this returns the latest one that has passed. It keeps no state,
    // so it needs no lock and always moves forward.
    UInt64 anchor = atomic_load_explicit(&gCables[kDevices[device].cable].anchorHostTime, memory_order_relaxed);
    UInt64 now = mach_absolute_time();
    UInt64 elapsed = now > anchor ? now - anchor : 0;
    UInt64 periods = (UInt64)((Float64)elapsed / gHostTicksPerPeriod);
    *outSampleTime = (Float64)(periods * kRingFrames);
    *outHostTime = anchor + (UInt64)((Float64)periods * gHostTicksPerPeriod);
    *outSeed = 1;
    return kAudioHardwareNoError;
}

static OSStatus Router_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, Boolean* outWillDo, Boolean* outWillDoInPlace)
{
    (void)inClientID;
    UInt32 device;
    if (inDriver != gDriverRef || !FindDevice(inDeviceObjectID, &device)) {
        return kAudioHardwareBadObjectError;
    }
    if (outWillDo != NULL) {
        *outWillDo = inOperationID == (kDevices[device].isInput ? kAudioServerPlugInIOOperationReadInput : kAudioServerPlugInIOOperationWriteMix);
    }
    if (outWillDoInPlace != NULL) {
        *outWillDoInPlace = true;
    }
    return kAudioHardwareNoError;
}

static OSStatus Router_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo)
{
    (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    return CheckDevice(inDriver, inDeviceObjectID);
}

// Splits a run of frames where it wraps at the end of the ring.
static UInt32 FramesBeforeWrap(SInt64 inStart, UInt32 inFrames, UInt32* outOffset)
{
    *outOffset = (UInt32)((UInt64)inStart % kRingFrames);
    UInt32 first = kRingFrames - *outOffset;
    return first > inFrames ? inFrames : first;
}

static void RingWrite(Cable* ioCable, SInt64 inStart, UInt32 inFrames, const Float32* inBuffer)
{
    UInt32 offset;
    UInt32 first = FramesBeforeWrap(inStart, inFrames, &offset);
    memcpy(ioCable->ring + (size_t)offset * kChannelCount, inBuffer, (size_t)first * kBytesPerFrame);
    memcpy(ioCable->ring, inBuffer + (size_t)first * kChannelCount, (size_t)(inFrames - first) * kBytesPerFrame);
}

static void RingRead(const Cable* inCable, SInt64 inStart, UInt32 inFrames, Float32* outBuffer)
{
    UInt32 offset;
    UInt32 first = FramesBeforeWrap(inStart, inFrames, &offset);
    memcpy(outBuffer, inCable->ring + (size_t)offset * kChannelCount, (size_t)first * kBytesPerFrame);
    memcpy(outBuffer + (size_t)first * kChannelCount, inCable->ring, (size_t)(inFrames - first) * kBytesPerFrame);
}

static void RingClear(Cable* ioCable, SInt64 inStart, UInt32 inFrames)
{
    UInt32 offset;
    UInt32 first = FramesBeforeWrap(inStart, inFrames, &offset);
    memset(ioCable->ring + (size_t)offset * kChannelCount, 0, (size_t)first * kBytesPerFrame);
    memset(ioCable->ring, 0, (size_t)(inFrames - first) * kBytesPerFrame);
}

// The output side. The HAL has already mixed every client that plays to the device.
static void WriteMix(Cable* ioCable, SInt64 inStart, UInt32 inFrames, const Float32* inBuffer)
{
    if (inStart < 0 || inFrames == 0) {
        return;
    }
    // A buffer longer than the ring keeps only its last ring of frames.
    if (inFrames > kRingFrames) {
        inBuffer += (size_t)(inFrames - kRingFrames) * kChannelCount;
        inStart += inFrames - kRingFrames;
        inFrames = kRingFrames;
    }
    SInt64 writeEnd = atomic_load_explicit(&ioCable->writeEnd, memory_order_relaxed);
    // After a pause in playback, the frames between the last write and this one still hold
    // audio from an earlier trip around the ring. Clear them so the input side reads silence
    // there instead of an echo.
    if (inStart > writeEnd) {
        SInt64 gapStart = writeEnd;
        if (inStart - gapStart > (SInt64)kRingFrames) {
            gapStart = inStart - (SInt64)kRingFrames;
        }
        RingClear(ioCable, gapStart, (UInt32)(inStart - gapStart));
    }
    RingWrite(ioCable, inStart, inFrames, inBuffer);
    SInt64 end = inStart + (SInt64)inFrames;
    if (end > writeEnd) {
        atomic_store_explicit(&ioCable->writeEnd, end, memory_order_release);
    }
}

// The input side. Frames the output side has written within the last trip around the ring
// come back, everything else is silence.
static void ReadInput(const Cable* inCable, SInt64 inStart, UInt32 inFrames, Float32* outBuffer)
{
    SInt64 writeEnd = atomic_load_explicit(&inCable->writeEnd, memory_order_acquire);
    SInt64 end = inStart + (SInt64)inFrames;
    SInt64 validStart = writeEnd - (SInt64)kRingFrames;
    if (validStart < inStart) {
        validStart = inStart;
    }
    if (validStart < 0) {
        validStart = 0;
    }
    SInt64 validEnd = writeEnd < end ? writeEnd : end;
    memset(outBuffer, 0, (size_t)inFrames * kBytesPerFrame);
    if (validEnd > validStart) {
        RingRead(inCable, validStart, (UInt32)(validEnd - validStart), outBuffer + (size_t)(validStart - inStart) * kChannelCount);
    }
}

static OSStatus Router_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo, void* ioMainBuffer, void* ioSecondaryBuffer)
{
    (void)inClientID; (void)ioSecondaryBuffer;
    UInt32 device;
    if (inDriver != gDriverRef || !FindDevice(inDeviceObjectID, &device) || inStreamObjectID != ObjectID(device, kPart_Stream)) {
        return kAudioHardwareBadObjectError;
    }
    if (inIOCycleInfo == NULL || ioMainBuffer == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    Cable* cable = &gCables[kDevices[device].cable];
    Float32* buffer = (Float32*)ioMainBuffer;
    if (inOperationID == kAudioServerPlugInIOOperationWriteMix && !kDevices[device].isInput) {
        WriteMix(cable, (SInt64)inIOCycleInfo->mOutputTime.mSampleTime, inIOBufferFrameSize, buffer);
    } else if (inOperationID == kAudioServerPlugInIOOperationReadInput && kDevices[device].isInput) {
        ReadInput(cable, (SInt64)inIOCycleInfo->mInputTime.mSampleTime, inIOBufferFrameSize, buffer);
        if (kDevices[device].storageKey != NULL) {
            ApplyGain(device, buffer, inIOBufferFrameSize);
        }
    }
    return kAudioHardwareNoError;
}

static OSStatus Router_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo)
{
    (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    return CheckDevice(inDriver, inDeviceObjectID);
}
