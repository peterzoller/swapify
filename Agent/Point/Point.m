#import "Agent.h"
#include <dlfcn.h>
#import <objc/runtime.h>

// Point and ask. A person points at an element of the running app and says what should
// change. On the Mac, `swapify listen` or swapify's MCP server in a Claude Code session
// takes the request with `point-next`, gives it to a coding agent, and reports with
// `point-status`, which the app shows. This file is the
// request and its state; UIKitPoint.m and AppKitPoint.m are the overlay that asks the
// person. The overlay shows while a listener asks, and for 5 s after: until the first
// `point-next`, an app has none of it. See docs/architecture.md, section 15.

static double listenerSeenAt = -1e9;  // SWPNowMs of the last command from a listener
static NSInteger lastID, currentID;   // currentID: the request in progress, or 0
static NSDictionary *waiting;         // the request, until the listener takes it
static NSString *state = @"", *message = @"";
static NSTimer *presence;

SWPColor *SWPPointAccent(void) { return [SWPColor colorWithRed:1 green:0.04 blue:0.4 alpha:1]; }  // #FF0A66

BOOL SWPPointListening(void) { return SWPNowMs() - listenerSeenAt < 5000; }
NSString *SWPPointState(void) { return state; }
NSString *SWPPointMessage(void) { return message; }

static void setState(NSString *newState, NSString *text) {
    state = newState;
    message = text;
    SWPPointUpdateUI();
}

// A listener asked or reported. A timer follows its presence: the overlay comes when a
// listener does, and the request in progress fails when it goes.
static void heard(void) {
    BOOL was = SWPPointListening();
    listenerSeenAt = SWPNowMs();
    if (!was) SWPPointUpdateUI();
    if (presence) return;
    presence = [NSTimer timerWithTimeInterval:1 repeats:YES block:^(NSTimer *timer) {
        if (SWPPointListening()) return SWPPointUpdateUI();  // an overlay that could not show yet can now
        [timer invalidate];
        presence = nil;
        if (!currentID) return SWPPointUpdateUI();
        currentID = 0;
        waiting = nil;
        setState(@"failed", @"swapify stopped listening.");
    }];
    [NSRunLoop.mainRunLoop addTimer:presence forMode:NSRunLoopCommonModes];
}

void SWPPointSubmit(NSDictionary *request) {
    NSMutableDictionary *numbered = [request mutableCopy];
    numbered[@"id"] = @(++lastID);
    waiting = numbered;
    currentID = lastID;
    setState(@"sent", @"Sent to the Mac");
}

// A request that the listener has not taken yet.
void SWPPointCancel(void) {
    if (!waiting) return;
    waiting = nil;
    currentID = 0;
    setState(@"", @"");
}

void SWPPointDismiss(void) {
    if ([state isEqualToString:@"done"] || [state isEqualToString:@"failed"]) setState(@"", @"");
}

NSDictionary *SWPPointNext(void) {
    heard();
    if (!waiting) return @{@"ok" : @YES};
    NSDictionary *request = waiting;
    waiting = nil;
    setState(@"working", @"The agent starts");
    return @{@"ok" : @YES, @"request" : request};
}

NSDictionary *SWPPointStatus(NSInteger requestID, NSString *newState, NSString *text) {
    heard();
    if (!requestID || requestID != currentID) return @{@"ok" : @NO, @"error" : @"no request in progress has that id"};
    if (![@[ @"working", @"done", @"failed" ] containsObject:newState])
        return @{@"ok" : @NO, @"error" : @"the state is working, done or failed"};
    if (![newState isEqualToString:@"working"]) currentID = 0;
    setState(newState, text);
    return @{@"ok" : @YES};
}

id SWPPointElementAt(NSArray *elements, CGPoint point) {
    id best = nil;
    CGFloat least = CGFLOAT_MAX;
    for (id element in elements) {
        CGRect frame = [element accessibilityFrame];
        CGFloat area = frame.size.width * frame.size.height;
        if (CGRectContainsPoint(frame, point) && area < least) {
            best = element;
            least = area;
        }
    }
    return best;
}

// A class of the app or of a library it brings, not of the system or of this agent.
static BOOL isAppClass(Class c) {
    static const char *agent;
    Dl_info info;
    if (!agent && dladdr((const void *)SWPNowMs, &info)) agent = info.dli_fname;
    const char *image = class_getImageName(c);
    return image && !strstr(image, "/System/Library/") && strncmp(image, "/usr/lib/", 9) != 0 &&
           !(agent && strcmp(image, agent) == 0);
}

// A SwiftUI hosting view or controller: its class name has the type of its root view.
static BOOL hostsSwiftUI(Class c) {
    NSString *name = NSStringFromClass(c);
    return [name containsString:@"HostingView"] || [name containsString:@"HostingController"];
}

NSArray<NSString *> *SWPPointClasses(SWPView *view) {
    NSMutableOrderedSet<NSString *> *names = [NSMutableOrderedSet orderedSet];
    for (SWPView *v = view; v && names.count < 8; v = v.superview) {
        id owner = [v.nextResponder isKindOfClass:[SWPViewController class]] ? v.nextResponder : nil;
        for (id object in owner ? @[ v, owner ] : @[ v ]) {
            Class c = [object class];
            if (isAppClass(c) || hostsSwiftUI(c)) [names addObject:NSStringFromClass(c)];
        }
    }
    return names.array;
}
