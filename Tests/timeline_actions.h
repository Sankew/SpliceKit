// Drive the production action runner, including its final command dispatch.
// A fake registry keeps this test independent of FCP and NSApplication.
#import "../Sources/SpliceKitBridgeMetadata.m"

@interface FFEffect : NSObject @end
@implementation FFEffect
+ (NSArray *)userVisibleEffectIDs { return @[@".../Fixture", @".../FixtureTransition"]; }
+ (NSString *)defaultVideoTransitionEffectID { return @".../FixtureTransition"; }
+ (NSString *)effectTypeForEffectID:(NSString *)effectID {
    return [effectID isEqual:self.defaultVideoTransitionEffectID] ? @"effect.video.transition" : @"effect.video";
}
+ (NSString *)displayNameForEffectID:(NSString *)effectID {
    return [effectID isEqual:self.defaultVideoTransitionEffectID] ? @"Fixture Transition" : @"Fixture";
}
@end
static id selectionManager;
@interface PESelectionManager : NSObject @end
@implementation PESelectionManager
+ (id)defaultSelectionManager { return selectionManager; }
- (id)timelineContext { return self; }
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
- (void)toggleSkimming:(id)sender { ++self.skimmingChanges; }
- (void)toggleSelectedEffectsOff:(id)sender {
    FixtureAnchoredClip *clip = self.selectedItems.firstObject;
    [self.targets addObject:clip];
    if (!self.ignoreBypass) clip.selectedEffectsOff = !clip.selectedEffectsOff;
    if (self.changeBypassSelection) self.selectedItems = @[];
}
- (BOOL)toggleAllColorCorrectionOff:(id)sender {
    FixtureAnchoredClip *clip = self.selectedItems.firstObject;
    [self.targets addObject:clip];
    if (!self.ignoreBypass) clip.allColorCorrectionOff = !clip.allColorCorrectionOff;
    if (self.changeBypassSelection) self.selectedItems = @[];
    return YES;
}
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

// Final Cut Pro 12.4 and 13 list the primary item under the playhead in
// selectedRangesOrItems while nothing is selected. A range is an NSValue here.
@interface FixturePlayheadTimeline : FixtureTimeline
@property (strong) id rangeEntry, topmost;
@end
@implementation FixturePlayheadTimeline
- (void)selectClipAtPlayhead:(id)sender {
    if (self.topmost) self.selectedItems = @[self.topmost];
    else [super selectClipAtPlayhead:sender];
}
- (NSArray *)selectedRangesOrItems {
    if (self.rangeEntry) return @[self.rangeEntry];
    if (self.selectedItems.count) return self.selectedItems;
    double t = SpliceKit_secondsFromTime(self.playhead);
    for (FixtureAnchoredClip *c in self.clips)
        if (t >= c.left && t < c.left + c.length) return @[c];
    return @[];
}
@end

@interface FixtureConnectedStoryline : FixtureAnchoredClip
@property (copy) NSArray *containedItems;
@end
@implementation FixtureConnectedStoryline @end

static FixturePlayheadTimeline *playheadFixture(void) {
    FixturePlayheadTimeline *host = [FixturePlayheadTimeline new];
    timeline = host;
    host.clips = @[piece(0, 12, 0), piece(12, 3, 20)];
    host.selectedItems = @[];
    host.playhead = (SpliceKit_CMTime){3, 1, 1, 0};
    host.targets = [NSMutableArray array];
    host.markers = [NSMutableArray array];
    host.splits = [NSMutableArray array];
    host.deletions = [NSMutableArray array];
    host.audioTracks = 1;
    return host;
}

static void checkImplicitPlayheadItem(void) {
    NSValue *range = [NSValue valueWithCMTimeRange:CMTimeRangeMake(CMTimeMake(1, 1), CMTimeMake(2, 1))];
    FixturePlayheadTimeline *host = playheadFixture();
    SpliceKitEditSession *edit = [FixtureEdit capture];
    CHECK(edit && [[edit selectedRanges] isEqual:@[]] && [edit selectionIsItems:@[]]);
    host.rangeEntry = range;
    CHECK([[edit selectedRanges] isEqual:@[range]] && ![edit selectionIsItems:@[]]);
    host.rangeEntry = host.clips.lastObject;
    CHECK([edit selectedRanges].count == 1 && ![edit selectionIsItems:@[]]);
    host.rangeEntry = nil;
    host.selectedItems = @[host.clips.lastObject];
    CHECK([edit selectionIsItems:@[host.clips.lastObject]] && ![edit selectionIsItems:@[]]);
    host.selectedItems = @[];
    // At an edit point either neighbour may be reported.
    host.playhead = (SpliceKit_CMTime){12, 1, 1, 0};
    host.rangeEntry = host.clips.firstObject;
    CHECK([[edit selectedRanges] isEqual:@[]] && [edit selectionIsItems:@[]]);
    host.rangeEntry = nil;
    CHECK([[edit selectedRanges] isEqual:@[]] && [edit selectionIsItems:@[]]);

    NSArray *mark = @[@{@"action":@"selectClipAtPlayhead"}, @{@"action":@"addMarker"}];
    host = playheadFixture();
    NSDictionary *marked = SpliceKit_handleBatchActions(@{@"actions":mark});
    CHECK([marked[@"status"] isEqual:@"ok"] && [marked[@"executed"] isEqual:@2]);
    CHECK(host.targets.count == 1 && host.targets.firstObject == host.clips.firstObject);
    host = playheadFixture();
    CHECK([SpliceKit_handleTimelineAction(@{@"action":@"selectClipAtPlayhead"})[@"verified"] boolValue]);
    CHECK(host.selectedItems.count == 1 && host.selectedItems.firstObject == host.clips.firstObject);
    host = playheadFixture();
    NSDictionary *cut = SpliceKit_handleBladeAtTimes(@{@"times":@[@2]});
    CHECK([cut[@"status"] isEqual:@"ok"] && [cut[@"applied"] isEqual:@1] && host.clips.count == 3);
    CHECK([host.splits isEqual:@[@2]] && !host.selectedItems.count);

    host = playheadFixture();
    host.rangeEntry = range;
    NSDictionary *refused = SpliceKit_handleBatchActions(@{@"actions":mark});
    CHECK(![refused[@"status"] isEqual:@"ok"] && !host.targets.count && !host.selectedItems.count);
    CHECK(SpliceKit_handleBladeAtTimes(@{@"times":@[@2]})[@"cuts"][0][@"error"] && !host.blades);
    puts("PASS an empty selection ignores only the implicit playhead item and still refuses a range");

    // B-roll over the storyline: Final Cut reports it, and its own select picks it.
    for (NSNumber *nested in @[@NO, @YES]) {
        host = playheadFixture();
        FixtureAnchoredClip *broll = piece(1, 4, 0);
        FixtureConnectedStoryline *storyline = [FixtureConnectedStoryline new];
        storyline.containedItems = @[broll];
        [(FixtureAnchoredClip *)host.clips.firstObject setAnchoredItems: @[nested.boolValue ? storyline : broll]];
        host.rangeEntry = broll;
        host.topmost = broll;
        edit = [FixtureEdit capture];
        CHECK([[edit selectedRanges] isEqual:@[]] && [edit selectionIsItems:@[]]);
        host.playhead = (SpliceKit_CMTime){8, 1, 1, 0};
        CHECK([edit selectedRanges].count == 1);
        host.playhead = (SpliceKit_CMTime){3, 1, 1, 0};
        host.rangeEntry = nil;
        CHECK([SpliceKit_handleTimelineAction(@{@"action":@"selectClipAtPlayhead"})[@"verified"] boolValue]);
        CHECK(host.selectedItems.count == 1 && host.selectedItems.firstObject == host.clips.firstObject);
    }
    puts("PASS a clip connected above the storyline does not block or redirect storyline edits");
}

// Final Cut Pro crashed when undo ran inside a dialog's modal loop.
@interface FixtureUndoHost : NSObject <NSApplicationDelegate>
@property (strong) NSUndoManager *undoManager;
@property NSInteger value;
@end
@implementation FixtureUndoHost
- (id)_targetLibrary { return self; }
- (id)libraryDocument { return self; }
- (void)change:(NSNumber *)value {
    [self.undoManager registerUndoWithTarget:self selector:@selector(change:) object:@(self.value)];
    self.value = value.integerValue;
}
@end

@interface FixtureSavePanel : NSSavePanel
@property NSInteger cancels, closes;
@end
@implementation FixtureSavePanel
- (void)cancel:(id)sender { self.cancels++; }
- (void)performClose:(id)sender { self.closes++; }
@end

static NSWindow *fixtureModal;
static NSWindow *fixtureModalWindow(id app, SEL selector) { return fixtureModal; }

static void checkDialogBlocksEditing(void) {
    NSApplication *app = NSApplication.sharedApplication;
    id<NSApplicationDelegate> priorDelegate = app.delegate;
    FixtureUndoHost *undo = [FixtureUndoHost new];
    undo.undoManager = [NSUndoManager new];
    undo.undoManager.groupsByEvent = NO;
    app.delegate = undo;
    Method modal = class_getInstanceMethod(NSApplication.class, @selector(modalWindow));
    IMP original = method_setImplementation(modal, (IMP)fixtureModalWindow);
    [undo.undoManager beginUndoGrouping];
    [undo change:@1];
    [undo.undoManager endUndoGrouping];

    FixturePlayheadTimeline *host = playheadFixture();
    fixtureModal = [NSWindow new];
    for (NSString *action in @[@"undo", @"redo", @"selectClipAtPlayhead", @"addMarker"])
        CHECK([SpliceKit_handleTimelineAction(@{@"action":action})[@"error"] hasPrefix:@"A dialog is open"]);
    CHECK([SpliceKit_handleDirectTimelineAction(@{@"selector":@"addMarker:"})[@"error"] hasPrefix:@"A dialog is open"]);
    for (NSString *action in @[@"undo", @"addMarker"])
        CHECK([SpliceKit_handleBatchActions(@{@"actions":@[@{@"action":action}]})[@"lastError"] hasPrefix:@"A dialog is open"]);
    // The dispatcher covers every editing method, including ones without a check of their own.
    for (NSString *method in @[@"timeline.batchActions", @"timeline.beginEdit", @"timeline.addMarkers", @"spine.reorder",
                               @"captions.cleanup", @"captions.generate", @"menu.execute"]) {
        NSDictionary *params = [method isEqual:@"timeline.batchActions"] ? @{@"actions":@[@{@"action":@"undo"}]} :
            [method isEqual:@"timeline.addMarkers"] ? @{@"markers":@[@{@"time":@1, @"name":@"x"}]} :
            [method isEqual:@"spine.reorder"] ? @{@"order":@[@1, @0]} :
            [method isEqual:@"menu.execute"] ? @{@"menuPath":@[@"Edit", @"Undo"]} : @{};
        NSDictionary *refusal = SpliceKit_handleRequest(@{@"method":method, @"params":params});
        if (![refusal[@"error"][@"message"] hasPrefix:@"A dialog is open"]) NSLog(@"%@ -> %@", method, refusal);
        CHECK([refusal[@"error"][@"message"] hasPrefix:@"A dialog is open"]);
    }
    CHECK(undo.value == 1 && !host.selectedItems.count && !host.targets.count);

    // A save panel has no buttons in this process. Closing it would strand the modal loop.
    FixtureSavePanel *panel = [FixtureSavePanel new];
    fixtureModal = panel;
    CHECK([SpliceKit_handleDialogDismiss(@{@"action":@"cancel"})[@"status"] isEqual:@"ok"]);
    CHECK(panel.cancels == 1 && !panel.closes);

    // The same request works again once the dialog closes.
    fixtureModal = nil;
    CHECK([SpliceKit_handleTimelineAction(@{@"action":@"undo"})[@"status"] isEqual:@"ok"] && undo.value == 0);
    CHECK([SpliceKit_handleTimelineAction(@{@"action":@"redo"})[@"status"] isEqual:@"ok"] && undo.value == 1);
    method_setImplementation(modal, original);
    app.delegate = priorDelegate;
    puts("PASS an open dialog blocks undo, redo and timeline edits without touching the project");
}

static void checkGuardedActions(void) {
    checkDialogBlocksEditing();
    checkImplicitPlayheadItem();
    NSDictionary *capabilities = SpliceKit_handleSystemVersion(@{})[@"capabilities"];
    // Uptime belongs to this process, not the Mac.
    CHECK([SpliceKit_handleSystemVersion(@{})[@"process_uptime_seconds"] intValue] < 600);
    CHECK(capabilities[@"guardedTimelineActions"] == (__bridge id)kCFBooleanTrue);
    CHECK(capabilities[@"guardedTimelineActionsV2"] == (__bridge id)kCFBooleanTrue);
    CHECK(capabilities[@"transcriptRevision"] == (__bridge id)kCFBooleanTrue);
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
    CHECK([SKActionFailureSummary(partial) containsString:@"Step 1 stopped at repetition 2"]);
    CHECK([SKActionFailureSummary(partial) containsString:@"1 repetition(s) confirmed, 2 attempted"]);
    host = editFixture();
    host.ignoreDeleteNumber = 1;
    NSDictionary *ignored = SpliceKit_handleBatchActions(@{@"actions":@[select, remove, color]});
    CHECK([ignored[@"receipts"][1][@"uncertain"] boolValue] && [ignored[@"completedIndices"] isEqual:@[@0]]);
    CHECK(host.deletions.count == 1 && host.clips.count == 2 && !host.targets.count);
    host = editFixture();
    host.loseMarkerReceiptOnCall = 2;
    NSDictionary *wire = SpliceKit_handleRequest(@{@"method":@"timeline.batchActions",
        @"params":@{@"actions":@[@{@"action":@"addMarker", @"repeat":@3}, remove]}});
    CHECK(!wire[@"error"] && [wire[@"result"][@"status"] isEqual:@"partial"]);
    CHECK([wire[@"result"][@"receipts"][0][@"uncertain"] boolValue] &&
          [wire[@"result"][@"receipts"][0][@"completed"] isEqual:@1]);
    CHECK([wire[@"result"][@"failedRepetition"] isEqual:@1] && host.markers.count == 2 && !host.deletions.count);
    CHECK([SKActionFailureSummary(wire[@"result"]) containsString:@"may have changed"]);
    host = editFixture();
    host.selectedItems = @[piece(0, 12, 0)];
    CHECK(SpliceKit_handleBatchActions(@{@"actions":@[color]})[@"error"] && !host.targets.count);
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

// Exercise the same dispatchers used by the local Gemma tool and by a new
// JSON-RPC connection from the generated Apple Intelligence+ helper.
static NSDictionary *agentCall(BOOL external, NSString *token, NSString *method, NSDictionary *params) {
    NSDictionary *request = @{@"jsonrpc":@"2.0", @"id":@1, @"method":method, @"params":params, @"agentToken":token};
    if (!external) return SpliceKit_handleRequest(request);
    FILE *stream = tmpfile();
    CHECK(stream);
    NSData *json = [NSJSONSerialization dataWithJSONObject:request options:0 error:nil];
    CHECK(fwrite(json.bytes, 1, json.length, stream) == json.length);
    fputc('\n', stream);
    rewind(stream);
    NSDictionary *error = nil;
    NSDictionary *decoded = SpliceKit_readRequest(stream, &error);
    fclose(stream);
    CHECK(!error && [decoded[@"agentToken"] isEqual:token]);
    return SpliceKit_handleSessionRequest(decoded, [SKMixerSession new]);
}

static FixtureTimeline *twoTargets(void) {
    FixtureTimeline *host = editFixture();
    host.clips = @[piece(0, 3, 0), piece(3, 3, 3)];
    host.selectedItems = @[host.clips.firstObject];
    host.playhead = (SpliceKit_CMTime){1, 1, 1, 0};
    return host;
}

static void checkCommandAlias(void) {
    for (NSNumber *typed in @[@NO, @YES]) {
        FixtureTimeline *host = twoTargets();
        host.clips = @[piece(0, 10, 0), piece(10, 3, 10)];
        id selected = host.clips.firstObject;
        host.selectedItems = @[selected];
        NSMutableDictionary *params = [@{@"action":@"delete"} mutableCopy];
        if (typed.boolValue) params[@"type"] = @"timeline";
        NSDictionary *request = @{@"method":@"command.execute", @"params":params};
        // Even the routine main-thread dialog dismissal must be unreachable.
        timeoutMain = YES;
        for (NSDictionary *extra in @[@{@"start":@2, @"end":@4}, @{@"start":@2, @"end":@4, @"dry_run":@YES},
                                     @{@"start":@2, @"async":@YES}, @{@"range":@{@"end":@4}},
                                     @{@"repeat":@2}, @{@"dry_run":@1}, @{@"freezeExtend":@NO}]) {
            NSMutableDictionary *bad = [params mutableCopy];
            [bad addEntriesFromDictionary:extra];
            CHECK([SpliceKit_handleRequest(@{@"method":@"command.execute", @"params":bad})[@"error"][@"code"]
                isEqual:@(-32602)]);
        }
        CHECK(SpliceKit_handleRequest(@{@"method":@"command.execute", @"params":params, @"end":@4})[@"error"]);
        CHECK(!deferredMain && !host.deletions.count);
        timeoutMain = NO;
        params[@"dry_run"] = @YES;
        params[@"repeat"] = @1;
        NSDictionary *preview = SpliceKit_handleRequest(request)[@"result"];
        CHECK([preview[@"dry_run"] isEqual:@YES] && [preview[@"would_fire"] isEqual:@YES]);
        CHECK([preview[@"requires_selection"] isEqual:@YES] && host.selectedItems.firstObject == selected);
        host.selectedItems = @[];
        CHECK([SpliceKit_handleRequest(request)[@"result"][@"would_fire"] isEqual:@NO]);
        host.selectedItems = @[selected];
        CHECK(!host.deletions.count && host.clips.count == 2);
        params[@"dry_run"] = @NO;
        CHECK([SpliceKit_handleRequest(request)[@"result"][@"status"] isEqual:@"ok"]);
        CHECK([host.deletions isEqual:@[@[@0, @10]]] && host.clips.count == 1);
    }
    FixtureTimeline *host = twoTargets();
    id selection = host.selectedItems.firstObject;
    timeoutMain = YES;
    for (NSString *method in @[@"command.execute", @"timeline.action"]) {
        for (NSString *members in @[@"\"action\":\"copy\",\"action\":\"delete\"",
                                     @"\"action\":\"copy\",\"\\u0061ction\":\"delete\"",
                                     @"\"action\":\"delete\",\"dry_run\":true,\"dry_\\u0072un\":false",
                                     @"\"action\":\"delete\",\"range\":{\"end\":4,\"\\u0065nd\":9}",
                                     @"\"action\":\"copy\"},\"p\\u0061rams\":{\"action\":\"delete\""]) {
            FILE *stream = tmpfile();
            CHECK(stream && fprintf(stream, "{\"method\":\"%s\",\"params\":{%s}}\n",
                                    method.UTF8String, members.UTF8String) > 0);
            rewind(stream);
            NSDictionary *error = nil;
            CHECK(!SpliceKit_readRequest(stream, &error) && [error[@"code"] isEqual:@(-32600)]);
            fclose(stream);
        }
        CHECK(SpliceKit_handleRequest(@{@"method":method, @"params":@{@"action":@"delete"}, @"start":@2})[@"error"]);
        CHECK(!deferredMain && !host.deletions.count && !host.targets.count && host.selectedItems.firstObject == selection);
    }
    timeoutMain = NO;
    NSDictionary *playback = SpliceKit_handleRequest(@{@"method":@"command.execute",
        @"params":@{@"action":@"playPause", @"type":@"playback"}})[@"result"];
    CHECK([playback[@"paletteType"] isEqual:@"playback"] && [playback[@"paletteAction"] isEqual:@"playPause"]);
    puts("PASS command alias preserves previews and rejects delete bounds, duplicate fields and invalid options");
}

static void checkBatchFields(void) {
    NSDictionary *remove = @{@"action":@"delete"}, *select = @{@"action":@"selectClipAtPlayhead"};
    NSDictionary *ranged = @{@"type":@"timeline", @"action":@"delete", @"start":@2, @"end":@4};
    NSDictionary *nested = @{@"type":@"repeat_pattern", @"count":@2, @"actions":@[remove, ranged]};
    NSArray *badSteps = @[ranged, nested, @{@"action":@"delete", @"range":@[@2,@4]},
        @{@"action":@"delete", @"actions":@[select]}, @{@"action":@"delete", @"seconds":@2},
        @{@"action":@"delete", @"freezeExtend":@NO}, @{@"type":@"playback", @"action":@"nextFrame", @"start":@0},
        @{@"type":@"wait", @"action":@"delete"}, @{@"type":@"seek", @"seconds":@1, @"action":@"delete"},
        @{@"type":@"effect", @"name":@"Blur", @"effectID":@"other"},
        @{@"type":@"transition", @"name":@"Flow", @"freeze_extend":@NO}];
    FixtureTimeline *host = twoTargets();
    host.clips = @[piece(0, 10, 0), piece(10, 3, 10)];
    host.selectedItems = @[host.clips.firstObject];
    id selected = host.selectedItems.firstObject;
    CHECK(SpliceKit_handleTimelineAction(ranged)[@"error"]);
    CHECK(SpliceKit_handleRequest(@{@"method":@"timeline.action", @"params":remove, @"end":@4})[@"error"]);
    CHECK(SpliceKit_handleBatchActions(@{@"actions":@[remove], @"start":@1})[@"error"]);
    for (NSDictionary *bad in badSteps) {
        NSDictionary *params = @{@"actions":@[remove, bad]};
        CHECK(SpliceKit_handleBatchActions(params)[@"error"]);
        CHECK(SpliceKit_handleRequest(@{@"method":@"timeline.batchActions", @"params":params})[@"error"]);
        CHECK(SKValidateStandardPlan(@[remove, bad]));
        for (NSNumber *external in @[@NO, @YES]) {
            NSString *token = SpliceKit_beginAgentActions();
            CHECK(agentCall(external.boolValue, token, @"timeline.batchActions", params)[@"error"]);
            CHECK(agentCall(external.boolValue, token, @"timeline.action", remove)[@"error"]);
            CHECK(SpliceKit_endAgentActions(token));
        }
    }
    CHECK(host.selectedItems.firstObject == selected && host.clips.count == 2 && !host.deletions.count && !host.seeks);
    for (NSNumber *external in @[@NO, @YES]) {
        for (id malformed in @[NSNull.null, @{@"start":@2, @"end":@4}]) {
            NSString *token = SpliceKit_beginAgentActions();
            NSDictionary *params = @{@"actions":@[remove], @"async":malformed};
            CHECK(agentCall(external.boolValue, token, @"timeline.batchActions", params)[@"error"]);
            CHECK(agentCall(external.boolValue, token, @"timeline.action", remove)[@"error"]);
            CHECK(SpliceKit_endAgentActions(token) && !host.deletions.count && !host.seeks);
        }
        for (NSDictionary *step in @[ranged, @{@"type":@"seek", @"action":@"delete"}]) {
            NSString *token = SpliceKit_beginAgentActions();
            CHECK(agentCall(external.boolValue, token, @"timeline.action", step)[@"error"] && !host.deletions.count);
            CHECK(SpliceKit_endAgentActions(token));
        }
    }
    // Duplicates at the wire, the MLX arguments string and its nested
    // action string must fail even when the last value alone would be valid.
    NSDictionary *methods = @{@"batch":@"timeline.batchActions", @"single":@"timeline.action"};
    NSDictionary *first = @{@"function":@{@"name":@"single", @"arguments":remove}};
    for (NSString *bad in @[@"[{\"action\":\"cut\",\"action\":\"delete\"}]",
            @"[{\"action\":\"cut\",\"\\u0061ction\":\"delete\"}]",
            @"[{\"type\":\"seek\",\"type\":\"timeline\",\"action\":\"delete\"}]",
            @"[{\"action\":\"delete\",\"repeat\":0,\"repeat\":1}]"]) {
        NSDictionary *call = @{@"function":@{@"name":@"batch", @"arguments":@{@"actions":bad}}};
        CHECK(!SKPreflightToolArguments(@[first, call], methods));
        for (NSString *suffix in @[@"", @",\"agentToken\":\"fixture\""]) {
            NSString *line = [NSString stringWithFormat:@"{\"method\":\"timeline.batchActions\",\"params\":{\"actions\":%@}%@}\n", bad, suffix];
            FILE *stream = tmpfile();
            CHECK(stream && fputs(line.UTF8String, stream) >= 0);
            rewind(stream);
            NSDictionary *error = nil;
            CHECK(!SpliceKit_readRequest(stream, &error) && [error[@"code"] isEqual:@(-32600)]);
            fclose(stream);
        }
    }
    CHECK(!SKPreflightToolArguments(@[first, @{@"function":@{@"name":@"single", @"arguments":ranged}}], methods));
    CHECK(!SKPreflightToolArguments(@[first, @{@"function":@{@"name":@"single",
        @"arguments":@"{\"action\":\"cut\",\"action\":\"delete\"}"}}], methods));
    CHECK(!SKParseActionJSON([@"{\"a\":{},\"a\":{}}" dataUsingEncoding:NSUTF8StringEncoding]));
    CHECK(!SKValidateStandardPlan(@[@{@"type":@"effect", @"effectID":@"fx:1"}]));
    CHECK(!SKValidateActions(@[@{@"action":@"addTransition", @"freezeExtend":@NO}], nil));
    NSString *ordinary = @"[{\"action\":\"selectClipAtPlayhead\"},{\"action\":\"delete\"}]";
    NSDictionary *call = @{@"function":@{@"name":@"batch", @"arguments":@{@"actions":ordinary}}};
    NSArray *args = SKPreflightToolArguments(@[call], methods);
    CHECK([args.firstObject[@"actions"] isEqual:@[select, remove]] && !host.deletions.count);
    CHECK([SpliceKit_handleBatchActions(args.firstObject)[@"executed"] isEqual:@2]);
    CHECK([host.deletions isEqual:@[@[@0,@10]]]);
    for (NSNumber *external in @[@NO, @YES]) {
        host = twoTargets();
        NSString *token = SpliceKit_beginAgentActions();
        CHECK([agentCall(external.boolValue, token, @"timeline.batchActions", args.firstObject)[@"result"][@"executed"] isEqual:@2]);
        CHECK(!SpliceKit_endAgentActions(token) && [host.deletions isEqual:@[@[@0,@3]]]);
    }
    puts("PASS full action preflight, nested and duplicate fields, both agent transports and ordinary selection deletion");
}

static void checkGemmaEffectList(void) {
    NSDictionary *methods = SpliceKit_gemmaToolBridgeMap();
    CHECK([methods[@"apply_effect"] isEqual:@"effects.apply"]);
    NSDictionary *marker = @{@"function":@{@"name":@"timeline_action", @"arguments":@{@"action":@"addMarker"}}};
    NSArray *bad = @[@{@"name":@"Other", @"effectID":@".../Fixture"}, @{}, @{@"effectID":@42},
                     @{@"name":@" "}, @{@"name":NSNull.null}, @{@"name":@"Fixture", @"repeat":@2},
                     @{@"name":@"Fixture", @"target":@"other"}, @{@"effectID":@".../Fixture", @"type":@"effect"}];
    for (NSNumber *external in @[@NO, @YES]) {
        for (NSDictionary *params in bad) {
            FixtureTimeline *host = twoTargets();
            NSDictionary *tail = @{@"function":@{@"name":@"apply_effect", @"arguments":params}};
            CHECK(!SKPreflightToolArguments(@[marker, tail], methods));
            NSString *token = SpliceKit_beginAgentActions();
            CHECK(agentCall(external.boolValue, token, @"effects.apply", params)[@"error"]);
            CHECK(SpliceKit_endAgentActions(token) && !host.markers.count && !host.targets.count);
        }
        for (id valid in @[@{@"name":@"Fixture"}, @"{\"effectID\":\".../Fixture\"}"]) {
            FixtureTimeline *host = twoTargets();
            id selected = host.selectedItems.firstObject;
            NSDictionary *tail = @{@"function":@{@"name":@"apply_effect", @"arguments":valid}};
            NSArray *calls = @[marker, tail];
            NSArray *arguments = SKPreflightToolArguments(calls, methods);
            CHECK(arguments.count == 2);
            NSString *token = SpliceKit_beginAgentActions();
            for (NSUInteger i = 0; i < calls.count; ++i) {
                NSString *method = methods[calls[i][@"function"][@"name"]];
                CHECK([agentCall(external.boolValue, token, method, arguments[i])[@"result"][@"status"] isEqual:@"ok"]);
            }
            CHECK(!SpliceKit_endAgentActions(token) && host.markers.count == 1 && host.targets.count == 2);
            CHECK(host.targets.lastObject == selected && host.selectedItems.firstObject == selected);
        }
    }
    for (NSDictionary *tail in @[
            @{@"function":@{@"name":@"apply_effect", @"arguments":@"{\"name\":\"A\",\"name\":\"Fixture\"}"}},
            @{@"function":@{@"name":@"apply_effect", @"arguments":@{@"name":@"Fixture"}, @"effectID":@"other"}},
            @{@"function":@{@"name":@"apply_effect", @"arguments":@{@"name":@"Fixture"}}, @"target":@"other"}])
        CHECK(!SKPreflightToolArguments(@[marker, tail], methods));
    puts("PASS Gemma effect tails validate before a marker and both agent routes preserve a verified selection");
}

static void checkBypassActions(void) {
    NSDictionary *seek = @{@"type":@"seek", @"seconds":@4}, *skim = @{@"action":@"toggleSkimming"};
    NSDictionary *select = @{@"action":@"selectClipAtPlayhead"};
    for (NSString *action in @[@"toggleSelectedEffectsOff", @"toggleAllColorOff"]) {
        NSDictionary *toggle = @{@"action":action};
        BOOL color = [action isEqual:@"toggleAllColorOff"];
        for (NSNumber *external in @[@NO, @YES]) {
            for (NSString *mode in @[@"one", @"separate", @"single", @"select", @"ignored"]) {
                FixtureTimeline *host = twoTargets();
                FixtureAnchoredClip *a = host.clips.firstObject, *b = host.clips.lastObject;
                NSString *token = SpliceKit_beginAgentActions();
                BOOL ok = [mode isEqual:@"select"];
                host.ignoreSelection = [mode isEqual:@"ignored"];
                NSDictionary *reply;
                if ([mode isEqual:@"one"]) {
                    reply = agentCall(external.boolValue, token, @"timeline.batchActions", @{@"actions":@[seek, skim, toggle]});
                } else {
                    CHECK(agentCall(external.boolValue, token, @"playback.seekToTime", @{@"seconds":@4})[@"result"]);
                    CHECK(agentCall(external.boolValue, token, @"timeline.action", skim)[@"result"]);
                    if ([mode isEqual:@"single"]) reply = agentCall(external.boolValue, token, @"timeline.action", toggle);
                    else reply = agentCall(external.boolValue, token, @"timeline.batchActions",
                        @{@"actions":ok || host.ignoreSelection ? @[select, toggle] : @[toggle]});
                }
                CHECK((reply[@"error"] == nil) == ok && (SpliceKit_endAgentActions(token) == nil) == ok);
                CHECK(host.skimmingChanges == 1 && !a.selectedEffectsOff && !a.allColorCorrectionOff);
                CHECK(host.targets.count == (ok ? 1 : 0) && (!ok || host.targets.firstObject == b));
                CHECK(b.selectedEffectsOff == (ok && !color) && b.allColorCorrectionOff == (ok && color));
            }
        }
        FixtureTimeline *host = twoTargets();
        NSDictionary *result = SpliceKit_handleBatchActions(@{@"actions":@[seek, skim, toggle]});
        CHECK([result[@"failedIndex"] isEqual:@2] && [result[@"completedIndices"] isEqual:@[@0, @1]]);
        CHECK(!host.targets.count && host.skimmingChanges == 1);
        host = twoTargets();
        host.selectedItems = @[];
        CHECK(SpliceKit_handleTimelineAction(toggle)[@"error"] && !host.targets.count);
        host = twoTargets();
        FixtureAnchoredClip *a = host.clips.firstObject;
        a.missingMetadata = color ? @"allColorCorrectionOff" : @"selectedEffectsOff";
        CHECK(SpliceKit_handleTimelineAction(toggle)[@"error"] && !host.targets.count);
        a.missingMetadata = nil;
        CHECK([SpliceKit_handleTimelineAction(toggle)[@"verified"] boolValue] && host.targets.firstObject == a);
        for (NSString *fault in @[@"ignoreBypass", @"changeBypassSelection"]) {
            host = twoTargets();
            [host setValue:@YES forKey:fault];
            result = SpliceKit_handleBatchActions(@{@"actions":@[toggle, @{@"action":@"delete"}]});
            CHECK([result[@"status"] isEqual:@"partial"] && [result[@"receipts"][0][@"uncertain"] boolValue]);
            CHECK(host.targets.count == 1 && !host.deletions.count);
        }
    }
    puts("PASS effect and color bypass require renewed selection and readback, skimming remains independent");
}

static void checkNavigationBeforeWrite(void) {
    NSDictionary *seek = @{@"type":@"seek", @"seconds":@4};
    NSDictionary *select = @{@"action":@"selectClipAtPlayhead"}, *remove = @{@"action":@"delete"};
    for (NSNumber *transport in @[@NO, @YES]) {
        BOOL external = transport.boolValue;
        for (NSString *event in @[@"direct", @"split", @"combined", @"ignored", @"select"]) {
            FixtureTimeline *host = twoTargets();
            id a = host.clips.firstObject;
            host.ignoreSelection = [event isEqual:@"ignored"];
            NSString *token = SpliceKit_beginAgentActions();
            BOOL combined = [event isEqual:@"combined"], ok = [event isEqual:@"select"];
            if (!combined) CHECK(agentCall(external, token, @"playback.seekToTime", @{@"seconds":@4})[@"result"]);
            NSArray *steps = combined ? @[seek, remove] : (ok || host.ignoreSelection ? @[select, remove] : @[remove]);
            NSDictionary *response = [event isEqual:@"direct"] ? agentCall(external, token, @"timeline.action", remove) :
                agentCall(external, token, @"timeline.batchActions", @{@"actions":steps});
            CHECK((response[@"error"] == nil) == ok && host.clips.firstObject == a);
            CHECK((SpliceKit_endAgentActions(token) == nil) == ok);
            if (ok) CHECK([host.deletions isEqual:@[@[@3, @6]]] && host.clips.count == 1);
            else CHECK(!host.deletions.count && host.clips.count == 2);
        }
    }
    for (NSDictionary *navigation in @[seek, @{@"action":@"nextEdit"},
            @{@"type":@"playback", @"action":@"nextFrame", @"repeat":@72}]) {
        for (NSDictionary *write in @[remove, @{@"action":@"addColorBoard"}, @{@"action":@"cut"},
                                       @{@"action":@"retimeSlow50"}, @{@"action":@"disable"}]) {
            FixtureTimeline *host = twoTargets();
            NSDictionary *r = SpliceKit_executePalettePlan(SpliceKit_capturePalettePlan(),
                @[navigation, @{@"type":@"wait", @"seconds":@0}, write]);
            CHECK([r[@"failedIndex"] isEqual:@2] && [r[@"lastError"] containsString:@"Select the intended clip"]);
            CHECK(!host.targets.count && !host.deletions.count && host.clips.count == 2);
        }
    }
    FixtureTimeline *host = twoTargets();
    CHECK([SpliceKit_handleBatchActions(@{@"actions":@[remove]})[@"status"] isEqual:@"ok"]);
    CHECK([host.deletions isEqual:@[@[@0, @3]]]);
    puts("PASS stale selection blocked across agent transports, waits, batches and explicit selection controls");
}

static NSDictionary *inferStandard(NSString *query, NSString *json) {
    fixtureModelOutput = [json dataUsingEncoding:NSUTF8StringEncoding];
    NSDictionary *reply = SpliceKit_handleCommandAI(@{@"engine":@"standard", @"query":query});
    fixtureModelOutput = nil;
    return reply;
}

static void checkStandardPlans(void) {
    FixtureTimeline *host = editFixture();
    host.clips = @[piece(0, 10, 0), piece(10, 3, 20)];
    host.selectedItems = @[host.clips.firstObject];
    NSString *json = @"[{\"type\":\"seek\",\"seconds\":2},{\"type\":\"timeline\",\"action\":\"blade\"},"
                      "{\"type\":\"seek\",\"seconds\":0},{\"type\":\"timeline\",\"action\":\"selectClipAtPlayhead\"},"
                      "{\"type\":\"timeline\",\"action\":\"delete\"}]";
    NSDictionary *plan = inferStandard(@"remove first 2s", json);
    CHECK([plan[@"count"] isEqual:@5] && [plan[@"seekTimebase"] isEqual:@"project"]);
    CHECK([SpliceKit_executePalettePlan(plan[@"planToken"], plan[@"actions"])[@"executed"] isEqual:@5]);
    FixtureAnchoredClip *survivor = host.clips.firstObject;
    CHECK([host.deletions isEqual:@[@[@0,@2]]] && survivor.length == 8 && survivor.trim == 2);
    host = twoTargets();
    for (NSString *bad in @[@"invalid", @"no [{\"action\":\"delete\"}]",
            @"[{\"action\":\"selectWrong\"},{\"action\":\"delete\"}]",
            @"[null,{\"action\":\"delete\"}]", @"[{\"type\":\"seek\"},{\"action\":\"delete\"}]",
            @"[{\"action\":\"delete\",\"seconds\":2}]", @"[{\"action\":\"delete\",\"repeat\":true}]",
            @"[{\"action\":\"selectWrong\",\"action\":\"delete\"}]",
            @"[{\"type\":\"repeat_pattern\",\"count\":2,\"actions\":[{}, {\"action\":\"delete\"}]}]"]) {
        CHECK(inferStandard(@"remove all the silences", bad)[@"error"]);
        CHECK(!host.deletions.count && !host.blades);
    }
    CHECK(!SKParseStandardPlan(nil, @"remove all the silences", NULL));
    CHECK(SKParseStandardPlan(nil, @"go to start", NULL).count == 1);
    CHECK([inferStandard(@"look for cuts", @"[{\"type\":\"scene_detect\"}]")[@"seekTimebase"] isEqual:@"project"]);
    for (NSNumber *origin in @[@1,@3600]) {
        host = editFixture();
        host.clips = @[piece(origin.doubleValue, 6, 0)];
        host.selectedItems = @[];
        host.playhead = (SpliceKit_CMTime){origin.longLongValue, 1, 1, 0};
        plan = inferStandard(@"cut at 3s", @"[{\"type\":\"seek\",\"seconds\":3},{\"type\":\"timeline\",\"action\":\"blade\"}]");
        CHECK([SpliceKit_executePalettePlan(plan[@"planToken"], plan[@"actions"])[@"status"] isEqual:@"ok"]);
        CHECK([host.splits isEqual:@[@(origin.doubleValue + 3)]]);
        CHECK([SpliceKit_handleBatchActions(@{@"actions":@[@{@"type":@"seek", @"seconds":origin}]})[@"status"] isEqual:@"ok"]);
        CHECK(SpliceKit_secondsFromTime(host.playhead) == origin.doubleValue);
    }
    puts("PASS full inference parser, invalid prerequisites, exact trim plan and project-relative cuts");
}

// Use the actual Tab, cancellation and Return handlers, with a value
// object in place of each window control. Stop at model submission.
@interface FixturePaletteControl : NSObject
@property BOOL isVisible;
@property (copy) NSString *stringValue;
@property NSInteger selectedRow;
@end
@implementation FixturePaletteControl
- (void)reloadData {}
- (void)deselectAll:(id)sender { self.selectedRow = -1; }
@end

static void FCPSelectSingleTableRow(FixturePaletteControl *table, NSInteger row) { table.selectedRow = row; }

@interface FixturePreviewPalette : NSObject
@property (strong) FixturePaletteControl *panel, *searchField, *tableView;
@property (copy) NSString *aiPlanToken, *paletteRun, *paletteAgentToken, *aiCompletedQuery, *aiError, *submittedToken;
@property (copy) NSArray *aiResults;
@property SpliceKitAIEngine aiEngine;
@property BOOL aiLoading;
@property NSUInteger submissions;
@end
@implementation FixturePreviewPalette
- (void)updateStatusLabel {}
- (void)updateHeroStageAnimated:(BOOL)animated {}
- (void)startPaletteAI:(NSString *)query token:(NSString *)token {
    CHECK([query isEqual:self.searchField.stringValue]);
    self.submittedToken = token;
    ++self.submissions;
}
#import "../Sources/SpliceKitPalettePreview.h"
@end

static FixturePreviewPalette *previewPalette(NSInteger engine, NSString *query) {
    FixturePreviewPalette *palette = [FixturePreviewPalette new];
    palette.aiEngine = engine;
    palette.panel = [FixturePaletteControl new];
    palette.panel.isVisible = YES;
    palette.tableView = [FixturePaletteControl new];
    palette.tableView.selectedRow = -1;
    palette.searchField = [FixturePaletteControl new];
    palette.searchField.stringValue = query;
    [palette triggerAI:query];
    return palette;
}

static void checkIntervalConfirmation(void) {
    NSString *cut = @"Cut every 2 seconds", *agent = @"Remove the first clip";
    for (NSInteger engine = 0; engine <= 2; ++engine) {
        for (NSString *query in @[@"How do I cut every 2 seconds?", @"Do not cut every 2 seconds"]) {
            FixtureTimeline *host = twoTargets();
            FixturePreviewPalette *palette = previewPalette(engine, query);
            CHECK(palette.aiError && !palette.aiResults.count && !palette.submissions && !host.blades);
        }
        for (NSString *query in (engine ? @[cut, agent] : @[cut])) {
            for (NSString *event in @[@"project", @"selection", @"playhead", @"layout", @"hidden", @"edited",
                                      @"dismissed", @"engine", @"expired", @"afterReturn", @"ok"]) {
                FixtureTimeline *host = twoTargets();
                FixturePreviewPalette *palette = previewPalette(engine, query);
                NSDictionary *row = palette.aiResults.firstObject;
                SKPaletteBinding *binding = row[@"binding"];
                SKTimelineTarget *original = binding.target;
                CHECK(original && palette.tableView.selectedRow == 0 && !palette.submissions);
                CHECK(!host.blades && !host.deletions.count && !host.seeks);
                if ([event isEqual:@"project"]) host.otherSequence = [NSObject new];
                if ([event isEqual:@"selection"]) host.selectedItems = @[host.clips.lastObject];
                if ([event isEqual:@"playhead"]) host.playhead = (SpliceKit_CMTime){2, 1, 1, 0};
                if ([event isEqual:@"layout"]) [(FixtureAnchoredClip *)host.clips.firstObject setTrim:1];
                if ([event isEqual:@"hidden"]) palette.panel.isVisible = NO;
                if ([event isEqual:@"edited"]) palette.searchField.stringValue = @"Different query";
                if ([event isEqual:@"dismissed"]) [palette cancelPaletteRun];
                if ([event isEqual:@"engine"]) palette.aiEngine = (engine + 1) % 3;
                if ([event isEqual:@"expired"]) binding.expires = 0;
                CHECK([palette confirmRunPreviewAtRow:palette.tableView.selectedRow]);
                CHECK(![palette confirmRunPreviewAtRow:0] && !SKConfirmPalettePreview(row, query, engine, YES));
                BOOL ok = [event isEqual:@"ok"];
                if (!ok && ![event isEqual:@"afterReturn"]) {
                    CHECK(palette.aiError && !palette.submissions && !host.blades && !host.seeks && !host.deletions.count);
                    continue;
                }
                NSString *token = palette.submittedToken;
                CHECK(palette.submissions == 1 && token.length);
                if (!ok) host.otherSequence = [NSObject new];
                if ([query isEqual:cut]) {
                    CHECK(SKPendingPlans()[token] == original);
                    NSDictionary *interval = SKIntervalRequest(query);
                    NSDictionary *reply = SKConfirmedInterval(token, interval, ^BOOL{ return YES; });
                    CHECK(SKConfirmedInterval(token, interval, nil)[@"error"]);
                    if (ok) CHECK([reply[@"applied"] isEqual:@2] && [host.splits isEqual:@[@2,@4]]);
                    else CHECK(reply[@"error"] && !host.blades && !host.seeks);
                } else {
                    CHECK(SKAgents()[token].target == original && !original.projectOffsets);
                    NSDictionary *reply = agentCall(engine == 2, token, @"timeline.action", @{@"action":@"delete"});
                    CHECK((reply[@"error"] == nil) == ok && host.deletions.count == (ok ? 1 : 0));
                    CHECK((SpliceKit_endAgentActions(token) == nil) == ok);
                }
            }
        }
    }
    for (NSNumber *changed in @[@NO, @YES]) {
        FixtureTimeline *host = twoTargets();
        FixturePreviewPalette *palette = previewPalette(0, agent);
        CHECK(palette.submissions == 1 && !host.deletions.count && !palette.aiResults);
        if (changed.boolValue) host.selectedItems = @[host.clips.lastObject];
        NSDictionary *reply = SpliceKit_executePalettePlan(palette.submittedToken, @[@{@"action":@"delete"}]);
        CHECK((reply[@"error"] != nil) == changed.boolValue && host.deletions.count == (changed.boolValue ? 0 : 1));
        host = twoTargets();
        palette = previewPalette(1, cut);
        CHECK([palette confirmRunPreviewAtRow:0]);
        NSDictionary *interval = SKIntervalRequest(cut);
        CHECK(SKConfirmedInterval(palette.submittedToken, interval, ^BOOL{ return NO; })[@"error"] && !host.blades);
        CHECK(!SKConfirmedInterval(nil, interval, nil)[@"applied"] && !host.blades);
    }
    CHECK([SKIntervalRequest(@"Add chapter markers every 3s")[@"action"] isEqual:@"addChapterMarker"]);
    for (NSInteger engine = 1; engine <= 2; ++engine) {
        FixtureTimeline *host = twoTargets();
        host.missing = @"sequence";
        FixturePreviewPalette *palette = previewPalette(engine, agent);
        CHECK([palette confirmRunPreviewAtRow:0] && palette.submittedToken);
        NSString *token = palette.submittedToken;
        CHECK(!SKAgents()[token].target);
        host.missing = nil;
        CHECK(agentCall(engine == 2, token, @"playback.getPosition", @{})[@"result"]);
        CHECK(agentCall(engine == 2, token, @"timeline.action", @{@"action":@"delete"})[@"error"]);
        CHECK(!host.deletions.count && SpliceKit_endAgentActions(token));
        host.missing = @"sequence";
        palette = previewPalette(engine, agent);
        host.missing = nil;
        CHECK([palette confirmRunPreviewAtRow:0] && palette.aiError && !palette.submissions);
    }
    puts("PASS real Tab and Return handlers bind all engines before project, selection, layout or playhead changes");
}

#import "timeline_transitions.h"
#import "timeline_async.h"

static void checkAgentActions(void) {
    checkCommandAlias();
    checkBatchFields();
    checkGemmaEffectList();
    checkAsyncActions();
    checkBypassActions();
    checkTransitionDecisions();
    checkNavigationBeforeWrite();
    checkStandardPlans();
    checkIntervalConfirmation();
    NSDictionary *select = @{@"action":@"selectClipAtPlayhead"};
    NSDictionary *effect = @{@"effectID":@".../Fixture"};
    NSDictionary *menu = @{@"menuPath":@[@"Edit", @"Delete"]};
    for (NSNumber *transport in @[@NO, @YES]) {
        BOOL external = transport.boolValue;
        for (NSString *event in @[@"ignored", @"lost", @"changed", @"expired", @"menu", @"ok"]) {
            FixtureTimeline *host = editFixture();
            NSString *token = SpliceKit_beginAgentActions();
            host.ignoreSelection = [event isEqual:@"ignored"];
            NSDictionary *selection = agentCall(external, token, @"timeline.action", select);
            CHECK((selection[@"error"] != nil) == host.ignoreSelection);
            if ([event isEqual:@"lost"]) host.selectedItems = @[host.clips.lastObject];
            if ([event isEqual:@"changed"]) host.otherSequence = [NSObject new];
            if ([event isEqual:@"expired"]) SKAgents()[token].deadline = 0;
            BOOL refusedMenu = [event isEqual:@"menu"];
            NSDictionary *r = refusedMenu ? agentCall(external, token, @"menu.execute", menu) :
                                           agentCall(external, token, @"effects.apply", effect);
            if ([event isEqual:@"ok"]) {
                CHECK([r[@"result"][@"status"] isEqual:@"ok"] && host.targets.firstObject == host.clips.firstObject);
                CHECK(!SpliceKit_endAgentActions(token));
            } else {
                CHECK(r[@"error"] && !host.targets.count);
                CHECK([r[@"error"][@"data"][@"confirmedCount"] isEqual:@(host.ignoreSelection ? 0 : 1)]);
                if (refusedMenu) CHECK([r[@"error"][@"message"] containsString:@"Menu responders"]);
                host.ignoreSelection = NO;
                host.otherSequence = nil;
                CHECK(agentCall(external, token, @"timeline.action", @{@"action":@"delete"})[@"error"]);
                CHECK(!host.deletions.count && SpliceKit_endAgentActions(token));
            }
            CHECK(agentCall(external, token, @"effects.apply", effect)[@"error"]);
        }
        FixtureTimeline *host = editFixture();
        host.selectedItems = @[];
        NSString *token = SpliceKit_beginAgentActions();
        CHECK([agentCall(external, token, @"playback.getPosition", @{})[@"result"][@"seconds"] isEqual:@3]);
        NSDictionary *freeMarker = agentCall(external, token, @"timeline.addMarkers", @{@"markers":@[@{@"time":@2}]});
        CHECK([freeMarker[@"result"][@"applied"] isEqual:@1] && host.targets.firstObject == host.clips.firstObject);
        CHECK(!SpliceKit_endAgentActions(token));
        host = editFixture();
        token = SpliceKit_beginAgentActions();
        CHECK(agentCall(external, token, @"playback.seekToTime", @{@"seconds":@4})[@"result"]);
        CHECK(agentCall(external, token, @"effects.apply", effect)[@"error"] && !host.targets.count);
        CHECK(SpliceKit_endAgentActions(token));
    }
    FixtureTimeline *host = editFixture();
    NSDictionary *query = @{@"engine":@"standard", @"query":@"apply fixture"};
    fixtureInference = ^{ host.otherSequence = [NSObject new]; };
    CHECK(SpliceKit_handleCommandAI(query)[@"error"] && !host.targets.count);
    fixtureInference = nil;
    host.otherSequence = nil;
    NSDictionary *generated = SpliceKit_handleCommandAI(query);
    CHECK([generated[@"planToken"] length] && [generated[@"count"] isEqual:@1]);
    CHECK([generated[@"seekTimebase"] isEqual:@"project"]);
    CHECK([SpliceKit_executePalettePlan(generated[@"planToken"], generated[@"actions"])[@"executed"] isEqual:@1]);
    CHECK(host.targets.firstObject == host.clips.firstObject);
    host = editFixture();
    NSString *plan = SpliceKit_capturePalettePlan();
    NSDictionary *pattern = @{@"type":@"repeat_pattern", @"count":@2, @"actions":@[select, @{@"type":@"effect", @"name":@"Fixture"}]};
    CHECK([SpliceKit_executePalettePlan(plan, @[pattern])[@"executed"] isEqual:@4] && host.targets.count == 2);
    CHECK(SpliceKit_executePalettePlan(plan, @[pattern])[@"error"] && host.targets.count == 2);
    plan = SpliceKit_capturePalettePlan();
    host.ignoreSelection = YES;
    CHECK(SpliceKit_executePalettePlan(plan, @[pattern])[@"lastError"] && host.targets.count == 2);
    puts("PASS local agent, fresh-socket helper and palette plan stop on stale, refused or expired dependencies");
}
