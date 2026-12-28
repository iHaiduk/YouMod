// DualCaptions.x — both caption rows drawn by our own overlay.
//
// The original track (bottom) and the translated track (top, fetched with
// &tlang=<target> or a real track in the target language) are parsed from
// VTT cues and drawn in identical overlay labels: same style settings,
// each row independently draggable. While our original row is active the
// native caption render is hidden so there is no duplicate; if the
// original cues cannot be fetched (live, network), the native render
// stays visible as the fallback. Regular videos only: Shorts have their
// own caption surface and no room for a second row.
#import "Headers.h"

@interface YMDualWord : NSObject
@property (nonatomic, assign) NSTimeInterval start;  // -1 = interpolate in cue
@property (nonatomic, copy) NSString *text;
@end
@implementation YMDualWord
@end

@interface YMDualCue : NSObject
@property (nonatomic, assign) NSTimeInterval start;
@property (nonatomic, assign) NSTimeInterval end;
@property (nonatomic, copy) NSString *text;
@property (nonatomic, strong) NSArray<YMDualWord *> *words;
@end
@implementation YMDualCue
@end

@interface YMDualCaptionLabel : UILabel
@property (nonatomic, strong) NSArray<NSLayoutConstraint *> *ymConstraints;
@property (nonatomic, copy) NSString *ymManualXKey;
@property (nonatomic, copy) NSString *ymManualYKey;
@property (nonatomic, copy) NSString *ymLayoutSignature;
@property (nonatomic, assign) BOOL ymDragging;
@property (nonatomic, copy) NSString *ymHighlightKey;
@property (nonatomic, assign) CGPoint ymDragStartTouch;
@property (nonatomic, assign) CGPoint ymDragStartCenter;
@property (nonatomic, assign) BOOL ymMoved;
@end
@implementation YMDualCaptionLabel
// One recognizer grabs and drags. The old design enabled a separate pan
// recognizer from the long-press Began handler, but a recognizer enabled
// mid-touch never joins that touch sequence, so the row scaled up and
// then never moved. The tick also rebuilt the preset constraints while
// dragging (they were nilled), snapping the row back.
- (void)ymDualHold:(UILongPressGestureRecognizer *)hold {
    UIView *playerView = self.superview;
    if (hold.state == UIGestureRecognizerStateBegan) {
        if (!playerView) return;
        self.ymDragging = YES;
        self.ymMoved = NO;
        self.ymDragStartTouch = [hold locationInView:playerView];
        self.ymDragStartCenter = self.center;
        // Free the row from its preset/manual constraints while dragging;
        // the tick rebuilds them from the saved fractions on release.
        // translatesAutoresizingMaskIntoConstraints must go back to YES
        // for the drag: with it NO and no constraints, the next layout
        // pass (the caption tick runs constantly) lays the label out at
        // origin 0,0 — the row visibly jumps to the top-left corner on
        // the first movement.
        CGRect frame = self.frame;
        [NSLayoutConstraint deactivateConstraints:self.ymConstraints ?: @[]];
        self.ymConstraints = nil;
        self.ymLayoutSignature = nil;
        self.translatesAutoresizingMaskIntoConstraints = YES;
        self.frame = frame;
        self.transform = CGAffineTransformMakeScale(1.06, 1.06);
        [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
    } else if (hold.state == UIGestureRecognizerStateChanged) {
        if (!playerView || !self.ymDragging) return;
        self.ymMoved = YES;
        CGPoint touch = [hold locationInView:playerView];
        CGPoint center = CGPointMake(
            self.ymDragStartCenter.x + touch.x - self.ymDragStartTouch.x,
            self.ymDragStartCenter.y + touch.y - self.ymDragStartTouch.y);
        UIEdgeInsets safe = playerView.safeAreaInsets;
        CGFloat halfW = self.bounds.size.width / 2, halfH = self.bounds.size.height / 2;
        CGFloat minX = safe.left + halfW + 4;
        CGFloat maxX = playerView.bounds.size.width - safe.right - halfW - 4;
        CGFloat minY = safe.top + halfH + 4;
        CGFloat maxY = playerView.bounds.size.height - safe.bottom - halfH - 4;
        // A row wider/taller than the safe area centers instead of
        // clamping past the opposite edge.
        center.x = maxX < minX ? playerView.bounds.size.width / 2
                               : MIN(MAX(center.x, minX), maxX);
        center.y = maxY < minY ? playerView.bounds.size.height / 2
                               : MIN(MAX(center.y, minY), maxY);
        self.center = center;
    } else if (hold.state == UIGestureRecognizerStateEnded ||
               hold.state == UIGestureRecognizerStateCancelled) {
        // Cleanup first: the label may have left the hierarchy mid-drag,
        // and a stuck ymDragging would freeze the row forever.
        self.transform = CGAffineTransformIdentity;
        BOOL wasDragging = self.ymDragging;
        BOOL moved = self.ymMoved;
        CGPoint center = self.center;
        self.ymDragging = NO;   // tick rebuilds constraints now
        // translatesAutoresizingMaskIntoConstraints stays YES until
        // YMDualEnsureRow rebuilds the constraints: flipping it back
        // here would leave the row with no constraints at all until
        // the next tick (which never comes while paused), and a
        // layout pass in between would snap it to origin 0,0 again.
        if (wasDragging && moved && hold.state == UIGestureRecognizerStateEnded && playerView) {
            NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
            CGFloat fx = center.x / MAX(playerView.bounds.size.width, 1);
            CGFloat fy = center.y / MAX(playerView.bounds.size.height, 1);
            [defaults setFloat:MIN(MAX(fx, 0), 1) forKey:self.ymManualXKey];
            [defaults setFloat:MIN(MAX(fy, 0), 1) forKey:self.ymManualYKey];
        }
    }
}
- (void)drawTextInRect:(CGRect)rect {
    [super drawTextInRect:UIEdgeInsetsInsetRect(rect, UIEdgeInsetsMake(3, 8, 3, 8))];
}
- (CGSize)intrinsicContentSize {
    CGSize size = [super intrinsicContentSize];
    return CGSizeMake(size.width + 16, size.height + 6);
}
@end

static YMDualCaptionLabel *YMDualLabel;          // translation row (top)
static YMDualCaptionLabel *YMDualOriginalLabel;  // original row (bottom)
static NSArray<YMDualCue *> *YMDualCues;
static NSArray<YMDualCue *> *YMDualOriginalCues;
static BOOL YMDualOriginalOff;      // original row turned off in our menu
static BOOL YMDualNativeHidden;     // we hid the native caption render
static __weak UIView *YMDualNativeCaptionView;
static NSString *YMDualVideoID;
static NSString *YMDualTargetLang;
static NSString *YMDualOriginalLang;
static NSUInteger YMDualFetchGeneration;
static NSTimeInterval YMDualLastTick;
static BOOL YMDualSuspended = YES;  // both rows off until CC / default-on
static BOOL YMDualOwnTrackChange;   // our menu changing the native track
static BOOL YMDualFetchInFlight;
static NSTimeInterval YMDualLastFetchAttempt;
static BOOL YMDualWasEnabled;
static BOOL YMDualWasByDefault;
static BOOL YMDualUserEnabled;      // user pressed CC / used the menu this video
static NSString *YMDualDefaultVideoID;  // video the default state was applied to
static NSTimeInterval YMDualVideoActivatedAt;
static BOOL YMDualStateSeeded;
static BOOL YMDualDefaultTrackPicked;

static NSString *YMDualBaseLang(NSString *code) {
    return [[code componentsSeparatedByString:@"-"].firstObject lowercaseString] ?: @"";
}

// No default translation language: nothing picked = no second row.
// (codesForKey: would default to English, so read the defaults directly.)
static NSString *YMDualTargetLanguage(void) {
    NSArray *picked = [[NSUserDefaults standardUserDefaults] arrayForKey:DualCaptionLangs];
    NSString *code = [picked.firstObject isKindOfClass:[NSString class]] ? picked.firstObject : nil;
    return code.length > 0 ? code : nil;
}

static NSInteger YMDualPosition(void) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    // Default preset is the top of the screen; bottom stays an option.
    return [defaults objectForKey:DualCaptionPosition] ? INTFORVAL(DualCaptionPosition) : 1;
}

static BOOL YMDualManualPosition(NSString *xKey, NSString *yKey, CGFloat *x, CGFloat *y) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if (![defaults objectForKey:xKey] || ![defaults objectForKey:yKey]) return NO;
    *x = [defaults floatForKey:xKey];
    *y = [defaults floatForKey:yKey];
    return YES;
}

// Hide/restore the native caption render. Only hidden while our original
// row actually has cues; every other path restores it (fallback).
static void YMDualSetNativeHidden(YTPlayerViewController *player, BOOL hidden) {
    UIView *captionView = nil;
    @try {
        id overlay = [player activeVideoPlayerOverlay];
        captionView = [[overlay valueForKey:@"_captionOverlayViewController"] view];
    } @catch (id ex) {}
    if (captionView && captionView != [player playerView]) {
        if (YMDualNativeCaptionView && YMDualNativeCaptionView != captionView)
            YMDualNativeCaptionView.alpha = 1;   // never leave a stale view hidden
        YMDualNativeCaptionView = captionView;
        captionView.alpha = hidden ? 0 : 1;
        captionView.transform = CGAffineTransformIdentity;
        YMDualNativeHidden = hidden;
    } else if (!hidden && YMDualNativeHidden) {
        YMDualNativeCaptionView.alpha = 1;
        YMDualNativeHidden = NO;
    }
}

static NSTimeInterval YMDualParseTime(NSString *stamp) {
    // VTT: HH:MM:SS.mmm or MM:SS.mmm
    NSArray<NSString *> *parts = [stamp componentsSeparatedByString:@":"];
    NSTimeInterval total = 0;
    for (NSString *part in parts) total = total * 60 + part.doubleValue;
    return total;
}

static NSArray<YMDualCue *> *YMDualParseVTT(NSString *vtt) {
    NSMutableArray<YMDualCue *> *cues = [NSMutableArray array];
    NSRegularExpression *tags = [NSRegularExpression regularExpressionWithPattern:@"<[^>]+>" options:0 error:nil];
    NSArray<NSString *> *blocks = [vtt componentsSeparatedByString:@"\n\n"];
    for (NSString *block in blocks) {
        NSArray<NSString *> *lines = [block componentsSeparatedByString:@"\n"];
        NSUInteger timing = NSNotFound;
        for (NSUInteger i = 0; i < lines.count; i++) {
            if ([lines[i] containsString:@" --> "]) { timing = i; break; }
        }
        if (timing == NSNotFound) continue;
        NSArray<NSString *> *stamps = [lines[timing] componentsSeparatedByString:@" --> "];
        if (stamps.count < 2) continue;
        NSMutableArray<NSString *> *textLines = [NSMutableArray array];
        NSMutableArray<YMDualWord *> *words = [NSMutableArray array];
        NSRegularExpression *wordTime = [NSRegularExpression
            regularExpressionWithPattern:@"<([0-9:.]+)>" options:0 error:nil];
        for (NSUInteger i = timing + 1; i < lines.count; i++) {
            NSString *raw = lines[i];
            // Word timings where the track has them (auto captions embed
            // <00:00:01.000>word); manual tracks get start=-1 and the
            // highlight interpolates inside the cue by word length.
            NSTimeInterval pendingStart = -1;
            NSUInteger cursor = 0;
            for (NSTextCheckingResult *match in [wordTime matchesInString:raw options:0
                                                                    range:NSMakeRange(0, raw.length)]) {
                NSString *before = [tags stringByReplacingMatchesInString:
                    [raw substringWithRange:NSMakeRange(cursor, match.range.location - cursor)]
                    options:0 range:NSMakeRange(0, match.range.location - cursor) withTemplate:@""];
                for (NSString *token in [before componentsSeparatedByCharactersInSet:
                        NSCharacterSet.whitespaceCharacterSet]) {
                    if (token.length == 0) continue;
                    YMDualWord *word = [YMDualWord new];
                    word.start = pendingStart;
                    word.text = token;
                    [words addObject:word];
                    pendingStart = -1;
                }
                pendingStart = YMDualParseTime([raw substringWithRange:[match rangeAtIndex:1]]);
                cursor = NSMaxRange(match.range);
            }
            NSString *tail = [tags stringByReplacingMatchesInString:
                [raw substringFromIndex:cursor] options:0
                range:NSMakeRange(0, raw.length - cursor) withTemplate:@""];
            for (NSString *token in [tail componentsSeparatedByCharactersInSet:
                    NSCharacterSet.whitespaceCharacterSet]) {
                if (token.length == 0) continue;
                YMDualWord *word = [YMDualWord new];
                word.start = pendingStart;
                word.text = token;
                [words addObject:word];
                pendingStart = -1;
            }
            NSString *line = [tags stringByReplacingMatchesInString:raw options:0
                                                               range:NSMakeRange(0, raw.length)
                                                        withTemplate:@""];
            line = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            if (line.length > 0) [textLines addObject:line];
        }
        if (textLines.count == 0) continue;
        YMDualCue *cue = [YMDualCue new];
        cue.start = YMDualParseTime([stamps[0] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]);
        NSString *endStamp = [stamps[1] componentsSeparatedByString:@" "].firstObject;
        cue.end = YMDualParseTime(endStamp);
        cue.text = [textLines componentsJoinedByString:@"\n"];
        cue.words = words;
        [cues addObject:cue];
    }
    // Cue lookup assumes start order; downloaded VTT is sorted, but a
    // hand-copied sidecar may not be.
    [cues sortUsingComparator:^NSComparisonResult(YMDualCue *a, YMDualCue *b) {
        return a.start < b.start ? NSOrderedAscending
            : a.start > b.start ? NSOrderedDescending : NSOrderedSame;
    }];
    return cues;
}

static void YMDualHideRow(YMDualCaptionLabel *label) {
    if (label.ymDragging) return;   // cue gap must not hide a row mid-drag
    label.hidden = YES;
    label.text = nil;
    label.ymHighlightKey = nil;
}

static void YMDualHide(void) {
    YMDualHideRow(YMDualLabel);
    YMDualHideRow(YMDualOriginalLabel);
}

static void YMDualReset(void) {
    YMDualFetchGeneration++;
    YMDualFetchInFlight = NO;  // stale completion must not block new fetches
    YMDualCues = nil;
    YMDualOriginalCues = nil;
    YMDualVideoID = nil;
    YMDualTargetLang = nil;
    YMDualOriginalLang = nil;
    YMDualHide();
    // Native render back until the new original cues prove themselves.
    if (YMDualNativeHidden) {
        YMDualNativeCaptionView.alpha = 1;
        YMDualNativeHidden = NO;
    }
}

static BOOL YMDualByDefault(void) { return IS_ENABLED(CaptionsByDefault); }

// Captions held off for this video by the default-off setting, waiting
// for the user to press CC. Player.x checks this before auto-selecting
// a preferred-language track on a new video.
BOOL YMCaptionsSuppressedByDefault(void) {
    return !YMDualByDefault() && YMDualSuspended && !YMDualUserEnabled;
}

static void YMDualClearNativeTrack(YTPlayerViewController *player) {
    @try {
        if ([player.activeVideo activeCaptionTrack]) {
            YMDualOwnTrackChange = YES;
            [player.activeVideo setActiveCaptionTrack:nil source:0];
            YMDualOwnTrackChange = NO;
        }
    } @catch (id ex) { YMDualOwnTrackChange = NO; }
}

// Root cause of "captions on every video": the dual-captions toggle and
// the picked languages persist, and nothing reset the shown state per
// video — the tick fetched and drew both rows (auto-picking a native
// track when none was active) on every new video. Apply the default
// per video instead: off unless the setting says otherwise, CC or the
// captions menu turns them on for this video only.
// Seed the transition detectors with the persisted settings once, so
// the first tick after launch does not read "dual captions were
// already on" as "just turned on in Settings" and undo the default.
static void YMDualSeedState(void) {
    if (YMDualStateSeeded) return;
    YMDualStateSeeded = YES;
    YMDualWasEnabled = IS_ENABLED(DualCaptions);
    YMDualWasByDefault = YMDualByDefault();
}

static void YMDualApplyDefault(YTPlayerViewController *player, NSString *videoID) {
    YMDualSeedState();
    YMDualDefaultVideoID = [videoID copy];
    YMDualVideoActivatedAt = [NSDate timeIntervalSinceReferenceDate];
    YMDualUserEnabled = NO;
    YMDualDefaultTrackPicked = NO;
    if (YMDualByDefault()) {
        YMDualSuspended = NO;
        YMDualUserEnabled = YES;
        return;
    }
    YMDualSuspended = YES;
    YMDualHide();
    // Clear the native track too, so the CC button itself is off and
    // the first press turns captions on (not off), and hide the native
    // render until then.
    YMDualClearNativeTrack(player);
    YMDualSetNativeHidden(player, YES);
}

// Timedtext URL of the track picked as the original row.
static NSURL *YMDualOriginalCaptionURL(YTPlayerViewController *player) {
    NSArray<YMCaptionTrack *> *tracks = nil;
    @try { tracks = YMCaptionTracksFromPlayer(player); } @catch (id ex) {}
    if (tracks.count == 0) return nil;
    NSString *originalLang = nil;
    @try { originalLang = [[player.activeVideo activeCaptionTrack] languageCode]; } @catch (id ex) {}
    for (YMCaptionTrack *track in tracks)
        if ([track.languageCode isEqualToString:originalLang])
            return [NSURL URLWithString:track.vttURL];
    for (YMCaptionTrack *track in tracks)
        if ([YMDualBaseLang(track.languageCode) isEqualToString:YMDualBaseLang(originalLang)])
            return [NSURL URLWithString:track.vttURL];
    return nil;
}

// Pick the timedtext URL for the translated row: a real track in the target
// language if the video has one (and another track exists for the original
// row), otherwise the original track with &tlang= auto-translation.
static NSURL *YMDualCaptionURL(YTPlayerViewController *player, NSString *target) {
    NSArray<YMCaptionTrack *> *tracks = nil;
    @try { tracks = YMCaptionTracksFromPlayer(player); } @catch (id ex) {}
    if (tracks.count == 0) return nil;
    YMCaptionTrack *targetTrack = nil;
    YMCaptionTrack *baseTrack = nil;
    NSString *originalLang = nil;
    @try { originalLang = [[player.activeVideo activeCaptionTrack] languageCode]; } @catch (id ex) {}
    for (YMCaptionTrack *track in tracks) {
        if ([YMDualBaseLang(track.languageCode) isEqualToString:YMDualBaseLang(target)]) {
            if (!targetTrack) targetTrack = track;
        } else if ([YMDualBaseLang(track.languageCode) isEqualToString:YMDualBaseLang(originalLang)]) {
            baseTrack = track;
        } else if (!baseTrack) {
            baseTrack = track;
        }
    }
    for (YMCaptionTrack *track in tracks)
        if ([track.languageCode isEqualToString:originalLang]) { baseTrack = track; break; }
    if (!baseTrack) return nil; // only the target language exists; original row already shows it
    if (targetTrack) return [NSURL URLWithString:targetTrack.vttURL];
    NSString *url = [NSString stringWithFormat:@"%@&tlang=%@", baseTrack.vttURL, target];
    return [NSURL URLWithString:url];
}

static void YMDualFetchCues(NSURL *url, NSUInteger generation, BOOL original) {
    if (!url) return;
    [[[NSURLSession sharedSession] dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation == YMDualFetchGeneration) YMDualFetchInFlight = NO;
        });
        NSInteger status = [(NSHTTPURLResponse *)response statusCode];
        if (error || data.length == 0 || (status != 0 && status != 200)) return;
        NSString *vtt = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (vtt.length == 0) return;
        NSArray<YMDualCue *> *cues = YMDualParseVTT(vtt);
        if (cues.count == 0) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != YMDualFetchGeneration) return;
            if (original) YMDualOriginalCues = cues;
            else YMDualCues = cues;
        });
    }] resume];
}

static void YMDualFetch(YTPlayerViewController *player) {
    if (!IS_ENABLED(DualCaptions) || YMDualSuspended) return;
    NSString *videoID = nil;
    @try { videoID = [player contentVideoID] ?: [player currentVideoID]; } @catch (id ex) {}
    NSString *target = YMDualTargetLanguage();
    NSString *original = nil;
    @try { original = [[player.activeVideo activeCaptionTrack] languageCode]; } @catch (id ex) {}
    if (videoID.length == 0) return;
    BOOL sameVideo = [videoID isEqualToString:YMDualVideoID] &&
        [YMDualBaseLang(original) isEqualToString:YMDualBaseLang(YMDualOriginalLang)] &&
        ((target == nil && YMDualTargetLang == nil) || [target isEqualToString:YMDualTargetLang]);
    BOOL originalDone = YMDualOriginalOff || YMDualOriginalCues || original.length == 0;
    BOOL translationDone = !target || YMDualCues;
    if (sameVideo && originalDone && translationDone) return;
    // One attempt at a time, retries backed off: the tick must never
    // storm timedtext or invalidate its own in-flight answers.
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (YMDualFetchInFlight) return;
    if (sameVideo && now - YMDualLastFetchAttempt < 15) return;
    NSURL *originalURL = (!sameVideo || !originalDone) && !YMDualOriginalOff
        ? YMDualOriginalCaptionURL(player) : nil;
    NSURL *translationURL = (!sameVideo || !translationDone) && target
        ? YMDualCaptionURL(player, target) : nil;
    if (!originalURL && !translationURL) {
        if (!sameVideo) YMDualReset();
        YMDualLastFetchAttempt = now;
        return;
    }
    if (!sameVideo) {
        YMDualCues = nil;
        YMDualOriginalCues = nil;
    }
    YMDualVideoID = [videoID copy];
    YMDualTargetLang = [target copy];
    YMDualOriginalLang = [original copy];
    NSUInteger generation = ++YMDualFetchGeneration;
    YMDualFetchInFlight = YES;
    YMDualLastFetchAttempt = now;
    YMDualFetchCues(originalURL, generation, YES);
    YMDualFetchCues(translationURL, generation, NO);
    if (!originalURL || !translationURL) YMDualFetchInFlight = NO;
}

// One shared format for both rows: size, weight, background.
static void YMDualApplyStyleToLabels(NSArray *labels) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if (![defaults boolForKey:@"YouModDualCaptionStyleV2"]) {
        [defaults setBool:YES forKey:@"YouModDualCaptionStyleV2"];
        if ([defaults floatForKey:DualCaptionSize] == 0 || [defaults floatForKey:DualCaptionSize] == 17)
            [defaults setFloat:13 forKey:DualCaptionSize];
        if ([defaults objectForKey:DualCaptionBackground] == nil)
            [defaults setInteger:1 forKey:DualCaptionBackground];
    }
    CGFloat size = [defaults floatForKey:DualCaptionSize];
    if (size < 10 || size > 24) size = 13;
    NSInteger weight = [defaults objectForKey:DualCaptionWeight]
        ? [defaults integerForKey:DualCaptionWeight] : 1;
    UIFontWeight fontWeight = weight == 0 ? UIFontWeightRegular
        : weight == 2 ? UIFontWeightBold : UIFontWeightSemibold;
    NSInteger background = [defaults objectForKey:DualCaptionBackground]
        ? [defaults integerForKey:DualCaptionBackground] : 1;
    for (YMDualCaptionLabel *label in labels) {
        if (![label isKindOfClass:[YMDualCaptionLabel class]]) continue;
        label.font = [UIFont systemFontOfSize:size weight:fontWeight];
        switch (background) {
            case 0:
                label.backgroundColor = [UIColor clearColor];
                label.layer.shadowColor = [UIColor blackColor].CGColor;
                label.layer.shadowOpacity = 0.9;
                label.layer.shadowRadius = 2;
                label.layer.shadowOffset = CGSizeMake(0, 1);
                break;
            case 2:
                label.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.8];
                label.layer.shadowOpacity = 0;
                break;
            default:
                label.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.45];
                label.layer.shadowOpacity = 0;
                break;
        }
    }
}

static void YMDualApplyStyle(void) {
    YMDualApplyStyleToLabels(@[YMDualLabel ?: [NSNull null],
                               YMDualOriginalLabel ?: [NSNull null]]);
}

static YMDualCaptionLabel *YMDualMakeLabel(NSString *xKey, NSString *yKey) {
    YMDualCaptionLabel *label = [YMDualCaptionLabel new];
    label.numberOfLines = 0;
    label.textAlignment = NSTextAlignmentCenter;
    label.textColor = [UIColor whiteColor];
    label.layer.cornerRadius = 6;
    label.layer.masksToBounds = YES;
    label.userInteractionEnabled = YES;
    label.ymManualXKey = xKey;
    label.ymManualYKey = yKey;
    UILongPressGestureRecognizer *hold = [[UILongPressGestureRecognizer alloc]
        initWithTarget:label action:@selector(ymDualHold:)];
    hold.minimumPressDuration = 0.6;
    hold.allowableMovement = 30;
    hold.cancelsTouchesInView = YES;
    [label addGestureRecognizer:hold];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.hidden = YES;
    return label;
}

// Presets: original at the bottom, translation at the top (position
// setting can move the translation above the original row or center).
// A dragged position per row wins over its preset.
static void YMDualEnsureRow(YMDualCaptionLabel *label, BOOL original, UIView *playerView) {
    if (!label || !playerView) return;
    if (label.ymDragging) return;   // frame-based until release; tick must not relayout it
    if (label.superview != playerView) {
        [label removeFromSuperview];
        [playerView addSubview:label];
        label.ymConstraints = nil;
        label.ymLayoutSignature = nil;
    }
    NSInteger position = original ? 0 : YMDualPosition();
    CGFloat manualX = 0, manualY = 0;
    BOOL manual = YMDualManualPosition(label.ymManualXKey, label.ymManualYKey, &manualX, &manualY);
    NSString *signature = [NSString stringWithFormat:@"%ld|%d|%.3f|%.3f|%.0fx%.0f",
        (long)position, manual, manualX, manualY,
        playerView.bounds.size.width, playerView.bounds.size.height];
    if (!label.ymConstraints || ![signature isEqualToString:label.ymLayoutSignature]) {
        label.ymLayoutSignature = signature;
        // Back from frame-based drag layout: drop the autoresizing
        // constraints right before activating ours, never earlier.
        label.translatesAutoresizingMaskIntoConstraints = NO;
        [NSLayoutConstraint deactivateConstraints:label.ymConstraints ?: @[]];
        NSMutableArray<NSLayoutConstraint *> *constraints = [NSMutableArray arrayWithObjects:
            [label.widthAnchor constraintLessThanOrEqualToAnchor:playerView.widthAnchor multiplier:0.92],
            [label.leadingAnchor constraintGreaterThanOrEqualToAnchor:playerView.safeAreaLayoutGuide.leadingAnchor constant:8],
            [label.trailingAnchor constraintLessThanOrEqualToAnchor:playerView.safeAreaLayoutGuide.trailingAnchor constant:-8],
            nil];
        if (manual) {
            NSLayoutConstraint *centerX = [NSLayoutConstraint constraintWithItem:label
                attribute:NSLayoutAttributeCenterX relatedBy:NSLayoutRelationEqual
                toItem:playerView attribute:NSLayoutAttributeLeading multiplier:1
                constant:manualX * playerView.bounds.size.width];
            centerX.priority = UILayoutPriorityDefaultHigh;
            NSLayoutConstraint *centerY = [NSLayoutConstraint constraintWithItem:label
                attribute:NSLayoutAttributeCenterY relatedBy:NSLayoutRelationEqual
                toItem:playerView attribute:NSLayoutAttributeTop multiplier:1
                constant:manualY * playerView.bounds.size.height];
            centerY.priority = UILayoutPriorityDefaultHigh;
            [constraints addObject:centerX];
            [constraints addObject:centerY];
            [constraints addObject:[label.topAnchor
                constraintGreaterThanOrEqualToAnchor:playerView.safeAreaLayoutGuide.topAnchor constant:4]];
            [constraints addObject:[label.bottomAnchor
                constraintLessThanOrEqualToAnchor:playerView.safeAreaLayoutGuide.bottomAnchor constant:-4]];
        } else {
            [constraints addObject:[label.centerXAnchor constraintEqualToAnchor:playerView.centerXAnchor]];
            if (original) {
                [constraints addObject:[label.bottomAnchor
                    constraintEqualToAnchor:playerView.safeAreaLayoutGuide.bottomAnchor constant:-48]];
            } else switch (position) {
                case 1: // literally at the top, minimal safe-area inset
                    [constraints addObject:[label.topAnchor
                        constraintEqualToAnchor:playerView.safeAreaLayoutGuide.topAnchor constant:8]];
                    break;
                case 2:
                    [constraints addObject:[label.centerYAnchor constraintEqualToAnchor:playerView.centerYAnchor]];
                    break;
                default: // above the original row
                    [constraints addObject:[label.bottomAnchor
                        constraintEqualToAnchor:playerView.safeAreaLayoutGuide.bottomAnchor constant:-110]];
                    break;
            }
        }
        label.ymConstraints = constraints;
        [NSLayoutConstraint activateConstraints:constraints];
    }
    [playerView bringSubviewToFront:label];
}

static void YMDualEnsureLabels(UIView *playerView) {
    if (!playerView) return;
    if (!YMDualLabel)
        YMDualLabel = YMDualMakeLabel(DualCaptionManualX, DualCaptionManualY);
    if (!YMDualOriginalLabel)
        YMDualOriginalLabel = YMDualMakeLabel(DualCaptionOriginalManualX, DualCaptionOriginalManualY);
    YMDualEnsureRow(YMDualOriginalLabel, YES, playerView);
    YMDualEnsureRow(YMDualLabel, NO, playerView);
    YMDualApplyStyle();
}

#pragma mark - In-player menu

static void YMDualRefresh(YTPlayerViewController *player) {
    // Menu picks are explicit: captions on for this video.
    YMDualSuspended = NO;
    YMDualUserEnabled = YES;
    YMDualReset();
    if (IS_ENABLED(DualCaptions)) YMDualFetch(player);
}

// Two explicit, independent checkmark sections: "Original" (native row)
// and "Translation" (our overlay). The sheet stays open after a pick so
// both can be chosen in one visit; every pick applies to the playing
// video immediately.
@interface YMDualCaptionsMenuController : UITableViewController
@property (nonatomic, strong) YTPlayerViewController *player;
@property (nonatomic, strong) NSArray *nativeTracks;   // YT caption track objects
@end

@implementation YMDualCaptionsMenuController

- (NSArray<NSString *> *)languages {
    NSMutableArray<NSString *> *languages =
        [@[@"ru", @"en", @"uk", @"es", @"de", @"fr", @"pt", @"it", @"ja", @"ko", @"zh", @"ar", @"tr", @"pl"] mutableCopy];
    NSString *target = YMDualBaseLang(YMDualTargetLanguage());
    if (target.length && ![languages containsObject:target]) [languages insertObject:target atIndex:0];
    return languages;
}

- (id)activeTrack {
    id track = nil;
    @try { track = [self.player.activeVideo activeCaptionTrack]; } @catch (id ex) {}
    return track;
}

- (NSString *)languageName:(NSString *)code {
    return [[NSLocale currentLocale] localizedStringForLanguageCode:code] ?: code;
}

// Turning dual captions on must show both rows right away: if the native
// row is off, switch it to a track that is not the translation language.
- (void)ensureOriginalTrack {
    if (self.nativeTracks.count == 0) return;
    NSString *target = YMDualBaseLang(YMDualTargetLanguage());
    NSString *activeCode = nil;
    @try { activeCode = [[self activeTrack] languageCode]; } @catch (id ex) {}
    YMDualOriginalOff = NO;
    // Already on a track that differs from the translation: keep it.
    if ([self activeTrack] && ![YMDualBaseLang(activeCode) isEqualToString:target]) return;
    id pick = nil;
    for (id track in self.nativeTracks) {
        NSString *code = nil;
        @try { code = [track languageCode]; } @catch (id ex) {}
        if (code.length && ![YMDualBaseLang(code) isEqualToString:target]) { pick = track; break; }
    }
    if (!pick) pick = [self activeTrack] ?: self.nativeTracks.firstObject;
    YMDualOwnTrackChange = YES;
    @try { [self.player.activeVideo setActiveCaptionTrack:pick source:0]; } @catch (id ex) {}
    YMDualOwnTrackChange = NO;
}

- (void)setDualEnabled:(BOOL)enabled {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setBool:enabled forKey:DualCaptions];
    if (enabled) {
        YMDualOriginalOff = NO;
        [self ensureOriginalTrack];
        YMDualRefresh(self.player);
    } else {
        // Keep the shown state: captions that were on stay on natively,
        // default-off captions stay off until CC.
        YMDualHide();
        if (!YMDualSuspended) YMDualSetNativeHidden(self.player, NO);
    }
    [self.tableView reloadData];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = LOC(@"SECOND_CAPTIONS");
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                      target:self action:@selector(doneTapped)];
    @try { self.nativeTracks = [self.player.activeVideo availableCaptionTracks] ?: @[]; }
    @catch (id ex) { self.nativeTracks = @[]; }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // Tracks may load after the menu opens; never show a stale snapshot.
    @try { self.nativeTracks = [self.player.activeVideo availableCaptionTracks] ?: @[]; }
    @catch (id ex) {}
    [self.tableView reloadData];
}

- (void)doneTapped { [self dismissViewControllerAnimated:YES completion:nil]; }

// Sections: 0 dual on/off + hint, 1 original, 2 translation, 3 style
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 4; }

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case 1: return LOC(@"DUAL_CAPTIONS_ORIGINAL_SECTION");
        case 2: return LOC(@"DUAL_CAPTIONS_TRANSLATION_SECTION");
        case 3: return LOC(@"DUAL_CAPTIONS_STYLE_SECTION");
        default: return LOC(@"DUAL_CAPTIONS_HINT");
    }
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case 0: return 1;
        case 1: return self.nativeTracks.count ? (NSInteger)self.nativeTracks.count + 1 : 1;
        case 2: return (NSInteger)[self languages].count + 1;
        default: return 8;
    }
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"dual"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:@"dual"];
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.detailTextLabel.text = nil;
    cell.textLabel.textColor = [UIColor labelColor];
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    BOOL enabled = IS_ENABLED(DualCaptions);
    switch (indexPath.section) {
        case 0:
            cell.textLabel.text = LOC(@"SECOND_CAPTIONS");
            cell.detailTextLabel.text = enabled ? LOC(@"DUAL_CAPTIONS_ON") : LOC(@"DUAL_CAPTIONS_OFF");
            cell.accessoryType = enabled ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
            break;
        case 1: {
            if (self.nativeTracks.count == 0) {
                cell.textLabel.text = LOC(@"DUAL_CAPTIONS_NO_TRACKS");
                cell.textLabel.textColor = [UIColor secondaryLabelColor];
                cell.selectionStyle = UITableViewCellSelectionStyleNone;
                break;
            }
            if (indexPath.row == 0) {
                cell.textLabel.text = LOC(@"DUAL_CAPTIONS_OFF");
                if (![self activeTrack]) cell.accessoryType = UITableViewCellAccessoryCheckmark;
                break;
            }
            id track = self.nativeTracks[indexPath.row - 1];
            NSString *code = nil, *name = nil;
            @try { code = [track languageCode]; } @catch (id ex) {}
            @try { name = [track displayName]; } @catch (id ex) {}
            cell.textLabel.text = name.length ? name : [self languageName:code ?: @""];
            cell.detailTextLabel.text = code;
            id active = [self activeTrack];
            NSString *activeCode = nil, *activeVSSID = nil, *vssid = nil;
            @try { activeCode = [active languageCode]; } @catch (id ex) {}
            @try { activeVSSID = [active VSSID]; } @catch (id ex) {}
            @try { vssid = [track VSSID]; } @catch (id ex) {}
            BOOL sameTrack = track == active ||
                (code.length && [code isEqualToString:activeCode] &&
                 (!vssid.length || !activeVSSID.length || [vssid isEqualToString:activeVSSID]));
            if (sameTrack) cell.accessoryType = UITableViewCellAccessoryCheckmark;
            break;
        }
        case 2: {
            BOOL translationOff = !YMDualTargetLanguage();
            if (self.nativeTracks.count == 0 && indexPath.row > 0) {
                cell.textLabel.textColor = [UIColor secondaryLabelColor];
                cell.selectionStyle = UITableViewCellSelectionStyleNone;
            }
            if (indexPath.row == 0) {
                cell.textLabel.text = LOC(@"DUAL_CAPTIONS_NOT_SELECTED");
                if (translationOff) cell.accessoryType = UITableViewCellAccessoryCheckmark;
                break;
            }
            NSString *code = [self languages][indexPath.row - 1];
            cell.textLabel.text = [self languageName:code];
            cell.detailTextLabel.text = code;
            if (!translationOff && [code isEqualToString:YMDualBaseLang(YMDualTargetLanguage())])
                cell.accessoryType = UITableViewCellAccessoryCheckmark;
            break;
        }
        default: {
            NSArray<NSString *> *positions = @[LOC(@"DUAL_CAPTIONS_ABOVE"), LOC(@"DUAL_CAPTIONS_TOP"), LOC(@"DUAL_CAPTIONS_CENTER")];
            NSArray<NSString *> *backgrounds = @[LOC(@"DUAL_CAPTIONS_BG_NONE"), LOC(@"DUAL_CAPTIONS_BG_TRANSLUCENT"), LOC(@"DUAL_CAPTIONS_BG_DARK")];
            NSInteger background = [defaults objectForKey:DualCaptionBackground]
                ? [defaults integerForKey:DualCaptionBackground] : 1;
            CGFloat size = [defaults floatForKey:DualCaptionSize];
            if (size < 10 || size > 24) size = 13;
            switch (indexPath.row) {
                case 0:
                    cell.textLabel.text = LOC(@"DUAL_CAPTIONS_POSITION");
                    cell.detailTextLabel.text = positions[MIN(MAX(YMDualPosition(), 0), 2)];
                    break;
                case 1:
                    cell.textLabel.text = LOC(@"DUAL_CAPTIONS_BACKGROUND");
                    cell.detailTextLabel.text = backgrounds[MIN(MAX(background, 0), 2)];
                    break;
                case 2:
                    cell.textLabel.text = LOC(@"DUAL_CAPTIONS_SMALLER");
                    cell.detailTextLabel.text = [NSString stringWithFormat:@"%.0f", size];
                    break;
                case 3:
                    cell.textLabel.text = LOC(@"DUAL_CAPTIONS_BIGGER");
                    cell.detailTextLabel.text = [NSString stringWithFormat:@"%.0f", size];
                    break;
                case 4: {
                    NSArray<NSString *> *weights = @[LOC(@"DUAL_CAPTIONS_WEIGHT_REGULAR"),
                        LOC(@"DUAL_CAPTIONS_WEIGHT_SEMIBOLD"), LOC(@"DUAL_CAPTIONS_WEIGHT_BOLD")];
                    NSInteger weight = [defaults objectForKey:DualCaptionWeight]
                        ? [defaults integerForKey:DualCaptionWeight] : 1;
                    cell.textLabel.text = LOC(@"DUAL_CAPTIONS_WEIGHT");
                    cell.detailTextLabel.text = weights[MIN(MAX(weight, 0), 2)];
                    break;
                }
                case 5: {
                    BOOL highlight = [defaults boolForKey:DualCaptionWordHighlight];
                    cell.textLabel.text = LOC(@"DUAL_CAPTIONS_WORD_HIGHLIGHT");
                    cell.detailTextLabel.text = highlight ? LOC(@"DUAL_CAPTIONS_ON") : LOC(@"DUAL_CAPTIONS_OFF");
                    cell.accessoryType = highlight ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
                    break;
                }
                case 6:
                    cell.textLabel.text = LOC(@"DUAL_CAPTIONS_TRANSCRIPT");
                    break;
                default: {
                    CGFloat mx = 0, my = 0;
                    BOOL manual = YMDualManualPosition(DualCaptionManualX, DualCaptionManualY, &mx, &my) ||
                        YMDualManualPosition(DualCaptionOriginalManualX, DualCaptionOriginalManualY, &mx, &my);
                    cell.textLabel.text = LOC(@"DUAL_CAPTIONS_RESET_POSITION");
                    cell.detailTextLabel.text = manual ? LOC(@"DUAL_CAPTIONS_MANUAL_POSITION") : nil;
                    if (!manual) {
                        cell.textLabel.textColor = [UIColor secondaryLabelColor];
                        cell.selectionStyle = UITableViewCellSelectionStyleNone;
                    }
                    break;
                }
            }
            break;
        }
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    switch (indexPath.section) {
        case 0:
            [self setDualEnabled:!IS_ENABLED(DualCaptions)];
            return;
        case 1: {
            if (self.nativeTracks.count == 0) return;
            id track = indexPath.row == 0 ? nil : self.nativeTracks[indexPath.row - 1];
            YMDualOriginalOff = (track == nil);
            YMDualOwnTrackChange = YES;
            @try { [self.player.activeVideo setActiveCaptionTrack:track source:0]; } @catch (id ex) {}
            YMDualOwnTrackChange = NO;
            if (track) { YMDualSuspended = NO; YMDualUserEnabled = YES; YMDualSetNativeHidden(self.player, NO); }
            else if (!IS_ENABLED(DualCaptions)) { YMDualSuspended = YES; YMDualUserEnabled = NO; }
            // Same language in both rows shows the same text twice: move
            // the translation to the device language (or English).
            NSString *code = nil;
            @try { code = [track languageCode]; } @catch (id ex) {}
            if (code.length && IS_ENABLED(DualCaptions) && YMDualTargetLanguage() &&
                [YMDualBaseLang(code) isEqualToString:YMDualBaseLang(YMDualTargetLanguage())]) {
                NSString *device = YMDualBaseLang([NSLocale preferredLanguages].firstObject);
                NSString *next = [device isEqualToString:YMDualBaseLang(code)] || !device.length
                    ? ([YMDualBaseLang(code) isEqualToString:@"en"] ? @"ru" : @"en") : device;
                [YMLanguageStore saveCodes:@[next] forKey:DualCaptionLangs];
            }
            // Translation is made from the original track: refetch it.
            if (IS_ENABLED(DualCaptions)) YMDualRefresh(self.player);
            break;
        }
        case 2: {
            if (indexPath.row > 0 && self.nativeTracks.count == 0) return;
            if (indexPath.row == 0) {
                // Not selected = no second row; original stays as picked.
                // With dual off this is not a captions-on action.
                [YMLanguageStore saveCodes:@[] forKey:DualCaptionLangs];
                if (IS_ENABLED(DualCaptions)) YMDualRefresh(self.player);
                break;
            }
            NSString *code = [self languages][indexPath.row - 1];
            [YMLanguageStore saveCodes:@[code] forKey:DualCaptionLangs];
            [defaults setBool:YES forKey:DualCaptions];
            YMDualSuspended = NO;
            [self ensureOriginalTrack];
            YMDualRefresh(self.player);
            break;
        }
        default: {
            switch (indexPath.row) {
                case 0:
                    // A preset replaces any dragged position.
                    [defaults removeObjectForKey:DualCaptionManualX];
                    [defaults removeObjectForKey:DualCaptionManualY];
                    [defaults setInteger:(YMDualPosition() + 1) % 3 forKey:DualCaptionPosition];
                    break;
                case 1: {
                    NSInteger background = [defaults objectForKey:DualCaptionBackground]
                        ? [defaults integerForKey:DualCaptionBackground] : 1;
                    [defaults setInteger:(background + 1) % 3 forKey:DualCaptionBackground];
                    YMDualApplyStyle();
                    break;
                }
                case 2: case 3: {
                    CGFloat size = [defaults floatForKey:DualCaptionSize];
                    if (size < 10 || size > 24) size = 13;
                    size += indexPath.row == 2 ? -1 : 1;
                    [defaults setFloat:MIN(MAX(size, 10), 24) forKey:DualCaptionSize];
                    YMDualApplyStyle();
                    break;
                }
                case 4: {
                    NSInteger weight = [defaults objectForKey:DualCaptionWeight]
                        ? [defaults integerForKey:DualCaptionWeight] : 1;
                    [defaults setInteger:(weight + 1) % 3 forKey:DualCaptionWeight];
                    YMDualApplyStyle();
                    break;
                }
                case 5:
                    [defaults setBool:![defaults boolForKey:DualCaptionWordHighlight]
                               forKey:DualCaptionWordHighlight];
                    YMDualLabel.ymHighlightKey = nil;
                    YMDualOriginalLabel.ymHighlightKey = nil;
                    break;
                case 7:
                    [defaults removeObjectForKey:DualCaptionManualX];
                    [defaults removeObjectForKey:DualCaptionManualY];
                    [defaults removeObjectForKey:DualCaptionOriginalManualX];
                    [defaults removeObjectForKey:DualCaptionOriginalManualY];
                    YMDualLabel.ymLayoutSignature = nil;
                    YMDualOriginalLabel.ymLayoutSignature = nil;
                    break;
                default: {
                    [self dismissViewControllerAnimated:YES completion:^{
                        @try {
                            id overlay = [self.player activeVideoPlayerOverlay];
                            id cvc = [overlay valueForKey:@"_captionOverlayViewController"];
                            if (cvc) [YMOverlayHelpers showTranscript:cvc];
                        } @catch (id ex) {}
                    }];
                    return;
                }
            }
            break;
        }
    }
    [tableView reloadData];
}

@end

void YMDualCaptionsPresentMenu(YTPlayerViewController *player, UIView *sourceView) {
    UIViewController *presenter = sourceView._viewControllerForAncestor ?: (UIViewController *)player;
    if (!presenter) return;
    YMDualCaptionsMenuController *menu =
        [[YMDualCaptionsMenuController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    menu.player = player;
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:menu];
    nav.modalPresentationStyle = UIModalPresentationFormSheet;
    nav.popoverPresentationController.sourceView = sourceView;
    nav.popoverPresentationController.sourceRect = sourceView.bounds;
    [presenter presentViewController:nav animated:YES completion:nil];
}

static YMDualCue *YMDualCueAtTime(NSArray<YMDualCue *> *cues, NSTimeInterval time) {
    for (YMDualCue *cue in cues) {
        if (time >= cue.start && time < cue.end) return cue;
        if (cue.start > time) break;
    }
    return nil;
}

// Index of the word being spoken. Real word timings when the track has
// them; otherwise interpolated inside the cue proportionally to word
// length (an estimate, manual tracks carry no word timing).
static NSInteger YMDualCurrentWordIndex(YMDualCue *cue, NSTimeInterval time) {
    if (cue.words.count == 0) return -1;
    BOOL timed = NO;
    for (YMDualWord *word in cue.words) if (word.start >= 0) { timed = YES; break; }
    if (timed) {
        NSInteger index = 0;
        for (NSInteger i = 0; i < (NSInteger)cue.words.count; i++) {
            NSTimeInterval start = cue.words[i].start >= 0 ? cue.words[i].start : cue.start;
            if (time >= start) index = i;
            else break;
        }
        return index;
    }
    NSTimeInterval duration = MAX(cue.end - cue.start, 0.1);
    CGFloat total = 0;
    for (YMDualWord *word in cue.words) total += word.text.length + 1;
    CGFloat elapsed = (time - cue.start) / duration * total;
    CGFloat acc = 0;
    for (NSInteger i = 0; i < (NSInteger)cue.words.count; i++) {
        acc += cue.words[i].text.length + 1;
        if (elapsed < acc) return i;
    }
    return (NSInteger)cue.words.count - 1;
}

static void YMDualShowRow(YMDualCaptionLabel *label, NSArray<YMDualCue *> *cues, NSTimeInterval time) {
    YMDualCue *current = YMDualCueAtTime(cues, time);
    if (!current) { YMDualHideRow(label); label.ymHighlightKey = nil; return; }
    BOOL highlight = [[NSUserDefaults standardUserDefaults] boolForKey:DualCaptionWordHighlight];
    NSInteger wordIndex = highlight ? YMDualCurrentWordIndex(current, time) : -1;
    NSString *key = [NSString stringWithFormat:@"%@|%ld|%d", current.text, (long)wordIndex, highlight];
    if (![key isEqualToString:label.ymHighlightKey]) {
        label.ymHighlightKey = key;
        if (!highlight || wordIndex < 0) {
            label.attributedText = nil;
            label.text = current.text;
        } else {
            // Same size, heavier weight + accent color on the spoken
            // word; centered row, width change is a few points at most.
            NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
            CGFloat size = [defaults floatForKey:DualCaptionSize];
            if (size < 10 || size > 24) size = 13;
            NSInteger weight = [defaults objectForKey:DualCaptionWeight]
                ? [defaults integerForKey:DualCaptionWeight] : 1;
            UIFontWeight base = weight == 0 ? UIFontWeightRegular
                : weight == 2 ? UIFontWeightBold : UIFontWeightSemibold;
            NSMutableAttributedString *text = [[NSMutableAttributedString alloc]
                initWithString:current.text attributes:@{
                    NSFontAttributeName: [UIFont systemFontOfSize:size weight:base],
                    NSForegroundColorAttributeName: [UIColor whiteColor]}];
            // Locate the word in the cue text by scanning tokens in order.
            NSUInteger searchFrom = 0;
            for (NSInteger i = 0; i <= wordIndex && i < (NSInteger)current.words.count; i++) {
                NSString *token = current.words[i].text;
                NSRange range = [current.text rangeOfString:token options:0
                    range:NSMakeRange(searchFrom, current.text.length - searchFrom)];
                if (range.location == NSNotFound) break;
                if (i == wordIndex) {
                    [text addAttributes:@{
                        NSFontAttributeName: [UIFont systemFontOfSize:size weight:UIFontWeightHeavy],
                        NSForegroundColorAttributeName: [UIColor systemYellowColor],
                        NSUnderlineStyleAttributeName: @(NSUnderlineStyleSingle)}
                        range:range];
                }
                searchFrom = NSMaxRange(range);
            }
            label.attributedText = text;
        }
    }
    label.hidden = NO;
}

static void YMDualTick(YTPlayerViewController *player) {
    YMDualSeedState();
    // Backup per-video detection if didActivateVideo was missed or the
    // video ID was not known yet at activation.
    NSString *videoID = nil;
    @try { videoID = [player contentVideoID] ?: [player currentVideoID]; } @catch (id ex) {}
    if (videoID.length && ![videoID isEqualToString:YMDualDefaultVideoID]) {
        if (YMDualUserEnabled && !YMDualDefaultVideoID) {
            YMDualDefaultVideoID = [videoID copy];  // CC already pressed
        } else {
            YMDualReset();
            YMDualApplyDefault(player, videoID);
        }
    }
    BOOL byDefault = YMDualByDefault();
    if (byDefault && !YMDualWasByDefault && YMDualSuspended) {
        YMDualSuspended = NO;   // setting turned on in Settings
        YMDualUserEnabled = YES;
    }
    YMDualWasByDefault = byDefault;
    BOOL enabledNow = IS_ENABLED(DualCaptions);
    if (enabledNow && !YMDualWasEnabled) {  // turned on in Settings
        YMDualSuspended = NO;
        YMDualUserEnabled = YES;
    }
    YMDualWasEnabled = enabledNow;
    if (YMDualSuspended) {
        YMDualHide();
        if (YMCaptionsSuppressedByDefault()) {
            // Neither our rows nor the native render on a new video.
            YMDualClearNativeTrack(player);
            YMDualSetNativeHidden(player, YES);
        } else {
            YMDualSetNativeHidden(player, NO);
        }
        return;
    }
    // Captions-by-default on must actually show captions even with dual
    // off: pick a track once per video if YouTube did not restore one.
    if (byDefault && !YMDualDefaultTrackPicked) {
        @try {
            if (![player.activeVideo activeCaptionTrack]) {
                if (INTFORVAL(CaptionTrack) == 2) {
                    YMDualOwnTrackChange = YES;
                    [player.activeVideo YouModAutoCaptions];
                    YMDualOwnTrackChange = NO;
                }
                if (![player.activeVideo activeCaptionTrack] && !IS_ENABLED(DualCaptions)) {
                    NSArray *tracks = [player.activeVideo availableCaptionTracks];
                    if (tracks.count) {
                        YMDualOwnTrackChange = YES;
                        [player.activeVideo setActiveCaptionTrack:tracks.firstObject source:0];
                        YMDualOwnTrackChange = NO;
                    }
                }
            }
            if ([player.activeVideo activeCaptionTrack]) YMDualDefaultTrackPicked = YES;
        } @catch (id ex) { YMDualOwnTrackChange = NO; }
    }
    if (!enabledNow) {  // native captions only, nothing to draw
        YMDualHide();
        YMDualSetNativeHidden(player, NO);
        return;
    }
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - YMDualLastTick < 0.2) return;
    YMDualLastTick = now;
    BOOL vertical = NO, ad = NO, live = NO;
    @try { vertical = [player isCurrentVideoVertical]; } @catch (id ex) {}
    @try { ad = [player isPlayingAd]; } @catch (id ex) {}
    @try { live = player.activeVideo.singleVideo.isLivePlayback; } @catch (id ex) {}
    if (vertical || ad || live) {   // live cues never refresh: native render
        YMDualHide();
        YMDualSetNativeHidden(player, NO);
        return;
    }
    // Enabled from Settings while no track is active: pick one so the
    // original row can render (CC-off suspension above still wins).
    @try {
        if (!YMDualOriginalOff && ![player.activeVideo activeCaptionTrack]) {
            NSArray *tracks = [player.activeVideo availableCaptionTracks];
            NSString *target = YMDualBaseLang(YMDualTargetLanguage());
            id pick = nil;
            for (id track in tracks) {
                NSString *code = nil;
                @try { code = [track languageCode]; } @catch (id ex) {}
                if (code.length && ![YMDualBaseLang(code) isEqualToString:target]) { pick = track; break; }
            }
            if (!pick) pick = tracks.firstObject;
            if (pick) {
                YMDualOwnTrackChange = YES;
                [player.activeVideo setActiveCaptionTrack:pick source:0];
                YMDualOwnTrackChange = NO;
            }
        }
    } @catch (id ex) { YMDualOwnTrackChange = NO; }
    YMDualFetch(player);
    UIView *playerView = nil;
    @try { playerView = [player playerView]; } @catch (id ex) {}
    if (!playerView) { YMDualHide(); YMDualSetNativeHidden(player, NO); return; }
    YMDualEnsureLabels(playerView);
    NSTimeInterval time = 0;
    @try { time = [player currentVideoMediaTime]; } @catch (id ex) {}
    // Original row: our overlay when cues arrived, native render as the
    // fallback when they did not (live, network, no track).
    BOOL originalOurs = !YMDualOriginalOff && YMDualOriginalCues.count > 0;
    YMDualSetNativeHidden(player, originalOurs);
    if (originalOurs) YMDualShowRow(YMDualOriginalLabel, YMDualOriginalCues, time);
    else YMDualHideRow(YMDualOriginalLabel);
    if (YMDualTargetLanguage() && YMDualCues.count > 0)
        YMDualShowRow(YMDualLabel, YMDualCues, time);
    else
        YMDualHideRow(YMDualLabel);
}

#pragma mark - Shared overlay API (downloaded-file player, YMLibrary.x)

// The library player reuses this module's VTT parser, row labels, drag,
// layout, style and word highlight for sidecar captions instead of
// duplicating them. Cues are opaque to the caller (NSArray of the
// private YMDualCue); labels are handed out as UILabel. Declared with
// extern at each call site: Headers.h is not touched for this.
NSString *YMDualTargetLanguageCode(void) { return YMDualTargetLanguage(); }
NSString *YMDualBaseLanguageCode(NSString *code) { return YMDualBaseLang(code); }

NSArray *YMDualCuesFromVTTData(NSData *data) {
    if (data.length == 0) return nil;
    NSString *vtt = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]
        ?: [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
    if (vtt.length == 0) return nil;
    NSArray<YMDualCue *> *cues = YMDualParseVTT(vtt);
    return cues.count > 0 ? cues : nil;
}

// original=YES is the bottom row, NO the translation row; each keeps the
// same dragged position and style settings as the online rows.
UILabel *YMDualMakeCaptionLabel(BOOL original) {
    return original ? YMDualMakeLabel(DualCaptionOriginalManualX, DualCaptionOriginalManualY)
                    : YMDualMakeLabel(DualCaptionManualX, DualCaptionManualY);
}

void YMDualLayoutCaptionLabel(UILabel *label, BOOL original, UIView *host) {
    if ([label isKindOfClass:[YMDualCaptionLabel class]])
        YMDualEnsureRow((YMDualCaptionLabel *)label, original, host);
}

void YMDualApplyCaptionStyleToLabels(NSArray<UILabel *> *labels) {
    YMDualApplyStyleToLabels(labels ?: @[]);
}

void YMDualShowCaptionRow(UILabel *label, NSArray *cues, NSTimeInterval time) {
    if ([label isKindOfClass:[YMDualCaptionLabel class]])
        YMDualShowRow((YMDualCaptionLabel *)label, cues, time);
}

void YMDualHideCaptionRow(UILabel *label) {
    if ([label isKindOfClass:[YMDualCaptionLabel class]])
        YMDualHideRow((YMDualCaptionLabel *)label);
}

%hook YTSingleVideoController
// The player's captions button toggles the native row; the second row
// follows it: off hides both, on brings both back in the picked languages.
- (void)setActiveCaptionTrack:(MLInnerTubeCaptionTrack *)track source:(NSInteger)source {
    %orig;
    if (YMDualOwnTrackChange) return;
    YMDualSeedState();
    YTPlayerViewController *player = YouModCurrentPlayerViewController;
    // Other players (Shorts, inline previews, ads) must not flip the
    // watch player's caption state.
    if (player && player.activeVideo && (id)self != (id)player.activeVideo) return;
    if (track == nil) {
        // CC off hides both rows but keeps cues/languages/positions, so
        // CC on restores them instantly without re-picking a language.
        YMDualSuspended = YES;
        YMDualUserEnabled = NO;
        YMDualHide();
        if (player) YMDualSetNativeHidden(player, NO);
        return;
    }
    // Default-off: a programmatic (source 0) activation right after the
    // video starts is the app restoring its sticky CC state, not the
    // user pressing CC — suppress it so the video starts clean and the
    // first CC press turns captions on. Logged with the source so a
    // device log can tell auto from user activations apart.
    NSTimeInterval sinceActivation =
        [NSDate timeIntervalSinceReferenceDate] - YMDualVideoActivatedAt;
    if (YMCaptionsSuppressedByDefault() && source == 0 &&
        (YMDualVideoActivatedAt == 0 || sinceActivation < 5)) {
        NSLog(@"[YouMod] captions: suppressed auto track source=%ld %.1fs after activation",
              (long)source, sinceActivation);
        YMDualHide();
        if (player) {
            YMDualClearNativeTrack(player);
            YMDualSetNativeHidden(player, YES);
        }
        return;
    }
    // User turned captions on for this video: both rows, picked
    // languages/positions/format kept.
    NSLog(@"[YouMod] captions: enabled track source=%ld", (long)source);
    YMDualSuspended = NO;
    YMDualUserEnabled = YES;
    YMDualOriginalOff = NO;
    YMDualLastTick = 0;   // redraw on this very tick, even on pause
    if (player) {
        // Preferred-language pick (CaptionTrack setting) applies now
        // that the user asked, not automatically on the new video.
        if (INTFORVAL(CaptionTrack) == 2) {
            YMDualOwnTrackChange = YES;
            @try { [player.activeVideo YouModAutoCaptions]; } @catch (id ex) {}
            YMDualOwnTrackChange = NO;
        }
        if (IS_ENABLED(DualCaptions)) {
            YMDualFetch(player);
            YMDualTick(player);
        } else {
            YMDualSetNativeHidden(player, NO);
        }
    }
}
%end

%hook YTPlayerViewController

- (void)playbackController:(id)controller didActivateVideo:(id)video withPlaybackData:(id)data {
    %orig;
    NSString *videoID = nil;
    @try { videoID = [self contentVideoID] ?: [self currentVideoID]; } @catch (id ex) {}
    // Reactivation of the same video (reload, PiP return) keeps the
    // user's CC choice for this video.
    if (videoID.length && [videoID isEqualToString:YMDualDefaultVideoID] && YMDualUserEnabled) {
        if (IS_ENABLED(DualCaptions)) YMDualFetch(self);
        return;
    }
    YMDualReset();
    // Every new video starts from the default: no captions (both rows
    // and the native render hidden, CC off) unless the setting is on.
    YMDualApplyDefault(self, videoID);
    if (!YMDualSuspended) {
        YMDualSetNativeHidden(self, NO);
        if (IS_ENABLED(DualCaptions)) YMDualFetch(self);
    }
}

- (void)singleVideo:(id)video currentVideoTimeDidChange:(id)time {
    %orig;
    YMDualTick(self);
}

- (void)potentiallyMutatedSingleVideo:(id)video currentVideoTimeDidChange:(id)time {
    %orig;
    YMDualTick(self);
}

%end

// Second entry point: the native player settings (gear) menu. The overlay
// button alone was not findable — it defaulted off and reads as a generic
// captions icon. Detect the player settings menu by its known item
// identifiers so feed/comment menus stay untouched.
%hook YTMenuController
- (NSMutableArray <YTActionSheetAction *> *)actionsForRenderers:(NSMutableArray <YTIMenuItemSupportedRenderers *> *)renderers fromView:(UIView *)fromView entry:(id)entry shouldLogItems:(BOOL)shouldLogItems firstResponder:(YTMainAppVideoPlayerOverlayViewController *)firstResponder {
    NSMutableArray <YTActionSheetAction *> *actions = %orig;
    if (![firstResponder isKindOfClass:%c(YTMainAppVideoPlayerOverlayViewController)]) return actions;
    BOOL isPlayerSettingsMenu = NO;
    for (YTIMenuItemSupportedRenderers *renderer in renderers) {
        NSString *identifier = nil;
        @try {
            YTIMenuItemSupportedRenderersElementRendererCompatibilityOptionsExtension *extension =
                (YTIMenuItemSupportedRenderersElementRendererCompatibilityOptionsExtension *)
                [renderer.elementRenderer.compatibilityOptions messageForFieldNumber:396644439];
            identifier = extension.menuItemIdentifier;
        } @catch (id ex) {}
        if ([identifier isEqualToString:@"menu_item_playback_speed"] ||
            [identifier isEqualToString:@"menu_item_video_quality"] ||
            [identifier isEqualToString:@"menu_item_captions"] ||
            [identifier isEqualToString:@"menu_item_subtitles"]) { isPlayerSettingsMenu = YES; break; }
    }
    if (!isPlayerSettingsMenu) return actions;
    YTPlayerViewController *player =
        [firstResponder.parentViewController isKindOfClass:%c(YTPlayerViewController)]
            ? (YTPlayerViewController *)firstResponder.parentViewController
            : YouModCurrentPlayerViewController;
    if (!player) return actions;
    [actions addObject:[%c(YTActionSheetAction) actionWithTitle:LOC(@"SECOND_CAPTIONS")
        iconImage:[UIImage systemImageNamed:@"captions.bubble"] style:0
        handler:^(__unused YTActionSheetAction *action) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                YMDualCaptionsPresentMenu(player, fromView);
            });
        }]];
    return actions;
}
%end
