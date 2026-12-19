// Drive the production subscription, deferred worker, event filter and
// NDJSON writer through a private pipe. No listener or editor is needed.
#import "../Sources/SpliceKitAsync.m"

static NSDictionary *deferredEvent(int fds[2], NSString *method, NSDictionary *params, dispatch_block_t afterAck) {
    NSMutableDictionary *body = [params mutableCopy];
    body[@"async"] = @YES;
    dispatch_suspend(sAsyncQueue);
    NSDictionary *reply = SpliceKit_handleRequest(@{@"method":method, @"params":body})[@"result"];
    CHECK([reply[@"status"] isEqual:@"dispatched"] && [reply[@"correlation_id"] length]);
    CHECK([reply[@"method"] isEqual:method]);
    if (afterAck) afterAck();
    dispatch_resume(sAsyncQueue);
    // All jobs acknowledged, then all broadcasts submitted, then all bytes
    // written. A missing or duplicate event fails without blocking on read.
    dispatch_barrier_sync(sAsyncQueue, ^{});
    dispatch_sync(sClientQueue, ^{});
    SpliceKit_drainWriteQueueForClientFd(fds[1]);
    char bytes[16384];
    ssize_t n = read(fds[0], bytes, sizeof(bytes));
    CHECK(n > 0 && bytes[n-1] == '\n' && !memchr(bytes, '\n', n-1));
    NSData *data = [NSData dataWithBytes:bytes length:n];
    NSDictionary *frame = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    CHECK([frame[@"method"] isEqual:@"event"] && [frame[@"jsonrpc"] isEqual:@"2.0"]);
    NSDictionary *event = frame[@"params"];
    CHECK([event[@"type"] isEqual:@"command.completed"] && [event[@"method"] isEqual:method]);
    CHECK([event[@"correlation_id"] isEqual:reply[@"correlation_id"]]);
    CHECK(read(fds[0], bytes, 1) == -1 && errno == EAGAIN);
    CHECK([SpliceKit_handleAsyncStatus(@{})[@"count"] isEqual:@0]);
    return event;
}

static void checkDeferredTargets(int fds[2]) {
    for (NSString *method in @[@"timeline.batchActions", @"timeline.action", @"command.execute"]) {
        BOOL batch = [method isEqual:@"timeline.batchActions"];
        for (NSString *change in @[@"project", @"selection", @"layout", @"playhead", @"timeout", @"unchanged"]) {
            FixtureTimeline *original = twoTargets();
            id selected = original.selectedItems.firstObject;
            NSMutableDictionary *step = [@{@"action":@"delete"} mutableCopy];
            NSDictionary *input = batch ? @{@"actions":@[step]} : step;
            NSDictionary *event = deferredEvent(fds, method, input, ^{
                CHECK(!original.deletions.count && original.selectedItems.firstObject == selected);
                if ([change isEqual:@"project"]) twoTargets();
                if ([change isEqual:@"selection"]) original.selectedItems = @[original.clips.lastObject];
                if ([change isEqual:@"layout"]) [(FixtureAnchoredClip *)original.clips.lastObject setTrim:4];
                if ([change isEqual:@"playhead"]) original.playhead = (SpliceKit_CMTime){2,1,1,0};
                if ([change isEqual:@"timeout"]) timeoutMain = YES;
                step[@"action"] = @"selectAll"; // A local caller can reuse its mutable request.
            });
            if ([change isEqual:@"timeout"]) {
                CHECK(deferredMain);
                timeoutMain = NO;
                deferredMain();
                deferredMain = nil;
            }
            BOOL ok = [change isEqual:@"unchanged"];
            CHECK([event[@"status"] isEqual:ok ? @"ok" : @"error"]);
            CHECK([event[@"result"][@"status"] isEqual:event[@"status"]]);
            if (ok) {
                CHECK([original.deletions isEqual:@[@[@0,@3]]] && original.clips.count == 1);
            } else {
                CHECK(event[@"error"] && !original.deletions.count && ![(FixtureTimeline *)timeline deletions].count);
                CHECK(!original.seeks && original.selectedItems.firstObject ==
                    ([change isEqual:@"selection"] ? original.clips.lastObject : selected));
                if (batch) CHECK([event[@"executed"] isEqual:@0] && [event[@"attemptedIndices"] isEqual:@[]] &&
                                 [event[@"skippedIndices"] isEqual:@[@0]]);
            }
        }
    }
    FixtureTimeline *host = twoTargets();
    NSDictionary *preview = deferredEvent(fds, @"command.execute", @{@"action":@"delete", @"dry_run":@YES}, ^{
        host.selectedItems = @[];
    });
    CHECK([preview[@"status"] isEqual:@"ok"] && [preview[@"result"][@"dry_run"] isEqual:@YES]);
    CHECK([preview[@"result"][@"would_fire"] isEqual:@YES] && !host.deletions.count);
    NSDictionary *batch = @{@"actions":@[@{@"action":@"delete"}], @"async":@YES};
    timeoutMain = YES;
    CHECK(SpliceKit_handleRequest(@{@"method":@"timeline.batchActions", @"params":batch})[@"error"]);
    timeoutMain = NO;
    CHECK(deferredMain);
    deferredMain();
    deferredMain = nil;
    CHECK(!host.deletions.count && [SpliceKit_handleAsyncStatus(@{})[@"count"] isEqual:@0]);
    for (NSNumber *plan in @[@NO, @YES]) {
        host = twoTargets();
        host.clips = @[piece(3600, 6, 0)];
        host.selectedItems = @[];
        host.playhead = (SpliceKit_CMTime){3600,1,1,0};
        NSString *token = plan.boolValue ? SpliceKit_capturePalettePlan() : nil;
        NSMutableDictionary *input = [@{@"actions":@[@{@"type":@"seek", @"seconds":plan.boolValue ? @3 : @3603},
                                                        @{@"action":@"blade"}]} mutableCopy];
        if (token) input[@"expectedPlanToken"] = token;
        NSDictionary *event = deferredEvent(fds, @"timeline.batchActions", input, ^{
            CHECK(!host.blades && !host.seeks && (!token || !SKPendingPlans()[token]));
        });
        CHECK([event[@"status"] isEqual:@"ok"] && [host.splits isEqual:@[@3603]]);
        if (token) {
            input[@"async"] = @YES;
            CHECK(SpliceKit_handleRequest(@{@"method":@"timeline.batchActions", @"params":input})[@"error"]);
            CHECK(host.blades == 1);
        }
    }
    puts("PASS deferred actions retain the original project, selected clips, plan, seek timebase and request");
}

static void checkAsyncActions(void) {
    CHECK(!sClientQueue && !sAsyncQueue);
    int fds[2];
    CHECK(pipe(fds) == 0 && fcntl(fds[0], F_SETFL, O_NONBLOCK) == 0);
    sClientQueue = dispatch_queue_create("test.timeline.events", DISPATCH_QUEUE_SERIAL);
    dispatch_queue_set_specific(sClientQueue, &sClientQueueSpecificKey, &sClientQueueSpecificKey, NULL);
    sConnectedClients = [NSMutableArray array];
    sClientWriteQueues = [NSMutableDictionary dictionary];
    SpliceKit_installAsync();
    SpliceKit_asyncSetCurrentFd(fds[1]);
    SpliceKit_addConnectedClientFd(fds[1]);
    CHECK(!SpliceKit_asyncFdWantsEvent(fds[1], @"command.completed"));
    NSDictionary *subscription = SpliceKit_handleRequest(@{@"method":@"events.subscribe",
        @"params":@{@"patterns":@[@"command.completed"]}});
    CHECK([subscription[@"result"][@"status"] isEqual:@"subscribed"]);
    CHECK(SpliceKit_asyncFdWantsEvent(fds[1], @"command.completed") && !SpliceKit_asyncFdWantsEvent(fds[1], @"other"));
    checkDeferredTargets(fds);

    NSDictionary *select = @{@"action":@"selectClipAtPlayhead"}, *remove = @{@"action":@"delete"};
    for (NSString *mode in @[@"refused", @"partial", @"repeated", @"ok"]) {
        FixtureTimeline *host = twoTargets();
        host.ignoreSelection = [mode isEqual:@"refused"];
        host.ignoreDeleteNumber = [mode isEqual:@"partial"] ? 1 : 0;
        BOOL repeated = [mode isEqual:@"repeated"];
        NSArray *actions = repeated ? @[@{@"action":@"delete", @"repeat":@2}, select] : @[select, remove];
        NSDictionary *event = deferredEvent(fds, @"timeline.batchActions", @{@"actions":actions}, ^{
            CHECK(!host.deletions.count && !host.seeks);
        });
        NSDictionary *receipt = event[@"result"];
        NSString *expected = host.ignoreSelection ? @"error" : [mode isEqual:@"ok"] ? @"ok" : @"partial";
        CHECK([event[@"status"] isEqual:expected] && [receipt[@"status"] isEqual:expected]);
        CHECK([receipt[@"receipts"] count] == (host.ignoreSelection || repeated ? 1 : 2));
        for (NSString *key in @[@"executed", @"completedIndices", @"attemptedIndices", @"skippedIndices", @"uncertainIndices"])
            CHECK([event[key] isEqual:receipt[key]]);
        CHECK(host.deletions.count == (host.ignoreSelection ? 0 : 1));
        if ([expected isEqual:@"ok"]) {
            CHECK(!event[@"error"] && [event[@"completedIndices"] isEqual:@[@0,@1]] && host.clips.count == 1);
        } else {
            CHECK([event[@"error"] isEqual:receipt[@"lastError"]]);
            CHECK([event[@"failedRepetition"] isEqual:@(repeated ? 1 : 0)]);
            CHECK([event[@"failedIndex"] isEqual:@(host.ignoreSelection || repeated ? 0 : 1)]);
            if (host.ignoreDeleteNumber) {
                CHECK([event[@"uncertain"] boolValue] && [event[@"uncertainIndices"] isEqual:@[@1]]);
                CHECK([event[@"completedIndices"] isEqual:@[@0]] && host.clips.count == 2);
            }
            if (repeated) CHECK([receipt[@"receipts"][0][@"completed"] isEqual:@1] && host.clips.count == 1);
        }
    }
    SpliceKit_registerPluginMethod(@"test.receipt", ^NSDictionary *(NSDictionary *params) {
        return params;
    }, nil);
    for (NSString *status in @[@"cancelled", @"uncertain", @"queued", @"accepted", @"partial"]) {
        NSDictionary *body = @{@"status":status, @"completedIndices":@[@0], @"attemptedChange":@{@"index":@1}};
        NSDictionary *event = deferredEvent(fds, @"test.receipt", body, nil);
        CHECK([event[@"status"] isEqual:status] && [event[@"result"] isEqual:body]);
        CHECK([event[@"attemptedChange"] isEqual:body[@"attemptedChange"]]);
    }
    CHECK([deferredEvent(fds, @"test.receipt", @{@"uncertain":@YES}, nil)[@"status"] isEqual:@"partial"]);
    CHECK([deferredEvent(fds, @"test.receipt", @{@"success":@NO}, nil)[@"status"] isEqual:@"error"]);
    CHECK([deferredEvent(fds, @"test.receipt", @{@"cancelled":@YES}, nil)[@"status"] isEqual:@"cancelled"]);

    SpliceKit_asyncCleanupFd(fds[1]);
    SpliceKit_removeConnectedClientFd(fds[1]);
    SpliceKit_releaseWriteQueueForClientFd(fds[1]);
    CHECK(!SpliceKit_asyncFdWantsEvent(fds[1], @"command.completed"));
    for (NSString *name in @[@"events.subscribe", @"events.unsubscribe", @"events.status", @"async.status", @"test.receipt"])
        SpliceKit_unregisterPluginMethod(name);
    close(fds[0]);
    close(fds[1]);
    sClientQueue = nil;
    sConnectedClients = nil;
    sClientWriteQueues = nil;
    puts("PASS command.completed preserves partial and failed action receipts, cancellation, uncertainty and queue status");
}
