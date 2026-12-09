#import "TPLog.h"
#import "TPPrefs.h"
#import "TPVersion.h"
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

// Keeps the newest kTPLogKeepSize bytes, starting at a line boundary. Runs on the log queue.
static void TPLogTrim(void) {
    [gTPLogHandle closeFile];
    gTPLogHandle = nil;
    NSString *path = TPLogPath();
    NSData *all = [NSData dataWithContentsOfFile:path];
    if (all.length > kTPLogKeepSize) {
        NSUInteger start = all.length - (NSUInteger)kTPLogKeepSize;
        const char *b = all.bytes;
        while (start < all.length && b[start - 1] != '\n') start++;
        NSData *tail = [all subdataWithRange:NSMakeRange(start, all.length - start)];
        [tail writeToFile:path atomically:YES];
        gTPLogLines = TPCountLines(tail);
    }
    TPLogHandle();
}

static void TPLogAppend(NSString *line) {
    NSData *d = [line dataUsingEncoding:NSUTF8StringEncoding];
    if (!d.length) return;
    NSFileHandle *h = TPLogHandle();
    if (!h) return;
    @try { [h writeData:d]; } @catch (NSException *e) { return; }
    gTPLogSize += d.length;
    if (gTPLogLines >= 0) gTPLogLines += TPCountLines(d);
    if (gTPLogSize > kTPLogMaxSize) TPLogTrim();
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
