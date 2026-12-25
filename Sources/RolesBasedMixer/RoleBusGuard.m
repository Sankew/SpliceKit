// RoleBusGuard: duplicate-range stripes off for mix clips (v199+), delete protection, lane order, arm. #included after RoleBusRoleMix.m
static BOOL (*gOrigDupeSame)(id,SEL,id,id,id,id);
static BOOL (*gOrigDupeOf)(id,SEL,id,id,id,id);
static void (*gOrigDupeAdd)(id,SEL,id);
static int gDupeProbe = 0;
static NSArray *rbg_allAnchored(id root);
static NSString *rbg_mediaProbe(id s, SEL c); static NSString *rbg_trimAct(id s, SEL c, NSString *p, NSString *n, double d); static NSString *rbg_handlerProbe(id s, SEL c, NSString *p, NSString *n); static NSString *rbg_shouldProbe(id s, SEL c, NSString *p, NSString *n); static NSString *rbg_upfrontCount(id s, SEL c); static NSString *rbg_rangeDelete(id s, SEL c, NSString *p, NSString *n, double a, double b); static NSString *rbg_rangeProbe(id s, SEL c); static NSString *rbg_dragAnchor(id s, SEL c, NSString *p, NSString *n, double a, int l); static NSString *rbg_range(id s, SEL c, NSString *p, double a, double b); static NSString *rbg_pbEdit(id s, SEL c, NSString *k, NSString *p); static NSString *rbg_proj(id s, SEL c); static NSString *rbg_undoName(id s, SEL c); static NSString *rbg_undo1(id s, SEL c, NSString *e);
static BOOL rbg_isMixObj(id o);
static const void *kMixObjKey = &kMixObjKey;
static BOOL rbg_isMixObjSlow(id o);
static BOOL rbg_isMixObj(id o) {      // v458: verdict cached per object (wrappers/represented objects too) for one generation / 2 s
    if (!o) return NO;
    if (gPerfOff) return rbg_isMixObjSlow(o);
    NSNumber *f = objc_getAssociatedObject(o, kMixObjKey); long k = rbFastKey();
    if (f) { long v = f.longValue; if ((v >> 1) == k) return v & 1; }
    BOOL r = rbg_isMixObjSlow(o);
    if (rbFastKey() == k) objc_setAssociatedObject(o, kMixObjKey, @(((long)k << 1) | (r ? 1 : 0)), OBJC_ASSOCIATION_RETAIN);
    return r;
}
static BOOL rbg_isMixObjSlow(id o) {
    @try {
        if ([o respondsToSelector:SEL_("representedObject")]) { id r = msg0(o, "representedObject"); if (r && r != o) return rbg_isMixObj(r); }
        if ([o respondsToSelector:SEL_("displayName")]) return isBusClip(o);
    } @catch (id e) {}
    return NO;
}
static BOOL rbg_dupeSame(id self, SEL c, id u1, id c1, id u2, id c2) {
    if (gDupeProbe-- > 0) rb_log(@"dupe probe same: c1=%@ %@ c2=%@", [c1 class], c1, [c2 class]);
    if (gEnabled && (rbg_isMixObj(c1) || rbg_isMixObj(c2))) return NO;
    return gOrigDupeSame(self, c, u1, c1, u2, c2);
}
static BOOL rbg_dupeOf(id self, SEL c, id u1, id c1, id u2, id c2) {
    if (gEnabled && (rbg_isMixObj(c1) || rbg_isMixObj(c2))) return NO;
    return gOrigDupeOf(self, c, u1, c1, u2, c2);
}
static BOOL (*gOrigHas)(id,SEL,id); static id (*gOrigDFO)(id,SEL,id); static id (*gOrigDOO)(id,SEL,id);
static BOOL rbg_has(id self, SEL c, id o) { if (gDupeProbe > 0) { gDupeProbe--; rb_log(@"dupe probe has: %@ mix=%d", [o class], rbg_isMixObj(o)); } if (gEnabled && rbg_isMixObj(o)) return NO; return gOrigHas(self, c, o); }
static id rbg_dfo(id self, SEL c, id o) { id r = gOrigDFO(self, c, o); if (gEnabled && rbg_isMixObj(o) && [r respondsToSelector:@selector(count)] && [r count]) { rb_log(@"dupe: cleared %@ for mix", [r class]); return [[[r class] alloc] init]; } return r; }
static id rbg_doo(id self, SEL c, id o) { id r = gOrigDOO(self, c, o); if (gEnabled && rbg_isMixObj(o) && [r respondsToSelector:@selector(count)] && [r count]) return [[[r class] alloc] init]; return r; }
static void rbg_addClip(id self, SEL c, id clip) { if (gEnabled && rbg_isMixObj(clip)) return; gOrigDupeAdd(self, c, clip); }
static void rbg_setProbe(id s, SEL c, int n) { gDupeProbe = n; }
static NSString *rbg_moveProbe(id s, SEL c, NSString *name, int lane);
static NSString *rbg_lkProbe(id s, SEL c, int mode);
static NSString *rbg_selectName(id s, SEL c, NSString *name);
static NSString *rbg_setLaneProbe(id s, SEL c, NSString *name, int lane);
static void rbg_installObservers(void);
static void rbg_installDeleteGuard(void);
static NSString *rbg_testFader(id s, SEL c, double dB, double cur, NSString *role);
static NSString *rbg_testArm(id s, SEL c, BOOL on, NSString *role);
static NSString *rbg_ranges(id s, SEL c); static NSString *rbg_mixViolationProbe(id s, SEL c); static NSString *rbg_endProbe(id s, SEL c); static NSString *rbg_refusals(id s, SEL c);
static void rbg_installGestureGuards(void); static void rbg_installRangeGuards(void);
static void rbg_installEditGuards2(void);
static void rbg_installProbes2(Class meta);
static BOOL gDupeDone[6];
static BOOL rbg_installDupeHooks(void) {      // v283: idempotent; retried from the poll until FCP's duplicate-detection classes exist (in the release the plugin loads before them)
    Class d = objc_getClass("EDTDupeDetector"), fm = objc_getClass("FFDupeModel"); if (!d && !fm) return NO;
    struct { Class c; const char *sel; IMP imp; void **orig; } t[6] = {
        { d, "isMediaUsage:ofClip:sameAsMediaUsage:ofClip:", (IMP)rbg_dupeSame, (void **)&gOrigDupeSame }, { d, "isMediaUsageOne:ofClipOne:dupeOfMediaUsageTwo:ofClipTwo:", (IMP)rbg_dupeOf, (void **)&gOrigDupeOf },
        { fm, "objectHasDupes:", (IMP)rbg_has, (void **)&gOrigHas }, { fm, "dupesForObject:", (IMP)rbg_dfo, (void **)&gOrigDFO }, { fm, "dupesOfObject:", (IMP)rbg_doo, (void **)&gOrigDOO },
        { d, "addClip:", (IMP)rbg_addClip, (void **)&gOrigDupeAdd } };
    int n = 0; for (int i = 0; i < 6; i++) { if (gDupeDone[i]) { n++; continue; } Method m = t[i].c ? class_getInstanceMethod(t[i].c, SEL_(t[i].sel)) : NULL; if (!m) continue; *t[i].orig = (void *)method_getImplementation(m); SpliceKit_setImplementation(t[i].c, m, t[i].imp); gDupeDone[i] = YES; n++; }
    return n == 6;
}
static void rbg_installHandlerGuards(void); static void rbrg_install(void); static BOOL rbc_installAll(void);
// v283: guards on classes that may not exist yet when the plugin loads at launch are retried every poll tick until all are in (objc_getClass lookups only)
static BOOL gLateAll;
static void rbg_lateInstall(void) {
    if (gLateAll) return;
    BOOL d = rbg_installDupeHooks(); BOOL h = objc_getClass("TLKDragEdgesHandler") && objc_getClass("TLKSlipSlideHandler"); BOOL e = objc_getClass("FFRoleEditorController") != nil;
    if (h) rbg_installHandlerGuards(); if (e) rbrg_install();
    BOOL col = rbc_installAll();
    if (d && h && e && col) { gLateAll = YES; rb_log(@"guard: late install complete (dupe, handlers, role editor, color)"); }
}
static void rbg_install(Class meta) {
    rbg_installDeleteGuard(); rbg_installEditGuards2();
    dispatch_async(dispatch_get_main_queue(), ^{ rbg_installObservers(); });
    { BOOL ok = rbg_installDupeHooks(); rb_log(@"guard: dupe hooks installed=%d (retried from the poll if not)", ok); }
#ifdef ROLEBUS_TEST_ACCESSORS
    class_replaceMethod(meta, SEL_("rb_g_fader:cur:role:"), (IMP)rbg_testFader, "@@:dd@"); class_replaceMethod(meta, SEL_("rb_g_arm:role:"), (IMP)rbg_testArm, "@@:B@"); class_replaceMethod(meta, SEL_("rb_g_liveKeys:"), (IMP)rbg_lkProbe, "@@:i");
    rbg_installProbes2(meta);
    class_replaceMethod(meta, SEL_("rb_g_setLane:lane:"), (IMP)rbg_setLaneProbe, "@@:@i");
    class_replaceMethod(meta, SEL_("rb_g_select:"), (IMP)rbg_selectName, "@@:@");
    class_replaceMethod(meta, SEL_("rb_g_move:lane:"), (IMP)rbg_moveProbe, "@@:@i");
    class_replaceMethod(meta, SEL_("rb_g_proj"), (IMP)rbg_proj, "@@:"); class_replaceMethod(meta, SEL_("rb_g_undoName"), (IMP)rbg_undoName, "@@:"); class_replaceMethod(meta, SEL_("rb_g_undo1:"), (IMP)rbg_undo1, "@@:@"); class_replaceMethod(meta, SEL_("rb_g_pb:id:"), (IMP)rbg_pbEdit, "@@:@@"); class_replaceMethod(meta, SEL_("rb_g_range:start:dur:"), (IMP)rbg_range, "@@:@dd"); class_replaceMethod(meta, SEL_("rb_g_dragAnchor:names:start:lane:"), (IMP)rbg_dragAnchor, "@@:@@di"); class_replaceMethod(meta, SEL_("rb_g_rangeProbe"), (IMP)rbg_rangeProbe, "@@:"); class_replaceMethod(meta, SEL_("rb_g_upfront"), (IMP)rbg_upfrontCount, "@@:"); class_replaceMethod(meta, SEL_("rb_g_rangeDelete:names:start:dur:"), (IMP)rbg_rangeDelete, "@@:@@dd"); class_replaceMethod(meta, SEL_("rb_g_should:name:"), (IMP)rbg_shouldProbe, "@@:@@"); class_replaceMethod(meta, SEL_("rb_g_handler:name:"), (IMP)rbg_handlerProbe, "@@:@@"); class_replaceMethod(meta, SEL_("rb_g_trimAct:name:sec:"), (IMP)rbg_trimAct, "@@:@@d"); class_replaceMethod(meta, SEL_("rb_g_media"), (IMP)rbg_mediaProbe, "@@:"); class_replaceMethod(meta, SEL_("rb_g_dupeProbe:"), (IMP)rbg_setProbe, "v@:i");
    class_replaceMethod(meta, SEL_("rb_g_ranges"), (IMP)rbg_ranges, "@@:"); class_replaceMethod(meta, SEL_("rb_g_violation"), (IMP)rbg_mixViolationProbe, "@@:"); class_replaceMethod(meta, SEL_("rb_g_endProbe"), (IMP)rbg_endProbe, "@@:"); class_replaceMethod(meta, SEL_("rb_g_refusals"), (IMP)rbg_refusals, "@@:");
#else
    (void)meta;
#endif
}

// ---- v250 test helpers: safe undo (project id checked) ----
static NSString *rbg_proj(id s, SEL c) { return RBM_ON_MAIN(([NSString stringWithFormat:@"%@|%@", str(msg0(activeSequence(), "displayName")), str(msg0(activeSequence(), "mediaIdentifier"))])); }
static NSString *rbg_undoName(id s, SEL c) { return RBM_ON_MAIN(({ id um = msg0(msg0(activeSequence(), "undoHandler"), "undoManager"); NSString *r = [um isKindOfClass:[NSUndoManager class]] ? [NSString stringWithFormat:@"undo=%@ | redo=%@", [(NSUndoManager *)um undoActionName], [(NSUndoManager *)um redoActionName]] : @"no undo manager"; r; })); }
static NSString *rbg_undo1(id s, SEL c, NSString *expectID) { return RBM_ON_MAIN(({ NSString *r;
    if (![str(msg0(activeSequence(), "mediaIdentifier")) isEqual:expectID]) r = @"REFUSED: wrong project";
    else { id um = msg0(msg0(activeSequence(), "undoHandler"), "undoManager"); NSString *n = [um isKindOfClass:[NSUndoManager class]] ? [(NSUndoManager *)um undoActionName] : nil; if ([um canUndo]) { [(NSUndoManager *)um undo]; r = [NSString stringWithFormat:@"undid %@", n]; } else r = @"nothing to undo"; }
    r; })); }
static NSString *rbg_pbEdit(id s, SEL c, NSString *kind, NSString *pid) { return RBM_ON_MAIN(({ NSString *r;
    if (![str(msg0(activeSequence(), "mediaIdentifier")) isEqual:pid]) r = @"REFUSED: wrong project";
    else { id tl = activeTimeline(); NSString *sels = [kind isEqual:@"append"] ? @"appendWithPasteboard:trackType:" : [NSString stringWithFormat:@"%@WithPasteboard:backtimed:trackType:", kind]; SEL sel = NSSelectorFromString(sels);
        if (![tl respondsToSelector:sel]) r = @"no such selector"; else @try {
            if ([kind isEqual:@"append"]) ((void(*)(id,SEL,id,id))objc_msgSend)(tl, sel, NSPasteboardNameGeneral, @"all");
            else ((void(*)(id,SEL,id,BOOL,id))objc_msgSend)(tl, sel, NSPasteboardNameGeneral, NO, @"all");
            r = @"called"; } @catch (id e) { r = [NSString stringWithFormat:@"exception %@", e]; } }
    r; })); }
static NSString *rbg_range(id s, SEL c, NSString *pid, double st, double du) { return RBM_ON_MAIN(({ NSString *r;
    if (![str(msg0(activeSequence(), "mediaIdentifier")) isEqual:pid]) r = @"REFUSED: wrong project";
    else { id tl = activeTimeline(); id root = rbm_root(); id spine = [[msg0(root, "containedItems") firstObject] copy] ?: root;
        CMTimeRange tr = CMTimeRangeMake(CMTimeMakeWithSeconds(st, 24000), CMTimeMakeWithSeconds(du, 24000));
        @try { ((void(*)(id,SEL,CMTimeRange,BOOL,id))objc_msgSend)(tl, SEL_("_selectRange:extendRange:selectedItem:"), tr, NO, spine); r = [NSString stringWithFormat:@"range set, rangesOrItems=%@", msg0(tl, "selectedRangesOrItems")]; } @catch (id e) { r = [NSString stringWithFormat:@"exception %@", e]; } }
    r; })); }
// drag emulation: _operationAnchorItems (connected clip drag): names, new global start seconds, lane (long; 0 = nil lane object)
static NSString *rbg_dragAnchor(id s, SEL c, NSString *pid, NSString *names, double newStart, int laneNum) { return RBM_ON_MAIN(({ NSString *r;
    if (![str(msg0(activeSequence(), "mediaIdentifier")) isEqual:pid]) r = @"REFUSED: wrong project";
    else { id tl = activeTimeline(); id root = rbm_root(); NSMutableArray *items = [NSMutableArray array]; id spine = [msg0(root, "containedItems") firstObject];
        for (NSDictionary *d in rbg_allAnchored(root)) if ([[names componentsSeparatedByString:@","] containsObject:str(msg0(d[@"item"], "displayName"))]) [items addObject:d[@"item"]];
        NSError *err = nil; id its = items; id lane = laneNum ? @(laneNum) : nil;
        @try { BOOL ok = ((BOOL(*)(id,SEL,id *,id,id,CMTime,id,NSError **))objc_msgSend)(tl, SEL_("_operationAnchorItems:inContainer:byAnchoringItem:atTime:inLane:error:"), &its, root, spine, CMTimeMakeWithSeconds(newStart, 24000), lane, &err);
            r = [NSString stringWithFormat:@"ok=%d err=%@", ok, err]; } @catch (id e) { r = [NSString stringWithFormat:@"exception %@", e]; } }
    r; })); }
static NSString *rbg_rangeProbe(id s, SEL c) { return RBM_ON_MAIN(({ id tl = activeTimeline(); NSMutableString *o = [NSMutableString string];
    id r = msg0(tl, "selectedRangesOfMedia"); [o appendFormat:@"selectedRangesOfMedia=%@ %@\n", [r class], r];
    id r2 = msg0(tl, "selectedRangesOrItems"); [o appendFormat:@"selectedRangesOrItems=%@ %@\n", [r2 class], r2];
    for (id x in ([r respondsToSelector:@selector(countByEnumeratingWithState:objects:count:)] ? r : @[])) { unsigned n = 0; Method *ms = class_copyMethodList([x class], &n); NSMutableArray *nm = [NSMutableArray array]; for (unsigned i = 0; i < n && i < 40; i++) [nm addObject:NSStringFromSelector(method_getName(ms[i]))]; free(ms); [o appendFormat:@"elem %@ methods: %@\n", [x class], nm]; break; }
    o; })); }
// ---- lane order: every mix clip must be the lowest lane of its role group ----
static NSArray *rbg_allAnchored(id root) {
    NSMutableArray *out = [NSMutableArray array];
    NSMutableArray *parents = [NSMutableArray arrayWithObject:root];
    id items = msg0(root, "containedItems");
    if ([items isKindOfClass:[NSArray class]]) [parents addObjectsFromArray:[items copy]];
    for (id p in parents) for (id a in [msg0(p, "anchoredItems") copy]) [out addObject:@{@"item": a, @"parent": p}];
    return out;
}
static long rbg_lane(id o) { return ((long(*)(id,SEL))objc_msgSend)(o, SEL_("actualAnchoredLane")); }
static NSString *rbg_mediaProbe(id s, SEL c) {   // test helper: media identity of every name-matching clip
    return RBM_ON_MAIN(({ id root = rbm_root(); NSMutableString *o = [NSMutableString string];
        for (NSDictionary *d in rbg_allAnchored(root)) { id a = d[@"item"]; NSString *n = str(msg0(a, "displayName")); if (!rbIsNameMatch(n)) continue;
            [o appendFormat:@"%@ [%@] isBus=%d refs=%@ assets=%lu", n, [a class], isBusClip(a), [[msg0(a, "assetRefs") valueForKey:@"mediaIdentifier"] description], (unsigned long)[msg0(a, "assets") count]];
            for (id as in [msg0(a, "assets") copy]) [o appendFormat:@" asset=%@ url=%@", [as class], msg0(as, "originalMediaURL")];
            [o appendString:@"\n"]; }
        [o appendFormat:@"known ids: %@\n", gSilenceIDs]; o; }));
}
static NSString *rbg_moveProbe(id s, SEL c, NSString *name, int lane) {   // test helper: move a clip like an edit would
    return RBM_ON_MAIN(({ id seq = activeSequence(), root = rbm_root(); NSString *r = @"not found";
        for (NSDictionary *d in rbg_allAnchored(root)) if ([str(msg0(d[@"item"], "displayName")) isEqual:name]) {
            NSError *err = nil;
            BOOL ok = ((BOOL(*)(id,SEL,id,CMTime,CMTime,id,long,NSError **))objc_msgSend)(seq, SEL_(kAnchorSel), d[@"item"], kCMTimeZero, kCMTimeZero, d[@"parent"], (long)lane, &err);
            r = [NSString stringWithFormat:@"ok=%d err=%@", ok, err]; }
        r; }));
}
static NSString *rbg_selectName(id s, SEL c, NSString *name) {
    return RBM_ON_MAIN(({ id root = rbm_root(); NSMutableArray *sel = [NSMutableArray array];
        for (NSDictionary *d in rbg_allAnchored(root)) if ([[name componentsSeparatedByString:@","] containsObject:str(msg0(d[@"item"], "displayName"))]) [sel addObject:d[@"item"]];
        ((void(*)(id,SEL,id))objc_msgSend)(activeTimeline(), SEL_("setSelectedItems:"), sel);
        [NSString stringWithFormat:@"selected %lu", (unsigned long)sel.count]; }));
}
static NSString *rbg_setLaneProbe(id s, SEL c, NSString *name, int lane) {
    return RBM_ON_MAIN(({ id root = rbm_root(); NSString *r = @"nf";
        for (NSDictionary *d in rbg_allAnchored(root)) if ([str(msg0(d[@"item"], "displayName")) isEqual:name]) {
            ((void(*)(id,SEL,long))objc_msgSend)(d[@"item"], SEL_("setAnchoredLane:"), (long)lane); r = @"set"; }
        r; }));
}

static BOOL gEnforcing, gEnfPending; static int gEnfCount; static NSString *gEnfSeqKey;
static BOOL rbg_mixViolation(id root);
static NSArray *rbl_violations(id root); static NSUInteger rbl_repair(id root); static void rbl_poll(void); static BOOL rbl_overlaps(id a, id b);      // RoleBusOrderFix.m
static BOOL rbg_laneViolation(id root) {
    if (rbg_mixViolation(root)) return YES;
    if (1) return rbl_violations(root).count > 0;      // v386: the order rules live in RoleBusOrderFix.m
    NSArray *all = rbg_allAnchored(root);
    for (NSDictionary *d in all) {
        id m = d[@"item"]; if (!isBusClip(m) || isMasterClip(m)) continue;
        BOOL isSub = isSubMixClip(m); NSString *u = isSub ? busKeyOfClip(m) : mainUUIDOfClip(m); if (!u) continue;
        if (!isSub && rbsm_expanded(u)) continue;      // v278: subrole lanes expanded: the Role Mix has its own subrole lane, lane numbers of the groups are not comparable
        long lm = rbg_lane(m);
        for (NSDictionary *e in all) { id x = e[@"item"]; if (isBusClip(x) || x == m) continue;
            BOOL same = NO; if (isSub) { for (id rr in [msg0(x, "roles") copy]) if ([uidOfRole(rr) isEqual:u]) same = YES; } else same = [mainUUIDOfClip(x) isEqual:u];
            if (same && rbg_lane(x) < 0 && rbg_lane(x) >= lm) { rb_log(@"violation: %@ (lane %ld) vs %@ (lane %ld) key=%@ sub=%d", str(msg0(m, "displayName")), lm, str(msg0(x, "displayName")), rbg_lane(x), u, isSub); return YES; } }      // v303: the mix must be the TOP lane of its group; a clip at or above it is a violation
    }
    return NO;
}
// If the ONLY problem is that the mixes are shorter/longer than the project (clip added/removed at the end), set their length directly.
static BOOL rbg_extendInPlace(id root) {
    NSArray *all = rbg_allAnchored(root); NSArray *mixes = findBusClips(root); if (!mixes.count) return NO;
    for (NSDictionary *d in all) {      // lane order must already be fine
        id m = d[@"item"]; if (!isBusClip(m) || isMasterClip(m)) continue; BOOL isSub = isSubMixClip(m); NSString *u = isSub ? busKeyOfClip(m) : mainUUIDOfClip(m); if (!u) return NO; if (!isSub && rbsm_expanded(u)) continue; long lm = rbg_lane(m);
        for (NSDictionary *e in all) { id x = e[@"item"]; if (isBusClip(x) || x == m) continue; BOOL same = NO; if (isSub) { for (id rr in [msg0(x, "roles") copy]) if ([uidOfRole(rr) isEqual:u]) same = YES; } else same = [mainUUIDOfClip(x) isEqual:u]; if (same && rbg_lane(x) < 0 && rbg_lane(x) >= lm && rbl_overlaps(x, m)) return NO; }
    }
    CMTimeRange rr = ((CMTimeRange(*)(id,SEL))objc_msgSend)(root, SEL_("clippedRangeInGlobalSpace")); CMTime sd = rb_projectEnd(root);
    if (!rb_supportedDuration(sd)) return NO;
    NSMutableSet *seen = [NSMutableSet set]; NSMutableArray *fix = [NSMutableArray array];
    for (NSDictionary *d in mixes) { id m = d[@"clip"]; NSString *n = busKeyOfClip(m); if (!n) continue; if ([seen containsObject:n]) return NO; [seen addObject:n];
        CMTimeRange r = ((CMTimeRange(*)(id,SEL))objc_msgSend)(m, SEL_("clippedRangeInGlobalSpace"));
        if (!CMTIME_IS_NUMERIC(r.start) || CMTimeCompare(r.start, rr.start)) return NO;
        if (!rb_clipFits(m, root, sd)) [fix addObject:m]; }
    if (!fix.count) return NO;
    id seq = activeSequence(); BOOL ok = NO; BOOL grouped = NO; BOOL completed = NO;
    id um = nil; @try { um = msg0(msg0(seq, "undoHandler"), "undoManager"); } @catch (id e) {}
    if (![um isKindOfClass:NSUndoManager.class] || [um isUndoing] || [um isRedoing] || !rb_liveByKey(mixes)) return NO;
    for (id m in fix) if (!rb_removable(m, seq)) return NO;
    BOOL dis = [(NSUndoManager *)um isUndoRegistrationEnabled]; if (dis) [(NSUndoManager *)um disableUndoRegistration];
    BOOL prevOwn = gOwnEdit; gOwnEdit = YES;
    @try {
        grouped = rb_beginAction(seq, @"Fit Role Mixes");
        if (!grouped || root != rbm_root()) return NO;
        for (id m in fix) {
            if (root != rbm_root() || !rb_removable(m, seq) || !fitClipToSequence(m, seq) ||
                !rb_clipFits(m, root, sd)) return NO;
        }
        if (root != rbm_root() || CMTimeCompare(sd, rb_projectEnd(root))) return NO;
        completed = YES;
        ok = YES;
    } @catch (id e) { rb_log(@"extend exception %@", e); ok = NO; }
    @finally {
        if (grouped) {
            NSError *err = nil;
            @try {
                BOOL endOk = ((BOOL(*)(id,SEL,id,BOOL,NSError **))objc_msgSend)(seq, SEL_("actionEnd:save:error:"), @"Fit Role Mixes", completed, &err);
                if (completed) ok = endOk && !err;
            } @catch (id e2) { rb_log(@"extend actionEnd exception %@", e2); ok = NO; }
        }
        gOwnEdit = prevOwn;
        if (dis) [(NSUndoManager *)um enableUndoRegistration];
    }
    if (ok) {
        NSDictionary *live = root == rbm_root() ? rb_liveByKey(scanBusClips(root)) : nil;
        if (!live || CMTimeCompare(sd, rb_projectEnd(root))) return NO;
        for (id m in fix) if (live[busKeyOfClip(m) ?: @""] != m || !rb_clipFits(m, root, sd)) return NO;
    }
    rb_log(@"lanes: stretched %lu mix clip(s) to %.3f s in place (ok=%d)", (unsigned long)fix.count, CMTimeGetSeconds(sd), ok);
    return ok;
}
// Undo past an Off and On can bring back an older copy of every mix clip.
// While two clips claim one bus nothing plays. Keep the clip that was already
// on the timeline in the last unambiguous state. Without that evidence, drop
// a copy only if its settings are identical.
static NSHashTable *gSettledMixes;
static void rbg_noteSettled(id root) {
    // Only complete, readable stacks count as evidence.
    NSDictionary *live = rb_liveByKey(scanBusClips(root));
    if (!live) return;
    if (!live.count) { gSettledMixes = nil; return; }
    gSettledMixes = [NSHashTable hashTableWithOptions:NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality];
    for (id clip in live.allValues) [gSettledMixes addObject:clip];
}
static BOOL rbg_dropTwins(id root) {
    id seq = activeSequence();
    NSArray *records = scanBusClips(root);
    if (!records || root != msg0(seq, "primaryObject")) return NO;
    NSMutableDictionary *kept = [NSMutableDictionary dictionary];
    NSMutableArray *extra = [NSMutableArray array];
    for (NSDictionary *record in records) {
        id clip = record[@"clip"];
        NSString *uid = busKeyOfClip(clip);
        if (record[@"conflict"] || !uid.length || objc_getAssociatedObject(clip, &rbPendingBusUID)) return NO;
        id first = kept[uid][@"clip"];
        if (!first) { kept[uid] = record; continue; }
        BOOL settled = [gSettledMixes containsObject:clip], firstSettled = [gSettledMixes containsObject:first];
        NSDictionary *state = rbm_stackState(msg0(clip, "localAudioEffects"));
        if (settled == firstSettled && (!state ||
            ![state isEqual:rbm_stackState(msg0(first, "localAudioEffects"))] ||
            ![rb_playback(clip) isEqual:rb_playback(first)])) return NO;
        id drop = settled && !firstSettled ? first : clip;
        if (!rb_removable(drop, seq)) return NO;
        if (drop == first) kept[uid] = record;
        [extra addObject:drop];
    }
    // A previously settled survivor may have lost its stack or playback
    // state since the last poll. Keep both copies until it is readable again.
    if (!extra.count || !rb_liveByKey(kept.allValues) || root != rbm_root()) return NO;
    NSUndoManager *manager = seqUndoManager();
    if (!manager || manager.isUndoing || manager.isRedoing) return NO;
    BOOL quiet = manager.undoRegistrationEnabled, own = gOwnEdit, ok = NO;
    NSSet *allow = gHideAllow;
    if (quiet) [manager disableUndoRegistration];
    @try {
        gOwnEdit = YES; gHideAllow = [NSSet setWithArray:extra]; rbGrave(extra);
        NSError *error = nil;
        ok = ((BOOL(*)(id,SEL,id,BOOL,int,id,NSError **))objc_msgSend)
            (seq, SEL_("actionRemoveEdits:replaceWithGap:removeOperation:rootItem:error:"), extra, NO, 0, root, &error) && !error;
    } @finally { gOwnEdit = own; gHideAllow = allow; if (quiet) [manager enableUndoRegistration]; }
    gRBGen++; rbRefreshLiveMix();
    rb_log(@"mixes: removed %lu second copies (ok=%d)", (unsigned long)extra.count, ok);
    return ok;
}
static void rbg_enforceNow(void) {
    gEnfPending = NO;
    if (!gEnabled || gEnforcing || gOwnEdit || rb_idleHere()) return;
    id root = rbm_root(); if (!root || rb_restorePending(root)) return;
    @try {
        NSString *sk = seqKeyOf(root);
        if (sk && ![sk isEqual:gEnfSeqKey]) { gEnfSeqKey = sk; gEnfCount = 0; }
        if (!findBusClips(root).count || !rbg_laneViolation(root)) { gEnfCount = 0; return; }
        if (gEnfCount++ > 150) return;      // safety (scoped to active sequence; resets on clean state)
        gEnforcing = YES;
        @try {
            rbg_dropTwins(root);
            if (rbl_violations(root).count) rbl_repair(root);
            if (rbg_mixViolation(root)) rbg_extendInPlace(root);
            // Duplicate identities and independently moved starts cannot be
            // repaired by a lane setter. Keep all live edits on the timeline.
            if (rbg_mixViolation(root)) rb_log(@"lanes: unresolved mix position or duration. Check the mix before Hide and Show.");
            else if (!rbl_violations(root).count) gEnfCount = 0;
        } @finally { gEnforcing = NO; }
    } @catch (id e) { rb_log(@"enforce exception %@", e); }
}
static void rbg_scheduleEnforce(void) {
    if (gEnfPending || gEnforcing) return; gEnfPending = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ rbg_enforceNow(); });
}
static void rbg_scheduleEnforce(void);
// v470: NaN/Inf level or pan on a shown mix clip (loaded from a library, pasted, restored) -> 0 dB / centre, logged. Checked once per generation.
static void rbg_sanitizeMixes(id root) {
    static long lastGen = -1; static __weak id lastRoot; if (lastGen == gRBGen && lastRoot == root) return; lastGen = gRBGen; lastRoot = root;
    @try { for (NSDictionary *c in findBusClips(root)) { id st = msg0(c[@"clip"], "localAudioEffects"); if (st) rb_sanitizeStack(st, [NSString stringWithFormat:@"mix clip %@", busKeyOfClip(c[@"clip"])]); } } @catch (id e) {}
}
static void rbg_pollMixes(void) { id root = rbm_root(); if (!root || !gEnabled || gEnforcing || gEnfPending) return; rbg_sanitizeMixes(root); rbg_noteSettled(root); if (findBusClips(root).count && rbg_mixViolation(root)) rbg_scheduleEnforce(); }      // v307: undo does not close an undo group, so a stale mix length is also noticed by the poll
static void rbg_installObservers(void) {
    [[NSNotificationCenter defaultCenter] addObserverForName:NSUndoManagerDidCloseUndoGroupNotification object:nil queue:nil usingBlock:^(NSNotification *n) { if (rbIsProjectUndo(n)) rbg_scheduleEnforce(); }];   // not on undo/redo: user undo must be able to walk back
}

// ---- mix clips cannot be deleted by the user; only Hide removes them ----
// gOwnEdit: set while the plugin itself removes / places mix clips
static BOOL (*gOrigRem1)(id,SEL,id,BOOL,int,id,NSError **);
static BOOL (*gOrigRem2)(id,SEL,id,BOOL,int,id,CMTime *,NSError **);
static id rbg_filterItems(id items, BOOL *removedAny) {
    if (gOwnEdit || !gEnabled || !items) return items;
    if (gHideAllow && [items conformsToProtocol:@protocol(NSFastEnumeration)]) { BOOL all = YES; for (id x in items) if (![gHideAllow containsObject:x]) { all = NO; break; } if (all) return items; }      // v321: Hide's own delete
    NSMutableArray *keep = [NSMutableArray array]; BOOL any = NO;
    if (![items conformsToProtocol:@protocol(NSFastEnumeration)]) return items;
    for (id x in items) { if (isBusClip(x)) any = YES; else [keep addObject:x]; }
    if (!any) return items;
    *removedAny = YES;
    rb_log(@"guard: refused to remove %lu mix clip(s); %lu other item(s) go through [ownEdit=%d enabled=%d main=%d]", (unsigned long)([items count] - keep.count), (unsigned long)keep.count, gOwnEdit, gEnabled, [NSThread isMainThread]);
    if ([items isKindOfClass:[NSSet class]]) return [NSSet setWithArray:keep];
    if ([items isKindOfClass:[NSOrderedSet class]]) return [NSOrderedSet orderedSetWithArray:keep];
    return keep;
}
static BOOL rbg_rem1(id self, SEL c, id items, BOOL gap, int op, id root, NSError **err) {
    BOOL ra = NO; id f = rbg_filterItems(items, &ra);
    if (ra) { NSBeep(); if (![f count]) return YES; }
    return gOrigRem1(self, c, f, gap, op, root, err);
}
static BOOL rbg_rem2(id self, SEL c, id items, BOOL gap, int op, id root, CMTime *ph, NSError **err) {
    BOOL ra = NO; id f = rbg_filterItems(items, &ra);
    if (ra) { NSBeep(); if (![f count]) return YES; }
    return gOrigRem2(self, c, f, gap, op, root, ph, err);
}
static BOOL gLogAnchor;
static BOOL (*gOrigAnc1)(id,SEL,id,CMTime,CMTime,id,long,NSError **);
static BOOL (*gOrigAnc2)(id,SEL,id,CMTime,CMTime,id,CMTime,id,long,NSError **);
static BOOL rbg_anc1(id self, SEL c, id item, CMTime a, CMTime b, id cont, long lane, NSError **err) {
    if (gLogAnchor) rb_log(@"anchor1 %@ lane=%ld own=%d", str(msg0(item, "displayName")), lane, gOwnEdit);
    if (!gOwnEdit && gEnabled && isBusClip(item) && msg0(item, "container")) { rb_log(@"guard: refused to move mix clip"); NSBeep(); return YES; }
    return gOrigAnc1(self, c, item, a, b, cont, lane, err);
}
static void rbg_setLogAnchor(id s, SEL c, BOOL b) { gLogAnchor = b; }
static void rbg_installDeleteGuard(void) {
#ifdef ROLEBUS_TEST_ACCESSORS
    class_replaceMethod(object_getClass(objc_getClass("FFAnchoredSequenceAudioSource")), SEL_("rb_o_logAnchor:"), (IMP)rbg_setLogAnchor, "v@:B");
#endif
    { Class q = objc_getClass("FFAnchoredSequence"); Method m = class_getInstanceMethod(q, SEL_("actionAnchorItem:withAnchorInLocalTime:atTime:inContainer:inContainerAnchorLane:error:"));
      if (m) { gOrigAnc1 = (void *)method_getImplementation(m); SpliceKit_setImplementation(q, m, (IMP)rbg_anc1); } }
    Class q = objc_getClass("FFAnchoredSequence");
    Method a = class_getInstanceMethod(q, SEL_("actionRemoveEdits:replaceWithGap:removeOperation:rootItem:error:"));
    Method b = class_getInstanceMethod(q, SEL_("actionRemoveEdits:replaceWithGap:removeOperation:rootItem:playhead:error:"));
    if (a) { gOrigRem1 = (void *)method_getImplementation(a); SpliceKit_setImplementation(q, a, (IMP)rbg_rem1); }
    if (b) { gOrigRem2 = (void *)method_getImplementation(b); SpliceKit_setImplementation(q, b, (IMP)rbg_rem2); }
    rb_log(@"guard: delete hooks %d %d", a != NULL, b != NULL);
}

// ---- fader / pan rules (v214): absolute level unless the strip is armed ----
// Role identifiers can be shared by different projects, especially Master.
// Keep automation arm state with the open project that owns the gesture.
static char rbArmedRoles;
static NSMutableSet *rbg_armedRoles(id root) { return objc_getAssociatedObject(root, &rbArmedRoles); }
static BOOL rbg_playing(void) { @try { return bool0(activeTimeline(), "isPlaying"); } @catch (id e) { return NO; } }
static NSString *rbg_shiftCurve(id ch, double (^map)(double)) {
    NSArray *before = rbm_points(ch);
    if (!before.count) return @"could not read the complete automation curve";
    NSMutableArray *values = [NSMutableArray array];
    for (NSDictionary *p in before) {
        double target = map([p[@"linear"] doubleValue]);
        if (!isfinite(target)) return @"invalid automation gain";
        [values addObject:@(target)];
    }
    if (!rbm_clearChannel(ch)) return @"could not remove every automation key";
    for (NSUInteger i = 0; i < before.count; i++)
        ((void(*)(id,SEL,double,CMTime,unsigned))objc_msgSend)(ch, SEL_("setCurveDoubleValue:atTime:options:"),
            [values[i] doubleValue], rbm_pointTime(before[i]), 1u);
    NSArray *after = rbm_points(ch);
    if (after.count != before.count) return @"shift lost an automation key";
    for (NSUInteger i = 0; i < before.count; i++)
        if (CMTimeCompare(rbm_pointTime(after[i]), rbm_pointTime(before[i])) ||
            fabs([after[i][@"linear"] doubleValue] - [values[i] doubleValue]) > 1e-6) return @"shift changed automation";
    return nil;
}
static NSString *rbg_shiftLevel(id st, double deltaDB) {
    double factor = pow(10.0, deltaDB / 20.0);
    if (!isfinite(factor)) return @"invalid gain";
    return rbg_shiftCurve(rbm_levelCh(st), ^double(double gain) {
        return gain <= 1e-6 && deltaDB < 0 ? gain : MIN(RB_MAX_LIN, MAX(1e-5, gain * factor));
    });
}
static NSString *rbg_shiftPan(id st, double delta) {
    if (!isfinite(delta)) return @"invalid pan";
    return rbg_shiftCurve(rbn_panCh(st), ^double(double pan) { return rb_clampPan(pan + delta); });
}
static CMTime rbg_recordTime(void) {
    id tl = activeTimeline();
    return [tl respondsToSelector:SEL_("playheadTime")] ?
        ((CMTime(*)(id,SEL))objc_msgSend)(tl, SEL_("playheadTime")) : kCMTimeInvalid;
}
// 2026-12-11: while riding an ARMED fader, the keys written into a shown mix clip's stack are drawn by FCP only after the
// commit (mouse up). Ask just that clip's volume-line layer(s) to re-read the channel, at most 20 times a second.
// The layer list is found once per ride (cached 1 s), so no tree walk per key. Mode bits (rb_g_liveKeys:): 1 updateChannel,
// 2 updateCurveLayers, 4 didSetChannelAndKeepSelection:YES, 8 FFPostChannelChangedNotification(ch,0); 0 = off.
static int gLKMode = 3; static long gLKRuns, gLKLayers; static NSMutableDictionary *gLKCache; static NSMutableSet *gLKPending;
static void rbg_lkFind(CALayer *l, id clip, NSHashTable *out, BOOL in) {
    if (!in && [NSStringFromClass(l.class) isEqual:@"PETimelineItemLayer"]) { id it = nil; @try { it = msg0(l, "item") ?: msg0(l, "representedObject"); } @catch (id e) {} if (it != clip) return; in = YES; }
    if (in && [l isKindOfClass:objc_getClass("FFCurveEditorLayer")]) { [out addObject:l]; return; }
    for (CALayer *z in [l.sublayers copy]) rbg_lkFind(z, clip, out, in);
}
static void rbg_lkRun(NSString *role) {
    if (!gLKMode || !gEnabled) return;
    id root = rbm_root(); NSString *u = root ? rbm_resolve(root, role) : nil; id clip = u ? rbm_clipFor(root, u) : nil; if (!clip) return;
    if (!gLKCache) gLKCache = [NSMutableDictionary dictionary];
    NSDictionary *c = gLKCache[u]; NSHashTable *ls = (c && c[@"clip"] == clip && CFAbsoluteTimeGetCurrent() - [c[@"t"] doubleValue] < 1.0) ? c[@"layers"] : nil;
    if (!ls) { NSHashTable *a = [NSHashTable weakObjectsHashTable]; NSView *tv = rbl2_tv(); if (tv) rbg_lkFind(tv.layer, clip, a, NO); ls = a; gLKCache[u] = @{ @"clip": clip, @"t": @(CFAbsoluteTimeGetCurrent()), @"layers": a }; }
    id st = msg0(clip, "localAudioEffects"); id ch = st ? rbm_levelCh(st) : nil;
    for (CALayer *l in ls.allObjects) { if (!l || !l.superlayer) { [gLKCache removeObjectForKey:u]; continue; }
        @try {
            if ((gLKMode & 1) && [l respondsToSelector:SEL_("updateChannel")]) ((void(*)(id,SEL))objc_msgSend)(l, SEL_("updateChannel"));
            if ((gLKMode & 4) && [l respondsToSelector:SEL_("didSetChannelAndKeepSelection:")]) ((void(*)(id,SEL,BOOL))objc_msgSend)(l, SEL_("didSetChannelAndKeepSelection:"), YES);
            if ((gLKMode & 2) && [l respondsToSelector:SEL_("updateCurveLayers")]) ((void(*)(id,SEL))objc_msgSend)(l, SEL_("updateCurveLayers"));
            [l setNeedsDisplay]; gLKLayers++;
        } @catch (id e) { rb_log(@"liveKeys: %@", e); }
    }
    if ((gLKMode & 8) && ch) { void (*post)(id, int) = dlsym(RTLD_DEFAULT, "FFPostChannelChangedNotification"); if (post) post(ch, 0); }
    gLKRuns++;
}
static void rbg_liveKeysSoon(NSString *role) {      // coalesced: one redraw per role per 50 ms
    if (!gLKMode || !role) return;
    if (!gLKPending) gLKPending = [NSMutableSet set];
    if ([gLKPending containsObject:role]) return; [gLKPending addObject:role];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [gLKPending removeObject:role]; rbg_lkRun(role); });
}
static NSString *rbg_lkProbe(id s, SEL c, int mode) { return RBM_ON_MAIN(({ if (mode >= 0) gLKMode = mode; [NSString stringWithFormat:@"liveKeys mode=%d runs=%ld layerCalls=%ld", gLKMode, gLKRuns, gLKLayers]; })); }
@implementation RBBusModel (RBGuard)
+ (BOOL)isArmedForRole:(NSString *)role {
    id root = rbm_root();
    NSSet *armed = rbg_armedRoles(root);
    return armed.count && [armed containsObject:rbm_resolve(root, role) ?: role];
}
+ (void)setArmed:(BOOL)on forRole:(NSString *)role {
    id root = rbm_root();
    if (!root || !role.length) return;
    NSString *uid = rbm_resolve(root, role) ?: role;
    NSMutableSet *armed = rbg_armedRoles(root);
    if (on && !armed) {
        armed = [NSMutableSet set];
        objc_setAssociatedObject(root, &rbArmedRoles, armed, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (on) [armed addObject:uid]; else [armed removeObject:uid];
    [[NSNotificationCenter defaultCenter] postNotificationName:@"RBBusModelDidChangeNotification" object:nil];
}
+ (NSString *)faderSetDB:(double)dB currentDB:(double)cur forRole:(NSString *)role {
    RBBus *b = [RBBusModel busForRoleName:role]; if (!b) b = [RBBus busForUID:role];
    if (isnan(dB) || isnan(cur)) { rb_log(@"faderSetDB: NaN skipped (dB=%f cur=%f)", dB, cur); return @"NaN level skipped"; }
    dB = rb_clampDB(dB);
    BOOL keyed = b.hasKeyframes, armed = [self isArmedForRole:role];
    if (armed && rbg_playing()) {
        CMTime at = rbg_recordTime();
        NSString *r = RBM_ON_MAIN(rbm_mutate(role, @"Set Bus Keyframe", @"keyframe", ^NSString *(id st) {
            return rbm_writePoint(rbm_levelCh(st), at, rbm_lin(dB)); }));
        if (![r hasPrefix:@"ERR"]) rbg_liveKeysSoon(role);
        return r;
    }
    if (!keyed) return [self setLevelDB:dB forRole:role];
    double delta = dB - cur; if (fabs(delta) < 1e-6) return nil;
    return RBM_ON_MAIN(rbm_mutate(role, @"Set Bus Level", @"keyframe", ^NSString *(id st) { return rbg_shiftLevel(st, delta); }));   // keyed bus: move the whole curve
}
+ (NSString *)panDragTo:(double)pan currentPan:(double)cur forRole:(NSString *)role {
    if (isnan(pan) || isnan(cur)) { rb_log(@"panDragTo: NaN skipped"); return @"NaN pan skipped"; }
    pan = rb_clampPan(pan);
    BOOL keyed = [self hasPanKeysForRole:role];
    if ([self isArmedForRole:role] && rbg_playing()) {
        CMTime at = rbg_recordTime();
        NSString *r = RBM_ON_MAIN(rbm_mutate(role, @"Set Bus Pan Keyframe", @"pan", ^NSString *(id st) {
            return rbn_recordPan(st, at, pan); }));
        if (![r hasPrefix:@"ERR"]) rbg_liveKeysSoon(role);
        return r;
    }
    if (!keyed) return [self setPan:pan forRole:role];
    double delta = pan - cur; if (fabs(delta) < 1e-6) return nil;
    return RBM_ON_MAIN(rbm_mutate(role, @"Set Bus Pan", @"pan", ^NSString *(id st) { return rbg_shiftPan(st, delta); }));
}
@end
static NSString *rbg_testFader(id s, SEL c, double dB, double cur, NSString *role) { return [RBBusModel faderSetDB:dB currentDB:cur forRole:role]; }
static NSString *rbg_testArm(id s, SEL c, BOOL on, NSString *role) { [RBBusModel setArmed:on forRole:role]; return @"ok"; }

// ================= v215: mix clips are immovable (Brian 2026-11-18) =================
// Every edit entry point that takes items filters mix clips out; an edit that touches only mix clips does nothing.
// Backstop: after any edit, a mix that was cut, moved, trimmed, duplicated or re-parented is rebuilt (Hide+Show, undo registration off).
static id rbg_filterAny(id x, BOOL *any) {
    if (!x || gOwnEdit || !gEnabled) return x;
    if ([x isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *d = [NSMutableDictionary dictionary]; BOOL a = NO;
        for (id k in x) { if (rbg_isMixObj(k)) a = YES; else d[k] = x[k]; }
        if (a) { *any = YES; return d.count ? d : nil; } return x;
    }
    if ([x isKindOfClass:[NSArray class]] || [x isKindOfClass:[NSSet class]] || [x isKindOfClass:[NSOrderedSet class]]) {
        BOOL a = NO; NSMutableArray *keep = [NSMutableArray array];
        for (id k in x) { if (rbg_isMixObj(k)) a = YES; else [keep addObject:k]; }
        if (!a) return x; *any = YES; if (!keep.count) return nil;
        if ([x isKindOfClass:[NSSet class]]) return [NSSet setWithArray:keep];
        if ([x isKindOfClass:[NSOrderedSet class]]) return [NSOrderedSet orderedSetWithArray:keep];
        return keep;
    }
    if (rbg_isMixObj(x)) { *any = YES; return nil; }
    return x;
}
static BOOL rbg_emptyish(id x) { return !x || ([x respondsToSelector:@selector(count)] && ![x count]); }
static int gRefusals;
static void rbg_refuse(const char *what) { gRefusals++; rb_log(@"guard: refused %s on mix clip(s)", what); NSBeep(); }
#define RBG_ORIG(n) static IMP gO_##n
RBG_ORIG(nudgeA); RBG_ORIG(nudgeS); RBG_ORIG(trimEdit); RBG_ORIG(trimDur); RBG_ORIG(trimRanges); RBG_ORIG(splitItems); RBG_ORIG(splitItem);
RBG_ORIG(lift); RBG_ORIG(extend); RBG_ORIG(detach); RBG_ORIG(setEdits1); RBG_ORIG(setEdits2); RBG_ORIG(setEdits3); RBG_ORIG(anc2);
RBG_ORIG(join);
static BOOL rbg_nudgeA(id self, SEL c, id items, id root, CMTime amt, NSError **e) { BOOL a = NO; id f = rbg_filterAny(items, &a); if (a) { rbg_refuse("nudge"); if (rbg_emptyish(f)) return YES; }
    return ((BOOL(*)(id,SEL,id,id,CMTime,NSError **))gO_nudgeA)(self, c, f, root, amt, e); }
static BOOL rbg_nudgeS(id self, SEL c, id items, id root, CMTime amt, NSError **e) { BOOL a = NO; id f = rbg_filterAny(items, &a); if (a) { rbg_refuse("spine nudge"); if (rbg_emptyish(f)) return YES; }
    return ((BOOL(*)(id,SEL,id,id,CMTime,NSError **))gO_nudgeS)(self, c, f, root, amt, e); }
static BOOL rbg_trimEdit(id self, SEL c, id s, id en, int edge, CMTime d, int tc, int tr, id hint, NSError **e) { BOOL a = NO, b = NO; id fs = rbg_filterAny(s, &a), fe = rbg_filterAny(en, &b);
    if (a || b) { rbg_refuse("trim"); if (rbg_emptyish(fs) && rbg_emptyish(fe)) return YES; }
    return ((BOOL(*)(id,SEL,id,id,int,CMTime,int,int,id,NSError **))gO_trimEdit)(self, c, fs, fe, edge, d, tc, tr, hint, e); }
static BOOL rbg_trimDur(id self, SEL c, CMTime dur, id edits, BOOL delta, NSError **e) { BOOL a = NO; id f = rbg_filterAny(edits, &a); if (a) { rbg_refuse("trim duration"); if (rbg_emptyish(f)) return YES; }
    return ((BOOL(*)(id,SEL,CMTime,id,BOOL,NSError **))gO_trimDur)(self, c, dur, f, delta, e); }
static BOOL rbg_trimRanges(id self, SEL c, id r, id root, NSError **e) { BOOL a = NO; id f = rbg_filterAny(r, &a); if (a) { rbg_refuse("trim to range"); if (rbg_emptyish(f)) return YES; }
    return ((BOOL(*)(id,SEL,id,id,NSError **))gO_trimRanges)(self, c, f, root, e); }
static BOOL rbg_splitItems(id self, SEL c, id items, CMTime t, id cont, NSError **e) { BOOL a = NO; id f = rbg_filterAny(items, &a); if (a) { rbg_refuse("blade"); if (rbg_emptyish(f)) return YES; }
    return ((BOOL(*)(id,SEL,id,CMTime,id,NSError **))gO_splitItems)(self, c, f, t, cont, e); }
static BOOL rbg_splitItem(id self, SEL c, id item, CMTime t, id cont, NSError **e) { if (!gOwnEdit && gEnabled && rbg_isMixObj(item)) { rbg_refuse("blade"); return YES; }
    return ((BOOL(*)(id,SEL,id,CMTime,id,NSError **))gO_splitItem)(self, c, item, t, cont, e); }
static BOOL rbg_lift(id self, SEL c, id items, id root, NSError **e) { BOOL a = NO; id f = rbg_filterAny(items, &a); if (a) { rbg_refuse("lift"); if (rbg_emptyish(f)) return YES; }
    return ((BOOL(*)(id,SEL,id,id,NSError **))gO_lift)(self, c, f, root, e); }
static BOOL rbg_extend(id self, SEL c, id items, NSError **e) { BOOL a = NO; id f = rbg_filterAny(items, &a); if (a) { rbg_refuse("extend"); if (rbg_emptyish(f)) return YES; }
    return ((BOOL(*)(id,SEL,id,NSError **))gO_extend)(self, c, f, e); }
static BOOL rbg_detach(id self, SEL c, id items, id out, NSError **e) { BOOL a = NO; id f = rbg_filterAny(items, &a); if (a) { rbg_refuse("detach audio"); if (rbg_emptyish(f)) return YES; }
    return ((BOOL(*)(id,SEL,id,id,NSError **))gO_detach)(self, c, f, out, e); }
static BOOL rbg_setEdits1(id self, SEL c, id edits, double rate, BOOL rip, NSError **e) { BOOL a = NO; id f = rbg_filterAny(edits, &a); if (a) { rbg_refuse("retime"); if (rbg_emptyish(f)) return YES; }
    return ((BOOL(*)(id,SEL,id,double,BOOL,NSError **))gO_setEdits1)(self, c, f, rate, rip, e); }
static BOOL rbg_setEdits2(id self, SEL c, id edits, id rates, BOOL rip, NSError **e) { BOOL a = NO; id f = rbg_filterAny(edits, &a); if (a) { rbg_refuse("retime"); if (rbg_emptyish(f)) return YES; }
    return ((BOOL(*)(id,SEL,id,id,BOOL,NSError **))gO_setEdits2)(self, c, f, rates, rip, e); }
static BOOL rbg_setEdits3(id self, SEL c, id edits, double rate, int seg, BOOL rip, NSError **e) { BOOL a = NO; id f = rbg_filterAny(edits, &a); if (a) { rbg_refuse("retime"); if (rbg_emptyish(f)) return YES; }
    return ((BOOL(*)(id,SEL,id,double,int,BOOL,NSError **))gO_setEdits3)(self, c, f, rate, seg, rip, e); }
static BOOL rbg_anc2(id self, SEL c, id item, CMTime a, id to, CMTime b, id cont, long lane, NSError **e) {
    if (gLogAnchor) rb_log(@"anchor2 %@ lane=%ld own=%d", str(msg0(item, "displayName")), lane, gOwnEdit);
    if (!gOwnEdit && gEnabled && isBusClip(item) && msg0(item, "container")) { rbg_refuse("move (anchor to item)"); return YES; }
    return ((BOOL(*)(id,SEL,id,CMTime,id,CMTime,id,long,NSError **))gO_anc2)(self, c, item, a, to, b, cont, lane, e); }
static BOOL rbg_join(id self, SEL c, id edges, BOOL onEdges, BOOL left, NSError **e) { BOOL a = NO; id f = rbg_filterAny(edges, &a); if (a) { rbg_refuse("join"); if (rbg_emptyish(f)) return YES; }
    return ((BOOL(*)(id,SEL,id,BOOL,BOOL,NSError **))gO_join)(self, c, f, onEdges, left, e); }

// 2026-11-30: a mix clip keeps its role (its title no longer names it, the role is its identity). Every Assign Roles path (menu, inspector, index, audio components) ends in actionSetRole:…; a drag into another lane uses actionAddRole:.
RBG_ORIG(addRole); RBG_ORIG(setRole);
static id rbg_filterRoles(id objs, BOOL *a) {
    if (!objs || gOwnEdit || !gEnabled) return objs;
    if (![objs isKindOfClass:[NSArray class]] && ![objs isKindOfClass:[NSSet class]] && ![objs isKindOfClass:[NSOrderedSet class]]) return rbg_filterAny(objs, a);
    NSMutableArray *keep = [NSMutableArray array];
    for (id o in objs) { BOOL m = rbg_isMixObj(o); if (!m) @try { id ro = [o respondsToSelector:SEL_("rootObject")] ? msg0(o, "rootObject") : nil; m = ro && ro != o && rbg_isMixObj(ro); } @catch (id e) {} if (m) *a = YES; else [keep addObject:o]; }
    if (!*a) return objs; if (!keep.count) return nil;
    return [objs isKindOfClass:[NSSet class]] ? [NSSet setWithArray:keep] : [objs isKindOfClass:[NSOrderedSet class]] ? [NSOrderedSet orderedSetWithArray:keep] : (id)keep;
}
static BOOL rbg_addRole(id self, SEL c, id role, id items, NSError **e) { BOOL a = NO; id f = rbg_filterRoles(items, &a); if (a) { rbg_refuse("role change (add)"); if (rbg_emptyish(f)) return YES; }
    return ((BOOL(*)(id,SEL,id,id,NSError **))gO_addRole)(self, c, role, f, e); }
static BOOL rbg_setRole(id self, SEL c, id role, id objs, unsigned opt, id before, id after, NSError **e) { BOOL a = NO; id f = rbg_filterRoles(objs, &a); if (a) { rbg_refuse("role change"); if (rbg_emptyish(f)) return YES; }
    return ((BOOL(*)(id,SEL,id,id,unsigned,id,id,NSError **))gO_setRole)(self, c, role, f, opt, before, after, e); }
static void rbg_hook(const char *sel, IMP imp, IMP *orig) {
    Method m = class_getInstanceMethod(objc_getClass("FFAnchoredSequence"), SEL_(sel));
    if (!m) { rb_log(@"guard: no method %s", sel); return; }
    if (*orig) return;      // already hooked by this build
    *orig = method_getImplementation(m); SpliceKit_setImplementation(objc_getClass("FFAnchoredSequence"), m, imp);
}
// 2026-11-30: FCP's Clip Roles title. A role mix carries the plugin's own "<Role> Mix" subrole: FCP would write "Mix, Dialogue Mix"; it gets the main role ("Mix, Dialogue"). Master Mix: no "Master Mix, Master Mix-1".
// (runs on FCP's title queue; the dictionary {role type: names} is FCP's per-item cache, so a copy is changed)
RBG_ORIG(titleRoles); RBG_ORIG(buildTitle);
static id rbg_titleRoles(id self, SEL c) {
    NSDictionary *d = ((id(*)(id,SEL))gO_titleRoles)(self, c);
    @try { id it = gEnabled ? msg0(self, "itemComponent") : nil; if (!it || !isBusClip(it) || isSubMixClip(it) || ![d isKindOfClass:[NSDictionary class]]) return d;
        NSString *nm = isMasterClip(it) ? kMasterMixName : mainNameOfRole(rbFirstRole(it)); NSMutableDictionary *o = [d mutableCopy];
        for (id k in d) if ([d[k] isKindOfClass:[NSArray class]] && [d[k] count]) o[k] = @[nm]; return o; } @catch (id e) {}
    return d;
}
static id rbg_buildTitle(id self, SEL c) {
    @try { id it = gEnabled ? msg0(self, "itemComponent") : nil; if (it && isBusClip(it) && isMasterClip(it)) { int b = ((int(*)(id,SEL))objc_msgSend)(self, SEL_("clipDisplayContents"));
        if ((b & 5) == 5) { ((void(*)(id,SEL,int))objc_msgSend)(self, SEL_("setClipDisplayContents:"), b & ~4); id t = nil; @try { t = ((id(*)(id,SEL))gO_buildTitle)(self, c); } @finally { ((void(*)(id,SEL,int))objc_msgSend)(self, SEL_("setClipDisplayContents:"), b); } return t; } } } @catch (id e) {}
    return ((id(*)(id,SEL))gO_buildTitle)(self, c);
}
static NSString *rbg_titles(id s, SEL c) { return RBM_ON_MAIN(({ NSMutableString *o = [NSMutableString string]; id root = rbm_root(); NSMutableArray *its = [[rbg_allAnchored(root) valueForKey:@"item"] mutableCopy]; id ci = msg0(root, "containedItems"); if ([ci isKindOfClass:[NSArray class]]) [its addObjectsFromArray:ci];
    for (id it in its) { id b = ((id(*)(id,SEL,id))objc_msgSend)([objc_getClass("FFProTimelineItemTitleBuilder") alloc], SEL_("initWithStory:"), activeSequence()); ((void(*)(id,SEL,id))objc_msgSend)(b, SEL_("setItemComponent:"), it);
        for (NSNumber *k in @[@1, @4, @5, @7]) { ((void(*)(id,SEL,int))objc_msgSend)(b, SEL_("setClipDisplayContents:"), k.intValue); [o appendFormat:@"[%@] %@  ", k, msg0(b, "buildTitle")]; } [o appendString:@"\n"]; } o; })); }
static void rbg_installTitle(void) {
    Class k = objc_getClass("FFProTimelineItemTitleBuilder"); if (!k) return;
    Method a = class_getInstanceMethod(k, SEL_("namesOfItemRoles")), b = class_getInstanceMethod(k, SEL_("buildTitle")); if (!a || !b || gO_titleRoles) return;
    gO_titleRoles = method_getImplementation(a); SpliceKit_setImplementation(k, a, (IMP)rbg_titleRoles); gO_buildTitle = method_getImplementation(b); SpliceKit_setImplementation(k, b, (IMP)rbg_buildTitle);
#ifdef ROLEBUS_TEST_ACCESSORS
    class_replaceMethod(object_getClass(objc_getClass("FFAnchoredSequenceAudioSource")), SEL_("rb_g_titles"), (IMP)rbg_titles, "@@:");
#endif
    rb_log(@"guard: title hooks installed");
}
// test: FFAssignRoleCommand's action on clips picked by name (the same call the Assign Audio Roles menu makes); role = another item's first role
static NSString *rbg_assign(id s, SEL c, NSString *pid, NSString *names, NSString *roleName) { return RBM_ON_MAIN(({ NSString *r = @"role not found"; id seq = activeSequence(), root = rbm_root();
    if (![str(msg0(seq, "mediaIdentifier")) isEqual:pid]) r = @"REFUSED: wrong project"; else { NSMutableArray *its = [NSMutableArray array]; id role = nil;
        for (NSDictionary *d in rbg_allAnchored(root)) { id it = d[@"item"]; if ([[names componentsSeparatedByString:@","] containsObject:str(msg0(it, "displayName"))]) [its addObject:it]; for (id x in [msg0(it, "roles") copy]) if ([nameOfRole(x) isEqual:roleName]) role = x; }
        if (role) { NSError *e = nil; BOOL ok = ((BOOL(*)(id,SEL,id,id,unsigned,NSError **))objc_msgSend)((id)objc_getClass("FFAnchoredObjectOperations"), SEL_("actionSetRole:forObjects:withOptions:error:"), role, its, 0u, &e);
            NSMutableString *o = [NSMutableString stringWithFormat:@"ok=%d err=%@ ", ok, e]; for (id it in its) [o appendFormat:@"%@=%@ ", str(msg0(it, "displayName")), nameOfRole(rbFirstRole(it))]; r = o; } } r; })); }
static void rbg_installEditGuards(void) {
    rbg_installTitle();
#ifdef ROLEBUS_TEST_ACCESSORS
    class_replaceMethod(object_getClass(objc_getClass("FFAnchoredSequenceAudioSource")), SEL_("rb_g_assign:names:role:"), (IMP)rbg_assign, "@@:@@@");
#endif
    rbg_hook("actionNudgeAnchoredItems:rootItem:nudgeAmount:error:", (IMP)rbg_nudgeA, &gO_nudgeA);
    rbg_hook("actionNudgeSpineItems:rootItem:nudgeAmount:error:", (IMP)rbg_nudgeS, &gO_nudgeS);
    rbg_hook("actionTrimEdit:endEdits:edgeType:byDelta:trimCommand:temporalResolutionMode:animationHint:error:", (IMP)rbg_trimEdit, &gO_trimEdit);
    rbg_hook("actionTrimDuration:forEdits:isDelta:error:", (IMP)rbg_trimDur, &gO_trimDur);
    rbg_hook("actionTrimRanges:rootItem:error:", (IMP)rbg_trimRanges, &gO_trimRanges);
    rbg_hook("actionSplitItems:atTime:forContainer:error:", (IMP)rbg_splitItems, &gO_splitItems);
    rbg_hook("actionSplitItem:atTime:forContainer:error:", (IMP)rbg_splitItem, &gO_splitItem);
    rbg_hook("actionLiftAnchoredEdits:rootItem:error:", (IMP)rbg_lift, &gO_lift);
    rbg_hook("actionExtendOverNextClip:error:", (IMP)rbg_extend, &gO_extend);
    rbg_hook("actionDetachAudio:newDetachedEdits:error:", (IMP)rbg_detach, &gO_detach);
    rbg_hook("actionSetEdits:constantRetiming:ripple:error:", (IMP)rbg_setEdits1, &gO_setEdits1);
    rbg_hook("actionSetEdits:constantRetimingRates:ripple:error:", (IMP)rbg_setEdits2, &gO_setEdits2);
    rbg_hook("actionSetEdits:variableRetiming:segmentIndex:ripple:error:", (IMP)rbg_setEdits3, &gO_setEdits3);
    rbg_hook("actionAnchorItem:withAnchorInLocalTime:toItem:atItemTime:inContainer:inContainerAnchorLane:error:", (IMP)rbg_anc2, &gO_anc2);
    rbg_hook("actionJoinThroughEdits:onEdges:onLeft:error:", (IMP)rbg_join, &gO_join);
    rbg_hook("actionAddRole:toItems:error:", (IMP)rbg_addRole, &gO_addRole);
    { Method m = class_getClassMethod(objc_getClass("FFAnchoredObjectOperations"), SEL_("actionSetRole:forObjects:withOptions:operationBefore:operationAfter:error:")); if (!m) rb_log(@"guard: no actionSetRole"); else if (!gO_setRole) { gO_setRole = method_getImplementation(m); SpliceKit_setImplementation(object_getClass(objc_getClass("FFAnchoredObjectOperations")), m, (IMP)rbg_setRole); } }
    rb_log(@"guard: edit guards installed");
}
// ---- probe: every item with parent, lane, global start and duration ----
static NSString *rbg_ranges(id s, SEL c) {
    return RBM_ON_MAIN(({ id root = rbm_root(); NSMutableString *o = [NSMutableString string];
        CMTimeRange rr = ((CMTimeRange(*)(id,SEL))objc_msgSend)(root, SEL_("clippedRangeInGlobalSpace"));
        [o appendFormat:@"root start=%.3f dur=%.3f\n", CMTimeGetSeconds(rr.start), CMTimeGetSeconds(rr.duration)];
        id items = msg0(root, "containedItems");
        NSMutableArray *parents = [NSMutableArray arrayWithObject:root]; if ([items isKindOfClass:[NSArray class]]) [parents addObjectsFromArray:items];
        for (id p in parents) {
            if (p != root) { CMTimeRange r = ((CMTimeRange(*)(id,SEL))objc_msgSend)(p, SEL_("clippedRangeInGlobalSpace")); [o appendFormat:@"SPINE %@ start=%.3f dur=%.3f\n", str(msg0(p, "displayName")), CMTimeGetSeconds(r.start), CMTimeGetSeconds(r.duration)]; }
            for (id a in [msg0(p, "anchoredItems") copy]) { CMTimeRange r = ((CMTimeRange(*)(id,SEL))objc_msgSend)(a, SEL_("clippedRangeInGlobalSpace"));
                [o appendFormat:@"  %@ parent=%@ lane=%ld start=%.3f dur=%.3f %@\n", str(msg0(a, "displayName")), p == root ? @"ROOT" : str(msg0(p, "displayName")), rbg_lane(a), CMTimeGetSeconds(r.start), CMTimeGetSeconds(r.duration), isBusClip(a) ? @"[MIX]" : @""]; }
        }
        o; }));
}
// ---- backstop: is any mix clip cut, moved, trimmed, duplicated or hanging off another clip? ----
static BOOL rbg_mixViolation(id root) {
    NSArray *mixes = findBusClips(root); if (!mixes.count) return NO;
    CMTimeRange rr = ((CMTimeRange(*)(id,SEL))objc_msgSend)(root, SEL_("clippedRangeInGlobalSpace"));
    CMTime sd = rb_projectEnd(root);
    NSMutableSet *seen = [NSMutableSet set];
    for (NSDictionary *d in mixes) {
        id m = d[@"clip"]; NSString *n = str(msg0(m, "displayName"));
        // (FCP reports the spine item at the anchor time as the parent, not the project: judged by global start and length instead)
        NSString *bk = busKeyOfClip(m); if (bk) { if ([seen containsObject:bk]) { rb_log(@"backstop: duplicate %@ (%@)", n, bk); return YES; } [seen addObject:bk]; }      // by role: the titles are no longer unique
        CMTimeRange r = ((CMTimeRange(*)(id,SEL))objc_msgSend)(m, SEL_("clippedRangeInGlobalSpace"));
        if (fabs(CMTimeGetSeconds(r.start) - CMTimeGetSeconds(rr.start)) > 0.02) { rb_log(@"backstop: %@ start %.3f != project start %.3f", n, CMTimeGetSeconds(r.start), CMTimeGetSeconds(rr.start)); return YES; }
        if (rb_supportedDuration(sd) && !rb_clipFits(m, root, sd)) { rb_log(@"backstop: %@ dur %.3f != project %.3f", n, CMTimeGetSeconds(r.duration), CMTimeGetSeconds(sd)); return YES; }
    }
    return NO;
}
static NSString *rbg_endProbe(id s, SEL c) {      // v566: which items set the project end
    return RBM_ON_MAIN(({ id root = rbm_root(); NSMutableArray *rows = [NSMutableArray array];
        NSMutableArray *parents = [NSMutableArray arrayWithObject:root]; id items = msg0(root, "containedItems"); if ([items isKindOfClass:[NSArray class]]) [parents addObjectsFromArray:items];
        for (id p in parents) for (id a in [msg0(p, "anchoredItems") copy]) { if (isBusClip(a)) continue;
            CMTimeRange r = ((CMTimeRange(*)(id,SEL))objc_msgSend)(a, SEL_("clippedRangeInGlobalSpace"));
            [rows addObject:@{@"e": @(CMTimeGetSeconds(r.start) + CMTimeGetSeconds(r.duration)), @"t": [NSString stringWithFormat:@"%@ [%@] lane=%ld start=%.3f dur=%.3f", str(msg0(a, "displayName")), NSStringFromClass([a class]), rbg_lane(a), CMTimeGetSeconds(r.start), CMTimeGetSeconds(r.duration)]}]; }
        [rows sortUsingComparator:^NSComparisonResult(id x, id y) { return [y[@"e"] compare:x[@"e"]]; }];
        NSMutableString *o = [NSMutableString stringWithFormat:@"projectEnd=%.3f\n", CMTimeGetSeconds(rb_projectEnd(root))];
        for (NSUInteger i = 0; i < MIN(rows.count, (NSUInteger)6); i++) [o appendFormat:@"%@\n", rows[i][@"t"]];
        rb_log(@"endProbe: %@", o); o; }));
}
static NSString *rbg_mixViolationProbe(id s, SEL c) { return RBM_ON_MAIN(rbg_mixViolation(rbm_root()) ? @"VIOLATION" : @"ok"); }
static NSString *rbg_refusals(id s, SEL c) { return [NSString stringWithFormat:@"refusals=%d", gRefusals]; }
static void rbg_installDragGuards(void); static void rbg_installProbes2(Class meta);
static void rbg_installSelectionGuards(void);
static void rbg_installHandlerGuards(void);
static BOOL rbg_allMix(id a, id b);
static void rbg_installEditGuards2(void) { rbg_installEditGuards(); rbg_installDragGuards(); rbg_installSelectionGuards(); /* v272: no should* gates: they ran on keyboard paths and TLK threw when they said NO */ rbg_installRangeGuards(); rbg_installHandlerGuards(); }

// ---- timeline-module drag operations (horizontal/vertical drag of connected clips and spine moves) ----
static IMP gO_opMove1, gO_opMove2, gO_opAnchor;
static id rbg_firstOf(id coll) {
    if ([coll isKindOfClass:[NSArray class]]) return [(NSArray *)coll firstObject];
    if ([coll isKindOfClass:[NSOrderedSet class]]) return [(NSOrderedSet *)coll firstObject];
    if ([coll isKindOfClass:[NSSet class]]) return [(NSSet *)coll anyObject];
    return coll;
}
static BOOL rbg_opMove1(id self, SEL c, id items, id placing, id cont, unsigned long idx, CMTime t, NSError **e) {
    BOOL a = NO; id f = rbg_filterAny(items, &a);
    if (a) { rbg_refuse("drag (spine move)"); if (rbg_emptyish(f)) return YES; if (rbg_isMixObj(placing)) placing = rbg_firstOf(f); }
    else if (!gOwnEdit && gEnabled && rbg_isMixObj(placing)) { rbg_refuse("drag (spine move)"); return YES; }
    return ((BOOL(*)(id,SEL,id,id,id,unsigned long,CMTime,NSError **))gO_opMove1)(self, c, f, placing, cont, idx, t, e); }
static BOOL rbg_opMove2(id self, SEL c, id items, BOOL snap, id cont, unsigned long idx, CMTime t, NSError **e) {
    BOOL a = NO; id f = rbg_filterAny(items, &a);
    if (a) { rbg_refuse("drag (move)"); if (rbg_emptyish(f)) return YES; }
    return ((BOOL(*)(id,SEL,id,BOOL,id,unsigned long,CMTime,NSError **))gO_opMove2)(self, c, f, snap, cont, idx, t, e); }
static BOOL rbg_opAnchor(id self, SEL c, id *items, id cont, id by, CMTime t, id lane, NSError **e) {
    if (gLogAnchor) rb_log(@"opAnchor items=%@ lane=%@", items ? *items : nil, lane);
    if (items && *items) {
        BOOL a = NO; id f = rbg_filterAny(*items, &a);
        if (a) {
            rbg_refuse("drag (connect)");
            if (rbg_emptyish(f)) return YES;
            if (rbg_isMixObj(by)) by = rbg_firstOf(f);
            id filtered = f;
            BOOL ok = ((BOOL(*)(id,SEL,id *,id,id,CMTime,id,NSError **))gO_opAnchor)(self, c, &filtered, cont, by, t, lane, e);
            *items = filtered;
            return ok;
        }
    }
    return ((BOOL(*)(id,SEL,id *,id,id,CMTime,id,NSError **))gO_opAnchor)(self, c, items, cont, by, t, lane, e); }
static void rbg_installDragGuards(void) {
    Class q = objc_getClass("FFAnchoredTimelineModule");
    struct { const char *s; IMP i; IMP *o; } t[] = {
        { "_operationMoveItems:byPlacingItem:inContainer:atIndex:atTime:error:", (IMP)rbg_opMove1, &gO_opMove1 },
        { "_operationMoveItems:doSnapping:toContainer:atIndex:atTime:error:", (IMP)rbg_opMove2, &gO_opMove2 },
        { "_operationAnchorItems:inContainer:byAnchoringItem:atTime:inLane:error:", (IMP)rbg_opAnchor, &gO_opAnchor } };
    for (int i = 0; i < 3; i++) { Method m = class_getInstanceMethod(q, SEL_(t[i].s)); if (!m) { rb_log(@"guard: no module method %s", t[i].s); continue; }
        if (*t[i].o) continue; *t[i].o = method_getImplementation(m); SpliceKit_setImplementation(q, m, t[i].i); }
    rb_log(@"guard: drag guards installed");
}

// ================= v255: up-front gesture guards + range removal =================
static int gUpfront;
static id rbg_objOf(id x) {
    static const char *const attrs[] = { "object", "representedToolObject", "representedObject", "item", "anchoredObject" };
    for (size_t i = 0; i < sizeof(attrs) / sizeof(attrs[0]); i++) {
        if (x && [x respondsToSelector:SEL_(attrs[i])]) { id r = msg0(x, attrs[i]); if (r && r != x) return r; }
    }
    return nil;
}
static BOOL rbg_mixElem(id x) { if (!x) return NO; if (rbg_isMixObj(x)) return YES; id o = rbg_objOf(x); return o ? rbg_isMixObj(o) : NO; }
// 1 = single/collection with a mix and NO normal item (all mix); 2 = mixed; 0 = no mix
static int rbg_mixKind(id x) {
    if (!x || gOwnEdit || !gEnabled) return 0;
    if ([x isKindOfClass:[NSArray class]] || [x isKindOfClass:[NSSet class]] || [x isKindOfClass:[NSOrderedSet class]]) {
        int m = 0, n = 0; for (id k in x) { if (rbg_mixElem(k)) m++; else n++; } return !m ? 0 : (n ? 2 : 1); }
    return rbg_mixElem(x) ? 1 : 0;
}
static BOOL rbg_upfront(const char *w, int kind) { if (!kind) return NO; if (kind == 2) return NO; gUpfront++; rb_log(@"guard: blocked up front: %s", w); return YES; }
static NSMutableSet *gGestGuarded;
static void rbg_gHook(Class q, const char *sel, id blk) {
    if (!gGestGuarded) gGestGuarded = [NSMutableSet set]; NSString *k = [NSString stringWithFormat:@"%s", sel];
    Method m = class_getInstanceMethod(q, SEL_(sel)); if (!m) { rb_log(@"guard: no gesture method %s", sel); return; } if ([gGestGuarded containsObject:k]) return;
    [gGestGuarded addObject:k]; SpliceKit_setImplementation(q, m, imp_implementationWithBlock(blk));
}
static IMP rbg_origOf(Class q, const char *sel) { Method m = class_getInstanceMethod(q, SEL_(sel)); return m ? method_getImplementation(m) : NULL; }
#define RBG_G(selstr, BLOCKTYPE, ...) do { Class q_ = objc_getClass("FFAnchoredTimelineModule"); const char *s_ = selstr; if (class_getInstanceMethod(q_, SEL_(s_)) && ![gGestGuarded containsObject:@(selstr)]) { IMP o_ = rbg_origOf(q_, s_); SEL c_ = SEL_(s_); (void)c_; rbg_gHook(q_, s_, __VA_ARGS__); } } while (0)
static void rbg_installGestureGuards(void) {
    Class q = objc_getClass("FFAnchoredTimelineModule"); if (!q) return;
    #define ORIG(sel) IMP o = rbg_origOf(q, sel); SEL cs = SEL_(sel);
    { const char *sel = "timelineView:shouldTrimEdge:trimType:ofItem:byTimeOffset:movementType:"; if (class_getInstanceMethod(q, SEL_(sel))) { ORIG(sel)
      rbg_gHook(q, sel, ^BOOL(id me, id v, id e, int tt, id item, void *p, int mv) { if (rbg_upfront("trim/slip/slide edge", rbg_mixKind(item))) return NO; return ((BOOL(*)(id,SEL,id,id,int,id,void*,int))o)(me, cs, v, e, tt, item, p, mv); }); } }
    { const char *sel = "timelineView:shouldTrimEdge:trimType:edgeType:ofItems:byTimeOffset:movementType:"; if (class_getInstanceMethod(q, SEL_(sel))) { ORIG(sel)
      rbg_gHook(q, sel, ^BOOL(id me, id v, id e, int tt, int et, id items, void *p, int mv) { if (rbg_upfront("trim edge (items)", rbg_mixKind(items))) return NO; return ((BOOL(*)(id,SEL,id,id,int,int,id,void*,int))o)(me, cs, v, e, tt, et, items, p, mv); }); } }
    { const char *sel = "timelineView:shouldRollEdge:edgeType:ofItem:adjacentItem:"; if (class_getInstanceMethod(q, SEL_(sel))) { ORIG(sel)
      rbg_gHook(q, sel, ^BOOL(id me, id v, id e, int et, id item, id adj) { if (rbg_upfront("roll edge", MAX(rbg_mixKind(item), rbg_mixKind(adj)))) return NO; return ((BOOL(*)(id,SEL,id,id,int,id,id))o)(me, cs, v, e, et, item, adj); }); } }
    { const char *sel = "timelineView:shouldRollEdge:edgeType:ofItem:adjacentItem:byTimeOffset:"; if (class_getInstanceMethod(q, SEL_(sel))) { ORIG(sel)
      rbg_gHook(q, sel, ^BOOL(id me, id v, id e, int et, id item, id adj, void *p) { if (rbg_upfront("roll edge", MAX(rbg_mixKind(item), rbg_mixKind(adj)))) return NO; return ((BOOL(*)(id,SEL,id,id,int,id,id,void*))o)(me, cs, v, e, et, item, adj, p); }); } }
    { const char *sel = "timelineView:shouldRollEdge:ofItem:adjacentItem:"; if (class_getInstanceMethod(q, SEL_(sel))) { ORIG(sel)
      rbg_gHook(q, sel, ^BOOL(id me, id v, id e, id item, id adj) { if (rbg_upfront("roll edge", MAX(rbg_mixKind(item), rbg_mixKind(adj)))) return NO; return ((BOOL(*)(id,SEL,id,id,id,id))o)(me, cs, v, e, item, adj); }); } }
    { const char *sel = "timelineView:shouldRollEdge:ofItem:adjacentItem:byTimeOffset:"; if (class_getInstanceMethod(q, SEL_(sel))) { ORIG(sel)
      rbg_gHook(q, sel, ^BOOL(id me, id v, id e, id item, id adj, void *p) { if (rbg_upfront("roll edge", MAX(rbg_mixKind(item), rbg_mixKind(adj)))) return NO; return ((BOOL(*)(id,SEL,id,id,id,id,void*))o)(me, cs, v, e, item, adj, p); }); } }
    for (NSString *n in @[@"timelineView:shouldRippleEdge:ofItem:", @"timelineView:shouldResizeEdge:ofItem:"]) { const char *sel = strdup(n.UTF8String); if (class_getInstanceMethod(q, SEL_(sel))) { ORIG(sel)
      rbg_gHook(q, sel, ^BOOL(id me, id v, id e, id item) { if (rbg_upfront("ripple/resize edge", rbg_mixKind(item))) return NO; return ((BOOL(*)(id,SEL,id,id,id))o)(me, cs, v, e, item); }); } }
    { const char *sel = "timelineView:shouldSplitItem:atTime:"; if (class_getInstanceMethod(q, SEL_(sel))) { ORIG(sel)
      rbg_gHook(q, sel, ^BOOL(id me, id v, id item, void *p) { if (rbg_upfront("split", rbg_mixKind(item))) return NO; return ((BOOL(*)(id,SEL,id,id,void*))o)(me, cs, v, item, p); }); } }
    { const char *sel = "timelineView:shouldSetAnchorTime:inItem:"; if (class_getInstanceMethod(q, SEL_(sel))) { ORIG(sel)
      rbg_gHook(q, sel, ^BOOL(id me, id v, void *p, id item) { if (rbg_upfront("set anchor time", rbg_mixKind(item))) return NO; return ((BOOL(*)(id,SEL,id,void*,id))o)(me, cs, v, p, item); }); } }
    { const char *sel = "timelineView:shouldOpenClipTrimmerForItem:"; if (class_getInstanceMethod(q, SEL_(sel))) { ORIG(sel)
      rbg_gHook(q, sel, ^BOOL(id me, id v, id item) { if (rbg_upfront("clip trimmer", rbg_mixKind(item))) return NO; return ((BOOL(*)(id,SEL,id,id))o)(me, cs, v, item); }); } }
    { const char *sel = "timelineView:shouldMoveItems:byPlacingItem:inContainer:atIndex:atTime:"; if (class_getInstanceMethod(q, SEL_(sel))) { ORIG(sel)
      rbg_gHook(q, sel, ^BOOL(id me, id v, id items, id pl, id cont, unsigned long idx, CMTime t) { if (rbg_upfront("drag move", rbg_mixKind(items))) return NO; return ((BOOL(*)(id,SEL,id,id,id,id,unsigned long,CMTime))o)(me, cs, v, items, pl, cont, idx, t); }); } }
    { const char *sel = "timelineView:shouldAnchorItems:inContainer:byAnchoringItem:inLane:atTime:"; if (class_getInstanceMethod(q, SEL_(sel))) { ORIG(sel)
      rbg_gHook(q, sel, ^BOOL(id me, id v, id items, id cont, id by, id lane, CMTime t) { if (rbg_upfront("drag connect", rbg_mixKind(items))) return NO; return ((BOOL(*)(id,SEL,id,id,id,id,id,CMTime))o)(me, cs, v, items, cont, by, lane, t); }); } }
    { const char *sel = "shouldTrimEdge:edgeType:ofEdits:adjacentEdits:byTimeOffset:withCommand:movementType:"; if (class_getInstanceMethod(q, SEL_(sel))) { ORIG(sel)
      rbg_gHook(q, sel, ^BOOL(id me, id e, int et, id edits, id adj, void *p, int cmd, int mv) { if (rbg_upfront("trim edge (module)", MAX(rbg_mixKind(edits), rbg_mixKind(adj)))) return NO; return ((BOOL(*)(id,SEL,id,int,id,id,void*,int,int))o)(me, cs, e, et, edits, adj, p, cmd, mv); }); } }
    rb_log(@"guard: gesture guards installed");
}
// range removal (range-selection delete): remove only the normal clips' parts; only mixes = beep, nothing
static IMP gO_rr1, gO_rr2, gO_orr1, gO_orr2;
static id rbg_filterRanges(id r, BOOL *any) {
    if (!r || gOwnEdit || !gEnabled) return r; if (![r isKindOfClass:[NSArray class]] && ![r isKindOfClass:[NSSet class]] && ![r isKindOfClass:[NSOrderedSet class]]) return r;
    NSMutableArray *keep = [NSMutableArray array]; BOOL a = NO; for (id k in r) { if (rbg_mixElem(k)) a = YES; else [keep addObject:k]; }
    if (!a) return r; *any = YES; if ([r isKindOfClass:[NSSet class]]) return [NSSet setWithArray:keep]; if ([r isKindOfClass:[NSOrderedSet class]]) return [NSOrderedSet orderedSetWithArray:keep]; return keep;
}
static void rbg_installRangeGuards(void) {
    Class q = objc_getClass("FFAnchoredSequence");
    Method m;
    if ((m = class_getInstanceMethod(q, SEL_("actionRemoveEditsForRanges:replaceWithGap:removeOperation:rootItem:error:"))) && !gO_rr1) { gO_rr1 = method_getImplementation(m);
      SpliceKit_setImplementation(q, m, imp_implementationWithBlock(^BOOL(id me, id r, BOOL gap, int op, id root, NSError **e) { BOOL a = NO; id f = rbg_filterRanges(r, &a); if (a) { rbg_refuse("range delete"); if (rbg_emptyish(f)) return YES; }
        return ((BOOL(*)(id,SEL,id,BOOL,int,id,NSError **))gO_rr1)(me, SEL_("actionRemoveEditsForRanges:replaceWithGap:removeOperation:rootItem:error:"), f, gap, op, root, e); })); }
    if ((m = class_getInstanceMethod(q, SEL_("actionRemoveEditsForRanges:replaceWithGap:removeOperation:rootItem:playhead:error:"))) && !gO_rr2) { gO_rr2 = method_getImplementation(m);
      SpliceKit_setImplementation(q, m, imp_implementationWithBlock(^BOOL(id me, id r, BOOL gap, int op, id root, void *ph, NSError **e) { BOOL a = NO; id f = rbg_filterRanges(r, &a); if (a) { rbg_refuse("range delete"); if (rbg_emptyish(f)) return YES; }
        return ((BOOL(*)(id,SEL,id,BOOL,int,id,void*,NSError **))gO_rr2)(me, SEL_("actionRemoveEditsForRanges:replaceWithGap:removeOperation:rootItem:playhead:error:"), f, gap, op, root, ph, e); })); }
    if ((m = class_getInstanceMethod(q, SEL_("operationRemoveEditsForRanges:rootItem:editMode:preserveTime:overwritePrep:preservePartialAudio:error:"))) && !gO_orr1) { gO_orr1 = method_getImplementation(m);
      SpliceKit_setImplementation(q, m, imp_implementationWithBlock(^BOOL(id me, id r, id root, int mode, BOOL a1, BOOL a2, BOOL a3, NSError **e) { BOOL a = NO; id f = rbg_filterRanges(r, &a); if (a) { rbg_refuse("range delete (op)"); if (rbg_emptyish(f)) return YES; }
        return ((BOOL(*)(id,SEL,id,id,int,BOOL,BOOL,BOOL,NSError **))gO_orr1)(me, SEL_("operationRemoveEditsForRanges:rootItem:editMode:preserveTime:overwritePrep:preservePartialAudio:error:"), f, root, mode, a1, a2, a3, e); })); }
    if ((m = class_getInstanceMethod(q, SEL_("operationRemoveEditsForRanges:rootItem:editMode:preserveTime:overwritePrep:preservePartialAudio:playhead:error:"))) && !gO_orr2) { gO_orr2 = method_getImplementation(m);
      SpliceKit_setImplementation(q, m, imp_implementationWithBlock(^BOOL(id me, id r, id root, int mode, BOOL a1, BOOL a2, BOOL a3, void *ph, NSError **e) { BOOL a = NO; id f = rbg_filterRanges(r, &a); if (a) { rbg_refuse("range delete (op)"); if (rbg_emptyish(f)) return YES; }
        return ((BOOL(*)(id,SEL,id,id,int,BOOL,BOOL,BOOL,void*,NSError **))gO_orr2)(me, SEL_("operationRemoveEditsForRanges:rootItem:editMode:preserveTime:overwritePrep:preservePartialAudio:playhead:error:"), f, root, mode, a1, a2, a3, ph, e); })); }
    rb_log(@"guard: range guards installed %d%d%d%d", gO_rr1 != 0, gO_rr2 != 0, gO_orr1 != 0, gO_orr2 != 0);
}
static NSString *rbg_upfrontCount(id s, SEL c) { return [NSString stringWithFormat:@"upfront=%d", gUpfront]; }
// test: call actionRemoveEditsForRanges with FigTimeRangeAndObject entries for the named clips (global range)
static NSString *rbg_rangeDelete(id s, SEL c, NSString *pid, NSString *names, double st, double du) { return RBM_ON_MAIN(({ NSString *r;
    if (![str(msg0(activeSequence(), "mediaIdentifier")) isEqual:pid]) r = @"REFUSED: wrong project";
    else { id root = rbm_root(); NSMutableArray *rs = [NSMutableArray array]; Class K = objc_getClass("FigTimeRangeAndObject");
        for (NSDictionary *d in rbg_allAnchored(root)) if ([[names componentsSeparatedByString:@","] containsObject:str(msg0(d[@"item"], "displayName"))])
            [rs addObject:((id(*)(id,SEL,CMTimeRange,id))objc_msgSend)(K, SEL_("rangeAndObjectWithRange:andObject:"), CMTimeRangeMake(CMTimeMakeWithSeconds(st, 24000), CMTimeMakeWithSeconds(du, 24000)), d[@"item"])];
        NSError *err = nil; @try { BOOL ok = ((BOOL(*)(id,SEL,id,BOOL,int,id,NSError **))objc_msgSend)(activeSequence(), SEL_("actionRemoveEditsForRanges:replaceWithGap:removeOperation:rootItem:error:"), rs, NO, 0, root, &err); r = [NSString stringWithFormat:@"n=%lu ok=%d err=%@", (unsigned long)rs.count, ok, err]; } @catch (id e) { r = [NSString stringWithFormat:@"exception %@", e]; } }
    r; })); }
static NSString *rbg_shouldProbe(id s, SEL c, NSString *pid, NSString *name) { return RBM_ON_MAIN(({ NSString *r;   // test: ask the module's gesture gates about a MIX clip only (never calls the original for normal clips)
    if (![str(msg0(activeSequence(), "mediaIdentifier")) isEqual:pid]) r = @"REFUSED: wrong project";
    else { id tl = activeTimeline(), root = rbm_root(), it = nil; for (NSDictionary *d in rbg_allAnchored(root)) if ([str(msg0(d[@"item"], "displayName")) isEqual:name]) it = d[@"item"];
        if (!it || !isBusClip(it)) r = @"not a mix clip, refusing to probe"; else { CMTime t = CMTimeMakeWithSeconds(1, 24000); NSMutableString *o = [NSMutableString string]; BOOL (*f)(id,SEL,...) = (void *)objc_msgSend;
          #define PRB(sel, ...) { SEL ss = SEL_(sel); if ([tl respondsToSelector:ss]) [o appendFormat:@"%s=%d ", sel, ((BOOL(*)(id,SEL,id,id,id,int,id,void*,int))objc_msgSend)(tl, ss, nil, nil, 0, it, &t, 0)]; }
          (void)f;
          { SEL s1 = SEL_("timelineView:shouldTrimEdge:trimType:ofItem:byTimeOffset:movementType:"); [o appendFormat:@"trim=%d ", ((BOOL(*)(id,SEL,id,id,int,id,void*,int))objc_msgSend)(tl, s1, nil, nil, 0, it, &t, 0)]; }
          { SEL s1 = SEL_("timelineView:shouldTrimEdge:trimType:edgeType:ofItems:byTimeOffset:movementType:"); [o appendFormat:@"trimItems=%d ", ((BOOL(*)(id,SEL,id,id,int,int,id,void*,int))objc_msgSend)(tl, s1, nil, nil, 0, 0, @[it], &t, 0)]; }
          { SEL s1 = SEL_("timelineView:shouldRollEdge:edgeType:ofItem:adjacentItem:"); [o appendFormat:@"roll=%d ", ((BOOL(*)(id,SEL,id,id,int,id,id))objc_msgSend)(tl, s1, nil, nil, 0, it, nil)]; }
          { SEL s1 = SEL_("timelineView:shouldRippleEdge:ofItem:"); [o appendFormat:@"ripple=%d ", ((BOOL(*)(id,SEL,id,id,id))objc_msgSend)(tl, s1, nil, nil, it)]; }
          { SEL s1 = SEL_("timelineView:shouldResizeEdge:ofItem:"); [o appendFormat:@"resize=%d ", ((BOOL(*)(id,SEL,id,id,id))objc_msgSend)(tl, s1, nil, nil, it)]; }
          { SEL s1 = SEL_("timelineView:shouldSplitItem:atTime:"); [o appendFormat:@"split=%d ", ((BOOL(*)(id,SEL,id,id,void*))objc_msgSend)(tl, s1, nil, it, &t)]; }
          { SEL s1 = SEL_("timelineView:shouldOpenClipTrimmerForItem:"); [o appendFormat:@"trimmer=%d ", ((BOOL(*)(id,SEL,id,id))objc_msgSend)(tl, s1, nil, it)]; }
          { SEL s1 = SEL_("timelineView:shouldMoveItems:byPlacingItem:inContainer:atIndex:atTime:"); [o appendFormat:@"move=%d ", ((BOOL(*)(id,SEL,id,id,id,id,unsigned long,CMTime))objc_msgSend)(tl, s1, nil, @[it], it, nil, 0, t)]; }
          { SEL s1 = SEL_("timelineView:shouldAnchorItems:inContainer:byAnchoringItem:inLane:atTime:"); [o appendFormat:@"anchor=%d ", ((BOOL(*)(id,SEL,id,id,id,id,id,CMTime))objc_msgSend)(tl, s1, nil, @[it], nil, nil, nil, t)]; }
          { SEL s1 = SEL_("shouldTrimEdge:edgeType:ofEdits:adjacentEdits:byTimeOffset:withCommand:movementType:"); [o appendFormat:@"moduleTrim=%d ", ((BOOL(*)(id,SEL,id,int,id,id,void*,int,int))objc_msgSend)(tl, s1, nil, 0, @[it], nil, &t, 0, 0)]; }
          r = o; } }
    r; })); }
static BOOL rbg_allMix(id a, id b) { int ka = rbg_mixKind(a), kb = rbg_mixKind(b); BOOL ea = !a || rbg_emptyish(a), eb = !b || rbg_emptyish(b); return (ka == 1 || kb == 1) && (ka == 1 || ea) && (kb == 1 || eb); }

// ================= v261: handler-level up-front block (real mouse trim / slip) + model backstop =================
static BOOL rbg_handlerMix(id me) { @try { return rbg_mixElem(msg0(me, "draggedItem")) || rbg_mixElem(msg0(me, "clickedItem")); } @catch (id e) { return NO; } }
static BOOL rbg_ownsMethod(Class c, const char *sel) { unsigned n = 0; Method *ms = class_copyMethodList(c, &n); BOOL r = NO; for (unsigned i = 0; i < n; i++) if (!strcmp(sel_getName(method_getName(ms[i])), sel)) r = YES; free(ms); return r; }
static NSMutableSet *gHandGuarded;
static void rbg_installHandlerGuards(void) {
    if (!gHandGuarded) gHandGuarded = [NSMutableSet set];
    for (NSString *cn in @[@"TLKDragEdgesHandler", @"TLKSlipSlideHandler"]) { Class q = objc_getClass(cn.UTF8String); if (!q) continue;
        { const char *sel = "enterRollover:"; NSString *k = [cn stringByAppendingString:@"|enterRollover:"]; if (rbg_ownsMethod(q, sel) && ![gHandGuarded containsObject:k]) { [gHandGuarded addObject:k]; Method m = class_getInstanceMethod(q, SEL_(sel)); IMP o = method_getImplementation(m);
          SpliceKit_setImplementation(q, m, imp_implementationWithBlock(^BOOL(id me, id ctx) { BOOL r = ((BOOL(*)(id,SEL,id))o)(me, SEL_("enterRollover:"), ctx); if (r && gEnabled && !gOwnEdit && rbg_handlerMix(me)) { gUpfront++; return NO; } return r; })); } }
        { const char *sel = "startTracking:"; NSString *k = [cn stringByAppendingString:@"|startTracking:"]; if (rbg_ownsMethod(q, sel) && ![gHandGuarded containsObject:k]) { [gHandGuarded addObject:k]; Method m = class_getInstanceMethod(q, SEL_(sel)); IMP o = method_getImplementation(m);
          SpliceKit_setImplementation(q, m, imp_implementationWithBlock(^BOOL(id me, id ctx) { if (gEnabled && !gOwnEdit && rbg_handlerMix(me)) { gUpfront++; rb_log(@"guard: blocked up front: %s startTracking on mix", class_getName(object_getClass(me))); return NO; } return ((BOOL(*)(id,SEL,id))o)(me, SEL_("startTracking:"), ctx); })); } }
        { const char *sel = "cursorAtPoint:dispatcher:"; NSString *k = [cn stringByAppendingString:@"|cursorAtPoint:dispatcher:"]; if (rbg_ownsMethod(q, sel) && ![gHandGuarded containsObject:k]) { [gHandGuarded addObject:k]; Method m = class_getInstanceMethod(q, SEL_(sel)); IMP o = method_getImplementation(m);
          SpliceKit_setImplementation(q, m, imp_implementationWithBlock(^id(id me, CGPoint pt, id d) { if (gEnabled && !gOwnEdit && rbg_handlerMix(me)) return [NSCursor arrowCursor]; return ((id(*)(id,SEL,CGPoint,id))o)(me, SEL_("cursorAtPoint:dispatcher:"), pt, d); })); } }
    }
    // model backstop: refuse a trim whose edits are ALL mix clips (live preview path of the mouse trim / slip)
    Class sq = objc_getClass("FFAnchoredSequence");
    { const char *sel = "operationTrimEdit:endEdits:edgeType:byDelta:trimCommand:temporalResolutionMode:animationHint:error:"; Method m = class_getInstanceMethod(sq, SEL_(sel)); NSString *k = @"seq|op84"; if (m && ![gHandGuarded containsObject:k]) { [gHandGuarded addObject:k]; IMP o = method_getImplementation(m);
      SpliceKit_setImplementation(sq, m, imp_implementationWithBlock(^BOOL(id me, id st, id en, int edge, CMTime d, int cmd, int mode, id hint, NSError **e) { if (rbg_allMix(st, en)) { gUpfront++; rb_log(@"guard: blocked trim operation on mix clip(s)"); return YES; } return ((BOOL(*)(id,SEL,id,id,int,CMTime,int,int,id,NSError **))o)(me, SEL_("operationTrimEdit:endEdits:edgeType:byDelta:trimCommand:temporalResolutionMode:animationHint:error:"), st, en, edge, d, cmd, mode, hint, e); })); } }
    { const char *sel = "operationTrimEdit:endEdits:edgeType:byDelta:trimCommand:trimFlags:temporalResolutionMode:animationHint:error:"; Method m = class_getInstanceMethod(sq, SEL_(sel)); NSString *k = @"seq|op88"; if (m && ![gHandGuarded containsObject:k]) { [gHandGuarded addObject:k]; IMP o = method_getImplementation(m);
      SpliceKit_setImplementation(sq, m, imp_implementationWithBlock(^BOOL(id me, id st, id en, int edge, CMTime d, int cmd, int fl, int mode, id hint, NSError **e) { if (rbg_allMix(st, en)) { gUpfront++; rb_log(@"guard: blocked trim operation on mix clip(s)"); return YES; } return ((BOOL(*)(id,SEL,id,id,int,CMTime,int,int,int,id,NSError **))o)(me, SEL_("operationTrimEdit:endEdits:edgeType:byDelta:trimCommand:trimFlags:temporalResolutionMode:animationHint:error:"), st, en, edge, d, cmd, fl, mode, hint, e); })); } }
    { const char *sel = "_operationTrimEdit:endEdits:edgeType:byDelta:temporalResolutionMode:trimCommand:trimFlags:error:"; Method m = class_getInstanceMethod(sq, SEL_(sel)); NSString *k = @"seq|op80"; if (m && ![gHandGuarded containsObject:k]) { [gHandGuarded addObject:k]; IMP o = method_getImplementation(m);
      SpliceKit_setImplementation(sq, m, imp_implementationWithBlock(^BOOL(id me, id st, id en, int edge, CMTime d, int mode, int cmd, int fl, NSError **e) { if (rbg_allMix(st, en)) { gUpfront++; rb_log(@"guard: blocked trim operation on mix clip(s)"); return YES; } return ((BOOL(*)(id,SEL,id,id,int,CMTime,int,int,int,NSError **))o)(me, SEL_("_operationTrimEdit:endEdits:edgeType:byDelta:temporalResolutionMode:trimCommand:trimFlags:error:"), st, en, edge, d, mode, cmd, fl, e); })); } }
    rb_log(@"guard: handler + trim-operation guards installed");
}
// test: set the handler's dragged item to the named mix and ask the guarded entry points (original never reached for a mix)
static NSString *rbg_handlerProbe(id s, SEL c, NSString *pid, NSString *name) { return RBM_ON_MAIN(({ NSString *r;
    if (![str(msg0(activeSequence(), "mediaIdentifier")) isEqual:pid]) r = @"REFUSED: wrong project";
    else { id it = nil; for (NSDictionary *d in rbg_allAnchored(rbm_root())) if ([str(msg0(d[@"item"], "displayName")) isEqual:name]) it = d[@"item"];
        if (!it || !isBusClip(it)) r = @"not a mix clip, refusing to probe"; else { NSMutableString *o = [NSMutableString string];
            for (NSString *cn in @[@"TLKDragEdgesHandler", @"TLKSlipSlideHandler"]) { Class K = objc_getClass(cn.UTF8String); id h = [K alloc];   /* no init: designated initializer needs a dispatcher */
                ((void(*)(id,SEL,id))objc_msgSend)(h, SEL_("setDraggedItem:"), it);
                BOOL st = ((BOOL(*)(id,SEL,id))objc_msgSend)(h, SEL_("startTracking:"), nil);
                id cur = ((id(*)(id,SEL,CGPoint,id))objc_msgSend)(h, SEL_("cursorAtPoint:dispatcher:"), CGPointMake(0, 0), nil);
                [o appendFormat:@"%@ startTracking=%d cursor=%@ | ", cn, st, [cur class]]; }
            NSError *err = nil; BOOL ok = ((BOOL(*)(id,SEL,id,id,int,CMTime,int,int,id,NSError **))objc_msgSend)(activeSequence(), SEL_("operationTrimEdit:endEdits:edgeType:byDelta:trimCommand:temporalResolutionMode:animationHint:error:"), nil, @[it], 0, CMTimeMake(1, 24), 3, 1, nil, &err);
            [o appendFormat:@"operationTrimEdit=%d err=%@", ok, err]; r = o; } }
    r; })); }
static NSString *rbg_trimAct(id s, SEL c, NSString *pid, NSString *name, double sec) { return RBM_ON_MAIN(({ NSString *r;   // test: model trim of a clip's END edge by sec (negative = shorter), like the mouse trim
    if (![str(msg0(activeSequence(), "mediaIdentifier")) isEqual:pid]) r = @"REFUSED: wrong project";
    else { id it = nil; for (NSDictionary *d in rbg_allAnchored(rbm_root())) if ([str(msg0(d[@"item"], "displayName")) isEqual:name]) it = d[@"item"];
        if (!it) r = @"not found"; else { NSError *err = nil; @try { BOOL ok = ((BOOL(*)(id,SEL,id,id,int,CMTime,int,int,id,NSError **))objc_msgSend)(activeSequence(), SEL_("actionTrimEdit:endEdits:edgeType:byDelta:trimCommand:temporalResolutionMode:animationHint:error:"), nil, @[it], 0, CMTimeMakeWithSeconds(sec, 24000), 3, 1, nil, &err); r = [NSString stringWithFormat:@"ok=%d err=%@", ok, err]; } @catch (id e) { r = [NSString stringWithFormat:@"exception %@", e]; } } }
    r; })); }
static NSString *rbg_tlCall(id s, SEL c, NSString *name) {      // test helper: call a no-argument-but-sender action on the timeline module (nil sender)
    return RBM_ON_MAIN(({ id tl = activeTimeline(); SEL sel = NSSelectorFromString(name); NSString *r;
        if ([tl respondsToSelector:sel]) { @try { ((void(*)(id,SEL,id))objc_msgSend)(tl, sel, nil); r = @"called"; } @catch (id e) { r = [NSString stringWithFormat:@"exception %@", e]; } } else r = @"no such selector";
        r; }));
}
static void rbg_installStackProbe(Class meta);
static void rbt_register(Class meta);
static void rbg_installProbes2(Class meta) { rbt_register(meta); class_replaceMethod(meta, SEL_("rb_g_tl:"), (IMP)rbg_tlCall, "@@:@"); rbg_installStackProbe(meta); }
// ---- stack probe: which FFAnchoredSequence action does an edit end in? (test only; rb_g_stackProbe:YES) ----
static IMP gO_endEd; static BOOL gStackProbe;
static BOOL rbg_endEd(id self, SEL c, BOOL a, BOOL b, id o, BOOL u, NSError **e) {
    if (gStackProbe) { NSMutableArray *m = [NSMutableArray array]; for (NSString *x in [NSThread callStackSymbols]) { NSRange r = [x rangeOfString:@"-["]; if (r.location != NSNotFound) [m addObject:[x substringFromIndex:r.location]]; }
        rb_log(@"stackprobe endEditing: %@", [[m subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)14, m.count))] componentsJoinedByString:@" <- "]); }
    return ((BOOL(*)(id,SEL,BOOL,BOOL,id,BOOL,NSError **))gO_endEd)(self, c, a, b, o, u, e);
}
static void rbg_setStackProbe(id s, SEL c, BOOL on) { gStackProbe = on; }
static void rbg_installStackProbe(Class meta) {
    class_replaceMethod(meta, SEL_("rb_g_stackProbe:"), (IMP)rbg_setStackProbe, "v@:B");
    Method m = class_getInstanceMethod(objc_getClass("FFAnchoredSequence"), SEL_("_actionEndEditing:markSequenceModified:originalObject:updateModDate:error:"));
    if (m && !gO_endEd) { gO_endEd = method_getImplementation(m); SpliceKit_setImplementation(objc_getClass("FFAnchoredSequence"), m, (IMP)rbg_endEd); }
}

// ---- module-level commands that read the selection themselves (Trim to Playhead, Extend Edit, Lift, Detach, Retime...) ----
// Mix clips are taken out of the selection first; a selection holding only mix clips makes the command a no-op.
static BOOL rbg_prepareSelection(id self, const char *what) {      // YES = go on, NO = refuse
    if (gOwnEdit || !gEnabled) return YES;
    @try {
        if (![self respondsToSelector:SEL_("selectedItems")]) return YES;
        id sel = msg0(self, "selectedItems"); BOOL any = NO; id f = rbg_filterAny(sel, &any);
        if (!any) return YES;
        if (rbg_emptyish(f)) { rbg_refuse(what); return NO; }
        // v272: an EDGE selection (keyboard trim with , . / extend / nudge) and every nudge command: never rewrite the selection (that made TLK's key path throw);
        // a mixed selection goes through and the model guards (actionTrimEdit / nudge / setEdits ... filter the mix clips) take care of the mix.
        BOOL edges = bool0(self, "leftEdgeSelected") || bool0(self, "rightEdgeSelected");
        if (edges || !strncmp(what, "nudge", 5)) { rb_log(@"guard: %s with a mixed selection (edges=%d): selection left alone, model guards filter", what, edges); return YES; }
        rbg_refuse(what);   // counted: mix clips dropped from a mixed selection
        ((void(*)(id,SEL,id))objc_msgSend)(self, SEL_("setSelectedItems:"), [f isKindOfClass:[NSArray class]] ? f : [f allObjects]);
    } @catch (id e) { rb_log(@"guard selection exception %@", e); }
    return YES;
}
static NSMutableSet *gSelGuarded;
static void rbg_installSelectionGuards(void) {
    Class q = objc_getClass("FFAnchoredTimelineModule"); if (!q) return;
    if (!gSelGuarded) gSelGuarded = [NSMutableSet set];
    NSMutableArray *names = [NSMutableArray arrayWithObjects:@"extendEdit:", @"extendNextItem:", @"extendPreviousItem:", @"extendOverNextClip:", @"liftFromSpine:", @"detachAudio:", @"trimToPlayhead:", @"breakApartClipItems:", @"createCompoundClip:", @"collapseToConnectedStoryline:", @"collapseToSpine:", @"createAnchoredSpine:", @"createReferencedClip:", nil];
    unsigned n = 0; Method *ms = class_copyMethodList(q, &n);
    for (unsigned i = 0; i < n; i++) { NSString *s = NSStringFromSelector(method_getName(ms[i])); const char *te = method_getTypeEncoding(ms[i]);
        if (([s hasPrefix:@"retime"] || ([s hasPrefix:@"nudge"] && ![s hasPrefix:@"nudgeMarker"] && ![s isEqual:@"nudgeKeyup:"])) && [s hasSuffix:@":"] && [s componentsSeparatedByString:@":"].count == 2 && te && strstr(te, "v24@0:8@16")) [names addObject:s]; }
    free(ms);
    for (NSString *nm in names) {
        SEL sel = NSSelectorFromString(nm); Method m = class_getInstanceMethod(q, sel);
        if (!m || [gSelGuarded containsObject:nm] || !strstr(method_getTypeEncoding(m), "v24@0:8@16")) continue;
        [gSelGuarded addObject:nm];
        IMP orig = method_getImplementation(m); const char *what = strdup(nm.UTF8String);
        SpliceKit_setImplementation(q, m, imp_implementationWithBlock(^(id me, id sender) { if (!rbg_prepareSelection(me, what)) return; ((void(*)(id,SEL,id))orig)(me, sel, sender); }));
    }
    { SEL sel = SEL_("actionTrimEdgeAtPlayhead:"); Method m = class_getInstanceMethod(q, sel);
      if (m && ![gSelGuarded containsObject:@"actionTrimEdgeAtPlayhead:"]) { [gSelGuarded addObject:@"actionTrimEdgeAtPlayhead:"]; IMP orig = method_getImplementation(m);
        SpliceKit_setImplementation(q, m, imp_implementationWithBlock(^(id me, int edge) { if (!rbg_prepareSelection(me, "trim at playhead")) return; ((void(*)(id,SEL,int))orig)(me, sel, edge); })); } }
    { SEL sel = SEL_("actionExtendEditToPlayhead"); Method m = class_getInstanceMethod(q, sel);
      if (m && ![gSelGuarded containsObject:@"actionExtendEditToPlayhead"]) { [gSelGuarded addObject:@"actionExtendEditToPlayhead"]; IMP orig = method_getImplementation(m);
        SpliceKit_setImplementation(q, m, imp_implementationWithBlock(^(id me) { if (!rbg_prepareSelection(me, "extend edit")) return; ((void(*)(id,SEL))orig)(me, sel); })); } }
    { SEL sel = SEL_("applyRetimeSetRate:"); Method m = class_getInstanceMethod(q, sel);
      if (m && ![gSelGuarded containsObject:@"applyRetimeSetRate:"]) { [gSelGuarded addObject:@"applyRetimeSetRate:"]; IMP orig = method_getImplementation(m);
        SpliceKit_setImplementation(q, m, imp_implementationWithBlock(^(id me, double r) { if (!rbg_prepareSelection(me, "retime")) return; ((void(*)(id,SEL,double))orig)(me, sel, r); })); } }
    rb_log(@"guard: selection guards on %lu commands", (unsigned long)gSelGuarded.count);
}
