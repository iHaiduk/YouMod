// BackgroundDownload.x — keep SABR downloads running off-screen.
//
// The download engine (SABRDownload.x) is an in-process segment loop, so a
// background NSURLSession cannot take it over: each round-trip is a signed
// POST whose body is rebuilt from the previous response. Instead, while a
// download is busy and the app is not active, hold the process alive the
// same way background audio apps do: an active Playback audio session with
// a silent looping player (mixed with other audio, so the video's own sound
// is untouched) plus a background task as a belt-and-braces grace period.
// The queue itself is persisted by DownloadQueue.x, so even if iOS kills
// the app anyway, unfinished jobs resume on the next launch.
#import "Headers.h"
#import <AVFoundation/AVFoundation.h>
#import <UserNotifications/UserNotifications.h>

static AVAudioPlayer *YMBGSilentPlayer;
static UIBackgroundTaskIdentifier YMBGTask; // set to UIBackgroundTaskInvalid in %ctor
static BOOL YMBGWasBusy;

static NSData *YMBGSilentWAV(void) {
    // 1s of 8kHz 16-bit mono silence, built in memory (no bundled asset).
    enum { sampleRate = 8000, dataSize = sampleRate * 2 };
    NSMutableData *wav = [NSMutableData dataWithCapacity:44 + dataSize];
    struct {
        char riff[4]; uint32_t size; char wave[4];
        char fmt[4]; uint32_t fmtSize; uint16_t format; uint16_t channels;
        uint32_t rate; uint32_t byteRate; uint16_t blockAlign; uint16_t bits;
        char data[4]; uint32_t dataSize;
    } header;
    memset(&header, 0, sizeof(header));
    memcpy(header.riff, "RIFF", 4); header.size = 36 + dataSize;
    memcpy(header.wave, "WAVE", 4);
    memcpy(header.fmt, "fmt ", 4); header.fmtSize = 16; header.format = 1;
    header.channels = 1; header.rate = sampleRate; header.byteRate = sampleRate * 2;
    header.blockAlign = 2; header.bits = 16;
    memcpy(header.data, "data", 4); header.dataSize = dataSize;
    [wav appendBytes:&header length:sizeof(header)];
    [wav increaseLengthBy:dataSize]; // zero-filled = silence
    return wav;
}

static void YMBGStartKeepAlive(void) {
    UIApplication *app = UIApplication.sharedApplication;
    if (YMBGTask == UIBackgroundTaskInvalid) {
        YMBGTask = [app beginBackgroundTaskWithName:@"YouModBackgroundDownload" expirationHandler:^{
            if (YMBGTask != UIBackgroundTaskInvalid) {
                [app endBackgroundTask:YMBGTask];
                YMBGTask = UIBackgroundTaskInvalid;
            }
        }];
    }
    if (!YMBGSilentPlayer) {
        YMBGSilentPlayer = [[AVAudioPlayer alloc] initWithData:YMBGSilentWAV() error:nil];
        YMBGSilentPlayer.numberOfLoops = -1;
        YMBGSilentPlayer.volume = 0.0;
    }
    if (YMBGSilentPlayer && !YMBGSilentPlayer.isPlaying) {
        AVAudioSession *session = AVAudioSession.sharedInstance;
        // Mix with the video's own audio; never interrupt it.
        [session setCategory:AVAudioSessionCategoryPlayback
                        mode:AVAudioSessionModeDefault
                     options:AVAudioSessionCategoryOptionMixWithOthers
                       error:nil];
        [session setActive:YES error:nil];
        [YMBGSilentPlayer play];
    }
}

static void YMBGStopKeepAlive(void) {
    [YMBGSilentPlayer stop];
    if (YMBGTask != UIBackgroundTaskInvalid) {
        [UIApplication.sharedApplication endBackgroundTask:YMBGTask];
        YMBGTask = UIBackgroundTaskInvalid;
    }
}

// Terminal outcome notification, called only from verified finish paths
// (queue finishJob / manual download). The old busy->idle tick notified
// "downloaded" for failures and cancels too.
void YMBackgroundDownloadFinished(BOOL success, NSString *message) {
    if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive) return;
    UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
    [center getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *settings) {
        if (settings.authorizationStatus != UNAuthorizationStatusAuthorized &&
            settings.authorizationStatus != UNAuthorizationStatusProvisional) return;
        UNMutableNotificationContent *content = [UNMutableNotificationContent new];
        content.title = success ? LOC(@"DOWNLOAD_COMPLETED") : LOC(@"DOWNLOAD_FAILED");
        if (message.length) content.body = message;
        content.sound = [UNNotificationSound defaultSound];
        UNNotificationRequest *request = [UNNotificationRequest requestWithIdentifier:[NSUUID UUID].UUIDString
                                                                              content:content
                                                                              trigger:nil];
        [center addNotificationRequest:request withCompletionHandler:nil];
    }];
}

static void YMBGTick(void) {
    BOOL busy = YMDownloadIsBusy() || YMDownloadQueueCount() > 0;
    BOOL active = UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
    if (IS_ENABLED(BackgroundDownload) && busy && !active) {
        YMBGStartKeepAlive();
    } else {
        YMBGStopKeepAlive();
    }
    YMBGWasBusy = busy;
}

%ctor {
    YMBGTask = UIBackgroundTaskInvalid;
    [[NSUserDefaults standardUserDefaults] registerDefaults:@{ BackgroundDownload: @YES }];
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *timer) {
            YMBGTick();
        }];
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil
                             queue:NSOperationQueue.mainQueue
                        usingBlock:^(__unused NSNotification *note) { YMBGTick(); }];
        [center addObserverForName:UIApplicationDidBecomeActiveNotification object:nil
                             queue:NSOperationQueue.mainQueue
                        usingBlock:^(__unused NSNotification *note) { YMBGTick(); }];
    });
}
