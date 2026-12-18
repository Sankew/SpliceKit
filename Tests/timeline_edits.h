// Included by the standalone native bridge harness. Model effective ranges,
// object identity and selection independently of action dispatch.
@interface FixtureAnchoredClip : TestClip
@property double left, length, trim;
@property BOOL retimed;
@property (copy) NSArray *anchoredItems;
@property (copy) NSURL *fileURL;
@end
@implementation FixtureAnchoredClip
- (NSInteger)anchoredLane { return 0; }
- (id)media { return self; }
- (id)originalMediaRep { return self; }
- (BOOL)hasArtisticRetime { return self.retimed; }
- (CMTimeRange)mediaRange { return CMTimeRangeMake(CMTimeMake(100, 1), CMTimeMake(60, 1)); }
- (CMTimeRange)clippedRange {
    return CMTimeRangeMake(CMTimeMakeWithSeconds(100 + self.trim, 24000), CMTimeMakeWithSeconds(self.length, 24000));
}
@end

static FixtureAnchoredClip *piece(double left, double length, double trim) {
    FixtureAnchoredClip *clip = [FixtureAnchoredClip new];
    clip.left = left;
    clip.length = length;
    clip.trim = trim;
    clip.anchoredItems = @[];
    clip.fileURL = [NSURL fileURLWithPath:@"/Test/Dialogue.wav"];
    return clip;
}

@interface FixtureMarker : NSObject
@property (strong) id anchoredObject;
@property (copy) NSString *displayName;
@end
@implementation FixtureMarker @end

@interface FixtureTimeline : TestTimeline
@property BOOL ignoreSeek, clamp, switchProject, ignoreBlade, ignoreSelection, delayMarker, nilBaseline, ignoreRename;
@property NSUInteger reads;
@property (strong) id otherSequence;
@property (strong) NSMutableArray *splits;
@end
@implementation FixtureTimeline
- (id)sequence { return self.otherSequence ?: self; }
- (SpliceKit_CMTime)frameDuration { return (SpliceKit_CMTime){1, 24, 1, 0}; }
- (void)setPlayheadTime:(SpliceKit_CMTime)time {
    if (self.ignoreSeek) return;
    if (self.clamp) time.value--;
    [super setPlayheadTime:time];
    if (self.switchProject) self.otherSequence = [NSObject new];
}
- (SpliceKit_CMTimeRange)effectiveRangeOfObject:(TestClip *)item {
    FixtureAnchoredClip *c = (id)item;
    return (SpliceKit_CMTimeRange){{llround(c.left * 24), 24, 1, 0}, {llround(c.length * 24000), 24000, 1, 0}};
}
- (void)blade:(id)sender {
    self.blades++;
    if (self.ignoreBlade) return;
    double t = SpliceKit_secondsFromTime(self.playhead);
    FixtureAnchoredClip *c = self.selectedItems.firstObject;
    CHECK(self.selectedItems.count == 1 && c.left < t && t < c.left + c.length);
    NSMutableArray *clips = [self.clips mutableCopy];
    [clips insertObject:piece(t, c.left + c.length - t, c.trim + t - c.left)
                atIndex:[clips indexOfObjectIdenticalTo:c] + 1];
    c.length = t - c.left;
    self.clips = clips;
    [self.splits addObject:@(t)];
}
- (void)selectClipAtPlayhead:(id)sender {
    if (self.ignoreSelection) return;
    double t = SpliceKit_secondsFromTime(self.playhead);
    for (FixtureAnchoredClip *c in self.clips)
        if (t >= c.left && t < c.left + c.length) self.selectedItems = @[c];
}
- (BOOL)actionAddMarkerToAnchoredObject:(id)target isToDo:(BOOL)todo isChapter:(BOOL)chapter
                              withRange:(SpliceKit_CMTimeRange)range error:(NSError **)error {
    [self.targets addObject:target];
    FixtureMarker *m = [FixtureMarker new];
    m.anchoredObject = target;
    if (!self.delayMarker) [self.markers insertObject:m atIndex:0];
    self.lastRange = range;
    return YES;
}
- (NSArray *)markersInTimeRange:(SpliceKit_CMTimeRange)range {
    if (self.nilBaseline && self.reads++ == 0) return nil;
    return self.markers;
}
- (void)actionChangeMarkerDisplayName:(NSString *)name marker:(id)marker error:(NSError **)error {
    self.renamed = marker;
    if (!self.ignoreRename) [marker setDisplayName:name];
}
@end

static FixtureTimeline *editFixture(void) {
    FixtureTimeline *host = [FixtureTimeline new];
    timeline = host;
    host.clips = @[piece(0, 12, 0), piece(12, 3, 20)];
    host.selectedItems = @[host.clips.lastObject];
    host.playhead = (SpliceKit_CMTime){3, 1, 1, 0};
    host.targets = [NSMutableArray array];
    host.markers = [NSMutableArray array];
    host.splits = [NSMutableArray array];
    return host;
}

static void checkTimedEdits(void) {
    FixtureTimeline *host = editFixture();
    host.clips = @[piece(3600, 3, 0), piece(3603, 3, 3)];
    FixtureMarker *old = [FixtureMarker new];
    old.displayName = @"protected";
    old.anchoredObject = host.clips.lastObject;
    [host.markers addObject:old];
    NSArray *markers = @[@{@"time":@3, @"name":@"incoming"}, @{@"time":@6}, @{@"time":@0}];
    NSDictionary *result = SpliceKit_handleBatchAddMarkers(@{@"markers":markers});
    CHECK([result[@"applied"] isEqual:@1] && [host.targets isEqual:@[host.clips.lastObject]]);
    CHECK(host.lastRange.start.value == 3603 * 24 && host.lastRange.duration.value == 1);
    CHECK(host.renamed == host.markers.firstObject && [old.displayName isEqual:@"protected"]);
    CHECK([result[@"status"] isEqual:@"partial"] && [result[@"completedIndices"] isEqual:@[@0]]);
    CHECK([result[@"failedIndex"] isEqual:@1] && [result[@"skippedIndices"] isEqual:@[@2]]);
    for (NSString *mode in @[@"nilBaseline", @"delayMarker", @"ignoreRename"]) {
        host = editFixture();
        [host setValue:@YES forKey:mode];
        old.anchoredObject = host.clips.firstObject;
        [host.markers addObject:old];
        result = SpliceKit_handleBatchAddMarkers(@{@"markers":markers});
        CHECK([result[@"status"] isEqual:@"partial"] && result[@"markers"][0][@"warning"]);
        CHECK([result[@"completedIndices"] count] == 0 && [result[@"applied"] isEqual:@1]);
        CHECK(host.renamed != old && [old.displayName isEqual:@"protected"]);
    }
    puts("PASS incoming marker, project offset, nil and delayed lists, ignored rename and partial indices");

    host = editFixture();
    for (id bad in @[NSNull.null, @"no", @YES, @(-1), @(NAN), @(DBL_MAX)]) {
        NSArray *batch = @[@{@"time":@1}, @{@"time":bad}];
        CHECK(SpliceKit_handleBatchAddMarkers(@{@"markers":batch})[@"error"]);
        CHECK(SpliceKit_handleBladeAtTimes(@{@"times":@[@1, bad]})[@"error"]);
    }
    CHECK(SpliceKit_handleSetRange(@{@"startSeconds":@3, @"endSeconds":@2})[@"error"]);
    CHECK(!host.seeks && !host.blades && !host.targets.count);

    NSArray *batch = @[@{@"type":@"seek", @"seconds":@2}, @{@"action":@"blade"}];
    for (NSString *mode in @[@"refuseSeek", @"ignoreSeek", @"clamp", @"switchProject", @"ignoreBlade"]) {
        host = editFixture();
        [host setValue:@YES forKey:mode];
        NSDictionary *cut = SpliceKit_handleBladeAtTimes(@{@"times":@[@8, @2]});
        CHECK([cut[@"applied"] isEqual:@0] && cut[@"cuts"][0][@"error"]);
        CHECK([cut[@"failedIndex"] isEqual:@1] && [cut[@"skippedIndices"] isEqual:@[@0]]);
        CHECK([cut[@"status"] isEqual:@"error"] && host.clips.count == 2);
        CHECK(host.blades == (host.ignoreBlade ? 1 : 0));
        host = editFixture();
        [host setValue:@YES forKey:mode];
        CHECK(SpliceKit_handleBatchActions(@{@"actions":batch})[@"error"] && host.clips.count == 2);
    }
    host = editFixture();
    CHECK([SpliceKit_handleBatchActions(@{@"actions":batch})[@"executed"] isEqual:@2]);
    CHECK(host.blades == 1 && host.playhead.value == 48 && host.clips.count == 3);
    CHECK(host.selectedItems.firstObject == host.clips.lastObject);
    NSDictionary *cuts = SpliceKit_handleBladeAtTimes(@{@"times":@[@14,@8,@15]});
    CHECK([cuts[@"completedIndices"] isEqual:@[@1,@0]] && [cuts[@"failedIndex"] isEqual:@2]);
    timeline = [TestTimeline new];
    NSDictionary *seek = SpliceKit_handlePlaybackSeek(@{@"seconds":@(1000.999999 / 24000)});
    CHECK([seek[@"verified"] boolValue] && [seek[@"time"][@"seconds"] isEqual:seek[@"actualTime"]]);
    CHECK(timeline.playhead.value == 1001 && timeline.playhead.timescale == 24000);
    puts("PASS thrown, ignored, clamped and switched seeks, ignored split and verified fractional ticks");
}
