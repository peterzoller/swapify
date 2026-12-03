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

// The view, the view controller and the color of the app's toolkit.
#if TARGET_OS_OSX
typedef NSView SWPView;
typedef NSViewController SWPViewController;
typedef NSColor SWPColor;
#else
typedef UIView SWPView;
typedef UIViewController SWPViewController;
typedef UIColor SWPColor;
#endif

// The app runs on the Mac: in the iOS simulator, or as a macOS app. It can read the Mac's
// files, listen on 127.0.0.1, and write code pages. Otherwise it runs on an iPhone, which
// the comments call "device".
#define SWP_ON_MAC (TARGET_OS_SIMULATOR || TARGET_OS_OSX)

#define SWP_PROTOCOL_VERSION 4
#define SWP_LOG(...) fprintf(stderr, "[swapify] " __VA_ARGS__)

double SWPNowMs(void);

// Crash.m: writes the signal and the stack of a crash to standard error, for the CLI.
void SWPCrashStart(void);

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
// Runs the entry of a loaded eval patch on the main thread, and returns what it returned.
NSDictionary *SWPPatcherCall(NSString *symbol);

// Refresh/SwiftUIRefresh.m: re-renders SwiftUI. Main thread only.
BOOL SWPSwiftUILoaded(void);
BOOL SWPSwiftUIRefreshAvailable(void);
NSDictionary *SWPSwiftUIRefresh(void);
#if TARGET_OS_OSX
BOOL SWPSwiftUIEnableAccessibility(void);
#endif

// Refresh/TouchedViewControllers.m: which view controllers and views the last patch
// touches, in either toolkit. Main thread only.
void SWPSetPatchedClasses(NSSet<NSString *> *names);
BOOL SWPPatchHasClasses(void);
BOOL SWPPatchTouches(id object);
// Calls `rebuild` for each view controller whose view must be built again, in order.
// Returns how many objects updated themselves with `injected()` instead.
int SWPVisitTouchedViewControllers(void (^rebuild)(SWPViewController *vc));
// Calls `visit` for each view in the app's windows.
void SWPWalkWindows(void (^visit)(SWPView *view));

// Refresh/UIKitRefresh.m, and Refresh/AppKitRefresh.m on macOS: what a window and a
// container are in the toolkit, and the views of touched view controllers built again.
// Main thread only.
NSArray<SWPView *> *SWPWindowRoots(void);
NSArray<SWPViewController *> *SWPRootViewControllers(void);
NSArray<SWPViewController *> *SWPPresentedViewControllers(SWPViewController *vc);
BOOL SWPIsContainer(SWPViewController *vc);
NSDictionary *SWPRefreshViewControllers(void);

// Inspect/Inspector.m: whether a name in a `tap` means an element, in either toolkit.
BOOL SWPElementMatches(id element, NSString *label, NSString *query, BOOL exactly);

// Inspect/UIKitInspector.m, and Inspect/AppKitInspector.m on macOS: accessibility tree, taps and snapshots.
// The app's windows only: the point overlay's are left out. Main thread only.
BOOL SWPEnableAccessibility(void);
NSDictionary *SWPDescribeUI(void);
NSDictionary *SWPTap(NSString *label);
// The PNG of the app, in its file at `path`, or in the reply without one. `mark` frames a
// part of it, in the coordinates of `ui`, unless it is CGRectNull.
NSDictionary *SWPSnapshot(NSString *path, CGFloat scale, CGRect mark);
// The visible elements, the description of one as `ui` gives it, and the view at a point
// of the screen.
NSArray *SWPVisibleElements(void);
NSDictionary *SWPDescribeElement(id element);
SWPView *SWPViewAt(CGPoint screenPoint);

// Point/Point.m: point and ask. A person points at an element of the app and says what
// should change, and `swapify listen` on the Mac takes the request. Main thread only.
SWPColor *SWPPointAccent(void);
BOOL SWPPointListening(void);
// "" with no request, then "sent", "working", and "done" or "failed".
NSString *SWPPointState(void);
NSString *SWPPointMessage(void);
// `request` has the keys of a `point-next` request but `id`.
void SWPPointSubmit(NSDictionary *request);
void SWPPointCancel(void);
void SWPPointDismiss(void);
NSDictionary *SWPPointNext(void);
NSDictionary *SWPPointStatus(NSInteger requestID, NSString *state, NSString *text);
// The smallest of `elements` whose frame holds `screenPoint`, or nil.
id SWPPointElementAt(NSArray *elements, CGPoint screenPoint);
// The app's classes around `view`, innermost first.
NSArray<NSString *> *SWPPointClasses(SWPView *view);

// Point/UIKitPoint.m, and Point/AppKitPoint.m on macOS: the overlay that asks the person.
void SWPPointUpdateUI(void);
BOOL SWPIsPointWindow(id window);
