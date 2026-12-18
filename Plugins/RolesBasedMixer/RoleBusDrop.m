// RoleBusDrop (v422): drag-and-drop of effects onto a subrole mix container. See hooks below.
static NSView *rbd_findView(NSView *v, NSString *cn, int d) { if (d > 40) return nil; if ([NSStringFromClass(v.class) isEqual:cn]) return v; for (NSView *s in v.subviews) { NSView *r = rbd_findView(s, cn, d + 1); if (r) return r; } return nil; }
static id rbd_effectModule(NSString **why) {
    for (NSWindow *w in [NSApp windows]) { NSView *iv = rbd_findView(w.contentView, @"FFEffectLibraryItemView", 0); if (!iv) continue; NSMutableString *ch = [NSMutableString string];
        for (NSResponder *r = iv; r; r = r.nextResponder) { [ch appendFormat:@"%@ ", NSStringFromClass(r.class)]; if ([r respondsToSelector:SEL_("writeSelectionToPasteboard:")]) { if (why) *why = ch; return r; } }
        id m = nil; @try { m = [iv valueForKey:@"module"]; } @catch (id e) {} if (m && [m respondsToSelector:SEL_("writeSelectionToPasteboard:")]) { if (why) *why = @"KVC module"; return m; }
        if (why) *why = [@"no module in chain: " stringByAppendingString:ch]; return nil; }
    if (why) *why = @"no FFEffectLibraryItemView"; return nil; }
static NSString *rbd_pPB(id s, SEL c) { return RBM_ON_MAIN(({ NSString *why = nil; id m = rbd_effectModule(&why); NSMutableString *o = [NSMutableString stringWithFormat:@"module=%@ via %@\n", m ? NSStringFromClass([m class]) : @"nil", why];
    if (m) { NSPasteboard *pb = [NSPasteboard pasteboardWithUniqueName]; [pb clearContents]; @try { ((void(*)(id,SEL,id))objc_msgSend)(m, SEL_("writeSelectionToPasteboard:"), pb); } @catch (id e) { [o appendFormat:@"EXC %@\n", e]; }
        for (NSString *t in pb.types) { NSData *d = [pb dataForType:t]; [o appendFormat:@"type %@ bytes=%lu\n", t, (unsigned long)d.length]; } [pb releaseGlobally]; } o; })); }
__attribute__((constructor)) static void rbd_ctorPB(void) { Class c = objc_getClass("FFAnchoredSequenceAudioSource"); if (c) class_replaceMethod(object_getClass(c), SEL_("rb_d_pb"), (IMP)rbd_pPB, "@@:"); }
static void rbd_allViews(NSView *v, NSString *cn, NSMutableArray *out, int d) { if (d > 40) return; if ([NSStringFromClass(v.class) isEqual:cn]) [out addObject:v]; for (NSView *s in v.subviews) rbd_allViews(s, cn, out, d + 1); }
static NSString *rbd_itemName(NSView *iv) { id it = nil; @try { it = msg0(iv, "effectItem"); } @catch (id e) {} NSString *n = nil; for (NSString *k in @[@"itemDisplayName", @"name"]) { @try { id v = [it valueForKey:k]; if ([v isKindOfClass:[NSString class]]) { n = v; break; } } @catch (id e) {} } return n ?: [NSString stringWithFormat:@"%@", it]; }
static NSString *rbd_pItems(id s, SEL c) { return RBM_ON_MAIN(({ NSMutableString *o = [NSMutableString string]; for (NSWindow *w in [NSApp windows]) { NSMutableArray *a = [NSMutableArray array]; rbd_allViews(w.contentView, @"FFEffectLibraryItemView", a, 0); for (NSView *v in a) [o appendFormat:@"%@ [%@] sel=%d\n", rbd_itemName(v), NSStringFromClass([msg0(v, "effectItem") class]), (int)bool0(v, "selected")]; } o; })); }
__attribute__((constructor)) static void rbd_ctorItems(void) { Class c = objc_getClass("FFAnchoredSequenceAudioSource"); if (c) class_replaceMethod(object_getClass(c), SEL_("rb_d_items"), (IMP)rbd_pItems, "@@:"); }
// ---- pasteboard of a named library effect (same data FCP's drag writes: itemPasteboardData / itemPasteboardDataTypes) ----
// FCP's own drag source builds the NSDraggingItems; we call it with a synthetic event while a one-shot hook on NSView -beginDraggingSessionWithItems:event:source: captures the items and refuses the session.
static BOOL gRbdCapture; static NSArray *gRbdCaptured; static id (*gRbdBeginOrig)(id, SEL, NSArray *, NSEvent *, id);
static id rbd_begin(id self, SEL c, NSArray *items, NSEvent *ev, id src) { if (gRbdCapture) { gRbdCaptured = [items copy]; return nil; } return gRbdBeginOrig(self, c, items, ev, src); }
static NSPasteboard *gRbdCapPB; static void (*gRbdDragImgOrig)(id, SEL, NSImage *, NSPoint, NSSize, NSEvent *, NSPasteboard *, id, BOOL);
static void rbd_dragImg(id self, SEL c, NSImage *i, NSPoint p, NSSize o, NSEvent *e, NSPasteboard *pb, id src, BOOL sb) { if (gRbdCapture) { gRbdCapPB = pb; return; } gRbdDragImgOrig(self, c, i, p, o, e, pb, src, sb); }
static void rbd_installBegin(void) { { Method m2 = class_getInstanceMethod([NSView class], SEL_("dragImage:at:offset:event:pasteboard:source:slideBack:")); if (m2 && !gRbdDragImgOrig) { gRbdDragImgOrig = (void *)method_getImplementation(m2); method_setImplementation(m2, (IMP)rbd_dragImg); } } if (gRbdBeginOrig) return; Method m = class_getInstanceMethod([NSView class], SEL_("beginDraggingSessionWithItems:event:source:")); if (!m) return; gRbdBeginOrig = (void *)method_getImplementation(m); method_setImplementation(m, (IMP)rbd_begin); }
static NSPasteboard *rbd_makePB(NSString *name, NSString **err) { rbd_installBegin(); NSMutableArray *a = [NSMutableArray array]; for (NSWindow *w in [NSApp windows]) rbd_allViews(w.contentView, @"FFEffectLibraryItemView", a, 0);
    for (NSView *v in a) { id it = msg0(v, "effectItem"); if (![str(msg0(it, "itemDisplayName")) isEqual:name]) continue;
        id cv = nil; for (NSResponder *r = v; r; r = r.nextResponder) if ([r respondsToSelector:SEL_("beginDraggingEffectItemView:withEvent:")]) { cv = r; break; } if (!cv) { if (err) *err = @"no collection view"; return nil; }
        NSPoint p = [v convertPoint:NSMakePoint(10, 10) toView:nil]; NSEvent *ev = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDragged location:p modifierFlags:0 timestamp:[NSProcessInfo processInfo].systemUptime windowNumber:v.window.windowNumber context:nil eventNumber:1 clickCount:1 pressure:1];
        gRbdCaptured = nil; gRbdCapPB = nil; gRbdCapture = YES; @try { ((void(*)(id,SEL,id,id))objc_msgSend)(cv, SEL_("beginDraggingEffectItemView:withEvent:"), v, ev); } @catch (id e) { if (err) *err = [e description]; }
        if (!gRbdCaptured.count && !gRbdCapPB) @try { ((void(*)(id,SEL,id))objc_msgSend)(v, SEL_("beginDraggingEffectIcon:"), ev); } @catch (id e) { if (err) *err = [e description]; } gRbdCapture = NO;
        if (gRbdCapPB) return gRbdCapPB;
        if (!gRbdCaptured.count) { if (err && !*err) *err = @"no dragging items captured"; return nil; }
        NSPasteboard *pb = [NSPasteboard pasteboardWithUniqueName]; [pb clearContents]; NSMutableArray *ws = [NSMutableArray array]; for (NSDraggingItem *di in gRbdCaptured) if (di.item) [ws addObject:di.item]; [pb writeObjects:ws];
        if (!pb.types.count && err) *err = [NSString stringWithFormat:@"empty pasteboard, writers=%@", ws]; return pb; }
    if (err) *err = @"effect not found in browser"; return nil; }
static NSString *rbd_pMakePB(id s, SEL c, NSString *name) { return RBM_ON_MAIN(({ NSString *err = nil; NSPasteboard *pb = nil; @try { pb = rbd_makePB(name, &err); } @catch (id e) { err = [NSString stringWithFormat:@"EXC %@ %@", e, [[e callStackSymbols] subarrayWithRange:NSMakeRange(0, MIN(8, [[e callStackSymbols] count]))]]; } NSMutableString *o = [NSMutableString stringWithFormat:@"err=%@\n", err]; for (NSString *t in pb.types) [o appendFormat:@"type %@ %lu bytes, plist=%@\n", t, (unsigned long)[pb dataForType:t].length, [[[pb propertyListForType:t] description] substringToIndex:MIN(1500, [[[pb propertyListForType:t] description] length])]]; o; })); }
__attribute__((constructor)) static void rbd_ctorMk(void) { Class c = objc_getClass("FFAnchoredSequenceAudioSource"); if (c) class_replaceMethod(object_getClass(c), SEL_("rb_d_mkpb:"), (IMP)rbd_pMakePB, "@@:@"); }
static NSString *rbd_pItemInfo(id s, SEL c, NSString *name) { return RBM_ON_MAIN(({ NSMutableString *o = [NSMutableString string]; NSMutableArray *a = [NSMutableArray array]; for (NSWindow *w in [NSApp windows]) rbd_allViews(w.contentView, @"FFEffectLibraryItemView", a, 0);
    for (NSView *v in a) { id it = msg0(v, "effectItem"); if (![str(msg0(it, "itemDisplayName")) isEqual:name]) continue; [o appendFormat:@"effectID=%@ types=%@ dataClass=%@ instance=%@ kind=%@\n", msg0(it, "effectID"), msg0(it, "itemPasteboardDataTypes"), [msg0(it, "itemPasteboardData") class], [msg0(it, "effectInstance") class], msg0(it, "itemKind")]; break; } o; })); }
__attribute__((constructor)) static void rbd_ctorIi(void) { Class c = objc_getClass("FFAnchoredSequenceAudioSource"); if (c) class_replaceMethod(object_getClass(c), SEL_("rb_d_info:"), (IMP)rbd_pItemInfo, "@@:@"); }
static NSString *rbd_pTry(id s, SEL c, NSString *name, int mode) { return RBM_ON_MAIN(({ NSMutableString *o = [NSMutableString string]; NSMutableArray *a = [NSMutableArray array]; for (NSWindow *w in [NSApp windows]) rbd_allViews(w.contentView, @"FFEffectLibraryItemView", a, 0);
    for (NSView *v in a) { id it = msg0(v, "effectItem"); if (![str(msg0(it, "itemDisplayName")) isEqual:name]) continue; id cv = nil; for (NSResponder *r = v; r; r = r.nextResponder) if ([r respondsToSelector:SEL_("writeSelectionToPasteboard:")]) { cv = r; break; }
        id prev = msg0(cv, "selectedView"); ((void(*)(id,SEL,id))objc_msgSend)(cv, SEL_("setSelectedView:"), v); id arg = mode == 0 ? (id)[NSMutableArray array] : mode == 1 ? (id)[NSMutableDictionary dictionary] : (id)[NSMutableSet set];
        @try { ((void(*)(id,SEL,id))objc_msgSend)(cv, SEL_("writeSelectionToPasteboard:"), arg); [o appendFormat:@"ok arg=%@\n", arg]; } @catch (id e) { [o appendFormat:@"EXC %@\n", e]; }
        ((void(*)(id,SEL,id))objc_msgSend)(cv, SEL_("setSelectedView:"), prev); break; } o; })); }
__attribute__((constructor)) static void rbd_ctorTry(void) { Class c = objc_getClass("FFAnchoredSequenceAudioSource"); if (c) class_replaceMethod(object_getClass(c), SEL_("rb_d_try:mode:"), (IMP)rbd_pTry, "@@:@i"); }
// ---------------- redirect logic ----------------
static id gRbdMix;                                   // mix clip under the current effects-drag point (inside a container box, not on a clip), nil otherwise
static NSMutableArray *gRbdLog; static int gRbdRedirects, gRbdHooks; static BOOL gRbdOff, gRbdVerbose;
static void rbd_log(NSString *s) { if (!gRbdLog) gRbdLog = [NSMutableArray array]; [gRbdLog addObject:s]; if (gRbdLog.count > 200) [gRbdLog removeObjectAtIndex:0]; rb_log(@"drop: %@", s); }
static BOOL rbd_isEffectsDrag(NSPasteboard *pb) { @try { NSDictionary *d = [pb propertyListForType:@"com.apple.flexo.proFFPasteboardUTI"]; NSDictionary *ct = [d isKindOfClass:[NSDictionary class]] ? d[@"ffpasteboardcopiedtypes"] : nil; if ([ct isKindOfClass:[NSDictionary class]]) for (NSString *k in ct) if ([k hasPrefix:@"pb_effect"]) return YES; } @catch (id e) {} return NO; }
// the mix clip whose container box contains the point (TLK view coords) and no normal clip lies under it
static id rbd_mixAtPoint(NSView *tv, NSPoint pv, NSString **why) {
    if (!gEnabled || gRbdOff || !tv.layer) { if (why) *why = @"off"; return nil; } id hit = nil; @try { hit = ((id(*)(id,SEL,NSPoint))objc_msgSend)(tv, SEL_("itemAtPoint:"), pv); } @catch (id e) {}
    if (hit && !isBusClip(hit)) { if (why) *why = [NSString stringWithFormat:@"on clip %@", str(msg0(hit, "displayName"))]; return nil; }
    // v463: the mix is a normal full-height clip now: FCP's own hit test decides (clip -> clip, mix area outside clips -> mix). No redirect.
    if (why) *why = hit ? @"on mix (default)" : @"not in a box"; return nil; }
static void rbd_track(id tv, id info, const char *what) { gRbdMix = nil; if (!gEnabled || gRbdOff) return; @try { NSPasteboard *pb = ((id(*)(id,SEL))objc_msgSend)(info, SEL_("draggingPasteboard")); if (!rbd_isEffectsDrag(pb)) { gRbdMix = nil; return; }
        NSPoint wl = ((NSPoint(*)(id,SEL))objc_msgSend)(info, SEL_("draggingLocation")); NSPoint pv = [(NSView *)tv convertPoint:wl fromView:nil]; NSString *why = nil; gRbdMix = rbd_mixAtPoint(tv, pv, &why);
        if (gRbdVerbose) rbd_log([NSString stringWithFormat:@"%s pt=%@ -> %@ (%@)", what, NSStringFromPoint(pv), gRbdMix ? str(msg0(gRbdMix, "displayName")) : @"-", why]); } @catch (id e) { gRbdMix = nil; rb_log(@"drop: track exception %@", e); } }
// TLKTimelineView destination methods (pre-hooks: record the target, then the original)
static NSUInteger (*gRbdEnterOrig)(id, SEL, id), (*gRbdUpdOrig)(id, SEL, id); static BOOL (*gRbdPerfOrig)(id, SEL, id);
static NSUInteger rbd_enter(id self, SEL c, id info) { rbd_track(self, info, "entered"); return gRbdEnterOrig(self, c, info); }
static NSUInteger rbd_upd(id self, SEL c, id info) { rbd_track(self, info, "updated"); return gRbdUpdOrig(self, c, info); }
static BOOL rbd_perf(id self, SEL c, id info) { rbd_track(self, info, "perform"); return gRbdPerfOrig(self, c, info); }
static BOOL rbd_isContainer(id item) { if (!item) return YES; @try { id root = rbm_root(); return root && (item == root || [item isEqual:root]); } @catch (id e) {} return NO; }      // empty space: FCP hands the project's own collection (or nil) as the drop target
// module delegate: the item under the pointer is replaced by the mix clip
static NSUInteger (*gRbdValOrig)(id, SEL, id, id, id, long, id, void *); static id (*gRbdAccOrig)(id, SEL, id, id, id, long, id, CMTime, void *);
static NSUInteger rbd_val(id self, SEL c, id tv, id info, id item, long idx, id lane, void *t) { id it = item; if (gRbdMix && rbd_isContainer(item)) { it = gRbdMix; idx = -1; gRbdRedirects++; } NSUInteger r = gRbdValOrig(self, c, tv, info, it, idx, lane, t); if (gRbdVerbose) rbd_log([NSString stringWithFormat:@"validateDrop onItem=%@ -> %@ op=%lu", item ? str(msg0(item, "displayName")) : @"nil", it && it != item ? @"(redirected to mix)" : @"-", (unsigned long)r]); return r; }
static id rbd_acc(id self, SEL c, id tv, id info, id item, long idx, id lane, CMTime t, void *hl) { id it = item; if (gRbdMix && rbd_isContainer(item)) { it = gRbdMix; idx = -1; gRbdRedirects++; } if (gRbdVerbose) rbd_log([NSString stringWithFormat:@"acceptDrop onItem=%@ idx=%ld lane=%@ -> %@", item ? str(msg0(item, "displayName")) : @"nil", idx, lane ? NSStringFromClass([lane class]) : @"nil", it && it != item ? str(msg0(it, "displayName")) : @"-"]); return gRbdAccOrig(self, c, tv, info, it, idx, lane, t, hl); }
static id (*gRbdAcc2Orig)(id, SEL, id, id, CMTime, void *, void *); static NSUInteger (*gRbdVEOrig)(id, SEL, id, id, long); static NSUInteger (*gRbdVAOrig)(id, SEL, id, id);
static id rbd_acc2(id self, SEL c, id a, id item, CMTime t, void *hl, void *err) { id r = gRbdAcc2Orig(self, c, a, item, t, hl, err); NSString *es = @""; if (err) { id e = *(__unsafe_unretained id *)err; if (e) es = [e description]; } if (gRbdVerbose) rbd_log([NSString stringWithFormat:@"  _acceptDrop onItem=%@ t=%.3f ret=%@ err=%@", item ? str(msg0(item, "displayName")) : @"nil", CMTimeGetSeconds(t), r ? [r class] : @"nil", es]); return r; }
static NSUInteger rbd_ve(id self, SEL c, id a, id item, long idx) { NSUInteger r = gRbdVEOrig(self, c, a, item, idx); if (gRbdVerbose) rbd_log([NSString stringWithFormat:@"  _validateEffectsDrop onItem=%@ idx=%ld -> %lu", item ? str(msg0(item, "displayName")) : @"nil", idx, (unsigned long)r]); return r; }
static NSUInteger rbd_va(id self, SEL c, id a, id item) { NSUInteger r = gRbdVAOrig(self, c, a, item); if (gRbdVerbose) rbd_log([NSString stringWithFormat:@"  _validateAudioEffectsDrop onItem=%@ -> %lu", item ? str(msg0(item, "displayName")) : @"nil", (unsigned long)r]); return r; }
static void rbd_install(void) { if (gRbdHooks) return; Class tv = objc_getClass("TLKTimelineView"), md = objc_getClass("FFAnchoredTimelineModule"); if (!tv || !md) return; Method m;
    if ((m = class_getInstanceMethod(tv, SEL_("draggingEntered:")))) { gRbdEnterOrig = (void *)method_getImplementation(m); method_setImplementation(m, (IMP)rbd_enter); gRbdHooks |= 1; }
    if ((m = class_getInstanceMethod(tv, SEL_("draggingUpdated:")))) { gRbdUpdOrig = (void *)method_getImplementation(m); method_setImplementation(m, (IMP)rbd_upd); gRbdHooks |= 2; }
    if ((m = class_getInstanceMethod(tv, SEL_("performDragOperation:")))) { gRbdPerfOrig = (void *)method_getImplementation(m); method_setImplementation(m, (IMP)rbd_perf); gRbdHooks |= 4; }
    if ((m = class_getInstanceMethod(md, SEL_("timelineView:validateDrop:onItem:atIndex:inLane:dropTime:")))) { gRbdValOrig = (void *)method_getImplementation(m); method_setImplementation(m, (IMP)rbd_val); gRbdHooks |= 8; }
    if ((m = class_getInstanceMethod(md, SEL_("timelineView:acceptDrop:onItem:atIndex:inLane:dropTime:dropHighlight:")))) { gRbdAccOrig = (void *)method_getImplementation(m); method_setImplementation(m, (IMP)rbd_acc); gRbdHooks |= 16; }
    if ((m = class_getInstanceMethod(md, SEL_("_acceptDrop:onItem:dropTime:dropHighlight:error:")))) { gRbdAcc2Orig = (void *)method_getImplementation(m); method_setImplementation(m, (IMP)rbd_acc2); gRbdHooks |= 32; }
    if ((m = class_getInstanceMethod(md, SEL_("_validateEffectsDrop:onItem:atIndex:")))) { gRbdVEOrig = (void *)method_getImplementation(m); method_setImplementation(m, (IMP)rbd_ve); gRbdHooks |= 64; }
    if ((m = class_getInstanceMethod(md, SEL_("_validateAudioEffectsDrop:onItem:")))) { gRbdVAOrig = (void *)method_getImplementation(m); method_setImplementation(m, (IMP)rbd_va); gRbdHooks |= 128; }
    rb_log(@"drop: hooks installed mask=%d", gRbdHooks); }
// ---------------- synthetic drag (same destination calls AppKit makes for a real drag session) ----------------
static Class rbd_fakeClass(void) { static Class k; if (k) return k; k = objc_allocateClassPair([NSObject class], "RBFakeDragInfo", 0); if (!k) return objc_getClass("RBFakeDragInfo");
    class_addIvar(k, "_pt", sizeof(NSPoint), 3, "{CGPoint=dd}"); class_addIvar(k, "_pb", sizeof(id), sizeof(id) == 8 ? 3 : 2, "@"); class_addIvar(k, "_win", sizeof(id), 3, "@");
    Ivar ipt = class_getInstanceVariable(k, "_pt"), ipb = class_getInstanceVariable(k, "_pb"), iw = class_getInstanceVariable(k, "_win");
    class_addMethod(k, SEL_("draggingLocation"), imp_implementationWithBlock(^NSPoint(id me) { return *(NSPoint *)((char *)(__bridge void *)me + ivar_getOffset(ipt)); }), "{CGPoint=dd}16@0:8");
    class_addMethod(k, SEL_("draggingPasteboard"), imp_implementationWithBlock(^id(id me) { return object_getIvar(me, ipb); }), "@16@0:8");
    class_addMethod(k, SEL_("draggingDestinationWindow"), imp_implementationWithBlock(^id(id me) { return object_getIvar(me, iw); }), "@16@0:8");
    class_addMethod(k, SEL_("draggingSourceOperationMask"), imp_implementationWithBlock(^NSUInteger(id me) { return NSDragOperationCopy | NSDragOperationGeneric | NSDragOperationMove; }), "Q16@0:8");
    class_addMethod(k, SEL_("draggingSource"), imp_implementationWithBlock(^id(id me) { return nil; }), "@16@0:8");
    class_addMethod(k, SEL_("draggingFormation"), imp_implementationWithBlock(^long(id me) { return 0; }), "q16@0:8");
    class_addMethod(k, SEL_("animatesToDestination"), imp_implementationWithBlock(^BOOL(id me) { return NO; }), "B16@0:8");
    class_addMethod(k, SEL_("setAnimatesToDestination:"), imp_implementationWithBlock(^void(id me, BOOL b) {}), "v20@0:8B16");
    class_addMethod(k, SEL_("numberOfValidItemsForDrop"), imp_implementationWithBlock(^long(id me) { return 1; }), "q16@0:8");
    class_addMethod(k, SEL_("setNumberOfValidItemsForDrop:"), imp_implementationWithBlock(^void(id me, long n) {}), "v24@0:8q16");
    class_addMethod(k, SEL_("draggingSequenceNumber"), imp_implementationWithBlock(^long(id me) { return 4242; }), "q16@0:8");
    class_addMethod(k, SEL_("springLoadingHighlight"), imp_implementationWithBlock(^long(id me) { return 0; }), "q16@0:8");
    objc_registerClassPair(k); return k; }
static id rbd_makeInfo(NSPoint winPt, NSPasteboard *pb, NSWindow *w) { id o = [[rbd_fakeClass() alloc] init]; Class k = object_getClass(o); NSPoint *pp = (NSPoint *)((char *)(__bridge void *)o + ivar_getOffset(class_getInstanceVariable(k, "_pt"))); *pp = winPt;
    object_setIvar(o, class_getInstanceVariable(k, "_pb"), pb); object_setIvar(o, class_getInstanceVariable(k, "_win"), w); return o; }
static NSString *gRbdSimResult;
// rb_d_sim:x:y:perform: effect name, point in TLK view coords (use rb_d_pt for a layer), perform=NO hovers only (leaves the highlight state for a screenshot), YES performs the drop. Project id check is done by the caller.
static NSString *rbd_pSim(id s, SEL c, NSString *name, double x, double y, BOOL perform) { return RBM_ON_MAIN(({ NSMutableString *o = [NSMutableString string]; @try { rbd_install(); NSView *tv = rbl2_tv(); NSString *err = nil; NSPasteboard *pb = rbd_makePB(name, &err);
    if (!tv || !pb) [o appendFormat:@"no tv/pb: %@", err]; else { NSPoint pv = NSMakePoint(x, y); NSPoint wl = [tv convertPoint:pv toView:nil]; id info = rbd_makeInfo(wl, pb, tv.window); [gRbdLog removeAllObjects]; gRbdRedirects = 0;
        NSUInteger e = ((NSUInteger(*)(id,SEL,id))objc_msgSend)(tv, SEL_("draggingEntered:"), info); NSUInteger u = ((NSUInteger(*)(id,SEL,id))objc_msgSend)(tv, SEL_("draggingUpdated:"), info); u = ((NSUInteger(*)(id,SEL,id))objc_msgSend)(tv, SEL_("draggingUpdated:"), info);
        [o appendFormat:@"entered=%lu updated=%lu\n", (unsigned long)e, (unsigned long)u];
        if (perform) { BOOL pr = ((BOOL(*)(id,SEL,id))objc_msgSend)(tv, SEL_("prepareForDragOperation:"), info); BOOL ok = pr ? ((BOOL(*)(id,SEL,id))objc_msgSend)(tv, SEL_("performDragOperation:"), info) : NO; if (ok) ((void(*)(id,SEL,id))objc_msgSend)(tv, SEL_("concludeDragOperation:"), info); ((void(*)(id,SEL,id))objc_msgSend)(tv, SEL_("draggingEnded:"), info); [o appendFormat:@"prepare=%d perform=%d\n", pr, ok]; }
        else { gRbdSimResult = nil; }
        [o appendFormat:@"redirects=%d\n%@", gRbdRedirects, [gRbdLog componentsJoinedByString:@"\n"]]; } } @catch (id ex) { [o appendFormat:@"EXC %@", ex]; } o; })); }
static NSString *rbd_pExit(id s, SEL c) { return RBM_ON_MAIN(({ NSString *r = @"no view"; NSView *tv = rbl2_tv(); if (tv) { NSPasteboard *pb = [NSPasteboard pasteboardWithUniqueName]; id info = rbd_makeInfo(NSMakePoint(5, 5), pb, tv.window); @try { ((void(*)(id,SEL,id))objc_msgSend)(tv, SEL_("draggingExited:"), info); ((void(*)(id,SEL,id))objc_msgSend)(tv, SEL_("draggingEnded:"), info); r = @"exited"; } @catch (id e) { r = [e description]; } } r; })); }
// centre (TLK view coords) of the container box of a mix, optionally with a y offset from the box bottom: rb_d_pt:  key  -> "x y" of a point inside the box that is not on the mix row / a clip (empty area)
static NSString *rbd_pLog(id s, SEL c) { return [gRbdLog componentsJoinedByString:@"\n"] ?: @""; }
static NSString *rbd_pVerbose(id s, SEL c, BOOL on) { gRbdVerbose = on; return @"ok"; }
static NSString *rbd_pOff(id s, SEL c, BOOL off) { gRbdOff = off; return [NSString stringWithFormat:@"off=%d hooks=%d redirects=%d", gRbdOff, gRbdHooks, gRbdRedirects]; }
__attribute__((constructor)) static void rbd_ctorSim(void) { Class c = objc_getClass("FFAnchoredSequenceAudioSource"); if (!c) return; Class m = object_getClass(c);
    class_replaceMethod(m, SEL_("rb_d_sim:x:y:perform:"), (IMP)rbd_pSim, "@@:@ddB"); class_replaceMethod(m, SEL_("rb_d_exit"), (IMP)rbd_pExit, "@@:"); class_replaceMethod(m, SEL_("rb_d_log"), (IMP)rbd_pLog, "@@:"); class_replaceMethod(m, SEL_("rb_d_off:"), (IMP)rbd_pOff, "@@:B"); class_replaceMethod(m, SEL_("rb_d_verbose:"), (IMP)rbd_pVerbose, "@@:B");
    /* v463: no production hooks; rbd_install runs only from the rb_d_sim test harness */ }
static NSString *rbd_pPtClip(id s, SEL c, NSString *key) { return RBM_ON_MAIN(({ NSString *r = @"none"; NSView *tv = rbl2_tv(); NSMutableArray *ls = [NSMutableArray array]; if (tv.layer) rbst_collect(tv.layer, 0, ls);
    for (CALayer *l in ls) { id it = rbc_item(l); if (!it || isBusClip(it) || l.hidden || ![rbst_roleUIDs(it) containsObject:key]) continue; CGRect rr = [tv.layer convertRect:l.bounds fromLayer:l]; r = [NSString stringWithFormat:@"%.2f %.2f", CGRectGetMidX(rr), CGRectGetMidY(rr)]; break; } r; })); }
__attribute__((constructor)) static void rbd_ctorPtClip(void) { Class c = objc_getClass("FFAnchoredSequenceAudioSource"); if (c) class_replaceMethod(object_getClass(c), SEL_("rb_d_ptclip:"), (IMP)rbd_pPtClip, "@@:@"); }
