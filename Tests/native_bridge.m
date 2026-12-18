// Exercise production handlers in a standalone process, with in-memory stand-ins
// for editor objects. Never access the real pasteboard or start the bridge.
#import <AppKit/AppKit.h>
#include <float.h>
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
#define NSWorkspace TestImportWorkspace
#define NSPasteboard TestPasteboard
#import "../Sources/SpliceKitServer.m"
#undef NSPasteboard
#undef NSWorkspace

// The dispatch table references UI types even for system.version. Satisfy
// their class symbols without linking or initializing any editor panels.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wincomplete-implementation"
#pragma clang diagnostic ignored "-Wprotocol"
@implementation SpliceKitCaptionPanel @end
@implementation SpliceKitCaptionStyle @end
@implementation SpliceKitCommandPalette @end
@implementation SpliceKitLogPanel @end
@implementation SpliceKitTranscriptPanel @end
#pragma clang diagnostic pop

#define CHECK(...) do { if (!(__VA_ARGS__)) { fprintf(stderr, "%s:%d failed: %s\n", __FILE__, __LINE__, #__VA_ARGS__); exit(1); } } while (0)

@interface IXXMLPasteboardType : NSObject @end
@implementation IXXMLPasteboardType
+ (NSString *)generic { return @"fixture.xml"; }
+ (NSString *)current { return @"fixture.xml.current"; }
@end
@interface FFXMLImportOptions : NSObject @end
@implementation FFXMLImportOptions @end
@interface FFAnchoredSequence : NSObject
@property (copy) NSString *displayName;
@end
@implementation FFAnchoredSequence @end
@interface FFLibrary : NSObject @end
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
    return acceptImport ? (importReceipt ?: options) : nil;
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
    if (timeoutMain) deferredMain = block;
    else block();
}
void SpliceKit_executeOnMainThreadAsync(dispatch_block_t block) {}
BOOL SpliceKit_isDualTimelineInstalled(void) { return YES; }
id SpliceKit_dualTimelineFocusedEditorContainer(void) { return timeline; }
// Observe path ownership without replacing conversion with a JSON echo.
#define SPLICEKIT_OTIO_CONVERTER_ONLY 1
#define SpliceKit_otioToFCPXMLWithError TestProductionOTIOToFCPXML
#import "../Sources/SpliceKit.m"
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
        {{1, 2, 1, 0}, {1001, 24000, 1, 0}},
        {{10, 24, 1, 0}, {1, 24, 1, 0}}
    };
    double expected[] = {0.5, 1.5, 13001.0 / 24000, 11.0 / 24};
    for (size_t i = 0; i < sizeof(ranges) / sizeof(*ranges); i++) {
        module.effective = ranges[i];
        module.playhead = ranges[i].start;
        NSDictionary *detail = SpliceKit_handleTimelineGetDetailedState(@{})[@"items"][0];
        NSDictionary *browser = SpliceKit_browserTimelineItemSummary(clip, module);
        NSDictionary *selection = SpliceKit_handleSelectClipAtPlayheadLane(@{@"lane": @0});
        NSDictionary *end = detail[@"endTime"];
        CHECK([end isEqual:browser[@"endTime"]] && [end isEqual:selection[@"endTime"]]);
        CHECK(fabs([end[@"seconds"] doubleValue] - expected[i]) < 1e-12);
        CHECK(fabs([end[@"value"] doubleValue] / [end[@"timescale"] doubleValue] - expected[i]) < 1e-12);
    }
    CHECK(!SpliceKit_serializedRangeEnd((SpliceKit_CMTimeRange){{1,1,1,0}, {0,0,17,0}}));
    CHECK(!SpliceKit_serializedRangeEnd((SpliceKit_CMTimeRange){{INT64_MAX,1,1,0}, {1,1,1,0}}));
    puts("PASS detailed, browser and selection ranges share exact mixed-scale ends");
}

#import "native_exchange_exports.h"
#import "native_exchange_otio.h"

static void checkImports(void) {
    checkRangeEnds();
    timeline = [TestTimeline new];
    checkXMLExports();
    checkMusicExports();
    NSDictionary *input = @{@"xml": @"<fcpxml><library><event><asset-clip/><project name='Edit'><sequence><spine>"
        "<asset-clip name='Other'><adjust-volume amount='-6dB'/><adjust-blend amount='0.4'/></asset-clip>"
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
    project.displayName = @"Different";
    importResults = @[project];
    CHECK(SpliceKit_handleFCPXMLImport(internal)[@"error"] && imports == 6);
    project.displayName = @"Edit";
    CHECK([SpliceKit_handleFCPXMLImport(internal)[@"status"] isEqual:@"imported"] && imports == 7);
    importResults = nil;
    missingDocumentSelector = YES;
    CHECK(SpliceKit_handlePasteboardImportXML(input)[@"error"]);
    missingDocumentSelector = NO;
    for (NSString *bad in @[@"<fcpxml>", @"<fcpxml><project/><asset-clip/></fcpxml>", @"<fcpxml/>"])
        CHECK(SpliceKit_handleFCPXMLImport(@{@"xml": bad, @"internal": @YES, @"allowFileFallback": @YES})[@"error"]);
    CHECK(!clipImports && !lastImportURL && imports == 7 && releases == 8);
    NSString *clips = @"<fcpxml><resources><media><sequence><spine/></sequence></media></resources>"
                       "<event><asset-clip/></event></fcpxml>";
    result = SpliceKit_handlePasteboardImportXML(@{@"xml": clips});
    CHECK([result[@"importKind"] isEqual:@"clips"] && [result[@"importOK"] boolValue]);
    CHECK([result[@"status"] isEqual:@"accepted"] && clipImports == 1 && imports == 7);
    [[TestPasteboard generalPasteboard] setData:[clips dataUsingEncoding:NSUTF8StringEncoding] forType:@"fixture.xml"];
    CHECK([SpliceKit_handlePasteboardImportXML(@{})[@"importKind"] isEqual:@"clips"] && clipImports == 2);
    TestBooleanImporter *booleanTask = [TestBooleanImporter new];
    CHECK(SpliceKit_performXMLImport(booleanTask, @{}, @"project", @[@"Edit"])[@"error"]);
    CHECK(booleanTask.projects == 1 && !booleanTask.clips);
    booleanTask.accept = YES;
    CHECK([SpliceKit_performXMLImport(booleanTask, @{}, @"project", @[@"Edit"])[@"status"] isEqual:@"accepted"]);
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

@interface FFSequenceExporter : NSObject
@property (strong) id action;
@property BOOL reject;
@end
@implementation FFSequenceExporter
- (void)showSharePanelWithSources:(id)sources destination:(id)dest destinationURL:(id)url parentWindow:(id)window {}
- (void)_shareToDestination:(id)dest isDefault:(BOOL)isDefault {
    CHECK(!self.action && isDefault);
    if (self.reject) [NSException raise:@"fixture" format:@"share failed"];
}
@end

static void checkExportCleanup(void) {
    FFSequenceExporter *helper = [FFSequenceExporter new];
    helper.action = @"original";
    SEL panel = @selector(showSharePanelWithSources:destination:destinationURL:parentWindow:);
    IMP original = [helper methodForSelector:panel];
    NSURL *folder = [NSURL fileURLWithPath:NSTemporaryDirectory()];
    SpliceKit_CMTime start = {0, 1, 1, 0}, end = {1, 1, 1, 0};
    for (NSNumber *reject in @[@NO, @YES]) {
        helper.reject = reject.boolValue;
        @try {
            CHECK(!SpliceKit_queueBatchShare(helper, helper, folder, @"name", start, end));
            CHECK(!helper.reject);
        } @catch (NSException *ex) {
            CHECK(helper.reject && [ex.name isEqual:@"fixture"]);
        }
        CHECK([helper.action isEqual:@"original"] && [helper methodForSelector:panel] == original);
        CHECK(!sBatchExportActive && !sBatchExportFileName && !sBatchExportFolderURL);
    }
    CHECK(SpliceKit_handleBatchExport(@{@"scope":@"unrecognized"})[@"error"]);
    puts("PASS failed and unqueued shares preserve the destination action and panel method");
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

static void checkTimedEdits(void) {
    timeline = [TestTimeline new];
    TestClip *first = [TestClip new], *second = [TestClip new];
    first.start = 3600;
    second.start = 3603;
    timeline.clips = @[first, second];
    timeline.targets = [NSMutableArray array];
    timeline.markers = [NSMutableArray arrayWithObject:[NSObject new]];
    NSArray *markers = @[@{@"time": @3, @"name": @"incoming"}, @{@"time": @6}];
    NSDictionary *result = SpliceKit_handleBatchAddMarkers(@{@"markers": markers});
    CHECK([result[@"applied"] isEqual:@1] && [timeline.targets isEqual:@[second]]);
    CHECK(timeline.lastRange.start.value == 3603 * 24000 && timeline.lastRange.duration.value == 1001);
    CHECK(timeline.renamed == timeline.markers.firstObject);
    CHECK(![result[@"markers"][1][@"success"] boolValue]);
    puts("PASS marker boundaries, project offset and existing marker preservation");

    for (id bad in @[NSNull.null, @"no", @YES, @(-1), @(NAN), @(DBL_MAX)]) {
        NSArray *batch = @[@{@"time": @1}, @{@"time": bad}];
        CHECK(SpliceKit_handleBatchAddMarkers(@{@"markers": batch})[@"error"]);
        CHECK(SpliceKit_handleBladeAtTimes(@{@"times": @[@1, bad]})[@"error"]);
    }
    CHECK(SpliceKit_handleSetRange(@{@"startSeconds": @3, @"endSeconds": @2})[@"error"]);
    CHECK(!timeline.seeks && !timeline.blades && timeline.targets.count == 1);
    puts("PASS invalid batches and reversed range rejected before editing");
    timeline.refuseSeek = YES;
    CHECK(SpliceKit_handleSetRange(@{@"startSeconds": @1, @"endSeconds": @2})[@"error"]);
    NSDictionary *cut = SpliceKit_handleBladeAtTimes(@{@"times": @[@2]});
    CHECK([cut[@"applied"] isEqual:@0] && cut[@"cuts"][0][@"error"]);
    NSArray *batch = @[@{@"type": @"seek", @"seconds": @2}, @{@"action": @"blade"}];
    CHECK(SpliceKit_handleBatchActions(@{@"actions": batch})[@"error"] && !timeline.blades);
    puts("PASS failed seek never blades the previous playhead");
    timeline.refuseSeek = NO;
    CHECK([SpliceKit_handleBatchActions(@{@"actions": batch})[@"executed"] isEqual:@2]);
    CHECK(timeline.seeks == 1 && timeline.blades == 1 && timeline.playhead.value == 48000);
    CHECK(!SpliceKit_handlePlaybackSeek(@{@"seconds": @(1000.999999 / 24000)})[@"error"]);
    CHECK(timeline.playhead.value == 1001 && timeline.playhead.timescale == 24000);
    puts("PASS valid edits and fractional frame-rate tick rounding");
}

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
        NSString *xml = [NSString stringWithFormat:@"<fcpxml><project><sequence><spine><asset-clip name='Other'>"
            "<adjust-volume %@/></asset-clip></spine></sequence></project></fcpxml>", attribute];
        CHECK([SpliceKit_handlePasteboardImportXML(@{@"xml": xml})[@"importOK"] boolValue]);
        CHECK([importedXML isEqual:xml] && !timeline.selections && !b.staticWrites && !b.points.count);
    }
    puts("PASS XML passes dB through once and never adjusts an unrelated clip");
    timeline.playhead = (SpliceKit_CMTime){3604, 1, 1, 0};
    CHECK([SpliceKit_handleMixerGetState(@{})[@"faders"][0][@"volumeChannelHandle"] isEqual:handle]);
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
    for (NSString *name in @[@"volumeAtPlayhead", @"volumeKeyframeVerified",
                             @"otioTimelineConversionV2", @"fcpxmlImportAcknowledgement"]) {
        id capability = version[@"result"][@"capabilities"][name];
        CHECK(capability && CFGetTypeID((__bridge CFTypeRef)capability) == CFBooleanGetTypeID());
    }
    CHECK([version[@"result"][@"capabilities"][@"volumeAtPlayhead"] isEqual:@YES]);
    CHECK([version[@"result"][@"capabilities"][@"volumeKeyframeVerified"] isEqual:@YES]);
#if defined(SPLICEKIT_OTIO_TIMELINE_CONVERSION_V2) && SPLICEKIT_OTIO_TIMELINE_CONVERSION_V2
    CHECK([version[@"result"][@"capabilities"][@"otioTimelineConversionV2"] isEqual:@YES]);
#else
    CHECK([version[@"result"][@"capabilities"][@"otioTimelineConversionV2"] isEqual:@NO]);
#endif
#if defined(SPLICEKIT_FCPXML_IMPORT_ACKNOWLEDGEMENT) && SPLICEKIT_FCPXML_IMPORT_ACKNOWLEDGEMENT
    CHECK([version[@"result"][@"capabilities"][@"fcpxmlImportAcknowledgement"] isEqual:@YES]);
#else
    CHECK([version[@"result"][@"capabilities"][@"fcpxmlImportAcknowledgement"] isEqual:@NO]);
#endif
    timeline.playhead = (SpliceKit_CMTime){3603, 1, 1, 0};
    NSDictionary *selection = SpliceKit_handleSelectClipAtPlayheadLane(@{@"lane":@0});
    CHECK([selection[@"handle"] isEqual:handle] && [selection[@"startTime"][@"seconds"] isEqual:@3603] &&
          [selection[@"endTime"][@"seconds"] isEqual:@3606]);
    NSDictionary *point = @{@"property":@"volume", @"value":@0.25, @"atPlayhead":@YES, @"clipHandle":handle};
    NSMutableDictionary *guarded = [point mutableCopy];
    for (id otherTime in @[@3604, @YES, @"3603", @(NAN), @(-1)]) {
        guarded[@"expectedPlayheadSeconds"] = otherTime;
        CHECK(SpliceKit_handleInspectorSet(guarded)[@"error"] && !b.points.count && !b.operationDepth);
    }
    guarded[@"expectedPlayheadSeconds"] = @3603;
    NSDictionary *write = SpliceKit_handleInspectorSet(guarded);
    CHECK([write[@"atPlayhead"] isEqual:@YES] && [write[@"keyframeVerified"] isEqual:@YES] &&
          [write[@"clipHandle"] isEqual:handle] &&
          [write[@"localTime"][@"seconds"] isEqual:@5] && [write[@"playheadTime"][@"seconds"] isEqual:@3603]);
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

int main(void) {
    @autoreleasepool {
        checkImports();
        checkMenuDispatch();
        checkExportCleanup();
        checkFraming();
        checkTimedEdits();
        checkGain();
        checkRegistries();
    }
}
