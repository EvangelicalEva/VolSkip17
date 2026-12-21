// VolSkip17 - hold Volume Up = next track, hold Volume Down = previous track,
// hold both = play/pause. Only active while media is playing; otherwise the
// volume buttons behave completely normally.
//
// Skipping goes through MediaRemote (stable across iOS 11-17) instead of
// SBMediaController, so it does not depend on SpringBoard media internals.

#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <objc/runtime.h>

#define HOLD_DELAY 0.45   // seconds a single button must be held to skip
#define COMBO_DELAY 0.22  // seconds both buttons must be down to play/pause

enum { kMRTogglePlayPause = 2, kMRNextTrack = 4, kMRPreviousTrack = 5 };

typedef Boolean (*MRSendCommandFn)(uint32_t cmd, id options);
typedef void (*MRGetIsPlayingFn)(dispatch_queue_t q, void (^cb)(Boolean playing));
typedef void (*MRRegisterFn)(dispatch_queue_t q);
typedef void (*MRGetPIDFn)(dispatch_queue_t q, void (^cb)(int pid));

static MRSendCommandFn   MRSend;
static MRGetIsPlayingFn  MRGetIsPlaying;
static MRGetPIDFn        MRGetPID;

static BOOL gPlaying = NO;          // cached "something is playing"
static BOOL gHasApp  = NO;          // an app has a now-playing session (playing OR paused)
static BOOL gActive  = NO;          // gPlaying || gHasApp: when YES we intercept the buttons
static BOOL gHeld[2];               // [0]=up, [1]=down currently held
static BOOL gSwallowed[2];          // we swallowed this button's press-down
static BOOL gBoth = NO;             // both buttons were down together
static BOOL gHandled = NO;          // long-press action already fired
static BOOL gReplaying = NO;        // we are re-injecting a short tap
static long long gMods[2];          // modifiers from the last press-down
static NSUInteger gGen = 0;         // cancels stale timers

@interface SBVolumeHardwareButtonActions : NSObject
- (void)volumeIncreasePressDownWithModifiers:(long long)mods;
- (void)volumeIncreasePressUp;
- (void)volumeDecreasePressDownWithModifiers:(long long)mods;
- (void)volumeDecreasePressUp;
@end


static void dbg(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[VolSkip17] %@", s);
    NSString *line = [NSString stringWithFormat:@"%@ [%.3f] %@\n", [NSDate date],
                      fmod([[NSDate date] timeIntervalSince1970], 1000.0), s];
    NSString *path = @"/var/mobile/Documents/volskip17.log";
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) { [line writeToFile:path atomically:NO encoding:NSUTF8StringEncoding error:nil]; return; }
    [fh seekToEndOfFile];
    [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
    [fh closeFile];
}

static void refreshPlaying(void) {
    if (MRGetIsPlaying) {
        MRGetIsPlaying(dispatch_get_main_queue(), ^(Boolean playing) {
            if ((BOOL)playing != gPlaying) dbg(@"playing changed -> %d", (int)playing);
            gPlaying = playing;
            gActive = gPlaying || gHasApp;
        });
    }
    if (MRGetPID) {
        MRGetPID(dispatch_get_main_queue(), ^(int pid) {
            BOOL has = pid > 0;
            if (has != gHasApp) dbg(@"now-playing app present -> %d (pid %d)", (int)has, pid);
            gHasApp = has;
            gActive = gPlaying || gHasApp;
        });
    }
}

static void haptic(void) {
    UIImpactFeedbackGenerator *g =
        [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [g impactOccurred];
}

static void longPressFired(void) {
    if (gHandled || !MRSend) return;
    gHandled = YES;
    Boolean ok = 0;
    if (gHeld[0] && gHeld[1])      ok = MRSend(kMRTogglePlayPause, nil);
    else if (gHeld[0])             ok = MRSend(kMRNextTrack, nil);
    else if (gHeld[1])             ok = MRSend(kMRPreviousTrack, nil);
    else { gHandled = NO; return; }
    dbg(@"long press fired (up=%d down=%d) MRSend returned %d", gHeld[0], gHeld[1], (int)ok);
    haptic();
    // Re-check state shortly after the command lands.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ refreshPlaying(); });
}

static void armTimer(double delay) {
    NSUInteger g = ++gGen;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (g == gGen && !gHandled && (gHeld[0] || gHeld[1])) longPressFired();
    });
}

// Returns YES if the press-down should be swallowed (not passed to %orig).
static BOOL onDown(int idx) {
    if (gReplaying) return NO;
    dbg(@"button %s DOWN, playing=%d hasApp=%d active=%d", idx ? "vol-down" : "vol-up", (int)gPlaying, (int)gHasApp, (int)gActive);
    refreshPlaying();
    BOOL other = gHeld[1 - idx] && gSwallowed[1 - idx];
    gHeld[idx] = YES;
    gSwallowed[idx] = gActive;
    if (!gActive) return NO;
    if (!other) {
        gHandled = NO;
        gBoth = NO;
        armTimer(HOLD_DELAY);
    } else {
        gBoth = YES;
        if (!gHandled) armTimer(COMBO_DELAY);
    }
    return YES;
}

// Returns YES if the press-up should be swallowed.
// Sets *replay when a short tap must be re-injected as down+up.
static BOOL onUp(int idx, BOOL *replay) {
    *replay = NO;
    dbg(@"button %s UP, swallowed=%d handled=%d", idx ? "vol-down" : "vol-up", (int)gSwallowed[idx], (int)gHandled);
    if (gSwallowed[idx] && gBoth && !gHandled && gHeld[0] && gHeld[1]) longPressFired();
    gHeld[idx] = NO;
    BOOL wasSwallowed = gSwallowed[idx];
    gSwallowed[idx] = NO;
    if (!gHeld[0] && !gHeld[1]) { ++gGen; gBoth = NO; BOOL h = gHandled; gHandled = NO; if (!wasSwallowed) return NO; if (h) return YES; *replay = YES; return YES; }
    if (!wasSwallowed) return NO;
    if (gHandled) return YES;
    *replay = YES;
    return YES;
}

%hook SBVolumeHardwareButtonActions

- (void)volumeIncreasePressDownWithModifiers:(long long)mods {
    if (!gReplaying) gMods[0] = mods;
    if (onDown(0)) return;
    %orig;
}
- (void)volumeIncreasePressUp {
    BOOL replay; BOOL swallow = onUp(0, &replay);
    if (replay) { gReplaying = YES; [self volumeIncreasePressDownWithModifiers:gMods[0]]; gReplaying = NO; }
    if (swallow && !replay) return;
    %orig;
}
- (void)volumeDecreasePressDownWithModifiers:(long long)mods {
    if (!gReplaying) gMods[1] = mods;
    if (onDown(1)) return;
    %orig;
}
- (void)volumeDecreasePressUp {
    BOOL replay; BOOL swallow = onUp(1, &replay);
    if (replay) { gReplaying = YES; [self volumeDecreasePressDownWithModifiers:gMods[1]]; gReplaying = NO; }
    if (swallow && !replay) return;
    %orig;
}

%end

%ctor {
    void *h = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY);
    if (h) {
        MRSend         = (MRSendCommandFn)dlsym(h, "MRMediaRemoteSendCommand");
        MRGetIsPlaying = (MRGetIsPlayingFn)dlsym(h, "MRMediaRemoteGetNowPlayingApplicationIsPlaying");
        MRGetPID       = (MRGetPIDFn)dlsym(h, "MRMediaRemoteGetNowPlayingApplicationPID");
        MRRegisterFn reg = (MRRegisterFn)dlsym(h, "MRMediaRemoteRegisterForNowPlayingNotifications");
        if (reg) reg(dispatch_get_main_queue());
        [[NSNotificationCenter defaultCenter]
            addObserverForName:@"kMRMediaRemoteNowPlayingApplicationIsPlayingDidChangeNotification"
                        object:nil queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *n) { refreshPlaying(); }];
        refreshPlaying();
    }

    // Poll as a backup in case the notification never fires in SpringBoard.
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSTimer scheduledTimerWithTimeInterval:1.5 repeats:YES block:^(NSTimer *t) { refreshPlaying(); }];
    });


    // Diagnostics: visible via `log stream` / Console / oslog on the device.
    Class c = objc_getClass("SBVolumeHardwareButtonActions");
    dbg(@"class present=%d, MRSend=%d, MRGetIsPlaying=%d, MRGetPID=%d",
        c != nil, MRSend != NULL, MRGetIsPlaying != NULL, MRGetPID != NULL);
    if (c) {
        SEL sels[] = { @selector(volumeIncreasePressDownWithModifiers:), @selector(volumeIncreasePressUp),
                       @selector(volumeDecreasePressDownWithModifiers:), @selector(volumeDecreasePressUp) };
        for (int i = 0; i < 4; i++) {
            Method m = class_getInstanceMethod(c, sels[i]);
            dbg(@"%s present=%d encoding=%s", sel_getName(sels[i]), m != NULL,
                m ? method_getTypeEncoding(m) : "-");
        }
    }
}
