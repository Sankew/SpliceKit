// Included by the server's dispatcher. Gemma uses the in-process bridge and
// Apple Intelligence+ opens one TCP connection per tool. The lifetime here
// is one model query, independent of either transport or a standard AI plan.
#pragma once

@interface SKAgentState : NSObject
@property (strong) SKTimelineTarget *target;
@property (strong) NSMutableArray *confirmed;
@property (copy) NSDictionary *failure;
@property NSTimeInterval deadline;
@property BOOL busy, positioned, dependent;
@property (strong) SKTimelineRequest *inFlight;
@end
@implementation SKAgentState @end

static NSMutableDictionary<NSString *, SKAgentState *> *SKAgents(void) {
    static NSMutableDictionary *states;
    if (!states) states = [NSMutableDictionary dictionary];
    return states;
}

NSString *SpliceKit_beginAgentActions(void) {
    NSString *token = NSUUID.UUID.UUIDString;
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 285;
    SpliceKit_executeOnMainThread(^{
        SKAgentState *state = [SKAgentState new];
        state.target = [SKTimelineTarget capture];
        state.deadline = deadline;
        state.confirmed = [NSMutableArray array];
        SKAgents()[token] = state;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 310 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            [SKAgents() removeObjectForKey:token];
        });
    });
    return token;
}

NSString *SpliceKit_endAgentActions(NSString *token) {
    __block NSString *message = @"The agent operation expired. Inspect the timeline before retrying";
    SpliceKit_executeOnMainThread(^{
        SKAgentState *state = SKAgents()[token];
        if (state) {
            state.inFlight.cancelled = YES;
            if (!state.busy) message = state.failure[@"error"][@"message"];
            [SKAgents() removeObjectForKey:token];
        }
    });
    return message;
}

static NSDictionary *SKAgentFailure(SKAgentState *state, NSString *reason, NSDictionary *receipt) {
    if (state.failure) return state.failure;
    NSArray *prior = [state.confirmed copy] ?: @[];
    NSString *message = [NSString stringWithFormat:@"%@. Confirmed %lu earlier tool call(s)%@. Inspect before retrying",
        reason ?: @"Agent operation stopped", (unsigned long)prior.count,
        prior.count ? [NSString stringWithFormat:@" (%@)", [prior componentsJoinedByString:@", "]] : @""];
    NSMutableDictionary *data = [@{@"confirmedActions":prior, @"confirmedCount":@(prior.count)} mutableCopy];
    if (receipt) data[@"receipt"] = receipt;
    NSDictionary *failure = @{@"error":@{@"code":@(-32000), @"message":message, @"data":data}};
    state.failure = failure;
    state.inFlight.cancelled = YES;
    return failure;
}

static BOOL SKIndependentMenu(NSArray *path) {
    if (![path isKindOfClass:NSArray.class] || path.count < 2) return NO;
    return [@[@"Window", @"View", @"Help"] containsObject:path[0]] ||
        ([path[0] isEqual:@"File"] && [@[@"New", @"Open Library", @"Import"] containsObject:path[1]]);
}

static NSDictionary *SKAgentTimelineCall(SKAgentState *state, NSString *method, NSDictionary *params,
                                          SKTimelineRequest *operation) {
    SKTimelineTarget *target = state.target;
    SpliceKitEditSession *edit = target.edit;
    if (![target matches] || !operation.active) return @{@"error":@"Original project, selection or playhead lost"};
    if ([method isEqual:@"timeline.batchActions"]) {
        NSDictionary *batch = SKRunActions(params, target, operation);
        if ([batch[@"status"] isEqual:@"ok"]) {
            NSDictionary *last = [params[@"actions"] lastObject];
            state.positioned = !([last[@"action"] isEqual:@"selectClipAtPlayhead"] ||
                [last[@"type"] isEqual:@"effect"] || params[@"clipCount"]);
        }
        return batch;
    }
    if ([method isEqual:@"timeline.action"] || [method isEqual:@"playback.action"] ||
        [method isEqual:@"playback.seekToTime"] || [method isEqual:@"transitions.apply"]) {
        NSMutableDictionary *step = [params mutableCopy];
        step[@"type"] = [method isEqual:@"timeline.action"] ? @"timeline" :
            [method isEqual:@"playback.action"] ? @"playback" :
            [method isEqual:@"playback.seekToTime"] ? @"seek" : @"transition";
        NSString *action = step[@"action"];
        if (state.positioned && ([action isEqual:@"delete"] || [action isEqual:@"cut"] ||
            SKColorAction(action) || [action hasPrefix:@"retime"]))
            return @{@"error":@"Select the intended clip after moving the playhead"};
        NSDictionary *r = SKRunActions(@{@"actions":@[step]}, target, operation);
        if ([r[@"status"] isEqual:@"ok"]) {
            if ([action isEqual:@"selectClipAtPlayhead"]) state.positioned = NO;
            if ([step[@"type"] isEqual:@"seek"] || [step[@"type"] isEqual:@"playback"] ||
                [@[@"nextEdit", @"previousEdit", @"nextMarker", @"previousMarker"] containsObject:action])
                state.positioned = YES;
        }
        return r;
    }
    if ([method isEqual:@"timeline.selectClipInLane"]) {
        NSDictionary *selection = SpliceKit_handleSelectClipAtPlayheadLane(params);
        if (selection[@"error"]) return selection;
        id item = SpliceKit_resolveHandle(selection[@"handle"]);
        if (!item || ![edit matches] || ![edit selectionIsItems:@[item]] ||
            CMTimeCompare(target.playhead, SKEditTime(edit.timeline, @"playheadTime")))
            return @{@"error":@"Lane selection was not confirmed"};
        target.items = @[item];
        state.positioned = NO;
        return selection;
    }
    if ([method isEqual:@"effects.apply"] || [method isEqual:@"inspector.set"]) {
        if (state.positioned || target.items.count != 1 ||
            SpliceKit_getSelectedTimelineItem(edit.timeline) != target.items.firstObject || ![target matches])
            return @{@"error":@"Select one verified timeline clip before editing"};
        if ([method isEqual:@"effects.apply"]) return SpliceKit_applyBoundEffect(params, target, operation);
        return SpliceKit_handleInspectorSet(params);
    }
    if ([method isEqual:@"timeline.bladeAtTimes"] || [method isEqual:@"timeline.addMarkers"]) {
        BOOL blade = [method isEqual:@"timeline.bladeAtTimes"];
        NSDictionary *r = blade ? SKBladeForEdit(params, edit) : SKAddMarkersForEdit(params, edit);
        if (blade && [r[@"status"] isEqual:@"ok"]) {
            target.playhead = SKEditTime(edit.timeline, @"playheadTime");
            target.items = SKEditSelection(edit.timeline);
            state.positioned = YES;
        }
        return r;
    }
    if ([method isEqual:@"timeline.setRange"]) return SpliceKit_handleSetRange(params);
    if ([method isEqual:@"transcript.deleteSilences"]) {
        // Nested transcript dispatch has its own reply slot and shares this deadline.
        SKTimelineRequest *editRequest = [SKTimelineRequest new];
        editRequest.deadline = operation.deadline;
        editRequest.parent = operation;
        return SKDeleteTranscriptSilences(params, editRequest);
    }
    if ([method isEqual:@"share.export"] && !state.dependent) return SpliceKit_handleShareExport(params);
    if ([method isEqual:@"roles.assign"] || [method isEqual:@"menu.execute"] || [method isEqual:@"share.export"])
        return @{@"error":@"Menu responders cannot verify the dependent clip or range. Use a bound timeline command"};
    return @{@"error":@"This tool cannot verify an agent edit target"};
}

// A refusal latches for the rest of the query. In particular, a follow-up
// request on a new socket cannot turn a failed selection into a new binding.
static NSDictionary *SKAgentRequest(id token, NSString *method, NSDictionary *params, SKMixerSession *session) {
    if (![token isKindOfClass:NSString.class] || ![token length])
        return SKAgentFailure(nil, @"Invalid agent operation", nil);
    BOOL scene = [method isEqual:@"scene.detect"];
    BOOL read = [@[@"timeline.getDetailedState", @"playback.getPosition", @"timeline.getSelectedClips",
        @"transitions.list", @"effects.list", @"effects.getClipEffects", @"inspector.get", @"transcript.getState",
        @"viewer.capture", @"timeline.capture", @"backgroundRender.status", @"timeline.analyze", @"fcpxml.generate"]
        containsObject:method] || (scene && [params[@"action"] ?: @"detect" isEqual:@"detect"]);
    BOOL independent = [@[@"project.open", @"transcript.open", @"view.toggle", @"fcpxml.import",
        @"urlImport.import", @"backgroundRender.control"] containsObject:method] ||
        ([method isEqual:@"menu.execute"] && SKIndependentMenu(params[@"menuPath"]));
    BOOL projectTool = [@[@"captions.generate", @"fcpxml.export"] containsObject:method];
    SKTimelineRequest *operation = [SKTimelineRequest new];
    __block SKAgentState *state;
    __block NSDictionary *rejection;
    SpliceKit_executeOnMainThread(^{
        state = SKAgents()[token];
        if (!state || state.busy || !operation.active || [params[@"async"] boolValue] ||
            NSProcessInfo.processInfo.systemUptime >= state.deadline) {
            rejection = SKAgentFailure(state, @"Agent operation expired, concurrent or asynchronous", nil);
        } else if (!read && state.failure) {
            rejection = state.failure;
        } else if (state.dependent && [method isEqual:@"captions.generate"]) {
            rejection = SKAgentFailure(state, @"Caption generation cannot carry a previous clip selection", nil);
        } else if (!read && !independent && ![state.target matches]) {
            rejection = SKAgentFailure(state, @"Original project, layout, selection or playhead changed", nil);
        } else {
            state.busy = YES;
            state.inFlight = operation;
            operation.deadline = (scene || independent || projectTool || read) ? state.deadline :
                                 MIN(state.deadline, operation.deadline);
            state.target.edit.mayEdit = ^BOOL{ return operation.active; };
        }
    });
    if (rejection) return rejection;
    if (!state) return SKAgentFailure(nil, @"Could not bind the agent request", nil);
    @try {
        if ([method isEqual:@"playback.getPosition"]) {
            operation.reply = @{@"result":SpliceKit_handlePlaybackGetPosition(params)};
        } else if (read || independent || projectTool) {
            operation.reply = SpliceKit_handleSessionRequest(@{@"method":method, @"params":params}, session);
        } else if (scene) {
            NSDictionary *r = SKDetectScenes(params, state.target.edit, state.target);
            operation.reply = @{@"result":r};
        } else {
            SpliceKit_executeOnMainThread(^{
                if (!operation.active || state.failure) return;
                NSDictionary *r = SKAgentTimelineCall(state, method, params, operation);
                if (r) operation.reply = @{@"result":r};
            });
        }
    } @catch (NSException *exception) {
        operation.reply = @{@"result":@{@"error":exception.reason ?: @"Unconfirmed agent operation"}};
    }
    if (!operation.reply) operation.cancelled = YES;
    __block NSDictionary *response;
    SpliceKit_executeOnMainThread(^{
        NSDictionary *r = operation.reply[@"result"];
        state.busy = NO;
        state.inFlight = nil;
        state.target.edit.mayEdit = nil;
        if (read) { response = operation.reply; return; }
        NSString *failure = operation.reply[@"error"][@"message"] ?: r[@"error"] ?: r[@"lastError"] ?: r[@"warning"];
        if (!failure && (!operation.active || !r || [@[@"partial", @"error"] containsObject:r[@"status"]]))
            failure = @"Agent operation timed out or was not fully confirmed";
        if (!failure && !independent && !projectTool && ![state.target matches]) {
            BOOL terminal = [method isEqual:@"timeline.setRange"] || [method isEqual:@"transcript.deleteSilences"] || scene;
            if (!terminal || ![state.target.edit active]) failure = @"Agent edit target changed during dispatch";
            // A verified range or transcript operation is terminal for clip-dependent work.
            else state.target = nil;
        }
        if (failure || state.failure) {
            response = SKAgentFailure(state, failure, r ?: operation.progress);
        } else {
            if (!independent) state.dependent = YES;
            [state.confirmed addObject:SKActionName(params[@"action"]) ? params[@"action"] : method];
            response = operation.reply;
        }
    });
    return response ?: SKAgentFailure(nil, @"Agent response could not be verified", nil);
}

// The palette can hold a preview while the user changes projects. Its action
// list consumes the same single-use binding as a standard command.ai plan.
NSString *SpliceKit_capturePalettePlan(void) {
    __block NSString *token;
    SpliceKit_executeOnMainThread(^{ token = SKIssuePlan([SKTimelineTarget capture]); });
    return token;
}

static BOOL SKExpandPaletteActions(NSArray *actions, NSMutableArray *flat, NSUInteger depth) {
    if (![actions isKindOfClass:NSArray.class] || !actions.count || depth > 8) return NO;
    for (NSDictionary *step in actions) {
        if (![step isKindOfClass:NSDictionary.class] || flat.count >= 1000) return NO;
        if ([step[@"type"] isEqual:@"repeat_pattern"]) {
            NSNumber *count = step[@"count"];
            if (!SpliceKit_validSeconds(count) || count.doubleValue != count.integerValue ||
                count.integerValue < 1 || count.integerValue > 1000) return NO;
            for (NSUInteger j = 0; j < count.unsignedIntegerValue; ++j)
                if (!SKExpandPaletteActions(step[@"actions"], flat, depth + 1)) return NO;
        } else [flat addObject:step];
    }
    return YES;
}

NSDictionary *SpliceKit_executePalettePlan(NSString *token, NSArray *actions) {
    NSMutableArray *flat = [NSMutableArray array];
    if (!SKExpandPaletteActions(actions, flat, 0)) return @{@"error":@"Invalid or oversized action pattern"};
    NSDictionary *first = flat.firstObject;
    if (flat.count == 1 && [first[@"type"] isEqual:@"menu"] && SKIndependentMenu(first[@"path"]))
        return SpliceKit_handleMenuExecute(@{@"menuPath":first[@"path"]});
    if (!token.length) return @{@"error":@"Plan requires a verifiable project and selection"};
    if (flat.count == 1 && [@[@"scene_detect", @"scene_markers"] containsObject:first[@"type"]]) {
        NSString *action = [first[@"type"] isEqual:@"scene_detect"] ? @"detect" : @"markers";
        return SpliceKit_handleDetectSceneChanges(@{@"action":action, @"expectedPlanToken":token});
    }
    return SpliceKit_handleBatchActions(@{@"actions":flat, @"expectedPlanToken":token});
}
