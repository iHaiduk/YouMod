#import "Headers.h"
#import <UserNotifications/UserNotifications.h>
#import <VideoToolbox/VideoToolbox.h>

// Dual captions in downloaded files: sidecar discovery/lifecycle lives in
// YMDownload.x, the VTT parser + overlay rows in DualCaptions.x (cues are
// opaque here). Declared at the call site, Headers.h stays untouched.
extern NSArray<NSDictionary *> *YMSidecarCaptionTracksForVideoURL(NSURL *videoURL);
extern void YMDeleteSidecarCaptionsForVideoURL(NSURL *videoURL);
extern void YMMoveSidecarCaptionsForVideoURL(NSURL *oldVideoURL, NSURL *newVideoURL);
// Foo.mp4 and Foo.mkv share basename-keyed sidecars (captions, .jpg).
extern BOOL YMDownloadBasenameHasOtherMediaFile(NSURL *videoURL);
extern NSString *YMDualTargetLanguageCode(void);
extern NSString *YMDualBaseLanguageCode(NSString *code);
extern NSArray *YMDualCuesFromVTTData(NSData *data);
extern UILabel *YMDualMakeCaptionLabel(BOOL original);
extern void YMDualLayoutCaptionLabel(UILabel *label, BOOL original, UIView *host);
extern void YMDualApplyCaptionStyleToLabels(NSArray<UILabel *> *labels);
extern void YMDualShowCaptionRow(UILabel *label, NSArray *cues, NSTimeInterval time);
extern void YMDualHideCaptionRow(UILabel *label);
// Original-format playback (MKV/WebM AV1/VP9+Opus) via MobileVLCKit.
extern BOOL YMVLCIsAvailable(void);
extern BOOL YMVLCPlayerRemoteActive(void);
extern BOOL YMVLCPlayerIsPlaying(void);
extern BOOL YMVLCSeekByInterval(CGFloat delta);
extern BOOL YMVLCPlayQueue(NSArray<YMLibraryRow *> *queue, NSInteger index,
                           UIViewController *presenter,
                           void (^failureHandler)(YMLibraryRow *row));

// Library helpers: data store, text/format, thumbnails and media info.
@implementation YMLibraryHelpers

+ (NSSet<NSString *> *)mediaExtensions {
    static NSSet<NSString *> *exts;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ exts = [NSSet setWithObjects:@"mp4", @"mkv", @"webm", @"m4a", @"mka", nil]; });
    return exts;
}

// Every AVPlayer alive in the process, held weakly so entries vanish on dealloc without a hook.
+ (NSHashTable<AVPlayer *> *)liveAVPlayers {
    static NSHashTable<AVPlayer *> *table;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ table = [NSHashTable weakObjectsHashTable]; });
    return table;
}

+ (BOOL)isAudioOnlyExtension:(NSString *)extension {
    NSString *lower = extension.lowercaseString;
    return [lower isEqualToString:@"m4a"] || [lower isEqualToString:@"mka"];
}

static NSString * const kYMLibraryMetadataDefaultsKey = @"YouModDownloadLibraryMetadata";
static NSString * const kYMLibraryPlaylistsDefaultsKey = @"YouModDownloadLibraryPlaylists";
static NSString * const kYMLibraryTypeAll = @"All";
static NSString * const kYMLibraryTypeVideos = @"Videos";
static NSString * const kYMLibraryTypeShorts = @"Shorts";
static NSString * const kYMLibraryTypeAudio = @"Audio";
static NSString * const kYMLibraryTypePlaylists = @"Playlists";
static NSString * const kYMLibraryTypePrivate = @"Private";

+ (NSArray<NSString *> *)types {
    static NSArray *types;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ types = @[kYMLibraryTypeAll, kYMLibraryTypeVideos, kYMLibraryTypeShorts, kYMLibraryTypeAudio, kYMLibraryTypePlaylists, kYMLibraryTypePrivate]; });
    return types;
}

+ (NSString *)metadataKeyForURL:(NSURL *)url {
    return url.lastPathComponent ?: @"";
}

+ (NSDictionary *)metadataForURL:(NSURL *)url {
    NSDictionary *metadata = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kYMLibraryMetadataDefaultsKey];
    NSDictionary *entry = metadata[[YMLibraryHelpers metadataKeyForURL:url]];
    return [entry isKindOfClass:[NSDictionary class]] ? entry : @{};
}

+ (void)setMetadataForURL:(NSURL *)url entry:(NSDictionary *)entry {
    if (!url) return;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSMutableDictionary *metadata = [[defaults dictionaryForKey:kYMLibraryMetadataDefaultsKey] mutableCopy] ?: [NSMutableDictionary dictionary];
    NSString *key = [YMLibraryHelpers metadataKeyForURL:url];
    if (entry.count > 0) metadata[key] = entry;
    else [metadata removeObjectForKey:key];
    [defaults setObject:metadata forKey:kYMLibraryMetadataDefaultsKey];
}

#pragma mark - Playback resume

static NSString * const kYMLibraryPositionsDefaultsKey = @"YouModLibraryPlaybackPositions";

+ (NSMutableDictionary *)playbackPositions {
    NSDictionary *stored = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kYMLibraryPositionsDefaultsKey];
    return [stored isKindOfClass:[NSDictionary class]] ? [stored mutableCopy] : [NSMutableDictionary dictionary];
}

+ (void)savePlaybackPosition:(double)position duration:(double)duration forURL:(NSURL *)url {
    if (!url || !(duration > 0) || !(position >= 0)) return;
    // Finished (or effectively finished) files start over next time.
    if (position >= duration - 10 || position / duration > 0.97) {
        [self clearPlaybackPositionForURL:url];
        return;
    }
    NSMutableDictionary *positions = [self playbackPositions];
    positions[[self metadataKeyForURL:url]] = @{@"position": @(position), @"duration": @(duration)};
    [[NSUserDefaults standardUserDefaults] setObject:positions forKey:kYMLibraryPositionsDefaultsKey];
}

+ (void)clearPlaybackPositionForURL:(NSURL *)url {
    if (!url) return;
    NSMutableDictionary *positions = [self playbackPositions];
    if (!positions[[self metadataKeyForURL:url]]) return;
    [positions removeObjectForKey:[self metadataKeyForURL:url]];
    [[NSUserDefaults standardUserDefaults] setObject:positions forKey:kYMLibraryPositionsDefaultsKey];
}

+ (NSDictionary *)savedPlaybackEntryForURL:(NSURL *)url {
    NSDictionary *entry = [self playbackPositions][[self metadataKeyForURL:url]];
    return [entry isKindOfClass:[NSDictionary class]] ? entry : nil;
}

// Only long files resume, and never into the opening or closing seconds.
+ (double)resumePositionForURL:(NSURL *)url {
    NSDictionary *entry = [self savedPlaybackEntryForURL:url];
    double position = [entry[@"position"] doubleValue];
    double duration = [entry[@"duration"] doubleValue];
    if (duration < 120 || position < 10 || duration - position <= 30 || position > duration * 0.95) return 0;
    return position;
}

+ (double)watchProgressForURL:(NSURL *)url {
    NSDictionary *entry = [self savedPlaybackEntryForURL:url];
    double position = [entry[@"position"] doubleValue];
    double duration = [entry[@"duration"] doubleValue];
    if (!(duration > 0) || position <= 3 || position / duration > 0.97) return 0;
    return MIN(position / duration, 0.98);
}

+ (NSArray<NSDictionary *> *)playlists {
    NSArray *playlists = [[NSUserDefaults standardUserDefaults] arrayForKey:kYMLibraryPlaylistsDefaultsKey];
    return [playlists isKindOfClass:[NSArray class]] ? playlists : @[];
}

+ (void)savePlaylists:(NSArray<NSDictionary *> *)playlists {
    [[NSUserDefaults standardUserDefaults] setObject:playlists ?: @[] forKey:kYMLibraryPlaylistsDefaultsKey];
}

+ (BOOL)playlistLocked:(NSDictionary *)playlist {
    return [playlist[@"locked"] boolValue];
}

// Locked playlists only appear in the Private tab, so their names never leak into public UI.
+ (NSArray<NSDictionary *> *)playlistsMatchingLockState:(BOOL)locked {
    return [[self playlists] filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *playlist, NSDictionary *bindings) {
        return [self playlistLocked:playlist] == locked;
    }]];
}

+ (NSString *)localizedText:(NSString *)key fallback:(NSString *)fallback {
    NSString *value = LOC(key);
    return [value isEqualToString:key] ? fallback : value;
}

+ (NSString *)displayTitleForFileName:(NSString *)baseName {
    NSRange range = [baseName rangeOfString:@" \\[[A-Za-z0-9_-]{11}\\]$" options:NSRegularExpressionSearch];
    if (range.location != NSNotFound) {
        return [baseName stringByReplacingCharactersInRange:range withString:@""];
    }
    return baseName;
}

+ (NSString *)videoIDForFileName:(NSString *)baseName {
    NSRange range = [baseName rangeOfString:@" \\[[A-Za-z0-9_-]{11}\\]$" options:NSRegularExpressionSearch];
    if (range.location == NSNotFound) return nil;
    return [baseName substringWithRange:NSMakeRange(range.location + 2, 11)];
}

+ (NSString *)formattedFileSize:(unsigned long long)bytes {
    NSByteCountFormatter *formatter = [NSByteCountFormatter new];
    formatter.countStyle = NSByteCountFormatterCountStyleFile;
    return [formatter stringFromByteCount:(long long)bytes];
}

+ (NSArray<NSURL *> *)fileURLsNewestFirst {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSURL *> *contents = [fm contentsOfDirectoryAtURL:YouModDownloadsDirectoryURL()
                                    includingPropertiesForKeys:@[NSURLContentModificationDateKey]
                                                       options:NSDirectoryEnumerationSkipsHiddenFiles
                                                         error:nil];
    NSSet<NSString *> *mediaExts = [YMLibraryHelpers mediaExtensions];
    contents = [contents filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSURL *url, NSDictionary *bindings) {
        return [mediaExts containsObject:url.pathExtension.lowercaseString];
    }]];
    return [contents sortedArrayUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
        NSDate *dateA = nil, *dateB = nil;
        [a getResourceValue:&dateA forKey:NSURLContentModificationDateKey error:nil];
        [b getResourceValue:&dateB forKey:NSURLContentModificationDateKey error:nil];
        return [(dateB ?: NSDate.distantPast) compare:(dateA ?: NSDate.distantPast)];
    }];
}

#pragma mark - Thumbnails

+ (NSURL *)siblingThumbnailURL:(NSURL *)fileURL {
    return [[fileURL URLByDeletingPathExtension] URLByAppendingPathExtension:@"jpg"];
}

+ (NSURL *)thumbCacheDirectory {
    NSURL *caches = [[NSFileManager defaultManager] URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject;
    NSURL *dir = [caches URLByAppendingPathComponent:@"YouMod_Thumbs" isDirectory:YES];
    [[NSFileManager defaultManager] createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

+ (NSURL *)generatedThumbCacheURL:(NSURL *)fileURL {
    return [[[YMLibraryHelpers thumbCacheDirectory] URLByAppendingPathComponent:fileURL.lastPathComponent] URLByAppendingPathExtension:@"jpg"];
}

+ (UIImage *)thumbnailForVideoFile:(NSURL *)fileURL {
    NSData *real = [NSData dataWithContentsOfURL:[YMLibraryHelpers siblingThumbnailURL:fileURL]];
    if (real) return [UIImage imageWithData:real];

    NSURL *cacheURL = [YMLibraryHelpers generatedThumbCacheURL:fileURL];
    NSData *cached = [NSData dataWithContentsOfURL:cacheURL];
    if (cached) return [UIImage imageWithData:cached];

    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:fileURL options:nil];
    AVAssetImageGenerator *generator = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
    generator.appliesPreferredTrackTransform = YES;
    NSError *error = nil;
    CGImageRef cgImage = [generator copyCGImageAtTime:CMTimeMake(1, 1) actualTime:nil error:&error];
    if (!cgImage) return nil;
    UIImage *image = [UIImage imageWithCGImage:cgImage];
    CGImageRelease(cgImage);
    NSData *jpeg = UIImageJPEGRepresentation(image, 0.7);
    if (jpeg) [jpeg writeToURL:cacheURL atomically:YES];
    return image;
}

+ (void)deleteThumbnailsForFile:(NSURL *)fileURL {
    // The sibling .jpg is shared with a same-basename file (Foo.mkv
    // next to Foo.mp4); only the last one takes it. The generated
    // cache entry is keyed by full file name, so it is always ours.
    if (!YMDownloadBasenameHasOtherMediaFile(fileURL))
        [[NSFileManager defaultManager] removeItemAtURL:[YMLibraryHelpers siblingThumbnailURL:fileURL] error:nil];
    [[NSFileManager defaultManager] removeItemAtURL:[YMLibraryHelpers generatedThumbCacheURL:fileURL] error:nil];
}

#pragma mark - Media info ("View Info")

+ (NSString *)fourCCString:(FourCharCode)code {
    char chars[5] = {
        (char)((code >> 24) & 0xFF),
        (char)((code >> 16) & 0xFF),
        (char)((code >> 8) & 0xFF),
        (char)(code & 0xFF),
        0,
    };
    for (int i = 0; i < 4; i++) if (chars[i] < 0x20 || chars[i] > 0x7E) chars[i] = '?';
    return [NSString stringWithUTF8String:chars];
}

static NSString *ymCodecDisplayName(NSString *name, NSString *profile) {
    static NSDictionary<NSString *, NSString *> *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        names = @{@"h264": @"H.264 (AVC)", @"hevc": @"H.265 (HEVC)", @"vp9": @"VP9", @"vp8": @"VP8", @"av1": @"AV1",
                  @"aac": @"AAC", @"opus": @"Opus", @"vorbis": @"Vorbis", @"mp3": @"MP3", @"ac3": @"AC-3", @"eac3": @"E-AC-3",
                  @"flac": @"FLAC", @"mov_text": @"MOV Text", @"webvtt": @"WebVTT", @"subrip": @"SubRip", @"ass": @"ASS"};
    });
    NSString *base = names[name] ?: name.uppercaseString;
    return profile.length > 0 ? [NSString stringWithFormat:@"%@ (%@)", base, profile] : base;
}

static NSString *ymLanguageDisplayName(NSString *code) {
    if (code.length == 0 || [code isEqualToString:@"und"]) return nil;
    return [[NSLocale currentLocale] localizedStringForLanguageCode:code] ?: code;
}

// ffprobe reports some numbers as strings and some as numbers.
static double ymNumber(id value) {
    return value ? [[NSString stringWithFormat:@"%@", value] doubleValue] : 0;
}

static NSString *ymFrameRateString(NSString *ratio) {
    NSArray<NSString *> *parts = [ratio componentsSeparatedByString:@"/"];
    double num = parts.firstObject.doubleValue, den = parts.count > 1 ? parts[1].doubleValue : 1;
    return (num > 0 && den > 0) ? [NSString stringWithFormat:@"%.2f fps", num / den] : nil;
}

static void ymAppendStreamLines(NSArray<NSDictionary *> *streams, NSMutableArray<NSString *> *lines) {
    NSUInteger audioCount = 0, subtitleCount = 0;
    for (NSDictionary *stream in streams) {
        NSString *type = stream[@"codec_type"];
        NSDictionary *tags = [stream[@"tags"] isKindOfClass:NSDictionary.class] ? stream[@"tags"] : @{};
        NSMutableArray<NSString *> *parts = [NSMutableArray array];
        NSString *codec = ymCodecDisplayName(stream[@"codec_name"] ?: @"?", stream[@"profile"]);
        NSString *label = nil;
        if ([type isEqualToString:@"video"]) {
            if (ymNumber(stream[@"disposition"][@"attached_pic"]) > 0) continue;   // cover art
            label = [YMLibraryHelpers localizedText:@"LIBRARY_INFO_VIDEO_TRACK" fallback:@"Video"];
            [parts addObject:codec];
            if (ymNumber(stream[@"width"]) > 0) [parts addObject:[NSString stringWithFormat:@"%.0fx%.0f", ymNumber(stream[@"width"]), ymNumber(stream[@"height"])]];
            NSString *fps = ymFrameRateString(stream[@"avg_frame_rate"]);
            if (fps) [parts addObject:fps];
            if (stream[@"color_transfer"] && ([stream[@"color_transfer"] isEqualToString:@"smpte2084"] || [stream[@"color_transfer"] isEqualToString:@"arib-std-b67"])) [parts addObject:@"HDR"];
        } else if ([type isEqualToString:@"audio"]) {
            label = [NSString stringWithFormat:@"%@ %lu", [YMLibraryHelpers localizedText:@"LIBRARY_INFO_AUDIO_TRACK" fallback:@"Audio"], (unsigned long)++audioCount];
            [parts addObject:codec];
            if (stream[@"channel_layout"]) [parts addObject:stream[@"channel_layout"]];
            if (ymNumber(stream[@"sample_rate"]) > 0) [parts addObject:[NSString stringWithFormat:@"%.1f kHz", ymNumber(stream[@"sample_rate"]) / 1000.0]];
        } else if ([type isEqualToString:@"subtitle"]) {
            label = [NSString stringWithFormat:@"%@ %lu", [YMLibraryHelpers localizedText:@"LIBRARY_INFO_SUBTITLE_TRACK" fallback:@"Subtitles"], (unsigned long)++subtitleCount];
            [parts addObject:codec];
        } else {
            continue;
        }
        double bitrate = ymNumber(stream[@"bit_rate"]);
        if (bitrate > 0) [parts addObject:[NSString stringWithFormat:@"%.0f kbps", bitrate / 1000.0]];
        if (![type isEqualToString:@"video"]) {
            NSString *language = ymLanguageDisplayName(tags[@"language"]);
            if (language) [parts addObject:language];
            NSString *name = tags[@"title"] ?: tags[@"handler_name"];
            if (name.length > 0 && ![name isEqualToString:language] && ![name hasPrefix:@"SoundHandler"] && ![name hasPrefix:@"VideoHandler"]) [parts addObject:[NSString stringWithFormat:@"“%@”", name]];
            if (ymNumber(stream[@"disposition"][@"default"]) > 0 && audioCount + subtitleCount > 1) [parts addObject:[YMLibraryHelpers localizedText:@"LIBRARY_INFO_DEFAULT" fallback:@"default"]];
        }
        [lines addObject:[NSString stringWithFormat:@"%@: %@", label, [parts componentsJoinedByString:@" · "]]];
    }
}

+ (NSString *)mediaInfoStringForFile:(NSURL *)fileURL bytes:(unsigned long long)bytes {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    [lines addObject:[NSString stringWithFormat:@"%@: %@", LOC(@"LIBRARY_INFO_SIZE"), [YMLibraryHelpers formattedFileSize:bytes]]];
    NSDictionary *probe = YMFFmpegProbe(fileURL);
    double durationSeconds = ymNumber(probe[@"duration"]);
    if (durationSeconds > 0) {
        [lines addObject:[NSString stringWithFormat:@"%@: %.0fs", LOC(@"LIBRARY_INFO_DURATION"), durationSeconds]];
    }
    [lines addObject:[NSString stringWithFormat:@"%@: %@", LOC(@"LIBRARY_INFO_CONTAINER"), fileURL.pathExtension.uppercaseString]];
    ymAppendStreamLines(probe[@"streams"], lines);
    return [lines componentsJoinedByString:@"\n"];
}

@end

#pragma mark - Row model

@implementation YMLibraryRow

// YES when the row sits in any of the given playlists (drives hide-along-with-lock).
- (BOOL)isInAnyPlaylist:(NSArray<NSDictionary *> *)playlists {
    return [playlists indexOfObjectPassingTest:^BOOL(NSDictionary *playlist, NSUInteger idx, BOOL *stop) {
        return [self.playlistIDs containsObject:playlist[@"id"]];
    }] != NSNotFound;
}

@end

#pragma mark - Feed-style cell

@implementation YMLibraryVideoCell

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [YMLibraryStyle youTubeBackgroundColor];
        // Opaque so a horizontal swipe can slide it over the action icons behind it.
        self.contentView.backgroundColor = [YMLibraryStyle youTubeBackgroundColor];

        _swipeDeleteIconView = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"trash.fill"]];
        _swipeDeleteIconView.tintColor = [UIColor whiteColor];
        _swipeDeleteIconView.alpha = 0;
        _swipeDeleteIconView.translatesAutoresizingMaskIntoConstraints = NO;
        [self insertSubview:_swipeDeleteIconView belowSubview:self.contentView];
        _swipeActionsIconView = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"square.and.arrow.up"]];
        _swipeActionsIconView.tintColor = [UIColor whiteColor];
        _swipeActionsIconView.alpha = 0;
        _swipeActionsIconView.translatesAutoresizingMaskIntoConstraints = NO;
        [self insertSubview:_swipeActionsIconView belowSubview:self.contentView];
        [NSLayoutConstraint activateConstraints:@[
            [_swipeDeleteIconView.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-20],
            [_swipeDeleteIconView.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [_swipeDeleteIconView.widthAnchor constraintEqualToConstant:24],
            [_swipeDeleteIconView.heightAnchor constraintEqualToConstant:24],
            [_swipeActionsIconView.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:20],
            [_swipeActionsIconView.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [_swipeActionsIconView.widthAnchor constraintEqualToConstant:24],
            [_swipeActionsIconView.heightAnchor constraintEqualToConstant:24],
        ]];

        _thumbnailImageView = [UIImageView new];
        _thumbnailImageView.contentMode = UIViewContentModeScaleAspectFill;
        _thumbnailImageView.clipsToBounds = YES;
        _thumbnailImageView.layer.cornerRadius = 12.0;
        _thumbnailImageView.backgroundColor = [UIColor secondarySystemBackgroundColor];
        _thumbnailImageView.translatesAutoresizingMaskIntoConstraints = NO;

        _titleLabel = [UILabel new];
        _titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
        _titleLabel.textColor = [UIColor labelColor];
        _titleLabel.numberOfLines = 2;
        _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;

        _sizeLabel = [UILabel new];
        _sizeLabel.font = [UIFont systemFontOfSize:13];
        _sizeLabel.textColor = [UIColor secondaryLabelColor];
        _sizeLabel.translatesAutoresizingMaskIntoConstraints = NO;

        _menuButton = [%c(YTQTMButton) iconButton];
        // Rendered into an exact 24x24 canvas so the ellipsis never gets squished or cropped.
        [_menuButton setImage:[YMHelpers symbolImageInCanvas:@"ellipsis" canvasSize:24 pointSize:22 weight:UIImageSymbolWeightMedium] forState:UIControlStateNormal];
        _menuButton.tintColor = [UIColor labelColor];
        [_menuButton enableNewTouchFeedback];
        [_menuButton addTarget:self action:@selector(menuTapped) forControlEvents:UIControlEventTouchUpInside];
        _menuButton.translatesAutoresizingMaskIntoConstraints = NO;

        _lockButton = [%c(YTQTMButton) iconButton];
        [_lockButton setImage:[YMHelpers symbolImageInCanvas:@"lock" canvasSize:24 pointSize:22 weight:UIImageSymbolWeightMedium] forState:UIControlStateNormal];
        _lockButton.tintColor = [UIColor labelColor];
        [_lockButton enableNewTouchFeedback];
        [_lockButton addTarget:self action:@selector(lockTapped) forControlEvents:UIControlEventTouchUpInside];
        _lockButton.hidden = YES;
        _lockButton.translatesAutoresizingMaskIntoConstraints = NO;

        // Thin watched-progress bar pinned to the thumbnail's bottom edge.
        _watchProgressTrackView = [UIView new];
        _watchProgressTrackView.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.35];
        _watchProgressTrackView.hidden = YES;
        _watchProgressTrackView.translatesAutoresizingMaskIntoConstraints = NO;
        _watchProgressFillView = [UIView new];
        _watchProgressFillView.backgroundColor = [YMHelpers accentColor];
        _watchProgressFillView.translatesAutoresizingMaskIntoConstraints = NO;
        [_watchProgressTrackView addSubview:_watchProgressFillView];

        [self.contentView addSubview:_thumbnailImageView];
        [self.contentView addSubview:_titleLabel];
        [self.contentView addSubview:_sizeLabel];
        [self.contentView addSubview:_menuButton];
        [self.contentView addSubview:_lockButton];
        [self.contentView addSubview:_watchProgressTrackView];

        [NSLayoutConstraint activateConstraints:@[
            [_thumbnailImageView.topAnchor constraintEqualToAnchor:self.contentView.topAnchor],
            [_thumbnailImageView.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor],
            [_thumbnailImageView.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor],
            [_thumbnailImageView.heightAnchor constraintEqualToAnchor:_thumbnailImageView.widthAnchor multiplier:9.0 / 16.0],

            [_titleLabel.topAnchor constraintEqualToAnchor:_thumbnailImageView.bottomAnchor constant:10],
            [_titleLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:14],
            [_titleLabel.trailingAnchor constraintEqualToAnchor:_menuButton.leadingAnchor constant:-2],

            [_menuButton.centerYAnchor constraintEqualToAnchor:_titleLabel.firstBaselineAnchor],
            [_menuButton.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-6],
            [_menuButton.widthAnchor constraintEqualToConstant:28],
            [_menuButton.heightAnchor constraintEqualToConstant:28],

            // Same slot and metrics as the ellipsis: only one of the two is visible at a time.
            [_lockButton.centerYAnchor constraintEqualToAnchor:_titleLabel.firstBaselineAnchor],
            [_lockButton.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-6],
            [_lockButton.widthAnchor constraintEqualToConstant:28],
            [_lockButton.heightAnchor constraintEqualToConstant:28],

            [_sizeLabel.topAnchor constraintEqualToAnchor:_titleLabel.bottomAnchor constant:2],
            [_sizeLabel.leadingAnchor constraintEqualToAnchor:_titleLabel.leadingAnchor],
            [_sizeLabel.trailingAnchor constraintEqualToAnchor:_titleLabel.trailingAnchor],
            [_sizeLabel.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-14],

            [_watchProgressTrackView.leadingAnchor constraintEqualToAnchor:_thumbnailImageView.leadingAnchor],
            [_watchProgressTrackView.trailingAnchor constraintEqualToAnchor:_thumbnailImageView.trailingAnchor],
            [_watchProgressTrackView.bottomAnchor constraintEqualToAnchor:_thumbnailImageView.bottomAnchor],
            [_watchProgressTrackView.heightAnchor constraintEqualToConstant:3],
            [_watchProgressFillView.leadingAnchor constraintEqualToAnchor:_watchProgressTrackView.leadingAnchor],
            [_watchProgressFillView.topAnchor constraintEqualToAnchor:_watchProgressTrackView.topAnchor],
            [_watchProgressFillView.bottomAnchor constraintEqualToAnchor:_watchProgressTrackView.bottomAnchor],
        ]];
    }
    return self;
}

- (void)setWatchProgress:(double)progress {
    BOOL visible = progress > 0.01;
    self.watchProgressTrackView.hidden = !visible;
    if (self.watchProgressFillWidthConstraint) {
        [NSLayoutConstraint deactivateConstraints:@[self.watchProgressFillWidthConstraint]];
        self.watchProgressFillWidthConstraint = nil;
    }
    if (visible) {
        self.watchProgressFillWidthConstraint = [self.watchProgressFillView.widthAnchor
            constraintEqualToAnchor:self.watchProgressTrackView.widthAnchor
                         multiplier:(CGFloat)MIN(MAX(progress, 0.02), 1.0)];
        self.watchProgressFillWidthConstraint.active = YES;
    }
}

- (void)prepareForReuse {
    [super prepareForReuse];
    self.contentView.transform = CGAffineTransformIdentity;
    self.backgroundColor = [YMLibraryStyle youTubeBackgroundColor];
    self.swipeDeleteIconView.alpha = 0;
    self.swipeActionsIconView.alpha = 0;
}

- (void)menuTapped {
    if (self.menuTappedHandler) self.menuTappedHandler(self.menuButton);
}

- (void)lockTapped {
    if (self.lockTappedHandler) self.lockTappedHandler(self.lockButton);
}

@end

#pragma mark - Grid layout

@implementation YMLibraryGridLayout

- (instancetype)init {
    self = [super init];
    if (self) {
        self.minimumLineSpacing = 12;
        self.minimumInteritemSpacing = 12;
        self.sectionInset = UIEdgeInsetsMake(12, 12, 12, 12);
    }
    return self;
}

- (void)prepareLayout {
    [super prepareLayout];
    CGFloat width = self.collectionView.bounds.size.width;
    NSInteger columns = width < 600 ? 1 : (width < 900 ? 2 : 3);
    CGFloat spacing = self.minimumInteritemSpacing * (columns - 1) + self.sectionInset.left + self.sectionInset.right;
    CGFloat itemWidth = floor((width - spacing) / columns);
    CGFloat itemHeight = (itemWidth * 9.0 / 16.0) + 80; // thumbnail aspect + text area
    self.itemSize = CGSizeMake(itemWidth, itemHeight);
}

- (BOOL)shouldInvalidateLayoutForBoundsChange:(CGRect)newBounds {
    return newBounds.size.width != self.collectionView.bounds.size.width;
}

@end

@implementation YMLibraryStyle

+ (UIColor *)youTubeBackgroundColor {
    return [UIColor colorWithDynamicProvider:^UIColor * _Nonnull(UITraitCollection *traitCollection) {
        id palette = traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark
            ? [%c(YTCommonColorPalette) darkPalette]
            : [%c(YTCommonColorPalette) lightPalette];
        return [palette baseBackground];
    }];
}

@end

#pragma mark - Pausing other players

// Pauses YouTube's player (watch page, miniplayer, shorts) plus every AVPlayer in the process.
// The startup video's own player is exempt so the startup video can keep playing.
void YouModPauseAllPlayers(void) {
    [YouModCurrentPlayerViewController pause];
    AVPlayer *exempt = YMStartupVideoActivePlayer();
    [[[YMLibraryHelpers liveAVPlayers] allObjects] enumerateObjectsUsingBlock:^(AVPlayer *player, NSUInteger idx, BOOL *stop) { if (player != exempt) [player pause]; }];
}

%hook AVPlayer
- (instancetype)initWithURL:(NSURL *)URL {
    AVPlayer *player = %orig;
    if (player) @synchronized([YMLibraryHelpers liveAVPlayers]) { [[YMLibraryHelpers liveAVPlayers] addObject:player]; }
    return player;
}
- (instancetype)initWithPlayerItem:(AVPlayerItem *)item {
    AVPlayer *player = %orig;
    if (player) @synchronized([YMLibraryHelpers liveAVPlayers]) { [[YMLibraryHelpers liveAVPlayers] addObject:player]; }
    return player;
}
%end

#pragma mark - Library player PiP restore

// Strong ref so the fullscreen player survives PiP (and library screen rebuilds).
static AVPlayerViewController *ymLibraryPlayerVC = nil;

#pragma mark - Library player background playback

// The library player is a plain AVPlayerViewController inside YouTube's process. Left alone it stops
// when the app is backgrounded or the screen locks, for two reasons:
//   1. iOS pauses video that is attached to a player view unless the player opts out.
//   2. YouTube manages the shared audio session for its own player. When that player is idle the
//      session can be a non-playback category, and YouTube deactivates it on the way to the background,
//      which silences any other AVPlayer in the process (audio-only files included).
// Strong ref to the library AVPlayer, so its state can be read without touching UIKit off the main thread.
static AVPlayer *ymLibraryPlayer = nil;
// Library player was playing when the app left the foreground. Cleared when the app is active again.
static BOOL ymLibraryKeepAlive = NO;
static BOOL ymLibraryPiPActive = NO;
// Playback was paused by an interruption or a route change; the background
// keep-alive must not resurrect it. Cleared by any explicit play.
static BOOL ymLibraryPlaybackSuppressed = NO;
// Player was detached from its view controller to keep video files playing in the background.
static BOOL ymLibraryPlayerDetached = NO;

static BOOL YMLibraryPlayerIsPlaying(void) {
    AVPlayer *player = ymLibraryPlayer;
    return player && (player.rate != 0 || player.timeControlStatus != AVPlayerTimeControlStatusPaused);
}

// YES while the audio session has to stay an active playback session for the library player.
static BOOL YMLibraryHoldsAudioSession(void) {
    return ymLibraryKeepAlive || YMLibraryPlayerIsPlaying() || YMVLCPlayerIsPlaying();
}

static BOOL YMLibraryBlocksCategory(AVAudioSessionCategory category) {
    if (!YMLibraryHoldsAudioSession()) return NO;
    return [category isEqualToString:AVAudioSessionCategoryAmbient]
        || [category isEqualToString:AVAudioSessionCategorySoloAmbient];
}

static void YMLibraryActivatePlaybackSession(void) {
    AVAudioSession *session = AVAudioSession.sharedInstance;
    NSError *error = nil;
    if (![session.category isEqualToString:AVAudioSessionCategoryPlayback]) {
        [session setCategory:AVAudioSessionCategoryPlayback mode:AVAudioSessionModeMoviePlayback options:0 error:&error];
        if (error) NSLog(@"[YouMod][LibraryBG] setCategory failed: %@", error);
    }
    error = nil;
    [session setActive:YES error:&error];
    if (error) NSLog(@"[YouMod][LibraryBG] setActive failed: %@", error);
}

// Called in the background shortly after the app left the foreground. If the system (or YouTube)
// paused the library player on the way out, start it again. `detach` is the last resort for video
// files: a player that is not attached to any view is allowed to keep playing its audio.
static void YMLibraryResumeInBackground(BOOL detach) {
    AVPlayer *player = ymLibraryPlayer;
    if (!ymLibraryKeepAlive || ymLibraryPlaybackSuppressed || !player) return;
    if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive) return;
    if (player.timeControlStatus != AVPlayerTimeControlStatusPaused) return;
    YMLibraryActivatePlaybackSession();
    if (detach && !ymLibraryPiPActive && ymLibraryPlayerVC.player == player) {
        NSLog(@"[YouMod][LibraryBG] detaching player to continue in background");
        ymLibraryPlayerVC.player = nil;
        ymLibraryPlayerDetached = YES;
    }
    NSLog(@"[YouMod][LibraryBG] resuming library playback in background (detach=%d)", detach);
    [player play];
}

static void YMLibraryInstallBackgroundObservers(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        NSOperationQueue *mainQueue = NSOperationQueue.mainQueue;

        [center addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:mainQueue usingBlock:^(__unused NSNotification *note) {
            ymLibraryKeepAlive = YMLibraryPlayerIsPlaying();
            if (ymLibraryKeepAlive) YMLibraryActivatePlaybackSession();
        }];

        [center addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:mainQueue usingBlock:^(__unused NSNotification *note) {
            if (!ymLibraryKeepAlive) return;
            YMLibraryActivatePlaybackSession();

            UIApplication *app = UIApplication.sharedApplication;
            __block UIBackgroundTaskIdentifier task = UIBackgroundTaskInvalid;
            task = [app beginBackgroundTaskWithName:@"YouModLibraryPlayback" expirationHandler:^{
                if (task != UIBackgroundTaskInvalid) { [app endBackgroundTask:task]; task = UIBackgroundTaskInvalid; }
            }];

            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                YMLibraryResumeInBackground(NO);
            });
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                YMLibraryResumeInBackground(YES);
                if (task != UIBackgroundTaskInvalid) { [app endBackgroundTask:task]; task = UIBackgroundTaskInvalid; }
            });
        }];

        [center addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:mainQueue usingBlock:^(__unused NSNotification *note) {
            ymLibraryKeepAlive = NO;
            if (ymLibraryPlayerDetached) {
                ymLibraryPlayerDetached = NO;
                if (ymLibraryPlayerVC && ymLibraryPlayer && !ymLibraryPlayerVC.player) ymLibraryPlayerVC.player = ymLibraryPlayer;
            }
        }];
    });
}

// While the library player is playing, YouTube must not deactivate the shared audio session or drop
// it to a category that cannot play in the background. Everything else passes through untouched.
%hook AVAudioSession
- (BOOL)setActive:(BOOL)active error:(NSError **)outError {
    if (!active && YMLibraryHoldsAudioSession()) return YES;
    return %orig;
}
- (BOOL)setActive:(BOOL)active withOptions:(AVAudioSessionSetActiveOptions)options error:(NSError **)outError {
    if (!active && YMLibraryHoldsAudioSession()) return YES;
    return %orig;
}
- (BOOL)setCategory:(AVAudioSessionCategory)category error:(NSError **)outError {
    if (YMLibraryBlocksCategory(category)) return YES;
    return %orig;
}
- (BOOL)setCategory:(AVAudioSessionCategory)category withOptions:(AVAudioSessionCategoryOptions)options error:(NSError **)outError {
    if (YMLibraryBlocksCategory(category)) return YES;
    return %orig;
}
- (BOOL)setCategory:(AVAudioSessionCategory)category mode:(AVAudioSessionMode)mode options:(AVAudioSessionCategoryOptions)options error:(NSError **)outError {
    if (YMLibraryBlocksCategory(category)) return YES;
    return %orig;
}
- (BOOL)setCategory:(AVAudioSessionCategory)category mode:(AVAudioSessionMode)mode routeSharingPolicy:(AVAudioSessionRouteSharingPolicy)policy options:(AVAudioSessionCategoryOptions)options error:(NSError **)outError {
    if (YMLibraryBlocksCategory(category)) return YES;
    return %orig;
}
%end

// Restores the fullscreen player when the PiP expand button is tapped. The modal
// can be gone by then (e.g. the library screen was rebuilt while in PiP), so
// re-present onto the topmost view controller instead of leaving a blank screen.
@interface YMLibraryPlayerController ()
- (void)handlePiPStarted:(UIViewController *)playerVC;
@end

@implementation YMLibraryPlayerPiPDelegate
// Callbacks from a superseded player VC (a new playback started while the
// old one was still in PiP) must not touch the new player's state.
- (void)playerViewControllerDidStartPictureInPicture:(AVPlayerViewController *)playerViewController {
    if (playerViewController == ymLibraryPlayerVC) {
        ymLibraryPiPActive = YES;
        [[YMLibraryPlayerController sharedController] handlePiPStarted:playerViewController];
    }
}
- (void)playerViewControllerDidStopPictureInPicture:(AVPlayerViewController *)playerViewController {
    if (playerViewController == ymLibraryPlayerVC) ymLibraryPiPActive = NO;
    [[YMLibraryPlayerController sharedController] handlePiPStopped:playerViewController];
}
- (void)playerViewController:(AVPlayerViewController *)playerViewController failedToStartPictureInPictureWithError:(NSError *)error {
    if (playerViewController == ymLibraryPlayerVC) ymLibraryPiPActive = NO;
}
- (void)playerViewController:(AVPlayerViewController *)playerViewController restoreUserInterfaceForPictureInPictureStopWithCompletionHandler:(void (^)(BOOL restored))completionHandler {
    if (playerViewController != ymLibraryPlayerVC) {
        completionHandler(NO); // superseded player: let its PiP window close
        return;
    }
    if (playerViewController.presentingViewController) {
        completionHandler(YES);
        return;
    }
    UIViewController *topVC = [YMHelpers topViewController:nil];
    [topVC presentViewController:playerViewController animated:YES completion:^{
        completionHandler(YES);
    }];
}

+ (instancetype)sharedDelegate {
    static YMLibraryPlayerPiPDelegate *delegate;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ delegate = [YMLibraryPlayerPiPDelegate new]; });
    return delegate;
}
@end

#pragma mark - Library player controller (queue, resume, Now Playing, speed/subtitles)

typedef MPRemoteCommandHandlerStatus (^YMLibraryRemoteHandler)(MPRemoteCommandEvent *event);

typedef NS_ENUM(NSInteger, YMLibraryRepeatMode) {
    YMLibraryRepeatModeOff,
    YMLibraryRepeatModeAll,
    YMLibraryRepeatModeOne,
};

static void *kYMLibraryRateContext = &kYMLibraryRateContext;
static void *kYMLibraryTimeControlContext = &kYMLibraryTimeControlContext;
static void *kYMLibraryItemStatusContext = &kYMLibraryItemStatusContext;
static NSString * const kYMLibraryPlaybackRateDefaultsKey = @"YouModLibraryPlaybackRate";

@interface YMLibraryPlayerController () <UIGestureRecognizerDelegate>
@property (nonatomic, assign, getter=isActive) BOOL active;
@property (nonatomic, strong) NSArray<YMLibraryRow *> *queue;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *order; // queue indices in playback order
@property (nonatomic, assign) NSInteger orderPosition;
@property (nonatomic, assign) NSInteger index;        // queue index of the loaded item
@property (nonatomic, assign) NSInteger pendingIndex; // queue index being converted, -1 when none
@property (nonatomic, assign) NSUInteger generation;  // invalidates stale conversion completions
@property (nonatomic, strong) YMLibraryPlayerViewController *playerVC;
@property (nonatomic, strong) AVPlayer *player;
@property (nonatomic, weak) AVPlayerItem *observedItem; // the item we added KVO/notification observers to
@property (nonatomic, copy) NSDictionary *savedNowPlayingInfo; // YouTube's, restored on teardown
@property (nonatomic, strong) YMLibraryRow *currentRow;
@property (nonatomic, strong) NSURL *currentPlayableURL;
@property (nonatomic, strong) NSMutableSet<NSString *> *conversionFallbackPaths;
@property (nonatomic, assign) BOOL shuffle;
@property (nonatomic, assign) YMLibraryRepeatMode repeatMode;
@property (nonatomic, assign) float playbackRate;
@property (nonatomic, copy) NSString *subtitlePreference; // nil = system default, @"" = off, else language tag
@property (nonatomic, strong) id periodicObserver;
@property (nonatomic, assign) double lastObservedTime;
@property (nonatomic, assign) NSInteger saveTick;
@property (nonatomic, strong) NSMutableArray<NSArray *> *remoteTargets; // @[command, token]
@property (nonatomic, strong) NSMutableArray<NSArray *> *savedCommandStates; // @[command, enabled]
@property (nonatomic, assign) BOOL wasPlayingBeforeInterruption;
@property (nonatomic, assign) BOOL dismissedWhilePiP;
@property (nonatomic, strong) MPMediaItemArtwork *cachedArtwork;
@property (nonatomic, copy) NSString *cachedArtworkPath;
@property (nonatomic, copy) NSString *cachedChannel;
// Overlay UI
@property (nonatomic, strong) UIStackView *overlayBar;
@property (nonatomic, strong) UIButton *previousButton;
@property (nonatomic, strong) UIButton *nextButton;
@property (nonatomic, strong) UIButton *shuffleButton;
@property (nonatomic, strong) UIButton *repeatButton;
@property (nonatomic, strong) UIButton *menuButton;
@property (nonatomic, strong) UIButton *unlockButton;
@property (nonatomic, assign) BOOL controlsLocked;
@property (nonatomic, assign) NSInteger aspectMode; // 0 fit, 1 fill, 2 stretch
@property (nonatomic, strong) NSTimer *sleepTimer;
@property (nonatomic, assign) NSInteger sleepMinutes; // 0 off, -1 end of video
@property (nonatomic, strong) UIView *convertingView;
@property (nonatomic, strong) UIImageView *audioArtworkView;
@property (nonatomic, strong) UILabel *audioTitleLabel;
@property (nonatomic, strong) NSTimer *overlayFadeTimer;
// Sidecar dual captions (see loadSidecarCaptionsForRow:): chosen row
// tracks for the current file, their parsed cues (opaque, DualCaptions.x)
// and the overlay labels. sidecarOverlayEnabled is the menu toggle,
// reset to YES for every new playback session.
@property (nonatomic, strong) NSDictionary *sidecarOriginalTrack;
@property (nonatomic, strong) NSDictionary *sidecarTranslationTrack;
@property (nonatomic, strong) NSArray *sidecarOriginalCues;
@property (nonatomic, strong) NSArray *sidecarTranslationCues;
@property (nonatomic, strong) UILabel *sidecarOriginalLabel;
@property (nonatomic, strong) UILabel *sidecarTranslationLabel;
@property (nonatomic, strong) id sidecarPeriodicObserver;
@property (nonatomic, assign) NSUInteger sidecarGeneration;
@property (nonatomic, assign) BOOL sidecarOverlayEnabled;
- (void)loadSidecarCaptionsForRow:(YMLibraryRow *)row;
- (void)clearSidecarCaptions;
- (BOOL)sidecarCaptionsActive;
- (void)refreshSidecarCaptions;
- (void)applySidecarNativeSelectionForItem:(AVPlayerItem *)item;
- (void)restoreNativeSubtitleSelection;
- (void)installSidecarPeriodicObserver;
- (void)removeSidecarPeriodicObserver;
@end

@implementation YMLibraryPlayerViewController
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [[YMLibraryPlayerController sharedController] handlePlayerVCAppeared:self];
}
- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    if (self.isBeingDismissed || (self.presentingViewController == nil && self.isMovingFromParentViewController)) {
        [[YMLibraryPlayerController sharedController] handlePlayerVCDismissed:self];
    }
}
@end

@implementation YMLibraryPlayerController

+ (instancetype)sharedController {
    static YMLibraryPlayerController *controller;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ controller = [YMLibraryPlayerController new]; });
    return controller;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _pendingIndex = -1;
        _index = -1;
        float savedRate = [[NSUserDefaults standardUserDefaults] floatForKey:kYMLibraryPlaybackRateDefaultsKey];
        _playbackRate = (savedRate >= 0.5f && savedRate <= 2.0f) ? savedRate : 1.0f;
        _sidecarOverlayEnabled = YES;
        _remoteTargets = [NSMutableArray array];
        _savedCommandStates = [NSMutableArray array];
        _conversionFallbackPaths = [NSMutableSet set];
    }
    return self;
}

#pragma mark - Resolving a playable file (conversion shared with the library tap path)

+ (BOOL)assetIsPlayable:(NSURL *)url {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    // The deprecated isPlayable flag reports NO for playable m4a audio, so decide from the
    // tracks the asset exposes: m4a/AAC has an audio track, mka/mkv containers expose none.
    NSArray<AVAssetTrack *> *videoTracks = [asset tracksWithMediaType:AVMediaTypeVideo];
    NSArray<AVAssetTrack *> *audioTracks = [asset tracksWithMediaType:AVMediaTypeAudio];
    if (videoTracks.count == 0 && audioTracks.count == 0) return NO;
    // A track existing is not enough: an AV1/VP9 MP4 on a chip without hardware
    // decode exposes a track, then fails or shows black. Route those to the
    // conversion cache instead. HDR metadata rides along in direct playback.
    for (AVAssetTrack *track in videoTracks) {
        for (id desc in track.formatDescriptions) {
            CMFormatDescriptionRef format = (__bridge CMFormatDescriptionRef)desc;
            FourCharCode codec = CMFormatDescriptionGetMediaSubType(format);
            if ((codec == 'av01' || codec == 'vp09') && !VTIsHardwareDecodeSupported(codec)) {
                return NO;
            }
        }
    }
    // Same for audio: an MP4 whose audio is only TrueHD/DTS/Opus exposes
    // tracks but AVPlayer plays it silent. Route those to VLC, which
    // decodes them. AAC/ALAC/FLAC/MP3/PCM and Dolby AC-3/E-AC-3 (incl.
    // Atmos JOC) stay native; one native track is enough, a secondary
    // non-native dub does not exile the whole file from AVPlayer.
    if (audioTracks.count == 0) return YES;
    for (AVAssetTrack *track in audioTracks) {
        for (id desc in track.formatDescriptions) {
            CMFormatDescriptionRef format = (__bridge CMFormatDescriptionRef)desc;
            FourCharCode codec = CMFormatDescriptionGetMediaSubType(format);
            if (codec == 'mp4a' || codec == 'ac-3' || codec == 'ec-3' ||
                codec == 'alac' || codec == 'fLaC' || codec == 'sowt' || codec == 'twos' ||
                codec == '.mp3' || codec == 'samr' || codec == 'lpcm' ||
                codec == 'in24' || codec == 'fl32') {
                return YES;
            }
        }
    }
    return NO;
}

// Cached conversion, keyed by name+size+mtime so a re-download reconverts.
+ (NSURL *)convertedCacheURLForRow:(YMLibraryRow *)row {
    NSURL *fileURL = [NSURL fileURLWithPath:row.path];
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:fileURL.path error:nil];
    NSString *cacheKey = [NSString stringWithFormat:@"%@-%llu-%lld",
        fileURL.lastPathComponent.stringByDeletingPathExtension,
        [attrs[NSFileSize] unsignedLongLongValue],
        (long long)[attrs[NSFileModificationDate] timeIntervalSince1970]];
    NSURL *cacheDir = [[[[NSFileManager defaultManager] URLsForDirectory:NSCachesDirectory
                                                               inDomains:NSUserDomainMask] firstObject]
                       URLByAppendingPathComponent:@"YouModPlaybackCache" isDirectory:YES];
    [[NSFileManager defaultManager] createDirectoryAtURL:cacheDir
                             withIntermediateDirectories:YES attributes:nil error:nil];
    return [cacheDir URLByAppendingPathComponent:
        [cacheKey stringByAppendingPathExtension:row.isAudio ? @"m4a" : @"mp4"]];
}

+ (NSURL *)readyPlayableURLForRow:(YMLibraryRow *)row {
    NSURL *fileURL = [NSURL fileURLWithPath:row.path];
    // A file whose direct playback already failed this session goes straight
    // to its conversion cache on re-entry instead of failing again.
    if ([[YMLibraryPlayerController sharedController].conversionFallbackPaths containsObject:row.path]) {
        NSURL *cached = [self convertedCacheURLForRow:row];
        if ([[NSFileManager defaultManager] fileExistsAtPath:cached.path]
            && [self assetIsPlayable:cached]) return cached;
    }
    if ([self assetIsPlayable:fileURL]) return fileURL;
    NSURL *convertedURL = [self convertedCacheURLForRow:row];
    if ([[NSFileManager defaultManager] fileExistsAtPath:convertedURL.path]) {
        if ([self assetIsPlayable:convertedURL]) return convertedURL;
        [[NSFileManager defaultManager] removeItemAtURL:convertedURL error:nil];
    }
    return nil;
}

+ (void)convertRow:(YMLibraryRow *)row completion:(void (^)(NSURL *convertedURL, NSString *failure))completion {
    NSURL *fileURL = [NSURL fileURLWithPath:row.path];
    NSURL *convertedURL = [self convertedCacheURLForRow:row];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        // Reuse a playable cache from an earlier session instead of re-encoding.
        if ([[NSFileManager defaultManager] fileExistsAtPath:convertedURL.path]
            && [YMLibraryPlayerController assetIsPlayable:convertedURL]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(convertedURL, nil);
            });
            return;
        }
        NSString *failure = nil;
        BOOL ok = YMFFmpegConvertForPlayback(fileURL, convertedURL, &failure);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(ok ? convertedURL : nil, failure);
        });
    });
}

#pragma mark - Starting / stopping

static NSDate *ymLibraryAutoPiPRequestedAt = nil;
void YouModLibraryRequestAutoPiPOnNextStart(void) { ymLibraryAutoPiPRequestedAt = [NSDate date]; }

- (void)startPictureInPicture {
    AVPlayerViewController *vc = self.playerVC;
    if (!vc) return;
    // AVPlayerViewController owns the PiP controller; reach it by KVC
    // (key drift across iOS versions) or its own start selector.
    for (NSString *key in @[@"_pictureInPictureController", @"pictureInPictureController"]) {
        @try {
            id pip = [vc valueForKey:key];
            if ([pip isKindOfClass:[AVPictureInPictureController class]] &&
                [(AVPictureInPictureController *)pip isPictureInPicturePossible]) {
                [(AVPictureInPictureController *)pip startPictureInPicture];
                return;
            }
        } @catch (__unused NSException *e) {}
    }
    if ([vc respondsToSelector:@selector(startPictureInPicture)])
        [vc performSelector:@selector(startPictureInPicture)];
}

- (void)startWithQueue:(NSArray<YMLibraryRow *> *)queue index:(NSInteger)index playableURL:(NSURL *)playableURL presenter:(UIViewController *)presenter {
    if (queue.count == 0 || index < 0 || index >= (NSInteger)queue.count || !presenter) return;
    if (self.active) {
        // Explicitly retire the old player: its PiP window and modal would
        // otherwise linger over the new one (and its late dismiss/PiP-stop
        // callbacks are ignored by identity in the handlers below).
        YMLibraryPlayerViewController *oldVC = self.playerVC;
        [self teardown];
        oldVC.player = nil; // stops PiP; AVPlayerViewController has no stop API
        if (oldVC.presentingViewController) [oldVC dismissViewControllerAnimated:NO completion:nil];
    }
    // Stop everything else that is playing (YouTube's player and any AVPlayer) so it doesn't mix with the opened file.
    YouModPauseAllPlayers();

    self.queue = queue;
    self.shuffle = NO;
    self.repeatMode = YMLibraryRepeatModeOff;
    self.order = [NSMutableArray arrayWithCapacity:queue.count];
    for (NSInteger i = 0; i < (NSInteger)queue.count; i++) [self.order addObject:@(i)];
    self.orderPosition = index;
    self.pendingIndex = -1;
    self.dismissedWhilePiP = NO;
    self.active = YES;

    YMLibraryPlayerViewController *playerVC = [YMLibraryPlayerViewController new];
    playerVC.allowsPictureInPicturePlayback = YES;
    if (@available(iOS 14.2, *))
        playerVC.canStartPictureInPictureAutomaticallyFromInline = YES;
    playerVC.entersFullScreenWhenPlaybackBegins = YES;
    // No initial item: loadItemAtIndex: installs the first one (with its
    // observers). playerWithURL: would leave an unobserved item whose
    // removeObserver in loadItemAtIndex: raises NSRangeException.
    AVPlayer *player = [AVPlayer new];
    // Keep video files playing (audio continues) when the app is backgrounded or the screen locks.
    player.audiovisualBackgroundPlaybackPolicy = AVPlayerAudiovisualBackgroundPlaybackPolicyContinuesIfPossible;
    playerVC.player = player;
    playerVC.delegate = [YMLibraryPlayerPiPDelegate sharedDelegate];
    self.playerVC = playerVC;
    self.player = player;
    ymLibraryPlayerVC = playerVC;
    ymLibraryPlayer = player;
    _sidecarOverlayEnabled = YES;
    self.controlsLocked = NO;
    self.aspectMode = 0;
    _sleepMinutes = 0;
    [self.sleepTimer invalidate];
    self.sleepTimer = nil;
    ymLibraryPlayerDetached = NO;
    ymLibraryPiPActive = NO;
    ymLibraryPlaybackSuppressed = NO;
    YMLibraryInstallBackgroundObservers();

    // Remember YouTube's Now Playing entry so teardown can put it back
    // instead of leaving the lock screen blank.
    self.savedNowPlayingInfo = [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo;
    playerVC.videoGravity = AVLayerVideoGravityResizeAspect;
    [self buildOverlay];
    [self installPlayerObservers];
    [self installRemoteCommands];
    [self installInterruptionObservers];
    [self loadItemAtIndex:index playableURL:playableURL autoplay:NO];

    YMLibraryActivatePlaybackSession();
    __weak typeof(self) weakSelf = self;
    [presenter presentViewController:playerVC animated:YES completion:^{
        // Pausing YouTube's player above can make YouTube release the audio session; take it back.
        YMLibraryActivatePlaybackSession();
        [weakSelf play];
        if (ymLibraryAutoPiPRequestedAt &&
            [[NSDate date] timeIntervalSinceDate:ymLibraryAutoPiPRequestedAt] < 180) {
            ymLibraryAutoPiPRequestedAt = nil;
            for (NSNumber *delay in @[@0.8, @2.0, @4.0]) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    __strong typeof(weakSelf) strongSelf = weakSelf;
                    if (strongSelf && strongSelf.active && !ymLibraryPiPActive)
                        [strongSelf startPictureInPicture];
                });
            }
        } else {
            ymLibraryAutoPiPRequestedAt = nil;
        }
    }];
}

- (void)handlePlayerVCAppeared:(UIViewController *)playerVC {
    if (!self.active || playerVC != self.playerVC) return;
    self.dismissedWhilePiP = NO;
    [self pokeOverlay];
    [self refreshSidecarCaptions];   // relayout after fullscreen/PiP restore
}

- (void)handlePlayerVCDismissed:(UIViewController *)playerVC {
    if (!self.active || playerVC != self.playerVC) return;
    // Dismissed while PiP is playing: playback continues in the PiP window, teardown waits for PiP stop.
    if (ymLibraryPiPActive) {
        self.dismissedWhilePiP = YES;
        [self saveCurrentPosition];
        return;
    }
    [self teardown];
}

// The overlay rows live in contentOverlayView, which PiP does not show:
// hand PiP the native original track, take it back when PiP ends.
- (void)handlePiPStarted:(UIViewController *)playerVC {
    if (!self.active || playerVC != self.playerVC) return;
    if (!self.sidecarOverlayEnabled ||
        (!self.sidecarOriginalTrack && !self.sidecarTranslationTrack)) return;
    AVPlayerItem *item = self.player.currentItem;
    AVMediaSelectionGroup *group = item ? [self legibleGroupForItem:item] : nil;
    if (!group) return;
    AVMediaSelectionOption *pick = nil;
    for (AVMediaSelectionOption *option in group.options) {
        NSString *lang = option.locale.languageCode ?: @"";
        if (self.sidecarOriginalTrack &&
            [YMDualBaseLanguageCode(lang) isEqualToString:YMDualBaseLanguageCode(self.sidecarOriginalTrack[@"lang"])]) {
            pick = option;
            break;
        }
        if (!pick && !(self.sidecarTranslationTrack &&
            [YMDualBaseLanguageCode(lang) isEqualToString:YMDualBaseLanguageCode(self.sidecarTranslationTrack[@"lang"])]))
            pick = option;
    }
    [item selectMediaOption:pick ?: group.defaultOption inMediaSelectionGroup:group];
}

- (void)handlePiPStopped:(UIViewController *)playerVC {
    if (!self.active || playerVC != self.playerVC) return;
    // Restore re-presents the player before PiP stops; only a player that is gone for good ends here.
    if (self.dismissedWhilePiP || !self.playerVC.presentingViewController) {
        [self teardown];
    } else {
        [self applySidecarNativeSelectionForItem:self.player.currentItem];
        [self refreshSidecarCaptions];
    }
}

- (void)teardown {
    if (!self.active) return;
    self.active = NO;
    self.generation++;
    [self saveCurrentPosition];
    [self.player pause];
    [self removePlayerObservers];
    [self removeInterruptionObservers];
    [self removeRemoteCommands];
    [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo = self.savedNowPlayingInfo;
    self.savedNowPlayingInfo = nil;
    if (@available(iOS 13.0, *)) [MPNowPlayingInfoCenter defaultCenter].playbackState = MPNowPlayingPlaybackStateStopped;
    [self.overlayFadeTimer invalidate];
    self.overlayFadeTimer = nil;
    [self.sleepTimer invalidate];
    self.sleepTimer = nil;
    _sleepMinutes = 0;
    self.controlsLocked = NO;
    [self clearSidecarCaptions];
    [self.sidecarOriginalLabel removeFromSuperview];
    [self.sidecarTranslationLabel removeFromSuperview];
    self.sidecarOriginalLabel = nil;
    self.sidecarTranslationLabel = nil;
    ymLibraryPlayer = nil;
    ymLibraryPlayerVC = nil;
    ymLibraryKeepAlive = NO;
    ymLibraryPiPActive = NO;
    ymLibraryPlayerDetached = NO;
    ymLibraryPlaybackSuppressed = NO;
    self.queue = nil;
    self.order = nil;
    self.currentRow = nil;
    self.playerVC = nil;
    self.player = nil;
    self.index = -1;
    self.pendingIndex = -1;
    self.cachedArtwork = nil;
    self.cachedArtworkPath = nil;
    self.cachedChannel = nil;
}

#pragma mark - Queue navigation

- (void)rebuildOrderKeepingCurrent {
    self.order = [NSMutableArray arrayWithCapacity:self.queue.count];
    if (self.shuffle) {
        [self.order addObject:@(self.index)];
        NSMutableArray<NSNumber *> *rest = [NSMutableArray array];
        for (NSInteger i = 0; i < (NSInteger)self.queue.count; i++) {
            if (i != self.index) [rest addObject:@(i)];
        }
        for (NSInteger i = (NSInteger)rest.count - 1; i > 0; i--) {
            [rest exchangeObjectAtIndex:i withObjectAtIndex:arc4random_uniform((uint32_t)(i + 1))];
        }
        [self.order addObjectsFromArray:rest];
        self.orderPosition = 0;
    } else {
        for (NSInteger i = 0; i < (NSInteger)self.queue.count; i++) [self.order addObject:@(i)];
        self.orderPosition = self.index;
    }
}

// Next queue index in playback order, or -1 at the end (repeat-all wraps, reshuffling when needed).
- (NSInteger)nextIndexWrapping:(BOOL)wrap {
    if (self.queue.count == 0) return -1;
    NSInteger base = self.pendingIndex >= 0 ? [self.order indexOfObject:@(self.pendingIndex)] : self.orderPosition;
    if (base == NSNotFound) base = self.orderPosition;
    if (base + 1 < (NSInteger)self.order.count) return [self.order[base + 1] integerValue];
    if (!wrap || self.queue.count == 1) return wrap ? self.index : -1;
    if (self.shuffle) {
        NSInteger lastPlayed = [self.order.lastObject integerValue];
        NSMutableArray<NSNumber *> *fresh = [NSMutableArray arrayWithCapacity:self.queue.count];
        for (NSInteger i = 0; i < (NSInteger)self.queue.count; i++) [fresh addObject:@(i)];
        for (NSInteger i = (NSInteger)fresh.count - 1; i > 0; i--) {
            [fresh exchangeObjectAtIndex:i withObjectAtIndex:arc4random_uniform((uint32_t)(i + 1))];
        }
        if ([fresh.firstObject integerValue] == lastPlayed && fresh.count > 1) {
            [fresh exchangeObjectAtIndex:0 withObjectAtIndex:1];
        }
        self.order = fresh;
        self.orderPosition = -1;
    }
    return [self.order.firstObject integerValue];
}

- (void)goToIndex:(NSInteger)index {
    if (!self.active || index < 0 || index >= (NSInteger)self.queue.count) return;
    if (index == self.index && self.pendingIndex < 0) {
        [self seekToTime:0];
        [self play];
        return;
    }
    YMLibraryRow *row = self.queue[index];
    [self saveCurrentPosition];
    NSURL *readyURL = [YMLibraryPlayerController readyPlayableURLForRow:row];
    if (readyURL) {
        self.pendingIndex = -1;
        self.generation++;
        [self loadItemAtIndex:index playableURL:readyURL autoplay:YES];
        return;
    }
    // MKV/MKA without a cached conversion: convert behind a spinner in the player.
    // The current item stays loaded (paused) so a failure or a newer navigation
    // never breaks the queue; the generation token drops stale completions.
    [self.player pause];
    self.pendingIndex = index;
    NSUInteger generation = ++self.generation;
    self.convertingView.hidden = NO;
    [self updateNowPlaying];
    __weak typeof(self) weakSelf = self;
    [YMLibraryPlayerController convertRow:row completion:^(NSURL *convertedURL, NSString *failure) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.active || strongSelf.generation != generation) return;
        strongSelf.convertingView.hidden = YES;
        strongSelf.pendingIndex = -1;
        if (convertedURL) {
            [strongSelf loadItemAtIndex:index playableURL:convertedURL autoplay:YES];
        } else {
            [strongSelf presentConversionFailure:failure row:row];
            [strongSelf updateNowPlaying];
        }
    }];
}

- (void)presentConversionFailure:(NSString *)failure row:(YMLibraryRow *)row {
    if (!self.playerVC.presentingViewController && !ymLibraryPiPActive) return;
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:LOC(@"LIBRARY_PLAYBACK_FAILED")
                         message:failure
                  preferredStyle:UIAlertControllerStyleAlert];
    NSURL *fileURL = row.path ? [NSURL fileURLWithPath:row.path] : nil;
    __weak typeof(self) weakSelf = self;
    if (fileURL) [alert addAction:[UIAlertAction actionWithTitle:LOC(@"LIBRARY_SHARE")
                                               style:UIAlertActionStyleDefault
                                             handler:^(__unused UIAlertAction *action) {
        YouModShareItem(fileURL, weakSelf.playerVC, nil);
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"CANCEL")
                                               style:UIAlertActionStyleCancel handler:nil]];
    [self.playerVC presentViewController:alert animated:YES completion:nil];
}

- (void)playNext {
    NSInteger next = [self nextIndexWrapping:self.repeatMode == YMLibraryRepeatModeAll];
    if (next < 0) return;
    [self goToIndex:next];
}

- (void)playPrevious {
    if (!self.active || self.queue.count == 0) return;
    // Like the original player: a few seconds in, previous restarts the track.
    if (self.pendingIndex < 0 && CMTimeGetSeconds(self.player.currentTime) > 3) {
        [self seekToTime:0];
        [self play];
        return;
    }
    NSInteger base = self.pendingIndex >= 0 ? [self.order indexOfObject:@(self.pendingIndex)] : self.orderPosition;
    if (base == NSNotFound) base = self.orderPosition;
    if (base > 0) {
        [self goToIndex:[self.order[base - 1] integerValue]];
    } else if (self.repeatMode == YMLibraryRepeatModeAll && self.queue.count > 1) {
        [self goToIndex:[self.order.lastObject integerValue]];
    } else {
        [self seekToTime:0];
        [self play];
    }
}

- (void)itemDidPlayToEnd {
    if (!self.active) return;
    if (self.currentRow) [YMLibraryHelpers clearPlaybackPositionForURL:[NSURL fileURLWithPath:self.currentRow.path]];
    if (self.sleepMinutes == -1) {
        self.sleepMinutes = 0;
        [self.player pause];
        [self updateNowPlaying];
        [self rebuildMenu];
        [self pokeOverlay];
        return;
    }
    if (self.repeatMode == YMLibraryRepeatModeOne) {
        [self seekToTime:0];
        [self play];
        return;
    }
    NSInteger next = [self nextIndexWrapping:self.repeatMode == YMLibraryRepeatModeAll];
    if (next >= 0 && next != self.index) {
        [self goToIndex:next];
    } else if (next == self.index && self.queue.count == 1 && self.repeatMode == YMLibraryRepeatModeAll) {
        [self seekToTime:0];
        [self play];
    } else {
        // End of the queue: stay open, paused at the end, position cleared.
        [self.player pause];
        [self updateNowPlaying];
    }
}

#pragma mark - Loading an item

- (void)loadItemAtIndex:(NSInteger)index playableURL:(NSURL *)playableURL autoplay:(BOOL)autoplay {
    YMLibraryRow *row = self.queue[index];
    // Only ever remove observers from the item we added them to:
    // removeObserver for a key path never observed raises NSRangeException.
    if (self.observedItem) {
        [self.observedItem removeObserver:self forKeyPath:@"status" context:kYMLibraryItemStatusContext];
        [[NSNotificationCenter defaultCenter] removeObserver:self name:AVPlayerItemDidPlayToEndTimeNotification object:self.observedItem];
        self.observedItem = nil;
    }
    self.index = index;
    self.currentRow = row;
    self.currentPlayableURL = playableURL;
    NSInteger position = [self.order indexOfObject:@(index)];
    if (position != NSNotFound) self.orderPosition = position;
    self.convertingView.hidden = YES;

    AVPlayerItem *item = [AVPlayerItem playerItemWithURL:playableURL];
    self.observedItem = item;
    [item addObserver:self forKeyPath:@"status" options:0 context:kYMLibraryItemStatusContext];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(itemDidPlayToEnd)
                                                 name:AVPlayerItemDidPlayToEndTimeNotification object:item];
    [self.player replaceCurrentItemWithPlayerItem:item];
    self.lastObservedTime = 0;

    double resume = [YMLibraryHelpers resumePositionForURL:[NSURL fileURLWithPath:row.path]];
    if (resume > 0) {
        [self.player seekToTime:CMTimeMakeWithSeconds(resume, 600)
                toleranceBefore:CMTimeMakeWithSeconds(1, 600)
                 toleranceAfter:CMTimeMakeWithSeconds(1, 600)];
        self.lastObservedTime = resume;
    }
    [self loadMediaSelectionForItem:item];
    [self loadSidecarCaptionsForRow:row];
    [self refreshOverlay];
    [self updateNowPlaying];
    if (autoplay) [self play];
}

- (void)loadMediaSelectionForItem:(AVPlayerItem *)item {
    __weak typeof(self) weakSelf = self;
    [item.asset loadValuesAsynchronouslyForKeys:@[@"availableMediaCharacteristicsWithMediaSelectionOptions"] completionHandler:^{
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || !strongSelf.active || strongSelf.player.currentItem != item) return;
            [strongSelf applySubtitlePreferenceToItem:item];
            [strongSelf applySidecarNativeSelectionForItem:item];
            [strongSelf rebuildMenu];
        });
    }];
}

- (AVMediaSelectionGroup *)legibleGroupForItem:(AVPlayerItem *)item {
    return [item.asset mediaSelectionGroupForMediaCharacteristic:AVMediaCharacteristicLegible];
}

- (void)applySubtitlePreferenceToItem:(AVPlayerItem *)item {
    if (!self.subtitlePreference) return; // never touched: keep the system default
    AVMediaSelectionGroup *group = [self legibleGroupForItem:item];
    if (!group) return;
    if (self.subtitlePreference.length == 0) {
        [item selectMediaOption:nil inMediaSelectionGroup:group];
        return;
    }
    for (AVMediaSelectionOption *option in group.options) {
        NSString *tag = option.locale.languageCode ?: @"";
        if ([tag isEqualToString:self.subtitlePreference] || [option.displayName isEqualToString:self.subtitlePreference]) {
            [item selectMediaOption:option inMediaSelectionGroup:group];
            return;
        }
    }
}

#pragma mark - Sidecar dual captions

// Downloaded files with caption sidecars (<basename>.<lang>.vtt +
// manifest, written by YMDownload.x) get the online dual-caption overlay:
// original row at the bottom, translation at the top, same style, drag
// positions and word highlight. Without sidecars nothing changes and the
// muxed-in tracks stay AVPlayer's. With both rows ours, the native
// legible track is deselected so it never duplicates a row; with a
// single sidecar row, a native track in another language fills the
// other row instead of duplicating ours.
- (BOOL)sidecarCaptionsActive {
    return self.sidecarOverlayEnabled &&
        (self.sidecarOriginalCues.count > 0 || self.sidecarTranslationCues.count > 0);
}

- (void)clearSidecarCaptions {
    self.sidecarGeneration++;
    self.sidecarOriginalTrack = nil;
    self.sidecarTranslationTrack = nil;
    self.sidecarOriginalCues = nil;
    self.sidecarTranslationCues = nil;
    YMDualHideCaptionRow(self.sidecarOriginalLabel);
    YMDualHideCaptionRow(self.sidecarTranslationLabel);
    [self removeSidecarPeriodicObserver];
}

- (void)loadSidecarCaptionsForRow:(YMLibraryRow *)row {
    [self clearSidecarCaptions];
    if (!row || row.isAudio || row.path.length == 0) return;
    NSArray<NSDictionary *> *tracks =
        YMSidecarCaptionTracksForVideoURL([NSURL fileURLWithPath:row.path]);
    if (tracks.count == 0) return;
    NSString *target = YMDualTargetLanguageCode();
    NSDictionary *translation = nil, *original = nil;
    // A track in the currently picked translation language wins the top
    // row, then the manifest role, then any second selected track.
    if (target)
        for (NSDictionary *track in tracks)
            if ([YMDualBaseLanguageCode(track[@"lang"]) isEqualToString:YMDualBaseLanguageCode(target)])
                { translation = track; break; }
    if (!translation)
        for (NSDictionary *track in tracks)
            if ([track[@"role"] isEqualToString:@"translation"]) { translation = track; break; }
    for (NSDictionary *track in tracks)
        if (track != translation && [track[@"role"] isEqualToString:@"original"])
            { original = track; break; }
    if (!original)
        for (NSDictionary *track in tracks)
            if (track != translation) { original = track; break; }
    if (!translation && original)
        for (NSDictionary *track in tracks)
            if (track != original) { translation = track; break; }
    // Two tracks in one language (manual + auto) would show the same
    // text twice: keep the original row only.
    if (original && translation &&
        [YMDualBaseLanguageCode(original[@"lang"]) isEqualToString:YMDualBaseLanguageCode(translation[@"lang"])])
        translation = nil;
    if (!original && !translation) return;
    self.sidecarOriginalTrack = original;
    self.sidecarTranslationTrack = translation;
    // Deselect/adjust the native track right away so the muxed-in row
    // does not flash under ours while the VTTs parse.
    [self applySidecarNativeSelectionForItem:self.player.currentItem];
    NSUInteger generation = self.sidecarGeneration;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray *originalCues = original
            ? YMDualCuesFromVTTData([NSData dataWithContentsOfFile:original[@"path"]]) : nil;
        NSArray *translationCues = translation
            ? YMDualCuesFromVTTData([NSData dataWithContentsOfFile:translation[@"path"]]) : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || !strongSelf.active ||
                strongSelf.sidecarGeneration != generation ||
                strongSelf.currentRow != row) return;
            if (!originalCues && !translationCues) {
                // Unreadable sidecars: back to plain native subtitles.
                [strongSelf clearSidecarCaptions];
                [strongSelf restoreNativeSubtitleSelection];
                [strongSelf rebuildMenu];
                return;
            }
            strongSelf.sidecarOriginalCues = originalCues;
            strongSelf.sidecarTranslationCues = translationCues;
            if (strongSelf.sidecarOverlayEnabled) {
                [strongSelf applySidecarNativeSelectionForItem:strongSelf.player.currentItem];
                [strongSelf installSidecarPeriodicObserver];
                [strongSelf refreshSidecarCaptions];
            }
            [strongSelf rebuildMenu];
        });
    });
}

// Keeps AVPlayer's own legible render from duplicating an overlay row.
- (void)applySidecarNativeSelectionForItem:(AVPlayerItem *)item {
    if (!item || !self.sidecarOverlayEnabled ||
        (!self.sidecarOriginalTrack && !self.sidecarTranslationTrack)) return;
    AVMediaSelectionGroup *group = [self legibleGroupForItem:item];
    if (!group) return;   // not loaded yet; re-applied when the item is ready
    if (self.sidecarOriginalTrack && self.sidecarTranslationTrack) {
        [item selectMediaOption:nil inMediaSelectionGroup:group];
        return;
    }
    // One overlay row: pair it with a native track in another language
    // (preferring the picked translation next to our original row).
    NSDictionary *sidecar = self.sidecarOriginalTrack ?: self.sidecarTranslationTrack;
    NSString *preferred = self.sidecarOriginalTrack ? YMDualTargetLanguageCode() : nil;
    AVMediaSelectionOption *pick = nil;
    for (AVMediaSelectionOption *option in group.options) {
        NSString *lang = option.locale.languageCode ?: @"";
        if ([YMDualBaseLanguageCode(lang) isEqualToString:YMDualBaseLanguageCode(sidecar[@"lang"])])
            continue;
        if (preferred &&
            [YMDualBaseLanguageCode(lang) isEqualToString:YMDualBaseLanguageCode(preferred)]) {
            pick = option;
            break;
        }
        if (!pick) pick = option;
    }
    [item selectMediaOption:pick inMediaSelectionGroup:group];
}

// Overlay off (menu) or sidecars unusable: the user's native subtitle
// choice applies again, or the system default when never touched.
- (void)restoreNativeSubtitleSelection {
    AVPlayerItem *item = self.player.currentItem;
    if (!item) return;
    if (self.subtitlePreference) {
        [self applySubtitlePreferenceToItem:item];
        return;
    }
    AVMediaSelectionGroup *group = [self legibleGroupForItem:item];
    if (group) [item selectMediaOption:group.defaultOption inMediaSelectionGroup:group];
}

- (void)setSidecarOverlayEnabled:(BOOL)enabled {
    if (_sidecarOverlayEnabled == enabled) return;
    _sidecarOverlayEnabled = enabled;
    if (enabled) {
        [self applySidecarNativeSelectionForItem:self.player.currentItem];
        if ([self sidecarCaptionsActive]) [self installSidecarPeriodicObserver];
        [self refreshSidecarCaptions];
    } else {
        YMDualHideCaptionRow(self.sidecarOriginalLabel);
        YMDualHideCaptionRow(self.sidecarTranslationLabel);
        [self removeSidecarPeriodicObserver];
        [self restoreNativeSubtitleSelection];
    }
    [self rebuildMenu];
}

// 0.1s tick while the overlay is up: cue changes and word highlight stay
// in sync through pause (refresh on rate change), scrub and seek (the
// observer fires on the new time; seek completion refreshes too).
- (void)installSidecarPeriodicObserver {
    if (self.sidecarPeriodicObserver || !self.player) return;
    __weak typeof(self) weakSelf = self;
    self.sidecarPeriodicObserver =
        [self.player addPeriodicTimeObserverForInterval:CMTimeMake(1, 10)
                                                  queue:dispatch_get_main_queue()
                                             usingBlock:^(__unused CMTime time) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf && strongSelf.active) [strongSelf refreshSidecarCaptions];
        }];
}

- (void)removeSidecarPeriodicObserver {
    if (!self.sidecarPeriodicObserver) return;
    if (self.player) [self.player removeTimeObserver:self.sidecarPeriodicObserver];
    self.sidecarPeriodicObserver = nil;
}

- (void)refreshSidecarCaptions {
    if (!self.active || !self.playerVC) return;
    if (![self sidecarCaptionsActive]) {
        YMDualHideCaptionRow(self.sidecarOriginalLabel);
        YMDualHideCaptionRow(self.sidecarTranslationLabel);
        return;
    }
    UIView *host = self.playerVC.contentOverlayView;
    if (!host) return;
    if (self.sidecarOriginalCues && !self.sidecarOriginalLabel)
        self.sidecarOriginalLabel = YMDualMakeCaptionLabel(YES);
    if (self.sidecarTranslationCues && !self.sidecarTranslationLabel)
        self.sidecarTranslationLabel = YMDualMakeCaptionLabel(NO);
    NSMutableArray<UILabel *> *labels = [NSMutableArray array];
    if (self.sidecarOriginalCues && self.sidecarOriginalLabel) {
        YMDualLayoutCaptionLabel(self.sidecarOriginalLabel, YES, host);
        [labels addObject:self.sidecarOriginalLabel];
    }
    if (self.sidecarTranslationCues && self.sidecarTranslationLabel) {
        YMDualLayoutCaptionLabel(self.sidecarTranslationLabel, NO, host);
        [labels addObject:self.sidecarTranslationLabel];
    }
    YMDualApplyCaptionStyleToLabels(labels);
    double time = CMTimeGetSeconds(self.player.currentTime);
    if (!isfinite(time) || time < 0) time = 0;
    if (self.sidecarOriginalCues)
        YMDualShowCaptionRow(self.sidecarOriginalLabel, self.sidecarOriginalCues, time);
    else
        YMDualHideCaptionRow(self.sidecarOriginalLabel);
    if (self.sidecarTranslationCues)
        YMDualShowCaptionRow(self.sidecarTranslationLabel, self.sidecarTranslationCues, time);
    else
        YMDualHideCaptionRow(self.sidecarTranslationLabel);
    // Layout brings the rows to the front; the queue controls and the
    // conversion spinner stay clickable/visible above them.
    if (self.overlayBar) [host bringSubviewToFront:self.overlayBar];
    if (self.unlockButton && !self.unlockButton.hidden) [host bringSubviewToFront:self.unlockButton];
    if (self.convertingView && !self.convertingView.hidden)
        [host bringSubviewToFront:self.convertingView];
}

#pragma mark - Transport

- (BOOL)isPlaying {
    return self.player && self.player.timeControlStatus != AVPlayerTimeControlStatusPaused;
}

- (void)play {
    if (!self.active || !self.player) return;
    ymLibraryPlaybackSuppressed = NO;
    YMLibraryActivatePlaybackSession();
    [self.player playImmediatelyAtRate:self.playbackRate];
}

- (void)pause {
    [self.player pause];
    [self saveCurrentPosition];
    [self updateNowPlaying];
}

- (void)togglePlayPause {
    if ([self isPlaying]) [self pause];
    else [self play];
}

- (void)seekToTime:(double)seconds {
    if (!self.player) return;
    double duration = CMTimeGetSeconds(self.player.currentItem.duration);
    double target = MAX(seconds, 0);
    if (duration > 0 && isfinite(duration)) target = MIN(target, duration);
    BOOL wasPlaying = [self isPlaying];
    __weak typeof(self) weakSelf = self;
    [self.player seekToTime:CMTimeMakeWithSeconds(target, 600)
            toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero
          completionHandler:^(__unused BOOL finished) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.active) return;
        strongSelf.lastObservedTime = target;
        [strongSelf refreshSidecarCaptions];
        if (wasPlaying && strongSelf.player.rate == 0) [strongSelf play];
        [strongSelf saveCurrentPosition];
        [strongSelf updateNowPlaying];
    }];
}

- (BOOL)seekByInterval:(CGFloat)delta {
    if (!self.active || !self.player) return NO;
    double current = CMTimeGetSeconds(self.player.currentTime);
    if (!isfinite(current)) return NO;
    dispatch_async(dispatch_get_main_queue(), ^{ [self seekToTime:current + delta]; });
    return YES;
}

- (void)setPlaybackRate:(float)rate {
    self.playbackRate = MIN(MAX(rate, 0.5f), 2.0f);
    [[NSUserDefaults standardUserDefaults] setFloat:self.playbackRate forKey:kYMLibraryPlaybackRateDefaultsKey];
    if ([self isPlaying]) self.player.rate = self.playbackRate;
    [self rebuildMenu];
    [self updateNowPlaying];
}

#pragma mark - Position saving

- (void)saveCurrentPosition {
    if (!self.currentRow || !self.player.currentItem) return;
    double position = CMTimeGetSeconds(self.player.currentTime);
    double duration = CMTimeGetSeconds(self.player.currentItem.duration);
    if (!isfinite(position) || !isfinite(duration)) return;
    [YMLibraryHelpers savePlaybackPosition:position duration:duration
                                    forURL:[NSURL fileURLWithPath:self.currentRow.path]];
}

#pragma mark - Player observers

- (void)installPlayerObservers {
    [self.player addObserver:self forKeyPath:@"rate" options:0 context:kYMLibraryRateContext];
    [self.player addObserver:self forKeyPath:@"timeControlStatus" options:0 context:kYMLibraryTimeControlContext];
    __weak typeof(self) weakSelf = self;
    self.periodicObserver = [self.player addPeriodicTimeObserverForInterval:CMTimeMake(1, 1)
                                                                      queue:dispatch_get_main_queue()
                                                                 usingBlock:^(CMTime time) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.active) return;
        double seconds = CMTimeGetSeconds(time);
        if (!isfinite(seconds)) return;
        // A jump the periodic tick cannot explain is a scrub in the system UI: resync Now Playing.
        if (fabs(seconds - strongSelf.lastObservedTime) > 2.5 && strongSelf.lastObservedTime > 0) {
            [strongSelf updateNowPlaying];
            [strongSelf saveCurrentPosition];
        }
        strongSelf.lastObservedTime = seconds;
        [strongSelf refreshSidecarCaptions];
        if (++strongSelf.saveTick >= 5) {
            strongSelf.saveTick = 0;
            [strongSelf saveCurrentPosition];
        }
    }];
}

- (void)removePlayerObservers {
    if (self.periodicObserver) {
        [self.player removeTimeObserver:self.periodicObserver];
        self.periodicObserver = nil;
    }
    [self.player removeObserver:self forKeyPath:@"rate" context:kYMLibraryRateContext];
    [self.player removeObserver:self forKeyPath:@"timeControlStatus" context:kYMLibraryTimeControlContext];
    if (self.observedItem) {
        [self.observedItem removeObserver:self forKeyPath:@"status" context:kYMLibraryItemStatusContext];
        [[NSNotificationCenter defaultCenter] removeObserver:self name:AVPlayerItemDidPlayToEndTimeNotification object:self.observedItem];
        self.observedItem = nil;
    }
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        });
        return;
    }
    if (context == kYMLibraryRateContext) {
        if (!self.active) return;
        float rate = self.player.rate;
        if (rate != 0) {
            ymLibraryPlaybackSuppressed = NO;
            // The system play button resets the rate to 1.0; the chosen speed wins.
            if (rate == 1.0f && self.playbackRate != 1.0f) self.player.rate = self.playbackRate;
        } else {
            [self saveCurrentPosition];
        }
        [self refreshSidecarCaptions];
        [self updateNowPlaying];
        [self pokeOverlay]; // play starts the hide timer, pause keeps controls
    } else if (context == kYMLibraryTimeControlContext) {
        if (!self.active) return;
        if (self.player.timeControlStatus == AVPlayerTimeControlStatusPaused) [self saveCurrentPosition];
        [self updateNowPlaying];
    } else if (context == kYMLibraryItemStatusContext) {
        AVPlayerItem *item = object;
        if (item != self.observedItem) return; // stale item from a previous load
        if (item.status == AVPlayerItemStatusReadyToPlay) {
            [self applySubtitlePreferenceToItem:item];
            [self applySidecarNativeSelectionForItem:item];
            [self refreshSidecarCaptions];
            [self rebuildMenu];
            [self updateNowPlaying];
        } else if (item.status == AVPlayerItemStatusFailed && self.active) {
            NSLog(@"[YouMod][LibraryPlayer] item failed: %@", item.error);
            // Direct playback failed (unsupported codec/profile on this chip):
            // fall back to the conversion cache once per file instead of a
            // dead-end alert. Resume position, queue, rate and captions are
            // reapplied by loadItemAtIndex, so nothing else changes.
            YMLibraryRow *row = self.currentRow;
            NSURL *cacheURL = row ? [YMLibraryPlayerController convertedCacheURLForRow:row] : nil;
            BOOL alreadyConverted = cacheURL && [self.currentPlayableURL.path isEqualToString:cacheURL.path];
            if (row && !alreadyConverted && ![self.conversionFallbackPaths containsObject:row.path]) {
                [self.conversionFallbackPaths addObject:row.path];
                NSInteger index = self.index;
                NSUInteger generation = ++self.generation;
                self.pendingIndex = index;
                self.convertingView.hidden = NO;
                __weak typeof(self) weakSelf = self;
                [YMLibraryPlayerController convertRow:row completion:^(NSURL *convertedURL, NSString *failure) {
                    __strong typeof(weakSelf) strongSelf = weakSelf;
                    if (!strongSelf || !strongSelf.active || strongSelf.generation != generation) return;
                    strongSelf.convertingView.hidden = YES;
                    strongSelf.pendingIndex = -1;
                    if (convertedURL) {
                        [strongSelf loadItemAtIndex:index playableURL:convertedURL autoplay:YES];
                    } else {
                        [strongSelf presentConversionFailure:failure row:row];
                    }
                }];
            } else {
                [self presentConversionFailure:item.error.localizedDescription row:row];
            }
        }
    } else {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
    }
}

#pragma mark - Now Playing + remote commands

- (NSString *)channelForRow:(YMLibraryRow *)row {
    NSDictionary *metadata = [YMLibraryHelpers metadataForURL:[NSURL fileURLWithPath:row.path]];
    NSString *channel = metadata[@"channel"] ?: metadata[@"author"];
    if ([channel isKindOfClass:[NSString class]] && channel.length > 0) return channel;
    // Fall back to an artist tag embedded in the file itself, when the muxer wrote one.
    for (AVMetadataItem *item in self.player.currentItem.asset.commonMetadata) {
        if ([item.commonKey isEqualToString:AVMetadataCommonKeyArtist]) {
            NSString *artist = item.stringValue;
            if (artist.length > 0) return artist;
        }
    }
    return nil;
}

- (void)updateNowPlaying {
    if (!self.active || !self.currentRow) return;
    YMLibraryRow *row = self.currentRow;
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    info[MPMediaItemPropertyTitle] = row.title ?: @"";
    if (![self.cachedArtworkPath isEqualToString:row.path]) self.cachedChannel = [self channelForRow:row];
    if (self.cachedChannel) info[MPMediaItemPropertyArtist] = self.cachedChannel;
    double duration = CMTimeGetSeconds(self.player.currentItem.duration);
    if (duration > 0 && isfinite(duration)) info[MPMediaItemPropertyPlaybackDuration] = @(duration);
    double elapsed = CMTimeGetSeconds(self.player.currentTime);
    info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = @(isfinite(elapsed) ? MAX(elapsed, 0) : 0);
    info[MPNowPlayingInfoPropertyPlaybackRate] = @(self.player.rate);
    info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = @(self.playbackRate);
    info[MPNowPlayingInfoPropertyIsLiveStream] = @NO;
    info[MPNowPlayingInfoPropertyMediaType] = @(row.isAudio ? MPNowPlayingInfoMediaTypeAudio : MPNowPlayingInfoMediaTypeVideo);
    info[MPNowPlayingInfoPropertyPlaybackQueueIndex] = @(self.index);
    info[MPNowPlayingInfoPropertyPlaybackQueueCount] = @(self.queue.count);
    if (![self.cachedArtworkPath isEqualToString:row.path]) {
        self.cachedArtworkPath = row.path;
        UIImage *artwork = row.isAudio ? nil : row.thumbnail;
        if (!artwork) {
            NSData *sibling = [NSData dataWithContentsOfURL:[YMLibraryHelpers siblingThumbnailURL:[NSURL fileURLWithPath:row.path]]];
            if (sibling) artwork = [UIImage imageWithData:sibling];
        }
        self.cachedArtwork = artwork
            ? [[MPMediaItemArtwork alloc] initWithBoundsSize:artwork.size requestHandler:^UIImage * _Nonnull(CGSize size) { return artwork; }]
            : nil;
    }
    if (self.cachedArtwork) info[MPMediaItemPropertyArtwork] = self.cachedArtwork;
    [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo = info;
    if (@available(iOS 13.0, *)) {
        [MPNowPlayingInfoCenter defaultCenter].playbackState =
            [self isPlaying] ? MPNowPlayingPlaybackStatePlaying : MPNowPlayingPlaybackStatePaused;
    }
}

// YouTube's own handlers for these commands stay registered and also fire; a delayed
// pause keeps its player from joining in. Ours are removed again on teardown and the
// previous enabled states restored (Player.x re-applies its skip remapping after us).
- (void)installRemoteCommands {
    MPRemoteCommandCenter *center = [MPRemoteCommandCenter sharedCommandCenter];
    __weak typeof(self) weakSelf = self;
    void (^pauseYouTubeSoon)(void) = ^{
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (weakSelf.active) [YouModCurrentPlayerViewController pause];
        });
    };
    NSArray<NSArray *> *handlers = @[
        @[center.playCommand, ^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
            dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf play]; });
            pauseYouTubeSoon();
            return MPRemoteCommandHandlerStatusSuccess;
        }],
        @[center.pauseCommand, ^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
            dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf pause]; });
            return MPRemoteCommandHandlerStatusSuccess;
        }],
        @[center.togglePlayPauseCommand, ^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
            dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf togglePlayPause]; });
            pauseYouTubeSoon();
            return MPRemoteCommandHandlerStatusSuccess;
        }],
        @[center.nextTrackCommand, ^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
            dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf playNext]; });
            pauseYouTubeSoon();
            return MPRemoteCommandHandlerStatusSuccess;
        }],
        @[center.previousTrackCommand, ^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
            dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf playPrevious]; });
            pauseYouTubeSoon();
            return MPRemoteCommandHandlerStatusSuccess;
        }],
        @[center.changePlaybackPositionCommand, ^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
            double target = [(MPChangePlaybackPositionCommandEvent *)event positionTime];
            dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf seekToTime:target]; });
            return MPRemoteCommandHandlerStatusSuccess;
        }],
    ];
    for (NSArray *pair in handlers) {
        MPRemoteCommand *command = pair[0];
        YMLibraryRemoteHandler handler = pair[1];
        [self.savedCommandStates addObject:@[command, @(command.enabled)]];
        id token = [command addTargetWithHandler:handler];
        if (token) [self.remoteTargets addObject:@[command, token]];
        command.enabled = YES;
    }
    // Skip back/forward keep Player.x's handlers; seekByInterval: routes them to us while active.
    for (MPRemoteCommand *command in @[center.skipBackwardCommand, center.skipForwardCommand]) {
        [self.savedCommandStates addObject:@[command, @(command.enabled)]];
        command.enabled = YES;
    }
}

- (void)removeRemoteCommands {
    for (NSArray *pair in self.remoteTargets) {
        [(MPRemoteCommand *)pair[0] removeTarget:pair[1]];
    }
    [self.remoteTargets removeAllObjects];
    for (NSArray *pair in self.savedCommandStates) {
        [(MPRemoteCommand *)pair[0] setEnabled:[pair[1] boolValue]];
    }
    [self.savedCommandStates removeAllObjects];
    // Re-apply the main player's skip/previous/next configuration over the restored states.
    [YouModRemoteSkipCommands configure];
}

#pragma mark - Interruptions and route changes

- (void)installInterruptionObservers {
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:self selector:@selector(audioSessionInterrupted:) name:AVAudioSessionInterruptionNotification object:nil];
    [center addObserver:self selector:@selector(audioRouteChanged:) name:AVAudioSessionRouteChangeNotification object:nil];
}

- (void)removeInterruptionObservers {
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center removeObserver:self name:AVAudioSessionInterruptionNotification object:nil];
    [center removeObserver:self name:AVAudioSessionRouteChangeNotification object:nil];
}

- (void)audioSessionInterrupted:(NSNotification *)note {
    if (!self.active) return;
    AVAudioSessionInterruptionType type = [note.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
    if (type == AVAudioSessionInterruptionTypeBegan) {
        self.wasPlayingBeforeInterruption = [self isPlaying];
        // Keep the background keep-alive from resurrecting playback during a call.
        ymLibraryPlaybackSuppressed = YES;
        [self.player pause];
        [self saveCurrentPosition];
        [self updateNowPlaying];
    } else if (type == AVAudioSessionInterruptionTypeEnded) {
        AVAudioSessionInterruptionOptions options = [note.userInfo[AVAudioSessionInterruptionOptionKey] unsignedIntegerValue];
        BOOL shouldResume = (options & AVAudioSessionInterruptionOptionShouldResume) != 0;
        if (shouldResume && self.wasPlayingBeforeInterruption) {
            [self play]; // clears the suppression flag and reactivates the session
        } else {
            ymLibraryPlaybackSuppressed = NO;
        }
        self.wasPlayingBeforeInterruption = NO;
    }
}

- (void)audioRouteChanged:(NSNotification *)note {
    if (!self.active) return;
    AVAudioSessionRouteChangeReason reason = [note.userInfo[AVAudioSessionRouteChangeReasonKey] unsignedIntegerValue];
    if (reason == AVAudioSessionRouteChangeReasonOldDeviceUnavailable && [self isPlaying]) {
        // Headphones/Bluetooth went away: pause instead of blasting from the speaker,
        // and keep the background keep-alive from restarting it.
        ymLibraryPlaybackSuppressed = YES;
        [self.player pause];
        [self saveCurrentPosition];
        [self updateNowPlaying];
    }
}

#pragma mark - Overlay UI

- (UIButton *)overlayButtonWithSymbol:(NSString *)symbol label:(NSString *)label action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightSemibold];
    [button setImage:[UIImage systemImageNamed:symbol withConfiguration:config] forState:UIControlStateNormal];
    button.tintColor = [UIColor whiteColor];
    button.backgroundColor = [UIColor colorWithWhite:0 alpha:0.45];
    button.layer.cornerRadius = 19;
    button.accessibilityLabel = label;
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [button.widthAnchor constraintEqualToConstant:38].active = YES;
    [button.heightAnchor constraintEqualToConstant:38].active = YES;
    return button;
}

- (void)buildOverlay {
    UIView *overlay = self.playerVC.contentOverlayView;
    if (!overlay) return;
    self.previousButton = [self overlayButtonWithSymbol:@"backward.end.fill"
                                                  label:[YMLibraryHelpers localizedText:@"LIBRARY_PLAYER_PREVIOUS" fallback:@"Previous"]
                                                 action:@selector(previousTapped)];
    self.nextButton = [self overlayButtonWithSymbol:@"forward.end.fill"
                                              label:[YMLibraryHelpers localizedText:@"LIBRARY_PLAYER_NEXT" fallback:@"Next"]
                                             action:@selector(nextTapped)];
    self.shuffleButton = [self overlayButtonWithSymbol:@"shuffle"
                                                 label:[YMLibraryHelpers localizedText:@"LIBRARY_PLAYER_SHUFFLE" fallback:@"Shuffle"]
                                                action:@selector(shuffleTapped)];
    self.repeatButton = [self overlayButtonWithSymbol:@"repeat"
                                                label:[YMLibraryHelpers localizedText:@"LIBRARY_PLAYER_REPEAT" fallback:@"Repeat"]
                                               action:@selector(repeatTapped)];
    UIButton *pipButton = [self overlayButtonWithSymbol:@"pip.enter"
                                                  label:LOC(@"PLAYER_PIP")
                                                 action:@selector(pipTapped)];
    self.menuButton = [self overlayButtonWithSymbol:@"ellipsis"
                                              label:[YMLibraryHelpers localizedText:@"LIBRARY_PLAYER_MENU" fallback:@"Playback options"]
                                             action:@selector(menuTapped)];
    self.menuButton.showsMenuAsPrimaryAction = YES;

    // AirPlay: AVPlayer sends video+audio to the TV natively.
    AVRoutePickerView *routePicker = [[AVRoutePickerView alloc] initWithFrame:CGRectMake(0, 0, 38, 38)];
    routePicker.tintColor = [UIColor whiteColor];
    routePicker.activeTintColor = [YMHelpers accentColor];
    routePicker.backgroundColor = [UIColor colorWithWhite:0 alpha:0.45];
    routePicker.layer.cornerRadius = 19;
    routePicker.accessibilityLabel = LOC(@"PLAYER_AIRPLAY");
    [routePicker.widthAnchor constraintEqualToConstant:38].active = YES;
    [routePicker.heightAnchor constraintEqualToConstant:38].active = YES;
    self.overlayBar = [[UIStackView alloc] initWithArrangedSubviews:@[
        self.previousButton, self.nextButton, self.shuffleButton, self.repeatButton, routePicker, pipButton, self.menuButton]];
    self.overlayBar.axis = UILayoutConstraintAxisHorizontal;
    self.overlayBar.spacing = 8;
    self.overlayBar.translatesAutoresizingMaskIntoConstraints = NO;
    [overlay addSubview:self.overlayBar];
    [NSLayoutConstraint activateConstraints:@[
        [self.overlayBar.topAnchor constraintEqualToAnchor:overlay.safeAreaLayoutGuide.topAnchor constant:8],
        [self.overlayBar.trailingAnchor constraintEqualToAnchor:overlay.safeAreaLayoutGuide.trailingAnchor constant:-12],
    ]];

    // Conversion spinner pill, centered.
    self.convertingView = [UIView new];
    self.convertingView.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    self.convertingView.layer.cornerRadius = 14;
    self.convertingView.hidden = YES;
    self.convertingView.translatesAutoresizingMaskIntoConstraints = NO;
    UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    spinner.color = [UIColor whiteColor];
    [spinner startAnimating];
    spinner.translatesAutoresizingMaskIntoConstraints = NO;
    UILabel *convertingLabel = [UILabel new];
    convertingLabel.text = LOC(@"LIBRARY_CONVERTING");
    convertingLabel.textColor = [UIColor whiteColor];
    convertingLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    convertingLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.convertingView addSubview:spinner];
    [self.convertingView addSubview:convertingLabel];
    [overlay addSubview:self.convertingView];
    [NSLayoutConstraint activateConstraints:@[
        [self.convertingView.centerXAnchor constraintEqualToAnchor:overlay.centerXAnchor],
        [self.convertingView.centerYAnchor constraintEqualToAnchor:overlay.centerYAnchor],
        [spinner.leadingAnchor constraintEqualToAnchor:self.convertingView.leadingAnchor constant:14],
        [spinner.centerYAnchor constraintEqualToAnchor:self.convertingView.centerYAnchor],
        [convertingLabel.leadingAnchor constraintEqualToAnchor:spinner.trailingAnchor constant:10],
        [convertingLabel.trailingAnchor constraintEqualToAnchor:self.convertingView.trailingAnchor constant:-14],
        [convertingLabel.topAnchor constraintEqualToAnchor:self.convertingView.topAnchor constant:12],
        [convertingLabel.bottomAnchor constraintEqualToAnchor:self.convertingView.bottomAnchor constant:-12],
    ]];

    // Audio files get artwork + title instead of a black screen.
    self.audioArtworkView = [UIImageView new];
    self.audioArtworkView.contentMode = UIViewContentModeScaleAspectFit;
    self.audioArtworkView.layer.cornerRadius = 12;
    self.audioArtworkView.clipsToBounds = YES;
    self.audioArtworkView.hidden = YES;
    self.audioArtworkView.translatesAutoresizingMaskIntoConstraints = NO;
    self.audioTitleLabel = [UILabel new];
    self.audioTitleLabel.textColor = [UIColor whiteColor];
    self.audioTitleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    self.audioTitleLabel.textAlignment = NSTextAlignmentCenter;
    self.audioTitleLabel.numberOfLines = 2;
    self.audioTitleLabel.hidden = YES;
    self.audioTitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [overlay addSubview:self.audioArtworkView];
    [overlay addSubview:self.audioTitleLabel];
    [NSLayoutConstraint activateConstraints:@[
        [self.audioArtworkView.centerXAnchor constraintEqualToAnchor:overlay.centerXAnchor],
        [self.audioArtworkView.centerYAnchor constraintEqualToAnchor:overlay.centerYAnchor constant:-30],
        [self.audioArtworkView.widthAnchor constraintEqualToConstant:220],
        [self.audioArtworkView.heightAnchor constraintEqualToConstant:220],
        [self.audioTitleLabel.topAnchor constraintEqualToAnchor:self.audioArtworkView.bottomAnchor constant:16],
        [self.audioTitleLabel.leadingAnchor constraintEqualToAnchor:overlay.safeAreaLayoutGuide.leadingAnchor constant:24],
        [self.audioTitleLabel.trailingAnchor constraintEqualToAnchor:overlay.safeAreaLayoutGuide.trailingAnchor constant:-24],
    ]];
    self.unlockButton = [self overlayButtonWithSymbol:@"lock.fill"
                                                label:LOC(@"PLAYER_UNLOCK_CONTROLS")
                                               action:@selector(unlockTapped)];
    self.unlockButton.hidden = YES;
    self.unlockButton.translatesAutoresizingMaskIntoConstraints = NO;
    [overlay addSubview:self.unlockButton];
    [NSLayoutConstraint activateConstraints:@[
        [self.unlockButton.trailingAnchor constraintEqualToAnchor:overlay.safeAreaLayoutGuide.trailingAnchor constant:-12],
        [self.unlockButton.bottomAnchor constraintEqualToAnchor:overlay.safeAreaLayoutGuide.bottomAnchor constant:-72],
    ]];
    // A tap anywhere on the video brings the overlay bar back from its
    // fade. Pure observer: never cancels touches and recognizes alongside
    // the system player's own gestures (controls toggle, double-tap seek).
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self
                                                                          action:@selector(overlayTapRecognized)];
    tap.cancelsTouchesInView = NO;
    tap.delegate = self;
    [self.playerVC.view addGestureRecognizer:tap];
    // Left-half vertical swipe = brightness, right half = volume.
    [YMAdjustGestureController installOnView:self.playerVC.view];
    [self pokeOverlay];
}

- (void)overlayTapRecognized {
    if (self.active && !self.controlsLocked) [self pokeOverlay];
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    return YES;
}

// Controls auto-hide fully after 3 idle seconds while playing so nothing
// sits on the video; any tap brings them back and restarts the timer. On
// pause they stay visible. Caption rows are separate views, untouched.
- (void)pokeOverlay {
    if (self.controlsLocked) return;
    self.overlayBar.alpha = 1.0;
    self.overlayBar.userInteractionEnabled = YES;
    self.overlayBar.accessibilityElementsHidden = NO;
    [self.overlayFadeTimer invalidate];
    __weak typeof(self) weakSelf = self;
    self.overlayFadeTimer = [NSTimer scheduledTimerWithTimeInterval:3.0 repeats:NO block:^(__unused NSTimer *timer) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.active) return;
        if (![strongSelf isPlaying]) return; // paused: controls stay
        if (strongSelf.playerVC.presentedViewController) { [strongSelf pokeOverlay]; return; }
        [UIView animateWithDuration:0.35 animations:^{
            strongSelf.overlayBar.alpha = 0.0;
        } completion:^(__unused BOOL finished) {
            if (strongSelf.overlayBar.alpha == 0.0) {
                strongSelf.overlayBar.userInteractionEnabled = NO;
                strongSelf.overlayBar.accessibilityElementsHidden = YES;
            }
        }];
    }];
}

- (void)refreshOverlay {
    if (!self.overlayBar) return;
    UIColor *accent = [YMHelpers accentColor];
    UIColor *dim = [UIColor colorWithWhite:1 alpha:0.65];
    self.shuffleButton.tintColor = self.shuffle ? accent : dim;
    self.shuffleButton.accessibilityValue = self.shuffle
        ? [YMLibraryHelpers localizedText:@"LIBRARY_PLAYER_ON" fallback:@"On"]
        : [YMLibraryHelpers localizedText:@"LIBRARY_PLAYER_OFF" fallback:@"Off"];
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightSemibold];
    NSString *repeatSymbol = self.repeatMode == YMLibraryRepeatModeOne ? @"repeat.1" : @"repeat";
    [self.repeatButton setImage:[UIImage systemImageNamed:repeatSymbol withConfiguration:config] forState:UIControlStateNormal];
    self.repeatButton.tintColor = self.repeatMode == YMLibraryRepeatModeOff ? dim : accent;
    self.repeatButton.accessibilityValue = self.repeatMode == YMLibraryRepeatModeOne
        ? [YMLibraryHelpers localizedText:@"LIBRARY_PLAYER_REPEAT_ONE" fallback:@"One"]
        : self.repeatMode == YMLibraryRepeatModeAll
            ? [YMLibraryHelpers localizedText:@"LIBRARY_PLAYER_REPEAT_ALL" fallback:@"All"]
            : [YMLibraryHelpers localizedText:@"LIBRARY_PLAYER_OFF" fallback:@"Off"];
    BOOL hasNext = self.orderPosition + 1 < (NSInteger)self.order.count || self.repeatMode == YMLibraryRepeatModeAll;
    self.nextButton.enabled = hasNext;
    self.nextButton.alpha = hasNext ? 1.0 : 0.4;
    BOOL audio = self.currentRow.isAudio;
    self.audioArtworkView.hidden = !audio;
    self.audioTitleLabel.hidden = !audio;
    if (audio) {
        UIImage *artwork = nil;
        NSData *sibling = [NSData dataWithContentsOfURL:[YMLibraryHelpers siblingThumbnailURL:[NSURL fileURLWithPath:self.currentRow.path]]];
        if (sibling) artwork = [UIImage imageWithData:sibling];
        self.audioArtworkView.image = artwork ?: self.currentRow.thumbnail;
        self.audioArtworkView.tintColor = artwork ? nil : [UIColor whiteColor];
        self.audioTitleLabel.text = self.currentRow.title;
    }
    [self rebuildMenu];
    [self pokeOverlay];
}

- (void)previousTapped {
    [self pokeOverlay];
    [self playPrevious];
}

- (void)nextTapped {
    [self pokeOverlay];
    [self playNext];
}

- (void)shuffleTapped {
    self.shuffle = !self.shuffle;
    [self rebuildOrderKeepingCurrent];
    [self refreshOverlay];
}

- (void)repeatTapped {
    self.repeatMode = (YMLibraryRepeatMode)((self.repeatMode + 1) % 3);
    [self refreshOverlay];
}

- (void)pipTapped {
    [self pokeOverlay];
    [self startPictureInPicture];
}

- (void)menuTapped {
    [self pokeOverlay];
    [self rebuildMenu];
}

- (void)setSleepMinutes:(NSInteger)minutes {
    _sleepMinutes = minutes;
    [self.sleepTimer invalidate];
    self.sleepTimer = nil;
    if (minutes > 0) {
        __weak typeof(self) weakSelf = self;
        self.sleepTimer = [NSTimer scheduledTimerWithTimeInterval:minutes * 60.0 repeats:NO
            block:^(__unused NSTimer *timer) {
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf || !strongSelf.active) return;
                strongSelf->_sleepMinutes = 0;
                [strongSelf pause];
                [strongSelf rebuildMenu];
                [strongSelf pokeOverlay];
            }];
    }
    [self rebuildMenu];
    [self pokeOverlay];
}

- (void)lockTapped {
    self.controlsLocked = YES;
    [self.overlayFadeTimer invalidate];
    self.overlayBar.alpha = 0.0;
    self.overlayBar.userInteractionEnabled = NO;
    self.unlockButton.hidden = NO;
    [self.playerVC.contentOverlayView bringSubviewToFront:self.unlockButton];
    [YMAdjustGestureController setEnabled:NO forView:self.playerVC.view];
    self.playerVC.showsPlaybackControls = NO;
}

- (void)unlockTapped {
    self.controlsLocked = NO;
    self.unlockButton.hidden = YES;
    [YMAdjustGestureController setEnabled:YES forView:self.playerVC.view];
    self.playerVC.showsPlaybackControls = YES;
    [self pokeOverlay];
}

// The system player UI does not reliably offer speed/subtitle selection for local
// files, so both live in this menu. Speed persists across queue tracks (and launches).
- (void)rebuildMenu {
    if (!self.menuButton) return;
    __weak typeof(self) weakSelf = self;
    NSMutableArray<UIMenuElement *> *speedActions = [NSMutableArray array];
    for (NSNumber *rateNumber in @[@0.5, @0.75, @1.0, @1.25, @1.5, @1.75, @2.0]) {
        float rate = rateNumber.floatValue;
        NSString *title = [NSString stringWithFormat:@"%@×",
            rate == 1.0f ? @"1" : [NSString stringWithFormat:@"%g", rate]];
        UIAction *action = [UIAction actionWithTitle:title image:nil identifier:nil handler:^(__unused UIAction *action) {
            [weakSelf setPlaybackRate:rate];
            [weakSelf pokeOverlay];
        }];
        action.state = fabsf(self.playbackRate - rate) < 0.01f ? UIMenuElementStateOn : UIMenuElementStateOff;
        [speedActions addObject:action];
    }
    UIMenu *speedMenu = [UIMenu menuWithTitle:[YMLibraryHelpers localizedText:@"LIBRARY_PLAYER_SPEED" fallback:@"Playback speed"]
                                        image:[UIImage systemImageNamed:@"speedometer"]
                                   identifier:nil
                                      options:0
                                     children:speedActions];

    NSMutableArray<UIMenuElement *> *subtitleActions = [NSMutableArray array];
    AVPlayerItem *item = self.player.currentItem;
    AVMediaSelectionGroup *group = item ? [self legibleGroupForItem:item] : nil;
    // Sidecar dual captions sit above the native tracks: picking a native
    // track (or Off) turns the overlay off, picking Dual turns it back on.
    BOOL hasSidecar = self.sidecarOriginalTrack != nil || self.sidecarTranslationTrack != nil;
    BOOL overlayOn = hasSidecar && self.sidecarOverlayEnabled;
    if (hasSidecar) {
        UIAction *dualAction = [UIAction actionWithTitle:[YMLibraryHelpers localizedText:@"LIBRARY_PLAYER_DUAL_CAPTIONS" fallback:@"Dual captions"]
                                                   image:nil identifier:nil handler:^(__unused UIAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf.sidecarOverlayEnabled = !strongSelf.sidecarOverlayEnabled;
            [strongSelf pokeOverlay];
        }];
        dualAction.state = overlayOn ? UIMenuElementStateOn : UIMenuElementStateOff;
        [subtitleActions addObject:dualAction];
    }
    if (group.options.count > 0) {
        AVMediaSelectionOption *selected = [item.currentMediaSelection selectedMediaOptionInMediaSelectionGroup:group];
        UIAction *offAction = [UIAction actionWithTitle:[YMLibraryHelpers localizedText:@"LIBRARY_PLAYER_SUBTITLES_OFF" fallback:@"Off"]
                                                  image:nil identifier:nil handler:^(__unused UIAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf.subtitlePreference = @"";
            strongSelf.sidecarOverlayEnabled = NO;
            [strongSelf.player.currentItem selectMediaOption:nil
                                       inMediaSelectionGroup:[strongSelf legibleGroupForItem:strongSelf.player.currentItem]];
            [strongSelf rebuildMenu];
            [strongSelf pokeOverlay];
        }];
        offAction.state = !overlayOn && selected == nil ? UIMenuElementStateOn : UIMenuElementStateOff;
        [subtitleActions addObject:offAction];
        for (AVMediaSelectionOption *option in group.options) {
            UIAction *action = [UIAction actionWithTitle:option.displayName ?: @""
                                                   image:nil identifier:nil handler:^(__unused UIAction *action) {
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                strongSelf.subtitlePreference = option.locale.languageCode ?: option.displayName;
                strongSelf.sidecarOverlayEnabled = NO;
                [strongSelf.player.currentItem selectMediaOption:option
                                           inMediaSelectionGroup:[strongSelf legibleGroupForItem:strongSelf.player.currentItem]];
                [strongSelf rebuildMenu];
                [strongSelf pokeOverlay];
            }];
            action.state = !overlayOn && option == selected ? UIMenuElementStateOn : UIMenuElementStateOff;
            [subtitleActions addObject:action];
        }
    } else if (!hasSidecar) {
        UIAction *noneAction = [UIAction actionWithTitle:[YMLibraryHelpers localizedText:@"LIBRARY_PLAYER_NO_SUBTITLES" fallback:@"No subtitles"]
                                                   image:nil identifier:nil handler:^(__unused UIAction *action) {}];
        noneAction.attributes = UIMenuElementAttributesDisabled;
        [subtitleActions addObject:noneAction];
    }
    UIMenu *subtitleMenu = [UIMenu menuWithTitle:[YMLibraryHelpers localizedText:@"LIBRARY_PLAYER_SUBTITLES" fallback:@"Subtitles"]
                                           image:[UIImage systemImageNamed:@"captions.bubble"]
                                      identifier:nil
                                         options:0
                                        children:subtitleActions];
    NSArray<NSString *> *aspectTitles = @[LOC(@"PLAYER_ASPECT_FIT"), LOC(@"PLAYER_ASPECT_FILL"), LOC(@"PLAYER_ASPECT_STRETCH")];
    NSMutableArray<UIMenuElement *> *aspectActions = [NSMutableArray array];
    [aspectTitles enumerateObjectsUsingBlock:^(NSString *title, NSUInteger i, __unused BOOL *stop) {
        UIAction *action = [UIAction actionWithTitle:title image:nil identifier:nil
            handler:^(__unused UIAction *a) {
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                strongSelf.aspectMode = (NSInteger)i;
                strongSelf.playerVC.videoGravity = i == 1 ? AVLayerVideoGravityResizeAspectFill
                    : i == 2 ? AVLayerVideoGravityResize : AVLayerVideoGravityResizeAspect;
                [strongSelf rebuildMenu];
                [strongSelf pokeOverlay];
            }];
        action.state = self.aspectMode == (NSInteger)i ? UIMenuElementStateOn : UIMenuElementStateOff;
        [aspectActions addObject:action];
    }];
    UIMenu *aspectMenu = [UIMenu menuWithTitle:LOC(@"PLAYER_ASPECT")
                                         image:[UIImage systemImageNamed:@"aspectratio"]
                                    identifier:nil options:0 children:aspectActions];
    NSMutableArray<UIMenuElement *> *sleepActions = [NSMutableArray array];
    for (NSNumber *minutes in @[@0, @15, @30, @45, @60, @-1]) {
        NSString *title = minutes.integerValue == 0 ? LOC(@"PLAYER_SLEEP_OFF")
            : minutes.integerValue == -1 ? LOC(@"PLAYER_SLEEP_END")
            : [NSString stringWithFormat:LOC(@"PLAYER_SLEEP_MINUTES_FMT"), (long)minutes.integerValue];
        UIAction *action = [UIAction actionWithTitle:title image:nil identifier:nil
            handler:^(__unused UIAction *a) { [weakSelf setSleepMinutes:minutes.integerValue]; }];
        action.state = self.sleepMinutes == minutes.integerValue ? UIMenuElementStateOn : UIMenuElementStateOff;
        [sleepActions addObject:action];
    }
    UIMenu *sleepMenu = [UIMenu menuWithTitle:LOC(@"PLAYER_SLEEP_TIMER")
                                        image:[UIImage systemImageNamed:@"moon"]
                                   identifier:nil options:0 children:sleepActions];
    UIAction *shareAction = [UIAction actionWithTitle:LOC(@"PLAYER_SHARE_FILE")
        image:[UIImage systemImageNamed:@"square.and.arrow.up"] identifier:nil
        handler:^(__unused UIAction *a) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf.currentRow.path)
                YouModShareItem([NSURL fileURLWithPath:strongSelf.currentRow.path],
                                strongSelf.playerVC, strongSelf.menuButton);
        }];
    UIAction *lockAction = [UIAction actionWithTitle:LOC(@"PLAYER_LOCK_CONTROLS")
        image:[UIImage systemImageNamed:@"lock"] identifier:nil
        handler:^(__unused UIAction *a) { [weakSelf lockTapped]; }];
    self.menuButton.menu = [UIMenu menuWithTitle:@""
        children:@[speedMenu, subtitleMenu, aspectMenu, sleepMenu, shareAction, lockAction]];
}

@end

BOOL YouModLibraryPlayerRemoteActive(void) {
    return [YMLibraryPlayerController sharedController].active || YMVLCPlayerRemoteActive();
}

BOOL YouModLibrarySeekByInterval(CGFloat delta) {
    return [[YMLibraryPlayerController sharedController] seekByInterval:delta]
        || YMVLCSeekByInterval(delta);
}


#pragma mark - Pull-to-refresh control

static const CGFloat ymRefreshTriggerDistance = 56.0;
static const CGFloat ymRefreshHiddenTravel = 72.0; // how far the bubble sits above its resting spot

// Pull-to-refresh bubble for the library grid: a floating circle with an arrow that slides into
// view and rotates as the user drags down past the top, then spins while refreshing. Driven by the
// scroll delegate. Top edge only — rubber-banding at the bottom never triggers a refresh.
@implementation YMLibraryRefreshControl

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor secondarySystemBackgroundColor];
        self.layer.cornerRadius = 22;
        self.layer.shadowColor = [UIColor blackColor].CGColor;
        self.layer.shadowOpacity = 0.15;
        self.layer.shadowRadius = 4;
        self.layer.shadowOffset = CGSizeMake(0, 1);
        self.alpha = 0;

        self.iconView = [UIImageView new];
        self.iconView.image = [YMHelpers symbolImageInCanvas:@"arrow.down" canvasSize:24 pointSize:18 weight:UIImageSymbolWeightMedium];
        self.iconView.tintColor = [UIColor secondaryLabelColor];
        self.iconView.contentMode = UIViewContentModeCenter;
        self.iconView.translatesAutoresizingMaskIntoConstraints = NO;
        [self addSubview:self.iconView];

        [NSLayoutConstraint activateConstraints:@[
            [self.iconView.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [self.iconView.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [self.iconView.widthAnchor constraintEqualToConstant:24],
            [self.iconView.heightAnchor constraintEqualToConstant:24],
        ]];
    }
    return self;
}

// How far the user has dragged past the top edge (clamped so bottom rubber-banding reads as zero).
- (CGFloat)pullDistanceInScrollView:(UIScrollView *)scrollView {
    CGFloat topPull = -(scrollView.contentOffset.y + scrollView.adjustedContentInset.top);
    return MAX(topPull, 0);
}

- (void)draggingBeganInScrollView:(UIScrollView *)scrollView {
    self.pullArmed = NO;
}

- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    if (self.isRefreshing) return;
    CGFloat pull = [self pullDistanceInScrollView:scrollView];
    // Latch the gesture the moment the pull crosses the trigger distance (with a tick), so easing
    // the finger back slightly before lifting can't cancel it the way a release-only check did.
    if (!self.pullArmed && scrollView.isDragging && pull >= ymRefreshTriggerDistance) {
        self.pullArmed = YES;
        UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [feedback impactOccurred];
    }
    CGFloat progress = MIN(MAX(pull / ymRefreshTriggerDistance, 0), 1);
    // The bubble slides down into view and the arrow flips from down to up across the pull.
    self.transform = CGAffineTransformMakeTranslation(0, -ymRefreshHiddenTravel * (1 - progress));
    self.alpha = progress;
    self.iconView.transform = CGAffineTransformMakeRotation(progress * (CGFloat)M_PI);
}

// Called on finger-up: refresh when the pull crossed the trigger distance during this drag and the
// finger is still pulled down at release (rolling all the way back counts as a cancel).
- (void)draggingEndedInScrollView:(UIScrollView *)scrollView {
    if (self.isRefreshing) return;
    if (self.pullArmed && [self pullDistanceInScrollView:scrollView] >= ymRefreshTriggerDistance * 0.5) {
        [self beginRefreshing];
    }
    self.pullArmed = NO;
}

- (void)beginRefreshing {
    if (self.isRefreshing) return;
    self.refreshing = YES;

    // Park the bubble fully in view and spin the arrow; the scroll position stays put.
    self.transform = CGAffineTransformIdentity;
    self.alpha = 1.0;
    CABasicAnimation *spin = [CABasicAnimation animationWithKeyPath:@"transform.rotation"];
    spin.toValue = @((CGFloat)M_PI * 2.0);
    spin.duration = 0.8;
    spin.repeatCount = HUGE_VALF;
    [self.iconView.layer addAnimation:spin forKey:@"ymLibraryRefreshSpin"];

    if (self.onRefresh) self.onRefresh();
}

- (void)endRefreshing {
    if (!self.isRefreshing) return;
    self.refreshing = NO;
    [self.iconView.layer removeAnimationForKey:@"ymLibraryRefreshSpin"];
    self.iconView.transform = CGAffineTransformIdentity;
    [UIView animateWithDuration:0.3 animations:^{
        self.alpha = 0.0;
        self.transform = CGAffineTransformMakeTranslation(0, -ymRefreshHiddenTravel);
    }];
}

@end

#pragma mark - Onboarding (shown once, on first library open)

static NSString * const kYouModOnboardingShownKey = @"YouModOnboardingShownV1";

// One dismissible card: where settings/downloads are, dual captions, and the
// background-download notification permission (only requested from here, with
// the explanation above the button, and only while iOS has not asked yet).
@interface YMOnboardingViewController : UIViewController
@property (nonatomic, assign) BOOL needsNotificationPermission;
@end

@implementation YMOnboardingViewController

- (UIView *)rowWithIcon:(NSString *)icon text:(NSString *)text {
    UIImageView *iconView = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:icon]];
    iconView.tintColor = [YMHelpers accentColor];
    iconView.contentMode = UIViewContentModeScaleAspectFit;
    [iconView setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [NSLayoutConstraint activateConstraints:@[
        [iconView.widthAnchor constraintEqualToConstant:28],
        [iconView.heightAnchor constraintEqualToConstant:28],
    ]];
    UILabel *label = [UILabel new];
    label.text = text;
    label.font = [UIFont systemFontOfSize:15];
    label.textColor = [UIColor labelColor];
    label.numberOfLines = 0;
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[iconView, label]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 14;
    row.alignment = UIStackViewAlignmentTop;
    return row;
}

- (UIButton *)buttonWithTitle:(NSString *)title filled:(BOOL)filled action:(SEL)action {
    UIButtonConfiguration *config = filled ? [UIButtonConfiguration filledButtonConfiguration]
                                           : [UIButtonConfiguration tintedButtonConfiguration];
    config.title = title;
    config.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    config.contentInsets = NSDirectionalEdgeInsetsMake(12, 20, 12, 20);
    if (filled) config.baseBackgroundColor = [YMHelpers accentColor];
    else config.baseForegroundColor = [YMHelpers accentColor];
    UIButton *button = [UIButton buttonWithConfiguration:config primaryAction:nil];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [YMLibraryStyle youTubeBackgroundColor];

    UILabel *title = [UILabel new];
    title.text = [YMLibraryHelpers localizedText:@"ONBOARDING_TITLE" fallback:@"Welcome to YouMod"];
    title.font = [UIFont systemFontOfSize:24 weight:UIFontWeightBold];
    title.textColor = [UIColor labelColor];
    title.numberOfLines = 0;

    NSMutableArray<UIView *> *rows = [NSMutableArray arrayWithObject:title];
    [rows addObject:[self rowWithIcon:@"gearshape"
        text:[YMLibraryHelpers localizedText:@"ONBOARDING_SETTINGS"
            fallback:@"YouMod settings: the gear button on this tab, or the YouMod section in YouTube settings."]]];
    [rows addObject:[self rowWithIcon:@"arrow.down.circle"
        text:[YMLibraryHelpers localizedText:@"ONBOARDING_DOWNLOADS"
            fallback:@"Downloads live on this tab. To download, open a video and tap the download button in the player. Long-press or swipe a download for more actions."]]];
    [rows addObject:[self rowWithIcon:@"captions.bubble"
        text:[YMLibraryHelpers localizedText:@"ONBOARDING_DUAL_CAPTIONS"
            fallback:@"Dual captions (original + translation): turn them on in YouMod settings under Player, or from the captions button menu in the player."]]];
    [rows addObject:[self rowWithIcon:@"bell"
        text:[YMLibraryHelpers localizedText:@"ONBOARDING_NOTIFICATIONS"
            fallback:@"Downloads keep going in the background. Allow notifications and YouMod will tell you when they finish."]]];

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:rows];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 20;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    UIScrollView *scroll = [UIScrollView new];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:stack];
    [self.view addSubview:scroll];

    NSMutableArray<UIView *> *buttons = [NSMutableArray array];
    if (self.needsNotificationPermission) {
        [buttons addObject:[self buttonWithTitle:[YMLibraryHelpers localizedText:@"ONBOARDING_ENABLE_NOTIFICATIONS" fallback:@"Enable notifications"]
                                          filled:NO action:@selector(enableNotificationsTapped)]];
    }
    [buttons addObject:[self buttonWithTitle:[YMLibraryHelpers localizedText:@"ONBOARDING_GOT_IT" fallback:@"Got it"]
                                      filled:YES action:@selector(gotItTapped)]];
    UIStackView *buttonStack = [[UIStackView alloc] initWithArrangedSubviews:buttons];
    buttonStack.axis = UILayoutConstraintAxisVertical;
    buttonStack.spacing = 10;
    buttonStack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:buttonStack];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:safe.topAnchor constant:12],
        [scroll.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:buttonStack.topAnchor constant:-12],
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:16],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-16],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor constant:24],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor constant:-24],
        [stack.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-48],
        [buttonStack.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:24],
        [buttonStack.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-24],
        [buttonStack.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-16],
    ]];
}

- (void)markShownAndDismiss {
    [[NSUserDefaults standardUserDefaults] setBool:YES forKey:kYouModOnboardingShownKey];
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)gotItTapped {
    [self markShownAndDismiss];
}

- (void)enableNotificationsTapped {
    // The only place the permission is requested: after the explanation above,
    // and after this card has dismissed so the system prompt presents cleanly.
    [[NSUserDefaults standardUserDefaults] setBool:YES forKey:kYouModOnboardingShownKey];
    [self dismissViewControllerAnimated:YES completion:^{
        [[UNUserNotificationCenter currentNotificationCenter]
            requestAuthorizationWithOptions:UNAuthorizationOptionAlert | UNAuthorizationOptionSound
                          completionHandler:^(__unused BOOL granted, __unused NSError *error) {}];
    }];
}

// Swipe-down dismissal also closes it forever.
- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    if (self.isBeingDismissed)
        [[NSUserDefaults standardUserDefaults] setBool:YES forKey:kYouModOnboardingShownKey];
}

@end

#pragma mark - Library view controller

@implementation YMLibraryViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = LOC(@"DOWNLOAD_LIBRARY_TAB");
    self.view.backgroundColor = [YMLibraryStyle youTubeBackgroundColor];
    self.allRows = [NSMutableArray array];
    self.rows = [NSMutableArray array];
    NSArray *types = [YMLibraryHelpers types];
    NSArray *sorts = @[@"Newest", @"Oldest", @"Largest", @"Smallest", @"A-Z", @"Z-A"];
    NSString *savedType = [[NSUserDefaults standardUserDefaults] stringForKey:@"YouModDownloadLibrarySelectedType"];
    NSString *savedSort = [[NSUserDefaults standardUserDefaults] stringForKey:@"YouModDownloadLibrarySelectedSort"];
    // Never restore the protected category from preferences without a fresh auth.
    self.selectedType = ([types containsObject:savedType] && ![savedType isEqualToString:kYMLibraryTypePrivate]) ? savedType : kYMLibraryTypeAll;
    self.selectedSort = [sorts containsObject:savedSort] ? savedSort : @"Newest";
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(libraryDidEnterBackground) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(downloadQueueChanged) name:YMDownloadQueueChangedNotification object:nil];
    self.downloadRowViews = [NSMutableDictionary dictionary];
    self.downloadPrevStates = [NSMutableDictionary dictionary];
    self.downloadThumbCache = [NSMutableDictionary dictionary];

    // Keep the large header clear; the type selector below gets its own rounded glass pill.
    UIView *topBar = [UIView new];
    topBar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:topBar];

    UIView *topBarSeparator = [UIView new];
    topBarSeparator.backgroundColor = [UIColor separatorColor];
    topBarSeparator.translatesAutoresizingMaskIntoConstraints = NO;
    [topBar addSubview:topBarSeparator];

    _searchBar = [UISearchBar new];
    _searchBar.delegate = self;
    _searchBar.placeholder = LOC(@"SEARCH");
    _searchBar.searchBarStyle = UISearchBarStyleMinimal;
    _searchBar.backgroundImage = [[UIImage alloc] init];
    _searchBar.tintColor = [YMHelpers accentColor];
    _searchBar.translatesAutoresizingMaskIntoConstraints = NO;

    _sortButton = [%c(YTQTMButton) iconButton];
    [_sortButton setImage:[UIImage systemImageNamed:@"arrow.up.arrow.down"] forState:UIControlStateNormal];
    _sortButton.tintColor = [UIColor labelColor];
    _sortButton.translatesAutoresizingMaskIntoConstraints = NO;
    [_sortButton addTarget:self action:@selector(updateSortMenu) forControlEvents:UIControlEventTouchUpInside];
    [_sortButton addTarget:self action:@selector(updateSortButtonAccessibilityLabel) forControlEvents:UIControlEventTouchUpInside];
    if (!YMHostBundleSupportsLiquidGlass()) [_sortButton enableNewTouchFeedback];
    else {
        @try {
            _sortButton.disableTouchResponse = YES;
        } @catch (id ex) {}
    }

    _selectButton = [%c(YTQTMButton) iconButton];
    [_selectButton setImage:[[YMIconProvider tabIcon:@"check_all" selected:NO] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate] forState:UIControlStateNormal];
    _selectButton.tintColor = [UIColor labelColor];
    _selectButton.translatesAutoresizingMaskIntoConstraints = NO;
    [_selectButton addTarget:self action:@selector(selectButtonTapped) forControlEvents:UIControlEventTouchUpInside];
    if (!YMHostBundleSupportsLiquidGlass()) [_selectButton enableNewTouchFeedback];
    else {
        @try {
            _selectButton.disableTouchResponse = YES;
        } @catch (id ex) {}
    }

    _settingsButton = [%c(YTQTMButton) iconButton];
    [_settingsButton setImage:[YMHelpers ytIconImage:44 useCustomColor:NO customColor:nil] forState:UIControlStateNormal];
    _settingsButton.tintColor = [UIColor labelColor];
    _settingsButton.translatesAutoresizingMaskIntoConstraints = NO;
    [_settingsButton addTarget:self action:@selector(openSettingsTapped) forControlEvents:UIControlEventTouchUpInside];
    if (!YMHostBundleSupportsLiquidGlass()) [_settingsButton enableNewTouchFeedback];
    else {
        @try {
            _settingsButton.disableTouchResponse = YES;
        } @catch (id ex) {}
    }

    _selectionExitButton = [%c(YTQTMButton) iconButton];
    [_selectionExitButton setImage:[UIImage systemImageNamed:@"xmark"] forState:UIControlStateNormal];
    _selectionExitButton.tintColor = [UIColor labelColor];
    _selectionExitButton.hidden = YES;
    _selectionExitButton.translatesAutoresizingMaskIntoConstraints = NO;
    _selectionExitButton.accessibilityLabel = LOC(@"DONE");
    [_selectionExitButton addTarget:self action:@selector(exitSelectionMode) forControlEvents:UIControlEventTouchUpInside];
    if (!YMHostBundleSupportsLiquidGlass()) [_selectionExitButton enableNewTouchFeedback];
    else {
        @try {
            _selectionExitButton.disableTouchResponse = YES;
        } @catch (id ex) {}
    }

    _moreMenuButton = [%c(YTQTMButton) iconButton];
    [_moreMenuButton setImage:[YMHelpers symbolImageInCanvas:@"ellipsis" canvasSize:24 pointSize:22 weight:UIImageSymbolWeightMedium] forState:UIControlStateNormal];
    _moreMenuButton.tintColor = [UIColor labelColor];
    _moreMenuButton.hidden = YES;
    _moreMenuButton.translatesAutoresizingMaskIntoConstraints = NO;
    [_moreMenuButton addTarget:self action:@selector(showBulkActionsSheet) forControlEvents:UIControlEventTouchUpInside];
    if (!YMHostBundleSupportsLiquidGlass()) [_moreMenuButton enableNewTouchFeedback];
    else {
        @try {
            _moreMenuButton.disableTouchResponse = YES;
        } @catch (id ex) {}
    }

    _queueButton = [%c(YTQTMButton) iconButton];
    [_queueButton setImage:[YMHelpers symbolImageInCanvas:@"list.bullet" canvasSize:24 pointSize:17 weight:UIImageSymbolWeightSemibold] forState:UIControlStateNormal];
    _queueButton.tintColor = [UIColor labelColor];
    _queueButton.accessibilityLabel = LOC(@"DOWNLOAD_QUEUE");
    _queueButton.translatesAutoresizingMaskIntoConstraints = NO;
    [_queueButton addTarget:self action:@selector(openQueueTapped) forControlEvents:UIControlEventTouchUpInside];
    if (!YMHostBundleSupportsLiquidGlass()) [_queueButton enableNewTouchFeedback];
    else {
        @try {
            _queueButton.disableTouchResponse = YES;
        } @catch (id ex) {}
    }

    _bookmarksButton = [%c(YTQTMButton) iconButton];
    [_bookmarksButton setImage:[YMHelpers symbolImageInCanvas:@"bookmark.fill" canvasSize:24 pointSize:17 weight:UIImageSymbolWeightSemibold] forState:UIControlStateNormal];
    _bookmarksButton.tintColor = [UIColor labelColor];
    _bookmarksButton.accessibilityLabel = [YMLibraryHelpers localizedText:@"BOOKMARKS" fallback:@"Bookmarks"];
    _bookmarksButton.translatesAutoresizingMaskIntoConstraints = NO;
    [_bookmarksButton addTarget:self action:@selector(openBookmarksTapped) forControlEvents:UIControlEventTouchUpInside];
    if (!YMHostBundleSupportsLiquidGlass()) [_bookmarksButton enableNewTouchFeedback];
    else {
        @try {
            _bookmarksButton.disableTouchResponse = YES;
        } @catch (id ex) {}
    }

    _headerButtonStack = [[UIStackView alloc] initWithArrangedSubviews:@[_bookmarksButton, _queueButton, _sortButton, _selectButton, _moreMenuButton, _selectionExitButton, _settingsButton]];
    _headerButtonStack.axis = UILayoutConstraintAxisHorizontal;
    _headerButtonStack.spacing = 6;
    _headerButtonStack.alignment = UIStackViewAlignmentCenter;
    _headerButtonStack.translatesAutoresizingMaskIntoConstraints = NO;
    if (YMHostBundleSupportsLiquidGlass()) {
        YouModApplyLiquidGlassToView(_headerButtonStack, YES);
        _headerButtonStack.layer.cornerRadius = 20;
        _headerButtonStack.layer.cornerCurve = kCACornerCurveContinuous;
    } else {
        _headerButtonStack.backgroundColor = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *trait) {
            return (trait.userInterfaceStyle == UIUserInterfaceStyleDark) ? [UIColor secondarySystemBackgroundColor] : [UIColor systemGray5Color];
        }];
        _headerButtonStack.layer.cornerRadius = 20;
        _headerButtonStack.layer.cornerCurve = kCACornerCurveContinuous;
        _headerButtonStack.layer.masksToBounds = YES;
    }
    [topBar addSubview:_searchBar];
    [topBar addSubview:_headerButtonStack];

    _typeGlassView = [UIView new];
    _typeGlassView.translatesAutoresizingMaskIntoConstraints = NO;
    // Fixed 42pt pill: pin the radius now since the helper's height/2 only
    // resolves after the first layout pass (matches the subheader clip curve).
    YouModApplyLiquidGlassToView(_typeGlassView, YES);
    _typeGlassView.layer.cornerRadius = 18;
    _typeGlassView.layer.cornerCurve = kCACornerCurveContinuous;
    [topBar addSubview:_typeGlassView];
    _typeGlassLeadingConstraint = [_typeGlassView.leadingAnchor constraintEqualToAnchor:topBar.leadingAnchor constant:14];
    _typeGlassTrailingConstraint = [_typeGlassView.trailingAnchor constraintEqualToAnchor:topBar.trailingAnchor constant:-14];

    _typeScrollView = [UIScrollView new];
    _typeScrollView.showsHorizontalScrollIndicator = NO;
    _typeScrollView.translatesAutoresizingMaskIntoConstraints = NO;
    // Clip the regular scroll-view subheader to a continuous curve, independent of its glass backdrop.
    _typeScrollView.layer.cornerRadius = 18;
    _typeScrollView.layer.cornerCurve = kCACornerCurveContinuous;
    _typeScrollView.clipsToBounds = YES;
    _typeScrollView.panGestureRecognizer.enabled = NO;
    _typeScrollLeadingConstraint = [_typeScrollView.leadingAnchor constraintEqualToAnchor:topBar.leadingAnchor constant:16];
    _typeScrollTrailingConstraint = [_typeScrollView.trailingAnchor constraintEqualToAnchor:topBar.trailingAnchor constant:-16];
    _typeStackView = [[UIStackView alloc] initWithFrame:CGRectZero];
    _typeStackView.axis = UILayoutConstraintAxisHorizontal;
    _typeStackView.spacing = 0;
    _typeStackView.alignment = UIStackViewAlignmentFill;
    _typeStackView.translatesAutoresizingMaskIntoConstraints = NO;
    [_typeScrollView addSubview:_typeStackView];
    [topBar addSubview:_typeScrollView];

    _playlistBackButton = [%c(YTQTMButton) iconButton];
    [_playlistBackButton setImage:[UIImage systemImageNamed:@"chevron.left"] forState:UIControlStateNormal];
    _playlistBackButton.tintColor = [UIColor labelColor];
    _playlistBackButton.accessibilityLabel = [YMLibraryHelpers localizedText:@"DOWNLOAD_LIBRARY_TYPE_PLAYLISTS" fallback:@"Back to playlists"];
    _playlistBackButton.translatesAutoresizingMaskIntoConstraints = NO;
    _playlistBackButton.hidden = YES;
    [_playlistBackButton addTarget:self action:@selector(backToPlaylistsTapped) forControlEvents:UIControlEventTouchUpInside];
    if (YMHostBundleSupportsLiquidGlass()) YouModApplyLiquidGlassToView(_playlistBackButton, YES);
    else [_playlistBackButton enableNewTouchFeedback];
    [topBar addSubview:_playlistBackButton];

    // Playlist create/delete actions live in their own glass pill pinned to the trailing end
    // of the type bar, floating above the scrolling chips.
    _playlistActionsView = [UIView new];
    _playlistActionsView.translatesAutoresizingMaskIntoConstraints = NO;
    _playlistActionsView.layer.zPosition = 1;
    _playlistActionsView.hidden = YES;
    // Fixed 36pt pill: pin the radius now since the helper's height/2 only
    // resolves after the first layout pass.
    YouModApplyLiquidGlassToView(_playlistActionsView, YES);
    _playlistActionsView.layer.cornerRadius = 18;
    _playlistActionsView.layer.cornerCurve = kCACornerCurveContinuous;
    [topBar addSubview:_playlistActionsView];

    _addPlaylistButton = [%c(YTQTMButton) iconButton];
    [_addPlaylistButton setImage:[[UIImage systemImageNamed:@"plus"] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate] forState:UIControlStateNormal];
    _addPlaylistButton.tintColor = [UIColor labelColor];
    _addPlaylistButton.accessibilityLabel = [YMLibraryHelpers localizedText:@"DOWNLOAD_LIBRARY_CREATE_PLAYLIST" fallback:@"Create playlist"];
    [_addPlaylistButton addTarget:self action:@selector(createPlaylistTapped) forControlEvents:UIControlEventTouchUpInside];
    _addPlaylistButton.translatesAutoresizingMaskIntoConstraints = NO;
    if (!YMHostBundleSupportsLiquidGlass()) [_addPlaylistButton enableNewTouchFeedback];
    else {
        @try {
            _addPlaylistButton.disableTouchResponse = YES;
        } @catch (id ex) {}
    }

    _deletePlaylistButton = [%c(YTQTMButton) iconButton];
    [_deletePlaylistButton setImage:[[UIImage systemImageNamed:@"trash"] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate] forState:UIControlStateNormal];
    _deletePlaylistButton.tintColor = [UIColor labelColor];
    _deletePlaylistButton.accessibilityLabel = [YMLibraryHelpers localizedText:@"DOWNLOAD_LIBRARY_DELETE_PLAYLIST" fallback:@"Delete playlist"];
    [_deletePlaylistButton addTarget:self action:@selector(deletePlaylistTapped) forControlEvents:UIControlEventTouchUpInside];
    _deletePlaylistButton.translatesAutoresizingMaskIntoConstraints = NO;
    if (!YMHostBundleSupportsLiquidGlass()) [_deletePlaylistButton enableNewTouchFeedback];
    else {
        @try {
            _deletePlaylistButton.disableTouchResponse = YES;
        } @catch (id ex) {}
    }

    UIStackView *playlistActionsStack = [[UIStackView alloc] initWithArrangedSubviews:@[_addPlaylistButton, _deletePlaylistButton]];
    playlistActionsStack.axis = UILayoutConstraintAxisHorizontal;
    playlistActionsStack.spacing = 4;
    playlistActionsStack.alignment = UIStackViewAlignmentCenter;
    playlistActionsStack.layoutMarginsRelativeArrangement = YES;
    playlistActionsStack.directionalLayoutMargins = NSDirectionalEdgeInsetsMake(4, 6, 4, 6);
    playlistActionsStack.translatesAutoresizingMaskIntoConstraints = NO;
    [_playlistActionsView addSubview:playlistActionsStack];

    [self rebuildLibraryControls];

    UILayoutGuide *headerContentGuide = [UILayoutGuide new];
    [topBar addLayoutGuide:headerContentGuide];

    _searchBarTrailingToButtonsConstraint = [_searchBar.trailingAnchor constraintEqualToAnchor:_headerButtonStack.leadingAnchor constant:-6];
    _searchBarTrailingExpandedConstraint = [_searchBar.trailingAnchor constraintEqualToAnchor:headerContentGuide.trailingAnchor constant:-14];

    _collectionView = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:[YMLibraryGridLayout new]];
    _collectionView.dataSource = self;
    _collectionView.delegate = self;
    _collectionView.backgroundColor = [YMLibraryStyle youTubeBackgroundColor];
    _collectionView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    _collectionView.alwaysBounceVertical = YES; // lets the pull-to-refresh gesture work even with few or no items
    // The grid is clipped to the area below the header so scrolling videos never show up
    // behind the search bar or the type selector.
    _collectionView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    _collectionView.contentInset = UIEdgeInsetsZero;
    _collectionView.automaticallyAdjustsScrollIndicatorInsets = NO;
    _collectionView.translatesAutoresizingMaskIntoConstraints = NO;
    [_collectionView registerClass:[YMLibraryVideoCell class] forCellWithReuseIdentifier:@"video"];

    // Active downloads section: pinned above the file grid, height 0 when the
    // queue has nothing queued/running/failed, so the screen is unchanged then.
    _downloadsPanel = [UIView new];
    _downloadsPanel.backgroundColor = [YMLibraryStyle youTubeBackgroundColor];
    _downloadsPanel.clipsToBounds = YES;
    _downloadsPanel.translatesAutoresizingMaskIntoConstraints = NO;
    _downloadsHeaderLabel = [UILabel new];
    _downloadsHeaderLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    _downloadsHeaderLabel.textColor = [UIColor labelColor];
    _downloadsHeaderLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [_downloadsPanel addSubview:_downloadsHeaderLabel];
    _downloadsPauseButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _downloadsPauseButton.tintColor = [UIColor labelColor];
    _downloadsPauseButton.translatesAutoresizingMaskIntoConstraints = NO;
    [_downloadsPauseButton addTarget:self action:@selector(downloadsPauseTapped) forControlEvents:UIControlEventTouchUpInside];
    [_downloadsPanel addSubview:_downloadsPauseButton];
    UIScrollView *downloadsScroll = [UIScrollView new];
    downloadsScroll.showsVerticalScrollIndicator = NO;
    downloadsScroll.translatesAutoresizingMaskIntoConstraints = NO;
    [_downloadsPanel addSubview:downloadsScroll];
    _downloadsStack = [[UIStackView alloc] initWithFrame:CGRectZero];
    _downloadsStack.axis = UILayoutConstraintAxisVertical;
    _downloadsStack.spacing = 0;
    _downloadsStack.translatesAutoresizingMaskIntoConstraints = NO;
    [downloadsScroll addSubview:_downloadsStack];
    _downloadsPanelHeightConstraint = [_downloadsPanel.heightAnchor constraintEqualToConstant:0];
    [NSLayoutConstraint activateConstraints:@[
        [_downloadsHeaderLabel.topAnchor constraintEqualToAnchor:_downloadsPanel.topAnchor constant:10],
        [_downloadsHeaderLabel.leadingAnchor constraintEqualToAnchor:_downloadsPanel.leadingAnchor constant:14],
        [_downloadsPauseButton.centerYAnchor constraintEqualToAnchor:_downloadsHeaderLabel.centerYAnchor],
        [_downloadsPauseButton.trailingAnchor constraintEqualToAnchor:_downloadsPanel.trailingAnchor constant:-14],
        [_downloadsPauseButton.widthAnchor constraintEqualToConstant:32],
        [_downloadsPauseButton.heightAnchor constraintEqualToConstant:32],
        [downloadsScroll.topAnchor constraintEqualToAnchor:_downloadsHeaderLabel.bottomAnchor constant:4],
        [downloadsScroll.leadingAnchor constraintEqualToAnchor:_downloadsPanel.leadingAnchor],
        [downloadsScroll.trailingAnchor constraintEqualToAnchor:_downloadsPanel.trailingAnchor],
        [downloadsScroll.bottomAnchor constraintEqualToAnchor:_downloadsPanel.bottomAnchor],
        [_downloadsStack.topAnchor constraintEqualToAnchor:downloadsScroll.contentLayoutGuide.topAnchor],
        [_downloadsStack.bottomAnchor constraintEqualToAnchor:downloadsScroll.contentLayoutGuide.bottomAnchor],
        [_downloadsStack.leadingAnchor constraintEqualToAnchor:downloadsScroll.contentLayoutGuide.leadingAnchor],
        [_downloadsStack.trailingAnchor constraintEqualToAnchor:downloadsScroll.contentLayoutGuide.trailingAnchor],
        [_downloadsStack.widthAnchor constraintEqualToAnchor:downloadsScroll.frameLayoutGuide.widthAnchor],
        _downloadsPanelHeightConstraint,
    ]];
    [self.view addSubview:_downloadsPanel];

    [self.view addSubview:_collectionView];

    _refreshControl = [YMLibraryRefreshControl new];
    _refreshControl.translatesAutoresizingMaskIntoConstraints = NO;
    // Lives outside the clipped grid, parked just below the header; topBar covers it while it
    // slides down into place.
    [self.view addSubview:_refreshControl];
    [NSLayoutConstraint activateConstraints:@[
        [_refreshControl.topAnchor constraintEqualToAnchor:topBar.bottomAnchor constant:12],
        [_refreshControl.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [_refreshControl.widthAnchor constraintEqualToConstant:44],
        [_refreshControl.heightAnchor constraintEqualToConstant:44],
    ]];
    [self.view bringSubviewToFront:topBar];
    __weak typeof(self) weakSelf = self;
    _refreshControl.onRefresh = ^{
        [weakSelf reloadWithCompletion:^{
            [weakSelf.refreshControl endRefreshing];
        }];
    };

    [NSLayoutConstraint activateConstraints:@[
        [topBar.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [topBar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [topBar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        // Header ends just below the type selector with a small gap (the old
        // fixed 174pt height left a device-dependent empty strip).
        [topBar.bottomAnchor constraintEqualToAnchor:_typeGlassView.bottomAnchor constant:10],

        [topBarSeparator.leadingAnchor constraintEqualToAnchor:topBar.leadingAnchor],
        [topBarSeparator.trailingAnchor constraintEqualToAnchor:topBar.trailingAnchor],
        [topBarSeparator.bottomAnchor constraintEqualToAnchor:topBar.bottomAnchor],
        [topBarSeparator.heightAnchor constraintEqualToConstant:1.0 / UIScreen.mainScreen.scale],

        [headerContentGuide.topAnchor constraintEqualToAnchor:topBar.safeAreaLayoutGuide.topAnchor],
        [headerContentGuide.bottomAnchor constraintEqualToAnchor:topBar.bottomAnchor],
        [headerContentGuide.leadingAnchor constraintEqualToAnchor:topBar.leadingAnchor],
        [headerContentGuide.trailingAnchor constraintEqualToAnchor:topBar.trailingAnchor],

        [_searchBar.leadingAnchor constraintEqualToAnchor:headerContentGuide.leadingAnchor constant:14],
        [_searchBar.centerYAnchor constraintEqualToAnchor:headerContentGuide.topAnchor constant:26],
        _searchBarTrailingToButtonsConstraint,

        [_headerButtonStack.trailingAnchor constraintEqualToAnchor:headerContentGuide.trailingAnchor constant:-14],
        [_headerButtonStack.centerYAnchor constraintEqualToAnchor:headerContentGuide.topAnchor constant:26],
        [_headerButtonStack.heightAnchor constraintEqualToConstant:40],

        [_bookmarksButton.widthAnchor constraintEqualToConstant:40],
        [_bookmarksButton.heightAnchor constraintEqualToConstant:40],
        [_queueButton.widthAnchor constraintEqualToConstant:40],
        [_queueButton.heightAnchor constraintEqualToConstant:40],
        [_sortButton.widthAnchor constraintEqualToConstant:40],
        [_sortButton.heightAnchor constraintEqualToConstant:40],
        [_selectButton.widthAnchor constraintEqualToConstant:40],
        [_selectButton.heightAnchor constraintEqualToConstant:40],
        [_selectionExitButton.widthAnchor constraintEqualToConstant:40],
        [_selectionExitButton.heightAnchor constraintEqualToConstant:40],
        [_moreMenuButton.widthAnchor constraintEqualToConstant:40],
        [_moreMenuButton.heightAnchor constraintEqualToConstant:40],
        [_settingsButton.widthAnchor constraintEqualToConstant:40],
        [_settingsButton.heightAnchor constraintEqualToConstant:40],

        [_typeGlassView.topAnchor constraintEqualToAnchor:headerContentGuide.topAnchor constant:58],
        _typeGlassLeadingConstraint,
        _typeGlassTrailingConstraint,
        [_typeGlassView.heightAnchor constraintEqualToConstant:36],

        [_typeScrollView.topAnchor constraintEqualToAnchor:headerContentGuide.topAnchor constant:58],
        _typeScrollLeadingConstraint,
        _typeScrollTrailingConstraint,
        [_typeScrollView.heightAnchor constraintEqualToConstant:36],
        [_typeStackView.topAnchor constraintEqualToAnchor:_typeScrollView.contentLayoutGuide.topAnchor],
        [_typeStackView.bottomAnchor constraintEqualToAnchor:_typeScrollView.contentLayoutGuide.bottomAnchor],
        [_typeStackView.leadingAnchor constraintEqualToAnchor:_typeScrollView.contentLayoutGuide.leadingAnchor],
        [_typeStackView.trailingAnchor constraintEqualToAnchor:_typeScrollView.contentLayoutGuide.trailingAnchor],
        [_typeStackView.heightAnchor constraintEqualToAnchor:_typeScrollView.frameLayoutGuide.heightAnchor],

        [_playlistBackButton.leadingAnchor constraintEqualToAnchor:topBar.leadingAnchor constant:14],
        [_playlistBackButton.centerYAnchor constraintEqualToAnchor:_typeScrollView.centerYAnchor],
        [_playlistBackButton.widthAnchor constraintEqualToConstant:36],
        [_playlistBackButton.heightAnchor constraintEqualToConstant:36],

        [_playlistActionsView.trailingAnchor constraintEqualToAnchor:topBar.trailingAnchor constant:-14],
        [_playlistActionsView.centerYAnchor constraintEqualToAnchor:_typeScrollView.centerYAnchor],
        [_playlistActionsView.heightAnchor constraintEqualToConstant:36],

        [playlistActionsStack.topAnchor constraintEqualToAnchor:_playlistActionsView.topAnchor],
        [playlistActionsStack.bottomAnchor constraintEqualToAnchor:_playlistActionsView.bottomAnchor],
        [playlistActionsStack.leadingAnchor constraintEqualToAnchor:_playlistActionsView.leadingAnchor],
        [playlistActionsStack.trailingAnchor constraintEqualToAnchor:_playlistActionsView.trailingAnchor],

        [_addPlaylistButton.widthAnchor constraintEqualToConstant:28],
        [_addPlaylistButton.heightAnchor constraintEqualToConstant:28],
        [_deletePlaylistButton.widthAnchor constraintEqualToConstant:28],
        [_deletePlaylistButton.heightAnchor constraintEqualToConstant:28],

        [_downloadsPanel.topAnchor constraintEqualToAnchor:topBar.bottomAnchor],
        [_downloadsPanel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_downloadsPanel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_collectionView.topAnchor constraintEqualToAnchor:_downloadsPanel.bottomAnchor],
        [_collectionView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [_collectionView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_collectionView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
    ]];

    // Empty state: icon + title + explanation + one call to action, filled in
    // per tab/search by -updateEmptyState. Hidden whenever rows or the active
    // downloads panel are on screen.
    _emptyLabel = [UILabel new];
    _emptyLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    _emptyLabel.textColor = [UIColor labelColor];
    _emptyLabel.textAlignment = NSTextAlignmentCenter;
    _emptyLabel.numberOfLines = 0;
    _emptyLabel.hidden = YES;
    _emptyLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_emptyLabel];

    _emptyDetailLabel = [UILabel new];
    _emptyDetailLabel.font = [UIFont systemFontOfSize:14];
    _emptyDetailLabel.textColor = [UIColor secondaryLabelColor];
    _emptyDetailLabel.textAlignment = NSTextAlignmentCenter;
    _emptyDetailLabel.numberOfLines = 0;
    _emptyDetailLabel.hidden = YES;
    _emptyDetailLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_emptyDetailLabel];

    UIButtonConfiguration *emptyButtonConfig = [UIButtonConfiguration filledButtonConfiguration];
    emptyButtonConfig.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    emptyButtonConfig.baseBackgroundColor = [YMHelpers accentColor];
    emptyButtonConfig.contentInsets = NSDirectionalEdgeInsetsMake(10, 20, 10, 20);
    _emptyActionButton = [UIButton buttonWithConfiguration:emptyButtonConfig primaryAction:nil];
    _emptyActionButton.hidden = YES;
    _emptyActionButton.translatesAutoresizingMaskIntoConstraints = NO;
    [_emptyActionButton addTarget:self action:@selector(emptyActionTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_emptyActionButton];

    _emptyIconView = [UIImageView new];
    _emptyIconView.tintColor = [UIColor secondaryLabelColor];
    _emptyIconView.contentMode = UIViewContentModeScaleAspectFit;
    _emptyIconView.hidden = YES;
    _emptyIconView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_emptyIconView];
    [NSLayoutConstraint activateConstraints:@[
        [_emptyLabel.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [_emptyLabel.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor constant:-30],
        [_emptyLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.view.leadingAnchor constant:24],
        [_emptyLabel.trailingAnchor constraintLessThanOrEqualToAnchor:self.view.trailingAnchor constant:-24],
        [_emptyIconView.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [_emptyIconView.bottomAnchor constraintEqualToAnchor:_emptyLabel.topAnchor constant:-12],
        [_emptyIconView.widthAnchor constraintEqualToConstant:56],
        [_emptyIconView.heightAnchor constraintEqualToConstant:56],
        [_emptyDetailLabel.topAnchor constraintEqualToAnchor:_emptyLabel.bottomAnchor constant:8],
        [_emptyDetailLabel.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [_emptyDetailLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.view.leadingAnchor constant:32],
        [_emptyDetailLabel.trailingAnchor constraintLessThanOrEqualToAnchor:self.view.trailingAnchor constant:-32],
        [_emptyDetailLabel.widthAnchor constraintLessThanOrEqualToConstant:420],
        [_emptyActionButton.topAnchor constraintEqualToAnchor:_emptyDetailLabel.bottomAnchor constant:16],
        [_emptyActionButton.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
    ]];

    [self updateSearchBarTheme];
    [self reload];
    [self updateDownloadsPanel];
}

- (NSString *)displayTitleForType:(NSString *)type {
    NSDictionary *labels = @{
        kYMLibraryTypeAll: @[@"DOWNLOAD_LIBRARY_TYPE_ALL", @"All"],
        kYMLibraryTypeVideos: @[@"DOWNLOAD_LIBRARY_TYPE_VIDEOS", @"Videos"],
        kYMLibraryTypeShorts: @[@"DOWNLOAD_LIBRARY_TYPE_SHORTS", @"Shorts"],
        kYMLibraryTypeAudio: @[@"DOWNLOAD_LIBRARY_TYPE_AUDIO", @"Audio"],
        kYMLibraryTypePlaylists: @[@"DOWNLOAD_LIBRARY_TYPE_PLAYLISTS", @"Playlists"],
        kYMLibraryTypePrivate: @[@"DOWNLOAD_LIBRARY_TYPE_PRIVATE", @"Private"],
    };
    NSArray *entry = labels[type];
    return entry ? [YMLibraryHelpers localizedText:entry[0] fallback:entry[1]] : type;
}

- (NSString *)displayTitleForSort:(NSString *)sort isSelected:(BOOL)selected {
    NSDictionary *labels = @{
        @"Newest": @[@"DOWNLOAD_LIBRARY_SORT_NEWEST", @"Newest"],
        @"Oldest": @[@"DOWNLOAD_LIBRARY_SORT_OLDEST", @"Oldest"],
        @"Largest": @[@"DOWNLOAD_LIBRARY_SORT_LARGEST", @"Largest"],
        @"Smallest": @[@"DOWNLOAD_LIBRARY_SORT_SMALLEST", @"Smallest"],
        @"A-Z": @[@"DOWNLOAD_LIBRARY_SORT_AZ", @"A-Z"],
        @"Z-A": @[@"DOWNLOAD_LIBRARY_SORT_ZA", @"Z-A"],
    };
    NSArray *entry = labels[sort];
    NSString *title = entry ? [YMLibraryHelpers localizedText:entry[0] fallback:entry[1]] : sort;
    // "<checkmark>  <text>" marks the selected option.
    return selected ? [@"\u2713 " stringByAppendingString:title] : title;
}

- (void)updateSortButtonAccessibilityLabel {
    NSString *selectedTitle = [self displayTitleForSort:self.selectedSort ?: @"Newest" isSelected:NO];
    _sortButton.accessibilityLabel = [NSString stringWithFormat:@"Sort by %@", selectedTitle];
}

- (void)updateSortMenu {
    NSArray<NSString *> *sorts = @[@"Newest", @"Oldest", @"Largest", @"Smallest", @"A-Z", @"Z-A"];
    id parentResponder = self.hostParentResponder ?: self;
    YTDefaultSheetController *sheet = [%c(YTDefaultSheetController) sheetControllerWithParentResponder:parentResponder];
    [sheet addHeaderWithTitle:[YMLibraryHelpers localizedText:@"DOWNLOAD_LIBRARY_SORT_TITLE" fallback:@"Sort videos by"] subtitle:YMDownloadStorageSummary()];

    __weak typeof(self) weakSelf = self;
    [sorts enumerateObjectsUsingBlock:^(NSString *sort, NSUInteger idx, BOOL *stop) {
        BOOL selected = [sort isEqualToString:self.selectedSort];
        YTActionSheetAction *action = [%c(YTActionSheetAction) actionWithTitle:[self displayTitleForSort:sort isSelected:selected]
                                                                         style:0
                                                                       handler:^(__unused YTActionSheetAction *selectedAction) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf.selectedSort = sort;
            [[NSUserDefaults standardUserDefaults] setObject:sort forKey:@"YouModDownloadLibrarySelectedSort"];
            [strongSelf updateSortButtonAccessibilityLabel];
            [strongSelf applyFiltersAndSort];
        }];
        [sheet addAction:action];
    }];
    [sheet presentFromView:self.sortButton animated:YES completion:nil];
}

- (void)rebuildLibraryControls {
    [self.typeStackView.arrangedSubviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
    NSArray *types = [YMLibraryHelpers types];
    [types enumerateObjectsUsingBlock:^(NSString *type, NSUInteger idx, BOOL *stop) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        button.tag = (NSInteger)idx;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        button.contentEdgeInsets = UIEdgeInsetsMake(5, 14, 5, 14);
#pragma clang diagnostic pop
        button.titleLabel.font = [UIFont systemFontOfSize:15 weight:[self.selectedType isEqualToString:type] ? UIFontWeightSemibold : UIFontWeightRegular];
        [button setTitle:[self displayTitleForType:type] forState:UIControlStateNormal];
        [button setTitleColor:[self.selectedType isEqualToString:type] ? [UIColor labelColor] : [UIColor secondaryLabelColor] forState:UIControlStateNormal];
        [button addTarget:self action:@selector(libraryTypeTapped:) forControlEvents:UIControlEventTouchUpInside];
        button.layer.cornerRadius = 18;
        button.layer.cornerCurve = kCACornerCurveContinuous;
        button.clipsToBounds = YES;
        button.backgroundColor = [self.selectedType isEqualToString:type] ? [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *trait) {
            UIColor *fill = trait.userInterfaceStyle == UIUserInterfaceStyleDark
                ? [UIColor secondarySystemFillColor]
                : [UIColor systemGray5Color];
            return trait.userInterfaceStyle == UIUserInterfaceStyleDark
                ? [fill colorWithAlphaComponent:0.82]
                : fill;
        }] : UIColor.clearColor;
        [self.typeStackView addArrangedSubview:button];
    }];

    // Playlist actions are only available on the playlists overview, not inside a playlist.
    BOOL inPlaylists = [self.selectedType isEqualToString:kYMLibraryTypePlaylists];
    BOOL viewingPlaylist = self.selectedPlaylistID.length > 0;
    BOOL wasBackHidden = self.playlistBackButton.hidden;
    BOOL wasActionsHidden = self.playlistActionsView.hidden;
    BOOL showBack = viewingPlaylist && !self.isSelectionMode;
    BOOL showActions = inPlaylists && !viewingPlaylist && !self.isSelectionMode;
    self.playlistBackButton.hidden = !showBack;
    self.playlistActionsView.hidden = !showActions;
    self.deletePlaylistButton.enabled = [YMLibraryHelpers playlistsMatchingLockState:NO].count > 0;
    if (showBack && wasBackHidden) {
        self.playlistBackButton.transform = CGAffineTransformMakeTranslation(-60, 0);
        [UIView animateWithDuration:0.2 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
            self.playlistBackButton.transform = CGAffineTransformIdentity;
        } completion:nil];
    }
    if (showActions && wasActionsHidden) {
        self.playlistActionsView.transform = CGAffineTransformMakeTranslation(100, 0);
        [UIView animateWithDuration:0.2 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
            self.playlistActionsView.transform = CGAffineTransformIdentity;
        } completion:nil];
    }
    // Reserve leading space for the back button (playlist detail) and trailing space for the actions pill (overview).
    self.typeGlassLeadingConstraint.constant = viewingPlaylist ? 56 : 14;
    self.typeScrollLeadingConstraint.constant = viewingPlaylist ? 58 : 16;
    self.typeGlassTrailingConstraint.constant = inPlaylists && !viewingPlaylist ? -94 : -14;
    self.typeScrollTrailingConstraint.constant = inPlaylists && !viewingPlaylist ? -96 : -16;
    self.typeScrollView.contentInset = UIEdgeInsetsZero;

    [self updateSortButtonAccessibilityLabel];
}

- (void)refreshTypeSelection {
    [self rebuildLibraryControls];
    [self.view layoutIfNeeded];
    [self applyFiltersAndSort];
}

- (void)scrollToSelectedTypeAnimated:(BOOL)animated {
    NSArray *types = [YMLibraryHelpers types];
    NSUInteger idx = [types indexOfObject:self.selectedType ?: kYMLibraryTypeAll];
    if (idx == NSNotFound) idx = 0;
    __block CGFloat offset = 0;
    [[self.typeStackView.arrangedSubviews subarrayWithRange:NSMakeRange(0, idx)] enumerateObjectsUsingBlock:^(UIButton *btn, NSUInteger i, BOOL *stop) {
        offset += btn.intrinsicContentSize.width + 8;
    }];
    CGFloat maxOffset = self.typeScrollView.contentSize.width - self.typeScrollView.bounds.size.width;
    if (maxOffset < 0) maxOffset = 0;
    [self.typeScrollView setContentOffset:CGPointMake(MIN(offset, maxOffset), 0) animated:animated];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self scrollToSelectedTypeAnimated:YES];
    [self maybePresentOnboarding];
    // Watched-progress bars may have moved while the player was open.
    NSArray<NSIndexPath *> *visible = [self.collectionView indexPathsForVisibleItems];
    if (visible.count > 0) [self.collectionView reloadItemsAtIndexPaths:visible];
}

#pragma mark - Onboarding + empty states

// First library open only; never blocks (sheet, swipe to dismiss, flag set on
// any dismissal). Existing installs see it once after updating.
- (void)maybePresentOnboarding {
    if (self.onboardingPresented || self.presentedViewController || !self.view.window) return;
    if ([[NSUserDefaults standardUserDefaults] boolForKey:kYouModOnboardingShownKey]) return;
    __weak typeof(self) weakSelf = self;
    [[UNUserNotificationCenter currentNotificationCenter] getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *settings) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || strongSelf.onboardingPresented || strongSelf.presentedViewController || !strongSelf.view.window) return;
            if ([[NSUserDefaults standardUserDefaults] boolForKey:kYouModOnboardingShownKey]) return;
            strongSelf.onboardingPresented = YES;
            YMOnboardingViewController *onboarding = [YMOnboardingViewController new];
            onboarding.needsNotificationPermission = settings.authorizationStatus == UNAuthorizationStatusNotDetermined;
            onboarding.modalPresentationStyle = UIModalPresentationPageSheet;
            UISheetPresentationController *sheet = onboarding.sheetPresentationController;
            if (sheet) {
                sheet.detents = @[UISheetPresentationControllerDetent.mediumDetent, UISheetPresentationControllerDetent.largeDetent];
                sheet.prefersGrabberVisible = YES;
            }
            [strongSelf presentViewController:onboarding animated:YES completion:nil];
        });
    }];
}

- (void)hideEmptyState {
    self.emptyLabel.hidden = YES;
    self.emptyDetailLabel.hidden = YES;
    self.emptyIconView.hidden = YES;
    self.emptyActionButton.hidden = YES;
    self.emptyActionKind = 0;
}

// One explanation + at most one action per situation. Never shown over rows
// or over the active-downloads panel (its progress is the explanation then).
- (void)updateEmptyState {
    if (self.rows.count > 0 || [self activeDownloadJobs].count > 0) {
        [self hideEmptyState];
        return;
    }
    NSString *query = [self.searchBar.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    BOOL viewingPlaylist = self.selectedPlaylistID.length > 0;
    NSString *icon = @"arrow.down.circle";
    NSString *title = nil;
    NSString *detail = nil;
    NSString *actionTitle = nil;
    NSInteger actionKind = 0;

    if (query.length > 0) {
        icon = @"magnifyingglass";
        title = [NSString stringWithFormat:[YMLibraryHelpers localizedText:@"LIBRARY_EMPTY_SEARCH_TITLE" fallback:@"No results for \u201c%@\u201d"], query];
        detail = [YMLibraryHelpers localizedText:@"LIBRARY_EMPTY_SEARCH_DETAIL" fallback:@"Check the spelling or try a different search."];
        actionTitle = [YMLibraryHelpers localizedText:@"LIBRARY_EMPTY_CLEAR_SEARCH" fallback:@"Clear search"];
        actionKind = 3;
    } else if (viewingPlaylist) {
        icon = @"music.note.list";
        title = [YMLibraryHelpers localizedText:@"LIBRARY_EMPTY_PLAYLIST_TITLE" fallback:@"This playlist is empty"];
        detail = [YMLibraryHelpers localizedText:@"LIBRARY_EMPTY_PLAYLIST_DETAIL" fallback:@"Long-press a download (or tap its \u2026 menu) and choose Add to playlist."];
        actionTitle = [YMLibraryHelpers localizedText:@"LIBRARY_EMPTY_SHOW_ALL" fallback:@"Show all downloads"];
        actionKind = 4;
    } else if ([self.selectedType isEqualToString:kYMLibraryTypePlaylists]) {
        icon = @"music.note.list";
        title = [YMLibraryHelpers localizedText:@"DOWNLOAD_LIBRARY_NO_PLAYLISTS" fallback:@"No playlists yet"];
        detail = [YMLibraryHelpers localizedText:@"LIBRARY_EMPTY_PLAYLISTS_DETAIL" fallback:@"Group downloads into playlists to find them faster."];
        actionTitle = [YMLibraryHelpers localizedText:@"DOWNLOAD_LIBRARY_CREATE_PLAYLIST" fallback:@"Create playlist"];
        actionKind = 2;
    } else if ([self.selectedType isEqualToString:kYMLibraryTypePrivate]) {
        icon = @"lock";
        title = [YMLibraryHelpers localizedText:@"LIBRARY_EMPTY_PRIVATE_TITLE" fallback:@"Nothing private yet"];
        detail = [YMLibraryHelpers localizedText:@"LIBRARY_EMPTY_PRIVATE_DETAIL" fallback:@"Long-press a download (or tap its \u2026 menu) and choose Mark as Private to hide it here behind Face ID, Touch ID, or your passcode."];
    } else if ([self.selectedType isEqualToString:kYMLibraryTypeVideos]
               || [self.selectedType isEqualToString:kYMLibraryTypeShorts]
               || [self.selectedType isEqualToString:kYMLibraryTypeAudio]) {
        BOOL audio = [self.selectedType isEqualToString:kYMLibraryTypeAudio];
        icon = audio ? @"music.note" : @"film";
        title = [YMLibraryHelpers localizedText:audio ? @"LIBRARY_EMPTY_AUDIO_TITLE"
            : ([self.selectedType isEqualToString:kYMLibraryTypeShorts] ? @"LIBRARY_EMPTY_SHORTS_TITLE" : @"LIBRARY_EMPTY_VIDEOS_TITLE")
            fallback:audio ? @"No audio downloads yet"
            : ([self.selectedType isEqualToString:kYMLibraryTypeShorts] ? @"No Shorts downloaded yet" : @"No videos downloaded yet")];
        detail = [YMLibraryHelpers localizedText:@"LIBRARY_EMPTY_TYPE_DETAIL" fallback:@"Downloads of other types are still in the All tab."];
        actionTitle = [YMLibraryHelpers localizedText:@"LIBRARY_EMPTY_SHOW_ALL" fallback:@"Show all downloads"];
        actionKind = 4;
    } else if (self.allRows.count > 0) {
        // Everything is filed into playlists or Private, so All looks empty.
        icon = @"tray";
        title = [YMLibraryHelpers localizedText:@"LIBRARY_EMPTY_FILED_TITLE" fallback:@"Nothing unfiled here"];
        detail = [YMLibraryHelpers localizedText:@"LIBRARY_EMPTY_FILED_DETAIL" fallback:@"Your downloads are inside playlists or the Private tab."];
    } else {
        title = LOC(@"DOWNLOAD_LIBRARY_EMPTY");
        detail = [YMLibraryHelpers localizedText:@"LIBRARY_EMPTY_DETAIL" fallback:@"Open a video and tap the download button in the player. Finished downloads appear here and play offline."];
        actionTitle = [YMLibraryHelpers localizedText:@"LIBRARY_EMPTY_OPEN_SETTINGS" fallback:@"Open YouMod settings"];
        actionKind = 1;
    }

    self.emptyIconView.image = [UIImage systemImageNamed:icon];
    self.emptyLabel.text = title;
    self.emptyDetailLabel.text = detail;
    self.emptyActionKind = actionKind;
    if (actionTitle) {
        UIButtonConfiguration *config = self.emptyActionButton.configuration;
        config.title = actionTitle;
        self.emptyActionButton.configuration = config;
    }
    self.emptyLabel.hidden = NO;
    self.emptyDetailLabel.hidden = detail.length == 0;
    self.emptyIconView.hidden = NO;
    self.emptyActionButton.hidden = actionKind == 0;
}

- (void)emptyActionTapped {
    switch (self.emptyActionKind) {
        case 1: [self openSettingsTapped]; break;
        case 2: [self createPlaylistTapped]; break;
        case 3:
            self.searchBar.text = @"";
            [self.searchBar resignFirstResponder];
            [self applyFilter:@""];
            break;
        case 4:
            self.selectedPlaylistID = nil;
            self.selectedType = kYMLibraryTypeAll;
            [[NSUserDefaults standardUserDefaults] setObject:self.selectedType forKey:@"YouModDownloadLibrarySelectedType"];
            [self refreshTypeSelection];
            break;
        default: break;
    }
}

- (void)updateHeaderVisibility {
    self.sortButton.hidden = self.isSelectionMode;
    self.bookmarksButton.hidden = self.isSelectionMode;
    self.settingsButton.hidden = self.isSelectionMode;
    self.selectionExitButton.hidden = !self.isSelectionMode;
    self.moreMenuButton.hidden = !self.isSelectionMode;
    // Backdrop is visible whenever selection mode is off — regardless of playlist state.
    self.typeGlassView.alpha = self.isSelectionMode ? 0.0 : 1.0;
    self.typeScrollView.alpha = self.isSelectionMode ? 0.0 : 1.0;
}

- (void)updateSelectButtonIcon {
    if (!self.isSelectionMode) {
        [_selectButton setImage:[[YMIconProvider tabIcon:@"check_all" selected:NO] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate] forState:UIControlStateNormal];
        _selectButton.accessibilityLabel = LOC(@"LIBRARY_SELECT");
        return;
    }
    BOOL allSelected = self.selectedIndexPaths.count == self.rows.count && self.rows.count > 0;
    NSString *iconName = allSelected ? @"check" : @"check_all";
    [_selectButton setImage:[[YMIconProvider tabIcon:iconName selected:NO] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate] forState:UIControlStateNormal];
    _selectButton.accessibilityLabel = allSelected ? LOC(@"LIBRARY_DESELECT_ALL") : LOC(@"LIBRARY_SELECT_ALL");
}

- (void)selectButtonTapped {
    if (!self.isSelectionMode) {
        [self enterSelectionMode];
        return;
    }
    if (self.selectedIndexPaths.count == self.rows.count && self.rows.count > 0) {
        [self.selectedIndexPaths removeAllObjects];
    } else {
        [self.rows enumerateObjectsUsingBlock:^(__unused YMLibraryRow *row, NSUInteger i, BOOL *stop) {
            [self.selectedIndexPaths addObject:[NSIndexPath indexPathForItem:i inSection:0]];
        }];
    }
    [self.collectionView reloadData];
    [self updateSelectButtonIcon];
}

- (void)enterSelectionMode {
    self.isSelectionMode = YES;
    self.selectedIndexPaths = [NSMutableSet set];
    // Rebuild hides the playlist back button and the create/delete pill while selecting.
    [self rebuildLibraryControls];
    [self updateHeaderVisibility];
    [self updateSelectButtonIcon];
    [self applyFiltersAndSort];
}

- (void)exitSelectionMode {
    self.isSelectionMode = NO;
    self.selectedIndexPaths = nil;
    [self updateHeaderVisibility];
    [self updateSelectButtonIcon];
    [self refreshTypeSelection];
}

- (NSArray *)selectedRows {
    NSMutableArray *rows = [NSMutableArray array];
    [self.selectedIndexPaths enumerateObjectsUsingBlock:^(NSIndexPath *indexPath, BOOL *stop) {
        if (indexPath.item < self.rows.count) [rows addObject:self.rows[indexPath.item]];
    }];
    return rows;
}

- (void)backToPlaylistsTapped {
    if (self.selectedPlaylistID.length == 0) return;
    self.selectedPlaylistID = nil;
    [self refreshTypeSelection];
}

- (void)libraryTypeTapped:(UIButton *)sender {
    NSArray *types = [YMLibraryHelpers types];
    if (sender.tag < 0 || sender.tag >= (NSInteger)types.count) return;
    NSString *newType = types[(NSUInteger)sender.tag];
    if ([newType isEqualToString:kYMLibraryTypePrivate]) {
        [self authenticateForPrivateLibrary];
        return;
    }
    if ([self.selectedType isEqualToString:kYMLibraryTypePrivate]) self.privateUnlocked = NO;
    if ([newType isEqualToString:kYMLibraryTypePlaylists] && [self.selectedType isEqualToString:kYMLibraryTypePlaylists]) self.selectedPlaylistID = nil;
    else if (![newType isEqualToString:kYMLibraryTypePlaylists]) self.selectedPlaylistID = nil;
    self.selectedType = newType;
    [[NSUserDefaults standardUserDefaults] setObject:self.selectedType forKey:@"YouModDownloadLibrarySelectedType"];
    [self refreshTypeSelection];
}

- (void)authenticateForPrivateLibrary {
    if (self.privateUnlocked) {
        [self selectPrivateLibrary];
        return;
    }
    if (self.isAuthenticatingPrivate) return;
    LAContext *context = [LAContext new];
    NSError *error = nil;
    if (![context canEvaluatePolicy:LAPolicyDeviceOwnerAuthentication error:&error]) {
        YouModSendError([YMLibraryHelpers localizedText:@"DOWNLOAD_LIBRARY_PRIVATE_AUTH_UNAVAILABLE" fallback:@"Set up Face ID, Touch ID, or a device passcode to open Private."]);
        return;
    }
    self.isAuthenticatingPrivate = YES;
    self.privateAuthWasBackgrounded = NO;
    __weak typeof(self) weakSelf = self;
    [context evaluatePolicy:LAPolicyDeviceOwnerAuthentication
            localizedReason:[YMLibraryHelpers localizedText:@"DOWNLOAD_LIBRARY_PRIVATE_AUTH_REASON" fallback:@"Authenticate to view private downloads"]
                      reply:^(BOOL success, NSError *authError) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf.isAuthenticatingPrivate = NO;
            BOOL backgrounded = strongSelf.privateAuthWasBackgrounded;
            strongSelf.privateAuthWasBackgrounded = NO;
            if (success && !backgrounded) {
                strongSelf.privateUnlocked = YES;
                [strongSelf selectPrivateLibrary];
            } else if (authError && authError.code != LAErrorUserCancel && authError.code != LAErrorAppCancel && authError.code != LAErrorSystemCancel) {
                YouModSendError([YMLibraryHelpers localizedText:@"DOWNLOAD_LIBRARY_PRIVATE_AUTH_FAILED" fallback:@"Authentication failed. Private downloads remain locked."]);
            }
        });
    }];
}

- (void)selectPrivateLibrary {
    self.selectedPlaylistID = nil;
    self.selectedType = kYMLibraryTypePrivate;
    [[NSUserDefaults standardUserDefaults] setObject:self.selectedType forKey:@"YouModDownloadLibrarySelectedType"];
    [self refreshTypeSelection];
}

- (void)libraryDidEnterBackground {
    self.privateUnlocked = NO;
    if (self.isAuthenticatingPrivate) self.privateAuthWasBackgrounded = YES;
    if ([self.selectedType isEqualToString:kYMLibraryTypePrivate]) {
        self.selectedType = kYMLibraryTypeAll;
        self.selectedPlaylistID = nil;
        [[NSUserDefaults standardUserDefaults] setObject:self.selectedType forKey:@"YouModDownloadLibrarySelectedType"];
        [self refreshTypeSelection];
    }
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

// Same treatment as the YouMod settings pages: the bar itself blends into the
// background and the rounded text field carries an adaptive glass effect.
- (void)updateSearchBarTheme {
    UISearchBar *sb = self.searchBar;
    if (!sb) return;
    BOOL dark = self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark;
    sb.backgroundColor = UIColor.clearColor;
    sb.barTintColor = UIColor.clearColor;
    UITextField *tf = sb.searchTextField;
    tf.textColor = dark ? [UIColor whiteColor] : [UIColor labelColor];
    tf.tintColor = sb.tintColor;
    tf.attributedPlaceholder = [[NSAttributedString alloc] initWithString:sb.placeholder ?: @"" attributes:@{NSForegroundColorAttributeName: [UIColor secondaryLabelColor]}];
    if (YMHostBundleSupportsLiquidGlass()) {
        tf.backgroundColor = UIColor.clearColor;
        YouModApplyLiquidGlassToView(tf, NO);
    } else {
        tf.backgroundColor = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *trait) {
            return (trait.userInterfaceStyle == UIUserInterfaceStyleDark) ? [UIColor secondarySystemBackgroundColor] : [UIColor systemGray5Color];
        }];
    }
    tf.layer.cornerRadius = YMCornerRadiusSearchBar;
    tf.layer.cornerCurve = kCACornerCurveContinuous;
    tf.layer.masksToBounds = YES;
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    if (previousTraitCollection.userInterfaceStyle != self.traitCollection.userInterfaceStyle) {
        YouModApplyLiquidGlassToView(self.typeGlassView, YES);
        YouModApplyLiquidGlassToView(self.playlistActionsView, YES);
        [self updateSearchBarTheme];
    }
}

static UIView *YMFindView(UIView *root, Class cls) {
    if ([root isKindOfClass:cls]) return root;
    for (UIView *sub in root.subviews) {
        UIView *hit = YMFindView(sub, cls);
        if (hit) return hit;
    }
    return nil;
}

- (CGFloat)tabBarOverlap {
    Class barClass = NSClassFromString(@"YTPivotBarView");
    UIWindow *window = self.view.window;
    if (!barClass || !window) return 0;
    UIView *bar = YMFindView(window, barClass);
    if (!bar || bar.hidden || bar.alpha < 0.01 || !bar.superview) return 0;
    CGRect frame = [bar.superview convertRect:bar.frame toView:self.view];
    CGFloat overlap = CGRectGetMaxY(self.view.bounds) - CGRectGetMinY(frame);
    return MAX(0, MIN(overlap, 200));
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    // Keep the search field corner radius in sync with the liquid-glass helper.
    UITextField *tf = self.searchBar.searchTextField;
    tf.layer.cornerRadius = YMCornerRadiusSearchBar;
    tf.layer.cornerCurve = kCACornerCurveContinuous;
    tf.layer.masksToBounds = YES;

    CGFloat overlap = [self tabBarOverlap];
    UIEdgeInsets inset = self.collectionView.contentInset;
    if (fabs(inset.bottom - overlap) < 0.5) return;
    inset.bottom = overlap;
    self.collectionView.contentInset = inset;
    UIEdgeInsets indicator = self.collectionView.verticalScrollIndicatorInsets;
    indicator.bottom = overlap;
    self.collectionView.verticalScrollIndicatorInsets = indicator;
}


#pragma mark - Active downloads section

- (NSArray<NSDictionary *> *)activeDownloadJobs {
    NSMutableArray<NSDictionary *> *active = [NSMutableArray array];
    for (NSDictionary *job in YMDownloadQueueSnapshot()) {
        NSInteger state = [job[@"state"] integerValue];
        if (state == 0 || state == 1 || state == 3) [active addObject:job]; // queued, running, failed
    }
    return active;
}

- (void)downloadQueueChanged {
    // The queue posts on every progress tick; updateDownloadsPanel rebuilds
    // rows only when the job set/state changed and otherwise touches just
    // the progress bars and status labels of visible rows.
    dispatch_async(dispatch_get_main_queue(), ^{ [self updateDownloadsPanel]; });
}

- (void)downloadsPauseTapped {
    YMDownloadQueueSetPaused(!YMDownloadQueuePaused());
}

- (void)downloadRowButtonTapped:(UIButton *)sender {
    NSString *videoID = sender.accessibilityIdentifier;
    if (videoID.length == 0) return;
    for (NSDictionary *job in YMDownloadQueueSnapshot()) {
        if (![job[@"videoID"] isEqualToString:videoID]) continue;
        if ([job[@"state"] integerValue] == 3) YMDownloadQueuePresentFailure(videoID, self);
        else YMDownloadQueueCancel(videoID);
        return;
    }
}

- (NSString *)downloadStatusTextForJob:(NSDictionary *)job paused:(BOOL)paused {
    NSInteger state = [job[@"state"] integerValue];
    if (state == 0) {
        if (paused) return [YMLibraryHelpers localizedText:@"QUEUE_PAUSED" fallback:@"Paused"];
        if ([job[@"waitingForWiFi"] boolValue])
            return [YMLibraryHelpers localizedText:@"QUEUE_WAITING_WIFI" fallback:@"Waiting for Wi-Fi"];
        return [YMLibraryHelpers localizedText:@"QUEUE_WAITING" fallback:@"Waiting"];
    }
    if (state == 3) {
        NSString *failed = [YMLibraryHelpers localizedText:@"QUEUE_FAILED" fallback:@"Failed"];
        NSString *error = job[@"error"];
        return error.length ? [NSString stringWithFormat:@"%@: %@", failed, error] : failed;
    }
    NSString *stage = [job[@"stage"] length] ? job[@"stage"] : [YMLibraryHelpers localizedText:@"QUEUE_DOWNLOADING" fallback:@"Downloading"];
    float progress = [job[@"progress"] floatValue];
    if (progress <= 0) return stage;
    NSString *text = [NSString stringWithFormat:@"%@ (%.0f%%)", stage, progress * 100];
    NSString *remaining = YMDownloadRemainingString();
    return remaining.length ? [NSString stringWithFormat:@"%@ · %@", text, remaining] : text;
}

- (void)downloadRowNextTapped:(UIButton *)sender {
    if (sender.accessibilityIdentifier.length) YMDownloadQueueMoveNext(sender.accessibilityIdentifier);
}

- (UIView *)downloadRowViewForJob:(NSDictionary *)job paused:(BOOL)paused {
    NSString *videoID = job[@"videoID"];
    UIImageView *thumb = [UIImageView new];
    thumb.contentMode = UIViewContentModeScaleAspectFill;
    thumb.clipsToBounds = YES;
    thumb.layer.cornerRadius = 6;
    thumb.backgroundColor = [UIColor tertiarySystemFillColor];
    thumb.translatesAutoresizingMaskIntoConstraints = NO;
    UIImage *cached = self.downloadThumbCache[videoID];
    if (cached) thumb.image = cached;
    else {
        NSString *urlString = [job[@"thumbnailURL"] length] ? job[@"thumbnailURL"]
            : [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/mqdefault.jpg", videoID];
        NSURL *url = [NSURL URLWithString:urlString];
        if (url) {
            __weak typeof(self) weakSelf = self;
            [[[NSURLSession sharedSession] dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *r, NSError *e) {
                UIImage *image = data ? [UIImage imageWithData:data] : nil;
                if (!image) return;
                dispatch_async(dispatch_get_main_queue(), ^{
                    weakSelf.downloadThumbCache[videoID] = image;
                    NSDictionary *row = weakSelf.downloadRowViews[videoID];
                    [(UIImageView *)row[@"thumb"] setImage:image];
                });
            }] resume];
        }
    }
    UILabel *title = [UILabel new];
    title.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    title.textColor = [UIColor labelColor];
    title.numberOfLines = 2;
    title.text = job[@"title"];
    UILabel *status = [UILabel new];
    status.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    status.numberOfLines = 2;
    UIProgressView *bar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.tintColor = [UIColor secondaryLabelColor];
    button.accessibilityIdentifier = videoID;
    [button addTarget:self action:@selector(downloadRowButtonTapped:) forControlEvents:UIControlEventTouchUpInside];
    [button setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    UIButton *nextButton = [UIButton buttonWithType:UIButtonTypeSystem];
    nextButton.tintColor = [UIColor secondaryLabelColor];
    nextButton.accessibilityIdentifier = videoID;
    [nextButton setImage:[UIImage systemImageNamed:@"arrow.up.circle"] forState:UIControlStateNormal];
    nextButton.accessibilityLabel = [YMLibraryHelpers localizedText:@"QUEUE_NEXT" fallback:@"Next"];
    [nextButton addTarget:self action:@selector(downloadRowNextTapped:) forControlEvents:UIControlEventTouchUpInside];
    [nextButton setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    UIStackView *text = [[UIStackView alloc] initWithArrangedSubviews:@[title, status, bar]];
    text.axis = UILayoutConstraintAxisVertical;
    text.spacing = 4;
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[thumb, text, nextButton, button]];
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 12;
    row.layoutMarginsRelativeArrangement = YES;
    row.directionalLayoutMargins = NSDirectionalEdgeInsetsMake(8, 14, 8, 14);
    [NSLayoutConstraint activateConstraints:@[
        [thumb.widthAnchor constraintEqualToConstant:96],
        [thumb.heightAnchor constraintEqualToConstant:54],
        [button.widthAnchor constraintEqualToConstant:32],
        [button.heightAnchor constraintEqualToConstant:32],
        [nextButton.widthAnchor constraintEqualToConstant:32],
        [nextButton.heightAnchor constraintEqualToConstant:32],
    ]];
    self.downloadRowViews[videoID] = @{@"thumb": thumb, @"status": status, @"bar": bar, @"button": button, @"nextButton": nextButton};
    [self updateDownloadRow:job paused:paused];
    return row;
}

- (void)updateDownloadRow:(NSDictionary *)job paused:(BOOL)paused {
    NSDictionary *row = self.downloadRowViews[job[@"videoID"]];
    if (!row) return;
    NSInteger state = [job[@"state"] integerValue];
    UILabel *status = row[@"status"];
    status.text = [self downloadStatusTextForJob:job paused:paused];
    status.textColor = state == 3 ? [UIColor systemRedColor] : [UIColor secondaryLabelColor];
    UIProgressView *bar = row[@"bar"];
    bar.hidden = state != 1;
    bar.progress = [job[@"progress"] floatValue];
    UIButton *button = row[@"button"];
    // Tapping a failed row opens the failure alert (Retry lives there), so
    // the icon says "failed", not "retry".
    [button setImage:[UIImage systemImageNamed:state == 3 ? @"exclamationmark.circle" : @"xmark.circle"]
            forState:UIControlStateNormal];
    button.tintColor = state == 3 ? [UIColor systemRedColor] : [UIColor secondaryLabelColor];
    button.accessibilityLabel = [YMLibraryHelpers localizedText:state == 3 ? @"QUEUE_FAILED" : @"CANCEL"
                                                       fallback:state == 3 ? @"Failed" : @"Cancel"];
    // Priority bump only for waiting jobs that are not already next.
    ((UIButton *)row[@"nextButton"]).hidden = !(state == 0 && ![job[@"isNext"] boolValue]);
}

- (void)updateDownloadsPanel {
    if (!self.downloadsPanel) return;
    NSArray<NSDictionary *> *active = [self activeDownloadJobs];
    BOOL paused = YMDownloadQueuePaused();

    // A job that was queued/running and is now done or gone means a new file
    // landed in the library: refresh the grid without leaving the tab.
    NSMutableDictionary<NSString *, NSNumber *> *states = [NSMutableDictionary dictionary];
    for (NSDictionary *job in YMDownloadQueueSnapshot()) states[job[@"videoID"]] = job[@"state"];
    BOOL finishedSomething = NO;
    for (NSString *videoID in self.downloadPrevStates) {
        NSInteger prev = [self.downloadPrevStates[videoID] integerValue];
        NSNumber *now = states[videoID];
        if ((prev == 0 || prev == 1) && (!now || [now integerValue] == 2)) finishedSomething = YES;
    }
    self.downloadPrevStates = states;
    if (finishedSomething) [self reload];

    NSMutableString *signature = [NSMutableString stringWithFormat:@"%d|", paused];
    for (NSDictionary *job in active) [signature appendFormat:@"%@:%@:%d;", job[@"videoID"], job[@"state"], [job[@"waitingForWiFi"] boolValue]];
    if ([signature isEqualToString:self.downloadsSignature]) {
        for (NSDictionary *job in active) [self updateDownloadRow:job paused:paused];
        return;
    }
    self.downloadsSignature = signature;

    for (UIView *view in [self.downloadsStack.arrangedSubviews copy]) {
        [self.downloadsStack removeArrangedSubview:view];
        [view removeFromSuperview];
    }
    [self.downloadRowViews removeAllObjects];
    for (NSDictionary *job in active)
        [self.downloadsStack addArrangedSubview:[self downloadRowViewForJob:job paused:paused]];

    NSUInteger runningOrQueued = 0;
    for (NSDictionary *job in active) if ([job[@"state"] integerValue] != 3) runningOrQueued++;
    self.downloadsHeaderLabel.text = [NSString stringWithFormat:@"%@ (%lu)",
        [YMLibraryHelpers localizedText:@"LIBRARY_DOWNLOADING_SECTION" fallback:@"Downloading"],
        (unsigned long)active.count];
    [self.downloadsPauseButton setImage:[UIImage systemImageNamed:paused ? @"play.circle" : @"pause.circle"]
                               forState:UIControlStateNormal];
    self.downloadsPauseButton.hidden = runningOrQueued == 0;
    self.downloadsPauseButton.accessibilityLabel = [YMLibraryHelpers localizedText:paused ? @"QUEUE_RESUME" : @"QUEUE_PAUSE"
                                                                          fallback:paused ? @"Resume" : @"Pause"];
    // Header (36) + rows (70 each), capped so the file grid stays usable;
    // extra rows scroll inside the panel.
    CGFloat height = active.count == 0 ? 0 : MIN(36 + (CGFloat)active.count * 70, 36 + 70 * 3);
    self.downloadsPanel.hidden = active.count == 0;
    if (fabs(self.downloadsPanelHeightConstraint.constant - height) > 0.5) {
        [UIView animateWithDuration:0.25 animations:^{
            self.downloadsPanelHeightConstraint.constant = height;
            [self.view layoutIfNeeded];
        }];
    }
    if (active.count > 0) {
        [self hideEmptyState];
    } else if (self.rows.count == 0) {
        [self applyFiltersAndSort];
    }
}

- (void)openQueueTapped {
    YMDownloadQueuePresent(self);
}

- (void)openBookmarksTapped {
    [NSClassFromString(@"YMBookmarks") performSelector:@selector(presentListFromViewController:) withObject:self];
}

- (void)openSettingsTapped {
    id parentResponder = self.hostParentResponder ?: self;
    static const uint64_t kApplicationSettingsEndpointField = 50078082;
    id endpoint = [[%c(YTIApplicationSettingsEndpoint) alloc] init];
    if ([endpoint respondsToSelector:NSSelectorFromString(@"setHack:")]) [endpoint setValue:@YES forKey:@"hack"];
    NSData *payload = [endpoint data];
    NSMutableData *wire = [NSMutableData data];
    uint64_t varints[] = {(kApplicationSettingsEndpointField << 3) | 2, payload.length}; // tag, length
    for (int i = 0; i < 2; i++) {
        uint64_t v = varints[i];
        while (v >= 0x80) {
            uint8_t byte = (uint8_t)(v | 0x80);
            [wire appendBytes:&byte length:1];
            v >>= 7;
        }
        uint8_t byte = (uint8_t)v;
        [wire appendBytes:&byte length:1];
    }
    [wire appendData:payload];
    YTICommand *command = [%c(YTICommand) goog_parseFromData:wire error:nil];
    if (!command) return;
    [[%c(YTCommandResponderEvent) eventWithCommand:command fromView:nil entry:nil sendClick:NO firstResponder:parentResponder] send];
}

- (void)reloadWithCompletion:(void (^)(void))completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray<NSURL *> *files = [YMLibraryHelpers fileURLsNewestFirst];
        NSMutableArray<YMLibraryRow *> *rows = [NSMutableArray arrayWithCapacity:files.count];
        [files enumerateObjectsUsingBlock:^(NSURL *fileURL, NSUInteger idx, BOOL *stop) {
            NSNumber *size = nil;
            [fileURL getResourceValue:&size forKey:NSURLFileSizeKey error:nil];

            YMLibraryRow *row = [YMLibraryRow new];
            row.path = fileURL.path;
            row.title = [YMLibraryHelpers displayTitleForFileName:fileURL.lastPathComponent.stringByDeletingPathExtension];
            row.bytes = size.unsignedLongLongValue;
            row.sizeText = [YMLibraryHelpers formattedFileSize:row.bytes];
            row.isAudio = [YMLibraryHelpers isAudioOnlyExtension:fileURL.pathExtension];
            NSDictionary *metadata = [YMLibraryHelpers metadataForURL:fileURL];
            row.isShorts = [metadata[@"shorts"] boolValue] && !row.isAudio;
            row.isPrivate = [metadata[@"private"] boolValue];
            row.playlistIDs = [metadata[@"playlists"] isKindOfClass:[NSArray class]] ? metadata[@"playlists"] : @[];
            NSDate *modifiedDate = nil;
            [fileURL getResourceValue:&modifiedDate forKey:NSURLContentModificationDateKey error:nil];
            row.modifiedDate = modifiedDate ?: NSDate.distantPast;
            // Audio rows have no real artwork: the note icon fills a fixed 48pt canvas.
            row.thumbnail = row.isAudio
                ? [YMHelpers symbolImageInCanvas:@"music.note" canvasSize:48 pointSize:24 weight:UIImageSymbolWeightRegular]
                : [YMLibraryHelpers thumbnailForVideoFile:fileURL];
            [rows addObject:row];
        }];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.allRows = rows;
            [self applyFilter:self.searchBar.text];
            if (completion) completion();
        });
    });
}

- (void)reload {
    [self reloadWithCompletion:nil];
}

- (void)applyFilter:(NSString *)query {
    query = [query stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    BOOL privateTab = [self.selectedType isEqualToString:kYMLibraryTypePrivate];
    BOOL viewingPlaylist = self.selectedPlaylistID.length > 0;
    // One list serves browsing and selection mode. Playlist rows lead each overview:
    // unlocked playlists on All/Playlists, locked playlists on Private.
    BOOL showPlaylistRows = (!privateTab || self.privateUnlocked) && !viewingPlaylist
        && ([self.selectedType isEqualToString:kYMLibraryTypeAll]
            || [self.selectedType isEqualToString:kYMLibraryTypePlaylists]
            || privateTab);

    NSMutableArray<YMLibraryRow *> *playlistRows = [NSMutableArray array];
    NSArray<NSDictionary *> *tabPlaylists = [YMLibraryHelpers playlistsMatchingLockState:privateTab];
    // A locked playlist hides along with its videos: any playlist claims on the public side,
    // only locked ones on the Private side.
    NSArray<NSDictionary *> *claimPlaylists = privateTab ? [YMLibraryHelpers playlistsMatchingLockState:YES] : [YMLibraryHelpers playlists];
    if (showPlaylistRows) {
        // Item counts in one pass: a locked playlist lists everything inside it, a regular
        // playlist only its non-private items.
        NSArray<YMLibraryRow *> *countedItems = privateTab ? self.allRows : [self.allRows filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(YMLibraryRow *item, NSDictionary *bindings) {
            return !item.isPrivate && item.playlistIDs.count > 0;
        }]];
        NSCountedSet<NSString *> *playlistItemIDs = [NSCountedSet setWithArray:[countedItems valueForKeyPath:@"@unionOfArrays.playlistIDs"]];
        [tabPlaylists enumerateObjectsUsingBlock:^(NSDictionary *playlist, NSUInteger idx, BOOL *stop) {
            NSString *name = playlist[@"name"] ?: @"";
            if (query.length > 0 && [name rangeOfString:query options:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch].location == NSNotFound) return;
            NSString *playlistID = playlist[@"id"] ?: @"";
            NSUInteger itemCount = [playlistItemIDs countForObject:playlistID];
            YMLibraryRow *playlistRow = [YMLibraryRow new];
            playlistRow.isPlaylist = YES;
            playlistRow.isLocked = privateTab;
            playlistRow.playlistID = playlistID;
            playlistRow.title = name;
            playlistRow.bytes = itemCount;
            playlistRow.sizeText = [NSString stringWithFormat:[YMLibraryHelpers localizedText:@"DOWNLOAD_LIBRARY_PLAYLIST_ITEM_COUNT" fallback:@"%ld items"], (long)itemCount];
            playlistRow.thumbnail = [YMHelpers symbolImageInCanvas:@"music.note.list" canvasSize:48 pointSize:24 weight:UIImageSymbolWeightRegular];
            playlistRow.modifiedDate = NSDate.distantPast;
            [playlistRows addObject:playlistRow];
        }];
        if ([self.selectedSort isEqualToString:@"A-Z"]) {
            [playlistRows sortUsingComparator:^NSComparisonResult(YMLibraryRow *a, YMLibraryRow *b) { return [a.title localizedCaseInsensitiveCompare:b.title]; }];
        } else if ([self.selectedSort isEqualToString:@"Z-A"]) {
            [playlistRows sortUsingComparator:^NSComparisonResult(YMLibraryRow *a, YMLibraryRow *b) { return [b.title localizedCaseInsensitiveCompare:a.title]; }];
        }
    }

    // Locked playlist views show everything inside them; videos inside a claimed playlist
    // hide from the flat lists.
    NSMutableArray<YMLibraryRow *> *filtered = [[self.allRows filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(YMLibraryRow *row, NSDictionary *bindings) {
        if (row.isPlaylist) return NO;
        BOOL typeMatches = YES;
        if (viewingPlaylist && privateTab) {
            typeMatches = [row.playlistIDs containsObject:self.selectedPlaylistID];
        } else {
            if (row.isPrivate != privateTab || (privateTab && !self.privateUnlocked)) return NO;
            if (viewingPlaylist) {
                typeMatches = [row.playlistIDs containsObject:self.selectedPlaylistID];
            } else {
                if ([row isInAnyPlaylist:claimPlaylists]) return NO;
                if ([self.selectedType isEqualToString:kYMLibraryTypeVideos]) typeMatches = !row.isAudio && !row.isShorts;
                else if ([self.selectedType isEqualToString:kYMLibraryTypeShorts]) typeMatches = row.isShorts;
                else if ([self.selectedType isEqualToString:kYMLibraryTypeAudio]) typeMatches = row.isAudio;
                else if ([self.selectedType isEqualToString:kYMLibraryTypePlaylists]) typeMatches = NO; // the overview lists playlists only
            }
        }
        BOOL searchMatches = query.length == 0 || [row.title rangeOfString:query options:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch].location != NSNotFound;
        return typeMatches && searchMatches;
    }]] mutableCopy];
    [filtered sortUsingComparator:^NSComparisonResult(YMLibraryRow *a, YMLibraryRow *b) {
        if ([self.selectedSort isEqualToString:@"Oldest"]) return [a.modifiedDate compare:b.modifiedDate];
        if ([self.selectedSort isEqualToString:@"Largest"]) return a.bytes == b.bytes ? NSOrderedSame : (a.bytes > b.bytes ? NSOrderedAscending : NSOrderedDescending);
        if ([self.selectedSort isEqualToString:@"Smallest"]) return a.bytes == b.bytes ? NSOrderedSame : (a.bytes < b.bytes ? NSOrderedAscending : NSOrderedDescending);
        if ([self.selectedSort isEqualToString:@"A-Z"]) return [a.title localizedCaseInsensitiveCompare:b.title];
        if ([self.selectedSort isEqualToString:@"Z-A"]) return [b.title localizedCaseInsensitiveCompare:a.title];
        return [b.modifiedDate compare:a.modifiedDate];
    }];

    // Playlists always lead the grid; videos follow in sort order.
    NSMutableArray<YMLibraryRow *> *combined = [NSMutableArray arrayWithArray:playlistRows];
    [combined addObjectsFromArray:filtered];
    self.rows = combined;
    [self.collectionView reloadData];
    [self updateEmptyState];
}

- (void)applyFiltersAndSort {
    [self applyFilter:self.searchBar.text];
}

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    [self applyFilter:searchText];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [searchBar resignFirstResponder];
}

- (void)setSearchBarExpanded:(BOOL)expanded animated:(BOOL)animated {
    if (self.isSearchBarExpanded == expanded) return;
    self.isSearchBarExpanded = expanded;

    self.headerButtonStack.hidden = NO;
    if (!expanded) self.headerButtonStack.alpha = 0.0;
    self.headerButtonStack.userInteractionEnabled = NO;
    self.searchBarTrailingToButtonsConstraint.active = !expanded;
    self.searchBarTrailingExpandedConstraint.active = expanded;

    void (^changes)(void) = ^{
        self.headerButtonStack.alpha = expanded ? 0.0 : 1.0;
        [self.view layoutIfNeeded];
    };
    if (animated) {
        [UIView animateWithDuration:0.28
                              delay:0
                            options:UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionBeginFromCurrentState
                         animations:changes
                         completion:^(__unused BOOL finished) {
            if (expanded && self.isSearchBarExpanded) {
                self.headerButtonStack.hidden = YES;
            } else if (!expanded && !self.isSearchBarExpanded) {
                self.headerButtonStack.userInteractionEnabled = YES;
            }
        }];
    } else {
        changes();
        self.headerButtonStack.hidden = expanded;
        self.headerButtonStack.userInteractionEnabled = !expanded;
    }
}

- (void)searchBarTextDidBeginEditing:(UISearchBar *)searchBar {
    [searchBar setShowsCancelButton:YES animated:YES];
    [self setSearchBarExpanded:YES animated:YES];
}

- (void)searchBarTextDidEndEditing:(UISearchBar *)searchBar {
    [searchBar setShowsCancelButton:NO animated:YES];
    [self setSearchBarExpanded:NO animated:YES];
}

- (void)searchBarCancelButtonClicked:(UISearchBar *)searchBar {
    searchBar.text = @"";
    [searchBar resignFirstResponder];
    [self applyFilter:@""];
}

- (void)createPlaylistTapped {
    [self createPlaylistTappedWithCompletion:nil];
}

- (void)createPlaylistTappedWithCompletion:(void (^)(NSString *playlistID))completion {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:[YMLibraryHelpers localizedText:@"DOWNLOAD_LIBRARY_CREATE_PLAYLIST" fallback:@"Create playlist"]
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = [YMLibraryHelpers localizedText:@"DOWNLOAD_LIBRARY_PLAYLIST_NAME" fallback:@"Playlist name"];
        field.autocapitalizationType = UITextAutocapitalizationTypeWords;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"CANCEL") style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:[YMLibraryHelpers localizedText:@"DOWNLOAD_LIBRARY_CREATE" fallback:@"Create"] style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
        NSString *name = [alert.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (name.length == 0) return;
        if ([[YMLibraryHelpers playlists] indexOfObjectPassingTest:^BOOL(NSDictionary *playlist, NSUInteger idx, BOOL *stop) {
            return [playlist[@"name"] caseInsensitiveCompare:name] == NSOrderedSame;
        }] != NSNotFound) {
            YouModSendError([YMLibraryHelpers localizedText:@"DOWNLOAD_LIBRARY_PLAYLIST_EXISTS" fallback:@"A playlist with that name already exists"]);
            return;
        }
        NSString *pid = NSUUID.UUID.UUIDString;
        NSMutableArray *playlists = [[YMLibraryHelpers playlists] mutableCopy];
        NSMutableDictionary *entry = [@{@"id": pid, @"name": name} mutableCopy];
        // Playlists created from the Private tab start out locked (hidden there).
        if ([weakSelf.selectedType isEqualToString:kYMLibraryTypePrivate]) entry[@"locked"] = @YES;
        [playlists addObject:entry];
        [YMLibraryHelpers savePlaylists:playlists];
        if (completion) completion(pid);
        [weakSelf refreshTypeSelection];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)deletePlaylistTapped {
    // Locked playlists live behind the Private tab and are managed from there.
    NSArray<NSDictionary *> *playlists = [YMLibraryHelpers playlistsMatchingLockState:NO];
    if (playlists.count == 0) return;
    id parentResponder = self.hostParentResponder ?: self;
    YTDefaultSheetController *sheet = [%c(YTDefaultSheetController) sheetControllerWithParentResponder:parentResponder];
    [sheet addHeaderWithTitle:[YMLibraryHelpers localizedText:@"DOWNLOAD_LIBRARY_DELETE_PLAYLIST" fallback:@"Delete playlist"] subtitle:nil];
    __weak typeof(self) weakSelf = self;
    [playlists enumerateObjectsUsingBlock:^(NSDictionary *playlist, NSUInteger idx, BOOL *stop) {
        NSString *name = playlist[@"name"] ?: @"";
        NSString *playlistID = playlist[@"id"] ?: @"";
        [sheet addAction:[%c(YTActionSheetAction) actionWithTitle:name
                                                        iconImage:[YMHelpers symbolImageInCanvas:@"trash" canvasSize:24 pointSize:22 weight:UIImageSymbolWeightMedium]
                                                            style:0
                                                          handler:^(__unused YTActionSheetAction *action) {
            // Delete playlist directly — no confirmation.
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf deletePlaylistsWithIDs:@[playlistID]];
            [strongSelf refreshTypeSelection];
        }]];
    }];
    [sheet presentFromView:self.deletePlaylistButton animated:YES completion:nil];
}

- (void)togglePrivateForRow:(YMLibraryRow *)row {
    row.isPrivate = !row.isPrivate;
    NSURL *url = [NSURL fileURLWithPath:row.path];
    NSMutableDictionary *metadata = [[YMLibraryHelpers metadataForURL:url] mutableCopy];
    if (row.isPrivate) metadata[@"private"] = @YES;
    else [metadata removeObjectForKey:@"private"];
    [YMLibraryHelpers setMetadataForURL:url entry:metadata];
    [self applyFiltersAndSort];
}

// Toggles immediately — no confirmation; the playlist moves behind the Private tab.
- (void)toggleLockForPlaylistRow:(YMLibraryRow *)row {
    NSString *playlistID = row.playlistID;
    if (playlistID.length == 0) return;
    NSArray<NSDictionary *> *playlists = [YMLibraryHelpers playlists];
    NSUInteger index = [playlists indexOfObjectPassingTest:^BOOL(NSDictionary *entry, NSUInteger idx, BOOL *stop) {
        return [entry[@"id"] isEqualToString:playlistID];
    }];
    if (index == NSNotFound) return;
    BOOL nowLocked = ![YMLibraryHelpers playlistLocked:playlists[index]];
    [self setLocked:nowLocked forPlaylistID:playlistID];
    YouModShowPill([YMLibraryHelpers localizedText:nowLocked ? @"DOWNLOAD_LIBRARY_PLAYLIST_LOCKED" : @"DOWNLOAD_LIBRARY_PLAYLIST_UNLOCKED" fallback:nowLocked ? @"Playlist locked" : @"Playlist unlocked"], YES);
    [self applyFiltersAndSort];
}

// Sets a playlist's locked flag without touching the UI.
- (void)setLocked:(BOOL)locked forPlaylistID:(NSString *)playlistID {
    if (playlistID.length == 0) return;
    NSMutableArray<NSDictionary *> *playlists = [[YMLibraryHelpers playlists] mutableCopy];
    NSUInteger index = [playlists indexOfObjectPassingTest:^BOOL(NSDictionary *entry, NSUInteger idx, BOOL *stop) {
        return [entry[@"id"] isEqualToString:playlistID];
    }];
    if (index == NSNotFound) return;
    NSMutableDictionary *updated = [playlists[index] mutableCopy];
    if (locked) updated[@"locked"] = @YES;
    else [updated removeObjectForKey:@"locked"];
    playlists[index] = updated;
    [YMLibraryHelpers savePlaylists:playlists];
}

// Removes playlists and strips their IDs from every file's metadata.
- (void)deletePlaylistsWithIDs:(NSArray<NSString *> *)playlistIDs {
    if (playlistIDs.count == 0) return;
    NSSet<NSString *> *ids = [NSSet setWithArray:playlistIDs];
    NSMutableArray *updated = [[YMLibraryHelpers playlists] mutableCopy];
    NSIndexSet *matches = [updated indexesOfObjectsPassingTest:^BOOL(NSDictionary *entry, NSUInteger idx, BOOL *stop) {
        return [ids containsObject:entry[@"id"]];
    }];
    [updated removeObjectsAtIndexes:matches];
    [YMLibraryHelpers savePlaylists:updated];
    if ([ids containsObject:self.selectedPlaylistID]) self.selectedPlaylistID = nil;
    [self.allRows enumerateObjectsUsingBlock:^(YMLibraryRow *row, NSUInteger idx, BOOL *stop) {
        NSMutableArray *rowIDs = [row.playlistIDs mutableCopy] ?: [NSMutableArray array];
        NSUInteger before = rowIDs.count;
        [rowIDs removeObjectsInArray:playlistIDs];
        if (rowIDs.count == before) return;
        row.playlistIDs = rowIDs;
        NSMutableDictionary *metadata = [[YMLibraryHelpers metadataForURL:[NSURL fileURLWithPath:row.path]] mutableCopy];
        if (rowIDs.count > 0) metadata[@"playlists"] = rowIDs;
        else [metadata removeObjectForKey:@"playlists"];
        [YMLibraryHelpers setMetadataForURL:[NSURL fileURLWithPath:row.path] entry:metadata];
    }];
}

// A download lives in one playlist only: tapping assigns it, tapping the current one removes it.
- (void)showPlaylistPickerForRow:(YMLibraryRow *)row sourceView:(UIView *)sourceView {
    NSArray<NSDictionary *> *playlists = [YMLibraryHelpers playlistsMatchingLockState:[self.selectedType isEqualToString:kYMLibraryTypePrivate]];
    if (playlists.count == 0) {
        YTAlertView *alert = [%c(YTAlertView) confirmationDialogWithAction:^{
            [self createPlaylistTappedWithCompletion:^(NSString *playlistID) {
                row.playlistIDs = @[playlistID];
                NSMutableDictionary *metadata = [[YMLibraryHelpers metadataForURL:[NSURL fileURLWithPath:row.path]] mutableCopy];
                metadata[@"playlists"] = @[playlistID];
                [YMLibraryHelpers setMetadataForURL:[NSURL fileURLWithPath:row.path] entry:metadata];
                [self applyFiltersAndSort];
                YouModShowPill([YMLibraryHelpers localizedText:@"DOWNLOAD_LIBRARY_ADDED_TO_PLAYLIST" fallback:@"Added to playlist"], YES);
            }];
        } actionTitle:[YMLibraryHelpers localizedText:@"DOWNLOAD_LIBRARY_CREATE" fallback:@"Create"] cancelTitle:LOC(@"CANCEL")];
        alert.title = [YMLibraryHelpers localizedText:@"DOWNLOAD_LIBRARY_NO_PLAYLISTS" fallback:@"No playlists yet"];
        alert.subtitle = [YMLibraryHelpers localizedText:@"DOWNLOAD_LIBRARY_CREATE_PLAYLIST_FIRST" fallback:@"Create a playlist before adding downloads to it."];
        alert.shouldDismissOnBackgroundTap = YES;
        [alert show];
        return;
    }
    id parentResponder = self.hostParentResponder ?: self;
    YTDefaultSheetController *sheet = [%c(YTDefaultSheetController) sheetControllerWithParentResponder:parentResponder];
    [sheet addHeaderWithTitle:[YMLibraryHelpers localizedText:@"DOWNLOAD_LIBRARY_ADD_TO_PLAYLIST" fallback:@"Add to playlist"] subtitle:nil];
    NSString *currentID = row.playlistIDs.firstObject;
    __weak typeof(self) weakSelf = self;
    [playlists enumerateObjectsUsingBlock:^(NSDictionary *playlist, NSUInteger idx, BOOL *stop) {
        NSString *playlistID = playlist[@"id"] ?: @"";
        NSString *name = playlist[@"name"] ?: @"";
        BOOL isCurrent = playlistID.length > 0 && [playlistID isEqualToString:currentID];
        NSString *title = isCurrent ? [@"\u2713 " stringByAppendingString:name] : name;
        [sheet addAction:[%c(YTActionSheetAction) actionWithTitle:title
                                                        style:0
                                                      handler:^(__unused YTActionSheetAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            row.playlistIDs = isCurrent ? @[] : @[playlistID];
            NSMutableDictionary *metadata = [[YMLibraryHelpers metadataForURL:[NSURL fileURLWithPath:row.path]] mutableCopy];
            if (row.playlistIDs.count > 0) metadata[@"playlists"] = row.playlistIDs;
            else [metadata removeObjectForKey:@"playlists"];
            [YMLibraryHelpers setMetadataForURL:[NSURL fileURLWithPath:row.path] entry:metadata];
            [strongSelf applyFiltersAndSort];
            if (!isCurrent) YouModShowPill([YMLibraryHelpers localizedText:@"DOWNLOAD_LIBRARY_ADDED_TO_PLAYLIST" fallback:@"Added to playlist"], YES);
        }]];
    }];
    [sheet presentFromView:sourceView animated:YES completion:nil];
}

- (NSInteger)collectionView:(UICollectionView *)collectionView numberOfItemsInSection:(NSInteger)section {
    return self.rows.count;
}

// The library view controller is the collection view's scroll delegate, so it feeds the refresh control.
- (void)scrollViewWillBeginDragging:(UIScrollView *)scrollView {
    if (scrollView == self.collectionView) [self.refreshControl draggingBeganInScrollView:scrollView];
}

- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    if (scrollView == self.collectionView) [self.refreshControl scrollViewDidScroll:scrollView];
}

- (void)scrollViewDidEndDragging:(UIScrollView *)scrollView willDecelerate:(BOOL)decelerate {
    if (scrollView == self.collectionView) [self.refreshControl draggingEndedInScrollView:scrollView];
}

- (UICollectionViewCell *)collectionView:(UICollectionView *)collectionView cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    YMLibraryVideoCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"video" forIndexPath:indexPath];
    YMLibraryRow *row = self.rows[indexPath.item];
    cell.titleLabel.text = row.title;
    cell.sizeLabel.text = row.sizeText;
    // Audio rows show a small centered icon on the placeholder fill; video rows fill the frame with their thumbnail.
    cell.thumbnailImageView.contentMode = (row.isAudio || row.isPlaylist) ? UIViewContentModeCenter : UIViewContentModeScaleAspectFill;
    cell.thumbnailImageView.image = row.thumbnail;
    cell.thumbnailImageView.tintColor = (row.isAudio || row.isPlaylist) ? [UIColor secondaryLabelColor] : nil;
    [cell setWatchProgress:row.isPlaylist ? 0 : [YMLibraryHelpers watchProgressForURL:[NSURL fileURLWithPath:row.path]]];
    cell.menuButton.hidden = row.isPlaylist || self.isSelectionMode;
    cell.lockButton.hidden = !row.isPlaylist || self.isSelectionMode;
    if (row.isPlaylist) {
        [cell.lockButton setImage:[YMHelpers symbolImageInCanvas:row.isLocked ? @"lock.open" : @"lock" canvasSize:24 pointSize:22 weight:UIImageSymbolWeightMedium] forState:UIControlStateNormal];
        cell.lockButton.accessibilityLabel = [YMLibraryHelpers localizedText:row.isLocked ? @"DOWNLOAD_LIBRARY_UNLOCK_PLAYLIST" : @"DOWNLOAD_LIBRARY_LOCK_PLAYLIST" fallback:row.isLocked ? @"Unlock playlist" : @"Lock playlist"];
    }
    BOOL showCheckbox = self.isSelectionMode;
    BOOL checked = [self.selectedIndexPaths containsObject:indexPath];
    cell.thumbnailImageView.alpha = showCheckbox ? 0.75 : 1.0;
    if (showCheckbox) {
        if (!cell.selectionBox) {
            cell.selectionBox = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 26, 26)];
            cell.selectionBox.layer.cornerRadius = 5;
            cell.selectionBox.layer.borderWidth = 2;
            cell.selectionBox.layer.borderColor = [UIColor whiteColor].CGColor;
            cell.selectionBox.translatesAutoresizingMaskIntoConstraints = NO;
            [cell.contentView addSubview:cell.selectionBox];
            [NSLayoutConstraint activateConstraints:@[
                [cell.selectionBox.centerXAnchor constraintEqualToAnchor:cell.thumbnailImageView.centerXAnchor],
                [cell.selectionBox.centerYAnchor constraintEqualToAnchor:cell.thumbnailImageView.centerYAnchor],
                [cell.selectionBox.widthAnchor constraintEqualToConstant:26],
                [cell.selectionBox.heightAnchor constraintEqualToConstant:26],
            ]];
        }
        if (!cell.selectionCheckView) {
            cell.selectionCheckView = [[UIImageView alloc] init];
            cell.selectionCheckView.image = [UIImage systemImageNamed:@"checkmark"];
            UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithWeight:UIImageSymbolWeightHeavy];
            cell.selectionCheckView.preferredSymbolConfiguration = config;
            cell.selectionCheckView.tintColor = [UIColor blackColor];
            cell.selectionCheckView.contentMode = UIViewContentModeScaleAspectFit;
            cell.selectionCheckView.translatesAutoresizingMaskIntoConstraints = NO;
            [cell.selectionBox addSubview:cell.selectionCheckView];
            [NSLayoutConstraint activateConstraints:@[
                [cell.selectionCheckView.centerXAnchor constraintEqualToAnchor:cell.selectionBox.centerXAnchor],
                [cell.selectionCheckView.centerYAnchor constraintEqualToAnchor:cell.selectionBox.centerYAnchor],
                [cell.selectionCheckView.widthAnchor constraintEqualToConstant:20],
                [cell.selectionCheckView.heightAnchor constraintEqualToConstant:20],
            ]];
        }
        cell.selectionBox.hidden = NO;
        cell.selectionBox.backgroundColor = checked ? [UIColor whiteColor] : [UIColor clearColor];
        cell.selectionCheckView.hidden = !checked;
    } else {
        cell.selectionBox.hidden = YES;
        cell.selectionCheckView.hidden = YES;
    }
    // Horizontal swipe on the cell (grid has no table-style swipe actions):
    // left = delete (with confirmation), right = share / add to playlist.
    // Direction-locked in the gesture delegate so vertical scrolling, taps,
    // the ellipsis button and selection mode keep working untouched.
    BOOL hasSwipe = NO;
    for (UIGestureRecognizer *gesture in cell.contentView.gestureRecognizers)
        if ([gesture.name isEqualToString:@"ymLibrarySwipe"]) hasSwipe = YES;
    if (!hasSwipe) {
        UIPanGestureRecognizer *swipe = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleCellSwipe:)];
        swipe.name = @"ymLibrarySwipe";
        swipe.delegate = self;
        swipe.maximumNumberOfTouches = 1;
        [cell.contentView addGestureRecognizer:swipe];
    }
    __weak typeof(self) weakSelf = self;
    __weak YMLibraryVideoCell *weakCell = cell;
    cell.menuTappedHandler = ^(UIView *sourceView) {
        NSIndexPath *current = weakCell ? [weakSelf.collectionView indexPathForCell:weakCell] : nil;
        if (current) [weakSelf showActionSheetForRowAtIndexPath:current sourceView:sourceView];
    };
    cell.lockTappedHandler = ^(UIView *sourceView) {
        [weakSelf toggleLockForPlaylistRow:row];
    };
    return cell;
}

- (void)collectionView:(UICollectionView *)collectionView didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    [collectionView deselectItemAtIndexPath:indexPath animated:YES];
    YMLibraryRow *row = self.rows[indexPath.item];
    if (self.isSelectionMode) {
        if ([self.selectedIndexPaths containsObject:indexPath]) [self.selectedIndexPaths removeObject:indexPath];
        else [self.selectedIndexPaths addObject:indexPath];
        [self.collectionView reloadItemsAtIndexPaths:@[indexPath]];
        [self updateSelectButtonIcon];
        return;
    }
    if (row.isPlaylist) {
        self.isEnteringPlaylist = YES;
        self.selectedPlaylistID = row.playlistID;
        [self refreshTypeSelection];
        self.isEnteringPlaylist = NO;
        return;
    }
    NSURL *fileURL = [NSURL fileURLWithPath:row.path];
    [self playLibraryFileAtURL:fileURL row:row];
}

#pragma mark - Long-press context menu + cell swipe

// Long-press is the primary quick-actions path in a grid: native preview of
// the cell plus the same handlers as the ellipsis menu. Nil in selection
// mode so bulk selection stays a pure tap flow.
- (UIContextMenuConfiguration *)collectionView:(UICollectionView *)collectionView
    contextMenuConfigurationForItemAtIndexPath:(NSIndexPath *)indexPath
                                         point:(CGPoint)point {
    if (self.isSelectionMode || indexPath.item >= (NSInteger)self.rows.count) return nil;
    YMLibraryRow *row = self.rows[indexPath.item];
    __weak typeof(self) weakSelf = self;
    return [UIContextMenuConfiguration configurationWithIdentifier:indexPath
        previewProvider:nil
        actionProvider:^UIMenu *(__unused NSArray<UIMenuElement *> *suggestedActions) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return nil;
            UIView *sourceView = [strongSelf.collectionView cellForItemAtIndexPath:indexPath] ?: strongSelf.collectionView;
            NSMutableArray<UIMenuElement *> *actions = [NSMutableArray array];
            if (row.isPlaylist) {
                [actions addObject:[UIAction actionWithTitle:[YMLibraryHelpers localizedText:@"LIBRARY_OPEN_PLAYLIST" fallback:@"Open playlist"]
                    image:[UIImage systemImageNamed:@"music.note.list"] identifier:nil
                    handler:^(__unused UIAction *action) {
                        strongSelf.selectedPlaylistID = row.playlistID;
                        [strongSelf refreshTypeSelection];
                    }]];
                [actions addObject:[UIAction actionWithTitle:[YMLibraryHelpers localizedText:row.isLocked ? @"DOWNLOAD_LIBRARY_UNLOCK_PLAYLIST" : @"DOWNLOAD_LIBRARY_LOCK_PLAYLIST"
                        fallback:row.isLocked ? @"Unlock playlist" : @"Lock playlist"]
                    image:[UIImage systemImageNamed:row.isLocked ? @"lock.open" : @"lock"] identifier:nil
                    handler:^(__unused UIAction *action) { [strongSelf toggleLockForPlaylistRow:row]; }]];
            } else {
                NSURL *fileURL = [NSURL fileURLWithPath:row.path];
                [actions addObject:[UIAction actionWithTitle:[YMLibraryHelpers localizedText:@"LIBRARY_PLAY" fallback:@"Play"]
                    image:[UIImage systemImageNamed:@"play.fill"] identifier:nil
                    handler:^(__unused UIAction *action) { [strongSelf playLibraryFileAtURL:fileURL row:row]; }]];
                [actions addObject:[UIAction actionWithTitle:LOC(@"LIBRARY_SHARE")
                    image:[UIImage systemImageNamed:@"square.and.arrow.up"] identifier:nil
                    handler:^(__unused UIAction *action) { YouModShareItem(fileURL, strongSelf, sourceView); }]];
                [actions addObject:[UIAction actionWithTitle:[YMLibraryHelpers localizedText:@"DOWNLOAD_LIBRARY_ADD_TO_PLAYLIST" fallback:@"Add to playlist"]
                    image:[UIImage systemImageNamed:@"text.badge.plus"] identifier:nil
                    handler:^(__unused UIAction *action) { [strongSelf showPlaylistPickerForRow:row sourceView:sourceView]; }]];
                [actions addObject:[UIAction actionWithTitle:LOC(@"LIBRARY_RENAME")
                    image:[UIImage systemImageNamed:@"pencil"] identifier:nil
                    handler:^(__unused UIAction *action) { [strongSelf presentRenameDialogForRow:row]; }]];
                [actions addObject:[UIAction actionWithTitle:[YMLibraryHelpers localizedText:row.isPrivate ? @"DOWNLOAD_LIBRARY_MARK_PUBLIC" : @"DOWNLOAD_LIBRARY_MARK_PRIVATE"
                        fallback:row.isPrivate ? @"Remove from Private" : @"Mark as Private"]
                    image:[UIImage systemImageNamed:row.isPrivate ? @"lock.open" : @"lock"] identifier:nil
                    handler:^(__unused UIAction *action) { [strongSelf togglePrivateForRow:row]; }]];
                if (!row.isAudio) {
                    [actions addObject:[UIAction actionWithTitle:LOC(@"LIBRARY_SAVE_THUMBNAIL")
                        image:[UIImage systemImageNamed:@"photo"] identifier:nil
                        handler:^(__unused UIAction *action) { [strongSelf saveThumbnailToPhotosForRow:row]; }]];
                }
                [actions addObject:[UIAction actionWithTitle:LOC(@"LIBRARY_OPEN_VIDEO")
                    image:[UIImage systemImageNamed:@"play.rectangle"] identifier:nil
                    handler:^(__unused UIAction *action) { [strongSelf openOriginalVideoForRow:row]; }]];
                [actions addObject:[UIAction actionWithTitle:LOC(@"LIBRARY_VIEW_INFO")
                    image:[UIImage systemImageNamed:@"info.circle"] identifier:nil
                    handler:^(__unused UIAction *action) { [strongSelf presentInfoForRow:row]; }]];
            }
            UIAction *delete = [UIAction actionWithTitle:LOC(@"LIBRARY_DELETE")
                image:[UIImage systemImageNamed:@"trash"] identifier:nil
                handler:^(__unused UIAction *action) { [strongSelf confirmDeleteRow:row]; }];
            delete.attributes = UIMenuElementAttributesDestructive;
            [actions addObject:delete];
            return [UIMenu menuWithTitle:row.title ?: @"" children:actions];
        }];
}

- (void)collectionView:(UICollectionView *)collectionView
    willPerformPreviewActionForMenuWithConfiguration:(UIContextMenuConfiguration *)configuration
                                             animator:(id<UIContextMenuInteractionCommitAnimating>)animator {
    NSIndexPath *indexPath = (NSIndexPath *)configuration.identifier;
    if (![indexPath isKindOfClass:[NSIndexPath class]] || indexPath.item >= (NSInteger)self.rows.count) return;
    YMLibraryRow *row = self.rows[indexPath.item];
    __weak typeof(self) weakSelf = self;
    [animator addCompletion:^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        if (row.isPlaylist) {
            strongSelf.selectedPlaylistID = row.playlistID;
            [strongSelf refreshTypeSelection];
        } else {
            [strongSelf playLibraryFileAtURL:[NSURL fileURLWithPath:row.path] row:row];
        }
    }];
}

// Swipe gestures are easy to trigger by accident, so deletion from swipe or
// long-press asks first (the ellipsis menu keeps its existing behavior).
- (void)confirmDeleteRow:(YMLibraryRow *)row {
    NSString *message = row.isPlaylist
        ? [YMLibraryHelpers localizedText:@"LIBRARY_DELETE_PLAYLIST_CONFIRM" fallback:@"The playlist will be deleted. Downloaded files stay in your library."]
        : [YMLibraryHelpers localizedText:@"LIBRARY_DELETE_CONFIRM" fallback:@"This download will be deleted from your device."];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:row.title
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"CANCEL") style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"LIBRARY_DELETE") style:UIAlertActionStyleDestructive
        handler:^(__unused UIAlertAction *action) { [weakSelf deleteRow:row]; }]];
    [self presentViewController:alert animated:YES completion:nil];
}

// Swipe-right landing sheet: the two main actions, reusing existing handlers.
- (void)showSwipeActionsForRow:(YMLibraryRow *)row sourceView:(UIView *)sourceView {
    id parentResponder = self.hostParentResponder ?: self;
    YTDefaultSheetController *sheet = [%c(YTDefaultSheetController) sheetControllerWithParentResponder:parentResponder];
    NSURL *fileURL = [NSURL fileURLWithPath:row.path];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[%c(YTActionSheetAction) actionWithTitle:LOC(@"LIBRARY_SHARE")
                                                    iconImage:[YMHelpers symbolImageInCanvas:@"square.and.arrow.up" canvasSize:24 pointSize:22 weight:UIImageSymbolWeightMedium]
                                                        style:0
                                                      handler:^(__unused YTActionSheetAction *action) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf) YouModShareItem(fileURL, strongSelf, sourceView);
    }]];
    [sheet addAction:[%c(YTActionSheetAction) actionWithTitle:[YMLibraryHelpers localizedText:@"DOWNLOAD_LIBRARY_ADD_TO_PLAYLIST" fallback:@"Add to playlist"]
                                                    iconImage:[YMHelpers symbolImageInCanvas:@"text.badge.plus" canvasSize:24 pointSize:22 weight:UIImageSymbolWeightMedium]
                                                        style:0
                                                      handler:^(__unused YTActionSheetAction *action) {
        [weakSelf showPlaylistPickerForRow:row sourceView:sourceView];
    }]];
    [sheet presentFromView:sourceView animated:YES completion:nil];
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (![gestureRecognizer.name isEqualToString:@"ymLibrarySwipe"]) return YES;
    if (self.isSelectionMode || self.collectionView.isDragging) return NO;
    UIPanGestureRecognizer *pan = (UIPanGestureRecognizer *)gestureRecognizer;
    YMLibraryVideoCell *cell = (YMLibraryVideoCell *)pan.view.superview;
    NSIndexPath *indexPath = [self.collectionView indexPathForCell:cell];
    if (!indexPath || indexPath.item >= (NSInteger)self.rows.count) return NO;
    if (self.rows[indexPath.item].isPlaylist) return NO; // playlist rows: long-press / lock button
    CGPoint velocity = [pan velocityInView:pan.view];
    CGPoint translation = [pan translationInView:pan.view];
    BOOL horizontal = fabs(velocity.x) >= fabs(velocity.y) * 1.5
        || (fabs(translation.x) > 4 && fabs(translation.x) >= fabs(translation.y) * 1.5);
    if (!horizontal) return NO; // vertical: let the grid scroll
    CGPoint point = [pan locationInView:cell.contentView];
    if (CGRectContainsPoint(CGRectInset(cell.menuButton.frame, -6, -6), point)) return NO;
    return YES;
}

- (void)handleCellSwipe:(UIPanGestureRecognizer *)pan {
    YMLibraryVideoCell *cell = (YMLibraryVideoCell *)pan.view.superview;
    if (![cell isKindOfClass:[YMLibraryVideoCell class]]) return;
    const CGFloat threshold = 72;
    if (pan.state == UIGestureRecognizerStateBegan) {
        self.collectionView.panGestureRecognizer.enabled = NO; // grid must not scroll mid-swipe
    } else if (pan.state == UIGestureRecognizerStateChanged) {
        CGFloat dx = MAX(-110, MIN(110, [pan translationInView:pan.view].x));
        cell.contentView.transform = CGAffineTransformMakeTranslation(dx, 0);
        CGFloat reveal = MIN(fabs(dx) / threshold, 1.0);
        cell.swipeDeleteIconView.alpha = dx < 0 ? reveal : 0;
        cell.swipeActionsIconView.alpha = dx > 0 ? reveal : 0;
        cell.backgroundColor = dx < 0 ? [UIColor systemRedColor]
            : (dx > 0 ? [YMHelpers accentColor] : [YMLibraryStyle youTubeBackgroundColor]);
    } else if (pan.state == UIGestureRecognizerStateEnded
               || pan.state == UIGestureRecognizerStateCancelled
               || pan.state == UIGestureRecognizerStateFailed) {
        self.collectionView.panGestureRecognizer.enabled = YES;
        CGFloat dx = [pan translationInView:pan.view].x;
        NSIndexPath *indexPath = [self.collectionView indexPathForCell:cell];
        YMLibraryRow *row = (pan.state == UIGestureRecognizerStateEnded && indexPath
                             && indexPath.item < (NSInteger)self.rows.count && !self.isSelectionMode)
            ? self.rows[indexPath.item] : nil;
        [UIView animateWithDuration:0.2 animations:^{
            cell.contentView.transform = CGAffineTransformIdentity;
            cell.swipeDeleteIconView.alpha = 0;
            cell.swipeActionsIconView.alpha = 0;
        } completion:^(__unused BOOL finished) {
            cell.backgroundColor = [YMLibraryStyle youTubeBackgroundColor];
        }];
        if (!row || row.isPlaylist) return;
        if (dx <= -threshold) [self confirmDeleteRow:row];
        else if (dx >= threshold) [self showSwipeActionsForRow:row sourceView:cell];
    }
}

// Tap = play inside the app, with the currently displayed list (minus playlist
// rows; an open playlist's contents are already the rows) as the playback queue.
// Downloads are often mkv/mka (best-quality VP9/AV1/Opus), which AVPlayer cannot
// open; those are converted once into a cached mp4/m4a. Sharing stays in the
// ellipsis menu.
- (void)playLibraryFileAtURL:(NSURL *)fileURL row:(YMLibraryRow *)row {
    NSMutableArray<YMLibraryRow *> *queue = [NSMutableArray array];
    NSInteger index = -1;
    for (YMLibraryRow *candidate in self.rows) {
        if (candidate.isPlaylist) continue;
        if (candidate == row) index = (NSInteger)queue.count;
        [queue addObject:candidate];
    }
    if (index < 0) { queue = [@[row] mutableCopy]; index = 0; }

    NSURL *readyURL = [YMLibraryPlayerController readyPlayableURLForRow:row];
    if (readyURL) {
        [[YMLibraryPlayerController sharedController] startWithQueue:queue index:index playableURL:readyURL presenter:self];
        return;
    }

    // Original container/codecs (MKV/WebM, AV1/VP9 + Opus): play as-is via
    // MobileVLCKit, no conversion. Conversion stays as the fallback when
    // VLCKit is absent or fails on the file.
    __weak typeof(self) weakSelfForVLC = self;
    if (YMVLCPlayQueue(queue, index, self, ^(YMLibraryRow *failedRow) {
            __strong typeof(weakSelfForVLC) strongSelf = weakSelfForVLC;
            if (strongSelf) {
                YMLibraryRow *failed = failedRow ?: row;
                NSInteger failedIndex = [queue indexOfObject:failed];
                [strongSelf convertAndPlayQueue:queue
                                          index:failedIndex == NSNotFound ? index : failedIndex
                                            row:failed
                                        fileURL:[NSURL fileURLWithPath:failed.path]];
            }
        })) return;

    [self convertAndPlayQueue:queue index:index row:row fileURL:fileURL];
}

- (void)convertAndPlayQueue:(NSArray<YMLibraryRow *> *)queue index:(NSInteger)index
                        row:(YMLibraryRow *)row fileURL:(NSURL *)fileURL {
    UIAlertController *progress = [UIAlertController alertControllerWithTitle:LOC(@"LIBRARY_CONVERTING")
                                                                        message:nil
                                                                 preferredStyle:UIAlertControllerStyleAlert];
    UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc]
        initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    spinner.translatesAutoresizingMaskIntoConstraints = NO;
    [progress.view addSubview:spinner];
    [NSLayoutConstraint activateConstraints:@[
        [spinner.centerXAnchor constraintEqualToAnchor:progress.view.centerXAnchor],
        [spinner.bottomAnchor constraintEqualToAnchor:progress.view.bottomAnchor constant:-20],
    ]];
    [spinner startAnimating];
    [self presentViewController:progress animated:YES completion:nil];

    __weak typeof(self) weakSelf = self;
    [YMLibraryPlayerController convertRow:row completion:^(NSURL *convertedURL, NSString *failure) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        [progress dismissViewControllerAnimated:YES completion:^{
            if (!strongSelf) return;
            if (convertedURL) {
                [[YMLibraryPlayerController sharedController] startWithQueue:queue index:index playableURL:convertedURL presenter:strongSelf];
            } else {
                UIAlertController *alert = [UIAlertController
                    alertControllerWithTitle:LOC(@"LIBRARY_PLAYBACK_FAILED")
                                     message:failure
                              preferredStyle:UIAlertControllerStyleAlert];
                [alert addAction:[UIAlertAction actionWithTitle:LOC(@"LIBRARY_SHARE")
                                                           style:UIAlertActionStyleDefault
                                                         handler:^(__unused UIAlertAction *action) {
                    YouModShareItem(fileURL, strongSelf, nil);
                }]];
                [alert addAction:[UIAlertAction actionWithTitle:LOC(@"CANCEL")
                                                           style:UIAlertActionStyleCancel handler:nil]];
                [strongSelf presentViewController:alert animated:YES completion:nil];
            }
        }];
    }];
}

// Options for a library item, presented as the YouTube-style bottom sheet from the ellipsis button.
- (void)showActionSheetForRowAtIndexPath:(NSIndexPath *)indexPath sourceView:(UIView *)sourceView {
    YMLibraryRow *row = self.rows[indexPath.item];
    NSURL *fileURL = [NSURL fileURLWithPath:row.path];
    id parentResponder = self.hostParentResponder ?: self;

    YTDefaultSheetController *sheet = [%c(YTDefaultSheetController) sheetControllerWithParentResponder:parentResponder];

    [sheet addAction:[%c(YTActionSheetAction) actionWithTitle:LOC(@"LIBRARY_RENAME")
                                                    iconImage:[YMHelpers symbolImageInCanvas:@"pencil" canvasSize:24 pointSize:22 weight:UIImageSymbolWeightMedium]
                                                        style:0
                                                      handler:^(__unused YTActionSheetAction *action) {
        [self presentRenameDialogForRow:row];
    }]];
    [sheet addAction:[%c(YTActionSheetAction) actionWithTitle:LOC(@"LIBRARY_SHARE")
                                                    iconImage:[YMHelpers symbolImageInCanvas:@"square.and.arrow.up" canvasSize:24 pointSize:22 weight:UIImageSymbolWeightMedium]
                                                        style:0
                                                      handler:^(__unused YTActionSheetAction *action) {
        YouModShareItem(fileURL, self, sourceView);
    }]];
    [sheet addAction:[%c(YTActionSheetAction) actionWithTitle:[YMLibraryHelpers localizedText:@"DOWNLOAD_LIBRARY_ADD_TO_PLAYLIST" fallback:@"Add to playlist"]
                                                    iconImage:[YMHelpers symbolImageInCanvas:@"text.badge.plus" canvasSize:24 pointSize:22 weight:UIImageSymbolWeightMedium]
                                                        style:0
                                                      handler:^(__unused YTActionSheetAction *action) {
        [self showPlaylistPickerForRow:row sourceView:sourceView];
    }]];
    NSString *privateActionTitle = [YMLibraryHelpers localizedText:row.isPrivate ? @"DOWNLOAD_LIBRARY_MARK_PUBLIC" : @"DOWNLOAD_LIBRARY_MARK_PRIVATE" fallback:row.isPrivate ? @"Remove from Private" : @"Mark as Private"];
    [sheet addAction:[%c(YTActionSheetAction) actionWithTitle:privateActionTitle
                                                    iconImage:[YMHelpers symbolImageInCanvas:row.isPrivate ? @"lock.open" : @"lock" canvasSize:24 pointSize:22 weight:UIImageSymbolWeightMedium]
                                                        style:0
                                                      handler:^(__unused YTActionSheetAction *action) {
        [self togglePrivateForRow:row];
    }]];
    if (!row.isAudio) {
        [sheet addAction:[%c(YTActionSheetAction) actionWithTitle:LOC(@"LIBRARY_SAVE_THUMBNAIL")
                                                        iconImage:[YMHelpers symbolImageInCanvas:@"photo" canvasSize:24 pointSize:22 weight:UIImageSymbolWeightMedium]
                                                            style:0
                                                          handler:^(__unused YTActionSheetAction *action) {
            [self saveThumbnailToPhotosForRow:row];
        }]];
    }
    [sheet addAction:[%c(YTActionSheetAction) actionWithTitle:LOC(@"LIBRARY_OPEN_VIDEO")
                                                    iconImage:[YMHelpers symbolImageInCanvas:@"play.rectangle" canvasSize:24 pointSize:22 weight:UIImageSymbolWeightMedium]
                                                        style:0
                                                      handler:^(__unused YTActionSheetAction *action) {
        [self openOriginalVideoForRow:row];
    }]];
    [sheet addAction:[%c(YTActionSheetAction) actionWithTitle:LOC(@"LIBRARY_VIEW_INFO")
                                                    iconImage:[YMHelpers symbolImageInCanvas:@"info.circle" canvasSize:24 pointSize:22 weight:UIImageSymbolWeightMedium]
                                                        style:0
                                                      handler:^(__unused YTActionSheetAction *action) {
        [self presentInfoForRow:row];
    }]];
    [sheet addAction:[%c(YTActionSheetAction) actionWithTitle:LOC(@"LIBRARY_DELETE")
                                                    iconImage:[YMHelpers symbolImageInCanvas:@"trash" canvasSize:24 pointSize:22 weight:UIImageSymbolWeightMedium]
                                                        style:0
                                                      handler:^(__unused YTActionSheetAction *action) {
        [self deleteRow:row];
    }]];

    [sheet presentFromView:sourceView animated:YES completion:nil];
}

- (void)showBulkActionsSheet {
    if (self.selectedIndexPaths.count == 0) {
        YouModShowPill(LOC(@"LIBRARY_SELECT_ITEMS_FIRST"), NO);
        return;
    }
    NSArray<YMLibraryRow *> *selectedRows = [self selectedRows];
    __block BOOL hasVideos = NO;
    __block BOOL hasPublicItems = NO;
    __block BOOL hasPrivateItems = NO;
    [selectedRows enumerateObjectsUsingBlock:^(YMLibraryRow *row, NSUInteger idx, BOOL *stop) {
        if (!row.isPlaylist) hasVideos = YES;
        BOOL locked = row.isPlaylist ? row.isLocked : row.isPrivate;
        if (locked) hasPrivateItems = YES;
        else hasPublicItems = YES;
    }];
    id parentResponder = self.hostParentResponder ?: self;
    YTDefaultSheetController *sheet = [%c(YTDefaultSheetController) sheetControllerWithParentResponder:parentResponder];
    __weak typeof(self) weakSelf = self;
    // File actions need videos selected; "Add to playlist" is omitted in the Private tab.
    BOOL showAddToPlaylist = hasVideos && ![self.selectedType isEqualToString:kYMLibraryTypePrivate];
    if (hasVideos) {
    [sheet addAction:[%c(YTActionSheetAction) actionWithTitle:LOC(@"LIBRARY_SHARE")
                                                    iconImage:[YMHelpers symbolImageInCanvas:@"square.and.arrow.up" canvasSize:24 pointSize:22 weight:UIImageSymbolWeightMedium]
                                                        style:0
                                                      handler:^(__unused YTActionSheetAction *action) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        NSMutableArray *items = [NSMutableArray array];
        [[strongSelf selectedRows] enumerateObjectsUsingBlock:^(YMLibraryRow *row, NSUInteger idx, BOOL *stop) {
            if (row.isPlaylist) return;
            [items addObject:[NSURL fileURLWithPath:row.path]];
        }];
        if (items.count == 0) return;
        UIActivityViewController *vc = [[UIActivityViewController alloc] initWithActivityItems:items applicationActivities:nil];
        [YMHelpers configureSharePopover:vc sourceView:strongSelf.moreMenuButton];
        [strongSelf presentViewController:vc animated:YES completion:nil];
    }]];
    if (showAddToPlaylist) {
    [sheet addAction:[%c(YTActionSheetAction) actionWithTitle:[YMLibraryHelpers localizedText:@"DOWNLOAD_LIBRARY_ADD_TO_PLAYLIST" fallback:@"Add to playlist"]
                                                    iconImage:[YMHelpers symbolImageInCanvas:@"text.badge.plus" canvasSize:24 pointSize:22 weight:UIImageSymbolWeightMedium]
                                                        style:0
                                                      handler:^(__unused YTActionSheetAction *action) {
        [weakSelf showBulkPlaylistPickerForSelectedRows];
    }]];
    }
    }
    // Covers playlists too (not video-gated): locks/unlocks them and flags videos private or public.
    if (hasPublicItems) {
    [sheet addAction:[%c(YTActionSheetAction) actionWithTitle:[YMLibraryHelpers localizedText:@"DOWNLOAD_LIBRARY_MARK_PRIVATE" fallback:@"Mark as Private"]
                                                    iconImage:[YMHelpers symbolImageInCanvas:@"lock" canvasSize:24 pointSize:22 weight:UIImageSymbolWeightMedium]
                                                        style:0
                                                      handler:^(__unused YTActionSheetAction *action) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        NSArray *rows = [[strongSelf selectedRows] copy];
        [rows enumerateObjectsUsingBlock:^(YMLibraryRow *row, NSUInteger idx, BOOL *stop) {
            if (row.isPlaylist) { [strongSelf setLocked:YES forPlaylistID:row.playlistID]; return; }
            if (!row.isPrivate) [strongSelf togglePrivateForRow:row];
        }];
        [strongSelf exitSelectionMode];
    }]];
    }
    if (hasPrivateItems) {
    [sheet addAction:[%c(YTActionSheetAction) actionWithTitle:[YMLibraryHelpers localizedText:@"DOWNLOAD_LIBRARY_MARK_PUBLIC" fallback:@"Remove from Private"]
                                                    iconImage:[YMHelpers symbolImageInCanvas:@"lock.open" canvasSize:24 pointSize:22 weight:UIImageSymbolWeightMedium]
                                                        style:0
                                                      handler:^(__unused YTActionSheetAction *action) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        NSArray *rows = [[strongSelf selectedRows] copy];
        [rows enumerateObjectsUsingBlock:^(YMLibraryRow *row, NSUInteger idx, BOOL *stop) {
            if (row.isPlaylist) { [strongSelf setLocked:NO forPlaylistID:row.playlistID]; return; }
            if (row.isPrivate) [strongSelf togglePrivateForRow:row];
        }];
        [strongSelf exitSelectionMode];
    }]];
    }
    if (hasVideos) {
    [sheet addAction:[%c(YTActionSheetAction) actionWithTitle:LOC(@"LIBRARY_SAVE_THUMBNAIL")
                                                    iconImage:[YMHelpers symbolImageInCanvas:@"photo" canvasSize:24 pointSize:22 weight:UIImageSymbolWeightMedium]
                                                        style:0
                                                      handler:^(__unused YTActionSheetAction *action) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        NSMutableArray *images = [NSMutableArray array];
        [[strongSelf selectedRows] enumerateObjectsUsingBlock:^(YMLibraryRow *row, NSUInteger idx, BOOL *stop) {
            if (!row.isPlaylist && !row.isAudio && row.thumbnail) [images addObject:row.thumbnail];
        }];
        if (images.count == 0) return;
        YouModRequestPhotoAccess(^(BOOL granted) {
            if (!granted) { YouModSendError(LOC(@"PHOTO_ACCESS_DENINED")); return; }
            [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
                [images enumerateObjectsUsingBlock:^(UIImage *img, NSUInteger idx, BOOL *stop) {
                    [PHAssetChangeRequest creationRequestForAssetFromImage:img];
                }];
            } completionHandler:^(BOOL success, NSError *error) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    YouModShowPill(success ? LOC(@"SAVED_TO_PHOTOS") : (error.localizedDescription ?: LOC(@"SAVE_FAILED")), success);
                });
            }];
        });
    }]];
    }
    [sheet addAction:[%c(YTActionSheetAction) actionWithTitle:LOC(@"LIBRARY_DELETE")
                                                    iconImage:[YMHelpers symbolImageInCanvas:@"trash" canvasSize:24 pointSize:22 weight:UIImageSymbolWeightMedium]
                                                        style:0
                                                      handler:^(__unused YTActionSheetAction *action) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        NSArray *rows = [[strongSelf selectedRows] copy];
        NSMutableArray<NSString *> *playlistIDs = [NSMutableArray array];
        [rows enumerateObjectsUsingBlock:^(YMLibraryRow *row, NSUInteger idx, BOOL *stop) {
            // Playlists are removed from the playlist list; media rows delete their files.
            if (row.isPlaylist) {
                if (row.playlistID.length > 0) [playlistIDs addObject:row.playlistID];
                return;
            }
            NSURL *fileURL = [NSURL fileURLWithPath:row.path];
            [[NSFileManager defaultManager] removeItemAtURL:fileURL error:nil];
            [YMLibraryHelpers deleteThumbnailsForFile:fileURL];
            YMDeleteSidecarCaptionsForVideoURL(fileURL);
            [YMLibraryHelpers setMetadataForURL:fileURL entry:nil];
            [strongSelf.allRows removeObject:row];
        }];
        [strongSelf deletePlaylistsWithIDs:playlistIDs];
        [strongSelf exitSelectionMode];
    }]];
    [sheet presentFromView:self.moreMenuButton animated:YES completion:nil];
}

// Bulk variant: the chosen playlist becomes each selected media row's only playlist;
// tapping the one they all share takes them back out.
- (void)showBulkPlaylistPickerForSelectedRows {
    NSArray *playlists = [YMLibraryHelpers playlistsMatchingLockState:[self.selectedType isEqualToString:kYMLibraryTypePrivate]];
    if (playlists.count == 0) {
        YTAlertView *alert = [%c(YTAlertView) confirmationDialogWithAction:^{
            [self createPlaylistTappedWithCompletion:^(NSString *playlistID) {
                [[self selectedRows] enumerateObjectsUsingBlock:^(YMLibraryRow *r, NSUInteger idx, BOOL *stop) {
                    // Playlist rows have no file to modify; only media rows get membership.
                    if (r.isPlaylist || r.path.length == 0) return;
                    r.playlistIDs = @[playlistID];
                    NSMutableDictionary *metadata = [[YMLibraryHelpers metadataForURL:[NSURL fileURLWithPath:r.path]] mutableCopy];
                    metadata[@"playlists"] = @[playlistID];
                    [YMLibraryHelpers setMetadataForURL:[NSURL fileURLWithPath:r.path] entry:metadata];
                }];
                [self applyFiltersAndSort];
                YouModShowPill([YMLibraryHelpers localizedText:@"DOWNLOAD_LIBRARY_ADDED_TO_PLAYLIST" fallback:@"Added to playlist"], YES);
            }];
        } actionTitle:[YMLibraryHelpers localizedText:@"DOWNLOAD_LIBRARY_CREATE" fallback:@"Create"] cancelTitle:LOC(@"CANCEL")];
        alert.title = [YMLibraryHelpers localizedText:@"DOWNLOAD_LIBRARY_NO_PLAYLISTS" fallback:@"No playlists yet"];
        alert.subtitle = [YMLibraryHelpers localizedText:@"DOWNLOAD_LIBRARY_CREATE_PLAYLIST_FIRST" fallback:@"Create a playlist before adding downloads to it."];
        alert.shouldDismissOnBackgroundTap = YES;
        [alert show];
        return;
    }
    // Ticked when every selected media row already lives in the playlist.
    NSArray<YMLibraryRow *> *selectedRows = [self selectedRows];
    NSUInteger mediaCount = [selectedRows indexesOfObjectsPassingTest:^BOOL(YMLibraryRow *row, NSUInteger idx, BOOL *stop) {
        return !row.isPlaylist && row.path.length > 0;
    }].count;

    id parentResponder = self.hostParentResponder ?: self;
    YTDefaultSheetController *sheet = [%c(YTDefaultSheetController) sheetControllerWithParentResponder:parentResponder];
    [sheet addHeaderWithTitle:[YMLibraryHelpers localizedText:@"DOWNLOAD_LIBRARY_ADD_TO_PLAYLIST" fallback:@"Add to playlist"] subtitle:nil];
    __weak typeof(self) weakSelf = self;
    [playlists enumerateObjectsUsingBlock:^(NSDictionary *playlist, NSUInteger idx, BOOL *stop) {
        NSString *pid = playlist[@"id"] ?: @"";
        NSString *name = playlist[@"name"] ?: @"";
        BOOL allIn = [selectedRows indexOfObjectPassingTest:^BOOL(YMLibraryRow *row, NSUInteger i, BOOL *s) {
            return !row.isPlaylist && row.path.length > 0 && ![row.playlistIDs containsObject:pid];
        }] == NSNotFound;
        BOOL isCurrent = mediaCount > 0 && allIn;
        NSString *title = isCurrent ? [@"\u2713 " stringByAppendingString:name] : name;
        [sheet addAction:[%c(YTActionSheetAction) actionWithTitle:title
                                                        style:0
                                                      handler:^(__unused YTActionSheetAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [[strongSelf selectedRows] enumerateObjectsUsingBlock:^(YMLibraryRow *row, NSUInteger i, BOOL *s) {
                // Playlist rows have no file to modify; only media rows get membership.
                if (row.isPlaylist || row.path.length == 0) return;
                row.playlistIDs = isCurrent ? @[] : @[pid];
                NSMutableDictionary *metadata = [[YMLibraryHelpers metadataForURL:[NSURL fileURLWithPath:row.path]] mutableCopy];
                if (row.playlistIDs.count > 0) metadata[@"playlists"] = row.playlistIDs;
                else [metadata removeObjectForKey:@"playlists"];
                [YMLibraryHelpers setMetadataForURL:[NSURL fileURLWithPath:row.path] entry:metadata];
            }];
            [strongSelf applyFiltersAndSort];
            if (!isCurrent) YouModShowPill([YMLibraryHelpers localizedText:@"DOWNLOAD_LIBRARY_ADDED_TO_PLAYLIST" fallback:@"Added to playlist"], YES);
        }]];
    }];
    [sheet presentFromView:self.moreMenuButton animated:YES completion:nil];
}

// Rename dialog via a system alert: text field prefilled with the current name plus
// Cancel / Rename. The video ID suffix and file extension are preserved automatically.
- (void)presentRenameDialogForRow:(YMLibraryRow *)row {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:LOC(@"LIBRARY_RENAME_TITLE")
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = [YMLibraryHelpers displayTitleForFileName:row.path.lastPathComponent.stringByDeletingPathExtension];
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.spellCheckingType = UITextSpellCheckingTypeNo;
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"CANCEL") style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"LIBRARY_RENAME") style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
        UITextField *field = alert.textFields.firstObject;
        NSString *newBase = [field.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (newBase.length == 0) {
            YouModSendError(LOC(@"LIBRARY_RENAME_EMPTY"));
            return;
        }
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if ([strongSelf applyRename:newBase toRow:row]) {
            YouModSendSuccess(LOC(@"LIBRARY_RENAMED"));
            [strongSelf.collectionView reloadData];
        } else {
            YouModSendError(LOC(@"LIBRARY_RENAME_FAILED"));
        }
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

// Moves the media file (plus its sidecar thumbnail) and updates the row in place.
// Returns NO when the name didn't change or the file couldn't be moved.
- (BOOL)applyRename:(NSString *)newBase toRow:(YMLibraryRow *)row {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *directory = [row.path stringByDeletingLastPathComponent];
    NSString *videoID = [YMLibraryHelpers videoIDForFileName:row.path.lastPathComponent.stringByDeletingPathExtension];
    NSString *newBaseName = videoID ? [NSString stringWithFormat:@"%@ [%@]", newBase, videoID] : newBase;
    NSString *newPath = [[directory stringByAppendingPathComponent:newBaseName] stringByAppendingPathExtension:row.path.pathExtension];
    if (!newPath || [newPath isEqualToString:row.path]) return NO;
    if ([fm fileExistsAtPath:newPath]) return NO;

    if (![fm moveItemAtPath:row.path toPath:newPath error:nil]) return NO;
    NSURL *oldURL = [NSURL fileURLWithPath:row.path];
    NSURL *newURL = [NSURL fileURLWithPath:newPath];

    // Follow along with the sibling .jpg and drop the stale generated-thumb cache entry.
    // Shared with a same-basename sibling file: copy, don't move; never
    // overwrite a .jpg already owned by the target basename.
    NSString *oldSibling = [[row.path stringByDeletingPathExtension] stringByAppendingPathExtension:@"jpg"];
    NSString *newSibling = [[newPath stringByDeletingPathExtension] stringByAppendingPathExtension:@"jpg"];
    if ([fm fileExistsAtPath:oldSibling] && ![fm fileExistsAtPath:newSibling]) {
        if (YMDownloadBasenameHasOtherMediaFile(oldURL))
            [fm copyItemAtPath:oldSibling toPath:newSibling error:nil];
        else
            [fm moveItemAtPath:oldSibling toPath:newSibling error:nil];
    }
    [fm removeItemAtPath:[YMLibraryHelpers generatedThumbCacheURL:[NSURL fileURLWithPath:row.path]].path error:nil];

    YMMoveSidecarCaptionsForVideoURL(oldURL, newURL);
    NSDictionary *metadata = [YMLibraryHelpers metadataForURL:oldURL];
    if (metadata.count > 0) [YMLibraryHelpers setMetadataForURL:newURL entry:metadata];
    [YMLibraryHelpers setMetadataForURL:oldURL entry:nil];

    row.path = newPath;
    row.title = newBase;
    return YES;
}

- (void)openOriginalVideoForRow:(YMLibraryRow *)row {
    NSString *videoID = [YMLibraryHelpers videoIDForFileName:row.path.lastPathComponent.stringByDeletingPathExtension];
    NSURL *youtubeURL = videoID ? [NSURL URLWithString:[NSString stringWithFormat:@"youtube://%@", videoID]] : nil;
    if (!youtubeURL || ![[UIApplication sharedApplication] canOpenURL:youtubeURL]) {
        YouModSendError(LOC(@"LIBRARY_NO_VIDEO_ID"));
        return;
    }
    [[UIApplication sharedApplication] openURL:youtubeURL options:@{} completionHandler:nil];
}

- (void)saveThumbnailToPhotosForRow:(YMLibraryRow *)row {
    UIImage *image = row.thumbnail;
    if (!image || row.isAudio) {
        YouModSendError(LOC(@"NO_THUMBNAIL_FOUND"));
        return;
    }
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
                }
            });
        }];
    });
}

- (void)presentInfoForRow:(YMLibraryRow *)row {
    NSURL *fileURL = [NSURL fileURLWithPath:row.path];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *info = [YMLibraryHelpers mediaInfoStringForFile:fileURL bytes:row.bytes];
        dispatch_async(dispatch_get_main_queue(), ^{
            YTAlertView *alertView = [%c(YTAlertView) infoDialog];
            alertView.title = row.title;
            alertView.subtitle = info;
            alertView.shouldDismissOnBackgroundTap = YES;
            [alertView show];
        });
    });
}

- (void)deleteRow:(YMLibraryRow *)row {
    if (row.isPlaylist) {
        [self deletePlaylistsWithIDs:row.playlistID.length > 0 ? @[row.playlistID] : @[]];
        [self applyFiltersAndSort];
        return;
    }
    NSUInteger index = [self.rows indexOfObjectIdenticalTo:row];
    if (index == NSNotFound) return;
    NSIndexPath *indexPath = [NSIndexPath indexPathForItem:(NSInteger)index inSection:0];
    NSURL *fileURL = [NSURL fileURLWithPath:row.path];
    [[NSFileManager defaultManager] removeItemAtURL:fileURL error:nil];
    [YMLibraryHelpers deleteThumbnailsForFile:fileURL];
    YMDeleteSidecarCaptionsForVideoURL(fileURL);
    [YMLibraryHelpers setMetadataForURL:fileURL entry:nil];
    [self.allRows removeObject:row];
    [self.rows removeObjectAtIndex:indexPath.item];
    [self.collectionView deleteItemsAtIndexPaths:@[indexPath]];
    [self updateEmptyState];
}

@end

#pragma mark - Entry point

UIViewController *YouModDownloadLibraryViewController(id hostParentResponder) {
    YMLibraryViewController *vc = [YMLibraryViewController new];
    vc.hostParentResponder = hostParentResponder;
    return vc;
}
