#import "TPDownloadManager.h"
#import "TPDownloader.h"
#import "TPLocalization.h"
#import "TPPrefs.h"
#import "TPHUD.h"
#import "TPUI.h"
#import "TPLog.h"
#import <AVFoundation/AVFoundation.h>
#import <ImageIO/ImageIO.h>
#import <Photos/Photos.h>
#import <QuickLook/QuickLook.h>

NSString *const TPDownloadStoreDidChangeNotification = @"TPDownloadStoreDidChangeNotification";
NSString *const TPDownloadProgressNotification = @"TPDownloadProgressNotification";
void (^TPDownloadOpenPost)(NSString *code, NSString *author);

#pragma mark - Store

static NSMutableArray<NSMutableDictionary *> *sRecords;   // oldest first
static BOOL sSaveScheduled, sHistoryDirty, sNotifyScheduled;
static NSCache<NSString *, UIImage *> *sThumbs;

static NSString *TPDMDir(NSString *sub) {
    static NSString *base;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *as = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
        base = [as stringByAppendingPathComponent:@"ThreadsPulse/Downloads"];
        NSFileManager *fm = NSFileManager.defaultManager;
        for (NSString *d in @[@"Files", @"Thumbs"])
            [fm createDirectoryAtPath:[base stringByAppendingPathComponent:d] withIntermediateDirectories:YES attributes:nil error:nil];
        NSURL *files = [NSURL fileURLWithPath:[base stringByAppendingPathComponent:@"Files"]];
        [files setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
    });
    return sub ? [base stringByAppendingPathComponent:sub] : base;
}

static dispatch_queue_t TPDMQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("tp.downloads", DISPATCH_QUEUE_SERIAL); });
    return q;
}

static void TPDMNotify(void) {
    if (sNotifyScheduled) return;
    sNotifyScheduled = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        sNotifyScheduled = NO;
        [NSNotificationCenter.defaultCenter postNotificationName:TPDownloadStoreDidChangeNotification object:nil];
    });
}

// All store mutations and snapshots stay on the main queue. Items only contain
// scalar values and a list of URL strings that is never edited after creation.
static NSDictionary *TPDMSnapshot(NSDictionary *record) {
    NSMutableDictionary *row = [record mutableCopy];
    row[@"items"] = [[NSArray alloc] initWithArray:record[@"items"] copyItems:YES];
    return [row copy];
}

// A download can finish before its first history.plist write. Keep its starting
// record once and a small, cumulative bitmap of the successful item indices.
// Give every attempt its own files so a late cleanup cannot erase a retry.
static NSMutableDictionary *sReceipts;
static NSMutableSet<NSString *> *sRetiredReceipts;

static dispatch_queue_t TPDMReceiptQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("tp.downloads.receipts", DISPATCH_QUEUE_SERIAL); });
    return q;
}

static void TPDMWriteHistory(dispatch_block_t completion, BOOL allowRetry);

static void TPDMWriteReceipt(NSString *path, NSDictionary *value) {
    dispatch_async(TPDMReceiptQueue(), ^{
        NSError *error = nil;
        NSFileManager *fm = NSFileManager.defaultManager;
        [fm createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:NULL];
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:value format:NSPropertyListBinaryFormat_v1_0
                                                                  options:0 error:&error];
        if (data && [data writeToFile:path options:NSDataWritingAtomic error:&error]) return;
        TPLogWrite(@"downloads", [NSString stringWithFormat:@"receipt write failed: %@ %ld", error.domain, (long)error.code]);
        dispatch_async(dispatch_get_main_queue(), ^{ if (sHistoryDirty) TPDMWriteHistory(nil, YES); });
    });
}

static void TPDMRetireReceipt(NSString *rid) {
    NSString *path = [[sReceipts objectForKey:rid] objectForKey:@"path"];
    if (!path) return;
    [sRetiredReceipts addObject:path];
    [sReceipts removeObjectForKey:rid];
}

static void TPDMStartReceipt(NSDictionary *record) {
    NSString *rid = record[@"id"];
    TPDMRetireReceipt(rid);
    NSString *path = [TPDMDir(@"Pending") stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSMutableData *bits = [NSMutableData dataWithLength:([record[@"items"] count] + 7) / 8];
    [sReceipts setObject:@{@"path": path, @"bits": bits} forKey:rid];
    TPDMWriteReceipt([path stringByAppendingPathExtension:@"base"], TPDMSnapshot(record));
}

static void TPDMMarkSaved(NSString *rid, NSUInteger index) {
    NSDictionary *receipt = [sReceipts objectForKey:rid];
    NSMutableData *bits = receipt[@"bits"];
    if (index / 8 >= bits.length) return;
    ((uint8_t *)bits.mutableBytes)[index / 8] |= 1u << (index % 8);
    TPDMWriteReceipt([receipt[@"path"] stringByAppendingPathExtension:@"saved"],
                     @{@"id": rid, @"bits": [bits copy]});
}

static NSDictionary *TPDMReadReceipt(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    id value = data ? [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListMutableContainers
                                                                 format:NULL error:nil] : nil;
    return [value isKindOfClass:[NSMutableDictionary class]] ? value : nil;
}

// Replay only positive acknowledgements. A newer full snapshot takes precedence
// for thumbnails, copies and other metadata. No receipt is consumed until the
// recovered history has itself been written successfully.
static BOOL TPDMRecoverReceipts(NSMutableArray *rows) {
    sReceipts = [NSMutableDictionary dictionary];
    sRetiredReceipts = [NSMutableSet set];
    NSString *dir = TPDMDir(@"Pending");
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil]) {
        BOOL saved = [name.pathExtension isEqualToString:@"saved"];
        if (!saved && ![name.pathExtension isEqualToString:@"base"]) continue;
        NSString *path = [dir stringByAppendingPathComponent:name.stringByDeletingPathExtension];
        [sRetiredReceipts addObject:path];
        if (!saved) continue;
        NSDictionary *receipt = TPDMReadReceipt([dir stringByAppendingPathComponent:name]);
        NSString *rid = receipt[@"id"];
        NSData *bits = receipt[@"bits"];
        if (![rid isKindOfClass:NSString.class] || !rid.length || ![bits isKindOfClass:NSData.class] || !bits.length) continue;
        NSMutableDictionary *row = nil;
        for (NSMutableDictionary *r in rows) {
            if ([r isKindOfClass:NSMutableDictionary.class] && [rid isEqual:r[@"id"]]) { row = r; break; }
        }
        BOOL missing = !row;
        if (missing) row = [TPDMReadReceipt([path stringByAppendingPathExtension:@"base"]) mutableCopy];
        NSArray *items = row[@"items"];
        if (![rid isEqual:row[@"id"]] || ![items isKindOfClass:NSArray.class] || (items.count + 7) / 8 != bits.length) continue;
        const uint8_t *flags = bits.bytes;
        BOOL changed = NO;
        for (NSUInteger i = 0; i < items.count; i++) {
            if (!(flags[i / 8] & (1u << (i % 8)))) continue;
            NSMutableDictionary *item = items[i];
            if (![item isKindOfClass:NSMutableDictionary.class] || [item[@"state"] integerValue] == 2) continue;
            item[@"state"] = @2;
            changed = YES;
        }
        if (changed) {
            // A retry may have completed before its new running status reached disk.
            row[@"status"] = @1;
            if (missing) [rows addObject:row];
        }
    }
    return sRetiredReceipts.count != 0;
}

// Never make a receipt wait for a full encode or for thumbnail generation.
static dispatch_queue_t TPDMHistoryQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("tp.downloads.history", DISPATCH_QUEUE_SERIAL); });
    return q;
}

static void TPDMWriteHistory(dispatch_block_t completion, BOOL allowRetry) {
    if (!sRecords) {
        if (completion) dispatch_async(dispatch_get_main_queue(), completion);
        return;
    }
    sHistoryDirty = NO;
    NSMutableArray *snapshot = [NSMutableArray arrayWithCapacity:sRecords.count];
    for (NSDictionary *record in sRecords) [snapshot addObject:TPDMSnapshot(record)];
    NSSet *retired = [sRetiredReceipts copy];
    NSString *path = [TPDMDir(nil) stringByAppendingPathComponent:@"history.plist"];
    dispatch_async(TPDMHistoryQueue(), ^{
        NSError *error = nil;
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:snapshot format:NSPropertyListBinaryFormat_v1_0
                                                                  options:0 error:&error];
        BOOL ok = data && [data writeToFile:path options:NSDataWritingAtomic error:&error];
        if (!ok && allowRetry) {
            // A newer download may already have finished. Never retry a stale snapshot.
            dispatch_async(dispatch_get_main_queue(), ^{ TPDMWriteHistory(completion, NO); });
            return;
        }
        if (!ok) TPLogWrite(@"downloads", [NSString stringWithFormat:@"history write failed: %@ %ld", error.domain, (long)error.code]);
        if (ok && retired.count) {
            // Drain older receipt writes before unlinking their files. Only the
            // history worker waits, and the receipt queue never waits on it.
            dispatch_sync(TPDMReceiptQueue(), ^{
                for (NSString *p in retired) {
                    [NSFileManager.defaultManager removeItemAtPath:[p stringByAppendingPathExtension:@"base"] error:nil];
                    [NSFileManager.defaultManager removeItemAtPath:[p stringByAppendingPathExtension:@"saved"] error:nil];
                }
            });
            dispatch_async(dispatch_get_main_queue(), ^{ [sRetiredReceipts minusSet:retired]; });
        }
        if (completion) dispatch_async(dispatch_get_main_queue(), completion);
    });
}

static void TPDMSave(void) {
    TPDMNotify();
    sHistoryDirty = YES;
    if (sSaveScheduled) return;
    sSaveScheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        sSaveScheduled = NO;
        if (sHistoryDirty) TPDMWriteHistory(nil, YES);
    });
}

static NSString *TPDMFilePath(NSString *name) { return name.length ? [TPDMDir(@"Files") stringByAppendingPathComponent:name] : nil; }
static NSString *TPDMThumbPath(NSString *name) { return name.length ? [TPDMDir(@"Thumbs") stringByAppendingPathComponent:name] : nil; }

static void TPDMResolveAuthor(NSString *rid, NSString *code);
static BOOL TPDMTrim(void);

// "Download Again" on something already saved, then cancelled or failed: it's still saved from before.
static void TPDMRestoreSaved(NSMutableDictionary *r) {
    for (NSMutableDictionary *it in r[@"items"]) {
        if ([it[@"wasSaved"] boolValue]) it[@"state"] = @2;
        [it removeObjectForKey:@"wasSaved"];
    }
}

static void TPDMLoad(void) {
    if (sRecords) return;
    sRecords = [NSMutableArray array];
    sThumbs = [NSCache new];
    NSData *d = [NSData dataWithContentsOfFile:[TPDMDir(nil) stringByAppendingPathComponent:@"history.plist"]];
    NSArray *list = d ? [NSPropertyListSerialization propertyListWithData:d options:NSPropertyListMutableContainers format:NULL error:nil] : nil;
    NSMutableArray *rows = [list isKindOfClass:NSArray.class] ? [list mutableCopy] : [NSMutableArray array];
    BOOL changed = TPDMRecoverReceipts(rows);
    for (NSMutableDictionary *r in rows) {
        if (![r isKindOfClass:[NSMutableDictionary class]] || ![r[@"id"] length]) continue;
        // A download that was still queued or running when Threads closed: whatever didn't finish failed.
        NSInteger st = [r[@"status"] integerValue];
        if (st == 0 || st == 1) {
            r[@"status"] = @2;
            TPDMRestoreSaved(r);
            for (NSMutableDictionary *it in r[@"items"]) if ([it[@"state"] integerValue] == 0) it[@"state"] = @3;
            changed = YES;
        }
        [sRecords addObject:r];
    }
    if (TPDMTrim()) changed = YES;
    if (changed) TPDMSave();
    static dispatch_once_t trimObsOnce;
    dispatch_once(&trimObsOnce, ^{
        [NSNotificationCenter.defaultCenter addObserverForName:TPPrefsDidChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
            if ([n.userInfo[@"key"] isEqualToString:TPKeyDownloadHistoryLimit]) {
                if (TPDMTrim()) TPDMSave();
            }
        }];
    });
    // Records saved before their author was known: look up the newest few once.
    NSInteger lookups = 0;
    for (NSMutableDictionary *r in sRecords.reverseObjectEnumerator) {
        if (lookups >= 30) break;
        if (![r[@"code"] length] || [r[@"author"] length] || [r[@"authorTried"] boolValue]) continue;
        TPDMResolveAuthor(r[@"id"], r[@"code"]);
        lookups++;
    }
}

static NSMutableDictionary *TPDMRecord(NSString *rid) {
    TPDMLoad();
    if (!rid.length) return nil;
    for (NSMutableDictionary *r in sRecords.reverseObjectEnumerator) if ([r[@"id"] isEqualToString:rid]) return r;
    return nil;
}

static NSMutableDictionary *TPDMItem(NSString *rid, NSInteger index) {
    NSArray *items = TPDMRecord(rid)[@"items"];
    return index >= 0 && index < (NSInteger)items.count ? items[index] : nil;
}

// A whole-thread download keeps the post with each item (a code of "" when it isn't known); in any other
// download every item is from the record's post.
static NSDictionary *TPDMPost(NSDictionary *r, NSInteger index) {
    NSArray *items = r[@"items"];
    NSDictionary *it = index >= 0 && index < (NSInteger)items.count ? items[index] : nil;
    NSDictionary *from = it[@"code"] ? it : r;
    NSMutableDictionary *p = [NSMutableDictionary dictionary];
    for (NSString *k in @[@"code", @"author"]) if ([from[k] length]) p[k] = from[k];
    p[@"id"] = r[@"id"];
    return p;
}

static void TPDMDeleteFilesOfItem(NSMutableDictionary *it) {
    NSFileManager *fm = NSFileManager.defaultManager;
    if ([it[@"file"] length]) [fm removeItemAtPath:TPDMFilePath(it[@"file"]) error:nil];
    if ([it[@"thumb"] length]) { [fm removeItemAtPath:TPDMThumbPath(it[@"thumb"]) error:nil]; [sThumbs removeObjectForKey:it[@"thumb"]]; }
    [it removeObjectForKey:@"file"];
    [it removeObjectForKey:@"thumb"];
}

// Plist-safe copy of an item: links become strings, runtime-only values are dropped.
static NSMutableDictionary *TPDMStoredItem(NSDictionary *d) {
    NSMutableDictionary *m = [NSMutableDictionary dictionary];
    m[@"video"] = @([d[@"video"] boolValue]);
    NSMutableArray *urls = [NSMutableArray array];
    for (id u in d[@"urls"]) if ([u isKindOfClass:[NSURL class]]) [urls addObject:[(NSURL *)u absoluteString]];
    m[@"urls"] = urls;
    for (NSString *k in @[@"dashVideo", @"dashAudio"]) if ([d[k] isKindOfClass:[NSURL class]]) m[k] = [d[k] absoluteString];
    for (NSString *k in @[@"key", @"code", @"author", @"dashCodec", @"dashAudioCodec", @"dashLabel", @"dashSize"])
        if ([d[k] isKindOfClass:[NSString class]]) m[k] = d[k];
    if ([d[@"dashTranscode"] boolValue]) m[@"dashTranscode"] = @YES;
    m[@"state"] = @0;
    return m;
}

static NSDictionary *TPDMLiveItem(NSDictionary *s, NSString *rid, NSInteger index) {
    NSMutableDictionary *m = [NSMutableDictionary dictionary];
    m[@"video"] = @([s[@"video"] boolValue]);
    NSMutableArray *urls = [NSMutableArray array];
    for (NSString *u in s[@"urls"]) { NSURL *x = [NSURL URLWithString:u]; if (x) [urls addObject:x]; }
    m[@"urls"] = urls;
    for (NSString *k in @[@"dashVideo", @"dashAudio"]) { NSURL *x = [s[k] length] ? [NSURL URLWithString:s[k]] : nil; if (x) m[k] = x; }
    for (NSString *k in @[@"key", @"dashCodec", @"dashAudioCodec", @"dashLabel", @"dashSize", @"dashTranscode"]) if (s[k]) m[k] = s[k];
    m[@"tp_record"] = rid;
    m[@"tp_index"] = @(index);
    return m;
}

static BOOL TPDMTrim(void) {
    BOOL removed = NO;
    NSInteger mode = [TPPrefs integerForKey:TPKeyDownloadHistoryLimit];
    NSInteger maxCount = NSIntegerMax;
    NSTimeInterval maxAge = 0;
    if (mode == 1) maxCount = 50;
    else if (mode == 2) maxCount = 100;
    else if (mode == 3) maxAge = 30.0 * 86400.0;

    if (maxAge > 0) {
        NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-maxAge];
        NSMutableIndexSet *toRemove = [NSMutableIndexSet indexSet];
        [sRecords enumerateObjectsUsingBlock:^(NSMutableDictionary *rec, NSUInteger idx, BOOL *stop) {
            NSInteger st = [rec[@"status"] integerValue];
            if (st == 0 || st == 1) return;
            NSDate *dt = rec[@"date"];
            if ([dt isKindOfClass:[NSDate class]] && [dt compare:cutoff] == NSOrderedAscending) {
                for (NSMutableDictionary *it in rec[@"items"]) TPDMDeleteFilesOfItem(it);
                [toRemove addIndex:idx];
            }
        }];
        if (toRemove.count) {
            [sRecords removeObjectsAtIndexes:toRemove];
            removed = YES;
        }
    }

    // Count only finished records, keeping the newest ones. Queued and running jobs
    // must not evict saved items before they finish (they may still be cancelled).
    if ((NSInteger)sRecords.count > maxCount) {
        NSInteger kept = 0;
        NSMutableIndexSet *expired = [NSMutableIndexSet indexSet];
        for (NSInteger i = (NSInteger)sRecords.count - 1; i >= 0; --i) {
            NSMutableDictionary *old = sRecords[i];
            NSInteger st = [old[@"status"] integerValue];
            if (st == 0 || st == 1) continue;
            if (++kept <= maxCount) continue;
            for (NSMutableDictionary *it in old[@"items"]) TPDMDeleteFilesOfItem(it);
            [expired addIndex:i];
        }
        if (expired.count) {
            [sRecords removeObjectsAtIndexes:expired];
            removed = YES;
        }
    }
    return removed;
}

static UIImage *TPDMMakeThumb(NSString *path, BOOL video) {
    if (!path) return nil;
    if (video) {
        AVURLAsset *a = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil];
        AVAssetImageGenerator *g = [AVAssetImageGenerator assetImageGeneratorWithAsset:a];
        g.appliesPreferredTrackTransform = YES;
        g.maximumSize = CGSizeMake(320, 320);
        CGImageRef cg = [g copyCGImageAtTime:CMTimeMakeWithSeconds(0.2, 600) actualTime:NULL error:nil];
        if (!cg) cg = [g copyCGImageAtTime:kCMTimeZero actualTime:NULL error:nil];
        if (!cg) return nil;
        UIImage *img = [UIImage imageWithCGImage:cg];
        CGImageRelease(cg);
        return img;
    }
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
    if (!src) return nil;
    NSDictionary *opt = @{ (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                           (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
                           (id)kCGImageSourceThumbnailMaxPixelSize: @320 };
    CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)opt);
    CFRelease(src);
    if (!cg) return nil;
    UIImage *img = [UIImage imageWithCGImage:cg];
    CGImageRelease(cg);
    return img;
}

// When the app didn't give the author, the post's web page does: its address and links read
// threads.com/@author/post/CODE.
static BOOL TPDMIsValidAuthorHandle(NSString *handle) {
    if (!handle.length || handle.length > 30) return NO;
    NSString *low = handle.lowercaseString;
    if ([low isEqualToString:@"threads"] || [low isEqualToString:@"t"] || [low isEqualToString:@"share"]) return NO;
    return YES;
}

static NSString *TPDMExtractAuthorFromResponse(NSString *code, NSString *finalURL, NSString *html) {
    NSString *c = [NSRegularExpression escapedPatternForString:code];
    NSArray<NSString *> *patterns = @[
        [NSString stringWithFormat:@"\\\\?/@([A-Za-z0-9._]{1,30})\\\\?/post\\\\?/%@", c],
        [NSString stringWithFormat:@"%%40([A-Za-z0-9._]{1,30})%%2Fpost%%2F%@", c],
        @"property=\"og:url\"[^>]*content=\"[^\"]*/@([A-Za-z0-9._]{1,30})/post/",
        @"rel=\"canonical\"[^>]*href=\"[^\"]*/@([A-Za-z0-9._]{1,30})/post/",
        @"og:title\"[^>]*content=\"[^\"]*\\((?:@|&#064;|&#x40;)([A-Za-z0-9._]{1,30})\\)",
        @"<title>[^<]*\\((?:@|&#064;|&#x40;)([A-Za-z0-9._]{1,30})\\)",
        [NSString stringWithFormat:@"\"code\"\\s*:\\s*\"%@\"[\\s\\S]{0,1200}?\"username\"\\s*:\\s*\"([A-Za-z0-9._]{1,30})\"", c],
        [NSString stringWithFormat:@"\"username\"\\s*:\\s*\"([A-Za-z0-9._]{1,30})\"[\\s\\S]{0,1200}?\"code\"\\s*:\\s*\"%@\"", c],
    ];
    NSArray<NSString *> *sources = @[finalURL ?: @"", html ?: @""];
    for (NSString *pattern in patterns) {
        NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:nil];
        if (!re) continue;
        for (NSString *text in sources) {
            if (!text.length) continue;
            NSTextCheckingResult *m = [re firstMatchInString:text options:0 range:NSMakeRange(0, text.length)];
            if (m && m.numberOfRanges > 1) {
                NSString *cand = [text substringWithRange:[m rangeAtIndex:1]];
                if (TPDMIsValidAuthorHandle(cand)) return cand;
            }
        }
    }
    return nil;
}

static void TPDMFetchAuthorFromURLs(NSArray<NSURL *> *urls, NSUInteger idx, NSString *code, void (^completion)(NSString *author, BOOL gotHTTPResponse)) {
    if (idx >= urls.count) {
        if (completion) completion(nil, NO);
        return;
    }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:urls[idx]
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                   timeoutInterval:10];
    // Alternate Mobile Safari and Desktop UA across attempts to bypass login walls.
    if (idx == 0) {
        [req setValue:@"Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
            forHTTPHeaderField:@"User-Agent"];
    } else {
        [req setValue:@"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36"
            forHTTPHeaderField:@"User-Agent"];
    }
    [req setValue:@"text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8" forHTTPHeaderField:@"Accept"];
    [req setValue:@"en-US,en;q=0.9" forHTTPHeaderField:@"Accept-Language"];

    NSURLSession *session = [NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.ephemeralSessionConfiguration];
    [[session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSString *html = data ? ([[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"") : @"";
        NSString *author = TPDMExtractAuthorFromResponse(code, resp.URL.absoluteString, html);
        BOOL gotHTTP = [resp isKindOfClass:[NSHTTPURLResponse class]] && ((NSHTTPURLResponse *)resp).statusCode >= 200;
        [session finishTasksAndInvalidate];
        if (author.length) {
            if (completion) completion(author, YES);
            return;
        }
        if (idx + 1 < urls.count) {
            TPDMFetchAuthorFromURLs(urls, idx + 1, code, completion);
        } else {
            if (completion) completion(nil, gotHTTP);
        }
    }] resume];
}

static void TPDMResolveAuthorWithCompletion(NSString *rid, NSString *code, void (^completion)(NSString *author)) {
    if (!code.length) {
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(nil); });
        return;
    }
    NSMutableArray<NSURL *> *urls = [NSMutableArray array];
    NSURL *u1 = [NSURL URLWithString:[@"https://www.threads.com/t/" stringByAppendingString:code]];
    NSURL *u2 = [NSURL URLWithString:[@"https://www.threads.net/t/" stringByAppendingString:code]];
    if (u1) [urls addObject:u1];
    if (u2) [urls addObject:u2];
    if (!urls.count) {
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(nil); });
        return;
    }
    TPDMFetchAuthorFromURLs(urls, 0, code, ^(NSString *author, BOOL gotHTTPResponse) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (rid.length) {
                NSMutableDictionary *r = TPDMRecord(rid);
                if (r) {
                    BOOL changed = NO, own = [r[@"code"] isEqualToString:code];   // or a reply's, in a whole thread
                    if (own && author.length && ![r[@"author"] length]) {
                        r[@"author"] = author;
                        changed = YES;
                    }
                    if (own && gotHTTPResponse && ![r[@"authorTried"] boolValue]) {
                        r[@"authorTried"] = @YES;
                        changed = YES;
                    }
                    for (NSMutableDictionary *it in r[@"items"]) {
                        if (!author.length || ![it[@"code"] isEqualToString:code] || [it[@"author"] length]) continue;
                        it[@"author"] = author;
                        changed = YES;
                    }
                    if (changed) TPDMSave();
                }
            }
            if (completion) completion(author);
        });
    });
}

static void TPDMResolveAuthor(NSString *rid, NSString *code) {
    TPDMResolveAuthorWithCompletion(rid, code, nil);
}

@implementation TPDownloadStore

+ (void)flushHistoryWithCompletion:(dispatch_block_t)completion {
    TPDMWriteHistory(completion, YES);
}

+ (NSArray<NSDictionary *> *)addRecordForItems:(NSArray<NSDictionary *> *)items context:(NSDictionary *)context {
    TPDMLoad();
    NSString *rid = NSUUID.UUID.UUIDString;
    NSMutableDictionary *r = [NSMutableDictionary dictionary];
    r[@"id"] = rid;
    r[@"date"] = NSDate.date;
    r[@"status"] = @0;
    for (NSString *k in @[@"code", @"author", @"kind", @"tag"]) if ([context[k] isKindOfClass:[NSString class]] && [context[k] length]) r[k] = context[k];
    NSMutableArray *stored = [NSMutableArray array];
    NSMutableArray *live = [NSMutableArray array];
    [items enumerateObjectsUsingBlock:^(NSDictionary *d, NSUInteger i, BOOL *stop) {
        [stored addObject:TPDMStoredItem(d)];
        NSMutableDictionary *m = [d mutableCopy];
        m[@"tp_record"] = rid;
        m[@"tp_index"] = @(i);
        [live addObject:m];
    }];
    r[@"items"] = stored;
    [sRecords addObject:r];
    TPDMTrim();
    TPDMSave();
    // Authors the app didn't give, each post once (30 at most, as when the history is loaded).
    NSMutableOrderedSet<NSString *> *unknown = [NSMutableOrderedSet orderedSet];
    if ([r[@"code"] length] && ![r[@"author"] length]) [unknown addObject:r[@"code"]];
    for (NSDictionary *it in stored) if ([it[@"code"] length] && ![it[@"author"] length]) [unknown addObject:it[@"code"]];
    [unknown enumerateObjectsUsingBlock:^(NSString *code, NSUInteger i, BOOL *stop) {
        if (i < 30) TPDMResolveAuthor(rid, code); else *stop = YES;
    }];
    return live;
}

+ (NSArray<NSDictionary *> *)retryItemsForRecord:(NSString *)rid failedOnly:(BOOL)failedOnly {
    NSMutableDictionary *r = TPDMRecord(rid);
    NSInteger st = [r[@"status"] integerValue];
    if (!r || st == 0 || st == 1) return nil;
    NSMutableArray *live = [NSMutableArray array];
    NSArray *items = r[@"items"];
    for (NSInteger i = 0; i < (NSInteger)items.count; i++) {
        NSMutableDictionary *it = items[i];
        if (failedOnly && [it[@"state"] integerValue] == 2) continue;
        // The copy kept from before stays until the new one is saved: the link may have expired.
        if ([it[@"file"] length]) it[@"hadFile"] = @YES; else [it removeObjectForKey:@"hadFile"];
        if ([it[@"state"] integerValue] == 2) it[@"wasSaved"] = @YES;
        it[@"state"] = @0;
        [live addObject:TPDMLiveItem(it, rid, i)];
    }
    if (!live.count) return nil;
    r[@"status"] = @0;
    r[@"retried"] = @YES;
    // Retried downloads move to the top of the history.
    r[@"date"] = NSDate.date;
    [sRecords removeObject:r];
    [sRecords addObject:r];
    TPDMSave();
    return live;
}

+ (void)setRecord:(NSString *)rid status:(NSInteger)status {
    NSMutableDictionary *r = TPDMRecord(rid);
    if (!r) return;
    if (status == 1) TPDMStartReceipt(r);
    if (status == 2 || status == 4) {
        TPDMRetireReceipt(rid);
        TPDMRestoreSaved(r);
    }
    // A cancelled retry goes back to the failed list.
    if (status == 4 && [r[@"retried"] boolValue]) status = 2;
    if (status == 2) {
        for (NSMutableDictionary *it in r[@"items"]) if ([it[@"state"] integerValue] == 0) it[@"state"] = @3;
    } else if (status == 4) {
        // A cancelled download that saved nothing leaves no record.
        BOOL any = NO;
        for (NSDictionary *it in r[@"items"]) if ([it[@"state"] integerValue] == 2) { any = YES; break; }
        if (!any) { [self removeRecord:rid]; return; }
    }
    r[@"status"] = @(status);
    if (status == 2 || status == 4) {
        // Let the finishing job read its album metadata before trimming the history.
        dispatch_async(dispatch_get_main_queue(), ^{ if (TPDMTrim()) TPDMSave(); });
    }
    TPDMSave();
}

+ (void)setRecord:(NSString *)rid item:(NSInteger)index saved:(BOOL)saved {
    NSMutableDictionary *it = TPDMItem(rid, index);
    if (!it) return;
    it[@"state"] = saved ? @2 : @3;
    if (saved) TPDMMarkSaved(rid, index);
    if (!saved && [it[@"file"] length] && ![it[@"hadFile"] boolValue]) {
        [NSFileManager.defaultManager removeItemAtPath:TPDMFilePath(it[@"file"]) error:nil];
        [it removeObjectForKey:@"file"];
    }
    TPDMSave();
}

// Thumbnail work can outlive the download. A hard link can also have an old modification date.
static NSMutableSet<NSString *> *sActiveStages;

static void TPDMEndStage(NSString *path, dispatch_group_t pending) {
    @synchronized (TPDownloadStore.class) { [sActiveStages removeObject:path]; }
    dispatch_group_leave(pending);
}

+ (NSArray<NSString *> *)stagingLeftoversBefore:(NSDate *)cutoff {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *folder in @[@"Files", @"Thumbs"]) {
        NSString *dir = TPDMDir(folder);
        NSString *prefix = [folder isEqualToString:@"Files"] ? @".stage_" : @"stage_";
        for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil]) {
            if (![name hasPrefix:prefix]) continue;
            NSString *path = [dir stringByAppendingPathComponent:name];
            NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
            NSDate *modified = attrs.fileModificationDate;
            if (![attrs.fileType isEqualToString:NSFileTypeRegular] || !modified ||
                [modified compare:cutoff] != NSOrderedAscending) continue;
            @synchronized (TPDownloadStore.class) {
                if (![sActiveStages containsObject:path]) [paths addObject:path];
            }
        }
    }
    return paths;
}

// Thumbnail always; a copy in Files only with Keep Copies on. The staged file is a hard link (or
// a copy), so the caller can go on and delete its own file right away.
+ (void)processStaged:(NSString *)staged record:(NSString *)rid item:(NSInteger)index ext:(NSString *)ext pending:(dispatch_group_t)pending {
    BOOL keep = [TPPrefs boolForKey:TPKeyKeepDownloadCopies];
    BOOL video = [TPDMItem(rid, index)[@"video"] boolValue];
    NSString *base = [NSString stringWithFormat:@"%@_%ld", rid, (long)index];
    dispatch_async(TPDMQueue(), ^{
        NSFileManager *fm = NSFileManager.defaultManager;
        UIImage *thumb = TPDMMakeThumb(staged, video);
        double duration = 0;
        if (video) {
            CMTime t = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:staged] options:nil].duration;
            if (CMTIME_IS_NUMERIC(t)) duration = CMTimeGetSeconds(t);
        }
        NSData *jpeg = thumb ? UIImageJPEGRepresentation(thumb, 0.8) : nil;
        NSString *thumbName = jpeg ? [base stringByAppendingPathExtension:@"jpg"] : nil;
        if (jpeg && ![jpeg writeToFile:TPDMThumbPath(thumbName) atomically:YES]) thumbName = nil;
        NSString *fileName = nil;
        if (keep) {
            fileName = [base stringByAppendingPathExtension:ext.length ? ext : (video ? @"mp4" : @"jpg")];
        } else {
            [fm removeItemAtPath:staged error:nil];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            NSMutableDictionary *it = TPDMItem(rid, index);
            if (!it || [it[@"state"] integerValue] == 3) {
                if (fileName) [fm removeItemAtPath:staged error:nil];
                if (thumbName && (!it || ![it[@"thumb"] isEqualToString:thumbName]))
                    [fm removeItemAtPath:TPDMThumbPath(thumbName) error:nil];
                TPDMEndStage(staged, pending);
                return;
            }
            if (thumbName) { it[@"thumb"] = thumbName; [sThumbs removeObjectForKey:thumbName]; }
            if (duration > 0) it[@"duration"] = @(duration);
            // rename() swaps an older copy for the new one in one step, or leaves it as it was.
            if (fileName && rename(staged.fileSystemRepresentation, TPDMFilePath(fileName).fileSystemRepresentation) != 0) {
                [fm removeItemAtPath:staged error:nil];
            } else if (fileName) {
                if ([it[@"file"] length] && ![it[@"file"] isEqualToString:fileName]) [fm removeItemAtPath:TPDMFilePath(it[@"file"]) error:nil];
                it[@"file"] = fileName;
            }
            TPDMSave();
            TPDMEndStage(staged, pending);
        });
    });
}

static NSString *TPDMStagePath(NSString *ext, dispatch_group_t pending) {
    dispatch_group_enter(pending);
    NSString *path = [TPDMDir(@"Files") stringByAppendingPathComponent:
            [NSString stringWithFormat:@".stage_%@.%@", NSUUID.UUID.UUIDString, ext.length ? ext : @"bin"]];
    @synchronized (TPDownloadStore.class) {
        if (!sActiveStages) sActiveStages = [NSMutableSet set];
        [sActiveStages addObject:path];
    }
    return path;
}

+ (void)keepFile:(NSURL *)file record:(NSString *)rid item:(NSInteger)index pending:(dispatch_group_t)pending {
    if (!file || !TPDMItem(rid, index)) return;
    NSString *ext = file.pathExtension.lowercaseString;
    NSString *staged = TPDMStagePath(ext, pending);
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm linkItemAtPath:file.path toPath:staged error:nil] && ![fm copyItemAtPath:file.path toPath:staged error:nil]) {
        TPDMEndStage(staged, pending);
        return;
    }
    [self processStaged:staged record:rid item:index ext:ext pending:pending];
}

+ (void)keepData:(NSData *)data extension:(NSString *)ext record:(NSString *)rid item:(NSInteger)index pending:(dispatch_group_t)pending {
    if (!data.length || !TPDMItem(rid, index)) return;
    NSString *staged = TPDMStagePath(ext, pending);
    dispatch_async(TPDMQueue(), ^{
        if (![data writeToFile:staged atomically:NO]) {
            [NSFileManager.defaultManager removeItemAtPath:staged error:nil];
            TPDMEndStage(staged, pending);
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{ [self processStaged:staged record:rid item:index ext:ext pending:pending]; });
    });
}

+ (void)removeRecord:(NSString *)rid {
    NSMutableDictionary *r = TPDMRecord(rid);
    if (!r) return;
    TPDMRetireReceipt(rid);
    for (NSMutableDictionary *it in r[@"items"]) TPDMDeleteFilesOfItem(it);
    [sRecords removeObject:r];
    TPDMSave();
}

+ (NSArray<NSDictionary *> *)records {
    TPDMLoad();
    return sRecords.reverseObjectEnumerator.allObjects;
}

+ (NSDictionary *)recordWithID:(NSString *)rid { return TPDMRecord(rid); }

+ (NSDictionary *)postForRecord:(NSString *)rid item:(NSInteger)index { return TPDMPost(TPDMRecord(rid), index); }

+ (NSDictionary *)existingRecordForCode:(NSString *)code {
    TPDMLoad();
    if (!code.length) return nil;
    for (NSDictionary *r in sRecords.reverseObjectEnumerator) {
        if (![r[@"code"] isEqualToString:code] || [r[@"kind"] isEqualToString:@"avatar"] || [r[@"kind"] isEqualToString:@"cover"]) continue;
        NSInteger st = [r[@"status"] integerValue];
        if (st == 0 || st == 1) return r;
        for (NSDictionary *it in r[@"items"]) if ([it[@"state"] integerValue] == 2) return r;
    }
    return nil;
}

+ (NSInteger)failedRecordCount {
    TPDMLoad();
    NSInteger n = 0;
    for (NSDictionary *r in sRecords) {
        if ([r[@"status"] integerValue] != 2) continue;
        for (NSDictionary *it in r[@"items"]) if ([it[@"state"] integerValue] == 3) { n++; break; }
    }
    return n;
}

+ (NSArray<NSDictionary *> *)libraryFiles {
    NSMutableArray *out = [NSMutableArray array];
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSDictionary *r in [self records]) {
        NSArray *items = r[@"items"];
        for (NSInteger i = 0; i < (NSInteger)items.count; i++) {
            NSString *p = TPDMFilePath(items[i][@"file"]);
            if (!p || ![fm fileExistsAtPath:p]) continue;
            [out addObject:@{ @"path": p, @"record": r[@"id"], @"item": @(i), @"video": items[i][@"video"] ?: @NO, @"date": r[@"date"] ?: NSDate.date }];
        }
    }
    return out;
}

+ (unsigned long long)libraryBytes {
    unsigned long long total = 0;
    for (NSDictionary *f in [self libraryFiles])
        total += [[NSFileManager.defaultManager attributesOfItemAtPath:f[@"path"] error:nil] fileSize];
    return total;
}

+ (void)deleteLibraryFile:(NSString *)path {
    for (NSDictionary *r in sRecords)
        for (NSMutableDictionary *it in r[@"items"])
            if ([TPDMFilePath(it[@"file"]) isEqualToString:path]) [it removeObjectForKey:@"file"];
    [NSFileManager.defaultManager removeItemAtPath:path error:nil];
    TPDMSave();
}

+ (void)deleteAllLibraryFiles {
    TPDMLoad();
    for (NSDictionary *r in sRecords) for (NSMutableDictionary *it in r[@"items"]) [it removeObjectForKey:@"file"];
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *f in [fm contentsOfDirectoryAtPath:TPDMDir(@"Files") error:nil])
        [fm removeItemAtPath:[TPDMDir(@"Files") stringByAppendingPathComponent:f] error:nil];
    TPDMSave();
}

+ (void)clearHistory {
    TPDMLoad();
    for (NSMutableDictionary *r in [sRecords copy]) {
        NSInteger st = [r[@"status"] integerValue];
        if (st == 0 || st == 1) continue;
        for (NSMutableDictionary *it in r[@"items"]) TPDMDeleteFilesOfItem(it);
        [sRecords removeObject:r];
    }
    TPDMSave();
}

+ (UIImage *)thumbnailForRecord:(NSDictionary *)record item:(NSInteger)index {
    NSArray *items = record[@"items"];
    NSString *name = nil;
    if (index >= 0 && index < (NSInteger)items.count) name = items[index][@"thumb"];
    else for (NSDictionary *it in items) if ([it[@"thumb"] length]) { name = it[@"thumb"]; break; }
    if (!name.length) return nil;
    UIImage *img = [sThumbs objectForKey:name];
    if (!img) {
        img = [UIImage imageWithContentsOfFile:TPDMThumbPath(name)];
        if (img) [sThumbs setObject:img forKey:name];
    }
    return img;
}

@end

#pragma mark - Shared UI bits

static UINavigationController *TPDMNav(UIViewController *root) {
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:root];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    nav.navigationBar.tintColor = [TPUI accent];
    nav.view.tintColor = [TPUI accent];
    UINavigationBarAppearance *ap = [UINavigationBarAppearance new];
    [ap configureWithOpaqueBackground];
    ap.backgroundColor = [TPUI pageColor];
    ap.shadowColor = UIColor.clearColor;
    nav.navigationBar.standardAppearance = ap;
    nav.navigationBar.scrollEdgeAppearance = ap;
    nav.navigationBar.compactAppearance = ap;
    nav.sheetPresentationController.detents = @[UISheetPresentationControllerDetent.largeDetent];
    nav.sheetPresentationController.prefersGrabberVisible = YES;
    return nav;
}

static NSString *TPDMDateText(NSDate *d) {
    if (!d) return @"";
    NSCalendar *cal = NSCalendar.currentCalendar;
    NSDateFormatter *f = [NSDateFormatter new];
    f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    if ([cal isDateInToday:d]) { f.dateFormat = @"HH:mm"; return [f stringFromDate:d]; }
    if ([cal isDateInYesterday:d]) { f.dateFormat = @"HH:mm"; return [NSString stringWithFormat:@"%@ %@", TPL(@"Yesterday"), [f stringFromDate:d]]; }
    BOOL sameYear = [cal component:NSCalendarUnitYear fromDate:d] == [cal component:NSCalendarUnitYear fromDate:NSDate.date];
    f.dateFormat = sameYear ? @"M/d HH:mm" : @"yyyy/M/d";
    return [f stringFromDate:d];
}

// "0:42", "12:05", "1:02:33"
static NSString *TPDMDurationText(double sec) {
    long t = lround(sec);
    if (t >= 3600) return [NSString stringWithFormat:@"%ld:%02ld:%02ld", t / 3600, (t / 60) % 60, t % 60];
    return [NSString stringWithFormat:@"%ld:%02ld", t / 60, t % 60];
}

static double TPDMTotalDuration(NSDictionary *r) {
    double total = 0;
    for (NSDictionary *it in r[@"items"]) total += [it[@"duration"] doubleValue];
    return total;
}

static NSString *TPDMTimeText(NSDate *d) {
    NSDateFormatter *f = [NSDateFormatter new];
    f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    f.dateFormat = @"HH:mm";
    return d ? [f stringFromDate:d] : @"";
}

// History group titles: Today, Yesterday, 11/20 (with the year when it isn't this year).
static NSString *TPDMDayTitle(NSDate *d) {
    NSCalendar *cal = NSCalendar.currentCalendar;
    if ([cal isDateInToday:d]) return TPL(@"Today");
    if ([cal isDateInYesterday:d]) return TPL(@"Yesterday");
    NSDateFormatter *f = [NSDateFormatter new];
    f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    BOOL sameYear = [cal component:NSCalendarUnitYear fromDate:d] == [cal component:NSCalendarUnitYear fromDate:NSDate.date];
    f.dateFormat = sameYear ? @"M/d" : @"yyyy/M/d";
    return [f stringFromDate:d];
}

static NSString *TPDMCountsText(NSDictionary *r) {
    NSInteger photos = 0, videos = 0;
    for (NSDictionary *it in r[@"items"]) { if ([it[@"video"] boolValue]) videos++; else photos++; }
    NSMutableArray *parts = [NSMutableArray array];
    if (photos) [parts addObject:photos == 1 ? TPL(@"1 photo") : [NSString stringWithFormat:TPL(@"%ld photos"), (long)photos]];
    if (videos) [parts addObject:videos == 1 ? TPL(@"1 video") : [NSString stringWithFormat:TPL(@"%ld videos"), (long)videos]];
    return [parts componentsJoinedByString:@" · "];
}

static NSInteger TPDMCount(NSDictionary *r, NSInteger state) {
    NSInteger n = 0;
    for (NSDictionary *it in r[@"items"]) if ([it[@"state"] integerValue] == state) n++;
    return n;
}

// A whole thread can have several authors: "@a, @b, @c +2" with up to 3 shown, "@a +4" with 1.
static NSString *TPDMTitle(NSDictionary *r, NSUInteger shown) {
    NSMutableOrderedSet<NSString *> *names = [NSMutableOrderedSet orderedSet];
    for (NSInteger i = 0; i < (NSInteger)[r[@"items"] count]; i++) {
        NSString *author = TPDMPost(r, i)[@"author"];
        if (author) [names addObject:[@"@" stringByAppendingString:author]];
    }
    if (names.count > shown)
        return [NSString stringWithFormat:@"%@ +%lu", [[names.array subarrayWithRange:NSMakeRange(0, shown)] componentsJoinedByString:@", "], (unsigned long)(names.count - shown)];
    if (names.count) return [names.array componentsJoinedByString:@", "];
    if ([r[@"kind"] isEqualToString:@"avatar"]) return TPL(@"Profile Picture");
    if ([r[@"kind"] isEqualToString:@"cover"]) return TPL(@"Cover Photo");
    if ([r[@"code"] length]) return [NSString stringWithFormat:TPL(@"Post %@"), r[@"code"]];
    return TPDMCountsText(r);
}

static void TPDMOpenPost(UIViewController *from, NSDictionary *r) {
    NSString *code = r[@"code"], *author = r[@"author"], *rid = r[@"id"];
    if ((!code.length && !author.length) || !TPDownloadOpenPost) return;
    void (^launch)(void) = ^{
        if (!code.length || author.length) {
            TPDownloadOpenPost(code, author);
            return;
        }
        TPDMResolveAuthorWithCompletion(rid, code, ^(NSString *resolved) {
            TPDownloadOpenPost(code, resolved);
        });
    };
    UIViewController *sheet = from.navigationController ?: from;
    UIViewController *presenter = sheet.presentingViewController;
    if (presenter) [presenter dismissViewControllerAnimated:YES completion:launch];
    else launch();
}

static void TPDMConfirm(UIViewController *vc, NSString *title, NSString *message, NSString *action, void (^go)(void)) {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:TPL(@"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:action style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) { go(); }]];
    [vc presentViewController:a animated:YES completion:nil];
}

#pragma mark - Record row

// Video length on a thumbnail's bottom-right corner, as in Photos.
static UILabel *TPDMDurationBadge(void) {
    UILabel *l = [UILabel new];
    l.font = [UIFont monospacedDigitSystemFontOfSize:10 weight:UIFontWeightSemibold];
    l.textColor = UIColor.whiteColor;
    l.textAlignment = NSTextAlignmentCenter;
    l.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    l.layer.cornerRadius = 4;
    l.clipsToBounds = YES;
    l.hidden = YES;
    return l;
}

@interface TPDMRecordCell : UITableViewCell
@property (nonatomic, strong) UIImageView *thumb;
@property (nonatomic, strong) UIImageView *badge;
@property (nonatomic, strong) UILabel *titleLabel, *subLabel, *statusLabel;
@property (nonatomic, strong) UIProgressView *bar;
@property (nonatomic, strong) UIButton *more;
@property (nonatomic, strong) UILabel *duration;
@end

@implementation TPDMRecordCell
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)rid {
    if ((self = [super initWithStyle:style reuseIdentifier:rid])) {
        self.backgroundColor = [TPUI cardColor];
        _thumb = [UIImageView new];
        _thumb.contentMode = UIViewContentModeScaleAspectFill;
        _thumb.clipsToBounds = YES;
        _thumb.layer.cornerRadius = 8;
        _thumb.backgroundColor = UIColor.tertiarySystemFillColor;
        _thumb.tintColor = UIColor.secondaryLabelColor;
        _badge = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"play.fill"]];
        _badge.tintColor = UIColor.whiteColor;
        _badge.contentMode = UIViewContentModeScaleAspectFit;
        _badge.layer.shadowOpacity = 0.5;
        _badge.layer.shadowRadius = 2;
        _badge.layer.shadowOffset = CGSizeZero;
        [_thumb addSubview:_badge];
        _duration = TPDMDurationBadge();
        [_thumb addSubview:_duration];
        _titleLabel = [UILabel new];
        _titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
        _titleLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;   // keeps the "+4" after a long name
        _subLabel = [UILabel new];
        _subLabel.font = [UIFont systemFontOfSize:13];
        _subLabel.textColor = UIColor.secondaryLabelColor;
        _subLabel.adjustsFontSizeToFitWidth = YES;
        _subLabel.minimumScaleFactor = 0.8;
        _statusLabel = [UILabel new];
        _statusLabel.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightSemibold];
        _statusLabel.textAlignment = NSTextAlignmentRight;
        _bar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
        _bar.progressTintColor = [TPUI accent];
        _more = [UIButton buttonWithType:UIButtonTypeSystem];
        [_more setImage:[UIImage systemImageNamed:@"ellipsis.circle" withConfiguration:
                         [UIImageSymbolConfiguration configurationWithPointSize:20 weight:UIImageSymbolWeightRegular]] forState:UIControlStateNormal];
        _more.tintColor = [TPUI accent];
        _more.showsMenuAsPrimaryAction = YES;
        for (UIView *v in @[_thumb, _titleLabel, _subLabel, _statusLabel, _bar, _more]) [self.contentView addSubview:v];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.contentView.bounds;
    CGFloat x = 14, s = 46;
    _thumb.frame = CGRectMake(x, (b.size.height - s) / 2, s, s);
    _badge.frame = CGRectMake(s - 17, s - 17, 12, 12);
    CGSize ds = [_duration sizeThatFits:CGSizeMake(s, 14)];
    _duration.frame = CGRectMake(s - ds.width - 8 - 2, s - 14 - 2, ds.width + 8, 14);
    _more.frame = CGRectMake(b.size.width - 44, (b.size.height - 44) / 2, 40, 44);
    CGFloat right = b.size.width - 44;
    CGFloat tx = x + s + 12, sw = [_statusLabel sizeThatFits:CGSizeMake(140, 20)].width;
    // The status shares the title's line, so the line below it has the whole width.
    _statusLabel.frame = CGRectMake(right - 2 - sw, b.size.height / 2 - 21, sw, 21);
    _titleLabel.frame = CGRectMake(tx, b.size.height / 2 - 21, CGRectGetMinX(_statusLabel.frame) - 8 - tx, 21);
    _subLabel.frame = CGRectMake(tx, b.size.height / 2 + 1, right - 2 - tx, 18);
    if (!_bar.hidden) _bar.frame = CGRectMake(tx, b.size.height - 9, right - 2 - tx, 4);
}
@end

#pragma mark - Library

@interface TPDMLibraryViewController : UICollectionViewController <QLPreviewControllerDataSource>
@end

@interface TPDMFileCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *image, *badge;
@property (nonatomic, strong) UILabel *duration;
@end
@implementation TPDMFileCell
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _image = [[UIImageView alloc] initWithFrame:self.contentView.bounds];
        _image.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _image.contentMode = UIViewContentModeScaleAspectFill;
        _image.clipsToBounds = YES;
        _image.backgroundColor = UIColor.tertiarySystemFillColor;
        _badge = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"play.fill"]];
        _badge.tintColor = UIColor.whiteColor;
        _badge.contentMode = UIViewContentModeScaleAspectFit;
        _badge.layer.shadowOpacity = 0.6;
        _badge.layer.shadowRadius = 2;
        _badge.layer.shadowOffset = CGSizeZero;
        [self.contentView addSubview:_image];
        [self.contentView addSubview:_badge];
        _duration = TPDMDurationBadge();
        _duration.font = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightSemibold];
        [self.contentView addSubview:_duration];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    _badge.frame = CGRectMake(6, self.bounds.size.height - 20, 14, 14);
    CGSize ds = [_duration sizeThatFits:CGSizeMake(80, 16)];
    _duration.frame = CGRectMake(self.bounds.size.width - ds.width - 10 - 4, self.bounds.size.height - 16 - 4, ds.width + 10, 16);
}
@end

@interface TPDMLibraryHeader : UICollectionReusableView
@property (nonatomic, strong) UISwitch *toggle;
@property (nonatomic, strong) UILabel *title, *detail, *usage;
@property (nonatomic, strong) UIView *card;
@end
@implementation TPDMLibraryHeader
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _card = [UIView new];
        _card.backgroundColor = [TPUI cardColor];
        _card.layer.cornerRadius = 12;
        _title = [UILabel new];
        _title.font = [UIFont systemFontOfSize:16];
        _title.text = TPL(@"Keep Copies in ThreadsPulse");
        _detail = [UILabel new];
        _detail.font = [UIFont systemFontOfSize:13];
        _detail.textColor = UIColor.secondaryLabelColor;
        _detail.numberOfLines = 0;
        _detail.text = TPL(@"Downloaded files are also kept here, so you can preview, share or save them again. Uses storage on your iPhone.");
        _toggle = [UISwitch new];
        _toggle.onTintColor = [TPUI accent];
        _usage = [UILabel new];
        _usage.font = [UIFont systemFontOfSize:13];
        _usage.textColor = UIColor.secondaryLabelColor;
        [self addSubview:_card];
        for (UIView *v in @[_title, _detail, _toggle]) [_card addSubview:v];
        [self addSubview:_usage];
    }
    return self;
}
+ (CGFloat)heightForWidth:(CGFloat)w {
    UILabel *l = [UILabel new];
    l.font = [UIFont systemFontOfSize:13];
    l.numberOfLines = 0;
    l.text = TPL(@"Downloaded files are also kept here, so you can preview, share or save them again. Uses storage on your iPhone.");
    CGFloat dh = [l sizeThatFits:CGSizeMake(w - 32 - 32, CGFLOAT_MAX)].height;
    return 8 + 12 + 22 + 4 + dh + 12 + 10 + 18 + 8;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    CGFloat cw = w - 32;
    CGSize ts = _toggle.intrinsicContentSize;
    CGFloat dh = [_detail sizeThatFits:CGSizeMake(cw - 32, CGFLOAT_MAX)].height;
    _title.frame = CGRectMake(16, 12, cw - 32 - ts.width - 8, 22);
    _toggle.frame = CGRectMake(cw - 16 - ts.width, 7, ts.width, ts.height);
    _detail.frame = CGRectMake(16, 38, cw - 32, dh);
    _card.frame = CGRectMake(16, 8, cw, 38 + dh + 12);
    _usage.frame = CGRectMake(28, CGRectGetMaxY(_card.frame) + 10, w - 56, 18);
}
@end

@implementation TPDMLibraryViewController {
    NSArray<NSDictionary *> *_files;
    NSArray<NSDictionary *> *_previewFiles;   // as they were when the preview opened: the list may change under it
}

- (instancetype)init {
    UICollectionViewFlowLayout *l = [UICollectionViewFlowLayout new];
    l.minimumInteritemSpacing = 2;
    l.minimumLineSpacing = 2;
    return [super initWithCollectionViewLayout:l];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = TPL(@"Library");
    self.collectionView.backgroundColor = [TPUI pageColor];
    self.collectionView.alwaysBounceVertical = YES;
    [self.collectionView registerClass:[TPDMFileCell class] forCellWithReuseIdentifier:@"f"];
    [self.collectionView registerClass:[TPDMLibraryHeader class] forSupplementaryViewOfKind:UICollectionElementKindSectionHeader withReuseIdentifier:@"h"];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(reload) name:TPDownloadStoreDidChangeNotification object:nil];
    [self reload];
}
- (void)dealloc { [NSNotificationCenter.defaultCenter removeObserver:self]; }

- (void)reload {
    _files = [TPDownloadStore libraryFiles];
    [self.collectionView reloadData];
    __weak typeof(self) weak = self;
    UIAction *delAll = [UIAction actionWithTitle:TPL(@"Delete All Files") image:[UIImage systemImageNamed:@"trash"] identifier:nil
                                         handler:^(UIAction *a) { [weak confirmDeleteAll]; }];
    delAll.attributes = _files.count ? UIMenuElementAttributesDestructive : UIMenuElementAttributesDisabled;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"ellipsis.circle"]
                                                                               menu:[UIMenu menuWithChildren:@[delAll]]];
    [self updateEmpty];
}

- (void)updateEmpty {
    if (_files.count) { self.collectionView.backgroundView = nil; return; }
    UILabel *l = [UILabel new];
    l.numberOfLines = 0;
    l.textAlignment = NSTextAlignmentCenter;
    l.textColor = UIColor.secondaryLabelColor;
    l.font = [UIFont systemFontOfSize:15];
    BOOL on = [TPPrefs boolForKey:TPKeyKeepDownloadCopies];
    l.text = on ? TPL(@"No files yet") : TPL(@"Turn on Keep Copies to save files here as you download.");
    UIView *bg = [UIView new];
    [bg addSubview:l];
    l.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [l.centerXAnchor constraintEqualToAnchor:bg.centerXAnchor],
        [l.centerYAnchor constraintEqualToAnchor:bg.centerYAnchor constant:40],
        [l.widthAnchor constraintLessThanOrEqualToAnchor:bg.widthAnchor constant:-60],
    ]];
    self.collectionView.backgroundView = bg;
}

- (void)confirmDeleteAll {
    TPDMConfirm(self, TPL(@"Delete All Files?"), TPL(@"Download history stays. Photos is not affected."), TPL(@"Delete"), ^{
        [TPDownloadStore deleteAllLibraryFiles];
    });
}

- (void)toggled:(UISwitch *)s {
    [TPPrefs setBool:s.on forKey:TPKeyKeepDownloadCopies];
    [self updateEmpty];
}

- (NSInteger)collectionView:(UICollectionView *)cv numberOfItemsInSection:(NSInteger)s { return _files.count; }

- (CGSize)collectionView:(UICollectionView *)cv layout:(UICollectionViewLayout *)l sizeForItemAtIndexPath:(NSIndexPath *)ip {
    CGFloat w = cv.bounds.size.width - cv.safeAreaInsets.left - cv.safeAreaInsets.right;
    NSInteger cols = w > 600 ? 5 : 3;
    CGFloat side = floor((w - 2 * (cols - 1)) / cols);
    return CGSizeMake(side, side);
}

- (CGSize)collectionView:(UICollectionView *)cv layout:(UICollectionViewLayout *)l referenceSizeForHeaderInSection:(NSInteger)s {
    return CGSizeMake(cv.bounds.size.width, [TPDMLibraryHeader heightForWidth:cv.bounds.size.width]);
}

- (UICollectionReusableView *)collectionView:(UICollectionView *)cv viewForSupplementaryElementOfKind:(NSString *)kind atIndexPath:(NSIndexPath *)ip {
    TPDMLibraryHeader *h = [cv dequeueReusableSupplementaryViewOfKind:kind withReuseIdentifier:@"h" forIndexPath:ip];
    h.toggle.on = [TPPrefs boolForKey:TPKeyKeepDownloadCopies];
    [h.toggle removeTarget:nil action:NULL forControlEvents:UIControlEventValueChanged];
    [h.toggle addTarget:self action:@selector(toggled:) forControlEvents:UIControlEventValueChanged];
    NSString *size = [NSByteCountFormatter stringFromByteCount:(long long)[TPDownloadStore libraryBytes] countStyle:NSByteCountFormatterCountStyleFile];
    h.usage.text = _files.count ? [NSString stringWithFormat:TPL(@"%ld items · %@"), (long)_files.count, size] : nil;
    return h;
}

- (UICollectionViewCell *)collectionView:(UICollectionView *)cv cellForItemAtIndexPath:(NSIndexPath *)ip {
    TPDMFileCell *c = [cv dequeueReusableCellWithReuseIdentifier:@"f" forIndexPath:ip];
    NSDictionary *f = _files[ip.item];
    c.image.image = [TPDownloadStore thumbnailForRecord:[TPDownloadStore recordWithID:f[@"record"]] item:[f[@"item"] integerValue]];
    double dur = [[TPDownloadStore recordWithID:f[@"record"]][@"items"][[f[@"item"] integerValue]][@"duration"] doubleValue];
    c.duration.hidden = dur <= 0;
    c.duration.text = dur > 0 ? TPDMDurationText(dur) : nil;
    c.badge.hidden = ![f[@"video"] boolValue] || dur > 0;
    [c setNeedsLayout];
    return c;
}

- (void)collectionView:(UICollectionView *)cv didSelectItemAtIndexPath:(NSIndexPath *)ip {
    _previewFiles = _files;
    QLPreviewController *q = [QLPreviewController new];
    q.dataSource = self;
    q.currentPreviewItemIndex = ip.item;
    [self presentViewController:q animated:YES completion:nil];
}

- (NSInteger)numberOfPreviewItemsInPreviewController:(QLPreviewController *)c { return _previewFiles.count; }
- (id<QLPreviewItem>)previewController:(QLPreviewController *)c previewItemAtIndex:(NSInteger)i {
    return [NSURL fileURLWithPath:_previewFiles[i][@"path"]];
}

- (void)saveToPhotos:(NSDictionary *)f {
    NSURL *url = [NSURL fileURLWithPath:f[@"path"]];
    BOOL video = [f[@"video"] boolValue];
    void (^save)(void) = ^{
        [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
            if (video) [PHAssetChangeRequest creationRequestForAssetFromVideoAtFileURL:url];
            else [PHAssetChangeRequest creationRequestForAssetFromImageAtFileURL:url];
        } completionHandler:^(BOOL ok, NSError *e) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (ok) { [TPUI hapticSuccess]; [TPHUD toast:TPL(@"Saved to Photos")]; }
                else { [TPUI hapticError]; [TPHUD toast:TPL(@"Download failed, please try again later")]; }
            });
        }];
    };
    PHAuthorizationStatus st = [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelAddOnly];
    if (st == PHAuthorizationStatusNotDetermined) {
        [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly handler:^(PHAuthorizationStatus s) {
            if (s == PHAuthorizationStatusAuthorized || s == PHAuthorizationStatusLimited) save();
        }];
    } else if (st == PHAuthorizationStatusAuthorized || st == PHAuthorizationStatusLimited) {
        save();
    } else {
        [TPHUD toast:TPL(@"Photos access denied — choose where to save")];
    }
}

// Remove the cell at once; the menu's closing animation would otherwise hold back a plain reload.
- (void)deleteFile:(NSDictionary *)f {
    [TPDownloadStore deleteLibraryFile:f[@"path"]];
    NSUInteger i = [_files indexOfObject:f];
    if (i == NSNotFound) { [self reload]; return; }
    NSMutableArray *m = [_files mutableCopy];
    [m removeObjectAtIndex:i];
    _files = m;
    [self.collectionView performBatchUpdates:^{
        [self.collectionView deleteItemsAtIndexPaths:@[[NSIndexPath indexPathForItem:(NSInteger)i inSection:0]]];
    } completion:^(BOOL done) { [self reload]; }];
}

- (void)share:(NSDictionary *)f from:(UIView *)src {
    UIActivityViewController *av = [[UIActivityViewController alloc] initWithActivityItems:@[[NSURL fileURLWithPath:f[@"path"]]]
                                                                     applicationActivities:nil];
    av.popoverPresentationController.sourceView = src ?: self.view;
    av.popoverPresentationController.sourceRect = src ? src.bounds : CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:av animated:YES completion:nil];
}

- (UIContextMenuConfiguration *)collectionView:(UICollectionView *)cv contextMenuConfigurationForItemAtIndexPath:(NSIndexPath *)ip point:(CGPoint)p {
    NSDictionary *f = _files[ip.item];
    NSDictionary *r = [TPDownloadStore postForRecord:f[@"record"] item:[f[@"item"] integerValue]];
    __weak typeof(self) weak = self;
    return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil actionProvider:^UIMenu *(NSArray *s) {
        NSMutableArray *acts = [NSMutableArray array];
        [acts addObject:[UIAction actionWithTitle:TPL(@"Share") image:[UIImage systemImageNamed:@"square.and.arrow.up"] identifier:nil
                                          handler:^(UIAction *a) { [weak share:f from:[cv cellForItemAtIndexPath:ip]]; }]];
        [acts addObject:[UIAction actionWithTitle:TPL(@"Save to Photos") image:[UIImage systemImageNamed:@"square.and.arrow.down"] identifier:nil
                                          handler:^(UIAction *a) { [weak saveToPhotos:f]; }]];
        if ([r[@"code"] length] && TPDownloadOpenPost)
            [acts addObject:[UIAction actionWithTitle:TPL(@"Open Post") image:[UIImage systemImageNamed:@"bubble.left.and.text.bubble.right"] identifier:nil
                                              handler:^(UIAction *a) { TPDMOpenPost(weak, r); }]];
        else if ([r[@"author"] length] && TPDownloadOpenPost)
            [acts addObject:[UIAction actionWithTitle:TPL(@"Open Profile") image:[UIImage systemImageNamed:@"person.crop.circle"] identifier:nil
                                              handler:^(UIAction *a) { TPDMOpenPost(weak, r); }]];
        UIAction *del = [UIAction actionWithTitle:TPL(@"Delete") image:[UIImage systemImageNamed:@"trash"] identifier:nil
                                          handler:^(UIAction *a) { [weak deleteFile:f]; }];
        del.attributes = UIMenuElementAttributesDestructive;
        [acts addObject:del];
        return [UIMenu menuWithChildren:acts];
    }];
}

@end

#pragma mark - Manager

typedef NS_ENUM(NSInteger, TPDMSection) { TPDMSecLibrary, TPDMSecActive, TPDMSecQueue, TPDMSecFailed, TPDMSecHistory };
static const NSInteger kTPDMDayBase = 100;

static NSArray<NSURL *> *TPDMKeptFileURLsForRecord(NSDictionary *r) {
    if (!r) return nil;
    NSMutableArray<NSURL *> *urls = [NSMutableArray array];
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSDictionary *it in r[@"items"]) {
        NSString *name = it[@"file"];
        NSString *path = name.length ? TPDMFilePath(name) : nil;
        if (path.length && [fm fileExistsAtPath:path]) {
            [urls addObject:[NSURL fileURLWithPath:path]];
        }
    }
    return urls.count ? urls : nil;
}

static NSString *TPDMPostURLStringForRecord(NSDictionary *r) {
    NSString *code = r[@"code"];
    NSString *author = r[@"author"];
    if (code.length && author.length) {
        return [NSString stringWithFormat:@"https://www.threads.com/@%@/post/%@", author, code];
    }
    if (code.length) {
        return [@"https://www.threads.com/t/" stringByAppendingString:code];
    }
    if (author.length) {
        return [@"https://www.threads.com/@" stringByAppendingString:author];
    }
    return nil;
}

@interface TPDownloadManagerViewController () <UISearchBarDelegate>
@end

@implementation TPDownloadManagerViewController {
    NSArray<NSNumber *> *_sections;
    NSArray<NSDictionary *> *_active;
    NSArray<NSDictionary *> *_queue, *_failed, *_history;
    NSArray<NSDictionary *> *_historyDays;   // @{ title, rows }, newest day first
    NSMutableDictionary<NSString *, NSDictionary *> *_progress;   // record id -> latest progress
    BOOL _moving, _reordering;
    UISearchBar *_searchBar;   // in the list header, not the navigation bar: same on iOS 16–27
    UISegmentedControl *_filterSeg;
    NSInteger _filterMode; // 0 All, 1 Videos, 2 Photos, 3 Failed
    NSString *_searchQuery;
}

+ (void)present {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *top = TPTopViewController();
        if (!top) return;
        if ([top isKindOfClass:[UINavigationController class]]) {
            for (UIViewController *vc in [(UINavigationController *)top viewControllers]) if ([vc isKindOfClass:self]) return;
        }
        [top presentViewController:TPDMNav([self new]) animated:YES completion:nil];
    });
}

- (instancetype)init { return [super initWithStyle:UITableViewStyleInsetGrouped]; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = TPL(@"Download Manager");
    self.tableView.backgroundColor = [TPUI pageColor];
    self.tableView.rowHeight = 66;
    self.tableView.sectionHeaderTopPadding = 6;
    CGFloat w = self.view.bounds.size.width ?: 360;
    UIView *hdr = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, 96)];
    _searchBar = [[UISearchBar alloc] initWithFrame:CGRectMake(8, 0, w - 16, 52)];
    _searchBar.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    _searchBar.searchBarStyle = UISearchBarStyleMinimal;
    _searchBar.placeholder = TPL(@"Search @author or post code");
    _searchBar.delegate = self;
    _searchBar.autocapitalizationType = UITextAutocapitalizationTypeNone;
    _searchBar.autocorrectionType = UITextAutocorrectionTypeNo;
    [hdr addSubview:_searchBar];
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    _filterSeg = [[UISegmentedControl alloc] initWithItems:@[TPL(@"All"), TPL(@"Videos"), TPL(@"Photos"), TPL(@"Failed")]];
    _filterSeg.selectedSegmentIndex = 0;
    _filterSeg.translatesAutoresizingMaskIntoConstraints = NO;
    [_filterSeg addTarget:self action:@selector(filterChanged:) forControlEvents:UIControlEventValueChanged];
    [hdr addSubview:_filterSeg];
    [NSLayoutConstraint activateConstraints:@[
        [_filterSeg.leadingAnchor constraintEqualToAnchor:hdr.leadingAnchor constant:16],
        [_filterSeg.trailingAnchor constraintEqualToAnchor:hdr.trailingAnchor constant:-16],
        [_filterSeg.topAnchor constraintEqualToAnchor:hdr.topAnchor constant:56],
    ]];
    self.tableView.tableHeaderView = hdr;

    if (self.navigationController.viewControllers.firstObject == self) {
        self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemClose
                                                                                              target:self action:@selector(close)];
    }
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(reload) name:TPDownloadStoreDidChangeNotification object:nil];
    [nc addObserver:self selector:@selector(reload) name:@"TPQueueChanged" object:nil];
    [nc addObserver:self selector:@selector(progressed:) name:TPDownloadProgressNotification object:nil];
    [self reload];
}
- (void)dealloc { [NSNotificationCenter.defaultCenter removeObserver:self]; }
- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }

- (void)filterChanged:(UISegmentedControl *)seg {
    _filterMode = seg.selectedSegmentIndex;
    [self filterDidChange];
}

- (void)searchBarTextDidBeginEditing:(UISearchBar *)bar { [bar setShowsCancelButton:YES animated:YES]; }
- (void)searchBarTextDidEndEditing:(UISearchBar *)bar { [bar setShowsCancelButton:bar.text.length > 0 animated:YES]; }
- (void)searchBarSearchButtonClicked:(UISearchBar *)bar { [bar resignFirstResponder]; }
- (void)searchBarCancelButtonClicked:(UISearchBar *)bar {
    bar.text = @"";
    [bar resignFirstResponder];
    [bar setShowsCancelButton:NO animated:YES];
    [self searchBar:bar textDidChange:@""];
}

- (void)searchBar:(UISearchBar *)bar textDidChange:(NSString *)text {
    NSString *q = [bar.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: @"";
    if ([q hasPrefix:@"@"]) q = [q substringFromIndex:1];
    if ([q isEqualToString:_searchQuery ?: @""]) return;
    _searchQuery = q;
    [self filterDidChange];
}

- (void)filterDidChange {
    if (_reordering) [self endEditingQueue]; else [self reload];
}

- (BOOL)recordMatchesFilter:(NSDictionary *)r isFailed:(BOOL)isFailed {
    if (_searchQuery.length) {
        BOOL hit = NO;
        for (NSDictionary *post in [@[r] arrayByAddingObjectsFromArray:r[@"items"] ?: @[]])
            for (NSString *text in @[post[@"author"] ?: @"", post[@"code"] ?: @""])
                if ([text rangeOfString:_searchQuery options:NSCaseInsensitiveSearch].location != NSNotFound) hit = YES;
        if (!hit) return NO;
    }
    if (_filterMode == 3) return isFailed;
    if (_filterMode == 1 || _filterMode == 2) {
        BOOL wantVideo = (_filterMode == 1);
        for (NSDictionary *it in r[@"items"]) {
            if ([it[@"video"] boolValue] == wantVideo) return YES;
        }
        return NO;
    }
    return YES;
}

- (void)reload {
    if (_moving) return;
    NSArray *activeIDs = [TPDownloader activeRecordIDs];
    NSArray *queuedIDs = [TPDownloader queuedRecordIDs];
    NSMutableArray *queue = [NSMutableArray array];
    for (NSString *rid in queuedIDs) {
        NSDictionary *r = [TPDownloadStore recordWithID:rid];
        if (r && [self recordMatchesFilter:r isFailed:NO]) [queue addObject:r];
    }
    // While reordering, leave the table alone unless the queued rows shown changed.
    if (_reordering && [[_queue valueForKey:@"id"] isEqualToArray:[queue valueForKey:@"id"]]) return;
    NSMutableArray *failed = [NSMutableArray array], *history = [NSMutableArray array];
    NSMutableArray *active = [NSMutableArray array];
    for (NSString *rid in activeIDs) {
        NSDictionary *r = [TPDownloadStore recordWithID:rid];
        if (r && [self recordMatchesFilter:r isFailed:NO]) [active addObject:r];
    }
    for (NSDictionary *r in [TPDownloadStore records]) {
        NSInteger st = [r[@"status"] integerValue];
        if (st == 0 || st == 1) continue;
        BOOL isFailed = (st == 2 && TPDMCount(r, 3) > 0);
        if (![self recordMatchesFilter:r isFailed:isFailed]) continue;
        if (isFailed) [failed addObject:r];
        else [history addObject:r];
    }
    if (!_progress) _progress = [NSMutableDictionary dictionary];
    for (NSString *k in _progress.allKeys) if (![activeIDs containsObject:k]) [_progress removeObjectForKey:k];
    _active = active; _queue = queue; _failed = failed; _history = history;
    NSMutableArray *secs = [NSMutableArray arrayWithObject:@(TPDMSecLibrary)];
    if (active.count) [secs addObject:@(TPDMSecActive)];
    if (queue.count) [secs addObject:@(TPDMSecQueue)];
    if (failed.count) [secs addObject:@(TPDMSecFailed)];
    NSMutableArray *days = [NSMutableArray array];
    for (NSDictionary *r in history) {
        NSString *title = TPDMDayTitle(r[@"date"] ?: NSDate.date);
        if (![days.lastObject[@"title"] isEqualToString:title]) [days addObject:@{ @"title": title, @"rows": [NSMutableArray array] }];
        [days.lastObject[@"rows"] addObject:r];
    }
    _historyDays = days;
    // History days are numbered from kTPDMDayBase so each day is its own section.
    for (NSUInteger i = 0; i < days.count; i++) [secs addObject:@(kTPDMDayBase + (NSInteger)i)];
    _sections = secs;
    // The queue changed under the reorder handles (a download started or finished): stop reordering.
    if (_reordering) { _reordering = NO; [self.tableView setEditing:NO animated:NO]; }
    [self.tableView reloadData];
    [self updateMenu];
    [self updateEmpty];
}

- (void)updateEmpty {
    BOOL empty = !_active.count && !_queue.count && !_failed.count && !_history.count;
    if (!empty) { self.tableView.backgroundView = nil; return; }
    UILabel *l = [UILabel new];
    l.numberOfLines = 0;
    l.textAlignment = NSTextAlignmentCenter;
    NSMutableAttributedString *s = [[NSMutableAttributedString alloc] initWithString:TPL(@"No downloads yet")
        attributes:@{ NSFontAttributeName: [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold], NSForegroundColorAttributeName: UIColor.labelColor }];
    [s appendAttributedString:[[NSAttributedString alloc] initWithString:[@"\n" stringByAppendingString:TPL(@"Downloads appear here, including failed ones you can retry.")]
        attributes:@{ NSFontAttributeName: [UIFont systemFontOfSize:14], NSForegroundColorAttributeName: UIColor.secondaryLabelColor }]];
    l.attributedText = s;
    UIView *bg = [UIView new];
    [bg addSubview:l];
    l.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [l.centerXAnchor constraintEqualToAnchor:bg.centerXAnchor],
        [l.centerYAnchor constraintEqualToAnchor:bg.centerYAnchor],
        [l.widthAnchor constraintLessThanOrEqualToAnchor:bg.widthAnchor constant:-60],
    ]];
    self.tableView.backgroundView = bg;
}

- (void)updateMenu {
    if (_reordering) {
        self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                                                               target:self action:@selector(endEditingQueue)];
        return;
    }
    __weak typeof(self) weak = self;
    NSMutableArray *acts = [NSMutableArray array];
    BOOL paused = [TPDownloader queuePaused];
    [acts addObject:[UIAction actionWithTitle:paused ? TPL(@"Resume Queue") : TPL(@"Pause Queue")
                                        image:[UIImage systemImageNamed:paused ? @"play.circle" : @"pause.circle"] identifier:nil
                                      handler:^(UIAction *a) { [TPDownloader setQueuePaused:!paused]; [weak reload]; }]];
    UIAction *edit = [UIAction actionWithTitle:TPL(@"Reorder Queue") image:[UIImage systemImageNamed:@"arrow.up.arrow.down"] identifier:nil
                                       handler:^(UIAction *a) { [weak beginEditingQueue]; }];
    if (_queue.count < 2) edit.attributes = UIMenuElementAttributesDisabled;
    [acts addObject:edit];
    UIAction *retry = [UIAction actionWithTitle:TPL(@"Retry All Failed") image:[UIImage systemImageNamed:@"arrow.clockwise"] identifier:nil
                                        handler:^(UIAction *a) { [weak retryAll]; }];
    if (!_failed.count) retry.attributes = UIMenuElementAttributesDisabled;
    [acts addObject:retry];
    UIAction *clear = [UIAction actionWithTitle:TPL(@"Clear History") image:[UIImage systemImageNamed:@"trash"] identifier:nil
                                        handler:^(UIAction *a) { [weak confirmClear]; }];
    clear.attributes = (_failed.count || _history.count) ? UIMenuElementAttributesDestructive : UIMenuElementAttributesDisabled;
    UIMenu *danger = [UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:@[clear]];
    [acts addObject:danger];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"ellipsis.circle"]
                                                                               menu:[UIMenu menuWithChildren:acts]];
}

- (void)beginEditingQueue { _reordering = YES; [self.tableView setEditing:YES animated:YES]; [self updateMenu]; }
- (void)endEditingQueue { _reordering = NO; [self.tableView setEditing:NO animated:YES]; [self reload]; }

- (void)retryAll {
    for (NSDictionary *r in _failed) [self retry:r failedOnly:YES quiet:YES];
    [TPHUD toast:TPL(@"Added to download queue")];
}

- (void)retry:(NSDictionary *)r failedOnly:(BOOL)failedOnly quiet:(BOOL)quiet {
    NSArray *items = [TPDownloadStore retryItemsForRecord:r[@"id"] failedOnly:failedOnly];
    if (!items.count) return;
    [TPDownloader downloadItems:items context:@{ @"retry": @YES, @"quiet": @(quiet) }];
}

- (void)confirmClear {
    TPDMConfirm(self, TPL(@"Clear History?"), TPL(@"Files kept in the Library are deleted too. Photos is not affected."), TPL(@"Clear"), ^{
        [TPDownloadStore clearHistory];
    });
}

- (void)progressed:(NSNotification *)n {
    NSString *rid = n.userInfo[@"record"];
    if (!rid) return;
    if (!_progress) _progress = [NSMutableDictionary dictionary];
    _progress[rid] = n.userInfo;
    NSUInteger s = [_sections indexOfObject:@(TPDMSecActive)];
    NSUInteger row = NSNotFound;
    for (NSUInteger i = 0; i < _active.count; i++) if ([_active[i][@"id"] isEqualToString:rid]) row = i;
    if (s == NSNotFound || row == NSNotFound) {
        // A download that just started, unless the search or filter leaves it out.
        NSDictionary *r = [TPDownloadStore recordWithID:rid];
        if (r && [self recordMatchesFilter:r isFailed:NO]) [self reload];
        return;
    }
    TPDMRecordCell *c = (TPDMRecordCell *)[self.tableView cellForRowAtIndexPath:[NSIndexPath indexPathForRow:(NSInteger)row inSection:(NSInteger)s]];
    if (![c isKindOfClass:[TPDMRecordCell class]]) return;
    // Only the progress parts: leave the ⋯ menu alone so an open menu stays open.
    [self applyProgress:n.userInfo cell:c record:_active[row]];
}

- (void)applyProgress:(NSDictionary *)prog cell:(TPDMRecordCell *)c record:(NSDictionary *)r {
    CGFloat p = [prog[@"progress"] doubleValue];
    c.bar.progress = p;
    c.statusLabel.text = [NSString stringWithFormat:@"%.0f%%", floor(p * 100)];
    c.statusLabel.textColor = [TPUI accent];
    NSString *speed = prog[@"speed"];
    if (speed.length) c.subLabel.text = [NSString stringWithFormat:@"%@ · %@", TPDMCountsText(r), speed];
    [c setNeedsLayout];
}

- (NSArray<NSDictionary *> *)rowsFor:(TPDMSection)sec {
    switch (sec) {
        case TPDMSecActive: return _active ?: @[];
        case TPDMSecQueue: return _queue;
        case TPDMSecFailed: return _failed;
        default: return @[];
    }
}

- (TPDMSection)secAt:(NSInteger)s {
    NSInteger v = [_sections[s] integerValue];
    return v >= kTPDMDayBase ? TPDMSecHistory : (TPDMSection)v;
}

- (NSArray<NSDictionary *> *)rowsAt:(NSInteger)s {
    NSInteger v = [_sections[s] integerValue];
    if (v >= kTPDMDayBase) return _historyDays[v - kTPDMDayBase][@"rows"];
    return [self rowsFor:(TPDMSection)v];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return _sections.count; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    TPDMSection sec = [self secAt:s];
    return sec == TPDMSecLibrary ? 1 : [self rowsAt:s].count;
}
- (CGFloat)tableView:(UITableView *)tv heightForRowAtIndexPath:(NSIndexPath *)ip {
    return [self secAt:ip.section] == TPDMSecLibrary ? 50 : 66;
}

- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)s {
    switch ([self secAt:s]) {
        case TPDMSecActive: return TPL(@"Downloading");
        case TPDMSecQueue: return [TPDownloader queuePaused] ? [NSString stringWithFormat:@"%@ · %@", TPL(@"Queue"), TPL(@"Paused")] : TPL(@"Queue");
        case TPDMSecFailed: return TPL(@"Failed");
        case TPDMSecHistory: return _historyDays[[_sections[s] integerValue] - kTPDMDayBase][@"title"];
        default: return nil;
    }
}

- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)s {
    switch ([self secAt:s]) {
        case TPDMSecQueue: return [TPDownloader queuePaused] ? TPL(@"The queue is paused. The current download finishes first.") : nil;
        case TPDMSecFailed: return TPL(@"Download links can expire after a few days. If retrying fails, open the post and download it again.");
        default: return nil;
    }
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    TPDMSection sec = [self secAt:ip.section];
    if (sec == TPDMSecLibrary) {
        UITableViewCell *c = [tv dequeueReusableCellWithIdentifier:@"lib"] ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:@"lib"];
        c.backgroundColor = [TPUI cardColor];
        c.textLabel.text = TPL(@"Library");
        c.imageView.image = [UIImage systemImageNamed:@"photo.on.rectangle.angled"];
        c.imageView.tintColor = [TPUI accentIcon];
        NSInteger n = [TPDownloadStore libraryFiles].count;
        c.detailTextLabel.text = n ? [NSString stringWithFormat:@"%ld", (long)n] : ([TPPrefs boolForKey:TPKeyKeepDownloadCopies] ? @"0" : TPL(@"Off"));
        c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return c;
    }
    TPDMRecordCell *c = [tv dequeueReusableCellWithIdentifier:@"r"] ?: [[TPDMRecordCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"r"];
    [self fill:c record:[self rowsAt:ip.section][ip.row] section:sec];
    return c;
}

- (void)fill:(TPDMRecordCell *)c record:(NSDictionary *)r section:(TPDMSection)sec {
    UIImage *t = [TPDownloadStore thumbnailForRecord:r item:-1];
    BOOL anyVideo = NO, allVideo = YES;
    for (NSDictionary *it in r[@"items"]) { if ([it[@"video"] boolValue]) anyVideo = YES; else allVideo = NO; }
    if (t) { c.thumb.image = t; c.thumb.contentMode = UIViewContentModeScaleAspectFill; }
    else {
        NSString *sym = [r[@"kind"] isEqualToString:@"avatar"] ? @"person.crop.circle" : [r[@"kind"] isEqualToString:@"cover"] ? @"photo.artframe" : (allVideo ? @"video" : @"photo");
        c.thumb.image = [UIImage systemImageNamed:sym withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:17]];
        c.thumb.contentMode = UIViewContentModeCenter;
    }
    double total = TPDMTotalDuration(r);
    c.duration.hidden = !(t && total > 0);
    c.duration.text = total > 0 ? TPDMDurationText(total) : nil;
    c.badge.hidden = !(t && anyVideo) || total > 0;
    c.titleLabel.text = TPDMTitle(r, 1);
    BOOL titled = [r[@"author"] length] || [r[@"code"] length] || [r[@"kind"] isEqualToString:@"avatar"] || [r[@"kind"] isEqualToString:@"cover"];
    // History rows sit under a day heading, so the time alone is enough.
    NSString *when = sec == TPDMSecHistory ? TPDMTimeText(r[@"date"]) : TPDMDateText(r[@"date"]);
    NSInteger videos = 0;
    for (NSDictionary *it in r[@"items"]) if ([it[@"video"] boolValue]) videos++;
    NSString *counts = TPDMCountsText(r);
    if (videos > 1 && total > 0) counts = [counts stringByAppendingFormat:@" · %@", [NSString stringWithFormat:TPL(@"%@ total"), TPDMDurationText(total)]];
    c.subLabel.text = titled ? [NSString stringWithFormat:@"%@ · %@", counts, when] : when;
    c.bar.hidden = sec != TPDMSecActive;
    c.statusLabel.textColor = UIColor.secondaryLabelColor;
    NSInteger failed = TPDMCount(r, 3);
    switch (sec) {
        case TPDMSecActive:
            [self applyProgress:_progress[r[@"id"]] cell:c record:r];
            break;
        case TPDMSecQueue: c.statusLabel.text = TPL(@"Waiting"); break;
        case TPDMSecFailed:
            c.statusLabel.text = [NSString stringWithFormat:TPL(@"%ld failed"), (long)failed];
            c.statusLabel.textColor = UIColor.systemRedColor;
            break;
        default:
            c.statusLabel.text = [r[@"status"] integerValue] == 4 ? TPL(@"Cancelled") : TPL(@"Saved");
            break;
    }
    c.showsReorderControl = sec == TPDMSecQueue;
    c.more.menu = [self menuFor:r section:sec];
    c.more.hidden = _reordering;
    [c setNeedsLayout];
}

// The actions for one record, used by the row's ⋯ menu and by tapping the row.
// Each entry: @[title, symbol, destructive, block].
- (NSArray<NSArray *> *)actionsFor:(NSDictionary *)r section:(TPDMSection)sec {
    __weak typeof(self) weak = self;
    NSMutableArray *acts = [NSMutableArray array];
    if ([r[@"code"] length] && TPDownloadOpenPost)
        [acts addObject:@[TPL(@"Open Post"), @"bubble.left.and.text.bubble.right", @NO, ^{ TPDMOpenPost(weak, r); }]];
    else if ([r[@"author"] length] && TPDownloadOpenPost)
        [acts addObject:@[TPL(@"Open Profile"), @"person.crop.circle", @NO, ^{ TPDMOpenPost(weak, r); }]];
    NSString *postLink = TPDMPostURLStringForRecord(r);
    if (postLink.length) {
        [acts addObject:@[TPL(@"Copy Post Link"), @"link", @NO, ^{
            UIPasteboard.generalPasteboard.string = postLink;
            [TPUI hapticLight];
            [TPHUD toast:TPL(@"Post link copied")];
        }]];
    }
    NSArray<NSURL *> *keptURLs = TPDMKeptFileURLsForRecord(r);
    if (keptURLs.count) {
        [acts addObject:@[TPL(@"Share Kept Files"), @"square.and.arrow.up", @NO, ^{
            TPDownloadManagerViewController *s = weak;
            if (!s) return;
            UIActivityViewController *av = [[UIActivityViewController alloc] initWithActivityItems:keptURLs applicationActivities:nil];
            av.popoverPresentationController.sourceView = s.view;
            av.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(s.view.bounds), CGRectGetMidY(s.view.bounds), 1, 1);
            [s presentViewController:av animated:YES completion:nil];
        }]];
    }
    if (sec == TPDMSecActive) {
        [acts addObject:@[TPL(@"Cancel Download"), @"xmark.circle", @YES, ^{ [TPDownloader cancelRecord:r[@"id"]]; }]];
    } else if (sec == TPDMSecQueue) {
        [acts addObject:@[TPL(@"Remove from Queue"), @"minus.circle", @YES, ^{ [TPDownloader removeQueuedRecord:r[@"id"]]; }]];
    } else {
        if (sec == TPDMSecFailed)
            [acts addObject:@[TPL(@"Retry Failed Items"), @"arrow.clockwise", @NO, ^{ [weak retry:r failedOnly:YES quiet:NO]; }]];
        [acts addObject:@[TPL(@"Download Again"), @"arrow.down.circle", @NO, ^{ [weak retry:r failedOnly:NO quiet:NO]; }]];
        [acts addObject:@[TPL(@"Delete Record"), @"trash", @YES, ^{ [TPDownloadStore removeRecord:r[@"id"]]; }]];
    }
    return acts;
}

- (UIMenu *)menuFor:(NSDictionary *)r section:(TPDMSection)sec {
    NSMutableArray *normal = [NSMutableArray array], *danger = [NSMutableArray array];
    for (NSArray *a in [self actionsFor:r section:sec]) {
        void (^block)(void) = a[3];
        UIAction *x = [UIAction actionWithTitle:a[0] image:[UIImage systemImageNamed:a[1]] identifier:nil handler:^(UIAction *u) { block(); }];
        if ([a[2] boolValue]) { x.attributes = UIMenuElementAttributesDestructive; [danger addObject:x]; }
        else [normal addObject:x];
    }
    if (danger.count) [normal addObject:[UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:danger]];
    return [UIMenu menuWithTitle:TPDMTitle(r, 3) children:normal];
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    TPDMSection sec = [self secAt:ip.section];
    if (sec == TPDMSecLibrary) { [self.navigationController pushViewController:[TPDMLibraryViewController new] animated:YES]; return; }
    NSDictionary *r = [self rowsAt:ip.section][ip.row];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:TPDMTitle(r, 3) message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSArray *x in [self actionsFor:r section:sec]) {
        void (^block)(void) = x[3];
        [a addAction:[UIAlertAction actionWithTitle:x[0] style:[x[2] boolValue] ? UIAlertActionStyleDestructive : UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *u) { block(); }]];
    }
    [a addAction:[UIAlertAction actionWithTitle:TPL(@"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    UIView *cell = [tv cellForRowAtIndexPath:ip];
    a.popoverPresentationController.sourceView = cell ?: self.view;
    a.popoverPresentationController.sourceRect = cell ? cell.bounds : CGRectMake(CGRectGetMidX(self.view.bounds), 100, 1, 1);
    [self presentViewController:a animated:YES completion:nil];
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tv trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)ip {
    TPDMSection sec = [self secAt:ip.section];
    if (sec == TPDMSecLibrary) return nil;
    NSDictionary *r = [self rowsAt:ip.section][ip.row];
    __weak typeof(self) weak = self;
    NSMutableArray *acts = [NSMutableArray array];
    if (sec == TPDMSecActive) {
        [acts addObject:[UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive title:TPL(@"Cancel")
                                                               handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) { [TPDownloader cancelRecord:r[@"id"]]; done(YES); }]];
    } else if (sec == TPDMSecQueue) {
        [acts addObject:[UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive title:TPL(@"Remove from Queue")
                                                               handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) { [TPDownloader removeQueuedRecord:r[@"id"]]; done(YES); }]];
    } else {
        [acts addObject:[UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive title:TPL(@"Delete")
                                                               handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) { [TPDownloadStore removeRecord:r[@"id"]]; done(YES); }]];
        if (sec == TPDMSecFailed) {
            UIContextualAction *retry = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal title:TPL(@"Retry")
                                                                               handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) { [weak retry:r failedOnly:YES quiet:NO]; done(YES); }];
            retry.backgroundColor = [TPUI accent];
            [acts addObject:retry];
        }
    }
    return [UISwipeActionsConfiguration configurationWithActions:acts];
}

- (BOOL)tableView:(UITableView *)tv canMoveRowAtIndexPath:(NSIndexPath *)ip { return [self secAt:ip.section] == TPDMSecQueue; }
- (BOOL)tableView:(UITableView *)tv canEditRowAtIndexPath:(NSIndexPath *)ip { return [self secAt:ip.section] != TPDMSecLibrary; }
- (UITableViewCellEditingStyle)tableView:(UITableView *)tv editingStyleForRowAtIndexPath:(NSIndexPath *)ip {
    return _reordering ? UITableViewCellEditingStyleNone : UITableViewCellEditingStyleDelete;
}
- (BOOL)tableView:(UITableView *)tv shouldIndentWhileEditingRowAtIndexPath:(NSIndexPath *)ip { return NO; }
- (NSIndexPath *)tableView:(UITableView *)tv targetIndexPathForMoveFromRowAtIndexPath:(NSIndexPath *)from toProposedIndexPath:(NSIndexPath *)to {
    if (to.section != from.section) {
        NSInteger last = (NSInteger)_queue.count - 1;
        return [NSIndexPath indexPathForRow:to.section < from.section ? 0 : last inSection:from.section];
    }
    return to;
}
- (void)tableView:(UITableView *)tv moveRowAtIndexPath:(NSIndexPath *)from toIndexPath:(NSIndexPath *)to {
    if (from.row == to.row) return;
    _moving = YES;
    // By record, not by row: with a search or filter on, the rows aren't the whole queue.
    [TPDownloader moveQueuedRecord:_queue[from.row][@"id"] nextTo:_queue[to.row][@"id"] after:to.row > from.row];
    _moving = NO;
    NSMutableArray *q = [_queue mutableCopy];
    id x = q[from.row];
    [q removeObjectAtIndex:from.row];
    [q insertObject:x atIndex:to.row];
    _queue = q;
}

@end
