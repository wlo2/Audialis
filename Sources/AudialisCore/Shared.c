#include "AudialisShared.h"

#include <fcntl.h>
#include <mach/mach_time.h>
#include <math.h>
#include <membership.h>
#include <os/os_sync_wait_on_address.h>
#include <pwd.h>
#include <stdlib.h>
#include <string.h>
#include <sys/acl.h>
#include <sys/file.h>
#include <sys/mman.h>
#include <unistd.h>

// The two sides may be built years apart; a size change must come with a new AUD_PROTOCOL.
_Static_assert(ATOMIC_INT_LOCK_FREE == 2 && ATOMIC_LLONG_LOCK_FREE == 2, "shared atomics must be lock-free");

// MARK: Lifetime

/// The file stays mode 0600 so other users can't read the audio; the driver's user is let in by name.
static bool allow_coreaudiod(int fd) {
    struct passwd *user = getpwnam("_coreaudiod");
    uuid_t uuid;
    if (!user || mbr_uid_to_uuid(user->pw_uid, uuid) != 0) return false;

    acl_t acl = acl_init(1);
    if (!acl) return false;
    acl_entry_t entry;
    acl_permset_t permissions;
    bool ok = acl_create_entry(&acl, &entry) == 0
        && acl_set_tag_type(entry, ACL_EXTENDED_ALLOW) == 0
        && acl_set_qualifier(entry, uuid) == 0
        && acl_get_permset(entry, &permissions) == 0
        && acl_add_perm(permissions, ACL_READ_DATA) == 0
        && acl_add_perm(permissions, ACL_WRITE_DATA) == 0
        && acl_set_permset(entry, permissions) == 0
        && acl_set_fd(fd, acl) == 0;
    acl_free(acl);
    return ok;
}

AudShared *aud_shared_create(char *outPath, size_t pathCapacity, int *outFD) {
    if (strlcpy(outPath, "/private/tmp/audialis-XXXXXX", pathCapacity) >= pathCapacity) return NULL;
    int fd = mkstemp(outPath);
    if (fd < 0) return NULL;

    AudShared *shared = MAP_FAILED;
    if (fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 && allow_coreaudiod(fd)
        && ftruncate(fd, sizeof(AudShared)) == 0 && flock(fd, LOCK_EX | LOCK_NB) == 0) {
        shared = mmap(NULL, sizeof(AudShared), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    }
    if (shared == MAP_FAILED) {
        close(fd);
        unlink(outPath);
        return NULL;
    }
    shared->protocol = AUD_PROTOCOL;
    shared->magic = AUD_MAGIC;
    *outFD = fd;
    return shared;
}

void aud_shared_destroy(AudShared *shared) {
    munmap(shared, sizeof(AudShared));
}

// MARK: Events

void aud_futex_wake(_Atomic uint32_t *address) {
    os_sync_wake_by_address_all((void *)address, sizeof(uint32_t), OS_SYNC_WAKE_BY_ADDRESS_SHARED);
}

void aud_futex_wait(_Atomic uint32_t *address, uint32_t whileValue, uint64_t timeoutNanoseconds) {
    if (timeoutNanoseconds == 0) {
        os_sync_wait_on_address((void *)address, whileValue, sizeof(uint32_t), OS_SYNC_WAIT_ON_ADDRESS_SHARED);
    } else {
        os_sync_wait_on_address_with_timeout((void *)address, whileValue, sizeof(uint32_t),
                                             OS_SYNC_WAIT_ON_ADDRESS_SHARED, OS_CLOCK_MACH_ABSOLUTE_TIME,
                                             timeoutNanoseconds);
    }
}

uint32_t aud_event_sequence(const AudShared *shared) {
    return atomic_load(&shared->eventSequence);
}

void aud_event_wait(AudShared *shared, uint32_t seen) {
    while (atomic_load(&shared->eventSequence) == seen) aud_futex_wait(&shared->eventSequence, seen, 0);
}

void aud_event_post(AudShared *shared) {
    atomic_fetch_add(&shared->eventSequence, 1);
    aud_futex_wake(&shared->eventSequence);
}

bool aud_output_wanted(const AudShared *shared) {
    return atomic_load(&shared->outputWanted) != 0;
}

// MARK: Clients

bool aud_client_get(const AudShared *shared, uint32_t slot, AudClientInfo *out) {
    if (slot >= AUD_MAX_CLIENTS) return false;
    const AudClientSlot *client = &shared->clients[slot];
    out->generation = atomic_load(&client->generation);
    if (out->generation == 0) return false;
    out->pid = atomic_load(&client->pid);
    out->heard = atomic_load(&client->heard);
    memcpy(out->bundleID, client->bundleID, AUD_ID_LENGTH);
    out->bundleID[AUD_ID_LENGTH - 1] = 0;
    return true;
}

void aud_client_set_gain(AudShared *shared, uint32_t slot, float gain) {
    if (slot < AUD_MAX_CLIENTS) atomic_store(&shared->clients[slot].gain, gain);
}

void aud_hints_begin(AudShared *shared) {
    atomic_store(&shared->hintCount, 0);
}

/// Updates the entry for `bundleID` or takes the first free one. The driver ignores hints until aud_hints_end.
void aud_hints_add(AudShared *shared, const char *bundleID, float gain) {
    for (uint32_t i = 0; i < AUD_MAX_HINTS; i++) {
        AudHint *hint = &shared->hints[i];
        if (hint->bundleID[0] != 0 && strncmp(hint->bundleID, bundleID, AUD_ID_LENGTH - 1) != 0) continue;
        strlcpy(hint->bundleID, bundleID, AUD_ID_LENGTH);
        hint->gain = gain;
        return;
    }
}

void aud_hints_end(AudShared *shared) {
    uint32_t count = 0;
    while (count < AUD_MAX_HINTS && shared->hints[count].bundleID[0] != 0) count++;
    atomic_store(&shared->hintCount, count);
}

// MARK: Clock

double aud_host_ticks_per_second(void) {
    static double ticks;
    if (ticks == 0) {
        mach_timebase_info_data_t base;
        mach_timebase_info(&base);
        ticks = 1e9 * base.denom / base.numer;
    }
    return ticks;
}

void aud_clock_start(AudClock *clock, double now, double nominalTicksPerFrame) {
    clock->sample = 0;
    clock->host = now;
    clock->ticksPerFrame = nominalTicksPerFrame;
    clock->nominalTicksPerFrame = nominalTicksPerFrame;
}

void aud_clock_advance(AudClock *clock, double now, double steered) {
    while (clock->host + AUD_CLOCK_PERIOD * clock->ticksPerFrame <= now) {
        clock->host += AUD_CLOCK_PERIOD * clock->ticksPerFrame;
        clock->sample += AUD_CLOCK_PERIOD;
        // Real devices are within a fraction of a percent of nominal; anything else is not a speed.
        bool plausible = fabs(steered / clock->nominalTicksPerFrame - 1) < 0.01;
        clock->ticksPerFrame = plausible ? steered : clock->nominalTicksPerFrame;
    }
}

void aud_clock_publish(const AudClock *clock, AudShared *shared) {
    atomic_fetch_add(&shared->clockSequence, 1);
    atomic_store(&shared->clockSample, clock->sample);
    atomic_store(&shared->clockHost, clock->host);
    atomic_store(&shared->clockTicksPerFrame, clock->ticksPerFrame);
    atomic_fetch_add(&shared->clockSequence, 1);
}

bool aud_clock_read(const AudShared *shared, AudClock *out) {
    for (int attempt = 0; attempt < 8; attempt++) {
        uint32_t before = atomic_load(&shared->clockSequence);
        out->sample = atomic_load(&shared->clockSample);
        out->host = atomic_load(&shared->clockHost);
        out->ticksPerFrame = atomic_load(&shared->clockTicksPerFrame);
        if ((before & 1) == 0 && before == atomic_load(&shared->clockSequence)) return out->ticksPerFrame > 0;
    }
    return false;
}

void aud_ring_write(AudShared *shared, double sampleTime, const float *stereo, uint32_t frames) {
    if (sampleTime < 0 || frames > AUD_RING_FRAMES) return;
    uint32_t start = (uint32_t)((uint64_t)llround(sampleTime) & (AUD_RING_FRAMES - 1));
    uint32_t first = AUD_RING_FRAMES - start < frames ? AUD_RING_FRAMES - start : frames;
    memcpy(shared->ring + start * 2, stereo, first * 2 * sizeof(float));
    memcpy(shared->ring, stereo + first * 2, (frames - first) * 2 * sizeof(float));
}
