#import "TPFont.h"
#import "TPPrefs.h"
#import "TPLog.h"
#import <CoreText/CoreText.h>
#import <os/lock.h>

// What this launch applies. Read on every hooked UIFont call, so it never changes while the app
// runs: Threads keeps fonts it made earlier, and mixing two fonts would look broken.
static NSString *sActive;        // family
static NSString *sActiveEntry;   // imported entry it comes from, nil for an iOS family
static NSArray<NSString *> *sActiveEntryFamilies;   // families registered at launch from sActiveEntry
static NSString *sActiveName;    // for the About page
static CGFloat sScale = 1;
static NSInteger sActiveScale = 100;
static BOOL sFilesChanged;   // the entry in use was removed since launch
static NSCache<UIFont *, UIFont *> *sReplaced;
// Fonts we made at a new size: a font made again from one of them (its descriptor, a copy) is
// already scaled and must not grow a second time. Held weakly so memory warnings never evict them.
static NSHashTable<UIFont *> *sMade;
static os_unfair_lock sMadeLock = OS_UNFAIR_LOCK_INIT;

static NSInteger TPScalePercent(void) {
    NSInteger p = [TPPrefs integerForKey:TPKeyFontScale];
    return p < 80 || p > 130 ? 100 : p;
}

#pragma mark - Imported entries

static NSString *TPFontsDir(void) {
    NSString *base = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    return [[base stringByAppendingPathComponent:@"ThreadsPulse"] stringByAppendingPathComponent:@"Fonts"];
}
static NSString *TPFontsIndexPath(void) { return [TPFontsDir() stringByAppendingPathComponent:@"index.plist"]; }

// Every family in a font file, in file order. A .ttc can hold several (PingFang: HK, TC, SC, MO).
// Hidden families (".PingFang HK", iOS's own interface copies with a tighter line box that cuts
// off g, p and y) are left out.
static NSArray<NSString *> *TPFamiliesInDescriptors(NSArray *descs) {
    NSMutableOrderedSet *fams = [NSMutableOrderedSet orderedSet];
    for (id d in descs) {
        NSString *fam = CFBridgingRelease(CTFontDescriptorCopyAttribute((__bridge CTFontDescriptorRef)d, kCTFontFamilyNameAttribute));
        if (fam.length && ![fam hasPrefix:@"."]) [fams addObject:fam];
    }
    return fams.array;
}

static NSArray *TPDescriptorsAtPath(NSString *path) {
    return CFBridgingRelease(CTFontManagerCreateFontDescriptorsFromURL((__bridge CFURLRef)[NSURL fileURLWithPath:path]));
}

@interface TPFontEntry ()
@property (nonatomic, copy, readwrite) NSString *ident, *name;
@property (nonatomic, copy, readwrite) NSArray<NSString *> *families;
@property (nonatomic, copy) NSArray<NSString *> *files;   // relative to the Fonts folder
@property (nonatomic, readwrite) unsigned long long bytes;
@end
@implementation TPFontEntry
- (NSDictionary *)plist { return @{ @"id": _ident, @"name": _name, @"families": _families, @"files": _files }; }
@end

static os_unfair_lock sIndexLock = OS_UNFAIR_LOCK_INIT;

static void TPSaveEntries(NSArray<TPFontEntry *> *entries) {
    NSMutableArray *list = [NSMutableArray array];
    for (TPFontEntry *e in entries) [list addObject:e.plist];
    [NSFileManager.defaultManager createDirectoryAtPath:TPFontsDir() withIntermediateDirectories:YES attributes:nil error:nil];
    [@{ @"entries": list } writeToFile:TPFontsIndexPath() atomically:YES];
}

// Before entries, the index mapped each file to its families and fonts were told apart by name.
// Files of one family become one entry (Regular + Bold), and every .ttc an entry of its own, so
// two "PingFang" files stay two fonts. Newest file first, like the old "last import wins".
static NSArray<TPFontEntry *> *TPMigrateIndex(NSDictionary *old, NSString **migratedEntryOut) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray *files = [NSMutableArray array];
    for (NSString *file in old) if ([fm fileExistsAtPath:[TPFontsDir() stringByAppendingPathComponent:file]]) [files addObject:file];
    NSMutableDictionary *dates = [NSMutableDictionary dictionary];
    for (NSString *f in files) dates[f] = [fm attributesOfItemAtPath:[TPFontsDir() stringByAppendingPathComponent:f] error:nil].fileModificationDate ?: NSDate.distantPast;
    [files sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) { return [dates[b] compare:dates[a]]; }];
    NSMutableArray<TPFontEntry *> *entries = [NSMutableArray array];
    NSMutableDictionary<NSString *, TPFontEntry *> *byFamily = [NSMutableDictionary dictionary];
    for (NSString *file in files) {
        NSArray *fams = TPFamiliesInDescriptors(TPDescriptorsAtPath([TPFontsDir() stringByAppendingPathComponent:file]));
        if (!fams.count) continue;
        BOOL collection = [file.pathExtension.lowercaseString isEqualToString:@"ttc"];
        TPFontEntry *e = collection ? nil : byFamily[fams.firstObject];
        if (e) { e.files = [e.files arrayByAddingObject:file]; continue; }
        e = [TPFontEntry new];
        e.ident = NSUUID.UUID.UUIDString;
        e.name = collection ? file.stringByDeletingPathExtension : fams.firstObject;
        e.families = fams;
        e.files = @[file];
        if (!collection) byFamily[fams.firstObject] = e;
        [entries addObject:e];
    }
    // The family chosen back then: the newest entry that has it.
    NSString *family = [TPPrefs stringForKey:TPKeyFontFamily];
    if (family.length && ![TPPrefs stringForKey:TPKeyFontEntry].length)
        for (TPFontEntry *e in entries) if ([e.families containsObject:family]) { if (migratedEntryOut) *migratedEntryOut = e.ident; break; }
    TPLogWrite(@"font", [NSString stringWithFormat:@"moved %lu imported files into %lu entries", (unsigned long)files.count, (unsigned long)entries.count]);
    return entries;
}

static NSArray<TPFontEntry *> *TPLoadEntries(void) {
    NSString *migratedEntry = nil;
    os_unfair_lock_lock(&sIndexLock);
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:TPFontsIndexPath()];
    NSMutableArray<TPFontEntry *> *entries = [NSMutableArray array];
    NSArray *list = [d isKindOfClass:NSDictionary.class] ? d[@"entries"] : nil;
    if ([list isKindOfClass:NSArray.class]) {
        NSFileManager *fm = NSFileManager.defaultManager;
        for (NSDictionary *p in list) {
            if (![p isKindOfClass:NSDictionary.class] || ![p[@"id"] isKindOfClass:NSString.class]) continue;
            TPFontEntry *e = [TPFontEntry new];
            e.ident = p[@"id"];
            e.name = [p[@"name"] isKindOfClass:NSString.class] ? p[@"name"] : @"";
            e.families = [p[@"families"] isKindOfClass:NSArray.class] ? p[@"families"] : @[];
            e.files = [p[@"files"] isKindOfClass:NSArray.class] ? p[@"files"] : @[];
            unsigned long long bytes = 0;
            for (NSString *f in e.files) bytes += [fm attributesOfItemAtPath:[TPFontsDir() stringByAppendingPathComponent:f] error:nil].fileSize;
            e.bytes = bytes;
            if (e.families.count && e.files.count) [entries addObject:e];
        }
    } else if (d.count) {
        [entries addObjectsFromArray:TPMigrateIndex(d, &migratedEntry)];
        TPSaveEntries(entries);
    }
    os_unfair_lock_unlock(&sIndexLock);
    if (migratedEntry.length) [TPPrefs setString:migratedEntry forKey:TPKeyFontEntry];
    return entries;
}

static TPFontEntry *TPEntryWithIdent(NSString *ident) {
    if (!ident.length) return nil;
    for (TPFontEntry *e in TPLoadEntries()) if ([e.ident isEqualToString:ident]) return e;
    return nil;
}

// Registers for this process only, so a font Threads rebuilds by name can find it. Fonts named
// like iOS's own (every "PingFang") can't be registered; they're used from their files anyway.
static void TPFontRegister(NSString *path) {
    CFErrorRef err = NULL;
    if (CTFontManagerRegisterFontsForURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], kCTFontManagerScopeProcess, &err) || !err) return;
    TPLogWrite(@"font", [NSString stringWithFormat:@"register %@: error %ld", path.lastPathComponent, (long)CFErrorGetCode(err)]);
    CFRelease(err);
}

// An entry's faces, from its own files. The entry in use reads them by URL like the files it
// registered; any other entry reads the bytes, so a font named like another (two "PingFang"s)
// still shows its own letters in the list and the preview.
static NSArray *TPEntryDescriptors(TPFontEntry *e) {
    static NSCache *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSCache new]; });
    NSArray *hit = [cache objectForKey:e.ident];
    if (hit) return hit;
    NSMutableArray *out = [NSMutableArray array];
    BOOL active = [e.ident isEqualToString:sActiveEntry];
    for (NSString *file in e.files) {
        NSString *path = [TPFontsDir() stringByAppendingPathComponent:file];
        NSArray *descs = nil;
        if (active) descs = TPDescriptorsAtPath(path);
        else {
            NSData *data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
            if (data) descs = CFBridgingRelease(CTFontManagerCreateFontDescriptorsFromData((__bridge CFDataRef)data));
        }
        if (descs) [out addObjectsFromArray:descs];
    }
    [cache setObject:out forKey:e.ident];
    return out;
}

// The faces of a family: from an imported entry's files, or looked up in iOS (entry nil).
static NSArray *TPFaceDescriptors(NSString *entry, NSString *family) {
    NSMutableArray *out = [NSMutableArray array];
    if (entry.length) {
        TPFontEntry *e = TPEntryWithIdent(entry);
        NSMutableSet *names = [NSMutableSet set];
        for (id d in e ? TPEntryDescriptors(e) : @[]) {
            CTFontDescriptorRef desc = (__bridge CTFontDescriptorRef)d;
            NSString *fam = CFBridgingRelease(CTFontDescriptorCopyAttribute(desc, kCTFontFamilyNameAttribute));
            NSString *ps = CFBridgingRelease(CTFontDescriptorCopyAttribute(desc, kCTFontNameAttribute));
            if (![fam isEqualToString:family] || [ps hasPrefix:@"."] || (ps && [names containsObject:ps])) continue;
            if (ps) [names addObject:ps];
            [out addObject:d];
        }
        return out;
    }
    CTFontDescriptorRef q = CTFontDescriptorCreateWithAttributes((__bridge CFDictionaryRef)@{ (id)kCTFontFamilyNameAttribute: family });
    NSArray *found = CFBridgingRelease(CTFontDescriptorCreateMatchingFontDescriptors(q, NULL));
    CFRelease(q);
    // Chinese and Japanese fonts carry family names in several languages: keep this family's
    // faces by its own or its localized name; if none match by name, the lookup's are still it.
    for (id d in found) {
        CTFontDescriptorRef desc = (__bridge CTFontDescriptorRef)d;
        NSString *fam = CFBridgingRelease(CTFontDescriptorCopyAttribute(desc, kCTFontFamilyNameAttribute));
        NSString *local = CFBridgingRelease(CTFontDescriptorCopyLocalizedAttribute(desc, kCTFontFamilyNameAttribute, NULL));
        if ([fam isEqualToString:family] || [local isEqualToString:family]) [out addObject:d];
    }
    return out.count ? out : (found ?: @[]);
}

#pragma mark - Family members

@interface TPFontMember : NSObject
@property (nonatomic) CTFontDescriptorRef desc;
@property (nonatomic) CGFloat weight;      // UIFontWeight scale (-1…1)
@property (nonatomic) BOOL italic;
@property (nonatomic) BOOL hasWght;        // variable font with a weight axis
@property (nonatomic) CGFloat wghtMin, wghtMax;
@property (nonatomic, copy) NSString *style;
@end
@implementation TPFontMember
- (void)dealloc { if (_desc) CFRelease(_desc); }
@end

// Weight from a style name, for families whose files all report the same weight.
static CGFloat TPWeightFromName(NSString *name) {
    NSString *n = [[name lowercaseString] stringByReplacingOccurrencesOfString:@" " withString:@""];
    NSArray *table = @[ @[@"extralight", @-0.8], @[@"ultralight", @-0.8], @[@"hairline", @-0.8], @[@"thin", @-0.6],
                        @[@"semibold", @0.3], @[@"demibold", @0.3], @[@"extrabold", @0.56], @[@"ultrabold", @0.56],
                        @[@"heavy", @0.56], @[@"black", @0.62], @[@"light", @-0.4], @[@"medium", @0.23], @[@"bold", @0.4] ];
    for (NSArray *t in table) if ([n containsString:t[0]]) return [t[1] doubleValue];
    return 0;
}

static const uint32_t kTPWghtAxis = 0x77676874;   // 'wght'

// UIFontWeight → the CSS-style value a variable font's weight axis uses.
static CGFloat TPCSSWeight(CGFloat w) {
    static const CGFloat ui[]  = { -0.8, -0.6, -0.4, 0, 0.23, 0.3, 0.4, 0.56, 0.62 };
    static const CGFloat css[] = { 100, 200, 300, 400, 500, 600, 700, 800, 900 };
    if (w <= ui[0]) return css[0];
    for (int i = 1; i < 9; i++)
        if (w <= ui[i]) return css[i - 1] + (css[i] - css[i - 1]) * (w - ui[i - 1]) / (ui[i] - ui[i - 1]);
    return css[8];
}

// Debug log: the line box a font declares next to how far its letters really reach, at 100 pt.
// When "g" or "p" go below the declared descent, one-line labels cut them off; that's the file.
static void TPLogFontMetrics(NSString *family, NSArray<TPFontMember *> *list) {
    TPFontMember *m = list.firstObject;
    for (TPFontMember *x in list) if (!x.italic && fabs(x.weight) < fabs(m.weight)) m = x;
    if (!m) return;
    CTFontRef f = CTFontCreateWithFontDescriptor(m.desc, 100, NULL);
    if (!f) return;
    NSString *ps = CFBridgingRelease(CTFontCopyPostScriptName(f));
    NSMutableString *line = [NSMutableString stringWithFormat:@"%@ (%@ = %@, %lu faces) @100pt: ascent %.1f descent %.1f leading %.1f",
        family, m.style ?: @"?", ps ?: @"?", (unsigned long)list.count, CTFontGetAscent(f), CTFontGetDescent(f), CTFontGetLeading(f)];
    UniChar chars[] = { 'g', 'p', 'H', 0x4E2D };   // 中
    CGGlyph glyphs[4];
    CTFontGetGlyphsForCharacters(f, chars, glyphs, 4);
    CGRect boxes[4];
    CTFontGetBoundingRectsForGlyphs(f, kCTFontOrientationHorizontal, glyphs, boxes, 4);
    NSArray *names = @[@"g", @"p", @"H", @"中"];
    for (int i = 0; i < 4; i++) {
        if (!glyphs[i]) { [line appendFormat:@" · %@ missing", names[i]]; continue; }
        [line appendFormat:@" · %@ %.1f…%.1f", names[i], CGRectGetMinY(boxes[i]), CGRectGetMaxY(boxes[i])];
    }
    CFRelease(f);
    TPLogWrite(@"font", line);
}

static NSArray<TPFontMember *> *TPBuildMembers(NSString *entry, NSString *family) {
    if (!family.length) return @[];
    NSArray *found = TPFaceDescriptors(entry, family);
    NSMutableArray<TPFontMember *> *list = [NSMutableArray array];
    BOOL distinct = NO;
    for (id d in found) {
        CTFontDescriptorRef desc = (__bridge CTFontDescriptorRef)d;
        CTFontRef f = CTFontCreateWithFontDescriptor(desc, 12, NULL);
        if (!f) continue;
        NSDictionary *traits = CFBridgingRelease(CTFontCopyTraits(f));
        TPFontMember *m = [TPFontMember new];
        m.desc = (CTFontDescriptorRef)CFRetain(desc);
        m.weight = [traits[(id)kCTFontWeightTrait] doubleValue];
        m.italic = ([traits[(id)kCTFontSymbolicTrait] unsignedIntValue] & kCTFontItalicTrait) != 0;
        NSString *style = CFBridgingRelease(CTFontCopyName(f, kCTFontStyleNameKey)) ?: CFBridgingRelease(CTFontCopyPostScriptName(f));
        if (!m.italic && [style.lowercaseString rangeOfString:@"italic"].location != NSNotFound) m.italic = YES;
        m.style = style;
        for (NSDictionary *axis in CFBridgingRelease(CTFontCopyVariationAxes(f))) {
            if ([axis[(id)kCTFontVariationAxisIdentifierKey] unsignedIntValue] != kTPWghtAxis) continue;
            m.hasWght = YES;
            m.wghtMin = [axis[(id)kCTFontVariationAxisMinimumValueKey] doubleValue];
            m.wghtMax = [axis[(id)kCTFontVariationAxisMaximumValueKey] doubleValue];
        }
        CFRelease(f);
        if (list.count && fabs(list.firstObject.weight - m.weight) > 0.01) distinct = YES;
        [list addObject:m];
    }
    if (!distinct && list.count > 1)
        for (TPFontMember *m in list) m.weight = TPWeightFromName(m.style);
    // Only for imported fonts and the chosen one, not every name scrolled past in the list.
    if (entry.length || [family isEqualToString:[TPPrefs stringForKey:TPKeyFontFamily]]) TPLogFontMetrics(family, list);
    return list;
}

static NSArray<TPFontMember *> *TPMembers(NSString *entry, NSString *family) {
    static NSCache *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSCache new]; });
    if (!family.length) return @[];
    NSString *key = [NSString stringWithFormat:@"%@|%@", entry ?: @"", family];
    NSArray *m = [cache objectForKey:key];
    if (!m) {
        m = TPBuildMembers(entry, family);
        if (!m.count) TPLogWrite(@"font", [NSString stringWithFormat:@"%@: no faces found", family]);
        [cache setObject:m forKey:key];
    }
    return m;
}

// A font of the family close to the weight and style asked for. Built with Core Text, so the
// UIFont hooks don't see it.
static UIFont *TPFontMake(NSString *entry, NSString *family, CGFloat weight, BOOL italic, CGFloat size, NSArray *features) {
    NSArray<TPFontMember *> *members = TPMembers(entry, family);
    TPFontMember *best = nil;
    CGFloat bestScore = CGFLOAT_MAX;
    for (TPFontMember *m in members) {
        CGFloat score = (m.hasWght ? 0 : fabs(m.weight - weight)) + (m.italic != italic ? 10 : 0);
        if (score < bestScore) { bestScore = score; best = m; }
    }
    if (!best) return nil;
    CTFontDescriptorRef desc = (CTFontDescriptorRef)CFRetain(best.desc);
    if (best.hasWght) {
        CGFloat v = MIN(MAX(TPCSSWeight(weight), best.wghtMin), best.wghtMax);
        CTFontDescriptorRef d2 = CTFontDescriptorCreateCopyWithVariation(desc, (__bridge CFNumberRef)@(kTPWghtAxis), v);
        if (d2) { CFRelease(desc); desc = d2; }
    }
    if (features.count) {
        CTFontDescriptorRef d2 = CTFontDescriptorCreateCopyWithAttributes(desc, (__bridge CFDictionaryRef)@{ (id)kCTFontFeatureSettingsAttribute: features });
        if (d2) { CFRelease(desc); desc = d2; }
    }
    // No italic face: slant the upright one, as iOS does for fonts without italics.
    CGAffineTransform slant = CGAffineTransformMake(1, 0, 0.2126, 1, 0, 0);
    CTFontRef f = CTFontCreateWithFontDescriptor(desc, size, (italic && !best.italic) ? &slant : NULL);
    CFRelease(desc);
    return f ? (__bridge_transfer UIFont *)f : nil;
}

// "PingFang 注音 · TC" for an entry with several families, its name alone otherwise.
static NSString *TPDisplayName(TPFontEntry *e, NSString *family) {
    if (!e) return family.length ? family : nil;
    if (e.families.count < 2 || !family.length) return e.name;
    NSString *variant = [family componentsSeparatedByString:@" "].lastObject;
    return [NSString stringWithFormat:@"%@ · %@", e.name, variant.length <= 3 ? variant : family];
}

#pragma mark - Hooks

BOOL TPFontInstall(void) {
    NSArray<TPFontEntry *> *entries = TPLoadEntries();   // first, so an old index is moved over
    NSString *family = [TPPrefs stringForKey:TPKeyFontFamily];
    NSString *entry = [TPPrefs stringForKey:TPKeyFontEntry];
    TPFontEntry *e = nil;
    for (TPFontEntry *x in entries) if ([x.ident isEqualToString:entry]) e = x;
    sActiveScale = TPScalePercent();
    if (!family.length && sActiveScale == 100) return NO;
    sScale = sActiveScale / 100.0;
    sReplaced = [NSCache new];
    sReplaced.countLimit = 600;
    sMade = [NSHashTable weakObjectsHashTable];
    if (!family.length) {
        TPLogWrite(@"font", [NSString stringWithFormat:@"text size %ld%%", (long)sActiveScale]);
        return YES;
    }
    if (e) {
        sActiveEntry = [e.ident copy];
        sActiveEntryFamilies = [e.families copy];
        for (NSString *file in e.files) TPFontRegister([TPFontsDir() stringByAppendingPathComponent:file]);
    }
    sActive = [family copy];
    sActiveName = TPDisplayName(e, family);
    TPLogWrite(@"font", [NSString stringWithFormat:@"custom font: %@ (%@) · %ld%%", sActiveName, family, (long)sActiveScale]);
    return YES;
}

UIFont *TPFontReplace(UIFont *font) {
    if (!sReplaced || !font) return font;
    // System UI fonts have hidden names (".SFUI-Regular"); other fonts Threads asked for by name stay,
    NSString *name = font.fontName;
    // PingFang too: Chinese text can ask for it by name, and it would stay PingFang otherwise.
    if (name.length < 2 || ([name characterAtIndex:0] != '.' && ![name hasPrefix:@"PingFang"])) return font;
    UIFont *hit = [sReplaced objectForKey:font];
    if (hit) return hit;
    os_unfair_lock_lock(&sMadeLock);
    BOOL alreadyMade = [sMade containsObject:font];
    os_unfair_lock_unlock(&sMadeLock);
    if (alreadyMade) return font;
    // Already the chosen font: an iOS family by its name; an imported one only when it comes from
    // its file, since iOS's own PingFang carries the same name and still has to be swapped.
    if (sActive && [font.familyName isEqualToString:sActive]) {
        if (!sActiveEntry) return font;
        NSURL *url = CFBridgingRelease(CTFontCopyAttribute((__bridge CTFontRef)font, kCTFontURLAttribute));
        if (![url.path hasPrefix:@"/System/"]) return font;
    }
    UIFont *out = font;
    if ([name rangeOfString:@"Mono"].location == NSNotFound) {   // keep monospaced text (code, timers) as it is
        CGFloat size = font.pointSize * sScale;
        UIFont *made = nil;
        if (sActive) {
            NSDictionary *traits = CFBridgingRelease(CTFontCopyTraits((__bridge CTFontRef)font));
            CGFloat weight = [traits[(id)kCTFontWeightTrait] doubleValue];
            BOOL italic = ([traits[(id)kCTFontSymbolicTrait] unsignedIntValue] & kCTFontItalicTrait) != 0;
            NSArray *features = font.fontDescriptor.fontAttributes[UIFontDescriptorFeatureSettingsAttribute];
            made = TPFontMake(sActiveEntry, sActive, weight, italic, size, [features isKindOfClass:NSArray.class] ? features : nil);
        }
        if (!made && size != font.pointSize) {
            // Size only, or the chosen font isn't there any more: the same system font, resized with
            // Core Text so the hooks don't see it.
            CTFontRef f = CTFontCreateCopyWithAttributes((__bridge CTFontRef)font, size, NULL, NULL);
            if (f) made = (__bridge_transfer UIFont *)f;
        }
        if (made) {
            out = made;
            os_unfair_lock_lock(&sMadeLock);
            [sMade addObject:out];
            os_unfair_lock_unlock(&sMadeLock);
            static dispatch_once_t once;
            dispatch_once(&once, ^{
                CTFontRef ct = (__bridge CTFontRef)made;
                TPLogWrite(@"font", [NSString stringWithFormat:@"first swap: %@ %.1fpt → %@ %.1fpt, ascent %.1f descent %.1f leading %.1f",
                    font.fontName, font.pointSize, made.fontName, made.pointSize, CTFontGetAscent(ct), CTFontGetDescent(ct), CTFontGetLeading(ct)]);
            });
        }
    }
    [sReplaced setObject:out forKey:font];
    return out;
}

UIFontDescriptor *TPFontDescriptorFallback(UIFontDescriptor *descriptor) {
    if (!sActive || !descriptor) return nil;
    NSString *fam = CFBridgingRelease(CTFontDescriptorCopyAttribute((__bridge CTFontDescriptorRef)descriptor, kCTFontFamilyNameAttribute));
    return [fam isEqualToString:sActive] ? descriptor : nil;
}

#pragma mark - Settings side

@implementation TPFont

+ (NSInteger)currentScale { return TPScalePercent(); }
+ (NSInteger)activeScale { return sActiveScale; }
+ (void)setCurrentScale:(NSInteger)percent { [TPPrefs setInteger:MIN(MAX(percent, 80), 130) forKey:TPKeyFontScale]; }

+ (NSString *)currentEntry {
    NSString *e = [TPPrefs stringForKey:TPKeyFontEntry];
    return e.length ? e : nil;
}
+ (NSString *)currentFamily {
    NSString *f = [TPPrefs stringForKey:TPKeyFontFamily];
    return f.length ? f : nil;
}
+ (void)setCurrentEntry:(NSString *)entry family:(NSString *)family {
    [TPPrefs setString:entry ?: @"" forKey:TPKeyFontEntry];
    [TPPrefs setString:family ?: @"" forKey:TPKeyFontFamily];
}

+ (BOOL)restoreFamily:(NSString *)family entry:(NSString *)entry {
    if (!family.length) { [self setCurrentEntry:nil family:nil]; return YES; }
    TPFontEntry *same = nil, *named = nil;
    for (TPFontEntry *e in TPLoadEntries()) {
        if (![e.families containsObject:family]) continue;
        if ([e.ident isEqualToString:entry]) same = e;
        if (!named) named = e;
    }
    BOOL inIOS = [[self systemFamilies] containsObject:family];
    // No entry in the backup: an iOS font, or a backup from before entries were written.
    if (!same && !(inIOS && !entry.length)) same = named;
    if (!same && !inIOS) return NO;
    [self setCurrentEntry:same.ident family:family];
    return YES;
}

+ (BOOL)needsRestart {
    NSString *fam = [self currentFamily] ?: @"", *entry = fam.length ? ([self currentEntry] ?: @"") : @"";
    return ![fam isEqualToString:sActive ?: @""] || ![entry isEqualToString:sActiveEntry ?: @""]
        || TPScalePercent() != sActiveScale || sFilesChanged;
}

+ (NSString *)currentDisplayName {
    NSString *family = [self currentFamily];
    if (!family) return nil;
    return TPDisplayName(TPEntryWithIdent([self currentEntry]), family);
}
+ (NSString *)activeDisplayName { return sActiveName; }

+ (NSArray<TPFontEntry *> *)importedEntries { return TPLoadEntries(); }

+ (NSString *)regionalFamilyOf:(NSArray<NSString *> *)families {
    if (families.count < 2) return families.firstObject;
    NSString *lang = NSLocale.preferredLanguages.firstObject ?: @"";
    NSString *region = [NSLocale.currentLocale objectForKey:NSLocaleCountryCode] ?: @"";
    NSString *want = nil;
    if ([lang hasPrefix:@"zh-Hans"]) want = @"SC";
    else if ([lang hasPrefix:@"zh"]) want = [region isEqualToString:@"HK"] ? @"HK" : [region isEqualToString:@"MO"] ? @"MO" : @"TC";
    else if ([lang hasPrefix:@"ja"]) want = @"JP";
    else if ([lang hasPrefix:@"ko"]) want = @"KR";
    if (want)
        for (NSString *f in families) if ([f hasSuffix:[@" " stringByAppendingString:want]]) return f;
    return families.firstObject;
}

+ (NSArray<NSString *> *)importFontsAtURLs:(NSArray<NSURL *> *)urls failed:(NSInteger *)failed {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<TPFontEntry *> *entries = [TPLoadEntries() mutableCopy];
    NSMutableArray<TPFontEntry *> *added = [NSMutableArray array];
    NSMutableDictionary<NSString *, TPFontEntry *> *byFamily = [NSMutableDictionary dictionary];
    NSSet *iosFamilies = [NSSet setWithArray:UIFont.familyNames];
    NSInteger bad = 0;
    for (NSURL *url in urls) {
        BOOL scoped = [url startAccessingSecurityScopedResource];
        NSArray *fams = TPFamiliesInDescriptors(CFBridgingRelease(CTFontManagerCreateFontDescriptorsFromURL((__bridge CFURLRef)url)));
        if (!fams.count) {
            TPLogWrite(@"font", [NSString stringWithFormat:@"import %@: no font inside", url.lastPathComponent]);
            if (scoped) [url stopAccessingSecurityScopedResource];
            bad++;
            continue;
        }
        // Files of one family picked together (Regular + Bold) are one entry; a .ttc is always
        // its own. Named after the family, or after the file when the family name says nothing
        // new (an iOS family like PingFang, or one already imported).
        BOOL collection = [url.pathExtension.lowercaseString isEqualToString:@"ttc"];
        TPFontEntry *e = collection ? nil : byFamily[fams.firstObject];
        if (!e) {
            e = [TPFontEntry new];
            e.ident = NSUUID.UUID.UUIDString;
            BOOL taken = [iosFamilies containsObject:fams.firstObject] || [fams.firstObject hasPrefix:@"PingFang"];
            for (TPFontEntry *x in entries) if ([x.families containsObject:fams.firstObject]) taken = YES;
            NSString *base = (collection || taken) ? url.lastPathComponent.stringByDeletingPathExtension : fams.firstObject;
            // Two imports of "PingFang.ttc" become "PingFang" and "PingFang 2"; either can be renamed.
            NSMutableSet *names = [NSMutableSet set];
            for (TPFontEntry *x in entries) [names addObject:x.name];
            for (TPFontEntry *x in added) [names addObject:x.name];
            e.name = base;
            for (int i = 2; [names containsObject:e.name]; i++) e.name = [NSString stringWithFormat:@"%@ %d", base, i];
            e.families = @[];
            e.files = @[];
            if (!collection) byFamily[fams.firstObject] = e;
            [added addObject:e];
        }
        NSString *dir = [TPFontsDir() stringByAppendingPathComponent:e.ident];
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *dest = [dir stringByAppendingPathComponent:url.lastPathComponent];
        NSError *copyErr = nil;
        if ([fm fileExistsAtPath:dest] || ![fm copyItemAtPath:url.path toPath:dest error:&copyErr]) {
            TPLogWrite(@"font", [NSString stringWithFormat:@"import %@: copy failed: %@", url.lastPathComponent, copyErr.localizedDescription ?: @"same name twice"]);
            bad++;
        } else {
            e.files = [e.files arrayByAddingObject:[e.ident stringByAppendingPathComponent:url.lastPathComponent]];
            NSMutableOrderedSet *all = [NSMutableOrderedSet orderedSetWithArray:e.families];
            [all addObjectsFromArray:fams];
            e.families = all.array;
        }
        if (scoped) [url stopAccessingSecurityScopedResource];
    }
    NSMutableArray *ids = [NSMutableArray array];
    for (TPFontEntry *e in added) {
        if (!e.files.count) { [fm removeItemAtPath:[TPFontsDir() stringByAppendingPathComponent:e.ident] error:nil]; continue; }
        [entries addObject:e];
        [ids addObject:e.ident];
    }
    os_unfair_lock_lock(&sIndexLock);
    TPSaveEntries(entries);
    os_unfair_lock_unlock(&sIndexLock);
    if (failed) *failed = bad;
    return ids;
}

+ (void)removeEntry:(NSString *)ident {
    NSMutableArray<TPFontEntry *> *entries = [TPLoadEntries() mutableCopy];
    NSFileManager *fm = NSFileManager.defaultManager;
    for (TPFontEntry *e in [entries copy]) {
        if (![e.ident isEqualToString:ident]) continue;
        // In use files stay registered until the app quits; only the copies go.
        for (NSString *file in e.files) [fm removeItemAtPath:[TPFontsDir() stringByAppendingPathComponent:file] error:nil];
        [fm removeItemAtPath:[TPFontsDir() stringByAppendingPathComponent:e.ident] error:nil];
        [entries removeObject:e];
    }
    os_unfair_lock_lock(&sIndexLock);
    TPSaveEntries(entries);
    os_unfair_lock_unlock(&sIndexLock);
    if ([ident isEqualToString:sActiveEntry]) sFilesChanged = YES;
    if ([[self currentEntry] isEqualToString:ident]) [self setCurrentEntry:nil family:nil];
}

+ (void)renameEntry:(NSString *)ident to:(NSString *)name {
    name = [name stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!name.length) return;
    NSArray<TPFontEntry *> *entries = TPLoadEntries();
    for (TPFontEntry *e in entries) if ([e.ident isEqualToString:ident]) e.name = name;
    os_unfair_lock_lock(&sIndexLock);
    TPSaveEntries(entries);
    os_unfair_lock_unlock(&sIndexLock);
}

+ (NSArray<NSString *> *)systemFamilies {
    // A family registered from an imported file shows up in iOS's list too; leave those out.
    NSMutableSet *ours = [NSMutableSet set];
    if (sActiveEntryFamilies.count) {
        for (NSString *fam in sActiveEntryFamilies) {
            CTFontDescriptorRef q = CTFontDescriptorCreateWithAttributes((__bridge CFDictionaryRef)@{ (id)kCTFontFamilyNameAttribute: fam });
            NSArray *found = CFBridgingRelease(CTFontDescriptorCreateMatchingFontDescriptors(q, NULL));
            CFRelease(q);
            BOOL system = NO;
            for (id d in found) {
                NSURL *url = CFBridgingRelease(CTFontDescriptorCopyAttribute((__bridge CTFontDescriptorRef)d, kCTFontURLAttribute));
                if ([url.path hasPrefix:@"/System/"]) system = YES;
            }
            if (!system) [ours addObject:fam];
        }
    }
    NSMutableArray *list = [NSMutableArray array];
    for (NSString *f in UIFont.familyNames) if (![ours containsObject:f]) [list addObject:f];
    return [list sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
}

+ (UIFont *)previewFontForEntry:(NSString *)entry family:(NSString *)family size:(CGFloat)size weight:(UIFontWeight)weight {
    UIFont *f = family.length ? TPFontMake(entry, family, weight, NO, size, nil) : nil;
    if (f) return f;
    // The real system font, made with Core Text so the hooks don't swap it for the custom one.
    CTFontRef base = CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, size, NULL);
    CTFontDescriptorRef d = CTFontCopyFontDescriptor(base);
    CTFontDescriptorRef dw = CTFontDescriptorCreateCopyWithAttributes(d, (__bridge CFDictionaryRef)@{
        (id)kCTFontTraitsAttribute: @{ (id)kCTFontWeightTrait: @(weight) } });
    CTFontRef out = CTFontCreateWithFontDescriptor(dw ?: d, size, NULL);
    if (dw) CFRelease(dw);
    CFRelease(d);
    CFRelease(base);
    return (__bridge_transfer UIFont *)out;
}

@end
