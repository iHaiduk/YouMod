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

static NSArray<NSLayoutConstraint *> *YMDualConstraints;
static BOOL YMDualDragging;

@interface YMDualCaptionLabel : UILabel
@end
@implementation YMDualCaptionLabel
// One recognizer grabs and drags. The old design enabled a separate pan
// recognizer from the long-press Began handler, but a recognizer enabled
// mid-touch never joins that touch sequence, so the row scaled up and
// then never moved. The tick also rebuilt the preset constraints while
// dragging (they were nilled), snapping the row back.
- (void)ymDualHold:(UILongPressGestureRecognizer *)hold {
    UIView *playerView = self.superview;
    static CGPoint grabOffset;
    static BOOL moved;
    if (hold.state == UIGestureRecognizerStateBegan) {
        if (!playerView) return;
        YMDualDragging = YES;
        moved = NO;
        CGPoint touch = [hold locationInView:playerView];
        grabOffset = CGPointMake(self.center.x - touch.x, self.center.y - touch.y);
        // Free the row from its preset/manual constraints while dragging;
        // the tick rebuilds them from the saved fractions on release.
        [NSLayoutConstraint deactivateConstraints:YMDualConstraints ?: @[]];
        YMDualConstraints = nil;
        self.transform = CGAffineTransformMakeScale(1.06, 1.06);
        [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
    } else if (hold.state == UIGestureRecognizerStateChanged) {
        if (!playerView || !YMDualDragging) return;
        moved = YES;
        CGPoint touch = [hold locationInView:playerView];
        CGPoint center = CGPointMake(touch.x + grabOffset.x, touch.y + grabOffset.y);
        UIEdgeInsets safe = playerView.safeAreaInsets;
        CGFloat halfW = self.bounds.size.width / 2, halfH = self.bounds.size.height / 2;
        center.x = MIN(MAX(center.x, safe.left + halfW + 4),
                       playerView.bounds.size.width - safe.right - halfW - 4);
        center.y = MIN(MAX(center.y, safe.top + halfH + 4),
                       playerView.bounds.size.height - safe.bottom - halfH - 4);
        self.center = center;
    } else if (hold.state == UIGestureRecognizerStateEnded ||
               hold.state == UIGestureRecognizerStateCancelled) {
        // Cleanup first: the label may have left the hierarchy mid-drag,
        // and a stuck YMDualDragging would freeze the row forever.
        self.transform = CGAffineTransformIdentity;
        BOOL wasDragging = YMDualDragging;
        YMDualDragging = NO;   // tick rebuilds constraints now
        if (!wasDragging || !moved || !playerView) return;
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        CGFloat fx = self.center.x / MAX(playerView.bounds.size.width, 1);
        CGFloat fy = self.center.y / MAX(playerView.bounds.size.height, 1);
        [defaults setFloat:MIN(MAX(fx, 0), 1) forKey:DualCaptionManualX];
        [defaults setFloat:MIN(MAX(fy, 0), 1) forKey:DualCaptionManualY];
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

static UILabel *YMDualLabel;
static NSArray<YMDualCue *> *YMDualCues;
static NSString *YMDualVideoID;
static NSString *YMDualTargetLang;
static NSString *YMDualOriginalLang;
static NSUInteger YMDualFetchGeneration;
static NSTimeInterval YMDualLastTick;
static BOOL YMDualSuspended;        // captions button turned both rows off
static BOOL YMDualOwnTrackChange;   // our menu changing the native track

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

static BOOL YMDualManualPosition(CGFloat *x, CGFloat *y) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if (![defaults objectForKey:DualCaptionManualX] || ![defaults objectForKey:DualCaptionManualY]) return NO;
    *x = [defaults floatForKey:DualCaptionManualX];
    *y = [defaults floatForKey:DualCaptionManualY];
    return YES;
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
    YMDualOriginalLang = nil;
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
    // Translate from the track the user picked as the original row, so
    // changing the original changes what the translation is made from.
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
    if (!baseTrack) return nil; // only the target language exists; native row already shows it
    if (targetTrack) return [NSURL URLWithString:targetTrack.vttURL];
    NSString *url = [NSString stringWithFormat:@"%@&tlang=%@", baseTrack.vttURL, target];
    return [NSURL URLWithString:url];
}

static void YMDualFetch(YTPlayerViewController *player) {
    if (!IS_ENABLED(DualCaptions) || YMDualSuspended || !YMDualTargetLanguage()) { YMDualReset(); return; }
    NSString *videoID = nil;
    @try { videoID = [player contentVideoID] ?: [player currentVideoID]; } @catch (id ex) {}
    NSString *target = YMDualTargetLanguage();
    NSString *original = nil;
    @try { original = [[player.activeVideo activeCaptionTrack] languageCode]; } @catch (id ex) {}
    if (videoID.length == 0) return;
    if ([videoID isEqualToString:YMDualVideoID] && [target isEqualToString:YMDualTargetLang] &&
        [YMDualBaseLang(original) isEqualToString:YMDualBaseLang(YMDualOriginalLang)] && YMDualCues) return;
    NSURL *url = YMDualCaptionURL(player, target);
    if (!url) { YMDualReset(); return; }
    YMDualVideoID = [videoID copy];
    YMDualTargetLang = [target copy];
    YMDualOriginalLang = [original copy];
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
        YMDualLabel.userInteractionEnabled = YES;
        UILongPressGestureRecognizer *hold = [[UILongPressGestureRecognizer alloc]
            initWithTarget:YMDualLabel action:@selector(ymDualHold:)];
        hold.minimumPressDuration = 0.6;
        hold.allowableMovement = 30;
        // Once the row is grabbed, the player's own gestures must not
        // also take the finger (seek/controls while dragging).
        hold.cancelsTouchesInView = YES;
        [YMDualLabel addGestureRecognizer:hold];
        YMDualLabel.translatesAutoresizingMaskIntoConstraints = NO;
        YMDualLabel.hidden = YES;
    }
    if (YMDualLabel.superview != playerView) {
        [YMDualLabel removeFromSuperview];
        [playerView addSubview:YMDualLabel];
        YMDualConstraints = nil; // force re-layout below
    }
    // Rebuild constraints every time the position may have changed;
    // cheap enough at tick rate because we only rebuild on change.
    NSInteger position = YMDualPosition();
    CGFloat manualX = 0, manualY = 0;
    BOOL manual = YMDualManualPosition(&manualX, &manualY);
    static NSInteger lastPosition = -1;
    static __weak UIView *lastPlayerView = nil;
    static CGSize lastBounds = {0, 0};
    static CGFloat lastManualX = -1, lastManualY = -1;
    static BOOL lastManual = NO;
    BOOL boundsChanged = !CGSizeEqualToSize(lastBounds, playerView.bounds.size);
    if (!YMDualDragging &&
        (!YMDualConstraints || position != lastPosition || lastPlayerView != playerView ||
        manual != lastManual ||
        (manual && (boundsChanged || manualX != lastManualX || manualY != lastManualY)))) {
        lastPosition = position;
        lastManual = manual;
        lastPlayerView = playerView;
        lastBounds = playerView.bounds.size;
        lastManualX = manualX; lastManualY = manualY;
        [NSLayoutConstraint deactivateConstraints:YMDualConstraints ?: @[]];
        NSMutableArray<NSLayoutConstraint *> *constraints = [NSMutableArray arrayWithObjects:
            [YMDualLabel.widthAnchor constraintLessThanOrEqualToAnchor:playerView.widthAnchor multiplier:0.92],
            [YMDualLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:playerView.safeAreaLayoutGuide.leadingAnchor constant:8],
            [YMDualLabel.trailingAnchor constraintLessThanOrEqualToAnchor:playerView.safeAreaLayoutGuide.trailingAnchor constant:-8],
            nil];
        if (manual) {
            // Dragged position, stored as fractions so it survives
            // rotation and the next video.
            // Center below required priority: a wider/taller next cue at
            // the edge must yield to the safe-area inequalities, not break
            // an arbitrary required constraint.
            NSLayoutConstraint *centerX = [NSLayoutConstraint constraintWithItem:YMDualLabel
                attribute:NSLayoutAttributeCenterX relatedBy:NSLayoutRelationEqual
                toItem:playerView attribute:NSLayoutAttributeLeading multiplier:1
                constant:manualX * playerView.bounds.size.width];
            centerX.priority = UILayoutPriorityDefaultHigh;
            NSLayoutConstraint *centerY = [NSLayoutConstraint constraintWithItem:YMDualLabel
                attribute:NSLayoutAttributeCenterY relatedBy:NSLayoutRelationEqual
                toItem:playerView attribute:NSLayoutAttributeTop multiplier:1
                constant:manualY * playerView.bounds.size.height];
            centerY.priority = UILayoutPriorityDefaultHigh;
            [constraints addObject:centerX];
            [constraints addObject:centerY];
            [constraints addObject:[YMDualLabel.topAnchor
                constraintGreaterThanOrEqualToAnchor:playerView.safeAreaLayoutGuide.topAnchor constant:4]];
            [constraints addObject:[YMDualLabel.bottomAnchor
                constraintLessThanOrEqualToAnchor:playerView.safeAreaLayoutGuide.bottomAnchor constant:-4]];
        } else {
            [constraints addObject:[YMDualLabel.centerXAnchor constraintEqualToAnchor:playerView.centerXAnchor]];
            switch (position) {
                case 1: // literally at the top, minimal safe-area inset
                    [constraints addObject:[YMDualLabel.topAnchor
                        constraintEqualToAnchor:playerView.safeAreaLayoutGuide.topAnchor constant:8]];
                    break;
                case 2: // center (explicit choice only)
                    [constraints addObject:[YMDualLabel.centerYAnchor constraintEqualToAnchor:playerView.centerYAnchor]];
                    break;
                default: // bottom, above the native caption row and seekbar
                    [constraints addObject:[YMDualLabel.bottomAnchor constraintEqualToAnchor:playerView.bottomAnchor constant:-64]];
                    break;
            }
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
    if (enabled && YMDualTargetLanguage()) [self ensureOriginalTrack];
    YMDualRefresh(self.player);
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
        default: return 6;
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
                case 4:
                    cell.textLabel.text = LOC(@"DUAL_CAPTIONS_TRANSCRIPT");
                    break;
                default: {
                    CGFloat mx = 0, my = 0;
                    BOOL manual = YMDualManualPosition(&mx, &my);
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
            YMDualOwnTrackChange = YES;
            @try { [self.player.activeVideo setActiveCaptionTrack:track source:0]; } @catch (id ex) {}
            YMDualOwnTrackChange = NO;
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
                [YMLanguageStore saveCodes:@[] forKey:DualCaptionLangs];
                YMDualRefresh(self.player);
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
                case 5:
                    [defaults removeObjectForKey:DualCaptionManualX];
                    [defaults removeObjectForKey:DualCaptionManualY];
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

static void YMDualTick(YTPlayerViewController *player) {
    if (YMDualDragging) return;   // cue gap must not hide the row mid-drag
    if (!IS_ENABLED(DualCaptions) || YMDualSuspended || !YMDualTargetLanguage()) {
        if (YMDualLabel && !YMDualLabel.hidden) YMDualHide();
        return;
    }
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
    // Native row sits a little higher than stock so the two rows and the
    // seekbar do not crowd each other.
    @try {
        id overlay = [player activeVideoPlayerOverlay];
        UIView *captionView = [[overlay valueForKey:@"_captionOverlayViewController"] view];
        if (captionView && captionView != playerView)
            captionView.transform = CGAffineTransformMakeTranslation(0, -14);
    } @catch (id ex) {}
}

%hook YTSingleVideoController
// The player's captions button toggles the native row; the second row
// follows it: off hides both, on brings both back in the picked languages.
- (void)setActiveCaptionTrack:(MLInnerTubeCaptionTrack *)track source:(NSInteger)source {
    %orig;
    if (YMDualOwnTrackChange || !IS_ENABLED(DualCaptions) || !YMDualTargetLanguage()) return;
    if (track == nil) {
        YMDualSuspended = YES;
        YMDualReset();
    } else if (YMDualSuspended) {
        YMDualSuspended = NO;
        YTPlayerViewController *player = YouModCurrentPlayerViewController;
        if (player) YMDualFetch(player);
    }
}
%end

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
