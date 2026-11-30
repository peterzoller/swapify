// SwapifyAgent: the in-app half of swapify. It is inserted into a Debug app, in the
// iOS simulator, on an iPhone or on macOS, with DYLD_INSERT_LIBRARIES and serves the
// wire protocol in docs/protocol.md. Everything here is internal: the dylib is built
// with -fvisibility=hidden, and internal functions use the SWP prefix.
#import <TargetConditionals.h>
#if TARGET_OS_OSX
#import <AppKit/AppKit.h>
#else
#import <UIKit/UIKit.h>
#endif

// The app runs on the Mac: in the iOS simulator, or as a macOS app. It can read the Mac's
// files, listen on 127.0.0.1, and write code pages. Otherwise it runs on an iPhone, which
// the comments call "device".
#define SWP_ON_MAC (TARGET_OS_SIMULATOR || TARGET_OS_OSX)

#define SWP_PROTOCOL_VERSION 2
#define SWP_LOG(...) fprintf(stderr, "[swapify] " __VA_ARGS__)

double SWPNowMs(void);

// Patch/Images.m: symbol tables of loaded Mach-O images.
typedef struct {
    const char *name;
    uintptr_t address;
} SWPSymbol;

typedef struct {
    SWPSymbol *symbols;  // sorted by name
    size_t count;
} SWPSymbolTable;

typedef struct {
    SWPSymbolTable roots;          // $s...TX  dynamic replacement chain roots
    SWPSymbolTable accessors;      // $s...Ma, $s...vau, $s...Wl, $s...Wa
    SWPSymbolTable descriptors;    // $s...Mn  nominal type descriptors
    SWPSymbolTable fieldOffsets;   // $s...Wvd field offsets, set at metadata init
    SWPSymbolTable witnessTables;  // $s...WP  protocol witness tables
    SWPSymbolTable metadata;       // $s...VN, $s...CN, $s...ON  type metadata
    SWPSymbolTable metadataSlots;  // swapify.meta.$s...N  a patch's references to static metadata
    SWPSymbolTable objcThunks;     // $s...To  Objective-C entry points of @objc members
    SWPSymbol *thunksByAddress;    // objcThunks again, sorted by address
    const void *header;            // the image's Mach-O header
} SWPImage;

// Reads the image's symbols, local symbols included. If `addresses` is set, it
// also returns every defined symbol address, sorted, so callers can measure
// symbol sizes.
SWPImage SWPImageRead(uint32_t index, uintptr_t **addresses, size_t *count);
void SWPImageFree(SWPImage *image);
SWPSymbol *SWPSymbolTableLookup(const SWPSymbolTable *table, const char *name);
void SWPSymbolTableFree(SWPSymbolTable *table);
// The @objc thunk of `image` at `address`, or NULL.
SWPSymbol *SWPImageThunkAt(const SWPImage *image, uintptr_t address);
int SWPImageIndex(const char *path, uint32_t first);

// Patch/Memory.m: writes into loaded images. Both return NO if nothing could be written.
// SWPWriteJump makes the function at `at`, of `size` bytes, jump to `to`: 16 bytes hold a
// jump to any address, 12 bytes a jump within 4 GB, and a smaller function holds none.
BOOL SWPWriteJump(uintptr_t at, size_t size, uintptr_t to);
BOOL SWPWriteWord(uintptr_t at, uint64_t value);

// Patch/Layout.m: compares two nominal type descriptors.
const char *SWPLayoutDifference(const uint8_t *old, const uint8_t *new);

// Patch/Patcher.m: loads patches.
void SWPPatcherStart(void);
// `sideTypes` names the descriptors ($s…Mn) of classes whose layout changes the CLI
// moved to side storage (Patch/SideFields.m); the layout guard skips them.
NSDictionary *SWPPatcherLoad(NSString *path, NSSet<NSString *> *sideTypes);
int SWPPatcherGeneration(void);

// Refresh/SwiftUIRefresh.m: re-renders SwiftUI. Main thread only.
BOOL SWPSwiftUILoaded(void);
BOOL SWPSwiftUIRefreshAvailable(void);
NSDictionary *SWPSwiftUIRefresh(void);
#if TARGET_OS_OSX
BOOL SWPSwiftUIEnableAccessibility(void);
#endif

// Refresh/UIKitRefresh.m, and Refresh/AppKitRefresh.m on macOS: builds again the views of view
// controllers that the last patch touched. Main thread only.
void SWPSetPatchedClasses(NSSet<NSString *> *names);
NSDictionary *SWPRefreshViewControllers(void);

// Inspect/UIKitInspector.m, and Inspect/AppKitInspector.m on macOS: accessibility tree, taps and snapshots.
// Main thread only.
BOOL SWPEnableAccessibility(void);
NSDictionary *SWPDescribeUI(void);
NSDictionary *SWPTap(NSString *label);
NSDictionary *SWPSnapshot(NSString *path, CGFloat scale);
