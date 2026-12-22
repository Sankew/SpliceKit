// Direct render callbacks and the main-thread edit/undo paths, without a
// running audio device, run loop, plugin installation or Final Cut process.
static void render(RBMeterSlot *slot, float *samples, UInt32 count, UInt32 channels,
                   UInt32 frames, long gen, AudioUnitRenderActionFlags extra) {
    AudioBufferList list = { .mNumberBuffers = 1, .mBuffers = {{channels, count * sizeof(float), samples}} };
    RBMeterRef ref = {slot, gen, 1};
    AudioUnitRenderActionFlags flags = kAudioUnitRenderAction_PostRender | extra;
    rbm_renderSamples(&ref, &flags, NULL, 0, frames, &list);
}
static FixtureStack *dialogue(void) { return rbm_stack(rbm_root(), @"dialogue", NO, NULL); }
static BOOL fixtureRefuseRoles, fixtureRefuseEffects, fixtureSync, fixtureCopyRoles;
static unsigned fixtureInnerCalls, fixtureInnerSuccess;
@interface FixtureGraph : NSObject
@property id anchoredObject;
@property (nonatomic, copy) NSSet *playRoles;
@property (nonatomic, copy) NSSet *requestedRoles;
@property (nonatomic, strong) id audioEffects;
@property BOOL isForPlayback;
@end
@implementation FixtureGraph
- (void)setPlayRoles:(NSSet *)value { if (!fixtureRefuseRoles) _playRoles = [value copy]; }
- (void)setAudioEffects:(id)value { if (!fixtureRefuseEffects) _audioEffects = value; }
- (void)addStreamAudioFlags:(int)flags {}
- (void *)graph { return NULL; }
- (void *)pullNode { return NULL; }
- (unsigned)pullElem { return 0; }
@end
// An assembled mix, distinct from a source stream, that can itself be a child.
@interface FixtureMix : NSObject
@end
@implementation FixtureMix
- (void *)graph { return NULL; }
- (void *)pullNode { return NULL; }
- (unsigned)pullElem { return 0; }
@end
static NSMutableArray *fixtureChildren;
static int fixtureFailAt;
static void *fixtureAdjust(id src, SEL sel, id opts) { return (__bridge void *)opts; }
static void *fixtureStream(id src, SEL sel, void *ctx, id opts) {
    FixtureGraph *graph = [FixtureGraph new];
    graph.requestedRoles = msg0(opts, "playRoles");
    rb_adjust(src, sel, graph);
    [fixtureChildren addObject:graph];
    if (fixtureSync && graph.playRoles && objc_getAssociatedObject(graph.playRoles, &rbRequestTag)) {
        FixtureGraph *request = [FixtureGraph new];
        request.playRoles = fixtureCopyRoles ? [[NSSet alloc] initWithArray:graph.playRoles.allObjects] : graph.playRoles;
        fixtureInnerCalls++;
        id nested = (__bridge_transfer id)rb_newStream(src, sel, ctx, request);
        if (nested) fixtureInnerSuccess++;
        // Deliberately ignore a refused inner build, as a host can.
    }
    return (__bridge_retained void *)graph;
}
static int fixtureConnect(void *g, void *node, void *other, void *otherNode, unsigned index, unsigned element) {
    return (int)index == fixtureFailAt ? -1 : 0;
}
static AudioUnit fixtureNoUnit(void *graph, void *node) { return NULL; }
static BOOL fixtureCaller(BOOL (^body)(FixtureGraph *, FixtureGraph *)) {
    __typeof__(gOrigNew) oldNew = gOrigNew;
    __typeof__(gOrigAdjust) oldAdjust = gOrigAdjust;
    __typeof__(G_ConnectExt) oldConnect = G_ConnectExt;
    __typeof__(G_GetAU) oldGetAU = G_GetAU;
    BOOL oldMeters = gWantMeters, oldForce = gMeterForce;
    G_GetAU = fixtureNoUnit; gWantMeters = gMeterForce = NO;
    gOrigNew = fixtureStream; gOrigAdjust = fixtureAdjust; G_ConnectExt = fixtureConnect;
    fixtureFailAt = -1; fixtureInnerCalls = fixtureInnerSuccess = 0;
    fixtureChildren = [NSMutableArray array];
    prefs[@"RBMasterBus"] = @NO;
    FixtureGraph *src = [FixtureGraph new]; src.anchoredObject = host.primaryObject;
    @try { return body(src, [FixtureGraph new]); }
    @finally {
        fixtureRefuseRoles = fixtureRefuseEffects = fixtureSync = fixtureCopyRoles = NO;
        fixtureChildren = nil; gOrigNew = oldNew; gOrigAdjust = oldAdjust; G_ConnectExt = oldConnect;
        G_GetAU = oldGetAU; gWantMeters = oldMeters; gMeterForce = oldForce;
    }
}
static id fixtureRequest(FixtureGraph *src, FixtureGraph *opts) {
    return (__bridge_transfer id)rb_newStream(src, NULL, NULL, opts);
}
static FixtureStack *playDialogue(NSDictionary *plan) {
    for (NSDictionary *bus in plan[@"busses"])
        if ([bus[@"main"] isEqual:@"dialogue"] && !bus[@"sub"]) return bus[@"stack"];
    return nil;
}
static BOOL publishGain(NSString *uid, double gain) {
    NSMutableDictionary *out = [file() mutableCopy], *buses = [out[@"busses"] mutableCopy];
    NSMutableDictionary *entry = [buses[uid] mutableCopy];
    FixtureStack *stack = unarchive(entry[@"stackData"]);
    if (!stack) return NO;
    stack.gain = gain; entry[@"stackData"] = archive(stack);
    buses[uid] = entry; out[@"busses"] = buses;
    return [out writeToFile:storeFile() atomically:YES];
}
// Read the strip from one snapshot, as refreshSlow does. Bob is assigned
// under Dialogue with no bus of his own, so he can only inherit a mute.
static BOOL stripMutes(NSInteger dialogueState, NSInteger bobState, BOOL pending) {
    FixtureRoot *root = host.primaryObject;
    NSSet *roles = root.roles; NSArray *items = root.containedItems;
    FixtureRole *bob = role(@"bob", @"Bob", host.roleMap[@"dialogue"]);
    FFAnchoredClip *voice = makeClip(@"Bob", nil, 1);
    voice.roles = [NSSet setWithObject:bob]; voice.sequence = host; voice.mediaIdentifier = @"voice";
    voice.fileURL = [NSURL fileURLWithPath:@"/Rushes/Bob.wav"];
    root.roles = [roles setByAddingObject:bob]; root.containedItems = [items arrayByAddingObject:voice]; ++gRBGen;
    @try {
        NSDictionary *snapshot = rb_muteSnapshot(root);
        BOOL d = !pending, b = !pending, a = !pending;
        return snapshot && [rbm_parentOf(root, @"bob") isEqual:@"dialogue"] &&
            rbx_muteState(root, @"dialogue", snapshot, &d) == dialogueState && d == pending &&
            rbx_muteState(root, @"bob", snapshot, &b) == bobState && b == pending &&
            rbx_muteState(root, @"alice", snapshot, &a) == 1 && a == pending &&
            rbsm_busEnabled(root, @"dialogue") == (dialogueState == 0);
    } @finally { root.roles = roles; root.containedItems = items; ++gRBGen; }
}
// Exercise the real stream hook. A dry fallback, a nil stream and a silent
// whole mix would all be wrong when Music accompanies muted Dialogue.
static BOOL fixtureOnlyMusic(FixtureProject *source, FixtureProject *copy) {
    return fixtureCaller(^BOOL(FixtureGraph *src, FixtureGraph *opts) {
        for (FixtureProject *p in (copy ? @[source, copy] : @[source])) {
            src.anchoredObject = p.primaryObject;
            FixtureRoot *root = p.primaryObject;
            NSSet *roles = root.roles;
            NSArray *items = root.containedItems;
            FixtureRole *bob = role(@"bob", @"Bob", p.roleMap[@"dialogue"]);
            FixtureRole *music = role(@"music", @"Music", nil);
            FFAnchoredClip *voice = makeClip(@"Bob", nil, 1), *score = makeClip(@"Score", nil, 1);
            voice.roles = [NSSet setWithObject:bob]; score.roles = [NSSet setWithObject:music];
            voice.sequence = score.sequence = p;
            voice.fileURL = [NSURL fileURLWithPath:@"/Rushes/Bob.wav"];
            score.fileURL = [NSURL fileURLWithPath:@"/Rushes/Score.wav"];
            voice.mediaIdentifier = @"voice"; score.mediaIdentifier = @"score";
            root.roles = [roles setByAddingObjectsFromSet:[NSSet setWithObjects:bob, music, nil]];
            root.containedItems = [items arrayByAddingObjectsFromArray:@[voice, score]];
            @try {
            for (int playback = 0; playback < 2; playback++) {
                opts.isForPlayback = playback;
                opts.playRoles = nil;
                [fixtureChildren removeAllObjects];
                if (!fixtureRequest(src, opts) || fixtureChildren.count != 1) return FAILED;
                FixtureGraph *child = fixtureChildren.firstObject;
                if (![child.playRoles isEqual:[NSSet setWithObject:music]]) return FAILED;
            }
            } @finally { root.roles = roles; root.containedItems = items; }
        }
        return YES;
    });
}
static void audioTests(void) {
    test("a full split needs untreated Bob while an explicit Music stem and Bob solo keep their filters", ^BOOL{
        project(YES); dialogue().gain = 1;
        host.primaryObject.anchoredItems[0].localAudioEffects.gain = 1;
        if (![doHideUser() hasPrefix:@"hidden"]) return FAILED;
        FixtureRoot *root = host.primaryObject;
        FixtureRole *alice = host.roleMap[@"alice"], *bob = role(@"bob", @"Bob", host.roleMap[@"dialogue"]);
        FixtureRole *music = role(@"music", @"Music", nil);
        FFAnchoredClip *voice = makeClip(@"Bob", nil, 1), *score = makeClip(@"Music", nil, 1);
        voice.roles = [NSSet setWithObject:bob]; score.roles = [NSSet setWithObject:music];
        voice.fileURL = [NSURL fileURLWithPath:@"/Rushes/Bob.wav"]; score.fileURL = [NSURL fileURLWithPath:@"/Rushes/Score.wav"];
        voice.mediaIdentifier = @"voice"; score.mediaIdentifier = @"score";
        FFAnchoredCollection *group = [FFAnchoredCollection new];
        group.roles = [NSSet set]; group.containedItems = [root.containedItems arrayByAddingObject:voice]; group.anchoredItems = @[];
        root.containedItems = @[group, score];
        NSSet *partial = [NSSet setWithObjects:alice, music, nil], *full = [partial setByAddingObject:bob];
        return fixtureCaller(^BOOL(FixtureGraph *src, FixtureGraph *opts) {
            fixtureSync = YES;
            for (int master = 0; master < 2; ++master) {
                if (master && !publishGain(kMasterUID, 0.8)) return FAILED;
                prefs[@"RBMasterBus"] = @(master);
                for (int meters = 0; meters < 2; ++meters) {
                    gWantMeters = meters;
                    for (int playback = 0; playback < 2; ++playback) {
                        [fixtureChildren removeAllObjects]; fixtureInnerCalls = fixtureInnerSuccess = 0;
                        opts.isForPlayback = playback; opts.playRoles = nil;
                        root.roles = partial; ++gRBGen;
                        if (fixtureRequest(src, opts) || fixtureChildren.count || fixtureInnerCalls) return FAILED;
                        root.roles = full; ++gRBGen;
                        if (!fixtureRequest(src, opts) || fixtureInnerCalls != master || fixtureInnerSuccess != master ||
                            fixtureChildren.count != 2 + master) return FAILED;
                        int voices = 0, scores = 0, wrappers = 0;
                        for (FixtureGraph *child in fixtureChildren) {
                            if (child.audioEffects) {
                                if (stackVolume(child.audioEffects) != 0.8 || ![child.playRoles isEqual:full]) return FAILED;
                                ++wrappers;
                            } else if ([child.playRoles isEqual:[NSSet setWithObject:bob]]) ++voices;
                            else if ([child.playRoles isEqual:[NSSet setWithObject:music]]) ++scores;
                            else return FAILED; // including a child that would play Alice
                        }
                        if (voices != 1 || scores != 1 || wrappers != master) return FAILED;
                        [fixtureChildren removeAllObjects]; fixtureInnerCalls = fixtureInnerSuccess = 0;
                        NSSet *requested = [NSSet setWithObject:playback ? bob : music];
                        opts.playRoles = requested;
                        if (!fixtureRequest(src, opts) || fixtureChildren.count != 1 + (master && playback) ||
                            fixtureInnerCalls != (master && playback) || fixtureInnerSuccess != fixtureInnerCalls) return FAILED;
                        for (FixtureGraph *child in fixtureChildren)
                            if (![(child.playRoles ?: child.requestedRoles) isEqual:requested]) return FAILED;
                    }
                }
            }
            return YES;
        });
    });
    test("a Master alone checks full membership and a meter-only failure leaves the ordinary source intact", ^BOOL{
        project(YES);
        [host.primaryObject.anchoredItems removeObjectsInRange:NSMakeRange(1, 2)];
        FixtureRole *music = role(@"music", @"Music", nil);
        FFAnchoredClip *clip = makeClip(@"Music", nil, 1);
        clip.roles = [NSSet setWithObject:music]; clip.fileURL = [NSURL fileURLWithPath:@"/Rushes/Music.wav"];
        host.primaryObject.containedItems = [host.primaryObject.containedItems arrayByAddingObject:clip];
        host.primaryObject.roles = [NSSet setWithObject:music]; ++gRBGen;
        return fixtureCaller(^BOOL(FixtureGraph *src, FixtureGraph *opts) {
            fixtureSync = YES; prefs[@"RBMasterBus"] = @YES;
            if (fixtureRequest(src, opts) || fixtureChildren.count) return FAILED;
            NSSet *partial = host.primaryObject.roles;
            host.primaryObject.roles = [partial setByAddingObject:host.roleMap[@"alice"]]; ++gRBGen;
            if (!fixtureRequest(src, opts) || fixtureInnerSuccess != 1) return FAILED;
            [host.primaryObject.anchoredItems removeAllObjects]; host.primaryObject.roles = partial; ++gRBGen;
            [fixtureChildren removeAllObjects]; gWantMeters = YES;
            FixtureGraph *dry = fixtureRequest(src, opts);
            return [dry isKindOfClass:FixtureGraph.class] && !dry.playRoles && !dry.requestedRoles && fixtureChildren.count == 1;
        });
    });
    test("manual Show preserves a newer saved mute or gain through Share, reopen and a clean retry", ^BOOL{
        for (int mute = 0; mute < 2; ++mute) {
            FixtureProject *share = project(YES), *source = project(YES);
            share.URL = source.URL;
            if (![doHideUser() hasPrefix:@"hidden"]) return FAILED;
            __block NSData *newer = nil;
            source.afterSave = ^{
                if (newer || ![file()[kVerifyAnchors] containsObject:@"dialogue"]) return;
                if (mute) {
                    NSMutableDictionary *save = [file() mutableCopy], *buses = [save[@"busses"] mutableCopy];
                    NSMutableDictionary *bus = [buses[@"dialogue"] mutableCopy];
                    bus[@"enabled"] = @NO; buses[@"dialogue"] = bus; save[@"busses"] = buses;
                    if (![save writeToFile:storeFile() atomically:YES]) return;
                } else if (!publishGain(@"dialogue", 0.74)) return;
                newer = [NSData dataWithContentsOfFile:storeFile()];
            };
            NSString *result = doShowUser(); source.afterSave = nil;
            if (!newer || [result hasPrefix:@"shown:"] || !intact(0.5) || !clipOn(rbm_clipFor(rbm_root(), @"dialogue")) ||
                ![file()[kVerifyAnchors] containsObject:@"dialogue"]) return FAILED;
            for (int reopen = 0; reopen < 2; ++reopen) {
                if (reopen) { FixtureProject *fresh = project(YES); fresh.URL = source.URL; [gStore removeAllObjects]; }
                if (rbm_controlTarget(rbm_root(), @"dialogue", NULL) || [doHideUser() hasPrefix:@"hidden"]) return FAILED;
                if (mute) { if (!fixtureOnlyMusic(host, share)) return FAILED; }
                else if (playDialogue(rbPlaybackPlan(rbm_root())).gain != 0.74 ||
                         playDialogue(rbPlanForRequest(share.primaryObject, YES)).gain != 0.74) return FAILED;
                if (![newer isEqual:[NSData dataWithContentsOfFile:storeFile()]]) return FAILED;
            }
            id old = rbm_clipFor(rbm_root(), @"dialogue");
            if (!old) return FAILED;
            [host.primaryObject.anchoredItems removeObjectIdenticalTo:old]; ++gRBGen;
            if (![doShowUser() hasPrefix:@"shown:"] || file()[kVerifyAnchors] ||
                !intact(mute ? 0.5 : 0.74) || !rbm_controlTarget(rbm_root(), @"dialogue", NULL) ||
                clipOn(rbm_clipFor(rbm_root(), @"dialogue")) == mute) return FAILED;
            if (mute && !fixtureOnlyMusic(host, share)) return FAILED;
        }
        return YES;
    });
    test("a view-only save during Show preserves the new view and confirms the original audio", ^BOOL{
        project(YES);
        if (![doHideUser() hasPrefix:@"hidden"]) return FAILED;
        __block BOOL changed = NO;
        host.afterSave = ^{
            if (changed || ![file()[kVerifyAnchors] containsObject:@"dialogue"]) return;
            NSMutableDictionary *disk = [file() mutableCopy], *view = [disk[@"ui"] mutableCopy] ?: [NSMutableDictionary dictionary];
            view[@"outside"] = @"keep"; disk[@"ui"] = view;
            changed = [disk writeToFile:storeFile() atomically:YES];
        };
        NSString *result = doShowUser(); host.afterSave = nil;
        return changed && [result hasPrefix:@"shown:"] && [file()[@"ui"][@"outside"] isEqual:@"keep"] &&
            !file()[kVerifyAnchors] && intact(0.5) && rbm_controlTarget(rbm_root(), @"dialogue", NULL);
    });
    test("standalone subrole repair cannot retire the verification of a newer Alice level", ^BOOL{
        project(YES);
        host.primaryObject.anchoredItems[2].isPlaybackEnabled = YES;
        if (![doHideUser() hasPrefix:@"hidden"] || ![doShowUser() hasPrefix:@"shown:"]) return FAILED;
        id old = rbm_clipFor(rbm_root(), @"alice");
        if (!old) return FAILED;
        [host.primaryObject.anchoredItems removeObjectIdenticalTo:old]; ++gRBGen;
        __block BOOL changed = NO;
        host.afterSave = ^{
            if (!changed && [file()[kVerifyAnchors] containsObject:@"alice"]) changed = publishGain(@"alice", 0.37);
        };
        NSString *result = rbsm_show(rbsm_desired(rbm_root())); host.afterSave = nil;
        if (!changed || ![result containsString:@"1 failed"] || ![file()[kVerifyAnchors] containsObject:@"alice"] ||
            rbm_controlTarget(rbm_root(), @"alice", NULL)) return FAILED;
        for (int exporting = 0; exporting < 2; ++exporting) {
            BOOL found = NO;
            for (NSDictionary *bus in rbPlanForRequest(rbm_root(), exporting)[@"busses"])
                if ([bus[@"sub"] isEqual:@"alice"] && stackVolume(bus[@"stack"]) == 0.37) found = YES;
            if (!found) return FAILED;
        }
        id refused = rbm_clipFor(rbm_root(), @"alice");
        if (!refused) return FAILED;
        [host.primaryObject.anchoredItems removeObjectIdenticalTo:refused]; ++gRBGen;
        result = rbsm_show(rbsm_desired(rbm_root()));
        return [result containsString:@"0 failed"] && !file()[kVerifyAnchors] &&
            stackVolume(rbm_stack(rbm_root(), @"alice", NO, NULL)) == 0.37;
    });
    test("peaks and role rename guards distinguish real Dialogue Mix and Master Mix assignments from silent owners", ^BOOL{
        project(YES);
        FixtureRoot *root = host.primaryObject;
        FixtureRole *mix = host.roleMap[@"mix"], *master = host.roleMap[@"master"], *alice = host.roleMap[@"alice"];
        root.roles = [NSSet setWithObjects:mix, master, alice, nil];
        NSSet *onlyAlice = [NSSet setWithObject:alice];
        if (![rb_peakRoles(root, kMasterUID, NO) isEqual:onlyAlice] ||
            rbrg_canRename(mix, mix.mainRole) || rbrg_canRename(master, nil) ||
            ![rbrg_masterUIDs(host) containsObject:@"master"] || ![rbrg_masterUIDs(host) containsObject:@"mix"]) return FAILED;
        FFAnchoredClip *voice = makeClip(@"Voice", @"mix", 1), *bed = makeClip(@"Bed", @"master", 1);
        voice.fileURL = [NSURL fileURLWithPath:@"/Rushes/voice.wav"]; bed.fileURL = [NSURL fileURLWithPath:@"/Rushes/bed.wav"];
        root.containedItems = [root.containedItems arrayByAddingObjectsFromArray:@[voice, bed]]; ++gRBGen;
        NSMutableDictionary *used = [NSMutableDictionary dictionary];
        if (!rbn2_content(root, 0, used) || ![used[@"master"] isEqual:@"master"] || ![used[@"mix"] isEqual:@"dialogue"] ||
            ![rb_peakRoles(root, kMasterUID, NO) isEqual:root.roles] ||
            ![rb_peakRoles(root, @"dialogue", NO) isEqual:[NSSet setWithObjects:alice, mix, nil]] ||
            rb_masterRole(host) || !rbrg_canRename(mix, mix.mainRole) || !rbrg_canRename(master, nil) ||
            [rbrg_masterUIDs(host) containsObject:@"master"] || [rbrg_masterUIDs(host) containsObject:@"mix"]) return FAILED;
        project(NO);
        return rbrg_canRename(host.roleMap[@"master"], nil) && rbrg_canRename(host.roleMap[@"mix"], host.roleMap[@"dialogue"]);
    });
    test("Show accepts the default subrole FCP gives a brand-new Master Mix role", ^BOOL{
        project(YES);
        if (![doHideUser() hasPrefix:@"hidden"]) return FAILED;
        host.defaultSubrole = role(@"master-1", @"Master Mix-1", host.roleMap[@"master"]);
        if (![doShowUser() hasPrefix:@"shown"]) return FAILED;
        id clip = rb_liveByKey(scanBusClips(host.primaryObject))[kMasterUID];
        return [uidOfRole(rbFirstRole(clip)) isEqual:@"master-1"] && rb_roleTaken(clip, @"master-1") &&
            rb_roleTaken(clip, @"master") && !rb_roleTaken(clip, @"master-2") && !rb_roleTaken(clip, nil);
    });
    test("an unadvertised deep Alice mute cannot fall through to the dry source or a parent-only stem", ^BOOL{
        project(YES);
        dialogue().gain = 1;
        host.primaryObject.anchoredItems[0].localAudioEffects.gain = 1;
        if (![doHideUser() hasPrefix:@"hidden"]) return FAILED;
        FixtureRoot *root = host.primaryObject;
        FFAnchoredCollection *group = [FFAnchoredCollection new];
        group.roles = [NSSet set]; group.anchoredItems = @[]; group.containedItems = root.containedItems;
        FixtureRole *music = role(@"music", @"Music", nil);
        FFAnchoredClip *score = makeClip(@"Score", nil, 1);
        score.roles = [NSSet setWithObject:music]; score.fileURL = [NSURL fileURLWithPath:@"/Rushes/Score.wav"];
        root.containedItems = @[group, score];
        NSSet *partial = [NSSet setWithObjects:host.roleMap[@"dialogue"], music, nil];
        for (int legacy = 0; legacy < 2; ++legacy) {
            if (legacy) {
                NSMutableDictionary *disk = [file() mutableCopy], *buses = [disk[@"busses"] mutableCopy];
                NSMutableDictionary *sub = [buses[@"alice"] mutableCopy]; [sub removeObjectForKey:@"main"];
                buses[@"alice"] = sub; disk[@"busses"] = buses;
                if (![disk writeToFile:storeFile() atomically:YES]) return FAILED;
            }
            if (!fixtureCaller(^BOOL(FixtureGraph *src, FixtureGraph *opts) {
                root.roles = partial; ++gRBGen;
                for (int i = 0; i < 2; ++i) { opts.isForPlayback = i; if (fixtureRequest(src, opts)) return FAILED; }
                opts.isForPlayback = NO; opts.playRoles = [NSSet setWithObject:host.roleMap[@"dialogue"]];
                if (fixtureRequest(src, opts) || fixtureChildren.count) return FAILED;
                opts.playRoles = [NSSet setWithObject:music];
                if (![fixtureRequest(src, opts) isKindOfClass:FixtureGraph.class]) return FAILED;
                [fixtureChildren removeAllObjects];
                opts.playRoles = nil; root.roles = [NSSet setWithObjects:host.roleMap[@"alice"], music, nil]; ++gRBGen;
                fixtureSync = YES;
                // A unity main routes its submix directly. Only Music
                // has a source child and no host handoff should occur.
                id direct = fixtureRequest(src, opts);
                FixtureGraph *musicOnly = fixtureChildren.firstObject;
                if (!direct || [direct isKindOfClass:FixtureGraph.class] || fixtureInnerCalls || fixtureInnerSuccess ||
                    fixtureChildren.count != 1 || ![musicOnly.playRoles isEqual:[NSSet setWithObject:music]]) return FAILED;
                [fixtureChildren removeAllObjects];
                root.containedItems = @[score]; root.roles = [NSSet setWithObject:music]; ++gRBGen;
                if (![fixtureRequest(src, opts) isKindOfClass:FixtureGraph.class] || fixtureChildren.count != 1 ||
                    fixtureInnerCalls || fixtureInnerSuccess) return FAILED;
                root.containedItems = @[group, score]; root.roles = [NSSet setWithObjects:host.roleMap[@"alice"], music, nil]; ++gRBGen;
                [fixtureChildren removeAllObjects];
                if (!publishGain(@"dialogue", 0.5) || !fixtureRequest(src, opts) ||
                    fixtureInnerCalls != 1 || fixtureInnerSuccess != 1 || fixtureChildren.count != 2) return FAILED;
                FixtureGraph *main = fixtureChildren.firstObject, *remaining = fixtureChildren.lastObject;
                return [main.playRoles isEqual:[NSSet setWithObject:host.roleMap[@"alice"]]] &&
                    stackVolume(main.audioEffects) == 0.5 && [remaining.playRoles isEqual:[NSSet setWithObject:music]] &&
                    publishGain(@"dialogue", 1);
            })) return FAILED;
        }
        return YES;
    });
    test("a foreign marker or populated mix cannot change live playback, Share, Duplicate or either file", ^BOOL{
        FixtureProject *foreign = project(YES);
        foreign.mediaIdentifier = @"other-id";
        if (![doHideUser() hasPrefix:@"hidden"]) return FAILED;
        NSString *other = storeFile(); NSDictionary *populated = file();
        FixtureProject *p = project(YES); p.URL = foreign.URL;
        NSString *here = storeFile();
        NSDictionary *marker = @{@"native":@YES, @"id":other, @"busses":@{}};
        if (![marker writeToFile:other atomically:YES]) return FAILED;
        for (NSDictionary *wrong in @[marker, populated]) {
            if (![wrong writeToFile:here atomically:YES] || rbIsNative(here) || rbPlaybackPlan(rbm_root()) ||
                rbPlanForRequest(rbm_root(), YES) || loadStoreFile(here) || rb_storeForUpdate(here, nil) ||
                rb_publishStore(here, @{@"id":here, @"busses":@{}}, wrong)) return FAILED;
            if (!fixtureCaller(^BOOL(FixtureGraph *src, FixtureGraph *opts) {
                for (int i = 0; i < 2; ++i) { opts.isForPlayback = i; if (fixtureRequest(src, opts)) return FAILED; }
                return !fixtureChildren.count;
            })) return FAILED;
            rbdup_copyFile(other, here, p);
            if (![file() isEqual:wrong] || ![[NSDictionary dictionaryWithContentsOfFile:other] isEqual:marker]) return FAILED;
        }
        [p.primaryObject.anchoredItems removeAllObjects]; ++gRBGen;
        if (rbPlaybackPlan(rbm_root()) || rbPlanForRequest(rbm_root(), YES)) return FAILED;
        return rbIsNative(other) && [rbPlaybackPlan(foreign.primaryObject) isEqual:@{}];
    });
    test("moving a library preserves the project-specific path and absent legacy IDs remain readable", ^BOOL{
        project(YES); if (![doHideUser() hasPrefix:@"hidden"]) return FAILED;
        NSURL *from = host.URL, *to = [from.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"Relocated.fcpbundle"];
        if (![NSFileManager.defaultManager moveItemAtURL:from toURL:to error:nil]) return FAILED;
        host.URL = to;
        if (stackVolume(playDialogue(rbPlaybackPlan(rbm_root()))) != 0.5 || !loadStoreFile(storeFile())) return FAILED;
        NSMutableDictionary *legacy = [file() mutableCopy]; [legacy removeObjectForKey:@"id"];
        if (![legacy writeToFile:storeFile() atomically:YES] || !loadStoreFile(storeFile())) return FAILED;
        return stackVolume(playDialogue(rbPlanForRequest(rbm_root(), YES))) == 0.5;
    });
    test("Undo and Redo restore bypass masks across visible, hidden and family edits without losing other UI changes", ^BOOL{
        for (int hidden = 0; hidden < 2; ++hidden) for (int family = 0; family < 2; ++family) {
            project(YES); NSUndoManager *um = host.undoManager; um.groupsByEvent = NO;
            FixtureEffect *eq = [FixtureEffect new], *limit = [FixtureEffect new];
            eq.effectID = @"EQ"; eq.parameter = @1; eq.enabled = YES;
            limit.effectID = @"Limit"; limit.parameter = @2;
            dialogue().effects = @[eq, limit];
            if (family) ((FixtureStack *)rbm_stack(rbm_root(), @"alice", NO, NULL)).effects = @[[eq copy]];
            if (hidden && ![doHideUser() hasPrefix:@"hidden"]) return FAILED;
            if (![rbby_click(@"dialogue", family) hasPrefix:@"Bypass"]) return FAILED;
            NSDictionary *first = file()[@"ui"][@"bypass"];
            if (![[RBBusModel setEffectAt:1 enabled:YES forRole:@"dialogue"] containsString:@" ok"] ||
                ![rbby_click(@"dialogue", family) hasPrefix:@"Bypass"]) return FAILED;
            NSDictionary *second = file()[@"ui"][@"bypass"];
            rbui_state(storeFile())[@"hideClips"] = @YES;
            if ([first isEqual:second] || !rbui_save(storeFile())) return FAILED;
            [um undo]; [um undo];
            if (![first isEqual:file()[@"ui"][@"bypass"]] || rbby_stateOf(rbm_root(), @"dialogue") != 2) return FAILED;
            [um redo]; [um redo];
            if (![second isEqual:file()[@"ui"][@"bypass"]] || rbby_stateOf(rbm_root(), @"dialogue") != 2) return FAILED;
            [um undo]; [um undo];
            [gStore removeAllObjects]; [gUIState removeAllObjects];
            if (![rbby_click(@"dialogue", family) hasPrefix:@"Turn On"] ||
                ![file()[@"ui"][@"hideClips"] boolValue] || (family && rbby_stateOf(rbm_root(), @"alice") != 1)) return FAILED;
            NSArray *fx = dialogue().effects;
            if (fx.count != 2 || ![(FixtureEffect *)fx[0] enabled] || [(FixtureEffect *)fx[1] enabled]) return FAILED;
        }
        return YES;
    });
    test("Undo cannot overwrite a bypass mask replaced outside the current gesture", ^BOOL{
        project(YES); NSUndoManager *um = host.undoManager; um.groupsByEvent = NO;
        FixtureEffect *eq = [FixtureEffect new]; eq.effectID = @"EQ"; eq.parameter = @1; eq.enabled = YES;
        dialogue().effects = @[eq];
        if (![rbby_click(@"dialogue", NO) hasPrefix:@"Bypass"]) return FAILED;
        rbui_state(storeFile())[@"bypass"] = @{@"dialogue":@{@"by":@"other", @"fx":@[]}};
        if (!rbui_save(storeFile())) return FAILED;
        NSDictionary *changed = file();
        [um undo];
        return !eq.enabled && !um.canRedo && [file() isEqual:changed];
    });
    test("a delayed wheel end cannot commit, dirty or roll back a different live owner or newer state", ^BOOL{
        for (int replace = 0; replace < 3; ++replace) {
            project(YES); host.undoManager.groupsByEvent = NO;
            id root = rbm_root(); NSString *key = storeFile(), *meter = rbm_meterKey(root, @"dialogue");
            FFAnchoredClip *old = rbx_levelOwner(root, key, @"dialogue");
            uintptr_t cookie = rbm_reserveMeter(meter, gStreamEpoch);
            if (!cookie) return FAILED;
            @try {
                if (!rbm_trimBegin(@"dialogue")) return FAILED;
                rbm_begin(@"Wheel");
                BOOL accepted = rbx_liveLevel(root, key, @"dialogue", old, -12, -6, -6, meter);
                FFAnchoredClip *clip = replace ? makeClip(kRoleMixName, @"mix", 0.91) : old;
                if (replace == 2) clip.localAudioEffects.gain = old.localAudioEffects.gain;
                else {
                    FixtureEffect *eq = [FixtureEffect new]; eq.effectID = @"EQ"; eq.parameter = @9; eq.enabled = YES;
                    clip.localAudioEffects.gain = 0.91; clip.localAudioEffects.effects = @[eq];
                }
                host.primaryObject.anchoredItems[1] = clip; ++gRBGen;
                NSDictionary *edited = rbm_stackState(clip.localAudioEffects);
                NSString *result = rbm_end();
                float x[] = {1,1,1};
                AudioBufferList list = {.mNumberBuffers=1, .mBuffers={{1,sizeof x,x}}};
                AudioUnitRenderActionFlags flags = kAudioUnitRenderAction_PostRender;
                rbm_meterNotify((void *)cookie, &flags, NULL, 0, 3, &list);
                if (!accepted || ![result hasPrefix:@"ERR"] || host.undoManager.canUndo || clip.localAudioEffects.dirty ||
                    ![edited isEqual:rbm_stackState(clip.localAudioEffects)] || x[0] != 1 || x[2] != 1) return FAILED;
            } @finally { rbm_retire(cookie); }
        }
        return YES;
    });
    test("the last accepted wheel setting gets one Undo and Redo, even after refused input", ^BOOL{
        project(YES); NSUndoManager *um = host.undoManager; um.groupsByEvent = NO;
        rbm_begin(@"Wheel");
        NSString *first = [RBBusModel setLevelDB:-8 forRole:@"dialogue"];
        NSString *last = [RBBusModel setLevelDB:-12 forRole:@"dialogue"];
        NSString *bad = [RBBusModel setLevelDB:NAN forRole:@"dialogue"];
        NSString *result = rbm_end();
        if (![first isEqual:@"edit pending"] || ![last isEqual:@"edit pending"] || ![bad hasPrefix:@"ERR"] ||
            ![result hasPrefix:@"edit ended:"] || !um.canUndo || fabs(dialogue().gain - rbm_lin(-12)) > 1e-6) return FAILED;
        [um undo];
        if (um.canUndo || !um.canRedo || dialogue().gain != 0.5) return FAILED;
        [um redo];
        return fabs(dialogue().gain - rbm_lin(-12)) < 1e-6;
    });
    test("a manager lost at gesture end cannot turn a fader move into an untracked edit", ^BOOL{
        project(YES); NSUndoManager *um = host.undoManager;
        rbm_begin(@"Wheel");
        NSString *edit = [RBBusModel setLevelDB:-8 forRole:@"dialogue"];
        [um disableUndoRegistration]; NSString *end = rbm_end(); [um enableUndoRegistration];
        if (![edit isEqual:@"edit pending"] || ![end hasPrefix:@"ERR"] || dialogue().gain != 0.5 || um.canUndo) return FAILED;
        FixtureStack *previous = dialogue();
        rbm_begin(@"Wheel");
        edit = [RBBusModel setLevelDB:-8 forRole:@"dialogue"];
        project(YES); end = rbm_end();
        return [edit isEqual:@"edit pending"] && [end hasPrefix:@"ERR"] && !um.canUndo && previous.gain == 0.5 &&
            !host.undoManager.canUndo && intact(0.5);
    });
    test("a rejected mute and rollback use the saved mute on playback and export through reopen and retry", ^BOOL{
        FixtureProject *copy = project(YES), *source = project(YES);
        copy.URL = source.URL;
        toggle();
        rbm_entries(rbm_root(), NO)[@"dialogue"][@"enabled"] = @NO;
        if (![rbm_saveNow() isEqual:@"saved"]) return FAILED;
        source.rejectToggle = YES; source.removalLimit = 0;
        toggle();
        if (![file()[kVerifyAnchors] containsObject:@"dialogue"] || !clipOn(rbm_clipFor(rbm_root(), @"dialogue")) ||
            !fixtureOnlyMusic(source, copy)) return FAILED;
        // Fresh objects at the same project path have no in-memory Show marks.
        FixtureProject *reopened = project(YES); reopened.URL = source.URL;
        rb_restoreOnOpen();
        if (![file()[kVerifyAnchors] containsObject:@"dialogue"] || !fixtureOnlyMusic(reopened, copy)) return FAILED;
        [reopened.primaryObject.anchoredItems removeAllObjects]; ++gRBGen;
        rb_restoreOnOpen();
        if (file()[kOffRecovery] || file()[kVerifyAnchors] || !intact(0.5) ||
            clipOn(rbm_clipFor(rbm_root(), @"dialogue")) || !fixtureOnlyMusic(reopened, copy)) return FAILED;
        return rbx_setMuted(@"dialogue", NO) &&
            stackVolume(playDialogue(rbPlaybackPlan(rbm_root()))) == 0.5 &&
            stackVolume(playDialogue(rbPlanForRequest(copy.primaryObject, YES))) == 0.5;
    });
    test("the strip shows the saved and inherited mute the graph plays while a refused anchor awaits retry", ^BOOL{
        FixtureProject *copy = project(YES), *source = project(YES);
        copy.URL = source.URL;
        toggle();
        rbm_entries(rbm_root(), NO)[@"dialogue"][@"enabled"] = @NO;
        if (![rbm_saveNow() isEqual:@"saved"]) return FAILED;
        source.rejectToggle = YES; source.removalLimit = 0;
        toggle();
        // The refused object is still enabled. The strip must follow the
        // saved mute that playback uses, flag the restore and keep the guard.
        if (![file()[kVerifyAnchors] containsObject:@"dialogue"] || !clipOn(rbm_clipFor(rbm_root(), @"dialogue")) ||
            !stripMutes(1, 2, YES) || rbx_setMuted(@"dialogue", NO) || !fixtureOnlyMusic(source, copy)) return FAILED;
        FixtureProject *reopened = project(YES); reopened.URL = source.URL;
        rb_restoreOnOpen();
        if (!clipOn(rbm_clipFor(rbm_root(), @"dialogue")) || !stripMutes(1, 2, YES) ||
            rbx_setMuted(@"dialogue", NO) || !fixtureOnlyMusic(reopened, copy)) return FAILED;
        // An unreadable mix is an unknown state, not the live clip's bit.
        NSDictionary *saved = file();
        if (![@{@"busses":@"unreadable"} writeToFile:storeFile() atomically:YES] || rb_muteSnapshot(rbm_root()) ||
            rbx_setMuted(@"dialogue", NO) || ![saved writeToFile:storeFile() atomically:YES] ||
            !stripMutes(1, 2, YES)) return FAILED;
        [reopened.primaryObject.anchoredItems removeAllObjects]; ++gRBGen;
        rb_restoreOnOpen();
        if (file()[kVerifyAnchors] || !intact(0.5) || clipOn(rbm_clipFor(rbm_root(), @"dialogue")) ||
            !stripMutes(1, 2, NO)) return FAILED;
        return rbx_setMuted(@"dialogue", NO) && stripMutes(0, 0, NO) &&
            stackVolume(playDialogue(rbPlaybackPlan(rbm_root()))) == 0.5 &&
            stackVolume(playDialogue(rbPlanForRequest(copy.primaryObject, YES))) == 0.5;
    });
    test("manual Show cannot publish an enabled anchor over a hidden mute even inside actionEnd", ^BOOL{
        FixtureProject *copy = project(YES), *source = project(YES);
        copy.URL = source.URL;
        if (![doHideUser() hasPrefix:@"hidden"] || !rbx_setMuted(@"dialogue", YES)) return FAILED;
        source.rejectToggle = YES; source.removalLimit = 0;
        __block BOOL during = NO;
        source.afterSave = ^{ during = fixtureOnlyMusic(host, copy); };
        NSString *result = doShowUser();
        source.afterSave = nil;
        if (!during || [result hasPrefix:@"shown:"] || ![file()[kVerifyAnchors] containsObject:@"dialogue"] ||
            !clipOn(rbm_clipFor(rbm_root(), @"dialogue")) || !fixtureOnlyMusic(source, copy)) return FAILED;
        FixtureProject *reopened = project(YES); reopened.URL = source.URL;
        return fixtureOnlyMusic(reopened, copy) && !rbm_controlTarget(rbm_root(), @"dialogue", NULL);
    });
    test("a changed restore stack cannot outrank its archive or freeze confirmed siblings", ^BOOL{
        project(YES); toggle();
        host.afterSave = ^{
            for (FFAnchoredClip *clip in host.primaryObject.anchoredItems)
                if ([busKeyOfClip(clip) isEqual:@"dialogue"]) clip.localAudioEffects.gain = 0.91;
        };
        toggle(); host.afterSave = nil;
        if (dialogue().gain != 0.91 || ![file()[kVerifyAnchors] containsObject:@"dialogue"] ||
            [file()[kVerifyAnchors] containsObject:kMasterUID]) return FAILED;
        FFAnchoredClip *master = rbm_clipFor(rbm_root(), kMasterUID);
        master.localAudioEffects.gain = 0.61;
        for (int exporting = 0; exporting < 2; exporting++) {
            NSDictionary *plan = rbPlanForRequest(rbm_root(), exporting);
            if (stackVolume(playDialogue(plan)) != 0.5 || stackVolume(plan[@"master"]) != 0.61) return FAILED;
        }
        return YES;
    });
    test("a survivor edited while off stays authoritative while a different anchor awaits retry", ^BOOL{
        project(YES);
        host.primaryObject.anchoredItems[1].isPlaybackEnabled = NO;
        host.removalLimit = 1; toggle();
        FFAnchoredClip *live = rbm_clipFor(rbm_root(), @"dialogue");
        live.isPlaybackEnabled = YES; live.localAudioEffects.gain = 0.7;
        host.rejectAnchor = kMasterMixClipName; toggle();
        // The confirmed survivor's own bit stays authoritative on the strip.
        // Only the pending Master marks it as awaiting restore.
        BOOL waiting = NO;
        if (rbx_muteState(rbm_root(), @"dialogue", rb_muteSnapshot(rbm_root()), &waiting) != 0 || !waiting) return FAILED;
        return rbx_levelOwner(rbm_root(), storeFile(), @"dialogue") == live &&
            [file()[kVerifyAnchors] containsObject:kMasterUID] &&
            ![file()[kVerifyAnchors] containsObject:@"dialogue"] &&
            stackVolume(playDialogue(rbPlaybackPlan(rbm_root()))) == 0.7 &&
            stackVolume(playDialogue(rbPlanForRequest(rbm_root(), YES))) == 0.7;
    });
    test("a malformed recovery list cannot authorize a graph", ^BOOL{
        project(YES); toggle();
        NSDictionary *original = file();
        gEnabled = YES;
        for (id invalid in @[@"dialogue", @[@1], @[@"missing"]]) {
            NSMutableDictionary *bad = [original mutableCopy]; bad[kVerifyAnchors] = invalid;
            if (![bad writeToFile:storeFile() atomically:YES] || rbPlaybackPlan(rbm_root()) ||
                rbPlanForRequest(rbm_root(), YES)) return FAILED;
        }
        return [original writeToFile:storeFile() atomically:YES] &&
            stackVolume(playDialogue(rbPlaybackPlan(rbm_root()))) == 0.5;
    });
    test("a racing store replacement preserves the new file and rolls back the live bypass", ^BOOL{
        project(YES);
        NSString *key = storeFile();
        if (!rbui_state(key) || !rbui_save(key)) return FAILED;
        FixtureEffect *eq = [FixtureEffect new];
        eq.effectID = @"EQ"; eq.parameter = @1; eq.enabled = YES;
        dialogue().effects = @[eq];
        FixtureStack *stack = [FixtureStack new]; stack.gain = 0.8;
        NSDictionary *newer = @{@"busses":@{@"music":@{@"stackData":archive(stack)}}};
        __block BOOL wrote = NO;
        eq.onChange = ^{ if (!wrote) wrote = [newer writeToFile:key atomically:YES]; };
        NSString *result = rbby_click(@"dialogue", NO);
        eq.onChange = nil;
        if (![result hasPrefix:@"ERR"] || !wrote || !eq.enabled || ![file() isEqual:newer] ||
            host.undoManager.canUndo) return FAILED;
        return [rbby_click(@"dialogue", NO) hasPrefix:@"Bypass"] && !eq.enabled &&
            [file()[@"busses"] isEqual:newer[@"busses"]] && file()[@"ui"][@"bypass"][@"dialogue"];
    });
    test("a later sibling cannot authorize rollback on a replacement live clip", ^BOOL{
        project(YES);
        FixtureEffect *eq = [FixtureEffect new], *limit = [FixtureEffect new];
        eq.effectID = @"EQ"; eq.parameter = @1; eq.enabled = YES;
        limit.effectID = @"Limit"; limit.parameter = @2; limit.enabled = YES;
        dialogue().effects = @[eq];
        FFAnchoredClip *child = rbm_clipFor(rbm_root(), @"alice");
        child.localAudioEffects.effects = @[limit];
        FFAnchoredClip *replacement = makeClip(kRoleMixName, @"mix", 0.91);
        limit.onChange = ^{
            host.primaryObject.anchoredItems[1] = replacement;
            ++gRBGen;
        };
        NSString *result = rbby_click(@"dialogue", YES);
        limit.onChange = nil;
        return [result hasPrefix:@"ERR"] && replacement.localAudioEffects.gain == 0.91 &&
            !replacement.localAudioEffects.effects.count && limit.enabled &&
            !file()[@"ui"][@"bypass"] && !host.undoManager.canUndo;
    });
    test("Undo cannot target a replacement clip at the same level and an all-refused group reports failure", ^BOOL{
        project(YES); host.undoManager.groupsByEvent = NO;
        if (![[RBBusModel setLevelDB:-12 forRole:@"dialogue"] containsString:@" ok"]) return FAILED;
        FFAnchoredClip *replacement = makeClip(kRoleMixName, @"mix", dialogue().gain);
        host.primaryObject.anchoredItems[1] = replacement; ++gRBGen;
        [host.undoManager undo];
        if (fabs(replacement.localAudioEffects.gain - rbm_lin(-12)) > 1e-6) return FAILED;
        replacement.markers = @[@"protected"];
        rbm_begin(@"Protected edit");
        NSString *edit = [RBBusModel setLevelDB:-9 forRole:@"dialogue"];
        NSString *end = rbm_end();
        return [edit hasPrefix:@"ERR"] && [end hasPrefix:@"ERR"] && !host.undoManager.canRedo;
    });
    test("pending Off recovery is evidence of a missing mix even before the first file read", ^BOOL{
        project(NO);
        NSString *key = storeFile();
        rb_flagShown(key, YES);
        return fixtureCaller(^BOOL(FixtureGraph *src, FixtureGraph *opts) {
            if (rb_expectedStore(key, NO) || fixtureRequest(src, opts) || fixtureChildren.count ||
                rb_storeForUpdate(key, nil)) return FAILED;
            rb_flagShown(key, NO);
            return [fixtureRequest(src, opts) isKindOfClass:FixtureGraph.class] && fixtureChildren.count == 1;
        });
    });
    test("a rational-only saved timebase still migrates the hidden ride", ^BOOL{
        project(YES); [dialogue().points addObject:@[@1,@24,@1]];
        doHideUser();
        NSMutableDictionary *saved = [file() mutableCopy]; [saved removeObjectForKey:@"startTC"];
        if (!saved[@"startTime"] || ![saved writeToFile:storeFile() atomically:YES]) return FAILED;
        host.start = CMTimeMake(3600, 1);
        if (rbPlaybackPlan(rbm_root()) || !rbs_sync(storeFile(), host)) return FAILED;
        NSArray *points = rbm_points(playDialogue(rbPlaybackPlan(rbm_root())));
        return points.count == 1 && !CMTimeCompare(rbm_pointTime(points[0]), CMTimeMake(86401, 24));
    });
    test("a newer UI revision wins and restores only effects that were on", ^BOOL{
        project(YES); NSString *k = storeFile();
        FixtureEffect *eq = [FixtureEffect new], *limit = [FixtureEffect new];
        eq.effectID = @"EQ"; eq.parameter = @1; eq.enabled = YES;
        limit.effectID = @"Limit"; limit.parameter = @2; limit.enabled = NO;
        dialogue().effects = @[eq, limit];
        if (![rbby_click(@"dialogue", NO) hasPrefix:@"Bypass"] || eq.enabled || limit.enabled) return FAILED;
        NSDictionary *saved = file();
        NSMutableDictionary *other = [saved mutableCopy];
        other[@"ui"] = @{@"hiddenSubs":@[@"alice"]};
        if (![other writeToFile:k atomically:YES]) return FAILED;
        NSMutableDictionary *stale = rbui_state(k);
        stale[@"hideClips"] = @YES;
        if (![saved writeToFile:k atomically:YES] || rbui_save(k) || ![saved isEqual:file()]) return FAILED;
        rbui_state(k)[@"hideClips"] = @YES;
        if (!rbui_save(k) || ![saved[@"ui"][@"bypass"] isEqual:file()[@"ui"][@"bypass"]]) return FAILED;
        return [rbby_click(@"dialogue", NO) hasPrefix:@"Turn On"] && eq.enabled && !limit.enabled;
    });
    test("group bypass preflights protected siblings and rolls back a later refused effect", ^BOOL{
        project(YES);
        FFAnchoredClip *child = rbm_clipFor(rbm_root(), @"alice");
        FixtureEffect *eq = [FixtureEffect new], *limit = [FixtureEffect new];
        eq.effectID = @"EQ"; eq.parameter = @1; eq.enabled = YES;
        limit.effectID = @"Limit"; limit.parameter = @2; limit.enabled = YES;
        dialogue().effects = @[eq]; child.localAudioEffects.effects = @[limit];
        child.markers = @[@"protected"];
        if (![rbby_click(@"dialogue", YES) hasPrefix:@"ERR"] || !eq.enabled || file()[@"ui"][@"bypass"]) return FAILED;
        child.markers = @[]; limit.reject = YES;
        if (![rbby_click(@"dialogue", YES) hasPrefix:@"ERR"] || !eq.enabled || !limit.enabled ||
            file()[@"ui"][@"bypass"] || host.undoManager.canUndo) return FAILED;
        limit.reject = NO;
        return [rbby_click(@"dialogue", YES) hasPrefix:@"Bypass"] && !eq.enabled && !limit.enabled &&
            [file()[@"ui"][@"bypass"] count] == 2;
    });
    test("hidden bypass and stack transfer together even to a warm destination with visibility settings", ^BOOL{
        project(YES);
        FixtureEffect *fx = [FixtureEffect new]; fx.effectID = @"EQ"; fx.parameter = @1; fx.enabled = YES;
        dialogue().effects = @[fx]; doHideUser();
        if (![rbby_click(@"dialogue", NO) hasPrefix:@"Bypass"]) return FAILED;
        NSString *src = storeFile();
        NSDictionary *mask = file()[@"ui"][@"bypass"];
        project(NO); NSString *dst = storeFile();
        rbui_state(dst)[@"hiddenSubs"] = @[@"alice"];
        if (!rbui_save(dst) || rbui_state(dst)[@"bypass"]) return FAILED;
        rbdup_copyFile(src, dst, host);
        FixtureEffect *copy = dialogue().effects.firstObject;
        return copy && !copy.enabled && [mask isEqual:rbui_state(dst)[@"bypass"]] &&
            [rbui_state(dst)[@"hiddenSubs"] isEqual:@[@"alice"]] &&
            [rbby_click(@"dialogue", NO) hasPrefix:@"Turn On"] &&
            [(FixtureEffect *)dialogue().effects.firstObject enabled];
    });
    test("a marker vetoes a wheel edit and live trim while an owned gesture reaches both", ^BOOL{
        project(YES); id root = rbm_root(); NSString *key = seqKeyOf(root);
        FFAnchoredClip *clip = rbx_levelOwner(root, key, @"dialogue");
        NSString *meter = rbm_meterKey(root, @"dialogue");
        uintptr_t cookie = rbm_reserveMeter(meter, gStreamEpoch);
        if (!cookie) return FAILED;
        @try {
            if (!clip || !rbm_trimBegin(@"dialogue")) return FAILED;
            clip.markers = @[@"protected"];
            NSNumber *readback = rbx_currentLevel(root, key, @"dialogue", nil);
            if (!readback || fabs(readback.doubleValue - rbm_dB(0.5)) > 1e-5 ||
                rbx_currentLevel(root, @"other", @"dialogue", nil) ||
                rbx_currentLevel(root, key, @"dialogue", [NSObject new])) return FAILED;
            rbm_begin(@"Wheel");
            BOOL changed = rbx_liveLevel(root, key, @"dialogue", clip, -12, -6, -6, meter);
            rbm_end();
            float x[] = {1,1,1};
            AudioBufferList list = {.mNumberBuffers=1, .mBuffers={{1,sizeof x,x}}};
            AudioUnitRenderActionFlags flags = kAudioUnitRenderAction_PostRender;
            rbm_meterNotify((void *)cookie, &flags, NULL, 0, 3, &list);
            if (changed || clip.localAudioEffects.gain != 0.5 || x[0] != 1 || x[2] != 1 ||
                rbx_levelOwner(root, key, @"dialogue")) return FAILED;
            clip.markers = @[];
            if (!rbm_trimBegin(@"dialogue")) return FAILED;
            rbm_begin(@"Wheel");
            changed = rbx_liveLevel(root, key, @"dialogue", clip, -12, -6, -6, meter);
            rbm_meterNotify((void *)cookie, &flags, NULL, 0, 3, &list);
            NSString *result = rbm_end();
            return changed && [result hasPrefix:@"edit ended:"] && x[2] < 1 &&
                   fabs(clip.localAudioEffects.gain - rbm_lin(-12)) < 1e-5;
        } @finally { rbm_trimClearKey(meter); rbm_retire(cookie); }
    });
    test("grouped stereo and planar buffers share one gain per frame with bounded writes", ^BOOL{
        for (UInt32 nc = 1; nc <= 2; ++nc) {
            RBMeterSlot slot = {0}; slot.trimGen = 1;
            RBMeterRef ref = {&slot, 1, 1};
            float a[] = {1,1,1,1,1,1,1,1,3}, b[] = {-2,-2,-2,-2,-2,-2,-2,-2,4};
            struct { UInt32 count; AudioBuffer buffers[2]; } group =
                {2, {{nc, sizeof a, a}, {nc, (UInt32)(4 * nc * sizeof(float)), b}}};
            AudioUnitRenderActionFlags flags = kAudioUnitRenderAction_PostRender;
            rbm_renderSamples(&ref, &flags, NULL, 0, 4, (AudioBufferList *)&group);
            for (UInt32 i = 0; i < 4 * nc; ++i) {
                if (a[i] >= 1 || b[i] != -2 * a[i] || a[i] != a[i - i % nc]) return FAILED;
            }
            if (a[3 * nc] >= a[0] || ref.cur != a[3 * nc] || a[8] != 3 || b[8] != 4 ||
                slot.pkR != slot.pkL * (nc == 1 ? 2 : 1) || !slot.pkL) return FAILED;
        }
        return YES;
    });
    test("armed levels and pan preserve adjacent 60 fps points and replace only an equal rational time", ^BOOL{
        project(YES); host.undoManager.groupsByEvent = NO;
        dialogue().surroundPannerEffect = [FixtureStack new];
        [RBBusModel setArmed:YES forRole:@"dialogue"]; rbm_begin(@"ride");
        BOOL ok = YES; host.isPlaying = YES;
        @try {
            for (int i = 0; i < 3; ++i) {
                host.playheadTime = i == 2 ? CMTimeMake(24000,24000) : CMTimeMake(60 + i,60);
                if (![[RBBusModel faderSetDB:-2-i currentDB:0 forRole:@"dialogue"] isEqual:@"edit pending"] ||
                    ![[RBBusModel panDragTo:10+i currentPan:0 forRole:@"dialogue"] isEqual:@"edit pending"]) ok = NO;
            }
        } @finally { host.isPlaying = NO; [RBBusModel setArmed:NO forRole:@"dialogue"]; rbm_end(); }
        NSArray *levels = rbm_points(dialogue()), *pan = rbm_points(dialogue().surroundPannerEffect);
        if (!ok || levels.count != 2 || pan.count != 2 || CMTimeCompare(rbm_pointTime(levels[1]), CMTimeMake(61,60)) ||
            fabs([levels[0][@"linear"] doubleValue] - rbm_lin(-4)) > 1e-6 ||
            fabs([levels[1][@"linear"] doubleValue] - rbm_lin(-3)) > 1e-6 ||
            ![pan[0][@"linear"] isEqual:@12] || ![pan[1][@"linear"] isEqual:@11]) return FAILED;
        [host.undoManager undo];
        return !dialogue().points.count && !dialogue().surroundPannerEffect.points.count;
    });
    test("a dropped middle point rolls back the entire unarmed level or pan move", ^BOOL{
        for (int pan = 0; pan < 2; pan++) {
            project(YES); host.undoManager.groupsByEvent = NO;
            FixtureStack *ch = dialogue();
            if (pan) { ch.surroundPannerEffect = [FixtureStack new]; ch = ch.surroundPannerEffect; }
            ch.points = [@[@[@1,@60,@0.2], @[@2,@60,@0.4], @[@3,@60,@0.6]] mutableCopy];
            NSArray *before = [ch.points copy]; ch.dropInsert = 2;
            NSString *result = pan ? [RBBusModel panDragTo:10 currentPan:0 forRole:@"dialogue"] :
                                     [RBBusModel faderSetDB:1 currentDB:0 forRole:@"dialogue"];
            if (![result hasPrefix:@"ERR"] || ![before isEqual:ch.points] || host.undoManager.canUndo) return FAILED;
            ch.dropInsert = 0;
            result = pan ? [RBBusModel panDragTo:10 currentPan:0 forRole:@"dialogue"] :
                           [RBBusModel faderSetDB:1 currentDB:0 forRole:@"dialogue"];
            if (![result containsString:@" ok"] || ch.points.count != 3 ||
                fabs([ch.points[1][2] doubleValue] - (pan ? 10.4 : 0.4 * rbm_lin(1))) > 1e-6) return FAILED;
        }
        return YES;
    });
    test("a newer hidden curve survives Undo and Redo on the same manager", ^BOOL{
        for (int redo = 0; redo < 2; ++redo) {
            project(YES); doHideUser(); host.undoManager.groupsByEvent = NO;
            if (![[RBBusModel setLevelDB:-12 forRole:@"dialogue"] containsString:@" ok"]) return FAILED;
            if (redo) [host.undoManager undo];
            if (!publishGain(@"dialogue", 0.8)) return FAILED;
            NSDictionary *newer = file();
            if (redo) [host.undoManager redo]; else [host.undoManager undo];
            if (![newer isEqual:file()] || dialogue().gain != 0.8) return FAILED;
        }
        return YES;
    });
    test("unrelated hidden changes survive a successful Undo and Redo", ^BOOL{
        project(YES); doHideUser(); host.undoManager.groupsByEvent = NO;
        if (![[RBBusModel setLevelDB:-12 forRole:@"dialogue"] containsString:@" ok"] ||
            !publishGain(kMasterUID, 0.43)) return FAILED;
        [host.undoManager undo];
        if (dialogue().gain != 0.5) return FAILED;
        [host.undoManager redo];
        return fabs(dialogue().gain - rbm_lin(-12)) < 1e-6 && stackVolume(rbPlaybackPlan(rbm_root())[@"master"]) == 0.43;
    });
    test("a start change or a live edit invalidates an old Undo receipt", ^BOOL{
        for (int live = 0; live < 2; ++live) {
            project(YES); host.undoManager.groupsByEvent = NO;
            NSData *d = archive(dialogue()); dialogue().gain = 0.6;
            if (rbm_commit(@{@"dialogue":d}, @"Level", @"level")) return FAILED;
            if (live) dialogue().gain = 0.9; else host.start = CMTimeMake(3600, 1);
            [host.undoManager undo];
            if (dialogue().gain != (live ? 0.9 : 0.6)) return FAILED;
        }
        return YES;
    });
    test("a real Dialogue Mix survives the graph split beside processed Music", ^BOOL{
        project(NO);
        FixtureRoot *root = host.primaryObject;
        FixtureRole *used = host.roleMap[@"mix"], *music = role(@"music", @"Music", nil);
        [root.containedItems.firstObject setRoles:[NSSet setWithObject:used]];
        root.roles = [NSSet setWithObjects:used, music, nil];
        if (rbrg_mixSubrole(host, host.roleMap[@"dialogue"], YES) || rbrg_isMasterRole(used)) return FAILED;
        return fixtureCaller(^BOOL(FixtureGraph *src, FixtureGraph *opts) {
            FixtureStack *stack = [FixtureStack new]; stack.gain = 0.5;
            BOOL required = NO;
            id result = (__bridge_transfer id)buildMix(src, NULL, NULL, opts, root,
                @{@"busses":@[@{@"main":@"music", @"stack":stack}], @"assigned":@{@"mix":@"dialogue"}}, gStreamEpoch, &required);
            NSMutableSet *unionRoles = [NSMutableSet set];
            for (FixtureGraph *child in fixtureChildren) [unionRoles unionSet:child.playRoles];
            return result && required && fixtureChildren.count == 2 && [unionRoles isEqual:root.roles];
        });
    });
    test("deep Dialogue plus shallow Music preserves a muted hidden and then shown Alice", ^BOOL{
        project(YES); FixtureRoot *root = host.primaryObject;
        id child = root.containedItems.firstObject;
        for (int i = 0; i < 8; ++i) {
            FFAnchoredCollection *parent = [FFAnchoredCollection new];
            parent.roles = [NSSet set]; parent.containedItems = @[child]; parent.anchoredItems = @[];
            child = parent;
        }
        FixtureRole *music = role(@"music", @"Music", nil);
        FFAnchoredClip *score = makeClip(@"Score", nil, 1);
        score.roles = [NSSet setWithObject:music];
        root.roles = [NSSet setWithObjects:music, host.roleMap[@"master"], host.roleMap[@"alice"], nil];
        root.containedItems = @[child, score]; ++gRBGen;
        rbsm_reconcile();
        if (!intact(0.5) || host.removeCalls || ![doHideUser() hasPrefix:@"hidden"]) return FAILED;
        for (int i = 0; i < 2; ++i) {
            BOOL found = NO;
            for (NSDictionary *bus in rbPlanForRequest(root, i)[@"busses"])
                if ([bus[@"sub"] isEqual:@"alice"] && [bus[@"main"] isEqual:@"dialogue"] && [bus[@"silent"] boolValue]) found = YES;
            if (!found) return FAILED;
        }
        return [file()[@"busses"][@"alice"][@"main"] isEqual:@"dialogue"];
    });
    test("a cycle or raced role scan is inconclusive and cannot prune an existing bus", ^BOOL{
        project(YES); FixtureRoot *root = host.primaryObject;
        FFAnchoredClip *row = root.containedItems.firstObject;
        root.onRoles = ^{ ++gRBGen; };
        if (subRoleMap(root)) return FAILED;
        root.onRoles = nil; row.containedItems = @[row];
        BOOL complete = subRoleMap(root) != nil;
        rbsm_reconcile(); rbrm_reconcile(); rbrm_reconcile();
        row.containedItems = @[];
        return !complete && !host.removeCalls && subRoleMap(root)[@"alice"] && intact(0.5);
    });
    test("hidden mute refuses missing, unreadable and malformed disk at the stream caller and recovers", ^BOOL{
        project(YES); host.primaryObject.anchoredItems[1].isPlaybackEnabled = NO;
        if (![doHideUser() hasPrefix:@"hidden"]) return FAILED;
        NSString *key = storeFile();
        NSDictionary *saved = file();
        return fixtureCaller(^BOOL(FixtureGraph *src, FixtureGraph *opts) {
            if (!fixtureRequest(src, opts) || fixtureChildren.count) return FAILED;
            if (![NSFileManager.defaultManager removeItemAtPath:key error:nil]) return FAILED;
            if (fixtureRequest(src, opts) || rbPlaybackPlan(rbm_root()) || rb_storeForUpdate(key, nil)) return FAILED;
            if (![[@"broken" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:key atomically:YES] ||
                fixtureRequest(src, opts)) return FAILED;
            for (id invalid in @[@"bad", @{@"dialogue":@{@"stackData":archive(@"wrong class")}},
                                  @{@"dialogue":@{@"stackData":archive([FixtureStack new]), @"enabled":@2}}]) {
                if (![@{@"busses":invalid} writeToFile:key atomically:YES] ||
                    fixtureRequest(src, opts) || rbPlaybackPlan(rbm_root())) return FAILED;
            }
            return [saved writeToFile:key atomically:YES] && fixtureRequest(src, opts) && !fixtureChildren.count;
        });
    });
    test("unreadable spine or anchors block local and detached reads and rival Show", ^BOOL{
        FixtureProject *copy = project(YES); project(YES); copy.URL = host.URL;
        FixtureRoot *root = host.primaryObject;
        NSArray *spine = root.containedItems;
        NSMutableArray *anchors = root.anchoredItems;
        root.anchoredItems = (id)@"unreadable";
        if (rbPlaybackPlan(root) || rbPlanForRequest(copy.primaryObject, YES) ||
            [doShow() hasPrefix:@"shown"]) return FAILED;
        root.anchoredItems = anchors; root.containedItems = (id)@"unreadable";
        if (rbPlaybackPlan(root)) return FAILED;
        root.containedItems = spine;
        FFAnchoredClip *item = spine.firstObject;
        item.anchoredItems = (id)@"unreadable";
        if (rbPlanForRequest(copy.primaryObject, YES) || rbPlaybackPlan(root)) return FAILED;
        item.anchoredItems = @[];
        return playDialogue(rbPlanForRequest(copy.primaryObject, YES)).gain == 0.5 && countMixes() == 3;
    });
    test("a readable live mute wins without a stack over both absent and enabled archives", ^BOOL{
        for (int saved = 0; saved < 2; ++saved) {
            project(YES);
            if (saved) { host.removalLimit = 0; toggle(); toggle(); }
            FFAnchoredClip *clip = rbm_clipFor(rbm_root(), @"dialogue");
            clip.localAudioEffects = nil; clip.isPlaybackEnabled = NO;
            if (!fixtureCaller(^BOOL(FixtureGraph *src, FixtureGraph *opts) {
                for (int i = 0; i < 2; ++i) {
                    opts.isForPlayback = i;
                    if (!fixtureRequest(src, opts) || fixtureChildren.count) return FAILED;
                }
                return YES;
            })) return FAILED;
            clip.throwPlayback = YES;
            if (rbPlaybackPlan(rbm_root())) return FAILED;
        }
        return YES;
    });
    test("hidden automation needs the current rational start before and after an unsuccessful shift", ^BOOL{
        project(YES); [dialogue().points addObject:@[@1,@24,@1]];
        if (![doHideUser() hasPrefix:@"hidden"]) return FAILED;
        host.start = CMTimeMake(3600, 1);
        NSDictionary *before = file();
        if (rbPlaybackPlan(rbm_root()) || rbPlanForRequest(rbm_root(), YES)) return FAILED;
        rbm_begin(@"block shift"); BOOL shifted = rbs_sync(storeFile(), host); rbm_end();
        if (shifted || ![before isEqual:file()] || rbPlanForRequest(rbm_root(), YES)) return FAILED;
        if (!rbs_sync(storeFile(), host)) return FAILED;
        return playDialogue(rbPlaybackPlan(rbm_root())).gain == 0.5 &&
            playDialogue(rbPlanForRequest(rbm_root(), YES)).points.count == 1;
    });
    test("Duplicate pending, conversion, timeout and completion leave other muted streams and guards active", ^BOOL{
        FixtureProject *other = project(YES), *copy = project(YES); project(YES);
        host.primaryObject.anchoredItems[1].isPlaybackEnabled = NO;
        other.primaryObject.anchoredItems[1].isPlaybackEnabled = NO;
        unsigned long epoch = gStreamEpoch;
        return fixtureCaller(^BOOL(FixtureGraph *src, FixtureGraph *opts) {
            gRBNBusy = YES; gRBN2Orig = host;
            if (!fixtureRequest(src, opts) || fixtureChildren.count) return FAILED;
            rbn_finish(@"timeout", NO);
            gRBNBusy = YES; gRBN2Orig = host;
            rbn_beginCopy(copy, rbdup_storeFile(copy));
            BOOL removed = NO;
            if ([rbg_filterItems(host.primaryObject.anchoredItems, &removed) count] || !removed) return FAILED;
            if (!fixtureRequest(src, opts) || fixtureChildren.count) return FAILED;
            src.anchoredObject = other.primaryObject;
            if (!fixtureRequest(src, opts) || fixtureChildren.count) return FAILED;
            src.anchoredObject = copy.primaryObject;
            if (![fixtureRequest(src, opts) isKindOfClass:FixtureGraph.class] || fixtureChildren.count != 1) return FAILED;
            rbn_finish(@"complete", NO);
            src.anchoredObject = host.primaryObject;
            return fixtureRequest(src, opts) && fixtureChildren.count == 1 && gStreamEpoch == epoch && !rb_converting(copy);
        });
    });
    test("a proven same-library export uses a private snapshot and keeps it after a project switch", ^BOOL{
        FixtureProject *src = project(YES);
        rbRefreshLiveMix();
        FixtureProject *copy = project(NO); copy.URL = src.URL;
        host = src; // an export copy is never the open editor
        NSDictionary *plan = rbPlaybackPlan(copy.primaryObject);
        FixtureStack *stack = playDialogue(plan);
        host = src;
        if (stack == dialogue() || stack.gain != 0.5) return FAILED;
        dialogue().gain = 0.75;
        FixtureProject *other = project(NO); showFixture(0.9); rbRefreshLiveMix();
        return stack.gain == 0.5 && !playDialogue(rbPlaybackPlan(copy.primaryObject)) &&
            playDialogue(rbPlaybackPlan(other.primaryObject)).gain == 0.9;
    });
    test("a stale generation cannot win an export even with a stale visible copy", ^BOOL{
        FixtureProject *copy = project(YES), *src = project(YES); copy.URL = src.URL;
        rbRefreshLiveMix(); dialogue().gain = 0.72; gRBGen++;
        __block NSDictionary *stale = nil;
        dispatch_group_t group = dispatch_group_create();
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            stale = rbPlanForRequest(copy.primaryObject, YES);
        });
        dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
        if (stale || playDialogue(rbPlanForRequest(copy.primaryObject, YES)).gain != 0.72) return FAILED;
        if (!rbx_setMuted(@"dialogue", YES)) return FAILED;
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            stale = rbPlanForRequest(copy.primaryObject, YES);
        });
        dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
        for (NSDictionary *bus in stale[@"busses"]) if ([bus[@"main"] isEqual:@"dialogue"] && !bus[@"sub"])
            return [bus[@"silent"] boolValue] && clipOn(copy.primaryObject.anchoredItems[1]);
        return FAILED;
    });
    test("hidden publication suppresses stale export anchors and an invalid refresh cannot reuse a mix", ^BOOL{
        FixtureProject *copy = project(YES), *src = project(YES); copy.URL = src.URL;
        dialogue().gain = 0.64; rbRefreshLiveMix();
        FFAnchoredClip *mix = src.primaryObject.anchoredItems[1]; mix.throwPlayback = YES;
        if (rbPlanForRequest(copy.primaryObject, YES)) return FAILED;
        mix.throwPlayback = NO; doHideUser();
        return !countMixes() && playDialogue(rbPlanForRequest(copy.primaryObject, YES)).gain == 0.64;
    });
    test("graph builders see private whole saved revisions while the editor commits and undoes", ^BOOL{
        project(YES); doHideUser(); host.undoManager.groupsByEvent = NO;
        FixtureRoot *root = host.primaryObject; FixtureStack *editor = dialogue();
        NSDictionary *first = rbPlaybackPlan(root);
        FixtureStack *a = playDialogue(first), *b = playDialogue(rbPlaybackPlan(root));
        if (!a || a == b || a == editor || b == editor || a.gain != 0.5) return FAILED;
        dispatch_group_t group = dispatch_group_create();
        dispatch_semaphore_t started = dispatch_semaphore_create(0);
        __block BOOL valid = YES;
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            dispatch_semaphore_signal(started);
            for (int i = 0; i < 32; i++) @autoreleasepool {
                NSDictionary *plan = rbPlaybackPlan(root);
                FixtureStack *bus = playDialogue(plan);
                if (!bus || bus == editor || (bus.gain != 0.5 && bus.gain != 0.75) ||
                    stackVolume(plan[@"master"]) != 0.8) valid = NO;
            }
        });
        dispatch_semaphore_wait(started, DISPATCH_TIME_FOREVER);
        BOOL wrote = YES;
        for (int i = 0; i < 4; i++) {
            NSData *before = archive(dialogue()); dialogue().gain = 0.75;
            if (rbm_commit(@{@"dialogue":before}, @"Level", @"level")) { wrote = NO; break; }
            [host.undoManager undo];
        }
        dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
        return valid && wrote && a.gain == 0.5 && dialogue().gain == 0.5;
    });
    test("detached and inactive same-ID copies cannot read or retime the active library", ^BOOL{
        FixtureProject *a = project(YES); toggle();
        gEnabled = YES;
        NSString *key = storeFile();
        FixtureProject *b = project(YES); b.start = CMTimeMake(30, 1);
        rbRefreshLiveMix();
        if (rbs_sync(key, a)) return FAILED;
        a.URL = nil; a.start = kCMTimeInvalid;
        if (seqKeyOf(a.primaryObject) || [rbPlaybackPlan(a.primaryObject)[@"busses"] count] || rbs_sync(storeFile(), a)) return FAILED;
        return !file() && [gStartRec[key] doubleValue] == 0;
    });
    test("failed timecode persistence never publishes the shifted cache", ^BOOL{
        project(YES); [dialogue().points addObject:@[@0,@24,@1]];
        doHideUser();
        NSString *key = storeFile(), *backup = [key stringByAppendingString:@".before"];
        FixtureStack *old = dialogue(); host.start = CMTimeMake(1,24);
        NSFileManager *fm = NSFileManager.defaultManager;
        if (![fm moveItemAtPath:key toPath:backup error:nil] ||
            ![fm createDirectoryAtPath:key withIntermediateDirectories:NO attributes:nil error:nil]) return FAILED;
        if (rbs_sync(key, host) || old != dialogue() || [gStartRec[key] doubleValue] != 0) return FAILED;
        if (![fm removeItemAtPath:key error:nil] || ![fm moveItemAtPath:backup toPath:key error:nil]) return FAILED;
        return rbs_sync(key, host) && [dialogue().points.firstObject[0] intValue] == 1;
    });
    test("a rational one-frame start change keeps all 2001 keys and survives cache eviction", ^BOOL{
        project(YES);
        for (int i = 0; i <= 2000; i++) [dialogue().points addObject:@[@(i), @24, @(i * 0.001)]];
        doHideUser();
        FixtureStack *old = dialogue();
        host.start = CMTimeMake(1, 24);
        if (!rbs_sync(storeFile(), host) || dialogue() == old || [old.points.firstObject[0] intValue]) return FAILED;
        [gStore removeAllObjects]; [gStartRec removeAllObjects];
        NSArray *points = rbm_points(dialogue());
        if (points.count != 2001) return FAILED;
        for (int i = 0; i <= 2000; i++) if (CMTimeCompare(rbm_pointTime(points[i]), CMTimeMake(i+1,24)) ||
            [points[i][@"linear"] doubleValue] != i * 0.001) return FAILED;
        return CMTimeCompare(rbs_time(file()[@"startTime"]), host.start) == 0;
    });
    test("a missing start, refused removal, lost insert or throwing pan keeps both originals", ^BOOL{
        project(YES);
        FixtureStack *source = dialogue();
        source.points = [@[@[@1,@24,@0.5], @[@2,@24,@0.8]] mutableCopy];
        source.surroundPannerEffect = [FixtureStack new];
        source.surroundPannerEffect.points = [source.points mutableCopy];
        doHideUser();
        FixtureStack *old = dialogue(); NSDictionary *before = file();
        host.start = kCMTimeInvalid;
        if (rbs_sync(storeFile(), host)) return FAILED;
        host.start = CMTimeMake(1,24); old.refuseRemoval = YES;
        if (rbs_sync(storeFile(), host)) return FAILED;
        old.refuseRemoval = NO; old.dropInsert = 2;
        if (rbs_sync(storeFile(), host)) return FAILED;
        old.dropInsert = 0; old.surroundPannerEffect.throwOnInsert = YES;
        if (rbs_sync(storeFile(), host) || ![file() isEqual:before] || dialogue() != old ||
            !rbm_channelsMatch(old, source) || [gStartRec[storeFile()] doubleValue] != 0) return FAILED;
        old.surroundPannerEffect.throwOnInsert = NO;
        return rbs_sync(storeFile(), host) && [dialogue().points.firstObject[0] intValue] == 2;
    });
    test("paused and newly attached meters remain reserved through exhaustion and a draining render", ^BOOL{
        uintptr_t handles[RB_SLOTS] = {0};
        uintptr_t first = 0, second = 0;
        BOOL draining = NO;
        @try {
            for (unsigned i = 0; i < RB_SLOTS; ++i) {
                handles[i] = rbm_reserveMeter([NSString stringWithFormat:@"role-%u", i], gStreamEpoch);
                if (!handles[i]) return FAILED;
            }
            if (rbm_reserveMeter(@"extra", gStreamEpoch)) return FAILED;
            RBMeterRef *old = rbm_enterRender(handles[0]);
            if (!old) return FAILED;
            draining = YES;
            RBMeterSlot *slot = old->sl; slot->stamp = CFAbsoluteTimeGetCurrent() - 10;
            rbm_retire(handles[0]);
            if (rbm_reserveMeter(@"while-draining", gStreamEpoch)) return FAILED;
            rbm_retire(handles[1]); rbm_retire(handles[2]);
            first = rbm_reserveMeter(@"first-new", gStreamEpoch);
            second = rbm_reserveMeter(@"second-new", gStreamEpoch);
            if (!first || !second || rbm_registration(first)->ref.sl == rbm_registration(second)->ref.sl ||
                rbm_registration(first)->ref.sl == slot || rbm_registration(second)->ref.sl == slot) return FAILED;
            slot->pkL = 1; slot->stamp = CFAbsoluteTimeGetCurrent();
            rbm_registration(handles[0])->rendering = 0; draining = NO;
            uintptr_t next = rbm_reserveMeter(@"recycled", gStreamEpoch);
            BOOL ok = next && rbm_registration(next)->ref.sl == slot && slot->pkL == 0 && !slot->stamp;
            float data = 1;
            AudioBufferList list = {.mNumberBuffers = 1, .mBuffers = {{1, sizeof(float), &data}}};
            AudioUnitRenderActionFlags flags = kAudioUnitRenderAction_PostRender;
            rbm_meterNotify((void *)handles[0], &flags, NULL, 0, 1, &list);
            ok = ok && !slot->blocks && !slot->pkL;
            rbm_meterNotify((void *)next, &flags, NULL, 0, 1, &list);
            rbm_retire(next);
            return ok && slot->blocks == 1 && slot->pkL == 1;
        } @finally {
            if (draining) rbm_registration(handles[0])->rendering = 0;
            for (unsigned i = 0; i < RB_SLOTS; ++i) rbm_retire(handles[i]);
            rbm_retire(first); rbm_retire(second);
        }
    });
    test("stream teardown and failed attachment release reservations without freeing callback memory", ^BOOL{
        static char tag;
        for (int i = 0; i < RB_REGISTRATIONS + 1; ++i) {
            uintptr_t cookie = rbm_reserveMeter(@"same-role", gStreamEpoch);
            if (!cookie) return FAILED;
            @autoreleasepool {
                NSObject *stream = [NSObject new];
                RBMeterLease *lease = [RBMeterLease new]; lease.cookie = cookie;
                objc_setAssociatedObject(stream, &tag, lease, OBJC_ASSOCIATION_RETAIN);
                if (i % 2) rbm_retire(cookie);
            }
            if (rbm_enterRender(cookie)) return FAILED;
        }
        return YES;
    });
    test("simultaneous same-project exports never receive the editor fader trim", ^BOOL{
        FixtureProject *copy = project(YES), *src = project(YES); copy.URL = src.URL;
        FixtureGraph *opts = [FixtureGraph new];
        if (rb_meterForPlayback(src.primaryObject, opts, @"dialogue")) return FAILED;
        opts.isForPlayback = YES;
        uintptr_t playing = rbm_reserveMeter(rb_meterForPlayback(src.primaryObject, opts, @"dialogue"), gStreamEpoch);
        // Even a mislabelled second playback root is isolated from this edit.
        uintptr_t exporting = rbm_reserveMeter(rb_meterForPlayback(copy.primaryObject, opts, @"dialogue"), gStreamEpoch);
        @try {
            if (!playing || !exporting || !rbm_trimBegin(@"dialogue")) return FAILED;
            rbm_trimSet(@"dialogue", 0.5);
            float a[] = {1,1,1}, b[] = {1,1,1};
            AudioBufferList list = {.mNumberBuffers=1, .mBuffers={{1,sizeof a,a}}};
            AudioUnitRenderActionFlags flags = kAudioUnitRenderAction_PostRender;
            rbm_meterNotify((void *)playing, &flags, NULL, 0, 3, &list);
            list.mBuffers[0].mData = b;
            rbm_meterNotify((void *)exporting, &flags, NULL, 0, 3, &list);
            return a[2] < 1 && b[0] == 1 && b[1] == 1 && b[2] == 1;
        } @finally { rbm_trimClear(@"dialogue"); rbm_retire(playing); rbm_retire(exporting); }
    });
    test("a zero-frame render never changes spare buffer capacity", ^BOOL{
        RBMeterSlot slot = {0}; slot.trimGen = 1;
        float data[] = {1, -1};
        render(&slot, data, 2, 1, 0, 1, 0);
        return data[0] == 1 && data[1] == -1 && !slot.blocks;
    });
    test("failed and silent renders are never trimmed or metered", ^BOOL{
        RBMeterSlot slot = {0}; slot.trimGen = 1;
        float data[] = {1, -1};
        render(&slot, data, 2, 1, 2, 1, kAudioUnitRenderAction_PostRenderError);
        render(&slot, data, 2, 1, 2, 1, kAudioUnitRenderAction_OutputIsSilence);
        return data[0] == 1 && data[1] == -1 && !slot.blocks;
    });
    test("interleaved trim uses the same gain per frame and stops at the frame limit", ^BOOL{
        RBMeterSlot slot = {0}; slot.trimGen = 1;
        float data[] = {1, -1, 1, -1, 2, -2};
        render(&slot, data, 6, 2, 2, 1, 0);
        return data[0] < 1 && data[0] == -data[1] && data[2] < data[0] && data[2] == -data[3] &&
               data[4] == 2 && data[5] == -2 && slot.blocks == 1 && slot.pkL == slot.pkR && slot.pkL < 1;
    });
    test("a rebuilt stream ignores old live trim and meters mono on both sides", ^BOOL{
        RBMeterSlot slot = {0}; slot.trimGen = 1;
        float data[] = {0.5, -0.5, -1};
        render(&slot, data, 3, 1, 2, 2, 0);
        return slot.pkL == 0.5 && slot.pkR == 0.5 && slot.rmsL == 0.25 && data[1] == -0.5;
    });
    test("nonfinite input cannot poison subsequent meter reads", ^BOOL{
        RBMeterSlot slot = {0};
        float data[] = {INFINITY, NAN, 0.5, -0.5};
        render(&slot, data, 4, 2, 2, 1, 0);
        return slot.pkL == 0.5 && slot.pkR == 0.5 && slot.rmsL == 0.25 && slot.rmsR == 0.25;
    });
    test("disabling bypasses trim and rejects pending and late requests across re-enable", ^BOOL{
        RBMeterSlot slot = {0}; slot.trimGen = 1;
        float data[] = {1};
        NSObject *src = [NSObject new]; NSSet *roles = [NSSet setWithObject:@"r"];
        unsigned long epoch = gStreamEpoch;
        NSSet *sub = rbRequestRoles(src, roles, @{@"sub":@{}}, epoch);
        NSSet *master = rbRequestRoles(src, roles, @{@"master":@{}}, epoch);
        toggle();
        render(&slot, data, 1, 1, 1, 1, 0);
        toggle();
        return sub && master && data[0] == 1 && !slot.blocks && !rbTakeAnswer(src, sub, gStreamEpoch) &&
            !rbTakeAnswer(src, master, gStreamEpoch) && !rbRequestRoles(src, roles, @{}, epoch);
    });
    test("overlapping same-source requests follow their own options once in either order", ^BOOL{
        NSObject *src = [NSObject new]; NSSet *roles = [NSSet setWithObject:@"r"];
        for (int reverse = 0; reverse < 2; reverse++) {
            NSSet *a = rbRequestRoles(src, roles, @{@"mute":@YES}, gStreamEpoch);
            NSSet *b = rbRequestRoles(src, roles, @{@"mute":@NO}, gStreamEpoch);
            if (!a || !b || a == b || rbTakeAnswer([NSObject new], a, gStreamEpoch) ||
                rbTakeAnswer(src, roles, gStreamEpoch)) return FAILED;
            NSDictionary *first = rbTakeAnswer(src, [(reverse ? b : a) copy], gStreamEpoch);
            NSDictionary *last = rbTakeAnswer(src, [(reverse ? a : b) copy], gStreamEpoch);
            if (!first || !last || [first[@"mute"] boolValue] != !reverse ||
                [last[@"mute"] boolValue] != reverse || rbTakeAnswer(src, a, gStreamEpoch)) return FAILED;
        }
        return YES;
    });
    test("a required graph failure never retries the original source with a muted role", ^BOOL{
        project(YES);
        host.primaryObject.roles = [NSSet setWithObjects:host.roleMap[@"alice"], host.roleMap[@"dialogue"],
                                    role(@"music", @"Music", nil), nil];
        return fixtureCaller(^BOOL(FixtureGraph *src, FixtureGraph *opts) {
            fixtureFailAt = 1;
            if (fixtureRequest(src, opts) || fixtureChildren.count != 2) return FAILED;
            FixtureGraph *stale = fixtureChildren.firstObject;
            if (fixtureRequest(src, stale) || fixtureChildren.count != 2) return FAILED;
            fixtureFailAt = -1;
            return fixtureRequest(src, opts) && fixtureChildren.count == 4;
        });
    });
    test("ordinary children must confirm their role filter and effect stack", ^BOOL{
        project(YES);
        host.primaryObject.containedItems = @[makeClip(@"Voice", @"dialogue", 1)];
        host.primaryObject.roles = [NSSet setWithObject:host.roleMap[@"dialogue"]];
        return fixtureCaller(^BOOL(FixtureGraph *src, FixtureGraph *opts) {
            fixtureRefuseRoles = YES;
            if (fixtureRequest(src, opts)) return FAILED;
            fixtureRefuseRoles = NO; fixtureRefuseEffects = YES;
            if (fixtureRequest(src, opts)) return FAILED;
            fixtureRefuseEffects = NO;
            return fixtureRequest(src, opts) && fixtureChildren.count == 3;
        });
    });
    test("a synchronous inner request must use its own ticket and propagate a failed submix", ^BOOL{
        project(YES);
        host.primaryObject.roles = [NSSet setWithObjects:host.roleMap[@"alice"], host.roleMap[@"dialogue"], nil];
        return fixtureCaller(^BOOL(FixtureGraph *src, FixtureGraph *opts) {
            fixtureSync = fixtureCopyRoles = YES;
            if (fixtureRequest(src, opts) || fixtureInnerCalls != 1 || fixtureInnerSuccess) return FAILED;
            fixtureCopyRoles = NO; fixtureFailAt = 0;
            if (fixtureRequest(src, opts) || fixtureInnerCalls != 2 || fixtureInnerSuccess) return FAILED;
            fixtureFailAt = -1;
            if (!fixtureRequest(src, opts) || fixtureInnerCalls != 3 || fixtureInnerSuccess != 1) return FAILED;
            FixtureGraph *rest = fixtureChildren.lastObject;
            return [rest.playRoles isEqual:[NSSet setWithObject:host.roleMap[@"dialogue"]]];
        });
    });
    test("a synchronous master propagates failure and allows an unprocessed input when alone", ^BOOL{
        project(YES);
        host.primaryObject.containedItems = @[makeClip(@"Voice", @"dialogue", 1)];
        host.primaryObject.roles = [NSSet setWithObject:host.roleMap[@"dialogue"]];
        return fixtureCaller(^BOOL(FixtureGraph *src, FixtureGraph *opts) {
            fixtureSync = YES; prefs[@"RBMasterBus"] = @YES; fixtureFailAt = 0;
            if (fixtureRequest(src, opts) || fixtureInnerCalls != 1 || fixtureInnerSuccess) return FAILED;
            [host.primaryObject.anchoredItems removeObjectsInRange:NSMakeRange(1, 2)]; ++gRBGen;
            FixtureGraph *result = fixtureRequest(src, opts);
            return result.audioEffects && fixtureInnerCalls == 2 && fixtureInnerSuccess == 1;
        });
    });
    test("an empty project and an unrelated export stem keep their normal streams", ^BOOL{
        project(NO);
        return fixtureCaller(^BOOL(FixtureGraph *src, FixtureGraph *opts) {
            fixtureFailAt = 0;
            if (![fixtureRequest(src, opts) isKindOfClass:FixtureGraph.class]) return FAILED;
            showFixture(0.5); ++gRBGen;
            opts.playRoles = [NSSet setWithObject:role(@"music", @"Music", nil)];
            return [fixtureRequest(src, opts) isKindOfClass:FixtureGraph.class] && fixtureChildren.count == 2;
        });
    });
    test("connection failure on this or any later child cancels every unused answer", ^BOOL{
        __typeof__(gOrigNew) oldNew = gOrigNew;
        __typeof__(gOrigAdjust) oldAdjust = gOrigAdjust;
        __typeof__(G_ConnectExt) oldConnect = G_ConnectExt;
        gOrigNew = fixtureStream; gOrigAdjust = fixtureAdjust; G_ConnectExt = fixtureConnect;
        NSObject *src = [NSObject new];
        NSDictionary *cfg = @{@"roles":[NSSet setWithObject:@"a"], @"subs":@[@{@"silent":@YES}], @"stack":[FixtureStack new]};
        @try {
            for (fixtureFailAt = 0; fixtureFailAt <= 2; fixtureFailAt++) {
                fixtureChildren = [NSMutableArray array];
                id mix = (__bridge_transfer id)rbConnectChildren(src, NULL, NULL, nil, @[cfg, cfg], @"fixture",
                    gStreamEpoch, [NSObject new], NULL, NULL, 2, 48000);
                BOOL success = fixtureFailAt == 2;
                if (!!mix != success || fixtureChildren.count != MIN(fixtureFailAt + 1, 2)) return FAILED;
                for (FixtureGraph *child in fixtureChildren) {
                    NSDictionary *answer = rbTakeAnswer(src, child.playRoles, gStreamEpoch);
                    if (!child.playRoles || (success ? answer[@"sub"] != cfg : answer != nil)) return FAILED;
                }
            }
        } @finally {
            fixtureChildren = nil; gOrigNew = oldNew; gOrigAdjust = oldAdjust; G_ConnectExt = oldConnect;
        }
        return YES;
    });
    test("equal counts and initial levels cannot conceal different automation or missing state", ^BOOL{
        FixtureStack *src = [FixtureStack new], *dst = [FixtureStack new];
        src.points = [@[@[@0,@24,@1], @[@120,@24,@0.6]] mutableCopy];
        dst.points = [@[@[@0,@24,@1], @[@120,@24,@0.7]] mutableCopy];
        if (rbm_channelsMatch(dst, src)) return FAILED;
        dst.points[1] = @[@121,@24,@0.6];
        if (rbm_channelsMatch(dst, src)) return FAILED;
        src.noState = YES;
        if (rbm_syncStack(dst, src) || [dst.points[1][0] intValue] != 121) return FAILED;
        src.noState = NO; src.truncate = YES;
        if (rbm_stackState(src)) return FAILED;
        src.truncate = NO;
        return rbm_syncStack(dst, src) && rbm_channelsMatch(dst, src);
    });
    test("effect order, bypass, parameters and pan are checked after sync", ^BOOL{
        FixtureEffect *fx = [FixtureEffect new];
        fx.enabled = YES; fx.parameter = @4; fx.effectID = @"EQ";
        FixtureStack *src = [FixtureStack new]; src.effects = @[fx];
        src.surroundPannerEffect = [FixtureStack new];
        src.surroundPannerEffect.points = [@[@[@0,@1,@0], @[@3,@1,@10]] mutableCopy];
        FixtureStack *dst = unarchive(archive(src));
        FixtureEffect *copy = dst.effects.firstObject;
        copy.parameter = @5; copy.reject = YES;
        if (rbm_syncStack(dst, src)) return FAILED;
        copy.reject = NO; if (!rbm_syncStack(dst, src)) return FAILED;
        copy.enabled = NO; if (rbm_channelsMatch(dst, src)) return FAILED;
        copy.enabled = YES;
        dst.surroundPannerEffect.points[1] = @[@3,@1,@20];
        return !rbm_channelsMatch(dst, src) && rbm_syncStack(dst, src);
    });
    test("a dropped pan insert cannot pass on an equal constant or erase its nearby neighbour", ^BOOL{
        project(YES);
        FixtureStack *pan = [FixtureStack new]; pan.gain = 4;
        [pan.points addObject:@[@23999,@24000,@2]];
        dialogue().surroundPannerEffect = pan;
        pan.dropInsert = 2;
        if (![[RBBusModel setPan:4 atSeconds:1 forRole:@"dialogue"] hasPrefix:@"ERR"] ||
            pan.points.count != 1 || host.undoManager.canUndo) return FAILED;
        pan.dropInsert = 0;
        return [[RBBusModel setPan:4 atSeconds:1 forRole:@"dialogue"] containsString:@" ok"] &&
            pan.points.count == 2 && [pan.points.firstObject[0] integerValue] == 23999;
    });
    test("a refused effect bypass does not publish a change or undo entry", ^BOOL{
        project(YES);
        FixtureEffect *fx = [FixtureEffect new];
        fx.effectID = @"EQ"; fx.parameter = @3; fx.enabled = YES; fx.reject = YES;
        dialogue().effects = @[fx];
        if (![[RBBusModel setEffectAt:0 enabled:NO forRole:@"dialogue"] hasPrefix:@"ERR"] ||
            !fx.enabled || host.undoManager.canUndo) return FAILED;
        fx.reject = NO;
        return [[RBBusModel setEffectAt:0 enabled:NO forRole:@"dialogue"] containsString:@" ok"] && !fx.enabled;
    });
    test("an unreadable survivor leaves the last committed playback stack available", ^BOOL{
        project(YES); host.removalLimit = 0; toggle(); toggle();
        FFAnchoredClip *clip = rbm_clipFor(rbm_root(), @"dialogue");
        clip.localAudioEffects = nil;
        NSDictionary *plan = rbPlaybackPlan(rbm_root());
        return playDialogue(plan).gain == 0.5 && stackVolume(plan[@"master"]) == 0.8;
    });
    test("deferred saving marks the edited stack after switching projects", ^BOOL{
        project(YES); host.isPlaying = YES;
        FixtureStack *edited = dialogue();
        gRBSkipRebuild = YES;
        @try { rbm_afterChange(@[@"dialogue"], @"effects"); }
        @finally { gRBSkipRebuild = NO; }
        if (!edited || edited.dirty) return FAILED;
        project(YES); rbm_flushDeferredDirty();
        return edited.dirty && !dialogue().dirty;
    });
    test("hidden levels, mute and grouped edits roll back when the library disappears", ^BOOL{
        project(YES); doHideUser();
        host.undoManager.groupsByEvent = NO;
        NSString *library = host.URL.path, *moved = [library stringByAppendingString:@".moved"];
        NSFileManager *fm = NSFileManager.defaultManager;
        NSDictionary *disk = file();
        if (![fm moveItemAtPath:library toPath:moved error:nil]) return FAILED;
        if (![[RBBusModel setLevelDB:-12 forRole:@"dialogue"] hasPrefix:@"ERR"] ||
            dialogue().gain != 0.5 || rbx_setMuted(@"dialogue", YES) || !rbsm_busEnabled(rbm_root(), @"dialogue")) return FAILED;
        rbm_begin(@"Two buses");
        [RBBusModel setLevelDB:-9 forRole:@"dialogue"]; [RBBusModel setLevelDB:-11 forRole:kMasterUID];
        NSString *result = rbm_end();
        if (![result hasPrefix:@"ERR"] || dialogue().gain != 0.5 || host.undoManager.canUndo ||
            ![fm moveItemAtPath:moved toPath:library error:nil]) return FAILED;
        [gStore removeAllObjects]; [gStartRec removeAllObjects];
        return [disk isEqual:file()] && dialogue().gain == 0.5 &&
            stackVolume(rbm_stack(rbm_root(), kMasterUID, NO, NULL)) == 0.8 && rbsm_busEnabled(rbm_root(), @"dialogue");
    });
    test("successful hidden edit persists and failed undo retains its committed value", ^BOOL{
        project(YES); doHideUser();
        host.undoManager.groupsByEvent = NO;
        if (![[RBBusModel setLevelDB:-12 forRole:@"dialogue"] containsString:@" ok"] ||
            !rbx_setMuted(@"dialogue", YES)) return FAILED;
        [gStore removeAllObjects]; [gStartRec removeAllObjects];
        double gain = dialogue().gain;
        if (fabs(gain - rbm_lin(-12)) > 1e-6 || rbsm_busEnabled(rbm_root(), @"dialogue")) return FAILED;
        NSString *library = host.URL.path, *moved = [library stringByAppendingString:@".moved"];
        NSFileManager *fm = NSFileManager.defaultManager;
        if (![fm moveItemAtPath:library toPath:moved error:nil]) return FAILED;
        [host.undoManager undo];
        if (dialogue().gain != gain || ![fm moveItemAtPath:moved toPath:library error:nil]) return FAILED;
        [gStore removeAllObjects]; [gStartRec removeAllObjects];
        return dialogue().gain == gain && !rbsm_busEnabled(rbm_root(), @"dialogue");
    });
    test("reopening a same-path library reloads a newer hidden mix before editing or Show", ^BOOL{
        FixtureProject *old = project(YES); doHideUser();
        FixtureStack *prior = dialogue();
        NSMutableDictionary *changed = [file() mutableCopy], *b = [changed[@"busses"] mutableCopy];
        NSMutableDictionary *entry = [b[@"dialogue"] mutableCopy]; entry[@"enabled"] = @NO;
        b[@"dialogue"] = entry; changed[@"busses"] = b;
        if (![changed writeToFile:storeFile() atomically:YES]) return FAILED;
        FixtureProject *reopened = project(NO); reopened.URL = old.URL;
        if (dialogue() == prior || !rbx_setMuted(kMasterUID, YES) || [file()[@"busses"][@"dialogue"][@"enabled"] boolValue]) return FAILED;
        doShowUser();
        return countMixes() == 3 && !clipOn(rbm_clipFor(rbm_root(), @"dialogue")) && !clipOn(rbm_clipFor(rbm_root(), kMasterUID));
    });
    test("an external save during a grouped edit wins over the old stack and stale view writes", ^BOOL{
        project(YES); doHideUser();
        NSMutableDictionary *stale = rb_storeForUpdate(storeFile(), nil);
        stale[@"ui"] = @{@"hideClips":@YES};
        rbm_begin(@"Level");
        NSString *edit = [RBBusModel setLevelDB:-12 forRole:kMasterUID];
        NSMutableDictionary *newer = [file() mutableCopy], *b = [newer[@"busses"] mutableCopy];
        NSMutableDictionary *entry = [b[@"dialogue"] mutableCopy]; entry[@"enabled"] = @NO;
        b[@"dialogue"] = entry; newer[@"busses"] = b;
        BOOL wrote = [newer writeToFile:storeFile() atomically:YES];
        NSString *result = rbm_end();
        return wrote && [edit isEqual:@"edit pending"] && [result hasPrefix:@"ERR"] && !rb_saveUpdate(storeFile(), stale) &&
            [newer isEqual:file()] && !rbsm_busEnabled(rbm_root(), @"dialogue") &&
            stackVolume(rbm_stack(rbm_root(), kMasterUID, NO, NULL)) == 0.8;
    });
    test("a delayed fader mutation cannot enter a different project", ^BOOL{
        project(YES); rbm_begin(@"Level"); project(YES);
        __block BOOL wrote = NO;
        @try { rbm_mutate(kMasterUID, @"Level", @"level", ^NSString *(id stack) {
            wrote = YES; return @"cancel";
        }); } @finally { rbm_end(); }
        return !wrote && !host.undoManager.canUndo && intact(0.5);
    });
    test("effect edit snapshots cannot commit against another project", ^BOOL{
        project(YES); rbf_snapIfNone(@"dialogue");
        if (!gFxSnap[@"dialogue"]) return FAILED;
        project(YES); dialogue().gain = 0.7;
        long before = gFxCommits; rbf_commit(@"dialogue");
        return gFxCommits == before && !gFxSnap[@"dialogue"] && !host.undoManager.canUndo && dialogue().gain == 0.7;
    });
    test("undo and redo restore the edited level on the originating project", ^BOOL{
        project(YES);
        NSUndoManager *um = host.undoManager;
        um.groupsByEvent = NO;
        NSData *d = archive(dialogue()); dialogue().gain = 0.6;
        rbm_commit(@{@"dialogue": d}, @"Level", @"level");
        [um undo]; if (dialogue().gain != 0.5) return FAILED;
        [um redo]; return dialogue().gain == 0.6;
    });
    test("a stale undo callback never changes another project's stack", ^BOOL{
        FixtureProject *a = project(YES);
        NSUndoManager *um = a.undoManager;
        um.groupsByEvent = NO;
        NSData *d = archive(dialogue()); dialogue().gain = 0.6;
        rbm_commit(@{@"dialogue": d}, @"Level", @"level");
        project(YES); dialogue().gain = 0.9;
        [um undo];
        return dialogue().gain == 0.9 && !host.undoManager.canUndo && !dialogue().dirty;
    });
}
