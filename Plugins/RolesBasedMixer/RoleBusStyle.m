static void ov_installA(void);
// RoleBusStyle (v463): helpers for subrole-mix clips. The G container backdrop/label/pill code (v406-v438) is REMOVED: a Dialogue subrole mix is a normal full-height FCP clip,
// its subrole's clips are drawn on top of it (RoleBusOverlay.m hook A), dim/hover/waveform swap = RoleBusHover.m.
static BOOL gStOff = NO;                                  // probe switch rb_st_off: (kept for the old harness; no effect now)
static BOOL rbst_ok(double v) { return isfinite(v) && v >= 0 && v < 1e7; }
static BOOL rbst_okS(double v) { return isfinite(v) && fabs(v) < 1e7; }
static CGColorRef rbst_cg(double r, double g, double b, double a) { return (CGColorRef)CFAutorelease(CGColorCreateGenericRGB(r, g, b, a)); }
// all PETimelineItemLayers under the timeline view's layer
static void rbst_collect(CALayer *l, int d, NSMutableArray *out) { if (d > 30) return; if ([NSStringFromClass(l.class) isEqual:@"PETimelineItemLayer"]) { [out addObject:l]; return; } for (CALayer *s in [l.sublayers copy]) rbst_collect(s, d + 1, out); }
static NSSet *rbst_roleUIDs(id item) { NSMutableSet *s = [NSMutableSet set]; @try { for (id rr in [msg0(item, "roles") copy]) { NSString *u = uidOfRole(rr); if (u) [s addObject:u]; } } @catch (id e) {} return s; }
static void rbst_poll(void) {}
static void rbh_install(void);
static NSString *rbst_pOff(id s, SEL c, BOOL on) { gStOff = on; return @"ok"; }
static void rbst_register(Class meta) { class_replaceMethod(meta, SEL_("rb_st_off:"), (IMP)rbst_pOff, "@@:B");
    /* v475: overlay (Hook A) and hover/dim hooks are no longer installed at boot (design 2026-11-20: a subrole mix is a normal clip, its clips sit BELOW it); rb_ov_on: / rb_hv_* probes still install them for debugging */ }
// ---- v396 probes: move a clip's lane in place (actionBegin / setAnchoredLane: / resolve / actionEnd, undo registration off) ----
static NSString *rbst_pSetLane(id s, SEL c, NSString *pid, double start, int lane) { return RBM_ON_MAIN(({ NSString *r = @"?"; id seq = activeSequence(), root = rbm_root();
    if (![str(msg0(seq, "mediaIdentifier")) isEqual:pid]) r = @"REFUSED: wrong project"; else { id clip = nil;
        for (NSDictionary *d in rbg_allAnchored(root)) { id x = d[@"item"]; if (isBusClip(x)) continue; CMTimeRange rr = ((CMTimeRange(*)(id,SEL))objc_msgSend)(x, SEL_("clippedRangeInGlobalSpace")); if (fabs(CMTimeGetSeconds(rr.start) - start) < 0.05) clip = x; }
        if (!clip) r = @"clip not found"; else { id um = nil; @try { um = msg0(msg0(seq, "undoHandler"), "undoManager"); } @catch (id e) {} BOOL dis = [um isKindOfClass:[NSUndoManager class]]; if (dis) [(NSUndoManager *)um disableUndoRegistration]; BOOL w = gOwnEdit; gOwnEdit = YES; long l0 = rbg_lane(clip); BOOL grouped = NO;
            @try { ((void(*)(id,SEL,id))objc_msgSend)(seq, SEL_("actionBegin:"), @"Lane"); grouped = YES; ((void(*)(id,SEL,long))objc_msgSend)(clip, SEL_("setAnchoredLane:"), (long)lane);
                NSError *e3 = nil; id par = nil; for (NSDictionary *d in rbg_allAnchored(root)) if (d[@"item"] == clip) par = d[@"parent"];
                BOOL r3 = ((BOOL(*)(id,SEL,id,id,NSError **))objc_msgSend)(seq, SEL_("actionResolveLaneConflictsInContainer:excludedItems:error:"), par ?: root, @[clip], &e3);
                NSError *e4 = nil; BOOL ok = ((BOOL(*)(id,SEL,id,BOOL,NSError **))objc_msgSend)(seq, SEL_("actionEnd:save:error:"), @"Lane", YES, &e4); grouped = NO; r = [NSString stringWithFormat:@"lane %ld -> %ld resolve=%d end=%d %@", l0, rbg_lane(clip), r3, ok, e3 ?: e4]; }
            @catch (id e) { r = [NSString stringWithFormat:@"EXC %@ grouped=%d", e, grouped]; }
            gOwnEdit = w; if (dis) [(NSUndoManager *)um enableUndoRegistration]; NSView *tv = rbl2_tv(); if ([tv respondsToSelector:SEL_("reloadData")]) ((void(*)(id,SEL))objc_msgSend)(tv, SEL_("reloadData")); } }
    r; })); }
__attribute__((constructor)) static void rbst_ctor2(void) { Class c = objc_getClass("FFAnchoredSequenceAudioSource"); if (c) class_replaceMethod(object_getClass(c), SEL_("rb_st_setlane:start:lane:"), (IMP)rbst_pSetLane, "@@:@di"); }
static NSString *rbst_pAnch(id s, SEL c, double start) { return RBM_ON_MAIN(({ NSMutableString *o = [NSMutableString string]; id root = rbm_root();
    for (NSDictionary *d in rbg_allAnchored(root)) { id x = d[@"item"]; if (isBusClip(x)) continue; CMTimeRange rr = ((CMTimeRange(*)(id,SEL))objc_msgSend)(x, SEL_("clippedRangeInGlobalSpace")); if (fabs(CMTimeGetSeconds(rr.start) - start) > 0.05) continue;
        [o appendFormat:@"parent=%@ [%@]\n", str(msg0(d[@"parent"], "displayName")), [d[@"parent"] class]]; for (NSString *k in @[@"anchorPair", @"localAnchorTime", @"anchoredLane", @"clippedRange", @"anchorFromOffset", @"anchoredToStoryItem"]) { id v = nil; @try { v = [x valueForKey:k]; } @catch (id e) { v = @"EXC"; } [o appendFormat:@"%@ = %@\n", k, v]; }
        CMTimeRange cr = ((CMTimeRange(*)(id,SEL))objc_msgSend)(x, SEL_("clippedRange")); [o appendFormat:@"clippedRange %.4f+%.4f\n", CMTimeGetSeconds(cr.start), CMTimeGetSeconds(cr.duration)]; }
    o; })); }
__attribute__((constructor)) static void rbst_ctor3(void) { Class c = objc_getClass("FFAnchoredSequenceAudioSource"); if (c) class_replaceMethod(object_getClass(c), SEL_("rb_st_anch:"), (IMP)rbst_pAnch, "@@:d"); }
// move a NON-mix clip one lane up with FCP's own Move Up (nudgeUp:), selection saved + restored (rbsel_keep), undo registration off
static BOOL rbst_moveUp(id clip) { long l0 = rbg_lane(clip); id seq = activeSequence(); id um = nil; @try { um = msg0(msg0(seq, "undoHandler"), "undoManager"); } @catch (id e) {}
    BOOL dis = [um isKindOfClass:[NSUndoManager class]] && [(NSUndoManager *)um isUndoRegistrationEnabled]; if (dis) [(NSUndoManager *)um disableUndoRegistration]; BOOL w = gOwnEdit; gOwnEdit = YES; gSelFreeze++;
    rbsel_keep(^NSString *{ id tl = activeTimeline(); gSelAllow++; @try { ((void(*)(id,SEL,id))objc_msgSend)(tl, SEL_("setSelectedItems:"), @[clip]); ((void(*)(id,SEL,id))objc_msgSend)(tl, SEL_("nudgeUp:"), nil); } @catch (id e) { rb_log(@"style: nudgeUp exception %@", e); } gSelAllow--; return @""; });
    gSelFreeze--; gOwnEdit = w; if (dis) [(NSUndoManager *)um enableUndoRegistration]; return rbg_lane(clip) != l0; }
static NSString *rbst_pUp(id s, SEL c, NSString *pid, double start) { return RBM_ON_MAIN(({ NSString *r = @"?"; id seq = activeSequence(), root = rbm_root();
    if (![str(msg0(seq, "mediaIdentifier")) isEqual:pid]) r = @"REFUSED: wrong project"; else { id clip = nil;
        for (NSDictionary *d in rbg_allAnchored(root)) { id x = d[@"item"]; if (isBusClip(x)) continue; CMTimeRange rr = ((CMTimeRange(*)(id,SEL))objc_msgSend)(x, SEL_("clippedRangeInGlobalSpace")); if (fabs(CMTimeGetSeconds(rr.start) - start) < 0.05) clip = x; }
        if (!clip) r = @"clip not found"; else { long l0 = rbg_lane(clip); BOOL ok = rbst_moveUp(clip); r = [NSString stringWithFormat:@"lane %ld -> %ld moved=%d", l0, rbg_lane(clip), ok]; } }
    r; })); }
__attribute__((constructor)) static void rbst_ctor4(void) { Class c = objc_getClass("FFAnchoredSequenceAudioSource"); if (c) class_replaceMethod(object_getClass(c), SEL_("rb_st_up:start:"), (IMP)rbst_pUp, "@@:@d"); }
static NSString *rbst_pSel(id s, SEL c, NSString *pid, double start) { return RBM_ON_MAIN(({ NSString *r = @"?"; id seq = activeSequence(), root = rbm_root(); if (![str(msg0(seq, "mediaIdentifier")) isEqual:pid]) r = @"REFUSED: wrong project"; else { id clip = nil;
    for (NSDictionary *d in rbg_allAnchored(root)) { id x = d[@"item"]; if (isBusClip(x)) continue; CMTimeRange rr = ((CMTimeRange(*)(id,SEL))objc_msgSend)(x, SEL_("clippedRangeInGlobalSpace")); if (fabs(CMTimeGetSeconds(rr.start) - start) < 0.05) clip = x; }
    if (clip) { ((void(*)(id,SEL,id))objc_msgSend)(activeTimeline(), SEL_("setSelectedItems:"), @[clip]); r = @"selected"; } else r = @"not found"; } r; })); }
__attribute__((constructor)) static void rbst_ctor7(void) { Class c = objc_getClass("FFAnchoredSequenceAudioSource"); if (c) class_replaceMethod(object_getClass(c), SEL_("rb_st_sel:start:"), (IMP)rbst_pSel, "@@:@d"); }
static NSString *rbst_selInfo(void) { NSMutableArray *a = [NSMutableArray array]; for (id x in ([msg0(activeTimeline(), "selectedItems") copy] ?: @[])) { NSString *u = [[rbst_roleUIDs(x) allObjects] componentsJoinedByString:@","]; double st = -1; @try { CMTimeRange rr = ((CMTimeRange(*)(id,SEL))objc_msgSend)(x, SEL_("clippedRangeInGlobalSpace")); st = CMTimeGetSeconds(rr.start); } @catch (id e) {} [a addObject:[NSString stringWithFormat:@"%@%@ start=%.3f roles=%@", str(msg0(x, "displayName")), isBusClip(x) ? @"[MIX]" : @"", st, u]]; } return [a componentsJoinedByString:@" | "]; }
// ---- v409 probe: synthesized click on the centre of a timeline item layer (role uid + mix flag) to prove the container does not steal clicks; returns the selection afterwards ----
static NSString *rbst_pClick(id s, SEL c, NSString *key, BOOL wantMix) { return RBM_ON_MAIN(({ NSString *r = @"no such layer"; NSView *tv = rbl2_tv(); if (tv.layer && tv.window) { NSMutableArray *ls = [NSMutableArray array]; rbst_collect(tv.layer, 0, ls); CALayer *hit = nil;
    for (CALayer *l in ls) { id it = rbc_item(l); if (!it || l.hidden) continue; if ((BOOL)isBusClip(it) != wantMix) continue; if ([rbst_roleUIDs(it) containsObject:key]) { hit = l; break; } }
    if (hit) { CGRect rr = [tv.layer convertRect:hit.bounds fromLayer:hit]; CGPoint p = CGPointMake(CGRectGetMidX(rr), CGRectGetMidY(rr)); NSPoint pv = NSMakePoint(p.x, p.y); NSPoint pw = [tv convertPoint:pv fromView:nil]; pw = [tv convertPoint:pv toView:nil]; NSWindow *w = tv.window;
        id hitIt = nil; NSString *hitErr = @""; @try { hitIt = ((id(*)(id,SEL,NSPoint))objc_msgSend)(tv, SEL_("itemAtPoint:"), pv); } @catch (id e) { hitErr = [e description]; }      // what a click here would pick (TLK hit test, view coords)
        r = [NSString stringWithFormat:@"layer rect %@ pt %@ -> itemAtPoint: %@%@ start=%.3f roles=%@ %@", NSStringFromRect(rr), NSStringFromPoint(pv), str(msg0(hitIt, "displayName")), (hitIt && isBusClip(hitIt)) ? @"[MIX]" : @"", ({ double st = -1; @try { CMTimeRange q = ((CMTimeRange(*)(id,SEL))objc_msgSend)(hitIt, SEL_("clippedRangeInGlobalSpace")); st = CMTimeGetSeconds(q.start); } @catch (id e) {} st; }), hitIt ? [[rbst_roleUIDs(hitIt) allObjects] componentsJoinedByString:@","] : @"-", hitErr]; } } r; })); }
__attribute__((constructor)) static void rbst_ctorClick(void) { Class c = objc_getClass("FFAnchoredSequenceAudioSource"); if (c) class_replaceMethod(object_getClass(c), SEL_("rb_st_click:mix:"), (IMP)rbst_pClick, "@@:@B"); }

static void rbst_walk(CALayer *l, int d, NSMutableString *o, int max) { if (d > max) return; NSString *cn = NSStringFromClass(l.class); if ([cn isEqual:@"PETimelineItemLayer"] || [cn isEqual:@"FFFilmstripLayer"]) return; if (o.length > 60000) return;
    [o appendFormat:@"%*s%@ %@ frame=%@ z=%.0f hidden=%d subs=%lu\n", d * 2, "", cn, l.name ?: @"", NSStringFromRect(l.frame), l.zPosition, l.hidden, (unsigned long)l.sublayers.count];
    for (CALayer *s in [l.sublayers copy]) rbst_walk(s, d + 1, o, max); }
static NSString *rbst_pLayers(id s, SEL c, int depth) { return RBM_ON_MAIN(({ NSMutableString *o = [NSMutableString string]; NSView *tv = rbl2_tv(); if (tv.layer) rbst_walk(tv.layer, 0, o, depth); o; })); }
__attribute__((constructor)) static void rbst_ctorLayers(void) { Class c = objc_getClass("FFAnchoredSequenceAudioSource"); if (c) class_replaceMethod(object_getClass(c), SEL_("rb_st_layers:"), (IMP)rbst_pLayers, "@@:i"); }
static NSString *rbst_pLaneL(id s, SEL c) { return RBM_ON_MAIN(({ NSMutableString *o = [NSMutableString string]; NSView *tv = rbl2_tv(); NSMutableArray *st = [NSMutableArray arrayWithObject:tv.layer ?: (id)[NSNull null]]; 
    while (st.count) { CALayer *l = st.lastObject; [st removeLastObject]; if (![l isKindOfClass:[CALayer class]]) break; NSString *cn = NSStringFromClass(l.class); if ([cn isEqual:@"FFTimelineLaneLayer"]) { NSString *t = nil; for (CALayer *x in l.sublayers) if ([x isKindOfClass:[CATextLayer class]]) t = [NSString stringWithFormat:@"%@", ((CATextLayer *)x).string]; [o appendFormat:@"LANE %@ frame=%@ z=%.0f\n", t, NSStringFromRect(l.frame), l.zPosition]; continue; }
        if ([cn isEqual:@"PETimelineItemLayer"]) continue; for (CALayer *x in l.sublayers) [st addObject:x]; } o; })); }
__attribute__((constructor)) static void rbst_ctorLaneL(void) { Class c = objc_getClass("FFAnchoredSequenceAudioSource"); if (c) class_replaceMethod(object_getClass(c), SEL_("rb_st_lanel"), (IMP)rbst_pLaneL, "@@:"); }
static void rbst_rad(CALayer *l, int d, NSMutableString *o) { if (d > 4) return; if (l.cornerRadius > 0 || d == 0) [o appendFormat:@"%*s%@ %@ cr=%.2f bw=%.2f mask=%d frame=%@\n", d * 2, "", NSStringFromClass(l.class), l.name ?: @"", l.cornerRadius, l.borderWidth, l.masksToBounds, NSStringFromRect(l.frame)]; for (CALayer *s in l.sublayers) rbst_rad(s, d + 1, o); }
static NSString *rbst_pRad(id s, SEL c) { return RBM_ON_MAIN(({ NSMutableString *o = [NSMutableString string]; NSView *tv = rbl2_tv(); NSMutableArray *ls = [NSMutableArray array]; if (tv.layer) rbst_collect(tv.layer, 0, ls); int n = 0; for (CALayer *l in ls) { id it = rbc_item(l); if (!it || isBusClip(it)) continue; rbst_rad(l, 0, o); if (++n >= 2) break; } o; })); }
__attribute__((constructor)) static void rbst_ctorRad(void) { Class c = objc_getClass("FFAnchoredSequenceAudioSource"); if (c) class_replaceMethod(object_getClass(c), SEL_("rb_st_rad"), (IMP)rbst_pRad, "@@:"); }
