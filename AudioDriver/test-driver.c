// test-driver.c — Standalone C unit tests for WuyuAudioDriver.c
// Tests HAL property size checks, invalid scopes, ZeroTimeStampPeriod >= 10923,
// UID translation, hidden sink visibility, SPSC ring overflow & StopIO flush.

#include "WuyuAudioDriver.c"
#include <assert.h>
#include <math.h>
#include <stdio.h>

static void test_plugin_factory_and_properties(void) {
    void *raw = WuyuAudioDriverCreate(NULL, kAudioServerPlugInTypeUUID);
    assert(raw != NULL);
    AudioServerPlugInDriverRef driver = (AudioServerPlugInDriverRef)raw;
    AudioServerPlugInDriverInterface *iface = *driver;

    assert(iface->Initialize(driver, NULL) == noErr);

    // ZeroTimeStampPeriod must satisfy macOS 27 SDK minimum (>= 10923 frames)
    AudioObjectPropertyAddress ztsAddr = {
        kAudioDevicePropertyZeroTimeStampPeriod,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    UInt32 period = 0, outSize = 0;
    // Short buffer must fail with kAudioHardwareBadPropertySizeError
    assert(iface->GetPropertyData(driver, kObjectID_MicDevice, 0, &ztsAddr, 0, NULL, 2, &outSize, &period)
           == kAudioHardwareBadPropertySizeError);
    assert(iface->GetPropertyData(driver, kObjectID_MicDevice, 0, &ztsAddr, 0, NULL, sizeof(period), &outSize, &period)
           == noErr);
    assert(outSize == sizeof(UInt32));
    assert(period >= 10923u);

    // Channel layout short buffer must NOT overwrite memory
    AudioObjectPropertyAddress layoutAddr = {
        kAudioDevicePropertyPreferredChannelLayout,
        kAudioObjectPropertyScopeInput,
        kAudioObjectPropertyElementMain
    };
    UInt8 guardBuf[128];
    memset(guardBuf, 0xAA, sizeof(guardBuf));
    assert(iface->GetPropertyData(driver, kObjectID_MicDevice, 0, &layoutAddr, 0, NULL, 4, &outSize, guardBuf)
           == kAudioHardwareBadPropertySizeError);
    for (int i = 0; i < 128; ++i) { assert(guardBuf[i] == 0xAA); }

    // PreferredChannelsForStereo maps both channels to channel 1 on mono devices
    AudioObjectPropertyAddress stereoAddr = {
        kAudioDevicePropertyPreferredChannelsForStereo,
        kAudioObjectPropertyScopeInput,
        kAudioObjectPropertyElementMain
    };
    UInt32 stereoPair[2] = { 0, 0 };
    assert(iface->HasProperty(driver, kObjectID_MicDevice, 0, &stereoAddr));
    assert(iface->GetPropertyData(driver, kObjectID_MicDevice, 0, &stereoAddr, 0, NULL,
                                  sizeof(stereoPair), &outSize, stereoPair) == noErr);
    assert(outSize == sizeof(stereoPair) && stereoPair[0] == 1 && stereoPair[1] == 1);

    // Latency & SafetyOffset must answer on both Input and Output scopes
    AudioObjectPropertyAddress outLatencyAddr = {
        kAudioDevicePropertyLatency,
        kAudioObjectPropertyScopeOutput,
        kAudioObjectPropertyElementMain
    };
    UInt32 lat = 99;
    assert(iface->GetPropertyData(driver, kObjectID_MicDevice, 0, &outLatencyAddr, 0, NULL,
                                  sizeof(lat), &outSize, &lat) == noErr && lat == 0);

    // Invalid scope on plugin must return false / unknown property
    AudioObjectPropertyAddress badScope = {
        kAudioPlugInPropertyDeviceList,
        kAudioObjectPropertyScopeInput,
        kAudioObjectPropertyElementMain
    };
    assert(!iface->HasProperty(driver, kObjectID_PlugIn, 0, &badScope));
    assert(iface->GetPropertyDataSize(driver, kObjectID_PlugIn, 0, &badScope, 0, NULL, &outSize)
           == kAudioHardwareUnknownPropertyError);

    // Hidden flag: Mic visible (0), Sink hidden (1)
    AudioObjectPropertyAddress hiddenAddr = {
        kAudioDevicePropertyIsHidden,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    UInt32 hidden = 99;
    assert(iface->GetPropertyData(driver, kObjectID_MicDevice, 0, &hiddenAddr, 0, NULL, sizeof(hidden), &outSize, &hidden) == noErr);
    assert(hidden == 0);
    assert(iface->GetPropertyData(driver, kObjectID_SinkDevice, 0, &hiddenAddr, 0, NULL, sizeof(hidden), &outSize, &hidden) == noErr);
    assert(hidden == 1);

    // UID translation
    AudioObjectPropertyAddress uidAddr = {
        kAudioPlugInPropertyTranslateUIDToDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    CFStringRef sinkUID = CFSTR("com.wuyu.display.mic.sink");
    AudioObjectID devID = kAudioObjectUnknown;
    assert(iface->GetPropertyData(driver, kObjectID_PlugIn, 0, &uidAddr, sizeof(sinkUID), &sinkUID, sizeof(devID), &outSize, &devID) == noErr);
    assert(devID == kObjectID_SinkDevice);

    // Zero timestamp monotonicity
    assert(iface->StartIO(driver, kObjectID_MicDevice, 1) == noErr);
    Float64 st1 = -1, st2 = -1;
    UInt64 ht1 = 0, ht2 = 0, seed1 = 0, seed2 = 0;
    assert(iface->GetZeroTimeStamp(driver, kObjectID_MicDevice, 1, &st1, &ht1, &seed1) == noErr);
    assert(iface->GetZeroTimeStamp(driver, kObjectID_MicDevice, 1, &st2, &ht2, &seed2) == noErr);
    assert(st2 >= st1 && ht2 >= ht1 && seed1 == seed2);
    assert(iface->StopIO(driver, kObjectID_MicDevice, 1) == noErr);

    printf("PASS: test_plugin_factory_and_properties\n");
}

static void test_ring_spsc_overflow_and_flush(void) {
    void *raw = WuyuAudioDriverCreate(NULL, kAudioServerPlugInTypeUUID);
    AudioServerPlugInDriverRef driver = (AudioServerPlugInDriverRef)raw;
    AudioServerPlugInDriverInterface *iface = *driver;

    assert(iface->StartIO(driver, kObjectID_SinkDevice, 1) == noErr);
    assert(iface->StartIO(driver, kObjectID_MicDevice, 2) == noErr);

    // First read aligns consumer epoch
    Float32 out[128];
    assert(iface->DoIOOperation(driver, kObjectID_MicDevice, kObjectID_MicStream, 2,
                                kAudioServerPlugInIOOperationReadInput, 128, NULL, out, NULL) == noErr);

    // Write ramp samples via Sink WriteMix
    Float32 in[128];
    for (int i = 0; i < 128; ++i) in[i] = (Float32)i / 128.0f;
    assert(iface->DoIOOperation(driver, kObjectID_SinkDevice, kObjectID_SinkStream, 1,
                                kAudioServerPlugInIOOperationWriteMix, 128, NULL, in, NULL) == noErr);

    // Read back via Mic ReadInput
    memset(out, 0, sizeof(out));
    assert(iface->DoIOOperation(driver, kObjectID_MicDevice, kObjectID_MicStream, 2,
                                kAudioServerPlugInIOOperationReadInput, 128, NULL, out, NULL) == noErr);
    for (int i = 0; i < 128; ++i) {
        assert(fabsf(out[i] - in[i]) < 1e-6f);
    }

    // Write again, then StopIO + StartIO must flush stale speech (no replay!)
    assert(iface->DoIOOperation(driver, kObjectID_SinkDevice, kObjectID_SinkStream, 1,
                                kAudioServerPlugInIOOperationWriteMix, 128, NULL, in, NULL) == noErr);
    assert(iface->StopIO(driver, kObjectID_SinkDevice, 1) == noErr);
    assert(iface->StartIO(driver, kObjectID_SinkDevice, 1) == noErr);

    memset(out, 0x3F, sizeof(out));
    assert(iface->DoIOOperation(driver, kObjectID_MicDevice, kObjectID_MicStream, 2,
                                kAudioServerPlugInIOOperationReadInput, 128, NULL, out, NULL) == noErr);
    // Smooth 2 ms (96-sample) de-click fade out to zero, followed by exact silence.
    for (int i = 1; i < 96; ++i) {
        assert(out[i] <= out[i - 1]);
    }
    for (int i = 96; i < 128; ++i) {
        assert(out[i] == 0.0f);
    }
    // Subsequent read is completely silent (no stale speech replay).
    memset(out, 0x3F, sizeof(out));
    assert(iface->DoIOOperation(driver, kObjectID_MicDevice, kObjectID_MicStream, 2,
                                kAudioServerPlugInIOOperationReadInput, 128, NULL, out, NULL) == noErr);
    for (int i = 0; i < 128; ++i) {
        assert(out[i] == 0.0f);
    }

    // Capacity saturation: writing > kRingCapacity without consumer must not wrap-overwrite
    Float32 chunk[1024];
    for (int i = 0; i < 1024; ++i) chunk[i] = 0.5f;
    for (int b = 0; b < 80; ++b) {
        RingWrite(chunk, 1024);
    }
    UInt64 w = atomic_load(&gWritePos);
    UInt64 r = atomic_load(&gReadPos);
    assert((w - r) <= kRingCapacity);

    assert(iface->StopIO(driver, kObjectID_MicDevice, 2) == noErr);
    assert(iface->StopIO(driver, kObjectID_SinkDevice, 1) == noErr);

    printf("PASS: test_ring_spsc_overflow_and_flush\n");
}

int main(void) {
    test_plugin_factory_and_properties();
    test_ring_spsc_overflow_and_flush();
    printf("ALL WuyuAudioDriver C TESTS PASSED!\n");
    return 0;
}
