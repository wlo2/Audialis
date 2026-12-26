#ifndef AUDIALIS_DRIVER_H
#define AUDIALIS_DRIVER_H

#include <CoreFoundation/CoreFoundation.h>

/// CFPlugIn factory named in Driver/Info.plist.
void *Audialis_Create(CFAllocatorRef allocator, CFUUIDRef requestedTypeUUID);

#endif
