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
@property (strong) id replacementRoot;
@property (copy) NSSet *soloedObjects, *muted;
@property (copy) dispatch_block_t duringActionEnd;
@end
@implementation GainTimeline
- (id)sequence { return self.noProject ? nil : self; }
- (id)primaryObject { return self.replacementRoot ?: self; }
// Keep master-destination discovery away from NSApplication.
- (id)context { return self; }
- (id)audioDest { return self; }
- (void)actionBegin:(NSString *)name { CHECK(self.begins == self.ends); self.begins++; }
- (BOOL)actionEnd:(NSString *)name save:(BOOL)save error:(NSError **)error {
    self.ends++;
    CHECK(self.ends == self.begins);
    if (save) self.saves++;
    if (self.duringActionEnd) self.duringActionEnd();
    return !save || !self.rejectCommit;
}
- (void)setRoleUIDsForDisabledAudio:(NSSet *)audio video:(NSSet *)video { self.muted = audio; }
- (NSSet *)roleUIDsForDisabledAVRolesOfType:(int)type { return type == 0 ? self.muted : nil; }
@end

@interface GainClip : TestClip
@property (strong) NSNumber *sample;
@property BOOL brokenWalk;
@property NSInteger keyEpoch;
@property CMTimeScale keyTimescale;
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
    for (NSNumber *ticks in [self.points.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        CMTime key = CMTimeMakeWithEpoch(2 * ticks.longLongValue, 2 * (self.keyTimescale ?: 1), self.keyEpoch);
        if (self.brokenWalk || CMTimeCompare(key, after) > 0) {
            *time = key;
            *value = [self.points[ticks] doubleValue];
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
              @"lane": strip[@"lane"], @"gestureID": NSUUID.UUID.UUIDString, @"volumeLinear": @0.125} mutableCopy];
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

// Use the same JSON-RPC request path as the Lua pair. A primary read
// captures the connected lane too, without making a selection.
@interface GainLaneClip : GainClip
@property long long anchoredLane;
@property (copy) id anchoredItems;
@property (copy) NSString *displayName;
@property NSInteger trim;
@property (copy) dispatch_block_t duringBegin;
@property (copy) dispatch_block_t duringActionBegin, duringActionEnd, duringSample;
@property (strong) id replacementLevel;
@property BOOL rejectEnd;
@end
@implementation GainLaneClip
- (SpliceKit_CMTime)trimmedOffset { return (SpliceKit_CMTime){self.trim, 1, 1, 0}; }
- (id)audioLevelChannel { return self.replacementLevel ?: self; }
- (void)actionBegin:(NSString *)name animationHint:(id)hint deferUpdates:(BOOL)defer {
    [super actionBegin:name animationHint:hint deferUpdates:defer];
    if (self.duringActionBegin) self.duringActionBegin();
}
- (BOOL)actionEnd:(NSString *)name save:(BOOL)save error:(NSError **)error {
    BOOL ended = [super actionEnd:name save:save error:error];
    if (self.duringActionEnd) self.duringActionEnd();
    return ended && !self.rejectEnd;
}
- (double)curveDoubleValueAtTime:(SpliceKit_CMTime)time {
    double value = [super curveDoubleValueAtTime:time];
    if (self.operationDepth && self.duringSample) self.duringSample();
    return value;
}
- (void)operationBegin {
    [super operationBegin];
    if (self.duringBegin) self.duringBegin();
}
@end

static GainLaneClip *gainLaneClip(NSInteger lane, NSInteger start) {
    GainLaneClip *clip = [GainLaneClip new];
    clip.audioRoleIdentifier = lane ? @"Music" : @"Dialogue";
    clip.displayName = clip.audioRoleIdentifier;
    clip.anchoredLane = lane;
    clip.start = start;
    clip.points = [@{@4:@1} mutableCopy];
    clip.gain = 1;
    clip.interpolation = @"ease";
    return clip;
}

// A count getter can sample the old count, run an editor callback and
// return the stale sample. Arm it at a particular recovery boundary.
@interface GainRecoveryClip : GainLaneClip
@property (copy) dispatch_block_t nextCount, nextEnd, afterRemoval, afterSetter, afterConfiguration;
@property NSUInteger configurations, setterCalls;
@end
@implementation GainRecoveryClip
- (NSInteger)keyframeCount {
    NSInteger sampled = [super keyframeCount];
    dispatch_block_t callback = self.nextCount;
    self.nextCount = nil;
    if (callback) callback();
    return sampled;
}
- (void)removeAllKeyframes:(BOOL)remove {
    [super removeAllKeyframes:remove];
    if (self.afterRemoval) self.afterRemoval();
}
- (void)setCurveDoubleValue:(double)gain atTime:(SpliceKit_CMTime)time options:(unsigned int)options {
    self.setterCalls++;
    [super setCurveDoubleValue:gain atTime:time options:options];
    if (self.afterSetter) self.afterSetter();
}
- (void)configureWithChannelState:(NSDictionary *)state {
    self.configurations++;
    [super configureWithChannelState:state];
    if (self.afterConfiguration) self.afterConfiguration();
}
- (void)operationEnd {
    [super operationEnd];
    dispatch_block_t callback = self.nextEnd;
    self.nextEnd = nil;
    if (callback) callback();
}
@end

static GainRecoveryClip *gainRecoveryClip(void) {
    GainRecoveryClip *clip = [GainRecoveryClip new];
    clip.gain = 1;
    clip.points = [@{@4:@1, @7:@0.25} mutableCopy];
    clip.interpolation = @"ease";
    return clip;
}

// Some flat channels expose just a count and a Boolean setter. A refused
// restore remains uncertain even if the sampled value happens to match.
@interface GainFlatLevel : NSObject
@property double gain;
@property NSUInteger writes;
@property BOOL refuseRestore;
@end
@implementation GainFlatLevel
- (NSInteger)keyframeCount { return 0; }
- (double)curveDoubleValueAtTime:(SpliceKit_CMTime)time { return self.gain; }
- (BOOL)setCurveDoubleValue:(double)value atTime:(SpliceKit_CMTime)time options:(unsigned int)options {
    CHECK(!options && !time.timescale && time.flags == 17);
    self.gain = value;
    self.writes++;
    return self.writes == 1 || !self.refuseRestore;
}
@end

static void checkGainRecoveryReply(NSDictionary *request, BOOL partial) {
    NSDictionary *reply = SpliceKit_handleRequest(request);
    NSDictionary *error = reply[@"error"];
    NSString *message = partial ? @"Constant gain failed and recovery is unconfirmed. Inspect the curve."
                                : @"Constant gain rejected. Original curve retained.";
    CHECK(!reply[@"result"] && [error[@"code"] isEqual:@(-32000)]);
    CHECK([error[@"message"] isEqual:message] && [error[@"data"][@"error"] isEqual:message]);
    CHECK(error[@"data"][@"partial"] == (partial ? (__bridge id)kCFBooleanTrue : (__bridge id)kCFBooleanFalse));
}

static void checkGainRecoveryCallback(NSDictionary *request, NSString *phase) {
    for (NSString *change in @[@"selection", @"stack", @"level", @"gain", @"key"]) {
        GainRecoveryClip *source = gainRecoveryClip(), *other = gainRecoveryClip();
        GainTimeline *project = gainProject(@[source, other]);
        project.selectedItems = @[source];
        NSDictionary *untouched = other.channelState;
        __weak GainTimeline *weakProject = project;
        __weak GainRecoveryClip *weakSource = source;
        __block NSDictionary *edited = nil;
        dispatch_block_t edit = ^{
            CHECK(!edited);
            if ([change isEqual:@"selection"]) weakProject.selectedItems = @[other];
            if ([change isEqual:@"stack"]) weakSource.audio = other;
            if ([change isEqual:@"level"]) weakSource.replacementLevel = other;
            if ([change isEqual:@"gain"]) weakSource.gain += 0.0000001;
            if ([change isEqual:@"key"]) weakSource.points[@7] = @0.875;
            edited = weakSource.channelState;
        };

        BOOL flat = [phase isEqual:@"flat count"];
        BOOL beforeRemoval = flat || [phase isEqual:@"initial count"];
        BOOL automatic = [phase isEqual:@"action rollback"];
        BOOL configured = [phase isEqual:@"configuration"] || [phase isEqual:@"close"] || [phase isEqual:@"final count"];
        if (flat) {
            [source.points removeAllObjects];
            source.rejectCommit = YES;
        }
        if (beforeRemoval) {
            source.duringBegin = ^{ if (weakSource.staticWrites) weakSource.nextCount = edit; };
        } else if ([phase isEqual:@"removal"]) {
            source.afterRemoval = edit;
        } else if ([phase isEqual:@"removal count"]) {
            source.afterRemoval = ^{ weakSource.nextCount = edit; };
        } else if ([phase isEqual:@"empty check"]) {
            source.afterRemoval = ^{ weakSource.nextCount = ^{ weakSource.nextCount = edit; }; };
        } else if (automatic) {
            source.duringActionEnd = ^{ weakSource.gain = 1; edit(); };
        } else if ([phase isEqual:@"configuration"]) {
            source.afterConfiguration = edit;
        } else if ([phase isEqual:@"close"]) {
            source.afterConfiguration = ^{ weakSource.nextEnd = edit; };
        } else if ([phase isEqual:@"final count"]) {
            source.afterConfiguration = ^{ weakSource.nextCount = edit; };
        }

        checkGainRecoveryReply(request, YES);
        CHECK(edited && [source.channelState isEqual:edited] && [other.channelState isEqual:untouched]);
        CHECK(source.begins == 1 && source.ends == 1 && !source.operationDepth && source.staticWrites == 1);
        CHECK(source.removals == (beforeRemoval || automatic ? 0 : 1));
        CHECK(source.configurations == (configured ? 1 : 0) && !source.timedWrites);
        CHECK(!other.begins && !other.removals && !other.configurations && !other.staticWrites && !other.timedWrites);
        CHECK(project.selectedItems.firstObject == ([change isEqual:@"selection"] ? other : source));
    }
}

static void checkConstantGainRecovery(NSDictionary *request) {
    for (NSString *phase in @[@"initial count", @"flat count", @"removal", @"removal count", @"empty check"])
        checkGainRecoveryCallback(request, phase);
    puts("PASS constant recovery stops before the next mutation on removal or count callback edits");
    for (NSString *phase in @[@"action rollback", @"configuration", @"close", @"final count"])
        checkGainRecoveryCallback(request, phase);

    // Reselecting an owner at actionEnd cannot revive a lost authorization.
    GainRecoveryClip *old = gainRecoveryClip(), *other = gainRecoveryClip();
    GainTimeline *timelineWithSwap = gainProject(@[old, other]);
    timelineWithSwap.selectedItems = @[old];
    __weak GainTimeline *weakProject = timelineWithSwap;
    __weak GainRecoveryClip *weakOld = old;
    old.nextEnd = ^{ weakProject.selectedItems = @[other]; };
    old.duringActionEnd = ^{ weakProject.selectedItems = @[weakOld]; };
    checkGainRecoveryReply(request, YES);
    CHECK(timelineWithSwap.selectedItems.firstObject == old && old.begins == old.ends && !old.operationDepth);
    CHECK(old.staticWrites == 1 && !old.removals && !old.configurations && old.gain == 0.5);
    CHECK(!other.staticWrites && !other.removals && !other.configurations);
    puts("PASS a detached or edited channel cannot certify automatic or explicit gain recovery");

    for (NSString *outcome in @[@"restored", @"automatic", @"already clear", @"refused removal", @"refused restore", @"failed close"]) {
        GainRecoveryClip *source = gainRecoveryClip();
        GainTimeline *project = gainProject(@[source]);
        project.selectedItems = @[source];
        NSDictionary *original = source.channelState;
        __weak GainRecoveryClip *weakSource = source;
        BOOL automatic = [outcome isEqual:@"automatic"], failedClose = [outcome isEqual:@"failed close"];
        if (automatic) source.duringActionEnd = ^{ weakSource.gain = 1; };
        BOOL alreadyClear = [outcome isEqual:@"already clear"];
        if (alreadyClear) {
            source.nextEnd = ^{ [weakSource.points removeAllObjects]; };
            source.rejectCommit = YES;
        }
        source.rejectRemoval = [outcome isEqual:@"refused removal"];
        source.rejectRestore = [outcome isEqual:@"refused restore"];
        if (failedClose) source.afterConfiguration = ^{ weakSource.failingEnds = 1; };
        checkGainRecoveryReply(request, source.rejectRemoval || source.rejectRestore || failedClose);
        CHECK(source.begins == 1 && source.ends == 1 && source.saves == (alreadyClear ? 1 : 0) && !source.operationDepth);
        CHECK(source.staticWrites == 1 && !source.timedWrites && !source.failingEnds);
        CHECK(source.removals == (automatic || alreadyClear ? 0 : 1));
        CHECK(source.configurations == (automatic || source.rejectRemoval ? 0 : 1));
        if (source.rejectRemoval) CHECK([source.points isEqual:original[@"points"]] && source.gain == 0.5);
        else if (source.rejectRestore) CHECK(!source.points.count && source.gain == 0.5);
        else CHECK([source.channelState isEqual:original]);
    }
    for (NSNumber *refuse in @[@NO, @YES]) {
        GainRecoveryClip *source = gainRecoveryClip();
        GainFlatLevel *level = [GainFlatLevel new];
        level.gain = 1;
        level.refuseRestore = refuse.boolValue;
        source.replacementLevel = level;
        source.rejectCommit = YES;
        GainTimeline *project = gainProject(@[source]);
        project.selectedItems = @[source];
        checkGainRecoveryReply(request, refuse.boolValue);
        CHECK(level.writes == 2 && level.gain == 1 && source.begins == 1 && source.ends == 1);
        CHECK(!source.staticWrites && !source.configurations && !source.removals);
    }
    puts("PASS stable recovery verifies the full original curve and reports refused mutations or close as partial");
}

static void checkConstantInspectorOwnership(void) {
    NSDictionary *request = @{@"method":@"inspector.set", @"params":@{@"property":@"volume", @"value":@0.5}};
    checkConstantGainRecovery(request);
    for (NSString *fault in @[@"action selection", @"action stack", @"project", @"root", @"detached",
                              @"selection", @"channel", @"gain", @"new key", @"curve", @"sample", @"refused", @"closed"]) {
        GainLaneClip *source = gainLaneClip(-1, 0), *other = gainLaneClip(-2, 0);
        if (![fault isEqual:@"curve"]) [source.points removeAllObjects];
        GainTimeline *otherProject = gainProject(@[source, other]);
        GainTimeline *project = gainProject(otherProject.clips);
        otherProject.selectedItems = project.selectedItems = @[source];
        SKMixerSession *session = [SKMixerSession new];
        __weak GainLaneClip *weakSource = source;
        __weak GainTimeline *weakProject = project;
        __weak GainTimeline *weakOther = otherProject;
        if ([fault isEqual:@"action selection"]) source.duringActionBegin = ^{ weakProject.selectedItems = @[other]; };
        if ([fault isEqual:@"action stack"]) source.replaceStackOnBegin = YES;
        if ([fault isEqual:@"project"]) source.duringBegin = ^{ timeline = weakOther; };
        if ([fault isEqual:@"root"]) source.duringBegin = ^{ weakProject.replacementRoot = weakOther; };
        if ([fault isEqual:@"detached"]) source.duringBegin = ^{ weakProject.clips = @[other]; };
        if ([fault isEqual:@"selection"]) source.duringBegin = ^{ weakProject.selectedItems = @[other]; };
        if ([fault isEqual:@"channel"]) source.duringBegin = ^{ weakSource.replacementLevel = other; };
        if ([fault isEqual:@"gain"]) source.duringBegin = ^{ weakSource.gain = 1.0000001; };
        if ([fault isEqual:@"new key"]) source.duringBegin = ^{ weakSource.points[@6] = @0.75; };
        if ([fault isEqual:@"curve"]) source.duringBegin = ^{ weakSource.interpolation = @"linear"; };
        if ([fault isEqual:@"sample"]) source.duringSample = ^{ weakProject.selectedItems = @[other]; };
        if ([fault isEqual:@"refused"]) source.refuseBegin = YES;
        if ([fault isEqual:@"closed"]) source.duringBegin = ^{ SpliceKit_closeMixerSession(session); };
        NSDictionary *reply = SpliceKit_handleSessionRequest(request, session);
        CHECK(!reply[@"result"] && [reply[@"error"][@"code"] isEqual:@(-32000)]);
        CHECK(reply[@"error"][@"data"][@"partial"] == (__bridge id)kCFBooleanFalse);
        CHECK(source.begins == 1 && source.ends == 1 && !source.saves && !source.operationDepth);
        CHECK(!source.staticWrites && !source.timedWrites && !source.removals && !source.audio.staticWrites);
        CHECK(!other.staticWrites && !other.removals && !other.begins && !other.operationDepth);
        CHECK(source.gain == ([fault isEqual:@"gain"] ? 1.0000001 : 1));
        if ([fault isEqual:@"new key"]) CHECK([source.points isEqual:@{@6:@0.75}]);
        else if ([fault isEqual:@"curve"]) CHECK([source.points isEqual:@{@4:@1}] && [source.interpolation isEqual:@"linear"]);
        else CHECK(!source.points.count);
        CHECK(timeline == ([fault isEqual:@"project"] ? otherProject : project));
        if ([fault isEqual:@"root"]) CHECK(project.replacementRoot == otherProject);
    }
    puts("PASS constant inspector refuses displaced owners and changed curves without a setter or rollback");

    // A refusal before the setter reports `partial` as a JSON Boolean on the
    // wire, never as the integer 0 or 1. A refused close stays partial.
    for (NSNumber *closeFails in @[@NO, @YES]) {
        GainLaneClip *source = gainLaneClip(-1, 0), *other = gainLaneClip(-2, 0);
        [source.points removeAllObjects];
        GainTimeline *project = gainProject(@[source, other]);
        project.selectedItems = @[source];
        source.refuseBegin = YES;
        source.rejectEnd = closeFails.boolValue;
        NSMutableDictionary *response = [SpliceKit_handleRequest(request) mutableCopy];
        response[@"jsonrpc"] = @"2.0";
        response[@"id"] = @1;
        NSString *json = [[NSString alloc] initWithData:SpliceKit_encodeResponse(response) encoding:NSUTF8StringEncoding];
        id expected = closeFails.boolValue ? (__bridge id)kCFBooleanTrue : (__bridge id)kCFBooleanFalse;
        CHECK(!response[@"result"] && [response[@"error"][@"code"] isEqual:@(-32000)]);
        CHECK(response[@"error"][@"data"][@"partial"] == expected);
        CHECK([json containsString:closeFails.boolValue ? @"\"partial\":true" : @"\"partial\":false"]);
        CHECK(![json containsString:@"\"partial\":0"] && ![json containsString:@"\"partial\":1"]);
        CHECK(source.begins == 1 && source.ends == 1 && !source.saves && !source.operationDepth);
        CHECK(!source.staticWrites && !source.removals && !source.points.count && source.gain == 1);
        CHECK(!other.begins && !other.staticWrites);
    }
    puts("PASS constant inspector refusal reports partial as a JSON Boolean before and after a refused close");

    for (NSString *fault in @[@"commit", @"operation", @"end selection", @"end gain", @"recovery", @"ignored"]) {
        GainLaneClip *source = gainLaneClip(-1, 0), *other = gainLaneClip(-2, 0);
        [source.points removeAllObjects];
        GainTimeline *project = gainProject(@[source, other]);
        project.selectedItems = @[source];
        __weak GainLaneClip *weakSource = source;
        __weak GainTimeline *weakProject = project;
        source.rejectCommit = [fault isEqual:@"commit"] || [fault isEqual:@"recovery"];
        source.failingEnds = [fault isEqual:@"operation"];
        source.ignoreWrite = [fault isEqual:@"ignored"];
        if ([fault isEqual:@"end selection"]) source.duringActionEnd = ^{ weakProject.selectedItems = @[other]; };
        if ([fault isEqual:@"end gain"]) source.duringActionEnd = ^{ weakSource.gain = 0.75; };
        if ([fault isEqual:@"recovery"]) source.duringBegin = ^{
            if (weakSource.staticWrites) weakSource.points[@6] = @0.75;
        };
        NSDictionary *reply = SpliceKit_handleRequest(request);
        BOOL uncertain = [fault hasPrefix:@"end "] || [fault isEqual:@"recovery"];
        CHECK(!reply[@"result"] && [reply[@"error"][@"data"][@"partial"] isEqual:@(uncertain)]);
        CHECK(source.begins == 1 && source.ends == 1 && !source.operationDepth && !source.removals);
        CHECK(!other.staticWrites && !other.removals && !source.timedWrites);
        CHECK(source.staticWrites == (source.ignoreWrite ? 0 : uncertain ? 1 : 2));
        CHECK(source.gain == ([fault isEqual:@"end gain"] ? 0.75 : uncertain ? 0.5 : 1));
        if ([fault isEqual:@"recovery"]) CHECK([source.points isEqual:@{@6:@0.75}]);
        else CHECK(!source.points.count);
    }
    puts("PASS constant inspector confirms recovery and leaves later editor changes intact on partial failure");

    for (NSNumber *dedicated in @[@NO, @YES]) {
        GainLaneClip *source = gainLaneClip(-1, 0), *other = gainLaneClip(-2, 0);
        if (dedicated.boolValue) source.audio = gainLaneClip(-1, 0);
        GainClip *level = source.audio ?: source;
        [level.points removeAllObjects];
        GainTimeline *project = gainProject(@[source, other]);
        project.selectedItems = @[source, other];
        NSDictionary *result = SpliceKit_handleRequest(request)[@"result"];
        CHECK([result[@"status"] isEqual:@"ok"] && [result[@"property"] isEqual:@"volume"] && [result[@"value"] isEqual:@0.5]);
        CHECK(level.begins == 1 && level.ends == 1 && level.saves == 1 && !level.operationDepth);
        CHECK(level.staticWrites == 1 && level.gain == 0.5 && !level.removals && !other.staticWrites);
        if (dedicated.boolValue) CHECK(!source.staticWrites && [source.points isEqual:@{@4:@1}]);
    }
    puts("PASS constant inspector preserves ordinary first-item and dedicated audio stack writes");
}

static void checkInspectorOperationGuard(void) {
    checkConstantInspectorOwnership();
    GainLaneClip *source = gainLaneClip(-1, 0), *other = gainLaneClip(-2, 0);
    GainTimeline *project = gainProject(@[source, other]);
    project.selectedItems = @[source];
    NSDictionary *point = @{@"property":@"volume", @"value":@0.5, @"clipHandle":SpliceKit_storeHandle(source),
                            @"atPlayhead":@YES, @"expectedPlayheadSeconds":@1};
    __weak GainLaneClip *weakSource = source;
    __weak GainTimeline *weakProject = project;
    source.duringBegin = ^{ weakSource.points[@5] = @0.75; };
    CHECK(SpliceKit_handleInspectorSet(point)[@"error"] && [source.points[@5] isEqual:@0.75]);
    source.duringBegin = ^{ weakProject.selectedItems = @[other]; };
    CHECK(SpliceKit_handleInspectorSet(point)[@"error"] && project.selectedItems.firstObject == other);
    project.selectedItems = @[source];
    source.duringBegin = ^{ weakProject.playhead = (SpliceKit_CMTime){2,1,1,0}; };
    CHECK(SpliceKit_handleInspectorSet(point)[@"error"]);
    project.playhead = (SpliceKit_CMTime){1,1,1,0};
    source.duringBegin = ^{ weakSource.start = 1; };
    CHECK(SpliceKit_handleInspectorSet(point)[@"error"]);
    source.start = 0;
    source.duringBegin = nil;
    CHECK(!source.timedWrites && !source.staticWrites && !source.operationDepth && !source.removals);
    CHECK(!other.timedWrites && !other.staticWrites && [source.points isEqual:@{@4:@1,@5:@0.75}]);
    CHECK([SpliceKit_handleInspectorSet(point)[@"volumeCurveVerified"] isEqual:@YES]);
    CHECK([source.points isEqual:@{@4:@1,@5:@0.75,@6:@0.5}] && !source.operationDepth);
    puts("PASS inspector callbacks changing a curve, selection, playhead or local time stop before the setter");
}

static NSDictionary *duckingRead(void) {
    NSDictionary *request = @{@"method":@"timeline.getDetailedState", @"params":@{@"duckingLane":@(-1)}};
    return SpliceKit_handleRequest(request)[@"result"];
}

static NSMutableDictionary *duckingGuard(NSDictionary *state) {
    CHECK([state[@"sequenceHandle"] length] && [state[@"duckingRevision"] length]);
    return [@{@"lane":@(-1), @"expectedSequenceHandle":state[@"sequenceHandle"],
              @"expectedDuckingRevision":state[@"duckingRevision"]} mutableCopy];
}

static NSMutableDictionary *duckingSelect(NSDictionary *state) {
    NSMutableDictionary *guard = duckingGuard(state);
    NSDictionary *request = @{@"method":@"timeline.selectClipInLane", @"params":guard};
    NSDictionary *selection = SpliceKit_handleRequest(request)[@"result"];
    CHECK([selection[@"status"] isEqual:@"ok"] && [selection[@"lane"] isEqual:@(-1)]);
    CHECK([selection[@"sequenceHandle"] isEqual:state[@"sequenceHandle"]] &&
          [selection[@"duckingRevision"] isEqual:state[@"duckingRevision"]]);
    CHECK([selection[@"startTime"][@"seconds"] isEqual:@0] && [selection[@"endTime"][@"seconds"] isEqual:@3]);
    [guard removeObjectForKey:@"lane"];
    [guard addEntriesFromDictionary:@{@"property":@"volume", @"atPlayhead":@YES, @"clipHandle":selection[@"handle"],
                                     @"expectedPlayheadSeconds":@1, @"value":@0.5}];
    return guard;
}

@interface GainSeekTimeline : GainTimeline
@property (copy) dispatch_block_t duringSeek;
@end
@implementation GainSeekTimeline
- (void)setPlayheadTime:(SpliceKit_CMTime)time {
    // Return an equivalent timebase for whole seconds. The fixture's
    // gain channel stores its keys as integral clip-local seconds.
    if (time.timescale > 0 && time.value % time.timescale == 0) {
        time.value /= time.timescale;
        time.timescale = 1;
    }
    [super setPlayheadTime:time];
    if (self.duringSeek) self.duringSeek();
}
@end

static NSDictionary *duckingSeekRequest(NSDictionary *state, NSNumber *seconds) {
    return @{@"method":@"playback.seekToTime", @"params":@{
        @"seconds":seconds, @"expectedSequenceHandle":state[@"sequenceHandle"],
        @"expectedDuckingRevision":state[@"duckingRevision"]}};
}

static void checkDuckingSeekReceipt(NSDictionary *request, NSDictionary *state, NSNumber *actual) {
    NSDictionary *result = SpliceKit_handleRequest(request)[@"result"];
    CHECK([result[@"status"] isEqual:@"ok"] && result[@"verified"] == (__bridge id)kCFBooleanTrue);
    CHECK([result[@"sequenceHandle"] isEqual:state[@"sequenceHandle"]] &&
          [result[@"duckingRevision"] isEqual:state[@"duckingRevision"]]);
    CHECK([result[@"seconds"] isEqual:request[@"params"][@"seconds"]] &&
          [result[@"actualTime"] isEqual:actual] && [result[@"time"][@"seconds"] isEqual:actual]);
}

static void checkDuckingReleaseFrame(void) {
    CMTime frame = CMTimeMake(1, 25);
    NSMutableDictionary *musicRange = [@{@"startTime":@{@"value":@0, @"timescale":@1},
                                          @"endTime":@{@"value":@10, @"timescale":@1}} mutableCopy];
    NSDictionary *last = SpliceKit_duckingLastWritableTime(musicRange, frame);
    CHECK([last[@"value"] isEqual:@249] && [last[@"timescale"] isEqual:@25] && [last[@"seconds"] isEqual:@9.96]);
    musicRange[@"startTime"] = @{@"value":@480000, @"timescale":@48000};
    musicRange[@"endTime"] = @{@"value":@480001, @"timescale":@48000};
    CHECK([SpliceKit_duckingLastWritableTime(musicRange, frame)[@"seconds"] isEqual:@10]);
    musicRange[@"startTime"] = @{@"value":@480001, @"timescale":@48000};
    musicRange[@"endTime"] = @{@"value":@480002, @"timescale":@48000};
    CHECK(!SpliceKit_duckingLastWritableTime(musicRange, frame));
    musicRange[@"endTime"] = @{@"value":@300300, @"timescale":@24000};
    frame = CMTimeMake(1001, 24000);
    CHECK([SpliceKit_duckingLastWritableTime(musicRange, frame)[@"value"] isEqual:@299299]);
    CHECK(!SpliceKit_duckingLastWritableTime(musicRange, kCMTimeInvalid));
    puts("PASS ducking resolves the final frame strictly inside integer, mixed-scale and fractional music bounds");

    GainLaneClip *anchor = gainLaneClip(0, 0), *nextAnchor = gainLaneClip(0, 3);
    GainLaneClip *music = gainLaneClip(-1, 0), *next = gainLaneClip(-1, 3);
    anchor.anchoredItems = @[music];
    nextAnchor.anchoredItems = @[next];
    music.keyTimescale = 24000;
    music.points = [@{@180000:@0.25} mutableCopy]; // local time 7.5, project time 2.5
    NSDictionary *untouched = next.channelState;
    GainTimeline *project = gainProject(@[anchor, nextAnchor]);
    NSDictionary *state = duckingRead();
    NSMutableDictionary *guard = duckingGuard(state);
    NSDictionary *selection = SpliceKit_handleRequest(@{@"method":@"timeline.selectClipInLane", @"params":guard})[@"result"];
    last = selection[@"lastWritableTime"];
    CHECK([last[@"value"] isEqual:@71071] && [last[@"timescale"] isEqual:@24000]);
    CHECK([last[@"seconds"] isEqual:@(71071.0 / 24000)] && [selection[@"endTime"][@"seconds"] isEqual:@3]);
    checkDuckingSeekReceipt(duckingSeekRequest(state, last[@"seconds"]), state, last[@"seconds"]);
    [guard removeObjectForKey:@"lane"];
    [guard addEntriesFromDictionary:@{@"property":@"volume", @"atPlayhead":@YES, @"clipHandle":selection[@"handle"],
                                      @"expectedPlayheadSeconds":last[@"seconds"], @"value":@1}];
    NSDictionary *point = SpliceKit_handleRequest(@{@"method":@"inspector.set", @"params":guard})[@"result"];
    CHECK([point[@"volumeCurveVerified"] isEqual:@YES] && [point[@"keyframeVerified"] isEqual:@YES]);
    CHECK([point[@"localTime"][@"value"] isEqual:@191071] && [music.points isEqual:@{@180000:@0.25,@191071:@1}]);
    CHECK(SpliceKit_handleRequest(duckingSeekRequest(state, @3))[@"error"] && project.seeks == 1);
    checkDuckingSeekReceipt(duckingSeekRequest(state, @1), state, @1);
    CHECK(project.seeks == 2 && SKEditSameItems(project.selectedItems, @[music]));
    CHECK(music.timedWrites == 1 && !music.staticWrites && !next.timedWrites && !next.staticWrites);
    CHECK([next.channelState isEqual:untouched] && !next.removals);
    puts("PASS guarded last-frame gain preserves the preceding key, adjacent clip, selection and original playhead");
}

static void checkDuckingSeeks(void) {
    GainLaneClip *music = gainLaneClip(-1, 0), *anchor = gainLaneClip(0, 0), *dialogue = gainLaneClip(0, 3);
    anchor.anchoredItems = @[music];
    GainSeekTimeline *project = [GainSeekTimeline new];
    project.clips = @[anchor, dialogue];
    project.playhead = (SpliceKit_CMTime){1,1,1,0};
    timeline = project;
    NSDictionary *state = duckingRead();
    NSDictionary *first = duckingSeekRequest(state, @0);
    NSDictionary *next = duckingSeekRequest(state, @1.99999999);
    NSDictionary *restore = duckingSeekRequest(state, state[@"playheadTime"][@"seconds"]);
    CHECK(SpliceKit_handleRequest(first)[@"error"]); // no guarded selection yet
    NSMutableDictionary *point = duckingSelect(state);
    CHECK(SpliceKit_handleSessionRequest(first, [SKMixerSession new])[@"error"]);
    for (NSString *field in @[@"expectedSequenceHandle", @"expectedDuckingRevision"]) {
        NSMutableDictionary *bad = [first[@"params"] mutableCopy];
        [bad removeObjectForKey:field];
        CHECK(SpliceKit_handlePlaybackSeek(bad)[@"error"]);
        for (id value in @[@"", @"wrong", NSNull.null, @YES]) {
            bad[field] = value;
            CHECK(SpliceKit_handlePlaybackSeek(bad)[@"error"]);
        }
    }
    CHECK(SpliceKit_handlePlaybackSeek(@{@"seconds":@0, @"sequenceHandle":state[@"sequenceHandle"],
                                        @"duckingRevision":state[@"duckingRevision"]})[@"error"]);
    project.selectedItems = @[anchor];
    CHECK(SpliceKit_handleRequest(first)[@"error"]);
    project.selectedItems = @[music];
    CHECK(SpliceKit_handleRequest(duckingSeekRequest(state, @3))[@"error"]); // exclusive end
    CHECK(!project.seeks && project.playhead.value == 1 && !music.timedWrites);
    puts("PASS ducking seeks require selection, the owning session, both guarded fields and an in-range target");

    checkDuckingSeekReceipt(first, state, @0);
    point[@"expectedPlayheadSeconds"] = @0;
    NSDictionary *write = @{@"method":@"inspector.set", @"params":point};
    CHECK([SpliceKit_handleRequest(write)[@"result"][@"volumeCurveVerified"] isEqual:@YES]);
    NSDictionary *confirmed = music.channelState;
    timeoutMain = YES;
    CHECK(SpliceKit_handlePlaybackSeek(next[@"params"])[@"error"]);
    timeoutMain = NO;
    CHECK(deferredMain);
    GainTimeline *other = gainProject(project.clips);
    other.selectedItems = @[music]; // even identical clip objects cannot authorize a different sequence
    other.playhead = (SpliceKit_CMTime){9,1,1,0};
    deferredMain();
    deferredMain = nil;
    CHECK(SpliceKit_handleRequest(next)[@"error"] && SpliceKit_handleRequest(restore)[@"error"]);
    CHECK(!other.seeks && other.playhead.value == 9 && project.seeks == 1 && project.playhead.value == 0);
    CHECK(music.timedWrites == 1 && [confirmed isEqual:music.channelState]);
    puts("PASS a project switch before a queued seek, next point or restore leaves the new playhead untouched");

    timeline = project;
    project.clips = @[dialogue, anchor];
    CHECK(SpliceKit_handleRequest(next)[@"error"] && SpliceKit_handleRequest(restore)[@"error"]);
    project.clips = @[anchor, dialogue];
    dialogue.trim++;
    CHECK(SpliceKit_handleRequest(next)[@"error"]);
    dialogue.trim--;
    anchor.anchoredItems = @[music, gainLaneClip(-1, 0)];
    CHECK(SpliceKit_handleRequest(next)[@"error"]);
    anchor.anchoredItems = @[music];
    music.points[@5] = @0.75;
    CHECK(SpliceKit_handleRequest(restore)[@"error"] && [music.points[@5] isEqual:@0.75]);
    music.points[@5] = point[@"value"];
    CHECK(project.seeks == 1 && project.playhead.value == 0 && music.timedWrites == 1 && [confirmed isEqual:music.channelState]);
    puts("PASS stale dialogue, ambiguous lane and intervening curve edits refuse movement after a confirmed point");

    checkDuckingSeekReceipt(next, state, @2);
    point[@"expectedPlayheadSeconds"] = @2;
    point[@"value"] = @0.25;
    CHECK([SpliceKit_handleRequest(write)[@"result"][@"volumeCurveVerified"] isEqual:@YES]);
    checkDuckingSeekReceipt(restore, state, @1);
    CHECK(project.seeks == 3 && project.playhead.value == 1 && music.timedWrites == 2);
    CHECK([music.points isEqual:@{@4:@1, @5:@0.5, @7:@0.25}] && !music.staticWrites);
    puts("PASS guarded point seeks and final restoration acknowledge one revision with actual host times");

    NSDictionary *fresh = duckingRead();
    duckingSelect(fresh);
    CHECK(SpliceKit_handleRequest(next)[@"error"] && project.seeks == 3); // old revision, same project
    project.duringSeek = ^{ dialogue.trim++; };
    NSDictionary *changed = SpliceKit_handleRequest(duckingSeekRequest(fresh, @2));
    CHECK(changed[@"error"] && !changed[@"result"] && project.seeks == 4 && music.timedWrites == 2);
    project.duringSeek = nil;
    NSDictionary *ordinary = SpliceKit_handleRequest(@{@"method":@"playback.seekToTime", @"params":@{@"seconds":@9}})[@"result"];
    CHECK([ordinary[@"verified"] isEqual:@YES] && [ordinary[@"actualTime"] isEqual:@9] && project.seeks == 5);
    CHECK(!ordinary[@"sequenceHandle"] && !ordinary[@"duckingRevision"]);
    puts("PASS changed content during seek prevents acknowledgement without retry and ordinary seeks remain available");
}

static void checkDuckingGuards(void) {
    NSDictionary *version = SpliceKit_handleRequest(@{@"method":@"system.version"})[@"result"];
    CHECK(version[@"capabilities"][@"duckingSnapshotVerified"] == (__bridge id)kCFBooleanTrue);
    CHECK(version[@"capabilities"][@"duckingSeekVerified"] == (__bridge id)kCFBooleanTrue);
    checkDuckingReleaseFrame();
    checkDuckingSeeks();
    GainLaneClip *music = gainLaneClip(-1, 0), *anchor = gainLaneClip(0, 0), *dialogue = gainLaneClip(0, 3);
    anchor.anchoredItems = @[music];
    GainTimeline *project = gainProject(@[anchor, dialogue]);
    for (id lane in @[@0, @YES, @1.5, @"-1", NSNull.null, @2]) {
        CHECK(SpliceKit_handleTimelineGetDetailedState(@{@"duckingLane":lane})[@"error"]);
    }
    NSMutableArray *many = [project.clips mutableCopy];
    for (NSInteger i = 2; i < 205; i++) [many addObject:gainLaneClip(0, 3 * i)];
    project.clips = many;
    NSDictionary *complete = duckingRead();
    CHECK([complete[@"items"] count] == 205 && [complete[@"itemCount"] isEqual:@205]);
    CHECK([complete[@"items"][204][@"startTime"][@"seconds"] isEqual:@612] && !project.selectedItems);
    CHECK([SpliceKit_handleTimelineGetDetailedState(@{@"limit":@1})[@"items"] count] == 1);
    project.clips = @[anchor, dialogue];
    CHECK(SpliceKit_handleSelectClipAtPlayheadLane(duckingGuard(complete))[@"error"] && !project.selectedItems);
    puts("PASS guarded primary reads include every clip and preserve ordinary limited reads");

    NSDictionary *state = duckingRead();
    NSMutableDictionary *guard = duckingGuard(state);
    SKMixerSession *foreign = [SKMixerSession new];
    CHECK(SpliceKit_selectClipAtPlayheadLane(foreign, guard)[@"error"]);
    GainLaneClip *otherMusic = gainLaneClip(-1, 0), *otherAnchor = gainLaneClip(0, 0);
    otherAnchor.anchoredItems = @[otherMusic];
    GainTimeline *other = gainProject(@[otherAnchor, dialogue]);
    CHECK(SpliceKit_handleSelectClipAtPlayheadLane(guard)[@"error"] && !other.selectedItems);
    timeline = project;
    project.clips = @[dialogue, anchor];
    CHECK(SpliceKit_handleSelectClipAtPlayheadLane(guard)[@"error"] && !project.selectedItems);
    project.clips = @[anchor, dialogue];
    anchor.anchoredItems = @[otherMusic];
    CHECK(SpliceKit_handleSelectClipAtPlayheadLane(guard)[@"error"] && !project.selectedItems);
    anchor.anchoredItems = @[music, otherMusic];
    CHECK(SpliceKit_handleSelectClipAtPlayheadLane(guard)[@"error"] && !project.selectedItems);
    CHECK(!duckingRead() && !project.selectedItems);
    anchor.anchoredItems = @[music];
    state = duckingRead();
    CHECK(SpliceKit_handleSelectClipAtPlayheadLane(guard)[@"error"]); // superseded by a fresh read
    guard = duckingGuard(state);
    guard[@"lane"] = @1;
    CHECK(SpliceKit_handleSelectClipAtPlayheadLane(guard)[@"error"] && !project.selectedItems);
    CHECK(!music.timedWrites && !otherMusic.timedWrites);
    puts("PASS session, project, primary order, target replacement, lane and ambiguity checked before selection");

    NSMutableDictionary *point = duckingSelect(state);
    CHECK(project.selectedItems.firstObject == music);
    NSDictionary *request = @{@"method":@"inspector.set", @"params":point};
    for (NSString *key in @[@"expectedSequenceHandle", @"expectedDuckingRevision", @"clipHandle",
                             @"expectedPlayheadSeconds", @"atPlayhead"]) {
        NSMutableDictionary *bad = [point mutableCopy];
        [bad removeObjectForKey:key];
        CHECK(SpliceKit_handleInspectorSet(bad)[@"error"]);
    }
    CHECK(SpliceKit_handleSessionRequest(request, foreign)[@"error"]);
    other.selectedItems = @[music];
    otherAnchor.anchoredItems = @[music]; // even sharing the same clip cannot bypass the sequence guard
    timeline = other;
    CHECK(SpliceKit_handleRequest(request)[@"error"]);
    timeline = project;
    dialogue.trim++;
    CHECK(SpliceKit_handleRequest(request)[@"error"]);
    dialogue.trim--;
    dialogue.audioRoleIdentifier = @"Effects";
    CHECK(SpliceKit_handleRequest(request)[@"error"]);
    dialogue.audioRoleIdentifier = @"Dialogue";
    music.audioRoleIdentifier = @"Effects";
    CHECK(SpliceKit_handleRequest(request)[@"error"]);
    music.audioRoleIdentifier = @"Music";
    dialogue.start++;
    CHECK(SpliceKit_handleRequest(request)[@"error"]);
    dialogue.start--;
    project.clips = @[dialogue, anchor];
    CHECK(SpliceKit_handleRequest(request)[@"error"]);
    project.clips = @[anchor, dialogue];
    anchor.anchoredItems = @[music, otherMusic];
    CHECK(SpliceKit_handleRequest(request)[@"error"]);
    anchor.anchoredItems = @[music];
    music.duringBegin = ^{ dialogue.trim++; };
    CHECK(SpliceKit_handleRequest(request)[@"error"] && !music.operationDepth);
    music.duringBegin = nil;
    CHECK(!music.timedWrites && !music.staticWrites && !otherMusic.timedWrites);
    puts("PASS guarded writes stop on changed selection context, order, range, trim and an in-operation edit");

    anchor.anchoredItems = [NSOrderedSet orderedSetWithObject:music];
    state = duckingRead();
    point = duckingSelect(state);
    request = @{@"method":@"inspector.set", @"params":point};
    for (NSInteger i = 0; i < 3; i++) {
        project.playhead = (SpliceKit_CMTime){i, 1, 1, 0};
        point[@"expectedPlayheadSeconds"] = @(i);
        point[@"value"] = i == 1 ? @0.125 : @1;
        NSDictionary *result = SpliceKit_handleRequest(request)[@"result"];
        CHECK([result[@"sequenceHandle"] isEqual:state[@"sequenceHandle"]] &&
              [result[@"duckingRevision"] isEqual:state[@"duckingRevision"]]);
        CHECK(result[@"volumeCurveVerified"] == (__bridge id)kCFBooleanTrue &&
              result[@"keyframeVerified"] == (__bridge id)kCFBooleanTrue);
    }
    CHECK([music.points isEqual:@{@4:@1, @5:@1, @6:@0.125, @7:@1}]);
    NSDictionary *written = music.channelState;
    dialogue.trim++;
    CHECK(SpliceKit_handleRequest(request)[@"error"] && [written isEqual:music.channelState]);
    dialogue.trim--;
    music.points[@5] = @0.75;
    CHECK(SpliceKit_handleRequest(request)[@"error"] && [music.points[@5] isEqual:@0.75]);
    CHECK(music.timedWrites == 3 && !music.staticWrites && !music.operationDepth);
    puts("PASS confirmed points advance only their own gain baseline and survive stale later writes");

    music.points[@5] = @1;
    music.timedFault = @"drop";
    point[@"value"] = @0.25;
    NSDictionary *failed = SpliceKit_handleRequest(request)[@"error"][@"data"];
    CHECK([failed[@"partial"] isEqual:@NO] && [music.channelState isEqual:written] && music.timedWrites == 4);
    music.timedFault = nil;
    CHECK(SpliceKit_handleRequest(request)[@"error"] && music.timedWrites == 4);
    CHECK(!music.operationDepth && !music.staticWrites && [written isEqual:music.channelState]);
    puts("PASS a failed guarded replacement restores every earlier point and cannot resume without a new selection");
}

@interface GainSkimTimeline : GainTimeline
@property BOOL isToolSkimming, isPlaying;
@property SpliceKit_CMTime skimmingTime;
@property (strong) id skimmingItem, skimmingItemComponent;
@end
@implementation GainSkimTimeline @end

static void checkAmbiguousStrip(void) {
    NSDictionary *strip = SpliceKit_handleMixerGetState(@{})[@"faders"][0];
    CHECK([strip[@"targetAmbiguous"] isEqual:@YES] && [strip[@"playing"] isEqual:@NO]);
    CHECK([strip[@"volumeAvailable"] isEqual:@NO] && [strip[@"name"] isEqual:@""]);
    for (NSString *key in @[@"clipHandle", @"effectStackHandle", @"audioEffectStackHandle",
                            @"volumeChannelHandle", @"volumeLinear", @"volumeDB"]) CHECK(!strip[key]);
}

static void checkMixerSkim(void) {
    GainLaneClip *a = gainLaneClip(-1, 0), *b = gainLaneClip(-2, 0);
    a.displayName = @"Take A";
    b.displayName = @"Take B";
    a.audio = gainClip(@"Music");
    GainLaneClip *audio = gainLaneClip(-2, 0);
    audio.points[@7] = @0.25;
    b.audio = audio;
    NSDictionary *beforeA = a.audio.channelState, *beforeB = audio.channelState;
    GainSkimTimeline *project = [GainSkimTimeline new];
    project.clips = @[a,b];
    project.playhead = (SpliceKit_CMTime){1,1,1,0};
    project.skimmingTime = (SpliceKit_CMTime){2,1,1,0};
    project.isToolSkimming = YES;
    project.skimmingItem = b;
    timeline = project;

    NSDictionary *snapshot = SpliceKit_handleMixerGetState(@{});
    NSDictionary *strip = snapshot[@"faders"][0];
    CHECK([snapshot[@"count"] isEqual:@1] && [strip[@"name"] isEqual:@"Take B"]);
    CHECK([strip[@"lane"] isEqual:@(-2)] && [strip[@"playing"] isEqual:@YES]);
    CHECK([strip[@"class"] isEqual:NSStringFromClass(b.class)] && [strip[@"volumeLinear"] isEqual:@0.25]);
    CHECK(SpliceKit_resolveHandle(strip[@"clipHandle"]) == b && SpliceKit_resolveHandle(strip[@"effectStackHandle"]) == b);
    CHECK(SpliceKit_resolveHandle(strip[@"audioEffectStackHandle"]) == audio &&
          SpliceKit_resolveHandle(strip[@"volumeChannelHandle"]) == audio);
    NSDictionary *drag = gainGesture(snapshot);
    NSDictionary *single = @{@"handle":drag[@"handle"], @"volumeLinear":@0.5};
    project.skimmingItem = a;
    CHECK(SpliceKit_handleMixerVolumeBegin(drag)[@"error"]);
    CHECK(SpliceKit_handleMixerSetVolume(single)[@"error"]);
    CHECK(SpliceKit_handleMixerSetAllVolumes(@{@"volumes":@[single]})[@"error"]);
    CHECK(SpliceKit_handleMixerSetMute(drag)[@"error"] && SpliceKit_handleMixerSetSolo(drag)[@"error"]);
    CHECK(!project.begins && !project.soloedObjects && !project.muted && !audio.begins && !a.audio.begins);
    puts("PASS skim name, lane, sample and handles refer to one clip and stale strip actions are refused");

    project.skimmingItem = b;
    CHECK([SpliceKit_handleMixerVolumeBegin(drag)[@"ok"] boolValue]);
    project.skimmingItem = a;
    CHECK(SpliceKit_handleMixerSetVolume(drag)[@"error"] && !sMixerGesture && audio.begins == audio.ends);
    project.skimmingItem = b;
    CHECK([SpliceKit_handleMixerVolumeBegin(drag)[@"ok"] boolValue]);
    __weak GainSkimTimeline *weakProject = project;
    audio.duringBegin = ^{ weakProject.skimmingItem = a; };
    CHECK(SpliceKit_handleMixerSetVolume(drag)[@"error"] && !sMixerGesture && audio.begins == audio.ends);
    audio.duringBegin = nil;
    CHECK(!audio.operationDepth && !audio.removals && !audio.staticWrites && !a.audio.removals);
    CHECK([audio.channelState isEqual:beforeB] && [a.audio.channelState isEqual:beforeA]);
    project.skimmingItem = b;
    CHECK([SpliceKit_handleMixerVolumeBegin(drag)[@"ok"] boolValue]);
    CHECK(SpliceKit_mixerRecordGain(drag)[@"error"] && !sMixerGesture && !audio.removals);
    b.anchoredLane = -3;
    CHECK(SpliceKit_handleMixerVolumeBegin(drag)[@"error"]);
    b.anchoredLane = -2;
    puts("PASS a changed skim during a gesture or channel operation preserves both curves and closes undo");

    project.skimmingItemComponent = a;
    checkAmbiguousStrip();
    project.skimmingItemComponent = nil;
    project.skimmingItem = gainLaneClip(-2, 0);
    [project.skimmingItem setDisplayName:@"Take B"];
    checkAmbiguousStrip();
    project.skimmingItem = nil;
    checkAmbiguousStrip();
    project.skimmingItemComponent = b;
    project.skimmingTime = (SpliceKit_CMTime){3,1,1,0};
    checkAmbiguousStrip();
    project.skimmingTime = (SpliceKit_CMTime){2,1,1,0};
    b.invalidTime = YES;
    CHECK([SpliceKit_handleMixerGetState(@{})[@"faders"][0][@"volumeAvailable"] isEqual:@NO]);
    b.invalidTime = NO;
    drag = gainGesture(SpliceKit_handleMixerGetState(@{}));
    CHECK(SpliceKit_resolveHandle(drag[@"clipHandle"]) == b);
    CHECK([SpliceKit_handleMixerVolumeBegin(drag)[@"ok"] boolValue]);
    CHECK([SpliceKit_handleMixerSetVolume(drag)[@"ok"] boolValue]);
    CHECK([SpliceKit_handleMixerVolumeEnd(drag)[@"ok"] boolValue]);
    CHECK(audio.begins == audio.ends && !audio.points.count && audio.gain == 0.125 && audio.staticWrites == 1);
    CHECK([a.audio.channelState isEqual:beforeA] && !a.audio.removals && !a.audio.staticWrites);
    puts("PASS ambiguous or out-of-range skims expose no target and a unique component edits only its own stack");

    project.isToolSkimming = NO;
    checkAmbiguousStrip();
    b.start = 3;
    drag = gainGesture(SpliceKit_handleMixerGetState(@{}));
    CHECK(SpliceKit_resolveHandle(drag[@"clipHandle"]) == a);
    project.playhead = (SpliceKit_CMTime){3,1,1,0};
    CHECK(SpliceKit_handleMixerVolumeBegin(drag)[@"error"]);
    strip = SpliceKit_handleMixerGetState(@{})[@"faders"][0];
    CHECK(SpliceKit_resolveHandle(strip[@"clipHandle"]) == b && [strip[@"playing"] isEqual:@YES]);
    project.playhead = (SpliceKit_CMTime){6,1,1,0};
    checkAmbiguousStrip();
    project.clips = @[a];
    strip = SpliceKit_handleMixerGetState(@{})[@"faders"][0];
    CHECK(SpliceKit_resolveHandle(strip[@"clipHandle"]) == a && [strip[@"playing"] isEqual:@NO]);
    CHECK([strip[@"volumeAvailable"] isEqual:@YES] && [a.audio.channelState isEqual:beforeA]);
    puts("PASS live cut boundaries and overlapping roles reject stale controls while a sole static clip stays usable");
}

// Exercise the actual batch RPC and the in-process panel's Begin / record /
// End sequence. A failed sample closes the gesture and must never be retried.
static NSDictionary *mixerReplacement(BOOL armed) {
    NSMutableDictionary *edit = gainGesture(SpliceKit_handleMixerGetState(@{}));
    if (armed) {
        CHECK([SpliceKit_handleMixerVolumeBegin(edit)[@"ok"] boolValue]);
        NSDictionary *sample = SpliceKit_mixerRecordGain(edit);
        if (sample[@"error"]) {
            CHECK(!sample[@"keyframeVerified"] && !sample[@"volumeCurveVerified"] && !sMixerGesture);
            return sample;
        }
        CHECK([sample[@"keyframeVerified"] isEqual:@YES] && [sample[@"volumeCurveVerified"] isEqual:@YES]);
        CHECK([sample[@"gestureID"] isEqual:edit[@"gestureID"]] && [sample[@"handle"] isEqual:edit[@"handle"]]);
        NSDictionary *end = SpliceKit_handleMixerVolumeEnd(edit);
        CHECK(!sMixerGesture);
        return end[@"error"] ? end : sample;
    }
    [edit removeObjectForKey:@"gestureID"];
    NSDictionary *reply = SpliceKit_handleRequest(@{@"method":@"mixer.setAllVolumes", @"params":@{@"volumes":@[edit]}});
    if (reply[@"error"]) {
        NSDictionary *failure = reply[@"error"][@"data"];
        CHECK(!reply[@"result"] && [reply[@"error"][@"code"] isEqual:@(-32000)]);
        CHECK([reply[@"error"][@"message"] isEqual:failure[@"error"]]);
        CHECK([failure[@"failedIndex"] isEqual:@0] && [failure[@"completedIndices"] isEqual:@[]]);
        CHECK([failure[@"results"][0][@"handle"] isEqual:edit[@"handle"]]);
        return failure;
    }
    CHECK([reply[@"result"][@"completedIndices"] isEqual:@[@0]] && [reply[@"result"][@"skippedIndices"] isEqual:@[]]);
    return reply[@"result"];
}

static void checkMixerCallback(BOOL armed, NSString *phase) {
    for (NSString *change in @[@"root", @"role", @"stack", @"channel", @"gain", @"key"]) {
        GainRecoveryClip *source = gainRecoveryClip(), *other = gainRecoveryClip();
        source.audioRoleIdentifier = @"Dialogue";
        GainTimeline *project = gainProject(@[source]);
        NSDictionary *untouched = other.channelState;
        __weak GainTimeline *weakProject = project;
        __weak GainRecoveryClip *weakSource = source;
        __block NSDictionary *edited = nil;
        __block NSUInteger writes = 0, removals = 0, configurations = 0;
        dispatch_block_t edit = ^{
            CHECK(!edited);
            if ([change isEqual:@"root"]) weakProject.replacementRoot = [TestTimeline new];
            if ([change isEqual:@"role"]) weakSource.audioRoleIdentifier = @"Dialogue.other";
            if ([change isEqual:@"stack"]) weakSource.audio = other;
            if ([change isEqual:@"channel"]) weakSource.replacementLevel = other;
            // The host may round the requested setter value. Once sampled,
            // even a sub-tolerance change to that observed gain must stop us.
            if ([change isEqual:@"gain"]) weakSource.gain += [phase isEqual:@"setter"] ? 0.5 : 0.0000001;
            if ([change isEqual:@"key"]) weakSource.points[@9] = @0.875;
            edited = weakSource.channelState;
            writes = weakSource.setterCalls;
            removals = weakSource.removals;
            configurations = weakSource.configurations;
        };

        BOOL initial = [phase isEqual:@"initial count"];
        BOOL clearing = [phase isEqual:@"removal"] || [phase isEqual:@"removal count"] || [phase isEqual:@"empty check"];
        BOOL cancelling = [phase hasPrefix:@"cancel"];
        BOOL recovering = [phase hasPrefix:@"recovery"];
        source.failingEnds = cancelling ? 1 : 0;
        source.rejectCommit = project.rejectCommit = recovering || [phase isEqual:@"refused save"];
        if (initial) {
            source.duringBegin = ^{ weakSource.nextCount = edit; };
        } else if ([phase isEqual:@"removal"]) {
            source.afterRemoval = edit;
        } else if ([phase isEqual:@"removal count"]) {
            source.afterRemoval = ^{ weakSource.nextCount = edit; };
        } else if ([phase isEqual:@"empty check"]) {
            source.afterRemoval = ^{ weakSource.nextCount = ^{ weakSource.nextCount = edit; }; };
        } else if ([phase isEqual:@"setter"]) {
            source.afterSetter = edit;
        } else if ([phase isEqual:@"operation end"]) {
            source.nextEnd = edit;
        } else if ([phase isEqual:@"commit"] || [phase isEqual:@"refused save"] || [phase isEqual:@"cancel"]) {
            if (armed) source.duringActionEnd = edit;
            else project.duringActionEnd = edit;
        } else if ([phase isEqual:@"recovery count"] || [phase isEqual:@"cancel count"]) {
            source.duringBegin = ^{ if (weakSource.setterCalls) weakSource.nextCount = edit; };
        } else if ([phase isEqual:@"recovery removal"] || [phase isEqual:@"recovery removal count"]) {
            // A static replacement leaves no keys for rollback to remove.
            CHECK(armed);
            source.afterRemoval = ^{
                if (weakSource.removals != 2) return;
                if ([phase isEqual:@"recovery removal"]) edit();
                else weakSource.nextCount = edit;
            };
        } else if ([phase isEqual:@"recovery configuration"]) {
            source.afterConfiguration = edit;
        } else if ([phase isEqual:@"recovery end"]) {
            source.afterConfiguration = ^{ weakSource.nextEnd = edit; };
        } else if ([phase isEqual:@"recovery readback"]) {
            source.afterConfiguration = ^{ weakSource.nextCount = edit; };
        }

        NSDictionary *failure = mixerReplacement(armed);
        CHECK(edited && [source.channelState isEqual:edited] && [other.channelState isEqual:untouched]);
        CHECK(source.setterCalls == writes && source.removals == removals && source.configurations == configurations);
        CHECK(!other.setterCalls && !other.removals && !other.configurations && !other.begins);
        CHECK(!sMixerGesture && !source.operationDepth && !source.failingEnds);
        CHECK(source.begins == armed && source.ends == armed && project.begins == !armed && project.ends == !armed);
        CHECK(source.saves + project.saves == (recovering || [phase isEqual:@"commit"] || [phase isEqual:@"refused save"]));
        CHECK(writes == (initial || clearing ? 0 : 1));
        BOOL configured = [phase isEqual:@"recovery configuration"] || [phase isEqual:@"recovery end"] ||
                          [phase isEqual:@"recovery readback"] || (!armed && [phase isEqual:@"cancel"]);
        CHECK(configurations == configured);
        CHECK(removals == (initial ? 0 : armed && (configured || [phase hasPrefix:@"recovery removal"]) ? 2 : 1));
        CHECK(source.staticWrites == (armed ? 0 : writes) && source.timedWrites == (armed ? writes : 0));
        CHECK(failure[@"error"] && [failure[@"ok"] isEqual:@NO]);
        CHECK([failure[@"status"] isEqual:initial ? @"error" : @"partial"]);
        CHECK(failure[@"partial"] == (initial ? (__bridge id)kCFBooleanFalse : (__bridge id)kCFBooleanTrue));
        if (failure[@"results"]) {
            CHECK([failure[@"results"][0][@"status"] isEqual:initial ? @"skipped" : @"unconfirmed"]);
            CHECK([failure[@"skippedIndices"] isEqual:initial ? @[@0] : @[]]);
        }
    }
}

static void checkMixerReplacementBoundaries(void) {
    for (NSNumber *armed in @[@NO, @YES]) {
        for (NSString *phase in @[@"initial count", @"removal", @"removal count", @"empty check",
                                   @"setter", @"operation end", @"commit", @"refused save", @"cancel"])
            checkMixerCallback(armed.boolValue, phase);
        for (NSNumber *disconnect in @[@NO, @YES]) {
            GainRecoveryClip *source = gainRecoveryClip();
            source.audioRoleIdentifier = @"Music";
            GainTimeline *project = gainProject(@[source]);
            SKMixerSession *session = [SKMixerSession new];
            NSMutableDictionary *edit = gainGesture(SpliceKit_mixerGetState(session, @{}));
            if (armed.boolValue) CHECK([SpliceKit_mixerVolumeGesture(session, edit, YES)[@"ok"] boolValue]);
            else [edit removeObjectForKey:@"gestureID"];
            source.afterRemoval = ^{
                if (disconnect.boolValue) SpliceKit_closeMixerSession(session);
                else session.identifier = @"different connection";
            };
            NSDictionary *params = armed.boolValue ? edit : @{@"volumes":@[edit]};
            NSDictionary *failure = SpliceKit_mixerSetGain(session, params, !armed.boolValue, armed.boolValue);
            CHECK([failure[@"partial"] isEqual:@YES] && [failure[@"results"][0][@"status"] isEqual:@"unconfirmed"]);
            CHECK(!sMixerGesture && !source.operationDepth && source.removals == 1 && !source.points.count);
            CHECK(!source.setterCalls && !source.configurations && !source.saves && !project.saves);
            CHECK(source.begins + project.begins == 1 && source.ends + project.ends == 1);
        }
    }
    puts("PASS batch and first armed edits stop on changes during removal, the setter or action close");
    for (NSNumber *armed in @[@NO, @YES]) {
        for (NSString *phase in @[@"cancel count", @"recovery count", @"recovery configuration",
                                   @"recovery end", @"recovery readback"])
            checkMixerCallback(armed.boolValue, phase);
    }
    checkMixerCallback(YES, @"recovery removal");
    checkMixerCallback(YES, @"recovery removal count");
    puts("PASS batch and gesture rollback preserve competing edits during removal, configuration and readback");

    for (NSNumber *armed in @[@NO, @YES]) {
        for (NSString *outcome in @[@"saved", @"setter refused", @"operation failed", @"save refused",
                                     @"operation rollback", @"action rollback", @"configuration refused",
                                     @"recovery close failed"]) {
            GainRecoveryClip *source = gainRecoveryClip();
            source.audioRoleIdentifier = @"Music";
            GainTimeline *project = gainProject(@[source]);
            NSDictionary *original = source.channelState;
            __weak GainRecoveryClip *weakSource = source;
            BOOL saved = [outcome isEqual:@"saved"], automatic = [outcome hasSuffix:@"rollback"];
            BOOL operationRollback = [outcome isEqual:@"operation rollback"];
            BOOL failedClose = [outcome isEqual:@"recovery close failed"];
            source.refuseWrite = [outcome isEqual:@"setter refused"];
            source.failingEnds = [outcome isEqual:@"operation failed"] ? 1 : 0;
            BOOL save = !source.refuseWrite && !source.failingEnds && !operationRollback;
            source.rejectCommit = project.rejectCommit = save && !saved;
            source.rejectRestore = [outcome isEqual:@"configuration refused"];
            if (failedClose) source.afterConfiguration = ^{ weakSource.failingEnds = 1; };
            if (automatic) {
                dispatch_block_t revert = ^{
                    weakSource.points = [original[@"points"] mutableCopy];
                    weakSource.gain = [original[@"gain"] doubleValue];
                    weakSource.interpolation = original[@"shape"];
                };
                if (operationRollback) source.nextEnd = revert;
                else if (armed.boolValue) source.duringActionEnd = revert;
                else project.duringActionEnd = revert;
            }
            NSDictionary *reply = mixerReplacement(armed.boolValue);
            CHECK([reply[@"ok"] boolValue] == saved && !source.operationDepth && !sMixerGesture);
            CHECK(source.begins + project.begins == 1 && source.ends + project.ends == 1);
            CHECK(source.saves + project.saves == save && source.setterCalls == 1 && !source.failingEnds);
            CHECK(source.configurations == (!saved && !automatic));
            CHECK(source.removals == (armed.boolValue && !saved && !automatic && !source.refuseWrite ? 2 : 1));
            if (saved) {
                CHECK(!reply[@"error"]);
                if (armed.boolValue) CHECK([source.points isEqual:@{@6:@0.125}] && source.timedWrites == 1);
                else CHECK(!source.points.count && source.gain == 0.125 && source.staticWrites == 1);
            } else {
                BOOL partial = source.rejectRestore || failedClose;
                CHECK(reply[@"error"] && [reply[@"status"] isEqual:partial ? @"partial" : @"error"]);
                CHECK([reply[@"partial"] isEqual:@(partial)]);
                if (source.rejectRestore) CHECK(!source.points.count);
                else CHECK([source.channelState isEqual:original]);
            }
        }
    }
    for (NSNumber *refuse in @[@NO, @YES]) {
        GainRecoveryClip *source = gainRecoveryClip();
        source.audioRoleIdentifier = @"Dialogue";
        GainFlatLevel *level = [GainFlatLevel new];
        level.gain = 1;
        level.refuseRestore = refuse.boolValue;
        source.replacementLevel = level;
        GainTimeline *project = gainProject(@[source]);
        project.rejectCommit = YES;
        NSDictionary *failure = mixerReplacement(NO);
        CHECK(failure[@"error"] && [failure[@"partial"] isEqual:refuse]);
        CHECK(level.writes == 2 && level.gain == 1 && project.begins == 1 && project.ends == 1);
        CHECK(!source.removals && !source.configurations && !source.setterCalls);
    }
    puts("PASS stable mixer edits and verified automatic or explicit recovery distinguish refusal and failed close");

    for (NSNumber *editFirst in @[@NO, @YES]) {
        GainRecoveryClip *first = gainRecoveryClip(), *second = gainRecoveryClip(), *last = gainRecoveryClip();
        first.audioRoleIdentifier = @"Dialogue";
        second.audioRoleIdentifier = @"Music";
        last.audioRoleIdentifier = @"Effects";
        GainTimeline *project = gainProject(@[first, second, last]);
        NSDictionary *original = first.channelState, *untouched = last.channelState;
        __weak GainRecoveryClip *weakSecond = second;
        second.afterRemoval = ^{
            weakSecond.replacementLevel = last;
            if (editFirst.boolValue) first.points[@9] = @0.875;
        };
        // The old channel reappearing at operationEnd cannot authorize a retry.
        second.nextEnd = ^{ weakSecond.replacementLevel = nil; };
        NSMutableArray *entries = [NSMutableArray array];
        for (NSDictionary *strip in SpliceKit_handleMixerGetState(@{})[@"faders"])
            [entries addObject:@{@"handle":strip[@"volumeChannelHandle"], @"volumeLinear":@0.5}];
        CHECK(entries.count == 3);
        NSDictionary *failure = SpliceKit_handleMixerSetAllVolumes(@{@"volumes":entries});
        CHECK([failure[@"failedIndex"] isEqual:@1] && [failure[@"partial"] isEqual:@YES]);
        CHECK([failure[@"completedIndices"] isEqual:@[]] && [failure[@"skippedIndices"] isEqual:@[@2]]);
        CHECK([failure[@"results"][0][@"status"] isEqual:editFirst.boolValue ? @"unconfirmed" : @"restored"]);
        CHECK([failure[@"results"][1][@"status"] isEqual:@"unconfirmed"] && [failure[@"results"][2][@"status"] isEqual:@"skipped"]);
        CHECK(first.setterCalls == 1 && first.configurations == !editFirst.boolValue && first.removals == 1);
        if (editFirst.boolValue) CHECK([first.points isEqual:@{@9:@0.875}] && first.gain == 0.5);
        else CHECK([first.channelState isEqual:original]);
        CHECK(!second.replacementLevel && second.removals == 1 && !second.setterCalls && !second.configurations);
        CHECK(!last.removals && !last.setterCalls && !last.configurations && [last.channelState isEqual:untouched]);
        CHECK(!first.operationDepth && !second.operationDepth && project.begins == 1 && project.ends == 1 && !project.saves);
    }
    puts("PASS a displaced middle strip leaves the suffix untouched and restores only an unchanged prefix");
}

static void checkMixerGain(void) {
    checkMixerReplacementBoundaries();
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

@interface FixtureBusEffect : NSObject
@property (copy) NSString *effectID;
@property (nonatomic) BOOL enabled;
@property NSUInteger writes;
@end
@implementation FixtureBusEffect
- (NSString *)displayName { return self.effectID; }
- (void)setEnabled:(BOOL)enabled { _enabled = enabled; self.writes++; }
@end
@interface FixtureBusStack : NSObject
@property (strong) NSMutableArray *effects;
@property NSUInteger begins, ends;
@end
@implementation FixtureBusStack
- (BOOL)operationRemoveEffectAtIndex:(NSUInteger)index error:(id *)error { [self.effects removeObjectAtIndex:index]; return YES; }
- (void)actionBegin:(NSString *)name animationHint:(id)hint deferUpdates:(BOOL)defer { self.begins++; }
- (BOOL)actionEnd:(NSString *)name save:(BOOL)save error:(id *)error { self.ends++; return YES; }
@end
@interface FixtureBusCollection : GainClip
@property (strong) FixtureBusStack *localAudioEffects;
@end
static id openedBusEffect;
@interface FFAudioEffectEditorWindowController : NSObject @end
@implementation FFAudioEffectEditorWindowController
+ (void)showWindowControllerForEffect:(id)effect context:(id)context { openedBusEffect = effect; }
@end
@implementation FixtureBusCollection
- (BOOL)hasAudio { return YES; }
@end

// The panel numbers the effects it added. Final Cut Pro's own effects shift the stack underneath.
static void checkBusEffects(void) {
    FixtureBusCollection *clip = [FixtureBusCollection new];
    clip.audioRoleIdentifier = @"Music";
    clip.localAudioEffects = [FixtureBusStack new];
    clip.localAudioEffects.effects = [NSMutableArray array];
    for (NSString *identifier in @[@"user", @"first", @"second"]) {
        FixtureBusEffect *effect = [FixtureBusEffect new];
        effect.effectID = identifier;
        [clip.localAudioEffects.effects addObject:effect];
    }
    FixtureBusStack *stack = clip.localAudioEffects;
    FixtureBusEffect *user = stack.effects[0], *first = stack.effects[1], *second = stack.effects[2];
    for (FixtureBusEffect *effect in stack.effects) { effect.enabled = YES; effect.writes = 0; }
    GainTimeline *project = gainProject(@[clip]);
    [sMixerManagedBusEffects removeAllObjects];
    NSString *role = SpliceKit_handleMixerGetState(@{})[@"faders"][0][@"role"];
    NSString *scope = SpliceKit_mixerManagedBusScopeKey(project.sequence, project.primaryObject);
    // An effect added in another project must not shift this project's numbering.
    SpliceKit_mixerNewManagedBusEntry(role, @"another project", @{@"effectID":@"user"});
    for (NSString *identifier in @[@"first", @"second"])
        SpliceKit_mixerNewManagedBusEntry(role, scope, @{@"effectID":identifier});

    NSDictionary *off = @{@"role":role, @"effectIndex":@0, @"enabled":@NO};
    CHECK([SpliceKit_handleMixerSetBusEffectEnabled(off)[@"ok"] boolValue]);
    CHECK(user.enabled && !first.enabled && second.enabled && first.writes == 1);
    CHECK(stack.begins == 1 && stack.ends == 1);
    // Repeating the same state must not add another undo step.
    CHECK([SpliceKit_handleMixerSetBusEffectEnabled(off)[@"ok"] boolValue]);
    CHECK(first.writes == 1 && stack.begins == 1 && stack.ends == 1);
    selectionManager = [PESelectionManager new];
    CHECK([SpliceKit_handleMixerOpenBusEffect(@{@"role":role, @"effectIndex":@0})[@"ok"] boolValue] && openedBusEffect == first);
    selectionManager = nil;

    // The first poll finds the clip that carries both effects. Later polls must
    // leave alone what the user switches in Final Cut Pro.
    NSArray *listed = SpliceKit_handleMixerGetState(@{})[@"faders"][0][@"busEffects"];
    CHECK([[listed valueForKey:@"effectID"] isEqual:(@[@"first", @"second"])]);
    first.enabled = YES;
    second.enabled = NO;
    for (int poll = 0; poll < 2; poll++) CHECK(!SpliceKit_handleMixerGetState(@{})[@"error"]);
    CHECK(first.enabled && !second.enabled && first.writes == 2 && second.writes == 1 && stack.begins == 1);

    CHECK([SpliceKit_handleMixerRemoveBusEffect(@{@"role":role, @"effectIndex":@1})[@"ok"] boolValue]);
    CHECK([stack.effects isEqual:(@[user, first])]);
    CHECK([SpliceKit_handleMixerRemoveBusEffect(@{@"role":role, @"effectIndex":@0})[@"ok"] boolValue]);
    CHECK([stack.effects isEqual:@[user]]);
    [sMixerManagedBusEffects removeAllObjects];
    puts("PASS bus effect numbers reach the listed effect, leave others alone and polling never edits");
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
