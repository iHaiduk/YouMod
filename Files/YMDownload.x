#import "Headers.h"
#import <AVFoundation/AVFoundation.h>
#import <Photos/Photos.h>
#import <objc/runtime.h>
#import <os/log.h>

// DualCaptions.x: picked translation language (nil = none) and base-lang
// comparison ("en-US" -> "en"). Declared here, Headers.h stays untouched.
extern NSString *YMDualTargetLanguageCode(void);
extern NSString *YMDualBaseLanguageCode(NSString *code);

#define YMDownloadLog(fmt, ...) os_log([YMDownloadHelpers logHandle], "[YouMod] " fmt, ##__VA_ARGS__)

static BOOL gYMDownloadBusy = NO;
// Bumped on every start/cancel. Every async leg of a download (caption
// fetch, extra audio, mux, finish) carries the generation it started in
// and must drop its result when it no longer matches: a mux that finishes
// after Cancel must not write its file/sidecars into the library, reset
// the next download's busy/progress, or consume its finish handler.
static NSUInteger gYMDownloadGeneration = 0;
// Set by the download queue for the job it starts; both fire on the main queue.
static void (^gYMDownloadProgressObserver)(float fraction);
static void (^gYMDownloadFinishHandler)(BOOL success, NSString *error);

void YMDownloadSetHandlers(void (^progress)(float fraction), void (^finish)(BOOL success, NSString *error)) {
    gYMDownloadProgressObserver = [progress copy];
    gYMDownloadFinishHandler = [finish copy];
}
BOOL YMDownloadIsBusy(void) { return gYMDownloadBusy; }
static BOOL gYMDownloadQuietFailure = NO;
void YMDownloadSetQuietFailure(BOOL quiet) { gYMDownloadQuietFailure = quiet; }
static YMProgressMeter *gYMDownloadMeter = nil;
NSString *YMDownloadRemainingString(void) { return gYMDownloadBusy ? gYMDownloadMeter.remaining : nil; }

// One-shot: the handler is consumed so a download can only report once.
// The generation check and the consumption happen synchronously at call
// time (all finish paths are serialized on the main queue), so a stale
// mux/failure can never consume the next job's handler, and Cancel —
// which notifies before bumping the generation — still reports its own
// job even though the handler itself runs on the next main-queue turn.
static void YMDownloadNotifyFinishedForGeneration(NSUInteger generation, BOOL success, NSString *error) {
    if (generation != gYMDownloadGeneration) return;
    void (^h)(BOOL, NSString *) = gYMDownloadFinishHandler;
    gYMDownloadFinishHandler = nil; gYMDownloadProgressObserver = nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (h) h(success, error);
        // Manual download (no queue): background outcome notification.
        // Queue jobs notify from finishJob after verifying the file.
        else if (![error isEqualToString:LOC(@"DOWNLOAD_CANCELLED")])
            YMBackgroundDownloadFinished(success, success ? nil : error);
    });
}
static void YMDownloadNotifyFinished(BOOL success, NSString *error) {
    YMDownloadNotifyFinishedForGeneration(gYMDownloadGeneration, success, error);
}
static YMDownloadProgressView *gYMDownloadProgressView = nil;

@implementation YMProgressMeter

- (instancetype)init {
    self = [super init];
    if (self) {
        _startedAt = [NSDate timeIntervalSinceReferenceDate];
        _lastSample = _startedAt;
    }
    return self;
}

- (void)observeBytes:(unsigned long long)bytes {
    if (bytes < self.lastBytes) {
        // A new phase (e.g. the next audio track) restarted its byte counter.
        self.lastBytes = bytes;
        self.lastSample = [NSDate timeIntervalSinceReferenceDate];
        return;
    }
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    NSTimeInterval dt = now - self.lastSample;
    if (dt >= 0.4) {
        if (bytes >= self.lastBytes) {
            double rate = (double)(bytes - self.lastBytes) / dt;
            if (self.smoothedBytesPerSecond > 0) {
                rate = rate * 0.3 + self.smoothedBytesPerSecond * 0.7;
            }
            self.smoothedBytesPerSecond = rate;
        }
        self.lastBytes = bytes;
        self.lastSample = now;
    }
}

- (NSString *)statusCaptionForCompletedBytes:(unsigned long long)completedBytes {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (self.expectedTotal > 0 && completedBytes > 0) {
        unsigned long long done = completedBytes > self.expectedTotal ? self.expectedTotal : completedBytes;
        [parts addObject:[NSString stringWithFormat:@"%@ / %@",
                          [YMDownloadHelpers byteCountString:done], [YMDownloadHelpers byteCountString:self.expectedTotal]]];
    }
    if (self.smoothedBytesPerSecond > 1024) {
        NSByteCountFormatter *fmt = [NSByteCountFormatter new];
        fmt.countStyle = NSByteCountFormatterCountStyleFile;
        fmt.allowedUnits = NSByteCountFormatterUseKB | NSByteCountFormatterUseMB;
        [parts addObject:[NSString stringWithFormat:@"%@/s",
                          [fmt stringFromByteCount:(long long)self.smoothedBytesPerSecond]]];
    }
    self.remaining = [self remainingStringForCompletedBytes:completedBytes];
    if (self.remaining) [parts addObject:self.remaining];
    return [parts componentsJoinedByString:@" · "];
}

- (NSString *)remainingStringForCompletedBytes:(unsigned long long)completedBytes {
    if (self.expectedTotal == 0 || self.smoothedBytesPerSecond <= 1024 || completedBytes >= self.expectedTotal) return nil;
    NSTimeInterval seconds = (double)(self.expectedTotal - completedBytes) / self.smoothedBytesPerSecond;
    static NSDateComponentsFormatter *fmt; static dispatch_once_t once;
    dispatch_once(&once, ^{
        fmt = [NSDateComponentsFormatter new];
        fmt.unitsStyle = NSDateComponentsFormatterUnitsStyleAbbreviated;
        fmt.allowedUnits = NSCalendarUnitHour | NSCalendarUnitMinute | NSCalendarUnitSecond;
        fmt.maximumUnitCount = 2;
        fmt.includesTimeRemainingPhrase = YES;
    });
    @synchronized (fmt) { return [fmt stringFromTimeInterval:MAX(1, round(seconds))]; }
}

- (double)averageBytesPerSecondFor:(unsigned long long)bytes {
    NSTimeInterval dt = [NSDate timeIntervalSinceReferenceDate] - self.startedAt;
    if (dt > 0) return (double)bytes / dt;
    return 0;
}

@end

#pragma mark - Notifications

void YouModSendToast(NSString *message) {
    [YouModPillView showInView:sbGetNotificationParent() message:message buttonTitle:nil action:nil duration:3.0];
}

void YouModSendSuccess(NSString *message) {
    [YouModPillView showSuccessInView:sbGetNotificationParent() message:message duration:3.0];
}

void YouModSendError(NSString *message) {
    [YouModPillView showErrorInView:sbGetNotificationParent() message:message duration:4.0];
}

#pragma mark - File helpers

NSString *YouModSanitizedFileName(NSString *name) {
    NSString *out = @"YouTube Video";
    if (name.length > 0) {
        NSMutableCharacterSet *bad = [NSMutableCharacterSet characterSetWithCharactersInString:@"/\\?%*|\"<>:"];
        [bad formUnionWithCharacterSet:NSCharacterSet.newlineCharacterSet];
        NSString *joined = [[name componentsSeparatedByCharactersInSet:bad] componentsJoinedByString:@" "];
        NSString *trimmed = [joined stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        while ([trimmed containsString:@"  "]) {
            trimmed = [trimmed stringByReplacingOccurrencesOfString:@"  " withString:@" "];
        }
        if (trimmed.length >= 121) {
            // Keep a trailing " [videoID]" tag: the queue verifies the
            // finished download by that suffix, and truncating it off a
            // long title made a saved file look missing.
            NSRange tag = [trimmed rangeOfString:@" \\[A-Za-z0-9_-]{11}\\]$" options:NSRegularExpressionSearch];
            trimmed = tag.location == NSNotFound
                ? [trimmed substringToIndex:120]
                : [[trimmed substringToIndex:120 - (trimmed.length - tag.location)]
                   stringByAppendingString:[trimmed substringFromIndex:tag.location]];
        }
        out = trimmed.length > 0 ? trimmed : @"YouTube Video";
    }
    return out;
}

NSURL *YouModDownloadsDirectoryURL(void) {
    NSURL *docs = [[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
    NSURL *dir = [docs URLByAppendingPathComponent:@"YouMod_Downloads" isDirectory:YES];
    [[NSFileManager defaultManager] createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

NSURL *YouModUniqueFileURL(NSString *fileName, NSString *extension) {
    NSString *base = YouModSanitizedFileName(fileName);
    NSURL *dir = YouModDownloadsDirectoryURL();
    NSURL *url = [dir URLByAppendingPathComponent:[base stringByAppendingPathExtension:extension]];
    if ([[NSFileManager defaultManager] fileExistsAtPath:url.path]) {
        NSUInteger n = 2;
        do {
            NSString *numbered = [NSString stringWithFormat:@"%@ %lu", base, (unsigned long)n];
            url = [dir URLByAppendingPathComponent:[numbered stringByAppendingPathExtension:extension]];
            n++;
        } while ([[NSFileManager defaultManager] fileExistsAtPath:url.path]);
    }
    return url;
}

NSURL *YouModTemporaryFileURL(NSString *extension) {
    NSString *name = [[NSUUID.UUID.UUIDString stringByAppendingPathExtension:extension] copy];
    return [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:name]];
}

#pragma mark - Caption sidecars (dual captions in downloaded files)

// Next to the muxed-in subtitle tracks, every downloaded caption track is
// also kept as a sidecar the library player can draw as two overlay rows:
//   <basename>.<lang>.vtt          one per track (lang lowercased,
//                                   "-2", "-3" appended on a same-lang clash)
//   <basename>.ymcaptions.json     {"version":1,"tracks":[{"file":...,
//                                   "lang":...,"name":...,"role":...}]}
// role is "original" (bottom row), "translation" (top row) or "extra"
// (selected in the sheet beyond the two rows). The manifest is written
// last, so its presence means the VTT files are complete; without it the
// player falls back to scanning for <basename>.<lang>.vtt.
static const void *kYMCaptionRoleKey = &kYMCaptionRoleKey;

static void YMSetCaptionRole(YMCaptionTrack *track, NSString *role) {
    objc_setAssociatedObject(track, kYMCaptionRoleKey, role, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
static NSString *YMCaptionPresetRole(YMCaptionTrack *track) {
    return objc_getAssociatedObject(track, kYMCaptionRoleKey);
}
static NSString *YMCaptionRole(YMCaptionTrack *track) {
    return YMCaptionPresetRole(track) ?: @"extra";
}

static NSString *YMSidecarSanitizedLang(NSString *code) {
    NSMutableString *out = [NSMutableString string];
    for (NSUInteger i = 0; i < code.length; i++) {
        unichar c = [code characterAtIndex:i];
        if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-')
            [out appendFormat:@"%C", c];
        else if (c >= 'A' && c <= 'Z')
            [out appendFormat:@"%C", (unichar)(c + 32)];
        else
            [out appendString:@"-"];
    }
    while ([out hasPrefix:@"-"]) [out deleteCharactersInRange:NSMakeRange(0, 1)];
    while ([out hasSuffix:@"-"]) [out deleteCharactersInRange:NSMakeRange(out.length - 1, 1)];
    return out.length > 0 ? out : @"und";
}

static NSURL *YMSidecarManifestURL(NSURL *videoURL) {
    NSString *name = [videoURL.lastPathComponent.stringByDeletingPathExtension
        stringByAppendingString:@".ymcaptions.json"];
    return [videoURL.URLByDeletingLastPathComponent URLByAppendingPathComponent:name];
}

// "<basename>.<lang>.vtt" with a plausible lang ("en", "zh-hans", "en-2").
// The no-extra-dot rule keeps "Foo.bar.en.vtt" (sidecar of Foo.bar.mp4)
// from being claimed by Foo.mp4.
static NSString *YMSidecarLangFromFileName(NSString *fileName, NSString *basename) {
    NSString *prefix = [basename stringByAppendingString:@"."];
    if (fileName.length <= prefix.length + 4 ||
        ![fileName hasPrefix:prefix] || ![fileName.lowercaseString hasSuffix:@".vtt"]) return nil;
    NSString *lang = [fileName substringWithRange:
        NSMakeRange(prefix.length, fileName.length - prefix.length - 4)];
    NSArray<NSString *> *parts = [lang componentsSeparatedByString:@"-"];
    for (NSUInteger i = 0; i < parts.count; i++) {
        NSString *part = parts[i];
        if (i == 0 ? (part.length < 2 || part.length > 3) : (part.length < 1 || part.length > 8))
            return nil;
        for (NSUInteger j = 0; j < part.length; j++) {
            unichar c = [part characterAtIndex:j];
            BOOL letter = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
            BOOL digit = c >= '0' && c <= '9';
            if (i == 0 ? !letter : !(letter || digit)) return nil;
        }
    }
    return lang.lowercaseString;
}

static NSArray<NSDictionary *> *YMSidecarScannedTracks(NSURL *videoURL) {
    NSString *basename = videoURL.lastPathComponent.stringByDeletingPathExtension;
    NSMutableArray<NSDictionary *> *tracks = [NSMutableArray array];
    for (NSString *name in [[NSFileManager defaultManager]
            contentsOfDirectoryAtPath:videoURL.URLByDeletingLastPathComponent.path error:nil]) {
        NSString *lang = YMSidecarLangFromFileName(name, basename);
        if (!lang) continue;
        [tracks addObject:@{
            @"path": [videoURL.URLByDeletingLastPathComponent.path stringByAppendingPathComponent:name],
            @"lang": lang, @"name": @"", @"role": @"extra",
        }];
    }
    [tracks sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"path"] compare:b[@"path"]];
    }];
    return tracks;
}

static NSArray<NSDictionary *> *YMSidecarManifestTracks(NSURL *videoURL) {
    NSData *data = [NSData dataWithContentsOfURL:YMSidecarManifestURL(videoURL)];
    NSDictionary *manifest = data.length
        ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![manifest isKindOfClass:[NSDictionary class]] ||
        ![manifest[@"tracks"] isKindOfClass:[NSArray class]]) return @[];
    NSString *basename = videoURL.lastPathComponent.stringByDeletingPathExtension;
    NSMutableArray<NSDictionary *> *tracks = [NSMutableArray array];
    for (NSDictionary *entry in manifest[@"tracks"]) {
        if (![entry isKindOfClass:[NSDictionary class]]) continue;
        NSString *file = entry[@"file"];
        // Plain sibling file name only: a manifest must never point the
        // player (or delete/rename) outside the video's folder.
        if (![file isKindOfClass:[NSString class]] || [file containsString:@"/"] ||
            !YMSidecarLangFromFileName(file, basename)) continue;
        NSString *path = [videoURL.URLByDeletingLastPathComponent.path
            stringByAppendingPathComponent:file];
        if (![[NSFileManager defaultManager] fileExistsAtPath:path]) continue;
        [tracks addObject:@{
            @"path": path,
            @"lang": [entry[@"lang"] isKindOfClass:[NSString class]]
                ? YMSidecarSanitizedLang(entry[@"lang"]) : YMSidecarLangFromFileName(file, basename),
            @"name": [entry[@"name"] isKindOfClass:[NSString class]] ? entry[@"name"] : @"",
            @"role": [entry[@"role"] isKindOfClass:[NSString class]] ? entry[@"role"] : @"extra",
        }];
    }
    return tracks;
}

// Sidecar tracks for the library player: manifest first (it carries the
// row roles), directory scan when there is no usable manifest.
NSArray<NSDictionary *> *YMSidecarCaptionTracksForVideoURL(NSURL *videoURL) {
    if (!videoURL) return @[];
    NSArray<NSDictionary *> *tracks = YMSidecarManifestTracks(videoURL);
    return tracks.count > 0 ? tracks : YMSidecarScannedTracks(videoURL);
}

// Every sidecar file belonging to the video (manifest entries plus scan
// hits), for delete/rename so orphans do not survive either operation.
static NSArray<NSDictionary *> *YMSidecarAllTracks(NSURL *videoURL) {
    NSMutableDictionary<NSString *, NSDictionary *> *byPath = [NSMutableDictionary dictionary];
    for (NSDictionary *track in YMSidecarScannedTracks(videoURL)) byPath[track[@"path"]] = track;
    for (NSDictionary *track in YMSidecarManifestTracks(videoURL)) byPath[track[@"path"]] = track;
    return byPath.allValues;
}

// Sidecars are keyed by basename only, so Foo.mp4 and Foo.mkv share
// Foo.<lang>.vtt, the manifest and the thumbnail. While another media
// file with the same basename lives in the folder, those files are its
// too: delete must keep them, rename must copy instead of move, and a
// rename onto an owned basename must not overwrite the owner's sidecars.
BOOL YMDownloadBasenameHasOtherMediaFile(NSURL *videoURL) {
    if (!videoURL) return NO;
    static NSSet<NSString *> *mediaExts;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        mediaExts = [NSSet setWithObjects:@"mp4", @"mkv", @"m4a", @"mka", nil];
    });
    NSString *basename = videoURL.lastPathComponent.stringByDeletingPathExtension;
    for (NSString *name in [[NSFileManager defaultManager]
            contentsOfDirectoryAtPath:videoURL.URLByDeletingLastPathComponent.path error:nil]) {
        if (![mediaExts containsObject:name.pathExtension.lowercaseString]) continue;
        if ([name isEqualToString:videoURL.lastPathComponent]) continue;
        if ([name.stringByDeletingPathExtension caseInsensitiveCompare:basename] == NSOrderedSame)
            return YES;
    }
    return NO;
}

void YMDeleteSidecarCaptionsForVideoURL(NSURL *videoURL) {
    if (!videoURL) return;
    // A sibling Foo.mkv still uses these sidecars; the last file with
    // this basename takes them with it.
    if (YMDownloadBasenameHasOtherMediaFile(videoURL)) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSDictionary *track in YMSidecarAllTracks(videoURL))
        [fm removeItemAtPath:track[@"path"] error:nil];
    [fm removeItemAtURL:YMSidecarManifestURL(videoURL) error:nil];
}

void YMMoveSidecarCaptionsForVideoURL(NSURL *oldVideoURL, NSURL *newVideoURL) {
    if (!oldVideoURL || !newVideoURL) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *oldBase = oldVideoURL.lastPathComponent.stringByDeletingPathExtension;
    NSString *newBase = newVideoURL.lastPathComponent.stringByDeletingPathExtension;
    // The media file itself is already at newVideoURL (rename moves it
    // first), so same-basename media at the old name is a sibling that
    // keeps the originals, and at the new name is another file whose
    // sidecars this rename must not clobber.
    BOOL keepOriginals = YMDownloadBasenameHasOtherMediaFile(oldVideoURL);
    BOOL targetOwned = YMDownloadBasenameHasOtherMediaFile(newVideoURL);
    BOOL targetHasSidecars = YMSidecarAllTracks(newVideoURL).count > 0 ||
        [fm fileExistsAtPath:YMSidecarManifestURL(newVideoURL).path];
    if (targetOwned && targetHasSidecars) {
        // The renamed file shares the target basename's sidecars as they
        // are. Ours stay with the old sibling, or are orphans to clean
        // up so they can't attach to a future file with the old name.
        if (!keepOriginals) YMDeleteSidecarCaptionsForVideoURL(oldVideoURL);
        return;
    }
    NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
    for (NSDictionary *track in YMSidecarAllTracks(oldVideoURL)) {
        NSString *oldName = [track[@"path"] lastPathComponent];
        NSString *newName = [newBase stringByAppendingString:
            [oldName substringFromIndex:oldBase.length]];
        NSString *newPath = [newVideoURL.URLByDeletingLastPathComponent.path
            stringByAppendingPathComponent:newName];
        [fm removeItemAtPath:newPath error:nil];   // stale orphan at the target
        BOOL ok = keepOriginals
            ? [fm copyItemAtPath:track[@"path"] toPath:newPath error:nil]
            : [fm moveItemAtPath:track[@"path"] toPath:newPath error:nil];
        if (!ok) {
            YMDownloadLog("sidecar move failed: %{public}@", oldName);
            continue;
        }
        [entries addObject:@{@"file": newName, @"lang": track[@"lang"] ?: @"und",
                             @"name": track[@"name"] ?: @"", @"role": track[@"role"] ?: @"extra"}];
    }
    if (!keepOriginals) [fm removeItemAtURL:YMSidecarManifestURL(oldVideoURL) error:nil];
    if (entries.count == 0) return;
    NSData *json = [NSJSONSerialization dataWithJSONObject:
        @{@"version": @1, @"tracks": entries} options:0 error:nil];
    if (json) [json writeToURL:YMSidecarManifestURL(newVideoURL) atomically:YES];
}

// Copies the fetched VTT temp files next to the finished video and writes
// the manifest. Best effort: a sidecar failure never fails the download.
static void YMWriteSidecarCaptions(NSArray<YMCaptionTrack *> *subtitles, NSURL *outputURL) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *basename = outputURL.lastPathComponent.stringByDeletingPathExtension;
    NSMutableSet<NSString *> *usedNames = [NSMutableSet set];
    NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
    for (YMCaptionTrack *track in subtitles) {
        if (!track.localURL || ![fm fileExistsAtPath:track.localURL.path]) continue;
        NSString *lang = YMSidecarSanitizedLang(track.languageCode);
        NSString *fileName = [NSString stringWithFormat:@"%@.%@.vtt", basename, lang];
        for (NSUInteger n = 2; [usedNames containsObject:fileName]; n++)
            fileName = [NSString stringWithFormat:@"%@.%@-%lu.vtt", basename, lang, (unsigned long)n];
        [usedNames addObject:fileName];
        NSURL *dest = [outputURL.URLByDeletingLastPathComponent URLByAppendingPathComponent:fileName];
        [fm removeItemAtURL:dest error:nil];
        if (![fm copyItemAtURL:track.localURL toURL:dest error:nil]) {
            YMDownloadLog("sidecar copy failed: %{public}@", fileName);
            continue;
        }
        [entries addObject:@{@"file": fileName, @"lang": lang,
                             @"name": track.name ?: @"", @"role": YMCaptionRole(track)}];
    }
    if (entries.count == 0) return;
    NSData *json = [NSJSONSerialization dataWithJSONObject:
        @{@"version": @1, @"tracks": entries} options:0 error:nil];
    if (json && ![json writeToURL:YMSidecarManifestURL(outputURL) atomically:YES])
        YMDownloadLog("sidecar manifest write failed for %{public}@", outputURL.lastPathComponent);
}

#pragma mark - Photos and sharing

void YouModRequestPhotoAccess(void (^completion)(BOOL granted)) {
    [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelReadWrite handler:^(PHAuthorizationStatus status) {
        completion(status == PHAuthorizationStatusAuthorized || status == PHAuthorizationStatusLimited);
    }];
}

void YouModSaveVideoToPhotos(NSURL *fileURL, UIViewController *presenter, void (^completion)(BOOL success, NSError *error)) {
    YouModRequestPhotoAccess(^(BOOL granted) {
        if (!granted) {
            completion(NO, [NSError errorWithDomain:@"YouMod" code:1
                                           userInfo:@{NSLocalizedDescriptionKey: @"Photos access denied"}]);
            return;
        }
        [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
            [PHAssetCreationRequest creationRequestForAssetFromVideoAtFileURL:fileURL];
        } completionHandler:^(BOOL success, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(success, error);
            });
        }];
    });
}

void YouModShareItem(id item, UIViewController *presenter, UIView *sourceView) {
    if (!item || !presenter) return;
    UIActivityViewController *vc = [[UIActivityViewController alloc] initWithActivityItems:@[item] applicationActivities:nil];
    [YMHelpers configureSharePopover:vc sourceView:sourceView ?: presenter.view];
    [presenter presentViewController:vc animated:YES completion:nil];
}

void YouModShareFile(NSURL *fileURL, UIViewController *presenter, UIView *sourceView) {
    YouModShareItem(fileURL, presenter, sourceView);
}

BOOL YouModFileIsPhotosCompatible(NSURL *fileURL) {
    if (![fileURL.pathExtension.lowercaseString isEqualToString:@"mp4"]) return NO;
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:fileURL options:nil];
    AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    if (track && track.isPlayable) return asset.isPlayable;
    return NO;
}

void YouModHandlePostDownloadFile(NSURL *fileURL, BOOL isVideo, YMDownloadDestination destination, UIViewController *presenter) {
    if (!fileURL) return;
    BOOL wantsPhotos = destination == YMDownloadDestinationPhotos && isVideo && YouModFileIsPhotosCompatible(fileURL);
    if (wantsPhotos) {
        YouModSaveVideoToPhotos(fileURL, presenter, ^(BOOL success, NSError *error) {
            if (success) {
                // Keep only the Photos copy; otherwise it also shows up in the download library.
                [[NSFileManager defaultManager] removeItemAtURL:fileURL error:nil];
                YouModSendSuccess(LOC(@"SAVED_TO_PHOTOS"));
            } else {
                YouModSendError(error.localizedDescription ?: LOC(@"CANNOT_SAVE_TO_PHOTOS"));
            }
        });
    } else {
        YouModSendSuccess(LOC(@"DOWNLOAD_COMPLETED"));
    }
}

void YouModHandlePostDownloadImage(UIImage *image, UIViewController *presenter) {
    if (!image) return;
    YouModRequestPhotoAccess(^(BOOL granted) {
        if (!granted) {
            YouModSendError(LOC(@"PHOTO_ACCESS_DENINED"));
            return;
        }
        [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
            [PHAssetChangeRequest creationRequestForAssetFromImage:image];
        } completionHandler:^(BOOL success, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (success) {
                    YouModSendSuccess(LOC(@"SAVED_TO_PHOTOS"));
                } else {
                    YouModSendError(error.localizedDescription ?: LOC(@"SAVE_FAILED"));
                    YouModShareItem(image, presenter, nil);
                }
            });
        }];
    });
}

#pragma mark - Download path

// Download helpers: logging, file naming/dedup, failure cleanup, thumbnail and
// library side effects, and the mux-and-finish flow.
@implementation YMDownloadHelpers

+ (os_log_t)logHandle {
    static os_log_t handle; static dispatch_once_t once;
    dispatch_once(&once, ^{ handle = os_log_create("dev.water888.youmod", "download"); });
    return handle;
}

+ (NSString *)byteCountString:(unsigned long long)bytes {
    if (bytes < 1) return @"0 B";
    NSByteCountFormatter *fmt = [NSByteCountFormatter new];
    fmt.countStyle = NSByteCountFormatterCountStyleFile;
    return [fmt stringFromByteCount:(long long)bytes];
}

+ (NSString *)duplicateSuffix:(NSString *)fileName {
    NSString *base = YouModSanitizedFileName(fileName);
    NSRange range = [base rangeOfString:@" \\[[A-Za-z0-9_-]{11}\\]$" options:NSRegularExpressionSearch];
    return range.location == NSNotFound ? nil : [base substringFromIndex:range.location];
}

+ (void)failWithMessage:(NSString *)message temporaries:(NSArray<NSURL *> *)temporaries {
    [self failWithMessage:message temporaries:temporaries generation:gYMDownloadGeneration];
}

// Generation-checked failure: a stale leg (cancelled, superseded) must
// not clear the next download's busy/progress or report into its handler.
// Temporaries of a stale leg are left alone too — track files are keyed
// by video+itag and may already belong to a retry of the same video.
+ (void)failWithMessage:(NSString *)message temporaries:(NSArray<NSURL *> *)temporaries
             generation:(NSUInteger)generation {
    if (generation != gYMDownloadGeneration) return;
    for (NSURL *url in temporaries) {
        [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
    }
    if ([message isEqualToString:@"cancelled"]) return;
    if (!gYMDownloadBusy) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (generation != gYMDownloadGeneration) return;
        gYMDownloadBusy = NO;
        [gYMDownloadProgressView dismiss];
        gYMDownloadProgressView = nil;
        if (!gYMDownloadQuietFailure) YouModSendError(message ?: LOC(@"DOWNLOAD_FAILED"));
        gYMDownloadQuietFailure = NO;
    });
    YMDownloadNotifyFinishedForGeneration(generation, NO, message ?: LOC(@"DOWNLOAD_FAILED"));
}

+ (void)saveThumbnail:(NSURL *)thumbnailURL alongsideVideo:(NSURL *)videoOutputURL {
    if (!thumbnailURL || !videoOutputURL) return;
    NSURL *dest = [[videoOutputURL URLByDeletingPathExtension] URLByAppendingPathExtension:@"jpg"];
    [[NSURLSession.sharedSession dataTaskWithURL:thumbnailURL completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (data.length > 0) [data writeToURL:dest atomically:YES];
    }] resume];
}

+ (void)recordLibraryDownloadTypeForFileURL:(NSURL *)fileURL isShorts:(BOOL)isShorts {
    if (!fileURL || !isShorts) return;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSMutableDictionary *metadata = [[defaults dictionaryForKey:@"YouModDownloadLibraryMetadata"] mutableCopy] ?: [NSMutableDictionary dictionary];
    NSString *key = fileURL.lastPathComponent;
    NSMutableDictionary *entry = [metadata[key] mutableCopy] ?: [NSMutableDictionary dictionary];
    entry[@"shorts"] = @YES;
    metadata[key] = entry;
    [defaults setObject:metadata forKey:@"YouModDownloadLibraryMetadata"];
}

+ (void)muxAndFinishWithVideoURL:(NSURL *)videoURL audioURLs:(NSArray<NSURL *> *)audioURLs subtitles:(NSArray<YMCaptionTrack *> *)subtitles
                        fileName:(NSString *)fileName video:(YMFormat *)video audioFormats:(NSArray<YMFormat *> *)audioFormats
                     destination:(YMDownloadDestination)destination thumbnailURL:(NSURL *)thumbnailURL isShorts:(BOOL)isShorts presenter:(UIViewController *)presenter {
    // Callers reach here only inside their own generation (checked at
    // every hand-off in YMDownloadStart), so the current one is ours.
    NSUInteger generation = gYMDownloadGeneration;
    NSMutableArray<NSURL *> *temporaries = [NSMutableArray array];
    if (videoURL) [temporaries addObject:videoURL];
    [temporaries addObjectsFromArray:audioURLs];
    for (YMCaptionTrack *t in subtitles) {
        if (t.localURL) [temporaries addObject:t.localURL];
    }
    BOOL audioOK = YES;
    for (YMFormat *track in audioFormats) {
        if (!YMCodecIsApplePlayable(track.codec, NO)) {
            audioOK = NO;
            break;
        }
    }
    // Maximum quality keeps the original codecs in MKV/MKA (stream copy,
    // played in-app by MobileVLCKit); only the compatible MP4 option muxes
    // into MP4/M4A. Photos always needs the compatible container.
    // Exception: HDR that AVPlayer can decode in hardware goes to MP4 even
    // in maximum mode (same codecs, stream copy) — libVLC on iOS only
    // tone-maps HDR to SDR, AVPlayer gives real EDR HDR.
    BOOL maximumMode = INTFORVAL(DownloadFormatMode) == 1 &&
        destination != YMDownloadDestinationPhotos;
    BOOL hdrDirect = video.isHDR && YMCodecIsDirectlyPlayable(video.codec, YES) && audioOK;
    NSString *ext = video
        ? (((!maximumMode || hdrDirect) && YMCodecIsDirectlyPlayable(video.codec, YES) && audioOK) ? @"mp4" : @"mkv")
        : ((!maximumMode && audioOK) ? @"m4a" : @"mka");
    __block NSURL *output = nil;
    unsigned long long totalBytes = 0;
    for (NSURL *url in (@[videoURL ?: (id)[NSNull null]])) {
        if (![url isKindOfClass:[NSURL class]]) continue;
        totalBytes += [[[[NSFileManager defaultManager] attributesOfItemAtPath:url.path error:nil]
                        objectForKeyedSubscript:NSFileSize] unsignedLongLongValue];
    }
    for (NSURL *url in audioURLs) {
        totalBytes += [[[[NSFileManager defaultManager] attributesOfItemAtPath:url.path error:nil]
                        objectForKeyedSubscript:NSFileSize] unsignedLongLongValue];
    }
    YMDownloadLog("fetched %llu bytes at %.0f KB/s average",
                  totalBytes, [gYMDownloadMeter averageBytesPerSecondFor:totalBytes] * 0.0009765625);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (generation != gYMDownloadGeneration) return;
        [gYMDownloadProgressView updateProgress:1.0 title:LOC(@"MERGING_VID") subtitle:nil];
    });
    // Finalization ladder: a mux failure at 100% must not dead-end a
    // complete download. Retry without muxed subtitles (sidecars are
    // still written), then in the Matroska container, which accepts
    // every codec pair MP4 rejects. Tracks/partials are kept throughout,
    // so even a later manual Retry only redoes this merging.
    NSMutableArray<NSDictionary *> *attempts = [NSMutableArray arrayWithObject:@{@"ext": ext, @"subs": @YES}];
    if (subtitles.count > 0) [attempts addObject:@{@"ext": ext, @"subs": @NO}];
    NSString *altExt = video ? @"mkv" : @"mka";
    if (![ext isEqualToString:altExt]) {
        [attempts addObject:@{@"ext": altExt, @"subs": @(subtitles.count > 0)}];
        if (subtitles.count > 0) [attempts addObject:@{@"ext": altExt, @"subs": @NO}];
    }
    __block void (^runAttempt)(NSUInteger);
    runAttempt = ^(NSUInteger attemptIndex) {
    NSDictionary *attempt = attempts[attemptIndex];
    output = YouModUniqueFileURL(fileName, attempt[@"ext"]);
    NSArray<YMCaptionTrack *> *attemptSubtitles = [attempt[@"subs"] boolValue] ? subtitles : @[];
    YMDownloadLog("finalize: mux attempt %lu/%lu ext=%{public}@ subtitles=%lu -> %{public}@",
                  (unsigned long)attemptIndex + 1, (unsigned long)attempts.count,
                  attempt[@"ext"], (unsigned long)attemptSubtitles.count, output.lastPathComponent);
    YMFFmpegMuxTracks(videoURL, audioURLs, audioFormats, attemptSubtitles, output, ^(BOOL success, NSString *failure) {
        // Success is only success with a real file on disk.
        unsigned long long outputBytes = success
            ? [[[NSFileManager defaultManager] attributesOfItemAtPath:output.path error:nil][NSFileSize]
               unsignedLongLongValue] : 0;
        if (success && outputBytes == 0) {
            success = NO;
            failure = LOC(@"DOWNLOAD_FAILED");
        }
        YMDownloadLog("finalize: mux attempt %lu %{public}s (%llu bytes)%{public}@",
                      (unsigned long)attemptIndex + 1, success ? "ok" : "FAILED", outputBytes,
                      success ? @"" : [@" — " stringByAppendingString:failure ?: @"?"]);
        if (!success && attemptIndex + 1 < attempts.count
                && generation == gYMDownloadGeneration) {
            [[NSFileManager defaultManager] removeItemAtURL:output error:nil];
            runAttempt(attemptIndex + 1);
            return;
        }
        if (!success) {
            failure = LOC(@"DOWNLOAD_MUX_FAILED");
            if ([failure isEqualToString:@"DOWNLOAD_MUX_FAILED"])
                failure = @"Downloaded, but the file could not be saved. Retry only redoes merging, without re-downloading.";
        }
        runAttempt = nil;   // ladder done; break the block retain cycle
        // A muxed file whose video track is seconds long under a full-length
        // audio track is a broken download, not a success (lost segment
        // parts once produced exactly that). MKV may not parse via
        // AVURLAsset; then this check is skipped, SABR byte validation
        // already ran before the mux.
        BOOL videoTruncated = NO;
        if (success && video) {
            AVURLAsset *asset = [AVURLAsset URLAssetWithURL:output options:nil];
            AVAssetTrack *videoTrack = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
            AVAssetTrack *audioTrack = [asset tracksWithMediaType:AVMediaTypeAudio].firstObject;
            if (videoTrack && audioTrack) {
                double videoSeconds = CMTimeGetSeconds(videoTrack.timeRange.duration);
                double audioSeconds = CMTimeGetSeconds(audioTrack.timeRange.duration);
                // Only a gross truncation counts: legitimate outros/dubs
                // differ by seconds, a lost-segment video by most of it.
                if (audioSeconds > 10 && videoSeconds == videoSeconds && videoSeconds > 0
                    && videoSeconds < audioSeconds - 10.0 && videoSeconds < audioSeconds * 0.9) {
                    videoTruncated = YES;
                    success = NO;
                    failure = LOC(@"DOWNLOAD_FAILED");
                    YMDownloadLog("mux rejected: video %.1fs vs audio %.1fs", videoSeconds, audioSeconds);
                }
            }
        }
        // The whole finish runs on the main queue, serialized with
        // Cancel and the next start: the generation check below and
        // every side effect after it are atomic with respect to both.
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != gYMDownloadGeneration) {
                // Cancelled (or superseded) while muxing: ffmpeg has
                // already written the output, so remove it. Sidecars
                // and thumbnail were never written by this leg, and
                // track temporaries stay — keyed by video+itag, a
                // retry may own them now.
                [[NSFileManager defaultManager] removeItemAtURL:output error:nil];
                for (YMCaptionTrack *t in subtitles)
                    if (t.localURL) [[NSFileManager defaultManager] removeItemAtURL:t.localURL error:nil];
                return;
            }
            if (success) {
                YMDownloadLog("finalize: saved to library %{public}@", output.lastPathComponent);
                BOOL toPhotos = destination == YMDownloadDestinationPhotos && video && YouModFileIsPhotosCompatible(output);
                // Sidecars only for a file that stays in the library; the VTT
                // temp files are deleted right below, so copy them out first.
                // (A Photos download that falls back to the library keeps them.)
                if (video && !toPhotos && subtitles.count > 0)
                    YMWriteSidecarCaptions(subtitles, output);
                [YMSABR clearPartialsForTrackFiles:temporaries];
                for (NSURL *url in temporaries) {
                    [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
                }
                if (video && !toPhotos) [YMDownloadHelpers saveThumbnail:thumbnailURL alongsideVideo:output];
                if (!toPhotos) [YMDownloadHelpers recordLibraryDownloadTypeForFileURL:output isShorts:(isShorts && video != nil)];
                gYMDownloadBusy = NO;
                [gYMDownloadProgressView dismiss];
                gYMDownloadProgressView = nil;
                if (output) YouModHandlePostDownloadFile(output, video != nil, destination, presenter);
                YMDownloadNotifyFinishedForGeneration(generation, YES, nil);
            } else if (videoTruncated) {
                // The video track file itself is short: discard it and its
                // resume state so Retry re-downloads video; audio is kept.
                [[NSFileManager defaultManager] removeItemAtURL:output error:nil];
                if (videoURL) {
                    [YMSABR clearPartialsForTrackFiles:@[videoURL]];
                    [[NSFileManager defaultManager] removeItemAtURL:videoURL error:nil];
                }
                [YMDownloadHelpers failWithMessage:(failure ?: LOC(@"DOWNLOAD_FAILED"))
                                       temporaries:@[] generation:generation];
            } else {
                // Keep the downloaded tracks: retry resumes at the mux.
                // The half-written output must go, or it pollutes the
                // library and forces the retry onto a numbered name.
                [[NSFileManager defaultManager] removeItemAtURL:output error:nil];
                YMDownloadLog("finalize: FAILED, tracks kept for mux-only retry");
                [YMDownloadHelpers failWithMessage:(failure ?: LOC(@"DOWNLOAD_FAILED"))
                                       temporaries:@[] generation:generation];
            }
        });
    });
    };
    runAttempt(0);
}

+ (NSArray<NSURL *> *)existingDownloadsForFileName:(NSString *)fileName {
    NSString *suffix = [YMDownloadHelpers duplicateSuffix:fileName];
    if (!suffix) return @[];
    NSSet<NSString *> *exts = [NSSet setWithObjects:@"mp4", @"mkv", @"m4a", @"mka", nil];
    NSMutableArray<NSURL *> *matches = [NSMutableArray array];
    for (NSURL *url in [[NSFileManager defaultManager] contentsOfDirectoryAtURL:YouModDownloadsDirectoryURL()
                                                     includingPropertiesForKeys:nil
                                                                        options:NSDirectoryEnumerationSkipsHiddenFiles
                                                                          error:nil]) {
        NSString *base = url.lastPathComponent.stringByDeletingPathExtension;
        NSRange tag = [base rangeOfString:suffix options:NSBackwardsSearch];
        NSString *rest = tag.location == NSNotFound ? nil
            : [base substringFromIndex:tag.location + tag.length];
        // Exact tag, or a numbered duplicate ("title [id] 2") from a
        // re-download: both are this video saved in the library.
        BOOL numbered = rest.length > 1 && [rest hasPrefix:@" "]
            && [rest substringFromIndex:1].integerValue > 1
            && [[rest substringFromIndex:1] rangeOfCharacterFromSet:
                NSCharacterSet.decimalDigitCharacterSet.invertedSet].location == NSNotFound;
        if ([exts containsObject:url.pathExtension.lowercaseString] &&
            (tag.location != NSNotFound && (rest.length == 0 || numbered)))
            [matches addObject:url];
    }
    return matches;
}

@end

void YMDownloadCancel(void) {
    if (!gYMDownloadBusy) return;
    [YMSABR cancelCurrent];
    // Notify first (consumes this job's handler synchronously), then
    // bump the generation so every in-flight leg of this download —
    // caption fetch, extra audio, mux — drops its result instead of
    // finishing into the next job. The mux itself cannot be killed;
    // its completion deletes the output it wrote (see muxAndFinish).
    YMDownloadNotifyFinishedForGeneration(gYMDownloadGeneration, NO, LOC(@"DOWNLOAD_CANCELLED"));
    gYMDownloadBusy = NO;
    gYMDownloadGeneration++;
    gYMDownloadQuietFailure = NO;
    [gYMDownloadProgressView dismiss];
    gYMDownloadProgressView = nil;
    YouModSendToast(LOC(@"DOWNLOAD_CANCELLED"));
}

// Which caption tracks a video download carries, and in which row role.
// Sheet-selected tracks always come along. With dual captions on and a
// translation language picked, both rows are ensured: a missing
// translation is added as the real track in that language when the
// video's own track list is known (playing video, or the queue job's
// resolved response), otherwise as timedtext auto-translation (&tlang=)
// of the original track, exactly like the online overlay; a missing
// original is added from that same track list. Added tracks are muxed
// in and sidecar'd like selected ones. Any failure here only loses a
// caption row, never the download. Roles already assigned by an earlier
// plan pass (the queue plans at job start, YMDownloadStart re-plans)
// win over the heuristics, so re-planning cannot swap the rows.
static NSArray<YMCaptionTrack *> *YMDownloadCaptionPlanWithTracks(NSArray<YMCaptionTrack *> *selected,
                                                                   NSArray<YMCaptionTrack *> *playerTracks,
                                                                   NSString *activeLang) {
    NSString *target = IS_ENABLED(DualCaptions) ? YMDualTargetLanguageCode() : nil;
    NSMutableArray<YMCaptionTrack *> *plan = [NSMutableArray array];
    for (YMCaptionTrack *track in selected) {
        if (track.vttURL.length == 0) continue;
        BOOL duplicate = NO;
        for (YMCaptionTrack *kept in plan)
            if ([kept.vttURL isEqualToString:track.vttURL]) { duplicate = YES; break; }
        if (!duplicate) [plan addObject:track];
    }
    if (!target) {
        // Keep roles an earlier plan pass assigned (dual captions may
        // have been switched off between queue planning and start).
        BOOL preset = NO;
        for (YMCaptionTrack *track in plan)
            if (YMCaptionPresetRole(track)) { preset = YES; break; }
        if (!preset)
            for (NSUInteger i = 0; i < plan.count; i++)
                YMSetCaptionRole(plan[i], i == 0 ? @"original" : @"extra");
        return plan;
    }
    YMCaptionTrack *translation = nil, *original = nil;
    for (YMCaptionTrack *track in plan)
        if ([YMCaptionPresetRole(track) isEqualToString:@"translation"])
            { translation = track; break; }
    if (!translation)
        for (YMCaptionTrack *track in plan)
            if ([YMDualBaseLanguageCode(track.languageCode) isEqualToString:YMDualBaseLanguageCode(target)])
                { translation = track; break; }
    for (YMCaptionTrack *track in plan)
        if (track != translation && [YMCaptionPresetRole(track) isEqualToString:@"original"])
            { original = track; break; }
    if (!original)
        for (YMCaptionTrack *track in plan)
            if (track != translation && activeLang.length > 0 &&
                [track.languageCode isEqualToString:activeLang]) { original = track; break; }
    if (!original)
        for (YMCaptionTrack *track in plan)
            if (track != translation) { original = track; break; }
    if (!translation) {
        YMCaptionTrack *real = nil, *base = original;
        for (YMCaptionTrack *track in playerTracks) {
            if ([YMDualBaseLanguageCode(track.languageCode) isEqualToString:YMDualBaseLanguageCode(target)]) {
                if (!real) real = track;
            } else if (!base && activeLang.length > 0 &&
                       [track.languageCode isEqualToString:activeLang]) {
                base = track;
            }
        }
        if (!base)
            for (YMCaptionTrack *track in playerTracks)
                if (![YMDualBaseLanguageCode(track.languageCode) isEqualToString:YMDualBaseLanguageCode(target)])
                    { base = track; break; }
        if (real && (original || base)) {
            translation = real;
            [plan addObject:real];
        } else if (base) {
            // No real track in the target language: auto-translate the
            // original track with &tlang=, like the online second row.
            YMCaptionTrack *synthesized = [YMCaptionTrack new];
            synthesized.languageCode = target;
            synthesized.name = [[NSLocale currentLocale] localizedStringForLanguageCode:target] ?: target;
            synthesized.vttURL = [NSString stringWithFormat:@"%@&tlang=%@", base.vttURL, target];
            translation = synthesized;
            [plan addObject:synthesized];
        }
    }
    if (!original && playerTracks.count > 0) {
        // Fill in the original row (also the single-track case where the
        // only track already is the target language: original row only).
        for (YMCaptionTrack *track in playerTracks)
            if (track != translation && activeLang.length > 0 &&
                [track.languageCode isEqualToString:activeLang] &&
                ![YMDualBaseLanguageCode(track.languageCode) isEqualToString:YMDualBaseLanguageCode(target)])
                { original = track; break; }
        if (!original)
            for (YMCaptionTrack *track in playerTracks)
                if (track != translation &&
                    ![YMDualBaseLanguageCode(track.languageCode) isEqualToString:YMDualBaseLanguageCode(target)])
                    { original = track; break; }
        if (!original && !translation) original = playerTracks.firstObject;
        if (original && ![plan containsObject:original]) [plan addObject:original];
    }
    for (YMCaptionTrack *track in plan)
        YMSetCaptionRole(track, track == original ? @"original"
            : track == translation ? @"translation" : @"extra");
    return plan;
}

// Plan from the playing video's tracks — but only when it IS this
// download: a queued job for another video must not inherit its
// caption URLs.
static NSArray<YMCaptionTrack *> *YMDownloadCaptionPlan(NSArray<YMCaptionTrack *> *selected,
                                                         NSString *fileName) {
    NSArray<YMCaptionTrack *> *playerTracks = nil;
    NSString *activeLang = nil;
    NSString *videoID = nil;
    NSRange idRange = [fileName rangeOfString:@"\\[([A-Za-z0-9_-]{11})\\]$"
                                      options:NSRegularExpressionSearch];
    if (idRange.location != NSNotFound)
        videoID = [fileName substringWithRange:NSMakeRange(idRange.location + 1, 11)];
    YTPlayerViewController *player = YouModCurrentPlayerViewController;
    NSString *playerVideoID = nil;
    @try { playerVideoID = [player contentVideoID] ?: [player currentVideoID]; } @catch (id ex) {}
    if (videoID.length > 0 && [playerVideoID isEqualToString:videoID]) {
        @try { playerTracks = YMCaptionTracksFromPlayer(player); } @catch (id ex) {}
        @try { activeLang = [[player.activeVideo activeCaptionTrack] languageCode]; } @catch (id ex) {}
    }
    return YMDownloadCaptionPlanWithTracks(selected, playerTracks, activeLang);
}

// For the download queue: plan against the caption tracks of the job's
// own resolved player response, so queued and playlist downloads get
// the same dual-caption sidecars as an immediate one even though the
// playing video is a different one by the time the job runs. Without a
// known original language the first non-target track is the original
// row (the same fallback the player path uses with no active track).
NSArray<YMCaptionTrack *> *YMDownloadCaptionPlanWithAvailableTracks(NSArray<YMCaptionTrack *> *selected,
                                                                     NSArray<YMCaptionTrack *> *availableTracks) {
    return YMDownloadCaptionPlanWithTracks(selected, availableTracks, nil);
}

// One VTT fetch with a timeout, on a background queue. nil on any failure:
// a caption row is optional, the download is not.
static NSData *YMFetchCaptionData(NSURL *url) {
    __block NSData *result = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithURL:url
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            NSInteger status = [(NSHTTPURLResponse *)response statusCode];
            // Timedtext answers errors with an HTML/empty body; only a
            // body with cue timings is a caption track worth muxing.
            if (!error && data.length > 0 && data.length < 32 * 1024 * 1024 &&
                (status == 0 || status == 200) &&
                [data rangeOfData:[@"-->" dataUsingEncoding:NSUTF8StringEncoding]
                          options:0 range:NSMakeRange(0, data.length)].location != NSNotFound)
                result = data;
            dispatch_semaphore_signal(done);
        }];
    [task resume];
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC)) != 0) {
        [task cancel];
        return nil;
    }
    return result;
}

void YMDownloadStart(YMFormat *video, NSArray<YMFormat *> *audioTracks, NSArray<YMCaptionTrack *> *captions,
                     NSString *fileName, YMDownloadDestination destination, NSURL *thumbnailURL, BOOL isShorts, UIViewController *presenter) {
    if (gYMDownloadBusy) {
        YouModSendError(LOC(@"ALREADY_DOWNLOADING"));
        return;
    }
    if (audioTracks.count == 0) {
        YouModSendError(LOC(@"NO_AUDIO_STREAM_FOUND"));
        YMDownloadNotifyFinished(NO, LOC(@"NO_AUDIO_STREAM_FOUND"));
        return;
    }
    NSString *unavailable = YMFFmpegUnavailableReason();
    if (!YMFFmpegIsAvailable()) {
        YouModSendError(unavailable ?: LOC(@"DOWNLOAD_FAILED"));
        YMDownloadNotifyFinished(NO, unavailable ?: LOC(@"DOWNLOAD_FAILED"));
        return;
    }
    // Queued jobs never stop on the replace prompt (the output file gets a unique name).
    if (destination == YMDownloadDestinationFiles && !gYMDownloadFinishHandler) {
        NSArray<NSURL *> *existing = [YMDownloadHelpers existingDownloadsForFileName:fileName];
        if (existing.count > 0) {
            YTAlertView *alert = [%c(YTAlertView) confirmationDialogWithAction:^{
                for (NSURL *url in existing) {
                    [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
                    if (!YMDownloadBasenameHasOtherMediaFile(url))
                        [[NSFileManager defaultManager] removeItemAtURL:[[url URLByDeletingPathExtension] URLByAppendingPathExtension:@"jpg"] error:nil];
                    YMDeleteSidecarCaptionsForVideoURL(url);
                }
                YMDownloadStart(video, audioTracks, captions, fileName, destination, thumbnailURL, isShorts, presenter);
            } actionTitle:LOC(@"DUPLICATE_DOWNLOAD_REPLACE") cancelTitle:LOC(@"CANCEL")];
            alert.title = LOC(@"DUPLICATE_DOWNLOAD_TITLE");
            alert.subtitle = LOC(@"DUPLICATE_DOWNLOAD_MESSAGE");
            [alert show];
            return;
        }
    }
    gYMDownloadBusy = YES;
    NSUInteger downloadGeneration = ++gYMDownloadGeneration;
    // Decided now: from the playing video when it is this download, or
    // from the plan the queue already made against the job's resolved
    // response (roles survive the re-plan). A Photos download keeps
    // only the sheet-selected tracks (the file leaves the library,
    // sidecars would be orphaned).
    NSArray<YMCaptionTrack *> *captionPlan = (video && destination == YMDownloadDestinationFiles)
        ? YMDownloadCaptionPlan(captions, fileName) : captions;
    gYMDownloadMeter = [YMProgressMeter new];
    unsigned long long expectedTotal = video ? (unsigned long long)video.contentLength : 0;
    for (YMFormat *track in audioTracks) expectedTotal += (unsigned long long)track.contentLength;
    gYMDownloadMeter.expectedTotal = expectedTotal;
    __block unsigned long long completedBeforePhase = 0;
    // Pushes cumulative progress into the download pill; phaseFraction is the fallback when expected sizes are unknown.
    void (^reportProgress)(float, unsigned long long, BOOL) = ^(float phaseFraction, unsigned long long completedBytes, BOOL isAudio) {
        if (downloadGeneration != gYMDownloadGeneration) return;
        [gYMDownloadMeter observeBytes:completedBytes];
        float overall = expectedTotal > 0 ? (float)((double)completedBytes / (double)expectedTotal) : phaseFraction;
        if (overall > 1.0f) overall = 1.0f;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (downloadGeneration == gYMDownloadGeneration && gYMDownloadProgressObserver)
                gYMDownloadProgressObserver(overall);
        });
        NSString *title = [NSString stringWithFormat:@"%@ (%.0f%%)",
                           LOC(isAudio ? @"DOWNLOADING_AUDIO" : @"DOWNLOADING_VIDEO"),
                           (double)overall * 100.0];
        NSString *subtitle = [gYMDownloadMeter statusCaptionForCompletedBytes:completedBytes];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (downloadGeneration != gYMDownloadGeneration) return;
            [gYMDownloadProgressView updateProgress:overall title:title subtitle:subtitle];
        });
    };
    NSString *msg = LOC(video ? @"DOWNLOADING_VIDEO" : @"DOWNLOADING_AUDIO");
    gYMDownloadProgressView = [YMDownloadProgressView showInView:sbGetNotificationParent()
                                                         message:msg
                                                    cancelAction:^{ YMDownloadCancel(); }];
    YMFormat *audio = audioTracks.firstObject;
    if (video) {
        [YMSABR downloadVideoItag:video.itag audioItag:audio.itag audioStream:audio.source progress:^(float fraction, unsigned long long bytes, BOOL isAudio) {
            reportProgress(fraction, completedBeforePhase + bytes, isAudio);
        } completion:^(NSURL *videoURL, NSURL *audioURL, NSString *err) {
            if (downloadGeneration != gYMDownloadGeneration) return;
            if (!videoURL || !audioURL || err) {
                [YMDownloadHelpers failWithMessage:err temporaries:@[] generation:downloadGeneration];
                return;
            }
            // Caption VTTs are fetched off the main queue (this completion
            // runs on it): a slow timedtext answer must not freeze the UI,
            // and a failed track only loses its row, never the download.
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                NSMutableArray<YMCaptionTrack *> *localCaptions = [NSMutableArray array];
                for (YMCaptionTrack *t in captionPlan) {
                    if (t.vttURL.length == 0) continue;
                    NSURL *remote = [NSURL URLWithString:t.vttURL];
                    if (!remote) continue;
                    NSData *data = YMFetchCaptionData(remote);
                    if (data.length == 0) continue;
                    NSURL *tmp = YouModTemporaryFileURL(@"vtt");
                    if ([data writeToURL:tmp atomically:YES]) {
                        t.localURL = tmp;
                        [localCaptions addObject:t];
                    }
                }
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (!gYMDownloadBusy || downloadGeneration != gYMDownloadGeneration) {
                        // Cancelled (or superseded) while fetching captions.
                        for (YMCaptionTrack *t in localCaptions)
                            [[NSFileManager defaultManager] removeItemAtURL:t.localURL error:nil];
                        return;
                    }
                    NSMutableArray<NSURL *> *audioURLs = [NSMutableArray arrayWithObject:audioURL];
                    completedBeforePhase += (unsigned long long)video.contentLength + (unsigned long long)audio.contentLength;
                    __block NSUInteger nextAudio = 1;
                    NSMutableArray *nextBox = [NSMutableArray arrayWithObject:[NSNull null]];
                    void (^downloadNextAudio)(void) = ^{
                        if (downloadGeneration != gYMDownloadGeneration) return;
                        if (nextAudio >= audioTracks.count) {
                            [YMDownloadHelpers muxAndFinishWithVideoURL:videoURL audioURLs:audioURLs subtitles:localCaptions fileName:fileName video:video audioFormats:audioTracks destination:destination thumbnailURL:thumbnailURL isShorts:isShorts presenter:presenter];
                            return;
                        }
                        YMFormat *next = audioTracks[nextAudio++];
                        [YMSABR downloadAudioItag:next.itag audioStream:next.source progress:^(float fraction, unsigned long long bytes) {
                            reportProgress(fraction, completedBeforePhase + bytes, YES);
                        } completion:^(NSURL *url, NSString *error) {
                            if (downloadGeneration != gYMDownloadGeneration) return;
                            if (!url || error) { [YMDownloadHelpers failWithMessage:error temporaries:audioURLs generation:downloadGeneration]; return; }
                            completedBeforePhase += (unsigned long long)next.contentLength;
                            [audioURLs addObject:url];
                            id next = nextBox.firstObject;
                            if (next != [NSNull null]) ((void (^)(void))next)();
                        }];
                    };
                    nextBox[0] = [downloadNextAudio copy];
                    downloadNextAudio();
                });
            });
        }];
    } else {
        __block NSMutableArray<NSURL *> *audioURLs = [NSMutableArray array];
        __block NSUInteger nextAudio = 0;
        NSMutableArray *nextBox = [NSMutableArray arrayWithObject:[NSNull null]];
        void (^downloadNextAudio)(void) = ^{
            if (downloadGeneration != gYMDownloadGeneration) return;
            if (nextAudio >= audioTracks.count) {
                [YMDownloadHelpers muxAndFinishWithVideoURL:nil audioURLs:audioURLs subtitles:@[] fileName:fileName video:nil audioFormats:audioTracks destination:destination thumbnailURL:thumbnailURL isShorts:NO presenter:presenter];
                return;
            }
            YMFormat *currentAudio = audioTracks[nextAudio++];
            [YMSABR downloadAudioItag:currentAudio.itag audioStream:currentAudio.source progress:^(float fraction, unsigned long long bytes) {
                reportProgress(fraction, completedBeforePhase + bytes, YES);
            } completion:^(NSURL *audioURL, NSString *err) {
                if (downloadGeneration != gYMDownloadGeneration) return;
                if (!audioURL || err) {
                    [YMDownloadHelpers failWithMessage:err temporaries:audioURLs generation:downloadGeneration];
                    return;
                }
                completedBeforePhase += (unsigned long long)currentAudio.contentLength;
                [audioURLs addObject:audioURL];
                id next = nextBox.firstObject;
                if (next != [NSNull null]) ((void (^)(void))next)();
            }];
        };
        nextBox[0] = [downloadNextAudio copy];
        downloadNextAudio();
    }
}
