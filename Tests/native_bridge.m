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

@interface TestTimeline : NSObject
@property NSUInteger selections;
@end
@implementation TestTimeline
- (id)timelineModule { return self; }
- (id)sequence { return self; }
- (void)selectAll:(id)sender { self.selections++; }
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

int main(void) {
    @autoreleasepool {
        checkImports();
    }
}
