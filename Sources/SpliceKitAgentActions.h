// Included by the server's dispatcher. Gemma uses the in-process bridge and
// Apple Intelligence+ opens one TCP connection per tool. The lifetime here
// is one model query, independent of either transport or a standard AI plan.
#pragma once

@interface SKAgentState : NSObject
@property (strong) SKTimelineTarget *target;
@property (strong) NSMutableArray *confirmed;
@property (copy) NSDictionary *failure;
@property NSTimeInterval deadline;
@property BOOL busy, dependent;
@property (strong) SKTimelineRequest *inFlight;
@end
@implementation SKAgentState @end

static NSMutableDictionary<NSString *, SKAgentState *> *SKAgents(void) {
    static NSMutableDictionary *states;
    if (!states) states = [NSMutableDictionary dictionary];
    return states;
}

static void SKRegisterAgent(NSString *token, SKTimelineTarget *target, NSTimeInterval deadline) {
    SKAgentState *state = [SKAgentState new];
    state.target = target;
    state.deadline = deadline;
    state.confirmed = [NSMutableArray array];
    SKAgents()[token] = state;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 310 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        [SKAgents() removeObjectForKey:token];
    });
}

NSString *SpliceKit_beginAgentActions(void) {
    NSString *token = NSUUID.UUID.UUIDString;
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 285;
    SpliceKit_executeOnMainThread(^{
        SKRegisterAgent(token, [SKTimelineTarget capture], deadline);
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
    if (receipt[@"receipts"] && receipt[@"failedIndex"])
        message = [message stringByAppendingFormat:@" %@", SKActionFailureSummary(receipt)];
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

// A standalone tool has no batch repeat, type or selection override.
static BOOL SKAgentEffectArguments(NSDictionary *params) {
    return SKOnlyKeys(params, @[@"name", @"effectID"]) && params.count == 1 &&
        SKActionName(params[@"name"] ?: params[@"effectID"]);
}

static NSString *SKAgentStepType(NSString *method) {
    return (@{@"timeline.action":@"timeline", @"playback.action":@"playback",
              @"playback.seekToTime":@"seek", @"transitions.apply":@"transition"})[method];
}

static NSDictionary *SKAgentStep(NSString *type, NSDictionary *params) {
    if ((params[@"type"] && ![params[@"type"] isEqual:type]) || !SKStepFields(params, type)) return nil;
    NSMutableDictionary *step = [params mutableCopy];
    step[@"type"] = type;
    return step;
}

static NSDictionary *SKAgentTimelineCall(SKAgentState *state, NSString *method, NSDictionary *params,
                                          SKTimelineRequest *operation) {
    SKTimelineTarget *target = state.target;
    SpliceKitEditSession *edit = target.edit;
    if (![target matches] || !operation.active) return @{@"error":@"Original project, selection or playhead lost"};
    if ([method isEqual:@"timeline.batchActions"]) {
        if (!SKOnlyKeys(params, @[@"actions", @"clipCount"])) return @{@"error":@"Unsupported agent batch fields"};
        return SKRunActions(params, target, operation);
    }
    NSString *type = SKAgentStepType(method);
    if (type) {
        NSDictionary *step = SKAgentStep(type, params);
        if (!step) return @{@"error":@"Unsupported or conflicting agent action fields"};
        return SKRunActions(@{@"actions":@[step]}, target, operation);
    }
    if ([method isEqual:@"timeline.selectClipInLane"]) {
        NSDictionary *selection = SpliceKit_handleSelectClipAtPlayheadLane(params);
        if (selection[@"error"]) return selection;
        id item = SpliceKit_resolveHandle(selection[@"handle"]);
        if (!item || ![edit matches] || ![edit selectionIsItems:@[item]] ||
            CMTimeCompare(target.playhead, SKEditTime(edit.timeline, @"playheadTime")))
            return @{@"error":@"Lane selection was not confirmed"};
        target.items = @[item];
        target.needsSelection = NO;
        return selection;
    }
    if ([method isEqual:@"effects.apply"] || [method isEqual:@"inspector.set"]) {
        if ([method isEqual:@"effects.apply"] && !SKAgentEffectArguments(params))
            return @{@"error":@"Supply only one effect name or effectID"};
        if (target.needsSelection || target.items.count != 1 ||
            SpliceKit_getSelectedTimelineItem(edit.timeline) != target.items.firstObject || ![target matches])
            return @{@"error":@"Select one verified timeline clip before editing"};
        if ([method isEqual:@"effects.apply"]) return SpliceKit_applyBoundEffect(params, target, operation);
        return SpliceKit_handleInspectorSet(params);
    }
    if ([method isEqual:@"timeline.bladeAtTimes"] || [method isEqual:@"timeline.addMarkers"]) {
        BOOL blade = [method isEqual:@"timeline.bladeAtTimes"];
        NSDictionary *r = blade ? SKBladeForEdit(params, edit, operation) : SKAddMarkersForEdit(params, edit);
        if (blade && [r[@"status"] isEqual:@"ok"]) {
            target.playhead = SKEditTime(edit.timeline, @"playheadTime");
            target.items = SKEditSelection(edit.timeline);
            target.needsSelection = YES;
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
        if (!SKFreezeOption(params[@"async"])) {
            rejection = SKAgentFailure(state, @"The async option must be a Boolean", nil);
        } else if (!state || state.busy || !operation.active || [params[@"async"] boolValue] ||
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

// Plans are indivisible. A misspelled selection, invalid repeat, or a
// truncated prefix must never authorize a surviving destructive suffix.
static BOOL SKPlanShape(NSArray *actions, NSUInteger depth) {
    if (![actions isKindOfClass:NSArray.class] || depth > 8 || !actions.count || actions.count > 10) return NO;
    for (NSDictionary *step in actions) {
        if (![step isKindOfClass:NSDictionary.class]) return NO;
        NSString *type = step[@"type"] ?: @"timeline";
        if (!SKActionName(type)) return NO;
        NSArray *keys;
        if ([type isEqual:@"repeat_pattern"]) {
            keys = @[@"type", @"count", @"actions"];
            if (!SKPlanShape(step[@"actions"], depth + 1)) return NO;
        } else if ([type isEqual:@"menu"] || [@[@"scene_detect", @"scene_markers"] containsObject:type]) {
            if (depth || actions.count != 1 || (step[@"repeat"] &&
                (!SpliceKit_validSeconds(step[@"repeat"]) || ![step[@"repeat"] isEqual:@1]))) return NO;
            keys = @[@"type", @"repeat"];
            if ([type isEqual:@"menu"]) {
                if (!SKIndependentMenu(step[@"path"])) return NO;
                for (id part in step[@"path"]) if (!SKActionName(part)) return NO;
                keys = [keys arrayByAddingObject:@"path"];
            }
        } else {
            if (!SKStepFields(step, type) || (([type isEqual:@"seek"] || [type isEqual:@"wait"]) && !step[@"seconds"]))
                return NO;
            continue;
        }
        if (!SKOnlyKeys(step, keys)) return NO;
    }
    return YES;
}

NSString *SKValidateStandardPlan(NSArray *actions) {
    if (!SKPlanShape(actions, 0)) return @"Incomplete or ambiguous AI action list. No actions submitted";
    NSMutableArray *flat = [NSMutableArray array];
    if (!SKExpandPaletteActions(actions, flat, 0)) return @"Invalid or oversized AI action pattern";
    NSString *type = flat.firstObject[@"type"] ?: @"timeline";
    if ([@[@"menu", @"scene_detect", @"scene_markers"] containsObject:type]) return nil;
    return SKValidateActions(flat, nil);
}

// Foundation collapses duplicate object keys. Count the separators
// outside JSON strings at every level of the original UTF-8 payload as a
// check that parsing did not silently replace a prerequisite or option.
static NSUInteger SKPlanMemberCount(id node) {
    NSUInteger count = 0;
    if ([node isKindOfClass:NSDictionary.class]) {
        count = [node count];
        for (id value in [node allValues]) count += SKPlanMemberCount(value);
    } else if ([node isKindOfClass:NSArray.class]) {
        for (id value in node) count += SKPlanMemberCount(value);
    }
    return count;
}

static BOOL SKPlanMembersPreserved(NSData *output, id actions) {
    const uint8_t *bytes = output.bytes;
    if (!output.length || memchr(bytes, 0, output.length)) return NO;
    BOOL quoted = NO;
    NSUInteger members = 0;
    for (NSUInteger i = 0; i < output.length; ++i) {
        if (quoted && bytes[i] == '\\') ++i;
        else if (bytes[i] == '"') quoted = !quoted;
        else if (!quoted && bytes[i] == ':') ++members;
    }
    return !quoted && members == SKPlanMemberCount(actions);
}

id SKParseActionJSON(NSData *output) {
    if (!output.length) return nil;
    id parsed = [NSJSONSerialization JSONObjectWithData:output options:0 error:nil];
    return parsed && SKPlanMembersPreserved(output, parsed) ? parsed : nil;
}

// Static mapping from Gemma tool names to bridge methods
NSDictionary *SpliceKit_gemmaToolBridgeMap(void) {
    static NSDictionary *map = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        map = @{
            @"timeline_action":          @"timeline.action",
            @"playback_action":          @"playback.action",
            @"seek_to_time":             @"playback.seekToTime",
            @"get_timeline_clips":       @"timeline.getDetailedState",
            @"get_playhead_position":    @"playback.getPosition",
            @"get_selected_clips":       @"timeline.getSelectedClips",
            @"apply_transition":         @"transitions.apply",
            @"list_transitions":         @"transitions.list",
            @"apply_effect":             @"effects.apply",
            @"list_effects":             @"effects.list",
            @"get_clip_effects":         @"effects.getClipEffects",
            @"get_inspector_properties": @"inspector.get",
            @"set_inspector_property":   @"inspector.set",
            @"execute_menu_command":      @"menu.execute",
            @"open_project":             @"project.open",
            @"open_transcript":          @"transcript.open",
            @"get_transcript":           @"transcript.getState",
            @"delete_transcript_silences": @"transcript.deleteSilences",
            @"generate_captions":        @"captions.generate",
            @"generate_fcpxml":          @"fcpxml.generate",
            @"import_fcpxml":            @"fcpxml.import",
            @"import_url":               @"urlImport.import",
            @"export_xml":               @"fcpxml.export",
            @"detect_scene_changes":     @"scene.detect",
            @"toggle_panel":             @"view.toggle",
            @"capture_viewer":           @"viewer.capture",
            @"capture_timeline":         @"timeline.capture",
            @"background_render_status": @"backgroundRender.status",
            @"background_render_control": @"backgroundRender.control",
            @"batch_timeline_actions":   @"timeline.batchActions",
            @"blade_at_times":           @"timeline.bladeAtTimes",
            @"select_clip_in_lane":      @"timeline.selectClipInLane",
            @"assign_role":              @"roles.assign",
            @"share_project":            @"share.export",
            @"set_timeline_range":       @"timeline.setRange",
            @"add_markers_at_times":     @"timeline.addMarkers",
            @"analyze_timeline":         @"timeline.analyze",
        };
    });
    return map;
}

// A model can return multiple tool calls at once, with JSON inside a
// string inside another JSON string. Validate every action before call 1.
NSArray *SKPreflightToolArguments(NSArray *calls, NSDictionary *methods) {
    if (![calls isKindOfClass:NSArray.class] || !calls.count) return nil;
    NSMutableArray *arguments = [NSMutableArray array];
    for (NSDictionary *call in calls) {
        if (![call isKindOfClass:NSDictionary.class]) return nil;
        NSDictionary *function = call[@"function"];
        if (![function isKindOfClass:NSDictionary.class] || !SKActionName(function[@"name"])) return nil;
        NSString *method = methods[function[@"name"]];
        if (!method) return nil;
        NSString *type = SKAgentStepType(method);
        BOOL effect = [method isEqual:@"effects.apply"];
        if ((type || effect || [method isEqual:@"timeline.batchActions"]) &&
            (!SKOnlyKeys(function, @[@"name", @"arguments"]) ||
             !SKOnlyKeys(call, @[@"id", @"index", @"type", @"function"]))) return nil;
        id raw = function[@"arguments"] ?: @{};
        NSDictionary *params = [raw isKindOfClass:NSString.class] ?
            SKParseActionJSON([raw dataUsingEncoding:NSUTF8StringEncoding]) : raw;
        if (![params isKindOfClass:NSDictionary.class]) return nil;
        if (effect) {
            if (!SKAgentEffectArguments(params)) return nil;
        } else if ([method isEqual:@"timeline.batchActions"]) {
            if (!SKOnlyKeys(params, @[@"actions", @"clipCount"])) return nil;
            id actions = params[@"actions"];
            if ([actions isKindOfClass:NSString.class])
                actions = SKParseActionJSON([actions dataUsingEncoding:NSUTF8StringEncoding]);
            if (SKValidateActions(actions, params[@"clipCount"])) return nil;
            NSMutableDictionary *decoded = [params mutableCopy];
            decoded[@"actions"] = actions;
            params = decoded;
        } else if (type) {
            if ([type isEqual:@"transition"] && params[@"freeze_extend"]) {
                if (params[@"freezeExtend"]) return nil;
                NSMutableDictionary *mapped = [params mutableCopy];
                mapped[@"freezeExtend"] = params[@"freeze_extend"];
                [mapped removeObjectForKey:@"freeze_extend"];
                params = mapped;
            }
            NSDictionary *step = SKAgentStep(type, params);
            if (!step || SKValidateActions(@[step], nil)) return nil;
        }
        [arguments addObject:params];
    }
    return arguments;
}

NSArray *SKParseStandardPlan(NSData *output, NSString *query, NSString **failure) {
    NSArray *actions = nil;
    if (output) {
        // Parse the entire reply, never a bracketed substring or a prefix.
        actions = SKParseActionJSON(output);
    } else {
        // Only exact navigation requests have a fallback when inference is
        // unavailable. A failed or invalid plan never enters this branch.
        NSString *phrase = [query.lowercaseString stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSString *playback = (@{@"go to start":@"goToStart", @"go to the beginning":@"goToStart",
            @"go to end":@"goToEnd", @"go to the end":@"goToEnd", @"next frame":@"nextFrame",
            @"previous frame":@"prevFrame", @"play":@"playPause", @"pause":@"playPause"})[phrase];
        NSString *view = (@{@"zoom in":@"zoomIn", @"zoom out":@"zoomOut", @"zoom to fit":@"zoomToFit",
            @"next edit":@"nextEdit", @"previous edit":@"previousEdit"})[phrase];
        if (playback || view) actions = @[@{@"type":playback ? @"playback" : @"timeline", @"action":playback ?: view}];
    }
    NSString *error = SKValidateStandardPlan(actions);
    if (failure) *failure = error;
    return error ? nil : actions;
}

// A repeat command must be the entire imperative. Requests mentioning an
// interval in a question or negation must not fall through to a tool loop.
NSDictionary *SKIntervalRequest(NSString *query) {
    NSString *q = [query.lowercaseString stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSRegularExpression *syntax = [NSRegularExpression regularExpressionWithPattern:
        @"^(?:please\\s+)?(?:(cut|blade|split)(?:\\s+(?:the\\s+)?(?:timeline|clip))?|(?:add\\s+)?(?:(chapter|to-?do)\\s+)?mark(?:ers?)?)\\s+every\\s+([0-9]+(?:\\.[0-9]+)?)\\s*(?:s|secs?|seconds?)\\.?$"
        options:0 error:nil];
    NSTextCheckingResult *match = [syntax firstMatchInString:q options:0 range:NSMakeRange(0, q.length)];
    if (!match) {
        if ([q rangeOfString:@"\\bevery\\b" options:NSRegularExpressionSearch].location != NSNotFound &&
            [q rangeOfString:@"\\b(cut|blade|split|mark|marker)s?\\b" options:NSRegularExpressionSearch].location != NSNotFound)
            return @{@"error":@"Use a direct interval command such as “Cut every 2 seconds” to apply edits"};
        return nil;
    }
    NSString *action = [match rangeAtIndex:1].location != NSNotFound ? @"blade" :
        [match rangeAtIndex:2].location == NSNotFound ? @"addMarker" :
        [q containsString:@"chapter"] ? @"addChapterMarker" : @"addTodoMarker";
    return @{@"action":action, @"interval":@([[q substringWithRange:[match rangeAtIndex:3]] doubleValue])};
}

// A run row holds the exact Tab-time target. It is neither a running
// agent nor a transferable RPC token. All access is on the UI thread.
@interface SKPaletteBinding : NSObject
@property (strong) SKTimelineTarget *target;
@property (copy) NSString *query;
@property NSInteger engine;
@property NSTimeInterval expires;
@end
@implementation SKPaletteBinding @end

NSDictionary *SKPalettePreview(NSString *query, BOOL agent, NSInteger engine) {
    NSDictionary *interval = SKIntervalRequest(query);
    if (interval[@"error"]) return interval;
    if (!interval && !agent) return nil;
    SKPaletteBinding *binding = [SKPaletteBinding new];
    binding.query = query;
    binding.engine = engine;
    binding.target = [SKTimelineTarget capture];
    // Preserve independent agent tasks with no project open. Such a
    // session has no edit authority, even if a project is opened later.
    if (!binding.target && (interval || SKEditObject(SpliceKit_getActiveTimelineModule(), @"sequence")))
        return @{@"error":@"Cannot verify the original project, selection and playhead. Check the timeline and press Tab again"};
    binding.expires = NSProcessInfo.processInfo.systemUptime + 90;
    __weak SKPaletteBinding *pending = binding;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 90 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        pending.expires = 0;
        pending.target = nil;
    });
    return @{@"type":@"run", @"name":binding.query, @"engine":@(engine), @"binding":binding};
}

void SKDiscardPalettePreview(NSDictionary *preview) {
    SKPaletteBinding *binding = preview[@"binding"];
    if (![binding isKindOfClass:SKPaletteBinding.class]) return;
    binding.expires = 0;
    binding.target = nil;
}

NSString *SKConfirmPalettePreview(NSDictionary *preview, NSString *query, NSInteger engine, BOOL visible) {
    SKPaletteBinding *binding = preview[@"binding"];
    if (![binding isKindOfClass:SKPaletteBinding.class]) return nil;
    SKTimelineTarget *target = binding.target;
    NSTimeInterval expires = binding.expires;
    SKDiscardPalettePreview(preview); // Consume even a rejected confirmation.
    if (!visible || ![binding.query isEqual:query] || binding.engine != engine ||
        expires <= NSProcessInfo.processInfo.systemUptime) return nil;
    if (SKIntervalRequest(query)) return SKIssuePlan(target);
    if (target ? ![target matches] : SKEditObject(SpliceKit_getActiveTimelineModule(), @"sequence") != nil) return nil;
    NSString *token = NSUUID.UUID.UUIDString;
    SKRegisterAgent(token, target, NSProcessInfo.processInfo.systemUptime + 285);
    return token;
}

NSDictionary *SKConfirmedInterval(NSString *token, NSDictionary *interval, BOOL (^current)(void)) {
    SKTimelineTarget *target = SKConsumePlan(token);
    if ((current && !current()) || !target || !interval[@"action"] || interval[@"error"])
        return @{@"error":@"Interval request dismissed, changed or expired. No edits made"};
    NSTimeInterval deadline = MIN(target.expires, NSProcessInfo.processInfo.systemUptime + 19.5);
    target.edit.mayEdit = ^BOOL{
        return NSProcessInfo.processInfo.systemUptime < deadline && (!current || current());
    };
    return SpliceKit_repeatOnTimeline(target.edit, interval[@"action"], [interval[@"interval"] doubleValue]);
}

NSDictionary *SpliceKit_executePalettePlan(NSString *token, NSArray *actions) {
    NSString *failure = SKValidateStandardPlan(actions);
    if (failure) return @{@"error":failure};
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
