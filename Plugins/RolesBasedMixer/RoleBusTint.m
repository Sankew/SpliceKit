// RoleBusTint: effect windows of a role bus get the role colour in their title bar + "<Role> Role Mix — <Effect>" (v222). #included after RoleBusGuard.m
// Works for the mixer popover "Edit…", the roles-index fx button and FCP's own inspector (the effect is found in the bus stack; normal clip effects are left alone).
static NSString *rbw_busFor(id fx, NSString **name, NSColor **color) {
    id root = rbm_root(); if (!root || !fx) return nil;
    NSMutableArray *cands = [NSMutableArray array];
    for (NSDictionary *r in rbm_roleList(root)) [cands addObject:@[r[@"uuid"], r[@"name"], @NO]];
    for (NSDictionary *r in rbm_subList(root, nil)) [cands addObject:@[r[@"uuid"], r[@"name"], @NO, @YES]];
    [cands addObject:@[kMasterUID, @"Master", @YES]];
    for (NSArray *c in cands) {
        id st = rbm_stack(root, c[0], NO, NULL); if (!st) continue;
        BOOL has = NO; for (id e in [msg0(st, "effects") copy]) if (e == fx) { has = YES; break; }
        if (!has) continue;
        BOOL master = [c[2] boolValue];
        *name = master ? kMasterMixClipName : [NSString stringWithFormat:@"%@%@", (c.count > 3 ? kSubMixPrefix : kMixPrefix), c[1]];
        *color = master ? rbx_masterTag() : rbx_paneColorFrom(c.count > 3 ? rbx_subColorSource() : rbx_colorSource(), c[0], c[1]);      // 2026-12-13 (Brian): exactly the mixer's tag colour (role = Edit Roles palette colour, subrole = its darker shade, Master = Master Mix grey)
        return c[0];
    }
    return nil;
}
static void rbw_tintWindow(NSWindow *w, NSString *title, NSColor *color) {
    if (!w) return;
    NSView *tb = [[w standardWindowButton:NSWindowCloseButton] superview]; if (!tb) return;
    NSView *host = tb.superview ?: tb;      // title bar container
    NSView *ov = nil; for (NSView *v in host.subviews) if ([v.identifier isEqual:@"rbtint"]) ov = v; NSTextField *lb;
    if (!ov) {
        ov = [[NSView alloc] initWithFrame:tb.frame]; ov.identifier = @"rbtint"; ov.wantsLayer = YES; ov.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
        lb = [NSTextField labelWithString:@""]; lb.identifier = @"rbtintlb"; lb.alignment = NSTextAlignmentCenter; lb.font = [NSFont boldSystemFontOfSize:13]; lb.textColor = [NSColor whiteColor]; lb.lineBreakMode = NSLineBreakByTruncatingMiddle;
        [ov addSubview:lb];
        [host addSubview:ov positioned:NSWindowBelow relativeTo:tb];
        for (NSNumber *b in @[@(NSWindowCloseButton), @(NSWindowMiniaturizeButton), @(NSWindowZoomButton)]) { NSView *bv = [w standardWindowButton:b.integerValue]; if (bv) [bv.superview addSubview:bv positioned:NSWindowAbove relativeTo:nil]; }
    } else for (NSView *v in ov.subviews) if ([v.identifier isEqual:@"rbtintlb"]) lb = (NSTextField *)v;
    ov.frame = tb.frame; ov.layer.backgroundColor = color.CGColor; lb.textColor = rbx_plateText(color);
    lb.stringValue = title; [lb sizeToFit]; lb.frame = NSMakeRect(60, (ov.bounds.size.height - lb.frame.size.height) / 2, MAX(40, ov.bounds.size.width - 120), lb.frame.size.height); lb.autoresizingMask = NSViewWidthSizable;
    w.title = title; w.titleVisibility = NSWindowTitleHidden;
}
static void rbw_tintForEffect(id fx) {
    @try {
        NSString *bn = nil; NSColor *bc = nil; NSString *u = rbw_busFor(fx, &bn, &bc); if (!u) return;
        Class ec = objc_getClass("FFAudioEffectEditorWindowController");
        id wc = ((id(*)(id,SEL,id))objc_msgSend)((id)ec, SEL_("windowControllerForEffect:"), fx); NSWindow *w = wc ? msg0(wc, "window") : nil; if (!w) return;
        NSString *en = str(msg0(fx, "displayName")) ?: @"Effect";
        NSString *title = [bn isEqual:kMasterMixName] ? [NSString stringWithFormat:@"%@ — %@", bn, en] : [NSString stringWithFormat:@"%@ — %@", bn, en];
        rbw_tintWindow(w, title, bc); rb_log(@"tint: effect window of %@ tinted (%@)", bn, en);
    } @catch (id e) { rb_log(@"tint exception %@", e); }
}
// 2026-11-28 (Brian): Space / Shift-/ did nothing in a bus effect window opened from the mixer. That window came up with its
// header's bypass LKButton as first responder; a focused button claims Space (it would press bypass) before FCP's shortcuts see it.
// FCP's own effect windows keep the effect content view focused, where shortcuts pass through. Do the same for bus effect windows.
static void rbw_unfocusButton(NSWindow *w) {
    @try {
        if (!w) return; NSResponder *fr = w.firstResponder;
        if (![fr isKindOfClass:[NSControl class]] || [fr isKindOfClass:[NSTextView class]] || [fr isKindOfClass:[NSTextField class]]) return;
        id wc = w.windowController; NSView *content = nil;
        Ivar iv = wc ? class_getInstanceVariable([wc class], "_effectContainerView") : NULL; if (iv) content = object_getIvar(wc, iv);
        BOOL ok = [content isKindOfClass:[NSView class]] && [w makeFirstResponder:content];
        if (!ok) ok = [w makeFirstResponder:nil];
        rb_log(@"tint: focus moved off %@ in '%@' -> %@", NSStringFromClass([fr class]), w.title, ok ? NSStringFromClass([w.firstResponder class]) : @"FAILED");
    } @catch (id e) { rb_log(@"tint: focus exception %@", e); }
}
static void rbw_focusForEffect(id fx) {
    @try {
        NSString *bn = nil; NSColor *bc = nil; if (!rbw_busFor(fx, &bn, &bc)) return;
        id wc = ((id(*)(id,SEL,id))objc_msgSend)((id)objc_getClass("FFAudioEffectEditorWindowController"), SEL_("windowControllerForEffect:"), fx);
        rbw_unfocusButton(wc ? msg0(wc, "window") : nil);
    } @catch (id e) {}
}
// v622: v621's key pass-through removed (Brian: undo it). Log only: for any effect window, which view has focus when a key is
// pressed and whether it claims the key (AppKit skips FCP's command shortcuts when the focused view wants the key). No behaviour change.
static NSEvent *rbw_keyFilter(NSEvent *e) {
    @try {
        if (e.type != NSEventTypeKeyDown || e.isARepeat) return e;
        NSWindow *w = NSApp.keyWindow; if (!w || ![NSStringFromClass([w class]) hasPrefix:@"FFAudioEffectEditorWindow"]) return e;
        NSResponder *fr = w.firstResponder; NSMutableString *chain = [NSMutableString string];
        for (NSResponder *r = fr; r && chain.length < 400; r = r.nextResponder) [chain appendFormat:@"%@ > ", NSStringFromClass([r class])];
        int wants = -1; SEL ws = NSSelectorFromString(@"_wantsKeyDownForEvent:");
        if ([fr respondsToSelector:ws]) wants = ((BOOL(*)(id,SEL,id))objc_msgSend)(fr, ws, e) ? 1 : 0;
        rb_log(@"keylog: '%@' code %u mods 0x%lx in '%@' fr wants=%d chain %@", e.charactersIgnoringModifiers, e.keyCode, (unsigned long)(e.modifierFlags & 0xffff0000), w.title, wants, chain);
    } @catch (id x) {}
    return e;
}
// v629 (2026-11-28, Brian): the Preset menu of a HIDDEN bus effect window did nothing. FCP applies window presets through
// +[FFModelDocument performAction:withObjects:...], which looks up each effect's library document; our plugin-owned bus effects
// have none, so the change is skipped. For those effects do what the action's block does: -setFactoryPreset:presetID (factory)
// or -setFilePresetPath:presetType withFullPath:nil (user preset). The effect-window watcher then records the change (save +
// one "Edit Bus Effect" undo step). Effects on shown mix clips and normal clips go through FCP as before.
// v630 (2026-11-28, crash Final Cut Pro-2026-11-28-221153): Command-Z with a bus effect window in front aborted FCP:
// -[FFAudioEffectEditorWindow validateUserInterfaceItem:] sets the Undo item's title from [[self undoHandler] undoManager],
// and a bus effect (no clip in a timeline) has no undo handler -> setTitle:nil -> assertion. Give such windows the open
// project's undo handler (where our "Edit Bus Effect" steps live), like a clip effect window has its clip's timeline.
static IMP gO_winUndoHandler;
static id rbw_undoHandler(id self, SEL c) {
    id h = ((id(*)(id,SEL))gO_winUndoHandler)(self, c);
    if (!h) { @try { h = msg0(activeSequence(), "undoHandler"); } @catch (id e) { h = nil; } }
    return h;
}
static IMP gO_setPreset;
static void rbw_setPreset(id self, SEL c, id rep, long tag) {
    @try {
        id fx = [self respondsToSelector:SEL_("effect")] ? msg0(self, "effect") : nil;
        NSString *bn = nil; NSColor *bc = nil; NSString *u = (gEnabled && fx) ? rbw_busFor(fx, &bn, &bc) : nil;
        BOOL isClip = YES; if (u) rbm_stack(rbm_root(), u, NO, &isClip);
        if (u && !isClip) {
            if ([rep respondsToSelector:SEL_("presetID")]) {
                int pid = ((int(*)(id,SEL))objc_msgSend)(rep, SEL_("presetID"));
                ((void(*)(id,SEL,int))objc_msgSend)(fx, SEL_("setFactoryPreset:"), pid);
                rb_log(@"preset: factory preset %d on hidden bus %@ (%@) applied directly", pid, bn, str(msg0(fx, "displayName"))); return;
            }
            if ([rep respondsToSelector:SEL_("presetPath")] && [rep respondsToSelector:SEL_("presetType")]) {
                id path = msg0(rep, "presetPath"); unsigned long long type = ((unsigned long long(*)(id,SEL))objc_msgSend)(rep, SEL_("presetType"));
                ((void(*)(id,SEL,id,unsigned long long,id))objc_msgSend)(fx, SEL_("setFilePresetPath:filePresetType:withFullPath:"), path, type, nil);
                rb_log(@"preset: user preset %@ on hidden bus %@ applied directly", [path description].lastPathComponent, bn); return;
            }
            rb_log(@"preset: unknown preset object %@ on hidden bus %@, passed to FCP", NSStringFromClass([rep class]), bn);
        }
    } @catch (id e) { rb_log(@"preset exception %@", e); return; }
    ((void(*)(id,SEL,id,long))gO_setPreset)(self, c, rep, tag);
}
static IMP gO_showWC1, gO_showWC2;
static void rbw_after(id fx) { if (!gEnabled || !fx) return; rbw_tintForEffect(fx); rbw_focusForEffect(fx); dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ rbw_tintForEffect(fx); rbw_focusForEffect(fx); }); }
static void rbw_show1(id self, SEL c, id fx, id ctx) { ((void(*)(id,SEL,id,id))gO_showWC1)(self, c, fx, ctx); rbw_after(fx); }
static id rbw_show2(id self, SEL c, id fx, id ctx, BOOL g) { id r = ((id(*)(id,SEL,id,id,BOOL))gO_showWC2)(self, c, fx, ctx, g); rbw_after(fx); return r; }
static NSString *rbtint_all(id s, SEL c) { return RBM_ON_MAIN(({ int n = 0; for (NSWindow *w in [NSApp windows]) if ([NSStringFromClass([w class]) hasPrefix:@"FFAudioEffectEditorWindow"]) { id wc = w.windowController; id fx = wc ? msg0(wc, "effect") : nil; if (fx) { rbw_tintForEffect(fx); n++; } } [NSString stringWithFormat:@"%d windows", n]; })); }
static NSString *rbtint_shot(id s, SEL c, NSString *path) { return RBM_ON_MAIN(({ NSString *r = @"no effect window"; typedef CGImageRef (*F)(CGRect, uint32_t, uint32_t, uint32_t); F fn = (F)dlsym(RTLD_DEFAULT, "CGWindowListCreateImage"); int i = 0;
    for (NSWindow *w in [NSApp windows]) if ([NSStringFromClass([w class]) hasPrefix:@"FFAudioEffectEditorWindow"] && w.visible && fn) { NSView *fv = w.contentView.superview; NSBitmapImageRep *rep = [fv bitmapImageRepForCachingDisplayInRect:fv.bounds]; [fv cacheDisplayInRect:fv.bounds toBitmapImageRep:rep]; NSString *pp = [NSString stringWithFormat:@"%@-%d.png", [path stringByDeletingPathExtension], i++]; [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:pp atomically:YES]; r = [NSString stringWithFormat:@"%d shot(s) %@", i, pp]; }
    r; })); }
static void rbtint_install(void) {
    class_replaceMethod(object_getClass(objc_getClass("FFAnchoredSequenceAudioSource")), SEL_("rb_w_shot:"), (IMP)rbtint_shot, "@@:@");
    class_replaceMethod(object_getClass(objc_getClass("FFAnchoredSequenceAudioSource")), SEL_("rb_w_retint"), (IMP)rbtint_all, "@@:");
    Class mc = object_getClass(objc_getClass("FFAudioEffectEditorWindowController")); if (!mc) return;
    Method a = class_getInstanceMethod(mc, SEL_("showWindowControllerForEffect:context:")), b = class_getInstanceMethod(mc, SEL_("showWindowControllerForEffectDelegate:context:preferGeneric:"));
    if (a && !gO_showWC1) { gO_showWC1 = method_getImplementation(a); method_setImplementation(a, (IMP)rbw_show1); }
    if (b && !gO_showWC2) { gO_showWC2 = method_getImplementation(b); method_setImplementation(b, (IMP)rbw_show2); }
    { Method mu = class_getInstanceMethod(objc_getClass("FFAudioEffectEditorWindow"), SEL_("undoHandler")); if (mu && !gO_winUndoHandler) { gO_winUndoHandler = method_getImplementation(mu); method_setImplementation(mu, (IMP)rbw_undoHandler); } }
    { Method mp = class_getInstanceMethod(objc_getClass("FFAudioEffectEditorAudioUnitDelegate"), SEL_("setPresetFromRepresentedObject:tag:")); if (mp && !gO_setPreset) { gO_setPreset = method_getImplementation(mp); method_setImplementation(mp, (IMP)rbw_setPreset); } }
    static id sKeyMon; if (!sKeyMon) sKeyMon = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *e) { return rbw_keyFilter(e); }];
    static BOOL obs; if (!obs) { obs = YES;
        void (^chk)(NSNotification *) = ^(NSNotification *n) { if (!gEnabled) return; NSWindow *w = n.object; if (![w isKindOfClass:[NSWindow class]] || ![NSStringFromClass([w class]) hasPrefix:@"FFAudioEffectEditorWindow"]) return;
            NSView *tb = [[w standardWindowButton:NSWindowCloseButton] superview]; NSView *host = tb.superview ?: tb; for (NSView *v in host.subviews) if ([v.identifier isEqual:@"rbtint"]) { rbw_unfocusButton(w); return; }   // tinted = bus effect window
            id wc = w.windowController; id fx = wc && [wc respondsToSelector:SEL_("effect")] ? msg0(wc, "effect") : nil; if (fx) rbw_tintForEffect(fx); };
        for (NSString *nn in @[NSWindowDidBecomeKeyNotification, NSWindowDidExposeNotification, NSWindowDidBecomeMainNotification]) [[NSNotificationCenter defaultCenter] addObserverForName:nn object:nil queue:nil usingBlock:chk]; }
    rb_log(@"tint: hooks %d %d", a != NULL, b != NULL);
}
