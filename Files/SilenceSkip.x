#import "Headers.h"
#import "Headers/MLAVPlayer.h"
#import "Headers/MLStreamingData.h"
#import <AudioToolbox/AudioToolbox.h>
#import <MediaToolbox/MTAudioProcessingTap.h>
#include <dlfcn.h>
#include <mach/mach_time.h>
#include <stdatomic.h>
#include <string.h>

// Silence skip + volume normalization.
//
// Entry points found in this codebase (2026-12-26):
//  - Speed: -[YTPlayerViewController setPlaybackRate:] (auto-speed / hold-to-
//    speed in Player.x use it; works on both player stacks). Current rate is
//    readable from the overlay's currentPlaybackRate.
//  - Player volume: -[YTSingleVideoController volume/setVolume:] (SleepTimer.x
//    fades with it). Not used here: range is presumably 0..1, so it cannot
//    boost quiet audio, and coarse setVolume: steps would zipper.
//  - Raw audio: only on the MLAVPlayer stack. MLAVPlayer.assetPlayer
//    (MLAVAssetPlayer) exposes an AVPlayerItem, so an MTAudioProcessingTap on
//    the item's audio mix can meter RMS and apply gain per-sample. The
//    default HAM/DASH stack has no AVPlayerItem and no known meter/tap in
//    this codebase, so there is nothing honest to hook there.
//  - The app also has built-in DRC ("stable volume", setAudioDRCEnabled: in
//    Player.x). This normalization is slower and wider-range; running both
//    stacks their effects.
//
// Because metering needs the AVPlayer stack, enabling either toggle routes
// playback to MLAVPlayer/HLS the same way FixPlaybackIssues.x does (report
// no supported DASH while HLS exists). Tradeoff: HLS quality ladder instead
// of DASH (typically capped lower, no HDR). MLStreamingData itself has no
// Shorts/watch/live context, so routing is skipped only when the currently
// presented player is known to be Shorts/live (where the feature is
// suspended anyway); with no known context it still routes, so watch
// playback is not broken -- the first Short/live stream selected before the
// current player updates can therefore still land on HLS. Removing the
// MLStreamingData hook below keeps the feature working only when playback is
// already on MLAVPlayer (e.g. FixPlaybackIssues enabled). Routing is decided
// at stream selection, so toggling mid-video takes effect on the next video.
//
// Smoothness rules (the user's main concern is audible jumps):
//  - Rate multiplier slews in the log domain, rate-limited both ways.
//  - Gain is applied per-sample inside the tap with its own slew cap, so no
//    control-loop step can click or jump; the control loop itself moves
//    gain at <=3 dB/s down / <=1 dB/s up with a deadband.
//  - Gain never reacts to silence (gated loudness), so pauses don't pump.
//  - Toggling off restores the user's rate in one step (as requested) and
//    returns gain to 0 dB at a fast but click-free 40 dB/s slew (~0.15 s
//    for 6 dB) instead of a hard step.

static NSString *const YMSkipSilenceKey = @"YouModSkipSilence";
static NSString *const YMVolumeNormalizationKey = @"YouModVolumeNormalization";

extern BOOL isLivePlayback(YTPlayerViewController *player); // OverlayButtons.x

#pragma mark - Tunables

static const NSTimeInterval kTickInterval = 0.05;          // control loop, 20 Hz
static const float kMaxSilenceMultiplier = 2.5f;           // silence speed-up cap (x base rate)
static const float kMaxEffectiveRate = 4.0f;               // absolute rate cap (never below base)
static const NSTimeInterval kMinSilenceDuration = 0.70;    // continuous quiet before speeding up
static const double kMultiplierUpLogRate = 0.65;           // ln(mult)/s up   (~1.4 s to 2.5x)
static const double kMultiplierDownLogRate = 2.3;          // ln(mult)/s down (~0.4 s back to 1x)
static const float kSilenceEnterDefaultDb = -48.0f;        // RMS dBFS, before loudness is known
static const float kSilenceHysteresisDb = 9.0f;            // exit threshold above enter
static const float kTargetLoudnessDb = -20.0f;             // gated RMS target, dBFS
static const float kGainMinDb = -7.0f;
static const float kGainMaxDb = 6.0f;
static const float kGainDeadbandDb = 0.75f;
static const float kGainSlewDownDbPerSec = 3.0f;           // attenuating (loud content)
static const float kGainSlewUpDbPerSec = 1.0f;             // boosting (quiet content)
static const float kTapGainSlewDbPerSec = 10.0f;           // hard per-sample cap in the tap
static const float kTapGainRestoreSlewDbPerSec = 40.0f;    // toggle-off return to 0 dB

#pragma mark - Tap shared state (render thread <-> control loop)

// Per-tap (i.e. per-item) state, never global: a new item's tap can be
// prepared before the old item's tap is unprepared, and with globals the old
// unprepare would kill the new tap's metering (and the old tap's energy
// would pollute the new item's RMS). Each tap owns one reference (released
// in finalize) and the controller owns another for the attached tap, so the
// struct outlives whichever side lets go first.
// Energy is accumulated since the last control tick; the control loop
// exchanges it to zero and gets a true RMS over the tick interval.
typedef struct {
    _Atomic uint64_t energyFixed; // sum of squares * 1e6 (no atomic_fetch_add for double in C11)
    _Atomic uint64_t frames;      // sample-frames (all channels counted in energy)
    _Atomic uint64_t lastBufferMach;
    _Atomic float targetGainDb;
    _Atomic float slewDbPerSec;
    _Atomic int formatOK;
    _Atomic int refCount;
} YMTapShared;

static YMTapShared *YMTapSharedCreate(float targetGainDb, float slewDbPerSec) {
    YMTapShared *shared = calloc(1, sizeof(YMTapShared));
    if (!shared) return NULL;
    atomic_init(&shared->energyFixed, 0);
    atomic_init(&shared->frames, 0);
    atomic_init(&shared->lastBufferMach, 0);
    atomic_init(&shared->targetGainDb, targetGainDb);
    atomic_init(&shared->slewDbPerSec, slewDbPerSec);
    atomic_init(&shared->formatOK, 0);
    atomic_init(&shared->refCount, 2); // tap's ref + controller's ref
    return shared;
}

static void YMTapSharedRelease(YMTapShared *shared) {
    if (shared && atomic_fetch_sub(&shared->refCount, 1) == 1) free(shared);
}

typedef struct {
    YMTapShared *shared;
    float currentGainDb;
    double sampleRate;
    uint32_t channels;
    uint32_t bitsPerChannel;
    BOOL isFloat;
    BOOL nonInterleaved;
    BOOL formatOK;
} YMTapStorage;

static double YMMachSeconds(uint64_t mach) {
    static mach_timebase_info_data_t timebase;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ mach_timebase_info(&timebase); });
    return (double)mach * (double)timebase.numer / (double)timebase.denom / 1e9;
}

static void YMTapInit(MTAudioProcessingTapRef tap, void *clientInfo, void **tapStorageOut) {
    (void)tap;
    YMTapStorage *storage = calloc(1, sizeof(YMTapStorage));
    if (storage) {
        storage->shared = (YMTapShared *)clientInfo;
        if (storage->shared) storage->currentGainDb = atomic_load(&storage->shared->targetGainDb);
    }
    *tapStorageOut = storage;
}

static void YMTapFinalize(MTAudioProcessingTapRef tap) {
    YMTapStorage *storage = MTAudioProcessingTapGetStorage(tap);
    if (storage) YMTapSharedRelease(storage->shared); // tap's ref
    free(storage);
}

static void YMTapPrepare(MTAudioProcessingTapRef tap, CMItemCount maxFrames,
                         const AudioStreamBasicDescription *format) {
    (void)maxFrames;
    YMTapStorage *storage = MTAudioProcessingTapGetStorage(tap);
    if (!storage || !format) return;
    storage->sampleRate = format->mSampleRate > 0 ? format->mSampleRate : 48000;
    storage->channels = format->mChannelsPerFrame;
    storage->bitsPerChannel = format->mBitsPerChannel;
    storage->isFloat = (format->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
    storage->nonInterleaved = (format->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    // Only formats we can meter and scale exactly; anything else passes
    // through untouched and the control loop treats metering as absent.
    storage->formatOK = format->mFormatID == kAudioFormatLinearPCM && storage->channels > 0 &&
        ((storage->isFloat && storage->bitsPerChannel == 32) ||
         (!storage->isFloat && storage->bitsPerChannel == 16));
    if (storage->shared) atomic_store(&storage->shared->formatOK, storage->formatOK ? 1 : 0);
}

static void YMTapUnprepare(MTAudioProcessingTapRef tap) {
    // Only this tap's state: unpreparing a replaced item must not kill
    // metering on the item that replaced it.
    YMTapStorage *storage = MTAudioProcessingTapGetStorage(tap);
    if (storage && storage->shared) atomic_store(&storage->shared->formatOK, 0);
}

// Render thread: no locks, no allocation, no ObjC. Meters pre-gain RMS and
// applies the normalization gain with a per-frame slew cap, so the gain the
// listener hears can never step. Soft-clips only when boosting (attenuation
// cannot clip; unity gain leaves samples bit-identical).
static void YMTapProcess(MTAudioProcessingTapRef tap, CMItemCount numberFrames,
                         MTAudioProcessingTapFlags flags, AudioBufferList *bufferListInOut,
                         CMItemCount *numberFramesOut, MTAudioProcessingTapFlags *flagsOut) {
    *numberFramesOut = numberFrames;
    *flagsOut = flags;
    YMTapStorage *storage = MTAudioProcessingTapGetStorage(tap);
    if (!storage || !storage->shared || !storage->formatOK || numberFrames <= 0) return;

    const float targetDb = atomic_load(&storage->shared->targetGainDb);
    const float slewDbPerSec = atomic_load(&storage->shared->slewDbPerSec);
    const float maxStepDb = (float)(slewDbPerSec / storage->sampleRate);
    // One-pole toward the target (tau ~120 ms) inside the slew cap: the
    // pole makes the approach ease out, the cap bounds the worst case.
    const float poleCoef = (float)(1.0 - exp(-1.0 / (0.120 * storage->sampleRate)));

    double energy = 0.0;
    uint64_t sampleCount = 0;
    uint32_t channels = storage->channels;
    if (storage->nonInterleaved && channels > bufferListInOut->mNumberBuffers) {
        channels = bufferListInOut->mNumberBuffers;
    }

    for (CMItemCount frame = 0; frame < numberFrames; frame++) {
        float deltaDb = (targetDb - storage->currentGainDb) * poleCoef;
        if (deltaDb > maxStepDb) deltaDb = maxStepDb;
        else if (deltaDb < -maxStepDb) deltaDb = -maxStepDb;
        storage->currentGainDb += deltaDb;
        const BOOL unity = fabsf(storage->currentGainDb) < 0.001f;
        const float gain = unity ? 1.0f : powf(10.0f, storage->currentGainDb / 20.0f);
        const BOOL boost = gain > 1.0f;

        for (uint32_t ch = 0; ch < channels; ch++) {
            AudioBuffer *buffer = &bufferListInOut->mBuffers[storage->nonInterleaved ? ch : 0];
            const CMItemCount index = storage->nonInterleaved ? frame : frame * channels + ch;
            float sample;
            if (storage->isFloat) {
                float *samples = (float *)buffer->mData;
                if (!samples || (uint64_t)(index + 1) * sizeof(float) > buffer->mDataByteSize) continue;
                sample = samples[index];
                energy += (double)sample * sample;
                sampleCount++;
                if (unity) continue;
                float out = sample * gain;
                if (boost && fabsf(out) > 0.85f) {
                    float sign = out > 0 ? 1.0f : -1.0f;
                    out = sign * (0.85f + 0.15f * tanhf((fabsf(out) - 0.85f) / 0.15f));
                }
                samples[index] = out;
            } else {
                int16_t *samples = (int16_t *)buffer->mData;
                if (!samples || (uint64_t)(index + 1) * sizeof(int16_t) > buffer->mDataByteSize) continue;
                sample = samples[index] / 32768.0f;
                energy += (double)sample * sample;
                sampleCount++;
                if (unity) continue;
                float out = sample * gain;
                if (boost && fabsf(out) > 0.85f) {
                    float sign = out > 0 ? 1.0f : -1.0f;
                    out = sign * (0.85f + 0.15f * tanhf((fabsf(out) - 0.85f) / 0.15f));
                }
                if (out > 1.0f) out = 1.0f;
                else if (out < -1.0f) out = -1.0f;
                samples[index] = (int16_t)lrintf(out * 32767.0f);
            }
        }
    }

    if (sampleCount > 0) {
        atomic_fetch_add(&storage->shared->energyFixed, (uint64_t)(energy * 1e6));
        atomic_fetch_add(&storage->shared->frames, sampleCount);
        atomic_store(&storage->shared->lastBufferMach, mach_absolute_time());
    }
}

// MediaToolbox is not in the Makefile framework list (and the Makefile is
// not ours to edit), so resolve the two tap functions at runtime. The
// framework is already loaded in-process via AVFoundation.
typedef OSStatus (*YMTapCreateFn)(CFAllocatorRef, const MTAudioProcessingTapCallbacks *,
                                  MTAudioProcessingTapCreationFlags, MTAudioProcessingTapRef *);
static YMTapCreateFn YMResolveTapCreate(void) {
    static YMTapCreateFn fn = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *handle = dlopen("/System/Library/Frameworks/MediaToolbox.framework/MediaToolbox", RTLD_NOW);
        if (!handle) handle = RTLD_DEFAULT;
        fn = (YMTapCreateFn)dlsym(handle, "MTAudioProcessingTapCreate");
        // GetStorage is called directly in the callbacks; verify it resolves
        // too, otherwise creating a tap would crash in the render thread.
        if (fn && !dlsym(handle, "MTAudioProcessingTapGetStorage")) fn = NULL;
    });
    return fn;
}

// On success *sharedOut holds the controller's ref to the tap's state
// (release with YMTapSharedRelease); the tap holds the other ref.
static MTAudioProcessingTapRef YMCreateTap(float targetGainDb, float slewDbPerSec,
                                           YMTapShared **sharedOut) {
    *sharedOut = NULL;
    YMTapCreateFn create = YMResolveTapCreate();
    if (!create) return NULL;
    YMTapShared *shared = YMTapSharedCreate(targetGainDb, slewDbPerSec);
    if (!shared) return NULL;
    MTAudioProcessingTapCallbacks callbacks = {
        .version = kMTAudioProcessingTapCallbacksVersion_0,
        .clientInfo = shared,
        .init = YMTapInit,
        .finalize = YMTapFinalize,
        .prepare = YMTapPrepare,
        .unprepare = YMTapUnprepare,
        .process = YMTapProcess,
    };
    MTAudioProcessingTapRef tap = NULL;
    // PreEffects: meter the source level; our gain then still passes through
    // the mix/app volume like normal audio.
    OSStatus status = create(kCFAllocatorDefault, &callbacks,
                             kMTAudioProcessingTapCreationFlag_PreEffects, &tap);
    if (status != noErr || !tap) {
        YMTapSharedRelease(shared); // controller's ref
        YMTapSharedRelease(shared); // tap's ref (finalize never runs)
        return NULL;
    }
    *sharedOut = shared;
    return tap;
}

#pragma mark - Controller

typedef NS_ENUM(NSInteger, YMSilenceState) {
    YMSilenceStateNormal = 0,
    YMSilenceStatePending,   // quiet, waiting out kMinSilenceDuration
    YMSilenceStateSpeeding,
};

@interface YMSilenceSkipController : NSObject
+ (instancetype)shared;
- (void)start;
- (void)noteExternalRate:(float)rate;
- (void)noteMLAVPlayer:(MLAVPlayer *)player;
@end

@implementation YMSilenceSkipController {
    NSTimer *_timer;
    NSHashTable<MLAVPlayer *> *_avPlayers;          // weak
    NSHashTable<AVPlayerItem *> *_refusedItems;     // weak: attach impossible / app fights us
    __weak AVPlayerItem *_attachedItem;
    AVMutableAudioMix *_ourMix;
    AVAudioMix *_originalMix;
    YMTapShared *_tapShared;                        // controller ref, attached tap only
    NSTimeInterval _lastAttachAttempt;
    NSInteger _reattachCount;
    NSTimeInterval _reattachWindowStart;

    __weak YTPlayerViewController *_player;
    NSString *_videoID;
    NSTimeInterval _videoChangedAt;
    BOOL _wasPlayingAd;
    NSTimeInterval _pendingRateRestoreAt;           // 0 = none
    __weak YTPlayerViewController *_pendingRestorePlayer;
    NSTimeInterval _restoreSlewUntil;               // fast gain return after toggle-off

    float _baseRate;                                // user's rate, respected as the base
    float _lastAppliedRate;
    __weak YTPlayerViewController *_spedPlayer;     // player our sped rate is live on
    BOOL _applyingRate;
    // External rate change while our multiplier inflates the rate (hold-to-
    // speed, menu pick): we yield instead of adopting it as the base, so the
    // sped rate can never ratchet the base up. Cleared when the rate returns
    // to the base (hold released) or, for non-hold changes, once it settles.
    BOOL _externalOverride;
    float _externalOverrideRate;
    NSTimeInterval _externalOverrideSince;
    BOOL _overrideSuspectedHold;
    double _multiplier;                             // 1.0 .. kMaxSilenceMultiplier
    YMSilenceState _silenceState;
    NSTimeInterval _silencePendingSince;

    float _levelFastDb;                             // fast attack, for silence exit
    float _levelSlowDb;                             // smoothed, for silence enter
    BOOL _levelValid;
    double _loudnessPower;                          // gated long-term mean square
    BOOL _loudnessValid;
    float _gainDb;

    NSTimeInterval _lastTickAt;
    double _lastMediaTime;
    BOOL _wasSkipEnabled;
    BOOL _wasNormEnabled;
    BOOL _dirty;                                    // state needs cleanup when toggles go off
}

+ (instancetype)shared {
    static YMSilenceSkipController *shared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ shared = [[self alloc] init]; });
    return shared;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _avPlayers = [NSHashTable weakObjectsHashTable];
        _refusedItems = [NSHashTable weakObjectsHashTable];
        _baseRate = 1.0f;
        _lastAppliedRate = 1.0f;
        _multiplier = 1.0;
        _levelFastDb = -120.0f;
        _levelSlowDb = -120.0f;
    }
    return self;
}

- (void)start {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_timer) return;
        self->_timer = [NSTimer scheduledTimerWithTimeInterval:kTickInterval
                                                         target:self
                                                       selector:@selector(tick)
                                                       userInfo:nil
                                                        repeats:YES];
        self->_timer.tolerance = 0.01;
    });
}

- (void)noteMLAVPlayer:(MLAVPlayer *)player {
    if (player) [_avPlayers addObject:player];
}

- (BOOL)ourRateOutstanding {
    // Our sped rate is still the live rate (not yet restored), even if the
    // multiplier has since decayed in a suspended context without applying.
    return _lastAppliedRate > _baseRate + 0.03f;
}

- (void)setTapTargetGainDb:(float)gainDb {
    if (_tapShared) atomic_store(&_tapShared->targetGainDb, gainDb);
}

- (void)setTapSlewDbPerSec:(float)slewDbPerSec {
    if (_tapShared) atomic_store(&_tapShared->slewDbPerSec, slewDbPerSec);
}

// Hold-to-speed (Player.x) saves the overlay's current rate into
// GlobalSavedNormalRate when the hold begins and restores it on release.
// While we are speeding, that "current rate" is our multiplied rate, so the
// saved normal gets polluted and every later restore ratchets up. The hold
// writes it just before calling setPlaybackRate:, so repair it here --
// before the release can read it back. Returns YES if it was polluted
// (which also identifies the incoming change as a hold).
- (BOOL)repairPollutedSavedNormalRate {
    if (_multiplier <= 1.01 && ![self ourRateOutstanding]) return NO;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    float saved = [defaults floatForKey:GlobalSavedNormalRate];
    if (saved <= _baseRate + 0.03f) return NO;
    if (fabsf(saved - _lastAppliedRate) > 0.06f &&
        fabsf(saved - [self effectiveRate]) > 0.06f) return NO;
    [defaults setFloat:_baseRate forKey:GlobalSavedNormalRate];
    return YES;
}

// The configured hold-to-speed rate arriving while we speed is most
// plausibly a hold even when the saved-normal repair did not fire (e.g.
// base already at the rate cap, so the saved normal was not polluted).
// A menu pick to exactly this rate pauses silence-skip until the next
// rate change instead of being adopted -- no ratchet either way.
- (BOOL)isLikelyHoldRate:(float)rate {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if (![defaults boolForKey:HoldToSpeedEnabled]) return NO;
    return fabsf(rate - (float)[YouModPlaybackSpeed configuredHoldToSpeedRate]) < 0.03f;
}

// Called from the setPlaybackRate: hook for changes we did not make
// (user menu pick, auto-speed, hold-to-speed). An echo of our own applied
// rate is ignored, and a change arriving while our multiplier inflates the
// rate is never adopted as the base directly -- that is how hold-to-speed
// used to ratchet the base up to the sped rate. Instead we yield (stop
// applying our rate) until the rate returns to the base (hold released) or
// a non-hold change settles and is adopted in tick.
- (void)noteExternalRate:(float)rate {
    if (_applyingRate || rate < 0.05f) return;
    BOOL repaired = [self repairPollutedSavedNormalRate];
    @try { if (_player.isPlayingAd) return; } @catch (...) {} // ad rate is not the user's
    BOOL speeding = _multiplier > 1.01 || [self ourRateOutstanding];
    if (speeding && fabsf(rate - _lastAppliedRate) < 0.03f) return; // echo of our rate

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if (_externalOverride) {
        if (fabsf(rate - _baseRate) < 0.03f) {
            _externalOverride = NO; // hold released back to the true base
            _lastAppliedRate = _baseRate;
            return;
        }
        if (fabsf(rate - _externalOverrideRate) < 0.03f) {
            // Same rate re-asserted: a hold released with the speed lock
            // toggled on keeps the hold rate as the user's rate.
            if (_overrideSuspectedHold && [defaults boolForKey:GlobalSpeedLocked]) {
                _baseRate = rate;
                _externalOverride = NO;
                _lastAppliedRate = rate;
            }
            return;
        }
        // A different rate supersedes the override (menu pick after a hold,
        // unlock restoring the saved normal, ...). It is no longer the
        // hold's rate, so let it settle and be adopted in tick.
        _externalOverrideRate = rate;
        _externalOverrideSince = [NSDate timeIntervalSinceReferenceDate];
        _overrideSuspectedHold = repaired || [self isLikelyHoldRate:rate];
        _lastAppliedRate = rate;
        return;
    }

    if (speeding) {
        _externalOverride = YES;
        _externalOverrideRate = rate;
        _externalOverrideSince = [NSDate timeIntervalSinceReferenceDate];
        // A polluted saved normal, a speed lock already on, or the
        // configured hold rate means this is hold-to-speed: temporary,
        // never adopt it as the base.
        _overrideSuspectedHold = repaired || [defaults boolForKey:GlobalSpeedLocked] ||
            [self isLikelyHoldRate:rate];
        _multiplier = 1.0;
        _silenceState = YMSilenceStateNormal;
        _pendingRateRestoreAt = 0; // external rate supersedes our restore
        _pendingRestorePlayer = nil;
        _lastAppliedRate = rate;
        return;
    }
    _baseRate = rate;
}

#pragma mark Tap attach/detach

- (MLAVPlayer *)avPlayerForVideoID:(NSString *)videoID {
    // Exact video-ID match only. A player whose videoId is not (yet) known
    // may be an inline feed preview; tapping it would meter/gain the wrong
    // audio. Without a video ID we do not attach at all.
    if (!videoID) return nil;
    MLAVPlayer *fallback = nil;
    for (MLAVPlayer *player in _avPlayers.allObjects) {
        NSString *candidateID = nil;
        @try { candidateID = player.video.videoDetails.videoId; } @catch (...) {}
        if (!candidateID || ![candidateID isEqualToString:videoID]) continue;
        if (player.active) return player;
        if (!fallback) fallback = player; // same video, inactive (paused/background)
    }
    return fallback;
}

- (void)detachTap {
    AVPlayerItem *item = _attachedItem;
    if (item && _ourMix && item.audioMix == _ourMix) {
        item.audioMix = _originalMix; // may be nil: back to app default
    }
    _attachedItem = nil;
    _ourMix = nil;
    _originalMix = nil;
    YMTapSharedRelease(_tapShared); // controller's ref; tap keeps its own
    _tapShared = NULL;
    _reattachCount = 0;
}

// Builds a mix = existing mix (volumes preserved) + our tap on audio tracks.
// Returns nil when attaching would lose app state we cannot reproduce
// (unknown track params, an app tap already present) or tracks are not
// loaded yet; the caller distinguishes via `refuse`. On success *sharedOut
// holds the controller's ref to the new tap's per-item state.
- (AVMutableAudioMix *)mixWithTapForItem:(AVPlayerItem *)item
                                  refuse:(BOOL *)refuse
                               sharedOut:(YMTapShared **)sharedOut
                                     now:(NSTimeInterval)now {
    *refuse = NO;
    *sharedOut = NULL;
    NSMutableDictionary<NSNumber *, AVAssetTrack *> *audioTracks = [NSMutableDictionary dictionary];
    @try {
        for (AVAssetTrack *track in [item.asset tracksWithMediaType:AVMediaTypeAudio]) {
            audioTracks[@(track.trackID)] = track;
        }
        for (AVPlayerItemTrack *itemTrack in item.tracks) {
            AVAssetTrack *track = itemTrack.assetTrack;
            if (track && [track.mediaType isEqualToString:AVMediaTypeAudio]) {
                audioTracks[@(track.trackID)] = track;
            }
        }
    } @catch (...) {}

    AVAudioMix *existing = item.audioMix;
    NSMutableArray<AVMutableAudioMixInputParameters *> *params = [NSMutableArray array];
    if (existing.inputParameters.count > 0) {
        for (AVAudioMixInputParameters *param in existing.inputParameters) {
            // Never replace an app tap (e.g. DRC) with ours.
            id existingTap = nil;
            @try { existingTap = [param valueForKey:@"audioTapProcessor"]; } @catch (...) {}
            if (existingTap && existingTap != [NSNull null]) { *refuse = YES; return nil; }
            AVMutableAudioMixInputParameters *copy = nil;
            AVAssetTrack *track = audioTracks[@(param.trackID)];
            if (track) {
                copy = [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:track];
                float baseVolume = 1.0f;
                @try { baseVolume = [[param valueForKey:@"volume"] floatValue]; } @catch (...) {}
                [copy setVolume:baseVolume atTime:kCMTimeZero]; // ramps, if any, are not introspectable
            } else if ([param respondsToSelector:@selector(mutableCopy)]) {
                @try { copy = [param mutableCopy]; } @catch (...) {}
                if (copy && ![copy isKindOfClass:[AVMutableAudioMixInputParameters class]]) copy = nil;
            }
            if (!copy) { *refuse = YES; return nil; } // cannot reproduce: leave app mix alone
            [params addObject:copy];
        }
    } else {
        if (audioTracks.count == 0) return nil; // tracks not loaded yet (HLS); retry later
        for (AVAssetTrack *track in audioTracks.allValues) {
            [params addObject:[AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:track]];
        }
    }

    float slew = now < _restoreSlewUntil ? kTapGainRestoreSlewDbPerSec : kTapGainSlewDbPerSec;
    MTAudioProcessingTapRef tap = YMCreateTap(_gainDb, slew, sharedOut);
    if (!tap) { *refuse = YES; return nil; }
    for (AVMutableAudioMixInputParameters *param in params) {
        // audioMix only carries audio params; tap every param we kept so a
        // variant switch cannot land on an untapped rendition.
        [param setAudioTapProcessor:tap];
    }
    CFRelease(tap); // params retain it

    AVMutableAudioMix *mix = [AVMutableAudioMix audioMix];
    mix.inputParameters = params;
    return mix;
}

- (void)ensureTapForVideoID:(NSString *)videoID now:(NSTimeInterval)now {
    MLAVPlayer *avPlayer = [self avPlayerForVideoID:videoID];
    AVPlayerItem *item = nil;
    @try { item = avPlayer.assetPlayer.playerItem; } @catch (...) {}
    if (!item) {
        if (_attachedItem) [self detachTap];
        return;
    }
    if (_attachedItem == item && item.audioMix == _ourMix) return;
    if ([_refusedItems containsObject:item]) return;
    if (now - _lastAttachAttempt < 0.75) return; // throttle retries / re-asserts
    _lastAttachAttempt = now;

    if (_attachedItem == item && _ourMix && item.audioMix != _ourMix) {
        // App replaced the mix under us. Re-assert a few times, then give
        // up on this item rather than fight the app in a loop.
        if (now - _reattachWindowStart > 10.0) { _reattachWindowStart = now; _reattachCount = 0; }
        if (++_reattachCount > 5) {
            [_refusedItems addObject:item];
            [self detachTap]; // app mix is live, so this only drops our state
            return;
        }
    } else if (_attachedItem && _attachedItem != item) {
        [self detachTap];
    }

    BOOL refuse = NO;
    YMTapShared *shared = NULL;
    AVMutableAudioMix *mix = [self mixWithTapForItem:item refuse:&refuse sharedOut:&shared now:now];
    if (!mix) {
        if (refuse) [_refusedItems addObject:item];
        return;
    }
    _originalMix = item.audioMix;
    _ourMix = mix;
    _attachedItem = item;
    YMTapSharedRelease(_tapShared); // replaced tap (re-assert) keeps its own ref
    _tapShared = shared;
    item.audioMix = mix;
    // Ask the asset to load tracks so a later variant/track change can be
    // re-tapped; harmless if already loaded.
    [item.asset loadValuesAsynchronouslyForKeys:@[@"tracks"] completionHandler:^{}];
}

#pragma mark Rate

- (void)applyRate:(float)rate toPlayer:(YTPlayerViewController *)player {
    if (!player) return;
    if (rate > _baseRate + 0.03f) _spedPlayer = player;
    else _spedPlayer = nil;
    if (fabsf(rate - _lastAppliedRate) < 0.004f) return;
    _applyingRate = YES;
    @try { [player setPlaybackRate:rate]; } @catch (...) {}
    _applyingRate = NO;
    _lastAppliedRate = rate;
}

// Unconditionally put the user's base rate back on `player` (the pending /
// suspended restore paths, where _lastAppliedRate may already read as the
// base while the live rate is still our sped one).
- (void)forceRestoreBaseRateToPlayer:(YTPlayerViewController *)player {
    if (!player) return;
    _multiplier = 1.0;
    BOOL isAd = NO;
    @try { isAd = player.isPlayingAd; } @catch (...) {}
    if (isAd) {
        // Never change an ad's rate; restore the tick the ad ends instead.
        _pendingRateRestoreAt = [NSDate timeIntervalSinceReferenceDate];
        _pendingRestorePlayer = player;
        return;
    }
    _silenceState = YMSilenceStateNormal;
    _lastAppliedRate = -1.0f; // force the apply below
    [self applyRate:_baseRate toPlayer:player];
}

- (float)effectiveRate {
    float cap = fmaxf(kMaxEffectiveRate, _baseRate);
    return fmaxf(_baseRate, fminf(_baseRate * (float)_multiplier, cap));
}

- (void)resetForVideoChange:(YTPlayerViewController *)player now:(NSTimeInterval)now {
    // Not just the multiplier: it decays to 1 in suspended contexts (Shorts,
    // ad) without the live rate being restored, so an outstanding sped rate
    // or an unexecuted pending restore also counts. Otherwise the restore
    // is lost here and the base gets seeded from the sped overlay rate.
    BOOL wasSpeeding = _multiplier > 1.01 || [self ourRateOutstanding] ||
        _pendingRateRestoreAt > 0;
    _multiplier = 1.0;
    _silenceState = YMSilenceStateNormal;
    _externalOverride = NO;
    _levelValid = NO;
    _loudnessValid = NO;
    _gainDb = 0.0f; // tap slew makes this a fade, not a step
    [self setTapTargetGainDb:0.0f];
    [self detachTap];
    // The app normally reapplies the user's rate for the new video; if we
    // had sped the previous one up, re-assert the base shortly after in
    // case it did not (delay lets auto-speed set the new base first). The
    // pending restore survives further resets until it actually executes.
    _pendingRateRestoreAt = wasSpeeding ? now + 0.3 : 0;
    _pendingRestorePlayer = wasSpeeding ? player : nil;
    if (!wasSpeeding) {
        // Seed the base from the overlay so enabling mid-video at 1.5x does
        // not first drag the rate down to the 1.0 default. Never from a
        // Shorts/ad player: its rate is not the watch base.
        BOOL seedable = YES;
        @try { seedable = !player.isPlayingAd; } @catch (...) {}
        UIViewController *parent = player.parentViewController;
        Class shortsClass = %c(YTShortsPlayerViewController);
        Class reelClass = %c(YTReelContainerViewController);
        if ((shortsClass && [parent isKindOfClass:shortsClass]) ||
            (reelClass && [parent isKindOfClass:reelClass])) seedable = NO;
        id overlay = nil;
        @try { overlay = player.activeVideoPlayerOverlay; } @catch (...) {}
        if (seedable && [overlay respondsToSelector:@selector(currentPlaybackRate)]) {
            float overlayRate = [(YTMainAppVideoPlayerOverlayViewController *)overlay currentPlaybackRate];
            if (overlayRate > 0.05f) _baseRate = overlayRate;
        }
    }
    _lastAppliedRate = _baseRate;
    _lastMediaTime = -1;
    _player = player;
    _videoChangedAt = now;
}

#pragma mark Tick

- (void)tick {
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    NSTimeInterval dtRaw = _lastTickAt > 0 ? now - _lastTickAt : kTickInterval;
    NSTimeInterval dt = fmin(dtRaw, 0.25); // poles/ramps use capped dt; seek check uses raw
    _lastTickAt = now;

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    BOOL skipEnabled = [defaults boolForKey:YMSkipSilenceKey];
    BOOL normEnabled = [defaults boolForKey:YMVolumeNormalizationKey];

    // Fall back to the last known player: in PiP/background the VC may have
    // disappeared while playback (the podcast case) continues.
    YTPlayerViewController *player = YouModCurrentPlayerViewController ?: _player;

    if (!skipEnabled && !normEnabled) {
        if (_dirty) {
            // Instant return of the user's rate; gain fades back in ~0.15 s.
            // Restore the player our sped rate is actually live on, which
            // may not be the currently presented one (Shorts/ad in between).
            _multiplier = 1.0;
            _silenceState = YMSilenceStateNormal;
            _gainDb = 0.0f;
            [self setTapTargetGainDb:0.0f];
            [self setTapSlewDbPerSec:kTapGainRestoreSlewDbPerSec];
            YTPlayerViewController *target = _spedPlayer ?: _pendingRestorePlayer ?:
                (player == _player ? player : nil);
            if (!_externalOverride && target && !target.isPlayingAd) {
                [self forceRestoreBaseRateToPlayer:target];
            }
            _pendingRateRestoreAt = 0;
            _pendingRestorePlayer = nil;
            [self detachTap];
            _dirty = NO;
        }
        _wasSkipEnabled = NO;
        _wasNormEnabled = NO;
        return;
    }
    _dirty = YES;
    [self setTapSlewDbPerSec:
        now < _restoreSlewUntil ? kTapGainRestoreSlewDbPerSec : kTapGainSlewDbPerSec];

    // Toggling one feature off mid-flight: undo only its half, instantly.
    if (_wasSkipEnabled && !skipEnabled &&
        (_multiplier > 1.0 || [self ourRateOutstanding])) {
        _multiplier = 1.0;
        _silenceState = YMSilenceStateNormal;
        YTPlayerViewController *target = _spedPlayer ?: _pendingRestorePlayer ?:
            (player == _player ? player : nil);
        if (!_externalOverride && target && !target.isPlayingAd) {
            [self forceRestoreBaseRateToPlayer:target];
        }
    }
    if (_wasNormEnabled && !normEnabled && _gainDb != 0.0f) {
        _gainDb = 0.0f;
        [self setTapTargetGainDb:0.0f];
        _restoreSlewUntil = now + 0.5;
    }
    _wasSkipEnabled = skipEnabled;
    _wasNormEnabled = normEnabled;

    if (!player) return;

    NSString *videoID = nil;
    @try { videoID = player.currentVideoID; } @catch (...) {}
    if (player != _player || (videoID && _videoID && ![videoID isEqualToString:_videoID])) {
        [self resetForVideoChange:player now:now];
    }
    if (videoID) _videoID = videoID;

    BOOL isAd = NO;
    @try { isAd = player.isPlayingAd; } @catch (...) {}
    if (_wasPlayingAd && !isAd && !_externalOverride) {
        // Ad may have left its own (or our sped) rate behind; restore now.
        _pendingRateRestoreAt = now;
        _pendingRestorePlayer = player;
    }
    _wasPlayingAd = isAd;

    double mediaTime = 0;
    @try { mediaTime = player.currentVideoMediaTime; } @catch (...) {}
    double mediaDelta = _lastMediaTime >= 0 ? mediaTime - _lastMediaTime : 0;
    BOOL seeked = _lastMediaTime >= 0 &&
        (fabs(mediaDelta - dtRaw * _lastAppliedRate) > 0.75 || mediaDelta < -0.75);
    _lastMediaTime = mediaTime;

    NSInteger playerState = -1;
    @try { playerState = player.playerState; } @catch (...) {}
    BOOL playing = playerState == 3 || mediaDelta > 0.01; // 3 = playing (Player.x tap handler)

    BOOL isShorts = NO;
    UIViewController *parent = player.parentViewController;
    Class shortsClass = %c(YTShortsPlayerViewController);
    Class reelClass = %c(YTReelContainerViewController);
    if ((shortsClass && [parent isKindOfClass:shortsClass]) ||
        (reelClass && [parent isKindOfClass:reelClass])) isShorts = YES;

    BOOL muted = NO;
    @try { muted = player.activeVideo.isMuted; } @catch (...) {}
    BOOL live = NO;
    @try { live = isLivePlayback(player); } @catch (...) {}

    // A non-hold external change (menu pick, auto-speed) that arrived while
    // we were speeding settles into the new base; a suspected hold never
    // does -- it ends by returning to the base (see noteExternalRate:).
    if (_externalOverride && !_overrideSuspectedHold &&
        now - _externalOverrideSince > 1.2) {
        _baseRate = _externalOverrideRate;
        _lastAppliedRate = _externalOverrideRate;
        _externalOverride = NO;
    }

    // Pending restore executes even in suspended/paused contexts (Shorts,
    // live, muted): dropping it there is what left the sped rate live and
    // let it be seeded as the new base. Only an ad defers it -- ads play at
    // the app rate, and the restore runs the tick the ad ends.
    if (_pendingRateRestoreAt > 0 && now >= _pendingRateRestoreAt &&
        !isAd && !_externalOverride) {
        YTPlayerViewController *target = _pendingRestorePlayer ?: player;
        _pendingRateRestoreAt = 0;
        _pendingRestorePlayer = nil;
        [self forceRestoreBaseRateToPlayer:target];
    }

    // Suspended contexts: never speed up (ads must play at app rate,
    // Shorts/live/muted previews are not ours to speed up), gain to unity.
    // Entering one while sped restores the base immediately instead of
    // decaying the multiplier while the live rate stays sped.
    BOOL suspended = isAd || isShorts || live || muted;
    if (suspended || !playing || seeked) {
        _silenceState = YMSilenceStateNormal;
        if (isAd) {
            if (!_externalOverride && _pendingRateRestoreAt == 0 &&
                (_multiplier > 1.01 || [self ourRateOutstanding])) {
                _pendingRateRestoreAt = now; // executes when the ad ends
                _pendingRestorePlayer = player;
            }
            _multiplier = 1.0; // do not apply anything during an ad
        } else if (suspended) {
            if (!_externalOverride && ([self ourRateOutstanding] || _spedPlayer)) {
                [self forceRestoreBaseRateToPlayer:_spedPlayer ?: player];
            } else {
                _multiplier = 1.0;
            }
        } else if (_multiplier > 1.0 && !_externalOverride) {
            // Glide back to base (pause/seek), still smooth.
            _multiplier = fmax(1.0, _multiplier * exp(-kMultiplierDownLogRate * dt));
            [self applyRate:[self effectiveRate] toPlayer:player];
        }
        if (suspended) {
            _gainDb = 0.0f;
            [self setTapTargetGainDb:0.0f];
        }
        if (!playing) return;
        if (suspended) return;
        // seeked but playing: fall through with state reset
    }

    [self ensureTapForVideoID:videoID now:now];

    // --- Base-rate sync -------------------------------------------------
    // When not speeding, trust the overlay's rate as the user's base (covers
    // speed picks that bypass setPlaybackRate:). Skipped right after a video
    // change, while a restore is pending, while our sped rate is still
    // outstanding, and during an external override, so a leftover sped rate
    // can never become the new base.
    if (_multiplier <= 1.01 && now - _videoChangedAt > 1.0 &&
        _pendingRateRestoreAt == 0 && !_externalOverride &&
        ![self ourRateOutstanding]) {
        id overlay = nil;
        @try { overlay = player.activeVideoPlayerOverlay; } @catch (...) {}
        if ([overlay respondsToSelector:@selector(currentPlaybackRate)]) {
            float overlayRate = [(YTMainAppVideoPlayerOverlayViewController *)overlay currentPlaybackRate];
            if (overlayRate > 0.05f && fabsf(overlayRate - _lastAppliedRate) > 0.03f) {
                _baseRate = overlayRate;
                _lastAppliedRate = overlayRate;
            }
        }
    }

    // --- Metering -------------------------------------------------------
    // Only the attached tap's own state: a replaced item's tap unpreparing
    // or still rendering cannot kill or pollute this item's metering.
    YMTapShared *tapShared = _tapShared;
    double energy = tapShared ? (double)atomic_exchange(&tapShared->energyFixed, 0) / 1e6 : 0;
    uint64_t frames = tapShared ? atomic_exchange(&tapShared->frames, 0) : 0;
    uint64_t lastBufferMach = tapShared ? atomic_load(&tapShared->lastBufferMach) : 0;
    BOOL meterFresh = tapShared && lastBufferMach > 0 &&
        YMMachSeconds(mach_absolute_time() - lastBufferMach) < 0.6 &&
        atomic_load(&tapShared->formatOK) != 0;
    if (frames > 0 && meterFresh) {
        double meanSquare = energy / (double)frames;
        float tickDb = (float)(10.0 * log10(meanSquare + 1e-12));
        if (!_levelValid) {
            _levelFastDb = tickDb;
            _levelSlowDb = tickDb;
            _levelValid = YES;
        } else {
            // Fast pole: attack tau 30 ms (speech onset), release tau 120 ms.
            double fastTau = tickDb > _levelFastDb ? 0.030 : 0.120;
            _levelFastDb += (float)((tickDb - _levelFastDb) * (1.0 - exp(-dt / fastTau)));
            // Slow pole: tau 300 ms both ways, for entering silence.
            _levelSlowDb += (float)((tickDb - _levelSlowDb) * (1.0 - exp(-dt / 0.300)));
        }

        // Gated loudness: only non-quiet audio counts, so pauses and quiet
        // intros never drag the gain up (no pumping). Asymmetric tau:
        // react to louder content in ~1.2 s, forget slowly over ~4 s.
        float enterDb = [self silenceEnterDb];
        if (_levelSlowDb > enterDb + 6.0f) {
            if (!_loudnessValid) {
                _loudnessPower = meanSquare;
                _loudnessValid = YES;
            } else {
                double tau = meanSquare > _loudnessPower ? 1.2 : 4.0;
                _loudnessPower += (meanSquare - _loudnessPower) * (1.0 - exp(-dt / tau));
            }
        }
    }
    if (!meterFresh) {
        // No tap (HAM stack, refused item, unsupported format): fail safe
        // to base rate and unity gain rather than acting on stale levels.
        _levelValid = NO;
        if (!_externalOverride && (_multiplier > 1.0 || [self ourRateOutstanding])) {
            _multiplier = fmax(1.0, _multiplier * exp(-kMultiplierDownLogRate * dt));
            [self applyRate:[self effectiveRate] toPlayer:player];
        }
        return;
    }

    // --- Silence skip ---------------------------------------------------
    // While an external override (hold/menu) owns the rate, do not apply
    // ours; metering and gain normalization above/below still run.
    if (skipEnabled && _levelValid && !_externalOverride) {
        float enterDb = [self silenceEnterDb];
        float exitDb = enterDb + kSilenceHysteresisDb;
        switch (_silenceState) {
            case YMSilenceStateNormal:
                if (_levelSlowDb < enterDb) {
                    _silenceState = YMSilenceStatePending;
                    _silencePendingSince = now;
                }
                break;
            case YMSilenceStatePending:
                if (_levelSlowDb > enterDb + 3.0f) {
                    _silenceState = YMSilenceStateNormal;
                } else if (now - _silencePendingSince >= kMinSilenceDuration) {
                    _silenceState = YMSilenceStateSpeeding;
                }
                break;
            case YMSilenceStateSpeeding:
                // Speech onset (fast pole) or a gradual fade-in (slow pole).
                if (_levelFastDb > exitDb || _levelSlowDb > enterDb + 5.0f) {
                    _silenceState = YMSilenceStateNormal;
                }
                break;
        }
        double targetMultiplier = _silenceState == YMSilenceStateSpeeding
            ? kMaxSilenceMultiplier : 1.0;
        if (_multiplier < targetMultiplier) {
            _multiplier = fmin(targetMultiplier, _multiplier * exp(kMultiplierUpLogRate * dt));
        } else if (_multiplier > targetMultiplier) {
            _multiplier = fmax(targetMultiplier, _multiplier * exp(-kMultiplierDownLogRate * dt));
        }
        [self applyRate:[self effectiveRate] toPlayer:player];
        if (_multiplier == 1.0 && _lastAppliedRate != _baseRate) {
            _lastAppliedRate = -1.0f; // settle exactly on the user's rate
            [self applyRate:_baseRate toPlayer:player];
        }
    }

    // --- Volume normalization -------------------------------------------
    if (normEnabled && _loudnessValid) {
        float loudnessDb = (float)(10.0 * log10(_loudnessPower + 1e-12));
        float desiredDb = fmaxf(kGainMinDb, fminf(kGainMaxDb, kTargetLoudnessDb - loudnessDb));
        if (fabsf(desiredDb - _gainDb) > kGainDeadbandDb) {
            float slew = (desiredDb < _gainDb ? kGainSlewDownDbPerSec : kGainSlewUpDbPerSec) * (float)dt;
            _gainDb += fmaxf(-slew, fminf(slew, desiredDb - _gainDb));
            [self setTapTargetGainDb:_gainDb];
        }
    }
}

// Enter threshold adapts to content loudness: 20 dB below the gated
// loudness, clamped so very quiet videos still need real silence and loud
// music does not treat quiet passages as silence.
- (float)silenceEnterDb {
    if (!_loudnessValid) return kSilenceEnterDefaultDb;
    float loudnessDb = (float)(10.0 * log10(_loudnessPower + 1e-12));
    return fmaxf(-58.0f, fminf(-42.0f, loudnessDb - 20.0f));
}

@end

#pragma mark - Hooks

// Capture MLAVPlayer instances so the control loop can find the AVPlayerItem
// for the current video. Weak registry; only an exact video-ID match is
// ever tapped, so inline/preview players are never attached to.
%hook MLAVPlayer
- (instancetype)initWithVideo:(MLVideo *)video playerConfig:(MLInnerTubePlayerConfig *)playerConfig
               stickySettings:(MLPlayerStickySettings *)stickySettings
       externalPlaybackActive:(BOOL)externalPlaybackActive {
    MLAVPlayer *player = %orig;
    [[YMSilenceSkipController shared] noteMLAVPlayer:player];
    return player;
}
- (void)streamSelectorHasSelectableVideoFormats:(NSArray<MLFormat *> *)formats {
    %orig;
    [[YMSilenceSkipController shared] noteMLAVPlayer:self];
}
%end

// Route to MLAVPlayer/HLS while either feature is on (see header comment
// for the quality tradeoff). Mirrors FixPlaybackIssues.x; the two hooks
// chain harmlessly if both are active.
//
// MLStreamingData carries no Shorts/watch/live context, and the feature is
// suspended in Shorts/live anyway, so do not route when the currently
// presented player is known to be Shorts or live (next-Short selection,
// live reload/quality change). Limitation: with no known context -- first
// Short/live selected before the current player updates, feed previews --
// routing still happens, because guessing "not watch" there would break
// the feature on regular videos; a Short/live that lands on HLS is merely
// quality-capped, the feature itself stays suspended.
static BOOL YMShouldRouteToHLS(void) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if (![defaults boolForKey:YMSkipSilenceKey] &&
        ![defaults boolForKey:YMVolumeNormalizationKey]) return NO;
    YTPlayerViewController *player = YouModCurrentPlayerViewController;
    if (!player) return YES; // context unavailable: keep watch behavior
    UIViewController *parent = player.parentViewController;
    Class shortsClass = %c(YTShortsPlayerViewController);
    Class reelClass = %c(YTReelContainerViewController);
    if ((shortsClass && [parent isKindOfClass:shortsClass]) ||
        (reelClass && [parent isKindOfClass:reelClass])) return NO;
    @try { if (isLivePlayback(player)) return NO; } @catch (...) {}
    return YES;
}

%hook MLStreamingData
- (BOOL)hasSupportedAudioDASHStreams {
    if (YMShouldRouteToHLS() && [self hasHLSData]) return NO;
    return %orig;
}
- (BOOL)hasSupportedVideoDASHStreams {
    if (YMShouldRouteToHLS() && [self hasHLSData]) return NO;
    return %orig;
}
%end

// Track the user's base rate. Player.x does not hook this method, only
// calls it, so there is no chaining conflict.
%hook YTPlayerViewController
- (void)setPlaybackRate:(float)rate {
    [[YMSilenceSkipController shared] noteExternalRate:rate];
    %orig;
}
%end

%ctor {
    [[YMSilenceSkipController shared] start];
}
