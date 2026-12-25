// RoleBusUI (v475): per-project UI state of the "full-clip subrole mixes" design (board "Role mixer: full-clip subrole mixes", Brian 2026-11-20).
//   ui.hideClips   = YES: "Hide Clips" = busses only; every non-mix AUDIO clip is left out of the timeline VIEW (no model edit, no undo, audio plays on).
//   ui.hiddenSubs  = subrole uids whose "Mix - <Subrole>" clip is hidden by the three-diamond tile on the Roles row (view filter; the bus keeps processing).
// Stored in the library's __RoleBus/<id>.plist under "ui" (writeStore keeps it). hideClips is reset when the role mixes are turned off.
static NSMutableDictionary *gUIState;      // seqKey -> mutable dict { hideClips: BOOL, hiddenSubs: NSArray }
static BOOL rbRowFaderOn(void) { return [[NSUserDefaults standardUserDefaults] boolForKey:@"RBRowFader"]; }      // fader + meter accessory on Roles-index rows: off by default (design 2026-11-20)
static char rbUIRevision;
static NSArray *rbui_revision(NSString *key) {
    NSArray *owner = rb_storeOwner(key);
    return owner ? @[owner, rb_fileStamp(key) ?: @[]] : nil;
}
static NSMutableDictionary *rbui_state(NSString *key) {
    if (!key) return nil;
    if (!gUIState) gUIState = [NSMutableDictionary dictionary];
    NSMutableDictionary *d = gUIState[key];
    NSArray *revision = rbui_revision(key);
    if ([revision isEqual:objc_getAssociatedObject(d, &rbUIRevision)]) return d;
    [gUIState removeObjectForKey:key];
    NSDictionary *f = rb_storeForUpdate(key, nil);
    if (!f || ![revision isEqual:rbui_revision(key)] ||
        (f[@"ui"] && ![f[@"ui"] isKindOfClass:NSDictionary.class])) return nil;
    d = [f[@"ui"] mutableCopy] ?: [NSMutableDictionary dictionary];
    objc_setAssociatedObject(d, &rbUIRevision, revision, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    gUIState[key] = d;
    return d;
}
// Keep a private proposal until the store coordinator accepts this exact revision.
// Hidden bypass edits pass this same operation to the stack writer.
static RBStoreEdit rbui_edit(NSString *key, NSDictionary *proposal) {
    NSMutableDictionary *current = key ? gUIState[key] : nil;
    NSArray *revision = objc_getAssociatedObject(current, &rbUIRevision);
    NSString *dir = key.stringByDeletingLastPathComponent;
    if (!proposal || ![revision isEqual:rbui_revision(key)] ||
        (![NSFileManager.defaultManager fileExistsAtPath:dir] &&
         ![NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:NO attributes:nil error:nil])) return nil;
    NSDictionary *ui = [proposal copy];
    return ^BOOL(NSMutableDictionary *file) {
        if (!file || current != gUIState[key] || ![revision isEqual:rbui_revision(key)]) return NO;
        if (ui.count) file[@"ui"] = ui; else [file removeObjectForKey:@"ui"];
        return YES;
    };
}
static BOOL rbui_save(NSString *key) {
    if (!key) return NO;
    RBStoreEdit edit = rbui_edit(key, gUIState[key]);
    NSMutableDictionary *file = edit ? rb_storeForUpdate(key, seqNameOf(rbm_root())) : nil;
    BOOL ok = file && edit(file) && rb_saveUpdate(key, file);
    [gUIState removeObjectForKey:key];
    if (!ok) rb_log(@"ui: could not confirm the current project settings, reloading");
    return ok;
}
// v487: reload accounting (probes rb_u_reloadStat / rb_u_reloadReset): our own reloads, every TLKTimelineView reloadData (FCP's too) and the time they take
static int gRlOurs, gRlAll; static double gRlMs, gRlOursMs; static void (*gRlOrig)(id, SEL);
static void rbui_rlHook(id self, SEL c) { double t0 = CACurrentMediaTime(); gRlOrig(self, c); gRlAll++; gRlMs += (CACurrentMediaTime() - t0) * 1000; }
static void rbui_rlInstall(void) { if (gRlOrig) return; Class q = objc_getClass("TLKTimelineView"); Method m = q ? class_getInstanceMethod(q, SEL_("reloadData")) : NULL; if (!m) return; gRlOrig = (void(*)(id,SEL))method_getImplementation(m); SpliceKit_setImplementation(q, m, (IMP)rbui_rlHook); }
static void rbui_reloadTimeline(void) { rbui_rlInstall(); NSView *tv = rbl2_tv(); if ([tv respondsToSelector:SEL_("reloadData")]) { double t0 = CACurrentMediaTime(); ((void(*)(id,SEL))objc_msgSend)(tv, SEL_("reloadData")); gRlOurs++; gRlOursMs += (CACurrentMediaTime() - t0) * 1000; } }
// are the role mixes shown in the open project (cached per generation / 0.5 s: the view filter asks per anchored-items request)
static BOOL rbui_mixesOn(void) {
    static __weak id cRoot; static long cGen = -1; static CFAbsoluteTime cAt; static BOOL cOn;
    id root = rbm_root(); if (!root) return NO; CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (cRoot == root && cGen == gRBGen && now - cAt < 0.5) return cOn;
    cOn = findBusClips(root).count > 0; cRoot = root; cGen = gRBGen; cAt = now; return cOn;
}
static BOOL rbui_hideClipsRaw(void) { id root = rbm_root(); NSString *k = root ? seqKeyOf(root) : nil; return k && [rbui_state(k)[@"hideClips"] boolValue]; }
static BOOL rbui_hideClips(void) { return rbui_hideClipsRaw() && rbui_mixesOn(); }
static int gUIHold;      // > 0: the view state changes, the caller draws it (view switch)
static BOOL gUIForceHC;      // v555: set by Show itself (the mixes-on cache can still say "off" right after the Show edit)
// 2026-11-22: storyline clips' own audio (FFAudioComponentSource, RoleBusMinimize.m rbmn_hideComp) is hidden by its HEIGHT, which FCP only asks for on a full layout: one reload that keeps the scroll anchor, after FCP's animated reload of the anchored items
static BOOL gUICompReload = NO;      /* the anchor-keeping reload made the storyline audio blink; the animated ride does it now. rb_u_compReload:YES brings the reload back */
static void rbui_compReloadSoon(void) { if (!gUICompReload) return; static int gen; int my = ++gen; dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ if (my != gen || !gEnabled) return; @try { rbui_reloadKeepingAnchor(nil); } @catch (id e) {} }); }
static NSString *gUILastSig; static int gUIDebounce; static double gUIDelay = 0.4; static NSSet *gUIHidden;      // items currently left out of the view (identity set)
static BOOL gUIRideOK = YES; static NSString *gUIRideFailKey; static double gUIRideFailAt; static int gUIMode = 3; static BOOL gUIAnimated = YES; static int gUIAnimN, gUIFullN;      // 0 reloadData, 1 queued animated reload, 2 reloadDataPreservingState
static BOOL gUINdMix = YES; static NSSet *rbui_computeHidden(id root);
static BOOL gUISeedHC = YES;
static void rbui_setHideClips(BOOL on) {
    id root = rbm_root(); NSString *k = root ? seqKeyOf(root) : nil; if (!k) return;
    if (on && !gUIForceHC && !rbui_mixesOn()) return;      // only while the role mixes are on
    NSMutableDictionary *s = rbui_state(k); if ([s[@"hideClips"] boolValue] == on) return;
    // 2026-12-06 speed: right after Show the filter had no earlier state, so Hide Clips made a full synchronous reloadData (~0.3 s on a 300-clip project).
    // The view at that moment is exactly "everything except what is hidden with the OLD Hide Clips state" (FCP's reload of the Show edit went through our
    // insert/anchored filters), so seed the filter with that state and let the change ride FCP's own animated reload. Switch: rb_u_seedHC:NO.
    if (gUISeedHC && gUIMode == 3 && gUIRideOK && (gUILastSig == nil || gUIHidden == nil)) { NSArray *mx = findBusClips(root);
        if (mx.count) { NSString *exp = [[[rbsm_expandedMains() allObjects] sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@","];
            gUIHidden = rbui_computeHidden(root); gUILastSig = [NSString stringWithFormat:@"%@|%@|%lu|%ld", seqKeyOf(root), exp, (unsigned long)mx.count, gUIVer]; rb_log(@"filter: Hide Clips seeded from the drawn view (%lu hidden), no full reload", (unsigned long)gUIHidden.count); } }
    if (on) s[@"hideClips"] = @YES; else [s removeObjectForKey:@"hideClips"]; gUIVer++; rbui_save(k); rb_log(@"ui: hideClips = %d", on); rbui_applyFilter(@"hideClips"); rbui_compReloadSoon();
}
static NSSet *rbui_hiddenSubSet(void) { id root = rbm_root(); if (rbsw_on()) return rbsw_hiddenSet(root); NSString *k = root ? seqKeyOf(root) : nil; return k ? [NSSet setWithArray:rbui_state(k)[@"hiddenSubs"] ?: @[]] : [NSSet set]; }
static NSArray *rbui_tileKeys(id root);
static BOOL rbui_subHidden(NSString *uid) { return uid && [rbui_hiddenSubSet() containsObject:uid]; }
static void rbui_toggleSub(NSString *uid) {
    id root = rbm_root(); NSString *k = root ? seqKeyOf(root) : nil; if (!k || !uid || [uid isEqual:kMasterUID]) return;      // v558: Master Mix is never hidden
    NSMutableDictionary *s = rbui_state(k); NSMutableArray *a = [s[@"hiddenSubs"] mutableCopy] ?: [NSMutableArray array];
    if ([a containsObject:uid]) [a removeObject:uid]; else [a addObject:uid];
    if (a.count) s[@"hiddenSubs"] = a; else [s removeObjectForKey:@"hiddenSubs"]; gUIVer++; rbui_save(k); rb_log(@"ui: subrole mix %@ hidden=%d", uid, [a containsObject:uid]); rbui_applyFilter(@"tile");
}
// v634 (Brian 2026-11-28): the tile follows FCP's role checkbox modifiers. Option-click = only this mix visible (every other role and
// subrole mix hidden; Master Mix always stays), Option-click it again = all back; Command-click = all hidden, again = all shown.
static NSArray *rbui_tileKeys(id root) { NSMutableArray *a = [NSMutableArray array]; for (NSDictionary *c in findBusClips(root)) { NSString *k = busKeyOfClip(c[@"clip"]); if (k && ![k isEqual:kMasterUID] && ![a containsObject:k]) [a addObject:k]; } return a; }
static void rbui_setHiddenSubs(NSString *k, NSArray *a, NSString *why) {
    NSMutableDictionary *s = rbui_state(k); if (a.count) s[@"hiddenSubs"] = [a mutableCopy]; else [s removeObjectForKey:@"hiddenSubs"];
    gUIVer++; rbui_save(k); rb_log(@"ui: %@ -> %lu mix(es) hidden", why, (unsigned long)a.count); rbui_applyFilter(@"tile");
}
static void rbui_isolateSub(NSString *uid) {
    id root = rbm_root(); NSString *k = root ? seqKeyOf(root) : nil; if (!k || !uid || [uid isEqual:kMasterUID]) return;
    NSArray *keys = rbui_tileKeys(root); NSSet *hidden = rbui_hiddenSubSet(); NSMutableArray *others = [keys mutableCopy]; [others removeObject:uid];
    BOOL isolated = ![hidden containsObject:uid] && others.count && [[NSSet setWithArray:others] isSubsetOfSet:hidden];
    if (isolated) rbui_setHiddenSubs(k, @[], @"option-click: all mixes back");
    else rbui_setHiddenSubs(k, others, [NSString stringWithFormat:@"option-click: only %@", uid]);
}
static void rbui_toggleAllSubs(void) {
    id root = rbm_root(); NSString *k = root ? seqKeyOf(root) : nil; if (!k) return;
    NSArray *keys = rbui_tileKeys(root); NSSet *hidden = rbui_hiddenSubSet(); BOOL anyVisible = NO; for (NSString *x in keys) if (![hidden containsObject:x]) anyVisible = YES;
    rbui_setHiddenSubs(k, anyVisible ? keys : @[], anyVisible ? @"command-click: all mixes hidden" : @"command-click: all mixes shown");
}
static NSString *rbui_pTile(id s, SEL c, NSString *uid, int mode) { return RBM_ON_MAIN(({ if (rbsw_on()) rbsw_tile(uid, mode); else if (mode == 1) rbui_isolateSub(uid); else if (mode == 2) rbui_toggleAllSubs(); else rbui_toggleSub(uid); [NSString stringWithFormat:@"hidden=%@", rbui_hiddenSubSet().allObjects]; })); }
// Hide Role Mixes / Role Bus Enabled OFF: the next time the mixes come back, the clips are shown again
static void rbui_resetOnHide(void) { id root = rbm_root(); NSString *k = root ? seqKeyOf(root) : nil; if (!k) return; NSMutableDictionary *s = rbui_state(k); if ([s[@"hideClips"] boolValue]) { [s removeObjectForKey:@"hideClips"]; gUIVer++; rbui_save(k); rb_log(@"ui: hideClips reset (mixes off)"); rbui_applyFilter(@"hideClips reset"); rbui_compReloadSoon(); } }      // v556: put the clips back into the view while the mixes still exist (after the Hide nothing re-adds them)

// v487: ONE reload per change. The filter signature = expanded roles (Dialogue lane arranged AND showsComponents) + mix count + UI state version; the timeline is reloaded only when it differs from
// what was last applied. FCP's own lane flag changes (a burst of setArrangedState:/setShowsComponents: calls) are coalesced: one check 0.25 s after the LAST call (FCP has relaid out by then), no timers per change.

// v499: full reloadData that keeps what the user is looking at: the topmost visible item that is not leaving the view is the anchor; after the reload the scroll offset is set so it sits at the same screen y
static NSHashTable *gUINeverDrawn; static BOOL gUINoFix;      // v533: items the view never got (dropped at their first insert)
static void rbui_reloadKeepingAnchor(NSSet *leaving) {
    NSView *tv = rbl2_tv(); NSScrollView *sv = tv.enclosingScrollView; if (!sv || !tv.layer) { rbui_reloadTimeline(); return; }
    NSClipView *cv = sv.contentView; double sy0 = cv.bounds.origin.y, vis = cv.bounds.size.height; id anchor = nil; double aScreen = 0, aTop = -1e9;
    NSMutableArray *ls = [NSMutableArray array]; rbst_collect(tv.layer, 0, ls);
    for (CALayer *l in ls) { id it = rbc_item(l); if (!it || [leaving containsObject:it] || l.hidden) continue; CGRect r = [tv.layer convertRect:l.bounds fromLayer:l]; double top = r.origin.y + r.size.height; if (top < sy0 || r.origin.y > sy0 + vis) continue; if (top > aTop) { aTop = top; anchor = it; aScreen = r.origin.y - sy0; } }
    rbui_reloadTimeline();
    if (!anchor) return;
    NSMutableArray *l2 = [NSMutableArray array]; rbst_collect(tv.layer, 0, l2);
    for (CALayer *l in l2) if (rbc_item(l) == anchor) { CGRect r = [tv.layer convertRect:l.bounds fromLayer:l]; double want = r.origin.y - aScreen; NSView *doc = sv.documentView; double lo = doc.frame.origin.y, hi = lo + MAX(0, doc.frame.size.height - vis);
        want = MAX(lo, MIN(hi, want)); if (isfinite(want) && fabs(want - cv.bounds.origin.y) > 0.5) { NSPoint p = cv.bounds.origin; p.y = want; [cv scrollToPoint:p]; [sv reflectScrolledClipView:cv]; } break; }
}
static NSString *rbui_pDelay(id s, SEL c, double d) { if (d > 0.05 && d < 5) gUIDelay = d; return [NSString stringWithFormat:@"delay=%.2f", gUIDelay]; }
static NSString *rbui_pAnim(id s, SEL c, int m) { gUIMode = m; gUIAnimated = m == 1; return [NSString stringWithFormat:@"mode=%d (animated reloads %d, full %d)", m, gUIAnimN, gUIFullN]; }
// the same predicate as the view filter (rbmn_anchored): which anchored items are left out of the view right now
static BOOL rbui_hiddenNow(id x, BOOL hideC, NSSet *hs) {
    if (isBusClip(x)) { if (!isSubMixClip(x)) { NSString *k = busKeyOfClip(x); return k && ![k isEqual:kMasterUID] && [hs containsObject:k]; }      /* v554: role mixes + Master Mix can be hidden by their Roles-row tile too */ NSString *k = busKeyOfClip(x), *mu = mainUUIDOfClip(x); return (k && [hs containsObject:k]) || (mu && !rbsm_expanded(mu)); }
    return hideC && rbui_audioOnly(x);
}
static NSSet *rbui_computeHidden(id root) {
    NSMutableSet *s = [NSMutableSet set]; BOOL hideC = rbui_hideClipsRaw(); NSSet *hs = rbui_hiddenSubSet();
    for (NSDictionary *d in rbg_allAnchored(root)) { id x = d[@"item"]; if (rbui_hiddenNow(x, hideC, hs)) [s addObject:x]; }
    return s;
}
// ONE change, FCP's own path: items that leave / enter the view are queued exactly like FCP's change log does (queueDeleted/InsertedObjectsForReload:ofType:TLKItemObjectType) and reloadPendingChangesWithAnimation:YES
// (what FCP itself calls from _storyPresentationChanged:) animates them together with the lane move; scroll position / anchor are kept by FCP. No reloadData unless there is no earlier state to diff.
static int gUILastHC = -1;
static BOOL rbui_applyFilter(NSString *why);
static void rbui_onEnabledChanged(BOOL on) {
    gUILastSig = nil; gUIHidden = nil; gUILastHC = -1; gUIRideFailKey = nil; gUIRideFailAt = 0;
    void (^refresh)(void) = ^{
        if (!on) {
            @try { rbui_reloadKeepingAnchor(nil); }
            @catch (id e) {
                @try { NSView *tv = rbl2_tv(); if ([tv respondsToSelector:SEL_("reloadData")]) ((void(*)(id,SEL))objc_msgSend)(tv, SEL_("reloadData")); } @catch (id e2) {}
            }
        } else {
            @try { if (!rbui_applyFilter(@"enable")) rbui_reloadKeepingAnchor(nil); } @catch (id e) {}
        }
    };
    if ([NSThread isMainThread]) refresh(); else dispatch_async(dispatch_get_main_queue(), refresh);
}
static BOOL rbui_applyFilter(NSString *why) {
    if (!gEnabled || gUIHold > 0 || gRBNBusy || gODTx || rb_idleHere()) return NO; id root = rbm_root(); if (!root) return NO;      // 2026-12-05: no filter reloads while Convert to Native Mix runs
    NSArray *mixes = findBusClips(root); if (!mixes.count) { gUILastSig = nil; gUIHidden = nil; return NO; }
    NSString *exp = [[[rbsm_expandedMains() allObjects] sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@","];
    NSString *sig = [NSString stringWithFormat:@"%@|%@|%lu|%ld", seqKeyOf(root), exp, (unsigned long)mixes.count, gUIVer];
    if ([sig isEqual:gUILastSig]) return NO;
    BOOL first = (gUILastSig == nil || gUIHidden == nil); NSSet *oldH = gUIHidden; NSString *oldSig = gUILastSig; gUILastSig = sig; NSSet *newH = rbui_computeHidden(root); gUIHidden = newH;
    NSString *seqKey = seqKeyOf(root);
    double nowt = CACurrentMediaTime();
    BOOL rideAllowed = gUIRideOK && (!gUIRideFailKey || ![gUIRideFailKey isEqual:seqKey] || (nowt - gUIRideFailAt) >= 30.0);
    if (gUIMode == 3 && !first && rideAllowed) {      // FCP's own animated reload does the work: trigger it the way FCP's lane changes do (_storyPresentationChanged: -> _reloadTimelineViewWithChangeLog:); rbui_hookLog queues our items into it
        double t0 = CACurrentMediaTime(); gUILastSig = oldSig; gUIHidden = oldH; BOOL ok = NO;
        @try { id tl = activeTimeline(); ((void(*)(id,SEL,id))objc_msgSend)(tl, SEL_("_storyPresentationChanged:"), [NSNotification notificationWithName:@"RoleBusFilterChanged" object:nil]); ok = [gUILastSig isEqual:sig]; } @catch (id e) { rb_log(@"filter: story trigger exception %@", e); }
        if (ok) { gUIRideFailKey = nil; gUIRideFailAt = 0; rb_log(@"filter: rode FCP's animated reload (%@) %.0f ms", why, (CACurrentMediaTime() - t0) * 1000); return YES; }
        rb_log(@"filter: ride did not take (%@), anchored full reload (temporary cooldown)", why); gUILastSig = sig; gUIHidden = newH; gUIRideFailKey = seqKey; gUIRideFailAt = nowt; }
    if (gUIMode == 3 && !first) { NSMutableSet *lv = [newH mutableCopy]; [lv minusSet:oldH]; double t0 = CACurrentMediaTime(); rbui_reloadKeepingAnchor(lv); gUIFullN++; rb_log(@"filter: reload keeping the scroll anchor (%@) %.0f ms: %@", why, (CACurrentMediaTime() - t0) * 1000, sig); return YES; }
    if (first || gUIMode == 0) { gUIFullN++; rbui_reloadTimeline(); gUIRideFailKey = nil; gUIRideFailAt = 0; rb_log(@"filter: full reload (%@, first=%d): %@", why, first, sig); return YES; }
    if (gUIMode == 2) { NSView *tv0 = rbl2_tv(); NSMutableSet *chg = [newH mutableCopy]; [chg unionSet:oldH]; if (!chg.count) { rb_log(@"filter: nothing enters or leaves the view (%@): no reload", why); return YES; }
        rbui_rlInstall(); double t0 = CACurrentMediaTime(); if ([tv0 respondsToSelector:SEL_("reloadDataPreservingState")]) { ((void(*)(id,SEL))objc_msgSend)(tv0, SEL_("reloadDataPreservingState")); gUIFullN++; } else rbui_reloadTimeline();
        rb_log(@"filter: reloadDataPreservingState (%@) %.0f ms: %@", why, (CACurrentMediaTime() - t0) * 1000, sig); return YES; }
    NSMutableSet *removed = [newH mutableCopy]; [removed minusSet:oldH]; NSMutableSet *added = [oldH mutableCopy]; [added minusSet:newH];
    if (!removed.count && !added.count) { rb_log(@"filter: nothing enters or leaves the view (%@): no reload", why); return YES; }
    NSView *tv = rbl2_tv(); double t0 = CACurrentMediaTime();
    @try { if (removed.count) ((void(*)(id,SEL,id,id))objc_msgSend)(tv, SEL_("queueDeletedObjectsForReload:ofType:"), removed, @"TLKItemObjectType");
           if (added.count) ((void(*)(id,SEL,id,id))objc_msgSend)(tv, SEL_("queueInsertedObjectsForReload:ofType:"), added, @"TLKItemObjectType");
           ((void(*)(id,SEL,BOOL))objc_msgSend)(tv, SEL_("reloadPendingChangesWithAnimation:"), YES); gUIAnimN++; }
    @catch (id e) { rb_log(@"filter: animated reload exception %@ -> full reload", e); gUIFullN++; rbui_reloadTimeline(); }
    rb_log(@"filter: animated reload (%@): -%lu +%lu %.0f ms: %@", why, (unsigned long)removed.count, (unsigned long)added.count, (CACurrentMediaTime() - t0) * 1000, sig); return YES;
}

// v500: ride FCP's own animated reload. FCP's lane / focus / expand actions end in -[FFAnchoredTimelineModule _reloadTimelineViewWithChangeLog:] -> reloadPendingChangesWithAnimation:YES (traced). Right before it runs, the
// items that our filter now leaves out of (or brings back into) the view are put into the same pending queue (queueDeleted/InsertedObjectsForReload:ofType:TLKItemObjectType), so they leave with FCP's animation.
// If FCP's reload never comes (the timer below), rbui_applyFilter's anchored full reload does it.
static void (*gUIOrigLog)(id, SEL, id); static int gUIRide;
static NSUInteger gUIMixN; static int gUIUpdRide; static BOOL gUINoAnim, gUIAnimShowOff = YES, gUIDeferOff = YES;      /* v528: the v527 hold is off (froze 2 s, did not merge) */
// v526: when the mixes appear/disappear (Show/Hide), FCP's reload animates the EXISTING clips from their old place while the new mix clips appear at once in their final place:
// the Dialogue clips slide down through the new mixes (Brian: "clips above their subrole mix, then they move below"). That one reload is done without animation, so all lands in the same frame.
static void (*gUIOrigPend)(id, SEL, BOOL);
static BOOL gUIDeferPend; static int gUIDeferGen;
// v527: the Show/Hide reload is HELD (its queued changes stay pending in the view) until FCP's next reload, which is the focus redraw right after; that one paints everything in one frame, without animation. Fallback 0.35 s.
static void gg_recSoon(void);      // RoleBusGraphGuard.m
// 2026-12-12: FCP paints a MINIMIZED clip with its scheme's itemUnfocusedBackgroundColor (-[PETimelineItemLayer _backgroundFillLayerColor:] <- appearance isAudioMinimized), but a full reload reuses the clip's
// layer with the fill it had at full height (dark), and nothing recolours it. After our full reload every minimized clip layer recomputes its fill with FCP's own method.
static BOOL gODPaint = YES, gODUseFull = YES, gODDiag = NO; static NSString *rbod_colStat(void);
static void rbod_layers(CALayer *l, int d, NSMutableArray *out) { if (d > 40) return; if ([l respondsToSelector:SEL_("_updateBackgroundFillLayerColor")]) [out addObject:l]; for (CALayer *x in [l.sublayers copy]) rbod_layers(x, d + 1, out); }      // unlike rbst_collect also the clips INSIDE a connected storyline
static void rbod_paintMin(id tv) {
    if (!gODPaint) return; int n = 0; double t0 = CACurrentMediaTime(); SEL up = SEL_("_updateBackgroundFillLayerColor");
    CALayer *rl = [(NSView *)tv layer]; if (!rl) return;
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    @try { NSMutableArray *ls = [NSMutableArray array]; rbod_layers(rl, 0, ls);
        for (CALayer *l in ls) { id ap = [l respondsToSelector:up] ? msg0(l, "appearance") : nil; if (!ap || ![ap respondsToSelector:SEL_("isAudioMinimized")] || !((BOOL(*)(id,SEL))objc_msgSend)(ap, SEL_("isAudioMinimized"))) continue; ((void(*)(id,SEL))objc_msgSend)(l, up);      // stores the override colour; the visible fill only takes it at its next appearance update, so it is set here too
            id sch = msg0(l, "colorScheme"); NSColor *col = sch ? ((id(*)(id,SEL,id))objc_msgSend)(l, SEL_("_backgroundFillLayerColor:"), sch) : nil; CALayer *fl = msg0(msg0(l, "itemBackgroundLayer"), "backgroundFillLayer");
            if ([col isKindOfClass:[NSColor class]] && [fl isKindOfClass:[CALayer class]] && fl.backgroundColor) { fl.backgroundColor = col.CGColor; n++; } } }
    @catch (id e) { rb_log(@"one redraw: recolour exception %@", e); }
    [CATransaction commit];
    rb_log(@"one redraw: %d minimized clip layer(s) recoloured, %.0f ms", n, (CACurrentMediaTime() - t0) * 1000); if (gODDiag) rb_log(@"one redraw diag: %@", rbod_colStat());
}
static NSString *rbod_colStat(void) {      // probe: how many minimized clip layers have FCP's minimized fill, how many another one
    NSView *tv = rbl2_tv(); NSMutableArray *ls = [NSMutableArray array]; if (tv.layer) rbod_layers(tv.layer, 0, ls); int mn = 0, ok = 0, foc = 0; NSMutableString *ex = [NSMutableString string];
    for (CALayer *l in ls) { id ap = msg0(l, "appearance"); if (![ap respondsToSelector:SEL_("isAudioMinimized")] || !((BOOL(*)(id,SEL))objc_msgSend)(ap, SEL_("isAudioMinimized"))) continue; mn++;
        BOOL f = ((BOOL(*)(id,SEL))objc_msgSend)(l, SEL_("focused")); if (f) foc++; id sch = msg0(l, "colorScheme"); NSColor *want = msg0(sch, "itemUnfocusedBackgroundColor"); CALayer *fl = msg0(msg0(l, "itemBackgroundLayer"), "backgroundFillLayer");
        NSColor *have = fl.backgroundColor ? [NSColor colorWithCGColor:fl.backgroundColor] : nil; NSColor *a = [have colorUsingColorSpace:NSColorSpace.sRGBColorSpace], *b = [want colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
        BOOL same = a && b && fabs(a.greenComponent - b.greenComponent) < 0.02 && fabs(a.redComponent - b.redComponent) < 0.02; if (same) ok++; else if (ex.length < 500) [ex appendFormat:@"\n  %@ focused=%d fill=%@ want=%@ now=%@", str(msg0(rbc_item(l), "displayName")), f, rbc_rgb(have), rbc_rgb(want), rbc_rgb(((id(*)(id,SEL,id))objc_msgSend)(l, SEL_("_backgroundFillLayerColor:"), sch))]; }
    return [NSString stringWithFormat:@"layers %lu minimized %d right %d focused %d%@", (unsigned long)ls.count, mn, ok, foc, ex]; }
static NSString *rbod_pPaint(id s, SEL c, BOOL on) { gODPaint = on; return on ? @"recolour on" : @"recolour off"; }
static NSString *rbod_pPaintNow(id s, SEL c, BOOL paint) { return rbmn_main(^NSString *{ NSString *b = rbod_colStat(); if (!paint) return b; rbod_paintMin(rbl2_tv()); return [NSString stringWithFormat:@"before: %@\nafter: %@", b, rbod_colStat()]; }); }
static NSString *rbod_pFull(id s, SEL c, BOOL on) { gODUseFull = on; return on ? @"full reload" : @"FCP's queued reload"; }
static void rbui_hookPend(id self, SEL c, BOOL anim) {
    if (gRBNBusy) { gUIOrigPend(self, c, anim); return; }      // 2026-12-05: Convert to Native Mix: FCP's own reload, untouched
    if (gODFull) { gODFull = NO; @try { id pl = msg0(self, "pendingChangesForReload"); if ([pl respondsToSelector:SEL_("removeAllChanges")]) ((void(*)(id,SEL))objc_msgSend)(pl, SEL_("removeAllChanges")); } @catch (id e) {}      // 2026-12-12 one redraw: the full reload covers everything that was queued
        gUILastSig = nil; double t0 = CACurrentMediaTime(); if (!rbui_applyFilter(@"one redraw")) rbui_reloadTimeline(); rb_log(@"one redraw: full reload %.0f ms", (CACurrentMediaTime() - t0) * 1000); rbod_paintMin(self); gg_recSoon(); return; }
    if (gUINoAnim && !gUIDeferOff) { gUIDeferPend = YES; int g = ++gUIDeferGen; __weak id tv = self; rb_log(@"filter: Show/Hide reload held for the focus redraw");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ if (gUIDeferPend && g == gUIDeferGen && tv) { gUIDeferPend = NO; rb_log(@"filter: held reload done by fallback"); gUIOrigPend(tv, SEL_("reloadPendingChangesWithAnimation:"), NO); } });
        return; }
    if (gUIDeferPend) { gUIDeferPend = NO; anim = NO; rb_log(@"filter: held Show/Hide changes painted with the focus redraw"); }
    else if (gUINoAnim && anim) anim = NO;
    gUIOrigPend(self, c, anim); gg_recSoon(); }
static void rbui_installPend(void) { static BOOL done; if (done) return; Class q = objc_getClass("TLKTimelineView"); Method m = q ? class_getInstanceMethod(q, SEL_("reloadPendingChangesWithAnimation:")) : NULL; if (!m) return; done = YES; gUIOrigPend = (void(*)(id,SEL,BOOL))method_getImplementation(m); SpliceKit_setImplementation(q, m, (IMP)rbui_hookPend); }
// v530: on Show the new mix clips fade in over the same ~0.3 s as FCP's slide of the existing clips, so the clips do not visibly pass through solid mixes (Brian's idea, 2026-11-21). Switch: rb_u_fade:
static BOOL gUIFadeMixes = NO, gUIFadeSubOnly = YES;      /* Brian 2026-11-21: no fade wins; rb_u_fade:YES brings it back */ static double gUIFadeDur = 0.3;
static BOOL rbui_fadeMixLayers(void) {
    NSView *tv = rbl2_tv(); if (!tv.layer) return NO; NSMutableArray *ls = [NSMutableArray array]; rbst_collect(tv.layer, 0, ls); int n = 0;
    for (CALayer *l in ls) { id it = rbc_item(l); if (!it || !isBusClip(it)) continue; if (gUIFadeSubOnly && !isSubMixClip(it)) continue;      // v531: sub mixes only (default); rb_u_fadeAll: brings back all mixes
        CABasicAnimation *a = [CABasicAnimation animationWithKeyPath:@"opacity"]; a.fromValue = @0.0; a.toValue = @1.0; a.duration = gUIFadeDur; a.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseIn];
        a.fillMode = kCAFillModeBackwards; a.beginTime = 0; [l addAnimation:a forKey:@"rbFadeIn"]; n++; }
    rb_log(@"filter: faded in %d mix layer(s)", n); return n > 0;
}
static NSString *rbui_pSpeed(id s, SEL c, int which, BOOL on) {      // 2026-12-06 speed switches: 0 prerole, 1 seed Hide Clips, 2 skip stale re-add check; which<0 = report
    if (which == 0) gPreRoleOff = !on; else if (which == 1) gUISeedHC = on; else if (which == 2) gUINdMix = on;
    return [NSString stringWithFormat:@"prerole=%d (hits %d, miss %d) seedHC=%d ndMix=%d fullReloads=%d", !gPreRoleOff, gPreRoleHits, gPreRoleMiss, gUISeedHC, gUINdMix, gUIFullN]; }
static NSString *rbui_pFade(id s, SEL c, BOOL on) { gUIFadeMixes = on; return on ? @"fade on" : @"fade off"; }
static NSString *rbui_pFadeAll(id s, SEL c, BOOL all) { gUIFadeSubOnly = !all; return all ? @"fade all mixes" : @"fade sub mixes only"; }
static void rbui_hcSeen(void) { gUILastHC = rbmn_hideCompsOn() ? 1 : 0; }      // the Hide Clips state the view was last drawn with
static void rbui_hookLog(id self, SEL c, id log) {
    // 2026-12-05 crash fix: while Convert to Native Mix rebuilds a copy (mix clips removed, everything moved into compounds),
    // add nothing of ours to Final Cut's redraw: it draws its own change log only.
    if (gRBNBusy) { gUIOrigLog(self, c, log); return; }
    BOOL noAnim = NO, fadeNow = NO;
    // v516: Show/Hide (mix count changes): FCP's change log only carries the mix clips, so the role's existing clips keep their old height (full) until the Master focus is re-applied 0.7 s later, then shrink: a visible second jump.
    // Queue every non-mix anchored item as UPDATED in this same animated reload, so they take their focus (minimized) appearance together with the mixes.
    @try { if (gEnabled) { id root = rbm_root(); NSArray *mx = root ? findBusClips(root) : nil; NSUInteger n = mx.count;
        static NSString *mixKey; NSString *mk = root ? seqKeyOf(root) : nil; BOOL sameMixProj = mk && [mk isEqual:mixKey]; mixKey = mk; if (n != gUIMixN) gRBGen++;      /* 2026-11-29: Hook C (row placement) cached "which mixes exist" for 0.3 s, so the Hide redraw still made room for the mixes (empty rows left behind) */      // 2026-11-22 crash fix: never queue another project's items while the view still shows the old one
        if (n != gUIMixN && !sameMixProj) { gUIMixN = n; }
        else if (n != gUIMixN) { NSMutableSet *upd = [NSMutableSet set]; for (NSDictionary *d in rbg_allAnchored(root)) { id x = d[@"item"]; if (!isBusClip(x)) [upd addObject:x]; }
            if (upd.count) { ((void(*)(id,SEL,id,id))objc_msgSend)(rbl2_tv(), SEL_("queueUpdatedObjectsForReload:ofType:"), upd, @"TLKItemObjectType"); gUIUpdRide++; rb_log(@"filter: mix count %lu -> %lu, %lu clip(s) refreshed in FCP's reload", (unsigned long)gUIMixN, (unsigned long)n, (unsigned long)upd.count); }
            noAnim = gUIAnimShowOff ? NO : YES; if (gUIMixN == 0 && n > 0) fadeNow = YES; gUIMixN = n; } } } @catch (id e) { rb_log(@"filter: update ride exception %@", e); }
    @try { if (gEnabled && gUIMode == 3) { id root = rbm_root(); NSArray *mixes = root ? findBusClips(root) : nil;
        if (mixes.count && gUIHidden) { NSString *exp = [[[rbsm_expandedMains() allObjects] sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@","];
            NSString *sig = [NSString stringWithFormat:@"%@|%@|%lu|%ld", seqKeyOf(root), exp, (unsigned long)mixes.count, gUIVer];
            NSString *ck = seqKeyOf(root); BOOL sameProj = ck && gUILastSig && [gUILastSig hasPrefix:[ck stringByAppendingString:@"|"]];
            if (![sig isEqual:gUILastSig] && !sameProj) { gUILastSig = sig; gUIHidden = rbui_computeHidden(root); rbui_hcSeen(); rb_log(@"filter: project changed, FCP's own reload draws it (nothing queued)"); }      // 2026-11-22 crash fix (TLKReloadLayoutGraphOperation insertItemComponent): items of the NEW project were queued into the old view
            else if (![sig isEqual:gUILastSig]) { NSSet *oldH = gUIHidden, *newH = rbui_computeHidden(root); NSMutableSet *rem = [newH mutableCopy]; [rem minusSet:oldH]; NSMutableSet *add = [oldH mutableCopy]; [add minusSet:newH];
                // 2026-11-23: the old hidden set can hold objects that left the project since (Hide Role Mixes removes the mix clips, Show makes NEW ones). They were
                // "re-added" here, never drawn (not in the model), and the self-check below then forced a second full reload = Brian's blink on Show / Option-click.
                { NSMutableSet *alive = [NSMutableSet set]; for (NSDictionary *d in rbg_allAnchored(root)) [alive addObject:d[@"item"]]; NSUInteger n0 = add.count; [add intersectSet:alive]; if (add.count != n0) rb_log(@"filter: %lu stale item(s) (no longer in the project) not re-added", (unsigned long)(n0 - add.count)); }
                NSView *tv = rbl2_tv(); if (rem.count) ((void(*)(id,SEL,id,id))objc_msgSend)(tv, SEL_("queueDeletedObjectsForReload:ofType:"), rem, @"TLKItemObjectType"); if (add.count) { ((void(*)(id,SEL,id,id))objc_msgSend)(tv, SEL_("queueInsertedObjectsForReload:ofType:"), add, @"TLKItemObjectType");
                    // v532: an item the view never had (dropped at Show by the v510 insert filter) is not drawn by an insert alone; its parent (the clip it is connected to) is queued as UPDATED too, so the view re-reads that parent's connected items
                    NSMutableSet *par = [NSMutableSet set]; for (NSDictionary *d in rbg_allAnchored(root)) if ([add containsObject:d[@"item"]] && d[@"parent"]) [par addObject:d[@"parent"]];
                    if (par.count) ((void(*)(id,SEL,id,id))objc_msgSend)(tv, SEL_("queueUpdatedObjectsForReload:ofType:"), par, @"TLKItemObjectType");
                    // v533: an insert does not draw an item the view never had: follow FCP's reload with our scroll-keeping reload (only in that case)
                    // v534: self-check instead of bookkeeping: right after FCP's reload, any added item without a drawn layer -> one scroll-keeping reload
                    // 2026-11-23: checked 0.6 s later, not on the next main-queue turn: FCP's animated reload makes the layers of items it never had a moment later (measured:
                    // drawn within 0.35 s), so the early check reported them missing and forced a second full reload (the blink on Option-click). Items that left the
                    // project or are hidden again by then are not counted.
                    // 2026-12-06: Hide resets Hide Clips (items re-added here), then removes the mixes and restores the lane layout: FCP's own reloads of those
                    // redraw everything, so a check that runs after the mix count changed only measured a stale layout and forced a second full reload
                    // after every Hide. Skip it when the mixes changed in between (switch rb_u_ndMix:NO).
                    NSSet *want = [add copy]; NSUInteger mixAt = findBusClips(root).count; dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ @try { NSView *tv2 = rbl2_tv();
                        id root2 = rbm_root(); if (gUINdMix && findBusClips(root2).count != mixAt) { rb_log(@"filter: re-add check skipped (mix clips %lu -> %lu since, FCP redrew)", (unsigned long)mixAt, (unsigned long)findBusClips(root2).count); return; } NSMutableSet *alive2 = [NSMutableSet set]; for (NSDictionary *d in rbg_allAnchored(root2)) [alive2 addObject:d[@"item"]]; BOOL hc2 = rbui_hideClipsRaw(); NSSet *hs2 = rbui_hiddenSubSet(); NSMutableArray *ls = [NSMutableArray array]; if (tv2.layer) rbst_collect(tv2.layer, 0, ls);
                        NSMutableSet *drawn = [NSMutableSet set]; for (CALayer *l in ls) { id it = rbc_item(l); if (it) [drawn addObject:it]; }
                        // 2026-11-23: FCP only makes layers for items in view, so an item laid out OFF screen (a long test project: Dialogue clips below the visible area) has no layer
                        // either; counting those forced a second full reload on every Show Clips (Brian: "a blink, like something drawing twice"). An item that
                        // has a real frame outside the visible rect counts as drawn; only an item with no layer AND no frame (never laid out) triggers the reload.
                        NSRect vis = tv2.visibleRect; NSUInteger miss = 0, off = 0;
                        for (id x in want) { if ([drawn containsObject:x] || ![alive2 containsObject:x] || rbui_hiddenNow(x, hc2, hs2)) continue; NSRect f = NSZeroRect;
                            @try { if ([tv2 respondsToSelector:SEL_("nonWrappingFrameForItem:")]) f = ((NSRect(*)(id,SEL,id))objc_msgSend)(tv2, SEL_("nonWrappingFrameForItem:"), x); } @catch (id e) {}
                            BOOL laid = isfinite(f.origin.x) && isfinite(f.origin.y) && isfinite(f.size.width) && f.size.width > 0.5 && f.size.height > 0.5;
                            if (laid && !NSIntersectsRect(f, vis)) { off++; continue; } miss++; }
                        if (off) rb_log(@"filter: %lu re-added item(s) laid out off screen (no layer yet, no reload needed)", (unsigned long)off);
                        if (miss && !gUINoFix) { rbui_reloadKeepingAnchor([NSSet set]); rb_log(@"filter: %lu re-added item(s) not drawn -> reload keeping the scroll anchor", (unsigned long)miss); } } @catch (id e) {} }); }
                // 2026-11-22: Hide Clips also hides the storyline clips' own audio (RoleBusMinimize.m rbmn_hideComp / itemComponentsForItem). Those owners are queued as UPDATED in this
                // same animated reload, so their audio leaves / comes back with FCP's animation like the connected clips (no separate instant reload: Brian saw it blink)
                { int hcNow = rbmn_hideCompsOn() ? 1 : 0; if (hcNow != gUILastHC) { NSMutableSet *own = [NSMutableSet set]; for (id x in [msg0(root, "containedItems") copy]) if (!isBusClip(x)) [own addObject:x];
                    if (own.count) { ((void(*)(id,SEL,id,id))objc_msgSend)(tv, SEL_("queueUpdatedObjectsForReload:ofType:"), own, @"TLKItemObjectType"); rb_log(@"filter: %lu storyline clip(s) refreshed for Hide Clips", (unsigned long)own.count); } gUILastHC = hcNow; } }
                gUILastSig = sig; gUIHidden = newH; gUIRide++; rb_log(@"filter: rode FCP's own reload: -%lu +%lu (%@)", (unsigned long)rem.count, (unsigned long)add.count, sig); } } } } @catch (id e) { rb_log(@"filter: ride exception %@", e); }
    BOOL wasNA = gUINoAnim; if (noAnim) gUINoAnim = YES; @try { gUIOrigLog(self, c, log); } @finally { gUINoAnim = wasNA; }
    if (fadeNow && gUIFadeMixes) { @try { if (!rbui_fadeMixLayers()) dispatch_async(dispatch_get_main_queue(), ^{ @try { rbui_fadeMixLayers(); } @catch (id e) {} }); } @catch (id e) {} }
}
// v510: FCP's change log inserts items it just created (Show restores the Dialogue sub mixes inside the same edit) straight into the view queue, never asking
// timelineView:anchoredItemsForItem:. Our ride queued a delete for them in the same reload, the insert won, and the "hidden" sub mixes stayed on screen.
// So hidden items are taken out of every item insert at the source (our own inserts are items that are no longer hidden, they pass).
static void (*gUIOrigIns)(id, SEL, id, id); static int gUIInsDropped;      // v533: items the view never got (dropped at their first insert)
static void rbui_hookIns(id self, SEL c, id objs, id type) {
    @try { if (gEnabled && !gRBNBusy && objs && [type isEqual:@"TLKItemObjectType"] && ([objs isKindOfClass:[NSSet class]] || [objs isKindOfClass:[NSArray class]]) && [(id)objs count]) {
        BOOL hideC = rbui_hideClipsRaw() && rbui_mixesOn(); NSSet *hs = rbui_hiddenSubSet(); id out = nil;      // v513: no mixesOn gate for sub mixes (its 0.5 s cache still says "off" inside the Show edit)
        for (id x in objs) if (rbui_hiddenNow(x, hideC, hs)) { if (!out) out = [objs isKindOfClass:[NSSet class]] ? [NSMutableSet setWithSet:objs] : [NSMutableArray arrayWithArray:objs]; [out removeObject:x]; gUIInsDropped++; if (!gUINeverDrawn) gUINeverDrawn = [NSHashTable weakObjectsHashTable]; [gUINeverDrawn addObject:x]; }
        if (out) { rb_log(@"filter: dropped %lu hidden item(s) from FCP's insert queue", (unsigned long)([(id)objs count] - [out count])); if (![out count]) return; objs = out; } } } @catch (id e) {}
    gUIOrigIns(self, c, objs, type);
}
static void rbui_installIns(void) { static BOOL done; if (done) return; Class q = objc_getClass("TLKTimelineView"); Method m = q ? class_getInstanceMethod(q, SEL_("queueInsertedObjectsForReload:ofType:")) : NULL; if (!m) { rb_log(@"filter: insert hook NOT installed (no method)"); return; }
    done = YES; gUIOrigIns = (void(*)(id,SEL,id,id))method_getImplementation(m); SpliceKit_setImplementation(q, m, (IMP)rbui_hookIns); rb_log(@"filter: insert-queue hook installed"); }
static void rbui_installLog(void) { rbui_installIns(); rbui_installPend(); static BOOL done; if (done) return; Class q = objc_getClass("FFAnchoredTimelineModule"); Method m = q ? class_getInstanceMethod(q, SEL_("_reloadTimelineViewWithChangeLog:")) : NULL; if (!m) return; done = YES; gUIOrigLog = (void(*)(id,SEL,id))method_getImplementation(m); SpliceKit_setImplementation(q, m, (IMP)rbui_hookLog); rb_log(@"filter: change-log hook installed"); }
static NSString *rbui_pStory(id s, SEL c) { return RBM_ON_MAIN(({ NSString *r = @"ok"; @try { ((void(*)(id,SEL,id))objc_msgSend)(activeTimeline(), SEL_("_storyPresentationChanged:"), [NSNotification notificationWithName:@"RBFake" object:nil]); } @catch (id e) { r = [NSString stringWithFormat:@"EXC %@", e]; } r; })); }
static void (*gUIOrigArr)(id, SEL, BOOL, id), (*gUIOrigShc)(id, SEL, BOOL, id);
static void rbui_laneBurst(void) { gSMExpandedAt = 0; int g = ++gUIDebounce; dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(gUIDelay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ if (g == gUIDebounce) { gSMExpandedAt = 0; rbui_applyFilter(@"lane change"); } }); }
static void rbui_hookArr(id self, SEL c, BOOL v, id lane) { gUIOrigArr(self, c, v, lane); if (gEnabled) rbui_laneBurst(); }
static void rbui_hookShc(id self, SEL c, BOOL v, id lane) { gUIOrigShc(self, c, v, lane); if (gEnabled) rbui_laneBurst(); }
static void rbui_installLaneHooks(void) { static BOOL done; if (done) return; Class q = objc_getClass("FFOrganizedLaneManager"); if (!q) return;
    Method a = class_getInstanceMethod(q, SEL_("setArrangedState:forOrganizedLane:")), b = class_getInstanceMethod(q, SEL_("setShowsComponents:forOrganizedLane:")); if (!a || !b) return; done = YES;
    gUIOrigArr = (void(*)(id,SEL,BOOL,id))method_getImplementation(a); SpliceKit_setImplementation(q, a, (IMP)rbui_hookArr); gUIOrigShc = (void(*)(id,SEL,BOOL,id))method_getImplementation(b); SpliceKit_setImplementation(q, b, (IMP)rbui_hookShc); rb_log(@"filter: lane-state hooks installed"); }
// an anchored item that is audio only: it has roles and every one of them is an audio role
static BOOL rbui_audioOnly(id x) {
    @try { NSUInteger n = 0; for (id rr in [msg0(x, "roles") copy]) { n++; if (!isAudioRole(rr)) return NO; } return n > 0; } @catch (id e) { return NO; }
}
// v554: does the open project have a mix clip for this bus key (role main uuid, subrole uid or kMasterUID)? cached 0.5 s
static BOOL rbui_hasMixClip(NSString *key) {
    static NSSet *cS; static long cGen = -1; static CFAbsoluteTime cAt; static __weak id cRoot; id root = rbm_root(); CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (!(cS && cRoot == root && cGen == gRBGen && now - cAt < 0.5)) { NSMutableSet *s = [NSMutableSet set]; @try { if (root) for (NSDictionary *cd in findBusClips(root)) { NSString *k = busKeyOfClip(cd[@"clip"]); if (k) [s addObject:k]; } } @catch (id e) {} cS = s; cRoot = root; cGen = gRBGen; cAt = now; }
    return key && [cS containsObject:key];
}
// v554 menu settings (NSUserDefaults, default YES = the behaviour before v554)
static BOOL rbExtrasOn(void) { id v = [[NSUserDefaults standardUserDefaults] objectForKey:@"RBExtras"]; return v ? [v boolValue] : YES; }      /* 2026-11-22 (later): turned back ON by default; defaults write RBExtras NO parks them again */      /* 2026-11-22: Option-click Show + the two menu settings parked; defaults write RBExtras YES brings them back */
static BOOL rbui_showClipsOnShow(void) { if (!rbExtrasOn()) return YES; id v = [[NSUserDefaults standardUserDefaults] objectForKey:@"RBShowClipsOnShow"]; return v ? [v boolValue] : YES; }
// v554: set the tile state of the role mixes + Master Mix before a Show. subsOnly = option-click: role mixes hidden (Master Mix stays), every subrole mix shown; otherwise role mixes and Master shown, subrole tiles untouched.
static void rbui_prepareShow(BOOL subsOnly) {
    id root = rbm_root(); NSString *k = root ? seqKeyOf(root) : nil; if (!k) return; if (rbsw_on()) { rbsw_prepareShow(root); return; }
    NSMutableDictionary *s = rbui_state(k); NSMutableArray *a = [s[@"hiddenSubs"] mutableCopy] ?: [NSMutableArray array]; NSArray *before = [a copy];
    NSMutableSet *mainKeys = [NSMutableSet setWithObject:kMasterUID]; @try { for (NSDictionary *r in rbm_roleList(root)) if (r[@"uuid"]) [mainKeys addObject:r[@"uuid"]]; } @catch (id e) {}
    NSDictionary *subs = subRoleMap(root);
    if (subsOnly) { [mainKeys removeObject:kMasterUID]; [a removeObject:kMasterUID];      // Brian 2026-11-21: Master Mix always shows
        for (NSString *u in [a copy]) if (subs[u]) [a removeObject:u]; for (NSString *u in mainKeys) if (![a containsObject:u]) [a addObject:u]; }
    else for (NSString *u in [a copy]) if (!subs[u]) [a removeObject:u];      // only subrole uids stay hidden (as before v554)
    if (subsOnly) [s removeObjectForKey:@"hideClips"];
    BOOL modeNew = !s[@"subsView"] || [s[@"subsView"] boolValue] != subsOnly; s[@"subsView"] = @(subsOnly);      // 2026-11-30: the view is remembered on its own, so hiding one role mix by its tile no longer counts as the subrole view
    if ([a isEqualToArray:before] && !subsOnly) { if (modeNew) rbui_save(k); return; }
    if (a.count) s[@"hiddenSubs"] = a; else [s removeObjectForKey:@"hiddenSubs"]; gUIVer++; rbui_save(k); rb_log(@"ui: prepare show subsOnly=%d hidden=%@", subsOnly, a);
}
// "fx" tag on the Roles panel: this mix has an effect or a volume/pan change (non-0 dB level, any level keyframes, pan off centre or pan keys). uid = main uuid, subrole uid or kMasterUID.
static BOOL rbui_fxMarked(NSString *uid) {
    if (!uid || !rbui_mixesOn()) return NO;
    @try { RBBus *b = [RBBus busForUID:uid]; if (!b.exists) return NO;
        if (b.effects.count) return YES; if (b.hasKeyframes) return YES;
        if (fabs([b levelDBAtSeconds:rbx_now()]) > 0.05) return YES;
        NSString *key = [uid isEqual:kMasterUID] ? kMasterUID : uid;
        if (fabs([RBBusModel panForRole:key]) > 0.5 || [RBBusModel hasPanKeysForRole:key]) return YES;
    } @catch (id e) {}
    return NO;
}
// sub mix uids (clips that exist), cached: drives the darker shade of the subrole's clips
// ---- probes ----
static NSString *rbui_pCompReload(id s0, SEL c0, BOOL on) { gUICompReload = on; return on ? @"comp reload on" : @"comp reload off"; }
static NSString *rbui_pStatus(id s, SEL c) { return RBM_ON_MAIN(({ id root = rbm_root(); NSString *k = root ? seqKeyOf(root) : nil; [NSString stringWithFormat:@"mixesOn=%d hideClips=%d hiddenSubs=%@ state=%@", rbui_mixesOn(), rbui_hideClipsRaw(), rbui_hiddenSubSet().allObjects, k ? rbui_state(k) : @{}]; })); }
static NSString *rbui_pHide(id s, SEL c, NSString *pid, BOOL on) { return RBM_ON_MAIN(([str(msg0(activeSequence(), "mediaIdentifier")) isEqual:pid] ? ({ rbui_setHideClips(on); [NSString stringWithFormat:@"hideClips=%d", rbui_hideClipsRaw()]; }) : @"REFUSED: wrong project")); }
static NSString *rbui_pSub(id s, SEL c, NSString *pid, NSString *uid) { return RBM_ON_MAIN(([str(msg0(activeSequence(), "mediaIdentifier")) isEqual:pid] ? ({ rbui_toggleSub(uid); [NSString stringWithFormat:@"hidden=%d", rbui_subHidden(uid)]; }) : @"REFUSED: wrong project")); }
static NSString *rbui_pFilterStat(id s, SEL c); static NSString *rbui_pDbg(id s, SEL c, BOOL on);
static NSString *rbui_pRlStat(id s, SEL c) { return [NSString stringWithFormat:@"ours=%d (%.0f ms) allReloadData=%d (%.0f ms)", gRlOurs, gRlOursMs, gRlAll, gRlMs]; }
static NSString *rbui_pRlReset(id s, SEL c) { rbui_rlInstall(); gRlOurs = gRlAll = 0; gRlMs = gRlOursMs = 0; return @"reset"; }

// v495 probe: vertical scroll offset of the timeline's clip view + y of reference items (tv coordinates), used to prove "nothing jumps" numerically
static NSString *rbui_pScroll(id s, SEL c) { return RBM_ON_MAIN(({ NSView *tv = rbl2_tv(); NSScrollView *sv = tv.enclosingScrollView; NSMutableString *o = [NSMutableString string];
    if (!sv) [o appendString:@"no scroll view"]; else { NSClipView *cv = sv.contentView; [o appendFormat:@"scrollY=%.1f docH=%.1f visH=%.1f", cv.bounds.origin.y, ((NSView *)sv.documentView).frame.size.height, cv.bounds.size.height]; }
    NSMutableArray *ls = [NSMutableArray array]; if (tv.layer) rbst_collect(tv.layer, 0, ls); NSMutableDictionary *seen = [NSMutableDictionary dictionary];
    for (CALayer *l in ls) { id it = rbc_item(l); NSString *n = str(msg0(it, "displayName")); if (!n || seen[n]) continue; seen[n] = @1; CGRect r = [tv.layer convertRect:l.bounds fromLayer:l]; NSString *an = l.animationKeys.count ? [l.animationKeys componentsJoinedByString:@"+"] : @""; [o appendFormat:@" | %@ y=%.0f h=%.0f%@", n, r.origin.y, r.size.height, an.length ? [@" anim=" stringByAppendingString:an] : @""]; }
    o; })); }

// v514 probe: rb_u_sample:<secs> logs, every display frame, the ON-SCREEN (presentation) y of every Dialogue layer (mixes + clips) to /tmp/rbs.log
static void rbui_sampleOnce(double t0) { NSView *tv = rbl2_tv(); if (!tv.layer) return; NSMutableArray *ls = [NSMutableArray array]; rbst_collect(tv.layer, 0, ls);
    NSMutableString *o = [NSMutableString stringWithFormat:@"%6.3f", CACurrentMediaTime() - t0];
    for (CALayer *l in ls) { id it = rbc_item(l); NSString *n = str(msg0(it, "displayName")); if (!n || !([n containsString:@"Dialogue"] || [n containsString:@"Voice"] || [n containsString:@"Interview"])) continue;
        CALayer *pl = l.presentationLayer ?: l; CGRect r = [tv.layer convertRect:pl.bounds fromLayer:pl]; CGRect m = [tv.layer convertRect:l.bounds fromLayer:l];
        [o appendFormat:@" | %@@%.0f y=%.0f(model %.0f) h=%.0f op=%.2f", n, m.origin.x, r.origin.y, m.origin.y, r.size.height, pl.opacity]; }
    [o appendString:@"\n"]; NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:@"/tmp/rbs.log"]; if (!fh) { [[NSFileManager defaultManager] createFileAtPath:@"/tmp/rbs.log" contents:nil attributes:nil]; fh = [NSFileHandle fileHandleForWritingAtPath:@"/tmp/rbs.log"]; } [fh seekToEndOfFile]; [fh writeData:[o dataUsingEncoding:NSUTF8StringEncoding]]; [fh closeFile]; }
static NSString *rbui_pSample(id s, SEL c, double secs) { dispatch_async(dispatch_get_main_queue(), ^{ double t0 = CACurrentMediaTime(); __block NSTimer *tm = [NSTimer timerWithTimeInterval:1.0/60 repeats:YES block:^(NSTimer *t) { @try { rbui_sampleOnce(t0); } @catch (id e) {} if (CACurrentMediaTime() - t0 > secs) [t invalidate]; }];
    [[NSRunLoop mainRunLoop] addTimer:tm forMode:NSRunLoopCommonModes]; }); return @"sampling"; }
// v495 test helper (the screen lock keeps FCP inactive, so its own button actions do nothing): the same lane-manager calls FCP's expand/collapse makes (traced in WORK-NOTES "LANE TRACE"): role lane + kids arranged, then showsComponents.
static NSString *rbui_pSplit(id s, SEL c, NSString *mainUID, BOOL on) { return RBM_ON_MAIN(({ id mgr = rbl2_laneMgr(), f = rbo_audioFolder(); NSString *r = @"no lane";
    if (mgr && f) for (id L in rbo_childLanes(f)) if ([rbo_laneID(L) isEqual:mainUID]) { id kids = ((id(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("childLanesForOrganizedLane:"), L);
        for (id k in ([kids isKindOfClass:[NSArray class]] ? kids : @[])) { if (on) ((void(*)(id,SEL,BOOL,id))objc_msgSend)(mgr, SEL_("setArrangedState:forOrganizedLane:"), YES, k); ((void(*)(id,SEL,BOOL,id))objc_msgSend)(mgr, SEL_("setShowsComponents:forOrganizedLane:"), on, k); }
        if (on) ((void(*)(id,SEL,BOOL,id))objc_msgSend)(mgr, SEL_("setArrangedState:forOrganizedLane:"), YES, L); ((void(*)(id,SEL,BOOL,id))objc_msgSend)(mgr, SEL_("setShowsComponents:forOrganizedLane:"), on, L); r = on ? @"split on" : @"split off"; }
    r; })); }
static NSString *rbui_pSetSY(id s, SEL c, double y) { return RBM_ON_MAIN(({ NSScrollView *sv = rbl2_tv().enclosingScrollView; NSString *r = @"no sv"; if (sv && isfinite(y)) { NSClipView *cv = sv.contentView; NSPoint p = cv.bounds.origin; p.y = y; [cv scrollToPoint:p]; [sv reflectScrolledClipView:cv]; r = [NSString stringWithFormat:@"sy=%.1f docFrameY=%.1f", cv.bounds.origin.y, ((NSView *)sv.documentView).frame.origin.y]; } r; })); }
#ifdef ROLEBUS_TEST_ACCESSORS
static NSString *rbui_pND(id s, SEL c, int mode);
#endif
static void rbui_register(Class meta) {
    rbui_installLaneHooks(); rbui_installLog(); rbui_rlInstall();
#ifdef ROLEBUS_TEST_ACCESSORS
    class_replaceMethod(meta, SEL_("rb_u_fade:"), (IMP)rbui_pFade, "@@:B"); class_replaceMethod(meta, SEL_("rb_u_speed:on:"), (IMP)rbui_pSpeed, "@@:iB"); class_replaceMethod(meta, SEL_("rb_u_fadeAll:"), (IMP)rbui_pFadeAll, "@@:B"); class_replaceMethod(meta, SEL_("rb_u_sample:"), (IMP)rbui_pSample, "@@:d"); class_replaceMethod(meta, SEL_("rb_u_story"), (IMP)rbui_pStory, "@@:"); class_replaceMethod(meta, SEL_("rb_u_split:on:"), (IMP)rbui_pSplit, "@@:@B"); class_replaceMethod(meta, SEL_("rb_u_setsy:"), (IMP)rbui_pSetSY, "@@:d"); class_replaceMethod(meta, SEL_("rb_u_scroll"), (IMP)rbui_pScroll, "@@:"); class_replaceMethod(meta, SEL_("rb_u_dbg:"), (IMP)rbui_pDbg, "@@:B"); class_replaceMethod(meta, SEL_("rb_u_anim:"), (IMP)rbui_pAnim, "@@:i"); class_replaceMethod(meta, SEL_("rb_u_delay:"), (IMP)rbui_pDelay, "@@:d");
    class_replaceMethod(meta, SEL_("rb_u_odPaintNow:"), (IMP)rbod_pPaintNow, "@@:B"); class_replaceMethod(meta, SEL_("rb_u_odPaint:"), (IMP)rbod_pPaint, "@@:B"); class_replaceMethod(meta, SEL_("rb_u_odFull:"), (IMP)rbod_pFull, "@@:B"); class_replaceMethod(meta, SEL_("rb_u_oneDraw:"), (IMP)rbod_pOn, "@@:B"); class_replaceMethod(meta, SEL_("rb_u_reloadStat"), (IMP)rbui_pRlStat, "@@:"); class_replaceMethod(meta, SEL_("rb_u_reloadReset"), (IMP)rbui_pRlReset, "@@:");
    class_replaceMethod(meta, SEL_("rb_u_status"), (IMP)rbui_pStatus, "@@:"); class_replaceMethod(meta, SEL_("rb_u_compReload:"), (IMP)rbui_pCompReload, "@@:B"); class_replaceMethod(meta, SEL_("rb_u_hideClips:on:"), (IMP)rbui_pHide, "@@:@B"); class_replaceMethod(meta, SEL_("rb_u_toggleSub:uid:"), (IMP)rbui_pSub, "@@:@@");
    class_replaceMethod(meta, SEL_("rb_u_filterStat"), (IMP)rbui_pFilterStat, "@@:"); class_replaceMethod(meta, SEL_("rb_u_showSubs:"), (IMP)rbui_pShowSubs, "@@:@"); class_replaceMethod(meta, SEL_("rb_u_toggleMixes:"), (IMP)rbui_pShowNorm, "@@:@"); class_replaceMethod(meta, SEL_("rb_u_tile:mode:"), (IMP)rbui_pTile, "@@:@i");
    class_replaceMethod(meta, SEL_("rb_u_nd:"), (IMP)rbui_pND, "@@:i");
#else
    (void)meta;
#endif
}

// ---- 2026-11-23 probe: which reload entry point draws an item the view never had (dropped at its first insert)? ----
#ifdef ROLEBUS_TEST_ACCESSORS
static NSString *rbui_ndInfo(NSView *tv, id x) { NSMutableArray *ls = [NSMutableArray array]; if (tv.layer) rbst_collect(tv.layer, 0, ls); BOOL lay = NO; for (CALayer *l in ls) if (rbc_item(l) == x) { lay = YES; break; }
    NSRect f = ((NSRect(*)(id,SEL,id))objc_msgSend)(tv, SEL_("nonWrappingFrameForItem:"), x); id db = msg0(tv, "layoutDatabase"); id li = nil; @try { li = ((id(*)(id,SEL,id))objc_msgSend)(db, SEL_("layoutInfoForItem:"), x); } @catch (id e) {}
    id par = msg0(x, "anchoredToTimelineItem"); return [NSString stringWithFormat:@"%@ layer=%d frame=%@ info=%@ parent=%@(%@)", str(msg0(x, "displayName")), lay, NSStringFromRect(f), li ? NSStringFromClass([li class]) : @"nil", str(msg0(par, "displayName")), NSStringFromClass([par class])]; }
static NSString *rbui_pND(id s, SEL c, int mode) { return rbmn_main(^NSString *{ NSView *tv = rbl2_tv(); id root = rbm_root(); NSMutableString *o = [NSMutableString string];
    if (mode < 0) { gUINoFix = (mode == -1); return [NSString stringWithFormat:@"nofix=%d", gUINoFix]; }
    NSMutableSet *it = [NSMutableSet set], *par = [NSMutableSet set]; BOOL hideC = rbui_hideClipsRaw(); NSSet *hs = rbui_hiddenSubSet();
    for (NSDictionary *d in rbg_allAnchored(root)) { id x = d[@"item"]; if (!isSubMixClip(x) || rbui_hiddenNow(x, hideC, hs)) continue; [o appendFormat:@"before: %@\n", rbui_ndInfo(tv, x)]; [it addObject:x]; id p = msg0(x, "anchoredToTimelineItem") ?: d[@"parent"]; if (p) [par addObject:p]; }
    @try { if (mode == 1) { ((void(*)(id,SEL,id,id))objc_msgSend)(tv, SEL_("queueInsertedObjectsForReload:ofType:"), it, @"TLKItemObjectType"); ((void(*)(id,SEL,id,id))objc_msgSend)(tv, SEL_("queueUpdatedObjectsForReload:ofType:"), par, @"TLKItemObjectType"); ((void(*)(id,SEL,BOOL))objc_msgSend)(tv, SEL_("reloadPendingChangesWithAnimation:"), YES); }
        else if (mode == 2) ((void(*)(id,SEL,id,id,id))objc_msgSend)(tv, SEL_("reloadWithItemsAdded:removed:modified:"), it, [NSSet set], par);
        else if (mode == 3) { ((void(*)(id,SEL,id,id))objc_msgSend)(tv, SEL_("queueUpdatedObjectsForReload:ofType:"), par, @"TLKItemObjectType"); ((void(*)(id,SEL,BOOL))objc_msgSend)(tv, SEL_("reloadPendingChangesWithAnimation:"), YES); }
        else if (mode == 4) { ((void(*)(id,SEL,id,id))objc_msgSend)(tv, SEL_("queueDeletedObjectsForReload:ofType:"), par, @"TLKItemObjectType"); ((void(*)(id,SEL,id,id))objc_msgSend)(tv, SEL_("queueInsertedObjectsForReload:ofType:"), [par setByAddingObjectsFromSet:it], @"TLKItemObjectType"); ((void(*)(id,SEL,BOOL))objc_msgSend)(tv, SEL_("reloadPendingChangesWithAnimation:"), YES); }
    } @catch (id e) { [o appendFormat:@"exception %@\n", e]; }
    [CATransaction flush]; for (id x in it) [o appendFormat:@"after%d: %@\n", mode, rbui_ndInfo(tv, x)]; return o; }); }
#endif
