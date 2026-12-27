// WuyuAudioDriver.c — CoreAudio HAL AudioServerPlugIn for Wuyu Display.
//
// Exposes two virtual devices sharing a single-writer lock-free 48 kHz mono Float32 ring buffer:
//   1. "Wuyu Display Mic"      (UID: com.wuyu.display.mic,      input-only,  visible)
//   2. "Wuyu Display Mic Sink" (UID: com.wuyu.display.mic.sink, output-only, hidden)
//
// Design guarantees (audited for macOS 14-27 AudioServerPlugIn contract):
//   - ZeroTimeStampPeriod = 16,384 frames (>= macOS 27 SDK 10,923 minimum).
//   - Strict `inDataSize` validation before every property write.
//   - True SPSC ownership: producer exclusively mutates `gWritePos`, consumer
//     exclusively mutates `gReadPos`, coordinated with an atomic flush generation.

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <os/log.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

// Factory UUID: D4F2A8C1-6B3E-4E91-9A2F-7C5D8E1B4A90
#define kPlugIn_FactoryUUID CFUUIDGetConstantUUIDWithBytes(NULL, \
    0xD4, 0xF2, 0xA8, 0xC1, 0x6B, 0x3E, 0x4E, 0x91, \
    0x9A, 0x2F, 0x7C, 0x5D, 0x8E, 0x1B, 0x4A, 0x90)

#define kSampleRate             48000.0
#define kChannelCount           1
#define kZeroTimeStampPeriod    16384u        // >= 10,923 frames required by macOS 27 SDK (~341.3 ms)
#define kRingCapacity           65536u        // power of two (~1.36 s @ 48 kHz)
#define kRingMask               (kRingCapacity - 1u)
#define kConsumerMaxLagFrames   4800u         // consumer trims excess latency above 100 ms
#define kConsumerTargetLag      1920u         // trim down to 40 ms live edge
#define kStaleTimeoutNs         200000000ULL  // 200 ms without sink writes -> silence

enum {
    kObjectID_PlugIn        = kAudioObjectPlugInObject,
    kObjectID_MicDevice     = 2,
    kObjectID_MicStream     = 3,
    kObjectID_SinkDevice    = 4,
    kObjectID_SinkStream    = 5,
};

static AudioServerPlugInHostRef gHost = NULL;
static pthread_mutex_t gStateMutex = PTHREAD_MUTEX_INITIALIZER;
static UInt32 gRefCount = 0;

// Clock state: published under gStateMutex and read lock-free via seqlock-style seed.
static mach_timebase_info_data_t gTimebase = { 0, 0 };
static Float64 gHostTicksPerFrame = 0.0;
static _Atomic UInt64 gZeroTimeStampHost = 0;
static _Atomic UInt64 gZeroTimeStampSeed = 1;
static UInt32 gMicIOClients = 0;
static UInt32 gSinkIOClients = 0;

// Strict SPSC ring buffer:
//   Producer (Sink WriteMix): writes gRing[w] and stores gWritePos (release).
//   Consumer (Mic ReadInput): reads gRing[r] and stores gReadPos (release).
//   Flush: StartIO/StopIO bumps gFlushEpoch; consumer skips to gWritePos when epoch changes.
static Float32 gRing[kRingCapacity];
static _Atomic UInt64 gWritePos = 0;
static _Atomic UInt64 gReadPos = 0;
static _Atomic UInt64 gLastWriteHostNs = 0;
static _Atomic UInt64 gFlushEpoch = 1;
static UInt64 gConsumerObservedEpoch = 0; // consumer-thread-only
static Float32 gLastOutputSample = 0.0f;  // consumer-thread-only underrun de-click

static inline UInt64 NowNs(void) {
    UInt64 t = mach_absolute_time();
    return (t * (UInt64)gTimebase.numer) / (UInt64)gTimebase.denom;
}

static void EnsureTimebase(void) {
    if (gTimebase.denom == 0) {
        mach_timebase_info(&gTimebase);
        Float64 ticksPerSec = (1e9 * (Float64)gTimebase.denom) / (Float64)gTimebase.numer;
        gHostTicksPerFrame = ticksPerSec / kSampleRate;
    }
}

// Producer-only: NEVER writes gReadPos. Enforces ring capacity so unread data is never overwritten.
static void RingWrite(const Float32 *src, UInt32 frames) {
    UInt64 w = atomic_load_explicit(&gWritePos, memory_order_relaxed);
    UInt64 r = atomic_load_explicit(&gReadPos, memory_order_acquire);
    UInt64 used = (w >= r) ? (w - r) : 0;
    if (used >= kRingCapacity) {
        // Consumer is stalled; drop without refreshing freshness timestamp.
        return;
    }
    UInt64 space = kRingCapacity - used;
    UInt32 toWrite = (frames <= space) ? frames : (UInt32)space;
    if (toWrite == 0) return;
    for (UInt32 i = 0; i < toWrite; ++i) {
        gRing[(w + i) & kRingMask] = src[i];
    }
    atomic_store_explicit(&gWritePos, w + toWrite, memory_order_release);
    atomic_store_explicit(&gLastWriteHostNs, NowNs(), memory_order_release);
}

// Smooth 2 ms ramp to zero on underrun so audio never clicks harshly.
static inline void FadeOutToSilence(Float32 *dst, UInt32 frames) {
    if (gLastOutputSample == 0.0f) {
        memset(dst, 0, frames * sizeof(Float32));
        return;
    }
    UInt32 ramp = (frames < 96u) ? frames : 96u; // 2 ms @ 48 kHz
    Float32 start = gLastOutputSample;
    for (UInt32 i = 0; i < ramp; ++i) {
        Float32 t = 1.0f - ((Float32)(i + 1) / (Float32)ramp);
        dst[i] = start * t;
    }
    if (ramp < frames) {
        memset(dst + ramp, 0, (frames - ramp) * sizeof(Float32));
    }
    gLastOutputSample = 0.0f;
}

// Consumer-only: NEVER writes gWritePos. Handles epoch flushes and latency trimming.
static void RingRead(Float32 *dst, UInt32 frames) {
    UInt64 epoch = atomic_load_explicit(&gFlushEpoch, memory_order_acquire);
    UInt64 w = atomic_load_explicit(&gWritePos, memory_order_acquire);
    UInt64 r = atomic_load_explicit(&gReadPos, memory_order_relaxed);

    if (epoch != gConsumerObservedEpoch) {
        gConsumerObservedEpoch = epoch;
        r = w;
        atomic_store_explicit(&gReadPos, r, memory_order_release);
        FadeOutToSilence(dst, frames);
        return;
    }

    UInt64 lastWrite = atomic_load_explicit(&gLastWriteHostNs, memory_order_acquire);
    UInt64 now = NowNs();
    if (lastWrite == 0 || (now > lastWrite && (now - lastWrite) > kStaleTimeoutNs)) {
        if (r != w) {
            atomic_store_explicit(&gReadPos, w, memory_order_release);
        }
        FadeOutToSilence(dst, frames);
        return;
    }

    if (w <= r) {
        FadeOutToSilence(dst, frames);
        return;
    }

    UInt64 avail = w - r;
    if (avail > kConsumerMaxLagFrames) {
        // Consumer accumulated excess backlog; advance smoothly to live edge.
        r = w - kConsumerTargetLag;
        avail = w - r;
    }

    UInt32 toRead = (avail < frames) ? (UInt32)avail : frames;
    for (UInt32 i = 0; i < toRead; ++i) {
        dst[i] = gRing[(r + i) & kRingMask];
    }
    if (toRead > 0) {
        gLastOutputSample = dst[toRead - 1];
    }
    if (toRead < frames) {
        FadeOutToSilence(dst + toRead, frames - toRead);
    }
    atomic_store_explicit(&gReadPos, r + toRead, memory_order_release);
}

static AudioStreamBasicDescription MakeStreamFormat(void) {
    AudioStreamBasicDescription fmt;
    memset(&fmt, 0, sizeof(fmt));
    fmt.mSampleRate       = kSampleRate;
    fmt.mFormatID         = kAudioFormatLinearPCM;
    fmt.mFormatFlags      = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    fmt.mBytesPerPacket   = sizeof(Float32) * kChannelCount;
    fmt.mFramesPerPacket  = 1;
    fmt.mBytesPerFrame    = sizeof(Float32) * kChannelCount;
    fmt.mChannelsPerFrame = kChannelCount;
    fmt.mBitsPerChannel   = 32;
    return fmt;
}

static AudioStreamRangedDescription MakeRangedFormat(void) {
    AudioStreamRangedDescription desc;
    desc.mFormat = MakeStreamFormat();
    desc.mSampleRateRange.mMinimum = kSampleRate;
    desc.mSampleRateRange.mMaximum = kSampleRate;
    return desc;
}

static AudioServerPlugInDriverInterface gDriverInterface;
static AudioServerPlugInDriverInterface *gDriverInterfacePtr = &gDriverInterface;

// MARK: - IUnknown

static HRESULT QueryInterface(void *inDriver, REFIID inUUID, LPVOID *outInterface) {
    (void)inDriver;
    if (!outInterface) return E_POINTER;
    CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
    if (CFEqual(requested, IUnknownUUID) || CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID)) {
        pthread_mutex_lock(&gStateMutex);
        gRefCount += 1;
        pthread_mutex_unlock(&gStateMutex);
        *outInterface = &gDriverInterfacePtr;
        CFRelease(requested);
        return S_OK;
    }
    CFRelease(requested);
    *outInterface = NULL;
    return E_NOINTERFACE;
}

static ULONG AddRef(void *inDriver) {
    (void)inDriver;
    pthread_mutex_lock(&gStateMutex);
    UInt32 count = ++gRefCount;
    pthread_mutex_unlock(&gStateMutex);
    return count;
}

static ULONG Release(void *inDriver) {
    (void)inDriver;
    pthread_mutex_lock(&gStateMutex);
    UInt32 count = (gRefCount > 0) ? --gRefCount : 0;
    pthread_mutex_unlock(&gStateMutex);
    return count;
}

// MARK: - Lifecycle

static OSStatus Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost) {
    (void)inDriver;
    EnsureTimebase();
    pthread_mutex_lock(&gStateMutex);
    gHost = inHost;
    atomic_store_explicit(&gZeroTimeStampHost, mach_absolute_time(), memory_order_release);
    atomic_store_explicit(&gZeroTimeStampSeed, 1, memory_order_release);
    pthread_mutex_unlock(&gStateMutex);
    return noErr;
}

static OSStatus CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription,
                             const AudioServerPlugInClientInfo *inClientInfo, AudioObjectID *outDeviceObjectID) {
    (void)inDriver; (void)inDescription; (void)inClientInfo; (void)outDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID) {
    (void)inDriver; (void)inDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                const AudioServerPlugInClientInfo *inClientInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientInfo;
    return noErr;
}

static OSStatus RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                   const AudioServerPlugInClientInfo *inClientInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientInfo;
    return noErr;
}

static OSStatus PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                                 UInt64 inChangeAction, void *inChangeInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inChangeAction; (void)inChangeInfo;
    return noErr;
}

static OSStatus AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                               UInt64 inChangeAction, void *inChangeInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inChangeAction; (void)inChangeInfo;
    return noErr;
}

// MARK: - Properties

static inline bool IsAnyDeviceScope(AudioObjectPropertyScope scope) {
    return scope == kAudioObjectPropertyScopeGlobal
        || scope == kAudioObjectPropertyScopeInput
        || scope == kAudioObjectPropertyScopeOutput;
}

static Boolean HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID,
                           const AudioObjectPropertyAddress *inAddress) {
    (void)inDriver; (void)inClientProcessID;
    if (!inAddress) return false;
    AudioObjectPropertySelector sel = inAddress->mSelector;
    AudioObjectPropertyScope scope = inAddress->mScope;

    if (inObjectID == kObjectID_PlugIn) {
        if (scope != kAudioObjectPropertyScopeGlobal) return false;
        switch (sel) {
            case kAudioObjectPropertyBaseClass:
            case kAudioObjectPropertyClass:
            case kAudioObjectPropertyOwner:
            case kAudioObjectPropertyManufacturer:
            case kAudioObjectPropertyOwnedObjects:
            case kAudioPlugInPropertyDeviceList:
            case kAudioPlugInPropertyTranslateUIDToDevice:
            case kAudioPlugInPropertyResourceBundle:
            case kAudioObjectPropertyCustomPropertyInfoList:
                return true;
            default:
                return false;
        }
    }

    if (inObjectID == kObjectID_MicDevice || inObjectID == kObjectID_SinkDevice) {
        if (!IsAnyDeviceScope(scope)) return false;
        switch (sel) {
            case kAudioObjectPropertyBaseClass:
            case kAudioObjectPropertyClass:
            case kAudioObjectPropertyOwner:
            case kAudioObjectPropertyName:
            case kAudioObjectPropertyManufacturer:
            case kAudioDevicePropertyDeviceUID:
            case kAudioDevicePropertyModelUID:
            case kAudioDevicePropertyTransportType:
            case kAudioDevicePropertyRelatedDevices:
            case kAudioDevicePropertyClockDomain:
            case kAudioDevicePropertyDeviceIsAlive:
            case kAudioDevicePropertyDeviceIsRunning:
            case kAudioDevicePropertyNominalSampleRate:
            case kAudioDevicePropertyAvailableNominalSampleRates:
            case kAudioDevicePropertyIsHidden:
            case kAudioDevicePropertyZeroTimeStampPeriod:
            case kAudioDevicePropertyClockAlgorithm:
            case kAudioDevicePropertyClockIsStable:
            case kAudioObjectPropertyCustomPropertyInfoList:
                return scope == kAudioObjectPropertyScopeGlobal;
            case kAudioObjectPropertyOwnedObjects:
            case kAudioDevicePropertyStreams:
            case kAudioObjectPropertyControlList:
            case kAudioDevicePropertyLatency:
            case kAudioDevicePropertySafetyOffset:
            case kAudioDevicePropertyPreferredChannelsForStereo:
            case kAudioDevicePropertyPreferredChannelLayout:
            case kAudioDevicePropertyDeviceCanBeDefaultDevice:
            case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
                return true;
            default:
                return false;
        }
    }

    if (inObjectID == kObjectID_MicStream || inObjectID == kObjectID_SinkStream) {
        if (!IsAnyDeviceScope(scope)) return false;
        switch (sel) {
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
            case kAudioObjectPropertyCustomPropertyInfoList:
                return true;
            default:
                return false;
        }
    }
    return false;
}

static OSStatus IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                                   pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress,
                                   Boolean *outIsSettable) {
    (void)inDriver; (void)inClientProcessID;
    if (!inAddress || !outIsSettable) return kAudioHardwareIllegalOperationError;
    if (!HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) {
        return kAudioHardwareUnknownPropertyError;
    }
    *outIsSettable = false;
    return noErr;
}

static OSStatus GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                                    pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress,
                                    UInt32 inQualifierDataSize, const void *inQualifierData,
                                    UInt32 *outDataSize) {
    (void)inQualifierDataSize; (void)inQualifierData;
    if (!inAddress || !outDataSize) return kAudioHardwareIllegalOperationError;
    if (!HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) {
        UInt32 s = inAddress->mSelector;
        UInt32 sc = inAddress->mScope;
        os_log_error(OS_LOG_DEFAULT,
                     "WuyuAudio unknown GetPropertyDataSize obj=%{public}u sel=%{public}c%{public}c%{public}c%{public}c (0x%{public}08x) scope=%{public}c%{public}c%{public}c%{public}c",
                     (unsigned)inObjectID,
                     (char)((s >> 24) & 0xFF), (char)((s >> 16) & 0xFF),
                     (char)((s >> 8) & 0xFF), (char)(s & 0xFF), (unsigned)s,
                     (char)((sc >> 24) & 0xFF), (char)((sc >> 16) & 0xFF),
                     (char)((sc >> 8) & 0xFF), (char)(sc & 0xFF));
        return kAudioHardwareUnknownPropertyError;
    }
    AudioObjectPropertySelector sel = inAddress->mSelector;
    AudioObjectPropertyScope scope = inAddress->mScope;

    if (inObjectID == kObjectID_PlugIn) {
        switch (sel) {
            case kAudioObjectPropertyBaseClass:
            case kAudioObjectPropertyClass:
                *outDataSize = sizeof(AudioClassID); return noErr;
            case kAudioObjectPropertyOwner:
            case kAudioPlugInPropertyTranslateUIDToDevice:
                *outDataSize = sizeof(AudioObjectID); return noErr;
            case kAudioObjectPropertyManufacturer:
            case kAudioPlugInPropertyResourceBundle:
                *outDataSize = sizeof(CFStringRef); return noErr;
            case kAudioObjectPropertyOwnedObjects:
            case kAudioPlugInPropertyDeviceList:
                *outDataSize = 2 * sizeof(AudioObjectID); return noErr;
            case kAudioObjectPropertyCustomPropertyInfoList:
                *outDataSize = 0; return noErr;
            default:
                return kAudioHardwareUnknownPropertyError;
        }
    }

    if (inObjectID == kObjectID_MicDevice || inObjectID == kObjectID_SinkDevice) {
        bool isMic = (inObjectID == kObjectID_MicDevice);
        AudioObjectPropertyScope activeScope = isMic ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput;
        switch (sel) {
            case kAudioObjectPropertyBaseClass:
            case kAudioObjectPropertyClass:
                *outDataSize = sizeof(AudioClassID); return noErr;
            case kAudioObjectPropertyOwner:
            case kAudioDevicePropertyRelatedDevices:
                *outDataSize = sizeof(AudioObjectID); return noErr;
            case kAudioObjectPropertyName:
            case kAudioObjectPropertyManufacturer:
            case kAudioDevicePropertyDeviceUID:
            case kAudioDevicePropertyModelUID:
                *outDataSize = sizeof(CFStringRef); return noErr;
            case kAudioObjectPropertyOwnedObjects:
            case kAudioDevicePropertyStreams:
                *outDataSize = (scope == kAudioObjectPropertyScopeGlobal || scope == activeScope)
                    ? (UInt32)sizeof(AudioObjectID) : 0;
                return noErr;
            case kAudioObjectPropertyControlList:
            case kAudioObjectPropertyCustomPropertyInfoList:
                *outDataSize = 0; return noErr;
            case kAudioDevicePropertyTransportType:
            case kAudioDevicePropertyClockDomain:
            case kAudioDevicePropertyDeviceIsAlive:
            case kAudioDevicePropertyDeviceIsRunning:
            case kAudioDevicePropertyDeviceCanBeDefaultDevice:
            case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
            case kAudioDevicePropertyLatency:
            case kAudioDevicePropertySafetyOffset:
            case kAudioDevicePropertyIsHidden:
            case kAudioDevicePropertyZeroTimeStampPeriod:
            case kAudioDevicePropertyClockAlgorithm:
            case kAudioDevicePropertyClockIsStable:
                *outDataSize = sizeof(UInt32); return noErr;
            case kAudioDevicePropertyPreferredChannelsForStereo:
                *outDataSize = 2 * sizeof(UInt32); return noErr;
            case kAudioDevicePropertyNominalSampleRate:
                *outDataSize = sizeof(Float64); return noErr;
            case kAudioDevicePropertyAvailableNominalSampleRates:
                *outDataSize = sizeof(AudioValueRange); return noErr;
            case kAudioDevicePropertyPreferredChannelLayout:
                *outDataSize = (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) + sizeof(AudioChannelDescription));
                return noErr;
            default:
                return kAudioHardwareUnknownPropertyError;
        }
    }

    if (inObjectID == kObjectID_MicStream || inObjectID == kObjectID_SinkStream) {
        switch (sel) {
            case kAudioObjectPropertyBaseClass:
            case kAudioObjectPropertyClass:
                *outDataSize = sizeof(AudioClassID); return noErr;
            case kAudioObjectPropertyOwner:
                *outDataSize = sizeof(AudioObjectID); return noErr;
            case kAudioObjectPropertyName:
                *outDataSize = sizeof(CFStringRef); return noErr;
            case kAudioObjectPropertyOwnedObjects:
            case kAudioObjectPropertyCustomPropertyInfoList:
                *outDataSize = 0; return noErr;
            case kAudioStreamPropertyIsActive:
            case kAudioStreamPropertyDirection:
            case kAudioStreamPropertyTerminalType:
            case kAudioStreamPropertyStartingChannel:
            case kAudioStreamPropertyLatency:
                *outDataSize = sizeof(UInt32); return noErr;
            case kAudioStreamPropertyVirtualFormat:
            case kAudioStreamPropertyPhysicalFormat:
                *outDataSize = sizeof(AudioStreamBasicDescription); return noErr;
            case kAudioStreamPropertyAvailableVirtualFormats:
            case kAudioStreamPropertyAvailablePhysicalFormats:
                *outDataSize = sizeof(AudioStreamRangedDescription); return noErr;
            default:
                return kAudioHardwareUnknownPropertyError;
        }
    }
    return kAudioHardwareBadObjectError;
}

#define REQUIRE_SIZE(n) do { \
    if (inDataSize < (UInt32)(n)) { return kAudioHardwareBadPropertySizeError; } \
} while (0)

static OSStatus GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                                pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress,
                                UInt32 inQualifierDataSize, const void *inQualifierData,
                                UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    if (!inAddress || !outDataSize || !outData) return kAudioHardwareIllegalOperationError;
    if (!HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) {
        UInt32 s = inAddress->mSelector;
        UInt32 sc = inAddress->mScope;
        os_log_error(OS_LOG_DEFAULT,
                     "WuyuAudio unknown GetPropertyData obj=%{public}u sel=%{public}c%{public}c%{public}c%{public}c (0x%{public}08x) scope=%{public}c%{public}c%{public}c%{public}c",
                     (unsigned)inObjectID,
                     (char)((s >> 24) & 0xFF), (char)((s >> 16) & 0xFF),
                     (char)((s >> 8) & 0xFF), (char)(s & 0xFF), (unsigned)s,
                     (char)((sc >> 24) & 0xFF), (char)((sc >> 16) & 0xFF),
                     (char)((sc >> 8) & 0xFF), (char)(sc & 0xFF));
        return kAudioHardwareUnknownPropertyError;
    }
    AudioObjectPropertySelector sel = inAddress->mSelector;
    AudioObjectPropertyScope scope = inAddress->mScope;

    if (inObjectID == kObjectID_PlugIn) {
        switch (sel) {
            case kAudioObjectPropertyBaseClass:
                REQUIRE_SIZE(sizeof(AudioClassID));
                *(AudioClassID *)outData = kAudioObjectClassID;
                *outDataSize = sizeof(AudioClassID); return noErr;
            case kAudioObjectPropertyClass:
                REQUIRE_SIZE(sizeof(AudioClassID));
                *(AudioClassID *)outData = kAudioPlugInClassID;
                *outDataSize = sizeof(AudioClassID); return noErr;
            case kAudioObjectPropertyOwner:
                REQUIRE_SIZE(sizeof(AudioObjectID));
                *(AudioObjectID *)outData = kAudioObjectUnknown;
                *outDataSize = sizeof(AudioObjectID); return noErr;
            case kAudioObjectPropertyManufacturer:
                REQUIRE_SIZE(sizeof(CFStringRef));
                *(CFStringRef *)outData = CFSTR("Wuyu");
                *outDataSize = sizeof(CFStringRef); return noErr;
            case kAudioPlugInPropertyResourceBundle:
                REQUIRE_SIZE(sizeof(CFStringRef));
                *(CFStringRef *)outData = CFSTR("");
                *outDataSize = sizeof(CFStringRef); return noErr;
            case kAudioObjectPropertyOwnedObjects:
            case kAudioPlugInPropertyDeviceList: {
                UInt32 count = inDataSize / (UInt32)sizeof(AudioObjectID);
                AudioObjectID *list = (AudioObjectID *)outData;
                if (count >= 1) list[0] = kObjectID_MicDevice;
                if (count >= 2) list[1] = kObjectID_SinkDevice;
                *outDataSize = (count >= 2 ? 2u : count) * (UInt32)sizeof(AudioObjectID);
                return noErr;
            }
            case kAudioObjectPropertyCustomPropertyInfoList:
                *outDataSize = 0; return noErr;
            case kAudioPlugInPropertyTranslateUIDToDevice: {
                REQUIRE_SIZE(sizeof(AudioObjectID));
                if (inQualifierDataSize < sizeof(CFStringRef) || !inQualifierData) {
                    return kAudioHardwareBadPropertySizeError;
                }
                CFStringRef uid = *(const CFStringRef *)inQualifierData;
                AudioObjectID result = kAudioObjectUnknown;
                if (uid) {
                    if (CFEqual(uid, CFSTR("com.wuyu.display.mic"))) {
                        result = kObjectID_MicDevice;
                    } else if (CFEqual(uid, CFSTR("com.wuyu.display.mic.sink"))) {
                        result = kObjectID_SinkDevice;
                    }
                }
                *(AudioObjectID *)outData = result;
                *outDataSize = sizeof(AudioObjectID);
                return noErr;
            }
            default:
                return kAudioHardwareUnknownPropertyError;
        }
    }

    if (inObjectID == kObjectID_MicDevice || inObjectID == kObjectID_SinkDevice) {
        bool isMic = (inObjectID == kObjectID_MicDevice);
        AudioObjectPropertyScope activeScope = isMic ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput;
        AudioObjectID streamID = isMic ? kObjectID_MicStream : kObjectID_SinkStream;
        switch (sel) {
            case kAudioObjectPropertyBaseClass:
                REQUIRE_SIZE(sizeof(AudioClassID));
                *(AudioClassID *)outData = kAudioObjectClassID;
                *outDataSize = sizeof(AudioClassID); return noErr;
            case kAudioObjectPropertyClass:
                REQUIRE_SIZE(sizeof(AudioClassID));
                *(AudioClassID *)outData = kAudioDeviceClassID;
                *outDataSize = sizeof(AudioClassID); return noErr;
            case kAudioObjectPropertyOwner:
                REQUIRE_SIZE(sizeof(AudioObjectID));
                *(AudioObjectID *)outData = kObjectID_PlugIn;
                *outDataSize = sizeof(AudioObjectID); return noErr;
            case kAudioObjectPropertyName:
                REQUIRE_SIZE(sizeof(CFStringRef));
                *(CFStringRef *)outData = isMic ? CFSTR("Wuyu Display Mic") : CFSTR("Wuyu Display Mic Sink");
                *outDataSize = sizeof(CFStringRef); return noErr;
            case kAudioObjectPropertyManufacturer:
                REQUIRE_SIZE(sizeof(CFStringRef));
                *(CFStringRef *)outData = CFSTR("Wuyu");
                *outDataSize = sizeof(CFStringRef); return noErr;
            case kAudioDevicePropertyDeviceUID:
                REQUIRE_SIZE(sizeof(CFStringRef));
                *(CFStringRef *)outData = isMic ? CFSTR("com.wuyu.display.mic") : CFSTR("com.wuyu.display.mic.sink");
                *outDataSize = sizeof(CFStringRef); return noErr;
            case kAudioDevicePropertyModelUID:
                REQUIRE_SIZE(sizeof(CFStringRef));
                *(CFStringRef *)outData = isMic ? CFSTR("com.wuyu.display.mic.model") : CFSTR("com.wuyu.display.mic.sink.model");
                *outDataSize = sizeof(CFStringRef); return noErr;
            case kAudioDevicePropertyTransportType:
                REQUIRE_SIZE(sizeof(UInt32));
                *(UInt32 *)outData = kAudioDeviceTransportTypeVirtual;
                *outDataSize = sizeof(UInt32); return noErr;
            case kAudioDevicePropertyRelatedDevices: {
                UInt32 count = inDataSize / (UInt32)sizeof(AudioObjectID);
                if (count >= 1) {
                    *(AudioObjectID *)outData = inObjectID;
                    *outDataSize = sizeof(AudioObjectID);
                } else {
                    *outDataSize = 0;
                }
                return noErr;
            }
            case kAudioDevicePropertyClockDomain:
                REQUIRE_SIZE(sizeof(UInt32));
                *(UInt32 *)outData = 0;
                *outDataSize = sizeof(UInt32); return noErr;
            case kAudioDevicePropertyDeviceIsAlive:
                REQUIRE_SIZE(sizeof(UInt32));
                *(UInt32 *)outData = 1;
                *outDataSize = sizeof(UInt32); return noErr;
            case kAudioDevicePropertyDeviceIsRunning:
                REQUIRE_SIZE(sizeof(UInt32));
                pthread_mutex_lock(&gStateMutex);
                *(UInt32 *)outData = (isMic ? gMicIOClients : gSinkIOClients) > 0 ? 1 : 0;
                pthread_mutex_unlock(&gStateMutex);
                *outDataSize = sizeof(UInt32); return noErr;
            case kAudioDevicePropertyDeviceCanBeDefaultDevice:
                REQUIRE_SIZE(sizeof(UInt32));
                *(UInt32 *)outData = (isMic && scope == kAudioObjectPropertyScopeInput) ? 1 : 0;
                *outDataSize = sizeof(UInt32); return noErr;
            case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
                REQUIRE_SIZE(sizeof(UInt32));
                *(UInt32 *)outData = 0;
                *outDataSize = sizeof(UInt32); return noErr;
            case kAudioDevicePropertyLatency:
            case kAudioDevicePropertySafetyOffset:
                REQUIRE_SIZE(sizeof(UInt32));
                *(UInt32 *)outData = 0;
                *outDataSize = sizeof(UInt32); return noErr;
            case kAudioDevicePropertyIsHidden:
                REQUIRE_SIZE(sizeof(UInt32));
                *(UInt32 *)outData = isMic ? 0 : 1;
                *outDataSize = sizeof(UInt32); return noErr;
            case kAudioObjectPropertyOwnedObjects:
            case kAudioDevicePropertyStreams:
                if (scope == kAudioObjectPropertyScopeGlobal || scope == activeScope) {
                    if (inDataSize >= sizeof(AudioObjectID)) {
                        *(AudioObjectID *)outData = streamID;
                        *outDataSize = sizeof(AudioObjectID);
                    } else {
                        *outDataSize = 0;
                    }
                } else {
                    *outDataSize = 0;
                }
                return noErr;
            case kAudioObjectPropertyControlList:
            case kAudioObjectPropertyCustomPropertyInfoList:
                *outDataSize = 0; return noErr;
            case kAudioDevicePropertyNominalSampleRate:
                REQUIRE_SIZE(sizeof(Float64));
                *(Float64 *)outData = kSampleRate;
                *outDataSize = sizeof(Float64); return noErr;
            case kAudioDevicePropertyAvailableNominalSampleRates: {
                UInt32 count = inDataSize / (UInt32)sizeof(AudioValueRange);
                if (count >= 1) {
                    AudioValueRange range = { kSampleRate, kSampleRate };
                    *(AudioValueRange *)outData = range;
                    *outDataSize = sizeof(AudioValueRange);
                } else {
                    *outDataSize = 0;
                }
                return noErr;
            }
            case kAudioDevicePropertyZeroTimeStampPeriod:
                REQUIRE_SIZE(sizeof(UInt32));
                *(UInt32 *)outData = kZeroTimeStampPeriod;
                *outDataSize = sizeof(UInt32); return noErr;
            case kAudioDevicePropertyClockAlgorithm:
                REQUIRE_SIZE(sizeof(UInt32));
                *(UInt32 *)outData = kAudioDeviceClockAlgorithmSimpleIIR;
                *outDataSize = sizeof(UInt32); return noErr;
            case kAudioDevicePropertyClockIsStable:
                REQUIRE_SIZE(sizeof(UInt32));
                *(UInt32 *)outData = 1;
                *outDataSize = sizeof(UInt32); return noErr;
            case kAudioDevicePropertyPreferredChannelsForStereo: {
                REQUIRE_SIZE(2 * sizeof(UInt32));
                UInt32 *channels = (UInt32 *)outData;
                channels[0] = 1;
                channels[1] = 1;
                *outDataSize = 2 * sizeof(UInt32);
                return noErr;
            }
            case kAudioDevicePropertyPreferredChannelLayout: {
                const UInt32 needed = (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) + sizeof(AudioChannelDescription));
                REQUIRE_SIZE(needed);
                AudioChannelLayout *layout = (AudioChannelLayout *)outData;
                memset(layout, 0, needed);
                layout->mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
                layout->mNumberChannelDescriptions = 1;
                layout->mChannelDescriptions[0].mChannelLabel = kAudioChannelLabel_Mono;
                *outDataSize = needed;
                return noErr;
            }
            default:
                return kAudioHardwareUnknownPropertyError;
        }
    }

    if (inObjectID == kObjectID_MicStream || inObjectID == kObjectID_SinkStream) {
        bool isMic = (inObjectID == kObjectID_MicStream);
        switch (sel) {
            case kAudioObjectPropertyBaseClass:
                REQUIRE_SIZE(sizeof(AudioClassID));
                *(AudioClassID *)outData = kAudioObjectClassID;
                *outDataSize = sizeof(AudioClassID); return noErr;
            case kAudioObjectPropertyClass:
                REQUIRE_SIZE(sizeof(AudioClassID));
                *(AudioClassID *)outData = kAudioStreamClassID;
                *outDataSize = sizeof(AudioClassID); return noErr;
            case kAudioObjectPropertyOwner:
                REQUIRE_SIZE(sizeof(AudioObjectID));
                *(AudioObjectID *)outData = isMic ? kObjectID_MicDevice : kObjectID_SinkDevice;
                *outDataSize = sizeof(AudioObjectID); return noErr;
            case kAudioObjectPropertyName:
                REQUIRE_SIZE(sizeof(CFStringRef));
                *(CFStringRef *)outData = isMic ? CFSTR("Wuyu Display Mic Stream") : CFSTR("Wuyu Display Mic Sink Stream");
                *outDataSize = sizeof(CFStringRef); return noErr;
            case kAudioObjectPropertyOwnedObjects:
            case kAudioObjectPropertyCustomPropertyInfoList:
                *outDataSize = 0; return noErr;
            case kAudioStreamPropertyIsActive:
                REQUIRE_SIZE(sizeof(UInt32));
                *(UInt32 *)outData = 1;
                *outDataSize = sizeof(UInt32); return noErr;
            case kAudioStreamPropertyDirection:
                REQUIRE_SIZE(sizeof(UInt32));
                *(UInt32 *)outData = isMic ? 1 : 0;
                *outDataSize = sizeof(UInt32); return noErr;
            case kAudioStreamPropertyTerminalType:
                REQUIRE_SIZE(sizeof(UInt32));
                *(UInt32 *)outData = isMic ? kAudioStreamTerminalTypeMicrophone : kAudioStreamTerminalTypeSpeaker;
                *outDataSize = sizeof(UInt32); return noErr;
            case kAudioStreamPropertyStartingChannel:
                REQUIRE_SIZE(sizeof(UInt32));
                *(UInt32 *)outData = 1;
                *outDataSize = sizeof(UInt32); return noErr;
            case kAudioStreamPropertyLatency:
                REQUIRE_SIZE(sizeof(UInt32));
                *(UInt32 *)outData = 0;
                *outDataSize = sizeof(UInt32); return noErr;
            case kAudioStreamPropertyVirtualFormat:
            case kAudioStreamPropertyPhysicalFormat:
                REQUIRE_SIZE(sizeof(AudioStreamBasicDescription));
                *(AudioStreamBasicDescription *)outData = MakeStreamFormat();
                *outDataSize = sizeof(AudioStreamBasicDescription); return noErr;
            case kAudioStreamPropertyAvailableVirtualFormats:
            case kAudioStreamPropertyAvailablePhysicalFormats: {
                UInt32 count = inDataSize / (UInt32)sizeof(AudioStreamRangedDescription);
                if (count >= 1) {
                    *(AudioStreamRangedDescription *)outData = MakeRangedFormat();
                    *outDataSize = sizeof(AudioStreamRangedDescription);
                } else {
                    *outDataSize = 0;
                }
                return noErr;
            }
            default:
                return kAudioHardwareUnknownPropertyError;
        }
    }
    return kAudioHardwareBadObjectError;
}

#undef REQUIRE_SIZE

static OSStatus SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                                pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress,
                                UInt32 inQualifierDataSize, const void *inQualifierData,
                                UInt32 inDataSize, const void *inData) {
    (void)inDriver; (void)inObjectID; (void)inClientProcessID; (void)inAddress;
    (void)inQualifierDataSize; (void)inQualifierData; (void)inDataSize; (void)inData;
    return kAudioHardwareUnsupportedOperationError;
}

// MARK: - IO Operations

static OSStatus StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
    (void)inDriver; (void)inClientID;
    EnsureTimebase();
    pthread_mutex_lock(&gStateMutex);
    bool wasIdle = (gMicIOClients == 0 && gSinkIOClients == 0);
    if (inDeviceObjectID == kObjectID_MicDevice) {
        if (gMicIOClients == 0) {
            atomic_fetch_add_explicit(&gFlushEpoch, 1, memory_order_acq_rel);
        }
        gMicIOClients += 1;
    } else if (inDeviceObjectID == kObjectID_SinkDevice) {
        gSinkIOClients += 1;
    }
    if (wasIdle) {
        atomic_store_explicit(&gZeroTimeStampHost, mach_absolute_time(), memory_order_release);
        atomic_fetch_add_explicit(&gZeroTimeStampSeed, 1, memory_order_acq_rel);
    }
    pthread_mutex_unlock(&gStateMutex);
    return noErr;
}

static OSStatus StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
    (void)inDriver; (void)inClientID;
    pthread_mutex_lock(&gStateMutex);
    if (inDeviceObjectID == kObjectID_MicDevice && gMicIOClients > 0) {
        gMicIOClients -= 1;
        if (gMicIOClients == 0) {
            atomic_fetch_add_explicit(&gFlushEpoch, 1, memory_order_acq_rel);
        }
    } else if (inDeviceObjectID == kObjectID_SinkDevice && gSinkIOClients > 0) {
        gSinkIOClients -= 1;
        if (gSinkIOClients == 0) {
            atomic_store_explicit(&gLastWriteHostNs, 0, memory_order_release);
            atomic_fetch_add_explicit(&gFlushEpoch, 1, memory_order_acq_rel);
        }
    }
    pthread_mutex_unlock(&gStateMutex);
    return noErr;
}

static OSStatus GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                 UInt32 inClientID, Float64 *outSampleTime, UInt64 *outHostTime,
                                 UInt64 *outSeed) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientID;
    if (!outSampleTime || !outHostTime || !outSeed) return kAudioHardwareIllegalOperationError;
    EnsureTimebase();

    // Coherent snapshot of (seed, anchorHost): retry if StartIO rotated the anchor mid-read.
    UInt64 seed1, seed2, anchor;
    do {
        seed1  = atomic_load_explicit(&gZeroTimeStampSeed, memory_order_acquire);
        anchor = atomic_load_explicit(&gZeroTimeStampHost, memory_order_acquire);
        seed2  = atomic_load_explicit(&gZeroTimeStampSeed, memory_order_acquire);
    } while (seed1 != seed2);

    UInt64 now = mach_absolute_time();
    Float64 ticksPerCycle = gHostTicksPerFrame * (Float64)kZeroTimeStampPeriod;
    UInt64 elapsedTicks = (now > anchor) ? (now - anchor) : 0;
    UInt64 cycles = (ticksPerCycle > 0.0) ? (UInt64)((Float64)elapsedTicks / ticksPerCycle) : 0;
    *outSampleTime = (Float64)(cycles * kZeroTimeStampPeriod);
    *outHostTime   = anchor + (UInt64)((Float64)cycles * ticksPerCycle);
    *outSeed       = seed1;
    return noErr;
}

static OSStatus WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                  UInt32 inClientID, UInt32 inOperationID, Boolean *outWillDo,
                                  Boolean *outWillDoInPlace) {
    (void)inDriver; (void)inClientID;
    Boolean willDo = false;
    if (inDeviceObjectID == kObjectID_MicDevice && inOperationID == kAudioServerPlugInIOOperationReadInput) {
        willDo = true;
    } else if (inDeviceObjectID == kObjectID_SinkDevice && inOperationID == kAudioServerPlugInIOOperationWriteMix) {
        willDo = true;
    }
    if (outWillDo) *outWillDo = willDo;
    if (outWillDoInPlace) *outWillDoInPlace = true;
    return noErr;
}

static OSStatus BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                 UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize,
                                 const AudioServerPlugInIOCycleInfo *inIOCycleInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientID;
    (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    return noErr;
}

static OSStatus DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                              AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID,
                              UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo,
                              void *ioMainBuffer, void *ioSecondaryBuffer) {
    (void)inDriver; (void)inStreamObjectID; (void)inClientID;
    (void)inIOCycleInfo; (void)ioSecondaryBuffer;
    if (!ioMainBuffer || inIOBufferFrameSize == 0) return noErr;

    if (inDeviceObjectID == kObjectID_SinkDevice && inOperationID == kAudioServerPlugInIOOperationWriteMix) {
        RingWrite((const Float32 *)ioMainBuffer, inIOBufferFrameSize);
    } else if (inDeviceObjectID == kObjectID_MicDevice && inOperationID == kAudioServerPlugInIOOperationReadInput) {
        RingRead((Float32 *)ioMainBuffer, inIOBufferFrameSize);
    }
    return noErr;
}

static OSStatus EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                               UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize,
                               const AudioServerPlugInIOCycleInfo *inIOCycleInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientID;
    (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    return noErr;
}

static AudioServerPlugInDriverInterface gDriverInterface = {
    NULL,
    QueryInterface,
    AddRef,
    Release,
    Initialize,
    CreateDevice,
    DestroyDevice,
    AddDeviceClient,
    RemoveDeviceClient,
    PerformDeviceConfigurationChange,
    AbortDeviceConfigurationChange,
    HasProperty,
    IsPropertySettable,
    GetPropertyDataSize,
    GetPropertyData,
    SetPropertyData,
    StartIO,
    StopIO,
    GetZeroTimeStamp,
    WillDoIOOperation,
    BeginIOOperation,
    DoIOOperation,
    EndIOOperation
};

void *WuyuAudioDriverCreate(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID) {
    (void)inAllocator;
    if (CFEqual(inRequestedTypeUUID, kAudioServerPlugInTypeUUID)) {
        return &gDriverInterfacePtr;
    }
    return NULL;
}
