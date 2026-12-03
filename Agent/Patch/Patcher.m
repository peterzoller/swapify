#import "Agent.h"
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <mach-o/loader.h>
#include <objc/runtime.h>
#include <stdatomic.h>

// A patch is one or more edited Swift files, compiled unchanged with the app's
// own frontend command and linked into a dylib. Making it live takes two
// directions of redirection:
//
//   new -> old  The patch defines its own copy of every type, static and
//               conformance in the edited files. New code must keep using the
//               app's originals, so the patch's metadata accessors and
//               addressors jump to the app's, and the app's field offsets and
//               witness tables are copied into the patch.
//   old -> new  With -enable-implicit-dynamic every Swift function starts by
//               reading its dynamic replacement chain root ($s...TX). Copying
//               the patch's root into the app's root makes old callers run the
//               new body.
//
// See docs/architecture.md.

static SWPImage *appImages, *patches;  // the app's images, and the loaded patches in load order
static int appImageCount, patchCount, generation;
static char bundle[PATH_MAX];  // the app bundle's path, with a slash at its end

int SWPPatcherGeneration(void) { return generation; }

// App images: every image in the app bundle, which includes the Xcode debug dylib and
// embedded frameworks. A framework that the app loads later is read at the next patch.
static void readNewAppImages(void) {
    if (!*bundle) return;
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        if (strncmp(_dyld_get_image_name(i), bundle, strlen(bundle)) != 0) continue;
        const void *header = _dyld_get_image_header(i);
        BOOL known = NO;
        for (int k = 0; k < appImageCount && !known; k++) known = appImages[k].header == header;
        if (known) continue;
        appImages = realloc(appImages, sizeof(SWPImage) * (size_t)(appImageCount + 1));
        appImages[appImageCount++] = SWPImageRead(i, NULL, NULL);
    }
}

// The bundle is the main executable's directory. A macOS bundle has its executable in
// Contents/MacOS, and its frameworks in Contents/Frameworks.
void SWPPatcherStart(void) {
    for (uint32_t i = 0; i < _dyld_image_count(); i++)
        if (_dyld_get_image_header(i)->filetype == MH_EXECUTE)
            strlcpy(bundle, _dyld_get_image_name(i), sizeof bundle);
    char *slash = strrchr(bundle, '/');
    if (slash) slash[1] = 0;
#if TARGET_OS_OSX
    static const char inside[] = "/Contents/MacOS/";
    size_t length = strlen(bundle);
    if (length > sizeof inside && strcmp(bundle + length - (sizeof inside - 1), inside) == 0)
        bundle[length - (sizeof inside - 1) + 1] = 0;
#endif
    readNewAppImages();
}

// From the Swift runtime, which every Swift app has loaded. The agent does not link it.
typedef const void *(*SWPTypeByName)(const char *name, size_t length, const void *context, const void *const *arguments);

// The end of the identifier at `p`, or NULL: <length><text>, or with word substitutions
// `0` then parts, as swift/docs/ABI/Mangling.rst and Demangler::demangleIdentifier have it.
static const char *skipIdentifier(const char *p) {
    if (*p < '0' || *p > '9') return NULL;
    BOOL words = NO, punycode = NO;
    if (*p == '0') {
        p++;
        if (*p == '0') p++, punycode = YES;
        else words = YES;
    }
    do {
        while (words && ((*p >= 'a' && *p <= 'z') || (*p >= 'A' && *p <= 'Z')))
            if (*p++ <= 'Z') words = NO;  // an upper-case letter is the last substitution
        if (*p == '0') return p + 1;
        if (*p < '1' || *p > '9') return NULL;
        char *text;
        long length = strtol(p, &text, 10);
        if (punycode && *text == '_') text++;
        if (length <= 0 || (long)strlen(text) < length) return NULL;
        p = text + length;
    } while (words);
    return p;
}

// The class that the function `symbol` is a member of, or Nil. A symbol starts with its
// context: the module, then each enclosing type as an identifier, a private
// discriminator if it has one, and C, V or O. An extension of another module's class
// has that class first: "_$sSo16UIViewControllerC5NotesE…". The Swift runtime finds the
// class by that mangled name, whatever its Objective-C name is: a top-level class
// ("_TtC5Notes18ListViewController"), a nested one, a private one, or one with
// `@objc(Name)`. `known` keeps the answers of one patch.
static Class classOfFunction(const char *symbol, NSMutableDictionary<NSString *, id> *known) {
    static SWPTypeByName typeByName;
    if (!typeByName) typeByName = (SWPTypeByName)dlsym(RTLD_DEFAULT, "swift_getTypeByMangledNameInContext");
    if (strncmp(symbol, "_$s", 3) != 0) return Nil;
    const char *name = symbol + 3, *p = name, *end = NULL;
    if (p[0] == 'S' && p[1] == 'o') p += 2;  // the module of Objective-C classes
    else if (!(p = skipIdentifier(p))) return Nil;
    for (const char *next; (next = skipIdentifier(p));) {
        if (strncmp(next, "33_", 3) == 0 && strlen(next) > 37 && next[35] == 'L' && next[36] == 'L') next += 37;
        if (*next != 'C' && *next != 'V' && *next != 'O') break;
        p = next + 1;
        end = *next == 'C' ? p : NULL;  // the innermost type is the function's own
    }
    if (!end || !typeByName) return Nil;
    NSString *key = [[NSString alloc] initWithBytes:name length:(NSUInteger)(end - name) encoding:NSUTF8StringEncoding];
    id found = known[key];
    if (!found) {
        const void *type = typeByName(name, (size_t)(end - name), NULL, NULL);
        found = type && object_isClass((__bridge id)type) ? (__bridge id)type : NSNull.null;
        known[key] = found;
    }
    return found == NSNull.null ? Nil : found;
}

// Methods the Objective-C runtime must not take from a patch: the ivar destroyer and
// dealloc destroy fields by the patch's layout, and deinit is not reloaded.
static BOOL keepsAppMethod(SEL selector) {
    const char *name = sel_getName(selector);
    return !strcmp(name, ".cxx_destruct") || !strcmp(name, ".cxx_construct") || !strcmp(name, "dealloc");
}

// The app's definition of `name` in the table at `offset` inside SWPImage.
static SWPSymbol *original(size_t offset, const char *name) {
    for (int i = 0; i < appImageCount; i++) {
        SWPSymbolTable *table = (SWPSymbolTable *)((char *)&appImages[i] + offset);
        SWPSymbol *symbol = SWPSymbolTableLookup(table, name);
        if (symbol) return symbol;
    }
    return NULL;
}

// The name of the @objc thunk at `address`, in the app, an earlier patch or `patch`.
static const char *thunkAt(uintptr_t address, const SWPImage *patch) {
    SWPSymbol *found = SWPImageThunkAt(patch, address);
    for (int i = 0; i < appImageCount && !found; i++) found = SWPImageThunkAt(&appImages[i], address);
    for (int i = 0; i < patchCount && !found; i++) found = SWPImageThunkAt(&patches[i], address);
    return found ? found->name : NULL;
}

// The classes that the dyld image `index` defines: its __objc_classlist section.
// objc_copyClassNamesForImage gives their names too, but first looks the image up among
// every loaded image, which takes about 50 ms in a simulator app: most of a patch's time.
static void *const *definedClasses(uint32_t index, size_t *count) {
    unsigned long size = 0;
    const struct mach_header_64 *header = (const void *)_dyld_get_image_header(index);
    uint8_t *section = getsectiondata(header, "__DATA", "__objc_classlist", &size);
    if (!section) section = getsectiondata(header, "__DATA_CONST", "__objc_classlist", &size);
    *count = section ? size / sizeof(void *) : 0;
    return (void *const *)section;
}

// device: a class that a patch defines, which the app does not have.
__unused static BOOL definedByPatch(Class class, const SWPImage *patch) {
    Dl_info info;
    if (!dladdr((__bridge const void *)class, &info)) return NO;
    BOOL found = info.dli_fbase == patch->header;
    for (int i = 0; i < patchCount && !found; i++) found = info.dli_fbase == patches[i].header;
    return found;
}

// device: these three helpers are __unused on a device, which skips the jumps, copies and guard.
// The size of the symbol at `address`: up to the next symbol in `addresses`, which is sorted.
__unused static size_t symbolSize(uintptr_t address, const uintptr_t *addresses, size_t count) {
    size_t low = 0, high = count;
    while (low < high) {
        size_t middle = (low + high) / 2;
        if (addresses[middle] > address) high = middle;
        else low = middle + 1;
    }
    return low < count ? addresses[low] - address : 0;
}

// Words in a witness table: the conformance descriptor plus one per protocol
// requirement (TargetProtocolDescriptor.NumRequirements at offset 16).
__unused static size_t witnessTableWords(uintptr_t table) {
    const uint8_t *conformance = *(const uint8_t *const *)table;
    if (!conformance) return 0;
    int32_t offset;
    memcpy(&offset, conformance, sizeof offset);  // relative indirectable pointer
    const uint8_t *protocol = conformance + (offset & ~1);
    if (offset & 1) protocol = *(const uint8_t *const *)protocol;
    return protocol ? 1 + *(const uint32_t *)(protocol + 16) : 0;
}

__unused static NSDictionary *checkLayouts(const SWPImage *patch, NSSet<NSString *> *sideTypes) {
    for (size_t i = 0; i < patch->descriptors.count; i++) {
        SWPSymbol *symbol = &patch->descriptors.symbols[i];
        SWPSymbol *old = original(offsetof(SWPImage, descriptors), symbol->name);
        if (!old || [sideTypes containsObject:@(symbol->name + 1)]) continue;
        const char *reason = SWPLayoutDifference((const uint8_t *)old->address,
                                                 (const uint8_t *)symbol->address);
        if (reason)
            return @{@"ok" : @NO, @"needsRebuild" : @YES, @"error" : @"layout changed",
                     @"type" : @(symbol->name + 1), @"reason" : @(reason)};
    }
    return nil;
}

__unused static NSDictionary *unshared(const char *symbol) {
    NSString *reason = [NSString stringWithFormat:@"the patch could not share %s with the app", symbol + 1];
    return @{@"ok" : @NO, @"needsRebuild" : @YES, @"error" : reason, @"reason" : reason};
}

// Makes the loaded image `patch`, dyld image `index`, live. Returns the reply to `load`: a
// rejection, after which nothing points at the patch, or the counts. `classes` gets the
// names of the classes the patch touches. Main thread only.
static NSDictionary *apply(const SWPImage *patch, uint32_t index, const uintptr_t *addresses, size_t addressCount,
                           NSSet<NSString *> *sideTypes, NSMutableSet<NSString *> *classes) {
    int accessors = 0, witnessTables = 0, sharedMetadata = 0, objcAdded = 0;
    NSMutableDictionary<NSString *, id> *known = [NSMutableDictionary dictionary];
    size_t classCount = 0;
    void *const *list = definedClasses(index, &classCount);
    // Classes with @objc members, which have Objective-C thunks `$s…To`: NSObject
    // subclasses, such as every UIKit class. Only their method lists are read. A pure Swift
    // class has none, and reading its metadata before it is initialized is not safe.
    NSMutableSet<Class> *objcClasses = [NSMutableSet set];
    NSMutableSet<NSString *> *objcNames = [NSMutableSet set];
    for (size_t i = 0; i < patch->objcThunks.count; i++) {
        Class owner = classOfFunction(patch->objcThunks.symbols[i].name, known);
        if (!owner) continue;
        [objcClasses addObject:owner];
        [objcNames addObject:@(class_getName(owner))];
    }
#if SWP_ON_MAC
    // device: skipped on a device. A device patch is bound to the app's types by dyld (see
    // docs/research/spikes/04-device-bind) and defines none of them, so there is nothing to jump,
    // copy or compare, and code pages cannot be written there. The layout guard runs on the
    // Mac for devices.

    // A rejected patch stays loaded but inert: nothing points at its code.
    NSDictionary *rejection = checkLayouts(patch, sideTypes);
    if (rejection) return rejection;

    // New -> old. This runs before any patch code can run. An accessor can be as short as
    // 12 bytes: the addressor of a static with a constant initial value is `adrp, add, ret`.
    // A patch that kept a copy of something the app has would run with two of it: two
    // values of a static, or two types. So a write that fails rejects the patch.
    for (size_t i = 0; i < patch->accessors.count; i++) {
        SWPSymbol *symbol = &patch->accessors.symbols[i];
        SWPSymbol *old = original(offsetof(SWPImage, accessors), symbol->name);
        if (!old) continue;
        if (!SWPWriteJump(symbol->address, symbolSize(symbol->address, addresses, addressCount), old->address))
            return unshared(symbol->name);
        accessors++;
    }
    // Code that names a type's static metadata directly reads it from a slot
    // (MetadataSlots.swift). A type the app has gets the app's metadata: the patch's
    // copy would be a second type, which SwiftUI cannot cast to the app's (issue #7).
    // A type new since the build keeps the patch's own.
    for (size_t i = 0; i < patch->metadataSlots.count; i++) {
        SWPSymbol *slot = &patch->metadataSlots.symbols[i];
        // "_swapify.meta.$s…N" names the slot of "_$s…N". Mangled names have no length limit.
        const char *type = slot->name + strlen("_swapify.meta.");
        char *name = malloc(strlen(type) + 2);
        name[0] = '_';
        strcpy(name + 1, type);
        SWPSymbol *old = original(offsetof(SWPImage, metadata), name);
        free(name);
        if (!old) continue;
        if (!SWPWriteWord(slot->address, old->address)) return unshared(slot->name);
        sharedMetadata++;
    }
    // Methods new in the edit, such as a new action, from the patch's own copy of each
    // class. A device patch registers no classes, so there a new @objc method needs a
    // rebuild. Reading a class's methods realizes it, and realizing a class whose layout
    // depends on an Objective-C superclass sets its field offsets, so this runs before the
    // app's field offsets are copied into the patch.
    for (size_t k = 0; k < classCount; k++) {
        Class mine = (__bridge Class)list[k];
        if (![objcNames containsObject:@(class_getName(mine))]) continue;
        Class app = objc_getClass(class_getName(mine));
        if (!app || app == mine) continue;  // a class new in the patch
        for (int meta = 0; meta < 2; meta++) {
            Class from = meta ? object_getClass(mine) : mine, to = meta ? object_getClass(app) : app;
            unsigned int count = 0;
            Method *methods = class_copyMethodList(from, &count);
            for (unsigned int m = 0; m < count; m++)
                if (!keepsAppMethod(method_getName(methods[m])) &&
                    class_addMethod(to, method_getName(methods[m]), method_getImplementation(methods[m]),
                                    method_getTypeEncoding(methods[m])))
                    objcAdded++;
            free(methods);
        }
    }
    // Field offsets of types whose layout depends on other modules are set
    // when metadata initializes. The patch's metadata never initializes.
    for (size_t i = 0; i < patch->fieldOffsets.count; i++) {
        SWPSymbol *symbol = &patch->fieldOffsets.symbols[i];
        SWPSymbol *old = original(offsetof(SWPImage, fieldOffsets), symbol->name);
        if (old && !SWPWriteWord(symbol->address, *(const uint64_t *)old->address)) return unshared(symbol->name);
    }
    // The patch's witness tables name the patch's conformance descriptors,
    // which do not match the app's metadata. Their function entries still
    // reach the new code through chain roots.
    for (size_t i = 0; i < patch->witnessTables.count; i++) {
        SWPSymbol *symbol = &patch->witnessTables.symbols[i];
        SWPSymbol *old = original(offsetof(SWPImage, witnessTables), symbol->name);
        if (!old) continue;
        size_t words = witnessTableWords(old->address);
        if (!words || words != witnessTableWords(symbol->address)) continue;
        for (size_t w = 0; w < words; w++)
            if (!SWPWriteWord(symbol->address + 8 * w, ((const uint64_t *)old->address)[w])) return unshared(symbol->name);
        witnessTables++;
    }
#else
    // A device patch registers no classes, so a new @objc member of an app class cannot get
    // into it: the first call through its selector would end the app.
    for (size_t i = 0; i < patch->objcThunks.count; i++) {
        const char *name = patch->objcThunks.symbols[i].name;
        Class owner = classOfFunction(name, known);
        if (!owner || definedByPatch(owner, patch) || original(offsetof(SWPImage, objcThunks), name)) continue;
        NSString *reason = [NSString stringWithFormat:@"%s has a new @objc method or property. On a device that needs a rebuild.",
                                                      class_getName(owner)];
        return @{@"ok" : @NO, @"needsRebuild" : @YES, @"reason" : reason, @"error" : reason};
    }
#endif

    // Everything above must be in memory before another thread can run the patch's code: a
    // thread on another core that saw a new chain root could otherwise still read an old
    // slot or offset.
    atomic_thread_fence(memory_order_seq_cst);

    // Old -> new: for each function the app has, the app and every earlier patch
    // forward to this patch. A function only patches define (one of a type that is
    // new since the build) stays as it is in earlier patches: each patch compiles
    // every file changed since the build, so its code only meets its own copy of
    // such a type, and an earlier patch's code only meets the earlier copy.
    int replaced = 0, added = 0;
    // The classes this patch touches, for the UIKit refresh: those it defines, and those
    // whose methods it replaces (an extension in another file, or a bound device patch).
    for (size_t k = 0; k < classCount; k++) [classes addObject:@(class_getName((__bridge Class)list[k]))];
    for (size_t i = 0; i < patch->roots.count; i++) {
        SWPSymbol *root = &patch->roots.symbols[i];
        if (!original(offsetof(SWPImage, roots), root->name)) {
            added++;
            continue;
        }
        Class owner = classOfFunction(root->name, known);
        if (owner) [classes addObject:@(class_getName(owner))];
        for (int t = 0; t < appImageCount + patchCount; t++) {
            const SWPImage *image = t < appImageCount ? &appImages[t] : &patches[t - appImageCount];
            SWPSymbol *old = SWPSymbolTableLookup(&image->roots, root->name);
            if (!old) continue;
            ((void **)old->address)[0] = ((void **)root->address)[0];
            replaced++;
        }
    }

    // @objc members. UIKit calls overrides such as viewDidLoad, data source and delegate
    // methods, and target-actions through the Objective-C runtime, and
    // -enable-implicit-dynamic gives @objc members no chain root. So in each class the patch
    // touches, a method whose implementation is a thunk `$s…To` (the app's, or an earlier
    // patch's) gets the patch's thunk of the same name, which calls the new body.
    [classes unionSet:objcNames];
    int objcReplaced = 0;
    for (Class app in objcClasses) {
        for (Class c = app; c; c = c == app ? object_getClass(app) : Nil) {  // the class, then its metaclass
            unsigned int count = 0;
            Method *methods = class_copyMethodList(c, &count);
            for (unsigned int m = 0; m < count; m++) {
                if (keepsAppMethod(method_getName(methods[m]))) continue;
                uintptr_t current = (uintptr_t)method_getImplementation(methods[m]);
                const char *thunk = thunkAt(current, patch);
                SWPSymbol *fresh = thunk ? SWPSymbolTableLookup(&patch->objcThunks, thunk) : NULL;
                if (fresh && fresh->address != current) {
                    method_setImplementation(methods[m], (IMP)fresh->address);
                    objcReplaced++;
                }
            }
            free(methods);
        }
    }
    return @{
        @"ok" : @YES, @"replaced" : @(replaced), @"added" : @(added),
        @"sharedAccessors" : @(accessors), @"sharedWitnessTables" : @(witnessTables), @"sharedMetadata" : @(sharedMetadata),
        @"objcReplaced" : @(objcReplaced), @"objcAdded" : @(objcAdded),
    };
}

NSDictionary *SWPPatcherLoad(NSString *path, NSSet<NSString *> *sideTypes) {
    double start = SWPNowMs();
    readNewAppImages();
    uint32_t imagesBefore = _dyld_image_count();
    if (!dlopen(path.UTF8String, RTLD_NOW))
        return @{@"ok" : @NO, @"error" : @(dlerror() ?: "dlopen failed")};
    double loaded = SWPNowMs();
    int index = SWPImageIndex(path.UTF8String, imagesBefore);
    if (index < 0) return @{@"ok" : @NO, @"error" : @"patch image not found after dlopen"};

    // Reading the patch's symbols stays on this thread. The writes run on the main thread:
    // no code of the app's main thread, such as a view update, then runs between two of
    // them and sees half a patch. Other threads can still do so.
    uintptr_t *addresses;
    size_t addressCount;
    SWPImage patch = SWPImageRead((uint32_t)index, &addresses, &addressCount);
    const SWPImage *read = &patch;
    NSMutableSet<NSString *> *classes = [NSMutableSet set];
    __block NSDictionary *reply;
    void (^write)(void) = ^{ reply = apply(read, (uint32_t)index, addresses, addressCount, sideTypes, classes); };
    if (NSThread.isMainThread) write();
    else dispatch_sync(dispatch_get_main_queue(), write);
    free(addresses);
    if (![reply[@"ok"] boolValue]) {
        SWPImageFree(&patch);
        return reply;
    }

    SWPSymbolTableFree(&patch.accessors);
    SWPSymbolTableFree(&patch.descriptors);
    SWPSymbolTableFree(&patch.fieldOffsets);
    SWPSymbolTableFree(&patch.witnessTables);
    SWPSymbolTableFree(&patch.metadata);
    SWPSymbolTableFree(&patch.metadataSlots);
    patches = realloc(patches, sizeof(SWPImage) * (size_t)(patchCount + 1));
    patches[patchCount++] = patch;  // keep its roots and thunks for the next patch
    generation++;
    double done = SWPNowMs();

    int current = generation;
    dispatch_async(dispatch_get_main_queue(), ^{
        SWPSetPatchedClasses(classes);
        // SwapifyDidReload is ours; INJECTION_BUNDLE_NOTIFICATION keeps
        // Inject's @ObserveInjection working.
        [NSNotificationCenter.defaultCenter postNotificationName:@"SwapifyDidReload"
                                                          object:nil
                                                        userInfo:@{@"generation" : @(current)}];
        [NSNotificationCenter.defaultCenter postNotificationName:@"INJECTION_BUNDLE_NOTIFICATION"
                                                          object:nil];
    });
    NSMutableDictionary *result = [reply mutableCopy];
    result[@"generation"] = @(generation);
    result[@"dlopenMs"] = @(loaded - start);
    result[@"patchMs"] = @(done - loaded);
    return result;
}

// `swapify eval`: the CLI compiles the code into a patch with a C entry of a name used
// once, `load`s it, and calls the entry. The entry returns its result as text that it
// allocated, and sets `threw` if the code threw.
NSDictionary *SWPPatcherCall(NSString *symbol) {
    char *(*entry)(int *threw) = (char *(*)(int *))dlsym(RTLD_DEFAULT, symbol.UTF8String);
    if (!entry) return @{@"ok" : @NO, @"error" : [@"no loaded patch has " stringByAppendingString:symbol]};
    __block char *text;
    __block int threw = 0;
    __block double ms;
    void (^call)(void) = ^{
        double start = SWPNowMs();
        text = entry(&threw);
        ms = SWPNowMs() - start;
    };
    if (NSThread.isMainThread) call();
    else dispatch_sync(dispatch_get_main_queue(), call);
    NSString *value = text ? [NSString stringWithUTF8String:text] : nil;
    free(text);
    return @{@"ok" : @YES, @"value" : value ?: @"", @"threw" : @((BOOL)(threw != 0)), @"ms" : @(ms)};
}
