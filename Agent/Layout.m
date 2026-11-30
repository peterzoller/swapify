#import "Agent.h"

// New code runs on objects with the old layout, so a patch must not change
// stored properties or a class vtable. Offsets follow swift/ABI/Metadata.h:
// TargetClassDescriptor, TargetStructDescriptor, TargetEnumDescriptor and
// reflection FieldDescriptor.
//
// The CLI checks each layout first, from the IR, before the patch is linked
// (LayoutGuard.swift): it also sees a reordered vtable and a method whose signature
// changed. This check runs on the loaded patch and is the second one, for what the CLI
// could not compare: a file with no copy from the build, or a type that moved in from a
// file that is not in the patch.

enum { KindModule = 0, KindExtension = 1, KindProtocol = 3, KindClass = 16, KindStruct = 17, KindEnum = 18 };

static const uint8_t *relative(const void *field) {
    int32_t offset;
    memcpy(&offset, field, sizeof offset);
    return offset ? (const uint8_t *)field + offset : NULL;
}

static const char *descriptorName(const uint8_t *descriptor) {
    const uint8_t *name = descriptor ? relative(descriptor + 8) : NULL;
    return name ? (const char *)name : "";
}

// A relative pointer whose low bit says that it points at a pointer to the target.
static const uint8_t *relativeIndirectable(const void *field) {
    int32_t offset;
    memcpy(&offset, field, sizeof offset);
    if (!offset) return NULL;
    const uint8_t *target = (const uint8_t *)field + (offset & ~1);
    return offset & 1 ? *(const uint8_t *const *)target : target;
}

static BOOL sameMangledName(const uint8_t *a, const uint8_t *b);

// Two context descriptors name the same thing: their names, and the names of the contexts
// around them up to the module. `FeatureA.State` and `FeatureB.State` differ, though both
// are named State. An anonymous context, around a private type, has no name.
static BOOL sameContext(const uint8_t *a, const uint8_t *b) {
    for (int depth = 0; depth < 32; depth++) {
        if (!a || !b) return a == b;
        uint32_t kind = *(const uint32_t *)a & 0x1F;
        if (kind != (*(const uint32_t *)b & 0x1F)) return NO;
        if (kind == KindExtension) {  // offset 8: the mangled name of the extended type
            const uint8_t *extendedA = relative(a + 8), *extendedB = relative(b + 8);
            if ((extendedA == NULL) != (extendedB == NULL) || (extendedA && !sameMangledName(extendedA, extendedB))) return NO;
        } else if (kind == KindModule || kind == KindProtocol || kind >= KindClass) {
            if (strcmp(descriptorName(a), descriptorName(b)) != 0) return NO;
        }
        a = relativeIndirectable(a + 4), b = relativeIndirectable(b + 4);  // the parent context
    }
    return NO;
}

// Compares two mangled type names. Symbolic references point into different
// images, so they compare by the referenced descriptor's name and context. Direct
// (0x01) and indirect (0x02) references to the same type are equal: the linker picks
// one or the other.
static BOOL sameMangledName(const uint8_t *a, const uint8_t *b) {
    while (*a && *b) {
        BOOL aContext = *a == 0x01 || *a == 0x02, bContext = *b == 0x01 || *b == 0x02;
        if (aContext && bContext) {
            const uint8_t *aTarget = relative(a + 1), *bTarget = relative(b + 1);
            if (*a == 0x02 && aTarget) aTarget = *(const uint8_t *const *)aTarget;
            if (*b == 0x02 && bTarget) bTarget = *(const uint8_t *const *)bTarget;
            if (!sameContext(aTarget, bTarget)) return NO;
            a += 5, b += 5;
            continue;
        }
        if (*a != *b) return NO;
        if (*a <= 0x17) a += 5, b += 5;       // other 4-byte relative references
        else if (*a <= 0x1F) a += 9, b += 9;  // pointer-sized absolute references
        else a++, b++;
    }
    return *a == *b;
}

const char *SWPLayoutDifference(const uint8_t *old, const uint8_t *new) {
    static char reason[160];
    uint32_t kind = *(const uint32_t *)old & 0x1F;
    if (kind != (*(const uint32_t *)new & 0x1F)) return "kind of type changed";
    if (kind == KindClass) {
        // Offset 32 is NumImmediateMembers (vtable entries). The other words are
        // metadata bounds, field count and the field offset vector offset.
        if (*(const uint32_t *)(old + 32) != *(const uint32_t *)(new + 32))
            return "methods added or removed";
        // With a resilient superclass (bit 29 of the flags: Class_HasResilientSuperclass, 13,
        // in the kind-specific upper half), such as a subclass of UIHostingController, offset 24
        // is not a size but a relative pointer to the metadata bounds. Its value differs from
        // image to image for one and the same class.
        size_t first = *(const uint32_t *)old & (1u << 29) ? 28 : 24;
        if (memcmp(old + first, new + first, 44 - first) != 0) return "stored properties changed";
        // Offset 20: the superclass's mangled name. Objects of the old superclass keep its layout.
        const uint8_t *oldSuper = relative(old + 20), *newSuper = relative(new + 20);
        if ((oldSuper == NULL) != (newSuper == NULL) || (oldSuper && !sameMangledName(oldSuper, newSuper)))
            return "superclass changed";
    } else if (kind == KindStruct || kind == KindEnum) {
        if (memcmp(old + 20, new + 20, 8) != 0)
            return kind == KindEnum ? "cases changed" : "stored properties changed";
    } else {
        return NULL;
    }

    const uint8_t *oldFields = relative(old + 16), *newFields = relative(new + 16);
    if (!oldFields || !newFields) return oldFields == newFields ? NULL : "stored properties changed";
    uint32_t count = *(const uint32_t *)(oldFields + 12);
    if (count != *(const uint32_t *)(newFields + 12)) return "stored properties changed";
    for (uint32_t i = 0; i < count; i++) {
        const uint8_t *a = oldFields + 16 + 12 * i, *b = newFields + 16 + 12 * i;
        const uint8_t *aName = relative(a + 8), *bName = relative(b + 8);
        const char *name = aName ? (const char *)aName : "?";
        if (strcmp(name, bName ? (const char *)bName : "") != 0) {
            snprintf(reason, sizeof reason, "property '%s' renamed or moved", name);
            return reason;
        }
        if (*(const uint32_t *)a != *(const uint32_t *)b) {
            snprintf(reason, sizeof reason, "property '%s' changed between let and var", name);
            return reason;
        }
        const uint8_t *aType = relative(a + 4), *bType = relative(b + 4);
        if ((aType == NULL) != (bType == NULL) || (aType && !sameMangledName(aType, bType))) {
            snprintf(reason, sizeof reason, "property '%s' changed type", name);
            return reason;
        }
    }
    return NULL;
}
