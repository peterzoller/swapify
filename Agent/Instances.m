#import "Agent.h"
#include <malloc/malloc.h>
#include <mach/mach.h>
#include <objc/runtime.h>

// `swapify eval`'s `instances(of:)`: the live objects of a class, found as lldb's heap
// tools and FLEX find them. Each malloc zone lists its blocks in use, and a block whose
// first word is the class, raw for a Swift object or under the isa mask for an
// Objective-C one, is an object of that class. A view's model that only SwiftUI state
// holds has no other way in.

extern const uintptr_t objc_debug_isa_class_mask;

typedef struct {
    uintptr_t class;
    size_t size;  // the class's instance size: a smaller block is not an object of it
    const void **found;
    int count, capacity;
} Search;

// The zones are in this process: an address is its own copy.
static kern_return_t readLocal(task_t task, vm_address_t address, vm_size_t size, void **local) {
    *local = (void *)address;
    return KERN_SUCCESS;
}

// Runs while the zone is locked: it must not allocate.
static void record(task_t task, void *context, unsigned type, vm_range_t *ranges, unsigned count) {
    Search *search = context;
    for (unsigned i = 0; i < count && search->count < search->capacity; i++) {
        if (ranges[i].size < search->size) continue;
        uintptr_t isa = *(const uintptr_t *)ranges[i].address;
        if (isa == search->class || (isa & objc_debug_isa_class_mask) == search->class)
            search->found[search->count++] = (const void *)ranges[i].address;
    }
}

// Writes up to `capacity` objects of `cls` to `found` and returns how many. Main thread
// only, as eval code runs.
__attribute__((visibility("default"))) int swapify_instances(Class cls, const void **found, int capacity) {
    Search search = {(uintptr_t)cls, class_getInstanceSize(cls), found, 0, capacity};
    vm_address_t *zones;
    unsigned zoneCount;
    if (malloc_get_all_zones(mach_task_self(), readLocal, &zones, &zoneCount) != KERN_SUCCESS) return 0;
    for (unsigned i = 0; i < zoneCount; i++) {
        malloc_zone_t *zone = (malloc_zone_t *)zones[i];
        malloc_introspection_t *introspect = zone->introspect;
        if (!introspect || !introspect->enumerator || !introspect->force_lock || !introspect->force_unlock) continue;
        introspect->force_lock(zone);
        introspect->enumerator(mach_task_self(), &search, MALLOC_PTR_IN_USE_RANGE_TYPE, (vm_address_t)zone, readLocal, record);
        introspect->force_unlock(zone);
    }
    return search.count;
}
