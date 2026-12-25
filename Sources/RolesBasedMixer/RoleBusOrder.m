// RoleBusOrder.m: role order of the mixer = FCP's audio lane order (Roles index / Audio Lanes), read and written through FFOrganizedLaneManager.
// Probe: rb_o_lanes ; reorder: rb_o_move:to: (role name, index among audio roles)
static id rbo_audioFolder(void) { id mgr = rbl2_laneMgr(); return mgr ? msg0(mgr, "storylineLaneFolderAudio") : nil; }
static NSArray *rbo_childLanes(id folder) { id mgr = rbl2_laneMgr(); if (!mgr || !folder) return @[]; id c = ((id(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("childLanesForOrganizedLane:"), folder); return [c isKindOfClass:[NSArray class]] ? c : @[]; }
static NSString *rbo_laneID(id lane) { id i = msg0(lane, "laneID"); if (!i) i = msg0(lane, "identifier"); return str(i); }
static NSDictionary *rbo_positions(void) {
    NSMutableDictionary *d = [NSMutableDictionary dictionary]; NSUInteger i = 0;
    @try { for (id l in rbo_childLanes(rbo_audioFolder())) { NSString *u = rbo_laneID(l); if (u) d[u] = @(i); i++; } } @catch (id e) {}
    return d;
}
static id c_oLanes(id self, SEL _c) {
    @try {
        id mgr = rbl2_laneMgr(); id f = rbo_audioFolder(); NSMutableString *o = [NSMutableString stringWithFormat:@"mgr=%@ folder=%@ canMove=%d\n", mgr != nil ? @"yes" : @"no", f, f ? ((BOOL(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("canMoveOrganizedLane:"), f) : 0];
        NSUInteger i = 0; for (id l in rbo_childLanes(f)) {
            [o appendFormat:@"%lu %@ id=%@ ip=%@ canMove=%d\n", (unsigned long)i++, [l description], rbo_laneID(l), msg0(l, "indexPath"), ((BOOL(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("canMoveOrganizedLane:"), l)];
        }
        return o;
    } @catch (id e) { return [NSString stringWithFormat:@"EXC %@", e]; }
}
// move a role lane (by uid) to a destination index among the audio folder's child lanes (index counted in the CURRENT array, "insert before item at index")
static BOOL gRBOPersist = YES;
static BOOL rbo_moveRole(NSString *uid, NSUInteger dest) {
    id mgr = rbl2_laneMgr(), f = rbo_audioFolder(); if (!mgr || !f) return NO;
    id lane = nil; for (id l in rbo_childLanes(f)) if ([rbo_laneID(l) isEqual:uid]) lane = l; if (!lane) return NO;
    if (!((BOOL(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("canMoveOrganizedLane:"), lane)) return NO;
    NSUInteger src = [rbo_childLanes(f) indexOfObject:lane]; if (dest > src) dest -= 1;      // FCP's toIndex counts in the array AFTER the lane is taken out
    ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("beginTransaction"));
    BOOL ok = NO;
    @try { ok = ((BOOL(*)(id,SEL,id,NSUInteger,id))objc_msgSend)(mgr, SEL_("moveChildLanes:toIndex:forOrganizedLane:"), @[lane], dest, f); }
    @finally { ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("endTransaction")); }
    if (gRBOPersist) ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("persistLaneStatesToSequence"));
    rb_log(@"order: move %@ to %lu -> %d", uid, (unsigned long)dest, ok);
    return ok;
}
// drag result: put role uid directly before beforeUID (nil = after the last listed audio role); both are audio roles of the project, FCP's folder also holds Mixed Audio / unused roles in between
static BOOL rbo_reorder(NSString *uid, NSString *beforeUID) {
    NSDictionary *pos = rbo_positions(); if (!pos[uid]) return NO; NSInteger src = [pos[uid] integerValue], dest;
    if (beforeUID) { if (!pos[beforeUID]) return NO; dest = [pos[beforeUID] integerValue]; }
    else { dest = 0; id root = rbm_root(); for (NSDictionary *r in rbm_roleList(root)) if (pos[r[@"uuid"]] && ![r[@"uuid"] isEqual:uid]) dest = MAX(dest, [pos[r[@"uuid"]] integerValue] + 1); }
    if (dest == src || dest == src + 1) return YES;
    BOOL ok = rbo_moveRole(uid, dest);
    // the "Master Mix" role (home of the Master Mix clip) must stay behind every audio role the project uses
    NSDictionary *p2 = rbo_positions(); NSString *mm = nil; for (id l in rbo_childLanes(rbo_audioFolder())) if ([(str(msg0(l, "name")) ?: @"") isEqual:@"Master Mix"]) mm = rbo_laneID(l);
    if (mm && p2[mm] && [p2[mm] integerValue] != 0) rbo_moveRole(mm, 0);      // v303: the Master Mix role lane is FIRST (right under the storyline)
    return ok;
}
static id c_oDrag(id self, SEL _c, int from, int to) {
    @try { return RBX_MAIN(({ RBMixerView *v = [[RBMixerCtl shared] mixerView]; id r = @"no view"; if (v) { [[v listView] dragRow:from to:to]; r = @"ok"; } r; })); } @catch (id e) { return [NSString stringWithFormat:@"EXC %@", e]; }
}
static id c_oMove(id self, SEL _c, id role, int idx) {
    @try { id root = rbm_root(); NSString *u = rbm_resolve(root, role); if (!u) return @"no role"; return RBX_MAIN(({ [NSString stringWithFormat:@"%d", rbo_moveRole(u, idx)]; })); } @catch (id e) { return [NSString stringWithFormat:@"EXC %@", e]; }
}
static id c_oSubs(id self, SEL _c) {
    @try { return RBX_MAIN(({ id root = rbm_root(); NSMutableString *o = [NSMutableString string]; for (int all = 0; all < 2; all++) [o appendFormat:@"all=%d %@\n", all, rbx_subGroups(all)]; [o appendFormat:@"subList(all) %@\n", rbm_subList(root, nil)]; o; })); } @catch (id e) { return [NSString stringWithFormat:@"EXC %@", e]; }
}
// assign a role (by exact name, any role of root/library) to the named top-level or anchored item; "" restores nothing
static id c_oAssign(id self, SEL _c, id clipName, id roleName) {
    @try { return RBX_MAIN(({ id seq = activeSequence(), root = msg0(seq, "primaryObject"); NSMutableArray *items = [NSMutableArray array];
        for (id it in [msg0(root, "containedItems") copy]) { [items addObject:it]; for (id a in [msg0(it, "anchoredItems") copy]) [items addObject:a]; } for (id a in [msg0(root, "anchoredItems") copy]) [items addObject:a];
        id tgt = nil; for (id r in [msg0(root, "roles") copy]) if ([nameOfRole(r) isEqual:roleName]) tgt = r;
        if (!tgt) for (id mr in [msg0(msg0(seq, "library"), "mainRoles") copy]) for (id sr in [msg0(mr, "subRoles") copy]) if ([nameOfRole(sr) isEqual:roleName]) tgt = sr;    // v248: any library subrole
        id clip = nil; for (id it in items) if ([str(msg0(it, "displayName")) isEqual:clipName]) clip = it;
        NSString *res = @"not found"; if (tgt && clip && ![str(msg0(clip, "displayName")) hasSuffix:@"Mix"]) { NSError *e = nil; BOOL ok = ((BOOL(*)(id,SEL,id,id,NSError **))objc_msgSend)(seq, SEL_("actionAddRole:toItems:error:"), tgt, @[clip], &e); res = [NSString stringWithFormat:@"ok=%d err=%@", ok, e]; }
        res; })); } @catch (id e) { return [NSString stringWithFormat:@"EXC %@", e]; }
}
static void rbo_installLane(void); static void rbo_setClamp(id s, SEL c, BOOL b);
static void rbo_install(Class meta) {
    rbo_installLane();
#ifdef ROLEBUS_TEST_ACCESSORS
    class_replaceMethod(meta, SEL_("rb_o_clamp:"), (IMP)rbo_setClamp, "v@:B"); class_replaceMethod(meta, SEL_("rb_o_subs"), (IMP)c_oSubs, "@@:"); class_replaceMethod(meta, SEL_("rb_o_assign:role:"), (IMP)c_oAssign, "@@:@@"); class_replaceMethod(meta, SEL_("rb_o_move:to:"), (IMP)c_oMove, "@@:@i"); class_replaceMethod(meta, SEL_("rb_o_drag:to:"), (IMP)c_oDrag, "@@:ii"); class_replaceMethod(meta, SEL_("rb_o_lanes"), (IMP)c_oLanes, "@@:");
#else
    (void)meta;
#endif
}

// ---- request A: a clip added to a role lands ABOVE the role's mix clip at once (no later re-placement) ----
// FCP picks the "empty lane" for a pasted/connected item = below everything (rank max+1), i.e. below the mix. We answer with the mix's own lane
// instead: the new item then takes that lane and FCP's conflict resolution pushes the mix one lane down, in the same edit.
static long (*gO_findEmpty)(id, SEL, id, id, BOOL, BOOL, id);
static BOOL gClampLane = YES;
static long rbo_findEmpty(id self, SEL c, id item, id cont, BOOL below, BOOL closest, id excl) {
    long r = gO_findEmpty(self, c, item, cont, below, closest, excl);
    @try {
        if (gLogAnchor) rb_log(@"findEmptyLane item=%@ cls=%@ cont=%@ below=%d closest=%d -> %ld", str(msg0(item, "displayName")), NSStringFromClass([item class]), cont, below, closest, r);
        if (!gClampLane || gOwnEdit || !gEnabled || !item || isBusClip(item) || r >= 0) return r;
        NSString *u = mainUUIDOfClip(item); id root = rbm_root(); if (!u || !root) return r;
        long lm = 0; BOOL have = NO; NSMutableArray *myUIDs = [NSMutableArray array]; for (id rr in [msg0(item, "roles") copy]) { NSString *ru = uidOfRole(rr); if (ru) [myUIDs addObject:ru]; }
        BOOL expanded = rbsm_expanded(u);
        for (NSDictionary *d in rbg_allAnchored(root)) { id x = d[@"item"]; if (!isBusClip(x) || isMasterClip(x)) continue;
            BOOL hit = isSubMixClip(x) ? [myUIDs containsObject:busKeyOfClip(x)] : (!expanded && [mainUUIDOfClip(x) isEqual:u]);      // v278: a subrole mix guards its subrole; the role mix only while subrole lanes are collapsed
            if (!hit) continue; long l = rbg_lane(x); if (!have || l > lm) { lm = l; have = YES; } }      // v303: the mix is the TOP lane of its group; track the highest (least negative) mix lane
        { id rmix = rbm_clipFor(root, u); BOOL anySub = NO, mixedMine = NO; for (NSDictionary *d in rbg_allAnchored(root)) { id x = d[@"item"]; if (isSubMixClip(x) && [mainUUIDOfClip(x) isEqual:u]) { anySub = YES; if ([myUIDs containsObject:busKeyOfClip(x)]) mixedMine = YES; } }
          if (rmix && anySub && !mixedMine) { long tgt = rbg_lane(rmix) - 1; if (r < tgt) { rb_log(@"clamp: new %@ (subrole without mix) lane %ld -> %ld (directly under the role mix)", str(msg0(item, "displayName")), r, tgt); return tgt; } } }      // v403: clips of subroles without a mix sit above every subrole mix group
        if (have && r >= lm) { rb_log(@"clamp: new %@ lane %ld -> %ld (below mix)", str(msg0(item, "displayName")), r, lm - 1); return lm - 1; }
    } @catch (id e) {}
    return r;
}
static void rbo_installLane(void) {
    Class q = objc_getClass("FFAnchoredSequence"); Method m = class_getInstanceMethod(q, SEL_("findEmptyLaneForItem:inContainer:belowSpine:closestToSpine:excludedItems:"));
    if (m) { gO_findEmpty = (void *)method_getImplementation(m); SpliceKit_setImplementation(q, m, (IMP)rbo_findEmpty); }
    rb_log(@"order: findEmptyLane hook %d", m != NULL);
}
static void rbo_setClamp(id s, SEL c, BOOL b) { gClampLane = b; }

// ---- v303 ("Roles Redux"): with subrole lanes on, the Role Mix clip sits in its own "<Role> Mix" child lane,
// which belongs FIRST (index 0, directly under the storyline, above the other subrole lanes of the role).
// Switch: NSUserDefaults RBSubLaneFix = NO to disable.
static BOOL gSubLaneFix = YES;      // v303: default ON (the role mix subrole lane stays FIRST at index 0)
static NSString *rbo_subLanes(BOOL fix) {
    id mgr = rbl2_laneMgr(), f = rbo_audioFolder(); if (!mgr || !f) return @"no lane manager";
    id root = rbm_root(); NSMutableString *o = [NSMutableString string];
    @try {
        for (id L in rbo_childLanes(f)) {
            id kids = ((id(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("childLanesForOrganizedLane:"), L); if (![kids isKindOfClass:[NSArray class]] || [kids count] < 2) continue;
            NSString *lid = rbo_laneID(L); NSString *subuid = nil;
            for (NSDictionary *d in findBusClips(root)) { id c = d[@"clip"]; if (isMasterClip(c) || isSubMixClip(c)) continue; if (![mainUUIDOfClip(c) isEqual:lid]) continue; for (id r in [msg0(c, "roles") copy]) { subuid = uidOfRole(r); break; } }
            NSMutableArray *ids = [NSMutableArray array]; id mine = nil; for (id k in kids) { [ids addObject:[NSString stringWithFormat:@"%@(%@)", rbo_laneID(k), msg0(k, "displayName") ?: msg0(k, "name")]]; if ([rbo_laneID(k) isEqual:subuid]) mine = k; }
            NSMutableArray *arr = [NSMutableArray array]; for (id k in kids) [arr addObject:[NSString stringWithFormat:@"%d%d%d", ((BOOL(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("arrangedStateForOrganizedLane:"), k), ((BOOL(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("enabledStateForOrganizedLane:"), k), bool0(k, "isHidden")]];
            [o appendFormat:@"%@: laneArranged=%d kids=%@ mixSub=%@ mixLaneIndex=%ld kidStates(arr,en,hid)=%@\n", lid, ((BOOL(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("arrangedStateForOrganizedLane:"), L), [ids componentsJoinedByString:@", "], subuid, mine ? (long)[kids indexOfObject:mine] : -1L, [arr componentsJoinedByString:@" "]];
            if (fix && mine) { BOOL anyOn = NO; for (id k in kids) if (k != mine && ((BOOL(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("arrangedStateForOrganizedLane:"), k)) anyOn = YES;
                BOOL cur = ((BOOL(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("arrangedStateForOrganizedLane:"), mine);
                if (cur != anyOn) { ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("beginTransaction")); @try { ((void(*)(id,SEL,BOOL,id))objc_msgSend)(mgr, SEL_("setArrangedState:forOrganizedLane:"), anyOn, mine); } @finally { ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("endTransaction")); } ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("persistLaneStatesToSequence")); rb_log(@"sublane: mix subrole lane arranged -> %d (siblings %d)", anyOn, anyOn); } }
            if (fix && mine && [kids indexOfObject:mine] != 0 && ((BOOL(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("canMoveOrganizedLane:"), mine)) {
                ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("beginTransaction"));
                BOOL ok = NO;
                @try { ok = ((BOOL(*)(id,SEL,id,NSUInteger,id))objc_msgSend)(mgr, SEL_("moveChildLanes:toIndex:forOrganizedLane:"), @[mine], 0, L); }
                @finally { ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("endTransaction")); }
                ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("persistLaneStatesToSequence"));
                [o appendFormat:@"  moved mix subrole lane FIRST -> %d\n", ok]; rb_log(@"sublane: moved %@ first in %@ ok=%d", subuid, lid, ok); }
        }
        if (fix) { NSString *mm = nil; for (id l in rbo_childLanes(f)) if ([(str(msg0(l, "name")) ?: @"") isEqual:@"Master Mix"]) mm = rbo_laneID(l);
            NSDictionary *pos = rbo_positions(); if (mm && pos[mm] && [pos[mm] integerValue] != 0) { BOOL ok = rbo_moveRole(mm, 0); [o appendFormat:@"master lane moved first -> %d\n", ok]; } }      // v303
    } @catch (id e) { [o appendFormat:@"EXC %@", e]; }
    return o;
}
static NSString *c_oSubLanes(id s, SEL c, BOOL fix) { return RBX_MAIN(rbo_subLanes(fix)); }
static void c_oSubFix(id s, SEL c, BOOL on) { gSubLaneFix = on; rb_log(@"sublane fix=%d", on); }
static void rbo_subLanePoll(void) { if (!gEnabled) return; id d = [[NSUserDefaults standardUserDefaults] objectForKey:@"RBSubLaneFix"]; if (!gSubLaneFix || (d && ![d boolValue])) return; (void)rbo_subLanes(YES); }
static void rbo_installSub(Class meta) {
#ifdef ROLEBUS_TEST_ACCESSORS
    class_replaceMethod(meta, SEL_("rb_o_subLanes:"), (IMP)c_oSubLanes, "@@:B"); class_replaceMethod(meta, SEL_("rb_o_subLaneFix:"), (IMP)c_oSubFix, "v@:B");
#else
    (void)meta;
#endif
}
// test helpers (v277): set the arranged state of every child lane of a main role lane; remove a library role by uid
static NSString *rbo_setArr(id s, SEL c, NSString *mainUID, BOOL on) { return RBX_MAIN(({ id mgr = rbl2_laneMgr(), f = rbo_audioFolder(); NSString *r = @"no lane"; int n = 0;
    for (id L in rbo_childLanes(f)) if ([rbo_laneID(L) isEqual:mainUID]) { id kids = ((id(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("childLanesForOrganizedLane:"), L);
        ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("beginTransaction")); for (id k in kids) { ((void(*)(id,SEL,BOOL,id))objc_msgSend)(mgr, SEL_("setArrangedState:forOrganizedLane:"), on, k); n++; }
        ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("endTransaction")); ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("persistLaneStatesToSequence")); r = [NSString stringWithFormat:@"set %d kids arranged=%d", n, on]; }
    r; })); }
static NSString *rbo_rmRole(id s, SEL c, NSString *uid) { return RBX_MAIN(({ id lib = msg0(activeSequence(), "library");
    ((void(*)(id,SEL,id,id,id,id,id,id))objc_msgSend)(lib, SEL_("actionAddNewMainRoles:addNewSubRoles:reassignRoles:renameExistingRoles:changeColorOfExistingRoles:removeExistingRoles:"), nil, nil, nil, nil, nil, [NSSet setWithObject:uid]); @"removed requested"; })); }
static void rbo_installTestHelpers(Class meta) {
#ifdef ROLEBUS_TEST_ACCESSORS
    class_replaceMethod(meta, SEL_("rb_o_setArr:on:"), (IMP)rbo_setArr, "@@:@B"); class_replaceMethod(meta, SEL_("rb_o_rmRole:"), (IMP)rbo_rmRole, "@@:@");
#else
    (void)meta;
#endif
}
