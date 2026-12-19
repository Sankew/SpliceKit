// Test the installed callback implementations without creating an NSAlert,
// changing preferences or invoking the real undo manager.
@interface FFAnchoredTransition : FixtureAnchoredClip @end
@implementation FFAnchoredTransition @end
@interface FixtureTransitionAlert : NSObject
@property (copy) NSString *messageText;
@end
@implementation FixtureTransitionAlert
- (BOOL)isKindOfClass:(Class)cls { return cls == NSAlert.class || [super isKindOfClass:cls]; }
@end

static NSString *transitionMode;
static NSUInteger alertCalls, transitionCalls, repairCalls;
static SKTimelineRequest *transitionRequest;

static NSModalResponse fixtureOriginalAlert(id self, SEL cmd) {
    ++alertCalls;
    return NSAlertSecondButtonReturn;
}
static char fixtureMediaAlert(id self, SEL cmd, char *result) {
    ++alertCalls;
    *result = 0;
    if ([transitionMode isEqual:@"switch"]) [(FixtureTimeline *)self setOtherSequence:[NSObject new]];
    if ([transitionMode isEqual:@"expired"]) transitionRequest.cancelled = YES;
    return 0;
}

@interface FixtureTimeline (Transitions) @end
@implementation FixtureTimeline (Transitions)
- (void)undo { ++repairCalls; }
- (void)retimeHold:(id)sender { ++repairCalls; }
- (void)selectAll:(id)sender {
    if (!self.ignoreSelection) self.selectedItems = [transitionMode isEqual:@"subset"] ?
        @[self.clips.firstObject] : self.clips;
}
- (void)addTransition:(id)sender {
    ++transitionCalls;
    if ([@[@"short", @"switch", @"expired"] containsObject:transitionMode]) {
        char result = 1;
        CHECK(!SpliceKit_swizzled_displayTransitionAlert(self,
            NSSelectorFromString(@"displayTransitionAvailableMediaAlertDialog:"), &result) && !result);
        return;
    }
    FixtureAnchoredClip *left = self.clips.firstObject, *right = self.clips.lastObject;
    if ([transitionMode isEqual:@"trim"] || [transitionMode isEqual:@"moved"]) {
        left.length -= 0.5;
        right.left -= 0.5;
        if ([transitionMode isEqual:@"moved"]) right.length += 0.5;
    }
    FFAnchoredTransition *inserted = [FFAnchoredTransition new];
    inserted.left = [transitionMode isEqual:@"elsewhere"] ? 1 : right.left - 0.25;
    inserted.length = 0.5;
    self.clips = @[left, inserted, right];
    if ([transitionMode isEqual:@"trim"] || [transitionMode isEqual:@"other"]) {
        FixtureTransitionAlert *alert = [FixtureTransitionAlert new];
        alert.messageText = [transitionMode isEqual:@"trim"] ? @"Clips were trimmed to create the transition." : @"Unrelated prompt";
        CHECK(SpliceKit_swizzled_NSAlert_runModal(alert, @selector(runModal)) == NSAlertSecondButtonReturn);
    }
}
@end

static FixtureTimeline *transitionHost(NSString *mode) {
    FixtureTimeline *host = twoTargets();
    transitionMode = mode;
    transitionCalls = alertCalls = repairCalls = 0;
    if ([@[@"short", @"switch", @"expired"] containsObject:mode])
        host.clips = @[piece(0, 3, 0), piece(3, 0.25, 3)];
    host.playhead = (SpliceKit_CMTime){3, 1, 1, 0};
    host.selectedItems = @[];
    return host;
}

static void checkTransitionDecisions(void) {
    IMP media = sOrigDisplayTransitionAlert, modal = sOrigNSAlertRunModal;
    sOrigDisplayTransitionAlert = (IMP)fixtureMediaAlert;
    sOrigNSAlertRunModal = (IMP)fixtureOriginalAlert;
    for (id value in @[@NO, @YES, NSNull.null]) {
        NSMutableDictionary *params = [@{@"name":@"Fixture Transition"} mutableCopy];
        if (value != NSNull.null) params[@"freezeExtend"] = value;
        NSNumber *expected = value == NSNull.null ? @YES : value;
        FixtureTimeline *host = transitionHost(@"ok");
        NSDictionary *normal = SpliceKit_handleTransitionsApply(params);
        CHECK([normal[@"status"] isEqual:@"ok"] && [normal[@"freezeExtendRequested"] isEqual:expected]);
        CHECK([normal[@"durationBefore"] isEqual:@6] && [normal[@"durationAfter"] isEqual:@6]);
        CHECK([normal[@"freezeExtended"] isEqual:@NO] && [normal[@"timingChanged"] isEqual:@NO]);
        CHECK(!alertCalls && transitionCalls == 1 && host.clips.count == 3);
        params[@"type"] = @"transition";
        for (NSString *mode in @[@"short", @"switch", @"expired", @"other", @"trim", @"moved", @"elsewhere", @"ok"]) {
            host = transitionHost(mode);
            transitionRequest = [SKTimelineRequest new];
            NSDictionary *batch = SKRunActions(@{@"actions":@[params, @{@"action":@"addMarker"}]},
                [SKTimelineTarget capture], transitionRequest);
            NSDictionary *step = batch[@"receipts"][0];
            BOOL ok = [mode isEqual:@"ok"] || [mode isEqual:@"other"];
            CHECK([step[@"freezeExtendRequested"] isEqual:expected] && [step[@"freezeExtended"] isEqual:@NO]);
            CHECK([batch[@"status"] isEqual:(ok ? @"ok" : @"partial")]);
            CHECK(!sTransitionObservation && transitionCalls == 1 && !repairCalls && !host.seeks);
            CHECK(host.targets.count == (ok ? 1 : 0));
            if (!ok) CHECK([batch[@"failedIndex"] isEqual:@0] && [batch[@"skippedIndices"] isEqual:@[@1]]);
            if ([mode isEqual:@"trim"] || [mode isEqual:@"moved"]) {
                BOOL ripple = [mode isEqual:@"trim"];
                CHECK([step[@"timingChanged"] boolValue] && [step[@"rippleTrimmed"] boolValue] == ripple);
                CHECK([step[@"durationBefore"] isEqual:@6] && [step[@"durationAfter"] isEqual:(ripple ? @5.5 : @6)]);
            }
            if ([@[@"short", @"switch", @"expired", @"trim", @"other"] containsObject:mode]) CHECK(alertCalls == 1);
        }
    }
    for (NSString *name in @[@"addTransition", @"addTransitionToAll"]) {
        for (NSString *method in @[@"timeline.batchActions", @"command.execute"]) {
            for (NSNumber *freeze in @[@NO, @YES]) {
                FixtureTimeline *original = transitionHost(@"ok");
                NSDictionary *step = @{@"type":@"timeline", @"action":name, @"freezeExtend":freeze};
                BOOL batch = [method isEqual:@"timeline.batchActions"];
                NSDictionary *params = batch ? @{@"actions":@[step]} : step;
                NSDictionary *reply = SpliceKit_handleRequest(@{@"method":method, @"params":params})[@"result"];
                CHECK([reply[@"status"] isEqual:@"ok"] && transitionCalls == 1 && !alertCalls && !repairCalls);
                NSDictionary *receipt = batch ? reply[@"receipts"][0] : reply;
                CHECK([receipt[@"freezeExtendRequested"] isEqual:freeze] && [receipt[@"freezeExtended"] isEqual:@NO]);
                CHECK([receipt[@"timingChanged"] isEqual:@NO] && [receipt[@"rippleTrimmed"] isEqual:@NO]);
                CHECK([receipt[@"durationBefore"] isEqual:@6] && [receipt[@"durationAfter"] isEqual:@6]);
                CHECK(original.clips.count == 3 && !original.selectedItems.count);
            }
        }
    }
    FixtureTimeline *host = transitionHost(@"ok");
    CHECK(SpliceKit_handleTransitionsApply(@{@"name":@"Fixture Transition", @"freezeExtend":@0})[@"error"]);
    CHECK(SpliceKit_handleBatchActions(@{@"actions":@[@{@"action":@"addMarker"},
        @{@"type":@"transition", @"name":@"Fixture Transition", @"freezeExtend":@"false"}]})[@"error"]);
    CHECK(!host.targets.count && transitionCalls == 0);
    CHECK([SpliceKit_handleTimelineAction(@{@"action":@"addTransitionToAll"})[@"transitionsAdded"] isEqual:@1]);
    CHECK(host.selectedItems.count == 0);
    host = transitionHost(@"ok");
    host.ignoreSelection = YES;
    CHECK(![SpliceKit_handleTimelineAction(@{@"action":@"addTransitionToAll"})[@"status"] isEqual:@"ok"]);
    CHECK(transitionCalls == 0);
    host = transitionHost(@"subset");
    NSArray *previous = @[host.clips.lastObject];
    host.selectedItems = previous;
    CHECK(![SpliceKit_handleTimelineAction(@{@"action":@"addTransitionToAll"})[@"status"] isEqual:@"ok"]);
    CHECK(!transitionCalls && [host.selectedItems isEqual:previous]);
    host = transitionHost(@"ok");
    timeoutMain = YES;
    CHECK(SpliceKit_handleTransitionsApply(@{@"name":@"Fixture Transition"})[@"error"]);
    timeoutMain = NO;
    deferredMain();
    deferredMain = nil;
    CHECK(!transitionCalls && host.clips.count == 2);
    transitionRequest = nil;
    sOrigDisplayTransitionAlert = media;
    sOrigNSAlertRunModal = modal;
    puts("PASS explicit transition options, unmodified prompt responses, retiming and project changes");
}
