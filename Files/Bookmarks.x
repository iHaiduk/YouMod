// Bookmarks.x — bookmarks with notes at video timestamps.
//
// Entry points: an overlay button ("bookmark.video", visible by default,
// can be hidden/reordered in the overlay button settings), two items in
// the player's gear menu (same detection as DualCaptions.x), a bookmark
// button in the Downloads tab header (YMLibrary.x), a settings row
// (Settings.x), and the "Open" button on the saved confirmation.
//
// Storage: Application Support/YouMod/Bookmarks.json — an array of
// dictionaries {id, videoID, title, channel, seconds, note, createdAt,
// thumbnailURL}, newest first. Optional fields are omitted when empty.
//
// Opening a bookmark: the watch navigation command (same mechanism as
// PlayQueue.x) with a youtube:// fallback, plus a pending-seek state that
// the player hooks below apply once the target video is actually playing —
// the watch endpoint itself carries no start time.

#import "Headers.h"

#pragma mark - Localization

// LOC returns the key itself when a string is missing; fall back to English
// until the BOOKMARK_* strings land in the bundle (same pattern as PlayQueue).
static NSString *YMBMLoc(NSString *key, NSString *fallback) {
    NSString *s = LOC(key);
    return (s.length == 0 || [s isEqualToString:key]) ? fallback : s;
}

static NSString *YMBMFormatTimecode(double seconds) {
    if (!isfinite(seconds) || seconds < 0) seconds = 0;
    NSInteger total = (NSInteger)llround(seconds);
    NSInteger hours = total / 3600;
    NSInteger mins = (total % 3600) / 60;
    NSInteger secs = total % 60;
    if (hours > 0) return [NSString stringWithFormat:@"%ld:%02ld:%02ld", (long)hours, (long)mins, (long)secs];
    return [NSString stringWithFormat:@"%ld:%02ld", (long)mins, (long)secs];
}

static NSString *YMBMWatchURL(NSString *videoID, double seconds) {
    return [NSString stringWithFormat:@"https://www.youtube.com/watch?v=%@&t=%llds",
            videoID, (long long)llround(MAX(0, seconds))];
}

#pragma mark - Store

static NSString * const kYMBMChanged = @"YMBookmarksChanged";
static NSMutableArray<NSMutableDictionary *> *gBookmarks = nil; // newest first

static NSURL *YMBMFileURL(void) {
    NSURL *dir = [[NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                                       inDomains:NSUserDomainMask].firstObject
                  URLByAppendingPathComponent:@"YouMod" isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir URLByAppendingPathComponent:@"Bookmarks.json"];
}

static NSISO8601DateFormatter *YMBMDateFormatter(void) {
    static NSISO8601DateFormatter *formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [NSISO8601DateFormatter new];
        formatter.formatOptions = NSISO8601DateFormatWithInternetDateTime;
        formatter.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
    });
    return formatter;
}

static void YMBMLoad(void) {
    if (gBookmarks) return;
    gBookmarks = [NSMutableArray array];
    NSData *data = [NSData dataWithContentsOfURL:YMBMFileURL()];
    id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![json isKindOfClass:NSArray.class]) return;
    for (id entry in (NSArray *)json) {
        if (![entry isKindOfClass:NSDictionary.class]) continue;
        if (![entry[@"videoID"] isKindOfClass:NSString.class] || [entry[@"videoID"] length] == 0) continue;
        // Keep only known fields with the expected types, so a hand-edited
        // or corrupt file can't crash the list later.
        NSMutableDictionary *clean = [NSMutableDictionary dictionary];
        for (NSString *key in @[@"id", @"videoID", @"title", @"channel", @"note", @"createdAt", @"thumbnailURL"]) {
            if ([entry[key] isKindOfClass:NSString.class]) clean[key] = entry[key];
        }
        if ([entry[@"seconds"] isKindOfClass:NSNumber.class]) clean[@"seconds"] = entry[@"seconds"];
        [gBookmarks addObject:clean];
    }
    // createdAt is ISO-8601 UTC, so lexicographic order is chronological.
    [gBookmarks sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [(b[@"createdAt"] ?: @"") compare:(a[@"createdAt"] ?: @"")];
    }];
}

static void YMBMSave(void) {
    YMBMLoad();
    NSData *data = [NSJSONSerialization dataWithJSONObject:gBookmarks
                                                   options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                                     error:nil];
    if (data) [data writeToURL:YMBMFileURL() atomically:YES];
    [[NSNotificationCenter defaultCenter] postNotificationName:kYMBMChanged object:nil];
}

static NSString *YMBMString(NSDictionary *bookmark, NSString *key) {
    id value = bookmark[key];
    return [value isKindOfClass:NSString.class] ? value : @"";
}

static double YMBMSeconds(NSDictionary *bookmark) {
    id value = bookmark[@"seconds"];
    return [value isKindOfClass:NSNumber.class] ? [value doubleValue] : 0;
}

// Adds a bookmark, or folds it into an existing one at (nearly) the same
// moment of the same video. Returns 1 = added, 2 = note updated on the
// existing bookmark, 0 = duplicate without a note, nothing changed.
static NSInteger YMBMAddOrUpdate(NSMutableDictionary *bookmark) {
    YMBMLoad();
    NSString *videoID = bookmark[@"videoID"];
    double seconds = YMBMSeconds(bookmark);
    for (NSMutableDictionary *existing in gBookmarks) {
        if (![existing[@"videoID"] isEqualToString:videoID]) continue;
        if (fabs(YMBMSeconds(existing) - seconds) >= 1.0) continue;
        NSString *note = YMBMString(bookmark, @"note");
        if (note.length == 0) return 0;
        existing[@"note"] = note;
        YMBMSave();
        return 2;
    }
    [gBookmarks insertObject:bookmark atIndex:0];
    YMBMSave();
    return 1;
}

#pragma mark - Pending seek (open bookmark at its timestamp)

static NSString *gPendingVideoID = nil;
static double gPendingSeconds = 0;
static NSDate *gPendingDeadline = nil;
static NSDate *gPendingHardDeadline = nil;
static NSDate *gPendingLastAttempt = nil;
static BOOL gPendingSeekIssued = NO;      // we already seeked at least once
static BOOL gPendingSteadyPlayback = NO;  // position advanced plausibly at least once
static double gPendingLastObservedTime = -1;
static NSDate *gPendingLastObservedAt = nil;

static void YMBMClearPendingSeek(void) {
    gPendingVideoID = nil;
    gPendingDeadline = nil;
    gPendingHardDeadline = nil;
    gPendingLastAttempt = nil;
    gPendingLastObservedAt = nil;
    gPendingSeekIssued = NO;
    gPendingSteadyPlayback = NO;
    gPendingLastObservedTime = -1;
}

static void YMBMArmPendingSeek(NSString *videoID, double seconds) {
    gPendingVideoID = [videoID copy];
    gPendingSeconds = seconds;
    // Long enough for a slow load (attempts run until the deadline,
    // not a fixed count); ads extend it up to the hard deadline.
    gPendingDeadline = [NSDate dateWithTimeIntervalSinceNow:45];
    gPendingHardDeadline = [NSDate dateWithTimeIntervalSinceNow:180];
    gPendingLastAttempt = nil;
    gPendingLastObservedAt = nil;
    gPendingSeekIssued = NO;
    gPendingSteadyPlayback = NO;
    gPendingLastObservedTime = -1;
}

// During a pre-roll currentVideoID can be the ad's ID; contentVideoID
// still names the bookmarked video.
static BOOL YMBMPlayerMatchesPending(YTPlayerViewController *player) {
    return [[player currentVideoID] isEqualToString:gPendingVideoID] ||
           [[player contentVideoID] isEqualToString:gPendingVideoID];
}

// Called from the player hooks. Seeks once the target video is playing
// in the MAIN player and not yet at the bookmark; retries every ~2.5s
// until the deadline because a seek issued while the player is still
// loading can be dropped. Never fights the user: reaching the target
// clears the state, and so does a manual seek — a position jump that
// lands away from the target after playback was steady or after our
// own seek. (The initial jump to a resume position, before any steady
// playback, is not a manual seek: the bookmark wins over resume.)
static void YMBMTryPendingSeek(YTPlayerViewController *player) {
    if (!gPendingVideoID || !player) return;
    // Inline feed previews of the same video must not consume or
    // receive the seek; only the main watch player counts.
    if (player != YouModCurrentPlayerViewController) return;
    NSDate *now = [NSDate date];
    if ([now compare:gPendingDeadline] == NSOrderedDescending) { YMBMClearPendingSeek(); return; }
    if (!YMBMPlayerMatchesPending(player)) return;
    if (player.isPlayingAd) {
        // Don't burn the window on a pre-roll; keep waiting, bounded.
        // Ad time is not content time: drop the observation baseline.
        NSDate *extended = [now dateByAddingTimeInterval:10];
        if ([extended compare:gPendingHardDeadline] == NSOrderedAscending) gPendingDeadline = extended;
        gPendingLastObservedAt = nil;
        gPendingLastObservedTime = -1;
        return;
    }
    double target = gPendingSeconds;
    double duration = [player currentVideoTotalMediaTime];
    if (duration > 0 && target >= duration) target = MAX(0, duration - 2);
    double current = [player currentVideoMediaTime];
    if (fabs(current - target) <= 2.5) { YMBMClearPendingSeek(); return; }
    if (gPendingLastObservedAt) {
        double wallDelta = [now timeIntervalSinceDate:gPendingLastObservedAt];
        double delta = current - gPendingLastObservedTime;
        // Playback (even at 3x) cannot explain a bigger jump.
        BOOL jump = delta < -1.5 || delta > wallDelta * 3.5 + 1.5;
        if (jump && (gPendingSeekIssued || gPendingSteadyPlayback)) {
            NSLog(@"[YouMod] bookmarks: manual seek to %.0fs, dropping pending seek to %.0fs",
                  current, target);
            YMBMClearPendingSeek();
            return;
        }
        if (!jump && current > 0) gPendingSteadyPlayback = YES;
    }
    gPendingLastObservedTime = current;
    gPendingLastObservedAt = now;
    // Still loading: a seek now would be dropped. Wait for a duration
    // (or, if it never arrives, for the position to advance a while).
    if (duration <= 0 && !(gPendingSteadyPlayback && current > 1)) return;
    if (gPendingLastAttempt && [now timeIntervalSinceDate:gPendingLastAttempt] < 2.5) return;
    gPendingLastAttempt = now;
    gPendingSeekIssued = YES;
    NSLog(@"[YouMod] bookmarks: seeking %@ to %.0fs", gPendingVideoID, target);
    [player seekToTime:(CGFloat)target];
}

static void YMBMOpenVideo(NSString *videoID, double seconds) {
    YMBMArmPendingSeek(videoID, seconds);
    YTPlayerViewController *player = YouModCurrentPlayerViewController;
    if (player && [[player currentVideoID] isEqualToString:videoID]) {
        // Already on this video (list was opened over the watch page):
        // seek right away; the pending state stays as a backup. Mark
        // the seek as issued with the pre-seek position as baseline:
        // landing near the target clears the state, a dropped seek
        // retries, and a manual jump elsewhere drops it instead of
        // being rolled back.
        gPendingSeekIssued = YES;
        gPendingLastObservedTime = [player currentVideoMediaTime];
        gPendingLastObservedAt = [NSDate date];
        gPendingLastAttempt = gPendingLastObservedAt;
        [player seekToTime:(CGFloat)seconds];
        return;
    }
    id command = nil;
    Class cmdClass = %c(YTICommand), evClass = %c(YTCommandResponderEvent);
    if ([cmdClass respondsToSelector:@selector(watchNavigationEndpointWithVideoID:)])
        command = [cmdClass watchNavigationEndpointWithVideoID:videoID];
    id responder = player ?: [YMHelpers topViewController:nil];
    if (command && responder && [evClass respondsToSelector:@selector(eventWithCommand:fromView:entry:sendClick:firstResponder:)]) {
        @try {
            [[evClass eventWithCommand:command fromView:nil entry:nil sendClick:NO firstResponder:responder] send];
            NSLog(@"[YouMod] bookmarks: opened %@ via watch command", videoID);
            // The command can silently go nowhere when the responder is not
            // in YouTube's responder chain; verify and fall back to the URL.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (![gPendingVideoID isEqualToString:videoID]) return; // applied or user moved on
                YTPlayerViewController *current = YouModCurrentPlayerViewController;
                if ([[current currentVideoID] isEqualToString:videoID] ||
                    [[current contentVideoID] isEqualToString:videoID]) return; // landed (maybe on a pre-roll)
                NSLog(@"[YouMod] bookmarks: watch command did not land, opening %@ via youtube:// URL", videoID);
                NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"youtube://%@", videoID]];
                [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
            });
            return;
        } @catch (NSException *ex) {
            NSLog(@"[YouMod] bookmarks: watch command failed for %@: %@", videoID, ex);
        }
    }
    NSLog(@"[YouMod] bookmarks: opening %@ via youtube:// URL", videoID);
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"youtube://%@", videoID]];
    [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
}

#pragma mark - Note editor

static void YMBMPresentNoteEditor(UIViewController *presenter, NSString *title, NSString *message,
                                  NSString *initialNote, void (^save)(NSString *note)) {
    if (!presenter || [presenter isKindOfClass:UIAlertController.class]) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = initialNote;
        field.placeholder = YMBMLoc(@"BOOKMARK_NOTE_PLACEHOLDER", @"Note (optional)");
        field.returnKeyType = UIReturnKeyDone;
        field.autocapitalizationType = UITextAutocapitalizationTypeSentences;
    }];
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"CANCEL") style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"DONE") style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        NSString *note = [weakAlert.textFields.firstObject.text
                          stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: @"";
        if (save) save(note);
    }]];
    [presenter presentViewController:alert animated:YES completion:nil];
}

#pragma mark - List cell

@interface YMBookmarkCell : UITableViewCell
@property (nonatomic, strong) UIImageView *thumb;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *metaLabel;
@property (nonatomic, strong) UILabel *noteLabel;
@property (nonatomic, copy) NSString *thumbURLString;
- (void)configureWithBookmark:(NSDictionary *)bookmark;
@end

@implementation YMBookmarkCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (!self) return nil;
    _thumb = [UIImageView new];
    _thumb.contentMode = UIViewContentModeScaleAspectFill;
    _thumb.clipsToBounds = YES;
    _thumb.layer.cornerRadius = 8;
    _thumb.backgroundColor = UIColor.tertiarySystemFillColor;
    _titleLabel = [UILabel new];
    _titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    _titleLabel.numberOfLines = 2;
    _metaLabel = [UILabel new];
    _metaLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
    _metaLabel.textColor = UIColor.secondaryLabelColor;
    _metaLabel.numberOfLines = 1;
    _noteLabel = [UILabel new];
    _noteLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    _noteLabel.textColor = UIColor.secondaryLabelColor;
    _noteLabel.numberOfLines = 2;
    UIStackView *texts = [[UIStackView alloc] initWithArrangedSubviews:@[_titleLabel, _metaLabel, _noteLabel]];
    texts.axis = UILayoutConstraintAxisVertical;
    texts.spacing = 2;
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[_thumb, texts]];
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
        [_thumb.widthAnchor constraintEqualToConstant:112],
        [_thumb.heightAnchor constraintEqualToConstant:63],
    ]];
    // The thumbnail keeps its size; the text column takes the rest.
    [_thumb setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [_thumb setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    return self;
}

- (void)configureWithBookmark:(NSDictionary *)bookmark {
    NSString *videoID = YMBMString(bookmark, @"videoID");
    NSString *title = YMBMString(bookmark, @"title");
    self.titleLabel.text = title.length ? title : videoID;
    NSMutableString *meta = [YMBMFormatTimecode(YMBMSeconds(bookmark)) mutableCopy];
    NSString *channel = YMBMString(bookmark, @"channel");
    if (channel.length) [meta appendFormat:@" · %@", channel];
    NSDate *created = [YMBMDateFormatter() dateFromString:YMBMString(bookmark, @"createdAt")];
    if (created) {
        static NSDateFormatter *dayFormatter;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            dayFormatter = [NSDateFormatter new];
            dayFormatter.dateStyle = NSDateFormatterMediumStyle;
            dayFormatter.timeStyle = NSDateFormatterNoStyle;
        });
        [meta appendFormat:@" · %@", [dayFormatter stringFromDate:created]];
    }
    self.metaLabel.text = meta;
    NSString *note = YMBMString(bookmark, @"note");
    self.noteLabel.text = note;
    self.noteLabel.hidden = note.length == 0;

    NSString *urlString = YMBMString(bookmark, @"thumbnailURL");
    if (urlString.length == 0)
        urlString = [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/mqdefault.jpg", videoID];
    if ([self.thumbURLString isEqualToString:urlString]) return;
    self.thumbURLString = urlString;
    self.thumb.image = nil;
    static NSCache<NSString *, UIImage *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSCache new]; });
    UIImage *hit = [cache objectForKey:urlString];
    if (hit) { self.thumb.image = hit; return; }
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) return;
    [[NSURLSession.sharedSession dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *r, NSError *err) {
        UIImage *img = data ? [UIImage imageWithData:data] : nil;
        if (!img) return;
        [cache setObject:img forKey:urlString];
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([self.thumbURLString isEqualToString:urlString]) self.thumb.image = img;
        });
    }] resume];
}

@end

#pragma mark - List

@interface YMBookmarksListViewController : UITableViewController
@end

@implementation YMBookmarksListViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    YMBMLoad();
    self.title = YMBMLoc(@"BOOKMARKS", @"Bookmarks");
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 84;
    [self.tableView registerClass:YMBookmarkCell.class forCellReuseIdentifier:@"bookmark"];
    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemClose
                                                      target:self action:@selector(close)];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"square.and.arrow.up"]
                                         style:UIBarButtonItemStylePlain
                                        target:self action:@selector(exportTapped:)];
    self.navigationItem.rightBarButtonItem.accessibilityLabel = YMBMLoc(@"BOOKMARK_EXPORT", @"Export bookmarks");
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(refresh)
                                                 name:kYMBMChanged object:nil];
}

- (void)dealloc { [[NSNotificationCenter defaultCenter] removeObserver:self]; }
- (void)refresh { [self.tableView reloadData]; }
- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    if (gBookmarks.count == 0) {
        UILabel *l = [UILabel new];
        l.text = YMBMLoc(@"BOOKMARKS_EMPTY",
                         @"No bookmarks yet. Tap the bookmark button in the player to save a moment with a note.");
        l.numberOfLines = 0;
        l.textColor = UIColor.secondaryLabelColor;
        l.textAlignment = NSTextAlignmentCenter;
        l.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
        tv.backgroundView = l;
    } else tv.backgroundView = nil;
    self.navigationItem.rightBarButtonItem.enabled = gBookmarks.count > 0;
    return gBookmarks.count;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    YMBookmarkCell *cell = [tv dequeueReusableCellWithIdentifier:@"bookmark" forIndexPath:ip];
    [cell configureWithBookmark:gBookmarks[ip.row]];
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    if (ip.row >= (NSInteger)gBookmarks.count) return;
    NSDictionary *bookmark = gBookmarks[ip.row];
    NSString *videoID = YMBMString(bookmark, @"videoID");
    double seconds = YMBMSeconds(bookmark);
    // Dismiss the whole modal stack (list, and settings under it when the
    // list was opened from there) so the video is actually visible.
    UIViewController *root = self;
    while (root.presentingViewController) root = root.presentingViewController;
    [root dismissViewControllerAnimated:YES completion:^{
        YMBMOpenVideo(videoID, seconds);
    }];
}

- (void)editNoteAtIndexPath:(NSIndexPath *)ip {
    if (ip.row >= (NSInteger)gBookmarks.count) return;
    NSMutableDictionary *bookmark = gBookmarks[ip.row];
    NSString *title = YMBMString(bookmark, @"title");
    YMBMPresentNoteEditor(self,
                          [NSString stringWithFormat:@"%@ · %@",
                           YMBMLoc(@"BOOKMARK_EDIT_NOTE", @"Edit note"),
                           YMBMFormatTimecode(YMBMSeconds(bookmark))],
                          title.length ? title : YMBMString(bookmark, @"videoID"),
                          YMBMString(bookmark, @"note"),
                          ^(NSString *note) {
        if (note.length) bookmark[@"note"] = note;
        else [bookmark removeObjectForKey:@"note"];
        YMBMSave(); // posts the change; the list reloads via the observer
    });
}

- (void)deleteAtIndexPath:(NSIndexPath *)ip {
    if (ip.row >= (NSInteger)gBookmarks.count) return;
    NSLog(@"[YouMod] bookmarks: removed %@ at %.0fs",
          gBookmarks[ip.row][@"videoID"], YMBMSeconds(gBookmarks[ip.row]));
    [gBookmarks removeObjectAtIndex:ip.row];
    YMBMSave();
    // The change notification reloads the table; no row animation bookkeeping.
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tv
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)ip {
    __weak typeof(self) weakSelf = self;
    UIContextualAction *remove = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
                                                                          title:LOC(@"DELETE")
                                                                        handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
        [weakSelf deleteAtIndexPath:ip];
        done(YES);
    }];
    remove.image = [UIImage systemImageNamed:@"trash"];
    return [UISwipeActionsConfiguration configurationWithActions:@[remove]];
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tv
    leadingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)ip {
    __weak typeof(self) weakSelf = self;
    UIContextualAction *edit = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
                                                                        title:YMBMLoc(@"BOOKMARK_EDIT_NOTE", @"Edit note")
                                                                      handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
        [weakSelf editNoteAtIndexPath:ip];
        done(YES);
    }];
    edit.image = [UIImage systemImageNamed:@"pencil"];
    edit.backgroundColor = [YMHelpers accentColor];
    return [UISwipeActionsConfiguration configurationWithActions:@[edit]];
}

- (UIContextMenuConfiguration *)tableView:(UITableView *)tv
    contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)ip point:(CGPoint)point {
    if (ip.row >= (NSInteger)gBookmarks.count) return nil;
    __weak typeof(self) weakSelf = self;
    return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil
        actionProvider:^UIMenu *(NSArray<UIMenuElement *> *suggested) {
            UIAction *edit = [UIAction actionWithTitle:YMBMLoc(@"BOOKMARK_EDIT_NOTE", @"Edit note")
                                                 image:[UIImage systemImageNamed:@"pencil"] identifier:nil
                                               handler:^(__kindof UIAction *action) {
                [weakSelf editNoteAtIndexPath:ip];
            }];
            UIAction *copy = [UIAction actionWithTitle:YMBMLoc(@"BOOKMARK_COPY_LINK", @"Copy link with timestamp")
                                                 image:[UIImage systemImageNamed:@"link"] identifier:nil
                                               handler:^(__kindof UIAction *action) {
                if (ip.row >= (NSInteger)gBookmarks.count) return;
                NSDictionary *bookmark = gBookmarks[ip.row];
                UIPasteboard.generalPasteboard.string =
                    YMBMWatchURL(YMBMString(bookmark, @"videoID"), YMBMSeconds(bookmark));
                YouModSendSuccess(YMBMLoc(@"BOOKMARK_LINK_COPIED", @"Link copied"));
            }];
            UIAction *remove = [UIAction actionWithTitle:LOC(@"DELETE")
                                                   image:[UIImage systemImageNamed:@"trash"] identifier:nil
                                                 handler:^(__kindof UIAction *action) {
                [weakSelf deleteAtIndexPath:ip];
            }];
            remove.attributes = UIMenuElementAttributesDestructive;
            return [UIMenu menuWithChildren:@[edit, copy, remove]];
        }];
}

#pragma mark Export

- (NSString *)exportText {
    NSMutableArray<NSString *> *blocks = [NSMutableArray array];
    for (NSDictionary *bookmark in gBookmarks) {
        NSMutableString *block = [NSMutableString string];
        NSString *title = YMBMString(bookmark, @"title");
        [block appendString:title.length ? title : YMBMString(bookmark, @"videoID")];
        NSString *channel = YMBMString(bookmark, @"channel");
        if (channel.length) [block appendFormat:@" — %@", channel];
        [block appendFormat:@"\n%@", YMBMFormatTimecode(YMBMSeconds(bookmark))];
        NSString *note = YMBMString(bookmark, @"note");
        if (note.length) [block appendFormat:@" %@", note];
        [block appendFormat:@"\n%@", YMBMWatchURL(YMBMString(bookmark, @"videoID"), YMBMSeconds(bookmark))];
        [blocks addObject:block];
    }
    return [blocks componentsJoinedByString:@"\n\n"];
}

- (void)exportTapped:(UIBarButtonItem *)sender {
    if (gBookmarks.count == 0) return;
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:YMBMLoc(@"BOOKMARK_EXPORT", @"Export bookmarks")
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:YMBMLoc(@"BOOKMARK_EXPORT_TEXT", @"Export as text")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        YouModShareItem([weakSelf exportText], weakSelf, nil);
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:YMBMLoc(@"BOOKMARK_EXPORT_JSON", @"Export as JSON")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        NSData *data = [NSJSONSerialization dataWithJSONObject:gBookmarks
                                                       options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                                         error:nil];
        if (!data) return;
        NSURL *url = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:@"YouMod-Bookmarks.json"]];
        if ([data writeToURL:url atomically:YES]) YouModShareFile(url, weakSelf, nil);
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:LOC(@"CANCEL") style:UIAlertActionStyleCancel handler:nil]];
    // iPad popover anchor for the action sheet itself.
    sheet.popoverPresentationController.barButtonItem = sender;
    [self presentViewController:sheet animated:YES completion:nil];
}

@end

@interface YMBookmarks : NSObject
+ (void)presentListFromViewController:(UIViewController *)presenter;
+ (void)presentAddBookmarkForPlayer:(YTPlayerViewController *)player sourceView:(UIView *)sourceView;
+ (NSUInteger)count;
@end

#pragma mark - Saved confirmation

// Short confirmation after saving, with a direct way into the list —
// a toast alone left users wondering where the bookmark went.
static void YMBMPresentSavedConfirmation(NSString *message) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UIViewController *presenter = [YMHelpers topViewController:nil];
        if (!presenter || [presenter isKindOfClass:UIAlertController.class]) return;
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:message
                                                                       message:YMBMLoc(@"BOOKMARK_SAVED_HINT",
                                                                                       @"Find it anytime: profile, Bookmarks above History, or the player gear menu.")
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:YMBMLoc(@"BOOKMARK_OPEN", @"Open")
                                                  style:UIAlertActionStyleDefault
                                                handler:^(__unused UIAlertAction *action) {
            // Wait out this alert's dismissal, or topViewController is
            // still the closing alert and presentation silently fails.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [YMBookmarks presentListFromViewController:nil];
            });
        }]];
        [alert addAction:[UIAlertAction actionWithTitle:LOC(@"DONE") style:UIAlertActionStyleCancel handler:nil]];
        [presenter presentViewController:alert animated:YES completion:nil];
    });
}

#pragma mark - Public API

@implementation YMBookmarks

+ (NSUInteger)count {
    YMBMLoad();
    return gBookmarks.count;
}

+ (void)presentListFromViewController:(UIViewController *)presenter {
    YMBookmarksListViewController *vc =
        [[YMBookmarksListViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    UIViewController *host = presenter ?: [YMHelpers topViewController:nil];
    [host presentViewController:nav animated:YES completion:nil];
}

+ (void)presentAddBookmarkForPlayer:(YTPlayerViewController *)player sourceView:(UIView *)sourceView {
    (void)sourceView; // reserved for popover anchoring; the alert goes to the top VC
    if (!player) player = YouModCurrentPlayerViewController;
    NSString *videoID = player ? (YouModVideoIDForPlayer(player) ?: [player currentVideoID]) : nil;
    if (videoID.length == 0 || player.isPlayingAd) {
        YouModSendError(YMBMLoc(@"BOOKMARK_NO_VIDEO", @"No video to bookmark"));
        return;
    }
    // Snapshot everything now: the video keeps playing behind the alert,
    // but the bookmark must stay at the moment of the tap.
    double seconds = [player currentVideoMediaTime];
    if (!isfinite(seconds) || seconds < 0) seconds = 0;
    NSMutableDictionary *bookmark = [@{
        @"id": NSUUID.UUID.UUIDString,
        @"videoID": videoID,
        @"seconds": @(seconds),
        @"createdAt": [YMBMDateFormatter() stringFromDate:[NSDate date]],
    } mutableCopy];
    NSString *title = YouModTitleForPlayer(player);
    if (title.length) bookmark[@"title"] = title;
    NSString *channel = YouModAuthorForPlayer(player);
    if (channel.length) bookmark[@"channel"] = channel;
    NSURL *thumbnail = YouModThumbnailURL(player);
    if (thumbnail.absoluteString.length) bookmark[@"thumbnailURL"] = thumbnail.absoluteString;

    UIViewController *presenter = [YMHelpers topViewController:nil];
    YMBMPresentNoteEditor(presenter,
                          [NSString stringWithFormat:@"%@ · %@",
                           YMBMLoc(@"ADD_BOOKMARK", @"Add bookmark"), YMBMFormatTimecode(seconds)],
                          title.length ? title : videoID,
                          @"",
                          ^(NSString *note) {
        if (note.length) bookmark[@"note"] = note;
        NSInteger result = YMBMAddOrUpdate(bookmark);
        if (result == 0) {
            YMBMPresentSavedConfirmation(YMBMLoc(@"BOOKMARK_ALREADY_SAVED", @"Already bookmarked at this moment"));
        } else {
            YMBMPresentSavedConfirmation([NSString stringWithFormat:@"%@ · %@",
                                          YMBMLoc(@"BOOKMARK_SAVED", @"Bookmark saved"), YMBMFormatTimecode(seconds)]);
            NSLog(@"[YouMod] bookmarks: saved %@ at %.0fs", videoID, seconds);
        }
    });
}

@end

#pragma mark - Player hooks (pending seek)

%hook YTPlayerViewController

- (void)playbackController:(id)controller didActivateVideo:(id)video withPlaybackData:(id)data {
    %orig;
    if (!gPendingVideoID || self.isPlayingAd) return;
    if (YMBMPlayerMatchesPending(self)) {
        YMBMTryPendingSeek(self);
    } else if (self == YouModCurrentPlayerViewController) {
        // The main player moved to a different video: drop the seek.
        // (Inline preview players activating don't count.)
        YMBMClearPendingSeek();
    }
}

- (void)singleVideo:(id)video currentVideoTimeDidChange:(id)time {
    %orig;
    YMBMTryPendingSeek(self);
}

// Time-change hook for YouTube versions that use the renamed selector.
- (void)potentiallyMutatedSingleVideo:(id)video currentVideoTimeDidChange:(id)time {
    %orig;
    YMBMTryPendingSeek(self);
}

%end

#pragma mark - Gear menu items

// Second entry point next to the overlay button: the native player settings
// (gear) menu, detected by its known item identifiers so feed/comment menus
// stay untouched (same approach as DualCaptions.x).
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
    [actions addObject:[%c(YTActionSheetAction) actionWithTitle:YMBMLoc(@"ADD_BOOKMARK", @"Add bookmark")
        iconImage:[UIImage systemImageNamed:@"bookmark"] style:0
        handler:^(__unused YTActionSheetAction *action) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [YMBookmarks presentAddBookmarkForPlayer:player sourceView:fromView];
            });
        }]];
    NSUInteger bookmarkCount = [YMBookmarks count];
    NSString *bookmarksTitle = bookmarkCount > 0
        ? [NSString stringWithFormat:@"%@ (%lu)", YMBMLoc(@"BOOKMARKS", @"Bookmarks"), (unsigned long)bookmarkCount]
        : YMBMLoc(@"BOOKMARKS", @"Bookmarks");
    [actions addObject:[%c(YTActionSheetAction) actionWithTitle:bookmarksTitle
        iconImage:[UIImage systemImageNamed:@"bookmark.fill"] style:0
        handler:^(__unused YTActionSheetAction *action) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [YMBookmarks presentListFromViewController:nil];
            });
        }]];
    return actions;
}
%end

#pragma mark - Constructor

%ctor {
    %init;
    YMOverlayButtonSpec *bookmark = [[YMOverlayButtonSpec alloc] init];
    bookmark.identifier = @"bookmark.video";
    bookmark.symbolName = @"bookmark";
    bookmark.settingsSymbolName = @"bookmark";
    bookmark.displayName = YMBMLoc(@"ADD_BOOKMARK", @"Add bookmark");
    bookmark.sortOrder = 1100;
    bookmark.isVisible = ^BOOL(YTPlayerViewController *player) {
        if (!YMIsOverlayButtonEnabled(@"bookmark.video")) return NO;
        if (!player || player.isPlayingAd || [player currentVideoID].length == 0) return NO;
        // Regular videos only: Shorts have no room for another button.
        if ([player.parentViewController isKindOfClass:NSClassFromString(@"YTShortsPlayerViewController")]) return NO;
        if ([player.parentViewController isKindOfClass:NSClassFromString(@"YTReelContainerViewController")]) return NO;
        return YES;
    };
    bookmark.onTap = ^(YTPlayerViewController *player, YTQTMButton *button) {
        [YMBookmarks presentAddBookmarkForPlayer:player sourceView:button];
    };
    YMRegisterOverlayButton(bookmark);
}

#pragma mark - Profile / library entry point

// The profile ("You") screen is a server-driven browse page (FElibrary):
// account header (avatar, name, View channel), then History, playlists and
// liked videos. Users expect bookmarks there, right before History.
// Native rows can't be injected into the server list reliably, so a
// native-styled row lives inside the collection view's content, anchored
// just above the History section, and scrolls with the page. Pinning it to
// the top of the screen instead put it over the avatar/name (the content
// inset did not move the server header), which is the bug this replaces.
@interface YTInnerTubeCollectionViewController (YMBookmarksBrowse)
- (NSString *)browseID;
@end

static BOOL YMBMIsProfileBrowseID(NSString *browseID) {
    if (browseID.length == 0) return NO;
    if ([browseID isEqualToString:@"FElibrary"]) return YES;
    Class requestClass = %c(YTIBrowseRequest);
    if ([requestClass respondsToSelector:@selector(browseIDForLibraryTab)] &&
        [browseID isEqualToString:[requestClass browseIDForLibraryTab]]) return YES;
    if ([requestClass respondsToSelector:@selector(browseIDForAccountTab)] &&
        [browseID isEqualToString:[requestClass browseIDForAccountTab]]) return YES;
    return NO;
}

static UICollectionView *YMBMFindCollectionView(UIView *view) {
    if ([view isKindOfClass:UICollectionView.class] && view.bounds.size.height > 200)
        return (UICollectionView *)view;
    for (UIView *sub in view.subviews) {
        UICollectionView *found = YMBMFindCollectionView(sub);
        if (found) return found;
    }
    return nil;
}

@interface YMBookmarksProfileRow : UIButton
@property (nonatomic, weak) UIViewController *controller;
@property (nonatomic, strong) UILabel *countLabel;
- (void)ymRefreshCount;
@end
@implementation YMBookmarksProfileRow
- (void)ymRefreshCount {
    NSUInteger count = [YMBookmarks count];
    self.countLabel.text = count > 0 ? [NSString stringWithFormat:@"%lu", (unsigned long)count] : @"";
    self.accessibilityLabel = count > 0
        ? [NSString stringWithFormat:@"%@, %lu", YMBMLoc(@"BOOKMARKS", @"Bookmarks"), (unsigned long)count]
        : YMBMLoc(@"BOOKMARKS", @"Bookmarks");
}
- (void)dealloc { [[NSNotificationCenter defaultCenter] removeObserver:self]; }
@end

static const void *kYMBMProfileRowKey = &kYMBMProfileRowKey;
static const void *kYMBMProfileAnchorSectionKey = &kYMBMProfileAnchorSectionKey;
static const void *kYMBMProfileAnchorCountKey = &kYMBMProfileAnchorCountKey;
static const CGFloat kYMBMProfileRowHeight = 56;

// Index of the History section, or NSNotFound. The section models are
// server renderers; the History shelf carries the FEhistory browse
// endpoint in its payload, which shows up in the model description
// (same detection style as Ads.x). Cached per section count because
// descriptions are large and layout runs often.
static NSInteger YMBMHistorySectionIndex(YTInnerTubeCollectionViewController *controller) {
    NSArray *sectionControllers = nil;
    NSArray *renderers = nil;
    @try { sectionControllers = [controller valueForKey:@"sectionControllers"]; } @catch (id ex) {}
    @try { renderers = [controller valueForKey:@"_sectionRenderers"]; } @catch (id ex) {}
    NSArray *sections = sectionControllers.count ? sectionControllers : renderers;
    if (!sections.count) return NSNotFound;
    // Cache keyed by the history model object's identity, not just the
    // section count: content can change under the same count (refresh,
    // account switch), and a miss must never be cached — the payload may
    // simply not have loaded yet on the first scan.
    NSNumber *cached = objc_getAssociatedObject(controller, kYMBMProfileAnchorSectionKey);
    NSNumber *cachedModel = objc_getAssociatedObject(controller, kYMBMProfileAnchorCountKey);
    if (cached && cached.integerValue >= 0 && cached.integerValue < (NSInteger)sections.count &&
        cachedModel.unsignedLongLongValue ==
            (unsigned long long)(uintptr_t)sections[cached.integerValue])
        return cached.integerValue;
    for (NSArray *candidates in @[sectionControllers ?: @[], renderers ?: @[]]) {
        for (NSUInteger i = 0; i < candidates.count; i++) {
            id model = candidates[i];
            @try {
                if ([model respondsToSelector:@selector(model)]) model = [model model];
            } @catch (id ex) {}
            NSString *description = nil;
            @try { description = [model description]; } @catch (id ex) {}
            if ([description containsString:@"FEhistory"]) {
                objc_setAssociatedObject(controller, kYMBMProfileAnchorSectionKey, @(i),
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                if (i < sections.count)
                    objc_setAssociatedObject(controller, kYMBMProfileAnchorCountKey,
                                             @((unsigned long long)(uintptr_t)sections[i]),
                                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                return (NSInteger)i;
            }
        }
        if (candidates == sectionControllers && sectionControllers.count == renderers.count) break;
    }
    return NSNotFound;
}

// Top edge of a section in collection content coordinates, or -1.
static CGFloat YMBMSectionTopY(UICollectionView *collection, NSInteger section) {
    if (section < 0 || section >= collection.numberOfSections) return -1;
    CGFloat top = -1;
    @try {
        UICollectionViewLayoutAttributes *header =
            [collection.collectionViewLayout layoutAttributesForSupplementaryViewOfKind:UICollectionElementKindSectionHeader
                                                                           atIndexPath:[NSIndexPath indexPathForItem:0 inSection:section]];
        if (header && CGRectGetMinY(header.frame) > 0) top = CGRectGetMinY(header.frame);
    } @catch (id ex) {}
    if ([collection numberOfItemsInSection:section] > 0) {
        @try {
            UICollectionViewLayoutAttributes *item =
                [collection.collectionViewLayout layoutAttributesForItemAtIndexPath:
                    [NSIndexPath indexPathForItem:0 inSection:section]];
            if (item && CGRectGetMinY(item.frame) > 0)
                top = top < 0 ? CGRectGetMinY(item.frame) : MIN(top, CGRectGetMinY(item.frame));
        } @catch (id ex) {}
    }
    return top;
}

// Fallback anchor: the History header label itself, if it is on screen.
static CGFloat YMBMHistoryLabelTopY(UIView *view, UICollectionView *collection) {
    static NSSet<NSString *> *titles = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        titles = [NSSet setWithObjects:@"History", @"Історія", @"История", @"Historique",
                  @"Verlauf", @"Historial", @"Cronologia", @"Histórico", @"履歴", @"기록",
                  @"历史记录", @"Geçmiş", @"Historia", @"História", nil];
    });
    NSString *text = nil;
    if ([view isKindOfClass:UILabel.class]) text = ((UILabel *)view).text;
    if (!text.length) text = view.accessibilityLabel;
    if (text.length &&
        [titles containsObject:[text stringByTrimmingCharactersInSet:
                                   NSCharacterSet.whitespaceAndNewlineCharacterSet]]) {
        return CGRectGetMinY([view convertRect:view.bounds toView:collection]);
    }
    for (UIView *sub in view.subviews) {
        CGFloat found = YMBMHistoryLabelTopY(sub, collection);
        if (found >= 0) return found;
    }
    return -1;
}

static void YMBMPositionProfileRow(YTInnerTubeCollectionViewController *controller);

// Keeps the row on top for hit-testing and re-anchored when sections
// load/resize under a visible profile screen (scroll itself does not
// trigger the controller's layout).
@interface YMBMProfileObserver : NSObject
@property (nonatomic, weak) YTInnerTubeCollectionViewController *controller;
@property (nonatomic, weak) UICollectionView *collection;
- (void)ymObserveCollection:(UICollectionView *)collection;
@end
@implementation YMBMProfileObserver
- (void)ymObserveCollection:(UICollectionView *)collection {
    if (self.collection == collection) return;
    [self.collection removeObserver:self forKeyPath:@"contentOffset"];
    [self.collection removeObserver:self forKeyPath:@"contentSize"];
    self.collection = collection;
    [collection addObserver:self forKeyPath:@"contentOffset" options:0 context:NULL];
    [collection addObserver:self forKeyPath:@"contentSize" options:0 context:NULL];
}
- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object
                        change:(NSDictionary *)change context:(void *)context {
    if (self.controller) YMBMPositionProfileRow(self.controller);
}
- (void)dealloc {
    [self.collection removeObserver:self forKeyPath:@"contentOffset"];
    [self.collection removeObserver:self forKeyPath:@"contentSize"];
}
@end

static const void *kYMBMProfileObserverKey = &kYMBMProfileObserverKey;

static void YMBMPositionProfileRow(YTInnerTubeCollectionViewController *controller) {
    NSString *browseID = [controller respondsToSelector:@selector(browseID)] ? [controller browseID] : nil;
    YMBookmarksProfileRow *row = objc_getAssociatedObject(controller, kYMBMProfileRowKey);
    if (!row) return;
    if (!YMBMIsProfileBrowseID(browseID)) {
        row.hidden = YES;
        return;
    }
    UICollectionView *collection = YMBMFindCollectionView(controller.view);
    if (!collection) {
        row.hidden = YES;
        return;
    }
    YMBMProfileObserver *observer = objc_getAssociatedObject(controller, kYMBMProfileObserverKey);
    if (!observer) {
        observer = [YMBMProfileObserver new];
        observer.controller = controller;
        objc_setAssociatedObject(controller, kYMBMProfileObserverKey, observer,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [observer ymObserveCollection:collection];
    CGFloat anchorY = -1;
    NSInteger historySection = YMBMHistorySectionIndex(controller);
    if (historySection != NSNotFound)
        anchorY = YMBMSectionTopY(collection, historySection);
    if (anchorY < kYMBMProfileRowHeight)
        anchorY = MAX(anchorY, YMBMHistoryLabelTopY(collection, collection));
    // No History section (empty history): sit right after the account
    // header section, still before playlists/liked.
    if (anchorY < kYMBMProfileRowHeight && collection.numberOfSections > 1)
        anchorY = YMBMSectionTopY(collection, 1);
    if (anchorY < kYMBMProfileRowHeight) {
        // Sections not loaded yet; viewDidAppear retries after a delay.
        row.hidden = YES;
        return;
    }
    if (row.superview != collection) [collection addSubview:row];
    CGRect frame = CGRectMake(0, anchorY - kYMBMProfileRowHeight - 8,
                              collection.bounds.size.width, kYMBMProfileRowHeight);
    if (!CGRectEqualToRect(row.frame, frame)) row.frame = frame;
    row.hidden = NO;
    row.layer.zPosition = 1000;
    // Hit-testing follows subview order, not zPosition: cells the
    // collection adds later (scroll/reload) would swallow taps meant
    // for the row even though it renders on top.
    if (collection.subviews.lastObject != row) [collection bringSubviewToFront:row];
}

%hook YTInnerTubeCollectionViewController
- (void)displaySections {
    %orig;
    if (objc_getAssociatedObject(self, kYMBMProfileRowKey)) YMBMPositionProfileRow(self);
}
- (void)loadWithModel:(id)model {
    %orig;
    if (objc_getAssociatedObject(self, kYMBMProfileRowKey)) YMBMPositionProfileRow(self);
}
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    NSString *browseID = [self respondsToSelector:@selector(browseID)] ? [self browseID] : nil;
    YMBookmarksProfileRow *row = objc_getAssociatedObject(self, kYMBMProfileRowKey);
    if (!YMBMIsProfileBrowseID(browseID)) {
        [row removeFromSuperview];
        return;
    }
    if (!row) {
        row = [YMBookmarksProfileRow buttonWithType:UIButtonTypeCustom];
        row.controller = self;
        // Clear, not systemBackground: the profile header sits on a
        // gradient, and an opaque row showed as a black rectangle over it.
        row.backgroundColor = UIColor.clearColor;
        row.accessibilityLabel = YMBMLoc(@"BOOKMARKS", @"Bookmarks");
        UIImageView *icon = [[UIImageView alloc] initWithImage:
            [UIImage systemImageNamed:@"bookmark.fill"
                    withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:20
                                                                                       weight:UIImageSymbolWeightSemibold]]];
        icon.tintColor = UIColor.labelColor;
        icon.translatesAutoresizingMaskIntoConstraints = NO;
        UILabel *title = [UILabel new];
        title.text = YMBMLoc(@"BOOKMARKS", @"Bookmarks");
        title.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
        title.textColor = UIColor.labelColor;
        title.translatesAutoresizingMaskIntoConstraints = NO;
        row.countLabel = [UILabel new];
        row.countLabel.font = [UIFont systemFontOfSize:14];
        row.countLabel.textColor = UIColor.secondaryLabelColor;
        row.countLabel.translatesAutoresizingMaskIntoConstraints = NO;
        UIImageView *chevron = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"chevron.right"]];
        chevron.tintColor = UIColor.tertiaryLabelColor;
        chevron.translatesAutoresizingMaskIntoConstraints = NO;
        UIView *separator = [UIView new];
        separator.backgroundColor = UIColor.separatorColor;
        separator.translatesAutoresizingMaskIntoConstraints = NO;
        [row addSubview:icon];
        [row addSubview:title];
        [row addSubview:row.countLabel];
        [row addSubview:chevron];
        [row addSubview:separator];
        [NSLayoutConstraint activateConstraints:@[
            [icon.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:16],
            [icon.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
            [icon.widthAnchor constraintEqualToConstant:24],
            [title.leadingAnchor constraintEqualToAnchor:icon.trailingAnchor constant:16],
            [title.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
            [row.countLabel.leadingAnchor constraintEqualToAnchor:title.trailingAnchor constant:8],
            [row.countLabel.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
            [chevron.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-16],
            [chevron.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
            [separator.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:56],
            [separator.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
            [separator.bottomAnchor constraintEqualToAnchor:row.bottomAnchor],
            [separator.heightAnchor constraintEqualToConstant:0.5],
        ]];
        [row addTarget:self action:@selector(ymBookmarksProfileRowTapped:) forControlEvents:UIControlEventTouchUpInside];
        // Frame-based: the row lives in collection content coordinates,
        // anchored above the History section (YMBMPositionProfileRow).
        row.translatesAutoresizingMaskIntoConstraints = YES;
        row.hidden = YES;
        [[NSNotificationCenter defaultCenter] addObserver:row selector:@selector(ymRefreshCount)
                                                     name:kYMBMChanged object:nil];
        objc_setAssociatedObject(self, kYMBMProfileRowKey, row, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [row ymRefreshCount];
    YMBMPositionProfileRow(self);
    // Server sections load async; re-anchor once they land.
    __weak YTInnerTubeCollectionViewController *weakSelf = self;
    for (NSNumber *delay in @[@0.5, @1.5]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (weakSelf) YMBMPositionProfileRow(weakSelf);
        });
    }
}
- (void)viewDidLayoutSubviews {
    %orig;
    // Rotation / resize / late section layout: keep the row glued above
    // History. Cheap when nothing moved (frame equality guard inside).
    if (objc_getAssociatedObject(self, kYMBMProfileRowKey))
        YMBMPositionProfileRow(self);
}
%new
- (void)ymBookmarksProfileRowTapped:(UIButton *)sender {
    [YMBookmarks presentListFromViewController:self];
}
%end
