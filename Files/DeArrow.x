#import "Headers.h"

// DeArrow thumbnail and title replacement (https://dearrow.ajay.app)
// API docs: https://wiki.sponsor.ajay.app/w/API_Docs/DeArrow
//
// The ELMImageNode hooks let %orig load YouTube's thumbnail first, then we look
// up DeArrow for a replacement frame and call -[ELMImageNode setImage:] again.
// Replacement choice: trusted community thumbnail (locked = true or votes >= 0),
// else a random-time screenshot (randomTime * videoDuration) when the duration
// is known, else YouTube's thumbnail stays as-is.
//
// Titles come from the same branding response and the same cache entry, so a
// video costs one branding request total: OriginalTitles.x knows which shown
// string belongs to which videoID and asks +titleForVideoID:completion: here.
// Turning DeArrowEnabled off brings the original title back (on the next
// cell reuse / text set; already-replaced nodes are not rewritten in place).

@interface YMDeArrow ()
+ (NSString *)cachePath;
+ (void)loadCacheIfNeeded;
+ (void)scheduleCacheSave;
+ (NSDictionary *)cachedEntryForVideoID:(NSString *)videoID;
+ (NSNumber *)pickTimeFromBranding:(NSDictionary *)json;
+ (NSString *)pickTitleFromBranding:(NSDictionary *)json;
+ (void)titleForVideoID:(NSString *)videoID completion:(void (^)(NSString *title))completion;
+ (void)fetchBrandingForVideoID:(NSString *)videoID completion:(void (^)(NSDictionary *entry))completion;
+ (void)pumpBrandingQueue;
+ (void)startBrandingRequestForVideoID:(NSString *)videoID;
+ (void)recordFailureForVideoID:(NSString *)videoID retryAfter:(NSTimeInterval)retryAfter;
+ (void)loadImageForVideoID:(NSString *)videoID time:(double)time node:(ELMImageNode *)node;
+ (void)applyImage:(UIImage *)image toNode:(ELMImageNode *)node videoID:(NSString *)videoID;
@end

// videoID -> @{ @"time": NSNumber, @"title": NSString, @"expires": NSNumber }.
// No @"time" = keep YouTube's thumbnail, @"" title = no trusted DeArrow title.
// Entries cached before titles existed have no @"title" key at all: they still
// serve the thumbnail, but are refetched once so the title gets filled in.
static NSMutableDictionary<NSString *, NSDictionary *> *ymDeArrowCache = nil;
static NSCache<NSString *, UIImage *> *ymDeArrowImages = nil;
static BOOL ymDeArrowCacheLoaded = NO;
// videoID -> completions waiting on the one in-flight branding request.
static NSMutableDictionary<NSString *, NSMutableArray *> *ymDeArrowInFlight = nil;
// Branding requests are capped so a feed scan naming dozens of videos cannot
// storm sponsor.ajay.app: at most this many run at once, the rest queue here
// (in-flight entries above already dedup repeat asks for the same video).
static const NSUInteger kYMDeArrowMaxConcurrent = 4;
static NSMutableArray<NSString *> *ymDeArrowQueue = nil;
static NSUInteger ymDeArrowActive = 0;
static BOOL ymDeArrowPumpScheduled = NO;
// videoID -> @{ @"expires": NSNumber, @"attempts": NSNumber } for failed
// lookups (network error, unexpected status, bad JSON). Without this a
// failure was retried on every scan/cell reuse; now it backs off
// exponentially (1 min doubling, capped at 30 min) in memory only.
static NSMutableDictionary<NSString *, NSDictionary *> *ymDeArrowFailures = nil;
// No branding requests until this time after a 429 (or 5xx); cached data and
// the original thumbnail/title are used meanwhile.
static NSTimeInterval ymDeArrowPausedUntil = 0;

// Marks which video a node is currently displaying so late results are dropped
// after cell reuse.
static const void *kYMDeArrowNodeVideoID = &kYMDeArrowNodeVideoID;

@implementation YMDeArrow

#pragma mark - Entry point

+ (void)applyToNode:(ELMImageNode *)node forURL:(NSURL *)url {
    if (!node || !url) return;
    NSString *videoID = [YMHelpers extractYouTubeVideoID:url.absoluteString];
    if (videoID.length != 11 || ![url.host isEqualToString:@"i.ytimg.com"]) return;

    // Tag the node; if it gets reused for another video, late callbacks bail out.
    objc_setAssociatedObject(node, kYMDeArrowNodeVideoID, videoID, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    UIImage *image = [ymDeArrowImages objectForKey:videoID];
    if (image) {
        [self applyImage:image toNode:node videoID:videoID];
        return;
    }

    NSDictionary *entry = [self cachedEntryForVideoID:videoID];
    if (entry) {
        NSNumber *time = entry[@"time"];
        if (time) [self loadImageForVideoID:videoID time:time.doubleValue node:node];
        if (entry[@"title"]) return;
        // Legacy entry without a title: fall through to one refetch that
        // fills it in; the thumbnail above is already handled.
    }

    [self fetchBrandingForVideoID:videoID completion:^(NSDictionary *fetched) {
        NSNumber *time = fetched[@"time"];
        // Skip reloading the frame a legacy entry already provided.
        if (time && ![time isEqual:entry[@"time"]]) {
            [self loadImageForVideoID:videoID time:time.doubleValue node:node];
        }
    }];
}

// Trusted DeArrow title for the video, or nil to keep the shown title.
// Completion may run on any queue (synchronously on a cache hit).
+ (void)titleForVideoID:(NSString *)videoID completion:(void (^)(NSString *title))completion {
    NSDictionary *entry = [self cachedEntryForVideoID:videoID];
    if (entry[@"title"]) {
        NSString *title = entry[@"title"];
        if (completion) completion(title.length ? title : nil);
        return;
    }
    [self fetchBrandingForVideoID:videoID completion:^(NSDictionary *fetched) {
        NSString *title = fetched[@"title"];
        if (completion) completion(title.length ? title : nil);
    }];
}

#pragma mark - Cache

+ (NSString *)cachePath {
    // Not NSCachesDirectory: Cache.x wipes it at launch when AutoClearCache is on.
    NSString *appSupport = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    NSString *dir = [appSupport stringByAppendingPathComponent:@"YouMod"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir stringByAppendingPathComponent:@"DeArrowCache.plist"];
}

+ (void)loadCacheIfNeeded {
    @synchronized (ymDeArrowCache) {
        if (ymDeArrowCacheLoaded) return;
        ymDeArrowCacheLoaded = YES;
        NSDictionary *disk = [NSDictionary dictionaryWithContentsOfFile:[self cachePath]];
        NSTimeInterval now = NSDate.date.timeIntervalSince1970;
        for (NSString *key in disk) {
            NSDictionary *entry = disk[key];
            if ([entry isKindOfClass:[NSDictionary class]] && [entry[@"expires"] doubleValue] > now) {
                ymDeArrowCache[key] = entry;
            }
        }
    }
}

+ (void)scheduleCacheSave {
    static BOOL pending = NO;
    @synchronized (ymDeArrowCache) {
        if (pending) return;
        pending = YES;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSDictionary *snapshot;
        @synchronized (ymDeArrowCache) {
            snapshot = [ymDeArrowCache copy];
            pending = NO;
        }
        [snapshot writeToFile:[self cachePath] atomically:YES];
    });
}

+ (NSDictionary *)cachedEntryForVideoID:(NSString *)videoID {
    [self loadCacheIfNeeded];
    @synchronized (ymDeArrowCache) {
        NSDictionary *entry = ymDeArrowCache[videoID];
        if (entry && [entry[@"expires"] doubleValue] > NSDate.date.timeIntervalSince1970) return entry;
        if (entry) [ymDeArrowCache removeObjectForKey:videoID];
    }
    return nil;
}

#pragma mark - Branding lookup

// Returns the frame time (seconds) for the video, or nil to keep YouTube's thumbnail.
+ (NSNumber *)pickTimeFromBranding:(NSDictionary *)json {
    // API returns thumbnails in quality order; a submission is only trusted when
    // locked = true or votes >= 0. Entries marked original = true are "the original
    // is fine" votes, not replacements, so they are skipped.
    NSArray *thumbnails = [json[@"thumbnails"] isKindOfClass:[NSArray class]] ? json[@"thumbnails"] : nil;
    for (NSDictionary *thumb in thumbnails) {
        if (![thumb isKindOfClass:[NSDictionary class]]) continue;
        if (![thumb[@"locked"] boolValue] && [thumb[@"votes"] integerValue] < 0) continue;
        if ([thumb[@"original"] boolValue]) continue;
        NSNumber *timestamp = thumb[@"timestamp"];
        if ([timestamp isKindOfClass:[NSNumber class]]) return timestamp;
    }
    // No usable submission: fall back to a server-picked random-time screenshot.
    // randomTime (0..1) must be multiplied by the duration; unusable when unknown.
    NSNumber *duration = json[@"videoDuration"];
    NSNumber *randomTime = json[@"randomTime"];
    if ([duration isKindOfClass:[NSNumber class]] && [randomTime isKindOfClass:[NSNumber class]] && duration.doubleValue > 0) {
        return @(randomTime.doubleValue * duration.doubleValue);
    }
    return nil;
}

// Returns the trusted community title, or nil to keep the shown title.
// Same trust rule as thumbnails: locked = true or votes >= 0, and
// original = true entries are "the original is fine" votes, not replacements.
+ (NSString *)pickTitleFromBranding:(NSDictionary *)json {
    NSArray *titles = [json[@"titles"] isKindOfClass:[NSArray class]] ? json[@"titles"] : nil;
    for (NSDictionary *candidate in titles) {
        if (![candidate isKindOfClass:[NSDictionary class]]) continue;
        if (![candidate[@"locked"] boolValue] && [candidate[@"votes"] integerValue] < 0) continue;
        if ([candidate[@"original"] boolValue]) continue;
        NSString *title = candidate[@"title"];
        if (![title isKindOfClass:[NSString class]]) continue;
        // Submitters mark words whose casing must be kept with a leading ">"
        // (">iPhone"); that marker is formatting, not part of the title.
        static NSRegularExpression *keepCase;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            keepCase = [NSRegularExpression regularExpressionWithPattern:@"(^|[\\s(\\[\"'])>(?=\\S)" options:0 error:nil];
        });
        title = [keepCase stringByReplacingMatchesInString:title options:0 range:NSMakeRange(0, title.length) withTemplate:@"$1"];
        title = [title stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (title.length && title.length <= 300) return title;
    }
    return nil;
}

// One branding request per video at a time, shared by the thumbnail and
// title paths; concurrent callers queue on the in-flight request. Distinct
// videos queue behind kYMDeArrowMaxConcurrent running requests, and a
// recently failed video is answered nil from the failure cache instead of
// being re-asked on every scan.
+ (void)fetchBrandingForVideoID:(NSString *)videoID completion:(void (^)(NSDictionary *entry))completion {
    BOOL bail = NO;
    @synchronized (ymDeArrowCache) {
        NSTimeInterval now = NSDate.date.timeIntervalSince1970;
        bail = now < ymDeArrowPausedUntil || [ymDeArrowFailures[videoID][@"expires"] doubleValue] > now;
        if (!bail) {
            NSMutableArray *waiting = ymDeArrowInFlight[videoID];
            if (waiting) {
                if (completion) [waiting addObject:[completion copy]];
                return;
            }
            ymDeArrowInFlight[videoID] = completion ? [NSMutableArray arrayWithObject:[completion copy]] : [NSMutableArray array];
            [ymDeArrowQueue addObject:videoID];
        }
    }
    if (bail) {
        if (completion) completion(nil);
        return;
    }
    [self pumpBrandingQueue];
}

+ (void)pumpBrandingQueue {
    NSMutableArray<NSString *> *toStart = [NSMutableArray array];
    NSTimeInterval pauseLeft = 0;
    @synchronized (ymDeArrowCache) {
        // Queued videos wait out a 429/5xx pause too, not just new asks.
        pauseLeft = ymDeArrowPausedUntil - NSDate.date.timeIntervalSince1970;
        if (pauseLeft > 0 && ymDeArrowQueue.count) {
            if (!ymDeArrowPumpScheduled) {
                ymDeArrowPumpScheduled = YES;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(pauseLeft * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    @synchronized (ymDeArrowCache) { ymDeArrowPumpScheduled = NO; }
                    [self pumpBrandingQueue];
                });
            }
            return;
        }
        while (ymDeArrowActive < kYMDeArrowMaxConcurrent && ymDeArrowQueue.count) {
            ymDeArrowActive++;
            [toStart addObject:ymDeArrowQueue.firstObject];
            [ymDeArrowQueue removeObjectAtIndex:0];
        }
    }
    for (NSString *videoID in toStart) [self startBrandingRequestForVideoID:videoID];
}

+ (void)recordFailureForVideoID:(NSString *)videoID retryAfter:(NSTimeInterval)retryAfter {
    @synchronized (ymDeArrowCache) {
        NSUInteger attempts = [ymDeArrowFailures[videoID][@"attempts"] unsignedIntegerValue] + 1;
        NSTimeInterval delay = retryAfter > 0 ? retryAfter : MIN(60 * (1 << MIN(attempts - 1, 5)), 30 * 60);
        ymDeArrowFailures[videoID] = @{ @"expires": @(NSDate.date.timeIntervalSince1970 + delay), @"attempts": @(attempts) };
    }
}

+ (void)startBrandingRequestForVideoID:(NSString *)videoID {
    NSString *urlStr = [NSString stringWithFormat:@"https://sponsor.ajay.app/api/branding?videoID=%@", videoID];
    NSURLRequest *request = [NSURLRequest requestWithURL:[NSURL URLWithString:urlStr]
                                              cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                          timeoutInterval:15];
    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSDictionary *entry = nil;
        NSTimeInterval retryAfter = 0;
        NSTimeInterval now = NSDate.date.timeIntervalSince1970;
        if (!error) {
            NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
            if (http.statusCode == 200 && data.length) {
                NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                if ([json isKindOfClass:[NSDictionary class]]) {
                    NSNumber *time = [self pickTimeFromBranding:json];
                    NSString *title = [self pickTitleFromBranding:json];
                    NSMutableDictionary *picked = [NSMutableDictionary dictionary];
                    if (time) picked[@"time"] = time;
                    picked[@"title"] = title ?: @"";
                    // Negative result: shorter TTL so new submissions get picked up.
                    picked[@"expires"] = @(now + ((time || title) ? 7 * 24 * 3600 : 24 * 3600));
                    entry = picked;
                }
            } else if (http.statusCode == 404) {
                // No branding exists for this video at all.
                entry = @{ @"title": @"", @"expires": @(now + 24 * 3600) };
            } else if (http.statusCode == 429 || http.statusCode >= 500) {
                // Back off instead of retrying into the limit, globally and
                // for this video (failure cache below).
                retryAfter = http.statusCode == 429 ? 60 : 30;
                NSString *header = http.allHeaderFields[@"Retry-After"];
                if ([header isKindOfClass:[NSString class]] && header.doubleValue > 0) {
                    retryAfter = MIN(header.doubleValue, 600);
                }
                @synchronized (ymDeArrowCache) {
                    ymDeArrowPausedUntil = MAX(ymDeArrowPausedUntil, now + retryAfter);
                }
            }
        }
        // Any failure (network, unexpected status, unparsable 200) is cached
        // with backoff so scans/cell reuse do not re-ask immediately.
        if (!entry) [self recordFailureForVideoID:videoID retryAfter:retryAfter];
        dispatch_async(dispatch_get_main_queue(), ^{
            NSArray *waiting;
            @synchronized (ymDeArrowCache) {
                if (entry) {
                    ymDeArrowCache[videoID] = entry;
                    [ymDeArrowFailures removeObjectForKey:videoID];
                }
                waiting = ymDeArrowInFlight[videoID];
                [ymDeArrowInFlight removeObjectForKey:videoID];
                if (ymDeArrowActive > 0) ymDeArrowActive--;
            }
            if (entry) [self scheduleCacheSave];
            for (void (^waiter)(NSDictionary *) in waiting) waiter(entry);
            [self pumpBrandingQueue];
        });
    }];
    [task resume];
}

#pragma mark - Frame image

+ (void)loadImageForVideoID:(NSString *)videoID time:(double)time node:(ELMImageNode *)node {
    NSURLComponents *url = [NSURLComponents componentsWithString:@"https://dearrow-thumb.ajay.app/api/v1/getThumbnail"];
    url.queryItems = @[
        [NSURLQueryItem queryItemWithName:@"videoID" value:videoID],
        [NSURLQueryItem queryItemWithName:@"time" value:[NSString stringWithFormat:@"%.3f", time]],
    ];
    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithURL:url.URL completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        UIImage *image = nil;
        if (!error && data.length > 0 && ((NSHTTPURLResponse *)response).statusCode == 200) {
            image = [UIImage imageWithData:data];
        }
        if (!image) return;
        [ymDeArrowImages setObject:image forKey:videoID];
        [self applyImage:image toNode:node videoID:videoID];
    }];
    [task resume];
}

+ (void)applyImage:(UIImage *)image toNode:(ELMImageNode *)node videoID:(NSString *)videoID {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSString *expected = objc_getAssociatedObject(node, kYMDeArrowNodeVideoID);
        if (![expected isEqualToString:videoID]) return;
        [node setImage:image];
        // %orig's own download may land after us and overwrite the frame; assert once more.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            NSString *current = objc_getAssociatedObject(node, kYMDeArrowNodeVideoID);
            if ([current isEqualToString:videoID]) [node setImage:image];
        });
    });
}

@end

#pragma mark - ELMImageNode Hooks

%hook ELMImageNode

- (id)downloadImageWithURL:(NSURL *)URL shouldRetry:(BOOL)retry callbackQueue:(id)queue downloadProgress:(id)progress completion:(id)completion {
    if (IS_ENABLED(DeArrowEnabled)) [YMDeArrow applyToNode:self forURL:URL];
    return %orig;
}

- (void)cachedImageWithURL:(NSURL *)URL callbackQueue:(id)queue completion:(id)completion {
    if (IS_ENABLED(DeArrowEnabled)) [YMDeArrow applyToNode:self forURL:URL];
    %orig;
}

%end

%ctor {
    ymDeArrowCache = [NSMutableDictionary dictionary];
    ymDeArrowInFlight = [NSMutableDictionary dictionary];
    ymDeArrowQueue = [NSMutableArray array];
    ymDeArrowFailures = [NSMutableDictionary dictionary];
    // No countLimit: NSCache still evicts automatically under memory pressure.
    ymDeArrowImages = [NSCache new];
}