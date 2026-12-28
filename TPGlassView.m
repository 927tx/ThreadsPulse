#import "TPGlassView.h"
#import "TPGlassMesh.h"

BOOL TPSystemAtLeast(NSInteger major) {
    return [NSProcessInfo.processInfo isOperatingSystemAtLeastVersion:(NSOperatingSystemVersion){ major, 0, 0 }];
}

#pragma mark - What is behind the glass

// Private Core Animation pieces, the same ones UIVisualEffectView is built on. The system
// composites them, so a scrolling feed costs Threads nothing per frame. If anything is missing,
// the glass falls back to a plain UIVisualEffectView.
@interface NSObject (TPGlassPrivate)
+ (id)filterWithType:(NSString *)type;
+ (id)meshTransformWithVertexCount:(NSUInteger)vertexCount
                          vertices:(TPGlassVertex *)vertices
                         faceCount:(NSUInteger)faceCount
                             faces:(TPGlassFace *)faces
                depthNormalization:(NSString *)depthNormalization;
- (void)setSubdivisionSteps:(int)steps;
@end

// Colors, rim and spacing of the tabs are measured on Threads' own glass tab bar in dark mode.
static const CGFloat kTPGlassBlur = 8, kTPGlassSaturation = 1.6;

static Class TPMeshClass(void) { return NSClassFromString(@"CAMutableMeshTransform"); }

// Bending the edge needs iOS 17: the older systems get the frosted version.
BOOL TPGlassCanBend(void) {
    static BOOL can;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        can = TPSystemAtLeast(17) && NSClassFromString(@"CABackdropLayer") &&
              [NSClassFromString(@"CAFilter") respondsToSelector:@selector(filterWithType:)] &&
              [TPMeshClass() respondsToSelector:@selector(meshTransformWithVertexCount:vertices:faceCount:faces:depthNormalization:)];
    });
    return can;
}

@interface TPBackdropView : UIView
@end

@implementation TPBackdropView {
    CGSize _meshSize;
    CGFloat _meshRadius;
}

+ (Class)layerClass { return NSClassFromString(@"CABackdropLayer") ?: CALayer.class; }

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.userInteractionEnabled = NO;
        Class filter = NSClassFromString(@"CAFilter");
        id saturate = [filter filterWithType:@"colorSaturate"], blur = [filter filterWithType:@"gaussianBlur"];
        [saturate setValue:@(kTPGlassSaturation) forKey:@"inputAmount"];
        [blur setValue:@(kTPGlassBlur) forKey:@"inputRadius"];
        [blur setValue:@YES forKey:@"inputNormalizeEdges"];
        if (saturate && blur) self.layer.filters = @[saturate, blur];
        [self.layer setValue:@1 forKey:@"scale"];   // full resolution: the area is small
        self.layer.rasterizationScale = UIScreen.mainScreen.scale;
    }
    return self;
}

- (void)bendForRadius:(CGFloat)radius {
    CGSize size = self.bounds.size;
    if (CGSizeEqualToSize(size, _meshSize) && radius == _meshRadius) return;
    _meshSize = size;
    _meshRadius = radius;
    TPGlassVertex *vertices = calloc(kTPGlassMaxVertices, sizeof(TPGlassVertex));
    TPGlassFace *faces = calloc(kTPGlassMaxFaces, sizeof(TPGlassFace));
    CGFloat band = MIN(15, radius * 0.6);
    int count = vertices && faces ? TPGlassBuildMesh(size.width, size.height, radius, band, band * 1.2, vertices, faces) : 0;
    id mesh = count ? [TPMeshClass() meshTransformWithVertexCount:kTPGlassMaxVertices vertices:vertices
                                                        faceCount:count faces:faces depthNormalization:@"none"] : nil;
    if ([mesh respondsToSelector:@selector(setSubdivisionSteps:)]) [mesh setSubdivisionSteps:0];
    [self.layer setValue:mesh forKey:@"meshTransform"];
    free(vertices);
    free(faces);
}
@end

#pragma mark - Glass

static const CGFloat kTPGlassMargin = 28;   // room for the shadow around the glass

@implementation TPGlassView {
    UIView *_tint;
    TPBackdropView *_bent;          // iOS 17 and newer
    UIVisualEffectView *_frosted;   // older, or when the private pieces are missing
    UIImageView *_edge;             // bright rim and outer shadow, drawn once per size and theme
    NSString *_edgeKey;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.userInteractionEnabled = NO;
        _inside = [UIView new];
        _inside.clipsToBounds = YES;
        // While a parent fades, a group would cut the glass off from what is behind it.
        self.layer.allowsGroupOpacity = _inside.layer.allowsGroupOpacity = NO;
        [self addSubview:_inside];
        if (TPGlassCanBend()) {
            _bent = [TPBackdropView new];
            [_inside addSubview:_bent];
        } else {
            _frosted = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterial]];
            [_inside addSubview:_frosted];
        }
        _tint = [UIView new];
        [_inside addSubview:_tint];
        _edge = [UIImageView new];
        [self addSubview:_edge];
        [self updateTint];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(updateTint)
                                                   name:UIAccessibilityReduceTransparencyStatusDidChangeNotification object:nil];
    }
    return self;
}

- (void)updateTint {
    BOOL solid = UIAccessibilityIsReduceTransparencyEnabled(), frosted = _frosted != nil;
    _bent.hidden = _frosted.hidden = solid;
    _tint.backgroundColor = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *t) {
        BOOL dark = t.userInterfaceStyle == UIUserInterfaceStyleDark;
        // The system's frosted material brings its own tint, so it needs less.
        CGFloat alpha = solid ? 1 : frosted ? 0.18 : dark ? 0.68 : 0.55;
        return [UIColor colorWithWhite:dark ? 0.19 : 1 alpha:alpha];
    }];
}

- (void)setCornerRadius:(CGFloat)radius {
    if (radius == _cornerRadius) return;
    _cornerRadius = radius;
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    if (CGRectIsEmpty(b)) return;
    CGFloat radius = MIN(_cornerRadius, MIN(b.size.width, b.size.height) / 2);
    _inside.frame = b;
    _inside.layer.cornerRadius = radius;
    _bent.frame = _frosted.frame = _tint.frame = b;
    [_bent bendForRadius:radius];
    _edge.frame = CGRectInset(b, -kTPGlassMargin, -kTPGlassMargin);
    [self drawEdgeWithRadius:radius];
}

- (void)traitCollectionDidChange:(UITraitCollection *)previous {
    [super traitCollectionDidChange:previous];
    if ([self.traitCollection hasDifferentColorAppearanceComparedToTraitCollection:previous]) [self setNeedsLayout];
}

- (void)drawEdgeWithRadius:(CGFloat)radius {
    CGSize size = self.bounds.size;
    BOOL dark = self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark;
    NSString *key = [NSString stringWithFormat:@"%.1f %.1f %.1f %d", size.width, size.height, radius, dark];
    if ([key isEqualToString:_edgeKey]) return;
    _edgeKey = key;
    CGRect canvas = CGRectMake(0, 0, size.width + 2 * kTPGlassMargin, size.height + 2 * kTPGlassMargin);
    CGRect glass = CGRectInset(canvas, kTPGlassMargin, kTPGlassMargin);
    UIBezierPath *shape = [UIBezierPath bezierPathWithRoundedRect:glass cornerRadius:radius];
    UIBezierPath *around = [UIBezierPath bezierPathWithRect:canvas];
    [around appendPath:shape];
    around.usesEvenOddFillRule = YES;
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
    _edge.image = [[[UIGraphicsImageRenderer alloc] initWithSize:canvas.size format:format] imageWithActions:^(UIGraphicsImageRendererContext *r) {
        CGContextRef c = r.CGContext;
        // Shadow outside only: under see-through glass it would look like dirt.
        CGContextSaveGState(c);
        [around addClip];
        CGContextSetShadowWithColor(c, CGSizeMake(0, 5), 18, [UIColor colorWithWhite:0 alpha:dark ? 0.1 : 0.16].CGColor);
        [UIColor.blackColor setFill];
        // A little smaller than the glass, so only its shadow reaches the edge.
        [[UIBezierPath bezierPathWithRoundedRect:CGRectInset(glass, 1, 1) cornerRadius:radius - 1] fill];
        CGContextRestoreGState(c);

        // Rim: along the top and the bottom, fading out towards the sides.
        CGContextSaveGState(c);
        [shape addClip];
        CGContextSetLineWidth(c, 2);
        CGContextAddPath(c, shape.CGPath);
        CGContextReplacePathWithStrokedPath(c);
        CGContextClip(c);
        CGFloat strong = dark ? 0.26 : 0.95, weak = dark ? 0 : 0.30;
        NSArray *colors = @[(id)[UIColor colorWithWhite:1 alpha:strong].CGColor, (id)[UIColor colorWithWhite:1 alpha:weak].CGColor,
                            (id)[UIColor colorWithWhite:1 alpha:weak].CGColor, (id)[UIColor colorWithWhite:1 alpha:strong].CGColor];
        CGFloat stops[] = { 0, 0.3, 0.7, 1 };
        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
        CGGradientRef gradient = CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, stops);
        CGContextDrawLinearGradient(c, gradient, glass.origin, CGPointMake(CGRectGetMinX(glass), CGRectGetMaxY(glass)),
                                    kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
        CGGradientRelease(gradient);
        CGColorSpaceRelease(space);
        CGContextRestoreGState(c);

        // Hairline outside it, so white glass on a white page still has an edge.
        CGContextSaveGState(c);
        [around addClip];
        [[UIColor colorWithWhite:0 alpha:dark ? 0.35 : 0.10] setStroke];
        shape.lineWidth = 1;
        [shape stroke];
        CGContextRestoreGState(c);
    }];
}
@end
