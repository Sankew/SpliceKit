// In-memory share graph. The sole filesystem dependency is a disposable
// directory containing an existing non-movie output, never a real export.
@interface PCTimeObject : NSObject @end
@implementation PCTimeObject
+ (id)timeObjectWithCMTime:(CMTime)t { return [NSValue valueWithCMTime:t]; }
@end

@interface FixtureShareSource : NSObject <NSMutableCopying>
@property (strong) id sequence, library, sourceSequence;
@property (copy) NSString *mediaIdentifier;
@property (strong) NSValue *inPoint, *outPoint;
@property BOOL ignoreRange;
@end
@implementation FixtureShareSource
- (id)mutableCopyWithZone:(NSZone *)zone {
    FixtureShareSource *copy = [FixtureShareSource new];
    copy.sequence = self.sequence;
    copy.library = self.library;
    copy.mediaIdentifier = self.mediaIdentifier;
    copy.ignoreRange = self.ignoreRange;
    return copy;
}
- (void)setInPoint:(id)a outPoint:(id)b {
    if (!self.ignoreRange) { self.inPoint = a; self.outPoint = b; }
}
@end

@interface FixtureShareTarget : NSObject
@property (strong) NSURL *destinationURL;
@property BOOL ignoreURL, noSetter, wrongOutput;
@end
@implementation FixtureShareTarget
@synthesize destinationURL = _destinationURL;
- (BOOL)respondsToSelector:(SEL)sel {
    if (self.noSetter && sel == @selector(setDestinationURL:)) return NO;
    return [super respondsToSelector:sel];
}
- (NSURL *)destinationURL {
    @synchronized (self) { return _destinationURL; }
}
- (void)setDestinationURL:(NSURL *)url {
    if (self.ignoreURL) return;
    @synchronized (self) { _destinationURL = url; }
}
- (NSArray *)outputURLs {
    return self.destinationURL && !self.wrongOutput ? @[self.destinationURL] : @[[NSURL fileURLWithPath:@"/default.mp4"]];
}
@end

static NSString *shareMode;
static NSUInteger queueCalls;
static SKTimelineRequest *requestDuringShare;

@interface FixtureShareRequest : SKTimelineRequest
@property (copy) NSURL *chosen;
@end
@implementation FixtureShareRequest
- (NSURL *)chooseFolder {
    if ([shareMode isEqual:@"cancel"]) return nil;
    if ([shareMode isEqual:@"late"]) self.deadline = 0;
    return self.chosen;
}
@end
static id fixtureDestination;

@interface FFShareDestination : NSObject
@property (strong) id action;
@end
@implementation FFShareDestination
+ (id)defaultUserDestination { return fixtureDestination; }
@end

@interface FFSharePanel : NSObject
@property (strong) NSURL *destinationURL;
@property (strong) FixtureShareSource *source;
@property (strong) NSArray *targets;
@end
@implementation FFSharePanel
+ (id)sharePanelWithSources:(NSArray *)sources destination:(id)dest error:(NSError **)error {
    FFSharePanel *panel = [self new];
    panel.source = sources.firstObject;
    FixtureShareTarget *target = [FixtureShareTarget new];
    target.noSetter = [shareMode isEqual:@"missing"] || ([shareMode isEqual:@"partial"] && queueCalls == 1);
    target.ignoreURL = [shareMode isEqual:@"ignored"];
    target.wrongOutput = [shareMode isEqual:@"wrongOutput"];
    panel.targets = [shareMode isEqual:@"missing"] ? @[[FixtureShareTarget new], target] : @[target];
    if ([shareMode isEqual:@"switch"]) [(FixtureTimeline *)timeline setOtherSequence:[NSObject new]];
    if ([shareMode isEqual:@"expiredPanel"]) requestDuringShare.deadline = 0;
    return panel;
}
- (NSArray *)batches { return @[self]; }
- (NSArray *)jobs { return @[self]; }
@end

@interface FFSequenceExporter : NSObject @end
@implementation FFSequenceExporter
- (void)showSharePanelWithSources:(id)sources destination:(id)dest destinationURL:(id)url parentWindow:(id)window {
    CHECK(NO);
}
- (void)_shareToDestination:(FFShareDestination *)dest isDefault:(BOOL)isDefault {
    CHECK(!dest.action && isDefault && dest == fixtureDestination);
    if ([shareMode isEqual:@"throw"]) [NSException raise:@"fixture" format:@"share failed"];
    if ([shareMode isEqual:@"ignoredShare"]) return;
    FixtureShareSource *source = [FixtureShareSource new];
    source.sequence = [shareMode isEqual:@"wrongProject"] ? [NSObject new] : timeline;
    if ([shareMode isEqual:@"detached"]) {
        source.sequence = nil;
        source.mediaIdentifier = @"same";
    }
    if ([shareMode isEqual:@"otherLibrary"]) source.library = [NSObject new];
    if ([shareMode isEqual:@"conflict"]) source.sourceSequence = [NSObject new];
    source.ignoreRange = [shareMode isEqual:@"ignoredRange"];
    [self showSharePanelWithSources:@[source] destination:dest destinationURL:nil parentWindow:nil];
}
- (void)queueShareOperationsForBatches:(NSArray *)batches addToTheater:(BOOL)add {
    FFSharePanel *panel = batches.firstObject;
    CHECK(panel.source.sequence == timeline && panel.source.inPoint && panel.source.outPoint);
    CHECK(CMTimeGetSeconds(panel.source.inPoint.CMTimeValue) == (queueCalls == 0 ? 0 : 12));
    CHECK(CMTimeGetSeconds(panel.source.outPoint.CMTimeValue) == (queueCalls == 0 ? 12 : 15));
    queueCalls++;
    if (([shareMode isEqual:@"expireAfterFirst"] && queueCalls == 1) ||
        ([shareMode isEqual:@"expireAfterSecond"] && queueCalls == 2)) {
        NSDictionary *pending = requestDuringShare.progress;
        NSNumber *index = @(queueCalls - 1);
        CHECK([pending[@"attemptedIndices"] isEqual:(queueCalls == 1 ? @[@0] : @[@0,@1])]);
        CHECK([pending[@"skippedIndices"] isEqual:(queueCalls == 1 ? @[@1] : @[])]);
        CHECK([pending[@"completedIndices"] isEqual:(queueCalls == 1 ? @[] : @[@0])]);
        CHECK([pending[@"uncertainIndices"] isEqual:@[index]] && [pending[@"failedIndex"] isEqual:index]);
        CHECK([pending[@"attemptedChange"][@"index"] isEqual:index] && [pending[@"exported"] isEqual:index]);
        CHECK([pending[@"clips"][queueCalls - 1][@"uncertain"] boolValue]);
        requestDuringShare.deadline = 0;
    }
    if ([shareMode isEqual:@"lostReceipt"]) [NSException raise:@"fixture" format:@"receipt lost"];
}
@end

@interface FixtureShareTimeline : FixtureTimeline
@property (strong) id shareHelper;
@property (strong) NSValue *marked;
@property BOOL ignoreMark;
@end
@implementation FixtureShareTimeline
- (NSArray *)selectedRangesOrItems { return self.marked ? @[self.marked] : self.selectedItems; }
- (void)_selectRange:(CMTimeRange)range extendRange:(BOOL)extend selectedItem:(id)item {
    if (!self.ignoreMark) self.marked = [NSValue valueWithCMTimeRange:range];
}
@end

@interface FixtureLegacyRangeTimeline : FixtureShareTimeline
@property NSUInteger marks;
@end
@implementation FixtureLegacyRangeTimeline
- (BOOL)respondsToSelector:(SEL)sel {
    if (sel == @selector(_selectRange:extendRange:selectedItem:)) return NO;
    return [super respondsToSelector:sel];
}
- (void)setRangeStart:(id)sender {
    self.marks++;
    CMTime start = CMTimeMake(self.playhead.value, self.playhead.timescale);
    self.marked = [NSValue valueWithCMTimeRange:CMTimeRangeMake(start, CMTimeMake(1, 24))];
}
- (void)setRangeEnd:(id)sender {
    self.marks++;
    CMTime last = CMTimeMake(self.playhead.value, self.playhead.timescale);
    self.marked = [NSValue valueWithCMTimeRange:CMTimeRangeFromTimeToTime(
        self.marked.CMTimeRangeValue.start, CMTimeAdd(last, CMTimeMake(1, 24)))];
}
@end

static void checkExportCleanup(void) {
    CHECK(SpliceKit_handleBatchExport(@{@"scope":@"unrecognized"})[@"error"]);
    CMTimeRange mixed = CMTimeRangeMake(CMTimeMake(5, 1), CMTimeMake(1001, 24000));
    NSDictionary *times = SpliceKit_exportTimes(mixed);
    CHECK([times[@"endTime"][@"value"] longLongValue] == 121001 && [times[@"endTime"][@"timescale"] intValue] == 24000);

    NSDictionary *mark = @{@"startSeconds":@1, @"endSeconds":@2};
    for (NSString *mode in @[@"refuseSeek", @"ignoreSeek", @"clamp", @"switchProject", @"ok"]) {
        FixtureLegacyRangeTimeline *legacy = [FixtureLegacyRangeTimeline new];
        timeline = legacy;
        legacy.clips = @[piece(0, 12, 0)];
        legacy.selectedItems = @[];
        legacy.playhead = (SpliceKit_CMTime){3, 1, 1, 0};
        BOOL ok = [mode isEqual:@"ok"];
        if (!ok) [legacy setValue:@YES forKey:mode];
        NSDictionary *result = SpliceKit_handleSetRange(mark);
        CHECK([result[@"verified"] boolValue] == ok && legacy.marks == (ok ? 2 : 0));
        if (ok) CHECK([result[@"endSeconds"] isEqual:@2]);
    }
    FixtureShareTimeline *host = [FixtureShareTimeline new];
    timeline = host;
    host.clips = @[piece(0, 12, 0), piece(12, 3, 20)];
    host.selectedItems = @[host.clips.lastObject];
    host.playhead = (SpliceKit_CMTime){3, 1, 1, 0};
    host.shareHelper = [FFSequenceExporter new];
    host.mediaIdentifier = @"same";
    host.ignoreMark = YES;
    CHECK(SpliceKit_handleSetRange(mark)[@"error"] && !host.marked);
    host.ignoreMark = NO;
    CHECK([SpliceKit_handleSetRange(mark)[@"verified"] boolValue]);
    NSValue *range = host.marked;
    CHECK(CMTimeRangeEqual(range.CMTimeRangeValue, CMTimeRangeMake(CMTimeMake(1,1), CMTimeMake(1,1))));

    FFShareDestination *destination = [FFShareDestination new];
    destination.action = @"original";
    fixtureDestination = destination;
    SEL panel = @selector(showSharePanelWithSources:destination:destinationURL:parentWindow:);
    IMP original = [host.shareHelper methodForSelector:panel];
    NSString *folder = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    CHECK([NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:NO attributes:nil error:nil]);
    NSString *existing = [folder stringByAppendingPathComponent:@"Untitled.mp4"];
    CHECK([@"protected" writeToFile:existing atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    for (NSString *mode in @[@"throw", @"ignoredShare", @"missing", @"ignored", @"wrongOutput", @"switch",
                             @"wrongProject", @"detached", @"otherLibrary", @"conflict", @"ignoredRange", @"partial", @"ok"]) {
        shareMode = mode;
        host.otherSequence = nil;
        queueCalls = 0;
        NSDictionary *result = SpliceKit_handleBatchExport(@{@"folder":folder});
        BOOL success = [mode isEqual:@"ok"], partial = [mode isEqual:@"partial"];
        CHECK(queueCalls == (success ? 2 : partial ? 1 : 0));
        CHECK([result[@"status"] isEqual:(success ? @"queued" : partial ? @"partial" : @"error")]);
        CHECK(![result[@"queueConfirmed"] boolValue] && [result[@"exported"] unsignedIntegerValue] == queueCalls);
        if (queueCalls) CHECK([result[@"clips"][0][@"files"][0] hasSuffix:@"/Untitled 2.mp4"]);
        if (partial) CHECK([result[@"failedIndex"] isEqual:@1] && [result[@"completedIndices"] isEqual:@[@0]]);
        CHECK(!sBatchShare && [destination.action isEqual:@"original"] && [host.shareHelper methodForSelector:panel] == original);
        CHECK(host.marked == range && host.selectedItems.firstObject == host.clips.lastObject && !host.seeks);
    }
    for (NSString *mode in @[@"cancel", @"late", @"expiredPanel", @"expireAfterFirst", @"expireAfterSecond", @"lostReceipt", @"ok"]) {
        shareMode = mode;
        queueCalls = 0;
        FixtureShareRequest *request = [FixtureShareRequest new];
        request.chosen = [NSURL fileURLWithPath:folder isDirectory:YES];
        requestDuringShare = request;
        NSDictionary *report = SpliceKit_batchShare([FixtureEdit capture], @"all", nil, request);
        if ([mode hasPrefix:@"expireAfter"]) {
            NSUInteger expected = [mode isEqual:@"expireAfterFirst"] ? 1 : 2;
            CHECK(queueCalls == expected && [report[@"status"] isEqual:@"partial"]);
            CHECK([report[@"exported"] isEqual:@(expected)] && [report[@"failedIndex"] isEqual:@(expected - 1)]);
            CHECK([report[@"uncertainIndices"] isEqual:@[@(expected - 1)]]);
            CHECK([report[@"skippedIndices"] isEqual:(expected == 1 ? @[@1] : @[])]);
        } else if ([mode isEqual:@"lostReceipt"]) {
            CHECK(queueCalls == 1 && [report[@"status"] isEqual:@"partial"] && [report[@"clips"][0][@"uncertain"] boolValue]);
        } else if ([mode isEqual:@"ok"]) CHECK(queueCalls == 2 && [report[@"status"] isEqual:@"queued"]);
        else CHECK(!queueCalls && (report[@"error"] || [report[@"status"] isEqual:@"cancelled"] ||
                                   [report[@"status"] isEqual:@"error"]));
        if ([mode isEqual:@"expiredPanel"]) CHECK(![report[@"attemptedIndices"] count]);
        if ([mode isEqual:@"ok"]) CHECK([report[@"attemptedIndices"] isEqual:@[@0,@1]] &&
            ![report[@"uncertainIndices"] count] && ![report[@"skippedIndices"] count]);
        requestDuringShare = nil;
    }
    queueCalls = 0;
    timeoutMain = YES;
    CHECK(SpliceKit_handleBatchExport(@{@"folder":folder})[@"error"]);
    timeoutMain = NO;
    deferredMain();
    deferredMain = nil;
    CHECK(!queueCalls && !sBatchShare && host.marked == range);
    CHECK([[NSString stringWithContentsOfFile:existing encoding:NSUTF8StringEncoding error:nil] isEqual:@"protected"]);
    CHECK([NSFileManager.defaultManager removeItemAtPath:folder error:nil]);
    puts("PASS verified ranges, mixed-rate ends, selection, all target URLs, MP4 collision and partial submission");
}
