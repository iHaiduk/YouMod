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
// of DASH (typically capped lower, no HDR) and it applies to Shorts too,
// since MLStreamingData has no Shorts/watch context. Removing the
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

// Energy accumulated by the tap since the last control tick; the control
// loop exchanges it to zero and gets a true RMS over the tick interval.
static _Atomic uint64_t gTapEnergyFixed = ATOMIC_VAR_INIT(0); // sum of squares * 1e6 (no atomic_fetch_add for double in C11)
static _Atomic uint64_t gTapFrames = ATOMIC_VAR_INIT(0);   // sample-frames (all channels counted in energy)
static _Atomic uint64_t gTapLastBufferMach = ATOMIC_VAR_INIT(0);
static _Atomic float gTapTargetGainDb = ATOMIC_VAR_INIT(0.0f);
static _Atomic float gTapSlewDbPerSec = ATOMIC_VAR_INIT(10.0f); // = kTapGainSlewDbPerSec
static _Atomic int gTapFormatOK = ATOMIC_VAR_INIT(0);

typedef struct {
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
    (void)tap; (void)clientInfo;
    YMTapStorage *storage = calloc(1, sizeof(YMTapStorage));
    if (storage) storage->currentGainDb = atomic_load(&gTapTargetGainDb);
    *tapStorageOut = storage;
}

static void YMTapFinalize(MTAudioProcessingTapRef tap) {
    free(MTAudioProcessingTapGetStorage(tap));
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
    atomic_store(&gTapFormatOK, storage->formatOK ? 1 : 0);
}

static void YMTapUnprepare(MTAudioProcessingTapRef tap) {
    (void)tap;
    atomic_store(&gTapFormatOK, 0);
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
    if (!storage || !storage->formatOK || numberFrames <= 0) return;

    const float targetDb = atomic_load(&gTapTargetGainDb);
    const float slewDbPerSec = atomic_load(&gTapSlewDbPerSec);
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
        atomic_fetch_add(&gTapEnergyFixed, (uint64_t)(energy * 1e6));
        atomic_fetch_add(&gTapFrames, sampleCount);
        atomic_store(&gTapLastBufferMach, mach_absolute_time());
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

static MTAudioProcessingTapRef YMCreateTap(void) {
    YMTapCreateFn create = YMResolveTapCreate();
    if (!create) return NULL;
    MTAudioProcessingTapCallbacks callbacks = {
        .version = kMTAudioProcessingTapCallbacksVersion_0,
        .clientInfo = NULL,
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
    return status == noErr ? tap : NULL;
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
    NSTimeInterval _lastAttachAttempt;
    NSInteger _reattachCount;
    NSTimeInterval _reattachWindowStart;

    __weak YTPlayerViewController *_player;
    NSString *_videoID;
    NSTimeInterval _videoChangedAt;
    BOOL _wasPlayingAd;
    NSTimeInterval _pendingRateRestoreAt;           // 0 = none
    NSTimeInterval _restoreSlewUntil;               // fast gain return after toggle-off

    float _baseRate;                                // user's rate, respected as the base
    float _lastAppliedRate;
    BOOL _applyingRate;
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

// Called from the setPlaybackRate: hook for changes we did not make
// (user menu pick, auto-speed, hold-to-speed). An echo of our own applied
// rate is ignored so the base cannot ratchet up while speeding.
- (void)noteExternalRate:(float)rate {
    if (_applyingRate || rate < 0.05f) return;
    @try { if (_player.isPlayingAd) return; } @catch (...) {} // ad rate is not the user's
    if (_multiplier > 1.01 && fabsf(rate - _lastAppliedRate) < 0.03f) return;
    _baseRate = rate;
}

#pragma mark Tap attach/detach

- (MLAVPlayer *)avPlayerForVideoID:(NSString *)videoID {
    MLAVPlayer *fallback = nil;
    for (MLAVPlayer *player in _avPlayers.allObjects) {
        NSString *candidateID = nil;
        @try { candidateID = player.video.videoDetails.videoId; } @catch (...) {}
        if (videoID && candidateID && ![candidateID isEqualToString:videoID]) continue;
        if (player.active) return player;
        if (!fallback) fallback = player;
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
    _reattachCount = 0;
}

// Builds a mix = existing mix (volumes preserved) + our tap on audio tracks.
// Returns nil when attaching would lose app state we cannot reproduce
// (unknown track params, an app tap already present) or tracks are not
// loaded yet; the caller distinguishes via `refuse`.
- (AVMutableAudioMix *)mixWithTapForItem:(AVPlayerItem *)item refuse:(BOOL *)refuse {
    *refuse = NO;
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

    MTAudioProcessingTapRef tap = YMCreateTap();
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
            _attachedItem = nil; _ourMix = nil; _originalMix = nil;
            return;
        }
    } else if (_attachedItem && _attachedItem != item) {
        [self detachTap];
    }

    BOOL refuse = NO;
    AVMutableAudioMix *mix = [self mixWithTapForItem:item refuse:&refuse];
    if (!mix) {
        if (refuse) [_refusedItems addObject:item];
        return;
    }
    _originalMix = item.audioMix;
    _ourMix = mix;
    _attachedItem = item;
    item.audioMix = mix;
    // Ask the asset to load tracks so a later variant/track change can be
    // re-tapped; harmless if already loaded.
    [item.asset loadValuesAsynchronouslyForKeys:@[@"tracks"] completionHandler:^{}];
}

#pragma mark Rate

- (void)applyRate:(float)rate toPlayer:(YTPlayerViewController *)player {
    if (!player || fabsf(rate - _lastAppliedRate) < 0.004f) return;
    _applyingRate = YES;
    @try { [player setPlaybackRate:rate]; } @catch (...) {}
    _applyingRate = NO;
    _lastAppliedRate = rate;
}

- (float)effectiveRate {
    float cap = fmaxf(kMaxEffectiveRate, _baseRate);
    return fmaxf(_baseRate, fminf(_baseRate * (float)_multiplier, cap));
}

- (void)resetForVideoChange:(YTPlayerViewController *)player now:(NSTimeInterval)now {
    BOOL wasSpeeding = _multiplier > 1.01;
    _multiplier = 1.0;
    _silenceState = YMSilenceStateNormal;
    _levelValid = NO;
    _loudnessValid = NO;
    _gainDb = 0.0f; // tap slew makes this a fade, not a step
    atomic_store(&gTapTargetGainDb, 0.0f);
    [self detachTap];
    // The app normally reapplies the user's rate for the new video; if we
    // had sped the previous one up, re-assert the base shortly after in
    // case it did not (delay lets auto-speed set the new base first).
    _pendingRateRestoreAt = wasSpeeding ? now + 0.3 : 0;
    if (!wasSpeeding) {
        // Seed the base from the overlay so enabling mid-video at 1.5x does
        // not first drag the rate down to the 1.0 default.
        id overlay = nil;
        @try { overlay = player.activeVideoPlayerOverlay; } @catch (...) {}
        if ([overlay respondsToSelector:@selector(currentPlaybackRate)]) {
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
            _multiplier = 1.0;
            _silenceState = YMSilenceStateNormal;
            _gainDb = 0.0f;
            atomic_store(&gTapTargetGainDb, 0.0f);
            atomic_store(&gTapSlewDbPerSec, kTapGainRestoreSlewDbPerSec);
            if (player && player == _player && !player.isPlayingAd) {
                _lastAppliedRate = -1.0f; // force the apply below
                [self applyRate:_baseRate toPlayer:player];
            }
            [self detachTap];
            _dirty = NO;
        }
        _wasSkipEnabled = NO;
        _wasNormEnabled = NO;
        return;
    }
    _dirty = YES;
    atomic_store(&gTapSlewDbPerSec,
                 now < _restoreSlewUntil ? kTapGainRestoreSlewDbPerSec : kTapGainSlewDbPerSec);

    // Toggling one feature off mid-flight: undo only its half, instantly.
    if (_wasSkipEnabled && !skipEnabled && _multiplier > 1.0) {
        _multiplier = 1.0;
        _silenceState = YMSilenceStateNormal;
        if (player && player == _player && !player.isPlayingAd) {
            _lastAppliedRate = -1.0f;
            [self applyRate:_baseRate toPlayer:player];
        }
    }
    if (_wasNormEnabled && !normEnabled && _gainDb != 0.0f) {
        _gainDb = 0.0f;
        atomic_store(&gTapTargetGainDb, 0.0f);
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
    if (_wasPlayingAd && !isAd && _multiplier <= 1.01) {
        _pendingRateRestoreAt = now; // ad may have left its own rate behind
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

    // Suspended contexts: never touch the rate (ads must play at app rate,
    // Shorts/live/muted previews are not ours to speed up), gain to unity.
    BOOL suspended = isAd || isShorts || live || muted;
    if (suspended || !playing || seeked) {
        _silenceState = YMSilenceStateNormal;
        if (!isAd && _multiplier > 1.0) {
            // Glide back to base (pause/seek/shorts), still smooth.
            _multiplier = fmax(1.0, _multiplier * exp(-kMultiplierDownLogRate * dt));
            if (!suspended) [self applyRate:[self effectiveRate] toPlayer:player];
        } else if (isAd) {
            _multiplier = 1.0; // do not apply anything during an ad
        }
        if (suspended) {
            _gainDb = 0.0f;
            atomic_store(&gTapTargetGainDb, 0.0f);
        }
        if (!playing) return;
        if (suspended) return;
        // seeked but playing: fall through with state reset
    }

    [self ensureTapForVideoID:videoID now:now];

    // --- Base-rate sync -------------------------------------------------
    // When not speeding, trust the overlay's rate as the user's base (covers
    // speed picks that bypass setPlaybackRate:). Skipped right after a video
    // change so a leftover sped rate cannot become the new base.
    if (_multiplier <= 1.01 && now - _videoChangedAt > 1.0 && _pendingRateRestoreAt == 0) {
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
    if (_pendingRateRestoreAt > 0 && now >= _pendingRateRestoreAt && !isAd) {
        _pendingRateRestoreAt = 0;
        _lastAppliedRate = -1.0f;
        [self applyRate:_baseRate toPlayer:player];
    }


    // --- Metering -------------------------------------------------------
    double energy = (double)atomic_exchange(&gTapEnergyFixed, 0) / 1e6;
    uint64_t frames = atomic_exchange(&gTapFrames, 0);
    uint64_t lastBufferMach = atomic_load(&gTapLastBufferMach);
    BOOL meterFresh = lastBufferMach > 0 &&
        YMMachSeconds(mach_absolute_time() - lastBufferMach) < 0.6 &&
        atomic_load(&gTapFormatOK) != 0;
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
        if (_multiplier > 1.0) {
            _multiplier = fmax(1.0, _multiplier * exp(-kMultiplierDownLogRate * dt));
            [self applyRate:[self effectiveRate] toPlayer:player];
        }
        return;
    }

    // --- Silence skip ---------------------------------------------------
    if (skipEnabled && _levelValid) {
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
            atomic_store(&gTapTargetGainDb, _gainDb);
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
// for the current video. Weak registry; inline/preview players are filtered
// out by video ID + active flag.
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
%hook MLStreamingData
- (BOOL)hasSupportedAudioDASHStreams {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if (([defaults boolForKey:YMSkipSilenceKey] ||
         [defaults boolForKey:YMVolumeNormalizationKey]) && [self hasHLSData]) return NO;
    return %orig;
}
- (BOOL)hasSupportedVideoDASHStreams {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if (([defaults boolForKey:YMSkipSilenceKey] ||
         [defaults boolForKey:YMVolumeNormalizationKey]) && [self hasHLSData]) return NO;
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
