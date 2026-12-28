#import "Headers.h"
#import <MediaPlayer/MediaPlayer.h>
#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>
#import <dlfcn.h>
#import <objc/message.h>

// Original-format playback via MobileVLCKit (libVLC, LGPL-2.1+,
// download.videolan.org, staged into YouMod.bundle by tools/stage-vlckit.sh
// and dlopen'ed here, like FFmpegKit). This is what plays downloaded
// MKV/WebM with AV1/VP9 + Opus inside the app without conversion.
// GMPlayer cannot decode AV1/VP9/Opus; KSPlayer has no free iOS-device
// binary. VLCMediaPlayer is used through dynamic ObjC messaging so the
// tweak still loads when the framework is absent (conversion fallback).

extern NSArray<NSDictionary *> *YMSidecarCaptionTracksForVideoURL(NSURL *videoURL);
extern NSString *YMDualTargetLanguageCode(void);
extern NSString *YMDualBaseLanguageCode(NSString *code);
extern NSArray *YMDualCuesFromVTTData(NSData *data);
extern UILabel *YMDualMakeCaptionLabel(BOOL original);
extern void YMDualLayoutCaptionLabel(UILabel *label, BOOL original, UIView *host);
extern void YMDualApplyCaptionStyleToLabels(NSArray<UILabel *> *labels);
extern void YMDualShowCaptionRow(UILabel *label, NSArray *cues, NSTimeInterval time);
extern void YMDualHideCaptionRow(UILabel *label);

static Class gVLCMediaPlayerClass = nil;
static Class gVLCMediaClass = nil;
static BOOL gVLCLoadTried = NO;

BOOL YMVLCIsAvailable(void) {
    if (!gVLCLoadTried) {
        gVLCLoadTried = YES;
        NSString *root = [YMHelpers bundle].bundlePath;
        NSString *path = [root stringByAppendingPathComponent:@"MobileVLCKit.framework/MobileVLCKit"];
        if (root && dlopen(path.UTF8String, RTLD_NOW | RTLD_GLOBAL)) {
            gVLCMediaPlayerClass = NSClassFromString(@"VLCMediaPlayer");
            gVLCMediaClass = NSClassFromString(@"VLCMedia");
        }
    }
    if (!gVLCMediaPlayerClass) NSLog(@"[YouMod] MobileVLCKit unavailable: %s", dlerror() ?: "not in bundle");
    return gVLCMediaPlayerClass != nil && gVLCMediaClass != nil;
}

// VLCMediaPlayerState values (VLCMediaPlayer.h).
enum {
    YMVLCStateStopped = 0, YMVLCStateOpening, YMVLCStateBuffering,
    YMVLCStateEnded, YMVLCStateError, YMVLCStatePlaying, YMVLCStatePaused
};

@interface YMVLCControlsView : UIView
@end

@implementation YMVLCControlsView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.hidden || self.alpha < 0.05 || !self.userInteractionEnabled) return nil;
    for (UIView *subview in self.subviews.reverseObjectEnumerator) {
        if (![subview isKindOfClass:[UIControl class]] &&
            ![subview isKindOfClass:[AVRoutePickerView class]]) continue;
        CGPoint local = [self convertPoint:point toView:subview];
        UIView *hit = [subview hitTest:local withEvent:event];
        if (hit) return hit;
    }
    return nil; // empty area: tap catcher below toggles the controls
}
@end

@interface YMVLCPlayerViewController : UIViewController <UIGestureRecognizerDelegate>
@property (nonatomic, strong) NSArray<YMLibraryRow *> *queue;
@property (nonatomic, assign) NSInteger index;
@property (nonatomic, copy) void (^failureHandler)(YMLibraryRow *row);
@property (nonatomic, strong) id player; // VLCMediaPlayer
@property (nonatomic, strong) UIView *videoView;
@property (nonatomic, strong) UIView *tapCatcherView;
@property (nonatomic, strong) UIView *controlsView;
@property (nonatomic, strong) UIButton *captionsButton;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *timeLabel;
@property (nonatomic, strong) UISlider *seekSlider;
@property (nonatomic, strong) UIButton *playButton;
@property (nonatomic, strong) UIButton *speedButton;
@property (nonatomic, strong) UILabel *originalCaptionLabel;
@property (nonatomic, strong) UILabel *translationCaptionLabel;
@property (nonatomic, strong) NSArray *originalCues;
@property (nonatomic, strong) NSArray *translationCues;
@property (nonatomic, strong) NSArray<NSDictionary *> *sidecarTracks;
@property (nonatomic, assign) BOOL captionsEnabled;
@property (nonatomic, assign) BOOL captionsSeeded;
@property (nonatomic, assign) NSUInteger captionSelectionGeneration;
@property (nonatomic, strong) NSTimer *tickTimer;
@property (nonatomic, strong) NSTimer *hideTimer;
@property (nonatomic, assign) float rate;
@property (nonatomic, assign) BOOL scrubbing;
@property (nonatomic, assign) BOOL resumeApplied;
@property (nonatomic, assign) NSTimeInterval lastSavedPosition;
@property (nonatomic, strong) NSMutableArray *remoteTargets;
@property (nonatomic, strong) NSDate *loadStartedAt;
@property (nonatomic, assign) BOOL hasPlayed;
@property (nonatomic, assign) BOOL tornDown;
@property (nonatomic, strong) UIButton *moreButton;
@property (nonatomic, strong) UIButton *unlockButton;
@property (nonatomic, assign) BOOL controlsLocked;
@property (nonatomic, assign) NSInteger aspectMode; // 0 fit, 1 fill/crop, 2 stretch
@property (nonatomic, strong) NSTimer *sleepTimer;
@property (nonatomic, assign) NSInteger sleepMinutes; // 0 off, -1 end of video
@property (nonatomic, assign) BOOL wasPlayingBeforeBackground;
- (NSTimeInterval)currentTime;
- (BOOL)isPlaying;
- (void)seekTo:(NSTimeInterval)seconds;
@end

static __weak YMVLCPlayerViewController *gYMVLCActivePlayer = nil;
BOOL YMVLCPlayerRemoteActive(void) { return gYMVLCActivePlayer != nil; }
BOOL YMVLCPlayerIsPlaying(void) {
    YMVLCPlayerViewController *vc = gYMVLCActivePlayer;
    return vc && ([vc isPlaying] || vc.wasPlayingBeforeBackground);
}
extern void YouModLibraryRequestAutoPiPOnNextStart(void);
BOOL YMVLCSeekByInterval(CGFloat delta) {
    YMVLCPlayerViewController *vc = gYMVLCActivePlayer;
    if (!vc) return NO;
    dispatch_async(dispatch_get_main_queue(), ^{ [vc seekTo:[vc currentTime] + delta]; });
    return YES;
}

@implementation YMVLCPlayerViewController

- (YMLibraryRow *)currentRow {
    return (self.index >= 0 && self.index < (NSInteger)self.queue.count) ? self.queue[self.index] : nil;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;
    self.rate = 1.0;
    self.videoView = [[UIView alloc] initWithFrame:self.view.bounds];
    self.videoView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.videoView.backgroundColor = UIColor.blackColor;
    [self.view addSubview:self.videoView];

    self.originalCaptionLabel = YMDualMakeCaptionLabel(YES);
    self.translationCaptionLabel = YMDualMakeCaptionLabel(NO);
    [self.view addSubview:self.originalCaptionLabel];
    [self.view addSubview:self.translationCaptionLabel];
    YMDualApplyCaptionStyleToLabels(@[self.originalCaptionLabel, self.translationCaptionLabel]);

    // The tap catcher sits above the VLC drawable (libVLC inserts its own
    // video subview, which swallowed taps aimed at self.view once the
    // controls hid, leaving no way back) and below the controls, whose
    // empty areas pass touches through to it. It is never hidden.
    self.tapCatcherView = [[UIView alloc] initWithFrame:self.view.bounds];
    self.tapCatcherView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.tapCatcherView.backgroundColor = UIColor.clearColor;
    [self.view addSubview:self.tapCatcherView];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(toggleControls)];
    tap.delegate = self;
    tap.cancelsTouchesInView = NO;
    [self.tapCatcherView addGestureRecognizer:tap];
    // Left-half vertical swipe = brightness, right half = volume.
    [YMAdjustGestureController installOnView:self.view];

    [self buildControls];
    self.originalCaptionLabel.userInteractionEnabled = NO;
    self.translationCaptionLabel.userInteractionEnabled = NO;
    gYMVLCActivePlayer = self;
    [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback error:nil];
    [[AVAudioSession sharedInstance] setMode:AVAudioSessionModeMoviePlayback error:nil];
    [[AVAudioSession sharedInstance] setActive:YES error:nil];

    self.player = [[gVLCMediaPlayerClass alloc] init];
    [self.player setValue:self.videoView forKey:@"drawable"];
    [self.player setValue:self forKey:@"delegate"];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(stateChanged:)
        name:@"VLCMediaPlayerStateChanged" object:self.player];
    [self installRemoteCommands];
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:self selector:@selector(appWillResignActive)
                   name:UIApplicationWillResignActiveNotification object:nil];
    [center addObserver:self selector:@selector(appDidEnterBackground)
                   name:UIApplicationDidEnterBackgroundNotification object:nil];
    [center addObserver:self selector:@selector(appDidBecomeActive)
                   name:UIApplicationDidBecomeActiveNotification object:nil];
    [self loadCurrentRow];
    self.tickTimer = [NSTimer scheduledTimerWithTimeInterval:0.25 target:self
        selector:@selector(tick) userInfo:nil repeats:YES];
    [self pokeControls];
}

- (void)buildControls {
    self.controlsView = [[YMVLCControlsView alloc] initWithFrame:self.view.bounds];
    self.controlsView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.controlsView.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.25];
    [self.view addSubview:self.controlsView];

    UIButton *close = [self controlButton:@"xmark" action:@selector(closeTapped)];
    close.frame = CGRectMake(16, 48, 44, 44);
    [self.controlsView addSubview:close];

    self.titleLabel = [[UILabel alloc] initWithFrame:CGRectMake(68, 48, self.view.bounds.size.width - 344, 44)];
    self.titleLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    self.titleLabel.textColor = UIColor.whiteColor;
    self.titleLabel.font = [UIFont boldSystemFontOfSize:16];
    self.titleLabel.numberOfLines = 2;
    [self.controlsView addSubview:self.titleLabel];

    CGFloat w = self.view.bounds.size.width, h = self.view.bounds.size.height;
    // AirPlay route picker: libVLC renders video itself, so AirPlay
    // carries audio only here (note in the ... menu); no fake video claim.
    AVRoutePickerView *routePicker = [[AVRoutePickerView alloc] initWithFrame:CGRectMake(w - 268, 48, 44, 44)];
    routePicker.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    routePicker.tintColor = UIColor.whiteColor;
    routePicker.activeTintColor = [YMHelpers accentColor];
    routePicker.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.45];
    routePicker.layer.cornerRadius = 22;
    routePicker.accessibilityLabel = LOC(@"PLAYER_AIRPLAY");
    [self.controlsView addSubview:routePicker];
    self.captionsButton = [self controlButton:@"captions.bubble" action:@selector(captionsTapped)];
    self.captionsButton.frame = CGRectMake(w - 216, 48, 44, 44);
    self.captionsButton.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    self.captionsButton.accessibilityLabel = LOC(@"CAPTION_BUTTON");
    [self.controlsView addSubview:self.captionsButton];
    UIButton *language = [self controlButton:@"globe" action:@selector(languageTapped)];
    language.frame = CGRectMake(w - 164, 48, 44, 44);
    language.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    language.accessibilityLabel = LOC(@"VLC_LANGUAGES");
    [self.controlsView addSubview:language];
    self.moreButton = [self controlButton:@"ellipsis" action:@selector(moreTapped)];
    self.moreButton.frame = CGRectMake(w - 60, 48, 44, 44);
    UIButton *pipButton = [self controlButton:@"pip.enter" action:@selector(pipTapped)];
    pipButton.frame = CGRectMake(w - 112, 48, 44, 44);
    pipButton.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    pipButton.accessibilityLabel = LOC(@"PLAYER_PIP");
    [self.controlsView addSubview:pipButton];
    self.moreButton.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    self.moreButton.showsMenuAsPrimaryAction = YES;
    self.moreButton.accessibilityLabel = LOC(@"LIBRARY_PLAYER_MENU");
    [self.controlsView addSubview:self.moreButton];
    [self rebuildMoreMenu];
    // Unlock affordance while controls are locked: small, bottom-right,
    // outside controlsView so auto-hide never takes it away.
    self.unlockButton = [self controlButton:@"lock.fill" action:@selector(unlockTapped)];
    self.unlockButton.frame = CGRectMake(w - 60, h - 108, 44, 44);
    self.unlockButton.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin;
    self.unlockButton.accessibilityLabel = LOC(@"PLAYER_UNLOCK_CONTROLS");
    self.unlockButton.hidden = YES;
    [self.view addSubview:self.unlockButton];
    UIButton *prev = [self controlButton:@"backward.end.fill" action:@selector(previousTapped)];
    prev.frame = CGRectMake(w / 2 - 110, h / 2 - 28, 56, 56);
    prev.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin |
        UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
    [self.controlsView addSubview:prev];
    self.playButton = [self controlButton:@"pause.fill" action:@selector(playPauseTapped)];
    self.playButton.frame = CGRectMake(w / 2 - 28, h / 2 - 28, 56, 56);
    self.playButton.autoresizingMask = prev.autoresizingMask;
    [self.controlsView addSubview:self.playButton];
    UIButton *next = [self controlButton:@"forward.end.fill" action:@selector(nextTapped)];
    next.frame = CGRectMake(w / 2 + 54, h / 2 - 28, 56, 56);
    next.autoresizingMask = prev.autoresizingMask;
    [self.controlsView addSubview:next];

    self.seekSlider = [[UISlider alloc] initWithFrame:CGRectMake(16, h - 84, w - 32, 32)];
    self.seekSlider.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin;
    [self.seekSlider addTarget:self action:@selector(scrubBegan) forControlEvents:UIControlEventTouchDown];
    [self.seekSlider addTarget:self action:@selector(scrubEnded) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    [self.controlsView addSubview:self.seekSlider];

    self.timeLabel = [[UILabel alloc] initWithFrame:CGRectMake(16, h - 48, w - 140, 28)];
    self.timeLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin;
    self.timeLabel.textColor = UIColor.whiteColor;
    self.timeLabel.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightRegular];
    [self.controlsView addSubview:self.timeLabel];

    self.speedButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.speedButton.frame = CGRectMake(w - 108, h - 52, 92, 36);
    self.speedButton.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin;
    [self.speedButton setTitle:@"1×" forState:UIControlStateNormal];
    [self.speedButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    self.speedButton.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    [self.speedButton addTarget:self action:@selector(speedTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.controlsView addSubview:self.speedButton];
}

- (UIButton *)controlButton:(NSString *)symbol action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setImage:[UIImage systemImageNamed:symbol] forState:UIControlStateNormal];
    button.tintColor = UIColor.whiteColor;
    button.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.45];
    button.layer.cornerRadius = 22;
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self bringOverlayToFront];
    if (self.aspectMode != 0) [self applyAspectMode];
    YMDualLayoutCaptionLabel(self.originalCaptionLabel, YES, self.view);
    YMDualLayoutCaptionLabel(self.translationCaptionLabel, NO, self.view);
}

#pragma mark - Playback

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    return ![touch.view isKindOfClass:[UIControl class]];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    if (self.isBeingDismissed || self.isMovingFromParentViewController) [self teardown];
}

- (void)loadCurrentRow {
    YMLibraryRow *row = self.currentRow;
    if (!row) { [self closeTapped]; return; }
    self.titleLabel.text = row.title;
    if (!self.captionsSeeded) {
        self.captionsSeeded = YES;
        self.captionsEnabled = IS_ENABLED(CaptionsByDefault);
    }
    [self updateCaptionsButton];
    self.resumeApplied = NO;
    self.hasPlayed = NO;
    self.loadStartedAt = [NSDate date];
    self.lastSavedPosition = 0;
    [self loadSidecarCaptionsForRow:row];
    NSURL *url = [NSURL fileURLWithPath:row.path];
    id media = ((id (*)(id, SEL, id))objc_msgSend)(gVLCMediaClass, @selector(mediaWithURL:), url);
    [self.player setValue:media forKey:@"media"];
    ((void (*)(id, SEL))objc_msgSend)(self.player, @selector(play));
    [self applyRate];
    [self applyAspectMode];
    [self updateNowPlaying];
    [self pokeControls];
}

- (void)applyRate {
    ((void (*)(id, SEL, float))objc_msgSend)(self.player, @selector(setRate:), self.rate);
    [self.speedButton setTitle:[NSString stringWithFormat:@"%g×", self.rate] forState:UIControlStateNormal];
}

- (NSTimeInterval)currentTime {
    id time = [self.player valueForKey:@"time"];
    return time ? [[time valueForKey:@"intValue"] doubleValue] / 1000.0 : 0;
}

- (NSTimeInterval)duration {
    id media = [self.player valueForKey:@"media"];
    id length = [media valueForKey:@"length"];
    return length ? [[length valueForKey:@"intValue"] doubleValue] / 1000.0 : 0;
}

- (BOOL)isPlaying {
    return [[self.player valueForKey:@"playing"] boolValue];
}

- (void)stateChanged:(NSNotification *)note {
    NSInteger state = [[self.player valueForKey:@"state"] integerValue];
    if (state == YMVLCStateEnded) {
        [self savePosition];
        if (self.sleepMinutes == -1) {
            self.sleepMinutes = 0;
            [self rebuildMoreMenu];
            [self pokeControls];
            return;
        }
        if (self.index + 1 < (NSInteger)self.queue.count) {
            self.index++;
            [self loadCurrentRow];
        } else {
            [self closeTapped];
        }
    } else if (state == YMVLCStateError) {
        YMLibraryRow *row = self.currentRow;
        void (^handler)(YMLibraryRow *) = self.failureHandler;
        [self teardown];
        [self dismissViewControllerAnimated:YES completion:^{ if (handler) handler(row); }];
    } else if (state == YMVLCStatePlaying) {
        self.hasPlayed = YES;
        [self disableMuxedSubtitles];
        [self applyRate];
        [self applyAspectMode];
    }
}

- (void)tick {
    if (!self.hasPlayed && self.loadStartedAt &&
        [[NSDate date] timeIntervalSinceDate:self.loadStartedAt] > 20) {
        // Hung in Opening/Buffering: fall back to conversion, no black screen.
        YMLibraryRow *row = self.currentRow;
        void (^handler)(YMLibraryRow *) = self.failureHandler;
        [self teardown];
        [self dismissViewControllerAnimated:YES completion:^{ if (handler) handler(row); }];
        return;
    }
    if (self.hasPlayed && !self.resumeApplied && [self duration] > 0) {
        self.resumeApplied = YES;
        double resume = [YMLibraryHelpers resumePositionForURL:[NSURL fileURLWithPath:self.currentRow.path]];
        if (resume > 0) [self seekTo:resume];
    }
    NSTimeInterval time = [self currentTime];
    NSTimeInterval duration = [self duration];
    if (!self.scrubbing && duration > 0) self.seekSlider.value = (float)(time / duration);
    self.timeLabel.text = [NSString stringWithFormat:@"%@ / %@",
        [self formatTime:time], [self formatTime:duration]];
    [self.playButton setImage:[UIImage systemImageNamed:[self isPlaying] ? @"pause.fill" : @"play.fill"]
                     forState:UIControlStateNormal];
    if (self.view.subviews.lastObject != self.controlsView) [self bringOverlayToFront];
    if (self.captionsEnabled) {
        YMDualShowCaptionRow(self.originalCaptionLabel, self.originalCues, time);
        YMDualShowCaptionRow(self.translationCaptionLabel, self.translationCues, time);
    } else {
        YMDualHideCaptionRow(self.originalCaptionLabel);
        YMDualHideCaptionRow(self.translationCaptionLabel);
    }
    if ([self isPlaying] && time - self.lastSavedPosition >= 5) {
        self.lastSavedPosition = time;
        [self savePosition];
        [self updateNowPlaying];
    }
}

- (NSString *)formatTime:(NSTimeInterval)seconds {
    NSInteger total = (NSInteger)MAX(0, seconds);
    return [NSString stringWithFormat:@"%ld:%02ld", (long)(total / 60), (long)(total % 60)];
}

- (void)savePosition {
    YMLibraryRow *row = self.currentRow;
    if (!row) return;
    [YMLibraryHelpers savePlaybackPosition:[self currentTime] duration:[self duration]
                                    forURL:[NSURL fileURLWithPath:row.path]];
}

- (void)seekTo:(NSTimeInterval)seconds {
    NSTimeInterval duration = [self duration];
    if (duration <= 0) return;
    float position = (float)MIN(1.0, MAX(0.0, seconds / duration));
    ((void (*)(id, SEL, float))objc_msgSend)(self.player, @selector(setPosition:), position);
}

#pragma mark - Controls

- (void)pokeControls {
    if (self.controlsLocked) return;
    [self.controlsView.layer removeAllAnimations];
    self.controlsView.hidden = NO;
    self.controlsView.alpha = 1;
    [self.hideTimer invalidate];
    __weak typeof(self) weakSelf = self;
    self.hideTimer = [NSTimer scheduledTimerWithTimeInterval:3.0 repeats:NO block:^(__unused NSTimer *timer) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || ![strongSelf isPlaying] || strongSelf.controlsLocked) return;
        if (strongSelf.presentedViewController) { [strongSelf pokeControls]; return; }
        [UIView animateWithDuration:0.35 animations:^{ strongSelf.controlsView.alpha = 0; }
                         completion:^(__unused BOOL finished) {
                             if (strongSelf.controlsView.alpha == 0) strongSelf.controlsView.hidden = YES;
                         }];
    }];
}

- (void)toggleControls {
    if (self.controlsLocked) return;
    if (self.controlsView.hidden || self.controlsView.alpha < 0.5) [self pokeControls];
    else if ([self isPlaying]) {
        [self.hideTimer invalidate];
        self.controlsView.hidden = YES;
    }
}

- (void)playPauseTapped {
    if ([self isPlaying]) {
        ((void (*)(id, SEL))objc_msgSend)(self.player, @selector(pause));
        [self savePosition];
        [self pokeControls];
    } else {
        [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback
                                                mode:AVAudioSessionModeMoviePlayback options:0 error:nil];
        [[AVAudioSession sharedInstance] setActive:YES error:nil];
        ((void (*)(id, SEL))objc_msgSend)(self.player, @selector(play));
        [self applyRate];
        [self pokeControls];
    }
    [self updateNowPlaying];
}

- (void)previousTapped {
    [self pokeControls];
    if ([self currentTime] > 3 || self.index == 0) [self seekTo:0];
    else { [self savePosition]; self.index--; [self loadCurrentRow]; }
}

- (void)nextTapped {
    [self pokeControls];
    if (self.index + 1 < (NSInteger)self.queue.count) {
        [self savePosition];
        self.index++;
        [self loadCurrentRow];
    }
}

- (void)speedTapped {
    NSArray<NSNumber *> *rates = @[@0.5, @0.75, @1.0, @1.25, @1.5, @1.75, @2.0];
    NSUInteger i = [rates indexOfObject:@(self.rate)];
    self.rate = rates[(i == NSNotFound ? 2 : i + 1) % rates.count].floatValue;
    [self applyRate];
    [self rebuildMoreMenu];
    [self pokeControls];
}

- (void)scrubBegan { self.scrubbing = YES; [self.hideTimer invalidate]; }
- (void)scrubEnded {
    self.scrubbing = NO;
    [self seekTo:self.seekSlider.value * [self duration]];
    [self pokeControls];
}

- (void)bringOverlayToFront {
    if (!self.tapCatcherView || !self.controlsView) return;
    [self.view bringSubviewToFront:self.tapCatcherView];
    if (self.originalCaptionLabel) [self.view bringSubviewToFront:self.originalCaptionLabel];
    if (self.translationCaptionLabel) [self.view bringSubviewToFront:self.translationCaptionLabel];
    [self.view bringSubviewToFront:self.controlsView];
    if (self.unlockButton && !self.unlockButton.hidden)
        [self.view bringSubviewToFront:self.unlockButton];
}

- (void)updateCaptionsButton {
    [self.captionsButton setImage:[UIImage systemImageNamed:
        self.captionsEnabled ? @"captions.bubble.fill" : @"captions.bubble"]
                         forState:UIControlStateNormal];
    self.captionsButton.tintColor = self.captionsEnabled
        ? [YMHelpers accentColor] : UIColor.whiteColor;
}

- (void)captionsTapped {
    self.captionsEnabled = !self.captionsEnabled;
    [self updateCaptionsButton];
    if (!self.captionsEnabled) {
        YMDualHideCaptionRow(self.originalCaptionLabel);
        YMDualHideCaptionRow(self.translationCaptionLabel);
        ((void (*)(id, SEL, int))objc_msgSend)(self.player, @selector(setCurrentVideoSubTitleIndex:), -1);
    } else if (self.sidecarTracks.count == 0) {
        // No sidecars: fall back to the muxed subtitle track, if any.
        [self enableMuxedSubtitles];
    } else {
        [self disableMuxedSubtitles];
    }
    [self pokeControls];
}

- (NSArray *)trackArrayForSelector:(SEL)selector {
    if (![self.player respondsToSelector:selector]) return @[];
    id values = ((id (*)(id, SEL))objc_msgSend)(self.player, selector);
    return [values isKindOfClass:[NSArray class]] ? values : @[];
}

// VLCKit setters take libVLC ES track IDs, not positions in the names
// arrays; the parallel *Indexes arrays carry the IDs (first is -1,
// Disable).
- (int)firstSubtitleTrackID {
    for (NSNumber *trackID in [self trackArrayForSelector:@selector(videoSubTitlesIndexes)])
        if (trackID.intValue != -1) return trackID.intValue;
    return -1;
}

- (void)enableMuxedSubtitles {
    ((void (*)(id, SEL, int))objc_msgSend)(self.player,
        @selector(setCurrentVideoSubTitleIndex:), [self firstSubtitleTrackID]);
}

- (void)languageTapped {
    [self pokeControls];
    [self.hideTimer invalidate]; // controls stay under the open menu
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:LOC(@"VLC_LANGUAGES") message:nil
                  preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    for (NSDictionary *track in self.sidecarTracks) {
        NSString *lang = ((NSString *)track[@"name"]).length ? track[@"name"] : track[@"lang"];
        [alert addAction:[UIAlertAction
            actionWithTitle:[NSString stringWithFormat:@"%@: %@",
                LOC(@"VLC_ORIGINAL_ROW"), lang]
                      style:UIAlertActionStyleDefault
                    handler:^(__unused UIAlertAction *action) {
                        [weakSelf selectSidecarTrack:track original:YES];
                    }]];
        [alert addAction:[UIAlertAction
            actionWithTitle:[NSString stringWithFormat:@"%@: %@",
                LOC(@"VLC_TRANSLATION_ROW"), lang]
                      style:UIAlertActionStyleDefault
                    handler:^(__unused UIAlertAction *action) {
                        [weakSelf selectSidecarTrack:track original:NO];
                    }]];
    }
    NSArray<NSString *> *subtitleNames = [self trackArrayForSelector:@selector(videoSubTitlesNames)];
    NSArray<NSNumber *> *subtitleIDs = [self trackArrayForSelector:@selector(videoSubTitlesIndexes)];
    [subtitleNames enumerateObjectsUsingBlock:^(NSString *name, NSUInteger i, __unused BOOL *stop) {
        int trackID = i < subtitleIDs.count ? subtitleIDs[i].intValue : -1;
        if (trackID == -1) return; // Disable entry; CC button covers it
        [alert addAction:[UIAlertAction
            actionWithTitle:[NSString stringWithFormat:@"%@: %@",
                LOC(@"VLC_SUBTITLE_TRACK"), name]
                      style:UIAlertActionStyleDefault
                    handler:^(__unused UIAlertAction *action) {
                        __strong typeof(weakSelf) strongSelf = weakSelf;
                        if (!strongSelf) return;
                        strongSelf.captionsEnabled = YES;
                        strongSelf.originalCues = nil;
                        strongSelf.translationCues = nil;
                        [strongSelf updateCaptionsButton];
                        ((void (*)(id, SEL, int))objc_msgSend)(strongSelf.player,
                            @selector(setCurrentVideoSubTitleIndex:), trackID);
                        [strongSelf pokeControls];
                    }]];
    }];
    NSArray<NSString *> *audioNames = [self trackArrayForSelector:@selector(audioTrackNames)];
    NSArray<NSNumber *> *audioIDs = [self trackArrayForSelector:@selector(audioTrackIndexes)];
    [audioNames enumerateObjectsUsingBlock:^(NSString *name, NSUInteger i, __unused BOOL *stop) {
        int trackID = i < audioIDs.count ? audioIDs[i].intValue : -1;
        [alert addAction:[UIAlertAction
            actionWithTitle:[NSString stringWithFormat:@"%@: %@",
                LOC(@"VLC_AUDIO_TRACK"), name]
                      style:UIAlertActionStyleDefault
                    handler:^(__unused UIAlertAction *action) {
                        __strong typeof(weakSelf) strongSelf = weakSelf;
                        if (!strongSelf) return;
                        ((void (*)(id, SEL, int))objc_msgSend)(strongSelf.player,
                            @selector(setCurrentAudioTrackIndex:), trackID);
                        [strongSelf pokeControls];
                    }]];
    }];
    if (alert.actions.count == 0)
        alert.message = LOC(@"VLC_NO_TRACKS");
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"CANCEL")
        style:UIAlertActionStyleCancel
        handler:^(__unused UIAlertAction *action) { [weakSelf pokeControls]; }]];
    alert.popoverPresentationController.sourceView = self.controlsView;
    alert.popoverPresentationController.sourceRect =
        CGRectMake(self.view.bounds.size.width - 60, 48, 44, 44);
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)selectSidecarTrack:(NSDictionary *)track original:(BOOL)original {
    self.captionsEnabled = YES;
    [self updateCaptionsButton];
    [self disableMuxedSubtitles];
    YMLibraryRow *row = self.currentRow;
    NSUInteger generation = ++self.captionSelectionGeneration;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray *cues = YMDualCuesFromVTTData([NSData dataWithContentsOfFile:track[@"path"]]);
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || strongSelf.currentRow != row ||
                strongSelf.captionSelectionGeneration != generation) return;
            if (original) strongSelf.originalCues = cues;
            else strongSelf.translationCues = cues;
        });
    });
    [self pokeControls];
}

- (NSString *)screenRatioString {
    CGSize size = self.view.bounds.size;
    if (size.width < 1 || size.height < 1) return nil;
    return [NSString stringWithFormat:@"%d:%d", (int)lround(size.width), (int)lround(size.height)];
}

- (void)applyAspectMode {
    if (!self.player) return;
    NSString *ratio = [self screenRatioString];
    // VLCKit declares these as char*, not NSString*.
    const char *aspect = self.aspectMode == 2 ? ratio.UTF8String : NULL;
    const char *crop = self.aspectMode == 1 ? ratio.UTF8String : NULL;
    if ([self.player respondsToSelector:@selector(setVideoAspectRatio:)])
        ((void (*)(id, SEL, const char *))objc_msgSend)(self.player, @selector(setVideoAspectRatio:), aspect);
    if ([self.player respondsToSelector:@selector(setVideoCropGeometry:)])
        ((void (*)(id, SEL, const char *))objc_msgSend)(self.player, @selector(setVideoCropGeometry:), crop);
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
                if (!strongSelf) return;
                strongSelf->_sleepMinutes = 0;
                if ([strongSelf isPlaying]) [strongSelf playPauseTapped];
                [strongSelf rebuildMoreMenu];
                [strongSelf pokeControls];
            }];
    }
    [self rebuildMoreMenu];
    [self pokeControls];
}

- (void)moreTapped { [self pokeControls]; [self rebuildMoreMenu]; }

- (void)rebuildMoreMenu {
    if (!self.moreButton) return;
    __weak typeof(self) weakSelf = self;
    NSMutableArray<UIMenuElement *> *speed = [NSMutableArray array];
    for (NSNumber *rateNumber in @[@0.5, @0.75, @1.0, @1.25, @1.5, @1.75, @2.0]) {
        float rate = rateNumber.floatValue;
        UIAction *action = [UIAction actionWithTitle:
            [NSString stringWithFormat:@"%@×", rate == 1.0f ? @"1" : [NSString stringWithFormat:@"%g", rate]]
            image:nil identifier:nil handler:^(__unused UIAction *a) {
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                strongSelf.rate = rate;
                [strongSelf applyRate];
                [strongSelf pokeControls];
            }];
        action.state = fabsf(self.rate - rate) < 0.01f ? UIMenuElementStateOn : UIMenuElementStateOff;
        [speed addObject:action];
    }
    NSArray<NSString *> *aspectTitles = @[LOC(@"PLAYER_ASPECT_FIT"), LOC(@"PLAYER_ASPECT_FILL"), LOC(@"PLAYER_ASPECT_STRETCH")];
    NSMutableArray<UIMenuElement *> *aspect = [NSMutableArray array];
    [aspectTitles enumerateObjectsUsingBlock:^(NSString *title, NSUInteger i, __unused BOOL *stop) {
        UIAction *action = [UIAction actionWithTitle:title image:nil identifier:nil
            handler:^(__unused UIAction *a) {
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                strongSelf.aspectMode = (NSInteger)i;
                [strongSelf applyAspectMode];
                [strongSelf rebuildMoreMenu];
                [strongSelf pokeControls];
            }];
        action.state = self.aspectMode == (NSInteger)i ? UIMenuElementStateOn : UIMenuElementStateOff;
        [aspect addObject:action];
    }];
    NSMutableArray<UIMenuElement *> *sleep = [NSMutableArray array];
    for (NSNumber *minutes in @[@0, @15, @30, @45, @60, @-1]) {
        NSString *title = minutes.integerValue == 0 ? LOC(@"PLAYER_SLEEP_OFF")
            : minutes.integerValue == -1 ? LOC(@"PLAYER_SLEEP_END")
            : [NSString stringWithFormat:LOC(@"PLAYER_SLEEP_MINUTES_FMT"), (long)minutes.integerValue];
        UIAction *action = [UIAction actionWithTitle:title image:nil identifier:nil
            handler:^(__unused UIAction *a) { [weakSelf setSleepMinutes:minutes.integerValue]; }];
        action.state = self.sleepMinutes == minutes.integerValue ? UIMenuElementStateOn : UIMenuElementStateOff;
        [sleep addObject:action];
    }
    UIAction *note = [UIAction actionWithTitle:LOC(@"PLAYER_AIRPLAY_VLC_NOTE")
        image:[UIImage systemImageNamed:@"airplayvideo"] identifier:nil
        handler:^(__unused UIAction *a) {}];
    note.attributes = UIMenuElementAttributesDisabled;
    UIAction *share = [UIAction actionWithTitle:LOC(@"PLAYER_SHARE_FILE")
        image:[UIImage systemImageNamed:@"square.and.arrow.up"] identifier:nil
        handler:^(__unused UIAction *a) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            YMLibraryRow *row = strongSelf.currentRow;
            if (row.path) YouModShareItem([NSURL fileURLWithPath:row.path], strongSelf, strongSelf.moreButton);
        }];
    UIAction *lock = [UIAction actionWithTitle:LOC(@"PLAYER_LOCK_CONTROLS")
        image:[UIImage systemImageNamed:@"lock"] identifier:nil
        handler:^(__unused UIAction *a) { [weakSelf lockTapped]; }];
    self.moreButton.menu = [UIMenu menuWithTitle:@"" children:@[
        [UIMenu menuWithTitle:[YMLibraryHelpers localizedText:@"LIBRARY_PLAYER_SPEED" fallback:@"Playback speed"]
                        image:[UIImage systemImageNamed:@"speedometer"] identifier:nil options:0 children:speed],
        [UIMenu menuWithTitle:LOC(@"PLAYER_ASPECT")
                        image:[UIImage systemImageNamed:@"aspectratio"] identifier:nil options:0 children:aspect],
        [UIMenu menuWithTitle:LOC(@"PLAYER_SLEEP_TIMER")
                        image:[UIImage systemImageNamed:@"moon"] identifier:nil options:0 children:sleep],
        note, share, lock]];
}

- (void)lockTapped {
    self.controlsLocked = YES;
    [self.hideTimer invalidate];
    self.controlsView.hidden = YES;
    self.unlockButton.hidden = NO;
    [YMAdjustGestureController setEnabled:NO forView:self.view];
    [self bringOverlayToFront];
}

- (void)unlockTapped {
    self.controlsLocked = NO;
    self.unlockButton.hidden = YES;
    [YMAdjustGestureController setEnabled:YES forView:self.view];
    [self pokeControls];
}

#pragma mark - Background playback / PiP

// libVLC has no PiP and iOS may pause it on backgrounding; keep the
// audio going: playback session stays ours (YMLibrary audio-session
// hooks consult YMVLCPlayerIsPlaying) and a background task replays
// if the system paused us on the way out. Lock screen controls are
// the remote commands installed in viewDidLoad.
- (void)appWillResignActive {
    self.wasPlayingBeforeBackground = [self isPlaying];
    if (self.wasPlayingBeforeBackground) {
        [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback
                                                mode:AVAudioSessionModeMoviePlayback options:0 error:nil];
        [[AVAudioSession sharedInstance] setActive:YES error:nil];
    }
}

- (void)appDidEnterBackground {
    if (!self.wasPlayingBeforeBackground || self.tornDown) return;
    UIApplication *app = UIApplication.sharedApplication;
    __block UIBackgroundTaskIdentifier task = UIBackgroundTaskInvalid;
    task = [app beginBackgroundTaskWithName:@"YouModVLCBackground" expirationHandler:^{
        if (task != UIBackgroundTaskInvalid) { [app endBackgroundTask:task]; task = UIBackgroundTaskInvalid; }
    }];
    __weak typeof(self) weakSelf = self;
    for (NSNumber *delay in @[@0.25, @0.9]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || strongSelf.tornDown || !strongSelf.wasPlayingBeforeBackground ||
                UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
                if (delay.doubleValue > 0.5 && task != UIBackgroundTaskInvalid) {
                    [app endBackgroundTask:task];
                    task = UIBackgroundTaskInvalid;
                }
                return;
            }
            [[AVAudioSession sharedInstance] setActive:YES error:nil];
            if (![strongSelf isPlaying]) {
                ((void (*)(id, SEL))objc_msgSend)(strongSelf.player, @selector(play));
                [strongSelf applyRate];
            }
            [strongSelf updateNowPlaying];
            if (delay.doubleValue > 0.5 && task != UIBackgroundTaskInvalid) {
                [app endBackgroundTask:task];
                task = UIBackgroundTaskInvalid;
            }
        });
    }
}

- (void)appDidBecomeActive {
    self.wasPlayingBeforeBackground = NO;
    [self updateNowPlaying];
    [self pokeControls];
}

// No fake PiP: libVLC video cannot enter system PiP. Offer the real
// route — converted copy in AVPlayer, PiP starts automatically there.
- (void)pipTapped {
    [self pokeControls];
    [self.hideTimer invalidate];
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:LOC(@"PLAYER_PIP") message:LOC(@"PLAYER_PIP_VLC_NOTE")
                  preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"PLAYER_PIP_CONVERT")
        style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            YMLibraryRow *row = strongSelf.currentRow;
            void (^handler)(YMLibraryRow *) = strongSelf.failureHandler;
            [strongSelf savePosition];
            YouModLibraryRequestAutoPiPOnNextStart();
            [strongSelf teardown];
            [strongSelf dismissViewControllerAnimated:YES completion:^{ if (handler) handler(row); }];
        }]];
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"CANCEL")
        style:UIAlertActionStyleCancel
        handler:^(__unused UIAlertAction *action) { [weakSelf pokeControls]; }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)closeTapped {
    [self savePosition];
    [self teardown];
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)teardown {
    if (self.tornDown) return;
    self.tornDown = YES;
    if (gYMVLCActivePlayer == self) gYMVLCActivePlayer = nil;
    for (NSArray *entry in self.remoteTargets)
        [entry[0] removeTarget:entry[1]];
    self.remoteTargets = nil;
    [self.tickTimer invalidate];
    [self.hideTimer invalidate];
    [self.sleepTimer invalidate];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    ((void (*)(id, SEL))objc_msgSend)(self.player, @selector(stop));
    [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo = nil;
}

#pragma mark - Sidecar dual captions

- (void)loadSidecarCaptionsForRow:(YMLibraryRow *)row {
    self.originalCues = nil;
    self.translationCues = nil;
    self.sidecarTracks = @[];
    YMDualHideCaptionRow(self.originalCaptionLabel);
    YMDualHideCaptionRow(self.translationCaptionLabel);
    if (row.isAudio) return;
    NSArray<NSDictionary *> *tracks =
        YMSidecarCaptionTracksForVideoURL([NSURL fileURLWithPath:row.path]);
    self.sidecarTracks = tracks;
    if (tracks.count == 0) return;
    // Sidecars exist: VLC must not also render the muxed track under our
    // rows. Re-applied on Playing (libVLC resets SPU on new media).
    [self disableMuxedSubtitles];
    NSString *target = YMDualTargetLanguageCode();
    NSDictionary *translation = nil, *original = nil;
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
    if (original && translation &&
        [YMDualBaseLanguageCode(original[@"lang"]) isEqualToString:YMDualBaseLanguageCode(translation[@"lang"])])
        translation = nil;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray *originalCues = original
            ? YMDualCuesFromVTTData([NSData dataWithContentsOfFile:original[@"path"]]) : nil;
        NSArray *translationCues = translation
            ? YMDualCuesFromVTTData([NSData dataWithContentsOfFile:translation[@"path"]]) : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || strongSelf.currentRow != row) return;
            strongSelf.originalCues = originalCues;
            strongSelf.translationCues = translationCues;
        });
    });
}

- (void)disableMuxedSubtitles {
    if (self.sidecarTracks.count > 0 || !self.captionsEnabled)
        ((void (*)(id, SEL, int))objc_msgSend)(self.player, @selector(setCurrentVideoSubTitleIndex:), -1);
    else
        [self enableMuxedSubtitles];
}

#pragma mark - Lock screen

- (void)updateNowPlaying {
    YMLibraryRow *row = self.currentRow;
    if (!row) return;
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    info[MPMediaItemPropertyTitle] = row.title ?: @"";
    info[MPMediaItemPropertyPlaybackDuration] = @([self duration]);
    info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = @([self currentTime]);
    info[MPNowPlayingInfoPropertyPlaybackRate] = [self isPlaying] ? @(self.rate) : @0;
    info[MPNowPlayingInfoPropertyMediaType] = @(MPNowPlayingInfoMediaTypeVideo);
    if (row.thumbnail) {
        UIImage *image = row.thumbnail;
        info[MPMediaItemPropertyArtwork] = [[MPMediaItemArtwork alloc]
            initWithBoundsSize:image.size requestHandler:^UIImage *(__unused CGSize size) { return image; }];
    }
    [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo = info;
}

- (void)addRemoteTarget:(MPRemoteCommand *)command
                handler:(MPRemoteCommandHandlerStatus (^)(MPRemoteCommandEvent *))handler {
    command.enabled = YES;
    id target = [command addTargetWithHandler:handler];
    if (!self.remoteTargets) self.remoteTargets = [NSMutableArray array];
    if (target) [self.remoteTargets addObject:@[command, target]];
}

- (void)installRemoteCommands {
    MPRemoteCommandCenter *center = [MPRemoteCommandCenter sharedCommandCenter];
    __weak typeof(self) weakSelf = self;
    [self addRemoteTarget:center.playCommand handler:^MPRemoteCommandHandlerStatus(__unused MPRemoteCommandEvent *event) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return MPRemoteCommandHandlerStatusNoSuchContent;
        if (![strongSelf isPlaying]) [strongSelf playPauseTapped];
        return MPRemoteCommandHandlerStatusSuccess;
    }];
    [self addRemoteTarget:center.pauseCommand handler:^MPRemoteCommandHandlerStatus(__unused MPRemoteCommandEvent *event) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return MPRemoteCommandHandlerStatusNoSuchContent;
        if ([strongSelf isPlaying]) [strongSelf playPauseTapped];
        return MPRemoteCommandHandlerStatusSuccess;
    }];
    [self addRemoteTarget:center.togglePlayPauseCommand handler:^MPRemoteCommandHandlerStatus(__unused MPRemoteCommandEvent *event) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return MPRemoteCommandHandlerStatusNoSuchContent;
        [strongSelf playPauseTapped];
        return MPRemoteCommandHandlerStatusSuccess;
    }];
    [self addRemoteTarget:center.nextTrackCommand handler:^MPRemoteCommandHandlerStatus(__unused MPRemoteCommandEvent *event) {
        if (!weakSelf) return MPRemoteCommandHandlerStatusNoSuchContent;
        [weakSelf nextTapped];
        return MPRemoteCommandHandlerStatusSuccess;
    }];
    [self addRemoteTarget:center.previousTrackCommand handler:^MPRemoteCommandHandlerStatus(__unused MPRemoteCommandEvent *event) {
        if (!weakSelf) return MPRemoteCommandHandlerStatusNoSuchContent;
        [weakSelf previousTapped];
        return MPRemoteCommandHandlerStatusSuccess;
    }];
    [self addRemoteTarget:center.changePlaybackPositionCommand handler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
        if (!weakSelf) return MPRemoteCommandHandlerStatusNoSuchContent;
        [weakSelf seekTo:((MPChangePlaybackPositionCommandEvent *)event).positionTime];
        return MPRemoteCommandHandlerStatusSuccess;
    }];
}

@end

BOOL YMVLCPlayQueue(NSArray<YMLibraryRow *> *queue, NSInteger index,
                    UIViewController *presenter,
                    void (^failureHandler)(YMLibraryRow *row)) {
    if (!YMVLCIsAvailable() || queue.count == 0 || !presenter) return NO;
    YouModPauseAllPlayers();
    YMVLCPlayerViewController *vc = [[YMVLCPlayerViewController alloc] init];
    vc.queue = queue;
    vc.index = index;
    vc.failureHandler = failureHandler;
    vc.modalPresentationStyle = UIModalPresentationFullScreen;
    [presenter presentViewController:vc animated:YES completion:nil];
    return YES;
}
