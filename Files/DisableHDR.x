#import "Headers.h"

static NSArray <MLFormat *> *filteredFormats(NSArray <MLFormat *> *formats) {
    NSPredicate *predicate = [NSPredicate predicateWithBlock:^BOOL(MLFormat *format, NSDictionary *bindings) {
        if (![format isKindOfClass:%c(MLFormat)]) return YES;
        return ![format.qualityLabel hasSuffix:@" HDR"];
    }];
    return [formats filteredArrayUsingPredicate:predicate];
}

%hook YTIHamplayerServerABRConfig
%new(B@:)
- (BOOL)skipFilterPreferredVideoFormats { return NO; }
%end

%hook MLABRPolicy
- (void)setFormats:(NSArray *)formats { %orig(filteredFormats(formats)); }
%end

%hook HAMDefaultABRPolicy
- (void)setFormats:(NSArray *)formats { %orig(filteredFormats(formats)); }
%end

%hook AVPlayer
// The toggle is for YouTube playback; downloaded files keep real HDR.
+ (BOOL)eligibleForHDRPlayback {
    return YouModLibraryPlayerRemoteActive() ? %orig : NO;
}
+ (NSInteger)availableHDRModes {
    return YouModLibraryPlayerRemoteActive() ? %orig : 0;
}
%end

%ctor {
    if (!IS_ENABLED(DisablesHDR)) return;
    %init;
}