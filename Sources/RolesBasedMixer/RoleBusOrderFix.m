#include <dlfcn.h>
// RoleBusOrderFix (v386): the lane ORDER of mix clips must HOLD, not only at creation.
//  - subrole mix: above every clip of its own subrole (its group = that subrole);
//  - role mix: above everything of its main role (clips and subrole mixes) while the subrole lanes are COLLAPSED (expanded: the role mix has its own child lane, nothing to compare).
// Resolve lane conflicts with the original mix excluded from the sort.
// Never detach, re-anchor or reassign a live bus to change its lane.
static BOOL rbst_moveUp(id clip);
static long rbl_topSubMixLane(id root, NSString *mu) { long t = LONG_MIN; for (NSDictionary *d in rbg_allAnchored(root)) { id m = d[@"item"]; if (isSubMixClip(m) && [mainUUIDOfClip(m) isEqual:mu]) { long l = rbg_lane(m); if (l > t) t = l; } } return t; }
static int gOFFixes; static NSString *gOFFixKey; static BOOL gOFBusy; static NSString *gOFSig; static int gOFSigTries; static double gOFNextRetryAt;
// v487: a sub mix that is hidden from the view (Dialogue lanes collapsed, or hidden by its Roles-row tile) takes no part in the order rules: nothing visible can be wrong, and a replant would be churn that makes FCP rebuild the layers
static BOOL rbl_hiddenSub(id x) { if (!isSubMixClip(x)) return NO; NSString *k = busKeyOfClip(x), *mu = mainUUIDOfClip(x); return (k && rbui_subHidden(k)) || (mu && !rbsm_expanded(mu)); }
// 2026-12-17: lane numbers only conflict where clips OVERLAP IN TIME. A clip that never overlaps the mix (e.g. a whoosh hanging before the
// project start, -4.9..-2.4 s, while the mixes run 0..end) can legally share or sit above the mix lane: FCP has no reason to move it, so a
// replant never "fixes" it and the old check looped (replant every 4 s + Hide+Show after each edit, which closed the open effect windows).
static BOOL rbl_overlaps(id a, id b) { @try { CMTimeRange ra = ((CMTimeRange(*)(id,SEL))objc_msgSend)(a, SEL_("clippedRangeInGlobalSpace")), rb = ((CMTimeRange(*)(id,SEL))objc_msgSend)(b, SEL_("clippedRangeInGlobalSpace"));
    if (!CMTIME_IS_NUMERIC(ra.start) || !CMTIME_IS_NUMERIC(rb.start) || !CMTIME_IS_NUMERIC(ra.duration) || !CMTIME_IS_NUMERIC(rb.duration)) return YES;
    double a0 = CMTimeGetSeconds(ra.start), a1 = a0 + CMTimeGetSeconds(ra.duration), b0 = CMTimeGetSeconds(rb.start), b1 = b0 + CMTimeGetSeconds(rb.duration);
    return a0 < b1 - 0.001 && b0 < a1 - 0.001; } @catch (id e) { return YES; } }
static BOOL rbl_firstOverlappingSubMix(NSArray *all, id x, NSString *mu) { for (NSDictionary *d in all) { id m = d[@"item"]; if (isSubMixClip(m) && !rbl_hiddenSub(m) && [mainUUIDOfClip(m) isEqual:mu] && rbl_overlaps(x, m)) return YES; } return NO; }
static NSArray *rbl_violations(id root) {
    NSMutableArray *out = [NSMutableArray array]; BOOL org = rbl2_organized();      // v478/v480: with Audio Lanes hidden FCP reports global lane numbers, not per-role ranks: only the role-mix-above-sub-mixes rule is judged then (never a Hide+Show). Old note: with Audio Lanes hidden FCP reports global lane numbers, not per-role ranks: the order rules cannot be judged (and must never trigger a Hide+Show)
    NSArray *all = rbg_allAnchored(root);
    for (NSDictionary *d in all) {
        id m = d[@"item"]; if (!isBusClip(m) || isMasterClip(m)) continue;
        BOOL isSub = isSubMixClip(m); NSString *key = isSub ? busKeyOfClip(m) : mainUUIDOfClip(m); if (!key) continue; if (isSub ? rbl_hiddenSub(m) : rbui_subHidden(key)) continue;
        NSString *main = isSub ? mainUUIDOfClip(m) : key;
        BOOL subRuleOnly = !isSub && main && (!org || rbsm_expanded(main));      // v480: role mix in an expanded / unorganized layout: clips are not comparable, but it must still be ABOVE every subrole mix of its role (raw lane numbers), in every lane mode
        // 2026-11-22: expanded = each subrole is its own lane group; its mix belongs on that group's top lane (-1). Needed when the subrole's audio is a COMPONENT of a storyline clip (interview lavs):
        // those are not anchored items, so the clip loop below never sees them (a long test project: mixes restored at launch at -2 drew under the lav audio). Judged without the organized flag: a long test project reports organizedMode NO while its role lanes are shown
        if (isSub && main && rbsm_expanded(main) && rbg_lane(m) < -1) { [out addObject:@{ @"clip": m, @"key": key, @"isSub": @YES, @"top": @(-1), @"role": rbFirstRole(m) ?: [NSNull null], @"soft": @NO }]; continue; }
        if (isSub && !org) continue;
        long lm = rbg_lane(m), top = LONG_MIN; BOOL bad = NO;
        for (NSDictionary *e in all) { id x = e[@"item"]; if (x == m) continue; BOOL xmix = isBusClip(x);
            if (xmix && (isSub || isMasterClip(x))) continue;      // sub mix vs sub mix / master: not related
            if (xmix && rbl_hiddenSub(x)) continue;
            if (subRuleOnly && !xmix) continue;
            BOOL same = NO;
            if (isSub) { for (id rr in [msg0(x, "roles") copy]) if ([uidOfRole(rr) isEqual:key]) same = YES; }
            else same = [mainUUIDOfClip(x) isEqual:key];
            if (!same) continue; long lx = rbg_lane(x); if (lx >= 0) continue; if (!rbl_overlaps(x, m)) continue;
            if (lx > top) top = lx; if (subRuleOnly ? lx > lm : lx >= lm) bad = YES; }
        // 2026-11-22: expanded = each subrole is its own lane group; its mix belongs on that group's top lane (-1). Needed when the subrole's audio is a COMPONENT of a storyline clip (interview lavs): those are not anchored items, so the loop above never sees them (a long test project: mixes restored at launch at -2 drew under the lav audio)
        if (bad && top != LONG_MIN) [out addObject:@{ @"clip": m, @"key": key, @"isSub": @(isSub), @"top": @(top), @"role": rbFirstRole(m) ?: [NSNull null], @"soft": @(subRuleOnly) }];
    }
    // v403: clips of a Dialogue subrole WITHOUT a mix sit directly under the role mix, ABOVE every subrole mix group: such a clip at or below a subrole mix of its main role is a violation (repair: Move Up)
    if (org) { NSMutableDictionary *mixLanes = [NSMutableDictionary dictionary], *mixedSubs = [NSMutableDictionary dictionary];
      for (NSDictionary *d in all) { id m = d[@"item"]; if (!isSubMixClip(m) || rbl_hiddenSub(m)) continue; NSString *mu = mainUUIDOfClip(m), *k = busKeyOfClip(m); if (!mu || !k) continue; long l = rbg_lane(m); NSNumber *cur = mixLanes[mu]; if (!cur || l > [cur longValue]) mixLanes[mu] = @(l); NSMutableSet *ss = mixedSubs[mu]; if (!ss) mixedSubs[mu] = ss = [NSMutableSet set]; [ss addObject:k]; }
      for (NSDictionary *d in all) { id x = d[@"item"]; if (isBusClip(x)) continue; NSString *mu = mainUUIDOfClip(x); if (!mu || !mixLanes[mu] || rbsm_expanded(mu)) continue; long lx = rbg_lane(x); if (lx >= 0) continue;      // v406: expanded = each subrole its own lane group, raw lane numbers of different groups tie and are not comparable (Move Up cannot change them: endless repair loop with Dialogue-3/-4 clips)
       
        BOOL mixed = NO; for (id rr in [msg0(x, "roles") copy]) if ([mixedSubs[mu] containsObject:uidOfRole(rr)]) mixed = YES; if (mixed) continue;
        if (lx <= [mixLanes[mu] longValue] && rbl_firstOverlappingSubMix(all, x, mu)) [out addObject:@{ @"mv": x, @"mixLane": mixLanes[mu] }]; } }
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { if (a[@"mv"] || b[@"mv"]) return (a[@"mv"] ? 1 : 0) == (b[@"mv"] ? 1 : 0) ? NSOrderedSame : (a[@"mv"] ? NSOrderedDescending : NSOrderedAscending); return [a[@"isSub"] boolValue] == [b[@"isSub"] boolValue] ? NSOrderedSame : ([a[@"isSub"] boolValue] ? NSOrderedAscending : NSOrderedDescending); }];      // subrole mixes first, role mixes last
    return out;
}
static BOOL gRBLBatch;
static NSString *rbl_pBatch(id s, SEL c, BOOL on) { gRBLBatch = on; return on ? @"batch on" : @"batch off"; }
static NSDictionary *rbl_mixState(id root) {
    NSDictionary *live = rb_liveByKey(scanBusClips(root));
    if (!live.count) return nil;
    NSMutableDictionary *state = [NSMutableDictionary dictionary];
    for (NSString *uid in live) {
        id clip = live[uid];
        NSString *role = uidOfRole(rbFirstRole(clip));
        NSNumber *on = rb_playback(clip);
        NSDictionary *stack = rbm_stackState(msg0(clip, "localAudioEffects"));
        if (!on || !role || !stack || !rbMediaIsSilence(clip)) return nil;
        state[uid] = @[clip, [role copy], on, stack];
    }
    return state;
}
static BOOL rbl_stateMatches(id root, NSString *key, NSDictionary *before) {
    if (root != rbm_root() || ![key isEqual:seqKeyOf(root)]) return NO;
    NSDictionary *after = rbl_mixState(root);
    if (![before isEqual:after]) return NO;
    for (NSString *uid in before) if (before[uid][0] != after[uid][0]) return NO;
    return YES;
}
static BOOL rbl_resolve(id seq, id container, NSArray *clips) {
    NSError *error = nil;
    return ((BOOL(*)(id,SEL,id,id,NSError **))objc_msgSend)(seq,
        SEL_("actionResolveLaneConflictsInContainer:excludedItems:error:"), container, clips, &error) && !error;
}
static NSUInteger rbl_moveInPlace(id root, NSArray *moves) {
    if (!moves.count || !root || root != rbm_root() || gOFBusy || gNoReplant ||
        rb_restorePending(root) || rb_idleHere()) return 0;
    id seq = activeSequence();
    NSUndoManager *um = seqUndoManager();
    NSString *key = seqKeyOf(root);
    if (!um || um.isUndoing || um.isRedoing || !key || ![seq respondsToSelector:
        SEL_("actionResolveLaneConflictsInContainer:excludedItems:error:")]) return 0;
    NSDictionary *before = rbl_mixState(root);
    if (!before) return 0;
    BOOL was = gOwnEdit, dis = um.isUndoRegistrationEnabled, begun = NO, complete = NO;
    NSString *title = @"Order Role Mixes";
    NSMutableArray *batch = [NSMutableArray array];
    gOwnEdit = YES; gOFBusy = YES;
    if (dis) [um disableUndoRegistration];
    @try {
        begun = rb_beginAction(seq, title);
        if (!begun || !rbl_stateMatches(root, key, before)) return 0;
        for (NSDictionary *move in moves) {
            if (root != rbm_root() || activeSequence() != seq) return 0;
            id x = move[@"mv"];
            if (x) {
                NSString *mu = mainUUIDOfClip(x);
                if (!mu || msg0(x, "sequence") != seq || isBusClip(x)) return 0;
                for (int i = 0; i < 8 && rbg_lane(x) <= rbl_topSubMixLane(root, mu); i++)
                    if (root != rbm_root() || !rbst_moveUp(x)) return 0;
                if (rbg_lane(x) <= rbl_topSubMixLane(root, mu)) return 0;
                continue;
            }
            id clip = move[@"clip"];
            NSString *uid = move[@"key"];
            long lane = [move[@"top"] longValue];
            if (!uid || before[uid][0] != clip || lane >= 0 || ![clip respondsToSelector:SEL_("setAnchoredLane:")] ||
                ![before[uid][1] isEqual:uidOfRole(move[@"role"])] || !rb_removable(clip, seq)) return 0;
            id parent = nil;
            for (NSDictionary *record in scanBusClips(root)) if (record[@"clip"] == clip) parent = record[@"parent"];
            if (!parent) return 0;
            ((void(*)(id,SEL,long))objc_msgSend)(clip, SEL_("setAnchoredLane:"), lane);
            // actualAnchoredLane may settle only after conflict resolution.
            // Verify the owner now, then the resulting lane before saving.
            if (root != rbm_root() || activeSequence() != seq || ![uid isEqual:busKeyOfClip(clip)] ||
                ![before[uid][1] isEqual:uidOfRole(rbFirstRole(clip))]) return 0;
            // Sort the whole timeline. A mix hangs off the first spine item,
            // and sorting only that item leaves clips on other items tied.
            if (gRBLBatch) [batch addObject:clip];
            else if (!rbl_resolve(seq, root, @[clip])) return 0;
        }
        if (batch.count && !rbl_resolve(seq, root, batch)) return 0;
        complete = rbl_stateMatches(root, key, before);
        for (NSDictionary *move in moves)
            if (move[@"clip"] && rbg_lane(move[@"clip"]) != [move[@"top"] longValue]) complete = NO;
    } @catch (id e) { complete = NO; rb_log(@"order: lane change refused %@", e); }
    @finally {
        if (begun) @try {
            NSError *error = nil;
            BOOL saved = ((BOOL(*)(id,SEL,id,BOOL,NSError **))objc_msgSend)(seq,
                SEL_("actionEnd:save:error:"), title, complete, &error);
            complete = complete && saved && !error;
        } @catch (id e) { complete = NO; rb_log(@"order: end failed %@", e); }
        gOwnEdit = was; gOFBusy = NO;
        if (dis) [um enableUndoRegistration];
    }
    if (!complete || !rbl_stateMatches(root, key, before)) return 0;
    for (NSDictionary *move in moves)
        if (move[@"clip"] && rbg_lane(move[@"clip"]) != [move[@"top"] longValue]) return 0;
    return moves.count;
}
static NSUInteger rbl_repair(id root) {
    if (!root || root != rbm_root() || gOFBusy) return 0;
    NSUInteger n = rbl_moveInPlace(root, rbl_violations(root));
    if (!n || rbl_violations(root).count) return 0;
    gOFFixes += (int)n;
    return n;
}
// poll (1 s): look every few seconds, and at once when the expand state, the project or the number of items changed
static NSString *gOFLastSig; static int gOFTick;
// v480: arranged state of every audio lane and its children (the Dialogue row's arrange button changes it without any edit)
// 2026-11-22 (Brian: Channel EQ on a subrole mix showed a warning triangle and a greyed edit button after Role Bus off/on): FCP hands an audio-unit effect its live
// audio unit (inspector controls, editor window) only once the effect is ACTIVATED (FFAudioUnitEffect _isEffectActivatedForMasterUnit, set by
// _requestMasterUnitForEffectActivation:YES). A mix clip restored from the plugin's saved copy can come back not activated. The poll activates every
// audio-unit effect on a mix clip that is not, with FCP's own activation call.
static BOOL rbl_isActivated(id e) { Ivar iv = class_getInstanceVariable([e class], "_isEffectActivatedForMasterUnit"); if (!iv) return YES; return *(BOOL *)((char *)(__bridge void *)e + ivar_getOffset(iv)); }
static int gAUActivated;
static void rbl_activateMixAUs(id root) { if (!root) return; static SEL sAct; if (!sAct) sAct = SEL_("_requestMasterUnitForEffectActivation:usingCompletionBlock:");
    @try { for (NSDictionary *cd in findBusClips(root)) { id clip = cd[@"clip"]; for (id e in [msg0(msg0(clip, "localAudioEffects"), "effects") copy]) {
        if (![e respondsToSelector:sAct] || rbl_isActivated(e)) continue; NSString *nm = str(msg0(e, "displayName")) ?: @"?"; NSString *cn = str(msg0(clip, "displayName")) ?: @"?";
        ((void(*)(id,SEL,BOOL,id))objc_msgSend)(e, sAct, YES, ^(id unit) { rb_log(@"au: activated %@ on %@ -> unit %@", nm, cn, unit ? @"ok" : @"NIL"); }); gAUActivated++; } } } @catch (id x) { rb_log(@"au: activation exception %@", x); } }
static NSString *rbl_laneSig(void) { NSMutableString *o = [NSMutableString string]; @try { id mgr = rbl2_laneMgr(), f = rbo_audioFolder(); if (!mgr || !f) return @"";
    for (id L in rbo_childLanes(f)) { [o appendFormat:@"%d%d", ((BOOL(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("arrangedStateForOrganizedLane:"), L), ((BOOL(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("showsComponentsForOrganizedLane:"), L)]; id kids = ((id(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("childLanesForOrganizedLane:"), L);
        if ([kids isKindOfClass:[NSArray class]]) for (id k in kids) [o appendFormat:@"%d", ((BOOL(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("arrangedStateForOrganizedLane:"), k)]; [o appendString:@"/"]; } } @catch (id e) {} return o; }
static void rbov_installC(void); static void gg_install(void);      // RoleBusOverlay.m
static void rbl_poll(void) {
    rbov_installC(); gg_install();
    if (!gEnabled || gOFBusy || gEnforcing) return; id root = rbm_root(); if (!root) return; NSArray *mixes = findBusClips(root); if (!mixes.count) return;
    { static int tick; if ((++tick % 2) == 0 && [[NSUserDefaults standardUserDefaults] boolForKey:@"RBActivateAUs"]) rbl_activateMixAUs(root); }      // 2026-11-23: OFF by default -- called on the main thread it DEADLOCKED FCP (semaphore wait in FFSharedAudioUnitPoolEntry reserve while waveform renders held the unit)      // every 2 s: audio-unit effects on mix clips must be activated (see rbl_activateMixAUs)
    NSString *exp = [[[rbsm_expandedMains() allObjects] sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@","];
    rbui_applyFilter(@"poll");      // v487: ONE reload, only when the filter signature (expanded roles, mix count, UI state) changed
    NSString *sig = [NSString stringWithFormat:@"%@|%@|%lu|%@|%d", seqKeyOf(root), exp, (unsigned long)rbg_allAnchored(root).count, rbl_laneSig(), (int)rbl2_organized()]; { NSMutableString *ml = [NSMutableString string]; for (NSDictionary *c in mixes) [ml appendFormat:@"%ld,", rbg_lane(c[@"clip"])]; sig = [sig stringByAppendingString:ml]; }      // v482: the mixes' own lane numbers are part of the signature (a repair-worthy change made without any edit notification is seen at once)
    BOOL changed = ![sig isEqual:gOFLastSig]; gOFLastSig = sig; if (!changed && (++gOFTick % 3)) return;
    static long cleanGen = -1; static double cleanAt; double nowt = CACurrentMediaTime();
    if (!gPerfOff && !changed && cleanGen == gRBGen && nowt - cleanAt < 20.0) return;      // v458: nothing was edited since the last clean verdict: no full scan (an edit bumps gRBGen)
    NSString *sk = seqKeyOf(root);
    if (sk && ![sk isEqual:gOFFixKey]) { gOFFixKey = sk; gOFFixes = 0; gOFSig = nil; gOFSigTries = 0; gOFNextRetryAt = 0; }
    if (gOFFixes > 300) return;
    NSArray *viols = rbl_violations(root);
    if (!viols.count) { gOFFixes = 0; gOFSig = nil; gOFSigTries = 0; gOFNextRetryAt = 0; cleanGen = gRBGen; cleanAt = nowt; return; }
    NSString *vs = [NSString stringWithFormat:@"%@|%lu", sig, (unsigned long)viols.count];
    if ([vs isEqual:gOFSig]) {
        if (nowt < gOFNextRetryAt) return;
        gOFSigTries++;
        gOFNextRetryAt = nowt + MIN(60.0, 4.0 * (1 << MIN(gOFSigTries, 4)));
    } else {
        gOFSig = vs; gOFSigTries = 0; gOFNextRetryAt = 0;
    }
    { static NSString *pend; NSString *pv = vs; if (![pv isEqual:pend]) { pend = pv; return; }      /* v487: a violation must survive one more poll second (FCP renumbers lanes a moment after its own expand/collapse): no replant for a transient state */ pend = nil; }
    rb_log(@"order: violation, repairing"); rbl_repair(root);
}
static NSString *rbl_probe(id s, SEL c, NSString *pid) { return RBM_ON_MAIN(({ NSString *r; id root = rbm_root(); if (![str(msg0(activeSequence(), "mediaIdentifier")) isEqual:pid]) r = @"REFUSED: wrong project"; else { NSMutableString *o = [NSMutableString string]; for (NSDictionary *d in rbl_violations(root)) [o appendFormat:@"%@(top %@) ", str(msg0(d[@"clip"], "displayName")), d[@"top"]]; r = o.length ? o : @"order ok"; } r; })); }
static NSString *rbl_fix(id s, SEL c, NSString *pid) { return RBM_ON_MAIN(({ NSString *r; if (![str(msg0(activeSequence(), "mediaIdentifier")) isEqual:pid]) r = @"REFUSED: wrong project"; else r = [NSString stringWithFormat:@"repaired %lu", (unsigned long)rbl_repair(rbm_root())]; r; })); }
// v481 test probe: put the role mix of a main role at an explicit lane (breaks the order on purpose so the checker/repair can be exercised)
static NSString *rbl_break(id s, SEL c, NSString *pid, NSString *clipName, int lane) { return RBM_ON_MAIN(({ NSString *r; id root = rbm_root(), seq = activeSequence();
    if (![str(msg0(seq, "mediaIdentifier")) isEqual:pid]) r = @"REFUSED: wrong project"; else { id clip = nil; for (NSDictionary *d in findBusClips(root)) if ([str(msg0(d[@"clip"], "displayName")) isEqual:clipName]) clip = d[@"clip"];
        if (!clip || !busKeyOfClip(clip) || !rbFirstRole(clip)) r = @"mix not found";
        else {
            NSUInteger n = rbl_moveInPlace(root, @[@{@"clip":clip, @"key":busKeyOfClip(clip), @"role":rbFirstRole(clip), @"top":@(lane)}]);
            r = n ? [NSString stringWithFormat:@"lane now %ld", rbg_lane(clip)] : @"lane change refused";
        } }
    r; })); }
// v503 (Brian 2026-11-21: after expanding/collapsing a role's subroles, e.g. Effects, a clip of the role sat ABOVE its mix for ~1-3 s until the poll repaired it).
// Measured with the real row button: ~0.3 s after the collapse FCP runs its own lane-conflict pass (operationResolveLaneConflictsAfterUIChangeInContainer:excludedItems:error:)
// and resolves the mix/clip tie by pushing the MIX down. While mixes are shown, the mix clips in that container are added to excludedItems, so FCP keeps them in place and
// moves the other clips instead. With no mix clips (mixes off) or the plugin off the call is passed through unchanged.
static BOOL (*gRBLOrigUIRes)(id, SEL, id, id, NSError **);
static BOOL rbl_hookUIRes(id self, SEL c, id container, id excluded, NSError **err) {
    id ex = excluded;
    @try {
        if (gEnabled && container) { NSMutableArray *mix = [NSMutableArray array];
            for (NSDictionary *d in findBusClips(container)) if (d[@"clip"]) [mix addObject:d[@"clip"]];      // mixes hang off a storyline item, not the container itself
            if (mix.count) { NSMutableArray *all = [NSMutableArray array];
                if ([excluded isKindOfClass:[NSArray class]]) [all addObjectsFromArray:excluded]; else if ([excluded isKindOfClass:[NSSet class]]) [all addObjectsFromArray:[excluded allObjects]];
                for (id m in mix) if (![all containsObject:m]) [all addObject:m];
                ex = [excluded isKindOfClass:[NSSet class]] ? [NSSet setWithArray:all] : all;
                static int n; if (n++ < 40) rb_log(@"order: FCP lane-conflict pass after UI change -> %lu mix clip(s) kept in place (excluded was %@)", (unsigned long)mix.count, NSStringFromClass([excluded class]) ?: @"nil"); } }
    } @catch (id e) { ex = excluded; }
    return gRBLOrigUIRes(self, c, container, ex, err);
}
static void rbl_installUIRes(void) { static BOOL done; if (done) return; Class q = objc_getClass("FFAnchoredSequence"); Method m = q ? class_getInstanceMethod(q, SEL_("operationResolveLaneConflictsAfterUIChangeInContainer:excludedItems:error:")) : NULL; if (!m) return; done = YES;
    rb_log(@"order: UI lane-conflict hook types %s", method_getTypeEncoding(m)); gRBLOrigUIRes = (BOOL(*)(id,SEL,id,id,NSError **))method_getImplementation(m); SpliceKit_setImplementation(q, m, (IMP)rbl_hookUIRes); }
// v504 diagnostic: who changes a mix clip's lane outside our own edits (call stack logged, max 12)
static void (*gRBLOrigSetLane)(id, SEL, long);
static void rbl_hookSetLane(id self, SEL c, long lane) {
    long before = 0; BOOL mixc = NO; @try { if (gEnabled && !gOwnEdit && isBusClip(self)) { mixc = YES; before = rbg_lane(self); } } @catch (id e) {}
    gRBLOrigSetLane(self, c, lane);
    if (mixc && before != lane) { static int n; if (n++ < 12) { NSArray *st = [NSThread callStackSymbols]; NSMutableString *o = [NSMutableString string]; for (NSUInteger i = 1; i < MIN(st.count, (NSUInteger)18); i++) { NSString *l = st[i]; NSRange r = [l rangeOfString:@"0x"]; [o appendFormat:@"\n    %@", r.location != NSNotFound ? [l substringFromIndex:MIN(l.length, r.location + 19)] : l]; }
        rb_log(@"lanewatch: %@ %ld -> %ld%@", str(msg0(self, "displayName")), before, lane, o); } }
}
static void rbl_installSetLane(void) { static BOOL done; if (done) return; Class q = objc_getClass("FFAnchoredObject"); Method m = q ? class_getInstanceMethod(q, SEL_("setAnchoredLane:")) : NULL; if (!m) return; done = YES;
    rb_log(@"lanewatch types %s", method_getTypeEncoding(m)); gRBLOrigSetLane = (void(*)(id,SEL,long))method_getImplementation(m); SpliceKit_setImplementation(q, m, (IMP)rbl_hookSetLane); }
static NSString *rbl_dbg(id s, SEL c) { return RBM_ON_MAIN(({ id root = rbm_root(); NSMutableString *o = [NSMutableString stringWithFormat:@"org=%d\n", rbl2_organized()];
    for (NSDictionary *d in rbg_allAnchored(root)) { id m = d[@"item"]; if (!isSubMixClip(m)) continue; NSString *k = busKeyOfClip(m), *mu = mainUUIDOfClip(m);
        [o appendFormat:@"%@ lane=%ld key=%@ main=%@ exp=%d tileHidden=%d hidden=%d\n", str(msg0(m, "displayName")), rbg_lane(m), k, mu, rbsm_expanded(mu), k ? rbui_subHidden(k) : -1, rbl_hiddenSub(m)]; }
    o; })); }
static NSString *rbl_fxState(id s0, SEL c0) { return RBM_ON_MAIN(({ id root = rbm_root(); NSMutableString *o = [NSMutableString string];
    for (NSDictionary *cd in findBusClips(root)) { id clip = cd[@"clip"]; id st = msg0(clip, "localAudioEffects"); NSArray *fx = [msg0(st, "effects") copy];
        for (id e in fx) { [o appendFormat:@"CLIP %@ | %@ [%@] offline=%d persistedOffline=%d tip=%@ stack=%p\n", str(msg0(clip, "displayName")), str(msg0(e, "displayName")) ?: str(msg0(e, "effectID")), [e class], [e respondsToSelector:SEL_("isOffline")] ? bool0(e, "isOffline") : -1, [e respondsToSelector:SEL_("persistedOfflineEffectFlag")] ? bool0(e, "persistedOfflineEffectFlag") : -1, [e respondsToSelector:SEL_("warningToolTip")] ? str(msg0(e, "warningToolTip")) : @"-", st]; } }
    o; })); }
static NSString *rbl_keyState(id s0, SEL c0) { return RBM_ON_MAIN(({ id root = rbm_root(); NSMutableString *o = [NSMutableString string]; NSDictionary *sm = subRoleMap(root);
    for (NSDictionary *cd in findBusClips(root)) { id clip = cd[@"clip"]; if (!isSubMixClip(clip)) continue; NSString *k = busKeyOfClip(clip); NSMutableArray *rn = [NSMutableArray array];
        for (id r in [msg0(clip, "roles") copy]) [rn addObject:[NSString stringWithFormat:@"%@(%@)", nameOfRole(r), uidOfRole(r)]];
        id back = k ? rbm_clipFor(root, k) : nil; [o appendFormat:@"%@ key=%@ clipFor==self:%d inSubMap:%d roles=%@\n", str(msg0(clip, "displayName")), k, back == clip, k && sm[k] != nil, [rn componentsJoinedByString:@","]]; }
    for (NSString *u in sm) if ([sm[u][@"name"] containsString:@"Speaker"]) [o appendFormat:@"subMap %@ -> %@\n", u, sm[u][@"name"]];
    o; })); }
static NSString *rbl_auState(id s0, SEL c0, NSString *needle) { return RBM_ON_MAIN(({ id root = rbm_root(); NSMutableString *o = [NSMutableString string];
    void (^dumpFx)(NSString *, id) = ^(NSString *tag, id clip) { id st = msg0(clip, "localAudioEffects"); for (id e in [msg0(st, "effects") copy]) {
        NSString *nm = str(msg0(e, "displayName")) ?: @"?"; if (needle.length && ![nm containsString:needle]) continue;
        id mu = [e respondsToSelector:SEL_("activeMasterUnit")] ? msg0(e, "activeMasterUnit") : nil;
        [o appendFormat:@"%@ %@ (%p) | %@ e=%p fileUUID=%@ masterUnit=%@ folderLoaded=%d\n", tag, str(msg0(clip, "displayName")), clip, nm, e, str(msg0(e, "fileUUID")), mu ? [NSString stringWithFormat:@"%p %@", mu, [mu class]] : @"nil", [e respondsToSelector:SEL_("channelFolderIsLoaded")] ? bool0(e, "channelFolderIsLoaded") : -1]; } };
    for (NSDictionary *cd in findBusClips(root)) dumpFx(@"LIVE", cd[@"clip"]);
    NSArray *g = nil; @synchronized ([NSNull null]) { g = [gGraveyard copy]; }
    for (id c in g) { if ([c respondsToSelector:SEL_("localAudioEffects")] && isBusClip(c)) dumpFx(@"GRAVE", c); }
    [o appendFormat:@"graveyard=%lu\n", (unsigned long)g.count]; o; })); }
static NSString *rbl_auReq(id s0, SEL c0, NSString *needle) { NSMutableString *res = [NSMutableString string]; dispatch_async(dispatch_get_main_queue(), ^{ @try { id root = rbm_root();
    for (NSDictionary *cd in findBusClips(root)) { id clip = cd[@"clip"]; for (id e in [msg0(msg0(clip, "localAudioEffects"), "effects") copy]) { NSString *nm = str(msg0(e, "displayName")) ?: @"?"; if (needle.length && ![nm containsString:needle]) continue;
        NSString *tag = [NSString stringWithFormat:@"%@ / %@", str(msg0(clip, "displayName")), nm];
        void (^blk)(id) = ^(id unit) { rb_log(@"aureq: %@ -> unit=%@ %@", tag, unit ? [NSString stringWithFormat:@"%p", unit] : @"NIL", unit ? NSStringFromClass([unit class]) : @""); };
        @try { ((void(*)(id,SEL,id))objc_msgSend)(e, SEL_("requestMasterUnitUsingCompletionBlock:"), blk); rb_log(@"aureq: requested %@ active=%@", tag, msg0(e, "activeMasterUnit") ? @"yes" : @"no"); } @catch (id x) { rb_log(@"aureq: %@ exception %@", tag, x); } } }
    } @catch (id x) { rb_log(@"aureq exception %@", x); } }); return @"requested (see ~/Library/Logs/RolesBasedMixer/rb.log)"; }
static NSString *rbl_auRel(id s0, SEL c0, NSString *needle) { return RBM_ON_MAIN(({ NSMutableString *o = [NSMutableString string]; id root = rbm_root();
    for (NSDictionary *cd in findBusClips(root)) for (id e in [msg0(msg0(cd[@"clip"], "localAudioEffects"), "effects") copy]) { NSString *nm = str(msg0(e, "displayName")) ?: @"?"; if (needle.length && ![nm containsString:needle]) continue; @try { ((void(*)(id,SEL))objc_msgSend)(e, SEL_("releaseMasterUnit")); [o appendFormat:@"released %@\n", nm]; } @catch (id x) {} }
    o; })); }
static NSString *rbl_auFresh(id s0, SEL c0, NSString *needle) { dispatch_async(dispatch_get_main_queue(), ^{ @try { id root = rbm_root(); id src = nil;
    for (NSDictionary *cd in findBusClips(root)) for (id e in [msg0(msg0(cd[@"clip"], "localAudioEffects"), "effects") copy]) if ([str(msg0(e, "displayName")) containsString:needle]) src = e;
    if (!src) { rb_log(@"aufresh: no effect %@", needle); return; }
    NSString *eid = str(msg0(src, "effectID")); id fresh = ((id(*)(id,SEL,id))objc_msgSend)((id)objc_getClass("FFEffect"), SEL_("newEffectWithID:"), eid);
    rb_log(@"aufresh: fresh %@ class=%@", fresh ? @"made" : @"NIL", fresh ? NSStringFromClass([fresh class]) : @"");
    if (fresh) ((void(*)(id,SEL,id))objc_msgSend)(fresh, SEL_("requestMasterUnitUsingCompletionBlock:"), ^(id unit) { rb_log(@"aufresh: fresh -> unit=%@", unit ? @"OK" : @"NIL"); });
    id copy = nil; @try { NSData *d = archive(src); copy = unarchive(d); } @catch (id x) { rb_log(@"aufresh: archive exception %@", x); }
    if (copy) ((void(*)(id,SEL,id))objc_msgSend)(copy, SEL_("requestMasterUnitUsingCompletionBlock:"), ^(id unit) { rb_log(@"aufresh: archived copy -> unit=%@", unit ? @"OK" : @"NIL"); });
    rb_log(@"aufresh: src persistedOffline=%d isOffline=%d hasOfflineRefs=%d", bool0(src, "persistedOfflineEffectFlag"), bool0(src, "isOffline"), [src respondsToSelector:SEL_("hasOfflineReferences")] ? bool0(src, "hasOfflineReferences") : -1);
    } @catch (id x) { rb_log(@"aufresh exception %@", x); } }); return @"see log"; }
static NSString *rbl_imp(id s0, SEL c0, NSString *cls, NSString *sel) { Class q = objc_getClass(cls.UTF8String); Method m = q ? class_getInstanceMethod(q, NSSelectorFromString(sel)) : NULL; if (!m) return @"no method";
    IMP imp = method_getImplementation(m); Dl_info di; dladdr((void *)imp, &di); return [NSString stringWithFormat:@"imp=%p base=%p off=0x%lx file=%s sym=%s", imp, di.dli_fbase, (unsigned long)((char *)imp - (char *)di.dli_fbase), di.dli_fname, di.dli_sname]; }
static BOOL rbl_actFlag(id e) { Ivar iv = class_getInstanceVariable([e class], "_isEffectActivatedForMasterUnit"); if (!iv) return NO; return *(BOOL *)((char *)(__bridge void *)e + ivar_getOffset(iv)); }
static NSString *rbl_auAct(id s0, SEL c0, NSString *needle) {
    return RBM_ON_MAIN(({
        NSMutableString *o = [NSMutableString string]; id root = rbm_root();
        for (NSDictionary *cd in findBusClips(root)) for (id e in [msg0(msg0(cd[@"clip"], "localAudioEffects"), "effects") copy]) { NSString *nm = str(msg0(e, "displayName")) ?: @"?"; if (![e respondsToSelector:SEL_("activeMasterUnit")]) continue;
            [o appendFormat:@"%@ / %@ activated=%d", str(msg0(cd[@"clip"], "displayName")), nm, rbl_actFlag(e)];
            if (needle.length && [nm containsString:needle] && !rbl_actFlag(e)) { NSString *tag = nm;
                ((void(*)(id,SEL,BOOL,id))objc_msgSend)(e, SEL_("_requestMasterUnitForEffectActivation:usingCompletionBlock:"), YES, ^(id unit) { rb_log(@"auact: %@ activation -> unit=%@", tag, unit ? @"OK" : @"NIL"); });
                [o appendFormat:@" -> activation requested, now activated=%d", rbl_actFlag(e)]; }
            [o appendString:@"\n"]; }
        o;
    }));
}
static void rbl_register(Class meta) {
    rbl_installUIRes();
    (void)rbl_installSetLane; /* v508: lane-change stack logger (v504 diagnostic) kept but not installed */
#ifdef ROLEBUS_TEST_ACCESSORS
    class_replaceMethod(meta, SEL_("rb_ol_batch:"), (IMP)rbl_pBatch, "@@:B"); class_replaceMethod(meta, SEL_("rb_ol_auAct:"), (IMP)rbl_auAct, "@@:@"); class_replaceMethod(meta, SEL_("rb_ol_imp:sel:"), (IMP)rbl_imp, "@@:@@"); class_replaceMethod(meta, SEL_("rb_ol_auFresh:"), (IMP)rbl_auFresh, "@@:@"); class_replaceMethod(meta, SEL_("rb_ol_auReq:"), (IMP)rbl_auReq, "@@:@"); class_replaceMethod(meta, SEL_("rb_ol_auRel:"), (IMP)rbl_auRel, "@@:@"); class_replaceMethod(meta, SEL_("rb_ol_au:"), (IMP)rbl_auState, "@@:@"); class_replaceMethod(meta, SEL_("rb_ol_keys"), (IMP)rbl_keyState, "@@:"); class_replaceMethod(meta, SEL_("rb_ol_fx"), (IMP)rbl_fxState, "@@:"); class_replaceMethod(meta, SEL_("rb_ol_dbg"), (IMP)rbl_dbg, "@@:"); class_replaceMethod(meta, SEL_("rb_ol_check:"), (IMP)rbl_probe, "@@:@"); class_replaceMethod(meta, SEL_("rb_ol_break:clip:lane:"), (IMP)rbl_break, "@@:@@i"); class_replaceMethod(meta, SEL_("rb_ol_fix:"), (IMP)rbl_fix, "@@:@");
#else
    (void)meta;
#endif
}
