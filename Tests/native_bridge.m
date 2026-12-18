// Exercise production handlers in a standalone process, with in-memory stand-ins
// for editor objects. Never access the real pasteboard or start the bridge.
#import <AppKit/AppKit.h>
static NSUInteger generalReads, releases, imports;
static BOOL acceptImport;
@interface TestPasteboard : NSPasteboard @end
@interface TestBoardContents : NSObject
@property (copy) NSData *data;
@end
@implementation TestBoardContents
- (void)clearContents { self.data = nil; }
- (BOOL)setData:(NSData *)data forType:(NSString *)type { self.data = data; return YES; }
- (BOOL)containsXML { return self.data.length > 0; }
- (void)releaseGlobally { releases++; }
@end
@implementation TestPasteboard
+ (instancetype)generalPasteboard { generalReads++; return (id)[TestBoardContents new]; }
+ (instancetype)pasteboardWithUniqueName { return (id)[TestBoardContents new]; }
@end
#define NSPasteboard TestPasteboard
#import "../Sources/SpliceKitServer.m"
#undef NSPasteboard

#define CHECK(c) do { if (!(c)) { fprintf(stderr, "%s:%d failed: %s\n", __FILE__, __LINE__, #c); exit(1); } } while (0)

@interface IXXMLPasteboardType : NSObject @end
@implementation IXXMLPasteboardType
+ (NSString *)generic { return @"fixture.xml"; }
+ (NSString *)current { return @"fixture.xml.current"; }
@end
@interface FFXMLImportOptions : NSObject @end
@implementation FFXMLImportOptions @end
@interface FFXMLTranslationTask : NSObject @end
@implementation FFXMLTranslationTask
- (instancetype)initForPasteboard:(TestBoardContents *)board {
    CHECK(board.containsXML);
    return [super init];
}
- (NSError *)error { return nil; }
- (id)importWithOptions:(id)options { imports++; return acceptImport ? options : nil; }
@end

@interface TestClip : NSObject
@property NSInteger start;
@end
@implementation TestClip
- (SpliceKit_CMTime)duration { return (SpliceKit_CMTime){5, 1, 1, 0}; }
@end

@interface TestTimeline : NSObject
@property NSUInteger selections, seeks, blades;
@property BOOL refuseSeek;
@property SpliceKit_CMTime playhead;
@property (copy) NSArray *clips;
@property (strong) NSMutableArray *targets, *markers;
@property (strong) id renamed;
@property SpliceKit_CMTimeRange lastRange;
@end
@implementation TestTimeline
- (id)timelineModule { return self; }
- (id)sequence { return self; }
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
void SpliceKit_executeOnMainThread(dispatch_block_t block) { block(); }
void SpliceKit_executeOnMainThreadAsync(dispatch_block_t block) {}
BOOL SpliceKit_isDualTimelineInstalled(void) { return YES; }
id SpliceKit_dualTimelineFocusedEditorContainer(void) { return timeline; }
NSString *SpliceKit_otioToFCPXML(NSString *path) {
    lastOTIOPath = path;
    return [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
}

static void checkImports(void) {
    timeline = [TestTimeline new];
    NSDictionary *input = @{@"xml": @"<fcpxml><project><asset-clip name='Other'>"
        "<adjust-volume amount='-6dB'/><adjust-blend amount='0.4'/></asset-clip></project></fcpxml>"};
    acceptImport = YES;
    NSDictionary *result = SpliceKit_handlePasteboardImportXML(input);
    CHECK([result[@"importOK"] boolValue] && imports == 1);
    CHECK(timeline.selections == 0);
    CHECK(generalReads == 0 && releases == 1);
    puts("PASS import preserves unrelated timeline and clipboard");
    acceptImport = NO;
    CHECK(SpliceKit_handlePasteboardImportXML(input)[@"error"]);
    CHECK(imports == 2 && releases == 2 && generalReads == 0);
    puts("PASS rejected import runs once and releases the board");

    NSDictionary *raw = @{@"otio_json": @"{\"name\":\"one\"}"};
    CHECK([SpliceKit_handleOTIOToFCPXML(raw)[@"fcpxml"] isEqual:raw[@"otio_json"]]);
    NSString *first = lastOTIOPath;
    CHECK(![NSFileManager.defaultManager fileExistsAtPath:first]);
    CHECK(SpliceKit_handleOTIOToFCPXML(raw)[@"fcpxml"]);
    CHECK(![lastOTIOPath isEqual:first] && ![NSFileManager.defaultManager fileExistsAtPath:lastOTIOPath]);
    puts("PASS inline OTIO input uses isolated temporary files");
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
        checkFraming();
        checkTimedEdits();
        checkRegistries();
    }
}
