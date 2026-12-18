// RoleBusAudit: read-only clipping audit helpers (bridge-only). rb_q_pop -> real popover window geometry; rb_q_tips -> tip text widths.
static void rbq_dump(NSView *v, int d, NSMutableString *o, NSView *base) {
    NSRect f = [v convertRect:v.bounds toView:base];
    [o appendFormat:@"%*s%@ %@ txt=%@\n", d * 2, "", NSStringFromClass([v class]), NSStringFromRect(f), [v respondsToSelector:@selector(stringValue)] ? [(id)v stringValue] : @""];
    if (d < 5) for (NSView *s in v.subviews) rbq_dump(s, d + 1, o, base);
}
static void rbq_extent(NSView *v, NSView *base, CGFloat *minx, CGFloat *maxx, CGFloat *miny, CGFloat *maxy) {
    for (NSView *s in v.subviews) {
        if (s.hidden) continue;
        if (s.subviews.count && ![s isKindOfClass:[NSControl class]]) { rbq_extent(s, base, minx, maxx, miny, maxy); continue; }
        NSRect f = [s convertRect:s.bounds toView:base];
        if (NSMinX(f) < *minx) *minx = NSMinX(f); if (NSMaxX(f) > *maxx) *maxx = NSMaxX(f); if (NSMinY(f) < *miny) *miny = NSMinY(f); if (NSMaxY(f) > *maxy) *maxy = NSMaxY(f);
    }
}
static NSString *rbq_pop(id s, SEL c) {
    return RBX_MAIN(({ NSMutableString *o = [NSMutableString string]; NSMutableArray *ws = [NSMutableArray array];
        for (NSWindow *w in NSApp.windows) { [ws addObject:w]; for (NSWindow *k in w.childWindows) [ws addObject:k]; }
        int n = 0;
        for (NSWindow *w in ws) {
            NSString *cn = NSStringFromClass([w class]); if (![cn containsString:@"Popover"]) continue; n++;
            NSView *cv = w.contentView; id lay = cv.layer; id sup = cv.superview;
            [o appendFormat:@"WIN %@ frame=%@ visible=%d cv=%@ %@ cornerRadius(cv.layer)=%.1f super=%@ superRadius=%.1f\n", cn, NSStringFromRect(w.frame), w.visible, NSStringFromClass([cv class]), NSStringFromRect(cv.frame), [lay respondsToSelector:@selector(cornerRadius)] ? [(CALayer *)lay cornerRadius] : -1.0, NSStringFromClass([sup class]), [[sup layer] cornerRadius]];
            @try { id ms = [cv valueForKey:@"_cornerRadius"]; [o appendFormat:@"  _cornerRadius=%@\n", ms]; } @catch (id e) {}
            rbq_dump(cv.superview ?: cv, 0, o, cv.superview ?: cv);
        }
        if (!n) [o appendString:@"no popover window"];
        [o copy]; }));
}
static NSString *rbq_popContent(id s, SEL c) {     // extent of OUR laid-out content inside every shown popover (strip or roles-index) vs the popover content size
    return RBX_MAIN(({ NSMutableString *o = [NSMutableString string];
        NSMutableArray *pops = [NSMutableArray array];
        for (RBMixerStrip *st in [[[RBMixerCtl shared] mixerView] strips]) if (st.popover.shown) [pops addObject:@[st.roleName, st.popover]];
        for (RBRoleAcc *a in [[RBRoleCtl shared] all]) if (a.popover.shown) [pops addObject:@[[@"idx:" stringByAppendingString:a.roleName ?: @"?"], a.popover]];
        for (NSArray *pp in pops) {
            NSPopover *p = pp[1]; NSViewController *vc = p.contentViewController; NSView *v = vc.view; NSRect b = v.bounds;
            CGFloat minx = 1e9, maxx = -1e9, miny = 1e9, maxy = -1e9; rbq_extent(v, v, &minx, &maxx, &miny, &maxy);
            NSWindow *w = v.window; NSString *wc = w ? NSStringFromClass([w class]) : @"-";
            [o appendFormat:@"%@: content bounds=%@ contentSize=%@ our extent x[%.1f..%.1f] (left inset %.1f, right inset %.1f) y[%.1f..%.1f] (bottom %.1f top %.1f) window=%@ winFrame=%@\n", pp[0], NSStringFromRect(b), NSStringFromSize(p.contentSize), minx, maxx, minx - NSMinX(b), NSMaxX(b) - maxx, miny, maxy, miny - NSMinY(b), NSMaxY(b) - maxy, wc, w ? NSStringFromRect(w.frame) : @""];
            if (w && w.contentView) { NSView *cv = w.contentView; [o appendFormat:@"  popover window contentView=%@ %@ vcview in window coords=%@\n", NSStringFromClass([cv class]), NSStringFromRect(cv.bounds), NSStringFromRect([v convertRect:v.bounds toView:cv])]; }
        }
        if (!pops.count) [o appendString:@"no shown popover"]; [o copy]; }));
}
static NSString *rbq_tips(id s, SEL c) {
    NSMutableString *o = [NSMutableString string];
    NSFont *f1 = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightMedium], *f2 = [NSFont systemFontOfSize:11 weight:NSFontWeightLight];
    for (NSString *t in @[@"-100.0", @"-inf", @"-∞", @"+12.0", @"-37.7", @"6.0"]) {
        [o appendFormat:@"'%@' lane-tip(52) width=%.1f (side space %.1f) | role-tip(40) width=%.1f (side space %.1f)\n", t, [t sizeWithAttributes:@{NSFontAttributeName: f1}].width, (52 - [t sizeWithAttributes:@{NSFontAttributeName: f1}].width) / 2, [t sizeWithAttributes:@{NSFontAttributeName: f2}].width, (40 - [t sizeWithAttributes:@{NSFontAttributeName: f2}].width) / 2];
    }
    return o;
}

#include <dlfcn.h>
static NSString *rbq_cgshot(id s, SEL c, NSString *path) {   // CGWindowListCreateImage of the shown popover window (may be blank when the display sleeps)
    return RBX_MAIN(({ NSString *r = @"no popover window";
        typedef CGImageRef (*CGWLCI)(CGRect, uint32_t, uint32_t, uint32_t); CGWLCI fn = (CGWLCI)dlsym(RTLD_DEFAULT, "CGWindowListCreateImage");
        for (NSWindow *w in NSApp.windows) { NSMutableArray *a = [NSMutableArray arrayWithObject:w]; [a addObjectsFromArray:w.childWindows];
            for (NSWindow *k in a) if ([NSStringFromClass([k class]) containsString:@"Popover"] && k.visible) {
                if (!fn) { r = @"no CGWindowListCreateImage"; break; }
                CGImageRef im = fn(CGRectNull, 8 /*kCGWindowListOptionIncludingWindow*/, (uint32_t)k.windowNumber, 1 /*BoundsIgnoreFraming*/);
                if (!im) { r = @"nil image"; break; }
                NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:im]; NSData *d = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}]; [d writeToFile:path atomically:YES];
                r = [NSString stringWithFormat:@"wrote %lu bytes %zux%zu", (unsigned long)d.length, CGImageGetWidth(im), CGImageGetHeight(im)]; CGImageRelease(im); break; } }
        r; }));
}

static NSString *rbq_outline(id s, SEL c) {
    return RBX_MAIN(({ NSMutableString *o = [NSMutableString string];
        for (NSWindow *w in NSApp.windows) { NSView *v = rbr_findView(w.contentView, "FFDataListLanesOutlineView", 0); if (!v) continue;
            [o appendFormat:@"win %@ vis=%d frame=%@ outline frame=%@ hidden=%d hiddenAnc=%d\n", NSStringFromClass([w class]), w.visible, NSStringFromRect(w.frame), NSStringFromRect(v.frame), v.hidden, v.isHiddenOrHasHiddenAncestor];
            for (NSView *a = v; a; a = a.superview) [o appendFormat:@"  %@ hidden=%d frame=%@ alpha=%.1f\n", NSStringFromClass([a class]), a.hidden, NSStringFromRect(a.frame), a.alphaValue]; }
        if (!o.length) [o appendString:@"no outline view in any window"]; [o copy]; }));
}

static NSString *rbq_module(id s, SEL c) {
    return RBX_MAIN(({ NSMutableString *o = [NSMutableString string]; id mod = rbr_dataListModule();
        if (!mod) [o appendString:@"no module"]; else { NSView *v = nil; @try { v = [mod valueForKey:@"view"]; } @catch (id e) {}
            [o appendFormat:@"module %@ view=%@ win=%@ hiddenAnc=%d frame=%@\n", NSStringFromClass([mod class]), NSStringFromClass([v class]), v.window ? @"yes" : @"no", v.isHiddenOrHasHiddenAncestor, NSStringFromRect(v.frame)];
            if (v) rbq_dump(v, 0, o, v); }
        [o copy]; }));
}

static NSString *rbq_seg(id s, SEL c, int idx) {
    return RBX_MAIN(({ NSString *r = @"no seg"; id mod = rbr_dataListModule(); NSView *v = mod ? [mod valueForKey:@"view"] : nil;
        NSMutableArray *q = v ? [NSMutableArray arrayWithObject:v] : [NSMutableArray array];
        while (q.count) { NSView *x = q[0]; [q removeObjectAtIndex:0]; if ([NSStringFromClass([x class]) isEqual:@"LKSegmentedControl"] && ((NSSegmentedControl *)x).segmentCount == 3) { NSSegmentedControl *sc = (NSSegmentedControl *)x; sc.selectedSegment = idx; [NSApp activateIgnoringOtherApps:YES]; { NSRect cr = [sc bounds]; CGFloat segW = cr.size.width / 3; NSPoint lp = NSMakePoint(segW * (idx + 0.5), NSMidY(cr)); NSPoint wp = [sc convertPoint:lp toView:nil]; NSWindow *ww = sc.window; [ww sendEvent:rbx_mouse(NSEventTypeLeftMouseDown, wp, ww, 1)]; [ww sendEvent:rbx_mouse(NSEventTypeLeftMouseUp, wp, ww, 1)]; } r = [NSString stringWithFormat:@"act=%@ tgt=%@ selected %d", NSStringFromSelector(sc.action), NSStringFromClass([sc.target class]), idx]; break; } [q addObjectsFromArray:x.subviews]; }
        r; }));
}

static NSString *rbq_winshot(id s, SEL c, NSString *path) {    // CGWindowListCreateImage of the main FCP window
    return RBX_MAIN(({ NSString *r = @"fail"; typedef CGImageRef (*CGWLCI)(CGRect, uint32_t, uint32_t, uint32_t); CGWLCI fn = (CGWLCI)dlsym(RTLD_DEFAULT, "CGWindowListCreateImage");
        NSWindow *w = nil; for (NSWindow *k in NSApp.windows) if (k.visible && k.frame.size.width > 1000 && (!w || k.frame.size.width > w.frame.size.width)) w = k;
        if (fn && w) { CGImageRef im = fn(CGRectNull, 8, (uint32_t)w.windowNumber, 1); if (im) { NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:im]; NSData *d = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}]; [d writeToFile:path atomically:YES]; r = [NSString stringWithFormat:@"wrote %zux%zu", CGImageGetWidth(im), CGImageGetHeight(im)]; CGImageRelease(im); } }
        r; }));
}

static NSString *rbq_activate(id s, SEL c) {
    return RBX_MAIN(({ [NSApp activateIgnoringOtherApps:YES]; NSWindow *w = nil; for (NSWindow *k in NSApp.windows) if (k.visible && k.frame.size.width > 1000 && (!w || k.frame.size.width > w.frame.size.width)) w = k;
        [w makeKeyAndOrderFront:nil]; [NSString stringWithFormat:@"active=%d key=%@ main=%@", NSApp.isActive, NSStringFromClass([NSApp.keyWindow class]), NSStringFromClass([NSApp.mainWindow class])]; }));
}

static NSString *rbq_wins(id s, SEL c) {
    return RBX_MAIN(({ NSMutableString *o = [NSMutableString string]; [o appendFormat:@"active=%d hidden=%d\n", NSApp.isActive, NSApp.isHidden];
        for (NSWindow *w in NSApp.windows) [o appendFormat:@"%@ vis=%d key=%d main=%d canKey=%d mini=%d frame=%@ title=%@\n", NSStringFromClass([w class]), w.visible, w.isKeyWindow, w.isMainWindow, w.canBecomeKeyWindow, w.isMiniaturized, NSStringFromRect(w.frame), w.title]; [o copy]; }));
}

static NSString *rbq_focus(id s, SEL c) {
    return RBX_MAIN(({ NSWindow *w = nil; for (NSWindow *k in NSApp.windows) if ([NSStringFromClass([k class]) isEqual:@"PEWindow"]) w = k; NSString *fr = NSStringFromClass([w.firstResponder class]);
        NSMutableArray *q = [NSMutableArray arrayWithObject:w.contentView]; NSView *tv = nil; while (q.count) { NSView *x = q[0]; [q removeObjectAtIndex:0]; if ([NSStringFromClass([x class]) isEqual:@"FFProTimelineView"]) { tv = x; break; } [q addObjectsFromArray:x.subviews]; }
        BOOL ok = tv ? [w makeFirstResponder:tv] : NO; [NSString stringWithFormat:@"was %@ ; timelineView=%d focus ok=%d now %@", fr, tv != nil, ok, NSStringFromClass([w.firstResponder class])]; }));
}
static void rbq_install(Class meta) {
    class_replaceMethod(meta, SEL_("rb_q_pop"), (IMP)rbq_pop, "@@:"); class_replaceMethod(meta, SEL_("rb_q_popContent"), (IMP)rbq_popContent, "@@:"); class_replaceMethod(meta, SEL_("rb_q_cgshot:"), (IMP)rbq_cgshot, "@@:@"); class_replaceMethod(meta, SEL_("rb_q_outline"), (IMP)rbq_outline, "@@:"); class_replaceMethod(meta, SEL_("rb_q_module"), (IMP)rbq_module, "@@:"); class_replaceMethod(meta, SEL_("rb_q_seg:"), (IMP)rbq_seg, "@@:i"); class_replaceMethod(meta, SEL_("rb_q_winshot:"), (IMP)rbq_winshot, "@@:@"); class_replaceMethod(meta, SEL_("rb_q_activate"), (IMP)rbq_activate, "@@:"); class_replaceMethod(meta, SEL_("rb_q_wins"), (IMP)rbq_wins, "@@:"); class_replaceMethod(meta, SEL_("rb_q_focus"), (IMP)rbq_focus, "@@:"); class_replaceMethod(meta, SEL_("rb_q_tips"), (IMP)rbq_tips, "@@:");
}
