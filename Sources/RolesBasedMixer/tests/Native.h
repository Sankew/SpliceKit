// Resolve the same public-by-name constant as the production dlsym call.
NSString *kFFAudioClipPrimaryComponentsLayoutKey = @"primary";
static FixtureStack *dialogue(void);
static BOOL fixtureOnlyMusic(FixtureProject *source, FixtureProject *copy);

@interface FixtureLayout : NSObject
@property (nonatomic) long long layoutMode;
@property NSString *roleUID;
@property FixtureStack *effectStack;
@property (nonatomic) BOOL enabled, refuseMode, refuseMute, throwOnChange;
@property NSInteger begins, ends;
@property BOOL invalidFlags;
@property FixtureLayout *working;
@property NSArray *extra;
@end
@implementation FixtureLayout
- (id)audioComponentsLayoutMap { return self; }
- (id)primaryLayout { return self; }
- (NSArray *)layoutItems { return [@[self] arrayByAddingObjectsFromArray:self.extra ?: @[]]; }
- (NSString *)role { return [@"role._" stringByAppendingString:self.roleUID]; }
- (id)willChangeAudioComponentsLayout:(id)flags {
    self.begins++;
    if (![flags isEqual:@{@"FFAudioComponentsChange_FlagsKey": @4}]) self.invalidFlags = YES;
    return self;
}
- (void)didChangeAudioComponentsLayout:(id)token {
    self.ends++;
    if (token != self) self.invalidFlags = YES;
}
- (void)setLayoutMode:(long long)v {
    if (self.throwOnChange) [NSException raise:@"Fixture" format:@"unavailable"];
    if (!self.refuseMode) _layoutMode = v;
}
- (void)setEnabled:(BOOL)v { if (!self.refuseMute) _enabled = v; }
- (id)demandMutableLayoutItemForKey:(NSString *)key layoutItemKey:(id)item {
    return [key isEqual:@"primary"] && item == self ? (self.working ?: self) : nil;
}
- (id)effectStackForKey:(id)key layoutItemKey:(id)item { return [(FixtureLayout *)item effectStack]; }
@end

static FixtureLayout *layout(NSString *uid) {
    FixtureLayout *map = [FixtureLayout new];
    map.roleUID = uid; map.enabled = YES;
    map.effectStack = [FixtureStack new]; map.effectStack.gain = 1;
    return map;
}
static BOOL apply(FixtureLayout *map, long long mode, NSString *uid, BOOL mute) {
    FixtureStack *src = [FixtureStack new]; src.gain = 0.6;
    NSDictionary *config = mute ? @{@"silent": @YES} : @{@"stack": src};
    NSString *error = nil;
    NSMutableSet *done = [NSMutableSet set];
    rbn2_applyComponents(map, mode, @{uid: config}, 0, [NSMutableArray array], done, &error);
    return !error && [done containsObject:uid];
}

@interface FixtureLibrary : NSObject
@property NSArray *projects;
@property NSURL *URL;
@end
@implementation FixtureLibrary
- (NSArray *)events { return @[self]; }
@end

@interface FixtureCopyTask : NSObject
@property BOOL isFinished, isCancelled;
@property NSMapTable *oldMediaPersistentIDToNewClipMap;
@end
@implementation FixtureCopyTask
@end
// The real FFLibraryTask has no isFinished or isCancelled.
@interface FixtureHostTask : NSObject
@property NSMapTable *oldMediaPersistentIDToNewClipMap;
@end
@implementation FixtureHostTask
@end
@interface FixtureStandIn : FixtureProject
@property FixtureProject *targetSequenceRecord;
@end
@implementation FixtureStandIn
@end
@interface FixtureEditor : NSObject
@property (copy) void (^opened)(FixtureProject *);
@end
@implementation FixtureEditor
- (void)loadEditorForSequence:(FixtureProject *)project {
    host = project; ++gRBGen;
    if (self.opened) self.opened(project);
}
@end
@interface FFAnchoredSequence : NSObject
@end
@implementation FFAnchoredSequence
- (id)videoProps { return @"HD"; }
@end
@interface FixtureCompound : FFAnchoredClip
@property FFAnchoredSequence *media;
@property FixtureLayout *audioComponentsLayoutMap;
@end
@implementation FixtureCompound
@end
@interface FixtureProject (Compound)
@end
// Each submitted clip list, so a test can check identities, not counts.
static NSMutableArray<NSArray *> *fixtureCompoundSubmissions;
@implementation FixtureProject (Compound)
- (id)timelineEditor { return self; }
- (id)story { return self; }
- (id)videoProps { return @"HD"; }
- (void)writeAndWaitUsingBlock:(void (^)(void))operation { operation(); }
- (id)makeCompoundClipWithName:(NSString *)name clips:(NSArray *)clips targetEvent:(id)event
                 playheadTime:(CMTime)time error:(NSError **)error {
    [fixtureCompoundSubmissions addObject:[clips copy]];
    FixtureCompound *compound = [FixtureCompound new];
    compound.displayName = name; compound.sequence = self; compound.isPlaybackEnabled = YES;
    compound.media = [FFAnchoredSequence new]; compound.audioComponentsLayoutMap = layout(@"dialogue");
    compound.roles = self.primaryObject.roles; compound.anchoredItems = @[]; compound.containedItems = @[];
    compound.localAudioEffects = [FixtureStack new]; compound.localAudioEffects.gain = 1;
    self.primaryObject.containedItems = @[compound];
    return compound;
}
@end
static FixtureCopyTask *fixtureTask;
static id fixturePrepare(id cls, SEL sel, id move, id to, id options, BOOL copy, BOOL snap, BOOL ml, id *err) {
    return fixtureTask;
}
// Exported project -> outer compound -> inner edit. Exercise the actual
// document comparison and final result, independent of the host exporter.
static NSXMLDocument *fixtureNestedExport(void) {
    NSString *xml = @"<fcpxml version='1.14'><resources>"
        "<format id='v' frameDuration='1/24s' width='1920' height='1080'/>"
        "<asset id='a' uid='asset' name='Clip'><media-rep kind='original-media' src='file:///Tone.wav'/></asset>"
        "<effect id='p' uid='Compressor'/><effect id='q' uid='Limiter'/>"
        "<media id='m1' name='Roles'><sequence duration='10s' format='v'><spine>"
        "<ref-clip ref='m2' offset='0s' duration='10s'/></spine></sequence></media>"
        "<media id='m2' name='Edit'><sequence duration='10s' format='v'><spine>"
        "<asset-clip ref='a' name='Clip' offset='0s' duration='10s'><adjust-volume amount='-3dB'/>"
        "<filter-audio ref='p'/><filter-audio ref='q'/>"
        "</asset-clip></spine></sequence></media></resources>"
        "<library><event><project><sequence duration='10s' format='v' audioLayout='stereo' audioRate='48k'>"
        "<spine><ref-clip ref='m1' offset='0s' duration='10s'/></spine>"
        "</sequence></project></event></library></fcpxml>";
    NSXMLDocument *doc = [[NSXMLDocument alloc] initWithXMLString:xml options:0 error:nil];
    NSXMLElement *res = rbn_child(doc.rootElement, @"resources");
    gRBN2OrigSeq = [[[doc nodesForXPath:@"//media[@id='m2']/sequence" error:nil] firstObject] copy];
    rbn_set(gRBN2OrigSeq, @"audioLayout", @"stereo"); rbn_set(gRBN2OrigSeq, @"audioRate", @"48k");
    gRBN2OrigSig = rbn_idsig(res); gRBN2Format = rbn2_format(gRBN2OrigSeq, res);
    return doc;
}
static BOOL fixtureExportStatus(NSXMLDocument *doc, BOOL want) {
    BOOL verified = !want;
    NSString *check = rbn2_checkDocument(doc, @"Edit", &verified);
    NSString *result = rbn2_result(@"Copy", @"Original", @"", check, verified);
    return verified == want && (want ? [result hasPrefix:@"Created"] :
        ([result hasPrefix:@"UNVERIFIED"] && [result containsString:@"Do not use"] && ![result containsString:@"Created"]));
}
static void nativeTests(void) {
    test("Duplicate and move keep pending audio through an empty destination journal, reopen and confirmed retry", ^BOOL{
        for (int move = 0; move < 2; ++move) {
            FixtureProject *source = project(YES);
            toggle();
            rbm_entries(rbm_root(), NO)[@"dialogue"][@"enabled"] = @NO;
            if (![rbm_saveNow() isEqual:@"saved"]) return FAILED;
            source.rejectToggle = YES; source.removalLimit = 0; toggle();
            NSString *src = storeFile();
            NSData *original = [NSData dataWithContentsOfFile:src];
            if (!original || !file()[kOffRecovery] || ![file()[kVerifyAnchors] containsObject:@"dialogue"] ||
                !clipOn(rbm_clipFor(rbm_root(), @"dialogue")) || !fixtureOnlyMusic(source, nil)) return FAILED;
            FixtureProject *dst = project(YES);
            if (!move) { dst.URL = source.URL; dst.mediaIdentifier = @"view-copy"; }
            FixtureLibrary *lib = [FixtureLibrary new]; lib.URL = dst.URL;
            lib.projects = move ? @[] : @[source];
            NSMutableDictionary *ticket = [rbdup_capture(source, lib, !move) mutableCopy];
            FixtureCopyTask *task = [FixtureCopyTask new]; task.isFinished = YES; ticket[@"task"] = task;
            task.oldMediaPersistentIDToNewClipMap = NSMapTable.strongToStrongObjectsMapTable;
            [task.oldMediaPersistentIDToNewClipMap setObject:dst forKey:source.persistentID];
            lib.projects = [lib.projects arrayByAddingObject:dst];
            NSString *key = storeFile();
            NSDictionary *focus = @{@"focusBefore":@{@"dialogue":@2}};
            NSDictionary *view = @{@"id":key, @"busses":@{}, kVerifyAnchors:@[], @"focus":focus,
                                   @"ui":@{@"hiddenSubs":@[@"alice"]}, @"startTC":@77};
            if (![NSFileManager.defaultManager createDirectoryAtPath:key.stringByDeletingLastPathComponent
                withIntermediateDirectories:YES attributes:nil error:nil] || ![view writeToFile:key atomically:YES] ||
                !rb_validStore(view, key) || rbdup_completed(ticket)[src] != dst) return FAILED;
            rbdup_finishTransfer(ticket, 7);
            if (!!file()[kOffRecovery] != move || ![file()[kVerifyAnchors] containsObject:@"dialogue"] ||
                ![file()[@"focus"] isEqual:focus] || ![file()[@"ui"][@"hiddenSubs"] isEqual:@[@"alice"]] ||
                [file()[@"startTC"] isEqual:@77]) return FAILED;
            FixtureProject *share = project(YES); share.URL = dst.URL; share.mediaIdentifier = dst.mediaIdentifier;
            host = dst; ++gRBGen;
            if (!fixtureOnlyMusic(dst, share) || [doHideUser() hasPrefix:@"hidden"] || rbx_setMuted(@"dialogue", NO)) return FAILED;
            FixtureProject *fresh = project(YES); fresh.URL = dst.URL; fresh.mediaIdentifier = dst.mediaIdentifier;
            [gStore removeAllObjects]; rb_restoreOnOpen();
            id refused = rbm_clipFor(rbm_root(), @"dialogue");
            if (!refused || !clipOn(refused) || !fixtureOnlyMusic(fresh, share) ||
                ![file()[kVerifyAnchors] containsObject:@"dialogue"]) return FAILED;
            [fresh.primaryObject.anchoredItems removeObjectIdenticalTo:refused]; ++gRBGen;
            if (move) rb_restoreOnOpen();
            else if (![doShowUser() hasPrefix:@"shown:"]) return FAILED;
            if (file()[kVerifyAnchors] || file()[kOffRecovery] || !intact(0.5) ||
                clipOn(rbm_clipFor(rbm_root(), @"dialogue")) || !fixtureOnlyMusic(fresh, share) ||
                !rbx_setMuted(@"dialogue", NO) || ![original isEqual:[NSData dataWithContentsOfFile:src]]) return FAILED;
        }
        return YES;
    });
    test("an inconsistent destination recovery record or occupied mix is never replaced by a transfer", ^BOOL{
        project(YES); doHideUser();
        NSString *src = storeFile(); NSDictionary *snapshot = file();
        project(YES); doHideUser();
        NSString *dst = storeFile(); NSDictionary *occupied = file();
        for (NSDictionary *target in @[occupied, @{@"busses":@{}, kVerifyAnchors:@[@"dialogue"]},
              @{@"busses":@{}, kVerifyAnchors:@"dialogue"}, @{@"busses":@{}, kOffRecovery:@[@"dialogue"]},
              @{@"busses":@{}, kPendingNative:@"pending"}]) {
            if (![target writeToFile:dst atomically:YES]) return FAILED;
            NSData *bytes = [NSData dataWithContentsOfFile:dst];
            for (int move = 0; move < 2; ++move) {
                BOOL copied = YES;
                rbdup_transferFile(src, snapshot, dst, host, move, &copied);
                if (copied || ![bytes isEqual:[NSData dataWithContentsOfFile:dst]]) return FAILED;
            }
        }
        return YES;
    });
    test("Duplicate keeps the saved mute of a copied unconfirmed anchor without copying the Off action", ^BOOL{
        FixtureProject *source = project(YES);
        toggle();
        rbm_entries(rbm_root(), NO)[@"dialogue"][@"enabled"] = @NO;
        if (![rbm_saveNow() isEqual:@"saved"]) return FAILED;
        source.rejectToggle = YES; source.removalLimit = 0;
        toggle();
        NSDictionary *original = file();
        if (!original[kOffRecovery] || ![original[kVerifyAnchors] containsObject:@"dialogue"] ||
            !clipOn(rbm_clipFor(rbm_root(), @"dialogue")) || !fixtureOnlyMusic(source, nil)) return FAILED;
        FixtureLibrary *lib = [FixtureLibrary new]; lib.URL = source.URL; lib.projects = @[source];
        NSMutableDictionary *ticket = [rbdup_capture(source, lib, YES) mutableCopy];
        FixtureCopyTask *task = [FixtureCopyTask new]; task.isFinished = YES; ticket[@"task"] = task;
        task.oldMediaPersistentIDToNewClipMap = NSMapTable.strongToStrongObjectsMapTable;
        FixtureProject *copy = project(YES); copy.URL = lib.URL; copy.mediaIdentifier = @"copy";
        lib.projects = @[source, copy];
        [task.oldMediaPersistentIDToNewClipMap setObject:copy forKey:source.persistentID];
        if (rbdup_completed(ticket)[rbdup_storeFile(source)] != copy) return FAILED;
        rbdup_finishTransfer(ticket, 7);
        if (file()[kOffRecovery] || ![file()[kVerifyAnchors] containsObject:@"dialogue"] ||
            !fixtureOnlyMusic(copy, nil) || rbm_controlTarget(rbm_root(), @"dialogue", NULL) ||
            [doShow() hasPrefix:@"shown:"] || [doHideUser() hasPrefix:@"hidden"]) return FAILED;
        // Simulate the host rolling back that one refused anchor. A new
        // confirmed Show retires only the duplicate's verification entry.
        id refused = rbm_clipFor(rbm_root(), @"dialogue");
        if (!refused || !clipOn(refused)) return FAILED;
        [copy.primaryObject.anchoredItems removeObjectIdenticalTo:refused]; ++gRBGen;
        return [doShowUser() hasPrefix:@"shown:"] && !file()[kVerifyAnchors] &&
            !clipOn(rbm_clipFor(rbm_root(), @"dialogue")) && fixtureOnlyMusic(copy, nil) &&
            rbm_controlTarget(rbm_root(), @"dialogue", NULL) &&
            [original isEqual:[NSDictionary dictionaryWithContentsOfFile:rbdup_storeFile(source)]];
    });
    test("the real conversion controller isolates a refused hidden duplicate, restores only its owner and protects partial compounds", ^BOOL{
        for (int stage = 0; stage < 6; ++stage) {
            FixtureProject *other = project(NO), *source = project(YES);
            source.primaryObject.anchoredItems[0].localAudioEffects.gain = 1;
            source.primaryObject.anchoredItems[1].isPlaybackEnabled = NO;
            source.primaryObject.anchoredItems[2].isPlaybackEnabled = YES;
            source.primaryObject.anchoredItems[2].localAudioEffects.gain = 1;
            if (![doHideUser() hasPrefix:@"hidden"]) return FAILED;
            NSDictionary *original = file();
            NSString *why = nil;
            NSDictionary *plan = rbn2_plan(rbm_root(), &why);
            if (![plan[@"roles"][@"dialogue"][@"silent"] boolValue] || [plan[@"subs"] count]) return FAILED;
            FixtureLibrary *lib = [FixtureLibrary new]; lib.URL = source.URL; lib.projects = @[source];
            NSMutableDictionary *ticket = [rbdup_capture(source, lib, YES) mutableCopy];
            FixtureCopyTask *task = [FixtureCopyTask new]; task.isFinished = YES; ticket[@"task"] = task;
            task.oldMediaPersistentIDToNewClipMap = NSMapTable.strongToStrongObjectsMapTable;
            FixtureProject *copy = project(NO); copy.URL = source.URL; copy.mediaIdentifier = @"mapped";
            [task.oldMediaPersistentIDToNewClipMap setObject:copy forKey:source.persistentID];
            lib.projects = @[source, copy]; host = source;
            gRBNTransfer = ticket; gRBNPlan = plan; gRBN2Orig = source; gRBNBusy = YES;
            FixtureEditor *editor = [FixtureEditor new];
            editor.opened = ^(FixtureProject *p) {
                if (p != copy) return;
                if (stage == 0) { p.allAudioLanes = YES; p.ignoreLaneToggle = YES; }
                if (stage == 1) p.primaryObject.containedItems = @[];
                if (stage == 2) task.isCancelled = YES;
                if (stage == 3) host = other;
            };
            NSString *path = rbdup_storeFile(copy);
            __block BOOL changed = NO;
            if (stage == 4) copy.afterSave = ^{
                NSMutableDictionary *newer = [file() mutableCopy];
                newer[kPendingNative] = @"outside change";
                changed = [newer writeToFile:path atomically:YES];
            };
            @try {
                if (!rbn2_reserveCopy(copy, editor) || rbPlaybackPlan(copy.primaryObject)) return FAILED;
                if (stage == 5) {
                    // A verified completion can replace only this reservation.
                    NSDictionary *committed = rbn2_markCopy(copy, @"Native");
                    if (!committed || !rbIsNative(path) || ![rbPlaybackPlan(copy.primaryObject) isEqual:@{}] ||
                        !rbn2_markerHolds(copy, copy, lib, path, committed)) return FAILED;
                    // The delayed result must see the committed marker, not
                    // just its ID and flag, on the same mapped project.
                    NSMutableDictionary *reserved = [committed mutableCopy], *populated = [committed mutableCopy];
                    reserved[kPendingNative] = @"restored"; populated[@"busses"] = original[@"busses"];
                    for (NSDictionary *later in @[reserved, populated]) {
                        if (![later writeToFile:path atomically:YES] || rbn2_markerHolds(copy, copy, lib, path, committed) ||
                            ![later isEqual:[NSDictionary dictionaryWithContentsOfFile:path]]) return FAILED;
                    }
                    if (![committed writeToFile:path atomically:YES] || !rbn2_markerHolds(copy, copy, lib, path, committed)) return FAILED;
                    lib.projects = @[source];
                    if (rbn2_markerHolds(copy, copy, lib, path, committed)) return FAILED;
                    lib.projects = @[source, copy];
                    gRBNCopy = nil; rbn_finish(@"complete", NO);
                    // After cleanup a reopened copy plays and shares the
                    // marker. The populated variant is refused on both paths.
                    FixtureProject *reopened = project(NO); reopened.URL = source.URL; reopened.mediaIdentifier = @"mapped";
                    [gStore removeAllObjects]; rbNativeForget(path);
                    if (![rbPlaybackPlan(reopened.primaryObject) isEqual:@{}] ||
                        ![rbPlanForRequest(reopened.primaryObject, YES) isEqual:@{}] ||
                        ![populated writeToFile:path atomically:YES]) return FAILED;
                    [gStore removeAllObjects]; rbNativeForget(path);
                    if (rbPlaybackPlan(reopened.primaryObject) || rbPlanForRequest(reopened.primaryObject, YES) ||
                        ![original isEqual:[NSDictionary dictionaryWithContentsOfFile:rbdup_storeFile(source)]]) return FAILED;
                    host = source; continue;
                }
                rbn2_convertCopy(copy, lib, @"Original", @"Native", plan[@"roles"], plan[@"subs"], nil, NO, NO,
                    ^BOOL(NSString *step) { return YES; });
                NSDictionary *pending = [NSDictionary dictionaryWithContentsOfFile:path];
                if (gRBNBusy || gRBNCopy || gRBNTransfer || rb_converting(copy) || !pending[kPendingNative] ||
                    ![gRBNLast containsString:@"UNVERIFIED"] || ![gRBNLast containsString:path.lastPathComponent] ||
                    host != (stage == 3 ? other : source) || copy.removeCalls ||
                    ![original isEqual:[NSDictionary dictionaryWithContentsOfFile:rbdup_storeFile(source)]] ||
                    rbPlaybackPlan(copy.primaryObject) || rbPlanForRequest(copy.primaryObject, YES)) return FAILED;
                if (stage == 0 && copy.laneToggles != 2) return FAILED;
                if (stage == 4 && (!changed || ![pending[kPendingNative] isEqual:@"outside change"] ||
                    ![copy.primaryObject.containedItems.firstObject isKindOfClass:FixtureCompound.class] ||
                    ![gRBNLast containsString:@"marker"])) return FAILED;
                FixtureProject *reopened = project(NO); reopened.URL = source.URL; reopened.mediaIdentifier = @"mapped";
                [gStore removeAllObjects];
                if (rbPlaybackPlan(reopened.primaryObject) || rbPlanForRequest(reopened.primaryObject, YES)) return FAILED;
                host = source; ++gRBGen;
                if (!fixtureOnlyMusic(source, nil) || ![doShowUser() hasPrefix:@"shown:"] ||
                    clipOn(rbm_clipFor(rbm_root(), @"dialogue"))) return FAILED;
            } @finally {
                copy.afterSave = nil; editor.opened = nil;
                if (gRBNBusy) rbn_finish(@"fixture stopped", NO);
            }
        }
        return YES;
    });
    test("compound selection reads every connected lane and range and lets a nested tail follow its parent", ^BOOL{
        project(NO);
        FFAnchoredClip *item = host.primaryObject.containedItems.firstObject;
        FFAnchoredClip *tail = makeClip(@"Tail", @"alice", 1), *nested = makeClip(@"Nested", @"alice", 1), *top = makeClip(@"Top", @"alice", 1);
        tail.actualAnchoredLane = 1; nested.actualAnchoredLane = -1; top.actualAnchoredLane = 2;
        tail.anchoredItems = @[nested];
        FixtureAnnotation *marker = [FixtureAnnotation new];
        marker.clippedRange = CMTimeRangeMake(kCMTimeZero, CMTimeMake(864000, 1));
        item.anchoredItems = @[marker, tail]; host.primaryObject.anchoredItems = [@[top] mutableCopy];
        NSUInteger annotations = 0;
        NSArray *spine = @[item], *found = rbn2_connected(spine, host.primaryObject, &annotations);
        if (!rbn2_sameItems(found, (@[tail, top])) || annotations != 1) return FAILED;
        // An absent getter, a throwing getter and an unusable range are
        // unknown, never an annotation.
        item.anchoredItems = @[marker, tail, [NSObject new]];
        if (rbn2_connected(spine, host.primaryObject, NULL)) return FAILED;
        item.anchoredItems = @[marker, tail]; tail.throwLane = YES;
        if (rbn2_connected(spine, host.primaryObject, NULL)) return FAILED;
        tail.throwLane = NO; tail.clippedRange = CMTimeRangeMake(kCMTimeZero, kCMTimeZero);
        if (rbn2_connected(spine, host.primaryObject, NULL)) return FAILED;
        tail.clippedRange = CMTimeRangeMake(kCMTimeZero, CMTimeMake(10, 1));
        return rbn2_sameItems(rbn2_connected(spine, host.primaryObject, NULL), (@[tail, top]));
    });
    test("Native conversion submits no compound with an unreadable connected lane and keeps a marker with its clip", ^BOOL{
        for (int unreadable = 0; unreadable < 2; ++unreadable) {
            FixtureProject *source = project(YES);
            source.primaryObject.anchoredItems[0].localAudioEffects.gain = 1;
            source.primaryObject.anchoredItems[1].isPlaybackEnabled = NO;
            source.primaryObject.anchoredItems[2].isPlaybackEnabled = YES;
            source.primaryObject.anchoredItems[2].localAudioEffects.gain = 1;
            if (![doHideUser() hasPrefix:@"hidden"]) return FAILED;
            NSDictionary *original = file();
            NSString *why = nil;
            NSDictionary *plan = rbn2_plan(rbm_root(), &why);
            if (!plan || [plan[@"subs"] count]) return FAILED;
            FixtureLibrary *lib = [FixtureLibrary new]; lib.URL = source.URL; lib.projects = @[source];
            NSMutableDictionary *ticket = [rbdup_capture(source, lib, YES) mutableCopy];
            FixtureCopyTask *task = [FixtureCopyTask new]; task.isFinished = YES; ticket[@"task"] = task;
            task.oldMediaPersistentIDToNewClipMap = NSMapTable.strongToStrongObjectsMapTable;
            FixtureProject *copy = project(NO); copy.URL = source.URL; copy.mediaIdentifier = @"mapped";
            [task.oldMediaPersistentIDToNewClipMap setObject:copy forKey:source.persistentID];
            lib.projects = @[source, copy]; host = source;
            gRBNTransfer = ticket; gRBNPlan = plan; gRBN2Orig = source; gRBNBusy = YES;
            FFAnchoredClip *item = copy.primaryObject.containedItems.firstObject;
            FFAnchoredClip *tail = makeClip(@"Tail", @"alice", 1), *nested = makeClip(@"Nested", @"alice", 1);
            for (FFAnchoredClip *clip in @[tail, nested]) {
                clip.sequence = copy; clip.mediaIdentifier = clip.displayName;
                clip.fileURL = [NSURL fileURLWithPath:[@"/Rushes" stringByAppendingPathComponent:clip.displayName]];
            }
            tail.actualAnchoredLane = 1; nested.actualAnchoredLane = -1; tail.anchoredItems = @[nested];
            FixtureAnnotation *marker = [FixtureAnnotation new];
            marker.clippedRange = CMTimeRangeMake(kCMTimeZero, CMTimeMake(864000, 1));
            item.anchoredItems = @[marker, tail];
            FixtureEditor *editor = [FixtureEditor new];
            // The connection becomes unreadable only after the copy opens.
            editor.opened = ^(FixtureProject *p) { if (p == copy) tail.throwLane = unreadable; };
            NSString *path = rbdup_storeFile(copy);
            // Without a lane fault, stop after the compound as stage 4 does.
            if (!unreadable) copy.afterSave = ^{
                NSMutableDictionary *newer = [file() mutableCopy];
                newer[kPendingNative] = @"outside change";
                [newer writeToFile:path atomically:YES];
            };
            fixtureCompoundSubmissions = [NSMutableArray array];
            @try {
                if (!rbn2_reserveCopy(copy, editor)) return FAILED;
                rbn2_convertCopy(copy, lib, @"Original", @"Native", plan[@"roles"], plan[@"subs"], nil, NO, NO,
                    ^BOOL(NSString *step) { return YES; });
                NSDictionary *pending = [NSDictionary dictionaryWithContentsOfFile:path];
                if (gRBNBusy || gRBNCopy || ![gRBNLast containsString:@"UNVERIFIED"] || !pending[kPendingNative] ||
                    host != source || copy.removeCalls || rbPlaybackPlan(copy.primaryObject) ||
                    ![original isEqual:[NSDictionary dictionaryWithContentsOfFile:rbdup_storeFile(source)]]) return FAILED;
                if (unreadable) {
                    if (fixtureCompoundSubmissions.count || ![gRBNLast containsString:@"could not inspect"] ||
                        copy.primaryObject.containedItems.firstObject != item) return FAILED;
                } else if (fixtureCompoundSubmissions.count != 1 ||
                           !rbn2_sameItems(fixtureCompoundSubmissions.firstObject, (@[item, tail]))) return FAILED;
            } @finally {
                copy.afterSave = nil; editor.opened = nil; fixtureCompoundSubmissions = nil;
                if (gRBNBusy) rbn_finish(@"fixture stopped", NO);
            }
        }
        return YES;
    });
    test("neither compound may acquire gain or a filter, and neutral components must stay neutral", ^BOOL{
        project(YES);
        FFAnchoredClip *layer = makeClip(@"Compound", nil, 1);
        if (!rbn2_localStack(layer, nil, NO)) return FAILED;
        layer.localAudioEffects.gain = 0.5;
        if (rbn2_localStack(layer, nil, NO) || !rbn2_localStack(layer, dialogue(), NO)) return FAILED;
        NSXMLDocument *doc = fixtureNestedExport();
        for (NSXMLElement *ref in [doc nodesForXPath:@"//ref-clip" error:nil]) {
            for (NSXMLElement *extra in @[rbn_el(@"adjust-volume", @{@"amount":@"-30dB"}), rbn_el(@"filter-audio", @{@"ref":@"p"})]) {
                [ref addChild:extra]; if (!fixtureExportStatus(doc, NO)) return FAILED; [extra detach];
            }
        }
        FixtureLayout *main = layout(@"dialogue"), *music = layout(@"music");
        main.extra = @[music]; main.layoutMode = 2;
        if (!fixtureExportStatus(doc, YES) || !rbn2_verifyComponents(main, 2, @{})) return FAILED;
        music.effectStack.gain = 0.7;
        if (rbn2_verifyComponents(main, 2, @{})) return FAILED;
        music.effectStack.gain = 1; music.effectStack.noState = YES;
        return !rbn2_verifyComponents(main, 2, @{});
    });
    test("Native wrappers require a unique muted source, its parent and the actual Master level", ^BOOL{
        NSXMLDocument *doc = fixtureNestedExport();
        NSXMLElement *outer = [[doc nodesForXPath:@"//ref-clip[@ref='m1']" error:nil] firstObject];
        NSXMLElement *inner = [[doc nodesForXPath:@"//ref-clip[@ref='m2']" error:nil] firstObject];
        FixtureStack *master = [FixtureStack new]; master.gain = pow(10, -6.0/20);
        gRBNPlan = @{@"roles":@{}, @"subs":@{@"alice":@{@"name":@"Alice", @"silent":@YES}},
                     @"master":@{@"stack":master}, @"used":@{@"alice":@"dialogue", @"dialogue":@"dialogue"},
                     @"paths":@{@"alice":@"Dialogue.Alice", @"dialogue":@"Dialogue"}};
        @try {
            NSXMLElement *gain = rbn_el(@"adjust-volume", @{@"amount":@"-6dB"});
            [outer addChild:gain];
            if (!fixtureExportStatus(doc, NO)) return FAILED;
            NSXMLElement *mute = rbn_el(@"audio-role-source", @{@"role":@"Music.Alice", @"active":@"0"});
            [inner addChild:mute]; if (!fixtureExportStatus(doc, NO)) return FAILED;
            rbn_set(mute, @"role", @"Dialogue.Alice"); if (!fixtureExportStatus(doc, YES)) return FAILED;
            [inner addChild:[mute copy]]; if (!fixtureExportStatus(doc, NO)) return FAILED;
            [[inner.children lastObject] detach];
            rbn_set(mute, @"active", @"1"); if (!fixtureExportStatus(doc, NO)) return FAILED;
            rbn_set(mute, @"active", @"0"); rbn_set(gain, @"amount", @"-30dB"); if (!fixtureExportStatus(doc, NO)) return FAILED;
            rbn_set(gain, @"amount", @"-6dB"); [mute addChild:rbn_el(@"filter-audio", @{@"ref":@"p"})];
            return fixtureExportStatus(doc, NO);
        } @finally { gRBNPlan = nil; }
    });
    test("wrapper processing must retain original effect identities and order after renumbering", ^BOOL{
        NSXMLDocument *doc = fixtureNestedExport();
        NSXMLElement *res = rbn_child(doc.rootElement, @"resources");
        FixtureStack *planned = [FixtureStack new]; planned.gain = 1;
        FixtureEffect *a = [FixtureEffect new], *b = [FixtureEffect new];
        a.effectID = @"Compressor"; a.parameter = @1; a.enabled = YES;
        b.effectID = @"Limiter"; b.parameter = @1; b.enabled = YES;
        planned.effects = @[a, b];
        for (int sub = 0; sub < 2; ++sub) {
            NSString *uid = sub ? @"alice" : @"dialogue";
            NSXMLElement *ref = rbn_el(@"ref-clip", @{}), *src = rbn_el(@"audio-role-source", @{@"role":uid});
            [ref addChild:src];
            NSXMLElement *first = rbn_el(@"filter-audio", @{@"ref":@"p"}), *last = rbn_el(@"filter-audio", @{@"ref":@"q"});
            [src addChild:first]; [src addChild:last];
            NSDictionary *buses = @{uid:@{@"stack":planned}};
            NSArray *expected = rbn2_audioXML(src, rbn_idsig(res), (RBNTime){0, 1});
            gRBNPlan = @{@"audioXML":@{uid:expected}};
            @try {
                if (!rbn2_wrapper(ref, buses, sub, rbn_idsig(res))) return FAILED;
                NSXMLElement *resource = [[res elementsForName:@"effect"] firstObject];
                rbn_set(resource, @"id", @"new"); rbn_set(first, @"ref", @"new");
                NSXMLElement *original = [[doc nodesForXPath:@"//asset-clip/filter-audio" error:nil] firstObject];
                rbn_set(original, @"ref", @"new");
                if (!rbn2_wrapper(ref, buses, sub, rbn_idsig(res))) return FAILED;
                [first detach]; [src addChild:first];
                if (rbn2_wrapper(ref, buses, sub, rbn_idsig(res))) return FAILED;
                rbn_set(resource, @"id", @"p"); rbn_set(original, @"ref", @"p");
            } @finally { gRBNPlan = nil; }
        }
        return YES;
    });
    test("conversion needs a mapped duplicate, a reloaded complete tree and every audio lane off", ^BOOL{
        FixtureProject *original = project(YES);
        FixtureLibrary *lib = [FixtureLibrary new]; lib.URL = original.URL; lib.projects = @[original];
        NSSet *before = rbn2_projectSet(lib);
        unsigned long epoch = gStreamEpoch;
        NSMutableDictionary *ticket = [rbdup_capture(original, lib, YES) mutableCopy];
        FixtureCopyTask *task = [FixtureCopyTask new]; task.isFinished = YES;
        task.oldMediaPersistentIDToNewClipMap = NSMapTable.strongToStrongObjectsMapTable;
        FixtureProject *copy = project(YES); copy.URL = original.URL; copy.mediaIdentifier = @"new";
        [task.oldMediaPersistentIDToNewClipMap setObject:copy forKey:original.persistentID];
        ticket[@"task"] = task; lib.projects = @[original, copy];
        gRBNTransfer = ticket; gRBN2Orig = original; gRBNBusy = YES;
        id root = copy.primaryObject;
        BOOL (^reload)(NSString *) = ^BOOL(NSString *why) { return YES; };
        @try {
            if (rbn2_copyCandidate(lib, before, original) != copy || rb_converting(original) ||
                rb_converting(copy) || !rbPlaybackPlan(root)[@"master"]) return FAILED;
            rbn_beginCopy(copy, storeFile());
            if (!gEnabled || gStreamEpoch != epoch || !rb_converting(copy) || rb_converting(original) ||
                ![rbPlaybackPlan(root) isEqual:@{}] || !rbPlaybackPlan(original.primaryObject)[@"master"]) return FAILED;
            copy.allAudioLanes = YES; copy.focus = 2; copy.ignoreLaneToggle = YES;
            if (rbn2_prepareLanes(copy, root, reload) || copy.laneToggles != 2 || copy.focus != 2) return FAILED;
            NSString *why = nil;
            if (rb_removeClips(copy, root, [copy.primaryObject.anchoredItems copy]) ||
                rbn2_compound(copy, root, @"No edit", &why) || ![why containsString:@"Audio Lanes"]) return FAILED;
            copy.throwLaneToggle = YES;
            if (rbn2_prepareLanes(copy, root, reload)) return FAILED;
            copy.throwLaneToggle = NO; copy.missingManager = YES;
            if (rbn2_prepareLanes(copy, root, reload)) return FAILED;
            copy.missingManager = NO; copy.allAudioLanes = NO;
            copy.expanded = YES; copy.delayChild = YES;
            for (int i = 0; i < 2; ++i)
                if (rbn2_prepareLanes(copy, root, reload) || copy.focus != 2 || copy.removeCalls) return FAILED;
            copy.delayChild = NO;
            copy.childLane = [FixtureProject new]; copy.childLane.laneUID = @"alice";
            copy.childLane.allAudioLanes = YES; copy.childLane.focus = 2;
            if (rbn2_prepareLanes(copy, root, reload) || copy.removeCalls || copy.childLane.focus != 2) return FAILED;
            copy.expanded = NO; copy.childLane = nil;
            copy.extraLane = [FixtureProject new]; copy.extraLane.laneUID = @"music";
            copy.extraLane.allAudioLanes = YES;
            if (rbn2_prepareLanes(copy, root, reload) || copy.focus != 2 || copy.removeCalls || !intact(0.5)) return FAILED;
            copy.ignoreLaneToggle = NO;
            if (rbn2_prepareLanes(copy, root, ^BOOL(NSString *s) { return NO; })) return FAILED;
            if (rbn2_prepareLanes(copy, root, ^BOOL(NSString *s) { host = original; return YES; })) return FAILED;
            host = copy;
            if (!rbn2_prepareLanes(copy, root, reload) || copy.focus || copy.allAudioLanes ||
                copy.extraLane.allAudioLanes || !rbn2_editableCopy(copy, root)) return FAILED;
            task.isCancelled = YES;
            if (rbn2_editableCopy(copy, root) || copy.removeCalls || original.removeCalls || !intact(0.5)) return FAILED;
        } @finally { rbn_finish(@"fixture", NO); }
        return gEnabled && !gRBNBusy && gStreamEpoch == epoch && !rb_converting(copy) &&
            !rb_converting(original) && rbPlaybackPlan(root)[@"master"] && rbPlaybackPlan(original.primaryObject)[@"master"];
    });
    test("each wrapper must carry audio and video and cannot acquire another edit", ^BOOL{
        NSXMLDocument *doc = fixtureNestedExport();
        if (!fixtureExportStatus(doc, YES)) return FAILED;
        for (NSXMLElement *ref in [doc nodesForXPath:@"//ref-clip" error:nil]) {
            for (NSString *mode in @[@"video", @"audio"]) {
                rbn_set(ref, @"srcEnable", mode);
                if (!fixtureExportStatus(doc, NO)) return FAILED;
            }
            rbn_set(ref, @"srcEnable", @"all");
            NSXMLElement *extra = rbn_el(@"asset-clip", @{@"ref":@"a", @"offset":@"2s", @"lane":@"-1"});
            [ref addChild:extra];
            if (!fixtureExportStatus(doc, NO)) return FAILED;
            [extra detach];
            if (!fixtureExportStatus(doc, YES)) return FAILED;
        }
        return YES;
    });
    test("ordered processing and original media identity survive resource renumbering only", ^BOOL{
        NSXMLDocument *doc = fixtureNestedExport();
        NSXMLElement *asset = [[doc nodesForXPath:@"//asset" error:nil] firstObject];
        NSXMLElement *clip = [[doc nodesForXPath:@"//asset-clip" error:nil] firstObject];
        rbn_set(asset, @"id", @"renumbered"); rbn_set(clip, @"ref", @"renumbered");
        if (!fixtureExportStatus(doc, YES)) return FAILED;
        NSXMLElement *source = rbn_child(asset, @"media-rep");
        rbn_set(source, @"src", @"file:///Replacement.wav");
        if (!fixtureExportStatus(doc, NO)) return FAILED;
        rbn_set(source, @"src", @"file:///Tone.wav");
        if (!fixtureExportStatus(doc, YES)) return FAILED;
        NSXMLElement *first = rbn_child(clip, @"filter-audio"); [first detach]; [clip addChild:first];
        return fixtureExportStatus(doc, NO);
    });
    test("nested source changes and reference cycles invalidate the export", ^BOOL{
        NSXMLDocument *doc = fixtureNestedExport();
        NSXMLElement *res = rbn_child(doc.rootElement, @"resources");
        NSXMLElement *clip = [[doc nodesForXPath:@"//asset-clip" error:nil] firstObject];
        NSXMLElement *nested = rbn_el(@"media", @{@"id":@"n", @"uid":@"Nested"});
        NSXMLElement *sq = rbn_el(@"sequence", @{@"format":@"v", @"duration":@"10s"});
        NSXMLElement *spine = rbn_el(@"spine", @{});
        NSXMLElement *source = [clip copy]; [spine addChild:source]; [sq addChild:spine]; [nested addChild:sq]; [res addChild:nested];
        NSXMLElement *old = rbn_descendants(gRBN2OrigSeq, @"asset-clip", nil).firstObject;
        for (NSXMLElement *item in @[clip, old]) {
            [item setName:@"ref-clip"]; [item setChildren:@[]]; rbn_set(item, @"ref", @"n");
        }
        gRBN2OrigSig = rbn_idsig(res);
        if (!fixtureExportStatus(doc, YES)) return FAILED;
        rbn_set(source, @"enabled", @"0");
        if (!fixtureExportStatus(doc, NO)) return FAILED;
        rbn_set(source, @"enabled", nil); rbn_set(source, @"ref", @"n");
        return fixtureExportStatus(doc, NO);
    });
    test("the committed layout must preserve the other channels and any explicit mute", ^BOOL{
        FixtureLayout *main = layout(@"dialogue"), *music = layout(@"music");
        main.layoutMode = 2; main.extra = @[music];
        if (!rbn2_verifyComponents(main, 2, @{})) return FAILED;
        music.enabled = NO;
        NSDictionary *silent = @{@"music":@{@"name":@"Music", @"silent":@YES}};
        if (rbn2_verifyComponents(main, 2, @{}) || !rbn2_verifyComponents(main, 2, silent)) return FAILED;
        NSXMLElement *ref = rbn_el(@"ref-clip", @{});
        [ref addChild:rbn_el(@"audio-role-source", @{@"role":@"Music", @"active":@"0"})];
        return !rbn2_wrapper(ref, @{}, NO, @{}) && rbn2_wrapper(ref, silent, NO, @{});
    });
    test("effect switches remain distinct from numbers across exports", ^BOOL{
        return ![rbn_plainText(@YES, 0) isEqual:rbn_plainText(@1, 0)] &&
            ![rbn_plainText(@NO, 0) isEqual:rbn_plainText(@0, 0)] &&
            [rbn_plainText(@1, 0) isEqual:rbn_plainText(@1LL, 0)];
    });
    test("an effect state is compared by content whatever its archived key order", ^BOOL{
        NSXMLElement *(^text)(NSString *, BOOL) = ^(NSString *value, BOOL reversed) {
            NSKeyedArchiver *archiver = [[NSKeyedArchiver alloc] initRequiringSecureCoding:NO];
            [archiver encodeObject:@{@"type":@7, @"data":[value dataUsingEncoding:NSUTF8StringEncoding]} forKey:@"effectState"];
            [archiver finishEncoding];
            NSData *raw = archiver.encodedData;
            if (reversed) {
                NSMutableDictionary *plist = [NSPropertyListSerialization propertyListWithData:raw
                    options:NSPropertyListMutableContainers format:NULL error:nil];
                for (id object in plist[@"$objects"]) if ([object isKindOfClass:NSDictionary.class] && object[@"NS.keys"])
                    for (NSString *k in @[@"NS.keys", @"NS.objects"]) [object setObject:[object[k] reverseObjectEnumerator].allObjects forKey:k];
                raw = [NSPropertyListSerialization dataWithPropertyList:plist format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
            }
            NSXMLElement *data = rbn_el(@"data", @{@"key":@"effectState"});
            data.stringValue = [raw base64EncodedStringWithOptions:0];
            NSXMLElement *filter = rbn_el(@"filter-audio", @{@"name":@"EQ"}); [filter addChild:data];
            return filter;
        };
        NSXMLElement *a = text(@"one", NO), *b = text(@"one", YES), *c = text(@"two", NO);
        if ([a.XMLString isEqual:b.XMLString]) return FAILED;
        NSMutableString *sa = [NSMutableString string], *sb = [NSMutableString string], *sc = [NSMutableString string];
        rbn_canonSorted(a, @{}, sa, NO); rbn_canonSorted(b, @{}, sb, NO); rbn_canonSorted(c, @{}, sc, NO);
        return [rbn_canonOf(a, @{}, NULL) isEqual:rbn_canonOf(b, @{}, NULL)] && ![rbn_canonOf(a, @{}, NULL) isEqual:rbn_canonOf(c, @{}, NULL)] &&
            [sa isEqual:sb] && ![sa isEqual:sc];
    });
    test("a finished copy fills only its new mapped project and keeps destination settings", ^BOOL{
        FixtureProject *src = project(YES); toggle();
        NSDictionary *saved = file()[@"busses"];
        FixtureProject *existing = project(NO);
        FixtureLibrary *lib = [FixtureLibrary new]; lib.URL = existing.URL; lib.projects = @[existing];
        NSString *existingKey = storeFile();
        NSDictionary *view = @{@"focus":@"mine", @"busses":@{}};
        [NSFileManager.defaultManager createDirectoryAtPath:existingKey.stringByDeletingLastPathComponent
            withIntermediateDirectories:YES attributes:nil error:nil];
        [view writeToFile:existingKey atomically:YES];
        NSMutableDictionary *ticket = [rbdup_capture(src, lib, YES) mutableCopy];
        FixtureCopyTask *task = [FixtureCopyTask new]; ticket[@"task"] = task;
        task.oldMediaPersistentIDToNewClipMap = NSMapTable.strongToStrongObjectsMapTable;
        [task.oldMediaPersistentIDToNewClipMap setObject:existing forKey:src.persistentID];
        task.isFinished = YES;
        if (!ticket || rbdup_completed(ticket)) return FAILED;
        FixtureProject *copy = project(NO); copy.URL = lib.URL; copy.mediaIdentifier = @"new-id";
        [view writeToFile:storeFile() atomically:YES];
        lib.projects = @[existing,copy];
        [task.oldMediaPersistentIDToNewClipMap setObject:copy forKey:src.persistentID];
        task.isFinished = NO;
        if (rbdup_completed(ticket)) return FAILED;
        task.isFinished = YES; task.isCancelled = YES;
        rbdup_finishTransfer(ticket, 7);
        if (![view isEqual:file()]) return FAILED;
        task.isCancelled = NO; rbdup_finishTransfer(ticket, 7);
        return saved.count == 3 && [saved isEqual:file()[@"busses"]] && [file()[@"focus"] isEqual:@"mine"] &&
            [view isEqual:[NSDictionary dictionaryWithContentsOfFile:existingKey]];
    });
    test("browser stand-ins are followed to the projects they name", ^BOOL{
        FixtureProject *src = project(YES); toggle();
        NSDictionary *saved = file()[@"busses"]; NSString *sourceKey = storeFile();
        FixtureProject *copy = project(NO); copy.mediaIdentifier = @"new-id";
        FixtureStandIn *from = [FixtureStandIn new], *to = [FixtureStandIn new];
        from.targetSequenceRecord = src; to.targetSequenceRecord = copy;
        from.URL = src.URL; to.URL = copy.URL; from.persistentID = @"from"; to.persistentID = @"to";
        from.mediaIdentifier = to.mediaIdentifier = @"dummy"; from.isProject = to.isProject = YES;
        FixtureLibrary *lib = [FixtureLibrary new]; lib.URL = copy.URL; lib.projects = @[];
        NSMutableDictionary *ticket = [rbdup_capture(from, lib, YES) mutableCopy];
        if (![[ticket[@"sources"] allKeys] isEqual:@[sourceKey]]) return FAILED;
        FixtureHostTask *task = [FixtureHostTask new]; ticket[@"task"] = task;
        task.oldMediaPersistentIDToNewClipMap = NSMapTable.strongToStrongObjectsMapTable;
        [task.oldMediaPersistentIDToNewClipMap setObject:to forKey:from.persistentID];
        if (rbdup_completed(ticket)) return FAILED;
        lib.projects = @[copy];
        if (rbdup_completed(ticket)[sourceKey] != copy) return FAILED;
        rbdup_finishTransfer(ticket, 7);
        return saved.count == 3 && [saved isEqual:file()[@"busses"]];
    });
    test("late Duplicate completion transfers the original mute and automation timebase", ^BOOL{
        FixtureProject *src = project(YES); doHideUser();
        NSDictionary *original = file();
        FixtureProject *dst = project(NO);
        FixtureLibrary *lib = [FixtureLibrary new]; lib.URL = dst.URL; lib.projects = @[];
        NSMutableDictionary *ticket = [rbdup_capture(src, lib, YES) mutableCopy];
        FixtureCopyTask *task = [FixtureCopyTask new]; ticket[@"task"] = task;
        task.oldMediaPersistentIDToNewClipMap = NSMapTable.strongToStrongObjectsMapTable;
        host = src;
        if (!ticket || !rbx_setMuted(@"dialogue", YES)) return FAILED;
        src.start = CMTimeMake(3600, 1);
        if (!rbs_sync(storeFile(), src) || [original[@"busses"] isEqual:file()[@"busses"]]) return FAILED;
        host = dst; task.isFinished = YES; lib.projects = @[dst];
        [task.oldMediaPersistentIDToNewClipMap setObject:dst forKey:src.persistentID];
        rbdup_finishTransfer(ticket, 7);
        return [original[@"busses"] isEqual:file()[@"busses"]] && [original[@"startTime"] isEqual:file()[@"startTime"]] &&
            [original[@"startTC"] isEqual:file()[@"startTC"]];
    });
    test("a mix created after Duplicate cannot populate a previously empty source snapshot", ^BOOL{
        FixtureProject *src = project(YES), *dst = project(NO);
        FixtureLibrary *lib = [FixtureLibrary new]; lib.URL = dst.URL; lib.projects = @[];
        NSMutableDictionary *ticket = [rbdup_capture(src, lib, YES) mutableCopy];
        FixtureCopyTask *task = [FixtureCopyTask new]; ticket[@"task"] = task;
        task.oldMediaPersistentIDToNewClipMap = NSMapTable.strongToStrongObjectsMapTable;
        host = src; doHideUser(); if (!file() || !ticket) return FAILED;
        host = dst; task.isFinished = YES; lib.projects = @[dst];
        [task.oldMediaPersistentIDToNewClipMap setObject:dst forKey:src.persistentID];
        rbdup_finishTransfer(ticket, 7);
        return !file();
    });
    test("a same-ID move requires a new project in the destination and keeps its source", ^BOOL{
        FixtureProject *src = project(YES); toggle();
        NSString *sourceKey = storeFile(); NSDictionary *saved = file();
        FixtureProject *copy = project(NO);
        FixtureLibrary *lib = [FixtureLibrary new]; lib.URL = copy.URL; lib.projects = @[];
        NSMutableDictionary *ticket = [rbdup_capture(src, lib, NO) mutableCopy];
        FixtureCopyTask *task = [FixtureCopyTask new]; ticket[@"task"] = task;
        task.oldMediaPersistentIDToNewClipMap = NSMapTable.strongToStrongObjectsMapTable;
        [task.oldMediaPersistentIDToNewClipMap setObject:copy forKey:src.persistentID];
        task.isFinished = YES; lib.projects = nil;
        if (rbdup_completed(ticket)) return FAILED;
        lib.projects = @[copy]; rbdup_finishTransfer(ticket, 7);
        return [saved isEqual:[NSDictionary dictionaryWithContentsOfFile:sourceKey]] &&
            [saved[@"busses"] isEqual:file()[@"busses"]] && file()[kOffRecovery];
    });
    test("a second duplicate of the very same original cannot stand in for the cancelled command", ^BOOL{
        FixtureProject *orig = project(YES);
        FixtureLibrary *lib = [FixtureLibrary new]; lib.URL = orig.URL; lib.projects = @[orig];
        NSSet *before = rbn2_projectSet(lib);
        gRBN2Orig = orig; tRBNTaskCount = 0; tRBNCommand = YES;
        gRBDupOrig = fixturePrepare; fixtureTask = [FixtureCopyTask new];
        fixtureTask.oldMediaPersistentIDToNewClipMap = NSMapTable.strongToStrongObjectsMapTable;
        rbdup_prepareMove(nil, NULL, orig, lib, nil, YES, NO, NO, NULL);
        tRBNCommand = NO;
        FixtureProject *backup = project(YES); backup.URL = orig.URL; backup.mediaIdentifier = @"backup";
        FixtureProject *copy = project(YES); copy.URL = orig.URL; copy.mediaIdentifier = @"requested";
        host = orig; lib.projects = @[orig,backup];
        [fixtureTask.oldMediaPersistentIDToNewClipMap setObject:copy forKey:orig.persistentID];
        fixtureTask.isFinished = YES; fixtureTask.isCancelled = YES;
        BOOL safe = !rbn2_copyCandidate(lib, before, orig);
        fixtureTask.isCancelled = NO;
        safe = safe && !rbn2_copyCandidate(lib, before, orig);
        lib.projects = @[orig,backup,copy];
        safe = safe && rbn2_copyCandidate(lib, before, orig) == copy;
        gRBNTransfer = nil; gRBN2Orig = nil; fixtureTask = nil;
        return safe && !backup.removeCalls && !copy.removeCalls;
    });
    test("nested audio beneath a video or caption role remains in the native mute plan", ^BOOL{
        project(YES);
        FixtureRoot *root = host.primaryObject;
        FixtureRole *picture = role(@"picture", @"Picture", nil), *music = role(@"music", @"Music", nil);
        FFAnchoredCollection *parent = [FFAnchoredCollection new];
        parent.roles = [NSSet setWithObject:picture]; parent.anchoredItems = @[];
        FFAnchoredMediaComponent *audio = [FFAnchoredMediaComponent new];
        audio.roles = [NSSet setWithObject:host.roleMap[@"alice"]]; audio.containedItems = audio.anchoredItems = @[];
        parent.containedItems = @[audio];
        FFAnchoredClip *second = makeClip(@"Score", nil, 1); second.roles = [NSSet setWithObject:music];
        root.containedItems = @[parent, second];
        root.roles = [NSSet setWithObjects:host.roleMap[@"alice"], music, picture, host.roleMap[@"master"], nil];
        for (NSString *kind in @[@"V", @"C"]) {
            picture.kind = kind;
            NSString *failure = nil;
            NSDictionary *plan = rbn2_plan(root, &failure);
            if (failure || ![plan[@"subs"][@"alice"][@"silent"] boolValue] || !plan[@"roles"][@"dialogue"] ||
                !plan[@"used"][@"music"] || !subRoleMapRaw(root)[@"alice"]) return FAILED;
        }
        parent.containedItems = (id)@"unreadable";
        NSString *failure = nil;
        return !rbn2_plan(root, &failure) && failure && !host.removeCalls;
    });
    test("only a covered internal default may be omitted while connected audio is still visited", ^BOOL{
        project(YES);
        FixtureRoot *root = host.primaryObject;
        FFAnchoredClip *parent = root.containedItems.firstObject;
        FFAnchoredMediaComponent *child = [FFAnchoredMediaComponent new];
        FixtureRole *other = role(@"other", @"Dialogue-1", host.roleMap[@"dialogue"]);
        child.roles = [NSSet setWithObject:other]; child.containedItems = @[];
        child.anchoredItems = @[makeClip(@"Connected", @"alice", 1)];
        parent.containedItems = @[child];
        NSString *failure = nil;
        if (rbn2_plan(root, &failure) || !failure) return FAILED;
        other.isSystemGeneratedSubRole = YES; failure = nil;
        NSDictionary *plan = rbn2_plan(root, &failure);
        if (!plan || failure || plan[@"used"][@"other"] || !plan[@"subs"][@"alice"]) return FAILED;
        root.roles = [root.roles setByAddingObject:other];
        return !rbn2_plan(root, &failure) && failure && !host.removeCalls;
    });
    test("a clip's own role wins over its component's import default, and gaps have no role", ^BOOL{
        project(YES);
        FixtureRoot *root = host.primaryObject;
        FixtureRole *stale = role(@"stale", @"Dialogue-1", host.roleMap[@"dialogue"]);
        stale.isSystemGeneratedSubRole = YES;
        FFAnchoredMediaComponent *audio = [FFAnchoredMediaComponent new];
        audio.roles = [NSSet setWithObject:stale]; audio.mediaIdentifier = @"recording";
        FFAnchoredCollection *clip = [FFAnchoredCollection new];
        FFAnchoredMediaComponent *camera = [FFAnchoredMediaComponent new], *channel = [FFAnchoredMediaComponent new];
        FixtureRole *picture = role(@"picture", @"Video", nil); picture.kind = @"V";
        camera.roles = [NSSet setWithObject:picture]; channel.mediaIdentifier = camera.mediaIdentifier = @"recording";
        channel.roles = [NSSet setWithObject:role(@"music4", @"Music-4", role(@"music", @"Music", nil))];
        camera.anchoredItems = @[audio, channel];
        clip.roles = [NSSet setWithObjects:host.roleMap[@"alice"], picture, nil]; clip.containedItems = @[camera];
        clip.mediaIdentifier = @"recording";
        FFAnchoredGapGeneratorComponent *gap = [FFAnchoredGapGeneratorComponent new], *inner = [FFAnchoredGapGeneratorComponent new];
        FFAnchoredCollection *audioOnly = [FFAnchoredCollection new];
        inner.mediaIdentifier = @"gap"; inner.anchoredItems = @[channel];
        audioOnly.roles = [NSSet setWithObject:host.roleMap[@"alice"]]; audioOnly.containedItems = @[inner];
        gap.mediaIdentifier = @"gap"; gap.anchoredItems = @[makeClip(@"On the gap", @"alice", 1), audioOnly];
        root.containedItems = @[gap, clip]; gRBGen++;
        for (int elsewhere = 0; elsewhere < 2; ++elsewhere) {
            if (elsewhere) { // the default is also a real role of another clip
                FFAnchoredClip *other = makeClip(@"Other", nil, 1); other.roles = [NSSet setWithObject:stale];
                root.containedItems = @[gap, clip, other]; root.roles = [root.roles setByAddingObject:stale]; gRBGen++;
            }
            NSDictionary *used = rb_usage(root);
            if (!used[@"alice"] || !used[@"stale"] != !elsewhere || used[@"music"] || used[@"music4"] || !rb_mixCoverage(rbPlaybackPlan(root), root.roles, YES)) return FAILED;
        }
        return YES;
    });
    test("native preflight skips a dormant muted subrole and resumes it on reintroduction", ^BOOL{
        project(YES); doHideUser();
        FixtureRoot *root = host.primaryObject; NSString *failure = nil;
        NSArray *content = root.containedItems;
        root.containedItems = @[makeClip(@"Real dialogue", @"dialogue", 1)];
        NSDictionary *plan = rbn2_plan(root, &failure);
        if (failure || !plan[@"roles"][@"dialogue"] || [plan[@"roles"] count] != 1 ||
            [plan[@"subs"] count] || ![plan[@"notes"] count] || !file()[@"busses"][@"alice"]) return FAILED;
        root.containedItems = content;
        plan = rbn2_plan(root, &failure);
        return !failure && [plan[@"subs"][@"alice"][@"silent"] boolValue] && plan[@"master"][@"stack"];
    });
    test("Native Mix refuses a hidden subrole whose saved parent contradicts its assignment, as playback does", ^BOOL{
        project(YES);
        if (![doHideUser() hasPrefix:@"hidden"]) return FAILED;
        NSString *failure = nil;
        NSDictionary *matching = file(), *plan = rbn2_plan(rbm_root(), &failure);
        if (!plan || failure || ![plan[@"subs"][@"alice"][@"silent"] boolValue] ||
            ![matching[@"busses"][@"alice"][@"subMix"] boolValue]) return FAILED;
        for (int legacy = 0; legacy < 2; ++legacy) {
            // An explicit different parent, for example after restoring a
            // prior role layout, versus a legacy entry without one.
            NSMutableDictionary *disk = [matching mutableCopy], *buses = [disk[@"busses"] mutableCopy];
            NSMutableDictionary *alice = [buses[@"alice"] mutableCopy];
            if (legacy) [alice removeObjectForKey:@"main"]; else alice[@"main"] = @"music";
            buses[@"alice"] = alice; disk[@"busses"] = buses;
            if (![disk writeToFile:storeFile() atomically:YES]) return FAILED;
            [gStore removeAllObjects]; failure = nil;
            NSData *bytes = [NSData dataWithContentsOfFile:storeFile()];
            plan = rbn2_plan(rbm_root(), &failure);
            if (legacy) {
                if (!plan || failure || ![plan[@"subs"][@"alice"][@"silent"] boolValue] ||
                    !rbPlaybackPlan(rbm_root())) return FAILED;
                continue;
            }
            if (plan || ![failure containsString:@"parent role"] || rbPlaybackPlan(rbm_root()) ||
                rbPlanForRequest(rbm_root(), YES)) return FAILED;
            // The controller stops before Duplicate, without a transfer or
            // a store write, and reports the reason.
            // Hide above removed the mix clips. Conversion must remove nothing more.
            NSUInteger removals = host.removeCalls;
            NSString *result = rbn2_run(NO);
            if (gRBNBusy || gRBNTransfer || gRBN2Orig || ![result containsString:@"parent role"] ||
                ![result containsString:@"Nothing was converted"] || host.removeCalls != removals ||
                ![bytes isEqual:[NSData dataWithContentsOfFile:storeFile()]]) return FAILED;
        }
        return YES;
    });
    test("native preflight skips exact unity, retains a small change and refuses a missing assignment", ^BOOL{
        project(YES);
        FFAnchoredClip *bus = rbm_clipFor(rbm_root(), @"dialogue");
        NSString *failure = nil;
        bus.localAudioEffects.gain = 1;
        NSDictionary *plan = rbn2_plan(rbm_root(), &failure);
        if (!plan || plan[@"roles"][@"dialogue"]) return FAILED;
        bus.localAudioEffects.gain = 0.9999;
        plan = rbn2_plan(rbm_root(), &failure);
        if (!plan[@"roles"][@"dialogue"]) return FAILED;
        FFAnchoredClip *real = host.primaryObject.containedItems.firstObject;
        real.roles = [NSSet set];
        return !rbn2_plan(rbm_root(), &failure) && failure && !host.removeCalls;
    });
    test("native preflight refuses unreadable active buses and unresolved role mappings", ^BOOL{
        project(YES); NSString *failure = nil;
        FFAnchoredClip *clip = rbm_clipFor(rbm_root(), @"dialogue");
        clip.throwPlayback = YES;
        if (rbn2_plan(rbm_root(), &failure) || !failure) return FAILED;
        clip.throwPlayback = NO; clip.localAudioEffects.noState = YES;
        if (rbn2_plan(rbm_root(), &failure)) return FAILED;
        clip.localAudioEffects.noState = NO; doHideUser();
        gStore[storeFile()][@"dialogue"][@"subMix"] = @YES;
        return !rbn2_plan(rbm_root(), &failure) && file()[@"busses"][@"dialogue"];
    });
    test("working item changes and post-save reversion cannot confirm a native bus", ^BOOL{
        FixtureLayout *map = layout(@"alice"); map.working = layout(@"alice");
        if (apply(map, 1, @"alice", YES) || !map.enabled || map.working.enabled) return FAILED;
        map.working = nil;
        if (!apply(map, 1, @"alice", NO)) return FAILED;
        FixtureStack *want = [FixtureStack new]; want.gain = 0.6;
        NSDictionary *buses = @{@"alice":@{@"stack":want}};
        if (!rbn2_verifyComponents(map, 1, buses)) return FAILED;
        map.effectStack.gain = 1;
        return !rbn2_verifyComponents(map, 1, buses);
    });
    test("Native Mix checks effective layout and rate on the output and both compound sequences", ^BOOL{
        NSXMLDocument *doc = fixtureNestedExport();
        NSArray *sequences = [doc nodesForXPath:@"//sequence" error:nil];
        if (sequences.count != 3 || !fixtureExportStatus(doc, YES)) return FAILED;
        for (NSXMLElement *sequence in sequences) {
            rbn_set(sequence, @"audioLayout", @"surround");
            if (!fixtureExportStatus(doc, NO)) return FAILED;
            rbn_set(sequence, @"audioLayout", @"stereo");
            rbn_set(sequence, @"audioRate", @"96k");
            if (!fixtureExportStatus(doc, NO)) return FAILED;
            rbn_set(sequence, @"audioRate", @"48k");
            if (!fixtureExportStatus(doc, YES)) return FAILED;
        }
        rbn_set(gRBN2OrigSeq, @"audioRate", @"96k");
        gRBN2Format = rbn2_format(gRBN2OrigSeq, rbn_child(doc.rootElement, @"resources"));
        if (!fixtureExportStatus(doc, NO)) return FAILED;
        for (NSXMLElement *sequence in sequences) rbn_set(sequence, @"audioRate", @"96k");
        return fixtureExportStatus(doc, YES);
    });
    test("ambiguous export resources and changed clip settings cannot get the Created message", ^BOOL{
        NSXMLDocument *doc = fixtureNestedExport();
        NSXMLElement *level = [[doc nodesForXPath:@"//adjust-volume" error:nil] firstObject];
        rbn_set(level, @"amount", @"-6dB");
        if (!fixtureExportStatus(doc, NO)) return FAILED;
        rbn_set(level, @"amount", @"-3dB");
        if (!fixtureExportStatus(doc, YES)) return FAILED;
        [rbn_child(doc.rootElement, @"resources") addChild:rbn_el(@"media", @{@"id":@"m1"})];
        return fixtureExportStatus(doc, NO);
    });
    test("an unavailable export is unverified and still bypasses the mixer on the native copy", ^BOOL{
        project(YES);
        NSString *key = storeFile();
        NSDictionary *marker = @{@"id":key, @"native":@YES, @"busses":@{}};
        [NSFileManager.defaultManager createDirectoryAtPath:key.stringByDeletingLastPathComponent withIntermediateDirectories:YES
            attributes:nil error:nil];
        if (![marker writeToFile:key atomically:YES] || !fixtureExportStatus(nil, NO)) return FAILED;
        NSDictionary *plan = rbPlanForRequest(host.primaryObject, YES);
        return plan && !plan.count && [file() isEqual:marker];
    });
    test("matching inner edits do not excuse twelve extra outer frames or displaced media", ^BOOL{
        NSXMLElement *res = rbn_el(@"resources", @{});
        [res addChild:rbn_el(@"format", @{@"id":@"v", @"frameDuration":@"1/24s", @"width":@"1920"})];
        NSXMLElement *original = rbn_el(@"sequence", @{@"tcStart":@"5s", @"duration":@"10s", @"format":@"v"});
        NSXMLElement *outer = [original copy], *inner = [original copy];
        NSXMLElement *ref = rbn_el(@"ref-clip", @{@"duration":@"240/24s", @"offset":@"5s", @"start":@"5s"});
        NSDictionary *fmt = rbn2_format(original, res);
        if (rbn2_placement(original, fmt, outer, res, ref, inner)) return FAILED;
        rbn_set(outer, @"duration", @"252/24s");
        if (!rbn2_placement(original, fmt, outer, res, ref, inner)) return FAILED;
        rbn_set(outer, @"duration", @"10s"); rbn_set(ref, @"offset", @"6s");
        if (!rbn2_placement(original, fmt, outer, res, ref, inner)) return FAILED;
        rbn_set(ref, @"offset", @"5s"); rbn_set(inner, @"format", @"missing");
        if (!rbn2_placement(original, fmt, outer, res, ref, inner)) return FAILED;
        NSXMLElement *gap = rbn_el(@"gap", @{@"duration":@"1s", @"offset":@"14s"});
        NSXMLElement *last = rbn_el(@"asset-clip", @{@"duration":@"9s", @"offset":@"5s"});
        if (!rbn2_padding(gap, last, original)) return FAILED;
        [gap addChild:rbn_el(@"marker", @{})];
        return !rbn2_padding(gap, last, original);
    });
    test("Native Mix requests subroles inside and roles outside by named flags", ^BOOL{
        FixtureLayout *inner = layout(@"alice"), *outer = layout(@"dialogue");
        if (!apply(inner, 1, @"alice", NO) || !apply(outer, 2, @"dialogue", NO)) return FAILED;
        for (FixtureLayout *map in @[inner, outer]) {
            if (map.invalidFlags || map.begins != 2 || map.ends != 2 || map.effectStack.gain != 0.6) return FAILED;
        }
        return inner.layoutMode == 1 && outer.layoutMode == 2;
    });
    test("mute-only layout change is bracketed and verified", ^BOOL{
        FixtureLayout *map = layout(@"alice");
        map.layoutMode = 1;
        return apply(map, 1, @"alice", YES) && !map.enabled && map.begins == 1 && map.ends == 1 && !map.invalidFlags;
    });
    test("refused layout switch cannot report success", ^BOOL{
        FixtureLayout *map = layout(@"alice"); map.refuseMode = YES;
        return !apply(map, 1, @"alice", NO) && map.effectStack.gain == 1;
    });
    test("throwing layout switch closes the change", ^BOOL{
        FixtureLayout *map = layout(@"alice"); map.throwOnChange = YES;
        return !apply(map, 1, @"alice", NO) && map.begins == 1 && map.ends == 1;
    });
    test("refused mute cannot report success", ^BOOL{
        FixtureLayout *map = layout(@"alice"); map.refuseMute = YES;
        return !apply(map, 1, @"alice", YES);
    });
    test("a refused level copy cannot report success", ^BOOL{
        FixtureLayout *map = layout(@"alice"); map.effectStack.refuseGain = YES;
        return !apply(map, 1, @"alice", NO) && map.effectStack.gain == 1;
    });
    test("a partial UID cannot receive another role's effects", ^BOOL{
        FixtureLayout *map = layout(@"alice-two");
        return !apply(map, 1, @"alice", NO) && map.effectStack.gain == 1;
    });
    test("the edit check retains real media whose filename contains BusSilence", ^BOOL{
        NSXMLElement *asset = rbn_el(@"asset", @{@"name": @"BusSilence"});
        [asset addChild:rbn_el(@"media-rep", @{@"src": @"file:///MyBusSilenceRecording.mov"})];
        return !rbn_isSilentAsset(asset);
    });
    test("a learned ID cannot exclude real media, another representation or a marker", ^BOOL{
        NSXMLElement *asset = rbn_el(@"asset", @{@"uid": @"silence"});
        [asset addChild:rbn_el(@"media-rep", @{@"src": @"file:///Rushes/BusSilence.m4a"})];
        if (rbn_isSilentAsset(asset)) return FAILED;
        [asset addChild:rbn_el(@"media-rep", @{@"src": [NSURL fileURLWithPath:silenceFile()].absoluteString})];
        NSXMLElement *item = rbn_el(@"asset-clip", @{@"name": @"Mix", @"lane": @"-1"});
        if (rbn_isSilentAsset(asset) || !rbn_mixElement(item)) return FAILED;
        [item addChild:rbn_el(@"marker", @{})];
        return !rbn_mixElement(item);
    });
    test("an unrelated new project is not the Duplicate result", ^BOOL{
        FixtureProject *orig = project(YES);
        FixtureLibrary *lib = [FixtureLibrary new]; lib.URL = orig.URL; lib.projects = @[orig];
        NSSet *before = rbn2_projectSet(lib);
        NSMutableDictionary *ticket = [rbdup_capture(orig, lib, YES) mutableCopy];
        if (!ticket) return FAILED;
        FixtureCopyTask *task = [FixtureCopyTask new]; task.isFinished = YES;
        task.oldMediaPersistentIDToNewClipMap = NSMapTable.strongToStrongObjectsMapTable;
        ticket[@"task"] = task;
        FixtureProject *other = project(NO); other.URL = orig.URL; other.mediaIdentifier = @"unrelated";
        host = orig; lib.projects = @[orig, other];
        unsigned long epoch = gStreamEpoch;
        gRBNTransfer = ticket;
        gRBN2Orig = orig; gRBNBusy = YES;
        BOOL pending = gEnabled && !rb_converting(orig) && !rb_converting(other) &&
            !rbn2_copyCandidate(lib, before, orig) && rbPlaybackPlan(orig.primaryObject)[@"master"];
        rbn2_waitCopy(lib, before, @"original", @"copy", @{}, @{}, nil, NO, NO, 120);
        return pending && !gRBNBusy && !gRBNTransfer && !gRBN2Orig && gEnabled && gStreamEpoch == epoch &&
            !rb_converting(orig) && !rb_converting(other) && !gRBNConvertingFile &&
            [gRBNLast containsString:@"Could not identify a unique duplicate"] &&
            !other.removeCalls && !orig.removeCalls && intact(0.5) && rbPlaybackPlan(orig.primaryObject)[@"master"];
    });
    test("duplicate cleanup preserves a disabled engine", ^BOOL{
        FixtureProject *copy = project(YES);
        rbSetEngineEnabled(NO);
        unsigned long epoch = gStreamEpoch;
        gRBNBusy = YES;
        rbn_beginCopy(copy, storeFile());
        rbn_finish(@"Stopped", NO);
        return !gEnabled && !gRBNBusy && !gRBNConvertingFile && !rb_converting(copy) &&
            !gRBNTransfer && gStreamEpoch == epoch && !copy.removeCalls;
    });
    test("unavailable host does not stay busy or disable the mixer", ^BOOL{
        rbn_run(NO);
        return !gRBNBusy && gEnabled;
    });
}
