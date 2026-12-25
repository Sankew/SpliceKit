#import "SpliceKitTimelineEdits.h"
#import "SpliceKit.h"
#import <objc/message.h>
#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#include <math.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/mount.h>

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
    if ([value isKindOfClass:NSOrderedSet.class]) return [value array];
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
    NSMutableArray *remaining = [b mutableCopy];
    for (id item in a) {
        NSUInteger index = [remaining indexOfObjectIdenticalTo:item];
        if (index == NSNotFound) return NO;
        [remaining removeObjectAtIndex:index];
    }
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
    NSMutableArray *attempted = [NSMutableArray array], *uncertain = [NSMutableArray array];
    NSDictionary *failure = nil;
    BOOL changed = NO;
    for (NSDictionary *entry in entries) {
        NSNumber *index = entry[@"index"];
        [pending removeIndex:index.unsignedIntegerValue];
        if ([entry[@"success"] boolValue] || [entry[@"attempted"] boolValue] || [entry[@"uncertain"] boolValue])
            [attempted addObject:index];
        if ([entry[@"uncertain"] boolValue]) [uncertain addObject:index];
        if ([entry[@"success"] boolValue] || [entry[@"uncertain"] boolValue]) changed = YES;
        if (entry[@"warning"] || entry[@"error"] || ![entry[@"success"] boolValue]) {
            if (!failure) failure = entry;
        } else [done addObject:index];
    }
    [pending enumerateIndexesUsingBlock:^(NSUInteger idx, BOOL *stop) { [skipped addObject:@(idx)]; }];
    NSMutableDictionary *summary = [@{@"completedIndices":done, @"skippedIndices":skipped,
        @"attemptedIndices":attempted, @"uncertainIndices":uncertain,
        @"status": done.count == count ? successStatus : (changed ? @"partial" : @"error")} mutableCopy];
    if (failure || skipped.count) {
        summary[@"failedIndex"] = failure[@"index"] ?: skipped.firstObject;
        if (failure[@"attemptedChange"]) summary[@"attemptedChange"] = failure[@"attemptedChange"];
        if (uncertain.count) summary[@"uncertain"] = @YES;
        summary[@"lastError"] = failure[@"error"] ?: failure[@"warning"] ?: @"Batch stopped";
    }
    return summary;
}

static const double SKEditEpsilon = 1e-7;

static BOOL SKEditClose(double a, double b) {
    return isfinite(a) && isfinite(b) && fabs(a - b) < SKEditEpsilon;
}

static BOOL SKEditSameRow(NSDictionary *a, NSDictionary *b, double shift) {
    if (a[@"item"] != b[@"item"] || a[@"media"] != b[@"media"] ||
        ![a[@"source"] isEqual:b[@"source"]]) return NO;
    return SKEditClose([a[@"start"] doubleValue] + shift, [b[@"start"] doubleValue]) &&
           SKEditClose([a[@"end"] doubleValue] + shift, [b[@"end"] doubleValue]);
}

static BOOL SKEditPiece(NSDictionary *piece, NSDictionary *whole, double start, double end) {
    if (!SKEditClose([piece[@"start"] doubleValue], start) || !SKEditClose([piece[@"end"] doubleValue], end))
        return NO;
    NSDictionary *a = piece[@"source"], *b = whole[@"source"];
    if (![a[@"class"] isEqual:b[@"class"]] || ![a[@"lane"] isEqual:b[@"lane"]]) return NO;
    if (b[@"path"] && (![a[@"path"] isEqual:b[@"path"]] || ![a[@"file"] isEqual:b[@"file"]])) return NO;
    if (![b[@"linear"] boolValue]) return YES; // Ordinary blade, no source-time translation.
    return [a[@"linear"] boolValue] &&
           SKEditClose([a[@"trim"] doubleValue], [b[@"trim"] doubleValue] + (start - [whole[@"start"] doubleValue]));
}

static BOOL SKEditNoChildren(id object, NSString *key, BOOL required) {
    if (![object respondsToSelector:NSSelectorFromString(key)]) return !required;
    NSArray *children = SKEditArray(SKEditObject(object, key));
    return children && !children.count;
}

static BOOL SKEditNormalSpeed(id item) {
    SEL sel = NSSelectorFromString(@"hasArtisticRetime");
    if (![item respondsToSelector:sel]) return NO;
    NSMethodSignature *sig = [item methodSignatureForSelector:sel];
    if (!sig || !strchr("Bc", sig.methodReturnType[0])) return NO;
    if (((BOOL (*)(id, SEL))objc_msgSend)(item, sel)) return NO;
    for (NSString *flag in @[@"isReversed", @"hasVariableSpeed", @"isRetimed"]) {
        SEL test = NSSelectorFromString(flag);
        if (![item respondsToSelector:test]) continue;
        NSMethodSignature *type = [item methodSignatureForSelector:test];
        if (!type || !strchr("Bc", type.methodReturnType[0]) ||
            ((BOOL (*)(id, SEL))objc_msgSend)(item, test)) return NO;
    }
    return YES;
}

// Compare the resolved originals reported by all available accessors. A
// relink can leave a stale representative alongside a new clip asset.
static NSURL *SKEditMediaURL(id item, id media, BOOL *ambiguous) {
    id rep = SKEditObject(media, @"originalMediaRep");
    id paths = SKEditObject(rep, @"fileURLs");
    id references = SKEditObject(SKEditObject(item, @"clipRef"), @"assets");
    NSArray *urls = SKEditArray(paths), *assets = SKEditArray(references);
    *ambiguous = YES;
    if ((paths && !urls) || (references && !assets) || urls.count > 1 || assets.count > 1) return nil;
    NSURL *original = nil;
    for (id candidate in @[SKEditObject(item, @"originalMediaURL") ?: NSNull.null,
                            SKEditObject(media, @"originalMediaURL") ?: NSNull.null,
                            SKEditObject(rep, @"originalMediaURL") ?: NSNull.null,
                            SKEditObject(rep, @"fileURL") ?: NSNull.null, urls.firstObject ?: NSNull.null,
                            SKEditObject(rep, @"URL") ?: NSNull.null,
                            SKEditObject(assets.firstObject, @"originalMediaURL") ?: NSNull.null]) {
        if (candidate == NSNull.null) continue;
        if (![candidate isKindOfClass:NSURL.class] || ![candidate isFileURL]) return nil;
        NSURL *resolved = [candidate URLByResolvingSymlinksInPath];
        if (!resolved.path.length || (original && ![original.path isEqual:resolved.path])) return nil;
        original = resolved;
    }
    *ambiguous = NO;
    return original;
}

static NSArray *SKEditStatStamp(struct stat st) {
    return @[@(st.st_dev), @(st.st_ino), @(st.st_size),
             @(st.st_mtimespec.tv_sec), @(st.st_mtimespec.tv_nsec),
             @(st.st_ctimespec.tv_sec), @(st.st_ctimespec.tv_nsec)];
}

static NSArray *SKEditFileStamp(NSURL *url) {
    struct stat st;
    if (!url.isFileURL || stat(url.fileSystemRepresentation, &st) || !S_ISREG(st.st_mode)) return nil;
    // An equal-size rewrite within one clock tick can preserve every field
    // on a coarse or cached volume. Only trust local APFS with observable
    // subsecond change time for destructive analysis. Never hash video on
    // the main thread during repeated layout and selection checks.
    struct statfs mount;
    BOOL precise = st.st_ctimespec.tv_nsec != 0 && !statfs(url.fileSystemRepresentation, &mount) &&
                   (mount.f_flags & MNT_LOCAL) && !strcmp(mount.f_fstypename, "apfs");
    return [SKEditStatStamp(st) arrayByAddingObject:@(precise)];
}

static NSArray *SKEditLibraryIdentity(id library) {
    NSURL *url = SKEditObject(library, @"URL");
    if (![url isKindOfClass:NSURL.class] || !url.isFileURL) return nil;
    url = url.URLByResolvingSymlinksInPath;
    struct stat st;
    // The bundle's timestamps change with normal editing. Its inode and
    // device distinguish a copied library with the same project identifiers.
    if (!url.path.length || stat(url.fileSystemRepresentation, &st) || !S_ISDIR(st.st_mode)) return nil;
    return @[url.path, @(st.st_dev), @(st.st_ino)];
}

static NSDictionary *SKEditSource(id item, id media, CMTime duration, NSMutableDictionary *stamps) {
    NSString *cls = NSStringFromClass([item class]);
    NSMutableDictionary *source = [@{@"class":cls} mutableCopy];
    if ([item respondsToSelector:@selector(anchoredLane)])
        source[@"lane"] = @(((NSInteger (*)(id, SEL))objc_msgSend)(item, @selector(anchoredLane)));
    BOOL ambiguous = NO;
    NSURL *url = SKEditMediaURL(item, media, &ambiguous);
    if (ambiguous) source[@"unavailable"] = @YES;
    if (url.path.length) {
        source[@"path"] = url.path;
        NSArray *stamp = stamps[url.path] ?: SKEditFileStamp(url);
        if (stamp) source[@"file"] = stamps[url.path] = stamp;
        else source[@"unavailable"] = @YES;
    }
    CMTimeRange clipped = SKEditRange(item, @"clippedRange");
    CMTimeRange full = SKEditRange(item, @"mediaRange");
    if (SKEditNumericRange(clipped)) source[@"clipped"] = [NSValue valueWithCMTimeRange:clipped];
    if (SKEditNumericRange(full)) source[@"full"] = [NSValue valueWithCMTimeRange:full];
    // As in the Audio Sync plug-in, clippedRange is in media timecode,
    // mediaRange.start is the file origin. Never substitute a missing trim.
    BOOL direct = [cls containsString:@"MediaComponent"] || [cls containsString:@"AnchoredClip"] ||
                  [cls containsString:@"MediaRef"];
    if (direct && ![cls containsString:@"Collection"] && [source[@"lane"] isEqual:@0] &&
        source[@"file"] && source[@"clipped"] && source[@"full"] &&
        CMTimeRangeContainsTimeRange(full, clipped) && CMTimeCompare(duration, clipped.duration) == 0 &&
        SKEditNormalSpeed(item) && SKEditNoChildren(item, @"containedItems", NO) &&
        SKEditNoChildren(item, @"anchoredItems", YES)) {
        source[@"linear"] = @YES;
        source[@"trim"] = @(CMTimeGetSeconds(CMTimeSubtract(clipped.start, full.start)));
        source[@"origin"] = @(CMTimeGetSeconds(full.start));
        source[@"mediaDuration"] = @(CMTimeGetSeconds(full.duration));
        CMTimeRange audio = SKEditRange(item, @"audioClippedRange");
        if (![item respondsToSelector:@selector(audioClippedRange)] ||
            (SKEditNumericRange(audio) && CMTimeRangeEqual(audio, clipped))) source[@"audioAligned"] = @YES;
    }
    return [source copy];
}

// Merge overlaps before reversing. A later ripple cannot move an earlier
// interval. Adjacent segments can belong to different clips, so keep them.
NSArray *SKEditPausePlan(NSArray<NSDictionary *> *ranges) {
    NSMutableArray *merged = [NSMutableArray array];
    for (NSDictionary *range in [ranges sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"start"] compare:b[@"start"]];
    }]) {
        NSNumber *start = range[@"start"], *end = range[@"end"];
        if (!start || !end || !isfinite(start.doubleValue) || !isfinite(end.doubleValue) ||
            start.doubleValue < 0 || end.doubleValue <= start.doubleValue) return nil;
        NSDictionary *last = merged.lastObject;
        if (last && start.doubleValue < [last[@"end"] doubleValue]) {
            if (end.doubleValue > [last[@"end"] doubleValue])
                merged[merged.count - 1] = @{@"start":last[@"start"], @"end":end};
        } else [merged addObject:range];
    }
    return [merged.reverseObjectEnumerator allObjects];
}

double SKEditRippleTime(double time, NSArray<NSDictionary *> *removed) {
    double shift = 0;
    for (NSDictionary *segment in removed) {
        double start = [segment[@"start"] doubleValue], end = [segment[@"end"] doubleValue];
        shift += MAX(0, MIN(time, end) - start);
    }
    return time - shift;
}

@implementation SpliceKitEditSession {
    NSMutableArray<NSDictionary *> *_verifiedChanges;
    NSDictionary *_pendingChange;
    // The clips in _indexedRows, in time order, for rowAt:.
    NSArray<NSDictionary *> *_indexedRows;
    NSData *_spans;
}

// A void call can throw or return before a change is observable. Keep it
// separate from both a preflight failure and a change verified by readback.
- (void)beginChange:(NSString *)stage start:(double)start end:(double)end {
    _pendingChange = @{@"stage":stage, @"start":@(start), @"end":@(end)};
}

- (void)confirmChange {
    if (!_verifiedChanges) _verifiedChanges = [NSMutableArray array];
    [_verifiedChanges addObject:_pendingChange];
    _pendingChange = nil;
}

- (NSDictionary *)mutationFailure:(NSString *)failure {
    BOOL partial = _verifiedChanges.count || _pendingChange || _selectionWarning;
    NSString *message = failure ?: @"Unconfirmed edit";
    if (_selectionWarning && ![message containsString:_selectionWarning])
        message = [message stringByAppendingFormat:@". %@", _selectionWarning];
    if (partial) {
        message = [message stringByAppendingFormat:@". Verified %lu change(s)%@. Inspect the timeline and refresh before retrying",
            (unsigned long)_verifiedChanges.count, _pendingChange ?
            [NSString stringWithFormat:@", %@ unconfirmed", _pendingChange[@"stage"]] : @""];
    }
    NSMutableDictionary *result = [@{@"status":partial ? @"partial" : @"error", @"lastError":message,
        @"verifiedChanges":[_verifiedChanges copy] ?: @[], @"uncertain":_pendingChange ? @YES : @NO,
        @"lastVerifiedStage":_verifiedChanges.lastObject[@"stage"] ?: @"none"} mutableCopy];
    if (_pendingChange) result[@"attemptedChange"] = _pendingChange;
    if (_selectionWarning) result[@"selectionWarning"] = _selectionWarning;
    return result;
}

+ (instancetype)capture {
    @try {
        SpliceKitEditSession *edit = [self new];
        edit->_timeline = SpliceKit_getActiveTimelineModule();
        edit->_sequence = SKEditObject(edit.timeline, @"sequence");
        edit->_primary = SKEditObject(edit.sequence, @"primaryObject");
        edit->_library = SKEditObject(edit.sequence, @"library");
        edit->_libraryIdentity = SKEditLibraryIdentity(edit.library);
        edit->_frame = SKEditTime(edit.sequence, @"frameDuration");
        if (!edit.primary || !CMTIME_IS_NUMERIC(edit.frame) || edit.frame.value <= 0) return nil;
        edit->_rows = [edit readRows];
        if (!edit.rows.count) return nil;
        edit->_origin = [edit.rows.firstObject[@"start"] doubleValue];
        return edit;
    } @catch (NSException *e) { return nil; }
}

- (BOOL)active {
    return (!_mayEdit || _mayEdit()) && SKEditActive(_timeline, _sequence) &&
           SKEditObject(_sequence, @"primaryObject") == _primary &&
           SKEditObject(_sequence, @"library") == _library &&
           (!_libraryIdentity || [_libraryIdentity isEqual:SKEditLibraryIdentity(_library)]) &&
           CMTimeCompare(SKEditTime(_sequence, @"frameDuration"), _frame) == 0;
}

- (NSArray *)readRows {
    if (![self active]) return nil;
    NSArray *items = SKEditObject(_primary, @"containedItems");
    SEL rangeSel = NSSelectorFromString(@"effectiveRangeOfObject:");
    if (![items isKindOfClass:NSArray.class] || ![_primary respondsToSelector:rangeSel]) return nil;
    NSMutableArray *rows = [NSMutableArray arrayWithCapacity:items.count];
    NSMutableDictionary *stamps = [NSMutableDictionary dictionary];
    for (id item in [items copy]) {
        CMTimeRange range = ((CMTimeRange (*)(id, SEL, id))SK_EDIT_STRET)(_primary, rangeSel, item);
        if (!SKEditNumericRange(range)) return nil;
        CMTime end = CMTimeRangeGetEnd(range);
        if (!CMTIME_IS_NUMERIC(end) || (end.flags & kCMTimeFlags_HasBeenRounded)) return nil;
        id media = SKEditObject(item, @"media");
        [rows addObject:@{@"item":item, @"media":media ?: NSNull.null,
            @"range":[NSValue valueWithCMTimeRange:range],
            @"start":@(CMTimeGetSeconds(range.start)), @"end":@(CMTimeGetSeconds(end)),
            @"source":SKEditSource(item, media, range.duration, stamps)}];
    }
    return [self active] ? [rows copy] : nil;
}

- (BOOL)matches {
    @autoreleasepool {
        @try {
            NSArray *now = [self readRows];
            if (!now || now.count != _rows.count) return NO;
            for (NSUInteger i = 0; i < now.count; ++i)
                if (!SKEditSameRow(_rows[i], now[i], 0)) return NO;
            return YES;
        } @catch (NSException *e) { return NO; }
    }
}

- (double)align:(double)seconds direction:(NSInteger)direction {
    double step = CMTimeGetSeconds(_frame);
    double frames = (seconds - _origin) / step;
    if (!isfinite(frames)) return NAN;
    double n = direction > 0 ? ceil(frames - SKEditEpsilon) :
               direction < 0 ? floor(frames + SKEditEpsilon) : round(frames);
    return _origin + n * step;
}

typedef struct { double start, end; NSUInteger row; } SKEditSpan;

// Transcript edits look up every word. Index the clips once per set of rows.
// nil means they are not in time order, and only a full scan is certain.
- (NSData *)spansByTime {
    if (_indexedRows == _rows) return _spans;
    NSMutableData *spans = [NSMutableData dataWithCapacity:_rows.count * sizeof(SKEditSpan)];
    SKEditSpan last = {-INFINITY, -INFINITY, 0};
    for (NSUInteger i = 0; i < _rows.count && spans; ++i) {
        NSDictionary *row = _rows[i];
        if ([row[@"source"][@"class"] containsString:@"Transition"]) continue;
        SKEditSpan span = {[row[@"start"] doubleValue], [row[@"end"] doubleValue], i};
        if (span.start >= last.start && span.end >= last.end) [spans appendBytes:&span length:sizeof(span)];
        else spans = nil;
        last = span;
    }
    _indexedRows = _rows;
    return _spans = spans;
}

- (NSDictionary *)rowAt:(double)time {
    if (!isfinite(time)) return nil;
    NSData *index = [self spansByTime];
    if (index) {
        const SKEditSpan *spans = index.bytes;
        NSUInteger low = 0, high = index.length / sizeof(SKEditSpan);
        while (low < high) {
            NSUInteger middle = (low + high) / 2;
            if (time < spans[middle].start - SKEditEpsilon) high = middle;
            else low = middle + 1;
        }
        // Ends are in order too, so any other match is the one just before.
        if (!low || time >= spans[low - 1].end - SKEditEpsilon) return nil;
        if (low > 1 && time < spans[low - 2].end - SKEditEpsilon) return nil;
        return _rows[spans[low - 1].row];
    }
    NSDictionary *found = nil;
    for (NSDictionary *row in _rows) {
        if (time < [row[@"start"] doubleValue] - SKEditEpsilon || time >= [row[@"end"] doubleValue] - SKEditEpsilon ||
            [row[@"source"][@"class"] containsString:@"Transition"]) continue;
        if (found) return nil;
        found = row;
    }
    return found;
}

// Only a file whose analysis drives the edit needs a precise change time.
// matches and sourceRevision still cover the entire captured storyline.
- (NSString *)analysisIssueForRow:(NSDictionary *)row {
    NSDictionary *source = row[@"source"];
    NSArray *stamp = source[@"file"];
    if (!stamp || source[@"unavailable"]) return @"Cannot identify the original media for this edit";
    if (stamp.count != 8 || ![stamp[6] longLongValue] || ![stamp[7] boolValue])
        return [NSString stringWithFormat:@"Cannot verify changes to “%@”. Relink to a fresh local APFS copy and analyze again",
                [source[@"path"] lastPathComponent] ?: @"this file"];
    return nil;
}

- (NSString *)analysisIssue {
    for (NSDictionary *row in _rows) {
        NSString *issue = [self analysisIssueForRow:row];
        if (issue) return issue;
    }
    return nil;
}

// Check both the segment to be removed and any source which will receive
// a split or insertion. A move to the end has no incoming row.
- (NSString *)analysisIssueFrom:(double)start to:(double)end moveTo:(NSNumber *)destination {
    NSDictionary *row = [self rowAt:start];
    if (!row || !isfinite(start) || !isfinite(end) || end <= start || end > [row[@"end"] doubleValue] + SKEditEpsilon ||
        !SKEditClose(start, [self align:start direction:0]) || !SKEditClose(end, [self align:end direction:0]))
        return @"Select at least one whole frame inside a single primary clip";
    NSString *issue = [self analysisIssueForRow:row];
    if (issue || !destination) return issue;
    double at = destination.doubleValue;
    NSDictionary *target = SKEditClose(at, [_rows.lastObject[@"end"] doubleValue]) ? _rows.lastObject : [self rowAt:at];
    return [self analysisIssueForRow:target];
}

- (NSArray *)sourceRevision {
    NSMutableArray *revision = [NSMutableArray array];
    for (NSDictionary *row in _rows) {
        NSDictionary *source = row[@"source"];
        NSString *path = source[@"path"];
        NSMutableDictionary *record = [@{@"start":row[@"start"], @"end":row[@"end"],
            @"class":source[@"class"], @"linear":source[@"linear"] ?: @NO} mutableCopy];
        if (source[@"unavailable"]) return nil;
        if (path) {
            record[@"file"] = source[@"file"];
            record[@"path"] = path;
        }
        for (NSString *key in @[@"origin", @"trim", @"lane", @"mediaDuration", @"audioAligned"])
            if (source[key]) record[key] = source[key];
        [revision addObject:record];
    }
    return revision;
}

- (double)timelineTimeForFileTime:(double)time inRow:(NSDictionary *)row {
    NSDictionary *source = row[@"source"];
    if (![source[@"linear"] boolValue] || !isfinite(time)) return NAN;
    double start = [row[@"start"] doubleValue], end = [row[@"end"] doubleValue];
    double mapped = start + (time - [source[@"trim"] doubleValue]);
    return mapped >= start && mapped <= end ? mapped : NAN;
}

- (AVAsset *)assetForPath:(NSString *)path {
    return [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil];
}

- (BOOL)hasSingleAudioSource:(NSDictionary *)row {
    NSDictionary *source = row[@"source"];
    if (![source[@"linear"] boolValue] || ![source[@"audioAligned"] boolValue]) return NO;
    AVAsset *asset = [self assetForPath:source[@"path"]];
    // Conformed media can have project-rate units even at nominal 1x.
    // Decline a differing file duration, including a hidden rate conversion.
    return asset && [asset tracksWithMediaType:AVMediaTypeAudio].count == 1 &&
           fabs(CMTimeGetSeconds(asset.duration) - [source[@"mediaDuration"] doubleValue]) < 0.001;
}

- (BOOL)seek:(double)time {
    if (!isfinite(time) || fabs(time) * _frame.timescale >= 0x1p63) return NO;
    CMTime tick = CMTimeMake(llround(time * _frame.timescale), _frame.timescale);
    return SKEditClose(time, CMTimeGetSeconds(tick)) && [self active] && SKEditSeek(_timeline, _sequence, tick, NULL);
}

// A clip, title or caption connected to the storyline, or inside a connected storyline.
- (BOOL)isConnectedItem:(id)item {
    for (NSDictionary *row in _rows) {
        id anchored = SKEditObject(row[@"item"], @"anchoredItems");
        if (![anchored conformsToProtocol:@protocol(NSFastEnumeration)]) continue;
        for (id connected in anchored) {
            if (connected == item) return YES;
            NSArray *inside = SKEditArray(SKEditObject(connected, @"containedItems"));
            if (inside && [inside indexOfObjectIdenticalTo:item] != NSNotFound) return YES;
        }
    }
    return NO;
}

// With nothing selected, Final Cut Pro 12.4 and 13 report the topmost item
// under the playhead in selectedRangesOrItems. Drop only that implicit item.
// A range, any other object or a second entry is returned unchanged.
- (NSArray *)selectedRanges {
    if (![_timeline respondsToSelector:@selector(selectedRangesOrItems)]) return nil;
    NSArray *all = SKEditArray(SKEditObject(_timeline, @"selectedRangesOrItems"));
    NSArray *chosen = SKEditSelection(_timeline);
    if (all.count != 1 || !chosen || chosen.count) return all;
    CMTime playhead = SKEditTime(_timeline, @"playheadTime");
    if (!CMTIME_IS_NUMERIC(playhead)) return all;
    for (NSDictionary *row in _rows) {
        if (row[@"item"] != all.firstObject) continue;
        CMTimeRange range = [row[@"range"] CMTimeRangeValue];
        if (CMTimeCompare(playhead, range.start) >= 0 && CMTimeCompare(playhead, CMTimeRangeGetEnd(range)) <= 0)
            return @[];
    }
    SEL rangeSel = NSSelectorFromString(@"effectiveRangeOfObject:");
    if ([self isConnectedItem:all.firstObject] && [_primary respondsToSelector:rangeSel]) {
        CMTimeRange range = ((CMTimeRange (*)(id, SEL, id))SK_EDIT_STRET)(_primary, rangeSel, all.firstObject);
        if (SKEditNumericRange(range) && CMTimeCompare(playhead, range.start) >= 0 &&
            CMTimeCompare(playhead, CMTimeRangeGetEnd(range)) <= 0) return @[];
    }
    return all;
}

- (BOOL)selectionIsItems:(NSArray *)items {
    if (!SKEditSameItems(items, SKEditSelection(_timeline))) return NO;
    if (![_timeline respondsToSelector:@selector(selectedRangesOrItems)]) return YES;
    return SKEditSameItems(items, [self selectedRanges]);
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
    NSArray *previous = SKEditSelection(_timeline);
    if (!row || ![row[@"source"][@"lane"] isEqual:@0] || ![self selectionIsItems:previous] ||
        ![_timeline respondsToSelector:select] || ![self matches] || ![self seek:time])
        return @"Cannot confirm selection position";
    BOOL confirmed = NO;
    @try {
        // Prove that select actually ran even when this clip was selected on entry.
        if (previous.count && ![self setItems:@[]]) return @"Cannot isolate the requested selection";
        if (![self at:time selected:@[]]) return @"Selection or playhead changed";
        ((void (*)(id, SEL, id))objc_msgSend)(_timeline, select, nil);
        // Final Cut picks the topmost clip. These edits are for the storyline below it.
        NSArray *picked = SKEditSelection(_timeline);
        if (picked.count == 1 && [self isConnectedItem:picked.firstObject]) [self setItems:@[row[@"item"]]];
        confirmed = [self at:time selected:@[row[@"item"]]];
        return confirmed ? nil : @"Clip selection was not confirmed";
    } @finally {
        if (!confirmed) [self restoreItems:previous affected:nil];
    }
}

// A dependent delete must consume precisely the selected primary items.
// In particular, a second repeat must never delete an automatically chosen neighbour.
- (NSString *)deleteItems:(NSArray *)selected attempted:(BOOL *)attempted {
    if (!selected.count || ![_timeline respondsToSelector:@selector(delete:)] ||
        ![self matches] || ![self selectionIsItems:selected]) return @"No verified selection to delete";
    NSMutableArray *kept = [NSMutableArray array];
    double shift = 0;
    NSUInteger found = 0;
    for (NSDictionary *row in _rows) {
        if ([selected indexOfObjectIdenticalTo:row[@"item"]] == NSNotFound) {
            [kept addObject:@[row, @(shift)]];
        } else {
            ++found;
            shift += [row[@"start"] doubleValue] - [row[@"end"] doubleValue];
        }
    }
    if (found != selected.count || ![self matches] || ![self selectionIsItems:selected] || ![self active])
        return @"Delete requires an unchanged primary selection";
    *attempted = YES;
    ((void (*)(id, SEL, id))objc_msgSend)(_timeline, @selector(delete:), nil);
    NSArray *after = [self readRows];
    if (!after || after.count != kept.count) return @"Deletion unconfirmed. Inspect before retrying";
    for (NSUInteger i = 0; i < kept.count; ++i) {
        if (!SKEditSameRow(kept[i][0], after[i], [kept[i][1] doubleValue]))
            return @"Unexpected timeline after deletion. Inspect before retrying";
    }
    _rows = after;
    return nil;
}

// Never let a restoration failure conceal a confirmed mutation, or attempt
// restoration on a replacement project.
- (void)restoreItems:(NSArray *)previous affected:(id)affected {
    @try {
        if ([self active]) {
            NSArray *live = SKEditObject(_primary, @"containedItems");
            NSMutableArray *keep = [NSMutableArray array];
            for (id item in previous) {
                if (item != affected || (live && [live indexOfObjectIdenticalTo:item] != NSNotFound))
                    [keep addObject:item];
            }
            if ([self selectionIsItems:keep] || ([self setItems:keep] && [self selectionIsItems:keep])) return;
        }
    } @catch (NSException *e) {}
    _selectionWarning = @"Original selection could not be restored. Inspect the original timeline";
}

// Select the intended primary clip directly. A previous connected selection
// must never redirect blade:. Confirm both new boundaries and the rest of the
// spine before accepting the new revision for subsequent work.
- (NSString *)bladeAt:(double)time {
    return [self bladeAt:time willDispatch:nil];
}

- (NSString *)bladeAt:(double)time willDispatch:(void (^)(NSDictionary *change))progress {
    NSDictionary *row = [self rowAt:time];
    SEL blade = @selector(blade:);
    if (!row || row[@"source"][@"unavailable"] || time <= [row[@"start"] doubleValue] + SKEditEpsilon ||
        ![row[@"source"][@"lane"] isEqual:@0])
        return @"No unique primary clip to split at this frame";
    NSArray *previous = SKEditSelection(_timeline);
    if (![self selectionIsItems:previous] || ![_timeline respondsToSelector:blade] ||
        ![_timeline respondsToSelector:@selector(setSelectedItems:)] || ![self matches] || ![self seek:time])
        return @"Cannot confirm blade position on the original timeline";
    @try {
        NSArray *target = @[row[@"item"]];
        if (![self setItems:target] || ![self at:time selected:target]) return @"Blade target was not confirmed";
        [self beginChange:@"split" start:time end:time];
        if (progress) progress(_pendingChange);
        if (![self active]) {
            _pendingChange = nil;
            return @"Request expired before split";
        }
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
        [self confirmChange];
    } @finally {
        [self restoreItems:previous affected:row[@"item"]];
    }
    return nil;
}

- (NSString *)checkFrom:(double)start to:(double)end moveTo:(NSNumber *)destination {
    NSString *issue = [self analysisIssueFrom:start to:end moveTo:destination];
    if (issue) return issue;
    NSDictionary *row = [self rowAt:start];
    if (![self matches] || ![self hasSingleAudioSource:row] || !SKEditNoChildren(_primary, @"anchoredItems", NO))
        return @"Need unchanged, online, normal-speed media with one aligned audio track and no connected items";
    for (NSDictionary *other in _rows) {
        if (row == other) continue;
        // A connection anchored to an earlier clip can extend over the
        // proposed removal. Its audio is absent from the primary file.
        if (!SKEditNoChildren(other[@"item"], @"anchoredItems", NO))
            return @"Cannot establish silence across connected clips";
        if ([other[@"start"] doubleValue] < end - SKEditEpsilon && [other[@"end"] doubleValue] > start + SKEditEpsilon)
            return @"Overlapping media or transition at the edit";
    }
    for (NSString *sel in @[@"setPlayheadTime:", @"playheadTime", @"blade:", @"setSelectedItems:",
                             @"selectClipAtPlayhead:", @"delete:"])
        if (![_timeline respondsToSelector:NSSelectorFromString(sel)])
            return [NSString stringWithFormat:@"Timeline cannot perform %@", sel];
    if (![self selectionIsItems:SKEditSelection(_timeline)]) return @"Clear the range selection before editing";
    if (destination) {
        double at = destination.doubleValue;
        NSDictionary *dest = [self rowAt:at];
        if (![_timeline respondsToSelector:@selector(copy:)] || ![_timeline respondsToSelector:@selector(paste:)] ||
            !isfinite(at) || (at >= start && at <= end) || !SKEditClose(at, [self align:at direction:0]) ||
            (!SKEditClose(at, [_rows.lastObject[@"end"] doubleValue]) &&
             (!dest || ![dest[@"source"][@"linear"] boolValue])))
            return @"Move requires copy and paste at a distinct, verified primary position";
    }
    return nil;
}

- (NSString *)preflightFrom:(double)start to:(double)end moveTo:(NSNumber *)destination {
    @try { return [self checkFrom:start to:end moveTo:destination]; }
    @catch (NSException *exception) { return exception.reason ?: @"Cannot verify edit eligibility"; }
}

- (NSString *)splitIfNeeded:(double)t {
    if (SKEditClose(t, [_rows.lastObject[@"end"] doubleValue])) return nil;
    NSDictionary *row = [self rowAt:t];
    if (row && SKEditClose(t, [row[@"start"] doubleValue])) return nil;
    return [self bladeAt:t] ?: self.selectionWarning;
}

- (NSString *)selectSegment:(NSDictionary *)row {
    double start = [row[@"start"] doubleValue], end = [row[@"end"] doubleValue];
    double inside = [self align:(start + end) * 0.5 direction:-1];
    // Clear the previous selection first. Even if an earlier blade selected
    // this item, a no-op selectClipAtPlayhead: must fail the readback.
    if ([self rowAt:inside] != row || ![self setItems:@[]]) return @"Cannot isolate segment for selection";
    NSString *failure = [self selectAt:inside];
    if (failure) return failure;
    return [self at:inside selected:@[row[@"item"]]] ? nil : @"Segment selection changed";
}

- (NSPasteboard *)pasteboardForMove {
    return NSPasteboard.generalPasteboard;
}

// Copy first, prove that paste inserted exactly the expected source, and
// only then remove the original. A refused paste cannot lose the dialogue.
- (NSString *)copySegment:(NSDictionary *)row to:(double)at {
    NSString *failure = [self selectSegment:row];
    if (failure) return failure;
    NSPasteboard *board = [self pasteboardForMove];
    NSInteger before = board.changeCount;
    ((void (*)(id, SEL, id))objc_msgSend)(_timeline, @selector(copy:), nil);
    NSInteger copied = board.changeCount;
    if (copied == before || ![board.types containsObject:@"com.apple.flexo.proFFPasteboardUTI"] ||
        ![self matches] || ![self setItems:@[]] || ![self seek:at] || ![self at:at selected:@[]] ||
        board.changeCount != copied) return @"Copy or destination not confirmed. Original retained";
    double length = [row[@"end"] doubleValue] - [row[@"start"] doubleValue];
    [self beginChange:@"paste" start:at end:at + length];
    ((void (*)(id, SEL, id))objc_msgSend)(_timeline, @selector(paste:), nil);
    NSArray *after = [self readRows];
    NSString *uncertain = @"Paste not confirmed. Original retained. Inspect the timeline before retrying";
    if (after.count != _rows.count + 1) return uncertain;
    NSUInteger index = 0;
    while (index < _rows.count && [_rows[index][@"start"] doubleValue] < at) ++index;
    NSDictionary *inserted = after[index];
    if (![inserted[@"source"] isEqual:row[@"source"]] || inserted[@"item"] == row[@"item"] ||
        !SKEditClose([inserted[@"start"] doubleValue], at) ||
        !SKEditClose([inserted[@"end"] doubleValue], at + length)) return uncertain;
    for (NSUInteger i = 0; i < _rows.count; ++i) {
        if (!SKEditSameRow(_rows[i], after[i + (i >= index)], i >= index ? length : 0)) return uncertain;
    }
    _rows = after;
    [self confirmChange];
    return nil;
}

- (NSString *)editFrom:(double)start to:(double)end moveTo:(NSNumber *)destination {
    _verifiedChanges = nil;
    _pendingChange = nil;
    _selectionWarning = nil;
    NSArray *previous = SKEditSelection(_timeline);
    id original = [self rowAt:start][@"item"];
    BOOL changedSelection = NO;
    @try {
        NSString *failure = [self checkFrom:start to:end moveTo:destination];
        if (failure) return failure;
        if (destination && ![self seek:destination.doubleValue]) return @"Move destination seek failed";
        changedSelection = YES;
        if ((failure = [self splitIfNeeded:end]) || (failure = [self splitIfNeeded:start]) ||
            (destination && (failure = [self splitIfNeeded:destination.doubleValue]))) return failure;
        NSDictionary *segment = [self rowAt:start];
        if (!segment || !SKEditClose([segment[@"start"] doubleValue], start) ||
            !SKEditClose([segment[@"end"] doubleValue], end) || ![self matches])
            return @"Both segment boundaries must be confirmed";
        if (destination) {
            if ((failure = [self copySegment:segment to:destination.doubleValue])) return failure;
            double shifted = destination.doubleValue < start ? start + (end - start) : start;
            NSDictionary *actual = [self rowAt:shifted];
            if (actual[@"item"] != segment[@"item"]) return @"Cannot find original after paste. Inspect before retrying";
            segment = actual;
        }
        if ((failure = [self selectSegment:segment])) return failure;
        NSUInteger index = [_rows indexOfObjectIdenticalTo:segment];
        if (index == NSNotFound || ![segment[@"source"][@"linear"] boolValue] ||
            ![self selectionIsItems:@[segment[@"item"]]] || ![self matches])
            return @"Original selection, mapping or sequence changed";
        [self beginChange:@"delete" start:[segment[@"start"] doubleValue] end:[segment[@"end"] doubleValue]];
        ((void (*)(id, SEL, id))objc_msgSend)(_timeline, @selector(delete:), nil);
        NSArray *after = [self readRows];
        if (!after || after.count + 1 != _rows.count) return @"Ripple delete not confirmed. Inspect before retrying";
        for (NSUInteger i = 0; i < after.count; ++i) {
            if (!SKEditSameRow(_rows[i + (i >= index)], after[i], i >= index ? start - end : 0))
                return @"Unexpected ripple result. Inspect the timeline before retrying";
        }
        _rows = after;
        [self confirmChange];
        return nil;
    } @catch (NSException *e) {
        return e.reason ?: @"Edit not confirmed. Inspect before retrying";
    } @finally {
        if (changedSelection) [self restoreItems:previous affected:original];
    }
}

- (NSDictionary *)applySilenceScan:(NSArray *)ranges inventory:(NSArray *)inventory
                         revision:(NSArray *)revision analyzed:(NSUInteger)analyzed skipped:(NSUInteger)skipped {
    NSMutableDictionary *report = [@{@"originalCount":@(inventory.count), @"analyzedCount":@(analyzed),
        @"skippedCount":@(skipped), @"deletedCount":@0, @"status":@"error"} mutableCopy];
    if (skipped || !inventory.count || analyzed != inventory.count) {
        report[@"lastError"] = @"Incomplete audio coverage. Resolve skipped items and scan again. No cuts made";
    } else if (_rows != inventory || ![self matches] || ![revision isEqual:self.sourceRevision]) {
        report[@"lastError"] = @"Project or source changed during the scan. No cuts made";
    } else {
        // Even a file producing no proposals is part of a full-project scan.
        NSString *issue = self.analysisIssue;
        if (issue) report[@"lastError"] = issue;
        else [report addEntriesFromDictionary:[self removePauses:ranges]];
    }
    return report;
}

- (NSDictionary *)removePauses:(NSArray<NSDictionary *> *)ranges {
    NSArray *plan = SKEditPausePlan(ranges);
    NSMutableArray *removed = [NSMutableArray array], *entries = [NSMutableArray array];
    double total = 0;
    NSString *failure = nil;
    if (!plan) return @{@"error":@"Invalid silence interval"};
    // Round inward and verify every input before the first descending
    // ripple. An ambiguous earlier source must leave later clips intact.
    NSMutableArray *prepared = [NSMutableArray arrayWithCapacity:plan.count];
    for (NSDictionary *range in plan) {
        double start = [self align:[range[@"start"] doubleValue] direction:1];
        double end = [self align:[range[@"end"] doubleValue] direction:-1];
        NSString *issue = [self preflightFrom:start to:end moveTo:nil];
        if (issue) return @{@"error":issue, @"status":@"error", @"deletedCount":@0, @"totalSilences":@(plan.count)};
        [prepared addObject:@{@"start":@(start), @"end":@(end)}];
    }
    for (NSDictionary *range in prepared) {
        double start = [range[@"start"] doubleValue], end = [range[@"end"] doubleValue];
        @try { failure = [self editFrom:start to:end moveTo:nil]; }
        @catch (NSException *e) { failure = e.reason ?: @"Removal unconfirmed. Inspect the timeline"; }
        NSMutableDictionary *entry = [@{@"index":@(entries.count), @"success":failure ? @NO : @YES} mutableCopy];
        entry[@"range"] = range;
        [entries addObject:entry];
        if (failure) { entry[@"error"] = failure; break; }
        [removed addObject:range];
        total += end - start;
        if (_selectionWarning) { entry[@"warning"] = _selectionWarning; break; }
    }
    NSMutableDictionary *summary = [SKBatchSummary(entries, plan.count, @"ok") mutableCopy];
    if (failure || (entries.count && _selectionWarning)) {
        [summary addEntriesFromDictionary:[self mutationFailure:failure ?: _selectionWarning]];
        if (removed.count) {
            summary[@"status"] = @"partial";
            summary[@"lastError"] = [NSString stringWithFormat:@"Removed %lu of %lu pauses. %@",
                (unsigned long)removed.count, (unsigned long)plan.count, summary[@"lastError"]];
        }
        summary[@"failedRange"] = entries.lastObject[@"range"];
    }
    [summary addEntriesFromDictionary:@{@"deletedCount":@(removed.count), @"totalSilences":@(plan.count),
                                      @"timeRemoved":@(total), @"removed":removed}];
    return summary;
}
@end
