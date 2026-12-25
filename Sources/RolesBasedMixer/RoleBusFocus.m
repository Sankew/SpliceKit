// RoleBusFocus (v325): focus memory for Show / Hide Role Mixes + "the visible selection never changes".
// Since 2026-11-29 Show never sets a focus of its own; see rbfm_onShow.
static NSString *rbfm_laneName(id L) { return str(msg0(L, "name")) ?: @""; }
static NSString *rbfm_current(void) {      // uid of the focused lane (a top-level role lane, or a subrole lane when only that one is focused), "" = none
    id mgr = rbl2_laneMgr(), f = rbo_audioFolder(); if (!mgr || !f) return @"";
    @try { for (id L in rbo_childLanes(f)) { int st = ((int(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("focusedStateForOrganizedLane:"), L); if (st != 2) continue;
        id kids = ((id(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("childLanesForOrganizedLane:"), L);
        for (id k in ([kids isKindOfClass:[NSArray class]] ? kids : @[])) if (((int(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("focusedStateForOrganizedLane:"), k) != 2) { for (id k2 in kids) if (((int(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("focusedStateForOrganizedLane:"), k2) == 2) return rbo_laneID(k2) ?: @""; }
        return rbo_laneID(L) ?: @""; } } @catch (id e) {}
    return @"";
}
static BOOL gFocusReload;
static NSString *rbfm_setReload(id s, SEL c, BOOL on) { gFocusReload = on; return @"ok"; }
static void rbfm_apply(NSString *uid) {      // "" clears the focus; otherwise like FCP: focused lane 2, every other lane 1
    id mgr = rbl2_laneMgr(), f = rbo_audioFolder(); if (!mgr || !f) return;
    @try {
        ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("beginTransaction"));
        @try {
            for (id L in rbo_childLanes(f)) { NSString *lid = rbo_laneID(L); id kids = ((id(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("childLanesForOrganizedLane:"), L); BOOL topHit = uid.length && [lid isEqual:uid], kidHit = NO;
                for (id k in ([kids isKindOfClass:[NSArray class]] ? kids : @[])) if (uid.length && [rbo_laneID(k) isEqual:uid]) kidHit = YES;
                for (id k in ([kids isKindOfClass:[NSArray class]] ? kids : @[])) { BOOL me = uid.length && [rbo_laneID(k) isEqual:uid]; ((void(*)(id,SEL,int,id))objc_msgSend)(mgr, SEL_("setFocusedState:forOrganizedLane:"), !uid.length ? 0 : ((topHit || me) ? 2 : 1), k); }
                ((void(*)(id,SEL,int,id))objc_msgSend)(mgr, SEL_("setFocusedState:forOrganizedLane:"), !uid.length ? 0 : ((topHit || kidHit) ? 2 : 1), L); }
        } @finally {
            ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("endTransaction"));
        }
    } @catch (id e) { rb_log(@"focus apply exception %@", e); }
    if (gFocusReload) { NSView *tv = rbl2_tv(); if ([tv respondsToSelector:SEL_("reloadData")]) ((void(*)(id,SEL))objc_msgSend)(tv, SEL_("reloadData")); }      // v340: the explicit reload is off by default (FCP relayouts itself; a reload rebuilds every layer and drops the selection highlight for a moment)
}
static NSString *rbfm_masterLaneUID(void) { id f = rbo_audioFolder(); for (id L in rbo_childLanes(f)) if ([rbfm_laneName(L) isEqual:@"Master Mix"]) return rbo_laneID(L); return nil; }
// store (plist key "focus" = { before, atHide })
static NSDictionary *rbfm_read(id root) { NSString *k = root ? seqKeyOf(root) : nil; id f = k ? [NSDictionary dictionaryWithContentsOfFile:storePath(k)] : nil; id d = [f isKindOfClass:[NSDictionary class]] ? f[@"focus"] : nil; return [d isKindOfClass:[NSDictionary class]] ? d : @{}; }
static BOOL rbfm_write(id root, NSDictionary *before, NSDictionary *d) {
    NSString *key = seqKeyOf(root);
    if (!key || root != rbm_root() || !d || !before) return NO;
    NSMutableDictionary *file = rb_storeForUpdate(key, seqNameOf(root));
    if (!file || [file[@"native"] boolValue] || ![before isEqual:(file[@"focus"] ?: @{})]) return NO;
    NSString *dir = key.stringByDeletingLastPathComponent;
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:dir] && ![fm createDirectoryAtPath:dir withIntermediateDirectories:NO attributes:nil error:nil]) return NO;
    file[@"focus"] = d;
    return root == rbm_root() && [key isEqual:seqKeyOf(root)] && rb_saveUpdate(key, file) &&
        root == rbm_root() && [key isEqual:seqKeyOf(root)] && [d isEqual:rbfm_read(root)];
}
// 2026-11-29 (Brian: "true functionality of the focus buttons", FCP's own paradigm): Show no longer focuses Master Mix. The focus of the timeline is FCP's state and stays what it is:
// none before Show = none after; a focus that was on before Show stays on, and the NEW lanes (Master Mix, "<Role> Mix" subroles) get the mode FCP gives every lane outside / inside that focus
// (1 = minimized, 2 = focused; -[FFStoryTimelinePresentation setFocusedState:forLanes:extendFocus:]). Several lanes can be focused (FCP's extend-focus click), so every lane's mode is remembered.
// Hide puts back the focus from before Show, like the lane layout (rbln_restore).
static BOOL gRBFNoFocus;      // set for an Option-click Show (subrole-mixes view)
      // lane uid -> focus mode, read at the start of a user Show
static int rbfm_mode(id mgr, id L) { return ((int(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("focusedStateForOrganizedLane:"), L); }
static NSArray *rbfm_kids(id mgr, id L) { id k = ((id(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("childLanesForOrganizedLane:"), L); return [k isKindOfClass:[NSArray class]] ? k : @[]; }
static NSDictionary *rbfm_snap(void) {
    NSMutableDictionary *m = [NSMutableDictionary dictionary]; id mgr = rbl2_laneMgr(), f = rbo_audioFolder(); if (!mgr || !f) return m;
    @try { for (id L in rbo_childLanes(f)) { NSString *i = rbo_laneID(L); if (i) m[i] = @(rbfm_mode(mgr, L)); for (id k in rbfm_kids(mgr, L)) { NSString *ki = rbo_laneID(k); if (ki) m[ki] = @(rbfm_mode(mgr, k)); } } } @catch (id e) {}
    return m; }
static NSUInteger rbfm_nFocused(NSDictionary *m) { NSUInteger n = 0; for (NSNumber *v in m.allValues) if (v.intValue == 2) n++; return n; }
static NSDictionary *rbfm_noMaster(NSDictionary *m) {      // older builds left a Master Mix focus behind; its lane does not exist while the mixes are hidden, so it never counts as "the focus before Show"
    NSMutableDictionary *o = [m mutableCopy]; id mgr = rbl2_laneMgr(); for (id L in rbo_childLanes(rbo_audioFolder())) if ([rbfm_laneName(L) isEqual:@"Master Mix"]) { [o removeObjectForKey:rbo_laneID(L) ?: @""]; for (id k in rbfm_kids(mgr, L)) [o removeObjectForKey:rbo_laneID(k) ?: @""]; }
    return o; }
static int rbfm_put(NSDictionary *m) {      // every lane gets its remembered mode; a lane that is not in m: inside a fully focused role = focused, otherwise minimized; nothing focused = every lane normal
    id mgr = rbl2_laneMgr(), f = rbo_audioFolder(); if (!mgr || !f) return 0; BOOL any = rbfm_nFocused(m) > 0; int n = 0;
    @try { ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("beginTransaction"));
        @try { for (id L in rbo_childLanes(f)) { NSNumber *wl = m[rbo_laneID(L) ?: @""]; int lm = !any ? 0 : (wl ? wl.intValue : 1); BOOL all2 = lm == 2; NSArray *kids = rbfm_kids(mgr, L);
            for (id k in kids) { NSNumber *w = m[rbo_laneID(k) ?: @""]; if (w && w.intValue != 2) all2 = NO; }
            for (id k in kids) { NSNumber *w = m[rbo_laneID(k) ?: @""]; int km = !any ? 0 : (w ? w.intValue : (all2 ? 2 : 1)); if (rbfm_mode(mgr, k) != km) { ((void(*)(id,SEL,int,id))objc_msgSend)(mgr, SEL_("setFocusedState:forOrganizedLane:"), km, k); n++; } }
            if (rbfm_mode(mgr, L) != lm) { ((void(*)(id,SEL,int,id))objc_msgSend)(mgr, SEL_("setFocusedState:forOrganizedLane:"), lm, L); n++; } } }
        @finally { ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("endTransaction")); }
        id p = n ? msg0(activeTimeline(), "storyPresentation") : nil; if ([p respondsToSelector:SEL_("persistLaneStatesToSequence")]) ((void(*)(id,SEL))objc_msgSend)(p, SEL_("persistLaneStatesToSequence"));
    } @catch (id e) { rb_log(@"focus put exception %@", e); }
    return n; }
static BOOL rbfm_masterOnly(void) { NSDictionary *s = rbfm_snap(); return rbfm_nFocused(s) && !rbfm_nFocused(rbfm_noMaster(s)); }      // the focus is on Master Mix alone: without its clip that leaves every clip minimized
static void rbfm_onShow(id root) {
    if (root != rbm_root()) return;
    NSDictionary *b = rbfm_read(root)[@"focusBefore"];
    if (![b isKindOfClass:NSDictionary.class]) return;
    NSString *fresh = @""; { id mgr = rbl2_laneMgr(); for (id L in rbo_childLanes(rbo_audioFolder())) { if (!b[rbo_laneID(L) ?: @""]) fresh = [fresh stringByAppendingFormat:@" %@=%d", rbfm_laneName(L), rbfm_mode(mgr, L)]; for (id k in rbfm_kids(mgr, L)) if (!b[rbo_laneID(k) ?: @""]) fresh = [fresh stringByAppendingFormat:@" %@=%d", rbfm_laneName(k), rbfm_mode(mgr, k)]; } }
    if (rbsw_on()) { int cs = rbsw_focusMaster(); rb_log(@"focus: show (Single Window) focuses Master Mix (%d lane(s) set)", cs); return; }
    int c = rbfm_put(b);
    rb_log(@"focus: show keeps the timeline's focus (%lu lane(s) focused before, %d lane(s) set; new lanes came as:%@)", (unsigned long)rbfm_nFocused(b), c, fresh);
}
// An empty tree, a partial enumeration or a duplicate ID is not a
// successful no-op. Reacquire the lanes after the host transaction.
static NSDictionary *rbfm_requiredLanes(id mgr, NSDictionary *used) {
    id folder = rbo_audioFolder();
    if (!mgr || !folder || mgr != rbl2_laneMgr() || !used) return nil;
    NSMutableDictionary *lanes = [NSMutableDictionary dictionary];
    NSMutableDictionary *parents = [NSMutableDictionary dictionary];
    NSMutableSet *collapsed = [NSMutableSet set];
    for (id top in rbo_childLanes(folder)) {
        NSString *main = rbo_laneID(top);
        if (!main.length || ![mgr respondsToSelector:SEL_("showsComponentsForOrganizedLane:")]) return nil;
        if (!((BOOL(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("showsComponentsForOrganizedLane:"), top))
            [collapsed addObject:main];
        id kids = ((id(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("childLanesForOrganizedLane:"), top);
        if (!kids) kids = @[]; // Final Cut's answer for a lane without sublanes
        if (![kids isKindOfClass:NSArray.class]) return nil;
        for (id lane in [kids arrayByAddingObject:top]) {
            NSString *uid = rbo_laneID(lane);
            if (!uid.length || lanes[uid]) return nil;
            lanes[uid] = lane;
            parents[uid] = main;
        }
    }
    // Repeated reads of a partially loaded tree can agree. Only a
    // positively collapsed parent may stand in for a missing child.
    for (NSString *uid in used) {
        NSString *main = used[uid];
        if (![parents[main] isEqual:main]) return nil;
        if (parents[uid] ? ![parents[uid] isEqual:main] : ![collapsed containsObject:main]) return nil;
    }
    return lanes.count && mgr == rbl2_laneMgr() ? lanes : nil;
}
static NSDictionary *rbfm_lanes(id mgr) { return rbfm_requiredLanes(mgr, rb_usage(rbm_root())); }
// A missing lane can be late. Retire its saved state only when the project,
// the complete library role table and the direct UID lookup agree it is gone.
static BOOL rbfm_removedRole(id root, NSString *uid) {
    id lib = msg0(activeSequence(), "library"), roles = msg0(root, "roles");
    NSArray *mains = msg0(lib, "mainRoles");
    if (!uid.length || !lib || ![roles count] || !mains.count || root != rbm_root() ||
        ((id(*)(id,SEL,id))objc_msgSend)(lib, SEL_("findRoleWithUID:"), uid)) return NO;
    for (id role in roles) if (!uidOfRole(role) || [uidOfRole(role) isEqual:uid] ||
        [mainUUIDOfRole(role) isEqual:uid]) return NO;
    for (id role in mains) {
        NSString *key = uidOfRole(role);
        if (!key || [key isEqual:uid]) return NO;
        NSArray *kids = ((id(*)(id,SEL,id))objc_msgSend)(lib, SEL_("orderedSubRoleUIDsForMainRoleUID:"), key);
        if (kids && (![kids isKindOfClass:NSArray.class] || [kids containsObject:uid])) return NO;
    }
    return root == rbm_root() && lib == msg0(activeSequence(), "library");
}
static NSDictionary *rbfm_surviving(id root, NSDictionary *map, NSDictionary *lanes) {
    NSMutableDictionary *kept = [map mutableCopy];
    for (NSString *uid in map) if (!lanes[uid]) {
        if (!rbfm_removedRole(root, uid)) return nil;
        [kept removeObjectForKey:uid];
    }
    return kept;
}
static BOOL rbfm_onHide(id root) {
    if (!root || root != rbm_root()) return NO;
    NSDictionary *before = rbfm_read(root);
    NSMutableDictionary *d = [before mutableCopy];
    NSDictionary *focus = d[@"focusBefore"];
    NSString *legacy = d[@"before"];
    id mgr = rbl2_laneMgr();
    @try {
        if (!focus && !legacy && !rbfm_masterOnly()) return YES;
        NSDictionary *lanes = rbfm_lanes(mgr);
        if (!lanes || !mgr) return NO;
        if (focus) {
            if (![focus isKindOfClass:[NSDictionary class]]) return NO;
            focus = rbfm_surviving(root, rbfm_noMaster(focus), lanes);
            if (!focus) return NO;
            ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("beginTransaction"));
            @try {
                for (NSString *uid in focus) {
                    int mode = [focus[uid] intValue];
                    if (rbfm_mode(mgr, lanes[uid]) != mode)
                        ((void(*)(id,SEL,int,id))objc_msgSend)(mgr, SEL_("setFocusedState:forOrganizedLane:"), mode, lanes[uid]);
                }
            } @finally { ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("endTransaction")); }
        } else {
            if (![legacy isKindOfClass:[NSString class]] && legacy) return NO;
            if (!legacy || [legacy isEqual:rbfm_masterLaneUID()]) legacy = @"";
            if (legacy.length && !lanes[legacy]) { if (!rbfm_removedRole(root, legacy)) return NO; legacy = @""; }
            rbfm_apply(legacy);
        }
        if (root != rbm_root() || mgr != rbl2_laneMgr()) return NO;
        lanes = rbfm_lanes(mgr);
        if (!lanes) return NO;
        NSMutableDictionary *pending = [focus mutableCopy];
        for (NSString *uid in focus) if (lanes[uid] && rbfm_mode(mgr, lanes[uid]) == [focus[uid] intValue])
            [pending removeObjectForKey:uid];
        if (!focus && ![rbfm_current() isEqual:legacy]) return NO;
        id p = msg0(activeTimeline(), "storyPresentation");
        if ([p respondsToSelector:SEL_("persistLaneStatesToSequence")]) ((void(*)(id,SEL))objc_msgSend)(p, SEL_("persistLaneStatesToSequence"));
        if (pending.count) d[@"focusBefore"] = pending;
        else { [d removeObjectForKey:@"focusBefore"]; [d removeObjectForKey:@"before"]; [d removeObjectForKey:@"atHide"]; }
        return rbfm_write(root, before, d) && !pending.count;
    } @catch (id e) { rb_log(@"focus restore incomplete %@", e); return NO; }
}
// selection: exactly what it was before, also after a delete reset it (the visible selection must not flash or change)
static NSUInteger gSelKeepGen;
static NSString *rbsel_keep(NSString *(^op)(void)) {
    id seq = activeSequence();
    id tl = activeTimeline(); NSArray *saved = [[msg0(tl, "selectedItems") copy] isKindOfClass:[NSArray class]] ? [msg0(tl, "selectedItems") copy] : @[];
    NSUInteger myGen = ++gSelKeepGen;
    NSString *r = op();
    void (^restore)(void) = ^{
        if (myGen != gSelKeepGen || activeSequence() != seq || activeTimeline() != tl) return;
        @try {
            NSMutableArray *keep = [NSMutableArray array];
            for (id x in saved) if (msg0(x, "sequence") && !(isBusClip(x) && !msg0(x, "container"))) [keep addObject:x];
            id cur = msg0(tl, "selectedItems"); BOOL same = [cur isKindOfClass:[NSArray class]] && [cur count] == keep.count;
            if (same) for (id x in keep) if (![cur containsObject:x]) same = NO;
            if (!same) {
                BOOL w = gOwnEdit; gOwnEdit = YES; gSelAllow++;
                @try { ((void(*)(id,SEL,id))objc_msgSend)(tl, SEL_("setSelectedItems:"), keep); }
                @finally { gSelAllow--; gOwnEdit = w; }
            }
        } @catch (id e) {}
    };
    restore();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), restore);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), restore);
    return r;
}
// (gSelFreeze/gSelAllow declared in RoleBus.m) (see below): while > 0, setSelectedItems: calls that would change the selection are dropped; only held during OUR synchronous edits
// 2026-11-29 (Brian): a click on Show Role Mixes starts with the subroles COLLAPSED (role mixes only); they can be expanded afterwards as usual. Same for the Option-click switch
// back to the role-mixes view. Same lane flags as FCP's own "Collapse Subroles" (showsComponents off, arranged untouched). defaults write RBCollapseOnShow NO = leave the lanes alone.
static void rbui_collapseSubroles(NSString *why) {
    id v = [[NSUserDefaults standardUserDefaults] objectForKey:@"RBCollapseOnShow"]; if (v && ![v boolValue]) return;
    @try { gSMExpandedAt = 0; NSSet *exp = [rbsm_expandedMains() copy]; id mgr = rbl2_laneMgr(), f = rbo_audioFolder(); if (!mgr || !f || !exp.count) return; int n = 0;
        for (id L in rbo_childLanes(f)) { NSString *mu = rbo_laneID(L); if (!mu || ![exp containsObject:mu]) continue;
            id kids = ((id(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("childLanesForOrganizedLane:"), L);
            for (id k in ([kids isKindOfClass:[NSArray class]] ? kids : @[])) ((void(*)(id,SEL,BOOL,id))objc_msgSend)(mgr, SEL_("setShowsComponents:forOrganizedLane:"), NO, k);
            ((void(*)(id,SEL,BOOL,id))objc_msgSend)(mgr, SEL_("setShowsComponents:forOrganizedLane:"), NO, L); n++; }
        gSMExpandedAt = 0; rb_log(@"collapse (%@): %d role(s) collapsed, still expanded %lu", why, n, (unsigned long)rbsm_expandedMains().count);
    } @catch (id e) { rb_log(@"collapse: exception %@", e); }
}
// 2026-11-29 (Brian: "restore"): Show remembers the lane layout (arranged + showsComponents of every audio lane and its children, in the store's focus dict under "lanesBefore"), Hide puts it
// back whatever was done to the lanes meanwhile (Audio Lanes on/off, collapsed/expanded, Option-click). Survives a relaunch between Show and Hide. defaults write RBRestoreLanes NO = off.
static BOOL rbln_get(id mgr, const char *sel, id L) { return ((BOOL(*)(id,SEL,id))objc_msgSend)(mgr, sel_registerName(sel), L); }
static void rbln_set(id mgr, const char *sel, BOOL v, id L) { ((void(*)(id,SEL,BOOL,id))objc_msgSend)(mgr, sel_registerName(sel), v, L); }
static NSArray *rbln_kids(id mgr, id L) { id k = ((id(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("childLanesForOrganizedLane:"), L); return [k isKindOfClass:[NSArray class]] ? k : @[]; }
static int rbln_allLanes(void);
static BOOL rbfm_beforeShow(void) {
    @try {
        id root = rbm_root(), mgr = rbl2_laneMgr();
        NSString *key = seqKeyOf(root);
        NSArray *clips = scanBusClips(root);
        if (!key || !clips) return NO;
        if (clips.count) return YES; // a repair must preserve the first Show's baseline
        NSDictionary *before = rbfm_read(root);
        NSDictionary *lanes = rbfm_lanes(mgr);
        int all = rbln_allLanes();
        if (!lanes || all < 0) return NO;
        for (NSDictionary *role in rbm_roleList(root)) if (!lanes[role[@"uuid"]]) return NO;
        NSMutableDictionary *flags = [NSMutableDictionary dictionary], *focus = [NSMutableDictionary dictionary];
        for (NSString *uid in lanes) {
            id lane = lanes[uid];
            int mode = rbfm_mode(mgr, lane);
            if (mode < 0 || mode > 2) return NO;
            focus[uid] = @(mode);
            flags[uid] = @(2 * rbln_get(mgr, "arrangedStateForOrganizedLane:", lane) +
                rbln_get(mgr, "showsComponentsForOrganizedLane:", lane));
        }
        NSMutableDictionary *d = [before mutableCopy];
        [d removeObjectsForKeys:@[@"before", @"atHide", @"laneRetry"]];
        d[@"focusBefore"] = rbfm_noMaster(focus);
        d[@"lanesBefore"] = flags; d[@"allLanesBefore"] = @(all);
        for (NSString *uid in lanes) {
            id lane = lanes[uid];
            if ([focus[uid] intValue] != rbfm_mode(mgr, lane) ||
                [flags[uid] intValue] != 2 * rbln_get(mgr, "arrangedStateForOrganizedLane:", lane) +
                    rbln_get(mgr, "showsComponentsForOrganizedLane:", lane)) return NO;
        }
        return [lanes isEqual:rbfm_lanes(mgr)] && all == rbln_allLanes() &&
            [key isEqual:seqKeyOf(root)] && rbfm_write(root, before, d);
    } @catch (id e) { rb_log(@"lanes: could not capture layout %@", e); return NO; }
}
static id rbln_pres(void) { return msg0(activeTimeline(), "storyPresentation"); }
static id rbln_table(void) { id p = rbln_pres(), t = [p respondsToSelector:SEL_("timelineItemAppearanceTable")] ? msg0(p, "timelineItemAppearanceTable") : nil; return [t respondsToSelector:SEL_("setAllAudioLanes:")] ? t : nil; }
static int rbln_allLanes(void) { id t = rbln_table(); return t ? (((BOOL(*)(id,SEL))objc_msgSend)(t, SEL_("allAudioLanes")) ? 1 : 0) : -1; }
static int rbln_apply(id mgr, NSDictionary *m, BOOL showsOff, NSDictionary *retry) {      // showsOff: only clear showsComponents everywhere; else set every lane to the remembered flags. Children first, like FCP's own row buttons
    int n = 0; ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("beginTransaction"));
    @try { for (id L in rbo_childLanes(rbo_audioFolder())) { NSMutableArray *all = [rbln_kids(mgr, L) mutableCopy]; [all addObject:L];
        for (id x in all) { id w = m[rbo_laneID(x) ?: @""]; if (!w && !showsOff) continue; BOOL a = ([w intValue] & 2) != 0, sh = !showsOff && ([w intValue] & 1) != 0;
            int mask = retry ? [retry[rbo_laneID(x) ?: @""] intValue] : 3;
            if ((mask & 2) && !showsOff && rbln_get(mgr, "arrangedStateForOrganizedLane:", x) != a) { rbln_set(mgr, "setArrangedState:forOrganizedLane:", a, x); n++; }
            if ((mask & 1) && rbln_get(mgr, "showsComponentsForOrganizedLane:", x) != sh) { rbln_set(mgr, "setShowsComponents:forOrganizedLane:", sh, x); n++; } } } }
    @finally { ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("endTransaction")); }
    gSMExpandedAt = 0; return n; }
static BOOL rbln_restore(void) {
    @try {
        id v = [[NSUserDefaults standardUserDefaults] objectForKey:@"RBRestoreLanes"];
        if (v && ![v boolValue]) return YES;
        id root = rbm_root(), mgr = rbl2_laneMgr(), f = rbo_audioFolder();
        if (!root || findBusClips(root).count) return NO;
        NSDictionary *before = rbfm_read(root);
        NSMutableDictionary *d = [before mutableCopy];
        NSDictionary *m = d[@"lanesBefore"], *retry = d[@"laneRetry"];
        if (!m && !d[@"allLanesBefore"]) return YES;
        if (!mgr || !f || ![m isKindOfClass:[NSDictionary class]]) return NO;
        NSDictionary *lanes = rbfm_lanes(mgr);
        if (!lanes) return NO;
        m = rbfm_surviving(root, m, lanes);
        if (!m) return NO;
        int n = 0, toggles = 0; gRBGen++;
        // FCP's Hide Audio Lanes does more than the flags (appearance switch allAudioLanes, lane conflicts, storyline clips take their audio back), so lanes that must go OFF go through its own toggle
        NSUInteger goOff = 0, used = 0; NSMutableSet *ur = [NSMutableSet set]; for (NSDictionary *r in rbm_roleList(root)) if (r[@"uuid"]) [ur addObject:r[@"uuid"]];
        for (id L in rbo_childLanes(f)) { NSString *i = rbo_laneID(L); if (!i || ![ur containsObject:i]) continue; used++; id w = m[i]; if (w && !([w intValue] & 2) && rbln_get(mgr, "arrangedStateForOrganizedLane:", L)) goOff++; }
        if (goOff && !retry) { n += rbln_apply(mgr, m, YES, nil); while (toggles < 2 && rbm_lanesOff() < used) { ((void(*)(id,SEL,id))objc_msgSend)(activeTimeline(), SEL_("toggleAllAudioLanes:"), nil); toggles++; } }
        n += rbln_apply(mgr, m, NO, retry);
        id aal = d[@"allLanesBefore"]; id t = rbln_table(); if (aal && t && [aal intValue] >= 0 && rbln_allLanes() != [aal intValue]) { ((void(*)(id,SEL,BOOL))objc_msgSend)(t, SEL_("setAllAudioLanes:"), [aal intValue] != 0); n++; }
        if (n || toggles) {      // every storyline + connected item is queued as UPDATED and FCP's own animated lane reload draws it
            NSMutableSet *upd = [NSMutableSet set]; for (id x in [msg0(root, "containedItems") copy]) [upd addObject:x]; for (NSDictionary *e in rbg_allAnchored(root)) if (e[@"item"]) [upd addObject:e[@"item"]];
            NSView *tv = rbl2_tv(); if (upd.count && [tv respondsToSelector:SEL_("queueUpdatedObjectsForReload:ofType:")]) ((void(*)(id,SEL,id,id))objc_msgSend)(tv, SEL_("queueUpdatedObjectsForReload:ofType:"), upd, @"TLKItemObjectType");
            if (!gODTx) ((void(*)(id,SEL,id))objc_msgSend)(activeTimeline(), SEL_("_storyPresentationChanged:"), [NSNotification notificationWithName:@"RoleBusLanesRestored" object:nil]);      /* inside the one transaction the items stay queued for its redraw */
            id p = rbln_pres(); if ([p respondsToSelector:SEL_("persistLaneStatesToSequence")]) ((void(*)(id,SEL))objc_msgSend)(p, SEL_("persistLaneStatesToSequence")); }
        if (root != rbm_root() || mgr != rbl2_laneMgr()) return NO;
        lanes = rbfm_lanes(mgr);
        if (!lanes) return NO;
        NSMutableDictionary *left = [NSMutableDictionary dictionary], *mask = [NSMutableDictionary dictionary];
        for (NSString *uid in m) {
            id lane = lanes[uid]; if (!lane) return NO;
            int actual = 2 * rbln_get(mgr, "arrangedStateForOrganizedLane:", lane) +
                rbln_get(mgr, "showsComponentsForOrganizedLane:", lane);
            int missing = (actual ^ [m[uid] intValue]) & (retry ? [retry[uid] intValue] : 3);
            if (missing) { left[uid] = m[uid]; mask[uid] = @(missing); }
        }
        if (!aal || [aal intValue] < 0 || rbln_allLanes() == [aal intValue]) [d removeObjectForKey:@"allLanesBefore"];
        BOOL done = !left.count && !d[@"allLanesBefore"];
        if (done) { [d removeObjectForKey:@"lanesBefore"]; [d removeObjectForKey:@"laneRetry"]; }
        else { d[@"lanesBefore"] = left; d[@"laneRetry"] = mask; }
        return rbfm_write(root, before, d) && done;
    } @catch (id e) { rb_log(@"lanes: restore exception %@", e); return NO; }
}
// Keep the unmet maps until their setters read back correctly. A previous
// version can have those maps without the explicit presentation flag.
static BOOL rbfm_finishPending(id root, BOOL beforeShow) {
    if (!root || root != rbm_root()) return NO;
    NSString *key = seqKeyOf(root);
    NSDictionary *d = rbfm_read(root);
    BOOL pending = [d[@"restorePending"] boolValue];
    if (!pending && !(beforeShow && (d[@"lanesBefore"] || d[@"focusBefore"] || d[@"before"]))) return YES;
    NSArray *clips = scanBusClips(root);
    if (!clips || clips.count) return clips && !pending;
    if (!key || !rbln_restore() || root != rbm_root() || ![key isEqual:seqKeyOf(root)] ||
        !rbfm_onHide(root) || root != rbm_root() || ![key isEqual:seqKeyOf(root)]) return NO;
    if (!pending) return YES;
    NSDictionary *current = rbfm_read(root);
    NSMutableDictionary *done = [current mutableCopy];
    [done removeObjectForKey:@"restorePending"];
    return rbfm_write(root, current, done);
}
static NSString *const kRBLayoutWaiting = @"Final Cut has not restored the previous lane layout. Try Show again when the lanes are available.";
// 2026-12-12 (Brian: Show takes 1.5 s on the 13-min timeline): one click ran 3-4 full timeline layouts and as many rebuilds of the Roles index, one per step (minimize lanes, Audio Lanes on, the
// Show edit, focus, our full reload). FCP keeps a STACK of story transactions (-[FFStoryTimelinePresentation performTransactionUsingBlock:]): an inner one hands its change log to the outer one and only
// the outermost posts storyPresentationDidChange (timeline + Roles index redraw). So the whole click runs in ONE outer transaction. An exception must never leave it open (the timeline would stop updating).
// gODFull: the one redraw at the end is our full reload (Marcus Mode Show needs it anyway), done in place of FCP's queued one (rbui_hookPend). Off: rb_u_oneDraw:NO / defaults RBOneRedraw NO.
static BOOL rbod_on(void) { if (gODOn < 0) { id v = [[NSUserDefaults standardUserDefaults] objectForKey:@"RBOneRedraw"]; gODOn = (v && ![v boolValue]) ? 0 : 1; } return gODOn == 1; }
static void rbod_tx(NSString *why, void (^body)(void)) {
    id p = rbln_pres(); if (!rbod_on() || gODTx || ![p respondsToSelector:SEL_("performTransactionUsingBlock:")]) { body(); return; }
    double t0 = CACurrentMediaTime(); __block double t1 = t0; gODTx = YES;
    void (^b)(void) = ^{ @try { body(); } @catch (id e) { rb_log(@"one redraw: exception in %@: %@", why, e); } @finally { gODTx = NO; t1 = CACurrentMediaTime(); } };
    @try { ((void(*)(id,SEL,id))objc_msgSend)(p, SEL_("performTransactionUsingBlock:"), b); } @finally { gODTx = NO; }
    rb_log(@"one redraw: %@, changes %.0f ms, redraw %.0f ms", why, (t1 - t0) * 1000, (CACurrentMediaTime() - t1) * 1000);
}
// 2026-12-13: the view switch is wrapped only when it will have to move subrole mixes (first switch after a Show: they were anchored at -2 under the collapsed role).
// Measured: wrapping a switch that moves nothing made it SLOWER (HC Test 0.1-0.5 s -> 0.7-1.0 s, screen locked); with mixes to move it is faster (SpeedTest RBM first switch 1.39 -> 0.95 s).
static BOOL rbod_subsTooLow(id root) { @try { for (NSDictionary *d in findBusClips(root)) { id c = d[@"clip"]; if (isSubMixClip(c) && rbg_lane(c) < -1) return YES; } } @catch (id e) {} return NO; }
static void rbod_txIf(BOOL wrap, NSString *why, void (^body)(void)) { if (wrap) rbod_tx(why, body); else body(); }
static NSString *rbod_pOn(id s, SEL c, BOOL on) { gODOn = on ? 1 : 0; return on ? @"one redraw on" : @"one redraw off"; }
static BOOL rbfm_same(id root, NSString *key) {
    return root && root == rbm_root() && [key isEqual:seqKeyOf(root)];
}
static BOOL rbfm_shown(id root, NSString *key, NSString *result) {
    return [result hasPrefix:@"shown:"] && rbfm_same(root, key) && !rb_showBlocked(root) &&
        !rb_restorePending(root) && rb_liveByKey(scanBusClips(root)).count && rbfm_same(root, key);
}
static NSString *doShowUser(void) {
    if (!gEnabled || rb_idleHere()) return @"no editable project";
    id original = rbm_root();
    if (!original || ![msg0(original, "containedItems") count]) return @"no clips to mix";
    NSString *key = seqKeyOf(original);
    if (!rbfm_finishPending(original, YES)) return kRBLayoutWaiting;
    if (!rbfm_same(original, key) || !rbfm_beforeShow() || !rbfm_same(original, key))
        return @"Could not save the current lane layout. Try Show again when the lanes and library are available.";
    gSelFreeze++;
    @try {
        return rbsel_keep(^NSString *{
            __block NSString *r = nil; __block BOOL swPre = NO;
            rbod_tx(@"show", ^{
                if (!rbfm_same(original, key)) return;
                if (!gRBFNoFocus) {
                    rbui_prepareShow(NO);
                    if (!rbfm_same(original, key)) return;
                    rbui_collapseSubroles(@"Show Role Mixes");
                }
                if (!rbfm_same(original, key)) return;
                swPre = !gRBFNoFocus && rbsw_on() && rbsw_preMinimize();
                if (!rbfm_same(original, key)) return;
                rbm_ensureAudioLanes();
                if (!rbfm_same(original, key)) return;
                r = doShow();
                if (!rbfm_same(original, key)) return;
                if (swPre && ![r hasPrefix:@"shown:"]) rbsw_preMinimizeUndo(); else gSWPreSaved = nil;
                if (![r hasPrefix:@"shown:"] || rb_showBlocked(original)) {
                    if (!findBusClips(original).count) rbfm_finishPending(original, YES);
                    return;
                }
                if (!gRBFNoFocus) rbui_collapseSubroles(@"after the Show edit");      /* the new Master Mix lane can come back expanded */
                gRBGen++;      /* 2026-11-29: drop the 0.5 s "are the mixes on" caches (primed with NO by the collapse right before), else Hide Clips left the storyline audio strip */
                /* v522: v521 focus inside the edit made FCP redraw mid-Show (jump back); focus right after the edit (v520) */
                if (!rbfm_same(original, key)) return;
                @try { rbfm_onShow(original); } @catch (id e) { rb_log(@"focus: %@", e); }
                if ([r hasPrefix:@"shown"]) rbRefreshLiveMix();
                if (gODTx && gODUseFull && swPre && [r hasPrefix:@"shown"]) gODFull = YES;
            });
            if (!rbfm_same(original, key)) { gODFull = NO; return @"Project changed during Show. Check the original project."; }
            if (swPre && [r hasPrefix:@"shown"] && (!rbod_on() || gODFull)) { gODFull = NO; double t0 = CACurrentMediaTime(); BOOL did = rbui_applyFilter(@"single: show"); rb_log(@"single: timeline reloaded at the end of Show (%d) %.0f ms", did, (CACurrentMediaTime() - t0) * 1000); }      /* 2026-12-07: clips inside connected storylines only take the minimized look on a FULL reload; the filter's first look did it 0.6 s later (Music full, then collapsed) */
            gODFull = NO;
            if ([r hasPrefix:@"shown"] && !rbsw_on() && !rbui_showClipsOnShow()) { gUIForceHC = YES; rbui_setHideClips(YES); gUIForceHC = NO; }      /* v554: menu "Show Clips with Role Mixes" off */
            return r ?: @"show failed (see ~/Library/Logs/RolesBasedMixer/rb.log)"; });
    } @finally { gSelFreeze--; }
}
// v509: the v503-v507 "focus first" Show was reverted (Brian's eye test 2026-11-21: clips not minimized, sub mixes shown while collapsed, role mix under its sub mixes when expanded)
static NSString *doHideUser(void) {
    if (!gEnabled || rb_idleHere()) return @"no editable project";
    id original = rbm_root();
    rbx_beforeHide(); gSelFreeze++;
    @try {
        return rbsel_keep(^NSString *{
            if (rbod_on() && !gEnforcing) rbui_resetOnHide();      /* clips hidden by Hide Clips come back in a redraw of their own, before the transaction */
            __block NSString *hr = nil;
            rbod_tx(@"hide", ^{
                if (rbm_root() != original) return;
                hr = doHide();
                id root = rbm_root();
                NSArray *after = scanBusClips(root);
                if (root == original && after && !after.count && [hr hasPrefix:@"hidden"]) {
                    if (!rb_clearRecovery(seqKeyOf(root), YES, nil))
                        hr = @"hidden: could not save the presentation recovery state. Check the library before continuing.";
                    else if (!rbfm_finishPending(root, NO))
                        hr = @"hidden: lane restore incomplete. The previous layout was retained.";
                }
            });
            return hr ?: @"hide failed (see ~/Library/Logs/RolesBasedMixer/rb.log)"; });
    } @finally { gSelFreeze--; }
}      // v641: hiding the mixes closes the bus effect windows; the mixer stays open, dimmed
static NSString *doToggleUser(void) { id root = msg0(activeSequence(), "primaryObject"); return findBusClips(root).count ? doHideUser() : doShowUser(); }

static NSString *rbfm_state(id s, SEL c) { return RBM_ON_MAIN(({ id root = rbm_root(); NSDictionary *d = rbfm_read(root); id mgr = rbl2_laneMgr(); NSMutableString *o = [NSMutableString stringWithFormat:@"current=%@ master=%@ store=%@\n", rbfm_current(), rbfm_masterLaneUID(), d];
    for (id L in rbo_childLanes(rbo_audioFolder())) [o appendFormat:@"  %@ %@ state=%d\n", rbfm_laneName(L), rbo_laneID(L), ((int(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("focusedStateForOrganizedLane:"), L)]; o; })); }
static NSString *rbfm_applyP(id s, SEL c, NSString *uid) { return RBM_ON_MAIN(({ rbfm_apply(uid); @"applied"; })); }

// ---- v337: the visible selection must not change at all during Show / Hide (no flash). Every setSelectedItems: call is logged (rb_sel_log:YES) and, while gSelFreeze > 0, calls that would change the selection are dropped. ----
static BOOL gSelLog; static void (*gSelOrig2)(id, SEL, id); static int gSelBlocked, gSelSeen;
static NSString *rbsf_names(id items) { NSMutableArray *a = [NSMutableArray array]; for (id x in ([items respondsToSelector:@selector(countByEnumeratingWithState:objects:count:)] ? items : @[])) [a addObject:str(msg0(x, "displayName")) ?: NSStringFromClass([x class])]; return [a componentsJoinedByString:@","]; }
static void rbsf_set(id self, SEL c, id items) {
    gSelSeen++;
    BOOL change = YES; @try { id cur = msg0(self, "selectedItems"); NSSet *a = [NSSet setWithArray:[cur isKindOfClass:[NSArray class]] ? cur : [cur allObjects] ?: @[]], *b = [NSSet setWithArray:[items isKindOfClass:[NSArray class]] ? items : ([items respondsToSelector:@selector(allObjects)] ? [items allObjects] : @[])]; change = ![a isEqualToSet:b]; } @catch (id e) {}
    if (gSelLog) { NSArray *st = [NSThread callStackSymbols]; NSMutableString *f = [NSMutableString string]; for (NSUInteger i = 1; i < MIN(st.count, 9); i++) { NSString *l = st[i]; NSRange r = [l rangeOfString:@"0x"]; [f appendFormat:@" | %@", r.location != NSNotFound && l.length > r.location + 19 ? [l substringFromIndex:r.location + 19] : l]; }
        rb_log(@"selLog: setSelectedItems [%@] change=%d freeze=%d allow=%d%@", rbsf_names(items), change, gSelFreeze, gSelAllow, f); }
    if (gSelFreeze > 0 && gSelAllow == 0 && change) { gSelBlocked++; return; }
    if (gSelFreeze == 0 && gSelAllow == 0 && !gOwnEdit && change) gSelKeepGen++;
    gSelOrig2(self, c, items);
}
static void rbsf_install(void) { Class q = objc_getClass("FFAnchoredTimelineModule"); Method m = q ? class_getInstanceMethod(q, SEL_("setSelectedItems:")) : NULL; if (!m || gSelOrig2) return; gSelOrig2 = (void(*)(id,SEL,id))method_getImplementation(m); SpliceKit_setImplementation(q, m, (IMP)rbsf_set); }
static NSString *rbsf_setLog(id s, SEL c, BOOL on) { gSelLog = on; gSelSeen = gSelBlocked = 0; return @"ok"; }
static NSString *rbsf_stat(id s, SEL c) { return [NSString stringWithFormat:@"seen=%d blocked=%d freeze=%d", gSelSeen, gSelBlocked, gSelFreeze]; }

// virtual selection: the commands that read `selectedItems` (delete:, nudgeUp:) see our clips while the REAL selection (and everything drawn) stays untouched
static NSArray *gFakeSel; static id (*gSelGetOrig)(id, SEL);
static id rbsf_get(id self, SEL c) { NSArray *f = gFakeSel; if (f && [NSThread isMainThread]) return f; return gSelGetOrig(self, c); }
static void rbsf_installGet(void) { Class q = objc_getClass("FFAnchoredTimelineModule"); Method m = q ? class_getInstanceMethod(q, SEL_("selectedItems")) : NULL; if (!m || gSelGetOrig) return; gSelGetOrig = (id(*)(id,SEL))method_getImplementation(m); SpliceKit_setImplementation(q, m, (IMP)rbsf_get); }

static void (*gSelOrigP)(id, SEL, id);
static void rbsf_setP(id self, SEL c, id items) { gSelSeen++; if (gSelLog) { NSArray *st = [NSThread callStackSymbols]; NSMutableString *f = [NSMutableString string]; for (NSUInteger i = 1; i < MIN(st.count, 7); i++) { NSString *l = st[i]; NSRange r = [l rangeOfString:@"0x"]; [f appendFormat:@" | %@", r.location != NSNotFound && l.length > r.location + 19 ? [l substringFromIndex:r.location + 19] : l]; } rb_log(@"selLog: PRIVATE _setSelectedItems [%@]%@", rbsf_names(items), f); } gSelOrigP(self, c, items); }
static void rbsf_installP(void) { Class q = objc_getClass("FFAnchoredTimelineModule"); Method m = q ? class_getInstanceMethod(q, SEL_("_setSelectedItems:")) : NULL; if (!m || gSelOrigP) return; gSelOrigP = (void(*)(id,SEL,id))method_getImplementation(m); SpliceKit_setImplementation(q, m, (IMP)rbsf_setP); }

// v554: option-click on Show Role Mixes: role mixes hidden by their tiles (Master Mix stays), every Dialogue subrole mix shown, clips shown, NO focus (clips normal height).
// The Dialogue subrole lanes are expanded first through FCP's own row button, so the subrole mixes are visible.
static void rbui_expandDialogue(void) {      // v561: expand EVERY role whose subroles have mixes. FCP's own row-disclosure expand, as lane-manager calls (WORK-NOTES "LANE TRACE"): arranged 1 + showsComponents 1 on the role lane and its subrole lanes
    @try { id root = rbm_root(); NSMutableSet *mains = [NSMutableSet set]; for (NSDictionary *sb in subRoleMap(root).allValues) if (sb[@"main"]) [mains addObject:sb[@"main"]];
        gSMExpandedAt = 0; id mgr = rbl2_laneMgr(), f = rbo_audioFolder(); if (!mgr || !f) { rb_log(@"subs-only: no lane manager"); return; }
        for (id L in rbo_childLanes(f)) { NSString *mu = rbo_laneID(L); if (!mu || ![mains containsObject:mu] || rbsm_expanded(mu) || (gUIExpandOnly && ![gUIExpandOnly containsObject:mu])) continue;
            id kids = ((id(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("childLanesForOrganizedLane:"), L);
            for (id k in ([kids isKindOfClass:[NSArray class]] ? kids : @[])) { ((void(*)(id,SEL,BOOL,id))objc_msgSend)(mgr, SEL_("setArrangedState:forOrganizedLane:"), YES, k); ((void(*)(id,SEL,BOOL,id))objc_msgSend)(mgr, SEL_("setShowsComponents:forOrganizedLane:"), YES, k); }
            ((void(*)(id,SEL,BOOL,id))objc_msgSend)(mgr, SEL_("setArrangedState:forOrganizedLane:"), YES, L); ((void(*)(id,SEL,BOOL,id))objc_msgSend)(mgr, SEL_("setShowsComponents:forOrganizedLane:"), YES, L);
            gSMExpandedAt = 0; rb_log(@"subs-only: expanded %@ subroles -> %d", str(msg0(L, "name")), rbsm_expanded(mu)); }
    } @catch (id e) { rb_log(@"subs-only: expand exception %@", e); }
}
// 2026-11-22 (Brian): with the mixes shown, Option-click on Show/Hide Role Mixes switches the VIEW (no model edit, no undo step):
//   role-mixes view (role mixes visible, like a normal Show)  <->  subrole-mixes view (role mixes hidden by their tile flags, roles expanded, like Option-Show). The focus is left alone.
static BOOL rbui_inSubsView(id root) { if (rbsw_on()) return NO;      /* Single Window has no separate subrole view */ NSString *k = root ? seqKeyOf(root) : nil; id v = k ? rbui_state(k)[@"subsView"] : nil; if (v) return [v boolValue];      /* projects last shown by an older build: */ NSSet *h = rbui_hiddenSubSet(); @try { for (NSDictionary *r in rbm_roleList(root)) if (r[@"uuid"] && [h containsObject:r[@"uuid"]]) return YES; } @catch (id e) {} return NO; }
// 2026-11-30 (Brian): the title of the Role Mixes button / menu item names what the click does. opt = Option held.
static NSString *rbui_mixTitle(BOOL opt) {
    id root = rbm_root(); BOOL on = root && rbui_mixesOn(), subs = on && rbui_inSubsView(root);
    if (rbsw_on() && on) return !opt ? @"Hide Role Mixes" : rbsw_anySub(root) ? @"Hide Subrole Mixes" : @"Show Subrole Mixes";
    if (on && !opt) return subs ? @"Hide Subrole Mixes" : @"Hide Role Mixes";
    return (opt && !subs) ? @"Show Subrole Mixes" : @"Show Role Mixes";      // Option while the subrole mixes are shown goes back to the role mixes
}
// 2026-11-29 (crash + misplaced / missing subrole mixes after the Option-click, a long test project): FFOrganizedLaneManager only RECORDS a lane flag set outside a transaction; the timeline hears about it at the NEXT lane
// transaction (often our order repair; else the user's next Focus click). Until then the subrole mixes were put into lanes the view did not have yet (index 0: missing, or Music above Dialogue) and the late
// renumbering left FCP's row order stale -> abort. Same wrapping as FCP's own expand (-[FFStoryTimelinePresentation setShowsComponentsState:forLanes:wasArranged:]): lanes and items arrive in ONE reload.
static void rbln_tx(void (^body)(void)) {
    id p = rbln_pres(), mgr = rbl2_laneMgr(); if (!mgr) { body(); return; }
    void (^b)(void) = ^{ ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("beginTransaction")); @try { body(); } @finally { ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("endTransaction")); } };
    if ([p respondsToSelector:SEL_("performTransactionUsingBlock:")]) ((void(*)(id,SEL,id))objc_msgSend)(p, SEL_("performTransactionUsingBlock:"), b); else b();
}
static NSString *doSwitchMixViewUser(id root) {
    BOOL toSubs = !rbui_inSubsView(root); gSelFreeze++;
    NSString *r = nil;
    @try {
        r = rbsel_keep(^NSString *{
            BOOL hc = rbui_hideClipsRaw();      /* 2026-11-30 (Brian): Show/Hide Clips stays as it is across the switch; "Show Clips with Role Mixes" only counts when the mixes are turned on */
            gUIHold++; @try { rbui_prepareShow(toSubs); if (hc && !rbui_hideClipsRaw()) { gUIForceHC = YES; rbui_setHideClips(YES); gUIForceHC = NO; } } @finally { gUIHold--; }      // view state first, drawn together with the lanes below
            rbod_txIf(toSubs && rbod_subsTooLow(root), toSubs ? @"switch to subrole mixes" : @"switch to role mixes", ^{      /* 2026-12-13: lanes + lane repair in ONE redraw */
                rbln_tx(^{ if (toSubs) rbui_expandDialogue(); else rbui_collapseSubroles(@"switch to role mixes"); });      // the focus is left alone (2026-11-29)
                if (toSubs) @try { rbl_repair(root); } @catch (id e) {} });      // a collapsed Show leaves the subrole mixes a lane too low for the expanded layout
            rbui_applyFilter(toSubs ? @"switch to subrole mixes" : @"switch to role mixes");
            return toSubs ? @"switched to the subrole mixes view" : @"switched to the role mixes view"; });
    } @finally { gSelFreeze--; }
    rb_log(@"option-click: %@", r); return r; }
static NSString *doShowSubsOnlyUser(void) {
    id root = msg0(activeSequence(), "primaryObject"); if (!root) return @"no project"; if (rbsw_on()) return findBusClips(root).count ? rbsw_optSwitch(root) : rbsw_optShow(root); if (findBusClips(root).count) return doSwitchMixViewUser(root);      // 2026-11-22 (Brian): already shown -> Option-click SWITCHES between the subrole-mixes and role-mixes views; only a plain click hides
    NSString *key = seqKeyOf(root);
    gRBFNoFocus = YES; NSString *r = nil;
    @try { r = doShowUser(); } @finally { gRBFNoFocus = NO; }
    if (rbfm_shown(root, key, r)) {
        rbui_prepareShow(YES);
        if (rbfm_same(root, key)) rbln_tx(^{ if (rbfm_same(root, key)) rbui_expandDialogue(); });
        if (rbfm_same(root, key)) rbui_applyFilter(@"option show");
    }
    rb_log(@"subs-only show -> %@", r); return r;
}
static NSString *rbui_pShowSubs(id s, SEL c, NSString *pid) { return RBM_ON_MAIN(([str(msg0(activeSequence(), "mediaIdentifier")) isEqual:pid] ? onMain(doShowSubsOnlyUser) : @"REFUSED: wrong project")); }      // v555 probe: the Option-click path of Show Role Mixes
static NSString *rbfm_lanesP(id s, SEL c) { return RBM_ON_MAIN(({ id mgr = rbl2_laneMgr(); NSMutableString *o = [NSMutableString stringWithFormat:@"org=%d all=%d\n", rbl2_organized(), rbln_allLanes()];
    for (id L in rbo_childLanes(rbo_audioFolder())) { [o appendFormat:@"%@ arr=%d shows=%d kids:", rbfm_laneName(L), ((BOOL(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("arrangedStateForOrganizedLane:"), L), ((BOOL(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("showsComponentsForOrganizedLane:"), L)];
        id kids = ((id(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("childLanesForOrganizedLane:"), L); for (id k in ([kids isKindOfClass:[NSArray class]] ? kids : @[])) [o appendFormat:@" %d%d", ((BOOL(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("arrangedStateForOrganizedLane:"), k), ((BOOL(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("showsComponentsForOrganizedLane:"), k)]; [o appendString:@"\n"]; } o; })); }
static NSString *rbui_pShowNorm(id s, SEL c, NSString *pid) { return RBM_ON_MAIN(([str(msg0(activeSequence(), "mediaIdentifier")) isEqual:pid] ? onMain(doToggleUser) : @"REFUSED: wrong project")); }
