// Audialis.driver: a virtual output device, loaded by coreaudiod from /Library/Audio/Plug-Ins/HAL.
//
// It scales each app's audio by that app's volume (ProcessOutput runs once per client, before
// mixing) and hands the finished mix to the Audialis app through shared memory (WriteMix). There is
// no input stream and nothing is captured, so macOS shows no recording indicator.
//
// The device exists only while the app is running. The app holds a lock on the shared file; when the
// lock is released, the device is removed and macOS falls back to a real output by itself.

#include "AudialisDriver.h"
#include "AudialisShared.h"

#include <CoreAudio/AudioServerPlugIn.h>
#include <errno.h>
#include <dispatch/dispatch.h>
#include <fcntl.h>
#include <mach/mach_time.h>
#include <math.h>
#include <os/log.h>
#include <pthread.h>
#include <string.h>
#include <sys/file.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

enum {
    kPlugIn = kAudioObjectPlugInObject,
    kDevice = 2,
    kStream = 3,
    kVolume = 4,
    kMute = 5,
};
enum { kChannels = 2, kBytesPerFrame = kChannels * sizeof(float) };

static const float kSilence = 0.00001f;             // -100 dB
static const float kMinimumDecibels = -96;
static const uint64_t kRendererTimeout = 400 * NSEC_PER_MSEC;

#define LOG(...) os_log(OS_LOG_DEFAULT, "Audialis: " __VA_ARGS__)

// MARK: State

/// Clients by slot; slot numbers are shared with the app. Kept here too because the audio thread
/// must not trust IDs from memory the app can write.
typedef struct {
    _Atomic uint32_t clientID;
    _Atomic bool used;
    bool running;                                   // guarded by gIOLock
    int32_t pid;
    char bundleID[AUD_ID_LENGTH];
    float gain;                                     // audio thread only: where the last ramp ended
} Client;

static AudioServerPlugInHostRef gHost;
static dispatch_queue_t gNotifyQueue;               // the host may not be called back from inside its own calls

static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;       // everything below, except as noted
static bool gPublished;
static uint32_t gAttachment;                        // changes with each shared file
static double gSampleRate = 48000;
static uint32_t gLatency;
static double gPendingSampleRate = 48000;
static uint32_t gPendingLatency;
static CFStringRef gName = CFSTR("Audialis");       // what macOS shows; owned
static CFStringRef gPendingName = CFSTR("Audialis");
static float gVolume = 1;
static bool gMuted;
static uint32_t gNextSlot;
static Client gClients[AUD_MAX_CLIENTS];

static _Atomic(AudShared *) gShared;                // read by the audio thread

static pthread_mutex_t gIOLock = PTHREAD_MUTEX_INITIALIZER;     // held across the start handshake
static pthread_mutex_t gClockLock = PTHREAD_MUTEX_INITIALIZER;
static AudClock gClock;                             // guarded by gClockLock

static void notify(AudioObjectID object, AudioObjectPropertySelector selector) {
    dispatch_async(gNotifyQueue, ^{
        AudioObjectPropertyAddress address = {selector, kAudioObjectPropertyScopeGlobal,
                                              kAudioObjectPropertyElementMain};
        gHost->PropertiesChanged(gHost, object, 1, &address);
    });
}

static void notify_device_list(void) {
    notify(kPlugIn, kAudioPlugInPropertyDeviceList);
    notify(kPlugIn, kAudioObjectPropertyOwnedObjects);
}

// MARK: Attaching to the app

/// The audio thread holds the pointer for microseconds; the memory outlives it by seconds.
static void release_shared_later(AudShared *shared) {
    if (!shared) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), gNotifyQueue, ^{
        munmap(shared, sizeof(AudShared));
    });
}

typedef struct { int fd; uint32_t attachment; } Watch;

/// Sleeps until the app lets go of its lock, which the kernel does for it if it crashes.
static void *watch_app(void *argument) {
    Watch watch = *(Watch *)argument;
    free(argument);
    pthread_setname_np("audialis.watch");
    while (flock(watch.fd, LOCK_EX) != 0 && errno == EINTR) { }
    close(watch.fd);

    pthread_mutex_lock(&gLock);
    if (watch.attachment == gAttachment) {
        LOG("app is gone, removing the device");
        gPublished = false;
        release_shared_later(atomic_exchange(&gShared, NULL));
        notify_device_list();
    }
    pthread_mutex_unlock(&gLock);
    return NULL;
}

static void announce_client(AudShared *shared, uint32_t slot) {
    Client *client = &gClients[slot];
    AudClientSlot *out = &shared->clients[slot];
    float gain = 1;
    uint32_t hints = atomic_load(&shared->hintCount);
    for (uint32_t i = 0; i < hints && i < AUD_MAX_HINTS && client->bundleID[0]; i++) {
        if (strncmp(shared->hints[i].bundleID, client->bundleID, AUD_ID_LENGTH) == 0) {
            gain = shared->hints[i].gain;
            break;
        }
    }
    client->gain = gain;
    atomic_store(&out->gain, gain);
    atomic_store(&out->pid, client->pid);
    atomic_store(&out->heard, 0);
    memcpy(out->bundleID, client->bundleID, AUD_ID_LENGTH);
    uint32_t generation = atomic_load(&out->generation) + 1;
    atomic_store(&out->generation, generation ? generation : 1);
}

static OSStatus attach(const char *path) {
    // Any process can send a path, so take nothing but a file the app could have made.
    int fd = open(path, O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
    struct stat info;
    if (fd < 0 || fstat(fd, &info) != 0 || !S_ISREG(info.st_mode) || info.st_size != sizeof(AudShared)) {
        LOG("cannot use shared file: %{errno}d", errno);
        if (fd >= 0) close(fd);
        return kAudioHardwareIllegalOperationError;
    }
    AudShared *shared = mmap(NULL, sizeof(AudShared), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (shared == MAP_FAILED) {
        close(fd);
        return kAudioHardwareIllegalOperationError;
    }
    if (shared->magic != AUD_MAGIC || shared->protocol != AUD_PROTOCOL) {
        munmap(shared, sizeof(AudShared));
        close(fd);
        return kAudioHardwareUnsupportedOperationError;
    }

    pthread_mutex_lock(&gIOLock);
    pthread_mutex_lock(&gLock);
    bool appeared = !gPublished;
    if (appeared) {
        // Clients of a removed device are not always taken back by the host.
        for (uint32_t i = 0; i < AUD_MAX_CLIENTS; i++) {
            atomic_store(&gClients[i].used, false);
            gClients[i].running = false;
        }
    }
    bool running = false;
    for (uint32_t i = 0; i < AUD_MAX_CLIENTS; i++) {
        if (!atomic_load(&gClients[i].used)) continue;
        announce_client(shared, i);
        running |= gClients[i].running;
    }
    if (running) {
        atomic_store(&shared->outputWanted, 1);
        atomic_store(&shared->ioRunning, 1);
        atomic_store(&shared->session, 1);
        pthread_mutex_lock(&gClockLock);
        aud_clock_publish(&gClock, shared);
        pthread_mutex_unlock(&gClockLock);
    }
    release_shared_later(atomic_exchange(&gShared, shared));
    gAttachment++;
    gPublished = true;

    Watch *watch = malloc(sizeof(Watch));
    *watch = (Watch){fd, gAttachment};
    pthread_t thread;
    if (pthread_create(&thread, NULL, watch_app, watch) == 0) pthread_detach(thread);
    pthread_mutex_unlock(&gLock);
    pthread_mutex_unlock(&gIOLock);

    aud_event_post(shared);
    if (appeared) notify_device_list();
    return noErr;
}

/// Takes over the settings that wait for a moment without IO. Call with gLock held.
static void apply_pending(void) {
    gSampleRate = gPendingSampleRate;
    gLatency = gPendingLatency;
    CFRetain(gPendingName);
    CFRelease(gName);
    gName = gPendingName;
}

/// {"path": file, "rate": Hz, "latency": frames, "name": shown by macOS}, all optional.
static OSStatus control(CFPropertyListRef plist) {
    if (!plist || CFGetTypeID(plist) != CFDictionaryGetTypeID()) return kAudioHardwareIllegalOperationError;
    double rate = 0;
    int32_t latency = -1;
    CFTypeRef value = CFDictionaryGetValue(plist, CFSTR("rate"));
    if (value && CFGetTypeID(value) == CFNumberGetTypeID()) CFNumberGetValue(value, kCFNumberDoubleType, &rate);
    value = CFDictionaryGetValue(plist, CFSTR("latency"));
    if (value && CFGetTypeID(value) == CFNumberGetTypeID()) CFNumberGetValue(value, kCFNumberSInt32Type, &latency);
    CFStringRef name = CFDictionaryGetValue(plist, CFSTR("name"));
    if (name && (CFGetTypeID(name) != CFStringGetTypeID() || CFStringGetLength(name) == 0
                 || CFStringGetLength(name) > 256)) return kAudioHardwareIllegalOperationError;
    if (rate != 0 && !(rate >= 8000 && rate <= 768000)) return kAudioHardwareIllegalOperationError;

    pthread_mutex_lock(&gLock);
    if (rate != 0) gPendingSampleRate = rate;
    if (latency >= 0) gPendingLatency = (uint32_t)latency;
    if (name) {
        CFRelease(gPendingName);
        gPendingName = CFStringCreateCopy(NULL, name);
    }
    bool changed = gPendingSampleRate != gSampleRate || gPendingLatency != gLatency || !CFEqual(gPendingName, gName);
    bool published = gPublished;
    if (changed && !published) apply_pending();
    pthread_mutex_unlock(&gLock);
    if (changed && published) {
        dispatch_async(gNotifyQueue, ^{ gHost->RequestDeviceConfigurationChange(gHost, kDevice, 0, NULL); });
    }

    value = CFDictionaryGetValue(plist, CFSTR("path"));
    char path[PATH_MAX];
    if (value && CFGetTypeID(value) == CFStringGetTypeID()
        && CFStringGetFileSystemRepresentation(value, path, sizeof(path))) {
        return attach(path);
    }
    return noErr;
}

// MARK: Lifetime

static HRESULT query_interface(void *driver, REFIID uuid, LPVOID *outInterface);
static ULONG add_ref(void *driver) { return 1; }
static ULONG release(void *driver) { return 1; }

static OSStatus initialize(AudioServerPlugInDriverRef driver, AudioServerPlugInHostRef host) {
    gHost = host;
    return noErr;
}

static OSStatus create_device(AudioServerPlugInDriverRef driver, CFDictionaryRef description,
                              const AudioServerPlugInClientInfo *client, AudioObjectID *outDevice) {
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus destroy_device(AudioServerPlugInDriverRef driver, AudioObjectID device) {
    return kAudioHardwareUnsupportedOperationError;
}

static int find_client(uint32_t clientID) {
    for (uint32_t i = 0; i < AUD_MAX_CLIENTS; i++) {
        if (atomic_load_explicit(&gClients[i].used, memory_order_acquire)
            && atomic_load_explicit(&gClients[i].clientID, memory_order_relaxed) == clientID) return (int)i;
    }
    return -1;
}

static OSStatus add_client(AudioServerPlugInDriverRef driver, AudioObjectID device,
                           const AudioServerPlugInClientInfo *info) {
    if (device != kDevice) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gLock);
    AudShared *shared = atomic_load(&gShared);
    if (find_client(info->mClientID) < 0) {
        // Round robin, so a finished client's slot stays readable for the app as long as possible.
        for (uint32_t tried = 0; tried < AUD_MAX_CLIENTS; tried++) {
            uint32_t slot = gNextSlot++ % AUD_MAX_CLIENTS;
            Client *client = &gClients[slot];
            if (atomic_load(&client->used)) continue;
            memset(client->bundleID, 0, sizeof(client->bundleID));
            if (info->mBundleID) {
                CFStringGetCString(info->mBundleID, client->bundleID, sizeof(client->bundleID), kCFStringEncodingUTF8);
            }
            client->pid = info->mProcessID;
            client->running = false;
            client->gain = 1;
            atomic_store(&client->clientID, info->mClientID);
            if (shared) announce_client(shared, slot);
            atomic_store_explicit(&client->used, true, memory_order_release);
            break;
        }
    }
    pthread_mutex_unlock(&gLock);
    if (shared) aud_event_post(shared);
    return noErr;
}

static OSStatus perform_change(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt64 action, void *info) {
    if (device != kDevice) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gLock);
    bool renamed = !CFEqual(gPendingName, gName);
    apply_pending();
    pthread_mutex_unlock(&gLock);
    if (renamed) notify(kDevice, kAudioObjectPropertyName);
    return noErr;
}

static OSStatus abort_change(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt64 action, void *info) {
    return noErr;
}

// MARK: Properties

// Loudness follows the cube of the slider, close to how macOS volume sliders feel.
static float decibels_from_scalar(float scalar) {
    return scalar <= 0 ? kMinimumDecibels : fmaxf(kMinimumDecibels, 60 * log10f(fminf(scalar, 1)));
}

static float scalar_from_decibels(float decibels) {
    return decibels <= kMinimumDecibels ? 0 : fminf(1, powf(10, decibels / 60));
}

static AudioStreamBasicDescription stream_format(double rate) {
    return (AudioStreamBasicDescription){
        .mSampleRate = rate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = kBytesPerFrame,
        .mFramesPerPacket = 1,
        .mBytesPerFrame = kBytesPerFrame,
        .mChannelsPerFrame = kChannels,
        .mBitsPerChannel = 32,
    };
}

typedef struct {
    void *data;             // NULL when only the size is asked for
    uint32_t capacity;
    uint32_t size;
} Out;

static OSStatus put(Out *out, const void *value, uint32_t size) {
    out->size = size;
    if (!out->data) return noErr;
    if (out->capacity < size) return kAudioHardwareBadPropertySizeError;
    memcpy(out->data, value, size);
    return noErr;
}

/// Lists may be cut short to what fits.
static OSStatus put_list(Out *out, const void *items, uint32_t itemSize, uint32_t count) {
    out->size = itemSize * count;
    if (!out->data) return noErr;
    if (out->capacity < out->size) out->size = out->capacity / itemSize * itemSize;
    memcpy(out->data, items, out->size);
    return noErr;
}

static OSStatus put_u32(Out *out, uint32_t value) { return put(out, &value, sizeof(value)); }
static OSStatus put_f32(Out *out, float value) { return put(out, &value, sizeof(value)); }

static OSStatus put_string(Out *out, CFStringRef value) {
    // The host releases what it is given; constant strings don't mind.
    return put(out, &value, sizeof(value));
}

static OSStatus put_name(Out *out) {
    pthread_mutex_lock(&gLock);
    OSStatus status = put_string(out, gName);
    if (out->data && status == noErr) CFRetain(gName);
    pthread_mutex_unlock(&gLock);
    return status;
}

static OSStatus plugin_property(const AudioObjectPropertyAddress *address, uint32_t qualifierSize,
                                const void *qualifier, Out *out) {
    AudioObjectID device = kDevice;
    switch (address->mSelector) {
        case kAudioObjectPropertyBaseClass: return put_u32(out, kAudioObjectClassID);
        case kAudioObjectPropertyClass: return put_u32(out, kAudioPlugInClassID);
        case kAudioObjectPropertyOwner: return put_u32(out, kAudioObjectUnknown);
        case kAudioObjectPropertyManufacturer: return put_string(out, CFSTR("Audialis"));
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList: {
            pthread_mutex_lock(&gLock);
            uint32_t count = gPublished ? 1 : 0;
            pthread_mutex_unlock(&gLock);
            return put_list(out, &device, sizeof(device), count);
        }
        case kAudioPlugInPropertyTranslateUIDToDevice: {
            if (!out->data) return put_u32(out, 0);
            if (qualifierSize != sizeof(CFStringRef) || !qualifier) return kAudioHardwareBadPropertySizeError;
            CFStringRef uid = *(const CFStringRef *)qualifier;
            pthread_mutex_lock(&gLock);
            bool ours = gPublished && uid && CFEqual(uid, CFSTR(AUD_DEVICE_UID));
            pthread_mutex_unlock(&gLock);
            return put_u32(out, ours ? kDevice : kAudioObjectUnknown);
        }
        case kAudioPlugInPropertyResourceBundle: return put_string(out, CFSTR(""));
        case kAudioObjectPropertyCustomPropertyInfoList: {
            AudioServerPlugInCustomPropertyInfo info = {
                AUD_CONTROL_PROPERTY,
                kAudioServerPlugInCustomPropertyDataTypeCFPropertyList,
                kAudioServerPlugInCustomPropertyDataTypeNone,
            };
            return put_list(out, &info, sizeof(info), 1);
        }
        case AUD_CONTROL_PROPERTY: {
            CFNumberRef number = NULL;
            if (out->data) {
                int32_t protocol = AUD_PROTOCOL;
                number = CFNumberCreate(NULL, kCFNumberSInt32Type, &protocol);
            }
            OSStatus status = put(out, &number, sizeof(number));
            if (status != noErr && number) CFRelease(number);
            return status;
        }
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus device_property(const AudioObjectPropertyAddress *address, Out *out) {
    bool output = address->mScope != kAudioObjectPropertyScopeInput;
    AudioObjectID objects[] = {kStream, kVolume, kMute};
    switch (address->mSelector) {
        case kAudioObjectPropertyBaseClass: return put_u32(out, kAudioObjectClassID);
        case kAudioObjectPropertyClass: return put_u32(out, kAudioDeviceClassID);
        case kAudioObjectPropertyOwner: return put_u32(out, kPlugIn);
        case kAudioObjectPropertyName: return put_name(out);
        case kAudioObjectPropertyManufacturer: return put_string(out, CFSTR("Audialis"));
        case kAudioDevicePropertyDeviceUID: return put_string(out, CFSTR(AUD_DEVICE_UID));
        case kAudioDevicePropertyModelUID: return put_string(out, CFSTR("AudialisModel"));
        case kAudioObjectPropertyOwnedObjects: return put_list(out, objects, sizeof(AudioObjectID), output ? 3 : 0);
        case kAudioDevicePropertyStreams: return put_list(out, objects, sizeof(AudioObjectID), output ? 1 : 0);
        case kAudioObjectPropertyControlList: return put_list(out, objects + 1, sizeof(AudioObjectID), 2);
        case kAudioDevicePropertyTransportType: return put_u32(out, kAudioDeviceTransportTypeVirtual);
        case kAudioDevicePropertyRelatedDevices: {
            AudioObjectID device = kDevice;
            return put_list(out, &device, sizeof(device), 1);
        }
        case kAudioDevicePropertyClockDomain: return put_u32(out, 0);
        case kAudioDevicePropertyDeviceIsAlive: return put_u32(out, 1);
        case kAudioDevicePropertyDeviceIsRunning: {
            AudShared *shared = atomic_load(&gShared);
            return put_u32(out, shared && atomic_load(&shared->ioRunning));
        }
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: return put_u32(out, output);
        case kAudioDevicePropertyLatency: return put_u32(out, output ? gLatency : 0);
        case kAudioDevicePropertySafetyOffset: return put_u32(out, 0);
        case kAudioDevicePropertyIsHidden: return put_u32(out, 0);
        case kAudioDevicePropertyZeroTimeStampPeriod: return put_u32(out, AUD_CLOCK_PERIOD);
        // The time stamps are computed, not measured; filtering would only add lag.
        case kAudioDevicePropertyClockAlgorithm: return put_u32(out, kAudioDeviceClockAlgorithmRaw);
        case kAudioDevicePropertyClockIsStable: return put_u32(out, 1);
        case kAudioDevicePropertyNominalSampleRate: return put(out, &gSampleRate, sizeof(gSampleRate));
        case kAudioDevicePropertyAvailableNominalSampleRates: {
            // Only the rate of the real device; the app changes it when that one changes.
            AudioValueRange range = {gSampleRate, gSampleRate};
            return put_list(out, &range, sizeof(range), 1);
        }
        case kAudioDevicePropertyPreferredChannelsForStereo: {
            uint32_t channels[] = {1, 2};
            return put(out, channels, sizeof(channels));
        }
        case kAudioDevicePropertyPreferredChannelLayout: {
            struct { AudioChannelLayout layout; AudioChannelDescription more; } value = {0};
            value.layout.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
            value.layout.mNumberChannelDescriptions = kChannels;
            value.layout.mChannelDescriptions[0].mChannelLabel = kAudioChannelLabel_Left;
            value.more.mChannelLabel = kAudioChannelLabel_Right;
            return put(out, &value, offsetof(AudioChannelLayout, mChannelDescriptions)
                                    + kChannels * sizeof(AudioChannelDescription));
        }
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus stream_property(const AudioObjectPropertyAddress *address, Out *out) {
    switch (address->mSelector) {
        case kAudioObjectPropertyBaseClass: return put_u32(out, kAudioObjectClassID);
        case kAudioObjectPropertyClass: return put_u32(out, kAudioStreamClassID);
        case kAudioObjectPropertyOwner: return put_u32(out, kDevice);
        case kAudioObjectPropertyOwnedObjects: return put_list(out, NULL, sizeof(AudioObjectID), 0);
        case kAudioStreamPropertyIsActive: return put_u32(out, 1);
        case kAudioStreamPropertyDirection: return put_u32(out, 0);
        case kAudioStreamPropertyTerminalType: return put_u32(out, kAudioStreamTerminalTypeSpeaker);
        case kAudioStreamPropertyStartingChannel: return put_u32(out, 1);
        case kAudioStreamPropertyLatency: return put_u32(out, 0);
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat: {
            AudioStreamBasicDescription format = stream_format(gSampleRate);
            return put(out, &format, sizeof(format));
        }
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats: {
            AudioStreamRangedDescription format = {stream_format(gSampleRate), {gSampleRate, gSampleRate}};
            return put_list(out, &format, sizeof(format), 1);
        }
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus control_property(AudioObjectID object, const AudioObjectPropertyAddress *address, Out *out) {
    bool isVolume = object == kVolume;
    switch (address->mSelector) {
        case kAudioObjectPropertyBaseClass:
            return put_u32(out, isVolume ? kAudioLevelControlClassID : kAudioBooleanControlClassID);
        case kAudioObjectPropertyClass:
            return put_u32(out, isVolume ? kAudioVolumeControlClassID : kAudioMuteControlClassID);
        case kAudioObjectPropertyOwner: return put_u32(out, kDevice);
        case kAudioObjectPropertyOwnedObjects: return put_list(out, NULL, sizeof(AudioObjectID), 0);
        case kAudioControlPropertyScope: return put_u32(out, kAudioObjectPropertyScopeOutput);
        case kAudioControlPropertyElement: return put_u32(out, kAudioObjectPropertyElementMain);
    }
    if (!isVolume) {
        if (address->mSelector == kAudioBooleanControlPropertyValue) return put_u32(out, gMuted);
        return kAudioHardwareUnknownPropertyError;
    }
    switch (address->mSelector) {
        case kAudioLevelControlPropertyScalarValue: return put_f32(out, gVolume);
        case kAudioLevelControlPropertyDecibelValue: return put_f32(out, decibels_from_scalar(gVolume));
        case kAudioLevelControlPropertyDecibelRange: {
            AudioValueRange range = {kMinimumDecibels, 0};
            return put(out, &range, sizeof(range));
        }
        // These two read their input from the output buffer.
        case kAudioLevelControlPropertyConvertScalarToDecibels:
        case kAudioLevelControlPropertyConvertDecibelsToScalar: {
            float value = 0;
            if (out->data) {
                if (out->capacity < sizeof(value)) return kAudioHardwareBadPropertySizeError;
                memcpy(&value, out->data, sizeof(value));
                value = address->mSelector == kAudioLevelControlPropertyConvertScalarToDecibels
                    ? decibels_from_scalar(value) : scalar_from_decibels(value);
            }
            return put_f32(out, value);
        }
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus read_property(AudioObjectID object, const AudioObjectPropertyAddress *address,
                              uint32_t qualifierSize, const void *qualifier, Out *out) {
    if (!address) return kAudioHardwareIllegalOperationError;
    switch (object) {
        case kPlugIn: return plugin_property(address, qualifierSize, qualifier, out);
        case kDevice: return device_property(address, out);
        case kStream: return stream_property(address, out);
        case kVolume:
        case kMute: return control_property(object, address, out);
    }
    return kAudioHardwareBadObjectError;
}

static Boolean has_property(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t pid,
                            const AudioObjectPropertyAddress *address) {
    Out out = {0};
    return read_property(object, address, 0, NULL, &out) == noErr;
}

static OSStatus is_settable(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t pid,
                            const AudioObjectPropertyAddress *address, Boolean *outSettable) {
    if (!has_property(driver, object, pid, address)) return kAudioHardwareUnknownPropertyError;
    AudioObjectPropertySelector selector = address->mSelector;
    *outSettable = (object == kPlugIn && selector == AUD_CONTROL_PROPERTY)
        || (object == kVolume && (selector == kAudioLevelControlPropertyScalarValue
                                  || selector == kAudioLevelControlPropertyDecibelValue))
        || (object == kMute && selector == kAudioBooleanControlPropertyValue);
    return noErr;
}

static OSStatus get_size(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t pid,
                         const AudioObjectPropertyAddress *address, UInt32 qualifierSize, const void *qualifier,
                         UInt32 *outSize) {
    Out out = {0};
    OSStatus status = read_property(object, address, qualifierSize, qualifier, &out);
    *outSize = out.size;
    return status;
}

static OSStatus get_data(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t pid,
                         const AudioObjectPropertyAddress *address, UInt32 qualifierSize, const void *qualifier,
                         UInt32 capacity, UInt32 *outSize, void *outData) {
    Out out = {outData, capacity, 0};
    OSStatus status = read_property(object, address, qualifierSize, qualifier, &out);
    *outSize = status == noErr ? out.size : 0;
    return status;
}

static OSStatus set_data(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t pid,
                         const AudioObjectPropertyAddress *address, UInt32 qualifierSize, const void *qualifier,
                         UInt32 size, const void *data) {
    Boolean settable = false;
    OSStatus status = is_settable(driver, object, pid, address, &settable);
    if (status != noErr) return status;
    if (!settable) return kAudioHardwareUnsupportedOperationError;

    if (object == kPlugIn) {
        if (size != sizeof(CFPropertyListRef)) return kAudioHardwareBadPropertySizeError;
        return control(*(const CFPropertyListRef *)data);
    }
    if (size != sizeof(uint32_t)) return kAudioHardwareBadPropertySizeError;
    if (object == kMute) {
        bool muted = *(const uint32_t *)data != 0;
        if (muted != gMuted) {
            gMuted = muted;
            notify(kMute, kAudioBooleanControlPropertyValue);
        }
        return noErr;
    }
    float value = *(const float *)data;
    if (address->mSelector == kAudioLevelControlPropertyDecibelValue) value = scalar_from_decibels(value);
    value = value > 0 ? fminf(value, 1) : 0;
    if (value != gVolume) {
        gVolume = value;
        notify(kVolume, kAudioLevelControlPropertyScalarValue);
        notify(kVolume, kAudioLevelControlPropertyDecibelValue);
    }
    return noErr;
}

// MARK: IO

static bool any_client_running(void) {
    for (uint32_t i = 0; i < AUD_MAX_CLIENTS; i++) if (gClients[i].running) return true;
    return false;
}

static OSStatus start_io(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32 clientID) {
    if (device != kDevice) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gIOLock);
    bool wasRunning = any_client_running();
    int slot = find_client(clientID);
    if (slot >= 0) gClients[slot].running = true;

    AudShared *shared = atomic_load(&gShared);
    if (!wasRunning) {
        if (shared) {
            // Give the real device time to start, or the first moments of sound would be lost.
            atomic_store(&shared->outputWanted, 1);
            aud_event_post(shared);
            if (!atomic_load(&shared->rendererRunning)) {
                aud_futex_wait(&shared->rendererRunning, 0, kRendererTimeout);
            }
            memset(shared->ring, 0, sizeof(shared->ring));
        }
        pthread_mutex_lock(&gClockLock);
        aud_clock_start(&gClock, (double)mach_absolute_time(), aud_host_ticks_per_second() / gSampleRate);
        if (shared) aud_clock_publish(&gClock, shared);
        pthread_mutex_unlock(&gClockLock);
        if (shared) {
            uint32_t session = atomic_load(&shared->session) + 1;
            atomic_store(&shared->session, session ? session : 1);
            atomic_store(&shared->ioRunning, 1);
        }
    }
    pthread_mutex_unlock(&gIOLock);
    return noErr;
}

/// Call with gIOLock held.
static void stop_client(uint32_t clientID) {
    int slot = find_client(clientID);
    if (slot < 0 || !gClients[slot].running) return;
    gClients[slot].running = false;
    AudShared *shared = atomic_load(&gShared);
    if (shared && !any_client_running()) {
        atomic_store(&shared->ioRunning, 0);
        atomic_store(&shared->outputWanted, 0);
        aud_event_post(shared);
    }
}

static OSStatus stop_io(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32 clientID) {
    if (device != kDevice) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gIOLock);
    stop_client(clientID);
    pthread_mutex_unlock(&gIOLock);
    return noErr;
}

static OSStatus remove_client(AudioServerPlugInDriverRef driver, AudioObjectID device,
                              const AudioServerPlugInClientInfo *info) {
    if (device != kDevice) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gIOLock);
    stop_client(info->mClientID);   // a process that died never stopped
    pthread_mutex_lock(&gLock);
    int slot = find_client(info->mClientID);
    if (slot >= 0) atomic_store(&gClients[slot].used, false);
    pthread_mutex_unlock(&gLock);
    pthread_mutex_unlock(&gIOLock);
    return noErr;
}

static OSStatus zero_time_stamp(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32 clientID,
                                Float64 *outSample, UInt64 *outHost, UInt64 *outSeed) {
    if (device != kDevice) return kAudioHardwareBadObjectError;
    AudShared *shared = atomic_load(&gShared);
    pthread_mutex_lock(&gClockLock);
    double before = gClock.host;
    aud_clock_advance(&gClock, (double)mach_absolute_time(),
                      shared ? atomic_load(&shared->steeredTicksPerFrame) : gClock.nominalTicksPerFrame);
    if (shared && gClock.host != before) aud_clock_publish(&gClock, shared);
    *outSample = gClock.sample;
    *outHost = (UInt64)llround(gClock.host);
    pthread_mutex_unlock(&gClockLock);
    *outSeed = 1;
    return noErr;
}

static OSStatus will_do(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32 clientID, UInt32 operation,
                        Boolean *outWillDo, Boolean *outInPlace) {
    if (device != kDevice) return kAudioHardwareBadObjectError;
    *outWillDo = operation == kAudioServerPlugInIOOperationProcessOutput
        || operation == kAudioServerPlugInIOOperationWriteMix;
    *outInPlace = true;
    return noErr;
}

static OSStatus begin_operation(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32 clientID,
                                UInt32 operation, UInt32 frames, const AudioServerPlugInIOCycleInfo *cycle) {
    return noErr;
}

/// One client's audio, before it is mixed with the others.
static void process_client(AudShared *shared, uint32_t clientID, float *stereo, uint32_t frames) {
    int slot = find_client(clientID);
    if (slot < 0 || frames == 0) return;
    Client *client = &gClients[slot];
    AudClientSlot *state = &shared->clients[slot];

    float peak = 0;
    for (uint32_t i = 0; i < frames * kChannels; i++) peak = fmaxf(peak, fabsf(stereo[i]));
    if (peak > kSilence) atomic_fetch_add_explicit(&state->heard, 1, memory_order_relaxed);

    float target = atomic_load_explicit(&state->gain, memory_order_relaxed);
    if (!(target >= 0 && target <= 1)) target = 1;
    if (target == 1 && client->gain == 1) return;
    float gain = client->gain;
    float step = (target - gain) / (float)frames;
    for (uint32_t i = 0; i < frames; i++) {
        gain += step;
        stereo[i * 2] *= gain;
        stereo[i * 2 + 1] *= gain;
    }
    client->gain = target;
}

static OSStatus do_operation(AudioServerPlugInDriverRef driver, AudioObjectID device, AudioObjectID stream,
                             UInt32 clientID, UInt32 operation, UInt32 frames,
                             const AudioServerPlugInIOCycleInfo *cycle, void *main, void *secondary) {
    AudShared *shared = atomic_load(&gShared);
    if (!shared || !main) return noErr;
    if (operation == kAudioServerPlugInIOOperationProcessOutput) {
        process_client(shared, clientID, main, frames);
    } else if (operation == kAudioServerPlugInIOOperationWriteMix) {
        aud_ring_write(shared, cycle->mOutputTime.mSampleTime, main, frames);
    }
    return noErr;
}

static OSStatus end_operation(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32 clientID,
                              UInt32 operation, UInt32 frames, const AudioServerPlugInIOCycleInfo *cycle) {
    return noErr;
}

// MARK: Factory

static AudioServerPlugInDriverInterface gInterface = {
    NULL, query_interface, add_ref, release, initialize, create_device, destroy_device, add_client, remove_client,
    perform_change, abort_change, has_property, is_settable, get_size, get_data, set_data, start_io, stop_io,
    zero_time_stamp, will_do, begin_operation, do_operation, end_operation,
};
static AudioServerPlugInDriverInterface *gInterfacePointer = &gInterface;

static HRESULT query_interface(void *driver, REFIID uuid, LPVOID *outInterface) {
    CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(NULL, uuid);
    bool known = CFEqual(requested, IUnknownUUID) || CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(requested);
    *outInterface = known ? &gInterfacePointer : NULL;
    return known ? S_OK : E_NOINTERFACE;
}

__attribute__((visibility("default")))
void *Audialis_Create(CFAllocatorRef allocator, CFUUIDRef type) {
    if (!CFEqual(type, kAudioServerPlugInTypeUUID)) return NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gNotifyQueue = dispatch_queue_create("audialis.notify", NULL); });
    return &gInterfacePointer;
}
