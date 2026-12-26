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

static UILabel *YMDualLabel;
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

static void YMDualEnsureLabel(UIView *playerView) {
    if (!playerView) return;
    if (!YMDualLabel) {
        YMDualLabel = [UILabel new];
        YMDualLabel.numberOfLines = 0;
        YMDualLabel.textAlignment = NSTextAlignmentCenter;
        YMDualLabel.textColor = [UIColor whiteColor];
        YMDualLabel.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.65];
        YMDualLabel.layer.cornerRadius = 6;
        YMDualLabel.layer.masksToBounds = YES;
        YMDualLabel.userInteractionEnabled = NO;
        YMDualLabel.translatesAutoresizingMaskIntoConstraints = NO;
        YMDualLabel.hidden = YES;
    }
    if (YMDualLabel.superview != playerView) {
        [YMDualLabel removeFromSuperview];
        [playerView addSubview:YMDualLabel];
        BOOL top = INTFORVAL(DualCaptionPosition) == 1;
        NSMutableArray<NSLayoutConstraint *> *constraints = [NSMutableArray arrayWithObjects:
            [YMDualLabel.centerXAnchor constraintEqualToAnchor:playerView.centerXAnchor],
            [YMDualLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:playerView.leadingAnchor constant:12],
            [YMDualLabel.trailingAnchor constraintLessThanOrEqualToAnchor:playerView.trailingAnchor constant:-12],
            nil];
        // Above the native caption row, clear of the seekbar; or pinned to the top.
        [constraints addObject:top
            ? [YMDualLabel.topAnchor constraintEqualToAnchor:playerView.topAnchor constant:16]
            : [YMDualLabel.bottomAnchor constraintEqualToAnchor:playerView.bottomAnchor constant:-72]];
        [NSLayoutConstraint activateConstraints:constraints];
    }
    CGFloat size = [[NSUserDefaults standardUserDefaults] floatForKey:DualCaptionSize];
    if (size < 10 || size > 32) size = 17;
    YMDualLabel.font = [UIFont boldSystemFontOfSize:size];
    [playerView bringSubviewToFront:YMDualLabel];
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
