// RBBusModel (phase 0): the single model behind every bus view (mixer pane, roles-index rows, timeline lane).
// #included into RoleBus.m (uses its statics: msg0, savedBusses, gStore, writeStore, archive, ...).
//
// A bus = one per AUDIO MAIN ROLE of the open project. State = an FFEffectStack (effects + audioLevelChannel).
//   shown bus clip  -> its live localAudioEffects (legacy, wins)
//   otherwise       -> the plugin-owned stack in gStore[<library>/__RoleBus/<id>.plist]; created empty on first WRITE.
// Every mutation: snapshot(archive of the stack) -> mutate (main thread) -> undo action -> save -> rebuild playback -> notify.
// Levels are LINEAR gain internally (time = project seconds, CMTimeMakeWithSeconds(t, 24000)); the public API is dB.
//
// Bridge-callable (class methods on FFAnchoredSequenceAudioSource, all take strings/numbers, return strings):
//   rb_m_list rb_m_dump rb_m_setLevel:role: rb_m_setLevel:atSeconds:role: rb_m_moveKeyFrom:to:role: rb_m_moveKeyFrom:to:toDB:role:
//   rb_m_removeKeyAt:role: rb_m_clearKeys: rb_m_addEffect:role: rb_m_removeEffectAt:role: rb_m_setEffectAt:enabled:role:
//   rb_m_begin: rb_m_end rb_m_undo rb_m_redo rb_m_notifyCount rb_m_resetNotifyCount rb_m_forget: rb_m_probe:
#define RB_STR2(x) #x
#define RB_STR(x) RB_STR2(x)
static NSString *const kRBNote = @"RBBusModelDidChangeNotification";
static long gRBNoteCount; static NSMutableArray *gRBNoteLog;

// ---------- small helpers ----------
static double rbm_lin(double dB) { return pow(10.0, dB / 20.0); }
static double rbm_dB(double lin) { if (!isfinite(lin)) return 0.0; return lin <= 1e-6 ? -120.0 : 20.0 * log10(lin); }   // v470: never NaN in the UI
static CMTime rbm_t(double s) { return CMTimeMakeWithSeconds(s, 24000); }
static id rbm_root(void) { return msg0(activeSequence(), "primaryObject"); }
static id rbm_levelCh(id stack) { return msg0(stack, "audioLevelChannel"); }
static double rbm_levelAt(id stack, double t) {
    id ch = rbm_levelCh(stack); SEL s = SEL_("curveDoubleValueAtTime:");
    if (!ch || ![ch respondsToSelector:s]) return 1;
    double v = ((double(*)(id,SEL,CMTime))objc_msgSend)(ch, s, rbm_t(t));
    return isfinite(v) ? v : 1;      // v470: a NaN curve reads as 0 dB (rb_sanitizeStack repairs it)
}
static long rbm_keyCount(id stack) {
    id ch = rbm_levelCh(stack);
    return (ch && [ch respondsToSelector:SEL_("keyframeCount")]) ? ((long(*)(id,SEL))objc_msgSend)(ch, SEL_("keyframeCount")) : 0;
}
static CMTime rbm_pointTime(NSDictionary *point) {
    CMTime t = kCMTimeInvalid;
    [point[@"t"] getValue:&t size:sizeof t];
    return t;
}
// A complete, ordered enumeration, also used for persistence and readback.
// Refuse a truncated, repeating, non-numeric or self-contradictory curve.
static NSArray *rbm_points(id ch) {
    if (![ch respondsToSelector:SEL_("keyframeCount")] ||
        ![ch respondsToSelector:SEL_("getFirstKeyframeTime:curveDoubleValue:")]) return nil;
    long count = ((long(*)(id,SEL))objc_msgSend)(ch, SEL_("keyframeCount"));
    if (count < 0 || (count && ![ch respondsToSelector:SEL_("getKeyframeAfterTime:time:curveDoubleValue:")])) return nil;
    CMTime t = kCMTimeInvalid, prev = kCMTimeInvalid;
    double v = NAN;
    NSMutableArray *points = [NSMutableArray array];
    BOOL ok = ((BOOL(*)(id,SEL,CMTime*,double*))objc_msgSend)(ch, SEL_("getFirstKeyframeTime:curveDoubleValue:"), &t, &v);
    while (ok) {
        if (points.count >= (NSUInteger)count || !isfinite(v) || !CMTIME_IS_NUMERIC(t) ||
            (points.count && CMTimeCompare(t, prev) <= 0)) return nil;
        [points addObject:@{ @"seconds": @(CMTimeGetSeconds(t)), @"dB": @(rbm_dB(v)),
                             @"linear": @(v), @"t": [NSValue valueWithBytes:&t objCType:@encode(CMTime)] }];
        prev = t;
        ok = ((BOOL(*)(id,SEL,CMTime,CMTime*,double*))objc_msgSend)(ch, SEL_("getKeyframeAfterTime:time:curveDoubleValue:"), prev, &t, &v);
    }
    return points.count == (NSUInteger)count ? [points copy] : nil;
}
static NSArray *rbm_keys(id stack) { return rbm_points(rbm_levelCh(stack)) ?: @[]; }
static NSString *rbm_keysStr(id stack) {
    NSMutableString *s = [NSMutableString string];
    for (NSDictionary *k in rbm_keys(stack)) [s appendFormat:@"%.3f=%.3f ", [k[@"seconds"] doubleValue], [k[@"linear"] doubleValue]];
    return [NSString stringWithFormat:@"n=%lu [ %@]", (unsigned long)rbm_keys(stack).count, s];
}
// exact CMTime of the keyframe nearest to t seconds (within 0.02 s), so removals/moves hit the real keyframe time
static BOOL rbm_keyTime(id stack, double t, CMTime *out) {
    double best = 0.02; BOOL found = NO;
    for (NSDictionary *k in rbm_keys(stack)) {
        double d = fabs([k[@"seconds"] doubleValue] - t);
        if (d <= best) { best = d; found = YES; [k[@"t"] getValue:out size:sizeof(CMTime)]; }
    }
    return found;
}
// -> @[ @{index, name, effectID, enabled} ]
static NSArray *rbm_effects(id stack) {
    NSMutableArray *out = [NSMutableArray array]; NSUInteger i = 0;
    for (id fx in [msg0(stack, "effects") copy]) {
        BOOL en = [fx respondsToSelector:SEL_("enabled")] ? bool0(fx, "enabled") : bool0(fx, "isEnabled");
        [out addObject:@{ @"index": @(i++), @"name": str(msg0(fx, "displayName")) ?: @"?", @"effectID": str(msg0(fx, "effectID")) ?: @"?", @"enabled": @(en) }];
    }
    return out;
}

static void rbf_closeEditorsFor(NSString *uuid);        // RoleBusFxEdit.m
static void rbf_rebaseline(NSString *uuid);            // RoleBusFxEdit.m (v632)
static void rbf_closeEffectWindow(id fx);
// ---------- roles, stacks ----------
// -> ordered @[ @{uuid, name, role} ] of audio main roles used by the project
static NSArray *rbm_roleList(id root) {
    NSMutableDictionary *m = [NSMutableDictionary dictionary];
    NSDictionary *used = nil;
    for (id r in [msg0(root, "roles") copy]) {
        NSString *u = mainUUIDOfRole(r);
        if (u && [mainNameOfRole(r) isEqual:kMasterMixName]) {
            if (!used) used = rb_usage(root);
            if (!used[u]) continue;
        }
        if (u && isAudioRole(r) && !m[u]) m[u] = @{ @"uuid": u, @"name": mainNameOfRole(r), @"role": r };
    }
    return [m.allValues sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [a[@"name"] compare:b[@"name"]]; }];
}
// -> ordered @[ @{uuid, name, role, main} ] of the audio SUBROLES of one main role used by the project
static NSArray *rbm_subList(id root, NSString *mainUUID) {
    NSMutableArray *a = [NSMutableArray array];
    [subRoleMap(root) enumerateKeysAndObjectsUsingBlock:^(NSString *u, NSDictionary *d, BOOL *stop) {
        if (!mainUUID || [d[@"main"] isEqual:mainUUID]) [a addObject:@{ @"uuid": u, @"name": d[@"name"], @"role": d[@"role"], @"main": d[@"main"] }];
    }];
    return [a sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *x, NSDictionary *y) { return [x[@"name"] compare:y[@"name"]]; }];
}
static NSString *rbm_resolve(id root, NSString *arg) {       // role name (case-insensitive) or main uuid; "Master" = the master pseudo-bus; subrole names/uids too
    if ([arg isEqual:kMasterUID] || [arg caseInsensitiveCompare:@"Master"] == NSOrderedSame) return kMasterUID;
    for (NSDictionary *r in rbm_roleList(root)) if ([r[@"uuid"] isEqual:arg] || [r[@"name"] caseInsensitiveCompare:arg] == NSOrderedSame) return r[@"uuid"];
    for (NSDictionary *r in rbm_subList(root, nil)) if ([r[@"uuid"] isEqual:arg] || [r[@"name"] caseInsensitiveCompare:arg] == NSOrderedSame) return r[@"uuid"];
    return nil;
}
static NSString *rbm_nameOf(id root, NSString *uuid) {
    if ([uuid isEqual:kMasterUID]) return @"Master";
    for (NSDictionary *r in rbm_roleList(root)) if ([r[@"uuid"] isEqual:uuid]) return r[@"name"];
    for (NSDictionary *r in rbm_subList(root, nil)) if ([r[@"uuid"] isEqual:uuid]) return r[@"name"];
    return nil;
}
static NSString *rbm_parentOf(id root, NSString *uuid) { return subRoleMap(root)[uuid][@"main"]; }   // nil for main roles / master
// v623 (2026-11-28): the mixer asks this for every strip on every meter tick (60 Hz since 11-24); walking the whole project
// each time took ~60% of FCP's main thread in a long test project and starved playback start (Space "played" but the playhead never moved).
// Cached per root + edit generation (gRBGen: edit / undo / redo / project switch) for at most 0.25 s.
static id rbm_clipFor(id root, NSString *uuid) {
    if (!root || !uuid) return nil;
    static NSDictionary *cMap; static __weak id cRoot; static long cGen = -1; static CFAbsoluteTime cAt; static NSObject *lock; static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent(); NSDictionary *m = nil;
    @synchronized (lock) { if (cMap && cRoot == root && cGen == gRBGen && now - cAt < 0.25) m = cMap; }
    if (!m) {
        NSMutableDictionary *mm = [NSMutableDictionary dictionary];
        NSMutableSet *seen = [NSMutableSet set];
        for (NSDictionary *c in scanBusClips(root)) {
            id x = c[@"clip"]; NSString *k = busKeyOfClip(x);
            if (!k) continue;
            if (c[@"conflict"] || [seen containsObject:k] || !rb_busRoleMatchesTitle(x)) [mm removeObjectForKey:k];
            else mm[k] = x;
            [seen addObject:k];
        }
        m = [mm copy];
        @synchronized (lock) { cMap = m; cRoot = root; cGen = gRBGen; cAt = now; }
    }
    id clip = m[uuid];
    return isBusClip(clip) && rb_busRoleMatchesTitle(clip) && msg0(clip, "sequence") == msg0(root, "sequence") &&
        [busKeyOfClip(clip) isEqual:uuid] ? clip : nil;
}
// The short display cache cannot authorize a mutation. A nil target is
// writable as a hidden bus only after an unambiguous current scan.
static BOOL rbm_controlTarget(id root, NSString *uid, id *out) {
    if (!root || root != rbm_root() || !uid.length || !seqKeyOf(root) || rb_idleHere() ||
        objc_getAssociatedObject(root, &rbNewAnchors)) return NO;
    BOOL blocked = rb_showBlocked(root);
    NSDictionary *live = rb_liveByKey(scanBusClips(root));
    if (!live) return NO;
    id clip = live[uid];
    if ((blocked && !clip) || (clip && objc_getAssociatedObject(clip, &rbPendingBusUID))) return NO;
    NSDictionary *file = [NSDictionary dictionaryWithContentsOfFile:seqKeyOf(root)];
    if (((blocked || file) && !rb_validStore(file, seqKeyOf(root))) || (file[kVerifyAnchors] &&
        (![file[kVerifyAnchors] isKindOfClass:NSArray.class] || [file[kVerifyAnchors] containsObject:uid]))) return NO;
    if (clip && (msg0(clip, "sequence") != activeSequence() || !rbMediaIsSilence(clip))) return NO;
    if (clip != rbm_clipFor(root, uid)) gRBGen++;
    if (clip != rbm_clipFor(root, uid) || root != rbm_root()) return NO;
    if (out) *out = clip;
    return YES;
}
static NSMutableDictionary *rbm_entries(id root, BOOL create) {   // gStore[key] (loads the file on first use)
    NSString *key = seqKeyOf(root); if (!key) return nil;
    if (![NSThread isMainThread]) return create ? nil : loadStoreFile(key);
    if (!savedBusses(key, seqNameOf(root)) && [[NSFileManager defaultManager] fileExistsAtPath:key]) return nil;
    @synchronized (gStore) {
        id e = gStore[key];
        if (![e isKindOfClass:[NSMutableDictionary class]]) { if (!create) return nil; e = [NSMutableDictionary dictionary]; gStore[key] = e; }
        return e;
    }
}
static BOOL rbm_stackOK(id st) {
    if (!st || !rbm_levelCh(st)) return NO;
    NSData *d = archive(st); id back = unarchive(d);
    return d.length > 0 && rbm_channelsMatch(back, st);
}
// A valid empty stack. Preferred: a fresh unattached FFEffectStack. Fallback: copy of another bus/clip stack, emptied.
static id rbm_newEmptyStack(id root, NSString **how) {
    // NOTE: a bare [[FFEffectStack alloc] init] throws 'Invalid initializer' (checked 2026-11-16), so copy a stack and empty it.
    id src = nil;
    for (NSDictionary *c in findBusClips(root)) { src = msg0(c[@"clip"], "localAudioEffects"); if (src) break; }
    if (!src) for (id it in [msg0(root, "containedItems") copy]) { src = msg0(it, "localAudioEffects"); if (src) break; }
    if (!src) { NSMutableDictionary *ents = rbm_entries(root, NO); for (NSString *k in ents) { id st = ents[k][@"stack"]; if (st) { src = st; break; } } }
    id cp = [src copy];
    if (cp) {
        @try {
            ((void(*)(id,SEL))objc_msgSend)(cp, SEL_("removeAllEffects"));
            id ch = rbm_levelCh(cp);
            if ([ch respondsToSelector:SEL_("reset")]) ((void(*)(id,SEL))objc_msgSend)(ch, SEL_("reset"));
            if (rbm_stackOK(cp)) { if (how) *how = @"copy of an existing stack, emptied"; return cp; }
        } @catch (id e) { rb_log(@"rbm: copy-empty exception %@", e); }
    }
    return nil;
}
// stack for a role. isClip: YES when it lives in a shown bus clip.
static id rbm_stack(id root, NSString *uuid, BOOL create, BOOL *isClip) {
    if (isClip) *isClip = NO;
    id clip = rbm_clipFor(root, uuid);
    if (clip) { if (isClip) *isClip = YES; return msg0(clip, "localAudioEffects"); }
    NSMutableDictionary *ents = rbm_entries(root, create);
    id st = ents[uuid][@"stack"];
    if (st || !create) return st;
    if (!ents) return nil;
    NSString *how = nil; st = rbm_newEmptyStack(root, &how);
    if (!st) { rb_log(@"rbm: could not create an empty stack for %@", uuid); return nil; }
    NSString *nm = rbm_nameOf(root, uuid) ?: @"?";
    NSMutableDictionary *e = [@{ @"stack": st, @"name": [kBusPrefix stringByAppendingString:nm] } mutableCopy];
    e[@"stackData"] = archive(st) ?: [NSData data];
    NSString *main = rb_audioParents(root)[uuid];
    if (main && ![main isEqual:uuid]) { e[@"subMix"] = @YES; e[@"main"] = main; }
    ents[uuid] = e;
    rb_log(@"rbm: created empty stack for %@ (%@)", nm, how);
    return st;
}
// Retain the serialized channel state (interpolation and effect parameters)
// as well as actual values. Acknowledged setters can leave stale points.
static NSDictionary *rbm_curveState(id ch) {
    NSArray *points = rbm_points(ch);
    id state = [msg0(ch, "channelState") copy];
    if (!points || !state || ![ch respondsToSelector:SEL_("initialCurveDoubleValue")] ||
        ![ch respondsToSelector:SEL_("curveDoubleValueAtTime:")]) return nil;
    double initial = ((double(*)(id,SEL))objc_msgSend)(ch, SEL_("initialCurveDoubleValue"));
    double zero = ((double(*)(id,SEL,CMTime))objc_msgSend)(ch, SEL_("curveDoubleValueAtTime:"), kCMTimeZero);
    if (!isfinite(initial) || !isfinite(zero)) return nil;
    return @{@"initial": @(initial), @"zero": @(zero), @"points": points, @"state": state};
}
static NSArray *rbm_effectState(id effect) {
    NSString *identifier = str(msg0(effect, "effectID"));
    id parameters = [msg0(msg0(effect, "channelFolder"), "channelState") copy];
    const char *enabled = [effect respondsToSelector:SEL_("enabled")] ? "enabled" : "isEnabled";
    if (!identifier.length || !parameters || ![effect respondsToSelector:SEL_(enabled)]) return nil;
    return @[[identifier copy], @(bool0(effect, enabled)), parameters];
}
static NSDictionary *rbm_stackState(id stack) {
    @try {
        NSDictionary *level = rbm_curveState(rbm_levelCh(stack));
        NSArray *effects = [msg0(stack, "effects") copy];
        if (!level || ![effects isKindOfClass:[NSArray class]]) return nil;
        NSMutableArray *states = [NSMutableArray array];
        for (id effect in effects) {
            NSArray *state = rbm_effectState(effect);
            if (!state) return nil;
            [states addObject:state];
        }
        id pan = msg0(stack, "surroundPannerEffect");
        NSDictionary *amount = pan ? rbm_curveState(rbn_panCh(stack)) : @{};
        NSArray *panner = pan ? rbm_effectState(pan) : @[];
        if (!amount || !panner) return nil;
        return @{@"level": level, @"pan": amount, @"panner": panner, @"effects": [states copy]};
    } @catch (id e) { return nil; }
}
static BOOL rbm_channelsMatch(id dst, id src) {
    return [rbm_stackState(dst) isEqual:rbm_stackState(src)];
}
static BOOL rbm_clearChannel(id ch) {
    NSArray *points = rbm_points(ch);
    if (!points) return NO;
    for (NSDictionary *point in points) {
        CMTime t = rbm_pointTime(point);
        if (!((BOOL(*)(id,SEL,CMTime))objc_msgSend)(ch, SEL_("removeKeyframeAtTime:"), t)) return NO;
    }
    return ((long(*)(id,SEL))objc_msgSend)(ch, SEL_("keyframeCount")) == 0;
}
static BOOL rbm_chSync(id dc, id sc) {
    id state = msg0(sc, "channelState");
    if (!dc || !state) return NO;
    if (dc == sc) return YES;
    if (!rbm_clearChannel(dc)) return NO;
    ((void(*)(id,SEL,id))objc_msgSend)(dc, SEL_("configureWithChannelState:"), state);
    return YES;
}
static void rbm_syncPan(id dst, id src) {
    if (!dst || !src || dst == src) return;
    id spSrc = msg0(src, "surroundPannerEffect"), spDst = msg0(dst, "surroundPannerEffect");
    if (spSrc) {
        if (!spDst) ((id(*)(id,SEL,id))objc_msgSend)(dst, SEL_("addSurroundPannerEffectWithPanMode:"), @1);
        id panner = msg0(dst, "surroundPannerEffect");
        id folder = msg0(panner, "channelFolder");
        id state = msg0(msg0(spSrc, "channelFolder"), "channelState");
        if (folder && state) ((void(*)(id,SEL,id))objc_msgSend)(folder, SEL_("configureWithChannelState:"), state);
        rbm_chSync(rbn_panCh(dst), rbn_panCh(src));
    } else if (spDst) {
        id c0 = rbn_panCh(dst);
        if (c0) {
            ((void(*)(id,SEL,double))objc_msgSend)(c0, SEL_("setInitialCurveDoubleValue:"), 0.0);
            ((void(*)(id,SEL,double,CMTime,unsigned))objc_msgSend)(c0, SEL_("setCurveDoubleValue:atTime:options:"), 0.0, kCMTimeZero, 0u);
        }
        ((void(*)(id,SEL))objc_msgSend)(dst, SEL_("removeSurroundPannerEffect"));
    }
}
static BOOL rbm_syncStack(id dst, id src) {
    NSDictionary *expected = rbm_stackState(src);
    if (!expected || !rbm_levelCh(dst)) return NO;
    if ([expected isEqual:rbm_stackState(dst)]) return YES;
    @try {
        // v587: same effects in the same order -> put the parameters back on the EXISTING effect objects (open editor windows and
        // FCP's own undo entries keep pointing at live effects); only a changed effect list replaces objects
        NSArray *de = [msg0(dst, "effects") copy], *se = [msg0(src, "effects") copy]; BOOL same = de.count == se.count;
        for (NSUInteger i = 0; same && i < de.count; i++) same = [str(msg0(de[i], "effectID")) isEqual:str(msg0(se[i], "effectID"))];
        if (same) {
            for (NSUInteger i = 0; i < de.count; i++) {
                id sf = msg0(se[i], "channelFolder"), df = msg0(de[i], "channelFolder"); id cs = msg0(sf, "channelState");
                if (cs && df) ((void(*)(id,SEL,id))objc_msgSend)(df, SEL_("configureWithChannelState:"), cs);
                BOOL en = [se[i] respondsToSelector:SEL_("enabled")] ? bool0(se[i], "enabled") : bool0(se[i], "isEnabled"); BOOL den = [de[i] respondsToSelector:SEL_("enabled")] ? bool0(de[i], "enabled") : bool0(de[i], "isEnabled"); if (den != en) ((void(*)(id,SEL,BOOL))objc_msgSend)(de[i], SEL_("setEnabled:"), en);
            }
        } else {
            ((void(*)(id,SEL))objc_msgSend)(dst, SEL_("removeAllEffects"));
            for (id fx in se) ((void(*)(id,SEL,id))objc_msgSend)(dst, SEL_("addEffect:"), [fx copy]);
        }
        if (!rbm_chSync(rbm_levelCh(dst), rbm_levelCh(src))) return NO;
        rbm_syncPan(dst, src);
        return [expected isEqual:rbm_stackState(dst)];
    } @catch (id e) { rb_log(@"rbm: sync exception %@", e); return NO; }
}
// Put a snapshot back: plugin-owned stack -> replace or remove the stack entry; shown clip -> sync in place.
static BOOL rbm_restore(id root, NSString *uuid, id snapObj) {
    NSData *snap = [snapObj isKindOfClass:[NSData class]] ? (NSData *)snapObj : nil;
    BOOL isClip = NO; id cur = rbm_stack(root, uuid, NO, &isClip);
    if (!snap || !snap.length) {
        if (isClip) return NO;
        rbf_closeEditorsFor(uuid);
        NSMutableDictionary *ents = rbm_entries(root, NO);
        if ([ents isKindOfClass:[NSMutableDictionary class]]) [ents removeObjectForKey:uuid];
        return !ents[uuid];
    }
    id tmp = unarchive(snap); if (!tmp) { rb_log(@"rbm: restore failed to unarchive"); return NO; }
    if (isClip) {           // v587: windows stay open when the effect list is unchanged (sync is in place then)
        NSArray *de = [msg0(cur, "effects") copy], *se = [msg0(tmp, "effects") copy]; BOOL same = de.count == se.count;
        for (NSUInteger i = 0; same && i < de.count; i++) same = [str(msg0(de[i], "effectID")) isEqual:str(msg0(se[i], "effectID"))];
        if (!same) rbf_closeEditorsFor(uuid);
        BOOL ok = rbm_syncStack(cur, tmp); if (same) rbf_rebaseline(uuid); return ok;
    }
    if (cur) {              // v631: hidden bus, same effect list -> restore in place too (open window stays, stack keeps its owner)
        NSArray *de = [msg0(cur, "effects") copy], *se = [msg0(tmp, "effects") copy]; BOOL same = de.count == se.count;
        for (NSUInteger i = 0; same && i < de.count; i++) same = [str(msg0(de[i], "effectID")) isEqual:str(msg0(se[i], "effectID"))];
        if (same && rbm_syncStack(cur, tmp)) {
            NSMutableDictionary *e0 = rbm_entries(root, YES)[uuid];
            if ([e0 isKindOfClass:[NSMutableDictionary class]]) { e0[@"stackData"] = snap; rbf_rebaseline(uuid); return YES; }
        }
    }
    rbf_closeEditorsFor(uuid);          // effect windows hold the old effect objects
    NSMutableDictionary *ents = rbm_entries(root, YES);
    NSMutableDictionary *e = ents[uuid];
    if (!e) { e = [@{ @"name": [kBusPrefix stringByAppendingString:rbm_nameOf(root, uuid) ?: @"?"] } mutableCopy]; ents[uuid] = e; }
    e[@"stack"] = tmp; e[@"stackData"] = snap;
    return ents[uuid] == e && e != nil;
}

// ---------- rebuild, save, notify ----------
// Playback does not read a plugin-owned stack live. Seeking to the current time (+0.05 s) rebuilds the root stream in
// ~0.06 s while playing (proven 2026-11-16). Stopped: the next play builds a fresh stream, nothing to do.
static BOOL gRBSkipRebuild;          // v604: set while committing a parameter-only effect change (the running AU already has it)
static BOOL rbm_rebuild(void) {
    if (gRBSkipRebuild) return NO;
    id tl = activeTimeline(); if (!tl) return NO;
    if (!bool0(tl, "isPlaying")) return NO;
    CMTime now = ((CMTime(*)(id,SEL))objc_msgSend)(tl, SEL_("playheadTime"));
    CMTime to = CMTimeAdd(now, CMTimeMake(now.timescale > 0 ? now.timescale / 20 : 1200, now.timescale > 0 ? now.timescale : 24000));
    ((void(*)(id,SEL,CMTime))objc_msgSend)(tl, SEL_("setPlayheadTime:"), to);
    return YES;
}
static NSString *rbm_saveEdited(id root, RBStoreEdit edit) {
    NSString *key = seqKeyOf(root);
    if (!root || !key) return @"no project";
    if (!rb_cacheMatches(key, [NSDictionary dictionaryWithContentsOfFile:key])) return @"NOT saved";
    id original = gStore[key];
    NSMutableDictionary *ents = rbm_entries(root, NO);
    if (original && original != ents) return @"NOT saved";
    if (!ents) return [[NSFileManager defaultManager] fileExistsAtPath:key] ? @"NOT saved" : @"nothing to save";
    NSMutableDictionary *prepared = [NSMutableDictionary dictionary];
    for (NSString *u in ents) {
        NSMutableDictionary *entry = [ents[u] mutableCopy];
        NSData *data = archive(entry[@"stack"]);
        if (!data.length || !rbm_channelsMatch(unarchive(data), entry[@"stack"])) return @"NOT saved";
        entry[@"stackData"] = data;
        prepared[u] = entry;
    }
    if (![seqKeyOf(root) isEqual:key] || !rb_writeCurrent(key, seqNameOf(root), prepared, nil, edit)) return @"NOT saved";
    for (NSString *u in ents) ents[u][@"stackData"] = prepared[u][@"stackData"];
    return @"saved";
}
static NSString *rbm_saveRoot(id root) { return rbm_saveEdited(root, nil); }
static NSString *rbm_saveNow(void) { return rbm_saveRoot(rbm_root()); }
static void rbm_notify(NSString *what, NSArray *uuids) {
    id root = rbm_root(); gBYTags = nil;
    for (NSString *u in uuids) {
        NSString *nm = rbm_nameOf(root, u) ?: u;
        gRBNoteCount++;
        if (!gRBNoteLog) gRBNoteLog = [NSMutableArray array];
        [gRBNoteLog addObject:[NSString stringWithFormat:@"%@:%@", what, nm]]; if (gRBNoteLog.count > 200) [gRBNoteLog removeObjectAtIndex:0];
        Class bc = objc_getClass(RB_STR(RBBus));
        id bus = bc ? ((id(*)(id,SEL,id))objc_msgSend)(bc, SEL_("busForUID:"), u) : nil;
        [[NSNotificationCenter defaultCenter] postNotificationName:kRBNote object:bus userInfo:@{ @"what": what, @"roleUID": u, @"roleName": nm }];
    }
}
// 2026-11-30: a shown mix clip lives in FCP's model, and a channel written directly is only saved with the project if its model object
// is marked dirty (FCP's own -[FFChannelAction didSetChannel:] does the same). Without this a level change on a shown mix was lost on quit.
static void rbm_markDirty(id stack) {
    if (!stack) return;
    @try {
        NSMutableArray *objs = [NSMutableArray array];
        id lc = rbm_levelCh(stack), pc = rbn_panCh(stack);
        for (id ch in @[lc ?: [NSNull null], pc ?: [NSNull null]]) if ([ch respondsToSelector:SEL_("associatedModelObject")]) { id o = msg0(ch, "associatedModelObject"); if (o && ![objs containsObject:o]) [objs addObject:o]; }
        for (id fx in [msg0(stack, "effects") copy]) if (![objs containsObject:fx]) [objs addObject:fx];
        if (![objs containsObject:stack]) [objs addObject:stack];
        for (id o in objs) if ([o respondsToSelector:SEL_("markAsDirty:")]) ((void(*)(id,SEL,id))objc_msgSend)(o, SEL_("markAsDirty:"), nil);
    } @catch (id e) { rb_log(@"markDirty exception %@", e); }
}
// 2026-12-17 (dialogue dropouts): marking a shown mix clip's effects dirty makes Final Cut rebuild the playing audio stream
// (~50-150 ms later), an audible gap after every effect-window tweak during playback, although the running audio unit already
// has the new value. A parameter-only change during playback now waits: the dirty mark (needed so it is saved with the
// library) is applied once playback stops. Level / effect-list changes are unchanged (they need the rebuild anyway).
static NSHashTable *gRBDeferDirty;
static BOOL gRBDeferOff;              // test switch: old behaviour
static BOOL rbm_isPlayingNow(void) { id tl = activeTimeline(); return tl && bool0(tl, "isPlaying"); }
static void rbm_flushDeferredDirty(void) {
    if (!gRBDeferDirty.count) return;
    if (rbm_isPlayingNow()) { dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ rbm_flushDeferredDirty(); }); return; }
    NSArray *stacks = gRBDeferDirty.allObjects; [gRBDeferDirty removeAllObjects];
    for (id st in stacks) rbm_markDirty(st);
    rb_log(@"rbm: playback stopped, deferred save mark applied to %lu bus(ses)", (unsigned long)stacks.count);
}
static BOOL rbm_publishChange(NSArray *uuids, NSString *what, RBStoreEdit edit) {
    id owner = rbm_root();
    BOOL hidden = NO;
    for (NSString *uid in uuids) if (!rbm_clipFor(owner, uid)) hidden = YES;
    if (hidden && ![rbm_saveEdited(owner, edit) isEqual:@"saved"]) return NO;
    if (!hidden && edit) {
        NSString *key = seqKeyOf(owner);
        NSMutableDictionary *f = rb_storeForUpdate(key, seqNameOf(owner));
        if (!f || !edit(f) || !rb_saveUpdate(key, f)) return NO;
    }
    BOOL defer = gRBSkipRebuild && !gRBDeferOff && rbm_isPlayingNow();
    { id root = rbm_root(); for (NSString *u in uuids) { BOOL isClip = NO; id st = rbm_stack(root, u, NO, &isClip); if (!isClip) continue;
        if (defer) {
            if (!gRBDeferDirty) gRBDeferDirty = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];
            if (st) [gRBDeferDirty addObject:st];
        }
        else rbm_markDirty(st); } }
    if (defer && gRBDeferDirty.count) { rb_log(@"rbm: parameter-only change during playback, save mark deferred until stop (no stream rebuild)");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ rbm_flushDeferredDirty(); }); }
    gRBGen++;
    rbRefreshLiveMix();
    BOOL rb = rbm_rebuild();
    rbm_notify(what, uuids);
    rb_log(@"rbm: %@ %@ committed, rebuild=%d", what, uuids, rb);
    return YES;
}
static BOOL rbm_afterChange(NSArray *uuids, NSString *what) { return rbm_publishChange(uuids, what, nil); }
static NSArray *rbm_undoImage(id root, NSArray *uids);
// A bypass group can include live clips and a saved stack. A newer file
// wins on disk. Only roll back live targets that still carry our edit.
static NSString *rbm_revert(id root, NSDictionary *before, NSDictionary *receipts) {
    NSString *key = seqKeyOf(root);
    BOOL conflict = key && [NSFileManager.defaultManager fileExistsAtPath:key] &&
        !rb_cacheMatches(key, [NSDictionary dictionaryWithContentsOfFile:key]);
    NSString *conflictMessage = @"ERR The saved mix changed. Kept the newer library settings. Check the project before retrying.";
    if (conflict) {
        [gStore removeObjectForKey:key]; [gStartRec removeObjectForKey:key]; gRBGen++;
        if (!receipts) { rbRefreshLiveMix(); return conflictMessage; }
    }
    BOOL restored = YES;
    for (NSString *u in before) {
        if (conflict && !rbm_clipFor(root, u)) continue;
        if (receipts && ![receipts[u] isEqual:rbm_undoImage(root, @[u])]) { restored = NO; continue; }
        if (!rbm_restore(root, u, before[u])) restored = NO;
    }
    if (root == rbm_root()) {
        rbRefreshLiveMix();
        BOOL skip = gRBSkipRebuild; gRBSkipRebuild = NO;
        @try { rbm_rebuild(); } @finally { gRBSkipRebuild = skip; }
        rbm_notify(@"save failed", before.allKeys);
    }
    if (conflict) return conflictMessage;
    NSString *message = restored ? @"ERR Mix not saved. The previous settings were restored." :
        @"ERR Mix not saved. Could not confirm rollback. Reopen the project and check the mix.";
    rb_log(@"%@ %@", seqKeyOf(root), message);
    if (NSApp) NSBeep();
    return message;
}

// ---------- undo ----------
// Snapshot only the buses this gesture owns. An unrelated disk edit can
// coexist with Undo, but Undo cannot adopt a newer curve as its own Redo.
static NSArray *rbm_editImage(id root, NSArray *uids, BOOL verifyArchive) {
    NSString *key = seqKeyOf(root);
    NSArray *owner = rb_storeOwner(key);
    CMTime time = rbs_time(msg0(activeSequence(), "startTimeDict"));
    if (!owner || !CMTIME_IS_NUMERIC(time) || root != rbm_root()) return nil;
    NSMutableDictionary *buses = [NSMutableDictionary dictionary];
    for (NSString *uid in uids) {
        id clip = nil;
        if (!rbm_controlTarget(root, uid, &clip)) return nil;
        NSDictionary *entry = clip ? nil : gStore[key][uid];
        id stack = clip ? msg0(clip, "localAudioEffects") : entry[@"stack"];
        if (!clip && !entry) { buses[uid] = NSNull.null; continue; }
        NSDictionary *state = rbm_stackState(stack);
        NSNumber *enabled = clip ? rb_playback(clip) : @(entryOn(entry));
        if (!enabled || !state || (verifyArchive && ![state isEqual:rbm_stackState(unarchive(archive(stack)))])) return nil;
        buses[uid] = @[state, enabled, clip ? rb_ownerToken(clip) : NSNull.null,
                       clip ? (uidOfRole(rbFirstRole(clip)) ?: @"") : (entry[@"main"] ?: @""),
                       clip ? rb_ownerToken(stack) : NSNull.null];
    }
    if (root != rbm_root() || ![key isEqual:seqKeyOf(root)]) return nil;
    return @[owner, rb_ownerToken(root), CFBridgingRelease(CMTimeCopyAsDictionary(time, kCFAllocatorDefault)), buses];
}
static NSArray *rbm_undoImage(id root, NSArray *uids) { return rbm_editImage(root, uids, YES); }
static BOOL rbm_matchesInputs(NSArray *image, NSDictionary *receipts) {
    if (!image) return NO;
    if (!receipts) return YES;
    NSDictionary *buses = image.lastObject;
    for (NSString *uid in buses) {
        NSArray *receipt = receipts[uid];
        if (receipt.count != image.count || ![receipt[0] isEqual:image[0]] || ![receipt[1] isEqual:image[1]] ||
            ![receipt[2] isEqual:image[2]] || ![receipt.lastObject[uid] isEqual:buses[uid]]) return NO;
    }
    return YES;
}
static NSString *gUndoEditingKey;
// Store only affected bypass entries. A later, unrelated presentation
// change can coexist with Undo. A different remembered mask cannot.
static BOOL rbm_masksMatch(NSDictionary *file, NSDictionary *expected) {
    if (!expected.count) return YES;
    NSDictionary *ui = file[@"ui"];
    if (ui && ![ui isKindOfClass:NSDictionary.class]) return NO;
    NSDictionary *mem = ui[@"bypass"];
    if (mem && ![mem isKindOfClass:NSDictionary.class]) return NO;
    for (NSString *uid in expected) if (![(mem[uid] ?: NSNull.null) isEqual:expected[uid]]) return NO;
    return YES;
}
static BOOL rbm_restoreMasks(NSMutableDictionary *file, NSArray *masks) {
    if (!rbm_masksMatch(file, masks[1])) return NO;
    NSMutableDictionary *ui = [file[@"ui"] mutableCopy] ?: [NSMutableDictionary dictionary];
    NSMutableDictionary *mem = [ui[@"bypass"] mutableCopy] ?: [NSMutableDictionary dictionary];
    for (NSString *uid in masks[0]) {
        id value = masks[0][uid];
        if (value == NSNull.null) [mem removeObjectForKey:uid]; else mem[uid] = value;
    }
    if (mem.count) ui[@"bypass"] = mem; else [ui removeObjectForKey:@"bypass"];
    if (ui.count) file[@"ui"] = ui; else [file removeObjectForKey:@"ui"];
    return YES;
}
static void rbm_registerUndo(NSUndoManager *um, NSDictionary *states, NSString *name, NSArray *expected, NSArray *masks) {
    NSString *key = seqKeyOf(rbm_root());
    if (!expected || !key) return;
    __weak NSUndoManager *owner = um;
    [um registerUndoWithTarget:[NSBlockOperation class] handler:^(id t) {
        id root = rbm_root(); NSMutableDictionary *cur = [NSMutableDictionary dictionary];
        NSUndoManager *manager = owner;
        if (!manager || manager != seqUndoManager() || ![key isEqual:seqKeyOf(root)] ||
            gUndoEditingKey || rb_editingStore(key)) return;
        NSDictionary *disk = [NSDictionary dictionaryWithContentsOfFile:key];
        if (disk ? (!rb_validStore(disk, key) || !rb_matchingStart(disk, activeSequence()) || !savedBusses(key, nil))
                 : !rb_verifiedAbsent(key)) return;
        if (!rbm_masksMatch(disk, masks[1]) || ![expected isEqual:rbm_undoImage(root, states.allKeys)]) {
            rb_log(@"Undo refused: the edited mix or project time changed");
            if (NSApp) NSBeep();
            return;
        }
        gUndoEditingKey = key;
        @try {
        for (NSString *u in states) {
            if (!rbm_controlTarget(root, u, NULL)) return;
            id st = rbm_stack(root, u, NO, NULL);
            NSData *d = st ? archive(st) : nil;
            if (st && !d) return;
            cur[u] = d ?: [NSNull null];
        }
        if (![expected isEqual:rbm_undoImage(root, states.allKeys)] ||
            !rb_cacheMatches(key, [NSDictionary dictionaryWithContentsOfFile:key])) return;
        BOOL ok = YES;
        for (NSString *u in states) if (!rbm_restore(root, u, states[u])) ok = NO;
        NSArray *applied = ok ? rbm_undoImage(root, states.allKeys) : nil;
        RBStoreEdit restore = nil;
        if (masks) restore = ^BOOL(NSMutableDictionary *file) { return rbm_restoreMasks(file, masks); };
        if (!applied || !rbm_publishChange(states.allKeys, @"undo", restore)) { rbm_revert(root, cur, nil); return; }
        if (root == rbm_root() && manager == seqUndoManager())
            rbm_registerUndo(manager, cur, name, applied, masks ? @[masks[1], masks[0]] : nil);
        } @finally { gUndoEditingKey = nil; rbRefreshLiveMix(); }
    }];
    [um setActionName:name];
}
static NSString *rbm_commitEdited(NSDictionary *before, NSString *name, NSString *what, RBStoreEdit edit, NSDictionary *receipts, NSArray *masks) {
    id root = rbm_root();
    NSUndoManager *um = seqUndoManager();
    NSArray *applied = um.undoRegistrationEnabled ? rbm_undoImage(root, before.allKeys) : nil;
    if (!rbm_matchesInputs(applied, receipts)) return rbm_revert(root, before, receipts);
    if (!rbm_publishChange(before.allKeys, what, edit)) return rbm_revert(root, before, receipts);
    if (root != rbm_root() || um != seqUndoManager() || !um.undoRegistrationEnabled ||
        ![applied isEqual:rbm_editImage(root, before.allKeys, NO)]) return @"ERR Mix changed after saving. Undo unavailable.";
    [um beginUndoGrouping]; @try { rbm_registerUndo(um, before, name, applied, masks); } @finally { [um endUndoGrouping]; }
    return nil;
}

static NSString *rbm_commit(NSDictionary *before, NSString *name, NSString *what) {
    return rbm_commitEdited(before, name, what, nil, nil, nil);
}
// ---------- edit grouping ----------
static int gEditDepth; static NSMutableDictionary *gEditBefore; static NSString *gEditName, *gEditWhat;
static NSString *gEditFailure;
static id gEditRoot;
static NSString *gEditKey;
static NSMutableDictionary *gEditInputs;
static NSUndoManager *gEditManager;
static void mc_finishTouches(void);
static NSString *rbm_begin(NSString *name) {
    if (gEditDepth) mc_finishTouches(); // Keep a new UI gesture out of a hardware undo group.
    if (!gEditDepth) {
        gEditFailure = nil; gEditInputs = [NSMutableDictionary dictionary]; gEditManager = seqUndoManager();
    }
    if (gEditDepth++ == 0) { gEditRoot = rbm_root(); gEditKey = seqKeyOf(gEditRoot); gEditBefore = [NSMutableDictionary dictionary]; gEditName = name.length ? name : @"Edit Bus"; gEditWhat = nil; }
    return [NSString stringWithFormat:@"edit depth %d '%@'", gEditDepth, gEditName];
}
// A gesture cancelled because its project moved or lost focus saves
// nothing. Return each edited stack the gesture still owns to its state
// before the gesture, so no unsaved level stays live in memory.
static void rbm_rollbackInactive(id root, NSString *key, NSDictionary *b, NSDictionary *receipts) {
    // The clip comes from this root. A closed project may already have
    // released its sequence, which the clip then no longer reports either.
    NSDictionary *live = rb_liveByKey(scanBusClips(root));
    id seq = msg0(root, "sequence");
    for (NSString *u in b) {
        NSArray *input = [receipts[u] lastObject][u];
        if (![input isKindOfClass:NSArray.class] || ![b[u] isKindOfClass:NSData.class]) continue;
        id clip = live[u];
        if (input[2] == NSNull.null) {
            id st = nil;
            @synchronized (gStore) { st = key ? gStore[key][u][@"stack"] : nil; }
            if (!clip && st && [input[0] isEqual:rbm_stackState(st)]) rbm_syncStack(st, unarchive(b[u]));
            continue;
        }
        id st = msg0(clip, "localAudioEffects");
        if (clip && msg0(clip, "sequence") == seq && (!seq || msg0(seq, "primaryObject") == root) &&
            input[2] == rb_ownerToken(clip) && input[4] == rb_ownerToken(st) &&
            [input[0] isEqual:rbm_stackState(st)] && [input[1] isEqual:rb_playback(clip)] &&
            [input[3] isEqual:uidOfRole(rbFirstRole(clip))]) rbm_syncStack(st, unarchive(b[u]));
    }
}
static NSString *rbm_finish(RBStoreEdit edit, BOOL cancel, NSDictionary *receipts, NSArray *masks) {
    if (gEditDepth <= 0) return @"not in an edit";
    if (--gEditDepth > 0) return [NSString stringWithFormat:@"edit depth %d", gEditDepth];
    NSDictionary *b = gEditBefore; NSString *n = gEditName, *w = gEditWhat ?: @"edit"; gEditBefore = nil;
    id root = gEditRoot; gEditRoot = nil;
    NSString *key = gEditKey; gEditKey = nil;
    NSString *failure = gEditFailure; gEditFailure = nil;
    NSDictionary *accepted = gEditInputs; gEditInputs = nil;
    NSUndoManager *manager = gEditManager; gEditManager = nil;
    if (!b.count && failure) return failure;
    if (receipts && ![accepted isEqual:receipts]) cancel = YES;
    receipts = accepted;
    if (b.count && ![seqKeyOf(root) isEqual:key]) {
        rbm_rollbackInactive(root, key, b, receipts);
        @synchronized (gStore) { if (key) [gStore removeObjectForKey:key]; }
        return @"ERR Project location changed. Edit cancelled.";
    }
    if (b.count && root != rbm_root()) {
        // A late wheel timeout is never permission to save the inactive
        // project or register an action on the newly active manager.
        rbm_rollbackInactive(root, key, b, receipts);
        if (![key isEqual:seqKeyOf(rbm_root())]) [gStore removeObjectForKey:key];
        return @"ERR Project changed before saving. Check the previous project.";
    }
    if (b.count && (cancel || manager != seqUndoManager())) return rbm_revert(root, b, receipts);
    NSString *error = b.count ? rbm_commitEdited(b, n, w, edit, receipts, masks) : nil;
    if (error) return error;
    return [NSString stringWithFormat:@"edit ended: %lu busses, one undo step '%@'", (unsigned long)b.count, n];
}
static void rbm_trimClearKey(NSString *uuid);
static NSString *rbm_end(void) {
    id root = gEditRoot;
    NSArray *uids = gEditBefore.allKeys;
    NSString *result = rbm_finish(nil, NO, nil, nil);
    if ([result hasPrefix:@"ERR"]) for (NSString *uid in uids) rbm_trimClearKey(rbm_meterKey(root, uid));
    return result;
}
// run a mutation on a role's bus. blk returns nil on success or an error string.
static NSString *rbm_applyMutation(NSString *roleArg, NSString *action, NSString *what, NSString *(^blk)(id stack)) {
    id root = rbm_root(); if (!root) return @"ERR no open project";
    if (gEditDepth && (root != gEditRoot || ![gEditKey isEqual:seqKeyOf(root)])) return @"ERR project changed during the edit";
    NSString *u = rbm_resolve(root, roleArg); if (!u) return [NSString stringWithFormat:@"ERR no audio role '%@' in this project", roleArg];
    NSString *key = seqKeyOf(root);
    id target = nil;
    if (!rbm_controlTarget(root, u, &target)) return @"ERR Conflicting, protected or unconfirmed mix. No edit was made.";
    NSUndoManager *manager = seqUndoManager();
    if (!manager.undoRegistrationEnabled || (gEditDepth && manager != gEditManager))
        return @"ERR Undo is unavailable. No edit was made.";
    if (gEditInputs[u] && ![gEditInputs[u] isEqual:rbm_editImage(root, @[u], NO)])
        return @"ERR The edited bus changed during the gesture.";
    if (!target && !rbs_sync(key, activeSequence())) return @"ERR Could not verify the saved mix timecode.";
    id existing = rbm_stack(root, u, NO, NULL);
    id callBefore = existing ? archive(existing) : [NSNull null];
    if (!callBefore) return @"ERR could not snapshot the bus";
    id st = existing ?: rbm_stack(root, u, YES, NULL); if (!st) return @"ERR could not get or create the bus stack";
    if (root != rbm_root() || ![key isEqual:seqKeyOf(root)] ||
        (target && st != msg0(target, "localAudioEffects"))) return @"ERR Mix target changed before the edit.";
    BOOL addedEditEntry = NO;
    if (gEditDepth > 0) {
        if (!gEditBefore[u]) { gEditBefore[u] = callBefore; addedEditEntry = YES; }
        if (!gEditWhat) gEditWhat = what;
    }
    NSString *err = nil;
    @try { err = blk(st); } @catch (id e) { err = @"the host rejected the edit"; }
    if (!err && rb_stackBad(st)) {                  // v470 backstop: whatever the block did, never leave NaN/Inf in a level or pan
        rb_log(@"rbm_mutate '%@' on %@ produced a non-finite level/pan; restoring the previous state", action, rbm_nameOf(root, u));
        err = @"non-finite level/pan refused";
    }
    NSDictionary *routing = rb_routingClips(root);
    id current = routing[u];
    BOOL owned = routing && root == rbm_root() && [key isEqual:seqKeyOf(root)] &&
        current == target && (current ? msg0(current, "localAudioEffects") : gStore[key][u][@"stack"]) == st;
    if (!owned) return @"ERR The edit target changed. Check the affected bus.";
    NSArray *input = err ? nil : rbm_editImage(root, @[u], NO);
    if (!input && !err) err = @"could not verify the edited settings";
    if (err) {
        BOOL restored = rbm_restore(root, u, callBefore);
        if (addedEditEntry) [gEditBefore removeObjectForKey:u];
        if (!restored) return @"ERR Could not verify rollback. Check the affected bus before continuing.";
        return [@"ERR " stringByAppendingString:err];
    }
    if (root != rbm_root() || ![key isEqual:seqKeyOf(root)]) {
        @synchronized (gStore) { if (key) [gStore removeObjectForKey:key]; }
        return @"ERR Project changed during edit";
    }
    if (gEditDepth == 0) {
        if (manager != seqUndoManager()) return rbm_revert(root, @{u:callBefore}, @{u:input});
        NSString *failure = rbm_commitEdited(@{u:callBefore}, action, what, nil, @{u:input}, nil);
        if (failure) return failure;
    } else { gEditInputs[u] = input; gRBGen++; return @"edit pending"; }

    return [NSString stringWithFormat:@"%@ ok: fx=%lu lvl0=%.2fdB keys=%@", rbm_nameOf(root, u), (unsigned long)[msg0(st, "effects") count], rbm_dB(rbm_levelAt(st, 0)), rbm_keysStr(st)];
}

static NSString *rbm_mutate(NSString *roleArg, NSString *action, NSString *what, NSString *(^blk)(id stack)) {
    NSString *result = rbm_applyMutation(roleArg, action, what, blk);
    if (gEditDepth && [result hasPrefix:@"ERR"] && !gEditFailure) gEditFailure = result;
    return result;
}
// ---------- mutations ----------
static NSString *rbm_setConstant(id st, double dB) {
    dB = rb_clampDB(dB); if (isnan(dB)) { rb_log(@"rbm_setConstant: NaN dB skipped"); return @"NaN level skipped"; }
    if (rbm_keyCount(st) > 0) return @"bus has keyframes; give a time (setLevel:atSeconds:) or clear the keys first";
    id ch = rbm_levelCh(st); double lin = rbm_lin(dB);
    double rawBefore = ((double(*)(id,SEL,CMTime))objc_msgSend)(ch, SEL_("curveDoubleValueAtTime:"), rbm_t(0));
    ((void(*)(id,SEL,double))objc_msgSend)(ch, SEL_("setInitialCurveDoubleValue:"), lin);
    { double rawAfter = ((double(*)(id,SEL,CMTime))objc_msgSend)(ch, SEL_("curveDoubleValueAtTime:"), rbm_t(0));
      if (!isfinite(rawAfter) || !isfinite(rawBefore)) rb_log(@"rbm_setConstant DIAG: ch=%@ set %.5f lin: raw before=%f after=%f init=%f keys=%ld", [ch class], lin, rawBefore, rawAfter, ((double(*)(id,SEL))objc_msgSend)(ch, SEL_("initialCurveDoubleValue")), rbm_keyCount(st)); }
    if (fabs(rbm_levelAt(st, 0) - lin) > 1e-4 || fabs(rbm_levelAt(st, 5) - lin) > 1e-4)      // fall back to a plain set
        ((void(*)(id,SEL,double,CMTime,unsigned))objc_msgSend)(ch, SEL_("setCurveDoubleValue:atTime:options:"), lin, rbm_t(0), 0u);
    if (rbm_keyCount(st) || fabs(rbm_levelAt(st, 0) - lin) > 1e-4 ||
        fabs(rbm_levelAt(st, 5) - lin) > 1e-4) return @"constant level did not stick";
    return nil;
}
static BOOL rbm_deletePoint(id ch, CMTime time);
// Preserve every other key. A positive acknowledgement for the requested
// sample alone cannot establish what happened to its neighbours.
static NSString *rbm_writePoint(id ch, CMTime at, double value) {
    if (!CMTIME_IS_NUMERIC(at) || at.epoch || !isfinite(value)) return @"invalid automation point";
    NSArray *before = rbm_points(ch);
    if (!before) return @"could not read the complete curve";
    NSMutableArray *retained = [NSMutableArray array];
    for (NSDictionary *point in before) {
        if (CMTimeCompare(rbm_pointTime(point), at)) [retained addObject:point];
        else if (!rbm_deletePoint(ch, at)) return @"could not replace the key";
    }
    ((void(*)(id,SEL,double,CMTime,unsigned))objc_msgSend)(ch, SEL_("setCurveDoubleValue:atTime:options:"), value, at, 1u);
    NSArray *after = rbm_points(ch);
    if (after.count != retained.count + 1) return @"automation key count changed";
    NSUInteger index = 0;
    for (NSDictionary *point in after) {
        if (!CMTimeCompare(rbm_pointTime(point), at)) {
            if (fabs([point[@"linear"] doubleValue] - value) > 1e-6) return @"automation value differs";
        } else {
            if (index >= retained.count || CMTimeCompare(rbm_pointTime(point), rbm_pointTime(retained[index])) ||
                ![point[@"linear"] isEqual:retained[index][@"linear"]]) return @"a neighbouring automation point changed";
            index++;
        }
    }
    return index == retained.count ? nil : @"could not confirm the complete curve";
}
static NSString *rbm_setKey(id st, double t, double dB) {
    if (!isfinite(t) || isnan(dB)) return @"invalid level or time";
    return rbm_writePoint(rbm_levelCh(st), rbm_t(t), rbm_lin(rb_clampDB(dB)));
}
static BOOL rbm_deletePoint(id ch, CMTime time) {
    NSArray *before = rbm_points(ch);
    if (!before.count || !((BOOL(*)(id,SEL,CMTime))objc_msgSend)(ch, SEL_("removeKeyframeAtTime:"), time)) return NO;
    NSMutableArray *remaining = [NSMutableArray array];
    for (NSDictionary *point in before) if (CMTimeCompare(rbm_pointTime(point), time)) [remaining addObject:point];
    return remaining.count + 1 == before.count && [remaining isEqual:rbm_points(ch)];
}
static NSString *rbm_moveKey(id st, double t0, double t1, double dB /* NAN = keep */) {
    id ch = rbm_levelCh(st);
    CMTime ex; if (!rbm_keyTime(st, t0, &ex)) return [NSString stringWithFormat:@"no keyframe at %.3f", t0];
    double v = NAN;
    for (NSDictionary *point in rbm_points(ch)) if (!CMTimeCompare(rbm_pointTime(point), ex))
        v = [point[@"linear"] doubleValue];
    if (!isfinite(v)) return @"could not read the keyframe";
    if (!isnan(dB)) v = rbm_lin(rb_clampDB(dB));
    if (!isfinite(t1)) return @"NaN time skipped";
    if (!rbm_deletePoint(ch, ex)) return @"could not remove keyframe";
    return rbm_setKey(st, t1, rbm_dB(v));
}
static NSString *rbm_removeKey(id st, double t) {
    id ch = rbm_levelCh(st);
    CMTime ex; if (!rbm_keyTime(st, t, &ex)) return [NSString stringWithFormat:@"no keyframe at %.3f", t];
    return rbm_deletePoint(ch, ex) ? nil : @"could not remove keyframe";
}
static NSString *rbm_clearKeys(id st) {
    id ch = rbm_levelCh(st);
    if (!rbm_clearChannel(ch)) return @"could not remove all keyframes";
    return nil;
}
// v596: an Effects Preset (FCP "Save Audio Effects Preset") holds a whole stack; FFEffect newEffectWithID: on its ID
// gives a single placeholder. Unpack the preset file and add each of its user effects (copies, in order).
static NSArray *rbm_presetEffects(NSString *effectID) {
    Class ek = objc_getClass("FFEffect");
    @try {
        if (![ek respondsToSelector:SEL_("isEffectPreset:")] || !((BOOL(*)(id,SEL,id))objc_msgSend)((id)ek, SEL_("isEffectPreset:"), effectID)) return nil;
        NSURL *url = nil;
        id fx = [ek respondsToSelector:SEL_("newEffectWithID:")] ? (__bridge_transfer id)((void *(*)(id,SEL,id))objc_msgSend)((id)ek, SEL_("newEffectWithID:"), effectID) : nil;
        if ([fx respondsToSelector:SEL_("presetURL")]) url = msg0(fx, "presetURL");
        if (![url isKindOfClass:[NSURL class]]) {      // fallback: find the file by display name
            id nm = ((id(*)(id,SEL,id))objc_msgSend)((id)ek, SEL_("displayNameForEffectID:"), effectID);
            Class pk = objc_getClass("FFEffectPreset"); id dir = [pk respondsToSelector:SEL_("directoryURL")] ? msg0(pk, "directoryURL") : nil;
            if ([dir isKindOfClass:[NSURL class]] && [nm isKindOfClass:[NSString class]]) url = [dir URLByAppendingPathComponent:[nm stringByAppendingPathExtension:@"effectsPreset"]];
        }
        NSData *d = [url isKindOfClass:[NSURL class]] ? [NSData dataWithContentsOfURL:url] : nil;
        if (!d) { rb_log(@"preset: no file for %@ (url %@)", effectID, url); return @[]; }
        NSKeyedUnarchiver *u = [[NSKeyedUnarchiver alloc] initForReadingFromData:d error:NULL]; u.requiresSecureCoding = NO;
        id bundle = [u decodeObjectForKey:@"audioEffectsObjectBundle"]; [u finishDecoding];
        Class pk = objc_getClass("FFEffectPreset");
        if (bundle && [pk respondsToSelector:SEL_("updateAudioEffectsObjectBundleToEDEL4Parameters:")]) ((void(*)(id,SEL,id))objc_msgSend)((id)pk, SEL_("updateAudioEffectsObjectBundleToEDEL4Parameters:"), bundle);
        id ust = [bundle respondsToSelector:SEL_("userEffects")] ? msg0(bundle, "userEffects") : nil;
        NSArray *fxs = ust ? msg0(ust, "effects") : nil;
        rb_log(@"preset: %@ -> %lu effect(s) from %@", effectID, (unsigned long)fxs.count, url.lastPathComponent);
        return [fxs isKindOfClass:[NSArray class]] ? fxs : @[];
    } @catch (id e) { rb_log(@"preset: exception %@", e); return @[]; }
}
// Final Cut fills in an audio unit's parameters when it joins the stack, so
// only its identity and switch can match the state from before. Any other
// effect must arrive unchanged, and so must everything already in the stack.
static BOOL rbm_effectsJoined(id st, NSArray *before, NSArray *added, NSArray *states) {
    NSArray *now = rbm_stackState(st)[@"effects"];
    if (now.count != before.count + added.count ||
        ![[now subarrayWithRange:NSMakeRange(0, before.count)] isEqual:before]) return NO;
    Class unit = objc_getClass("FFAudioUnitEffect");
    for (NSUInteger i = 0; i < added.count; i++) {
        NSArray *state = states[i], *joined = now[before.count + i];
        if ([joined isEqual:state]) continue;
        if (!unit || ![added[i] isKindOfClass:unit] ||
            ![joined[0] isEqual:state[0]] || ![joined[1] isEqual:state[1]]) return NO;
    }
    return YES;
}
static NSString *rbm_addEffect(id st, NSString *effectID) {
    NSArray *before = rbm_stackState(st)[@"effects"];
    if (!before) return @"could not read the effect stack";
    Class ek = objc_getClass("FFEffect");
    NSArray *pfx = rbm_presetEffects(effectID);
    if (pfx) {
        if (!pfx.count) return @"effects preset holds no audio effects (or could not be read)";
        NSMutableArray *added = [NSMutableArray array], *states = [NSMutableArray array];
        for (id f in pfx) {
            id c = [f copy];
            NSArray *state = rbm_effectState(f);
            if (!c || !state) return @"could not copy every preset effect";
            [added addObject:c]; [states addObject:state];
            ((void(*)(id,SEL,id))objc_msgSend)(st, SEL_("addEffect:"), c);
        }
        return rbm_effectsJoined(st, before, added, states) ? nil : @"the applied preset differs";
    }
    id fx = nil;
    if ([ek respondsToSelector:SEL_("newEffectWithID:")]) fx = (__bridge_transfer id)((void *(*)(id,SEL,id))objc_msgSend)(ek, SEL_("newEffectWithID:"), effectID);
    if (!fx) return [NSString stringWithFormat:@"unknown effect ID '%@'", effectID];
    NSArray *state = rbm_effectState(fx);
    if (!state || ![state.firstObject isEqual:effectID]) return @"could not identify the new effect";
    ((void(*)(id,SEL,id))objc_msgSend)(st, SEL_("addEffect:"), fx);
    return rbm_effectsJoined(st, before, @[fx], @[state]) ? nil : @"the added effect differs";
}
static NSString *rbm_removeEffect(id st, NSUInteger i) {
    NSArray *fx = [msg0(st, "effects") copy];
    if (i >= fx.count) return [NSString stringWithFormat:@"no effect at index %lu", (unsigned long)i];
    NSMutableArray *expected = [rbm_stackState(st)[@"effects"] mutableCopy];
    if (i >= expected.count) return @"could not read the effect stack";
    [expected removeObjectAtIndex:i];
    rbf_closeEffectWindow(fx[i]);
    ((void(*)(id,SEL,id))objc_msgSend)(st, SEL_("removeEffect:"), fx[i]);
    if (![expected isEqual:rbm_stackState(st)[@"effects"]]) return @"could not confirm effect removal";
    return nil;
}
static NSString *rbm_enableEffect(id st, NSUInteger i, BOOL on) {
    NSArray *fx = [msg0(st, "effects") copy];
    if (i >= fx.count) return [NSString stringWithFormat:@"no effect at index %lu", (unsigned long)i];
    NSMutableArray *expected = [rbm_stackState(st)[@"effects"] mutableCopy];
    if (i >= expected.count) return @"could not read the effect stack";
    // Final Cut also keeps on/off inside the effect's channel state. Read the
    // expected state from a private copy with the same switch.
    id copy = [fx[i] copy];
    if (!copy) return @"could not copy the effect";
    if (![rbm_effectState(copy) isEqual:expected[i]]) return @"the copied effect differs from the one in the stack";
    ((void(*)(id,SEL,BOOL))objc_msgSend)(copy, SEL_("setEnabled:"), on);
    NSArray *effect = rbm_effectState(copy);
    if (!effect || [effect[1] boolValue] != on) return @"could not read the effect state";
    expected[i] = effect;
    ((void(*)(id,SEL,BOOL))objc_msgSend)(fx[i], SEL_("setEnabled:"), on);
    return [expected isEqual:rbm_stackState(st)[@"effects"]] ? nil : @"could not confirm effect bypass";
}


// ---------- per-bus meter (post-bus: render notify on each bus child stream's output unit; stereo) ----------
// Ballistics live in ONE place (RBMeterParams): attack instant, release 20 dB per 300 ms, peak hold 1 s.
#define RB_METER_RELEASE_DB_PER_SEC (20.0 / 0.3)
#define RB_METER_HOLD_SEC 1.0
typedef struct { double v, hold; CFAbsoluteTime holdT, t; } RBBall;
static void rbBallUpdate(RBBall *b, double pk, CFAbsoluteTime now) {      // pk = linear peak read now
    double dt = b->t > 0 ? MIN(0.5, now - b->t) : 0; b->t = now;
    if (pk >= b->v) b->v = pk; else b->v *= pow(10.0, -RB_METER_RELEASE_DB_PER_SEC * dt / 20.0);
    if (b->v < 0.0005) b->v = 0;
    if (pk >= b->hold) { b->hold = pk; b->holdT = now; }
    else if (now - b->holdT > RB_METER_HOLD_SEC) { b->hold *= pow(10.0, -RB_METER_RELEASE_DB_PER_SEC * dt / 20.0); if (b->hold < 0.0005) b->hold = 0; }
}
// v551 live trim: while a fader is dragged during playback, the new level is heard at once by scaling the bus output
// in this same render notify (smoothed per sample, ~10 ms), with no playback rebuild. Only streams that existed when
// the drag began get it (gen <= trimGen); the stream rebuilt after the commit already carries the new level.
// Render callbacks cannot wait for the UI or allocate. The slot fields are
// individual samples, published without locks on Apple silicon.
_Static_assert(__atomic_always_lock_free(sizeof(double), 0) && __atomic_always_lock_free(sizeof(long), 0),
               "Meters require lock-free atomics");
typedef struct {
    _Atomic(double) rmsL, rmsR, pkL, pkR, stamp, trim;
    _Atomic(long) blocks, gen, trimGen, firstGen;
} RBMeterSlot;
static NSString *rbm_meterKey(id root, NSString *uuid) {
    id seq = msg0(root, "sequence");
    NSString *lib = libPathOfSeq(seq), *sid = str(msg0(seq, "mediaIdentifier"));
    if (!lib.length || !sid.length || !uuid.length) return nil;
    // Export copies can share both the library path and the project ID.
    // Only a graph from this editor root may receive a live drag.
    static char sessionTag;
    NSString *session;
    @synchronized (root) {
        session = objc_getAssociatedObject(root, &sessionTag);
        if (!session) {
            session = NSUUID.UUID.UUIDString;
            objc_setAssociatedObject(root, &sessionTag, session, OBJC_ASSOCIATION_RETAIN);
        }
    }
    return [NSString stringWithFormat:@"%@|%@|%@|%@", session, lib, sid, uuid];
}
typedef struct { void *sl; long gen; float cur; } RBMeterRef;
#define RB_SLOTS 128
static os_unfair_lock gSlotRolesLock = OS_UNFAIR_LOCK_INIT;
static RBMeterSlot gSlots[RB_SLOTS]; static NSMutableArray *gSlotRoles; static _Atomic(BOOL) gBusMeter = YES;
static inline void rbm_trimBuf(float *x, UInt32 m, UInt32 stride, float *cur, float tgt) {
    float c = *cur; const float k = 0.002f;
    for (UInt32 i = 0; i < m; i++) { if (i % stride == 0 && c != tgt) { c += (tgt - c) * k; if (fabsf(tgt - c) < 1e-5f) c = tgt; } x[i] *= c; }
    *cur = c;
}
static OSStatus rbm_renderSamples(void *refp, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, UInt32 bus, UInt32 n, AudioBufferList *io) {
    if (!gEnabled || !n || !refp || !flags || !(*flags & kAudioUnitRenderAction_PostRender) ||
        (*flags & (kAudioUnitRenderAction_PostRenderError | kAudioUnitRenderAction_OutputIsSilence)) ||
        !io || !io->mNumberBuffers) return noErr;
    RBMeterRef *ref = (RBMeterRef *)refp; RBMeterSlot *sl = (RBMeterSlot *)ref->sl;
    if (!sl) return noErr;
    float tgt = (ref->gen <= sl->trimGen) ? (float)sl->trim : 1.0f;
    if (ref->gen < sl->firstGen) return noErr;
    if (!isfinite(tgt) || tgt < 0) tgt = 1.0f;
    // Each AudioBuffer can contain a group of interleaved channels. Start
    // every group on the same gain trajectory and advance by frames, once.
    BOOL meter = gBusMeter, trim = tgt != 1.0f || ref->cur != 1.0f;
    if (!meter && !trim) return noErr;
    double sum[2] = {0, 0}; float pk[2] = {0, 0}; UInt32 cnt[2] = {0, 0};
    float initial = ref->cur;
    UInt32 longest = 0, first = 0;
    for (UInt32 b = 0; b < io->mNumberBuffers; b++) {
        AudioBuffer *buffer = &io->mBuffers[b];
        UInt32 nc = buffer->mNumberChannels;
        if (!nc) continue;
        float *x = (float *)buffer->mData;
        UInt32 frames = x ? MIN(n, buffer->mDataByteSize / sizeof(float) / nc) : 0;
        if (trim && frames) {
            float gain = initial;
            rbm_trimBuf(x, frames * nc, nc, &gain, tgt);
            if (frames > longest) { longest = frames; ref->cur = gain; }
        }
        // The pane displays the first two channels in stream order.
        if (meter) for (UInt32 lane = 0; lane < nc && lane + first < 2; ++lane) {
            UInt32 c = first + lane;
            for (UInt32 frame = 0; frame < frames; ++frame) {
                float sample = x[frame * nc + lane];
                if (!isfinite(sample)) continue;
                pk[c] = fmaxf(pk[c], fabsf(sample));
                sum[c] += (double)sample * sample; cnt[c]++;
            }
        }
        first = MIN(2u, first + MIN(2u, nc));
    }
    if (!cnt[0]) return noErr;
    if (first == 1) { pk[1] = pk[0]; sum[1] = sum[0]; cnt[1] = cnt[0]; }
    double rl = sqrt(sum[0] / cnt[0]), rr = cnt[1] ? sqrt(sum[1] / cnt[1]) : rl;
    sl->rmsL = sl->rmsL * 0.5 + rl * 0.5; sl->rmsR = sl->rmsR * 0.5 + rr * 0.5;
    sl->pkL = fmax((double)pk[0], sl->pkL * 0.97); sl->pkR = fmax((double)pk[1], sl->pkR * 0.97);
    sl->stamp = CFAbsoluteTimeGetCurrent(); sl->blocks++;
    return noErr;
}
// AudioUnit may call back after the stream releases its last reference.
// Pass only an opaque integer to the AU. All storage reachable from the
// render thread has process lifetime. A late callback must match the exact
// registration both before and after acquiring its single-render guard.
#define RB_REGISTRATIONS 2048
typedef struct {
    _Atomic(uintptr_t) cookie;
    _Atomic(unsigned) rendering;
    unsigned long epoch;
    RBMeterRef ref;
} RBMeterRegistration;
static RBMeterRegistration gRegistrations[RB_REGISTRATIONS];
static unsigned gSlotUsers[RB_SLOTS]; // under gSlotRolesLock, includes draining callbacks
static uintptr_t gNextRegistration;
static RBMeterRegistration *rbm_registration(uintptr_t cookie) {
    return &gRegistrations[cookie % RB_REGISTRATIONS];
}
static RBMeterRef *rbm_enterRender(uintptr_t cookie) {
    RBMeterRegistration *r = rbm_registration(cookie);
    if (!cookie || r->cookie != cookie || atomic_exchange(&r->rendering, 1)) return NULL;
    if (r->cookie != cookie || !gEnabled || r->epoch != gStreamEpoch) {
        r->rendering = 0;
        return NULL;
    }
    return &r->ref;
}
static OSStatus rbm_meterNotify(void *opaque, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts,
                                UInt32 bus, UInt32 n, AudioBufferList *io) {
    uintptr_t cookie = (uintptr_t)opaque;
    RBMeterRef *ref = rbm_enterRender(cookie);
    if (!ref) return noErr;
    OSStatus result = rbm_renderSamples(ref, flags, ts, bus, n, io);
    rbm_registration(cookie)->rendering = 0;
    return result;
}
static void rbm_retire(uintptr_t cookie) {
    if (cookie) atomic_compare_exchange_strong(&rbm_registration(cookie)->cookie, &cookie, 0);
}
// A stream's destruction is a revocation point, not evidence that its
// underlying AU is safe to message. Never dereference a stale unit here.
#define RB_LEASE_CLASS_(x) x##MeterLease
#define RB_LEASE_CLASS(x) RB_LEASE_CLASS_(x)
#define RBMeterLease RB_LEASE_CLASS(RBBus)
@interface RBMeterLease : NSObject
@property (nonatomic) uintptr_t cookie;
@end
@implementation RBMeterLease
- (void)dealloc { rbm_retire(_cookie); }
@end
static uintptr_t rbm_reserveMeter(NSString *uuid, unsigned long epoch) {
    if (!uuid.length || !gEnabled || epoch != gStreamEpoch) return 0;
    os_unfair_lock_lock(&gSlotRolesLock);
    @try {
        RBMeterRegistration *freeEntry = NULL;
        for (NSUInteger j = 0; j < RB_REGISTRATIONS; ++j) {
            RBMeterRegistration *r = &gRegistrations[j];
            if (r->cookie || r->rendering) continue;
            if (r->ref.sl) {
                --gSlotUsers[(RBMeterSlot *)r->ref.sl - gSlots];
                r->ref.sl = NULL;
            }
            if (!freeEntry) freeEntry = r;
        }
        if (!freeEntry || gNextRegistration >= UINTPTR_MAX / RB_REGISTRATIONS) return 0;
        if (!gSlotRoles) gSlotRoles = [NSMutableArray array];
        NSUInteger i = [gSlotRoles indexOfObject:uuid];
        if (i == NSNotFound) {
            if (gSlotRoles.count < RB_SLOTS) {
                i = gSlotRoles.count;
                [gSlotRoles addObject:[uuid copy]];
            } else {
                for (i = 0; i < RB_SLOTS && gSlotUsers[i]; ++i) {}
                if (i == RB_SLOTS) return 0;
                gSlotRoles[i] = [uuid copy];
            }
        }
        RBMeterSlot *slot = &gSlots[i];
        if (!gSlotUsers[i]++) {
            slot->firstGen = slot->gen + 1;
            slot->trimGen = 0; slot->trim = 1;
            slot->pkL = slot->pkR = slot->rmsL = slot->rmsR = 0;
            slot->stamp = 0; slot->blocks = 0;
        }
        uintptr_t cookie = ++gNextRegistration * RB_REGISTRATIONS + (freeEntry - gRegistrations);
        freeEntry->ref = (RBMeterRef){slot, ++slot->gen, 1.0f};
        freeEntry->epoch = epoch;
        freeEntry->cookie = cookie; // publish after initialization
        return cookie;
    } @finally { os_unfair_lock_unlock(&gSlotRolesLock); }
}
static void rbm_attachMeterAU(AudioUnit au, NSString *uuid, id stream, unsigned long epoch) {
    static char leaseTag;
    if (!au || !stream || !uuid) return;
    RBMeterLease *lease = [RBMeterLease new];
    lease.cookie = rbm_reserveMeter(uuid, epoch);
    if (!lease.cookie) { rb_log(@"rbm: meter unavailable for %@", uuid); return; }
    OSStatus error = AudioUnitAddRenderNotify(au, rbm_meterNotify, (void *)lease.cookie);
    if (error) {
        rbm_retire(lease.cookie);
        rb_log(@"rbm: bus meter AddRenderNotify err=%d", (int)error);
        return;
    }
    objc_setAssociatedObject(stream, &leaseTag, lease, OBJC_ASSOCIATION_RETAIN);
}
// live trim API (main thread). begin: streams alive now take the trim; set: linear ratio new/old; end: nothing to undo,
// later-built streams ignore it, and the next begin resets it.
static BOOL rbm_trimBegin(NSString *uuid) {
    uuid = rbm_meterKey(rbm_root(), uuid);
    if (!uuid) return NO;
    BOOL ok = NO;
    os_unfair_lock_lock(&gSlotRolesLock);
    NSUInteger i = gSlotRoles ? [gSlotRoles indexOfObject:uuid] : NSNotFound;
    if (i != NSNotFound) { gSlots[i].trim = 1.0; gSlots[i].trimGen = gSlots[i].gen; ok = YES; }
    os_unfair_lock_unlock(&gSlotRolesLock);
    return ok;
}
static void rbm_trimSet(NSString *uuid, double ratio) {
    uuid = rbm_meterKey(rbm_root(), uuid);
    if (!uuid || !isfinite(ratio) || ratio < 0) return;
    os_unfair_lock_lock(&gSlotRolesLock);
    NSUInteger i = gSlotRoles ? [gSlotRoles indexOfObject:uuid] : NSNotFound;
    if (i != NSNotFound) gSlots[i].trim = MIN(ratio, 16.0);
    os_unfair_lock_unlock(&gSlotRolesLock);
}
static void rbm_trimClearKey(NSString *uuid) {
    if (!uuid) return;
    os_unfair_lock_lock(&gSlotRolesLock);
    NSUInteger i = gSlotRoles ? [gSlotRoles indexOfObject:uuid] : NSNotFound;
    if (i != NSNotFound) { gSlots[i].trim = 1.0; gSlots[i].trimGen = 0; }
    os_unfair_lock_unlock(&gSlotRolesLock);
}
static void rbm_trimClear(NSString *uuid) { rbm_trimClearKey(rbm_meterKey(rbm_root(), uuid)); }
// called from buildMix for each bus child
static void rbm_attachMeter(id child, NSString *uuid, unsigned long epoch) {
    if (!uuid) return;
    @try {
        AudioUnit au = G_GetAU(ptr0(child, "graph"), ptr0(child, "pullNode"));
        if (!au) { rb_log(@"rbm: no AudioUnit for bus child meter"); return; }
        rbm_attachMeterAU(au, uuid, child, epoch);
    } @catch (id e) { rb_log(@"rbm: attachMeter exception %@", e); }
}
static BOOL rbm_meterReadLR(NSString *uuid, double *rmsL, double *rmsR, double *pkL, double *pkR) {   // linear; 0 when no audio was rendered in the last 0.3 s
    uuid = rbm_meterKey(rbm_root(), uuid);
    *rmsL = *rmsR = *pkL = *pkR = 0;
    if (!uuid) return NO;
    os_unfair_lock_lock(&gSlotRolesLock);
    NSUInteger i = gSlotRoles ? [gSlotRoles indexOfObject:uuid] : NSNotFound;
    BOOL valid = i != NSNotFound && CFAbsoluteTimeGetCurrent() - gSlots[i].stamp <= 0.3;
    if (valid) {
        RBMeterSlot *sl = &gSlots[i];
        *rmsL = sl->rmsL; *rmsR = sl->rmsR; *pkL = sl->pkL; *pkR = sl->pkR;
    }
    os_unfair_lock_unlock(&gSlotRolesLock);
    return valid;
}

// ---------- ObjC surface for views ----------
@interface RBBus : NSObject
@property (readonly) NSString *roleUID, *roleName;
@property (readonly) NSString *parentUID;           // main role uid when this is a SUBROLE bus, else nil
@property (readonly) BOOL isSubrole;
@property (readonly) NSColor *color;                 // nil when not cheaply available
@property (readonly) BOOL exists;                    // a stack exists (otherwise it is created on first write)
@property (readonly) BOOL hasKeyframes;
@property (readonly) NSArray *keyframes;             // @[ @{seconds, dB} ]
@property (readonly) NSArray *effects;               // @[ @{index, name, effectID, enabled} ]
@property (readonly) double meterPeak, meterRMS;     // linear 0..1, post-bus, mono (max / mean of L,R); 0 when nothing rendered in the last 0.3 s
@property (readonly) double meterPeakL, meterPeakR, meterRMSL, meterRMSR;
+ (instancetype)busForUID:(NSString *)uid;
- (double)levelDBAtSeconds:(double)t;
@end
@interface RBBusModel : NSObject
+ (NSArray<RBBus *> *)busses;
+ (RBBus *)busForRoleName:(NSString *)name;
+ (NSArray<RBBus *> *)subBussesForRole:(NSString *)mainRoleName;     // subrole busses of a main role (used subroles, sorted by name)
+ (RBBus *)master;                                      // the master pseudo-bus (uid "__master__", not in +busses)
+ (NSString *)setLevelDB:(double)dB forRole:(NSString *)role;                    // constant (bus without keys)
+ (NSString *)setLevelDB:(double)dB atSeconds:(double)t forRole:(NSString *)role;// keyframe
+ (NSString *)moveKeyFrom:(double)t0 to:(double)t1 toDB:(double)dB forRole:(NSString *)role; // dB NAN keeps value
+ (NSString *)removeKeyAt:(double)t forRole:(NSString *)role;
+ (NSString *)clearKeysForRole:(NSString *)role;
+ (NSString *)addEffectID:(NSString *)effectID forRole:(NSString *)role;
+ (NSString *)removeEffectAt:(NSUInteger)i forRole:(NSString *)role;
+ (NSString *)setEffectAt:(NSUInteger)i enabled:(BOOL)on forRole:(NSString *)role;
+ (void)beginEdit:(NSString *)undoName;
+ (void)endEdit;
+ (void)undo;
+ (void)redo;
@end

@interface RBBusModel (FxEdit)
+ (NSString *)openEffectAt:(NSUInteger)i forRole:(NSString *)role;      // RoleBusFxEdit.m
@end

@interface RBBusModel (FxParams)
+ (NSArray *)paramsOfEffectAt:(NSUInteger)i forRole:(NSString *)role;
+ (NSDictionary *)presetsOfEffectAt:(NSUInteger)i forRole:(NSString *)role;      // v159 @{names, active} or nil
+ (NSString *)setPreset:(NSInteger)idx effectAt:(NSUInteger)i forRole:(NSString *)role;
+ (NSString *)setParam:(NSString *)name toValue:(double)v effectAt:(NSUInteger)i forRole:(NSString *)role;
@end

@interface RBBusModel (RBPan)
+ (NSString *)setPan:(double)pan forRole:(NSString *)role;     // -100..100 (RoleBusPan.m)
+ (double)panForRole:(NSString *)role;
@end

@interface RBBusModel (RBPanKeys)
+ (NSString *)setPan:(double)pan atSeconds:(double)t forRole:(NSString *)role;      // v158 pan keyframes
+ (NSString *)clearPanKeysForRole:(NSString *)role;
+ (double)panAtSeconds:(double)t forRole:(NSString *)role;
+ (BOOL)hasPanKeysForRole:(NSString *)role;
@end

@interface RBBusModel (RBGuard)
+ (NSString *)faderSetDB:(double)dB currentDB:(double)cur forRole:(NSString *)role;   // v214: arm-aware fader (RoleBusGuard.m)
+ (NSString *)panDragTo:(double)pan currentPan:(double)cur forRole:(NSString *)role;
+ (BOOL)isArmedForRole:(NSString *)role;
+ (void)setArmed:(BOOL)on forRole:(NSString *)role;
@end

static NSMutableDictionary *gBusObjs;
@implementation RBBus {
    NSString *_uid, *_name;
}
+ (instancetype)busForUID:(NSString *)uid {
    if (!gBusObjs) gBusObjs = [NSMutableDictionary dictionary];
    RBBus *b = gBusObjs[uid];
    if (!b) { b = [RBBus new]; b->_uid = uid; gBusObjs[uid] = b; }
    id root = rbm_root(); b->_name = rbm_nameOf(root, uid) ?: b->_name;
    return b;
}
- (NSString *)roleUID { return _uid; }
- (NSString *)roleName { return _name; }
- (NSString *)parentUID { return rbm_parentOf(rbm_root(), _uid); }
- (BOOL)isSubrole { return [self parentUID] != nil; }
- (NSColor *)color {
    id root = rbm_root();
    if ([self parentUID]) {
        for (NSDictionary *r in rbm_subList(root, [self parentUID])) if ([r[@"uuid"] isEqual:_uid]) {
            id c = msg0(r[@"role"], "color") ?: msg0(msg0(r[@"role"], "mainRole"), "color");
            return [c isKindOfClass:[NSColor class]] ? c : nil;
        }
        return nil;
    }
    for (NSDictionary *r in rbm_roleList(root)) if ([r[@"uuid"] isEqual:_uid]) {
        id c = msg0(r[@"role"], "color") ?: msg0(msg0(r[@"role"], "mainRole"), "color");
        return [c isKindOfClass:[NSColor class]] ? c : nil;
    }
    return nil;
}
- (id)stack { return rbm_stack(rbm_root(), _uid, NO, NULL); }
- (BOOL)exists { return [self stack] != nil; }
- (BOOL)hasKeyframes { return rbm_keyCount([self stack]) > 0; }
- (NSArray *)keyframes { return rbm_keys([self stack]); }
- (NSArray *)effects { return rbm_effects([self stack]); }
- (double)levelDBAtSeconds:(double)t { id s = [self stack]; return s ? rbm_dB(rbm_levelAt(s, t)) : 0; }
- (double)meterPeakL { double a, b, c, d; rbm_meterReadLR(_uid, &a, &b, &c, &d); return c; }
- (double)meterPeakR { double a, b, c, d; rbm_meterReadLR(_uid, &a, &b, &c, &d); return d; }
- (double)meterRMSL { double a, b, c, d; rbm_meterReadLR(_uid, &a, &b, &c, &d); return a; }
- (double)meterRMSR { double a, b, c, d; rbm_meterReadLR(_uid, &a, &b, &c, &d); return b; }
- (double)meterPeak { double a, b, c, d; rbm_meterReadLR(_uid, &a, &b, &c, &d); return MAX(c, d); }
- (double)meterRMS { double a, b, c, d; rbm_meterReadLR(_uid, &a, &b, &c, &d); return (a + b) / 2; }
@end

#define RBM_ON_MAIN(expr) ({ __block NSString *rr = nil; void (^blk)(void) = ^{ rr = (expr); }; if ([NSThread isMainThread]) blk(); else dispatch_sync(dispatch_get_main_queue(), blk); rr; })
@implementation RBBusModel
+ (NSArray<RBBus *> *)busses {
    NSMutableArray *a = [NSMutableArray array];
    for (NSDictionary *r in rbm_roleList(rbm_root())) [a addObject:[RBBus busForUID:r[@"uuid"]]];
    return a;
}
+ (NSArray<RBBus *> *)subBussesForRole:(NSString *)mainRoleName {
    id root = rbm_root(); NSString *m = rbm_resolve(root, mainRoleName); NSMutableArray *a = [NSMutableArray array];
    if (m && !rbm_parentOf(root, m)) for (NSDictionary *r in rbm_subList(root, m)) [a addObject:[RBBus busForUID:r[@"uuid"]]];
    return a;
}
+ (RBBus *)master { return [RBBus busForUID:kMasterUID]; }
+ (RBBus *)busForRoleName:(NSString *)name {
    id root = rbm_root(); NSString *u = rbm_resolve(root, name);
    return u ? [RBBus busForUID:u] : nil;
}
+ (NSString *)setLevelDB:(double)dB forRole:(NSString *)role {
    if (isnan(dB)) { rb_log(@"setLevelDB: NaN skipped (%@)", role); return @"ERR NaN level skipped"; }
    return RBM_ON_MAIN(rbm_mutate(role, @"Set Bus Level", @"level", ^NSString *(id st) { return rbm_setConstant(st, dB); }));
}
+ (NSString *)setLevelDB:(double)dB atSeconds:(double)t forRole:(NSString *)role {
    if (isnan(dB) || !isfinite(t)) { rb_log(@"setLevelDB:atSeconds: NaN skipped (%@)", role); return @"ERR NaN level/time skipped"; }
    return RBM_ON_MAIN(rbm_mutate(role, @"Set Bus Keyframe", @"keyframe", ^NSString *(id st) {
        return rbm_setKey(st, t, dB); }));
}
+ (NSString *)moveKeyFrom:(double)t0 to:(double)t1 toDB:(double)dB forRole:(NSString *)role {
    return RBM_ON_MAIN(rbm_mutate(role, @"Move Bus Keyframe", @"keyframe", ^NSString *(id st) { return rbm_moveKey(st, t0, t1, dB); }));
}
+ (NSString *)removeKeyAt:(double)t forRole:(NSString *)role {
    return RBM_ON_MAIN(rbm_mutate(role, @"Delete Bus Keyframe", @"keyframe", ^NSString *(id st) { return rbm_removeKey(st, t); }));
}
+ (NSString *)clearKeysForRole:(NSString *)role {
    return RBM_ON_MAIN(rbm_mutate(role, @"Clear Bus Keyframes", @"keyframe", ^NSString *(id st) { return rbm_clearKeys(st); }));
}
+ (NSString *)addEffectID:(NSString *)effectID forRole:(NSString *)role {
    return RBM_ON_MAIN(rbm_mutate(role, @"Add Bus Effect", @"effects", ^NSString *(id st) { return rbm_addEffect(st, effectID); }));
}
+ (NSString *)removeEffectAt:(NSUInteger)i forRole:(NSString *)role {
    return RBM_ON_MAIN(rbm_mutate(role, @"Remove Bus Effect", @"effects", ^NSString *(id st) { return rbm_removeEffect(st, i); }));
}
+ (NSString *)setEffectAt:(NSUInteger)i enabled:(BOOL)on forRole:(NSString *)role {
    return RBM_ON_MAIN(rbm_mutate(role, @"Toggle Bus Effect", @"effects", ^NSString *(id st) { return rbm_enableEffect(st, i, on); }));
}
+ (void)beginEdit:(NSString *)n { RBM_ON_MAIN(rbm_begin(n)); }
+ (void)endEdit { RBM_ON_MAIN(rbm_end()); }
+ (void)undo { RBM_ON_MAIN(({ [seqUndoManager() undo]; @"ok"; })); }
+ (void)redo { RBM_ON_MAIN(({ [seqUndoManager() redo]; @"ok"; })); }
@end

// ---------- bridge methods (class methods on FFAnchoredSequenceAudioSource) ----------
#ifdef ROLEBUS_TEST_ACCESSORS
static NSString *rbm_busLine(RBBus *b) {
    NSMutableString *s = [NSMutableString stringWithFormat:@"%@ exists=%d lvl0=%.2fdB keys=[", b.roleName, b.exists, [b levelDBAtSeconds:0]];
    for (NSDictionary *k in b.keyframes) [s appendFormat:@"%.3f:%.2fdB ", [k[@"seconds"] doubleValue], [k[@"dB"] doubleValue]];
    [s appendString:@"] fx=["];
    for (NSDictionary *e in b.effects) [s appendFormat:@"%@(%@,%@) ", e[@"name"], e[@"effectID"], [e[@"enabled"] boolValue] ? @"on" : @"off"];
    [s appendString:@"]"];
    return s;
}
static NSString *m_list(id s, SEL c) {
    return RBM_ON_MAIN(({ NSMutableString *o = [NSMutableString string]; for (RBBus *b in [RBBusModel busses]) { [o appendFormat:@"%@\n", rbm_busLine(b)]; for (RBBus *sb in [RBBusModel subBussesForRole:b.roleName]) [o appendFormat:@"    sub %@\n", rbm_busLine(sb)]; } o.length ? o : @"(no audio roles)"; }));
}
static NSString *m_dump(id s, SEL c) {
    return RBM_ON_MAIN(({
        id root = rbm_root(); NSMutableDictionary *ents = rbm_entries(root, NO);
        NSMutableString *o = [NSMutableString stringWithFormat:@"project '%@' key=%@\nshown clips=%lu saved entries=%lu editDepth=%d notes=%ld\n", seqNameOf(root), seqKeyOf(root),
                              (unsigned long)findBusClips(root).count, (unsigned long)ents.count, gEditDepth, gRBNoteCount];
        { RBBus *mb = [RBBusModel master]; if (mb.exists) [o appendFormat:@"%@ src=saved (master bus flag=%d)\n", rbm_busLine(mb), rbMasterOn()]; }
        for (RBBus *b in [RBBusModel busses]) { BOOL clip = NO; rbm_stack(root, b.roleUID, NO, &clip); [o appendFormat:@"%@ src=%@\n", rbm_busLine(b), clip ? @"clip" : (b.exists ? @"saved" : @"none")]; }
        for (RBBus *b in [RBBusModel busses]) for (RBBus *sb in [RBBusModel subBussesForRole:b.roleName]) [o appendFormat:@"  sub of %@: %@ src=%@\n", b.roleName, rbm_busLine(sb), sb.exists ? @"saved" : @"none"];
        o; }));
}
static NSString *m_setLevel(id s, SEL c, double dB, NSString *role) { return [RBBusModel setLevelDB:dB forRole:role]; }
static NSString *m_setLevelAt(id s, SEL c, double dB, double t, NSString *role) { return [RBBusModel setLevelDB:dB atSeconds:t forRole:role]; }
static NSString *m_move(id s, SEL c, double t0, double t1, NSString *role) { return [RBBusModel moveKeyFrom:t0 to:t1 toDB:NAN forRole:role]; }
static NSString *m_moveDB(id s, SEL c, double t0, double t1, double dB, NSString *role) { return [RBBusModel moveKeyFrom:t0 to:t1 toDB:dB forRole:role]; }
static NSString *m_rmKey(id s, SEL c, double t, NSString *role) { return [RBBusModel removeKeyAt:t forRole:role]; }
static NSString *m_clear(id s, SEL c, NSString *role) { return [RBBusModel clearKeysForRole:role]; }
static NSString *m_addFx(id s, SEL c, NSString *fxid, NSString *role) { return [RBBusModel addEffectID:fxid forRole:role]; }
static NSString *m_rmFx(id s, SEL c, int i, NSString *role) { return [RBBusModel removeEffectAt:(NSUInteger)i forRole:role]; }
static NSString *m_setFx(id s, SEL c, int i, BOOL on, NSString *role) { return [RBBusModel setEffectAt:(NSUInteger)i enabled:on forRole:role]; }
static NSString *m_begin(id s, SEL c, NSString *n) { return RBM_ON_MAIN(rbm_begin(n)); }
static NSString *m_end(id s, SEL c) { return RBM_ON_MAIN(rbm_end()); }
static NSString *m_undo(id s, SEL c) {
    return RBM_ON_MAIN(({ NSUndoManager *um = seqUndoManager(); NSString *t = um.undoMenuItemTitle; [um undo]; [NSString stringWithFormat:@"undo '%@' done; next undo '%@' redo '%@'", t, um.undoMenuItemTitle, um.redoMenuItemTitle]; }));
}
static NSString *m_redo(id s, SEL c) {
    return RBM_ON_MAIN(({ NSUndoManager *um = seqUndoManager(); NSString *t = um.redoMenuItemTitle; [um redo]; [NSString stringWithFormat:@"redo '%@' done; next undo '%@' redo '%@'", t, um.undoMenuItemTitle, um.redoMenuItemTitle]; }));
}
static NSString *m_noteCount(id s, SEL c) { return [NSString stringWithFormat:@"%ld %@", gRBNoteCount, gRBNoteLog ?: @[]]; }
static NSString *m_noteReset(id s, SEL c) { gRBNoteCount = 0; [gRBNoteLog removeAllObjects]; return @"reset"; }
static NSString *m_undoState(id s, SEL c) {
    return RBM_ON_MAIN(({ NSUndoManager *um = seqUndoManager(); [NSString stringWithFormat:@"canUndo=%d '%@' canRedo=%d '%@' levels=%lu", um.canUndo, um.undoMenuItemTitle, um.canRedo, um.redoMenuItemTitle, (unsigned long)um.levelsOfUndo]; }));
}
// test helper: forget a role's saved stack (memory + file) so the lazy-create path can be exercised
static NSString *m_forget(id s, SEL c, NSString *role) {
    return RBM_ON_MAIN(({
        id root = rbm_root(); NSString *u = rbm_resolve(root, role); NSMutableDictionary *ents = rbm_entries(root, NO);
        NSString *r = @"nothing to forget";
        if (u && ents[u]) {
            id was = ents[u]; [ents removeObjectForKey:u];
            if ([rbm_saveNow() isEqual:@"saved"]) r = @"forgot (saved entry removed)";
            else { ents[u] = was; r = @"ERR not saved"; }
        }
        r; }));
}
static NSString *m_meter(id s, SEL c) {
    NSMutableString *o = [NSMutableString string];
    { RBBus *b = [RBBusModel master]; [o appendFormat:@"%@ rmsL=%.4f rmsR=%.4f pkL=%.4f pkR=%.4f; ", b.roleName, b.meterRMSL, b.meterRMSR, b.meterPeakL, b.meterPeakR]; }
    for (RBBus *b in [RBBusModel busses]) { [o appendFormat:@"%@ rmsL=%.4f rmsR=%.4f pkL=%.4f pkR=%.4f; ", b.roleName, b.meterRMSL, b.meterRMSR, b.meterPeakL, b.meterPeakR];
        for (RBBus *sb in [RBBusModel subBussesForRole:b.roleName]) [o appendFormat:@"%@ rmsL=%.4f rmsR=%.4f pkL=%.4f pkR=%.4f; ", sb.roleName, sb.meterRMSL, sb.meterRMSR, sb.meterPeakL, sb.meterPeakR]; }
    return o;
}
static NSString *m_clearUndo(id s, SEL c) {      // drop only OUR undo actions (target NSBlockOperation class), keep FCP's
    return RBM_ON_MAIN(({ NSUndoManager *um = seqUndoManager(); [um removeAllActionsWithTarget:[NSBlockOperation class]]; [NSString stringWithFormat:@"canUndo=%d '%@'", um.canUndo, um.undoMenuItemTitle]; }));
}
static NSString *m_save(id s, SEL c) { return RBM_ON_MAIN(rbm_saveNow()); }
static NSString *m_probe(id s, SEL c, NSString *what) {
    return RBM_ON_MAIN(({
        id root = rbm_root(); NSString *o = @"?";
        if ([what isEqual:@"newstack"]) {
            NSString *how = nil; id st = rbm_newEmptyStack(root, &how);
            o = [NSString stringWithFormat:@"%@ %@ fx=%lu ch=%@ lvl=%.3f keys=%@ archive=%lu", how, [st class], (unsigned long)[msg0(st, "effects") count], [rbm_levelCh(st) class], rbm_levelAt(st, 0), rbm_keysStr(st), (unsigned long)archive(st).length];
        } else if ([what isEqual:@"selectors"]) {
            id ch = rbm_levelCh(rbm_stack(root, [rbm_roleList(root)[0][@"uuid"] description], NO, NULL));
            NSMutableString *m = [NSMutableString stringWithFormat:@"%@: ", [ch class]];
            for (NSString *sn in @[@"moveKeyframeAtTime:toTime:", @"removeKeyframeAtTime:", @"hasKeyframeAtTime:", @"reset", @"resetToDefault", @"setInitialCurveDoubleValue:", @"initialCurveDoubleValue"])
                [m appendFormat:@"%@=%d ", sn, [ch respondsToSelector:NSSelectorFromString(sn)]];
            o = m;
        }
        o; }));
}
static NSString *m_chinfo(id s, SEL c, NSString *role) {      // v470 read-only: raw level channel facts of a bus / mix clip stack
    return RBM_ON_MAIN(({ id root = rbm_root(); NSString *u = root ? rbm_resolve(root, role) : nil; BOOL isClip = NO; id st = u ? rbm_stack(root, u, NO, &isClip) : nil; id ch = st ? rbm_levelCh(st) : nil; NSString *o;
        if (!ch) o = @"no channel"; else {
            double mn = [ch respondsToSelector:SEL_("minCurveDoubleValue")] ? ((double(*)(id,SEL))objc_msgSend)(ch, SEL_("minCurveDoubleValue")) : -1, mx = [ch respondsToSelector:SEL_("maxCurveDoubleValue")] ? ((double(*)(id,SEL))objc_msgSend)(ch, SEL_("maxCurveDoubleValue")) : -1;
            double iv = [ch respondsToSelector:SEL_("initialCurveDoubleValue")] ? ((double(*)(id,SEL))objc_msgSend)(ch, SEL_("initialCurveDoubleValue")) : -1;
            o = [NSString stringWithFormat:@"%@ isClip=%d ch=%@ min=%f max=%f init=%f raw0=%f raw5=%f keys=%ld bad=%d", role, isClip, [ch class], mn, mx, iv, ((double(*)(id,SEL,CMTime))objc_msgSend)(ch, SEL_("curveDoubleValueAtTime:"), rbm_t(0)), ((double(*)(id,SEL,CMTime))objc_msgSend)(ch, SEL_("curveDoubleValueAtTime:"), rbm_t(5)), rbm_keyCount(st), rb_stackBad(st)]; }
        o; }));
}
static NSString *m_nanTest(id s, SEL c, NSString *role) {      // v470: NaN guards. Entry points get NaN/Inf (must skip or clamp), then a DETACHED copy of the stack gets NaN written and is sanitized
    return RBM_ON_MAIN(({ id root = rbm_root(); NSString *u = root ? rbm_resolve(root, role) : nil; id st = u ? rbm_stack(root, u, NO, NULL) : nil; NSMutableString *o = [NSMutableString string];
        if (!st) [o appendString:@"no stack"]; else {
            double before = rbm_levelAt(st, 0);
            [o appendFormat:@"entry NaN: %@ | ", [RBBusModel setLevelDB:NAN forRole:role]];
            [o appendFormat:@"entry NaN at t: %@ | ", [RBBusModel setLevelDB:NAN atSeconds:1 forRole:role]];
            [o appendFormat:@"fader NaN: %@ | ", [RBBusModel faderSetDB:NAN currentDB:0 forRole:role]];
            [o appendFormat:@"pan NaN: %@ | ", [RBBusModel setPan:NAN forRole:role]];
            [o appendFormat:@"level unchanged=%d | ", fabs(rbm_levelAt(st, 0) - before) < 1e-9];
            id cp = [st copy]; id ch = cp ? rbm_levelCh(cp) : nil;
            if (ch) { ((void(*)(id,SEL,double))objc_msgSend)(ch, SEL_("setInitialCurveDoubleValue:"), NAN);
                [o appendFormat:@"detached copy: bad=%d raw=%f -> ", rb_stackBad(cp), ((double(*)(id,SEL,CMTime))objc_msgSend)(ch, SEL_("curveDoubleValueAtTime:"), rbm_t(0))];
                BOOL fx = rb_sanitizeStack(cp, @"detached test copy"); [o appendFormat:@"sanitized=%d bad=%d lvl=%.3fdB", fx, rb_stackBad(cp), rbm_dB(rbm_levelAt(cp, 0))]; }
            else [o appendString:@"no copy"]; }
        o; }));
}
static NSString *m_deferOff(id s, SEL c, BOOL off) { gRBDeferOff = off; return [NSString stringWithFormat:@"deferOff=%d pending=%lu", gRBDeferOff, (unsigned long)gRBDeferDirty.count]; }
static void rbm_install(Class meta) {
#define M(sel, fn, enc) class_replaceMethod(meta, SEL_(sel), (IMP)fn, enc)
    M("rb_m_chinfo:", m_chinfo, "@@:@");
    M("rb_m_nanTest:", m_nanTest, "@@:@");
    M("rb_m_list", m_list, "@@:");
    M("rb_m_dump", m_dump, "@@:");
    M("rb_m_deferOff:", m_deferOff, "@@:B");
    M("rb_m_setLevel:role:", m_setLevel, "@@:d@");
    M("rb_m_setLevel:atSeconds:role:", m_setLevelAt, "@@:dd@");
    M("rb_m_moveKeyFrom:to:role:", m_move, "@@:dd@");
    M("rb_m_moveKeyFrom:to:toDB:role:", m_moveDB, "@@:ddd@");
    M("rb_m_removeKeyAt:role:", m_rmKey, "@@:d@");
    M("rb_m_clearKeys:", m_clear, "@@:@");
    M("rb_m_addEffect:role:", m_addFx, "@@:@@");
    M("rb_m_removeEffectAt:role:", m_rmFx, "@@:i@");
    M("rb_m_setEffectAt:enabled:role:", m_setFx, "@@:iB@");
    M("rb_m_begin:", m_begin, "@@:@");
    M("rb_m_end", m_end, "@@:");
    M("rb_m_undo", m_undo, "@@:");
    M("rb_m_redo", m_redo, "@@:");
    M("rb_m_notifyCount", m_noteCount, "@@:");
    M("rb_m_resetNotifyCount", m_noteReset, "@@:");
    M("rb_m_undoState", m_undoState, "@@:");
    M("rb_m_forget:", m_forget, "@@:@");
    M("rb_m_save", m_save, "@@:");
    M("rb_m_clearUndo", m_clearUndo, "@@:");
    M("rb_m_meter", m_meter, "@@:");
    M("rb_m_probe:", m_probe, "@@:@");
#undef M
}
#else
static void rbm_install(Class meta) { (void)meta; }
#endif /* ROLEBUS_TEST_ACCESSORS */
