#import "Agent.h"
#import <objc/message.h>
#import <objc/runtime.h>

// Which view controllers and views the last patch touches, for UIKit and AppKit alike.
// UIKitRefresh.m and AppKitRefresh.m say what a window and a container are in their
// toolkit, and build the views again in its way.
//
// A view controller is touched when its class or a superclass is in the patch, or when
// a view in its tree is. A class that implements `@objc func injected()` gets that call
// instead, as with InjectionIII: a view controller that has it is not built again, and a
// view that has it does not have its view controller built again. A system container
// keeps its view, because it owns its children's views. So does a hosting controller:
// SwiftUI redraws it (SwiftUIRefresh.m), and a new hosting view would start with new
// @State. A view controller inside a touched one is left to it: the parent builds its
// children again.

static NSSet<NSString *> *patched;  // class_getName of each class the last patch touched

void SWPSetPatchedClasses(NSSet<NSString *> *names) { patched = names; }

BOOL SWPPatchHasClasses(void) { return patched.count > 0; }

BOOL SWPPatchTouches(id object) {
    for (Class c = object ? object_getClass(object) : Nil; c; c = class_getSuperclass(c))
        if ([patched containsObject:@(class_getName(c))]) return YES;
    return NO;
}

// UIHostingController<Content> or NSHostingController<Content>, or a subclass of one.
static BOOL hostsSwiftUI(SWPViewController *vc) {
#if TARGET_OS_OSX
    static const char name[] = "_TtGC7SwiftUI19NSHostingController";
#else
    static const char name[] = "_TtGC7SwiftUI19UIHostingController";
#endif
    for (Class c = object_getClass(vc); c; c = class_getSuperclass(c))
        if (strncmp(class_getName(c), name, sizeof name - 1) == 0) return YES;
    return NO;
}

// A view controller whose view is not built again.
static BOOL keepsView(SWPViewController *vc) { return SWPIsContainer(vc) || hostsSwiftUI(vc); }

static BOOL callInjected(id object) {
    SEL injected = NSSelectorFromString(@"injected");
    if (![object respondsToSelector:injected]) return NO;
    ((void (*)(id, SEL))objc_msgSend)(object, injected);
    return YES;
}

static void collectControllers(SWPViewController *vc, NSMutableOrderedSet *controllers) {
    if (!vc || [controllers containsObject:vc]) return;
    [controllers addObject:vc];
    for (SWPViewController *child in vc.childViewControllers) collectControllers(child, controllers);
    for (SWPViewController *presented in SWPPresentedViewControllers(vc)) collectControllers(presented, controllers);
}

static SWPViewController *owner(SWPView *view) {
    for (id responder = view.nextResponder; responder; responder = [responder nextResponder])
        if ([responder isKindOfClass:[SWPViewController class]]) return responder;
    return nil;
}

static void walkViews(SWPView *view, void (^visit)(SWPView *)) {
    visit(view);
    for (SWPView *subview in view.subviews) walkViews(subview, visit);
}

void SWPWalkWindows(void (^visit)(SWPView *view)) {
    for (SWPView *root in SWPWindowRoots()) walkViews(root, visit);
}

int SWPVisitTouchedViewControllers(void (^rebuild)(SWPViewController *vc)) {
    __block int injected = 0;
    NSMutableOrderedSet<SWPViewController *> *controllers = [NSMutableOrderedSet orderedSet];
    for (SWPViewController *root in SWPRootViewControllers()) collectControllers(root, controllers);

    // Touched view controllers: by class, or by a patched view in a window, owned by them.
    NSMutableOrderedSet<SWPViewController *> *targets = [NSMutableOrderedSet orderedSet];
    for (SWPViewController *vc in controllers)
        if (SWPPatchTouches(vc)) [targets addObject:vc];
    SWPWalkWindows(^(SWPView *view) {
        if (!SWPPatchTouches(view)) return;
        if (callInjected(view)) {  // the view updated itself, so its screen stays as it is
            injected++;
            return;
        }
        SWPViewController *vc = owner(view);
        if (vc) [targets addObject:vc];
    });

    for (SWPViewController *vc in targets) {
        if (keepsView(vc)) continue;
        BOOL inside = NO;  // a touched parent builds its children again
        for (SWPViewController *p = vc.parentViewController; p && !inside; p = p.parentViewController)
            inside = [targets containsObject:p] && !keepsView(p);
        if (inside) continue;
        if (callInjected(vc)) injected++;
        else rebuild(vc);
    }
    return injected;
}
