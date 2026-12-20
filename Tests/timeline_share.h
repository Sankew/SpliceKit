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

// Final Cut Pro 12.4 and 13 report a range as one entry per primary storyline
// item, with -range in that item's own time (clippedRange starts at 100 + trim).
@interface FixtureRangeEntry : NSObject
@property SpliceKit_CMTimeRange range;
@property (strong) id object;
@end
@implementation FixtureRangeEntry @end

@interface FixtureRangeClip : FixtureAnchoredClip @end
@implementation FixtureRangeClip
- (id)container { return timeline; }
- (SpliceKit_CMTimeRange)localToContainerTimeRange:(SpliceKit_CMTimeRange)local container:(id)container {
    CHECK(container == timeline && local.start.timescale == 24000);
    local.start.value += llround((self.left - 100 - self.trim) * 24000);
    return local;
}
@end

static FixtureRangeClip *rangePiece(double left, double length, double trim) {
    FixtureRangeClip *clip = [FixtureRangeClip new];
    clip.left = left;
    clip.length = length;
    clip.trim = trim;
    clip.anchoredItems = @[];
    clip.fileURL = timelineMedia;
    return clip;
}

// The timeline view's selection manager. Like Final Cut Pro 13.0.1, it keeps no
// range when given the primary storyline itself, and the module has no
// setRangeStart:, setRangeEnd: or clearRange: responder.
@interface FixtureShareTimeline : FixtureTimeline
@property (strong) id shareHelper;
@property (copy) NSArray *marked;
@property BOOL ignoreMark, noManager;
@property (strong) id otherRoot;
@property NSUInteger legacyMarks, managerCalls, starts, ends, clears;
@end
@implementation FixtureShareTimeline
- (NSArray *)selectedRangesOrItems { return self.marked.count ? self.marked : self.selectedItems; }
- (id)timelineView { return self.noManager ? nil : self; }
- (id)selectionManager { return self; }
- (id)rootItem { return self.otherRoot ?: self; }
- (void)selectTimeRange:(SpliceKit_CMTimeRange)range withObjects:(NSArray *)objects byExtendingSelection:(BOOL)extend {
    CHECK(!extend);
    self.managerCalls++;
    if (self.ignoreMark || [objects indexOfObjectIdenticalTo:self] != NSNotFound) return;
    double start = SpliceKit_secondsFromTime(range.start);
    double end = start + SpliceKit_secondsFromTime(range.duration);
    NSMutableArray *entries = [NSMutableArray array];
    for (FixtureAnchoredClip *clip in objects) {
        double from = MAX(start, clip.left), to = MIN(end, clip.left + clip.length);
        CHECK(from < to);
        FixtureRangeEntry *entry = [FixtureRangeEntry new];
        entry.object = clip;
        entry.range = (SpliceKit_CMTimeRange){{llround((from - clip.left + 100 + clip.trim) * 24000), 24000, 1, 0},
                                              {llround((to - from) * 24000), 24000, 1, 0}};
        [entries addObject:entry];
    }
    self.marked = entries;
}
// Present in both editors, but its selected item must be a clip, not the storyline.
- (void)_selectRange:(SpliceKit_CMTimeRange)range extendRange:(BOOL)extend selectedItem:(id)item { self.legacyMarks++; }
- (void)setSelectionStart:(id)sender { self.starts++; }
- (void)setSelectionEnd:(id)sender { self.ends++; }
- (void)clearSelection:(id)sender { self.clears++; self.marked = nil; }
@end

static FixtureRangeEntry *onlyRange(FixtureShareTimeline *host) {
    CHECK(host.marked.count == 1);
    return host.marked.firstObject;
}

static void checkRangeSelection(void) {
    // Mark In, Mark Out and Clear Selection reach the timeline module directly.
    NSDictionary *actions = SpliceKit_timelineActions();
    CHECK([actions[@"setRangeStart"] isEqual:@"setSelectionStart:"] && [actions[@"setRangeEnd"] isEqual:@"setSelectionEnd:"]);
    CHECK([actions[@"clearRange"] isEqual:@"clearSelection:"]);
    FixtureShareTimeline *host = [FixtureShareTimeline new];
    timeline = host;
    host.clips = @[rangePiece(0, 12, 0), rangePiece(12, 3, 20)];
    host.selectedItems = @[];
    host.playhead = (SpliceKit_CMTime){3, 1, 1, 0};
    host.targets = [NSMutableArray array];
    host.markers = [NSMutableArray array];
    host.splits = [NSMutableArray array];
    host.deletions = [NSMutableArray array];
    host.audioTracks = 1;
    for (NSString *old in @[@"setRangeStart:", @"setRangeEnd:", @"clearRange:"])
        CHECK(![host respondsToSelector:NSSelectorFromString(old)]);

    // A partial range inside one clip, in clip time on the entry and project time in the reply.
    NSDictionary *partial = SpliceKit_handleSetRange(@{@"startSeconds":@1, @"endSeconds":@2});
    CHECK([partial[@"verified"] boolValue] && [partial[@"startSeconds"] isEqual:@1] && [partial[@"endSeconds"] isEqual:@2]);
    FixtureRangeEntry *entry = onlyRange(host);
    CHECK(entry.object == host.clips.firstObject && entry.range.start.value == 101 * 24000 && entry.range.duration.value == 24000);
    CHECK(!host.legacyMarks && host.managerCalls == 1 && !host.seeks);

    // A whole clip selects only that clip; touching neighbours stay out.
    NSDictionary *whole = SpliceKit_handleSetRange(@{@"startSeconds":@12, @"endSeconds":@15});
    CHECK([whole[@"verified"] boolValue] && [whole[@"endSeconds"] isEqual:@15]);
    entry = onlyRange(host);
    CHECK(entry.object == host.clips.lastObject && entry.range.start.value == 120 * 24000 && entry.range.duration.value == 3 * 24000);

    // A range across an edit has one entry per clip and reads back as one range.
    NSDictionary *across = SpliceKit_handleSetRange(@{@"startSeconds":@11, @"endSeconds":@13});
    CHECK([across[@"verified"] boolValue] && [across[@"startSeconds"] isEqual:@11] && [across[@"endSeconds"] isEqual:@13]);
    CHECK(host.marked.count == 2 && ((FixtureRangeEntry *)host.marked[0]).object == host.clips[0] && ((FixtureRangeEntry *)host.marked[1]).object == host.clips[1]);

    // Guarded edits refuse the range before dispatch.
    NSArray *original = host.marked;
    NSUInteger blades = host.blades;
    NSDictionary *batch = SpliceKit_handleBatchActions(@{@"actions":@[@{@"action":@"selectClipAtPlayhead"}, @{@"action":@"addMarker"}]});
    CHECK(![batch[@"status"] isEqual:@"ok"] && ![batch[@"completedIndices"] count] && ![batch[@"attemptedIndices"] count]);
    NSDictionary *cut = SpliceKit_handleBladeAtTimes(@{@"times":@[@11.5]});
    CHECK((cut[@"error"] || cut[@"cuts"][0][@"error"]) && ![cut[@"applied"] integerValue]);
    CHECK(host.blades == blades && !host.targets.count && !host.selectedItems.count && host.marked == original);

    // An unconfirmed range restores the earlier range with its original clips.
    host.ignoreMark = YES;
    NSDictionary *ignored = SpliceKit_handleSetRange(@{@"startSeconds":@1, @"endSeconds":@2});
    CHECK([ignored[@"error"] isEqual:@"Range not confirmed. Prior selection restored"] && host.marked == original);
    host.ignoreMark = NO;

    // No selection manager, or a compound clip open in the timeline, is refused unchanged.
    host.noManager = YES;
    CHECK(SpliceKit_handleSetRange(@{@"startSeconds":@1, @"endSeconds":@2})[@"error"] && host.marked == original);
    host.noManager = NO;
    host.otherRoot = [NSObject new];
    CHECK(SpliceKit_handleSetRange(@{@"startSeconds":@1, @"endSeconds":@2})[@"error"] && host.marked == original);
    host.otherRoot = nil;

    // A range on an object outside the primary storyline cannot be verified, so nothing changes.
    FixtureRangeEntry *foreign = [FixtureRangeEntry new];
    foreign.object = rangePiece(0, 12, 0);
    foreign.range = (SpliceKit_CMTimeRange){{100 * 24000, 24000, 1, 0}, {24000, 24000, 1, 0}};
    host.marked = @[foreign];
    NSUInteger calls = host.managerCalls;
    CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@1, @"endSeconds":@2})[@"error"]
           isEqual:@"Cannot verify selection or range within this timeline"]);
    CHECK(host.managerCalls == calls && host.marked.firstObject == foreign);

    // Clear Range clears it through clearSelection:.
    host.marked = original;
    NSDictionary *clear = SpliceKit_handleTimelineAction(@{@"action":@"clearRange"});
    CHECK(!clear[@"error"] && host.clears == 1 && !host.marked.count);
    CHECK(!SpliceKit_handleTimelineAction(@{@"action":@"setRangeStart"})[@"error"] && host.starts == 1);
    CHECK(!SpliceKit_handleTimelineAction(@{@"action":@"setRangeEnd"})[@"error"] && host.ends == 1);
    CHECK(!host.legacyMarks);
    puts("PASS ranges select primary clips through the selection manager, read back in project time, refuse edits and clear");
}

static void checkExportCleanup(void) {
    CHECK(SpliceKit_handleBatchExport(@{@"scope":@"unrecognized"})[@"error"]);
    CMTimeRange mixed = CMTimeRangeMake(CMTimeMake(5, 1), CMTimeMake(1001, 24000));
    NSDictionary *times = SpliceKit_exportTimes(mixed);
    CHECK([times[@"endTime"][@"value"] longLongValue] == 121001 && [times[@"endTime"][@"timescale"] intValue] == 24000);

    checkRangeSelection();
    NSDictionary *mark = @{@"startSeconds":@1, @"endSeconds":@2};
    FixtureShareTimeline *host = [FixtureShareTimeline new];
    timeline = host;
    host.clips = @[rangePiece(0, 12, 0), rangePiece(12, 3, 20)];
    host.selectedItems = @[host.clips.lastObject];
    host.playhead = (SpliceKit_CMTime){3, 1, 1, 0};
    host.shareHelper = [FFSequenceExporter new];
    host.mediaIdentifier = @"same";
    host.ignoreMark = YES;
    CHECK(SpliceKit_handleSetRange(mark)[@"error"] && !host.marked);
    host.ignoreMark = NO;
    CHECK([SpliceKit_handleSetRange(mark)[@"verified"] boolValue]);
    NSArray *range = host.marked;
    CHECK(onlyRange(host).object == host.clips.firstObject && onlyRange(host).range.start.value == 101 * 24000);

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
