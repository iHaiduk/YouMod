#import "Headers.h"
#import <MediaPlayer/MediaPlayer.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>

// Standard-player vertical adjust gestures for the downloaded-video
// players (VLC and AVPlayer): swipe up/down on the left half adjusts
// screen brightness, on the right half system volume, with a pill
// indicator (icon + percent + bar) over the video. Same mechanism as
// the main player's gesture controls in Player.x (MPVolumeView slider
// for system volume, UIScreen brightness), packaged as a small
// controller both library players install on their root view.

@interface YMAdjustGestureController () <UIGestureRecognizerDelegate>
@property (nonatomic, weak) UIView *hostView;
@property (nonatomic, strong) UIView *indicatorView;
@property (nonatomic, strong) UIImageView *indicatorIcon;
@property (nonatomic, strong) UILabel *indicatorLabel;
@property (nonatomic, strong) UIView *indicatorBarFill;
@property (nonatomic, strong) NSTimer *indicatorHideTimer;
@property (nonatomic, assign) BOOL adjustingVolume;
@property (nonatomic, assign) float startValue;
@property (nonatomic, assign) CGFloat startTranslationY;
@property (nonatomic, assign) BOOL enabled;
@end

static const void *kYMAdjustGestureControllerKey = &kYMAdjustGestureControllerKey;

@implementation YMAdjustGestureController

+ (void)installOnView:(UIView *)view {
    if (!view || objc_getAssociatedObject(view, kYMAdjustGestureControllerKey)) return;
    YMAdjustGestureController *controller = [YMAdjustGestureController new];
    controller.enabled = YES;
    controller.hostView = view;
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc]
        initWithTarget:controller action:@selector(handlePan:)];
    pan.delegate = controller;
    pan.cancelsTouchesInView = NO;
    pan.maximumNumberOfTouches = 1;
    [view addGestureRecognizer:pan];
    // The host view retains the controller for its lifetime.
    objc_setAssociatedObject(view, kYMAdjustGestureControllerKey, controller,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

+ (UISlider *)volumeSlider {
    static MPVolumeView *volumeView;
    if (!volumeView) volumeView = [[MPVolumeView alloc] initWithFrame:CGRectMake(-4000, -4000, 1, 1)];
    if (!volumeView.superview) {
        UIWindow *keyWindow = [YMHelpers keyWindow];
        if (keyWindow) {
            [keyWindow addSubview:volumeView];
            [volumeView layoutIfNeeded];
        }
    }
    for (UIView *v in volumeView.subviews)
        if ([v isKindOfClass:UISlider.class]) return (UISlider *)v;
    return nil;
}

+ (void)setEnabled:(BOOL)enabled forView:(UIView *)view {
    YMAdjustGestureController *controller =
        objc_getAssociatedObject(view, kYMAdjustGestureControllerKey);
    controller.enabled = enabled;
}

#pragma mark - Gesture delegate

// Only vertical-dominant pans begin: horizontal movement stays with
// seek/scrub gestures, a plain tap never starts a pan, and touches on
// controls (buttons, seek slider) are left to the controls.
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (!self.enabled) return NO;
    UIPanGestureRecognizer *pan = (UIPanGestureRecognizer *)gestureRecognizer;
    CGPoint velocity = [pan velocityInView:self.hostView];
    return fabs(velocity.y) > fabs(velocity.x);
}

// Recognize alongside the system player's own gestures (swipe-down
// dismiss, double-tap seek) instead of starving them: our pan only
// begins on vertical-dominant movement, taps fail on movement anyway.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldReceiveTouch:(UITouch *)touch {
    if ([touch.view isKindOfClass:[UIControl class]]) return NO;
    // Caption rows are long-press dragged; never steal their touches.
    Class captionClass = NSClassFromString(@"YMDualCaptionLabel");
    if (captionClass && [touch.view isKindOfClass:captionClass]) return NO;
    return YES;
}

#pragma mark - Pan handling

- (void)handlePan:(UIPanGestureRecognizer *)pan {
    UIView *host = self.hostView;
    if (!host) return;
    if (pan.state == UIGestureRecognizerStateBegan) {
        CGPoint location = [pan locationInView:host];
        self.adjustingVolume = location.x >= host.bounds.size.width / 2.0;
        self.startValue = self.adjustingVolume
            ? [AVAudioSession sharedInstance].outputVolume
            : (float)[UIScreen mainScreen].brightness;
        self.startTranslationY = [pan translationInView:host].y;
        [self showIndicatorWithValue:self.startValue];
    } else if (pan.state == UIGestureRecognizerStateChanged) {
        CGFloat height = MAX(host.bounds.size.height, 1.0);
        CGFloat adjusted = [pan translationInView:host].y - self.startTranslationY;
        // A swipe over ~70% of the height spans the full range.
        float value = self.startValue - (float)(adjusted / (height * 0.7));
        value = fmaxf(fminf(value, 1.0f), 0.0f);
        if (self.adjustingVolume) {
            UISlider *slider = [YMAdjustGestureController volumeSlider];
            if (slider) slider.value = value;
        } else {
            [UIScreen mainScreen].brightness = value;
        }
        [self showIndicatorWithValue:value];
    } else if (pan.state == UIGestureRecognizerStateEnded ||
               pan.state == UIGestureRecognizerStateCancelled ||
               pan.state == UIGestureRecognizerStateFailed) {
        [self scheduleIndicatorHide];
    }
}

#pragma mark - Indicator

- (void)buildIndicatorIfNeeded {
    if (self.indicatorView) return;
    UIView *pill = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 150, 44)];
    pill.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    pill.layer.cornerRadius = 22;
    pill.userInteractionEnabled = NO;
    pill.alpha = 0;
    self.indicatorIcon = [[UIImageView alloc] initWithFrame:CGRectMake(14, 11, 22, 22)];
    self.indicatorIcon.tintColor = UIColor.whiteColor;
    self.indicatorIcon.contentMode = UIViewContentModeScaleAspectFit;
    [pill addSubview:self.indicatorIcon];
    self.indicatorLabel = [[UILabel alloc] initWithFrame:CGRectMake(42, 0, 48, 44)];
    self.indicatorLabel.textColor = UIColor.whiteColor;
    self.indicatorLabel.font = [UIFont boldSystemFontOfSize:15];
    [pill addSubview:self.indicatorLabel];
    UIView *barTrack = [[UIView alloc] initWithFrame:CGRectMake(92, 19, 44, 6)];
    barTrack.backgroundColor = [UIColor colorWithWhite:1 alpha:0.3];
    barTrack.layer.cornerRadius = 3;
    barTrack.clipsToBounds = YES;
    [pill addSubview:barTrack];
    self.indicatorBarFill = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 0, 6)];
    self.indicatorBarFill.backgroundColor = UIColor.whiteColor;
    [barTrack addSubview:self.indicatorBarFill];
    self.indicatorView = pill;
}

- (void)showIndicatorWithValue:(float)value {
    UIView *host = self.hostView;
    if (!host) return;
    [self buildIndicatorIfNeeded];
    if (self.indicatorView.superview != host) [host addSubview:self.indicatorView];
    [host bringSubviewToFront:self.indicatorView];
    self.indicatorView.center = CGPointMake(host.bounds.size.width / 2.0,
                                            host.bounds.size.height / 6.0);
    NSString *symbol;
    if (self.adjustingVolume) {
        if (value <= 0.0f) symbol = @"speaker.slash.fill";
        else if (value <= 0.33f) symbol = @"speaker.wave.1.fill";
        else if (value <= 0.66f) symbol = @"speaker.wave.2.fill";
        else symbol = @"speaker.wave.3.fill";
    } else {
        symbol = value <= 0.5f ? @"sun.min.fill" : @"sun.max.fill";
    }
    self.indicatorIcon.image = [UIImage systemImageNamed:symbol];
    self.indicatorLabel.text = [NSString stringWithFormat:@"%d%%", (int)lroundf(value * 100)];
    self.indicatorBarFill.frame = CGRectMake(0, 0, 44.0 * value, 6);
    self.indicatorView.accessibilityLabel = LOC(self.adjustingVolume
        ? @"GESTURE_VOLUME" : @"GESTURE_BRIGHTNESS");
    self.indicatorView.accessibilityValue = self.indicatorLabel.text;
    [self.indicatorHideTimer invalidate];
    [self.indicatorView.layer removeAllAnimations];
    self.indicatorView.alpha = 1;
}

- (void)scheduleIndicatorHide {
    [self.indicatorHideTimer invalidate];
    __weak typeof(self) weakSelf = self;
    self.indicatorHideTimer = [NSTimer scheduledTimerWithTimeInterval:0.7 repeats:NO
        block:^(__unused NSTimer *timer) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [UIView animateWithDuration:0.3 animations:^{
                strongSelf.indicatorView.alpha = 0;
            }];
        }];
}

@end
