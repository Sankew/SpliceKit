// Included in SpliceKitServer.m after the action and playback dispatch tables.
// All references to live host objects are confined to the main thread.
#pragma once

@interface SKTimelineTarget : NSObject
@property (strong) SpliceKitEditSession *edit;
@property (copy) NSArray *items;
@property CMTime playhead;
// A verified seek preserves the old selection. It cannot authorize a later
// selected-item command, including a command on a subsequent agent socket.
@property BOOL needsSelection, projectOffsets;
@property (copy) NSDictionary *transitionReceipt;
@property NSTimeInterval expires;
+ (instancetype)capture;
- (BOOL)matches;
@end

static BOOL SKSelectionInSpine(SpliceKitEditSession *edit, NSArray *items) {
    // A host can keep returning an object from a closed editor, or a
    // connected clip that has been removed from an unchanged primary clip.
    for (id item in items) {
        BOOL found = NO;
        for (NSDictionary *row in edit.rows) {
            id anchor = row[@"item"];
            if (item == anchor) { found = YES; break; }
            id connected = SKEditObject(anchor, @"anchoredItems");
            if ([connected isKindOfClass:NSArray.class] &&
                [connected indexOfObjectIdenticalTo:item] != NSNotFound) { found = YES; break; }
        }
        if (!found) return NO;
    }
    return YES;
}

@implementation SKTimelineTarget
+ (instancetype)capture {
    SKTimelineTarget *target = [self new];
    target.edit = [SpliceKitEditSession capture];
    target.items = SKEditSelection(target.edit.timeline);
    target.playhead = SKEditTime(target.edit.timeline, @"playheadTime");
    return [target matches] ? target : nil;
}
- (BOOL)matches {
    CMTime now = SKEditTime(_edit.timeline, @"playheadTime");
    return (!_expires || NSProcessInfo.processInfo.systemUptime < _expires) &&
        CMTIME_IS_NUMERIC(now) && CMTIME_IS_NUMERIC(_playhead) && !CMTimeCompare(_playhead, now) &&
        [_edit matches] && SKSelectionInSpine(_edit, _items) && [_edit selectionIsItems:_items] && [_edit active];
}
@end

// Tokens retain the original objects, never a client-provided identifier. A
// delayed reply or a second attempt cannot silently bind to the current project.
static NSMutableDictionary<NSString *, SKTimelineTarget *> *SKPendingPlans(void) {
    static NSMutableDictionary *plans;
    if (!plans) plans = [NSMutableDictionary dictionary];
    return plans;
}

static NSString *SKIssuePlan(SKTimelineTarget *target) {
    if (![target matches]) return nil;
    NSMutableDictionary *plans = SKPendingPlans();
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    for (NSString *key in plans.allKeys) {
        SKTimelineTarget *pending = plans[key];
        if (pending.expires <= now) [plans removeObjectForKey:key];
    }
    if (plans.count >= 32) return nil;
    NSString *token = NSUUID.UUID.UUIDString;
    target.projectOffsets = YES;
    target.expires = now + 90;
    plans[token] = target;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 90 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        [SKPendingPlans() removeObjectForKey:token];
    });
    return token;
}

static SKTimelineTarget *SKConsumePlan(id token) {
    if (![token isKindOfClass:NSString.class] || ![token length]) return nil;
    SKTimelineTarget *target = SKPendingPlans()[token];
    [SKPendingPlans() removeObjectForKey:token];
    return [target matches] ? target : nil;
}

static NSDictionary *SpliceKit_applyBoundEffect(NSDictionary *, SKTimelineTarget *, SKTimelineRequest *);
static NSDictionary *SpliceKit_applyBoundTransition(NSDictionary *, SKTimelineTarget *, SKTimelineRequest *);
static NSDictionary *SKInsertTransition(SKTimelineTarget *, SKTimelineRequest *, BOOL, BOOL);

static BOOL SKFreezeOption(id value) {
    return !value || ([value isKindOfClass:NSNumber.class] &&
        CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID());
}

static BOOL SKColorAction(NSString *name) {
    return name && [@[@"addColorBoard", @"addColorWheels", @"addColorCurves", @"addColorAdjustment",
              @"addHueSaturation", @"addEnhanceLightAndColor", @"balanceColor", @"matchColor"] containsObject:name];
}

static BOOL SKActionName(id value) {
    return [value isKindOfClass:NSString.class] &&
        [value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length;
}

static BOOL SKOnlyKeys(NSDictionary *object, NSArray *keys) {
    if (![object isKindOfClass:NSDictionary.class]) return NO;
    for (id key in object) if (![keys containsObject:key]) return NO;
    return YES;
}

static BOOL SKTimelineTransition(NSString *action) {
    return [action isEqual:@"addTransition"] || [action isEqual:@"addTransitionToAll"];
}

// An unrecognized range, nested plan or target must never be discarded
// on the way to a selector that operates on the entire current selection.
static NSString *SKSingleTimelineIssue(NSDictionary *params) {
    if (!SKOnlyKeys(params, @[@"action", @"type", @"repeat", @"dry_run", @"async", @"freezeExtend"]) ||
        !SKActionName(params[@"action"]) || (params[@"type"] && ![params[@"type"] isEqual:@"timeline"]) ||
        (params[@"repeat"] && (!SpliceKit_validSeconds(params[@"repeat"]) || ![params[@"repeat"] isEqual:@1])) ||
        !SKFreezeOption(params[@"dry_run"]) || !SKFreezeOption(params[@"async"]) ||
        (params[@"freezeExtend"] && (!SKTimelineTransition(params[@"action"]) || !SKFreezeOption(params[@"freezeExtend"]))))
        return @"Unsupported timeline action fields. No action submitted";
    return nil;
}

static BOOL SKStepFields(NSDictionary *step, NSString *type) {
    if ([type isEqual:@"timeline"] && SKTimelineTransition(step[@"action"]))
        return SKOnlyKeys(step, @[@"type", @"action", @"repeat", @"freezeExtend"]);
    if ([type isEqual:@"timeline"] || [type isEqual:@"playback"])
        return SKOnlyKeys(step, @[@"type", @"action", @"repeat"]);
    if ([type isEqual:@"wait"] || [type isEqual:@"seek"])
        return SKOnlyKeys(step, @[@"type", @"seconds", @"repeat"]);
    if ([type isEqual:@"effect"] || [type isEqual:@"transition"])
        return !!step[@"name"] != !!step[@"effectID"] &&
            SKOnlyKeys(step, [type isEqual:@"effect"] ? @[@"type", @"name", @"effectID", @"repeat"] :
                @[@"type", @"name", @"effectID", @"repeat", @"freezeExtend"]);
    return NO;
}

static NSString *SKValidateActions(NSArray *actions, NSNumber *clipCount) {
    if (![actions isKindOfClass:NSArray.class] || !actions.count || actions.count > 1000)
        return @"Provide 1–1000 actions";
    NSUInteger total = 0;
    double wait = 0;
    for (NSDictionary *step in actions) {
        if (![step isKindOfClass:NSDictionary.class]) return @"Expected action objects";
        NSString *type = step[@"type"] ?: @"timeline", *action = step[@"action"];
        NSNumber *repeat = step[@"repeat"] ?: @1;
        if (!SKStepFields(step, type)) return @"Unexpected or conflicting action fields. No actions submitted";
        if (!SKFreezeOption(step[@"freezeExtend"])) return @"freezeExtend must be a Boolean";
        if (!SpliceKit_validSeconds(repeat) || repeat.doubleValue != repeat.integerValue ||
            repeat.integerValue < 1 || repeat.integerValue > 10000 || (total += repeat.integerValue) > 10000)
            return @"Use positive integer repeats, at most 10000 in total";
        if ([type isEqual:@"wait"] || [type isEqual:@"seek"]) {
            NSNumber *seconds = step[@"seconds"] ?: ([type isEqual:@"wait"] ? @0.5 : nil);
            if (!SpliceKit_validSeconds(seconds)) return @"Invalid seconds in action batch";
            if ([type isEqual:@"wait"] && (wait += seconds.doubleValue * repeat.integerValue) > 10.000000001)
                return @"Batch waits exceed 10 seconds";
        } else if ([type isEqual:@"timeline"]) {
            if (!SKActionName(action) || !(SpliceKit_timelineActions()[action] ||
                [@[@"undo", @"redo", @"addTransitionToAll"] containsObject:action]))
                return @"Unknown timeline action in batch";
        } else if ([type isEqual:@"playback"]) {
            if (!SKActionName(action) || !SpliceKit_playbackActions()[action]) return @"Unknown playback action in batch";
        } else if ([type isEqual:@"effect"] || [type isEqual:@"transition"]) {
            if (!SKActionName(step[@"name"] ?: step[@"effectID"])) return @"Supply an effect or transition name or ID";
        } else return @"Unknown action type in batch";
        if (clipCount && (actions.count != 1 || repeat.integerValue != 1 ||
            !([type isEqual:@"effect"] || ([type isEqual:@"timeline"] && SKColorAction(action))) ||
            !SpliceKit_validSeconds(clipCount) || clipCount.doubleValue != clipCount.integerValue ||
            clipCount.integerValue > 1000))
            return @"clipCount requires one effect or color correction and a count of 0–1000";
    }
    return nil;
}

static NSString *SKBatchIssue(NSDictionary *params) {
    if (!SKOnlyKeys(params, @[@"actions", @"clipCount", @"expectedPlanToken", @"async"]) ||
        !SKFreezeOption(params[@"async"]) ||
        (params[@"expectedPlanToken"] && !SKActionName(params[@"expectedPlanToken"])))
        return @"Unsupported batch fields. No actions submitted";
    return SKValidateActions(params[@"actions"], params[@"clipCount"]);
}

// Immutable snapshots also serve as timeout receipts. The caller can observe
// a dispatched repetition even if Final Cut never returns from its selector.
static NSDictionary *SKStepReceipt(NSDictionary *receipt, NSArray *transitions) {
    if (!transitions.count) return receipt;
    NSMutableDictionary *step = [receipt mutableCopy];
    step[@"transitions"] = [transitions copy];
    NSDictionary *last = transitions.lastObject;
    for (NSString *key in @[@"durationBefore", @"durationAfter", @"timingChanged", @"rippleTrimmed",
                             @"freezeExtended", @"freezeExtendRequested", @"transitionsAdded",
                             @"totalTransitions", @"promptObserved", @"transition", @"effectID"])
        if (last[key]) step[key] = last[key];
    return [step copy];
}

static NSDictionary *SKActionResult(NSArray *results, NSArray *receipts, NSArray *transitions, NSUInteger count,
                                    NSUInteger attempted, NSUInteger completed, BOOL uncertain, NSString *failure) {
    NSMutableArray *done = [NSMutableArray array], *skipped = [NSMutableArray array];
    for (NSUInteger i = 0; i < results.count; ++i) [done addObject:@(i)];
    NSArray *started = failure && attempted ? [done arrayByAddingObject:@(results.count)] : done;
    NSMutableDictionary *result = [@{@"guarded":@YES, @"executed":@(results.count), @"count":@(count),
        @"attemptedIndices":started, @"uncertainIndices":failure && uncertain ? @[@(results.count)] : @[],
        @"results":[results copy], @"completedIndices":done, @"skippedIndices":skipped,
        @"receipts":[receipts copy], @"status":@"ok"} mutableCopy];
    if (failure) {
        NSUInteger index = results.count;
        result[@"status"] = results.count || completed || uncertain ? @"partial" : @"error";
        result[@"failedIndex"] = @(index);
        result[@"failedRepetition"] = @(completed);
        result[@"lastError"] = failure;
        NSDictionary *step = @{@"index":@(index), @"attempted":@(attempted),
            @"completed":@(completed), @"confirmed":@NO, @"uncertain":@(uncertain), @"error":failure};
        result[@"receipts"] = [receipts arrayByAddingObject:SKStepReceipt(step, transitions)];
        for (NSUInteger i = index + 1; i < count; ++i) [skipped addObject:@(i)];
    }
    return [result copy];
}

NSString *SKActionFailureSummary(NSDictionary *result) {
    NSString *reason = result[@"lastError"] ?: result[@"error"] ?: @"An action was not confirmed";
    NSDictionary *receipt = [result[@"receipts"] lastObject];
    NSMutableString *detail = [NSMutableString stringWithFormat:@"%@. %lu complete action(s).", reason,
        (unsigned long)[result[@"executed"] unsignedIntegerValue]];
    if (receipt && result[@"failedIndex"]) {
        [detail appendFormat:@" Step %lu stopped at repetition %lu. %lu repetition(s) confirmed, %lu attempted.",
            (unsigned long)[result[@"failedIndex"] unsignedIntegerValue] + 1,
            (unsigned long)[result[@"failedRepetition"] unsignedIntegerValue] + 1,
            (unsigned long)[receipt[@"completed"] unsignedIntegerValue],
            (unsigned long)[receipt[@"attempted"] unsignedIntegerValue]];
        if ([receipt[@"uncertain"] boolValue]) [detail appendString:@" The last attempt may have changed the project."];
    }
    [detail appendString:@" Inspect the timeline before continuing."];
    return detail;
}

static NSInteger SKFrameStep(NSString *name) {
    return [(@{@"nextFrame":@1, @"prevFrame":@(-1), @"nextFrame10":@10, @"prevFrame10":@(-10)})[name] integerValue];
}

static NSArray *SKVisibleEffects(id clip) {
    id effects = SKEditObject(SKEditObject(clip, @"effectStack"), @"visibleEffects") ?: SKEditObject(clip, @"effects");
    return [effects isKindOfClass:NSArray.class] ? [effects copy] : nil;
}

// Only known display controls may follow navigation without selecting
// again. The toggle prefix also includes changes to the selected clip.
static BOOL SKViewAction(NSString *name) {
    return [@[@"zoomToFit", @"zoomIn", @"zoomOut", @"verticalZoomToFit", @"zoomToSamples",
              @"toggleSnapping", @"toggleSkimming", @"toggleClipSkimming", @"toggleAudioSkimming",
              @"toggleInspector", @"toggleTimeline", @"toggleTimelineIndex", @"toggleInspectorHeight",
              @"toggleDuplicateDetection", @"togglePrecisionEditor", @"toggleVerifyObjectAlignment",
              @"showPrecisionEditor", @"showAudioLanes", @"showVideoAnimation", @"showAudioAnimation",
              @"showTrackingEditor", @"showCinematicEditor", @"showMagneticMaskEditor",
              @"showDuplicateRanges", @"showKeywordEditor", @"showPreferences",
              @"beatDetectionGrid", @"timelineScrolling", @"enterFullScreen"] containsObject:name];
}

static NSNumber *SKReadToggleFlag(id owner, NSString *key) {
    SEL getter = NSSelectorFromString(key);
    if (![owner respondsToSelector:getter]) return nil;
    NSMethodSignature *sig = [owner methodSignatureForSelector:getter];
    if (!sig || sig.numberOfArguments != 2 || !strchr("Bc", sig.methodReturnType[0])) return nil;
    return @(((BOOL (*)(id, SEL))objc_msgSend)(owner, getter));
}

// Require evidence on the actual selected clips. Global viewer state and
// a successful IBAction return cannot establish an effect's bypass state.
static NSArray *SKBypassSnapshot(NSArray *clips, NSString *action) {
    if (!clips.count) return nil;
    BOOL color = [action isEqual:@"toggleAllColorOff"];
    NSMutableArray *snapshot = [NSMutableArray array];
    for (id clip in clips) {
        id stack = SKEditObject(clip, @"effectStack") ?: clip;
        NSNumber *flag = SKReadToggleFlag(stack, color ? @"allColorCorrectionOff" : @"selectedEffectsOff");
        if (flag) {
            [snapshot addObject:@[stack, flag]];
            continue;
        }
        NSArray *effects = SKEditObject(stack, color ? @"colorCorrectionEffects" : @"selectedEffects");
        NSArray *visible = SKVisibleEffects(clip);
        if (![effects isKindOfClass:NSArray.class] || !effects.count || !visible) return nil;
        for (id effect in effects) {
            if ([visible indexOfObjectIdenticalTo:effect] == NSNotFound) return nil;
            NSNumber *enabled = SKReadToggleFlag(effect, @"enabled");
            if (!enabled) return nil;
            [snapshot addObject:@[effect, enabled]];
        }
    }
    return snapshot;
}

static BOOL SKBypassChanged(NSArray *before, NSArray *after) {
    if (!before.count || before.count != after.count) return NO;
    for (NSUInteger i = 0; i < before.count; ++i) {
        if (before[i][0] != after[i][0] || [before[i][1] isEqual:after[i][1]]) return NO;
    }
    return YES;
}

static NSString *SKApplyCorrection(SKTimelineTarget *target, NSString *action, BOOL *uncertain) {
    SEL selector = NSSelectorFromString(SpliceKit_timelineActions()[action]);
    id host = target.edit.timeline;
    if (target.items.count != 1 || ![host respondsToSelector:selector]) return @"Select one clip for color correction";
    id clip = target.items.firstObject;
    NSArray *before = SKVisibleEffects(clip);
    NSMethodSignature *signature = [host methodSignatureForSelector:selector];
    BOOL returnsBool = signature && !strcmp(signature.methodReturnType, @encode(BOOL));
    if (signature.numberOfArguments != 3 || [signature getArgumentTypeAtIndex:2][0] != '@' ||
        (!returnsBool && (!before || strcmp(signature.methodReturnType, @encode(void)))))
        return @"Cannot verify a color correction on this clip";
    if (![target matches]) return @"Color target changed";
    *uncertain = YES;
    if (returnsBool) {
        if (!((BOOL (*)(id, SEL, id))objc_msgSend)(host, selector, nil)) return @"Color correction was refused";
    } else {
        ((void (*)(id, SEL, id))objc_msgSend)(host, selector, nil);
        NSArray *after = SKVisibleEffects(clip);
        if (!after || after.count <= before.count) return @"Color correction unconfirmed. Inspect the selected clip";
    }
    return [target matches] ? nil : @"Color target changed during correction";
}

static NSString *SKPerformAction(NSDictionary *step, SKTimelineTarget *target, SKTimelineRequest *request,
                                 NSInteger delta, NSDictionary *clip, BOOL *uncertain) {
    // A wait step or an earlier action can let a dialog open between steps.
    NSString *dialog = SpliceKit_openDialogError()[@"error"];
    if (dialog && ![step[@"type"] isEqual:@"wait"]) return dialog;
    NSString *type = step[@"type"] ?: @"timeline", *name = step[@"action"];
    SpliceKitEditSession *edit = target.edit;
    id host = edit.timeline;
    double position = CMTimeGetSeconds(target.playhead);
    if (![target matches] || !request.active) return @"Project, layout, selection or playhead changed, or operation expired";
    if ([type isEqual:@"wait"]) {
        [request waitForSeconds:[(step[@"seconds"] ?: @0.5) doubleValue]];
        return request.active && [target matches] ? nil : @"Target changed or expired while waiting";
    }
    BOOL playback = [type isEqual:@"playback"];
    BOOL navigate = [type isEqual:@"timeline"] && [@[@"previousEdit", @"nextEdit"] containsObject:name];
    if ([type isEqual:@"seek"] || navigate || delta ||
        (playback && [@[@"goToStart", @"goToEnd"] containsObject:name])) {
        double start = edit.origin, end = [edit.rows.lastObject[@"end"] doubleValue];
        double seconds = [step[@"seconds"] doubleValue] + (target.projectOffsets ? start : 0);
        if (delta) seconds = MIN(end, MAX(start, position + delta * CMTimeGetSeconds(edit.frame)));
        else if (navigate) {
            BOOL next = [name isEqual:@"nextEdit"];
            seconds = next ? end : start;
            for (NSDictionary *row in edit.rows) {
                double boundary = [row[@"start"] doubleValue];
                if (next && boundary > position + 1e-7) seconds = MIN(seconds, boundary);
                if (!next && boundary < position - 1e-7) seconds = MAX(seconds, boundary);
            }
            if (fabs(seconds - position) < 1e-7) return @"No further edit point";
        } else if (playback) seconds = [name isEqual:@"goToStart"] ? start : end;
        if (seconds < start - 1e-7 || seconds > end + 1e-7 ||
            ![edit seek:[edit align:seconds direction:0]] || ![edit selectionIsItems:target.items] || ![edit matches])
            return @"Cannot verify seek on the original timeline";
        target.playhead = SKEditTime(host, @"playheadTime");
        target.needsSelection = YES;
        return nil;
    }
    if (playback) {
        NSDictionary *stepResult = SpliceKit_handlePlayback(step);
        if (![stepResult[@"status"] isEqual:@"ok"]) return stepResult[@"error"] ?: @"Playback action refused";
        return [target matches] ? nil : @"Playback changed the target";
    }
    if (clip || [type isEqual:@"effect"] ||
        ([type isEqual:@"timeline"] && [name isEqual:@"selectClipAtPlayhead"])) {
        NSDictionary *row = clip ?: [edit rowAt:position];
        double at = clip ? [clip[@"start"] doubleValue] : position;
        if (!row || [edit rowAt:at] != row) return @"Cannot identify one primary clip";
        NSString *failure = [edit selectAt:at];
        if (failure) {
            *uncertain = edit.selectionWarning != nil;
            return edit.selectionWarning ?: failure;
        }
        target.items = @[row[@"item"]];
        target.playhead = SKEditTime(host, @"playheadTime");
        if (![target matches]) return @"Selection was lost before the dependent action";
        target.needsSelection = NO;
        if ([name isEqual:@"selectClipAtPlayhead"] && !clip && [type isEqual:@"timeline"]) return nil;
    }
    if ([type isEqual:@"transition"] && target.needsSelection && target.items.count)
        return @"Deselect the old clip or select the intended edit after navigation";
    if ([type isEqual:@"effect"] || [type isEqual:@"transition"]) {
        *uncertain = YES;
        NSDictionary *result = [type isEqual:@"effect"] ? SpliceKit_applyBoundEffect(step, target, request)
                                                       : SpliceKit_applyBoundTransition(step, target, request);
        if ([type isEqual:@"transition"]) {
            target.transitionReceipt = result;
            *uncertain = [result[@"uncertain"] boolValue] || [result[@"status"] isEqual:@"ok"];
        }
        if (![result[@"status"] isEqual:@"ok"])
            return result[@"lastError"] ?: result[@"error"] ?: @"Effect or transition unconfirmed";
        if ([type isEqual:@"effect"] && ![target matches]) return @"Effect target changed";
        return nil;
    }
    BOOL navigation = [@[@"nextMarker", @"previousMarker", @"nextKeyframe", @"previousKeyframe"] containsObject:name];
    BOOL view = SKViewAction(name);
    BOOL independent = navigation || view ||
        [@[@"selectAll", @"deselectAll", @"addTransitionToAll", @"undo", @"redo", @"blade",
           @"addMarker", @"addTodoMarker", @"addChapterMarker", @"setRangeStart", @"setRangeEnd",
           @"clearRange", @"insertGap", @"insertPlaceholder", @"paste", @"pasteAsConnected",
           @"addBasicTitle", @"addBasicLowerThird"] containsObject:name] ||
        ([name isEqual:@"addTransition"] && !target.items.count);
    if (target.needsSelection && !independent)
        return @"Select the intended clip after moving the playhead";
    if (SKColorAction(name)) return SKApplyCorrection(target, name, uncertain);
    if ([name isEqual:@"delete"]) {
        NSString *failure = [edit deleteItems:target.items attempted:uncertain];
        if (failure) return failure;
        target.items = @[];
        if (![edit selectionIsItems:target.items]) return @"Deletion changed the selection. Inspect before continuing";
        target.playhead = SKEditTime(host, @"playheadTime");
        return nil;
    }
    if ([name isEqual:@"blade"]) {
        NSString *failure = [edit bladeAt:[edit align:position direction:0]];
        *uncertain = [[edit mutationFailure:failure][@"uncertain"] boolValue] || edit.selectionWarning;
        if (failure || edit.selectionWarning) return edit.selectionWarning ?: failure;
        target.items = SKEditSelection(host);
        target.needsSelection = YES;
        return nil;
    }
    if ([@[@"addMarker", @"addTodoMarker", @"addChapterMarker"] containsObject:name]) {
        NSString *kind = [name isEqual:@"addTodoMarker"] ? @"todo" : [name isEqual:@"addChapterMarker"] ? @"chapter" : @"standard";
        *uncertain = YES;
        NSDictionary *receipt = SpliceKit_addMarkers(edit, @[@{@"time":@(position - edit.origin), @"kind":kind}]);
        return [receipt[@"status"] isEqual:@"ok"] ? nil : receipt[@"lastError"] ?: @"Marker unconfirmed";
    }
    if ([name isEqual:@"addTransition"] || [name isEqual:@"addTransitionToAll"]) {
        NSDictionary *r = SKInsertTransition(target, request, [step[@"freezeExtend"] boolValue],
                                              [name isEqual:@"addTransitionToAll"]);
        target.transitionReceipt = r;
        *uncertain = [r[@"uncertain"] boolValue] || [r[@"status"] isEqual:@"ok"];
        return [r[@"status"] isEqual:@"ok"] ? nil : r[@"lastError"] ?: r[@"error"] ?: @"Transition unconfirmed";
    }
    if ([@[@"selectAll", @"deselectAll"] containsObject:name]) {
        BOOL clear = [name isEqual:@"deselectAll"];
        NSArray *items = clear ? @[] : [edit.rows valueForKey:@"item"];
        SEL select = clear ? @selector(deselectAll:) : @selector(selectAll:);
        if (![host respondsToSelector:select]) return @"Selection action unavailable";
        ((void (*)(id, SEL, id))objc_msgSend)(host, select, nil);
        if (![edit selectionIsItems:items] || ![edit matches]) {
            [edit restoreItems:target.items affected:nil];
            return edit.selectionWarning ?: @"Cannot confirm selection";
        }
        target.items = items;
        target.needsSelection = clear;
        return nil;
    }
    if ([name isEqual:@"undo"] || [name isEqual:@"redo"]) {
        id manager = SKEditObject(SKEditObject(edit.library, @"libraryDocument"), @"undoManager");
        SEL can = [name isEqual:@"undo"] ? @selector(canUndo) : @selector(canRedo);
        SEL operation = NSSelectorFromString(name);
        if (![manager respondsToSelector:can] || ![manager respondsToSelector:operation] ||
            !((BOOL (*)(id, SEL))objc_msgSend)(manager, can) || ![target matches])
            return @"No matching project undo manager or operation";
        *uncertain = YES;
        ((void (*)(id, SEL))objc_msgSend)(manager, operation);
        return nil;
    }

    // Never redirect a bound edit through another responder or reinterpret a
    // selector taking non-object arguments as a simple IBAction.
    SEL selector = NSSelectorFromString(SpliceKit_timelineActions()[name]);
    NSMethodSignature *sig = [host methodSignatureForSelector:selector];
    BOOL noArgs = sig.numberOfArguments == 2;
    BOOL returnsBool = sig && !strcmp(sig.methodReturnType, @encode(BOOL));
    if (![host respondsToSelector:selector] || !sig ||
        (!noArgs && (sig.numberOfArguments != 3 || [sig getArgumentTypeAtIndex:2][0] != '@')) ||
        (!returnsBool && strcmp(sig.methodReturnType, @encode(void)))) return @"No compatible timeline action";
    if (([name hasPrefix:@"retime"] || [@[@"copy", @"cut", @"disable", @"removeEffects", @"pasteEffects",
           @"liftFromPrimaryStoryline", @"detachAudio", @"freezeFrame"] containsObject:name]) && !target.items.count)
        return @"This action requires a verified clip selection";
    BOOL bypass = SKBypassAction(name);
    NSArray *before = bypass ? SKBypassSnapshot(target.items, name) : nil;
    if (bypass && !before) return @"Select clips with a readable effect bypass state before toggling";
    if (![target matches] || !request.active) return @"Target changed before action";
    *uncertain = YES;
    if (returnsBool) {
        BOOL ok = noArgs ? ((BOOL (*)(id, SEL))objc_msgSend)(host, selector)
                         : ((BOOL (*)(id, SEL, id))objc_msgSend)(host, selector, nil);
        if (!ok) return @"Timeline action was refused";
        if (!navigation && !bypass) return nil;
    } else if (noArgs) ((void (*)(id, SEL))objc_msgSend)(host, selector);
    else ((void (*)(id, SEL, id))objc_msgSend)(host, selector, nil);
    if (![edit active]) return @"Original project lost during action";
    if (bypass) {
        if (![target matches] || !SKBypassChanged(before, SKBypassSnapshot(target.items, name)) ||
            ![target matches]) return @"Effect bypass change unconfirmed. Inspect the selected clips before retrying";
        return nil;
    }
    if ([name isEqual:@"selectToPlayhead"]) return @"Range selection unconfirmed. Inspect before continuing";
    if (![edit matches]) return nil; // A structural edit is observable in the captured spine.
    if (navigation) {
        target.needsSelection = YES;
        CMTime live = SKEditTime(host, @"playheadTime");
        if (!CMTIME_IS_NUMERIC(live) || !CMTimeCompare(target.playhead, live)) return @"Navigation was ignored";
        target.playhead = live;
        return nil;
    }
    if (view) return nil;
    return @"Action dispatched without a verifiable result. Inspect before retrying";
}

// Only a documented structural change may replace the captured layout.
// Neither a notification selecting another clip nor a same-path relink is
// evidence that a requested timeline command ran.
static BOOL SKCanRebind(SKTimelineTarget *before, SKTimelineTarget *after, NSString *type, NSString *action) {
    if (!after || before.edit.timeline != after.edit.timeline || before.edit.sequence != after.edit.sequence ||
        before.edit.primary != after.edit.primary || before.edit.library != after.edit.library ||
        (after.items.count && !SKEditSameItems(before.items, after.items))) return NO;
    BOOL expected = [type isEqual:@"transition"] || ([type isEqual:@"timeline"] && (
        [action hasPrefix:@"retime"] || [action hasPrefix:@"trim"] || [action hasPrefix:@"insert"] ||
        [action hasPrefix:@"nudge"] || [action hasPrefix:@"paste"] ||
        [@[@"addTransition", @"addTransitionToAll", @"undo", @"redo", @"cut", @"joinClips", @"bladeAll",
           @"replaceWithGap", @"detachAudio", @"freezeFrame", @"connectToPrimaryStoryline", @"appendEdit",
           @"overwriteEdit", @"createCompoundClip", @"breakApartClipItems", @"extendEditToPlayhead",
           @"liftFromPrimaryStoryline", @"overwriteToPrimaryStoryline"] containsObject:action]));
    if (!expected || [before.edit matches]) return NO;
    BOOL layout = before.edit.rows.count != after.edit.rows.count;
    for (NSDictionary *old in before.edit.rows) {
        BOOL found = NO;
        for (NSDictionary *row in after.edit.rows) {
            if (old[@"item"] != row[@"item"]) continue;
            found = YES;
            NSDictionary *oldMedia = old[@"source"], *newMedia = row[@"source"];
            if (old[@"media"] != row[@"media"] || newMedia[@"unavailable"] ||
                ![(oldMedia[@"file"] ?: NSNull.null) isEqual:newMedia[@"file"] ?: NSNull.null] ||
                ![(oldMedia[@"path"] ?: NSNull.null) isEqual:newMedia[@"path"] ?: NSNull.null]) return NO;
            if (![old[@"range"] isEqual:row[@"range"]] || ![oldMedia isEqual:newMedia]) layout = YES;
            break;
        }
        if (!found) layout = YES;
    }
    return layout;
}

static NSDictionary *SKRunActions(NSDictionary *params, SKTimelineTarget *target, SKTimelineRequest *request) {
    NSArray *actions = params[@"actions"];
    NSNumber *clipCount = params[@"clipCount"];
    NSString *failure = SKBatchIssue(params);
    if (failure) return @{@"error":failure};
    if (!request.active || ![target matches]) return @{@"error":@"No current project with a verifiable selection and playhead"};
    SpliceKitEditSession *original = target.edit;
    NSTimeInterval expires = target.expires;
    BOOL (^active)(void) = ^BOOL{ return request.active && (!expires || NSProcessInfo.processInfo.systemUptime < expires); };
    original.mayEdit = active;
    NSMutableArray *clips = [NSMutableArray array];
    NSUInteger count = actions.count;
    if (clipCount) {
        NSDictionary *first = [original rowAt:CMTimeGetSeconds(target.playhead)];
        if (!first) return @{@"error":@"Position the playhead over a primary clip"};
        BOOL started = NO;
        for (NSDictionary *row in original.rows) {
            if (first == row) started = YES;
            if (!started || [row[@"source"][@"class"] containsString:@"Transition"]) continue;
            if (![row[@"source"][@"lane"] isEqual:@0] || row[@"source"][@"unavailable"] ||
                [original rowAt:[row[@"start"] doubleValue]] != row)
                return @{@"error":@"Cannot identify every clip in the requested range"};
            [clips addObject:row];
            if (clips.count == clipCount.unsignedIntegerValue) break;
        }
        count = clips.count;
        if (!count || count > 1000 || count < clipCount.unsignedIntegerValue)
            return @{@"error":@"Requested clip count unavailable. Select up to 1000 clips from this position"};
    }
    NSMutableArray *results = [NSMutableArray array], *receipts = [NSMutableArray array];
    for (NSUInteger i = 0; i < count; ++i) {
        NSDictionary *step = actions[clipCount ? 0 : i];
        NSString *type = step[@"type"] ?: @"timeline", *name = step[@"action"];
        NSUInteger repeat = [step[@"repeat"] unsignedIntegerValue] ?: 1;
        NSInteger frame = [type isEqual:@"playback"] ? SKFrameStep(name) : 0;
        NSUInteger stride = frame ? repeat : 1;
        NSMutableArray *transitions = [NSMutableArray array];
        for (NSUInteger j = 0; j < repeat; j += stride) {
            BOOL uncertain = NO;
            BOOL eligible = request.active && [original active] && [target matches];
            if (!eligible) return SKActionResult(results, receipts, transitions, count, j, j, NO, @"Target changed or request expired");
            target.transitionReceipt = nil;
            request.progress = SKActionResult(results, receipts, transitions, count, j + stride, j, YES,
                                               @"Action timed out. Inspect before retrying");
            @try {
                failure = SKPerformAction(step, target, request, frame * (NSInteger)stride,
                                          clipCount ? clips[i] : nil, &uncertain);
                if (!failure && (![original active] || !request.active))
                    failure = @"Project changed or request expired during action";
                if (!failure && ![target matches]) {
                    // A successful structural operation may replace objects, but
                    // cannot move a dependent action to another editor or library.
                    SKTimelineTarget *after = clipCount ? nil : [SKTimelineTarget capture];
                    if (![original active] || !SKCanRebind(target, after, type, name)) {
                        failure = @"Target lost after action. Inspect before continuing";
                    } else {
                        target.edit = after.edit;
                        target.edit.mayEdit = active;
                        if (CMTimeCompare(target.playhead, after.playhead)) target.needsSelection = YES;
                        target.playhead = after.playhead;
                        target.items = after.items;
                    }
                }
            } @catch (NSException *exception) {
                failure = exception.reason ?: @"Action raised an exception";
                uncertain = YES;
            }
            if (target.transitionReceipt) [transitions addObject:target.transitionReceipt];
            if (failure) return SKActionResult(results, receipts, transitions, count, j + stride, j, uncertain, failure);
        }
        [receipts addObject:SKStepReceipt(@{@"index":@(i), @"attempted":@(repeat), @"completed":@(repeat),
                              @"confirmed":@YES, @"uncertain":@NO}, transitions)];
        NSString *description = ([type isEqual:@"seek"] || [type isEqual:@"wait"]) ?
            [NSString stringWithFormat:@"%@ %.2fs", type, [(step[@"seconds"] ?: @0.5) doubleValue]] :
            [NSString stringWithFormat:@"%@.%@", type, name ?: step[@"name"] ?: step[@"effectID"]];
        [results addObject:repeat > 1 ? [description stringByAppendingFormat:@" x%lu", (unsigned long)repeat] : description];
    }
    return SKActionResult(results, receipts, nil, count, 0, 0, NO, nil);
}

NSDictionary *SpliceKit_handleBatchActions(NSDictionary *params) {
    NSString *issue = SKBatchIssue(params);
    if (issue) return @{@"error":issue};
    SKTimelineRequest *request = [SKTimelineRequest new];
    SpliceKit_executeOnMainThread(^{
        @try {
            id token = params[@"expectedPlanToken"];
            SKTimelineTarget *target = token ? SKConsumePlan(token) : [SKTimelineTarget capture];
            if (token && !target) {
                request.reply = @{@"error":@"Action plan expired, consumed or changed. Request a fresh plan"};
                return;
            }
            request.reply = SKRunActions(params, target, request);
        } @catch (NSException *exception) {
            request.reply = request.progress ?: @{@"error":exception.reason ?: @"Cannot verify action batch"};
        }
    });
    NSDictionary *reply = request.reply;
    if (!reply) request.cancelled = YES;
    return reply ?: request.progress ?: @{@"error":@"Action batch expired before dispatch"};
}
