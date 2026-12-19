// RoleBusSingle (2026-11-30): the second mixing style, "Single Window" (Marcus Moore, "Roles Redux: Part Deux"). Splices > Role Bus > Mixing Style; "Standard" is the default and is
// unchanged: every branch in the other files is behind rbsw_on(). NSUserDefaults RBMixingStyle = "single" | anything else.
//   * Focus: role mixes and Master Mix never minimize (RoleBusMinimize.m); clips and subrole mixes follow FCP's Focus.
//   * Show Role Mixes: the Master Mix lane is focused (all mixes full, all clips minimized); Hide puts back the focus from before Show (as in Standard). Clips are never hidden by Show.
//   * Subrole mixes are OFF until their Roles-row button turns them on (per project: ui.swShown, reset by every Show). Option-click on the Role Mixes button = all on / all off; role mixes stay.
//   * Role mixes hidden by their row button: ui.swHidden. Standard's own list (ui.hiddenSubs, ui.subsView) is never touched.
static int gSWOn = -1;
static BOOL rbsw_on(void) { if (gSWOn < 0) gSWOn = [[[NSUserDefaults standardUserDefaults] stringForKey:@"RBMixingStyle"] isEqual:@"single"] ? 1 : 0; return gSWOn == 1; }
static NSArray *rbsw_list(NSString *k, NSString *name) { id a = k ? rbui_state(k)[name] : nil; return [a isKindOfClass:[NSArray class]] ? a : @[]; }
// not cached: built from the cached subRoleMap, so a subrole that just appeared is off from its first frame
static NSSet *rbsw_hiddenSet(id root) {
    NSString *k = root ? seqKeyOf(root) : nil; if (!k) return [NSSet set];
    NSMutableSet *s = [NSMutableSet set]; NSArray *shown = rbsw_list(k, @"swShown");
    for (NSString *u in subRoleMap(root)) if (![shown containsObject:u]) [s addObject:u];
    [s addObjectsFromArray:rbsw_list(k, @"swHidden")]; return s;
}
static NSString *rbsw_mainOf(id root, NSString *uid) { return (root && uid) ? subRoleMap(root)[uid][@"main"] : nil; }      // nil = not a subrole
static BOOL rbsw_subVisible(id root, NSString *uid) { NSString *mu = rbsw_mainOf(root, uid); return mu && rbsm_expanded(mu) && [rbsw_list(seqKeyOf(root), @"swShown") containsObject:uid]; }
static BOOL rbsw_anySub(id root) { for (NSString *u in subRoleMap(root)) if (rbsw_subVisible(root, u)) return YES; return NO; }
static NSArray *rbsw_subKeys(id root) { NSMutableArray *a = [NSMutableArray array]; NSDictionary *m = subRoleMap(root); for (NSString *u in rbui_tileKeys(root)) if (m[u]) [a addObject:u]; return a; }
static void rbsw_set(NSString *k, NSString *name, NSArray *a) { NSMutableDictionary *s = rbui_state(k); if (a.count) s[name] = [a copy]; else [s removeObjectForKey:name]; }
static void rbsw_prepareShow(id root) {      // every Show starts with all subrole mixes off and all role mixes on
    NSString *k = root ? seqKeyOf(root) : nil; if (!k || (!rbsw_list(k, @"swShown").count && !rbsw_list(k, @"swHidden").count)) return;
    rbsw_set(k, @"swShown", nil); rbsw_set(k, @"swHidden", nil); gUIVer++; rbui_save(k); rb_log(@"single: subrole mixes off, role mixes on");
}
// the new state is written first (nothing drawn), then the roles that must split are expanded in ONE FCP transaction, which draws both (same order as the Standard view switch)
typedef NS_ENUM(NSInteger, RBSwitchResult) { RBSwitchRefused, RBSwitchPartial, RBSwitchCommitted };
static RBSwitchResult rbsw_commit(id root, NSArray *shown, NSArray *hidden, NSArray *turnedOn, BOOL collapse, NSString *why) {
    NSString *k = seqKeyOf(root); if (!rbfm_same(root, k) || rb_showBlocked(root)) return RBSwitchRefused;
    gSMExpandedAt = 0;
    __block BOOL saved = NO; NSMutableSet *mains = [NSMutableSet set];
    for (NSString *u in turnedOn) { NSString *mu = rbsw_mainOf(root, u); if (mu && !rbsm_expanded(mu)) [mains addObject:mu]; }      // only the roles of the mixes turned on by this click
    gSelFreeze++;
    @try {
        rbsel_keep(^NSString *{
            if (!rbfm_same(root, k) || rb_showBlocked(root)) return @"Project changed";
            NSMutableDictionary *ui = rbui_state(k);
            if (shown.count) ui[@"swShown"] = [shown copy]; else [ui removeObjectForKey:@"swShown"];
            if (hidden.count) ui[@"swHidden"] = [hidden copy]; else [ui removeObjectForKey:@"swHidden"];
            if (!rbfm_same(root, k) || !rbui_save(k)) return @"Layout not saved";
            saved = YES; gUIVer++;
            if (!rbfm_same(root, k)) return @"Project changed";
            rbod_txIf((shown.count && rbod_subsTooLow(root)) || mains.count > 0 || collapse, why, ^{      /* 2026-12-13: lanes, lane repair and the filter in ONE redraw */
                if (!rbfm_same(root, k)) return;
                if (mains.count) rbln_tx(^{ if (!rbfm_same(root, k)) return; gUIExpandOnly = mains; @try { rbui_expandDialogue(); } @finally { gUIExpandOnly = nil; } });
                else if (collapse) rbln_tx(^{ rbui_collapseSubroles(why); });
                if (shown.count && rbfm_same(root, k)) @try { rbl_repair(root); } @catch (id e) {} });      // an expanded role's subrole mix belongs in the top lane of its own lane group
            if (rbfm_same(root, k)) rbui_applyFilter(why);
            return @""; });
    } @finally { gSelFreeze--; }
    if (!saved) return RBSwitchRefused;
    gRBGen++; gSMExpandedAt = 0;
    @try {
        if (!rbfm_same(root, k) || !rbui_state(k) || ![shown isEqual:rbsw_list(k, @"swShown")] ||
            ![hidden isEqual:rbsw_list(k, @"swHidden")]) return RBSwitchPartial;
        id mgr = rbl2_laneMgr();
        NSDictionary *lanes = rbfm_lanes(mgr);
        if (!lanes) return RBSwitchPartial;
        for (NSString *uid in turnedOn)
            if (!lanes[uid] || !rbsw_subVisible(root, uid)) return RBSwitchPartial;
        id pref = [[NSUserDefaults standardUserDefaults] objectForKey:@"RBCollapseOnShow"];
        if (collapse && (!pref || [pref boolValue]) && rbsm_expandedMains().count) return RBSwitchPartial;
        if (!rbfm_same(root, k) || mgr != rbl2_laneMgr()) return RBSwitchPartial;
    } @catch (id e) { return RBSwitchPartial; }
    rb_log(@"single: %@ -> %lu subrole mix(es) on, %lu role mix(es) hidden, %lu role(s) expanded", why, (unsigned long)shown.count, (unsigned long)hidden.count, (unsigned long)mains.count);
    return RBSwitchCommitted;
}
// Roles-row button. mode 0 click, 1 Option (only this one; again = all), 2 Command (all off / all on). A subrole button only ever changes subrole mixes, a role button only role mixes.
static void rbsw_tile(NSString *uid, int mode) {
    id root = rbm_root(); NSString *k = root ? seqKeyOf(root) : nil; if (!k || !uid || [uid isEqual:kMasterUID]) return;
    NSArray *shown0 = rbsw_list(k, @"swShown"), *hidden0 = rbsw_list(k, @"swHidden");
    if (rbsw_mainOf(root, uid)) {
        NSArray *all = rbsw_subKeys(root); NSMutableArray *vis = [NSMutableArray array]; for (NSString *u in all) if (rbsw_subVisible(root, u)) [vis addObject:u];
        NSMutableArray *a = [shown0 mutableCopy]; BOOL v = [vis containsObject:uid];
        if (mode == 1) a = [(v && vis.count == 1 ? all : @[uid]) mutableCopy];
        else if (mode == 2) a = [(vis.count ? @[] : all) mutableCopy];
        else if (v) [a removeObject:uid]; else if (![a containsObject:uid]) [a addObject:uid];
        rbsw_commit(root, a, hidden0, mode ? a : (v ? @[] : @[uid]), NO, mode == 1 ? @"option-click on a subrole button" : mode == 2 ? @"command-click on a subrole button" : @"subrole button");
    } else {
        NSMutableArray *all = [NSMutableArray array]; for (NSString *u in rbui_tileKeys(root)) if (!rbsw_mainOf(root, u)) [all addObject:u];
        NSMutableArray *vis = [all mutableCopy]; [vis removeObjectsInArray:hidden0]; NSMutableArray *h = [hidden0 mutableCopy]; BOOL v = [vis containsObject:uid];
        if (mode == 1) { if (v && vis.count == 1) h = [NSMutableArray array]; else { h = [all mutableCopy]; [h removeObject:uid]; } }
        else if (mode == 2) h = vis.count ? [all mutableCopy] : [NSMutableArray array];
        else if (v) [h addObject:uid]; else [h removeObject:uid];
        NSString *kk = k; rbsw_set(kk, @"swHidden", h); gUIVer++; rbui_save(kk); rb_log(@"single: role button, %lu role mix(es) hidden", (unsigned long)h.count); rbui_applyFilter(@"role button");
    }
}
// Option-click on the Role Mixes button while the mixes are shown: every subrole mix on (roles expanded) / off (roles collapsed). Role mixes and the focus stay.
static NSString *rbsw_optSwitch(id root) {
    gSMExpandedAt = 0;
    BOOL on = !rbsw_anySub(root);
    NSArray *subs = on ? rbsw_subKeys(root) : @[];
    if (!subRoleMap(root) || (on && !subs.count)) return @"No subrole mixes available to switch.";
    RBSwitchResult result = rbsw_commit(root, subs, rbsw_list(seqKeyOf(root), @"swHidden"), subs, !on,
        on ? @"all subrole mixes on" : @"all subrole mixes off");
    if (result == RBSwitchRefused) return @"Layout switch refused. Could not save the project settings.";
    if (result == RBSwitchPartial) return @"Settings saved. Could not confirm the lane layout. Check the project.";
    return on ? @"subrole mixes on" : @"subrole mixes off";
}
static NSString *rbsw_optShow(id root) {      // Option-click while the mixes are hidden: Show with every subrole mix on
    NSString *key = seqKeyOf(root);
    if (!rbfm_same(root, key)) return @"Project changed before Show.";
    gRBFNoFocus = YES; NSString *r = nil; @try { r = doShowUser(); } @finally { gRBFNoFocus = NO; }
    if (!rbfm_shown(root, key, r)) return r;
    gRBGen++;
    NSArray *subs = rbsw_subKeys(root);
    RBSwitchResult result = rbfm_same(root, key) ? rbsw_commit(root, subs, @[], subs, NO, @"option show") : RBSwitchRefused;
    if (result == RBSwitchPartial) return @"Mixes shown and settings saved. Check the lane layout.";
    if (result == RBSwitchRefused)
        return @"Mixes shown, but the requested layout could not be saved.";
    return r;
}
// Master Mix lane (and its kids) focused, every other lane minimized: what a click on Master Mix's Focus button does
static int rbsw_focusMaster(void) {
    id mgr = rbl2_laneMgr(); NSMutableDictionary *m = [NSMutableDictionary dictionary]; BOOL found = NO;
    for (id L in rbo_childLanes(rbo_audioFolder())) { BOOL me = [rbfm_laneName(L) isEqual:@"Master Mix"]; if (me) found = YES; NSString *i = rbo_laneID(L); if (i) m[i] = @(me ? 2 : 1); for (id k in rbfm_kids(mgr, L)) { NSString *ki = rbo_laneID(k); if (ki) m[ki] = @(me ? 2 : 1); } }
    if (!found) { rb_log(@"single: no Master Mix lane, focus not set"); return 0; }
    return rbfm_put(m);
}
// 2026-12-07 (Brian: Music clips full height for a moment, then they drop): Show turned the Audio Lanes on and added the mixes in two animated FCP reloads, and the Master
// focus came ~0.7 s later. Before any of that every existing audio lane (and its kids) is minimized (Master Mix lane focused if it already exists), in one lane transaction,
// so the clips are thin in every frame that follows; the mixes never minimize (RoleBusMinimize.m). Returns NO when it changed nothing. defaults RBSWPreMinimize NO = off.

static BOOL rbsw_preMinimize(void) {
    id v = [[NSUserDefaults standardUserDefaults] objectForKey:@"RBSWPreMinimize"]; if (v && ![v boolValue]) return NO;
    id mgr = rbl2_laneMgr(), f = rbo_audioFolder(); if (!mgr || !f) return NO; int n = 0; gSWPreSaved = rbfm_snap();
    @try { ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("beginTransaction"));
        @try { for (id L in rbo_childLanes(f)) { int want = [rbfm_laneName(L) isEqual:@"Master Mix"] ? 2 : 1; NSMutableArray *all = [NSMutableArray arrayWithObject:L]; [all addObjectsFromArray:rbfm_kids(mgr, L)];
                for (id x in all) if (rbfm_mode(mgr, x) != want) { ((void(*)(id,SEL,int,id))objc_msgSend)(mgr, SEL_("setFocusedState:forOrganizedLane:"), want, x); n++; } } }
        @finally { ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("endTransaction")); }
        id p = n ? msg0(activeTimeline(), "storyPresentation") : nil; if ([p respondsToSelector:SEL_("persistLaneStatesToSequence")]) ((void(*)(id,SEL))objc_msgSend)(p, SEL_("persistLaneStatesToSequence"));
    } @catch (id e) { rb_log(@"single: pre-minimize exception %@", e); }
    rb_log(@"single: clips minimized before Show (%d lane(s) set)", n); return n > 0;
}
static void rbsw_preMinimizeUndo(void) { NSDictionary *b = gSWPreSaved; gSWPreSaved = nil; if (b) { int c = rbfm_put(b); rb_log(@"single: Show failed, focus put back (%d lane(s))", c); } }
// 1 s poll: Undo of Show (or an undo that takes the mixes away) leaves the Master focus behind: every clip minimized with no mix in sight. Put back the focus from before Show.
static void rbsw_poll(void) {
    static int seen; static __weak id last; id root = rbm_root(); if (!rbsw_on() || !root || rb_idleHere() || gOwnEdit || gEnforcing || rbui_mixesOn()) { seen = 0; return; }
    if (last != root) { last = root; seen = 0; }
    NSDictionary *s = rbfm_snap(), *n = rbfm_noMaster(s); BOOL min = NO; for (NSNumber *v in n.allValues) if (v.intValue == 1) min = YES;
    if (!min || rbfm_nFocused(n) || !rbfm_nFocused(s)) { seen = 0; return; }
    if (++seen < 2) return; seen = 0; BOOL had = [rbfm_read(root)[@"focusBefore"] isKindOfClass:[NSDictionary class]]; rb_log(@"single: the mixes are gone but Master Mix is still focused, putting the focus back");
    if (had) rbfm_onHide(root); else rbfm_put(@{});
}
// menu: switch the style; an open project with the mixes shown changes in place (no edit, no undo step)
static void rbsw_setStyle(BOOL single) {
    if (rbsw_on() == single) return; [[NSUserDefaults standardUserDefaults] setObject:single ? @"single" : @"standard" forKey:@"RBMixingStyle"];
    id root = rbm_root(); BOOL on = gEnabled && root && findBusClips(root).count; gSelFreeze++;
    @try {
        rbsel_keep(^NSString *{ gUIHold++; @try { gSWOn = single ? 1 : 0; gUIVer++; gRBGen++; if (on && single) { rbsw_prepareShow(root); rbui_setHideClips(NO); } } @finally { gUIHold--; }
            if (on) { if (single) rbsw_focusMaster(); else { NSDictionary *b = rbfm_read(root)[@"focusBefore"]; rbfm_put([b isKindOfClass:[NSDictionary class]] ? rbfm_noMaster(b) : @{}); 
                    // Standard comes back in the view it was left in: subrole view = roles expanded (else only Master Mix would be left), role view = subroles collapsed
                    BOOL sv = rbui_inSubsView(root); rbln_tx(^{ if (sv) rbui_expandDialogue(); else rbui_collapseSubroles(@"style switch"); }); }
                @try { rbl_repair(root); } @catch (id e) {}
                rbui_applyFilter(@"mixing style"); }
            return @""; });
    } @finally { gSelFreeze--; }
    rb_log(@"single: mixing style = %@", single ? @"Marcus Mode" : @"Parakeet Mode"); rbmn_mixTitleNow();
    if (on) dispatch_async(dispatch_get_main_queue(), ^{ @try { rbui_reloadKeepingAnchor([NSSet set]); } @catch (id e) {} });      // mix heights change with the style
}
// ---- probes ----
#ifdef ROLEBUS_TEST_ACCESSORS
static NSString *rbsw_pStyle(id s, SEL c, BOOL single) { return RBM_ON_MAIN(({ rbsw_setStyle(single); rbsw_on() ? @"single" : @"standard"; })); }
static NSString *rbsw_pState(id s, SEL c) { return RBM_ON_MAIN(({ id root = rbm_root(); NSString *k = root ? seqKeyOf(root) : nil; [NSString stringWithFormat:@"style=%@ swShown=%@ swHidden=%@ hiddenSet=%lu anySub=%d normalH=%.1f hFixed=%d appFixed=%d", rbsw_on() ? @"single" : @"standard", rbsw_list(k, @"swShown"), rbsw_list(k, @"swHidden"), (unsigned long)rbsw_hiddenSet(root).count, root ? rbsw_anySub(root) : -1, gMnNormalH, gMnHFixed, gMnAppFixed]; })); }
static void rbsw_registerTestAccessors(Class m) {
    class_replaceMethod(m, SEL_("rb_w_style:"), (IMP)rbsw_pStyle, "@@:B");
    class_replaceMethod(m, SEL_("rb_w_state"), (IMP)rbsw_pState, "@@:");
}
#endif
