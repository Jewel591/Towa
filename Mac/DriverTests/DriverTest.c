// Test only the supplied bundle in this process. No system installation or device changes.
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <assert.h>
#include <string.h>
#include <stdio.h>
#include <unistd.h>

typedef AudioServerPlugInDriverRef Driver;

static void push(Driver driver, UInt32 device, const float *samples, size_t frames) {
    AudioObjectPropertyAddress a = {'twm1', kAudioObjectPropertyScopeGlobal, 0};
    CFDataRef data = CFDataCreate(NULL, (const UInt8 *)samples, frames * sizeof(float));
    OSStatus status = (*driver)->SetPropertyData(driver, device, getpid(), &a, 0, NULL, sizeof(data), &data);
    assert(status == noErr);
    CFRelease(data);
}

static void pull(Driver driver, UInt32 device, UInt32 stream, float *out, UInt32 n) {
    AudioServerPlugInIOCycleInfo cycle = {0};
    assert((*driver)->DoIOOperation(driver, device, stream, 1, kAudioServerPlugInIOOperationReadInput,
                                    n, &cycle, out, NULL) == noErr);
}

// H03–H06. The benchmark supplies synthetic PCM through a private pipe. Return counters only.
static void benchmark(Driver driver, UInt32 device, UInt32 stream) {
    UInt32 command;
    UInt64 audible = 0;
    while (fread(&command, sizeof(command), 1, stdin) == 1) {
        float samples[480];
        if (command == 1) {
            assert(!(*driver)->StartIO(driver, device, 1));
        } else if (command == 2) {
            assert(!(*driver)->StopIO(driver, device, 1));
        } else if (command == 0) {
            push(driver, device, NULL, 0);
            pull(driver, device, stream, samples, 480);
            for (int i = 0; i < 480; i++) assert(samples[i] == 0);
        } else {
            assert(command == sizeof(samples));
            assert(fread(samples, sizeof(samples), 1, stdin) == 1);
            push(driver, device, samples, 480);
            pull(driver, device, stream, samples, 480);
            for (int i = 0; i < 480; i++) {
                if (samples[i] > 0.01f || samples[i] < -0.01f) { audible++; break; }
            }
        }
        AudioObjectPropertyAddress a = {'twm1', kAudioObjectPropertyScopeGlobal, 0};
        CFDataRef stats = NULL;
        UInt32 n;
        assert(!(*driver)->GetPropertyData(driver, device, getpid(), &a, 0, NULL, sizeof(stats), &n, &stats));
        assert(CFDataGetLength(stats) == 3 * sizeof(UInt64));
        assert(fwrite(CFDataGetBytePtr(stats), 3 * sizeof(UInt64), 1, stdout) == 1);
        CFRelease(stats);
        assert(fwrite(&audible, sizeof(audible), 1, stdout) == 1);
        assert(!fflush(stdout));
    }
}

int main(int argc, const char *argv[]) {
    assert(argc == 2 || (argc == 3 && !strcmp(argv[2], "--stream")));
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)argv[1], strlen(argv[1]), true);
    CFPlugInRef plugin = CFPlugInCreate(NULL, url);
    assert(plugin);
    CFBundleRef bundle = CFPlugInGetBundle(plugin);
    assert(CFBundleGetValueForInfoDictionaryKey(bundle, kCFBundleExecutableKey));
    CFArrayRef ids = CFPlugInFindFactoriesForPlugInTypeInPlugIn(kAudioServerPlugInTypeUUID, plugin);
    assert(ids && CFArrayGetCount(ids) == 1);
    Driver driver = CFPlugInInstanceCreate(NULL, CFArrayGetValueAtIndex(ids, 0), kAudioServerPlugInTypeUUID);
    assert(driver);
    AudioServerPlugInHostInterface host = {0};
    assert((*driver)->Initialize(driver, &host) == noErr);
    UInt32 n, device = 0, stream = 0;
    AudioObjectPropertyAddress a = {kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal, 0};
    assert(!(*driver)->GetPropertyData(driver, 1, getpid(), &a, 0, NULL, 4, &n, &device) && n == 4 && device);
    a = (AudioObjectPropertyAddress){kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, 0};
    assert(!(*driver)->GetPropertyDataSize(driver, device, getpid(), &a, 0, NULL, &n) && n == 0);
    a.mScope = kAudioObjectPropertyScopeInput;
    assert(!(*driver)->GetPropertyData(driver, device, getpid(), &a, 0, NULL, 4, &n, &stream) && stream);
    a = (AudioObjectPropertyAddress){kAudioStreamPropertyVirtualFormat, kAudioObjectPropertyScopeGlobal, 0};
    AudioStreamBasicDescription format;
    assert(!(*driver)->GetPropertyData(driver, stream, getpid(), &a, 0, NULL, sizeof(format), &n, &format));
    assert(format.mChannelsPerFrame == 1 && format.mSampleRate == 48000 && format.mBitsPerChannel == 32);
    if (argc == 3) {
        benchmark(driver, device, stream);
        (*driver)->Release(driver);
        CFRelease(ids);
        CFRelease(plugin);
        CFRelease(url);
        return 0;
    }
    float source[480], output[512];
    for (int i = 0; i < 480; i++) source[i] = (float)(i + 1) / 480;
    push(driver, device, source, 480);
    assert(!(*driver)->StartIO(driver, device, 1));
    pull(driver, device, stream, output, 512);
    for (int i = 0; i < 512; i++) assert(output[i] == 0);
    for (int i = 0; i < 40; i++) {
        push(driver, device, source, 480);
        pull(driver, device, stream, output, 201);
        assert(!memcmp(output, source, 201 * sizeof(float)));
        pull(driver, device, stream, output, 300);
        assert(!memcmp(output, source + 201, 279 * sizeof(float)));
        for (int j = 279; j < 300; j++) assert(output[j] == 0);
    }
    a.mSelector = 'twm1';
    CFDataRef stats = NULL;
    assert(!(*driver)->GetPropertyData(driver, device, getpid(), &a, 0, NULL, sizeof(stats), &n, &stats));
    UInt64 counters[3];
    assert(CFDataGetLength(stats) == sizeof(counters));
    memcpy(counters, CFDataGetBytePtr(stats), sizeof(counters));
    assert(counters[0] == 1 && counters[1] == 19200 && counters[2] == 19200);
    CFRelease(stats);
    push(driver, device, source, 480);
    push(driver, device, NULL, 0);
    pull(driver, device, stream, output, 512);
    for (int i = 0; i < 512; i++) assert(output[i] == 0);
    push(driver, device, source, 480);
    assert(!(*driver)->StopIO(driver, device, 1));
    assert(!(*driver)->StartIO(driver, device, 2));
    pull(driver, device, stream, output, 512);
    for (int i = 0; i < 512; i++) assert(output[i] == 0);
    assert(!(*driver)->StopIO(driver, device, 2));
    (*driver)->Release(driver);
    CFRelease(ids);
    CFRelease(plugin);
    CFRelease(url);
    puts("Towa microphone bundle: 19200 frames consumed, idle/stop/restart silent");
}
