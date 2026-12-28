#import <UIKit/UIKit.h>

@class TPGlassView;

// The mark behind the selected tab, and sliding between the tabs like on iOS 26: a finger on the
// bar lifts the mark off as a lens, the lens follows it, and the tab it is let go over opens.
// Places are given on the glass: 0, 0 is its top left corner.
@interface TPTabLens : NSObject

- (instancetype)initWithBar:(UIView *)bar glass:(TPGlassView *)glass;

@property (nonatomic, copy) NSArray<UIButton *> *tabs;
// Draws what all tabs show into the current context, as outlines or filled, each `zoom` times larger
// around its own middle. Returns how far the largest reaches from its middle, in points.
@property (nonatomic, copy) CGFloat (^draw)(BOOL filled, CGFloat zoom);
// Everything `draw` depends on: while it stays equal, the last pictures are used again. nil: draw every time.
@property (nonatomic, copy) NSArray *(^looks)(void);
@property (nonatomic, copy) void (^cover)(BOOL covered);   // hides the tabs' own icons while the lens draws them
@property (nonatomic, copy) void (^open)(UIButton *tab);   // let go over a tab that isn't selected

// Where the mark of the selected tab belongs. CGRectNull: nowhere.
- (void)markTab:(CGRect)area animated:(BOOL)animated;

- (void)remove;   // puts everything back as it was

@end
