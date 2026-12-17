// RoleBusOverlay (v439+): PROBE for "subrole clips drawn over their mix row" inside FCP's own layout pass.
// Layout path (FCP): TLKLayoutManager _layoutAnchoredItemComponents:inExpandedLane:/inCollapsedLane:layoutContext:usedRegion:
// -> _requestFrameForItemComponentFragment:proposedFrame: / _reserveSpaceForItemComponentFragment(s):inUsedRegion:isFlipped:
// Switch rb_ov_on: (default OFF). Probes: rb_ov_trace:, rb_ov_tdump.
static BOOL gOvTrace; static NSMutableString *gOvLog; static int gOvLogN; static NSMutableDictionary *gOvCnt;
static void ov_add(NSString *k) { if (!gOvCnt) gOvCnt = [NSMutableDictionary dictionary]; gOvCnt[k] = @([gOvCnt[k] intValue] + 1); }
static void ov_log(NSString *fmt, ...) { if (!gOvTrace) return; va_list a; va_start(a, fmt); NSString *s = [[NSString alloc] initWithFormat:fmt arguments:a]; va_end(a); if (!gOvLog) gOvLog = [NSMutableString string]; if (gOvLogN++ < 4000) [gOvLog appendFormat:@"%@\n", s]; }
static NSString *ov_frag(id f) { id ci = msg0(f, "itemComponentInfo"); id it = msg0(ci, "item") ?: msg0(msg0(ci, "representedObject"), "item"); id comp = msg0(ci, "representedObject");
    NSString *n = nil; @try { n = str(msg0(it, "displayName")) ?: str(msg0(comp, "displayName")); } @catch (id e) {} id li = msg0(f, "itemLaneInfo"); NSString *ln = str(msg0(li, "name")) ?: [NSString stringWithFormat:@"%p", li];
    return [NSString stringWithFormat:@"[%@ lane=%@]", n ?: NSStringFromClass([f class]), ln]; }
typedef CGRect (*ovRectFn)(id, SEL, id, CGRect);
static ovRectFn gOvReqOrig, gOvAppOrig;
static CGRect ov_req(id self, SEL c, id frag, CGRect r) { CGRect o = gOvReqOrig(self, c, frag, r); ov_add(@"_requestFrame"); ov_log(@"reqFrame %@ prop=%@ -> %@", ov_frag(frag), NSStringFromRect(r), NSStringFromRect(o)); return o; }
static CGRect ov_app(id self, SEL c, id frag, CGRect r) { CGRect o = gOvAppOrig(self, c, frag, r); ov_add(@"_applyConstraints"); ov_log(@"applyConstr %@ prop=%@ -> %@", ov_frag(frag), NSStringFromRect(r), NSStringFromRect(o)); return o; }
static void (*gOvExpOrig)(id, SEL, id, id, id, id), (*gOvColOrig)(id, SEL, id, id, id, id), (*gOvByLaneOrig)(id, SEL, id, id, id), (*gOvResOrig)(id, SEL, id, id, BOOL), (*gOvRes1Orig)(id, SEL, id, id, BOOL);
static NSString *ov_lane(id lane) { return [NSString stringWithFormat:@"%@", str(msg0(lane, "name")) ?: str(msg0(msg0(lane, "itemLaneInfo"), "name")) ?: NSStringFromClass([lane class])]; }
static void ov_exp(id self, SEL c, id comps, id lane, id ctx, id used) { ov_add(@"inExpandedLane"); ov_log(@"EXPANDED lane=%@ n=%lu", ov_lane(lane), (unsigned long)[comps count]); gOvExpOrig(self, c, comps, lane, ctx, used); }
static void ov_col(id self, SEL c, id comps, id lane, id ctx, id used) { ov_add(@"inCollapsedLane"); ov_log(@"COLLAPSED lane=%@ n=%lu", ov_lane(lane), (unsigned long)[comps count]); gOvColOrig(self, c, comps, lane, ctx, used); }
static void ov_byLane(id self, SEL c, id comps, id ctx, id used) { ov_add(@"byLane"); ov_log(@"BYLANE n=%lu", (unsigned long)[comps count]); gOvByLaneOrig(self, c, comps, ctx, used); }
static void ov_res(id self, SEL c, id frags, id used, BOOL fl) { ov_add(@"reserveFragments"); ov_log(@"reserveFragments n=%lu flipped=%d", (unsigned long)[frags count], fl); gOvResOrig(self, c, frags, used, fl); }
static void ov_res1(id self, SEL c, id frag, id used, BOOL fl) { ov_add(@"reserveFragment"); ov_log(@"reserveFragment %@ flipped=%d", ov_frag(frag), fl); gOvRes1Orig(self, c, frag, used, fl); }
typedef CGRect (*ovRect1Fn)(id, SEL, id);
static ovRect1Fn gOvCalcOrig; static void (*gOvMainOrig)(id, SEL), (*gOvPerfOrig)(id, SEL, id), (*gOvAboveOrig)(id, SEL, id, id), (*gOvBelowOrig)(id, SEL, id, id), (*gOvLaneFragOrig)(id, SEL, id), (*gOvSpineOrig)(id, SEL, id, id, id);
static CGRect ov_calc(id self, SEL c, id frag) { CGRect o = gOvCalcOrig(self, c, frag); ov_add(@"op_calcFrame"); ov_log(@"op calcFrame %@ -> %@", ov_frag(frag), NSStringFromRect(o)); return o; }
static void ov_main(id self, SEL c) { ov_add(@"op_main"); ov_log(@"OP main thread=%d", [NSThread isMainThread]); gOvMainOrig(self, c); }
static void ov_perf(id self, SEL c, id comps) { ov_add(@"op_performLayout"); ov_log(@"OP performLayoutForItemComponents n=%lu", (unsigned long)[comps count]); gOvPerfOrig(self, c, comps); }
static void ov_above(id self, SEL c, id comps, id ctx) { ov_add(@"op_above"); ov_log(@"OP above n=%lu", (unsigned long)[comps count]); gOvAboveOrig(self, c, comps, ctx); }
static void ov_below(id self, SEL c, id comps, id ctx) { ov_add(@"op_below"); ov_log(@"OP below n=%lu", (unsigned long)[comps count]); gOvBelowOrig(self, c, comps, ctx); }
static void ov_lf(id self, SEL c, id ctx) { ov_add(@"op_makeLaneFrags"); ov_log(@"OP makeLaneFragments"); gOvLaneFragOrig(self, c, ctx); }
static ovRect1Fn gOvALaneOrig, gOvAItemOrig; static ovRectFn gOvAAppOrig, gOvAPrimOrig;
static NSString *ov_lfrag(id lf) { id li = msg0(lf, "itemLaneInfo"); return [NSString stringWithFormat:@"[lane=%@ idx=%ld]", str(msg0(li, "name")) ?: @"-", (long)((long(*)(id,SEL))objc_msgSend)(li, SEL_("laneIndex"))]; }
static CGRect ov_alane(id self, SEL c, id lf) { CGRect o = gOvALaneOrig(self, c, lf); ov_add(@"A_calcLane"); ov_log(@"A calcLane %@ -> %@", ov_lfrag(lf), NSStringFromRect(o)); return o; }
static CGRect ov_aitem(id self, SEL c, id frag) { CGRect o = gOvAItemOrig(self, c, frag); ov_add(@"A_calcItem"); ov_log(@"A calcItem %@ -> %@", ov_frag(frag), NSStringFromRect(o)); return o; }
static CGRect ov_aapp(id self, SEL c, id frag, CGRect r) { CGRect o = gOvAAppOrig(self, c, frag, r); ov_add(@"A_applyConstr"); ov_log(@"A applyConstr %@ %@ -> %@", ov_frag(frag), NSStringFromRect(r), NSStringFromRect(o)); return o; }
static CGRect ov_aprim(id self, SEL c, id frag, CGRect r) { CGRect o = gOvAPrimOrig(self, c, frag, r); ov_add(@"A_applyPrim"); ov_log(@"A applyPrim %@ %@ -> %@", ov_frag(frag), NSStringFromRect(r), NSStringFromRect(o)); return o; }
static BOOL gOvInstalled;
static void ov_install(void) { if (gOvInstalled) return; Class m = objc_getClass("TLKLayoutManager"), o = objc_getClass("TLKLayoutOperation"); if (!m) return;
#define OVH(cls, sel, store, fn) { Method mm = class_getInstanceMethod(cls, SEL_(sel)); if (mm) { store = (void *)method_getImplementation(mm); method_setImplementation(mm, (IMP)fn); } else rb_log(@"ov: missing %s", sel); }
    OVH(m, "_requestFrameForItemComponentFragment:proposedFrame:", gOvReqOrig, ov_req)
    OVH(o, "_applyConstraintsForItemComponentFragment:proposedFrame:", gOvAppOrig, ov_app)
    OVH(m, "_layoutAnchoredItemComponents:inExpandedLane:layoutContext:usedRegion:", gOvExpOrig, ov_exp)
    OVH(m, "_layoutAnchoredItemComponents:inCollapsedLane:layoutContext:usedRegion:", gOvColOrig, ov_col)
    OVH(m, "_layoutAnchoredItemComponentsByLane:inLayoutContext:usedRegion:", gOvByLaneOrig, ov_byLane)
    OVH(m, "_reserveSpaceForItemComponentFragments:inUsedRegion:isFlipped:", gOvResOrig, ov_res)
    OVH(m, "_reserveSpaceForItemComponentFragment:inUsedRegion:isFlipped:", gOvRes1Orig, ov_res1)
    OVH(o, "_calculatedFrameForItemComponentFragment:", gOvCalcOrig, ov_calc)
    OVH(o, "main", gOvMainOrig, ov_main)
    OVH(o, "_performLayoutForItemComponents:", gOvPerfOrig, ov_perf)
    OVH(o, "_layoutAnchoredItemComponentsAboveSpine:inLayoutContext:", gOvAboveOrig, ov_above)
    OVH(o, "_layoutAnchoredItemComponentsBelowSpine:inLayoutContext:", gOvBelowOrig, ov_below)
    OVH(o, "_makeLaneFragmentsIfNeededForLayoutContext:", gOvLaneFragOrig, ov_lf)
    { Class a = objc_getClass("TLKLayoutAnchorsOperation");
    OVH(a, "_calculatedFrameForLaneFragment:", gOvALaneOrig, ov_alane)
    OVH(a, "_calculatedFrameForItemComponentFragment:", gOvAItemOrig, ov_aitem)
    OVH(a, "_applyConstraintsForItemComponentFragment:proposedFrame:", gOvAAppOrig, ov_aapp)
    OVH(a, "_applyPrimaryComponentConstraintForItemComponentFragment:proposedFrame:", gOvAPrimOrig, ov_aprim) }
    gOvInstalled = YES; }
static NSString *ov_pTrace(id s, SEL c, BOOL on) { gOvTrace = on; if (on) { gOvLog = [NSMutableString string]; gOvLogN = 0; gOvCnt = [NSMutableDictionary dictionary]; } return RBM_ON_MAIN(({ ov_install(); @"ok"; })); }
static NSString *ov_pTdump(id s, SEL c) { [[NSString stringWithFormat:@"%@\n%@", gOvCnt, gOvLog ?: @""] writeToFile:@"/tmp/ov.log" atomically:YES encoding:NSUTF8StringEncoding error:nil]; return [NSString stringWithFormat:@"%@\n%@", gOvCnt, gOvLog ?: @""]; }
static NSString *ov_pOn(id s, SEL c, BOOL on) { gOvOn = on; return [NSString stringWithFormat:@"ov on=%d", on]; }
__attribute__((constructor)) static void ov_ctor(void) { Class c = objc_getClass("FFAnchoredSequenceAudioSource"); if (!c) return; Class m = object_getClass(c);
    class_replaceMethod(m, SEL_("rb_ov_trace:"), (IMP)ov_pTrace, "@@:B"); class_replaceMethod(m, SEL_("rb_ov_tdump"), (IMP)ov_pTdump, "@@:"); class_replaceMethod(m, SEL_("rb_ov_on:"), (IMP)ov_pOn, "@@:B"); }
static NSString *ov_pReload(id s, SEL c) { return RBM_ON_MAIN(({ NSView *tv = rbl2_tv(); NSString *r = @"no tv"; if ([tv respondsToSelector:SEL_("reloadData")]) { ((void(*)(id,SEL))objc_msgSend)(tv, SEL_("reloadData")); r = [NSString stringWithFormat:@"reloaded %@", NSStringFromClass(tv.class)]; } r; })); }
__attribute__((constructor)) static void ov_ctor2(void) { Class c = objc_getClass("FFAnchoredSequenceAudioSource"); if (c) class_replaceMethod(object_getClass(c), SEL_("rb_ov_reload"), (IMP)ov_pReload, "@@:"); }
static NSString *ov_rect(CGRect r) { return NSStringFromRect(r); }
static NSString *ov_cons(id arr) { NSMutableString *o = [NSMutableString string]; for (id k in [arr isKindOfClass:[NSSet class]] ? [arr allObjects] : arr) [o appendFormat:@"{%@} ", [k description]]; return o; }
static NSString *ov_pDb0(id s, SEL c) { return rbmn_main(^NSString *{ NSView *tv = rbl2_tv(); NSMutableString *o = [NSMutableString string]; id db = msg0(tv, "layoutDatabase");
    [o appendFormat:@"db=%@\n", NSStringFromClass([db class])]; id lanes = msg0(db, "itemLaneInfoRecords");
    for (id li in [lanes isKindOfClass:[NSSet class]] ? [lanes allObjects] : lanes) { id bm = msg0(li, "boxMetrics"); double (*dd)(id,SEL) = (void *)objc_msgSend;
        [o appendFormat:@"LANE %@ idx=%ld region=%ld exp=%d parent=%@ box(h=%.0f minH=%.0f maxH=%.0f top=%.0f/%.0f bot=%.0f/%.0f disp=%lu) cons=%@\n", str(msg0(li, "name")), (long)((long(*)(id,SEL))objc_msgSend)(li, SEL_("laneIndex")), (long)((long(*)(id,SEL))objc_msgSend)(li, SEL_("layoutRegion")), bool0(li, "isExpanded"), str(msg0(msg0(li, "parentLaneInfo"), "name")) ?: @"-",
            bm ? dd(bm, SEL_("height")) : -1, bm ? dd(bm, SEL_("minHeight")) : -1, bm ? dd(bm, SEL_("maxHeight")) : -1, bm ? dd(bm, SEL_("topMargin")) : -1, bm ? dd(bm, SEL_("topPadding")) : -1, bm ? dd(bm, SEL_("bottomMargin")) : -1, bm ? dd(bm, SEL_("bottomPadding")) : -1, bm ? (unsigned long)((NSUInteger(*)(id,SEL))objc_msgSend)(bm, SEL_("displayType")) : 0, ov_cons(msg0(li, "layoutConstraints"))]; }
    id comps = msg0(db, "itemComponentInfoRecords");
    for (id ci in [comps isKindOfClass:[NSSet class]] ? [comps allObjects] : comps) { id li = msg0(ci, "laneInfo"); double (*dd)(id,SEL) = (void *)objc_msgSend;
        [o appendFormat:@"COMP %@ lane=%@ region=%ld h=%.0f cons=%@\n", str(msg0(ci, "displayName")), str(msg0(li, "name")) ?: @"-", (long)((long(*)(id,SEL))objc_msgSend)(ci, SEL_("layoutRegion")), dd(ci, SEL_("height")), ov_cons(msg0(ci, "layoutConstraints"))]; }
    return o; }); }
static NSString *ov_pDb(id s, SEL c) { NSString *r = ov_pDb0(s, c); [r writeToFile:@"/tmp/ov.db" atomically:YES encoding:NSUTF8StringEncoding error:nil]; return [NSString stringWithFormat:@"%lu chars -> /tmp/ov.db", (unsigned long)r.length]; }
__attribute__((constructor)) static void ov_ctor3(void) { Class c = objc_getClass("FFAnchoredSequenceAudioSource"); if (c) class_replaceMethod(object_getClass(c), SEL_("rb_ov_db"), (IMP)ov_pDb, "@@:"); }
static id ov_itemOf(id ci) { id ro = msg0(ci, "representedObject"); if (ro && [ro respondsToSelector:SEL_("roles")]) return ro; id ii = msg0(ci, "itemInfo"); id r2 = msg0(ii, "representedObject"); if (r2 && [r2 respondsToSelector:SEL_("roles")]) return r2; return nil; }
static NSString *ov_pWho(id s, SEL c) { return rbmn_main(^NSString *{ NSMutableString *o = [NSMutableString string]; id db = msg0(rbl2_tv(), "layoutDatabase"); for (id ci in [msg0(db, "itemComponentInfoRecords") allObjects]) { id ro = msg0(ci, "representedObject"), ii = msg0(ci, "itemInfo"); id it = ov_itemOf(ci);
    [o appendFormat:@"%@ ro=%@ ii=%@ ii.ro=%@ item=%@ sub=%d bus=%d roles=%@\n", str(msg0(ci, "displayName")), NSStringFromClass([ro class]), NSStringFromClass([ii class]), NSStringFromClass([msg0(ii, "representedObject") class]), NSStringFromClass([it class]), it ? isSubMixClip(it) : -1, it ? isBusClip(it) : -1, it ? [rbst_roleUIDs(it) allObjects] : @""]; } return o; }); }
__attribute__((constructor)) static void ov_ctor4(void) { Class c = objc_getClass("FFAnchoredSequenceAudioSource"); if (c) class_replaceMethod(object_getClass(c), SEL_("rb_ov_who"), (IMP)ov_pWho, "@@:"); }
// ---- Hook A (v446): drop the "towardsSpine" constraint that stacks a subrole clip above its own subrole's mix clip ----
static int gOvDropped, gOvAddCalls; static void (*gOvAddOrig)(id, SEL, id), (*gOvAddsOrig)(id, SEL, id);
static BOOL ov_dropThis(id ci, id k) { if (!gOvOn || gRBNBusy) return NO; if (![msg0(k, "identifier") isEqual:@"TLKLayoutOperationConstraint.towardsSpine"]) return NO; id ref = msg0(k, "referenceObject"); if (![ref isKindOfClass:objc_getClass("TLKItemComponentInfo")]) return NO;
    id mix = ov_itemOf(ref); if (!mix || !isSubMixClip(mix)) return NO; id me = ov_itemOf(ci); if (!me || isBusClip(me)) return NO;
    NSSet *mu = rbst_roleUIDs(mix), *cu = rbst_roleUIDs(me); for (id u in mu) if ([cu containsObject:u]) return YES; return NO; }
static void ov_add1(id self, SEL c, id k) { gOvAddCalls++; if (ov_dropThis(self, k)) { gOvDropped++; return; } gOvAddOrig(self, c, k); }
static void ov_adds(id self, SEL c, id ks) { gOvAddCalls++; id arr = [ks isKindOfClass:[NSSet class]] ? [ks allObjects] : ks; if (![arr isKindOfClass:[NSArray class]]) { gOvAddsOrig(self, c, ks); return; }
    NSMutableArray *keep = nil; for (id k in arr) { if (ov_dropThis(self, k)) { gOvDropped++; if (!keep) { keep = [NSMutableArray array]; for (id j in arr) { if (j == k) break; [keep addObject:j]; } } } else if (keep) [keep addObject:k]; }
    if (!keep) { gOvAddsOrig(self, c, ks); return; } gOvAddsOrig(self, c, [ks isKindOfClass:[NSSet class]] ? [NSSet setWithArray:keep] : keep); }
static id gOvCur; static CGRect (*gOvCOrig)(id, SEL, CGRect, id); static ovRectFn gOvA2Orig; static int gOvSkipped;
static CGRect ov_a2(id self, SEL c, id frag, CGRect r) { id prev = gOvCur; gOvCur = msg0(frag, "itemComponentInfo"); CGRect o = gOvA2Orig(self, c, frag, r); gOvCur = prev; return o; }
static CGRect ov_con(id self, SEL c, CGRect r, id ctx) { if (gOvOn && !gRBNBusy && gOvCur && ov_dropThis(gOvCur, self)) { gOvSkipped++; return r; } return gOvCOrig(self, c, r, ctx); }
static BOOL gOvHookA;
static void ov_installA(void) { if (gOvHookA) return; Class q = objc_getClass("TLKItemComponentInfo"); if (!q) return; Method m1 = class_getInstanceMethod(q, SEL_("addLayoutConstraint:")), m2 = class_getInstanceMethod(q, SEL_("addLayoutConstraints:"));
    if (m1) { gOvAddOrig = (void *)method_getImplementation(m1); method_setImplementation(m1, (IMP)ov_add1); } if (m2) { gOvAddsOrig = (void *)method_getImplementation(m2); method_setImplementation(m2, (IMP)ov_adds); }
    Method m3 = class_getInstanceMethod(objc_getClass("TLKLayoutAnchorsOperation"), SEL_("_applyConstraintsForItemComponentFragment:proposedFrame:")); if (m3) { gOvA2Orig = (void *)method_getImplementation(m3); method_setImplementation(m3, (IMP)ov_a2); }
    Method m4 = class_getInstanceMethod(objc_getClass("TLKLayoutConstraint"), SEL_("constrainRect:inLayoutContext:")); if (m4) { gOvCOrig = (void *)method_getImplementation(m4); method_setImplementation(m4, (IMP)ov_con); } gOvHookA = YES; }
static NSString *ov_pOn2(id s, SEL c, BOOL on) { return rbmn_main(^NSString *{ ov_installA(); gOvOn = on;  NSView *tv = rbl2_tv(); if ([tv respondsToSelector:SEL_("reloadData")]) ((void(*)(id,SEL))objc_msgSend)(tv, SEL_("reloadData")); return [NSString stringWithFormat:@"ov on=%d hooked=%d addCalls=%d dropped=%d skipped=%d", on, gOvHookA, gOvAddCalls, gOvDropped, gOvSkipped]; }); }
__attribute__((constructor)) static void ov_ctor5(void) { Class c = objc_getClass("FFAnchoredSequenceAudioSource"); if (c) class_replaceMethod(object_getClass(c), SEL_("rb_ov_on:"), (IMP)ov_pOn2, "@@:B"); }
// rb_ov_hit:name:idx:fx:fy: -> hit test (itemAtPoint:, partArrayAtPoint:) at fraction fx,fy of the idx-th item layer with that display name
static NSString *ov_pHit(id s, SEL c, NSString *name, int idx, double fx, double fy) { return rbmn_main(^NSString *{ NSView *tv = rbl2_tv(); NSMutableArray *ls = [NSMutableArray array]; if (tv.layer) rbst_collect(tv.layer, 0, ls); int k = 0;
    for (CALayer *l in ls) { id it = rbc_item(l); if (![str(msg0(it, "displayName")) isEqual:name]) continue; if (k++ != idx) continue;
        CGRect rr = [tv.layer convertRect:l.bounds fromLayer:l]; NSPoint pv = NSMakePoint(rr.origin.x + rr.size.width * fx, rr.origin.y + rr.size.height * fy); 
        id hit = ((id(*)(id,SEL,NSPoint))objc_msgSend)(tv, SEL_("itemAtPoint:"), pv); id parts = nil; @try { parts = ((id(*)(id,SEL,NSPoint))objc_msgSend)(tv, SEL_("partArrayAtPoint:"), pv); } @catch (id e) { parts = [e description]; }
        return [NSString stringWithFormat:@"layer %@ z=%.0f pt %@ -> item=%@ parts=%@", NSStringFromRect(rr), l.zPosition, NSStringFromPoint(pv), str(msg0(hit, "displayName")), parts]; }
    return @"no such layer"; }); }
__attribute__((constructor)) static void ov_ctor6(void) { Class c = objc_getClass("FFAnchoredSequenceAudioSource"); if (c) class_replaceMethod(object_getClass(c), SEL_("rb_ov_hit:idx:fx:fy:"), (IMP)ov_pHit, "@@:@idd"); }
static NSString *ov_pSelAt(id s, SEL c, NSString *name, double start) { return rbmn_main(^NSString *{ id root = rbm_root(); NSMutableArray *sel = [NSMutableArray array];
    for (NSDictionary *d in rbg_allAnchored(root)) { id it = d[@"item"]; if (![str(msg0(it, "displayName")) isEqual:name]) continue; double st = -1; @try { CMTimeRange q = ((CMTimeRange(*)(id,SEL))objc_msgSend)(it, SEL_("clippedRangeInGlobalSpace")); st = CMTimeGetSeconds(q.start); } @catch (id e) {} if (fabs(st - start) < 0.02) [sel addObject:it]; }
    ((void(*)(id,SEL,id))objc_msgSend)(activeTimeline(), SEL_("setSelectedItems:"), sel); return [NSString stringWithFormat:@"selected %lu", (unsigned long)sel.count]; }); }
__attribute__((constructor)) static void ov_ctor7(void) { Class c = objc_getClass("FFAnchoredSequenceAudioSource"); if (c) class_replaceMethod(object_getClass(c), SEL_("rb_ov_selAt:start:"), (IMP)ov_pSelAt, "@@:@d"); }
// ---- Hook B (v451): after a lane's frame is known, stretch the subrole mix fragment over the whole lane (rows of overlapping clips) ----
static ovRect1Fn gOvBLaneOrig; static int gOvGrown; static NSString *gOvGrowLog;
typedef CGRect (*ovGetR)(id, SEL); typedef void (*ovSetR)(id, SEL, CGRect);
static CGRect ov_blane(id self, SEL c, id lf) { CGRect o = gOvBLaneOrig(self, c, lf); if (!gOvOn || !isfinite(o.origin.y) || !isfinite(o.size.height) || o.size.height <= 0) return o;
    @try { id frs = msg0(lf, "itemComponentFragments"); for (id fr in [frs isKindOfClass:[NSSet class]] ? [frs allObjects] : frs) { id it = ov_itemOf(msg0(fr, "itemComponentInfo")); if (!it || !isSubMixClip(it)) continue;
        CGRect f = ((ovGetR)objc_msgSend)(fr, SEL_("frame")); CGRect n = f; n.origin.y = o.origin.y; n.size.height = o.size.height; if (fabs(n.origin.y - f.origin.y) < 0.5 && fabs(n.size.height - f.size.height) < 0.5) continue;
        ((ovSetR)objc_msgSend)(fr, SEL_("setFrame:"), n); CGRect lfr = ((ovGetR)objc_msgSend)(fr, SEL_("layerFrame")); CGRect nl = lfr; nl.origin.y = o.origin.y; nl.size.height = o.size.height; ((ovSetR)objc_msgSend)(fr, SEL_("setLayerFrame:"), nl); gOvGrown++;
        gOvGrowLog = [NSString stringWithFormat:@"frame %@ -> %@ layerFrame %@ -> %@ lane %@", NSStringFromRect(f), NSStringFromRect(n), NSStringFromRect(lfr), NSStringFromRect(nl), NSStringFromRect(o)]; } } @catch (id e) {} return o; }
static BOOL gOvHookB; static void ov_installB(void) { if (gOvHookB) return; Method m = class_getInstanceMethod(objc_getClass("TLKLayoutAnchorsOperation"), SEL_("_calculatedFrameForLaneFragment:")); if (m) { gOvBLaneOrig = (void *)method_getImplementation(m); method_setImplementation(m, (IMP)ov_blane); } gOvHookB = YES; }
static NSString *ov_pOn3(id s, SEL c, BOOL on) { return rbmn_main(^NSString *{ ov_installA(); ov_installB(); gOvOn = on;  NSView *tv = rbl2_tv(); if ([tv respondsToSelector:SEL_("reloadData")]) ((void(*)(id,SEL))objc_msgSend)(tv, SEL_("reloadData")); return [NSString stringWithFormat:@"ov on=%d skipped=%d grown=%d %@", on, gOvSkipped, gOvGrown, gOvGrowLog ?: @""]; }); }
__attribute__((constructor)) static void ov_ctor8(void) { Class c = objc_getClass("FFAnchoredSequenceAudioSource"); if (c) class_replaceMethod(object_getClass(c), SEL_("rb_ov_on:"), (IMP)ov_pOn3, "@@:B"); }
// ---- perf probes: main-loop turn counter (proxy for frame rate), reload/zoom timing ----
static int gOvTurns; static CFRunLoopObserverRef gOvObs; static double gOvT0;
static NSString *ov_pTurns(id s, SEL c, BOOL start) { return rbmn_main(^NSString *{ if (start) { gOvTurns = 0; gOvT0 = CFAbsoluteTimeGetCurrent(); if (!gOvObs) { gOvObs = CFRunLoopObserverCreateWithHandler(NULL, kCFRunLoopBeforeWaiting, YES, 0, ^(CFRunLoopObserverRef o, CFRunLoopActivity a) { gOvTurns++; }); CFRunLoopAddObserver(CFRunLoopGetMain(), gOvObs, kCFRunLoopCommonModes); } return @"started"; }
    double dt = CFAbsoluteTimeGetCurrent() - gOvT0; return [NSString stringWithFormat:@"turns=%d in %.2fs = %.1f/s", gOvTurns, dt, gOvTurns / dt]; }); }
static void ov_spin(double s) { CFRunLoopRunInMode(kCFRunLoopDefaultMode, s, false); }
static NSString *ov_pBench(id s, SEL c) { return rbmn_main(^NSString *{ NSView *tv = rbl2_tv(); NSMutableString *o = [NSMutableString string]; double t;
    t = CFAbsoluteTimeGetCurrent(); for (int i = 0; i < 10; i++) { ((void(*)(id,SEL))objc_msgSend)(tv, SEL_("reloadData")); ov_spin(0.15); } [o appendFormat:@"reloadData+spin0.15 x10: %.1f ms each (minus 150)\n", (CFAbsoluteTimeGetCurrent() - t) * 100.0 - 150.0 + 0.0];
    t = CFAbsoluteTimeGetCurrent(); for (int i = 0; i < 6; i++) { ((void(*)(id,SEL,id))objc_msgSend)(tv, SEL_("zoomIn:"), nil); ov_spin(0.1); } [o appendFormat:@"zoomIn x6: %.1f ms each (minus 100)\n", (CFAbsoluteTimeGetCurrent() - t) * 1000.0 / 6 - 100];
    t = CFAbsoluteTimeGetCurrent(); for (int i = 0; i < 6; i++) { ((void(*)(id,SEL,id))objc_msgSend)(tv, SEL_("zoomOut:"), nil); ov_spin(0.1); } [o appendFormat:@"zoomOut x6: %.1f ms each (minus 100)\n", (CFAbsoluteTimeGetCurrent() - t) * 1000.0 / 6 - 100]; return o; }); }
__attribute__((constructor)) static void ov_ctor9(void) { Class c = objc_getClass("FFAnchoredSequenceAudioSource"); if (c) { Class m = object_getClass(c); class_replaceMethod(m, SEL_("rb_ov_turns:"), (IMP)ov_pTurns, "@@:B"); class_replaceMethod(m, SEL_("rb_ov_bench"), (IMP)ov_pBench, "@@:"); } }
// test-only: poke a byte in an older stacked test dylib (their static switches cannot be reached otherwise)
#include <mach-o/dyld.h>
static NSString *ov_pPoke(id s, SEL c, NSString *name, long off, int val) { for (uint32_t i = 0; i < _dyld_image_count(); i++) { const char *n = _dyld_get_image_name(i); if (n && strstr(n, name.UTF8String)) { uint8_t *p = (uint8_t *)_dyld_get_image_header(i) + off; uint8_t old = *p; *p = (uint8_t)val; return [NSString stringWithFormat:@"%s +0x%lx %d -> %d", n, off, old, val]; } } return @"image not found"; }
__attribute__((constructor)) static void ov_ctor10(void) { Class c = objc_getClass("FFAnchoredSequenceAudioSource"); if (c) class_replaceMethod(object_getClass(c), SEL_("rb_ov_poke:off:val:"), (IMP)ov_pPoke, "@@:@qi"); }
static NSString *ov_pRectRole(id s, SEL c, NSString *uid) { return rbmn_main(^NSString *{ NSView *tv = rbl2_tv(); NSMutableArray *ls = [NSMutableArray array]; if (tv.layer) rbst_collect(tv.layer, 0, ls); CGRect best = CGRectNull; BOOL f = NO;
    for (CALayer *l in ls) { id it = rbc_item(l); if (!it || isBusClip(it) || ![rbst_roleUIDs(it) containsObject:uid]) continue; CGRect rr = [tv.layer convertRect:l.bounds fromLayer:l]; if (!f || rr.origin.x < best.origin.x) { best = rr; f = YES; } } return f ? NSStringFromRect(best) : @"none"; }); }
__attribute__((constructor)) static void ov_ctor11(void) { Class c = objc_getClass("FFAnchoredSequenceAudioSource"); if (c) class_replaceMethod(object_getClass(c), SEL_("rb_ov_rectRole:"), (IMP)ov_pRectRole, "@@:@"); }
static NSString *ov_pRl(id s, SEL c, int n) { return rbmn_main(^NSString *{ NSView *tv = rbl2_tv(); NSMutableArray *a = [NSMutableArray array]; for (int i = 0; i < n; i++) { uint64_t t = clock_gettime_nsec_np(CLOCK_UPTIME_RAW); ((void(*)(id,SEL))objc_msgSend)(tv, SEL_("reloadData")); [CATransaction flush]; [a addObject:@((clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t) / 1e6)]; CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false); }
    [a sortUsingSelector:@selector(compare:)]; return [NSString stringWithFormat:@"reloadData sync ms: min %.1f median %.1f max %.1f", [a.firstObject doubleValue], [a[n / 2] doubleValue], [a.lastObject doubleValue]]; }); }
__attribute__((constructor)) static void ov_ctor12(void) { Class c = objc_getClass("FFAnchoredSequenceAudioSource"); if (c) class_replaceMethod(object_getClass(c), SEL_("rb_ov_rl:"), (IMP)ov_pRl, "@@:i"); }

// ---- v467: the mix row GROWS with its subrole's overlapping clips (height hook, inside FCP's own layout pass; no frame patching, so hit testing follows) ----
// depth = longest chain of time-overlapping clips of that subrole (clips nearer the spine first); FCP stacks overlapping clips with the towardsSpine offset between rows.
static double gOvRowGap = 10.0; static int gOvDepthCalls, gOvDepthMax; static const char kOvDepthKey;
static int rbov_depth(id mix) { NSArray *c = objc_getAssociatedObject(mix, &kOvDepthKey); long gen = gRBGen; double now = CFAbsoluteTimeGetCurrent();
    if (c && [c[0] longValue] == gen && now - [c[2] doubleValue] < 1.0) return [c[1] intValue];
    int depth = 1; @try { NSString *key = busKeyOfClip(mix); id root = rbm_root(); NSMutableArray *cl = [NSMutableArray array];
        if (key && root) for (NSDictionary *d in rbg_allAnchored(root)) { id it = d[@"item"]; if (!it || isBusClip(it)) continue; if (![rbst_roleUIDs(it) containsObject:key]) continue;
            CMTimeRange q = ((CMTimeRange(*)(id,SEL))objc_msgSend)(it, SEL_("clippedRangeInGlobalSpace")); double a = CMTimeGetSeconds(q.start), b = a + CMTimeGetSeconds(q.duration); if (!isfinite(a) || !isfinite(b)) continue;
            [cl addObject:@{ @"lane": @(rbg_lane(it)), @"a": @(a), @"b": @(b) }]; }
        [cl sortUsingComparator:^NSComparisonResult(NSDictionary *x, NSDictionary *y) { return [y[@"lane"] compare:x[@"lane"]]; }];      // nearest the spine first (lane -2 before -3)
        NSMutableArray *dp = [NSMutableArray array];
        for (NSUInteger i = 0; i < cl.count; i++) { int d = 1; for (NSUInteger j = 0; j < i; j++) { NSDictionary *x = cl[i], *y = cl[j]; if ([x[@"lane"] longValue] == [y[@"lane"] longValue]) continue; if ([x[@"a"] doubleValue] < [y[@"b"] doubleValue] - 1e-6 && [y[@"a"] doubleValue] < [x[@"b"] doubleValue] - 1e-6) d = MAX(d, [dp[j] intValue] + 1); }
            [dp addObject:@(d)]; depth = MAX(depth, d); }
    } @catch (id e) {}
    gOvDepthCalls++; if (depth > gOvDepthMax) gOvDepthMax = depth; objc_setAssociatedObject(mix, &kOvDepthKey, @[@(gen), @(depth), @(now)], OBJC_ASSOCIATION_RETAIN_NONATOMIC); return depth; }
static double rbov_mixHeight(id mix, double r) { if (!gOvOn || r <= 0) return r; int d = rbov_depth(mix); return d <= 1 ? r : r * d + gOvRowGap * (d - 1); }
static NSString *rbov_pDepth(id s, SEL c) { return rbmn_main(^NSString *{ NSMutableString *o = [NSMutableString stringWithFormat:@"calls=%d max=%d gap=%.1f\n", gOvDepthCalls, gOvDepthMax, gOvRowGap]; id root = rbm_root(); for (NSDictionary *d in findBusClips(root)) { id m = d[@"clip"]; if (isSubMixClip(m)) [o appendFormat:@"%@ depth=%d\n", str(msg0(m, "displayName")), rbov_depth(m)]; } return o; }); }
static NSString *rbov_pGap(id s, SEL c, double g) { return rbmn_main(^NSString *{ gOvRowGap = g; NSView *tv = rbl2_tv(); if ([tv respondsToSelector:SEL_("reloadData")]) ((void(*)(id,SEL))objc_msgSend)(tv, SEL_("reloadData")); return @"ok"; }); }
__attribute__((constructor)) static void ov_ctor13(void) { Class c = objc_getClass("FFAnchoredSequenceAudioSource"); if (c) { Class m = object_getClass(c); class_replaceMethod(m, SEL_("rb_ov_depth"), (IMP)rbov_pDepth, "@@:"); class_replaceMethod(m, SEL_("rb_ov_gap:"), (IMP)rbov_pGap, "@@:d"); } }

// ---- Hook C (2026-11-23): a ROLE MIX is the top row of its collapsed role lane, above that role's STORYLINE audio ----
// Brian (a long test project): after Show Role Mixes the interview lav audio (audio of storyline clips, laid out as FFSplitAudioTimelineComponent rows) sat ABOVE "Mix - Dialogue".
// FCP lays a storyline clip's audio out nearer the spine than every connected clip, and the mix is a connected clip. Two changes inside FCP's layout pass:
//   1. the role mix ignores its "towardsSpine" constraints against storyline audio of its own main role (it takes the top row of the lane);
//   2. that storyline audio is moved down by one mix row (+ FCP's 10 pt row offset), so connected clips constrained below it follow.
// Only while the main role is COLLAPSED (expanded: the role mix has its own "<Role> Mix" subrole lane) and the role mix is shown. Hit testing follows FCP's layout.
// Off: defaults RBMixTopOff = YES.
static _Thread_local __unsafe_unretained id tOvCCur; static ovRectFn gOvCApplyOrig; static CGRect (*gOvCConOrig)(id, SEL, CGRect, id);
static int gOvCDropped, gOvCShifted; static const char kOvCMainsKey;
static BOOL ovc_isStoryAudio(id o) { static Class sp, cs; if (!sp) sp = objc_getClass("FFSplitAudioTimelineComponent"); if (!cs) cs = objc_getClass("FFAudioComponentSource"); return o && ((sp && [o isKindOfClass:sp]) || (cs && [o isKindOfClass:cs])); }
static NSSet *ovc_mains(id o) {      // main uuids of the audio roles an object carries (cached per object + gRBGen)
    NSArray *c = objc_getAssociatedObject(o, &kOvCMainsKey); if (c && [c[0] longValue] == gRBGen) return c[1];
    NSMutableSet *s = [NSMutableSet set]; @try { for (id r in [[msg0(o, "roles") allObjects] copy]) if (isAudioRole(r)) { NSString *m = mainUUIDOfRole(r); if (m) [s addObject:m]; } } @catch (id e) {}
    objc_setAssociatedObject(o, &kOvCMainsKey, @[@(gRBGen), s], OBJC_ASSOCIATION_RETAIN_NONATOMIC); return s; }
static NSMutableDictionary *gOvCH;      // bus key -> last laid-out row height of that mix (from FCP's own layout pass)
static NSMutableDictionary *gOvCY;      // bus key -> last laid-out bottom y (origin.y) of that mix
static NSDictionary *ovc_topKeys(void) {      // bus keys of shown mixes that must sit above their storyline audio: role mixes of COLLAPSED roles (main uuid), subrole mixes of EXPANDED roles (subrole uid); cached 0.3 s / gRBGen
    static NSDictionary *cache; static long g = -1; static CFAbsoluteTime at; CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    @synchronized ([NSNull null]) { if (cache && g == gRBGen && now - at < 0.3) return cache; }
    NSMutableDictionary *s = [NSMutableDictionary dictionary];
    @try { if (gEnabled && ![[NSUserDefaults standardUserDefaults] boolForKey:@"RBMixTopOff"]) { id root = rbm_root();
        for (NSDictionary *d in findBusClips(root)) { id m = d[@"clip"]; if (!m || isMasterClip(m)) continue; NSString *mu = mainUUIDOfClip(m); if (!mu) continue;
            if (isSubMixClip(m)) { NSString *k = busKeyOfClip(m); if (k && rbsm_expanded(mu) && !rbui_subHidden(k)) s[k] = @YES; }
            else if (!rbsm_expanded(mu) && !rbui_subHidden(mu)) s[mu] = @NO; } } } @catch (id e) {}
    @synchronized ([NSNull null]) { cache = s; g = gRBGen; at = now; } return s; }
static NSString *ovc_keyOfMix(id me) { if (!me || !isBusClip(me) || isMasterClip(me)) return nil; return isSubMixClip(me) ? busKeyOfClip(me) : mainUUIDOfClip(me); }
static BOOL ovc_carries(id story, NSString *key, BOOL sub) { return sub ? [rbst_roleUIDs(story) containsObject:key] : [ovc_mains(story) containsObject:key]; }
static BOOL ovc_dropFor(id owner, id k) {
    if (!owner || ![msg0(k, "identifier") isEqual:@"TLKLayoutOperationConstraint.towardsSpine"]) return NO;
    id ref = msg0(k, "referenceObject"); if (![ref isKindOfClass:objc_getClass("TLKItemComponentInfo")]) return NO;
    id other = msg0(ref, "representedObject"); if (!ovc_isStoryAudio(other)) return NO;
    id me = msg0(owner, "representedObject"); NSString *key = ovc_keyOfMix(me); if (!key || !ovc_topKeys()[key]) return NO;
    return ovc_carries(other, key, isSubMixClip(me)); }
static CGRect ovc_con(id self, SEL c, CGRect r, id ctx) { @try { if (!gRBNBusy && tOvCCur && ovc_dropFor(tOvCCur, self)) { gOvCDropped++; return r; } } @catch (id e) {} return gOvCConOrig(self, c, r, ctx); }
// 2026-11-29: mixes follow Focus / Minimize now, so their height (and the rows above them) changes between layouts and the mix position of the PREVIOUS layout can no longer be used:
// FCP lays the storyline audio out before the mix in the same pass (traced). Per layout operation (TLKLayoutAnchorsOperation = one pass) we keep: the mixes in this pass, the mix rows already
// laid out in it, and the top of the storyline audio row. Mix not laid out yet in this pass -> it will take that top row, so the audio goes below (mix height + 10 pt).
// Connected clips: FCP only chains them to the mix (audio <- mix <- clip); with the first link dropped they must be put below that storyline audio as well.
static const char kOvCPassKey; static int gOvCConn;
static NSMutableDictionary *ovc_pass(id op) {      // @"ci:<key>" mix info, @"y:<key>" laid-out bottom, @"t:<key>" top of the audio row, @"r:<mix ptr>" storyline rows under that mix
    NSMutableDictionary *d = objc_getAssociatedObject(op, &kOvCPassKey); if (d) return d;
    d = [NSMutableDictionary dictionary]; NSDictionary *top = ovc_topKeys();
    if (top.count) for (id ci in [msg0(op, "itemComponents") copy]) { id ro = msg0(ci, "representedObject"); if (!ro || !isBusClip(ro)) continue; NSString *k = ovc_keyOfMix(ro); if (k && top[k]) d[[@"ci:" stringByAppendingString:k]] = ci; }
    objc_setAssociatedObject(op, &kOvCPassKey, d, OBJC_ASSOCIATION_RETAIN_NONATOMIC); return d; }
static CGRect ovc_frame(id ci) { id fr = [msg0(ci, "itemComponentFragments") lastObject]; return fr ? ((CGRect(*)(id,SEL))objc_msgSend)(fr, SEL_("layoutFrame")) : CGRectZero; }
static NSArray *ovc_rowsUnder(NSMutableDictionary *pass, id mixCI) {      // frames of the storyline audio whose link to this mix is dropped
    NSString *pk = [NSString stringWithFormat:@"r:%p", mixCI]; NSArray *a = pass[pk]; if (a) return a; NSMutableArray *m = [NSMutableArray array];
    for (id k in [msg0(mixCI, "layoutConstraints") copy]) if (ovc_dropFor(mixCI, k)) { CGRect f = ovc_frame(msg0(k, "referenceObject")); if (f.size.height > 0.5 && isfinite(f.origin.y)) [m addObject:[NSValue valueWithRect:NSRectFromCGRect(f)]]; }
    pass[pk] = m; return m; }
static CGRect ovc_apply(id self, SEL c, id frag, CGRect r) {
    id ci = msg0(frag, "itemComponentInfo"); id prev = tOvCCur; tOvCCur = ci; CGRect o = gOvCApplyOrig(self, c, frag, r); tOvCCur = prev;
    @try { id ro = msg0(ci, "representedObject"); if (!gEnabled || gRBNBusy || !ro || !isfinite(o.origin.y) || !isfinite(o.size.height)) return o;
        NSString *mk = ovc_keyOfMix(ro);
        if (mk) { @synchronized ([NSNull null]) { if (!gOvCH) gOvCH = [NSMutableDictionary dictionary]; if (!gOvCY) gOvCY = [NSMutableDictionary dictionary]; gOvCH[mk] = @(o.size.height); gOvCY[mk] = @(o.origin.y); ovc_pass(self)[[@"y:" stringByAppendingString:mk]] = @(o.origin.y); } return o; }
        NSDictionary *top = ovc_topKeys(); if (!top.count) return o;
        /* Storyline audio: only if FCP's own result still reaches into the mix row is it moved down, by exactly the overlap (+ FCP's 10 pt row gap). When FCP keeps the audio's own
           link to the mix the mix is laid out first ("y:") and nothing moves. Layout space is not flipped: down = smaller y. */
        if (ovc_isStoryAudio(ro)) { if (o.size.height <= 0.5) return o; double sh = 0, ctop = o.origin.y + o.size.height;
            for (NSString *k in top) { if (!ovc_carries(ro, k, [top[k] boolValue])) continue;
                @synchronized ([NSNull null]) { NSMutableDictionary *pass = ovc_pass(self); NSNumber *y = pass[[@"y:" stringByAppendingString:k]]; id mci = pass[[@"ci:" stringByAppendingString:k]]; double bottom;
                    if (y) bottom = y.doubleValue;
                    else if (mci) { NSString *tk = [@"t:" stringByAppendingString:k]; NSNumber *t = pass[tk]; if (!t || ctop > t.doubleValue) { t = @(ctop); pass[tk] = t; } bottom = t.doubleValue - ((double(*)(id,SEL))objc_msgSend)(mci, SEL_("height")); }
                    else { NSNumber *my = gOvCY[k]; if (!my) continue; bottom = my.doubleValue; }      // the mix is not part of this pass: it stays where it is
                    double need = ctop - (bottom - 10.0); if (need > sh) sh = need; } }
            if (sh > 0.5) { o.origin.y -= sh; gOvCShifted++; }
            return o; }
        if (isBusClip(ro)) return o;
        double sh = 0; @synchronized ([NSNull null]) { NSMutableDictionary *pass = nil;
            for (id k in [msg0(ci, "layoutConstraints") copy]) { if (![msg0(k, "identifier") isEqual:@"TLKLayoutOperationConstraint.towardsSpine"]) continue; id ref = msg0(k, "referenceObject"); id mro = [ref isKindOfClass:objc_getClass("TLKItemComponentInfo")] ? msg0(ref, "representedObject") : nil;
                NSString *key = mro ? ovc_keyOfMix(mro) : nil; if (!key || !top[key]) continue; if (!pass) pass = ovc_pass(self);
                for (NSValue *v in ovc_rowsUnder(pass, ref)) { NSRect f = v.rectValue; if (f.origin.x >= o.origin.x + o.size.width - 1e-6 || o.origin.x >= f.origin.x + f.size.width - 1e-6) continue;
                    double need = (o.origin.y + o.size.height) - (f.origin.y - 10.0); if (need > sh) sh = need; } } }
        if (sh > 0.5) { o.origin.y -= sh; gOvCConn++; }
    } @catch (id e) {}
    return o; }
static BOOL gOvCInst;
static void rbov_installC(void) { if (gOvCInst) return; Class a = objc_getClass("TLKLayoutAnchorsOperation"), k = objc_getClass("TLKLayoutConstraint"); if (!a || !k) return;
    Method m1 = class_getInstanceMethod(a, SEL_("_applyConstraintsForItemComponentFragment:proposedFrame:")), m2 = class_getInstanceMethod(k, SEL_("constrainRect:inLayoutContext:")); if (!m1 || !m2) return;
    gOvCApplyOrig = (ovRectFn)method_getImplementation(m1); method_setImplementation(m1, (IMP)ovc_apply);
    gOvCConOrig = (void *)method_getImplementation(m2); method_setImplementation(m2, (IMP)ovc_con); gOvCInst = YES; rb_log(@"layout: role-mix-on-top hook installed"); }
static NSString *ovc_stat(id s, SEL c) { return [NSString stringWithFormat:@"installed=%d dropped=%d shifted=%d connected=%d top=%@ h=%@", gOvCInst, gOvCDropped, gOvCShifted, gOvCConn, ovc_topKeys(), gOvCH]; }
__attribute__((constructor)) static void ov_ctor14(void) { Class c = objc_getClass("FFAnchoredSequenceAudioSource"); if (c) class_replaceMethod(object_getClass(c), SEL_("rb_ov_cstat"), (IMP)ovc_stat, "@@:"); }
