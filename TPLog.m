#import "TPLog.h"
#import "TPPrefs.h"
#import "TPVersion.h"
#import "TPAuthorInfo.h"
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#include <mach/mach_time.h>
#include <objc/runtime.h>
#include <stdatomic.h>
#include <sys/resource.h>
#include <sys/time.h>
#include <time.h>

// Past this size the oldest part is dropped, keeping about half. ~1 MB holds several thousand
// lines, enough for a session of reproducing a problem.
static const unsigned long long kTPLogMaxSize = 1024 * 1024;
static const unsigned long long kTPLogKeepSize = 512 * 1024;

static const void *kTPOnLogQueue = &kTPOnLogQueue;

static dispatch_queue_t TPLogQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("ThreadsPulse.log", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_set_specific(q, kTPOnLogQueue, (void *)kTPOnLogQueue, NULL);
    });
    return q;
}

// Application Support, not Caches: Clear Cache must not take the log with it.
static NSString *TPLogPath(void) {
    static NSString *path;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *dir = [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject
                         stringByAppendingPathComponent:@"ThreadsPulse"];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        path = [dir stringByAppendingPathComponent:@"debug.log"];
    });
    return path;
}

static NSFileHandle *gTPLogHandle;
static unsigned long long gTPLogSize;
static NSInteger gTPLogLines = -1;   // counted lazily from the file

// Runs on the log queue.
static NSFileHandle *TPLogHandle(void) {
    if (gTPLogHandle) return gTPLogHandle;
    NSString *path = TPLogPath();
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:path]) [fm createFileAtPath:path contents:nil attributes:nil];
    gTPLogHandle = [NSFileHandle fileHandleForWritingAtPath:path];
    gTPLogSize = [gTPLogHandle seekToEndOfFile];
    return gTPLogHandle;
}

static NSInteger TPCountLines(NSData *d) {
    NSInteger n = 0;
    const char *b = d.bytes;
    for (NSUInteger i = 0; i < d.length; i++) if (b[i] == '\n') n++;
    return n;
}

static unsigned long long gTPLogTrimAt = kTPLogMaxSize;

// Keeps the newest kTPLogKeepSize bytes, starting at a line boundary. Runs on the log queue.
static void TPLogTrim(void) {
    [gTPLogHandle closeFile];
    gTPLogHandle = nil;
    NSString *path = TPLogPath();
    NSData *all = [NSData dataWithContentsOfFile:path];
    BOOL trimmed = NO;
    if (all.length > kTPLogKeepSize) {
        NSUInteger start = all.length - (NSUInteger)kTPLogKeepSize;
        const char *b = all.bytes;
        while (start < all.length && b[start - 1] != '\n') start++;
        NSData *tail = [all subdataWithRange:NSMakeRange(start, all.length - start)];
        if ([tail writeToFile:path atomically:YES]) {
            gTPLogLines = TPCountLines(tail);
            trimmed = YES;
        }
    } else {
        trimmed = YES;
    }
    TPLogHandle();
    gTPLogTrimAt = trimmed ? kTPLogMaxSize : (gTPLogSize + kTPLogKeepSize);
}

static void TPLogAppend(NSString *line) {
    NSData *d = [line dataUsingEncoding:NSUTF8StringEncoding];
    if (!d.length) return;
    NSFileHandle *h = TPLogHandle();
    if (!h) return;
    @try { [h writeData:d]; } @catch (NSException *e) { return; }
    gTPLogSize += d.length;
    if (gTPLogLines >= 0) gTPLogLines += TPCountLines(d);
    if (gTPLogSize > gTPLogTrimAt) TPLogTrim();
}

// localtime_r + snprintf: this is called from scrolling and download paths, where an
// NSDateFormatter's locale work would cost more than the line itself.
static NSString *TPLogStamp(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    struct tm t;
    localtime_r(&tv.tv_sec, &t);
    char buf[32];
    snprintf(buf, sizeof(buf), "%02d-%02d %02d:%02d:%02d.%03d", t.tm_mon + 1, t.tm_mday, t.tm_hour, t.tm_min, t.tm_sec,
             (int)(tv.tv_usec / 1000));
    return [NSString stringWithUTF8String:buf];
}

void TPLogWrite(NSString *tag, NSString *message) {
    if (!message.length || ![TPPrefs boolForKey:TPKeyDebugToast]) return;
    NSString *stamp = TPLogStamp();
    // Multi-line reports are indented so each entry still starts with a timestamp.
    NSString *body = [message stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    body = [body stringByReplacingOccurrencesOfString:@"\n" withString:@"\n    "];
    NSString *line = [NSString stringWithFormat:@"%@ [%@] %@\n", stamp, tag.length ? tag : @"-", body];
    dispatch_async(TPLogQueue(), ^{ TPLogAppend(line); });
}

void TPLogMarkLaunch(void) {
    if (![TPPrefs boolForKey:TPKeyDebugToast]) return;
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    NSString *threads = [NSString stringWithFormat:@"%@ (%@)", info[@"CFBundleShortVersionString"] ?: @"?", info[@"CFBundleVersion"] ?: @"?"];
    NSString *line = [NSString stringWithFormat:@"\n%@ ===== launch · ThreadsPulse %@ · Threads %@ · iOS %@ =====\n",
                      TPLogStamp(), TP_VERSION, threads, NSProcessInfo.processInfo.operatingSystemVersionString];
    dispatch_async(TPLogQueue(), ^{ TPLogAppend(line); });
}

NSUInteger TPLogLineCount(void) {
    __block NSInteger n = 0;
    dispatch_sync(TPLogQueue(), ^{
        if (gTPLogLines < 0) gTPLogLines = TPCountLines([NSData dataWithContentsOfFile:TPLogPath()] ?: [NSData data]);
        n = gTPLogLines;
    });
    return (NSUInteger)n;
}

unsigned long long TPLogSize(void) {
    __block unsigned long long s = 0;
    dispatch_sync(TPLogQueue(), ^{
        s = [[[NSFileManager defaultManager] attributesOfItemAtPath:TPLogPath() error:nil] fileSize];
    });
    return s;
}

void TPLogClear(void) {
    dispatch_sync(TPLogQueue(), ^{
        [gTPLogHandle closeFile];
        gTPLogHandle = nil;
        [[NSFileManager defaultManager] removeItemAtPath:TPLogPath() error:nil];
        gTPLogSize = 0;
        gTPLogLines = 0;
    });
}

NSString *TPLogContents(void) {
    __block NSString *s;
    dispatch_sync(TPLogQueue(), ^{
        [gTPLogHandle synchronizeFile];
        NSData *d = [NSData dataWithContentsOfFile:TPLogPath()];
        s = d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : nil;
        // A trim can't split a character, but a crash mid-write could leave a partial one.
        if (!s && d) s = [[NSString alloc] initWithData:d encoding:NSISOLatin1StringEncoding];
    });
    return s ?: @"";
}

// Crash reasons are kept even with Debug Hints off: the crash may be what a tester reports next.
// Written synchronously, since the process ends right after.
static NSUncaughtExceptionHandler *sTPPreviousHandler;

static void TPLogException(NSException *e) {
    NSMutableString *line = [NSMutableString stringWithFormat:@"%@ [crash] %@: %@\n", TPLogStamp(), e.name, e.reason ?: @""];
    NSArray *stack = e.callStackSymbols;
    for (NSUInteger i = 0; i < MIN(stack.count, (NSUInteger)40); i++) [line appendFormat:@"    %@\n", stack[i]];
    void (^write)(void) = ^{ TPLogAppend(line); [gTPLogHandle synchronizeFile]; };
    if (dispatch_get_specific(kTPOnLogQueue)) write();
    else dispatch_sync(TPLogQueue(), write);
    if (sTPPreviousHandler) sTPPreviousHandler(e);
}

void TPLogInstallCrashHandler(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sTPPreviousHandler = NSGetUncaughtExceptionHandler();
        NSSetUncaughtExceptionHandler(&TPLogException);
    });
}

#pragma mark - Scrolling performance

BOOL gTPPerfOn;
typedef struct { uint64_t calls, ticks, maxTicks; } TPPerfSlot;
static TPPerfSlot gTPPerf[TPPerfKindCount];

uint64_t TPPerfStartTime(void) { return gTPPerfOn ? mach_absolute_time() : 0; }

void TPPerfAdd(TPPerfKind kind, uint64_t start) {
    if (!gTPPerfOn || !start || kind >= TPPerfKindCount) return;
    uint64_t d = mach_absolute_time() - start;
    TPPerfSlot *s = &gTPPerf[kind];
    s->calls++; s->ticks += d;
    if (d > s->maxTicks) s->maxTicks = d;
}

void TPPerfCount(TPPerfKind kind) {
    if (gTPPerfOn && kind < TPPerfKindCount) gTPPerf[kind].calls++;
}

static double TPPerfMs(uint64_t ticks) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return (double)ticks * tb.numer / tb.denom / 1e6;
}

// Video decoding, counted from Threads' own decoder classes (FNF): frames put out by its software
// AV1 decoder (dav1d) and decoder sessions started, software AV1 and hardware (VideoToolbox). These
// run on the decoder's queues, so the counts are atomic. Only methods whose argument types are
// plain (none, or one pointer) are counted, checked against the method's type encoding first; a
// method that doesn't match is left alone and noted once in the log.
static _Atomic uint64_t gTPAV1Frames, gTPAV1Sessions, gTPVTSessions;

static BOOL TPPerfPlainType(const char *t) {
    while (t && (*t == 'r' || *t == 'n' || *t == 'N' || *t == 'o' || *t == 'O' || *t == 'R' || *t == 'V')) t++;
    return t && *t && strchr("vBcCsSiIlLqQ@#:^*", *t) != NULL;
}

typedef uintptr_t (*TPPerfIMP0)(id, SEL);
typedef uintptr_t (*TPPerfIMP1)(id, SEL, void *);

// Swaps in a counting implementation for a method taking no argument or one pointer. Returns a
// line for the log saying what was done.
static NSString *TPPerfCountMethod(const char *clsName, const char *selName, _Atomic uint64_t *counter) {
    Class cls = objc_getClass(clsName);
    SEL sel = sel_registerName(selName);
    Method m = cls ? class_getInstanceMethod(cls, sel) : NULL;
    if (!m) return [NSString stringWithFormat:@"%s %s: not found", clsName, selName];
    unsigned n = method_getNumberOfArguments(m);
    char ret[64] = {0}, arg[64] = {0};
    method_getReturnType(m, ret, sizeof(ret));
    if (n == 3) method_getArgumentType(m, 2, arg, sizeof(arg));
    const char *enc = method_getTypeEncoding(m);
    if (!TPPerfPlainType(ret) || n > 3 || (n == 3 && !(arg[0] == '^' || arg[0] == '@' || arg[0] == '*' || (arg[0] == 'r' && arg[1] == '^'))))
        return [NSString stringWithFormat:@"%s %s: not counted (types %s)", clsName, selName, enc ?: "?"];
    IMP resolved = method_getImplementation(m);
    if (!resolved) return [NSString stringWithFormat:@"%s %s: no original", clsName, selName];
    _Atomic(IMP) *origPtr = calloc(1, sizeof(_Atomic(IMP)));
    if (!origPtr) return [NSString stringWithFormat:@"%s %s: oom", clsName, selName];
    atomic_init(origPtr, resolved);
    IMP imp;
    if (n == 2) {
        imp = imp_implementationWithBlock(^uintptr_t(id self) {
            atomic_fetch_add_explicit(counter, 1, memory_order_relaxed);
            IMP fn = atomic_load_explicit(origPtr, memory_order_acquire);
            return ((TPPerfIMP0)fn)(self, sel);
        });
    } else {
        imp = imp_implementationWithBlock(^uintptr_t(id self, void *a) {
            atomic_fetch_add_explicit(counter, 1, memory_order_relaxed);
            IMP fn = atomic_load_explicit(origPtr, memory_order_acquire);
            return ((TPPerfIMP1)fn)(self, sel, a);
        });
    }
    // Added on the class itself if it only inherits the method, so the parent isn't changed.
    if (class_addMethod(cls, sel, imp, enc)) {
        Method parent = class_getInstanceMethod(class_getSuperclass(cls), sel);
        IMP parentImp = parent ? method_getImplementation(parent) : NULL;
        if (parentImp) atomic_store_explicit(origPtr, parentImp, memory_order_release);
    } else {
        IMP prev = method_setImplementation(m, imp);
        if (prev && prev != imp) atomic_store_explicit(origPtr, prev, memory_order_release);
    }
    return [NSString stringWithFormat:@"%s %s: counted", clsName, selName];
}

static void TPPerfHookVideo(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray *lines = @[
            TPPerfCountMethod("FNFDecompressionSessionWithDav1d", "_outputDecodedPicture:", &gTPAV1Frames),
            TPPerfCountMethod("FNFDecompressionSessionWithDav1d", "_initDav1dContext:", &gTPAV1Sessions),
            TPPerfCountMethod("FNFDecompressionSessionWithVT", "_setupPixelBufferPool", &gTPVTSessions),
        ];
        TPLogWrite(@"perf", [@"video decode counters:\n" stringByAppendingString:[lines componentsJoinedByString:@"\n"]]);
    });
}

// CPU time used by the whole app (all threads), for the share of the phone's cores it took.
static double TPPerfProcessCPU(void) {
    struct rusage u;
    if (getrusage(RUSAGE_SELF, &u) != 0) return 0;
    return u.ru_utime.tv_sec + u.ru_utime.tv_usec / 1e6 + u.ru_stime.tv_sec + u.ru_stime.tv_usec / 1e6;
}

// Counts frames and the ones that came late, and writes the report.
@interface TPPerfTicker : NSObject
@property (nonatomic, strong) CADisplayLink *link;
@property (nonatomic) CFTimeInterval last, windowStart, maxFrame, lost;
@property (nonatomic) NSUInteger frames, slow;
@property (nonatomic) double cpuStart;
@property (nonatomic) uint64_t av1Frames, av1Sessions, vtSessions;
@end

@implementation TPPerfTicker
- (void)setRunning:(BOOL)on {
    gTPPerfOn = on;
    if (on) TPPerfHookVideo();   // left in place once added: only a counter
    if (on && !self.link) {
        self.link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
        [self.link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        [self reset];
    } else if (!on && self.link) {
        [self.link invalidate];
        self.link = nil;
    }
}
- (void)reset {
    memset(gTPPerf, 0, sizeof(gTPPerf));
    self.frames = self.slow = 0;
    self.maxFrame = self.lost = 0;
    self.last = 0;
    self.windowStart = CACurrentMediaTime();
    self.cpuStart = TPPerfProcessCPU();
    self.av1Frames = atomic_load_explicit(&gTPAV1Frames, memory_order_relaxed);
    self.av1Sessions = atomic_load_explicit(&gTPAV1Sessions, memory_order_relaxed);
    self.vtSessions = atomic_load_explicit(&gTPVTSessions, memory_order_relaxed);
}
- (void)tick:(CADisplayLink *)link {
    CFTimeInterval now = link.timestamp;
    CFTimeInterval expected = link.duration > 0 ? link.duration : 1.0 / 60;
    if (self.last > 0) {
        CFTimeInterval dt = now - self.last;
        if (dt < 1.0) {   // longer: the app was in the background
            self.frames++;
            if (dt > expected * 1.5) { self.slow++; self.lost += dt - expected; }
            if (dt > self.maxFrame) self.maxFrame = dt;
        }
    }
    self.last = now;
    if (CACurrentMediaTime() - self.windowStart >= 5) {
        // Only while the feed was in use; an idle screen writes nothing.
        if (gTPPerf[TPPerfSize].calls || gTPPerf[TPPerfCell].calls || gTPPerf[TPPerfHeaderThreads].calls) [self report];
        [self reset];
    }
}
- (void)report {
    TPPerfSlot *p = gTPPerf;
    NSMutableString *m = [NSMutableString stringWithFormat:@"%.0f s · %lu frames, %lu slow (longest %.0f ms, %.0f ms lost) · author info: %@",
        CACurrentMediaTime() - self.windowStart, (unsigned long)self.frames, (unsigned long)self.slow,
        self.maxFrame * 1000, self.lost * 1000,
        ![TPAuthorInfo enabled] ? @"off" : [TPAuthorInfo extraHeaderHeight] > 0 ? @"own line" : @"next to name"];
    void (^line)(NSString *, TPPerfKind) = ^(NSString *name, TPPerfKind k) {
        if (!p[k].calls) return;
        [m appendFormat:@"\n%@: %llu× %.1f ms (longest %.2f ms)", name, p[k].calls, TPPerfMs(p[k].ticks), TPPerfMs(p[k].maxTicks)];
    };
    line(@"row size (ours)", TPPerfSize);
    line(@"cells (ours)", TPPerfCell);
    line(@"header layout (Threads)", TPPerfHeaderThreads);
    line(@"header layout (ours)", TPPerfHeaderOurs);
    line(@"name line layout (Threads)", TPPerfNameThreads);
    line(@"badge placing", TPPerfBadge);
    line(@"badge text built", TPPerfBadgeText);
    line(@"re-measure batches", TPPerfGrowFlush);
    [m appendFormat:@"\nrows re-measured after shown: %llu · posts laid out again: %llu · author info arrived: %llu",
        p[TPPerfGrowRow].calls, p[TPPerfRelayout].calls, p[TPPerfInfoUpdate].calls];
    // The phone's state and the app's CPU use: decoding video in software shows up here.
    double secs = MAX(CACurrentMediaTime() - self.windowStart, 0.001);
    double cpu = (TPPerfProcessCPU() - self.cpuStart) / secs * 100;
    NSProcessInfo *pi = NSProcessInfo.processInfo;
    NSArray *thermal = @[@"nominal", @"fair", @"serious", @"critical"];
    NSInteger ts = pi.thermalState;
    [m appendFormat:@"\nvideo: AV1 software frames %llu, AV1 software decoders started %llu, hardware decoders started %llu",
        atomic_load_explicit(&gTPAV1Frames, memory_order_relaxed) - self.av1Frames,
        atomic_load_explicit(&gTPAV1Sessions, memory_order_relaxed) - self.av1Sessions,
        atomic_load_explicit(&gTPVTSessions, memory_order_relaxed) - self.vtSessions];
    [m appendFormat:@"\nphone: app CPU %.0f%% (of %lu cores) · thermal %@ · Low Power Mode %@ · screen max %ld fps",
        cpu, (unsigned long)pi.activeProcessorCount, ts >= 0 && ts < (NSInteger)thermal.count ? thermal[ts] : @"?",
        pi.lowPowerModeEnabled ? @"on" : @"off", (long)UIScreen.mainScreen.maximumFramesPerSecond];
    TPLogWrite(@"perf", m);
}
@end

void TPPerfStart(void) {
    static TPPerfTicker *ticker;
    if (ticker) return;
    ticker = [TPPerfTicker new];
    dispatch_async(dispatch_get_main_queue(), ^{
        [ticker setRunning:[TPPrefs boolForKey:TPKeyDebugToast]];
        [NSNotificationCenter.defaultCenter addObserverForName:TPPrefsDidChangeNotification object:nil queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(__unused NSNotification *n) {
            [ticker setRunning:[TPPrefs boolForKey:TPKeyDebugToast]];
        }];
    });
}
