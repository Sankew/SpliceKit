// Drive the production action runner, including its final command dispatch.
// A fake registry keeps this test independent of FCP and NSApplication.
@interface FFEffect : NSObject @end
@implementation FFEffect
+ (NSArray *)userVisibleEffectIDs { return @[@".../Fixture"]; }
+ (NSString *)effectTypeForEffectID:(NSString *)effectID { return @"effect.video"; }
+ (NSString *)displayNameForEffectID:(NSString *)effectID { return @"Fixture"; }
@end
@interface PESelectionManager : NSObject @end
@implementation PESelectionManager
+ (id)defaultSelectionManager { return nil; }
@end
static BOOL displaceEffect, refuseEffect, ignoreSecondSelection;
@interface FFAddEffectCommand : NSObject
@property (copy) NSArray *items;
@end
@implementation FFAddEffectCommand
- (instancetype)initWithEffectID:(NSString *)effectID items:(NSArray *)items {
    if ((self = [super init])) self.items = items;
    CHECK([effectID isEqual:@".../Fixture"]);
    if (displaceEffect) timeline.selectedItems = @[timeline.clips.lastObject];
    return self;
}
- (BOOL)execute {
    CHECK(self.items.count == 1 && SKEditSameItems(self.items, timeline.selectedItems));
    [timeline.targets addObject:self.items.firstObject];
    if (ignoreSecondSelection) ((FixtureTimeline *)timeline).ignoreSelection = YES;
    return !refuseEffect;
}
@end

@interface FixtureTimeline (Corrections) @end
@implementation FixtureTimeline (Corrections)
- (BOOL)addColorBoardEffect:(id)sender {
    CHECK(self.selectedItems.count == 1);
    [self.targets addObject:self.selectedItems.firstObject];
    return YES;
}
@end

@interface FixtureWait : SKTimelineRequest
@property (copy) void (^onWait)(void);
@end
@implementation FixtureWait
- (void)waitForSeconds:(double)seconds { self.onWait(); }
@end

static void checkGuardedActions(void) {
    NSDictionary *capabilities = SpliceKit_handleSystemVersion(@{})[@"capabilities"];
    CHECK(capabilities[@"guardedTimelineActions"] == (__bridge id)kCFBooleanTrue);
    CHECK(capabilities[@"transcriptRevision"] == (__bridge id)kCFBooleanTrue && !capabilities[@"guardedAgentActions"]);
    NSDictionary *select = @{@"action":@"selectClipAtPlayhead"};
    NSDictionary *remove = @{@"action":@"delete"};
    NSDictionary *effect = @{@"type":@"effect", @"name":@"Fixture"};
    NSDictionary *color = @{@"action":@"addColorBoard"};
    FixtureTimeline *host = editFixture();
    host.ignoreSelection = YES;
    CHECK(SpliceKit_handleTimelineAction(select)[@"error"] && host.selectedItems.firstObject == host.clips.lastObject);
    for (NSDictionary *write in @[remove, color, effect]) {
        NSDictionary *stop = SpliceKit_handleBatchActions(@{@"actions":@[select, write]});
        CHECK([stop[@"status"] isEqual:@"error"] && [stop[@"failedIndex"] isEqual:@0]);
        CHECK([stop[@"skippedIndices"] isEqual:@[@1]] && !host.deletions.count && !host.targets.count);
        CHECK(host.selectedItems.firstObject == host.clips.lastObject);
    }
    host.selectedItems = @[host.clips.firstObject];
    CHECK(SpliceKit_handleTimelineAction(select)[@"error"] && host.selectedItems.firstObject == host.clips.firstObject);
    host.ignoreSelection = NO;
    CHECK([SpliceKit_handleTimelineAction(select)[@"verified"] boolValue]);
    for (NSDictionary *bad in @[@{@"action":@"missing"}, @{@"type":@"playback", @"action":@"missing"},
                                 @{@"action":@"delete", @"repeat":@YES}, @{@"action":@"delete", @"repeat":@10001},
                                 @{@"type":@"wait", @"seconds":@6, @"repeat":@2}, @{@"type":@"effect", @"name":@""}])
        CHECK(SpliceKit_handleBatchActions(@{@"actions":@[remove, bad]})[@"error"] && !host.deletions.count);
    NSDictionary *partial = SpliceKit_handleBatchActions(@{@"actions":@[@{@"action":@"delete", @"repeat":@2}, color]});
    CHECK([partial[@"status"] isEqual:@"partial"] && !partial[@"error"] && [partial[@"executed"] isEqual:@0]);
    CHECK([partial[@"failedIndex"] isEqual:@0] && [partial[@"failedRepetition"] isEqual:@1]);
    CHECK([partial[@"receipts"][0][@"completed"] isEqual:@1] && [partial[@"receipts"][0][@"attempted"] isEqual:@2]);
    CHECK([partial[@"skippedIndices"] isEqual:@[@1]] && host.deletions.count == 1 && !host.targets.count);
    host = editFixture();
    host.ignoreDeleteNumber = 1;
    NSDictionary *ignored = SpliceKit_handleBatchActions(@{@"actions":@[select, remove, color]});
    CHECK([ignored[@"receipts"][1][@"uncertain"] boolValue] && [ignored[@"completedIndices"] isEqual:@[@0]]);
    CHECK(host.deletions.count == 1 && host.clips.count == 2 && !host.targets.count);
    for (NSString *event in @[@"project", @"selection", @"time", @"layout", @"expired", @"ok"]) {
        host = editFixture();
        FixtureWait *request = [FixtureWait new];
        __weak FixtureWait *weakRequest = request;
        request.onWait = ^{
            if ([event isEqual:@"project"]) host.otherSequence = [NSObject new];
            if ([event isEqual:@"selection"]) host.selectedItems = @[host.clips.lastObject];
            if ([event isEqual:@"time"]) host.playhead = (SpliceKit_CMTime){4,1,1,0};
            if ([event isEqual:@"layout"]) host.clips = @[piece(0, 15, 0)];
            if ([event isEqual:@"expired"]) weakRequest.cancelled = YES;
        };
        NSDictionary *result = SKRunActions(@{@"actions":@[select, @{@"type":@"wait"}, remove]},
                                            [SKTimelineTarget capture], request);
        BOOL ok = [event isEqual:@"ok"];
        CHECK([result[@"status"] isEqual:(ok ? @"ok" : @"partial")] && host.deletions.count == (ok ? 1 : 0));
        CHECK(ok || ([result[@"failedIndex"] isEqual:@1] && [result[@"skippedIndices"] isEqual:@[@2]]));
    }
    for (NSDictionary *step in @[effect, @{@"type":@"effect", @"effectID":@".../Fixture"}, color]) {
        host = editFixture();
        CHECK(SpliceKit_handleBatchActions(@{@"actions":@[step], @"clipCount":@3})[@"error"] && !host.targets.count);
        NSDictionary *all = SpliceKit_handleBatchActions(@{@"actions":@[step], @"clipCount":@0});
        CHECK([all[@"status"] isEqual:@"ok"] && [all[@"executed"] isEqual:@2] && [host.targets isEqual:host.clips]);
        CHECK([all[@"receipts"] count] == 2 && [all[@"results"][1] isKindOfClass:NSString.class]);
    }
    for (NSString *event in @[@"stale", @"ignored", @"second", @"refused"]) {
        host = editFixture();
        displaceEffect = [event isEqual:@"stale"];
        host.ignoreSelection = [event isEqual:@"ignored"];
        ignoreSecondSelection = [event isEqual:@"second"];
        refuseEffect = [event isEqual:@"refused"];
        NSDictionary *r = SpliceKit_handleBatchActions(@{@"actions":@[effect], @"clipCount":@2});
        CHECK(![r[@"status"] isEqual:@"ok"] && [r[@"failedIndex"] isEqual:@(ignoreSecondSelection ? 1 : 0)]);
        CHECK(host.targets.count == ((ignoreSecondSelection || refuseEffect) ? 1 : 0));
        if (host.targets.count) CHECK(host.targets.firstObject == host.clips.firstObject);
    }
    displaceEffect = refuseEffect = ignoreSecondSelection = NO;
    host = editFixture();
    host.clips = @[piece(3600, 6, 0)];
    host.playhead = (SpliceKit_CMTime){3601, 1, 1, 0};
    host.selectedItems = @[];
    for (NSArray *example in @[@[@"nextFrame", @24, @3602], @[@"nextFrame10", @20, @3606],
                               @[@"prevFrame10", @12, @3601], @[@"prevFrame", @30, @3600]]) {
        NSUInteger prior = host.seeks;
        NSDictionary *r = SpliceKit_handleBatchActions(@{@"actions":@[@{@"type":@"playback", @"action":example[0],
                                                                       @"repeat":example[1]}]});
        CHECK([r[@"status"] isEqual:@"ok"] && host.seeks == prior + 1);
        CHECK([r[@"receipts"][0][@"attempted"] isEqual:example[1]] && [r[@"receipts"][0][@"completed"] isEqual:example[1]]);
        CHECK(SpliceKit_secondsFromTime(host.playhead) == [example[2] doubleValue]);
    }
    for (NSString *event in @[@"project", @"selection", @"expired", @"ok"]) {
        host = editFixture();
        SKTimelineTarget *target = [SKTimelineTarget capture];
        NSString *token = SKIssuePlan(target);
        CHECK(token.length);
        if ([event isEqual:@"project"]) host.otherSequence = [NSObject new];
        if ([event isEqual:@"selection"]) host.selectedItems = @[];
        if ([event isEqual:@"expired"]) target.expires = NSProcessInfo.processInfo.systemUptime - 1;
        NSDictionary *params = @{@"actions":@[effect], @"expectedPlanToken":token};
        BOOL ok = [event isEqual:@"ok"];
        CHECK([SpliceKit_handleBatchActions(params)[@"status"] isEqual:@"ok"] == ok);
        CHECK(SpliceKit_handleBatchActions(params)[@"error"] && host.targets.count == (ok ? 1 : 0));
        CHECK(SpliceKit_handleDetectSceneChanges(@{@"expectedPlanToken":token, @"action":@"markers"})[@"error"]);
    }
    host = editFixture();
    timeoutMain = YES;
    CHECK(SpliceKit_handleBatchActions(@{@"actions":@[effect]})[@"error"]);
    timeoutMain = NO;
    deferredMain();
    deferredMain = nil;
    CHECK(!host.targets.count);
    puts("PASS guarded actions, project-bound plans, repeated receipts, clip traversal and nonzero frame bounds");
}
