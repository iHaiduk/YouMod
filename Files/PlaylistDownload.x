// Download a whole playlist without Premium.
//
// The native playlist download button is Premium-gated. This adds our own
// entry points on the playlist page (the native offline button when it is
// on a playlist page, plus a floating button) and feeds every video into
// the existing download queue (DownloadQueue.x), which already handles
// format mode, Wi-Fi-only, pause/cancel/retry and progress.
//
// Video list: the public playlist page (ytInitialData + browse
// continuation) gives the full list with titles for public playlists.
// Private playlists (Watch Later, Liked, own private) are not visible
// there, so we fall back to the videos already loaded on screen, harvested
// from the section renderers; titles then resolve per job in the queue.

#import "Headers.h"

static NSString *YMPLLoc(NSString *key, NSString *fallback) {
    NSString *s = LOC(key);
    return (s.length == 0 || [s isEqualToString:key]) ? fallback : s;
}

@interface YTInnerTubeCollectionViewController (YMPlaylistDownload)
- (NSString *)browseID;
@end

// Playlist pages browse "VL<playlistId>" (VLWL = Watch Later, VLLL = Liked).
static NSString *YMPlaylistIDForController(UIViewController *controller) {
    for (UIViewController *vc = controller; vc; vc = vc.parentViewController) {
        if (![vc isKindOfClass:%c(YTInnerTubeCollectionViewController)]) continue;
        if (![vc respondsToSelector:@selector(browseID)]) continue;
        NSString *browseID = [(YTInnerTubeCollectionViewController *)vc browseID];
        if ([browseID hasPrefix:@"VL"] && browseID.length > 2)
            return [browseID substringFromIndex:2];
    }
    return nil;
}

static YTInnerTubeCollectionViewController *YMPlaylistControllerForView(UIView *view) {
    for (UIViewController *vc = view._viewControllerForAncestor; vc; vc = vc.parentViewController) {
        if ([vc isKindOfClass:%c(YTInnerTubeCollectionViewController)] &&
            YMPlaylistIDForController(vc))
            return (YTInnerTubeCollectionViewController *)vc;
    }
    return nil;
}

#pragma mark - Harvest loaded videos (fallback)

static void YMHarvestVideoIDs(id object, NSMutableArray<NSString *> *out, NSMutableSet<NSString *> *seen, int depth) {
    if (!object || depth > 6) return;
    if ([object isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)object) YMHarvestVideoIDs(item, out, seen, depth + 1);
        return;
    }
    // Element renderers carry the thumbnail URL in their protobuf payload;
    // the video ID in it is the row's video (same trick as AiSList.x).
    if ([object respondsToSelector:@selector(data)]) {
        NSData *data = nil;
        @try { data = [object data]; } @catch (id ex) {}
        if ([data isKindOfClass:[NSData class]] && data.length) {
            NSString *text = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
            static NSRegularExpression *regex;
            static dispatch_once_t once;
            dispatch_once(&once, ^{
                regex = [NSRegularExpression regularExpressionWithPattern:@"i\\.ytimg\\.com/vi(?:_webp)?/([A-Za-z0-9_-]{11})/" options:0 error:nil];
            });
            for (NSTextCheckingResult *m in [regex matchesInString:text options:0 range:NSMakeRange(0, text.length)]) {
                NSString *videoID = [text substringWithRange:[m rangeAtIndex:1]];
                if (![seen containsObject:videoID]) { [seen addObject:videoID]; [out addObject:videoID]; }
            }
            return;
        }
    }
    for (NSString *key in @[@"contentsArray", @"itemsArray", @"content"]) {
        id value = nil;
        @try { value = [object valueForKey:key]; } @catch (id ex) {}
        if (value && value != object) YMHarvestVideoIDs(value, out, seen, depth + 1);
    }
}

static NSArray<NSDictionary *> *YMHarvestedVideos(NSArray *sections) {
    NSMutableArray<NSString *> *ids = [NSMutableArray array];
    YMHarvestVideoIDs(sections, ids, [NSMutableSet set], 0);
    NSMutableArray<NSDictionary *> *videos = [NSMutableArray array];
    for (NSString *videoID in ids) [videos addObject:@{@"videoID": videoID}];
    return videos;
}

#pragma mark - Public playlist page fetch

static NSString *YMTextFromRuns(id node) {
    if ([node isKindOfClass:[NSString class]]) return node;
    if (![node isKindOfClass:[NSDictionary class]]) return nil;
    NSString *simple = node[@"simpleText"];
    if ([simple isKindOfClass:[NSString class]]) return simple;
    NSMutableString *text = [NSMutableString string];
    for (id run in node[@"runs"]) {
        NSString *t = [run isKindOfClass:[NSDictionary class]] ? run[@"text"] : nil;
        if ([t isKindOfClass:[NSString class]]) [text appendString:t];
    }
    return text.length ? text : nil;
}

// Recursive walk collecting playlistVideoRenderer entries in order.
static void YMCollectPlaylistVideos(id node, NSMutableArray<NSDictionary *> *out, NSMutableSet<NSString *> *seen, NSString **continuation) {
    if ([node isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)node) YMCollectPlaylistVideos(item, out, seen, continuation);
        return;
    }
    if (![node isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *dict = node;
    NSDictionary *video = dict[@"playlistVideoRenderer"];
    if ([video isKindOfClass:[NSDictionary class]]) {
        NSString *videoID = video[@"videoId"];
        if ([videoID isKindOfClass:[NSString class]] && videoID.length == 11 && ![seen containsObject:videoID]) {
            [seen addObject:videoID];
            NSMutableDictionary *entry = [NSMutableDictionary dictionaryWithObject:videoID forKey:@"videoID"];
            NSString *title = YMTextFromRuns(video[@"title"]);
            if (title.length) entry[@"title"] = title;
            NSString *channel = YMTextFromRuns(video[@"shortBylineText"]) ?: YMTextFromRuns(video[@"longBylineText"]);
            if (channel.length) entry[@"channel"] = channel;
            NSArray *thumbs = video[@"thumbnail"][@"thumbnails"];
            NSString *thumb = [thumbs.lastObject isKindOfClass:[NSDictionary class]] ? thumbs.lastObject[@"url"] : nil;
            if ([thumb isKindOfClass:[NSString class]] && thumb.length) entry[@"thumbnailURL"] = thumb;
            [out addObject:entry];
        }
    }
    NSDictionary *cont = dict[@"continuationItemRenderer"][@"continuationEndpoint"][@"continuationCommand"];
    NSString *token = [cont isKindOfClass:[NSDictionary class]] ? cont[@"token"] : nil;
    if ([token isKindOfClass:[NSString class]] && token.length) *continuation = token;
    for (id value in dict.allValues) YMCollectPlaylistVideos(value, out, seen, continuation);
}

static NSString *YMPlaylistNameFromData(NSDictionary *data) {
    NSString *name = data[@"metadata"][@"playlistMetadataRenderer"][@"title"];
    if ([name isKindOfClass:[NSString class]] && name.length) return name;
    // header.playlistHeaderRenderer.title / pageHeaderRenderer variants
    NSMutableArray *stack = [NSMutableArray arrayWithObject:data];
    while (stack.count) {
        id node = stack.lastObject; [stack removeLastObject];
        if ([node isKindOfClass:[NSArray class]]) { [stack addObjectsFromArray:node]; continue; }
        if (![node isKindOfClass:[NSDictionary class]]) continue;
        for (NSString *key in @[@"playlistHeaderRenderer", @"playlistSidebarPrimaryInfoRenderer"]) {
            NSDictionary *header = node[key];
            if ([header isKindOfClass:[NSDictionary class]]) {
                NSString *title = YMTextFromRuns(header[@"title"]);
                if (title.length) return title;
            }
        }
        [stack addObjectsFromArray:((NSDictionary *)node).allValues];
    }
    return nil;
}

// Balanced-brace JSON object after a marker in the page HTML.
static NSDictionary *YMJSONAfterMarker(NSString *html, NSString *marker) {
    NSRange range = [html rangeOfString:marker];
    if (range.location == NSNotFound) return nil;
    NSUInteger start = [html rangeOfString:@"{" options:0
                                     range:NSMakeRange(NSMaxRange(range), html.length - NSMaxRange(range))].location;
    if (start == NSNotFound) return nil;
    int depth = 0; BOOL inString = NO, escaped = NO;
    for (NSUInteger i = start; i < html.length; i++) {
        unichar c = [html characterAtIndex:i];
        if (inString) {
            if (escaped) escaped = NO;
            else if (c == '\\') escaped = YES;
            else if (c == '"') inString = NO;
            continue;
        }
        if (c == '"') inString = YES;
        else if (c == '{') depth++;
        else if (c == '}' && --depth == 0) {
            NSData *json = [[html substringWithRange:NSMakeRange(start, i - start + 1)] dataUsingEncoding:NSUTF8StringEncoding];
            id parsed = [NSJSONSerialization JSONObjectWithData:json options:0 error:nil];
            return [parsed isKindOfClass:[NSDictionary class]] ? parsed : nil;
        }
    }
    return nil;
}

static NSString *YMPageValue(NSString *html, NSString *key) {
    NSString *marker = [NSString stringWithFormat:@"\"%@\":\"", key];
    NSRange range = [html rangeOfString:marker];
    if (range.location == NSNotFound) return nil;
    NSUInteger start = NSMaxRange(range);
    NSRange end = [html rangeOfString:@"\"" options:0 range:NSMakeRange(start, html.length - start)];
    return end.location == NSNotFound ? nil : [html substringWithRange:NSMakeRange(start, end.location - start)];
}

static void YMFetchContinuation(NSString *token, NSString *apiKey, NSDictionary *context,
                                NSMutableArray<NSDictionary *> *videos, NSMutableSet<NSString *> *seen,
                                int pagesLeft, void (^done)(BOOL complete)) {
    if (!token.length) { done(YES); return; }
    if (!apiKey.length || pagesLeft <= 0 || videos.count >= 1000) { done(NO); return; }
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:
        @"https://www.youtube.com/youtubei/v1/browse?key=%@&prettyPrint=false", apiKey]];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = @"POST";
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    NSDictionary *body = @{@"context": context ?: @{@"client": @{@"clientName": @"WEB", @"clientVersion": @"2.20241201.00.00"}},
                           @"continuation": token};
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    [[NSURLSession.sharedSession dataTaskWithRequest:request
                                   completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSString *next = nil;
        BOOL ok = NO;
        if (data.length && !error) {
            id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if (json) { YMCollectPlaylistVideos(json, videos, seen, &next); ok = YES; }
        }
        if (next && ![next isEqualToString:token])
            YMFetchContinuation(next, apiKey, context, videos, seen, pagesLeft - 1, done);
        else done(ok && !next);
    }] resume];
}

// completion(videos, playlistName, complete) on the main queue. complete=NO
// means only the on-screen (loaded) videos could be collected.
static void YMResolvePlaylistFetched(NSString *playlistID, NSArray<NSDictionary *> *harvested,
                              void (^completion)(NSArray<NSDictionary *> *videos, NSString *name, BOOL complete));
static void YMResolvePlaylist(NSString *playlistID, YTInnerTubeCollectionViewController *controller,
                              void (^completion)(NSArray<NSDictionary *> *videos, NSString *name, BOOL complete)) {
    // Snapshot the renderers on the main queue, regex-harvest off it:
    // a long playlist's protobuf payloads are not main-thread work.
    NSArray *sections = nil;
    @try { sections = [controller valueForKey:@"_sectionRenderers"]; } @catch (id ex) {}
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray<NSDictionary *> *harvested = YMHarvestedVideos(sections);
        dispatch_async(dispatch_get_main_queue(), ^{
            YMResolvePlaylistFetched(playlistID, harvested, completion);
        });
    });
}

static void YMResolvePlaylistFetched(NSString *playlistID, NSArray<NSDictionary *> *harvested,
                              void (^completion)(NSArray<NSDictionary *> *videos, NSString *name, BOOL complete)) {
    BOOL special = [playlistID isEqualToString:@"WL"] || [playlistID isEqualToString:@"LL"];
    if (special || playlistID.length == 0) { completion(harvested, nil, NO); return; }

    NSString *page = [NSString stringWithFormat:@"https://www.youtube.com/playlist?list=%@&hl=en", playlistID];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:page]];
    [request setValue:@"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0 Safari/537.36"
        forHTTPHeaderField:@"User-Agent"];
    [request setValue:@"en-US,en;q=0.9" forHTTPHeaderField:@"Accept-Language"];
    [[NSURLSession.sharedSession dataTaskWithRequest:request
                                   completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSString *html = data.length ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
        NSDictionary *initial = html.length ? YMJSONAfterMarker(html, @"var ytInitialData =") : nil;
        NSMutableArray<NSDictionary *> *videos = [NSMutableArray array];
        NSMutableSet<NSString *> *seen = [NSMutableSet set];
        NSString *continuation = nil;
        if (initial) YMCollectPlaylistVideos(initial, videos, seen, &continuation);
        NSString *name = initial ? YMPlaylistNameFromData(initial) : nil;
        void (^finish)(BOOL complete) = ^(BOOL complete) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (videos.count == 0) { completion(harvested, name, NO); return; }
                // Anything on screen the page fetch missed (e.g. unavailable
                // entries the web page hides) still goes in, at the end.
                for (NSDictionary *entry in harvested)
                    if (![seen containsObject:entry[@"videoID"]]) [videos addObject:entry];
                completion(videos, name, complete);
            });
        };
        if (continuation && videos.count) {
            NSDictionary *context = YMJSONAfterMarker(html, @"\"INNERTUBE_CONTEXT\":");
            YMFetchContinuation(continuation, YMPageValue(html, @"INNERTUBE_API_KEY"), context,
                                videos, seen, 20, finish);
        } else finish(!continuation);
    }] resume];
}

#pragma mark - Entry points

static void YMStartPlaylistDownload(YTInnerTubeCollectionViewController *controller) {
    NSString *playlistID = YMPlaylistIDForController(controller);
    if (!playlistID) return;
    YouModSendToast(YMPLLoc(@"PLAYLIST_DOWNLOAD_LOADING", @"Loading playlist…"));
    __weak YTInnerTubeCollectionViewController *weakController = controller;
    YMResolvePlaylist(playlistID, controller, ^(NSArray<NSDictionary *> *videos, NSString *name, BOOL complete) {
        if (videos.count == 0) {
            YouModSendError(YMPLLoc(@"PLAYLIST_DOWNLOAD_EMPTY",
                @"No videos found. Scroll the playlist to load its videos, then try again."));
            return;
        }
        NSString *fallback = [playlistID isEqualToString:@"WL"]
            ? YMPLLoc(@"PLAYLIST_DOWNLOAD_WATCH_LATER", @"Watch Later")
            : [playlistID isEqualToString:@"LL"]
                ? YMPLLoc(@"PLAYLIST_DOWNLOAD_LIKED", @"Liked videos")
                : YMPLLoc(@"PLAYLIST_DOWNLOAD_NAME", @"Playlist");
        YMDownloadQueueAddPlaylist(videos, name.length ? name : fallback, complete,
                                   weakController ?: [YMHelpers topViewController:nil]);
    });
}

// Native offline button tapped on a playlist page: ours instead of the
// Premium upsell. Returns NO when the button is not on a playlist page.
BOOL YMPlaylistDownloadHandleButton(UIView *view) {
    if (!IS_ENABLED(DownloadManager)) return NO;
    // Only the playlist header's offline button, not a video row's menu
    // download item (its source view is the row's more button).
    if (![view.accessibilityIdentifier isEqualToString:@"id.ui.add_to.offline.button"]) return NO;
    YTInnerTubeCollectionViewController *controller = YMPlaylistControllerForView(view);
    if (!controller) return NO;
    YMStartPlaylistDownload(controller);
    return YES;
}

@interface YMPlaylistDownloadButton : UIButton
@property (nonatomic, weak) YTInnerTubeCollectionViewController *controller;
@end
@implementation YMPlaylistDownloadButton
@end

%hook YTInnerTubeCollectionViewController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    static const void *kButtonKey = &kButtonKey;
    YMPlaylistDownloadButton *button = objc_getAssociatedObject(self, kButtonKey);
    if (!IS_ENABLED(DownloadManager) || !YMPlaylistIDForController(self)) {
        [button removeFromSuperview];
        return;
    }
    if (!button) {
        button = [YMPlaylistDownloadButton buttonWithType:UIButtonTypeCustom];
        button.controller = self;
        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:20 weight:UIImageSymbolWeightSemibold];
        [button setImage:[UIImage systemImageNamed:@"arrow.down.circle.fill" withConfiguration:cfg]
                forState:UIControlStateNormal];
        button.tintColor = UIColor.whiteColor;
        button.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.55];
        button.layer.cornerRadius = 24;
        button.accessibilityLabel = YMPLLoc(@"PLAYLIST_DOWNLOAD", @"Download playlist");
        [button addTarget:self action:@selector(ymDownloadPlaylistTapped:) forControlEvents:UIControlEventTouchUpInside];
        button.translatesAutoresizingMaskIntoConstraints = NO;
        objc_setAssociatedObject(self, kButtonKey, button, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (button.superview != self.view) {
        [self.view addSubview:button];
        [NSLayoutConstraint activateConstraints:@[
            [button.widthAnchor constraintEqualToConstant:48],
            [button.heightAnchor constraintEqualToConstant:48],
            [button.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-16],
            [button.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-16],
        ]];
    }
    [self.view bringSubviewToFront:button];
}
%new
- (void)ymDownloadPlaylistTapped:(UIButton *)sender {
    YMPlaylistDownloadButton *button = (YMPlaylistDownloadButton *)sender;
    YMStartPlaylistDownload(button.controller ?: self);
}
%end
