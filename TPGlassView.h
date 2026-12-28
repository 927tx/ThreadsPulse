#import <UIKit/UIKit.h>

// The glass itself, without anything about Threads: what is behind it, blurred and bent along the
// edge, with a tint, a rim and a shadow. For iOS 18 and earlier.
#ifdef __cplusplus
extern "C" {
#endif

BOOL TPSystemAtLeast(NSInteger major);
BOOL TPGlassCanBend(void);   // NO: the frosted version, without bent edges

#ifdef __cplusplus
}
#endif

@interface TPGlassView : UIView
@property (nonatomic) CGFloat cornerRadius;
@property (nonatomic, readonly) UIView *inside;   // cut to the shape of the glass, above its tint
@end
