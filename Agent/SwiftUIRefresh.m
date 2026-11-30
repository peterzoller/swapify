#import "Agent.h"
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <objc/runtime.h>

// SwiftUI does not know that a body was replaced. This repeats what
// SwiftUI.AppPreviewHost.invalidateEverything() does for previews, for every
// hosting view in the app (_UIHostingView, or NSHostingView on macOS), but skips
// GraphHost.incrementPhase(): a new view phase resets all @State. Every symbol used
// here is exported from SwiftUI, SwiftUICore or AttributeGraph; the names were taken
// from the iOS 27.2 simulator runtime and macOS 27.2.

#if TARGET_OS_OSX
typedef NSView SWPView;
static const char hostingView[] = "_TtGC7SwiftUI13NSHostingView";  // NSHostingView<Content>
static const char *const viewGraphGetter = "$s7SwiftUI13NSHostingViewC9viewGraphAA0dF0Cvg";
#else
typedef UIView SWPView;
static const char hostingView[] = "_TtGC7SwiftUI14_UIHostingView";  // _UIHostingView<Content>
static const char *const viewGraphGetter = "$s7SwiftUI14_UIHostingViewC9viewGraphAA0dF0Cvg";
#endif

#define SWIFTCALL __attribute__((swiftcall))
#define SWIFTSELF __attribute__((swift_context))  // lowers to LLVM swiftself (x20)
typedef void *(*SelfGetter)(void *self SWIFTSELF) SWIFTCALL;
typedef void (*SelfMethod)(void *self SWIFTSELF) SWIFTCALL;
typedef uint32_t (*EmptyTransaction)(void *transaction, void *self SWIFTSELF) SWIFTCALL;

static struct {
    SelfGetter hostingViewGraph;       // the hosting view's viewGraph.getter, returns +1
    SelfGetter graph;                  // GraphHost.graph.getter -> AGGraphRef
    EmptyTransaction emptyTransaction; // GraphHost.emptyTransaction(_:)
    SelfMethod flushTransactions;      // GraphHost.flushTransactions()
    void (*invalidateAllValues)(void *graph);
    void (*invalidateLazyContainers)(void);  // DebugReplaceableView.invalidateEverything()
    void (*release)(void *);
} API;

// A UIKit or AppKit app without SwiftUI has nothing to redraw here. The binary is
// SwiftUI.framework/SwiftUI on iOS, and SwiftUI.framework/Versions/A/SwiftUI on macOS.
BOOL SWPSwiftUILoaded(void) {
    static BOOL loaded;  // an image stays loaded, so the images are searched only until it is
    for (uint32_t i = 0; !loaded && i < _dyld_image_count(); i++) {
        const char *name = _dyld_get_image_name(i), *framework = strstr(name, "/SwiftUI.framework/");
        size_t length = strlen(name);
        loaded = framework && length > 8 && !strcmp(name + length - 8, "/SwiftUI");
    }
    return loaded;
}

BOOL SWPSwiftUIRefreshAvailable(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        API.hostingViewGraph = dlsym(RTLD_DEFAULT, viewGraphGetter);
        API.graph = dlsym(RTLD_DEFAULT, "$s7SwiftUI9GraphHostC5graphSo10AGGraphRefavg");
        API.emptyTransaction = dlsym(RTLD_DEFAULT, "$s7SwiftUI9GraphHostC16emptyTransactionys6UInt32VAA0F0VF");
        API.flushTransactions = dlsym(RTLD_DEFAULT, "$s7SwiftUI9GraphHostC17flushTransactionsyyF");
        API.invalidateAllValues = dlsym(RTLD_DEFAULT, "AGGraphInvalidateAllValues");
        API.invalidateLazyContainers = dlsym(RTLD_DEFAULT, "$s7SwiftUI20DebugReplaceableViewV20invalidateEverythingyyFZ");
        API.release = dlsym(RTLD_DEFAULT, "swift_release");
    });
    return API.hostingViewGraph && API.graph && API.emptyTransaction && API.flushTransactions &&
           API.invalidateAllValues && API.invalidateLazyContainers && API.release;
}

// A hosting view is an instance of SwiftUI's generic class, or of a subclass of it. The
// name is compared from its start: an app's own "MyNSHostingViewWrapper" has no view graph.
static void collectHostingViews(SWPView *view, NSMutableArray *hosts) {
    for (Class c = object_getClass(view); c; c = class_getSuperclass(c))
        if (strncmp(class_getName(c), hostingView, sizeof hostingView - 1) == 0) {
            [hosts addObject:view];
            break;
        }
    for (SWPView *subview in view.subviews) collectHostingViews(subview, hosts);
}

NSDictionary *SWPSwiftUIRefresh(void) {
    if (!SWPSwiftUILoaded()) return @{@"ok" : @YES, @"hosts" : @0, @"ms" : @0};
    if (!SWPSwiftUIRefreshAvailable())
        return @{@"ok" : @NO, @"error" : @"SwiftUI refresh symbols not found in this OS version"};
    double start = SWPNowMs();
    NSMutableArray *hosts = [NSMutableArray array];
#if TARGET_OS_OSX
    for (NSWindow *window in NSApp.windows)
        if (window.contentView) collectHostingViews(window.contentView.superview ?: window.contentView, hosts);
#else
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes)
        if ([scene isKindOfClass:UIWindowScene.class])
            for (UIWindow *window in ((UIWindowScene *)scene).windows) collectHostingViews(window, hosts);
#endif

    API.invalidateLazyContainers();
    for (SWPView *view in hosts) {
        void *viewGraph = API.hostingViewGraph((__bridge void *)view);
        if (!viewGraph) continue;
        API.invalidateAllValues(API.graph(viewGraph));
        API.emptyTransaction(NULL, viewGraph);
        API.flushTransactions(viewGraph);
        API.release(viewGraph);
    }
    return @{@"ok" : @YES, @"hosts" : @(hosts.count), @"ms" : @(SWPNowMs() - start)};
}

#if TARGET_OS_OSX
// SwiftUI on macOS builds a hosting view's accessibility elements only once an
// accessibility client asks for them. This sets NSHostingView.accessibilityEnabled on
// each hosting view that does not have it. Returns YES if any was off.
BOOL SWPSwiftUIEnableAccessibility(void) {
    typedef bool (*Getter)(void *self SWIFTSELF) SWIFTCALL;
    typedef void (*Setter)(bool value, void *self SWIFTSELF) SWIFTCALL;
    static Getter enabled;
    static Setter setEnabled;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        enabled = dlsym(RTLD_DEFAULT, "$s7SwiftUI13NSHostingViewC20accessibilityEnabledSbvgTj");
        setEnabled = dlsym(RTLD_DEFAULT, "$s7SwiftUI13NSHostingViewC20accessibilityEnabledSbvsTj");
    });
    if (!enabled || !setEnabled || !SWPSwiftUILoaded()) return NO;
    NSMutableArray *hosts = [NSMutableArray array];
    for (NSWindow *window in NSApp.windows)
        if (window.contentView) collectHostingViews(window.contentView.superview ?: window.contentView, hosts);
    BOOL changed = NO;
    for (NSView *view in hosts)
        if (!enabled((__bridge void *)view)) {
            setEnabled(true, (__bridge void *)view);
            changed = YES;
        }
    return changed;
}
#endif
