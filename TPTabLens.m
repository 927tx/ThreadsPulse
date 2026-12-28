#import "TPTabLens.h"
#import <UIKit/UIGestureRecognizerSubclass.h>
#import "TPGlassView.h"
#import "TPLensDraw.h"
#import "TPLensMotion.h"
#import "TPLog.h"

#pragma mark - The finger

@interface TPTabLens ()
- (UIButton *)tabAt:(CGFloat)x;
- (BOOL)fingerDown:(CGPoint)point;
- (void)fingerMoved:(CGFloat)x;
- (void)fingerUp:(BOOL)opens;
- (void)fingerLost;
- (void)tick:(CADisplayLink *)link;
@end

@interface TPTabLensLinkProxy : NSObject
@property (nonatomic, weak) TPTabLens *owner;
+ (instancetype)proxyFor:(TPTabLens *)owner;
- (void)tick:(CADisplayLink *)link;
@end
@implementation TPTabLensLinkProxy
+ (instancetype)proxyFor:(TPTabLens *)owner {
    TPTabLensLinkProxy *p = [self new];
    p.owner = owner;
    return p;
}
- (void)tick:(CADisplayLink *)link {
    TPTabLens *o = _owner;
    if (o) [o tick:link];
    else [link invalidate];
}
@end

static UIViewController *TPLensTopController(UIView *view) {
    UIViewController *top = view.window.rootViewController;
    while (top.presentedViewController) top = top.presentedViewController;
    return top;
}

// Follows one finger from the moment it touches the bar. It only takes the touch away from the tabs
// once the finger moves sideways, so tapping, double-tapping and long-pressing a tab work as before.
@interface TPTabSlide : UIGestureRecognizer
@property (nonatomic, weak) TPTabLens *lens;
@end

@implementation TPTabSlide {
    UITouch *_finger;
    CGPoint _start;
    __weak UIButton *_tab;                  // where the finger came down
    __weak UIViewController *_top;          // to notice a menu opened by a long press
}

- (BOOL)slides { return self.state == UIGestureRecognizerStateBegan || self.state == UIGestureRecognizerStateChanged; }
- (BOOL)menuOpened { return _top != TPLensTopController(self.view); }

- (void)giveUp {
    self.state = UIGestureRecognizerStateFailed;
    [self.lens fingerLost];
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    for (UITouch *touch in touches) {
        if (_finger) { [self ignoreTouch:touch forEvent:event]; continue; }
        _finger = touch;
        _start = [touch locationInView:self.view];
        _tab = [self.lens tabAt:_start.x];
        _top = TPLensTopController(self.view);
        if (![self.lens fingerDown:_start]) { self.state = UIGestureRecognizerStateFailed; return; }
    }
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!_finger || ![touches containsObject:_finger]) return;
    CGPoint p = [_finger locationInView:self.view];
    if ([self slides]) {
        self.state = UIGestureRecognizerStateChanged;
    } else {
        CGFloat dx = fabs(p.x - _start.x), dy = fabs(p.y - _start.y);
        if (dy > 24 && dy > dx) { [self giveUp]; return; }   // it left the bar
        if (dx >= 7 && dx > dy) {
            if ([self menuOpened]) { [self giveUp]; return; }
            self.state = UIGestureRecognizerStateBegan;
        }
    }
    [self.lens fingerMoved:p.x];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!_finger || ![touches containsObject:_finger]) return;
    if ([self slides]) {
        [self.lens fingerUp:YES];
        self.state = UIGestureRecognizerStateEnded;
        return;
    }
    if ([self menuOpened]) { [self giveUp]; return; }
    // A tap on a tab is Threads' own business. Next to the outer tabs there is none to take it, and
    // after a long press that opened nothing the tab takes no tap any more.
    BOOL opens = _finger.view == self.view;
    for (UIGestureRecognizer *g in _tab.gestureRecognizers)
        if ([g isKindOfClass:UILongPressGestureRecognizer.class] && g.state != UIGestureRecognizerStatePossible && g.state != UIGestureRecognizerStateFailed) opens = YES;
    [self.lens fingerUp:opens];
    self.state = UIGestureRecognizerStateFailed;
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!_finger || ![touches containsObject:_finger]) return;
    self.state = [self slides] ? UIGestureRecognizerStateCancelled : UIGestureRecognizerStateFailed;
}

// Asked when a long press on the tab is recognized. It must not end the slide, but it can open a
// menu, and then the mark goes back.
- (BOOL)canBePreventedByGestureRecognizer:(UIGestureRecognizer *)other {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(lookForMenu) object:nil];
    if (_finger) [self performSelector:@selector(lookForMenu) withObject:nil afterDelay:0.05 inModes:@[NSRunLoopCommonModes]];
    return NO;
}

- (void)lookForMenu {
    if (_finger && self.state == UIGestureRecognizerStatePossible && [self menuOpened]) [self giveUp];
}

- (void)reset {
    [super reset];
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(lookForMenu) object:nil];
    _finger = nil;
    [self.lens fingerLost];
}
@end

#pragma mark - The mark at rest

@interface TPTabMark : UIView
@end

@implementation TPTabMark
+ (Class)layerClass { return CAShapeLayer.class; }

- (void)updateColor {
    BOOL dark = self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark;
    ((CAShapeLayer *)self.layer).fillColor = [UIColor colorWithWhite:0 alpha:dark ? 0.45 : 0.07].CGColor;
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    [self updateColor];
}

- (void)traitCollectionDidChange:(UITraitCollection *)previous {
    [super traitCollectionDidChange:previous];
    [self updateColor];
}
@end

#pragma mark - Pictures

static const CGBitmapInfo kTPLensFormat = kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little;   // what TPLensDraw takes

static CGColorSpaceRef TPLensSpace(void) {
    static CGColorSpaceRef space;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB); });
    return space;
}

// An empty picture of `area`, with `draw` drawn on it.
static NSMutableData *TPLensBitmap(CGRect area, CGFloat scale, void (^draw)(void)) {
    size_t width = (size_t)ceil(area.size.width * scale), height = (size_t)ceil(area.size.height * scale);
    NSMutableData *data = [NSMutableData dataWithLength:width * 4 * height];
    CGContextRef c = CGBitmapContextCreate(data.mutableBytes, width, height, 8, width * 4, TPLensSpace(), kTPLensFormat);
    if (!c) return nil;
    CGContextTranslateCTM(c, 0, height);
    CGContextScaleCTM(c, scale, -scale);
    CGContextTranslateCTM(c, -area.origin.x, -area.origin.y);
    UIGraphicsPushContext(c);
    draw();
    UIGraphicsPopContext();
    CGContextRelease(c);
    return data;
}

static CGImageRef TPLensImage(CGDataProviderRef provider, size_t width, size_t height) CF_RETURNS_RETAINED {
    return provider ? CGImageCreate(width, height, 8, 32, width * 4, TPLensSpace(), kTPLensFormat, provider, NULL, false, kCGRenderingIntentDefault) : NULL;
}

static void TPLensFree(void *info, const void *data, size_t size) { free((void *)data); }

// The sizes of one lift-off. They don't change while the lens is up.
typedef struct {
    CGRect glass, page;             // on the bar: the capsule, and the part of the page that was copied
    CGSize flat, lens;              // the mark at rest, and the lifted lens
} TPLensForm;

// The whole bar grows a little with the lens and leans after the finger: scale around the middle of
// the glass, and how far it moves.
static void TPLensBar(const TPLensState *s, double *scaleX, double *scaleY, double *moved) {
    double lift = TPLensLimit(s->lift, 0, 1), lean = TPLensLimit(fabs(s->lean), 0, 500);
    *scaleX = 1 + lift * (0.0415 + 0.0000194 * lean);
    *scaleY = 1 + lift * (0.0415 - 0.0000343 * lean);
    *moved = 0.0106 * s->lean * lift;
}

// How wide the ends of the lens or the mark are. The ends of a stretched lens are stretched too.
static double TPLensEnds(const TPLensState *s, const TPLensForm *form, double w) {
    double flat = form->flat.height / 2 * w / form->flat.width, lens = form->lens.height / 2 * w / form->lens.width;
    return MIN(flat + (lens - flat) * TPLensLimit(s->lift, 0, 1), w / 2 - 0.01);
}

static BOOL TPLensLooksLikeGlass(const TPLensState *s) { return s->lift > 0.004 || s->look > 0.004; }

// The lens for one moment, `fine` pixels per point. Safe on any thread. `place` is where it belongs on the glass.
static CGImageRef TPLensPicture(TPLensInput in, const TPLensState *s, const TPLensForm *form, CGFloat fine, CGRect *place) CF_RETURNS_RETAINED {
    double w, h, scaleX, scaleY, moved;
    TPLensSize(s, form->flat.width, form->flat.height, form->lens.width, form->lens.height, &w, &h);
    TPLensBar(s, &scaleX, &scaleY, &moved);
    in.x = s->x;
    in.y = in.height / 2;
    in.w = w;
    in.h = h;
    in.round = TPLensEnds(s, form, w);
    in.lift = s->lift;
    in.look = s->look;
    in.fine = fine;
    in.pageXScale = scaleX;
    in.pageYScale = scaleY;
    in.pageX = CGRectGetMidX(form->glass) + moved - in.width / 2 * scaleX - form->page.origin.x;
    in.pageY = CGRectGetMidY(form->glass) - in.height / 2 * scaleY - form->page.origin.y;
    // Whole pixels, so nothing is blurred on the way to the screen.
    int left = (int)floor((s->x - w / 2) * fine) - 1, top = (int)floor((in.y - h / 2) * fine) - 1;
    int columns = (int)ceil((s->x + w / 2) * fine) + 1 - left, rows = (int)ceil((in.y + h / 2) * fine) + 1 - top;
    *place = CGRectMake(left / fine, top / fine, columns / fine, rows / fine);
    if (w < 4 || h < 4 || columns > 2000 || rows > 1000) return NULL;
    uint8_t *pixels = malloc((size_t)columns * 4 * rows);
    if (!pixels) return NULL;
    TPLensDraw(&in, left / fine, top / fine, pixels, columns, rows, (size_t)columns * 4);
    CGDataProviderRef provider = CGDataProviderCreateWithData(NULL, pixels, (size_t)columns * 4 * rows, TPLensFree);
    CGImageRef image = TPLensImage(provider, columns, rows);
    CGDataProviderRelease(provider);
    return image;
}

#pragma mark - The lens

typedef void (^TPLensSetter)(CALayer *layer, NSString *key, id value);

static const CFTimeInterval kTPLensFrame = 1 / 60.0;   // a landing is calculated in steps of this
enum { kTPLensMaxFrames = 150 };

@implementation TPTabLens {
    __weak UIView *_bar;
    __weak TPGlassView *_glass;
    TPTabSlide *_slide;
    TPTabMark *_mark;
    CAGradientLayer *_glow;                  // light inside the glass around the lens
    CGRect _home;                            // where the mark of the selected tab belongs
    TPLensState _now;

    // On the bar only while something moves, between the glass and the tabs.
    UIView *_over;
    CALayer *_outlines, *_chosen, *_picture; // the icons around the lens, those in the mark, the lens itself
    TPLensForm _form;
    TPLensInput _input;
    NSMutableData *_page;                    // what _input points to, with _icons and _centers

    // The icons, kept for the next time.
    NSArray *_drawnLooks;
    NSMutableData *_icons, *_centers;        // filled and larger, for the lens
    CGFloat _reach;
    id _outlineIcons, _filledIcons;          // CGImages at their usual size

    BOOL _held;                              // a finger is on the bar
    BOOL _staticTouch;                       // Reduce Motion: track tabs without a moving lens
    BOOL _waits;                             // it stands on the tab that was let go, which Threads may not have opened yet
    CGFloat _finger, _down;                  // where it is, and where it came down
    CADisplayLink *_link;
    CFTimeInterval _tick, _beat;             // the last frame: 0 after a pause, and even then

    TPLensState _landing[kTPLensMaxFrames];  // the way to _goal, _frames steps; 0 = not on its way
    int _frames;
    CFTimeInterval _landingBegan;
    CGFloat _goal;
    NSUInteger _turn;                        // tells an old timer that something else has started

    int _ticks, _late, _landed;              // for the log: frames, late ones, pictures of the landing
    CFTimeInterval _preparing, _copying, _drawing, _slowest, _planning;
}

- (instancetype)initWithBar:(UIView *)bar glass:(TPGlassView *)glass {
    if ((self = [super init])) {
        _bar = bar;
        _glass = glass;
        _home = CGRectNull;
        _glow = [CAGradientLayer layer];
        _glow.type = kCAGradientLayerRadial;
        _glow.startPoint = CGPointMake(0.5, 0.5);
        _glow.endPoint = CGPointMake(1, 1);
        _glow.bounds = CGRectMake(0, 0, 920, 920);   // reaches across the bar from any tab
        _glow.opacity = 0;
        const CGFloat light[][2] = { { 0, 0.135 }, { 40, 0.117 }, { 80, 0.079 }, { 120, 0.047 }, { 160, 0.031 }, { 220, 0.025 }, { 460, 0.025 } };
        NSMutableArray *colors = [NSMutableArray array], *stops = [NSMutableArray array];
        for (int i = 0; i < 7; i++) {
            [colors addObject:(id)[UIColor colorWithWhite:1 alpha:light[i][1]].CGColor];
            [stops addObject:@(light[i][0] / 460)];
        }
        _glow.colors = colors;
        _glow.locations = stops;
        [glass.inside.layer addSublayer:_glow];
        _mark = [TPTabMark new];
        _mark.userInteractionEnabled = NO;
        _mark.hidden = YES;
        [glass addSubview:_mark];   // not inside: it swings a little over the edge when it lands
        _slide = [TPTabSlide new];
        _slide.lens = self;
        _slide.delaysTouchesEnded = NO;
        [bar addGestureRecognizer:_slide];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(motionPreferenceChanged:)
            name:UIAccessibilityReduceMotionStatusDidChangeNotification object:nil];
    }
    return self;
}

- (void)remove {
    [NSNotificationCenter.defaultCenter removeObserver:self name:UIAccessibilityReduceMotionStatusDidChangeNotification object:nil];
    [_slide.view removeGestureRecognizer:_slide];
    [self stop];
    [_glow removeFromSuperlayer];
    [_mark removeFromSuperview];
}

- (void)markTab:(CGRect)area animated:(BOOL)animated {
    BOOL shown = !CGRectIsNull(_home);
    CGRect before = _home;
    _home = area.size.width < 8 || area.size.height < 8 ? CGRectNull : area;
    _mark.hidden = CGRectIsNull(_home);
    if (_mark.hidden) { [self stop]; return; }
    if (_over && !CGRectEqualToRect(_form.glass, _glass.frame)) [self stop];   // the screen was turned
    if (_held) return;   // it goes there when the finger is gone
    if (_waits && CGRectEqualToRect(before, _home)) return;   // only a layout pass, the tab is still opening
    _waits = NO;
    CGFloat x = CGRectGetMidX(_home);
    if (_frames) {
        // A layout pass on the way is no reason to turn around, another tab is.
        if (animated && fabs(_goal - x) >= 1) [self landAt:x];
        return;
    }
    if (animated && shown && _bar.window && fabs(_now.x - x) >= 1 && !UIAccessibilityIsReduceMotionEnabled()) { [self landAt:x]; return; }
    [self rest];
}

// The mark behind the selected tab, and nothing moves.
- (void)rest {
    _now = (TPLensState){ .x = CGRectGetMidX(_home) };
    if (CGRectIsNull(_home)) return;
    _form.flat = _form.lens = _home.size;
    [self show:&_now];
}

- (CGFloat)middleOf:(UIButton *)tab { return tab.center.x - _glass.frame.origin.x; }

- (UIButton *)tabNear:(CGFloat)x {
    UIButton *best = nil;
    for (UIButton *tab in self.tabs) if (!best || fabs([self middleOf:tab] - x) < fabs([self middleOf:best] - x)) best = tab;
    return best;
}

- (UIButton *)tabAt:(CGFloat)x { return [self tabNear:x - _glass.frame.origin.x]; }

#pragma mark How it looks

- (CGPathRef)newOutline:(const TPLensState *)s around:(CGRect)around {
    double w, h;
    TPLensSize(s, _form.flat.width, _form.flat.height, _form.lens.width, _form.lens.height, &w, &h);
    CGMutablePathRef path = CGPathCreateMutable();
    if (!CGRectIsNull(around)) CGPathAddRect(path, NULL, around);
    CGPathAddRoundedRect(path, NULL, CGRectMake(s->x - w / 2, CGRectGetMidY(_home) - h / 2, w, h), TPLensEnds(s, &_form, w), h / 2 - 0.01);
    return path;
}

// Everything but the picture of the lens, for one moment: which layer gets which value.
- (void)look:(const TPLensState *)s set:(TPLensSetter)set {
    double scaleX, scaleY, moved;
    BOOL glass = TPLensLooksLikeGlass(s);
    CGPathRef outline = [self newOutline:s around:CGRectNull], outside = [self newOutline:s around:_over.bounds];
    set(_mark.layer, @"path", (__bridge id)outline);
    set(_mark.layer, @"opacity", glass ? @0 : @1);
    set(_chosen.mask, @"path", (__bridge id)outline);
    set(_chosen, @"opacity", glass ? @0 : @1);
    set(_outlines.mask, @"path", (__bridge id)outside);
    set(_picture, @"opacity", glass ? @1 : @0);
    CGPathRelease(outline);
    CGPathRelease(outside);
    set(_glow, @"opacity", @(TPLensLimit(s->lift, 0, 1)));
    set(_glow, @"position", [NSValue valueWithCGPoint:CGPointMake(s->x, CGRectGetMidY(_home))]);
    TPLensBar(s, &scaleX, &scaleY, &moved);
    CGRect bar = _bar.bounds, own = _glass.frame;
    CGFloat dx = CGRectGetMidX(own) - CGRectGetMidX(bar), dy = CGRectGetMidY(own) - CGRectGetMidY(bar);
    CATransform3D size = CATransform3DScale(CATransform3DMakeTranslation(dx * (1 - scaleX) + moved, dy * (1 - scaleY), 0), scaleX, scaleY, 1);
    set(_bar.layer, @"sublayerTransform", [NSValue valueWithCATransform3D:size]);
}

// Shows one moment right away, instead of whatever was playing.
- (void)show:(const TPLensState *)s {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [self look:s set:^(CALayer *layer, NSString *key, id value) {
        [layer removeAnimationForKey:key];
        if ([key isEqualToString:@"path"]) ((CAShapeLayer *)layer).path = (__bridge CGPathRef)value;
        else [layer setValue:value forKey:key];
    }];
    for (NSString *key in @[@"contents", @"position", @"bounds"]) [_picture removeAnimationForKey:key];
    if (_picture && TPLensLooksLikeGlass(s)) {
        CFTimeInterval began = CACurrentMediaTime(), spent;
        CGRect place;
        CGImageRef image = TPLensPicture(_input, s, &_form, _input.scale, &place);
        _picture.contents = (__bridge id)image;
        _picture.position = place.origin;
        _picture.bounds = (CGRect){ CGPointZero, place.size };
        CGImageRelease(image);
        spent = CACurrentMediaTime() - began;
        _drawing += spent;
        _slowest = MAX(_slowest, spent);
    }
    [CATransaction commit];
}

// The page is seen where the lens sticks out of the bar. One copy of that strip, taken when the
// finger comes down, has to do: copying it on every frame would be too slow.
- (void)copyPage {
    static int slow;   // twice too slow for this phone: the lens shows the page's plain colour there
    UIView *bar = _bar, *host = bar.superview, *page = nil;
    if (!host || slow >= 2) return;
    CGRect area = CGRectIntersection([bar convertRect:CGRectInset(_form.glass, -16, -16) toView:host], host.bounds);
    if (area.size.width < 2 || area.size.height < 2) return;
    for (UIView *v in host.subviews) {
        if (v == bar) break;
        if (!v.hidden && v.alpha > 0.01 && CGRectContainsRect(v.frame, area)) page = v;
    }
    if (!page) return;
    CFTimeInterval began = CACurrentMediaTime();
    __block BOOL copied = NO;
    NSMutableData *picture = TPLensBitmap(area, 1, ^{ copied = [page drawViewHierarchyInRect:page.frame afterScreenUpdates:NO]; });
    _copying = CACurrentMediaTime() - began;
    if (_copying > 0.04) slow++;
    if (!copied || !picture) return;
    _page = picture;
    _form.page = [bar convertRect:area fromView:host];
    _input.page = _page.bytes;
    _input.pageWidth = (int)ceil(area.size.width);
    _input.pageHeight = (int)ceil(area.size.height);
    _input.pageStride = _input.pageWidth * 4;
}

// The icons as the lens needs them. Drawing them takes longer than anything else when a finger comes
// down, so they are only drawn again when they have changed.
- (BOOL)drawIcons {
    NSArray *looks = self.looks ? self.looks() : nil;
    if (looks && [looks isEqual:_drawnLooks]) return YES;
    _drawnLooks = nil;
    CGFloat scale = _input.scale;
    CGRect whole = CGRectMake(0, 0, _input.width, _input.height);
    __block CGFloat reach = 0;
    _icons = TPLensBitmap(whole, scale, ^{ reach = self.draw(YES, kTPLensZoom); });
    _reach = (reach + 1) * scale;
    _outlineIcons = [self imageWithIcons:TPLensBitmap(whole, scale, ^{ self.draw(NO, 1); })];
    _filledIcons = [self imageWithIcons:TPLensBitmap(whole, scale, ^{ self.draw(YES, 1); })];
    float middles[16];
    int count = 0;
    for (UIButton *tab in self.tabs) if (count < 16) middles[count++] = [self middleOf:tab];
    _centers = [NSMutableData dataWithLength:_input.iconsWidth * sizeof(float)];
    TPLensFillCenters(_centers.mutableBytes, _input.iconsWidth, middles, count, scale);
    if (!_icons || !_outlineIcons || !_filledIcons) return NO;
    _drawnLooks = looks;
    return YES;
}

- (id)imageWithIcons:(NSData *)icons {
    if (!icons) return nil;
    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)icons);
    id image = CFBridgingRelease(TPLensImage(provider, _input.iconsWidth, _input.iconsHeight));
    CGDataProviderRelease(provider);
    return image;
}

- (CALayer *)layerWithIcons:(id)image {
    CALayer *layer = [CALayer layer];
    layer.contents = image;
    layer.frame = CGRectMake(0, 0, _input.iconsWidth / _input.scale, _input.iconsHeight / _input.scale);
    CAShapeLayer *mask = [CAShapeLayer layer];
    mask.fillRule = kCAFillRuleEvenOdd;
    mask.contentsScale = _input.scale;
    layer.mask = mask;
    return layer;
}

// Puts the lens and copies of the icons on the bar.
- (BOOL)start {
    UIView *bar = _bar;
    TPGlassView *glass = _glass;
    if (_over) return YES;
    if (CGRectIsNull(_home) || !bar.window || !glass || !self.tabs.count || !self.draw || !self.cover) return NO;
    CFTimeInterval began = CACurrentMediaTime();
    CGSize size = glass.bounds.size;
    CGFloat scale = bar.window.screen.scale;
    _copying = _drawing = _slowest = _planning = 0;
    _ticks = _late = _landed = 0;

    _form = (TPLensForm){ .glass = glass.frame, .flat = _home.size, .lens = CGSizeMake(_home.size.width + 19, size.height + 8) };
    _input = (TPLensInput){ .width = size.width, .height = size.height, .scale = scale,
        .iconsWidth = (int)ceil(size.width * scale), .iconsHeight = (int)ceil(size.height * scale),
        .dark = bar.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark };
    _input.iconsStride = _input.iconsWidth * 4;
    if (![self drawIcons]) return NO;
    _input.icons = _icons.bytes;
    _input.reach = _reach;
    _input.centers = _centers.bytes;
    [self copyPage];

    _over = [[UIView alloc] initWithFrame:_form.glass];
    _over.userInteractionEnabled = NO;
    _outlines = [self layerWithIcons:_outlineIcons];
    _chosen = [self layerWithIcons:_filledIcons];
    _picture = [CALayer layer];
    _picture.anchorPoint = CGPointZero;
    for (CALayer *layer in @[_outlines, _chosen, _picture]) [_over.layer addSublayer:layer];
    [bar insertSubview:_over aboveSubview:glass];   // under the tabs, so their badges stay on top
    self.cover(YES);
    _preparing = CACurrentMediaTime() - began - _copying;
    return YES;
}

// Takes them off again.
- (void)stop {
    _turn++;
    _held = _waits = NO;
    _frames = 0;
    [_link invalidate];
    _link = nil;
    if (_staticTouch) {
        _staticTouch = NO;
        [self rest];
    }
    if (!_over) return;
    [_over removeFromSuperview];
    _over = nil;
    _outlines = _chosen = _picture = nil;
    _page = nil;
    if (self.cover) self.cover(NO);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [_glow removeAllAnimations];
    _glow.opacity = 0;
    [_bar.layer removeAnimationForKey:@"sublayerTransform"];
    _bar.layer.sublayerTransform = CATransform3DIdentity;
    [self rest];
    [CATransaction commit];
}

#pragma mark Under a finger

// From here on _now is where the lens is, also in the middle of a landing.
- (void)leaveLanding {
    if (_frames) _now = _landing[(int)TPLensLimit((CACurrentMediaTime() - _landingBegan) / kTPLensFrame, 0, _frames - 1)];
    _frames = 0;
    _waits = NO;
    _turn++;
}

- (void)dealloc {
    [_link invalidate];
}

- (void)motionPreferenceChanged:(NSNotification *)note {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self motionPreferenceChanged:note]; });
        return;
    }
    if (!_over || !UIAccessibilityIsReduceMotionEnabled()) return;
    // Stop any landing immediately. Keep an in-progress gesture and its selected target.
    BOOL tracking = _held;
    [self stop];
    if (tracking) {
        _staticTouch = _held = YES;
        [self showStaticTab];
    }
}

- (void)showStaticTab {
    UIButton *tab = [self tabNear:_finger];
    if (!tab) return;
    CGFloat x = [self middleOf:tab];
    if (_now.x == x) return;
    _now = (TPLensState){ .x = x };
    [self show:&_now];
}

- (BOOL)fingerDown:(CGPoint)point {
    if (!CGRectContainsPoint(CGRectInset(_glass.frame, -8, -8), point)) return NO;   // the + that stays when the bar hides
    if (UIAccessibilityIsReduceMotionEnabled()) {
        if (CGRectIsNull(_home) || !_bar.window || !self.tabs.count) return NO;
        [self stop];
        _staticTouch = _held = YES;
        [self fingerMoved:point.x];
        return YES;
    }
    [self leaveLanding];
    if (![self start]) return NO;
    _held = YES;
    [_link invalidate];
    _link = [CADisplayLink displayLinkWithTarget:[TPTabLensLinkProxy proxyFor:self] selector:@selector(tick:)];
    _link.preferredFrameRateRange = CAFrameRateRangeMake(60, 120, 120);
    _tick = 0;
    [self fingerMoved:point.x];
    _down = _finger;
    [self show:&_now];
    [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    return YES;
}

// Up to the outer tabs, and with some resistance a few points further.
- (void)fingerMoved:(CGFloat)x {
    CGFloat low = CGFLOAT_MAX, high = -CGFLOAT_MAX;
    for (UIButton *tab in self.tabs) { low = MIN(low, [self middleOf:tab]); high = MAX(high, [self middleOf:tab]); }
    if (!_held || low > high) return;
    x -= _glass.frame.origin.x;
    CGFloat within = TPLensLimit(x, low, high);
    _finger = within + TPLensLimit((x - within) * 0.12, -5, 5);
    if (_staticTouch) { [self showStaticTab]; return; }
    _link.paused = NO;
}

- (void)tick:(CADisplayLink *)link {
    if (!_bar.window) { [self stop]; return; }
    CFTimeInterval usual = link.targetTimestamp - link.timestamp, time = _tick ? link.timestamp - _tick : usual;
    _ticks++;
    if (time > usual * 1.5) _late++;
    _tick = _beat = link.timestamp;
    double leans = _finger - _down;
    _now.lean += (leans - _now.lean) * TPLensLimit(time * 25, 0, 1);
    TPLensAdvance(&_now, _finger, YES, time);
    [self show:&_now];
    if (!TPLensAtRest(&_now, _finger, YES) || fabs(leans - _now.lean) > 0.5) return;
    link.paused = YES;   // until the finger moves
    _tick = 0;
}

- (void)fingerUp:(BOOL)opens {
    UIButton *tab = _held ? [self tabNear:_finger] : nil;
    if (!tab) return;
    if (_staticTouch) {
        // Keep the mark on the target until Threads selects a tab or the wait expires.
        _staticTouch = _held = NO;
        _waits = YES;
        [self showStaticTab];
    } else {
        [self letGoOver:[self middleOf:tab]];
        // Threads can be busy for a moment when it opens a tab. The landing is on its way before that.
        [CATransaction flush];
    }
    if (opens && !tab.selected && self.open) self.open(tab);
    // Not every tab stays selected: the + opens a new post. Then the mark goes back.
    [self after:0.4 do:^(TPTabLens *me) {
        if (!me->_waits) { [me goHome]; return; }
        me->_waits = NO;
        [me rest];
    }];
}

- (void)fingerLost {
    if (_held) [self letGoOver:CGRectGetMidX(_home)];
}

- (void)letGoOver:(CGFloat)x {
    if (_staticTouch) { [self stop]; return; }
    _held = NO;
    [_link invalidate];
    _link = nil;
    [self landAt:x];
}

- (BOOL)goHome {
    CGFloat x = CGRectGetMidX(_home);
    if (!_frames || fabs(_goal - x) < 1) return NO;
    [self landAt:x];
    return YES;
}

- (void)after:(NSTimeInterval)delay do:(void (^)(TPTabLens *me))work {
    NSUInteger turn = _turn;
    __weak TPTabLens *weak = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        TPTabLens *me = weak;
        if (me && me->_turn == turn) work(me);
    });
}

#pragma mark Landing

// Calculates the whole way at once and hands it to the system, which plays it however busy Threads is.
- (void)landAt:(CGFloat)x {
    if (UIAccessibilityIsReduceMotionEnabled()) { [self stop]; return; }
    [self leaveLanding];
    if (![self start]) { [self rest]; return; }
    CFTimeInterval began = CACurrentMediaTime();
    _goal = x;
    _now.landed = 0;
    while (_frames < kTPLensMaxFrames - 1 && (_frames < 2 || !TPLensAtRest(&_now, x, NO))) {
        _landing[_frames++] = _now;
        TPLensAdvance(&_now, x, NO, kTPLensFrame);
    }
    _now = _landing[_frames++] = (TPLensState){ .x = x };

    // The pictures of the lens, on all cores. Coarser ones when that would still hold Threads up.
    TPLensState *states = _landing;
    CGImageRef *images = calloc(_frames, sizeof(CGImageRef));
    CGRect *places = calloc(_frames, sizeof(CGRect));
    int drawn = 0;
    for (int i = 0; i < _frames; i++) if (TPLensLooksLikeGlass(&states[i])) drawn++;
    TPLensInput input = _input;
    TPLensForm form = _form;
    CGFloat fine = drawn * _drawing / MAX(_ticks, 1) / 3 > 0.03 ? MIN(input.scale, 2) : input.scale;
    dispatch_apply(_frames, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^(size_t i) {
        if (TPLensLooksLikeGlass(&states[i])) images[i] = TPLensPicture(input, &states[i], &form, fine, &places[i]);
    });

    NSMutableArray<CALayer *> *layers = [NSMutableArray array];
    NSMutableArray<NSString *> *keys = [NSMutableArray array];
    NSMutableArray<NSMutableArray *> *values = [NSMutableArray array];
    NSMutableArray<NSNumber *> *times = [NSMutableArray array];
    int last = -1;
    for (int i = _frames - 1; i >= 0; i--) if (images[i]) last = i;   // the first one: hidden until its time
    for (int i = 0; i < _frames; i++) {
        __block NSUInteger n = 0;
        TPLensSetter add = ^(CALayer *layer, NSString *key, id value) {
            if (i == 0) {
                [layers addObject:layer];
                [keys addObject:key];
                [values addObject:[NSMutableArray array]];
            }
            [values[n++] addObject:value];
        };
        [self look:&states[i] set:add];
        if (images[i]) last = i;
        if (last >= 0) {
            add(_picture, @"contents", (__bridge id)images[last]);
            add(_picture, @"position", [NSValue valueWithCGPoint:places[last].origin]);
            add(_picture, @"bounds", [NSValue valueWithCGRect:(CGRect){ CGPointZero, places[last].size }]);
        }
        [times addObject:@((double)i / _frames)];
    }
    [times addObject:@1];
    for (int i = 0; i < _frames; i++) CGImageRelease(images[i]);
    free(images);
    free(places);

    [CATransaction begin];
    [self show:&_now];
    // Half a frame early, so the screen always finds itself in the middle of a step.
    CFTimeInterval now = CACurrentMediaTime(), length = _frames * kTPLensFrame;
    _landingBegan = now - _beat < 1 ? _beat + (ceil((now - _beat) / kTPLensFrame) - 0.5) * kTPLensFrame : now;
    for (NSUInteger n = 0; n < layers.count; n++) {
        CAKeyframeAnimation *way = [CAKeyframeAnimation animationWithKeyPath:keys[n]];
        way.calculationMode = kCAAnimationDiscrete;
        way.values = values[n];
        way.keyTimes = times;
        way.duration = length;
        way.beginTime = [layers[n] convertTime:_landingBegan fromLayer:nil];
        way.fillMode = kCAFillModeBackwards;
        [layers[n] addAnimation:way forKey:keys[n]];
    }
    [CATransaction commit];
    _landed += drawn;
    _planning = MAX(_planning, CACurrentMediaTime() - began);
    [self after:_landingBegan + length - now do:^(TPTabLens *me) {
        if ([me goHome]) return;
        TPLogWrite(@"glass", [NSString stringWithFormat:@"lens: %d frames, %d late, prepared in %.1f ms, page %.1f ms, drawing %.1f ms, at most %.1f ms, "
                              "landing %d pictures in %.1f ms", me->_ticks, me->_late, me->_preparing * 1000, me->_copying * 1000,
                              me->_drawing * 1000 / MAX(me->_ticks, 1), me->_slowest * 1000, me->_landed, me->_planning * 1000]);
        [me stop];
    }];
}

@end
