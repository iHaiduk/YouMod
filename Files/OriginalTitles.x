#import "Headers.h"

@interface ASTextNode : NSObject
@property (nonatomic, copy) NSAttributedString *attributedText;
- (id)supernode;
- (void)invalidateCalculatedLayout;
- (void)setNeedsLayout;
@end

@interface YMOriginalTitles : NSObject
+ (void)scanResponse:(NSData *)data;
+ (void)addCandidates:(NSDictionary<NSString *, NSSet<NSString *> *> *)found;
+ (void)applyDeArrowTitle:(NSString *)title forVideoID:(NSString *)videoID;
+ (void)dropChannelDeArrowMappingsForVideoID:(NSString *)videoID;
+ (NSString *)dropDeArrowMappingLockedForShown:(NSString *)shown;
+ (void)refreshNodesForShown:(NSString *)shown replacedBy:(NSString *)replaced;
+ (NSAttributedString *)replacementFor:(NSAttributedString *)text node:(id)node;
@end

// DeArrow titles (DeArrow.x); declared here so Headers.h stays untouched.
// The branding request/cache is shared with DeArrow thumbnails.
@interface YMDeArrow (YMDeArrowTitles)
+ (void)titleForVideoID:(NSString *)videoID completion:(void (^)(NSString *title))completion;
@end

#pragma mark - Response scanning

static BOOL ymIsVideoIDByte(uint8_t c) {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-';
}

static void ymCollectVideoIDs(const uint8_t *b, size_t len, NSMutableSet<NSString *> *ids) {
    static const char *const markers[] = {"/vi/", "/vi_webp/", "shorts-shelf-item-"};
    for (size_t m = 0; m < 3; m++) {
        size_t markerLen = strlen(markers[m]);
        const uint8_t *p = b, *end = b + len;
        while ((p = memmem(p, end - p, markers[m], markerLen))) {
            p += markerLen;
            if (end - p < 11) break;
            size_t n = 0;
            while (n < 11 && ymIsVideoIDByte(p[n])) n++;
            if (n != 11 || (end - p > 11 && ymIsVideoIDByte(p[11]))) continue;
            [ids addObject:[[NSString alloc] initWithBytes:p length:11 encoding:NSASCIIStringEncoding]];
        }
    }
}

static BOOL ymReadVarint(const uint8_t *b, size_t *i, size_t end, uint64_t *out) {
    uint64_t v = 0;
    for (int shift = 0; *i < end && shift < 64; shift += 7) {
        uint8_t c = b[(*i)++];
        v |= (uint64_t)(c & 0x7f) << shift;
        if (!(c & 0x80)) { *out = v; return YES; }
    }
    return NO;
}

static NSArray<NSValue *> *ymSubmessages(const uint8_t *b, size_t start, size_t end) {
    NSMutableArray<NSValue *> *out = [NSMutableArray array];
    size_t i = start;
    while (i < end) {
        uint64_t tag, v;
        if (!ymReadVarint(b, &i, end, &tag) || tag >> 3 == 0) return nil;
        switch (tag & 7) {
            case 0: if (!ymReadVarint(b, &i, end, &v)) return nil; break;
            case 1: i += 8; break;
            case 5: i += 4; break;
            case 2:
                if (!ymReadVarint(b, &i, end, &v) || v > end - i) return nil;
                [out addObject:[NSValue valueWithRange:NSMakeRange(i, v)]];
                i += v;
                break;
            default: return nil;
        }
        if (i > end) return nil;
    }
    return out;
}

// An element doesn't say which of its strings is the title, but its accessibility label starts with it: "Title, 12 million views, 15 years ago".
static NSSet<NSString *> *ymTitleCandidates(NSArray<NSString *> *texts) {
    static NSRegularExpression *separator;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        separator = [NSRegularExpression regularExpressionWithPattern:@", | [-–—] |\\s*\\n" options:0 error:nil];
    });
    NSSet<NSString *> *all = [NSSet setWithArray:texts];
    NSMutableSet<NSString *> *out = [NSMutableSet set];
    NSCharacterSet *space = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    for (NSString *label in all) {
        [separator enumerateMatchesInString:label options:0 range:NSMakeRange(0, label.length) usingBlock:^(NSTextCheckingResult *match, NSMatchingFlags flags, BOOL *stop) {
            if (match.range.location > 300) { *stop = YES; return; }
            NSString *prefix = [[label substringToIndex:match.range.location] stringByTrimmingCharactersInSet:space];
            if (prefix.length < 3 || ![all containsObject:prefix]) return;
            if ([prefix rangeOfCharacterFromSet:NSCharacterSet.letterCharacterSet].location == NSNotFound) return;
            if (prefix.length < 20 && [NSCharacterSet.decimalDigitCharacterSet characterIsMember:[prefix characterAtIndex:0]]) return;
            if (prefix.length < 25 && [prefix rangeOfCharacterFromSet:space].location == NSNotFound) return;
            [out addObject:prefix];
        }];
    }
    return out;
}

// The watch page and player overlay titles have no video ID or label, so the general scan misses them.
static void ymCollectOpenedTitle(NSArray<NSString *> *texts, NSMutableSet<NSString *> *opened) {
    if (texts.count > 16) return;
    BOOL isTitleElement = NO;
    NSString *title = nil;
    for (NSString *text in texts) {
        NSRange bar = [text rangeOfString:@"|"];
        BOOL identifier = bar.location != NSNotFound && [text rangeOfCharacterFromSet:NSCharacterSet.whitespaceCharacterSet].location == NSNotFound;
        if (identifier) {
            if ([text containsString:@"video_title_header.e"] || [text containsString:@"player_overlay_video_heading.e"]) isTitleElement = YES;
        } else if (!title) {
            title = text;
        }
    }
    if (isTitleElement && title.length) [opened addObject:title];
}

static void ymWalk(const uint8_t *b, size_t start, size_t end, int depth,
                   NSMutableSet<NSString *> *ids, NSMutableArray<NSString *> *texts,
                   NSMutableDictionary<NSString *, NSMutableSet<NSString *> *> *found,
                   NSMutableSet<NSString *> *opened) {
    size_t len = end - start;
    if (len == 0) return;

    BOOL printable = YES;
    for (size_t i = start; i < end; i++) {
        if (b[i] < 0x20 && b[i] != '\n' && b[i] != '\t') { printable = NO; break; }
    }
    NSString *text = printable ? [[NSString alloc] initWithBytes:b + start length:len encoding:NSUTF8StringEncoding] : nil;
    NSArray<NSValue *> *children = ((!text || b[start] == '\n') && depth < 48) ? ymSubmessages(b, start, end) : nil;
    if (children.count) text = nil;
    if (!children.count) {
        ymCollectVideoIDs(b + start, len, ids);
        if (text.length && text.length < 1000) {
            [texts addObject:[text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]];
        }
        return;
    }

    NSMutableArray<NSMutableSet<NSString *> *> *childIDs = [NSMutableArray array];
    NSMutableArray<NSMutableArray<NSString *> *> *childTexts = [NSMutableArray array];
    for (NSValue *value in children) {
        NSRange range = value.rangeValue;
        NSMutableSet<NSString *> *cIDs = [NSMutableSet set];
        NSMutableArray<NSString *> *cTexts = [NSMutableArray array];
        ymWalk(b, range.location, NSMaxRange(range), depth + 1, cIDs, cTexts, found, opened);
        [childIDs addObject:cIDs];
        [childTexts addObject:cTexts];
        [ids unionSet:cIDs];
        [texts addObjectsFromArray:cTexts];
    }

    ymCollectOpenedTitle(texts, opened);

    void (^emit)(NSSet<NSString *> *, NSArray<NSString *> *) = ^(NSSet<NSString *> *one, NSArray<NSString *> *its) {
        NSSet<NSString *> *candidates = ymTitleCandidates(its);
        if (!candidates.count) return;
        NSString *videoID = one.anyObject;
        if (!found[videoID]) found[videoID] = [NSMutableSet set];
        [found[videoID] unionSet:candidates];
    };
    if (ids.count > 1) {
        for (NSUInteger i = 0; i < childIDs.count; i++) {
            if (childIDs[i].count == 1) emit(childIDs[i], childTexts[i]);
        }
    } else if (ids.count == 1 && depth == 0) {
        emit(ids, texts);
    }
}

// Nothing marks which video was opened, but it is mentioned far more than any related one.
static NSString *ymDominantVideoID(NSData *data, NSSet<NSString *> *ids) {
    NSString *best = nil;
    NSUInteger bestCount = 0;
    for (NSString *videoID in ids) {
        const uint8_t *p = data.bytes, *end = p + data.length;
        NSUInteger count = 0;
        while ((p = memmem(p, end - p, videoID.UTF8String, 11))) {
            count++;
            p += 11;
        }
        if (count > bestCount) {
            bestCount = count;
            best = videoID;
        }
    }
    return best;
}

#pragma mark - Titles

static dispatch_queue_t ymQueue;
// All dictionaries/sets below are guarded by @synchronized (ymTranslations).
static NSMutableDictionary<NSString *, NSString *> *ymTranslations;
static NSMutableSet<NSString *> *ymAmbiguous;
// Shown title -> trusted DeArrow title (DeArrow.x), with the same ambiguity
// rule as ymTranslations: one shown string mapping to two different
// replacements is dropped rather than guessed.
static NSMutableDictionary<NSString *, NSString *> *ymDeArrowTitles;
static NSMutableSet<NSString *> *ymDeArrowAmbiguous;
// Session dedup for branding asks: a video with a known DeArrow title is
// never re-asked (new candidates are mapped from ymDeArrowTitleByVideo),
// and a video with no title yet is re-asked at most once per
// kYMDeArrowReaskInterval, so rescanning a feed cannot storm sponsor.ajay.
// The re-ask is usually a DeArrow.x cache/failure-cache hit anyway; it only
// reaches the network after those TTLs expire.
static const NSTimeInterval kYMDeArrowReaskInterval = 10 * 60;
static NSMutableDictionary<NSString *, NSString *> *ymDeArrowTitleByVideo;
static NSMutableDictionary<NSString *, NSNumber *> *ymDeArrowAskedAt;
// Shown candidate -> the one videoID it was seen for, or @"" once seen for a
// second video. A string naming several videos is a channel name or generic
// label, not a title, and must never be replaced.
static NSMutableDictionary<NSString *, NSString *> *ymCandidateOwner;
static NSMutableDictionary<NSString *, NSMutableSet<NSString *> *> *ymCandidates;
static NSMutableDictionary<NSString *, NSArray<NSString *> *> *ymOriginals;
static NSMutableSet<NSString *> *ymRequested;
static NSMapTable<id, NSString *> *ymNodes;
static NSTimeInterval ymPausedUntil;

@implementation YMOriginalTitles

+ (NSString *)cachePath {
    NSString *appSupport = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    NSString *dir = [appSupport stringByAppendingPathComponent:@"YouMod"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir stringByAppendingPathComponent:@"OriginalTitles.plist"];
}

+ (void)setUp {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSDictionary *disk = [NSDictionary dictionaryWithContentsOfFile:[self cachePath]];
        @synchronized (ymTranslations) {
            if (disk.count < 5000) [ymOriginals addEntriesFromDictionary:disk];
        }
    });
}

+ (void)scheduleSave {
    static BOOL pending = NO;
    @synchronized (ymTranslations) {
        if (pending) return;
        pending = YES;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), ymQueue, ^{
        NSDictionary *snapshot;
        @synchronized (ymTranslations) {
            snapshot = [ymOriginals copy];
            pending = NO;
        }
        [snapshot writeToFile:[self cachePath] atomically:YES];
    });
}

+ (void)scanResponse:(NSData *)data {
    dispatch_async(ymQueue, ^{
        [self setUp];
        NSMutableDictionary<NSString *, NSMutableSet<NSString *> *> *found = [NSMutableDictionary dictionary];
        NSMutableSet<NSString *> *ids = [NSMutableSet set], *opened = [NSMutableSet set];
        ymWalk(data.bytes, 0, data.length, 0, ids, [NSMutableArray array], found, opened);
        NSString *openedID = opened.count ? ymDominantVideoID(data, ids) : nil;
        if (openedID) {
            if (!found[openedID]) found[openedID] = [NSMutableSet set];
            [found[openedID] unionSet:opened];
        }
        [self addCandidates:found];
    });
}

+ (void)addCandidates:(NSDictionary<NSString *, NSSet<NSString *> *> *)found {
    dispatch_async(ymQueue, ^{
        [self setUp];
        for (NSString *videoID in found) {
            NSSet<NSString *> *incoming = found[videoID];
            NSMutableSet<NSString *> *added = [NSMutableSet set];
            // shown -> DeArrow title it was wrongly replaced with, to restore.
            NSMutableDictionary<NSString *, NSString *> *dropped = [NSMutableDictionary dictionary];
            NSString *knownTitle = nil;
            BOOL ask = NO;
            @synchronized (ymTranslations) {
                if (!ymCandidates[videoID]) ymCandidates[videoID] = [NSMutableSet set];
                [added unionSet:incoming];
                [added minusSet:ymCandidates[videoID]];
                [ymCandidates[videoID] unionSet:incoming];
                for (NSString *candidate in incoming) {
                    NSString *owner = ymCandidateOwner[candidate];
                    if (!owner) {
                        ymCandidateOwner[candidate] = videoID;
                    } else if (owner.length && ![owner isEqualToString:videoID]) {
                        // Seen for a second video: channel/generic string.
                        // Unmap it if an earlier scan already replaced it.
                        ymCandidateOwner[candidate] = @"";
                        NSString *old = [self dropDeArrowMappingLockedForShown:candidate];
                        if (old) dropped[candidate] = old;
                    }
                }
                knownTitle = ymDeArrowTitleByVideo[videoID];
                if (IS_ENABLED(DeArrowEnabled) && !knownTitle) {
                    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
                    if (now - [ymDeArrowAskedAt[videoID] doubleValue] >= kYMDeArrowReaskInterval) {
                        ymDeArrowAskedAt[videoID] = @(now);
                        ask = YES;
                    }
                }
            }
            for (NSString *shown in dropped) [self refreshNodesForShown:shown replacedBy:dropped[shown]];
            // DeArrow title from the shared branding cache/request (DeArrow.x),
            // asked once per video per session (see ymDeArrowAskedAt); late
            // candidates are mapped from the stored title without a request.
            if (IS_ENABLED(DeArrowEnabled)) {
                if (knownTitle) {
                    if (added.count) [self applyDeArrowTitle:knownTitle forVideoID:videoID];
                } else if (ask) {
                    [YMDeArrow titleForVideoID:videoID completion:^(NSString *title) {
                        if (!title) return;
                        @synchronized (ymTranslations) { ymDeArrowTitleByVideo[videoID] = title; }
                        dispatch_async(ymQueue, ^{ [self applyDeArrowTitle:title forVideoID:videoID]; });
                    }];
                }
            }
            if (!IS_ENABLED(NoTranslatedTitles)) continue;
            BOOL fetch = NO, known = NO;
            @synchronized (ymTranslations) {
                known = ymOriginals[videoID] != nil;
                if (!known && ![ymRequested containsObject:videoID] && NSDate.date.timeIntervalSince1970 >= ymPausedUntil) {
                    [ymRequested addObject:videoID];
                    fetch = YES;
                }
            }
            if (known) { [self dropChannelDeArrowMappingsForVideoID:videoID]; [self resolve:videoID]; }
            else if (fetch) [self fetch:videoID];
        }
    });
}

+ (void)fetch:(NSString *)videoID {
    static NSURLSession *session;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        config.HTTPMaximumConnectionsPerHost = 6;
        config.timeoutIntervalForRequest = 10;
        session = [NSURLSession sessionWithConfiguration:config];
    });
    NSURL *url = [NSURL URLWithString:[@"https://www.youtube.com/oembed?format=json&url=https%3A%2F%2Fwww.youtube.com%2Fwatch%3Fv%3D" stringByAppendingString:videoID]];
    [[session dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = ((NSHTTPURLResponse *)response).statusCode;
        NSDictionary *json = (!error && status == 200) ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        NSString *title = [json isKindOfClass:NSDictionary.class] ? json[@"title"] : nil;
        NSString *channel = [json isKindOfClass:NSDictionary.class] ? json[@"author_name"] : nil;
        if ([title isKindOfClass:NSString.class] && title.length && [channel isKindOfClass:NSString.class]) {
            @synchronized (ymTranslations) {
                ymOriginals[videoID] = @[title, channel];
            }
            [self scheduleSave];
            dispatch_async(ymQueue, ^{ [self dropChannelDeArrowMappingsForVideoID:videoID]; [self resolve:videoID]; });
            return;
        }
        if (error || status == 429 || status >= 500) {
            @synchronized (ymTranslations) {
                [ymRequested removeObject:videoID];
                if (status == 429 || status >= 500) ymPausedUntil = NSDate.date.timeIntervalSince1970 + 30;
            }
        }
    }] resume];
}

+ (void)resolve:(NSString *)videoID {
    NSString *shown = nil, *ambiguousShown = nil, *ambiguousOld = nil;
    @synchronized (ymTranslations) {
        NSArray<NSString *> *original = ymOriginals[videoID];
        NSSet<NSString *> *candidates = ymCandidates[videoID];
        if (!original || !candidates) return;
        NSString *title = [original[0] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if ([candidates containsObject:title]) return;
        for (NSString *candidate in candidates) {
            if ([candidate caseInsensitiveCompare:original[1]] == NSOrderedSame || [candidate hasPrefix:@"@"]) continue;
            if (candidate.length > shown.length) shown = candidate;
        }
        if (!shown || [ymAmbiguous containsObject:shown]) return;
        NSString *existing = ymTranslations[shown];
        if (existing) {
            if (![existing isEqualToString:title]) {
                // Ambiguous: drop the mapping and restore nodes already
                // showing the first original instead of leaving them wrong.
                [ymAmbiguous addObject:shown];
                [ymTranslations removeObjectForKey:shown];
                ambiguousShown = shown;
                ambiguousOld = existing;
            }
            shown = nil;
        } else {
            ymTranslations[shown] = title;
        }
    }
    if (ambiguousShown) [self refreshNodesForShown:ambiguousShown replacedBy:ambiguousOld];
    else if (shown) [self refreshNodesForShown:shown replacedBy:nil];
}

// Caller holds @synchronized (ymTranslations). Drops the DeArrow mapping
// for a shown string and bars remapping it; returns the title nodes may
// currently display so the caller can restore them outside the lock.
+ (NSString *)dropDeArrowMappingLockedForShown:(NSString *)shown {
    NSString *old = ymDeArrowTitles[shown];
    if (!old) return nil;
    [ymDeArrowAmbiguous addObject:shown];
    [ymDeArrowTitles removeObjectForKey:shown];
    return old;
}

// oembed just told us the channel name: if an earlier scan mapped it (or an
// @handle) to the DeArrow title, unmap and restore those nodes.
+ (void)dropChannelDeArrowMappingsForVideoID:(NSString *)videoID {
    NSMutableDictionary<NSString *, NSString *> *dropped = [NSMutableDictionary dictionary];
    @synchronized (ymTranslations) {
        NSArray<NSString *> *original = ymOriginals[videoID];
        if (!original) return;
        NSString *channel = original.count > 1 ? original[1] : nil;
        for (NSString *shown in ymCandidates[videoID]) {
            if (![shown hasPrefix:@"@"] &&
                !(channel.length && [shown caseInsensitiveCompare:channel] == NSOrderedSame)) continue;
            NSString *old = [self dropDeArrowMappingLockedForShown:shown];
            if (old) dropped[shown] = old;
        }
    }
    for (NSString *shown in dropped) [self refreshNodesForShown:shown replacedBy:dropped[shown]];
}

// Map the shown candidates for this video to its DeArrow title. Candidates
// are accessibility-label prefixes that also appear as standalone text, i.e.
// mostly the shown (possibly translated) title; several variants (feed vs
// watch page) can coexist and all are mapped. But a candidate can also be
// the channel name/@handle from a byline label, and replacing that
// everywhere is worse than missing a title, so channel-like candidates are
// excluded without oembed where possible, mirroring resolve::
//   - @handles, and the oembed author_name when it is already known;
//   - a string already seen as a candidate for another video (channel or
//     generic label; see ymCandidateOwner in addCandidates:);
//   - a truncated prefix of another candidate at a label separator, i.e.
//     the channel in "Channel - Title";
//   - a candidate less than half the longest candidate's length: byline
//     strings are typically far shorter than the title next to them.
// The ambiguity rule drops a shown string that would map to two different
// DeArrow titles, restoring nodes already replaced with the first one.
+ (void)applyDeArrowTitle:(NSString *)title forVideoID:(NSString *)videoID {
    NSMutableArray<NSString *> *changed = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSString *> *dropped = [NSMutableDictionary dictionary];
    @synchronized (ymTranslations) {
        NSSet<NSString *> *candidates = ymCandidates[videoID];
        NSArray<NSString *> *original = ymOriginals[videoID];
        NSString *channel = original.count > 1 ? original[1] : nil;
        NSUInteger longest = 0;
        for (NSString *candidate in candidates) longest = MAX(longest, candidate.length);
        for (NSString *shown in candidates) {
            if ([shown isEqualToString:title] || [ymDeArrowAmbiguous containsObject:shown]) continue;
            NSString *owner = ymCandidateOwner[shown];
            BOOL excluded = [shown hasPrefix:@"@"] ||
                (channel.length && [shown caseInsensitiveCompare:channel] == NSOrderedSame) ||
                (owner && ![owner isEqualToString:videoID]) ||
                shown.length * 2 < longest;
            if (!excluded) {
                for (NSString *other in candidates) {
                    if (other.length <= shown.length || ![other hasPrefix:shown]) continue;
                    NSString *rest = [other substringFromIndex:shown.length];
                    if ([rest hasPrefix:@", "] || [rest hasPrefix:@" - "] || [rest hasPrefix:@" – "] ||
                        [rest hasPrefix:@" — "] || [rest hasPrefix:@"\n"]) { excluded = YES; break; }
                }
            }
            if (excluded) {
                // Mapped by an earlier scan before this exclusion was
                // knowable (e.g. the real, longer title had not arrived):
                // unmap and restore instead of leaving it replaced.
                if ([ymDeArrowTitles[shown] isEqualToString:title]) {
                    NSString *old = [self dropDeArrowMappingLockedForShown:shown];
                    if (old) dropped[shown] = old;
                }
                continue;
            }
            NSString *existing = ymDeArrowTitles[shown];
            if (existing) {
                if (![existing isEqualToString:title]) {
                    NSString *old = [self dropDeArrowMappingLockedForShown:shown];
                    if (old) dropped[shown] = old;
                }
                continue;
            }
            ymDeArrowTitles[shown] = title;
            [changed addObject:shown];
        }
    }
    for (NSString *shown in changed) [self refreshNodesForShown:shown replacedBy:nil];
    for (NSString *shown in dropped) [self refreshNodesForShown:shown replacedBy:dropped[shown]];
}

// Re-set waiting nodes so the ASTextNode hook re-runs replacementFor: with
// the mapping that just arrived. A node may currently show the shown title
// itself or, when NoTranslatedTitles resolved first, the original title.
// With replacedBy set the mapping was just dropped (ambiguity/channel), so
// nodes displaying that replacement are restored to the shown string and
// replacementFor: re-picks whatever mapping remains.
+ (void)refreshNodesForShown:(NSString *)shown replacedBy:(NSString *)replaced {
    NSArray<id> *nodes;
    NSString *original;
    @synchronized (ymTranslations) {
        original = ymTranslations[shown];
        NSMutableArray *waiting = [NSMutableArray array];
        for (id node in ymNodes) {
            if ([[ymNodes objectForKey:node] isEqualToString:shown]) [waiting addObject:node];
        }
        nodes = waiting;
    }
    if (!nodes.count) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        for (ASTextNode *node in nodes) {
            NSAttributedString *current = node.attributedText;
            if (!current.length) continue;
            if (![current.string isEqualToString:shown] && ![current.string isEqualToString:original] &&
                ![current.string isEqualToString:replaced]) continue;
            // Re-setting the shown string (not the original currently on
            // screen) lets replacementFor: pick by priority again.
            node.attributedText = [current.string isEqualToString:shown]
                ? current
                : [[NSAttributedString alloc] initWithString:shown attributes:[current attributesAtIndex:0 effectiveRange:NULL]];
            for (id n = node; n; n = [n supernode]) {
                [n invalidateCalculatedLayout];
                [n setNeedsLayout];
            }
        }
    });
}

// Priority when both features are on: DeArrow title over the original
// (untranslated) title over the shown title. Each mapping only applies
// while its own toggle is on, so turning DeArrowEnabled off restores the
// original/shown title on the next text set.
+ (NSAttributedString *)replacementFor:(NSAttributedString *)text node:(id)node {
    NSString *string = text.string;
    if (string.length < 3 || string.length > 300) return text;
    @synchronized (ymTranslations) {
        BOOL deArrow = IS_ENABLED(DeArrowEnabled);
        NSString *replacement = deArrow ? ymDeArrowTitles[string] : nil;
        if (!replacement && IS_ENABLED(NoTranslatedTitles)) replacement = ymTranslations[string];
        if (!replacement) {
            [ymNodes setObject:[string copy] forKey:node];
            return text;
        }
        // Replaced nodes stay registered under the shown string (weak keys,
        // so reuse/death cleans up): a DeArrow title arriving later can
        // upgrade an original-title node, and a mapping dropped for
        // ambiguity/channel reasons can restore the node it replaced.
        [ymNodes setObject:[string copy] forKey:node];
        NSMutableAttributedString *replaced = [text mutableCopy];
        [replaced replaceCharactersInRange:NSMakeRange(0, string.length) withString:replacement];
        return replaced;
    }
}

@end

#pragma mark - Hooks

%group OriginalTitles

%hook GPBMessage
- (id)initWithData:(NSData *)data extensionRegistry:(id)registry error:(NSError **)error {
    // The scan maps shown titles to videoIDs, which DeArrow titles need too.
    if ((IS_ENABLED(NoTranslatedTitles) || IS_ENABLED(DeArrowEnabled)) && data.length > 2048 && [NSStringFromClass(object_getClass(self)) hasSuffix:@"Response"]) {
        [YMOriginalTitles scanResponse:[data copy]];
    }
    return %orig;
}
%end

%hook ASTextNode
- (void)setAttributedText:(NSAttributedString *)text {
    %orig(text && (IS_ENABLED(NoTranslatedTitles) || IS_ENABLED(DeArrowEnabled)) ? [YMOriginalTitles replacementFor:text node:self] : text);
}
%end

%end

%ctor {
    ymQueue = dispatch_queue_create("youmod.originaltitles", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    ymTranslations = [NSMutableDictionary dictionary];
    ymAmbiguous = [NSMutableSet set];
    ymDeArrowTitles = [NSMutableDictionary dictionary];
    ymDeArrowAmbiguous = [NSMutableSet set];
    ymDeArrowTitleByVideo = [NSMutableDictionary dictionary];
    ymDeArrowAskedAt = [NSMutableDictionary dictionary];
    ymCandidateOwner = [NSMutableDictionary dictionary];
    ymCandidates = [NSMutableDictionary dictionary];
    ymOriginals = [NSMutableDictionary dictionary];
    ymRequested = [NSMutableSet set];
    ymNodes = [NSMapTable weakToStrongObjectsMapTable];
    %init(OriginalTitles);
}
