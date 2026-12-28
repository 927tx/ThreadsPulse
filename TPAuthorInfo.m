#import <CoreText/CoreText.h>
#import "TPAuthorInfo.h"
#import "TPPrefs.h"
#import "TPUI.h"
#import "TPHUD.h"
#import "TPLocalization.h"
#import "TPVersion.h"
#import "TPLog.h"
#import "TPDownloader.h"
#import <objc/runtime.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <malloc/malloc.h>

NSString *const TPAuthorInfoDidUpdateNotification = @"TPAuthorInfoDidUpdateNotification";
void (^TPAuthorOpenProfile)(NSString *username);

static NSString *TPFlagForCountry(NSString *name);
static NSString *TPCountryCode(NSString *name);
static NSString *const kAppID        = @"com.bloks.www.text_post_app.about_this_profile_async_action";
static NSString *const kCacheKey     = @"tp_author_cache";
static NSString *const kPausedKey    = @"tp_author_paused_until";
static NSString *const kPausedKindKey = @"tp_author_paused_kind";   // why: hour, day, errors or limit
static NSString *const kVariantKey   = @"tp_author_param_format";

static NSString *const kQuotaKey     = @"tp_author_quota";      // { h0, hn, d0, dn }: requests per hour / day, across launches

static const NSTimeInterval kDelay          = 1.0;            // seconds between requests for authors on screen
static const NSTimeInterval kDelayAhead     = 3.0;            // ... and for authors read ahead, below the screen
static const NSTimeInterval kLaunchDelay    = 1.0;            // no reads in the first second after ThreadsPulse loads:
                                                              // Threads' own object set usually arrives by then
static const NSTimeInterval kStillFor       = 0.5;            // read ahead only once the feed has been still this long
static const NSUInteger     kHourMax        = 450;            // requests per hour, across launches
static const NSUInteger     kDayMax         = 2000;           // requests per day, across launches
static const NSTimeInterval kCooldown       = 60 * 60;        // rate-limit pause
static const NSTimeInterval kTTLLocation    = 60 * 86400;     // entries with a location
static const NSTimeInterval kTTLNoLocation  = 7 * 86400;      // entries without one
static const NSTimeInterval kStaleKeep      = 90 * 86400;     // an expired entry is still shown this long while it's read again
static const NSTimeInterval kTTLFailure     = 30 * 60;        // failed lookups
static const NSTimeInterval kTimeout        = 45;
static const NSUInteger     kQueueMax       = 10;
static const NSUInteger     kCacheMax       = 10000;

static NSMutableDictionary<NSString *, NSDictionary *> *gCache;
static NSMutableArray<NSString *> *gQueue;
static NSMutableSet<NSString *> *gPending;
static id gObjectSet;
static BOOL gSelfCall;
static NSString *const kSynthPending  = @"tp_author_synth_pending";
static NSString *const kSynthDisabled = @"tp_author_synth_disabled";
static NSString *const kSynthStrikes  = @"tp_author_synth_strikes";   // launches in a row that ended during a try
static __weak id gUserSession;
static id gPandoService;
static id gPandoConsistency;
static id gAnalytics;
static id gSyntheticSet;          // object set we built ourselves
static NSInteger gSyntheticSubtype = -1;
static BOOL gSyntheticFailed;
// The request in flight was sent with the object set we built, not one captured from Threads. Kept
// per request: a real one is often captured while that request is still out.
static BOOL gInFlightSynthetic;
static NSMutableSet<NSString *> *gRetried;   // authors whose failed read was retried once this launch
static BOOL gHintShown;
static NSInteger gSyntheticRetries;  // retries of the built object set this launch (bad network)
static NSHashTable *gBadObjectSets;
static NSString *gObjectSetSource;
static BOOL gInFlight;
static NSUInteger gToken;
static NSString *gInFlightPk;
static CFAbsoluteTime gLastRequest;
static CFAbsoluteTime gLoadTime;   // when this dylib was loaded, i.e. about when Threads started
__attribute__((constructor)) static void TPNoteLoadTime(void) { gLoadTime = CFAbsoluteTimeGetCurrent(); }
static NSUInteger gSessionCount;
static NSUInteger gEmptyStreak;
static NSUInteger gErrorStreak;   // failed requests in a row (any launch's success resets it)
static CFAbsoluteTime gLastHeaderLayout;   // last time a feed header laid its badge out (feed moving)
static NSUInteger gSuccessCount;
static BOOL gParserGaveUp;
static BOOL gSaveScheduled;
static BOOL gPumpScheduled;
static NSUInteger gBadgeGen;   // bumped when a setting that changes how badges look changes

// The answer to a read is a large object tree; walking it for its text is the heavy part, so it's
// done on this queue, off the main thread, and only the short list of texts comes back to it.
// The feed keeps scrolling smoothly while authors are read.
static dispatch_queue_t TPParseQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("ThreadsPulse.authorinfo.parse", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0)); });
    return q;
}
static NSMutableString *gDiag;

@interface TPAuthorBadgeLabel : UILabel
@property (nonatomic, copy) NSString *pk;
@property (nonatomic, weak) UIView *host;
@property (nonatomic, strong) CALayer *capsule;   // outline around everything after the NEW tag
// The texts built for the author and look below (textKey), per compact level: @[text, width, prefix width].
@property (nonatomic, copy) NSString *textKey;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSArray *> *levels;
@property (nonatomic, weak) NSAttributedString *shownText;
@end

static void TPRequeueVisible(void);
static void TPAppendOnScreen(NSMutableString *s);

@implementation TPAuthorBadgeLabel
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.userInteractionEnabled = NO;
        self.lineBreakMode = NSLineBreakByTruncatingTail;
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(infoChanged:) name:TPAuthorInfoDidUpdateNotification object:nil];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(prefsChanged:) name:TPPrefsDidChangeNotification object:nil];
    }
    return self;
}
- (void)dealloc { [NSNotificationCenter.defaultCenter removeObserver:self]; }
- (void)infoChanged:(NSNotification *)n {
    NSString *pk = n.userInfo[@"pk"];
    if (!pk || [pk isEqualToString:self.pk]) [self.host setNeedsLayout];
}
// Light / dark switched while shown: the badge's drawn colors follow at the next layout.
- (void)traitCollectionDidChange:(UITraitCollection *)previous {
    [super traitCollectionDidChange:previous];
    if ([self.traitCollection hasDifferentColorAppearanceComparedToTraitCollection:previous]) [self.host setNeedsLayout];
}
- (void)prefsChanged:(NSNotification *)n {
    NSString *k = n.userInfo[@"key"];
    if ([k hasPrefix:@"tp_author"] || [k isEqualToString:TPKeyTheme] || [k isEqualToString:TPKeyLanguage]) { gBadgeGen++; [self.host setNeedsLayout]; }
}
@end

@interface TPAuthorInfo ()
+ (void)pump;
@end

@implementation TPAuthorInfo

+ (BOOL)isBadgeView:(UIView *)view { return [view isKindOfClass:[TPAuthorBadgeLabel class]]; }

#pragma mark - Diagnostics

+ (void)log:(NSString *)line {
    if (![TPPrefs boolForKey:TPKeyDebugToast] || !line.length) return;
    TPLogWrite(@"author", line);
    void (^append)(void) = ^{
        if (!gDiag) gDiag = [NSMutableString string];
        static NSDateFormatter *f;
        if (!f) { f = [NSDateFormatter new]; f.dateFormat = @"HH:mm:ss"; }
        [gDiag appendFormat:@"%@ %@\n", [f stringFromDate:[NSDate date]], line];
        if (gDiag.length > 14000) [gDiag deleteCharactersInRange:NSMakeRange(0, gDiag.length - 10000)];
    };
    if (NSThread.isMainThread) append(); else dispatch_async(dispatch_get_main_queue(), append);
}

+ (NSString *)diagnostics {
    NSMutableString *s = [NSMutableString stringWithFormat:@"ThreadsPulse %@ · Author Info\n", TP_VERSION];
    [s appendFormat:@"objectSet: %@ (%@)\n", gObjectSet ? NSStringFromClass([gObjectSet class]) : @"none", gObjectSetSource ?: @"-"];
    [s appendFormat:@"variant: %ld  requests: %lu  ok: %lu  emptyStreak: %lu  gaveUp: %d\n",
        (long)[[TPPrefs defaults] integerForKey:kVariantKey], (unsigned long)gSessionCount,
        (unsigned long)gSuccessCount, (unsigned long)gEmptyStreak, gParserGaveUp];
    [s appendFormat:@"built: disabled=%d strikes=%ld last=%@ session=%d svc=%d\n", [[TPPrefs defaults] boolForKey:kSynthDisabled],
        (long)[[TPPrefs defaults] integerForKey:kSynthStrikes], [[TPPrefs defaults] stringForKey:@"tp_author_synth_last"] ?: @"-", gUserSession != nil, gPandoService != nil];
    [s appendFormat:@"cached: %lu  queue: %lu  paused: %.0fs  errorStreak: %lu\n", (unsigned long)gCache.count, (unsigned long)gQueue.count, [self pausedRemaining], (unsigned long)gErrorStreak];
    NSDictionary *q = [[TPPrefs defaults] dictionaryForKey:kQuotaKey];
    [s appendFormat:@"quota: %@/%lu this hour, %@/%lu today\n", q[@"hn"] ?: @0, (unsigned long)kHourMax, q[@"dn"] ?: @0, (unsigned long)kDayMax];
    TPAppendOnScreen(s);
    if (gDiag.length) [s appendString:gDiag];
    return s;
}

#pragma mark - Cache

// A cache entry as saved or imported from a backup: a dictionary whose text fields really are text.
// Anything else (a hand-edited or damaged backup) would crash on the first -length / -hasPrefix:.
static BOOL TPEntryValid(id e) {
    if (![e isKindOfClass:[NSDictionary class]]) return NO;
    for (NSString *k in @[@"location", @"joined", @"number", @"u", @"n"]) {
        id v = ((NSDictionary *)e)[k];
        if (v && ![v isKindOfClass:[NSString class]]) return NO;
    }
    for (NSString *k in @[@"x", @"v", @"hidden", @"empty"]) {
        id v = ((NSDictionary *)e)[k];
        if (v && ![v isKindOfClass:[NSNumber class]]) return NO;
    }
    return YES;
}

// A lookup that failed (nothing read): kept only until it expires, so it's tried again.
static BOOL TPEntryFailed(NSDictionary *e) {
    return ![e[@"location"] length] && ![e[@"joined"] length] && ![e[@"hidden"] boolValue];
}

// Whether an entry can be shown: not expired, or expired less than kStaleKeep ago and not a failed
// lookup (an author's join date never changes and a location rarely does, so showing the old one
// while it's read again beats showing nothing).
static BOOL TPEntryUsable(NSDictionary *e, NSTimeInterval now) {
    double x = [e[@"x"] doubleValue];
    if (x > now) return YES;
    return !TPEntryFailed(e) && x + kStaleKeep > now;
}

// The cache lives in its own file: up to kCacheMax entries are too many for the defaults plist,
// which is rewritten whenever any setting changes.
static NSString *TPCacheFilePath(void) {
    static NSString *path;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *dir = [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject
                         stringByAppendingPathComponent:@"ThreadsPulse"];
        [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        path = [dir stringByAppendingPathComponent:@"AuthorCache.plist"];
    });
    return path;
}

static dispatch_queue_t TPCacheIOQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("ThreadsPulse.authorinfo.io", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0)); });
    return q;
}

static void TPLoadCache(void) {
    if (gCache) return;
    // One-time reset: up to 1.35.17 a single launch that ended during the first try, also one where
    // Threads was simply closed, turned the built object set off for good.
    if (![[TPPrefs defaults] boolForKey:@"tp_author_synth_v4"]) {
        [[TPPrefs defaults] setBool:YES forKey:@"tp_author_synth_v4"];
        for (NSString *k in @[kSynthDisabled, kSynthPending, kSynthStrikes, @"tp_author_synth_v3"]) [[TPPrefs defaults] removeObjectForKey:k];
    }
    if ([[TPPrefs defaults] boolForKey:kSynthPending]) {
        // The previous launch ended during a try. If it has worked before, Threads was just closed.
        // Otherwise it may have crashed: twice in a row turns the built object set off.
        [[TPPrefs defaults] removeObjectForKey:kSynthPending];
        if (![[TPPrefs defaults] boolForKey:@"tp_author_synth_worked"]) {
            NSInteger strikes = [[TPPrefs defaults] integerForKey:kSynthStrikes] + 1;
            [[TPPrefs defaults] setInteger:strikes forKey:kSynthStrikes];
            [[TPPrefs defaults] setObject:@"app closed or crashed during the try" forKey:@"tp_author_synth_last"];
            if (strikes >= 2) [[TPPrefs defaults] setBool:YES forKey:kSynthDisabled];
        }
    }
    // Threads being left or closed by the user isn't a crash.
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        if (![[TPPrefs defaults] boolForKey:kSynthPending]) return;
        [[TPPrefs defaults] removeObjectForKey:kSynthPending];
        [[TPPrefs defaults] synchronize];
    }];
    gCache = [NSMutableDictionary dictionary];
    gQueue = [NSMutableArray array];
    gPending = [NSMutableSet set];
    NSDictionary *saved = nil;
    NSData *data = [NSData dataWithContentsOfFile:TPCacheFilePath()];
    if (data) {
        id plist = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:nil];
        if ([plist isKindOfClass:[NSDictionary class]]) saved = plist;
    }
    BOOL migrated = NO;
    if (!saved) {
        // Earlier versions kept the cache in the defaults: move it to the file.
        saved = [[TPPrefs defaults] dictionaryForKey:kCacheKey];
        migrated = saved != nil;
    }
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    [saved enumerateKeysAndObjectsUsingBlock:^(NSString *pk, NSDictionary *e, BOOL *stop) {
        if (![pk isKindOfClass:[NSString class]] || !TPEntryValid(e)) return;
        if ([e[@"joined"] hasPrefix:@"#"]) return;   // bad parse from an earlier build
        if ([e[@"v"] integerValue] < 2 && e[@"joined"]) return;   // saved before the join number was kept
        if ([e[@"v"] integerValue] < 3 && e[@"joined"] && !e[@"location"]) return;   // may be a hidden location
        // Join date and handle were missed in some languages (Vietnamese): read those authors again.
        if ([e[@"v"] integerValue] < 5 && e[@"location"] && (!e[@"joined"] || ![e[@"u"] length])) return;
        if (TPEntryUsable(e, now)) gCache[pk] = e;
    }];
    if (migrated) {
        NSData *out = [NSPropertyListSerialization dataWithPropertyList:[gCache copy] format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
        if ([out writeToFile:TPCacheFilePath() atomically:YES]) [[TPPrefs defaults] removeObjectForKey:kCacheKey];
    }
}

static void TPSaveCache(void) {
    if (gCache.count > kCacheMax) {
        NSArray *keys = [gCache keysSortedByValueUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [a[@"x"] compare:b[@"x"]];
        }];
        for (NSUInteger i = 0; i < keys.count - kCacheMax; i++) [gCache removeObjectForKey:keys[i]];
    }
    NSDictionary *snapshot = [gCache copy];
    dispatch_async(TPCacheIOQueue(), ^{
        NSData *out = [NSPropertyListSerialization dataWithPropertyList:snapshot format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
        [out writeToFile:TPCacheFilePath() atomically:YES];
    });
}

static void TPSaveCacheSoon(void) {
    if (gSaveScheduled) return;
    gSaveScheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        gSaveScheduled = NO;
        TPSaveCache();
    });
}

static NSMutableDictionary<NSString *, NSString *> *gHeaderNames;   // pk -> handle seen in a feed header
static NSMutableDictionary<NSString *, NSString *> *gPostAuthors;   // post code -> its author's handle

static void TPStore(NSString *pk, NSString *location, NSString *joined, NSString *number, BOOL hidden, BOOL failed, NSDictionary *extra) {
    if (![extra[@"u"] length] && gHeaderNames[pk]) {
        NSMutableDictionary *m = [extra mutableCopy] ?: [NSMutableDictionary dictionary];
        m[@"u"] = gHeaderNames[pk];
        extra = m;
    }
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    BOOL empty = !location.length && !joined.length && !hidden;
    NSDictionary *old = gCache[pk];
    if (empty && old && !TPEntryFailed(old)) {
        // Reading an expired entry again failed: keep showing what we had and try later.
        NSMutableDictionary *m = [old mutableCopy];
        m[@"x"] = @(now + (failed ? kTTLFailure : kTTLNoLocation / 7));
        gCache[pk] = m;
        TPSaveCacheSoon();
        return;
    }
    NSMutableDictionary *e = [NSMutableDictionary dictionary];
    if (location.length) e[@"location"] = location;
    if (joined.length) e[@"joined"] = joined;
    if (number.length) e[@"number"] = number;
    if (hidden && !location.length) e[@"hidden"] = @YES;
    if ([extra[@"u"] length]) e[@"u"] = extra[@"u"];
    if ([extra[@"n"] length]) e[@"n"] = extra[@"n"];
    e[@"v"] = @5;
    if (empty && !failed) e[@"empty"] = @([old[@"empty"] integerValue] + 1);   // read, but nothing usable in it
    // Read but nothing usable in it: try again in 30 minutes the first time (it's usually a passing
    // hiccup, and the author would otherwise show nothing all day), after a day if it happens again.
    NSTimeInterval ttl = failed ? kTTLFailure
                       : location.length ? kTTLLocation
                       : !empty ? kTTLNoLocation
                       : [e[@"empty"] integerValue] > 1 ? kTTLNoLocation / 7 : kTTLFailure;
    e[@"x"] = @(now + ttl);
    gCache[pk] = e;
    TPSaveCacheSoon();
    TPPerfCount(TPPerfInfoUpdate);
    [NSNotificationCenter.defaultCenter postNotificationName:TPAuthorInfoDidUpdateNotification object:nil userInfo:@{ @"pk": pk }];
}

#pragma mark - Public state

+ (BOOL)enabled {
    if (![TPPrefs boolForKey:TPKeyAuthorInfo]) return NO;
    return [TPPrefs boolForKey:TPKeyAuthorLocation] || [TPPrefs boolForKey:TPKeyAuthorJoined] || [TPPrefs boolForKey:TPKeyAuthorNewBadge] || [TPPrefs boolForKey:TPKeyAuthorDefaultName];
}

+ (NSDictionary *)infoForPk:(NSString *)pk {
    if (!pk.length) return nil;
    TPLoadCache();
    NSDictionary *e = gCache[pk];
    if (!e) return nil;
    if (!TPEntryUsable(e, [NSDate date].timeIntervalSince1970)) { [gCache removeObjectForKey:pk]; return nil; }
    return e;
}

// No entry, or one past its time that's worth reading again. Join date and number never change, so
// an expired entry only needs reading again when the location is shown.
static BOOL TPNeedsFetch(NSString *pk) {
    NSDictionary *e = [TPAuthorInfo infoForPk:pk];
    if (!e) return YES;
    if ([e[@"x"] doubleValue] > [NSDate date].timeIntervalSince1970) return NO;
    return [TPPrefs boolForKey:TPKeyAuthorLocation];
}

// Already shown from an expired entry: read after authors that show nothing yet.
static BOOL TPIsStale(NSString *pk) {
    NSDictionary *e = gCache[pk];
    return e && [e[@"x"] doubleValue] <= [NSDate date].timeIntervalSince1970;
}

+ (NSTimeInterval)pausedRemaining {
    NSTimeInterval until = [[TPPrefs defaults] doubleForKey:kPausedKey];
    NSTimeInterval left = until - [NSDate date].timeIntervalSince1970;
    return left > 0 ? left : 0;
}

+ (NSString *)pausedKind {
    return [self pausedRemaining] > 0 ? [[TPPrefs defaults] stringForKey:kPausedKindKey] : nil;
}

+ (void)resume {
    [[TPPrefs defaults] removeObjectForKey:kPausedKey];
    [[TPPrefs defaults] removeObjectForKey:kPausedKindKey];
    [[TPPrefs defaults] removeObjectForKey:kQuotaKey];
    gParserGaveUp = NO;
    gEmptyStreak = 0;
    gErrorStreak = 0;
    [self log:@"resumed by user"];
    [self pump];
}

+ (NSDictionary *)exportCache {
    TPLoadCache();
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    [gCache enumerateKeysAndObjectsUsingBlock:^(NSString *pk, NSDictionary *e, BOOL *stop) {
        if (TPEntryFailed(e) || !TPEntryUsable(e, now)) return;
        out[pk] = e;
    }];
    return out;
}

+ (NSInteger)importCache:(NSDictionary *)entries {
    if (![entries isKindOfClass:[NSDictionary class]]) return 0;
    TPLoadCache();
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    NSArray<NSString *> *allowed = @[@"location", @"joined", @"number", @"u", @"n", @"x", @"v", @"hidden", @"empty"];
    __block NSInteger n = 0;
    [entries enumerateKeysAndObjectsUsingBlock:^(id pk, id e, BOOL *stop) {
        if (![pk isKindOfClass:[NSString class]] || !TPEntryValid(e)) return;
        if ([e[@"v"] integerValue] < 3 || TPEntryFailed(e) || !TPEntryUsable(e, now)) return;
        if ([gCache[pk][@"x"] doubleValue] >= [e[@"x"] doubleValue]) return;
        NSMutableDictionary *clean = [NSMutableDictionary dictionaryWithCapacity:allowed.count];
        for (NSString *k in allowed) if (e[k]) clean[k] = e[k];
        gCache[pk] = clean;
        n++;
    }];
    if (n) {
        TPSaveCache();   // right away: Threads may be restarted just after an import
        [NSNotificationCenter.defaultCenter postNotificationName:TPAuthorInfoDidUpdateNotification object:nil userInfo:@{}];
    }
    return n;
}

+ (void)clearCache {
    TPLoadCache();
    [gCache removeAllObjects];
    [[TPPrefs defaults] removeObjectForKey:kCacheKey];
    dispatch_async(TPCacheIOQueue(), ^{ [NSFileManager.defaultManager removeItemAtPath:TPCacheFilePath() error:nil]; });
    [NSNotificationCenter.defaultCenter postNotificationName:TPAuthorInfoDidUpdateNotification object:nil userInfo:@{}];
}

// The same authors Location Stats and the backup count: expired entries and failed lookups left out.
+ (NSUInteger)cachedCount { return [self allEntries].count; }

+ (NSArray<NSDictionary *> *)allEntries {
    TPLoadCache();
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    NSMutableArray *out = [NSMutableArray array];
    [gCache enumerateKeysAndObjectsUsingBlock:^(NSString *pk, NSDictionary *e, BOOL *stop) {
        if (TPEntryFailed(e) || !TPEntryUsable(e, now)) return;
        NSMutableDictionary *m = [e mutableCopy];
        m[@"pk"] = pk;
        [out addObject:m];
    }];
    return out;
}

+ (NSString *)flagForCountry:(NSString *)name { return TPFlagForCountry(name); }
+ (NSString *)countryCodeForName:(NSString *)name { return name.length ? TPCountryCode(name) : nil; }
+ (NSUInteger)sessionRequestCount { return gSessionCount; }

+ (void)noteUserSession:(id)session {
    if (!session) return;
    if (NSThread.isMainThread) { gUserSession = session; return; }
    dispatch_async(dispatch_get_main_queue(), ^{ gUserSession = session; });
}
+ (void)noteService:(id)obj kind:(NSString *)kind {
    if (!obj || !kind.length) return;
    void (^apply)(void) = ^{
        if ([kind isEqualToString:@"pando"]) gPandoService = obj;
        else if ([kind isEqualToString:@"consistency"]) gPandoConsistency = obj;
        else if ([kind isEqualToString:@"analytics"]) gAnalytics = obj;
    };
    if (NSThread.isMainThread) apply();
    else dispatch_async(dispatch_get_main_queue(), apply);
}

// Builds an object set holding the logged-in session, so reading can start without the user
// opening "About this profile" first. Guarded: a crash during the first try disables it for good.
static id TPBuildObjectSet(NSInteger subtype) {
    id session = gUserSession;
    Class OS = objc_getClass("BKObjectSet"), SC = objc_getClass("IGSessionContext");
    if (!session || !OS || !SC) return nil;
    id os = [[OS alloc] init];
    Ivar tiv = class_getInstanceVariable(OS, "_table");
    if (!os || !tiv) return nil;
    NSMapTable *t = object_getIvar(os, tiv);
    if (![t isKindOfClass:[NSMapTable class]]) {
        t = [[NSMapTable alloc] initWithKeyOptions:NSPointerFunctionsStrongMemory | NSPointerFunctionsObjectPointerPersonality
                                      valueOptions:NSPointerFunctionsStrongMemory capacity:8];
        object_setIvar(os, tiv, t);
    }
    id ctx = [[SC alloc] init];
    Ivar us = class_getInstanceVariable(SC, "_loggedInContext_userSession");
    Ivar st = class_getInstanceVariable(SC, "_subtype");
    if (!ctx || !us || !st) return nil;
    object_setIvar(ctx, us, session);
    *(unsigned long long *)((char *)(__bridge void *)ctx + ivar_getOffset(st)) = (unsigned long long)subtype;
    [t setObject:ctx forKey:SC];
    Class foa = objc_getClass("FOAUserSession");
    if (foa) [t setObject:session forKey:foa];
    Class pc;
    if (gPandoService && (pc = objc_getClass("PNPandoGraphQLService"))) [t setObject:gPandoService forKey:pc];
    if (gPandoConsistency && (pc = objc_getClass("PNPandoGraphQLConsistency"))) [t setObject:gPandoConsistency forKey:pc];
    Protocol *alp = objc_getProtocol("FBAnalyticsLogging");
    if (gAnalytics && alp) [t setObject:gAnalytics forKey:(id)alp];
    for (NSString *name in @[@"BKGlobalStateStore", @"BKBloksSessionStore"]) {
        Class c = objc_getClass(name.UTF8String);
        id v = c ? [[c alloc] init] : nil;
        if (v) [t setObject:v forKey:c];
    }
    return os;
}

+ (void)noteObjectSet:(id)objectSet source:(NSString *)source {
    if (!objectSet || (NSThread.isMainThread && gSelfCall)) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([gBadObjectSets containsObject:objectSet]) return;
        if (objectSet != gObjectSet) [self log:[NSString stringWithFormat:@"objectSet captured from %@ (%@)", source, NSStringFromClass([objectSet class])]];
        BOOL first = gObjectSet == nil;
        gObjectSet = objectSet;
        gObjectSetSource = source;
        // Authors seen before reading could start were dropped from the queue once they left the
        // screen; pick up the ones on screen now, or they'd wait until their header lays out again.
        if (first) TPRequeueVisible();
        if (gQueue.count && !gInFlight) [self pump];
    });
}

#pragma mark - Joined date

// Usernames Threads assigns when none is chosen at sign-up: an animal word, a dot and 6-8 digits
// (camel.253044). Word list and rule from lee-su-threads (MIT, see ThirdPartyLicenses). Only that exact form matches.
+ (BOOL)isDefaultUsername:(NSString *)username {
    if (username.length < 8) return NO;
    static NSSet *animals;
    static NSRegularExpression *re;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        animals = [NSSet setWithArray:@[@"aardvark", @"alligator", @"armadillo", @"badger", @"bat", @"bear", @"camel", @"capybara", @"chameleon", @"cheetah", @"chipmunk", @"crab", @"deer", @"dinosaur", @"dolphin", @"dragon", @"duck", @"elephant", @"elk", @"fox", @"gazelle", @"gecko", @"giraffe", @"goat", @"goose", @"hamster", @"hawk", @"horse", @"iguana", @"jellyfish", @"kangaroo", @"kitty", @"koala", @"lemming", @"leopard", @"lion", @"llama", @"lynx", @"macaque", @"marmoset", @"millipede", @"mongoose", @"moose", @"mouse", @"otter", @"owl", @"panda", @"panther", @"penguin", @"pigeon", @"platypus", @"quail", @"rabbit", @"reindeer", @"rhea", @"rhino", @"scorpion", @"seal", @"sheep", @"shrimp", @"sloth", @"spoonbill", @"squirrel", @"swan", @"tiger", @"turtle", @"unicorn", @"wolf", @"zebra"]];
        re = [NSRegularExpression regularExpressionWithPattern:@"^([a-z]+)\\.(\\d{6,8})$" options:0 error:nil];
    });
    NSString *u = username.lowercaseString;
    NSTextCheckingResult *m = [re firstMatchInString:u options:0 range:NSMakeRange(0, u.length)];
    return m && [animals containsObject:[u substringWithRange:[m rangeAtIndex:1]]];
}

// Arabic text may write numbers with its own digits (٢٠٢٤): turn those into 0-9.
static NSString *TPPlainDigits(NSString *s) {
    NSMutableString *out = nil;
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        unichar zero = c >= 0x0660 && c <= 0x0669 ? 0x0660 : (c >= 0x06F0 && c <= 0x06F9 ? 0x06F0 : 0);
        if (!zero) continue;
        if (!out) out = [s mutableCopy];
        [out replaceCharactersInRange:NSMakeRange(i, 1) withString:[NSString stringWithFormat:@"%d", c - zero]];
    }
    return out ?: s;
}

// Month index (year * 12 + month - 1) of the join date, or -1 when it can't be read.
static NSInteger TPJoinMonthIndex(NSString *joined) {
    joined = TPPlainDigits(joined);
    static NSRegularExpression *yr, *cjk, *vi;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        yr  = [NSRegularExpression regularExpressionWithPattern:@"(\\d{4})" options:0 error:nil];
        cjk = [NSRegularExpression regularExpressionWithPattern:@"(\\d{1,2})\\s*[月월]" options:0 error:nil];
        // Vietnamese: "tháng 4 năm 2024".
        vi  = [NSRegularExpression regularExpressionWithPattern:@"th[aá]ng\\s*(\\d{1,2})" options:NSRegularExpressionCaseInsensitive error:nil];
    });
    NSRange all = NSMakeRange(0, joined.length);
    NSTextCheckingResult *ym = [yr firstMatchInString:joined options:0 range:all];
    if (!ym) return -1;
    NSInteger year = [[joined substringWithRange:[ym rangeAtIndex:1]] integerValue];
    NSInteger month = -1;
    NSTextCheckingResult *cm = [cjk firstMatchInString:joined options:0 range:all];
    if (cm) month = [[joined substringWithRange:[cm rangeAtIndex:1]] integerValue];
    if (month < 1) {
        NSTextCheckingResult *vm = [vi firstMatchInString:joined options:0 range:all];
        if (vm) month = [[joined substringWithRange:[vm rangeAtIndex:1]] integerValue];
    }
    if (month < 1) {
        // English, Russian (any case ending) and Arabic (the names used in Egypt and the Gulf, then in
        // the Levant and Iraq, then in the Maghreb).
        NSArray<NSArray<NSString *> *> *names = @[
            @[@"jan", @"янв", @"يناير", @"كانون الثاني", @"جانفي"],
            @[@"feb", @"фев", @"فبراير", @"شباط", @"فيفري"],
            @[@"mar", @"мар", @"مارس", @"آذار"],
            @[@"apr", @"апр", @"أبريل", @"ابريل", @"إبريل", @"نيسان", @"أفريل"],
            @[@"may", @"май", @"мая", @"مايو", @"أيار", @"ماي"],
            @[@"jun", @"июн", @"يونيو", @"حزيران", @"جوان"],
            @[@"jul", @"июл", @"يوليو", @"تموز", @"جويلية"],
            @[@"aug", @"авг", @"أغسطس", @"اغسطس", @"آب", @"أوت", @"غشت"],
            @[@"sep", @"сен", @"سبتمبر", @"أيلول", @"شتنبر"],
            @[@"oct", @"окт", @"أكتوبر", @"اكتوبر", @"تشرين الأول", @"تشرين الاول"],
            @[@"nov", @"ноя", @"نوفمبر", @"تشرين الثاني", @"نونبر"],
            @[@"dec", @"дек", @"ديسمبر", @"كانون الأول", @"دجنبر"],
        ];
        NSString *low = [joined.lowercaseString stringByReplacingOccurrencesOfString:@"\u00a0" withString:@" "];
        for (NSUInteger i = 0; i < names.count && month < 1; i++)
            for (NSString *n in names[i]) if ([low containsString:n]) { month = i + 1; break; }
    }
    if (month < 1 || month > 12) return -1;
    return year * 12 + (month - 1);
}

// Asked for every author header laid out, several times per layout: the parsed month of each join
// date is kept, and the regexes and calendar are built once.
+ (BOOL)isNewAccount:(NSString *)joined {
    if (![joined isKindOfClass:[NSString class]] || !joined.length) return NO;
    static NSCache<NSString *, NSNumber *> *months;
    static NSCalendar *greg;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        months = [NSCache new];
        months.countLimit = 512;
        greg = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian]; // ROC calendar users would get year 115
    });
    NSNumber *cached = [months objectForKey:joined];
    NSInteger joinedIdx = cached ? cached.integerValue : TPJoinMonthIndex(joined);
    if (!cached) [months setObject:@(joinedIdx) forKey:joined];
    if (joinedIdx < 0) return NO;
    NSDateComponents *now;
    @synchronized (greg) { now = [greg components:NSCalendarUnitYear | NSCalendarUnitMonth fromDate:[NSDate date]]; }
    NSInteger nowIdx = now.year * 12 + (now.month - 1);
    return nowIdx - joinedIdx <= 2 && nowIdx - joinedIdx >= 0;
}

#pragma mark - Pointer safety

// A class pointer read from memory counts as a class when it lies inside a loaded image (the app,
// a framework or the system). objc_copyClassList used to supply the full list, but it loads every
// class in Threads at once, which crashes on iOS 16.
// A real class's isa (its metaclass) and the metaclass's isa (the root metaclass) also lie in an
// image; checking all three with dladdr only ever reads memory inside loaded images.
static BOOL TPIsImageClass(uintptr_t isa) {
    for (int depth = 0; depth < 3; depth++) {
        if (isa < 0x100000000ULL || (isa & 7)) return NO;
        Dl_info info;
        if (!dladdr((const void *)isa, &info) || !info.dli_fname) return NO;
        if (depth == 2) return YES;
        uintptr_t raw = *(const uintptr_t *)isa;
        uintptr_t m1 = raw & 0x0000000ffffffff8ULL;
        uintptr_t m2 = raw & 0x007ffffffffffff8ULL;
        if (m1 != m2 && m2 >= 0x100000000ULL) {
            Dl_info nextInfo;
            isa = (dladdr((const void *)m2, &nextInfo) && nextInfo.dli_fname) ? m2 : m1;
        } else {
            isa = m1;
        }
    }
    return YES;
}

// Block arguments of unknown signature are received as raw pointers; only treat one as an object
// when it is a tagged pointer or a heap allocation whose isa is a known class.
static id TPAsObject(void *p) {
    uintptr_t v = (uintptr_t)p;
    if (!v) return nil;
    if ((intptr_t)v < 0) {
        // The top bit alone doesn't make a tagged pointer: error callbacks have handed over plain
        // values such as 0xFFFFF00000000000, and messaging one crashes. object_getClass only reads
        // the runtime's tag tables, so it is safe to ask; nil means no class has that tag.
        Class (*getClass)(void *) = (Class (*)(void *))object_getClass;
        Class cls = getClass(p);
        if (!cls || !TPIsImageClass((uintptr_t)(__bridge void *)cls)) return nil;
        if (strstr(class_getName(cls), "Unrecognized")) return nil;
        return (__bridge id)p;
    }
    if (v < 0x100000000ULL || (v & 7)) return nil;
    if (malloc_size(p) < 16) return nil;
    uintptr_t isa = *(uintptr_t *)p;
    const uintptr_t masks[] = { 0x0000000ffffffff8ULL, 0x007ffffffffffff8ULL, ~(uintptr_t)7 };
    for (int i = 0; i < 3; i++) {
        if (TPIsImageClass(isa & masks[i])) return (__bridge id)p;
    }
    return nil;
}

#pragma mark - String harvesting

static BOOL TPSkipClass(id obj) {
    NSString *n = NSStringFromClass([obj class]);
    for (NSString *p in @[@"UI", @"CA", @"BKObjectSet", @"BKContext", @"IGUserSession", @"FBMobileConfig", @"NSMapTable", @"NSHashTable", @"NSBundle", @"NSUserDefaults"]) {
        if ([n hasPrefix:p]) return YES;
    }
    return NO;
}

static void TPHarvestStrings(id obj, int depth, NSMutableSet<NSValue *> *visited, NSMutableArray<NSString *> *out, int *budget) {
    if (!obj || depth > 400 || *budget <= 0) return;
    (*budget)--;
    if ([obj isKindOfClass:[NSString class]]) { if ([(NSString *)obj length]) [out addObject:obj]; return; }
    if ([obj isKindOfClass:[NSAttributedString class]]) { [out addObject:[(NSAttributedString *)obj string]]; return; }
    if ([obj isKindOfClass:[NSData class]]) {
        NSData *d = obj;
        if (d.length > 2 && d.length < 4000000) {
            NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
            if ([s hasPrefix:@"for (;;);"]) s = [s substringFromIndex:9];
            id json = s ? [NSJSONSerialization JSONObjectWithData:[s dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil] : nil;
            if (json) TPHarvestStrings(json, depth + 1, visited, out, budget);
            else if (s.length) [out addObject:s];
        }
        return;
    }
    if ([obj isKindOfClass:[NSNumber class]]) { [out addObject:[@"\u241Fnum:" stringByAppendingString:[obj stringValue]]]; return; }
    if ([obj isKindOfClass:[NSDate class]] || [obj isKindOfClass:[NSURL class]]) return;
    if ([obj isKindOfClass:[UIResponder class]] || [obj isKindOfClass:[CALayer class]] || [obj isKindOfClass:[UIImage class]]) return;
    if ([obj isKindOfClass:[NSError class]]) {
        NSError *e = obj;
        [out addObject:[NSString stringWithFormat:@"NSError %@ %ld", e.domain, (long)e.code]];
        if (e.localizedDescription) [out addObject:e.localizedDescription];
        TPHarvestStrings(e.userInfo, depth + 1, visited, out, budget);
        return;
    }
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSDictionary *d = obj;
        if (d[@"text"] || d[@"text_style"] || d[@"on_bind"]) {
            id style = d[@"text_style"];
            if ([style isKindOfClass:[NSString class]]) [out addObject:[@"␟style:" stringByAppendingString:style]];
        }
        for (id k in d) TPHarvestStrings(d[k], depth + 1, visited, out, budget);
        return;
    }
    if ([obj isKindOfClass:[NSArray class]] || [obj isKindOfClass:[NSOrderedSet class]] || [obj isKindOfClass:[NSSet class]]) {
        for (id v in obj) TPHarvestStrings(v, depth + 1, visited, out, budget);
        return;
    }
    if (TPSkipClass(obj) || depth > 14) return;
    NSValue *key = [NSValue valueWithPointer:(__bridge const void *)obj];
    if ([visited containsObject:key]) return;
    [visited addObject:key];
    for (Class c = object_getClass(obj); c && c != [NSObject class]; c = class_getSuperclass(c)) {
        unsigned int n = 0;
        Ivar *ivars = class_copyIvarList(c, &n);
        for (unsigned int i = 0; i < n; i++) {
            const char *enc = ivar_getTypeEncoding(ivars[i]);
            if (!enc || enc[0] != '@' || enc[1] == '?') continue;
            id v = object_getIvar(obj, ivars[i]);
            TPHarvestStrings(v, depth + 1, visited, out, budget);
        }
        free(ivars);
    }
}

static NSString *TPDecodeEscapes(NSString *s) {
    if (![s containsString:@"\\u"]) return s;
    NSString *wrapped = [NSString stringWithFormat:@"\"%@\"", [s stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""]];
    id v = [NSJSONSerialization JSONObjectWithData:[wrapped dataUsingEncoding:NSUTF8StringEncoding] options:NSJSONReadingFragmentsAllowed error:nil];
    return [v isKindOfClass:[NSString class]] ? v : s;
}

// Bloks hides the location in a conditional binding: (bk.action.core.If, cond, "Taiwan", "Not shared")
static NSString *TPValueFromBinding(NSString *s) {
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"\"((?:[^\"\\\\]|\\\\.)*)\"\\s*,\\s*\"((?:[^\"\\\\]|\\\\.)+)\"" options:0 error:nil];
    NSTextCheckingResult *m = [re firstMatchInString:s options:0 range:NSMakeRange(0, s.length)];
    if (!m) return nil;
    NSString *a = TPDecodeEscapes([s substringWithRange:[m rangeAtIndex:1]]);
    NSString *b = TPDecodeEscapes([s substringWithRange:[m rangeAtIndex:2]]);
    return a.length ? a : b;
}

static NSArray<NSString *> *kJoinedLabels, *kLocationLabels, *kNameLabels, *kSkipLabels;

static void TPInitLabels(void) {
    if (kJoinedLabels) return;
    kJoinedLabels   = @[@"Joined", @"已加入", @"加入日期", @"加入時間", @"加入时间", @"参加日", @"가입일", @"가입 날짜", @"Se unió", @"Inscrit(e)",
                        @"Đã tham gia", @"Ngày tham gia", @"Tham gia"];
    kLocationLabels = @[@"Based in", @"所在地點", @"所在地", @"所在地区", @"위치", @"거주지", @"Ubicación"];
    kNameLabels     = @[@"Name", @"名稱", @"名称", @"名前", @"이름", @"Tên", @"Họ tên", @"Nombre", @"Nom"];
    kSkipLabels     = @[
                        @"Former usernames", @"Previous usernames", @"先前的用戶名稱", @"先前的使用者名稱", @"先前的用户名称", @"以前のユーザーネーム", @"이전 사용자 이름",
                        @"Verified by Meta", @"Meta 驗證", @"Meta 验证", @"Metaにより認証", @"Metaにより認証済み", @"Meta認証", @"Meta 인증", @"Meta 인증 완료"];
}

static BOOL TPIsLabel(NSString *s) {
    return [kJoinedLabels containsObject:s] || [kLocationLabels containsObject:s] || [kNameLabels containsObject:s] || [kSkipLabels containsObject:s];
}

static NSString *TPCleanValue(NSString *raw) {
    NSString *s = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if ([s hasPrefix:@"("] && [s containsString:@"\""]) s = TPValueFromBinding(s);
    s = [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!s.length || s.length > 80 || [s hasPrefix:@"␟"] || [s hasPrefix:@"http"] || TPIsLabel(s)) return nil;
    return s;
}

// The native response is a Bloks action bundle whose state entries look like
//   <id> | gs | THREADS_ABOUT_THIS_PROFILE:<name> | p | <value>
// Collect name -> value; a value that is really the next entry's id (followed by "gs") is absent.
static NSDictionary<NSString *, NSString *> *TPStateValues(NSArray<NSString *> *strings) {
    static NSString *const prefix = @"THREADS_ABOUT_THIS_PROFILE:";
    NSMutableDictionary *m = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < strings.count; i++) {
        NSString *k = strings[i];
        if (![k hasPrefix:prefix]) continue;
        NSString *name = [k substringFromIndex:prefix.length];
        NSUInteger j = i + 1;
        if (j < strings.count && [strings[j] isEqualToString:@"p"]) j++;
        if (j >= strings.count) continue;
        NSString *v = strings[j];
        if (j + 1 < strings.count && [strings[j + 1] isEqualToString:@"gs"]) continue;
        if ([v hasPrefix:prefix]) continue;
        if ([v hasPrefix:@"␟num:"]) v = [v substringFromIndex:5];
        if (v.length && !m[name]) m[name] = v;
    }
    return m;
}

static BOOL TPLooksLikeMonth(NSString *v) {
    // A join date such as "2023年7月", "July 2023" or "2023년 7월": a plausible year that isn't part
    // of a colour (#FF000000), number or id.
    if (!v.length || v.length > 40 || [v hasPrefix:@"#"] || [v hasPrefix:@"("] || [v hasPrefix:@"http"]) return NO;
    return [TPPlainDigits(v) rangeOfString:@"(?<![0-9A-Za-z])(19|20)\\d{2}(?![0-9A-Za-z])" options:NSRegularExpressionSearch].length > 0;
}

static NSString *TPMonthFromTimestamp(double t) {
    if (t > 1e12) t /= 1000;
    if (t < 1.0e9 || t > 4.0e9) return nil;
    NSDateFormatter *f = [NSDateFormatter new];
    f.locale = NSLocale.currentLocale;
    f.dateFormat = [NSDateFormatter dateFormatFromTemplate:@"yMMMM" options:0 locale:f.locale];
    return [f stringFromDate:[NSDate dateWithTimeIntervalSince1970:t]];
}

static NSDictionary *TPParseState(NSDictionary<NSString *, NSString *> *st) {
    NSString *location = nil, *joined = nil;
    BOOL countryHidden = [st[@"about_this_profile_country_visibility"] isEqualToString:@"0"];
    for (NSString *name in st) {
        NSString *v = st[name], *n = name.lowercaseString;
        if (countryHidden) break;
        if ([n hasSuffix:@"_visibility"] || [n containsString:@"visib"]) continue;
        if (!location && ([n hasSuffix:@"country"] || [n hasSuffix:@"location"] || [n hasSuffix:@"based_in"]) && !TPLooksLikeMonth(v)) location = v;
    }
    for (NSString *name in st) {
        NSString *v = st[name], *n = name.lowercaseString;
        if (!([n containsString:@"join"] || [n containsString:@"date"] || [n containsString:@"creat"])) continue;
        if (TPLooksLikeMonth(v)) { joined = v; break; }
        double t = v.doubleValue;
        NSString *m = TPMonthFromTimestamp(t);
        if (m) { joined = m; break; }
    }
    if (!joined) for (NSString *name in st) if (TPLooksLikeMonth(st[name])) { joined = st[name]; break; }
    if (joined) {
        NSRange dot = [joined rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"·•"]];
        if (dot.location != NSNotFound) joined = [[joined substringToIndex:dot.location] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    }
    NSMutableDictionary *r = [NSMutableDictionary dictionary];
    if (location.length) r[@"location"] = location;
    if (joined.length) r[@"joined"] = joined;
    return r;
}

static NSDictionary *TPParseStrings(NSArray<NSString *> *strings) {
    TPInitLabels();
    NSDictionary *st = TPStateValues(strings);
    NSDictionary *fromState = st.count ? TPParseState(st) : nil;
    NSString *location = nil, *joined = nil, *number = nil, *username = nil, *fullName = nil;
    // "Name" row: "Display Name（@handle" (the closing bracket is a separate span) or just "handle".
    for (NSUInteger i = 0; i < strings.count && !username; i++) {
        NSString *s = [strings[i] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (![kNameLabels containsObject:s]) continue;
        for (NSUInteger j = i + 1; j < strings.count && j <= i + 12; j++) {
            NSString *v = [strings[j] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            NSRange at = [v rangeOfString:@"@"];
            if (at.location != NSNotFound) {
                NSString *h = [v substringFromIndex:at.location + 1];
                NSRange bad = [h rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._"].invertedSet];
                if (bad.location != NSNotFound) h = [h substringToIndex:bad.location];
                if (h.length) {
                    username = h;
                    NSString *n = [[v substringToIndex:at.location] stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@" （("]];
                    if (n.length) fullName = n;
                }
                break;
            }
            if ([v rangeOfString:@"^[A-Za-z0-9._]{2,30}$" options:NSRegularExpressionSearch].location != NSNotFound &&
                ![v hasSuffix:@"dp"] && ![v hasSuffix:@"sp"] && ![@[@"normal", @"semibold", @"bold", @"column", @"row", @"center"] containsObject:v]) {
                username = v;
                break;
            }
        }
    }
    for (NSUInteger i = 0; i < strings.count; i++) {
        NSString *s = [strings[i] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        BOOL isJoined = [kJoinedLabels containsObject:s];
        BOOL isLocation = [kLocationLabels containsObject:s];
        if (!isJoined && !isLocation) continue;
        for (NSUInteger j = i + 1; j < strings.count && j <= i + 40; j++) {
            NSString *t = [strings[j] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (TPIsLabel(t)) break;
            NSString *v = TPCleanValue(t);
            if (!v) continue;
            if (isJoined && !TPLooksLikeMonth(v)) continue;
            if (isLocation && ([v hasSuffix:@"dp"] || [v hasSuffix:@"sp"] || [v hasPrefix:@"#"] || [v hasPrefix:@"("] ||
                               [@[@"column", @"row", @"visible", @"gone", @"semibold", @"normal", @"bold", @"center", @"start", @"end"] containsObject:v])) continue;
            if (isJoined && !joined) {
                NSRange dot = [v rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"·•"]];
                joined = [(dot.location != NSNotFound ? [v substringToIndex:dot.location] : v)
                          stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
                if (dot.location != NSNotFound)
                    number = [[v substringFromIndex:dot.location + 1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            } else if (isLocation && !location) {
                location = v;
            }
            break;
        }
    }
    // A language whose "Joined" label isn't listed: the join row is still the one value that holds
    // a month and the join number, separated by a dot ("tháng 4 năm 2024 · 100M+").
    if (!joined) {
        for (NSString *raw in strings) {
            NSString *v = TPCleanValue(raw);
            if (!v || !TPLooksLikeMonth(v)) continue;
            NSRange dot = [v rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"·•"]];
            if (dot.location == NSNotFound) continue;
            NSString *tail = [[v substringFromIndex:dot.location + 1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            if (![tail rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet].length) continue;
            joined = [[v substringToIndex:dot.location] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            number = tail;
            break;
        }
    }
    // A language whose "Name" label isn't listed: the Name row is still the one value written as
    // "Display Name (@handle" or "@handle".
    if (!username) {
        NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"^(?:(.*?)\\s*[（(]\\s*)?@([A-Za-z0-9._]{2,30})\\s*[）)]?$" options:0 error:nil];
        for (NSString *raw in strings) {
            NSString *v = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (v.length > 100 || ![v containsString:@"@"]) continue;
            NSTextCheckingResult *m = [re firstMatchInString:v options:0 range:NSMakeRange(0, v.length)];
            if (!m) continue;
            username = [v substringWithRange:[m rangeAtIndex:2]];
            if ([m rangeAtIndex:1].location != NSNotFound) {
                NSString *n = [[v substringWithRange:[m rangeAtIndex:1]] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
                if (n.length) fullName = n;
            }
            break;
        }
    }
    NSMutableDictionary *r = [NSMutableDictionary dictionary];
    if (location) r[@"location"] = location;
    if (joined) r[@"joined"] = joined;
    if (number.length && number.length <= 24) r[@"number"] = number;
    if (username.length) r[@"u"] = username;
    if (fullName.length && fullName.length <= 60) r[@"n"] = fullName;
    if (fromState[@"location"]) r[@"location"] = fromState[@"location"];
    if (!r[@"joined"] && fromState[@"joined"]) r[@"joined"] = fromState[@"joined"];
    if ([st[@"about_this_profile_country_visibility"] isEqualToString:@"0"] ||
        [@[@"未分享", @"Not shared", @"未分享地點", @"共有されていません", @"공유되지 않음"] containsObject:r[@"location"] ?: @""]) {
        [r removeObjectForKey:@"location"];
        r[@"hidden"] = @YES;
    }
    return r;
}

static BOOL TPLooksRateLimited(NSArray<NSString *> *strings, BOOL success) {
    for (NSString *s in strings) {
        NSString *l = s.lowercaseString;
        if ([l containsString:@"feedback_required"] || [l containsString:@"rate limit"] || [l containsString:@"ratelimit"] ||
            [l containsString:@"too many requests"] || [l containsString:@"please wait a few minutes"] ||
            [l containsString:@"restrict certain activity"] || [l containsString:@"temporarily restrict"] ||
            [l containsString:@"temporarily block"]) return YES;
        if (success) continue;
        if ([l containsString:@"spam"] || [l containsString:@"try again later"] || [l containsString:@"checkpoint"] ||
            ([l hasPrefix:@"nserror "] && [l hasSuffix:@" 429"])) return YES;
    }
    return NO;
}

#pragma mark - Queue

static CGFloat TPPkRank(NSString *pk, CGFloat *screenHeight);

+ (void)requestPk:(NSString *)pk {
    if (!pk.length || ![self enabled]) return;
    TPLoadCache();
    if ([gPending containsObject:pk] || [pk isEqualToString:gInFlightPk] || !TPNeedsFetch(pk)) return;
    if ([self pausedRemaining] > 0 || gParserGaveUp) return;
    [gQueue addObject:pk];
    [gPending addObject:pk];
    // Full: drop the author farthest from the screen (scrolled away first), not the oldest, which
    // is usually the one at the top of the screen.
    while (gQueue.count > kQueueMax) {
        NSString *drop = nil;
        CGFloat worst = -2;
        for (NSString *q in gQueue) {
            CGFloat r = TPPkRank(q, NULL);
            if (r < 0) r = CGFLOAT_MAX;
            if (r >= worst) { worst = r; drop = q; }
        }
        [gQueue removeObject:drop];
        [gPending removeObject:drop];
    }
    [self pump];
}

// Saved right away (not at the next defaults flush), so a crash or a force quit can't lose it.
static void TPPauseFor(NSTimeInterval seconds, NSString *kind, NSString *why) {
    NSTimeInterval until = [NSDate date].timeIntervalSince1970 + seconds;
    if (until <= [[TPPrefs defaults] doubleForKey:kPausedKey]) return;
    [[TPPrefs defaults] setDouble:until forKey:kPausedKey];
    [[TPPrefs defaults] setObject:kind forKey:kPausedKindKey];
    [[TPPrefs defaults] synchronize];
    [gQueue removeAllObjects];
    [gPending removeAllObjects];
    [TPAuthorInfo log:[NSString stringWithFormat:@"PAUSED %.0f min: %@", seconds / 60, why ?: @"?"]];
}

static void TPPauseForRateLimit(NSString *why) {
    TPPauseFor(kCooldown, @"limit", why);
    [TPHUD toast:TPL(@"Threads asked to slow down. Author info paused for 1 hour.")];
}

// Failed requests in a row: 3 -> 5 min, 4 -> 15 min, more -> 1 hour. A single failure is often just
// the network, but a run of them usually means Threads is limiting activity without saying so in
// words we recognise; carrying on would make it worse.
static void TPNoteRequestError(NSString *why) {
    gErrorStreak++;
    if (gErrorStreak < 3) return;
    NSTimeInterval w = gErrorStreak == 3 ? 5 * 60 : (gErrorStreak == 4 ? 15 * 60 : kCooldown);
    TPPauseFor(w, @"errors", [NSString stringWithFormat:@"%lu errors in a row (%@)", (unsigned long)gErrorStreak, why ?: @"?"]);
}

// Requests per hour and per day, kept across launches (a relaunch used to start the count over).
// Returns NO, and pauses until the window ends, once either is used up.
static BOOL TPQuotaAllows(void) {
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    NSDictionary *q = [[TPPrefs defaults] dictionaryForKey:kQuotaKey];
    double h0 = [q[@"h0"] doubleValue], d0 = [q[@"d0"] doubleValue];
    NSUInteger hn = (now >= h0 && now - h0 < 3600) ? [q[@"hn"] unsignedIntegerValue] : 0;
    NSUInteger dn = (now >= d0 && now - d0 < 86400) ? [q[@"dn"] unsignedIntegerValue] : 0;
    if (hn >= kHourMax) { TPPauseFor(h0 + 3600 - now + 1, @"hour", @"hourly limit"); return NO; }
    if (dn >= kDayMax) { TPPauseFor(d0 + 86400 - now + 1, @"day", @"daily limit"); return NO; }
    return YES;
}

static void TPQuotaCount(void) {
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    NSDictionary *q = [[TPPrefs defaults] dictionaryForKey:kQuotaKey];
    double h0 = [q[@"h0"] doubleValue], d0 = [q[@"d0"] doubleValue];
    NSUInteger hn = [q[@"hn"] unsignedIntegerValue], dn = [q[@"dn"] unsignedIntegerValue];
    if (now < h0 || now - h0 >= 3600) { h0 = now; hn = 0; }
    if (now < d0 || now - d0 >= 86400) { d0 = now; dn = 0; }
    [[TPPrefs defaults] setObject:@{ @"h0": @(h0), @"hn": @(hn + 1), @"d0": @(d0), @"dn": @(dn + 1) } forKey:kQuotaKey];
}

static NSDictionary *TPParams(NSString *pk, NSInteger variant) {
    NSDictionary *inner = @{ @"target_user_id": pk,
                             @"referer_type": @"TextPostAppProfileOverflow",
                             @"atpTriggerSessionID": NSUUID.UUID.UUIDString.lowercaseString };
    if (variant == 0) {
        NSData *d = [NSJSONSerialization dataWithJSONObject:inner options:0 error:nil];
        return @{ @"params": [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] };
    }
    return inner;
}

// The built object set failed (no response or an error, often a bad connection). Try again a few
// times with growing pauses before falling back to asking for "About this profile".
static void TPSyntheticRetryOrGiveUp(void) {
    static const NSTimeInterval waits[] = { 30, 60, 120 };
    if (gSyntheticRetries >= 3) { gSyntheticFailed = YES; return; }
    NSTimeInterval w = waits[gSyntheticRetries++];
    gSyntheticFailed = YES;   // hold off until the retry
    [TPAuthorInfo log:[NSString stringWithFormat:@"built objectSet: retrying in %.0fs", w]];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(w * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (gObjectSet) return;
        gSyntheticFailed = NO;
        [TPAuthorInfo pump];
    });
}

// Asks the user to open "About this profile" once. An alert rather than a toast, so it can't be
// missed; at most once a day.
static void TPShowSeedHint(void) {
    NSUserDefaults *d = [TPPrefs defaults];
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (now - [d doubleForKey:@"tp_author_hint_at"] < 86400) return;
    UIViewController *top = [TPDownloader topViewController];
    if (!top || top.presentedViewController || UIApplication.sharedApplication.applicationState != UIApplicationStateActive) {
        gHintShown = NO;   // try again on a later pump
        return;
    }
    [d setDouble:now forKey:@"tp_author_hint_at"];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:TPL(@"Author Info")
        message:TPL(@"Open anyone's \"About this profile\" once to start showing author info.")
        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:TPL(@"Close") style:UIAlertActionStyleCancel handler:nil]];
    [top presentViewController:a animated:YES completion:nil];
}

// The try got an answer (or ran out of time), so it didn't crash.
static void TPSynthTryEnded(void) {
    [[TPPrefs defaults] removeObjectForKey:kSynthPending];
    [[TPPrefs defaults] removeObjectForKey:kSynthStrikes];
}

static void TPSyntheticTimedOut(void) {
    if (!gInFlightSynthetic || !gSyntheticSet) return;
    TPSynthTryEnded();
    [[TPPrefs defaults] setObject:@"timeout" forKey:@"tp_author_synth_last"];
    gSyntheticSet = nil;
    [TPAuthorInfo log:@"built objectSet: no response"];
    TPSyntheticRetryOrGiveUp();
}

static void TPFinish(NSUInteger token) {
    if (token != gToken || !gInFlight) return;
    gInFlight = NO;
    gInFlightPk = nil;
    if (!gQueue.count) TPRequeueVisible();
    [TPAuthorInfo pump];
}

// Runs on the callback thread: validate and retain whatever the fetcher handed us right away.
static NSArray *TPCollectArgs(void *a, void *b, void *c, NSString **shapeOut) {
    NSMutableArray *objs = [NSMutableArray array];
    NSMutableString *shape = [NSMutableString string];
    void *args[3] = { a, b, c };
    for (int i = 0; i < 3; i++) {
        id o = TPAsObject(args[i]);
        [shape appendFormat:@"%@%@", i ? @", " : @"", o ? NSStringFromClass([o class]) : (args[i] ? @"<raw>" : @"nil")];
        if (o) [objs addObject:o];
    }
    *shapeOut = shape;
    return objs;
}

// Runs on TPParseQueue().
static NSArray<NSString *> *TPHarvestAll(NSArray *objs) {
    NSMutableArray<NSString *> *strings = [NSMutableArray array];
    NSMutableSet *visited = [NSMutableSet set];
    int budget = 6000;
    for (id o in objs) TPHarvestStrings(o, 0, visited, strings, &budget);
    if (strings.count < 3) {
        for (id o in objs) {
            NSString *d = nil;
            @try { d = [o description]; } @catch (__unused NSException *e) {}
            if (d.length) [strings addObject:d];
        }
    }
    return strings;
}

static void TPHandleResult(NSUInteger token, NSString *pk, NSInteger variant, BOOL success, NSArray<NSString *> *strings, NSString *shape) {
    if (token != gToken || !gInFlight) return;
    [TPAuthorInfo log:[NSString stringWithFormat:@"%@ pk=%@ v%ld args(%@) strings=%lu", success ? @"OK" : @"ERR", pk, (long)variant, shape, (unsigned long)strings.count]];

    if (TPLooksRateLimited(strings, success)) {
        TPPauseForRateLimit([strings componentsJoinedByString:@" | "].length > 160
                            ? [[strings componentsJoinedByString:@" | "] substringToIndex:160]
                            : [strings componentsJoinedByString:@" | "]);
        TPFinish(token);
        return;
    }

    NSString *joinedAll = [strings componentsJoinedByString:@" | "];
    BOOL usedSynthetic = gInFlightSynthetic && gSyntheticSet;
    if (usedSynthetic && !success && gObjectSet && gObjectSet != gSyntheticSet) {
        // The built object set failed right as Threads' own arrived (seen at launch: GraphQL error
        // 1675030): read this author again on Threads' own one, without counting it against either.
        TPSynthTryEnded();
        [TPAuthorInfo log:@"  built objectSet failed; retrying on Threads' own"];
        [gQueue addObject:pk];
        [gPending addObject:pk];
        gInFlight = NO;
        gInFlightPk = nil;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kDelay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [TPAuthorInfo pump]; });
        return;
    }
    if (usedSynthetic) TPSynthTryEnded();
    if (usedSynthetic && success) {
        static BOOL logged;
        if (!logged) { logged = YES; [TPAuthorInfo log:[NSString stringWithFormat:@"  built objectSet works (subtype %ld)", (long)gSyntheticSubtype]]; }
        if (!gObjectSet) {   // one captured from Threads meanwhile is kept
            gObjectSet = gSyntheticSet;
            gObjectSetSource = @"Built";
        }
        [[TPPrefs defaults] setObject:[NSString stringWithFormat:@"ok (subtype %ld)", (long)gSyntheticSubtype] forKey:@"tp_author_synth_last"];
        [[TPPrefs defaults] setBool:YES forKey:@"tp_author_synth_worked"];
    } else if (usedSynthetic) {
        [[TPPrefs defaults] setObject:@"error" forKey:@"tp_author_synth_last"];
        [TPAuthorInfo log:[@"  built objectSet failed: " stringByAppendingString:joinedAll.length > 200 ? [joinedAll substringToIndex:200] : joinedAll]];
        gSyntheticSet = nil;
        if (gSyntheticSubtype < 2 && [joinedAll.lowercaseString containsString:@"no session context"]) gSyntheticSubtype++;
        else TPSyntheticRetryOrGiveUp();
        [gQueue addObject:pk];
        [gPending addObject:pk];
        gInFlight = NO;
        gInFlightPk = nil;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kDelay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [TPAuthorInfo pump]; });
        return;
    }
    if (!success && [joinedAll.lowercaseString containsString:@"no session context"]) {
        [TPAuthorInfo log:@"  objectSet has no session; waiting for another"];
        if (!gBadObjectSets) gBadObjectSets = [NSHashTable weakObjectsHashTable];
        if (gObjectSet) [gBadObjectSets addObject:gObjectSet];
        gObjectSet = nil;
        gObjectSetSource = nil;
        [gQueue addObject:pk];
        [gPending addObject:pk];
        gInFlight = NO;
        gInFlightPk = nil;
        return; // noteObjectSet: pumps again
    }

    if (!success) {
        if (!gRetried) gRetried = [NSMutableSet set];
        if (![gRetried containsObject:pk]) {
            // A single error is often passing: read this author once more before showing nothing
            // for 30 minutes. Still counts towards the errors-in-a-row pause.
            [gRetried addObject:pk];
            TPNoteRequestError(@"error");
            [TPAuthorInfo log:@"  will retry once"];
            [gQueue addObject:pk];
            [gPending addObject:pk];
            TPFinish(token);
            return;
        }
    }

    NSDictionary *st = success ? TPStateValues(strings) : nil;
    if (st.count) {
        NSMutableArray *kv = [NSMutableArray array];
        for (NSString *k in [st.allKeys sortedArrayUsingSelector:@selector(compare:)]) [kv addObject:[NSString stringWithFormat:@"%@=%@", k, st[k]]];
        [TPAuthorInfo log:[@"  state: " stringByAppendingString:[kv componentsJoinedByString:@", "]]];
    }
    NSDictionary *info = success ? TPParseStrings(strings) : nil;
    if (info.count) {
        gEmptyStreak = 0;
        gErrorStreak = 0;
        gSuccessCount++;
        [[TPPrefs defaults] setInteger:variant forKey:kVariantKey];
        [TPAuthorInfo log:[NSString stringWithFormat:@"  -> %@ / %@ / %@", info[@"location"] ?: @"-", info[@"joined"] ?: @"-", info[@"number"] ?: @"-"]];
        TPStore(pk, info[@"location"], info[@"joined"], info[@"number"], [info[@"hidden"] boolValue], NO, info);
    } else {
        gEmptyStreak++;
        NSString *sample = [strings componentsJoinedByString:@" | "];
        if (sample.length > 600) sample = [sample substringToIndex:600];
        [TPAuthorInfo log:[@"  strings: " stringByAppendingString:sample]];
        TPStore(pk, nil, nil, nil, NO, !success, nil);
        if (!success) TPNoteRequestError(@"error");
        if (!success && !gSuccessCount && gEmptyStreak >= 6) {
            gParserGaveUp = YES;
            [gQueue removeAllObjects];
            [gPending removeAllObjects];
            [TPAuthorInfo log:@"no usable responses; stopped for this launch"];
        }
    }
    TPFinish(token);
}

+ (void)pump {
    if (!NSThread.isMainThread) { dispatch_async(dispatch_get_main_queue(), ^{ [self pump]; }); return; }
    if (gInFlight || !gQueue.count || ![self enabled]) return;
    if ([self pausedRemaining] > 0 || gParserGaveUp || !TPQuotaAllows()) {
        [gQueue removeAllObjects]; [gPending removeAllObjects];
        return;
    }
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    NSTimeInterval wait = MAX(kDelay - (now - gLastRequest), kLaunchDelay - (now - gLoadTime));
    if (wait > 0) {
        if (gPumpScheduled) return;
        gPumpScheduled = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((wait + 0.05) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            gPumpScheduled = NO;
            [self pump];
        });
        return;
    }

    id os = gObjectSet;
    if (!os && !gSyntheticFailed && gUserSession && gPandoService && ![[TPPrefs defaults] boolForKey:kSynthDisabled]) {
        if (gSyntheticSubtype < 0) gSyntheticSubtype = 0;
        if (!gSyntheticSet) gSyntheticSet = TPBuildObjectSet(gSyntheticSubtype);
        os = gSyntheticSet;
        if (!os) {
            gSyntheticFailed = YES;
            [self log:@"could not build objectSet"];
        }
    }
    if (!os) {
        static BOOL logged;
        if (!logged) { logged = YES; [self log:gUserSession ? @"waiting: no objectSet captured yet" : @"waiting: no objectSet, no user session"]; }
        BOOL gaveUp = (gSyntheticFailed && gSyntheticRetries >= 3) || [[TPPrefs defaults] boolForKey:kSynthDisabled];
        if (!gHintShown && gaveUp) {
            gHintShown = YES;
            TPShowSeedHint();
        }
        return; // noteObjectSet: pumps again
    }

    Class F = objc_getClass("BKSharedAsyncActionDataFetcher");
    SEL sel = NSSelectorFromString(@"fetchWithObjectSet:appID:params:timeoutOverride:successHandler:errorHandler:callbackQueue:");
    if (!F || ![F respondsToSelector:sel]) {
        static BOOL logged;
        if (!logged) { logged = YES; [self log:@"BKSharedAsyncActionDataFetcher not available"]; }
        gParserGaveUp = YES;
        return;
    }

    // On screen first, top to bottom (the order it's read in); then the nearest author just below
    // the screen (read ahead, so it is usually ready by the time it scrolls in). Authors already
    // shown from an expired entry come after all of those. Authors that scrolled away are dropped
    // without spending a request; they are queued again if they come back.
    NSString *pk = nil;
    CGFloat best = CGFLOAT_MAX, screenH = 0;
    for (NSString *q in [gQueue copy]) {
        CGFloat rank = TPNeedsFetch(q) ? TPPkRank(q, &screenH) : -1;
        if (rank < 0) { [gQueue removeObject:q]; [gPending removeObject:q]; continue; }
        if (TPIsStale(q)) rank += 1e6;
        if (rank < best) { best = rank; pk = q; }   // earlier wins ties: authors from untracked headers keep their order
    }
    if (!pk) return;
    // Reading ahead and refreshing an expired entry that's already shown aren't urgent: they wait
    // for the feed to stop and are paced like reading ahead.
    BOOL refresh = best >= 1e6;
    BOOL ahead = !refresh && screenH > 0 && best > screenH;
    BOOL notUrgent = refresh || ahead;
    if (notUrgent && now - gLastHeaderLayout < kStillFor) {
        // Only authors below the screen are waiting and the feed is moving: read ahead once it stops.
        if (!gPumpScheduled) {
            gPumpScheduled = YES;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kStillFor * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                gPumpScheduled = NO;
                [self pump];
            });
        }
        return;
    }
    if (notUrgent && now - gLastRequest < kDelayAhead) {
        // Reading ahead is not urgent: wait longer between those requests.
        if (!gPumpScheduled) {
            gPumpScheduled = YES;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((kDelayAhead - (now - gLastRequest) + 0.05) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                gPumpScheduled = NO;
                [self pump];
            });
        }
        return;
    }
    if (refresh) [self log:[@"refresh pk=" stringByAppendingString:pk]];
    else if (ahead) [self log:[NSString stringWithFormat:@"read ahead pk=%@ (%.0fpt below)", pk, best - screenH]];
    [gQueue removeObject:pk];
    [gPending removeObject:pk];

    gInFlight = YES;
    gInFlightPk = pk;
    gInFlightSynthetic = os != gObjectSet;
    if (gInFlightSynthetic) {
        [[TPPrefs defaults] setBool:YES forKey:kSynthPending];
        [[TPPrefs defaults] synchronize];
        [self log:[NSString stringWithFormat:@"trying built objectSet (subtype %ld)", (long)gSyntheticSubtype]];
    }
    gLastRequest = now;
    NSUInteger token = ++gToken;
    NSInteger variant = [[TPPrefs defaults] integerForKey:kVariantKey];
    gSessionCount++;
    TPQuotaCount();
    NSDictionary *params = TPParams(pk, variant);

    void (^ok)(void *, void *, void *) = ^(void *a, void *b, void *c) {
        NSString *shape = nil;
        NSArray *objs = TPCollectArgs(a, b, c, &shape);
        NSArray *strings = TPHarvestAll(objs);
        dispatch_async(dispatch_get_main_queue(), ^{ TPHandleResult(token, pk, variant, YES, strings, shape); });
    };
    void (^fail)(void *, void *, void *) = ^(void *a, void *b, void *c) {
        NSString *shape = nil;
        NSArray *objs = TPCollectArgs(a, b, c, &shape);
        NSArray *strings = TPHarvestAll(objs);
        dispatch_async(dispatch_get_main_queue(), ^{ TPHandleResult(token, pk, variant, NO, strings, shape); });
    };

    @try {
        gSelfCall = YES;
        ((void (*)(id, SEL, id, id, id, id, id, id, id))objc_msgSend)(F, sel, os, kAppID, params, nil, ok, fail, TPParseQueue());
        gSelfCall = NO;
    } @catch (NSException *e) {
        gSelfCall = NO;
        if (gInFlightSynthetic) { gInFlightSynthetic = NO; TPSynthTryEnded(); }
        [self log:[@"fetch threw: " stringByAppendingString:e.reason ?: @"?"]];
        gInFlight = NO; gInFlightPk = nil;
        gParserGaveUp = YES;
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kTimeout * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (token == gToken && gInFlight) {
            TPSyntheticTimedOut();
            [self log:[@"timeout pk=" stringByAppendingString:pk]];
            TPStore(pk, nil, nil, nil, NO, YES, nil);
            TPNoteRequestError(@"timeout");
            TPFinish(token);
        }
    });
}

#pragma mark - Swift String reading

// Reads a Swift `String?` stored inline in an object (two words). Handles small, native and
// bridged representations; anything else returns nil.
static NSString *TPSwiftString(const void *base) {
    uint64_t w0 = ((const uint64_t *)base)[0], w1 = ((const uint64_t *)base)[1];
    if (!w0 && !w1) return nil;
    uint8_t disc = (uint8_t)(w1 >> 56);
    if (disc & 0x20) {
        NSUInteger n = disc & 0x0F;
        if (!n || n > 15) return nil;
        char buf[16];
        memcpy(buf, &w0, 8);
        memcpy(buf + 8, &w1, 7);
        return [[NSString alloc] initWithBytes:buf length:n encoding:NSUTF8StringEncoding];
    }
    uintptr_t obj = (uintptr_t)(w1 & 0x0FFFFFFFFFFFFFFFULL);
    if (obj < 0x100000000ULL) return nil;
    if (disc & 0x40) { // bridged NSString
        id o = TPAsObject((void *)obj);
        return [o isKindOfClass:[NSString class]] ? [o copy] : nil;
    }
    if (disc & 0x10) return nil; // foreign non-bridged storage does not store UTF-8 at obj + 32
    uint64_t count = w0 & 0x0000FFFFFFFFFFFFULL;
    if (!count || count > 64) return nil;
    if (disc & 0x80) { // immortal / constant string storage
        Dl_info info;
        if (!dladdr((const void *)(obj + 32), &info) || !info.dli_fname) return nil;
    } else {
        if ((obj & 7) || malloc_size((void *)obj) < 32 + (size_t)count) return nil;
    }
    return [[NSString alloc] initWithBytes:(const void *)(obj + 32) length:(NSUInteger)count encoding:NSUTF8StringEncoding];
}

static BOOL TPIsDigits(NSString *s) {
    if (!s.length || s.length > 24) return NO;
    return [s rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet.invertedSet].location == NSNotFound;
}

// Swift ivars of struct/enum/optional type have no type encoding; their raw bits aren't an
// object. Read an ivar as an object only when it is one (see TPDownloader's ivarValue).
static id TPCheckedIvarAI(id obj, Ivar iv) {
    if (!obj || !iv) return nil;
    const char *enc = ivar_getTypeEncoding(iv);
    if (enc && enc[0] == '@') return object_getIvar(obj, iv);
    if (enc && enc[0]) return nil;
    ptrdiff_t off = ivar_getOffset(iv);
    if (off < 0 || (size_t)off + sizeof(void *) > class_getInstanceSize(object_getClass(obj))) return nil;
    void *p = *(void **)((uint8_t *)(__bridge void *)obj + off);
    return TPAsObject(p);
}

static id TPIvarObject(id obj, const char *name) {
    if (!obj) return nil;
    return TPCheckedIvarAI(obj, class_getInstanceVariable(object_getClass(obj), name));
}

static NSString *TPHeaderPk(UIView *contentView) {
    id pic = TPIvarObject(contentView, "profilePictureView");
    if (!pic) return nil;
    Ivar iv = class_getInstanceVariable(object_getClass(pic), "userPk");
    if (!iv) return nil;
    const char *enc = ivar_getTypeEncoding(iv);
    NSString *pk = nil;
    if (enc && enc[0] == '@') {
        id v = object_getIvar(pic, iv);
        pk = [v isKindOfClass:[NSString class]] ? v : nil;
    } else if (!enc || !enc[0]) {
        ptrdiff_t off = ivar_getOffset(iv);
        if (off >= 0 && (size_t)off + 16 <= class_getInstanceSize(object_getClass(pic)))
            pk = TPSwiftString((const char *)(__bridge void *)pic + off);
    }
    return TPIsDigits(pk) ? pk : nil;
}

#pragma mark - Badge

// The header's title is the author's handle. Some About-this-profile layouts have no Name row, so
// the handle seen here fills the gap (Location Stats needs it to open the profile).
static NSString *TPTitleText(UIView *v, int depth) {
    if (!v || depth > 4) return nil;
    if ([v isKindOfClass:[UILabel class]]) return ((UILabel *)v).attributedText.string ?: ((UILabel *)v).text;
    if ([v respondsToSelector:@selector(attributedText)]) {
        id t = [(id)v attributedText];
        if ([t isKindOfClass:[NSAttributedString class]]) return [t string];
    }
    for (UIView *s in v.subviews) { NSString *t = TPTitleText(s, depth + 1); if (t.length) return t; }
    return nil;
}

static void TPNoteHeaderName(NSString *pk, UIView *title) {
    if (!pk.length) return;
    // A handle doesn't change: read it once, unless a cached entry still needs it.
    NSString *u = gHeaderNames[pk];
    if (u && (!gCache[pk] || [gCache[pk][@"u"] length])) return;
    if (!u) {
        NSString *t = [TPTitleText(title, 0) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        // The title can carry a verified mark or other trailing text; keep the leading handle.
        NSRange r = [t ?: @"" rangeOfString:@"^[A-Za-z0-9._]{1,30}" options:NSRegularExpressionSearch];
        if (r.location == NSNotFound) return;
        u = [t substringWithRange:r];
        if (!gHeaderNames) gHeaderNames = [NSMutableDictionary dictionary];
        gHeaderNames[pk] = u;
    }
    NSDictionary *e = gCache[pk];
    if (e && ![e[@"u"] length]) {
        NSMutableDictionary *m = [e mutableCopy];
        m[@"u"] = u;
        gCache[pk] = m;
        TPSaveCacheSoon();
    }
}

static const void *kBadgeKey = &kBadgeKey;
static NSHashTable *gBadges;

// The order authors are read in, lowest first, or -1 when the author's header is elsewhere
// (scrolled away). On screen (with a small margin): its distance from the top of that margin, so
// the screen fills top to bottom. Within the next screen (read ahead): after everything on screen,
// nearest first. Not from a feed header we track: 0, don't second-guess it. screenHeight, when
// given, gets the span that counts as on screen.
static CGFloat TPPkRank(NSString *pk, CGFloat *screenHeight) {
    BOOL known = NO;
    CGFloat best = -1;
    for (TPAuthorBadgeLabel *b in gBadges.allObjects) {
        if (![b.pk isEqualToString:pk]) continue;
        known = YES;
        UIView *host = b.host;
        UIWindow *w = host.window;
        if (!w || host.hidden) continue;
        CGRect r = [host convertRect:host.bounds toView:w];
        CGFloat h = w.bounds.size.height;
        CGFloat span = h + 240;   // the screen plus 120pt above and below
        if (screenHeight) *screenHeight = span;
        CGFloat rank = -1;
        if (CGRectIntersectsRect(CGRectInset(w.bounds, 0, -120), r)) rank = MAX(0, CGRectGetMinY(r) + 120);
        else {
            CGFloat below = CGRectGetMinY(r) - h;
            if (below > 0 && below <= h) rank = span + below;
        }
        if (rank >= 0 && (best < 0 || rank < best)) best = rank;
    }
    return known ? best : 0;
}

// Headers that scrolled in while the queue was full were dropped; once it drains, pick up
// whatever is still on screen without info.
static void TPRequeueVisible(void) {
    for (TPAuthorBadgeLabel *b in gBadges.allObjects) {
        UIView *host = b.host;
        if (b.pk.length && host.window && TPNeedsFetch(b.pk)) [TPAuthorInfo requestPk:b.pk];
    }
}

// Authors on screen now and what the cache holds for each: why one shows nothing.
static void TPAppendOnScreen(NSMutableString *s) {
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    NSMutableSet *seen = [NSMutableSet set];
    for (TPAuthorBadgeLabel *b in gBadges.allObjects) {
        if (!b.pk.length || !b.host.window || [seen containsObject:b.pk]) continue;
        [seen addObject:b.pk];
        NSDictionary *e = gCache[b.pk];
        NSString *who = [e[@"u"] length] ? e[@"u"] : (gHeaderNames[b.pk] ?: b.pk);
        NSString *state = !e ? @"not cached"
            : [NSString stringWithFormat:@"%@ / %@ / %@, %@ %.0fh%@", e[@"location"] ?: @"-", e[@"joined"] ?: @"-", e[@"number"] ?: @"-",
               [e[@"x"] doubleValue] > now ? @"valid" : @"expired", fabs([e[@"x"] doubleValue] - now) / 3600,
               !TPEntryFailed(e) ? @"" : e[@"empty"] ? [NSString stringWithFormat:@" (empty x%@)", e[@"empty"]] : @" (failed)"];
        [s appendFormat:@"on screen: %@ (%@) %@%@%@\n", who, b.pk, state,
            [gPending containsObject:b.pk] ? @" queued" : @"", [b.pk isEqualToString:gInFlightPk] ? @" reading" : @""];
    }
}

// "台灣" / "Australia" / "澳大利亞" -> 🇹🇼 / 🇦🇺. Names come from Threads in the app's language, so
// they are matched against several locales' country names plus a few known spellings.
static NSString *TPCountryCode(NSString *name) {
    static NSDictionary<NSString *, NSString *> *map, *folded;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableDictionary *m = [NSMutableDictionary dictionary];
        // Threads writes the country in its own display language, which can be any of these (and
        // isn't always the device's region), so names in all of them are matched.
        NSMutableArray *locales = [@[@"zh_TW", @"zh_HK", @"zh_MO", @"zh_Hant", @"zh_Hans_CN", @"zh_Hans_SG", @"en_US", @"en_GB",
                                     @"ja_JP", @"ko_KR", @"vi_VN", @"th_TH", @"id_ID", @"ms_MY", @"fil_PH", @"es_ES", @"es_MX",
                                     @"pt_BR", @"pt_PT", @"fr_FR", @"de_DE", @"it_IT", @"nl_NL", @"ru_RU", @"uk_UA", @"pl_PL",
                                     @"tr_TR", @"ar", @"hi_IN", NSLocale.currentLocale.localeIdentifier] mutableCopy];
        [locales addObjectsFromArray:NSLocale.preferredLanguages];
        for (NSString *lid in locales) {
            NSLocale *loc = [NSLocale localeWithLocaleIdentifier:lid];
            for (NSString *cc in NSLocale.ISOCountryCodes) {
                NSString *n = [loc localizedStringForCountryCode:cc];
                if (n.length && !m[n]) m[n] = cc;
            }
        }
        // iOS names a few regions its own way ("China mainland" / 中国大陆 for CN), while Threads uses
        // the plain name, so the plain names are added here.
        NSDictionary *extra = @{ @"澳大利亞": @"AU", @"澳大利亚": @"AU", @"台灣": @"TW", @"臺灣": @"TW", @"台湾": @"TW",
                                 @"南韓": @"KR", @"韓國": @"KR", @"北韓": @"KP", @"中國": @"CN", @"中國大陸": @"CN",
                                 @"香港": @"HK", @"澳門": @"MO", @"紐西蘭": @"NZ", @"新西蘭": @"NZ", @"英國": @"GB",
                                 @"美國": @"US", @"阿拉伯聯合大公國": @"AE", @"Taiwan": @"TW", @"South Korea": @"KR",
                                 @"United States": @"US", @"United Kingdom": @"GB", @"Hong Kong": @"HK", @"Macau": @"MO",
                                 @"澳洲": @"AU", @"中国大陆": @"CN", @"Mainland China": @"CN", @"China mainland": @"CN",
                                 @"捷克共和國": @"CZ", @"捷克共和国": @"CZ", @"Czech Republic": @"CZ", @"Czechia": @"CZ",
                                 @"チェコ共和国": @"CZ", @"체코 공화국": @"CZ", @"Cộng hòa Séc": @"CZ", @"Séc": @"CZ",
                                 @"Úc": @"AU", @"Trung Quốc": @"CN", @"Trung Quốc Đại Lục": @"CN", @"Đài Loan": @"TW",
                                 @"中国": @"CN", @"China": @"CN", @"중국": @"CN", @"Chine": @"CN",
                                 @"Türkiye": @"TR", @"Turkey": @"TR", @"Vietnam": @"VN", @"Viet Nam": @"VN", @"Việt Nam": @"VN",
                                 // Vietnamese writes Switzerland with either ending, and the tone mark on either vowel.
                                 @"Thụy Sĩ": @"CH", @"Thụy Sỹ": @"CH", @"Thuỵ Sĩ": @"CH", @"Thuỵ Sỹ": @"CH" };
        [m addEntriesFromDictionary:extra];
        // Spellings Threads uses that iOS's own country names don't cover (ISO-style English names,
        // Japanese and Korean official forms and so on), cross-checked with lee-su-threads' list.
        NSDictionary *alt = @{ @"阿联酋": @"AE",
                                 @"antigua and barbuda": @"AG",
                                 @"安吉拉": @"AI",
                                 @"남극": @"AQ",
                                 @"アメリカ領サモア": @"AS",
                                 @"아메리칸사모아": @"AS",
                                 @"奥兰": @"AX",
                                 @"奧蘭": @"AX",
                                 @"bosnia and herzegovina": @"BA",
                                 @"波赫": @"BA",
                                 @"波黑": @"BA",
                                 @"saint barthélemy": @"BL",
                                 @"brunei darussalam": @"BN",
                                 @"ブルネイ・ダルサラーム": @"BN",
                                 @"bolivia, plurinational state of": @"BO",
                                 @"ボリビア多民族国": @"BO",
                                 @"bonaire, sint eustatius and saba": @"BQ",
                                 @"ボネール、シント・ユースタティウスおよびサバ": @"BQ",
                                 @"荷兰加勒比区": @"BQ",
                                 @"보네르섬": @"BQ",
                                 @"布韋島": @"BV",
                                 @"ココス（キーリング）諸島": @"CC",
                                 @"科科斯（基林）群島": @"CC",
                                 @"congo, democratic republic of the": @"CD",
                                 @"コンゴ民主共和国": @"CD",
                                 @"刚果民主共和国": @"CD",
                                 @"剛果民主共和國": @"CD",
                                 @"콩고 민주 공화국": @"CD",
                                 @"中非": @"CF",
                                 @"중앙아프리카 공화국": @"CF",
                                 @"congo": @"CG",
                                 @"コンゴ共和国": @"CG",
                                 @"刚果共和国": @"CG",
                                 @"剛果共和國": @"CG",
                                 @"콩고 공화국": @"CG",
                                 @"côte d'ivoire": @"CI",
                                 @"中華人民共和国": @"CN",
                                 @"cabo verde": @"CV",
                                 @"古拉索": @"CW",
                                 @"도미니카 연방": @"DM",
                                 @"多明尼加": @"DO",
                                 @"多米尼加": @"DO",
                                 @"에리트레아": @"ER",
                                 @"falkland islands (malvinas)": @"FK",
                                 @"フォークランド（マルビナス）諸島": @"FK",
                                 @"micronesia, federated states of": @"FM",
                                 @"密克罗尼西亚联邦": @"FM",
                                 @"密克羅尼西亞聯邦": @"FM",
                                 @"미크로네시아 연방": @"FM",
                                 @"united kingdom of great britain and northern ireland": @"GB",
                                 @"フランス領ギアナ": @"GF",
                                 @"根西": @"GG",
                                 @"건지섬": @"GG",
                                 @"south georgia and the south sandwich islands": @"GS",
                                 @"南喬治亞和南桑威奇群島": @"GS",
                                 @"hong kong": @"HK",
                                 @"hongkong": @"HK",
                                 @"홍콩": @"HK",
                                 @"heard island and mcdonald islands": @"HM",
                                 @"ハード島とマクドナルド諸島": @"HM",
                                 @"赫德及麥當勞群島": @"HM",
                                 @"イギリス領インド洋地域": @"IO",
                                 @"iran, islamic republic of": @"IR",
                                 @"イラン・イスラム共和国": @"IR",
                                 @"泽西": @"JE",
                                 @"澤西": @"JE",
                                 @"저지섬": @"JE",
                                 @"saint kitts and nevis": @"KN",
                                 @"セントクリストファー・ネイビス": @"KN",
                                 @"korea, democratic people's republic of": @"KP",
                                 @"朝鮮民主主義人民共和国": @"KP",
                                 @"조선민주주의인민공화국": @"KP",
                                 @"korea, republic of": @"KR",
                                 @"大韓民国": @"KR",
                                 @"lao people's democratic republic": @"LA",
                                 @"ラオス人民民主共和国": @"LA",
                                 @"saint lucia": @"LC",
                                 @"moldova, republic of": @"MD",
                                 @"モルドバ共和国": @"MD",
                                 @"saint martin (french part)": @"MF",
                                 @"サン・マルタン（フランス領）": @"MF",
                                 @"myanmar": @"MM",
                                 @"ミャンマー": @"MM",
                                 @"蒙古国": @"MN",
                                 @"蒙古國": @"MN",
                                 @"macao": @"MO",
                                 @"マカオ": @"MO",
                                 @"澳门": @"MO",
                                 @"마카오": @"MO",
                                 @"북마리아나 제도": @"MP",
                                 @"몬트세랫": @"MS",
                                 @"누벨칼레도니": @"NC",
                                 @"紐埃": @"NU",
                                 @"フランス領ポリネシア": @"PF",
                                 @"saint pierre and miquelon": @"PM",
                                 @"圣皮埃尔和密克隆": @"PM",
                                 @"pitcairn": @"PN",
                                 @"ピトケアン": @"PN",
                                 @"palestine, state of": @"PS",
                                 @"パレスチナ": @"PS",
                                 @"巴勒斯坦": @"PS",
                                 @"팔레스타인": @"PS",
                                 @"russian federation": @"RU",
                                 @"ロシア連邦": @"RU",
                                 @"saint helena, ascension and tristan da cunha": @"SH",
                                 @"セントヘレナ・アセンションおよびトリスタンダクーニャ": @"SH",
                                 @"圣赫勒拿、阿森松和特里斯坦-达库尼亚": @"SH",
                                 @"聖赫勒拿、亞森欣和崔斯坦達庫尼亞": @"SH",
                                 @"svalbard and jan mayen": @"SJ",
                                 @"スヴァールバル諸島およびヤンマイエン島": @"SJ",
                                 @"斯瓦爾巴和揚馬延": @"SJ",
                                 @"스발바르 얀마옌": @"SJ",
                                 @"sao tome and principe": @"ST",
                                 @"sint maarten (dutch part)": @"SX",
                                 @"シント・マールテン（オランダ領）": @"SX",
                                 @"syrian arab republic": @"SY",
                                 @"シリア・アラブ共和国": @"SY",
                                 @"turks and caicos islands": @"TC",
                                 @"特克斯與凱科斯群島": @"TC",
                                 @"フランス領南方・南極地域": @"TF",
                                 @"法属南部和南极领地": @"TF",
                                 @"法屬南部和南極領地": @"TF",
                                 @"프랑스령 남방 및 남극 지역": @"TF",
                                 @"托克勞": @"TK",
                                 @"trinidad and tobago": @"TT",
                                 @"台湾地区": @"TW",
                                 @"tanzania, united republic of": @"TZ",
                                 @"united states minor outlying islands": @"UM",
                                 @"미국령 군소 제도": @"UM",
                                 @"米国": @"US",
                                 @"holy see": @"VA",
                                 @"saint vincent and the grenadines": @"VC",
                                 @"セントビンセント・グレナディーン": @"VC",
                                 @"세인트빈센트 그레나딘": @"VC",
                                 @"venezuela, bolivarian republic of": @"VE",
                                 @"ベネズエラ・ボリバル共和国": @"VE",
                                 @"virgin islands (british)": @"VG",
                                 @"イギリス領ヴァージン諸島": @"VG",
                                 @"virgin islands (u.s.)": @"VI",
                                 @"アメリカ領ヴァージン諸島": @"VI",
                                 @"viet nam": @"VN",
                                 @"wallis and futuna": @"WF",
                                 @"瓦利斯和富圖那": @"WF",
                                 @"왈리스 푸투나": @"WF",
                                 @"남아프리카 공화국": @"ZA"
 };
        [m addEntriesFromDictionary:alt];
        // Keys are matched without regard to case, in composed Unicode form (Threads may send
        // accented letters as a base letter plus a combining mark).
        NSMutableDictionary *lower = [NSMutableDictionary dictionaryWithCapacity:m.count];
        NSMutableDictionary *plain = [NSMutableDictionary dictionaryWithCapacity:m.count];
        [m enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSString *v, BOOL *stop) {
            NSString *n = k.precomposedStringWithCanonicalMapping.lowercaseString;
            if (!lower[n]) lower[n] = v;
            NSString *f = [n stringByFoldingWithOptions:NSDiacriticInsensitiveSearch locale:nil];
            if (!plain[f]) plain[f] = v;
        }];
        map = lower;
        folded = plain;
    });
    NSString *key = [name stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].precomposedStringWithCanonicalMapping.lowercaseString;
    NSString *cc = map[key];
    // Last resort: the same letters without accents ("Thụy Sĩ" written with other marks).
    if (!cc) cc = folded[[key stringByFoldingWithOptions:NSDiacriticInsensitiveSearch locale:nil]];
    if (!cc) {
        for (NSString *suffix in @[@"特別行政區", @"特别行政区", @"sar china", @"s.a.r."]) {
            NSRange r = [key rangeOfString:suffix];
            if (r.location != NSNotFound) { cc = map[[[key stringByReplacingCharactersInRange:r withString:@""] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]]; if (cc) break; }
        }
    }
    if (!cc) {
        // "Name (Other Name)"
        NSRange paren = [key rangeOfString:@" ("];
        if (paren.location != NSNotFound) cc = map[[key substringToIndex:paren.location]];
    }
    return cc.length == 2 ? cc.uppercaseString : nil;
}

static NSString *TPFlagForCountry(NSString *name) {
    NSString *cc = TPCountryCode(name);
    if (!cc) return nil;
    NSMutableString *flag = [NSMutableString string];
    for (NSUInteger i = 0; i < 2; i++) {
        unichar c = [cc characterAtIndex:i];
        if (c < 'A' || c > 'Z') return nil;
        uint32_t scalar = 0x1F1E6 + (c - 'A');
        uint32_t le = NSSwapHostIntToLittle(scalar);
        [flag appendString:[[NSString alloc] initWithBytes:&le length:4 encoding:NSUTF32LittleEndianStringEncoding]];
    }
    return flag;
}

// The appearance the header being laid out is shown in (Threads' own light / dark setting can differ
// from the system's). Badge colors are resolved and images drawn in it. Main thread only.
static UITraitCollection *gBadgeTraits;
static UITraitCollection *TPBadgeTraits(void) { return gBadgeTraits ?: UIScreen.mainScreen.traitCollection; }

// Images drawn for the badge, kept: every new header in the feed would otherwise draw them again.
static NSCache *TPBadgeImageCache(void) {
    static NSCache *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSCache new]; cache.countLimit = 64; });
    return cache;
}
static UIImage *TPCachedImage(NSString *key, CGSize size, void (^draw)(void)) {
    UIImage *img = [TPBadgeImageCache() objectForKey:key];
    if (img) return img;
    img = [[[UIGraphicsImageRenderer alloc] initWithSize:size] imageWithActions:^(UIGraphicsImageRendererContext *c) {
        // Drawn in the same appearance the key was made from.
        if (draw) [TPBadgeTraits() performAsCurrentTraitCollection:draw];
    }];
    [TPBadgeImageCache() setObject:img forKey:key];
    return img;
}
static NSString *TPColorKey(UIColor *c) {
    CGFloat r = 0, g = 0, b = 0, a = 0;
    [[c resolvedColorWithTraitCollection:TPBadgeTraits()] getRed:&r green:&g blue:&b alpha:&a];
    return [NSString stringWithFormat:@"%.3f,%.3f,%.3f,%.3f", r, g, b, a];
}

static NSAttributedString *TPSpacer(CGFloat w) {
    NSTextAttachment *a = [NSTextAttachment new];
    // One clear pixel, stretched to the width by the attachment's bounds.
    a.image = TPCachedImage(@"spacer", CGSizeMake(1, 1), nil);
    a.bounds = CGRectMake(0, 0, w, 1);
    return [NSAttributedString attributedStringWithAttachment:a];
}

// The badge's line height, from the font size rather than the font's own line box: a font picked
// in Font (many Chinese fonts declare a much taller line than the system font) would otherwise
// make the capsule taller than the name beside it. The same as the system font's at 12 pt.
static CGFloat TPBadgeLineHeight(UIFont *font) { return ceil(font.pointSize * 1.2); }

// How far to raise the text so its capitals sit in the middle of that line as the system font's
// do. 0 for the system font itself, so nothing moves unless another font is in use.
static CGFloat TPBadgeBaselineShift(UIFont *font) {
    CGFloat L = TPBadgeLineHeight(font);
    CTFontRef sys = CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, font.pointSize, NULL);   // not swapped by Font
    if (!sys) return 0;
    CGFloat want = L / 2 - CTFontGetDescent(sys) - CTFontGetCapHeight(sys) / 2;
    CFRelease(sys);
    CGFloat have = L / 2 + font.descender - font.capHeight / 2;   // descender is negative
    return round((want - have) * 2) / 2;
}

// Set by the layout before building the text: the info sits on the name's line (after the time)
// rather than on a line of its own, so without the outline it starts with a "·".
static BOOL gBadgeInline;

static NSAttributedString *TPBadgeText(NSDictionary *info, UIFont *font, UIColor *color, int level, CGFloat *prefixWidth);
static BOOL gBadgeMeasuring;   // building the sample below: no offset of its own yet

// How far to raise the text inside the outline so it sits exactly in the middle, measured rather
// than worked out from the font's numbers (which iOS's own font doesn't follow precisely and other
// fonts may declare wrongly). A sample built by the same code as the real badge (same spacers,
// dividers and flag) is drawn offscreen in a label of the badge's height, and the rows it actually
// covers are compared with the outline's centre. Once per font, size and shape of the text.
static CGFloat TPBadgeInkOffset(UIFont *font) {
    static NSMutableDictionary<NSString *, NSNumber *> *cache;
    if (!cache) cache = [NSMutableDictionary dictionary];
    // The sample's shape depends only on the font and which parts are shown: look it up before building it.
    NSString *key = [NSString stringWithFormat:@"%@|%.2f|%d%d%d", font.fontName, font.pointSize,
                     [TPPrefs boolForKey:TPKeyAuthorLocation], [TPPrefs boolForKey:TPKeyAuthorJoined], [TPPrefs boolForKey:TPKeyAuthorJoinNumber]];
    NSNumber *hit = cache[key];
    if (hit) return hit.doubleValue;
    gBadgeMeasuring = YES;
    NSAttributedString *sample = TPBadgeText(@{ @"location": @"日本", @"joined": @"2024年1月", @"number": @"#1,234" },
                                             font, UIColor.blackColor, 0, NULL);
    gBadgeMeasuring = NO;
    if (!sample.length) return 0;
    CGFloat L = TPBadgeLineHeight(font), h = L + 6, scale = UIScreen.mainScreen.scale ?: 3;
    CGFloat w = ceil([sample boundingRectWithSize:CGSizeMake(CGFLOAT_MAX, 40) options:0 context:nil].size.width) + 4;
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, w, h)];
    l.attributedText = sample;
    size_t W = (size_t)ceil(w * scale), H = (size_t)ceil(h * scale);
    CGContextRef ctx = CGBitmapContextCreate(NULL, W, H, 8, W, NULL, (CGBitmapInfo)kCGImageAlphaOnly);
    CGFloat offset = 0;
    if (ctx) {
        CGContextTranslateCTM(ctx, 0, H);
        CGContextScaleCTM(ctx, scale, -scale);
        UIGraphicsPushContext(ctx);
        [l.layer renderInContext:ctx];
        UIGraphicsPopContext();
        const uint8_t *px = CGBitmapContextGetData(ctx);
        long top = -1, bottom = -1;
        for (size_t y = 0; px && y < H; y++)
            for (size_t x = 0; x < W; x++)
                if (px[y * W + x] > 60) { if (top < 0) top = (long)y; bottom = (long)y; break; }
        if (top >= 0) offset = ((top + bottom + 1) / 2.0 / scale) - h / 2;   // > 0: drawn low, so raise
        CGContextRelease(ctx);
        offset = round(offset * scale) / scale;
    }
    cache[key] = @(offset);
    TPLogWrite(@"author", [NSString stringWithFormat:@"badge ink %@ %.1fpt: offset %.2f", font.fontName, font.pointSize, offset]);
    return offset;
}

// Style: [NEW]  ( 🇹🇼 台灣 | 2023年7月 | #5,012,861 )  — one outlined capsule with hairline dividers.
// level 0 full, 1 drops the country name (when there's a flag) and the join number, 2 keeps only the flag.
// *prefixWidth receives the width of the NEW tag part, so the outline can start after it.
static NSAttributedString *TPBadgeText(NSDictionary *info, UIFont *font, UIColor *color, int level, CGFloat *prefixWidth) {
    BOOL outline = [TPPrefs boolForKey:TPKeyAuthorOutline];
    BOOL showLoc = [TPPrefs boolForKey:TPKeyAuthorLocation];
    BOOL showJoin = [TPPrefs boolForKey:TPKeyAuthorJoined] && level < 2;
    BOOL showNew = [TPPrefs boolForKey:TPKeyAuthorNewBadge];
    BOOL showNumber = [TPPrefs boolForKey:TPKeyAuthorJoinNumber] && level == 0;
    NSString *loc = info[@"location"], *joined = info[@"joined"], *number = info[@"number"];
    BOOL hidden = [info[@"hidden"] boolValue];
    NSDictionary *attrs = @{ NSFontAttributeName: font, NSForegroundColorAttributeName: color };
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:font.pointSize - 1 weight:UIImageSymbolWeightMedium];

    NSMutableAttributedString *prefix = [NSMutableAttributedString new];
    void (^pill)(NSString *, UIColor *, UIColor *) = ^(NSString *label, UIColor *fill, UIColor *ink) {
        UIFont *bold = [UIFont systemFontOfSize:font.pointSize - 1 weight:UIFontWeightBold];
        CGSize ts = [label sizeWithAttributes:@{ NSFontAttributeName: bold }];
        CGSize ps = CGSizeMake(ceil(ts.width) + 10, TPBadgeLineHeight(font) + 2);
        NSString *key = [NSString stringWithFormat:@"pill|%@|%@|%@|%@", label, TPColorKey(fill), TPColorKey(ink), NSStringFromCGSize(ps)];
        UIImage *img = TPCachedImage(key, ps, ^{
            [fill setFill];
            [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, ps.width, ps.height) cornerRadius:ps.height / 2] fill];
            [label drawAtPoint:CGPointMake((ps.width - ts.width) / 2, (ps.height - ts.height) / 2)
                withAttributes:@{ NSFontAttributeName: bold, NSForegroundColorAttributeName: ink }];
        });
        NSTextAttachment *a = [NSTextAttachment new];
        a.image = img;
        a.bounds = CGRectMake(0, (font.capHeight - ps.height) / 2, ps.width, ps.height);
        if (prefix.length) [prefix appendAttributedString:TPSpacer(4)];
        [prefix appendAttributedString:[NSAttributedString attributedStringWithAttachment:a]];
    };
    if (showNew && [TPAuthorInfo isNewAccount:joined]) pill(TPL(@"NEW"), [TPUI accent], UIColor.whiteColor);
    if ([TPPrefs boolForKey:TPKeyAuthorDefaultName] && [TPAuthorInfo isDefaultUsername:info[@"u"]]) {
        // Rendered into an image, so resolve the dynamic colours for the current appearance now.
        UITraitCollection *tc = TPBadgeTraits();
        pill(TPL(@"Default Name"), [UIColor.tertiarySystemFillColor resolvedColorWithTraitCollection:tc],
             [UIColor.secondaryLabelColor resolvedColorWithTraitCollection:tc]);
    }

    NSMutableArray<NSAttributedString *> *items = [NSMutableArray array];
    if (showLoc && (loc.length || hidden)) {
        NSMutableAttributedString *it = [NSMutableAttributedString new];
        // A hidden location gets the colour globe emoji, like the flags (and the Location Stats page).
        NSString *flag = loc.length ? TPFlagForCountry(loc) : @"🌐";
        if (flag) {
            [it appendAttributedString:[[NSAttributedString alloc] initWithString:flag attributes:attrs]];
        } else {
            UIImage *img = [[UIImage systemImageNamed:@"mappin" withConfiguration:cfg]
                            imageWithTintColor:color renderingMode:UIImageRenderingModeAlwaysOriginal];
            if (img) {
                NSTextAttachment *a = [NSTextAttachment new];
                a.image = img;
                a.bounds = CGRectMake(0, (font.capHeight - img.size.height) / 2, img.size.width, img.size.height);
                [it appendAttributedString:[NSAttributedString attributedStringWithAttachment:a]];
            }
        }
        // Without a flag the name is the only way to tell the country, so it stays even when compact.
        NSString *name = loc.length ? loc : TPL(@"Not shared");
        if (level == 0 || !flag) {
            [it appendAttributedString:TPSpacer(4)];
            [it appendAttributedString:[[NSAttributedString alloc] initWithString:name attributes:attrs]];
        }
        [items addObject:it];
    }
    if (showJoin && joined.length) {
        [items addObject:[[NSAttributedString alloc] initWithString:joined attributes:attrs]];
        if (showNumber && number.length) [items addObject:[[NSAttributedString alloc] initWithString:number attributes:attrs]];
    }

    NSMutableAttributedString *s = [prefix mutableCopy];
    CGFloat pw = 0;
    if (items.count) {
        if (prefix.length) {
            [s appendAttributedString:TPSpacer(5)];
            pw = ceil([s boundingRectWithSize:CGSizeMake(CGFLOAT_MAX, 40) options:0 context:nil].size.width);
        }
        if (outline) [s appendAttributedString:TPSpacer(7)];   // inside the capsule
        CGFloat lh = ceil(font.capHeight) + 2;
        UIColor *lineColor = [color colorWithAlphaComponent:0.45];
        UIImage *line = TPCachedImage([NSString stringWithFormat:@"line|%@|%.1f", TPColorKey(lineColor), lh], CGSizeMake(1, lh), ^{
            [lineColor setFill];
            UIRectFill(CGRectMake(0, 0, 1, lh));
        });
        for (NSUInteger i = 0; i < items.count; i++) {
            if (i) {
                [s appendAttributedString:TPSpacer(6)];
                NSTextAttachment *d = [NSTextAttachment new];
                d.image = line;
                d.bounds = CGRectMake(0, -1, 0.5, line.size.height);
                [s appendAttributedString:[NSAttributedString attributedStringWithAttachment:d]];
                [s appendAttributedString:TPSpacer(6)];
            }
            [s appendAttributedString:items[i]];
        }
        if (outline) [s appendAttributedString:TPSpacer(7)];
    }
    // No outline: plain text like Threads' own, set apart from the time by a "·".
    if (!outline && gBadgeInline && s.length) {
        NSMutableAttributedString *dot = [[NSMutableAttributedString alloc] initWithString:@"·" attributes:attrs];
        [dot appendAttributedString:TPSpacer(5)];
        [s insertAttributedString:dot atIndex:0];
    }
    if (prefixWidth) *prefixWidth = items.count ? pw : -1;
    // The flag emoji's font has a taller line than the 12 pt text, which pushed the baseline down
    // inside the capsule. Pin the line to the text font so the label centres it evenly.
    NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new];
    ps.minimumLineHeight = ps.maximumLineHeight = TPBadgeLineHeight(font);
    ps.lineBreakMode = NSLineBreakByClipping;
    [s addAttribute:NSParagraphStyleAttributeName value:ps range:NSMakeRange(0, s.length)];
    // Spacers and dividers are attachments with no font of their own, which iOS lays out in
    // Helvetica, moving the whole line. Give every run the badge's font.
    [s addAttribute:NSFontAttributeName value:font range:NSMakeRange(0, s.length)];
    CGFloat shift = TPBadgeBaselineShift(font);
    if (shift != 0) [s addAttribute:NSBaselineOffsetAttributeName value:@(shift) range:NSMakeRange(0, s.length)];
    if (outline && items.count && !gBadgeMeasuring) {   // only the part inside the outline, not the NEW tag before it
        // Measured with the shift above already applied, so it adds to it rather than replacing it.
        CGFloat inner = TPBadgeInkOffset(font);
        NSUInteger from = MIN(prefix.length, s.length);
        [s addAttribute:NSBaselineOffsetAttributeName value:@(shift + inner) range:NSMakeRange(from, s.length - from)];
    }
    return s;
}

// Asked for every row the feed measures and every header cell laid out, so it's worked out once
// and again only when a setting changes, not read from the settings and the font each time.
+ (CGFloat)extraHeaderHeight {
    static CGFloat cached = -1;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void (^reset)(NSNotification *) = ^(NSNotification *n) { cached = -1; };
        [NSNotificationCenter.defaultCenter addObserverForName:TPPrefsDidChangeNotification object:nil queue:nil usingBlock:reset];
        [NSNotificationCenter.defaultCenter addObserverForName:NSUserDefaultsDidChangeNotification object:nil queue:nil usingBlock:reset];
    });
    if (cached < 0)
        cached = [TPPrefs boolForKey:TPKeyAuthorOwnLine] ? [self shareLineHeight] : 0;
    return cached;
}

+ (CGFloat)shareLineHeight {
    return [self enabled] ? TPBadgeLineHeight([UIFont systemFontOfSize:12]) + 12 : 0;
}

+ (BOOL)hasBadgeForPk:(NSString *)pk {
    NSDictionary *info = [self enabled] ? [self infoForPk:pk] : nil;
    return info && TPBadgeText(info, [UIFont systemFontOfSize:12 weight:UIFontWeightRegular], UIColor.secondaryLabelColor, 0, NULL).length > 0;
}

static NSString *TPUsernameOf(id user) {
    if (!user || ![user respondsToSelector:@selector(username)]) return nil;
    id u = nil;
    @try { u = [user valueForKey:@"username"]; } @catch (__unused id e) {}
    return [u isKindOfClass:[NSString class]] && [u length] ? u : nil;
}

static NSString *TPShortcodeFromMediaPK(NSString *pk) {
    if (!pk.length) return nil;
    pk = [[pk componentsSeparatedByString:@"_"] firstObject];
    unsigned long long n = strtoull(pk.UTF8String, NULL, 10);
    if (!n) return nil;
    static const char *alpha = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    NSMutableString *s = [NSMutableString string];
    while (n) { [s insertString:[NSString stringWithFormat:@"%c", alpha[n % 64]] atIndex:0]; n /= 64; }
    return s;
}

// "123_456" (media_author) and "123" are the same post: only the first part is kept.
static NSString *TPBareMediaId(NSString *s) {
    NSString *pk = [s componentsSeparatedByString:@"_"].firstObject;
    return pk.length >= 10 && TPIsDigits(pk) ? pk : nil;
}

static NSString *TPMediaIdOf(id media) {
    for (NSString *k in @[@"pk", @"id", @"mediaID"]) {
        if (![media respondsToSelector:NSSelectorFromString(k)]) continue;
        id v = nil;
        @try { v = [media valueForKey:k]; } @catch (__unused id e) {}
        if ([v isKindOfClass:[NSString class]] && [v length]) return v;
    }
    return nil;
}

// A media id kept as a Swift string in an ivar.
static NSString *TPMediaIdIvar(id obj, const char *name) {
    Ivar iv = class_getInstanceVariable(object_getClass(obj), name);
    if (!iv) return nil;
    const char *at = (const char *)(__bridge void *)obj + ivar_getOffset(iv);
    if (((const uint64_t *)at)[1] >> 63 && !(((const uint64_t *)at)[1] >> 61 & 1)) return nil;   // a constant in the app's code, never an id
    return TPBareMediaId(TPSwiftString(at));
}

+ (NSDictionary<NSString *, NSString *> *)postIdsOfThreadPage:(UIViewController *)page {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    out[@"mediaId"] = TPMediaIdIvar(page, "mediaId");
    out[@"displayMediaId"] = TPMediaIdIvar(page, "displayMediaId");
    // "Billboard" is Threads' name for the large post a page is about.
    out[@"billboard"] = TPMediaIdIvar(TPIvarObject(page, "$__lazy_storage_$_focusedCellManager"), "billboardMediaId");
    return out;
}

+ (NSString *)mediaIdOfListObject:(id)object {
    return TPBareMediaId(TPMediaIdOf(TPIvarObject(object, "media")));
}

+ (BOOL)post:(NSDictionary *)post isOneOf:(NSArray<NSString *> *)mediaIds {
    NSString *pk = TPBareMediaId(post[@"mediaId"]), *code = post[@"code"];
    for (NSString *m in mediaIds) {
        if (pk ? [pk isEqualToString:m] : [code isEqualToString:TPShortcodeFromMediaPK(m)]) return YES;
    }
    return NO;
}

// Author and post of a feed post header, from its model (the title is drawn text, not readable):
// author from the profile picture's user or the header's user fragment, post from its media.
+ (NSDictionary *)postInfoInHeader:(UIView *)contentView {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    id pic = TPIvarObject(contentView, "profilePictureView");
    id image = TPIvarObject(pic, "image");
    NSString *author = TPUsernameOf(TPIvarObject(image, "_profileImageModel_user"));
    if (author) out[@"via"] = @"picture";
    id vm = TPIvarObject(contentView, "viewModel");
    if (!author) { author = TPUsernameOf(TPIvarObject(vm, "userFragment")); if (author) out[@"via"] = @"user"; }
    if (!author) {
        UIView *title = TPIvarObject(contentView, "titleLabel");
        id tv = TPIvarObject(title, "textView");
        id styled = [tv respondsToSelector:@selector(styledString)] ? [tv valueForKey:@"styledString"] : nil;
        NSAttributedString *as = [styled respondsToSelector:@selector(attributedString)] ? [styled valueForKey:@"attributedString"] : nil;
        NSString *t = [as isKindOfClass:[NSAttributedString class]] ? as.string : TPTitleText(title, 0);
        NSRange r = [t ?: @"" rangeOfString:@"^[A-Za-z0-9._]{1,30}" options:NSRegularExpressionSearch];
        if (r.location != NSNotFound) { author = [t substringWithRange:r]; out[@"via"] = @"title"; }
    }
    if (!author) {
        NSString *pk = TPHeaderPk(contentView);
        author = pk ? (gCache[pk][@"u"] ?: gHeaderNames[pk]) : nil;
        if (author) out[@"via"] = @"cache";
    }
    if (author.length) out[@"author"] = author;

    id media = TPIvarObject(vm, "mediaFragment");
    id code = nil;
    if ([media respondsToSelector:@selector(code)]) { @try { code = [media valueForKey:@"code"]; } @catch (__unused id e) {} }
    if ([code isKindOfClass:[NSString class]] && [code length]) out[@"code"] = code;
    out[@"mediaId"] = TPMediaIdOf(media);
    if (!out[@"mediaId"] && vm) {
        Ivar iv = class_getInstanceVariable(object_getClass(vm), "mediaIdForLogging");
        NSString *mid = iv ? TPSwiftString((const char *)(__bridge void *)vm + ivar_getOffset(iv)) : nil;
        if (mid.length) out[@"mediaId"] = mid;
    }
    return out;
}

static void TPNotePostAuthorFromHeader(UIView *contentView) {
    if (!contentView) return;
    NSDictionary *info = [TPAuthorInfo postInfoInHeader:contentView];
    NSString *author = info[@"author"];
    if (!author.length) return;
    NSString *code = info[@"code"];
    NSString *sc = [info[@"mediaId"] length] ? TPShortcodeFromMediaPK(info[@"mediaId"]) : nil;
    if (!code.length && !sc.length) return;
    if (!gPostAuthors) gPostAuthors = [NSMutableDictionary dictionary];
    if (gPostAuthors.count >= 2000) [gPostAuthors removeAllObjects];
    if (code.length) gPostAuthors[code] = author;
    if (sc.length) gPostAuthors[sc] = author;
}

+ (NSString *)authorForPostCode:(NSString *)code {
    return code.length ? gPostAuthors[code] : nil;
}

+ (NSString *)locationForUsername:(NSString *)username {
    if (!username.length) return nil;
    TPLoadCache();
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    __block NSString *loc = nil;
    [gCache enumerateKeysAndObjectsUsingBlock:^(NSString *pk, NSDictionary *e, BOOL *stop) {
        if (!TPEntryUsable(e, now) || ![e[@"u"] isEqualToString:username]) return;
        if ([e[@"location"] isKindOfClass:[NSString class]] && [e[@"location"] length]) { loc = e[@"location"]; *stop = YES; }
    }];
    return loc;
}

+ (NSString *)usernameForPk:(NSString *)pk {
    if (!pk.length) return nil;
    TPLoadCache();
    NSString *u = gCache[pk][@"u"] ?: gHeaderNames[pk];
    return u.length ? u : nil;
}

+ (NSString *)pkForHeader:(UIView *)contentView {
    return contentView ? TPHeaderPk(contentView) : nil;
}

+ (BOOL)isNewAccountForPk:(NSString *)pk {
    if (!pk.length) return NO;
    TPLoadCache();
    return [self isNewAccount:gCache[pk][@"joined"]];
}

static const void *kComposerKey = &kComposerKey;

// The post card made for sharing to an Instagram or Facebook story is drawn at a fixed size from
// Threads' own measurements, so a taller header pushed the likes and replies row off its bottom.
// The author info gets a line of its own there only where the picture is made taller to match
// (TPFitSharePicture in Tweak.x). Known by the view controllers (the one that draws
// the picture, story / reels preview), by the views it sits in, or by its rows' section controller
// (markShareCard:, for a card drawn before it's placed anywhere). Decided once per collection view,
// once it's known.
static const void *kShareCardKey = &kShareCardKey;
static BOOL TPClassNameIsShareCard(Class c) {
    NSString *n = NSStringFromClass(c);
    return [n containsString:@"StoryPreview"] || [n containsString:@"ReelsPreview"] || [n containsString:@"StoryAutoShare"]
        || [n containsString:@"ReshareToIGStory"] || [n containsString:@"ReshareToFBStory"]
        || [n containsString:@"BCNExportSnapshot"] || [n containsString:@"ThreadsPostNativeCard"];
}
+ (void)markShareCard:(UICollectionView *)cv {
    if (!cv || [objc_getAssociatedObject(cv, kShareCardKey) boolValue]) return;
    objc_setAssociatedObject(cv, kShareCardKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if ([TPPrefs boolForKey:TPKeyDebugToast])
        TPLogWrite(@"share-card", [NSString stringWithFormat:@"%@ card=1 window=%d (by its rows)", NSStringFromClass(cv.class), cv.window != nil]);
}
+ (BOOL)viewIsInShareCard:(UIView *)view {
    UIView *cv = view;
    while (cv && ![cv isKindOfClass:[UICollectionView class]]) cv = cv.superview;
    UIView *key = cv ?: view;
    if (!key) return NO;
    NSNumber *known = objc_getAssociatedObject(key, kShareCardKey);
    if (known) return known.boolValue;
    BOOL card = NO, foundVC = NO;
    for (UIResponder *r = key.nextResponder; r && !card; r = r.nextResponder) {
        if ([r isKindOfClass:[UIViewController class]]) foundVC = YES;
        if (TPClassNameIsShareCard(r.class)) card = YES;
    }
    for (UIView *v = key.superview; v && !card; v = v.superview)
        if (TPClassNameIsShareCard(v.class)) card = YES;
    // Not placed yet: decide later. A card found, or a view on screen under its view controllers, is final.
    if (card || (foundVC && key.window)) {
        objc_setAssociatedObject(key, kShareCardKey, @(card), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if ([TPPrefs boolForKey:TPKeyDebugToast]) {
            NSMutableArray *vcs = [NSMutableArray array];
            for (UIResponder *r = key.nextResponder; r; r = r.nextResponder)
                if ([r isKindOfClass:[UIViewController class]]) [vcs addObject:NSStringFromClass(r.class)];
            TPLogWrite(@"share-card", [NSString stringWithFormat:@"%@ card=%d window=%d vcs=%@", NSStringFromClass(key.class), card, key.window != nil,
                                       [vcs componentsJoinedByString:@" > "]]);
        }
    }
    return card;
}
// Whether a header sits in a composer's list. Decided once per collection view, once its view
// controllers are known.
static BOOL TPHeaderInComposer(UIView *v) {
    UIView *cv = v;
    while (cv && ![cv isKindOfClass:[UICollectionView class]]) cv = cv.superview;
    if (!cv) return NO;
    NSNumber *known = objc_getAssociatedObject(cv, kComposerKey);
    if (known) return known.boolValue;
    BOOL composer = NO, found = NO;
    for (UIResponder *r = cv.nextResponder; r; r = r.nextResponder) {
        if (![r isKindOfClass:[UIViewController class]]) continue;
        found = YES;
        if ([NSStringFromClass(r.class) containsString:@"Composer"]) { composer = YES; break; }
    }
    if (found) objc_setAssociatedObject(cv, kComposerKey, @(composer), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return composer;
}

+ (void)prewarmBadge {
    static int tries;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((tries ? 0.5 : 2.0) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (![self enabled]) return;
        // Not while the feed is moving: try again shortly (for up to about 15 seconds).
        if (CFAbsoluteTimeGetCurrent() - gLastHeaderLayout < 0.4 && ++tries < 30) { [self prewarmBadge]; return; }
        UIFont *font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
        NSAttributedString *t = TPBadgeText(@{ @"location": @"日本", @"joined": @"2024年1月", @"number": @"#1,234" },
                                            font, UIColor.secondaryLabelColor, 0, NULL);
        if (t.length) [t boundingRectWithSize:CGSizeMake(CGFLOAT_MAX, 40) options:0 context:nil];
    });
}

static const void *kExtraLineKey = &kExtraLineKey;
+ (void)setHeader:(UIView *)contentView hasExtraLine:(BOOL)extra {
    if (contentView) objc_setAssociatedObject(contentView, kExtraLineKey, @(extra), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
+ (BOOL)isOwnPk:(NSString *)pk {
    id session = gUserSession;
    if (!pk.length || ![session respondsToSelector:@selector(pk)]) return NO;
    id own = [session performSelector:@selector(pk)];
    return [own isKindOfClass:[NSString class]] && [own isEqualToString:pk];
}

static const void *kLayoutSigKey = &kLayoutSigKey;
static const void *kNotedModelKey = &kNotedModelKey;

+ (void)layoutBadgeInHeader:(UIView *)contentView {
    gLastHeaderLayout = CFAbsoluteTimeGetCurrent();
    // The post's author is noted once per post shown in this header, not on every layout.
    id vm = TPIvarObject(contentView, "viewModel");
    // Compare by address only: the old view model may already be gone, so never read it back as an object.
    NSNumber *vmAddr = @((uintptr_t)(__bridge void *)vm);
    if (![objc_getAssociatedObject(contentView, kNotedModelKey) isEqual:vmAddr]) {
        objc_setAssociatedObject(contentView, kNotedModelKey, vmAddr, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        TPNotePostAuthorFromHeader(contentView);
    }
    TPAuthorBadgeLabel *badge = objc_getAssociatedObject(contentView, kBadgeKey);
    if (![self enabled]) { badge.hidden = YES; return; }

    NSString *pk = TPHeaderPk(contentView);
    UIView *title = TPIvarObject(contentView, "titleLabel");
    if (!pk || ![title isKindOfClass:[UIView class]] || title.superview == nil) { badge.hidden = YES; return; }
    BOOL inShareCard = [self viewIsInShareCard:contentView];
    // Your own name in the composer (the post you're writing) shows no author info.
    BOOL inComposer = TPHeaderInComposer(contentView);
    if (inComposer && [self isOwnPk:pk]) { badge.hidden = YES; return; }

    if (!badge) {
        badge = [[TPAuthorBadgeLabel alloc] initWithFrame:CGRectZero];
        badge.host = contentView;
        if (!gBadges) gBadges = [NSHashTable weakObjectsHashTable];
        [gBadges addObject:badge];
        objc_setAssociatedObject(contentView, kBadgeKey, badge, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (badge.superview != title.superview) [title.superview addSubview:badge];
    badge.pk = pk;
    TPNoteHeaderName(pk, title);

    NSDictionary *info = [self infoForPk:pk];
    if (!info) {
        badge.hidden = YES;
        if (contentView.window) [self requestPk:pk];
        return;
    }
    if (contentView.window && [info[@"x"] doubleValue] <= [NSDate date].timeIntervalSince1970) [self requestPk:pk];   // shown from an expired entry: read it again
    // Laid out already for the same author, info, size and settings: nothing to redo. Headers lay
    // themselves out again and again while the feed scrolls.
    CGRect tf0 = title.frame;
    // Whether this header's row has room for the own line: noted per header in the composer and in
    // the card made for sharing; everywhere else it always has.
    NSNumber *lineSet = objc_getAssociatedObject(contentView, kExtraLineKey);
    BOOL hasLine = lineSet ? lineSet.boolValue : !inComposer && !inShareCard;
    NSString *sig = [NSString stringWithFormat:@"%@|%p|%@|%@|%lu|%d|%d|%d|%ld", pk, info, NSStringFromCGRect(tf0),
                     NSStringFromCGSize(title.superview.bounds.size), (unsigned long)gBadgeGen,
                     hasLine, inComposer, inShareCard,
                     (long)contentView.traitCollection.userInterfaceStyle];
    // A badge hidden since (another author without info yet, reused cell) must be laid out again.
    if (badge.superview && !badge.hidden && [objc_getAssociatedObject(contentView, kLayoutSigKey) isEqualToString:sig]) return;
    objc_setAssociatedObject(contentView, kLayoutSigKey, sig, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    gBadgeTraits = contentView.traitCollection;

    UIFont *font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
    // In the composer (new post, reply, quote) only other people's posts get the extra line; a header
    // whose row didn't get it shows the badge next to the name instead, so nothing overlaps.
    CGFloat extra = !hasLine ? 0 : inShareCard ? [TPAuthorInfo shareLineHeight] : [TPAuthorInfo extraHeaderHeight];
    gBadgeInline = extra <= 0;
    // Building the text (flag, NEW / Default Name tags, outline offset) and measuring it is the
    // costly part, and a header lays itself out many times while the feed scrolls (more so with the
    // own line, whose row is resized each time). Built once per author, info and look; a layout
    // that only moved things just places the same text again.
    NSString *textKey = [NSString stringWithFormat:@"%@|%p|%lu|%d|%ld|%@|%.1f", pk, info, (unsigned long)gBadgeGen, gBadgeInline,
                         (long)contentView.traitCollection.userInterfaceStyle, font.fontName, font.pointSize];
    if (![badge.textKey isEqualToString:textKey] || !badge.levels) { badge.textKey = textKey; badge.levels = [NSMutableDictionary dictionary]; }
    NSMutableDictionary<NSNumber *, NSArray *> *levels = badge.levels;
    NSArray *(^levelText)(int) = ^NSArray *(int level) {
        NSArray *c = levels[@(level)];
        if (c) return c;
        TP_PERF_SCOPE(TPPerfBadgeText);
        CGFloat pw = -1;
        NSAttributedString *t = TPBadgeText(info, font, UIColor.secondaryLabelColor, level, &pw) ?: [NSAttributedString new];
        CGFloat w = t.length ? ceil([t boundingRectWithSize:CGSizeMake(CGFLOAT_MAX, 40) options:0 context:nil].size.width) + 1 : 0;
        c = @[t, @(w), @(pw)];
        levels[@(level)] = c;
        return c;
    };
    __block CGFloat prefixW = -1;
    if (![levelText(0)[0] length]) { badge.hidden = YES; return; }

    CGRect tf = title.frame;
    // Threads' text wrapper traps on a non-finite proposed size, so only ever pass the frame it
    // already laid itself out in.
    if (!(tf.size.width > 1 && tf.size.height > 1 && isfinite(tf.size.width) && isfinite(tf.size.height))) { badge.hidden = YES; return; }
    UIView *host = title.superview;
    // One line of the name and time: 22 pt with the system font, following Font's font and size.
    CGFloat lineH = ceil([UIFont systemFontOfSize:15 weight:UIFontWeightSemibold].lineHeight) + 4;
    CGFloat h = TPBadgeLineHeight(font) + 6;

    // Right edge of the free space on a line: the nearest visible sibling (edit / Threads icons,
    // ••• button) that sits on that line to the right of the name. Not the QR code Threads 460 puts
    // there for screenshots: it can't be seen on screen.
    static Class qrClass;
    static dispatch_once_t qrOnce;
    dispatch_once(&qrOnce, ^{ qrClass = NSClassFromString(@"_TtC21BCNScreenshotLinkCode25BCNScreenshotLinkCodeView"); });
    CGFloat (^rightLimit)(CGFloat, CGFloat) = ^CGFloat(CGFloat top, CGFloat bottom) {
        CGFloat limit = host.bounds.size.width - 8;
        for (UIView *v in host.subviews) {
            if (v == title || v == badge || v.hidden || v.alpha < 0.05 || v.bounds.size.width < 2) continue;
            if (qrClass && [v isKindOfClass:qrClass]) continue;
            CGRect r = v.frame;
            if (CGRectGetMaxY(r) <= top || r.origin.y >= bottom) continue;
            if (r.origin.x <= tf.origin.x + 40) continue;
            limit = MIN(limit, r.origin.x - 6);
        }
        return limit;
    };

    // Most complete form that fits: full, then without the country name and icons, then flag only.
    CGFloat (^fit)(CGFloat) = ^CGFloat(CGFloat avail) {
        for (int level = 0; level < 3; level++) {
            NSArray *c = levelText(level);
            NSAttributedString *t = c[0];
            if (!t.length) break;
            CGFloat w = [c[1] doubleValue];
            if (w <= avail) {
                // Setting the same text again would make the label lay out and draw it again.
                if (badge.shownText != t) { badge.attributedText = t; badge.shownText = t; }
                prefixW = [c[2] doubleValue];
                return w;
            }
        }
        return -1;
    };

    CGRect frame;
    if (extra > 0) {
        // Own line under the name (and the wrapped timestamp, if any).
        CGFloat y = CGRectGetMaxY(tf) + 4;
        CGFloat w = fit(host.bounds.size.width - 8 - tf.origin.x);
        if (w <= 0) { badge.hidden = YES; return; }
        frame = CGRectMake(tf.origin.x, round(y), w, h);
    } else if (tf.size.height > lineH + 8) {
        // Name and time wrapped onto two lines (e.g. full date format). The second line holds only
        // the end of the timestamp, so right-align the badge there. Not in the card made for sharing:
        // it's narrower, so a long date runs well into that line and the badge would cover it.
        if (inShareCard) { badge.hidden = YES; return; }
        CGFloat top = tf.origin.y + lineH, bottom = CGRectGetMaxY(tf);
        CGFloat limit = rightLimit(top, bottom);
        CGFloat w = fit(limit - (tf.origin.x + 110));
        if (w <= 0) { badge.hidden = YES; return; }
        frame = CGRectMake(limit - w, round(top + (bottom - top - h) / 2), w, h);
    } else {
        CGFloat used = [title sizeThatFits:tf.size].width;
        if (!(used > 0) || !isfinite(used) || used > tf.size.width) used = tf.size.width;
        CGFloat x = tf.origin.x + used + 6;
        CGFloat limit = rightLimit(tf.origin.y, CGRectGetMaxY(tf));
        CGFloat w = fit(limit - x);
        if (w <= 0) { badge.hidden = YES; return; }
        frame = CGRectMake(x, round(tf.origin.y + (tf.size.height - h) / 2), w, h);
    }
    badge.frame = frame;
    badge.hidden = NO;

    // Outline capsule around the info (not the NEW tag).
    if (!badge.capsule) {
        badge.capsule = [CALayer layer];
        badge.capsule.borderWidth = 0.5;
        [badge.layer insertSublayer:badge.capsule atIndex:0];
    }
    badge.capsule.hidden = prefixW < 0 || ![TPPrefs boolForKey:TPKeyAuthorOutline];
    if (!badge.capsule.hidden) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        badge.capsule.frame = CGRectMake(prefixW, 0.25, frame.size.width - prefixW - 0.5, frame.size.height - 0.5);
        badge.capsule.cornerRadius = (frame.size.height - 0.5) / 2;
        badge.capsule.borderColor = [UIColor.tertiaryLabelColor resolvedColorWithTraitCollection:badge.traitCollection].CGColor;
        [CATransaction commit];
    }
}

@end
