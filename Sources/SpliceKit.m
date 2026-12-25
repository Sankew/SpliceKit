//
//  SpliceKit.m
//  Main entry point — this is where everything starts.
//
//  The __attribute__((constructor)) at the bottom fires before FCP's main() runs.
//  From there we: set up logging, patch out crash-prone code paths (CloudContent,
//  shutdown hang), and wait for the app to finish launching. Once it does, we
//  install our menu, toolbar buttons, feature swizzles, and spin up the server.
//

#import <AVFoundation/AVFoundation.h>
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <sys/stat.h>
#include <stdio.h>
#include <unistd.h>

// The standalone bridge fixture includes only the production converter. It
// must never load the menu controller or run the dylib's launch constructor.
#ifndef SPLICEKIT_OTIO_CONVERTER_ONLY
#import "SpliceKit.h"
#import "SpliceKitMenuResolver.h"
#import "SpliceKitLua.h"
#import "SpliceKitPlugins.h"
#import "RolesBasedMixer/RoleBus.h"
#import "SpliceKitCommandPalette.h"
#import "SpliceKitDebugUI.h"
#import "SpliceKitLiveCam.h"
#import "SpliceKitURLImport.h"
#import <AppKit/AppKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <Security/Security.h>
#import <mach-o/dyld.h>
#import <dlfcn.h>
#import <math.h>
#import <signal.h>
#import <execinfo.h>
#import <time.h>
#import <setjmp.h>
#import <pthread.h>

extern NSDictionary *SpliceKit_handleTimelineAction(NSDictionary *params);
extern NSDictionary *SpliceKit_handleFCPXMLExport(NSDictionary *params);
extern NSDictionary *SpliceKit_XMLApprovedDestination(NSString *path);
extern NSDictionary *SpliceKit_reportRetainedStage(NSDictionary *result, NSString *stage);
extern NSDictionary *SpliceKit_exportFile(NSString *path, NSString *extension, id replaceExisting,
                                          NSDictionary *expectedDestination, NSTimeInterval deadline,
                                          NSString *(^prepare)(const struct stat *),
                                          NSString *(^writeFile)(NSString *),
                                          NSString *(^validate)(NSString *, NSDictionary *));
extern NSDictionary *SpliceKit_publishFCPXMLCopy(NSDictionary *snapshot, NSString *path, NSDictionary *approval);
extern void SpliceKit_removeXMLCapture(NSDictionary *snapshot);
extern NSDictionary *SpliceKit_captureImportDestination(void);
extern NSDictionary *SpliceKit_handleFCPXMLImport(NSDictionary *params);
extern BOOL SpliceKit_FCPXMLReferencesValid(NSXMLDocument *document);
extern CMTime SpliceKit_FCPXMLTime(NSString *value);
extern NSDictionary *SpliceKit_handleProjectOpen(NSDictionary *params);
extern void SpliceKit_installMixerSkimHooks(void);
extern void SpliceKitURLImport_bootstrapAtLaunchPhase(NSString *phase);
extern void SpliceKitVP9_Bootstrap(void);

#pragma mark - Logging
//
// We log to both NSLog (shows up in Console.app) and a file on disk.
// The file is invaluable for debugging crashes that happened while you
// weren't looking at Console — just `cat ~/Library/Logs/SpliceKit/splicekit.log`.
//

static NSString *sLogPath = nil;
static NSFileHandle *sLogHandle = nil;
static dispatch_queue_t sLogQueue = nil;
static int sLogFD = -1;

static NSString *SpliceKit_logTimestamp(void) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);

    struct tm localTime;
    localtime_r(&ts.tv_sec, &localTime);

    char buffer[32];
    strftime(buffer, sizeof(buffer), "%H:%M:%S", &localTime);
    return [NSString stringWithFormat:@"%s.%03ld", buffer, ts.tv_nsec / 1000000L];
}

static void SpliceKit_initLogging(void) {
    sLogQueue = dispatch_queue_create("com.splicekit.log", DISPATCH_QUEUE_SERIAL);

    NSString *logDir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/SpliceKit"];
    [[NSFileManager defaultManager] createDirectoryAtPath:logDir withIntermediateDirectories:YES attributes:nil error:nil];
    sLogPath = [logDir stringByAppendingPathComponent:@"splicekit.log"];

    // Rotate: keep the previous launch's log so crash-on-startup is diagnosable.
    // splicekit.log -> splicekit.previous.log (overwrite), then start fresh.
    NSString *prevPath = [logDir stringByAppendingPathComponent:@"splicekit.previous.log"];
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm removeItemAtPath:prevPath error:nil];
    [fm moveItemAtPath:sLogPath toPath:prevPath error:nil];

    [fm createFileAtPath:sLogPath contents:nil attributes:nil];
    sLogHandle = [NSFileHandle fileHandleForWritingAtPath:sLogPath];
    [sLogHandle seekToEndOfFile];
    sLogFD = [sLogHandle fileDescriptor];
}

void SpliceKit_log(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);

    BOOL includeThreadInfo = [[NSUserDefaults standardUserDefaults] boolForKey:@"LogThread"];
    NSString *threadLabel = @"";
    if (includeThreadInfo) {
        NSThread *thread = [NSThread currentThread];
        NSString *name = thread.isMainThread ? @"main" : thread.name;
        if (name.length == 0) {
            name = [NSString stringWithFormat:@"%p", thread];
        }
        threadLabel = [NSString stringWithFormat:@"[%@] ", name];
    }

    NSString *consolePrefix = threadLabel.length
        ? [NSString stringWithFormat:@"[SpliceKit] %@", threadLabel]
        : @"[SpliceKit] ";
    NSLog(@"%@%@", consolePrefix, message);

    // Append to log file on a serial queue so we don't block the caller
    if (sLogHandle && sLogQueue) {
        NSString *timestamp = SpliceKit_logTimestamp();
        NSString *line = [NSString stringWithFormat:@"[%@] [SpliceKit] %@%@\n",
                          timestamp, threadLabel, message];
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        dispatch_async(sLogQueue, ^{
            [sLogHandle writeData:data];
            [sLogHandle synchronizeFile];
        });
    }

}

#pragma mark - Startup Diagnostics
//
// Track swizzle results, capture crashes, and collect system info so that
// user bug reports include everything we need to diagnose remotely.
//

// Swizzle result tracker — records every swizzle attempt and outcome so
// bridge_status can report exactly which patches are active.
static NSMutableDictionary *sSwizzleResults = nil;

static void SpliceKit_trackSwizzle(NSString *name, BOOL success) {
    if (!sSwizzleResults) {
        sSwizzleResults = [NSMutableDictionary new];
    }
    sSwizzleResults[name] = @(success);
}

NSDictionary *SpliceKit_getSwizzleResults(void) {
    return sSwizzleResults ? [sSwizzleResults copy] : @{};
}

static NSString *SpliceKit_swizzleStateDescription(NSString *name) {
    NSNumber *value = sSwizzleResults[name];
    if (!value) return @"unset";
    return value.boolValue ? @"YES" : @"NO";
}

static void SpliceKit_logCloudContentGuardSummary(NSString *phase) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    BOOL firstLaunchDone = [defaults boolForKey:@"CloudContentFirstLaunchCompleted"];
    BOOL cloudContentDisabled = [defaults boolForKey:@"FFCloudContentDisabled"];
    SpliceKit_log(@"CloudContent guard (%@): firstLaunch=%@ disabled=%@ featureFlag=%@ firstLaunchFlag=%@ catalogUpdate=%@ catalogEnabled=%@ catalogSubscription=%@ activeListener=%@ helper=%@ helperCompletion=%@",
                  phase,
                  firstLaunchDone ? @"YES" : @"NO",
                  cloudContentDisabled ? @"YES" : @"NO",
                  SpliceKit_swizzleStateDescription(@"CloudContentFeatureFlag.isEnabled"),
                  SpliceKit_swizzleStateDescription(@"CloudContentFeatureFlag.shouldShowFirstLaunchExperience"),
                  SpliceKit_swizzleStateDescription(@"CloudContentCatalog.updateCatalogAndRegistry"),
                  SpliceKit_swizzleStateDescription(@"CloudContentCatalog.isCloudContentEnabled"),
                  SpliceKit_swizzleStateDescription(@"CloudContentCatalog.isRunningSubscriptionApp"),
                  SpliceKit_swizzleStateDescription(@"CloudContentCatalog.activeListener"),
                  SpliceKit_swizzleStateDescription(@"CloudContentFirstLaunchHelper.setupAndPresent"),
                  SpliceKit_swizzleStateDescription(@"CloudContentFirstLaunchHelper.setupAndPresent(completion:)"));
}

// Global uncaught exception handler — logs the exception and full stack trace
// to the log file BEFORE the process terminates. Apple's crash reporter doesn't
// capture our log, so this is the last chance to write diagnostic info.
static NSUncaughtExceptionHandler *sPreviousExceptionHandler = nil;

static void SpliceKit_uncaughtExceptionHandler(NSException *exception) {
    SpliceKit_log(@"!!! UNCAUGHT EXCEPTION !!!");
    SpliceKit_log(@"Name: %@", exception.name);
    SpliceKit_log(@"Reason: %@", exception.reason);
    NSArray *symbols = [exception callStackSymbols];
    for (NSString *frame in symbols) {
        SpliceKit_log(@"  %@", frame);
    }
    SpliceKit_log(@"UserInfo: %@", exception.userInfo);

    // SpliceKit_log queues file writes on sLogQueue. Wait for those to land before
    // the process dies; the timeout avoids a deadlock if the exception was raised
    // on the log queue itself.
    if (sLogQueue) {
        dispatch_semaphore_t drained = dispatch_semaphore_create(0);
        dispatch_async(sLogQueue, ^{ dispatch_semaphore_signal(drained); });
        dispatch_semaphore_wait(drained, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(NSEC_PER_SEC / 2)));
    }

    // Flush log synchronously so it hits disk before we die
    if (sLogHandle) {
        [sLogHandle synchronizeFile];
    }

    // Forward to previous handler if one was installed
    if (sPreviousExceptionHandler) {
        sPreviousExceptionHandler(exception);
    }
}

// Signal handler for fatal signals — captures stack trace to log file.
// Handles SIGTRAP (CloudKit entitlement crashes), SIGABRT, SIGSEGV, SIGBUS.
static void SpliceKit_signalHandler(int sig) {
    const char *sigName = "UNKNOWN";
    switch (sig) {
        case SIGTRAP:  sigName = "SIGTRAP";  break;
        case SIGABRT:  sigName = "SIGABRT";  break;
        case SIGSEGV:  sigName = "SIGSEGV";  break;
        case SIGBUS:   sigName = "SIGBUS";   break;
    }

    // Can't use SpliceKit_log (not async-signal-safe), write directly.
    if (sLogFD >= 0) {
        void *frames[64];
        int count = backtrace(frames, 64);
        char **symbols = backtrace_symbols(frames, count);

        char header[256];
        snprintf(header, sizeof(header),
                 "\n!!! FATAL SIGNAL: %s (signal %d) !!!\nStack trace:\n", sigName, sig);
        write(sLogFD, header, strlen(header));

        if (symbols) {
            for (int i = 0; i < count; i++) {
                write(sLogFD, "  ", 2);
                write(sLogFD, symbols[i], strlen(symbols[i]));
                write(sLogFD, "\n", 1);
            }
            free(symbols);
        }
        fsync(sLogFD);
    }

    // Re-raise with default handler so macOS crash reporter also gets it
    signal(sig, SIG_DFL);
    raise(sig);
}

static void SpliceKit_installCrashHandlers(void) {
    sPreviousExceptionHandler = NSGetUncaughtExceptionHandler();
    NSSetUncaughtExceptionHandler(SpliceKit_uncaughtExceptionHandler);

    signal(SIGTRAP, SpliceKit_signalHandler);
    signal(SIGABRT, SpliceKit_signalHandler);
    signal(SIGSEGV, SpliceKit_signalHandler);
    signal(SIGBUS,  SpliceKit_signalHandler);
}

// Dump applied entitlements — critical for diagnosing signing issues
static void SpliceKit_logEntitlements(void) {
    SecTaskRef task = SecTaskCreateFromSelf(kCFAllocatorDefault);
    if (!task) {
        SpliceKit_log(@"Entitlements: could not create SecTask");
        return;
    }

    // Check the specific entitlements we care about
    struct { const char *key; const char *label; } checks[] = {
        {"com.apple.security.app-sandbox",                        "sandbox"},
        {"com.apple.security.cs.disable-library-validation",      "no-lib-val"},
        {"com.apple.security.cs.allow-dyld-environment-variables","dyld-env"},
        {"com.apple.security.get-task-allow",                     "task-allow"},
        {"com.apple.developer.icloud-services",                   "icloud"},
    };

    NSMutableArray *parts = [NSMutableArray new];
    for (int i = 0; i < 5; i++) {
        CFTypeRef val = SecTaskCopyValueForEntitlement(
            task, (__bridge CFStringRef)@(checks[i].key), NULL);
        if (val) {
            [parts addObject:[NSString stringWithFormat:@"%s=%@",
                              checks[i].label, (__bridge id)val]];
            CFRelease(val);
        }
    }
    CFRelease(task);

    if (parts.count > 0) {
        SpliceKit_log(@"Entitlements: %@", [parts componentsJoinedByString:@", "]);
    } else {
        SpliceKit_log(@"Entitlements: none detected (unsigned or missing)");
    }
}

// Log all loaded Mach-O images from FCP's app bundle (not system frameworks)
// to identify which FCP frameworks are present — useful for version differences.
static void SpliceKit_logLoadedFrameworks(void) {
    uint32_t count = _dyld_image_count();
    NSString *appPath = [[NSBundle mainBundle] bundlePath];
    NSMutableArray *fcpFrameworks = [NSMutableArray new];

    for (uint32_t i = 0; i < count; i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name) continue;
        NSString *path = @(name);
        if ([path hasPrefix:appPath] && [path containsString:@".framework"]) {
            // Extract framework name from path
            NSString *fw = [[path lastPathComponent] stringByDeletingPathExtension];
            if (!fw) fw = [path lastPathComponent];
            [fcpFrameworks addObject:fw];
        }
    }

    [fcpFrameworks sortUsingSelector:@selector(compare:)];
    SpliceKit_log(@"FCP frameworks loaded (%lu): %@",
                  (unsigned long)fcpFrameworks.count,
                  [fcpFrameworks componentsJoinedByString:@", "]);
}

// Measure and log startup timing for each phase
static CFAbsoluteTime sConstructorStart = 0;
static CFAbsoluteTime sWillLaunchTime = 0;
static CFAbsoluteTime sDidLaunchTime = 0;
static CFAbsoluteTime sServerReadyTime = 0;

void SpliceKit_markServerReady(void) {
    sServerReadyTime = CFAbsoluteTimeGetCurrent();
    double total = sServerReadyTime - sConstructorStart;
    double toLaunch = sDidLaunchTime - sConstructorStart;
    double toServer = sServerReadyTime - sDidLaunchTime;
    SpliceKit_log(@"Startup timing: constructor->launch=%.2fs, launch->server=%.2fs, total=%.2fs",
                  toLaunch, toServer, total);
}

#pragma mark - Socket Path
//
// FCP runs in a partial sandbox. Our entitlements grant read-write to "/",
// so /tmp usually works. But on some setups it doesn't — the sandbox silently
// denies the write. We probe for it and fall back to the app's cache dir.
//

static char sSocketPath[1024] = {0};

const char *SpliceKit_getSocketPath(void) {
    if (sSocketPath[0] != '\0') return sSocketPath;

    NSString *path = @"/tmp/splicekit.sock";

    // Quick write test to see if the sandbox lets us use /tmp
    NSString *testPath = @"/tmp/splicekit_test";
    BOOL canWrite = [[NSFileManager defaultManager] createFileAtPath:testPath
                                                            contents:[@"test" dataUsingEncoding:NSUTF8StringEncoding]
                                                          attributes:nil];
    if (canWrite) {
        [[NSFileManager defaultManager] removeItemAtPath:testPath error:nil];
    } else {
        // /tmp blocked — use the container instead
        NSString *cacheDir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/SpliceKit"];
        [[NSFileManager defaultManager] createDirectoryAtPath:cacheDir withIntermediateDirectories:YES attributes:nil error:nil];
        path = [cacheDir stringByAppendingPathComponent:@"splicekit.sock"];
        SpliceKit_log(@"Using fallback socket path: %@", path);
    }

    strncpy(sSocketPath, [path UTF8String], sizeof(sSocketPath) - 1);
    return sSocketPath;
}

#pragma mark - Cached Class References
//
// We look these up once and stash them globally. Most of these come from Flexo.framework
// (FCP's core editing engine). If Apple renames them in a future version, the compatibility
// check below will tell us exactly which ones are missing.
//

Class SpliceKit_FFAnchoredTimelineModule = nil;
Class SpliceKit_FFAnchoredSequence = nil;
Class SpliceKit_FFLibrary = nil;
Class SpliceKit_FFLibraryDocument = nil;
Class SpliceKit_FFEditActionMgr = nil;
Class SpliceKit_FFModelDocument = nil;
Class SpliceKit_FFPlayer = nil;
Class SpliceKit_FFActionContext = nil;
Class SpliceKit_PEAppController = nil;
Class SpliceKit_PEDocument = nil;

#pragma mark - Compatibility Check

// Runs after FCP finishes loading all its frameworks.
// Looks up each critical class by name and caches the reference.
// If something's missing, we log it but keep going — partial functionality
// is better than no functionality.
static void SpliceKit_checkCompatibility(void) {
    NSDictionary *info = [[NSBundle mainBundle] infoDictionary];
    NSString *version = info[@"CFBundleShortVersionString"];
    NSString *build = info[@"CFBundleVersion"];
    SpliceKit_log(@"FCP version %@ (build %@)", version, build);

    struct { const char *name; Class *ref; } classes[] = {
        {"FFAnchoredTimelineModule", &SpliceKit_FFAnchoredTimelineModule},
        {"FFAnchoredSequence",       &SpliceKit_FFAnchoredSequence},
        {"FFLibrary",                &SpliceKit_FFLibrary},
        {"FFLibraryDocument",        &SpliceKit_FFLibraryDocument},
        {"FFEditActionMgr",          &SpliceKit_FFEditActionMgr},
        {"FFModelDocument",          &SpliceKit_FFModelDocument},
        {"FFPlayer",                 &SpliceKit_FFPlayer},
        {"FFActionContext",          &SpliceKit_FFActionContext},
        {"PEAppController",         &SpliceKit_PEAppController},
        {"PEDocument",              &SpliceKit_PEDocument},
    };

    int found = 0, total = sizeof(classes) / sizeof(classes[0]);
    for (int i = 0; i < total; i++) {
        *classes[i].ref = objc_getClass(classes[i].name);
        if (*classes[i].ref) {
            // Log the method count as a quick sanity check — if it's wildly
            // different from what we expect, the class might have been gutted
            unsigned int methodCount = 0;
            Method *methods = class_copyMethodList(*classes[i].ref, &methodCount);
            free(methods);
            SpliceKit_log(@"  OK: %s (%u methods)", classes[i].name, methodCount);
            found++;
        } else {
            SpliceKit_log(@"  MISSING: %s", classes[i].name);
        }
    }
    SpliceKit_log(@"Class check: %d/%d found", found, total);
}

#pragma mark - SpliceKit Menu
//
// We add our own top-level "SpliceKit" menu to FCP's menu bar, right before Help.
// It has entries for the transcript editor, command palette, and a submenu of
// toggleable options (effect drag, pinch zoom, etc).
//

@interface SpliceKitMenuController : NSObject <NSMenuDelegate>
+ (instancetype)shared;
- (void)toggleTranscriptPanel:(id)sender;
- (void)toggleCaptionPanel:(id)sender;
- (void)toggleLiveCamPanel:(id)sender;
- (void)toggleSections:(id)sender;
- (void)toggleOverviewBar:(id)sender;
- (void)toggleCommandPalette:(id)sender;
- (void)toggleLuaPanel:(id)sender;
- (void)runLuaScript:(id)sender;
- (void)openLuaScriptsFolder:(id)sender;
- (void)toggleEffectDragAsAdjustmentClip:(id)sender;
- (void)toggleViewerPinchZoom:(id)sender;
- (void)toggleVideoOnlyKeepsAudioDisabled:(id)sender;
- (void)toggleSuppressAutoImport:(id)sender;
- (void)toggleTimelinePerformanceMode:(id)sender;
- (void)editLLadder:(id)sender;
- (void)editJLadder:(id)sender;
- (void)setDefaultConformFit:(id)sender;
- (void)setDefaultConformFill:(id)sender;
- (void)setDefaultConformNone:(id)sender;
- (void)openSecondaryTimeline:(id)sender;
- (void)syncSecondaryTimelineRoot:(id)sender;
- (void)openSelectedInSecondaryTimeline:(id)sender;
- (void)focusPrimaryTimeline:(id)sender;
- (void)focusSecondaryTimeline:(id)sender;
- (void)closeSecondaryTimeline:(id)sender;
- (void)toggleSecondaryBrowser:(id)sender;
- (void)toggleSecondaryTimelineIndex:(id)sender;
- (void)toggleSecondaryAudioMeters:(id)sender;
- (void)toggleSecondaryEffectsBrowser:(id)sender;
- (void)toggleSecondaryTransitionsBrowser:(id)sender;
- (void)toggleMixerPanel:(id)sender;
- (void)toggleMuteAudio:(id)sender;
- (void)exportOTIO:(id)sender;
- (void)importOTIO:(id)sender;
- (void)toggleLiveCamPanel:(id)sender;
- (void)updateLiveCamToolbarButtonState:(BOOL)active;
- (void)toggleVisionProPanel:(id)sender;
@property (nonatomic, weak) NSButton *toolbarButton;
@property (nonatomic, weak) NSButton *paletteToolbarButton;
@property (nonatomic, weak) NSButton *liveCamToolbarButton;
@property (nonatomic, strong) NSMenu *luaScriptsMenu;
@end

@implementation SpliceKitMenuController

+ (instancetype)shared {
    static SpliceKitMenuController *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ instance = [[self alloc] init]; });
    return instance;
}

// Updates, repair and MCP setup live in the installer app, which opens straight
// into Final Cut Pro unless it is asked for its window.
- (void)openSpliceKitSettings:(id)sender {
    NSURL *app = [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:@"io.github.sankew.SpliceKit"];
    void (^failed)(NSString *) = ^(NSString *detail) {
        NSAlert *alert = [NSAlert new];
        alert.messageText = @"SpliceKit couldn’t be opened";
        alert.informativeText = detail;
        [alert runModal];
    };
    if (!app) {
        failed(@"Put SpliceKit.app in your Applications folder, then try again.");
        return;
    }
    NSWorkspaceOpenConfiguration *configuration = [NSWorkspaceOpenConfiguration configuration];
    configuration.arguments = @[@"--settings"];
    [NSWorkspace.sharedWorkspace openApplicationAtURL:app configuration:configuration
        completionHandler:^(NSRunningApplication *opened, NSError *error) {
            if (error) dispatch_async(dispatch_get_main_queue(), ^{ failed(error.localizedDescription); });
        }];
}

- (void)toggleTranscriptPanel:(id)sender {
    Class panelClass = objc_getClass("SpliceKitTranscriptPanel");
    if (!panelClass) {
        SpliceKit_log(@"SpliceKitTranscriptPanel class not found");
        return;
    }
    id panel = ((id (*)(id, SEL))objc_msgSend)((id)panelClass, @selector(sharedPanel));
    BOOL visible = ((BOOL (*)(id, SEL))objc_msgSend)(panel, @selector(isVisible));
    if (visible) {
        ((void (*)(id, SEL))objc_msgSend)(panel, @selector(hidePanel));
    } else {
        ((void (*)(id, SEL))objc_msgSend)(panel, @selector(showPanel));
    }
    // Update toolbar button pressed state
    BOOL nowVisible = !visible;
    [self updateToolbarButtonState:nowVisible];
}

- (void)toggleCaptionPanel:(id)sender {
    Class panelClass = objc_getClass("SpliceKitCaptionPanel");
    if (!panelClass) {
        SpliceKit_log(@"SpliceKitCaptionPanel class not found");
        return;
    }
    id panel = ((id (*)(id, SEL))objc_msgSend)((id)panelClass, @selector(sharedPanel));
    BOOL visible = ((BOOL (*)(id, SEL))objc_msgSend)(panel, @selector(isVisible));
    if (visible) {
        ((void (*)(id, SEL))objc_msgSend)(panel, @selector(hidePanel));
    } else {
        ((void (*)(id, SEL))objc_msgSend)(panel, @selector(showPanel));
    }
}

- (void)toggleMixerPanel:(id)sender {
    Class panelClass = objc_getClass("SpliceKitMixerPanel");
    if (!panelClass) {
        SpliceKit_log(@"SpliceKitMixerPanel class not found");
        return;
    }
    id panel = ((id (*)(id, SEL))objc_msgSend)((id)panelClass, @selector(sharedPanel));
    BOOL visible = ((BOOL (*)(id, SEL))objc_msgSend)(panel, @selector(isVisible));
    if (visible) {
        ((void (*)(id, SEL))objc_msgSend)(panel, @selector(hidePanel));
    } else {
        ((void (*)(id, SEL))objc_msgSend)(panel, @selector(showPanel));
    }
}

- (void)toggleLiveCamPanel:(id)sender {
    Class panelClass = objc_getClass("SpliceKitLiveCamPanel");
    if (!panelClass) {
        SpliceKit_log(@"SpliceKitLiveCamPanel class not found");
        return;
    }
    id panel = ((id (*)(id, SEL))objc_msgSend)((id)panelClass, @selector(sharedPanel));
    BOOL visible = ((BOOL (*)(id, SEL))objc_msgSend)(panel, @selector(isVisible));
    if (visible) {
        ((void (*)(id, SEL))objc_msgSend)(panel, @selector(hidePanel));
    } else {
        ((void (*)(id, SEL))objc_msgSend)(panel, @selector(showPanel));
    }
    [self updateLiveCamToolbarButtonState:!visible];
}

- (void)toggleVisionProPanel:(id)sender {
    Class panelClass = objc_getClass("SpliceKitVisionProPanel");
    if (!panelClass) {
        SpliceKit_log(@"SpliceKitVisionProPanel class not found");
        return;
    }
    id panel = ((id (*)(id, SEL))objc_msgSend)((id)panelClass, @selector(sharedPanel));
    ((void (*)(id, SEL))objc_msgSend)(panel, @selector(togglePanel));
}

- (void)toggleCommandPalette:(id)sender {
    [[SpliceKitCommandPalette sharedPalette] togglePalette];
}

- (void)toggleLuaPanel:(id)sender {
    Class panelClass = objc_getClass("SpliceKitLuaPanel");
    if (!panelClass) {
        SpliceKit_log(@"SpliceKitLuaPanel class not found");
        return;
    }
    id panel = ((id (*)(id, SEL))objc_msgSend)((id)panelClass, @selector(sharedPanel));
    BOOL visible = ((BOOL (*)(id, SEL))objc_msgSend)(panel, @selector(isVisible));
    if (visible) {
        ((void (*)(id, SEL))objc_msgSend)(panel, @selector(hidePanel));
    } else {
        ((void (*)(id, SEL))objc_msgSend)(panel, @selector(showPanel));
    }
}

- (void)toggleSections:(id)sender {
    // Toggle the sections bar. If it's visible, hide it. If hidden, show it
    // (loading saved sections from the current project if available).
    NSDictionary *state = SpliceKit_handleSectionsGet(@{});
    BOOL installed = [state[@"installed"] boolValue];
    if (installed) {
        SpliceKit_handleSectionsHide(@{});
    } else {
        SpliceKit_handleSectionsShow(@{});
    }
}

- (void)toggleOverviewBar:(id)sender {
    SpliceKit_setTimelineOverviewBarEnabled(!SpliceKit_isTimelineOverviewBarEnabled());
}

- (void)toggleTimelinePerformanceMode:(id)sender {
    SpliceKit_setTimelinePerformanceModeEnabled(!SpliceKit_isTimelinePerformanceModeEnabled());
}

- (void)toggleMuteAudio:(id)sender {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        SpliceKit_handleTimelineAction(@{@"action": @"toggleMuteAudio"});
    });
}

#endif

#pragma mark - OpenTimelineIO Native Conversion

// ---- OTIO → FCPXML helpers ----

static NSString *otio_esc(id value) {
    if (!value || value == (id)kCFNull) return @"";
    NSString *str = [value isKindOfClass:[NSString class]] ? value : [value description];
    NSMutableString *s = [str mutableCopy];
    [s replaceOccurrencesOfString:@"&" withString:@"&amp;" options:0 range:NSMakeRange(0, s.length)];
    [s replaceOccurrencesOfString:@"<" withString:@"&lt;" options:0 range:NSMakeRange(0, s.length)];
    [s replaceOccurrencesOfString:@">" withString:@"&gt;" options:0 range:NSMakeRange(0, s.length)];
    [s replaceOccurrencesOfString:@"\"" withString:@"&quot;" options:0 range:NSMakeRange(0, s.length)];
    return s;
}

// OTIO RationalTime is a count in its own rate. Keep exact rational seconds
// across edits, including audio sample positions and NTSC rate aliases.
static CMTime otio_frameDuration(double rate) {
    if (!isfinite(rate) || rate <= 0 || rate > INT32_MAX) return kCMTimeInvalid;
    for (NSNumber *base in @[@24000, @30000, @48000, @60000, @120000]) {
        if (fabs(rate - base.doubleValue / 1001.0) <= 0.0005 ||
            (base.intValue == 24000 && rate == 23.98))
            return CMTimeMake(1001, base.intValue);
    }
    if (rate != round(rate)) return kCMTimeInvalid;
    if (rate <= 240) return CMTimeMake(100, (int32_t)rate * 100);
    return CMTimeMake(1, (int32_t)rate);
}

static BOOL otio_exact(CMTime t) {
    return CMTIME_IS_NUMERIC(t) && t.timescale > 0 && !(t.flags & kCMTimeFlags_HasBeenRounded);
}

static CMTime otio_readTime(NSDictionary *rt) {
    if (![rt isKindOfClass:NSDictionary.class]) return kCMTimeInvalid;
    NSNumber *count = rt[@"value"], *rate = rt[@"rate"];
    if (![count isKindOfClass:NSNumber.class] || ![rate isKindOfClass:NSNumber.class] ||
        CFGetTypeID((__bridge CFTypeRef)count) == CFBooleanGetTypeID() ||
        CFGetTypeID((__bridge CFTypeRef)rate) == CFBooleanGetTypeID()) return kCMTimeInvalid;
    CMTime unit = otio_frameDuration(rate.doubleValue);
    double frames = count.doubleValue;
    if (!otio_exact(unit) || !isfinite(frames) || fabs(frames) >= 0x1p53) return kCMTimeInvalid;
    // Fractional frame positions are common for sound. Preserve decimal
    // subframes when representable, never silently round one to a video frame.
    int64_t factor = 1;
    while (frames != round(frames) && factor < 1000000) {
        factor *= 10;
        frames = count.doubleValue * factor;
    }
    if (fabs(frames - round(frames)) > 1e-7 || fabs(frames) >= 0x1p53) return kCMTimeInvalid;
    int64_t ticks;
    if (__builtin_mul_overflow((int64_t)round(frames), unit.value, &ticks)) return kCMTimeInvalid;
    int64_t scale = (int64_t)unit.timescale * factor;
    if (factor > 1) {
        int64_t a = llabs(ticks), b = scale;
        while (b) { int64_t r = a % b; a = b; b = r; }
        ticks /= a;
        scale /= a;
    }
    return scale <= INT32_MAX ? CMTimeMake(ticks, (int32_t)scale) : kCMTimeInvalid;
}

static NSString *otio_seconds(CMTime t, int32_t preferredScale) {
    if (!otio_exact(t)) return nil;
    if (!t.value) return @"0s";
    if (preferredScale > 0 && t.timescale != preferredScale) {
        CMTime scaled = CMTimeConvertScale(t, preferredScale, kCMTimeRoundingMethod_Default);
        if (otio_exact(scaled)) t = scaled;
    }
    if (t.timescale == 1) return [NSString stringWithFormat:@"%llds", t.value];
    return [NSString stringWithFormat:@"%lld/%ds", t.value, t.timescale];
}

static id otio_reject(NSString **error, NSString *reason) {
    if (error) *error = reason;
    return nil;
}

/// Get the media reference from an OTIO Clip dict.
static NSDictionary *otio_mediaRef(NSDictionary *clip) {
    NSDictionary *refs = clip[@"media_references"];
    NSString *key = clip[@"active_media_reference_key"] ?: @"DEFAULT_MEDIA";
    NSDictionary *ref = refs[key];
    if (!ref && !refs.count && !clip[@"active_media_reference_key"]) ref = clip[@"media_reference"];
    return ref;
}

/// Check if a media reference is a usable external file.
static BOOL otio_isExternal(NSDictionary *ref) {
    NSString *schema = ref[@"OTIO_SCHEMA"] ?: @"";
    NSString *target = ref[@"target_url"];
    return [schema hasPrefix:@"ExternalReference."] && [target isKindOfClass:NSString.class] && target.length;
}

/// Normalize OTIO media references to valid FCPXML URLs.
/// Some producers write absolute POSIX paths into target_url even though FCPXML
/// expects URL strings. FCP can silently drop clips when these are not encoded.
static NSString *otio_mediaSrcURL(NSString *targetURL) {
    if (!targetURL || targetURL.length == 0) return @"";
    if ([targetURL containsString:@"://"]) return targetURL;
    if ([targetURL hasPrefix:@"/"]) {
        return [NSURL fileURLWithPath:targetURL].absoluteString;
    }
    return targetURL;
}

/// Return FCPXML-specific metadata using either the modern upstream key ("fcpx")
/// or the older contrib adapter namespace ("fcpx_xml").
static NSDictionary *otio_fcpxMeta(NSDictionary *obj) {
    NSDictionary *metadata = [obj[@"metadata"] isKindOfClass:[NSDictionary class]] ? obj[@"metadata"] : @{};
    NSDictionary *fcpx = [metadata[@"fcpx"] isKindOfClass:[NSDictionary class]] ? metadata[@"fcpx"] : nil;
    if (fcpx) return fcpx;
    NSDictionary *fcpxXml = [metadata[@"fcpx_xml"] isKindOfClass:[NSDictionary class]] ? metadata[@"fcpx_xml"] : nil;
    return fcpxXml ?: @{};
}

static NSDictionary *otio_dict(id value) {
    return [value isKindOfClass:[NSDictionary class]] ? value : nil;
}

static NSArray *otio_array(id value) {
    return [value isKindOfClass:[NSArray class]] ? value : nil;
}

static NSString *otio_string(id value) {
    if (!value || value == (id)kCFNull) return nil;
    return [value isKindOfClass:[NSString class]] ? value : [value description];
}

/// Read values from both SpliceKit's older flat metadata and PR #7's
/// structured metadata shape, e.g. fcpx.asset.attrs.uid or fcpx.effect.resource.uid.
static id otio_fcpxNestedValue(NSDictionary *meta, NSString *section, NSString *key) {
    id flat = meta[key];
    if (flat) return flat;
    NSDictionary *sectionDict = otio_dict(meta[section]);
    id sectionValue = sectionDict[key];
    if (sectionValue) return sectionValue;
    NSDictionary *attrs = otio_dict(sectionDict[@"attrs"]);
    id attrValue = attrs[key];
    if (attrValue) return attrValue;
    NSDictionary *resource = otio_dict(sectionDict[@"resource"]);
    return resource[key];
}

static NSString *otio_fcpxAssetValue(NSDictionary *meta, NSString *key) {
    return otio_string(otio_fcpxNestedValue(meta, @"asset", key));
}

static NSArray *otio_fcpxAssetMediaReps(NSDictionary *meta) {
    NSArray *mediaReps = otio_array(meta[@"media_reps"]);
    if (mediaReps) return mediaReps;
    NSDictionary *asset = otio_dict(meta[@"asset"]);
    return otio_array(asset[@"media_reps"]) ?: @[];
}

// Normalise file:/// URLs and POSIX paths without consulting the filesystem.
// A proxy or a stale original from another take cannot identify the active media.
static BOOL otio_sameMedia(NSString *src, NSString *target) {
    if (![src isKindOfClass:NSString.class] || !src.length) return NO;
    NSURL *a = [NSURL URLWithString:otio_mediaSrcURL(src)], *b = [NSURL URLWithString:target];
    if (!a.isFileURL || !b.isFileURL) return [src isEqual:target];
    NSString *hostA = a.host.length ? a.host.lowercaseString : @"localhost";
    NSString *hostB = b.host.length ? b.host.lowercaseString : @"localhost";
    return [hostA isEqual:hostB] && [a.URLByStandardizingPath.path isEqual:b.URLByStandardizingPath.path];
}

static NSString *otio_fcpxEffectRef(NSDictionary *meta) {
    return otio_string(
        meta[@"ref"] ?:
        otio_dict(meta[@"attrs"])[@"ref"] ?:
        otio_dict(meta[@"resource"])[@"id"] ?:
        otio_fcpxNestedValue(meta, @"effect", @"ref")
    );
}

static NSString *otio_fcpxEffectUID(NSDictionary *meta) {
    return otio_string(
        meta[@"uid"] ?:
        otio_dict(meta[@"resource"])[@"uid"] ?:
        otio_fcpxNestedValue(meta, @"effect", @"uid")
    );
}

static NSString *otio_fcpxEffectName(NSDictionary *effect, NSDictionary *meta) {
    if ([otio_string(effect[@"effect_name"]) length]) return otio_string(effect[@"effect_name"]);
    if ([otio_string(effect[@"name"]) length]) return otio_string(effect[@"name"]);
    return otio_string(
        meta[@"name"] ?:
        otio_dict(meta[@"resource"])[@"name"] ?:
        otio_fcpxNestedValue(meta, @"effect", @"name")
    ) ?: @"";
}

// A filter's domain belongs to the occurrence. Check every declaration
// before choosing either the XML element or the shared resource key.
static NSString *otio_filterElement(NSDictionary *meta) {
    NSDictionary *nested = otio_dict(meta[@"effect"]);
    NSString *element = nil;
    for (NSDictionary *fields in @[meta, otio_dict(meta[@"attrs"]) ?: @{}, nested ?: @{},
                                    otio_dict(nested[@"attrs"]) ?: @{}, otio_dict(nested[@"resource"]) ?: @{}]) {
        for (NSString *key in @[@"element", @"type"]) {
            id value = fields[key];
            if (!value) continue;
            NSString *kind = nil;
            if ([value isEqual:@"audio"] || [value isEqual:@"filter-audio"]) kind = @"filter-audio";
            if ([value isEqual:@"video"] || [value isEqual:@"filter-video"]) kind = @"filter-video";
            if (!kind || (element && ![element isEqual:kind])) return nil;
            element = kind;
        }
    }
    return element ?: @"filter-video";
}

// OTIO can default enabled to true even for a preserved bypassed FCPXML
// occurrence. Either bypass keeps it off. Reject unknown flag encodings.
static NSNumber *otio_effectEnabled(NSDictionary *effect, NSDictionary *meta) {
    NSDictionary *nested = otio_dict(meta[@"effect"]);
    BOOL enabled = YES;
    for (NSDictionary *fields in @[effect, meta, otio_dict(meta[@"attrs"]) ?: @{}, nested ?: @{},
                                    otio_dict(nested[@"attrs"]) ?: @{}]) {
        id value = fields[@"enabled"];
        if (!value || [value isEqual:@YES] || [value isEqual:@"1"] || [value isEqual:@"true"]) continue;
        if ([value isEqual:@NO] || [value isEqual:@"0"] || [value isEqual:@"false"]) enabled = NO;
        else return nil;
    }
    return @(enabled);
}

static id otio_fcpxEffectParams(NSDictionary *meta) {
    return meta[@"params"] ?: otio_fcpxNestedValue(meta, @"effect", @"params");
}

static void otio_appendParams(NSMutableString *xml, id params, NSString *indent) {
    if ([params isKindOfClass:[NSDictionary class]]) {
        for (NSString *pName in (NSDictionary *)params) {
            [xml appendFormat:@"%@<param name=\"%@\" value=\"%@\"/>",
                indent, otio_esc(pName), otio_esc([(NSDictionary *)params objectForKey:pName])];
        }
        return;
    }

    if (![params isKindOfClass:[NSArray class]]) return;
    for (NSDictionary *param in (NSArray *)params) {
        if (![param isKindOfClass:[NSDictionary class]]) continue;
        NSMutableString *attrs = [NSMutableString string];
        for (NSString *key in param) {
            id val = param[key];
            if (!val || val == (id)kCFNull) continue;
            [attrs appendFormat:@" %@=\"%@\"", key, otio_esc(val)];
        }
        if (attrs.length > 0) {
            [xml appendFormat:@"%@<param%@/>", indent, attrs];
        }
    }
}

/// Return GeneratorReference parameters if present.
static NSDictionary *otio_generatorParams(NSDictionary *ref) {
    NSDictionary *params = [ref[@"parameters"] isKindOfClass:[NSDictionary class]] ? ref[@"parameters"] : nil;
    return params ?: @{};
}

/// Identify generator references that should roundtrip as FCP titles.
static BOOL otio_isTitleGenerator(NSDictionary *ref) {
    NSString *schema = ref[@"OTIO_SCHEMA"] ?: @"";
    if (![schema hasPrefix:@"GeneratorReference."]) return NO;

    NSString *kind = ref[@"generator_kind"] ?: @"";
    if ([kind isEqualToString:@"Title"] ||
        [kind isEqualToString:@"title"] ||
        [kind isEqualToString:@"fcpx.title"]) {
        return YES;
    }

    NSDictionary *params = otio_generatorParams(ref);
    for (NSString *key in @[@"text_xml", @"text_style_def_xml"]) {
        id value = params[key];
        if (([value isKindOfClass:NSArray.class] && [value count]) ||
            ([value isKindOfClass:NSString.class] && [value length])) return YES;
    }
    return NO;
}

// ---- Main converter ----

/// Extract text from Premiere-style GeneratorReference clips.
/// Premiere stores title text as base64-encoded AE binary blobs.
static NSString *otio_extractPremiereText(NSDictionary *clip) {
    NSArray *effects = clip[@"effects"] ?: @[];
    for (NSDictionary *effect in effects) {
        NSDictionary *ppro = effect[@"metadata"][@"PremierePro_OTIO"] ?: @{};
        if (![ppro[@"MatchName"] isEqualToString:@"AE.ADBE Text"]) continue;
        for (NSDictionary *param in ppro[@"Parameters"] ?: @[]) {
            if (![param[@"DisplayName"] isEqualToString:@"Source Text"]) continue;
            id val = param[@"StartValue"];
            if ([val isKindOfClass:[NSDictionary class]]) val = val[@"Value"];
            if (![val isKindOfClass:[NSString class]]) continue;
            NSData *decoded = [[NSData alloc] initWithBase64EncodedString:(NSString *)val options:0];
            if (!decoded || decoded.length == 0) continue;
            // Scan for ASCII text fragments — the longest meaningful one is the title text
            const uint8_t *bytes = decoded.bytes;
            NSUInteger len = decoded.length;
            NSMutableArray *fragments = [NSMutableArray array];
            NSUInteger i = 0;
            while (i < len) {
                if (bytes[i] >= 0x20 && bytes[i] < 0x7f) {
                    NSUInteger start = i;
                    while (i < len && bytes[i] >= 0x20 && bytes[i] < 0x7f) i++;
                    NSString *seg = [[NSString alloc] initWithBytes:bytes + start
                                                             length:i - start
                                                           encoding:NSASCIIStringEncoding];
                    if (seg && seg.length >= 2) {
                        // Filter out known font names and binary metadata
                        NSArray *skipPrefixes = @[@"Adobe", @"Myriad", @"Mini", @"Kozuka",
                                                  @"Source", @"Times", @"Arial", @"Helvet"];
                        BOOL skip = NO;
                        for (NSString *prefix in skipPrefixes) {
                            if ([seg hasPrefix:prefix]) { skip = YES; break; }
                        }
                        if (!skip) [fragments addObject:seg];
                    }
                } else {
                    i++;
                }
            }
            // Return the last meaningful fragment (Premiere puts text near the end)
            return fragments.lastObject;
        }
    }
    return nil;
}

/// Build a <title> FCPXML element string from an OTIO GeneratorReference clip.
/// titleEffectRef is the resource ID for the Basic Title effect (e.g. "r4").
static NSString *otio_buildTitleElement(NSDictionary *child, NSDictionary *ref,
                                        NSString *offsetStr, NSString *durationStr,
                                        int *tsCounter, NSString *titleEffectRef, NSInteger lane) {
    NSDictionary *genMeta = otio_fcpxMeta(ref);
    NSDictionary *params = otio_generatorParams(ref);
    NSString *clipName = otio_esc(child[@"name"] ?: @"Title");

    // Get text content: FCPXML metadata > Premiere extraction > clip name
    NSString *text = genMeta[@"text"] ?: params[@"text"];
    if (!text || text.length == 0) {
        text = otio_extractPremiereText(child);
    }
    if (!text || text.length == 0) {
        text = child[@"name"] ?: @"Title";
    }

    NSMutableString *xml = [NSMutableString string];

    // Build text-style-def and text body
    NSArray *paramXml = [params[@"param_xml"] isKindOfClass:[NSArray class]] ? params[@"param_xml"] : nil;
    NSArray *rawTextXml = [params[@"text_xml"] isKindOfClass:[NSArray class]] ? params[@"text_xml"] : nil;
    NSArray *rawStyleDefs = [params[@"text_style_def_xml"] isKindOfClass:[NSArray class]] ? params[@"text_style_def_xml"] : nil;
    NSArray *textSegments = genMeta[@"text_segments"];
    NSArray *styleDefs = genMeta[@"text_style_defs"];

    NSString *tsId = [NSString stringWithFormat:@"ts%d", (*tsCounter)++];

    // References in an input document cannot name resources in this one.
    NSString *effectRef = titleEffectRef;
    [xml appendFormat:@"<title name=\"%@\" ref=\"%@\" offset=\"%@\" duration=\"%@\" start=\"3600s\"",
        clipName, effectRef, offsetStr, durationStr];
    if (lane) [xml appendFormat:@" lane=\"%ld\"", (long)lane];
    if (child[@"enabled"] && ![child[@"enabled"] boolValue]) [xml appendString:@" enabled=\"0\""];

    // Add role if present
    NSString *role = genMeta[@"role"] ?: params[@"role"];
    if (role) [xml appendFormat:@" role=\"%@\"", otio_esc(role)];
    [xml appendString:@">\n"];

    // Motion/title parameters must precede text blocks.
    if (paramXml && paramXml.count > 0) {
        for (NSString *raw in paramXml) {
            if (![raw isKindOfClass:[NSString class]] || raw.length == 0) continue;
            [xml appendFormat:@"                            %@\n", raw];
        }
    }

    // Text content
    if (rawTextXml && rawTextXml.count > 0) {
        for (NSString *raw in rawTextXml) {
            if (![raw isKindOfClass:[NSString class]] || raw.length == 0) continue;
            [xml appendFormat:@"                            %@\n", raw];
        }
    } else if (textSegments && [textSegments isKindOfClass:[NSArray class]] && textSegments.count > 0) {
        [xml appendString:@"                            <text>"];
        for (NSDictionary *seg in textSegments) {
            NSString *segRef = seg[@"ref"] ?: @"";
            NSString *segText = seg[@"text"] ?: @"";
            [xml appendFormat:@"<text-style ref=\"%@\">%@</text-style>",
                otio_esc(segRef), otio_esc(segText)];
        }
        [xml appendString:@"</text>\n"];
    } else {
        [xml appendFormat:@"                            <text><text-style ref=\"%@\">%@</text-style></text>\n",
            tsId, otio_esc(text)];
    }

    // Text style definitions
    if (rawStyleDefs && rawStyleDefs.count > 0) {
        for (NSString *raw in rawStyleDefs) {
            if (![raw isKindOfClass:[NSString class]] || raw.length == 0) continue;
            [xml appendFormat:@"                            %@\n", raw];
        }
    } else if (styleDefs && [styleDefs isKindOfClass:[NSArray class]] && styleDefs.count > 0) {
        for (NSDictionary *sd in styleDefs) {
            NSString *sdId = sd[@"id"] ?: tsId;
            NSDictionary *attrs = sd[@"attrs"] ?: @{};
            NSMutableString *attrStr = [NSMutableString string];
            for (NSString *key in attrs) {
                [attrStr appendFormat:@" %@=\"%@\"", key, otio_esc(attrs[key])];
            }
            [xml appendFormat:@"                            <text-style-def id=\"%@\">"
                @"<text-style%@/></text-style-def>\n", otio_esc(sdId), attrStr];
        }
    } else {
        // Default style — matches FCP's own Basic Title output
        [xml appendFormat:@"                            <text-style-def id=\"%@\">"
            @"<text-style font=\"Helvetica\" fontSize=\"63\" fontFace=\"Regular\" fontColor=\"1 1 1 1\" alignment=\"center\"/>"
            @"</text-style-def>\n", tsId];
    }

    // Restore adjust-transform if present
    NSDictionary *adjTransform = genMeta[@"adjust_transform"];
    if (adjTransform && [adjTransform isKindOfClass:[NSDictionary class]]) {
        NSMutableString *attrStr = [NSMutableString string];
        for (NSString *key in adjTransform) {
            [attrStr appendFormat:@" %@=\"%@\"", key, otio_esc(adjTransform[key])];
        }
        [xml appendFormat:@"                            <adjust-transform%@/>\n", attrStr];
    }

    // A primary title may itself anchor connected media.
    if (lane) [xml appendString:@"                        </title>"];
    return xml;
}

// The clip's local clock and the nested video both begin at sourceStart,
// measured from the available-media origin. Never borrow a longer extent
// from another occurrence of the same URL.
static NSString *otio_timeMap(NSDictionary *effect, NSDictionary *clip, NSString **videoDuration, NSString **error) {
    CMTime start = [clip[@"sourceStart"] CMTimeValue];
    CMTime duration = [clip[@"timelineDuration"] CMTimeValue];
    CMTime end = CMTimeAdd(start, duration);
    CMTime extent = [clip[@"assetDuration"] CMTimeValue];
    CMTime high = start;
    NSMutableString *map = [NSMutableString stringWithString:@"\n                        <timeMap>"];
    id raw = otio_fcpxMeta(effect)[@"time_map"];
    if (raw) {
        // Accept a preserved linear map only when the entire domain and
        // every source point are known. Curved interpolation can overshoot.
        if ([raw isKindOfClass:NSArray.class] && [raw count] == 1) raw = [raw firstObject];
        NSXMLDocument *doc = [raw isKindOfClass:NSString.class] ?
            [[NSXMLDocument alloc] initWithXMLString:raw options:NSXMLNodeLoadExternalEntitiesNever error:nil] : nil;
        NSXMLElement *root = doc.rootElement;
        NSArray *points = [root elementsForName:@"timept"];
        if (![root.name isEqual:@"timeMap"] || points.count < 2 ||
            points.count != [root nodesForXPath:@"*" error:nil].count)
            return otio_reject(error, @"Unsupported preserved time map");
        CMTime previous = kCMTimeInvalid;
        for (NSXMLElement *point in points) {
            CMTime time = SpliceKit_FCPXMLTime([point attributeForName:@"time"].stringValue);
            CMTime value = SpliceKit_FCPXMLTime([point attributeForName:@"value"].stringValue);
            NSString *interp = [point attributeForName:@"interp"].stringValue;
            if (!otio_exact(time) || !otio_exact(value) || (interp && ![interp isEqual:@"linear"]) ||
                (otio_exact(previous) ? CMTimeCompare(time, previous) <= 0 : CMTimeCompare(time, start) != 0) ||
                CMTimeCompare(value, start) < 0 || CMTimeCompare(value, extent) > 0)
                return otio_reject(error, @"Time map is outside the trim or has unsupported interpolation");
            if (CMTimeCompare(value, high) > 0) high = value;
            previous = time;
        }
        if (CMTimeCompare(previous, end) != 0)
            return otio_reject(error, @"Preserved time map does not cover the trimmed clip");
        map = [root.XMLString mutableCopy];
    } else {
        BOOL reverse = NO;
        if ([effect[@"OTIO_SCHEMA"] hasPrefix:@"LinearTimeWarp."]) {
            NSNumber *scalar = effect[@"time_scalar"];
            if (![scalar isKindOfClass:NSNumber.class] ||
                CFGetTypeID((__bridge CFTypeRef)scalar) == CFBooleanGetTypeID() ||
                !isfinite(scalar.doubleValue) || scalar.doubleValue == 0)
                return otio_reject(error, @"Invalid linear time warp");
            if (scalar.doubleValue == 1) return @"";
            reverse = scalar.doubleValue < 0;
            NSDictionary *source = clip[@"source_range"][@"duration"];
            CMTime span = otio_readTime(@{@"value": @([source[@"value"] doubleValue] * fabs(scalar.doubleValue)),
                                          @"rate": source[@"rate"]});
            high = CMTimeAdd(start, span);
            if (!otio_exact(span) || span.value <= 0 || !otio_exact(high) || CMTimeCompare(high, extent) > 0)
                return otio_reject(error, @"Linear time warp exceeds the available media or cannot be represented");
        }
        NSString *lowValue = otio_seconds(start, 0), *highValue = otio_seconds(high, 0);
        [map appendFormat:@"\n                            <timept time=\"%@\" value=\"%@\" interp=\"linear\"/>"
                          @"\n                            <timept time=\"%@\" value=\"%@\" interp=\"linear\"/>"
                          @"\n                        </timeMap>",
                          lowValue, reverse ? highValue : lowValue, otio_seconds(end, 0), reverse ? lowValue : highValue];
    }
    if (CMTimeCompare(high, end) > 0) {
        *videoDuration = otio_seconds(CMTimeSubtract(high, start), 0);
        if (!*videoDuration) return otio_reject(error, @"Unrepresentable mapped video extent");
    }
    return map;
}

// A Clip marker is expressed in the clip's source clock. Subtract the
// available-range origin just as for the clip's own start. Its position
// is independent of its lane, timeline offset and other uses of this URL.
static NSString *otio_clipMarkers(NSDictionary *clip, NSString **error) {
    NSMutableString *xml = [NSMutableString string];
    CMTime start = [clip[@"sourceStart"] CMTimeValue];
    CMTime end = CMTimeAdd(start, [clip[@"timelineDuration"] CMTimeValue]);
    CMTime origin = [clip[@"sourceOrigin"] CMTimeValue];
    for (NSDictionary *marker in otio_array(clip[@"markers"])) {
        NSDictionary *meta = otio_fcpxMeta(marker);
        NSString *type = meta[@"marker_type"] ?: @"marker";
        CMTime position = CMTimeSubtract(otio_readTime(marker[@"marked_range"][@"start_time"]), origin);
        CMTime length = otio_readTime(marker[@"marked_range"][@"duration"]);
        CMTime limit = CMTimeAdd(position, length);
        if (!otio_exact(position) || !otio_exact(length) || !otio_exact(limit) || length.value < 0 ||
            CMTimeCompare(position, start) < 0 || CMTimeCompare(position, end) >= 0 ||
            CMTimeCompare(limit, end) > 0)
            return otio_reject(error, @"Marker falls outside its source trim or cannot be represented");
        if (![@[@"marker", @"chapter-marker"] containsObject:type])
            return otio_reject(error, @"Unsupported OTIO marker type");
        [xml appendFormat:@"\n                        <%@ start=\"%@\" duration=\"%@\" value=\"%@\"",
             type, otio_seconds(position, 0), otio_seconds(length, 0), otio_esc(marker[@"name"] ?: @"Marker")];
        if ([type isEqual:@"chapter-marker"]) {
            NSString *offset = meta[@"posterOffset"] ?: @"0s";
            if (!otio_exact(SpliceKit_FCPXMLTime(offset))) return otio_reject(error, @"Invalid chapter poster offset");
            [xml appendFormat:@" posterOffset=\"%@\"", offset];
        } else if ([marker[@"color"] isEqual:@"RED"]) {
            [xml appendString:@" completed=\"0\""];
        } else if ([marker[@"color"] isEqual:@"GREEN"]) {
            [xml appendString:@" completed=\"1\""];
        }
        [xml appendString:@"/>"];
    }
    return xml;
}

static BOOL otio_fullRange(NSDictionary *container, CMTime length) {
    id trim = container[@"source_range"];
    if (!trim || trim == NSNull.null) return YES;
    CMTime start = otio_readTime(trim[@"start_time"]), duration = otio_readTime(trim[@"duration"]);
    return otio_exact(start) && !start.value && otio_exact(duration) && CMTimeCompare(duration, length) == 0;
}

static BOOL otio_hasContainerMarkers(NSDictionary *container) {
    id markers = container[@"markers"];
    return markers && markers != NSNull.null && (!otio_array(markers) || [markers count]);
}

// Check the whole input before an earlier unsupported track can send a later
// marked generator to an older adapter that substitutes an unmarked gap.
static BOOL otio_wouldLoseGeneratorMarker(NSDictionary *node) {
    if ([node[@"OTIO_SCHEMA"] hasPrefix:@"Clip."] && otio_hasContainerMarkers(node)) {
        NSDictionary *reference = otio_mediaRef(node);
        if ([reference[@"OTIO_SCHEMA"] hasPrefix:@"GeneratorReference."] && !otio_isTitleGenerator(reference))
            return YES;
    }
    NSDictionary *stack = otio_dict(node[@"tracks"]);
    if (stack && otio_wouldLoseGeneratorMarker(stack)) return YES;
    for (id child in otio_array(node[@"children"]))
        if (otio_dict(child) && otio_wouldLoseGeneratorMarker(child)) return YES;
    return NO;
}

// Normalize each track before producing any XML. Transitions straddle a cut
// and consume no additional storyline time. Every other item, gaps included,
// advances this track's own cursor exactly once.
static NSArray *otio_timedChildren(NSDictionary *track, BOOL primary, CMTime *total, NSString **error) {
    NSArray *children = otio_array(track[@"children"]);
    BOOL audio = [track[@"kind"] isEqual:@"Audio"];
    if (!children || (track[@"OTIO_SCHEMA"] && ![track[@"OTIO_SCHEMA"] hasPrefix:@"Track."]) ||
        (!audio && track[@"kind"] && ![track[@"kind"] isEqual:@"Video"]))
        return otio_reject(error, @"Native OTIO requires flat video and audio tracks");
    if ([otio_array(track[@"effects"]) count])
        return otio_reject(error, @"Track effects require the external OTIO adapter");
    if (otio_hasContainerMarkers(track))
        return otio_reject(error, @"Native conversion cannot preserve OTIO Track markers");
    NSMutableArray *items = [NSMutableArray array];
    CMTime cursor = kCMTimeZero, previousCut = kCMTimeZero, transitionEnd = kCMTimeZero;
    BOOL previousTransition = NO;
    for (NSDictionary *child in children) {
        NSString *schema = child[@"OTIO_SCHEMA"];
        if (child[@"markers"] && child[@"markers"] != NSNull.null && !otio_array(child[@"markers"]))
            return otio_reject(error, @"Malformed OTIO marker list");
        if ([otio_array(child[@"markers"]) count] &&
            (![schema hasPrefix:@"Clip."] || !otio_isExternal(otio_mediaRef(child))))
            return otio_reject(error, @"Markers on gaps, transitions or generators require the external adapter");
        NSMutableDictionary *item = [child mutableCopy];
        CMTime offset = cursor, duration;
        if ([schema hasPrefix:@"Transition."]) {
            if (!primary || previousTransition)
                return otio_reject(error, @"Connected or adjacent transitions require the external OTIO adapter");
            CMTime inTime = otio_readTime(child[@"in_offset"]);
            CMTime outTime = otio_readTime(child[@"out_offset"]);
            if (!otio_exact(inTime) || !otio_exact(outTime) || inTime.value < 0 || outTime.value < 0)
                return otio_reject(error, @"Invalid transition in_offset or out_offset");
            duration = CMTimeAdd(inTime, outTime);
            offset = CMTimeSubtract(cursor, inTime);
            CMTime end = CMTimeAdd(cursor, outTime);
            if (!otio_exact(offset) || !otio_exact(end) || !otio_exact(duration) || !duration.value ||
                CMTimeCompare(offset, previousCut) < 0 || CMTimeCompare(offset, transitionEnd) < 0)
                return otio_reject(error, @"Transition extends beyond its edit or overlaps another transition");
            item[@"fade"] = @(!inTime.value || !outTime.value);
            transitionEnd = end;
            previousTransition = YES;
        } else {
            BOOL clip = [schema hasPrefix:@"Clip."];
            if (!clip && ![schema hasPrefix:@"Gap."])
                return otio_reject(error, @"Unsupported OTIO track item. Use the external adapter.");
            NSDictionary *ref = clip ? otio_mediaRef(child) : nil;
            if (clip && !otio_isExternal(ref) && (audio || !otio_isTitleGenerator(ref)))
                return otio_reject(error, @"A clip lacks a usable external media reference or supported title");
            if (!primary && [otio_array(child[@"effects"]) count] && !otio_isTitleGenerator(ref))
                return otio_reject(error, @"Connected clip effects require the external OTIO adapter");
            NSDictionary *available = otio_dict(ref[@"available_range"]);
            NSDictionary *range = otio_dict(child[@"source_range"]) ?: available;
            duration = otio_readTime(range[@"duration"]);
            if (!otio_exact(duration) || duration.value <= 0)
                return otio_reject(error, @"Clip or gap has a missing, invalid or unrepresentable duration");
            previousCut = cursor;
            cursor = CMTimeAdd(cursor, duration);
            if (!otio_exact(cursor) || CMTimeCompare(cursor, transitionEnd) < 0)
                return otio_reject(error, @"Track time overflows or the dissolve exceeds the following clip");
            previousTransition = NO;
            if (track[@"enabled"] && ![track[@"enabled"] boolValue]) item[@"enabled"] = @NO;
            item[@"source_range"] = range;
            if (otio_isExternal(ref)) {
                CMTime origin = available[@"start_time"] ? otio_readTime(available[@"start_time"]) : kCMTimeZero;
                CMTime source = range[@"start_time"] ? otio_readTime(range[@"start_time"]) : origin;
                if (!otio_exact(origin) || !otio_exact(source) || CMTimeCompare(source, origin) < 0)
                    return otio_reject(error, @"Invalid media source in-point");
                CMTime start = CMTimeSubtract(source, origin);
                CMTime end = CMTimeAdd(start, duration);
                CMTime extent = available ? otio_readTime(available[@"duration"]) : end;
                if (!otio_exact(start) || !otio_exact(end) || !otio_exact(extent) ||
                    CMTimeCompare(extent, end) < 0)
                    return otio_reject(error, @"Source trim exceeds the available media range");
                // Asset starts are normalized to zero. Keep the actual in-point
                // relative to that origin, even for independently recorded audio.
                item[@"sourceStart"] = [NSValue valueWithCMTime:start];
                item[@"sourceOrigin"] = [NSValue valueWithCMTime:origin];
                item[@"assetDuration"] = [NSValue valueWithCMTime:extent];
            }
        }
        item[@"timelineStart"] = [NSValue valueWithCMTime:offset];
        item[@"timelineDuration"] = [NSValue valueWithCMTime:duration];
        [items addObject:item];
    }
    if (CMTimeCompare(transitionEnd, cursor) > 0 || !otio_fullRange(track, cursor))
        return otio_reject(error, @"Trailing dissolve or trimmed OTIO track cannot be represented natively");
    *total = cursor;
    return items;
}

/// Parse a .otio JSON file and convert to FCPXML 1.14 string.
/// Handles multi-track, transitions, titles, markers, source trimming, connected clips.
static NSString *otio_convert(NSString *otioPath, NSString **error, NSDictionary **adapterInput) {
    NSData *data = [NSData dataWithContentsOfFile:otioPath options:0 error:NULL];
    if (!data) return otio_reject(error, @"Could not read OTIO input");

    NSError *jsonErr = nil;
    NSDictionary *root = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsonErr];
    if (!otio_dict(root) || jsonErr) return otio_reject(error, @"Invalid OTIO JSON");
    if (otio_wouldLoseGeneratorMarker(root))
        return otio_reject(error, @"Cannot preserve a marker on a non-title generator. Move the marker before importing.");
    // Only a successful scan authorizes fallback. Keep its exact bytes, even
    // when a later native check declines the timeline or the user saves again.
    if (adapterInput) *adapterInput = @{@"bytes": data, @"document": root};
    if (![root[@"OTIO_SCHEMA"] hasPrefix:@"Timeline."]) return otio_reject(error, @"Expected a single OTIO Timeline");

    NSString *projectName = root[@"name"] ?: @"";
    if (![projectName isKindOfClass:[NSString class]] || projectName.length == 0) {
        projectName = otioPath.lastPathComponent.stringByDeletingPathExtension ?: @"Imported";
    }
    NSDictionary *stack = otio_dict(root[@"tracks"]);
    if (otio_hasContainerMarkers(stack) || otio_hasContainerMarkers(root))
        return otio_reject(error, @"Native conversion cannot preserve OTIO Stack or Timeline markers");
    NSMutableArray *videoTracks = [NSMutableArray array], *audioTracks = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSValue *> *assetLengths = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSValue *> *videoRates = [NSMutableDictionary dictionary];
    NSDictionary *globalStart = otio_dict(root[@"global_start_time"]);
    if (root[@"global_start_time"] && root[@"global_start_time"] != NSNull.null && !globalStart)
        return otio_reject(error, @"Malformed OTIO global start time");
    CMTime origin = globalStart ? otio_readTime(globalStart) : kCMTimeZero;
    if (!otio_exact(origin)) return otio_reject(error, @"Invalid OTIO global start time");
    double fps = [globalStart[@"rate"] doubleValue];
    // A start time in seconds or audio samples is not a picture rate.
    if (fps <= 1 || fps > 240) fps = 0;
    CMTime sequenceDuration = kCMTimeZero, primaryDuration = kCMTimeZero;
    for (NSDictionary *track in otio_array(stack[@"children"])) {
        BOOL audio = [track[@"kind"] isEqual:@"Audio"];
        BOOL primary = !audio && !videoTracks.count;
        CMTime length;
        NSArray *items = otio_timedChildren(track, primary, &length, error);
        if (!items) return nil;
        if (primary) primaryDuration = length;
        if (CMTimeCompare(length, sequenceDuration) > 0) sequenceDuration = length;
        [(audio ? audioTracks : videoTracks) addObject:@{@"children": items, @"kind": audio ? @"Audio" : @"Video"}];
        for (NSDictionary *c in items) {
            NSDictionary *ref = otio_mediaRef(c);
            double rate = [otio_dict(c[@"source_range"])[@"duration"][@"rate"] doubleValue];
            if (!audio && !fps && rate > 1 && rate <= 240) fps = rate;
            if (!otio_isExternal(ref)) continue;
            NSString *url = ref[@"target_url"];
            if (!audio && !videoRates[url]) {
                NSDictionary *available = otio_dict(ref[@"available_range"]);
                CMTime frame = otio_frameDuration([available[@"duration"][@"rate"] doubleValue] ?: rate);
                if (!otio_exact(frame) || frame.timescale > 240 * frame.value)
                    return otio_reject(error, @"Unsupported source frame rate");
                videoRates[url] = [NSValue valueWithCMTime:frame];
            }
            if (!assetLengths[url] || CMTimeCompare([c[@"assetDuration"] CMTimeValue], assetLengths[url].CMTimeValue) > 0)
                assetLengths[url] = c[@"assetDuration"];
        }
    }
    if (!sequenceDuration.value || !otio_fullRange(stack, sequenceDuration) || [otio_array(stack[@"effects"]) count])
        return otio_reject(error, @"Expected a nonempty untrimmed OTIO timeline without stack effects");
    if (!fps) {
        for (NSDictionary *track in audioTracks) {
            NSDictionary *first = [track[@"children"] firstObject];
            double rate = [first[@"source_range"][@"duration"][@"rate"] doubleValue];
            if (rate > 1 && rate <= 120) { fps = rate; break; }
        }
    }
    if (!fps) fps = 24;
    CMTime frame = otio_frameDuration(fps);
    if (!otio_exact(frame) || fps > 240) return otio_reject(error, @"Unsupported OTIO sequence frame rate");
    int32_t scale = frame.timescale;
    NSString *frameDur = otio_seconds(frame, scale);
    NSDictionary *pMeta = stack[@"metadata"][@"PremierePro_OTIO"];
    int width = [pMeta[@"VideoResolution"][@"width"] intValue] ?: 1920;
    int height = [pMeta[@"VideoResolution"][@"height"] intValue] ?: 1080;
    NSString *fmtName = [NSString stringWithFormat:@"FFVideoFormat%dp%d", height,
        frame.value == 1001 ? (int)round(100.0 * scale / 1001) : (int)fps];
    NSArray *tracks = [videoTracks arrayByAddingObjectsFromArray:audioTracks];

    // ---- Effect resources ----
    // Standard FCP effect IDs (stable across all installations).
    // r2 = Cross Dissolve, r3 = Audio Crossfade, r4 = Basic Title
    NSString *crossDissolveEffectId = @"r2";
    NSString *audioCrossfadeEffectId = @"r3";
    NSString *basicTitleEffectId = @"r4";

    // ---- Collect unique assets ----
    NSMutableDictionary *assets = [NSMutableDictionary dictionary]; // targetUrl → assetId
    NSMutableDictionary *assetFormats = [NSMutableDictionary dictionary];
    NSMutableDictionary *formats = [@{frameDur: @"r1"} mutableCopy];
    NSMutableString *assetXml = [NSMutableString string];
    NSMutableString *browserXml = [NSMutableString string];
    NSMutableDictionary *effectRefs = [NSMutableDictionary dictionary]; // element, UID and name → generated ID
    NSMutableString *effectXml = [NSMutableString string];
    int resCounter = 5; // r1=format, r2=cross dissolve, r3=audio crossfade, r4=basic title

    for (NSDictionary *t in tracks) {
        for (NSDictionary *c in t[@"children"] ?: @[]) {
            if (![c[@"OTIO_SCHEMA"] hasPrefix:@"Clip."]) continue;
            NSDictionary *ref = otio_mediaRef(c);
            if (!otio_isExternal(ref)) continue;
            NSString *url = ref[@"target_url"];
            if (assets[url]) continue;

            NSString *aid = [NSString stringWithFormat:@"r%d", resCounter++];
            assets[url] = aid;

            // A repeated URL may have a later trim or be used by both video
            // and sound. The first occurrence alone cannot define this asset.
            NSString *durStr = otio_seconds(assetLengths[url].CMTimeValue, 0);
            BOOL isVideo = videoRates[url] != nil;
            if (isVideo) {
                NSString *unit = otio_seconds(videoRates[url].CMTimeValue, 0);
                if (!formats[unit]) {
                    formats[unit] = [NSString stringWithFormat:@"r%d", resCounter++];
                    [assetXml appendFormat:@"        <format id=\"%@\" frameDuration=\"%@\" width=\"%d\" height=\"%d\"/>\n",
                        formats[unit], unit, width, height];
                }
                assetFormats[url] = formats[unit];
            }

            // Relinks invalidate the previous asset UID, representation
            // signature and channel layout together.
            NSDictionary *refMeta = otio_fcpxMeta(ref);
            NSString *srcURL = otio_mediaSrcURL(url);
            NSDictionary *mediaRep = nil;
            BOOL hadOriginal = NO;
            for (NSDictionary *rep in otio_fcpxAssetMediaReps(refMeta)) {
                if (![rep isKindOfClass:NSDictionary.class] || ![rep[@"kind"] isEqual:@"original-media"]) continue;
                hadOriginal = YES;
                if (otio_sameMedia(rep[@"src"], srcURL)) mediaRep = rep;
                break;
            }
            NSString *oldSource = otio_fcpxAssetValue(refMeta, @"src");
            if ((!mediaRep && (hadOriginal || !oldSource.length)) ||
                (oldSource.length && !otio_sameMedia(oldSource, srcURL))) {
                refMeta = nil;
                mediaRep = nil;
            }
            NSMutableString *assetAttrs = [NSMutableString stringWithFormat:
                @"        <asset name=\"%@\" id=\"%@\" duration=\"%@\" start=\"0s\" hasVideo=\"%d\" hasAudio=\"1\"",
                otio_esc(c[@"name"] ?: @"Clip"), aid, durStr, isVideo ? 1 : 0];
            if (isVideo) [assetAttrs appendFormat:@" format=\"%@\"", assetFormats[url]];
            [browserXml appendFormat:@"        <asset-clip name=\"%@\" ref=\"%@\" duration=\"%@\"/>\n",
                otio_esc(c[@"name"] ?: @"Clip"), aid, durStr];
            // Optional metadata attributes
            for (NSString *metaKey in @[@"uid", @"audioSources", @"audioChannels",
                                        @"audioRate", @"videoSources"]) {
                id val = otio_fcpxAssetValue(refMeta, metaKey);
                if (val) [assetAttrs appendFormat:@" %@=\"%@\"", metaKey, otio_esc(val)];
            }
            [assetAttrs appendString:@">\n"];
            [assetXml appendString:assetAttrs];

            // Always use the active OTIO URL. Keep a signature only when
            // the original representation was proved to describe this URL.
            NSMutableString *repAttrs = [NSMutableString string];
            for (NSString *key in @[@"sig", @"suggestedFilename"]) {
                NSString *value = otio_string(mediaRep[key]);
                if (value.length) [repAttrs appendFormat:@" %@=\"%@\"", key, otio_esc(value)];
            }
            [assetXml appendFormat:@"            <media-rep kind=\"original-media\" src=\"%@\"%@/>\n"
                                    @"        </asset>\n", otio_esc(srcURL), repAttrs];
        }
    }

    // Primary offsets include the global project origin. Anchor positions
    // below stay relative to the start of the track for interval matching.
    NSMutableArray *spineItems = [NSMutableArray array];
    int tsCounter = 1;
    for (NSDictionary *child in videoTracks.firstObject[@"children"]) {
        NSString *schema = child[@"OTIO_SCHEMA"];
        CMTime position = [child[@"timelineStart"] CMTimeValue];
        CMTime duration = [child[@"timelineDuration"] CMTimeValue];
        NSString *offsetStr = otio_seconds(CMTimeAdd(origin, position), scale);
        NSString *durationStr = otio_seconds(duration, scale);
        if (!offsetStr || !durationStr) return otio_reject(error, @"Cannot represent the primary edit time");
        NSMutableDictionary *item = [@{
            @"timelineStart": child[@"timelineStart"], @"timelineDuration": child[@"timelineDuration"],
            @"localStart": [NSValue valueWithCMTime:CMTimeMake(3600, 1)],
            @"childXml": [NSMutableString string], @"markers": [NSMutableString string]
        } mutableCopy];
        if ([schema hasPrefix:@"Transition."]) {
            item[@"type"] = @"transition";
            if ([child[@"fade"] boolValue]) {
                item[@"openTag"] = [NSString stringWithFormat:
                    @"<transition offset=\"%@\" duration=\"%@\">\n"
                    @"                        <filter-video ref=\"%@\" enabled=\"0\"/>\n"
                    @"                    </transition>", offsetStr, durationStr, crossDissolveEffectId];
            } else {
                item[@"openTag"] = [NSString stringWithFormat:
                    @"<transition name=\"Cross Dissolve\" offset=\"%@\" duration=\"%@\">\n"
                    @"                        <filter-video ref=\"%@\" name=\"Cross Dissolve\"/>\n"
                    @"                        <filter-audio ref=\"%@\" name=\"Audio Crossfade\"/>\n"
                    @"                    </transition>", offsetStr, durationStr, crossDissolveEffectId, audioCrossfadeEffectId];
            }
        } else if ([schema hasPrefix:@"Gap."]) {
            item[@"type"] = @"gap";
            item[@"openTag"] = [NSString stringWithFormat:
                @"<gap name=\"Gap\" offset=\"%@\" duration=\"%@\" start=\"3600s\">", offsetStr, durationStr];
        } else {
            NSDictionary *ref = otio_mediaRef(child);
            if (otio_isTitleGenerator(ref)) {
                NSString *title = otio_buildTitleElement(child, ref, offsetStr, durationStr,
                                                         &tsCounter, basicTitleEffectId, 0);
                item[@"type"] = @"title";
                item[@"openTag"] = title;
            } else {
                NSString *url = ref[@"target_url"];
                NSString *aid = assets[url];
                NSString *sourceStr = otio_seconds([child[@"sourceStart"] CMTimeValue], videoRates[url].CMTimeValue.timescale);
                BOOL enabled = child[@"enabled"] == nil || [child[@"enabled"] boolValue];
                item[@"type"] = @"clip";
                item[@"localStart"] = child[@"sourceStart"];
                item[@"openTag"] = [NSString stringWithFormat:
                    @"<clip name=\"%@\" offset=\"%@\" duration=\"%@\" start=\"%@\" format=\"%@\"%@>",
                    otio_esc(child[@"name"] ?: @"Clip"), offsetStr, durationStr, sourceStr,
                    assetFormats[url], enabled ? @"" : @" enabled=\"0\""];
                NSMutableString *cx = item[@"childXml"];

                // Phase 1: adjust-* elements (before timeMap/video)
                NSMutableString *filterXml = [NSMutableString string]; // filters go inside <video>
                NSMutableString *timeMapXml = [NSMutableString string];
                NSString *videoDuration = durationStr;
                for (NSDictionary *eff in child[@"effects"] ?: @[]) {
                    NSDictionary *fcpxMeta = otio_fcpxMeta(eff);
                    NSString *eName = otio_fcpxEffectName(eff, fcpxMeta);
                    NSNumber *effectEnabled = otio_effectEnabled(eff, fcpxMeta);
                    if (!effectEnabled) return otio_reject(error, @"Invalid OTIO effect enabled state");
                    NSString *eSchema = eff[@"OTIO_SCHEMA"] ?: @"";

                    if ([eName hasPrefix:@"adjust-"]) {
                        if (!effectEnabled.boolValue) continue;
                        // Adjust elements go directly on <clip>
                        NSMutableString *attrStr = [NSMutableString string];
                        NSDictionary *attrs = otio_dict(fcpxMeta[@"attrs"]) ?: fcpxMeta;
                        for (NSString *key in attrs) {
                            if ([key isEqualToString:@"params"]) continue;
                            if ([key isEqualToString:@"element"] || [key isEqualToString:@"enabled"]) continue;
                            if ([key isEqualToString:@"resource"]) continue;
                            id val = attrs[key];
                            if ([val isKindOfClass:[NSString class]]) {
                                [attrStr appendFormat:@" %@=\"%@\"", key, otio_esc(val)];
                            }
                        }
                        [cx appendFormat:@"\n                        <%@%@", eName, attrStr];
                        id params = otio_fcpxEffectParams(fcpxMeta);
                        BOOL hasParams = ([params isKindOfClass:[NSDictionary class]] && [(NSDictionary *)params count] > 0) ||
                                         ([params isKindOfClass:[NSArray class]] && [(NSArray *)params count] > 0);
                        if (hasParams) {
                            [cx appendString:@">"];
                            otio_appendParams(cx, params, @"\n                            ");
                            [cx appendFormat:@"\n                        </%@>", eName];
                        } else {
                            [cx appendString:@"/>"];
                        }
                    } else if (fcpxMeta[@"time_map"] || [eSchema hasPrefix:@"FreezeFrame."] ||
                               [eSchema hasPrefix:@"LinearTimeWarp."]) {
                        if (!effectEnabled.boolValue) continue;
                        if (timeMapXml.length)
                            return otio_reject(error, @"Multiple time maps require the external OTIO adapter");
                        NSString *map = otio_timeMap(eff, child, &videoDuration, error);
                        if (!map) return nil;
                        [timeMapXml appendString:map];
                    } else {
                        // Allocate per effect identity as occurrences are written. The
                        // old ref can collide with an asset or a built-in transition.
                        NSString *element = otio_filterElement(fcpxMeta);
                        if (!element) return otio_reject(error, @"Unsupported or conflicting OTIO filter media types");
                        NSString *uid = otio_fcpxEffectUID(fcpxMeta);
                        if (!uid.length || !eName.length)
                            return otio_reject(error, [NSString stringWithFormat:
                                @"Cannot identify the OTIO filter %@ (%@). Use the external adapter.",
                                eName, otio_fcpxEffectRef(fcpxMeta) ?: @"no reference"]);
                        NSArray *key = @[element, uid, eName];
                        NSString *mappedRef = effectRefs[key];
                        if (!mappedRef) {
                            mappedRef = [NSString stringWithFormat:@"r%d", resCounter++];
                            effectRefs[key] = mappedRef;
                            [effectXml appendFormat:@"        <effect id=\"%@\" name=\"%@\" uid=\"%@\"/>\n",
                                mappedRef, otio_esc(eName), otio_esc(uid)];
                        }
                        [filterXml appendFormat:@"\n                            <%@ name=\"%@\" ref=\"%@\"",
                            element, otio_esc(eName), mappedRef];
                        if (!effectEnabled.boolValue) [filterXml appendString:@" enabled=\"0\""];
                        id params = otio_fcpxEffectParams(fcpxMeta);
                        if ([otio_dict(params) count] || [otio_array(params) count]) {
                            [filterXml appendString:@">"];
                            otio_appendParams(filterXml, params, @"\n                                ");
                            [filterXml appendFormat:@"\n                            </%@>", element];
                        } else {
                            [filterXml appendString:@"/>"];
                        }
                    }
                }

                // Phase 2: retime metadata before <video>
                if (timeMapXml.length > 0) {
                    if ([otio_array(child[@"markers"]) count])
                        return otio_reject(error, @"Retimed markers require the external OTIO adapter");
                    [cx appendString:timeMapXml];
                    item[@"retimed"] = @YES;
                }

                // Phase 3: <video> child with filters nested inside
                if (filterXml.length > 0) {
                    [cx appendFormat:
                        @"\n                        <video offset=\"%@\" start=\"%@\" ref=\"%@\" duration=\"%@\">%@"
                        @"\n                        </video>",
                        sourceStr, sourceStr, aid, videoDuration, filterXml];
                } else {
                    [cx appendFormat:
                        @"\n                        <video offset=\"%@\" start=\"%@\" ref=\"%@\" duration=\"%@\"/>",
                        sourceStr, sourceStr, aid, videoDuration];
                }

                // Connected media precedes the primary clip's own markers.
                NSString *markers = otio_clipMarkers(child, error);
                if (!markers) return nil;
                item[@"markers"] = markers;
            }
        }
        [spineItems addObject:item];
    }

    // A sound-only edit or a tail beyond picture still needs a parent. A
    // single additional gap covers the uncovered interval on the spine.
    if (CMTimeCompare(sequenceDuration, primaryDuration) > 0) {
        CMTime tail = CMTimeSubtract(sequenceDuration, primaryDuration);
        NSString *offset = otio_seconds(CMTimeAdd(origin, primaryDuration), scale);
        NSString *duration = otio_seconds(tail, scale);
        if (!offset || !duration) return otio_reject(error, @"Cannot represent the extended storyline");
        [spineItems addObject:@{@"type": @"gap", @"timelineStart": [NSValue valueWithCMTime:primaryDuration],
            @"timelineDuration": [NSValue valueWithCMTime:tail], @"localStart": [NSValue valueWithCMTime:kCMTimeZero],
            @"childXml": [NSMutableString string], @"openTag": [NSString stringWithFormat:
                @"<gap name=\"Gap\" offset=\"%@\" duration=\"%@\" start=\"0s\">", offset, duration]}];
    }

    // Locate an anchor by its half-open timeline interval, never its URL.
    // The child's offset is in the parent's local coordinate system, while
    // the child's start comes from its own source trim.
    for (NSUInteger ti = videoTracks.count ? 1 : 0; ti < tracks.count; ti++) {
        BOOL audio = ti >= videoTracks.count;
        NSInteger lane = audio ? -(NSInteger)(ti - videoTracks.count + 1) : (NSInteger)ti;
        NSUInteger anchorIndex = 0;
        for (NSDictionary *child in tracks[ti][@"children"]) {
            if ([child[@"OTIO_SCHEMA"] hasPrefix:@"Gap."]) continue;
            CMTime start = [child[@"timelineStart"] CMTimeValue];
            NSDictionary *anchor = nil;
            for (; anchorIndex < spineItems.count; anchorIndex++) {
                NSDictionary *candidate = spineItems[anchorIndex];
                if ([candidate[@"type"] isEqual:@"transition"]) continue;
                CMTimeRange range = CMTimeRangeMake([candidate[@"timelineStart"] CMTimeValue],
                                                    [candidate[@"timelineDuration"] CMTimeValue]);
                if (CMTimeRangeContainsTime(range, start)) { anchor = candidate; break; }
            }
            if (!anchor || [anchor[@"retimed"] boolValue])
                return otio_reject(error, @"Connected media needs an unretimed storyline anchor");
            CMTime relative = CMTimeSubtract(start, [anchor[@"timelineStart"] CMTimeValue]);
            CMTime local = CMTimeAdd([anchor[@"localStart"] CMTimeValue], relative);
            NSString *offset = otio_seconds(local, scale);
            NSString *duration = otio_seconds([child[@"timelineDuration"] CMTimeValue], audio ? 0 : scale);
            if (!otio_exact(relative) || !offset || !duration)
                return otio_reject(error, @"Cannot represent the connected clip position");
            NSMutableString *cx = anchor[@"childXml"];
            NSDictionary *ref = otio_mediaRef(child);
            if (otio_isTitleGenerator(ref)) {
                [cx appendFormat:@"\n                        %@", otio_buildTitleElement(child, ref, offset,
                    duration, &tsCounter, basicTitleEffectId, lane)];
                continue;
            }
            NSString *url = ref[@"target_url"];
            NSString *source = otio_seconds([child[@"sourceStart"] CMTimeValue], 0);
            if (!source || !assets[url]) return otio_reject(error, @"Missing connected clip media or source trim");
            [cx appendFormat:@"\n                        <%@ ref=\"%@\" lane=\"%ld\" name=\"%@\""
                    @" offset=\"%@\" start=\"%@\" duration=\"%@\"",
                audio ? @"audio" : @"asset-clip", assets[url], (long)lane, otio_esc(child[@"name"] ?: @"Clip"),
                offset, source, duration];
            if (audio) {
                NSString *role = otio_fcpxMeta(child)[@"role"] ?: @"dialogue";
                [cx appendFormat:@" role=\"%@\"", otio_esc(role)];
            } else {
                [cx appendFormat:@" format=\"%@\" srcEnable=\"video\"", assetFormats[url]];
            }
            if (child[@"enabled"] && ![child[@"enabled"] boolValue]) [cx appendString:@" enabled=\"0\""];
            NSString *markers = otio_clipMarkers(child, error);
            if (!markers) return nil;
            if (markers.length) [cx appendFormat:@">%@</%@>", markers, audio ? @"audio" : @"asset-clip"];
            else [cx appendString:@"/>"];
        }
    }

    // ---- Assemble FCPXML ----
    NSMutableString *xml = [NSMutableString string];
    [xml appendString:@"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE fcpxml>\n"];
    [xml appendFormat:@"<fcpxml version=\"1.14\">\n    <resources>\n"];
    [xml appendFormat:@"        <format id=\"r1\" frameDuration=\"%@\" width=\"%d\" height=\"%d\" name=\"%@\"/>\n",
        frameDur, width, height, fmtName];
    [xml appendFormat:@"        <effect id=\"%@\" name=\"Cross Dissolve\" uid=\"FxPlug:4731E73A-8DAC-4113-9A30-AE85B1761265\"/>\n", crossDissolveEffectId];
    [xml appendFormat:@"        <effect id=\"%@\" name=\"Audio Crossfade\" uid=\"FFAudioTransition\"/>\n", audioCrossfadeEffectId];
    [xml appendFormat:@"        <effect id=\"%@\" name=\"Basic Title\" uid=\".../Titles.localized/Bumper:Opener.localized/Basic Title.localized/Basic Title.moti\"/>\n", basicTitleEffectId];
    [xml appendString:effectXml]; // clip effect resources
    [xml appendString:assetXml];
    [xml appendString:@"    </resources>\n"];
    [xml appendFormat:@"    <event name=\"%@\">\n", otio_esc(projectName)];

    [xml appendString:browserXml];
    [xml appendFormat:@"        <project name=\"%@\">\n", otio_esc(projectName)];
    [xml appendFormat:@"            <sequence format=\"r1\" duration=\"%@\" tcStart=\"%@\" tcFormat=\"NDF\">\n",
        otio_seconds(sequenceDuration, scale), otio_seconds(origin, scale)];
    [xml appendString:@"                <spine>\n"];
    for (NSDictionary *si in spineItems) {
        NSString *type = si[@"type"];
        [xml appendFormat:@"                    %@", si[@"openTag"]];
        if (![type isEqual:@"transition"])
            [xml appendFormat:@"%@%@</%@>", si[@"childXml"], si[@"markers"] ?: @"", type];
        [xml appendString:@"\n"];
    }

    [xml appendString:@"                </spine>\n"];
    [xml appendString:@"            </sequence>\n"];
    [xml appendString:@"        </project>\n"];
    [xml appendString:@"    </event>\n"];
    [xml appendString:@"</fcpxml>\n"];

    NSXMLDocument *document = [[NSXMLDocument alloc] initWithXMLString:xml
        options:NSXMLNodeLoadExternalEntitiesNever error:nil];
    if (!SpliceKit_FCPXMLReferencesValid(document) ||
        [document nodesForXPath:@"/fcpxml/event/project/sequence/spine" error:nil].count != 1)
        return otio_reject(error, @"Native conversion produced an incomplete timeline or invalid resource reference");
    SpliceKit_log(@"[OTIO] Converted %@ → FCPXML (%lu bytes, %lu spine items, %lu assets)",
        otioPath.lastPathComponent, (unsigned long)xml.length,
        (unsigned long)spineItems.count, (unsigned long)assets.count);
    return xml;
}

static NSString *otio_convertSafely(NSString *path, NSString **error, NSDictionary **adapterInput) {
    if (adapterInput) *adapterInput = nil;
    @try {
        return otio_convert(path, error, adapterInput);
    } @catch (NSException *exception) {
        SpliceKit_log(@"[OTIO] Cannot convert input: %@", exception.reason);
        return otio_reject(error, @"Malformed or unsupported OTIO timeline");
    }
}

NSString *SpliceKit_otioToFCPXMLWithError(NSString *path, NSString **error) {
    return otio_convertSafely(path, error, NULL);
}

NSString *SpliceKit_otioToFCPXML(NSString *path) {
    return SpliceKit_otioToFCPXMLWithError(path, NULL);
}

static BOOL SpliceKit_directTimelineXML(NSString *ext) {
    return [@[@"fcpxml", @"fcpxmld", @"xml"] containsObject:ext];
}

// Capture on acceptance of the open panel, before even scheduling conversion.
// Other formats use the existing file handoff with its own destination choice.
static NSDictionary *SpliceKit_captureTimelineImport(NSString *path) {
    NSString *ext = path.pathExtension.lowercaseString;
    return (SpliceKit_directTimelineXML(ext) || [ext isEqual:@"otio"]) ? SpliceKit_captureImportDestination() : nil;
}

static BOOL otio_relativePath(NSString *value) {
    if (![value isKindOfClass:NSString.class] || !value.length || [value hasPrefix:@"/"]) return NO;
    return ![NSURL URLWithString:[value stringByReplacingOccurrencesOfString:@" " withString:@"%20"]].scheme.length;
}

// A positional reader may resolve media against the directory of its input.
// Include inactive references, image sequences and preserved FCPXML metadata.
static BOOL otio_needsMediaDirectory(id node) {
    if (otio_dict(node)) {
        if (otio_relativePath(node[@"target_url"]) || otio_relativePath(node[@"target_url_base"]) ||
            otio_relativePath(node[@"src"])) return YES;
        for (id key in node) if (otio_needsMediaDirectory(node[key])) return YES;
    } else {
        for (id child in otio_array(node)) if (otio_needsMediaDirectory(child)) return YES;
    }
    return NO;
}

// Some readers pass relative URLs through to XML. A pasteboard has no base
// URL, so anchor those references before releasing the temporary input.
static NSString *otio_resolveAdapterMedia(NSString *xml, NSString *parent) {
    NSXMLDocument *doc = [[NSXMLDocument alloc] initWithXMLString:xml options:NSXMLNodeLoadExternalEntitiesNever error:nil];
    NSArray *sources = [doc nodesForXPath:@"//asset/@src | //media-rep/@src" error:nil];
    if (!sources) return nil;
    NSURL *base = [NSURL fileURLWithPath:parent isDirectory:YES];
    BOOL changed = NO;
    for (NSXMLNode *src in sources) {
        if (!otio_relativePath(src.stringValue)) continue;
        NSString *encoded = [src.stringValue stringByReplacingOccurrencesOfString:@" " withString:@"%20"];
        NSURL *resolved = [NSURL URLWithString:encoded relativeToURL:base].absoluteURL;
        if (!resolved.isFileURL || !resolved.path.length) return nil;
        src.stringValue = resolved.absoluteString;
        changed = YES;
    }
    return changed ? doc.XMLString : xml;
}

// Check the actual descriptor against the scanned bytes. A failed write can
// authorize cleanup of only the exact prefix this call created.
static NSDictionary *otio_inputIdentity(NSString *path, int fd, NSData *data, NSUInteger written) {
    struct stat file;
    if (fstat(fd, &file) || !S_ISREG(file.st_mode) || file.st_nlink != 1 || file.st_size != (off_t)written)
        return nil;
    NSDictionary *identity = SpliceKit_XMLApprovedDestination(path);
    if (![identity[@"device"] isEqual:@(file.st_dev)] || ![identity[@"inode"] isEqual:@(file.st_ino)] ||
        ![identity[@"size"] isEqual:@(written)]) return nil;
    unsigned char buffer[32768];
    const unsigned char *bytes = data.bytes;
    for (NSUInteger offset = 0; offset < written;) {
        ssize_t count = pread(fd, buffer, MIN(sizeof(buffer), written - offset), (off_t)offset);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0 || memcmp(buffer, bytes + offset, (size_t)count)) return nil;
        offset += (NSUInteger)count;
    }
    return identity;
}

static NSString *otio_runCheckedAdapter(NSDictionary *input, NSString *path, NSString *stage,
    NSString *(^adapter)(NSString *, NSString *, NSString **), NSString **xml) {
    NSData *data = input[@"bytes"];
    BOOL relative = otio_needsMediaDirectory(input[@"document"]);
    NSString *parent = [NSURL fileURLWithPath:path isDirectory:NO].path.stringByDeletingLastPathComponent;
    NSString *source = relative ?
        [parent stringByAppendingPathComponent:[NSString stringWithFormat:@".splicekit-%@.otio", NSUUID.UUID.UUIDString]] :
        [stage.stringByDeletingLastPathComponent stringByAppendingPathComponent:path.lastPathComponent];
    int fd = open(source.fileSystemRepresentation, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0400);
    if (fd < 0) return relative ?
        @"Cannot create a private OTIO copy beside the relative media. Use a writable folder or absolute media URLs." :
        @"Cannot create a private OTIO input";
    NSDictionary *identity = nil;
    @try {
        struct stat file;
        BOOL privateFile = !fstat(fd, &file) && S_ISREG(file.st_mode) && file.st_nlink == 1 &&
                           file.st_uid == geteuid() && (file.st_mode & 0777) == 0400;
        NSUInteger written = 0;
        const unsigned char *bytes = data.bytes;
        while (privateFile && written < data.length && !NSThread.currentThread.isCancelled) {
            ssize_t count = write(fd, bytes + written, MIN((NSUInteger)65536, data.length - written));
            if (count < 0 && errno == EINTR) continue;
            if (count <= 0) break;
            written += (NSUInteger)count;
        }
        identity = otio_inputIdentity(source, fd, data, written);
        if (NSThread.currentThread.isCancelled) return @"Import cancelled before adapter conversion";
        if (!privateFile || !identity || written != data.length)
            return @"Cannot verify a private copy of the checked OTIO input. No import was sent.";
        NSString *failure = adapter(source, stage, xml);
        if (failure) return failure;
        if (![identity isEqual:SpliceKit_XMLApprovedDestination(source)])
            return @"The adapter input changed during conversion. No import was sent.";
        if (!*xml) *xml = [NSString stringWithContentsOfFile:stage encoding:NSUTF8StringEncoding error:nil];
        if (relative && [*xml length]) {
            *xml = otio_resolveAdapterMedia(*xml, parent);
            if (!*xml) return @"Cannot resolve a relative media reference in the converted timeline";
        }
        return nil;
    } @finally {
        if (identity) SpliceKit_removeXMLCapture(@{@"path": source, @"fileIdentity": identity});
        close(fd);
    }
}

// Resolve all conversion choices before the single import call. In particular
// a missing acknowledgment is never a reason to launch another converter.
static NSDictionary *SpliceKit_importTimelineFile(NSString *path, NSDictionary *capture,
    NSString *(^adapter)(NSString *source, NSString *destination, NSString **convertedXML)) {
    NSString *ext = path.pathExtension.lowercaseString;
    BOOL direct = SpliceKit_directTimelineXML(ext);
    BOOL otio = [ext isEqual:@"otio"];
    NSString *token = capture[@"destinationToken"];
    if (capture[@"error"]) return capture;
    if ((direct || otio) && (![capture[@"status"] isEqual:@"ok"] ||
        ![token isKindOfClass:NSString.class] || !token.length))
        return @{@"error": @"Missing import destination. No import was sent."};
    if (NSThread.currentThread.isCancelled) return @{@"error": @"Import cancelled before conversion"};
    NSString *xml = nil;
    if (direct) {
        NSString *input = [ext isEqual:@"fcpxmld"] ? [path stringByAppendingPathComponent:@"Info.fcpxml"] : path;
        NSError *readError = nil;
        xml = [NSString stringWithContentsOfFile:input encoding:NSUTF8StringEncoding error:&readError];
        if (!xml) return @{@"error": readError.localizedDescription ?: @"Cannot read FCPXML"};
    } else {
        NSString *reason = nil;
        NSDictionary *checked = nil;
        if (otio) {
            xml = otio_convertSafely(path, &reason, &checked);
            if (!xml && !checked) return @{@"error": reason ?: @"Cannot verify OTIO input before conversion"};
        } else if (![@[@"otioz", @"otiod", @"edl", @"aaf"] containsObject:ext])
            return @{@"error": @"Unsupported timeline format"};
        if (!xml) {
            NSString *folder = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
            struct stat original;
            if (mkdir(folder.fileSystemRepresentation, 0700) || lstat(folder.fileSystemRepresentation, &original))
                return @{@"error": @"Cannot stage the import"};
            NSString *stage = [folder stringByAppendingPathComponent:@"timeline.fcpxml"];
            @try {
                NSString *failure = otio ? otio_runCheckedAdapter(checked, path, stage, adapter, &xml) :
                                           adapter(path, stage, &xml);
                if (failure) return @{@"error": reason ? [NSString stringWithFormat:@"%@. %@", reason, failure] : failure};
                if (!otio && !xml) xml = [NSString stringWithContentsOfFile:stage encoding:NSUTF8StringEncoding error:nil];
                if (!xml.length) return @{@"error": @"The adapter produced no FCPXML"};
            } @finally {
                // Current adapters return XML on stdout. A legacy file has no
                // ownership receipt, even after a successful exit. Leave it intact.
                struct stat current;
                if (!lstat(folder.fileSystemRepresentation, &current) &&
                    current.st_dev == original.st_dev && current.st_ino == original.st_ino)
                    rmdir(folder.fileSystemRepresentation);
            }
        }
    }
    if (NSThread.currentThread.isCancelled) return @{@"error": @"Import cancelled before submission"};
    if (!direct && !otio)
        return SpliceKit_handleFCPXMLImport(@{@"xml": xml, @"internal": @NO, @"requireProject": @YES});
    NSDictionary *receipt = SpliceKit_handleFCPXMLImport(@{@"xml": xml, @"internal": @YES,
        @"expectedDestinationToken": token, @"allowFileFallback": @NO, @"requireProject": direct ? @NO : @YES});
    if (receipt[@"error"]) return receipt;
    if (![receipt[@"importOK"] isEqual:@YES] || ![receipt[@"destinationToken"] isEqual:token] ||
        !([receipt[@"status"] isEqual:@"accepted"] || [receipt[@"status"] isEqual:@"imported"]))
        return @{@"error": @"Unconfirmed import destination. Inspect the library before retrying.", @"importOK": @NO};
    return receipt;
}

// Preserve the save panel's decision across conversion, including when the
// configured executable implements the old three-argument overwrite protocol.
static NSDictionary *SpliceKit_publishAdapterExport(NSDictionary *capture, NSString *path, NSDictionary *approval,
    NSString *(^adapter)(NSString *source, NSString *destination)) {
    NSString *source = capture[@"path"], *ext = path.pathExtension.lowercaseString;
    if (![@[@"otio", @"edl", @"aaf", @"otioz", @"otiod"] containsObject:ext])
        return @{@"error": @"Unsupported timeline format"};
    if (![SpliceKit_XMLApprovedDestination(source) isEqual:capture[@"fileIdentity"]] ||
        [approval isEqual:capture[@"fileIdentity"]]) return @{@"error": @"Invalid or changed conversion source"};
    if (approval && ([ext isEqual:@"otiod"] || [ext isEqual:@"otioz"]))
        return @{@"error": @"Timeline bundles require a fresh filename."};
    if (![ext isEqual:@"otiod"]) {
        // All regular files use the same exclusive create and recoverable
        // exchange as XML and music. The adapter sees only a private filename.
        return SpliceKit_exportFile(path, ext, approval ? @YES : @NO, approval, INFINITY, nil,
            ^NSString *(NSString *stage) {
                return adapter(source, stage);
            }, ^NSString *(NSString *stage, NSDictionary *candidate) {
                return [SpliceKit_XMLApprovedDestination(source) isEqual:capture[@"fileIdentity"]] ?
                    nil : @"The captured FCPXML changed during conversion";
            });
    }

    // Directory bundles have no single-file identity or hard-link fallback.
    NSString *parent = path.stringByDeletingLastPathComponent;
    for (NSString *directory in @[parent, parent.stringByResolvingSymlinksInPath])
        for (NSString *part in directory.pathComponents)
            if ([part.pathExtension.lowercaseString isEqual:@"fcpxmld"])
                return @{@"error": @"Choose a path outside the FCPXML package"};
    struct stat directory, original;
    if (stat(parent.fileSystemRepresentation, &directory) || !S_ISDIR(directory.st_mode))
        return @{@"error": @"Invalid output directory"};
    if (!lstat(path.fileSystemRepresentation, &original) || errno != ENOENT)
        return @{@"error": @"Timeline bundles require a fresh filename."};

    NSString *folder = [parent stringByAppendingPathComponent:[@".splicekit-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    NSString *stage = [folder stringByAppendingPathComponent:path.lastPathComponent];
    struct stat privateDirectory;
    if (mkdir(folder.fileSystemRepresentation, 0700) || lstat(folder.fileSystemRepresentation, &privateDirectory))
        return @{@"error": @"Cannot stage the conversion"};
    @try {
        NSString *failure = adapter(source, stage);
        if (failure) return SpliceKit_reportRetainedStage(@{@"error": failure}, stage);
        struct stat generated, current;
        NSArray *members = !lstat(stage.fileSystemRepresentation, &generated) && S_ISDIR(generated.st_mode) ?
            [NSFileManager.defaultManager contentsOfDirectoryAtPath:stage error:nil] : nil;
        if (!members.count)
            return SpliceKit_reportRetainedStage(@{@"error": @"The adapter did not produce a complete timeline bundle"}, stage);
        if (![SpliceKit_XMLApprovedDestination(source) isEqual:capture[@"fileIdentity"]] ||
            stat(parent.fileSystemRepresentation, &current) || current.st_dev != directory.st_dev || current.st_ino != directory.st_ino ||
            lstat(folder.fileSystemRepresentation, &current) || current.st_dev != privateDirectory.st_dev || current.st_ino != privateDirectory.st_ino)
            return SpliceKit_reportRetainedStage(@{@"error": @"Source or directory changed during conversion"}, stage);
        if (renamex_np(stage.fileSystemRepresentation, path.fileSystemRepresentation, RENAME_EXCL))
            return SpliceKit_reportRetainedStage(
                @{@"error": @"Choose a fresh bundle name on a writable volume supporting exclusive rename."}, stage);
        // A competing edit can empty the published directory without changing
        // its inode. Allow additional entries while checking the original names.
        NSArray *published = !lstat(path.fileSystemRepresentation, &current) && S_ISDIR(current.st_mode) &&
            current.st_dev == generated.st_dev && current.st_ino == generated.st_ino ?
            [NSFileManager.defaultManager contentsOfDirectoryAtPath:path error:nil] : nil;
        if (!published.count || ![[NSSet setWithArray:members] isSubsetOfSet:[NSSet setWithArray:published]])
            return @{@"error": @"The published bundle changed. Inspect the destination before retrying.",
                     @"path": path, @"uncertain": @YES};
        return @{@"status": @"ok", @"path": path};
    } @finally {
        struct stat current;
        if (!lstat(folder.fileSystemRepresentation, &current) &&
            current.st_dev == privateDirectory.st_dev && current.st_ino == privateDirectory.st_ino)
            rmdir(folder.fileSystemRepresentation);
    }
}

#ifndef SPLICEKIT_OTIO_CONVERTER_ONLY
#pragma mark - OpenTimelineIO Import / Export

// The optional adapter takes file paths as separate arguments and reports failures on stderr.
static NSString *SpliceKit_convertTimelineFile(NSString *operation, NSString *source, NSString *destination,
                                              NSString **convertedXML) {
    NSString *adapter = NSProcessInfo.processInfo.environment[@"SPLICEKIT_OTIO_ADAPTER"];
    if (!adapter.length) adapter = [NSHomeDirectory() stringByAppendingPathComponent:@".local/bin/splicekit-otio-adapter"];
    if (!adapter.isAbsolutePath || ![NSFileManager.defaultManager isExecutableFileAtPath:adapter]) {
        return @"This format needs an external OpenTimelineIO adapter. Install the checkout’s MCP/otio-adapter at ~/.local/bin/splicekit-otio-adapter or set SPLICEKIT_OTIO_ADAPTER to its absolute path.";
    }
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:adapter];
    task.arguments = @[operation, source, destination];
    task.standardInput = NSFileHandle.fileHandleWithNullDevice;
    NSPipe *errors = [NSPipe pipe];
    task.standardError = errors;
    NSPipe *output = nil;
    if (convertedXML) {
        NSMutableDictionary *environment = [NSProcessInfo.processInfo.environment mutableCopy];
        environment[@"SPLICEKIT_OTIO_MENU_XML"] = @"1";
        task.environment = environment;
        task.standardOutput = output = [NSPipe pipe];
    } else task.standardOutput = NSFileHandle.fileHandleWithNullDevice;
    NSError *error = nil;
    if (![task launchAndReturnError:&error]) return error.localizedDescription ?: @"Could not start the external OpenTimelineIO adapter.";
    __block NSData *converted = nil;
    dispatch_group_t readers = dispatch_group_create();
    if (output) dispatch_group_async(readers, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        converted = [output.fileHandleForReading readDataToEndOfFile];
    });
    NSData *details = [errors.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    dispatch_group_wait(readers, DISPATCH_TIME_FOREVER);
    if (task.terminationStatus == 0) {
        if (convertedXML && converted.length) {
            id result = [NSJSONSerialization JSONObjectWithData:converted options:0 error:nil];
            if ([result isKindOfClass:NSDictionary.class] && [result[@"fcpxml"] isKindOfClass:NSString.class])
                *convertedXML = result[@"fcpxml"];
        }
        return nil;
    }
    NSString *message = [[NSString alloc] initWithData:details encoding:NSUTF8StringEncoding];
    return message.length ? message : @"The external OpenTimelineIO adapter failed.";
}

static void SpliceKit_showTimelineConversionError(NSString *title, NSString *message) {
    SpliceKit_log(@"[OTIO] %@: %@", title, message);
    dispatch_async(dispatch_get_main_queue(), ^{
        NSAlert *alert = [NSAlert new];
        alert.messageText = title;
        alert.informativeText = message;
        alert.alertStyle = NSAlertStyleWarning;
        [alert runModal];
    });
}

- (void)exportOTIO:(id)sender {
    // Step 1: Export FCPXML from FCP to a temp file
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *tmpFcpxml = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSUUID.UUID.UUIDString stringByAppendingPathExtension:@"fcpxml"]];
        NSDictionary *exportResult = SpliceKit_handleFCPXMLExport(@{@"path": tmpFcpxml});
        if (![exportResult[@"status"] isEqual:@"ok"] || ![exportResult[@"bytes"] unsignedLongLongValue]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                NSAlert *alert = [[NSAlert alloc] init];
                alert.messageText = @"Export Failed";
                alert.informativeText = exportResult[@"error"] ?: @"Failed to export a complete FCPXML timeline.";
                alert.alertStyle = NSAlertStyleWarning;
                [alert addButtonWithTitle:@"OK"];
                [alert runModal];
            });
            return;
        }

        // Step 2: Show save panel on main thread
        dispatch_async(dispatch_get_main_queue(), ^{
            NSSavePanel *panel = [NSSavePanel savePanel];
            panel.title = @"Export Timeline (OpenTimelineIO)";
            panel.nameFieldStringValue = @"Timeline.otio";
            panel.allowedContentTypes = @[
                [UTType typeWithFilenameExtension:@"otio"],
                [UTType typeWithFilenameExtension:@"otioz"],
                [UTType typeWithFilenameExtension:@"otiod"],
                [UTType typeWithFilenameExtension:@"fcpxml"],
                [UTType typeWithFilenameExtension:@"fcpxmld"],
                [UTType typeWithFilenameExtension:@"xml"],
                [UTType typeWithFilenameExtension:@"edl"],
                [UTType typeWithFilenameExtension:@"aaf"],
            ];
            panel.allowsOtherFileTypes = YES;

            if ([panel runModal] != NSModalResponseOK || !panel.URL) {
                SpliceKit_removeXMLCapture(exportResult);
                return;
            }

            NSString *outPath = panel.URL.path;
            NSString *ext = outPath.pathExtension.lowercaseString;
            BOOL xml = SpliceKit_directTimelineXML(ext);
            NSDictionary *approval = SpliceKit_XMLApprovedDestination(outPath);

            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                NSDictionary *published = xml ? SpliceKit_publishFCPXMLCopy(exportResult, outPath, approval) :
                    SpliceKit_publishAdapterExport(exportResult, outPath, approval,
                    ^NSString *(NSString *source, NSString *stage) {
                        return SpliceKit_convertTimelineFile(@"export", source, stage, NULL);
                    });
                SpliceKit_removeXMLCapture(exportResult);
                if (published[@"error"]) {
                    SpliceKit_showTimelineConversionError(@"Export Failed", published[@"error"]);
                } else {
                    SpliceKit_log(@"[OTIO] Exported to %@ (%@)", outPath, ext.uppercaseString);
                    if (published[@"recoveryPath"])
                        SpliceKit_log(@"[OTIO] Previous file retained at %@", published[@"recoveryPath"]);
                }
            });
        });
    });
}

- (void)importOTIO:(id)sender {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.title = @"Import Timeline (OpenTimelineIO)";
    panel.allowedContentTypes = @[
        [UTType typeWithFilenameExtension:@"otio"],
        [UTType typeWithFilenameExtension:@"otioz"],
        [UTType typeWithFilenameExtension:@"otiod"],
        [UTType typeWithFilenameExtension:@"edl"],
        [UTType typeWithFilenameExtension:@"aaf"],
        [UTType typeWithFilenameExtension:@"fcpxml"],
        [UTType typeWithFilenameExtension:@"fcpxmld"],
        [UTType typeWithFilenameExtension:@"xml"],
    ];
    panel.allowsOtherFileTypes = YES;
    panel.allowsMultipleSelection = NO;

    if ([panel runModal] != NSModalResponseOK || !panel.URL) return;

    NSString *inPath = panel.URL.path;
    NSDictionary *destinationCapture = SpliceKit_captureTimelineImport(inPath);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *reply = SpliceKit_importTimelineFile(inPath, destinationCapture, ^NSString *(NSString *source, NSString *destination, NSString **xml) {
            return SpliceKit_convertTimelineFile(@"import", source, destination, xml);
        });
        if (![reply[@"importOK"] boolValue]) {
            SpliceKit_showTimelineConversionError(@"Import Failed", reply[@"error"] ?: @"No import acknowledgement");
        } else {
            SpliceKit_log(@"[OTIO] %@ import %@ for %@", reply[@"importKind"], reply[@"status"], inPath);
        }
    });
}

- (BOOL)validateMenuItem:(NSMenuItem *)menuItem {
    if (menuItem.action == @selector(toggleSections:)) {
        NSDictionary *state = SpliceKit_handleSectionsGet(@{});
        menuItem.state = [state[@"installed"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
    } else if (menuItem.action == @selector(toggleOverviewBar:)) {
        menuItem.state = SpliceKit_isTimelineOverviewBarEnabled() ? NSControlStateValueOn : NSControlStateValueOff;
    } else if (menuItem.action == @selector(toggleTimelinePerformanceMode:)) {
        menuItem.state = SpliceKit_isTimelinePerformanceModeEnabled() ? NSControlStateValueOn : NSControlStateValueOff;
    }
    return YES;
}

#pragma mark - Lua Scripts Menu

// Run a .lua script when its menu item is clicked.
// The full path is stored in the menu item's representedObject.
- (void)runLuaScript:(id)sender {
    NSMenuItem *item = (NSMenuItem *)sender;
    NSString *path = item.representedObject;
    if (!path) return;

    SpliceKit_log(@"[Lua] Running script: %@", [path lastPathComponent]);

    // Run on a background thread so the menu dismisses immediately
    // and the main thread stays free for SpliceKit_executeOnMainThread callbacks.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *result = SpliceKitLua_executeFile(path);
        NSString *error = result[@"error"];
        NSString *output = result[@"output"];
        if (error) {
            SpliceKit_log(@"[Lua] Error in %@: %@", [path lastPathComponent], error);
        } else if (output.length > 0) {
            SpliceKit_log(@"[Lua] %@: %@", [path lastPathComponent], output);
        } else {
            SpliceKit_log(@"[Lua] %@ completed", [path lastPathComponent]);
        }
    });
}

// Open the scripts folder in Finder so the user can add/edit scripts.
- (void)openLuaScriptsFolder:(id)sender {
    NSString *appSupport = [NSSearchPathForDirectoriesInDomains(
        NSApplicationSupportDirectory, NSUserDomainMask, YES) firstObject];
    NSString *scriptsDir = [appSupport stringByAppendingPathComponent:@"SpliceKit/lua/menu"];
    // Create the directory if it doesn't exist yet
    [[NSFileManager defaultManager] createDirectoryAtPath:scriptsDir
                              withIntermediateDirectories:YES
                                              attributes:nil
                                                   error:nil];
    [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:scriptsDir]];
}

// NSMenuDelegate — rebuild the Lua Scripts submenu every time it opens.
// This picks up newly added/removed scripts without restarting FCP.
- (void)menuNeedsUpdate:(NSMenu *)menu {
    if (menu != self.luaScriptsMenu) return;

    [menu removeAllItems];

    NSString *appSupport = [NSSearchPathForDirectoriesInDomains(
        NSApplicationSupportDirectory, NSUserDomainMask, YES) firstObject];
    NSString *menuDir = [appSupport stringByAppendingPathComponent:@"SpliceKit/lua/menu"];

    // Create the directory if it doesn't exist
    [[NSFileManager defaultManager] createDirectoryAtPath:menuDir
                              withIntermediateDirectories:YES
                                              attributes:nil
                                                   error:nil];

    // Enumerate .lua files, sorted alphabetically
    NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:menuDir error:nil];
    NSMutableArray *luaFiles = [NSMutableArray array];
    for (NSString *file in files) {
        if ([file.pathExtension isEqualToString:@"lua"]) {
            [luaFiles addObject:file];
        }
    }
    [luaFiles sortUsingSelector:@selector(localizedCaseInsensitiveCompare:)];

    if (luaFiles.count == 0) {
        NSMenuItem *emptyItem = [[NSMenuItem alloc]
            initWithTitle:@"No scripts — add .lua files to menu/ folder"
                   action:nil
            keyEquivalent:@""];
        emptyItem.enabled = NO;
        [menu addItem:emptyItem];
    } else {
        for (NSString *file in luaFiles) {
            // Display name: strip .lua extension and leading numbers/underscores
            // "01_blade_every_2s.lua" → "blade every 2s"
            NSString *displayName = [file stringByDeletingPathExtension];
            // Strip leading "01_", "02_" etc. for ordering without showing numbers
            NSRegularExpression *regex = [NSRegularExpression
                regularExpressionWithPattern:@"^\\d+[_\\-\\s]+"
                                     options:0 error:nil];
            displayName = [regex stringByReplacingMatchesInString:displayName
                                                         options:0
                                                           range:NSMakeRange(0, displayName.length)
                                                withTemplate:@""];
            // Replace underscores with spaces
            displayName = [displayName stringByReplacingOccurrencesOfString:@"_" withString:@" "];

            NSString *fullPath = [menuDir stringByAppendingPathComponent:file];

            NSMenuItem *item = [[NSMenuItem alloc]
                initWithTitle:displayName
                       action:@selector(runLuaScript:)
                keyEquivalent:@""];
            item.target = [SpliceKitMenuController shared];
            item.representedObject = fullPath;
            item.enabled = YES;

            // Read the first comment line for a tooltip
            NSString *content = [NSString stringWithContentsOfFile:fullPath
                                                         encoding:NSUTF8StringEncoding
                                                            error:nil];
            if (content) {
                // Look for first "-- " comment line
                for (NSString *line in [content componentsSeparatedByString:@"\n"]) {
                    NSString *trimmed = [line stringByTrimmingCharactersInSet:
                        [NSCharacterSet whitespaceCharacterSet]];
                    if ([trimmed hasPrefix:@"-- "] && trimmed.length > 3) {
                        item.toolTip = [trimmed substringFromIndex:3];
                        break;
                    } else if ([trimmed hasPrefix:@"--[["]) {
                        // Multi-line comment — grab the next non-empty line
                        continue;
                    } else if (trimmed.length > 0 && ![trimmed hasPrefix:@"--"]) {
                        break; // hit code, stop looking
                    } else if (trimmed.length > 2 && [trimmed hasPrefix:@"  "]) {
                        // Indented line inside --[[ block — use as tooltip
                        item.toolTip = [trimmed stringByTrimmingCharactersInSet:
                            [NSCharacterSet whitespaceCharacterSet]];
                        break;
                    }
                }
            }

            [menu addItem:item];
        }
    }

    [menu addItem:[NSMenuItem separatorItem]];

    // "Open Scripts Folder" item at the bottom
    NSMenuItem *openFolderItem = [[NSMenuItem alloc]
        initWithTitle:@"Open Scripts Folder..."
               action:@selector(openLuaScriptsFolder:)
        keyEquivalent:@""];
    openFolderItem.target = [SpliceKitMenuController shared];
    openFolderItem.enabled = YES;
    [menu addItem:openFolderItem];
}

- (void)toggleEffectDragAsAdjustmentClip:(id)sender {
    BOOL newState = !SpliceKit_isEffectDragAsAdjustmentClipEnabled();
    SpliceKit_setEffectDragAsAdjustmentClipEnabled(newState);
    if ([sender isKindOfClass:[NSMenuItem class]]) {
        [(NSMenuItem *)sender setState:newState ? NSControlStateValueOn : NSControlStateValueOff];
    }
}

- (void)toggleViewerPinchZoom:(id)sender {
    BOOL newState = !SpliceKit_isViewerPinchZoomEnabled();
    SpliceKit_setViewerPinchZoomEnabled(newState);
    if ([sender isKindOfClass:[NSMenuItem class]]) {
        [(NSMenuItem *)sender setState:newState ? NSControlStateValueOn : NSControlStateValueOff];
    }
}

- (void)toggleVideoOnlyKeepsAudioDisabled:(id)sender {
    BOOL newState = !SpliceKit_isVideoOnlyKeepsAudioDisabledEnabled();
    SpliceKit_setVideoOnlyKeepsAudioDisabledEnabled(newState);
    if ([sender isKindOfClass:[NSMenuItem class]]) {
        [(NSMenuItem *)sender setState:newState ? NSControlStateValueOn : NSControlStateValueOff];
    }
}

- (void)toggleSuppressAutoImport:(id)sender {
    BOOL newState = !SpliceKit_isSuppressAutoImportEnabled();
    SpliceKit_setSuppressAutoImportEnabled(newState);
    if ([sender isKindOfClass:[NSMenuItem class]]) {
        [(NSMenuItem *)sender setState:newState ? NSControlStateValueOn : NSControlStateValueOff];
    }
}

// --- Playback Speed ladder editors ---

static NSString *SpliceKit_ladderToString(NSArray<NSNumber *> *ladder) {
    NSMutableArray *strs = [NSMutableArray array];
    for (NSNumber *n in ladder) {
        float v = [n floatValue];
        if (v == (int)v) [strs addObject:[NSString stringWithFormat:@"%d", (int)v]];
        else [strs addObject:[NSString stringWithFormat:@"%.1f", v]];
    }
    return [strs componentsJoinedByString:@", "];
}

static NSArray<NSNumber *> *SpliceKit_parseLadderString(NSString *str) {
    NSMutableArray *result = [NSMutableArray array];
    for (NSString *part in [str componentsSeparatedByString:@","]) {
        NSString *trimmed = [part stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (trimmed.length > 0) {
            float val = [trimmed floatValue];
            if (val > 0.0f) [result addObject:@(val)];
        }
    }
    // Sort ascending
    [result sortUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
        return [a compare:b];
    }];
    return result;
}

- (void)editLLadder:(id)sender {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"L Key Speeds";
        alert.informativeText = @"Each press of L advances to the next speed.\nEnter values separated by commas:";
        [alert addButtonWithTitle:@"Save"];
        [alert addButtonWithTitle:@"Cancel"];
        NSTextField *input = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 280, 24)];
        input.stringValue = SpliceKit_ladderToString(SpliceKit_getLLadder());
        alert.accessoryView = input;
        [alert.window makeFirstResponder:input];
        if ([alert runModal] == NSAlertFirstButtonReturn) {
            NSArray *speeds = SpliceKit_parseLadderString(input.stringValue);
            if (speeds.count > 0) {
                SpliceKit_setLLadder(speeds);
                if ([sender isKindOfClass:[NSMenuItem class]])
                    [(NSMenuItem *)sender setTitle:
                        [NSString stringWithFormat:@"L Speeds: %@", SpliceKit_ladderToString(speeds)]];
            }
        }
    });
}

- (void)editJLadder:(id)sender {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"J Key Speeds";
        alert.informativeText = @"Each press of J advances to the next reverse speed.\nEnter values separated by commas:";
        [alert addButtonWithTitle:@"Save"];
        [alert addButtonWithTitle:@"Cancel"];
        NSTextField *input = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 280, 24)];
        input.stringValue = SpliceKit_ladderToString(SpliceKit_getJLadder());
        alert.accessoryView = input;
        [alert.window makeFirstResponder:input];
        if ([alert runModal] == NSAlertFirstButtonReturn) {
            NSArray *speeds = SpliceKit_parseLadderString(input.stringValue);
            if (speeds.count > 0) {
                SpliceKit_setJLadder(speeds);
                if ([sender isKindOfClass:[NSMenuItem class]])
                    [(NSMenuItem *)sender setTitle:
                        [NSString stringWithFormat:@"J Speeds: %@", SpliceKit_ladderToString(speeds)]];
            }
        }
    });
}

- (void)setDefaultConformFit:(id)sender {
    SpliceKit_setDefaultSpatialConformType(@"fit");
    [self _updateConformMenuFromSender:sender];
}

- (void)setDefaultConformFill:(id)sender {
    SpliceKit_setDefaultSpatialConformType(@"fill");
    [self _updateConformMenuFromSender:sender];
}

- (void)setDefaultConformNone:(id)sender {
    SpliceKit_setDefaultSpatialConformType(@"none");
    [self _updateConformMenuFromSender:sender];
}

- (void)openSecondaryTimeline:(id)sender {
    NSDictionary *result = SpliceKit_dualTimelineOpen(@{});
    if (result[@"error"]) {
        SpliceKit_log(@"[DualTimeline] Open failed: %@", result[@"error"]);
        NSBeep();
    }
}

- (void)syncSecondaryTimelineRoot:(id)sender {
    NSDictionary *result = SpliceKit_dualTimelineSyncRoot(@{});
    if (result[@"error"]) {
        SpliceKit_log(@"[DualTimeline] Sync root failed: %@", result[@"error"]);
        NSBeep();
    }
}

- (void)openSelectedInSecondaryTimeline:(id)sender {
    NSDictionary *result = SpliceKit_dualTimelineOpenSelectedInSecondary(@{});
    if (result[@"error"]) {
        SpliceKit_log(@"[DualTimeline] Open selected failed: %@", result[@"error"]);
        NSBeep();
    }
}

- (void)focusPrimaryTimeline:(id)sender {
    NSDictionary *result = SpliceKit_dualTimelineFocus(@{@"pane": @"primary"});
    if (result[@"error"]) {
        SpliceKit_log(@"[DualTimeline] Focus primary failed: %@", result[@"error"]);
        NSBeep();
    }
}

- (void)focusSecondaryTimeline:(id)sender {
    NSDictionary *result = SpliceKit_dualTimelineFocus(@{@"pane": @"secondary"});
    if (result[@"error"]) {
        SpliceKit_log(@"[DualTimeline] Focus secondary failed: %@", result[@"error"]);
        NSBeep();
    }
}

- (void)closeSecondaryTimeline:(id)sender {
    NSDictionary *result = SpliceKit_dualTimelineClose(@{});
    if (result[@"error"]) {
        SpliceKit_log(@"[DualTimeline] Close failed: %@", result[@"error"]);
        NSBeep();
    }
}

- (void)_toggleSecondaryPanelNamed:(NSString *)panel {
    NSDictionary *result = SpliceKit_dualTimelineTogglePanel(@{
        @"pane": @"secondary",
        @"panel": panel ?: @"",
    });
    if (result[@"error"]) {
        SpliceKit_log(@"[DualTimeline] Toggle %@ failed: %@", panel ?: @"panel", result[@"error"]);
        NSBeep();
    }
}

- (void)toggleSecondaryBrowser:(id)sender {
    [self _toggleSecondaryPanelNamed:@"browser"];
}

- (void)toggleSecondaryTimelineIndex:(id)sender {
    [self _toggleSecondaryPanelNamed:@"timelineIndex"];
}

- (void)toggleSecondaryAudioMeters:(id)sender {
    [self _toggleSecondaryPanelNamed:@"audioMeters"];
}

- (void)toggleSecondaryEffectsBrowser:(id)sender {
    [self _toggleSecondaryPanelNamed:@"effectsBrowser"];
}

- (void)toggleSecondaryTransitionsBrowser:(id)sender {
    [self _toggleSecondaryPanelNamed:@"transitionsBrowser"];
}

- (void)_updateConformMenuFromSender:(id)sender {
    if (![sender isKindOfClass:[NSMenuItem class]]) return;
    NSMenu *menu = [(NSMenuItem *)sender menu];
    if (!menu) return;
    NSString *current = SpliceKit_getDefaultSpatialConformType();
    for (NSMenuItem *item in menu.itemArray) {
        NSString *tag = nil;
        if (item.action == @selector(setDefaultConformFit:)) tag = @"fit";
        else if (item.action == @selector(setDefaultConformFill:)) tag = @"fill";
        else if (item.action == @selector(setDefaultConformNone:)) tag = @"none";
        if (tag) {
            item.state = [current isEqualToString:tag] ? NSControlStateValueOn : NSControlStateValueOff;
        }
    }
}

- (void)updateToolbarButtonState:(BOOL)active {
    NSButton *btn = self.toolbarButton;
    if (!btn) return;
    btn.state = active ? NSControlStateValueOn : NSControlStateValueOff;
    // Match FCP's native toolbar style — active buttons get a blue accent tint
    if (active) {
        btn.contentTintColor = [NSColor controlAccentColor];
        btn.bezelColor = [NSColor colorWithWhite:0.0 alpha:0.5];
    } else {
        btn.contentTintColor = nil;
        btn.bezelColor = nil;
    }
}

- (void)updateLiveCamToolbarButtonState:(BOOL)active {
    NSButton *btn = self.liveCamToolbarButton;
    if (!btn) return;
    btn.state = active ? NSControlStateValueOn : NSControlStateValueOff;
    if (active) {
        btn.contentTintColor = [NSColor controlAccentColor];
        btn.bezelColor = [NSColor colorWithWhite:0.0 alpha:0.5];
    } else {
        btn.contentTintColor = nil;
        btn.bezelColor = nil;
    }
}

@end

static void SpliceKit_installMenu(void) {
    NSMenu *mainMenu = [NSApp mainMenu];
    if (!mainMenu) {
        SpliceKit_log(@"No main menu found - skipping menu install");
        return;
    }

    // Create "Splices" top-level menu
    NSMenu *bridgeMenu = [[NSMenu alloc] initWithTitle:@"Splices"];

    NSMenuItem *transcriptItem = [[NSMenuItem alloc]
        initWithTitle:@"Transcript Editor"
               action:@selector(toggleTranscriptPanel:)
        keyEquivalent:@"t"];
    transcriptItem.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagOption;
    transcriptItem.target = [SpliceKitMenuController shared];
    [bridgeMenu addItem:transcriptItem];

    NSMenuItem *captionItem = [[NSMenuItem alloc]
        initWithTitle:@"Social Captions"
               action:@selector(toggleCaptionPanel:)
        keyEquivalent:@"c"];
    captionItem.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagOption;
    captionItem.target = [SpliceKitMenuController shared];
    [bridgeMenu addItem:captionItem];

    NSMenuItem *liveCamItem = [[NSMenuItem alloc]
        initWithTitle:@"LiveCam"
               action:@selector(toggleLiveCamPanel:)
        keyEquivalent:@""];
    liveCamItem.target = [SpliceKitMenuController shared];
    [bridgeMenu addItem:liveCamItem];

    NSMenuItem *visionProItem = [[NSMenuItem alloc]
        initWithTitle:@"Vision Pro Preview"
               action:@selector(toggleVisionProPanel:)
        keyEquivalent:@""];
    visionProItem.target = [SpliceKitMenuController shared];
    [bridgeMenu addItem:visionProItem];

    NSMenuItem *paletteItem = [[NSMenuItem alloc]
        initWithTitle:@"Command Palette"
               action:@selector(toggleCommandPalette:)
        keyEquivalent:@"p"];
    paletteItem.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;
    paletteItem.target = [SpliceKitMenuController shared];
    [bridgeMenu addItem:paletteItem];

    NSMenuItem *luaItem = [[NSMenuItem alloc]
        initWithTitle:@"Lua REPL"
               action:@selector(toggleLuaPanel:)
        keyEquivalent:@"l"];
    luaItem.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagOption;
    luaItem.target = [SpliceKitMenuController shared];
    [bridgeMenu addItem:luaItem];

    NSMenuItem *sectionsItem = [[NSMenuItem alloc]
        initWithTitle:@"Sections"
               action:@selector(toggleSections:)
        keyEquivalent:@"s"];
    sectionsItem.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagOption;
    sectionsItem.target = [SpliceKitMenuController shared];
    [bridgeMenu addItem:sectionsItem];

    NSMenuItem *overviewItem = [[NSMenuItem alloc]
        initWithTitle:@"Overview"
               action:@selector(toggleOverviewBar:)
        keyEquivalent:@""];
    overviewItem.target = [SpliceKitMenuController shared];
    [bridgeMenu addItem:overviewItem];

    NSMenuItem *perfModeItem = [[NSMenuItem alloc]
        initWithTitle:@"Smooth Scroll"
               action:@selector(toggleTimelinePerformanceMode:)
        keyEquivalent:@""];
    perfModeItem.target = [SpliceKitMenuController shared];
    perfModeItem.toolTip = @"120Hz centered-scroll playback, suspended filmstrip "
                           @"updates during pinch/scroll, and Apple's hidden "
                           @"TLKOptimizedReload fast-path.";
    [bridgeMenu addItem:perfModeItem];

    NSMenuItem *mixerItem = [[NSMenuItem alloc]
        initWithTitle:@"Audio Mixer"
               action:@selector(toggleMixerPanel:)
        keyEquivalent:@"m"];
    mixerItem.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagOption;
    mixerItem.target = [SpliceKitMenuController shared];
    [bridgeMenu addItem:mixerItem];

#if defined(__arm64__)
    SpliceKit_safeInstall("RolesBasedMixer", ^{
        if (!SpliceKit_installRolesBasedMixer(bridgeMenu)) {
            SpliceKit_log(@"Roles Based Mixer unavailable. Check ~/Library/Logs/RolesBasedMixer/rb.log");
        }
    });
#endif

    [bridgeMenu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *muteAudioItem = [[NSMenuItem alloc]
        initWithTitle:@"Mute Audio"
               action:@selector(toggleMuteAudio:)
        keyEquivalent:@"m"];
    muteAudioItem.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagOption;
    muteAudioItem.target = [SpliceKitMenuController shared];
    [bridgeMenu addItem:muteAudioItem];

    // --- Lua Scripts submenu (dynamically populated) ---
    NSMenu *luaScriptsMenu = [[NSMenu alloc] initWithTitle:@"Lua Scripts"];
    luaScriptsMenu.delegate = [SpliceKitMenuController shared];
    luaScriptsMenu.autoenablesItems = NO;
    [SpliceKitMenuController shared].luaScriptsMenu = luaScriptsMenu;
    NSMenuItem *luaScriptsMenuItem = [[NSMenuItem alloc]
        initWithTitle:@"Lua Scripts"
               action:nil
        keyEquivalent:@""];
    luaScriptsMenuItem.submenu = luaScriptsMenu;
    [bridgeMenu addItem:luaScriptsMenuItem];

    // --- Dual Timeline submenu ---
    [bridgeMenu addItem:[NSMenuItem separatorItem]];

    NSMenu *dualTimelineMenu = [[NSMenu alloc] initWithTitle:@"Dual Timeline"];
    SpliceKitMenuController *mc = [SpliceKitMenuController shared];

    NSMenuItem *openSecondaryItem = [[NSMenuItem alloc]
        initWithTitle:@"Open Secondary Timeline"
               action:@selector(openSecondaryTimeline:)
        keyEquivalent:@""];
    openSecondaryItem.target = mc;
    [dualTimelineMenu addItem:openSecondaryItem];

    NSMenuItem *syncRootItem = [[NSMenuItem alloc]
        initWithTitle:@"Clone Primary Root to Secondary"
               action:@selector(syncSecondaryTimelineRoot:)
        keyEquivalent:@""];
    syncRootItem.target = mc;
    [dualTimelineMenu addItem:syncRootItem];

    NSMenuItem *openSelectedItem = [[NSMenuItem alloc]
        initWithTitle:@"Open Selection in Secondary"
               action:@selector(openSelectedInSecondaryTimeline:)
        keyEquivalent:@""];
    openSelectedItem.target = mc;
    [dualTimelineMenu addItem:openSelectedItem];

    [dualTimelineMenu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *focusPrimaryItem = [[NSMenuItem alloc]
        initWithTitle:@"Focus Primary Timeline"
               action:@selector(focusPrimaryTimeline:)
        keyEquivalent:@""];
    focusPrimaryItem.target = mc;
    [dualTimelineMenu addItem:focusPrimaryItem];

    NSMenuItem *focusSecondaryItem = [[NSMenuItem alloc]
        initWithTitle:@"Focus Secondary Timeline"
               action:@selector(focusSecondaryTimeline:)
        keyEquivalent:@""];
    focusSecondaryItem.target = mc;
    [dualTimelineMenu addItem:focusSecondaryItem];

    NSMenuItem *closeSecondaryItem = [[NSMenuItem alloc]
        initWithTitle:@"Close Secondary Timeline"
               action:@selector(closeSecondaryTimeline:)
        keyEquivalent:@""];
    closeSecondaryItem.target = mc;
    [dualTimelineMenu addItem:closeSecondaryItem];

    [dualTimelineMenu addItem:[NSMenuItem separatorItem]];

    NSMenu *secondaryWindowMenu = [[NSMenu alloc] initWithTitle:@"Secondary Window"];

    NSMenuItem *secondaryBrowserItem = [[NSMenuItem alloc]
        initWithTitle:@"Toggle Browser"
               action:@selector(toggleSecondaryBrowser:)
        keyEquivalent:@""];
    secondaryBrowserItem.target = mc;
    [secondaryWindowMenu addItem:secondaryBrowserItem];

    NSMenuItem *secondaryTimelineIndexItem = [[NSMenuItem alloc]
        initWithTitle:@"Toggle Timeline Index"
               action:@selector(toggleSecondaryTimelineIndex:)
        keyEquivalent:@""];
    secondaryTimelineIndexItem.target = mc;
    [secondaryWindowMenu addItem:secondaryTimelineIndexItem];

    NSMenuItem *secondaryAudioMetersItem = [[NSMenuItem alloc]
        initWithTitle:@"Toggle Audio Meters"
               action:@selector(toggleSecondaryAudioMeters:)
        keyEquivalent:@""];
    secondaryAudioMetersItem.target = mc;
    [secondaryWindowMenu addItem:secondaryAudioMetersItem];

    NSMenuItem *secondaryEffectsItem = [[NSMenuItem alloc]
        initWithTitle:@"Toggle Effects Browser"
               action:@selector(toggleSecondaryEffectsBrowser:)
        keyEquivalent:@""];
    secondaryEffectsItem.target = mc;
    [secondaryWindowMenu addItem:secondaryEffectsItem];

    NSMenuItem *secondaryTransitionsItem = [[NSMenuItem alloc]
        initWithTitle:@"Toggle Transitions Browser"
               action:@selector(toggleSecondaryTransitionsBrowser:)
        keyEquivalent:@""];
    secondaryTransitionsItem.target = mc;
    [secondaryWindowMenu addItem:secondaryTransitionsItem];

    NSMenuItem *secondaryWindowMenuItem = [[NSMenuItem alloc]
        initWithTitle:@"Secondary Window"
               action:nil
        keyEquivalent:@""];
    secondaryWindowMenuItem.submenu = secondaryWindowMenu;
    [dualTimelineMenu addItem:secondaryWindowMenuItem];

    NSMenuItem *dualTimelineMenuItem = [[NSMenuItem alloc]
        initWithTitle:@"Dual Timeline"
               action:nil
        keyEquivalent:@""];
    dualTimelineMenuItem.submenu = dualTimelineMenu;
    [bridgeMenu addItem:dualTimelineMenuItem];

    // --- Playback Speed submenu ---
    [bridgeMenu addItem:[NSMenuItem separatorItem]];

    NSMenu *speedMenu = [[NSMenu alloc] initWithTitle:@"Playback Speed"];

    NSMenuItem *lItem = [[NSMenuItem alloc]
        initWithTitle:[NSString stringWithFormat:@"L Speeds: %@",
                       SpliceKit_ladderToString(SpliceKit_getLLadder())]
               action:@selector(editLLadder:)
        keyEquivalent:@""];
    lItem.target = mc;
    [speedMenu addItem:lItem];

    NSMenuItem *jItem = [[NSMenuItem alloc]
        initWithTitle:[NSString stringWithFormat:@"J Speeds: %@",
                       SpliceKit_ladderToString(SpliceKit_getJLadder())]
               action:@selector(editJLadder:)
        keyEquivalent:@""];
    jItem.target = mc;
    [speedMenu addItem:jItem];

    NSMenuItem *speedMenuItem = [[NSMenuItem alloc] initWithTitle:@"Playback Speed" action:nil keyEquivalent:@""];
    speedMenuItem.submenu = speedMenu;
    [bridgeMenu addItem:speedMenuItem];

    // --- Options submenu ---
    [bridgeMenu addItem:[NSMenuItem separatorItem]];

    NSMenu *optionsMenu = [[NSMenu alloc] initWithTitle:@"Options"];

    NSMenuItem *effectDragItem = [[NSMenuItem alloc]
        initWithTitle:@"Effect Drag as Adjustment Clip"
               action:@selector(toggleEffectDragAsAdjustmentClip:)
        keyEquivalent:@""];
    effectDragItem.target = [SpliceKitMenuController shared];
    effectDragItem.state = SpliceKit_isEffectDragAsAdjustmentClipEnabled()
        ? NSControlStateValueOn : NSControlStateValueOff;
    [optionsMenu addItem:effectDragItem];

    NSMenuItem *pinchZoomItem = [[NSMenuItem alloc]
        initWithTitle:@"Viewer Pinch-to-Zoom"
               action:@selector(toggleViewerPinchZoom:)
        keyEquivalent:@""];
    pinchZoomItem.target = [SpliceKitMenuController shared];
    pinchZoomItem.state = SpliceKit_isViewerPinchZoomEnabled() ? NSControlStateValueOn : NSControlStateValueOff;
    [optionsMenu addItem:pinchZoomItem];

    NSMenuItem *videoOnlyKeepsAudioItem = [[NSMenuItem alloc]
        initWithTitle:@"Video-Only Edit Keeps Audio (Disabled)"
               action:@selector(toggleVideoOnlyKeepsAudioDisabled:)
        keyEquivalent:@""];
    videoOnlyKeepsAudioItem.target = [SpliceKitMenuController shared];
    videoOnlyKeepsAudioItem.state = SpliceKit_isVideoOnlyKeepsAudioDisabledEnabled()
        ? NSControlStateValueOn : NSControlStateValueOff;
    [optionsMenu addItem:videoOnlyKeepsAudioItem];

    NSMenuItem *suppressAutoImportItem = [[NSMenuItem alloc]
        initWithTitle:@"Suppress Auto Import Window on Device Connect"
               action:@selector(toggleSuppressAutoImport:)
        keyEquivalent:@""];
    suppressAutoImportItem.target = [SpliceKitMenuController shared];
    suppressAutoImportItem.state = SpliceKit_isSuppressAutoImportEnabled()
        ? NSControlStateValueOn : NSControlStateValueOff;
    [optionsMenu addItem:suppressAutoImportItem];

    // --- Default Spatial Conform submenu ---
    NSMenu *conformMenu = [[NSMenu alloc] initWithTitle:@"Default Spatial Conform"];
    NSString *currentConform = SpliceKit_getDefaultSpatialConformType();

    NSMenuItem *conformFitItem = [[NSMenuItem alloc]
        initWithTitle:@"Fit (Default)" action:@selector(setDefaultConformFit:) keyEquivalent:@""];
    conformFitItem.target = [SpliceKitMenuController shared];
    conformFitItem.state = [currentConform isEqualToString:@"fit"] ? NSControlStateValueOn : NSControlStateValueOff;
    [conformMenu addItem:conformFitItem];

    NSMenuItem *conformFillItem = [[NSMenuItem alloc]
        initWithTitle:@"Fill" action:@selector(setDefaultConformFill:) keyEquivalent:@""];
    conformFillItem.target = [SpliceKitMenuController shared];
    conformFillItem.state = [currentConform isEqualToString:@"fill"] ? NSControlStateValueOn : NSControlStateValueOff;
    [conformMenu addItem:conformFillItem];

    NSMenuItem *conformNoneItem = [[NSMenuItem alloc]
        initWithTitle:@"None" action:@selector(setDefaultConformNone:) keyEquivalent:@""];
    conformNoneItem.target = [SpliceKitMenuController shared];
    conformNoneItem.state = [currentConform isEqualToString:@"none"] ? NSControlStateValueOn : NSControlStateValueOff;
    [conformMenu addItem:conformNoneItem];

    NSMenuItem *conformMenuItem = [[NSMenuItem alloc]
        initWithTitle:@"Default Spatial Conform" action:nil keyEquivalent:@""];
    conformMenuItem.submenu = conformMenu;
    [optionsMenu addItem:conformMenuItem];

    NSMenuItem *optionsMenuItem = [[NSMenuItem alloc] initWithTitle:@"Options" action:nil keyEquivalent:@""];
    optionsMenuItem.submenu = optionsMenu;
    [bridgeMenu addItem:optionsMenuItem];

    [bridgeMenu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *settingsItem = [[NSMenuItem alloc] initWithTitle:@"SpliceKit Settings…"
                                                          action:@selector(openSpliceKitSettings:)
                                                   keyEquivalent:@""];
    settingsItem.target = [SpliceKitMenuController shared];
    [bridgeMenu addItem:settingsItem];

    // Add the menu to the menu bar (before the last item which is usually "Help")
    NSMenuItem *bridgeMenuItem = [[NSMenuItem alloc] initWithTitle:@"Splices" action:nil keyEquivalent:@""];
    bridgeMenuItem.submenu = bridgeMenu;

    if (!SKMenuItem(mainMenu, @"Splices", NULL)) {
        NSInteger helpIndex = SKMenuIndex(mainMenu, @"Help");
        [mainMenu insertItem:bridgeMenuItem atIndex:helpIndex < 0 ? mainMenu.numberOfItems : helpIndex];
    }

    // --- Add OTIO Import/Export items to FCP's File menu ---
    // FCP's File menu structure:
    //   File > Import (submenu) > Media..., XML..., Captions...
    //   File > Export XML...
    // We add "OpenTimelineIO..." into the Import submenu (after XML...)
    // and "Export to OpenTimelineIO..." after "Export XML..."
    NSMenu *fileMenu = SKMenuItem(mainMenu, @"File", NULL).submenu;
    if (fileMenu) {
        NSMenuItem *importOTIOItem = [[NSMenuItem alloc]
            initWithTitle:@"OpenTimelineIO..."
                   action:@selector(importOTIO:)
            keyEquivalent:@""];
        importOTIOItem.target = [SpliceKitMenuController shared];

        NSMenuItem *exportOTIOItem = [[NSMenuItem alloc]
            initWithTitle:@"Export OpenTimelineIO..."
                   action:@selector(exportOTIO:)
            keyEquivalent:@""];
        exportOTIOItem.target = [SpliceKitMenuController shared];

        NSMenu *imports = SKMenuItem(fileMenu, @"Import", NULL).submenu;
        if (imports && !SKMenuItem(imports, importOTIOItem.title, NULL)) {
            NSInteger xml = SKMenuIndex(imports, @"XML");
            [imports insertItem:importOTIOItem atIndex:xml < 0 ? imports.numberOfItems : xml + 1];
        }
        NSInteger exportXML = SKMenuIndex(fileMenu, @"Export XML");
        if (exportXML >= 0 && !SKMenuItem(fileMenu, exportOTIOItem.title, NULL)) {
            [fileMenu insertItem:exportOTIOItem atIndex:exportXML + 1];
        }
    }

    SpliceKit_log(@"SpliceKit menu installed (Ctrl+Option+T Transcript, Ctrl+Option+C Captions, Cmd+Shift+P Palette, Ctrl+Option+L Lua REPL)");
}

static NSString * const kSpliceKitLiveCamToolbarID = @"SpliceKitLiveCamItemID";
static NSString * const kSpliceKitTranscriptToolbarID = @"SpliceKitTranscriptItemID";
static NSString * const kSpliceKitPaletteToolbarID = @"SpliceKitPaletteItemID";
static IMP sOriginalToolbarItemForIdentifier = NULL;

// We swizzle FCP's toolbar delegate so it knows about our custom toolbar items.
// When FCP asks "what item goes at this identifier?", we intercept our IDs and
// return our buttons. Everything else passes through to the original handler.
static id SpliceKit_toolbar_itemForItemIdentifier(id self, SEL _cmd, NSToolbar *toolbar,
                                                   NSString *identifier, BOOL willInsert) {
#if defined(__arm64__)
    if ([identifier isEqualToString:SpliceKitRolesBasedMixerToolbarID]) {
        return SpliceKit_rolesBasedMixerToolbarItem();
    }
#endif
    if ([identifier isEqualToString:kSpliceKitLiveCamToolbarID]) {
        NSToolbarItem *item = [[NSToolbarItem alloc] initWithItemIdentifier:kSpliceKitLiveCamToolbarID];
        item.label = @"LiveCam";
        item.paletteLabel = @"Open LiveCam";
        item.toolTip = @"LiveCam";

        NSImage *icon = [NSImage imageWithSystemSymbolName:@"camera.viewfinder"
                                  accessibilityDescription:@"LiveCam"];
        if (!icon) icon = [NSImage imageNamed:NSImageNameQuickLookTemplate];
        NSImageSymbolConfiguration *config = [NSImageSymbolConfiguration
            configurationWithPointSize:13 weight:NSFontWeightMedium];
        icon = [icon imageWithSymbolConfiguration:config];

        NSButton *button = [[NSButton alloc] initWithFrame:NSMakeRect(0, 0, 32, 25)];
        [button setButtonType:NSButtonTypePushOnPushOff];
        button.bezelStyle = NSBezelStyleTexturedRounded;
        button.bordered = YES;
        button.image = icon;
        button.alternateImage = icon;
        button.imagePosition = NSImageOnly;
        button.target = [SpliceKitMenuController shared];
        button.action = @selector(toggleLiveCamPanel:);

        [SpliceKitMenuController shared].liveCamToolbarButton = button;
        item.view = button;
        return item;
    }
    if ([identifier isEqualToString:kSpliceKitTranscriptToolbarID]) {
        NSToolbarItem *item = [[NSToolbarItem alloc] initWithItemIdentifier:kSpliceKitTranscriptToolbarID];
        item.label = @"Transcript";
        item.paletteLabel = @"Transcript Editor";
        item.toolTip = @"Transcript Editor";

        NSImage *icon = [NSImage imageWithSystemSymbolName:@"text.quote"
                                  accessibilityDescription:@"Transcript Editor"];
        if (!icon) icon = [NSImage imageNamed:NSImageNameListViewTemplate];
        NSImageSymbolConfiguration *config = [NSImageSymbolConfiguration
            configurationWithPointSize:13 weight:NSFontWeightMedium];
        icon = [icon imageWithSymbolConfiguration:config];

        NSButton *button = [[NSButton alloc] initWithFrame:NSMakeRect(0, 0, 32, 25)];
        [button setButtonType:NSButtonTypePushOnPushOff];
        button.bezelStyle = NSBezelStyleTexturedRounded;
        button.bordered = YES;
        button.image = icon;
        button.alternateImage = icon;
        button.imagePosition = NSImageOnly;
        button.target = [SpliceKitMenuController shared];
        button.action = @selector(toggleTranscriptPanel:);

        [SpliceKitMenuController shared].toolbarButton = button;
        item.view = button;

        return item;
    }
    if ([identifier isEqualToString:kSpliceKitPaletteToolbarID]) {
        NSToolbarItem *item = [[NSToolbarItem alloc] initWithItemIdentifier:kSpliceKitPaletteToolbarID];
        item.label = @"Commands";
        item.paletteLabel = @"Command Palette";
        item.toolTip = @"Command Palette (Cmd+Shift+P)";

        NSImage *icon = [NSImage imageWithSystemSymbolName:@"command"
                                  accessibilityDescription:@"Command Palette"];
        if (!icon) icon = [NSImage imageNamed:NSImageNameSmartBadgeTemplate];
        NSImageSymbolConfiguration *config = [NSImageSymbolConfiguration
            configurationWithPointSize:13 weight:NSFontWeightMedium];
        icon = [icon imageWithSymbolConfiguration:config];

        NSButton *button = [[NSButton alloc] initWithFrame:NSMakeRect(0, 0, 32, 25)];
        [button setButtonType:NSButtonTypeMomentaryPushIn];
        button.bezelStyle = NSBezelStyleTexturedRounded;
        button.bordered = YES;
        button.image = icon;
        button.imagePosition = NSImageOnly;
        button.target = [SpliceKitMenuController shared];
        button.action = @selector(toggleCommandPalette:);

        [SpliceKitMenuController shared].paletteToolbarButton = button;
        item.view = button;

        return item;
    }
    // Call original
    return ((id (*)(id, SEL, NSToolbar *, NSString *, BOOL))sOriginalToolbarItemForIdentifier)(
        self, _cmd, toolbar, identifier, willInsert);
}

@implementation SpliceKitMenuController (Toolbar)

+ (void)installToolbarButton {
    // FCP's main window isn't ready immediately at launch — we need to wait
    // for it. We use a two-pronged approach: listen for the notification,
    // and also poll as a fallback in case we missed it.
    __block id observer = [[NSNotificationCenter defaultCenter]
        addObserverForName:NSWindowDidBecomeMainNotification
        object:nil queue:[NSOperationQueue mainQueue]
        usingBlock:^(NSNotification *note) {
            NSWindow *window = note.object;
            if (window.toolbar) {
                [[NSNotificationCenter defaultCenter] removeObserver:observer];
                observer = nil;
                [SpliceKitMenuController addToolbarButtonToWindow:window];
            }
        }];

    // Also poll as fallback in case the notification already fired
    [self installToolbarButtonAttempt:0];
}

+ (void)installToolbarButtonAttempt:(int)attempt {
    if (attempt >= 30) {
        // 30 seconds is plenty. If there's no toolbar by now, something's wrong.
        SpliceKit_log(@"No main window for toolbar button after %d attempts", attempt);
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        // FCP sometimes has multiple windows — check all of them
        for (NSWindow *w in [NSApp windows]) {
            if (w.toolbar && w.toolbar.items.count > 0) {
                [SpliceKitMenuController addToolbarButtonToWindow:w];
                return;
            }
        }
        [self installToolbarButtonAttempt:attempt + 1];
    });
}

+ (void)addToolbarButtonToWindow:(NSWindow *)window {
    @try {
        NSToolbar *toolbar = window.toolbar;
        if (!toolbar) {
            SpliceKit_log(@"No toolbar on main window");
            return;
        }

        // We need to teach FCP's toolbar delegate about our custom item IDs.
        // The cleanest way is to swizzle the delegate's itemForItemIdentifier: method.
        id delegate = toolbar.delegate;
        if (!delegate) {
            SpliceKit_log(@"No toolbar delegate");
            return;
        }

        if (!sOriginalToolbarItemForIdentifier) {
            SEL sel = @selector(toolbar:itemForItemIdentifier:willBeInsertedIntoToolbar:);
            Method m = class_getInstanceMethod([delegate class], sel);
            if (m) {
                sOriginalToolbarItemForIdentifier = method_getImplementation(m);
                SpliceKit_setImplementation([delegate class], m, (IMP)SpliceKit_toolbar_itemForItemIdentifier);
                SpliceKit_log(@"Swizzled toolbar delegate %@ for custom item", NSStringFromClass([delegate class]));
            }
        }

        // Guard against double-insertion — can happen if both the notification
        // and the polling fallback fire. Also clean up stale items (no view).
        BOOL hasLiveCam = NO, hasTranscript = NO, hasPalette = NO;
        for (NSInteger i = (NSInteger)toolbar.items.count - 1; i >= 0; i--) {
            NSToolbarItem *ti = toolbar.items[(NSUInteger)i];
            if ([ti.itemIdentifier isEqualToString:kSpliceKitLiveCamToolbarID]) {
                if (ti.view) {
                    if ([ti.view isKindOfClass:[NSButton class]])
                        [SpliceKitMenuController shared].liveCamToolbarButton = (NSButton *)ti.view;
                    hasLiveCam = YES;
                } else {
                    [toolbar removeItemAtIndex:(NSUInteger)i];
                }
            } else if ([ti.itemIdentifier isEqualToString:kSpliceKitTranscriptToolbarID]) {
                if (ti.view) {
                    if ([ti.view isKindOfClass:[NSButton class]])
                        [SpliceKitMenuController shared].toolbarButton = (NSButton *)ti.view;
                    hasTranscript = YES;
                } else {
                    [toolbar removeItemAtIndex:(NSUInteger)i];
                }
            } else if ([ti.itemIdentifier isEqualToString:kSpliceKitPaletteToolbarID]) {
                if (ti.view) {
                    if ([ti.view isKindOfClass:[NSButton class]])
                        [SpliceKitMenuController shared].paletteToolbarButton = (NSButton *)ti.view;
                    hasPalette = YES;
                } else {
                    [toolbar removeItemAtIndex:(NSUInteger)i];
                }
            }
        }
        // Insert our buttons just before the flexible space — that's where
        // they look most natural, grouped with FCP's own tool buttons.
        NSUInteger insertIdx = toolbar.items.count;
        for (NSUInteger i = 0; i < toolbar.items.count; i++) {
            NSToolbarItem *ti = toolbar.items[i];
            if ([ti.itemIdentifier isEqualToString:NSToolbarFlexibleSpaceItemIdentifier]) {
                insertIdx = i;
                break;
            }
        }
        if (!hasLiveCam) {
            [toolbar insertItemWithItemIdentifier:kSpliceKitLiveCamToolbarID atIndex:insertIdx];
            SpliceKit_log(@"LiveCam toolbar button inserted at index %lu", (unsigned long)insertIdx);
            insertIdx++;
        }
        if (!hasPalette) {
            [toolbar insertItemWithItemIdentifier:kSpliceKitPaletteToolbarID atIndex:insertIdx];
            SpliceKit_log(@"Command Palette toolbar button inserted at index %lu", (unsigned long)insertIdx);
            insertIdx++;
        }
        if (!hasTranscript) {
            [toolbar insertItemWithItemIdentifier:kSpliceKitTranscriptToolbarID atIndex:insertIdx];
            SpliceKit_log(@"Transcript toolbar button inserted at index %lu", (unsigned long)insertIdx);
        }
#if defined(__arm64__)
        SpliceKit_updateRolesBasedMixerToolbar(toolbar, kSpliceKitTranscriptToolbarID);
#endif

    } @catch (NSException *e) {
        SpliceKit_log(@"Failed to install toolbar button: %@", e.reason);
    }
}

@end

#pragma mark - App Launch Handler
//
// This fires once FCP is fully loaded and its UI is ready. We can't do most of
// our setup in the constructor because FCP's frameworks aren't loaded yet at that
// point — you'll get nil back from objc_getClass for anything in Flexo.framework.
//

// ---------------------------------------------------------------------------
// Safe install wrapper — catches SIGSEGV/SIGBUS during feature install so a
// single broken swizzle doesn't bring down the whole process.
//
// Uses sigsetjmp/siglongjmp: set a recovery point, temporarily swap the signal
// handler, call the install function.  If it crashes, the handler longjmps back,
// logs which feature failed, and startup continues with the next one.
//
// Only used during startup on the main thread.  Thread identity is checked in
// the handler so a stray crash on another thread still hits the normal path.
// ---------------------------------------------------------------------------

static sigjmp_buf sSafeInstallJmpBuf;
static pthread_t  sSafeInstallThread;
static volatile sig_atomic_t sSafeInstallActive = 0;

static void SpliceKit_safeInstallHandler(int sig, siginfo_t *info, void *ctx) {
    if (sSafeInstallActive && pthread_equal(pthread_self(), sSafeInstallThread)) {
        sSafeInstallActive = 0;
        siglongjmp(sSafeInstallJmpBuf, sig);
    }
    // Not our context — restore default and re-raise so the normal crash
    // handler (or macOS crash reporter) picks it up.
    signal(sig, SIG_DFL);
    raise(sig);
}

BOOL SpliceKit_safeInstall(const char *featureName, void (^block)(void)) {
    NSString *feature = featureName ? [NSString stringWithUTF8String:featureName] : @"unknown";
    struct sigaction sa, prevSEGV, prevBUS;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = SpliceKit_safeInstallHandler;
    sa.sa_flags     = SA_SIGINFO;
    sigemptyset(&sa.sa_mask);

    sigaction(SIGSEGV, &sa, &prevSEGV);
    sigaction(SIGBUS,  &sa, &prevBUS);

    sSafeInstallThread = pthread_self();
    sSafeInstallActive = 1;

    int sig = sigsetjmp(sSafeInstallJmpBuf, 1);
    if (sig == 0) {
        // Normal path — attempt the install
        @try {
            block();
        } @catch (NSException *e) {
            sSafeInstallActive = 0;
            sigaction(SIGSEGV, &prevSEGV, NULL);
            sigaction(SIGBUS,  &prevBUS,  NULL);
            SpliceKit_log(@"[SafeInstall] %s threw %@: %@ — feature disabled",
                          featureName, e.name, e.reason);
            return NO;
        }
        sSafeInstallActive = 0;
        sigaction(SIGSEGV, &prevSEGV, NULL);
        sigaction(SIGBUS,  &prevBUS,  NULL);
        return YES;
    } else {
        // Crash recovery — handler did siglongjmp back here.
        // Unblock the signal (blocked automatically during handler execution).
        sigset_t unblock;
        sigemptyset(&unblock);
        sigaddset(&unblock, SIGSEGV);
        sigaddset(&unblock, SIGBUS);
        pthread_sigmask(SIG_UNBLOCK, &unblock, NULL);

        sigaction(SIGSEGV, &prevSEGV, NULL);
        sigaction(SIGBUS,  &prevBUS,  NULL);
        SpliceKit_log(@"[SafeInstall] %s crashed (signal %d) — feature auto-disabled",
                      featureName, sig);
        return NO;
    }
}

// FCP registers Apple's AUSoundIsolation AU but hides it in the UI. Re-apply
// the visibility override after launch once the effect registry is ready so the
// effect browser can surface it on every startup.
static NSString *SpliceKit_soundIsolationEffectID(void) {
    Class effectStackClass = objc_getClass("FFEffectStack");
    SEL voiceIsolationSel = NSSelectorFromString(@"voiceIsolationEffectID");
    if (effectStackClass && [effectStackClass respondsToSelector:voiceIsolationSel]) {
        id effectID = ((id (*)(id, SEL))objc_msgSend)(effectStackClass, voiceIsolationSel);
        if ([effectID isKindOfClass:[NSString class]] && [effectID length] > 0) {
            return effectID;
        }
    }

    Class auEffectClass = objc_getClass("FFAudioUnitEffect");
    SEL identifierSel = NSSelectorFromString(@"effectIdentifierForType:subType:manufacturer:");
    if (auEffectClass && [auEffectClass respondsToSelector:identifierSel]) {
        id effectID = ((id (*)(id, SEL, unsigned int, unsigned int, unsigned int))objc_msgSend)(
            auEffectClass, identifierSel, 1635083896U, 1987012979U, 1634758764U);
        if ([effectID isKindOfClass:[NSString class]] && [effectID length] > 0) {
            return effectID;
        }
    }

    return @"AudioUnit: 0x61756678766f69736170706c";
}

static BOOL SpliceKit_tryUnhideSoundIsolationNow(void) {
    Class ffEffectClass = objc_getClass("FFEffect");
    if (!ffEffectClass) {
        SpliceKit_log(@"SoundIsolation unhide: FFEffect class not available yet");
        return NO;
    }

    SEL ensureSel = NSSelectorFromString(@"ensureEffectsRegistered");
    if ([ffEffectClass respondsToSelector:ensureSel]) {
        ((void (*)(id, SEL))objc_msgSend)(ffEffectClass, ensureSel);
    }

    NSString *effectID = SpliceKit_soundIsolationEffectID();
    if (effectID.length == 0) {
        SpliceKit_log(@"SoundIsolation unhide: could not resolve effect ID");
        return NO;
    }

    SEL registeredSel = NSSelectorFromString(@"effectIDIsRegistered:");
    if (![ffEffectClass respondsToSelector:registeredSel]) {
        SpliceKit_log(@"SoundIsolation unhide: FFEffect is missing effectIDIsRegistered:");
        return NO;
    }

    BOOL isRegistered = ((BOOL (*)(id, SEL, id))objc_msgSend)(ffEffectClass, registeredSel, effectID);
    if (!isRegistered) {
        SpliceKit_log(@"SoundIsolation unhide: %@ not registered yet", effectID);
        return NO;
    }

    SEL propertiesSel = NSSelectorFromString(@"propertiesForEffect:");
    NSDictionary *beforeProps = nil;
    if ([ffEffectClass respondsToSelector:propertiesSel]) {
        beforeProps = ((id (*)(id, SEL, id))objc_msgSend)(ffEffectClass, propertiesSel, effectID);
    }

    BOOL wasHidden = [beforeProps[@"FFEffectProperty_HiddenInUI"] boolValue];
    SEL updateHiddenSel = NSSelectorFromString(@"updatePropertyHiddenInUI:onEffectIDs:");
    if (![ffEffectClass respondsToSelector:updateHiddenSel]) {
        SpliceKit_log(@"SoundIsolation unhide: FFEffect is missing updatePropertyHiddenInUI:onEffectIDs:");
        return NO;
    }

    BOOL updated = ((BOOL (*)(id, SEL, BOOL, id))objc_msgSend)(
        ffEffectClass, updateHiddenSel, NO, @[effectID]);

    NSDictionary *afterProps = nil;
    if ([ffEffectClass respondsToSelector:propertiesSel]) {
        afterProps = ((id (*)(id, SEL, id))objc_msgSend)(ffEffectClass, propertiesSel, effectID);
    }

    BOOL isHidden = [afterProps[@"FFEffectProperty_HiddenInUI"] boolValue];
    if (!updated && isHidden) {
        SpliceKit_log(@"SoundIsolation unhide: update call failed for %@", effectID);
        return NO;
    }

    SpliceKit_log(@"SoundIsolation unhide: %@ hidden=%@ -> %@",
                  effectID,
                  wasHidden ? @"YES" : @"NO",
                  isHidden ? @"hidden" : @"visible");
    return !isHidden;
}

static void SpliceKit_scheduleSoundIsolationUnhideAttempt(NSUInteger attempt) {
    const NSUInteger kMaxAttempts = 20;
    if (attempt >= kMaxAttempts) {
        SpliceKit_log(@"SoundIsolation unhide: giving up after %lu attempts",
                      (unsigned long)attempt);
        return;
    }

    NSTimeInterval delay = (attempt == 0) ? 0.25 : 1.0;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        [NSThread sleepForTimeInterval:delay];
        __block BOOL success = NO;
        __block BOOL didThrow = NO;
        @try {
            SpliceKit_executeOnMainThread(^{
                @try {
                    success = SpliceKit_tryUnhideSoundIsolationNow();
                } @catch (NSException *e) {
                    didThrow = YES;
                    SpliceKit_log(@"SoundIsolation unhide attempt %lu threw %@: %@",
                                  (unsigned long)attempt, e.name, e.reason);
                }
            });
        } @catch (NSException *e) {
            didThrow = YES;
            SpliceKit_log(@"SoundIsolation unhide dispatch %lu threw %@: %@",
                          (unsigned long)attempt, e.name, e.reason);
        }
        if (!success) {
            SpliceKit_scheduleSoundIsolationUnhideAttempt(attempt + 1);
        }
    });
}

static void SpliceKit_appDidLaunch(void) {
    SpliceKit_log(@"================================================");
    SpliceKit_log(@"App launched. Starting control server...");
    SpliceKit_log(@"================================================");

    // Run compatibility check now that all frameworks are loaded
    SpliceKit_checkCompatibility();

    // Guard against the VTCopyVideoDecoderExtensionProperties nil-property
    // crash: a third-party Media Extension with incomplete CodecInfo can be
    // queried for a codec it doesn't enumerate, and the resulting nil triggers
    // -[__NSDictionaryM __setObject:forKey:] inside VT, aborting FCP.
    SpliceKit_safeInstall("MediaExtensionGuard", ^{
        SpliceKit_installMediaExtensionGuard();
    });

    SpliceKit_safeInstall("VP9Bootstrap", ^{
        SpliceKitVP9_Bootstrap();
    });

    SpliceKit_safeInstall("MKVBootstrap", ^{
        extern void SpliceKitMKV_Bootstrap(void);
        SpliceKitMKV_Bootstrap();
    });

    SpliceKit_safeInstall("VP9ImportHook", ^{
        SpliceKitURLImport_bootstrapAtLaunchPhase(@"did-launch");
    });

    // Install focused editor routing before commands and menus start querying
    // activeEditorContainer, so the secondary timeline can participate in the
    // normal responder path.
    SpliceKit_safeInstall("DualTimeline", ^{
        SpliceKit_installDualTimeline();
        SpliceKit_installDualTimelineCrossWindowDrag();
    });

    // Count total loaded classes
    unsigned int classCount = 0;
    Class *allClasses = objc_copyClassList(&classCount);
    free(allClasses);
    SpliceKit_log(@"Total ObjC classes in process: %u", classCount);

    // Install Splices menu in the menu bar
    SpliceKit_installMenu();

    // Install toolbar button in FCP's main window
    [SpliceKitMenuController installToolbarButton];

    [[NSNotificationCenter defaultCenter] addObserverForName:SpliceKitLiveCamVisibilityDidChangeNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *note) {
        BOOL visible = [note.userInfo[@"visible"] boolValue];
        [[SpliceKitMenuController shared] updateLiveCamToolbarButtonState:visible];
    }];

    // Observe native transition prompts without answering them.
    SpliceKit_installTransitionFreezeExtendSwizzle();

    // Install effect-drag-as-adjustment-clip swizzle (allows dragging effects
    // to empty timeline space to create adjustment clips)
    SpliceKit_safeInstall("EffectDragAsAdjustmentClip", ^{
        SpliceKit_installEffectDragAsAdjustmentClip();
    });

    // Install viewer pinch-to-zoom if previously enabled
    if (SpliceKit_isViewerPinchZoomEnabled()) {
        SpliceKit_installViewerPinchZoom();
    }

    // Install video-only-keeps-audio-disabled swizzle if previously enabled
    if (SpliceKit_isVideoOnlyKeepsAudioDisabledEnabled()) {
        SpliceKit_installVideoOnlyKeepsAudioDisabled();
    }

    // Install suppress-auto-import swizzle if previously enabled. The mount-notification
    // observers were already set up at FCP launch before our dylib loaded, so we have
    // to intercept the handler methods themselves rather than the observer registration.
    if (SpliceKit_isSuppressAutoImportEnabled()) {
        SpliceKit_installSuppressAutoImport();
    }

    // Spring-loaded blade disabled — intercepting Option key breaks FCP's native
    // Option+click (extend edit) and Option+drag (copy clip) behaviors.
    if (SpliceKit_isSpringLoadedBladeEnabled()) {
        SpliceKit_setSpringLoadedBladeEnabled(NO);
        SpliceKit_log(@"  Spring-loaded blade auto-disabled (conflicts with Option+click editing)");
    }

    // Install default spatial conform swizzle if set to non-default value
    if (![SpliceKit_getDefaultSpatialConformType() isEqualToString:@"fit"]) {
        SpliceKit_installDefaultSpatialConformType();
    }

    // Install effect browser favorites context menu (always on)
    SpliceKit_installEffectFavoritesSwizzle();

    // Debounce FFSidebarModule KVO churn on the Effects sidebar's category
    // list during live scroll (fixes scrolling jerks with many effects).
    if (SpliceKit_isSidebarCoalesceLiveScrollEnabled()) {
        SpliceKit_safeInstall("SidebarCoalesceLiveScroll", ^{
            SpliceKit_installSidebarCoalesceLiveScroll();
        });
    }

    // Timeline Performance Mode — master toggle for the interaction-suspend,
    // 120Hz playhead overlay, and TLKOptimizedReload knob. Respects the user's
    // saved value; individual sub-toggles are applied independently if the
    // master is off.
    SpliceKit_safeInstall("TimelinePerformanceMode", ^{
        SpliceKit_installTimelinePerformanceMode();
    });

    // Latch skim state off the methods FCP actually calls so the mixer can
    // meter live skims even when isToolSkimming stays false.
    SpliceKit_installMixerSkimHooks();

    // Restore persisted social caption text after relaunch once a real sequence is
    // active. Automatic repair is intentionally limited to the Motion effect text
    // field API so relaunch does not wake the heavier channel/document machinery.
    Class captionPanelClass = objc_getClass("SpliceKitCaptionPanel");
    if (captionPanelClass) {
        id captionPanel = ((id (*)(id, SEL))objc_msgSend)((id)captionPanelClass, @selector(sharedPanel));
        SEL enableAutoRestoreSel = NSSelectorFromString(@"enableAutomaticRestore");
        if (captionPanel && [captionPanel respondsToSelector:enableAutoRestoreSel]) {
            ((void (*)(id, SEL))objc_msgSend)(captionPanel, enableAutoRestoreSel);
        }
    }

    // Install FCPXML direct paste support (converts FCPXML on pasteboard
    // to native clipboard format so pasteAnchored: can handle it)
    SpliceKit_installFCPXMLPasteSwizzle();

    // Swizzle J/L to use configurable speed ladders
    SpliceKit_installPlaybackSpeedSwizzle();

    // Rebuild FCP's hidden Debug pane + Debug menu bar (Apple strips the NIB
    // and leaves the menu unassigned in release builds; we reconstruct both).
    SpliceKit_installDebugSettingsPanel();
    // SpliceKit_installDebugMenuBar();  // disabled — don't add the Debug menu to the bar

    // Install right-click context menu for structure block color changes
    SpliceKit_safeInstall("StructureBlockContextMenu", ^{
        SpliceKit_installStructureBlockContextMenu();
    });

    // Inline miniature-timeline overview bar — install if user had it on
    if (SpliceKit_isTimelineOverviewBarEnabled()) {
        SpliceKit_safeInstall("TimelineOverviewBar", ^{
            SpliceKit_installTimelineOverviewBar();
        });
    }

    // Bridge metadata (bridge.describe / bridge.alive) and async/events
    // infrastructure must be registered before the control server starts
    // accepting requests, since they go through the plugin registry.
    SpliceKit_safeInstall("BridgeMetadata", ^{
        SpliceKit_installBridgeMetadata();
    });
    SpliceKit_safeInstall("AsyncEvents", ^{
        SpliceKit_installAsync();
    });

    // Mirror FCP haptics out over the event channel so external accessories
    // (Logi MX Master 4) can play matching feedback. Must run after
    // AsyncEvents so SpliceKit_broadcastEvent has a working subscriber path.
    SpliceKit_safeInstall("HapticBridge", ^{
        SpliceKit_installHapticBridge();
    });

    // Add tactile feedback for FCP timeline snap events that don't natively
    // fire a haptic — clip-body snap on the spine, playhead snap to edits/
    // markers, etc. Hooks the central snappingCalc:… delegate callback.
    SpliceKit_safeInstall("HapticSnapEmitters", ^{
        SpliceKit_installHapticSnapEmitters();
    });

    // Start the control server on a background thread
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        SpliceKit_startControlServer();
    });

    // Initialize Lua scripting VM
    SpliceKit_safeInstall("LuaVM", ^{
        SpliceKitLua_initialize();
    });

    // Load plugins from ~/Library/Application Support/SpliceKit/plugins/
    // Native plugins load independently of Lua — don't gate on Lua success.
    SpliceKitPlugins_loadAll();

    SpliceKit_log(@"SoundIsolation unhide: scheduling startup attempts");
    SpliceKit_scheduleSoundIsolationUnhideAttempt(0);
}

#pragma mark - Crash Prevention & Startup Fixes
//
// FCP has a few code paths that crash or hang when running outside its normal
// signed/entitled environment. We patch them out before they have a chance to fire.
//
// These swizzles are applied in the constructor (before main), so they need to
// target classes that are available early — mostly Swift classes in the main
// binary and ProCore framework classes.
//

// Replacement IMPs for blocking problematic methods
static void noopMethod(id self, SEL _cmd) {
    SpliceKit_log(@"BLOCKED: -[%@ %@]", NSStringFromClass([self class]), NSStringFromSelector(_cmd));
}

static void noopMethodWithArg(id self, SEL _cmd, id arg) {
    SpliceKit_log(@"BLOCKED: -[%@ %@]", NSStringFromClass([self class]), NSStringFromSelector(_cmd));
}

static void noopCloudContentFirstLaunchWithCompletion(id self, SEL _cmd, id completion) {
    SpliceKit_log(@"BLOCKED CloudContent first launch: -[%@ %@]",
                  NSStringFromClass([self class]), NSStringFromSelector(_cmd));
    if (!completion) return;

    @try {
        void (^completionBlock)(NSError *) = completion;
        completionBlock(nil);
    } @catch (NSException *e) {
        SpliceKit_log(@"CloudContent first-launch completion callback failed: %@ %@", e.name, e.reason);
    }
}

static BOOL returnNO(id self, SEL _cmd) {
    // FCP polls some of these (e.g. +[CloudContentFeatureFlag isEnabled]) about
    // once a second for the life of the app, so only log the first call per
    // class/selector pair.
    static NSMutableSet<NSString *> *sLogged = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ sLogged = [NSMutableSet set]; });
    NSString *key = [NSString stringWithFormat:@"+[%@ %@]",
                     NSStringFromClass(object_getClass(self)), NSStringFromSelector(_cmd)];
    BOOL first = NO;
    @synchronized (sLogged) {
        if (![sLogged containsObject:key]) {
            [sLogged addObject:key];
            first = YES;
        }
    }
    if (first) {
        SpliceKit_log(@"BLOCKED (returning NO): %@ (further calls not logged)", key);
    }
    return NO;
}

// Silent variant — no logging. Used for high-frequency swizzles like isSPVEnabled
// which gets called dozens of times during startup.
static BOOL returnNO_silent(id self, SEL _cmd) {
    return NO;
}

static void noopMethodWith2Args(id self, SEL _cmd, id arg1, id arg2) {}

// PCUserDefaultsMigrator runs on quit and calls copyDataFromSource:toTarget:,
// which walks a potentially massive media directory tree via getattrlistbulk.
// On large libraries this hangs for 30+ seconds, making FCP feel like it froze.
// Since we don't need the migration, we just no-op it.
static void SpliceKit_fixShutdownHang(void) {
    Class migrator = objc_getClass("PCUserDefaultsMigrator");
    if (migrator) {
        SEL sel = NSSelectorFromString(@"copyDataFromSource:toTarget:");
        Method m = class_getInstanceMethod(migrator, sel);
        if (m) {
            SpliceKit_setImplementation(migrator, m, (IMP)noopMethodWith2Args);
            SpliceKit_log(@"Swizzled PCUserDefaultsMigrator.copyDataFromSource: (fixes shutdown hang)");
        }
    }
}

static BOOL SpliceKit_replaceInstanceMethod(Class cls,
                                            SEL sel,
                                            IMP imp,
                                            const char *phase,
                                            NSString *trackingKey) {
    Method method = class_getInstanceMethod(cls, sel);
    if (!method) return NO;

    SpliceKit_setImplementation(cls, method, imp);
    SpliceKit_log(@"  [%s] Swizzled %s -%@", phase, class_getName(cls), NSStringFromSelector(sel));
    if (trackingKey.length > 0) {
        SpliceKit_trackSwizzle(trackingKey, YES);
    }
    return YES;
}

static BOOL SpliceKit_replaceClassMethod(Class cls,
                                         SEL sel,
                                         IMP imp,
                                         const char *phase,
                                         NSString *trackingKey) {
    Method method = class_getClassMethod(cls, sel);
    if (!method) return NO;

    SpliceKit_setImplementation(object_getClass(cls), method, imp);
    SpliceKit_log(@"  [%s] Swizzled %s +%@", phase, class_getName(cls), NSStringFromSelector(sel));
    if (trackingKey.length > 0) {
        SpliceKit_trackSwizzle(trackingKey, YES);
    }
    return YES;
}

static void SpliceKit_logCloudContentMethods(Class cls) {
    unsigned int methodCount = 0;
    Method *methods = class_copyMethodList(cls, &methodCount);
    for (unsigned int j = 0; j < methodCount && j < 30; j++) {
        SpliceKit_log(@"    method: %@", NSStringFromSelector(method_getName(methods[j])));
    }
    if (methods) free(methods);
}

static void SpliceKit_swizzleCloudContentClass(Class cls, const char *phase) {
    if (!cls) return;

    const char *name = class_getName(cls);
    if (!name) return;

    // FCP 13 adds MVFXCloudContentCatalog for the built-in MotionVFX content.
    // It isn't part of the CloudKit first-launch path we neutralize, and FCP
    // 13 launches cleanly with it untouched, so never let the substring
    // matching below disable it.
    if (strstr(name, "MVFX")) return;

    if (strstr(name, "CCFirstLaunchHelper") || strstr(name, "CloudContentFirstLaunchHelper")) {
        SpliceKit_log(@"  [%s] Found class: %s", phase, name);

        BOOL handled = NO;
        SEL asyncCompletionSel = NSSelectorFromString(@"setupAndPresentFirstLaunchIfNeededWithCompletionHandler:");
        handled |= SpliceKit_replaceInstanceMethod(cls,
                                                   asyncCompletionSel,
                                                   (IMP)noopCloudContentFirstLaunchWithCompletion,
                                                   phase,
                                                   @"CloudContentFirstLaunchHelper.setupAndPresent(completion:)");

        SEL directSel = NSSelectorFromString(@"setupAndPresentFirstLaunchIfNeeded");
        handled |= SpliceKit_replaceInstanceMethod(cls,
                                                   directSel,
                                                   (IMP)noopMethod,
                                                   phase,
                                                   @"CloudContentFirstLaunchHelper.setupAndPresent");

        if (!handled) {
            SpliceKit_log(@"  [%s] WARNING: %s exists but first-launch selectors were not found", phase, name);
            SpliceKit_logCloudContentMethods(cls);
            SpliceKit_trackSwizzle(@"CloudContentFirstLaunchHelper.setupAndPresent", NO);
            SpliceKit_trackSwizzle(@"CloudContentFirstLaunchHelper.setupAndPresent(completion:)", NO);
        }
    }

    if (strstr(name, "CloudContentCatalog") && !strstr(name, "RegistryManifest")) {
        SpliceKit_log(@"  [%s] Found class: %s", phase, name);

        SpliceKit_replaceInstanceMethod(cls,
                                        NSSelectorFromString(@"isCloudContentEnabled"),
                                        (IMP)returnNO_silent,
                                        phase,
                                        @"CloudContentCatalog.isCloudContentEnabled");
        SpliceKit_replaceInstanceMethod(cls,
                                        NSSelectorFromString(@"isRunningSubscriptionApp"),
                                        (IMP)returnNO_silent,
                                        phase,
                                        @"CloudContentCatalog.isRunningSubscriptionApp");
        SpliceKit_replaceInstanceMethod(cls,
                                        NSSelectorFromString(@"startListeningForApplicationDidBecomeActiveNotifications"),
                                        (IMP)noopMethod,
                                        phase,
                                        @"CloudContentCatalog.activeListener");

        SEL updateSel = NSSelectorFromString(@"updateCatalogAndRegistry");
        Method updateMethod = class_getInstanceMethod(cls, updateSel);
        if (updateMethod) {
            SpliceKit_setImplementation(cls, updateMethod, (IMP)noopMethod);
            SpliceKit_log(@"  [%s] Swizzled %s -updateCatalogAndRegistry", phase, name);
            SpliceKit_trackSwizzle(@"CloudContentCatalog.updateCatalogAndRegistry", YES);
        } else {
            SpliceKit_log(@"  [%s] NOTE: %s has no ObjC -updateCatalogAndRegistry selector; guarded related ObjC entry points instead", phase, name);
            SpliceKit_trackSwizzle(@"CloudContentCatalog.updateCatalogAndRegistry", NO);
        }
    }

    // CloudContentFeatureFlag — prevent user-visible first-launch UI paths.
    if (strstr(name, "CloudContentFeatureFlag")) {
        SpliceKit_log(@"  [%s] Found class: %s", phase, name);
        BOOL handled = NO;
        handled |= SpliceKit_replaceClassMethod(cls,
                                                @selector(isEnabled),
                                                (IMP)returnNO,
                                                phase,
                                                @"CloudContentFeatureFlag.isEnabled");
        handled |= SpliceKit_replaceClassMethod(cls,
                                                NSSelectorFromString(@"shouldShowFirstLaunchExperience"),
                                                (IMP)returnNO_silent,
                                                phase,
                                                @"CloudContentFeatureFlag.shouldShowFirstLaunchExperience");
        if (!handled) {
            SpliceKit_log(@"  [%s] WARNING: %s exists but known feature-flag selectors were not found", phase, name);
            SpliceKit_trackSwizzle(@"CloudContentFeatureFlag.isEnabled", NO);
        }
    }
}

static void SpliceKit_swizzleKnownCloudContentClasses(const char *phase) {
    const char *classNames[] = {
        "CCFirstLaunchHelper",
        "_TtC13Final_Cut_Pro29CloudContentFirstLaunchHelper",
        "_TtC17Final_Cut_Pro_App29CloudContentFirstLaunchHelper",
        "_TtC13Final_Cut_Pro19CloudContentCatalog",
        "_TtC17Final_Cut_Pro_App19CloudContentCatalog",
        "_TtC13Final_Cut_Pro23CloudContentFeatureFlag",
        "_TtC17Final_Cut_Pro_App23CloudContentFeatureFlag",
        NULL
    };

    for (int i = 0; classNames[i] != NULL; i++) {
        SpliceKit_swizzleCloudContentClass(objc_getClass(classNames[i]), phase);
    }
}

// Brute-force CloudContent neutralizer: first targets the known Swift/ObjC
// classes by exact runtime name, then enumerates registered classes to catch
// Apple renames between FCP editions and point releases.
// FCP 13 MotionVFX remote content: MVFXRemoteContext resolves its service
// endpoints through HostURLCache -> CloudContentCatalog.remoteAppConfig(environment:),
// which goes straight to CloudKit. A re-signed FCP can't carry Apple's iCloud
// entitlements, so CloudKit traps the process (EXC_BREAKPOINT on a cooperative
// thread). Creator Studio 13.0 reaches this at launch: the $defer in Swift's
// CloudContentFirstLaunchHelper.setupAndPresentFirstLaunchIfNeeded() calls these
// @objc entry points even when the ObjC first-launch method is neutralized.
// Complete them immediately with an empty context. The bundled MotionVFX manifest
// ("[MissingContent] seed: source=bundled floor") is unaffected.
static void SpliceKit_logMVFXRemoteContextBlockedOnce(SEL sel) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SpliceKit_log(@"BLOCKED MotionVFX remote context (-%@): CloudKit unavailable without "
                      @"iCloud entitlements; returning an empty context (further calls not logged)",
                      NSStringFromSelector(sel));
    });
}

static void SpliceKit_mvfxEmptyRemoteContext(id self, SEL _cmd, id completion) {
    SpliceKit_logMVFXRemoteContextBlockedOnce(_cmd);
    if (completion) ((void (^)(NSDictionary *))completion)(@{});
}

static void SpliceKit_mvfxEmptyRemoteContextRefreshing(id self, SEL _cmd, id currentToken,
                                                       BOOL force, id completion) {
    (void)currentToken; (void)force;
    SpliceKit_logMVFXRemoteContextBlockedOnce(_cmd);
    if (completion) ((void (^)(NSDictionary *))completion)(@{});
}

static void SpliceKit_neutralizeMVFXRemoteContextClass(Class cls, const char *phase) {
    if (!cls) return;
    struct { SEL sel; IMP imp; } hooks[] = {
        { NSSelectorFromString(@"remoteContextWithCompletionHandler:"),
          (IMP)SpliceKit_mvfxEmptyRemoteContext },
        { NSSelectorFromString(@"remoteContextRefreshingIfCurrent:WithForce:CompletionHandler:"),
          (IMP)SpliceKit_mvfxEmptyRemoteContextRefreshing },
    };
    for (size_t i = 0; i < sizeof(hooks) / sizeof(hooks[0]); i++) {
        Method m = class_getInstanceMethod(cls, hooks[i].sel);
        if (!m || method_getImplementation(m) == hooks[i].imp) continue;
        SpliceKit_setImplementation(cls, m, hooks[i].imp);
        SpliceKit_log(@"  [%s] Swizzled %s -%@ -> empty context", phase, class_getName(cls),
                      NSStringFromSelector(hooks[i].sel));
        SpliceKit_trackSwizzle(@"MVFXRemoteContext.remoteContext", YES);
    }
}

// With no remote context there is no MotionVFX base URL, so MVFXManifestFetcher's
// background refresh asks MVFXNetworkClient to GET a nil URL string, and
// +[NSURLComponents componentsWithString:nil] throws, aborting FCP. Treat a
// missing URL as a failed request (nil data), which the fetcher already handles;
// requests with a real URL are passed through untouched.
static IMP sOrigMVFXFetchManifestData = NULL;
static IMP sOrigMVFXAuthenticatedGET = NULL;
static IMP sOrigMVFXSendGET = NULL;

static BOOL SpliceKit_mvfxURLStringMissing(id urlString, SEL sel) {
    if ([urlString isKindOfClass:[NSString class]] && [(NSString *)urlString length] > 0) return NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SpliceKit_log(@"[MVFX] Skipping MotionVFX request with no URL (-%@); remote context "
                      @"unavailable (further skips not logged)", NSStringFromSelector(sel));
    });
    return YES;
}

static id SpliceKit_mvfxFetchManifestData(id self, SEL _cmd, id urlString) {
    if (SpliceKit_mvfxURLStringMissing(urlString, _cmd)) return nil;
    return ((id (*)(id, SEL, id))sOrigMVFXFetchManifestData)(self, _cmd, urlString);
}

static id SpliceKit_mvfxAuthenticatedGET(id self, SEL _cmd, id urlString, BOOL setUserAgent,
                                         NSInteger *statusCode) {
    if (SpliceKit_mvfxURLStringMissing(urlString, _cmd)) {
        if (statusCode) *statusCode = 0;
        return nil;
    }
    return ((id (*)(id, SEL, id, BOOL, NSInteger *))sOrigMVFXAuthenticatedGET)(
        self, _cmd, urlString, setUserAgent, statusCode);
}

static id SpliceKit_mvfxSendGET(id self, SEL _cmd, id urlString, id token, BOOL setUserAgent,
                                NSInteger *statusCode) {
    if (SpliceKit_mvfxURLStringMissing(urlString, _cmd)) {
        if (statusCode) *statusCode = 0;
        return nil;
    }
    return ((id (*)(id, SEL, id, id, BOOL, NSInteger *))sOrigMVFXSendGET)(
        self, _cmd, urlString, token, setUserAgent, statusCode);
}

static void SpliceKit_guardMVFXNetworkClient(const char *phase) {
    static BOOL sInstalled = NO;
    if (sInstalled) return;
    Class cls = objc_getClass("MVFXNetworkClient");   // MVFXContentKit.framework (FCP 13+)
    if (!cls) return;
    struct { NSString *sel; IMP imp; IMP *orig; } hooks[] = {
        { @"fetchManifestDataAtURLString:", (IMP)SpliceKit_mvfxFetchManifestData, &sOrigMVFXFetchManifestData },
        { @"authenticatedGETToURLString:setUserAgent:statusCode:", (IMP)SpliceKit_mvfxAuthenticatedGET, &sOrigMVFXAuthenticatedGET },
        { @"sendGETToURLString:token:setUserAgent:statusCode:", (IMP)SpliceKit_mvfxSendGET, &sOrigMVFXSendGET },
    };
    for (size_t i = 0; i < sizeof(hooks) / sizeof(hooks[0]); i++) {
        SEL sel = NSSelectorFromString(hooks[i].sel);
        if (![cls instancesRespondToSelector:sel]) continue;
        *hooks[i].orig = SpliceKit_swizzleMethod(cls, sel, hooks[i].imp);
    }
    sInstalled = YES;
    SpliceKit_log(@"  [%s] Guarded MVFXNetworkClient against missing MotionVFX URLs "
                  @"(fetchManifest:%s authGET:%s sendGET:%s)", phase,
                  sOrigMVFXFetchManifestData ? "✓" : "✗",
                  sOrigMVFXAuthenticatedGET ? "✓" : "✗",
                  sOrigMVFXSendGET ? "✓" : "✗");
}

static void SpliceKit_neutralizeMVFXRemoteContext(const char *phase) {
    const char *names[] = {
        "_TtC13Final_Cut_Pro17MVFXRemoteContext",      // Final Cut Pro 13
        "_TtC17Final_Cut_Pro_App17MVFXRemoteContext",  // Final Cut Pro Creator Studio 13
        NULL
    };
    for (int i = 0; names[i]; i++) {
        SpliceKit_neutralizeMVFXRemoteContextClass(objc_getClass(names[i]), phase);
    }
    SpliceKit_guardMVFXNetworkClient(phase);
}

static void SpliceKit_swizzleCloudContentClasses(const char *phase) {
    SpliceKit_swizzleKnownCloudContentClasses(phase);
    SpliceKit_neutralizeMVFXRemoteContext(phase);

    int numClasses = objc_getClassList(NULL, 0);
    if (numClasses <= 0) return;

    Class *classes = (Class *)malloc(sizeof(Class) * numClasses);
    if (!classes) return;
    objc_getClassList(classes, numClasses);

    for (int i = 0; i < numClasses; i++) {
        const char *name = class_getName(classes[i]);
        if (!name) continue;
        if (strstr(name, "CCFirstLaunchHelper") ||
            strstr(name, "CloudContentFirstLaunchHelper") ||
            strstr(name, "CloudContentCatalog") ||
            strstr(name, "CloudContentFeatureFlag")) {
            SpliceKit_swizzleCloudContentClass(classes[i], phase);
        }
    }

    free(classes);
}

// CloudContent/ImagePlayground crashes at launch because:
//   PEAppController.presentMainWindowOnAppLaunch: checks CloudContentFeatureFlag.isEnabled,
//   which triggers CloudContentCatalog.shared -> CCFirstLaunchHelper -> CloudKit.
//   Without proper iCloud entitlements, CloudKit throws an uncaught exception.
//
// Fix: make the feature flag return NO so the entire code path is skipped.
// Same deal with FFImagePlayground.isAvailable — it goes through a similar CloudKit path.
static IMP sOriginalCloudServices;

static id SpliceKit_cloudServices(id self, SEL _cmd) {
    id services = ((id (*)(id, SEL))sOriginalCloudServices)(self, _cmd);
    if (services && ![services isKindOfClass:NSArray.class]) return services;
    if ([services containsObject:@"CloudKit"] || [services containsObject:@"CloudKit-Anonymous"]) return services;
    return [services ?: @[] arrayByAddingObject:@"CloudKit-Anonymous"];
}

// CloudKit kills the process when an app without Apple's iCloud entitlement makes
// a container, and Swift callers such as File > Download Demo Project reach it
// without any method we could swizzle. This only skips that in-process check:
// CloudKit then reports an ordinary "not permitted" error to the caller.
static void SpliceKit_preventCloudKitTrap(void) {
    dlopen("/System/Library/Frameworks/CloudKit.framework/CloudKit", RTLD_LAZY);
    Method method = class_getInstanceMethod(objc_getClass("CKEntitlements"), NSSelectorFromString(@"cloudServices"));
    BOOL usable = method && method_getTypeEncoding(method)[0] == '@';
    if (usable) sOriginalCloudServices = SpliceKit_setImplementation(objc_getClass("CKEntitlements"), method, (IMP)SpliceKit_cloudServices);
    SpliceKit_trackSwizzle(@"CKEntitlements.cloudServices", usable);
    SpliceKit_log(@"CloudKit entitlement trap %@", usable ? @"guarded" : @"NOT guarded: CKEntitlements.cloudServices not found");
}

static void SpliceKit_disableCloudContent(void) {
    SpliceKit_log(@"Disabling CloudContent/ImagePlayground...");

    // Swift class names get mangled. Try the mangled name first, then the demangled form.
    Class ccFlag = objc_getClass("_TtC13Final_Cut_Pro23CloudContentFeatureFlag");
    if (!ccFlag) {
        ccFlag = objc_getClass("Final_Cut_Pro.CloudContentFeatureFlag");
    }

    if (ccFlag) {
        Method m = class_getClassMethod(ccFlag, @selector(isEnabled));
        if (m) {
            SpliceKit_setImplementation(object_getClass(ccFlag), m, (IMP)returnNO);
            SpliceKit_log(@"  Swizzled +[CloudContentFeatureFlag isEnabled] -> NO");
            SpliceKit_trackSwizzle(@"CloudContentFeatureFlag.isEnabled", YES);
        } else {
            SpliceKit_log(@"  WARNING: +isEnabled not found on CloudContentFeatureFlag");
            SpliceKit_trackSwizzle(@"CloudContentFeatureFlag.isEnabled", NO);
        }
    } else {
        SpliceKit_log(@"  WARNING: CloudContentFeatureFlag class not found");
        SpliceKit_trackSwizzle(@"CloudContentFeatureFlag.isEnabled", NO);
    }

    Class ipClass = objc_getClass("_TtC5Flexo17FFImagePlayground");
    if (!ipClass) ipClass = objc_getClass("Flexo.FFImagePlayground");
    if (ipClass) {
        Method m = class_getClassMethod(ipClass, @selector(isAvailable));
        if (m) {
            SpliceKit_setImplementation(object_getClass(ipClass), m, (IMP)returnNO);
            SpliceKit_log(@"  Swizzled +[FFImagePlayground isAvailable] -> NO");
        }
    }

    // Handle the first-launch helper directly — the feature flag swizzle may not
    // take effect on all FCP versions, so we also noop the helper that triggers
    // CloudKit (which requires iCloud entitlements lost after re-signing).
    //
    // FCP < 12.2: ObjC class CCFirstLaunchHelper, method -setupAndPresentFirstLaunchIfNeededWithCompletionHandler:
    // FCP >= 12.2: Swift class CloudContentFirstLaunchHelper, method -setupAndPresentFirstLaunchIfNeeded
    Class ccHelper = objc_getClass("CCFirstLaunchHelper");
    if (ccHelper) {
        SEL sel = NSSelectorFromString(@"setupAndPresentFirstLaunchIfNeededWithCompletionHandler:");
        Method m = class_getInstanceMethod(ccHelper, sel);
        if (m) {
            SpliceKit_setImplementation(ccHelper, m, (IMP)noopMethodWithArg);
            SpliceKit_log(@"  Handled CCFirstLaunchHelper (CloudKit entitlements fix)");
            SpliceKit_trackSwizzle(@"CloudContentFirstLaunchHelper.setupAndPresent(completion:)", YES);
        } else {
            SpliceKit_trackSwizzle(@"CloudContentFirstLaunchHelper.setupAndPresent(completion:)", NO);
        }
    }

    // Brute-force scan: enumerate ALL registered ObjC classes and swizzle anything
    // with CloudContent in the name. This avoids guessing Swift mangled names, which
    // vary by FCP version and compiler. At constructor time Swift classes may not be
    // registered yet (lazy loading), so we also retry this in WillFinishLaunching.
    SpliceKit_swizzleCloudContentClasses("constructor");

    SpliceKit_log(@"CloudContent/ImagePlayground disabled.");
}

#pragma mark - App Store Receipt Validation
//
// Validates the App Store receipt from the original (unmodded) FCP installation.
// The receipt is a PKCS7-signed ASN.1 blob from Apple. We verify the signature
// via CMSDecoder and parse the payload to extract the bundle ID, confirming the
// user legitimately downloaded the app from the App Store.
//
// This runs locally — no network calls, no Apple servers.
//

#import <Security/CMSDecoder.h>

// Read a DER length field. Returns bytes consumed (0 on error).
static size_t SpliceKit_readDERLength(const uint8_t *buf, size_t bufLen, size_t *outLen) {
    if (bufLen == 0) return 0;
    uint8_t first = buf[0];
    if (!(first & 0x80)) {
        *outLen = first;
        return 1;
    }
    size_t numBytes = first & 0x7F;
    if (numBytes == 0 || numBytes > 4 || numBytes >= bufLen) return 0;
    size_t len = 0;
    for (size_t i = 0; i < numBytes; i++)
        len = (len << 8) | buf[1 + i];
    *outLen = len;
    return 1 + numBytes;
}

// Parse the ASN.1 receipt payload and extract the bundle ID (attribute type 2).
// Receipt structure: SET { SEQUENCE { INTEGER type, INTEGER version, OCTET STRING value } ... }
static NSString *SpliceKit_extractBundleIdFromPayload(NSData *payload) {
    const uint8_t *buf = payload.bytes;
    size_t total = payload.length;
    if (total < 2) return nil;

    // Outer SET (tag 0x31)
    if (buf[0] != 0x31) return nil;
    size_t setLen = 0;
    size_t off = 1 + SpliceKit_readDERLength(buf + 1, total - 1, &setLen);
    size_t setEnd = off + setLen;
    if (setEnd > total) setEnd = total;

    while (off < setEnd) {
        // Each entry is a SEQUENCE (tag 0x30)
        if (buf[off] != 0x30) break;
        size_t seqLen = 0;
        size_t hdr = 1 + SpliceKit_readDERLength(buf + off + 1, setEnd - off - 1, &seqLen);
        size_t seqStart = off + hdr;
        size_t seqEnd = seqStart + seqLen;
        if (seqEnd > setEnd) break;

        // Parse: INTEGER type
        size_t p = seqStart;
        if (p >= seqEnd || buf[p] != 0x02) { off = seqEnd; continue; }
        p++;
        size_t intLen = 0;
        p += SpliceKit_readDERLength(buf + p, seqEnd - p, &intLen);
        int attrType = 0;
        for (size_t i = 0; i < intLen && i < 4; i++)
            attrType = (attrType << 8) | buf[p + i];
        p += intLen;

        // Skip: INTEGER version
        if (p >= seqEnd || buf[p] != 0x02) { off = seqEnd; continue; }
        p++;
        size_t verLen = 0;
        p += SpliceKit_readDERLength(buf + p, seqEnd - p, &verLen);
        p += verLen;

        // OCTET STRING value
        if (p >= seqEnd || buf[p] != 0x04) { off = seqEnd; continue; }
        p++;
        size_t valLen = 0;
        p += SpliceKit_readDERLength(buf + p, seqEnd - p, &valLen);

        // Type 2 = Bundle Identifier. The value is a UTF8String (tag 0x0C) inside the OCTET STRING.
        if (attrType == 2 && p + valLen <= seqEnd) {
            const uint8_t *val = buf + p;
            if (valLen >= 2 && val[0] == 0x0C) {
                size_t strLen = 0;
                size_t strHdr = 1 + SpliceKit_readDERLength(val + 1, valLen - 1, &strLen);
                if (strHdr + strLen <= valLen) {
                    return [[NSString alloc] initWithBytes:val + strHdr
                                                    length:strLen
                                                  encoding:NSUTF8StringEncoding];
                }
            }
        }

        off = seqEnd;
    }
    return nil;
}

// Log diagnostic details about a receipt (PKCS7 signature, bundle ID).
// This is informational only — the result does not gate app launch.
static void SpliceKit_logReceiptDiagnostics(NSData *receiptData, NSString *receiptPath) {
    CMSDecoderRef decoder = NULL;
    OSStatus status = CMSDecoderCreate(&decoder);
    if (status != noErr) {
        SpliceKit_log(@"[Receipt] CMSDecoderCreate failed: %d", (int)status);
        return;
    }

    status = CMSDecoderUpdateMessage(decoder, receiptData.bytes, receiptData.length);
    if (status != noErr) {
        SpliceKit_log(@"[Receipt] CMSDecoderUpdateMessage failed: %d", (int)status);
        CFRelease(decoder);
        return;
    }

    status = CMSDecoderFinalizeMessage(decoder);
    if (status != noErr) {
        SpliceKit_log(@"[Receipt] CMSDecoderFinalizeMessage failed: %d", (int)status);
        CFRelease(decoder);
        return;
    }

    size_t numSigners = 0;
    CMSDecoderGetNumSigners(decoder, &numSigners);
    if (numSigners == 0) {
        SpliceKit_log(@"[Receipt] No signers in receipt");
        CFRelease(decoder);
        return;
    }

    SecPolicyRef policy = SecPolicyCreateBasicX509();
    CMSSignerStatus signerStatus = kCMSSignerUnsigned;
    SecTrustRef trust = NULL;
    OSStatus certVerifyResult = 0;

    status = CMSDecoderCopySignerStatus(decoder, 0, policy, TRUE,
                                        &signerStatus, &trust, &certVerifyResult);

    BOOL signatureValid = (status == noErr && signerStatus == kCMSSignerValid);
    SpliceKit_log(@"[Receipt] Signature: %@ (signerStatus=%d certVerify=%d)",
        signatureValid ? @"VALID" : @"INVALID", (int)signerStatus, (int)certVerifyResult);

    if (trust) CFRelease(trust);
    if (policy) CFRelease(policy);

    CFDataRef contentRef = NULL;
    status = CMSDecoderCopyContent(decoder, &contentRef);
    CFRelease(decoder);

    if (status != noErr || !contentRef) {
        SpliceKit_log(@"[Receipt] Failed to extract payload: %d", (int)status);
        return;
    }

    NSData *payload = (__bridge_transfer NSData *)contentRef;
    NSString *bundleId = SpliceKit_extractBundleIdFromPayload(payload);
    if (bundleId) {
        BOOL bundleIdMatch = [bundleId isEqualToString:@"com.apple.FinalCut"] ||
                             [bundleId isEqualToString:@"com.apple.FinalCutApp"];
        SpliceKit_log(@"[Receipt] Bundle ID: \"%@\" %@",
            bundleId, bundleIdMatch ? @"MATCH" : @"MISMATCH");
    } else {
        SpliceKit_log(@"[Receipt] Could not extract bundle ID from payload");
    }
}

// Paths checked during the last receipt search (used in error reporting).
static NSArray *sCheckedReceiptPaths = nil;

// Search for an App Store receipt file at known locations.
// Returns YES if a receipt file is found (file existence is sufficient).
// PKCS7/signature details are logged for diagnostics but do not gate the result.
static BOOL SpliceKit_findReceiptFile(void) {
    NSMutableArray *paths = [NSMutableArray array];

    // 1. Running app's own receipt (patcher copies it into the modded bundle)
    NSURL *receiptURL = [[NSBundle mainBundle] appStoreReceiptURL];
    if (receiptURL.path) {
        [paths addObject:receiptURL.path];
    }

    // 2. Original Creator Studio install
    [paths addObject:
        @"/Applications/Final Cut Pro Creator Studio.app/Contents/_MASReceipt/receipt"];

    // 3. Standard FCP install (user may have both editions)
    [paths addObject:
        @"/Applications/Final Cut Pro.app/Contents/_MASReceipt/receipt"];

    sCheckedReceiptPaths = [paths copy];

    for (NSString *path in paths) {
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (data.length > 0) {
            SpliceKit_log(@"[Receipt] Found: %@ (%lu bytes)", path, (unsigned long)data.length);
            SpliceKit_logReceiptDiagnostics(data, path);
            return YES;
        }
    }

    SpliceKit_log(@"[Receipt] No App Store receipt found. Checked:");
    for (NSString *path in paths) {
        SpliceKit_log(@"[Receipt]   %@", path);
    }
    return NO;
}

// Handle subscription validation based on which FCP edition is running.
// - Standard FCP (com.apple.FinalCut): perpetual license, no receipt check needed.
// - Creator Studio (com.apple.FinalCutApp): subscription-based, verify receipt file exists.
// - Unknown: proceed without blocking (future-proofing).
//
// Creator Studio uses an online subscription validation flow (SPV) at launch.
// After ad-hoc re-signing for dylib injection, the entitlements required for that
// online check are lost, causing a "Cannot Connect" error on startup. We route
// around it by making isSPVEnabled return NO.
static void SpliceKit_handleSubscriptionValidation(void) {
    SpliceKit_log(@"Checking subscription status...");

    NSString *bundleId = [[NSBundle mainBundle] bundleIdentifier];
    SpliceKit_log(@"  Bundle identifier: %@", bundleId ?: @"(nil)");

    BOOL isCreatorStudio = [bundleId isEqualToString:@"com.apple.FinalCutApp"];
    BOOL isStandardFCP   = [bundleId isEqualToString:@"com.apple.FinalCut"];

    if (isStandardFCP) {
        // Standard FCP is a perpetual license — no subscription to validate.
        SpliceKit_log(@"  Standard FCP detected — skipping receipt validation");
    } else if (isCreatorStudio) {
        // Creator Studio requires a subscription. Verify the App Store receipt
        // file exists to confirm the user downloaded it from the App Store.
        SpliceKit_log(@"  Creator Studio detected — checking for App Store receipt");
        BOOL receiptFound = SpliceKit_findReceiptFile();
        if (!receiptFound) {
            SpliceKit_log(@"  No App Store receipt found");
            [[NSNotificationCenter defaultCenter]
                addObserverForName:NSApplicationDidFinishLaunchingNotification
                object:nil queue:nil usingBlock:^(NSNotification *note) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        NSMutableString *info = [NSMutableString stringWithString:
                            @"SpliceKit could not find an App Store receipt for "
                            @"Final Cut Pro Creator Studio.\n\nChecked locations:\n"];
                        for (NSString *path in sCheckedReceiptPaths) {
                            [info appendFormat:@"  \u2022 %@\n", path];
                        }
                        [info appendString:
                            @"\nPossible causes:\n"
                            @"  \u2022 Final Cut Pro was not installed from the App Store\n"
                            @"  \u2022 The original app was deleted before patching\n"
                            @"  \u2022 Volume license or MDM installation (no App Store receipt)\n"
                            @"\nPlease reinstall Final Cut Pro Creator Studio from the "
                            @"App Store, then re-run the SpliceKit patcher."];

                        NSAlert *alert = [[NSAlert alloc] init];
                        [alert setMessageText:@"No Valid Subscription Found"];
                        [alert setInformativeText:info];
                        [alert setAlertStyle:NSAlertStyleCritical];
                        [alert addButtonWithTitle:@"Quit"];
                        [alert runModal];
                        [NSApp terminate:nil];
                    });
                }];
            return;
        }
        SpliceKit_log(@"  Receipt found — proceeding with offline validation");
    } else {
        // Unknown bundle ID — don't block. Could be a renamed app or future edition.
        SpliceKit_log(@"  Unknown bundle ID \"%@\" — proceeding without receipt check", bundleId);
    }

    // Route the subscription check through the standard (non-online) launch path.
    // For standard FCP this is a harmless no-op. For Creator Studio it bypasses
    // the broken online SPV check.
    Class flexo = objc_getClass("Flexo");
    if (flexo) {
        Method m = class_getClassMethod(flexo, @selector(isSPVEnabled));
        if (m) {
            SpliceKit_setImplementation(object_getClass(flexo), m, (IMP)returnNO_silent);
            SpliceKit_log(@"  Configured offline subscription validation");
        }
    }

    Class pcFeature = objc_getClass("PCAppFeature");
    if (pcFeature) {
        Method m = class_getClassMethod(pcFeature, @selector(isSPVEnabled));
        if (m)
            SpliceKit_setImplementation(object_getClass(pcFeature), m, (IMP)returnNO_silent);
    }

    // Each enhanced copy shares the original editor's defaults domain.
    // Keep CloudContent crash handling local to this process. Leave the
    // user's first-launch state and content preferences untouched.
    SpliceKit_log(@"  Subscription validation configured");
    SpliceKit_logCloudContentGuardSummary(@"subscription-validation");
}

#pragma mark - Constructor
//
// __attribute__((constructor)) means this runs automatically when the dylib is loaded,
// before FCP's main() function. At this point most of FCP's frameworks aren't loaded
// yet, so we can only do early setup: logging, crash prevention patches, and
// registering for the "app finished launching" notification where the real work happens.
//

__attribute__((constructor))
static void SpliceKit_init(void) {
    SpliceKit_initLogging();

    SpliceKit_log(@"================================================");
    SpliceKit_log(@"SpliceKit v%s initializing...", SPLICEKIT_VERSION);
    SpliceKit_log(@"PID: %d", getpid());
    SpliceKit_log(@"Home: %@", NSHomeDirectory());

    // Log OS + FCP version early (before any swizzles) so crash logs are diagnosable.
    // SpliceKit_checkCompatibility logs FCP version too, but runs at didFinishLaunching
    // which is too late if the app crashes during startup.
    NSOperatingSystemVersion osv = [[NSProcessInfo processInfo] operatingSystemVersion];
    SpliceKit_log(@"macOS: %ld.%ld.%ld", (long)osv.majorVersion, (long)osv.minorVersion, (long)osv.patchVersion);
    NSDictionary *fcpInfo = [[NSBundle mainBundle] infoDictionary];
    SpliceKit_log(@"FCP: %@ (build %@)",
                  fcpInfo[@"CFBundleShortVersionString"] ?: @"?",
                  fcpInfo[@"CFBundleVersion"] ?: @"?");

    // Log signing status — critical for diagnosing CloudKit/entitlement crashes
    SecStaticCodeRef staticCode = NULL;
    OSStatus codeErr = SecStaticCodeCreateWithPath(
        (__bridge CFURLRef)[[NSBundle mainBundle] bundleURL], kSecCSDefaultFlags, &staticCode);
    if (codeErr == errSecSuccess && staticCode) {
        CFDictionaryRef signingInfo = NULL;
        OSStatus infoErr = SecCodeCopySigningInformation(
            (SecCodeRef)staticCode, kSecCSSigningInformation, &signingInfo);
        if (infoErr == errSecSuccess && signingInfo) {
            NSString *teamID = ((__bridge NSDictionary *)signingInfo)[@"teamid"];
            NSNumber *flags  = ((__bridge NSDictionary *)signingInfo)[@"flags"];
            SpliceKit_log(@"Signing: team=%@, flags=%@",
                          teamID ?: @"(ad-hoc)", flags ?: @"?");
            CFRelease(signingInfo);
        } else {
            SpliceKit_log(@"Signing: could not read (err=%d)", (int)infoErr);
        }
        CFRelease(staticCode);
    } else {
        SpliceKit_log(@"Signing: no static code (err=%d)", (int)codeErr);
    }

    // Log entitlements applied to this binary
    SpliceKit_logEntitlements();

    SpliceKit_log(@"================================================");

    sConstructorStart = CFAbsoluteTimeGetCurrent();

    // Local crash logger (NSException + fatal signals) -> ~/Library/Logs/SpliceKit.
    SpliceKit_installCrashHandlers();
    SpliceKit_log(@"Crash handlers installed (NSException + SIGTRAP/SIGABRT/SIGSEGV/SIGBUS)");

    // These patches need to land before FCP's own init code runs
    SpliceKit_preventCloudKitTrap();
    SpliceKit_disableCloudContent();
    SpliceKit_handleSubscriptionValidation();
    SpliceKit_fixShutdownHang();

    // Retry CloudContent swizzles at WillFinishLaunching — Swift classes that were
    // lazily registered at constructor time should be available now. This fires BEFORE
    // DidFinishLaunching where the CloudContent first-launch flow runs.
    [[NSNotificationCenter defaultCenter]
        addObserverForName:NSApplicationWillFinishLaunchingNotification
        object:nil queue:nil usingBlock:^(NSNotification *note) {
            sWillLaunchTime = CFAbsoluteTimeGetCurrent();
            SpliceKit_log(@"WillFinishLaunching (%.2fs after constructor)",
                          sWillLaunchTime - sConstructorStart);
            SpliceKit_swizzleCloudContentClasses("willLaunch");
            SpliceKit_logCloudContentGuardSummary(@"will-launch");
            SpliceKit_logLoadedFrameworks();
            SpliceKitURLImport_bootstrapAtLaunchPhase(@"will-launch");
            SpliceKit_safeInstall("MKVWillLaunchHooks", ^{
                extern void SpliceKitMKV_bootstrapAtLaunchPhase(NSString *phase);
                SpliceKitMKV_bootstrapAtLaunchPhase(@"will-launch");
            });
        }];

    // Everything else waits for the app to finish launching
    [[NSNotificationCenter defaultCenter]
        addObserverForName:NSApplicationDidFinishLaunchingNotification
        object:nil queue:nil usingBlock:^(NSNotification *note) {
            sDidLaunchTime = CFAbsoluteTimeGetCurrent();
            SpliceKit_appDidLaunch();
        }];

    SpliceKit_log(@"Constructor complete. Waiting for app launch...");
}
#endif
