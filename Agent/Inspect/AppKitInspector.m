#import "Agent.h"
#if TARGET_OS_OSX

// AppKit counterpart of UIKitInspector.m: the accessibility tree, taps and snapshots of a
// macOS app, read in its own process through NSAccessibility. `ui` and `tap` cover every
// visible window of the app: a sheet, a popover and a second window are windows too.
// Frames are in points from the top-left corner of the front window, title bar included,
// as in the snapshot, which shows that window.

// AppKit answers in-process. SwiftUI does once each hosting view has accessibility on,
// which every call checks, because a rebuilt view controller can bring a new hosting view.
BOOL SWPEnableAccessibility(void) { return SWPSwiftUIEnableAccessibility(); }

// Adds `window` to `windows`, after what is attached to it and so in front of it: its
// sheet, and its child windows, such as a popover. A window that cannot become key and
// that NSApp.orderedWindows leaves out is not one a person works in, such as a tooltip.
static void addWindow(NSWindow *window, NSMutableArray<NSWindow *> *windows) {
    if (!window || SWPIsPointWindow(window) || [windows containsObject:window]) return;
    addWindow(window.attachedSheet, windows);
    for (NSWindow *child in window.childWindows.reverseObjectEnumerator) addWindow(child, windows);
    if (window.visible && window.contentView && window.alphaValue > 0 &&
        (window.canBecomeKeyWindow || [NSApp.orderedWindows containsObject:window]))
        [windows addObject:window];
}

// The app's visible windows, front to back: the key window, the main window, the windows
// that NSApp.orderedWindows has in order, and then the rest. orderedWindows alone has no
// panels, so no sheet, popover or inspector panel.
static NSArray<NSWindow *> *visibleWindows(void) {
    NSMutableArray<NSWindow *> *windows = [NSMutableArray array];
    addWindow(NSApp.keyWindow, windows);
    addWindow(NSApp.mainWindow, windows);
    for (NSWindow *window in NSApp.orderedWindows) addWindow(window, windows);
    for (NSWindow *window in NSApp.windows) addWindow(window, windows);
    return windows;
}

// Scroll, table and outline views give their children through the older attribute API.
static NSArray *accessibilityChildren(id node) {
    NSArray *children = [node respondsToSelector:@selector(accessibilityChildren)] ? [node accessibilityChildren] : nil;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if (!children.count && [node respondsToSelector:@selector(accessibilityAttributeValue:)])
        children = [node accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
#pragma clang diagnostic pop
    return [children isKindOfClass:NSArray.class] ? children : @[];
}

static NSString *text(id value) {
    if ([value isKindOfClass:NSString.class]) return value;
    if ([value isKindOfClass:NSAttributedString.class]) return [value string];
    if ([value isKindOfClass:NSNumber.class]) return [value stringValue];
    return @"";
}

static NSString *label(id element) {
    NSString *label = text([element accessibilityLabel]);
    if (!label.length && [element respondsToSelector:@selector(accessibilityTitle)]) label = text([element accessibilityTitle]);
    if (!label.length && [[element accessibilityRole] isEqualToString:NSAccessibilityStaticTextRole])
        label = text([element accessibilityValue]);  // AppKit labels carry their text as the value
    return label;
}

static NSDictionary *traitsByRole(void) {
    static NSDictionary *traits;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        traits = @{
            NSAccessibilityButtonRole : @"button", NSAccessibilityPopUpButtonRole : @"button",
            NSAccessibilityMenuButtonRole : @"button", NSAccessibilityCheckBoxRole : @"button",
            NSAccessibilityRadioButtonRole : @"button", NSAccessibilityLinkRole : @"link",
            NSAccessibilityStaticTextRole : @"text", NSAccessibilityImageRole : @"image",
            NSAccessibilityTextFieldRole : @"textField", NSAccessibilityTextAreaRole : @"textField",
            NSAccessibilitySliderRole : @"adjustable", NSAccessibilityRowRole : @"row",
            @"AXHeading" : @"header",
        };
    });
    return traits;
}

// An element a person reads or uses: one with a role from traitsByRole and a frame.
static BOOL isElement(id node) {
    if (![node respondsToSelector:@selector(accessibilityRole)] || !traitsByRole()[[node accessibilityRole]]) return NO;
    if ([node respondsToSelector:@selector(isAccessibilityHidden)] && [node isAccessibilityHidden]) return NO;
    NSRect frame = [node accessibilityFrame];  // JSON has no infinity
    return isfinite(frame.origin.x) && isfinite(frame.origin.y) && isfinite(frame.size.width) &&
           isfinite(frame.size.height) && frame.size.width > 0 && frame.size.height > 0;
}

// A table reaches its cells through its rows and through its columns, so each node is
// visited once.
static void collectElements(id node, NSMutableArray *elements, NSHashTable *seen, int depth) {
    if (depth > 80 || [seen containsObject:node]) return;
    [seen addObject:node];
    if ([node isKindOfClass:NSView.class] && ((NSView *)node).hiddenOrHasHiddenAncestor) return;
    if (isElement(node)) [elements addObject:node];
    for (id child in accessibilityChildren(node)) collectElements(child, elements, seen, depth + 1);
}

static NSArray *visibleElements(NSWindow *window) {
    NSMutableArray *elements = [NSMutableArray array];
    collectElements(window, elements, [NSHashTable weakObjectsHashTable], 0);
    return elements;
}

NSArray *SWPVisibleElements(void) {
    NSMutableArray *elements = [NSMutableArray array];
    for (NSWindow *window in visibleWindows()) [elements addObjectsFromArray:visibleElements(window)];
    return elements;
}

// The app's view at a point of the screen: the front window's that has one there.
NSView *SWPViewAt(CGPoint screenPoint) {
    for (NSWindow *window in visibleWindows())
        if (NSPointInRect(screenPoint, window.frame)) return [window.contentView hitTest:[window convertPointFromScreen:screenPoint]];
    return nil;
}

// The view under an element's center. A table cell answers through a mock element,
// which is not a view.
static NSView *viewUnder(id element, NSWindow *window) {
    if ([element isKindOfClass:NSView.class]) return element;
    NSRect frame = [element accessibilityFrame];
    NSPoint center = [window convertPointFromScreen:NSMakePoint(NSMidX(frame), NSMidY(frame))];
    return [window.contentView hitTest:center];
}

static NSDictionary *describe(id element, NSWindow *window) {
    NSMutableArray *names = [NSMutableArray arrayWithObject:traitsByRole()[[element accessibilityRole]]];
    if ([element respondsToSelector:@selector(isAccessibilityEnabled)] && ![element isAccessibilityEnabled])
        [names addObject:@"disabled"];
    if ([element respondsToSelector:@selector(isAccessibilitySelected)] && [element isAccessibilitySelected])
        [names addObject:@"selected"];
    NSRect frame = [element accessibilityFrame], outer = window.frame;  // screen points, origin at the bottom left
    double x = frame.origin.x - outer.origin.x, y = NSMaxY(outer) - NSMaxY(frame);
    NSString *value = [element respondsToSelector:@selector(accessibilityValue)] ? text([element accessibilityValue]) : @"";
    NSString *identifier = [element respondsToSelector:@selector(accessibilityIdentifier)]
        ? ([element accessibilityIdentifier] ?: @"") : @"";
    return @{
        @"label" : label(element), @"value" : value, @"identifier" : identifier, @"traits" : names,
        @"frame" : @[ @(round(x)), @(round(y)), @(round(frame.size.width)), @(round(frame.size.height)) ],
    };
}

NSDictionary *SWPDescribeElement(id element) { return describe(element, visibleWindows().firstObject); }

NSDictionary *SWPDescribeUI(void) {
    NSArray<NSWindow *> *windows = visibleWindows();
    NSMutableArray *list = [NSMutableArray array];
    for (NSWindow *window in windows)
        for (id element in visibleElements(window)) [list addObject:describe(element, windows.firstObject)];
    // Tree order can lag behind the screen, so sort top to bottom, left to right.
    [list sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSArray *fa = a[@"frame"], *fb = b[@"frame"];
        NSComparisonResult byY = [fa[1] compare:fb[1]];
        return byY != NSOrderedSame ? byY : [fa[0] compare:fb[0]];
    }];
    return @{@"ok" : @YES, @"elements" : list};
}

// NSButton presses and still returns NO, so a press of an enabled element counts.
static BOOL press(id target) {
    if (![target respondsToSelector:@selector(accessibilityPerformPress)] ||
        ([target respondsToSelector:@selector(isAccessibilityEnabled)] && ![target isAccessibilityEnabled]))
        return NO;
    [target accessibilityPerformPress];
    return YES;
}

// Presses the element whose label or identifier equals `query`, else the first whose
// label contains it, in the app's windows from front to back. A button or link is
// pressed, also when it is in a table row. Another view in a table row selects the row,
// as a click selects it.
NSDictionary *SWPTap(NSString *query) {
    NSArray<NSWindow *> *windows = visibleWindows();
    id target = nil;
    NSWindow *window = nil;
    for (int exactly = 1; exactly >= 0 && !target; exactly--)
        for (NSWindow *candidate in windows) {
            for (id element in visibleElements(candidate))
                if (SWPElementMatches(element, label(element), query, exactly)) {
                    target = element;
                    window = candidate;
                    break;
                }
            if (target) break;
        }
    if (!target) return @{@"ok" : @NO, @"error" : @"no visible element with that label or identifier"};
    NSString *trait = traitsByRole()[[target accessibilityRole]];
    BOOL done = ([trait isEqualToString:@"button"] || [trait isEqualToString:@"link"]) && press(target);
    // A view in a table or outline row selects its row, which posts the selection
    // notification as a click does. Cells answer through mock accessibility elements, so
    // the row is found through the views.
    NSView *under = done ? nil : viewUnder(target, window);
    for (NSView *view = under.superview; view && !done; view = view.superview)
        if ([view isKindOfClass:NSTableView.class]) {
            NSTableView *table = (NSTableView *)view;
            NSInteger row = [table rowForView:under];
            if (row >= 0) {
                [table selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row] byExtendingSelection:NO];
                done = YES;
            }
        }
    done = done || press(target);
    return @{@"ok" : @(done), @"element" : describe(target, windows.firstObject)};
}

// The app's frontmost visible window, rendered from its view tree at `scale`.
NSDictionary *SWPSnapshot(NSString *path, CGFloat scale, CGRect mark) {
    double start = SWPNowMs();
    NSWindow *window = visibleWindows().firstObject;
    if (!window) return @{@"ok" : @NO, @"error" : @"no visible window"};
    NSView *view = window.contentView.superview ?: window.contentView;  // the frame view, with the title bar
    NSRect bounds = view.bounds;
    NSBitmapImageRep *bitmap = [[NSBitmapImageRep alloc]
        initWithBitmapDataPlanes:NULL pixelsWide:(NSInteger)(bounds.size.width * scale)
                      pixelsHigh:(NSInteger)(bounds.size.height * scale) bitsPerSample:8 samplesPerPixel:4
                        hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    bitmap.size = bounds.size;
    [view displayIfNeeded];
    [view cacheDisplayInRect:bounds toBitmapImageRep:bitmap];
    if (!CGRectIsNull(mark)) {  // `mark` is from the top left, as in `ui`; the bitmap is from the bottom left
        [NSGraphicsContext saveGraphicsState];
        NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:bitmap];
        NSRect rect = NSMakeRect(mark.origin.x, bounds.size.height - CGRectGetMaxY(mark), mark.size.width, mark.size.height);
        NSBezierPath *frame = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(rect, -3, -3) xRadius:8 yRadius:8];
        frame.lineWidth = 3;
        [SWPPointAccent() setStroke];
        [frame stroke];
        [NSGraphicsContext restoreGraphicsState];
    }
    NSData *png = [bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    if (!png) return @{@"ok" : @NO, @"error" : @"cannot render the window"};  // a window of no size
    NSArray *size = @[ @(bitmap.pixelsWide), @(bitmap.pixelsHigh) ];
    if (!path) return @{@"ok" : @YES, @"png" : [png base64EncodedStringWithOptions:0], @"ms" : @(SWPNowMs() - start), @"size" : size};
    if (![png writeToFile:path atomically:YES]) return @{@"ok" : @NO, @"error" : @"cannot write the PNG file"};
    return @{@"ok" : @YES, @"path" : path, @"ms" : @(SWPNowMs() - start), @"size" : size};
}

#endif
