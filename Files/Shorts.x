#import "Headers.h"

UIViewController *YouModAppViewController() {
    return UIApplication.sharedApplication.delegate.window.rootViewController;
}

static BOOL isShortsOnlyOn = NO;
static BOOL isFullscreenEnabled = NO;

// MARK: - Immersive Shorts
// All chrome around the video (overlay with like/comment/share, title/channel,
// top bar, progress bar, pivot/tab bar) fades out 2 seconds after entering
// Shorts and after the last interaction. A tap brings it back; swiping to the
// next Short and auto-advance never show it, and a new Short opened while the
// chrome is hidden stays hidden. Leaving Shorts restores everything.
// Default ON via registerDefaults in %ctor; the Settings toggle writes the
// same key.
//
// Tap semantics: a tap while the chrome is hidden only shows the chrome and
// must not toggle pause. The native toggle is swallowed when it goes through
// reelContentViewRequestsPlayPauseToggle: (older Shorts); as a fallback for
// the container-based Shorts, if playerState still flips within 0.45s of that
// tap (and no second tap followed, e.g. double-tap-to-like), the flip is
// undone with play/pause. A tap while the chrome is visible keeps the native
// behaviour (pause/resume) and restarts the 2s timer; while paused the timer
// never hides the chrome.
//
// ShortsOnly / FullScreenShorts own the chrome while they are on: immersive
// stands down (no hiding, no showing) and resumes with a fresh 2s timer when
// they are turned off via pinch-out / the ShortsOnly exit gesture.
#define YMShortsImmersiveKey @"YouModShortsImmersive"
static const NSTimeInterval YMShortsImmersiveDelay = 2.0;
static const NSTimeInterval YMShortsImmersiveFade = 0.35;

@interface YTReelPlayerBarIntegrationController (YMShortsImmersive)
- (void)updatePlayerBarVisibility:(BOOL)visible;
@end

static const void *kYMImmersiveOriginalAlpha = &kYMImmersiveOriginalAlpha;
static const void *kYMImmersiveGesturesAttached = &kYMImmersiveGesturesAttached;
static const void *kYMImmersiveRehideScheduled = &kYMImmersiveRehideScheduled;

@interface YMShortsImmersiveManager : NSObject <UIGestureRecognizerDelegate>
+ (instancetype)shared;
@property (nonatomic, assign) BOOL active;       // a Shorts root view is in a window
@property (nonatomic, assign) BOOL chromeHidden; // hidden by immersive
@property (nonatomic, assign) BOOL animating;
@property (nonatomic, assign) BOOL pivotHiddenByUs;
@property (nonatomic, assign) BOOL playerBarHiddenByUs;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, strong) NSTimer *exitCheckTimer;
@property (nonatomic, strong) NSHashTable<UIView *> *roots;
@property (nonatomic, strong) NSHashTable<UIView *> *chrome;
@property (nonatomic, weak) YTPlayerViewController *player;
@property (nonatomic, weak) YTReelPlayerBarIntegrationController *playerBarController;
@property (nonatomic, assign) NSTimeInterval lastTapAt;
@property (nonatomic, assign) NSTimeInterval lastPanRestartAt;
@property (nonatomic, assign) NSTimeInterval touchDownAt;
@property (nonatomic, assign) NSInteger stateAtTouchDown;
@property (nonatomic, assign) NSTimeInterval swallowToggleUntil;
@property (nonatomic, assign) NSTimeInterval lastTransitionAt;
- (BOOL)enabled;
- (void)noteRootAttached:(UIView *)root overlay:(UIView *)overlay;
- (void)noteRootDetached:(UIView *)root;
- (void)noteChromeView:(UIView *)view;
- (void)noteVideoLoaded:(YTPlayerViewController *)player;
- (void)noteInteraction;
- (void)standDownBegan;
- (void)sceneBecameActive;
- (BOOL)shouldBlockShowPivotBar;
- (BOOL)forcePlayerBarHidden;
- (BOOL)swallowPlayPauseToggle;
@end

@implementation YMShortsImmersiveManager

+ (instancetype)shared {
    static YMShortsImmersiveManager *manager;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ manager = [YMShortsImmersiveManager new]; });
    return manager;
}

- (instancetype)init {
    if ((self = [super init])) {
        _roots = [NSHashTable weakObjectsHashTable];
        _chrome = [NSHashTable weakObjectsHashTable];
        _stateAtTouchDown = -1;
    }
    return self;
}

- (BOOL)enabled {
    return [[NSUserDefaults standardUserDefaults] boolForKey:YMShortsImmersiveKey];
}

// ShortsOnly / FullScreenShorts already hide the chrome their own way.
- (BOOL)standDown {
    return isShortsOnlyOn || isFullscreenEnabled;
}

- (BOOL)isPaused {
    // playerState: 3 = playing, 4 = paused (same convention as Player.x).
    return self.player && [self.player respondsToSelector:@selector(playerState)] && self.player.playerState == 4;
}

- (BOOL)hasVisibleRoot {
    for (UIView *root in self.roots.allObjects) {
        if (!root.window || root.hidden || root.alpha <= 0.01) continue;
        CGRect frame = [root convertRect:root.bounds toView:nil];
        if (CGRectIntersectsRect(frame, root.window.bounds)) return YES;
    }
    return NO;
}

- (BOOL)hasPresentedViewController {
    for (UIView *root in self.roots.allObjects) {
        if (root.window && root._viewControllerForAncestor.presentedViewController) return YES;
    }
    return NO;
}

#pragma mark - Chrome registry

- (BOOL)isChromeClassName:(NSString *)name {
    // Never fade our own UI (download button, pills, dual captions, SponsorBlock).
    if ([name hasPrefix:@"YouMod"] || [name hasPrefix:@"YM"] || [name hasPrefix:@"SB"]) return NO;
    return [name containsString:@"TopBar"] || [name containsString:@"BottomActionBar"]
        || [name containsString:@"PlayerBar"] || [name containsString:@"ProgressBar"]
        || [name containsString:@"SeekBar"] || [name containsString:@"Scrubber"];
}

// The progress bar / top bar are not always inside the overlay view and their
// classes differ between Shorts generations, so discover them by class name
// under the Shorts roots. AsyncDisplay subtrees (overlay content, already
// faded via the overlay itself) are not descended into.
- (void)collectChromeInView:(UIView *)view depth:(NSInteger)depth budget:(NSInteger *)budget {
    if (!view || depth > 10 || *budget <= 0) return;
    for (UIView *sub in view.subviews) {
        if (*budget <= 0) return;
        (*budget)--;
        NSString *name = NSStringFromClass(sub.class);
        if ([self isChromeClassName:name]) [self.chrome addObject:sub];
        if ([name containsString:@"ASDisplay"] || [name containsString:@"AsyncDisplay"]) continue;
        [self collectChromeInView:sub depth:depth + 1 budget:budget];
    }
}

- (void)collectChrome {
    for (UIView *root in self.roots.allObjects) {
        NSInteger budget = 600;
        [self collectChromeInView:root depth:0 budget:&budget];
    }
}

- (void)applyHiddenAlphaToChromeView:(UIView *)view {
    if (view.alpha <= 0.01) return;
    if (!objc_getAssociatedObject(view, kYMImmersiveOriginalAlpha)) {
        objc_setAssociatedObject(view, kYMImmersiveOriginalAlpha, @(view.alpha), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    view.alpha = 0;
}

// Re-apply the hidden alpha once the fade guard expires. Without this, a
// reused cell whose alpha native code reset during the guard window stays
// visible while chromeHidden=YES (and the pivot bar stays hidden).
- (void)scheduleChromeRehide:(UIView *)view after:(NSTimeInterval)delay {
    if (objc_getAssociatedObject(view, kYMImmersiveRehideScheduled)) return;
    objc_setAssociatedObject(view, kYMImmersiveRehideScheduled, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    __weak typeof(self) weakSelf = self;
    __weak UIView *weakView = view;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIView *chromeView = weakView;
        if (!chromeView) return;
        objc_setAssociatedObject(chromeView, kYMImmersiveRehideScheduled, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        YMShortsImmersiveManager *manager = weakSelf;
        if (!manager || !manager.chromeHidden) return;
        if (manager.animating) {
            [manager scheduleChromeRehide:chromeView after:0.1];
            return;
        }
        [manager applyHiddenAlphaToChromeView:chromeView];
    });
}

- (void)noteChromeView:(UIView *)view {
    if (!view) return;
    [self.chrome addObject:view];
    // Native code may reset alpha on cell reuse / layout while we are hidden.
    if (!self.chromeHidden || view.alpha <= 0.01) return;
    NSTimeInterval elapsed = [NSDate timeIntervalSinceReferenceDate] - self.lastTransitionAt;
    if (self.animating || elapsed < YMShortsImmersiveFade + 0.05) {
        // Do not store a mid-fade alpha as the original, but do not drop
        // the re-hide either: re-apply after the guard window.
        NSTimeInterval delay = YMShortsImmersiveFade + 0.07 - elapsed;
        [self scheduleChromeRehide:view after:delay > 0.05 ? delay : 0.05];
        return;
    }
    [self applyHiddenAlphaToChromeView:view];
}

#pragma mark - Hide / show

- (void)setChromeHidden:(BOOL)hidden animated:(BOOL)animated {
    [self collectChrome];
    self.chromeHidden = hidden;
    self.lastTransitionAt = [NSDate timeIntervalSinceReferenceDate];

    NSMutableArray<UIView *> *views = [NSMutableArray array];
    for (UIView *view in self.chrome.allObjects) {
        NSNumber *stored = objc_getAssociatedObject(view, kYMImmersiveOriginalAlpha);
        if (hidden) {
            if (!stored) {
                // Already invisible (HideShortsTopbar, fullscreen, native):
                // not ours to fade or to restore later.
                if (view.alpha <= 0.01) continue;
                objc_setAssociatedObject(view, kYMImmersiveOriginalAlpha, @(view.alpha), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            [views addObject:view];
        } else if (stored) {
            [views addObject:view];
        }
    }

    void (^apply)(void) = ^{
        for (UIView *view in views) {
            if (hidden) {
                view.alpha = 0;
            } else {
                NSNumber *stored = objc_getAssociatedObject(view, kYMImmersiveOriginalAlpha);
                view.alpha = stored ? stored.doubleValue : 1;
            }
        }
    };
    void (^clearStored)(void) = ^{
        if (hidden) return;
        for (UIView *view in views) objc_setAssociatedObject(view, kYMImmersiveOriginalAlpha, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    };
    if (animated) {
        self.animating = YES;
        __weak typeof(self) weakSelf = self;
        [UIView animateWithDuration:YMShortsImmersiveFade delay:0
                            options:UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionBeginFromCurrentState
                         animations:apply
                         completion:^(BOOL finished) {
                             weakSelf.animating = NO;
                             if (weakSelf.chromeHidden) {
                                 // Native code may have reset a reused
                                 // cell's alpha mid-fade; re-apply now
                                 // that the guard window is over.
                                 for (UIView *view in weakSelf.chrome.allObjects) {
                                     [weakSelf applyHiddenAlphaToChromeView:view];
                                 }
                             } else {
                                 // A re-hide during fade-in keeps the stored alphas.
                                 clearStored();
                             }
                         }];
    } else {
        apply();
        clearStored();
    }

    if (hidden) {
        self.pivotHiddenByUs = YES;
        [YouModAppViewController() performSelector:@selector(hidePivotBar)];
        self.playerBarHiddenByUs = YES;
        [self.playerBarController updatePlayerBarVisibility:NO];
    } else {
        if (self.pivotHiddenByUs) {
            self.pivotHiddenByUs = NO;
            // Blocked by the showPivotBar hook while ShortsOnly is on.
            [YouModAppViewController() performSelector:@selector(showPivotBar)];
        }
        if (self.playerBarHiddenByUs) {
            self.playerBarHiddenByUs = NO;
            [self.playerBarController updatePlayerBarVisibility:YES];
        }
    }
}

#pragma mark - Timer

- (void)scheduleTimer {
    [self.timer invalidate];
    self.timer = [NSTimer scheduledTimerWithTimeInterval:YMShortsImmersiveDelay
                                                  target:self
                                                selector:@selector(timerFired)
                                                userInfo:nil
                                                 repeats:NO];
}

- (void)cancelTimer {
    [self.timer invalidate];
    self.timer = nil;
}

- (void)timerFired {
    self.timer = nil;
    if (!self.active || self.chromeHidden || ![self enabled] || [self standDown]) return;
    if (![self hasVisibleRoot]) { [self leaveShorts]; return; }
    // Never hide on pause or under a presented sheet (search, share, ...);
    // re-check after another interval instead.
    if ([self isPaused] || [self hasPresentedViewController]) {
        [self scheduleTimer];
        return;
    }
    [self setChromeHidden:YES animated:YES];
}

#pragma mark - Entering / leaving Shorts

- (void)attachGesturesToRoot:(UIView *)root {
    if (objc_getAssociatedObject(root, kYMImmersiveGesturesAttached)) return;
    objc_setAssociatedObject(root, kYMImmersiveGesturesAttached, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // Passive observers only: simultaneous with every native recognizer
    // (tap-to-pause, double-tap-to-like, paging swipe, scrub), never cancel
    // or delay touches.
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleTap:)];
    tap.delegate = self;
    tap.cancelsTouchesInView = NO;
    tap.delaysTouchesBegan = NO;
    tap.delaysTouchesEnded = NO;
    [root addGestureRecognizer:tap];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
    pan.delegate = self;
    pan.cancelsTouchesInView = NO;
    pan.delaysTouchesBegan = NO;
    pan.delaysTouchesEnded = NO;
    [root addGestureRecognizer:pan];
}

- (void)noteRootAttached:(UIView *)root overlay:(UIView *)overlay {
    if (!root) return;
    BOOL knownRoot = [self.roots containsObject:root];
    [self.roots addObject:root];
    if (overlay) [self.chrome addObject:overlay];
    [self attachGesturesToRoot:root];
    [self.exitCheckTimer invalidate];
    self.exitCheckTimer = nil;

    BOOL wasActive = self.active;
    self.active = YES;
    if (![self enabled]) {
        if (self.chromeHidden) [self setChromeHidden:NO animated:YES];
        return;
    }
    if ([self standDown]) return;
    if (self.chromeHidden) {
        // New cell / auto-advance while hidden: stay hidden, no flash.
        if (!knownRoot || !wasActive) [self setChromeHidden:YES animated:NO];
        else if (overlay) [self noteChromeView:overlay];
        return;
    }
    if (!wasActive) [self scheduleTimer]; // just entered Shorts
}

- (void)noteRootDetached:(UIView *)root {
    if (!self.active) return;
    // Deferred: paging to the next Short and tab/modal transitions detach
    // roots briefly; only leave when no Shorts root is in a window anymore.
    [self.exitCheckTimer invalidate];
    self.exitCheckTimer = [NSTimer scheduledTimerWithTimeInterval:0.4
                                                           target:self
                                                         selector:@selector(exitCheckFired)
                                                         userInfo:nil
                                                          repeats:NO];
}

- (void)exitCheckFired {
    self.exitCheckTimer = nil;
    for (UIView *root in self.roots.allObjects) {
        if (root.window) return; // still in Shorts
    }
    [self leaveShorts];
}

- (void)leaveShorts {
    [self cancelTimer];
    self.swallowToggleUntil = 0;
    // Restores alpha/pivot/progress only if immersive hid them; nothing
    // stays hidden outside Shorts.
    [self setChromeHidden:NO animated:NO];
    self.active = NO;
}

- (void)noteVideoLoaded:(YTPlayerViewController *)player {
    if (player) self.player = player;
    if (!self.active || [self standDown]) return;
    if (![self enabled]) {
        if (self.chromeHidden) [self setChromeHidden:NO animated:YES];
        return;
    }
    if (self.chromeHidden) {
        // Auto-advance / new video while hidden: re-assert, never show.
        [self setChromeHidden:YES animated:NO];
    } else {
        [self scheduleTimer];
    }
}

// ShortsOnly / FullScreenShorts just turned off and restored the chrome
// themselves; take over from here with a fresh timer.
- (void)noteInteraction {
    if (!self.active || ![self enabled] || [self standDown]) return;
    [self setChromeHidden:NO animated:YES];
    [self scheduleTimer];
}

- (void)standDownBegan {
    [self cancelTimer];
    // The other mode owns visibility now; stored alphas are kept so
    // noteInteraction can restore anything immersive had hidden.
    self.chromeHidden = NO;
}

- (void)sceneBecameActive {
    if (self.active && !self.chromeHidden && [self enabled] && ![self standDown]) [self scheduleTimer];
}

#pragma mark - Native chrome hooks

- (BOOL)shouldBlockShowPivotBar {
    if (!self.active || !self.chromeHidden || ![self enabled]) return NO;
    // Shorts may stay in the hierarchy off-screen after a tab switch without
    // detaching; never keep the pivot bar hidden outside Shorts.
    if (![self hasVisibleRoot]) {
        [self leaveShorts];
        return NO;
    }
    return YES;
}

- (BOOL)forcePlayerBarHidden {
    return self.active && self.chromeHidden && [self enabled];
}

- (BOOL)swallowPlayPauseToggle {
    if ([NSDate timeIntervalSinceReferenceDate] <= self.swallowToggleUntil) {
        self.swallowToggleUntil = 0;
        return YES;
    }
    return NO;
}

#pragma mark - Gestures

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    // Capture playback state at touch-down, before the native tap recognizer
    // toggles pause, so a tap that only shows the chrome can be undone.
    self.touchDownAt = [NSDate timeIntervalSinceReferenceDate];
    self.stateAtTouchDown = (self.player && [self.player respondsToSelector:@selector(playerState)])
        ? self.player.playerState : -1;
    return YES;
}

- (void)schedulePauseUndoFromState:(NSInteger)before tapAt:(NSTimeInterval)tapAt {
    if (before != 3 && before != 4) return;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        YMShortsImmersiveManager *manager = weakSelf;
        // A later tap (e.g. second half of double-tap-to-like) cancels the undo;
        // duplicate handlers for the same tap fire within milliseconds.
        if (!manager || !manager.active || manager.chromeHidden || manager.lastTapAt - tapAt > 0.1) return;
        YTPlayerViewController *player = manager.player;
        if (!player || ![player respondsToSelector:@selector(playerState)]) return;
        NSInteger now = player.playerState;
        if (before == 3 && now == 4 && [player respondsToSelector:@selector(play)]) [player play];
        else if (before == 4 && now == 3 && [player respondsToSelector:@selector(pause)]) [player pause];
    });
}

- (void)handleTap:(UITapGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateEnded) return;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - self.lastTapAt < 0.25) { self.lastTapAt = now; return; } // same tap seen by nested roots
    self.lastTapAt = now;
    if (!self.active || [self standDown]) return;
    if (![self enabled]) {
        if (self.chromeHidden) [self setChromeHidden:NO animated:YES];
        return;
    }
    if (self.chromeHidden) {
        // Tap only shows the chrome; swallow/undo the native pause toggle.
        NSInteger before = (now - self.touchDownAt < 1.5) ? self.stateAtTouchDown : -1;
        [self setChromeHidden:NO animated:YES];
        [self scheduleTimer];
        self.swallowToggleUntil = now + 0.5;
        [self schedulePauseUndoFromState:before tapAt:now];
    } else {
        // Native pause/resume proceeds; the timer re-checks pause on fire.
        [self scheduleTimer];
    }
}

- (void)handlePan:(UIPanGestureRecognizer *)gesture {
    // Swiping between Shorts (or scrubbing) never shows hidden chrome.
    if (!self.active || self.chromeHidden || ![self enabled] || [self standDown]) return;
    if (gesture.state == UIGestureRecognizerStateBegan
        || gesture.state == UIGestureRecognizerStateEnded
        || gesture.state == UIGestureRecognizerStateCancelled) {
        [self scheduleTimer];
    } else if (gesture.state == UIGestureRecognizerStateChanged) {
        NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
        if (now - self.lastPanRestartAt > 0.5) {
            self.lastPanRestartAt = now;
            [self scheduleTimer];
        }
    }
}

@end

static void YMImmersiveNoteRootAttached(UIView *root, UIView *overlay) {
    [[YMShortsImmersiveManager shared] noteRootAttached:root overlay:overlay];
}
static void YMImmersiveNoteRootDetached(UIView *root) {
    [[YMShortsImmersiveManager shared] noteRootDetached:root];
}
static void YMImmersiveNoteChromeView(UIView *view) {
    [[YMShortsImmersiveManager shared] noteChromeView:view];
}
static void YMImmersiveNoteVideoLoaded(YTPlayerViewController *player) {
    [[YMShortsImmersiveManager shared] noteVideoLoaded:player];
}
static void YMImmersiveNoteInteraction(void) {
    [[YMShortsImmersiveManager shared] noteInteraction];
}
static void YMImmersiveStandDownBegan(void) {
    [[YMShortsImmersiveManager shared] standDownBegan];
}
static UIView *YMShortsOverlayView(UIView *view) {
    @try {
        return [view valueForKey:@"_overlayView"];
    } @catch (id ex) {
        return nil;
    }
}

// Enables shorts quality - works best with YTClassicVideoQuality
%hook YTHotConfig
- (BOOL)enableOmitAdvancedMenuInShortsVideoQualityPicker { return IS_ENABLED(EnablesShortsQuality) ? YES : %orig; }
- (BOOL)enableShortsVideoQualityPicker { return IS_ENABLED(EnablesShortsQuality) ? YES : %orig; }
- (BOOL)iosEnableImmersiveLivePlayerVideoQuality { return IS_ENABLED(EnablesShortsQuality) ? YES : %orig; }
- (BOOL)iosEnableShortsPlayerVideoQuality { return IS_ENABLED(EnablesShortsQuality) ? YES : %orig; }
- (BOOL)iosEnableShortsPlayerVideoQualityRestartVideo { return IS_ENABLED(EnablesShortsQuality) ? YES : %orig; }
- (BOOL)iosEnableSimplerTitleInShortsVideoQualityPicker { return IS_ENABLED(EnablesShortsQuality) ? YES : %orig; }
- (BOOL)enablePlayerBarForVerticalVideoWhenControlsHiddenInFullscreen { return IS_ENABLED(ShowShortsSeekbar) ? YES : %orig; }
%end

// Always show Shorts seekbar
%hook YTShortsPlayerViewController
- (BOOL)shouldAlwaysEnablePlayerBar { return IS_ENABLED(ShowShortsSeekbar) ? YES : %orig; }
- (BOOL)shouldEnablePlayerBarOnlyOnPause { return IS_ENABLED(ShowShortsSeekbar) ? NO : %orig; }
%end

%hook YTReelPlayerViewControllerSub
- (BOOL)shouldAlwaysEnablePlayerBar { return IS_ENABLED(ShowShortsSeekbar) ? YES : %orig; }
- (BOOL)shouldEnablePlayerBarOnlyOnPause { return IS_ENABLED(ShowShortsSeekbar) ? NO : %orig; }
%end

%hook YTColdConfig
- (BOOL)iosEnableVideoPlayerScrubber { return IS_ENABLED(ShowShortsSeekbar) ? YES : %orig; }
- (BOOL)mobileShortsTabInlinedExpandWatchOnDismiss { return IS_ENABLED(ShowShortsSeekbar) ? YES : %orig; }
%end

static void YouModRemoveShortsOverlayButton(_ASDisplayView *dpView) {
    NSDictionary *buttonsList = @{
        @"id.reel_like_button": @(IS_ENABLED(RemoveShortsLikeButton)),
        @"id.reel_like_toggled_button": @(IS_ENABLED(RemoveShortsLikeButton)),
        @"id.reel_comment_button": @(IS_ENABLED(RemoveShortsCommentButton)),
        @"id.reel_share_button": @(IS_ENABLED(RemoveShortsShareButton)),
        @"id.reel_remix_button" : @(IS_ENABLED(RemoveShortsRemixButton)),
        @"id.reel_pivot_button": @(IS_ENABLED(RemoveShortsSoundMetadataButton)),
        @"reel_save_button.eml" : @(IS_ENABLED(RemoveShortsSaveButton)),
        @"id.reel_ask_button" : @(IS_ENABLED(RemoveShortsAskButton))
    };
    ASDisplayNode *node = dpView.keepalive_node;
    for (NSString *button in buttonsList) {
        if ([buttonsList[button] boolValue]) {
            for (ASDisplayNode *child in node.yogaChildren.copy) {
                if ([child.description containsString:button]) [node removeYogaChild:child];
                else if (IS_ENABLED(RemoveShortsSaveButton)) {
                    NSString *desc = nil;
                    @try {
                        desc = [[[[child nodeController] performSelector:@selector(owningComponent)] performSelector:@selector(owningComponent)] description];
                    } @catch (id ex) {
                        continue;
                    }
                    if (desc != nil && [desc containsString:button]) [node removeYogaChild:child];
                }
            }
        }
    }   
}

%hook YTReelPlayerViewController
- (BOOL)shouldAlwaysEnablePlayerBar { return IS_ENABLED(ShowShortsSeekbar) ? YES : %orig; }
- (BOOL)shouldEnablePlayerBarOnlyOnPause { return IS_ENABLED(ShowShortsSeekbar) ? NO : %orig; }
- (void)loadPlayerBar {
    %orig;
    if ((isShortsOnlyOn && IS_ENABLED(ShortsOnly)) || (isFullscreenEnabled && IS_ENABLED(FullScreenShorts))) [YouModAppViewController() performSelector:@selector(hidePivotBar)];
    YMImmersiveNoteVideoLoaded(self.player);
    YTPlayerViewController *main = self.player;
    if (INTFORVAL(CaptionTrack) != 0) [main performSelector:@selector(YouModAutoCaptions) withObject:nil afterDelay:0.5];
    if (INTFORVAL(ShortsAutoSpeedIndex) != 0) [main performSelector:@selector(YouModSetAutoSpeed) withObject:nil afterDelay:0.5];
}
- (void)reelContentViewRequestsPlayPauseToggle:(id)arg {
    // A tap that only brought the immersive chrome back must not toggle pause.
    if ([[YMShortsImmersiveManager shared] swallowPlayPauseToggle]) return;
    %orig;
}
// End of a Short: advance or pause instead of looping. maybeLoopPlayback is 20.x;
// 21.x renamed it handleLoopBehavior.
- (void)maybeLoopPlayback {
    NSInteger action = INTFORVAL(ShortsActionIndex);
    if (action == 1) [self reelContentViewRequestsAdvanceToNextVideo:nil];
    else if (action == 2) [self reelContentViewRequestsPlayPauseToggle:nil];
    else %orig;
}
- (void)handleLoopBehavior {
    NSInteger action = INTFORVAL(ShortsActionIndex);
    if (action == 1) [self reelContentViewRequestsAdvanceToNextVideo:nil];
    else if (action == 2) [self reelContentViewRequestsPlayPauseToggle:nil];
    else %orig;
}
%end

// YT 21.4x: Shorts are hosted by YTReelContainerViewController + YTShortsContentPresenter, not YTReelPlayerViewController
%hook YTReelContainerViewController
- (void)handleLoopBehavior {
    NSInteger action = INTFORVAL(ShortsActionIndex);
    if (action == 1) [[self valueForKey:@"_delegate"] playbackSequentialItemControllerDidRequestNextReel:self isAutoAdvance:YES];
    else if (action == 2) return;
    else %orig;
}
- (void)setupPlayerForPiP { if (!IS_ENABLED(DisablesShortsPiP)) %orig; }
- (void)loadPlayerBarAndShowIfNeeded {
    %orig;
    if ((isShortsOnlyOn && IS_ENABLED(ShortsOnly)) || (isFullscreenEnabled && IS_ENABLED(FullScreenShorts))) [YouModAppViewController() performSelector:@selector(hidePivotBar)];
    YMImmersiveNoteVideoLoaded(self.player);
    YTPlayerViewController *main = self.player;
    if (INTFORVAL(CaptionTrack) != 0) [main performSelector:@selector(YouModAutoCaptions) withObject:nil afterDelay:0.5];
    if (INTFORVAL(ShortsAutoSpeedIndex) != 0) [main performSelector:@selector(YouModSetAutoSpeed) withObject:nil afterDelay:0.5];
}
%end

%hook YTReelPlayerBarIntegrationController
- (void)updatePlayerBarVisibility:(BOOL)visible {
    [YMShortsImmersiveManager shared].playerBarController = self;
    %orig([[YMShortsImmersiveManager shared] forcePlayerBarHidden] ? NO : (IS_ENABLED(ShowShortsSeekbar) ? YES : visible));
}
%end

%hook YTReelTopBarView
- (void)didMoveToWindow {
    %orig;
    if (IS_ENABLED(HideShortsTopbar)) self.hidden = YES;
    if (self.window) YMImmersiveNoteChromeView(self);
}
- (void)setHidden:(BOOL)arg { %orig(IS_ENABLED(HideShortsTopbar) ? YES : arg); }
%end

%hook YTPausedStateCarouselView
- (void)didMoveToWindow {
    %orig;
    if (IS_ENABLED(HideShortsSubbar)) self.hidden = YES;
}
%end

%hook YTReelAccessoryView
- (void)setAccessoryViewElementRenderer:(YTIElementRenderer *)renderer hdrUIBoostRatio:(float)ratio {
    if (IS_ENABLED(HideShortsSubbar) && renderer && [renderer.description containsString:@"shorts_paused_state.eml"]) return;
    %orig;
}
%end

void YouModRemoveShortsPausedButtons(_ASDisplayView *self, NSString *iden) {
    if (!IS_ENABLED(RemoveShortsPausedSubButton) && !IS_ENABLED(RemoveShortsPausedLiveButton) && !IS_ENABLED(RemoveShortsPausedLensButton) && !IS_ENABLED(RemoveShortsPausedTrendsButton)) return;
    if (![iden containsString:@"id.ui.shorts_paused_state."] && ![iden hasSuffix:@"_button"]) return;
    ASScrollView *view = (ASScrollView *)self.superview;
    if (![view isKindOfClass:%c(ASScrollView)]) return;
    NSDictionary *buttonsList = @{
        @"id.ui.shorts_paused_state.subscriptions_button": @(IS_ENABLED(RemoveShortsPausedSubButton)),
        @"id.ui.shorts_paused_state.live_button": @(IS_ENABLED(RemoveShortsPausedLiveButton)),
        @"id.ui.shorts_paused_state.lens_button": @(IS_ENABLED(RemoveShortsPausedLensButton)),
        @"id.ui.shorts_paused_state.trends_button" : @(IS_ENABLED(RemoveShortsPausedTrendsButton))
    };
    for (NSString *button in buttonsList) {
        if ([buttonsList[button] boolValue] && [iden isEqualToString:button]) {
            ASDisplayNode *node = view.scrollNode;
            for (ASDisplayNode *child in node.yogaChildren) {
                if ([child.description containsString:button]) {
                    [node removeYogaChild:child];
                    break;
                }
            }
        }
    }
}

void YouModFilterShortsDisplayView(_ASDisplayView *view, NSString *iden) {
    UIViewController *con = view._viewControllerForAncestor;
    BOOL isShorts = [con isKindOfClass:%c(YTShortsPlayerViewController)] || [con isKindOfClass:%c(YTShortsContentPresenter)];
    if (([iden isEqualToString:@"id.sponsor_button"] || [iden isEqualToString:@"eml.reel_sponsor_button"]) && IS_ENABLED(HideSponsorButton)) {
        if (![con isKindOfClass:%c(YTWatchNextResultsViewController)] && !isShorts) return;
        ASDisplayNode *supNode = ((_ASDisplayView *)view.superview).keepalive_node;
        for (ASDisplayNode *child in supNode.yogaChildren) {
            if ([child.description containsString:@"sponsor_button"]) {
                [supNode removeYogaChild:child];
                break;
            }
        }
    }
    else if (!isShorts) return;
    else if (([iden isEqualToString:@"product_sticker.main_target"] || [iden isEqualToString:@"product_sticker.secondary_target"]) && IS_ENABLED(HideShortsProducts)) view.hidden = YES;
    else if ([iden isEqualToString:@"id.elements.components.suggested_action"] && IS_ENABLED(HideShortsRecbar)) view.hidden = YES;
    else if ([iden isEqualToString:@"eml.shorts-disclosures"] && IS_ENABLED(RemoveShortsDisclosure)) {
        _ASDisplayView *dpView = (_ASDisplayView *)((_ASDisplayView *)view.superview).superview;
        ASDisplayNode *node = dpView.keepalive_node;
        _ASDisplayView *maindpView = (_ASDisplayView *)dpView.superview;
        ASDisplayNode *mainNode = maindpView.keepalive_node;
        [mainNode removeYogaChild:node];
    } else if (IS_ENABLED(RemoveShortsSubButton) && [iden hasSuffix:@"_subscribe_button"] && [iden hasPrefix:@"eml."]) {
        if ([iden isEqualToString:@"eml.animated_subscribe_button"] || [iden isEqualToString:@"eml.compact_subscribe_button"]) {
            view.hidden = YES;
        } else if ([iden isEqualToString:@"eml.compact_avatar_subscribe_button"]) {
            ASDisplayNode *node = ((_ASDisplayView *)view).keepalive_node;
            [node removeYogaChild:node.yogaChildren.lastObject];
            [view setValue:nil forKey:@"_gestureRecognizers"];
        }
    } else if ([iden isEqualToString:@"eml.shorts-video-title-new"] && IS_ENABLED(RemoveShortsVideoTitle)) {
        _ASDisplayView *title = view;
        for (int i=0; i<3; i++) title = (_ASDisplayView *)title.superview;
        ASDisplayNode *node = title.keepalive_node;
        title = (_ASDisplayView *)title.superview;
        [title.keepalive_node removeYogaChild:node];
    } else if ([iden isEqualToString:@"eml.reel_channel_bar.channel_name"] && IS_ENABLED(RemoveShortsChannelName)) {
        _ASDisplayView *bruh = view;
        for (int i=0; i<=1; i++) bruh = (_ASDisplayView *)bruh.superview;
        ASDisplayNode *node = bruh.keepalive_node;
        [node removeYogaChild:node.yogaChildren.lastObject];
    } else if ([iden isEqualToString:@"decorated-avatar-id"] && IS_ENABLED(RemoveShortsChannelProfile)) {
        ASDisplayNode *node = ((_ASDisplayView *)view.superview).keepalive_node;
        [node removeYogaChild:node.yogaChildren.firstObject];
    } else {
        ASDisplayNode *no = view.keepalive_node;
        NSString *desc = nil;
        @try {
            desc = [[[no nodeController] performSelector:@selector(owningComponent)] description];
        } @catch (...) {}
        BOOL isCommentBar = [desc containsString:@"participation_bar.eml"] && IS_ENABLED(RemoveShortsCommentBar);
        if (desc != nil && (isCommentBar || ([desc containsString:@"in_short_survey.eml"] && IS_ENABLED(HideSurveys)))) {
            ASDisplayNode *supNode = ((_ASDisplayView *)view.superview).keepalive_node;
            [supNode removeYogaChild:no];
        } else {
            desc = nil;
            @try {
                desc = [[[[no nodeController] performSelector:@selector(children)] performSelector:@selector(firstObject)] description];
            } @catch (...) {
                return;
            }
            if (desc != nil && [desc containsString:@"reel_carousel.eml"] && IS_ENABLED(RemoveShortsRelatedButtons)) {
                ASDisplayNode *supNode = ((_ASDisplayView *)view.superview).keepalive_node;
                [supNode removeYogaChild:no];
            }
        }
    }
}

// bro, it's becoming lowkey tiktok
%hook YTReelWatchRootView
- (void)setBottomActionBarView:(UIView *)view {
    if (IS_ENABLED(RemoveShortsCommentBar)) return;
    %orig;
    if (view) YMImmersiveNoteChromeView(view);
}
%end

%hook YTAppDelegate
- (void)sceneDidBecomeActive:(UIScene *)scene {
    %orig;
    if ((isFullscreenEnabled && IS_ENABLED(FullScreenShorts)) || (isShortsOnlyOn && IS_ENABLED(ShortsOnly))) [YouModAppViewController() performSelector:@selector(hidePivotBar)];
    [[YMShortsImmersiveManager shared] sceneBecameActive];
}
%end

// Filtering Shorts overlay buttons
%hook YTReelWatchPlaybackOverlayView
- (void)layoutActionBar {
    %orig;
    YMImmersiveNoteChromeView(self);
    if (!IS_ENABLED(RemoveShortsLikeButton) && !IS_ENABLED(RemoveShortsCommentButton) && !IS_ENABLED(RemoveShortsShareButton) && !IS_ENABLED(RemoveShortsRemixButton) && !IS_ENABLED(RemoveShortsSoundMetadataButton) && !IS_ENABLED(RemoveShortsSaveButton) && !IS_ENABLED(RemoveShortsAskButton)) return;
    _ASDisplayView *view = nil;
    @try {
        view = [self valueForKey:@"_playerOverlayView"];
    } @catch (id ex) {}
    if (view != nil) {
        _ASDisplayView *check = view;
        while (view.subviews.count == 1) view = view.subviews[0];
        if (view.subviews.count > 1 && view != check && [view isKindOfClass:%c(_ASDisplayView)]) YouModRemoveShortsOverlayButton(view.subviews[1]);
    } else {
        view = [self valueForKey:@"_actionBarComponentView"];
        if (view == nil) return;
        _ASDisplayView *check = view;
        while (view.subviews.count == 1) view = view.subviews[0];
        if (view != check && view.subviews.count > 1 && [view isKindOfClass:%c(_ASDisplayView)]) YouModRemoveShortsOverlayButton(view);
    }
}
- (void)setLensButtonElementRenderer:(YTIElementRenderer *)renderer { if (!IS_ENABLED(RemoveShortsCenterLensButton)) %orig; }
%end

// new hook for newer YT
%hook YTShortsContentPresenterView
- (void)didMoveToWindow {
    %orig;
    if (self.window) YMImmersiveNoteRootAttached(self, YMShortsOverlayView(self));
    else YMImmersiveNoteRootDetached(self);
}
- (void)layoutSubviews {
    %orig;
    if (self.window) YMImmersiveNoteRootAttached(self, YMShortsOverlayView(self));
    if (!IS_ENABLED(RemoveShortsLikeButton) && !IS_ENABLED(RemoveShortsCommentButton) && !IS_ENABLED(RemoveShortsShareButton) && !IS_ENABLED(RemoveShortsRemixButton) && !IS_ENABLED(RemoveShortsSoundMetadataButton) && !IS_ENABLED(RemoveShortsSaveButton) && !IS_ENABLED(RemoveShortsAskButton)) return;
    _ASDisplayView *view = [self valueForKey:@"_overlayView"];
    _ASDisplayView *check = view;
    while (view.subviews.count == 1) view = view.subviews[0];
    if (view.subviews.count > 1 && view != check && [view isKindOfClass:%c(_ASDisplayView)]) YouModRemoveShortsOverlayButton(view.subviews[1]);
}
- (void)setLensButtonElementRenderer:(YTIElementRenderer *)renderer { if (!IS_ENABLED(RemoveShortsCenterLensButton)) %orig; }
%end

%hook YTPlayerView
- (void)didPinch:(UIPinchGestureRecognizer *)gesture {
    %orig;
    BOOL isNotOk = isShortsOnlyOn && IS_ENABLED(ShortsOnly);
    if (IS_ENABLED(FullScreenShorts) && !isNotOk) {
        UIViewController *vc = self._viewControllerForAncestor.parentViewController;
        if ([vc isKindOfClass:%c(YTShortsPlayerViewController)]
            || [vc isKindOfClass:%c(YTReelContainerViewController)]) {
            UIView *mainView = vc.view;
            @try {
                mainView = [mainView valueForKey:@"_overlayView"];
            } @catch (id ex) {
                mainView = [mainView valueForKey:@"_playbackOverlay"];
            }
            UIViewController *appVC = YouModAppViewController();
            if (gesture.scale > 1) {
                isFullscreenEnabled = YES;
                YMImmersiveStandDownBegan();
                [appVC performSelector:@selector(hidePivotBar)];
                [UIView animateWithDuration:0.3 animations:^{ mainView.alpha = 0; }];
            } else {
                isFullscreenEnabled = NO;
                [appVC performSelector:@selector(showPivotBar)];
                [UIView animateWithDuration:0.3 animations:^{ mainView.alpha = 1; }];
                YMImmersiveNoteInteraction();
            }
        }
    }
}
%end

%hook YTReelFreeZoomOverlayView
- (void)didPinch:(UIPinchGestureRecognizer *)gesture { IS_ENABLED(FullScreenShorts) ?
    [(YTPlayerView *)([[self._viewControllerForAncestor.parentViewController valueForKey:@"_player"] valueForKey:@"_view"]) didPinch:gesture] : %orig; 
}
- (void)didPan:(UIPanGestureRecognizer *)gesture { if (!IS_ENABLED(FullScreenShorts)) %orig; }
%end

%hook YTReelContentView
%property (nonatomic, retain) UILongPressGestureRecognizer *YouModExitShortsOnlyGesture;
- (void)didMoveToWindow {
    %orig;
    self.playbackOverlay.alpha = !isFullscreenEnabled;
    if (self.window) YMImmersiveNoteRootAttached(self, self.playbackOverlay);
    else YMImmersiveNoteRootDetached(self);
    if (isShortsOnlyOn) {
        if (!self.YouModExitShortsOnlyGesture) {
            self.YouModExitShortsOnlyGesture = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(YouModTurnOffShortsOnly:)];
            self.YouModExitShortsOnlyGesture.numberOfTouchesRequired = 2;
            self.YouModExitShortsOnlyGesture.minimumPressDuration = 0.5;
            [self addGestureRecognizer:self.YouModExitShortsOnlyGesture];
        }
    } else if (self.YouModExitShortsOnlyGesture) {
        [self removeGestureRecognizer:self.YouModExitShortsOnlyGesture];
        self.YouModExitShortsOnlyGesture = nil;
    }
}
%new
- (void)YouModTurnOffShortsOnly:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    isShortsOnlyOn = NO;
    [self removeGestureRecognizer:self.YouModExitShortsOnlyGesture];
    self.YouModExitShortsOnlyGesture = nil;
    UIView *parent = sbGetNotificationParent();
    [YouModPillView showSuccessInView:parent message:LOC(@"SHORTS_ONLY_DISABLED") duration:3.0];
    [YouModAppViewController() performSelector:@selector(showPivotBar)];
    [UIView animateWithDuration:0.3 animations:^{ self.playbackOverlay.alpha = 1; }];
    YMImmersiveNoteInteraction();
}
%end

%hook YTReelContainerView
%property (nonatomic, retain) UILongPressGestureRecognizer *YouModExitShortsOnlyGesture;
- (void)didMoveToWindow {
    %orig;
    self.overlayView.alpha = !isFullscreenEnabled;
    if (self.window) YMImmersiveNoteRootAttached(self, self.overlayView);
    else YMImmersiveNoteRootDetached(self);
    if (isShortsOnlyOn) {
        if (!self.YouModExitShortsOnlyGesture) {
            self.YouModExitShortsOnlyGesture = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(YouModTurnOffShortsOnly:)];
            self.YouModExitShortsOnlyGesture.numberOfTouchesRequired = 2;
            self.YouModExitShortsOnlyGesture.minimumPressDuration = 0.5;
            [self addGestureRecognizer:self.YouModExitShortsOnlyGesture];
        }
    } else if (self.YouModExitShortsOnlyGesture) {
        [self removeGestureRecognizer:self.YouModExitShortsOnlyGesture];
        self.YouModExitShortsOnlyGesture = nil;
    }
}
%new
- (void)YouModTurnOffShortsOnly:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    isShortsOnlyOn = NO;
    [self removeGestureRecognizer:self.YouModExitShortsOnlyGesture];
    self.YouModExitShortsOnlyGesture = nil;
    UIView *parent = sbGetNotificationParent();
    [YouModPillView showSuccessInView:parent message:LOC(@"SHORTS_ONLY_DISABLED") duration:3.0];
    [YouModAppViewController() performSelector:@selector(showPivotBar)];
    [UIView animateWithDuration:0.3 animations:^{ self.overlayView.alpha = 1; }];
    YMImmersiveNoteInteraction();
}
%end

%hook YTAppViewController
- (void)showPivotBar { if (!isShortsOnlyOn && ![[YMShortsImmersiveManager shared] shouldBlockShowPivotBar]) %orig; }
%end

%hook YTAppViewControllerImpl
- (void)showPivotBar { if (!isShortsOnlyOn && ![[YMShortsImmersiveManager shared] shouldBlockShowPivotBar]) %orig; }
%end

%ctor {
    [[NSUserDefaults standardUserDefaults] registerDefaults:@{YMShortsImmersiveKey: @YES}];
    if (IS_ENABLED(ShortsOnly)) isShortsOnlyOn = YES;
    %init;
}
