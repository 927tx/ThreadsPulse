#import "TPWelcomeViewController.h"
#import "TPSettingsViewController.h"
#import "TPLocalization.h"
#import "TPPrefs.h"
#import "TPUI.h"

static NSString *const kTPWelcomeShownKey = @"tp_welcome_shown";
static NSString *const kTPWhatsNewKey     = @"tp_whats_new_seen";
static NSString *const kTPWhatsNewVersion = @"1.38";   // bump with each release that has a What's New

@interface TPWelcomeViewController ()
@property (nonatomic) BOOL whatsNew;
@end

@implementation TPWelcomeViewController {
    UIView *_badge;
    NSMutableArray<UIView *> *_animated;
    NSHashTable<UILabel *> *_wrapping;
    NSArray<UIView *> *_pages;   // What's New: the cards of each tab
    UIStackView *_pageStack;     // holds the chosen tab's cards, inside the scroll view
    BOOL _didAnimateIn;
}

+ (void)present { [self presentMarkingShown:NO whatsNew:NO attempt:0]; }
+ (void)presentWhatsNew { [self presentMarkingShown:NO whatsNew:YES attempt:0]; }

// Shown once: the welcome screen on a new install, otherwise What's New once per release.
// Retries a few times if another view controller is being presented at launch.
+ (void)presentIfNeeded {
    NSUserDefaults *d = [TPPrefs defaults];
    // Updated from a version before 1.36 (the welcome was already seen on an earlier install):
    // mark this release's new settings in the settings until they've been seen. Not on a new
    // install, where everything is new. Decided once, on the first launch of this version.
    if (![d objectForKey:@"tp_new_badges_1_36"])
        [d setBool:[TPPrefs boolForKey:kTPWelcomeShownKey] forKey:@"tp_new_badges_1_36"];
    BOOL whatsNew = NO;
    if ([TPPrefs boolForKey:kTPWelcomeShownKey]) {
        if ([[d stringForKey:kTPWhatsNewKey] isEqualToString:kTPWhatsNewVersion]) return;
        whatsNew = YES;
    } else {
        [d setObject:kTPWhatsNewVersion forKey:kTPWhatsNewKey];   // a new install doesn't need What's New too
    }
    static BOOL scheduled;
    if (scheduled) return;
    scheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        scheduled = NO;
        [self presentMarkingShown:YES whatsNew:whatsNew attempt:0];
    });
}

+ (void)presentMarkingShown:(BOOL)mark whatsNew:(BOOL)whatsNew attempt:(NSInteger)attempt {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (mark && !whatsNew && [TPPrefs boolForKey:kTPWelcomeShownKey]) return;
        UIViewController *top = TPTopViewController();
        if ([top isKindOfClass:self]) return;
        BOOL busy = !top || !top.view.window || top.isBeingPresented || top.isBeingDismissed
                 || [top isKindOfClass:[UIAlertController class]];
        if (busy) {
            if (attempt >= 5) return;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [self presentMarkingShown:mark whatsNew:whatsNew attempt:attempt + 1];
            });
            return;
        }
        TPWelcomeViewController *vc = [self new];
        vc.whatsNew = whatsNew;
        vc.modalPresentationStyle = UIModalPresentationFullScreen;
        [top presentViewController:vc animated:YES completion:^{
            if (!mark) return;
            if (whatsNew) [[TPPrefs defaults] setObject:kTPWhatsNewVersion forKey:kTPWhatsNewKey];
            else [TPPrefs setBool:YES forKey:kTPWelcomeShownKey];
        }];
    });
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [TPUI pageColor];
    self.view.tintColor = [TPUI accent];
    _animated = [NSMutableArray array];
    _wrapping = [NSHashTable weakObjectsHashTable];

    UIScrollView *scroll = [UIScrollView new];
    scroll.alwaysBounceVertical = YES;
    scroll.showsVerticalScrollIndicator = NO;
    UIStackView *stack = [UIStackView new];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    UIView *bottom = [UIView new];
    for (UIView *v in @[scroll, stack, bottom]) v.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:scroll];
    [scroll addSubview:stack];
    [self.view addSubview:bottom];

    UIView *hero = [self heroView];
    UIStackView *head = nil;   // What's New: the title and the tabs stay in place above the scrolling cards
    if (self.whatsNew) {
        head = [[UIStackView alloc] initWithArrangedSubviews:@[hero]];
        head.axis = UILayoutConstraintAxisVertical;
        head.spacing = [self compact] ? 20 : 28;
        head.translatesAutoresizingMaskIntoConstraints = NO;
        [self.view addSubview:head];
        [self addWhatsNewTabsTo:head pagesTo:stack];
    } else {
    [stack addArrangedSubview:hero];
    [stack setCustomSpacing:28 afterView:hero];

    UILabel *heading = [UILabel new];
    heading.text = TPL(@"How to Open Settings");
    heading.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    heading.textColor = UIColor.secondaryLabelColor;
    [stack addArrangedSubview:[self inset:heading by:4]];
    [stack setCustomSpacing:8 afterView:stack.arrangedSubviews.lastObject];

    [stack addArrangedSubview:[self cardWithSymbol:@"gearshape"
                                             title:TPL(@"From Threads Settings")
                                            detail:TPL(@"Open Threads settings, then tap “Pulse” at the top right")]];
    [stack addArrangedSubview:[self cardWithSymbol:@"hand.raised"
                                             title:TPL(@"Three-Finger Long Press")
                                            detail:TPL(@"Press anywhere with three fingers for 1 second")]];
    [stack addArrangedSubview:[self cardWithSymbol:@"house"
                                             title:TPL(@"Long-Press the Home Tab")
                                            detail:TPL(@"Long-press the Home tab at the bottom")]];

    UILabel *note = [UILabel new];
    note.text = TPL(@"You can see this screen again under Advanced");
    note.font = [UIFont systemFontOfSize:13];
    note.textColor = UIColor.tertiaryLabelColor;
    [self wrap:note];
    note.textAlignment = NSTextAlignmentCenter;
    [stack setCustomSpacing:16 afterView:stack.arrangedSubviews.lastObject];
    [stack addArrangedSubview:note];
    [_animated addObject:note];
    }

    UIButton *primary = [UIButton buttonWithType:UIButtonTypeCustom];
    [primary setTitle:TPL(self.whatsNew ? @"Get Started" : @"Open ThreadsPulse Settings")
             forState:UIControlStateNormal];
    [primary setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [primary setTitleColor:[UIColor colorWithWhite:1 alpha:0.6] forState:UIControlStateHighlighted];
    primary.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    primary.backgroundColor = [TPUI accent];
    primary.layer.cornerRadius = 14;
    primary.layer.cornerCurve = kCACornerCurveContinuous;
    __weak typeof(self) weakSelf = self;
    BOOL whatsNew = self.whatsNew;
    [primary addAction:[UIAction actionWithHandler:^(UIAction *a) {
        [TPUI hapticLight];
        if (whatsNew) {
            [weakSelf dismissViewControllerAnimated:YES completion:nil];
            return;
        }
        [weakSelf dismissViewControllerAnimated:YES completion:^{ [TPSettingsViewController present]; }];
    }] forControlEvents:UIControlEventTouchUpInside];

    UIButton *later = [UIButton buttonWithType:UIButtonTypeCustom];
    [later setTitle:TPL(@"Maybe Later") forState:UIControlStateNormal];
    [later setTitleColor:[TPUI accentIcon] forState:UIControlStateNormal];
    [later setTitleColor:[[TPUI accentIcon] colorWithAlphaComponent:0.5] forState:UIControlStateHighlighted];
    later.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
    [later addAction:[UIAction actionWithHandler:^(UIAction *a) {
        [weakSelf dismissViewControllerAnimated:YES completion:nil];
    }] forControlEvents:UIControlEventTouchUpInside];

    if (self.whatsNew) later.hidden = YES;
    for (UIView *v in @[primary, later]) { v.translatesAutoresizingMaskIntoConstraints = NO; [bottom addSubview:v]; }
    [_animated addObject:bottom];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    // Just below required: only the 520 pt cap (iPad) may make them narrower. At the default high
    // priority a long line of text could push the cards wider than the screen.
    NSLayoutConstraint *fill = [stack.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-40];
    fill.priority = UILayoutPriorityRequired - 1;
    NSLayoutConstraint *bottomFill = [bottom.widthAnchor constraintEqualToAnchor:safe.widthAnchor constant:-40];
    bottomFill.priority = UILayoutPriorityRequired - 1;
    if (head) {
        NSLayoutConstraint *headFill = [head.widthAnchor constraintEqualToAnchor:safe.widthAnchor constant:-40];
        headFill.priority = UILayoutPriorityRequired - 1;
        [NSLayoutConstraint activateConstraints:@[
            [head.topAnchor constraintEqualToAnchor:safe.topAnchor constant:[self compact] ? 20 : 36],
            [head.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
            [head.widthAnchor constraintLessThanOrEqualToConstant:520],
            headFill,
        ]];
    }
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:head ? head.bottomAnchor : self.view.topAnchor constant:head ? 8 : 0],
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:bottom.topAnchor constant:-8],

        [scroll.contentLayoutGuide.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor],
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:head ? 8 : 36],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-16],
        [stack.centerXAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.centerXAnchor],
        [stack.widthAnchor constraintLessThanOrEqualToConstant:520],
        fill,

        [bottom.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
        [bottom.widthAnchor constraintLessThanOrEqualToConstant:520],
        bottomFill,
        [bottom.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-8],

        [primary.topAnchor constraintEqualToAnchor:bottom.topAnchor],
        [primary.leadingAnchor constraintEqualToAnchor:bottom.leadingAnchor],
        [primary.trailingAnchor constraintEqualToAnchor:bottom.trailingAnchor],
        [primary.heightAnchor constraintEqualToConstant:52],
        [later.topAnchor constraintEqualToAnchor:primary.bottomAnchor constant:whatsNew ? 0 : 4],
        [later.centerXAnchor constraintEqualToAnchor:bottom.centerXAnchor],
        [later.heightAnchor constraintEqualToConstant:whatsNew ? 0 : 44],
        [later.bottomAnchor constraintEqualToAnchor:bottom.bottomAnchor],
    ]];
}

// What's New is split into tabs, so only a few cards show at a time.
- (void)addWhatsNewTabsTo:(UIStackView *)head pagesTo:(UIStackView *)stack {
    UISegmentedControl *tabs = [[UISegmentedControl alloc] initWithItems:@[TPL(@"New Features"), TPL(@"Improvements"), TPL(@"Fixes")]];
    tabs.selectedSegmentIndex = 0;
    [tabs addTarget:self action:@selector(tabChanged:) forControlEvents:UIControlEventValueChanged];
    [tabs.heightAnchor constraintEqualToConstant:36].active = YES;
    [head addArrangedSubview:tabs];
    [_animated addObject:tabs];

    // The glass cards show on every iOS version; the line above them says which ones have the switch.
    NSArray<UIView *> *added = @[
        [self tabNote:TPL(@"These features are for iOS 16 to iOS 18, with Liquid Glass Tab Bar turned on")],
        [self cardWithSymbol:@"hand.draw" title:TPL(@"Slide to Switch Tabs")
            detail:TPL(@"Slide left or right on the glass tab bar, then let go over a tab to open it")],
        [self cardWithSymbol:@"magnifyingglass" title:TPL(@"Glass Lens")
            detail:TPL(@"The mark of the selected tab becomes a lens that follows your finger and enlarges the icons. Taps, double taps and long presses work as before")],
    ];
    NSUInteger shown = _animated.count;   // only the first tab's note and cards slide in when the page opens
    NSArray<UIView *> *improved = @[
        [self cardWithSymbol:@"film" title:TPL(@"Video Conversion")
            detail:TPL(@"Picks the decoding method each iPhone supports, and handles P3 wide-gamut and HDR videos better")],
        [self cardWithSymbol:@"link" title:TPL(@"Remove URL Tracking")
            detail:TPL(@"Supports redirect links that contain Chinese or special characters")],
        [self cardWithSymbol:@"person.text.rectangle" title:TPL(@"Author Info")
            detail:TPL(@"Updates right away when you change the plugin's language")],
    ];
    NSArray<UIView *> *fixed = @[
        [self tabNote:TPL(@"These problems are fixed in this version")],
        [self cardWithSymbol:@"arrow.down.circle" title:TPL(@"Media Download") lines:@[
            TPL(@"Threads could crash while converting some VP9 videos on iPhone 12 and other older models"),
            TPL(@"A canceled download could still try to save to Photos again"),
            TPL(@"Canceled downloads could leave temporary files behind"),
            TPL(@"The kept file could be replaced even when Download Again failed"),
            TPL(@"A failed conversion could hold up the downloads after it"),
            TPL(@"Only 500 records were kept with History Retention set to Unlimited"),
            TPL(@"The download progress at the top could be out of place after rotating the screen"),
            TPL(@"A download finished in the background could show as failed in the history"),
            TPL(@"Downloads in the queue could stop while Threads was in the background"),
            TPL(@"A download finished in the background could be missing its thumbnail or kept file"),
            TPL(@"The notification for a conversion finished in the background could come late or not at all")]],
        [self cardWithSymbol:@"eye.slash" title:TPL(@"Hide Seen Status") lines:@[
            TPL(@"Show Seen When You Reply might not work after switching accounts"),
            TPL(@"Switching chats quickly could mix up their Seen settings")]],
        [self cardWithSymbol:@"play.slash" title:[NSString stringWithFormat:@"%@ · %@", TPL(@"Disable Autoplay"), TPL(@"Keep Feed Position")] lines:@[
            TPL(@"With Disable Autoplay on, tapping a video in a post with several could play a different one"),
            TPL(@"Keep Feed Position might not work when leaving and reopening Threads several times in a row")]],
        [self cardWithSymbol:@"textformat" title:[NSString stringWithFormat:@"%@ · %@", TPL(@"Author Info"), TPL(@"Font")] lines:@[
            TPL(@"Default Name Badge didn't show when it was the only option turned on"),
            TPL(@"Text could be enlarged twice when memory ran low"),
            TPL(@"A deleted imported font still appeared among the iOS fonts")]],
        [self cardWithSymbol:@"ellipsis.circle" title:TPL(@"Other") lines:@[
            TPL(@"Quickly toggling some switches in the settings could crash Threads"),
            TPL(@"The settings page kept the old language after importing a backup in another one"),
            TPL(@"The Safari extension could interrupt sign-in and authorization pages (only in IPAs that include it)")]],
    ];
    [_animated removeObjectsInRange:NSMakeRange(shown, _animated.count - shown)];

    NSMutableArray<UIView *> *pages = [NSMutableArray array];
    for (NSArray<UIView *> *cards in @[added, improved, fixed]) {
        UIStackView *page = [[UIStackView alloc] initWithArrangedSubviews:cards];
        page.axis = UILayoutConstraintAxisVertical;
        page.spacing = 12;
        [pages addObject:page];
    }
    _pages = pages;
    _pageStack = stack;
    [stack addArrangedSubview:pages[0]];
}

// The small line above a tab's cards.
- (UIView *)tabNote:(NSString *)text {
    UILabel *note = [UILabel new];
    note.text = text;
    note.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    note.textColor = UIColor.secondaryLabelColor;
    [self wrap:note];
    return [self inset:note by:4];
}

// The chosen tab's cards take the place of the ones shown, starting at their top.
- (void)tabChanged:(UISegmentedControl *)tabs {
    UIView *page = _pages[(NSUInteger)tabs.selectedSegmentIndex];
    [_pageStack.arrangedSubviews.lastObject removeFromSuperview];
    [_pageStack addArrangedSubview:page];
    [self.view layoutIfNeeded];   // gives the new labels a width, which viewDidLayoutSubviews then wraps them to
    [self.view setNeedsLayout];
    [(UIScrollView *)_pageStack.superview setContentOffset:CGPointZero animated:NO];
    page.alpha = 0;
    [UIView animateWithDuration:0.2 animations:^{ page.alpha = 1; }];
}

// What's New keeps its title on screen: on an iPhone SE or 8 it's smaller, to leave room for the cards.
- (BOOL)compact {
    return self.whatsNew && CGRectGetHeight(UIScreen.mainScreen.bounds) < 700;
}

- (UIView *)heroView {
    BOOL compact = [self compact];
    UIView *hero = [UIView new];
    _badge = [UIView new];
    _badge.backgroundColor = [TPUI accent];
    _badge.layer.cornerRadius = compact ? 17 : 22;
    _badge.layer.cornerCurve = kCACornerCurveContinuous;
    _badge.layer.shadowColor = [TPUI accent].CGColor;
    _badge.layer.shadowOpacity = 0.45;
    _badge.layer.shadowRadius = 18;
    _badge.layer.shadowOffset = CGSizeMake(0, 8);
    UIImageView *glyph = [[UIImageView alloc] initWithImage:
        [UIImage systemImageNamed:@"waveform.path.ecg"
                withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:compact ? 28 : 36 weight:UIImageSymbolWeightSemibold]]];
    glyph.tintColor = UIColor.whiteColor;
    glyph.contentMode = UIViewContentModeCenter;

    UILabel *title = [UILabel new];
    title.text = self.whatsNew ? [NSString stringWithFormat:TPL(@"What's New in ThreadsPulse %@"), kTPWhatsNewVersion]
                               : TPL(@"Welcome to ThreadsPulse");
    title.font = [UIFont systemFontOfSize:self.whatsNew ? 24 : 28 weight:UIFontWeightBold];
    title.textColor = UIColor.labelColor;
    title.textAlignment = NSTextAlignmentCenter;
    title.adjustsFontSizeToFitWidth = YES;
    title.minimumScaleFactor = 0.8;

    UILabel *subtitle = [UILabel new];
    subtitle.text = TPL(self.whatsNew ? @"Updated to the latest version" : @"ThreadsPulse is installed and running");
    subtitle.font = [UIFont systemFontOfSize:16];
    subtitle.textColor = UIColor.secondaryLabelColor;
    subtitle.textAlignment = NSTextAlignmentCenter;
    for (UILabel *l in @[title, subtitle]) [self wrap:l];

    for (UIView *v in @[_badge, glyph, title, subtitle]) v.translatesAutoresizingMaskIntoConstraints = NO;
    [hero addSubview:_badge];
    [_badge addSubview:glyph];
    [hero addSubview:title];
    [hero addSubview:subtitle];
    [NSLayoutConstraint activateConstraints:@[
        [_badge.topAnchor constraintEqualToAnchor:hero.topAnchor],
        [_badge.centerXAnchor constraintEqualToAnchor:hero.centerXAnchor],
        [_badge.widthAnchor constraintEqualToConstant:compact ? 64 : 84],
        [_badge.heightAnchor constraintEqualToConstant:compact ? 64 : 84],
        [glyph.centerXAnchor constraintEqualToAnchor:_badge.centerXAnchor],
        [glyph.centerYAnchor constraintEqualToAnchor:_badge.centerYAnchor],
        [title.topAnchor constraintEqualToAnchor:_badge.bottomAnchor constant:compact ? 16 : 24],
        [title.leadingAnchor constraintEqualToAnchor:hero.leadingAnchor],
        [title.trailingAnchor constraintEqualToAnchor:hero.trailingAnchor],
        [subtitle.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:8],
        [subtitle.leadingAnchor constraintEqualToAnchor:hero.leadingAnchor],
        [subtitle.trailingAnchor constraintEqualToAnchor:hero.trailingAnchor],
        [subtitle.bottomAnchor constraintEqualToAnchor:hero.bottomAnchor],
    ]];
    [_animated addObject:hero];
    return hero;
}

- (UIView *)cardWithSymbol:(NSString *)symbol title:(NSString *)titleText detail:(NSString *)detailText {
    return [self cardWithSymbol:symbol title:titleText detail:detailText lines:nil];
}

- (UIView *)cardWithSymbol:(NSString *)symbol title:(NSString *)titleText lines:(NSArray<NSString *> *)lines {
    return [self cardWithSymbol:symbol title:titleText detail:nil lines:lines];
}

// One line of detail sits beside the icon; a list goes below the icon and title, using the card's full width.
- (UIView *)cardWithSymbol:(NSString *)symbol title:(NSString *)titleText detail:(NSString *)detailText lines:(NSArray<NSString *> *)lines {
    UIView *card = [UIView new];
    card.backgroundColor = [TPUI cardColor];
    card.layer.cornerRadius = 16;
    card.layer.cornerCurve = kCACornerCurveContinuous;

    UIView *tile = [UIView new];
    tile.backgroundColor = [[TPUI accent] colorWithAlphaComponent:0.16];
    tile.layer.cornerRadius = lines ? 9 : 11;
    tile.layer.cornerCurve = kCACornerCurveContinuous;
    UIImageView *icon = [[UIImageView alloc] initWithImage:
        [UIImage systemImageNamed:symbol
                withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:lines ? 15 : 19 weight:UIImageSymbolWeightMedium]]];
    icon.tintColor = [TPUI accentIcon];
    icon.contentMode = UIViewContentModeCenter;

    UILabel *title = [UILabel new];
    title.text = titleText;
    title.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    title.textColor = UIColor.labelColor;
    UILabel *detail = [UILabel new];
    detail.text = detailText;
    detail.font = [UIFont systemFontOfSize:14];
    detail.textColor = UIColor.secondaryLabelColor;
    for (UILabel *l in @[title, detail]) [self wrap:l];
    if (lines) {
        NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new];
        ps.headIndent = ceil([@"• " sizeWithAttributes:@{ NSFontAttributeName: detail.font }].width);   // wrapped text starts after the bullet
        ps.paragraphSpacing = 4;
        detail.attributedText = [[NSAttributedString alloc] initWithString:[@"• " stringByAppendingString:[lines componentsJoinedByString:@"\n• "]]
            attributes:@{ NSFontAttributeName: detail.font, NSForegroundColorAttributeName: detail.textColor, NSParagraphStyleAttributeName: ps }];
    }

    for (UIView *v in @[tile, icon, title, detail]) v.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:tile];
    [tile addSubview:icon];
    [card addSubview:title];
    [card addSubview:detail];

    [NSLayoutConstraint activateConstraints:@[
        [tile.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
        [tile.widthAnchor constraintEqualToConstant:lines ? 32 : 42],
        [tile.heightAnchor constraintEqualToAnchor:tile.widthAnchor],
        [icon.centerXAnchor constraintEqualToAnchor:tile.centerXAnchor],
        [icon.centerYAnchor constraintEqualToAnchor:tile.centerYAnchor],
        [title.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16],
        [detail.trailingAnchor constraintEqualToAnchor:title.trailingAnchor],
        [detail.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-14],
    ]];
    [NSLayoutConstraint activateConstraints:lines ? @[
        [tile.topAnchor constraintEqualToAnchor:card.topAnchor constant:14],
        [title.centerYAnchor constraintEqualToAnchor:tile.centerYAnchor],
        [title.leadingAnchor constraintEqualToAnchor:tile.trailingAnchor constant:12],
        [detail.topAnchor constraintEqualToAnchor:tile.bottomAnchor constant:10],
        [detail.leadingAnchor constraintEqualToAnchor:tile.leadingAnchor],
    ] : @[
        [tile.centerYAnchor constraintEqualToAnchor:card.centerYAnchor],
        [title.topAnchor constraintEqualToAnchor:card.topAnchor constant:14],
        [title.leadingAnchor constraintEqualToAnchor:tile.trailingAnchor constant:14],
        [detail.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:3],
        [detail.leadingAnchor constraintEqualToAnchor:title.leadingAnchor],
        [card.heightAnchor constraintGreaterThanOrEqualToConstant:70],
    ]];
    [_animated addObject:card];
    return card;
}

- (UIView *)inset:(UIView *)view by:(CGFloat)inset {
    UIView *wrap = [UIView new];
    view.translatesAutoresizingMaskIntoConstraints = NO;
    [wrap addSubview:view];
    [NSLayoutConstraint activateConstraints:@[
        [view.topAnchor constraintEqualToAnchor:wrap.topAnchor],
        [view.bottomAnchor constraintEqualToAnchor:wrap.bottomAnchor],
        [view.leadingAnchor constraintEqualToAnchor:wrap.leadingAnchor constant:inset],
        [view.trailingAnchor constraintEqualToAnchor:wrap.trailingAnchor constant:-inset],
    ]];
    [_animated addObject:wrap];
    return wrap;
}

// preferredMaxLayoutWidth is updated on every layout pass so multi-line text wraps correctly on
// every screen width instead of being truncated.
- (void)wrap:(UILabel *)label {
    label.numberOfLines = 0;
    label.lineBreakMode = NSLineBreakByWordWrapping;
    [label setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
    [label setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [_wrapping addObject:label];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    BOOL changed = NO;
    for (UILabel *l in _wrapping.allObjects) {
        CGFloat w = CGRectGetWidth(l.bounds);
        if (w > 0 && fabs(l.preferredMaxLayoutWidth - w) > 0.5) { l.preferredMaxLayoutWidth = w; changed = YES; }
    }
    if (changed) [self.view layoutIfNeeded];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (_didAnimateIn || UIAccessibilityIsReduceMotionEnabled()) return;
    for (UIView *v in _animated) {
        v.alpha = 0;
        v.transform = CGAffineTransformMakeTranslation(0, 18);
    }
    _badge.transform = CGAffineTransformMakeScale(0.6, 0.6);
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (_didAnimateIn) return;
    _didAnimateIn = YES;
    if (UIAccessibilityIsReduceMotionEnabled()) return;
    [_animated enumerateObjectsUsingBlock:^(UIView *v, NSUInteger i, BOOL *stop) {
        [UIView animateWithDuration:0.5 delay:0.06 * i usingSpringWithDamping:0.85 initialSpringVelocity:0.3 options:0
                         animations:^{ v.alpha = 1; v.transform = CGAffineTransformIdentity; } completion:nil];
    }];
    [UIView animateWithDuration:0.7 delay:0.05 usingSpringWithDamping:0.55 initialSpringVelocity:0.6 options:0
                     animations:^{ self->_badge.transform = CGAffineTransformIdentity; } completion:nil];
}

@end
