#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CFPlugInCOM.h>
#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <string.h>

typedef AudioServerPlugInDriverRef Driver;
typedef AudioObjectID ID;
typedef AudioObjectPropertyAddress Address;
enum { plugin = kAudioObjectPlugInObject, device = 2, stream = 3, transport = 'twm1',
       rate = 48000, capacity = 4800, period = 16384 };
static AudioServerPlugInDriverInterface interface;
static AudioServerPlugInDriverInterface *instance = &interface;
static atomic_uint references = 1;
static atomic_uint clients;
static atomic_bool active = true;
static atomic_uint_fast64_t anchor, generation, written, consumed, flushed, delivered;
static double ticksPerFrame;
static float ring[capacity];
static pthread_mutex_t writer = PTHREAD_MUTEX_INITIALIZER;
static AudioStreamBasicDescription format = {
    .mSampleRate = rate, .mFormatID = kAudioFormatLinearPCM,
    .mFormatFlags = kAudioFormatFlagsNativeFloatPacked, .mBytesPerPacket = 4,
    .mFramesPerPacket = 1, .mBytesPerFrame = 4, .mChannelsPerFrame = 1, .mBitsPerChannel = 32
};

static ULONG retain(void *p) { return atomic_fetch_add(&references, 1) + 1; }
static ULONG release(void *p) {
    unsigned value = atomic_load(&references);
    while (value && !atomic_compare_exchange_weak(&references, &value, value - 1)) {}
    return value ? value - 1 : 0;
}

__attribute__((visibility("default"))) void *TowaMicrophoneFactory(CFAllocatorRef allocator, CFUUIDRef type) {
    if (!type || !CFEqual(type, kAudioServerPlugInTypeUUID)) return NULL;
    retain(&instance);
    return &instance;
}

static HRESULT query(void *p, REFIID bytes, LPVOID *out) {
    if (!out) return E_POINTER;
    CFUUIDRef uuid = CFUUIDCreateFromUUIDBytes(NULL, bytes);
    bool valid = CFEqual(uuid, IUnknownUUID) || CFEqual(uuid, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(uuid);
    *out = valid ? &instance : NULL;
    if (!valid) return E_NOINTERFACE;
    retain(p);
    return S_OK;
}

static OSStatus initialize(Driver d, AudioServerPlugInHostRef host) {
    mach_timebase_info_data_t time;
    mach_timebase_info(&time);
    ticksPerFrame = (1e9 / (double)rate) * time.denom / time.numer;
    anchor = mach_absolute_time();
    return noErr;
}
static OSStatus create(Driver d, CFDictionaryRef props, const AudioServerPlugInClientInfo *client, ID *id) {
    return kAudioHardwareUnsupportedOperationError;
}
static OSStatus destroy(Driver d, ID id) { return kAudioHardwareUnsupportedOperationError; }
static OSStatus client(Driver d, ID id, const AudioServerPlugInClientInfo *info) {
    return id == device ? noErr : kAudioHardwareBadDeviceError;
}
static OSStatus configure(Driver d, ID id, UInt64 action, void *info) {
    return kAudioHardwareUnsupportedOperationError;
}

// Keep discovery, sizing and reads on the same property table. A NULL destination queries size.
static OSStatus property(ID id, const Address *a, UInt32 qSize, const void *q,
                         UInt32 size, UInt32 *length, void *out) {
    if (!a || !length || id < plugin || id > stream) return kAudioHardwareBadObjectError;
    if (a->mElement != kAudioObjectPropertyElementMain) return kAudioHardwareUnknownPropertyError;
    bool input = a->mScope == kAudioObjectPropertyScopeInput;
    bool output = a->mScope == kAudioObjectPropertyScopeOutput;
    UInt32 sel = a->mSelector;
    *length = 0;
    #define VALUE(T, value) do { *length = sizeof(T); if (!out) return noErr; \
        if (size < sizeof(T)) return kAudioHardwareBadPropertySizeError; \
        T v = (value); memcpy(out, &v, sizeof(T)); return noErr; } while (0)
    #define WORD(value) VALUE(UInt32, value)
    #define TEXT(value) VALUE(CFStringRef, CFRetain(CFSTR(value)))
    switch (sel) {
        case kAudioObjectPropertyBaseClass: WORD(kAudioObjectClassID);
        case kAudioObjectPropertyClass:
            WORD(id == plugin ? kAudioPlugInClassID : id == device ? kAudioDeviceClassID : kAudioStreamClassID);
        case kAudioObjectPropertyOwner: WORD(id == plugin ? kAudioObjectUnknown : id == device ? plugin : device);
        case kAudioObjectPropertyManufacturer: TEXT("Towa");
        case kAudioObjectPropertyName: TEXT("Towa Community Microphone");
        case kAudioObjectPropertyOwnedObjects:
            if (id == stream || output) return noErr;
            WORD(id == plugin ? device : stream);
    }
    if (id == plugin) switch (sel) {
        case kAudioPlugInPropertyDeviceList: WORD(device);
        case kAudioPlugInPropertyTranslateUIDToDevice:
            if (!out) { *length = sizeof(ID); return noErr; }
            if (!q || qSize != sizeof(CFStringRef) || !*(CFStringRef const *)q) return kAudioHardwareBadPropertySizeError;
            WORD(CFEqual(*(CFStringRef const *)q, CFSTR("org.towa.community.Microphone")) ? device : kAudioObjectUnknown);
        case kAudioPlugInPropertyResourceBundle: TEXT("");
        case kAudioPlugInPropertyBoxList:
        case kAudioPlugInPropertyClockDeviceList: return noErr;
    }
    if (id == device) switch (sel) {
        case kAudioDevicePropertyDeviceUID: TEXT("org.towa.community.Microphone");
        case kAudioDevicePropertyModelUID: TEXT("org.towa.community.Microphone.1");
        case kAudioDevicePropertyTransportType: WORD(kAudioDeviceTransportTypeVirtual);
        case kAudioDevicePropertyRelatedDevices: WORD(device);
        case kAudioDevicePropertyClockDomain:
        case kAudioDevicePropertyIsHidden:
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertySafetyOffset:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: WORD(0);
        case kAudioDevicePropertyDeviceCanBeDefaultDevice: WORD(input);
        case kAudioDevicePropertyDeviceIsAlive: WORD(1);
        case kAudioDevicePropertyDeviceIsRunning: WORD(clients > 0);
        case kAudioDevicePropertyStreams: if (output) return noErr; WORD(stream);
        case kAudioObjectPropertyControlList: return noErr;
        case kAudioDevicePropertyNominalSampleRate: VALUE(Float64, rate);
        case kAudioDevicePropertyAvailableNominalSampleRates: VALUE(AudioValueRange, ((AudioValueRange){rate, rate}));
        case kAudioDevicePropertyZeroTimeStampPeriod: WORD(period);
        case kAudioObjectPropertyCustomPropertyInfoList:
            VALUE(AudioServerPlugInCustomPropertyInfo, ((AudioServerPlugInCustomPropertyInfo){
                transport, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList, kAudioServerPlugInCustomPropertyDataTypeNone }));
        case transport: {
            // Read only counters. Audio is never returned over the control interface.
            UInt64 stats[] = { clients, written, delivered };
            VALUE(CFDataRef, CFDataCreate(NULL, (const UInt8 *)stats, sizeof(stats)));
        }
    }
    if (id == stream) switch (sel) {
        case kAudioStreamPropertyIsActive: WORD(active);
        case kAudioStreamPropertyDirection:
        case kAudioStreamPropertyStartingChannel: WORD(1);
        case kAudioStreamPropertyTerminalType: WORD(kAudioStreamTerminalTypeMicrophone);
        case kAudioStreamPropertyLatency: WORD(0);
        case kAudioStreamPropertyPhysicalFormat:
        case kAudioStreamPropertyVirtualFormat: VALUE(AudioStreamBasicDescription, format);
        case kAudioStreamPropertyAvailablePhysicalFormats:
        case kAudioStreamPropertyAvailableVirtualFormats:
            VALUE(AudioStreamRangedDescription, ((AudioStreamRangedDescription){format, {rate, rate}}));
    }
    return kAudioHardwareUnknownPropertyError;
}

static Boolean has(Driver d, ID id, pid_t pid, const Address *a) {
    UInt32 n;
    return property(id, a, 0, NULL, 0, &n, NULL) == noErr;
}
static OSStatus writable(Driver d, ID id, pid_t pid, const Address *a, Boolean *out) {
    if (!out || !has(d, id, pid, a)) return kAudioHardwareUnknownPropertyError;
    *out = (id == device && a->mSelector == transport) || (id == stream && a->mSelector == kAudioStreamPropertyIsActive);
    return noErr;
}
static OSStatus length(Driver d, ID id, pid_t pid, const Address *a, UInt32 qs, const void *q, UInt32 *n) {
    return property(id, a, qs, q, 0, n, NULL);
}
static OSStatus get(Driver d, ID id, pid_t pid, const Address *a, UInt32 qs, const void *q, UInt32 size, UInt32 *n, void *out) {
    return property(id, a, qs, q, size, n, out);
}

static OSStatus set(Driver d, ID id, pid_t pid, const Address *a, UInt32 qs, const void *q, UInt32 size, const void *data) {
    Boolean allowed;
    if (!data || writable(d, id, pid, a, &allowed) || !allowed) return kAudioHardwareIllegalOperationError;
    if (id == stream) {
        if (size != sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
        active = *(const UInt32 *)data != 0;
        if (!active) flushed = written;
        return noErr;
    }
    if (size != sizeof(CFDataRef)) return kAudioHardwareBadPropertySizeError;
    CFDataRef block = *(const CFDataRef *)data;
    if (!block || CFGetTypeID(block) != CFDataGetTypeID()) return kAudioHardwareIllegalOperationError;
    CFIndex bytes = CFDataGetLength(block);
    if (bytes != 0 && bytes != 480 * sizeof(float)) return kAudioHardwareBadPropertySizeError;
    pthread_mutex_lock(&writer);
    UInt64 start = written;
    if (!bytes) {
        flushed = start;
    } else if (clients && active && start - consumed + 480 <= capacity) {
        size_t index = start % capacity;
        // Both the capacity and producer position are multiples of one Opus block.
        memcpy(&ring[index], CFDataGetBytePtr(block), bytes);
        written = start + 480;
    }
    pthread_mutex_unlock(&writer);
    return noErr;
}

static OSStatus startIO(Driver d, ID id, UInt32 clientID) {
    if (id != device) return kAudioHardwareBadDeviceError;
    pthread_mutex_lock(&writer);
    if (clients == 0) {
        flushed = written;
        consumed = written;
        anchor = mach_absolute_time();
        generation++;
    }
    clients++;
    pthread_mutex_unlock(&writer);
    return noErr;
}

static OSStatus stopIO(Driver d, ID id, UInt32 clientID) {
    if (id != device) return kAudioHardwareBadDeviceError;
    pthread_mutex_lock(&writer);
    if (clients > 0) clients--;
    if (!clients) flushed = written;
    pthread_mutex_unlock(&writer);
    return noErr;
}

static OSStatus timestamp(Driver d, ID id, UInt32 clientID, Float64 *sample, UInt64 *host, UInt64 *seed) CA_REALTIME_API {
    if (id != device || !sample || !host || !seed) return kAudioHardwareIllegalOperationError;
    UInt64 base = anchor;
    UInt64 periods = (mach_absolute_time() - base) / (ticksPerFrame * (double)period);
    *sample = periods * period;
    *host = base + (UInt64)(*sample * ticksPerFrame);
    *seed = generation;
    return noErr;
}

static OSStatus will(Driver d, ID id, UInt32 clientID, UInt32 op, Boolean *yes, Boolean *inPlace) {
    if (yes) *yes = op == kAudioServerPlugInIOOperationReadInput;
    if (inPlace) *inPlace = true;
    return noErr;
}
static OSStatus boundary(Driver d, ID id, UInt32 clientID, UInt32 op, UInt32 n,
                         const AudioServerPlugInIOCycleInfo *cycle) CA_REALTIME_API { return noErr; }

// One HAL input stream reader. No allocation, locks, logging or IPC on its real-time thread.
static OSStatus readIO(Driver d, ID id, ID sid, UInt32 clientID, UInt32 op, UInt32 n,
                       const AudioServerPlugInIOCycleInfo *cycle, void *main, void *secondary) CA_REALTIME_API {
    if (!main || id != device || sid != stream || op != kAudioServerPlugInIOOperationReadInput)
        return kAudioHardwareIllegalOperationError;
    float *dst = main;
    UInt64 cursor = consumed, floor = flushed;
    if (cursor < floor) cursor = floor;
    UInt64 end = written;
    UInt64 count = active && clients && end > cursor ? end - cursor : 0;
    if (count > n) count = n;
    UInt64 offset = cursor % capacity;
    UInt64 first = count < capacity - offset ? count : capacity - offset;
    memcpy(dst, ring + offset, first * sizeof(float));
    memcpy(dst + first, ring, (count - first) * sizeof(float));
    memset(dst + count, 0, (n - count) * sizeof(float));
    consumed = cursor + count;
    delivered += count;
    return noErr;
}

static AudioServerPlugInDriverInterface interface = {
    .QueryInterface = query, .AddRef = retain, .Release = release, .Initialize = initialize,
    .CreateDevice = create, .DestroyDevice = destroy, .AddDeviceClient = client, .RemoveDeviceClient = client,
    .PerformDeviceConfigurationChange = configure, .AbortDeviceConfigurationChange = configure,
    .HasProperty = has, .IsPropertySettable = writable, .GetPropertyDataSize = length,
    .GetPropertyData = get, .SetPropertyData = set, .StartIO = startIO, .StopIO = stopIO,
    .GetZeroTimeStamp = timestamp, .WillDoIOOperation = will, .BeginIOOperation = boundary,
    .DoIOOperation = readIO, .EndIOOperation = boundary
};
