// Included by native_bridge.m. Separate the host's sampled value from its
// stored curve, including a key walker that returns an equivalent timebase.
@interface GainClip : TestClip
@property (strong) NSNumber *sample;
@property BOOL brokenWalk;
@property NSInteger keyEpoch;
@end
@implementation GainClip
- (double)curveDoubleValueAtTime:(SpliceKit_CMTime)time {
    if (time.timescale && self.sample) return self.sample.doubleValue;
    return [super curveDoubleValueAtTime:time];
}
- (BOOL)getFirstKeyframeTime:(CMTime *)time curveDoubleValue:(double *)value {
    return [self getKeyframeAfterTime:kCMTimeNegativeInfinity time:time curveDoubleValue:value];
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
@end

static void checkGainKeys(GainClip *clip, NSDictionary *point) {
    NSMutableDictionary *request = [point mutableCopy];
    [clip.points removeAllObjects];
    clip.ignoreWrite = YES;
    for (NSNumber *gain in @[@0, @1]) {
        clip.sample = request[@"value"] = gain;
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
    timeline.selectedItems = timeline.clips = @[unsupported];
    [request removeObjectForKey:@"clipHandle"];
    CHECK(SpliceKit_handleInspectorSet(request)[@"error"] && !unsupported.points.count);
    puts("PASS confirmed stored keys, same-value anchors, interpolation, timebase, epochs and refusal");
}
