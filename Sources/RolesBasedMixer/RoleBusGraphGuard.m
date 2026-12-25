// RoleBusGraphGuard (2026-11-29): FCP crash `-[TLKReloadLayoutGraphOperation reloadDependenciesForNode:]` (subarrayWithRange: {0, NSNotFound}, Focus off in the subrole-mixes view).
// Each container's TLKVerticalIndexTable caches its row keys sorted by lane distance (orderedVerticalIndexTableKeys / orderedRows); the keys compare the LIVE laneIndex of their lanes. When lane indexes are
// renumbered (-[TLKDataSyncOperation _resetLaneIndexes]) without a row being added or removed, the cached order is stale, FCP's binary search misses the node's own row and the exception aborts FCP.
// Before every dependency pass: a table whose cached order no longer matches the live lanes is re-sorted (caches dropped; FCP rebuilds them). Last resort per node: skip instead of abort.
static void (*gGGOrigAll)(id, SEL, id); static void (*gGGOrigNode)(id, SEL, id); static int gGGChecks, gGGResort, gGGSkip;
static NSString *gg_keyStr(id k) { id li = msg0(k, "laneInfo"); return [NSString stringWithFormat:@"%@#%ld/%@", str(msg0(li, "name")) ?: @"-", li ? (long)((long(*)(id,SEL))objc_msgSend)(li, SEL_("laneIndex")) : 0, [msg0(k, "verticalIndexValue") description] ?: @"-"]; }
static NSComparisonResult gg_cmp(id a, id b) { return ((NSComparisonResult(*)(id,SEL,id))objc_msgSend)(a, SEL_("compareDistanceToSpine:"), b); }
static BOOL gg_sorted(NSArray *keys) { for (NSUInteger i = 1; i < keys.count; i++) if (gg_cmp(keys[i - 1], keys[i]) == NSOrderedDescending) return NO; return YES; }
static NSString *gg_list(NSArray *keys) { NSMutableArray *a = [NSMutableArray array]; for (id k in keys) [a addObject:gg_keyStr(k)]; return [a componentsJoinedByString:@" "]; }
static BOOL gg_fix(id table, const char *why) { if (!table) return NO; NSArray *keys = msg0(table, "orderedVerticalIndexTableKeys"); if (keys.count < 2) return NO; gGGChecks++;
    if (((unsigned long(*)(id,SEL))objc_msgSend)(table, SEL_("sortOrder")) != 1 || gg_sorted(keys)) return NO;      // 1 = FCP sorts this table by distance to the spine
    NSString *was = gg_list(keys); ((void(*)(id,SEL,id))objc_msgSend)(table, SEL_("setOrderedVerticalIndexTableKeys:"), nil); ((void(*)(id,SEL,id))objc_msgSend)(table, SEL_("setOrderedRows:"), nil); gGGResort++;
    NSArray *now = msg0(table, "orderedVerticalIndexTableKeys"); if (gGGResort <= 60) rb_log(@"graph: stale row order re-sorted (%s) sorted now=%d\n   was %@\n   now %@", why, gg_sorted(now), was, gg_list(now)); return YES; }
static void gg_fixAll(id op, const char *why) { id db = msg0(op, "database"); for (id ci in [msg0(db, "containerInfoRecords") copy]) for (NSString *s in @[@"verticalIndexTableBelowSpine", @"verticalIndexTableAboveSpine"]) if ([ci respondsToSelector:NSSelectorFromString(s)]) gg_fix(msg0(ci, s.UTF8String), why); }
static _Thread_local int tGGVerified;      // 2026-12-06: set while a pass runs whose tables gg_fixAll just verified; per-node checks are then redundant
static void gg_all(id self, SEL c, id nodes) {
    BOOL verified = NO;
    @try { gg_fixAll(self, "dependency pass"); verified = YES; } @catch (id e) { rb_log(@"graph: gg_fixAll exception %@", e); }
    if (verified) tGGVerified++;
    @try { gGGOrigAll(self, c, nodes); } @finally { if (verified) tGGVerified--; }
}
static BOOL gg_found(id table, id node) { id key = ((id(*)(id,SEL,id))objc_msgSend)(table, SEL_("verticalIndexTableKeyForLayoutGraphNode:"), node); if (!key) return NO; NSArray *keys = msg0(table, "orderedVerticalIndexTableKeys");
    NSUInteger i = [keys indexOfObject:key inSortedRange:NSMakeRange(0, keys.count) options:0 usingComparator:^NSComparisonResult(id a, id b) { return gg_cmp(a, b); }]; return i != NSNotFound && i < [msg0(table, "orderedRows") count]; }
static void gg_node(id self, SEL c, id node) {
    if (tGGVerified) { gGGOrigNode(self, c, node); return; }
    BOOL ok = YES; @try { id table = msg0(msg0(node, "representedObject"), "verticalIndexTable"); if (table && !gg_found(table, node)) { gg_fix(table, "node not found"); ok = gg_found(table, node); } } @catch (id e) { ok = NO; rb_log(@"graph: gg_node guard exception %@", e); }
    if (!ok) { if (gGGSkip++ < 20) rb_log(@"graph: node %@ has no row in its table, dependencies skipped (FCP would abort here)", str(msg0(msg0(node, "representedObject"), "displayName"))); return; }
    gGGOrigNode(self, c, node); }
static void gg_install(void) { static BOOL done; if (done) return; Class q = objc_getClass("TLKReloadLayoutGraphOperation"); Method a = q ? class_getInstanceMethod(q, SEL_("_reloadDependenciesForLayoutGraphNodes:")) : NULL, n = q ? class_getInstanceMethod(q, SEL_("reloadDependenciesForNode:")) : NULL; if (!a || !n) return; done = YES;
    gGGOrigAll = (void(*)(id,SEL,id))method_getImplementation(a); SpliceKit_setImplementation(q, a, (IMP)gg_all); gGGOrigNode = (void(*)(id,SEL,id))method_getImplementation(n); SpliceKit_setImplementation(q, n, (IMP)gg_node); rb_log(@"graph: row-order guard installed"); }
#ifdef ROLEBUS_TEST_ACCESSORS
static NSString *gg_pLanes(id s, SEL c) { return rbmn_main(^NSString *{ id db = msg0(rbl2_tv(), "layoutDatabase"); NSMutableString *o = [NSMutableString stringWithFormat:@"checks=%d resorted=%d skipped=%d\n", gGGChecks, gGGResort, gGGSkip];
    NSArray *ls = [[msg0(db, "itemLaneInfoRecords") allObjects] sortedArrayUsingComparator:^(id a, id b) { return [@(((long(*)(id,SEL))objc_msgSend)(b, SEL_("laneIndex"))) compare:@(((long(*)(id,SEL))objc_msgSend)(a, SEL_("laneIndex")))]; }];
    for (id li in ls) { NSMutableArray *it = [NSMutableArray array]; for (id ci in [msg0(li, "itemComponentInfoRecords") allObjects]) { if (it.count < 6) [it addObject:str(msg0(ci, "displayName")) ?: @"?"]; } [o appendFormat:@"%ld %@ parent=%@ n=%lu [%@]\n", (long)((long(*)(id,SEL))objc_msgSend)(li, SEL_("laneIndex")), str(msg0(li, "name")), str(msg0(msg0(li, "parentLaneInfo"), "name")) ?: @"-", (unsigned long)[msg0(li, "itemComponentInfoRecords") count], [it componentsJoinedByString:@", "]]; }
    for (id ci in [msg0(db, "containerInfoRecords") copy]) { id t = [ci respondsToSelector:SEL_("verticalIndexTableBelowSpine")] ? msg0(ci, "verticalIndexTableBelowSpine") : nil; NSArray *k = t ? msg0(t, "orderedVerticalIndexTableKeys") : nil; if (k.count) [o appendFormat:@"rows sorted=%d: %@\n", gg_sorted(k), gg_list(k)]; }
    return o; }); }
#endif
// Lane recorder: 0.15 s and 0.9 s after every timeline reload the lane rows (lane name, index, top/bottom of its items, focus modes) go to the log when they changed, so a hand repro shows what moved.
static BOOL gGGRecOff = YES;      // off since 2026-11-29 (bug fixed); rb_v_rec:YES turns the recorder on
static NSString *gg_rows(void) { NSView *tv = rbl2_tv(); id db = msg0(tv, "layoutDatabase"); if (!db) return nil; NSMutableArray *a = [NSMutableArray array];
    NSArray *ls = [[msg0(db, "itemLaneInfoRecords") allObjects] sortedArrayUsingComparator:^(id x, id y) { return [@(((long(*)(id,SEL))objc_msgSend)(y, SEL_("laneIndex"))) compare:@(((long(*)(id,SEL))objc_msgSend)(x, SEL_("laneIndex")))]; }];
    for (id li in ls) { long ix = ((long(*)(id,SEL))objc_msgSend)(li, SEL_("laneIndex")); if (ix >= 0) continue; NSArray *cis = [msg0(li, "itemComponentInfoRecords") allObjects]; if (!cis.count) continue; double lo = 1e9, hi = -1e9, mh = -1; NSUInteger mixes = 0;
        for (id ci in cis) { CGRect f = ovc_frame(ci); if (!isfinite(f.origin.y) || f.size.height <= 0) continue; lo = MIN(lo, f.origin.y); hi = MAX(hi, f.origin.y + f.size.height); id ro = msg0(ci, "representedObject"); if (ro && isBusClip(ro)) { mixes++; mh = f.origin.y + f.size.height; } }
        [a addObject:[NSString stringWithFormat:@"%@#%ld n%lu%@ %.0f..%.0f", str(msg0(li, "name")), ix, (unsigned long)cis.count, mixes ? [NSString stringWithFormat:@" mix@%.0f", mh] : @"", hi, lo]]; }
    id mgr = rbl2_laneMgr(); NSMutableArray *fo = [NSMutableArray array]; for (id L in rbo_childLanes(rbo_audioFolder())) [fo addObject:[NSString stringWithFormat:@"%@=%d%@", rbfm_laneName(L), rbfm_mode(mgr, L), rbln_get(mgr, "showsComponentsForOrganizedLane:", L) ? @"x" : @""]];
    return [NSString stringWithFormat:@"%@ || focus %@", [a componentsJoinedByString:@" | "], [fo componentsJoinedByString:@" "]]; }
static void gg_recNow(const char *why) { static NSString *last; @try { NSString *s = gg_rows(); if (s && ![s isEqual:last]) { last = s; rb_log(@"rec %s: %@", why, s); } } @catch (id e) {} }
static void gg_recSoon(void) { if (gGGRecOff || !gEnabled) return; static int gen; int my = ++gen; dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ if (my == gen) gg_recNow("0.15"); }); dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ if (my == gen) gg_recNow("0.9"); }); }
#ifdef ROLEBUS_TEST_ACCESSORS
static NSString *gg_pRec(id s, SEL c, BOOL on) { gGGRecOff = !on; return on ? @"recorder on" : @"recorder off"; }
static void gg_registerTestAccessors(Class m) {
    class_replaceMethod(m, SEL_("rb_v_graph"), (IMP)gg_pLanes, "@@:");
    class_replaceMethod(m, SEL_("rb_v_rec:"), (IMP)gg_pRec, "@@:B");
}
#endif
