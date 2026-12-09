#import <UIKit/UIKit.h>

// Custom Font: replaces the system font (SF / PingFang) that Threads asks UIFont for with a font
// the user picked, keeping the closest weight it has, at the chosen text size. The font comes
// from iOS or from files the user imported. Each import is an entry of its own, told apart by
// its files rather than its name, since many Chinese fonts all call themselves "PingFang".
// Files live in Application Support/ThreadsPulse/Fonts. Applies after a relaunch.

#ifdef __cplusplus
extern "C" {
#endif

// Called once from %ctor. Registers the chosen entry's files and returns YES when a custom font
// or text size is set, so the UIFont hooks are installed only then.
BOOL TPFontInstall(void);

// The font that should replace `font`, or `font` itself when it isn't a system font (or no custom
// font is active). Safe from any thread; results are cached.
UIFont *TPFontReplace(UIFont *font);

// Fallback for -[UIFontDescriptor fontDescriptorWithSymbolicTraits:] returning nil on the custom
// family (a family without a bold face): the descriptor itself, or nil if it isn't ours.
UIFontDescriptor *TPFontDescriptorFallback(UIFontDescriptor *descriptor);

#ifdef __cplusplus
}
#endif

// One import: the files picked together, under a name the user can change.
@interface TPFontEntry : NSObject
@property (nonatomic, copy, readonly) NSString *ident;
@property (nonatomic, copy, readonly) NSString *name;
@property (nonatomic, copy, readonly) NSArray<NSString *> *families;   // in file order, hidden ones left out
@property (nonatomic, readonly) unsigned long long bytes;
@end

@interface TPFont : NSObject
// Text size in percent (80–130, 100 = as Threads asks), and the one in use since launch.
+ (NSInteger)currentScale;
+ (NSInteger)activeScale;
+ (void)setCurrentScale:(NSInteger)percent;
// The chosen font or size differs from what this launch applied.
+ (BOOL)needsRestart;

// The chosen font: an imported entry and one of its families, an iOS family (entry nil), or the
// system font (both nil).
+ (NSString *)currentEntry;
+ (NSString *)currentFamily;
+ (void)setCurrentEntry:(NSString *)entry family:(NSString *)family;
// For the settings row and the About page: the entry's name (with its variant when it has
// several, "PingFang 注音 · TC"), the iOS family, or nil for the system font.
+ (NSString *)currentDisplayName;
+ (NSString *)activeDisplayName;

+ (NSArray<TPFontEntry *> *)importedEntries;
// Of an entry's families, the one for the device's region (TC in Taiwan, HK in Hong Kong, SC
// for Simplified Chinese), else the first.
+ (NSString *)regionalFamilyOf:(NSArray<NSString *> *)families;
// Copies font files in: files of one family picked together become one entry, every .ttc its own.
// Returns the new entries' idents; *failed counts files that weren't fonts.
+ (NSArray<NSString *> *)importFontsAtURLs:(NSArray<NSURL *> *)urls failed:(NSInteger *)failed;
+ (void)removeEntry:(NSString *)ident;   // goes back to the system font if it was chosen
+ (void)renameEntry:(NSString *)ident to:(NSString *)name;

// iOS's own families, sorted.
+ (NSArray<NSString *> *)systemFamilies;
// A font for previews: from the entry's own files (entry nil: the iOS family; both nil: the system font).
+ (UIFont *)previewFontForEntry:(NSString *)entry family:(NSString *)family size:(CGFloat)size weight:(UIFontWeight)weight;
@end
