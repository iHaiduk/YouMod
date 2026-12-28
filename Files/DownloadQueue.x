// Download queue: runs saved downloads one after another. Each job resolves its
// own player response (PlayerResolver.x), so videos don't have to be playing.

#import "Headers.h"

// YMDownload.x: dual-caption plan against a known track list, and
// sidecar cleanup for the duplicate-replace path below.
extern NSArray<YMCaptionTrack *> *YMDownloadCaptionPlanWithAvailableTracks(
    NSArray<YMCaptionTrack *> *selected, NSArray<YMCaptionTrack *> *availableTracks);
extern void YMDeleteSidecarCaptionsForVideoURL(NSURL *videoURL);

static NSString *YMQLoc(NSString *key, NSString *fallback) {
    NSString *s = LOC(key);
    return (s.length == 0 || [s isEqualToString:key]) ? fallback : s;
}

#pragma mark - Storage

static NSString *YMFormatBytes(unsigned long long bytes) {
    NSByteCountFormatter *formatter = [NSByteCountFormatter new];
    formatter.countStyle = NSByteCountFormatterCountStyleFile;
    return [formatter stringFromByteCount:(long long)bytes];
}

// 0 = unknown (the check then never blocks a download).
static unsigned long long YMFreeBytes(void) {
    NSNumber *free = nil;
    [YouModDownloadsDirectoryURL() getResourceValue:&free
                                             forKey:NSURLVolumeAvailableCapacityForImportantUsageKey error:nil];
    return free ? free.unsignedLongLongValue : 0;
}

NSString *YMDownloadStorageSummary(void) {
    // Settings rebuilds its rows often; a directory scan each time is waste.
    static NSString *cached; static NSTimeInterval cachedAt;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (cached && now - cachedAt < 10) return cached;
    unsigned long long library = 0;
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSURL *url in [fm contentsOfDirectoryAtURL:YouModDownloadsDirectoryURL()
                         includingPropertiesForKeys:@[NSURLFileSizeKey, NSURLIsRegularFileKey]
                                            options:NSDirectoryEnumerationSkipsHiddenFiles error:nil]) {
        NSNumber *isFile = nil, *size = nil;
        [url getResourceValue:&isFile forKey:NSURLIsRegularFileKey error:nil];
        if (!isFile.boolValue) continue;
        [url getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
        library += size.unsignedLongLongValue;
    }
    NSString *format = YMQLoc(@"DOWNLOAD_STORAGE_SUMMARY", @"Downloads: %@ · Free: %@");
    unsigned long long free = YMFreeBytes();
    cached = [NSString stringWithFormat:format, YMFormatBytes(library),
              free ? YMFormatBytes(free) : YMQLoc(@"DOWNLOAD_STORAGE_UNKNOWN", @"unknown")];
    cachedAt = now;
    return cached;
}

// Estimated bytes of the chosen tracks, 0 when any track's size is unknown.
static unsigned long long YMEstimatedBytes(YMFormat *video, NSArray<YMFormat *> *audios) {
    unsigned long long total = 0;
    NSMutableArray<YMFormat *> *tracks = [NSMutableArray arrayWithArray:audios];
    if (video) [tracks addObject:video];
    for (YMFormat *f in tracks) {
        if (f.contentLength > 0) total += (unsigned long long)f.contentLength;
        else if (f.bitrate > 0 && f.durationMs > 0) total += (unsigned long long)f.bitrate * f.durationMs / 8000;
        else return 0;
    }
    return total;
}

NSString * const YMDownloadQueueChangedNotification = @"YMDownloadQueueChanged";
static NSString * const kYMQueueChanged = @"YMDownloadQueueChanged";
static NSString * const kYMQueuePrefKey = @"YMDownloadQueueLastPreference";
// Unfinished jobs survive an app restart (kill, crash, update): they are
// serialized here and restored as queued on the next launch. The SABR
// capture is not persisted — the resolver re-resolves each job anyway.
static NSString * const kYMQueuePersistKey = @"YMDownloadQueuePersistedJobs";
// A failed download is restarted from the beginning this many times before the row shows the error.
static const int kYMQueueAutoRetries = 2;

typedef NS_ENUM(NSInteger, YMQueueState) { YMQueueStateQueued, YMQueueStateRunning, YMQueueStateDone, YMQueueStateFailed, YMQueueStateCancelled };

@interface YMQueueJob : NSObject
@property (nonatomic, copy) NSString *videoID, *title, *channel, *error;
@property (nonatomic, strong) NSURL *thumbnailURL;
@property (nonatomic, assign) YMDownloadDestination destination;
@property (nonatomic, assign) BOOL isShorts;
@property (nonatomic, copy) NSDictionary *preference;   // height, vcodec, acodec, audioOnly
@property (nonatomic, copy) NSArray<NSString *> *audioKeys;          // "itag|xtags" of the chosen soundtracks (empty = pick by preference)
@property (nonatomic, copy) NSDictionary *capture;                     // the playing video's SABR request when queued (body, headers)
@property (nonatomic, copy) NSArray<YMCaptionTrack *> *captions;      // chosen subtitle tracks, muxed in after the download
@property (nonatomic, assign) YMQueueState state;
@property (nonatomic, assign) float progress;
@property (nonatomic, assign) int autoRetries;          // automatic restarts used after a failed download
@property (nonatomic, copy) NSString *stage;            // "Preparing…" / "Downloading"
@property (nonatomic, assign) BOOL wifiBypass;   // user tapped "Download now" while waiting for Wi-Fi
@property (nonatomic, copy) NSString *libraryPlaylistID;   // playlist-download batch: library playlist to file into
@property (nonatomic, copy) NSString *batchID;             // playlist-download batch for the final summary
@end
@implementation YMQueueJob @end

#pragma mark - Preference

NSDictionary *YMDownloadQueuePreference(YMFormat *video, YMFormat *audio, BOOL audioOnly) {
    NSDictionary *pref = @{@"height": @(video.height), @"vcodec": video.codec ?: @"", @"acodec": audio.codec ?: @"", @"audioOnly": @(audioOnly)};
    [[NSUserDefaults standardUserDefaults] setObject:pref forKey:kYMQueuePrefKey];
    return pref;
}

// Jobs added without the sheet follow the format mode at maximum height
// within it; a stale saved preference must not resurrect MKV codecs in
// compatible mode (or cap height below what the mode offers).
static NSDictionary *YMDefaultPreference(void) {
    if (INTFORVAL(DownloadFormatMode) == 1) {
        return @{@"height": @4320, @"vcodec": @"av01", @"acodec": @"opus", @"audioOnly": @NO};
    }
    return @{@"height": @4320, @"vcodec": @"avc1", @"acodec": @"mp4a", @"audioOnly": @NO};
}

// Best video for the preference: same codec (else any), tallest not above the
// wanted height (else the smallest above it).
static YMFormat *YMPickVideo(NSArray<YMFormat *> *formats, NSDictionary *pref) {
    NSString *codec = pref[@"vcodec"];
    int want = [(NSNumber *)pref[@"height"] intValue] ?: 1080;
    NSArray<YMFormat *> *rows = codec.length ? YMVideoFormatsForCodec(formats, codec) : @[];
    if (rows.count == 0) {
        NSString *any = YMVideoCodecsInFormats(formats).firstObject;
        rows = any ? YMVideoFormatsForCodec(formats, any) : @[];
    }
    YMFormat *best = nil;   // rows are sorted tallest first
    for (YMFormat *f in rows) if (f.height <= want) { best = f; break; }
    return best ?: rows.lastObject;
}

// A format the server stops sending (VP9/AV1 it will not serve this
// client, an enhanced-bitrate rung, ...) stalls every retry identically.
// Step the job's preference down to a format that downloads: first the
// compatible H.264+AAC pair at the same height, then lower H.264 rungs.
// Returns NO when already at the lowest rung. The new format honestly
// restarts its tracks; the stalled pair's partials are dropped.
static BOOL YMDowngradePreferenceForStall(YMQueueJob *job) {
    NSMutableDictionary *pref = [job.preference mutableCopy] ?: [NSMutableDictionary dictionary];
    BOOL audioOnly = [pref[@"audioOnly"] boolValue];
    BOOL changed = NO;
    // The stall may be the soundtrack, not the video: switch audio to
    // AAC too. Pinned soundtracks keep their language — startJob remaps
    // each key to the mp4a variant of the same audio track.
    if (![pref[@"acodec"] isEqualToString:@"mp4a"]) { pref[@"acodec"] = @"mp4a"; changed = YES; }
    if (!audioOnly) {
        // Height ladder of real rungs: a 4320 cap already downloads the
        // tallest avc1 (1080), so stepping to 1080 would change nothing.
        int height = [(NSNumber *)pref[@"height"] intValue];
        int next = height > 1920 ? 720 : height > 1280 ? 1280 : height > 720 ? 720
                 : height > 480 ? 480 : height > 360 ? 360 : 0;
        if (![pref[@"vcodec"] isEqualToString:@"avc1"]) {
            pref[@"vcodec"] = @"avc1"; changed = YES;
            // Photos formats are pre-filtered to avc1/HEVC, so a stale
            // vp09/av01 preference already downloaded avc1: step height
            // in the same downgrade or the retry repeats the same itag.
            if (job.destination == YMDownloadDestinationPhotos && next) pref[@"height"] = @(next);
        } else if (next) {
            pref[@"height"] = @(next); changed = YES;
        }
    }
    if (!changed) return NO;
    job.preference = pref;
    // Partials are keyed by the itag pair, so the new format cannot
    // resume them; drop the stalled pair instead of orphaning gigabytes.
    [YMSABR clearPartialsForVideoID:job.videoID];
    [YMPlayerResolver appendLog:[NSString stringWithFormat:
        @"queue: %@ stalled, switching format preference to %@", job.videoID, pref]];
    return YES;
}

static NSString *YMAudioKey(YMFormat *f) { return [NSString stringWithFormat:@"%d|%@", f.itag, f.xtags ?: @""]; }

static YMFormat *YMPickAudio(NSArray<YMFormat *> *formats, NSDictionary *pref) {
    NSString *codec = pref[@"acodec"];
    NSArray<YMFormat *> *tracks = codec.length ? YMAudioTracksForCodec(formats, codec) : @[];
    if (tracks.count == 0) tracks = YMAudioTracksInFormats(formats);
    return tracks.firstObject;   // original soundtrack sorts first
}

static NSURL *YMBestThumbnail(id playerData) {
    id details = nil; @try { details = [playerData valueForKey:@"videoDetails"]; } @catch (id ex) {}
    NSArray *thumbs = nil; @try { thumbs = [[details valueForKey:@"thumbnail"] valueForKey:@"thumbnailsArray"]; } @catch (id ex) {}
    NSString *best = nil; NSUInteger maxPx = 0;
    for (id t in thumbs) {
        NSUInteger px = 0; NSString *u = nil;
        @try { px = (NSUInteger)[[t valueForKey:@"width"] unsignedIntegerValue] * (NSUInteger)[[t valueForKey:@"height"] unsignedIntegerValue]; u = [t valueForKey:@"URL"]; } @catch (id ex) {}
        if (u && px >= maxPx) { maxPx = px; best = u; }
    }
    return best ? [NSURL URLWithString:best] : nil;
}

// Caption tracks of a resolved player response, same renderer chain
// YMCaptionTracksFromPlayer reads off the playing video. Lets a queued
// or playlist job plan its dual-caption sidecars at start time, when
// the playing video is some other video. Empty on any shape mismatch:
// the plan then falls back to the sheet-selected tracks only.
static NSArray<YMCaptionTrack *> *YMCaptionTracksFromResponse(id response) {
    NSMutableArray<YMCaptionTrack *> *out = [NSMutableArray array];
    @try {
        id playerData = [response respondsToSelector:@selector(playerData)] ? [response playerData] : response;
        id tracklist = [[[playerData valueForKey:@"captions"] valueForKey:@"playerCaptionsTracklistRenderer"] valueForKey:@"captionTracksArray"];
        for (id track in tracklist) {
            NSString *baseURL = [track valueForKey:@"baseURL"];
            if (![baseURL isKindOfClass:[NSString class]] || baseURL.length == 0) continue;
            YMCaptionTrack *t = [YMCaptionTrack new];
            t.languageCode = [track valueForKey:@"languageCode"];
            id name = [track valueForKey:@"name"];
            // dropdownOptionTitle exists on 20.x only; 19.x would throw.
            NSString *title = [name respondsToSelector:@selector(dropdownOptionTitle)]
                ? [name dropdownOptionTitle] : [name stringWithFormattingRemoved];
            t.name = title ?: t.languageCode;
            t.vttURL = [baseURL stringByAppendingString:@"&fmt=vtt"];
            [out addObject:t];
        }
    } @catch (id ex) {}
    return out;
}

#pragma mark - Playlist batches

// A playlist download is a batch of ordinary queue jobs sharing a batchID
// and a library playlist. Batch state is persisted so the final summary
// survives an app restart along with the jobs.
static NSString * const kYMBatchesKey = @"YMDownloadPlaylistBatches";

static NSMutableDictionary *YMBatches(void) {
    NSDictionary *stored = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kYMBatchesKey];
    NSMutableDictionary *batches = [NSMutableDictionary dictionary];
    for (NSString *key in stored) {
        if ([stored[key] isKindOfClass:[NSDictionary class]])
            batches[key] = [stored[key] mutableCopy];
    }
    return batches;
}

static void YMSaveBatches(NSDictionary *batches) {
    if (batches.count) [[NSUserDefaults standardUserDefaults] setObject:batches forKey:kYMBatchesKey];
    else [[NSUserDefaults standardUserDefaults] removeObjectForKey:kYMBatchesKey];
}

// Files the downloaded video into the batch's library playlist.
static void YMAssignToLibraryPlaylist(NSString *videoID, NSString *libraryPlaylistID) {
    if (!videoID.length || !libraryPlaylistID.length) return;
    NSString *tag = [NSString stringWithFormat:@"v [%@]", videoID];
    for (NSURL *url in [YMDownloadHelpers existingDownloadsForFileName:tag]) {
        NSMutableDictionary *metadata = [[YMLibraryHelpers metadataForURL:url] mutableCopy];
        // Never pull a file out of a locked (private) library playlist
        // into a public one as a side effect of a playlist download.
        NSString *currentID = [metadata[@"playlists"] firstObject];
        BOOL locked = NO;
        for (NSDictionary *playlist in [YMLibraryHelpers playlists])
            if ([playlist[@"id"] isEqualToString:currentID]) locked = [YMLibraryHelpers playlistLocked:playlist];
        if (locked) continue;
        metadata[@"playlists"] = @[libraryPlaylistID];
        [YMLibraryHelpers setMetadataForURL:url entry:metadata];
    }
}

// Terminal outcome for one batch job; shows the summary when the batch ends.
static void YMBatchJobFinished(YMQueueJob *job, BOOL success) {
    if (!job.batchID.length) return;
    NSMutableDictionary *batches = YMBatches();
    NSMutableDictionary *batch = batches[job.batchID];
    if (!batch) return;
    NSMutableArray *pending = [batch[@"pending"] mutableCopy] ?: [NSMutableArray array];
    if (![pending containsObject:job.videoID]) return;
    [pending removeObject:job.videoID];
    batch[@"pending"] = pending;
    NSString *counter = success ? @"done" : @"failed";
    batch[counter] = @([batch[counter] integerValue] + 1);
    if (pending.count > 0) { YMSaveBatches(batches); return; }
    NSString *name = batch[@"name"] ?: @"";
    NSInteger done = [batch[@"done"] integerValue];
    NSInteger failed = [batch[@"failed"] integerValue];
    NSInteger skipped = [batch[@"skipped"] integerValue];
    [batches removeObjectForKey:job.batchID];
    YMSaveBatches(batches);
    NSString *format = YMQLoc(@"PLAYLIST_DOWNLOAD_SUMMARY",
        @"%@: %ld downloaded, %ld skipped, %ld failed");
    NSString *message = [NSString stringWithFormat:format, name, (long)done, (long)skipped, (long)failed];
    if (failed > 0) YouModSendError(message); else YouModSendSuccess(message);
}

#pragma mark - Manager

@interface YMDownloadQueueManager : NSObject
@property (nonatomic, strong, readonly) NSMutableArray<YMQueueJob *> *jobs;
@property (nonatomic, assign) BOOL paused;
@property (nonatomic, strong) YMQueueJob *running;
@property (nonatomic, assign) BOOL wifiPollScheduled;
@property (nonatomic, assign) BOOL lastWaitingForWiFi;
@property (nonatomic, assign) NSInteger bulkDepth;   // playlist enqueue: one persist+notify at the end
+ (instancetype)shared;
- (BOOL)isPending:(NSString *)videoID;
- (void)addJob:(YMQueueJob *)job;
- (void)removeJob:(YMQueueJob *)job;
- (void)retryJob:(YMQueueJob *)job;
- (void)moveQueuedJob:(YMQueueJob *)job toQueuedIndex:(NSUInteger)index;
- (BOOL)waitingForWiFi;
- (void)downloadNowJob:(YMQueueJob *)job;
- (void)clearFinished;
- (void)setPaused:(BOOL)paused;
- (void)changed;
- (void)pump;
@end

@implementation YMDownloadQueueManager

+ (instancetype)shared {
    static YMDownloadQueueManager *m; static dispatch_once_t once;
    dispatch_once(&once, ^{
        m = [YMDownloadQueueManager new];
        m->_jobs = [NSMutableArray array];
        [YouModNetworkMonitor startMonitoring];
        [m restorePersistedJobs];
        m.lastWaitingForWiFi = [m waitingForWiFi];
        [m scheduleWiFiPollIfNeeded];
    });
    return m;
}

- (void)changed {
    if (self.bulkDepth > 0) return;
    [self persistJobs];
    [[NSNotificationCenter defaultCenter] postNotificationName:kYMQueueChanged object:nil];
}

- (void)persistJobs {
    // changed() also fires on every progress tick; only rewrite when the
    // job set or a state actually changed.
    NSMutableString *signature = [NSMutableString string];
    for (YMQueueJob *j in self.jobs) [signature appendFormat:@"%@:%ld:%d;", j.videoID, (long)j.state, j.wifiBypass];
    static NSString *lastSignature;
    if ([signature isEqualToString:lastSignature]) return;
    lastSignature = [signature copy];
    NSMutableArray<NSDictionary *> *saved = [NSMutableArray array];
    for (YMQueueJob *j in self.jobs) {
        if (j.state == YMQueueStateDone || j.state == YMQueueStateCancelled) continue;
        NSMutableArray<NSDictionary *> *captions = [NSMutableArray array];
        for (YMCaptionTrack *t in j.captions) {
            [captions addObject:@{@"name": t.name ?: @"", @"languageCode": t.languageCode ?: @"",
                                  @"vttURL": t.vttURL ?: @""}];
        }
        [saved addObject:@{
            @"videoID": j.videoID ?: @"", @"title": j.title ?: @"", @"channel": j.channel ?: @"",
            @"thumbnailURL": j.thumbnailURL.absoluteString ?: @"",
            @"destination": @(j.destination), @"isShorts": @(j.isShorts),
            @"preference": j.preference ?: @{}, @"audioKeys": j.audioKeys ?: @[],
            @"captions": captions, @"state": @(j.state), @"error": j.error ?: @"", @"wifiBypass": @(j.wifiBypass),
            @"libraryPlaylistID": j.libraryPlaylistID ?: @"", @"batchID": j.batchID ?: @"",
        }];
    }
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if (saved.count > 0) [defaults setObject:saved forKey:kYMQueuePersistKey];
    else [defaults removeObjectForKey:kYMQueuePersistKey];
}

- (void)restorePersistedJobs {
    NSArray<NSDictionary *> *saved = [[NSUserDefaults standardUserDefaults] arrayForKey:kYMQueuePersistKey];
    for (NSDictionary *entry in saved) {
        if (![entry isKindOfClass:[NSDictionary class]]) continue;
        NSString *videoID = entry[@"videoID"];
        if (![videoID isKindOfClass:[NSString class]] || videoID.length == 0) continue;
        YMQueueJob *job = [YMQueueJob new];
        job.videoID = videoID;
        job.title = [entry[@"title"] isKindOfClass:[NSString class]] && [entry[@"title"] length] ? entry[@"title"] : videoID;
        job.channel = [entry[@"channel"] isKindOfClass:[NSString class]] ? entry[@"channel"] : nil;
        NSString *thumb = entry[@"thumbnailURL"];
        if ([thumb isKindOfClass:[NSString class]] && thumb.length) job.thumbnailURL = [NSURL URLWithString:thumb];
        job.destination = (YMDownloadDestination)[entry[@"destination"] integerValue];
        job.isShorts = [entry[@"isShorts"] boolValue];
        job.preference = [entry[@"preference"] isKindOfClass:[NSDictionary class]] && [entry[@"preference"] count]
            ? entry[@"preference"] : YMDefaultPreference();
        job.audioKeys = [entry[@"audioKeys"] isKindOfClass:[NSArray class]] ? entry[@"audioKeys"] : @[];
        NSMutableArray<YMCaptionTrack *> *captions = [NSMutableArray array];
        for (NSDictionary *c in entry[@"captions"]) {
            if (![c isKindOfClass:[NSDictionary class]]) continue;
            YMCaptionTrack *t = [YMCaptionTrack new];
            t.name = c[@"name"]; t.languageCode = c[@"languageCode"]; t.vttURL = c[@"vttURL"];
            if (t.vttURL.length) [captions addObject:t];
        }
        job.captions = captions;
        // A job that was running when the app died starts over; a failed one
        // stays failed so the user sees it and can retry manually.
        job.state = [entry[@"state"] integerValue] == YMQueueStateFailed ? YMQueueStateFailed : YMQueueStateQueued;
        if (job.state == YMQueueStateFailed && [entry[@"error"] isKindOfClass:[NSString class]] && [entry[@"error"] length])
            job.error = entry[@"error"];
        job.wifiBypass = [entry[@"wifiBypass"] boolValue];
        if ([entry[@"libraryPlaylistID"] isKindOfClass:[NSString class]] && [entry[@"libraryPlaylistID"] length])
            job.libraryPlaylistID = entry[@"libraryPlaylistID"];
        if ([entry[@"batchID"] isKindOfClass:[NSString class]] && [entry[@"batchID"] length])
            job.batchID = entry[@"batchID"];
        [self.jobs addObject:job];
    }
    if (self.jobs.count == 0) return;
    // The resolver needs a playback template, captured from the first played
    // video. Poll for it instead of failing restored jobs right away.
    __weak YMDownloadQueueManager *weakSelf = self;
    __block int attempts = 0;
    NSMutableArray *waitBox = [NSMutableArray arrayWithObject:[NSNull null]];
    void (^waitForTemplate)(void) = ^{
        YMDownloadQueueManager *strongSelf = weakSelf;
        if (!strongSelf) return;
        if ([YMPlayerResolver templateReady]) { [strongSelf pump]; return; }
        if (++attempts < 120) { // ~10 minutes of foreground time
            id again = waitBox.firstObject;
            if (again != [NSNull null])
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC),
                               dispatch_get_main_queue(), again);
        }
    };
    waitBox[0] = [waitForTemplate copy];
    dispatch_async(dispatch_get_main_queue(), waitForTemplate);
}

// Waiting or downloading (finished and failed rows don't count).
- (BOOL)isPending:(NSString *)videoID {
    for (YMQueueJob *j in self.jobs)
        if ([j.videoID isEqualToString:videoID] && (j.state == YMQueueStateQueued || j.state == YMQueueStateRunning)) return YES;
    return NO;
}

- (void)addJob:(YMQueueJob *)job {
    if ([self isPending:job.videoID]) return;
    // A new attempt takes the place of an earlier failed row.
    [self.jobs filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(YMQueueJob *j, NSDictionary *b) {
        return !((j.state == YMQueueStateFailed || j.state == YMQueueStateCancelled) && [j.videoID isEqualToString:job.videoID]);
    }]];
    [self.jobs addObject:job];
    [self changed];
    [self pump];
}

- (void)removeJob:(YMQueueJob *)job {
    BOOL wasRunning = job == self.running;
    if (job.state == YMQueueStateQueued || job.state == YMQueueStateRunning)
        YMBatchJobFinished(job, NO);
    [self.jobs removeObject:job];
    if (wasRunning) {
        // May still be preparing, with no download to report back, so free the slot here.
        YMDownloadCancel();
        [YMSABR useResolvedResponse:nil capture:nil];
        self.running = nil;
    }
    [self changed];
    if (wasRunning) [self pump];
}

- (void)retryJob:(YMQueueJob *)job {
    if (job.state != YMQueueStateFailed && job.state != YMQueueStateCancelled) return;
    // A retried playlist job counts in its batch again (while the batch
    // is still running; a shown summary is not rewritten).
    if (job.batchID.length) {
        NSMutableDictionary *batches = YMBatches();
        NSMutableDictionary *batch = batches[job.batchID];
        NSMutableArray *pending = [batch[@"pending"] mutableCopy];
        if (batch && pending && ![pending containsObject:job.videoID]) {
            [pending addObject:job.videoID];
            batch[@"pending"] = pending;
            batch[@"failed"] = @(MAX([batch[@"failed"] integerValue] - 1, 0));
            YMSaveBatches(batches);
        }
    }
    job.state = YMQueueStateQueued; job.error = nil; job.autoRetries = 0; // progress kept: resume continues from it
    [self changed]; [self pump];
}

// Reorder only within the slots queued jobs already occupy: the running
// job and finished/failed rows keep their places. The array order is the
// persisted order, so the new priority survives a restart.
- (void)moveQueuedJob:(YMQueueJob *)job toQueuedIndex:(NSUInteger)index {
    if (job.state != YMQueueStateQueued) return;
    NSMutableArray<YMQueueJob *> *queued = [NSMutableArray array];
    NSMutableArray<NSNumber *> *slots = [NSMutableArray array];
    [self.jobs enumerateObjectsUsingBlock:^(YMQueueJob *j, NSUInteger i, BOOL *stop) {
        if (j.state == YMQueueStateQueued) { [queued addObject:j]; [slots addObject:@(i)]; }
    }];
    if (![queued containsObject:job]) return;
    [queued removeObject:job];
    [queued insertObject:job atIndex:MIN(index, queued.count)];
    [slots enumerateObjectsUsingBlock:^(NSNumber *slot, NSUInteger i, BOOL *stop) {
        self.jobs[slot.unsignedIntegerValue] = queued[i];
    }];
    [self changed];
}

- (void)clearFinished {
    NSIndexSet *idx = [self.jobs indexesOfObjectsPassingTest:^BOOL(YMQueueJob *j, NSUInteger i, BOOL *stop) { return j.state == YMQueueStateDone || j.state == YMQueueStateCancelled; }];
    [self.jobs removeObjectsAtIndexes:idx];
    [self changed];
}

- (void)setPaused:(BOOL)paused {
    _paused = paused;
    [self changed];
    if (!paused) [self pump];
}

- (void)finishJob:(YMQueueJob *)job success:(BOOL)ok error:(NSString *)err {
    [YMSABR useResolvedResponse:nil capture:nil];
    if (self.running == job) self.running = nil;
    // Verified success: the file must actually be in the library.
    if (ok && job.destination == YMDownloadDestinationFiles) {
        NSString *tag = [NSString stringWithFormat:@"v [%@]", job.videoID];
        BOOL exists = NO;
        for (NSURL *url in [YMDownloadHelpers existingDownloadsForFileName:tag]) {
            unsigned long long size = [[[NSFileManager defaultManager]
                attributesOfItemAtPath:url.path error:nil][NSFileSize] unsignedLongLongValue];
            if (size > 0) exists = YES;
        }
        [YMPlayerResolver appendLog:[NSString stringWithFormat:
            @"queue: %@ finalize verify fileInLibrary=%d", job.videoID, exists]];
        if (!exists) { ok = NO; err = YMQLoc(@"DOWNLOAD_FAILED", @"Download failed"); }
    }
    job.state = ok ? YMQueueStateDone : YMQueueStateFailed;
    job.error = ok ? nil : err; job.progress = ok ? 1 : job.progress;
    if (ok) YMAssignToLibraryPlaylist(job.videoID, job.libraryPlaylistID);
    YMBatchJobFinished(job, ok);
    YMBackgroundDownloadFinished(ok, ok ? job.title : err);
    [self changed];
    [self pump];
}

// Wi-Fi-only: queued jobs wait until Wi-Fi appears. A download already
// running is NOT interrupted when the network drops to cellular (the SABR
// download would restart from scratch); only the next start waits.
- (BOOL)waitingForWiFi {
    return IS_ENABLED(DownloadWiFiOnly) && [YouModNetworkMonitor networkType] != 1;
}

- (BOOL)hasQueuedJobs {
    for (YMQueueJob *j in self.jobs) if (j.state == YMQueueStateQueued) return YES;
    return NO;
}

// The network monitor has no change notification, so poll while jobs wait:
// flips the "Waiting for Wi-Fi" status and resumes the queue on Wi-Fi.
- (void)scheduleWiFiPollIfNeeded {
    if (self.wifiPollScheduled || !IS_ENABLED(DownloadWiFiOnly) || ![self hasQueuedJobs]) return;
    self.wifiPollScheduled = YES;
    __weak YMDownloadQueueManager *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        YMDownloadQueueManager *strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.wifiPollScheduled = NO;
        BOOL waiting = [strongSelf waitingForWiFi];
        if (waiting != strongSelf.lastWaitingForWiFi) {
            strongSelf.lastWaitingForWiFi = waiting;
            [strongSelf changed];
        }
        [strongSelf pump];
        [strongSelf scheduleWiFiPollIfNeeded];
    });
}

- (void)downloadNowJob:(YMQueueJob *)job {
    if (job.state != YMQueueStateQueued) return;
    job.wifiBypass = YES;
    _paused = NO;   // explicit manual start also lifts a queue pause
    [self changed];
    [self pump];
}

- (void)pump {
    [YouModNetworkMonitor startMonitoring];
    [self scheduleWiFiPollIfNeeded];
    if (self.paused || self.running) return;
    BOOL waiting = [self waitingForWiFi];
    if (waiting != self.lastWaitingForWiFi) { self.lastWaitingForWiFi = waiting; [self changed]; }
    YMQueueJob *job = nil;
    for (YMQueueJob *j in self.jobs)
        if (j.state == YMQueueStateQueued && (!waiting || j.wifiBypass)) { job = j; break; }
    if (!job && waiting && [self hasQueuedJobs]) return;   // poll resumes us on Wi-Fi
    if (!job) {
        if (!self.running) [YMDownloadProgressView setUserHidden:NO];   // queue finished: show progress again next time
        return;
    }
    if (YMDownloadIsBusy()) {   // a manual download is running; try again shortly
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [self pump]; });
        return;
    }
    self.running = job; job.state = YMQueueStateRunning; // progress kept: resume continues from it
    job.stage = YMQLoc(@"QUEUE_PREPARING", @"Preparing…");
    [self changed];

    if (![YMPlayerResolver templateReady]) {
        [self finishJob:job success:NO error:YMQLoc(@"QUEUE_NEED_PLAYBACK", @"Play any video once, then retry")];
        return;
    }
    [YMPlayerResolver resolveVideoID:job.videoID completion:^(id response, NSError *error) {
        if (self.running != job) return;   // removed while resolving
        if (!response) { [self finishJob:job success:NO error:error.localizedDescription ?: @"Could not load video"]; return; }
        [self startJob:job response:response];
    }];
}

- (void)startJob:(YMQueueJob *)job response:(id)response {
    id playerData = [response respondsToSelector:@selector(playerData)] ? [response playerData] : response;
    @try {
        id details = [playerData valueForKey:@"videoDetails"];
        NSString *t = [details valueForKey:@"title"], *a = [details valueForKey:@"author"];
        if ([t isKindOfClass:NSString.class] && t.length) job.title = t;
        if ([a isKindOfClass:NSString.class] && a.length) job.channel = a;
        id live = [details valueForKey:@"isLive"];
        if ([live respondsToSelector:@selector(boolValue)] && [live boolValue]) { [self finishJob:job success:NO error:YMQLoc(@"QUEUE_LIVE", @"Live streams can't be downloaded")]; return; }
    } @catch (id ex) {}
    if (!job.thumbnailURL) job.thumbnailURL = YMBestThumbnail(playerData);

    NSArray<YMFormat *> *formats = YMFormatsFromResponse(response);
    if (job.destination == YMDownloadDestinationPhotos) formats = YMPhotosCompatibleFormats(formats);
    BOOL audioOnly = [(NSNumber *)job.preference[@"audioOnly"] boolValue];
    YMFormat *video = audioOnly ? nil : YMPickVideo(formats, job.preference);
    YMFormat *audio = YMPickAudio(formats, job.preference);
    // The soundtracks picked in the sheet, matched against this response's formats.
    NSMutableArray<YMFormat *> *audios = [NSMutableArray array];
    for (NSString *key in job.audioKeys) {
        for (YMFormat *f in formats) {
            if (!f.isAudio || ![YMAudioKey(f) isEqualToString:key]) continue;
            // After a stall downgrade the preference is AAC while the
            // pinned key still names the opus variant: take the mp4a
            // variant of the same soundtrack, keeping its language.
            YMFormat *picked = f;
            if ([job.preference[@"acodec"] isEqualToString:@"mp4a"]
                    && ![f.codec isEqualToString:@"mp4a"] && f.audioTrackID.length) {
                for (YMFormat *g in formats)
                    if (g.isAudio && [g.codec isEqualToString:@"mp4a"]
                            && [g.audioTrackID isEqualToString:f.audioTrackID]) { picked = g; break; }
            }
            if (![audios containsObject:picked]) [audios addObject:picked];
            break;
        }
    }
    if (audios.count == 0 && audio) [audios addObject:audio];
    if (!audio || (!audioOnly && !video && job.destination != YMDownloadDestinationFiles)) {
        [self finishJob:job success:NO error:YMQLoc(@"QUEUE_NO_FORMATS", @"No downloadable formats")];
        return;
    }
    // Merging keeps the downloaded tracks and writes the output next to
    // them, so peak usage is about twice the download size. Fail up front
    // with a clear reason instead of dying mid-merge; unknown size or
    // unknown free space never blocks the download.
    unsigned long long estimated = YMEstimatedBytes(video, audios);
    unsigned long long free = YMFreeBytes();
    if (estimated > 0 && free > 0) {
        unsigned long long needed = estimated * 2 + 64 * 1024 * 1024;
        if (free < needed) {
            NSString *format = YMQLoc(@"DOWNLOAD_NOT_ENOUGH_SPACE",
                @"Not enough free space: needs about %@ free (including merging), %@ available");
            [self finishJob:job success:NO
                      error:[NSString stringWithFormat:format, YMFormatBytes(needed), YMFormatBytes(free)]];
            return;
        }
    }
    NSString *fileName = job.title.length ? [NSString stringWithFormat:@"%@ [%@]", job.title, job.videoID] : job.videoID;
    job.stage = YMQLoc(@"QUEUE_DOWNLOADING", @"Downloading");
    [self changed];

    [YMSABR useResolvedResponse:response capture:job.capture];
    __weak YMQueueJob *weakJob = job;
    YMDownloadSetHandlers(^(float f) {
        YMQueueJob *j = weakJob; if (!j) return;
        j.progress = f; [self changed];
    }, ^(BOOL ok, NSString *err) {
        YMQueueJob *j = weakJob; if (!j) return;
        BOOL cancelled = [err isEqualToString:LOC(@"DOWNLOAD_CANCELLED")] || [err isEqualToString:@"cancelled"];
        if (cancelled) {
            [YMSABR useResolvedResponse:nil capture:nil];
            if (self.running == j) self.running = nil;
            j.state = YMQueueStateCancelled; j.error = nil; j.progress = 0;
            YMBatchJobFinished(j, NO);
            [self changed];
            [self pump];
            return;
        }
        BOOL muxFailed = [err isEqualToString:YMQLoc(@"DOWNLOAD_MUX_FAILED",
            @"Downloaded, but the file could not be saved. Retry only redoes merging, without re-downloading.")];
        if (!ok && !muxFailed && j.autoRetries < kYMQueueAutoRetries && [self.jobs containsObject:j]) {
            // Same as tapping retry: resolve again and start over.
            j.autoRetries++;
            // A stall already survived a session refresh inside SABR and
            // one same-format retry here; the last automatic retry
            // switches to a compatible format instead of stalling again.
            // The downgraded preference persists, so a manual Retry after
            // that steps down further rather than looping on this format.
            BOOL stalled = [err isEqualToString:YMQLoc(@"DOWNLOAD_STALLED",
                @"Download stalled: YouTube stopped sending this format. Retry continues from where it stopped.")];
            if (stalled && j.autoRetries == kYMQueueAutoRetries)
                YMDowngradePreferenceForStall(j);
            [YMPlayerResolver appendLog:[NSString stringWithFormat:@"queue: %@ failed (%@), automatic retry %d/%d", j.videoID, err, j.autoRetries, kYMQueueAutoRetries]];
            [YMSABR useResolvedResponse:nil capture:nil];
            if (self.running == j) self.running = nil;
            j.state = YMQueueStateQueued; // progress kept for resume
            [self changed];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * j.autoRetries) * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [self pump]; });
            return;
        }
        YMDownloadSetQuietFailure(NO);
        [self finishJob:j success:ok error:err];
    });
    YMDownloadSetQuietFailure(job.autoRetries < kYMQueueAutoRetries);
    UIViewController *presenter = [YMHelpers topViewController:nil];
    // Plan captions against this job's own response: sheet-selected
    // tracks plus the dual-caption rows, exactly like an immediate
    // download. Playlist jobs arrive with no selected tracks and get
    // both rows from the response; Photos/audio keep selected only.
    NSArray<YMCaptionTrack *> *captions = job.captions ?: @[];
    if (video && job.destination == YMDownloadDestinationFiles)
        captions = YMDownloadCaptionPlanWithAvailableTracks(captions, YMCaptionTracksFromResponse(response));
    YMDownloadStart(video, audios, captions, fileName, job.destination, job.thumbnailURL, job.isShorts, presenter);
}

@end

void YMDownloadQueueAdd(NSString *videoID, NSString *title, NSString *channel, NSURL *thumbnailURL,
                        YMDownloadDestination destination, BOOL isShorts, NSDictionary *preference,
                        NSArray<YMFormat *> *audios, NSArray<YMCaptionTrack *> *captions, BOOL fromPlayer) {
    if (videoID.length == 0) return;
    NSString *alreadyQueued = YMQLoc(@"QUEUE_ALREADY_ADDED", @"This video is already in the queue");
    if ([[YMDownloadQueueManager shared] isPending:videoID]) { YouModSendToast(alreadyQueued); return; }
    YMQueueJob *job = [YMQueueJob new];
    job.videoID = videoID; job.title = title.length ? title : videoID; job.channel = channel;
    job.thumbnailURL = thumbnailURL; job.destination = destination; job.isShorts = isShorts;
    job.preference = preference ?: YMDefaultPreference();
    NSMutableArray<NSString *> *keys = [NSMutableArray array];
    for (YMFormat *a in audios) [keys addObject:YMAudioKey(a)];
    job.audioKeys = keys; job.captions = captions;
    void (^add)(void) = ^{
        // Only say "added" when the job has to wait; one that starts now shows its progress pill.
        YMDownloadQueueManager *m = [YMDownloadQueueManager shared];
        BOOL waits = m.paused || m.running || YMDownloadIsBusy() || [m waitingForWiFi];
        for (YMQueueJob *j in m.jobs) if (j.state == YMQueueStateQueued) waits = YES;
        [m addJob:job];
        if (waits) YouModSendSuccess(YMQLoc(@"QUEUE_ADDED", @"Added to download queue"));
    };
    // Already in the library: cancel, or delete the old file(s) and download again.
    // Photos downloads can't be checked, only the library.
    void (^confirm)(void) = ^{
        NSString *tag = [NSString stringWithFormat:@"v [%@]", videoID];   // matched by the " [videoID]" suffix
        NSArray<NSURL *> *existing = destination == YMDownloadDestinationFiles ? [YMDownloadHelpers existingDownloadsForFileName:tag] : @[];
        if (existing.count == 0) { add(); return; }
        YTAlertView *alert = [%c(YTAlertView) confirmationDialogWithAction:^{
            // Queued from somewhere else while the prompt was up: keep the old file.
            if ([[YMDownloadQueueManager shared] isPending:videoID]) { YouModSendToast(alreadyQueued); return; }
            for (NSURL *url in existing) {
                [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
                [YMLibraryHelpers deleteThumbnailsForFile:url];
                // Sidecars too (kept while a same-basename sibling
                // lives), or the re-download inherits stale captions.
                YMDeleteSidecarCaptionsForVideoURL(url);
                [YMLibraryHelpers setMetadataForURL:url entry:nil];
            }
            add();
        } actionTitle:LOC(@"DUPLICATE_DOWNLOAD_REPLACE") cancelTitle:LOC(@"CANCEL")];
        alert.title = LOC(@"DUPLICATE_DOWNLOAD_TITLE");
        alert.subtitle = LOC(@"DUPLICATE_DOWNLOAD_MESSAGE");
        [alert show];
    };
    if (!fromPlayer) { confirm(); return; }
    [YMSABR currentCapture:^(NSDictionary *capture) { job.capture = capture; confirm(); }];
}

// Whole-playlist download: every video becomes an ordinary queue job
// (format mode, Wi-Fi-only, pause/cancel/retry all apply). Already
// downloaded or already queued videos are skipped and counted, never
// prompted about one by one. Videos land in a library playlist named
// after the source playlist. `complete` is NO when only the videos loaded
// on screen could be collected (private playlist).
void YMDownloadQueueAddPlaylist(NSArray<NSDictionary *> *videos, NSString *playlistName,
                                BOOL complete, __unused UIViewController *presenter) {
    YMDownloadQueueManager *manager = [YMDownloadQueueManager shared];
    NSMutableArray<NSDictionary *> *toAdd = [NSMutableArray array];
    NSMutableArray<NSString *> *alreadyHave = [NSMutableArray array];
    NSMutableArray<NSString *> *alreadyPending = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSInteger skipped = 0;
    // One directory scan for the whole playlist, not one per video.
    NSMutableSet<NSString *> *downloadedIDs = [NSMutableSet set];
    NSRegularExpression *idRegex = [NSRegularExpression
        regularExpressionWithPattern:@"\\[([A-Za-z0-9_-]{11})\\]$" options:0 error:nil];
    for (NSURL *url in [[NSFileManager defaultManager]
            contentsOfDirectoryAtURL:YouModDownloadsDirectoryURL()
          includingPropertiesForKeys:nil options:NSDirectoryEnumerationSkipsHiddenFiles error:nil]) {
        NSString *base = url.lastPathComponent.stringByDeletingPathExtension;
        NSTextCheckingResult *m = [idRegex firstMatchInString:base options:0 range:NSMakeRange(0, base.length)];
        if (m) [downloadedIDs addObject:[base substringWithRange:[m rangeAtIndex:1]]];
    }
    for (NSDictionary *entry in videos) {
        NSString *videoID = entry[@"videoID"];
        if (![videoID isKindOfClass:[NSString class]] || videoID.length != 11 || [seen containsObject:videoID]) continue;
        [seen addObject:videoID];
        if ([manager isPending:videoID]) { skipped++; [alreadyPending addObject:videoID]; continue; }
        if ([downloadedIDs containsObject:videoID]) {
            skipped++;
            [alreadyHave addObject:videoID];
            continue;
        }
        [toAdd addObject:entry];
    }
    NSString *name = playlistName.length ? playlistName
        : YMQLoc(@"PLAYLIST_DOWNLOAD_NAME", @"Playlist");
    if (toAdd.count == 0) {
        NSString *format = YMQLoc(@"PLAYLIST_DOWNLOAD_ALL_SKIPPED",
            @"%@: nothing to download, %ld already downloaded or queued");
        YouModSendToast([NSString stringWithFormat:format, name, (long)skipped]);
        return;
    }

    void (^enqueue)(void) = ^{
        // Library playlist with the source name, reused when it exists.
        NSString *libraryPlaylistID = nil;
        NSMutableArray<NSDictionary *> *playlists = [[YMLibraryHelpers playlists] mutableCopy];
        for (NSDictionary *playlist in playlists) {
            if ([playlist[@"name"] isKindOfClass:[NSString class]] &&
                [playlist[@"name"] caseInsensitiveCompare:name] == NSOrderedSame &&
                ![YMLibraryHelpers playlistLocked:playlist]) {
                libraryPlaylistID = playlist[@"id"];
                break;
            }
        }
        if (!libraryPlaylistID.length) {
            libraryPlaylistID = NSUUID.UUID.UUIDString;
            [playlists addObject:@{@"id": libraryPlaylistID, @"name": name}];
            [YMLibraryHelpers savePlaylists:playlists];
        }
        for (NSString *videoID in alreadyHave) YMAssignToLibraryPlaylist(videoID, libraryPlaylistID);
        // Skipped as already queued: file into this playlist when they land.
        for (YMQueueJob *job in manager.jobs)
            if ([alreadyPending containsObject:job.videoID] && !job.libraryPlaylistID.length)
                job.libraryPlaylistID = libraryPlaylistID;

        // Recheck against the queue as it is now (the confirmation may
        // have been up a while): batch pending must match created jobs.
        NSMutableArray<NSDictionary *> *jobsToAdd = [NSMutableArray array];
        NSInteger skippedNow = skipped;
        for (NSDictionary *entry in toAdd) {
            if ([manager isPending:entry[@"videoID"]]) { skippedNow++; continue; }
            [jobsToAdd addObject:entry];
        }
        if (jobsToAdd.count == 0) {
            NSString *format = YMQLoc(@"PLAYLIST_DOWNLOAD_ALL_SKIPPED",
                @"%@: nothing to download, %ld already downloaded or queued");
            YouModSendToast([NSString stringWithFormat:format, name, (long)skippedNow]);
            return;
        }
        NSString *batchID = NSUUID.UUID.UUIDString;
        NSMutableArray<NSString *> *pending = [NSMutableArray array];
        for (NSDictionary *entry in jobsToAdd) [pending addObject:entry[@"videoID"]];
        NSMutableDictionary *batches = YMBatches();
        batches[batchID] = [@{@"name": name, @"pending": pending,
                              @"done": @0, @"failed": @0, @"skipped": @(skippedNow)} mutableCopy];
        YMSaveBatches(batches);
        // Before the loop: a job can fail synchronously inside addJob.
        NSString *format = YMQLoc(@"PLAYLIST_DOWNLOAD_QUEUED",
            @"%@: %ld videos added to the download queue, %ld skipped");
        YouModSendSuccess([NSString stringWithFormat:format, name,
                           (long)jobsToAdd.count, (long)skippedNow]);
        manager.bulkDepth++;
        for (NSDictionary *entry in jobsToAdd) {
            YMQueueJob *job = [YMQueueJob new];
            job.videoID = entry[@"videoID"];
            job.title = [entry[@"title"] isKindOfClass:[NSString class]] && [entry[@"title"] length]
                ? entry[@"title"] : job.videoID;
            job.channel = [entry[@"channel"] isKindOfClass:[NSString class]] ? entry[@"channel"] : nil;
            NSString *thumb = entry[@"thumbnailURL"];
            job.thumbnailURL = [thumb isKindOfClass:[NSString class]] && thumb.length
                ? [NSURL URLWithString:thumb]
                : [NSURL URLWithString:[NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/mqdefault.jpg", job.videoID]];
            job.destination = YMDownloadDestinationFiles;
            job.isShorts = NO;
            job.preference = YMDefaultPreference();
            job.audioKeys = @[];
            job.captions = @[];   // dual-caption rows are planned from the resolved response at start
            job.libraryPlaylistID = libraryPlaylistID;
            job.batchID = batchID;
            [manager addJob:job];
        }
        manager.bulkDepth--;
        [manager changed];
        [manager pump];
    };

    if (toAdd.count <= 5 && complete) { enqueue(); return; }
    NSMutableString *message = [NSMutableString stringWithFormat:
        YMQLoc(@"PLAYLIST_DOWNLOAD_CONFIRM", @"Download %ld videos from “%@”? %ld already downloaded or queued will be skipped."),
        (long)toAdd.count, name, (long)skipped];
    if (!complete)
        [message appendFormat:@"\n%@", YMQLoc(@"PLAYLIST_DOWNLOAD_PARTIAL",
            @"Only the videos loaded on screen were found. Scroll to the end of the playlist first to load more.")];
    [message appendFormat:@"\n%@", YMDownloadStorageSummary()];
    if ([manager waitingForWiFi])
        [message appendFormat:@"\n%@", YMQLoc(@"PLAYLIST_DOWNLOAD_WIFI",
            @"Wi-Fi-only downloads are on: the queue will wait for Wi-Fi.")];
    YTAlertView *alert = [%c(YTAlertView) confirmationDialogWithAction:enqueue
        actionTitle:YMQLoc(@"PLAYLIST_DOWNLOAD", @"Download playlist") cancelTitle:LOC(@"CANCEL")];
    alert.title = name;
    alert.subtitle = message;
    [alert show];
}

NSUInteger YMDownloadQueueCount(void) {
    NSUInteger n = 0;
    for (YMQueueJob *j in [YMDownloadQueueManager shared].jobs) if (j.state == YMQueueStateQueued || j.state == YMQueueStateRunning) n++;
    return n;
}

#pragma mark - Video ID parsing

static NSString *YMVideoIDFromText(NSString *text) {
    text = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSRegularExpression *url = [NSRegularExpression regularExpressionWithPattern:@"(?:[?&]v=|youtu\\.be/|/shorts/|/embed/|/live/)([A-Za-z0-9_-]{11})" options:0 error:nil];
    NSTextCheckingResult *m = [url firstMatchInString:text options:0 range:NSMakeRange(0, text.length)];
    if (m) return [text substringWithRange:[m rangeAtIndex:1]];
    NSRegularExpression *bare = [NSRegularExpression regularExpressionWithPattern:@"^[A-Za-z0-9_-]{11}$" options:0 error:nil];
    return [bare firstMatchInString:text options:0 range:NSMakeRange(0, text.length)] ? text : nil;
}

#pragma mark - UI

static UIImage *YMQSymbol(NSString *name, UIColor *color) {
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:20 weight:UIImageSymbolWeightRegular];
    return [[UIImage systemImageNamed:name withConfiguration:cfg] imageWithTintColor:color renderingMode:UIImageRenderingModeAlwaysOriginal];
}

// Small thumbnails, cached for the life of the app.
static void YMQLoadThumbnail(NSString *videoID, void (^completion)(UIImage *image)) {
    static NSCache<NSString *, UIImage *> *cache; static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSCache new]; });
    UIImage *hit = [cache objectForKey:videoID];
    if (hit) { completion(hit); return; }
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/mqdefault.jpg", videoID]];
    [[NSURLSession.sharedSession dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *r, NSError *e) {
        UIImage *img = data ? [UIImage imageWithData:data] : nil;
        if (img) [cache setObject:img forKey:videoID];
        dispatch_async(dispatch_get_main_queue(), ^{ completion(img); });
    }] resume];
}

@interface YMQueueCell : UITableViewCell
@property (nonatomic, strong) UIImageView *thumb, *stateIcon;
@property (nonatomic, strong) UILabel *titleLabel, *statusLabel;
@property (nonatomic, strong) UIProgressView *bar;
@property (nonatomic, copy) NSString *videoID;
@end

@implementation YMQueueCell
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)rid {
    if (!(self = [super initWithStyle:style reuseIdentifier:rid])) return nil;
    _thumb = [UIImageView new];
    _thumb.contentMode = UIViewContentModeScaleAspectFill;
    _thumb.clipsToBounds = YES;
    _thumb.layer.cornerRadius = 6;
    _thumb.backgroundColor = UIColor.tertiarySystemFillColor;
    _titleLabel = [UILabel new];
    _titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    _titleLabel.textColor = [UIColor labelColor];
    _titleLabel.numberOfLines = 2;
    _statusLabel = [UILabel new];
    _statusLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    _statusLabel.numberOfLines = 2;
    _bar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    _stateIcon = [UIImageView new];
    _stateIcon.contentMode = UIViewContentModeCenter;
    [_stateIcon setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    UIStackView *text = [[UIStackView alloc] initWithArrangedSubviews:@[_titleLabel, _statusLabel, _bar]];
    text.axis = UILayoutConstraintAxisVertical;
    text.spacing = 4;
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[_thumb, text, _stateIcon]];
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 12;
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [self.contentView addSubview:row];
    UILayoutGuide *m = self.contentView.layoutMarginsGuide;
    [NSLayoutConstraint activateConstraints:@[
        [row.leadingAnchor constraintEqualToAnchor:m.leadingAnchor],
        [row.trailingAnchor constraintEqualToAnchor:m.trailingAnchor],
        [row.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:10],
        [row.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-10],
        [_thumb.widthAnchor constraintEqualToConstant:96],
        [_thumb.heightAnchor constraintEqualToConstant:54],
        [_stateIcon.widthAnchor constraintEqualToConstant:24],
    ]];
    return self;
}

- (void)configureWithJob:(YMQueueJob *)j paused:(BOOL)paused waitingForWiFi:(BOOL)waitingForWiFi {
    if (![self.videoID isEqualToString:j.videoID]) {
        self.videoID = j.videoID;
        self.thumb.image = nil;
        NSString *vid = j.videoID;
        YMQLoadThumbnail(vid, ^(UIImage *img) { if ([self.videoID isEqualToString:vid]) self.thumb.image = img; });
    }
    self.titleLabel.text = j.title.length ? j.title : j.videoID;
    NSString *status, *icon = nil; UIColor *color = UIColor.secondaryLabelColor, *iconColor = UIColor.secondaryLabelColor;
    switch (j.state) {
        case YMQueueStateQueued:
            if (paused) { status = YMQLoc(@"QUEUE_PAUSED", @"Paused"); icon = @"pause.circle"; }
            else if (waitingForWiFi && !j.wifiBypass) { status = YMQLoc(@"QUEUE_WAITING_WIFI", @"Waiting for Wi-Fi"); icon = @"wifi.slash"; }
            else { status = YMQLoc(@"QUEUE_WAITING", @"Waiting"); icon = @"clock"; }
            break;
        case YMQueueStateRunning:
            status = j.progress > 0 ? [NSString stringWithFormat:@"%@ (%.0f%%)", j.stage, j.progress * 100] : j.stage;
            if (j.progress > 0 && YMDownloadRemainingString()) status = [NSString stringWithFormat:@"%@ · %@", status, YMDownloadRemainingString()];
            break;
        case YMQueueStateDone:
            status = YMQLoc(@"QUEUE_DONE", @"Done");
            icon = @"checkmark.circle.fill"; iconColor = UIColor.systemGreenColor;
            break;
        case YMQueueStateCancelled:
            status = YMQLoc(@"QUEUE_CANCELLED", @"Cancelled");
            icon = @"arrow.clockwise.circle";
            break;
        default:
            status = [NSString stringWithFormat:@"%@: %@", YMQLoc(@"QUEUE_FAILED", @"Failed"), j.error ?: @""];
            color = UIColor.systemRedColor;
            icon = @"exclamationmark.circle.fill"; iconColor = UIColor.systemRedColor;
            break;
    }
    self.statusLabel.text = status;
    self.statusLabel.textColor = color;
    self.stateIcon.image = icon ? YMQSymbol(icon, iconColor) : nil;
    self.stateIcon.hidden = icon == nil;   // collapses in the stack view
    self.bar.hidden = j.state != YMQueueStateRunning;
    self.bar.progress = j.progress;
}
@end

@interface YMDownloadQueueViewController : UITableViewController
@end

@implementation YMDownloadQueueViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = YMQLoc(@"DOWNLOAD_QUEUE", @"Download queue");
    // Standalone sheet — keep the title labelColor instead of YouTube's bar style.
    UINavigationBarAppearance *titleAppearance = [[UINavigationBarAppearance alloc] init];
    [titleAppearance configureWithDefaultBackground];
    titleAppearance.titleTextAttributes = @{NSForegroundColorAttributeName: [UIColor labelColor]};
    titleAppearance.largeTitleTextAttributes = @{NSForegroundColorAttributeName: [UIColor labelColor]};
    self.navigationItem.standardAppearance = titleAppearance;
    self.navigationItem.scrollEdgeAppearance = titleAppearance;
    self.navigationItem.compactAppearance = titleAppearance;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 76;
    [self.tableView registerClass:YMQueueCell.class forCellReuseIdentifier:@"job"];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemClose target:self action:@selector(close)];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(refresh) name:kYMQueueChanged object:nil];
    [self refresh];
}

- (void)dealloc { [[NSNotificationCenter defaultCenter] removeObserver:self]; }

- (void)updateFooter {
    UILabel *footer = [self.tableView.tableFooterView isKindOfClass:UILabel.class]
        ? (UILabel *)self.tableView.tableFooterView : nil;
    if (!footer) {
        footer = [UILabel new];
        footer.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
        footer.textColor = UIColor.secondaryLabelColor;
        footer.textAlignment = NSTextAlignmentCenter;
        footer.frame = CGRectMake(0, 0, self.tableView.bounds.size.width, 36);
        self.tableView.tableFooterView = footer;
    }
    footer.text = YMDownloadStorageSummary();
}

- (void)refresh {
    YMDownloadQueueManager *m = [YMDownloadQueueManager shared];
    if (self.tableView.isEditing) {
        // Progress ticks arrive constantly; reloadData (or rebuilding the
        // bar buttons, editButtonItem included) would tear down an
        // in-flight drag-reorder. Update visible cells and the footer in
        // place; structural changes land when editing ends (setEditing:).
        for (NSIndexPath *ip in self.tableView.indexPathsForVisibleRows) {
            if (ip.row >= (NSInteger)m.jobs.count) continue;
            YMQueueCell *cell = [self.tableView cellForRowAtIndexPath:ip];
            if ([cell isKindOfClass:YMQueueCell.class])
                [cell configureWithJob:m.jobs[ip.row] paused:m.paused waitingForWiFi:[m waitingForWiFi]];
        }
        [self updateFooter];
        return;
    }
    BOOL anyDone = NO;
    for (YMQueueJob *j in m.jobs) if (j.state == YMQueueStateDone || j.state == YMQueueStateCancelled) { anyDone = YES; break; }
    __weak typeof(self) weakSelf = self;
    UIAction *pause = [UIAction actionWithTitle:m.paused ? YMQLoc(@"QUEUE_RESUME", @"Resume") : YMQLoc(@"QUEUE_PAUSE", @"Pause")
                                          image:[UIImage systemImageNamed:m.paused ? @"play" : @"pause"] identifier:nil
                                        handler:^(UIAction *a) { [weakSelf togglePause]; }];
    UIAction *clear = [UIAction actionWithTitle:YMQLoc(@"QUEUE_CLEAR_DONE", @"Clear done")
                                          image:[UIImage systemImageNamed:@"checkmark.circle"] identifier:nil
                                        handler:^(UIAction *a) { [[YMDownloadQueueManager shared] clearFinished]; }];
    if (!anyDone) clear.attributes = UIMenuElementAttributesDisabled;
    UIBarButtonItem *more = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"ellipsis.circle"] menu:[UIMenu menuWithChildren:@[pause, clear]]];
    UIBarButtonItem *add = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd target:self action:@selector(addTapped)];
    self.navigationItem.rightBarButtonItems = @[more, add, self.editButtonItem];
    [self updateFooter];
    [self.tableView reloadData];
}

- (void)setEditing:(BOOL)editing animated:(BOOL)animated {
    [super setEditing:editing animated:animated];
    if (!editing) [self refresh]; // apply whatever changed while editing
}

- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }
- (void)togglePause { YMDownloadQueueManager *m = [YMDownloadQueueManager shared]; [m setPaused:!m.paused]; }

- (void)addTapped {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:YMQLoc(@"QUEUE_ADD_URL", @"Add video")
                                                              message:YMQLoc(@"QUEUE_ADD_URL_PROMPT", @"Paste a YouTube link or video ID")
                                                       preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        NSString *clip = UIPasteboard.generalPasteboard.string;
        if (clip.length && YMVideoIDFromText(clip)) tf.text = clip;
        tf.placeholder = @"https://youtu.be/…";
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    }];
    [a addAction:[UIAlertAction actionWithTitle:YMQLoc(@"CANCEL", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:YMQLoc(@"QUEUE_ADD", @"Add") style:UIAlertActionStyleDefault handler:^(UIAlertAction *act) {
        NSString *vid = YMVideoIDFromText(a.textFields.firstObject.text ?: @"");
        if (!vid) { YouModSendError(YMQLoc(@"QUEUE_INVALID_URL", @"Not a YouTube link or video ID")); return; }
        NSString *text = a.textFields.firstObject.text ?: @"";
        YMDownloadQueueAdd(vid, nil, nil, nil, YMDownloadDestinationFiles, [text containsString:@"/shorts/"], nil, nil, nil, NO);
    }]];
    [self presentViewController:a animated:YES completion:nil];
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    NSInteger n = [YMDownloadQueueManager shared].jobs.count;
    if (n == 0) {
        UIListContentConfiguration *c = [UIListContentConfiguration cellConfiguration];
        UILabel *l = [UILabel new];
        l.text = YMQLoc(@"QUEUE_EMPTY", @"The queue is empty");
        l.textColor = UIColor.secondaryLabelColor;
        l.textAlignment = NSTextAlignmentCenter;
        l.font = c.textProperties.font;
        tv.backgroundView = l;
    } else tv.backgroundView = nil;
    return n;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    YMQueueCell *cell = [tv dequeueReusableCellWithIdentifier:@"job" forIndexPath:ip];
    YMDownloadQueueManager *m = [YMDownloadQueueManager shared];
    [cell configureWithJob:m.jobs[ip.row] paused:m.paused waitingForWiFi:[m waitingForWiFi]];
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    YMQueueJob *job = [YMDownloadQueueManager shared].jobs[ip.row];
    if (job.state != YMQueueStateFailed && job.state != YMQueueStateCancelled) return;
    YMDownloadQueuePresentFailure(job.videoID, self);
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tv leadingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)ip {
    YMDownloadQueueManager *m = [YMDownloadQueueManager shared];
    YMQueueJob *job = m.jobs[ip.row];
    if (job.state == YMQueueStateFailed || job.state == YMQueueStateCancelled) {
        UIContextualAction *retry = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
                                                                            title:YMQLoc(@"QUEUE_RETRY", @"Retry")
                                                                          handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
            [m retryJob:job]; done(YES);
        }];
        retry.backgroundColor = UIColor.systemGreenColor;
        retry.image = [UIImage systemImageNamed:@"arrow.clockwise"];
        return [UISwipeActionsConfiguration configurationWithActions:@[retry]];
    }
    if (job.state == YMQueueStateQueued) {
        NSMutableArray<UIContextualAction *> *actions = [NSMutableArray array];
        if ([m waitingForWiFi] && !job.wifiBypass) {
            UIContextualAction *now = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
                                                                              title:YMQLoc(@"QUEUE_DOWNLOAD_NOW", @"Download now")
                                                                            handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
                [m downloadNowJob:job]; done(YES);
            }];
            now.backgroundColor = UIColor.systemOrangeColor;
            now.image = [UIImage systemImageNamed:@"arrow.down.circle"];
            [actions addObject:now];
        }
        BOOL isNext = YES;
        for (YMQueueJob *j in m.jobs) if (j.state == YMQueueStateQueued) { isNext = j == job; break; }
        if (!isNext) {
            UIContextualAction *next = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
                                                                               title:YMQLoc(@"QUEUE_NEXT", @"Next")
                                                                             handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
                [m moveQueuedJob:job toQueuedIndex:0]; done(YES);
            }];
            next.backgroundColor = UIColor.systemBlueColor;
            next.image = [UIImage systemImageNamed:@"arrow.up.circle"];
            [actions addObject:next];
        }
        return actions.count ? [UISwipeActionsConfiguration configurationWithActions:actions] : nil;
    }
    return nil;
}

#pragma mark - Drag to reorder (queued jobs only; the running job stays put)

// Every row is editable so swipe actions (delete, leading Retry) work in
// all states; only queued rows can move, and editing shows no delete
// control (editingStyle None below).
- (BOOL)tableView:(UITableView *)tv canEditRowAtIndexPath:(NSIndexPath *)ip {
    return YES;
}

- (BOOL)tableView:(UITableView *)tv canMoveRowAtIndexPath:(NSIndexPath *)ip {
    return [YMDownloadQueueManager shared].jobs[ip.row].state == YMQueueStateQueued;
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)tv editingStyleForRowAtIndexPath:(NSIndexPath *)ip {
    return UITableViewCellEditingStyleNone;
}

- (BOOL)tableView:(UITableView *)tv shouldIndentWhileEditingRowAtIndexPath:(NSIndexPath *)ip { return NO; }

- (NSIndexPath *)tableView:(UITableView *)tv targetIndexPathForMoveFromRowAtIndexPath:(NSIndexPath *)source
        toProposedIndexPath:(NSIndexPath *)proposed {
    NSInteger first = -1, last = -1;
    NSArray<YMQueueJob *> *jobs = [YMDownloadQueueManager shared].jobs;
    for (NSInteger i = 0; i < (NSInteger)jobs.count; i++)
        if (jobs[i].state == YMQueueStateQueued) { if (first < 0) first = i; last = i; }
    if (first < 0) return source;
    NSInteger row = MIN(MAX(proposed.row, first), last);
    return [NSIndexPath indexPathForRow:row inSection:0];
}

- (void)tableView:(UITableView *)tv moveRowAtIndexPath:(NSIndexPath *)source toIndexPath:(NSIndexPath *)destination {
    YMDownloadQueueManager *m = [YMDownloadQueueManager shared];
    YMQueueJob *job = m.jobs[source.row];
    // Destination row -> nearest queued slot -> queued index.
    __block NSUInteger queuedIndex = 0, bestDistance = NSUIntegerMax;
    __block NSUInteger seen = 0;
    [m.jobs enumerateObjectsUsingBlock:^(YMQueueJob *j, NSUInteger i, BOOL *stop) {
        if (j.state != YMQueueStateQueued) return;
        NSUInteger distance = i > (NSUInteger)destination.row ? i - destination.row : destination.row - i;
        if (distance < bestDistance) { bestDistance = distance; queuedIndex = seen; }
        seen++;
    }];
    [m moveQueuedJob:job toQueuedIndex:queuedIndex];
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tv trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)ip {
    YMQueueJob *job = [YMDownloadQueueManager shared].jobs[ip.row];
    UIContextualAction *remove = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive title:nil
                                                                      handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
        [[YMDownloadQueueManager shared] removeJob:job]; done(YES);
    }];
    remove.image = [UIImage systemImageNamed:@"trash"];
    return [UISwipeActionsConfiguration configurationWithActions:@[remove]];
}

@end

void YMDownloadQueuePresent(UIViewController *presenter) {
    YMDownloadQueueViewController *vc = [[YMDownloadQueueViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    [presenter presentViewController:nav animated:YES completion:nil];
}

#pragma mark - Library snapshot API

NSArray<NSDictionary *> *YMDownloadQueueSnapshot(void) {
    NSMutableArray<NSDictionary *> *snapshot = [NSMutableArray array];
    BOOL nextSeen = NO;
    for (YMQueueJob *j in [YMDownloadQueueManager shared].jobs) {
        BOOL isNext = j.state == YMQueueStateQueued && !nextSeen;
        if (isNext) nextSeen = YES;
        [snapshot addObject:@{
            @"videoID": j.videoID ?: @"",
            @"title": j.title.length ? j.title : (j.videoID ?: @""),
            @"channel": j.channel ?: @"",
            @"thumbnailURL": j.thumbnailURL.absoluteString ?: @"",
            @"state": @(j.state),
            @"progress": @(j.progress),
            @"stage": j.stage ?: @"",
            @"error": j.error ?: @"",
            @"isNext": @(isNext),
            @"waitingForWiFi": @(j.state == YMQueueStateQueued && !j.wifiBypass && [[YMDownloadQueueManager shared] waitingForWiFi]),
        }];
    }
    return snapshot;
}

BOOL YMDownloadQueuePaused(void) { return [YMDownloadQueueManager shared].paused; }
void YMDownloadQueueSetPaused(BOOL paused) { [[YMDownloadQueueManager shared] setPaused:paused]; }

void YMDownloadQueueCancel(NSString *videoID) {
    YMDownloadQueueManager *m = [YMDownloadQueueManager shared];
    for (YMQueueJob *j in [m.jobs copy])
        if ([j.videoID isEqualToString:videoID]) { [m removeJob:j]; return; }
}

void YMDownloadQueueRetry(NSString *videoID) {
    for (YMQueueJob *j in [YMDownloadQueueManager shared].jobs)
        if ([j.videoID isEqualToString:videoID]) { [[YMDownloadQueueManager shared] retryJob:j]; return; }
}

void YMDownloadQueueMoveNext(NSString *videoID) {
    for (YMQueueJob *j in [YMDownloadQueueManager shared].jobs)
        if ([j.videoID isEqualToString:videoID]) { [[YMDownloadQueueManager shared] moveQueuedJob:j toQueuedIndex:0]; return; }
}

// One behaviour everywhere (queue screen, library section): tapping a
// failed job shows why it failed; retrying is an explicit button, not a
// side effect of the tap.
void YMDownloadQueuePresentFailure(NSString *videoID, UIViewController *presenter) {
    YMQueueJob *job = nil;
    for (YMQueueJob *j in [YMDownloadQueueManager shared].jobs)
        if ([j.videoID isEqualToString:videoID]) { job = j; break; }
    if (!job || (job.state != YMQueueStateFailed && job.state != YMQueueStateCancelled)) return;
    BOOL cancelled = job.state == YMQueueStateCancelled;
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:YMQLoc(cancelled ? @"QUEUE_CANCELLED" : @"QUEUE_FAILED", cancelled ? @"Cancelled" : @"Failed")
                         message:job.error.length ? job.error : YMQLoc(@"QUEUE_ERROR_UNKNOWN", @"Unknown error")
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:YMQLoc(@"QUEUE_RETRY", @"Retry")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) { [[YMDownloadQueueManager shared] retryJob:job]; }]];
    if (job.error.length) {
        [alert addAction:[UIAlertAction actionWithTitle:YMQLoc(@"QUEUE_COPY_LOG", @"Copy log")
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *a) {
            UIPasteboard.generalPasteboard.string = [NSString stringWithFormat:@"%@\n\n%@", job.error, [YMPlayerResolver recentLog]];
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:YMQLoc(@"CANCEL", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    [presenter presentViewController:alert animated:YES completion:nil];
}

BOOL YMDownloadQueueWaitingForWiFi(void) { return [[YMDownloadQueueManager shared] waitingForWiFi]; }

void YMDownloadQueueDownloadNow(NSString *videoID) {
    for (YMQueueJob *j in [YMDownloadQueueManager shared].jobs)
        if ([j.videoID isEqualToString:videoID]) { [[YMDownloadQueueManager shared] downloadNowJob:j]; return; }
}
