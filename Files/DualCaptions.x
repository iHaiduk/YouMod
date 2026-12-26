// DualCaptions.x — second, translated caption row.
//
// Native YouTube captions stay as the user set them (original language).
// This module fetches the same timedtext track with &tlang=<target> (or a
// real track in the target language when the video has one), parses the VTT
// cues and draws the current cue in its own overlay label above the native
// captions (or at the top of the player). Regular videos only: Shorts have
// their own caption surface and no room for a second row.
#import "Headers.h"

@interface YMDualCue : NSObject
@property (nonatomic, assign) NSTimeInterval start;
@property (nonatomic, assign) NSTimeInterval end;
@property (nonatomic, copy) NSString *text;
@end
@implementation YMDualCue
@end

@interface YMDualCaptionLabel : UILabel
@end
@implementation YMDualCaptionLabel
- (void)drawTextInRect:(CGRect)rect {
    [super drawTextInRect:UIEdgeInsetsInsetRect(rect, UIEdgeInsetsMake(3, 8, 3, 8))];
}
- (CGSize)intrinsicContentSize {
    CGSize size = [super intrinsicContentSize];
    return CGSizeMake(size.width + 16, size.height + 6);
}
@end

static UILabel *YMDualLabel;
static NSArray<NSLayoutConstraint *> *YMDualConstraints;
static NSArray<YMDualCue *> *YMDualCues;
static NSString *YMDualVideoID;
static NSString *YMDualTargetLang;
static NSUInteger YMDualFetchGeneration;
static NSTimeInterval YMDualLastTick;

static NSString *YMDualTargetLanguage(void) {
    NSString *picked = [YMLanguageStore codesForKey:DualCaptionLangs].firstObject;
    if (picked.length > 0) return picked;
    NSString *preferred = [NSLocale preferredLanguages].firstObject;
    NSString *code = [preferred componentsSeparatedByString:@"-"].firstObject;
    return code.length > 0 ? code : @"en";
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
        for (NSUInteger i = timing + 1; i < lines.count; i++) {
            NSString *line = [tags stringByReplacingMatchesInString:lines[i] options:0
                                                               range:NSMakeRange(0, lines[i].length)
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
        [cues addObject:cue];
    }
    return cues;
}

static void YMDualHide(void) {
    YMDualLabel.hidden = YES;
    YMDualLabel.text = nil;
}

static void YMDualReset(void) {
    YMDualFetchGeneration++;
    YMDualCues = nil;
    YMDualVideoID = nil;
    YMDualTargetLang = nil;
    YMDualHide();
}

// Pick the timedtext URL for the translated row: a real track in the target
// language if the video has one (and another track exists for the native
// row), otherwise the first non-target track with &tlang= auto-translation.
static NSURL *YMDualCaptionURL(YTPlayerViewController *player, NSString *target) {
    NSArray<YMCaptionTrack *> *tracks = nil;
    @try { tracks = YMCaptionTracksFromPlayer(player); } @catch (id ex) {}
    if (tracks.count == 0) return nil;
    YMCaptionTrack *targetTrack = nil;
    YMCaptionTrack *baseTrack = nil;
    for (YMCaptionTrack *track in tracks) {
        if ([track.languageCode isEqualToString:target]) {
            if (!targetTrack) targetTrack = track;
        } else if (!baseTrack) {
            baseTrack = track;
        }
    }
    if (!baseTrack) return nil; // only the target language exists; native row already shows it
    if (targetTrack) return [NSURL URLWithString:targetTrack.vttURL];
    NSString *url = [NSString stringWithFormat:@"%@&tlang=%@", baseTrack.vttURL, target];
    return [NSURL URLWithString:url];
}

static void YMDualFetch(YTPlayerViewController *player) {
    if (!IS_ENABLED(DualCaptions)) { YMDualReset(); return; }
    NSString *videoID = nil;
    @try { videoID = [player contentVideoID] ?: [player currentVideoID]; } @catch (id ex) {}
    NSString *target = YMDualTargetLanguage();
    if (videoID.length == 0) return;
    if ([videoID isEqualToString:YMDualVideoID] && [target isEqualToString:YMDualTargetLang] && YMDualCues) return;
    NSURL *url = YMDualCaptionURL(player, target);
    if (!url) { YMDualReset(); return; }
    YMDualVideoID = [videoID copy];
    YMDualTargetLang = [target copy];
    YMDualCues = nil;
    NSUInteger generation = ++YMDualFetchGeneration;
    [[[NSURLSession sharedSession] dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (error || data.length == 0) return;
        NSString *vtt = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (vtt.length == 0) return;
        NSArray<YMDualCue *> *cues = YMDualParseVTT(vtt);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != YMDualFetchGeneration) return; // video/settings changed meanwhile
            YMDualCues = cues;
        });
    }] resume];
}

static void YMDualApplyStyle(void) {
    if (!YMDualLabel) return;
    // One-time migration: the first version defaulted to a large bold row;
    // reset anyone still on that default to the compact style.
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
    YMDualLabel.font = [UIFont systemFontOfSize:size weight:UIFontWeightSemibold];
    NSInteger background = [defaults objectForKey:DualCaptionBackground]
        ? [defaults integerForKey:DualCaptionBackground] : 1;
    switch (background) {
        case 0:
            YMDualLabel.backgroundColor = [UIColor clearColor];
            YMDualLabel.layer.shadowColor = [UIColor blackColor].CGColor;
            YMDualLabel.layer.shadowOpacity = 0.9;
            YMDualLabel.layer.shadowRadius = 2;
            YMDualLabel.layer.shadowOffset = CGSizeMake(0, 1);
            break;
        case 2:
            YMDualLabel.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.8];
            YMDualLabel.layer.shadowOpacity = 0;
            break;
        default:
            YMDualLabel.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.45];
            YMDualLabel.layer.shadowOpacity = 0;
            break;
    }
}

static void YMDualEnsureLabel(UIView *playerView) {
    if (!playerView) return;
    if (!YMDualLabel) {
        YMDualLabel = [YMDualCaptionLabel new];
        YMDualLabel.numberOfLines = 0;
        YMDualLabel.textAlignment = NSTextAlignmentCenter;
        YMDualLabel.textColor = [UIColor whiteColor];
        YMDualLabel.layer.cornerRadius = 6;
        YMDualLabel.layer.masksToBounds = YES;
        YMDualLabel.userInteractionEnabled = NO;
        YMDualLabel.translatesAutoresizingMaskIntoConstraints = NO;
        YMDualLabel.hidden = YES;
    }
    if (YMDualLabel.superview != playerView) {
        [YMDualLabel removeFromSuperview];
        [playerView addSubview:YMDualLabel];
        YMDualConstraints = nil; // force re-layout below
    }
    // Rebuild constraints every time the position pref may have changed;
    // cheap enough at tick rate because we only rebuild on change.
    NSInteger position = INTFORVAL(DualCaptionPosition);
    static NSInteger lastPosition = -1;
    static __weak UIView *lastPlayerView = nil;
    if (!YMDualConstraints || position != lastPosition || lastPlayerView != playerView) {
        lastPosition = position;
        lastPlayerView = playerView;
        [NSLayoutConstraint deactivateConstraints:YMDualConstraints ?: @[]];
        NSMutableArray<NSLayoutConstraint *> *constraints = [NSMutableArray arrayWithObjects:
            [YMDualLabel.centerXAnchor constraintEqualToAnchor:playerView.centerXAnchor],
            [YMDualLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:playerView.leadingAnchor constant:12],
            [YMDualLabel.trailingAnchor constraintLessThanOrEqualToAnchor:playerView.trailingAnchor constant:-12],
            [YMDualLabel.widthAnchor constraintLessThanOrEqualToAnchor:playerView.widthAnchor multiplier:0.92],
            nil];
        switch (position) {
            case 1: // top, clear of the overlay button row
                [constraints addObject:[YMDualLabel.topAnchor constraintEqualToAnchor:playerView.topAnchor constant:54]];
                break;
            case 2: // center (explicit choice only)
                [constraints addObject:[YMDualLabel.centerYAnchor constraintEqualToAnchor:playerView.centerYAnchor]];
                break;
            default: // above the native caption row, clear of the seekbar
                [constraints addObject:[YMDualLabel.bottomAnchor constraintEqualToAnchor:playerView.bottomAnchor constant:-64]];
                break;
        }
        YMDualConstraints = constraints;
        [NSLayoutConstraint activateConstraints:constraints];
    }
    YMDualApplyStyle();
    [playerView bringSubviewToFront:YMDualLabel];
}

#pragma mark - In-player menu

static void YMDualRefresh(YTPlayerViewController *player) {
    YMDualReset();
    if (IS_ENABLED(DualCaptions)) YMDualFetch(player);
}

void YMDualCaptionsPresentMenu(YTPlayerViewController *player, UIView *sourceView) {
    UIViewController *presenter = sourceView._viewControllerForAncestor ?: (UIViewController *)player;
    if (!presenter) return;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    BOOL enabled = IS_ENABLED(DualCaptions);
    NSString *target = YMDualTargetLanguage();

    UIAlertController *menu = [UIAlertController alertControllerWithTitle:LOC(@"DUAL_CAPTIONS")
                                                                  message:nil
                                                           preferredStyle:UIAlertControllerStyleActionSheet];
    [menu addAction:[UIAlertAction actionWithTitle:enabled ? LOC(@"DUAL_CAPTIONS_TURN_OFF") : LOC(@"DUAL_CAPTIONS_TURN_ON")
                                              style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction *action) {
        [defaults setBool:!enabled forKey:DualCaptions];
        YMDualRefresh(player);
    }]];

    // Translation language (second row)
    NSArray<NSString *> *languages = @[@"ru", @"en", @"uk", @"es", @"de", @"fr", @"pt", @"it", @"ja", @"ko", @"zh", @"ar", @"tr", @"pl"];
    for (NSString *code in languages) {
        NSString *name = [[NSLocale currentLocale] localizedStringForLanguageCode:code] ?: code;
        NSString *title = [NSString stringWithFormat:@"%@: %@%@", LOC(@"DUAL_CAPTIONS_LANG"), name,
                           [code isEqualToString:target] ? @" ✓" : @""];
        [menu addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault
                                                handler:^(__unused UIAlertAction *action) {
            [YMLanguageStore saveCodes:@[code] forKey:DualCaptionLangs];
            [defaults setBool:YES forKey:DualCaptions];
            YMDualRefresh(player);
        }]];
    }

    // Original track (native row)
    NSArray *nativeTracks = nil;
    id activeTrack = nil;
    @try {
        nativeTracks = [player.activeVideo availableCaptionTracks];
        activeTrack = [player.activeVideo activeCaptionTrack];
    } @catch (id ex) {}
    for (id track in nativeTracks) {
        NSString *code = nil;
        @try { code = [track languageCode]; } @catch (id ex) {}
        if (code.length == 0) continue;
        NSString *name = [[NSLocale currentLocale] localizedStringForLanguageCode:code] ?: code;
        NSString *title = [NSString stringWithFormat:@"%@: %@%@", LOC(@"DUAL_CAPTIONS_ORIGINAL"), name,
                           track == activeTrack ? @" ✓" : @""];
        [menu addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault
                                                handler:^(__unused UIAlertAction *action) {
            @try { [player.activeVideo setActiveCaptionTrack:track source:0]; } @catch (id ex) {}
        }]];
    }
    if (nativeTracks.count > 0) {
        [menu addAction:[UIAlertAction actionWithTitle:LOC(@"DUAL_CAPTIONS_ORIGINAL_OFF")
                                                  style:UIAlertActionStyleDefault
                                                handler:^(__unused UIAlertAction *action) {
            @try { [player.activeVideo setActiveCaptionTrack:nil source:0]; } @catch (id ex) {}
        }]];
    }

    // Position / background / size, applied live and saved to the same prefs
    NSArray<NSString *> *positions = @[LOC(@"DUAL_CAPTIONS_ABOVE"), LOC(@"DUAL_CAPTIONS_TOP"), LOC(@"DUAL_CAPTIONS_CENTER")];
    for (NSInteger i = 0; i < (NSInteger)positions.count; i++) {
        NSString *title = [NSString stringWithFormat:@"%@: %@%@", LOC(@"DUAL_CAPTIONS_POSITION"), positions[i],
                           INTFORVAL(DualCaptionPosition) == i ? @" ✓" : @""];
        [menu addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault
                                                handler:^(__unused UIAlertAction *action) {
            [defaults setInteger:i forKey:DualCaptionPosition];
        }]];
    }
    NSArray<NSString *> *backgrounds = @[LOC(@"DUAL_CAPTIONS_BG_NONE"), LOC(@"DUAL_CAPTIONS_BG_TRANSLUCENT"), LOC(@"DUAL_CAPTIONS_BG_DARK")];
    NSInteger currentBackground = [defaults objectForKey:DualCaptionBackground]
        ? [defaults integerForKey:DualCaptionBackground] : 1;
    for (NSInteger i = 0; i < (NSInteger)backgrounds.count; i++) {
        NSString *title = [NSString stringWithFormat:@"%@: %@%@", LOC(@"DUAL_CAPTIONS_BACKGROUND"), backgrounds[i],
                           currentBackground == i ? @" ✓" : @""];
        [menu addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault
                                                handler:^(__unused UIAlertAction *action) {
            [defaults setInteger:i forKey:DualCaptionBackground];
            YMDualApplyStyle();
        }]];
    }
    [menu addAction:[UIAlertAction actionWithTitle:LOC(@"DUAL_CAPTIONS_SMALLER") style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction *action) {
        CGFloat size = [defaults floatForKey:DualCaptionSize];
        if (size < 10 || size > 24) size = 13;
        [defaults setFloat:MAX(10, size - 1) forKey:DualCaptionSize];
        YMDualApplyStyle();
    }]];
    [menu addAction:[UIAlertAction actionWithTitle:LOC(@"DUAL_CAPTIONS_BIGGER") style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction *action) {
        CGFloat size = [defaults floatForKey:DualCaptionSize];
        if (size < 10 || size > 24) size = 13;
        [defaults setFloat:MIN(24, size + 1) forKey:DualCaptionSize];
        YMDualApplyStyle();
    }]];

    [menu addAction:[UIAlertAction actionWithTitle:LOC(@"DUAL_CAPTIONS_TRANSCRIPT") style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction *action) {
        @try {
            id overlay = [player activeVideoPlayerOverlay];
            id cvc = [overlay valueForKey:@"_captionOverlayViewController"];
            if (cvc) [YMOverlayHelpers showTranscript:cvc];
        } @catch (id ex) {}
    }]];
    [menu addAction:[UIAlertAction actionWithTitle:LOC(@"CANCEL") style:UIAlertActionStyleCancel handler:nil]];
    menu.popoverPresentationController.sourceView = sourceView;
    menu.popoverPresentationController.sourceRect = sourceView.bounds;
    [presenter presentViewController:menu animated:YES completion:nil];
}

static void YMDualTick(YTPlayerViewController *player) {
    if (!IS_ENABLED(DualCaptions)) { if (YMDualLabel && !YMDualLabel.hidden) YMDualHide(); return; }
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - YMDualLastTick < 0.2) return;
    YMDualLastTick = now;
    BOOL vertical = NO, ad = NO;
    @try { vertical = [player isCurrentVideoVertical]; } @catch (id ex) {}
    @try { ad = [player isPlayingAd]; } @catch (id ex) {}
    if (vertical || ad) { YMDualHide(); return; }
    // Fetch lazily too: didActivate can fire before caption tracks are known.
    if (!YMDualCues) YMDualFetch(player);
    if (YMDualCues.count == 0) { YMDualHide(); return; }
    NSTimeInterval time = 0;
    @try { time = [player currentVideoMediaTime]; } @catch (id ex) {}
    YMDualCue *current = nil;
    for (YMDualCue *cue in YMDualCues) {
        if (time >= cue.start && time < cue.end) { current = cue; break; }
        if (cue.start > time) break;
    }
    if (!current) { YMDualHide(); return; }
    UIView *playerView = nil;
    @try { playerView = [player playerView]; } @catch (id ex) {}
    if (!playerView) { YMDualHide(); return; }
    YMDualEnsureLabel(playerView);
    if (![YMDualLabel.text isEqualToString:current.text]) YMDualLabel.text = current.text;
    YMDualLabel.hidden = NO;
}

%hook YTPlayerViewController

- (void)playbackController:(id)controller didActivateVideo:(id)video withPlaybackData:(id)data {
    %orig;
    if (IS_ENABLED(DualCaptions)) YMDualFetch(self);
    else YMDualReset();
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
