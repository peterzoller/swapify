#import "Agent.h"
#if !TARGET_OS_OSX

// UIKit keeps nothing that could be evaluated again: a screen is what its view
// controller's loadView and viewDidLoad built, with the code of that moment. So after a
// reload, every view controller that the patch touches (TouchedViewControllers.m) builds
// its view again:
//
//   - On screen, in place: the view is unloaded and loaded again through the view
//     controller's own loadView (a nib or storyboard too) and viewDidLoad. The new view
//     takes the old one's place, frame and the constraints that pinned it, and
//     viewWillAppear and viewDidAppear run again.
//   - Loaded but off screen, deeper in a navigation stack or another tab: the view is
//     unloaded, and UIKit loads it with the new code when it shows it again.
//   - In a push, pop or presentation: rebuilt when the transition completes.
//
// The view controller object stays, so its properties, its place in the navigation
// stack and the app's data are kept. Views of patched classes get setNeedsLayout and
// setNeedsDisplay, and table and collection views whose data source or delegate is
// patched reload their data. See docs/architecture.md.

// System containers own their children's views; rebuilding one would lose its stack.
BOOL SWPIsContainer(UIViewController *vc) {
    return [vc isKindOfClass:UINavigationController.class] || [vc isKindOfClass:UITabBarController.class] ||
           [vc isKindOfClass:UISplitViewController.class] || [vc isKindOfClass:UIPageViewController.class];
}

NSArray<UIViewController *> *SWPPresentedViewControllers(UIViewController *vc) {
    return vc.presentedViewController ? @[ vc.presentedViewController ] : @[];
}

static NSArray<UIWindow *> *windows(void) {
    NSMutableArray *result = [NSMutableArray array];
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes)
        if ([scene isKindOfClass:UIWindowScene.class]) [result addObjectsFromArray:((UIWindowScene *)scene).windows];
    return result;
}

// A window is a view, and the root of its views.
NSArray<UIView *> *SWPWindowRoots(void) { return windows(); }

NSArray<UIViewController *> *SWPRootViewControllers(void) {
    NSMutableArray *result = [NSMutableArray array];
    for (UIWindow *window in windows())
        if (window.rootViewController) [result addObject:window.rootViewController];
    return result;
}

// A constraint the app made, which pins the view. UIKit makes its own for autoresizing and
// for a container's layout (`UIView-Encapsulated-Layout-…`); those come back by themselves.
static BOOL pinsView(NSLayoutConstraint *c, UIView *view) {
    if (c.class != NSLayoutConstraint.class || [c.identifier hasPrefix:@"UIView-Encapsulated-Layout"] ||
        [c.identifier hasPrefix:@"_UI"])
        return NO;
    for (id item in @[ c.firstItem ?: NSNull.null, c.secondItem ?: NSNull.null ])
        if ([item isKindOfClass:UILayoutGuide.class] && ((UILayoutGuide *)item).owningView == view) return NO;
    return c.firstItem == view || c.secondItem == view;
}

// Child view controllers whose views leave with `vc`'s view. viewDidLoad adds them again.
static void releaseChildren(UIViewController *vc) {
    for (UIViewController *child in [vc.childViewControllers copy])
        if ([child.viewIfLoaded isDescendantOfView:vc.viewIfLoaded]) {
            [child willMoveToParentViewController:nil];
            [child removeFromParentViewController];
        }
}

// Builds `vc`'s view again in place. Returns NO if the view has no place to go back to.
static BOOL rebuild(UIViewController *vc) {
    UIView *old = vc.viewIfLoaded, *parent = old.superview;
    if (!old || !parent) return NO;
    NSUInteger index = [parent.subviews indexOfObject:old];
    // Constraints outside the view that pin it, and its own size constraints.
    NSMutableArray<NSLayoutConstraint *> *pins = [NSMutableArray array];
    for (UIView *v = parent; v; v = v.superview)
        for (NSLayoutConstraint *c in v.constraints)
            if (pinsView(c, old)) [pins addObject:c];
    for (NSLayoutConstraint *c in old.constraints)
        if (c.secondItem == nil && pinsView(c, old)) [pins addObject:c];
    releaseChildren(vc);
    CGRect frame = old.frame;
    UIViewAutoresizing mask = old.autoresizingMask;
    BOOL autoresizing = old.translatesAutoresizingMaskIntoConstraints;

    // The view leaves the screen and comes back: what viewWillAppear started, such as an
    // observer or a timer, stops first, or each reload would start one more.
    [vc viewWillDisappear:NO];
    [vc viewDidDisappear:NO];
    vc.view = nil;
    [vc loadViewIfNeeded];
    UIView *fresh = vc.view;
    fresh.translatesAutoresizingMaskIntoConstraints = autoresizing;
    fresh.autoresizingMask = mask;
    fresh.frame = frame;
    [parent insertSubview:fresh atIndex:MIN(index, parent.subviews.count)];
    [old removeFromSuperview];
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
    [vc viewWillAppear:NO];
    [fresh layoutIfNeeded];
    [vc viewDidAppear:NO];
    return YES;
}

NSDictionary *SWPRefreshViewControllers(void) {
    double start = SWPNowMs();
    __block int rebuilt = 0, unloaded = 0, deferred = 0, redrawn = 0, reloaded = 0;
    if (!SWPPatchHasClasses()) return @{@"ok" : @YES, @"rebuilt" : @0, @"ms" : @(SWPNowMs() - start)};

    int injected = SWPVisitTouchedViewControllers(^(UIViewController *vc) {
        if (vc.transitionCoordinator) {
            // Mid push, pop or presentation the view is between places: rebuild it once there.
            [vc.transitionCoordinator animateAlongsideTransition:nil completion:^(id context) {
                if (vc.viewIfLoaded.window) rebuild(vc);
            }];
            deferred++;
        } else if (vc.viewIfLoaded.window) {
            if (rebuild(vc)) rebuilt++;
        } else if (vc.isViewLoaded && !vc.view.superview) {
            releaseChildren(vc);
            vc.view = nil;  // UIKit loads it with the new code when it shows it again
            unloaded++;
        }
    });

    // Views of patched classes lay out and draw again, and patched data sources reload.
    SWPWalkWindows(^(UIView *view) {
        if (SWPPatchTouches(view)) {
            [view setNeedsLayout];
            [view setNeedsDisplay];
            redrawn++;
        }
        id source = nil, delegate = nil;
        if ([view isKindOfClass:UITableView.class]) source = ((UITableView *)view).dataSource, delegate = ((UITableView *)view).delegate;
        if ([view isKindOfClass:UICollectionView.class]) source = ((UICollectionView *)view).dataSource, delegate = ((UICollectionView *)view).delegate;
        if (SWPPatchTouches(source) || SWPPatchTouches(delegate)) {
            [(id)view reloadData];
            reloaded++;
        }
    });
    return @{@"ok" : @YES, @"rebuilt" : @(rebuilt), @"unloaded" : @(unloaded), @"deferred" : @(deferred), @"injected" : @(injected),
             @"redrawn" : @(redrawn), @"reloadedData" : @(reloaded), @"ms" : @(SWPNowMs() - start)};
}

#endif
