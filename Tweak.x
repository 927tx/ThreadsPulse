#import <SafariServices/SafariServices.h>
// ThreadsPulse: hooks for Threads (com.burbn.barcelona).
//
// Class and selector names come from a class-dump of the Threads executable. Many of them
// are Swift classes, hooked by their mangled names. When Threads renames something the hook
// simply stops matching, so a broken feature fails quietly instead of crashing. Debug Hints
// in the settings shows which hooks are still firing.

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <malloc/malloc.h>
#import "TPPrefs.h"
#import "TPURLCleaner.h"
#import "TPDownloader.h"
#import "TPDownloadManager.h"
#import "TPSettingsViewController.h"
#import "TPLocalization.h"
#import "TPUI.h"
#import "TPHUD.h"
#import "TPLog.h"
#import "TPCapsule.h"
#import "TPVersion.h"
#import "TPSideloadFix.h"
#import <AudioToolbox/AudioToolbox.h>
#import <dlfcn.h>
#import "TPWelcomeViewController.h"
#import "TPUpdateChecker.h"
#import "TPAuthorInfo.h"
#import "TPFont.h"

// Swift classes have no usable headers, so methods called on them are declared here and
// `self` is cast to id or UIView * before use.
@interface NSObject (TPDecl)
- (void)setPlaybackSpeed:(float)speed;
- (BOOL)isPlaying;
- (void)preparePlayback;
- (void)startPlaybackWith:(long long)reason;
- (void)pausePlaybackWith:(long long)reason;
- (NSNumber *)isAudioAvailableNumber;
- (id)videoPlayer;
- (id)imageURLForWidth:(double)width;
@end

static NSURL *TPBestImageURLFromPhoto(id photo);
static NSMutableString *gTPSizeLog;
static NSInteger gTPSizeIndex;

static NSInteger gTPOwnPasteboardChange = -1;

static void TPDebugNow(NSString *msg) {
    if (![TPPrefs boolForKey:TPKeyDebugToast]) return;
    TPLogWrite(@"hint", msg);
    dispatch_async(dispatch_get_main_queue(), ^{ [TPHUD toast:[@"[TP] " stringByAppendingString:msg]]; });
}

// Every hint goes to the debug log; only the toast is throttled.
static void TPDebug(NSString *msg) {
    if (![TPPrefs boolForKey:TPKeyDebugToast]) return;
    TPLogWrite(@"hint", msg);
    static CFAbsoluteTime last = 0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - last < 2.0) return;
    last = now;
    [TPHUD toast:[@"[TP] " stringByAppendingString:msg]];
}

static UIView *TPFindView(UIView *root, Class cls, int maxDepth) {
    if (!root || !cls || maxDepth < 0) return nil;
    if ([root isKindOfClass:cls]) return root;
    for (UIView *sub in root.subviews) {
        UIView *f = TPFindView(sub, cls, maxDepth - 1);
        if (f) return f;
    }
    return nil;
}

// The first text or link among pasteboard items.
static NSString *TPFirstText(NSArray<NSDictionary *> *items) {
    for (NSDictionary *d in items) {
        if (![d isKindOfClass:[NSDictionary class]]) continue;
        for (id v in d.allValues) {
            if ([v isKindOfClass:[NSURL class]]) return [v absoluteString];
            if ([v isKindOfClass:[NSString class]] && [v containsString:@"http"]) return v;
        }
    }
    return nil;
}

static NSArray *TPCleanItems(NSArray *items) {
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:items.count];
    for (id it in items) {
        if ([it isKindOfClass:[NSURL class]])         [out addObject:[TPURLCleaner cleanURL:it]];
        else if ([it isKindOfClass:[NSString class]]) [out addObject:[TPURLCleaner cleanString:it]];
        else                                          [out addObject:it];
    }
    return out;
}

// Today's count of ads kept out, for the card at the top of the settings page.
static void TPCountAds(id items) {
    NSInteger n = [items respondsToSelector:@selector(count)] ? (NSInteger)[items count] : 1;
    [TPPrefs recordBlockedAds:n];
}

// Ads are blocked at three stages: the ad request, the sponsored items that come back, and
// the insertion into the feed. Any one stage is enough; the others cover Threads changing
// which path it uses.
%group Ads

%hook _TtC15IGBCNAdsManager15IGBCNAdsManager
- (void)startNewAdDeliveryWithSurfaceDelegate:(id)delegate sessionId:(id)sid analyticsModule:(id)module {
    if ([TPPrefs boolForKey:TPKeyBlockAds]) { TPDebug(TPL(@"Blocked an ad request")); return; }
    %orig;
}
- (void)processSponsoredItems:(id)items projectedItems:(id)projected analyticsModule:(id)module {
    if ([TPPrefs boolForKey:TPKeyBlockAds]) { TPCountAds(items); TPDebug(TPL(@"Dropped sponsored items")); return; }
    %orig;
}
%end

%hook _TtC15IGBCNAdsManager37BCNMainFeedAdsInsertionSurfaceHandler
- (void)adInsertionHandler:(id)handler shouldTryToInsertSponsoredItem:(id)item
          atInsertionIndex:(long long)index focusedIndex:(long long)focused insertionContext:(id)ctx {
    if ([TPPrefs boolForKey:TPKeyBlockAds]) { [TPPrefs recordBlockedAds:1]; TPDebug(TPL(@"Blocked ad insertion")); return; }
    %orig;
}
- (void)receivedSponsoredItems:(id)items intentAwareData:(id)data {
    if ([TPPrefs boolForKey:TPKeyBlockAds]) { TPCountAds(items); return; }
    %orig;
}
- (void)adPlatformDidDeliverSponsoredItem:(id)item atAdRequestIndex:(long long)index {
    if ([TPPrefs boolForKey:TPKeyBlockAds]) { [TPPrefs recordBlockedAds:1]; return; }
    %orig;
}
%end

// Ads between the replies of a thread page come through a separate path: the permalink's
// insertion interceptor (its name carries a file hash, the same in Threads 456 and 457).
%hook _TtC17BCNAdInsertionKitP33_E97DB50748E84759A32BD09B8A3DB09246BCNPermalinkAdsSynchronousInsertionInterceptor
- (void)fetchSponsoredItemsForHostUnitItemId:(id)itemId hostPosition:(long long)position adRequestType:(long long)type {
    if ([TPPrefs boolForKey:TPKeyBlockAds]) { TPDebug(TPL(@"Blocked an ad request")); return; }
    %orig;
}
- (void)receivedSponsoredItems:(id)items intentAwareData:(id)data {
    if ([TPPrefs boolForKey:TPKeyBlockAds]) { TPCountAds(items); TPDebug(TPL(@"Dropped sponsored items")); return; }
    %orig;
}
- (void)adPlatformDidDeliverSponsoredItem:(id)item atAdRequestIndex:(long long)index {
    if ([TPPrefs boolForKey:TPKeyBlockAds]) { [TPPrefs recordBlockedAds:1]; return; }
    %orig;
}
- (void)adInsertionHandler:(id)handler shouldTryToInsertSponsoredItem:(id)item
          atInsertionIndex:(long long)index focusedIndex:(long long)focused insertionContext:(id)ctx {
    if ([TPPrefs boolForKey:TPKeyBlockAds]) { [TPPrefs recordBlockedAds:1]; TPDebug(TPL(@"Blocked ad insertion")); return; }
    %orig;
}
%end

%hook IGAdFetcherManager
- (void)adFetcher:(id)fetcher didReturnAdsResponse:(id)response paginationInfo:(id)info
  requestMetadata:(id)meta isFromCache:(BOOL)cache adRequestExtraInfo:(id)extra {
    if ([TPPrefs boolForKey:TPKeyBlockAds]) return;
    %orig;
}
%end

%end

// Threads' newer "Copy link" gives a short link (threads.com/share/<code>) whose code itself tells
// Meta who shared it, so there's no parameter to remove. The link is opened once in the background
// to find the post it points to; when that is a plain post link, it replaces the short link on the
// clipboard (only if nothing else was copied meanwhile).
@interface TPShareResolver : NSObject <NSURLSessionTaskDelegate>
@property (nonatomic, strong) NSURL *found;
@end
@implementation TPShareResolver
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response
        newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest *))completionHandler {
    NSURL *u = request.URL;
    if ([u.path containsString:@"/post/"]) { self.found = u; completionHandler(nil); return; }
    completionHandler(request);
}
@end

static NSRegularExpression *TPShareLinkRegex(void) {
    static NSRegularExpression *re;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        re = [NSRegularExpression regularExpressionWithPattern:@"https?://(?:www\\.)?threads\\.(?:com|net)/share/[A-Za-z0-9_\\-]+/?"
                                                       options:NSRegularExpressionCaseInsensitive error:nil];
    });
    return re;
}

// A post link from the page itself, for when the short link answers with a page instead of a redirect.
static NSURL *TPPostLinkInHTML(NSString *html) {
    if (!html.length) return nil;
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:
        @"(?:rel=\"canonical\"[^>]*href|property=\"og:url\"[^>]*content)=\"(https://www\\.threads\\.(?:com|net)/@[^\"]+/post/[^\"]+)\""
                                                                        options:0 error:nil];
    NSTextCheckingResult *m = [re firstMatchInString:html options:0 range:NSMakeRange(0, MIN(html.length, (NSUInteger)400000))];
    if (!m) return nil;
    NSString *u = [[html substringWithRange:[m rangeAtIndex:1]] stringByReplacingOccurrencesOfString:@"&amp;" withString:@"&"];
    return [NSURL URLWithString:u];
}

static void TPExpandShareLinks(NSString *text, NSInteger changeCount) {
    if (![TPPrefs boolForKey:TPKeyStripTracking] || text.length < 20 || text.length > 4000) return;
    if ([text rangeOfString:@"/share/"].location == NSNotFound) return;
    NSTextCheckingResult *m = [TPShareLinkRegex() firstMatchInString:text options:0 range:NSMakeRange(0, text.length)];
    if (!m) return;
    // One copy can pass through several of the setters below; resolve it once.
    static NSInteger lastChange = -1;
    if (changeCount == lastChange) return;
    lastChange = changeCount;
    NSString *shortLink = [text substringWithRange:m.range];
    NSURL *url = [NSURL URLWithString:shortLink];
    if (!url) return;

    TPShareResolver *resolver = [TPShareResolver new];
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = 8;
    cfg.HTTPAdditionalHeaders = @{ @"User-Agent": @"Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1" };
    NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg delegate:resolver delegateQueue:nil];
    [[session dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSURL *post = resolver.found;
        if (!post && [resp.URL.path containsString:@"/post/"]) post = resp.URL;
        if (!post && data.length) post = TPPostLinkInHTML([[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]);
        [session finishTasksAndInvalidate];
        NSURL *clean = post ? [TPURLCleaner cleanURL:post] : nil;
        NSString *host = clean.host.lowercaseString;
        BOOL isThreadsHost = [host isEqualToString:@"threads.com"] || [host hasSuffix:@".threads.com"]
                          || [host isEqualToString:@"threads.net"] || [host hasSuffix:@".threads.net"];
        if (!clean || !isThreadsHost || ![clean.path containsString:@"/post/"]) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            UIPasteboard *pb = UIPasteboard.generalPasteboard;
            if (pb.changeCount != changeCount) return;   // something else was copied meanwhile
            pb.string = [text stringByReplacingOccurrencesOfString:shortLink withString:clean.absoluteString];
            TPDebug(TPL(@"Cleaned tracking from copied link"));
        });
    }] resume];
}

// Some of Threads' "Copy link" buttons (the profile's, the post's share link) write to the
// clipboard in ways the setters below don't see. Whatever this app copies is checked once more
// right after the change and fixed if it still holds a tracking parameter or a share short link.
static void TPWatchPasteboard(void) {
    [NSNotificationCenter.defaultCenter addObserverForName:UIPasteboardChangedNotification object:nil
                                                     queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        UIPasteboard *pb = UIPasteboard.generalPasteboard;
        if (n.object != pb || ![TPPrefs boolForKey:TPKeyStripTracking]) return;
        // Copied through the setters below: already cleaned and checked there.
        if (pb.changeCount == gTPOwnPasteboardChange) return;
        if (!pb.hasStrings && !pb.hasURLs) return;
        if (pb.hasImages) return;
        NSString *text = pb.string ?: pb.URL.absoluteString;
        if (text.length < 8 || text.length > 4000) return;
        NSString *clean = [TPURLCleaner cleanString:text];
        if (![clean isEqualToString:text]) {
            pb.string = clean;   // goes through setString: below, which also expands a share link
            TPDebug(TPL(@"Cleaned tracking from copied link"));
            return;
        }
        TPExpandShareLinks(text, pb.changeCount);
    }];
}

%group Tracking

%hook UIPasteboard
- (void)setURL:(NSURL *)url {
    NSURL *c = [TPURLCleaner cleanURL:url];
    if (![c isEqual:url]) TPDebug(TPL(@"Cleaned tracking from copied link"));
    %orig(c);
    if (self == UIPasteboard.generalPasteboard) {
        gTPOwnPasteboardChange = [(UIPasteboard *)self changeCount];
        TPExpandShareLinks(c.absoluteString, gTPOwnPasteboardChange);
    }
}
- (void)setString:(NSString *)string {
    NSString *c = [TPURLCleaner cleanString:string];
    %orig(c);
    if (self == UIPasteboard.generalPasteboard) {
        gTPOwnPasteboardChange = [(UIPasteboard *)self changeCount];
        TPExpandShareLinks(c, gTPOwnPasteboardChange);
    }
}
- (void)setItems:(NSArray<NSDictionary<NSString *, id> *> *)items {
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *d in items) {
        NSMutableDictionary *nd = [NSMutableDictionary dictionary];
        [d enumerateKeysAndObjectsUsingBlock:^(NSString *k, id v, BOOL *stop) {
            if ([v isKindOfClass:[NSURL class]])         nd[k] = [TPURLCleaner cleanURL:v];
            else if ([v isKindOfClass:[NSString class]]) nd[k] = [TPURLCleaner cleanString:v];
            else                                         nd[k] = v;
        }];
        [out addObject:nd];
    }
    %orig(out);
    if (self == UIPasteboard.generalPasteboard) {
        gTPOwnPasteboardChange = [(UIPasteboard *)self changeCount];
        TPExpandShareLinks(TPFirstText(out), gTPOwnPasteboardChange);
    }
}
%end

%hook UIActivityViewController
- (instancetype)initWithActivityItems:(NSArray *)items applicationActivities:(NSArray *)acts {
    return %orig(TPCleanItems(items), acts);
}
%end

%hook IGExternalURLIntentTarget
- (id)initWithTargetURL:(NSURL *)url mediaPk:(id)mediaPk authorPk:(id)authorPk {
    return %orig([TPURLCleaner cleanURL:url], mediaPk, authorPk);
}
%end

%hook UIApplication
- (void)openURL:(NSURL *)url options:(NSDictionary *)opts completionHandler:(void (^)(BOOL))handler {
    %orig([TPURLCleaner cleanURL:url], opts, handler);
}
%end

%end

static Class TPFeedMediaCellClass(void) {
    static Class c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ c = NSClassFromString(@"_TtC16BCNFeedMediaCell16BCNFeedMediaCell"); });
    return c;
}

static Class TPVideoViewClass(void) {
    static Class c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ c = NSClassFromString(@"_TtC11IGVideoView11IGVideoView"); });
    return c;
}

static BOOL TPInsideFeedMediaCell(UIView *v) {
    Class c = TPFeedMediaCellClass();
    if (!c) return NO;
    for (UIView *s = v.superview; s; s = s.superview) if ([s isKindOfClass:c]) return YES;
    return NO;
}

// Single-video download button.
// IGVideoView is a Swift class whose methods Threads calls directly, bypassing ObjC dispatch.
// The button is attached from UIKit methods that always go through ObjC (didMoveToWindow,
// layoutSubviews), and the video URL is only resolved when the button is tapped.
static const void *kTPButtonKey = &kTPButtonKey;
static const void *kTPPlayerKey = &kTPPlayerKey;

@interface TPWeakBox : NSObject
@property (nonatomic, weak) id object;
@end
@implementation TPWeakBox
@end

static void TPHidePlayButtonIfPlaying(UIView *video, id player);
static void TPShowSoundIconIfHeld(UIView *video);

static id TPInnerPlayer(id player) {
    if (![player respondsToSelector:@selector(videoPlayer)]) return player;
    id inner = [player videoPlayer];
    return inner ?: player;
}

// The player a video view last reported. Held weakly, so Threads can still release it when the video
// leaves the screen.
static inline void TPRememberPlayer(id view, id player) {
    TPWeakBox *box = objc_getAssociatedObject(view, kTPPlayerKey);
    if (!player || box.object == player) return;
    if (!box) {
        box = [TPWeakBox new];
        objc_setAssociatedObject(view, kTPPlayerKey, box, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    box.object = player;
}

static id TPPlayerForView(id view) {
    return ((TPWeakBox *)objc_getAssociatedObject(view, kTPPlayerKey)).object;
}

static UIViewController *TPLightboxController(UIView *v);
static NSDictionary *TPPostContextForView(UIView *v);
static void TPShowPostTextActions(UIView *cell, NSString *author, UIView *anchor);

// Long-press menu entry shared by every download button.
static TPMenuItem *TPManagerMenuItem(void) {
    return [TPMenuItem itemWithKey:@"Download Manager" symbol:@"tray.full" handler:^{ [TPDownloadManagerViewController present]; }];
}

static BOOL TPIsThreadDetailVCClass(Class cls);
// "Only on Post Pages": the post and reply buttons show only inside a post's page.
static BOOL TPDownloadButtonAllowedHere(UIView *v) {
    if (![TPPrefs boolForKey:TPKeyDownloadPostOnly]) return YES;
    for (UIResponder *r = v; r; r = r.nextResponder)
        if ([r isKindOfClass:[UIViewController class]] && TPIsThreadDetailVCClass(r.class)) return YES;
    return NO;
}

static void TPEnsureVideoButton(UIView *host) {
    UIButton *b = objc_getAssociatedObject(host, kTPButtonKey);
    CGSize sz = host.bounds.size;
    // Full-screen (lightbox) pages have their own button in the top bar, next to Threads' controls.
    BOOL want = host.window && [TPPrefs boolForKey:TPKeyShowDownloadBtn] && sz.width >= 120 && sz.height >= 120
                && !TPInsideFeedMediaCell(host) && !TPLightboxController(host) && TPDownloadButtonAllowedHere(host);
    if (!want) { b.hidden = YES; return; }

    const CGFloat d = 38;
    if (!b) {
        __weak UIView *weakHost = host;
        b = [TPUI circleButtonWithSymbol:@"arrow.down.to.line" diameter:d onTap:^{
            UIView *v = weakHost;
            if (!v) return;
            id player = TPPlayerForView(v);
            NSURL *url = [TPDownloader bestVideoURLNearView:v];
            if (!url) url = [TPDownloader bestURLFromVideoView:v player:player];
            NSDictionary *dash = [TPDownloader dashInfoFromVideoView:v player:player];
            if (!url && !dash) {
                if ([TPPrefs boolForKey:TPKeyDebugToast])
                    [TPDownloader showReport:[TPDownloader debugReportForVideoView:v player:player]];
                else
                    [TPHUD toast:TPL(@"No download link found. Play the video for a moment, then try again.")];
                return;
            }
            [TPDownloader downloadVideoURL:url dash:dash context:TPPostContextForView(v)];
        } menuItems:@[TPManagerMenuItem()]];
        [host addSubview:b];
        objc_setAssociatedObject(host, kTPButtonKey, b, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        TPDebug(TPL(@"Download button added"));
    }
    b.hidden = NO;
    b.frame = CGRectMake(sz.width - d - 10, 10, d, d);
    if (host.subviews.lastObject != b) [host bringSubviewToFront:b];
}

%group Download

%hook _TtC11IGVideoView11IGVideoView

- (void)videoPlayerDidPrepare:(id)player { %orig; TPRememberPlayer(self, player); TPShowSoundIconIfHeld((UIView *)self); }
- (void)videoPlayerDidInitialPlay:(id)player { %orig; TPRememberPlayer(self, player); }
- (void)videoPlayerDidReadyToDisplay:(id)player { %orig; TPRememberPlayer(self, player); TPShowSoundIconIfHeld((UIView *)self); }
- (void)videoPlayer:(id)player didLoadVideoInView:(id)view playbackReason:(long long)reason { %orig; TPRememberPlayer(self, player); TPShowSoundIconIfHeld((UIView *)self); }
- (void)videoPlayer:(id)player didUpdateLoadingProgress:(double)progress { %orig; TPRememberPlayer(self, player); }
- (void)videoPlayer:(id)player didUpdatePlaybackProgress:(double)progress {
    %orig;
    TPRememberPlayer(self, player);
    TPHidePlayButtonIfPlaying((UIView *)self, player);
}

- (void)didMoveToWindow {
    %orig;
    TPEnsureVideoButton((UIView *)self);
}

- (void)layoutSubviews {
    %orig;
    TPEnsureVideoButton((UIView *)self);
}

%end

%end

// Batch download for a whole post (photos and videos).
static const void *kTPBatchBtnKey = &kTPBatchBtnKey;

static void TPCollectImageViews(UIView *v, NSMutableArray<UIImageView *> *out, int depth) {
    if (v.hidden || v.alpha < 0.01 || depth > 30) return;
    if ([v isKindOfClass:[UIImageView class]]) {
        UIImageView *iv = (UIImageView *)v;
        // Wide strips (e.g. a 1080×150 text banner, ~55 pt tall on screen) count too, while
        // avatars and icons (small on both sides) don't.
        CGFloat w = iv.bounds.size.width, h = iv.bounds.size.height;
        if (iv.image && ((w >= 100 && h >= 100) || (MAX(w, h) >= 200 && MIN(w, h) >= 30))) [out addObject:iv];
    }
    for (UIView *s in v.subviews) TPCollectImageViews(s, out, depth + 1);
}

static UIImageView *TPLargestImageView(UIView *host) {
    NSMutableArray<UIImageView *> *all = [NSMutableArray array];
    TPCollectImageViews(host, all, 0);
    UIImageView *best = nil;
    CGFloat bestArea = 0;
    for (UIImageView *iv in all) {
        CGFloat a = iv.bounds.size.width * iv.bounds.size.height;
        if (a > bestArea) { best = iv; bestArea = a; }
    }
    return best;
}

static NSURL *TPURLFromImageSpecifier(id spec) {
    if (!spec) return nil;
    id imgURL = [TPDownloader ivarValue:spec name:@"_remoteImage_imageURL"];
    if (!imgURL) imgURL = [TPDownloader ivarValue:spec name:@"_prefetchedAdaptiveRemoteImageDEPRECATED_imageURL"];
    id u = [TPDownloader safeValue:imgURL key:@"url"];
    return [u isKindOfClass:[NSURL class]] ? u : nil;
}

static NSURL *TPURLForImageView(UIImageView *iv) {
    return TPURLFromImageSpecifier([TPDownloader safeValue:iv key:@"imageSpecifier"]);
}

static NSString *TPDedupeKey(NSURL *u) {
    return [[u.path lastPathComponent] stringByDeletingPathExtension];
}

static NSURL *TPVideoURLFromMedia(id media) {
    if (!media) return nil;
    for (NSString *key in @[@"video", @"computedVideo"]) {
        id video = [TPDownloader safeValue:media key:key];
        NSURL *u = [TPDownloader bestURLFromObject:video];
        if (u) return u;
    }
    return [TPDownloader bestURLFromObject:media];
}

static NSDictionary *TPVideoItem(NSURL *url, NSDictionary *dash) {
    NSMutableDictionary *d = [NSMutableDictionary dictionaryWithDictionary:dash ?: @{}];
    d[@"video"] = @YES;
    d[@"urls"] = url ? @[url] : @[];
    d[@"key"] = url ? TPDedupeKey(url) : [(NSURL *)dash[@"dashVideo"] absoluteString];
    return d;
}

static NSURL *TPImageURLFromPhoto(id photo) {
    NSURL *best = TPBestImageURLFromPhoto(photo);
    if (best) return best;
    if (!photo || ![photo respondsToSelector:@selector(imageURLForWidth:)]) return nil;
    double w = 4096;
    id sizeVal = [TPDownloader safeValue:photo key:@"size"];
    if ([sizeVal isKindOfClass:[NSValue class]]) {
        CGSize sz = [(NSValue *)sizeVal CGSizeValue];
        if (sz.width > 0) w = sz.width;
    }
    id imgURL = nil;
    @try { imgURL = [photo imageURLForWidth:w]; } @catch (__unused id e) {}
    id u = [imgURL isKindOfClass:[NSURL class]] ? imgURL : [TPDownloader safeValue:imgURL key:@"url"];
    return [u isKindOfClass:[NSURL class]] ? u : nil;
}

static NSURL *TPImageURLFromMedia(id media) {
    for (NSString *key in @[@"photo", @"computedPhoto"]) {
        NSURL *u = TPImageURLFromPhoto([TPDownloader safeValue:media key:key]);
        if (u) return u;
    }
    return nil;
}

static NSDictionary *TPItemForMediaCell(UIView *cell) {
    id fragment = [TPDownloader ivarValue:cell name:@"mediaFragment"];

    static Class videoCellClass;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ videoCellClass = NSClassFromString(@"_TtC16BCNFeedMediaCell21BCNFeedMediaVideoCell"); });
    UIView *vv = TPFindView(cell, TPVideoViewClass(), 30);
    BOOL isVideo = vv != nil || (videoCellClass && [cell isKindOfClass:videoCellClass]);

    if (isVideo) {
        NSURL *url = nil;
        NSDictionary *dash = nil;
        if (vv) {
            id player = TPPlayerForView(vv);
            url = [TPDownloader bestURLFromVideoView:vv player:player];
            dash = [TPDownloader dashInfoFromVideoView:vv player:player];
        }
        if (!dash) dash = [TPDownloader dashInfoFromObject:fragment];
        if (!url) url = TPVideoURLFromMedia(fragment);
        if (!url && fragment) url = [TPDownloader bestVideoURLHarvestedFromObject:fragment];
        if (!url && !dash) {
            TPDebug([NSString stringWithFormat:@"video fragment: %@", fragment ? NSStringFromClass([fragment class]) : @"nil"]);
            return @{ @"video": @YES, @"failed": @YES };
        }
        return TPVideoItem(url, dash);
    }

    UIImageView *iv = TPLargestImageView(cell);
    NSURL *url = TPImageURLFromMedia(fragment);
    if (!url && iv) url = TPURLForImageView(iv);
    if (!url && fragment) url = [TPDownloader bestImageURLHarvestedFromObject:fragment];
    if (!url && !iv.image) {
        TPDebug([NSString stringWithFormat:@"photo fragment: %@", fragment ? NSStringFromClass([fragment class]) : @"nil"]);
        return nil;
    }

    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[@"video"] = @NO;
    d[@"urls"] = url ? @[url] : @[];
    if (iv.image) d[@"image"] = iv.image;
    d[@"key"] = url ? TPDedupeKey(url) : [NSString stringWithFormat:@"img%p", iv.image];
    return d;
}

static NSDictionary *TPItemForMedia(id media) {
    if (!media) return nil;
    id video = [TPDownloader safeValue:media key:@"video"];
    if (!video) video = [TPDownloader safeValue:media key:@"computedVideo"];
    if (video) {
        NSURL *u = TPVideoURLFromMedia(media);
        if (!u) u = [TPDownloader bestVideoURLHarvestedFromObject:media];
        NSDictionary *dash = [TPDownloader dashInfoFromObject:media];
        if (!u && !dash) return @{ @"video": @YES, @"failed": @YES };
        return TPVideoItem(u, dash);
    }
    NSURL *u = TPImageURLFromMedia(media);
    if (!u) u = [TPDownloader bestImageURLHarvestedFromObject:media];
    if (!u) return @{ @"video": @NO, @"failed": @YES };
    return @{ @"video": @NO, @"urls": @[u], @"key": TPDedupeKey(u) };
}

static NSString *gTPLastMediaDiag;

static void TPCollectMediaItemCells(UIView *v, NSMutableArray<UIView *> *out, int depth) {
    if (!v || depth > 12) return;
    if ([TPDownloader ivarValue:v name:@"mediaFragment"]) { [out addObject:v]; return; }
    for (UIView *s in v.subviews) TPCollectMediaItemCells(s, out, depth + 1);
}

static NSString *TPDescribeCount(id obj) {
    if (!obj) return @"nil";
    if ([obj respondsToSelector:@selector(count)]) return [NSString stringWithFormat:@"%lu", (unsigned long)[obj count]];
    return NSStringFromClass([obj class]);
}

static NSString *TPDiagForMedia(id media, NSInteger index) {
    id video = [TPDownloader safeValue:media key:@"video"] ?: [TPDownloader safeValue:media key:@"computedVideo"];
    NSData *dash = [TPDownloader safeValue:video key:@"dashManifestData"];
    NSMutableString *r = [NSMutableString string];
    [r appendFormat:@"#%ld %@\n", (long)index + 1, media ? NSStringFromClass([media class]) : @"nil"];
    [r appendFormat:@"  video: %@\n", video ? NSStringFromClass([video class]) : @"nil"];
    [r appendFormat:@"  videoVersions: %@\n", TPDescribeCount([TPDownloader safeValue:video key:@"videoVersions"])];
    [r appendFormat:@"  allVideoURLs: %@\n", TPDescribeCount([TPDownloader safeValue:video key:@"allVideoURLs"])];
    [r appendFormat:@"  dash: %@\n", [dash isKindOfClass:[NSData class]] ? [NSString stringWithFormat:@"%lu bytes", (unsigned long)dash.length] : @"nil"];
    [r appendFormat:@"  photo: %@\n", [TPDownloader safeValue:media key:@"photo"] ? @"yes" : @"nil"];
    return r;
}

static NSArray<NSDictionary *> *TPCollectPostMediaFromModel(UIView *cellRoot) {
    NSMutableArray<UIView *> *itemCells = [NSMutableArray array];
    TPCollectMediaItemCells(cellRoot, itemCells, 0);
    UIView *itemCell = itemCells.firstObject;
    if (!itemCell) return nil;

    id frag   = [TPDownloader ivarValue:itemCell name:@"mediaFragment"];
    id parent = [TPDownloader ivarValue:itemCell name:@"parentMediaFragment"];
    if (!parent) parent = [TPDownloader safeValue:frag key:@"carouselParent"];

    NSArray *children = [TPDownloader safeValue:parent key:@"carouselMedia"];
    if (![children isKindOfClass:[NSArray class]] || !children.count) children = [TPDownloader safeValue:frag key:@"carouselMedia"];
    if (![children isKindOfClass:[NSArray class]] || !children.count) children = frag ? @[frag] : @[];

    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSMutableString *diag = [NSMutableString string];
    NSInteger idx = 0;
    for (id child in children) {
        NSDictionary *d = TPItemForMedia(child);

        if ([d[@"failed"] boolValue]) {
            for (UIView *c in itemCells) {
                if ([TPDownloader ivarValue:c name:@"mediaFragment"] != child) continue;
                NSDictionary *fromCell = TPItemForMediaCell(c);
                if (fromCell && ![fromCell[@"failed"] boolValue]) d = fromCell;
                break;
            }
        }
        if ([d[@"failed"] boolValue]) [diag appendString:TPDiagForMedia(child, idx)];
        idx++;

        if (!d) continue;
        NSString *key = d[@"key"];
        if (key) { if ([seen containsObject:key]) continue; [seen addObject:key]; }
        [items addObject:d];
    }
    gTPLastMediaDiag = diag.length
        ? [NSString stringWithFormat:@"ThreadsPulse %@\nparent: %@\nchildren: %lu\n\n%@",
           [TP_VERSION stringByAppendingString:@" [model]"], parent ? NSStringFromClass([parent class]) : @"nil", (unsigned long)children.count, diag]
        : nil;
    TPDebug([NSString stringWithFormat:TPL(@"Found %ld of %ld items"), (long)items.count, (long)children.count]);
    return items;
}

// Media is read from the carousel cell's `items` (BCNFeedMediaViewModel -> IGPhoto / IGVideo)
// rather than from visible cells, so items that are scrolled away or reused are still found.
// The view model's `kind` is a Swift enum; pointers and classes are validated before reading it.
// Whether a class pointer read from memory is `base` or a subclass of it. Every class on the
// chain must lie inside a loaded image, so a stray pointer is never followed.
// objc_copyClassList is avoided: it loads every class in Threads at once, and on iOS 16 some of
// them need newer system code and crash while loading.
static BOOL TPIsaInFamily(uintptr_t isa, Class base) {
    if (!base || !isa) return NO;
    static CFMutableDictionaryRef cache;
    if (!cache) cache = CFDictionaryCreateMutable(NULL, 0, NULL, NULL);
    const void *key = (const void *)(isa ^ (uintptr_t)(__bridge void *)base);
    const void *hit = CFDictionaryGetValue(cache, key);
    if (hit) return hit == (const void *)2;
    BOOL found = NO;
    Class k = (__bridge Class)(void *)isa;
    for (int i = 0; k && i < 64; i++) {
        Dl_info info;
        if (!dladdr((__bridge const void *)k, &info) || !info.dli_fname) break;
        if (k == base) { found = YES; break; }
        k = class_getSuperclass(k);
    }
    if (CFDictionaryGetCount(cache) > 4096) CFDictionaryRemoveAllValues(cache);
    CFDictionarySetValue(cache, key, found ? (const void *)2 : (const void *)1);
    return found;
}

static Class TPPhotoClasses(void) {
    static Class c; static dispatch_once_t once;
    dispatch_once(&once, ^{ c = NSClassFromString(@"IGPhoto"); });
    return c;
}
static Class TPVideoClasses(void) {
    static Class c; static dispatch_once_t once;
    dispatch_once(&once, ^{ c = NSClassFromString(@"IGVideo"); });
    return c;
}

static id TPObjectFromWord(uintptr_t w, Class base) {
    uintptr_t p = w & 0x0000000FFFFFFFF8ULL;
    if (p < 0x100000000ULL || !base) return nil;
    if (!malloc_zone_from_ptr((const void *)p)) return nil;
    uintptr_t isa = *(const uintptr_t *)p & 0x0000000FFFFFFFF8ULL;
    if (!TPIsaInFamily(isa, base)) return nil;
    return (__bridge id)(void *)p;
}

static uint8_t *TPIvarAddress(id obj, const char *name) {
    if (!obj) return NULL;
    for (Class c = object_getClass(obj); c; c = class_getSuperclass(c)) {
        Ivar iv = class_getInstanceVariable(c, name);
        if (iv) return (uint8_t *)(__bridge void *)obj + ivar_getOffset(iv);
    }
    return NULL;
}

static double TPNumber(id v) {
    return [v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : 0;
}

static NSURL *TPBestImageURLFromPhoto(id photo) {
    if (!photo) return nil;
    NSURL *best = nil;
    double bestArea = -1;
    NSMutableArray<NSString *> *sizes = [NSMutableArray array];
    for (NSString *ivar in @[@"_originalImageVersions", @"_processedImageVersions"]) {
        NSArray *vers = [TPDownloader ivarValue:photo name:ivar];
        if (![vers isKindOfClass:[NSArray class]]) continue;
        for (id v in vers) {
            NSURL *u = [v isKindOfClass:[NSURL class]] ? v : [TPDownloader safeValue:v key:@"url"];
            if (![u isKindOfClass:[NSURL class]]) continue;
            double w = TPNumber([TPDownloader safeValue:v key:@"width"]);
            double h = TPNumber([TPDownloader safeValue:v key:@"height"]);
            if (w <= 0 || h <= 0) {
                id info = [TPDownloader safeValue:v key:@"imageURLInfo"];
                w = TPNumber([TPDownloader safeValue:info key:@"width"]);
                h = TPNumber([TPDownloader safeValue:info key:@"height"]);
            }
            double area = (w > 0 && h > 0) ? w * h : [TPDownloader imageAreaFromURL:u];
            if (area > bestArea) { best = u; bestArea = area; }
            if (gTPSizeLog) {
                [sizes addObject:(w > 0 ? [NSString stringWithFormat:@"%.0fx%.0f", w, h]
                                        : [NSString stringWithFormat:@"?(%@)", NSStringFromClass([v class])])];
            }
        }
    }
    if (gTPSizeLog && sizes.count) {
        [gTPSizeLog appendFormat:@"#%ld %@\n", (long)++gTPSizeIndex, [sizes componentsJoinedByString:@", "]];
    }
    return best;
}

static NSString *TPDiagForVideo(id video, NSInteger index) {
    NSData *dash = [TPDownloader safeValue:video key:@"dashManifestData"];
    return [NSString stringWithFormat:@"#%ld video: %@\n  videoVersions: %@\n  allVideoURLs: %@\n  dash: %@\n",
            (long)index + 1, video ? NSStringFromClass([video class]) : @"nil",
            TPDescribeCount([TPDownloader safeValue:video key:@"videoVersions"]),
            TPDescribeCount([TPDownloader safeValue:video key:@"allVideoURLs"]),
            [dash isKindOfClass:[NSData class]] ? [NSString stringWithFormat:@"%lu bytes", (unsigned long)dash.length] : @"nil"];
}

static NSArray<NSDictionary *> *TPCollectPostMediaFromViewModels(UIView *cellRoot) {
    id vms = [TPDownloader ivarValue:cellRoot name:@"items"];
    if (![vms isKindOfClass:[NSArray class]] || ![(NSArray *)vms count]) return nil;

    NSMutableArray<UIView *> *itemCells = [NSMutableArray array];
    TPCollectMediaItemCells(cellRoot, itemCells, 0);

    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSMutableString *diag = [NSMutableString string];
    NSInteger idx = -1, recognized = 0;

    for (id vm in (NSArray *)vms) {
        idx++;
        uint8_t *kind = TPIvarAddress(vm, "kind");
        if (!kind) continue;
        uintptr_t w0 = ((uintptr_t *)kind)[0], w1 = ((uintptr_t *)kind)[1];
        id video = TPObjectFromWord(w0, TPVideoClasses()) ?: TPObjectFromWord(w1, TPVideoClasses());
        id photo = video ? nil : (TPObjectFromWord(w0, TPPhotoClasses()) ?: TPObjectFromWord(w1, TPPhotoClasses()));
        if (!video && !photo) continue;
        recognized++;

        NSDictionary *d = nil;
        if (video) {
            NSURL *u = [TPDownloader bestURLFromObject:video] ?: [TPDownloader bestVideoURLHarvestedFromObject:video];
            NSDictionary *dash = [TPDownloader dashInfoFromObject:video];
            if (!u && dash) {
                d = TPVideoItem(nil, dash);
            } else if (!u) {
                for (UIView *c in itemCells) {
                    uint8_t *mi = TPIvarAddress(c, "mediaIndex");
                    if (!mi || mi[8] != 0 || *(NSInteger *)mi != idx) continue;
                    NSDictionary *fromCell = TPItemForMediaCell(c);
                    if (fromCell && ![fromCell[@"failed"] boolValue]) d = fromCell;
                    break;
                }
                if (!d) { d = @{ @"video": @YES, @"failed": @YES }; [diag appendString:TPDiagForVideo(video, idx)]; }
            } else {
                d = TPVideoItem(u, dash);
            }
        } else {
            NSURL *u = TPImageURLFromPhoto(photo);
            d = u ? @{ @"video": @NO, @"urls": @[u], @"key": TPDedupeKey(u) }
                  : @{ @"video": @NO, @"failed": @YES };
        }

        NSString *key = d[@"key"];
        if (key) { if ([seen containsObject:key]) continue; [seen addObject:key]; }
        [items addObject:d];
    }
    if (!recognized) return nil;

    gTPLastMediaDiag = diag.length
        ? [NSString stringWithFormat:@"ThreadsPulse %@ [items]\nitems: %lu\n\n%@", TP_VERSION, (unsigned long)[(NSArray *)vms count], diag]
        : nil;
    TPDebug([NSString stringWithFormat:TPL(@"Found %ld of %ld items"), (long)items.count, (long)[(NSArray *)vms count]]);
    return items;
}

static NSArray<NSDictionary *> *TPCollectPostMedia(UIView *cellRoot) {
    NSArray *items = TPCollectPostMediaFromViewModels(cellRoot);
    return items.count ? items : TPCollectPostMediaFromModel(cellRoot);
}

// Original-size photos: the app only receives resized versions, so the post page on
// threads.com is fetched and the largest candidate is matched by file name.
static NSString *TPShortcodeFromPK(NSString *pk) {
    pk = [[pk componentsSeparatedByString:@"_"] firstObject];
    unsigned long long n = strtoull(pk.UTF8String, NULL, 10);
    if (!n) return nil;
    static const char *alpha = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    NSMutableString *s = [NSMutableString string];
    while (n) { [s insertString:[NSString stringWithFormat:@"%c", alpha[n % 64]] atIndex:0]; n /= 64; }
    return s;
}

static NSString *TPCodeFromMedia(id media) {
    if (!media) return nil;
    id code = [TPDownloader safeValue:media key:@"code"];
    if ([code isKindOfClass:[NSString class]] && [code length]) return code;
    return nil;
}

static NSString *TPPostCodeForCell(UIView *cellRoot) {
    NSMutableArray<UIView *> *itemCells = [NSMutableArray array];
    TPCollectMediaItemCells(cellRoot, itemCells, 0);
    for (UIView *c in itemCells) {
        id frag = [TPDownloader ivarValue:c name:@"mediaFragment"];
        id parent = [TPDownloader ivarValue:c name:@"parentMediaFragment"] ?: [TPDownloader safeValue:frag key:@"carouselParent"];
        NSString *code = TPCodeFromMedia(parent);
        if (code) return code;
        id parentId = [TPDownloader safeValue:frag key:@"carouselParentId"];
        if ([parentId isKindOfClass:[NSString class]] && [parentId length]) return TPShortcodeFromPK(parentId);
        if (!parent) { code = TPCodeFromMedia(frag); if (code) return code; }
    }

    UICollectionViewCell *curCell = [cellRoot isKindOfClass:[UICollectionViewCell class]] ? (UICollectionViewCell *)cellRoot : nil;
    for (UIView *v = cellRoot.superview; v; v = v.superview) {
        if ([v isKindOfClass:[UICollectionViewCell class]]) { curCell = (UICollectionViewCell *)v; continue; }
        if (![v isKindOfClass:[UICollectionView class]] || !curCell) continue;
        UICollectionView *feed = (UICollectionView *)v;
        NSIndexPath *ip = [feed indexPathForCell:curCell];
        if (!ip) continue;
        for (UICollectionViewCell *c in feed.visibleCells) {
            NSIndexPath *cip = [feed indexPathForCell:c];
            if (!cip || cip.section != ip.section) continue;
            for (NSString *ivarName in @[@"parentMediaFragment", @"cellMediaFragment", @"mediaFragment"]) {
                id m = [TPDownloader ivarValue:c name:ivarName];
                if (!m) continue;
                id parent = [TPDownloader safeValue:m key:@"carouselParent"];
                NSString *code = TPCodeFromMedia(parent) ?: TPCodeFromMedia(m);
                if (code) return code;
                id pid = [TPDownloader safeValue:m key:@"carouselParentId"] ?: [TPDownloader safeValue:parent key:@"pk"] ?: [TPDownloader safeValue:m key:@"pk"];
                if ([pid isKindOfClass:[NSString class]] && [pid length]) {
                    NSString *sc = TPShortcodeFromPK(pid);
                    if (sc.length) return sc;
                }
            }
        }
    }

    id vms = [TPDownloader ivarValue:cellRoot name:@"items"];
    if ([vms isKindOfClass:[NSArray class]] && [(NSArray *)vms count] == 1) {
        uint8_t *kind = TPIvarAddress([(NSArray *)vms firstObject], "kind");
        if (kind) {
            uintptr_t w0 = ((uintptr_t *)kind)[0], w1 = ((uintptr_t *)kind)[1];
            id photo = TPObjectFromWord(w0, TPPhotoClasses()) ?: TPObjectFromWord(w1, TPPhotoClasses());
            id mid = [TPDownloader safeValue:photo key:@"mediaID"];
            if ([mid isKindOfClass:[NSString class]]) return TPShortcodeFromPK(mid);
        }
    }
    return nil;
}

static NSString *TPUnescapeJSONText(NSString *s) {
    for (int i = 0; i < 3; i++) {
        NSString *before = s;
        s = [s stringByReplacingOccurrencesOfString:@"\\\"" withString:@"\""];
        s = [s stringByReplacingOccurrencesOfString:@"\\/" withString:@"/"];
        s = [s stringByReplacingOccurrencesOfString:@"\\u0026" withString:@"&"];
        s = [s stringByReplacingOccurrencesOfString:@"\\\\" withString:@"\\"];
        if ([s isEqualToString:before]) break;
    }
    return [s stringByReplacingOccurrencesOfString:@"&amp;" withString:@"&"];
}

static NSString *TPHTMLSummary(NSString *html) {
    NSMutableString *r = [NSMutableString string];
    for (NSString *k in @[@"image_versions2", @"candidates", @"cdninstagram", @"fbcdn", @"og:image", @"\"width\"", @"login"]) {
        NSUInteger n = [html componentsSeparatedByString:k].count - 1;
        [r appendFormat:@"%@:%lu ", k, (unsigned long)n];
    }
    NSRange cdn = [html rangeOfString:@"cdninstagram"];
    if (cdn.location == NSNotFound) cdn = [html rangeOfString:@"fbcdn"];
    if (cdn.location != NSNotFound) {
        NSUInteger start = cdn.location > 160 ? cdn.location - 160 : 0;
        NSUInteger len = MIN((NSUInteger)360, html.length - start);
        NSString *snip = [[html substringWithRange:NSMakeRange(start, len)] stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
        [r appendFormat:@"\n  …%@…", snip];
    }
    return r;
}

static NSDictionary<NSString *, NSURL *> *TPOriginalsFromHTML(NSString *rawHTML, NSInteger *candidateCount, BOOL avatars) {
    NSString *html = TPUnescapeJSONText(rawHTML);
    NSMutableDictionary<NSString *, NSURL *> *best = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSNumber *> *area = [NSMutableDictionary dictionary];
    static NSRegularExpression *objRe, *wRe, *hRe, *uRe;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        objRe = [NSRegularExpression regularExpressionWithPattern:@"\\{[^{}]{0,2000}?\"url\":\"https:[^\"]+\"[^{}]{0,2000}?\\}" options:0 error:nil];
        wRe = [NSRegularExpression regularExpressionWithPattern:@"\"width\":(\\d+)" options:0 error:nil];
        hRe = [NSRegularExpression regularExpressionWithPattern:@"\"height\":(\\d+)" options:0 error:nil];
        uRe = [NSRegularExpression regularExpressionWithPattern:@"\"url\":\"(https:[^\"]+)\"" options:0 error:nil];
    });
    NSInteger count = 0;
    for (NSTextCheckingResult *m in [objRe matchesInString:html options:0 range:NSMakeRange(0, html.length)]) {
        NSString *obj = [html substringWithRange:m.range];
        NSTextCheckingResult *w = [wRe firstMatchInString:obj options:0 range:NSMakeRange(0, obj.length)];
        NSTextCheckingResult *h = [hRe firstMatchInString:obj options:0 range:NSMakeRange(0, obj.length)];
        NSTextCheckingResult *u = [uRe firstMatchInString:obj options:0 range:NSMakeRange(0, obj.length)];
        if (!w || !h || !u) continue;
        NSString *raw = [obj substringWithRange:[u rangeAtIndex:1]];
        raw = [raw stringByReplacingOccurrencesOfString:@"\\/" withString:@"/"];
        raw = [raw stringByReplacingOccurrencesOfString:@"\\u0026" withString:@"&"];
        raw = [raw stringByReplacingOccurrencesOfString:@"&amp;" withString:@"&"];
        NSURL *url = [NSURL URLWithString:raw];
        if (!url) continue;
        NSString *path = url.path.lowercaseString;
        if ([path hasSuffix:@".mp4"]) continue;
        if ([path containsString:@"-19/"] != avatars) continue;
        double a = [[obj substringWithRange:[w rangeAtIndex:1]] doubleValue] * [[obj substringWithRange:[h rangeAtIndex:1]] doubleValue];
        count++;
        NSString *key = TPDedupeKey(url);
        if (a > [area[key] doubleValue]) { area[key] = @(a); best[key] = url; }
    }
    static NSRegularExpression *ogRe, *ogW, *ogH;
    static dispatch_once_t once2;
    dispatch_once(&once2, ^{
        ogRe = [NSRegularExpression regularExpressionWithPattern:@"<meta[^>]+property=\"og:image\"[^>]+content=\"([^\"]+)\"" options:NSRegularExpressionCaseInsensitive error:nil];
        ogW  = [NSRegularExpression regularExpressionWithPattern:@"property=\"og:image:width\"[^>]+content=\"(\\d+)\"" options:NSRegularExpressionCaseInsensitive error:nil];
        ogH  = [NSRegularExpression regularExpressionWithPattern:@"property=\"og:image:height\"[^>]+content=\"(\\d+)\"" options:NSRegularExpressionCaseInsensitive error:nil];
    });
    NSTextCheckingResult *og = [ogRe firstMatchInString:html options:0 range:NSMakeRange(0, html.length)];
    if (og) {
        NSURL *url = [NSURL URLWithString:[html substringWithRange:[og rangeAtIndex:1]]];
        if (url && [url.path.lowercaseString containsString:@"-19/"] == avatars) {
            NSTextCheckingResult *w = [ogW firstMatchInString:html options:0 range:NSMakeRange(0, html.length)];
            NSTextCheckingResult *h = [ogH firstMatchInString:html options:0 range:NSMakeRange(0, html.length)];
            double a = (w && h) ? [[html substringWithRange:[w rangeAtIndex:1]] doubleValue] * [[html substringWithRange:[h rangeAtIndex:1]] doubleValue] : 1;
            NSString *key = TPDedupeKey(url);
            count++;
            if (a > [area[key] doubleValue]) { area[key] = @(a); best[key] = url; }
        }
    }
    if (candidateCount) *candidateCount = count;
    return best;
}

static BOOL TPItemsHaveImage(NSArray<NSDictionary *> *items) {
    for (NSDictionary *d in items) if (![d[@"video"] boolValue]) return YES;
    return NO;
}

static void TPUpgradeFromPage(NSURL *page, BOOL avatars, NSString *label, NSString *hudTitle,
                              NSArray<NSDictionary *> *items, void (^done)(NSArray<NSDictionary *> *));

static void TPUpgradeToOriginals(NSString *code, NSArray<NSDictionary *> *items, void (^done)(NSArray<NSDictionary *> *)) {
    BOOL hasImage = TPItemsHaveImage(items);
    if (!hasImage) { done(items); return; }
    if (!code) {
        [TPDownloader appendPendingReport:@"[original] post code not found\n"];
        done(items);
        return;
    }
    NSURL *page = [NSURL URLWithString:[@"https://www.threads.com/t/" stringByAppendingString:code]];
    TPUpgradeFromPage(page, NO, [@"code " stringByAppendingString:code], TPL(@"Getting original photos…"), items, done);
}

// Reads a page on threads.com, as a desktop browser and then as a phone if that had no photos, and gives
// the largest version of each photo on it by file name. `done` isn't called on the main queue. started:
// each request as it begins, so it can be cancelled; once `stopped` says yes nothing more is called.
static void TPReadOriginals(NSURL *page, BOOL avatars, BOOL (^stopped)(void), void (^started)(NSURLSessionTask *task),
                            void (^done)(NSDictionary<NSString *, NSURL *> *originals, NSString *log)) {
    NSArray<NSString *> *agents = @[
        @"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36",
        @"Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
    ];
    NSURLSession *session = [NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.ephemeralSessionConfiguration];
    NSMutableString *log = [NSMutableString string];

    __block void (^attempt)(NSUInteger) = nil;
    attempt = ^(NSUInteger idx) {
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:page cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:12];
        [req setValue:agents[idx] forHTTPHeaderField:@"User-Agent"];
        [req setValue:@"text/html,application/xhtml+xml" forHTTPHeaderField:@"Accept"];
        [req setValue:@"zh-TW,zh;q=0.9,en;q=0.8" forHTTPHeaderField:@"Accept-Language"];
        [req setValue:@"navigate" forHTTPHeaderField:@"Sec-Fetch-Mode"];
        NSURLSessionTask *task = [session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            if (stopped()) { attempt = nil; [session finishTasksAndInvalidate]; return; }
            NSInteger status = [resp isKindOfClass:[NSHTTPURLResponse class]] ? [(NSHTTPURLResponse *)resp statusCode] : 0;
            NSString *html = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
            NSInteger cands = 0;
            NSDictionary<NSString *, NSURL *> *originals = html ? TPOriginalsFromHTML(html, &cands, avatars) : @{};
            [log appendFormat:@"[original] %@ · HTTP %ld · %lu KB · candidates %ld%@\n",
                 idx == 0 ? @"desktop" : @"mobile", (long)status, (unsigned long)data.length / 1024, (long)cands,
                 err ? [@" · " stringByAppendingString:err.localizedDescription] : @""];
            if (html && !cands) [log appendFormat:@"  %@\n", TPHTMLSummary(html)];

            if (!originals.count && idx + 1 < agents.count) {
                attempt(idx + 1);
                return;
            }
            attempt = nil;
            [session finishTasksAndInvalidate];
            done(originals, log);
        }];
        started(task);
        [task resume];
    };
    attempt(0);
}

// The items with each photo's original first in its links; the in-app size stays behind it as the fallback.
// lone: when the page shows a single photo and there's a single item, they are the same whatever the name.
static NSArray<NSDictionary *> *TPItemsWithOriginals(NSArray<NSDictionary *> *items, NSDictionary<NSString *, NSURL *> *originals,
                                                     BOOL lone, NSInteger *matched) {
    NSMutableArray<NSDictionary *> *out = [NSMutableArray array];
    for (NSDictionary *d in items) {
        if ([d[@"video"] boolValue]) { [out addObject:d]; continue; }
        NSURL *orig = d[@"key"] ? originals[d[@"key"]] : nil;
        if (!orig && lone && originals.count == 1 && items.count == 1) orig = originals.allValues.firstObject;
        NSArray *urls = d[@"urls"];
        if (orig && ![urls containsObject:orig]) {
            NSMutableDictionary *nd = [d mutableCopy];
            nd[@"urls"] = [@[orig] arrayByAddingObjectsFromArray:urls ?: @[]];
            [out addObject:nd];
            if (matched) (*matched)++;
        } else {
            [out addObject:d];
        }
    }
    return out;
}

static NSInteger TPImageCount(NSArray<NSDictionary *> *items) {
    NSInteger n = 0;
    for (NSDictionary *d in items) if (![d[@"video"] boolValue]) n++;
    return n;
}

static void TPUpgradeFromPage(NSURL *page, BOOL avatars, NSString *label, NSString *hudTitle,
                              NSArray<NSDictionary *> *items, void (^done)(NSArray<NSDictionary *> *)) {
    NSLock *lock = [NSLock new];
    __block BOOL finished = NO;
    __block NSURLSessionTask *task = nil;
    TPCapsule *hud = [TPCapsule showWithTitle:hudTitle cancel:^{
        NSURLSessionTask *toCancel = nil;
        [lock lock];
        finished = YES;
        toCancel = task;
        task = nil;
        [lock unlock];
        [toCancel cancel];
    }];
    [hud setProgress:-1 subtitle:@""];
    TPReadOriginals(page, avatars, ^BOOL {
        [lock lock];
        BOOL stop = finished;
        [lock unlock];
        return stop;
    }, ^(NSURLSessionTask *t) {
        BOOL stop = NO;
        [lock lock];
        stop = finished;
        if (!stop) task = t;
        [lock unlock];
        if (stop) [t cancel];
    }, ^(NSDictionary<NSString *, NSURL *> *originals, NSString *log) {
        NSInteger matched = 0;
        NSArray<NSDictionary *> *out = TPItemsWithOriginals(items, originals, !avatars, &matched);
        NSString *report = [log stringByAppendingFormat:@"[original] %@ · matched %ld/%ld\n", label, (long)matched, (long)TPImageCount(items)];
        dispatch_async(dispatch_get_main_queue(), ^{
            [lock lock];
            BOOL already = finished;
            finished = YES;
            task = nil;
            [lock unlock];
            if (already) return;
            [TPDownloader appendPendingReport:report];
            [hud dismiss];
            done(out);
        });
    });
}

// Originals for a whole-thread download: every post with photos has a page of its own, read three at
// a time. A photo its own page doesn't show is taken from another page of the thread that does, and
// keeps the in-app size if none does. Used on the main queue only.
@interface TPThreadOriginals : NSObject
// done: the items to download, or nil when cancelled.
- (instancetype)initWithItems:(NSArray<NSDictionary *> *)items
                     progress:(void (^)(NSUInteger read, NSUInteger total))progress
                         done:(void (^)(NSArray<NSDictionary *> *items))done;
- (void)start;
- (void)stop;     // no more pages: go on with the originals found so far
- (void)cancel;
@end

@implementation TPThreadOriginals {
    NSMutableArray<NSDictionary *> *_items;
    NSMutableArray<NSString *> *_codes;                              // posts with photos, in thread order
    NSMutableDictionary<NSString *, NSMutableIndexSet *> *_places;   // post code -> where its items are
    NSMutableDictionary<NSString *, NSURL *> *_found;                // every original seen, by file name
    NSMutableSet<NSURLSessionTask *> *_tasks;
    NSUInteger _next, _running, _read, _blank;
    BOOL _ended;
    void (^_progress)(NSUInteger, NSUInteger);
    void (^_done)(NSArray<NSDictionary *> *);
    dispatch_block_t _endBackground;
}

- (instancetype)initWithItems:(NSArray<NSDictionary *> *)items progress:(void (^)(NSUInteger, NSUInteger))progress
                         done:(void (^)(NSArray<NSDictionary *> *))done {
    if ((self = [super init])) {
        _items = [items mutableCopy];
        _codes = [NSMutableArray array];
        _places = [NSMutableDictionary dictionary];
        _found = [NSMutableDictionary dictionary];
        _tasks = [NSMutableSet set];
        _progress = [progress copy];
        _done = [done copy];
        [items enumerateObjectsUsingBlock:^(NSDictionary *d, NSUInteger i, BOOL *stop) {
            NSString *code = d[@"code"];
            if (!code.length) return;
            if (!self->_places[code]) self->_places[code] = [NSMutableIndexSet indexSet];
            [self->_places[code] addIndex:i];
            if (![d[@"video"] boolValue] && ![self->_codes containsObject:code]) [self->_codes addObject:code];
        }];
    }
    return self;
}

- (void)start {
    // Keeps reading for a while when the user leaves Threads.
    UIApplication *app = UIApplication.sharedApplication;
    __block UIBackgroundTaskIdentifier task = UIBackgroundTaskInvalid;
    dispatch_block_t end = ^{
        if (task != UIBackgroundTaskInvalid) [app endBackgroundTask:task];
        task = UIBackgroundTaskInvalid;
    };
    task = [app beginBackgroundTaskWithName:@"ThreadsPulse originals" expirationHandler:end];
    _endBackground = end;
    if (_codes.count) _progress(0, _codes.count);
    [self readMore];
}

- (void)readMore {
    while (_next < _codes.count && _running < 3) {
        NSString *code = _codes[_next++];
        _running++;
        NSURL *page = [NSURL URLWithString:[@"https://www.threads.com/t/" stringByAppendingString:code]];
        TPReadOriginals(page, NO, ^BOOL { return self->_ended; }, ^(NSURLSessionTask *t) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self->_ended) [t cancel]; else [self->_tasks addObject:t];
            });
        }, ^(NSDictionary<NSString *, NSURL *> *originals, NSString *log) {
            dispatch_async(dispatch_get_main_queue(), ^{ [self page:code gave:originals log:log]; });
        });
    }
    if (!_running) [self stop];
}

- (void)page:(NSString *)code gave:(NSDictionary<NSString *, NSURL *> *)originals log:(NSString *)log {
    if (_ended) return;
    _running--;
    _read++;
    for (NSString *k in originals) if (!_found[k]) _found[k] = originals[k];
    NSArray<NSDictionary *> *mine = [_items objectsAtIndexes:_places[code]];
    // A post's own page has the last word on its photos.
    for (NSDictionary *d in mine) if (d[@"key"] && originals[d[@"key"]]) _found[d[@"key"]] = originals[d[@"key"]];
    // By name only: a reply's page also shows the post it answers, so a lone photo may not be the reply's.
    NSInteger matched = 0;
    [_items replaceObjectsAtIndexes:_places[code] withObjects:TPItemsWithOriginals(mine, originals, NO, &matched)];
    [TPDownloader appendPendingReport:[log stringByAppendingFormat:@"[original] code %@ · matched %ld/%ld\n", code, (long)matched, (long)TPImageCount(mine)]];
    // Three pages in a row without any photo: threads.com isn't answering or wants a login.
    _blank = originals.count ? 0 : _blank + 1;
    if (_blank >= 3) { [self stop]; return; }
    _progress(_read, _codes.count);
    [self readMore];
}

- (void)stop { [self endWith:TPItemsWithOriginals(_items, _found, NO, NULL)]; }
- (void)cancel { [self endWith:nil]; }

- (void)endWith:(NSArray<NSDictionary *> *)items {
    if (_ended) return;
    _ended = YES;
    for (NSURLSessionTask *t in _tasks) [t cancel];
    [_tasks removeAllObjects];
    void (^done)(NSArray<NSDictionary *> *) = _done;
    _progress = nil;
    _done = nil;
    if (done) done(items);
    // The download starts a moment later and then has a background task of its own.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)), dispatch_get_main_queue(), _endBackground ?: ^{});
}
@end

static NSString *TPAuthorFromMedia(id media) {
    if (!media) return nil;
    for (NSString *k in @[@"user", @"owner"]) {
        id owner = [TPDownloader safeValue:media key:k];
        id u = [TPDownloader safeValue:owner key:@"username"];
        if ([u isKindOfClass:[NSString class]] && [u length]) return u;
        for (NSString *pkKey in @[@"pk", @"userPk", @"id"]) {
            id pk = [TPDownloader safeValue:owner key:pkKey];
            NSString *pkStr = [pk isKindOfClass:[NSString class]] ? pk : ([pk isKindOfClass:[NSNumber class]] ? [pk stringValue] : nil);
            NSString *cached = pkStr.length ? [TPAuthorInfo usernameForPk:pkStr] : nil;
            if (cached.length) return cached;
        }
    }
    for (NSString *pkKey in @[@"userPk", @"ownerPk", @"userId"]) {
        id pk = [TPDownloader safeValue:media key:pkKey];
        NSString *pkStr = [pk isKindOfClass:[NSString class]] ? pk : ([pk isKindOfClass:[NSNumber class]] ? [pk stringValue] : nil);
        NSString *cached = pkStr.length ? [TPAuthorInfo usernameForPk:pkStr] : nil;
        if (cached.length) return cached;
    }
    return nil;
}

static Class TPFeedHeaderClass(void) {
    static Class c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ c = NSClassFromString(@"_TtC21BCNFeedItemHeaderCell32BCNFeedItemHeaderCellContentView"); });
    return c;
}

static void TPCollectHeaders(UIView *v, NSMutableArray<UIView *> *out, int depth) {
    if (!v || depth > 9) return;
    if ([v isKindOfClass:TPFeedHeaderClass()]) { [out addObject:v]; return; }
    for (UIView *s in v.subviews) TPCollectHeaders(s, out, depth + 1);
}

// The post header (avatar + @author) closest above the media: a post's header always sits right
// above its photos or video, whichever cells the feed splits them into.
static UIView *TPHeaderAboveView(UIView *media) {
    UIWindow *w = media.window;
    if (!w || !TPFeedHeaderClass()) return nil;
    CGFloat top = CGRectGetMinY([media convertRect:media.bounds toView:w]);
    for (UIView *p = media.superview; p; p = p.superview) {
        if (![p isKindOfClass:[UICollectionView class]]) continue;
        NSMutableArray<UIView *> *headers = [NSMutableArray array];
        for (UICollectionViewCell *c in [(UICollectionView *)p visibleCells]) TPCollectHeaders(c, headers, 0);
        UIView *best = nil;
        CGFloat bestGap = CGFLOAT_MAX;
        for (UIView *h in headers) {
            if (!h.window || h.hidden) continue;
            CGFloat bottom = CGRectGetMaxY([h convertRect:h.bounds toView:w]);
            CGFloat gap = top - bottom;
            if (gap >= -4 && gap < bestGap) { bestGap = gap; best = h; }
        }
        // Beyond a screen's height it belongs to another post.
        if (best && bestGap < w.bounds.size.height) return best;
    }
    return nil;
}

// A quoted post inside another post (BCNFeedNestedPostCell) has its own author, text and code.
// Media downloaded from inside the quote belongs to the quoted post, not the one quoting it.
static UIView *TPNestedPostAncestor(UIView *v) {
    static Class nestedCls, quoteCls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        nestedCls = objc_getClass("_TtC21BCNFeedNestedPostCell21BCNFeedNestedPostCell");
        quoteCls = objc_getClass("_TtC21BCNFeedNestedPostCell22BCNFeedNestedQuoteCell");
    });
    int depth = 0;
    for (UIView *p = v; p && depth < 14; p = p.superview, depth++) {
        if ((nestedCls && [p isKindOfClass:nestedCls]) || (quoteCls && [p isKindOfClass:quoteCls])) return p;
    }
    return nil;
}

// @{ author, code, text } of the quoted post (any may be missing).
static NSDictionary *TPNestedPostInfo(UIView *nested) {
    if (!nested) return nil;
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    id media = [TPDownloader ivarValue:nested name:@"media"];
    if (media) {
        id user = [TPDownloader safeValue:media key:@"user"];
        id name = user ? [TPDownloader safeValue:user key:@"username"] : nil;
        if ([name isKindOfClass:[NSString class]] && [name length]) out[@"author"] = name;
        id code = [TPDownloader safeValue:media key:@"code"];
        if ([code isKindOfClass:[NSString class]] && [code length]) out[@"code"] = code;
        id cap = [TPDownloader safeValue:media key:@"caption"];
        id text = [cap isKindOfClass:[NSString class]] ? cap : [TPDownloader safeValue:cap key:@"text"];
        if ([text isKindOfClass:[NSString class]] && [text length]) out[@"text"] = text;
    }
    return out;
}

// Post code and author for the download history (either may be missing).
static NSDictionary *TPPostContextForCell(UIView *cellRoot) {
    NSMutableDictionary *ctx = [NSMutableDictionary dictionaryWithObject:@"post" forKey:@"kind"];
    if (!cellRoot) return ctx;
    NSDictionary *quoted = TPNestedPostInfo(TPNestedPostAncestor(cellRoot));
    if ([quoted[@"author"] length]) {
        ctx[@"author"] = quoted[@"author"];
        if ([quoted[@"code"] length]) ctx[@"code"] = quoted[@"code"];
        return ctx;
    }
    NSString *code = TPPostCodeForCell(cellRoot);
    UIView *header = TPHeaderAboveView(cellRoot);
    NSDictionary *info = header ? [TPAuthorInfo postInfoInHeader:header] : nil;

    // Check if header shares the same outer feed section (carousel/child media can have a different
    // media code from the outer post header, so don't discard a same-section header's author).
    BOOL headerSameSection = NO;
    if (header) {
        UICollectionViewCell *curCell = [cellRoot isKindOfClass:[UICollectionViewCell class]] ? (UICollectionViewCell *)cellRoot : nil;
        for (UIView *v = cellRoot.superview; v; v = v.superview) {
            if ([v isKindOfClass:[UICollectionViewCell class]]) { curCell = (UICollectionViewCell *)v; continue; }
            if ([v isKindOfClass:[UICollectionView class]] && curCell) {
                UICollectionView *cv = (UICollectionView *)v;
                NSIndexPath *ip = [cv indexPathForCell:curCell];
                if (ip && [header isDescendantOfView:cv]) {
                    for (UIView *hv = header; hv && hv != cv; hv = hv.superview) {
                        if ([hv isKindOfClass:[UICollectionViewCell class]]) {
                            NSIndexPath *hip = [cv indexPathForCell:(UICollectionViewCell *)hv];
                            if (hip && hip.section == ip.section) headerSameSection = YES;
                            break;
                        }
                    }
                }
            }
        }
    }

    NSString *headerCode = info[@"code"] ?: ([info[@"mediaId"] length] ? TPShortcodeFromPK(info[@"mediaId"]) : nil);
    if (code && headerCode && ![code isEqualToString:headerCode] && !headerSameSection) info = nil;
    if (!code) code = info[@"code"];
    if (!code && [info[@"mediaId"] length]) code = TPShortcodeFromPK(info[@"mediaId"]);
    if (code) ctx[@"code"] = code;

    NSString *author = info[@"author"];
    if (!author) {
        NSMutableArray<UIView *> *itemCells = [NSMutableArray array];
        TPCollectMediaItemCells(cellRoot, itemCells, 0);
        for (UIView *c in itemCells) {
            id frag = [TPDownloader ivarValue:c name:@"mediaFragment"];
            id parent = [TPDownloader ivarValue:c name:@"parentMediaFragment"] ?: [TPDownloader safeValue:frag key:@"carouselParent"];
            author = TPAuthorFromMedia(parent) ?: TPAuthorFromMedia(frag);
            if (author) break;
        }
    }
    // Walk ALL ancestor UICollectionViews (not just an inner horizontal carousel) to inspect
    // same-section visible cells and headers in the outer feed.
    if (!author || !code.length) {
        UICollectionViewCell *curCell = [cellRoot isKindOfClass:[UICollectionViewCell class]] ? (UICollectionViewCell *)cellRoot : nil;
        for (UIView *v = cellRoot.superview; v && (!author || !code.length); v = v.superview) {
            if ([v isKindOfClass:[UICollectionViewCell class]]) { curCell = (UICollectionViewCell *)v; continue; }
            if (![v isKindOfClass:[UICollectionView class]] || !curCell) continue;
            UICollectionView *feed = (UICollectionView *)v;
            NSIndexPath *ip = [feed indexPathForCell:curCell];
            if (!ip) continue;
            for (UICollectionViewCell *c in feed.visibleCells) {
                NSIndexPath *cip = [feed indexPathForCell:c];
                if (!cip || cip.section != ip.section) continue;
                if (!author) {
                    for (NSString *ivarName in @[@"parentMediaFragment", @"cellMediaFragment", @"mediaFragment"]) {
                        id m = [TPDownloader ivarValue:c name:ivarName];
                        author = TPAuthorFromMedia([TPDownloader safeValue:m key:@"carouselParent"]) ?: TPAuthorFromMedia(m);
                        if (author) break;
                    }
                }
                if (author && code.length) break;
                NSMutableArray<UIView *> *hdrs = [NSMutableArray array];
                TPCollectHeaders(c, hdrs, 0);
                for (UIView *h in hdrs) {
                    NSDictionary *hi = [TPAuthorInfo postInfoInHeader:h];
                    if (!code.length) {
                        code = hi[@"code"] ?: ([hi[@"mediaId"] length] ? TPShortcodeFromPK(hi[@"mediaId"]) : nil);
                        if (code.length) ctx[@"code"] = code;
                    }
                    if (!author) {
                        NSString *ha = hi[@"author"];
                        if (ha.length) author = ha;
                    }
                    if (author && code.length) break;
                }
                if (author && code.length) break;
            }
        }
    }
    if (!author && code.length) author = [TPAuthorInfo authorForPostCode:code];
    if (author) ctx[@"author"] = author;
    if ([TPPrefs boolForKey:TPKeyDebugToast])
        [TPDownloader appendPendingReport:[NSString stringWithFormat:@"[history] code %@ · author %@ (%@ · %@ · media %@)\n",
                                           code ?: @"-", author ?: @"-", header ? @"header" : @"no header",
                                           info[@"via"] ?: @"-", info[@"mediaId"] ?: @"-"]];
    return ctx;
}

static NSDictionary *TPPostContextForView(UIView *v) {
    for (UIView *p = v; p; p = p.superview)
        if ([p isKindOfClass:[UICollectionViewCell class]]) return TPPostContextForCell(p);
    // Non-cell fallback (e.g. fullscreen player or lightbox overlay).
    NSMutableDictionary *ctx = [NSMutableDictionary dictionaryWithObject:@"post" forKey:@"kind"];
    NSString *code = nil, *author = nil;
    for (UIView *p = v; p && (!code || !author); p = p.superview) {
        for (NSString *ivarName in @[@"postItem", @"parentMediaFragment", @"cellMediaFragment", @"mediaFragment"]) {
            id m = [TPDownloader ivarValue:p name:ivarName];
            if (!m) continue;
            if (!code) {
                code = TPCodeFromMedia([TPDownloader safeValue:m key:@"carouselParent"])
                    ?: TPCodeFromMedia([TPDownloader safeValue:m key:@"topLevelPost"])
                    ?: TPCodeFromMedia(m);
                if (!code) {
                    id pk = [TPDownloader safeValue:m key:@"pk"] ?: [TPDownloader safeValue:m key:@"mediaID"];
                    if ([pk isKindOfClass:[NSString class]] && [pk length]) code = TPShortcodeFromPK(pk);
                }
            }
            if (!author) {
                author = TPAuthorFromMedia([TPDownloader safeValue:m key:@"carouselParent"])
                      ?: TPAuthorFromMedia([TPDownloader safeValue:m key:@"topLevelPost"])
                      ?: TPAuthorFromMedia(m);
            }
        }
    }
    if (!author && code.length) author = [TPAuthorInfo authorForPostCode:code];
    if (code) ctx[@"code"] = code;
    if (author) ctx[@"author"] = author;
    if ([TPPrefs boolForKey:TPKeyDebugToast])
        [TPDownloader appendPendingReport:[NSString stringWithFormat:@"[history] view code %@ · author %@\n",
                                           code ?: @"-", author ?: @"-"]];
    return ctx;
}

static void TPBatchDownload(UIView *cell, NSInteger filter) {
    BOOL debug = [TPPrefs boolForKey:TPKeyDebugToast];
    gTPSizeLog = debug ? [NSMutableString string] : nil;
    gTPSizeIndex = 0;
    NSArray<NSDictionary *> *raw = TPCollectPostMedia(cell);
    if (gTPSizeLog.length) [TPDownloader appendPendingReport:[@"[photo sizes in app]\n" stringByAppendingString:gTPSizeLog]];
    gTPSizeLog = nil;
    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    NSInteger skipped = 0;
    for (NSDictionary *d in raw) {
        BOOL isVideo = [d[@"video"] boolValue];
        if (filter == 1 && isVideo) continue;
        if (filter == 2 && !isVideo) continue;
        if ([d[@"failed"] boolValue]) { skipped++; continue; }
        [items addObject:d];
    }
    if (skipped && gTPLastMediaDiag && [TPPrefs boolForKey:TPKeyDebugToast]) {
        [TPDownloader showReport:gTPLastMediaDiag];
        if (!items.count) return;
    }
    if (!items.count) {
        [TPHUD toast:skipped ? TPL(@"No download link found. Play the video for a moment, then try again.") : TPL(@"No media found")];
        return;
    }
    if (skipped) [TPHUD toast:[NSString stringWithFormat:TPL(@"%ld items skipped (no download link)"), (long)skipped]];
    NSDictionary *ctx = TPPostContextForCell(cell);
    if ([TPPrefs boolForKey:TPKeyOriginalImage]) {
        NSString *code = TPItemsHaveImage(items) ? ctx[@"code"] : nil;
        TPUpgradeToOriginals(code, items, ^(NSArray<NSDictionary *> *upgraded) { [TPDownloader downloadItems:upgraded context:ctx]; });
    } else {
        [TPDownloader downloadItems:items context:ctx];
    }
}

// =============================================================================
// One-time tips: a small bubble next to a control whose long-press does something, shown once
// per control ever and at most one per launch. It sits in its own pass-through layer on the
// window: any touch, a move of the control (scrolling), or 5 seconds removes it.
// =============================================================================
@interface TPTipLayer : UIView
@property (nonatomic, weak) UIView *anchor;
@property (nonatomic) CGRect anchorFrame;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic) CFTimeInterval shownAt;
- (void)dismiss;
@end

@implementation TPTipLayer
- (UIView *)hitTest:(CGPoint)p withEvent:(UIEvent *)e {
    // Never takes the touch: the touch goes on to whatever is underneath, and the tip leaves.
    if (e.type == UIEventTypeTouches) dispatch_async(dispatch_get_main_queue(), ^{ [self dismiss]; });
    return nil;
}
- (void)check {
    UIView *a = self.anchor;
    BOOL gone = !a || !a.window || a.hidden || a.alpha < 0.05;
    BOOL moved = !gone && !CGRectEqualToRect(CGRectIntegral([a convertRect:a.bounds toView:nil]), self.anchorFrame);
    if (gone || moved || CACurrentMediaTime() - self.shownAt > 5) [self dismiss];
}
- (void)dismiss {
    [self.timer invalidate];
    self.timer = nil;
    if (!self.superview) return;
    [UIView animateWithDuration:0.18 animations:^{ self.alpha = 0; } completion:^(BOOL f) { [self removeFromSuperview]; }];
}
@end

static BOOL gTPTipShownThisLaunch;

static void TPShowTipOnce(NSString *ident, UIView *anchor, NSString *text) {
    if (gTPTipShownThisLaunch || !anchor.window || anchor.hidden) return;
    NSString *key = [@"tp_tip_seen_" stringByAppendingString:ident];
    NSUserDefaults *d = [TPPrefs defaults];
    if ([d boolForKey:key]) return;
    UIWindow *win = anchor.window;
    // Not over another screen (welcome, settings, a sheet).
    if (win.rootViewController.presentedViewController) return;
    CGRect af = CGRectIntegral([anchor convertRect:anchor.bounds toView:nil]);
    UIEdgeInsets safe = win.safeAreaInsets;
    if (CGRectGetMinY(af) < 0 || CGRectGetMaxY(af) > win.bounds.size.height - safe.bottom - 140) return;
    gTPTipShownThisLaunch = YES;
    [d setBool:YES forKey:key];

    TPTipLayer *layer = [[TPTipLayer alloc] initWithFrame:win.bounds];
    layer.anchor = anchor;
    layer.anchorFrame = af;
    UIColor *accent = [TPUI accent];
    CGFloat maxW = MIN(260, win.bounds.size.width - 32);
    UILabel *l = [UILabel new];
    l.text = text;
    l.numberOfLines = 0;
    l.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    l.textColor = UIColor.whiteColor;
    CGSize ts = [l sizeThatFits:CGSizeMake(maxW - 24, CGFLOAT_MAX)];
    CGFloat bw = ceil(ts.width) + 24, bh = ceil(ts.height) + 18, arrow = 7;
    // Below the control when there's room, else above; right edges lined up where possible.
    BOOL below = CGRectGetMaxY(af) + arrow + bh + 8 < win.bounds.size.height - safe.bottom - 80;
    CGFloat bx = MIN(MAX(12, CGRectGetMidX(af) - bw + 22), win.bounds.size.width - bw - 12);
    CGFloat by = below ? CGRectGetMaxY(af) + arrow + 2 : CGRectGetMinY(af) - arrow - 2 - bh;
    UIView *bubble = [[UIView alloc] initWithFrame:CGRectMake(bx, by, bw, bh)];
    bubble.backgroundColor = accent;
    bubble.layer.cornerRadius = 10;
    bubble.layer.cornerCurve = kCACornerCurveContinuous;
    l.frame = CGRectMake(12, 9, bw - 24, bh - 18);
    [bubble addSubview:l];
    CAShapeLayer *tri = [CAShapeLayer layer];
    CGFloat ax = MIN(MAX(CGRectGetMidX(af), bx + 14), bx + bw - 14);
    UIBezierPath *path = [UIBezierPath bezierPath];
    if (below) { [path moveToPoint:CGPointMake(ax - arrow, by)]; [path addLineToPoint:CGPointMake(ax, by - arrow)]; [path addLineToPoint:CGPointMake(ax + arrow, by)]; }
    else { [path moveToPoint:CGPointMake(ax - arrow, by + bh)]; [path addLineToPoint:CGPointMake(ax, by + bh + arrow)]; [path addLineToPoint:CGPointMake(ax + arrow, by + bh)]; }
    [path closePath];
    tri.path = path.CGPath;
    tri.fillColor = accent.CGColor;
    [layer.layer addSublayer:tri];
    [layer addSubview:bubble];
    bubble.isAccessibilityElement = YES;
    bubble.accessibilityLabel = text;

    layer.alpha = 0;
    [win addSubview:layer];
    layer.shownAt = CACurrentMediaTime();
    [UIView animateWithDuration:0.2 animations:^{ layer.alpha = 1; }];
    __weak TPTipLayer *wl = layer;
    layer.timer = [NSTimer scheduledTimerWithTimeInterval:0.15 repeats:YES block:^(NSTimer *t) {
        TPTipLayer *s = wl;
        if (!s) { [t invalidate]; return; }
        [s check];
    }];
}

// Offer a tip a moment after a control appears, once it has settled on screen.
static void TPOfferTip(NSString *ident, UIView *anchor, NSString *textKey, double delay) {
    if (gTPTipShownThisLaunch || [[TPPrefs defaults] boolForKey:[@"tp_tip_seen_" stringByAppendingString:ident]]) return;
    __weak UIView *wa = anchor;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIView *a = wa;
        if (a) TPShowTipOnce(ident, a, TPL(textKey));
    });
}

static void TPEnsureBatchButton(UIView *cell) {
    UIButton *b = objc_getAssociatedObject(cell, kTPBatchBtnKey);
    CGSize sz = cell.bounds.size;
    // Wide, short media (e.g. a panorama strip ~60 pt tall) still gets a button: anything at least
    // as tall as the button plus a little margin qualifies.
    const CGFloat d = 38;
    BOOL want = cell.window && [TPPrefs boolForKey:TPKeyShowDownloadBtn] && sz.width >= 150 && sz.height >= d + 6
                && TPDownloadButtonAllowedHere(cell);
    if (!want) { b.hidden = YES; return; }

    if (!b) {
        __weak UIView *wc = cell;
        TPMenuItem *all  = [TPMenuItem itemWithKey:@"Download All Media" symbol:@"square.and.arrow.down.on.square"
                                              handler:^{ if (wc) TPBatchDownload(wc, 0); }];
        TPMenuItem *imgs = [TPMenuItem itemWithKey:@"Download Images Only" symbol:@"photo"
                                              handler:^{ if (wc) TPBatchDownload(wc, 1); }];
        TPMenuItem *vids = [TPMenuItem itemWithKey:@"Download Videos Only" symbol:@"video"
                                              handler:^{ if (wc) TPBatchDownload(wc, 2); }];
        TPMenuItem *text = [TPMenuItem itemWithKey:@"Post Text" symbol:@"text.quote"
                                              handler:^{ UIView *c = wc; if (c) TPShowPostTextActions(c, nil, objc_getAssociatedObject(c, kTPBatchBtnKey)); }];
        b = [TPUI circleButtonWithSymbol:@"arrow.down.to.line" diameter:d onTap:^{
            if (wc) TPBatchDownload(wc, 0);
        } menuItems:@[all, imgs, vids, text, TPManagerMenuItem()]];
        [cell addSubview:b];
        objc_setAssociatedObject(cell, kTPBatchBtnKey, b, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        TPDebug(TPL(@"Download button added"));
    }
    b.hidden = NO;

    UICollectionView *cv = (UICollectionView *)TPFindView(cell, [UICollectionView class], 7);
    CGRect r = cv ? [cell convertRect:cv.bounds fromView:cv] : cell.bounds;
    r = CGRectIntersection(r, cell.bounds);
    if (CGRectIsNull(r) || CGRectIsEmpty(r)) r = cell.bounds;
    if (CGRectGetHeight(r) < d + 6) r = cell.bounds;
    // Top-right corner normally; on short media, vertically centred at the right edge.
    CGFloat y = CGRectGetHeight(r) >= d + 20 ? CGRectGetMinY(r) + 10 : CGRectGetMidY(r) - d / 2;
    b.frame = CGRectMake(CGRectGetMaxX(r) - d - 10, y, d, d);
    if (cell.subviews.lastObject != b) [cell bringSubviewToFront:b];
    TPOfferTip(@"download_btn", b, @"Long-press for photos only, videos only, the post text or the download manager", 1.2);
}

static Class TPMediaClasses(void) {
    static Class c; static dispatch_once_t once;
    dispatch_once(&once, ^{ c = NSClassFromString(@"IGMedia"); });
    return c;
}

static NSString *TPPostCodeForLightbox(UIView *cell) {
    id item = [TPDownloader ivarValue:cell name:@"postItem"];
    if (item) {
        id parent = [TPDownloader safeValue:item key:@"carouselParent"];
        NSString *code = TPCodeFromMedia(parent);
        if (code) return code;
        id parentId = [TPDownloader safeValue:item key:@"carouselParentId"];
        if ([parentId isKindOfClass:[NSString class]] && [parentId length]) return TPShortcodeFromPK(parentId);
        id top = [TPDownloader safeValue:item key:@"topLevelPost"];
        code = TPCodeFromMedia(top);
        if (code) return code;
        if (!parent) { code = TPCodeFromMedia(item); if (code) return code; }
    }

    static Class lbClass;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lbClass = NSClassFromString(@"_TtC11BCNLightbox25BCNLightboxViewController"); });
    for (UIResponder *r = cell; r; r = r.nextResponder) {
        if (!lbClass || ![r isKindOfClass:lbClass]) continue;
        id content = [TPDownloader ivarValue:r name:@"content"];
        uint8_t *body = TPIvarAddress(content, "body");
        if (!body) break;
        for (int i = 0; i < 4; i++) {
            id media = TPObjectFromWord(((uintptr_t *)body)[i], TPMediaClasses());
            NSString *code = TPCodeFromMedia(media);
            if (code) return code;
        }
        break;
    }
    return nil;
}

// All photos of the post behind a lightbox page, from the media model (pages that were never
// shown have no image views, so scanning the screen misses them).
static NSArray<NSDictionary *> *TPLightboxPagesPhotos(UIView *host, NSMutableString *diag) {
    // The lightbox pages come from its IGListAdapter: one object per page, including pages that
    // were never shown.
    UIViewController *vc = nil;
    Class lb = NSClassFromString(@"_TtC11BCNLightbox25BCNLightboxViewController");
    for (UIResponder *r = host; r; r = r.nextResponder) if (lb && [r isKindOfClass:lb]) { vc = (UIViewController *)r; break; }
    id adapter = vc ? [TPDownloader ivarValue:vc name:@"$__lazy_storage_$_listAdapter"] : nil;
    NSArray *objs = [adapter respondsToSelector:@selector(objects)] ? [adapter performSelector:@selector(objects)] : nil;
    [diag appendFormat:@"adapter %@ objects %lu\n", adapter ? NSStringFromClass([adapter class]) : @"nil", (unsigned long)objs.count];
    if (![objs isKindOfClass:[NSArray class]] || objs.count < 2) return nil;
    NSMutableArray *items = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    for (id o in objs) {
        NSDictionary *d = nil;
        id media = TPMediaClasses() && [o isKindOfClass:TPMediaClasses()] ? o : nil;
        if (!media) media = [TPDownloader safeValue:o key:@"media"] ?: [TPDownloader safeValue:o key:@"postItem"];
        if (media) d = TPItemForMedia(media);
        if (!d || [d[@"failed"] boolValue]) {
            NSURL *u = [TPDownloader bestImageURLHarvestedFromObject:o];
            NSURL *v = [TPDownloader bestVideoURLHarvestedFromObject:o];
            if (v && !u) continue;
            d = u ? @{ @"video": @NO, @"urls": @[u], @"key": TPDedupeKey(u) } : nil;
        }
        [diag appendFormat:@"  %@ → %@\n", NSStringFromClass([o class]), d ? ([d[@"video"] boolValue] ? @"video" : @"photo") : @"-"];
        if (!d || [d[@"video"] boolValue] || [d[@"failed"] boolValue]) continue;
        if (d[@"key"] && [seen containsObject:d[@"key"]]) continue;
        if (d[@"key"]) [seen addObject:d[@"key"]];
        [items addObject:d];
    }
    return items;
}

// The carousel children of the post behind a lightbox page (nil for a single-media post).
static NSArray *TPLightboxCarouselChildren(UIView *host) {
    id item = [TPDownloader ivarValue:host name:@"postItem"];
    id parent = [TPDownloader safeValue:item key:@"carouselParent"];
    NSArray *children = [TPDownloader safeValue:parent key:@"carouselMedia"];
    if (![children isKindOfClass:[NSArray class]] || !children.count) children = [TPDownloader safeValue:item key:@"carouselMedia"];
    if (![children isKindOfClass:[NSArray class]] || children.count < 2) {
        // Fall back to the post the lightbox was opened for.
        UIViewController *vc = nil;
        Class lb = NSClassFromString(@"_TtC11BCNLightbox25BCNLightboxViewController");
        for (UIResponder *r = host; r; r = r.nextResponder) if (lb && [r isKindOfClass:lb]) { vc = (UIViewController *)r; break; }
        id content = vc ? [TPDownloader ivarValue:vc name:@"content"] : nil;
        uint8_t *body = TPIvarAddress(content, "body");
        for (int i = 0; body && i < 4 && (![children isKindOfClass:[NSArray class]] || children.count < 2); i++) {
            id media = TPObjectFromWord(((uintptr_t *)body)[i], TPMediaClasses());
            NSArray *c = [TPDownloader safeValue:media key:@"carouselMedia"];
            if ([c isKindOfClass:[NSArray class]] && c.count) children = c;
        }
    }
    return [children isKindOfClass:[NSArray class]] && children.count ? children : nil;
}

// IGMedia answers "video" even for photos, so go by media type and the video URL instead.
static BOOL TPChildIsVideo(id child) {
    id type = [TPDownloader safeValue:child key:@"mediaType"];
    if ([type respondsToSelector:@selector(integerValue)] && [type integerValue] == 2) return YES;
    return TPVideoURLFromMedia(child) != nil;
}

static NSArray<NSDictionary *> *TPLightboxPostVideos(UIView *host) {
    NSMutableArray *items = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    for (id child in TPLightboxCarouselChildren(host)) {
        if (!TPChildIsVideo(child)) continue;
        NSURL *u = TPVideoURLFromMedia(child) ?: [TPDownloader bestVideoURLHarvestedFromObject:child];
        NSDictionary *dash = [TPDownloader dashInfoFromObject:child];
        if (!u && !dash) continue;
        NSDictionary *d = TPVideoItem(u, dash);
        if (d[@"key"] && [seen containsObject:d[@"key"]]) continue;
        if (d[@"key"]) [seen addObject:d[@"key"]];
        [items addObject:d];
    }
    return items;
}

static NSDictionary *TPPostContextForLightbox(UIView *host) {
    NSMutableDictionary *ctx = [NSMutableDictionary dictionaryWithObject:@"post" forKey:@"kind"];
    NSString *code = TPPostCodeForLightbox(host);
    if (code) ctx[@"code"] = code;
    id item = [TPDownloader ivarValue:host name:@"postItem"];
    NSString *a = TPAuthorFromMedia([TPDownloader safeValue:item key:@"carouselParent"])
               ?: TPAuthorFromMedia([TPDownloader safeValue:item key:@"topLevelPost"]) ?: TPAuthorFromMedia(item);
    if (!a && code.length) a = [TPAuthorInfo authorForPostCode:code];
    if (a) ctx[@"author"] = a;
    if ([TPPrefs boolForKey:TPKeyDebugToast])
        [TPDownloader appendPendingReport:[NSString stringWithFormat:@"[history] lightbox code %@ · author %@\n",
                                           code ?: @"-", a ?: @"-"]];
    return ctx;
}

static NSArray<NSDictionary *> *TPLightboxPostPhotos(UIView *host) {
    NSMutableString *diag = [NSMutableString stringWithString:@"[lightbox all]\n"];
    NSArray *pages = TPLightboxPagesPhotos(host, diag);
    [TPDownloader appendPendingReport:diag];
    if (pages.count > 1) return pages;
    NSArray *children = TPLightboxCarouselChildren(host);
    if (!children.count) return nil;
    NSMutableArray *items = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    for (id child in children) {
        // IGMedia answers "video" even for photos, so go by media type and the image URL instead.
        id type = [TPDownloader safeValue:child key:@"mediaType"];
        if ([type respondsToSelector:@selector(integerValue)] && [type integerValue] == 2) continue;
        if (TPVideoURLFromMedia(child)) continue;   // video page: its image is just the cover
        NSURL *u = TPImageURLFromMedia(child) ?: [TPDownloader bestImageURLHarvestedFromObject:child];
        if (!u) continue;
        NSString *key = TPDedupeKey(u);
        if ([seen containsObject:key]) continue;
        [seen addObject:key];
        [items addObject:@{ @"video": @NO, @"urls": @[u], @"key": key }];
    }
    return items;
}

// The full-size image URL of a lightbox photo page, from its post item.
static NSURL *TPLightboxPhotoURL(UIView *host) {
    id item = [TPDownloader ivarValue:host name:@"postItem"];
    if (!item) return nil;
    return TPBestImageURLFromPhoto([TPDownloader safeValue:item key:@"photo"]) ?: TPImageURLFromMedia(item);
}

static void TPDownloadLightboxImages(UIView *host, BOOL all) {
    if (all) {
        NSArray *fromModel = TPLightboxPostPhotos(host);
        if (fromModel.count > 1) {
            NSDictionary *ctx = TPPostContextForLightbox(host);
            if ([TPPrefs boolForKey:TPKeyOriginalImage]) {
                TPUpgradeToOriginals(ctx[@"code"], fromModel, ^(NSArray<NSDictionary *> *upgraded) {
                    [TPDownloader downloadItems:upgraded context:ctx];
                });
            } else {
                [TPDownloader downloadItems:fromModel context:ctx];
            }
            return;
        }
    }
    NSMutableArray<UIImageView *> *ivs = [NSMutableArray array];
    if (all) {
        UIView *root = host;
        for (UIView *v = host.superview; v; v = v.superview) {
            if ([v isKindOfClass:[UIScrollView class]]) {
                UIScrollView *sv = (UIScrollView *)v;
                if (sv.contentSize.width > sv.bounds.size.width * 1.2) { root = sv; break; }
            }
        }
        NSMutableArray<UIImageView *> *found = [NSMutableArray array];
        TPCollectImageViews(root, found, 0);
        NSMutableSet<NSString *> *seen = [NSMutableSet set];
        for (UIImageView *iv in found) {
            NSURL *u = TPURLForImageView(iv);
            NSString *key = u ? TPDedupeKey(u) : [NSString stringWithFormat:@"%p", iv.image];
            if ([seen containsObject:key]) continue;
            [seen addObject:key];
            [ivs addObject:iv];
        }
        UIView *rootView = root;
        [ivs sortUsingComparator:^NSComparisonResult(UIImageView *a, UIImageView *b) {
            CGFloat ax = [rootView convertPoint:CGPointZero fromView:a].x, bx = [rootView convertPoint:CGPointZero fromView:b].x;
            return ax < bx ? NSOrderedAscending : (ax > bx ? NSOrderedDescending : NSOrderedSame);
        }];
    } else {
        UIImageView *iv = TPLargestImageView(host);
        if (iv) [ivs addObject:iv];
    }

    NSURL *bestOfItem = nil;
    if (!all) bestOfItem = TPLightboxPhotoURL(host);

    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    for (UIImageView *iv in ivs) {
        NSURL *u = TPURLForImageView(iv);
        if (bestOfItem && (!u || [TPDedupeKey(u) isEqualToString:TPDedupeKey(bestOfItem)])) u = bestOfItem;
        if (!u && !iv.image) continue;
        NSMutableDictionary *item = [NSMutableDictionary dictionary];
        item[@"video"] = @NO;
        item[@"urls"] = u ? @[u] : @[];
        if (u) item[@"key"] = TPDedupeKey(u);
        if (iv.image) item[@"image"] = iv.image;
        [items addObject:item];
    }
    if (!items.count && bestOfItem) [items addObject:@{ @"video": @NO, @"urls": @[bestOfItem], @"key": TPDedupeKey(bestOfItem) }];
    if (!items.count) { [TPHUD toast:TPL(@"No image found")]; return; }

    NSDictionary *ctx = TPPostContextForLightbox(host);
    if ([TPPrefs boolForKey:TPKeyOriginalImage]) {
        TPUpgradeToOriginals(ctx[@"code"], items, ^(NSArray<NSDictionary *> *upgraded) {
            [TPDownloader downloadItems:upgraded context:ctx];
        });
    } else {
        [TPDownloader downloadItems:items context:ctx];
    }
}

// The video on a lightbox video page: from the player on screen first (it knows the DASH manifest),
// then from the page's post item.
static NSDictionary *TPLightboxVideoItem(UIView *host) {
    NSURL *url = nil;
    NSDictionary *dash = nil;
    UIView *vv = TPFindView(host, TPVideoViewClass(), 30);
    if (vv) {
        id player = TPPlayerForView(vv);
        url = [TPDownloader bestURLFromVideoView:vv player:player];
        dash = [TPDownloader dashInfoFromVideoView:vv player:player];
    }
    id item = [TPDownloader ivarValue:host name:@"postItem"];
    if (!dash && item) dash = [TPDownloader dashInfoFromObject:item];
    if (!url && item) url = TPVideoURLFromMedia(item) ?: [TPDownloader bestVideoURLHarvestedFromObject:item];
    if (!url && !dash) return nil;
    return TPVideoItem(url, dash);
}

static void TPDownloadLightboxVideos(UIView *host, BOOL all) {
    NSMutableArray *items = [NSMutableArray array];
    if (all) [items addObjectsFromArray:TPLightboxPostVideos(host)];
    if (!items.count) {
        // Single-video post, or only this page's video was asked for.
        NSDictionary *d = TPLightboxVideoItem(host);
        if (d) [items addObject:d];
    }
    if (!items.count) { [TPHUD toast:TPL(@"No video found")]; return; }
    [TPDownloader downloadItems:items context:TPPostContextForLightbox(host)];
}

// Lightbox download button: lives in the top bar next to Threads' "⋯" button (outside the image)
// and follows the fade of Threads' own top controls.
static const void *kTPLBBarBtnKey = &kTPLBBarBtnKey;
static const void *kTPLBHostKey = &kTPLBHostKey;

static UIView *TPLBFindMoreButton(UIView *root, UIView *skip, BOOL wantClose);

static CGFloat TPLBSubtreeOpacity(UIView *v, int depth) {
    CALayer *l = v.layer.presentationLayer ?: v.layer;
    if (v.hidden || l.hidden) return 0;
    CGFloat own = l.opacity;
    if (depth > 5 || !v.subviews.count || own <= 0.01) return own;
    CGFloat best = 0;
    for (UIView *c in v.subviews) best = MAX(best, TPLBSubtreeOpacity(c, depth + 1));
    return own * best;
}

@interface TPLBFollower : NSObject
@property (nonatomic, weak) UIView *source;   // Threads' "⋯" (or another top control)
@property (nonatomic, weak) UIView *target;   // our button
@property (nonatomic, weak) UIView *root;
@property (nonatomic, strong) CADisplayLink *link;
@property (nonatomic) NSInteger searchSkip;
@property (nonatomic) BOOL followClose;       // video pages: Threads keeps an invisible "⋯" there
@property (nonatomic) CGPoint lastWant;       // last computed position
@property (nonatomic) NSInteger stable;       // frames the position has stayed put (shown once settled)
@end

// How far a view is drawn from where its frame says: an offset or animation Threads applies to
// some container shows up in the presentation layers but not in the frames.
static CGPoint TPLBDrawOffset(UIView *v) {
    UIWindow *w = v.window;
    if (!w) return CGPointZero;
    CALayer *pl = v.layer.presentationLayer, *wl = w.layer.presentationLayer;
    if (!pl || !wl) return CGPointZero;
    CGRect drawn = [pl convertRect:pl.bounds toLayer:wl];
    CGRect model = [v convertRect:v.bounds toView:nil];
    return CGPointMake(CGRectGetMidX(drawn) - CGRectGetMidX(model), CGRectGetMidY(drawn) - CGRectGetMidY(model));
}

static BOOL TPLBDesiredCenter(UIView *src, BOOL isClose, UIView *b, UIView *root, CGPoint *out);

// Any position/size/transform animation on the source or its ancestors (lightbox open/close).
static BOOL TPLBChainAnimating(UIView *v) {
    for (int i = 0; v && i < 20; v = v.superview, i++) {
        for (NSString *k in v.layer.animationKeys) {
            NSString *l = k.lowercaseString;
            if ([l containsString:@"position"] || [l containsString:@"bounds"] || [l containsString:@"transform"] || [l containsString:@"frame"]) return YES;
        }
    }
    return NO;
}

@implementation TPLBFollower
- (void)start {
    if (self.link) return;
    self.link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick)];
    self.link.preferredFramesPerSecond = 60;
    [self.link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}
- (void)tick {
    UIView *t = self.target, *s = self.source, *r = self.root;
    if (!t || !t.window) { [self.link invalidate]; self.link = nil; return; }
    // When the top controls hide, Threads may remove (or rebuild) them; look again, and stay hidden
    // while there's nothing to follow.
    if (!s || !s.window) {
        if (self.searchSkip-- > 0) { if (t.alpha > 0) t.alpha = 0; return; }
        self.searchSkip = 12;  // look ~5 times a second while hidden
        self.stable = 0;
        s = TPLBFindMoreButton(r, t, self.followClose);
        self.source = s;
        if (!s) { if (t.alpha > 0) t.alpha = 0; return; }
    }
    // Threads fades its top controls with layer animations, sometimes on an inner view of the
    // button rather than the button itself, so read what's on screen: the presentation-layer
    // opacity between the button and the container we share, times the most visible path down
    // through the button's own subviews. (The shared container's own fade applies to us already.)
    CGFloat a = s.window ? 1 : 0;
    for (UIView *v = s.superview; v && a > 0 && v != t.superview; v = v.superview) {
        CALayer *l = v.layer.presentationLayer ?: v.layer;
        a *= (v.hidden || l.hidden) ? 0 : l.opacity;
        if (v == r) break;
    }
    a *= TPLBSubtreeOpacity(s, 0);

    // Recompute where we belong from the source's current geometry every frame, so a top bar that
    // moves or settles after we were placed is followed (nothing is cached or accumulated).
    CGPoint c;
    BOOL ok = TPLBDesiredCenter(s, self.followClose, t, r, &c);
    if (ok) {
        if (fabs(c.x - self.lastWant.x) > 0.5 || fabs(c.y - self.lastWant.y) > 0.5) { self.stable = 0; self.lastWant = c; }
        else self.stable++;
        if (fabs(c.x - t.center.x) > 0.25 || fabs(c.y - t.center.y) > 0.25) t.center = c;
    } else self.stable = 0;
    // Threads' top bar can still be moving into place right after the lightbox opens (or while it
    // closes). Stay invisible until the position has held for ~0.15 s and nothing up the source's
    // chain is animating, then fade in over ~0.15 s. Avoids ever showing a misplaced button.
    if (TPLBChainAnimating(s)) self.stable = MIN(self.stable, 0);
    const NSInteger settle = 9, fade = 9;
    CGFloat k = self.stable < settle ? 0 : MIN(1.0, (CGFloat)(self.stable - settle + 1) / fade);
    a *= k;
    if (fabs(t.alpha - a) > 0.01) t.alpha = a;
}
@end
static const void *kTPLBFollowerKey = &kTPLBFollowerKey;

// Small tappable views in the top band of the lightbox (✕, ⋯), in root coordinates.
static void TPLBCollectTop(UIView *v, UIView *root, CGFloat band, UIView *skip, int depth, NSMutableArray *out) {
    if (depth > 8 || v.hidden || v == skip) return;
    CGRect r = [v convertRect:v.bounds toView:root];
    if (r.origin.y > band) return;
    BOOL small = r.size.width >= 20 && r.size.width <= 72 && r.size.height >= 20 && r.size.height <= 72;
    if (small && ([v isKindOfClass:[UIControl class]] || v.gestureRecognizers.count)) {
        [out addObject:v];
        return;
    }
    for (UIView *s in v.subviews) TPLBCollectTop(s, root, band, skip, depth + 1, out);
}

// Threads' "✕" (leftmost top control below the status bar), or the rightmost control on its row
// (the "⋯"), falling back to the "✕".
static UIView *TPLBFindMoreButton(UIView *root, UIView *skip, BOOL wantClose) {
    if (!root) return nil;
    CGFloat safeTop = root.safeAreaInsets.top, half = root.bounds.size.width / 2;
    NSMutableArray<UIView *> *top = [NSMutableArray array];
    TPLBCollectTop(root, root, safeTop + 90, skip, 0, top);
    UIView *close = nil, *more = nil;
    CGRect closeR = CGRectNull, moreR = CGRectNull;
    for (UIView *v in top) {
        CGRect r = [v convertRect:v.bounds toView:root];
        if (r.origin.y < safeTop - 4) continue;
        if (CGRectGetMidX(r) < half && (!close || r.origin.x < closeR.origin.x)) { close = v; closeR = r; }
    }
    if (wantClose) return close;
    for (UIView *v in top) {
        CGRect r = [v convertRect:v.bounds toView:root];
        if (r.origin.y < safeTop - 4 || CGRectGetMidX(r) < half) continue;
        if (close && fabs(CGRectGetMidY(r) - CGRectGetMidY(closeR)) > 10) continue;
        if (!more || CGRectGetMaxX(r) > CGRectGetMaxX(moreR)) { more = v; moreR = r; }
    }
    return more ?: close;
}

// The drawn circle inside one of Threads' top buttons (its tap area can be larger and offset).
static CGRect TPLBVisualFrame(UIView *v, UIView *root, int depth) {
    if (!v || v.hidden || depth > 6) return CGRectNull;
    CGRect r = [v convertRect:v.bounds toView:root];
    CGFloat w = r.size.width, h = r.size.height;
    BOOL roundish = w >= 22 && w <= 48 && fabs(w - h) <= 3 &&
                    (v.layer.cornerRadius >= w / 2 - 2 || v.layer.mask || [v isKindOfClass:[UIVisualEffectView class]] || v.backgroundColor);
    for (UIView *s in v.subviews) {
        CGRect inner = TPLBVisualFrame(s, root, depth + 1);
        if (!CGRectIsNull(inner)) return inner;
    }
    return roundish ? r : CGRectNull;
}

// The "⋯" glyph itself: Threads centres its icons in their circles, so the glyph's centre is the
// most reliable row line (a background view can be taller or shifted by its shadow inset).
static CGRect TPLBGlyphFrame(UIView *v, UIView *root, int depth) {
    if (!v || v.hidden || v.alpha < 0.01 || depth > 8) return CGRectNull;
    BOOL glyph = ([v isKindOfClass:[UIImageView class]] && ((UIImageView *)v).image) ||
                 ([v isKindOfClass:[UILabel class]] && ((UILabel *)v).text.length);
    if (glyph) {
        CGRect r = [v convertRect:v.bounds toView:root];
        if (r.size.width > 0 && r.size.width <= 30 && r.size.height <= 30) return r;
    }
    for (UIView *s in v.subviews) {
        CGRect r = TPLBGlyphFrame(s, root, depth + 1);
        if (!CGRectIsNull(r)) return r;
    }
    return CGRectNull;
}

static UIViewController *TPLightboxController(UIView *v) {
    static Class lb;
    if (!lb) lb = NSClassFromString(@"_TtC11BCNLightbox25BCNLightboxViewController");
    for (UIResponder *r = v; r; r = r.nextResponder) if (lb && [r isKindOfClass:lb]) return (UIViewController *)r;
    return nil;
}

static BOOL TPCellIsCentered(UIView *cell) {
    UIWindow *w = cell.window;
    if (!w) return NO;
    CGRect r = [cell convertRect:cell.bounds toView:w];
    return CGRectContainsPoint(r, CGPointMake(CGRectGetMidX(w.bounds), CGRectGetMidY(w.bounds)));
}

static const void *kTPLBMenusKey = &kTPLBMenusKey;

// Where our button's center belongs, in its superview's coordinates: 10 pt left of Threads' "⋯"
// (or, on video pages, mirroring the "✕"), at the position the source is actually drawn.
static BOOL TPLBDesiredCenter(UIView *src, BOOL isClose, UIView *b, UIView *root, CGPoint *out) {
    UIView *sv = b.superview;
    if (!src || !src.window || !sv || !sv.window || !root) return NO;
    CGFloat d = b.bounds.size.width;
    CGRect mr = [src convertRect:src.bounds toView:root];
    CGPoint p;
    if (!isClose) {
        CGRect vis = TPLBVisualFrame(src, root, 0), glyph = TPLBGlyphFrame(src, root, 0);
        CGFloat cy = !CGRectIsNull(glyph) ? CGRectGetMidY(glyph) : CGRectIsNull(vis) ? CGRectGetMidY(mr) : CGRectGetMidY(vis);
        CGFloat left = CGRectIsNull(vis) ? mr.origin.x : vis.origin.x;
        p = CGPointMake(left - 10 - d / 2, cy);
    } else {
        p = CGPointMake(root.bounds.size.width - CGRectGetMidX(mr), CGRectGetMidY(mr));
    }
    CGPoint win = [root convertPoint:p toView:nil];
    CGPoint so = TPLBDrawOffset(src), po = TPLBDrawOffset(sv);
    win.x += so.x - po.x; win.y += so.y - po.y;
    CGPoint c = [sv convertPoint:win fromView:nil];
    if (!isfinite(c.x) || !isfinite(c.y)) return NO;
    *out = c;
    return YES;
}

// Long-press menu for the page on screen: this item first, then "all images" / "all videos" for
// whatever the post actually contains.
static void TPLBUpdateMenu(UIButton *b, UIView *host, BOOL isVideo) {
    NSArray *menus = objc_getAssociatedObject(b, kTPLBMenusKey);
    if (menus.count != 2) return;
    NSArray *photo = menus[0], *video = menus[1];
    NSArray *children = TPLightboxCarouselChildren(host);
    BOOL hasVideo = isVideo, hasPhoto = !isVideo;
    for (id c in children) { if (TPChildIsVideo(c)) hasVideo = YES; else hasPhoto = YES; }
    NSMutableArray *items = [NSMutableArray arrayWithObject:isVideo ? video[0] : photo[0]];
    if (children.count > 1) {
        if (isVideo) { [items addObject:video[1]]; if (hasPhoto) [items addObject:photo[1]]; }
        else         { [items addObject:photo[1]]; if (hasVideo) [items addObject:video[1]]; }
    }
    [items addObject:TPManagerMenuItem()];
    [TPUI setMenuItems:items forButton:b];
}

// Nearest view containing both of Threads' top buttons (the top bar), within the lightbox root.
static UIView *TPLBCommonAncestor(UIView *a, UIView *b, UIView *root) {
    UIView *start = a ?: b;
    if (!start) return root;
    for (UIView *v = start.superview; v; v = v.superview) {
        if (v == root) return root;
        if ((!a || [a isDescendantOfView:v]) && (!b || [b isDescendantOfView:v]) && v.bounds.size.width >= root.bounds.size.width * 0.8)
            return v;
    }
    return root;
}

static void TPEnsureLightboxButton(UIView *host) {
    UIViewController *vc = TPLightboxController(host);
    UIView *root = vc.view;
    if (!root || !host.window) return;
    UIButton *b = objc_getAssociatedObject(vc, kTPLBBarBtnKey);
    BOOL enabled = [TPPrefs boolForKey:TPKeyShowDownloadBtn];
    BOOL isPhoto = [host isKindOfClass:objc_getClass("_TtC11BCNLightbox20BCNLightboxPhotoCell")];
    BOOL isVideo = [host isKindOfClass:objc_getClass("_TtC11BCNLightbox20BCNLightboxVideoCell")];
    if (!TPCellIsCentered(host)) return;   // only the page on screen decides
    // A photo page counts if its data has an image URL, even when the picture is tiny or still
    // loading; the on-screen image view is only a fallback.
    if (!enabled || (!isPhoto && !isVideo) || (isPhoto && !TPLightboxPhotoURL(host) && !TPLargestImageView(host))) { b.hidden = YES; return; }

    // Threads' "✕", and the "⋯" on its row. Video pages have no visible "⋯" (Threads keeps one
    // there at alpha 0): sit in its place and follow the "✕" instead.
    CGFloat safeTop = root.safeAreaInsets.top;
    UIView *close = TPLBFindMoreButton(root, b, YES);
    UIView *more = isVideo ? nil : TPLBFindMoreButton(root, b, NO);
    if (more == close) more = nil;

    // Fixed size: resizing the button after creation leaves its inner circle at the old size.
    const CGFloat d = 32;
    if (!b) {
        __weak UIViewController *wvc = vc;
        UIView *(^current)(void) = ^UIView *{ return wvc ? ((TPWeakBox *)objc_getAssociatedObject(wvc, kTPLBHostKey)).object : nil; };
        TPMenuItem *one = [TPMenuItem itemWithKey:@"Download This Image" symbol:@"photo"
                                             handler:^{ UIView *h = current(); if (h) TPDownloadLightboxImages(h, NO); }];
        TPMenuItem *all = [TPMenuItem itemWithKey:@"Download All Images in Post" symbol:@"photo.on.rectangle.angled"
                                             handler:^{ UIView *h = current(); if (h) TPDownloadLightboxImages(h, YES); }];
        TPMenuItem *oneV = [TPMenuItem itemWithKey:@"Download This Video" symbol:@"video"
                                              handler:^{ UIView *h = current(); if (h) TPDownloadLightboxVideos(h, NO); }];
        TPMenuItem *allV = [TPMenuItem itemWithKey:@"Download All Videos in Post" symbol:@"play.rectangle.on.rectangle"
                                              handler:^{ UIView *h = current(); if (h) TPDownloadLightboxVideos(h, YES); }];
        b = [TPUI circleButtonWithSymbol:@"arrow.down.to.line" diameter:d onTap:^{
            UIView *h = current();
            if (!h) return;
            if ([h isKindOfClass:objc_getClass("_TtC11BCNLightbox20BCNLightboxVideoCell")]) TPDownloadLightboxVideos(h, NO);
            else TPDownloadLightboxImages(h, NO);
        } menuItems:@[one, all, TPManagerMenuItem()]];
        objc_setAssociatedObject(b, kTPLBMenusKey, @[@[one, all], @[oneV, allV]], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(vc, kTPLBBarBtnKey, b, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        b.alpha = 0;   // the follower fades it in once the top bar has settled
    }
    TPWeakBox *hostBox = objc_getAssociatedObject(vc, kTPLBHostKey);
    if (!hostBox) { hostBox = [TPWeakBox new]; objc_setAssociatedObject(vc, kTPLBHostKey, hostBox, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
    if (hostBox.object != host) TPLBUpdateMenu(b, host, isVideo);
    hostBox.object = host;

    // Live in the same container as Threads' "✕" and "⋯" so we share its fades and offsets.
    UIView *container = TPLBCommonAncestor(close, more, root);
    BOOL fresh = b.hidden || b.superview != container;
    if (b.superview != container) [container addSubview:b];
    TPLBFollower *f = objc_getAssociatedObject(b, kTPLBFollowerKey);
    if (!f) { f = [TPLBFollower new]; f.target = b; objc_setAssociatedObject(b, kTPLBFollowerKey, f, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
    if (fresh) { f.stable = 0; b.alpha = 0; }
    b.bounds = CGRectMake(0, 0, d, d);
    // Next to the "⋯", or in its place on video pages (mirroring the "✕"). Without either, leave
    // room for a "⋯" under the status bar.
    CGPoint c;
    UIView *ref = more ?: close;
    if (!ref || !TPLBDesiredCenter(ref, !more, b, root, &c)) {
        CGRect fr = CGRectMake(root.bounds.size.width - 16 - d - 10 - 36, safeTop + 8, d, d);
        c = [root convertPoint:CGPointMake(CGRectGetMidX(fr), CGRectGetMidY(fr)) toView:container];
    }
    b.center = c;
    b.hidden = NO;
    if (container.subviews.lastObject != b) [container bringSubviewToFront:b];

    f.root = root;
    BOOL followClose = isVideo || !more;
    if (f.followClose != followClose) { f.followClose = followClose; f.source = nil; }
    f.source = more ?: close;
    [f start];
}

%group Images

%hook _TtC16BCNFeedMediaCell16BCNFeedMediaCell
- (void)layoutSubviews { %orig; TPEnsureBatchButton((UIView *)self); }
- (void)didMoveToWindow { %orig; TPEnsureBatchButton((UIView *)self); }
%end

%hook _TtC11BCNLightbox20BCNLightboxPhotoCell
- (void)layoutSubviews { %orig; TPEnsureLightboxButton((UIView *)self); }
%end

// Video and other pages hide the image button while they're on screen.
%hook _TtC11BCNLightbox15BCNLightboxCell
- (void)layoutSubviews { %orig; TPEnsureLightboxButton((UIView *)self); }
%end

%end

// Default playback speed. Threads resets the rate to 1.0 when a long-press 2x ends;
// that reset is redirected to the chosen speed.
static float TPSpeedForIndex(NSInteger i) {
    static const float table[] = {1.0f, 1.25f, 1.5f, 2.0f};
    return (i >= 0 && i <= 3) ? table[i] : 1.0f;
}

static const void *kTPPlayerInitKey = &kTPPlayerInitKey;

static BOOL gTPApplyingDefault;       // ThreadsPulse is applying the default speed itself

// Disable Autoplay.
// Threads prepares every video on screen and starts only the one in the middle (startPlaybackWith:,
// reason 1). With the setting on, a feed video stays prepared, a state Threads already has for the
// others: a tap opens it in full screen, where it plays as usual. It must not be started in secret and
// paused instead: on Threads 460 such a video stayed black in full screen.
static const void *kTPUserStartedKey = &kTPUserStartedKey;   // on a player: let through once, until it's stopped or scrolled away
static const void *kTPBlockedKey = &kTPBlockedKey;            // on a video view: Threads wants it playing now
static const void *kTPTouchStartKey  = &kTPTouchStartKey;

static BOOL TPVideoHeldBack(UIView *video) {
    if (![TPPrefs boolForKey:TPKeyNoAutoplay] || !TPInsideFeedMediaCell(video)) return NO;
    id player = TPInnerPlayer([TPDownloader ivarValue:video name:@"videoPlayer"]);
    if (!player) return YES;
    if (objc_getAssociatedObject(player, kTPUserStartedKey)) return NO;
    return !([player respondsToSelector:@selector(isPlaying)] && [player isPlaying]);
}

// Threads only pauses a video that leaves the screen and gives the same player back when it returns, so
// the player has to be tapped again once its post was scrolled. A video that is merely covered (by full
// screen, a sheet or another page) stays where it is in its list and goes on playing afterwards.
static void TPForgetStartIfScrolledAway(UIView *video) {
    id player = TPInnerPlayer([TPDownloader ivarValue:video name:@"videoPlayer"]);
    if (!player || !objc_getAssociatedObject(player, kTPUserStartedKey) || !TPInsideFeedMediaCell(video)) return;
    UIScrollView *list = nil;
    BOOL moving = NO;
    for (UIView *v = video.superview; v; v = v.superview) {
        if (![v isKindOfClass:[UIScrollView class]]) continue;
        list = (UIScrollView *)v;
        moving = moving || list.isDragging || list.isDecelerating;
    }
    // Without a list, its cell was taken out of it.
    BOOL away = list ? moving || !CGRectIntersectsRect([video convertRect:video.bounds toView:list], list.bounds) : !video.window;
    if (away) objc_setAssociatedObject(player, kTPUserStartedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void TPAutoplayTurnedOn(void);

// The videos showing the play button.
static NSHashTable<UIView *> *TPPlayButtonVideos(void) {
    static NSHashTable *table;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        table = [NSHashTable weakObjectsHashTable];
        [NSNotificationCenter.defaultCenter addObserverForName:TPPrefsDidChangeNotification object:nil queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(NSNotification *n) {
            if ([n.userInfo[@"key"] isEqualToString:TPKeyNoAutoplay]) TPAutoplayTurnedOn();
        }];
    });
    return table;
}

// The view around a video that holds Threads' play button and sound icon; v is inside it.
static UIView *TPVideoHost(UIView *v) {
    static Class cls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cls = NSClassFromString(@"_TtC8BCNVideo12BCNVideoView"); });
    while (v && !(cls && [v isKindOfClass:cls])) v = v.superview;
    return v;
}

static UIView *TPSoundIcon(UIView *host) {
    UIView *icon = [TPDownloader ivarValue:host name:@"$__lazy_storage_$_audioToggleButton"];
    return [icon isKindOfClass:[UIView class]] ? icon : nil;
}

static BOOL TPSwiftFlag(id obj, const char *name) {
    uint8_t *p = TPIvarAddress(obj, name);
    return p && *p == 1;
}

// Threads shows its sound icon only when a video starts playing. A held video gets it right away, on the
// same conditions: the video has sound, and the icon is wanted where the video is. Its picture already
// follows whether the sound is on.
static void TPShowSoundIcon(UIView *video) {
    UIView *host = TPVideoHost(video), *icon = TPSoundIcon(host);
    if (!icon.hidden || !TPSwiftFlag(host, "audioToggleEnabled") || TPSwiftFlag(host, "forceHidesAudioToggleButton")
        || TPSwiftFlag(host, "showsPlaybackControls")) return;
    NSNumber *sound = [video respondsToSelector:@selector(isAudioAvailableNumber)] ? [(id)video isAudioAvailableNumber] : nil;
    if (sound.boolValue || [TPDownloader ivarValue:host name:@"soundtrack"]) icon.hidden = NO;
}

// Whether a video has sound may be known only once its player is ready.
static void TPShowSoundIconIfHeld(UIView *video) {
    if ([TPPlayButtonVideos() containsObject:video]) TPShowSoundIcon(video);
}

// Threads' own play button, which it shows itself where a video may not start by itself.
static void TPShowPlayButton(UIView *video, BOOL show) {
    if (!video || (!show && ![TPPlayButtonVideos() containsObject:video])) return;
    id button = [TPDownloader ivarValue:TPVideoHost(video) name:@"$__lazy_storage_$_lazyPlayButton"];
    SEL sel = show ? @selector(show) : @selector(hide);
    if ([button respondsToSelector:sel]) ((void (*)(id, SEL))objc_msgSend)(button, sel);
    if (show) [TPPlayButtonVideos() addObject:video]; else [TPPlayButtonVideos() removeObject:video];
    if (show) TPShowSoundIcon(video);
}

// A video can come back from full screen already playing, without being started again.
static void TPHidePlayButtonIfPlaying(UIView *video, id player) {
    if (![TPPlayButtonVideos() containsObject:video]) return;
    id inner = TPInnerPlayer(player);
    if ([inner respondsToSelector:@selector(isPlaying)] && [inner isPlaying]) TPShowPlayButton(video, NO);
}

// Disable Autoplay was turned off: the video Threads wanted to play starts, once Settings is closed (its
// sheet leaves the feed on screen behind it).
static void TPAutoplayTurnedOn(void) {
    static BOOL waiting;
    if (waiting || [TPPrefs boolForKey:TPKeyNoAutoplay]) return;
    NSArray<UIView *> *videos = TPPlayButtonVideos().allObjects;
    if (!videos.count) return;
    UIWindow *win = TPKeyWindow();
    if (!win || win.rootViewController.presentedViewController) {
        waiting = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            waiting = NO;
            TPAutoplayTurnedOn();
        });
        return;
    }
    // Only the one nearest the middle of the screen: Threads plays one at a time.
    UIView *nearest = nil;
    CGFloat best = CGFLOAT_MAX;
    for (UIView *video in videos) {
        TPShowPlayButton(video, NO);
        if (!video.window || !objc_getAssociatedObject(video, kTPBlockedKey)) continue;
        CGRect r = [video convertRect:video.bounds toView:nil], screen = video.window.bounds;
        if (!CGRectIntersectsRect(r, screen)) continue;
        CGFloat d = hypot(CGRectGetMidX(r) - CGRectGetMidX(screen), CGRectGetMidY(r) - CGRectGetMidY(screen));
        if (d < best) { best = d; nearest = video; }
    }
    [(id)nearest startPlaybackWith:1];
}

// The feed videos that were let through while Disable Autoplay is on.
static NSHashTable<UIView *> *TPStartedVideos(void) {
    static NSHashTable *table;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ table = [NSHashTable weakObjectsHashTable]; });
    return table;
}

// Threads plays one feed video at a time but doesn't choose this one, so the one playing is paused here.
static void TPPlayInPlace(UIView *video) {
    for (UIView *other in TPStartedVideos().allObjects) {
        id player = other == video ? nil : TPInnerPlayer([TPDownloader ivarValue:other name:@"videoPlayer"]);
        if (![player respondsToSelector:@selector(isPlaying)] || ![player isPlaying] || !TPInsideFeedMediaCell(other)) continue;
        [(id)other pausePlaybackWith:3];
        objc_setAssociatedObject(player, kTPUserStartedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        TPShowPlayButton(other, YES);
    }
    [(id)video startPlaybackWith:2];
}

// A tap opens the video in full screen; that is Threads' own doing. If nothing opened, it plays in
// place. Not after a double tap (a like). A tap on the sound icon opens nothing, so it plays at once.
static __weak UIView *gTPTappedVideo;
static CFAbsoluteTime gTPVideoTapAt;

static void TPVideoTapped(UITouch *t) {
    static NSUInteger serial;
    NSUInteger mine = ++serial;
    Class vcls = TPVideoViewClass(), cellCls = TPFeedMediaCellClass();
    if (t.tapCount > 1 || !vcls || !cellCls) return;
    UIView *cell = t.view;
    while (cell && ![cell isKindOfClass:cellCls]) cell = cell.superview;
    UIView *host = TPVideoHost(t.view), *icon = TPSoundIcon(host);
    BOOL onIcon = cell && icon && [t.view isDescendantOfView:icon];
    // A post can hold several videos: prefer the tapped video's own BCNVideoView host.
    UIView *video = cell ? TPFindView(host ?: cell, vcls, 30) : nil;
    if (!video || ![TPPlayButtonVideos() containsObject:video]) return;
    if (onIcon) {
        __weak UIView *weakVideo = video;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            UIView *v = weakVideo;
            if (v.window && [TPPlayButtonVideos() containsObject:v]) TPPlayInPlace(v);
        });
        return;
    }
    gTPTappedVideo = video;
    gTPVideoTapAt = CFAbsoluteTimeGetCurrent();
    UIViewController *top = TPTopViewController();
    CGPoint p = [t locationInView:nil];
    __weak UIView *weakCell = cell, *weakVideo = video;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIView *c = weakCell, *v = weakVideo;
        if (mine != serial || !c || !v.window || ![TPPlayButtonVideos() containsObject:v] || TPTopViewController() != top) return;
        if ([[v.window hitTest:p withEvent:nil] isDescendantOfView:c]) TPPlayInPlace(v);
    });
}

%group VideoSettings

// Show Video Time: "0:12 / 1:30" (or the chosen style) above the progress bar of Threads' video controls
// (BCNVideoControlsView). Threads keeps its own elapsed / remaining labels for scrubbing; ours is
// shown only while those aren't, and follows the progress Threads sets on every frame.
static const void *kTPVideoTimeKey = &kTPVideoTimeKey;
static NSString *TPClock(double s) {
    if (!(s >= 0) || isinf(s)) s = 0;
    long t = lround(floor(s));
    return t >= 3600 ? [NSString stringWithFormat:@"%ld:%02ld:%02ld", t / 3600, (t / 60) % 60, t % 60]
                     : [NSString stringWithFormat:@"%ld:%02ld", t / 60, t % 60];
}
static BOOL TPLabelShowing(id v) {
    if (![v isKindOfClass:[UILabel class]]) return NO;
    UILabel *l = v;
    return !l.hidden && l.alpha > 0.05 && l.text.length && l.bounds.size.width > 1;
}
static const void *kTPVideoTimeRightKey = &kTPVideoTimeRightKey;
static UILabel *TPVideoTimeLabel(UIView *controls, const void *key) {
    UILabel *label = objc_getAssociatedObject(controls, key);
    if (!label) {
        label = [UILabel new];
        label.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold];
        label.textColor = UIColor.whiteColor;
        label.layer.shadowColor = UIColor.blackColor.CGColor;
        label.layer.shadowOpacity = 0.6;
        label.layer.shadowRadius = 2;
        label.layer.shadowOffset = CGSizeZero;
        label.userInteractionEnabled = NO;
        objc_setAssociatedObject(controls, key, label, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (label.superview != controls) [controls addSubview:label];
    return label;
}
static void TPPlaceVideoTime(UILabel *label, NSString *text, CGRect bar, BOOL right) {
    label.text = text;
    [label sizeToFit];
    CGSize ls = label.bounds.size;
    label.frame = CGRectMake(right ? CGRectGetMaxX(bar) - ls.width : CGRectGetMinX(bar), CGRectGetMinY(bar) - ls.height - 4, ls.width, ls.height);
    label.hidden = NO;
}
static void TPUpdateVideoTime(UIView *controls) {
    UILabel *left = objc_getAssociatedObject(controls, kTPVideoTimeKey);
    UILabel *right = objc_getAssociatedObject(controls, kTPVideoTimeRightKey);
    // Off by default: nothing is read from the controls then.
    if (![TPPrefs boolForKey:TPKeyShowVideoTime]) { left.hidden = YES; right.hidden = YES; return; }
    // Swift properties, read safely in case a Threads update renames them.
    double total = [[TPDownloader safeValue:controls key:@"totalDuration"] doubleValue];
    BOOL on = total > 0;
    BOOL threadsShowing = TPLabelShowing([TPDownloader ivarValue:controls name:@"timeElapsedLabel"])
                       || TPLabelShowing([TPDownloader ivarValue:controls name:@"timeRemainingLabel"]);
    UIView *scrubber = [TPDownloader ivarValue:controls name:@"scrubberView"];
    if (!on || threadsShowing || ![scrubber isKindOfClass:[UIView class]] || scrubber.bounds.size.width < 20) {
        left.hidden = YES; right.hidden = YES; return;
    }
    double progress = [[TPDownloader safeValue:controls key:@"progress"] doubleValue];
    double elapsed = MAX(0, MIN(1, progress)) * total;
    CGRect bar = [controls convertRect:scrubber.bounds fromView:scrubber];
    NSString *both = [NSString stringWithFormat:@"%@ / %@", TPClock(elapsed), TPClock(total)];
    switch ([TPPrefs integerForKey:TPKeyVideoTimeStyle]) {
        case 1:   // right: 0:12 / 1:30
            left.hidden = YES;
            TPPlaceVideoTime(TPVideoTimeLabel(controls, kTPVideoTimeRightKey), both, bar, YES);
            break;
        case 2:   // remaining, right: -1:18
            left.hidden = YES;
            TPPlaceVideoTime(TPVideoTimeLabel(controls, kTPVideoTimeRightKey),
                             [@"-" stringByAppendingString:TPClock(total - elapsed)], bar, YES);
            break;
        case 3:   // split: 0:12 ... 1:30
            TPPlaceVideoTime(TPVideoTimeLabel(controls, kTPVideoTimeKey), TPClock(elapsed), bar, NO);
            TPPlaceVideoTime(TPVideoTimeLabel(controls, kTPVideoTimeRightKey), TPClock(total), bar, YES);
            break;
        default:  // left: 0:12 / 1:30
            right.hidden = YES;
            TPPlaceVideoTime(TPVideoTimeLabel(controls, kTPVideoTimeKey), both, bar, NO);
            break;
    }
}

// Swift sets the progress directly (not through the ObjC setter), so a timer reads it four times a
// second while the controls are on screen.
static const void *kTPVideoTimerKey = &kTPVideoTimerKey;
static void TPVideoTimeTimer(UIView *controls) {
    NSTimer *old = objc_getAssociatedObject(controls, kTPVideoTimerKey);
    if (!controls.window || ![TPPrefs boolForKey:TPKeyShowVideoTime]) {
        [old invalidate];
        objc_setAssociatedObject(controls, kTPVideoTimerKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    if (old.isValid) return;
    __weak UIView *weak = controls;
    NSTimer *t = [NSTimer timerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *timer) {
        UIView *c = weak;
        if (!c || !c.window) { [timer invalidate]; return; }
        TPUpdateVideoTime(c);
    }];
    [NSRunLoop.mainRunLoop addTimer:t forMode:NSRunLoopCommonModes];
    objc_setAssociatedObject(controls, kTPVideoTimerKey, t, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

%hook _TtC20BCNVideoControlsView20BCNVideoControlsView
- (void)didMoveToWindow { %orig; TPVideoTimeTimer((UIView *)self); TPUpdateVideoTime((UIView *)self); }
- (void)layoutSubviews { %orig; TPVideoTimeTimer((UIView *)self); TPUpdateVideoTime((UIView *)self); }
%end

%hook IGFNFVideoPlayer

// Returns a value since Threads 458.
- (long long)playWithReason:(long long)reason callsiteContext:(id)context {
    if ([TPPrefs boolForKey:TPKeyNoAutoplay])
        objc_setAssociatedObject(self, kTPUserStartedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (!objc_getAssociatedObject(self, kTPPlayerInitKey)) {
        objc_setAssociatedObject(self, kTPPlayerInitKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        float sp = TPSpeedForIndex([TPPrefs integerForKey:TPKeyPlaySpeed]);
        if (sp != 1.0f) { gTPApplyingDefault = YES; [(id)self setPlaybackSpeed:sp]; gTPApplyingDefault = NO; }
    }
    return %orig;
}

- (void)stopWithReason:(long long)reason callsiteContext:(id)context {
    objc_setAssociatedObject(self, kTPUserStartedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    %orig;
}

// Long-press 2x (and locking it) is Threads' own. Its release asks for 1x; with a default speed
// set, go back to that speed instead.
- (void)setPlaybackSpeed:(float)speed {
    float def = TPSpeedForIndex([TPPrefs integerForKey:TPKeyPlaySpeed]);
    if (!gTPApplyingDefault && def != 1.0f && speed == 1.0f) speed = def;
    %orig(speed);
}

%end

%hook _TtC11IGVideoView11IGVideoView

- (void)startPlaybackWith:(long long)reason {
    UIView *video = (UIView *)self;
    if (reason == 1 && TPVideoHeldBack(video)) {
        [(id)self preparePlayback];
        // A video coming back from full screen may get its player only now, and then goes on playing.
        if (TPVideoHeldBack(video)) {
            objc_setAssociatedObject(self, kTPBlockedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            TPDebug([NSString stringWithFormat:@"%@ (%lld)", TPL(@"Autoplay blocked"), reason]);
            return;
        }
    }
    if ([TPPrefs boolForKey:TPKeyNoAutoplay]) {
        BOOL inFeed = TPInsideFeedMediaCell(video);
        if (inFeed) [TPStartedVideos() addObject:video];
        TPDebug([NSString stringWithFormat:@"%@ (%lld, %@)", TPL(@"Playback allowed"), reason, inFeed ? @"feed" : @"not feed"]);
        // Opened in full screen: it goes on playing in the feed afterwards, so its button goes now.
        if (!inFeed && CFAbsoluteTimeGetCurrent() - gTPVideoTapAt < 2) TPShowPlayButton(gTPTappedVideo, NO);
    }
    TPShowPlayButton(video, NO);
    %orig;
}

- (void)preparePlayback {
    %orig;
    if (TPVideoHeldBack((UIView *)self)) TPShowPlayButton((UIView *)self, YES);
}

- (void)pausePlaybackWith:(long long)reason {
    objc_setAssociatedObject(self, kTPBlockedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    TPForgetStartIfScrolledAway((UIView *)self);
    %orig;
}

- (void)stopPlaybackWith:(long long)reason {
    objc_setAssociatedObject(self, kTPBlockedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    TPForgetStartIfScrolledAway((UIView *)self);
    %orig;
}

%end

// Disable Music Autoplay: music attached to posts plays through IGAudioPlayer or
// IGStatelessAudioPlayer. A start is let through only right after a tap on the music (or once the
// user has started that player); scrolling a post into view no longer starts it. Tapping the
// speaker icon turns the sound on through setAudioEnabled:, so that also starts a held player.
static const void *kTPMusicUserKey = &kTPMusicUserKey;
static const void *kTPMusicHeldKey = &kTPMusicHeldKey;
static CFAbsoluteTime gTPLastMusicTapAt = 0;

// Post music views are BCNFeedMusic… (the speaker icon sits inside them); audio posts are
// BCNFeedAudioAttachment…. Generic "Audio"/"Mute" names would also match a video's speaker button.
static BOOL TPIsMusicClassName(NSString *n) {
    return [n containsString:@"Music"] || [n containsString:@"AudioAttachment"];
}

// A tap on a post's music row or card, or its speaker icon.
static BOOL TPTouchIsOnMusic(UITouch *t) {
    int depth = 0;
    for (UIView *v = t.view; v && depth < 16; v = v.superview, depth++) {
        if (TPIsMusicClassName(NSStringFromClass(v.class))) return YES;
        if ([v isKindOfClass:[UICollectionViewCell class]]) break;
    }
    return NO;
}

static BOOL TPMusicMayStart(id player, long long reason) {
    if (![TPPrefs boolForKey:TPKeyNoMusicAutoplay] || objc_getAssociatedObject(player, kTPMusicUserKey)) return YES;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    BOOL tapped = now - gTPLastMusicTapAt < 1.5;
    if (!tapped) {
        // Keep the start reason: a held player is started later with the same (valid) reason.
        objc_setAssociatedObject(player, kTPMusicHeldKey, @(reason), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        TPDebug([NSString stringWithFormat:@"%@ (%lld)", TPL(@"Music autoplay blocked"), reason]);
        return NO;
    }
    objc_setAssociatedObject(player, kTPMusicUserKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(player, kTPMusicHeldKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return YES;
}

static BOOL TPMusicAudioEnabled(id player) {
    return [player respondsToSelector:@selector(isAudioEnabled)] && ((BOOL (*)(id, SEL))objc_msgSend)(player, @selector(isAudioEnabled));
}

// The speaker icon is being switched from off to on right after a tap on the music: start a held
// player first, with the reason its own start had (the sound call's reason is a different kind of
// value). The sound is turned on after that: turned on before the player runs, it stays silent even
// though the icon shows on.
static void TPMusicStartBeforeSound(id player, BOOL enabled) {
    if (!enabled || ![TPPrefs boolForKey:TPKeyNoMusicAutoplay] || TPMusicAudioEnabled(player)) return;
    NSNumber *held = objc_getAssociatedObject(player, kTPMusicHeldKey);
    if (![held isKindOfClass:[NSNumber class]] || CFAbsoluteTimeGetCurrent() - gTPLastMusicTapAt > 1.5) return;
    objc_setAssociatedObject(player, kTPMusicUserKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(player, kTPMusicHeldKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    TPDebug(TPL(@"Tap: playing music"));
    ((void (*)(id, SEL, long long))objc_msgSend)(player, @selector(startPlaybackWith:), held.longLongValue);
}

%hook _TtC13IGAudioPlayer13IGAudioPlayer
- (void)startPlaybackWith:(long long)reason {
    if (!TPMusicMayStart(self, reason)) return;
    %orig;
}
- (void)stopPlaybackWith:(long long)reason {
    objc_setAssociatedObject(self, kTPMusicUserKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(self, kTPMusicHeldKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    %orig;
}
- (void)setAudioEnabled:(BOOL)enabled with:(long long)reason {
    TPMusicStartBeforeSound(self, enabled);
    %orig;
}
%end

%hook _TtC13IGAudioPlayer22IGStatelessAudioPlayer
- (void)startPlaybackWith:(long long)reason {
    if (!TPMusicMayStart(self, reason)) return;
    %orig;
}
- (void)stopPlaybackWith:(long long)reason {
    objc_setAssociatedObject(self, kTPMusicUserKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(self, kTPMusicHeldKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    %orig;
}
- (void)setAudioEnabled:(BOOL)enabled with:(long long)reason {
    TPMusicStartBeforeSound(self, enabled);
    %orig;
}
%end

%hook UIWindow
- (void)sendEvent:(UIEvent *)event {
    BOOL noAuto = [TPPrefs boolForKey:TPKeyNoAutoplay] || [TPPrefs boolForKey:TPKeyNoMusicAutoplay];
    if (event.type == UIEventTypeTouches && noAuto) {
        for (UITouch *t in event.allTouches) {
            if (t.phase == UITouchPhaseBegan) {
                CGPoint p = [t locationInView:nil];
                // A touch that stops the feed from scrolling isn't a tap on the video under it.
                BOOL scrolling = NO;
                for (UIView *v = t.view; v && !scrolling; v = v.superview)
                    scrolling = [v isKindOfClass:[UIScrollView class]] && ((UIScrollView *)v).isDecelerating;
                objc_setAssociatedObject(t, kTPTouchStartKey,
                    @[@(p.x), @(p.y), @(CFAbsoluteTimeGetCurrent()), @(scrolling)], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            } else if (t.phase == UITouchPhaseEnded) {
                NSArray *s = objc_getAssociatedObject(t, kTPTouchStartKey);
                if (s.count == 4) {
                    CGPoint p = [t locationInView:nil];
                    CGFloat dx = p.x - [s[0] doubleValue], dy = p.y - [s[1] doubleValue];
                    if (dx * dx + dy * dy < 15 * 15 && CFAbsoluteTimeGetCurrent() - [s[2] doubleValue] < 0.6) {
                        if ([TPPrefs boolForKey:TPKeyNoAutoplay] && ![s[3] boolValue]) TPVideoTapped(t);
                        if ([TPPrefs boolForKey:TPKeyNoMusicAutoplay] && TPTouchIsOnMusic(t)) gTPLastMusicTapAt = CFAbsoluteTimeGetCurrent();
                    }
                }
            }
        }
    }
    %orig;
}
%end

%end

// Post time format: Threads builds "3h" style labels through NSDate's relative-date category, so
// those methods return the format set in Post Time Format, which can include Threads' own text.
// These methods call one another (one shortened form is built from another). Only the outermost
// call is formatted: an inner call returns Threads' own text, or the outer call would take an
// already formatted time as its relative part and repeat the date.
static __thread int gTPTimeDepth;

static NSString *TPExactString(NSDate *date, id relative) {
    if (![date isKindOfClass:[NSDate class]]) return nil;
    return [TPPrefs postTimeForDate:date relative:[relative isKindOfClass:[NSString class]] ? relative : nil];
}

static const void *kTPOldPostDateKey = &kTPOldPostDateKey;

// Threads' own relative text ("2w"), from the method and options it uses for newer posts.
static NSString *TPShortRelativeTime(NSDate *date) {
    SEL sel = @selector(shortenedFormattedDateRelativeToNowHideSeconds:shouldFloorDaysWeeks:options:);
    if (![date respondsToSelector:sel]) return nil;
    gTPTimeDepth++;
    NSString *text = ((id (*)(id, SEL, BOOL, BOOL, unsigned long long))objc_msgSend)(date, sel, YES, NO, 1);
    gTPTimeDepth--;
    return [text isKindOfClass:[NSString class]] && text.length ? text : nil;
}

%group Time

%hook NSDate
- (id)formattedDateRelativeToNow {
    gTPTimeDepth++;
    id orig = %orig;
    gTPTimeDepth--;
    if (gTPTimeDepth > 0) return orig;
    return TPExactString((NSDate *)self, orig) ?: orig;
}
- (id)shortenedFormattedDateRelativeToNow {
    gTPTimeDepth++;
    id orig = %orig;
    gTPTimeDepth--;
    if (gTPTimeDepth > 0) return orig;
    return TPExactString((NSDate *)self, orig) ?: orig;
}
- (id)partiallyShortenedFormattedDateRelativeToNow {
    gTPTimeDepth++;
    id orig = %orig;
    gTPTimeDepth--;
    if (gTPTimeDepth > 0) return orig;
    return TPExactString((NSDate *)self, orig) ?: orig;
}
- (id)shortenedFormattedDateRelativeToNowIncludeYears {
    gTPTimeDepth++;
    id orig = %orig;
    gTPTimeDepth--;
    if (gTPTimeDepth > 0) return orig;
    return TPExactString((NSDate *)self, orig) ?: orig;
}
- (id)shortenedFormattedDateRelativeToNowWithOptions:(unsigned long long)o {
    gTPTimeDepth++;
    id orig = %orig;
    gTPTimeDepth--;
    if (gTPTimeDepth > 0) return orig;
    return TPExactString((NSDate *)self, orig) ?: orig;
}
- (id)partiallyShortenedFormattedDateRelativeToNowHideSeconds:(BOOL)s options:(unsigned long long)o {
    gTPTimeDepth++;
    id orig = %orig;
    gTPTimeDepth--;
    if (gTPTimeDepth > 0) return orig;
    return TPExactString((NSDate *)self, orig) ?: orig;
}
- (id)shortenedFormattedDateRelativeToNowWithFloorDaysWeeks:(BOOL)w {
    gTPTimeDepth++;
    id orig = %orig;
    gTPTimeDepth--;
    if (gTPTimeDepth > 0) return orig;
    return TPExactString((NSDate *)self, orig) ?: orig;
}
- (id)formattedDateRelativeToNowHideSeconds:(BOOL)s {
    gTPTimeDepth++;
    id orig = %orig;
    gTPTimeDepth--;
    if (gTPTimeDepth > 0) return orig;
    return TPExactString((NSDate *)self, orig) ?: orig;
}
- (id)formattedDateRelativeToNowHideSeconds:(BOOL)s shouldFloorDaysWeeks:(BOOL)w {
    gTPTimeDepth++;
    id orig = %orig;
    gTPTimeDepth--;
    if (gTPTimeDepth > 0) return orig;
    return TPExactString((NSDate *)self, orig) ?: orig;
}
- (id)shortenedFormattedDateRelativeToNowHideSeconds:(BOOL)s {
    gTPTimeDepth++;
    id orig = %orig;
    gTPTimeDepth--;
    if (gTPTimeDepth > 0) return orig;
    return TPExactString((NSDate *)self, orig) ?: orig;
}
- (id)shortenedFormattedDateRelativeToNowHideSeconds:(BOOL)s shouldFloorDaysWeeks:(BOOL)w {
    gTPTimeDepth++;
    id orig = %orig;
    gTPTimeDepth--;
    if (gTPTimeDepth > 0) return orig;
    return TPExactString((NSDate *)self, orig) ?: orig;
}
- (id)shortenedFormattedDateRelativeToNowHideSeconds:(BOOL)s shouldFloorDaysWeeks:(BOOL)w options:(unsigned long long)o {
    gTPTimeDepth++;
    id orig = %orig;
    gTPTimeDepth--;
    if (gTPTimeDepth > 0) return orig;
    return TPExactString((NSDate *)self, orig) ?: orig;
}
- (id)shortenedFormattedDateRelativeToNowHideSeconds:(BOOL)s shouldFloorDaysWeeks:(BOOL)w includeYears:(BOOL)y options:(unsigned long long)o {
    gTPTimeDepth++;
    id orig = %orig;
    gTPTimeDepth--;
    if (gTPTimeDepth > 0) return orig;
    return TPExactString((NSDate *)self, orig) ?: orig;
}
- (id)formattedDateRelativeToNowIncludingYearsHideSeconds:(BOOL)s {
    gTPTimeDepth++;
    id orig = %orig;
    gTPTimeDepth--;
    if (gTPTimeDepth > 0) return orig;
    return TPExactString((NSDate *)self, orig) ?: orig;
}
- (id)formattedDateRelativeToNowIncludingYearsHideSeconds:(BOOL)s shouldFloorDaysWeeks:(BOOL)w {
    gTPTimeDepth++;
    id orig = %orig;
    gTPTimeDepth--;
    if (gTPTimeDepth > 0) return orig;
    return TPExactString((NSDate *)self, orig) ?: orig;
}
%end

// Posts older than 7 days don't use the methods above: Threads writes their date with one shared
// NSDateFormatter, recognised here by its template, and shows "26/12/6".
%hook NSDateFormatter
- (void)setLocalizedDateFormatFromTemplate:(NSString *)format {
    %orig;
    objc_setAssociatedObject(self, kTPOldPostDateKey, [format isEqualToString:@"M/d/yy"] ? @YES : nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
- (void)setDateFormat:(NSString *)format {
    %orig;
    objc_setAssociatedObject(self, kTPOldPostDateKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
- (NSString *)stringFromDate:(NSDate *)date {
    NSString *orig = %orig;
    if (gTPTimeDepth > 0 || !objc_getAssociatedObject(self, kTPOldPostDateKey)) return orig;
    return TPExactString(date, TPShortRelativeTime(date) ?: orig) ?: orig;
}
%end

%end

// Like Confirmation. The UFI row is the Swift BCNUFIButton, but taps reach it through an ObjC
// target-action, so they can be intercepted. Its `type` is a payload-free enum stored in one
// byte: comment = 0, repost = 1, like = 2. `toggledState` is YES when already liked, and
// unliking is never confirmed.
static void TPConfirm(NSString *title, NSString *actionTitle, void (^go)(void)) {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:nil
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:TPL(@"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    UIAlertAction *ok = [UIAlertAction actionWithTitle:actionTitle style:UIAlertActionStyleDefault
                                               handler:^(UIAlertAction *x) { if (go) go(); }];
    [a addAction:ok];
    a.preferredAction = ok;
    [TPTopViewController() presentViewController:a animated:YES completion:nil];
}

%group Interactions

// The Threads logo animation shown each time the app opens (Threads turns it on remotely, as
// bcn_ios_native_launch_animation). Hiding the view lets the feed show through right away; the
// animation finishes unseen and Threads removes the view as usual. iOS's own launch screen, shown
// before any code runs, can't be changed.
%hook _TtC21BCNRootViewController22BCNLaunchAnimationView
- (void)didMoveToWindow {
    %orig;
    if ([TPPrefs boolForKey:TPKeySkipLaunchAnimation]) ((UIView *)self).hidden = YES;
}
- (void)layoutSubviews {
    %orig;
    if ([TPPrefs boolForKey:TPKeySkipLaunchAnimation]) ((UIView *)self).hidden = YES;
}
%end

%hook _TtC21BCNRootViewController38BCNLaunchScreenAnimationViewController
- (void)viewDidLayoutSubviews {
    %orig;
    if ([TPPrefs boolForKey:TPKeySkipLaunchAnimation]) ((UIViewController *)self).view.hidden = YES;
}
%end

%hook _TtC6BCNUFI12BCNUFIButton
- (void)didEndTappingButtonOnPurpose:(id)sender {
    if (![TPPrefs boolForKey:TPKeyConfirmLike]) { %orig; return; }
    uint8_t *type = TPIvarAddress(self, "type");
    uint8_t *toggled = TPIvarAddress(self, "toggledState");
    BOOL isLike = type && *type == 2;
    BOOL alreadyLiked = toggled && *toggled != 0;
    if (!isLike || alreadyLiked) { %orig; return; }
    TPDebug(TPL(@"Like confirmation shown"));
    TPConfirm(TPL(@"Like this post?"), TPL(@"Like"), ^{ %orig; });
}
%end

%end

static const void *kTPAvatarBtnKey = &kTPAvatarBtnKey;

static NSURL *TPURLFromString(id s) {
    if ([s isKindOfClass:[NSURL class]]) return s;
    if ([s isKindOfClass:[NSString class]] && [s length]) return [NSURL URLWithString:s];
    return nil;
}

static void TPDownloadAvatarFromPictureView(UIView *pic);

static void TPDownloadAvatar(UIViewController *vc) {
    TPDownloadAvatarFromPictureView([TPDownloader ivarValue:vc name:@"profilePictureView"]);
}

static void TPDownloadAvatarFromPictureView(UIView *pic) {
    id profileImage = [TPDownloader safeValue:pic key:@"image"];
    id user = [TPDownloader ivarValue:profileImage name:@"_profileImageModel_user"];

    NSURL *hd = nil;
    for (NSString *frag in @[@"asIGUserHDProfilePicURLFragment", @"asIGUserHDProfilePicImageURLFragment"]) {
        id info = [TPDownloader safeValue:[TPDownloader safeValue:user key:frag] key:@"hdProfilePicUrlInfo"];
        hd = TPURLFromString([TPDownloader safeValue:info key:@"urlString"]);
        if (hd) break;
    }
    NSURL *shown = TPURLFromImageSpecifier([TPDownloader ivarValue:profileImage name:@"_imageSpecifier"]);
    id derived = [TPDownloader safeValue:user key:@"asIGUserDerivedProfilePicURLFragment"];
    NSURL *normal = TPURLFromString([TPDownloader safeValue:derived key:@"computedProfilePicURLString"])
                 ?: TPURLFromString([TPDownloader safeValue:derived key:@"profilePicURLString"]);

    NSMutableArray<NSURL *> *urls = [NSMutableArray array];
    for (NSURL *u in @[hd ?: (id)NSNull.null, shown ?: (id)NSNull.null, normal ?: (id)NSNull.null]) {
        if ([u isKindOfClass:[NSURL class]] && ![urls containsObject:u]) [urls addObject:u];
    }
    UIImageView *shownView = pic ? TPLargestImageView(pic) : nil;
    if (!urls.count && !shownView.image) { [TPHUD toast:TPL(@"No image found")]; return; }

    NSMutableDictionary *item = [NSMutableDictionary dictionary];
    item[@"video"] = @NO;
    item[@"urls"] = urls;
    if (urls.firstObject) item[@"key"] = TPDedupeKey(urls.firstObject);
    if (shownView.image) item[@"image"] = shownView.image;

    id username = [TPDownloader safeValue:user key:@"username"];
    [TPDownloader appendPendingReport:[NSString stringWithFormat:@"[avatar] @%@ · hd %@ · shown %@\n",
                                       username ?: @"?", hd ? @"yes" : @"no", shown ? @"yes" : @"no"]];

    NSMutableDictionary *ctx = [NSMutableDictionary dictionaryWithObject:@"avatar" forKey:@"kind"];
    if ([username isKindOfClass:[NSString class]] && [username length]) ctx[@"author"] = username;
    if ([TPPrefs boolForKey:TPKeyOriginalAvatar] && [username isKindOfClass:[NSString class]] && [username length] && item[@"key"]) {
        NSURL *page = [NSURL URLWithString:[@"https://www.threads.com/@" stringByAppendingString:username]];
        TPUpgradeFromPage(page, YES, [@"@" stringByAppendingString:username], TPL(@"Getting original photo…"), @[item],
                          ^(NSArray<NSDictionary *> *upgraded) { [TPDownloader downloadItems:upgraded context:ctx]; });
    } else {
        [TPDownloader downloadItems:@[item] context:ctx];
    }
}

static void TPEnsureAvatarButton(UIViewController *vc) {
    UIView *host = vc.view;
    if (!host.window) return;
    UIButton *b = objc_getAssociatedObject(vc, kTPAvatarBtnKey);
    if (![TPPrefs boolForKey:TPKeyShowDownloadBtn]) { b.hidden = YES; return; }

    const CGFloat d = 46;
    if (!b) {
        __weak UIViewController *wvc = vc;
        b = [TPUI circleButtonWithSymbol:@"arrow.down.to.line" diameter:d onTap:^{
            if (wvc) TPDownloadAvatar(wvc);
        } menuItems:@[TPManagerMenuItem()]];
        b.accessibilityLabel = TPL(@"Save Profile Picture");
        [host addSubview:b];
        objc_setAssociatedObject(vc, kTPAvatarBtnKey, b, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    b.hidden = NO;
    CGRect bounds = host.bounds;
    b.frame = CGRectMake(CGRectGetMaxX(bounds) - d - 24,
                         CGRectGetMaxY(bounds) - host.safeAreaInsets.bottom - d - 28, d, d);
    if (host.subviews.lastObject != b) [host bringSubviewToFront:b];
}

// Copy Profile Info: long-press gestures on the profile picture, name, username and bio.
// When the feature is off the gestures refuse to begin, so Threads' own long-presses still work.
static const void *kTPProfilePressKey = &kTPProfilePressKey;
static Class gTPProfileHeaderClass;

static UIView *TPProfileHeaderFor(UIView *v) {
    for (; v; v = v.superview) if (gTPProfileHeaderClass && [v isKindOfClass:gTPProfileHeaderClass]) return v;
    return nil;
}

static NSString *TPStyledText(id styled) {
    id attr = [TPDownloader safeValue:styled key:@"attributedString"];
    return [attr isKindOfClass:[NSAttributedString class]] ? [(NSAttributedString *)attr string] : nil;
}

static NSString *TPTrimmed(NSString *s) {
    s = [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return s.length ? s : nil;
}

static NSString *TPProfileName(UIView *header) {
    UILabel *l = [TPDownloader ivarValue:header name:@"fullNameLabel"];
    return [l isKindOfClass:[UILabel class]] ? TPTrimmed(l.text) : nil;
}

static NSString *TPProfileUsername(UIView *header) {
    UILabel *l = [TPDownloader ivarValue:header name:@"usernameLabel"];
    NSString *u = [l isKindOfClass:[UILabel class]] ? TPTrimmed(l.text) : nil;
    return [u hasPrefix:@"@"] ? [u substringFromIndex:1] : u;
}

static NSString *TPProfileBio(UIView *header) {
    UIView *bio = TPFindView(header, objc_getClass("IGProfileBioView"), 8);
    if (!bio) return nil;
    NSString *t = TPTrimmed(TPStyledText([TPDownloader ivarValue:bio name:@"_fullCollapsibleBioString"]));
    if (!t) t = TPTrimmed(TPStyledText([TPDownloader ivarValue:bio name:@"_stringForView"]));
    if (!t) {
        id c = [TPDownloader safeValue:bio key:@"contentString"];
        t = TPTrimmed([c isKindOfClass:[NSString class]] ? c : TPStyledText(c));
    }
    return t;
}

static void TPCopyText(NSString *text) {
    UIPasteboard.generalPasteboard.string = text;
    [TPUI hapticLight];
    [TPHUD toast:TPL(@"Copied")];
}

@interface TPProfilePressHandler : NSObject <UIGestureRecognizerDelegate>
+ (instancetype)shared;
- (void)pressed:(UILongPressGestureRecognizer *)g;
@end

@implementation TPProfilePressHandler
+ (instancetype)shared {
    static TPProfilePressHandler *h;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ h = [TPProfilePressHandler new]; });
    return h;
}

static void TPAddSheetAction(UIAlertController *sheet, NSString *title, NSString *symbol, void (^handler)(void)) {
    UIAlertAction *a = [UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault
                                              handler:^(UIAlertAction *x) { handler(); }];
    @try { [a setValue:[UIImage systemImageNamed:symbol] forKey:@"image"]; } @catch (__unused id e) {}
    [sheet addAction:a];
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)g {
    UIView *header = TPProfileHeaderFor(g.view);
    BOOL isPicture = [g.view isEqual:[TPDownloader ivarValue:header name:@"profilePictureView"]];
    return [TPPrefs boolForKey:TPKeyCopyProfile] || (isPicture && [TPPrefs boolForKey:TPKeyShowDownloadBtn]);
}

- (void)pressed:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    UIView *src = g.view;
    UIView *header = TPProfileHeaderFor(src);
    BOOL isPicture = [src isEqual:[TPDownloader ivarValue:header name:@"profilePictureView"]];
    BOOL canSave = isPicture && [TPPrefs boolForKey:TPKeyShowDownloadBtn];
    BOOL canCopy = [TPPrefs boolForKey:TPKeyCopyProfile];
    NSString *name = canCopy ? TPProfileName(header) : nil;
    NSString *username = canCopy ? TPProfileUsername(header) : nil;
    NSString *bio = canCopy ? TPProfileBio(header) : nil;
    if (!canSave && !name && !username && !bio) return;

    [TPUI hapticLight];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:nil message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    __weak UIView *wsrc = src;
    if (canSave) TPAddSheetAction(sheet, TPL(@"Save Profile Picture"), @"arrow.down.to.line", ^{ if (wsrc) TPDownloadAvatarFromPictureView(wsrc); });
    if (name)     TPAddSheetAction(sheet, TPL(@"Copy Name"), @"person.text.rectangle", ^{ TPCopyText(name); });
    if (username) TPAddSheetAction(sheet, TPL(@"Copy Username"), @"at", ^{ TPCopyText(username); });
    if (bio)      TPAddSheetAction(sheet, TPL(@"Copy Bio"), @"text.quote", ^{ TPCopyText(bio); });
    [sheet addAction:[UIAlertAction actionWithTitle:TPL(@"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = src;
    sheet.popoverPresentationController.sourceRect = src.bounds;
    [TPTopViewController() presentViewController:sheet animated:YES completion:nil];
}
@end

static void TPAddProfilePress(UIView *v, BOOL takeOverExisting) {
    if (![v isKindOfClass:[UIView class]] || objc_getAssociatedObject(v, kTPProfilePressKey)) return;
    UILongPressGestureRecognizer *g = [[UILongPressGestureRecognizer alloc] initWithTarget:[TPProfilePressHandler shared]
                                                                                    action:@selector(pressed:)];
    g.minimumPressDuration = 0.45;
    g.delegate = [TPProfilePressHandler shared];
    if (takeOverExisting) {
        for (UIGestureRecognizer *other in v.gestureRecognizers)
            if ([other isKindOfClass:[UILongPressGestureRecognizer class]]) [other requireGestureRecognizerToFail:g];
    }
    v.userInteractionEnabled = YES;
    [v addGestureRecognizer:g];
    objc_setAssociatedObject(v, kTPProfilePressKey, g, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void TPEnsureProfilePress(UIView *header) {
    TPAddProfilePress([TPDownloader ivarValue:header name:@"profilePictureView"], NO);
    if (![TPPrefs boolForKey:TPKeyCopyProfile]) return;
    TPAddProfilePress([TPDownloader ivarValue:header name:@"usernameLabel"], NO);
    TPAddProfilePress([TPDownloader ivarValue:header name:@"fullNameLabel"], NO);
    TPAddProfilePress(TPFindView(header, objc_getClass("IGProfileBioView"), 8), YES);
}

// Profile cover photo (BCNProfileCoverPhotoView → coverPhotoView: BCNCoverPhotoView → imageView:
// IGImageView). Long-press it to save the photo. Only active while a cover photo is shown, so the
// "add cover photo" button on your own profile keeps working.
static const void *kTPCoverPressKey = &kTPCoverPressKey;

static UIView *TPCoverImageView(UIView *coverHost) {
    UIView *cover = [TPDownloader ivarValue:coverHost name:@"coverPhotoView"];
    id iv = [TPDownloader ivarValue:cover name:@"imageView"];
    return [iv isKindOfClass:[UIView class]] ? iv : nil;
}

static NSString *TPUsernameNearCover(UIView *coverHost) {
    for (UIResponder *r = coverHost; r; r = r.nextResponder) {
        if (![r isKindOfClass:[UIViewController class]]) continue;
        UIView *header = gTPProfileHeaderClass ? TPFindView(((UIViewController *)r).view, gTPProfileHeaderClass, 14) : nil;
        NSString *u = header ? TPProfileUsername(header) : nil;
        if (u.length) return u;
    }
    return nil;
}

static void TPDownloadCoverPhoto(UIView *coverHost) {
    UIView *iv = TPCoverImageView(coverHost);
    NSURL *url = TPURLFromImageSpecifier([TPDownloader safeValue:iv key:@"imageSpecifier"]);
    id img = [TPDownloader safeValue:iv key:@"image"];
    UIImage *shown = [img isKindOfClass:[UIImage class]] ? img : nil;
    if (!url && !shown) { [TPHUD toast:TPL(@"No image found")]; return; }
    NSMutableDictionary *item = [NSMutableDictionary dictionary];
    item[@"video"] = @NO;
    item[@"urls"] = url ? @[url] : @[];
    if (url) item[@"key"] = TPDedupeKey(url);
    if (shown) item[@"image"] = shown;
    NSMutableDictionary *ctx = [NSMutableDictionary dictionaryWithObject:@"cover" forKey:@"kind"];
    NSString *u = TPUsernameNearCover(coverHost);
    if (u.length) ctx[@"author"] = u;
    [TPDownloader appendPendingReport:[NSString stringWithFormat:@"[cover] @%@ · url %@ · shown %@\n",
                                       u ?: @"?", url ? @"yes" : @"no", shown ? @"yes" : @"no"]];
    [TPDownloader downloadItems:@[item] context:ctx];
}

@interface TPCoverPressHandler : NSObject <UIGestureRecognizerDelegate>
@end
@implementation TPCoverPressHandler
+ (instancetype)shared {
    static TPCoverPressHandler *h;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ h = [self new]; });
    return h;
}
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)g {
    if (![TPPrefs boolForKey:TPKeyShowDownloadBtn]) return NO;
    UIView *iv = TPCoverImageView(g.view);
    id img = [TPDownloader safeValue:iv key:@"image"];
    return [img isKindOfClass:[UIImage class]] && !iv.hidden && iv.alpha > 0.01;
}
- (void)pressed:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    UIView *src = g.view;
    [TPUI hapticLight];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:nil message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    __weak UIView *wsrc = src;
    TPAddSheetAction(sheet, TPL(@"Save Cover Photo"), @"arrow.down.to.line", ^{ if (wsrc) TPDownloadCoverPhoto(wsrc); });
    [sheet addAction:[UIAlertAction actionWithTitle:TPL(@"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    CGPoint pt = [g locationInView:src];
    sheet.popoverPresentationController.sourceView = src;
    sheet.popoverPresentationController.sourceRect = CGRectMake(pt.x, pt.y, 1, 1);
    [TPTopViewController() presentViewController:sheet animated:YES completion:nil];
}
@end

%group Avatar

%hook _TtC10BCNProfile24BCNProfileCoverPhotoView
- (void)willMoveToWindow:(UIWindow *)window {
    %orig;
    UIView *v = (UIView *)self;
    if (!window || objc_getAssociatedObject(v, kTPCoverPressKey)) return;
    UILongPressGestureRecognizer *g = [[UILongPressGestureRecognizer alloc] initWithTarget:[TPCoverPressHandler shared]
                                                                                    action:@selector(pressed:)];
    g.minimumPressDuration = 0.45;
    g.delegate = [TPCoverPressHandler shared];
    [v addGestureRecognizer:g];
    objc_setAssociatedObject(v, kTPCoverPressKey, g, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
%end

%hook _TtC17BCNProfilePicture41BCNProfilePictureFullscreenViewController
- (void)viewDidLayoutSubviews {
    %orig;
    TPEnsureAvatarButton((UIViewController *)self);
}
%end

%hook _TtC10BCNProfile20BCNProfileHeaderView
- (void)layoutSubviews {
    %orig;
    TPEnsureProfilePress((UIView *)self);
}
%end

%end

// Ways to open the settings: the Pulse button in Threads' settings, a three-finger long-press,
// and a long-press on the Home tab.
static const void *kTPGestureKey3 = &kTPGestureKey3;

// The three-finger gesture recognizes alongside everything else. Once it begins, the other
// recognizers on the same touches are disabled and re-enabled, which cancels them; otherwise
// lifting the fingers would also trigger whatever button was touched first.
@interface TPThreeFingerHelper : NSObject <UIGestureRecognizerDelegate>
@end

@implementation TPThreeFingerHelper {
    NSHashTable<UITouch *> *_touches;
}
+ (instancetype)shared {
    static TPThreeFingerHelper *h;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ h = [self new]; });
    return h;
}
- (instancetype)init {
    if ((self = [super init])) _touches = [NSHashTable weakObjectsHashTable];
    return self;
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldReceiveTouch:(UITouch *)touch {
    for (UITouch *t in _touches.allObjects)
        if (t.phase == UITouchPhaseEnded || t.phase == UITouchPhaseCancelled) [_touches removeObject:t];
    [_touches addObject:touch];
    return YES;
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return YES;
}
- (void)cancelOtherGesturesExcept:(UIGestureRecognizer *)mine {
    for (UITouch *t in _touches.allObjects) {
        for (UIGestureRecognizer *g in t.gestureRecognizers) {
            if (g == mine || !g.enabled) continue;
            g.enabled = NO;
            g.enabled = YES;
        }
    }
    [_touches removeAllObjects];
}
@end

%group Menu

static NSString *const kTPEntryID = @"ThreadsPulseEntry";

static void TPTintEntryButton(UIButton *b) {
    if (![b isKindOfClass:[UIButton class]] || !b.configuration) return;
    UIButtonConfiguration *cfg = b.configuration;
    cfg.baseForegroundColor = [TPUI accentIcon];
    b.configuration = cfg;
}

%hook _TtC11BCNSettings25BCNSettingsViewController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    UIViewController *vc = (UIViewController *)self;
    NSMutableArray *items = [vc.navigationItem.rightBarButtonItems mutableCopy] ?: [NSMutableArray array];
    for (UIBarButtonItem *i in items) if ([i.customView.accessibilityIdentifier isEqualToString:kTPEntryID]) {
        TPTintEntryButton((UIButton *)i.customView);
        return;
    }

    UIColor *tint = [TPUI accentIcon];
    UIButtonConfiguration *cfg = [UIButtonConfiguration plainButtonConfiguration];
    cfg.title = @"Pulse";
    cfg.image = [UIImage systemImageNamed:@"waveform.path.ecg"
                        withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIImageSymbolWeightSemibold]];
    cfg.imagePadding = 4;
    cfg.baseForegroundColor = tint;
    cfg.contentInsets = NSDirectionalEdgeInsetsMake(4, 4, 4, 0);
    cfg.titleTextAttributesTransformer = ^NSDictionary *(NSDictionary *a) {
        NSMutableDictionary *m = [a mutableCopy];
        m[NSFontAttributeName] = [UIFont systemFontOfSize:17 weight:UIFontWeightMedium];
        return m;
    };
    __weak UIViewController *wvc = vc;
    UIButton *b = [UIButton buttonWithConfiguration:cfg primaryAction:[UIAction actionWithHandler:^(UIAction *a) {
        if (wvc) [TPSettingsViewController present];
    }]];
    b.accessibilityIdentifier = kTPEntryID;
    b.accessibilityLabel = @"ThreadsPulse";
    [b sizeToFit];
    static NSHashTable<UIButton *> *entryButtons;
    static dispatch_once_t themeObsOnce;
    dispatch_once(&themeObsOnce, ^{
        entryButtons = [NSHashTable weakObjectsHashTable];
        [[NSNotificationCenter defaultCenter] addObserverForName:TPThemeDidChangeNotification object:nil
                                                           queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
            for (UIButton *btn in entryButtons.allObjects) TPTintEntryButton(btn);
        }];
    });
    [entryButtons addObject:b];
    [items addObject:[[UIBarButtonItem alloc] initWithCustomView:b]];
    vc.navigationItem.rightBarButtonItems = items;
}
%end

%hook UIWindow

- (void)becomeKeyWindow {
    %orig;
    if (!objc_getAssociatedObject(self, kTPGestureKey3)) {
        UILongPressGestureRecognizer *g = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(tp_threeFingerLongPress:)];
        g.numberOfTouchesRequired = 3;
        g.minimumPressDuration = 1.0;
        g.cancelsTouchesInView = YES;
        g.delegate = [TPThreeFingerHelper shared];
        [(UIWindow *)self addGestureRecognizer:g];
        objc_setAssociatedObject(self, kTPGestureKey3, g, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

%new
- (void)tp_threeFingerLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    [[TPThreeFingerHelper shared] cancelOtherGesturesExcept:g];
    [TPUI hapticLight];
    [TPSettingsViewController present];
}

%end

%end

// Copied-link detection. detectPatternsForPatterns: only reports whether the clipboard holds a
// URL, so no paste prompt appears until the user taps Open (or chose Auto-open). The link is
// handed to Threads as an NSUserActivity so Threads routes it itself.
static BOOL TPIsThreadsURL(NSURL *u) {
    NSString *host = u.host.lowercaseString;
    if (![u.scheme.lowercaseString hasPrefix:@"http"]) return NO;
    BOOL threads = [host isEqualToString:@"threads.com"] || [host hasSuffix:@".threads.com"] ||
                   [host isEqualToString:@"threads.net"] || [host hasSuffix:@".threads.net"];
    return threads && u.path.length > 1;
}

static void TPOpenInThreads(NSURL *url) {
    NSUserActivity *act = [[NSUserActivity alloc] initWithActivityType:NSUserActivityTypeBrowsingWeb];
    act.webpageURL = url;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (scene.activationState != UISceneActivationStateForegroundActive) continue;
        id<UISceneDelegate> d = scene.delegate;
        if ([d respondsToSelector:@selector(scene:continueUserActivity:)]) {
            [d scene:scene continueUserActivity:act];
            TPDebug(TPL(@"Opened link from clipboard"));
            return;
        }
    }
    id<UIApplicationDelegate> ad = UIApplication.sharedApplication.delegate;
    if ([ad respondsToSelector:@selector(application:continueUserActivity:restorationHandler:)]) {
        [ad application:UIApplication.sharedApplication continueUserActivity:act restorationHandler:^(NSArray *r) {}];
        return;
    }
    [UIApplication.sharedApplication openURL:url options:@{ UIApplicationOpenURLOptionUniversalLinksOnly: @YES } completionHandler:nil];
}

static void TPOpenClipboardLinkSilently(BOOL silent);
static void TPOpenClipboardLink(void) { TPOpenClipboardLinkSilently(NO); }

static void TPOpenClipboardLinkSilently(BOOL silent) {
    UIPasteboard *pb = UIPasteboard.generalPasteboard;
    NSURL *url = pb.hasURLs ? pb.URL : nil;
    if (!TPIsThreadsURL(url)) {
        url = nil;
        NSString *text = pb.hasStrings ? pb.string : nil;
        if (text.length) {
            NSDataDetector *det = [NSDataDetector dataDetectorWithTypes:NSTextCheckingTypeLink error:nil];
            for (NSTextCheckingResult *m in [det matchesInString:text options:0 range:NSMakeRange(0, text.length)]) {
                if (TPIsThreadsURL(m.URL)) { url = m.URL; break; }
            }
        }
    }
    if (!url) { if (!silent) [TPHUD toast:TPL(@"The copied link isn't a Threads link")]; return; }
    TPOpenInThreads([TPURLCleaner cleanURL:url]);
}

// Last time the keyboard came up over a sheet (the add-account / login screens are such a sheet).
static CFAbsoluteTime gTPSheetKeyboardAt = 0;
static BOOL gTPKeyboardVisible = NO;

static void TPCheckClipboardForced(BOOL force) {
    if (![TPPrefs boolForKey:TPKeyClipboardLinks]) return;
    UIPasteboard *pb = UIPasteboard.generalPasteboard;
    NSInteger cc = pb.changeCount;
    if (!force) {
        if (cc == gTPOwnPasteboardChange) return;
        if (cc == [TPPrefs integerForKey:@"tp_clip_last_change"]) return;
    }
    [TPPrefs setInteger:cc forKey:@"tp_clip_last_change"];

    NSSet *patterns = [NSSet setWithObject:UIPasteboardDetectionPatternProbableWebURL];
    [pb detectPatternsForPatterns:patterns completionHandler:^(NSSet *found, NSError *err) {
        if (![found containsObject:UIPasteboardDetectionPatternProbableWebURL]) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([TPPrefs integerForKey:TPKeyClipboardMode] == 1) {
                // Never jump away from a screen being filled in (login, posting, replying): the
                // keyboard is up or a sheet covers the app. Show the prompt instead, so the link
                // is one tap away once done.
                UIViewController *root = UIApplication.sharedApplication.keyWindow.rootViewController;
                if (!gTPKeyboardVisible && !root.presentedViewController) {
                    TPOpenClipboardLinkSilently(YES);
                    return;
                }
            }
            [TPHUD bannerWithText:TPL(@"Link copied") symbol:@"link" action:TPL(@"Open")
                         position:[TPPrefs integerForKey:TPKeyBannerPosition]
                          handler:^{ TPOpenClipboardLink(); }];
        });
    }];
}

static void TPCheckClipboard(void) { TPCheckClipboardForced(NO); }

// Instead of a fixed delay, check the clipboard as soon as the home feed is on screen: after a
// cold launch, and after switching accounts (where it waits for the *new* account's home feed, so
// the link never opens in the old account or gets covered by the rebuilt UI). If the home feed
// doesn't show up within the timeout (e.g. the switch lands on another tab), check anyway.
static NSUInteger gTPReadyGen;
static BOOL gTPWaitHome, gTPWaitForce;
static __weak UIViewController *gTPHomeVC;          // last home feed that appeared
static __weak UIViewController *gTPHomeVCAtRequest; // must not count as "ready" after a switch

static void TPFireReadyCheck(void) {
    if (!gTPWaitHome) return;
    gTPWaitHome = NO;
    BOOL force = gTPWaitForce;
    gTPWaitForce = NO;
    gTPHomeVCAtRequest = nil;
    // Logging in to a new account rebuilds the UI like a switch does. Don't open the copied link
    // then: opening a post Threads associates with another of the user's accounts makes it switch
    // straight back, undoing the login.
    if (force && CFAbsoluteTimeGetCurrent() - gTPSheetKeyboardAt < 180) {
        gTPSheetKeyboardAt = 0;
        TPDebug(TPL(@"Account switched"));
        return;
    }
    if (force) TPDebug(TPL(@"Account switched"));
    TPCheckClipboardForced(force);
}

static void TPCheckClipboardWhenHomeReady(BOOL force, BOOL needNewHome, double timeout) {
    if (![TPPrefs boolForKey:TPKeyClipboardLinks]) return;
    // A switch fires several events; remember the home feed from before the first one only.
    if (needNewHome && !(gTPWaitHome && gTPWaitForce)) gTPHomeVCAtRequest = gTPHomeVC;
    gTPWaitHome = YES;
    gTPWaitForce = gTPWaitForce || force;
    NSUInteger mine = ++gTPReadyGen;
    if (!needNewHome && gTPHomeVC.viewIfLoaded.window) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (mine == gTPReadyGen) TPFireReadyCheck();
        });
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (mine != gTPReadyGen) return;
        // Adding or logging in to an account rebuilds the UI too, but shows the login screens
        // instead of a home feed. Only open the link once a home feed is actually on screen:
        // until then keep waiting for it (TPHomeFeedAppeared fires the check), and give up
        // after a couple of minutes.
        UIViewController *root = gTPHomeVC.viewIfLoaded.window.rootViewController;
        BOOL homeReady = gTPHomeVC.viewIfLoaded.window && gTPHomeVC != gTPHomeVCAtRequest && !root.presentedViewController;
        if (needNewHome && !homeReady) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(120 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (mine == gTPReadyGen && gTPWaitHome) { gTPWaitHome = NO; gTPWaitForce = NO; gTPHomeVCAtRequest = nil; }
            });
            return;
        }
        TPFireReadyCheck();
    });
}

static void TPHomeFeedAppeared(UIViewController *vc) {
    gTPHomeVC = vc;
    if (!gTPWaitHome) return;
    if (gTPHomeVCAtRequest && vc == gTPHomeVCAtRequest) return;  // still the old account's feed
    NSUInteger mine = gTPReadyGen;
    // A short beat so the first layout pass finishes before Threads is asked to open a link.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (mine == gTPReadyGen) TPFireReadyCheck();
    });
}

static void TPScheduleClipboardCheckAfterSwitch(void) {
    TPCheckClipboardWhenHomeReady(YES, YES, 3.0);
}

%group ClipboardReady
%hook _TtC11BCNMainFeed25BCNMainFeedViewController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    TPHomeFeedAppeared((UIViewController *)self);
}
%end
%end

// Mute Refresh Sound. Threads plays the refresh sound (BCNRefreshSounds.bundle) as a system
// sound. Its own on/off switch can be lost on re-signed installs, so the sound IDs created from
// that bundle are noted and not played while this is on.
static OSStatus (*orig_AudioServicesCreateSystemSoundID)(CFURLRef, SystemSoundID *);
static void (*orig_AudioServicesPlaySystemSound)(SystemSoundID);
static void (*orig_AudioServicesPlaySystemSoundWithCompletion)(SystemSoundID, void (^)(void));
static NSMutableSet<NSNumber *> *gTPRefreshSoundIDs;

static BOOL TPIsMutedRefreshSound(SystemSoundID sid) {
    if (![TPPrefs boolForKey:TPKeyMuteRefreshSound]) return NO;
    @synchronized (gTPRefreshSoundIDs) { return [gTPRefreshSoundIDs containsObject:@(sid)]; }
}
static OSStatus tp_AudioServicesCreateSystemSoundID(CFURLRef url, SystemSoundID *outID) {
    OSStatus st = orig_AudioServicesCreateSystemSoundID(url, outID);
    NSString *path = [(__bridge NSURL *)url path];
    if (st == noErr && outID && [path rangeOfString:@"RefreshSound"].location != NSNotFound) {
        @synchronized (gTPRefreshSoundIDs) { [gTPRefreshSoundIDs addObject:@(*outID)]; }
    }
    return st;
}
static void tp_AudioServicesPlaySystemSound(SystemSoundID sid) {
    if (TPIsMutedRefreshSound(sid)) return;
    orig_AudioServicesPlaySystemSound(sid);
}
static void tp_AudioServicesPlaySystemSoundWithCompletion(SystemSoundID sid, void (^done)(void)) {
    if (TPIsMutedRefreshSound(sid)) { if (done) dispatch_async(dispatch_get_main_queue(), done); return; }
    orig_AudioServicesPlaySystemSoundWithCompletion(sid, done);
}
static void TPInstallMuteRefreshSound(void) {
    gTPRefreshSoundIDs = [NSMutableSet set];
    orig_AudioServicesCreateSystemSoundID = dlsym(RTLD_DEFAULT, "AudioServicesCreateSystemSoundID");
    orig_AudioServicesPlaySystemSound = dlsym(RTLD_DEFAULT, "AudioServicesPlaySystemSound");
    orig_AudioServicesPlaySystemSoundWithCompletion = dlsym(RTLD_DEFAULT, "AudioServicesPlaySystemSoundWithCompletion");
    if (!orig_AudioServicesCreateSystemSoundID || !orig_AudioServicesPlaySystemSound || !orig_AudioServicesPlaySystemSoundWithCompletion) return;
    TPRebindSymbols((const char *[]){ "AudioServicesCreateSystemSoundID", "AudioServicesPlaySystemSound", "AudioServicesPlaySystemSoundWithCompletion" },
                    (void *[]){ (void *)tp_AudioServicesCreateSystemSoundID, (void *)tp_AudioServicesPlaySystemSound,
                                (void *)tp_AudioServicesPlaySystemSoundWithCompletion }, 3);
}

%group AccountSwitch

%hook IGAccountSwitcher
- (long long)switchToUser:(id)user destinationAppSurface:(id)surface destinationURL:(id)url entryPoint:(long long)point loggingData:(id)data {
    long long r = %orig;
    TPScheduleClipboardCheckAfterSwitch();
    return r;
}
- (long long)switchToUserWithPK:(id)pk destinationAppSurface:(id)surface destinationURL:(id)url entryPoint:(long long)point loggingData:(id)data {
    long long r = %orig;
    TPScheduleClipboardCheckAfterSwitch();
    return r;
}
- (void)recreateViewHierarchyForCurrentUserWithDestinationAppSurface:(id)surface {
    %orig;
    TPScheduleClipboardCheckAfterSwitch();
}
%end

%end

// Keep Feed Position. Coming back from the background, Threads decides how long the app was
// away from three places: IGWarmStartListener's applicationWillWarmStartWithTimeInterval...
// (home feed and BCNAppViewController), the feed's own lastBgTime, and the server thresholds
// in IGFeedRefreshInstructionsStore. Within the keep time all three report a short absence.
// Pull to refresh and cold launches are unaffected.
static CFAbsoluteTime gTPBackgroundedAt = 0;
static BOOL gTPWentBackground = NO;   // the app really went to the background since it was last active

static double TPKeepFeedLimitSeconds(void) {
    switch ([TPPrefs integerForKey:TPKeyKeepFeedLimit]) {
        case 0:  return 10 * 60;
        case 1:  return 30 * 60;
        default: return 0;
    }
}

static CFAbsoluteTime gTPKeepFeedDecidedAt = 0;

static BOOL TPShouldKeepFeed(void) {
    static BOOL decided = NO;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - gTPKeepFeedDecidedAt < 10.0) return decided;

    BOOL keep = NO;
    if ([TPPrefs boolForKey:TPKeyKeepFeed] && gTPBackgroundedAt > 0) {
        double limit = TPKeepFeedLimitSeconds();
        keep = (limit == 0 || now - gTPBackgroundedAt < limit);
    }
    gTPKeepFeedDecidedAt = now;
    decided = keep;
    if (keep) TPDebug(TPL(@"Feed position kept"));
    return keep;
}

static void TPSetOptionalDateNow(id obj, const char *name) {
    Class cls = object_getClass(obj);
    Ivar iv = class_getInstanceVariable(cls, name);
    if (!iv) return;
    ptrdiff_t off = ivar_getOffset(iv);
    ptrdiff_t next = (ptrdiff_t)class_getInstanceSize(cls);
    unsigned int n = 0;
    Ivar *list = class_copyIvarList(cls, &n);
    for (unsigned int i = 0; i < n; i++) {
        ptrdiff_t o = ivar_getOffset(list[i]);
        if (o > off && o < next) next = o;
    }
    free(list);
    if (next - off < 9) return;
    uint8_t *p = (uint8_t *)(__bridge void *)obj + off;
    double t = CFAbsoluteTimeGetCurrent();
    memcpy(p, &t, sizeof(double));
    p[8] = 0;
}

static NSNumber *TPKeepFeedThreshold(NSNumber *orig) {
    if (![TPPrefs boolForKey:TPKeyKeepFeed]) return orig;
    double limit = TPKeepFeedLimitSeconds();
    if (limit == 0) return @(1.0e9);
    return (orig && orig.doubleValue >= limit) ? orig : @(limit);
}

%group KeepFeed

%hook _TtC11BCNMainFeed25BCNMainFeedViewController
- (void)applicationWillWarmStartWithTimeIntervalSinceBackgrounded:(double)backgrounded {
    %orig(TPShouldKeepFeed() ? 0.0 : backgrounded);
}
- (void)willEnterForeground {
    if (TPShouldKeepFeed()) TPSetOptionalDateNow(self, "lastBgTime");
    %orig;
}
%end

%hook BCNAppViewController
- (void)applicationWillWarmStartWithTimeIntervalSinceBackgrounded:(double)backgrounded {
    %orig(TPShouldKeepFeed() ? 0.0 : backgrounded);
}
%end

%hook _TtC30IGFeedRefreshInstructionsStore30IGFeedRefreshInstructionsStore
- (NSNumber *)warmStartRefreshInterval                   { return TPKeepFeedThreshold(%orig); }
- (NSNumber *)warmStartRefreshIntervalOnPeak             { return TPKeepFeedThreshold(%orig); }
- (NSNumber *)minimumWarmStartBackgroundedInterval       { return TPKeepFeedThreshold(%orig); }
- (NSNumber *)minimumWarmStartBackgroundedIntervalOnPeak { return TPKeepFeedThreshold(%orig); }
%end

%end

// Home tab taps: Threads scrolls to top when the feed is scrolled down, and refreshes when it
// is already at the top.
// - New tab bar (BCNLucentTabBarCoordinator): the decision happens in ObjC methods, so the tap
//   is simply not passed on.
// - Legacy tab bar (BCNLegacyTabBarController): the decision is in Swift and can't be reached.
//   The tap time is recorded and upward scrolls / refreshes of the feed are blocked for 1 s.
//   These fallback hooks are only installed the first time the legacy tab bar is tapped.
static Class gTPMainFeedClass;
static __weak UIViewController *gTPMainFeedVC;

static CGFloat TPTopOffset(UIScrollView *sv) { return -sv.adjustedContentInset.top; }

static BOOL TPIsMainFeedScrollView(UIScrollView *sv) {
    if (!gTPMainFeedClass) return NO;
    for (UIResponder *r = sv.nextResponder; r; r = r.nextResponder) {
        if ([r isKindOfClass:[UIViewController class]]) return [r isKindOfClass:gTPMainFeedClass];
    }
    return NO;
}

static UIScrollView *TPVisibleMainFeedScrollView(void) {
    UIViewController *vc = gTPMainFeedVC;
    if (!vc || !vc.isViewLoaded || !vc.view.window) return nil;
    UIScrollView *best = nil;
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:vc.view];
    while (queue.count) {
        UIView *v = queue.firstObject; [queue removeObjectAtIndex:0];
        if ([v isKindOfClass:[UICollectionView class]] && TPIsMainFeedScrollView((UIScrollView *)v)
            && (!best || v.bounds.size.height > best.bounds.size.height)) best = (UIScrollView *)v;
        [queue addObjectsFromArray:v.subviews];
    }
    return best;
}

static BOOL TPShouldBlockHomeReselect(void) {
    BOOL noTop = [TPPrefs boolForKey:TPKeyTabNoScrollTop], noRefresh = [TPPrefs boolForKey:TPKeyTabNoRefresh];
    if (!noTop && !noRefresh) return NO;
    UIScrollView *sv = TPVisibleMainFeedScrollView();
    if (!sv) return NO;
    BOOL atTop = sv.contentOffset.y <= TPTopOffset(sv) + 1.0;
    if (!atTop && noTop)    { TPDebug(TPL(@"Scroll to top blocked"));    return YES; }
    if (atTop && noRefresh) { TPDebug(TPL(@"Home tab refresh blocked")); return YES; }
    return NO;
}

static id TPSelectedTab(id controller) {
    SEL sel = sel_registerName("selectedTab");
    return [controller respondsToSelector:sel] ? ((id (*)(id, SEL))objc_msgSend)(controller, sel) : nil;
}

static CFAbsoluteTime gTPTabTapAt = 0;

static BOOL TPInTabTapWindow(void) {
    return gTPTabTapAt > 0 && CFAbsoluteTimeGetCurrent() - gTPTabTapAt < 1.0;
}

static BOOL TPShouldBlockFeedScroll(UIScrollView *sv, CGFloat targetY) {
    if (!TPInTabTapWindow() || sv.isTracking) return NO;
    if (targetY >= sv.contentOffset.y - 0.5) return NO;
    if (!TPIsMainFeedScrollView(sv)) return NO;
    BOOL atTop = sv.contentOffset.y <= TPTopOffset(sv) + 1.0;
    if ((!atTop && [TPPrefs boolForKey:TPKeyTabNoScrollTop]) || (atTop && [TPPrefs boolForKey:TPKeyTabNoRefresh])) {
        TPDebug(TPL(atTop ? @"Home tab refresh blocked" : @"Scroll to top blocked"));
        gTPTabTapAt = CFAbsoluteTimeGetCurrent();
        return YES;
    }
    return NO;
}

static BOOL TPShouldBlockTabRefresh(void) {
    if (!TPInTabTapWindow() || ![TPPrefs boolForKey:TPKeyTabNoRefresh]) return NO;
    TPDebug(TPL(@"Home tab refresh blocked"));
    return YES;
}

%group LegacyTabFallback

%hook _TtC11BCNMainFeed25BCNMainFeedViewController
- (void)didRequestedFeedRefresh {
    if (TPShouldBlockTabRefresh()) return;
    %orig;
}
%end

%hook IGRefreshControl
- (void)startLoadingAnimated:(BOOL)animated {
    if (TPShouldBlockTabRefresh()) return;
    %orig;
}
%end

%hook UIScrollView
- (void)setContentOffset:(CGPoint)offset animated:(BOOL)animated {
    if (TPInTabTapWindow() && TPShouldBlockFeedScroll((UIScrollView *)self, offset.y)) return;
    %orig;
}
- (void)setContentOffset:(CGPoint)offset {
    if (TPInTabTapWindow() && TPShouldBlockFeedScroll((UIScrollView *)self, offset.y)) return;
    %orig;
}
- (void)setBounds:(CGRect)bounds {
    if (TPInTabTapWindow() && bounds.origin.y != ((UIScrollView *)self).bounds.origin.y
        && TPShouldBlockFeedScroll((UIScrollView *)self, bounds.origin.y)) return;
    %orig;
}
- (void)scrollRectToVisible:(CGRect)rect animated:(BOOL)animated {
    if (TPInTabTapWindow() && TPShouldBlockFeedScroll((UIScrollView *)self, rect.origin.y)) return;
    %orig;
}
%end

%hook UICollectionView
- (void)scrollToItemAtIndexPath:(NSIndexPath *)ip atScrollPosition:(UICollectionViewScrollPosition)pos animated:(BOOL)animated {
    if (TPInTabTapWindow() && ip.section == 0 && ip.item == 0
        && TPShouldBlockFeedScroll((UIScrollView *)self, -CGFLOAT_MAX)) return;
    %orig;
}
%end

%end

static void TPMarkLegacyTabTap(void) {
    if (![TPPrefs boolForKey:TPKeyTabNoScrollTop] && ![TPPrefs boolForKey:TPKeyTabNoRefresh]) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ %init(LegacyTabFallback); });
    gTPTabTapAt = CFAbsoluteTimeGetCurrent();
}

static CFAbsoluteTime gTPSuppressTabSelectUntil = 0;
static BOOL TPTabSelectSuppressed(void) { return CFAbsoluteTimeGetCurrent() < gTPSuppressTabSelectUntil; }

%group HomeFeedControls

%hook _TtC21BCNRootViewController25BCNLegacyTabBarController
- (void)didTapTabBarButton:(id)button       { TPMarkLegacyTabTap(); %orig; }
- (void)didDoubleTapTabBarButton:(id)button { TPMarkLegacyTabTap(); %orig; }
%end

%hook _TtC26BCNLucentTabBarCoordinator26BCNLucentTabBarCoordinator
- (BOOL)tabBarController:(id)controller shouldSelectTab:(id)tab {
    if (TPTabSelectSuppressed()) return NO;
    if (tab && tab == TPSelectedTab(controller) && TPShouldBlockHomeReselect()) return NO;
    return %orig;
}
- (void)tabBarController:(id)controller didSelectTab:(id)tab previousTab:(id)prev {
    if (tab && tab == prev && (TPTabSelectSuppressed() || TPShouldBlockHomeReselect())) return;
    %orig;
}
- (void)handleTabBarDoubleTap:(id)tap {
    if (TPTabSelectSuppressed() || TPShouldBlockHomeReselect()) return;
    %orig;
}
%end

%hook _TtC11BCNMainFeed25BCNMainFeedViewController
- (void)scrollViewDidScroll:(UIScrollView *)sv {
    if ([TPPrefs boolForKey:TPKeyNoPullRefresh] && [sv isKindOfClass:[UIScrollView class]]
        && (sv.isTracking || sv.isDragging || sv.isDecelerating)) {
        CGFloat top = TPTopOffset(sv);
        if (sv.contentOffset.y < top) {
            sv.contentOffset = CGPointMake(sv.contentOffset.x, top);
            TPDebug(TPL(@"Pull to refresh blocked"));
        }
    }
    %orig;
}
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    gTPMainFeedVC = (UIViewController *)self;
}
%end

%end

// The follow-suggestion sheet is BCNUserRecommendationsViewController, and the "Follow your
// Instagram connections" interstitial is BCNRecommendedAccountsViewController. Only the presented
// (sheet) form is blocked; the same controllers pushed from a profile or settings still open.
static Class gTPUserRecsClass;
static Class gTPRecAccountsClass;
static Class gTPPrefollowClass, gTPPrefollowListClass, gTPFollowListPrefollowClass;

static BOOL TPTreeContainsClass(UIViewController *vc, Class cls, int depth) {
    if (!vc || !cls || depth > 4) return NO;
    if ([vc isKindOfClass:cls]) return YES;
    if ([vc isKindOfClass:[UINavigationController class]])
        for (UIViewController *c in ((UINavigationController *)vc).viewControllers) if (TPTreeContainsClass(c, cls, depth + 1)) return YES;
    for (UIViewController *c in vc.childViewControllers) if (TPTreeContainsClass(c, cls, depth + 1)) return YES;
    return NO;
}

// After signing in or signing up, Threads 460 shows its first steps in BCNPostOnboardingStepsViewController
// (notification permission, then these same follow suggestions) and only goes on to the feed once the
// suggestions were shown and closed. Blocking them there leaves the user stuck on that page.
static BOOL TPInLoginSteps(UIViewController *vc) {
    static Class cls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cls = NSClassFromString(@"_TtC22BCNPostOnboardingSteps36BCNPostOnboardingStepsViewController"); });
    for (; cls && vc; vc = vc.parentViewController ?: vc.presentingViewController)
        if (TPTreeContainsClass(vc, cls, 0)) return YES;
    return NO;
}

// Dismisses a blocked controller that was presented in a way the present hook did not see.
static void TPDismissIfPresented(UIViewController *me) {
    UIViewController *top = me;
    while (top.parentViewController) top = top.parentViewController;
    if (!top.presentingViewController || TPInLoginSteps(top)) return;
    TPDebug(TPL(@"Follow suggestions hidden"));
    dispatch_async(dispatch_get_main_queue(), ^{ [top dismissViewControllerAnimated:NO completion:nil]; });
}

%group HideFollowSuggest

%hook UIViewController
- (void)presentViewController:(UIViewController *)vc animated:(BOOL)animated completion:(void (^)(void))completion {
    if ((([TPPrefs boolForKey:TPKeyHideFollowSuggest] && TPTreeContainsClass(vc, gTPUserRecsClass, 0))
        || ([TPPrefs boolForKey:TPKeyHideIGConnections] && (TPTreeContainsClass(vc, gTPRecAccountsClass, 0)
            || TPTreeContainsClass(vc, gTPPrefollowClass, 0) || TPTreeContainsClass(vc, gTPPrefollowListClass, 0)
            || TPTreeContainsClass(vc, gTPFollowListPrefollowClass, 0)))) && !TPInLoginSteps(self)) {
        TPDebug(TPL(@"Follow suggestions hidden"));
        if (completion) completion();
        return;
    }
    %orig;
}
%end

%hook _TtC22BCNUserRecommendations36BCNUserRecommendationsViewController
- (void)viewWillAppear:(BOOL)animated {
    %orig;
    if ([TPPrefs boolForKey:TPKeyHideFollowSuggest]) TPDismissIfPresented((UIViewController *)self);
}
%end

%hook _TtC22BCNRecommendedAccounts36BCNRecommendedAccountsViewController
- (void)viewWillAppear:(BOOL)animated {
    %orig;
    if ([TPPrefs boolForKey:TPKeyHideIGConnections]) TPDismissIfPresented((UIViewController *)self);
}
%end

// "Follow your Instagram connections" (with "How it works" and a search bar) is presented as
// BCNFollowListPrefollowViewController in Threads 457; the BCNPrefollowing screens are its siblings.
%hook _TtC13BCNFollowList36BCNFollowListPrefollowViewController
- (void)viewWillAppear:(BOOL)animated {
    %orig;
    if ([TPPrefs boolForKey:TPKeyHideIGConnections]) TPDismissIfPresented((UIViewController *)self);
}
%end

%hook _TtC15BCNPrefollowing29BCNPrefollowingViewController
- (void)viewWillAppear:(BOOL)animated {
    %orig;
    if ([TPPrefs boolForKey:TPKeyHideIGConnections]) TPDismissIfPresented((UIViewController *)self);
}
%end

%hook _TtC15BCNPrefollowing33BCNPrefollowingListViewController
- (void)viewWillAppear:(BOOL)animated {
    %orig;
    if ([TPPrefs boolForKey:TPKeyHideIGConnections]) TPDismissIfPresented((UIViewController *)self);
}
%end

%end

// iOS 26's tab bar slides away based on the distance accumulated in scrollViewDidScroll: and
// scrollViewDidEndScrolling:. Those calls are withheld from the coordinator. The native iOS 26
// tab bar's minimize behavior is also set to never. The bar of older systems is pinned in TPGlass.x.
%group PinTabBar

%hook _TtC26BCNLucentTabBarCoordinator26BCNLucentTabBarCoordinator
- (void)scrollViewDidScroll:(id)scroll {
    if ([TPPrefs boolForKey:TPKeyPinTabBar]) return;
    %orig;
}
- (void)scrollViewDidEndScrolling:(id)scrolling {
    if ([TPPrefs boolForKey:TPKeyPinTabBar]) return;
    %orig;
}
%end

%hook _TtC26BCNLucentTabBarCoordinator31BCNLucentNativeTabBarController
- (void)viewIsAppearing:(BOOL)appearing {
    %orig;
    SEL sel = sel_registerName("setTabBarMinimizeBehavior:");
    if ([TPPrefs boolForKey:TPKeyPinTabBar] && [(id)self respondsToSelector:sel])
        ((void (*)(id, SEL, NSInteger))objc_msgSend)((id)self, sel, 1);
}
%end

%end

// Suggestions are IGListKit sections; returning 0 items hides a section without leaving a gap.
// BCNAYMFSectionController ("Suggested for you") is split by its `placement`:
// 0 home feed, 1 activity, 2 search, 3 profile chaining, 4 / 5 communities.
// 0 and 3 follow Suggested Accounts, 2 follows Search Suggestions, the rest are left alone.
// BCNSuggestedUser is only hidden for surface 1 (shown after following someone).
%group HideFeedSuggestions

%hook _TtC26BCNVerticalsSuggestionUnit43BCNVerticalsSuggestionUnitSectionController
- (long long)numberOfItems { return [TPPrefs boolForKey:TPKeyHideFeedSuggest] ? 0 : %orig; }
%end

%hook _TtC11BCNAYMFUnit24BCNAYMFSectionController
- (long long)numberOfItems {
    if ([TPPrefs boolForKey:TPKeyHideFeedSuggest]) {
        uint8_t *placement = TPIvarAddress(self, "placement");
        if (placement && (*placement == 0 || *placement == 3)) return 0;
    }
    if ([TPPrefs boolForKey:TPKeyHideSearchSuggest]) {
        uint8_t *placement = TPIvarAddress(self, "placement");
        if (placement && *placement == 2) return 0;
    }
    return %orig;
}
%end

%hook _TtC28BCNInterestFeedSuggestedUnit45BCNInterestFeedSuggestedUnitSectionController
- (long long)numberOfItems { return [TPPrefs boolForKey:TPKeyHideFeedSuggest] ? 0 : %orig; }
%end

%hook _TtC16BCNSuggestedUser33BCNSuggestedUserSectionController
- (long long)numberOfItems {
    if ([TPPrefs boolForKey:TPKeyHideFeedSuggest]) {
        uint8_t *surface = TPIvarAddress(self, "surface");
        if (surface && *surface == 1) return 0;
    }
    return %orig;
}
%end

%hook _TtC10BCNProfile20BCNProfileHeaderView
- (CGSize)sizeThatFits:(CGSize)fits {
    if ([TPPrefs boolForKey:TPKeyHideFeedSuggest]) {
        uint8_t *show = TPIvarAddress(self, "showProfileChain");
        if (show) *show = 0;
    }
    return %orig;
}
- (void)layoutSubviews {
    if ([TPPrefs boolForKey:TPKeyHideFeedSuggest]) {
        uint8_t *show = TPIvarAddress(self, "showProfileChain");
        if (show) *show = 0;
    }
    %orig;
}
%end

%hook _TtC18BCNProfileChaining22BCNProfileChainingView
- (CGSize)sizeThatFits:(CGSize)fits {
    if ([TPPrefs boolForKey:TPKeyHideFeedSuggest]) return CGSizeMake(fits.width, 0);
    return %orig;
}
- (void)layoutSubviews {
    %orig;
    ((UIView *)self).hidden = [TPPrefs boolForKey:TPKeyHideFeedSuggest];
}
%end

// "Are you interested in this post?" appears as a row under a post and as a batched section.
%hook _TtC29BCNFeedItemSeeMoreSeeLessCell29BCNFeedItemSeeMoreSeeLessCell
- (CGSize)sizeThatFits:(CGSize)fits {
    if ([TPPrefs boolForKey:TPKeyHidePostFeedback]) return CGSizeMake(fits.width, 0);
    return %orig;
}
- (void)layoutSubviews {
    %orig;
    ((UIView *)self).hidden = [TPPrefs boolForKey:TPKeyHidePostFeedback];
}
%end

// Hiding the row's cell still left its height in the feed: the section keeps the row. The post's
// own view model has a flag that leaves the row out altogether; IGListKit reads the model's
// diff identifier before the rows are built, so the flag is set there.
static void TPForceHideSeeMoreSeeLess(id vm) {
    if (![TPPrefs boolForKey:TPKeyHidePostFeedback]) return;
    uint8_t *hide = TPIvarAddress(vm, "shouldForceHideSeeMoreSeeLessUnit");
    if (hide) *hide = 1;
}

%hook _TtC16BCNPostViewModel16BCNPostViewModel
- (id)diffIdentifier {
    TPForceHideSeeMoreSeeLess(self);
    return %orig;
}
- (BOOL)isEqualToDiffableObject:(id)object {
    TPForceHideSeeMoreSeeLess(self);
    TPForceHideSeeMoreSeeLess(object);
    return %orig;
}
%end

%hook _TtC39BCNFeedBatchedSeeMoreSeeLessSessionUnit56BCNFeedBatchedSeeMoreSeeLessSessionUnitSectionController
- (long long)numberOfItems { return [TPPrefs boolForKey:TPKeyHidePostFeedback] ? 0 : %orig; }
%end

%end

// Threads learns about screenshots and screen recordings through IGScreenshotObserver.
%group BlockScreenshotDetection

%hook IGScreenshotObserver
- (void)_onTakenScreenshot {
    if ([TPPrefs boolForKey:TPKeyBlockScreenshotDetect]) { TPDebug(TPL(@"Screenshot detection blocked")); return; }
    %orig;
}
- (void)_screenCaptureStateDidChange:(id)change {
    if ([TPPrefs boolForKey:TPKeyBlockScreenshotDetect]) return;
    %orig;
}
%end

%end

// Block Analytics. Usage events are collected by FBAnalyticsCoreLogger and uploaded by
// IGAnalyticsNetworkConfigurator. New events are dropped at collection, and anything already
// stored is uploaded through Meta's own FBAnalyticsNoOpNetworkConfigurator, which sends nothing.
// Normal API traffic (login, posting, loading the feed) does not use this path.
static int gTPAnalyticsDropped;

static NSMutableDictionary<NSString *, NSNumber *> *gTPAnaCounts;
static NSMutableDictionary<NSString *, NSDictionary *> *gTPAnaLast;
static NSUInteger gTPAnaTotal;
static const NSUInteger kTPAnaRecentMax = 10;

// Analytics Log. Only names are counted for every event; the latest event object of each kind
// is kept and its payload is only read when the log is opened. Nothing is written to disk.
static void TPRecordAnalytics(id event) {
    if (!event) return;
    NSString *name = nil;
    @try { if ([event respondsToSelector:@selector(eventName)]) name = [event performSelector:@selector(eventName)]; } @catch (__unused id e) {}
    if (![name isKindOfClass:[NSString class]] || !name.length) name = @"(unnamed)";
    @synchronized ([TPPrefs class]) {
        if (!gTPAnaCounts) { gTPAnaCounts = [NSMutableDictionary new]; gTPAnaLast = [NSMutableDictionary new]; }
        gTPAnaTotal++;
        gTPAnaCounts[name] = @(gTPAnaCounts[name].unsignedIntegerValue + 1);
        if (gTPAnaLast[name] || gTPAnaLast.count < 100)
            gTPAnaLast[name] = @{ @"t": [NSDate date], @"n": name, @"e": event };
    }
}

static NSString *TPAnaPayloadString(id event) {
    id payload = nil;
    @try { if ([event respondsToSelector:@selector(eventPayload)]) payload = [event performSelector:@selector(eventPayload)]; } @catch (__unused id e) {}
    if (!payload) return @"{}";
    NSString *s = nil;
    if ([NSJSONSerialization isValidJSONObject:payload]) {
        NSData *d = [NSJSONSerialization dataWithJSONObject:payload options:NSJSONWritingSortedKeys error:nil];
        if (d) s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    }
    if (!s) s = [payload description];
    if (s.length > 600) s = [[s substringToIndex:600] stringByAppendingString:@"…"];
    return s;
}

// Plain-language descriptions, observed from real Threads traffic. Unknown names fall back to a
// word-by-word translation, which is skipped when more than half the words are unknown.
static NSDictionary<NSString *, NSArray<NSString *> *> *TPAnaKnownEvents(void) {
    static NSDictionary *d; static dispatch_once_t once;
    dispatch_once(&once, ^{ d = @{
        @"navigation":                       @[@"切換頁面", @"Page navigation"],
        @"time_spent_bit_array":             @[@"使用時長（逐秒記錄）", @"Time spent (per second)"],
        @"time_spent":                       @[@"使用時長", @"Time spent"],
        @"app_state":                        @[@"App 前景／背景切換", @"App foreground/background"],
        @"perf":                             @[@"效能紀錄（圖片、影片、動態的載入速度與網路狀況）", @"Performance (load times of images, videos, feed, and network)"],
        @"client_event":                     @[@"一般操作紀錄", @"General client event"],
        @"impression":                       @[@"內容出現在畫面上", @"Content shown on screen"],
        @"vpv":                              @[@"內容在畫面上停留的時間", @"How long content stayed on screen"],
        @"video_should_start":               @[@"影片準備播放", @"Video about to play"],
        @"video_started_playing":            @[@"影片開始播放", @"Video started"],
        @"video_paused":                     @[@"影片暫停", @"Video paused"],
        @"video_exited":                     @[@"離開影片", @"Left video"],
        @"video_displayed":                  @[@"影片出現在畫面上", @"Video shown on screen"],
        @"qe_exposure":                      @[@"實驗分組紀錄（你被分到哪個測試版本）", @"Experiment exposure (which test group you're in)"],
        @"ig_qe_exposure":                   @[@"實驗分組紀錄（你被分到哪個測試版本）", @"Experiment exposure (which test group you're in)"],
        @"gk_exposure":                      @[@"功能開關檢查紀錄", @"Feature gate check"],
        @"mobile_network_stats":             @[@"網路連線品質", @"Network quality"],
        @"cold_start":                       @[@"App 冷啟動速度", @"App cold start time"],
        @"warm_start":                       @[@"App 熱啟動速度", @"App warm start time"],
        @"memory_warning":                   @[@"記憶體不足警告", @"Low memory warning"],
        @"push_notification_received":       @[@"收到推播通知", @"Push notification received"],
        @"notification_open":                @[@"點開通知", @"Notification opened"],
        @"search":                           @[@"搜尋", @"Search"],
        @"like":                             @[@"按讚", @"Like"],
        @"unlike":                           @[@"收回讚", @"Unlike"],
        @"follow_button_tapped":             @[@"點了追蹤按鈕", @"Follow button tapped"],
        @"mobile_config_exposure_log":       @[@"伺服器設定值讀取紀錄（記錄 App 套用了哪些遠端設定）", @"Remote config exposure (which server settings the app used)"],
        @"mobile_config_param_access_without_exposure": @[@"伺服器設定值讀取（未分組）", @"Remote config read (no exposure)"],
        @"privacy_flow_trigger_event":       @[@"隱私相關流程觸發紀錄", @"Privacy flow triggered"],
        @"ig_time_spent_action":             @[@"使用時長（依操作記錄）", @"Time spent (by action)"],
        @"ig_time_spent_screen_time":        @[@"使用時長（各畫面停留時間）", @"Time spent (per screen)"],
        @"instagram_ad_delivery":            @[@"廣告投放紀錄", @"Ad delivery"],
        @"enigma_ios_event":                 @[@"廣告成效追蹤", @"Ad performance tracking"],
        @"odin_features":                    @[@"裝置與使用狀態數值（網路、啟動方式等，用於預測與推薦）", @"Device and usage signals (network, launch type, used for prediction)"],
        @"app_installations":                @[@"已安裝的 Meta App（是否裝了 Instagram、Facebook 等）", @"Installed Meta apps (Instagram, Facebook, etc.)"],
        @"badging_event":                    @[@"通知紅點／數字標記", @"Notification badge"],
        @"push_notification_setting":        @[@"推播通知設定狀態", @"Push notification settings"],
        @"instagram_organic_impression":    @[@"一般串文（非廣告）出現在畫面上", @"Regular (non-ad) post shown on screen"],
        @"instagram_organic_vpvd_imp":      @[@"一般串文在畫面上停留的時間", @"How long a regular post stayed on screen"],
        @"threads_media_header_context_impression": @[@"串文上方的話題標籤（例如相關熱門話題）出現在畫面上", @"Topic label above a post (e.g. related trend) shown"],
        @"client_registration_initiated":   @[@"App 向伺服器登記裝置", @"App registering the device with the server"],
        @"fx_upsells_product":              @[@"帳號管理中心的跨 App 推廣（例如連結 Instagram、Facebook）", @"Accounts Center cross-app promotion (e.g. linking Instagram, Facebook)"],
        @"instagram_two_measurement_debugging_signal": @[@"串文曝光追蹤訊號（含追蹤碼與串文編號）", @"Post impression tracking signal (tracking token, post ID)"],
        @"media_playback_compound":         @[@"影片播放過程紀錄（準備、開始、暫停、緩衝等）", @"Video playback log (prepare, start, pause, buffering)"],
        @"media_playback_compound_fast":    @[@"影片播放過程紀錄（即時版）", @"Video playback log (real-time)"],
        @"barcelona_permalink_action":      @[@"串文頁的操作（進入、離開、看到哪裡）", @"Post page actions (enter, exit, how far you read)"],
        @"barcelona_media_viewer_entry":    @[@"進入全螢幕檢視圖片或影片", @"Opened full-screen media viewer"],
        @"barcelona_media_viewer_exit":     @[@"離開全螢幕檢視圖片或影片", @"Closed full-screen media viewer"],
        @"barcelona_post_tap":              @[@"點擊串文", @"Tapped a post"],
        @"client_registration_request_sent": @[@"裝置登記：請求已送出", @"Device registration: request sent"],
        @"client_registration_response_received": @[@"裝置登記：收到回應", @"Device registration: response received"],
        @"client_registration_failure":     @[@"裝置登記失敗", @"Device registration failed"],
        @"client_registration_token_obtained_from_provider": @[@"裝置登記：從系統取得推播權杖", @"Device registration: push token obtained"],
        @"instagram_media_metrics":         @[@"圖片與影片的載入、顯示數據", @"Media load and display metrics"],
        @"instagram_client_delivery_funnel_start": @[@"動態內容載入流程開始（這次送來哪些串文）", @"Feed delivery started (which posts were served)"],
        @"instagram_client_delivery_funnel_end": @[@"動態內容載入流程結束", @"Feed delivery finished"],
        @"bcn_press_location_event":        @[@"點擊位置紀錄（點了畫面哪裡）", @"Tap location (where on screen you tapped)"],
        @"ads_tracking_status":             @[@"廣告追蹤授權狀態（iOS「允許 App 要求追蹤」）", @"Ad tracking permission (iOS App Tracking Transparency)"],
        @"apple_ad_services_token":         @[@"Apple 廣告歸因權杖（是否透過廣告安裝 Threads）", @"Apple ad attribution token (whether you installed via an ad)"],
        @"fx_access_library":               @[@"帳號管理中心存取紀錄", @"Accounts Center access"],
        @"threads_recommended_entity_impression": @[@"推薦內容（例如相關標籤）出現在畫面上", @"Recommended item (e.g. related tags) shown"],
        @"threads_badge_click":             @[@"點擊通知紅點", @"Tapped a notification badge"],
        @"save_sso_nonce_key_chain_success": @[@"登入憑證已存入鑰匙圈", @"Login token saved to Keychain"],
        @"cats_device_identifiers_reliability_ig": @[@"裝置識別碼一致性檢查", @"Device identifier consistency check"],
        @"instagram_device_ids":            @[@"裝置識別碼回報", @"Device identifiers"],
        @"appjobs_ios_job_finished":        @[@"背景工作完成", @"Background job finished"],
        @"screen_time_service_init":        @[@"使用時長統計服務啟動", @"Screen time tracking started"],
        @"device_permissions_external":     @[@"系統權限狀態（相機、相簿、定位等）", @"System permissions (camera, photos, location, etc.)"],
        @"threads_author_badge_impression": @[@"作者旁的標章（例如認證徽章）出現在畫面上", @"Author badge (e.g. verified) shown"],
        @"instagram_organic_carousel_vpvd_imp": @[@"多圖串文在畫面上停留的時間", @"How long a multi-photo post stayed on screen"],
        @"instagram_organic_sub_impression": @[@"多圖串文裡的單張圖片出現在畫面上", @"Single photo in a multi-photo post shown"],
        @"instagram_organic_like":          @[@"按讚（一般串文）", @"Liked a regular post"],
        @"instagram_organic_unlike":        @[@"收回讚（一般串文）", @"Unliked a regular post"],
        @"instagram_organic_brand_profile": @[@"瀏覽品牌或創作者帳號", @"Viewed a brand or creator account"],
        @"ig_profile_action":               @[@"個人檔案頁的操作（進入、追蹤、點擊等）", @"Profile page actions (open, follow, taps)"],
        @"threads_profile_tag_impression":  @[@"個人檔案上的標籤出現在畫面上", @"Profile tag shown"],
        @"threads_profile_tag_unit_impression": @[@"個人檔案的標籤區塊出現在畫面上", @"Profile tag section shown"],
        @"threads_monthly_views_impression": @[@"個人檔案的每月瀏覽次數出現在畫面上", @"Monthly views on a profile shown"],
        @"threads_message_cta_impression":  @[@"「傳送訊息」按鈕出現在畫面上", @"Message button shown"],
        @"threads_spoiler_reveal_tap":      @[@"點開被遮住的防雷內容", @"Revealed spoiler content"],
        @"barcelona_growth_integration_impression": @[@"推廣區塊出現在畫面上（例如邀請好友、跨 App 推廣）", @"Growth promotion shown (e.g. invite friends, cross-app)"],
        @"instagram_session_throughput":    @[@"本次使用期間的資料傳輸量", @"Data transferred this session"],
        @"igfeeditemtracker_igusersession_leak_analysis_event_reported": @[@"記憶體洩漏檢測回報（開發除錯用）", @"Memory leak check (debugging)"],
        @"threads_feed_menu_button_impression": @[@"動態串文的「⋯」選單按鈕出現在畫面上", @"Post \"…\" menu button shown in feed"],
    }; });
    return d;
}

static NSDictionary<NSString *, NSArray<NSString *> *> *TPAnaWords(void) {
    static NSDictionary *d; static dispatch_once_t once;
    dispatch_once(&once, ^{ d = @{
        @"feed": @[@"動態", @"feed"], @"timeline": @[@"動態", @"feed"], @"home": @[@"首頁", @"home"],
        @"item": @[@"項目", @"item"], @"post": @[@"串文", @"post"], @"posts": @[@"串文", @"posts"],
        @"thread": @[@"串文", @"thread"], @"text": @[@"文字", @"text"], @"reply": @[@"回覆", @"reply"],
        @"replies": @[@"回覆", @"replies"], @"comment": @[@"留言", @"comment"], @"repost": @[@"轉發", @"repost"],
        @"quote": @[@"引用", @"quote"], @"profile": @[@"個人檔案", @"profile"], @"user": @[@"使用者", @"user"],
        @"account": @[@"帳號", @"account"], @"search": @[@"搜尋", @"search"], @"activity": @[@"動態通知頁", @"activity"],
        @"notification": @[@"通知", @"notification"], @"notifications": @[@"通知", @"notifications"],
        @"push": @[@"推播", @"push"], @"inbox": @[@"收件匣", @"inbox"], @"direct": @[@"私訊", @"DM"],
        @"dm": @[@"私訊", @"DM"], @"message": @[@"訊息", @"message"], @"messaging": @[@"訊息", @"messaging"],
        @"slide": @[@"私訊", @"DM"], @"media": @[@"媒體", @"media"], @"image": @[@"圖片", @"image"],
        @"photo": @[@"相片", @"photo"], @"video": @[@"影片", @"video"], @"carousel": @[@"多圖", @"carousel"],
        @"link": @[@"連結", @"link"], @"url": @[@"網址", @"URL"], @"tab": @[@"分頁", @"tab"],
        @"composer": @[@"發文畫面", @"composer"], @"compose": @[@"發文", @"compose"], @"camera": @[@"相機", @"camera"],
        @"keyboard": @[@"鍵盤", @"keyboard"], @"sheet": @[@"選單", @"sheet"], @"menu": @[@"選單", @"menu"],
        @"button": @[@"按鈕", @"button"], @"dialog": @[@"對話框", @"dialog"], @"nux": @[@"新手提示", @"onboarding tip"],
        @"suggested": @[@"推薦", @"suggested"], @"recommendation": @[@"推薦", @"recommendation"], @"recs": @[@"推薦", @"recs"],
        @"aymf": @[@"為你推薦", @"suggested for you"], @"community": @[@"社群", @"community"], @"topic": @[@"主題", @"topic"],
        @"tag": @[@"標籤", @"tag"], @"hashtag": @[@"主題標籤", @"hashtag"], @"ad": @[@"廣告", @"ad"], @"ads": @[@"廣告", @"ads"],
        @"sponsored": @[@"贊助內容", @"sponsored"], @"story": @[@"限時動態", @"story"], @"reel": @[@"短片", @"reel"],
        @"session": @[@"使用期間", @"session"], @"app": @[@"App", @"app"], @"page": @[@"頁面", @"page"],
        @"screen": @[@"畫面", @"screen"], @"view": @[@"畫面", @"view"], @"settings": @[@"設定", @"settings"],
        @"impression": @[@"曝光（出現在畫面上）", @"impression"], @"impressions": @[@"曝光", @"impressions"],
        @"vpv": @[@"停留時間", @"view time"], @"viewport": @[@"可見範圍", @"viewport"], @"visible": @[@"可見", @"visible"],
        @"tap": @[@"點擊", @"tap"], @"tapped": @[@"點擊", @"tapped"], @"click": @[@"點擊", @"click"], @"clicked": @[@"點擊", @"clicked"],
        @"press": @[@"按下", @"press"], @"long": @[@"長", @"long"], @"swipe": @[@"滑動", @"swipe"], @"scroll": @[@"捲動", @"scroll"],
        @"open": @[@"開啟", @"open"], @"opened": @[@"開啟", @"opened"], @"close": @[@"關閉", @"close"], @"closed": @[@"關閉", @"closed"],
        @"dismiss": @[@"關閉", @"dismiss"], @"show": @[@"顯示", @"show"], @"shown": @[@"顯示", @"shown"], @"hide": @[@"隱藏", @"hide"],
        @"display": @[@"顯示", @"display"], @"displayed": @[@"顯示", @"displayed"], @"render": @[@"繪製", @"render"],
        @"like": @[@"按讚", @"like"], @"unlike": @[@"收回讚", @"unlike"], @"share": @[@"分享", @"share"], @"copy": @[@"複製", @"copy"],
        @"follow": @[@"追蹤", @"follow"], @"unfollow": @[@"取消追蹤", @"unfollow"], @"mute": @[@"靜音", @"mute"], @"block": @[@"封鎖", @"block"],
        @"save": @[@"儲存", @"save"], @"send": @[@"送出", @"send"], @"sent": @[@"已送出", @"sent"], @"receive": @[@"收到", @"receive"],
        @"received": @[@"收到", @"received"], @"read": @[@"已讀", @"read"], @"seen": @[@"看過", @"seen"], @"typing": @[@"輸入中", @"typing"],
        @"play": @[@"播放", @"play"], @"playing": @[@"播放", @"playing"], @"pause": @[@"暫停", @"pause"], @"paused": @[@"暫停", @"paused"],
        @"start": @[@"開始", @"start"], @"started": @[@"開始", @"started"], @"end": @[@"結束", @"end"], @"ended": @[@"結束", @"ended"],
        @"exit": @[@"離開", @"exit"], @"exited": @[@"離開", @"exited"], @"enter": @[@"進入", @"enter"], @"navigation": @[@"切換頁面", @"navigation"],
        @"load": @[@"載入", @"load"], @"loaded": @[@"載入完成", @"loaded"], @"loading": @[@"載入中", @"loading"], @"fetch": @[@"讀取", @"fetch"],
        @"refresh": @[@"重新整理", @"refresh"], @"prefetch": @[@"預先載入", @"prefetch"], @"download": @[@"下載", @"download"],
        @"upload": @[@"上傳", @"upload"], @"request": @[@"請求", @"request"], @"response": @[@"回應", @"response"],
        @"success": @[@"成功", @"success"], @"succeeded": @[@"成功", @"succeeded"], @"fail": @[@"失敗", @"fail"],
        @"failed": @[@"失敗", @"failed"], @"failure": @[@"失敗", @"failure"], @"error": @[@"錯誤", @"error"], @"cancel": @[@"取消", @"cancel"],
        @"login": @[@"登入", @"login"], @"logout": @[@"登出", @"logout"], @"switch": @[@"切換", @"switch"], @"edit": @[@"編輯", @"edit"],
        @"delete": @[@"刪除", @"delete"], @"report": @[@"檢舉", @"report"], @"translate": @[@"翻譯", @"translate"],
        @"time": @[@"時間", @"time"], @"spent": @[@"花費", @"spent"], @"duration": @[@"時長", @"duration"], @"perf": @[@"效能", @"performance"],
        @"performance": @[@"效能", @"performance"], @"latency": @[@"延遲", @"latency"], @"frame": @[@"畫面格", @"frame"],
        @"frames": @[@"畫面格", @"frames"], @"drop": @[@"掉格", @"drop"], @"dropped": @[@"掉格", @"dropped"], @"memory": @[@"記憶體", @"memory"],
        @"network": @[@"網路", @"network"], @"cache": @[@"快取", @"cache"], @"cold": @[@"冷", @"cold"], @"warm": @[@"熱", @"warm"],
        @"startup": @[@"啟動", @"startup"], @"launch": @[@"啟動", @"launch"], @"foreground": @[@"回到前景", @"foreground"],
        @"background": @[@"進入背景", @"background"], @"state": @[@"狀態", @"state"], @"battery": @[@"電池", @"battery"],
        @"device": @[@"裝置", @"device"], @"bandwidth": @[@"頻寬", @"bandwidth"], @"connection": @[@"連線", @"connection"],
        @"qe": @[@"實驗", @"experiment"], @"exposure": @[@"分組紀錄", @"exposure"], @"experiment": @[@"實驗", @"experiment"],
        @"gk": @[@"功能開關", @"feature gate"], @"config": @[@"設定值", @"config"], @"sync": @[@"同步", @"sync"],
        @"count": @[@"次數", @"count"], @"stats": @[@"統計", @"stats"], @"event": @[@"事件", @"event"], @"events": @[@"事件", @"events"],
        @"bit": @[@"逐秒", @"bit"], @"array": @[@"記錄", @"array"], @"client": @[@"用戶端", @"client"], @"server": @[@"伺服器", @"server"],
        @"bloks": @[@"介面元件", @"UI component"], @"mobile": @[@"行動裝置", @"mobile"], @"log": @[@"紀錄", @"log"],
        @"param": @[@"參數", @"parameter"], @"access": @[@"讀取", @"access"], @"without": @[@"未", @"without"],
        @"trigger": @[@"觸發", @"trigger"], @"flow": @[@"流程", @"flow"], @"privacy": @[@"隱私", @"privacy"],
        @"installations": @[@"安裝", @"installations"], @"install": @[@"安裝", @"install"], @"badging": @[@"紅點標記", @"badge"],
        @"badge": @[@"紅點標記", @"badge"], @"setting": @[@"設定", @"setting"], @"delivery": @[@"投放", @"delivery"],
        @"action": @[@"操作", @"action"],
        @"organic": @[@"一般內容", @"organic"], @"vpvd": @[@"停留時間", @"view time"], @"imp": @[@"曝光", @"impression"],
        @"registration": @[@"登記", @"registration"], @"initiated": @[@"開始", @"initiated"], @"upsells": @[@"推廣", @"promotion"],
        @"upsell": @[@"推廣", @"promotion"], @"product": @[@"產品", @"product"], @"header": @[@"上方標籤", @"header"],
        @"context": @[@"情境", @"context"], @"trend": @[@"熱門話題", @"trend"], @"trends": @[@"熱門話題", @"trends"], @"component": @[@"元件", @"component"], @"graphql": @[@"資料請求", @"data request"],
    }; });
    return d;
}

static NSString *TPAnaDescribe(NSString *name, BOOL zh) {
    NSUInteger li = zh ? 0 : 1;
    NSString *low = name.lowercaseString;
    NSArray *known = TPAnaKnownEvents()[low];
    if (known) return known[li];
    NSArray *parts = [low componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"_:.-/ "]];
    NSMutableArray *out = [NSMutableArray new];
    NSUInteger hit = 0, total = 0;
    for (NSString *w in parts) {
        if (!w.length) continue;
        if ([@[@"ig", @"instagram", @"barcelona", @"bcn", @"xth", @"fb", @"meta", @"textapp", @"ios", @"threads"] containsObject:w]) continue;
        total++;
        NSArray *t = TPAnaWords()[w];
        if (t) { hit++; if (![out.lastObject isEqualToString:t[li]]) [out addObject:t[li]]; }
    }
    if (!hit || hit * 2 < total) return nil;
    return [out componentsJoinedByString:zh ? @"・" : @" · "];
}

NSString *TPAnalyticsLogReport(void) {
    NSDictionary *counts; NSArray *recent; NSUInteger total;
    @synchronized ([TPPrefs class]) { counts = [gTPAnaCounts copy]; recent = [gTPAnaLast.allValues sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [b[@"t"] compare:a[@"t"]]; }]; total = gTPAnaTotal; }
    if (!total) return nil;
    // Event descriptions exist in Traditional Chinese and English. Traditional Chinese is used for
    // zh-Hant, converted for zh-Hans; Japanese, Korean and the rest get English.
    NSString *te = TPL(@"Top Events");
    BOOL zh = [te isEqualToString:@"事件排行"];
    BOOL hans = zh && [TPL(@"Unknown") isEqualToString:@"无法识别"];
    BOOL blocking = [TPPrefs boolForKey:TPKeyBlockAnalytics];
    NSMutableString *r = [NSMutableString stringWithFormat:@"ThreadsPulse %@\n\n", TP_VERSION];
    [r appendFormat:@"%@\n", blocking ? TPL(@"Block Analytics: On") : TPL(@"Block Analytics: Off")];
    [r appendFormat:@"%@\n", blocking ? TPL(@"Nothing below was sent") : TPL(@"Everything below was sent")];
    [r appendFormat:TPL(@"%lu events while using the app (%lu types)"), (unsigned long)total, (unsigned long)counts.count];
    [r appendFormat:@"\n\n【%@】\n", TPL(@"Top Events")];
    NSArray *names = [counts keysSortedByValueUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) { return [b compare:a]; }];
    NSUInteger i = 0;
    for (NSString *n in names) {
        if (i++ >= 60) { [r appendFormat:TPL(@"…and %lu more types"), (unsigned long)(names.count - 60)]; [r appendString:@"\n"]; break; }
        NSString *desc = TPAnaDescribe(n, zh);
        if (desc && hans) desc = [desc stringByApplyingTransform:@"Hant-Hans" reverse:NO] ?: desc;
        if (!desc) desc = TPL(@"Unknown");
        [r appendFormat:@"\n%@\n%@ · %@\n", desc, [NSString stringWithFormat:TPL(@"%@ times"), counts[n]], n];
    }
    [r appendFormat:@"\n【%@】\n%@\n", TPL(@"Recent Events"), TPL(@"Latest one of each type")];
    NSDateFormatter *f = [NSDateFormatter new]; f.dateFormat = @"HH:mm:ss";
    for (NSDictionary *it in [recent subarrayWithRange:NSMakeRange(0, MIN(recent.count, kTPAnaRecentMax))]) {
        NSString *desc = TPAnaDescribe(it[@"n"], zh);
        if (desc && hans) desc = [desc stringByApplyingTransform:@"Hant-Hans" reverse:NO] ?: desc;
        [r appendFormat:@"\n%@ %@\n%@%@\n", [f stringFromDate:it[@"t"]], desc ?: it[@"n"],
                        desc ? [it[@"n"] stringByAppendingString:@"\n"] : @"", TPAnaPayloadString(it[@"e"])];
    }
    [r appendFormat:@"\n%@", TPL(@"Contains your user ID and post IDs. Check before sharing.")];
    return r;
}

%group BlockAnalytics

%hook FBAnalyticsCoreLogger
- (void)_captureAnalyticsEvent:(id)event {
    BOOL block = [TPPrefs boolForKey:TPKeyBlockAnalytics];
    TPRecordAnalytics(event);
    if (block) { __sync_fetch_and_add(&gTPAnalyticsDropped, 1); return; }
    %orig;
}
- (BOOL)_captureAnalyticsEventForBatchUpload:(id)event {
    if ([TPPrefs boolForKey:TPKeyBlockAnalytics]) return YES;
    return %orig;
}
- (BOOL)_shouldStreamEvent:(id)event {
    if ([TPPrefs boolForKey:TPKeyBlockAnalytics]) return NO;
    return %orig;
}
%end

%end

typedef BOOL (*TPPerformIMP)(id, SEL, id, void *);
static TPPerformIMP orig_TPAnalyticsPerform, noop_TPAnalyticsPerform;
static BOOL tp_AnalyticsPerform(id self, SEL _cmd, id context, void *requestContext) {
    if (noop_TPAnalyticsPerform && [TPPrefs boolForKey:TPKeyBlockAnalytics])
        return noop_TPAnalyticsPerform(self, _cmd, context, requestContext);
    return orig_TPAnalyticsPerform(self, _cmd, context, requestContext);
}

// The upload method takes a large struct, passed by pointer on arm64, so the replacement is
// only installed when both implementations have identical type encodings.
static void TPInstallAnalyticsUploadBlock(void) {
    SEL sel = NSSelectorFromString(@"performRequestWithContext:requestContext:");
    Class noop = objc_getClass("FBAnalyticsNoOpNetworkConfigurator");
    Class real = objc_getClass("IGAnalyticsNetworkConfigurator");
    Method nm = noop ? class_getInstanceMethod(noop, sel) : NULL;
    Method rm = real ? class_getInstanceMethod(real, sel) : NULL;
    if (!nm || !rm || method_getImplementation(nm) == method_getImplementation(rm)) return;
    if (strcmp(method_getTypeEncoding(nm), method_getTypeEncoding(rm)) != 0) return;
    noop_TPAnalyticsPerform = (TPPerformIMP)method_getImplementation(nm);
    orig_TPAnalyticsPerform = (TPPerformIMP)method_setImplementation(rm, (IMP)tp_AnalyticsPerform);
}

// Links in posts and bios go through BCNLinkHandlerImpl (an ObjC protocol, so calls use ObjC
// dispatch). threads.com / threads.net and non-web links keep the default behavior.
static NSURL *TPExternalBrowserURL(id url) {
    if (![TPPrefs boolForKey:TPKeyExternalBrowser] || ![url isKindOfClass:[NSURL class]]) return nil;
    NSURL *target = url;
    NSURLComponents *c = [NSURLComponents componentsWithURL:target resolvingAgainstBaseURL:NO];
    if (c && [TPURLCleaner isRedirectHost:c.host]) {
        for (NSURLQueryItem *q in c.queryItems)
            if ([q.name isEqualToString:@"u"] && q.value.length) { NSURL *inner = [NSURL URLWithString:q.value]; if (inner) target = inner; break; }
    }
    NSString *scheme = target.scheme.lowercaseString;
    if (![scheme isEqualToString:@"http"] && ![scheme isEqualToString:@"https"]) return nil;
    NSString *host = target.host.lowercaseString ?: @"";
    for (NSString *own in @[@"threads.net", @"threads.com"])
        if ([host isEqualToString:own] || [host hasSuffix:[@"." stringByAppendingString:own]]) return nil;
    return [TPURLCleaner cleanURL:target];
}

static BOOL TPOpenExternally(id url) {
    NSURL *target = TPExternalBrowserURL(url);
    if (!target) return NO;
    [[UIApplication sharedApplication] openURL:target options:@{} completionHandler:nil];
    return YES;
}

%group ExternalBrowser

%hook _TtC20BCNLinkHandlerPlugin18BCNLinkHandlerImpl
- (void)handleLinkWithURL:(id)url containerModule:(id)module presenter:(id)presenter {
    if (TPOpenExternally(url)) return;
    %orig;
}
- (void)handleLinkWithURL:(id)url rawURL:(id)rawURL linkProtectionMetadata:(id)metadata mediaPk:(id)pk mediaAuthorPk:(id)authorPk linkTapLocation:(long long)location containerModule:(id)module sponsoredPostInfo:(id)info rankingInfoToken:(id)token presenter:(id)presenter contextualLoggingParameters:(id)parameters clickSource:(unsigned long long)source animationViewProvider:(id)provider {
    if (TPOpenExternally(url)) return;
    %orig;
}
%end

%end

// Profile header buttons are lazy properties of BCNProfileViewController:
// $__lazy_storage_$_searchButton and $__lazy_storage_$_appSwitcherButton (Instagram).
// Outside a stack view the remaining buttons are shifted with a transform. When both are
// hidden, a button that would be shifted twice takes the larger shift, not the sum.
static const void *kTPHiddenProfileViewsKey = &kTPHiddenProfileViewsKey;

static UIView *TPIGButtonSlot(UIView *button) {
    UIView *v = button;
    while (v.superview && ![v.superview isKindOfClass:[UIStackView class]] && v.superview.subviews.count == 1) v = v.superview;
    return v;
}

static const void *kTPShiftedViewsKey = &kTPShiftedViewsKey;

static void TPResetShifted(UIViewController *vc) {
    for (TPWeakBox *box in (NSArray *)objc_getAssociatedObject(vc, kTPShiftedViewsKey)) {
        UIView *v = box.object;
        if (v) v.transform = CGAffineTransformIdentity;
    }
    objc_setAssociatedObject(vc, kTPShiftedViewsKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static UIView *TPProfileButton(UIViewController *vc, const char *ivar) {
    Ivar iv = class_getInstanceVariable(object_getClass(vc), ivar);
    UIView *b = iv ? object_getIvar(vc, iv) : nil;
    return [b isKindOfClass:[UIView class]] && b.superview ? b : nil;
}

static void TPApplyHideIGButton(UIViewController *vc) {
    for (TPWeakBox *box in (NSArray *)objc_getAssociatedObject(vc, kTPHiddenProfileViewsKey)) ((UIView *)box.object).hidden = NO;
    objc_setAssociatedObject(vc, kTPHiddenProfileViewsKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    TPResetShifted(vc);

    NSMutableArray<UIView *> *slots = [NSMutableArray array];
    if ([TPPrefs boolForKey:TPKeyHideIGButton]) { UIView *b = TPProfileButton(vc, "$__lazy_storage_$_appSwitcherButton"); if (b) [slots addObject:TPIGButtonSlot(b)]; }
    if ([TPPrefs boolForKey:TPKeyHideProfileSearch]) { UIView *b = TPProfileButton(vc, "$__lazy_storage_$_searchButton"); if (b) [slots addObject:TPIGButtonSlot(b)]; }
    if (!slots.count) return;

    NSMutableArray *hiddenBoxes = [NSMutableArray array];
    for (UIView *slot in slots) {
        slot.hidden = YES;
        TPWeakBox *box = [TPWeakBox new]; box.object = slot; [hiddenBoxes addObject:box];
    }
    objc_setAssociatedObject(vc, kTPHiddenProfileViewsKey, hiddenBoxes, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    NSMapTable<UIView *, NSNumber *> *shift = [NSMapTable weakToStrongObjectsMapTable];
    for (UIView *slot in slots) {
        if (!slot.superview || [slot.superview isKindOfClass:[UIStackView class]]) continue;
        CGRect f = slot.frame;
        NSMutableArray<UIView *> *left = [NSMutableArray array], *right = [NSMutableArray array];
        CGFloat leftEdge = -CGFLOAT_MAX, rightEdge = CGFLOAT_MAX;
        for (UIView *v in slot.superview.subviews) {
            if ([slots containsObject:v] || v.hidden || v.alpha < 0.01) continue;
            CGRect g = v.frame;
            if (g.size.width > 100 || g.size.height > 100) continue;
            if (CGRectGetMaxY(g) <= CGRectGetMinY(f) || CGRectGetMinY(g) >= CGRectGetMaxY(f)) continue;
            if (CGRectGetMaxX(g) <= CGRectGetMinX(f) + 1) { [left addObject:v]; leftEdge = MAX(leftEdge, CGRectGetMaxX(g)); }
            else if (CGRectGetMinX(g) >= CGRectGetMaxX(f) - 1) { [right addObject:v]; rightEdge = MIN(rightEdge, CGRectGetMinX(g)); }
        }
        NSArray *movers; CGFloat dx;
        if (left.count) { movers = left; dx = CGRectGetMaxX(f) - leftEdge; }
        else if (right.count) { movers = right; dx = CGRectGetMinX(f) - rightEdge; }
        else continue;
        for (UIView *v in movers) {
            double prev = [[shift objectForKey:v] doubleValue];
            if (fabs(dx) > fabs(prev)) [shift setObject:@(dx) forKey:v];
        }
    }
    NSMutableArray *boxes = [NSMutableArray array];
    for (UIView *v in shift) {
        v.transform = CGAffineTransformMakeTranslation([[shift objectForKey:v] doubleValue], 0);
        TPWeakBox *b = [TPWeakBox new]; b.object = v; [boxes addObject:b];
    }
    objc_setAssociatedObject(vc, kTPShiftedViewsKey, boxes, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

%group HideIGButton

%hook _TtC10BCNProfile24BCNProfileViewController
- (void)viewDidLayoutSubviews {
    %orig;
    TPApplyHideIGButton((UIViewController *)self);
}
%end

%end

// Long-press on the Home tab. Every tab long-press (e.g. switching accounts on the profile tab)
// goes through handleTabBarLongPress:; only presses that begin on the first tab are taken.
static void TPCollectTabButtons(UIView *v, NSMutableArray<UIView *> *out, int depth) {
    if (depth > 8) return;
    for (UIView *s in v.subviews) {
        NSString *cls = NSStringFromClass([s class]);
        if (!s.hidden && s.alpha > 0.01 && ([cls containsString:@"TabButton"] || [cls containsString:@"TabBarButton"])) [out addObject:s];
        else TPCollectTabButtons(s, out, depth + 1);
    }
}

static BOOL TPIsHomeTabPress(UIGestureRecognizer *g) {
    UIView *bar = g.view;
    if (!bar) return NO;
    CGPoint p = [g locationInView:bar];
    BOOL rtl = bar.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    NSMutableArray<UIView *> *buttons = [NSMutableArray array];
    TPCollectTabButtons(bar, buttons, 0);
    if (buttons.count >= 2) {
        [buttons sortUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
            CGFloat ax = [a convertPoint:CGPointZero toView:bar].x, bx = [b convertPoint:CGPointZero toView:bar].x;
            return ax < bx ? NSOrderedAscending : ax > bx ? NSOrderedDescending : NSOrderedSame;
        }];
        UIView *home = rtl ? buttons.lastObject : buttons.firstObject;
        CGRect f = [home convertRect:home.bounds toView:bar];
        return p.x >= CGRectGetMinX(f) && p.x <= CGRectGetMaxX(f);
    }
    NSUInteger n = [bar isKindOfClass:[UITabBar class]] && ((UITabBar *)bar).items.count ? ((UITabBar *)bar).items.count : 5;
    CGFloat cell = bar.bounds.size.width / n;
    return rtl ? p.x >= bar.bounds.size.width - cell : p.x <= cell;
}

static const void *kTPHomePressKey = &kTPHomePressKey;

%group HomeLongPress

%hook _TtC26BCNLucentTabBarCoordinator26BCNLucentTabBarCoordinator
- (void)handleTabBarLongPress:(UIGestureRecognizer *)press {
    BOOL began = [press isKindOfClass:[UIGestureRecognizer class]] && press.state == UIGestureRecognizerStateBegan;
    if (![TPPrefs boolForKey:TPKeyHomeLongPress] || ![press isKindOfClass:[UIGestureRecognizer class]]) {
        if (began) TPDebug([NSString stringWithFormat:@"%@: %@", TPL(@"Long-press tab"), TPL(@"feature is off")]);
        %orig; return;
    }
    if (began) {
        NSMutableArray<UIView *> *buttons = [NSMutableArray array];
        TPCollectTabButtons(press.view, buttons, 0);
        BOOL home = TPIsHomeTabPress(press);
        TPDebug([NSString stringWithFormat:@"%@: %@ (%@ %lu · x %.0f / %.0f)", TPL(@"Long-press tab"),
                 TPL(home ? @"Home tab" : @"not the Home tab"), NSStringFromClass([press.view class]),
                 (unsigned long)buttons.count, [press locationInView:press.view].x, press.view.bounds.size.width]);
        objc_setAssociatedObject(press, kTPHomePressKey, home ? @YES : nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (!home) { %orig; return; }
        gTPSuppressTabSelectUntil = CFAbsoluteTimeGetCurrent() + 10;
        [TPUI hapticLight];
        [TPSettingsViewController present];
        return;
    }
    BOOL mine = objc_getAssociatedObject(press, kTPHomePressKey) != nil;
    if (press.state == UIGestureRecognizerStateEnded || press.state == UIGestureRecognizerStateCancelled
        || press.state == UIGestureRecognizerStateFailed) {
        objc_setAssociatedObject(press, kTPHomePressKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (mine) gTPSuppressTabSelectUntil = CFAbsoluteTimeGetCurrent() + 0.6;
    }
    if (!mine) %orig;
}
%end

// The older tab bar, which Threads can still use (e.g. on the first launch after installing).
// Its long-press arrives per button, as the button or its gesture recognizer.
%hook _TtC21BCNRootViewController25BCNLegacyTabBarController
- (void)didLongPressTabBarButton:(id)sender {
    UIGestureRecognizer *g = [sender isKindOfClass:[UIGestureRecognizer class]] ? sender : nil;
    UIView *btn = g ? g.view : ([sender isKindOfClass:[UIView class]] ? sender : nil);
    if (![TPPrefs boolForKey:TPKeyHomeLongPress] || !btn || (g && g.state != UIGestureRecognizerStateBegan)) {
        if (g && g.state != UIGestureRecognizerStateBegan && objc_getAssociatedObject(g, kTPHomePressKey)) {
            if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
                objc_setAssociatedObject(g, kTPHomePressKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                gTPSuppressTabSelectUntil = CFAbsoluteTimeGetCurrent() + 0.6;
            }
            return;
        }
        %orig; return;
    }
    // The bar: the nearest ancestor holding several tab buttons.
    UIView *bar = btn.superview;
    NSMutableArray<UIView *> *buttons = [NSMutableArray array];
    for (int i = 0; bar && i < 6; bar = bar.superview, i++) {
        [buttons removeAllObjects];
        TPCollectTabButtons(bar, buttons, 0);
        if (buttons.count >= 3) break;
    }
    BOOL home = NO;
    if (bar && buttons.count >= 3) {
        BOOL rtl = bar.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
        UIView *first = nil; CGFloat best = rtl ? -CGFLOAT_MAX : CGFLOAT_MAX;
        for (UIView *b in buttons) {
            CGFloat x = CGRectGetMidX([b convertRect:b.bounds toView:bar]);
            if (rtl ? x > best : x < best) { best = x; first = b; }
        }
        home = first && (first == btn || [btn isDescendantOfView:first] || [first isDescendantOfView:btn]);
    }
    TPDebug([NSString stringWithFormat:@"%@: %@ (legacy %lu)", TPL(@"Long-press tab"), TPL(home ? @"Home tab" : @"not the Home tab"), (unsigned long)buttons.count]);
    if (!home) { %orig; return; }
    if (g) objc_setAssociatedObject(g, kTPHomePressKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    gTPSuppressTabSelectUntil = CFAbsoluteTimeGetCurrent() + (g ? 10 : 0.6);
    [TPUI hapticLight];
    [TPSettingsViewController present];
}
%end

%end

// Hide Seen Status.
// Threads marks a chat as read with BCNSlideMDCoreMarkThreadReadMutationBuilder, carrying the
// timestamp read up to. When blocked, that timestamp is replaced with the position this chat
// has already shown to the other person (the watermark), or 0. Sending 0 after a Seen was
// shown would move the server's read position backwards and make that Seen disappear.
// Chat ids arrive as NSString, NSNumber or wrapped values, so they are normalized here.
static NSString *TPThreadKey(id fbid) {
    if (!fbid) return nil;
    if ([fbid isKindOfClass:[NSString class]]) return fbid;
    if ([fbid isKindOfClass:[NSNumber class]]) return [fbid stringValue];
    id raw = [TPDownloader safeValue:fbid key:@"rawValue"];
    if ([raw isKindOfClass:[NSString class]]) return raw;
    if ([raw isKindOfClass:[NSNumber class]]) return [raw stringValue];
    NSString *best = nil;
    for (NSString *part in [[fbid description] componentsSeparatedByCharactersInSet:[[NSCharacterSet decimalDigitCharacterSet] invertedSet]])
        if (part.length > best.length) best = part;
    return best.length >= 6 ? best : [fbid description];
}

static NSString *gTPOpenChatKey;
static BOOL gTPOpenChatShowsSeen;

static void TPSendSeenNow(NSString *k);
static BOOL TPChatShowsSeen(NSString *key);

static void TPAllowSeenAfterReply(id fbid) {
    NSString *k = TPThreadKey(fbid);
    if (!k.length) return;
    if (TPChatShowsSeen(k)) return;
    if (![TPPrefs boolForKey:TPKeySeenOnReply]) return;
    static NSMutableDictionary<NSString *, NSNumber *> *lastReply;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    @synchronized ([TPPrefs class]) {
        if (!lastReply) lastReply = [NSMutableDictionary dictionary];
        if (now - [lastReply[k] doubleValue] < 1.5) return;
        lastReply[k] = @(now);
    }
    if ([NSThread isMainThread]) TPSendSeenNow(k);
    else dispatch_async(dispatch_get_main_queue(), ^{ TPSendSeenNow(k); });
}

static NSString *const kTPSeenChatsKey = @"tp_seen_allowed_chats";

static BOOL TPChatShowsSeen(NSString *key) {
    if (!key.length) return NO;
    NSArray *list = [[NSUserDefaults standardUserDefaults] arrayForKey:kTPSeenChatsKey];
    return [list containsObject:key];
}

static void TPSetChatShowsSeen(NSString *key, BOOL show) {
    if (!key.length) return;
    NSMutableArray *list = [[[NSUserDefaults standardUserDefaults] arrayForKey:kTPSeenChatsKey] mutableCopy] ?: [NSMutableArray array];
    [list removeObject:key];
    if (show) [list addObject:key];
    [[NSUserDefaults standardUserDefaults] setObject:list forKey:kTPSeenChatsKey];
}

// Sending Seen on reply (or when the eye is turned on) rebuilds the read request from the last
// blocked arguments and sends it through the same GraphQL service and method Threads used,
// which are recorded from Threads' own read requests below.
static const void *kTPMarkReadTag = &kTPMarkReadTag;
static NSMutableDictionary<NSString *, NSDictionary *> *gTPLastReadArgs;
static __weak id gTPGQLService;
static int gTPMarkReadVia;
static __thread BOOL gTPForceSeen;

static id TPTagMarkRead(id b) {
    if (b) objc_setAssociatedObject(b, kTPMarkReadTag, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return b;
}

static NSMutableDictionary<NSString *, NSNumber *> *gTPSeenSentAt;
static NSMutableDictionary<NSString *, NSNumber *> *gTPSeenWatermark;

// Messages held until the server accepts the Seen (released on response, at most 0.8 s).
static NSMutableDictionary<NSString *, NSMutableArray *> *gTPHeldMessages;

static void TPReleaseHeldMessages(NSString *k) {
    NSArray *blocks;
    @synchronized ([TPPrefs class]) { blocks = gTPHeldMessages[k]; [gTPHeldMessages removeObjectForKey:k]; }
    for (dispatch_block_t b in blocks) b();
}

static void TPRecordWatermark(NSString *k, id ms) {
    long long v = [ms respondsToSelector:@selector(longLongValue)] ? [ms longLongValue] : 0;
    if (!k.length || v <= 0) return;
    @synchronized ([TPPrefs class]) {
        if (!gTPSeenWatermark) gTPSeenWatermark = [NSMutableDictionary dictionary];
        if (v > [gTPSeenWatermark[k] longLongValue]) gTPSeenWatermark[k] = @(v);
    }
}

static void TPSendSeenNow(NSString *k) {
    NSDictionary *args;
    id service;
    int via;
    @synchronized ([TPPrefs class]) {
        args = gTPLastReadArgs[k];
        service = gTPGQLService;
        via = gTPMarkReadVia;
    }
    if (!args) { TPDebugNow(@"Seen: no read to resend for this chat yet"); return; }
    if (!service || !via) { TPDebugNow(@"Seen: GraphQL service not found"); return; }
    long long nowMs = (long long)([[NSDate date] timeIntervalSince1970] * 1000);
    long long otidVal = (nowMs << 22) | arc4random_uniform(1 << 22);
    BOOL otidStr = [args[@"otidStr"] boolValue], msStr = [args[@"msStr"] boolValue];
    id otid = otidStr ? [NSString stringWithFormat:@"%lld", otidVal] : @(otidVal);
    id ms = args[@"ms"] ?: (msStr ? [NSString stringWithFormat:@"%lld", nowMs] : @(nowMs));
    Class cls = objc_getClass("BCNSlideMDCoreMarkThreadReadMutationBuilder");
    gTPForceSeen = YES;
    id b = ((id (*)(id, SEL, id, id, id))objc_msgSend)(cls, @selector(builderWithOfflineThreadingId:threadFbid:timestampMs:), otid, args[@"fbid"], ms);
    gTPForceSeen = NO;
    if (!b) { TPDebugNow(@"Seen: builder failed"); return; }
    TPRecordWatermark(k, ms);
    @synchronized ([TPPrefs class]) {
        if (!gTPSeenSentAt) gTPSeenSentAt = [NSMutableDictionary dictionary];
        gTPSeenSentAt[k] = @(CFAbsoluteTimeGetCurrent());
    }
    void (^update)(id) = ^(id x) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ TPReleaseHeldMessages(k); });
    };
    void (^failure)(id) = ^(id e) {
        TPDebugNow([NSString stringWithFormat:@"Seen: send failed %@", e]);
        TPReleaseHeldMessages(k);
    };
    dispatch_queue_t q = dispatch_get_main_queue();
    @try {
        switch (via) {
            case 1: ((id (*)(id, SEL, id, id, id, id))objc_msgSend)(b, @selector(handleWithService:updateCallback:failureCallback:callbackQueue:), service, update, failure, q); break;
            case 2: ((id (*)(id, SEL, id, id, id, id))objc_msgSend)(b, @selector(handleFiniteWithService:updateCallback:failureCallback:callbackQueue:), service, update, failure, q); break;
            case 3: ((id (*)(id, SEL, id, id, id, id, id))objc_msgSend)(service, @selector(initiateRequest:initialData:updateCallback:failureCallback:callbackQueue:), [b request], nil, update, failure, q); break;
            case 4: ((id (*)(id, SEL, id, id, id, id, id))objc_msgSend)(service, @selector(initiateFiniteRequest:initialData:updateCallback:failureCallback:callbackQueue:), [b request], nil, update, failure, q); break;
        }
        TPDebugNow(TPL(@"Seen sent"));
    } @catch (NSException *e) {
        TPDebugNow([NSString stringWithFormat:@"Seen: %@", e.reason]);
        TPReleaseHeldMessages(k);
    }
}

%group NoSeen
%hook BCNSlideMDCoreMarkThreadReadMutationBuilder
+ (id)builderWithOfflineThreadingId:(id)otid threadFbid:(id)fbid timestampMs:(id)ms {
    if (gTPForceSeen) return TPTagMarkRead(%orig);
    if (![TPPrefs boolForKey:TPKeyNoSeen]) return TPTagMarkRead(%orig);
    NSString *argKey = TPThreadKey(fbid);
    if (argKey.length && fbid) @synchronized ([TPPrefs class]) {
        if (!gTPLastReadArgs) gTPLastReadArgs = [NSMutableDictionary dictionary];
        NSMutableDictionary *d = [@{ @"fbid": fbid, @"otidStr": @([otid isKindOfClass:[NSString class]]),
                                     @"msStr": @([ms isKindOfClass:[NSString class]]) } mutableCopy];
        if (ms && [ms longLongValue] > 0) d[@"ms"] = ms;
        gTPLastReadArgs[argKey] = d;
    }
    if (TPChatShowsSeen(argKey)) { TPRecordWatermark(argKey, ms); return TPTagMarkRead(%orig); }
    NSString *openKey;
    BOOL openShows;
    @synchronized ([TPPrefs class]) {
        openKey = gTPOpenChatKey;
        openShows = gTPOpenChatShowsSeen;
    }
    if (openShows && openKey.length) {
        NSString *k = argKey, *otidKey = TPThreadKey(otid);
        if ((k.length && ([k isEqualToString:openKey] || [openKey containsString:k] || [k containsString:openKey]))
            || (otidKey.length && [otidKey isEqualToString:openKey])) {
            TPRecordWatermark(argKey, ms);
            return TPTagMarkRead(%orig);
        }
        TPDebug([NSString stringWithFormat:@"Seen: %@ ≠ %@", k, openKey]);
    }
    long long wm;
    @synchronized ([TPPrefs class]) { wm = [gTPSeenWatermark[argKey] longLongValue]; }
    id zero = [ms isKindOfClass:[NSString class]] ? [NSString stringWithFormat:@"%lld", wm] : @(wm);
    static NSMutableDictionary<NSString *, NSNumber *> *lastToast;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lastToast = [NSMutableDictionary dictionary]; });
    NSString *k = argKey ?: @"";
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    @synchronized ([TPPrefs class]) {
        if (now - [lastToast[k] doubleValue] > 60) { lastToast[k] = @(now); TPDebug(TPL(@"Seen status blocked")); }
    }
    return TPTagMarkRead(%orig(otid, fbid, zero));
}
%end

%hook PNGraphQLQueryBuilder
- (id)handleWithService:(id)service updateCallback:(id)u failureCallback:(id)f callbackQueue:(id)q {
    if (objc_getAssociatedObject(self, kTPMarkReadTag)) @synchronized ([TPPrefs class]) { gTPGQLService = service; gTPMarkReadVia = 1; }
    return %orig;
}
- (id)handleFiniteWithService:(id)service updateCallback:(id)u failureCallback:(id)f callbackQueue:(id)q {
    if (objc_getAssociatedObject(self, kTPMarkReadTag)) @synchronized ([TPPrefs class]) { gTPGQLService = service; gTPMarkReadVia = 2; }
    return %orig;
}
- (id)request {
    id r = %orig;
    if (r && objc_getAssociatedObject(self, kTPMarkReadTag)) objc_setAssociatedObject(r, kTPMarkReadTag, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return r;
}
%end

%hook PNPandoGraphQLService
- (id)initiateRequest:(id)req initialData:(id)d updateCallback:(id)u failureCallback:(id)f callbackQueue:(id)q {
    if (req && objc_getAssociatedObject(req, kTPMarkReadTag)) @synchronized ([TPPrefs class]) {
        if (gTPMarkReadVia == 0 || gTPMarkReadVia >= 3 || !gTPGQLService) { gTPGQLService = self; gTPMarkReadVia = 3; }
    }
    return %orig;
}
- (id)initiateFiniteRequest:(id)req initialData:(id)d updateCallback:(id)u failureCallback:(id)f callbackQueue:(id)q {
    if (req && objc_getAssociatedObject(req, kTPMarkReadTag)) @synchronized ([TPPrefs class]) {
        if (gTPMarkReadVia == 0 || gTPMarkReadVia >= 3 || !gTPGQLService) { gTPGQLService = self; gTPMarkReadVia = 4; }
    }
    return %orig;
}
%end

// If Seen arrives together with the reply, the reply becomes the last message on the other
// person's screen and Seen has nowhere to show. A message sent right after a Seen is held
// until the server accepts the Seen.
%hook MDCoreSendService
- (void)sendMutationWithAppDataModel:(id)model offlineThreadingId:(id)otid optimisticImages:(id)images syncGroupId:(int)group {
    Ivar iv = model && [TPPrefs boolForKey:TPKeyNoSeen] ? class_getInstanceVariable(object_getClass(model), "_outgoingMessagePayload") : NULL;
    id payload = iv ? object_getIvar(model, iv) : nil;
    NSString *k = payload ? TPThreadKey([TPDownloader safeValue:payload key:@"threadFbid"]) : nil;
    BOOL hold = NO;
    if (k.length) @synchronized ([TPPrefs class]) { hold = CFAbsoluteTimeGetCurrent() - [gTPSeenSentAt[k] doubleValue] < 2; }
    if (!hold) { %orig; return; }
    TPDebug(TPL(@"Seen sent first, message follows"));
    dispatch_block_t send = ^{ %orig(model, otid, images, group); };
    __block BOOL done = NO;
    dispatch_block_t once = ^{ if (done) return; done = YES; send(); };
    @synchronized ([TPPrefs class]) {
        if (!gTPHeldMessages) gTPHeldMessages = [NSMutableDictionary dictionary];
        if (!gTPHeldMessages[k]) gTPHeldMessages[k] = [NSMutableArray array];
        [gTPHeldMessages[k] addObject:[once copy]];
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), once);
}
%end

// A reply is detected when Threads builds an outgoing message or a message action. Detecting it
// in MDCoreSendService was wrong: most mutations there are thread updates such as reads.
%hook BCNSlideOutgoingMessagePayload
- (id)initWithOfflineThreadingId:(id)otid threadFbid:(id)fbid senderFbid:(id)sender sendDate:(id)date content:(id)content navChain:(id)chain forwardedMessageId:(id)fwd sendAttribution:(id)attr promptSessionId:(id)ps qnaQuestionId:(id)qid qnaQuestion:(id)q {
    id me = %orig;
    if (me && [TPPrefs boolForKey:TPKeyNoSeen]) {
        TPAllowSeenAfterReply(fbid);
    }
    return me;
}
%end
%hook BCNSlideOutgoingMessageUpdatePayload
- (id)initWithOfflineThreadingId:(id)otid messageId:(id)mid threadFbid:(id)fbid sendDate:(id)date action:(id)action navChain:(id)chain {
    id me = %orig;
    if (me && [TPPrefs boolForKey:TPKeyNoSeen]) {
        TPAllowSeenAfterReply(fbid);
    }
    return me;
}
%end

static const void *kTPSeenButtonKey = &kTPSeenButtonKey;
static const void *kTPNavChatKey = &kTPNavChatKey;

static void TPSetSeenButtonState(UIButton *b, BOOL showsSeen) {
    [b setImage:[UIImage systemImageNamed:showsSeen ? @"eye" : @"eye.slash"
                         withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightMedium]]
       forState:UIControlStateNormal];
    b.tintColor = showsSeen ? [TPUI accentIcon] : UIColor.secondaryLabelColor;
    b.accessibilityValue = TPL(showsSeen ? @"This chat shows Seen" : @"This chat hides Seen");
}

static UIViewController *TPChatViewControllerOf(UIView *v) {
    Class chat = objc_getClass("_TtC21BCNSlideMessageListUI33BCNSlideMessageListViewController");
    for (UIResponder *r = v; r; r = r.nextResponder) if (chat && [r isKindOfClass:chat]) return (UIViewController *)r;
    return nil;
}

static NSString *TPChatKeyOf(UIViewController *chat) {
    id thread = chat ? [TPDownloader ivarValue:chat name:@"threadId"] : nil;
    return thread ? TPThreadKey(thread) : nil;
}

// Per-chat eye button, placed left of the "..." (moreButton) in
// BCNSlideMessageListNavBarTitleView so it appears and transitions with the title bar.
static UIButton *TPMakeSeenButton(void) {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    objc_setAssociatedObject(btn, kTPSeenButtonKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    btn.accessibilityLabel = TPL(@"Seen for This Chat");
    TPSetSeenButtonState(btn, NO);
    __weak UIButton *wb = btn;
    [btn addAction:[UIAction actionWithHandler:^(UIAction *a) {
        UIViewController *chat = TPChatViewControllerOf(wb);
        NSString *key = TPChatKeyOf(chat);
        if (!key.length) { [TPHUD toast:TPL(@"Couldn't find this chat")]; return; }
        BOOL show = !TPChatShowsSeen(key);
        TPSetChatShowsSeen(key, show);
        @synchronized ([TPPrefs class]) { gTPOpenChatKey = key; gTPOpenChatShowsSeen = show; }
        [TPUI hapticLight];
        TPSetSeenButtonState(wb, show);
        [TPHUD toast:TPL(show ? @"This chat shows Seen" : @"This chat hides Seen")];
        if (show) TPSendSeenNow(key);
    }] forControlEvents:UIControlEventTouchUpInside];
    return btn;
}

%hook _TtC21BCNSlideMessageListUI34BCNSlideMessageListNavBarTitleView
- (void)layoutSubviews {
    %orig;
    UIView *me = (UIView *)self;
    UIButton *btn = objc_getAssociatedObject(me, kTPSeenButtonKey);
    if (![TPPrefs boolForKey:TPKeyNoSeen]) { btn.hidden = YES; return; }
    UIView *more = [TPDownloader ivarValue:me name:@"$__lazy_storage_$_moreButton"];
    if (![more isKindOfClass:[UIView class]] || !more.superview || more.hidden) { btn.hidden = YES; return; }
    if (!btn) {
        btn = TPMakeSeenButton();
        objc_setAssociatedObject(me, kTPSeenButtonKey, btn, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (btn.superview != more.superview) [more.superview addSubview:btn];
    CGRect m = more.frame;
    btn.frame = CGRectMake(CGRectGetMinX(m) - 8 - 36, CGRectGetMidY(m) - 18, 36, 36);
    NSString *key = TPChatKeyOf(TPChatViewControllerOf(me));
    BOOL shows = TPChatShowsSeen(key);
    if (key.length && me.window) {
        objc_setAssociatedObject(me, kTPNavChatKey, key, OBJC_ASSOCIATION_COPY_NONATOMIC);
        @synchronized ([TPPrefs class]) { gTPOpenChatKey = key; gTPOpenChatShowsSeen = shows; }
    }
    TPSetSeenButtonState(btn, shows);
    btn.hidden = NO;
}
- (void)didMoveToWindow {
    %orig;
    UIView *me = (UIView *)self;
    if (!me.window) {
        NSString *myKey = objc_getAssociatedObject(me, kTPNavChatKey);
        @synchronized ([TPPrefs class]) {
            if (!myKey.length || [gTPOpenChatKey isEqualToString:myKey]) gTPOpenChatShowsSeen = NO;
        }
    }
}
%end
%end

// Hide Typing Status. The activity status is always sent as 0 (stopped typing). Changing the
// thread id instead made the request fail and broke live delivery of new messages.
%group NoTyping
%hook BCNTypingIndicatorPublishEventMutationBuilder
+ (id)builderWithActivityStatus:(id)status threadId:(id)tid {
    if (![TPPrefs boolForKey:TPKeyNoTyping] || ![status isKindOfClass:[NSNumber class]] || [status integerValue] == 0) return %orig;
    static CFAbsoluteTime last;
    if (CFAbsoluteTimeGetCurrent() - last > 60) { last = CFAbsoluteTimeGetCurrent(); TPDebug(TPL(@"Typing status blocked")); }
    return %orig(@0, tid);
}
%end
%end

// Keep Unsent Messages. An unsend is applied by the Swift BCNSlideDeleteMessageHandler through
// MDCoreDeltaApplyingBridge, which is created with the handler's type name. Delete commands
// produced for that handler are dropped, so the message stays in the local store.
// MDCoreMutationCommand is an enum wrapper; its match method exposes the delete payload.
static id TPDeleteCommandPayload(id cmd) {
    SEL sel = NSSelectorFromString(@"matchUpsertCommand:deleteCommand:updateCommand:deleteAllCommand:deleteFolderCommand:");
    if (![cmd respondsToSelector:sel]) return nil;
    __block id payload = nil;
    __block BOOL del = NO;
    void (^none)(id) = ^(id x) {};
    void (^hit)(id) = ^(id x) { del = YES; payload = x; };
    ((void (*)(id, SEL, id, id, id, id, id))objc_msgSend)(cmd, sel, none, hit, none, none, none);
    return del ? (payload ?: (id)kCFNull) : nil;
}

static NSString *const kTPUnsentKey = @"tp_unsent_messages";
static NSMutableArray<NSString *> *gTPUnsent;

static NSMutableArray<NSString *> *TPUnsentList(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray *saved = [[NSUserDefaults standardUserDefaults] arrayForKey:kTPUnsentKey];
        gTPUnsent = [saved isKindOfClass:[NSArray class]] ? [saved mutableCopy] : [NSMutableArray array];
    });
    return gTPUnsent;
}

static NSHashTable<UIView *> *gTPMessageCells;

// Visible message cells are tracked weakly so the "Unsent" label appears immediately, without
// leaving and reopening the chat. The label is shown even after the setting is turned off.
static void TPRefreshMessageCells(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        for (UIView *cell in gTPMessageCells.allObjects) if (cell.window) [cell setNeedsLayout];
    });
}

static void TPRememberUnsent(id deletePayload) {
    id ids = [TPDownloader safeValue:deletePayload key:@"messageAndThreadIds"];
    if (![ids respondsToSelector:@selector(allObjects)] && ![ids isKindOfClass:[NSArray class]]) return;
    NSArray *items = [ids isKindOfClass:[NSArray class]] ? ids : [ids allObjects];
    @synchronized (TPUnsentList()) {
        for (id e in items) {
            NSString *d = [e description];
            if (d.length && ![gTPUnsent containsObject:d]) [gTPUnsent addObject:d];
        }
        while (gTPUnsent.count > 500) [gTPUnsent removeObjectAtIndex:0];
        [[NSUserDefaults standardUserDefaults] setObject:[gTPUnsent copy] forKey:kTPUnsentKey];
    }
    TPRefreshMessageCells();
}

static BOOL TPIsUnsentMessageId(NSString *mid) {
    if (mid.length < 4) return NO;
    @synchronized (TPUnsentList()) {
        for (NSString *d in gTPUnsent) if ([d containsString:mid]) return YES;
    }
    return NO;
}

// Reads a 16-byte Swift String. Only small strings, native strings and bridged NSStrings are
// accepted, and every address is checked before it is read.
static NSString *TPReadSwiftString(const uint8_t *p) {
    if (!p) return nil;
    uint64_t w0, w1;
    memcpy(&w0, p, 8); memcpy(&w1, p + 8, 8);
    if (w1 & (1ULL << 61)) {
        NSUInteger n = (w1 >> 56) & 0xF;
        if (n > 15) return nil;
        char buf[16]; memcpy(buf, p, 16);
        return [[NSString alloc] initWithBytes:buf length:n encoding:NSUTF8StringEncoding];
    }
    uintptr_t addr = (uintptr_t)(w1 & 0x0FFFFFFFFFFFFFFFULL);
    if (!addr || !malloc_zone_from_ptr((const void *)addr)) return nil;
    if ((w1 >> 60) == 0x4) {
        id obj = (__bridge id)(void *)addr;
        return [obj isKindOfClass:[NSString class]] ? obj : nil;
    }
    if ((w1 >> 60) != 0) return nil;
    NSUInteger n = (NSUInteger)(w0 & 0x0000FFFFFFFFFFFFULL);
    if (n == 0 || n > 512 || malloc_size((const void *)addr) < 32 + n) return nil;
    return [[NSString alloc] initWithBytes:(const void *)(addr + 32) length:n encoding:NSUTF8StringEncoding];
}

static NSString *TPMessageIdOfCell(UIView *cell) {
    uint8_t *m = TPIvarAddress(cell, "model");
    if (!m) return nil;
    uintptr_t thread; memcpy(&thread, m, 8);
    if (!thread) return nil;
    return TPReadSwiftString(m + 8);
}

static const void *kTPUnsentLabelKey = &kTPUnsentLabelKey;

static void TPUpdateUnsentLabel(UIView *cell) {
    UILabel *label = objc_getAssociatedObject(cell, kTPUnsentLabelKey);
    NSString *mid = TPMessageIdOfCell(cell);
    BOOL show = mid && TPIsUnsentMessageId(mid);
    if (!show) { label.hidden = YES; return; }
    uint8_t *slot = TPIvarAddress(cell, "$__lazy_storage_$_messageContentContainerView");
    UIView *bubble = nil;
    if (slot) { uintptr_t v; memcpy(&v, slot, 8); bubble = v ? (__bridge UIView *)(void *)v : nil; }
    if (![bubble isKindOfClass:[UIView class]] || !bubble.superview) return;
    if (!label) {
        label = [UILabel new];
        label.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
        label.textColor = UIColor.systemRedColor;
        label.text = TPL(@"Unsent");
        [label sizeToFit];
        objc_setAssociatedObject(cell, kTPUnsentLabelKey, label, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    UIView *host = ((UICollectionViewCell *)cell).contentView;
    if (label.superview != host) [host addSubview:label];
    CGRect b = [bubble convertRect:bubble.bounds toView:host];
    CGSize s = label.bounds.size;
    BOOL bubbleOnLeft = CGRectGetMidX(b) < host.bounds.size.width / 2;
    CGFloat x = bubbleOnLeft ? CGRectGetMaxX(b) + 6 : CGRectGetMinX(b) - 6 - s.width;
    label.frame = CGRectMake(x, CGRectGetMaxY(b) - s.height - 4, s.width, s.height);
    label.hidden = NO;
}

%group KeepUnsent
%hook MDCoreDeltaApplyingBridge
- (id)mutationCommandsForDeltaWithRequestedState:(id)state currentUserFbid:(id)fbid shouldFallbackToInboxResnapshotOnDeltaHandlingError:(BOOL)fallback {
    id r = %orig;
    if (![TPPrefs boolForKey:TPKeyKeepUnsent]) return r;
    // The handler's type name, kept by the bridge itself (Threads 456 added an argument to the
    // initializer, so read the ivar rather than hooking init).
    Ivar nameIv = class_getInstanceVariable(object_getClass(self), "_wrappedTypeName");
    NSString *name = nameIv ? object_getIvar(self, nameIv) : nil;
    if (![name isKindOfClass:[NSString class]] || ![name containsString:@"DeleteMessage"]) return r;
    Class resultCls = objc_getClass("MDCoreDeltaApplicationResult");
    Ivar iv = resultCls && [r isKindOfClass:resultCls] ? class_getInstanceVariable(resultCls, "_mutationCommands_commands") : NULL;
    NSArray *cmds = iv ? object_getIvar(r, iv) : nil;
    if (![cmds isKindOfClass:[NSArray class]]) return r;
    NSMutableArray *kept = [NSMutableArray array];
    for (id cmd in cmds) {
        id payload = TPDeleteCommandPayload(cmd);
        if (!payload) { [kept addObject:cmd]; continue; }
        if (payload != (id)kCFNull) TPRememberUnsent(payload);
    }
    if (kept.count == cmds.count) return r;
    SEL make = NSSelectorFromString(@"mutationCommandsWithCommands:");
    if (![resultCls respondsToSelector:make]) return r;
    TPDebug(TPL(@"Unsent message kept"));
    return ((id (*)(id, SEL, id))objc_msgSend)(resultCls, make, kept);
}
%end

%hook _TtC21BCNSlideMessageListUI27BCNSlideMessageListViewCell
- (void)layoutSubviews {
    %orig;
    if (!gTPMessageCells) gTPMessageCells = [NSHashTable weakObjectsHashTable];
    [gTPMessageCells addObject:(UIView *)self];
    TPUpdateUnsentLabel((UIView *)self);
}
%end
%end

// ---------------------------------------------------------------------------------------------
// Author info: location / join date / new-account badge next to names in the feed.
// The Bloks fetcher needs an object set from the running app, captured from the first Bloks
// context Threads creates.
%group AuthorInfo

static CGFloat TPHeaderContentNaturalHeight(UIView *content, CGRect frame);

%hook _TtC21BCNFeedItemHeaderCell32BCNFeedItemHeaderCellContentView
// Threads sizes the content to the whole row; in a row with the extra line it's given its natural
// height straight away, so it lays itself out once instead of twice (tall, then shrunk below).
- (void)setFrame:(CGRect)frame {
    CGFloat natural = TPHeaderContentNaturalHeight((UIView *)self, frame);
    if (natural > 0) frame.size.height = natural;
    %orig(frame);
}
- (void)layoutSubviews {
    uint64_t t0 = TPPerfStartTime();
    %orig;
    TPPerfAdd(TPPerfNameThreads, t0);
    TP_PERF_SCOPE(TPPerfBadge);
    [TPAuthorInfo layoutBadgeInHeader:(UIView *)self];
}
%end

@interface IGListAdapter : NSObject
@property (nonatomic, weak) UICollectionView *collectionView;
- (id)sectionControllerForSection:(NSInteger)section;
- (id)objectAtSection:(NSInteger)section;
- (NSArray *)objects;
@end

// "Own line" mode: a header row's height comes from its section controller via IGListAdapter.
// Header rows are recognised by their view model when measured; one only recognised once its cell
// is built is remembered there (per section controller) and its section re-measured once.
static const void *kTPHeaderRowsKey = &kTPHeaderRowsKey;
static const void *kTPNoLineRowsKey = &kTPNoLineRowsKey;   // rows that must not get the line (own name in the composer, a wrong guess)
static const void *kTPInterestRowsKey = &kTPInterestRowsKey;   // rows holding "Interested in this post?"
static const void *kTPInterestCollapsedKey = &kTPInterestCollapsedKey;

// A taller header row makes Threads centre its content vertically, pushing the name down into the
// new space. Give the content view back its natural height (top-aligned) so the extra line sits
// below it, where the author info goes.
static BOOL TPHeaderCellIsExtended(UICollectionViewCell *cell) {
    UIView *v = cell.superview;
    while (v && ![v isKindOfClass:[UICollectionView class]]) v = v.superview;
    UICollectionView *cv = (UICollectionView *)v;
    NSIndexPath *ip = cv ? [cv indexPathForCell:cell] : nil;
    if (!ip) return NO;
    id adapter = nil;
    for (id cand in @[cv.dataSource ?: (id)NSNull.null, cv.delegate ?: (id)NSNull.null])
        if ([cand respondsToSelector:@selector(sectionControllerForSection:)]) { adapter = cand; break; }
    id sc = adapter ? [adapter sectionControllerForSection:ip.section] : nil;
    NSIndexSet *rows = sc ? objc_getAssociatedObject(sc, kTPHeaderRowsKey) : nil;
    return [rows containsIndex:(NSUInteger)ip.item];
}

// Whether a header cell's row has the extra line, noted each time the cell is handed out (below), so
// its layout, which runs again and again while the feed scrolls, doesn't look its row up each time.
static const void *kTPCellExtendedKey = &kTPCellExtendedKey;
static const void *kTPCellContentKey = &kTPCellContentKey;   // TPWeakBox -> the cell's content view
static const void *kTPCellShareKey = &kTPCellShareKey;   // a header cell in the picture made for sharing

// How much taller a header cell's row is when it has the extra line.
static CGFloat TPCellLineHeight(UICollectionViewCell *cell) {
    return [objc_getAssociatedObject(cell, kTPCellShareKey) boolValue] ? [TPAuthorInfo shareLineHeight] : [TPAuthorInfo extraHeaderHeight];
}

// The height a header's content should have in a row with the extra line, or 0 to leave the frame
// as Threads gave it (no extra line, row not known yet, not directly in the cell).
static CGFloat TPHeaderContentNaturalHeight(UIView *content, CGRect frame) {
    UIView *sup = content.superview;
    UICollectionViewCell *cell = [sup isKindOfClass:[UICollectionViewCell class]] ? (UICollectionViewCell *)sup
                               : [sup.superview isKindOfClass:[UICollectionViewCell class]] && sup == ((UICollectionViewCell *)sup.superview).contentView ? (UICollectionViewCell *)sup.superview : nil;
    if (!cell || ![objc_getAssociatedObject(cell, kTPCellExtendedKey) boolValue]) return 0;
    CGFloat extra = TPCellLineHeight(cell);
    if (extra <= 0) return 0;
    CGFloat natural = cell.bounds.size.height - extra - frame.origin.y;
    return frame.size.height > natural + 1 && natural > 20 ? natural : 0;
}

%hook _TtC21BCNFeedItemHeaderCell21BCNFeedItemHeaderCell
- (void)layoutSubviews {
    uint64_t t0 = TPPerfStartTime();
    %orig;
    TPPerfAdd(TPPerfHeaderThreads, t0);
    TP_PERF_SCOPE(TPPerfHeaderOurs);
    UICollectionViewCell *cell = (UICollectionViewCell *)self;
    CGFloat extra = TPCellLineHeight(cell);
    if (extra <= 0) return;
    NSNumber *ext = objc_getAssociatedObject(cell, kTPCellExtendedKey);
    if (ext ? !ext.boolValue : !TPHeaderCellIsExtended(cell)) return;
    static Class contentCls;
    if (!contentCls) contentCls = objc_getClass("_TtC21BCNFeedItemHeaderCell32BCNFeedItemHeaderCellContentView");
    if (!contentCls) return;
    TPWeakBox *box = objc_getAssociatedObject(cell, kTPCellContentKey);
    UIView *content = box.object;
    if (!content || ![content isDescendantOfView:cell]) {
        content = nil;
        NSMutableArray *stack = [NSMutableArray arrayWithObject:cell];
        while (stack.count && !content) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            if ([v isKindOfClass:contentCls]) content = v;
            else for (UIView *s in v.subviews) [stack addObject:s];
        }
        if (!content) return;
        if (!box) { box = [TPWeakBox new]; objc_setAssociatedObject(cell, kTPCellContentKey, box, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
        box.object = content;
    }
    CGRect f = content.frame;
    CGFloat natural = cell.bounds.size.height - extra - f.origin.y;
    if (f.size.height > natural + 1 && natural > 20) {
        f.size.height = natural;
        content.frame = f;   // laid out in this same pass, after the cell
    }
}
%end

static const void *kTPFilteredSectionKey = &kTPFilteredSectionKey;
static NSMutableDictionary<NSString *, NSHashTable *> *gTPPendingNewAcctSections = nil;

static NSArray<NSString *> *TPMutedKeywordsList(void) {
    NSArray<NSString *> *out = [TPPrefs mutedRules];
    return out.count ? out : nil;
}

static void TPRecordFilterHit(NSString *rule) {
    if (!rule.length) return;
    NSUserDefaults *ud = [TPPrefs defaults];
    NSMutableDictionary *hits = [[ud dictionaryForKey:@"tp_filter_hit_counts"] mutableCopy] ?: [NSMutableDictionary dictionary];
    hits[rule] = @([hits[rule] integerValue] + 1);
    [ud setObject:hits forKey:@"tp_filter_hit_counts"];
}

// Whether a muted /regex/ is found in the text. Some patterns take practically forever on some texts
// ("(a+)+$"), which would freeze the feed, so each search gets a short time and then counts as not found.
static BOOL TPRegexFinds(NSRegularExpression *re, NSString *text) {
    static NSMutableSet<NSString *> *tooSlow;   // rule + text that ran out of time, not tried again
    NSString *key = tooSlow.count ? [re.pattern stringByAppendingFormat:@"\n%@", text] : nil;
    if (key && [tooSlow containsObject:key]) return NO;
    __block BOOL hit = NO, gaveUp = NO;
    CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
    [re enumerateMatchesInString:text options:NSMatchingReportProgress range:NSMakeRange(0, text.length)
                      usingBlock:^(NSTextCheckingResult *m, NSMatchingFlags flags, BOOL *stop) {
        if (m) { hit = YES; *stop = YES; }
        else if (CFAbsoluteTimeGetCurrent() - start > 0.05) { gaveUp = YES; *stop = YES; }
    }];
    if (gaveUp) {
        if (!tooSlow) tooSlow = [NSMutableSet set];
        if (tooSlow.count >= 200) [tooSlow removeAllObjects];
        [tooSlow addObject:[re.pattern stringByAppendingFormat:@"\n%@", text]];
        TPLogWrite(@"filter", @"a muted regex took too long on a text and was skipped there");
    }
    return hit;
}

// The keyword or /regex/ rule found in the text, or nil. (@username rules are checked on headers.)
static NSString *TPStringMatchesKeywords(NSString *text, NSArray<NSString *> *keywords) {
    if (!text.length || !keywords.count) return nil;
    for (NSString *kw in keywords) {
        if ([kw hasPrefix:@"@"] && kw.length > 1) continue;
        if ([kw hasPrefix:@"/"] && [kw hasSuffix:@"/"] && kw.length > 2) {
            // Compiled once per rule: this runs for every cell as the feed scrolls.
            static NSCache<NSString *, id> *cache;
            static dispatch_once_t once;
            dispatch_once(&once, ^{ cache = [NSCache new]; });
            id re = [cache objectForKey:kw];
            if (!re) {
                NSString *pat = [kw substringWithRange:NSMakeRange(1, kw.length - 2)];
                re = [NSRegularExpression regularExpressionWithPattern:pat options:NSRegularExpressionCaseInsensitive error:nil] ?: NSNull.null;
                [cache setObject:re forKey:kw];
            }
            if (re == NSNull.null) continue;
            if (TPRegexFinds(re, text)) return kw;
            continue;
        }
        if ([text rangeOfString:kw options:NSCaseInsensitiveSearch].location != NSNotFound) return kw;
    }
    return nil;
}

static NSString *TPAuthorMatchesMutedRules(NSString *author, NSArray<NSString *> *keywords) {
    if (!author.length || !keywords.count) return nil;
    for (NSString *kw in keywords) {
        if ([kw hasPrefix:@"@"] && kw.length > 1) {
            NSString *handle = [kw substringFromIndex:1];
            if ([author caseInsensitiveCompare:handle] == NSOrderedSame) return kw;
        }
    }
    return nil;
}

static NSString *TPCellModelContainsKeyword(UIView *cell, NSArray<NSString *> *keywords) {
    if (!cell || !keywords.count) return nil;
    for (NSString *ivarName in @[@"cellMediaFragment", @"mediaFragment", @"parentMediaFragment", @"postItem", @"viewModel"]) {
        id m = [TPDownloader ivarValue:cell name:ivarName];
        if (!m) continue;
        id cap = [TPDownloader safeValue:m key:@"caption"];
        NSString *capText = [cap isKindOfClass:[NSString class]] ? cap : [TPDownloader safeValue:cap key:@"text"];
        NSString *hit = [capText isKindOfClass:[NSString class]] ? TPStringMatchesKeywords(capText, keywords) : nil;
        if (hit) return hit;
        for (NSString *tk in @[@"captionText", @"text", @"bodyText", @"accessibilityLabel"]) {
            id v = [TPDownloader safeValue:m key:tk];
            hit = [v isKindOfClass:[NSString class]] ? TPStringMatchesKeywords(v, keywords) : nil;
            if (hit) return hit;
        }
    }
    return nil;
}

// The "1 post hidden" line, see below.
@interface TPHiddenLine : UIControl <UIContextMenuInteractionDelegate>
@property (nonatomic, weak) id section;
@property (nonatomic, strong) UILabel *label, *show;
@end

// The day and date Threads 460 prints at the top of a post in the notepad style (BCNLegalPadPaperView).
// They look like text of the post, but the author didn't write them.
static BOOL TPIsNotepadDate(UIView *v) {
    static Class cls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cls = NSClassFromString(@"_TtC19BCNChatBubblePlugin20BCNLegalPadPaperView"); });
    return cls && [v isKindOfClass:[UILabel class]] && [v.superview isKindOfClass:cls];
}

// Text ThreadsPulse added itself isn't part of the post: a reused row may still have the last
// post's hidden line (which names the keyword), and the author info has a place and a date.
static NSString *TPViewContainsKeyword(UIView *v, NSArray<NSString *> *keywords, int depth) {
    if (!v || depth > 7 || v.hidden) return nil;
    if ([v isKindOfClass:[TPHiddenLine class]] || [TPAuthorInfo isBadgeView:v] || TPIsNotepadDate(v)) return nil;
    NSString *text = nil;
    if ([v isKindOfClass:[UILabel class]]) {
        text = [(UILabel *)v text];
    } else if ([v isKindOfClass:[UITextView class]]) {
        text = [(UITextView *)v text];
    } else if ([v respondsToSelector:@selector(styledString)]) {
        id styled = nil;
        @try { styled = [v valueForKey:@"styledString"]; } @catch (__unused id e) {}
        id as = [styled respondsToSelector:@selector(attributedString)] ? [styled valueForKey:@"attributedString"] : nil;
        if ([as isKindOfClass:[NSAttributedString class]]) text = [(NSAttributedString *)as string];
    } else if ([v respondsToSelector:@selector(attributedText)]) {
        id at = nil;
        @try { at = [v valueForKey:@"attributedText"]; } @catch (__unused id e) {}
        if ([at isKindOfClass:[NSAttributedString class]]) text = [(NSAttributedString *)at string];
    }
    NSString *hit = TPStringMatchesKeywords(text, keywords);
    if (hit) return hit;
    for (UIView *s in v.subviews) {
        hit = TPViewContainsKeyword(s, keywords, depth + 1);
        if (hit) return hit;
    }
    return nil;
}

static BOOL TPIsThreadDetailVCClass(Class cls) {
    if (!cls) return NO;
    NSString *name = NSStringFromClass(cls).lowercaseString;
    if ([name containsString:@"direct"] || [name containsString:@"message"] ||
        [name containsString:@"setting"] || [name containsString:@"profile"] ||
        [name containsString:@"search"] || [name containsString:@"activity"] ||
        [name containsString:@"notif"] || [name containsString:@"sharesheet"]) return NO;
    return [name containsString:@"bcnpermalink"] ||
           [name containsString:@"permalinkviewcontroller"] ||
           [name containsString:@"threaddetailviewcontroller"] ||
           [name containsString:@"postdetailviewcontroller"];
}

// The thread page a list belongs to, or nil if it's in some other page.
static UIViewController *TPThreadDetailPage(UICollectionView *cv) {
    for (UIResponder *r = cv; r; r = r.nextResponder) {
        if ([r isKindOfClass:[UIViewController class]])
            return TPIsThreadDetailVCClass(r.class) ? (UIViewController *)r : nil;
    }
    return nil;
}

// Muted Keywords and Hide New Accounts are for the feeds (home, custom and community feeds) and for
// replies. Everywhere else (profiles, search, activity, chats, menus...) lists are left alone.
static UIView *TPSharePictureCard(UIView *v);
static BOOL TPListIsFiltered(UICollectionView *cv) {
    static const void *kFiltered = &kFiltered;
    NSNumber *known = objc_getAssociatedObject(cv, kFiltered);
    if (known) return known.boolValue;
    BOOL found = NO, yes = NO;
    NSString *page = nil;
    // The list's own page and the ones holding it, but not the page it was opened from.
    for (UIResponder *r = cv.nextResponder; r && !yes; r = r.nextResponder) {
        if (![r isKindOfClass:[UIViewController class]]) continue;
        if ([r isKindOfClass:[UINavigationController class]] || [r isKindOfClass:[UITabBarController class]]) break;
        found = YES;
        NSString *n = NSStringFromClass(r.class);
        if (!page) page = n;
        yes = TPIsThreadDetailVCClass(r.class) || [n containsString:@"BCNMainFeed"]
            || [n containsString:@"InterestFeedViewController"] || [n containsString:@"TopicCommunityViewController"];
    }
    // Not placed yet: a list inside a post (a quote, a reply under it) is decided later.
    // The picture made for sharing has no page either, and always shows its post.
    if (!found) return !TPSharePictureCard(cv);
    if ((yes || cv.window) && [TPPrefs boolForKey:TPKeyDebugToast])
        TPLogWrite(@"filter", [NSString stringWithFormat:@"%@: muted rules %@", page, yes ? @"on" : @"off"]);
    if (yes || cv.window) objc_setAssociatedObject(cv, kFiltered, @(yes), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return yes;
}

static void TPInvalidateSectionController(id sc) {
    if (!sc) return;
    TPPerfCount(TPPerfRelayout);
    __weak id weakSC = sc;
    dispatch_async(dispatch_get_main_queue(), ^{
        id s = weakSC;
        id ctx = [s respondsToSelector:@selector(collectionContext)] ? [s performSelector:@selector(collectionContext)] : nil;
        SEL inv = NSSelectorFromString(@"invalidateLayoutForSectionController:completion:");
        if (ctx && [ctx respondsToSelector:inv])
            ((void (*)(id, SEL, id, id))objc_msgSend)(ctx, inv, s, nil);
    });
}

// A filtered post isn't removed without a trace: its first row becomes a thin "1 post hidden ·
// reason · Show" line, and the rest of its rows collapse. Tapping Show brings the post back.
static const void *kTPFilterReasonKey = &kTPFilterReasonKey;
static const void *kTPFilterRuleKey = &kTPFilterRuleKey;   // the muted rule that hid a section, if one did
static const void *kTPThreadFirstPostKey = &kTPThreadFirstPostKey;   // on a thread page's collection view: TPThreadFirstPost
static const void *kTPRevealedKey = &kTPRevealedKey;
static const void *kTPHiddenLineKey = &kTPHiddenLineKey;
static const void *kTPCellClipsKey = &kTPCellClipsKey;
static const void *kTPCellCollapsedKey = &kTPCellCollapsedKey;   // TPWeakBox -> section controller
static const CGFloat kTPHiddenLineH = 36;

static BOOL TPSectionFiltered(id sc) {
    return sc && [objc_getAssociatedObject(sc, kTPFilteredSectionKey) boolValue] && ![objc_getAssociatedObject(sc, kTPRevealedKey) boolValue];
}

static void TPRestyleSection(id sc);

@implementation TPHiddenLine
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _label = [UILabel new];
        _label.font = [UIFont systemFontOfSize:13];
        _label.textColor = UIColor.secondaryLabelColor;
        _show = [UILabel new];
        _show.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        _show.textColor = [TPUI accent];
        _show.text = TPL(@"Show");
        _show.textAlignment = NSTextAlignmentRight;
        UIView *line = [UIView new];
        line.backgroundColor = UIColor.separatorColor;
        line.tag = 1;
        for (UIView *v in @[_label, _show, line]) { v.userInteractionEnabled = NO; [self addSubview:v]; }
        [self addTarget:self action:@selector(tapped) forControlEvents:UIControlEventTouchUpInside];
        // Long-press: show it, or fix the rule that hid it right here.
        [self addInteraction:[[UIContextMenuInteraction alloc] initWithDelegate:self]];
    }
    return self;
}

- (UIContextMenuConfiguration *)contextMenuInteraction:(UIContextMenuInteraction *)interaction
                        configurationForMenuAtLocation:(CGPoint)location {
    __weak typeof(self) weak = self;
    return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil actionProvider:^UIMenu *(NSArray *suggested) {
        TPHiddenLine *s = weak;
        NSString *rule = s.section ? objc_getAssociatedObject(s.section, kTPFilterRuleKey) : nil;
        NSMutableArray *acts = [NSMutableArray array];
        [acts addObject:[UIAction actionWithTitle:TPL(@"Show This Post") image:[UIImage systemImageNamed:@"eye"] identifier:nil
                                          handler:^(UIAction *a) { [weak tapped]; }]];
        if (rule.length) {
            [acts addObject:[UIAction actionWithTitle:TPL(@"Mute for 24 Hours Only") image:[UIImage systemImageNamed:@"clock"] identifier:nil
                                              handler:^(UIAction *a) {
                [TPPrefs setExpiry:[NSDate dateWithTimeIntervalSinceNow:24 * 3600] forMutedRule:rule];
                [TPHUD toast:[NSString stringWithFormat:TPL(@"%@ is now muted for 24 hours"), rule]];
            }]];
        }
        [acts addObject:[UIAction actionWithTitle:TPL(@"Manage Muted Rules") image:[UIImage systemImageNamed:@"list.bullet"] identifier:nil
                                          handler:^(UIAction *a) { [TPSettingsViewController presentMutedRules]; }]];
        if (rule.length) {
            UIAction *del = [UIAction actionWithTitle:TPL(@"Delete This Rule") image:[UIImage systemImageNamed:@"trash"] identifier:nil
                                              handler:^(UIAction *a) {
                NSMutableArray *rules = [[TPPrefs mutedRules] mutableCopy];
                [rules removeObject:rule];
                [TPPrefs setMutedRules:rules];
                [weak tapped];   // this post comes back now; others hidden by it on the next refresh
                [TPHUD toast:TPL(@"Rule deleted. Other posts it hid come back when the feed refreshes.")];
            }];
            del.attributes = UIMenuElementAttributesDestructive;
            [acts addObject:del];
        }
        return [UIMenu menuWithTitle:rule.length ? rule : @"" children:acts];
    }];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    CGFloat showW = [_show sizeThatFits:CGSizeMake(120, 20)].width;
    _show.frame = CGRectMake(b.size.width - 16 - showW, 0, showW, kTPHiddenLineH);
    _label.frame = CGRectMake(16, 0, CGRectGetMinX(_show.frame) - 24, kTPHiddenLineH);
    [self viewWithTag:1].frame = CGRectMake(0, kTPHiddenLineH - 0.5, b.size.width, 0.5);
}
- (void)tapped {
    id sc = self.section;
    if (!sc) return;
    [TPUI hapticLight];
    objc_setAssociatedObject(sc, kTPRevealedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    TPRestyleSection(sc);
    TPInvalidateSectionController(sc);
}
@end

static UIColor *TPFeedBackground(UIView *v) {
    for (UIView *p = v.superview; p; p = p.superview) {
        UIColor *c = p.backgroundColor;
        if (c && CGColorGetAlpha(c.CGColor) > 0.9) return c;
    }
    return UIColor.systemBackgroundColor;
}

static void TPRemoveHiddenLine(UICollectionViewCell *cell) {
    TPHiddenLine *line = objc_getAssociatedObject(cell, kTPHiddenLineKey);
    if (line) {
        [line removeFromSuperview];
        objc_setAssociatedObject(cell, kTPHiddenLineKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        NSNumber *clips = objc_getAssociatedObject(cell, kTPCellClipsKey);
        if (clips) cell.clipsToBounds = clips.boolValue;
    }
    if (objc_getAssociatedObject(cell, kTPCellCollapsedKey)) {
        objc_setAssociatedObject(cell, kTPCellCollapsedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        NSNumber *clips = objc_getAssociatedObject(cell, kTPCellClipsKey);
        if (clips) cell.clipsToBounds = clips.boolValue;
        cell.hidden = NO;
    }
}

// Rows after the first are collapsed to almost no height. Hiding alone isn't enough: the
// collection view re-applies each row's layout (which un-hides it) without asking for the cell
// again, and an unclipped row then draws its full content over the next post. Clipping to the
// collapsed height keeps it invisible even when it's shown.
static void TPCollapseCell(UICollectionViewCell *cell, id sc) {
    if (!objc_getAssociatedObject(cell, kTPCellCollapsedKey)) {
        if (!objc_getAssociatedObject(cell, kTPHiddenLineKey))
            objc_setAssociatedObject(cell, kTPCellClipsKey, @(cell.clipsToBounds), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        TPWeakBox *box = [TPWeakBox new];
        box.object = sc;
        objc_setAssociatedObject(cell, kTPCellCollapsedKey, box, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else {
        ((TPWeakBox *)objc_getAssociatedObject(cell, kTPCellCollapsedKey)).object = sc;
    }
    cell.clipsToBounds = YES;
    cell.hidden = YES;
}

static void TPStyleFilteredCell(UICollectionViewCell *cell, NSInteger item, id sc) {
    TPHiddenLine *line = objc_getAssociatedObject(cell, kTPHiddenLineKey);
    if (!TPSectionFiltered(sc)) {
        TPRemoveHiddenLine(cell);
        cell.hidden = NO;
        return;
    }
    if (item != 0) {
        if (line) { TPRemoveHiddenLine(cell); line = nil; }
        TPCollapseCell(cell, sc);
        return;
    }
    if (objc_getAssociatedObject(cell, kTPCellCollapsedKey)) TPRemoveHiddenLine(cell);
    cell.hidden = NO;
    if (!line) {
        objc_setAssociatedObject(cell, kTPCellClipsKey, @(cell.clipsToBounds), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        line = [[TPHiddenLine alloc] initWithFrame:cell.bounds];
        objc_setAssociatedObject(cell, kTPHiddenLineKey, line, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    cell.clipsToBounds = YES;
    line.section = sc;
    line.frame = cell.bounds;
    line.backgroundColor = TPFeedBackground(cell);
    NSString *reason = objc_getAssociatedObject(sc, kTPFilterReasonKey);
    line.label.text = reason.length ? [NSString stringWithFormat:@"%@ · %@", TPL(@"1 post hidden"), reason] : TPL(@"1 post hidden");
    [cell addSubview:line];
    [cell bringSubviewToFront:line];
}

// Re-style the section's cells already on screen (a filter decided after they were shown, or Show).
static void TPRestyleSection(id sc) {
    id ctx = [sc respondsToSelector:@selector(collectionContext)] ? [sc performSelector:@selector(collectionContext)] : nil;
    SEL visSel = NSSelectorFromString(@"visibleCellsForSectionController:");
    SEL idxSel = NSSelectorFromString(@"indexForCell:sectionController:");
    if (!ctx || ![ctx respondsToSelector:visSel] || ![ctx respondsToSelector:idxSel]) return;
    NSArray *cells = ((id (*)(id, SEL, id))objc_msgSend)(ctx, visSel, sc);
    for (UICollectionViewCell *c in cells) {
        NSInteger idx = ((NSInteger (*)(id, SEL, id, id))objc_msgSend)(ctx, idxSel, c, sc);
        TPStyleFilteredCell(c, idx, sc);
    }
}

static void TPMarkFiltered(id sc, NSString *reason) {
    if (!sc || [objc_getAssociatedObject(sc, kTPRevealedKey) boolValue]) return;
    if ([objc_getAssociatedObject(sc, kTPFilteredSectionKey) boolValue]) return;
    objc_setAssociatedObject(sc, kTPFilteredSectionKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(sc, kTPFilterReasonKey, reason, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [TPPrefs recordFilteredPostWithReason:reason];
    TPRestyleSection(sc);
    TPInvalidateSectionController(sc);
    // The match is often found while the post's rows are still being built (say in the text row),
    // when the rows built just before it (the header) don't count as on screen yet and so miss the
    // restyle above. Restyle again once they're in place, and after the section has shrunk.
    __weak id weakSC = sc;
    dispatch_async(dispatch_get_main_queue(), ^{ id s2 = weakSC; if (s2) TPRestyleSection(s2); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        id s2 = weakSC; if (s2) TPRestyleSection(s2);
    });
}

// Brings back a post that was hidden before it turned out to be one that must stay.
static void TPUnmarkFiltered(id sc) {
    if (![objc_getAssociatedObject(sc, kTPFilteredSectionKey) boolValue]) return;
    objc_setAssociatedObject(sc, kTPFilteredSectionKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(sc, kTPFilterReasonKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(sc, kTPFilterRuleKey, nil, OBJC_ASSOCIATION_COPY_NONATOMIC);
    TPRestyleSection(sc);
    TPInvalidateSectionController(sc);
    __weak id weakSC = sc;
    dispatch_async(dispatch_get_main_queue(), ^{ id s2 = weakSC; if (s2) TPRestyleSection(s2); });
}

static void TPTrackPendingNewAccountSection(NSString *pk, id sc) {
    if (!pk.length || !sc) return;
    if (!gTPPendingNewAcctSections) {
        gTPPendingNewAcctSections = [NSMutableDictionary dictionary];
        [NSNotificationCenter.defaultCenter addObserverForName:TPAuthorInfoDidUpdateNotification
                                                        object:nil
                                                         queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(NSNotification *n) {
            if (![TPPrefs boolForKey:TPKeyHideNewAccounts]) return;
            NSString *updatedPk = n.userInfo[@"pk"];
            if (!updatedPk.length) return;
            NSHashTable *table = gTPPendingNewAcctSections[updatedPk];
            if (!table) return;
            [gTPPendingNewAcctSections removeObjectForKey:updatedPk];
            if (![TPAuthorInfo isNewAccountForPk:updatedPk]) return;
            for (id pendingSC in table.allObjects) TPMarkFiltered(pendingSC, TPL(@"New account"));
        }];
    }
    if (gTPPendingNewAcctSections.count > 300) [gTPPendingNewAcctSections removeAllObjects];
    NSHashTable *table = gTPPendingNewAcctSections[pk];
    if (!table) {
        table = [NSHashTable weakObjectsHashTable];
        gTPPendingNewAcctSections[pk] = table;
    }
    [table addObject:sc];
}

// A map keyed by the class itself (compared by address): these are asked for every row measured, and
// making the class's name each time was a needless allocation. A map table that only compares the
// pointer is used rather than a dictionary: a dictionary copies its keys, and a class written purely
// in Swift (as some of Threads' view models are since 458) can't be copied, which crashed the app.
static NSMapTable *TPClassMap(void) {
    return [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsOpaqueMemory | NSPointerFunctionsOpaquePersonality
                                 valueOptions:NSPointerFunctionsStrongMemory];
}

// Whether a section is a post. Threads builds every post, reply and quote with one section controller;
// any other kind that turns out to have a post's header counts too, should it be renamed.
static BOOL TPSectionIsPost(id sc, BOOL isHeader) {
    static Class cls;
    if (!cls) cls = objc_getClass("_TtC30BCNFeedSectionControllerPlugin24BCNFeedSectionController");
    if (cls && [sc isKindOfClass:cls]) return YES;
    static NSMapTable *others;   // classes seen with a header
    if (!others) others = TPClassMap();
    if (isHeader) [others setObject:@YES forKey:[sc class]];
    return [others objectForKey:[sc class]] != nil;
}

// Whether a row is in the card Threads makes for sharing a post to a story. The card is drawn at a
// size worked out from Threads' own row heights, often off screen, so its rows are left as Threads
// made them (no filtering), except for the author info's line, which TPFitSharePicture makes room for.
// Its section controller is only used there, which tells it apart before the card is placed.
static BOOL TPRowIsInShareCard(id sc, UICollectionView *cv) {
    static Class cls;
    if (!cls) cls = objc_getClass("_TtC18BCNExternalSharing35BCNExternalSharingSectionController");
    if (cls && [sc isKindOfClass:cls]) { [TPAuthorInfo markShareCard:cv]; return YES; }
    return [TPAuthorInfo viewIsInShareCard:cv];
}

// The picture itself: Threads lays the post out in a view as high as the sum of its own row heights
// (which don't include the author info's line), then draws that view at the size it has by then. So
// the view is made taller by the lines added. There are two such views: the story preview
// (459) uses IGThreadsPostNativeCardView, whose list has no view controller; other ways of sharing use
// BCNExportSnapshotViewController.
static UIViewController *TPSharePictureController(id adapter) {
    static Class cls;
    if (!cls) cls = objc_getClass("_TtC18BCNExternalSharing31BCNExportSnapshotViewController");
    if (!cls || ![adapter respondsToSelector:@selector(viewController)]) return nil;
    UIViewController *vc = [adapter performSelector:@selector(viewController)];
    return [vc isKindOfClass:cls] ? vc : nil;
}
static UIView *TPSharePictureCard(UIView *v) {
    static Class cls;
    if (!cls) cls = objc_getClass("_TtC24IGThreadsPostStickerCard27IGThreadsPostNativeCardView");
    if (!cls) return nil;
    while (v && ![v isKindOfClass:cls]) v = v.superview;
    return v;
}

// One line on how a picture's list ended up: whether its rows fit, and what it sits in.
static NSString *TPSharePictureState(UIView *view, UICollectionView *cv) {
    CGFloat content = cv.collectionViewLayout.collectionViewContentSize.height;
    return [NSString stringWithFormat:@"%@ %@, list %@, rows %.1f pt high%@", NSStringFromClass(view.class), NSStringFromCGSize(view.bounds.size),
            NSStringFromCGRect(cv.frame), content, content > cv.bounds.size.height + 0.5 ? @" (CUT)" : @""];
}

// A header in a list that belongs to no view controller or isn't on screen, and wasn't recognised as
// a picture: noted once per list, so a picture Threads makes in yet another way can be found.
static void TPLogUnknownPicture(id adapter, id sc, UICollectionView *cv) {
    if (![TPPrefs boolForKey:TPKeyDebugToast]) return;
    static const void *kLogged = &kLogged;
    if (objc_getAssociatedObject(cv, kLogged)) return;
    UIViewController *vc = [adapter respondsToSelector:@selector(viewController)] ? [adapter performSelector:@selector(viewController)] : nil;
    if (vc && cv.window) return;
    objc_setAssociatedObject(cv, kLogged, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSMutableArray<NSString *> *up = [NSMutableArray array];
    for (UIResponder *r = cv.nextResponder; r && up.count < 8; r = r.nextResponder) [up addObject:NSStringFromClass(r.class)];
    TPLogWrite(@"share-card", [NSString stringWithFormat:@"not a known picture: window=%d vc=%@ rows by %@, inside %@, size %@", cv.window != nil,
                               vc ? NSStringFromClass(vc.class) : @"none", NSStringFromClass([sc class]), [up componentsJoinedByString:@" < "], NSStringFromCGSize(cv.bounds.size)]);
}

static const void *kTPShareGrownKey = &kTPShareGrownKey;   // on the view: @[height it was given, how much of it is ours]
// Makes room for the author info's lines. YES if the height changed: the view's own parts then have
// to be laid out again.
static BOOL TPFitSharePicture(UIView *view) {
    UICollectionView *cv = (UICollectionView *)TPFindView(view, [UICollectionView class], 5);
    id adapter = nil;
    for (id cand in @[cv.dataSource ?: (id)NSNull.null, cv.delegate ?: (id)NSNull.null])
        if ([cand respondsToSelector:@selector(sectionControllerForSection:)]) { adapter = cand; break; }
    if (!cv || !adapter) return NO;
    [cv layoutIfNeeded];   // a header is only known once its cell is made
    NSUInteger lines = 0;
    for (NSInteger s = 0; s < cv.numberOfSections; s++) {
        id sc = [adapter sectionControllerForSection:s];
        if (sc) lines += [(NSIndexSet *)objc_getAssociatedObject(sc, kTPHeaderRowsKey) count];
    }
    CGFloat extra = lines * [TPAuthorInfo shareLineHeight], h = view.bounds.size.height;
    // Threads sets its own height again right before drawing; only a height set here includes ours.
    NSArray<NSNumber *> *grown = objc_getAssociatedObject(view, kTPShareGrownKey);
    CGFloat own = grown && fabs(h - grown[0].doubleValue) < 0.5 ? h - grown[1].doubleValue : h;
    if (own <= 0 || fabs(own + extra - h) < 0.25) return NO;
    objc_setAssociatedObject(view, kTPShareGrownKey, @[@(own + extra), @(extra)], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    CGFloat grow = own + extra - h;
    if (CGAffineTransformIsIdentity(view.transform)) {
        CGRect f = view.frame;
        f.size.height += grow;
        view.frame = f;
    } else {
        // Shown scaled: its frame is in scaled points, so grow its own bounds, keeping the top edge
        // in place. (Growing the frame would miss the height above, and be done again every layout.)
        CGAffineTransform t = view.transform;
        CGFloat dy = grow * view.layer.anchorPoint.y;
        CGRect b = view.bounds;
        b.size.height += grow;
        view.bounds = b;
        view.center = CGPointMake(view.center.x + t.c * dy, view.center.y + t.d * dy);
    }
    // Every row measured again, now with its line.
    UICollectionViewLayout *layout = cv.collectionViewLayout;
    UICollectionViewLayoutInvalidationContext *ctx = [[[layout class] invalidationContextClass] new];
    NSMutableArray<NSIndexPath *> *all = [NSMutableArray array];
    for (NSInteger s = 0; s < cv.numberOfSections; s++)
        for (NSInteger i = 0; i < [cv numberOfItemsInSection:s]; i++) [all addObject:[NSIndexPath indexPathForItem:i inSection:s]];
    if (all.count) [ctx invalidateItemsAtIndexPaths:all];
    if ([ctx isKindOfClass:[UICollectionViewFlowLayoutInvalidationContext class]])
        ((UICollectionViewFlowLayoutInvalidationContext *)ctx).invalidateFlowLayoutDelegateMetrics = YES;
    [layout invalidateLayoutWithContext:ctx];
    if ([TPPrefs boolForKey:TPKeyDebugToast])
        TPLogWrite(@"share-card", [NSString stringWithFormat:@"%@ %.1f -> %.1f pt high (%lu author lines)", NSStringFromClass(view.class), own, own + extra, (unsigned long)lines]);
    return YES;
}

static const void *kTPComposerKey = &kTPComposerKey;
// Whether a collection view belongs to a composer (new post, reply, quote). Looked up once per view.
static BOOL TPCollectionViewIsComposer(UIView *cv) {
    if (!cv) return NO;
    NSNumber *known = objc_getAssociatedObject(cv, kTPComposerKey);
    if (known) return known.boolValue;
    BOOL composer = NO, found = NO;
    for (UIResponder *r = cv.nextResponder; r; r = r.nextResponder) {
        if (![r isKindOfClass:[UIViewController class]]) continue;
        found = YES;
        if ([NSStringFromClass(r.class) containsString:@"Composer"]) { composer = YES; break; }
    }
    // Not in a window yet: decide later, once the view controllers are known.
    if (found) objc_setAssociatedObject(cv, kTPComposerKey, @(composer), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return composer;
}

// Whether a row is a post header, known before its cell exists: a binding section controller keeps
// one view model per row, and the header's is BCNFeedItemHeaderCellViewModel. Rows measured with
// the extra line from the start don't grow later, so nothing moves while scrolling.
// Feed posts' section controllers aren't binding ones, so for them it's learned from the rows' own
// height (as Threads measures it, before the extra line): per section controller class, how often a
// row of a given height turned out to be a header or something else once its cell was made. A
// header is the same height post after post (one for a plain name line, another for a wrapped one),
// so after a few posts every header is measured with its line straight away.
// (Until 1.35.1 only the first row was learned, and given up for good the first time it wasn't a
// header: a repost or "suggested" line above the name, common in the feed, turned prediction off
// for the rest of the session, so every post's header grew after being shown and the feed was
// re-measured and pushed while scrolling.)
static const void *kTPRowHeightsKey = &kTPRowHeightsKey;   // on a section controller: item -> its last measured height
static NSMapTable *gTPHeaderHeights;   // class -> { height in half points -> headers | others << 16 }
static NSNumber *TPHeightKey(CGFloat h) { return @((long)lround(h * 2)); }

// Noted for every row measured while the own line is on, so the row can be learned once its cell is made.
static void TPNoteRowHeight(id sc, NSInteger item, CGFloat h) {
    NSMutableDictionary *d = objc_getAssociatedObject(sc, kTPRowHeightsKey);
    if (!d) { d = [NSMutableDictionary dictionary]; objc_setAssociatedObject(sc, kTPRowHeightsKey, d, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
    d[@(item)] = @(h);
}
static void TPLearnRowHeight(id sc, NSInteger item, BOOL isHeader) {
    if (!sc) return;
    NSNumber *h = [objc_getAssociatedObject(sc, kTPRowHeightsKey) objectForKey:@(item)];
    if (!h || h.doubleValue <= 0) return;
    if (!gTPHeaderHeights) gTPHeaderHeights = TPClassMap();
    Class cls = [sc class];
    NSMutableDictionary *byH = [gTPHeaderHeights objectForKey:cls];
    if (!byH) { byH = [NSMutableDictionary dictionary]; [gTPHeaderHeights setObject:byH forKey:cls]; }
    NSNumber *k = TPHeightKey(h.doubleValue);
    NSUInteger v = [byH[k] unsignedIntegerValue], hd = v & 0xFFFF, ot = v >> 16;
    if (isHeader) hd = MIN(hd + 1, (NSUInteger)60000); else ot = MIN(ot + 1, (NSUInteger)60000);
    byH[k] = @(hd | (ot << 16));
}
// Seen as a header at least 3 times and almost never (under 1 in 20) as anything else. A wrong
// guess is taken back when the cell is made (the row shrinks again), so this needn't be perfect.
static BOOL TPRowIsHeaderByHeight(id sc, CGFloat h) {
    if (!sc || h <= 0 || !gTPHeaderHeights) return NO;
    NSUInteger v = [[[gTPHeaderHeights objectForKey:[sc class]] objectForKey:TPHeightKey(h)] unsignedIntegerValue];
    NSUInteger hd = v & 0xFFFF, ot = v >> 16;
    return hd >= 3 && ot * 20 < hd;
}

static BOOL TPRowIsHeaderModel(id sc, NSInteger item, CGFloat height) {
    if (TPRowIsHeaderByHeight(sc, height)) return YES;
    static SEL vmSel;
    if (!vmSel) vmSel = NSSelectorFromString(@"viewModels");
    if (![sc respondsToSelector:vmSel]) return NO;
    NSArray *vms = ((id (*)(id, SEL))objc_msgSend)(sc, vmSel);
    if (![vms isKindOfClass:[NSArray class]] || item < 0 || (NSUInteger)item >= vms.count) return NO;
    static NSMapTable *known;
    if (!known) known = TPClassMap();
    Class cls = [vms[item] class];
    NSNumber *is = [known objectForKey:cls];
    if (!is) { is = @([NSStringFromClass(cls) containsString:@"FeedItemHeaderCellViewModel"]); [known setObject:is forKey:cls]; }
    return is.boolValue;
}

// A header row found only when its cell is made grows by the extra line after it was measured. Above
// the visible area (scrolling up) that pushes everything below it down, so the content seems to
// move faster than the finger; the scroll position is moved by the same amount to keep it still.
// Every such row found while the feed is built (often several in one layout pass) is collected and
// handled together at the end of that pass: one re-measure and one layout for all of them, rather
// than one full update of the list for each row, which made scrolling stutter.
@interface TPPendingGrow : NSObject
@property (nonatomic, weak) id sc;
@property (nonatomic, weak) UICollectionView *cv;
@property (nonatomic) NSInteger item;
@property (nonatomic) CGFloat delta;
@end
@implementation TPPendingGrow
@end
static NSMutableArray<TPPendingGrow *> *gTPPendingGrows;
// For the debug log: header rows measured with the line in advance, found only once shown, and
// measured as a header in advance but turning out to be something else.
static NSUInteger gTPHeadersPredicted, gTPHeadersLate, gTPHeadersWrong;

static void TPFlushPendingGrows(void) {
    NSArray<TPPendingGrow *> *list = gTPPendingGrows;
    gTPPendingGrows = nil;
    if (!list.count) return;
    TP_PERF_SCOPE(TPPerfGrowFlush);
    SEL inv = NSSelectorFromString(@"invalidateLayoutForSectionController:completion:");
    SEL secSel = NSSelectorFromString(@"sectionForSectionController:");
    // Grouped by collection view (the feed, a thread page...).
    NSMapTable<UICollectionView *, NSMutableArray<TPPendingGrow *> *> *byCV = [NSMapTable strongToStrongObjectsMapTable];
    for (TPPendingGrow *g in list) {
        UICollectionView *c = g.cv;
        if (!c || !g.sc) continue;
        NSMutableArray *a = [byCV objectForKey:c];
        if (!a) { a = [NSMutableArray array]; [byCV setObject:a forKey:c]; }
        [a addObject:g];
    }
    for (UICollectionView *c in byCV) {
        CGPoint before = c.contentOffset;
        CGFloat top = before.y + c.adjustedContentInset.top;
        CGFloat shift = 0;
        NSUInteger above = 0;
        NSMutableArray *scs = [NSMutableArray array];
        id ctx = nil;
        for (TPPendingGrow *g in [byCV objectForKey:c]) {
            id s = g.sc;
            id sctx = [s respondsToSelector:@selector(collectionContext)] ? [s performSelector:@selector(collectionContext)] : nil;
            if (!sctx || ![sctx respondsToSelector:inv]) continue;
            ctx = sctx;
            if (![scs containsObject:s]) [scs addObject:s];
            // Where the row is now, before anything changes: the feed may have moved since, and
            // sections may have been added or removed above it.
            NSInteger sec = NSNotFound;
            @try { if ([sctx respondsToSelector:secSel]) sec = ((NSInteger (*)(id, SEL, id))objc_msgSend)(sctx, secSel, s); } @catch (__unused id e) {}
            UICollectionViewLayoutAttributes *now = sec != NSNotFound && sec >= 0 && sec < c.numberOfSections && g.item < [c numberOfItemsInSection:sec]
                ? [c.collectionViewLayout layoutAttributesForItemAtIndexPath:[NSIndexPath indexPathForItem:g.item inSection:sec]] : nil;
            if (now && CGRectGetMinY(now.frame) < top) { shift += g.delta; above++; }
        }
        if (!scs.count || !ctx) continue;
        [UIView performWithoutAnimation:^{
            for (id s in scs) ((void (*)(id, SEL, id, id))objc_msgSend)([s performSelector:@selector(collectionContext)], inv, s, nil);
            if (shift != 0) [c layoutIfNeeded];
        }];
        // Only if UIKit didn't already keep the position itself.
        if (shift != 0 && fabs(c.contentOffset.y - before.y) < 0.5) c.contentOffset = CGPointMake(before.x, before.y + shift);
        TPLogWrite(@"layout", [NSString stringWithFormat:@"own line: %lu rows re-measured after being shown (%lu above the screen, %lu posts); headers so far: %lu measured in advance, %lu late, %lu wrong guesses",
                               (unsigned long)[byCV objectForKey:c].count, (unsigned long)above, (unsigned long)scs.count,
                               (unsigned long)gTPHeadersPredicted, (unsigned long)gTPHeadersLate, (unsigned long)gTPHeadersWrong]);
    }
}

static void TPInvalidateSectionKeepingOffset(id sc, UICollectionView *cv, NSIndexPath *path, CGFloat delta) {
    if (!sc || !cv || delta == 0) return;
    if (!gTPPendingGrows) {
        gTPPendingGrows = [NSMutableArray array];
        dispatch_async(dispatch_get_main_queue(), ^{ TPFlushPendingGrows(); });
    }
    TPPerfCount(TPPerfGrowRow);
    TPPendingGrow *g = [TPPendingGrow new];
    g.sc = sc; g.cv = cv; g.item = path.item; g.delta = delta;
    [gTPPendingGrows addObject:g];
}

// Block Ads, last line: some accounts (a server-side test) get ads mixed into the feed itself,
// past the ad manager hooks above. Such a post is still built from ad-only cells (the ad
// attachment and the "why am I seeing this ad" line), so the first of those marks its section as
// an ad; every row of it is then measured with no height. Decided once per section.
static const void *kTPAdSectionKey = &kTPAdSectionKey;
static const void *kTPAdClipKey = &kTPAdClipKey;   // a cell's own clipsToBounds while it shows an ad row
static const void *kTPAdTouchKey = &kTPAdTouchKey; // and its own userInteractionEnabled
// Clipping only hides what's drawn. The post header lets its profile picture be tapped below the
// header row's own bounds, so a collapsed ad's header still took taps on the top of the next post
// (and opened the advertiser's profile). An ad row takes no touches at all.
static void TPClipAdCell(UICollectionViewCell *cell) {
    if (!cell) return;
    if (!objc_getAssociatedObject(cell, kTPAdClipKey)) {
        objc_setAssociatedObject(cell, kTPAdClipKey, @(cell.clipsToBounds), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(cell, kTPAdTouchKey, @(cell.userInteractionEnabled), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    cell.clipsToBounds = YES;
    cell.userInteractionEnabled = NO;
}
static BOOL TPSectionIsAd(id sc) {
    return sc && [objc_getAssociatedObject(sc, kTPAdSectionKey) boolValue] && [TPPrefs boolForKey:TPKeyBlockAds];
}
static BOOL TPIsAdCell(UICollectionViewCell *cell) {
    static NSMutableDictionary<NSString *, NSNumber *> *known;
    if (!known) known = [NSMutableDictionary dictionary];
    NSString *cls = NSStringFromClass(cell.class);
    NSNumber *is = known[cls];
    if (!is) {
        is = @([cls containsString:@"FeedAdsAttachmentCell"] || [cls containsString:@"FeedAdTransparencyDisclaimerCell"]);
        known[cls] = is;
    }
    return is.boolValue;
}
// Collapse an ad's section. It goes through IGListKit's own update queue (a batch update), so it
// waits for an update already running, such as the next page being added at the bottom; changing
// the layout in the middle of that left the feed stuck on its loading row. The part of the ad above
// the top of the visible area shrinks away, so the scroll position moves up by the same amount and
// what's on screen stays put.
static void TPCollapseAdSection(id sc, UICollectionView *cv, NSInteger section) {
    NSInteger n = [cv numberOfItemsInSection:section];
    // Rows of this ad already on screen (the header, the text) were made before the ad was known;
    // clip them too, or their content stays drawn over the next post once the rows shrink.
    for (NSInteger i = 0; i < n; i++) TPClipAdCell([cv cellForItemAtIndexPath:[NSIndexPath indexPathForItem:i inSection:section]]);
    id ctx = [sc respondsToSelector:@selector(collectionContext)] ? [sc performSelector:@selector(collectionContext)] : nil;
    SEL batch = NSSelectorFromString(@"performBatchAnimated:updates:completion:");
    if (!ctx || ![ctx respondsToSelector:batch]) { TPInvalidateSectionController(sc); return; }
    __weak id weakSC = sc;
    __weak UICollectionView *weakCV = cv;
    __block CGFloat above = 0;
    __block CGPoint before = CGPointZero;
    void (^updates)(id) = ^(id batchContext) {
        id s = weakSC;
        UICollectionView *c = weakCV;
        if (!s || !c) return;
        // Measured now, when the update actually runs: the section may have moved meanwhile.
        NSInteger sec = NSNotFound;
        @try {
            id adapter = [s respondsToSelector:@selector(collectionContext)] ? [s performSelector:@selector(collectionContext)] : nil;
            SEL secSel = NSSelectorFromString(@"sectionForSectionController:");
            if ([adapter respondsToSelector:secSel]) sec = ((NSInteger (*)(id, SEL, id))objc_msgSend)(adapter, secSel, s);
        } @catch (__unused id e) {}
        if (sec != NSNotFound && sec >= 0 && sec < c.numberOfSections) {
            CGFloat top = c.contentOffset.y + c.adjustedContentInset.top;
            NSInteger m = [c numberOfItemsInSection:sec];
            for (NSInteger i = 0; i < m; i++) {
                UICollectionViewLayoutAttributes *a = [c.collectionViewLayout layoutAttributesForItemAtIndexPath:[NSIndexPath indexPathForItem:i inSection:sec]];
                if (a) above += MAX(0, MIN(CGRectGetMaxY(a.frame), top) - CGRectGetMinY(a.frame));
            }
            before = c.contentOffset;
            NSIndexSet *all = [NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, (NSUInteger)m)];
            SEL inv = NSSelectorFromString(@"invalidateLayoutInSectionController:atIndexes:");
            if ([batchContext respondsToSelector:inv]) ((void (*)(id, SEL, id, id))objc_msgSend)(batchContext, inv, s, all);
            else if ([batchContext respondsToSelector:@selector(reloadSectionController:)]) [batchContext performSelector:@selector(reloadSectionController:) withObject:s];
        }
    };
    void (^done)(BOOL) = ^(BOOL finished) {
        UICollectionView *c = weakCV;
        if (!c || above <= 0) return;
        if (fabs(c.contentOffset.y - before.y) < 0.5)
            c.contentOffset = CGPointMake(before.x, MAX(-c.adjustedContentInset.top, before.y - above));
    };
    ((void (*)(id, SEL, BOOL, id, id))objc_msgSend)(ctx, batch, NO, updates, done);
}

// The post a thread page is about, kept by its section controller rather than by its position: posts
// above it (scrolling up from a reply) move it down, and must not take its place. A reply's page
// starts with the post it answers, so the page itself is asked which post was opened; the first post
// seen only stands in until that one is found.
@interface TPThreadFirstPost : NSObject
@property (nonatomic, weak) id sc;
@property (nonatomic) NSInteger section;   // where it was last seen
@property (nonatomic, strong) id ident;    // the list's own identifier of the post
@property (nonatomic, copy) NSDictionary *post;   // its code and media id, from its header
@property (nonatomic) BOOL opened;   // known to be the post that was opened, not just the first one seen
@end
@implementation TPThreadFirstPost
@end
static id TPDiffIdentifier(id object) {
    return [object respondsToSelector:@selector(diffIdentifier)] ? [object performSelector:@selector(diffIdentifier)] : nil;
}
static NSDictionary *TPPostOfHeaderCell(UIView *cell) {
    NSMutableArray<UIView *> *hdrs = [NSMutableArray array];
    TPCollectHeaders(cell, hdrs, 0);
    return hdrs.count ? [TPAuthorInfo postInfoInHeader:hdrs.firstObject] : nil;
}
static NSInteger TPSectionOfController(IGListAdapter *adapter, id sc) {
    SEL secSel = NSSelectorFromString(@"sectionForSectionController:");
    NSInteger s = sc && [adapter respondsToSelector:secSel] ? ((NSInteger (*)(id, SEL, id))objc_msgSend)(adapter, secSel, sc) : NSNotFound;
    return s >= 0 ? s : NSNotFound;
}
// Looks for the post the page was opened for, in the list (it's found there before its rows are
// made) or in this row's header, and keeps it as the page's post.
static void TPFindOpenedPost(IGListAdapter *adapter, UICollectionView *cv, UIViewController *page, UIView *cell, id sc, NSInteger section, BOOL isHeader) {
    TPThreadFirstPost *first = objc_getAssociatedObject(cv, kTPThreadFirstPostKey);
    NSInteger known = first.opened ? TPSectionOfController(adapter, first.sc) : NSNotFound;
    if (known != NSNotFound && (!isHeader || section <= known)) return;
    NSDictionary<NSString *, NSString *> *ids = [TPAuthorInfo postIdsOfThreadPage:page];
    NSArray *objects = ids.count && [adapter respondsToSelector:@selector(objects)] ? [adapter objects] : nil;
    NSInteger found = NSNotFound;
    if (known == NSNotFound) {
        // From the end: should the ids differ, the lower post is the reply and the other is above it.
        for (NSInteger i = (NSInteger)objects.count - 1; i >= 0 && found == NSNotFound; i--) {
            NSString *pk = [TPAuthorInfo mediaIdOfListObject:objects[(NSUInteger)i]];
            if (pk && [ids.allValues containsObject:pk]) found = i;
        }
    }
    BOOL inList = found != NSNotFound;
    NSDictionary *post = isHeader ? TPPostOfHeaderCell(cell) : nil;
    if (post && (!inList || section > found) && [TPAuthorInfo post:post isOneOf:ids.allValues]) { found = section; inList = NO; }
    if (found == NSNotFound) {
        if (!first && isHeader && [TPPrefs boolForKey:TPKeyDebugToast])
            TPLogWrite(@"thread-page", [NSString stringWithFormat:@"opened post not found yet, first post %@, page says %@", post[@"mediaId"] ?: post[@"code"], ids]);
        return;
    }
    TPThreadFirstPost *opened = [TPThreadFirstPost new];
    opened.opened = YES;
    opened.section = found;
    opened.sc = found == section ? sc : [adapter sectionControllerForSection:found];
    opened.ident = TPDiffIdentifier(found < (NSInteger)objects.count ? objects[(NSUInteger)found] : nil);
    opened.post = found == section && post ? post : @{ @"mediaId": [TPAuthorInfo mediaIdOfListObject:objects[(NSUInteger)found]] ?: @"" };
    objc_setAssociatedObject(cv, kTPThreadFirstPostKey, opened, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // It and the posts above it stay, also if a muted rule got to one of them first.
    for (NSInteger i = 0; i <= found; i++) TPUnmarkFiltered([adapter sectionControllerForSection:i]);
    if ([TPPrefs boolForKey:TPKeyDebugToast])
        TPLogWrite(@"thread-page", [NSString stringWithFormat:@"opened post at %ld (from the %@), page says %@", (long)found, inList ? @"list" : @"header", ids]);
}
static BOOL TPThreadRowIsProtected(IGListAdapter *adapter, UICollectionView *cv, UIViewController *page, UIView *cell, id sc, NSInteger section, BOOL isHeader) {
    TPFindOpenedPost(adapter, cv, page, cell, sc, section, isHeader);
    TPThreadFirstPost *first = objc_getAssociatedObject(cv, kTPThreadFirstPostKey);
    if (!first) {
        if (!isHeader) return YES;   // a row before any post
        first = [TPThreadFirstPost new];
        first.sc = sc;
        first.section = section;
        first.ident = TPDiffIdentifier([adapter respondsToSelector:@selector(objectAtSection:)] ? [adapter objectAtSection:section] : nil);
        first.post = TPPostOfHeaderCell(cell);
        objc_setAssociatedObject(cv, kTPThreadFirstPostKey, first, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return YES;
    }
    if (first.sc == sc) { first.section = section; return YES; }
    NSInteger now = TPSectionOfController(adapter, first.sc);
    if (now != NSNotFound) { first.section = now; return section <= now; }
    // The page was reloaded and the post made again, maybe further down by now: look for it in the list.
    NSArray *objects = first.ident && [adapter respondsToSelector:@selector(objects)] ? [adapter objects] : nil;
    for (NSUInteger i = 0; i < objects.count; i++) {
        if (![TPDiffIdentifier(objects[i]) isEqual:first.ident]) continue;
        first.section = (NSInteger)i;
        first.sc = [adapter sectionControllerForSection:(NSInteger)i];
        return section <= first.section;
    }
    // Not there under the same identifier: go by the post in the header, or by the place if that can't be read.
    if (isHeader) {
        NSDictionary *post = TPPostOfHeaderCell(cell);
        BOOL same = section == first.section;
        for (NSString *k in @[@"code", @"mediaId"])
            if (post[k] && first.post[k]) { same = [post[k] isEqual:first.post[k]]; break; }
        if (same) { first.sc = sc; first.section = section; return YES; }
    }
    return section <= first.section;
}

%hook _TtC18BCNExternalSharing31BCNExportSnapshotViewController
- (void)viewDidLayoutSubviews {
    %orig;
    if (TPFitSharePicture(((UIViewController *)self).view)) {
        %orig;   // its parts follow the view's new height
        [((UIViewController *)self).view.subviews makeObjectsPerformSelector:@selector(layoutIfNeeded)];
    }
}
%end

%hook _TtC24IGThreadsPostStickerCard27IGThreadsPostNativeCardView
- (void)layoutSubviews {
    %orig;
    UIView *card = (UIView *)self;
    if (TPFitSharePicture(card)) {
        %orig;   // the list and the card's outline follow the new height
        [card.subviews makeObjectsPerformSelector:@selector(layoutIfNeeded)];
    }
    if (![TPPrefs boolForKey:TPKeyDebugToast]) return;
    UICollectionView *cv = (UICollectionView *)TPFindView(card, [UICollectionView class], 3);
    if (cv) TPLogWrite(@"share-card", [@"laid out: " stringByAppendingString:TPSharePictureState(card, cv)]);
}
%end

%hook IGListAdapter
// The picture made for sharing: its rows exist once this update is done, and Threads draws it soon
// after. The room for the author info is made in between, and again when Threads sets its height.
- (void)performUpdatesAnimated:(BOOL)animated completion:(void (^)(BOOL))completion {
    UIViewController *vc = completion ? TPSharePictureController(self) : nil;
    if (!vc) { %orig; return; }
    void (^done)(BOOL) = [completion copy];
    __weak UIViewController *weakVC = vc;
    %orig(animated, ^(BOOL finished) {
        UIView *v = weakVC.viewIfLoaded;
        [v setNeedsLayout];
        [v layoutIfNeeded];
        [v setNeedsLayout];   // left pending, so Threads' own layout before drawing checks the height again
        done(finished);
    });
}
- (CGSize)sizeForItemAtIndexPath:(NSIndexPath *)path {
    CGSize r = %orig;
    TP_PERF_SCOPE(TPPerfSize);
    id sc = [self sectionControllerForSection:path.section];
    if (TPRowIsInShareCard(sc, self.collectionView)) {
        if ([(NSIndexSet *)objc_getAssociatedObject(sc, kTPHeaderRowsKey) containsIndex:(NSUInteger)path.item]) r.height += [TPAuthorInfo shareLineHeight];
        return r;
    }
    if (TPSectionIsAd(sc)) return CGSizeMake(r.width, 0.01);
    if (TPSectionFiltered(sc)) {
        return CGSizeMake(r.width, path.item == 0 ? kTPHiddenLineH : 0.01);
    }
    // A post's interest prompt row, once seen: no height, so hiding it leaves no gap (also for posts
    // already in the feed when the setting is turned on).
    if ([TPPrefs boolForKey:TPKeyHidePostFeedback]) {
        NSIndexSet *ask = sc ? objc_getAssociatedObject(sc, kTPInterestRowsKey) : nil;
        if ([ask containsIndex:(NSUInteger)path.item]) return CGSizeMake(r.width, 0.01);
    }
    CGFloat extra = [TPAuthorInfo extraHeaderHeight];
    if (extra > 0 && r.height > 0 && sc) {
        TPNoteRowHeight(sc, path.item, r.height);
        NSMutableIndexSet *rows = objc_getAssociatedObject(sc, kTPHeaderRowsKey);
        if (![rows containsIndex:(NSUInteger)path.item] && ![objc_getAssociatedObject(sc, kTPNoLineRowsKey) containsIndex:(NSUInteger)path.item]
            && !TPCollectionViewIsComposer(self.collectionView) && TPRowIsHeaderModel(sc, path.item, r.height)) {
            if (!rows) { rows = [NSMutableIndexSet indexSet]; objc_setAssociatedObject(sc, kTPHeaderRowsKey, rows, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
            [rows addIndex:(NSUInteger)path.item];
        }
        if ([rows containsIndex:(NSUInteger)path.item]) r.height += extra;
    }
    return r;
}
- (UICollectionViewCell *)collectionView:(UICollectionView *)cv cellForItemAtIndexPath:(NSIndexPath *)path {
    UICollectionViewCell *cell = %orig;
    TP_PERF_SCOPE(TPPerfCell);
    id sc = [self sectionControllerForSection:path.section];
    if (!sc) return cell;
    if (TPRowIsInShareCard(sc, cv)) {
        // A header gets the author info's line if there's info to show and the picture can be made
        // taller for it (TPFitSharePicture, which also has the row measured again).
        NSMutableArray<UIView *> *hdrs = [NSMutableArray array];
        TPCollectHeaders(cell, hdrs, 0);
        BOOL line = NO;
        UIView *card = TPSharePictureCard(cv);
        if (hdrs.count) {
            BOOL canGrow = card || TPSharePictureController(self), info = [TPAuthorInfo hasBadgeForPk:[TPAuthorInfo pkForHeader:hdrs.firstObject]];
            line = canGrow && info;
            if ([TPPrefs boolForKey:TPKeyDebugToast])
                TPLogWrite(@"share-card", [NSString stringWithFormat:@"header row %ld-%ld by %@: author info %@, picture %@", (long)path.section, (long)path.item,
                                           NSStringFromClass([sc class]), info ? @"ready" : @"not loaded", canGrow ? @"can grow" : @"can't grow"]);
        }
        NSMutableIndexSet *rows = objc_getAssociatedObject(sc, kTPHeaderRowsKey);
        // A header made after the card was laid out: the card is laid out, and made taller, once more.
        if (card && line != [rows containsIndex:(NSUInteger)path.item]) [card setNeedsLayout];
        if (line && !rows) { rows = [NSMutableIndexSet indexSet]; objc_setAssociatedObject(sc, kTPHeaderRowsKey, rows, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
        if (line) [rows addIndex:(NSUInteger)path.item]; else [rows removeIndex:(NSUInteger)path.item];
        if (hdrs.count) {
            objc_setAssociatedObject(cell, kTPCellShareKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(cell, kTPCellExtendedKey, @(line), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        for (UIView *h in hdrs) { [TPAuthorInfo setHeader:h hasExtraLine:line]; [h setNeedsLayout]; }
        return cell;
    }
    // An ad's rows have no height; keep their content from drawing outside it. Reused cells get
    // their own setting back.
    if (!TPSectionIsAd(sc) && [TPPrefs boolForKey:TPKeyBlockAds] && TPIsAdCell(cell)) {
        objc_setAssociatedObject(sc, kTPAdSectionKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [TPPrefs recordBlockedAds:1];
        TPDebug(TPL(@"Hid a sponsored post"));
        TPCollapseAdSection(sc, cv, path.section);
    }
    if (TPSectionIsAd(sc)) {
        TPClipAdCell(cell);
        return cell;
    }
    NSNumber *clip = objc_getAssociatedObject(cell, kTPAdClipKey);
    if (clip) {
        cell.clipsToBounds = clip.boolValue;
        NSNumber *touch = objc_getAssociatedObject(cell, kTPAdTouchKey);
        cell.userInteractionEnabled = touch ? touch.boolValue : YES;
        objc_setAssociatedObject(cell, kTPAdClipKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(cell, kTPAdTouchKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    static Class headerCls;
    if (!headerCls) headerCls = objc_getClass("_TtC21BCNFeedItemHeaderCell21BCNFeedItemHeaderCell");
    BOOL isHeader = (headerCls && [cell isKindOfClass:headerCls]);
    if (isHeader) TPLogUnknownPicture(self, sc, cv);
    if ([TPAuthorInfo extraHeaderHeight] > 0 && !TPCollectionViewIsComposer(cv)) TPLearnRowHeight(sc, path.item, isHeader);
    // A row measured as a header in advance that turned out to be something else.
    if (!isHeader) {
        NSMutableIndexSet *rows = objc_getAssociatedObject(sc, kTPHeaderRowsKey);
        if ([rows containsIndex:(NSUInteger)path.item]) {
            [rows removeIndex:(NSUInteger)path.item];
            NSMutableIndexSet *noLine = objc_getAssociatedObject(sc, kTPNoLineRowsKey);
            if (!noLine) { noLine = [NSMutableIndexSet indexSet]; objc_setAssociatedObject(sc, kTPNoLineRowsKey, noLine, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
            [noLine addIndex:(NSUInteger)path.item];   // not predicted again for this section
            CGFloat extra = [TPAuthorInfo extraHeaderHeight];
            if (extra > 0) { gTPHeadersWrong++; TPInvalidateSectionKeepingOffset(sc, cv, path, -extra); }
        }
    }
    // Note which row is the interest prompt (and forget a row that has become something else).
    static Class askCls;
    if (!askCls) askCls = objc_getClass("_TtC29BCNFeedItemSeeMoreSeeLessCell29BCNFeedItemSeeMoreSeeLessCell");
    NSMutableIndexSet *ask = objc_getAssociatedObject(sc, kTPInterestRowsKey);
    if (askCls && [cell isKindOfClass:askCls]) {
        if (!ask) { ask = [NSMutableIndexSet indexSet]; objc_setAssociatedObject(sc, kTPInterestRowsKey, ask, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
        [ask addIndex:(NSUInteger)path.item];
        // Re-measure once with the setting on, so the row collapses; and once more if it was
        // turned off and on again.
        BOOL hide = [TPPrefs boolForKey:TPKeyHidePostFeedback];
        if (hide != [objc_getAssociatedObject(sc, kTPInterestCollapsedKey) boolValue]) {
            objc_setAssociatedObject(sc, kTPInterestCollapsedKey, @(hide), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            if (hide) TPInvalidateSectionController(sc);
        }
    } else if ([ask containsIndex:(NSUInteger)path.item]) {
        [ask removeIndex:(NSUInteger)path.item];
    }
    // The composer shows the same header cell for your own name (the post you're writing), without
    // author info: no extra line there. Other people's posts in it (the one you reply to or quote)
    // keep the line, like in the feed.
    if (isHeader) {
        BOOL addLine = YES;
        if (TPCollectionViewIsComposer(cv)) {
            NSMutableArray<UIView *> *hdrs = [NSMutableArray array];
            TPCollectHeaders(cell, hdrs, 0);
            NSString *pk = hdrs.count ? [TPAuthorInfo pkForHeader:hdrs.firstObject] : nil;
            addLine = pk.length && ![TPAuthorInfo isOwnPk:pk];
            for (UIView *h in hdrs) [TPAuthorInfo setHeader:h hasExtraLine:addLine];
        }
        NSMutableIndexSet *rows = objc_getAssociatedObject(sc, kTPHeaderRowsKey);
        NSMutableIndexSet *noLine = objc_getAssociatedObject(sc, kTPNoLineRowsKey);
        CGFloat extra = [TPAuthorInfo extraHeaderHeight];
        if (addLine) {
            [noLine removeIndex:(NSUInteger)path.item];
            if (!rows) { rows = [NSMutableIndexSet indexSet]; objc_setAssociatedObject(sc, kTPHeaderRowsKey, rows, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
            if (![rows containsIndex:(NSUInteger)path.item]) {
                [rows addIndex:(NSUInteger)path.item];
                if (extra > 0) { gTPHeadersLate++; TPInvalidateSectionKeepingOffset(sc, cv, path, extra); }
            } else if (extra > 0) gTPHeadersPredicted++;
        } else {
            if (!noLine) { noLine = [NSMutableIndexSet indexSet]; objc_setAssociatedObject(sc, kTPNoLineRowsKey, noLine, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
            [noLine addIndex:(NSUInteger)path.item];
            if ([rows containsIndex:(NSUInteger)path.item]) {
                [rows removeIndex:(NSUInteger)path.item];
                if (extra > 0) TPInvalidateSectionKeepingOffset(sc, cv, path, -extra);
            }
        }
        objc_setAssociatedObject(cell, kTPCellExtendedKey, @([rows containsIndex:(NSUInteger)path.item]), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    // Feed and replies auto-filter. On a thread page only muted rules apply (not New Accounts),
    // and never to the post the page was opened for or anything above it.
    UIViewController *threadPage = TPThreadDetailPage(cv);
    BOOL inThread = threadPage != nil;
    BOOL protectedPost = NO;
    if (inThread) protectedPost = TPThreadRowIsProtected(self, cv, threadPage, cell, sc, path.section, isHeader);
    if (!protectedPost && (inThread || TPListIsFiltered(cv)) && TPSectionIsPost(sc, isHeader)) {
        BOOL revealed = [objc_getAssociatedObject(sc, kTPRevealedKey) boolValue];
        BOOL alreadyFiltered = [objc_getAssociatedObject(sc, kTPFilteredSectionKey) boolValue];
        BOOL shouldFilter = alreadyFiltered || revealed;
        NSString *reason = nil;
        if (!shouldFilter && isHeader && !inThread && [TPPrefs boolForKey:TPKeyHideNewAccounts]) {
            NSMutableArray<UIView *> *hdrs = [NSMutableArray array];
            TPCollectHeaders(cell, hdrs, 0);
            for (UIView *h in hdrs) {
                NSString *pk = [TPAuthorInfo pkForHeader:h];
                if (!pk.length) continue;
                if ([TPAuthorInfo infoForPk:pk]) {
                    if ([TPAuthorInfo isNewAccountForPk:pk]) {
                        shouldFilter = YES;
                        reason = TPL(@"New account");
                        break;
                    }
                } else {
                    TPTrackPendingNewAccountSection(pk, sc);
                    [TPAuthorInfo requestPk:pk];
                }
            }
        }
        NSString *matchedRule = nil;
        if (!shouldFilter && isHeader) {
            NSArray<NSString *> *kws = TPMutedKeywordsList();
            if (kws.count) {
                NSMutableArray<UIView *> *hdrs = [NSMutableArray array];
                TPCollectHeaders(cell, hdrs, 0);
                for (UIView *h in hdrs) {
                    NSString *author = [TPAuthorInfo postInfoInHeader:h][@"author"];
                    NSString *hit = TPAuthorMatchesMutedRules(author, kws);
                    if (hit) {
                        shouldFilter = YES;
                        matchedRule = hit;
                        reason = [NSString stringWithFormat:TPL(@"Muted %@"), hit];
                        break;
                    }
                }
            }
        }
        if (!shouldFilter) {
            NSArray<NSString *> *kws = TPMutedKeywordsList();
            NSString *kw = kws.count ? (TPCellModelContainsKeyword(cell, kws) ?: TPViewContainsKeyword(cell, kws, 0)) : nil;
            if (kw) {
                shouldFilter = YES;
                matchedRule = kw;
                reason = [NSString stringWithFormat:TPL(@"Keyword \"%@\""), kw];
            }
        }
        if (shouldFilter && !alreadyFiltered && !revealed) {
            if (matchedRule.length) TPRecordFilterHit(matchedRule);
            if (matchedRule.length) objc_setAssociatedObject(sc, kTPFilterRuleKey, matchedRule, OBJC_ASSOCIATION_COPY_NONATOMIC);
            TPMarkFiltered(sc, reason);
        }
        TPStyleFilteredCell(cell, path.item, sc);
    } else {
        TPStyleFilteredCell(cell, path.item, nil);
    }
    return cell;
}
%end

// The collection view re-applies a row's layout (position, size, hidden) without asking for the
// cell again, e.g. while a filtered post shrinks. Re-assert the filtered look each time, and drop
// it once the post has been shown again (Show).
%hook UICollectionViewCell
- (void)applyLayoutAttributes:(UICollectionViewLayoutAttributes *)attrs {
    %orig;
    UICollectionViewCell *cell = (UICollectionViewCell *)self;
    TPWeakBox *collapsed = objc_getAssociatedObject(cell, kTPCellCollapsedKey);
    TPHiddenLine *line = objc_getAssociatedObject(cell, kTPHiddenLineKey);
    if (!collapsed && !line) return;
    id sc = collapsed ? collapsed.object : line.section;
    if (!TPSectionFiltered(sc)) { TPRemoveHiddenLine(cell); return; }
    if (collapsed) { cell.clipsToBounds = YES; cell.hidden = YES; }
    else cell.clipsToBounds = YES;
}
%end

%hook IGUserSession
- (id)initWithUser:(id)user creationReason:(unsigned long long)reason deviceSession:(id)session {
    id r = %orig;
    [TPAuthorInfo noteUserSession:r];
    return r;
}
%end

%hook PNPandoGraphQLService
- (id)initWithService:(id)service {
    id r = %orig;
    [TPAuthorInfo noteService:r kind:@"pando"];
    return r;
}
%end

%hook PNPandoGraphQLConsistency
- (id)initWithUnderlyingConsistency:(id)c {
    id r = %orig;
    [TPAuthorInfo noteService:r kind:@"consistency"];
    return r;
}
// shared_ptr arguments are passed by reference on arm64, so a pointer stands in for them here.
- (id)initWithConsistency:(void *)c enableFlipperJsonEncoding:(BOOL)e enableLambdaSubscribeForNonQVSupportedModels:(BOOL)m {
    id r = %orig;
    [TPAuthorInfo noteService:r kind:@"consistency"];
    return r;
}
- (id)initWithConsistency:(void *)c enableFlipperJsonEncoding:(BOOL)e subscriptionBlocklist:(void *)b enableLambdaSubscribeForNonQVSupportedModels:(BOOL)m {
    id r = %orig;
    [TPAuthorInfo noteService:r kind:@"consistency"];
    return r;
}
%end

%hook IGApplicationAnalytics
- (void)handleApplicationDidBecomeActive {
    %orig;
    [TPAuthorInfo noteService:self kind:@"analytics"];
}
%end

%hook BKContext
- (id)initWithObjectSet:(id)set flags:(id)flags {
    id r = %orig;
    if (set) [TPAuthorInfo noteObjectSet:set source:@"BKContext"];
    return r;
}
%end

%hook BKSharedAsyncActionDataFetcher
+ (void)fetchWithObjectSet:(id)set appID:(id)appID params:(id)params timeoutOverride:(id)timeout successHandler:(id)ok errorHandler:(id)err callbackQueue:(id)queue {
    if (set) [TPAuthorInfo noteObjectSet:set source:@"AsyncFetcher"];
    %orig;
}
%end

%hook IGBloksAsyncActionHandler
- (id)initWithAppID:(id)appID params:(id)params context:(id)context successHandler:(id)ok errorHandler:(id)err {
    id r = %orig;
    @try {
        id os = [context respondsToSelector:@selector(objectSet)] ? [context performSelector:@selector(objectSet)] : nil;
        if (os) [TPAuthorInfo noteObjectSet:os source:@"AsyncActionHandler"];
    } @catch (__unused NSException *e) {}
    return r;
}
%end

%hook BKDataFetchGraphQL
+ (void)fetchRootAppWithObjectSet:(id)set appID:(id)appID params:(id)params purpose:(long long)purpose cacheTTL:(unsigned long long)ttl successHandler:(id)ok errorHandler:(id)err callbackQueue:(id)queue {
    if (set) [TPAuthorInfo noteObjectSet:set source:@"RootApp"];
    %orig;
}
+ (void)fetchRootActionWithObjectSet:(id)set appID:(id)appID params:(id)params purpose:(long long)purpose timeoutOverride:(id)timeout successHandler:(id)ok errorHandler:(id)err callbackQueue:(id)queue {
    if (set) [TPAuthorInfo noteObjectSet:set source:@"RootAction"];
    %orig;
}
+ (id)fetchComponentsWithObjectSet:(id)set appID:(id)appID params:(id)params purpose:(long long)purpose requestType:(long long)type successHandler:(id)ok errorHandler:(id)err callbackQueue:(id)queue {
    if (set) [TPAuthorInfo noteObjectSet:set source:@"Components"];
    return %orig;
}
%end

%end

// =============================================================================
// Whole-Thread One-Click Batch Download (Permalink / Thread Detail)
// =============================================================================
static const void *kTPThreadDLBtnKey = &kTPThreadDLBtnKey;
// When the button was last long-pressed: the finger lifting afterwards must not also count as a tap.
static CFTimeInterval gTPThreadLongPressAt;

static UICollectionView *TPFindPrimaryCollectionView(UIView *root, int depth) {
    if (!root || depth > 12) return nil;
    if ([root isKindOfClass:[UICollectionView class]]) {
        UICollectionView *cv = (UICollectionView *)root;
        if (cv.bounds.size.height > 200 && cv.visibleCells.count > 0) return cv;
    }
    for (UIView *s in root.subviews) {
        UICollectionView *found = TPFindPrimaryCollectionView(s, depth + 1);
        if (found) return found;
    }
    return nil;
}

// Adds the media on screen to `items`, each with the @"code" and @"author" of the post it's from ("" when
// the post isn't known). seen: file name -> place in items.
static void TPCollectThreadCells(UICollectionView *cv, NSMutableArray<NSDictionary *> *items,
                                 NSMutableDictionary<NSString *, NSNumber *> *seen) {
    NSArray<UICollectionViewCell *> *cells = [cv.visibleCells sortedArrayUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
        CGFloat ya = a.frame.origin.y, yb = b.frame.origin.y;
        return ya < yb ? NSOrderedAscending : (ya > yb ? NSOrderedDescending : NSOrderedSame);
    }];
    for (UICollectionViewCell *cell in cells) {
        if (cell.hidden) continue;   // a reply hidden by the muted rules
        NSDictionary *post = nil;
        for (NSDictionary *d in TPCollectPostMedia(cell)) {
            if ([d[@"failed"] boolValue]) continue;
            NSString *k = d[@"key"];
            if (!k.length) k = [[d[@"urls"] firstObject] absoluteString];
            NSNumber *at = k.length ? seen[k] : nil;
            NSDictionary *known = at ? items[at.unsignedIntegerValue] : nil;
            // Found on an earlier screen: only look again while its post isn't fully known.
            if ([known[@"code"] length] && [known[@"author"] length]) continue;
            if (!post) post = TPPostContextForCell(cell);
            NSString *code = post[@"code"] ?: @"", *author = post[@"author"] ?: @"";
            // The same photo in another post doesn't move it there.
            if ([known[@"code"] length] && ![known[@"code"] isEqualToString:code]) continue;
            NSMutableDictionary *m = [(known ?: d) mutableCopy];
            if (code.length || !known) m[@"code"] = code;
            if (author.length || !known) m[@"author"] = author;
            if (known) { items[at.unsignedIntegerValue] = m; continue; }
            if (k.length) seen[k] = @(items.count);
            [items addObject:m];
        }
    }
}

// Threads loads the next batch of replies when the user drags near the end, not when the offset
// is set from code: replay the delegate calls a finger drag and release would send.
static void TPNudgeLoadMore(UIScrollView *sv) {
    id<UIScrollViewDelegate> d = sv.delegate;
    if (!d) return;
    if ([d respondsToSelector:@selector(scrollViewWillBeginDragging:)]) [d scrollViewWillBeginDragging:sv];
    if ([d respondsToSelector:@selector(scrollViewDidScroll:)]) [d scrollViewDidScroll:sv];
    CGPoint target = sv.contentOffset;
    if ([d respondsToSelector:@selector(scrollViewWillEndDragging:withVelocity:targetContentOffset:)])
        [d scrollViewWillEndDragging:sv withVelocity:CGPointMake(0, 2.0) targetContentOffset:&target];
    if ([d respondsToSelector:@selector(scrollViewDidEndDragging:willDecelerate:)]) [d scrollViewDidEndDragging:sv willDecelerate:NO];
    if ([d respondsToSelector:@selector(scrollViewDidEndDecelerating:)]) [d scrollViewDidEndDecelerating:sv];
}

// Whole thread: Threads only builds cells for what's on screen, so scroll through the thread a
// screen at a time, collect each reply's media with the same code as the post download button,
// then scroll back to where the user was.
//
// Progress on the thread page: the top-right button always stays Threads' own plain image item
// (never swapped or redrawn, so it looks the same on iOS 16–27 and never triggers the iOS 26
// glass morph). Progress is a thin line just under the top bar plus a small status chip:
// "12 found" while collecting, "Getting original photos… 3/8" while reading those, "Downloading 40%"
// while downloading, then a short result.

typedef NS_ENUM(NSInteger, TPThreadBtnState) { TPThreadBtnIdle, TPThreadBtnCollecting, TPThreadBtnDownloading, TPThreadBtnDone };

static UIImage *TPThreadIdleImage(void) { return [UIImage systemImageNamed:@"square.and.arrow.down.on.square"]; }

@interface TPThreadStatusView : UIView
@property (nonatomic, readonly) TPThreadBtnState phase;
@property (nonatomic, copy) void (^onTap)(void);
// Off-screen pages keep their state but don't show the strip.
@property (nonatomic) BOOL suspended;
- (void)attachTo:(UIViewController *)vc;
- (void)showIdle;
- (void)showCollecting:(NSString *)text;
- (void)showProgress:(CGFloat)progress;
- (void)showDone:(BOOL)ok saved:(NSInteger)saved failed:(NSInteger)failed;
@end

@implementation TPThreadStatusView {
    UIView *_track, *_fill;
    UIVisualEffectView *_chip;
    UILabel *_label;
    CGFloat _progress;
    BOOL _indeterminate, _wantHidden;
    NSUInteger _doneToken;
}

static const CGFloat kTPLineH = 2.5, kTPChipH = 26, kTPChipGap = 6;

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.alpha = 0;
        self.hidden = YES;
        _track = [UIView new];
        _track.backgroundColor = [UIColor.labelColor colorWithAlphaComponent:0.1];
        _track.clipsToBounds = YES;
        [self addSubview:_track];
        _fill = [UIView new];
        _fill.backgroundColor = [TPUI accent];
        [_track addSubview:_fill];
        _chip = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThickMaterial]];
        _chip.layer.cornerRadius = kTPChipH / 2;
        _chip.clipsToBounds = YES;
        [self addSubview:_chip];
        _label = [UILabel new];
        _label.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold];
        _label.textColor = UIColor.labelColor;
        _label.textAlignment = NSTextAlignmentCenter;
        [_chip.contentView addSubview:_label];
        [_chip addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(chipTapped)]];
        _chip.isAccessibilityElement = YES;
        _chip.accessibilityTraits = UIAccessibilityTraitButton;
    }
    return self;
}

- (void)chipTapped { if (self.onTap) self.onTap(); }

// Only the chip takes touches; the rest of the strip lets the thread scroll underneath.
- (BOOL)pointInside:(CGPoint)p withEvent:(UIEvent *)e {
    return !self.hidden && !_suspended && self.alpha > 0.05 && CGRectContainsPoint(CGRectInset(_chip.frame, -6, -6), p);
}

// Pinned just under the top bar. If the page's own view scrolls, the strip goes on the
// navigation controller's view instead so it doesn't scroll away with the replies.
- (void)attachTo:(UIViewController *)vc {
    UIView *page = vc.view;
    UIView *host = [page isKindOfClass:[UIScrollView class]] && vc.navigationController ? vc.navigationController.view : page;
    if (!host || !page || self.superview == host) return;
    [self removeFromSuperview];
    self.translatesAutoresizingMaskIntoConstraints = NO;
    [host addSubview:self];
    [NSLayoutConstraint activateConstraints:@[
        [self.leadingAnchor constraintEqualToAnchor:host.leadingAnchor],
        [self.trailingAnchor constraintEqualToAnchor:host.trailingAnchor],
        [self.topAnchor constraintEqualToAnchor:page.safeAreaLayoutGuide.topAnchor],
        [self.heightAnchor constraintEqualToConstant:kTPLineH + kTPChipGap + kTPChipH],
    ]];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    _track.frame = CGRectMake(0, 0, w, kTPLineH);
    if (!_indeterminate) _fill.frame = CGRectMake(0, 0, w * _progress, kTPLineH);
    CGFloat lw = ceil([_label sizeThatFits:CGSizeMake(w - 40, kTPChipH)].width);
    CGFloat cw = MIN(w - 32, lw + 24);
    _chip.frame = CGRectMake(round((w - cw) / 2), kTPLineH + kTPChipGap, cw, kTPChipH);
    _label.frame = _chip.contentView.bounds;
}

- (void)setText:(NSString *)text color:(UIColor *)color {
    _label.text = text;
    _label.textColor = color ?: UIColor.labelColor;
    _chip.accessibilityLabel = text;
    [self setNeedsLayout];
}

- (void)setSuspended:(BOOL)suspended {
    _suspended = suspended;
    [super setHidden:suspended || _wantHidden];
}

- (void)setHidden:(BOOL)hidden {
    _wantHidden = hidden;
    [super setHidden:hidden || _suspended];
}

- (void)appear {
    _doneToken++;
    [self.superview bringSubviewToFront:self];
    if (!_wantHidden && self.alpha > 0.99) return;
    self.hidden = NO;
    [UIView animateWithDuration:0.2 animations:^{ self.alpha = 1; }];
}

- (void)disappear {
    [UIView animateWithDuration:0.25 animations:^{ self.alpha = 0; } completion:^(BOOL f) {
        if (self.alpha < 0.05) { self.hidden = YES; [self stopSweep]; }
    }];
}

- (void)stopSweep {
    _indeterminate = NO;
    [_fill.layer removeAnimationForKey:@"sweep"];
}

- (void)startSweep {
    if (_indeterminate) return;
    _indeterminate = YES;
    [self layoutIfNeeded];
    CGFloat w = MAX(1, self.bounds.size.width), seg = w * 0.3;
    _fill.frame = CGRectMake(0, 0, seg, kTPLineH);
    CABasicAnimation *a = [CABasicAnimation animationWithKeyPath:@"position.x"];
    a.fromValue = @(-seg / 2);
    a.toValue = @(w + seg / 2);
    a.duration = 1.1;
    a.repeatCount = HUGE_VALF;
    a.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [_fill.layer addAnimation:a forKey:@"sweep"];
}

- (void)showIdle {
    _phase = TPThreadBtnIdle;
    [self disappear];
}

- (void)showCollecting:(NSString *)text {
    _phase = TPThreadBtnCollecting;
    _fill.backgroundColor = [TPUI accent];
    [self startSweep];
    [self setText:text color:nil];
    [self appear];
}

- (void)showProgress:(CGFloat)progress {
    _phase = TPThreadBtnDownloading;
    _fill.backgroundColor = [TPUI accent];
    [self stopSweep];
    _progress = MAX(0.02, MIN(1, progress));
    [self setText:[NSString stringWithFormat:@"%@ %.0f%%", TPL(@"Downloading"), floor(MAX(0, MIN(1, progress)) * 100)] color:nil];
    [self appear];
    [UIView animateWithDuration:0.2 animations:^{ [self layoutIfNeeded]; }];
}

- (void)showDone:(BOOL)ok saved:(NSInteger)saved failed:(NSInteger)failed {
    _phase = TPThreadBtnDone;
    [self stopSweep];
    _progress = 1;
    _fill.backgroundColor = ok ? UIColor.systemGreenColor : UIColor.systemRedColor;
    NSString *text = !ok ? TPL(@"Download failed, please try again later")
                   : failed > 0 ? [NSString stringWithFormat:TPL(@"Saved %ld, failed %ld"), (long)saved, (long)failed]
                   : TPL(@"Done");
    [self setText:text color:ok && failed == 0 ? UIColor.systemGreenColor : (ok ? nil : UIColor.systemRedColor)];
    [self appear];
    NSUInteger token = _doneToken;
    __weak typeof(self) weak = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        typeof(self) s = weak;
        if (s && s->_doneToken == token && s.phase == TPThreadBtnDone) [s showIdle];
    });
}
@end

@interface TPThreadDLHandler : NSObject
@property (nonatomic, weak) UIViewController *vc;
@property (nonatomic, strong) TPThreadStatusView *button;
@property (nonatomic, weak) UIBarButtonItem *item;
@property (nonatomic, copy) NSString *tag;          // marks this page's downloads in the history
@property (nonatomic, copy) NSString *recordID;     // the download started from this page
@property (nonatomic) BOOL collecting, stopEarly, cancelled;
@property (nonatomic, strong) TPThreadOriginals *originals;   // the last part of collecting, if originals are wanted
@property (nonatomic) NSUInteger found;
@property (nonatomic) CGFloat lastProgress;
// The open menu (if any) and the stage it was opened in: its title follows the button, and it
// closes when the stage changes so its choices never go stale.
@property (nonatomic, weak) UIAlertController *sheet;
@property (nonatomic) TPThreadBtnState sheetPhase;
- (void)syncSheet;
@end

static void TPDownloadWholeThread(TPThreadDLHandler *h);

@implementation TPThreadDLHandler

- (instancetype)init {
    if ((self = [super init])) {
        _tag = [@"thread-" stringByAppendingString:NSUUID.UUID.UUIDString];
        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        [nc addObserver:self selector:@selector(progressed:) name:TPDownloadProgressNotification object:nil];
        [nc addObserver:self selector:@selector(storeChanged) name:TPDownloadStoreDidChangeNotification object:nil];
    }
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [TPCapsule setHostedTag:_tag hosted:NO];
    UIView *btn = _button;
    if (btn) {
        if (NSThread.isMainThread) [btn removeFromSuperview];
        else dispatch_async(dispatch_get_main_queue(), ^{ [btn removeFromSuperview]; });
    }
}

- (void)syncSheet {
    UIAlertController *a = self.sheet;
    if (!a) return;
    TPThreadBtnState now = self.button.phase;
    if (now != self.sheetPhase) {
        self.sheet = nil;
        [a dismissViewControllerAnimated:YES completion:nil];
        return;
    }
    if (now == TPThreadBtnCollecting)
        a.title = [NSString stringWithFormat:TPL(@"%lu found"), (unsigned long)self.found];
    else if (now == TPThreadBtnDownloading)
        a.title = [NSString stringWithFormat:@"%@ %.0f%%", TPL(@"Downloading"), floor(self.lastProgress * 100)];
}

- (void)progressed:(NSNotification *)n {
    NSString *rid = n.userInfo[@"record"];
    if (!rid) return;
    if (!self.recordID) {
        if (![[TPDownloadStore recordWithID:rid][@"tag"] isEqualToString:self.tag]) return;
        self.recordID = rid;
    }
    if (![rid isEqualToString:self.recordID]) return;
    self.lastProgress = [n.userInfo[@"progress"] doubleValue];
    [self.button showProgress:self.lastProgress];
    [self syncSheet];
}

- (void)storeChanged {
    if (self.collecting) return;
    if (!self.recordID) {
        for (NSDictionary *r in [TPDownloadStore records]) if ([r[@"tag"] isEqualToString:self.tag]) { self.recordID = r[@"id"]; break; }
        if (!self.recordID) return;
    }
    NSDictionary *r = [TPDownloadStore recordWithID:self.recordID];
    NSInteger st = r ? [r[@"status"] integerValue] : 4;
    if (st == 0 || st == 1) {
        if (self.button.phase != TPThreadBtnDownloading) [self.button showProgress:self.lastProgress];
        return;
    }
    if (self.button.phase != TPThreadBtnDownloading) return;
    NSInteger saved = 0, failed = 0;
    for (NSDictionary *it in r[@"items"]) {
        NSInteger s = [it[@"state"] integerValue];
        if (s == 2) saved++; else if (s == 3) failed++;
    }
    self.recordID = nil;
    self.lastProgress = 0;
    if (st == 4 || !r) [self.button showIdle];
    else [self.button showDone:saved > 0 saved:saved failed:failed];
    [self syncSheet];
}

- (BOOL)downloading {
    NSInteger st = self.recordID ? [[TPDownloadStore recordWithID:self.recordID][@"status"] integerValue] : -1;
    return self.recordID && (st == 0 || st == 1);
}

- (void)present:(UIAlertController *)a {
    UIViewController *vc = self.vc;
    if (!vc) return;
    self.sheet = a;
    self.sheetPhase = self.button.phase;
    a.popoverPresentationController.barButtonItem = self.item;
    [vc presentViewController:a animated:YES completion:nil];
}

- (void)tapped:(id)sender {
    if (sender && CACurrentMediaTime() - gTPThreadLongPressAt < 2.0) return;
    [TPUI hapticLight];
    if (self.collecting) {
        UIAlertController *a = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:TPL(@"%lu found"), (unsigned long)self.found]
                                                                   message:nil preferredStyle:UIAlertControllerStyleActionSheet];
        [a addAction:[UIAlertAction actionWithTitle:TPL(@"Stop and Download Found Items") style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *x) { self.stopEarly = YES; [self.originals stop]; }]];
        [a addAction:[UIAlertAction actionWithTitle:TPL(@"Cancel Download") style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *x) { self.cancelled = YES; [self.originals cancel]; }]];
        [a addAction:[UIAlertAction actionWithTitle:TPL(@"Close") style:UIAlertActionStyleCancel handler:nil]];
        [self present:a];
        return;
    }
    if ([self downloading]) {
        NSString *title = [NSString stringWithFormat:@"%@ %.0f%%", TPL(@"Downloading"), floor(self.lastProgress * 100)];
        UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:nil preferredStyle:UIAlertControllerStyleActionSheet];
        [a addAction:[UIAlertAction actionWithTitle:TPL(@"Download Manager") style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *x) { [TPDownloadManagerViewController present]; }]];
        NSString *rid = self.recordID;
        [a addAction:[UIAlertAction actionWithTitle:TPL(@"Cancel Download") style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) {
            if ([[TPDownloader activeRecordIDs] containsObject:rid]) [TPDownloader cancelRecord:rid];
            else [TPDownloader removeQueuedRecord:rid];
        }]];
        [a addAction:[UIAlertAction actionWithTitle:TPL(@"Close") style:UIAlertActionStyleCancel handler:nil]];
        [self present:a];
        return;
    }
    TPDownloadWholeThread(self);
}
@end

static void TPDownloadWholeThread(TPThreadDLHandler *h) {
    UIViewController *vc = h.vc;
    if (!vc || !vc.viewIfLoaded || h.collecting) return;
    UICollectionView *cv = TPFindPrimaryCollectionView(vc.view, 0);
    if (!cv) {
        [TPHUD toast:TPL(@"No media found")];
        return;
    }
    h.collecting = YES;
    h.stopEarly = h.cancelled = NO;
    h.found = 0;
    h.recordID = nil;
    h.lastProgress = 0;
    __weak TPThreadDLHandler *wh = h;
    void (^showFound)(NSUInteger) = ^(NSUInteger n) {
        [wh.button showCollecting:[NSString stringWithFormat:TPL(@"%lu found"), (unsigned long)n]];
    };
    showFound(0);

    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSNumber *> *seen = [NSMutableDictionary dictionary];
    CGPoint start = cv.contentOffset;
    CGFloat top = -cv.adjustedContentInset.top;
    __weak UICollectionView *wcv = cv;
    NSString *tag = h.tag;

    // nil or empty: cancelled, or nothing to download.
    void (^queue)(NSArray<NSDictionary *> *) = ^(NSArray<NSDictionary *> *list) {
        TPThreadDLHandler *hh = wh;
        hh.originals = nil;
        hh.collecting = NO;
        // Nothing shown until the download is really queued: Video Quality may be set to Ask, and Cancel
        // there ends it.
        BOOL sheetOpen = hh.sheet != nil;
        [hh.button showIdle];
        [hh syncSheet];
        if (!list.count) return;
        // The download as a whole goes by the first post with media; each file by its own.
        NSMutableDictionary *ctx = [NSMutableDictionary dictionaryWithObject:@"post" forKey:@"kind"];
        for (NSDictionary *d in list) {
            if (![d[@"code"] length] && ![d[@"author"] length]) continue;
            ctx[@"code"] = d[@"code"];
            ctx[@"author"] = d[@"author"];
            break;
        }
        ctx[@"tag"] = tag;
        ctx[@"quiet"] = @YES;
        NSUInteger count = list.count;
        ctx[@"onQueue"] = ^{
            wh.recordID = nil;   // an earlier download from this page may have been picked up meanwhile
            [wh.button showProgress:0];
            [TPHUD toast:[NSString stringWithFormat:TPL(@"Queued %lu media items from thread"), (unsigned long)count]];
        };
        // The button's own menu may just be closing: the quality menu can't open until it's gone.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((sheetOpen ? 0.6 : 0) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [TPDownloader downloadItems:list context:ctx];
        });
    };

    void (^finish)(void) = ^{
        TPThreadDLHandler *hh = wh;
        UICollectionView *c = wcv;
        if (c) [c setContentOffset:start animated:NO];
        if (!hh || hh.cancelled) { queue(nil); return; }
        if (!items.count) {
            queue(nil);
            [TPHUD toast:TPL(@"No media found")];
            return;
        }
        if (![TPPrefs boolForKey:TPKeyOriginalImage] || !TPItemsHaveImage(items)) { queue(items); return; }
        // Goes on if this page is left: the pill at the top, hidden while the page is open, takes over.
        __block TPCapsule *hud = nil;
        TPThreadOriginals *reader = [[TPThreadOriginals alloc] initWithItems:items progress:^(NSUInteger read, NSUInteger total) {
            NSString *text = [NSString stringWithFormat:@"%@ %lu/%lu", TPL(@"Getting original photos…"), (unsigned long)read, (unsigned long)total];
            [wh.button showCollecting:text];
            [hud setTitle:text];
        } done:^(NSArray<NSDictionary *> *list) {
            [hud dismiss];
            queue(list);
        }];
        __weak TPThreadOriginals *weakReader = reader;
        hud = [TPCapsule showWithTitle:TPL(@"Getting original photos…") cancel:^{ [weakReader cancel]; }];
        hud.tag = tag;
        [hud setProgress:-1 subtitle:@""];
        hh.originals = reader;
        [reader start];
    };

    __block NSInteger steps = 0, waits = 0;
    __block CGFloat waitHeight = 0;
    __block void (^step)(void) = nil;
    __block void (^stepRef)(void) = nil;
    step = ^{
        UICollectionView *c = wcv;
        TPThreadDLHandler *hh = wh;
        if (!hh || hh.cancelled || !c || !c.window) { stepRef = nil; finish(); return; }
        TPCollectThreadCells(c, items, seen);
        hh.found = items.count;
        showFound(items.count);
        [hh syncSheet];
        if (hh.stopEarly) { stepRef = nil; finish(); return; }
        CGFloat page = MAX(200, c.bounds.size.height * 0.8);
        // A thread shorter than the screen has its bottom at its top, not above it.
        CGFloat bottom = MAX(-c.adjustedContentInset.top, c.contentSize.height + c.adjustedContentInset.bottom - c.bounds.size.height);
        void (^next)(void) = stepRef;
        void (^again)(double) = ^(double delay) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ if (next) next(); });
        };
        // 150 screens is plenty; very long threads stop there rather than scrolling forever.
        if (++steps > 150) { stepRef = nil; finish(); return; }
        if (c.contentOffset.y >= bottom - 1) {
            // At the bottom of what's loaded: Threads loads replies in batches, so wait for the
            // next batch (up to ~4 s) before calling it the end.
            if (c.contentSize.height > waitHeight + 1 && waitHeight > 0) waits = 0;
            if (waits == 0) waitHeight = c.contentSize.height;
            if (++waits > 10) { stepRef = nil; finish(); return; }
            [c setContentOffset:CGPointMake(c.contentOffset.x, bottom) animated:NO];
            TPNudgeLoadMore(c);
            again(0.4);
            return;
        }
        waits = 0;
        waitHeight = 0;
        [c setContentOffset:CGPointMake(c.contentOffset.x, MIN(bottom, c.contentOffset.y + page)) animated:NO];
        [c layoutIfNeeded];
        TPNudgeLoadMore(c);
        // A short pause lets Threads fill in the new cells (and images) before reading them.
        again(0.25);
    };
    stepRef = step;
    [cv setContentOffset:CGPointMake(cv.contentOffset.x, top) animated:NO];
    [cv layoutIfNeeded];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), step);
}

// Long-press the thread download button: open the download manager directly. A plain image bar
// item has no long-press of its own on iOS 16–27, so one recognizer sits on the navigation bar
// and only starts when the press lands on this button (other buttons are left alone).
static UIView *TPFindViewWithLabel(UIView *v, NSString *label, int depth) {
    if (!v || v.hidden || depth > 14) return nil;
    if ([v.accessibilityLabel isEqualToString:label] && v.bounds.size.width >= 20) return v;
    for (UIView *s in v.subviews) { UIView *f = TPFindViewWithLabel(s, label, depth + 1); if (f) return f; }
    return nil;
}

static UIView *TPThreadItemView(UINavigationBar *bar, UIBarButtonItem *item) {
    if (!bar || !item) return nil;
    UIView *v = nil;
    @try { v = [item valueForKey:@"view"]; } @catch (__unused id e) {}
    if ([v isKindOfClass:[UIView class]] && v.window && v.window == bar.window && !v.hidden) return v;
    return TPFindViewWithLabel(bar, item.accessibilityLabel ?: TPL(@"Download Thread"), 0);
}

@interface TPThreadLongPress : NSObject <UIGestureRecognizerDelegate>
+ (void)installOn:(UINavigationController *)nav;
@end

@implementation TPThreadLongPress
static const void *kTPThreadLPKey = &kTPThreadLPKey;

+ (instancetype)shared { static TPThreadLongPress *s; static dispatch_once_t o; dispatch_once(&o, ^{ s = [self new]; }); return s; }

+ (void)installOn:(UINavigationController *)nav {
    UINavigationBar *bar = nav.navigationBar;
    if (!bar || objc_getAssociatedObject(bar, kTPThreadLPKey)) return;
    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:[self shared] action:@selector(pressed:)];
    lp.minimumPressDuration = 0.45;
    lp.delegate = [self shared];
    [bar addGestureRecognizer:lp];
    objc_setAssociatedObject(bar, kTPThreadLPKey, lp, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static TPThreadDLHandler *TPHandlerForBar(UINavigationBar *bar) {
    UIViewController *top = nil;
    for (UIResponder *r = bar.nextResponder; r; r = r.nextResponder)
        if ([r isKindOfClass:[UINavigationController class]]) { top = [(UINavigationController *)r topViewController]; break; }
    return top ? objc_getAssociatedObject(top, kTPThreadDLBtnKey) : nil;
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)g {
    UINavigationBar *bar = (UINavigationBar *)g.view;
    if (![bar isKindOfClass:[UINavigationBar class]]) return NO;
    TPThreadDLHandler *h = TPHandlerForBar(bar);
    UIView *v = TPThreadItemView(bar, h.item);
    if (!v) return NO;
    CGRect r = CGRectInset([v convertRect:v.bounds toView:bar], -4, -4);
    return CGRectContainsPoint(r, [g locationInView:bar]);
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)o { return YES; }

- (void)pressed:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    gTPThreadLongPressAt = CACurrentMediaTime();
    [TPUI hapticLight];
    [TPDownloadManagerViewController present];
}
@end

%group ThreadBatchDownload
%hook UIViewController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    if (!TPIsThreadDetailVCClass(self.class)) return;
    TPThreadDLHandler *h = objc_getAssociatedObject(self, kTPThreadDLBtnKey);
    if (h) { h.button.suspended = NO; [TPThreadLongPress installOn:self.navigationController]; [TPCapsule setHostedTag:h.tag hosted:YES]; return; }
    if (![TPPrefs boolForKey:TPKeyShowDownloadBtn] || ![TPPrefs boolForKey:TPKeyThreadDownloadBtn]) return;
    if (!self.navigationController || !self.navigationItem) return;

    h = [TPThreadDLHandler new];
    h.vc = self;
    h.button = [TPThreadStatusView new];
    __weak TPThreadDLHandler *wh = h;
    h.button.onTap = ^{ [wh tapped:nil]; };
    [h.button attachTo:self];
    objc_setAssociatedObject(self, kTPThreadDLBtnKey, h, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // A plain image item, like the bell and "⋯": the system sizes and spaces it.
    UIBarButtonItem *item = [[UIBarButtonItem alloc] initWithImage:TPThreadIdleImage() style:UIBarButtonItemStylePlain
                                                            target:h action:@selector(tapped:)];
    item.accessibilityLabel = TPL(@"Download Thread");
    h.item = item;
    NSMutableArray<UIBarButtonItem *> *right = [NSMutableArray arrayWithArray:self.navigationItem.rightBarButtonItems ?: @[]];
    [right addObject:item];
    self.navigationItem.rightBarButtonItems = right;
    [TPThreadLongPress installOn:self.navigationController];
    __weak UIViewController *wself = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIViewController *vc = wself;
        UIView *v = vc ? TPThreadItemView(vc.navigationController.navigationBar, item) : nil;
        if (v) TPShowTipOnce(@"thread_btn", v, TPL(@"Tap to download the whole thread. Long-press for the download manager"));
    });
    // While this page is open its button shows the progress, so the download pill stays hidden.
    [TPCapsule setHostedTag:h.tag hosted:YES];
}
- (void)viewWillDisappear:(BOOL)animated {
    %orig;
    TPThreadDLHandler *h = objc_getAssociatedObject(self, kTPThreadDLBtnKey);
    if (!h) return;
    h.button.suspended = YES;
    [TPCapsule setHostedTag:h.tag hosted:NO];
}
%end
%end

// =============================================================================
// Long-Press Post Text Menu: Selectable Text, Quick Translate, Copy, Quick Mute
// =============================================================================

@interface TPSelectableTextViewController : UIViewController
@property (nonatomic, copy) NSString *postText;
@end

@implementation TPSelectableTextViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = TPL(@"Select Text");
    self.view.backgroundColor = [TPUI pageColor];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemClose
                                                                                          target:self action:@selector(close)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:TPL(@"Copy All")
                                                                              style:UIBarButtonItemStyleDone
                                                                             target:self action:@selector(copyAll)];
    UITextView *tv = [UITextView new];
    tv.text = _postText ?: @"";
    tv.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    tv.textColor = UIColor.labelColor;
    tv.backgroundColor = UIColor.clearColor;
    tv.editable = NO;
    tv.selectable = YES;
    tv.textContainerInset = UIEdgeInsetsMake(16, 16, 24, 16);
    tv.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:tv];
    [NSLayoutConstraint activateConstraints:@[
        [tv.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [tv.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [tv.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [tv.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];
}
- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }
- (void)copyAll {
    if (_postText.length) TPCopyText(_postText);
    [self dismissViewControllerAnimated:YES completion:nil];
}
@end

// Adds the rules in a text, separated like in Settings (commas, but not those inside a /regex/).
// Shows a message with the first regex that can't be used, or `done` if everything was fine.
static void TPAddMutedRules(NSString *text, NSString *done) {
    NSArray<NSString *> *rules = [TPPrefs parseMutedRules:text];
    if (!rules.count) return;
    NSMutableArray<NSString *> *list = [[TPPrefs mutedRules] mutableCopy];
    NSUInteger before = list.count;
    NSString *bad = nil;
    for (NSString *t in rules) {
        if ([TPPrefs isInvalidRegexRule:t]) { bad = bad ?: t; continue; }
        if (![list containsObject:t]) [list insertObject:t atIndex:0];
        [TPPrefs setExpiry:nil forMutedRule:t];   // it may be a temporary mute, still running or run out
    }
    if (list.count > before) [TPPrefs setMutedRules:list];
    [TPUI hapticLight];
    [TPHUD toast:bad ? [NSString stringWithFormat:TPL(@"Invalid regex: %@"), bad] : done];
}

static NSString *TPExtractPostTextFromView(UIView *v, int depth) {
    if (!v || depth > 6 || v.hidden || TPIsNotepadDate(v)) return nil;
    if ([v respondsToSelector:@selector(styledString)]) {
        id styled = nil;
        @try { styled = [v valueForKey:@"styledString"]; } @catch (__unused id e) {}
        id as = [styled respondsToSelector:@selector(attributedString)] ? [styled valueForKey:@"attributedString"] : nil;
        if ([as isKindOfClass:[NSAttributedString class]]) {
            NSString *s = [[(NSAttributedString *)as string] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (s.length >= 2) return s;
        }
    }
    if ([v isKindOfClass:[UILabel class]]) {
        NSString *s = [[(UILabel *)v text] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (s.length >= 2) return s;
    } else if ([v isKindOfClass:[UITextView class]]) {
        NSString *s = [[(UITextView *)v text] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (s.length >= 2) return s;
    }
    NSString *best = nil;
    for (UIView *sub in v.subviews) {
        NSString *cand = TPExtractPostTextFromView(sub, depth + 1);
        if (cand.length > best.length) best = cand;
    }
    return best;
}

// The post's text, read from the text cells in the same post (section) as `cellRoot`, top to
// bottom. Media cells don't hold the caption; Threads draws it in its own BCNFeedTextCell.
static NSString *TPPostTextForCell(UIView *cellRoot) {
    Class textCls = objc_getClass("_TtC15BCNFeedTextCell15BCNFeedTextCell");
    if (!textCls) return nil;
    UICollectionViewCell *cur = nil;
    for (UIView *v = cellRoot; v; v = v.superview) {
        if ([v isKindOfClass:[UICollectionViewCell class]]) { cur = (UICollectionViewCell *)v; continue; }
        if (![v isKindOfClass:[UICollectionView class]] || !cur) continue;
        UICollectionView *cv = (UICollectionView *)v;
        NSIndexPath *ip = [cv indexPathForCell:cur];
        if (!ip) continue;
        NSMutableArray<UICollectionViewCell *> *texts = [NSMutableArray array];
        for (UICollectionViewCell *c in cv.visibleCells) {
            if (![c isKindOfClass:textCls]) continue;
            NSIndexPath *cip = [cv indexPathForCell:c];
            if (cip && cip.section == ip.section) [texts addObject:c];
        }
        if (!texts.count) continue;   // a carousel inside the post: try the feed around it
        [texts sortUsingComparator:^NSComparisonResult(UICollectionViewCell *x, UICollectionViewCell *y) {
            NSInteger a = [cv indexPathForCell:x].item, b = [cv indexPathForCell:y].item;
            return a < b ? NSOrderedAscending : (a > b ? NSOrderedDescending : NSOrderedSame);
        }];
        NSMutableArray<NSString *> *parts = [NSMutableArray array];
        for (UICollectionViewCell *c in texts) {
            NSString *t = TPExtractPostTextFromView(c, 0);
            if (t.length) [parts addObject:t];
        }
        return parts.count ? [parts componentsJoinedByString:@"\n"] : nil;
    }
    return nil;
}

// "Post Text" in the post download button's menu, or a long-press on Threads' own "⋯" in
// the post header (text-only posts have no download button): select, translate, copy, or mute.
// It lives in our own menu instead of a long-press on the text, which Threads already uses for
// its own text selection and highlights.
static void TPShowPostTextActions(UIView *cell, NSString *author, UIView *anchor) {
    // From a download button inside a quoted post: that quoted post's text and author.
    UIView *nested = anchor ? TPNestedPostAncestor(anchor) : nil;
    NSDictionary *quoted = TPNestedPostInfo(nested);
    NSString *text = nested ? (quoted[@"text"] ?: TPExtractPostTextFromView(nested, 0)) : TPPostTextForCell(cell);
    if (nested && [quoted[@"author"] length]) author = quoted[@"author"];
    if (!text.length) { [TPHUD toast:TPL(@"This post has no text")]; return; }
    UIViewController *top = TPTopViewController();
    if (!top) return;
    if (!author.length) author = TPPostContextForCell(cell)[@"author"];
    [TPUI hapticLight];
    NSString *preview = text.length > 60
        ? [[text substringToIndex:[text rangeOfComposedCharacterSequenceAtIndex:60].location] stringByAppendingString:@"…"] : text;   // not through an emoji
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:preview message:nil preferredStyle:UIAlertControllerStyleActionSheet];

    [sheet addAction:[UIAlertAction actionWithTitle:TPL(@"Select Text") style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        TPSelectableTextViewController *vc = [TPSelectableTextViewController new];
        vc.postText = text;
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
        [top presentViewController:nav animated:YES completion:nil];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:TPL(@"Quick Translate") style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        NSString *lang = NSLocale.preferredLanguages.firstObject ?: @"zh-TW";
        NSString *tl = [lang hasPrefix:@"zh-Hans"] ? @"zh-CN" : ([lang hasPrefix:@"zh"] ? @"zh-TW" : ([lang hasPrefix:@"ja"] ? @"ja" : ([lang hasPrefix:@"ko"] ? @"ko" : ([lang hasPrefix:@"vi"] ? @"vi" : ([lang hasPrefix:@"ru"] ? @"ru" : ([lang hasPrefix:@"ar"] ? @"ar" : @"en"))))));
        NSURLComponents *comps = [NSURLComponents componentsWithString:@"https://translate.google.com/"];
        comps.queryItems = @[
            [NSURLQueryItem queryItemWithName:@"sl" value:@"auto"],
            [NSURLQueryItem queryItemWithName:@"tl" value:tl],
            [NSURLQueryItem queryItemWithName:@"text" value:text],
            [NSURLQueryItem queryItemWithName:@"op" value:@"translate"],
        ];
        // A bare + in a query means a space to Google.
        comps.percentEncodedQuery = [comps.percentEncodedQuery stringByReplacingOccurrencesOfString:@"+" withString:@"%2B"];
        if (comps.URL) {
            SFSafariViewController *sf = [[SFSafariViewController alloc] initWithURL:comps.URL];
            [top presentViewController:sf animated:YES completion:nil];
        }
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:TPL(@"Copy Text") style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) { TPCopyText(text); }]];

    if (author.length) {
        NSString *atAuthor = [@"@" stringByAppendingString:author];
        [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:TPL(@"Mute %@"), atAuthor]
                                                  style:UIAlertActionStyleDestructive
                                                handler:^(__unused UIAlertAction *a) {
            TPAddMutedRules(atAuthor, [NSString stringWithFormat:TPL(@"Muted %@"), atAuthor]);
        }]];
    }

    [sheet addAction:[UIAlertAction actionWithTitle:TPL(@"Mute Keyword…") style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *a) {
        UIAlertController *al = [UIAlertController alertControllerWithTitle:TPL(@"Add Muted Rule")
                                                                    message:TPL(@"Enter a keyword from this post to mute:")
                                                             preferredStyle:UIAlertControllerStyleAlert];
        [al addTextFieldWithConfigurationHandler:^(UITextField *tf) {
            tf.placeholder = TPL(@"Keyword or /regex/");
            tf.clearButtonMode = UITextFieldViewModeWhileEditing;
        }];
        [al addAction:[UIAlertAction actionWithTitle:TPL(@"Cancel") style:UIAlertActionStyleCancel handler:nil]];
        __weak UIAlertController *weakAl = al;
        [al addAction:[UIAlertAction actionWithTitle:TPL(@"Add") style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *act) {
            TPAddMutedRules(weakAl.textFields.firstObject.text, TPL(@"Muted keywords saved"));
        }]];
        [top presentViewController:al animated:YES completion:nil];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:TPL(@"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    // Anchor the menu on the small control it came from (the download button or "⋯"). Anchored
    // on a whole tall media row, iOS squeezes it into the little space left above or below.
    UIView *src = anchor.window ? anchor : cell;
    sheet.popoverPresentationController.sourceView = src;
    sheet.popoverPresentationController.sourceRect = src.bounds;
    [top presentViewController:sheet animated:YES completion:nil];
}

// Long-press the "⋯" at the right of a post header: the post text actions. A tap still opens
// Threads' own menu. The button is found on screen (the rightmost small tap button in the
// header), not through Swift storage, so it works across Threads versions.
static const void *kTPMoreLPKey = &kTPMoreLPKey;

@interface TPMoreButtonPress : NSObject
+ (instancetype)shared;
@end

@implementation TPMoreButtonPress
+ (instancetype)shared { static TPMoreButtonPress *s; static dispatch_once_t o; dispatch_once(&o, ^{ s = [self new]; }); return s; }
- (void)pressed:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    UIView *header = g.view;
    while (header && ![header isKindOfClass:TPFeedHeaderClass()]) header = header.superview;
    if (!header) return;
    TPShowPostTextActions(header, [TPAuthorInfo postInfoInHeader:header][@"author"], g.view);
}
@end

static UIView *TPHeaderMoreButton(UIView *header) {
    Class tapCls = objc_getClass("IGTapButton");
    if (!tapCls) return nil;
    NSMutableArray<UIView *> *found = [NSMutableArray array];
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:header];
    while (stack.count) {
        UIView *v = stack.lastObject; [stack removeLastObject];
        for (UIView *sv in v.subviews) {
            if (sv.hidden || sv.alpha < 0.05) continue;
            if ([sv isKindOfClass:tapCls]) { [found addObject:sv]; continue; }
            [stack addObject:sv];
        }
    }
    BOOL rtl = header.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    UIView *best = nil;
    CGFloat bestX = rtl ? CGFLOAT_MAX : -CGFLOAT_MAX;
    for (UIView *b in found) {
        CGRect f = [b convertRect:b.bounds toView:header];
        if (f.size.width < 10 || f.size.width > 60 || f.size.height > 60) continue;
        // Only the trailing edge of the header: the "⋯" sits there, the name and badges don't.
        if (rtl) {
            if (CGRectGetMinX(f) > header.bounds.size.width * 0.25) continue;
            if (CGRectGetMinX(f) < bestX) { bestX = CGRectGetMinX(f); best = b; }
        } else {
            if (CGRectGetMaxX(f) < header.bounds.size.width * 0.75) continue;
            if (CGRectGetMaxX(f) > bestX) { bestX = CGRectGetMaxX(f); best = b; }
        }
    }
    return best;
}

%group PostMoreLongPress
%hook _TtC21BCNFeedItemHeaderCell32BCNFeedItemHeaderCellContentView
- (void)layoutSubviews {
    %orig;
    UIView *header = (UIView *)self;
    // Headers lay out often while scrolling: once this header's "⋯" has the gesture, skip the search.
    UIView *known = ((TPWeakBox *)objc_getAssociatedObject(header, kTPMoreLPKey)).object;
    if (known && [known isDescendantOfView:header] && objc_getAssociatedObject(known, kTPMoreLPKey)) return;
    UIView *more = TPHeaderMoreButton(header);
    if (!more) return;
    TPWeakBox *box = [TPWeakBox new];
    box.object = more;
    objc_setAssociatedObject(header, kTPMoreLPKey, box, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    TPOfferTip(@"more_btn", more, @"Long-press “⋯” to select, translate, copy or mute the post text", 1.5);
    if (objc_getAssociatedObject(more, kTPMoreLPKey)) return;
    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:[TPMoreButtonPress shared] action:@selector(pressed:)];
    lp.minimumPressDuration = 0.45;
    [more addGestureRecognizer:lp];
    objc_setAssociatedObject(more, kTPMoreLPKey, lp, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
%end
%end

// Custom Font: system fonts Threads asks UIFont for become the chosen family (same size, closest
// weight). Installed only when a font is set; TPFontReplace leaves named fonts alone and caches.
%group CustomFont
%hook UIFont
+ (UIFont *)systemFontOfSize:(CGFloat)size { return TPFontReplace(%orig); }
+ (UIFont *)systemFontOfSize:(CGFloat)size weight:(UIFontWeight)weight { return TPFontReplace(%orig); }
+ (UIFont *)boldSystemFontOfSize:(CGFloat)size { return TPFontReplace(%orig); }
+ (UIFont *)italicSystemFontOfSize:(CGFloat)size { return TPFontReplace(%orig); }
+ (UIFont *)preferredFontForTextStyle:(UIFontTextStyle)style { return TPFontReplace(%orig); }
+ (UIFont *)preferredFontForTextStyle:(UIFontTextStyle)style compatibleWithTraitCollection:(UITraitCollection *)tc { return TPFontReplace(%orig); }
+ (UIFont *)fontWithDescriptor:(UIFontDescriptor *)descriptor size:(CGFloat)size { return TPFontReplace(%orig); }
+ (UIFont *)fontWithName:(NSString *)name size:(CGFloat)size { return TPFontReplace(%orig); }
- (UIFont *)fontWithSize:(CGFloat)size { return TPFontReplace(%orig); }
%end
%hook UIFontDescriptor
// A family without a bold (or italic) face answers nil, which some callers don't expect.
- (UIFontDescriptor *)fontDescriptorWithSymbolicTraits:(UIFontDescriptorSymbolicTraits)traits {
    UIFontDescriptor *r = %orig;
    return r ?: TPFontDescriptorFallback(self);
}
%end
%end

%ctor {
    @autoreleasepool {
        // First, so a crash during the rest of startup is recorded too.
        TPLogInstallCrashHandler();
        // Before Threads opens any cached files.
        [TPSettingsViewController runPendingCacheClear];
        TPSideloadFixInstall();
        TPLogMarkLaunch();
        TPPerfStart();
        [TPAuthorInfo prewarmBadge];
        if (TPFontInstall()) %init(CustomFont);
        for (NSString *old in @[@"tp_last_logout", @"tp_logout_history", @"tp_logout_keychain", @"tp_swipe_lock_speed", @"tp_video_gestures", @"tp_parallel_download", @"tp_hide_reposts", @"tp_name_country", @"tp_new_settings_ui", @"tp_new_badges_1_32", @"tp_new_seen_1_32", @"tp_new_badges_1_33", @"tp_new_seen_1_33", @"tp_new_badges_1_34", @"tp_new_seen_1_34", @"tp_new_badges_1_35", @"tp_new_seen_1_35", @"tp_disable_hdr"])
            [[TPPrefs defaults] removeObjectForKey:old];
        // Post Time Format used to be 4 fixed options; it is now made of parts.
        [TPPrefs migrateExactTime];
        %init(Ads);
        %init(Tracking);
        TPWatchPasteboard();
        %init(Download);
        %init(Images);
        %init(VideoSettings);
        %init(Time);
        %init(Interactions);
        gTPProfileHeaderClass = objc_getClass("_TtC10BCNProfile20BCNProfileHeaderView");
        %init(Avatar);
        %init(AccountSwitch);
        %init(ClipboardReady);
        %init(KeepFeed);
        gTPMainFeedClass = objc_getClass("_TtC11BCNMainFeed25BCNMainFeedViewController");
        %init(HomeFeedControls);
        gTPUserRecsClass = objc_getClass("_TtC22BCNUserRecommendations36BCNUserRecommendationsViewController");
        gTPRecAccountsClass = objc_getClass("_TtC22BCNRecommendedAccounts36BCNRecommendedAccountsViewController");
        gTPPrefollowClass = objc_getClass("_TtC15BCNPrefollowing29BCNPrefollowingViewController");
        gTPPrefollowListClass = objc_getClass("_TtC15BCNPrefollowing33BCNPrefollowingListViewController");
        gTPFollowListPrefollowClass = objc_getClass("_TtC13BCNFollowList36BCNFollowListPrefollowViewController");
        %init(HideFollowSuggest);
        %init(PinTabBar);
        %init(HideFeedSuggestions);
        %init(BlockScreenshotDetection);
        %init(BlockAnalytics);
        TPInstallAnalyticsUploadBlock();
        %init(ExternalBrowser);
        %init(HideIGButton);
        %init(HomeLongPress);
        TPInstallMuteRefreshSound();
        %init(NoSeen);
        %init(KeepUnsent);
        %init(NoTyping);
        %init(Menu);
        %init(AuthorInfo);
        %init(ThreadBatchDownload);
        %init(PostMoreLongPress);
        TPAuthorOpenProfile = ^(NSString *username) {
            NSURL *u = [NSURL URLWithString:[@"https://www.threads.com/@" stringByAppendingString:username]];
            if (u) TPOpenInThreads(u);
        };
        // Threads only routes post links shaped like /@author/post/CODE; a bogus placeholder handle
        // like "@threads" is ignored. When author is missing, resolve it first, then open; if
        // code is missing but author is known, open the author's profile.
        TPDownloadOpenPost = ^(NSString *code, NSString *author) {
            if (code.length && author.length) {
                NSString *path = [NSString stringWithFormat:@"@%@/post/%@", author, code];
                NSURL *u = [NSURL URLWithString:[@"https://www.threads.com/" stringByAppendingString:path]];
                if (u) TPOpenInThreads(u);
                return;
            }
            if (code.length) {
                NSURL *fallback = [NSURL URLWithString:[@"https://www.threads.com/t/" stringByAppendingString:code]];
                if (fallback) TPOpenInThreads(fallback);
                return;
            }
            if (author.length) {
                NSURL *u = [NSURL URLWithString:[@"https://www.threads.com/@" stringByAppendingString:author]];
                if (u) TPOpenInThreads(u);
            }
        };

        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidEnterBackgroundNotification
                                                          object:nil queue:NSOperationQueue.mainQueue
                                                      usingBlock:^(NSNotification *n) {
            gTPBackgroundedAt = CFAbsoluteTimeGetCurrent();
            gTPKeepFeedDecidedAt = 0;
            gTPWentBackground = YES;
            [[TPPrefs defaults] setObject:TPSideloadFixStats() forKey:@"tp_sf_last_stats"];
            [[TPPrefs defaults] setInteger:gTPAnalyticsDropped forKey:@"tp_analytics_last_dropped"];
        }];

        [[NSNotificationCenter defaultCenter] addObserverForName:UIKeyboardWillShowNotification
                                                          object:nil queue:NSOperationQueue.mainQueue
                                                      usingBlock:^(NSNotification *n) {
            gTPKeyboardVisible = YES;
            UIViewController *root = UIApplication.sharedApplication.keyWindow.rootViewController;
            if (root.presentedViewController) gTPSheetKeyboardAt = CFAbsoluteTimeGetCurrent();
        }];
        [[NSNotificationCenter defaultCenter] addObserverForName:UIKeyboardWillHideNotification
                                                          object:nil queue:NSOperationQueue.mainQueue
                                                      usingBlock:^(NSNotification *n) { gTPKeyboardVisible = NO; }];
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                          object:nil queue:NSOperationQueue.mainQueue
                                                      usingBlock:^(NSNotification *n) {
            // Coming back from another app the UI is already there, so check almost at once
            // (shorter still for Auto-open). On a cold launch, wait for Threads to build its UI first.
            static BOOL launched;
            BOOL cold = !launched;
            launched = YES;
            if (cold) { TPCheckClipboardWhenHomeReady(NO, NO, 3.0); return; }
            // Face ID (e.g. for password AutoFill on the login screen), Control Center and
            // system alerts also make the app inactive and active again without leaving it. Only
            // coming back from another app counts.
            if (!gTPWentBackground) return;
            gTPWentBackground = NO;
            BOOL autoOpen = [TPPrefs integerForKey:TPKeyClipboardMode] == 1;
            double delay = autoOpen ? 0.15 : 0.35;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                TPCheckClipboard();
            });
        }];

        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidFinishLaunchingNotification
                                                          object:nil queue:NSOperationQueue.mainQueue
                                                      usingBlock:^(NSNotification *n) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                NSString *last = [[TPPrefs defaults] stringForKey:@"tp_sf_last_stats"];
                NSString *msg = [NSString stringWithFormat:@"%@: %@", TPL(@"Sideload Compatibility Fix"), TPSideloadFixStatus()];
                if (last.length) msg = [msg stringByAppendingFormat:@"\n%@: %@", TPL(@"Last session"), last];
                if ([TPPrefs boolForKey:TPKeyBlockAnalytics])
                    msg = [msg stringByAppendingFormat:@"\n%@: %ld", TPL(@"Analytics blocked last session"),
                           (long)[[TPPrefs defaults] integerForKey:@"tp_analytics_last_dropped"]];
                if ([TPPrefs boolForKey:TPKeyDebugToast]) {
                    TPLogWrite(@"launch", msg);
                    [TPHUD toast:[@"[TP] " stringByAppendingString:msg]];
                }
            });
        }];

        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                          object:nil queue:NSOperationQueue.mainQueue
                                                      usingBlock:^(NSNotification *n) {
            [TPWelcomeViewController presentIfNeeded];
            // After the welcome / What's New screen has had its turn.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [TPUpdateChecker checkAutomatically];
            });
        }];
    }
}
