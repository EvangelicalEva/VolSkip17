// VolSkip17 - hold Volume Up = next track, hold Volume Down = previous track,
// hold both = play/pause. Only active while media is playing; otherwise the
// volume buttons behave completely normally.
//
// Skipping goes through MediaRemote (stable across iOS 11-17) instead of
// SBMediaController, so it does not depend on SpringBoard media internals.

#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <objc/runtime.h>

#define HOLD_DELAY 0.45  // seconds before a press counts as "held"

enum { kMRTogglePlayPause = 2, kMRNextTrack = 4, kMRPreviousTrack = 5 };

typedef Boolean (*MRSendCommandFn)(uint32_t cmd, id options);
typedef void (*MRGetIsPlayingFn)(dispatch_queue_t q, void (^cb)(Boolean playing));
typedef void (*MRRegisterFn)(dispatch_queue_t q);

static MRSendCommandFn   MRSend;
static MRGetIsPlayingFn  MRGetIsPlaying;

static BOOL gPlaying = NO;          // cached "something is playing"
static BOOL gHeld[2];               // [0]=up, [1]=down currently held
static BOOL gSwallowed[2];          // we swallowed this button's press-down
static BOOL gHandled = NO;          // long-press action already fired
static BOOL gReplaying = NO;        // we are re-injecting a short tap
static NSUInteger gGen = 0;         // cancels stale timers

@interface SBVolumeHardwareButtonActions : NSObject
- (void)volumeIncreasePressDown;
- (void)volumeIncreasePressUp;
- (void)volumeDecreasePressDown;
- (void)volumeDecreasePressUp;
@end

static void refreshPlaying(void) {
    if (!MRGetIsPlaying) return;
    MRGetIsPlaying(dispatch_get_main_queue(), ^(Boolean playing) {
        gPlaying = playing;
    });
}

static void haptic(void) {
    UIImpactFeedbackGenerator *g =
        [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [g impactOccurred];
}

static void longPressFired(void) {
    if (gHandled || !MRSend) return;
    gHandled = YES;
    if (gHeld[0] && gHeld[1])      MRSend(kMRTogglePlayPause, nil);
    else if (gHeld[0])             MRSend(kMRNextTrack, nil);
    else if (gHeld[1])             MRSend(kMRPreviousTrack, nil);
    else { gHandled = NO; return; }
    haptic();
    // Re-check state shortly after the command lands.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ refreshPlaying(); });
}

static void armTimer(void) {
    NSUInteger g = ++gGen;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(HOLD_DELAY * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (g == gGen && !gHandled && (gHeld[0] || gHeld[1])) longPressFired();
    });
}

// Returns YES if the press-down should be swallowed (not passed to %orig).
static BOOL onDown(int idx) {
    if (gReplaying) return NO;
    refreshPlaying();
    gHeld[idx] = YES;
    gSwallowed[idx] = gPlaying;
    if (!gPlaying) return NO;
    gHandled = NO;
    armTimer();
    return YES;
}

// Returns YES if the press-up should be swallowed.
// Sets *replay when a short tap must be re-injected as down+up.
static BOOL onUp(int idx, BOOL *replay) {
    *replay = NO;
    gHeld[idx] = NO;
    BOOL wasSwallowed = gSwallowed[idx];
    gSwallowed[idx] = NO;
    if (!gHeld[0] && !gHeld[1]) { ++gGen; BOOL h = gHandled; gHandled = NO; if (!wasSwallowed) return NO; if (h) return YES; *replay = YES; return YES; }
    if (!wasSwallowed) return NO;
    if (gHandled) return YES;
    *replay = YES;
    return YES;
}

%hook SBVolumeHardwareButtonActions

- (void)volumeIncreasePressDown {
    if (onDown(0)) return;
    %orig;
}
- (void)volumeIncreasePressUp {
    BOOL replay; BOOL swallow = onUp(0, &replay);
    if (replay) { gReplaying = YES; [self volumeIncreasePressDown]; gReplaying = NO; }
    if (swallow && !replay) return;
    %orig;
}
- (void)volumeDecreasePressDown {
    if (onDown(1)) return;
    %orig;
}
- (void)volumeDecreasePressUp {
    BOOL replay; BOOL swallow = onUp(1, &replay);
    if (replay) { gReplaying = YES; [self volumeDecreasePressDown]; gReplaying = NO; }
    if (swallow && !replay) return;
    %orig;
}

%end

%ctor {
    void *h = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY);
    if (h) {
        MRSend         = (MRSendCommandFn)dlsym(h, "MRMediaRemoteSendCommand");
        MRGetIsPlaying = (MRGetIsPlayingFn)dlsym(h, "MRMediaRemoteGetNowPlayingApplicationIsPlaying");
        MRRegisterFn reg = (MRRegisterFn)dlsym(h, "MRMediaRemoteRegisterForNowPlayingNotifications");
        if (reg) reg(dispatch_get_main_queue());
        [[NSNotificationCenter defaultCenter]
            addObserverForName:@"kMRMediaRemoteNowPlayingApplicationIsPlayingDidChangeNotification"
                        object:nil queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *n) { refreshPlaying(); }];
        refreshPlaying();
    }

    // Diagnostics: visible via `log stream` / Console / oslog on the device.
    Class c = objc_getClass("SBVolumeHardwareButtonActions");
    NSLog(@"[VolSkip17] class present=%d, MRSend=%d, MRGetIsPlaying=%d",
          c != nil, MRSend != NULL, MRGetIsPlaying != NULL);
    if (c) {
        SEL sels[] = { @selector(volumeIncreasePressDown), @selector(volumeIncreasePressUp),
                       @selector(volumeDecreasePressDown), @selector(volumeDecreasePressUp) };
        for (int i = 0; i < 4; i++)
            NSLog(@"[VolSkip17] %s responds=%d", sel_getName(sels[i]),
                  [c instancesRespondToSelector:sels[i]]);
    }
}
