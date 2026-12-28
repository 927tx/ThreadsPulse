#import "TPGlass.h"
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import "TPGlassView.h"
#import "TPLog.h"
#import "TPPrefs.h"
#import "TPTabLens.h"

BOOL TPGlassSupported(void) { return !TPSystemAtLeast(26); }

#pragma mark - Threads' views

@interface IGTabBar : UIView
- (NSArray<UIButton *> *)buttons;
- (NSInteger)direction;
@end

@interface IGTabBarButton : UIButton
@end

@interface _TtC17BCNFloatingButton17BCNFloatingButton : UIButton
@end

@interface NSObject (TPGlassLazyImage)
- (UIImage *)loadImage;
@end

// What was changed on one of Threads' views, to put it back when the switch goes off.
@interface TPGlassState : NSObject
@property (nonatomic, strong) TPGlassView *glass;
@property (nonatomic, strong) TPTabLens *lens;          // the bar's mark behind the selected tab
@property (nonatomic) BOOL covered;                     // the bar's icons are hidden, the lens draws them
@property (nonatomic) BOOL on;
@property (nonatomic, strong) UIColor *color;           // the bar's or button's own colour
@property (nonatomic) CGFloat borderWidth;
@property (nonatomic, strong) UIImage *image;           // the tab's own grey icon
@property (nonatomic, copy) UIButtonConfigurationUpdateHandler paint;   // colours the floating button's own icon
@property (nonatomic) CGFloat parked;                   // floating button: 1 while it waits behind the bar, 0 when it is out
@property (nonatomic) CGFloat alpha;                    // floating button: the alpha Threads set, while parked
@end
@implementation TPGlassState
- (void)dealloc {
    TPTabLens *lens = _lens;
    if (!lens) return;
    if (NSThread.isMainThread) [lens remove];
    else dispatch_async(dispatch_get_main_queue(), ^{ [lens remove]; });
}
@end

static BOOL gGlassOn, gPinned;      // the two switches: Liquid Glass Tab Bar, Keep Tab Bar Visible
static __weak IGTabBar *gBar;
static NSHashTable *gFloating;      // the floating buttons seen so far, held weakly

static const void *kTPGlassStateKey = &kTPGlassStateKey;
static TPGlassState *TPGlassStateOf(id view) { return objc_getAssociatedObject(view, kTPGlassStateKey); }
static TPGlassState *TPGlassMakeState(id view) {
    TPGlassState *s = TPGlassStateOf(view);
    if (!s) objc_setAssociatedObject(view, kTPGlassStateKey, s = [TPGlassState new], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return s;
}

static BOOL TPGlassBoolIvar(id object, const char *name) {
    Ivar iv = class_getInstanceVariable(object_getClass(object), name);
    return iv && *((uint8_t *)(__bridge void *)object + ivar_getOffset(iv)) == 1;
}
static id TPGlassIvar(id object, const char *name) {
    Ivar iv = class_getInstanceVariable(object_getClass(object), name);
    return iv ? object_getIvar(object, iv) : nil;
}
static UIView *TPGlassViewIvar(id object, const char *name) {
    UIView *v = TPGlassIvar(object, name);
    return [v isKindOfClass:UIView.class] ? v : nil;
}

static UIView *TPSubviewNamed(UIView *view, NSString *part) {
    for (UIView *s in view.subviews) if ([NSStringFromClass(s.class) containsString:part]) return s;
    return nil;
}

// The switch sits inside Threads, so glass that crashes it at launch could never be turned off.
// Each launch counts itself when the first glass appears and takes that back once it has run for
// a few seconds or left the screen. After two in a row that didn't get that far, the switch goes off.
static NSString *const kTPGlassStarts = @"tp_glass_starts";

static void TPGlassStartedWell(void) { [[TPPrefs defaults] removeObjectForKey:kTPGlassStarts]; }

static void TPGlassCountStart(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSUserDefaults *d = [TPPrefs defaults];
        [d setInteger:[d integerForKey:kTPGlassStarts] + 1 forKey:kTPGlassStarts];
        [d synchronize];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ TPGlassStartedWell(); });
        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil
                                                    usingBlock:^(NSNotification *n) { TPGlassStartedWell(); }];
    });
}

static TPGlassView *TPGlassNewView(void) {
    TPGlassCountStart();
    return [TPGlassView new];
}

#pragma mark Tab bar

// Threads' own special looks (its Threads 95 style, the throwback home) stay as they are.
static BOOL TPGlassFitsBar(IGTabBar *bar) {
    return gGlassOn && [bar respondsToSelector:@selector(buttons)] && [bar respondsToSelector:@selector(direction)] &&
           bar.direction == 0 && bar.bounds.size.width > bar.bounds.size.height &&
           !TPGlassBoolIvar(bar, "_throwbackHomeBackgroundActive") && !TPSubviewNamed(bar, @"Threads95");
}

// Threads paints the icons of the other tabs grey, too faint on glass: they take the text colour.
static void TPGlassTabIcon(UIButton *button, BOOL on) {
    TPGlassState *s = TPGlassStateOf(button);
    UIImage *now = [button imageForState:UIControlStateNormal];
    if (on) {
        if (!s) s = TPGlassMakeState(button);
        if (!s.on) {
            s.color = button.tintColor;
            button.tintColor = UIColor.labelColor;
            s.on = YES;   // from here on, tints set by Threads are kept for later (see the hooks)
        }
        if (now && now.renderingMode != UIImageRenderingModeAlwaysTemplate) {
            s.image = now;
            [button setImage:[now imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate] forState:UIControlStateNormal];
        }
    } else if (s.on) {
        s.on = NO;
        if (s.image && now.renderingMode == UIImageRenderingModeAlwaysTemplate) [button setImage:s.image forState:UIControlStateNormal];
        button.tintColor = s.color;
        s.image = nil;
    }
}

// The grey square behind the middle +. When Threads lets that + float on its own after the bar
// hides, the square is all it has, so it stays.
static void TPGlassPlusSquare(UIButton *button, BOOL hide) {
    UIView *pill = TPSubviewNamed(button, @"BCNElevationView");
    if (!pill) return;
    for (id target in button.allTargets)
        if (TPGlassBoolIvar(target, "floatingPlusCreateButtonEnabled")) hide = NO;
    pill.alpha = hide ? 0 : 1;
}

// What a tab shows: its icon, or a view of its own (the profile picture with several accounts).
static UIView *TPGlassTabFace(UIButton *tab) { return TPGlassViewIvar(tab, "_customView") ?: tab.imageView; }

// Threads loads the filled icon of a tab the first time the tab is selected.
static UIImage *TPGlassFilledIcon(UIButton *tab) {
    id waiting = TPGlassIvar(tab, "_pendingHighlightedImage");
    UIImage *image = [waiting respondsToSelector:@selector(loadImage)] ? [waiting loadImage] : nil;
    return [image isKindOfClass:UIImage.class] ? image : [tab imageForState:UIControlStateSelected];
}

// The coloured copy Threads puts behind the selected icon on some days, `offset` away from it. nil: none.
static UIColor *TPGlassIconShadow(UIButton *tab, CGSize *offset) {
    UIColor *color = TPGlassIvar(tab, "_selectedIconShadowColor");
    Ivar iv = class_getInstanceVariable(object_getClass(tab), "_selectedIconShadowOffset");
    if (![color isKindOfClass:UIColor.class] || !iv) return nil;
    *offset = *(CGSize *)((uint8_t *)(__bridge void *)tab + ivar_getOffset(iv));
    return [color resolvedColorWithTraitCollection:tab.traitCollection];
}

// Draws what the tabs show for the lens (see TPTabLens.h), at its place on the capsule.
static CGFloat TPGlassDrawTabs(IGTabBar *bar, BOOL filled, CGFloat zoom) {
    UIView *glass = TPGlassStateOf(bar).glass;
    UIColor *ink = [UIColor.labelColor resolvedColorWithTraitCollection:bar.traitCollection];
    CGFloat reach = 0;
    for (UIButton *tab in bar.buttons) {
        UIView *face = TPGlassTabFace(tab);
        CGPoint middle = [tab convertPoint:face.center toView:bar];
        middle.x -= glass.frame.origin.x;
        middle.y -= glass.frame.origin.y;
        CGSize size = face.bounds.size, shift = CGSizeZero;
        if (face != tab.imageView) {
            CGContextRef c = UIGraphicsGetCurrentContext();
            CGContextSaveGState(c);
            CGContextTranslateCTM(c, middle.x - size.width / 2 * zoom, middle.y - size.height / 2 * zoom);
            CGContextScaleCTM(c, zoom, zoom);
            [face.layer renderInContext:c];
            CGContextRestoreGState(c);
        } else {
            UIImage *image = filled ? TPGlassFilledIcon(tab) : [tab imageForState:UIControlStateNormal];
            if (!image) continue;
            size = image.size;
            CGRect place = CGRectMake(middle.x - size.width / 2 * zoom, middle.y - size.height / 2 * zoom, size.width * zoom, size.height * zoom);
            UIColor *under = filled ? TPGlassIconShadow(tab, &shift) : nil;
            if (under) [[image imageWithTintColor:under renderingMode:UIImageRenderingModeAlwaysOriginal]
                drawInRect:CGRectOffset(place, shift.width * zoom, shift.height * zoom)];
            [[image imageWithTintColor:ink renderingMode:UIImageRenderingModeAlwaysOriginal] drawInRect:place];
        }
        reach = MAX(reach, (MAX(size.width, size.height) / 2 + MAX(fabs(shift.width), fabs(shift.height))) * zoom);
    }
    return reach;
}

// Everything that drawing depends on, to tell whether the last one still fits. nil: a tab has a view
// of its own, which can change at any time.
static NSArray *TPGlassTabLooks(IGTabBar *bar) {
    NSMutableArray *looks = [NSMutableArray arrayWithObjects:[NSValue valueWithCGRect:TPGlassStateOf(bar).glass.frame],
                             [UIColor.labelColor resolvedColorWithTraitCollection:bar.traitCollection], nil];
    for (UIButton *tab in bar.buttons) {
        if (TPGlassTabFace(tab) != tab.imageView) return nil;
        CGSize offset = CGSizeZero;
        id under = TPGlassIconShadow(tab, &offset), none = NSNull.null;
        [looks addObject:[NSValue valueWithCGPoint:[tab convertPoint:tab.imageView.center toView:bar]]];
        [looks addObject:[tab imageForState:UIControlStateNormal] ?: none];
        [looks addObject:TPGlassIvar(tab, "_pendingHighlightedImage") ?: [tab imageForState:UIControlStateSelected] ?: none];
        [looks addObject:under ?: none];
        [looks addObject:[NSValue valueWithCGSize:offset]];
    }
    return looks;
}

// While the lens draws the icons, an empty mask covers Threads' own: it uses alpha and hidden for
// its own effects. Badges stay.
@interface TPGlassCover : CALayer
@property (nonatomic, strong) CALayer *own;   // the mask that was there
@end
@implementation TPGlassCover
@end

static void TPGlassCoverView(UIView *view, BOOL cover) {
    TPGlassCover *mask = (TPGlassCover *)view.layer.mask;
    BOOL covered = [mask isKindOfClass:TPGlassCover.class];
    if (!view || cover == covered) return;
    if (cover) {
        TPGlassCover *empty = [TPGlassCover layer];
        empty.own = mask;
        view.layer.mask = empty;
    } else {
        view.layer.mask = mask.own;
    }
}

static void TPGlassCoverTab(UIButton *tab, BOOL cover) {
    TPGlassCoverView(tab.imageView, cover);
    TPGlassCoverView(TPGlassViewIvar(tab, "_customView"), cover);
    TPGlassCoverView(TPGlassViewIvar(tab, "_selectedIconShadowImageView"), cover);
}

static void TPGlassCoverIcons(IGTabBar *bar, BOOL cover) {
    TPGlassStateOf(bar).covered = cover;
    for (UIButton *tab in bar.buttons) TPGlassCoverTab(tab, cover);
}

// Opens a tab the way a tap on it does: Threads' handler takes the recognizer that saw the tap.
static void TPGlassOpenTab(UIButton *tab) {
    Ivar iv = class_getInstanceVariable(object_getClass(tab), "_action");
    SEL action = iv ? *(SEL *)((uint8_t *)(__bridge void *)tab + ivar_getOffset(iv)) : NULL;
    id target = TPGlassIvar(tab, "_target");
    for (UITapGestureRecognizer *tap in tab.gestureRecognizers) {
        if (![tap isKindOfClass:UITapGestureRecognizer.class] || tap.numberOfTapsRequired != 1) continue;
        if (!action || ![target respondsToSelector:action]) break;
        ((void (*)(id, SEL, id))objc_msgSend)(target, action, tap);
        return;
    }
    [tab sendActionsForControlEvents:UIControlEventTouchUpInside];
}

static void TPGlassMarkTab(IGTabBar *bar, BOOL animated) {
    TPGlassState *s = TPGlassStateOf(bar);
    if (!s.on) return;
    CGRect area = CGRectNull, glass = s.glass.frame;
    for (UIButton *b in bar.buttons) {
        if (!b.selected) continue;
        CGFloat h = glass.size.height - 8, w = MAX(b.bounds.size.width + 8, h);   // a little wider than the tab itself
        area = CGRectMake(b.center.x - glass.origin.x - w / 2, (glass.size.height - h) / 2, w, h);
        break;
    }
    s.lens.tabs = bar.buttons;
    [s.lens markTab:area animated:animated];
}

// Runs after Threads has laid the bar out. The bar keeps its size, so the pages' own insets and
// hiding while scrolling work as before; only what is drawn in it changes.
static void TPGlassLayoutBar(IGTabBar *bar) {
    TPGlassState *s = TPGlassStateOf(bar);
    BOOL on = TPGlassFitsBar(bar);
    if (!on && !s.on) return;
    NSArray<UIButton *> *buttons = bar.buttons;
    UIView *divider = TPGlassViewIvar(bar, "_dividerLine");
    if (on != s.on) {
        if (on) {
            s = TPGlassMakeState(bar);
            s.color = bar.backgroundColor;
            bar.backgroundColor = UIColor.clearColor;
            s.on = YES;   // from here on, colours set by Threads are kept for later (see the hooks)
            s.glass = TPGlassNewView();
            [bar insertSubview:s.glass atIndex:0];
            s.lens = [[TPTabLens alloc] initWithBar:bar glass:s.glass];
            __weak IGTabBar *weakBar = bar;
            s.lens.draw = ^CGFloat(BOOL filled, CGFloat zoom) { return TPGlassDrawTabs(weakBar, filled, zoom); };
            s.lens.looks = ^NSArray *{ return TPGlassTabLooks(weakBar); };
            s.lens.cover = ^(BOOL covered) { TPGlassCoverIcons(weakBar, covered); };
            s.lens.open = ^(UIButton *tab) {
                TPLogWrite(@"glass", [NSString stringWithFormat:@"slid to tab %ld", (long)tab.tag]);
                TPGlassOpenTab(tab);
            };
        } else {
            s.on = NO;
            bar.backgroundColor = s.color;
            [s.lens remove];
            [s.glass removeFromSuperview];
            s.lens = nil;
            s.glass = nil;
        }
        divider.hidden = on;
        TPLogWrite(@"glass", [NSString stringWithFormat:@"tab bar %@ (%@), %@, bottom %.0f", on ? @"on" : @"off",
                              TPGlassCanBend() ? @"bent" : @"frosted", NSStringFromCGRect(bar.bounds), bar.safeAreaInsets.bottom]);
    }
    for (UIButton *b in buttons) { TPGlassTabIcon(b, on); TPGlassPlusSquare(b, on); }
    if (!on) return;

    CGSize size = bar.bounds.size;
    BOOL home = size.height > 60;   // 49 pt plus the home indicator's area, where there is one
    CGFloat gap = home ? 21 : 4, side = home ? 21 : 12;
    CGFloat height = MIN(62, size.height - gap), width = MIN(size.width - 2 * side, 460);
    CGRect glass = CGRectMake((size.width - width) / 2, size.height - gap - height, width, height);
    s.glass.frame = glass;
    s.glass.cornerRadius = height / 2;

    CGFloat left = CGFLOAT_MAX, right = -CGFLOAT_MAX;
    for (UIButton *b in buttons) {
        left = MIN(left, b.center.x - b.bounds.size.width / 2);
        right = MAX(right, b.center.x + b.bounds.size.width / 2);
    }
    if (right - left > 1) {
        CGRect inner = CGRectInset(glass, 8, 0);
        CGFloat scale = inner.size.width / (right - left);
        // Threads has just set these again, so the numbers always start from its own layout.
        for (UIButton *b in buttons) {
            CGRect bounds = b.bounds;
            bounds.size.width *= scale;
            b.center = CGPointMake(inner.origin.x + (b.center.x - left) * scale, CGRectGetMidY(glass));
            b.bounds = bounds;
        }
    }
    TPGlassMarkTab(bar, NO);
}

#pragma mark Floating button

// Only buttons filled with the page's own light or dark grey. A coloured, inverted or see-through
// one has an icon made for that fill, which could disappear on glass.
static BOOL TPGlassPlainFill(UIColor *color, UITraitCollection *traits) {
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if (![[color resolvedColorWithTraitCollection:traits] getRed:&r green:&g blue:&b alpha:&a] || a < 0.1) return NO;
    CGFloat high = MAX(r, MAX(g, b)), low = MIN(r, MIN(g, b));
    return high - low < 0.15 && (traits.userInterfaceStyle == UIUserInterfaceStyleDark ? high < 0.5 : low > 0.6);
}

// Threads colours the icon in the button's update handler, grey on the feed: too faint on glass, so
// it takes the text colour like the tabs. Its own handler still runs and is put back afterwards.
static void TPGlassFloatingIcon(UIButton *button, BOOL on) {
    TPGlassState *s = TPGlassStateOf(button);
    if (on) {
        UIButtonConfigurationUpdateHandler own = s.paint = button.configurationUpdateHandler;
        if (!own) return;
        button.configurationUpdateHandler = ^(UIButton *b) {
            own(b);
            UIButtonConfiguration *c = b.configuration;
            c.baseForegroundColor = b.highlighted ? [UIColor.labelColor colorWithAlphaComponent:0.7] : UIColor.labelColor;
            b.configuration = c;
        };
    } else if (s.paint) {
        button.configurationUpdateHandler = s.paint;
        s.paint = nil;
    }
    [button setNeedsUpdateConfiguration];
}

static void TPGlassLayoutFloating(UIButton *button) {
    TPGlassState *s = TPGlassStateOf(button);
    UIView *base = TPGlassViewIvar(button, "backgroundView");
    BOOL on = gGlassOn && base && !TPGlassBoolIvar(button, "isThreads95Style") &&
              TPGlassPlainFill(s.on ? s.color : base.backgroundColor, button.traitCollection);
    if (!on && !s.on) return;
    if (on != s.on) {
        if (on) {
            s = TPGlassMakeState(button);
            s.color = base.backgroundColor;
            s.borderWidth = base.layer.borderWidth;
            s.glass = TPGlassNewView();
            [base insertSubview:s.glass atIndex:0];
        } else {
            [s.glass removeFromSuperview];
            s.glass = nil;
        }
        s.on = on;
        base.backgroundColor = on ? UIColor.clearColor : s.color;
        base.layer.borderWidth = on ? 0 : s.borderWidth;
        button.layer.allowsGroupOpacity = base.layer.allowsGroupOpacity = !on;
        TPGlassFloatingIcon(button, on);
        TPLogWrite(@"glass", [NSString stringWithFormat:@"floating button %@, %@, radius %.0f", on ? @"on" : @"off",
                              NSStringFromCGRect(button.bounds), base.layer.cornerRadius]);
    }
    if (!on) return;
    s.glass.frame = base.bounds;
    s.glass.cornerRadius = base.layer.cornerRadius;
    // The glass brings its own shadow. Threads sets this path on every layout, so it comes back by itself.
    CGPathRef none = CGPathCreateWithRect(CGRectMake(CGRectGetMidX(button.bounds), CGRectGetMidY(button.bounds), 0.01, 0.01), NULL);
    button.layer.shadowPath = none;
    CGPathRelease(none);
}

// On the feed Threads keeps the floating + right behind the bar and lets the bar uncover it when it
// slides away. The solid bar hid it, the capsule is narrower: its corner stuck out at the right end.
// Behind a pinned bar the button would grow and rise as if the bar had gone, so it is hidden there too.
// 1 = the bar is in front of the button, 0 = it has moved off it, or the button is somewhere else.
static CGFloat TPGlassParked(UIView *button) {
    IGTabBar *bar = gBar;
    UIView *page = bar.superview;
    if (!bar.window || bar.hidden || !(gPinned || TPGlassStateOf(bar).on) || ![button isDescendantOfView:page]) return 0;
    // The bar's place is the bottom of the page, all across it, so only the heights matter.
    CGFloat bottom = page.bounds.size.height, half = bar.bounds.size.height / 2;
    CGFloat y = [button.superview convertPoint:button.center toView:page].y;
    if (half <= 0 || fabs(y - (bottom - half)) > half) return 0;
    return 1 - MIN(MAX((CGRectGetMaxY(bar.frame) - bottom) / half, 0), 1);
}

static void TPGlassPark(UIView *button) {
    if (!button.window) return;   // checked again when its page comes back
    CGFloat parked = TPGlassParked(button), alpha = button.alpha;   // Threads' own alpha (see the hooks)
    TPGlassState *s = TPGlassStateOf(button);
    if (parked == s.parked) return;
    if (!s) s = TPGlassMakeState(button);
    s.parked = parked;
    button.alpha = alpha;
    if (parked == 0 || parked == 1) TPLogWrite(@"glass", parked ? @"floating button hidden behind the bar" : @"floating button out");
}

static void TPGlassParkAll(void) {
    for (UIView *button in gFloating.allObjects) TPGlassPark(button);
}

#pragma mark - Hooks

%group Glass

// All pages move the bar through this while they scroll. It is told that nothing moved, so it also
// keeps the right state for when the switch goes off. iOS 26's bar works differently (see Tweak.x).
%hook _TtC21BCNRootViewController21BCNRootViewController
- (void)moveDownTabBarToOffset:(CGFloat)offset percentTransitioned:(CGFloat)percent {
    if (!gPinned) { %orig; return; }
    %orig(0, 0);
    // A bar that was away when the switch went on can be left below the page until the page is laid out again.
    IGTabBar *bar = gBar;
    if (CGRectGetMaxY(bar.frame) > bar.superview.bounds.size.height + 1) [bar.superview setNeedsLayout];
}
%end

%hook IGTabBar
- (void)layoutSubviews {
    %orig;
    gBar = self;
    TPGlassLayoutBar(self);
    TPGlassParkAll();
}
// Threads slides the bar away with this while the feed scrolls, and hides it on some pages.
- (void)setTransform:(CGAffineTransform)transform {
    %orig;
    TPGlassParkAll();
}
// Laying the page out again can also put the bar back in its place.
- (void)setFrame:(CGRect)frame {
    %orig;
    TPGlassParkAll();
}
- (void)setHidden:(BOOL)hidden {
    %orig;
    TPGlassParkAll();
}
// While the glass is shown the bar itself stays clear, and Threads gets the colour it set.
- (void)setBackgroundColor:(UIColor *)color {
    TPGlassState *s = TPGlassStateOf(self);
    if (s.on) s.color = color;
    else %orig;
}
- (UIColor *)backgroundColor {
    TPGlassState *s = TPGlassStateOf(self);
    return s.on ? s.color : %orig;
}
// The posts beside and below the capsule can be seen, so they can be tapped. The 8 pt right next to
// it still belong to the bar: just missing a tab shouldn't open a post.
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    BOOL inside = %orig;
    TPGlassState *s = TPGlassStateOf(self);
    if (!inside || !s.on || CGRectContainsPoint(CGRectInset(s.glass.frame, -8, -8), point)) return inside;
    // The + that stays on screen when the bar hides is outside the capsule.
    for (UIView *v in self.subviews)
        if (!v.hidden && CGRectContainsPoint(v.frame, point)) return YES;
    return NO;
}
%end

%hook IGTabBarButton
// Threads makes the coloured copy behind an icon here, the first time the tab is pressed or selected.
// That can be while the lens draws the icons.
- (void)layoutSubviews {
    %orig;
    if (TPGlassStateOf(self.superview).covered) TPGlassCoverTab(self, YES);
}
- (void)setSelected:(BOOL)selected {
    %orig;
    UIView *bar = self.superview;
    if (selected && [bar isKindOfClass:%c(IGTabBar)]) TPGlassMarkTab((IGTabBar *)bar, YES);
}
- (void)setTintColor:(UIColor *)color {
    TPGlassState *s = TPGlassStateOf(self);
    if (s.on) s.color = color;
    else %orig;
}
%end

%hook _TtC17BCNFloatingButton17BCNFloatingButton
- (void)layoutSubviews {
    %orig;
    [gFloating addObject:self];
    TPGlassLayoutFloating(self);
    TPGlassPark(self);
}
// The pages of the other tabs are taken off screen, so they miss it when the switch changes.
- (void)didMoveToWindow {
    %orig;
    if (self.window) [self setNeedsLayout];
}
// While the button is parked Threads gets the alpha it set, and only the shown one is lower.
- (void)setAlpha:(CGFloat)alpha {
    TPGlassState *s = TPGlassStateOf(self);
    s.alpha = alpha;
    %orig(alpha * (1 - s.parked));
}
- (CGFloat)alpha {
    TPGlassState *s = TPGlassStateOf(self);
    return s.parked > 0 ? s.alpha : %orig;
}
// Taps next to the capsule go to the posts, not to a button nobody can see.
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    return TPGlassStateOf(self).parked == 1 ? nil : %orig;
}
%end

%end

static void TPGlassRelayout(UIView *view) {
    if ([view isKindOfClass:%c(IGTabBar)] || [view isKindOfClass:%c(_TtC17BCNFloatingButton17BCNFloatingButton)]) [view setNeedsLayout];
    for (UIView *s in view.subviews) TPGlassRelayout(s);
}

// Nothing in Threads is hooked until one of the two switches is on for the first time.
void TPGlassReload(void) {
    static BOOL hooked;
    if (!TPGlassSupported()) return;
    gGlassOn = [TPPrefs boolForKey:TPKeyGlass];
    gPinned = [TPPrefs boolForKey:TPKeyPinTabBar];
    if ((gGlassOn || gPinned) && !hooked) {
        hooked = YES;
        gFloating = [NSHashTable weakObjectsHashTable];
        %init(Glass);
    }
    for (UIWindow *w in UIApplication.sharedApplication.windows) TPGlassRelayout(w);
}

%ctor {
    @autoreleasepool {
        if (!TPGlassSupported()) return;
        if ([[TPPrefs defaults] integerForKey:kTPGlassStarts] >= 2) {
            [TPPrefs setBool:NO forKey:TPKeyGlass];
            TPGlassStartedWell();
            TPLogWrite(@"glass", @"switched off: Threads closed twice right after showing it");
        }
        TPGlassReload();
    }
}
