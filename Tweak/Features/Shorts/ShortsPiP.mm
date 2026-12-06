#import "../../YTKACE.h"
#include "../../Runtime/MediaPolicy.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadLog.h"
#import "../Downloads/YTKACEDownloadPlayerController.h"
#import "../SponsorBlock/SponsorHooks.h"
#import "ShortsPlayback.h"

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <math.h>
#import <string.h>

BOOL YTKACEManualPiPRequested = NO;
static YTKACEMedia::PlaybackActivity YTKACEPlaybackActivity;
static NSObject *YTKACEPlaybackActivityLock(void) {
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}

void YTKACENotifyPlaybackTick(void) {
    @synchronized (YTKACEPlaybackActivityLock()) { YTKACEPlaybackActivity.play(CACurrentMediaTime()); }
}

void YTKACENotifyPlaybackPaused(void) {
    @synchronized (YTKACEPlaybackActivityLock()) { YTKACEPlaybackActivity.pause(CACurrentMediaTime()); }
}

void YTKACENotifyVideoTime(double time) {
    @synchronized (YTKACEPlaybackActivityLock()) { YTKACEPlaybackActivity.observe(time, CACurrentMediaTime()); }
}

static NSString *const YTKACEShortsPiPKey = @"YTKACE.Preference.Shorts.PiPDisabled";

static IMP YTKACEShortsOrigAllowed;
static IMP YTKACEShortsOrigEligible;
static IMP YTKACEShortsOrigCanEnable;
static IMP YTKACEOrigPiPGetAuto;
static IMP YTKACEOrigPiPGetAutoLegacy;
static IMP YTKACEOrigPiPStart;
static IMP YTKACEOrigDidPressPause;
static IMP YTKACEOrigDidPressPlay;
static IMP YTKACEOrigSetWatchViewLayout;

static NSString *const YTKACEMiniplayerPiPKey = @"YTKACE.Preference.Playback.MiniplayerPiPDisabled";
static __weak id YTKACEWatchLayer;

static void YTKACESetWatchViewLayout(id self, SEL _cmd, long long layout) {
    ((void (*)(id, SEL, long long))YTKACEOrigSetWatchViewLayout)(self, _cmd, layout);
    YTKACEWatchLayer = self;
    YTKACEDebugLog(@"pip", @"watch layout=%lld", layout);
}

// The watch page is collapsed into the miniplayer.
static BOOL YTKACEMiniplayerBlocksPiP(void) {
    if (!YTKACEFeatureEnabled(YTKACEMiniplayerPiPKey)) return NO;
    id layer = YTKACEWatchLayer;
    SEL expanded = NSSelectorFromString(@"isWatchExpanded");
    if (layer == nil || ![layer respondsToSelector:expanded]) return NO;
    BOOL blocked = !((BOOL (*)(id, SEL))objc_msgSend)(layer, expanded);
    YTKACEDebugLog(@"pip", @"miniplayer block=%@", blocked ? @"YES" : @"NO");
    return blocked;
}

BOOL YTKACEIsPlaybackPaused(id sender) {
    if (YTKACEManualPiPRequested) return NO;

    // Direct AVPlayer check if sender exposes a playerLayer with AVPlayer
    if ([sender isKindOfClass:AVPictureInPictureController.class]) {
        AVPictureInPictureController *pip = (AVPictureInPictureController *)sender;
        if ([pip respondsToSelector:@selector(playerLayer)]) {
            AVPlayerLayer *pl = pip.playerLayer;
            if (pl != nil && [pl isKindOfClass:AVPlayerLayer.class] && pl.player != nil) {
                return pl.player.timeControlStatus == AVPlayerTimeControlStatusPaused;
            }
        }
    }

    @synchronized (YTKACEPlaybackActivityLock()) {
        return YTKACEPlaybackActivity.paused(CACurrentMediaTime());
    }
}

static id YTKACEShortsPiPOwner(id controller) {
    if (controller == nil) return nil;
    Ivar ivar = class_getInstanceVariable(object_getClass(controller), "_delegate");
    if (ivar == NULL) return nil;
    const char *type = ivar_getTypeEncoding(ivar);
    if (type == NULL || type[0] != '@') return nil;
    return object_getIvar(controller, ivar);
}

static BOOL YTKACELibraryOwnsPiP(void) {
    YTKACEDownloadPlaybackSession *session = YTKACEDownloadPlaybackSession.existingSession;
    return session.currentURL != nil && session.player.rate != 0.0f;
}

BOOL YTKACEPiPUserStartActive(void);

// "PiP Only With Button": nothing but the YTKACE PiP button may start PiP.
// A PiP that is already open is left alone.
static BOOL YTKACEPiPButtonOnlyBlocks(void) {
    if (!YTKACEFeatureEnabled(YTKACEPiPButtonOnlyKey)) return NO;
    BOOL blocked = !YTKACEPiPUserStartActive();
    static BOOL lastBlocked;
    if (blocked != lastBlocked) {
        lastBlocked = blocked;
        YTKACEDebugLog(@"pip", @"button-only block=%@", blocked ? @"YES" : @"NO");
    }
    return blocked;
}

static BOOL YTKACEControllerIsReel(id controller) {
    id current = YTKACEShortsPiPOwner(controller);
    if (current == nil) current = controller;
    SEL parentSel = NSSelectorFromString(@"parentResponder");
    for (NSUInteger depth = 0; current != nil && depth < 10; depth++) {
        NSString *name = NSStringFromClass([current class]);
        if ([name containsString:@"Reel"] || [name containsString:@"Shorts"] ||
            YTKACEPlayerIsShorts(current)) {
            return YES;
        }
        if (![current respondsToSelector:parentSel]) break;
        current = ((id (*)(id, SEL))objc_msgSend)(current, parentSel);
    }
    return NO;
}

static BOOL YTKACEShortsBlocksPiP(id controller) {
    if (YTKACELibraryOwnsPiP()) return YES;
    if (YTKACEPiPButtonOnlyBlocks()) return YES;
    if (YTKACEMiniplayerBlocksPiP()) return YES;
    if (YTKACEFeatureEnabled(YTKACEShortsPiPKey) && YTKACEControllerIsReel(controller)) {
        return YES;
    }
    return NO;
}

// YouTube says no to PiP for free accounts outside the US; with YTKACE PiP
// on, every regular video that isn't blocked can use it. Shorts keep
// YouTube's own answer.
static BOOL YTKACEShortsAllowed(id self, SEL _cmd) {
    if (YTKACEShortsBlocksPiP(self)) return NO;
    if (YTKACEControllerIsReel(self)) {
        return YTKACEShortsOrigAllowed != NULL
            ? ((BOOL (*)(id, SEL))YTKACEShortsOrigAllowed)(self, _cmd)
            : NO;
    }
    if (YTKACEFeatureEnabled(YTKACEPiPKey)) return YES;
    return YTKACEShortsOrigAllowed != NULL
        ? ((BOOL (*)(id, SEL))YTKACEShortsOrigAllowed)(self, _cmd)
        : YES;
}

static BOOL YTKACEShortsEligible(id self, SEL _cmd) {
    if (YTKACEShortsBlocksPiP(self)) return NO;
    BOOL isReel = YTKACEControllerIsReel(self);
    BOOL eligible = YTKACEShortsOrigEligible != NULL
        ? ((BOOL (*)(id, SEL))YTKACEShortsOrigEligible)(self, _cmd)
        : NO;
    if (!eligible && !isReel &&
        (YTKACEFeatureEnabled(YTKACEBackgroundPlaybackKey) || YTKACEFeatureEnabled(YTKACEPiPKey))) {
        return YES;
    }
    return eligible;
}

static BOOL YTKACEShortsCanEnable(id self, SEL _cmd) {
    if (YTKACEShortsBlocksPiP(self)) return NO;
    if (YTKACEControllerIsReel(self)) {
        return YTKACEShortsOrigCanEnable != NULL
            ? ((BOOL (*)(id, SEL))YTKACEShortsOrigCanEnable)(self, _cmd)
            : NO;
    }
    if (YTKACEFeatureEnabled(YTKACEPiPKey)) return YES;
    return YTKACEShortsOrigCanEnable != NULL
        ? ((BOOL (*)(id, SEL))YTKACEShortsOrigCanEnable)(self, _cmd)
        : YES;
}

static BOOL YTKACEPiPGetAuto(id self, SEL _cmd) {
    if (YTKACEIsPlaybackPaused(self)) return NO;
    return YTKACEOrigPiPGetAuto != NULL
        ? ((BOOL (*)(id, SEL))YTKACEOrigPiPGetAuto)(self, _cmd)
        : YES;
}

static BOOL YTKACEPiPGetAutoLegacy(id self, SEL _cmd) {
    if (YTKACEIsPlaybackPaused(self)) return NO;
    return YTKACEOrigPiPGetAutoLegacy != NULL
        ? ((BOOL (*)(id, SEL))YTKACEOrigPiPGetAutoLegacy)(self, _cmd)
        : YES;
}

static void YTKACEPiPStart(id self, SEL _cmd) {
    if (!YTKACEManualPiPRequested && YTKACEIsPlaybackPaused(self)) {
        return;
    }
    if (YTKACEOrigPiPStart != NULL) {
        ((void (*)(id, SEL))YTKACEOrigPiPStart)(self, _cmd);
    }
}

// YouTube also requires its own PiP setting, which accounts without Premium cannot turn on.
static IMP YTKACEOrigPiPByUserSettings;
static BOOL YTKACEPiPByUserSettings(id self, SEL _cmd) {
    if (YTKACEFeatureEnabled(YTKACEBackgroundPlaybackKey) || YTKACEFeatureEnabled(YTKACEPiPKey)) return YES;
    return YTKACEOrigPiPByUserSettings != NULL && ((BOOL (*)(id, SEL))YTKACEOrigPiPByUserSettings)(self, _cmd);
}

static IMP YTKACEOrigPiPDefaultOff;
static BOOL YTKACEPiPDefaultOff(id self, SEL _cmd) {
    if (YTKACEFeatureEnabled(YTKACEBackgroundPlaybackKey) || YTKACEFeatureEnabled(YTKACEPiPKey)) return NO;
    return YTKACEOrigPiPDefaultOff != NULL && ((BOOL (*)(id, SEL))YTKACEOrigPiPDefaultOff)(self, _cmd);
}

// iOS shows a video without a finite time range as live: a stop button and no skipping.
static BOOL YTKACEPiPShortDuration(id player, double *duration) {
    if (player == nil || !YTKACEResolveShortsPlayback(player, NULL)) return NO;
    *duration = YTKACESponsorCurrentDuration();
    return isfinite(*duration) && *duration > 0.0;
}

static __weak AVPictureInPictureController *YTKACEPiPActiveController;
static __weak id YTKACEPiPShortPlayer;
static double YTKACEPiPShortTime;
static double YTKACEPiPShortLength;

// Auto-advance keeps the same PiP session: iOS asks for the range again only when told to.
void YTKACEPiPObservePlayback(id player, double time, double duration) {
    AVPictureInPictureController *controller = YTKACEPiPActiveController;
    if (controller == nil || !controller.isPictureInPictureActive) {
        YTKACEPiPShortPlayer = nil;
        return;
    }
    SEL active = NSSelectorFromString(@"isActivePlayback");
    if ([player respondsToSelector:active] && !((BOOL (*)(id, SEL))objc_msgSend)(player, active)) return;
    // Checked before the times: a live video has no duration and must not keep the last Short's range.
    if (!YTKACEResolveShortsPlayback(player, NULL)) {
        BOOL wasShort = YTKACEPiPShortPlayer != nil;
        YTKACEPiPShortPlayer = nil;
        YTKACEPiPShortLength = 0.0;
        SEL refresh = NSSelectorFromString(@"invalidatePlaybackState");
        if (wasShort && [controller respondsToSelector:refresh]) {
            YTKACEDebugLog(@"shorts", @"pip left shorts time=%.1f duration=%.1f", time, duration);
            dispatch_async(dispatch_get_main_queue(), ^{
                ((void (*)(id, SEL))objc_msgSend)(controller, refresh);
            });
        }
        return;
    }
    if (!isfinite(time) || !isfinite(duration) || duration <= 0.0) return;
    // A new clip or a skip: the clock and the clip time move apart, so the range has to be read again.
    BOOL changed = player != YTKACEPiPShortPlayer || fabs(duration - YTKACEPiPShortLength) > 0.5 ||
        time < YTKACEPiPShortTime - 1.0 || time > YTKACEPiPShortTime + 2.5;
    YTKACEPiPShortPlayer = player;
    YTKACEPiPShortTime = time;
    YTKACEPiPShortLength = duration;
    if (!changed) return;
    YTKACEDebugLog(@"shorts", @"pip resync time=%.1f duration=%.1f", time, duration);
    SEL invalidate = NSSelectorFromString(@"invalidatePlaybackState");
    if ([controller respondsToSelector:invalidate]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            ((void (*)(id, SEL))objc_msgSend)(controller, invalidate);
        });
    }
}

// The sample buffer clock keeps running across clips, so the range has to start where this one did.
static double YTKACEPiPClipStart(id controller, double time) {
    SEL sourceSelector = NSSelectorFromString(@"contentSource");
    id source = [controller respondsToSelector:sourceSelector]
        ? ((id (*)(id, SEL))objc_msgSend)(controller, sourceSelector) : nil;
    SEL layerSelector = NSSelectorFromString(@"sampleBufferDisplayLayer");
    id layer = [source respondsToSelector:layerSelector]
        ? ((id (*)(id, SEL))objc_msgSend)(source, layerSelector) : nil;
    if (![layer isKindOfClass:AVSampleBufferDisplayLayer.class]) return 0.0;
    CMTimebaseRef timebase = ((AVSampleBufferDisplayLayer *)layer).controlTimebase;
    if (timebase == NULL) return 0.0;
    double clock = CMTimeGetSeconds(CMTimebaseGetTime(timebase));
    return isfinite(clock) ? MAX(0.0, clock - time) : 0.0;
}

static IMP YTKACEOrigPiPTimeRange;
static CMTimeRange YTKACEPiPTimeRange(id self, SEL _cmd, id controller) {
    CMTimeRange range = YTKACEOrigPiPTimeRange != NULL
        ? ((CMTimeRange (*)(id, SEL, id))YTKACEOrigPiPTimeRange)(self, _cmd, controller)
        : kCMTimeRangeInvalid;
    if ([controller isKindOfClass:AVPictureInPictureController.class]) YTKACEPiPActiveController = controller;
    double duration = YTKACEPiPShortLength;
    double time = YTKACEPiPShortTime;
    // YouTube's own range can still describe the previous clip, so a tracked Short comes first.
    BOOL isShort = YTKACEPiPShortPlayer != nil && duration > 0.0;
    if (!isShort) {
        if (CMTIMERANGE_IS_VALID(range) && CMTIME_IS_NUMERIC(range.duration) &&
            CMTimeGetSeconds(range.duration) > 0.0) {
            return range;
        }
        isShort = YTKACEPiPShortDuration(YTKACEActivePlayerViewController(), &duration);
        time = YTKACESponsorCurrentTime();
    }
    double start = isShort ? YTKACEPiPClipStart(controller, time) : 0.0;
    YTKACEDebugLog(@"shorts", @"pip range valid=%d short=%d start=%.1f time=%.1f duration=%.1f",
        CMTIMERANGE_IS_VALID(range), isShort, start, time, duration);
    return isShort ? CMTimeRangeMake(CMTimeMakeWithSeconds(start, 600), CMTimeMakeWithSeconds(duration, 600)) : range;
}

static IMP YTKACEOrigPiPSeek;
static void YTKACEPiPSeek(id self, SEL _cmd, CMTime interval) {
    double seconds = CMTimeGetSeconds(interval);
    id player = YTKACEPiPShortPlayer;
    double duration = YTKACEPiPShortLength;
    double current = YTKACEPiPShortTime;
    BOOL isShort = player != nil && duration > 0.0;
    if (!isShort) {
        player = YTKACEActivePlayerViewController();
        isShort = YTKACEPiPShortDuration(player, &duration);
        current = YTKACESponsorCurrentTime();
    }
    SEL seek = @selector(seekToTime:);
    if (isShort && isfinite(seconds) && [player respondsToSelector:seek]) {
        double target = MAX(0.0, MIN(duration, current + seconds));
        YTKACEDebugLog(@"shorts", @"pip seek interval=%.0f from=%.1f target=%.1f", seconds, current, target);
        ((void (*)(id, SEL, double))objc_msgSend)(player, seek, target);
        return;
    }
    if (YTKACEOrigPiPSeek != NULL) ((void (*)(id, SEL, CMTime))YTKACEOrigPiPSeek)(self, _cmd, interval);
}

static void YTKACEDidPressPause(id self, SEL _cmd, id sender) {
    YTKACENotifyPlaybackPaused();
    if (YTKACEOrigDidPressPause != NULL) {
        ((void (*)(id, SEL, id))YTKACEOrigDidPressPause)(self, _cmd, sender);
    }
}

static void YTKACEDidPressPlay(id self, SEL _cmd, id sender) {
    YTKACENotifyPlaybackTick();
    if (YTKACEOrigDidPressPlay != NULL) {
        ((void (*)(id, SEL, id))YTKACEOrigDidPressPlay)(self, _cmd, sender);
    }
}

void YTKACEInstallShortsPiPHooks(void) {
    NSString *pipClass = @"YTPlayerPIPController";
    YTKACEInstallInstanceHook(pipClass, @"isPictureInPictureAllowed",
        (IMP)YTKACEShortsAllowed, &YTKACEShortsOrigAllowed);
    YTKACEInstallInstanceHook(pipClass, @"isEligibleForPictureInPicture",
        (IMP)YTKACEShortsEligible, &YTKACEShortsOrigEligible);
    YTKACEInstallInstanceHook(pipClass, @"canEnablePictureInPicture",
        (IMP)YTKACEShortsCanEnable, &YTKACEShortsOrigCanEnable);
    YTKACEInstallInstanceHook(@"YTBackgroundabilityPolicyImpl", @"isPlayableInPictureInPictureByUserSettings",
        (IMP)YTKACEPiPByUserSettings, &YTKACEOrigPiPByUserSettings);
    YTKACEInstallInstanceHook(@"YTHotConfig", @"iosPlayerClientSharedConfigDefaultOffPremiumPip",
        (IMP)YTKACEPiPDefaultOff, &YTKACEOrigPiPDefaultOff);
    YTKACEInstallInstanceHook(@"MLPIPControllerImpl", @"pictureInPictureControllerTimeRangeForPlayback:",
        (IMP)YTKACEPiPTimeRange, &YTKACEOrigPiPTimeRange);
    // Only with the argument this hook expects: a CMTime.
    Method seekMethod = class_getInstanceMethod(NSClassFromString(pipClass),
        NSSelectorFromString(@"pictureInPicturePlaybackRequestedSeekWithInterval:"));
    char *seekArgument = seekMethod != NULL ? method_copyArgumentType(seekMethod, 2) : NULL;
    if (seekArgument != NULL && strcmp(seekArgument, @encode(CMTime)) == 0) {
        YTKACEInstallInstanceHook(pipClass, @"pictureInPicturePlaybackRequestedSeekWithInterval:",
            (IMP)YTKACEPiPSeek, &YTKACEOrigPiPSeek);
    } else {
        YTKACEDownloadLog(@"shorts", @"pip seek hook skipped argument=%s", seekArgument ?: "none");
    }
    free(seekArgument);

    YTKACEInstallInstanceHook(@"AVPictureInPictureController",
        @"canStartPictureInPictureAutomaticallyFromInline",
        (IMP)YTKACEPiPGetAuto, &YTKACEOrigPiPGetAuto);
    if ([NSClassFromString(@"AVPictureInPictureController")
            instancesRespondToSelector:NSSelectorFromString(@"canStartAutomaticallyWhenEnteringBackground")]) {
        YTKACEInstallInstanceHook(@"AVPictureInPictureController",
            @"canStartAutomaticallyWhenEnteringBackground",
            (IMP)YTKACEPiPGetAutoLegacy, &YTKACEOrigPiPGetAutoLegacy);
    }
    YTKACEInstallInstanceHook(@"AVPictureInPictureController",
        @"startPictureInPicture",
        (IMP)YTKACEPiPStart, &YTKACEOrigPiPStart);

    YTKACEInstallInstanceHook(@"YTMainAppVideoPlayerOverlayViewController",
        @"didPressPause:", (IMP)YTKACEDidPressPause, &YTKACEOrigDidPressPause);
    YTKACEInstallInstanceHook(@"YTMainAppVideoPlayerOverlayViewController",
        @"didPressPlay:", (IMP)YTKACEDidPressPlay, &YTKACEOrigDidPressPlay);
    YTKACEInstallInstanceHook(@"YTWatchLayerViewController", @"setWatchViewLayout:",
        (IMP)YTKACESetWatchViewLayout, &YTKACEOrigSetWatchViewLayout);
}
