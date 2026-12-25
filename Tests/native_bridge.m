// Exercise production handlers in a standalone process, with in-memory stand-ins
// for editor objects. Never access the real pasteboard or start the bridge.
#import <AppKit/AppKit.h>
#import <AVFoundation/AVFoundation.h>
#import <sys/stat.h>
#import <stdio.h>
#import <unistd.h>
#import <fcntl.h>
#include <errno.h>
#include <stdatomic.h>
#include <float.h>
// Model one destination on a coarse volume. Keep the actual directory,
// inode, size, links and bytes. Only its two recorded timestamps stand still.
static struct stat fixedExportStamp;
static BOOL freezeExportClock;
static int applyExportClock(int status, struct stat *item) {
    if (!status && freezeExportClock && item->st_dev == fixedExportStamp.st_dev && item->st_ino == fixedExportStamp.st_ino) {
        item->st_mtimespec = fixedExportStamp.st_mtimespec;
        item->st_ctimespec = fixedExportStamp.st_ctimespec;
    }
    return status;
}
static int exportLstat(const char *path, struct stat *item) { return applyExportClock(lstat(path, item), item); }
static int exportFstat(int fd, struct stat *item) { return applyExportClock(fstat(fd, item), item); }
static int fixtureExportRename(int fromFD, const char *from, int toFD, const char *to, unsigned int flags);
static int fixtureExportLink(int fromFD, const char *from, int toFD, const char *to, int flags);
// Advance the verifier's clock only after a successful writer callback. The
// actual deadline calculation and dispatch through both RPCs remain in use.
static BOOL expireExportVerification;
@interface NSProcessInfo (FixtureExportClock)
- (NSTimeInterval)fixtureExportUptime;
@end
@implementation NSProcessInfo (FixtureExportClock)
- (NSTimeInterval)fixtureExportUptime { return expireExportVerification ? DBL_MAX : self.systemUptime; }
@end
@interface TestMusicSession : NSObject
@property (copy) NSURL *outputURL;
@property (copy) AVFileType outputFileType;
@property (strong) AVAudioMix *audioMix;
+ (instancetype)exportSessionWithAsset:(AVAsset *)asset presetName:(NSString *)preset;
- (NSArray *)supportedFileTypes;
- (NSError *)error;
- (AVAssetExportSessionStatus)status;
- (void)cancelExport;
- (void)exportAsynchronouslyWithCompletionHandler:(dispatch_block_t)completion;
@end
static NSUInteger generalReads, releases, imports, clipImports;
static BOOL acceptImport, importPartially, missingDocumentSelector;
static id importReceipt, importResults;
static NSString *importedXML;
@interface TestPasteboard : NSPasteboard
+ (instancetype)generalPasteboard;
+ (instancetype)pasteboardWithUniqueName;
@end
@interface TestBoardContents : NSObject
@property (copy) NSData *data;
@end
@implementation TestBoardContents
- (void)clearContents { self.data = nil; }
- (BOOL)setData:(NSData *)data forType:(NSString *)type { self.data = data; return YES; }
- (BOOL)containsXML { return self.data.length > 0; }
- (NSString *)stringForType:(NSString *)type { return [[NSString alloc] initWithData:self.data encoding:NSUTF8StringEncoding]; }
- (void)releaseGlobally { releases++; }
@end
@implementation TestPasteboard
+ (instancetype)generalPasteboard {
    static TestBoardContents *board;
    if (!board) board = [TestBoardContents new];
    generalReads++;
    return (id)board;
}
+ (instancetype)pasteboardWithUniqueName { return (id)[TestBoardContents new]; }
@end
// Capture the file handoff without opening a real application or library.
static NSURL *lastImportURL;
static BOOL rejectFile;
@interface TestImportWorkspace : NSObject
@end
@implementation TestImportWorkspace
+ (instancetype)sharedWorkspace { return [self new]; }
- (void)openURLs:(NSArray<NSURL *> *)urls withApplicationAtURL:(NSURL *)app
   configuration:(NSWorkspaceOpenConfiguration *)config
completionHandler:(void (^)(NSRunningApplication *, NSError *))completion {
    lastImportURL = urls.firstObject;
    completion(rejectFile ? nil : (id)self, rejectFile ? [NSError errorWithDomain:@"fixture" code:1 userInfo:nil] : nil);
}
@end
// Exercise the production transcript panel and handlers with only rendering
// and persistence replaced. No AppKit windows or speech services are started.
#import "../Sources/SpliceKitTranscriptPanel.h"
@interface FixtureTranscriptPanel : SpliceKitTranscriptPanel
@property (copy) NSString *notice;
@end
#define SpliceKitTranscriptPanel FixtureTranscriptPanel
#define NSWorkspace TestImportWorkspace
#define NSPasteboard TestPasteboard
#define lstat exportLstat
#define fstat exportFstat
#define renameatx_np fixtureExportRename
#define linkat fixtureExportLink
#define systemUptime fixtureExportUptime
#define AVAssetExportSession TestMusicSession
#import "../Sources/SpliceKitEditGuard.m"
#import "../Sources/SpliceKitServer.m"
#undef AVAssetExportSession
#undef systemUptime
#undef linkat
#undef renameatx_np
#undef fstat
#undef lstat
#undef NSPasteboard
#undef NSWorkspace
#undef SpliceKitTranscriptPanel

// The dispatch table references UI types even for system.version. Satisfy
// their class symbols without linking or initializing any editor panels.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wincomplete-implementation"
#pragma clang diagnostic ignored "-Wprotocol"
// Showing the panel loads the open project's saved grouping. Setting a style saves the
// grouping that the panel holds at that moment.
static NSString *savedGrouping, *heldGrouping;
static id savedStyle;
@implementation SpliceKitCaptionPanel
+ (instancetype)sharedPanel { static id panel; return panel = panel ?: [self new]; }
- (void)showPanel { heldGrouping = savedGrouping; }
- (void)setStyle:(SpliceKitCaptionStyle *)style { savedStyle = style; savedGrouping = heldGrouping; }
- (void)transcribeTimeline {}
@end
@implementation SpliceKitCaptionStyle
+ (instancetype)presetWithID:(NSString *)presetID { return [self new]; }
@end
static dispatch_block_t fixtureInference;
static NSData *fixtureModelOutput;
@implementation SpliceKitCommandPalette
+ (instancetype)sharedPalette { return [self new]; }
- (NSDictionary *)executeCommand:(NSString *)action type:(NSString *)type {
    // Echo the delegate boundary without dispatching through NSApp.
    return @{@"paletteAction":action, @"paletteType":type};
}
- (void)executeNaturalLanguage:(NSString *)query completion:(void(^)(NSArray<NSDictionary *> *, NSString *))completion {
    if (fixtureInference) fixtureInference();
    if (fixtureModelOutput) {
        NSString *failure = nil;
        NSArray *plan = SKParseStandardPlan(fixtureModelOutput, query, &failure);
        completion(plan, failure);
    } else completion(@[@{@"type":@"effect", @"name":@"Fixture"}], nil);
}
@end
@implementation SpliceKitLogPanel @end
#pragma clang diagnostic pop

#define CHECK(...) do { if (!(__VA_ARGS__)) { fprintf(stderr, "%s:%d failed: %s\n", __FILE__, __LINE__, #__VA_ARGS__); exit(1); } } while (0)

@interface IXXMLPasteboardType : NSObject @end
@implementation IXXMLPasteboardType
+ (NSString *)generic { return @"fixture.xml"; }
+ (NSString *)current { return @"fixture.xml.current"; }
@end
static dispatch_block_t onImportTarget;
@interface FFXMLImportOptions : NSObject
@property (nonatomic, strong) id library, event, target;
@property (strong) NSURL *libraryURL;
@end
@implementation FFXMLImportOptions
- (void)setTarget:(id)target {
    _target = target;
    if (onImportTarget) onImportTarget();
}
@end
@interface FFAnchoredSequence : NSObject
@property (copy) NSString *displayName;
@property (copy) NSString *persistentID;
@property (strong) id library, event;
@end
@implementation FFAnchoredSequence @end
@interface FFMediaEventProject : FFAnchoredSequence @end
@implementation FFMediaEventProject @end
@interface FFLibrary : NSObject
@property (strong) NSURL *url;
@property (copy) NSArray *events;
@end
@implementation FFLibrary
+ (id)eventClipForSequence:(id)sequence { return sequence; }
@end
static BOOL (^xmlWriter)(NSURL *);
@interface FFXMLTranslationTask : NSObject
@property BOOL attempted;
@end
@implementation FFXMLTranslationTask
+ (id)translationTaskForClips:(NSArray *)clips { return [self new]; }
- (BOOL)exportToFile:(NSURL *)url withOptions:(id)options { return xmlWriter(url); }
- (instancetype)initForPasteboard:(TestBoardContents *)board {
    CHECK(board.containsXML);
    importedXML = [[NSString alloc] initWithData:board.data encoding:NSUTF8StringEncoding];
    return [super init];
}
- (BOOL)respondsToSelector:(SEL)sel {
    if (missingDocumentSelector && sel == @selector(importWithOptions:)) return NO;
    return [super respondsToSelector:sel];
}
- (NSError *)error {
    return self.attempted && importPartially ? [NSError errorWithDomain:@"partial" code:1 userInfo:nil] : nil;
}
- (id)importWithOptions:(id)options {
    imports++;
    self.attempted = YES;
    return acceptImport ? (importReceipt ?: @YES) : nil;
}
- (BOOL)importClipsWithOptions:(id)options { clipImports++; return YES; }
- (id)importResults { return importResults; }
@end

@interface TestBooleanImporter : NSObject
@property BOOL accept;
@property NSUInteger projects, clips;
@end
@implementation TestBooleanImporter
- (NSError *)error { return nil; }
- (BOOL)importWithOptions:(id)options { self.projects++; return self.accept; }
- (BOOL)importClipsWithOptions:(id)options { self.clips++; return YES; }
@end

@interface TestClip : NSObject
@property NSInteger start;
@property double gain;
@property NSUInteger staticWrites;
@property BOOL invalidTime, refuseWrite, ignoreWrite, refuseBegin, refuseRead;
@property NSInteger operationDepth;
@property (strong) NSMutableDictionary *points;
@end
@implementation TestClip
- (SpliceKit_CMTime)duration { return (SpliceKit_CMTime){5, 1, 1, 0}; }
- (id)effectStack { return self; }
- (id)audioLevelChannel { return self; }
- (NSInteger)keyframeCount { return self.points.count; }
- (void)removeAllKeyframes:(BOOL)remove { [self.points removeAllObjects]; }
- (void)operationBegin {
    if (self.refuseBegin) [NSException raise:@"fixture" format:@"operation rejected"];
    self.operationDepth++;
}
- (void)operationEnd { self.operationDepth--; }
- (SpliceKit_CMTime)containerToLocalTime:(SpliceKit_CMTime)time container:(id)primary {
    if (!primary || self.invalidTime) return (SpliceKit_CMTime){0, 0, 17, 0};
    time.value += (5 - self.start) * time.timescale;
    return time;
}
- (double)curveDoubleValueAtTime:(SpliceKit_CMTime)time {
    if (self.refuseRead) [NSException raise:@"fixture" format:@"read rejected"];
    return time.timescale ? [self.points[@(time.value)] doubleValue] : self.gain;
}
- (void)setCurveDoubleValue:(double)gain atTime:(SpliceKit_CMTime)time options:(unsigned int)options {
    if (self.refuseWrite) [NSException raise:@"fixture" format:@"write rejected"];
    if (self.ignoreWrite) return;
    if (!options) {
        CHECK(time.flags == 17 && time.timescale == 0);
        self.staticWrites++;
        self.gain = gain;
    } else {
        CHECK(options == 1 && time.timescale > 0);
        self.points[@(time.value)] = @(gain);
    }
}
@end

@interface TestTimeline : NSObject
@property NSUInteger selections, seeks, blades;
@property BOOL refuseSeek;
@property SpliceKit_CMTime playhead;
@property (copy) NSArray *clips;
@property (copy) NSArray *selectedItems;
@property (strong) NSMutableArray *targets, *markers;
@property (strong) id renamed;
@property SpliceKit_CMTimeRange lastRange;
@end
@implementation TestTimeline
- (id)timelineModule { return self; }
- (id)sequence { return self; }
- (SpliceKit_CMTime)playheadTime { return self.playhead; }
- (void)selectAll:(id)sender { self.selections++; }
- (SpliceKit_CMTime)frameDuration { return (SpliceKit_CMTime){1001, 24000, 1, 0}; }
- (void)setPlayheadTime:(SpliceKit_CMTime)time {
    if (self.refuseSeek) [NSException raise:@"fixture" format:@"blocked seek"];
    self.seeks++;
    self.playhead = time;
}
- (void)blade:(id)sender { self.blades++; }
- (id)primaryObject { return self; }
- (NSArray *)containedItems { return self.clips; }
- (SpliceKit_CMTimeRange)effectiveRangeOfObject:(TestClip *)clip {
    return (SpliceKit_CMTimeRange){{clip.start, 1, 1, 0}, {3, 1, 1, 0}};
}
- (BOOL)actionAddMarkerToAnchoredObject:(id)target isToDo:(BOOL)todo isChapter:(BOOL)chapter
                              withRange:(SpliceKit_CMTimeRange)range error:(NSError **)error {
    [self.targets addObject:target];
    [self.markers insertObject:[NSObject new] atIndex:0];
    self.lastRange = range;
    return YES;
}
- (NSArray *)markersInTimeRange:(SpliceKit_CMTimeRange)range { return self.markers; }
- (void)actionChangeMarkerDisplayName:(NSString *)name marker:(id)marker error:(NSError **)error {
    self.renamed = marker;
}
@end

static TestTimeline *timeline;
static NSString *lastOTIOPath;
void SpliceKit_log(NSString *format, ...) {}
NSDictionary *SpliceKit_getSwizzleResults(void) { return @{}; }
static BOOL timeoutMain;
static dispatch_block_t deferredMain;
void SpliceKit_executeOnMainThread(dispatch_block_t block) {
    block = SpliceKit_guardedBlock(block);
    if (timeoutMain) deferredMain = block;
    else block();
}
void SpliceKit_executeOnMainThreadAsync(dispatch_block_t block) {}
BOOL SpliceKit_isDualTimelineInstalled(void) { return YES; }
id SpliceKit_dualTimelineFocusedEditorContainer(void) { return timeline; }
static dispatch_block_t afterBundleRename;
static int fixtureBundleRename(const char *from, const char *to, unsigned int flags) {
    int result = renamex_np(from, to, flags);
    if (!result && afterBundleRename) afterBundleRename();
    return result;
}
// Observe path ownership without replacing conversion with a JSON echo.
#define SPLICEKIT_OTIO_CONVERTER_ONLY 1
#define SpliceKit_otioToFCPXMLWithError TestProductionOTIOToFCPXML
#define renamex_np fixtureBundleRename
#import "../Sources/SpliceKit.m"
#undef renamex_np
#undef SpliceKit_otioToFCPXMLWithError
#undef SPLICEKIT_OTIO_CONVERTER_ONLY
NSString *SpliceKit_otioToFCPXMLWithError(NSString *path, NSString **error) {
    lastOTIOPath = path;
    return TestProductionOTIOToFCPXML(path, error);
}

@interface TestMixedRangeTimeline : TestTimeline
@property SpliceKit_CMTimeRange effective;
@end
@implementation TestMixedRangeTimeline
- (SpliceKit_CMTimeRange)effectiveRangeOfObject:(TestClip *)clip { return self.effective; }
@end

static void checkRangeEnds(void) {
    TestMixedRangeTimeline *module = [TestMixedRangeTimeline new];
    timeline = module;
    TestClip *clip = [TestClip new];
    module.clips = @[clip];
    SpliceKit_CMTimeRange ranges[] = {
        {{0, 1, 1, 0}, {12, 24, 1, 0}},
        {{0, 1, 1, 0}, {3, 2, 1, 0}},
        {{1, 10, 1, 0}, {2, 10, 1, 0}},
        {{1, 2, 1, 0}, {1001, 24000, 1, 0}},
        {{10, 24, 1, 0}, {1, 24, 1, 0}}
    };
    double expected[] = {0.5, 1.5, 0.3, 13001.0 / 24000, 11.0 / 24};
    for (size_t i = 0; i < sizeof(ranges) / sizeof(*ranges); i++) {
        module.effective = ranges[i];
        module.playhead = ranges[i].start;
        NSDictionary *detail = SpliceKit_handleTimelineGetDetailedState(@{})[@"items"][0];
        NSDictionary *browser = SpliceKit_browserTimelineItemSummary(clip, module);
        NSDictionary *selection = SpliceKit_handleSelectClipAtPlayheadLane(@{@"lane": @0});
        NSDictionary *end = detail[@"endTime"];
        CHECK([end isEqual:browser[@"endTime"]] && [end isEqual:selection[@"endTime"]]);
        double mixerStart, mixerEnd;
        CHECK(SpliceKit_mixerTryReadEffectiveRange(module, @selector(effectiveRangeOfObject:), clip, &mixerStart, &mixerEnd));
        CHECK(mixerStart == SpliceKit_secondsFromTime(ranges[i].start) && mixerEnd == [end[@"seconds"] doubleValue]);
        CHECK(fabs([end[@"seconds"] doubleValue] - expected[i]) < 1e-12);
        CHECK(fabs([end[@"value"] doubleValue] / [end[@"timescale"] doubleValue] - expected[i]) < 1e-12);
    }
    CHECK(!SpliceKit_serializedRangeEnd((SpliceKit_CMTimeRange){{1,1,1,0}, {0,0,17,0}}));
    CHECK(!SpliceKit_serializedRangeEnd((SpliceKit_CMTimeRange){{INT64_MAX,1,1,0}, {1,1,1,0}}));
    puts("PASS detailed, browser and selection ranges share exact mixed-scale ends");
}

#import "native_exchange_exports.h"
#import "native_exchange_otio.h"

static void checkXMLReferences(void) {
    for (NSString *fixture in @[@"fcpx_transitions.fcpxml", @"Test Library.fcpxmld/Info.fcpxml"]) {
        NSString *path = [@"Tests/fixtures/upstream_otio_fcpxml" stringByAppendingPathComponent:fixture];
        CHECK([SpliceKit_FCPXMLKind(readExport(path), NULL) isEqual:@"project"]);
    }
    CHECK(CMTimeCompare(SpliceKit_FCPXMLTime(@"-1001/24000s"), CMTimeMake(-1001,24000)) == 0);
    for (NSString *time in @[@"", @"1", @"1.0s", @"1/0s", @"1/-2s", @"1/2147483648s",
                              @"9223372036854775808s", @"1s/2s", @"0 s"])
        CHECK(!CMTIME_IS_VALID(SpliceKit_FCPXMLTime(time)));
    for (NSString *fragment in @[@"<asset-clip/>", @"<asset-clip ref='absent'/>",
        @"<asset-clip ref='fmt'/>", @"<video ref='fmt'/>", @"<filter-video ref='a'/>",
        @"<filter-audio ref='missing'/>", @"<clip format='a'/>", @"<ref-clip ref='a'/>",
        @"<title ref='a'/>", @"<text-style ref='a'/>", @"<text-style-def id='a'/>"]) {
        NSString *bad = [NSString stringWithFormat:@"<fcpxml><resources><asset id='a'/><format id='fmt'/>"
            "</resources><project><sequence><spine>%@</spine></sequence></project></fcpxml>", fragment];
        CHECK(SpliceKit_handleFCPXMLImport(@{@"xml": bad, @"internal": @YES, @"allowFileFallback": @YES})[@"error"]);
        CHECK(!imports && !clipImports && !lastImportURL);
    }
    puts("PASS typed FCPXML references, upstream projects and exact time syntax");
}

static void checkProjectReceipts(NSDictionary *request) {
    NSUInteger before = imports, clips = clipImports;
    FFLibrary *a = [FFLibrary new], *b = [FFLibrary new];
    a.url = [NSURL fileURLWithPath:@"/A.fcpbundle"];
    b.url = [NSURL fileURLWithPath:@"/B.fcpbundle"];
    FFAnchoredSequence *event = [FFAnchoredSequence new], *otherEvent = [FFAnchoredSequence new];
    event.displayName = @"First";
    otherEvent.displayName = @"Second";
    FFAnchoredSequence *active = [FFAnchoredSequence new];
    active.event = event;
    FFXMLImportOptions *options = [FFXMLImportOptions new];
    CHECK(!SpliceKit_configureXMLDestination(options, @[], active));
    CHECK(!SpliceKit_configureXMLDestination(options, @[a, b], nil));
    CHECK(!SpliceKit_configureXMLDestination(options, @[a, b], active));
    active.library = b;
    CHECK(!SpliceKit_configureXMLDestination(options, @[a, b], active));
    active.library = nil;
    a.events = b.events = @[event];
    CHECK(!SpliceKit_configureXMLDestination(options, @[a, b], active));
    a.events = @[];
    active.library = a;
    CHECK(!SpliceKit_configureXMLDestination(options, @[a, b], active));
    active.library = nil;
    NSDictionary *target = SpliceKit_configureXMLDestination(options, @[a, b], active);
    CHECK(target[@"library"] == b && target[@"event"] == event && options.library == b);
    CHECK(options.event == event && options.target == event && [options.libraryURL isEqual:b.url]);
    active.displayName = @"Edit";
    BOOL owned = YES;
    NSArray *one = @[@{@"name": @"Edit", @"event": @""}];
    CHECK(SpliceKit_matchXMLProjects(@[active], one, target, &owned) && owned);
    active.event = otherEvent;
    CHECK(!SpliceKit_matchXMLProjects(@[active], one, target, &owned));
    active.event = event;
    active.library = a;
    CHECK(!SpliceKit_matchXMLProjects(@[active], one, target, &owned));
    CHECK(imports == before && clipImports == clips && !lastImportURL);

    id library = objc_getClass("FFLibraryDocument");
    FFAnchoredSequence *edit = [FFAnchoredSequence new], *copy = [FFAnchoredSequence new];
    edit.displayName = copy.displayName = @"Edit";
    edit.library = copy.library = library;
    FFAnchoredSequence *unexpected = [FFAnchoredSequence new];
    unexpected.displayName = @"Unexpected";
    unexpected.library = library;
    for (id receipt in @[@{@"status": @"cancelled"}, @{@"status": @"CANCELED"}, @{@"accepted": @NO},
                         @{@"status": @"accepted", @"cancelled": @YES}, @{@"success": @NO}, @[@"opaque"],
                         @[edit, unexpected], @[edit, [NSObject new]], @{@"projects": @[]},
                         @{@"projects": @[edit], @"sequences": @[unexpected]}]) {
        importReceipt = receipt;
        CHECK(SpliceKit_handleFCPXMLImport(request)[@"error"]);
        CHECK(imports == ++before && clipImports == clips && !lastImportURL);
    }
    importReceipt = @{@"accepted": @YES};
    importResults = [NSObject new];
    NSDictionary *reply = SpliceKit_handleFCPXMLImport(request);
    CHECK([reply[@"status"] isEqual:@"accepted"] && !reply[@"verifiedProjectCount"]);
    importResults = @{@"accepted": @NO};
    CHECK(SpliceKit_handleFCPXMLImport(request)[@"error"]);
    importReceipt = @[edit];
    importResults = @[copy];
    CHECK(SpliceKit_handleFCPXMLImport(request)[@"error"]);
    importReceipt = @YES;
    copy.library = nil;
    CHECK([SpliceKit_handleFCPXMLImport(request)[@"status"] isEqual:@"accepted"]);
    copy.library = b;
    CHECK(SpliceKit_handleFCPXMLImport(request)[@"error"]);
    copy.library = library;
    NSDictionary *two = @{@"internal": @YES, @"allowFileFallback": @YES,
        @"xml": @"<fcpxml><event name='First'><project name='Edit'><sequence><spine/></sequence></project></event>"
                 "<event name='Second'><project name='Edit'><sequence><spine/></sequence></project></event></fcpxml>"};
    edit.event = event;
    copy.event = otherEvent;
    event.library = library;
    otherEvent.library = library;
    for (id results in @[@[edit], @[edit, edit], @[edit, copy, unexpected], @[edit, unexpected], @[edit, @"other"]]) {
        importResults = results;
        CHECK(SpliceKit_handleFCPXMLImport(two)[@"error"]);
    }
    importResults = @[copy, edit];
    edit.persistentID = copy.persistentID = @"same";
    CHECK(SpliceKit_handleFCPXMLImport(two)[@"error"]);
    copy.persistentID = @"other";
    copy.event = event;
    CHECK(SpliceKit_handleFCPXMLImport(two)[@"error"]);
    copy.event = otherEvent;
    otherEvent.library = b;
    CHECK(SpliceKit_handleFCPXMLImport(two)[@"error"]);
    otherEvent.library = nil;
    CHECK([SpliceKit_handleFCPXMLImport(two)[@"status"] isEqual:@"accepted"]);
    otherEvent.library = library;
    reply = SpliceKit_handleFCPXMLImport(two);
    CHECK([reply[@"status"] isEqual:@"imported"] && [reply[@"verifiedProjectCount"] isEqual:@2]);
    CHECK(imports == before + 15 && clipImports == clips && !lastImportURL);
    // Final Cut Pro 13.0.1 returns the events it imported into.
    FFMediaEventProject *first = [FFMediaEventProject new], *second = [FFMediaEventProject new];
    first.displayName = @"First";
    second.displayName = @"Second";
    first.library = second.library = library;
    importResults = nil;
    importReceipt = @[first, second];
    reply = SpliceKit_handleFCPXMLImport(two);
    CHECK([reply[@"status"] isEqual:@"accepted"] && [reply[@"imported"] isEqual:@NO] && !reply[@"verifiedProjectCount"]);
    second.library = b;
    CHECK(SpliceKit_handleFCPXMLImport(two)[@"error"]);
    second.library = library;
    second.displayName = @"Elsewhere";
    CHECK(SpliceKit_handleFCPXMLImport(two)[@"error"]);
    importReceipt = @[first, edit];
    CHECK(SpliceKit_handleFCPXMLImport(two)[@"error"]);
    importReceipt = nil;
    importResults = nil;
    puts("PASS import resolves one library and confirms only the complete set of distinct owned projects");
}

@interface TestImportTimeline : TestTimeline
@property (strong) FFAnchoredSequence *event;
@end
@implementation TestImportTimeline @end

static void checkImportEvidence(NSDictionary *request) {
    FFAnchoredSequence *edit = [FFAnchoredSequence new];
    edit.displayName = @"Edit";
    edit.library = objc_getClass("FFLibraryDocument");
    NSUInteger before = imports, clips = clipImports;
    for (NSNumber *secondary in @[@NO, @YES]) {
        for (NSDictionary *evidence in @[
                @{@"status": @"accepted", @"imported": @NO, @"projects": @[edit]},
                @{@"status": @"queued"}, @{@"status": @"pending"}, @{@"pending": @YES},
                @{@"accepted": @YES, @"completed": @NO}]) {
            importReceipt = secondary.boolValue ? @[edit] : evidence;
            importResults = secondary.boolValue ? evidence : @[edit];
            NSDictionary *reply = SpliceKit_handleFCPXMLImport(request);
            CHECK([reply[@"status"] isEqual:@"accepted"] && [reply[@"importOK"] isEqual:@YES]);
            CHECK([reply[@"imported"] isEqual:@NO] && !reply[@"verifiedProjectCount"] && [reply[@"destinationToken"] length]);
            CHECK(imports == ++before && clipImports == clips && !lastImportURL);
        }
        for (NSDictionary *evidence in @[@{@"parseOK": @NO, @"projects": @[edit]},
                                         @{@"imported": @NO}, @{@"imported": @"false"}]) {
            importReceipt = secondary.boolValue ? @[edit] : evidence;
            importResults = secondary.boolValue ? evidence : @[edit];
            NSDictionary *reply = SpliceKit_handleFCPXMLImport(request);
            CHECK(reply[@"error"] && [reply[@"importOK"] isEqual:@NO] && !reply[@"verifiedProjectCount"]);
            if (evidence[@"parseOK"]) CHECK([reply[@"parseOK"] isEqual:@NO]);
            CHECK(imports == ++before && clipImports == clips && !lastImportURL);
        }
    }
    importReceipt = @[edit];
    importResults = @{@"parseOK": @NO, @"status": @"accepted", @"projects": @[edit]};
    for (NSString *method in @[@"fcpxml.import", @"fcpxml.pasteImport"]) {
        NSDictionary *response = SpliceKit_handleRequest(@{@"method": method, @"params": request});
        NSDictionary *failure = response[@"error"][@"data"];
        CHECK(!response[@"result"] && [response[@"error"][@"code"] isEqual:@(-32000)]);
        CHECK([failure[@"parseOK"] isEqual:@NO] && [failure[@"importOK"] isEqual:@NO]);
        CHECK([failure[@"imported"] isEqual:@NO] && !failure[@"verifiedProjectCount"]);
        CHECK(imports == ++before && clipImports == clips && !lastImportURL);
    }
    importReceipt = @{@"parseOK": @YES, @"status": @"completed", @"imported": @YES};
    importResults = @[edit];
    NSDictionary *first = SpliceKit_handleFCPXMLImport(request);
    CHECK([first[@"status"] isEqual:@"imported"] && [first[@"imported"] isEqual:@YES]);
    CHECK([first[@"verifiedProjectCount"] isEqual:@1] && [first[@"destinationToken"] length]);
    CHECK(imports == ++before && clipImports == clips && !lastImportURL);
    puts("PASS either host channel can veto completion and a pending import never reports a verified count");

    // Change only the library, with no selected event on either side.
    FFLibrary *otherLibrary = [FFLibrary new];
    NSDictionary *other = SpliceKit_resolveXMLDestination(@[otherLibrary], nil);
    NSMutableDictionary *next = [request mutableCopy];
    next[@"expectedDestinationToken"] = other[@"destinationToken"];
    CHECK(![other[@"destinationToken"] isEqual:first[@"destinationToken"]]);
    CHECK(SpliceKit_handleFCPXMLImport(next)[@"error"] && imports == before);

    TestTimeline *saved = timeline;
    TestImportTimeline *active = [TestImportTimeline new];
    timeline = active;
    FFAnchoredSequence *a = [FFAnchoredSequence new], *b = [FFAnchoredSequence new];
    a.library = b.library = edit.library;
    a.displayName = b.displayName = @"Identical event names";
    edit.event = active.event = a;
    NSDictionary *captureRequest = @{@"method": @"fcpxml.captureImportDestination", @"params": @{}};
    NSUInteger boards = releases, reads = generalReads;
    NSDictionary *capture = SpliceKit_handleRequest(captureRequest)[@"result"];
    CHECK([capture[@"status"] isEqual:@"ok"] && [capture[@"destinationToken"] length] && capture.count == 2);
    CHECK([capture isEqual:SpliceKit_captureImportDestination()]);
    CHECK(imports == before && clipImports == clips && generalReads == reads && releases == boards && !lastImportURL);
    next[@"expectedDestinationToken"] = capture[@"destinationToken"];
    next[@"allowFileFallback"] = @NO;
    first = SpliceKit_handleFCPXMLImport(next);
    CHECK([first[@"status"] isEqual:@"imported"] && imports == ++before);
    CHECK([first[@"destinationToken"] isEqual:capture[@"destinationToken"]]);
    FFAnchoredSequence *another = [FFAnchoredSequence new];
    another.displayName = @"Edit";
    another.library = edit.library;
    another.event = a;
    importResults = @[another];
    NSDictionary *second = SpliceKit_handleFCPXMLImport(next);
    CHECK([second[@"status"] isEqual:@"imported"] && imports == ++before);
    CHECK([second[@"destinationToken"] isEqual:first[@"destinationToken"]]);
    active.event = b;
    CHECK(SpliceKit_handleFCPXMLImport(next)[@"error"]);
    active.event = a;
    onImportTarget = ^{ active.event = b; };
    CHECK(SpliceKit_handleFCPXMLImport(next)[@"error"]);
    onImportTarget = nil;
    active.event = a;
    missingDocumentSelector = YES;
    NSDictionary *unavailable = SpliceKit_handleRequest(@{@"method": @"fcpxml.import", @"params": next})[@"error"][@"data"];
    CHECK([unavailable[@"importOK"] isEqual:@NO] && [unavailable[@"canUseFile"] isEqual:@NO]);
    missingDocumentSelector = NO;
    next[@"internal"] = @NO;
    CHECK(SpliceKit_handleFCPXMLImport(next)[@"error"]);
    next[@"internal"] = @YES;
    for (id invalid in @[@"", @42, NSNull.null]) {
        next[@"expectedDestinationToken"] = invalid;
        CHECK(SpliceKit_handleFCPXMLImport(next)[@"error"]);
    }
    next[@"expectedDestinationToken"] = first[@"destinationToken"];
    next[@"xml"] = @"<fcpxml><resources><asset id='a'/></resources><asset-clip ref='a'/></fcpxml>";
    CHECK(SpliceKit_handleFCPXMLImport(next)[@"error"]);
    CHECK(imports == before && clipImports == clips && !lastImportURL);
    CHECK([first[@"verifiedProjectCount"] isEqual:@1] && [second[@"verifiedProjectCount"] isEqual:@1]);
    puts("PASS collection receipts bind the library and event and stop a switched target before any further submission");

    importReceipt = nil;
    importResults = nil;
    next[@"requireProject"] = @0;
    CHECK(SpliceKit_handleFCPXMLImport(next)[@"error"] && clipImports == clips);
    next[@"requireProject"] = @NO;
    active.event = b;
    CHECK(SpliceKit_handleFCPXMLImport(next)[@"error"] && clipImports == clips);
    active.event = a;
    NSDictionary *browser = SpliceKit_handleFCPXMLImport(next);
    CHECK([browser[@"status"] isEqual:@"accepted"] && [browser[@"importKind"] isEqual:@"clips"]);
    CHECK([browser[@"destinationToken"] isEqual:capture[@"destinationToken"]] && clipImports == ++clips);
    CHECK(imports == before && !lastImportURL);
    puts("PASS read-only capture binds document one and permits browser XML only with explicit project opt-out");

    // The raw import and pasteboard routes must agree for one captured target.
    for (NSString *method in @[@"fcpxml.import", @"fcpxml.pasteImport"]) {
        for (NSString *kind in @[@"project", @"clips"]) {
            BOOL project = [kind isEqual:@"project"];
            NSMutableDictionary *bound = [@{@"internal": @YES, @"allowFileFallback": @NO,
                @"expectedDestinationToken": capture[@"destinationToken"],
                @"xml": project ? request[@"xml"] : next[@"xml"]} mutableCopy];
            for (NSDictionary *option in @[@{}, @{@"requireProject": @YES}, @{@"requireProject": @NO}]) {
                [bound addEntriesFromDictionary:option];
                NSDictionary *reply = SpliceKit_handleRequest(@{@"method": method, @"params": bound});
                if (project || [option[@"requireProject"] isEqual:@NO]) {
                    NSDictionary *result = reply[@"result"];
                    CHECK([result[@"importOK"] isEqual:@YES] && [result[@"status"] isEqual:@"accepted"]);
                    CHECK([result[@"imported"] isEqual:@NO] && [result[@"importKind"] isEqual:kind]);
                    CHECK([result[@"destinationToken"] isEqual:capture[@"destinationToken"]]);
                    if (project) before++;
                    else clips++;
                } else {
                    CHECK(!reply[@"result"] && [reply[@"error"][@"data"][@"importOK"] isEqual:@NO]);
                }
                CHECK(imports == before && clipImports == clips && !lastImportURL);
            }
            NSUInteger privateBoards = releases;
            for (id invalid in @[@0, @1, @"false", NSNull.null]) {
                bound[@"requireProject"] = invalid;
                NSDictionary *reply = SpliceKit_handleRequest(@{@"method": method, @"params": bound});
                CHECK(!reply[@"result"] && [reply[@"error"][@"data"][@"importOK"] isEqual:@NO]);
                CHECK([reply[@"error"][@"message"] containsString:@"requireProject"]);
                CHECK(imports == before && clipImports == clips && releases == privateBoards && !lastImportURL);
            }
        }
    }
    CHECK(SpliceKit_handlePasteboardImportXML(@{@"requireProject": NSNull.null})[@"error"] && generalReads == reads);
    puts("PASS bound import and pasteboard agree on omitted, true and false project flags and refuse malformed flags before dispatch");

    NSString *folder = testExportFolder();
    NSString *input = [folder stringByAppendingPathComponent:@"Edit.otio"];
    CHECK([@"{}" writeToFile:input atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    __block NSUInteger conversions = 0;
    __block BOOL switched = YES, cancel = NO;
    NSString *(^adapter)(NSString *, NSString *, NSString **) = ^NSString *(NSString *source, NSString *stage, NSString **xml) {
        conversions++;
        if (switched) active.event = b;
        *xml = projectXML;
        return cancel ? @"Conversion cancelled" : nil;
    };
    NSDictionary *menuCapture = SpliceKit_captureTimelineImport(input);
    CHECK([menuCapture isEqual:capture]);
    CHECK(SpliceKit_importTimelineFile(input, menuCapture, adapter)[@"error"]);
    CHECK(conversions == 1 && imports == before && clipImports == clips && !lastImportURL);
    switched = NO;
    active.event = a;
    cancel = YES;
    CHECK(SpliceKit_importTimelineFile(input, menuCapture, adapter)[@"error"]);
    CHECK(conversions == 2 && imports == before && !lastImportURL);
    cancel = NO;
    NSDictionary *pending = SpliceKit_importTimelineFile(input, menuCapture, adapter);
    CHECK([pending[@"status"] isEqual:@"accepted"] && [pending[@"imported"] isEqual:@NO]);
    CHECK([pending[@"destinationToken"] isEqual:capture[@"destinationToken"]] && !pending[@"verifiedProjectCount"]);
    CHECK(imports == ++before && conversions == 3);
    active.event = b;
    next[@"xml"] = request[@"xml"];
    CHECK(SpliceKit_handleFCPXMLImport(next)[@"error"] && imports == before);
    CHECK([pending[@"status"] isEqual:@"accepted"] && !pending[@"verifiedProjectCount"]);
    b.library = otherLibrary;
    CHECK(SpliceKit_handleRequest(captureRequest)[@"error"]);
    CHECK(SpliceKit_importTimelineFile(input, SpliceKit_captureTimelineImport(input), adapter)[@"error"]);
    CHECK(SpliceKit_importTimelineFile(input, nil, adapter)[@"error"]);
    active.event = a;
    timeoutMain = YES;
    NSDictionary *timeout = SpliceKit_captureTimelineImport(input);
    timeoutMain = NO;
    CHECK(timeout[@"error"] && deferredMain);
    deferredMain();
    deferredMain = nil;
    CHECK(SpliceKit_importTimelineFile(input, timeout, adapter)[@"error"] && conversions == 3);
    importReceipt = @{@"cancelled": @YES};
    CHECK(SpliceKit_importTimelineFile(input, menuCapture, adapter)[@"error"]);
    CHECK(imports == ++before && conversions == 4 && clipImports == clips && !lastImportURL);
    CHECK([NSFileManager.defaultManager removeItemAtPath:folder error:nil]);
    timeline = saved;
    importReceipt = nil;
    puts("PASS menu binds before conversion, rejects a switch, absence or cancellation and never replays a pending import");
}

static void checkImports(void) {
    checkRangeEnds();
    timeline = [TestTimeline new];
    checkXMLReferences();
    checkXMLExports();
    checkMusicExports();
    NSDictionary *input = @{@"xml": @"<fcpxml><resources><asset id='a'/></resources><library><event>"
        "<asset-clip ref='a'/><project name='Edit'><sequence><spine>"
        "<asset-clip ref='a' name='Other'><adjust-volume amount='-6dB'/><adjust-blend amount='0.4'/></asset-clip>"
        "</spine></sequence></project></event></library></fcpxml>"};
    NSDictionary *internal = @{@"xml": input[@"xml"], @"internal": @YES, @"allowFileFallback": @YES};
    acceptImport = YES;
    NSDictionary *result = SpliceKit_handlePasteboardImportXML(input);
    CHECK([result[@"importOK"] boolValue] && imports == 1);
    CHECK([result[@"status"] isEqual:@"accepted"] && [result[@"importKind"] isEqual:@"project"]);
    CHECK(timeline.selections == 0);
    CHECK(generalReads == 0 && releases == 1);
    puts("PASS import preserves unrelated timeline and clipboard");
    acceptImport = NO;
    CHECK(SpliceKit_handleFCPXMLImport(internal)[@"error"]);
    CHECK(imports == 2 && releases == 2 && generalReads == 0);
    acceptImport = YES;
    importPartially = YES;
    CHECK(SpliceKit_handleFCPXMLImport(internal)[@"error"] && imports == 3);
    importPartially = NO;
    importReceipt = @NO;
    CHECK(SpliceKit_handleFCPXMLImport(internal)[@"error"] && imports == 4);
    importReceipt = nil;
    importResults = @{@"clips": @[@"browser"]};
    CHECK(SpliceKit_handleFCPXMLImport(internal)[@"error"] && imports == 5);
    FFAnchoredSequence *project = [FFAnchoredSequence new];
    project.library = objc_getClass("FFLibraryDocument");
    project.displayName = @"Different";
    importResults = @[project];
    CHECK(SpliceKit_handleFCPXMLImport(internal)[@"error"] && imports == 6);
    project.displayName = @"Edit";
    result = SpliceKit_handleFCPXMLImport(internal);
    CHECK([result[@"status"] isEqual:@"imported"] && [result[@"verifiedProjectCount"] isEqual:@1] && imports == 7);
    importResults = nil;
    missingDocumentSelector = YES;
    CHECK(SpliceKit_handlePasteboardImportXML(input)[@"error"]);
    missingDocumentSelector = NO;
    for (NSString *bad in @[@"<fcpxml>", @"<fcpxml><project/><asset-clip/></fcpxml>", @"<fcpxml/>"])
        CHECK(SpliceKit_handleFCPXMLImport(@{@"xml": bad, @"internal": @YES, @"allowFileFallback": @YES})[@"error"]);
    CHECK(!clipImports && !lastImportURL && imports == 7 && releases == 8);
    NSString *clips = @"<fcpxml><resources><media id='m'><sequence><spine/></sequence></media><asset id='a'/></resources>"
                       "<event><asset-clip ref='a'/></event></fcpxml>";
    result = SpliceKit_handlePasteboardImportXML(@{@"xml": clips});
    CHECK([result[@"importKind"] isEqual:@"clips"] && [result[@"importOK"] boolValue]);
    CHECK([result[@"status"] isEqual:@"accepted"] && clipImports == 1 && imports == 7);
    [[TestPasteboard generalPasteboard] setData:[clips dataUsingEncoding:NSUTF8StringEncoding] forType:@"fixture.xml"];
    CHECK([SpliceKit_handlePasteboardImportXML(@{})[@"importKind"] isEqual:@"clips"] && clipImports == 2);
    TestBooleanImporter *booleanTask = [TestBooleanImporter new];
    NSDictionary *destination = SpliceKit_resolveXMLDestination(@[objc_getClass("FFLibraryDocument")], timeline);
    CHECK(SpliceKit_performXMLImport(booleanTask, @{}, @"project", @[], destination)[@"error"]);
    CHECK(booleanTask.projects == 1 && !booleanTask.clips);
    booleanTask.accept = YES;
    CHECK([SpliceKit_performXMLImport(booleanTask, @{}, @"project", @[], destination)[@"status"] isEqual:@"accepted"]);
    CHECK(booleanTask.projects == 2 && !booleanTask.clips);
    timeoutMain = YES;
    CHECK(SpliceKit_handleFCPXMLImport(internal)[@"error"] && !lastImportURL);
    timeoutMain = NO;
    deferredMain = nil;
    CHECK(imports == 7 && clipImports == 2);
    importReceipt = @[];
    CHECK(SpliceKit_handleFCPXMLImport(internal)[@"error"] && imports == 8 && clipImports == 2 && !lastImportURL);
    importReceipt = nil;
    puts("PASS only the requested importer runs and project confirmation requires the expected sequence");

    checkProjectReceipts(internal);
    checkImportEvidence(internal);
    checkNativeOTIO();

    // The app may not have consumed the first URL by the next request.
    NSDictionary *second = @{@"xml":clips};
    missingDocumentSelector = YES;
    CHECK([SpliceKit_handleFCPXMLImport(internal)[@"status"] isEqual:@"accepted"]);
    missingDocumentSelector = NO;
    NSURL *firstURL = lastImportURL;
    CHECK([SpliceKit_handleFCPXMLImport(second)[@"status"] isEqual:@"accepted"]);
    CHECK(firstURL && lastImportURL && ![firstURL isEqual:lastImportURL]);
    CHECK([[NSString stringWithContentsOfURL:firstURL encoding:NSUTF8StringEncoding error:nil] isEqual:input[@"xml"]]);
    CHECK([[NSString stringWithContentsOfURL:lastImportURL encoding:NSUTF8StringEncoding error:nil] isEqual:second[@"xml"]]);
    [NSFileManager.defaultManager removeItemAtURL:firstURL error:nil];
    [NSFileManager.defaultManager removeItemAtURL:lastImportURL error:nil];
    rejectFile = YES;
    lastImportURL = nil;
    CHECK(SpliceKit_handleFCPXMLImport(input)[@"error"]);
    CHECK(lastImportURL && ![NSFileManager.defaultManager fileExistsAtPath:lastImportURL.path]);
    puts("PASS outstanding FCPXML imports keep separate contents and rejected handoffs clean up");
}

@interface TestMenuApp : NSObject
@property BOOL valid, handled;
@property NSUInteger sends;
@end
@implementation TestMenuApp
- (id)targetForAction:(SEL)selector to:(id)target from:(id)sender { return target; }
- (BOOL)validateMenuItem:(NSMenuItem *)item { return self.valid; }
- (BOOL)sendAction:(SEL)selector to:(id)target from:(id)sender {
    self.sends++;
    return self.handled;
}
@end

static void checkMenuDispatch(void) {
    TestMenuApp *app = [TestMenuApp new];
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:@"Exporter …" action:@selector(export:) keyEquivalent:@""];
    CHECK(SpliceKit_handleMenuExecute(@{@"menuPath": NSNull.null})[@"error"]);
    CHECK(![SpliceKit_performMenuItem((id)app, item, YES)[@"would_fire"] boolValue]);
    item.target = app;
    CHECK(SpliceKit_performMenuItem((id)app, item, NO)[@"error"] && !app.sends);
    app.valid = YES;
    NSDictionary *preview = SpliceKit_performMenuItem((id)app, item, YES);
    CHECK([preview[@"would_fire"] boolValue] && [preview[@"likely_modal"] boolValue] && !app.sends);
    CHECK(SpliceKit_performMenuItem((id)app, item, NO)[@"error"] && app.sends == 1);
    app.handled = YES;
    CHECK([SpliceKit_performMenuItem((id)app, item, NO)[@"status"] isEqual:@"ok"] && app.sends == 2);
    item.enabled = NO;
    CHECK(SpliceKit_performMenuItem((id)app, item, NO)[@"error"] && app.sends == 2);
    puts("PASS menu validation, dry run and actual dispatch result");
}

static void checkFraming(void) {
    NSString *xml = [@"<fcpxml>" stringByPaddingToLength:100000 withString:@"é" startingAtIndex:0];
    NSMutableData *lines = [[NSJSONSerialization dataWithJSONObject:
        @{@"method": @"fcpxml.import", @"id": @1, @"params": @{@"xml": xml}} options:0 error:nil] mutableCopy];
    [lines appendData:[@"\n[]\n{\n{\"id\":2}\n" dataUsingEncoding:NSUTF8StringEncoding]];
    FILE *stream = fmemopen(lines.mutableBytes, lines.length, "r");
    CHECK(stream);
    NSDictionary *error = nil;
    NSDictionary *request = SpliceKit_readRequest(stream, &error);
    CHECK(!error && [request[@"params"][@"xml"] isEqual:xml]);
    CHECK(!SpliceKit_readRequest(stream, &error) && [error[@"code"] isEqual:@(-32600)]);
    CHECK(!SpliceKit_readRequest(stream, &error) && [error[@"code"] isEqual:@(-32700)]);
    error = nil;
    CHECK([SpliceKit_readRequest(stream, &error)[@"id"] isEqual:@2]);
    CHECK(!SpliceKit_readRequest(stream, &error) && !error);
    fclose(stream);
    puts("PASS large XML frame and recovery at the next request");
    for (id invalid in @[@(NAN), [NSObject new]]) {
        NSData *json = SpliceKit_encodeResponse(@{@"id": @123, @"result": invalid});
        NSDictionary *response = [NSJSONSerialization JSONObjectWithData:json options:0 error:nil];
        CHECK([response[@"id"] isEqual:@123] && [response[@"error"][@"code"] isEqual:@(-32603)]);
    }
    puts("PASS invalid host values return a correlated error");
}

#import "../Sources/SpliceKitTimelineEdits.m"
#import "timeline_edits.h"
#import "timeline_actions.h"
#import "timeline_share.h"
#import "timeline_transcript.h"

#include "native_gain.h"

static void checkGain(void) {
    timeline = [GainTimeline new];
    TestClip *a = [TestClip new];
    GainClip *b = [GainClip new];
    a.start = 3600;
    b.start = 3603;
    b.points = [NSMutableDictionary dictionary];
    timeline.clips = @[a, b];
    timeline.selectedItems = @[b];
    NSString *handle = SpliceKit_storeHandle(b);
    acceptImport = YES;
    for (NSString *attribute in @[@"amount='0dB'", @"amount='-15dB'", @"amount='+6dB'",
                                  @"amount='-infdB'", @"amount='invalid'", @""]) {
        NSString *xml = [NSString stringWithFormat:@"<fcpxml><resources><asset id='a'/></resources>"
            "<project><sequence><spine><asset-clip ref='a' name='Other'>"
            "<adjust-volume %@/></asset-clip></spine></sequence></project></fcpxml>", attribute];
        CHECK([SpliceKit_handlePasteboardImportXML(@{@"xml": xml})[@"importOK"] boolValue]);
        CHECK([importedXML isEqual:xml] && !timeline.selections && !b.staticWrites && !b.points.count);
    }
    puts("PASS XML passes dB through once and never adjusts an unrelated clip");
    timeline.playhead = (SpliceKit_CMTime){3604, 1, 1, 0};
    NSDictionary *snapshot = SpliceKit_handleMixerGetState(@{});
    NSDictionary *strip = snapshot[@"faders"][0];
    CHECK([snapshot[@"sessionID"] length] && [snapshot[@"sequenceHandle"] length]);
    CHECK(snapshot[@"isPlaying"] == (__bridge id)kCFBooleanFalse);
    CHECK([strip[@"volumeChannelHandle"] isEqual:handle] && [strip[@"roleUIDs"] isKindOfClass:NSArray.class]);
    CHECK(strip[@"playing"] == (__bridge id)kCFBooleanTrue && strip[@"volumeAvailable"] == (__bridge id)kCFBooleanTrue);
    for (NSString *key in @[@"soloed", @"soloMuted", @"muted", @"muteMixed"]) {
        CHECK(strip[key] == (__bridge id)kCFBooleanFalse);
    }
    for (NSArray *pair in @[@[@0, @1], @[@(-15), @0.177827941], @[@6, @1.995262315], @[@(-144), @0]]) {
        NSDictionary *mix = SpliceKit_handleMixerSetVolume(@{@"handle":handle, @"volumeDB":pair[0]});
        CHECK([mix[@"ok"] boolValue] && fabs(b.gain - [pair[1] doubleValue]) < 1e-8);
        CHECK(fabs([mix[@"volumeDB"] doubleValue] - MAX(-96, [pair[0] doubleValue])) < 1e-8);
        CHECK([SpliceKit_handleInspectorSet(@{@"property":@"volume", @"value":pair[1]})[@"status"] isEqual:@"ok"]);
        NSDictionary *read = SpliceKit_handleInspectorGet(@{@"property":@"audio"});
        CHECK([read[@"properties"][@"audio"][@"volume"] isEqual:pair[1]]);
    }
    CHECK(!SpliceKit_handleInspectorSet(@{@"property":@"volume", @"value":@0.5, @"atPlayhead":@NO})[@"error"]);
    CHECK(b.staticWrites == 9 && b.gain == 0.5 && !b.points.count);
    puts("PASS mixer dB conversion and default linear inspector round trips");
    CHECK(SpliceKit_handleInspectorSet(@{@"property":@"volume"})[@"error"]);
    for (id bad in @[NSNull.null, @NO, @(-1), @(NAN), @(INFINITY), @"0.1dB", @""]) {
        CHECK(SpliceKit_handleInspectorSet(@{@"property":@"volume", @"value":bad})[@"error"]);
    }
    CHECK(SpliceKit_handleInspectorSet(@{@"property":@"volume", @"value":@1, @"atPlayhead":@1})[@"error"]);
    CHECK(SpliceKit_handleInspectorSet(@{@"property":@"opacity", @"value":@1, @"atPlayhead":@YES})[@"error"]);
    CHECK(SpliceKit_handleInspectorSet(@{@"property":@"volume", @"value":@1, @"expectedPlayheadSeconds":@3603})[@"error"]);
    CHECK(b.staticWrites == 9 && !b.points.count);
    puts("PASS invalid gain and ambiguous timed requests fail before writing");
    NSDictionary *version = SpliceKit_handleRequest(@{@"method":@"system.version"});
    // This combined fixture links the real conversion and import paths. An
    // absent feature marker must fail even if the server's gate defaults to NO.
    for (NSString *name in @[@"volumeAtPlayhead", @"volumeKeyframeVerified", @"volumeCurveVerified",
                             @"otioTimelineConversionV2", @"fcpxmlImportAcknowledgement", @"fcpxmlProjectReceiptVerified",
                             @"fcpxmlImportDestinationVerified", @"fcpxmlImportDestinationCapture",
                             @"flexMusicSafePublication", @"flexMusicVerifiedDuration",
                             @"fcpxmlVerifiedPublication", @"fcpxmlStructureVerified", @"fileRevisionVerified", @"fileExchangeVerified",
                             @"otioTimelineConversionV3", @"otioTimelineConversionV4"]) {
        CHECK(version[@"result"][@"capabilities"][name] == (__bridge id)kCFBooleanTrue);
    }
    timeline.playhead = (SpliceKit_CMTime){3603, 1, 1, 0};
    NSDictionary *selection = SpliceKit_handleSelectClipAtPlayheadLane(@{@"lane":@0});
    CHECK([selection[@"handle"] isEqual:handle] && [selection[@"startTime"][@"seconds"] isEqual:@3603] &&
          [selection[@"endTime"][@"seconds"] isEqual:@3606]);
    NSDictionary *cut = SpliceKit_handleMixerGetState(@{})[@"faders"][0];
    CHECK(cut[@"playing"] == (__bridge id)kCFBooleanTrue && [cut[@"clipHandle"] isEqual:selection[@"handle"]] &&
          [cut[@"volumeChannelHandle"] isEqual:handle]);
    NSDictionary *point = @{@"property":@"volume", @"value":@0.25, @"atPlayhead":@YES, @"clipHandle":handle};
    NSMutableDictionary *guarded = [point mutableCopy];
    for (id otherTime in @[@3604, @YES, @"3603", @(NAN), @(-1)]) {
        guarded[@"expectedPlayheadSeconds"] = otherTime;
        CHECK(SpliceKit_handleInspectorSet(guarded)[@"error"] && !b.points.count && !b.operationDepth);
    }
    guarded[@"expectedPlayheadSeconds"] = @3603;
    NSDictionary *write = SpliceKit_handleRequest(@{@"method":@"inspector.set", @"params":guarded})[@"result"];
    CHECK([write[@"status"] isEqual:@"ok"] && [write[@"property"] isEqual:@"volume"] &&
          [write[@"value"] isEqual:@0.25] && [write[@"clipHandle"] isEqual:handle]);
    CHECK(write[@"atPlayhead"] == (__bridge id)kCFBooleanTrue && write[@"keyframeVerified"] == (__bridge id)kCFBooleanTrue);
    CHECK(write[@"volumeCurveVerified"] == (__bridge id)kCFBooleanTrue);
    CHECK([write[@"localTime"] isEqual:@{@"value":@5, @"timescale":@1, @"seconds":@5}]);
    CHECK([write[@"playheadTime"] isEqual:@{@"value":@3603, @"timescale":@1, @"seconds":@3603}]);
    timeline.playhead = (SpliceKit_CMTime){3604, 1, 1, 0};
    CHECK(!SpliceKit_handleInspectorSet(@{@"property":@"volume", @"value":@1, @"atPlayhead":@YES})[@"error"]);
    CHECK([b.points isEqual:@{@5:@0.25, @6:@1}]);
    puts("PASS capability, lane boundary and multiple clip-local automation points");
    timeline.playhead = (SpliceKit_CMTime){3606, 1, 1, 0};
    CHECK(SpliceKit_handleInspectorSet(point)[@"error"]);
    timeline.playhead = (SpliceKit_CMTime){3605, 1, 1, 0};
    for (NSArray *bad in @[@[], @[a,b], @[a]]) {
        timeline.selectedItems = bad;
        CHECK(SpliceKit_handleInspectorSet(point)[@"error"]);
    }
    timeline.selectedItems = @[b];
    b.invalidTime = YES;
    CHECK(SpliceKit_handleInspectorSet(point)[@"error"]);
    b.invalidTime = NO;
    b.refuseWrite = YES;
    CHECK(SpliceKit_handleInspectorSet(point)[@"error"]);
    b.refuseWrite = NO;
    b.ignoreWrite = YES;
    CHECK(SpliceKit_handleInspectorSet(point)[@"error"]);
    b.points[@7] = @0.250005;
    CHECK(SpliceKit_handleInspectorSet(point)[@"error"]);
    [b.points removeObjectForKey:@7];
    CHECK(!a.staticWrites && b.staticWrites == 9 && b.gain == 0.5 && b.points.count == 2);
    puts("PASS failed write, invalid selection and time never fall back to global gain");
    b.ignoreWrite = NO;
    b.refuseBegin = YES;
    CHECK(SpliceKit_handleInspectorSet(point)[@"error"] && b.points.count == 2);
    b.refuseBegin = NO;
    b.refuseRead = YES;
    CHECK(SpliceKit_handleInspectorSet(point)[@"error"] && b.points.count == 2);
    b.refuseRead = NO;
    CHECK(!b.operationDepth);
    puts("PASS timed automation stops and balances operations on host failures");

    for (id invalid in @[NSNull.null, @"loud", @(NAN), @NO, @""]) {
        NSDictionary *bad = @{@"handle":handle, @"volumeDB":invalid};
        CHECK(SpliceKit_handleMixerSetVolume(bad)[@"error"]);
        CHECK(SpliceKit_handleMixerSetVolume(@{@"handle":handle, @"volumeLinear":invalid})[@"error"]);
        NSArray *batch = @[@{@"handle":handle, @"volumeLinear":@1}, bad];
        CHECK(SpliceKit_handleMixerSetAllVolumes(@{@"volumes":batch})[@"error"]);
        CHECK(b.staticWrites == 9 && b.points.count == 2);
    }
    CHECK(SpliceKit_handleMixerSetVolume(@{@"handle":handle})[@"error"]);
    CHECK(SpliceKit_handleMixerSetVolume(@{@"handle":handle, @"volumeLinear":@(-15)})[@"error"]);
    CHECK(b.staticWrites == 9 && b.points.count == 2);
    puts("PASS invalid single and batch gain never clear automation");
    checkGainKeys(b, point);
    checkGainPreservation();
    checkInspectorOperationGuard();
    checkDuckingGuards();
    checkMixerSkim();
    // This stand-in's constant setter leaves existing keys in place. Exercise
    // the dispatcher's recovery details whether the saved curve restores or not.
    for (NSNumber *reject in @[@NO, @YES]) {
        GainClip *keyed = gainClip(@"Dialogue");
        NSDictionary *before = keyed.channelState;
        keyed.rejectRestore = reject.boolValue;
        GainTimeline *project = gainProject(@[keyed]);
        project.selectedItems = @[keyed];
        NSDictionary *request = @{@"method":@"inspector.set", @"params":@{@"property":@"volume", @"value":@0.25}};
        NSMutableDictionary *response = [SpliceKit_handleRequest(request) mutableCopy];
        response[@"jsonrpc"] = @"2.0";
        response[@"id"] = @1;
        NSData *json = SpliceKit_encodeResponse(response);
        NSDictionary *reply = [NSJSONSerialization JSONObjectWithData:json options:0 error:nil];
        NSDictionary *error = reply[@"error"];
        CHECK(!reply[@"result"] && [error[@"message"] length] && [error[@"data"][@"error"] isEqual:error[@"message"]]);
        CHECK([error[@"code"] isEqual:@(-32000)] && error[@"data"][@"partial"] == reject);
        CHECK(keyed.begins == 1 && keyed.ends == 1 && !keyed.operationDepth);
        CHECK(reject.boolValue ? !keyed.points.count : [keyed.channelState isEqual:before]);
    }
    checkMixerGain();
    checkMixerSessions();
    checkPanelGain();
}

static void checkRegistries(void) {
    SpliceKitMethodHandler handler = ^NSDictionary *(NSDictionary *params) { return params; };
    SpliceKit_registerPluginMethod(@"test", handler, @{@"description": @"old"});
    SpliceKit_registerPluginMethod(@"test", handler, nil);
    CHECK(!SpliceKit_getPluginMetadataSnapshot()[@"test"]);
    SpliceKit_unregisterPluginMethod(@"test");
    NSDictionary *snapshot = SpliceKit_handlePluginList(@{});
    SpliceKit_registerPluginManifest(@"fixture", @{@"version": @"1"});
    CHECK(!snapshot[@"plugins"][@"fixture"]);
    puts("PASS plug-in metadata replacement and immutable list snapshots");

    SpliceKit_releaseAllHandles();
    dispatch_apply(100, DISPATCH_APPLY_AUTO, ^(size_t index) {
        @autoreleasepool {
            NSObject *obj = [NSObject new];
            NSString *key = SpliceKit_storeHandle(obj);
            CHECK([key isEqual:SpliceKit_storeHandle(obj)] && SpliceKit_resolveHandle(key) == obj);
            SpliceKit_registerPluginMethod(key, handler, @{@"test": @YES});
            NSDictionary *list = SpliceKit_handlePluginListMethods(@{});
            CHECK([list[@"methods"] count] == [list[@"count"] unsignedIntegerValue]);
            SpliceKit_unregisterPluginMethod(key);
            SpliceKit_releaseHandle(key);
        }
    });
    CHECK([SpliceKit_listHandles()[@"count"] isEqual:@0]);
    CHECK([SpliceKit_handlePluginListMethods(@{})[@"count"] isEqual:@0]);
    puts("PASS concurrent handle and plug-in registry churn");
}

@interface FixtureProjectRecord : NSObject
@property (copy) NSString *displayName;
@property (strong) id parentItem, sequence;
@property BOOL isInTrash;
@end
@implementation FixtureProjectRecord @end
@interface FixtureProjectLibrary : NSObject
@property (copy) NSArray *allSequenceRecords;
@property (copy) NSSet *_deepLoadedSequences;
@end
@implementation FixtureProjectLibrary @end

static _Atomic int instancePings, classPings;
@interface FixtureSelectors : NSObject @end
@implementation FixtureSelectors
- (void)plain {}
- (void)sender:(id)sender {}
- (void)sender:(id)sender error:(NSError **)error {}
- (void)flag:(BOOL)flag {}
- (void)sender:(id)sender flag:(BOOL)flag {}
- (void)sender:(id)sender with:(id)other and:(id)third {}
- (NSRange)range { return NSMakeRange(0, 0); }
- (id)value { return self; }
- (void)ping { atomic_fetch_add(&instancePings, 1); }
+ (void)ping { atomic_fetch_add(&classPings, 1); }
@end

static void checkCallSafety(void) {
    FixtureSelectors *target = [FixtureSelectors new];
    for (NSString *name in @[@"plain", @"sender:", @"sender:error:", @"value"])
        CHECK(!SpliceKit_unsafeRawSelectorReason(target, NSSelectorFromString(name)));
    for (NSString *name in @[@"flag:", @"sender:flag:", @"sender:with:and:", @"range", @"dealloc", @"release"])
        CHECK(SpliceKit_unsafeRawSelectorReason(target, NSSelectorFromString(name)));
    CHECK(SpliceKit_typedSelectorReason(@"a:b:") && !SpliceKit_typedSelectorReason(@"selectAll:"));
    NSString *made = [@"SpliceKit Caption Import " stringByAppendingString:NSUUID.UUID.UUIDString];
    CHECK(SpliceKit_isTemporaryCaptionProject(@{@"name": made, @"event": @"SpliceKit Captions"}));
    CHECK(SpliceKit_isTemporaryCaptionProject(@{@"name": @"SK Structure 9304", @"event": @"SpliceKit Structure"}));
    CHECK(!SpliceKit_isTemporaryCaptionProject(@{@"name": made, @"event": @"My Event"}));
    CHECK(!SpliceKit_isTemporaryCaptionProject(@{@"name": @"SpliceKit Caption Import Final", @"event": @"SpliceKit Captions"}));
    for (NSString *name in @[@"plain", @"sender:"])
        CHECK(SpliceKit_canHookSignature(method_getTypeEncoding(class_getInstanceMethod(target.class, NSSelectorFromString(name)))));
    for (NSString *name in @[@"flag:", @"sender:flag:", @"value", @"range"])
        CHECK(!SpliceKit_canHookSignature(method_getTypeEncoding(class_getInstanceMethod(target.class, NSSelectorFromString(name)))));
    puts("PASS methods with typed arguments or results are never called or hooked blindly");

    CHECK([SpliceKit_playbackActions()[@"stop"] isEqual:@"stopPlaying:"]);
    for (NSString *name in @[@"stop:", @"terminate:", @"hide:"])
        CHECK(SpliceKit_actionControlsApp(NSSelectorFromString(name), NSApplication.sharedApplication));
    CHECK(!SpliceKit_actionControlsApp(@selector(stop:), target));
    for (NSDictionary *map in @[SpliceKit_timelineActions(), SpliceKit_playbackActions()])
        for (NSString *selector in map.allValues)
            CHECK(!SpliceKit_actionControlsApp(NSSelectorFromString(selector), NSApplication.sharedApplication));
    puts("PASS no timeline or playback action can stop or quit Final Cut");

    CHECK(SpliceKit_isIndex(@0) && SpliceKit_isIndex(@3));
    for (id bad in @[@"last", @"0", @1.5, @YES, NSNull.null]) CHECK(!SpliceKit_isIndex(bad));
    puts("PASS a clip index must be a whole number");

    NSMutableDictionary *hook = [@{@"action": @"add", @"className": @"FixtureSelectors", @"selector": @"ping", @"classMethod": @YES} mutableCopy];
    CHECK([SpliceKit_handleDebugTraceMethod(hook)[@"status"] isEqual:@"ok"]);
    [FixtureSelectors ping];
    [target ping];
    CHECK(classPings == 1 && instancePings == 1);
    NSUInteger logged = [SpliceKit_handleDebugTraceMethod(@{@"action": @"getLog"})[@"count"] unsignedIntegerValue];
    hook[@"action"] = @"remove";
    CHECK(logged == 1 && [SpliceKit_handleDebugTraceMethod(hook)[@"status"] isEqual:@"ok"]);
    [FixtureSelectors ping];
    CHECK([SpliceKit_handleDebugTraceMethod(@{@"action": @"getLog"})[@"count"] isEqual:@1]);
    puts("PASS a class method is traced and restored without touching the instance method");

    hook[@"action"] = @"add";
    hook[@"classMethod"] = @NO;
    instancePings = 0;
    CHECK([SpliceKit_handleDebugBreakpoint(hook)[@"status"] isEqual:@"ok"]);
    dispatch_group_t callers = dispatch_group_create();
    for (int i = 0; i < 4; i++)
        dispatch_group_async(callers, dispatch_get_global_queue(0, 0), ^{ [target ping]; });
    for (int i = 0; i < 500 && instancePings < 3; i++) usleep(10000);
    CHECK(instancePings == 3 && [SpliceKit_handleDebugBreakpoint(@{@"action": @"continue"})[@"status"] isEqual:@"ok"]);
    CHECK(!dispatch_group_wait(callers, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) && instancePings == 4);
    CHECK(SpliceKit_handleDebugBreakpoint(@{@"action": @"continue"})[@"error"]);
    CHECK([SpliceKit_handleDebugBreakpoint(@{@"action": @"removeAll"})[@"count"] isEqual:@1]);
    puts("PASS threads that reach a breakpoint together cannot be stranded");

    // A value JSON cannot hold must not throw out of the thread that posted it.
    sConnectedClients = sConnectedClients ?: [NSMutableArray array];
    sClientQueue = sClientQueue ?: dispatch_queue_create("fixture.clients", DISPATCH_QUEUE_SERIAL);
    SpliceKit_broadcastEvent(@{@"type": @"fixture", @"value": @(NAN)});
    SpliceKit_broadcastEvent(@{@"type": @"fixture", @"value": [NSObject new]});
    sConnectedClients = nil;
    sClientQueue = nil;
    puts("PASS events with unrepresentable values do not throw");

    FixtureProjectRecord *event = [FixtureProjectRecord new], *cut = [FixtureProjectRecord new], *binned = [FixtureProjectRecord new];
    event.displayName = @"Interviews"; cut.displayName = @"Cut"; cut.parentItem = event; cut.sequence = @"sequence";
    binned.displayName = @"Old"; binned.isInTrash = YES;
    FixtureProjectLibrary *library = [FixtureProjectLibrary new];
    library.allSequenceRecords = @[cut, binned];
    library._deepLoadedSequences = [NSSet set];
    NSArray *projects = SpliceKit_projectsInLibrary(library);
    CHECK(projects.count == 1 && [projects[0][@"name"] isEqual:@"Cut"] && [projects[0][@"event"] isEqual:@"Interviews"]);
    CHECK([SpliceKit_sequenceForProject(projects[0]) isEqual:@"sequence"]);
    puts("PASS projects Final Cut has not loaded yet can be found");

    // "Cut 2" is in the first library, "Cut" in the second.
    FixtureProjectRecord *second = [FixtureProjectRecord new];
    second.displayName = @"Cut 2"; second.sequence = @"sequence 2";
    FixtureProjectLibrary *first = [FixtureProjectLibrary new];
    first.allSequenceRecords = @[second];
    Method openLibraries = class_getClassMethod(objc_getClass("FFLibraryDocument"), NSSelectorFromString(@"copyActiveLibraries"));
    IMP usual = method_setImplementation(openLibraries, imp_implementationWithBlock(^id(id self) { return @[first, library]; }));
    CHECK([SpliceKit_findSequenceNamedInActiveLibraries(@"Cut") isEqual:@"sequence"]);
    CHECK([SpliceKit_findSequenceNamedInActiveLibraries(@"cut") isEqual:@"sequence"]);
    CHECK([SpliceKit_findSequenceNamedInActiveLibraries(@"ut 2") isEqual:@"sequence 2"]);
    CHECK(!SpliceKit_findSequenceNamedInActiveLibraries(@"Old"));
    puts("PASS a project's own name beats a longer one in another library");

    // Final Cut lists a new project a moment after making it.
    Class documents = objc_allocateClassPair(NSObject.class, "FFProjectDocument", 0);
    class_addMethod(object_getClass(documents), NSSelectorFromString(@"actionNewProject:name:sequence:actionName:error:"),
                    imp_implementationWithBlock(^id(id self, id item, NSString *name, id sequence, NSString *action, NSError **failure) {
        FixtureProjectRecord *made = [FixtureProjectRecord new];
        made.displayName = name; made.sequence = @"new sequence";
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 5), dispatch_get_main_queue(), ^{
            library.allSequenceRecords = @[cut, binned, made];
        });
        return made;
    }), "@@:@@@@^@");
    objc_registerClassPair(documents);
    second.displayName = @"Song Cut 2";
    CHECK([SpliceKit_createNativeProjectSequence(@"Song Cut", event)[@"sequence"] isEqual:@"new sequence"]);
    objc_disposeClassPair(documents);
    method_setImplementation(openLibraries, usual);
    puts("PASS a new project is never confused with an older one with a longer name");

    savedGrouping = @"sentence";
    heldGrouping = @"another project's words";
    CHECK([SpliceKit_handleCaptionsOpen(@{@"style": @"bold_pop"})[@"status"] isEqual:@"ok"]);
    CHECK(savedStyle && [savedGrouping isEqual:@"sentence"]);
    puts("PASS opening captions with a style keeps the project's saved grouping");

    NSDictionary *error = nil;
    CHECK(!SpliceKit_mediaFileFromParam(@"/nonexistent.wav", &error) && error[@"error"]);
    CHECK(!SpliceKit_mediaFileFromParam(@7, &error) && !SpliceKit_mediaFileFromParam(NSTemporaryDirectory(), &error));
    CHECK([SpliceKit_mediaFileFromParam([NSURL fileURLWithPath:@(__FILE__)].absoluteString, &error).path hasSuffix:@"native_bridge.m"]);
    puts("PASS file transcription accepts paths and file URLs, and rejects anything else");
}

int main(void) {
    @autoreleasepool {
        checkCallSafety();
        checkImports();
        checkMenuDispatch();
        timelineMedia = [[NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:
            NSUUID.UUID.UUIDString]] URLByResolvingSymlinksInPath];
        CHECK([@"fixture" writeToURL:timelineMedia atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        checkExportCleanup();
        checkFraming();
        checkTimedEdits();
        checkGuardedActions();
        checkAgentActions();
        checkTranscriptPauses();
        checkOriginalMedia();
        CHECK([NSFileManager.defaultManager removeItemAtURL:timelineMedia error:nil]);
        checkGain();
        checkRegistries();
    }
}
