#import "Agent.h"
#if TARGET_OS_OSX

// AppKit counterpart of UIKitRefresh.m. An AppKit screen is what its view controller's
// loadView and viewDidLoad built, with the code of that moment. So after a reload, every
// view controller that the patch touches (TouchedViewControllers.m) builds its view again:
//
//   - In a window: the view is unloaded and loaded again through the view controller's
//     own loadView (a nib or storyboard too) and viewDidLoad. The new view takes the old
//     one's place, frame and the constraints that pinned it. A window's content view is
//     replaced through the window. The view controller gets viewWillDisappear and
//     viewDidDisappear first, and AppKit itself calls viewWillAppear and viewDidAppear
//     when the new view enters the window.
//   - Loaded but in no window, such as another tab: the view is unloaded, and AppKit
//     loads it with the new code when it shows it again.
//
// The view controller object stays, so its properties and the app's data are kept.
// Views of patched classes lay out and draw again, and table, outline and collection
// views whose data source or delegate is patched reload their data.

// Split, tab and page view controllers own their children's views.
BOOL SWPIsContainer(NSViewController *vc) {
    return [vc isKindOfClass:NSSplitViewController.class] || [vc isKindOfClass:NSTabViewController.class] ||
           [vc isKindOfClass:NSPageController.class];
}

NSArray<NSViewController *> *SWPPresentedViewControllers(NSViewController *vc) {
    return vc.presentedViewControllers ?: @[];
}

// The root of a window's views is its content view.
NSArray<NSView *> *SWPWindowRoots(void) {
    NSMutableArray *result = [NSMutableArray array];
    for (NSWindow *window in NSApp.windows)
        if (window.contentView) [result addObject:window.contentView];
    return result;
}

NSArray<NSViewController *> *SWPRootViewControllers(void) {
    NSMutableArray *result = [NSMutableArray array];
    for (NSWindow *window in NSApp.windows)
        if (window.contentViewController) [result addObject:window.contentViewController];
    return result;
}

// A constraint the app made that pins the view. AppKit makes its own for autoresizing
// (NSAutoresizingMaskLayoutConstraint) and for its containers; those come back by themselves.
static BOOL pinsView(NSLayoutConstraint *c, NSView *view) {
    if (c.class != NSLayoutConstraint.class || [c.identifier hasPrefix:@"_NS"] || [c.identifier hasPrefix:@"NS"]) return NO;
    for (id item in @[ c.firstItem ?: NSNull.null, c.secondItem ?: NSNull.null ])
        if ([item isKindOfClass:NSLayoutGuide.class] && ((NSLayoutGuide *)item).owningView == view) return NO;
    return c.firstItem == view || c.secondItem == view;
}

// Child view controllers whose views leave with `vc`'s view. viewDidLoad adds them again.
static void releaseChildren(NSViewController *vc) {
    NSView *view = vc.viewLoaded ? vc.view : nil;
    for (NSViewController *child in [vc.childViewControllers copy])
        if (child.viewLoaded && [child.view isDescendantOf:view]) [child removeFromParentViewController];
}

// A pane of a split view controller is one of its split view's arranged subviews, which
// only the controller manages. So the item leaves and comes back at its index, with the
// view loaded again, and the dividers return to where they were. AppKit calls
// viewWillDisappear and viewDidDisappear when the item leaves, and viewWillAppear and
// viewDidAppear when it comes back.
static BOOL rebuildPane(NSViewController *vc, NSSplitViewController *split) {
    NSSplitViewItem *item = [split splitViewItemForViewController:vc];
    NSUInteger index = item ? [split.splitViewItems indexOfObject:item] : NSNotFound;
    if (index == NSNotFound) return NO;
    NSSplitView *view = split.splitView;
    NSMutableArray<NSNumber *> *dividers = [NSMutableArray array];
    for (NSView *pane in view.arrangedSubviews)
        [dividers addObject:@(view.vertical ? NSMaxX(pane.frame) : NSMaxY(pane.frame))];
    [split removeSplitViewItem:item];
    releaseChildren(vc);
    [vc setValue:nil forKey:@"view"];
    [split insertSplitViewItem:item atIndex:(NSInteger)index];  // loads the view through loadView and viewDidLoad
    [view layoutSubtreeIfNeeded];
    for (NSUInteger i = 0; i + 1 < dividers.count && i + 1 < view.arrangedSubviews.count; i++)
        [view setPosition:dividers[i].doubleValue ofDividerAtIndex:(NSInteger)i];
    return YES;
}

// Builds `vc`'s view again in place. Returns NO if the view has no place to go back to.
static BOOL rebuild(NSViewController *vc) {
    if ([vc.parentViewController isKindOfClass:NSSplitViewController.class])
        return rebuildPane(vc, (NSSplitViewController *)vc.parentViewController);
    NSView *old = vc.view, *parent = old.superview;
    NSWindow *window = old.window;
    BOOL content = window.contentView == old;
    if (!parent && !content) return NO;
    NSUInteger index = parent ? [parent.subviews indexOfObject:old] : 0;
    NSMutableArray<NSLayoutConstraint *> *pins = [NSMutableArray array];
    for (NSView *v = parent; v; v = v.superview)
        for (NSLayoutConstraint *c in v.constraints)
            if (pinsView(c, old)) [pins addObject:c];
    for (NSLayoutConstraint *c in old.constraints)
        if (c.secondItem == nil && pinsView(c, old)) [pins addObject:c];
    releaseChildren(vc);
    NSRect frame = old.frame;
    NSAutoresizingMaskOptions mask = old.autoresizingMask;
    BOOL autoresizing = old.translatesAutoresizingMaskIntoConstraints;

    // The view leaves the window and comes back: what viewWillAppear started, such as an
    // observer or a timer, stops first, or each reload would start one more. AppKit does not
    // make these two calls for a view that its view controller has let go. It does make the
    // appear calls, when the new view enters the window.
    [vc viewWillDisappear];
    [vc viewDidDisappear];
    [vc setValue:nil forKey:@"view"];  // NSViewController.view accepts nil, and loads again on the next read
    [vc loadViewIfNeeded];
    NSView *fresh = vc.view;
    if (content) {
        window.contentView = fresh;  // keeps the window's size, as the old content view had it
    } else {
        fresh.translatesAutoresizingMaskIntoConstraints = autoresizing;
        fresh.autoresizingMask = mask;
        fresh.frame = frame;
        NSView *below = index < parent.subviews.count ? parent.subviews[index] : nil;
        [parent addSubview:fresh positioned:NSWindowBelow relativeTo:below == old ? old : below];
        [old removeFromSuperview];
    }
    for (NSLayoutConstraint *c in pins) {
        id first = c.firstItem == old ? fresh : c.firstItem, second = c.secondItem == old ? fresh : c.secondItem;
        @try {
            NSLayoutConstraint *copy = [NSLayoutConstraint constraintWithItem:first attribute:c.firstAttribute
                                                                    relatedBy:c.relation toItem:second
                                                                    attribute:c.secondAttribute
                                                                   multiplier:c.multiplier constant:c.constant];
            copy.priority = c.priority;
            copy.identifier = c.identifier;
            copy.active = YES;
        } @catch (NSException *exception) {
            SWP_LOG("could not pin a rebuilt view again: %s\n", exception.reason.UTF8String);
        }
    }
    [fresh layoutSubtreeIfNeeded];
    return YES;
}

NSDictionary *SWPRefreshViewControllers(void) {
    double start = SWPNowMs();
    __block int rebuilt = 0, unloaded = 0, redrawn = 0, reloaded = 0;
    if (!SWPPatchHasClasses()) return @{@"ok" : @YES, @"rebuilt" : @0, @"ms" : @(SWPNowMs() - start)};

    int injected = SWPVisitTouchedViewControllers(^(NSViewController *vc) {
        if (vc.viewLoaded && vc.view.window) {
            if (rebuild(vc)) rebuilt++;
        } else if (vc.viewLoaded && !vc.view.superview) {
            releaseChildren(vc);
            [vc setValue:nil forKey:@"view"];  // AppKit loads it with the new code when it shows it again
            unloaded++;
        }
    });

    // Views of patched classes lay out and draw again, and patched data sources reload.
    SWPWalkWindows(^(NSView *view) {
        if (SWPPatchTouches(view)) {
            view.needsLayout = YES;
            view.needsDisplay = YES;
            redrawn++;
        }
        id source = nil, delegate = nil;
        if ([view isKindOfClass:NSTableView.class])
            source = ((NSTableView *)view).dataSource, delegate = ((NSTableView *)view).delegate;
        if ([view isKindOfClass:NSCollectionView.class])
            source = ((NSCollectionView *)view).dataSource, delegate = ((NSCollectionView *)view).delegate;
        if (SWPPatchTouches(source) || SWPPatchTouches(delegate)) {
            [(id)view reloadData];
            reloaded++;
        }
    });
    return @{@"ok" : @YES, @"rebuilt" : @(rebuilt), @"unloaded" : @(unloaded), @"injected" : @(injected),
             @"redrawn" : @(redrawn), @"reloadedData" : @(reloaded), @"ms" : @(SWPNowMs() - start)};
}

#endif
