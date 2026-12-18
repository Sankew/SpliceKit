// RoleBusHover (v463+): hover/dim/waveform-swap for clips drawn on a Dialogue subrole mix (design "mix as a real clip", Brian 2026-11-19).
static void rbh_tree(CALayer *l, int d, int max, NSMutableString *o, CALayer *root) { if (d > max) return; CGRect r = [root convertRect:l.bounds fromLayer:l];
    [o appendFormat:@"%*s%@ [%@] r=%@ op=%.2f z=%.0f hid=%d subs=%lu\n", d * 2, "", NSStringFromClass(l.class), l.name ?: @"", NSStringFromRect(r), l.opacity, l.zPosition, l.hidden, (unsigned long)l.sublayers.count];
    for (CALayer *s in l.sublayers) rbh_tree(s, d + 1, max, o, root); }
static NSString *rbh_pTree(id s, SEL c, NSString *name, int idx, int depth) { return rbmn_main(^NSString *{ NSView *tv = rbl2_tv(); NSMutableArray *ls = [NSMutableArray array]; if (tv.layer) rbst_collect(tv.layer, 0, ls); int k = 0; NSMutableString *o = [NSMutableString string];
    for (CALayer *l in ls) { id it = rbc_item(l); if (![str(msg0(it, "displayName")) isEqual:name]) continue; if (k++ != idx) continue; rbh_tree(l, 0, depth, o, tv.layer); [o appendFormat:@"superlayer idx=%ld of %lu\n", (long)[l.superlayer.sublayers indexOfObject:l], (unsigned long)l.superlayer.sublayers.count]; }
    return o.length ? o : @"none"; }); }
__attribute__((constructor)) static void rbh_ctor(void) { Class c = objc_getClass("FFAnchoredSequenceAudioSource"); if (c) class_replaceMethod(object_getClass(c), SEL_("rb_hv_tree:idx:depth:"), (IMP)rbh_pTree, "@@:@ii"); }

// ================= hover / rest dimming of the clips on a Dialogue subrole mix =================
// Rest: such a clip is drawn slightly grey (item layer 0.85, body fill 0.5 so the mix's own post-mix waveform shows through, clip waveform + clip volume line hidden).
// Hover (FCP's own TLKTimelineView.rolloverItem): that clip goes back to 100 % (body, own waveform, own volume line), 120 ms CA fade. No polling, no timers: the rollover setter and the
// item layers' layoutSublayers (post-hook) are the only triggers. A mouse-button-down gesture (trim, volume line, move) keeps the hover state until mouse-up.
static BOOL gHvOn = YES; static id gHvItem; static BOOL gHvDeferred; static int gHvSets, gHvApplied, gHvSkippedDrag; static NSSet *gHvSubUIDs; static long gHvGen = -1; static CFAbsoluteTime gHvAt;
static const char kHvKey; static const char kHvApp; static BOOL gHvInZ;
static NSSet *rbh_subUIDs(void) { CFAbsoluteTime now = CFAbsoluteTimeGetCurrent(); if (gHvSubUIDs && gHvGen == gRBGen && now - gHvAt < 1.5) return gHvSubUIDs; NSMutableSet *s = [NSMutableSet set];
    @try { id root = rbm_root(); if (root) for (NSDictionary *cd in findBusClips(root)) { id clip = cd[@"clip"]; if (isMasterClip(clip) || !isSubMixClip(clip)) continue; NSString *k = busKeyOfClip(clip); if (k) [s addObject:k]; } } @catch (id e) {}
    gHvSubUIDs = s; gHvGen = gRBGen; gHvAt = now; return s; }
static id rbh_unwrap(id it) { if (it && ![it respondsToSelector:SEL_("roles")]) { id r = msg0(it, "representedObject") ?: msg0(it, "item"); if (r) return r; } return it; }
static BOOL rbh_isDimItem(id item) { item = rbh_unwrap(item); if (!gEnabled || !gOvOn || !gHvOn || !item) return NO; @try { if (isBusClip(item)) return NO; NSSet *u = rbh_subUIDs(); if (!u.count) return NO; for (NSString *x in rbst_roleUIDs(item)) if ([u containsObject:x]) return YES; } @catch (id e) {} return NO; }
static CALayer *rbh_sub(CALayer *il, NSString *name) { for (CALayer *s in il.sublayers) if ([s.name isEqual:name]) return s; return nil; }
static CALayer *rbh_curves(CALayer *il) { CALayer *c = rbh_sub(il, @"TLKOverlayContentsLayer"); if (!c) c = rbh_sub(il, @"TLKItemContentsLayer"); for (CALayer *s in c.sublayers) if ([s.name isEqual:@"FFAudioCurvesLayer"]) return s; return c.sublayers.firstObject; }
static void rbh_set(CALayer *l, float v, BOOL anim) { if (!l || fabsf(l.opacity - v) < 0.005) return; [CATransaction begin]; if (anim) [CATransaction setAnimationDuration:0.12]; else [CATransaction setDisableActions:YES]; l.opacity = v; [CATransaction commit]; }
static const float kHvRestItem = 0.85f, kHvRestBody = 0.5f;
// state: 0 normal, 1 rest (dimmed), 2 hover (bright)
static void rbh_applyLayer(CALayer *il, int state, BOOL anim) {
    NSNumber *prev = objc_getAssociatedObject(il, &kHvApp); if (state == 0 && !prev) return;
    CALayer *bg = rbh_sub(il, @"_backgroundLayer"), *wf = rbh_sub(il, @"TLKAudioWaveform"), *cv = rbh_curves(il);
    if (state == 1) { rbh_set(il, kHvRestItem, anim); rbh_set(bg, kHvRestBody, anim); rbh_set(wf, 0, anim); rbh_set(cv, 0, anim); }
    else { rbh_set(il, 1, anim); rbh_set(bg, 1, anim); rbh_set(wf, 1, anim); rbh_set(cv, 1, anim); }
    { CGFloat z = il.zPosition; CGFloat want = state == 0 ? (z == 7 ? 6 : z) : 7; if (want != z) { gHvInZ = YES; [CATransaction begin]; [CATransaction setDisableActions:YES]; il.zPosition = want; [CATransaction commit]; gHvInZ = NO; } }   // the clip must be drawn ABOVE its sub mix (FCP orders the mix layer later at equal z)
    objc_setAssociatedObject(il, &kHvApp, state == 0 ? nil : @(state), OBJC_ASSOCIATION_RETAIN_NONATOMIC); gHvApplied++; }
static int rbh_stateFor(CALayer *il) { id it = rbc_item(il); if (!it) return 0; if (!rbh_isDimItem(it)) return 0; return (gHvItem && (gHvItem == it || [gHvItem isEqual:it])) ? 2 : 1; }
static void (*gHvOrigLayout)(id, SEL);
static void rbh_layout(id self, SEL c) { gHvOrigLayout(self, c); if (!gEnabled || !gOvOn || !gHvOn) { if (objc_getAssociatedObject(self, &kHvApp)) rbh_applyLayer(self, 0, NO); return; } @try { rbh_applyLayer(self, rbh_stateFor(self), NO); } @catch (id e) {} }
static void rbh_refreshAll(BOOL anim) { NSView *tv = rbl2_tv(); if (!tv.layer) return; NSMutableArray *ls = [NSMutableArray array]; rbst_collect(tv.layer, 0, ls); for (CALayer *l in ls) @try { rbh_applyLayer(l, (gEnabled && gOvOn && gHvOn) ? rbh_stateFor(l) : 0, anim); } @catch (id e) {} }
static void rbh_hoverTo(id item) { item = rbh_unwrap(item); id nw = rbh_isDimItem(item) ? item : nil; if (nw == gHvItem || (nw && gHvItem && [nw isEqual:gHvItem])) return; id old = gHvItem; gHvItem = nw;
    NSView *tv = rbl2_tv(); if (!tv.layer) return; NSMutableArray *ls = [NSMutableArray array]; rbst_collect(tv.layer, 0, ls);
    for (CALayer *l in ls) { id it = rbc_item(l); if (!it) continue; BOOL isOld = old && (it == old || [it isEqual:old]), isNew = nw && (it == nw || [it isEqual:nw]); if (isOld || isNew) @try { rbh_applyLayer(l, rbh_stateFor(l), YES); } @catch (id e) {} } }
static void (*gHvSetRoll)(id, SEL, id);
static void rbh_setRoll(id self, SEL c, id item) { gHvSetRoll(self, c, item); gHvSets++; if (!gEnabled || !gOvOn || !gHvOn) return;
    if ([NSEvent pressedMouseButtons] != 0) { gHvDeferred = YES; gHvSkippedDrag++; return; }      // a gesture is running (trim / volume line / move): keep the state until mouse-up
    @try { rbh_hoverTo(item); } @catch (id e) {} }
static void (*gHvMouseUp)(id, SEL, id);
static void rbh_mouseUp(id self, SEL c, id ev) { gHvMouseUp(self, c, ev); if (!gHvDeferred) return; gHvDeferred = NO; dispatch_async(dispatch_get_main_queue(), ^{ @try { NSView *tv = rbl2_tv(); rbh_hoverTo(((id(*)(id,SEL))objc_msgSend)(tv, SEL_("rolloverItem"))); } @catch (id e) {} }); }
static BOOL gHvInstalled;
static void rbh_install(void) { if (gHvInstalled) return; Class q = objc_getClass("PETimelineItemLayer"), t = objc_getClass("TLKTimelineView"), d = objc_getClass("TLKEventDispatcher"); if (!q || !t || !d) return;
    { SEL s = SEL_("layoutSublayers"); Method m = class_getInstanceMethod(q, s); if (m) { gHvOrigLayout = (void *)method_getImplementation(m); if (!class_addMethod(q, s, (IMP)rbh_layout, method_getTypeEncoding(m))) method_setImplementation(m, (IMP)rbh_layout); } }
    { Method m = class_getInstanceMethod(t, SEL_("setRolloverItem:")); if (m) { gHvSetRoll = (void *)method_getImplementation(m); method_setImplementation(m, (IMP)rbh_setRoll); } }
    { Method m = class_getInstanceMethod(d, SEL_("mouseUp:")); if (m) { gHvMouseUp = (void *)method_getImplementation(m); method_setImplementation(m, (IMP)rbh_mouseUp); } }
    gHvInstalled = YES; rb_log(@"hover: hooks installed (layout %d, rollover %d, mouseUp %d)", gHvOrigLayout != NULL, gHvSetRoll != NULL, gHvMouseUp != NULL); }
static NSString *rbh_pOn(id s, SEL c, BOOL on) { return rbmn_main(^NSString *{ gHvOn = on; rbh_refreshAll(NO); return [NSString stringWithFormat:@"hover on=%d", on]; }); }
static NSString *rbh_pStat(id s, SEL c) { gHvGen = -1; NSString *dbg = rbmn_main(^NSString *{ id root = rbm_root(); NSMutableString *o = [NSMutableString stringWithFormat:@"root=%@ gEnabled=%d gOvOn=%d ", root ? @"y" : @"nil", gEnabled, gOvOn]; for (NSDictionary *cd in findBusClips(root)) { id cl = cd[@"clip"]; [o appendFormat:@"[%@ sub=%d master=%d key=%@] ", str(msg0(cl, "displayName")), isSubMixClip(cl), isMasterClip(cl), busKeyOfClip(cl)]; } (void)rbh_subUIDs(); return o; });
    return [dbg stringByAppendingFormat:@"\non=%d sets=%d applied=%d dragSkipped=%d hover=%@ subuids=%lu", gHvOn, gHvSets, gHvApplied, gHvSkippedDrag, str(msg0(gHvItem, "displayName")), (unsigned long)gHvSubUIDs.count]; }
// test: make the named item the hovered one as if FCP's rollover said so (no mouse); "" clears
static NSString *rbh_pHover(id s, SEL c, NSString *name, int idx) { return rbmn_main(^NSString *{ NSView *tv = rbl2_tv(); id found = nil; int k = 0; if (name.length) { NSMutableArray *ls = [NSMutableArray array]; rbst_collect(tv.layer, 0, ls);
    for (CALayer *l in ls) { id it = rbc_item(l); if (![str(msg0(it, "displayName")) isEqual:name]) continue; if (k++ == idx) { found = it; break; } } } rbh_hoverTo(found); return [NSString stringWithFormat:@"hover=%@", str(msg0(gHvItem, "displayName")) ?: @"-"]; }); }
__attribute__((constructor)) static void rbh_ctor2(void) { Class c = objc_getClass("FFAnchoredSequenceAudioSource"); if (c) { Class m = object_getClass(c); class_replaceMethod(m, SEL_("rb_hv_on:"), (IMP)rbh_pOn, "@@:B"); class_replaceMethod(m, SEL_("rb_hv_stat"), (IMP)rbh_pStat, "@@:"); class_replaceMethod(m, SEL_("rb_hv_hover:idx:"), (IMP)rbh_pHover, "@@:@i"); } }
// v472: rb_hv_roll:idx:fx:fy: = what FCP does on mouse movement: itemAtPoint: -> -[TLKTimelineView setRolloverItem:] (our hook). fx<0: clear (nil item)
static NSString *rbh_pRoll(id s, SEL c, NSString *name, int idx, double fx, double fy) { return rbmn_main(^NSString *{ NSView *tv = rbl2_tv(); NSMutableArray *ls = [NSMutableArray array]; if (tv.layer) rbst_collect(tv.layer, 0, ls); int k = 0; int s0 = gHvSets;
    if (fx < 0) { ((void(*)(id,SEL,id))objc_msgSend)(tv, SEL_("setRolloverItem:"), nil); return [NSString stringWithFormat:@"cleared sets+%d hover=%@", gHvSets - s0, str(msg0(gHvItem, "displayName")) ?: @"-"]; }
    for (CALayer *l in ls) { id it = rbc_item(l); if (![str(msg0(it, "displayName")) isEqual:name]) continue; if (k++ != idx) continue;
        CGRect rr = [tv.layer convertRect:l.bounds fromLayer:l]; NSPoint pv = NSMakePoint(rr.origin.x + rr.size.width * fx, rr.origin.y + rr.size.height * fy);
        id hit = ((id(*)(id,SEL,NSPoint))objc_msgSend)(tv, SEL_("itemAtPoint:"), pv); ((void(*)(id,SEL,id))objc_msgSend)(tv, SEL_("setRolloverItem:"), hit);
        id cur = ((id(*)(id,SEL))objc_msgSend)(tv, SEL_("rolloverItem"));
        return [NSString stringWithFormat:@"hit=%@ (%@) same-as-layer-item=%d; setRolloverItem calls+%d; tv.rolloverItem=%@ (%@); our gHvItem=%@ equal=%d", str(msg0(hit, "displayName")), [hit class], hit == it || [hit isEqual:it], gHvSets - s0, str(msg0(cur, "displayName")), [cur class], str(msg0(gHvItem, "displayName")), gHvItem == cur || [gHvItem isEqual:cur]]; }
    return @"no such layer"; }); }
__attribute__((constructor)) static void rbh_ctor3(void) { Class c = objc_getClass("FFAnchoredSequenceAudioSource"); if (c) class_replaceMethod(object_getClass(c), SEL_("rb_hv_roll:idx:fx:fy:"), (IMP)rbh_pRoll, "@@:@idd"); }

// v474: FCP re-sets zPosition of item layers outside layoutSublayers (after a paste/reload every clip is back at z 6 and the grown mix covers its clips). Post-hook on PETimelineItemLayer setZPosition:
// schedules ONE coalesced re-apply (refreshAll) shortly after; our own z writes (gHvInZ) are ignored.
static void (*gHvOrigSetZ)(id, SEL, CGFloat); static BOOL gHvZPending;
static void rbh_setZ(id self, SEL c, CGFloat z) { gHvOrigSetZ(self, c, z); if (gHvInZ || gHvZPending || !gEnabled || !gOvOn || !gHvOn) return; gHvZPending = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.06 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ gHvZPending = NO; @try { if (rbh_subUIDs().count) rbh_refreshAll(NO); } @catch (id e) {} }); }
__attribute__((constructor)) static void rbh_ctor4(void) { Class q = objc_getClass("PETimelineItemLayer"); if (!q) return; SEL s = SEL_("setZPosition:"); IMP orig = class_getMethodImplementation([CALayer class], s); gHvOrigSetZ = (void *)orig;
    Method m = class_getInstanceMethod(q, s); if (m && method_getImplementation(m) != orig) { gHvOrigSetZ = (void *)method_getImplementation(m); method_setImplementation(m, (IMP)rbh_setZ); } else class_addMethod(q, s, (IMP)rbh_setZ, "v@:d"); }
