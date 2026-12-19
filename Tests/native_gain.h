// Included by native_bridge.m. Separate the host's sampled value from its
// stored curve, including a key walker that returns an equivalent timebase.
@interface GainRole : NSObject
@property (copy) NSString *displayName;
@end
@implementation GainRole @end
@interface FFLibraryDocument : NSObject @end
@implementation FFLibraryDocument
+ (NSArray *)copyActiveLibraries { return @[self]; }
+ (id)findRoleWithUID:(NSString *)uid {
    GainRole *role = [GainRole new];
    role.displayName = [uid componentsSeparatedByString:@"."].firstObject;
    return role;
}
@end

@interface GainTimeline : TestTimeline
@property NSUInteger begins, ends, saves;
@property BOOL rejectCommit, noProject;
@property (copy) NSSet *soloedObjects, *muted;
@end
@implementation GainTimeline
- (id)sequence { return self.noProject ? nil : self; }
// Keep master-destination discovery away from NSApplication.
- (id)context { return self; }
- (id)audioDest { return self; }
- (void)actionBegin:(NSString *)name { CHECK(self.begins == self.ends); self.begins++; }
- (BOOL)actionEnd:(NSString *)name save:(BOOL)save error:(NSError **)error {
    self.ends++;
    CHECK(self.ends == self.begins);
    if (save) self.saves++;
    return !save || !self.rejectCommit;
}
- (void)setRoleUIDsForDisabledAudio:(NSSet *)audio video:(NSSet *)video { self.muted = audio; }
- (NSSet *)roleUIDsForDisabledAVRolesOfType:(int)type { return type == 0 ? self.muted : nil; }
@end

@interface GainClip : TestClip
@property (strong) NSNumber *sample;
@property BOOL brokenWalk;
@property NSInteger keyEpoch;
@property (copy) NSString *audioRoleIdentifier;
@property (strong) GainClip *audio;
@property NSUInteger begins, ends, saves, removals;
@property BOOL rejectAction, rejectCommit, rejectRestore, rejectRemoval, missingState, replaceStackOnBegin;
@property (copy) NSString *interpolation;
@property (copy) NSString *timedFault;
@property NSUInteger timedWrites;
@property BOOL failNextSample;
@property NSUInteger failingEnds;
@end
@implementation GainClip
- (id)audioEffectsForIdentifier:(unsigned long long)identifier { return self.audio; }
- (void)actionBegin:(NSString *)name animationHint:(id)hint deferUpdates:(BOOL)defer {
    if (self.rejectAction) [NSException raise:@"fixture" format:@"action rejected"];
    CHECK(self.begins == self.ends);
    self.begins++;
    if (self.replaceStackOnBegin) self.audio = [GainClip new];
}
- (BOOL)actionEnd:(NSString *)name save:(BOOL)save error:(NSError **)error {
    self.ends++;
    CHECK(self.begins == self.ends);
    if (save) self.saves++;
    return !save || !self.rejectCommit;
}
- (id)channelState {
    if (self.missingState) return nil;
    return @{@"points": [self.points copy], @"gain": @(self.gain), @"shape": self.interpolation ?: @""};
}
- (void)configureWithChannelState:(NSDictionary *)state {
    if (self.rejectRestore) return;
    [self.points addEntriesFromDictionary:state[@"points"]];
    self.gain = [state[@"gain"] doubleValue];
    self.interpolation = state[@"shape"];
}
- (void)removeAllKeyframes:(BOOL)remove {
    self.removals++;
    if (self.rejectRemoval) return;
    self.interpolation = nil;
    [super removeAllKeyframes:remove];
}
- (double)curveDoubleValueAtTime:(SpliceKit_CMTime)time {
    if (time.timescale && self.failNextSample) {
        self.failNextSample = NO;
        [NSException raise:@"fixture" format:@"late read failure"];
    }
    if (time.timescale && self.sample) return self.sample.doubleValue;
    return [super curveDoubleValueAtTime:time];
}
- (void)setCurveDoubleValue:(double)gain atTime:(SpliceKit_CMTime)time options:(unsigned int)options {
    if (options) self.timedWrites++;
    NSNumber *earliest = [self.points.allKeys sortedArrayUsingSelector:@selector(compare:)].firstObject;
    [super setCurveDoubleValue:gain atTime:time options:options];
    if (!options) return;
    if ([self.timedFault isEqual:@"drop"] && earliest) [self.points removeObjectForKey:earliest];
    if ([self.timedFault isEqual:@"change"] && earliest) self.points[earliest] = @0.625;
    if ([self.timedFault isEqual:@"extra"]) self.points[@11] = @0.5;
    if ([self.timedFault isEqual:@"throw"]) [NSException raise:@"fixture" format:@"late setter failure"];
    if ([self.timedFault isEqual:@"read"]) self.failNextSample = YES;
}
- (BOOL)removeKeyframeAtTime:(CMTime)time {
    if (self.rejectRemoval) return NO;
    [self.points removeObjectForKey:@(CMTimeGetSeconds(time))];
    return YES;
}
- (void)operationEnd {
    [super operationEnd];
    if (self.failingEnds) {
        self.failingEnds--;
        [NSException raise:@"fixture" format:@"operation close refused"];
    }
}
- (BOOL)getKeyframeAfterTime:(CMTime)after time:(CMTime *)time curveDoubleValue:(double *)value {
    for (NSNumber *seconds in [self.points.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        CMTime key = CMTimeMakeWithEpoch(2 * seconds.longLongValue, 2, self.keyEpoch);
        if (self.brokenWalk || CMTimeCompare(key, after) > 0) {
            *time = key;
            *value = [self.points[seconds] doubleValue];
            return YES;
        }
    }
    return NO;
}
- (BOOL)getFirstKeyframeTime:(CMTime *)time curveDoubleValue:(double *)value {
    return [self getKeyframeAfterTime:kCMTimeNegativeInfinity time:time curveDoubleValue:value];
}
@end

static void checkGainKeys(GainClip *clip, NSDictionary *point) {
    CHECK(!SpliceKit_gainEquals(0, 0.0000001) && !SpliceKit_gainEquals(0.0000001, 0));
    NSMutableDictionary *request = [point mutableCopy];
    [clip.points removeAllObjects];
    clip.ignoreWrite = YES;
    for (NSNumber *gain in @[@0, @1]) {
        clip.sample = gain;
        request[@"value"] = gain;
        CHECK(SpliceKit_handleInspectorSet(request)[@"error"] && !clip.points.count);
    }
    clip.points[@6] = @0.5;
    clip.points[@8] = @1.5;
    CHECK(SpliceKit_handleInspectorSet(request)[@"error"]); // interpolation equals unity
    clip.points[@7] = @0.75;
    CHECK(SpliceKit_handleInspectorSet(request)[@"error"]); // wrong stored value, matching sample
    clip.points[@7] = @1;
    clip.keyEpoch = 1;
    CHECK(SpliceKit_handleInspectorSet(request)[@"error"]);
    clip.keyEpoch = 0;
    clip.brokenWalk = YES;
    CHECK(SpliceKit_handleInspectorSet(request)[@"error"]);
    clip.brokenWalk = NO;
    CHECK([SpliceKit_handleInspectorSet(request)[@"keyframeVerified"] isEqual:@YES]); // idempotent
    clip.refuseWrite = YES;
    CHECK(SpliceKit_handleInspectorSet(request)[@"error"]); // explicit failure even with a matching key
    clip.refuseWrite = clip.ignoreWrite = NO;
    clip.sample = nil;
    CHECK([SpliceKit_handleInspectorSet(point)[@"keyframeVerified"] isEqual:@YES]);
    CHECK([clip.points isEqual:@{@6:@0.5, @7:@0.25, @8:@1.5}] && !clip.operationDepth);
    TestClip *unsupported = [TestClip new];
    unsupported.start = clip.start;
    unsupported.points = [NSMutableDictionary dictionary];
    timeline.clips = @[unsupported];
    timeline.selectedItems = @[unsupported];
    [request removeObjectForKey:@"clipHandle"];
    CHECK(SpliceKit_handleInspectorSet(request)[@"error"] && !unsupported.points.count);
    puts("PASS confirmed stored keys, same-value anchors, interpolation, timebase, epochs and refusal");
}

static GainClip *gainClip(NSString *role) {
    GainClip *clip = [GainClip new];
    clip.audioRoleIdentifier = role;
    clip.points = [@{@5:@1, @7:@0.5} mutableCopy];
    clip.gain = 0.75;
    clip.interpolation = @"ease";
    return clip;
}

static GainTimeline *gainProject(NSArray *clips) {
    GainTimeline *project = [GainTimeline new];
    project.clips = clips;
    project.playhead = (SpliceKit_CMTime){1, 1, 1, 0};
    timeline = project;
    return project;
}

static NSMutableDictionary *gainGesture(NSDictionary *snapshot) {
    NSDictionary *strip = snapshot[@"faders"][0];
    return [@{@"effectStackHandle": strip[@"audioEffectStackHandle"] ?: strip[@"effectStackHandle"],
              @"handle": strip[@"volumeChannelHandle"], @"clipHandle": strip[@"clipHandle"],
              @"sessionID": snapshot[@"sessionID"], @"sequenceHandle": snapshot[@"sequenceHandle"],
              @"role": strip[@"role"], @"roleUIDs": strip[@"roleUIDs"], @"index": strip[@"index"],
              @"gestureID": NSUUID.UUID.UUIDString, @"volumeLinear": @0.125} mutableCopy];
}

static void checkGainPreservation(void) {
    GainClip *clip = gainClip(@"Music");
    GainTimeline *project = gainProject(@[clip]);
    project.selectedItems = @[clip];
    NSDictionary *original = clip.channelState;
    NSDictionary *params = @{@"property":@"volume", @"value":@0.125, @"atPlayhead":@YES,
                             @"clipHandle":SpliceKit_storeHandle(clip)};
    NSDictionary *request = @{@"method":@"inspector.set", @"params":params};
    for (NSString *fault in @[@"drop", @"change", @"extra", @"throw", @"read"]) {
        clip.timedFault = fault;
        NSDictionary *failure = SpliceKit_handleRequest(request)[@"error"][@"data"];
        CHECK(failure[@"partial"] == (__bridge id)kCFBooleanFalse && [failure[@"status"] isEqual:@"error"]);
        CHECK([failure[@"clipHandle"] isEqual:params[@"clipHandle"]] && !failure[@"keyframeVerified"]);
        CHECK([original isEqual:clip.channelState] && !clip.staticWrites && !clip.operationDepth);
    }
    CHECK(clip.timedWrites == 5);
    clip.missingState = YES;
    CHECK(SpliceKit_handleInspectorSet(params)[@"error"] && clip.timedWrites == 5);
    clip.missingState = NO;
    clip.timedFault = nil;
    for (NSNumber *failures in @[@1, @2]) {
        clip.failingEnds = failures.unsignedIntegerValue;
        NSDictionary *failure = SpliceKit_handleRequest(request)[@"error"][@"data"];
        CHECK(failure[@"partial"] == (failures.integerValue == 2 ? (__bridge id)kCFBooleanTrue : (__bridge id)kCFBooleanFalse));
        CHECK(!failure[@"volumeCurveVerified"] && [clip.channelState isEqual:original]);
        CHECK(!clip.staticWrites && !clip.failingEnds && !clip.operationDepth);
    }
    puts("PASS failed close rolls back, a second failed close leaves recovery unconfirmed");
    CHECK([SpliceKit_handleInspectorSet(params)[@"keyframeVerified"] boolValue]);
    CHECK([clip.points isEqual:@{@5:@1, @6:@0.125, @7:@0.5}]);
    project.playhead = (SpliceKit_CMTime){2, 1, 1, 0};
    CHECK(SpliceKit_handleInspectorSet(params)[@"volumeCurveVerified"] == (__bridge id)kCFBooleanTrue);
    CHECK([clip.points isEqual:@{@5:@1, @6:@0.125, @7:@0.125}]);
    puts("PASS timed insert and update preserve neighbors and recover lost, changed, extra and late-failure keys");

    clip.timedFault = @"drop";
    clip.rejectRestore = YES;
    NSDictionary *partial = SpliceKit_handleRequest(request)[@"error"][@"data"];
    CHECK(partial[@"partial"] == (__bridge id)kCFBooleanTrue && [partial[@"status"] isEqual:@"partial"]);
    CHECK([partial[@"localTime"][@"seconds"] isEqual:@7] && !partial[@"keyframeVerified"]);
    CHECK([clip.points isEqual:@{@6:@0.125, @7:@0.125}] && !clip.staticWrites && !clip.operationDepth);
    puts("PASS a failed timed recovery reports the affected clip and time without a constant setter");

    clip = gainClip(@"Music");
    project = gainProject(@[clip]);
    original = clip.channelState;
    NSMutableDictionary *drag = gainGesture(SpliceKit_handleMixerGetState(@{}));
    CHECK([SpliceKit_handleMixerVolumeBegin(drag)[@"ok"] boolValue]);
    CHECK([SpliceKit_mixerRecordGain(drag)[@"keyframeVerified"] boolValue]);
    CHECK([clip.points isEqual:@{@6:@0.125}]);
    clip.timedFault = @"drop";
    project.playhead = (SpliceKit_CMTime){2, 1, 1, 0};
    NSDictionary *failure = SpliceKit_mixerRecordGain(drag);
    CHECK(failure[@"error"] && ![failure[@"partial"] boolValue] && !sMixerGesture);
    CHECK([original isEqual:clip.channelState] && clip.begins == clip.ends && !clip.operationDepth);
    puts("PASS loss of a preceding armed sample rolls the full pass back to its original automation");
}

static void checkMixerGain(void) {
    GainClip *a = gainClip(@"Dialogue"), *b = gainClip(@"Music");
    GainTimeline *project = gainProject(@[a, b]);
    NSArray *strips = SpliceKit_handleMixerGetState(@{})[@"faders"];
    CHECK(strips.count == 2);
    NSDictionary *first = @{@"handle":strips[0][@"volumeChannelHandle"], @"volumeDB":@0};
    NSDictionary *second = @{@"handle":strips[1][@"volumeChannelHandle"], @"volumeLinear":@0.25};
    NSDictionary *batch = @{@"volumes":@[first, second]};
    NSDictionary *beforeA = a.channelState, *beforeB = b.channelState;
    for (id bad in @[@{@"handle":@"obj_stale", @"volumeLinear":@0.25}, first, NSNull.null]) {
        NSDictionary *result = SpliceKit_handleMixerSetAllVolumes(@{@"volumes":@[first, bad]});
        CHECK(result[@"error"] && ![result[@"ok"] boolValue] && [result[@"failedIndex"] isEqual:@1]);
    }
    b.missingState = YES;
    CHECK(SpliceKit_handleMixerSetAllVolumes(batch)[@"error"]);
    b.missingState = NO;
    CHECK(!a.removals && !a.staticWrites && !project.begins && [a.channelState isEqual:beforeA]);
    puts("PASS static batch resolves stale, duplicate and unsupported targets before touching a keyed channel");

    a.replaceStackOnBegin = YES;
    CHECK(SpliceKit_handleMixerSetVolume(first)[@"error"]);
    CHECK(a.audio && !a.audio.staticWrites && !a.staticWrites && !a.removals && a.begins == a.ends);
    a.audio = nil;
    a.replaceStackOnBegin = NO;
    for (NSString *fault in @[@"refuseRead", @"refuseBegin", @"refuseWrite", @"ignoreWrite",
                              @"rejectAction", @"rejectRemoval", @"rejectCommit", @"brokenWalk"]) {
        [a setValue:@YES forKey:fault];
        NSDictionary *failed = SpliceKit_handleMixerSetVolume(first);
        CHECK(failed[@"error"] && ![failed[@"ok"] boolValue] && ![failed[@"partial"] boolValue]);
        [a setValue:@NO forKey:fault];
        CHECK(!a.operationDepth && a.begins == a.ends && [a.channelState isEqual:beforeA]);
    }
    puts("PASS refused, throwing and ignored static writes restore keys and interpolation with balanced undo");

    b.refuseWrite = YES;
    NSDictionary *failed = SpliceKit_handleMixerSetAllVolumes(batch);
    CHECK(failed[@"error"] && [failed[@"failedIndex"] isEqual:@1] && ![failed[@"partial"] boolValue]);
    CHECK([failed[@"results"][0][@"status"] isEqual:@"restored"] && [failed[@"completedIndices"] count] == 0);
    CHECK([a.channelState isEqual:beforeA] && [b.channelState isEqual:beforeB]);
    CHECK(project.begins == 1 && project.ends == 1 && !project.saves);
    b.refuseWrite = NO;
    project.rejectCommit = YES;
    CHECK(SpliceKit_handleMixerSetAllVolumes(batch)[@"error"]);
    CHECK([a.channelState isEqual:beforeA] && [b.channelState isEqual:beforeB]);
    project.rejectCommit = NO;
    NSDictionary *ok = SpliceKit_handleMixerSetAllVolumes(batch);
    CHECK([ok[@"ok"] boolValue] && [ok[@"completedIndices"] isEqual:@[@0,@1]] && [ok[@"results"] count] == 2);
    CHECK(!a.points.count && !b.points.count && a.gain == 1 && b.gain == 0.25);
    CHECK(project.begins == 3 && project.ends == 3 && project.saves == 2);
    [a configureWithChannelState:beforeA];
    [b configureWithChannelState:beforeB];
    b.ignoreWrite = b.rejectRestore = YES;
    NSDictionary *partial = SpliceKit_handleMixerSetAllVolumes(batch);
    CHECK([partial[@"partial"] boolValue] && [partial[@"status"] isEqual:@"partial"] && partial[@"error"]);
    CHECK([partial[@"results"][1][@"status"] isEqual:@"unconfirmed"] && [a.channelState isEqual:beforeA]);
    CHECK(!a.operationDepth && !b.operationDepth && project.begins == project.ends);
    puts("PASS one batch undo, rollback on failed save or late refusal and explicit incomplete recovery");
}

static void checkMixerSessions(void) {
    GainClip *clip = gainClip(@"Music.A");
    GainClip *audio = gainClip(@"Music.A");
    clip.audio = audio;
    GainTimeline *project = gainProject(@[clip]);
    SKMixerSession *a = [SKMixerSession new], *b = [SKMixerSession new];
    audio.refuseRead = YES;
    NSDictionary *unavailable = SpliceKit_mixerGetState(a, @{})[@"faders"][0];
    CHECK([unavailable[@"volumeAvailable"] isEqual:@NO] && !unavailable[@"volumeChannelHandle"]);
    CHECK(!unavailable[@"volumeLinear"] && !clip.staticWrites && !audio.staticWrites);
    project.selectedItems = @[clip];
    NSDictionary *read = SpliceKit_handleInspectorGet(@{@"property":@"audio"})[@"properties"][@"audio"];
    CHECK(read[@"error"] && !read[@"volume"] && !read[@"volumeHandle"]);
    audio.refuseRead = NO;
    NSDictionary *state = SpliceKit_mixerGetState(a, @{});
    NSMutableDictionary *drag = gainGesture(state);
    NSDictionary *legacy = @{@"effectStackHandle":state[@"faders"][0][@"effectStackHandle"]};
    NSDictionary *write = @{@"handle":drag[@"handle"], @"volumeDB":@0};
    CHECK(SpliceKit_mixerSetGain(b, write, NO, NO)[@"error"]);
    NSDictionary *foreign = SpliceKit_mixerGetState(b, @{});
    CHECK(![foreign[@"sessionID"] isEqual:state[@"sessionID"]]);
    CHECK(SpliceKit_mixerVolumeGesture(b, drag, YES)[@"error"]);
    CHECK([SpliceKit_mixerVolumeGesture(a, legacy, YES)[@"ok"] boolValue]);
    CHECK(audio.begins == 1 && !clip.begins);
    CHECK(SpliceKit_mixerSetGain(a, @{@"volumes":@[write]}, YES, NO)[@"error"] && sMixerGesture);
    CHECK(SpliceKit_mixerVolumeGesture(a, legacy, YES)[@"error"]);
    CHECK(SpliceKit_mixerVolumeGesture(b, legacy, NO)[@"error"]);
    CHECK(SpliceKit_mixerSetGain(b, write, NO, NO)[@"error"]);
    CHECK([SpliceKit_mixerSetGain(a, write, NO, NO)[@"ok"] boolValue]);
    CHECK([SpliceKit_mixerVolumeGesture(a, legacy, NO)[@"ok"] boolValue]);
    CHECK(audio.begins == audio.ends && audio.saves == 1 && clip.points.count == 2);
    CHECK(SpliceKit_mixerVolumeGesture(a, legacy, NO)[@"error"]);

    CHECK([SpliceKit_mixerVolumeGesture(a, drag, YES)[@"ok"] boolValue]);
    CHECK(SpliceKit_mixerSetGain(a, write, NO, NO)[@"error"]); // missing gesture ID
    CHECK([SpliceKit_mixerSetGain(a, drag, NO, NO)[@"ok"] boolValue]);
    SpliceKit_closeMixerSession(a); // dropped End after a successful sample
    CHECK(!sMixerGesture && audio.ends == 2 && audio.saves == 2 && audio.gain == 0.125);
    CHECK(SpliceKit_mixerSetGain(a, drag, NO, NO)[@"error"]);
    CHECK(SpliceKit_mixerVolumeGesture(b, drag, NO)[@"error"]);
    CHECK(SpliceKit_mixerSetGain(b, drag, NO, NO)[@"error"]);
    puts("PASS connection ownership, preferred audio undo, dropped End and stale callbacks");

    drag = gainGesture(foreign);
    CHECK([SpliceKit_mixerVolumeGesture(b, drag, YES)[@"ok"] boolValue]);
    GainClip *replacement = gainClip(@"Dialogue");
    GainTimeline *other = gainProject(@[replacement]);
    CHECK(SpliceKit_mixerSetGain(b, drag, NO, NO)[@"error"] && !sMixerGesture);
    CHECK(SpliceKit_mixerSetSolo(b, @{@"index":@0})[@"error"]);
    CHECK(SpliceKit_mixerSetMute(b, drag)[@"error"]);
    CHECK(!other.muted && !other.soloedObjects && !replacement.staticWrites && audio.gain == 0.125);
    NSDictionary *newState = SpliceKit_mixerGetState(b, @{});
    CHECK(SpliceKit_mixerSetSolo(b, drag)[@"error"] && !other.soloedObjects);
    CHECK(SpliceKit_mixerSetMute(b, drag)[@"error"] && !other.muted);
    NSDictionary *fresh = gainGesture(newState);
    CHECK([SpliceKit_mixerSetSolo(b, fresh)[@"ok"] boolValue] && [other.soloedObjects containsObject:replacement]);
    CHECK([SpliceKit_mixerSetMute(b, fresh)[@"ok"] boolValue] && [other.muted containsObject:@"Dialogue"]);
    replacement.audioRoleIdentifier = @"Dialogue.2"; // same display name and slot, different role UID
    CHECK(SpliceKit_mixerSetMute(b, fresh)[@"error"] && SpliceKit_mixerSetSolo(b, fresh)[@"error"]);
    timeline = project;
    drag = gainGesture(SpliceKit_mixerGetState(b, @{}));
    CHECK([SpliceKit_mixerVolumeGesture(b, drag, YES)[@"ok"] boolValue]);
    project.noProject = YES;
    CHECK(SpliceKit_mixerGetState(b, @{})[@"error"] && !sMixerGesture);
    project.noProject = NO;
    CHECK(SpliceKit_mixerSetGain(b, write, NO, NO)[@"error"]);
    drag = gainGesture(SpliceKit_mixerGetState(b, @{}));
    CHECK([SpliceKit_mixerVolumeGesture(b, drag, YES)[@"ok"] boolValue]);
    SpliceKit_releaseHandle(drag[@"effectStackHandle"]);
    CHECK(SpliceKit_mixerVolumeGesture(b, drag, NO)[@"error"] && !sMixerGesture);
    CHECK(audio.ends == audio.begins);
    SpliceKit_closeMixerSession(b);
    SKMixerSession *dropped = [SKMixerSession new];
    drag = gainGesture(SpliceKit_mixerGetState(dropped, @{}));
    CHECK([SpliceKit_mixerVolumeGesture(dropped, drag, YES)[@"ok"] boolValue]);
    audio.gain = 0.6; // unrelated editor change after a dropped Begin reply
    SpliceKit_closeMixerSession(dropped);
    CHECK(!sMixerGesture && audio.gain == 0.6 && audio.ends == audio.begins);
    SKMixerSession *idle = [SKMixerSession new];
    drag = gainGesture(SpliceKit_mixerGetState(idle, @{}));
    CHECK([SpliceKit_mixerVolumeGesture(idle, drag, YES)[@"ok"] boolValue]);
    CHECK([SpliceKit_mixerSetGain(idle, drag, NO, NO)[@"ok"] boolValue]);
    CHECK(!SpliceKit_expireMixerGestureIfIdle(sMixerGesture, sMixerGesture.lastActivity + 1));
    CHECK(SpliceKit_expireMixerGestureIfIdle(sMixerGesture, sMixerGesture.lastActivity + 31));
    CHECK(!sMixerGesture && audio.gain == 0.125 && audio.ends == audio.begins);
    CHECK(SpliceKit_mixerSetGain(idle, drag, NO, NO)[@"error"]);
    CHECK(SpliceKit_mixerVolumeGesture(idle, drag, NO)[@"error"]);
    drag = gainGesture(SpliceKit_mixerGetState(idle, @{}));
    CHECK([SpliceKit_mixerVolumeGesture(idle, drag, YES)[@"ok"] boolValue]);
    CHECK([SpliceKit_mixerSetGain(idle, drag, NO, NO)[@"ok"] boolValue]);
    audio.gain = 0.6;
    CHECK([SpliceKit_mixerSetGain(idle, drag, NO, NO)[@"partial"] boolValue]);
    CHECK(!sMixerGesture && audio.gain == 0.6 && audio.ends == audio.begins);
    SpliceKit_closeMixerSession(idle);
    puts("PASS lost End expires on a live connection and a later editor change survives a stale drag");
    project.selectedItems = @[clip];
    audio.ignoreWrite = YES;
    NSDictionary *constant = @{@"property":@"volume", @"value":@1};
    CHECK(SpliceKit_handleInspectorSet(constant)[@"error"] && audio.gain == 0.6);
    audio.ignoreWrite = NO;
    CHECK([SpliceKit_handleInspectorSet(constant)[@"status"] isEqual:@"ok"] && audio.gain == 1);
    CHECK([SpliceKit_handleInspectorGet(@{@"property":@"audio"})[@"properties"][@"audio"][@"volume"] isEqual:@1]);
    project.clips = @[];
    CHECK(SpliceKit_handleInspectorSet(constant)[@"error"]);
    CHECK(SpliceKit_handleInspectorSet(@{@"property":@"volume", @"value":@1, @"atPlayhead":@YES})[@"error"]);
    puts("PASS changed role, deleted handle, closed timeline and project switch invalidate gestures");
}

static void checkPanelGain(void) {
    GainClip *clip = gainClip(@"Music");
    gainProject(@[clip]);
    NSDictionary *original = clip.channelState;
    for (NSNumber *timed in @[@NO, @YES]) {
        for (NSString *fault in @[@"refuseWrite", @"ignoreWrite", @"rejectRemoval", @"refuseBegin"]) {
            NSDictionary *drag = gainGesture(SpliceKit_handleMixerGetState(@{}));
            CHECK([SpliceKit_handleMixerVolumeBegin(drag)[@"ok"] boolValue]);
            [clip setValue:@YES forKey:fault];
            NSDictionary *failed = timed.boolValue ? SpliceKit_mixerRecordGain(drag) : SpliceKit_handleMixerSetVolume(drag);
            CHECK(failed[@"error"] && ![failed[@"partial"] boolValue] && !sMixerGesture);
            [clip setValue:@NO forKey:fault];
            CHECK([clip.channelState isEqual:original] && !clip.operationDepth && clip.begins == clip.ends);
            CHECK(SpliceKit_mixerRecordGain(drag)[@"error"] && SpliceKit_handleMixerSetVolume(drag)[@"error"]);
        }
    }
    NSMutableDictionary *drag = gainGesture(SpliceKit_handleMixerGetState(@{}));
    CHECK([SpliceKit_handleMixerVolumeBegin(drag)[@"ok"] boolValue]);
    clip.invalidTime = YES;
    CHECK(SpliceKit_mixerRecordGain(drag)[@"error"] && !sMixerGesture);
    CHECK([clip.channelState isEqual:original] && clip.begins == clip.ends);
    clip.invalidTime = NO;
    drag = gainGesture(SpliceKit_handleMixerGetState(@{}));
    CHECK([SpliceKit_handleMixerVolumeBegin(drag)[@"ok"] boolValue]);
    CHECK([SpliceKit_mixerRecordGain(drag)[@"keyframeVerified"] boolValue]);
    CHECK([clip.points isEqual:@{@6:@0.125}]);
    timeline.playhead = (SpliceKit_CMTime){2, 1, 1, 0};
    clip.refuseWrite = YES;
    CHECK(SpliceKit_mixerRecordGain(drag)[@"error"] && !sMixerGesture);
    CHECK([clip.channelState isEqual:original] && clip.begins == clip.ends);
    clip.refuseWrite = NO;
    timeline.playhead = (SpliceKit_CMTime){1, 1, 1, 0};
    drag = gainGesture(SpliceKit_handleMixerGetState(@{}));
    CHECK([SpliceKit_handleMixerVolumeBegin(drag)[@"ok"] boolValue]);
    CHECK([SpliceKit_mixerRecordGain(drag)[@"keyframeVerified"] boolValue]);
    timeline.playhead = (SpliceKit_CMTime){2, 1, 1, 0};
    drag[@"volumeLinear"] = @0.5;
    CHECK([SpliceKit_mixerRecordGain(drag)[@"keyframeVerified"] boolValue]);
    CHECK([SpliceKit_handleMixerVolumeEnd(drag)[@"ok"] boolValue]);
    CHECK([clip.points isEqual:@{@6:@0.125,@7:@0.5}] && clip.begins == clip.ends);
    drag = gainGesture(SpliceKit_handleMixerGetState(@{}));
    CHECK([SpliceKit_handleMixerVolumeBegin(drag)[@"ok"] boolValue]);
    CHECK([SpliceKit_handleMixerSetVolume(drag)[@"ok"] boolValue]);
    CHECK([SpliceKit_handleMixerVolumeEnd(drag)[@"ok"] boolValue]);
    CHECK(!clip.points.count && clip.gain == 0.125 && clip.begins == clip.ends && !clip.operationDepth);
    puts("PASS panel static and first armed write preserve automation on refusal, successful pass retains later points");
}
