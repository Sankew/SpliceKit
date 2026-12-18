// RoleBusSubMix (v278): SUBROLE MIX clips ("<Subrole> Mix", on the subrole itself, keyed by the subrole uid). They exist ONLY while FCP's subrole lanes of
// that role are expanded (arranged) and the Role Mix clips are shown. Show/hide with undo registration off, stacks saved the same way Hide/Show does
// (entries keyed by subrole uid in the library's __RoleBus file). The mix subrole "<Role> Mix" (library subrole under each main role) carries the Role Mix clip.

// ---- which main roles have expanded subrole lanes: any NON-mix child lane arranged ----
static NSString *gSMActName; static BOOL gSMInGroup;      // act name of the next rbsm_show group ("Add Subrole Mix" from the M tile)
static NSSet *gSMExpanded; static CFAbsoluteTime gSMExpandedAt;
static NSSet *rbsm_expandedMains(void) {
    // v483 (from the lane-manager trace, WORK-NOTES "LANE TRACE"): a role's subrole lanes are SHOWN <=> its OWN main lane has arrangedState == YES AND showsComponents == YES
    // (FCP also reports hidden == YES for the parent then). Every Roles-panel control that splits/unsplits a role (row expand button, row disclosure, bottom Expand/Collapse Subroles,
    // Show/Hide Audio Lanes) ends up in setShowsComponents:/setArrangedState: on exactly that lane. organizedMode and the OTHER roles' lanes (Music arrange tile ...) are irrelevant.
    static __weak id lastRoot;
    id root = rbm_root();
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent(); if (gSMExpanded && lastRoot == root && now - gSMExpandedAt < 0.5) return gSMExpanded;
    NSMutableSet *s = [NSMutableSet set];
    @try { id mgr = rbl2_laneMgr(), f = rbo_audioFolder();
        if (mgr && f) for (id L in rbo_childLanes(f)) { BOOL arr = ((BOOL(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("arrangedStateForOrganizedLane:"), L), sh = ((BOOL(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("showsComponentsForOrganizedLane:"), L);
            if (arr && sh) { NSString *lid = rbo_laneID(L); if (lid) [s addObject:lid]; } }
    } @catch (id e) {}
    lastRoot = root; gSMExpanded = s; gSMExpandedAt = now; return s;
}
static BOOL rbsm_expanded(NSString *mainUID) { return mainUID && [rbsm_expandedMains() containsObject:mainUID]; }
// a freshly created mix subrole lane starts collapsed unless its siblings are expanded
static void rbsm_afterCreate(id mainRole, id sub) {
    @try { id mgr = rbl2_laneMgr(), f = rbo_audioFolder(); if (!mgr || !f) return;
        for (id L in rbo_childLanes(f)) if ([rbo_laneID(L) isEqual:uidOfRole(mainRole)]) { id kids = ((id(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("childLanesForOrganizedLane:"), L);
            BOOL anyOn = NO; id mine = nil; for (id k in kids) { if ([rbo_laneID(k) isEqual:uidOfRole(sub)]) mine = k; else if (((BOOL(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("arrangedStateForOrganizedLane:"), k)) anyOn = YES; }
            if (mine) { ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("beginTransaction")); ((void(*)(id,SEL,BOOL,id))objc_msgSend)(mgr, SEL_("setArrangedState:forOrganizedLane:"), anyOn, mine); ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("endTransaction")); } } } @catch (id e) {}
}

// ---- v303: per-project "Sub mix" flags (Roles-index button on each Dialogue subrole row), stored in the library's __RoleBus file under "submix" ----
static NSMutableDictionary *gSMFlags;      // seqKey -> NSMutableSet of subrole uids
static NSMutableSet *rbsm_flags(NSString *key) {
    if (!key) return [NSMutableSet set]; if (!gSMFlags) gSMFlags = [NSMutableDictionary dictionary];
    NSMutableSet *s = gSMFlags[key]; if (s) return s;
    id f = [NSDictionary dictionaryWithContentsOfFile:storePath(key)]; id a = [f isKindOfClass:[NSDictionary class]] ? f[@"submix"] : nil;
    s = [NSMutableSet setWithArray:[a isKindOfClass:[NSArray class]] ? a : @[]]; gSMFlags[key] = s; return s;
}
static BOOL rbsm_flagged(id root, NSString *uid) { NSString *k = root ? seqKeyOf(root) : nil; return k && uid && [rbsm_flags(k) containsObject:uid]; }
static void rbsm_setFlag(id root, NSString *uid, BOOL on) {
    NSString *k = root ? seqKeyOf(root) : nil; if (!k || !uid) return; NSMutableSet *s = rbsm_flags(k); if (on) [s addObject:uid]; else [s removeObject:uid];
    NSString *libDir = [[k stringByDeletingLastPathComponent] stringByDeletingLastPathComponent]; BOOL isDir = NO; if (![[NSFileManager defaultManager] fileExistsAtPath:libDir isDirectory:&isDir] || !isDir) { rb_log(@"submix flag not saved: no library folder"); return; }
    NSMutableDictionary *f = rb_storeForUpdate(k, seqNameOf(root));
    if (!f) return;
    [[NSFileManager defaultManager] createDirectoryAtPath:[k stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
    if (s.count) f[@"submix"] = s.allObjects; else [f removeObjectForKey:@"submix"]; [f writeToFile:storePath(k) atomically:YES]; rb_log(@"submix flag %@ = %d", uid, on);
}
// ---- which subroles get a mix (v280: Dialogue only; v303: those whose Roles-index "Sub mix" button is on): the mixer's subrole groups (>=2 used subroles, a subrole bus, or a non-default subrole), only for expanded roles ----
// FCP marks its built-in main roles: isBuiltInMainRole + the kind in the description "(dialogue)" (same uid on every library: AzxbPvadwQbKPP4kwdFxLVg)
static BOOL rbsm_isDialogueMain(id role) {      // FCP marks the kind on the built-in main role's subroles: "<Role>-1 (dialogue)"
    @try { id m = msg0(role, "mainRole") ?: role; if (!bool0(m, "isBuiltInMainRole")) return NO;
        for (id sr in [msg0(m, "subRoles") copy]) { NSString *d = [sr description]; if ([d rangeOfString:@"(dialogue)" options:NSCaseInsensitiveSearch].location != NSNotFound) return YES; }
        return NO; } @catch (id e) { return NO; }
}
// v561 (Brian 2026-11-21): subrole mixes for EVERY role, not only Dialogue. NSUserDefaults RBSubMixAllRoles = NO goes back to Dialogue only.
static BOOL rbsm_subMixMain(id role) {
    if (rbsm_isDialogueMain(role)) return YES;
    id v = [[NSUserDefaults standardUserDefaults] objectForKey:@"RBSubMixAllRoles"]; if (v && ![v boolValue]) return NO;
    @try { id m = msg0(role, "mainRole") ?: role; return isAudioRole(m) && ![nameOfRole(m) isEqual:kMasterMixName]; } @catch (id e) { return NO; }
}
static BOOL rbsm_busExists(id root, NSString *uid) {      // v383: a subrole mix exists as a clip, or as a hidden one saved by Hide (subMix), or a legacy saved bus that does something
    if (rbm_clipFor(root, uid)) return YES;
    NSDictionary *e = savedBusses(seqKeyOf(root), seqNameOf(root))[uid]; return e && ([e[@"subMix"] boolValue] || stackActive(e[@"stack"])); }
static BOOL rbsm_busEnabled(id root, NSString *uid) { id clip = rbm_clipFor(root, uid); if (clip) return clipOn(clip); return entryOn(savedBusses(seqKeyOf(root), seqNameOf(root))[uid]); }
static BOOL rbsm_tileLit(id root, NSString *uid) { return root && uid && rbsm_busExists(root, uid); }
static NSDictionary *rbsm_desired(id root) {      // v475: EVERY used Dialogue subrole has a mix clip while the role mixes are on (no M add/remove model); the view filter hides them while the Dialogue subrole lanes are collapsed or the Roles-row tile hid one
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    for (NSString *u in subRoleMap(root)) { NSDictionary *sb = subRoleMap(root)[u]; id role = sb[@"role"]; if (!role || rbIsMixSubrole(role) || !rbsm_subMixMain(role)) continue;
        d[u] = @{ @"role": role, @"name": sb[@"name"], @"main": sb[@"main"] }; }
    return d;
}
static NSArray *rbsm_present(id root) { NSMutableArray *a = [NSMutableArray array]; for (NSDictionary *c in findBusClips(root)) if (isSubMixClip(c[@"clip"])) [a addObject:c]; return a; }
static long gReplantLane;      // RoleBusOrderFix.m
static long gSMLane = -1;
// v385: the role mix always owns the top lane (-1) of its role group; a subrole mix goes just below it (-2) and pushes its own subrole's clips down
static long rbsm_subLaneFor(id root, id role) { NSString *mu = mainUUIDOfRole(role); if (mu && rbsm_expanded(mu)) return -1; if (mu && rbm_clipFor(root, mu)) return -2; return gSMLane; }      // v515: expanded = each subrole is its own lane group, the top lane of that group (-1) is where the order checker would put it 1.3 s later anyway (the visible swap Brian saw)      // v509: v507's -1 when expanded put the role mix UNDER its sub mixes (reverted)
// v305: a freshly anchored subrole mix lands BELOW the clips of its subrole; FCP's own "Move Up" (nudgeUp:) lifts it above them (own edit, undo registration is off in the caller)
static void rbsm_raise(id clip, NSString *key, BOOL main) { (void)clip; (void)key; (void)main; }      // v360: the Move Up lift never worked without a selection; everything uses rbsm_replant
static void rbsm_setLane(id s, SEL c, int l) { gSMLane = l; }
static NSString *rbsm_show(NSDictionary *want) {         // want: {subuid -> {role, name, main}}
    id seq = activeSequence(), root = msg0(seq, "primaryObject"); if (!root || !want.count) return @"";
    NSString *seqID = seqKeyOf(root), *seqName = seqNameOf(root);
    if (!rbs_sync(seqID, seq)) return @"Cannot confirm project start time.";
    NSDictionary *saved = savedBusses(seqID, seqName);
    if (!seqID || (!saved && [[NSFileManager defaultManager] fileExistsAtPath:seqID])) return @"saved busses unavailable";
    long lane = 0; NSMutableArray *parents = [NSMutableArray arrayWithObject:root]; id items = msg0(root, "containedItems"); if ([items isKindOfClass:[NSArray class]]) [parents addObjectsFromArray:items];
    for (id p in parents) for (id a in [msg0(p, "anchoredItems") copy]) { SEL ls = SEL_("anchoredLane"); if ([a respondsToSelector:ls]) { long l = ((long(*)(id,SEL))objc_msgSend)(a, ls); if (l < lane) lane = l; } }
    int made = 0, restored = 0, failed = 0; NSString *actName = gSMActName ?: @"Show Subrole Mixes"; BOOL grouped = NO;
    if (!gSMInGroup) @try { ((void(*)(id,SEL,id))objc_msgSend)(seq, SEL_("actionBegin:"), actName); grouped = YES; } @catch (id e) {}      // v512: inside Show's own group no group of its own
    if (!grouped && !gSMInGroup) return @"could not start submix edit";
    if (grouped) rb_beginShow(root);
    @try {
    for (NSString *u in want) {
        if (activeSequence() != seq) break;
        id role = want[u][@"role"]; NSString *cname = kSubMixName; id clip = nil; BOOL wasSaved = NO;
        if (saved[u][@"clipData"]) { clip = unarchive(saved[u][@"clipData"]); wasSaved = clip != nil; }
        if (clip && (isOffline(clip) || !rbMediaIsSilence(clip))) { clip = nil; wasSaved = NO; }
        if (!clip) { clip = newBusClip(seq, role, cname); id ss = unarchive(saved[u][@"stackData"]);
            if (clip && ss) @try { id dst = msg0(clip, "localAudioEffects"); for (id fx in [msg0(ss, "effects") copy]) ((void(*)(id,SEL,id))objc_msgSend)(dst, SEL_("addEffect:"), [fx copy]); } @catch (id e) {} }
        if (!clip) { failed++; continue; }
        if (saved[u][@"stack"]) {
            if (!rbm_syncStack(msg0(clip, "localAudioEffects"), saved[u][@"stack"])) { failed++; continue; }
            rbm_markDirty(msg0(clip, "localAudioEffects"));
        }
        ((void(*)(id,SEL,id))objc_msgSend)(clip, SEL_("setDisplayName:"), cname); fitClipToSequence(clip, seq);
        rbPreRole(clip, role);
        if (!rb_trackAnchor(root, clip, role, u, saved[u])) { failed++; continue; }
        NSError *err = nil; BOOL ok = NO; lane = rbsm_subLaneFor(root, role);      // v303/v385: anchored below the role mix (or at -1 without one) = above its subrole's clips
        @try { ok = ((BOOL(*)(id,SEL,id,CMTime,CMTime,id,long,NSError **))objc_msgSend)(seq, SEL_(kAnchorSel), clip, kCMTimeZero, kCMTimeZero, root, lane, &err); } @catch (id e) { rb_log(@"submix anchor exception %@", e); }
        if (ok) ok = rb_finishAnchor(seq, root, clip, role, u, saved[u]);
        if (ok) { noteMedia(clip); rbsm_replant(seq, root, clip, u, role, NO); }
        if (!ok) failed++; else if (wasSaved) restored++; else made++;
    }
    } @finally {
        if (grouped && !rb_endShow(seq, root, actName)) failed++;
    }
    return [NSString stringWithFormat:@"submix shown: %d restored, %d new, %d failed", restored, made, failed];
}
static NSString *gSMSig; static int gSMTries;
// v512: called by doShowCore INSIDE its "Show Role Mixes" group, before actionEnd: the Dialogue sub mixes are part of the same edit, so FCP redraws once (v511 made them a second edit right after: two overlapping animations, clips first above their mix, then a swap)
static NSString *rbsm_addInShow(id root) {
    if (!root) return @""; NSDictionary *desired = rbsm_desired(root); NSMutableSet *have = [NSMutableSet set];
    for (NSDictionary *c in rbsm_present(root)) { NSString *k = busKeyOfClip(c[@"clip"]); if (k) [have addObject:k]; }
    NSMutableDictionary *add = [NSMutableDictionary dictionary]; for (NSString *k in desired) if (![have containsObject:k]) add[k] = desired[k];
    if (!add.count) return @""; gSMInGroup = YES; NSString *r = @""; @try { r = rbsm_show(add); } @finally { gSMInGroup = NO; } return r;
}
static void rbsm_reconcile(void) {
    if (!gEnabled) return; id root = rbm_root(); if (!root || rb_restorePending(root)) return;
    NSArray *all = findBusClips(root); BOOL base = NO; for (NSDictionary *c in all) if (!isSubMixClip(c[@"clip"])) base = YES;
    NSDictionary *desired = base ? rbsm_desired(root) : @{}; NSArray *present = rbsm_present(root);
    NSMutableSet *have = [NSMutableSet set]; NSMutableArray *rm = [NSMutableArray array];
    for (NSDictionary *c in present) { NSString *k = busKeyOfClip(c[@"clip"]); if (k && desired[k]) [have addObject:k]; else [rm addObject:c]; }
    NSMutableDictionary *add = [NSMutableDictionary dictionary]; for (NSString *k in desired) if (![have containsObject:k]) add[k] = desired[k];
    if (!rm.count && !add.count) { gSMSig = nil; gSMTries = 0; return; }
    NSString *sig = [NSString stringWithFormat:@"%@|%@|%@", seqKeyOf(root), [[add.allKeys sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@","], @(rm.count)];
    if ([sig isEqual:gSMSig]) { if (++gSMTries > 3) return; } else { gSMSig = sig; gSMTries = 0; }
    rb_quiet(^{ if (rm.count) rb_log(@"submix hide: %@", hideClips(rm)); if (add.count) rb_log(@"%@", rbsm_show(add)); });
}
#ifdef ROLEBUS_TEST_ACCESSORS
static NSString *rbsm_probe(id s, SEL c) { return RBM_ON_MAIN(({ id root = rbm_root(); { id lib0 = msg0(activeSequence(), "library"); for (id r in [msg0(lib0, "mainRoles") copy]) if ([nameOfRole(r) isEqual:@"Dialogue"]) rb_log(@"dialogue main: builtin=%d dialogue=%d desc=%@", bool0(r, "isBuiltInMainRole"), rbsm_isDialogueMain(r), r); } NSDictionary *d = root ? rbsm_desired(root) : @{}; NSMutableString *o = [NSMutableString stringWithFormat:@"expandedMains=%@\ndesired=%@\npresent=", rbsm_expandedMains(), [d.allKeys componentsJoinedByString:@","]];
    for (NSDictionary *c2 in (root ? rbsm_present(root) : @[])) [o appendFormat:@"%@(%@) ", msg0(c2[@"clip"], "displayName"), busKeyOfClip(c2[@"clip"])]; o; })); }
static NSString *rbsm_now(id s, SEL c, NSString *pid) { return RBM_ON_MAIN(([str(msg0(activeSequence(), "mediaIdentifier")) isEqual:pid] ? ({ rbsm_reconcile(); @"reconciled"; }) : @"REFUSED: wrong project")); }
static NSString *rbsm_purge(id s, SEL c, NSString *pid);
static NSString *rbrm_pRoles(id s, SEL c);
#endif
static void rbsm_tileClick(NSString *uid) {      // M tile: on = add a fresh subrole mix (one undo step "Add Subrole Mix"); off = remove it and forget its settings (one undo step "Remove Subrole Mix")
    id root = rbm_root(); if (!root || !uid) return; id seq = activeSequence();
    if (rb_restorePending(root) || !rbs_sync(seqKeyOf(root), seq)) return;
    id clip = rbm_clipFor(root, uid);
    if (!clip && !rbsm_busExists(root, uid)) {
        NSDictionary *want = rbsm_desired(root); (void)want; NSDictionary *g = rbx_subGroups(YES); NSDictionary *one = nil;
        for (NSString *mu in g) for (NSDictionary *sb in g[mu]) if ([sb[@"uuid"] isEqual:uid] && !rbIsMixSubrole(sb[@"role"]) && rbsm_subMixMain(sb[@"role"])) one = @{ uid: @{ @"role": sb[@"role"], @"name": sb[@"name"], @"main": mu } };
        if (!one) return;
        NSMutableDictionary *ents = rbm_entries(root, NO); if (ents[uid]) { [ents removeObjectForKey:uid]; }      // fresh: 0 dB, no effects
        gSMActName = @"Add Subrole Mix"; rbsm_show(one); gSMActName = nil; rbm_rebuild(); return; }
    // remove + forget
    NSString *seqKey = seqKeyOf(root); NSMutableDictionary *ents = rbm_entries(root, NO);
    if (clip) {
        BOOL ok = NO;
        @try {
            ((void(*)(id,SEL,id))objc_msgSend)(seq, SEL_("actionBegin:"), @"Remove Subrole Mix");
            @try { ok = rb_removeClips(seq, root, @[clip]); }
            @finally {
                NSError *err = nil;
                BOOL saved = ((BOOL(*)(id,SEL,id,BOOL,NSError **))objc_msgSend)(seq, SEL_("actionEnd:save:error:"), @"Remove Subrole Mix", YES, &err);
                ok = ok && saved && !err;
            }
        } @catch (id e) { rb_log(@"remove submix exception %@", e); return; }
        if (!ok) return;
    }
    if (ents[uid]) {
        NSMutableDictionary *next = [ents mutableCopy];
        [next removeObjectForKey:uid];
        if (seq != activeSequence() || ![seqKey isEqual:seqKeyOf(root)] || !writeStore(seqKey, seqNameOf(root), next)) {
            rb_log(@"Subrole removal was not saved. Stored settings retained.");
            if (NSApp) NSBeep();
            return;
        }
        [ents removeObjectForKey:uid];
    }
    rbm_rebuild();
}
static void rbsm_toggleFlag(NSString *uid) { id root = rbm_root(); rbsm_setFlag(root, uid, !rbsm_flagged(root, uid)); gSMTries = 0; gSMSig = nil; rbsm_reconcile(); }
#ifdef ROLEBUS_TEST_ACCESSORS
static NSString *rbsm_toggleProbe(id s, SEL c, NSString *pid, NSString *uid) { return RBM_ON_MAIN(([str(msg0(activeSequence(), "mediaIdentifier")) isEqual:pid] ? ({ rbsm_tileClick(uid); [NSString stringWithFormat:@"flag=%d exists=%d enabled=%d lit=%d", rbsm_flagged(rbm_root(), uid), rbsm_busExists(rbm_root(), uid), rbsm_busEnabled(rbm_root(), uid), rbsm_tileLit(rbm_root(), uid)]; }) : @"REFUSED: wrong project")); }
#endif
static void rbsm_register(Class meta) {
#ifdef ROLEBUS_TEST_ACCESSORS
    class_replaceMethod(meta, SEL_("rb_sm_lane:"), (IMP)rbsm_setLane, "v@:i");
    class_replaceMethod(meta, SEL_("rb_sm_toggle:uid:"), (IMP)rbsm_toggleProbe, "@@:@@");
    class_replaceMethod(meta, SEL_("rb_sm_purge:"), (IMP)rbsm_purge, "@@:@"); class_replaceMethod(meta, SEL_("rb_sm_probe"), (IMP)rbsm_probe, "@@:"); class_replaceMethod(meta, SEL_("rb_sm_now:"), (IMP)rbsm_now, "@@:@");
    class_replaceMethod(meta, SEL_("rb_rm_roles"), (IMP)rbrm_pRoles, "@@:");
#else
    (void)meta;
#endif
}

#ifdef ROLEBUS_TEST_ACCESSORS
// v291: remove saved subrole busses of unsupported roles from the store
static NSString *rbsm_purge(id s, SEL c, NSString *pid) { return RBM_ON_MAIN(({ NSString *r; id seq = activeSequence(), root = rbm_root();
    if (![str(msg0(seq, "mediaIdentifier")) isEqual:pid]) r = @"REFUSED: wrong project"; else { id lib = msg0(seq, "library"); NSMutableDictionary *ents = rbm_entries(root, NO); NSMutableArray *gone = [NSMutableArray array];
        for (NSString *u in [ents.allKeys copy]) { if ([u isEqual:kMasterUID]) continue; id role = ((id(*)(id,SEL,id))objc_msgSend)(lib, SEL_("findRoleWithUID:"), u);
            if (role && bool0(role, "isSubRole") && !rbsm_subMixMain(role)) { [gone addObject:[NSString stringWithFormat:@"%@(%@)", nameOfRole(role), mainNameOfRole(role)]]; [ents removeObjectForKey:u]; } }
        if (gone.count) { BOOL ok = writeStore(seqKeyOf(root), seqNameOf(root), ents); @synchronized (gStore) { gStore[seqKeyOf(root)] = ents; } r = [NSString stringWithFormat:@"purged %@ saved=%d", gone, ok]; rbm_rebuild(); } else r = @"nothing to purge"; }
    r; })); }

static NSString *rbsm_liftProbe(id s, SEL c, NSString *name) { return RBM_ON_MAIN(({ id root = rbm_root(), clip = nil; for (NSDictionary *d in findBusClips(root)) if ([str(msg0(d[@"clip"], "displayName")) isEqual:name]) clip = d[@"clip"];
    NSString *r = @"not found"; if (clip) { long l0 = rbg_lane(clip); BOOL w = gOwnEdit; gOwnEdit = YES; id tl = activeTimeline(); gFakeSel = @[clip]; ((void(*)(id,SEL,id))objc_msgSend)(tl, SEL_("nudgeUp:"), nil); gFakeSel = nil; gOwnEdit = w; r = [NSString stringWithFormat:@"lane %ld -> %ld refusals?", l0, rbg_lane(clip)]; } r; })); }

static NSString *rbsm_nudgeProbe(id s, SEL c, NSString *name, NSString *sel) { return RBM_ON_MAIN(({ id root = rbm_root(), clip = nil; for (NSDictionary *d in rbg_allAnchored(root)) if ([str(msg0(d[@"item"], "displayName")) isEqual:name]) clip = d[@"item"];
    NSString *r = @"not found"; if (clip) { long l0 = rbg_lane(clip); BOOL w = gOwnEdit; gOwnEdit = YES; id tl = activeTimeline(); gFakeSel = @[clip]; ((void(*)(id,SEL,id))objc_msgSend)(tl, NSSelectorFromString(sel), nil); gFakeSel = nil; gOwnEdit = w; r = [NSString stringWithFormat:@"%@ lane %ld -> %ld", name, l0, rbg_lane(clip)]; } r; })); }
#endif

static NSUInteger roleCountOf(id c) { return [[msg0(c, "roles") allObjects] count]; }
// v353: a role mix is anchored while it still has the DEFAULT role (Dialogue), so FCP resolves the lane conflict against the wrong role group and the mix lands below its own role's clips; Move Up needs the selection, which must not change. Instead: once the real role is on the clip, take it out and anchor it again at lane -1 -- now FCP resolves the conflict inside its own role group and pushes that role's clips down (as for Dialogue). Returns YES if the mix ended above all clips of its role.
static BOOL rbsm_mixAbove(id root, id clip, NSString *key, BOOL main) { long lm = rbg_lane(clip);
    for (NSDictionary *d in rbg_allAnchored(root)) { id x = d[@"item"]; if (x == clip || isBusClip(x)) continue; BOOL same = NO; for (id rr in [msg0(x, "roles") copy]) if (main ? [mainUUIDOfRole(rr) isEqual:key] : [uidOfRole(rr) isEqual:key]) same = YES; if (same && rbg_lane(x) < 0 && rbg_lane(x) >= lm) return NO; }
    return YES; }
static BOOL gNoReplant; static NSMutableArray *gReplantBatch;      /* 2026-12-13: set by rbl_repair: replants skip their own lane sort, ONE sort at the end */
static NSString *rbsm_noReplant(id s, SEL c, BOOL on) { gNoReplant = on; return @"ok"; }
static void rbsm_replant(id seq, id container, id clip, NSString *key, id role, BOOL main) {
    id root = rbm_root(); if (!root || gNoReplant || (!gReplantLane && rbsm_mixAbove(root, clip, key, main))) return;
    if (!rb_removeClips(seq, root, @[clip])) { rb_log(@"replant: removal refused"); return; }
    NSError *err = nil;
    err = nil; BOOL ok2 = NO;
    @try { ok2 = ((BOOL(*)(id,SEL,id,CMTime,CMTime,id,long,NSError **))objc_msgSend)(seq, SEL_(kAnchorSel), clip, kCMTimeZero, kCMTimeZero, container, (gReplantLane ? gReplantLane : (!main && key && rbsm_subLaneFor(rbm_root(), role) == -2 ? (long)-2 : (long)-1)), &err); } @catch (id e) { rb_log(@"replant anchor exception %@", e); }
    BOOL r = NO; if (ok2 && !(roleCountOf(clip))) { @try { r = ((BOOL(*)(id,SEL,id,id,NSError **))objc_msgSend)(seq, SEL_("actionAddRole:toItems:error:"), role, @[clip], &err); } @catch (id e) {} }
    if (ok2 && gReplantBatch) { [gReplantBatch addObject:clip]; rb_log(@"replant: %@ re-anchored ok=%d roleAdded=%d (lane sort at the end)", str(msg0(clip, "displayName")), ok2, r); return; }
    if (ok2) { NSError *e3 = nil; BOOL r3 = NO; @try { r3 = ((BOOL(*)(id,SEL,id,id,NSError **))objc_msgSend)(seq, SEL_("actionResolveLaneConflictsInContainer:excludedItems:error:"), container, @[clip], &e3); } @catch (id e) { rb_log(@"replant resolve exception %@", e); } rb_log(@"replant: resolve conflicts excluding the mix ok=%d err=%@", r3, e3); }
    rb_log(@"replant: %@ re-anchored ok=%d roleAdded=%d lane now %ld above=%d", str(msg0(clip, "displayName")), ok2, r, rbg_lane(clip), rbsm_mixAbove(root, clip, key, main));
}

static NSString *rbsm_enProbe(id s, SEL c, NSString *name, NSString *act) { return RBM_ON_MAIN(({ id root = rbm_root(), seq = activeSequence(), clip = nil; for (NSDictionary *d in findBusClips(root)) if ([str(msg0(d[@"clip"], "displayName")) isEqual:name]) clip = d[@"clip"];
    NSString *r = @"not found"; if (clip) { r = [NSString stringWithFormat:@"before playback=%d export=%d", bool0(clip, "isPlaybackEnabled"), bool0(clip, "isEnabledExportValue")];
        if ([act isEqual:@"toggle"]) { NSError *err = nil; BOOL w = gOwnEdit; gOwnEdit = YES; BOOL ok = NO; @try { ok = ((BOOL(*)(id,SEL,id,NSError **))objc_msgSend)(seq, SEL_("actionToggleEnabled:error:"), @[clip], &err); } @catch (id e) { r = [r stringByAppendingFormat:@" EXC %@", e]; } gOwnEdit = w; r = [r stringByAppendingFormat:@" -> ok=%d err=%@ after playback=%d export=%d", ok, err, bool0(clip, "isPlaybackEnabled"), bool0(clip, "isEnabledExportValue")]; } } r; })); }

static void rbsm_setClipOn(id seq, id clip, BOOL on) {      // FCP's own Disable as a model action (one undo step when not inside a group)
    if (clipOn(clip) == on) return; NSError *err = nil; BOOL w = gOwnEdit; gOwnEdit = YES;
    @try { ((BOOL(*)(id,SEL,id,NSError **))objc_msgSend)(seq, SEL_("actionToggleEnabled:error:"), @[clip], &err); } @catch (id e) { rb_log(@"setClipOn exception %@", e); }
    gOwnEdit = w; }

static NSString *rbsm_arrangeSubs(id s, SEL c, BOOL expand) { return RBM_ON_MAIN(({ NSMutableString *o = [NSMutableString string]; id mgr = rbl2_laneMgr(), f = rbo_audioFolder(), lib = msg0(activeSequence(), "library");
    if (mgr && f) { ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("beginTransaction"));
        for (id L in rbo_childLanes(f)) { if (![rbo_laneID(L) isEqual:@"AzxbPvadwQbKPP4kwdFxLVg"]) continue; id kids = ((id(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("childLanesForOrganizedLane:"), L);
            for (id k in kids) { id role = ((id(*)(id,SEL,id))objc_msgSend)(lib, SEL_("findRoleWithUID:"), rbo_laneID(k)); if (rbIsMixSubrole(role)) continue; ((void(*)(id,SEL,BOOL,id))objc_msgSend)(mgr, SEL_("setArrangedState:forOrganizedLane:"), expand, k); [o appendString:@"."]; } }
        ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("endTransaction")); }
    gSMExpandedAt = 0; [o appendFormat:@" expanded=%d", rbsm_expanded(@"AzxbPvadwQbKPP4kwdFxLVg")]; o; })); }

// ---- v492: ROLE MIX reconcile. While the role mixes are shown, every audio main role that has real clips has a role mix, and a role without clips has none:
//   * a role that gains clips (role reassign, paste, connect, import) gets its role mix (doShow creates / restores the missing ones; settings come back from the store)
//   * a role that lost its last clip: its mix is hidden like Hide does (stack + clip saved in the store, clip removed)
// Runs from the 1 s poll, only after the difference survived one more poll second, with undo registration OFF and the selection frozen/restored (no undo entry, no selection change).
static NSSet *rbrm_usedMains(id root) {      // main uuids of audio roles carried by real (non-mix) content
    NSMutableSet *used = [NSMutableSet set], *mains = [NSMutableSet set]; id lib = msg0(activeSequence(), "library");
    for (NSString *k in @[@"containedItems", @"anchoredItems"]) { id c = msg0(root, k.UTF8String); if ([c respondsToSelector:@selector(countByEnumeratingWithState:objects:count:)]) for (id x in [c copy]) rbSubCollect(x, used, 1); }
    for (NSString *u in used) { id r = lib ? ((id(*)(id,SEL,id))objc_msgSend)(lib, SEL_("findRoleWithUID:"), u) : nil; if (!r || !isAudioRole(r) || rbIsMixSubrole(r)) continue; NSString *mu = mainUUIDOfRole(r); if (mu) [mains addObject:mu]; }
    return mains;
}
static NSString *gRMPend; static int gRMTries;
static void rbrm_reconcile(void) {
    if (!gEnabled || gEnforcing || gOwnEdit) return; id root = rbm_root(); if (!root || rb_restorePending(root)) return;
    NSArray *all = findBusClips(root); BOOL base = NO; for (NSDictionary *c in all) if (!isSubMixClip(c[@"clip"])) base = YES; if (!base) { gRMPend = nil; return; }
    id lib = msg0(activeSequence(), "library");
    if (!lib || ![msg0(lib, "mainRoles") count]) return;      // uninitialized library: never remove everything
    NSSet *used = rbrm_usedMains(root);
    NSMutableSet *have = [NSMutableSet set]; NSMutableArray *gone = [NSMutableArray array];
    for (NSDictionary *c in all) { id clip = c[@"clip"]; if (isSubMixClip(clip) || isMasterClip(clip)) continue; NSString *k = mainUUIDOfClip(clip); if (!k) continue; [have addObject:k]; if (![used containsObject:k]) [gone addObject:c]; }
    NSMutableSet *add = [used mutableCopy]; [add minusSet:have];
    if (!gone.count && !add.count) { gRMPend = nil; gRMTries = 0; return; }
    NSString *sig = [NSString stringWithFormat:@"%@|%@|%@", seqKeyOf(root), [[add.allObjects sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@","], @(gone.count)];
    if (![sig isEqual:gRMPend]) { gRMPend = sig; gRMTries = 0; return; }      // first sight: wait one more poll second (FCP may be in the middle of an edit)
    if (++gRMTries > 3) return;
    gSelFreeze++;
    @try {
        rbsel_keep(^NSString *{ rb_quiet(^{
            if (gone.count) rb_log(@"rolemix reconcile: role without clips, hiding %@ -> %@", [gone valueForKeyPath:@"clip.displayName"], hideClips(gone));
            if (add.count) rb_log(@"rolemix reconcile: roles with new clips %@ -> %@", add.allObjects, doShow()); });
            return @""; });
    } @finally { gSelFreeze--; }
    gRMPend = nil;
}

#ifdef ROLEBUS_TEST_ACCESSORS
static NSString *rbrm_pRoles(id s, SEL c) { return RBM_ON_MAIN(({ id root = rbm_root(); NSMutableString *o = [NSMutableString string]; for (NSDictionary *d in rbg_allAnchored(root)) { id x = d[@"item"]; if (isBusClip(x)) continue; NSMutableArray *rn = [NSMutableArray array]; for (id r in [msg0(x, "roles") copy]) [rn addObject:nameOfRole(r)]; CMTimeRange rr = ((CMTimeRange(*)(id,SEL))objc_msgSend)(x, SEL_("clippedRangeInGlobalSpace")); [o appendFormat:@"%@ @%.3f roles=%@\n", str(msg0(x, "displayName")), CMTimeGetSeconds(rr.start), [rn componentsJoinedByString:@","]]; }
    [o appendFormat:@"usedMains=%@ mixes=%@", rbrm_usedMains(root).allObjects, [[findBusClips(root) valueForKeyPath:@"clip.displayName"] componentsJoinedByString:@","]]; o; })); }
#endif
