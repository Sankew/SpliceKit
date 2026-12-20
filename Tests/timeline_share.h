// In-memory share graph. The sole filesystem dependency is a disposable
// directory containing an existing non-movie output, never a real export.
@interface PCTimeObject : NSObject @end
@implementation PCTimeObject
+ (id)timeObjectWithCMTime:(CMTime)t { return [NSValue valueWithCMTime:t]; }
@end

@interface FixtureShareSource : NSObject <NSMutableCopying>
@property (strong) id sequence, library, sourceSequence;
@property (copy) NSString *mediaIdentifier;
@property (strong) NSValue *inPoint, *outPoint;
@property BOOL ignoreRange;
@end
@implementation FixtureShareSource
- (id)mutableCopyWithZone:(NSZone *)zone {
    FixtureShareSource *copy = [FixtureShareSource new];
    copy.sequence = self.sequence;
    copy.library = self.library;
    copy.mediaIdentifier = self.mediaIdentifier;
    copy.ignoreRange = self.ignoreRange;
    return copy;
}
- (void)setInPoint:(id)a outPoint:(id)b {
    if (!self.ignoreRange) { self.inPoint = a; self.outPoint = b; }
}
@end

@interface FixtureShareTarget : NSObject
@property (strong) NSURL *destinationURL;
@property BOOL ignoreURL, noSetter, wrongOutput;
@end
@implementation FixtureShareTarget
@synthesize destinationURL = _destinationURL;
- (BOOL)respondsToSelector:(SEL)sel {
    if (self.noSetter && sel == @selector(setDestinationURL:)) return NO;
    return [super respondsToSelector:sel];
}
- (NSURL *)destinationURL {
    @synchronized (self) { return _destinationURL; }
}
- (void)setDestinationURL:(NSURL *)url {
    if (self.ignoreURL) return;
    @synchronized (self) { _destinationURL = url; }
}
- (NSArray *)outputURLs {
    return self.destinationURL && !self.wrongOutput ? @[self.destinationURL] : @[[NSURL fileURLWithPath:@"/default.mp4"]];
}
@end

static NSString *shareMode;
static NSUInteger queueCalls;
static SKTimelineRequest *requestDuringShare;

@interface FixtureShareRequest : SKTimelineRequest
@property (copy) NSURL *chosen;
@end
@implementation FixtureShareRequest
- (NSURL *)chooseFolder {
    if ([shareMode isEqual:@"cancel"]) return nil;
    if ([shareMode isEqual:@"late"]) self.deadline = 0;
    return self.chosen;
}
@end
static id fixtureDestination;

@interface FFShareDestination : NSObject
@property (strong) id action;
@end
@implementation FFShareDestination
+ (id)defaultUserDestination { return fixtureDestination; }
@end

@interface FFSharePanel : NSObject
@property (strong) NSURL *destinationURL;
@property (strong) FixtureShareSource *source;
@property (strong) NSArray *targets;
@end
@implementation FFSharePanel
+ (id)sharePanelWithSources:(NSArray *)sources destination:(id)dest error:(NSError **)error {
    FFSharePanel *panel = [self new];
    panel.source = sources.firstObject;
    FixtureShareTarget *target = [FixtureShareTarget new];
    target.noSetter = [shareMode isEqual:@"missing"] || ([shareMode isEqual:@"partial"] && queueCalls == 1);
    target.ignoreURL = [shareMode isEqual:@"ignored"];
    target.wrongOutput = [shareMode isEqual:@"wrongOutput"];
    panel.targets = [shareMode isEqual:@"missing"] ? @[[FixtureShareTarget new], target] : @[target];
    if ([shareMode isEqual:@"switch"]) [(FixtureTimeline *)timeline setOtherSequence:[NSObject new]];
    if ([shareMode isEqual:@"expiredPanel"]) requestDuringShare.deadline = 0;
    return panel;
}
- (NSArray *)batches { return @[self]; }
- (NSArray *)jobs { return @[self]; }
@end

@interface FFSequenceExporter : NSObject @end
@implementation FFSequenceExporter
- (void)showSharePanelWithSources:(id)sources destination:(id)dest destinationURL:(id)url parentWindow:(id)window {
    CHECK(NO);
}
- (void)_shareToDestination:(FFShareDestination *)dest isDefault:(BOOL)isDefault {
    CHECK(!dest.action && isDefault && dest == fixtureDestination);
    if ([shareMode isEqual:@"throw"]) [NSException raise:@"fixture" format:@"share failed"];
    if ([shareMode isEqual:@"ignoredShare"]) return;
    FixtureShareSource *source = [FixtureShareSource new];
    source.sequence = [shareMode isEqual:@"wrongProject"] ? [NSObject new] : timeline;
    if ([shareMode isEqual:@"detached"]) {
        source.sequence = nil;
        source.mediaIdentifier = @"same";
    }
    if ([shareMode isEqual:@"otherLibrary"]) source.library = [NSObject new];
    if ([shareMode isEqual:@"conflict"]) source.sourceSequence = [NSObject new];
    source.ignoreRange = [shareMode isEqual:@"ignoredRange"];
    [self showSharePanelWithSources:@[source] destination:dest destinationURL:nil parentWindow:nil];
}
- (void)queueShareOperationsForBatches:(NSArray *)batches addToTheater:(BOOL)add {
    FFSharePanel *panel = batches.firstObject;
    CHECK(panel.source.sequence == timeline && panel.source.inPoint && panel.source.outPoint);
    CHECK(CMTimeGetSeconds(panel.source.inPoint.CMTimeValue) == (queueCalls == 0 ? 0 : 12));
    CHECK(CMTimeGetSeconds(panel.source.outPoint.CMTimeValue) == (queueCalls == 0 ? 12 : 15));
    queueCalls++;
    if (([shareMode isEqual:@"expireAfterFirst"] && queueCalls == 1) ||
        ([shareMode isEqual:@"expireAfterSecond"] && queueCalls == 2)) {
        NSDictionary *pending = requestDuringShare.progress;
        NSNumber *index = @(queueCalls - 1);
        CHECK([pending[@"attemptedIndices"] isEqual:(queueCalls == 1 ? @[@0] : @[@0,@1])]);
        CHECK([pending[@"skippedIndices"] isEqual:(queueCalls == 1 ? @[@1] : @[])]);
        CHECK([pending[@"completedIndices"] isEqual:(queueCalls == 1 ? @[] : @[@0])]);
        CHECK([pending[@"uncertainIndices"] isEqual:@[index]] && [pending[@"failedIndex"] isEqual:index]);
        CHECK([pending[@"attemptedChange"][@"index"] isEqual:index] && [pending[@"exported"] isEqual:index]);
        CHECK([pending[@"clips"][queueCalls - 1][@"uncertain"] boolValue]);
        requestDuringShare.deadline = 0;
    }
    if ([shareMode isEqual:@"lostReceipt"]) [NSException raise:@"fixture" format:@"receipt lost"];
}
@end

// Final Cut Pro 12.4 and 13 report a range as one FigTimeRangeAndObject per
// primary storyline item, built afresh on every read, with -range being the
// part of the selection inside the item in its own time (clippedRange starts
// at 100 + trim).
@interface FigTimeRangeAndObject : NSObject
@property CMTimeRange range;
@property (strong) id object;
@end
@implementation FigTimeRangeAndObject @end

static CMTimeRange fixtureRange(SpliceKit_CMTimeRange r) {
    CMTimeRange c;
    memcpy(&c, &r, sizeof c);
    return c;
}

@interface FixtureRangeClip : FixtureAnchoredClip
@property BOOL silent; // Reports no range entry, as a gap or transition may.
@property BOOL gapSignal, transitionSignal; // isGap and isTransition, as on FFAnchoredObject.
@end
@implementation FixtureRangeClip
- (BOOL)isGap { return self.gapSignal; }
- (BOOL)isTransition { return self.transitionSignal; }
- (id)container { return timeline; }
- (CMTime)localOffset:(int32_t)scale {
    return CMTimeMake(llround((self.left - 100 - self.trim) * scale), scale);
}
- (CMTimeRange)localToContainerTimeRange:(CMTimeRange)local container:(id)container {
    CHECK(container == timeline && local.start.timescale > 0);
    return CMTimeRangeMake(CMTimeAdd(local.start, [self localOffset:local.start.timescale]), local.duration);
}
- (CMTimeRange)containerToLocal:(CMTimeRange)range {
    return CMTimeRangeMake(CMTimeSubtract(range.start, [self localOffset:range.start.timescale]), range.duration);
}
@end

// Primary rows that are not clips. The bridge recognises them by class name.
@interface FixtureRangeGap : FixtureRangeClip @end
@implementation FixtureRangeGap @end
@interface FixtureRangeTransition : FixtureRangeClip @end
@implementation FixtureRangeTransition @end

static FixtureRangeClip *rangeRow(Class kind, double left, double length, double trim) {
    FixtureRangeClip *clip = [kind new];
    clip.left = left;
    clip.length = length;
    clip.trim = trim;
    clip.anchoredItems = @[];
    clip.fileURL = timelineMedia;
    return clip;
}

static FixtureRangeClip *rangePiece(double left, double length, double trim) {
    return rangeRow(FixtureRangeClip.class, left, length, trim);
}

// A TLKSelection: one range in primary storyline time and the objects it was selected with.
@interface FixtureSelection : NSObject
@property CMTimeRange timeRange;
@property (copy) NSArray *objects;
@end
@implementation FixtureSelection @end

static FixtureSelection *selectionMark(double start, double length, NSArray *objects) {
    FixtureSelection *mark = [FixtureSelection new];
    mark.timeRange = CMTimeRangeMake(CMTimeMake(llround(start * 24), 24), CMTimeMake(llround(length * 24), 24));
    mark.objects = objects;
    return mark;
}

// Earlier fixture signatures that must never be sent: a by-value range with no
// result, a pointer with a non-BOOL flag, and a block instead of the object array.
// Managers that select correctly but cannot report what they hold are not used either.
@interface FixtureCountingManager : NSObject
@property NSUInteger calls;
@end
@implementation FixtureCountingManager @end
@interface FixtureByValueManager : FixtureCountingManager @end
@implementation FixtureByValueManager
- (void)selectTimeRange:(CMTimeRange)range withObjects:(NSArray *)objects byExtendingSelection:(BOOL)extend { self.calls++; }
@end
@interface FixtureBlockObjectsManager : FixtureCountingManager @end
@implementation FixtureBlockObjectsManager
- (BOOL)selectTimeRange:(CMTimeRange *)range withObjects:(void (^)(void))objects byExtendingSelection:(BOOL)extend {
    self.calls++;
    return NO;
}
@end
@interface FixtureNoMarksManager : FixtureCountingManager @end
@implementation FixtureNoMarksManager
- (BOOL)selectTimeRange:(CMTimeRange *)range withObjects:(NSArray *)objects byExtendingSelection:(BOOL)extend {
    self.calls++;
    return NO;
}
@end
@interface FixtureCountMarksManager : FixtureNoMarksManager @end
@implementation FixtureCountMarksManager
- (NSUInteger)selectedTimeRangesAndObjects { return 0; }
@end
@interface FixtureNoClearManager : FixtureNoMarksManager @end
@implementation FixtureNoClearManager
- (NSArray *)selectedTimeRangesAndObjects { return @[]; }
- (NSArray *)selectedObjectsForSelectionMask:(NSUInteger)mask { return @[]; }
@end
@interface FixtureIntMaskManager : FixtureNoClearManager @end
@implementation FixtureIntMaskManager
- (BOOL)deselectObjects:(NSArray *)objects selectionMask:(int)mask { return NO; }
@end
@interface FixtureIntFlagManager : FixtureCountingManager @end
@implementation FixtureIntFlagManager
- (BOOL)selectTimeRange:(CMTimeRange *)range withObjects:(NSArray *)objects byExtendingSelection:(int)extend {
    self.calls++;
    return NO;
}
@end

// The timeline view's selection manager. Like TLKSelectionManager in 12.4 and
// 13.0.1, it takes the range by pointer, may write an adjusted range back,
// returns NO when nothing changed, keeps nothing for the storyline itself, and
// the module has no setRangeStart:, setRangeEnd: or clearRange: responder.
// Like FFAnchoredTimelineModule, with snapping on (the default) a range that
// starts or ends near a clip edge moves to that edge (snapToEdges), and
// setting selected items leaves a range mark in place (keepMarkOnItems).
@class FixtureShareTimeline;
@interface FixtureShareTimeline : FixtureTimeline
@property (strong) id shareHelper;
@property (strong) NSValue *markRange;
@property (copy) NSArray *markObjects, *foreign, *extraMarks;
@property BOOL ignoreMark, refuseMark, fullPieces, lonePiece, swapPieces, noManager, ignoreItems, lastReturn;
@property BOOL snapping, snapToEdges, stuckSnapping, keepMarkOnItems, ignoreClear;
@property NSUInteger snapWrites, snappedSends, rangeClears;
@property (copy) void (^afterSend)(FixtureShareTimeline *host);
@property NSUInteger clampCalls, flagCalls;
@property int32_t scale;
@property SpliceKit_CMTime frame;
@property (strong) id otherRoot, manager;
@property (copy) void (^during)(FixtureShareTimeline *host);
@property NSUInteger legacyMarks, managerCalls, itemSets, starts, ends, clears;
- (BOOL)selectTimeRange:(CMTimeRange *)range withObjects:(NSArray *)objects byExtendingSelection:(BOOL)extend;
@end
@implementation FixtureShareTimeline
- (SpliceKit_CMTime)frameDuration { return self.frame.value ? self.frame : [super frameDuration]; }
- (SpliceKit_CMTimeRange)effectiveRangeOfObject:(TestClip *)item {
    if (!self.scale) return [super effectiveRangeOfObject:item];
    FixtureAnchoredClip *c = (id)item;
    return (SpliceKit_CMTimeRange){{llround(c.left * self.scale), self.scale, 1, 0}, {llround(c.length * self.scale), self.scale, 1, 0}};
}
- (NSArray *)rangeEntries {
    NSMutableArray *entries = [NSMutableArray array];
    CMTimeRange range = self.markRange.CMTimeRangeValue;
    for (FixtureRangeClip *clip in self.markObjects) {
        CMTimeRange row = fixtureRange([self effectiveRangeOfObject:clip]);
        CMTimeRange piece = self.fullPieces ? row : CMTimeRangeGetIntersection(row, range);
        if (clip.silent || CMTIMERANGE_IS_EMPTY(piece)) continue;
        FigTimeRangeAndObject *entry = [FigTimeRangeAndObject new];
        entry.object = clip;
        entry.range = [clip containerToLocal:self.lonePiece ? range : piece];
        [entries addObject:entry];
        if (self.lonePiece) break;
    }
    if (self.swapPieces && entries.count == 3) [entries exchangeObjectAtIndex:1 withObjectAtIndex:2];
    return entries;
}
- (NSArray *)selectedRangesOrItems {
    if (self.foreign) {
        NSMutableArray *copies = [NSMutableArray array];
        for (FigTimeRangeAndObject *old in self.foreign) {
            FigTimeRangeAndObject *entry = [FigTimeRangeAndObject new];
            entry.object = old.object;
            entry.range = old.range;
            [copies addObject:entry];
        }
        return copies;
    }
    NSArray *entries = self.markObjects.count ? [self rangeEntries] : @[];
    return entries.count ? entries : self.selectedItems;
}
- (id)timelineView { return self.noManager ? nil : self; }
// The manager's record keeps the whole range, including any part in a silent row.
- (NSArray *)selectedTimeRangesAndObjects {
    NSMutableArray *marks = [NSMutableArray array];
    if (self.markRange && self.markObjects.count) {
        FixtureSelection *mark = [FixtureSelection new];
        mark.timeRange = self.markRange.CMTimeRangeValue;
        mark.objects = self.markObjects;
        [marks addObject:mark];
    }
    return [marks arrayByAddingObjectsFromArray:self.extraMarks ?: @[]];
}
- (id)selectionManager { return self.manager ?: self; }
- (id)rootItem { return self.otherRoot ?: self; }
- (BOOL)snappingEnabled { return self.snapping; }
- (void)setSnappingEnabled:(BOOL)on {
    self.snapWrites++;
    if (!self.stuckSnapping) self.snapping = on;
}
- (NSArray *)selectedObjectsForSelectionMask:(NSUInteger)mask {
    CHECK(mask == 16);
    NSMutableArray *objects = [NSMutableArray arrayWithArray:self.markRange ? self.markObjects ?: @[] : @[]];
    for (FixtureSelection *mark in self.extraMarks ?: @[]) [objects addObjectsFromArray:mark.objects];
    return objects;
}
- (BOOL)deselectObjects:(NSArray *)objects selectionMask:(NSUInteger)mask {
    CHECK(mask == 16 && objects.count);
    self.rangeClears++;
    if (self.ignoreClear) return NO;
    self.markRange = nil;
    self.markObjects = nil;
    self.extraMarks = nil;
    return YES;
}
- (BOOL)selectTimeRange:(CMTimeRange *)range withObjects:(NSArray *)objects byExtendingSelection:(BOOL)extend {
    CHECK(range && !extend && objects.count);
    self.managerCalls++;
    if (self.snapping) self.snappedSends++;
    // Snapping moves each end to the nearest edge of the clips selected.
    if (self.snapping && self.snapToEdges) {
        CMTimeRange first = fixtureRange([self effectiveRangeOfObject:objects.firstObject]);
        CMTimeRange last = fixtureRange([self effectiveRangeOfObject:objects.lastObject]);
        *range = CMTimeRangeFromTimeToTime(first.start, CMTimeRangeGetEnd(last));
    }
    if (self.during) {
        void (^during)(FixtureShareTimeline *) = self.during;
        self.during = nil;
        during(self);
    }
    if (self.refuseMark || [objects indexOfObjectIdenticalTo:self] != NSNotFound) return self.lastReturn = NO;
    if (self.ignoreMark) return self.lastReturn = YES;
    if (self.clampCalls) {
        self.clampCalls--;
        range->duration = CMTimeSubtract(range->duration, CMTimeMake(1, range->duration.timescale ?: 1));
    }
    BOOL same = self.markRange && CMTimeRangeEqual(self.markRange.CMTimeRangeValue, *range) &&
        SKEditSameItems(self.markObjects, objects);
    if (!same) {
        self.markRange = [NSValue valueWithCMTimeRange:*range];
        self.markObjects = objects;
    }
    // Keep the exact range but write back a copy flagged as rounded.
    if (self.flagCalls) {
        self.flagCalls--;
        range->start.flags |= kCMTimeFlags_HasBeenRounded;
    }
    if (self.afterSend) {
        void (^after)(FixtureShareTimeline *) = self.afterSend;
        self.afterSend = nil;
        after(self);
    }
    return self.lastReturn = !same;
}
- (void)setSelectedItems:(NSArray *)items {
    self.itemSets++;
    if (self.ignoreItems) return;
    if (!self.keepMarkOnItems) {
        self.markRange = nil;
        self.markObjects = nil;
    }
    [super setSelectedItems:items];
}
// Present in both editors, but its selected item must be a clip, not the storyline.
- (void)_selectRange:(SpliceKit_CMTimeRange)range extendRange:(BOOL)extend selectedItem:(id)item { self.legacyMarks++; }
- (void)setSelectionStart:(id)sender { self.starts++; }
- (void)setSelectionEnd:(id)sender { self.ends++; }
- (void)clearSelection:(id)sender { self.clears++; self.markRange = nil; self.markObjects = nil; }
@end

static FixtureShareTimeline *rangeHost(NSArray *clips) {
    FixtureShareTimeline *host = [FixtureShareTimeline new];
    timeline = host;
    host.clips = clips;
    host.selectedItems = @[];
    host.playhead = (SpliceKit_CMTime){3, 1, 1, 0};
    host.targets = [NSMutableArray array];
    host.markers = [NSMutableArray array];
    host.splits = [NSMutableArray array];
    host.deletions = [NSMutableArray array];
    host.audioTracks = 1;
    host.itemSets = 0;
    host.snapping = YES;
    host.snapToEdges = YES;
    return host;
}

static FigTimeRangeAndObject *onlyRange(FixtureShareTimeline *host) {
    NSArray *entries = host.selectedRangesOrItems;
    CHECK(entries.count == 1 && [entries.firstObject isKindOfClass:FigTimeRangeAndObject.class]);
    return entries.firstObject;
}

static BOOL sameMark(FixtureShareTimeline *host, NSValue *range, NSArray *objects) {
    return (host.markRange != nil) == (range != nil) &&
           (!range || CMTimeRangeEqual(host.markRange.CMTimeRangeValue, range.CMTimeRangeValue)) &&
           (host.markObjects == objects || SKEditSameItems(host.markObjects, objects));
}

static BOOL samePlayhead(FixtureShareTimeline *host, int64_t seconds) {
    return host.playhead.value == seconds && host.playhead.timescale == 1;
}

static void checkRangeSelection(void) {
    // Mark In, Mark Out and Clear Selection reach the timeline module directly.
    NSDictionary *actions = SpliceKit_timelineActions();
    CHECK([actions[@"setRangeStart"] isEqual:@"setSelectionStart:"] && [actions[@"setRangeEnd"] isEqual:@"setSelectionEnd:"]);
    CHECK([actions[@"clearRange"] isEqual:@"clearSelection:"]);
    FixtureShareTimeline *host = rangeHost(@[rangePiece(0, 12, 0), rangePiece(12, 3, 20), rangePiece(15, 5, 0)]);
    id a = host.clips[0], b = host.clips[1], c = host.clips[2];
    for (NSString *old in @[@"setRangeStart:", @"setRangeEnd:", @"clearRange:"])
        CHECK(![host respondsToSelector:NSSelectorFromString(old)]);

    // A partial range inside one clip, in clip time on the entry and project time in the reply.
    NSDictionary *partial = SpliceKit_handleSetRange(@{@"startSeconds":@1, @"endSeconds":@2});
    CHECK([partial[@"verified"] boolValue] && [partial[@"startSeconds"] isEqual:@1] && [partial[@"endSeconds"] isEqual:@2]);
    CHECK([partial[@"endTime"][@"value"] longLongValue] == 48 && [partial[@"endTime"][@"timescale"] intValue] == 24);
    FigTimeRangeAndObject *entry = onlyRange(host);
    CHECK(entry != onlyRange(host) && entry.object == a);
    CHECK(CMTimeRangeEqual(entry.range, CMTimeRangeMake(CMTimeMake(101, 1), CMTimeMake(1, 1))));
    CHECK(!host.legacyMarks && host.managerCalls == 1 && host.lastReturn && !host.seeks && samePlayhead(host, 3));

    // The same range again changes nothing, so the manager returns NO and the exact state confirms it.
    CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@1, @"endSeconds":@2})[@"verified"] boolValue]);
    CHECK(host.managerCalls == 2 && !host.lastReturn);

    // A whole clip selects only that clip; touching neighbours stay out.
    NSDictionary *whole = SpliceKit_handleSetRange(@{@"startSeconds":@12, @"endSeconds":@15});
    CHECK([whole[@"verified"] boolValue] && [whole[@"endSeconds"] isEqual:@15]);
    entry = onlyRange(host);
    CHECK(entry.object == b && CMTimeRangeEqual(entry.range, CMTimeRangeMake(CMTimeMake(120, 1), CMTimeMake(3, 1))));
    CHECK(SKEditSameItems(host.markObjects, @[b]));

    // A range across edits has one clipped entry per clip, in any order, and reads back as one range.
    host.swapPieces = YES;
    NSDictionary *three = SpliceKit_handleSetRange(@{@"startSeconds":@11, @"endSeconds":@16});
    CHECK([three[@"verified"] boolValue] && [three[@"startSeconds"] isEqual:@11] && [three[@"endSeconds"] isEqual:@16]);
    NSArray *entries = host.selectedRangesOrItems;
    CHECK(entries.count == 3 && ((FigTimeRangeAndObject *)entries[1]).object == c &&
          ((FigTimeRangeAndObject *)entries[2]).object == b);
    CHECK([host.markObjects isEqual:@[a, b, c]]);
    host.swapPieces = NO;
    NSDictionary *across = SpliceKit_handleSetRange(@{@"startSeconds":@11, @"endSeconds":@13});
    CHECK([across[@"verified"] boolValue] && [across[@"startSeconds"] isEqual:@11] && [across[@"endSeconds"] isEqual:@13]);
    entries = host.selectedRangesOrItems;
    FigTimeRangeAndObject *first = entries.firstObject, *second = entries.lastObject;
    CHECK(entries.count == 2 && first.object == a && second.object == b);
    CHECK(CMTimeRangeEqual(first.range, CMTimeRangeMake(CMTimeMake(111, 1), CMTimeMake(1, 1))));
    CHECK(CMTimeRangeEqual(second.range, CMTimeRangeMake(CMTimeMake(120, 1), CMTimeMake(1, 1))));

    // Guarded edits refuse the range before dispatch.
    NSValue *original = host.markRange;
    NSArray *originalObjects = host.markObjects;
    NSUInteger blades = host.blades, calls = host.managerCalls;
    NSDictionary *batch = SpliceKit_handleBatchActions(@{@"actions":@[@{@"action":@"selectClipAtPlayhead"}, @{@"action":@"addMarker"}]});
    CHECK([batch isEqual:@{@"error":@"No current project with a verifiable selection and playhead"}]);
    NSDictionary *cut = SpliceKit_handleBladeAtTimes(@{@"times":@[@11.5]});
    NSString *bladeRefusal = @"Cannot confirm blade position on the original timeline";
    CHECK(!cut[@"error"] && !cut[@"attempted"] && !cut[@"attemptedChange"] && !cut[@"warning"] && !cut[@"selectionWarning"]);
    CHECK([cut[@"status"] isEqual:@"error"] && [cut[@"count"] isEqual:@1] && [cut[@"applied"] isEqual:@0]);
    CHECK([cut[@"completedIndices"] isEqual:@[]] && [cut[@"attemptedIndices"] isEqual:@[]] &&
          [cut[@"uncertainIndices"] isEqual:@[]] && [cut[@"skippedIndices"] isEqual:@[]] && [cut[@"failedIndex"] isEqual:@0]);
    CHECK([cut[@"lastError"] isEqual:bladeRefusal] && [cut[@"verifiedChanges"] isEqual:@[]] &&
          [cut[@"uncertain"] isEqual:@NO] && [cut[@"lastVerifiedStage"] isEqual:@"none"] && [cut[@"cuts"] count] == 1);
    NSDictionary *only = [cut[@"cuts"] firstObject];
    CHECK([only[@"index"] isEqual:@0] && [only[@"time"] isEqual:@11.5] && fabs([only[@"timelineTime"] doubleValue] - 11.5) < 1e-9 &&
          [only[@"success"] isEqual:@NO] && [only[@"uncertain"] isEqual:@NO] && [only[@"error"] isEqual:bladeRefusal] &&
          !only[@"attempted"] && !only[@"attemptedChange"] && !only[@"warning"] && !only[@"selectionWarning"]);
    CHECK(host.blades == blades && !host.targets.count && !host.selectedItems.count && sameMark(host, original, originalObjects));
    CHECK(host.managerCalls == calls && !host.itemSets);

    // An adjusted range, with the playhead moved during the call, restores the earlier range and playhead.
    host.clampCalls = 1;
    host.during = ^(FixtureShareTimeline *h) { h.playhead = (SpliceKit_CMTime){7, 1, 1, 0}; };
    NSDictionary *clamped = SpliceKit_handleSetRange(@{@"startSeconds":@1, @"endSeconds":@2});
    CHECK([clamped[@"error"] isEqual:@"Range not confirmed. Prior selection restored"]);
    CHECK(host.managerCalls == calls + 2 && sameMark(host, original, originalObjects) && samePlayhead(host, 3) && host.seeks == 1);

    // A moved playhead alone also fails the request and is restored.
    host.during = ^(FixtureShareTimeline *h) { h.playhead = (SpliceKit_CMTime){8, 1, 1, 0}; };
    CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@1, @"endSeconds":@2})[@"error"]
           isEqual:@"Range not confirmed. Prior selection restored"]);
    CHECK(host.managerCalls == calls + 4 && sameMark(host, original, originalObjects) && samePlayhead(host, 3));

    // A refusal leaves the earlier range, which needs no second call.
    host.refuseMark = YES;
    CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@1, @"endSeconds":@2})[@"error"]
           isEqual:@"Range not confirmed. Prior selection restored"]);
    CHECK(host.managerCalls == calls + 5 && sameMark(host, original, originalObjects));
    host.refuseMark = NO;

    // When restoration is adjusted too, the reply says so.
    host.clampCalls = 2;
    CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@1, @"endSeconds":@2})[@"error"]
           isEqual:@"Range and restoration unconfirmed. Inspect the original project"]);
    CHECK(host.managerCalls == calls + 7 && !sameMark(host, original, originalObjects));

    // A compound clip opened during the call is never restored into.
    host.markRange = original;
    host.markObjects = originalObjects;
    host.during = ^(FixtureShareTimeline *h) { h.otherRoot = [NSObject new]; };
    CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@1, @"endSeconds":@2})[@"error"]
           isEqual:@"Range and restoration unconfirmed. Inspect the original project"]);
    CHECK(host.managerCalls == calls + 8 && !host.itemSets && SKEditSameItems(host.markObjects, @[a]));
    host.otherRoot = nil;

    // Restoration is confirmed against the manager's own record as well as the
    // entries. A stale mark the entries cannot show is reported, never "restored".
    host.markRange = original;
    host.markObjects = originalObjects;
    calls = host.managerCalls;
    host.clampCalls = 1;
    host.during = ^(FixtureShareTimeline *h) { h.extraMarks = @[selectionMark(13, 1, @[c])]; };
    CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@1, @"endSeconds":@2})[@"error"]
           isEqual:@"Range and restoration unconfirmed. Inspect the original project"]);
    CHECK(host.managerCalls == calls + 2 && sameMark(host, original, originalObjects) && !host.itemSets);
    // The same stale mark before a request makes the selection unverifiable, so nothing is sent.
    calls = host.managerCalls;
    CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@1, @"endSeconds":@2})[@"error"]
           isEqual:@"Cannot verify selection or range within this timeline"] && host.managerCalls == calls);
    // So does a mark that is not an exact range.
    FixtureSelection *rounded = selectionMark(1, 1, @[a]);
    CMTimeRange flagged = rounded.timeRange;
    flagged.start.flags |= kCMTimeFlags_HasBeenRounded;
    rounded.timeRange = flagged;
    host.extraMarks = @[rounded];
    CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@1, @"endSeconds":@2})[@"error"]
           isEqual:@"Cannot verify selection or range within this timeline"] && host.managerCalls == calls);
    host.extraMarks = nil;
    CHECK(sameMark(host, original, originalObjects) && !host.itemSets);

    // With selected clips and no range, a failed range restores those clips, unless the root changed.
    host.selectedItems = @[b];
    host.itemSets = 0;
    host.during = ^(FixtureShareTimeline *h) { h.otherRoot = [NSObject new]; };
    CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@1, @"endSeconds":@2})[@"error"]
           isEqual:@"Range and restoration unconfirmed. Inspect the original project"]);
    CHECK(!host.itemSets && host.markObjects.count);
    host.otherRoot = nil;
    host.selectedItems = @[b];
    host.itemSets = 0;
    host.clampCalls = 1;
    CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@1, @"endSeconds":@2})[@"error"]
           isEqual:@"Range not confirmed. Prior selection restored"]);
    CHECK(host.itemSets == 1 && !host.markRange && host.selectedItems.firstObject == b);

    // A written-back range that is numerically equal but flagged as rounded is not exact.
    host.itemSets = 0;
    host.flagCalls = 1;
    CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@1, @"endSeconds":@2})[@"error"]
           isEqual:@"Range not confirmed. Prior selection restored"]);
    CHECK(host.itemSets == 1 && !host.flagCalls && !host.markRange && host.selectedItems.firstObject == b);

    // Whole-clip entries, or one entry spanning two clips, do not confirm a range.
    host.fullPieces = YES;
    CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@1, @"endSeconds":@2})[@"error"]
           isEqual:@"Range not confirmed. Prior selection restored"]);
    host.fullPieces = NO;
    host.lonePiece = YES;
    CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@11, @"endSeconds":@13})[@"error"]
           isEqual:@"Range not confirmed. Prior selection restored"]);
    host.lonePiece = NO;
    CHECK(host.itemSets == 3 && !host.markRange && host.selectedItems.firstObject == b);
    host.selectedItems = @[];

    // An incompatible selection manager is never sent.
    calls = host.managerCalls;
    for (FixtureCountingManager *manager in @[[FixtureByValueManager new], [FixtureIntFlagManager new],
                                              [FixtureBlockObjectsManager new], [FixtureNoMarksManager new],
                                              [FixtureCountMarksManager new], [FixtureNoClearManager new],
                                              [FixtureIntMaskManager new]]) {
        host.manager = manager;
        CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@1, @"endSeconds":@2})[@"error"]
               isEqual:@"Range selection is unavailable in this timeline"]);
        CHECK(!manager.calls && !host.markRange);
    }
    host.manager = nil;

    // No selection manager, or a compound clip open in the timeline, is refused unchanged.
    CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@11, @"endSeconds":@13})[@"verified"] boolValue]);
    original = host.markRange;
    originalObjects = host.markObjects;
    calls = host.managerCalls;
    host.noManager = YES;
    CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@1, @"endSeconds":@2})[@"error"]
           isEqual:@"Range selection is unavailable in this timeline"] && sameMark(host, original, originalObjects));
    host.noManager = NO;
    host.otherRoot = [NSObject new];
    CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@1, @"endSeconds":@2})[@"error"]
           isEqual:@"Range selection is unavailable in this timeline"] && sameMark(host, original, originalObjects));
    host.otherRoot = nil;
    CHECK(host.managerCalls == calls);

    // A range on an object outside the primary storyline cannot be verified, so nothing changes.
    FigTimeRangeAndObject *foreign = [FigTimeRangeAndObject new];
    foreign.object = rangePiece(0, 12, 0);
    foreign.range = CMTimeRangeMake(CMTimeMake(100, 1), CMTimeMake(1, 1));
    host.foreign = @[foreign];
    CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@1, @"endSeconds":@2})[@"error"]
           isEqual:@"Cannot verify selection or range within this timeline"]);
    CHECK(host.managerCalls == calls);
    host.foreign = nil;

    // Clear Range clears it through clearSelection:, only on the active timeline.
    NSDictionary *clear = SpliceKit_handleTimelineAction(@{@"action":@"clearRange"});
    CHECK(!clear[@"error"] && host.clears == 1 && !host.markRange);
    CHECK(!SpliceKit_handleTimelineAction(@{@"action":@"setRangeStart"})[@"error"] && host.starts == 1);
    CHECK(!SpliceKit_handleTimelineAction(@{@"action":@"setRangeEnd"})[@"error"] && host.ends == 1);
    CHECK(!SpliceKit_handleTimelineAction(@{@"action":@"setSelectionEnd"})[@"error"] && host.ends == 2);
    host.missing = @"clearSelection:";
    CHECK([SpliceKit_handleTimelineAction(@{@"action":@"clearRange"})[@"error"] isEqual:@"No active timeline handles clearSelection:"]);
    host.missing = nil;
    timeline = nil;
    for (NSString *action in @[@"clearRange", @"setRangeStart", @"setRangeEnd", @"clearSelection"])
        CHECK([SpliceKit_handleTimelineAction(@{@"action":action})[@"error"] hasPrefix:@"No active timeline handles "]);
    timeline = host;
    CHECK(host.clears == 1 && host.starts == 1 && host.ends == 2 && !host.legacyMarks);

    // Snapping was on throughout and never on while a range was sent.
    CHECK(host.snapping && !host.snappedSends);

    // A range over a gap or transition is refused before anything is sent, whether
    // that row would report no entry or a valid one. An existing range over one
    // cannot be verified, so setRange changes nothing either.
    for (Class kind in @[FixtureRangeGap.class, FixtureRangeTransition.class]) {
        for (NSNumber *silent in @[@YES, @NO]) {
            FixtureRangeClip *middle = rangeRow(kind, 12, 3, 0);
            middle.silent = silent.boolValue;
            host = rangeHost(@[rangePiece(0, 12, 0), middle, rangePiece(15, 5, 0)]);
            CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@1, @"endSeconds":@2})[@"verified"] boolValue]);
            NSValue *kept = host.markRange;
            NSArray *keptObjects = host.markObjects;
            calls = host.managerCalls;
            for (NSArray *span in @[@[@11, @16], @[@12, @15], @[@13, @14], @[@14, @16], @[@11, @13]]) {
                CHECK([SpliceKit_handleSetRange(@{@"startSeconds":span[0], @"endSeconds":span[1]})[@"error"]
                       isEqual:@"A range that includes a gap or transition is not supported. Nothing changed"]);
            }
            CHECK(host.managerCalls == calls && sameMark(host, kept, keptObjects) && !host.seeks && !host.itemSets);
            // Touching it only at an edge is an ordinary clip range.
            CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@15, @"endSeconds":@16})[@"verified"] boolValue]);
            CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@11, @"endSeconds":@12})[@"verified"] boolValue]);
            host.markRange = [NSValue valueWithCMTimeRange:CMTimeRangeMake(CMTimeMake(11, 1), CMTimeMake(5, 1))];
            host.markObjects = host.clips;
            CHECK(host.selectedRangesOrItems.count == (silent.boolValue ? 2 : 3));
            calls = host.managerCalls;
            CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@1, @"endSeconds":@2})[@"error"]
                   isEqual:@"Cannot verify selection or range within this timeline"] && host.managerCalls == calls);

            // An existing mark that starts, ends or lies wholly in that row: the
            // entries alone may show only the clip part, or nothing. The manager
            // keeps the whole mark, so the selection cannot be established and
            // nothing is sent, even with a manager that would adjust the range.
            id leftClip = host.clips[0], rightClip = host.clips[2];
            for (NSArray *prior in @[@[@13, @3, @[middle, rightClip]], @[@11, @2, @[leftClip, middle]],
                                     @[@13, @1, @[middle]]]) {
                host.markRange = [NSValue valueWithCMTimeRange:CMTimeRangeMake(CMTimeMake([prior[0] intValue], 1),
                                                                               CMTimeMake([prior[1] intValue], 1))];
                host.markObjects = prior[2];
                NSValue *before = host.markRange;
                NSArray *beforeObjects = host.markObjects;
                calls = host.managerCalls;
                NSUInteger sets = host.itemSets;
                host.clampCalls = 1;
                NSDictionary *refused = SpliceKit_handleSetRange(@{@"startSeconds":@1, @"endSeconds":@2});
                CHECK([refused isEqual:@{@"error":@"Cannot verify selection or range within this timeline"}]);
                CHECK(host.managerCalls == calls && host.clampCalls == 1 && host.itemSets == sets && !host.seeks &&
                      sameMark(host, before, beforeObjects));
                host.clampCalls = 0;
            }
        }
    }

    // A row whose class name says nothing but whose isGap or isTransition says
    // YES (a stack whose active variant is a gap) is refused the same way.
    for (NSString *signal in @[@"gap", @"transition"]) {
        FixtureRangeClip *middle = rangePiece(12, 3, 0);
        if ([signal isEqual:@"gap"]) middle.gapSignal = YES; else middle.transitionSignal = YES;
        host = rangeHost(@[rangePiece(0, 12, 0), middle, rangePiece(15, 5, 0)]);
        CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@11, @"endSeconds":@12})[@"verified"] boolValue]);
        calls = host.managerCalls;
        NSValue *kept = host.markRange;
        for (NSArray *span in @[@[@11, @16], @[@13, @14], @[@14, @16]])
            CHECK([SpliceKit_handleSetRange(@{@"startSeconds":span[0], @"endSeconds":span[1]})[@"error"]
                   isEqual:@"A range that includes a gap or transition is not supported. Nothing changed"]);
        CHECK(host.managerCalls == calls && [host.markRange isEqual:kept] && !host.seeks && !host.itemSets);
        middle.gapSignal = middle.transitionSignal = NO;
        CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@11, @"endSeconds":@16})[@"verified"] boolValue]);
    }

    // Endpoints snap to whole frames counted from the first clip and compare in
    // exact time: three 1001/30000 frames end exactly at 0.1001 seconds.
    host = rangeHost(@[rangePiece(0, 0.1001, 0), rangePiece(0.1001, 0.1001, 0)]);
    host.scale = 30000;
    host.frame = (SpliceKit_CMTime){1001, 30000, 1, 0};
    for (NSNumber *end in @[@0.1001, @(3 * (1001.0 / 30000)), @0.2002]) {
        NSDictionary *ntsc = SpliceKit_handleSetRange(@{@"startSeconds":@0, @"endSeconds":end});
        CHECK([ntsc[@"verified"] boolValue] && [ntsc[@"endTime"][@"timescale"] intValue] == 30000);
        CHECK([ntsc[@"endTime"][@"value"] longLongValue] == llround(end.doubleValue / (1001.0 / 30000)) * 1001);
    }
    CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@0, @"endSeconds":@(0.2002 + 0.4 * 1001 / 30000)})[@"verified"] boolValue]);
    calls = host.managerCalls;
    CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@0, @"endSeconds":@(0.2002 + 0.6 * 1001 / 30000)})[@"error"]
           isEqual:@"Cannot verify selection or range within this timeline"] && host.managerCalls == calls);

    // A project that starts at one hour keeps its timecode.
    host = rangeHost(@[rangePiece(3600, 0.1001, 0), rangePiece(3600.1001, 0.1001, 0)]);
    host.scale = 30000;
    host.frame = (SpliceKit_CMTime){1001, 30000, 1, 0};
    NSDictionary *hour = SpliceKit_handleSetRange(@{@"startSeconds":@(3600 + 1001.0 / 30000), @"endSeconds":@3600.2002});
    CHECK([hour[@"verified"] boolValue] && [hour[@"startTime"][@"value"] longLongValue] == 3600LL * 30000 + 1001);
    CHECK([hour[@"endTime"][@"value"] longLongValue] == 3600LL * 30000 + 6006 && host.markObjects.count == 2);
    CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@(3600 - 0.4 * 1001 / 30000), @"endSeconds":@3600.1001})[@"verified"] boolValue]);
    CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@(3600 - 0.6 * 1001 / 30000), @"endSeconds":@3600.1001})[@"error"]
           isEqual:@"Cannot verify selection or range within this timeline"]);
    CHECK(host.snapping && !host.snappedSends);
    puts("PASS ranges select primary clips through the selection manager's pointer and BOOL, read back exact pieces in project time, refuse edits, restore and clear");
}

// Final Cut Pro snaps a range a frame inside a clip to the clip's edges while
// snapping is on, and selecting items leaves a range mark behind (13.0.1, 461052).
static void checkRangeSnapping(void) {
    FixtureShareTimeline *host = rangeHost(@[rangePiece(0, 2, 0), rangePiece(2, 6, 0), rangePiece(8, 2, 0)]);
    id middle = host.clips[1];
    host.keepMarkOnItems = YES;
    CMTimeRange inset = CMTimeRangeMake(CMTimeMake(49, 24), CMTimeMake(142, 24));

    // The fixture snaps as Final Cut Pro does when a range is sent with snapping on.
    CMTimeRange sentRange = inset;
    [host selectTimeRange:&sentRange withObjects:@[middle] byExtendingSelection:NO];
    CHECK(CMTimeRangeEqual(sentRange, CMTimeRangeMake(CMTimeMake(2, 1), CMTimeMake(6, 1))) && host.snappedSends == 1);
    host.markRange = nil;
    host.markObjects = nil;
    host.snappedSends = 0;
    host.managerCalls = 0;

    // setRange holds snapping off for the call, so the inset range is kept, and turns it back on.
    NSDictionary *kept = SpliceKit_handleSetRange(@{@"startSeconds":@(2 + 1.0 / 24), @"endSeconds":@(8 - 1.0 / 24)});
    CHECK([kept[@"verified"] boolValue] && [kept[@"startTime"][@"value"] longLongValue] == 49 &&
          [kept[@"endTime"][@"value"] longLongValue] == 191 && [kept[@"endTime"][@"timescale"] intValue] == 24);
    CHECK(sameMark(host, [NSValue valueWithCMTimeRange:inset], @[middle]) && host.managerCalls == 1);
    CHECK(host.snapping && !host.snappedSends && host.snapWrites == 2 && !host.rangeClears && !host.seeks);

    // With snapping already off nothing is written.
    host.snapping = NO;
    CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@3, @"endSeconds":@4})[@"verified"] boolValue]);
    CHECK(!host.snapping && host.snapWrites == 2 && host.managerCalls == 2);
    CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@(2 + 1.0 / 24), @"endSeconds":@(8 - 1.0 / 24)})[@"verified"] boolValue]);
    host.snapping = YES;

    // A failed range restores the earlier range with snapping still off, then snapping.
    host.clampCalls = 1;
    CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@3, @"endSeconds":@4})[@"error"]
           isEqual:@"Range not confirmed. Prior selection restored"]);
    CHECK(sameMark(host, [NSValue valueWithCMTimeRange:inset], @[middle]) && host.managerCalls == 5);
    CHECK(host.snapping && !host.snappedSends && host.snapWrites == 4 && !host.rangeClears);

    // Snapping that cannot be turned off is restored, and nothing is sent.
    host.stuckSnapping = YES;
    CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@3, @"endSeconds":@4})[@"error"]
           isEqual:@"Range selection is unavailable in this timeline"]);
    CHECK(host.snapping && host.managerCalls == 5 && host.snapWrites == 5 &&
          sameMark(host, [NSValue valueWithCMTimeRange:inset], @[middle]));
    host.stuckSnapping = NO;

    // Snapping that cannot be turned back on is reported, even after a confirmed range.
    host.afterSend = ^(FixtureShareTimeline *h) { h.stuckSnapping = YES; };
    CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@3, @"endSeconds":@4})
           isEqual:@{@"error":@"Snapping not restored. Inspect snapping and the range in the original project"}]);
    CHECK(!host.snapping && host.managerCalls == 6 && host.snapWrites == 7);
    host.stuckSnapping = NO;
    host.snapping = YES;

    // Without exact snapping accessors, or a way to clear a range, nothing is sent.
    for (NSString *missing in @[@"snappingEnabled", @"setSnappingEnabled:", @"selectedObjectsForSelectionMask:",
                                @"deselectObjects:selectionMask:"]) {
        host.missing = missing;
        NSUInteger writes = host.snapWrites;
        CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@(2 + 1.0 / 24), @"endSeconds":@(8 - 1.0 / 24)})[@"error"]
               isEqual:@"Range selection is unavailable in this timeline"]);
        CHECK(host.managerCalls == 6 && host.snapWrites == writes && host.snapping);
    }
    host.missing = nil;

    // With no earlier range, a failed range is cleared through the manager before
    // the items come back. Selecting the items alone would leave the mark.
    for (NSArray *items in @[@[], @[middle]]) {
        host.markRange = nil;
        host.markObjects = nil;
        host.keepMarkOnItems = NO;
        host.selectedItems = items;
        host.keepMarkOnItems = YES;
        NSUInteger clears = host.rangeClears, sets = host.itemSets;
        host.clampCalls = 1;
        CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@(2 + 1.0 / 24), @"endSeconds":@(8 - 1.0 / 24)})[@"error"]
               isEqual:@"Range not confirmed. Prior selection restored"]);
        CHECK(!host.markRange && !host.markObjects && host.rangeClears == clears + 1 && host.itemSets == sets + 1);
        CHECK(SKEditSameItems(host.selectedItems, items) && host.snapping && !host.snappedSends);

        // A mark the manager will not clear is reported, never "restored".
        host.ignoreClear = YES;
        host.clampCalls = 1;
        CHECK([SpliceKit_handleSetRange(@{@"startSeconds":@(2 + 1.0 / 24), @"endSeconds":@(8 - 1.0 / 24)})[@"error"]
               isEqual:@"Range and restoration unconfirmed. Inspect the original project"]);
        CHECK(host.markRange && host.rangeClears == clears + 2 && host.itemSets == sets + 1 && host.snapping);
        host.ignoreClear = NO;
        host.markRange = nil;
        host.markObjects = nil;
    }
    CHECK(host.snapping && !host.snappedSends && !host.seeks);
    puts("PASS setRange holds snapping off and restores it, and clears a range mark before restoring a selection without one");
}

static void checkExportCleanup(void) {
    CHECK(SpliceKit_handleBatchExport(@{@"scope":@"unrecognized"})[@"error"]);
    CMTimeRange mixed = CMTimeRangeMake(CMTimeMake(5, 1), CMTimeMake(1001, 24000));
    NSDictionary *times = SpliceKit_exportTimes(mixed);
    CHECK([times[@"endTime"][@"value"] longLongValue] == 121001 && [times[@"endTime"][@"timescale"] intValue] == 24000);

    checkRangeSelection();
    checkRangeSnapping();
    NSDictionary *mark = @{@"startSeconds":@1, @"endSeconds":@2};
    FixtureShareTimeline *host = [FixtureShareTimeline new];
    timeline = host;
    host.clips = @[rangePiece(0, 12, 0), rangePiece(12, 3, 20)];
    host.selectedItems = @[host.clips.lastObject];
    host.playhead = (SpliceKit_CMTime){3, 1, 1, 0};
    host.shareHelper = [FFSequenceExporter new];
    host.mediaIdentifier = @"same";
    host.ignoreMark = YES;
    CHECK(SpliceKit_handleSetRange(mark)[@"error"] && !host.markRange);
    host.ignoreMark = NO;
    host.selectedItems = @[host.clips.lastObject];
    CHECK([SpliceKit_handleSetRange(mark)[@"verified"] boolValue]);
    NSValue *range = host.markRange;
    NSArray *rangeObjects = host.markObjects;
    CHECK(onlyRange(host).object == host.clips.firstObject && onlyRange(host) != onlyRange(host));
    CHECK(CMTimeRangeEqual(onlyRange(host).range, CMTimeRangeMake(CMTimeMake(101, 1), CMTimeMake(1, 1))));
    CHECK(host.selectedItems.firstObject == host.clips.lastObject);

    FFShareDestination *destination = [FFShareDestination new];
    destination.action = @"original";
    fixtureDestination = destination;
    SEL panel = @selector(showSharePanelWithSources:destination:destinationURL:parentWindow:);
    IMP original = [host.shareHelper methodForSelector:panel];
    NSString *folder = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    CHECK([NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:NO attributes:nil error:nil]);
    NSString *existing = [folder stringByAppendingPathComponent:@"Untitled.mp4"];
    CHECK([@"protected" writeToFile:existing atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    for (NSString *mode in @[@"throw", @"ignoredShare", @"missing", @"ignored", @"wrongOutput", @"switch",
                             @"wrongProject", @"detached", @"otherLibrary", @"conflict", @"ignoredRange", @"partial", @"ok"]) {
        shareMode = mode;
        host.otherSequence = nil;
        queueCalls = 0;
        NSDictionary *result = SpliceKit_handleBatchExport(@{@"folder":folder});
        BOOL success = [mode isEqual:@"ok"], partial = [mode isEqual:@"partial"];
        CHECK(queueCalls == (success ? 2 : partial ? 1 : 0));
        CHECK([result[@"status"] isEqual:(success ? @"queued" : partial ? @"partial" : @"error")]);
        CHECK(![result[@"queueConfirmed"] boolValue] && [result[@"exported"] unsignedIntegerValue] == queueCalls);
        if (queueCalls) CHECK([result[@"clips"][0][@"files"][0] hasSuffix:@"/Untitled 2.mp4"]);
        if (partial) CHECK([result[@"failedIndex"] isEqual:@1] && [result[@"completedIndices"] isEqual:@[@0]]);
        CHECK(!sBatchShare && [destination.action isEqual:@"original"] && [host.shareHelper methodForSelector:panel] == original);
        CHECK(sameMark(host, range, rangeObjects) && host.selectedItems.firstObject == host.clips.lastObject && !host.seeks);
    }
    for (NSString *mode in @[@"cancel", @"late", @"expiredPanel", @"expireAfterFirst", @"expireAfterSecond", @"lostReceipt", @"ok"]) {
        shareMode = mode;
        queueCalls = 0;
        FixtureShareRequest *request = [FixtureShareRequest new];
        request.chosen = [NSURL fileURLWithPath:folder isDirectory:YES];
        requestDuringShare = request;
        NSDictionary *report = SpliceKit_batchShare([FixtureEdit capture], @"all", nil, request);
        if ([mode hasPrefix:@"expireAfter"]) {
            NSUInteger expected = [mode isEqual:@"expireAfterFirst"] ? 1 : 2;
            CHECK(queueCalls == expected && [report[@"status"] isEqual:@"partial"]);
            CHECK([report[@"exported"] isEqual:@(expected)] && [report[@"failedIndex"] isEqual:@(expected - 1)]);
            CHECK([report[@"uncertainIndices"] isEqual:@[@(expected - 1)]]);
            CHECK([report[@"skippedIndices"] isEqual:(expected == 1 ? @[@1] : @[])]);
        } else if ([mode isEqual:@"lostReceipt"]) {
            CHECK(queueCalls == 1 && [report[@"status"] isEqual:@"partial"] && [report[@"clips"][0][@"uncertain"] boolValue]);
        } else if ([mode isEqual:@"ok"]) CHECK(queueCalls == 2 && [report[@"status"] isEqual:@"queued"]);
        else CHECK(!queueCalls && (report[@"error"] || [report[@"status"] isEqual:@"cancelled"] ||
                                   [report[@"status"] isEqual:@"error"]));
        if ([mode isEqual:@"expiredPanel"]) CHECK(![report[@"attemptedIndices"] count]);
        if ([mode isEqual:@"ok"]) CHECK([report[@"attemptedIndices"] isEqual:@[@0,@1]] &&
            ![report[@"uncertainIndices"] count] && ![report[@"skippedIndices"] count]);
        requestDuringShare = nil;
    }
    queueCalls = 0;
    timeoutMain = YES;
    CHECK(SpliceKit_handleBatchExport(@{@"folder":folder})[@"error"]);
    timeoutMain = NO;
    deferredMain();
    deferredMain = nil;
    CHECK(!queueCalls && !sBatchShare && sameMark(host, range, rangeObjects));
    CHECK([[NSString stringWithContentsOfFile:existing encoding:NSUTF8StringEncoding error:nil] isEqual:@"protected"]);
    CHECK([NSFileManager.defaultManager removeItemAtPath:folder error:nil]);
    puts("PASS verified ranges, mixed-rate ends, selection, all target URLs, MP4 collision and partial submission");
}
