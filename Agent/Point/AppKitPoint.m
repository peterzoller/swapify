#import "Agent.h"
#if TARGET_OS_OSX

// The point-and-ask overlay in AppKit, in panels of its own that are child windows of the
// app's main window, so they move with it. A round button at the window's bottom right
// shows while `swapify listen` asks for requests (Point.m), with the status of a request
// beside it. A click on it starts pointing: a clear panel over the window's content, which
// leaves the title bar to the window, frames the element under the mouse, and a click
// picks it. The app's window keeps the keyboard until a text field asks what should
// change: Return sends, Esc cancels. The inspector and the snapshot leave these panels out.

@interface SWPPointPanel : NSPanel
@end

@implementation SWPPointPanel
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

BOOL SWPIsPointWindow(id window) { return [window isKindOfClass:SWPPointPanel.class]; }

// The first click on a panel of an inactive app presses the button, not only the panel.
@interface SWPPointButton : NSButton
@end

@implementation SWPPointButton
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
@end

static SWPPointPanel *makePanel(void) {
    SWPPointPanel *panel = [[SWPPointPanel alloc] initWithContentRect:NSMakeRect(0, 0, 40, 40)
                                                            styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                              backing:NSBackingStoreBuffered
                                                                defer:NO];
    panel.opaque = NO;
    panel.backgroundColor = NSColor.clearColor;
    panel.hasShadow = NO;
    panel.releasedWhenClosed = NO;
    panel.excludedFromWindowsMenu = YES;
    panel.hidesOnDeactivate = NO;
    return panel;
}

static NSImage *symbol(NSString *name, CGFloat size) {
    NSImage *image = [NSImage imageWithSystemSymbolName:name accessibilityDescription:nil];
    return [image imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPointSize:size weight:NSFontWeightSemibold]];
}

// A row with `views`, which leaves room around them and centers them vertically.
static NSStackView *row(NSArray<NSView *> *views, CGFloat side) {
    NSStackView *stack = [NSStackView stackViewWithViews:views];
    stack.spacing = 7;
    stack.alignment = NSLayoutAttributeCenterY;
    stack.edgeInsets = NSEdgeInsetsMake(0, side, 0, side);
    return stack;
}

// A rounded view of the system material that holds `content` over its bounds: Liquid Glass
// from macOS 26 on. `tint` colors it.
static NSView *material(NSView *content, CGFloat radius, NSColor *tint) {
    content.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    if (@available(macOS 26.0, *)) {
        NSGlassEffectView *glass = [NSGlassEffectView new];
        glass.cornerRadius = radius;
        glass.tintColor = tint;
        glass.contentView = content;
        return glass;
    }
    NSVisualEffectView *view = [NSVisualEffectView new];
    view.material = NSVisualEffectMaterialHUDWindow;
    view.state = NSVisualEffectStateActive;
    view.wantsLayer = YES;
    view.layer.cornerRadius = radius;
    view.layer.masksToBounds = YES;
    if (tint) {
        content.wantsLayer = YES;
        content.layer.backgroundColor = tint.CGColor;
    }
    [view addSubview:content];
    return view;
}

// The app's window for the overlay: the main window, or the front one that could be.
static NSWindow *appWindow(void) {
    NSWindow *main = NSApp.mainWindow;
    if (main.visible && !SWPIsPointWindow(main)) return main;
    for (NSWindow *window in NSApp.orderedWindows)
        if (window.visible && !SWPIsPointWindow(window) && window.canBecomeMainWindow) return window;
    return nil;
}

@interface SWPPointOverlay : NSObject
- (void)update;
- (void)track;
- (void)clicked;
- (void)stop;
@end

// Covers the app's window while pointing and asking.
@interface SWPPointCaptureView : NSView
@property (nonatomic, weak) SWPPointOverlay *overlay;
@end

@implementation SWPPointCaptureView {
    NSTrackingArea *tracking;
}
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (tracking) [self removeTrackingArea:tracking];
    tracking = [[NSTrackingArea alloc] initWithRect:NSZeroRect
                                            options:NSTrackingMouseMoved | NSTrackingActiveAlways | NSTrackingInVisibleRect
                                              owner:self
                                           userInfo:nil];
    [self addTrackingArea:tracking];
}
- (void)mouseMoved:(NSEvent *)event { [self.overlay track]; }
- (void)mouseDown:(NSEvent *)event { [self.overlay clicked]; }
@end

@implementation SWPPointOverlay {
    SWPPointPanel *dock, *capture;
    NSView *statusView, *buttonView, *highlight, *hintView, *barView;
    NSStackView *statusRow, *hintRow;
    NSProgressIndicator *spinner;
    NSImageView *icon;
    NSTextField *label, *field;
    SWPPointButton *button;
    id escape;             // the key monitor that cancels with Esc, while pointing or asking
    NSArray *elements;     // the app's visible elements in the window, read once a second
    double collectedAt;
    id target;             // the element under the mouse, or nil for the whole window
    NSPoint point;         // the mouse, in screen coordinates
    NSDictionary *choice;  // the element picked, the classes around it, and the screenshot
    NSString *shown;       // what the views show, so they change only when that changes
    BOOL pointing, asking;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    NSColor *accent = SWPPointAccent();

    // The dock: the status, and the button.
    dock = makePanel();
    dock.becomesKeyOnlyIfNeeded = YES;
    dock.contentView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 40, 40)];
    button = [SWPPointButton buttonWithImage:symbol(@"hand.point.up.left.fill", 15) target:self action:@selector(tapButton)];
    button.bordered = NO;
    button.contentTintColor = NSColor.whiteColor;
    button.frame = NSMakeRect(0, 0, 40, 40);
    button.wantsLayer = YES;  // the glass's tint is too faint for the one control of the overlay
    button.layer.backgroundColor = accent.CGColor;
    button.layer.cornerRadius = 20;
    [button setAccessibilityLabel:@"Point at the app"];
    buttonView = material(button, 20, accent);
    [dock.contentView addSubview:buttonView];
    spinner = [NSProgressIndicator new];
    spinner.style = NSProgressIndicatorStyleSpinning;
    spinner.controlSize = NSControlSizeSmall;
    icon = [NSImageView new];
    icon.contentTintColor = accent;
    label = [NSTextField labelWithString:@""];
    label.font = [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold];
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    statusRow = row(@[ spinner, icon, label ], 12);
    statusView = material(statusRow, 17, nil);
    statusView.hidden = YES;
    [statusView addGestureRecognizer:[[NSClickGestureRecognizer alloc] initWithTarget:self action:@selector(tapStatus)]];
    [dock.contentView addSubview:statusView];

    // The capture panel: the frame, what to do, and the question.
    capture = makePanel();
    capture.title = @"swapify";
    capture.acceptsMouseMovedEvents = YES;
    SWPPointCaptureView *view = [SWPPointCaptureView new];
    view.overlay = self;
    capture.contentView = view;
    highlight = [NSView new];
    highlight.wantsLayer = YES;
    highlight.layer.borderColor = accent.CGColor;
    highlight.layer.borderWidth = 2.5;
    highlight.layer.cornerRadius = 7;
    highlight.layer.backgroundColor = [accent colorWithAlphaComponent:0.12].CGColor;
    highlight.hidden = YES;
    [view addSubview:highlight];
    NSTextField *hint = [NSTextField labelWithString:@"Click what should change. Esc cancels."];
    hint.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
    hintRow = row(@[ hint ], 16);
    hintView = material(hintRow, 16, nil);
    [view addSubview:hintView];
    field = [NSTextField textFieldWithString:@""];
    field.placeholderString = @"What should change? Return sends.";
    field.font = [NSFont systemFontOfSize:15];
    field.bezeled = NO;
    field.drawsBackground = NO;
    field.focusRingType = NSFocusRingTypeNone;
    field.target = self;
    field.action = @selector(send);
    [field setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    barView = material(row(@[ field ], 18), 22, nil);
    [view addSubview:barView];

    [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidResizeNotification object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification *note) {
                                                    if (note.object == self->dock.parentWindow) [self layout];
                                                }];
    return self;
}

- (void)layout {
    NSWindow *parent = dock.parentWindow;
    if (!parent) return;
    // The dock, at the window's bottom right.
    CGFloat statusWidth = statusView.hidden ? 0 : MIN(statusRow.fittingSize.width, 380);
    if (statusWidth) statusView.frame = NSMakeRect(0, 3, statusWidth, 34);
    CGFloat left = statusWidth ? statusWidth + 8 : 0;
    buttonView.frame = NSMakeRect(left, 0, 40, 40);
    [dock setFrame:NSMakeRect(NSMaxX(parent.frame) - left - 40 - 16, NSMinY(parent.frame) + 16, left + 40, 40) display:YES];
    // The capture panel, over the window's content.
    if (!pointing && !asking) return;
    [capture setFrame:[parent convertRectToScreen:parent.contentLayoutRect] display:NO];
    NSRect bounds = capture.contentView.bounds;
    CGFloat hintWidth = hintRow.fittingSize.width;
    hintView.frame = NSMakeRect(round(NSMidX(bounds) - hintWidth / 2), NSMaxY(bounds) - 12 - 32, hintWidth, 32);
    hintView.hidden = !pointing;
    CGFloat barWidth = MIN(520, bounds.size.width - 128);  // clear of the dock at the bottom right
    barView.frame = NSMakeRect(round(NSMidX(bounds) - barWidth / 2), 20, barWidth, 44);
    barView.hidden = !asking;
}

- (void)tapButton {
    if (pointing || asking) return [self stop];
    NSString *state = SWPPointState();
    if ([state isEqualToString:@"sent"]) return SWPPointCancel();
    if ([state isEqualToString:@"working"]) return;
    SWPPointDismiss();
    NSWindow *parent = dock.parentWindow ?: appWindow();
    if (!parent) return;
    SWPEnableAccessibility();  // SwiftUI builds its elements from now on
    elements = nil;
    pointing = YES;
    [parent addChildWindow:capture ordered:NSWindowAbove];
    [parent removeChildWindow:dock];  // back on top, so that its button cancels
    [parent addChildWindow:dock ordered:NSWindowAbove];
    [self layout];
    escape = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *event) {
        if (event.keyCode != 53) return event;  // Esc
        [self stop];
        return nil;
    }];
    [self update];
    [self track];
}

- (void)tapStatus { SWPPointDismiss(); }

// Ends pointing and asking, and gives the keys back to the app's window.
- (void)stop {
    NSWindow *parent = capture.parentWindow;
    pointing = asking = NO;
    choice = nil;
    target = nil;
    field.stringValue = @"";
    highlight.hidden = YES;
    if (escape) [NSEvent removeMonitor:escape];
    escape = nil;
    BOOL hadKeys = capture.keyWindow;
    [parent removeChildWindow:capture];
    [capture orderOut:nil];
    if (hadKeys) [parent makeKeyWindow];
    [self update];
}

// Frames the element under the mouse, or the whole window where there is none.
- (void)track {
    if (!pointing) return;
    point = NSEvent.mouseLocation;
    if (!elements || SWPNowMs() - collectedAt > 1000) {
        NSMutableArray *inWindow = [NSMutableArray array];
        for (id element in SWPVisibleElements()) {
            NSRect frame = [element accessibilityFrame];
            if (NSPointInRect(NSMakePoint(NSMidX(frame), NSMidY(frame)), capture.frame)) [inWindow addObject:element];
        }
        elements = inWindow;
        collectedAt = SWPNowMs();
    }
    target = SWPPointElementAt(elements, point);
    NSRect frame = target ? NSInsetRect([capture convertRectFromScreen:[target accessibilityFrame]], -3, -3)
                          : NSInsetRect(capture.contentView.bounds, 3, 3);
    if (highlight.hidden) {
        highlight.frame = frame;
        highlight.hidden = NO;
        return;
    }
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
        context.duration = 0.1;
        self->highlight.animator.frame = frame;
    }];
}

- (void)clicked {
    if (asking) {  // a click outside the question picks again
        asking = NO;
        pointing = YES;
        [self layout];
        [self update];
    }
    [self track];
    [self pick];
}

// The element under the mouse is the one: its description, the code around it, and a
// screenshot that frames it.
- (void)pick {
    if (!pointing) return;
    pointing = NO;
    asking = YES;
    NSDictionary *element = target ? SWPDescribeElement(target) : nil;
    NSArray *frame = element[@"frame"];
    CGRect mark = frame.count == 4 ? CGRectMake([frame[0] doubleValue], [frame[1] doubleValue], [frame[2] doubleValue],
                                                [frame[3] doubleValue])
                                   : CGRectNull;
    NSDictionary *shot = SWPSnapshot(nil, 1, mark);
    choice = @{
        @"element" : element ?: NSNull.null,
        @"classes" : SWPPointClasses(SWPViewAt(point)),
        @"png" : shot[@"png"] ?: @"",
    };
    [self layout];
    [self update];
    [capture makeKeyAndOrderFront:nil];  // the question takes the keyboard
    [capture makeFirstResponder:field];
}

- (void)send {
    NSString *text = [field.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!text.length || !choice) return;
    NSMutableDictionary *request = [choice mutableCopy];
    request[@"text"] = text;
    [self stop];
    SWPPointSubmit(request);
}

- (void)update {
    NSString *state = SWPPointState(), *message = SWPPointMessage();
    BOOL listening = SWPPointListening();
    NSWindow *parent = pointing || asking ? capture.parentWindow : appWindow();
    if (!parent || !(listening || pointing || asking || state.length)) {
        [dock.parentWindow removeChildWindow:dock];
        [dock orderOut:nil];
        shown = nil;
        return;
    }
    if (dock.parentWindow != parent) {
        [dock.parentWindow removeChildWindow:dock];
        [parent addChildWindow:dock ordered:NSWindowAbove];
        shown = nil;
    }
    NSString *now = [NSString stringWithFormat:@"%d%d%d %@ %@", listening, pointing, asking, state, message];
    if ([now isEqualToString:shown]) return;
    shown = now;

    BOOL cancels = pointing || asking || [state isEqualToString:@"sent"];
    button.image = symbol(cancels ? @"xmark" : @"hand.point.up.left.fill", 15);
    [button setAccessibilityLabel:cancels ? @"Cancel" : @"Point at the app"];

    NSString *symbolName = [state isEqualToString:@"done"] ? @"checkmark.circle.fill"
                         : [state isEqualToString:@"failed"] ? @"exclamationmark.triangle.fill" : nil;
    BOOL spins = [state isEqualToString:@"sent"] || [state isEqualToString:@"working"];
    label.stringValue = message;
    spinner.hidden = !spins;
    spins ? [spinner startAnimation:nil] : [spinner stopAnimation:nil];
    icon.image = symbolName ? symbol(symbolName, 13) : nil;
    icon.hidden = !symbolName;
    statusView.hidden = pointing || asking || !state.length;
    [self layout];

    // A result stays a few seconds; a failure longer, to be read.
    if (symbolName) {
        int64_t seconds = [state isEqualToString:@"done"] ? 4 : 10;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, seconds * (int64_t)NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            if ([self->shown isEqualToString:now]) SWPPointDismiss();
        });
    }
}

@end

static SWPPointOverlay *overlay;

void SWPPointUpdateUI(void) {
    if (!overlay) {
        if (!SWPPointListening() && !SWPPointState().length) return;
        overlay = [SWPPointOverlay new];
    }
    [overlay update];
}

#endif
