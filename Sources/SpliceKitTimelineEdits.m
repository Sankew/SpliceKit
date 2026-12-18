#import "SpliceKitTimelineEdits.h"
#import "SpliceKit.h"
#import <objc/message.h>
#import <AVFoundation/AVFoundation.h>

#if defined(__x86_64__)
#define SK_EDIT_STRET objc_msgSend_stret
#else
#define SK_EDIT_STRET objc_msgSend
#endif

// Check private getter ABIs before asking for a struct or treating a return
// value as a retained object. An unknown host representation is unavailable.
id SKEditObject(id obj, NSString *key) {
    SEL sel = NSSelectorFromString(key);
    if (![obj respondsToSelector:sel]) return nil;
    NSMethodSignature *sig = [obj methodSignatureForSelector:sel];
    if (!sig || sig.numberOfArguments != 2 || sig.methodReturnType[0] != '@') return nil;
    return ((id (*)(id, SEL))objc_msgSend)(obj, sel);
}

CMTime SKEditTime(id obj, NSString *key) {
    SEL sel = NSSelectorFromString(key);
    if (![obj respondsToSelector:sel] || [obj methodSignatureForSelector:sel].methodReturnLength != sizeof(CMTime))
        return kCMTimeInvalid;
    CMTime t = ((CMTime (*)(id, SEL))SK_EDIT_STRET)(obj, sel);
    return CMTIME_IS_NUMERIC(t) && t.timescale > 0 && !t.epoch ? t : kCMTimeInvalid;
}

CMTimeRange SKEditRange(id obj, NSString *key) {
    SEL sel = NSSelectorFromString(key);
    if (![obj respondsToSelector:sel] || [obj methodSignatureForSelector:sel].methodReturnLength != sizeof(CMTimeRange))
        return kCMTimeRangeInvalid;
    return ((CMTimeRange (*)(id, SEL))SK_EDIT_STRET)(obj, sel);
}

static BOOL SKEditNumericRange(CMTimeRange r) {
    return CMTIME_IS_NUMERIC(r.start) && !r.start.epoch && r.start.timescale > 0 &&
           CMTIME_IS_NUMERIC(r.duration) && !r.duration.epoch && r.duration.timescale > 0 && r.duration.value > 0;
}

BOOL SKEditActive(id timeline, id sequence) {
    return timeline && sequence && SpliceKit_getActiveTimelineModule() == timeline &&
           SKEditObject(timeline, @"sequence") == sequence;
}

static NSArray *SKEditArray(id value) {
    if ([value isKindOfClass:NSSet.class]) return [value allObjects];
    return [value isKindOfClass:NSArray.class] ? [value copy] : nil;
}

NSArray *SKEditSelection(id timeline) {
    SEL sel = NSSelectorFromString(@"selectedItems:includeItemBeforePlayheadIfLast:");
    if ([timeline respondsToSelector:sel])
        return SKEditArray(((id (*)(id, SEL, BOOL, BOOL))objc_msgSend)(timeline, sel, NO, NO));
    return SKEditArray(SKEditObject(timeline, @"selectedItems"));
}

BOOL SKEditSameItems(NSArray *a, NSArray *b) {
    if (!a || !b || a.count != b.count) return NO;
    for (id item in a) if ([b indexOfObjectIdenticalTo:item] == NSNotFound) return NO;
    return YES;
}

BOOL SKEditSeek(id timeline, id sequence, CMTime target, CMTime *actual) {
    SEL setter = @selector(setPlayheadTime:);
    if (!CMTIME_IS_NUMERIC(target) || target.timescale <= 0 || target.epoch ||
        ![timeline respondsToSelector:setter] || ![timeline respondsToSelector:@selector(playheadTime)] ||
        !SKEditActive(timeline, sequence)) return NO;
    ((void (*)(id, SEL, CMTime))objc_msgSend)(timeline, setter, target);
    if (!SKEditActive(timeline, sequence)) return NO;
    CMTime live = SKEditTime(timeline, @"playheadTime");
    if (!CMTIME_IS_NUMERIC(live) || !SKEditActive(timeline, sequence)) return NO;
    if (CMTimeCompare(live, target)) {
        // Free seeks can snap to the nearest project frame. Edit callers
        // pass an already aligned target and require that exact tick.
        CMTime frame = SKEditTime(sequence, @"frameDuration");
        if (!actual || frame.value <= 0 || frame.timescale != target.timescale) return NO;
        double snapped = round((double)target.value / frame.value) * frame.value;
        if (fabs(snapped) >= 0x1p63 || CMTimeCompare(live, CMTimeMake((int64_t)snapped, frame.timescale))) return NO;
    }
    if (actual) *actual = live;
    return YES;
}

// Diagnostics survive JSON-RPC framing. A top-level "error" string there
// would drop the per-item results, including already submitted operations.
NSDictionary *SKBatchSummary(NSArray *entries, NSUInteger count, NSString *successStatus) {
    NSMutableIndexSet *pending = [NSMutableIndexSet indexSetWithIndexesInRange:NSMakeRange(0, count)];
    NSMutableArray *done = [NSMutableArray array], *skipped = [NSMutableArray array];
    NSDictionary *failure = nil;
    BOOL changed = NO;
    for (NSDictionary *entry in entries) {
        NSNumber *index = entry[@"index"];
        [pending removeIndex:index.unsignedIntegerValue];
        if ([entry[@"success"] boolValue]) changed = YES;
        if (entry[@"warning"] || entry[@"error"] || ![entry[@"success"] boolValue]) {
            if (!failure) failure = entry;
        } else [done addObject:index];
    }
    [pending enumerateIndexesUsingBlock:^(NSUInteger idx, BOOL *stop) { [skipped addObject:@(idx)]; }];
    NSMutableDictionary *summary = [@{@"completedIndices":done, @"skippedIndices":skipped,
        @"status": done.count == count ? successStatus : (changed ? @"partial" : @"error")} mutableCopy];
    if (failure || skipped.count) {
        summary[@"failedIndex"] = failure[@"index"] ?: skipped.firstObject;
        summary[@"lastError"] = failure[@"error"] ?: failure[@"warning"] ?: @"Batch stopped";
    }
    return summary;
}

static const double SKEditEpsilon = 1e-7;

static BOOL SKEditClose(double a, double b) {
    return isfinite(a) && isfinite(b) && fabs(a - b) < SKEditEpsilon;
}

static BOOL SKEditSameRow(NSDictionary *a, NSDictionary *b, double shift) {
    if (a[@"item"] != b[@"item"] || ![a[@"source"] isEqual:b[@"source"]]) return NO;
    return SKEditClose([a[@"start"] doubleValue] + shift, [b[@"start"] doubleValue]) &&
           SKEditClose([a[@"end"] doubleValue] + shift, [b[@"end"] doubleValue]);
}

static BOOL SKEditPiece(NSDictionary *piece, NSDictionary *whole, double start, double end) {
    if (!SKEditClose([piece[@"start"] doubleValue], start) || !SKEditClose([piece[@"end"] doubleValue], end))
        return NO;
    NSDictionary *a = piece[@"source"], *b = whole[@"source"];
    if (![a[@"class"] isEqual:b[@"class"]] || ![a[@"lane"] isEqual:b[@"lane"]]) return NO;
    if (b[@"path"] && ![a[@"path"] isEqual:b[@"path"]]) return NO;
    if (![b[@"linear"] boolValue]) return YES; // Ordinary blade, no source-time translation.
    return [a[@"linear"] boolValue] &&
           SKEditClose([a[@"trim"] doubleValue], [b[@"trim"] doubleValue] + (start - [whole[@"start"] doubleValue]));
}

static NSDictionary *SKEditSource(id item, CMTime duration) {
    NSString *cls = NSStringFromClass([item class]);
    NSMutableDictionary *source = [@{@"class":cls} mutableCopy];
    if ([item respondsToSelector:@selector(anchoredLane)])
        source[@"lane"] = @(((NSInteger (*)(id, SEL))objc_msgSend)(item, @selector(anchoredLane)));
    id media = SKEditObject(item, @"media");
    NSURL *url = SKEditObject(SKEditObject(media, @"originalMediaRep"), @"fileURL");
    if ([url isKindOfClass:NSURL.class] && url.isFileURL) source[@"path"] = url.path;
    CMTimeRange clipped = SKEditRange(item, @"clippedRange");
    CMTimeRange full = SKEditRange(item, @"mediaRange");
    if (SKEditNumericRange(clipped)) source[@"clipped"] = [NSValue valueWithCMTimeRange:clipped];
    if (SKEditNumericRange(full)) source[@"full"] = [NSValue valueWithCMTimeRange:full];
    return [source copy];
}

@implementation SpliceKitEditSession

+ (instancetype)capture {
    @try {
        SpliceKitEditSession *edit = [self new];
        edit->_timeline = SpliceKit_getActiveTimelineModule();
        edit->_sequence = SKEditObject(edit.timeline, @"sequence");
        edit->_primary = SKEditObject(edit.sequence, @"primaryObject");
        edit->_frame = SKEditTime(edit.sequence, @"frameDuration");
        if (!edit.primary || !CMTIME_IS_NUMERIC(edit.frame) || edit.frame.value <= 0) return nil;
        edit->_rows = [edit readRows];
        if (!edit.rows.count) return nil;
        edit->_origin = [edit.rows.firstObject[@"start"] doubleValue];
        return edit;
    } @catch (NSException *e) { return nil; }
}

- (BOOL)active {
    return SKEditActive(_timeline, _sequence) && SKEditObject(_sequence, @"primaryObject") == _primary &&
           CMTimeCompare(SKEditTime(_sequence, @"frameDuration"), _frame) == 0;
}

- (NSArray *)readRows {
    if (![self active]) return nil;
    NSArray *items = SKEditObject(_primary, @"containedItems");
    SEL rangeSel = NSSelectorFromString(@"effectiveRangeOfObject:");
    if (![items isKindOfClass:NSArray.class] || ![_primary respondsToSelector:rangeSel]) return nil;
    NSMutableArray *rows = [NSMutableArray arrayWithCapacity:items.count];
    for (id item in [items copy]) {
        CMTimeRange range = ((CMTimeRange (*)(id, SEL, id))SK_EDIT_STRET)(_primary, rangeSel, item);
        if (!SKEditNumericRange(range)) return nil;
        CMTime end = CMTimeRangeGetEnd(range);
        if (!CMTIME_IS_NUMERIC(end) || (end.flags & kCMTimeFlags_HasBeenRounded)) return nil;
        [rows addObject:@{@"item":item, @"range":[NSValue valueWithCMTimeRange:range],
            @"start":@(CMTimeGetSeconds(range.start)), @"end":@(CMTimeGetSeconds(end)),
            @"source":SKEditSource(item, range.duration)}];
    }
    return [self active] ? [rows copy] : nil;
}

- (BOOL)matches {
    @try {
        NSArray *now = [self readRows];
        if (!now || now.count != _rows.count) return NO;
        for (NSUInteger i = 0; i < now.count; ++i)
            if (!SKEditSameRow(_rows[i], now[i], 0)) return NO;
        return YES;
    } @catch (NSException *e) { return NO; }
}

- (double)align:(double)seconds direction:(NSInteger)direction {
    double step = CMTimeGetSeconds(_frame);
    double frames = (seconds - _origin) / step;
    if (!isfinite(frames)) return NAN;
    double n = direction > 0 ? ceil(frames - SKEditEpsilon) :
               direction < 0 ? floor(frames + SKEditEpsilon) : round(frames);
    return _origin + n * step;
}

- (NSDictionary *)rowAt:(double)time {
    NSDictionary *found = nil;
    for (NSDictionary *row in _rows) {
        if (time < [row[@"start"] doubleValue] || time >= [row[@"end"] doubleValue] ||
            [row[@"source"][@"class"] containsString:@"Transition"]) continue;
        if (found) return nil;
        found = row;
    }
    return found;
}

- (BOOL)seek:(double)time {
    if (!isfinite(time) || fabs(time) * _frame.timescale >= 0x1p63) return NO;
    CMTime tick = CMTimeMake(llround(time * _frame.timescale), _frame.timescale);
    return SKEditClose(time, CMTimeGetSeconds(tick)) && [self active] && SKEditSeek(_timeline, _sequence, tick, NULL);
}

- (BOOL)selectionIsItems:(NSArray *)items {
    if (!SKEditSameItems(items, SKEditSelection(_timeline))) return NO;
    if (![_timeline respondsToSelector:@selector(selectedRangesOrItems)]) return YES;
    return SKEditSameItems(items, SKEditArray(SKEditObject(_timeline, @"selectedRangesOrItems")));
}

- (BOOL)at:(double)time selected:(NSArray *)items {
    return [self matches] && [self selectionIsItems:items] &&
           SKEditClose(time, CMTimeGetSeconds(SKEditTime(_timeline, @"playheadTime"))) && [self active];
}

- (BOOL)setItems:(NSArray *)items {
    SEL set = @selector(setSelectedItems:);
    if (![self active] || ![_timeline respondsToSelector:set]) return NO;
    ((void (*)(id, SEL, id))objc_msgSend)(_timeline, set, items);
    return [self active] && SKEditSameItems(items, SKEditSelection(_timeline));
}

- (NSString *)selectAt:(double)time {
    NSDictionary *row = [self rowAt:time];
    SEL select = @selector(selectClipAtPlayhead:);
    if (!row || ![_timeline respondsToSelector:select] || ![self matches] || ![self seek:time])
        return @"Cannot confirm selection position";
    ((void (*)(id, SEL, id))objc_msgSend)(_timeline, select, nil);
    return [self at:time selected:@[row[@"item"]]] ? nil : @"Clip selection was not confirmed";
}

// Select the intended primary clip directly. A previous connected selection
// must never redirect blade:. Confirm both new boundaries and the rest of the
// spine before accepting the new revision for subsequent work.
- (NSString *)bladeAt:(double)time {
    NSDictionary *row = [self rowAt:time];
    SEL blade = @selector(blade:);
    if (!row || time <= [row[@"start"] doubleValue] || ![row[@"source"][@"lane"] isEqual:@0])
        return @"No unique primary clip to split at this frame";
    NSArray *previous = SKEditSelection(_timeline);
    if (![self selectionIsItems:previous] || ![_timeline respondsToSelector:blade] ||
        ![_timeline respondsToSelector:@selector(setSelectedItems:)] || ![self matches] || ![self seek:time])
        return @"Cannot confirm blade position on the original timeline";
    @try {
        NSArray *target = @[row[@"item"]];
        if (![self setItems:target] || ![self at:time selected:target]) return @"Blade target was not confirmed";
        ((void (*)(id, SEL, id))objc_msgSend)(_timeline, blade, nil);
        NSArray *after = [self readRows];
        NSUInteger index = [_rows indexOfObjectIdenticalTo:row];
        if (after.count != _rows.count + 1 ||
            !SKEditPiece(after[index], row, [row[@"start"] doubleValue], time) ||
            !SKEditPiece(after[index + 1], row, time, [row[@"end"] doubleValue]))
            return @"Split not confirmed. Inspect the timeline before retrying";
        for (NSUInteger i = 0; i < _rows.count; ++i)
            if (i != index && !SKEditSameRow(_rows[i], after[i + (i > index)], 0))
                return @"Another item changed during the split";
        _rows = after;
    } @finally {
        if ([self active]) {
            NSArray *live = SKEditObject(_primary, @"containedItems");
            NSMutableArray *surviving = [NSMutableArray array];
            for (id item in previous)
                if (item != row[@"item"] || (live && [live indexOfObjectIdenticalTo:item] != NSNotFound))
                    [surviving addObject:item];
            [self setItems:surviving];
        }
    }
    return nil;
}
@end
