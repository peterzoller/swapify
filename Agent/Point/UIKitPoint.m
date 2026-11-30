#import "Agent.h"
#if !TARGET_OS_OSX

// The point-and-ask overlay in UIKit. It is a window of its own above the app's windows,
// which takes no touch outside its controls, so the app works as before. Its button shows
// while `swapify listen` asks for requests (Point.m). A tap on it starts pointing: the
// element under the finger is framed, and lifting the finger picks it. A text field asks
// what should change, and the keyboard's dictation works in it. Then a banner shows what
// the agent on the Mac does, while the app changes under it with each reload. The
// inspector and the snapshot leave this window out.

@interface SWPPointWindow : UIWindow
@property (nonatomic) BOOL capturing;  // pointing or asking: every touch is the overlay's
@end

@implementation SWPPointWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return hit == self.rootViewController.view && !self.capturing ? nil : hit;
}
@end

BOOL SWPIsPointWindow(id window) { return [window isKindOfClass:SWPPointWindow.class]; }

// A capsule of the system material around `content`: Liquid Glass from iOS 26 on.
static UIVisualEffectView *capsule(UIView *content, CGFloat height) {
    UIVisualEffect *effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterial];
    if (@available(iOS 26.0, *)) effect = [UIGlassEffect effectWithStyle:UIGlassEffectStyleRegular];
    UIVisualEffectView *view = [[UIVisualEffectView alloc] initWithEffect:effect];
    view.translatesAutoresizingMaskIntoConstraints = NO;
    if (@available(iOS 26.0, *)) {
        view.cornerConfiguration = [UICornerConfiguration capsuleConfiguration];
    } else {
        view.layer.cornerRadius = height / 2;
        view.clipsToBounds = YES;
    }
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [view.contentView addSubview:content];
    [NSLayoutConstraint activateConstraints:@[
        [view.heightAnchor constraintGreaterThanOrEqualToConstant:height],
        [content.leadingAnchor constraintEqualToAnchor:view.contentView.leadingAnchor constant:height * 0.4],
        [content.trailingAnchor constraintEqualToAnchor:view.contentView.trailingAnchor constant:-height * 0.3],
        [content.topAnchor constraintEqualToAnchor:view.contentView.topAnchor constant:6],
        [content.bottomAnchor constraintEqualToAnchor:view.contentView.bottomAnchor constant:-6],
    ]];
    return view;
}

// The app's own root view controller, which keeps deciding the status bar and the orientations.
static UIViewController *appRoot(UIWindow *overlay) {
    for (UIWindow *window in overlay.windowScene.windows)
        if (!SWPIsPointWindow(window) && window.rootViewController) return window.rootViewController;
    return nil;
}

@interface SWPPointController : UIViewController <UITextFieldDelegate>
- (void)update;
@end

@implementation SWPPointController {
    UIButton *button;
    UIView *highlight;
    UIVisualEffectView *banner, *bar;
    UIActivityIndicatorView *spinner;
    UIImageView *icon;
    UILabel *label;
    UITextField *field;
    NSArray *elements;     // the app's visible elements, read when a touch starts
    id target;             // the element under the finger, or nil for the whole screen
    CGPoint touched;       // where the finger is, in screen points
    NSDictionary *choice;  // the element picked, the classes around it, and the screenshot
    UIWindow *appKey;      // the app's key window, while the text field has the keyboard
    NSString *shown;       // what the views show, so they change only when that changes
    BOOL pointing, asking, placed;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    UIColor *accent = SWPPointAccent();

    highlight = [UIView new];
    highlight.userInteractionEnabled = NO;
    highlight.hidden = YES;
    highlight.layer.borderColor = accent.CGColor;
    highlight.layer.borderWidth = 2.5;
    highlight.layer.cornerRadius = 8;
    highlight.layer.cornerCurve = kCACornerCurveContinuous;
    highlight.backgroundColor = [accent colorWithAlphaComponent:0.12];
    [self.view addSubview:highlight];

    // The banner: what to do while pointing, then how the request goes.
    spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    icon = [UIImageView new];
    icon.tintColor = accent;
    label = [UILabel new];
    label.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    label.numberOfLines = 2;
    for (UIView *view in @[ spinner, icon ]) {  // the text wraps; the symbols keep their size
        [view setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        [view setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    }
    UIStackView *status = [[UIStackView alloc] initWithArrangedSubviews:@[ spinner, icon, label ]];
    status.spacing = 8;
    status.alignment = UIStackViewAlignmentCenter;
    banner = capsule(status, 44);
    banner.hidden = YES;
    [banner addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(tapBanner)]];
    [self.view addSubview:banner];

    // The question, above the keyboard.
    field = [UITextField new];
    field.placeholder = @"What should change?";
    field.font = [UIFont systemFontOfSize:17];
    field.returnKeyType = UIReturnKeySend;
    field.enablesReturnKeyAutomatically = YES;
    field.delegate = self;
    UIImageSymbolConfiguration *large = [UIImageSymbolConfiguration configurationWithPointSize:30];
    UIButton *send = [UIButton systemButtonWithImage:[UIImage systemImageNamed:@"arrow.up.circle.fill" withConfiguration:large]
                                              target:self action:@selector(send)];
    send.tintColor = accent;
    send.accessibilityLabel = @"Send";
    UIButton *cancel = [UIButton systemButtonWithImage:[UIImage systemImageNamed:@"xmark"] target:self action:@selector(stop)];
    cancel.tintColor = UIColor.secondaryLabelColor;
    cancel.accessibilityLabel = @"Cancel";
    for (UIView *view in @[ cancel, send ]) {  // the field takes the width that is left
        [view setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        [view setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    }
    UIStackView *question = [[UIStackView alloc] initWithArrangedSubviews:@[ cancel, field, send ]];
    question.spacing = 8;
    question.alignment = UIStackViewAlignmentCenter;
    bar = capsule(question, 54);
    bar.hidden = YES;
    [self.view addSubview:bar];

    // The button, which the person can drag out of the way.
    UIButtonConfiguration *look = [UIButtonConfiguration filledButtonConfiguration];
    if (@available(iOS 26.0, *)) look = [UIButtonConfiguration prominentGlassButtonConfiguration];
    look.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    look.baseBackgroundColor = accent;
    look.baseForegroundColor = UIColor.whiteColor;
    look.preferredSymbolConfigurationForImage = [UIImageSymbolConfiguration configurationWithPointSize:19
                                                                                               weight:UIImageSymbolWeightSemibold];
    look.image = [UIImage systemImageNamed:@"hand.point.up.left.fill"];
    button = [UIButton buttonWithConfiguration:look primaryAction:nil];
    button.tintColor = accent;
    button.frame = CGRectMake(0, 0, 54, 54);
    button.accessibilityLabel = @"Point at the app";
    [button addTarget:self action:@selector(tapButton) forControlEvents:UIControlEventPrimaryActionTriggered];
    [button addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(drag:)]];
    [self.view addSubview:button];

    // The banner floats above the button, out of the way of the app's bars.
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    NSLayoutConstraint *aboveButton = [banner.bottomAnchor constraintEqualToAnchor:button.topAnchor constant:-12];
    aboveButton.priority = UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        aboveButton,
        [banner.topAnchor constraintGreaterThanOrEqualToAnchor:safe.topAnchor constant:8],
        [banner.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [banner.widthAnchor constraintLessThanOrEqualToAnchor:safe.widthAnchor constant:-32],
        [bar.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:12],
        [bar.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-12],
        [bar.bottomAnchor constraintEqualToAnchor:self.view.keyboardLayoutGuide.topAnchor constant:-10],
    ]];
}

// The button starts at the bottom right, and stays inside the safe area.
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect area = UIEdgeInsetsInsetRect(self.view.bounds, self.view.safeAreaInsets);
    if (CGRectIsEmpty(area)) return;
    if (!placed) button.center = CGPointMake(CGRectGetMaxX(area) - 43, CGRectGetMaxY(area) - 43);
    placed = YES;
    button.center = CGPointMake(MIN(MAX(button.center.x, CGRectGetMinX(area) + 27), CGRectGetMaxX(area) - 27),
                                MIN(MAX(button.center.y, CGRectGetMinY(area) + 27), CGRectGetMaxY(area) - 27));
}

- (void)drag:(UIPanGestureRecognizer *)pan {
    CGPoint move = [pan translationInView:self.view];
    button.center = CGPointMake(button.center.x + move.x, button.center.y + move.y);
    [pan setTranslation:CGPointZero inView:self.view];
    if (pan.state == UIGestureRecognizerStateEnded) [self.view setNeedsLayout];
}

- (UIViewController *)childViewControllerForStatusBarStyle { return appRoot(self.view.window); }
- (UIViewController *)childViewControllerForStatusBarHidden { return appRoot(self.view.window); }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    UIViewController *root = appRoot(self.view.window);
    return root ? root.supportedInterfaceOrientations : UIInterfaceOrientationMaskAll;
}

- (void)tapButton {
    if (pointing || asking) return [self stop];
    NSString *state = SWPPointState();
    if ([state isEqualToString:@"sent"]) return SWPPointCancel();
    if ([state isEqualToString:@"working"]) return;
    SWPPointDismiss();
    SWPEnableAccessibility();  // SwiftUI builds its elements from now on
    elements = nil;
    pointing = YES;
    [self update];
}

- (void)tapBanner { SWPPointDismiss(); }

// Ends pointing and asking, and gives the keyboard back to the app.
- (void)stop {
    pointing = asking = NO;
    choice = nil;
    target = nil;
    [field resignFirstResponder];
    field.text = @"";
    [appKey makeKeyWindow];
    appKey = nil;
    [self update];
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!pointing && !asking) return [super touchesBegan:touches withEvent:event];
    if (asking) {  // a touch outside the question picks again
        [field resignFirstResponder];
        asking = NO;
        pointing = YES;
        [self update];
    }
    elements = SWPVisibleElements();
    [self track:touches.anyObject];
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!pointing) return [super touchesMoved:touches withEvent:event];
    [self track:touches.anyObject];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!pointing) return [super touchesEnded:touches withEvent:event];
    [self track:touches.anyObject];
    [self pick];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!pointing) return [super touchesCancelled:touches withEvent:event];
    highlight.hidden = YES;
}

// Frames the element under the finger, or the whole screen where there is none.
- (void)track:(UITouch *)touch {
    id<UICoordinateSpace> screen = self.view.window.screen.coordinateSpace;
    touched = [self.view convertPoint:[touch locationInView:self.view] toCoordinateSpace:screen];
    target = SWPPointElementAt(elements, touched);
    CGRect frame = target ? CGRectInset([self.view convertRect:[target accessibilityFrame] fromCoordinateSpace:screen], -3, -3)
                          : CGRectInset(self.view.bounds, 3, 3);
    if (highlight.hidden) {
        highlight.frame = frame;
        highlight.hidden = NO;
        return;
    }
    [UIView animateWithDuration:0.12 delay:0
                        options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionCurveEaseOut
                     animations:^{ self->highlight.frame = frame; } completion:nil];
}

// The element under the finger is the one: its description, the code around it and a
// screenshot that frames it, taken now, before the keyboard covers the screen.
- (void)pick {
    pointing = NO;
    asking = YES;
    NSDictionary *element = target ? SWPDescribeElement(target) : nil;
    NSDictionary *shot = SWPSnapshot(nil, 1, target ? [target accessibilityFrame] : CGRectNull);
    choice = @{
        @"element" : element ?: NSNull.null,
        @"classes" : SWPPointClasses(SWPViewAt(touched)),
        @"png" : shot[@"png"] ?: @"",
    };
    for (UIWindow *window in self.view.window.windowScene.windows)
        if (window.isKeyWindow && !SWPIsPointWindow(window)) appKey = window;
    [self.view.window makeKeyWindow];
    [self update];
    [field becomeFirstResponder];
}

- (void)send {
    NSString *text = [field.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!text.length || !choice) return;
    NSMutableDictionary *request = [choice mutableCopy];
    request[@"text"] = text;
    [self stop];
    SWPPointSubmit(request);
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [self send];
    return NO;
}

- (void)fade:(UIView *)view in:(BOOL)visible {
    if (visible && view.hidden) {
        view.alpha = 0;
        view.transform = CGAffineTransformMakeScale(0.94, 0.94);
        view.hidden = NO;
    }
    [UIView animateWithDuration:0.2 delay:0
                        options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionCurveEaseOut
                     animations:^{
                         view.alpha = visible;
                         view.transform = CGAffineTransformIdentity;
                     }
                     completion:^(BOOL finished) {
                         if (view.alpha == 0) view.hidden = YES;
                     }];
}

- (void)update {
    NSString *state = SWPPointState(), *message = SWPPointMessage();
    BOOL listening = SWPPointListening();
    NSString *now = [NSString stringWithFormat:@"%d%d%d %@ %@", listening, pointing, asking, state, message];
    if ([now isEqualToString:shown]) return;
    shown = now;

    SWPPointWindow *window = (SWPPointWindow *)self.view.window;
    window.hidden = !(listening || pointing || asking || state.length);
    window.capturing = pointing || asking;
    self.view.backgroundColor = pointing ? [UIColor colorWithWhite:0 alpha:0.06] : UIColor.clearColor;
    if (!pointing && !asking) highlight.hidden = YES;

    BOOL cancels = pointing || asking || [state isEqualToString:@"sent"];
    UIButtonConfiguration *look = button.configuration;
    look.image = [UIImage systemImageNamed:cancels ? @"xmark" : @"hand.point.up.left.fill"];
    button.configuration = look;
    button.accessibilityLabel = cancels ? @"Cancel" : @"Point at the app";
    button.hidden = asking;  // the question has its own cancel, and the button would cover it

    NSString *text = nil, *symbol = nil;
    if (pointing) text = @"Tap what should change";
    else if (!asking && state.length) text = message;
    if ([state isEqualToString:@"done"]) symbol = @"checkmark.circle.fill";
    if ([state isEqualToString:@"failed"]) symbol = @"exclamationmark.triangle.fill";
    BOOL spins = !pointing && !asking && ([state isEqualToString:@"sent"] || [state isEqualToString:@"working"]);
    label.text = text;
    spinner.hidden = !spins;
    spins ? [spinner startAnimating] : [spinner stopAnimating];
    icon.image = symbol ? [UIImage systemImageNamed:symbol] : nil;
    icon.hidden = !symbol || pointing || asking;
    [self fade:banner in:text.length > 0];
    [self fade:bar in:asking];

    // A result stays a few seconds; a failure longer, to be read.
    if (symbol) {
        int64_t seconds = [state isEqualToString:@"done"] ? 4 : 10;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, seconds * (int64_t)NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            if ([self->shown isEqualToString:now]) SWPPointDismiss();
        });
    }
}

@end

static SWPPointWindow *overlay;

void SWPPointUpdateUI(void) {
    if (!overlay) {
        if (!SWPPointListening() && !SWPPointState().length) return;
        UIWindowScene *active = nil;
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes)
            if ([scene isKindOfClass:UIWindowScene.class] && scene.activationState == UISceneActivationStateForegroundActive)
                active = (UIWindowScene *)scene;
        if (!active) return;  // the next update creates it
        overlay = [[SWPPointWindow alloc] initWithWindowScene:active];
        overlay.windowLevel = UIWindowLevelAlert + 1;
        overlay.rootViewController = [SWPPointController new];
        overlay.hidden = NO;
    }
    [(SWPPointController *)overlay.rootViewController update];
}

#endif
