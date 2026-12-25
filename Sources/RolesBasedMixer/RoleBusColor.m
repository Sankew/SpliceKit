// RoleBusColor (v284): clip colour probe + (later) the "component" shade for plugin mix clips.
static NSString *rbc_rgb(id c) {
    if (!c) return @"nil"; @try {
        if ([c isKindOfClass:[NSColor class]]) { NSColor *x = [(NSColor *)c colorUsingColorSpace:[NSColorSpace sRGBColorSpace]]; return x ? [NSString stringWithFormat:@"(%.3f %.3f %.3f %.2f)", x.redComponent, x.greenComponent, x.blueComponent, x.alphaComponent] : @"nsc?"; }
        CGColorRef cg = (__bridge CGColorRef)c; if (CFGetTypeID(cg) == CGColorGetTypeID()) { NSColor *x = [[NSColor colorWithCGColor:cg] colorUsingColorSpace:[NSColorSpace sRGBColorSpace]]; return x ? [NSString stringWithFormat:@"(%.3f %.3f %.3f %.2f)", x.redComponent, x.greenComponent, x.blueComponent, x.alphaComponent] : @"cg?"; }
    } @catch (id e) {}
    return [c description];
}
static NSString *rbc_layerColors(CALayer *l) {
    NSMutableString *o = [NSMutableString string];
    if (l.backgroundColor) [o appendFormat:@" bg=%@", rbc_rgb((__bridge id)l.backgroundColor)];
    if ([l isKindOfClass:[CAShapeLayer class]]) { CAShapeLayer *s = (CAShapeLayer *)l; if (s.fillColor) [o appendFormat:@" fill=%@", rbc_rgb((__bridge id)s.fillColor)]; if (s.strokeColor) [o appendFormat:@" stroke=%@", rbc_rgb((__bridge id)s.strokeColor)]; }
    if (l.borderWidth > 0 && l.borderColor) [o appendFormat:@" border=%@", rbc_rgb((__bridge id)l.borderColor)];
    return o;
}
static NSString *rbc_dump(id s, SEL c, NSString *filter) { return RBM_ON_MAIN(({ NSMutableString *o = [NSMutableString string]; NSView *tv = rbl2_tv();
    if (!tv) { [o appendString:@"no timeline view"]; } else {
        __block void (^walk)(CALayer *, int, id); __weak __block void (^weakWalk)(CALayer *, int, id); __block int shown = 0;
        walk = ^(CALayer *l, int depth, id itemLayer) {
            void (^goWalk)(CALayer *, int, id) = weakWalk;
            NSString *cn = NSStringFromClass([l class]); BOOL isItem = [cn isEqual:@"PETimelineItemLayer"] || [cn isEqual:@"TLKItemLayer"];
            if (isItem) { id item = msg0(l, "item") ?: msg0(l, "representedObject"); NSString *nm = str(msg0(item, "displayName")) ?: @"?";
                if (!filter.length || [nm rangeOfString:filter].location != NSNotFound) { id sch = msg0(l, "colorScheme");
                    [o appendFormat:@"ITEM '%@' %@ audioComp=%d scheme=%@ base=%@ itemBg=%@ itemBgDarker=%@ webbing=%@ waveform=%@ fg=%@\n", nm, cn, (int)bool0(l, "audioComponent"), [sch class], rbc_rgb(msg0(sch, "baseColor")), rbc_rgb(msg0(sch, "itemBackgroundColor")), rbc_rgb(msg0(sch, "itemBackgroundDarkerColor")), rbc_rgb(msg0(sch, "componentWebbingBackgroundColor")), rbc_rgb(msg0(sch, "audioWaveformColor")), rbc_rgb(msg0(sch, "itemForegroundColor"))];
                    { NSMutableString *fills = [NSMutableString string]; __block void (^fw)(CALayer *, int); __weak __block void (^weakFw)(CALayer *, int); fw = ^(CALayer *q, int dd) { void (^goFw)(CALayer *, int) = weakFw; NSString *qc = NSStringFromClass(q.class); if ([qc containsString:@"BackgroundFillLayer"] || [qc containsString:@"Waveform"]) [fills appendFormat:@"   %@%@\n", qc, rbc_layerColors(q)]; if (dd < 6 && goFw) for (CALayer *z in q.sublayers) goFw(z, dd + 1); }; weakFw = fw; fw(l, 0); [o appendString:fills]; [o appendFormat:@"   lighter=%@ highlighted=%@\n", rbc_rgb(msg0(sch, "itemBackgroundLighterColor")), rbc_rgb(msg0(sch, "itemUnfocusedBackgroundColor"))]; } shown++; } }
            if (goWalk) for (CALayer *sl in [l.sublayers copy]) if (shown < 60) goWalk(sl, depth + 1, itemLayer); };
        weakWalk = walk;
        walk(tv.layer, 0, nil); [o appendFormat:@"items shown %d\n", shown]; }
    o; })); }
static NSString *rbc_item2(id s, SEL c, NSString *name) { return RBM_ON_MAIN(({ NSMutableString *o = [NSMutableString string]; NSView *tv = rbl2_tv(); __block void (^walk)(CALayer *, int); __weak __block void (^weakWalk)(CALayer *, int); __block BOOL in = NO;
    if (tv) { walk = ^(CALayer *l, int d) { void (^goWalk)(CALayer *, int) = weakWalk; NSString *cn = NSStringFromClass([l class]); BOOL was = in; if ([cn isEqual:@"PETimelineItemLayer"]) { id it = msg0(l, "item"); in = [str(msg0(it, "displayName")) isEqual:name]; was = in; }
        if (in) { NSRect r = [tv.layer convertRect:l.bounds fromLayer:l]; [o appendFormat:@"%*s%@ r=%@ hidden=%d op=%.2f%@\n", d, "", cn, NSStringFromRect(r), l.hidden, l.opacity, rbc_layerColors(l)]; }
        if (goWalk) for (CALayer *sl in [l.sublayers copy]) goWalk(sl, d + 1); if ([cn isEqual:@"PETimelineItemLayer"]) in = NO; }; weakWalk = walk; walk(tv.layer, 0); } o; })); }
static NSString *rbc_deep(id s, SEL c, int maxDepth) { return RBM_ON_MAIN(({ NSMutableString *o = [NSMutableString string]; NSView *tv = rbl2_tv(); __block void (^walk)(CALayer *, int); __weak __block void (^weakWalk)(CALayer *, int); __block int n = 0; __block BOOL inItems = NO;
    if (!tv) { [o appendString:@"no tv"]; } else { walk = ^(CALayer *l, int d) { void (^goWalk)(CALayer *, int) = weakWalk; NSString *cn = NSStringFromClass([l class]);
        BOOL item = [cn containsString:@"ItemLayer"] || [cn containsString:@"Component"] || [cn containsString:@"Fragment"] || [cn containsString:@"Waveform"] || [cn containsString:@"Filmstrip"] || [cn containsString:@"Background"];
        if (item && n < 400) { n++; NSRect r = [tv.layer convertRect:l.bounds fromLayer:l]; [o appendFormat:@"%*s%@ r=%@%@\n", d, "", cn, NSStringFromRect(r), rbc_layerColors(l)]; }
        if (d < maxDepth && goWalk) for (CALayer *sl in [l.sublayers copy]) goWalk(sl, d + 1); };
        weakWalk = walk; walk(tv.layer, 0); } o; })); }
static NSString *rbc_reload(id s, SEL c) { return RBM_ON_MAIN(({ NSView *tv = rbl2_tv(); if ([tv respondsToSelector:SEL_("reloadData")]) ((void(*)(id,SEL))objc_msgSend)(tv, SEL_("reloadData")); @"reloaded"; })); }
static NSString *rbc_expand(id s, SEL c, NSString *name, BOOL on) { return RBM_ON_MAIN(({ id tl = activeTimeline(), root = rbm_root(), it = nil; for (NSDictionary *d in rbg_allAnchored(root)) if ([str(msg0(d[@"item"], "displayName")) isEqual:name]) it = d[@"item"];
    if (!it) { id cs = msg0(root, "containedItems"); for (id x in cs) if ([str(msg0(x, "displayName")) isEqual:name]) it = x; }
    NSString *r = @"not found"; if (it) { r = [NSString stringWithFormat:@"can=%d before=%d", ((BOOL(*)(id,SEL,id))objc_msgSend)(tl, SEL_("canShowAudioComponentsForItem:"), it), ((BOOL(*)(id,SEL,id))objc_msgSend)(tl, SEL_("shouldShowAudioComponentsForItem:"), it)];
        ((void(*)(id,SEL,BOOL,id))objc_msgSend)(tl, SEL_("setShowAudioComponents:forItem:"), on, it); r = [r stringByAppendingFormat:@" after=%d", ((BOOL(*)(id,SEL,id))objc_msgSend)(tl, SEL_("shouldShowAudioComponentsForItem:"), it)]; }
    r; })); }
static void rbc_register2(Class meta);
static void rbc_register(Class meta) {
    rbc_register2(meta);
#ifdef ROLEBUS_TEST_ACCESSORS
    class_replaceMethod(meta, SEL_("rb_cl_item:"), (IMP)rbc_item2, "@@:@"); class_replaceMethod(meta, SEL_("rb_cl_deep:"), (IMP)rbc_deep, "@@:i"); class_replaceMethod(meta, SEL_("rb_cl_reload"), (IMP)rbc_reload, "@@:"); class_replaceMethod(meta, SEL_("rb_cl_expand:on:"), (IMP)rbc_expand, "@@:@B"); class_replaceMethod(meta, SEL_("rb_cl_dump:"), (IMP)rbc_dump, "@@:@");
#else
    (void)meta;
#endif
}

// ---- v289: mix clips draw like FCP's audio role components: the scheme's itemBackgroundColor (normal clips use the lighter shade) ----
// 2026-11-22 (Brian: "try it flipped"): defaults RBSubShadeFlip = YES -> subrole mix clips get the LIGHT clip shade and the clips in expanded subrole lanes the DARKEST shade (role mixes stay in between)
static id (*gOrigFill)(id, SEL, id); static BOOL gColorLog; static int gColorLogN; static BOOL gColorOn = YES;
static id rbc_item(id layer) { return msg0(layer, "item") ?: msg0(layer, "representedObject"); }
static id rbc_fillColor(id self, SEL c, id arg) {
    id r = gOrigFill(self, c, arg);
    if (gColorOn && gEnabled) @try { id item = rbc_item(self);
        if (item && isBusClip(item)) { id sch = msg0(self, "colorScheme"); id ib = msg0(sch, "itemBackgroundColor");
            if (gColorLog && gColorLogN++ < 40) rb_log(@"colorlog %@: arg=%@ ret=%@ itemBg=%@ lighter=%@ darker=%@", str(msg0(item, "displayName")), arg ? [arg description] : @"nil", rbc_rgb(r), rbc_rgb(ib), rbc_rgb(msg0(sch, "itemBackgroundLighterColor")), rbc_rgb(msg0(sch, "itemBackgroundDarkerColor")));
            /* 2026-11-22 (Brian): subrole mixes always take the role mix colour (itemBackgroundColor, below), in both shade settings; the menu item only decides whether their clips are darker or lighter */
            if (ib && isSubMixClip(item)) { NSColor *d = rb_subDarker(ib); if (d) return d; }      // v655 (Brian): subrole mixes 10 % darker than the role colour
            if (ib) return ib;      // the scheme's own itemBackgroundColor = the shade FCP gives audio role components (normal clips use the lighter one)
        }      // 2026-12-07 (Brian): "Darker Subrole Clips" removed; clips keep FCP's own colours
    } @catch (id e) {}
    return r;
}
// v326: Master Mix clip = grey like a compound clip's parent bar (FCP's compound scheme measured live: FFRoleColorScheme base (0.408 0.435 0.482)); body, waveform, selection all come from the scheme.
static id (*gOrigScheme)(id, SEL); static id gGreyScheme; static BOOL gGreyOn = YES;
static id rbc_greyScheme(void) { if (!gGreyScheme) { Class K = objc_getClass("FFRoleColorScheme"); NSColor *base = [NSColor colorWithSRGBRed:0.408 green:0.435 blue:0.482 alpha:1]; gGreyScheme = ((id(*)(id,SEL,id))objc_msgSend)([K alloc], SEL_("initWithBaseColor:"), base); } return gGreyScheme; }
static id rbc_scheme(id self, SEL c) {
    id r = gOrigScheme(self, c);
    if (gGreyOn && gEnabled) @try { id item = rbc_item(self);
        if (item && isMasterClip(item)) { if (rbc_greyScheme()) return gGreyScheme; } } @catch (id e) {}
    return r;
}
// v336: the waveform picture is rendered with the FFFilmstripCell's scheme (the role colour); for the Master Mix clip use the compound-grey scheme (waveform colour (0.78 0.78 0.78), FCP's own peak colouring is kept).
static void (*gOrigColorize)(id, SEL, id); static int gGreyCell;
static void rbc_colorize(id self, SEL c, id req) {
    gOrigColorize(self, c, req);
    if (gGreyOn && gEnabled) @try { id sk = msg0(self, "skimmable");
        if (sk && isMasterClip(sk) && rbc_greyScheme()) { ((void(*)(id,SEL,id))objc_msgSend)(req, SEL_("setAudioWaveformColorScheme:"), gGreyScheme); gGreyCell++; } } @catch (id e) {}
}
static void rbc_installCell(void) { Class q = objc_getClass("FFFilmstripCell"); Method m = q ? class_getInstanceMethod(q, SEL_("_colorizeImageRequest:")) : NULL; if (!m || gOrigColorize) return; gOrigColorize = (void(*)(id,SEL,id))method_getImplementation(m); SpliceKit_setImplementation(q, m, (IMP)rbc_colorize); }
// v343: the volume line / keyframes / fade handles are drawn by FFCurveEditorLayer (and subclasses) from their own roleColorScheme -> the same grey scheme for the Master Mix only
static id (*gOrigCurveScheme)(id, SEL); static int gGreyCurve;
static id rbc_curveScheme(id self, SEL c) {
    id r = gOrigCurveScheme(self, c);
    if (gGreyOn && gEnabled) @try { CALayer *l = (CALayer *)self; for (int i = 0; l && i < 14; i++, l = l.superlayer) if ([NSStringFromClass(l.class) isEqual:@"PETimelineItemLayer"]) { id it = msg0(l, "item") ?: msg0(l, "representedObject"); if (it && isMasterClip(it) && rbc_greyScheme()) { gGreyCurve++; return gGreyScheme; } break; } } @catch (id e) {}
    return r;
}
static void rbc_installCurve(void) { Class q = objc_getClass("FFCurveEditorLayer"); Method m = q ? class_getInstanceMethod(q, SEL_("roleColorScheme")) : NULL; if (!m || gOrigCurveScheme) return; gOrigCurveScheme = (id(*)(id,SEL))method_getImplementation(m); SpliceKit_setImplementation(q, m, (IMP)rbc_curveScheme); }
static void rbc_shapes(CALayer *l, int d, NSMutableString *o) { NSString *cn = NSStringFromClass(l.class); NSString *c = rbc_layerColors(l); if (c.length && d > 0) [o appendFormat:@"%*s%@ %@%@\n", d, "", cn, NSStringFromRect(l.frame), c]; for (CALayer *z in [l.sublayers copy]) rbc_shapes(z, d + 1, o); }
static void rbc_findCurve(CALayer *l, BOOL inM, NSMutableString *o) { if ([NSStringFromClass(l.class) isEqual:@"PETimelineItemLayer"]) { id it = msg0(l, "item") ?: msg0(l, "representedObject"); inM = it && isMasterClip(it); }
    if (inM && [l isKindOfClass:objc_getClass("FFCurveEditorLayer")] && l.frame.size.width > 1000) { [o appendFormat:@"== %@ %@\n", NSStringFromClass(l.class), NSStringFromRect(l.frame)]; rbc_shapes(l, 1, o); return; } for (CALayer *z in [l.sublayers copy]) rbc_findCurve(z, inM, o); }
static NSString *rbc_curveColors(id s, SEL c) { return RBM_ON_MAIN(({ NSMutableString *o = [NSMutableString string]; NSView *tv = rbl2_tv(); if (tv) rbc_findCurve(tv.layer, NO, o); o; })); }
static char kGreyPainted, kGreyPainted2;
static void rbc_curvePass(CALayer *l, BOOL inMaster, int *n) { NSString *cn = NSStringFromClass(l.class); if ([cn isEqual:@"PETimelineItemLayer"]) { id it = msg0(l, "item") ?: msg0(l, "representedObject"); inMaster = it && isMasterClip(it); }
    if (inMaster && rbc_greyScheme() && [l isKindOfClass:objc_getClass("FFCurveEditorLayer")]) { id cur = nil; @try { cur = [l valueForKey:@"_roleColorScheme"]; } @catch (id e) {}
        if (cur != gGreyScheme && objc_getAssociatedObject(l, &kGreyPainted) != gGreyScheme) { objc_setAssociatedObject(l, &kGreyPainted, gGreyScheme, OBJC_ASSOCIATION_ASSIGN); if ([l respondsToSelector:SEL_("setRoleColorScheme:")]) ((void(*)(id,SEL,id))objc_msgSend)(l, SEL_("setRoleColorScheme:"), gGreyScheme); else { @try { [l setValue:gGreyScheme forKey:@"_roleColorScheme"]; } @catch (id e) {} }
            if ([l respondsToSelector:SEL_("colorSchemeHasChanged")]) ((void(*)(id,SEL))objc_msgSend)(l, SEL_("colorSchemeHasChanged")); if ([l respondsToSelector:SEL_("updateFadeColors")]) ((void(*)(id,SEL))objc_msgSend)(l, SEL_("updateFadeColors")); [l setNeedsDisplay]; (*n)++; } }
    for (CALayer *z in [l.sublayers copy]) rbc_curvePass(z, inMaster, n); }
static int gStLayouts;      // RoleBusStyle.m
static void rbc_paintCurves(void) { if (!gGreyOn || !gEnabled || !rbc_greyScheme()) return;
    { static int lastL = -1, tick; static long lastGen = -1; if (!gPerfOff && lastL == gStLayouts && lastGen == gRBGen && (++tick % 10)) return; lastL = gStLayouts; lastGen = gRBGen; }      // v458: the full layer-tree walk only when item layers were laid out / the sequence changed (else every 10th tick)
    NSView *tv = rbl2_tv(); if (!tv) return; int n = 0; rbc_curvePass(tv.layer, NO, &n); if (n) { gGreyCurve += n; rb_log(@"color: repainted %d curve layers grey", n); } }
static NSString *rbc_paintNow(id s, SEL c) { return RBM_ON_MAIN(({ rbc_paintCurves(); [NSString stringWithFormat:@"greyCurve=%d scheme=%@ on=%d en=%d", gGreyCurve, gGreyScheme, gGreyOn, gEnabled]; })); }
// v361: every FCP lookup of the Master Mix role colour (roles index row, lane header/background, role chips) answers the compound grey scheme
static NSSet *rbc_masterOnlyUIDsSlow(id lib);
// v458: memoised per library + generation (gRBGen: sequence edit / undo / redo / project switch) + 1 s; role renames/creations bump gRBGen through FFSequenceEditedNotification-style notes or expire within 1 s. Called per item layer from the colour hooks (was ~16 % of reloadData).
static NSSet *rbc_masterOnlyUIDs(id lib) {
    if (gPerfOff || !lib) return rbc_masterOnlyUIDsSlow(lib);
    static __unsafe_unretained id cLib; static long cGen = -1; static double cAt; static NSSet *cSet; static NSObject *lock; static dispatch_once_t once; dispatch_once(&once, ^{ lock = [NSObject new]; });
    double now = CACurrentMediaTime();
    @synchronized (lock) { if (cSet && cLib == lib && cGen == gRBGen && now - cAt < 1.0) return cSet; }
    NSSet *r = rbc_masterOnlyUIDsSlow(lib);
    @synchronized (lock) { cLib = lib; cGen = gRBGen; cAt = now; cSet = r; }
    return r;
}
static void rbc_invalidateRoleCache(void) { gRBGen++; }
static NSSet *rbc_masterOnlyUIDsSlow(id lib) {
    NSMutableSet *o = [NSMutableSet set];
    @try { for (id r in [msg0(lib, "mainRoles") copy]) { NSString *u = uidOfRole(r); if (!u || !rbrg_isMasterRole(r)) continue; [o addObject:u];
            id subs = ((id(*)(id,SEL,id))objc_msgSend)(lib, SEL_("orderedSubRoleUIDsForMainRoleUID:"), u); for (NSString *x in subs) [o addObject:x]; } } @catch (id e) {}
    return o; }
static id (*gOrigRoleScheme)(id, SEL, id, id); static id (*gOrigLaneScheme)(id, SEL, id); static int gGreyRole, gGreyLane;
static id rbc_roleScheme(id self, SEL c, id uid, id lib) {
    id r = gOrigRoleScheme(self, c, uid, lib);
    if (gGreyOn && gEnabled && uid && lib) @try { if ([rbc_masterOnlyUIDs(lib) containsObject:uid] && rbc_greyScheme()) { gGreyRole++; return gGreyScheme; } } @catch (id e) {}
    return r;
}
static id rbc_laneScheme(id self, SEL c, id lane) {
    id r = gOrigLaneScheme(self, c, lane);
    if (gGreyOn && gEnabled && lane) @try { NSString *u = str(msg0(lane, "uid")); id lib = msg0(activeSequence(), "library"); if (u && lib && [rbc_masterOnlyUIDs(lib) containsObject:u] && rbc_greyScheme()) { gGreyLane++; return gGreyScheme; } } @catch (id e) {}
    return r;
}
static id (*gOrigLaneMgr2)(id, SEL, id);
static id rbc_laneMgr2(id self, SEL c, id lane) {
    id r = gOrigLaneMgr2(self, c, lane);
    if (gGreyOn && gEnabled && lane) @try { NSString *u = [lane respondsToSelector:SEL_("uid")] ? str(msg0(lane, "uid")) : ([lane isKindOfClass:[NSString class]] ? lane : nil); id lib = msg0(activeSequence(), "library"); if (u && lib && [rbc_masterOnlyUIDs(lib) containsObject:u] && rbc_greyScheme()) { gGreyLane++; return gGreyScheme; } } @catch (id e) {}
    return r;
}
static void (*gOrigSetTint)(id, SEL, id); static BOOL gTintLog;
static void rbc_setTint(id self, SEL c, id col) { if (gTintLog) { NSArray *st = [NSThread callStackSymbols]; NSMutableString *f = [NSMutableString string]; for (NSUInteger i = 1; i < MIN(st.count, 8); i++) { NSString *l = st[i]; NSRange r = [l rangeOfString:@"0x"]; [f appendFormat:@" | %@", r.location != NSNotFound && l.length > r.location + 19 ? [l substringFromIndex:r.location + 19] : l]; } rb_log(@"tintLog: setRoleTint %@%@", rbc_rgb(col), f); }
    if (gGreyOn && gEnabled) @try { NSView *v = (NSView *)self; for (int i = 0; v && i < 6 && ![v respondsToSelector:SEL_("_updateLaneColor")]; i++) v = v.superview; if ([v respondsToSelector:SEL_("_updateLaneColor")]) { id nd = msg0(v, "objectValue"); id lane = msg0(nd, "representedObject"); NSString *u = lane ? str(msg0(lane, "uid")) : nil; id lib = msg0(activeSequence(), "library"); if (u && lib && [rbc_masterOnlyUIDs(lib) containsObject:u] && rbc_greyScheme()) col = msg0(gGreyScheme, "roleOnOffCheckboxColor") ?: col; } } @catch (id e) {}
    gOrigSetTint(self, c, col); }
static void rbc_installTint(void) { if (gOrigSetTint) return; Class q = objc_getClass("FFRoleColorEnableButton"); Method m = q ? class_getInstanceMethod(q, SEL_("setRoleTint:")) : NULL; if (m) { gOrigSetTint = (void(*)(id,SEL,id))method_getImplementation(m); SpliceKit_setImplementation(q, m, (IMP)rbc_setTint); } }
static NSString *rbc_tintLog(id s, SEL c, BOOL on) { gTintLog = on; if (on && !gOrigSetTint) { Class q = objc_getClass("FFRoleColorEnableButton"); Method m = q ? class_getInstanceMethod(q, SEL_("setRoleTint:")) : NULL; if (m) { gOrigSetTint = (void(*)(id,SEL,id))method_getImplementation(m); SpliceKit_setImplementation(q, m, (IMP)rbc_setTint); } } return @"ok"; }
static NSImage *rbc_recolor(NSImage *im, NSColor *col) { if (!im) return nil; NSImage *o = [im copy]; [o lockFocus]; [col set]; NSRectFillUsingOperation(NSMakeRect(0, 0, o.size.width, o.size.height), NSCompositingOperationSourceAtop); [o unlockFocus]; o.template = NO; return o; }
static BOOL rbc_cellIsMaster(NSView *cell) { id nd = msg0(cell, "objectValue"); id lane = msg0(nd, "representedObject"); NSString *u = lane ? str(msg0(lane, "uid")) : nil; id lib = msg0(activeSequence(), "library"); return u && lib && [rbc_masterOnlyUIDs(lib) containsObject:u]; }
static void (*gOrigUpdLane)(id, SEL);
static void rbc_updLane(id self, SEL c) { gOrigUpdLane(self, c);
    if (gGreyOn && gEnabled) @try { if (rbc_cellIsMaster((NSView *)self) && rbc_greyScheme()) { NSColor *g = msg0(gGreyScheme, "roleOnOffCheckboxColor");
            for (NSString *k in @[@"arrangeButton", @"focusButton", @"hideButton"]) { NSButton *b = msg0(self, k.UTF8String); if (![b isKindOfClass:[NSButton class]]) continue;
                if (b.alternateImage && objc_getAssociatedObject(b, &kGreyPainted) != b.alternateImage) { NSImage *na = rbc_recolor(b.alternateImage, g); b.alternateImage = na; objc_setAssociatedObject(b, &kGreyPainted, na, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
                if (b.state == NSControlStateValueOn && b.image && objc_getAssociatedObject(b, &kGreyPainted2) != b.image) { NSImage *ni = rbc_recolor(b.image, g); b.image = ni; objc_setAssociatedObject(b, &kGreyPainted2, ni, OBJC_ASSOCIATION_RETAIN_NONATOMIC); } } } } @catch (id e) {} }
static void rbc_installUpd(void) { Class q = objc_getClass("FFDataListLanesOutlineCellView"); Method m = q ? class_getInstanceMethod(q, SEL_("_updateLaneColor")) : NULL; if (m && !gOrigUpdLane) { gOrigUpdLane = (void(*)(id,SEL))method_getImplementation(m); SpliceKit_setImplementation(q, m, (IMP)rbc_updLane); } }
static id (*gOrigNodeScheme)(id, SEL);
static id rbc_nodeScheme(id self, SEL c) {
    id r = gOrigNodeScheme(self, c);
    if (gGreyOn && gEnabled) @try { id lane = msg0(self, "representedObject"); NSString *u = lane ? str(msg0(lane, "uid")) : nil; id lib = msg0(activeSequence(), "library"); if (u && lib && [rbc_masterOnlyUIDs(lib) containsObject:u] && rbc_greyScheme()) { gGreyLane++; return gGreyScheme; } } @catch (id e) {}
    return r;
}
static id (*gOrigLaneObjScheme)(id, SEL);
static id rbc_laneObjScheme(id self, SEL c) {
    id r = gOrigLaneObjScheme(self, c);
    if (gGreyOn && gEnabled) @try { NSString *u = str(msg0(self, "uid")); id lib = msg0(activeSequence(), "library"); if (u && lib && [rbc_masterOnlyUIDs(lib) containsObject:u] && rbc_greyScheme()) { gGreyLane++; return gGreyScheme; } } @catch (id e) {}
    return r;
}
static void rbc_installRole(void) {
    { Class nc = objc_getClass("FFDataListLaneNode"); Method m5 = nc ? class_getInstanceMethod(nc, SEL_("nodeColorScheme")) : NULL; if (m5 && !gOrigNodeScheme) { gOrigNodeScheme = (id(*)(id,SEL))method_getImplementation(m5); SpliceKit_setImplementation(nc, m5, (IMP)rbc_nodeScheme); } }
    { Class lm2 = objc_getClass("FFOrganizedLaneManager"); Method m4 = lm2 ? class_getInstanceMethod(lm2, SEL_("colorScheme:")) : NULL; if (m4 && !gOrigLaneMgr2) { gOrigLaneMgr2 = (id(*)(id,SEL,id))method_getImplementation(m4); SpliceKit_setImplementation(lm2, m4, (IMP)rbc_laneMgr2); } }
    { Class ol = objc_getClass("FFOrganizedLane"); Method m3 = ol ? class_getInstanceMethod(ol, SEL_("colorScheme")) : NULL; if (m3 && !gOrigLaneObjScheme) { gOrigLaneObjScheme = (id(*)(id,SEL))method_getImplementation(m3); SpliceKit_setImplementation(ol, m3, (IMP)rbc_laneObjScheme); } }
    Class fc = objc_getClass("FFColorForRole"); Method m = fc ? class_getClassMethod(fc, SEL_("colorSchemeForRoleUID:inLibrary:")) : NULL;
    if (m && !gOrigRoleScheme) { gOrigRoleScheme = (id(*)(id,SEL,id,id))method_getImplementation(m); SpliceKit_setImplementation(object_getClass(fc), m, (IMP)rbc_roleScheme); }
    Class lm = objc_getClass("FFOrganizedLaneManager"); Method m2 = lm ? class_getInstanceMethod(lm, SEL_("colorSchemeForOrganizedLane:")) : NULL;
    if (m2 && !gOrigLaneScheme) { gOrigLaneScheme = (id(*)(id,SEL,id))method_getImplementation(m2); SpliceKit_setImplementation(lm, m2, (IMP)rbc_laneScheme); }
}
static void rbc_refreshRoleColors(void) { gRBGen++; @try { id lib = msg0(activeSequence(), "library"); Class fc = objc_getClass("FFColorForRole"); if (lib && fc) ((void(*)(id,SEL,id))objc_msgSend)((id)fc, SEL_("clearRoleUIDColorIndexCacheForLibrary:"), lib); NSView *ov = rbr_outline(); if ([ov respondsToSelector:SEL_("reloadData")]) ((void(*)(id,SEL))objc_msgSend)(ov, SEL_("reloadData")); NSView *tv = rbl2_tv(); if ([tv respondsToSelector:SEL_("reloadData")]) ((void(*)(id,SEL))objc_msgSend)(tv, SEL_("reloadData")); } @catch (id e) {} }
static NSString *rbc_reloadAll(id s, SEL c) { return RBM_ON_MAIN(({ rbc_refreshRoleColors(); @"reloaded"; })); }
static NSString *rbc_cellUpdate(id s, SEL c) { return RBM_ON_MAIN(({ NSMutableString *o = [NSMutableString string]; NSView *ov = rbr_outline();
    if ([ov isKindOfClass:[NSOutlineView class]]) { NSOutlineView *ol = (NSOutlineView *)ov; for (NSInteger i = 0; i < ol.numberOfRows; i++) { NSView *cell = [ol viewAtColumn:0 row:i makeIfNecessary:NO]; if (!cell || ![cell respondsToSelector:SEL_("_updateLaneColor")]) continue; id ov2 = msg0(cell, "objectValue"); id lane = msg0(ov2, "representedObject") ?: ov2;
            ((void(*)(id,SEL,id))objc_msgSend)(cell, SEL_("setObjectValue:"), ov2); ((void(*)(id,SEL))objc_msgSend)(cell, SEL_("_updateLaneColor")); [cell setNeedsDisplay:YES]; id sch = [lane respondsToSelector:SEL_("colorScheme")] ? msg0(lane, "colorScheme") : nil;
            id ns = msg0(ov2, "nodeColorScheme"); if (i == 1) { id gs = rbc_greyScheme(); [o appendFormat:@"   GREY base=%@ onoff=%@ focusActive=%@ divider=%@ laneBg=%@ fg=%@\n", rbc_rgb(msg0(gs, "baseColor")), rbc_rgb(msg0(gs, "roleOnOffCheckboxColor")), rbc_rgb(msg0(gs, "roleFocusActiveColor")), rbc_rgb(msg0(gs, "roleDividerColor")), rbc_rgb(msg0(gs, "backgroundColor")), rbc_rgb(msg0(gs, "foregroundColor"))]; id ds = ((id(*)(id,SEL,id,id))gOrigRoleScheme)((id)objc_getClass("FFColorForRole"), SEL_("colorSchemeForRoleUID:inLibrary:"), @"AzxbPvadwQbKPP4kwdFxLVg", msg0(activeSequence(), "library")); [o appendFormat:@"   DIALOGUE base=%@ onoff=%@ focusActive=%@ divider=%@\n", rbc_rgb(msg0(ds, "baseColor")), rbc_rgb(msg0(ds, "roleOnOffCheckboxColor")), rbc_rgb(msg0(ds, "roleFocusActiveColor")), rbc_rgb(msg0(ds, "roleDividerColor"))]; } id tint = msg0(msg0(cell, "enableButton"), "roleTint"); [o appendFormat:@"%ld %@ laneScheme=%@ node=%@ tint=%@ greyNode=%d\n", (long)i, str(msg0(lane, "name")), rbc_rgb(msg0(sch, "baseColor")), rbc_rgb(msg0(ns, "baseColor")), rbc_rgb(tint), gGreyLane]; } } o; })); }
static NSString *rbc_btnClasses(id s, SEL c) { return RBM_ON_MAIN(({ NSMutableString *o = [NSMutableString string]; NSView *ov = rbr_outline(); if ([ov isKindOfClass:[NSOutlineView class]]) { NSOutlineView *ol = (NSOutlineView *)ov; NSView *cell = [ol viewAtColumn:0 row:1 makeIfNecessary:NO]; for (NSString *k in @[@"arrangeButton", @"focusButton", @"hideButton", @"enableButton"]) { id b = msg0(cell, k.UTF8String); NSMutableString *m = [NSMutableString string]; unsigned n = 0; Class cl = [b class]; for (; cl && cl != [NSObject class]; cl = class_getSuperclass(cl)) { [m appendFormat:@" %@", NSStringFromClass(cl)]; Method *ms = class_copyMethodList(cl, &n); for (unsigned i = 0; i < n; i++) { NSString *nm = NSStringFromSelector(method_getName(ms[i])); if ([nm.lowercaseString containsString:@"tint"] || [nm.lowercaseString containsString:@"color"]) [m appendFormat:@"(%@)", nm]; } free(ms); } NSView *c2 = [ol viewAtColumn:0 row:2 makeIfNecessary:NO]; id b2 = msg0(c2, k.UTF8String); [o appendFormat:@"%@: master layerBg=%@ sub=%lu state=%ld | dialogue layerBg=%@ sub=%lu state=%ld\n", k, ((NSView *)b).layer.backgroundColor ? rbc_rgb((__bridge id)((NSView *)b).layer.backgroundColor) : @"-", (unsigned long)((NSView *)b).layer.sublayers.count, (long)[(NSButton *)b state], ((NSView *)b2).layer.backgroundColor ? rbc_rgb((__bridge id)((NSView *)b2).layer.backgroundColor) : @"-", (unsigned long)((NSView *)b2).layer.sublayers.count, (long)[(NSButton *)b2 state]]; (void)m; } } o; })); }
static NSString *rbc_expandClick(id s, SEL c, NSString *name) { return RBM_ON_MAIN(({ NSString *r = @"no outline"; NSView *ov = rbr_outline(); if ([ov isKindOfClass:[NSOutlineView class]]) { NSOutlineView *ol = (NSOutlineView *)ov; r = @"row not found";
    for (NSInteger i = 0; i < ol.numberOfRows; i++) { NSView *cell = [ol viewAtColumn:0 row:i makeIfNecessary:YES]; id nd = msg0(cell, "objectValue"); id lane = msg0(nd, "representedObject"); if (![str(msg0(lane, "name")) isEqual:name]) continue;
        NSButton *b = msg0(cell, "glyphExpandCollapseButton"); if (!b || b.hidden) b = msg0(cell, "textExpandCollapseButton"); if (!b) { r = @"no expand button"; break; } [b performClick:nil]; r = [NSString stringWithFormat:@"clicked %@ hidden=%d", NSStringFromClass([b class]), b.hidden]; break; } } r; })); }
static NSString *rbc_roleStat(id s, SEL c) { return [NSString stringWithFormat:@"greyRole=%d greyLane=%d", gGreyRole, gGreyLane]; }
static void rbc_setGrey(id s, SEL c, BOOL on) {
    (void)RBM_ON_MAIN(({ gGreyOn = on; NSView *tv = rbl2_tv(); if ([tv respondsToSelector:SEL_("reloadData")]) ((void(*)(id,SEL))objc_msgSend)(tv, SEL_("reloadData")); @"ok"; }));
}
static void rbc_tilesWalk(CALayer *l, int d, BOOL in, NSString *name, NSMutableString *o) { NSString *cn = NSStringFromClass(l.class); if ([cn isEqual:@"PETimelineItemLayer"]) { id it = msg0(l, "item") ?: msg0(l, "representedObject"); in = [str(msg0(it, "displayName")) rangeOfString:name].location != NSNotFound; }
    if (in && d < 16 && ![cn containsString:@"Background"]) { NSString *mc = @"-"; @try { id v = [l valueForKey:@"contentsMultiplyColor"]; if (v) mc = rbc_rgb(v); } @catch (id e) {}
        [o appendFormat:@"%*s%@ %@ contents=%d mult=%@ filters=%lu comp=%@ opacity=%.2f%@\n", d, "", cn, NSStringFromRect(l.frame), l.contents != nil, mc, (unsigned long)l.filters.count, l.compositingFilter, l.opacity, rbc_layerColors(l)]; }
    for (CALayer *z in [l.sublayers copy]) rbc_tilesWalk(z, d + 1, in, name, o); }
static NSString *rbc_tiles(id s, SEL c, NSString *name) { return RBM_ON_MAIN(({ NSMutableString *o = [NSMutableString string]; NSView *tv = rbl2_tv(); if (tv) rbc_tilesWalk(tv.layer, 0, NO, name, o); else [o appendString:@"no tv"]; [o appendFormat:@"[tiles v334 name=%@ len=%lu]", name, (unsigned long)o.length]; o; })); }
static void rbc_clsWalk(CALayer *l, NSMutableDictionary *cnt, NSMutableString *o, NSString *flt, int d) { NSString *cn = NSStringFromClass(l.class); cnt[cn] = @([cnt[cn] intValue] + 1);
    if (flt.length && [cn rangeOfString:flt options:NSCaseInsensitiveSearch].location != NSNotFound && [cnt[cn] intValue] <= 4) [o appendFormat:@"%@ frame=%@ super=%@ hidden=%d%@\n", cn, NSStringFromRect(l.frame), NSStringFromClass(l.superlayer.class), l.hidden, rbc_layerColors(l)];
    for (CALayer *z in [l.sublayers copy]) rbc_clsWalk(z, cnt, o, flt, d + 1); }
static NSString *rbc_chain(id s, SEL c) { return RBM_ON_MAIN(({ NSMutableString *o = [NSMutableString string]; NSMutableDictionary *cnt = [NSMutableDictionary dictionary]; NSMutableString *tmp = [NSMutableString string]; (void)tmp; NSView *tv = rbl2_tv();
    __block void (^w)(CALayer *); __weak __block void (^weakW)(CALayer *);
    w = ^(CALayer *l) { void (^goW)(CALayer *) = weakW; if ([NSStringFromClass(l.class) isEqual:@"FFCurveEditorAssetLayer"] && l.frame.size.width > 1000) { [o appendString:@"chain:"]; CALayer *q = l; for (int i = 0; q && i < 16; i++, q = q.superlayer) [o appendFormat:@" %@%@", NSStringFromClass(q.class), NSStringFromRect(q.frame).length ? @"" : @""]; [o appendString:@"\n"]; id sch = [l respondsToSelector:SEL_("roleColorScheme")] ? ((id(*)(id,SEL))objc_msgSend)(l, SEL_("roleColorScheme")) : nil; [o appendFormat:@" scheme=%@ base=%@\n", [sch class], rbc_rgb(msg0(sch, "baseColor"))]; }
        if (goW) for (CALayer *z in [l.sublayers copy]) goW(z); }; weakW = w; if (tv) w(tv.layer); o; })); }
static NSString *rbc_classes(id s, SEL c, NSString *flt) { return RBM_ON_MAIN(({ NSMutableDictionary *cnt = [NSMutableDictionary dictionary]; NSMutableString *o = [NSMutableString string]; NSView *tv = rbl2_tv(); if (tv) rbc_clsWalk(tv.layer, cnt, o, flt, 0);
    [o appendFormat:@"greyCurve=%d greyCell=%d\n", gGreyCurve, gGreyCell]; [o appendFormat:@"CLASSES %@\n", [[cnt.allKeys sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@","]]; o; })); }
static void rbc_setLog(id s, SEL c, BOOL on) { gColorLog = on; gColorLogN = 0; }
static void rbc_installHook(void) {
    Class q = objc_getClass("PETimelineItemLayer"); if (!q) return;
    Method m = class_getInstanceMethod(q, SEL_("_backgroundFillLayerColor:"));
    if (m && !gOrigFill) { gOrigFill = (id(*)(id,SEL,id))method_getImplementation(m); SpliceKit_setImplementation(q, m, (IMP)rbc_fillColor); rb_log(@"color: fill hook installed"); }
    Method ms = class_getInstanceMethod(q, SEL_("colorScheme"));
    if (ms && !gOrigScheme) { gOrigScheme = (id(*)(id,SEL))method_getImplementation(ms); SpliceKit_setImplementation(q, ms, (IMP)rbc_scheme); }
}
static BOOL rbc_installAll(void) {
    rbc_installHook(); rbc_installCell(); rbc_installCurve(); rbc_installRole(); rbc_installTint(); rbc_installUpd();
    return gOrigFill && gOrigScheme && gOrigColorize && gOrigCurveScheme && gOrigRoleScheme && gOrigLaneScheme && gOrigLaneMgr2 && gOrigNodeScheme && gOrigLaneObjScheme && gOrigSetTint && gOrigUpdLane;
}
static NSString *rbc_refresh(id s, SEL c) { return RBM_ON_MAIN(({ NSView *tv = rbl2_tv(); if ([tv respondsToSelector:SEL_("reloadData")]) ((void(*)(id,SEL))objc_msgSend)(tv, SEL_("reloadData")); @"reloaded"; })); }
static void rbc_register2(Class meta) {
    (void)rbc_installAll();
#ifdef ROLEBUS_TEST_ACCESSORS
    class_replaceMethod(meta, SEL_("rb_cl_paint"), (IMP)rbc_paintNow, "@@:"); class_replaceMethod(meta, SEL_("rb_cl_curveColors"), (IMP)rbc_curveColors, "@@:"); class_replaceMethod(meta, SEL_("rb_cl_chain"), (IMP)rbc_chain, "@@:"); class_replaceMethod(meta, SEL_("rb_cl_classes:"), (IMP)rbc_classes, "@@:@"); class_replaceMethod(meta, SEL_("rb_cl_tiles:"), (IMP)rbc_tiles, "@@:@"); class_replaceMethod(meta, SEL_("rb_cl_log:"), (IMP)rbc_setLog, "v@:B"); class_replaceMethod(meta, SEL_("rb_cl_grey:"), (IMP)rbc_setGrey, "v@:B"); class_replaceMethod(meta, SEL_("rb_cl_reloadAll"), (IMP)rbc_reloadAll, "@@:"); class_replaceMethod(meta, SEL_("rb_cl_cellUpdate"), (IMP)rbc_cellUpdate, "@@:"); class_replaceMethod(meta, SEL_("rb_cl_tintLog:"), (IMP)rbc_tintLog, "@@:B"); class_replaceMethod(meta, SEL_("rb_cl_btnClasses"), (IMP)rbc_btnClasses, "@@:"); class_replaceMethod(meta, SEL_("rb_cl_expandClick:"), (IMP)rbc_expandClick, "@@:@"); class_replaceMethod(meta, SEL_("rb_cl_roleStat"), (IMP)rbc_roleStat, "@@:");
#else
    (void)meta;
#endif
}
