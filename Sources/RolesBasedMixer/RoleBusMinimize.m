static NSString *rbmn_main(NSString *(^b)(void)) { __block NSString *r = nil; if ([NSThread isMainThread]) r = b(); else dispatch_sync(dispatch_get_main_queue(), ^{ r = b(); }); return r; }
// RoleBusMinimize (v292): how FCP minimizes / focuses role lanes and how the mix clips stay full height.
#ifdef ROLEBUS_TEST_ACCESSORS
static NSString *rbmn_state(id s, SEL c) { return rbmn_main(^NSString *{ id mgr = rbl2_laneMgr(), f = rbo_audioFolder(); NSMutableString *o = [NSMutableString string];
    if (!mgr || !f) [o appendString:@"no lane manager"]; else { [o appendFormat:@"hasFocusedLanes=%d\\n", ((BOOL(*)(id,SEL))objc_msgSend)(mgr, SEL_("hasFocusedLanes"))];
        for (id L in rbo_childLanes(f)) { [o appendFormat:@"%@ (%@) focusState=%d focusMode=%d pinned=%d hidden=%d\\n", rbo_laneID(L), msg0(L, "name"), ((int(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("focusedStateForOrganizedLane:"), L), ((int(*)(id,SEL))objc_msgSend)(L, SEL_("focusMode")), bool0(L, "pinned"), bool0(L, "isHidden")];
            id kids = ((id(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("childLanesForOrganizedLane:"), L); if ([kids isKindOfClass:[NSArray class]]) for (id k in kids) { int fs = ((int(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("focusedStateForOrganizedLane:"), k); if (fs) [o appendFormat:@"   kid %@ focusState=%d\\n", msg0(k, "name"), fs]; } } }
    return o; }); }
static NSString *rbmn_set(id s, SEL c, NSString *mainUID, int st) { return rbmn_main(^NSString *{ id mgr = rbl2_laneMgr(), f = rbo_audioFolder(); NSString *r = @"no lane";
    for (id L in rbo_childLanes(f)) if ([rbo_laneID(L) isEqual:mainUID]) { ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("beginTransaction")); ((void(*)(id,SEL,int,id))objc_msgSend)(mgr, SEL_("setFocusedState:forOrganizedLane:"), st, L); ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("endTransaction")); r = [NSString stringWithFormat:@"set %d", st]; }
    return r; }); }
static NSString *rbmn_hide(id s, SEL c, NSString *mainUID, BOOL h) { return rbmn_main(^NSString *{ id mgr = rbl2_laneMgr(), f = rbo_audioFolder(); NSString *r = @"no lane";
    for (id L in rbo_childLanes(f)) if ([rbo_laneID(L) isEqual:mainUID]) { ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("beginTransaction")); ((void(*)(id,SEL,BOOL,id))objc_msgSend)(mgr, SEL_("setHidden:forOrganizedLane:"), h, L); ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("endTransaction")); ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("persistLaneStatesToSequence")); r = [NSString stringWithFormat:@"hidden=%d now %d", h, ((BOOL(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("hiddenForOrganizedLane:"), L)]; }
    return r; }); }
static void rbmn_walk(NSView *v, NSMutableArray *out) { if ([NSStringFromClass([v class]) isEqual:@"FFDataListLanesOutlineCellView"]) [out addObject:v]; for (NSView *x in v.subviews) rbmn_walk(x, out); }
static NSString *rbmn_cells(id s, SEL c) { return rbmn_main(^NSString *{ NSMutableString *o = [NSMutableString string]; NSMutableArray *cells = [NSMutableArray array]; for (NSWindow *w in NSApp.windows) rbmn_walk(w.contentView, cells);
    for (NSView *cell in cells) { id ov = cell; NSString *nm = @"?"; for (NSView *x in ((NSView *)cell).subviews) for (NSView *y in x.subviews) if ([y isKindOfClass:[NSTextField class]]) nm = [(NSTextField *)y stringValue];
        [o appendFormat:@"cell '%@':", nm]; for (NSString *b in @[@"arrangeButton", @"enableButton", @"focusButton", @"hideButton"]) { id bt = msg0(cell, b.UTF8String); if (bt) [o appendFormat:@" %@(state=%ld hidden=%d tip=%@ alt=%@)", b, (long)[(NSButton *)bt state], [(NSView *)bt isHidden], [(NSView *)bt toolTip], [(NSButton *)bt alternateTitle]]; if ([bt isKindOfClass:[NSControl class]]) [o appendFormat:@" {action=%@ target=%@}", NSStringFromSelector([(NSControl *)bt action]), [[(NSControl *)bt target] class]]; } [o appendString:@"\n"]; } return o; }); }
static NSString *rbmn_arr(id s, SEL c, NSString *uid, BOOL on) { return rbmn_main(^NSString *{ id mgr = rbl2_laneMgr(), f = rbo_audioFolder(); NSString *r = @"no lane";
    for (id L in rbo_childLanes(f)) if ([rbo_laneID(L) isEqual:uid]) { ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("beginTransaction")); ((void(*)(id,SEL,BOOL,id))objc_msgSend)(mgr, SEL_("setArrangedState:forOrganizedLane:"), on, L); ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("endTransaction")); ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("persistLaneStatesToSequence")); r = [NSString stringWithFormat:@"arranged=%d now %d", on, ((BOOL(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("arrangedStateForOrganizedLane:"), L)]; }
    return r; }); }
static NSString *rbmn_click(id s, SEL c, int idx, NSString *btn) { return rbmn_main(^NSString *{ NSMutableArray *cells = [NSMutableArray array]; for (NSWindow *w in NSApp.windows) rbmn_walk(w.contentView, cells);
    if (idx < 0 || idx >= (int)cells.count) return @"no such cell"; id bt = msg0(cells[idx], btn.UTF8String); if (![bt isKindOfClass:[NSButton class]]) return @"no button"; [(NSButton *)bt performClick:nil]; return [NSString stringWithFormat:@"clicked %@ state now %ld", btn, (long)[(NSButton *)bt state]]; }); }
static void rbmn_register2(Class meta);
static NSString *rbmn_focusKid(id s, SEL c, NSString *kidUID) { return rbmn_main(^NSString *{ id mgr = rbl2_laneMgr(), f = rbo_audioFolder(); if (!mgr || !f) return @"no lane";
    ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("beginTransaction"));
    for (id L in rbo_childLanes(f)) { BOOL has = NO; id kids = ((id(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("childLanesForOrganizedLane:"), L); for (id k in ([kids isKindOfClass:[NSArray class]] ? kids : @[])) { BOOL me = kidUID.length && [rbo_laneID(k) isEqual:kidUID]; if (me) has = YES; ((void(*)(id,SEL,int,id))objc_msgSend)(mgr, SEL_("setFocusedState:forOrganizedLane:"), kidUID.length ? (me ? 2 : 1) : 0, k); }
        ((void(*)(id,SEL,int,id))objc_msgSend)(mgr, SEL_("setFocusedState:forOrganizedLane:"), kidUID.length ? (has ? 2 : 1) : 0, L); }
    ((void(*)(id,SEL))objc_msgSend)(mgr, SEL_("endTransaction")); return kidUID.length ? @"focused kid" : @"focus cleared"; }); }
#else
static void rbmn_register2(Class meta);
#endif
static void rbmn_register(Class meta) {
    rbmn_register2(meta);
#ifdef ROLEBUS_TEST_ACCESSORS
    class_replaceMethod(meta, SEL_("rb_mn_focusKid:"), (IMP)rbmn_focusKid, "@@:@");
    class_replaceMethod(meta, SEL_("rb_mn_click:btn:"), (IMP)rbmn_click, "@@:i@");
    class_replaceMethod(meta, SEL_("rb_mn_arr:on:"), (IMP)rbmn_arr, "@@:@B");
    class_replaceMethod(meta, SEL_("rb_mn_cells"), (IMP)rbmn_cells, "@@:");
    class_replaceMethod(meta, SEL_("rb_mn_hide:on:"), (IMP)rbmn_hide, "@@:@B"); class_replaceMethod(meta, SEL_("rb_mn_state"), (IMP)rbmn_state, "@@:"); class_replaceMethod(meta, SEL_("rb_mn_set:state:"), (IMP)rbmn_set, "@@:@i");
#endif
}

// ---- v298 probe: log the height decisions while a lane is minimized ----
#ifdef ROLEBUS_TEST_ACCESSORS
static BOOL gMnLog; static int gMnN; static id (*gMnOrigBox)(id, SEL, id); static double (*gMnOrigH)(id, SEL, id, double); static double (*gMnOrigDyn)(id, SEL, id, double);
static id rbmn_box(id self, SEL c, id lane) { id r = gMnOrigBox(self, c, lane); if (gMnLog && gMnN++ < 60) { id nm = msg0(lane, "name") ?: msg0(msg0(lane, "itemLaneInfo"), "name"); { double (*dd)(id,SEL) = (void *)objc_msgSend; rb_log(@"mn box lane=%@ h=%.1f min=%.1f max=%.1f total=%.1f top=%.1f/%.1f bot=%.1f/%.1f disp=%lu", nm, dd(r, SEL_("height")), dd(r, SEL_("minHeight")), dd(r, SEL_("maxHeight")), dd(r, SEL_("totalHeight")), dd(r, SEL_("topMargin")), dd(r, SEL_("topPadding")), dd(r, SEL_("bottomMargin")), dd(r, SEL_("bottomPadding")), (unsigned long)((NSUInteger(*)(id,SEL))objc_msgSend)(r, SEL_("displayType"))); } } return r; }
static double rbmn_h(id self, SEL c, id comp, double h) { double r = gMnOrigH(self, c, comp, h); if (gMnLog && gMnN++ < 60) rb_log(@"mn heightForItemComponent: comp=%@ [%@] proposed=%.1f -> %.1f", str(msg0(msg0(comp, "item"), "displayName")), [comp class], h, r); return r; }
static void rbmn_setLog(id s, SEL c, BOOL on) { gMnLog = on; gMnN = 0; Class q = objc_getClass("PETimelineLayoutMetrics"); if (!q) return;
    if (!gMnOrigBox) { Method m = class_getInstanceMethod(q, SEL_("boxMetricsForLane:")); if (m) { gMnOrigBox = (void *)method_getImplementation(m); SpliceKit_setImplementation(q, m, (IMP)rbmn_box); }
        Method h = class_getInstanceMethod(q, SEL_("heightForItemComponent:proposedHeight:")); if (h) { gMnOrigH = (void *)method_getImplementation(h); SpliceKit_setImplementation(q, h, (IMP)rbmn_h); } } }
#endif
static void rbmn_installHeight(void); static void rbmn_installTabSync(void); static void rbmn_installAppearance(void); static void rbmn_installAnch(void); static void rbmn_installSecComp(void); static void rbmn_installSel(void); static int gMnSecCalls, gMnSecDropped;
#ifdef ROLEBUS_TEST_ACCESSORS
static NSString *rbmn_secStat(id s0, SEL c0);
static void rbmn_register4(Class meta); static void rbmn_register5(Class meta); static void rbmn_register6(Class meta); static void rbmn_register7(Class meta);
static NSString *rbmn_callCtl(id s, SEL c, NSString *which);
#endif
static void rbmn_register3(Class meta);
static void rbmn_register2(Class meta) {
    rbmn_register3(meta);
    rbmn_installHeight(); rbmn_installAppearance(); rbmn_installAnch(); rbmn_installSecComp(); rbmn_installTabSync(); rbmn_installSel();
#ifdef ROLEBUS_TEST_ACCESSORS
    rbmn_register4(meta); rbmn_register5(meta); rbmn_register6(meta); rbmn_register7(meta);
    class_replaceMethod(meta, SEL_("rb_mn_secStat"), (IMP)rbmn_secStat, "@@:"); class_replaceMethod(meta, SEL_("rb_mn_log:"), (IMP)rbmn_setLog, "v@:B");
#endif
}

// ---- (v299 made mix clips ignore Minimize / Focus; removed 2026-11-29, they follow FCP.) How FCP does it, PER ITEM: while a lane's focusState is 1 (another role focused) -[PETimelineLayoutMetrics heightForItemComponent:proposedHeight:]
// answers 6.0 instead of the normal audio height (33.0) for every item in it; lane boxMetricsForLane: carry no height (lanes size to their items). Mix clips get the normal height back. ----
static BOOL rbsm_expanded(NSString *mainUID); static BOOL isSubMixClip(id c); static NSString *mainUUIDOfClip(id c);
static BOOL rbmn_subHidden(id item);
static const double gSubHideH = 0;   // v463: no header row any more (G container removed); kept only so old probe code compiles
//      // v412: mix row tall enough for FCP's own clip name (the container label)      // v387: height of a hidden (collapsed) subrole mix: 0 = no strip at all
static NSString *rbmn_setSubH(id s, SEL c, double h) { NSView *tv = rbl2_tv(); if ([tv respondsToSelector:SEL_("reloadData")]) ((void(*)(id,SEL))objc_msgSend)(tv, SEL_("reloadData")); return @"ok"; }
// ---- v475: view filter (FFAnchoredTimelineModule timelineView:anchoredItemsForItem:). Items are only left out of the VIEW DATA (no model edit, no undo, audio keeps playing):
//   * a subrole mix whose Dialogue subrole lanes are collapsed, or that the Roles-row tile hid
//   * with "Hide Clips": every non-mix audio-only anchored clip  ----
static id (*gMnAnchOrig)(id, SEL, id, id); static int gAnchCalls, gAnchFiltered; static BOOL gMnDbg;
static id rbmn_anchored(id self, SEL c, id view, id item) {
    id r = gMnAnchOrig(self, c, view, item); gAnchCalls++;
    if (!gEnabled || gRBNBusy || !r) return r;      // 2026-12-05: no view filtering while Convert to Native Mix edits the copy (view must equal the model)
    @try { BOOL isSet = [r isKindOfClass:[NSSet class]]; if (!isSet && ![r isKindOfClass:[NSArray class]]) return r; if (![(id)r count]) return r;
        static __weak id cRoot; static long cGen = -1, cVer = -1; static CFAbsoluteTime cAt; static BOOL cOn, cHide; static NSSet *cHs; id root0 = rbm_root(); CFAbsoluteTime now0 = CFAbsoluteTimeGetCurrent();
        if (cRoot != root0 || cGen != gRBGen || cVer != gUIVer || now0 - cAt > 0.3) { cRoot = root0; cGen = gRBGen; cVer = gUIVer; cAt = now0; cOn = rbui_mixesOn(); cHide = cOn && rbui_hideClipsRaw(); cHs = cOn ? rbui_hiddenSubSet() : nil; }
        BOOL hideC = cOn && cHide; NSSet *hs = cHs ?: rbui_hiddenSubSet(); id out = nil;      // v513: sub mixes are filtered even while the cached "mixes on" still says off (Show edit)
        for (id x in r) { BOOL drop = NO;
            if (isBusClip(x)) { if (!isSubMixClip(x)) { NSString *k = busKeyOfClip(x); if (k && ![k isEqual:kMasterUID] && [hs containsObject:k]) drop = YES; }      /* v554: role mix / Master Mix hidden by its tile */
                else { NSString *k = busKeyOfClip(x), *mu = mainUUIDOfClip(x); BOOL ex0 = mu && rbsm_expanded(mu); if ((k && [hs containsObject:k]) || (mu && !ex0)) drop = YES; if (gMnDbg) rb_log(@"anchoredfilter sub=%@ mu=%@ expanded=%d hidden=%d -> drop=%d", str(msg0(x, "displayName")), mu, ex0, (int)(k && [hs containsObject:k]), drop); } }
            else if (hideC && rbui_audioOnly(x)) drop = YES;
            if (drop) { if (!out) { out = isSet ? [NSMutableSet setWithSet:r] : [NSMutableArray arrayWithArray:r]; } [out removeObject:x]; } }
        if (out) { gAnchFiltered++; return out; }
    } @catch (id e) {}
    return r;
}
static void rbmn_installAnch(void) { Class q = objc_getClass("FFAnchoredTimelineModule"); Method m = q ? class_getInstanceMethod(q, SEL_("timelineView:anchoredItemsForItem:")) : NULL; if (!m || gMnAnchOrig) return;
    gMnAnchOrig = (id(*)(id,SEL,id,id))method_getImplementation(m); SpliceKit_setImplementation(q, m, (IMP)rbmn_anchored); rb_log(@"minimize: anchored-items view filter installed"); }
static NSString *rbui_pDbg(id s, SEL c, BOOL on) { gMnDbg = on; return @"ok"; }
static NSString *rbui_pFilterStat(id s, SEL c) { return [NSString stringWithFormat:@"anchored calls=%d filtered=%d hook=%d", gAnchCalls, gAnchFiltered, gMnAnchOrig != NULL]; }
// v383: a subrole mix whose role's subrole lanes are collapsed is shown minimal (FCP's hairline, no waveform): collapse only HIDES, the clip stays in the model
static BOOL gOvOn = NO;      // RoleBusOverlay.m: overlay style (clips drawn on the subrole mix row) is REVERTED (v475, design 2026-11-20): a subrole mix is a normal full-height clip with its clips BELOW it
static BOOL rbmn_subHidden(id item) { @try { return NO; } @catch (id e) { return NO; } }      // v406 (G): a subrole mix is ALWAYS the hairline row; the container backdrop (RoleBusStyle.m) gives it its body
static double rbov_mixHeight(id mix, double r);
static double (*gMnHOrig)(id, SEL, id, double); static double gMnNormalH = 33.0; static int gMnHFixed, gMnAppFixed;
static BOOL rbmn_hideCompsOn(void) { static long v = -1, g = -1; static CFAbsoluteTime at; static BOOL on; static __weak id root; id r0 = rbm_root(); CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (v != gUIVer || g != gRBGen || root != r0 || now - at > 0.3) { v = gUIVer; g = gRBGen; root = r0; at = now; on = rbui_hideClips(); } return on; }
static BOOL rbmn_hideComp(id comp) {      // a storyline clip's own audio component (not one of a mix clip) while "Hide Clips" is on
    // FFAudioComponentSource = a storyline clip's audio component in an expanded subrole lane; FFSplitAudioTimelineComponent = its audio part in a collapsed role lane
    static Class cs, sp; if (!cs) cs = objc_getClass("FFAudioComponentSource"); if (!sp) sp = objc_getClass("FFSplitAudioTimelineComponent");
    if (gRBNBusy) return NO;
    BOOL isCS = cs && [comp isKindOfClass:cs], isSP = !isCS && sp && [comp isKindOfClass:sp]; if ((!isCS && !isSP) || !rbmn_hideCompsOn()) return NO;
    id ro = nil, sc = nil; @try { ro = msg0(comp, isCS ? "rootObject" : "timelineItem"); sc = msg0(comp, "storylineClip"); } @catch (id e) {}
    if ((ro && isBusClip(ro)) || (sc && isBusClip(sc))) return NO;
    return YES; }
static double rbmn_hMix(id self, SEL c, id comp, double h) {
    double r = gMnHOrig(self, c, comp, h);
    if (!gEnabled || gRBNBusy) return r;
    @try { id item = comp; if (isBusClip(item)) { if (isSubMixClip(item)) return rbov_mixHeight(item, r);
            if (rbsw_on()) { if (r >= 12.0) gMnNormalH = r; else if (r > 0.5) { gMnHFixed++; return gMnNormalH; } }      // 2026-11-30, Single Window style only: role mixes + Master Mix never minimize
            return r; }      // 2026-11-29 (Brian): mix clips follow Minimize / Focus exactly like any clip (the v299 full-height override is gone)
        // 2026-11-22 (Brian, golden rule: clips visible only when wanted): "Hide Clips" also hides the AUDIO OF STORYLINE CLIPS (interview lavs). FCP draws it in the role lanes as
        // FFAudioComponentSource items, which are not anchored items, so the anchored-items view filter never sees them. Height 0 = not drawn; the audio still plays.
        if (rbmn_hideComp(comp)) return 0.0;
        if (r >= 20.0 && r < h - 1.0 && [NSStringFromClass([comp class]) isEqual:@"FFAnchoredCollection"]) gMnNormalH = r;      // the current normal audio item height (clip height setting)
    } @catch (id e) {}
    return r;
}
// 2026-11-22: a zero-height component still keeps its row and FCP's row spacing (a thin empty strip). Leaving the hidden audio components out of the timeline's
// data source (FFAnchoredTimelineModule timelineView:itemComponentsForItem:) takes them out of the layout altogether (same rule as rbmn_hideComp; the height hook stays as a fallback)
static id (*gMnSecOrig)(id, SEL, id, id);
static NSString *rbmn_secStat(id s0, SEL c0) { return [NSString stringWithFormat:@"secCalls=%d dropped=%d", gMnSecCalls, gMnSecDropped]; }
static id rbmn_secComps(id self, SEL c, id view, id item) { id r = gMnSecOrig(self, c, view, item); gMnSecCalls++; if (!gEnabled || gRBNBusy || !r) return r;
    @try { BOOL isSet = [r isKindOfClass:[NSSet class]]; if ((!isSet && ![r isKindOfClass:[NSArray class]]) || ![(id)r count] || !rbmn_hideCompsOn() || isBusClip(item)) return r;
        id o = nil; for (id x in r) if (rbmn_hideComp(x)) { if (!o) o = isSet ? [NSMutableSet setWithSet:r] : [NSMutableArray arrayWithArray:r]; [o removeObject:x]; gMnSecDropped++; } if (o) return o; } @catch (id e) {}
    return r; }
static void rbmn_installSecComp(void) { Class q = objc_getClass("FFAnchoredTimelineModule"); Method m = q ? class_getInstanceMethod(q, SEL_("timelineView:itemComponentsForItem:")) : NULL;
    if (!m || gMnSecOrig || [[NSUserDefaults standardUserDefaults] boolForKey:@"RBNoSecHide"]) return; gMnSecOrig = (void *)method_getImplementation(m); SpliceKit_setImplementation(q, m, (IMP)rbmn_secComps); rb_log(@"minimize: hidden storyline audio left out of itemComponentsForItem"); }
static void rbmn_installHeight(void) { Class q = objc_getClass("PETimelineLayoutMetrics"); Method m = q ? class_getInstanceMethod(q, SEL_("heightForItemComponent:proposedHeight:")) : NULL; if (!m || gMnHOrig) return;
    gMnHOrig = (void *)method_getImplementation(m); SpliceKit_setImplementation(q, m, (IMP)rbmn_hMix); rb_log(@"minimize: height hook installed (hidden storyline audio only; mixes follow FCP)"); }

// v302's appearance hook (a minimized mix clip drawn as if it were not minimized): Standard style passes straight through (2026-11-29: Focus / Minimize on mix clips is FCP's own);
// 2026-11-30: back for the Single Window style only, for role mixes + Master Mix.
static id (*gMnAppOrig)(id, SEL, id);
static id rbmn_appearance(id self, SEL c, id item) {
    id a = gMnAppOrig(self, c, item); if (!gEnabled || gRBNBusy || !a || !rbsw_on()) return a;
    @try { if (isBusClip(item) && !isSubMixClip(item) && bool0(a, "isAudioMinimized")) { id sel = msg0(a, "appearanceSelector"); if (sel) {
        id n = ((id(*)(id,SEL))objc_msgSend)(objc_getClass("FFTimelineItemAppearanceSelector"), SEL_("alloc"));
        n = ((id(*)(id,SEL,unsigned long,unsigned long,long,unsigned long,unsigned long,unsigned long,BOOL))objc_msgSend)(n, SEL_("initWithStorylineItemType:itemSubType:storylineRegion:clipContentsMask:storylineContentsMask:nestingLevel:isAudioMinimized:"),
            ((unsigned long(*)(id,SEL))objc_msgSend)(sel, SEL_("storylineItemType")), ((unsigned long(*)(id,SEL))objc_msgSend)(sel, SEL_("storylineItemSubType")), ((long(*)(id,SEL))objc_msgSend)(sel, SEL_("storylineRegion")),
            ((unsigned long(*)(id,SEL))objc_msgSend)(a, SEL_("clipContentsMask")), ((unsigned long(*)(id,SEL))objc_msgSend)(sel, SEL_("storylineContentsMask")), ((unsigned long(*)(id,SEL))objc_msgSend)(sel, SEL_("nestingLevel")), NO);
        id b = n ? ((id(*)(id,SEL,id))objc_msgSend)(self, SEL_("appearanceForSelector:"), n) : nil; if (b) { gMnAppFixed++; return b; } } }
    } @catch (id e) {}
    return a;
}
static void rbmn_installAppearance(void) { Class q = objc_getClass("FFTimelineItemAppearanceTable"); Method m = q ? class_getInstanceMethod(q, SEL_("appearanceForStorylineItem:")) : NULL; if (!m || gMnAppOrig) return;
    gMnAppOrig = (void *)method_getImplementation(m); SpliceKit_setImplementation(q, m, (IMP)rbmn_appearance); rb_log(@"minimize: appearance hook installed (Single Window style only)"); }

static BOOL rbl2_organized(void);
// 2026-11-29: FCP's organizedMode is NO not only with the lanes off but also when every used role is expanded; the toggle then turned the audio lanes OFF on Show.
// So: toggle only when the lane of a role used in the project really is off, and once more if the toggle went the wrong way.
static NSUInteger rbm_lanesOff(void) { NSUInteger n = 0; @try { NSMutableSet *used = [NSMutableSet set]; for (NSDictionary *r in rbm_roleList(rbm_root())) if (r[@"uuid"]) [used addObject:r[@"uuid"]]; id mgr = rbl2_laneMgr();
    for (id L in rbo_childLanes(rbo_audioFolder())) if ([used containsObject:rbo_laneID(L) ?: @""] && !((BOOL(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("arrangedStateForOrganizedLane:"), L)) n++; } @catch (id e) {} return n; }
static void rbm_ensureAudioLanes(void) { @try { NSUInteger off = rbm_lanesOff(); if (rbl2_organized() || !off) return; SEL t = SEL_("toggleAllAudioLanes:"); ((void(*)(id,SEL,id))objc_msgSend)(activeTimeline(), t, nil);
    NSUInteger after = rbm_lanesOff(); if (after >= off) ((void(*)(id,SEL,id))objc_msgSend)(activeTimeline(), t, nil); rb_log(@"lanes: Audio Lanes turned on (off before %lu, after %lu)", (unsigned long)off, (unsigned long)rbm_lanesOff()); } @catch (id e) {} }

// ---- v310 probe: click a Roles-index row and report the timeline selection ----
#ifdef ROLEBUS_TEST_ACCESSORS
static NSString *rbmn_names(id items) { NSMutableArray *a = [NSMutableArray array]; for (id x in ([items respondsToSelector:@selector(countByEnumeratingWithState:objects:count:)] ? items : @[])) [a addObject:[NSString stringWithFormat:@"%@%@", str(msg0(x, "displayName")) ?: NSStringFromClass([x class]), isBusClip(x) ? @"[MIX]" : @""]]; return [a componentsJoinedByString:@", "]; }
static NSString *rbmn_selRow(id s, SEL c, int idx) { return rbmn_main(^NSString *{ NSView *ov = rbr_outline(); if (![ov respondsToSelector:@selector(selectRowIndexes:byExtendingSelection:)]) return @"no outline";
    NSOutlineView *o = (NSOutlineView *)ov; if (idx < 0) { [o deselectAll:nil]; return @"deselected"; } [o selectRowIndexes:[NSIndexSet indexSetWithIndex:idx] byExtendingSelection:NO]; return [NSString stringWithFormat:@"selected row %d of %ld", idx, (long)o.numberOfRows]; }); }
static NSString *rbmn_sel(id s, SEL c) { return rbmn_main(^NSString *{ return rbmn_names(msg0(activeTimeline(), "selectedItems")); }); }
static NSString *rbmn_clearSel(id s, SEL c) { return rbmn_main(^NSString *{ id tl = activeTimeline(); ((void(*)(id,SEL,id))objc_msgSend)(tl, SEL_("setSelectedItems:"), @[]); return rbmn_names(msg0(tl, "selectedItems")); }); }
#endif
// 2026-12-17 (Brian): switching the Timeline Index to the Roles tab showed FCP's bar first and our row up to 1 s later (only the poll added it).
// Post-hooks on FFDataListModule's mode switch run the sync on the next main-queue turn (the new tab's views are in the window then) and once more 0.15 s later.
static void (*gMnModeVCOrig)(id, SEL, id); static void (*gMnModeOrig)(id, SEL, NSInteger);
static void rbmn_syncSoon(void) { dispatch_async(dispatch_get_main_queue(), ^{ @try { rbmn_syncButton(); } @catch (id x) {} });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ @try { rbmn_syncButton(); } @catch (id x) {} }); }
static void rbmn_modeVC(id self, SEL c, id vc) { gMnModeVCOrig(self, c, vc); @try { rbmn_syncButton(); } @catch (id x) {} rbmn_syncSoon(); }
static void rbmn_mode(id self, SEL c, NSInteger m) { gMnModeOrig(self, c, m); rbmn_syncSoon(); }
static void rbmn_installTabSync(void) { if (gMnModeVCOrig || gMnModeOrig) return; Class q = objc_getClass("FFDataListModule"); if (!q) return;
    Method a = class_getInstanceMethod(q, SEL_("setCurModeViewController:")); if (a && !gMnModeVCOrig) { gMnModeVCOrig = (void *)method_getImplementation(a); SpliceKit_setImplementation(q, a, (IMP)rbmn_modeVC); }
    Method b = class_getInstanceMethod(q, SEL_("setCurMode:")); if (b && !gMnModeOrig) { gMnModeOrig = (void *)method_getImplementation(b); SpliceKit_setImplementation(q, b, (IMP)rbmn_mode); }
    rb_log(@"bar: tab-switch sync installed (vc=%d mode=%d)", gMnModeVCOrig != NULL, gMnModeOrig != NULL); }

static void rbsf_install(void); static void rbsf_installP(void); static void rbsf_installGet(void);
#ifdef ROLEBUS_TEST_ACCESSORS
static NSString *rbmn_stackProbe(id s, SEL c); static NSString *rbfm_setReload(id s, SEL c, BOOL on); static NSString *rbsf_setLog(id s, SEL c, BOOL on); static NSString *rbsf_stat(id s, SEL c); static NSString *rbsm_liftProbe(id s, SEL c, NSString *name); static NSString *rbsm_nudgeProbe(id s, SEL c, NSString *name, NSString *sel); static NSString *rbsm_noReplant(id s, SEL c, BOOL on); static NSString *rbsm_enProbe(id s, SEL c, NSString *name, NSString *act); static NSString *rbsm_arrangeSubs(id s, SEL c, BOOL expand); static NSString *rbmn_setSubH(id s, SEL c, double h); static NSString *rbfm_lanesP(id s, SEL c); static NSString *rbfm_state(id s, SEL c); static NSString *rbfm_applyP(id s, SEL c, NSString *uid);
#endif
static void rbmn_register3(Class meta) {
    rbsf_install(); rbsf_installGet(); rbsf_installP();
#ifdef ROLEBUS_TEST_ACCESSORS
    class_replaceMethod(meta, SEL_("rb_mn_ctl:"), (IMP)rbmn_callCtl, "@@:@"); class_replaceMethod(meta, SEL_("rb_mn_selRow:"), (IMP)rbmn_selRow, "@@:i"); class_replaceMethod(meta, SEL_("rb_mn_sel"), (IMP)rbmn_sel, "@@:"); class_replaceMethod(meta, SEL_("rb_f_lanes"), (IMP)rbfm_lanesP, "@@:"); class_replaceMethod(meta, SEL_("rb_f_apply:"), (IMP)rbfm_applyP, "@@:@"); class_replaceMethod(meta, SEL_("rb_mn_stack"), (IMP)rbmn_stackProbe, "@@:"); class_replaceMethod(meta, SEL_("rb_sel_log:"), (IMP)rbsf_setLog, "@@:B"); class_replaceMethod(meta, SEL_("rb_sel_stat"), (IMP)rbsf_stat, "@@:"); class_replaceMethod(meta, SEL_("rb_f_reload:"), (IMP)rbfm_setReload, "@@:B"); class_replaceMethod(meta, SEL_("rb_c_liftProbe:"), (IMP)rbsm_liftProbe, "@@:@"); class_replaceMethod(meta, SEL_("rb_c_nudge:sel:"), (IMP)rbsm_nudgeProbe, "@@:@@"); class_replaceMethod(meta, SEL_("rb_c_noReplant:"), (IMP)rbsm_noReplant, "@@:B"); class_replaceMethod(meta, SEL_("rb_c_en:act:"), (IMP)rbsm_enProbe, "@@:@@"); class_replaceMethod(meta, SEL_("rb_o_arrangeSubs:"), (IMP)rbsm_arrangeSubs, "@@:B"); class_replaceMethod(meta, SEL_("rb_mn_subH:"), (IMP)rbmn_setSubH, "@@:d"); class_replaceMethod(meta, SEL_("rb_f_state"), (IMP)rbfm_state, "@@:"); class_replaceMethod(meta, SEL_("rb_mn_clearSel"), (IMP)rbmn_clearSel, "@@:");
#else
    (void)meta;
#endif
}
#ifdef ROLEBUS_TEST_ACCESSORS
static NSString *rbmn_callCtl(id s, SEL c, NSString *which) { return rbmn_main(^NSString *{ NSView *ov = rbr_outline(); id ctl = [(NSOutlineView *)ov delegate]; id dm = rbr_dataListModule(); NSString *r = @"?";
    @try { if ([which isEqual:@"selChange"]) { ((void(*)(id,SEL,id))objc_msgSend)(ctl, SEL_("outlineViewSelectionDidChange:"), [NSNotification notificationWithName:NSOutlineViewSelectionDidChangeNotification object:ov]); r = @"outlineViewSelectionDidChange called"; }
         } @catch (id e) { r = [NSString stringWithFormat:@"exc %@", e]; }
    return [NSString stringWithFormat:@"%@ ctl=%@ dm=%@", r, [ctl class], [dm class]]; }); }
#endif

// ---- v312: clicking a Roles-index row selects that role's clips in the timeline; the plugin mix clips must not be part of that selection ----
static void (*gMnSelOrig)(id, SEL, id);
static void rbmn_setSel(id self, SEL c, id items) {
    if (gEnabled && !gOwnEdit && [items isKindOfClass:[NSArray class]] && [items count] > 1) @try {
        BOOL any = NO; for (id x in items) if (isBusClip(x)) { any = YES; break; }
        if (any) { BOOL fromIndex = NO; for (NSString *f in [NSThread callStackSymbols]) if ([f containsString:@"FFDataList"]) { fromIndex = YES; break; }
            if (fromIndex) { NSMutableArray *k = [NSMutableArray array]; for (id x in items) if (!isBusClip(x)) [k addObject:x]; rb_log(@"select: Roles-index selection %lu -> %lu (mix clips left out)", (unsigned long)[items count], (unsigned long)k.count); items = k; } }
    } @catch (id e) {}
    gMnSelOrig(self, c, items);
}
static void rbmn_installSel(void) { Class q = objc_getClass("FFAnchoredTimelineModule"); Method m = q ? class_getInstanceMethod(q, SEL_("setSelectedItems:")) : NULL; if (!m || gMnSelOrig) return;
    gMnSelOrig = (void *)method_getImplementation(m); SpliceKit_setImplementation(q, m, (IMP)rbmn_setSel); rb_log(@"select: Roles-index selection hook installed"); }
#ifdef ROLEBUS_TEST_ACCESSORS
static NSString *rbmn_rows(id s, SEL c) { return rbmn_main(^NSString *{ NSView *ov = rbr_outline(); if (![ov isKindOfClass:[NSOutlineView class]]) return @"no outline"; NSOutlineView *o = (NSOutlineView *)ov; NSMutableString *r = [NSMutableString string];
    for (NSInteger i = 0; i < o.numberOfRows; i++) { id it = [o itemAtRow:i]; id lane = msg0(it, "representedObject") ?: it; [r appendFormat:@"%ld: %@ (%@)\\n", (long)i, str(msg0(lane, "name")) ?: [lane description], [lane class]]; } return r; }); }
// direct NSOutlineView row selection (no synthetic mouse events)
static NSString *rbmn_clickRow(id s, SEL c, int idx) { return rbmn_main(^NSString *{ NSView *ov = rbr_outline(); if (![ov isKindOfClass:[NSOutlineView class]]) return @"no outline"; NSOutlineView *o = (NSOutlineView *)ov; if (idx < 0 || idx >= o.numberOfRows) return @"bad row";
    [o selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)idx] byExtendingSelection:NO];
    id ctl = o.delegate;
    if ([ctl respondsToSelector:SEL_("outlineViewSelectionDidChange:")]) {
        ((void(*)(id,SEL,id))objc_msgSend)(ctl, SEL_("outlineViewSelectionDidChange:"), [NSNotification notificationWithName:NSOutlineViewSelectionDidChangeNotification object:o]);
    }
    return [NSString stringWithFormat:@"selected row %d of %ld", idx, (long)o.numberOfRows]; }); }
static void rbmn_register4(Class meta) { class_replaceMethod(meta, SEL_("rb_mn_rows"), (IMP)rbmn_rows, "@@:"); class_replaceMethod(meta, SEL_("rb_mn_clickRow:"), (IMP)rbmn_clickRow, "@@:i"); }
#endif
static void rbmn_findBtns(NSView *v, NSMutableArray *o) { if ([v isKindOfClass:[NSButton class]]) { NSString *t = [(NSButton *)v title]; if ([t isEqual:@"Edit Roles…"] || [t isEqual:@"Edit Roles..."] || [t hasSuffix:@"Audio Lanes"] || [t hasSuffix:@"Subroles"]) [o addObject:v]; } for (NSView *x in v.subviews) rbmn_findBtns(x, o); }
#ifdef ROLEBUS_TEST_ACCESSORS
static NSString *rbmn_btnProbe(id s, SEL c) { return rbmn_main(^NSString *{ NSMutableArray *b = [NSMutableArray array]; for (NSWindow *w in NSApp.windows) rbmn_findBtns(w.contentView, b); NSMutableString *o = [NSMutableString string];
    for (NSButton *x in b) { [o appendFormat:@"'%@' %@ frame=%@ super=%@ superFrame=%@ bezel=%ld size=%ld font=%@ translates=%d target=%@ action=%@ constraints=%lu\\n", x.title, [x class], NSStringFromRect(x.frame), [x.superview class], NSStringFromRect(x.superview.frame), (long)x.bezelStyle, (long)x.controlSize, x.font, x.translatesAutoresizingMaskIntoConstraints, [x.target class], NSStringFromSelector(x.action), (unsigned long)x.superview.constraints.count];
        for (NSLayoutConstraint *k in x.superview.constraints) if (k.firstItem == x || k.secondItem == x) [o appendFormat:@"   %@\\n", k]; } return o; }); }
static void rbmn_register5(Class meta) { class_replaceMethod(meta, SEL_("rb_mn_btns"), (IMP)rbmn_btnProbe, "@@:"); }
#endif

// ---- v475: bottom bar of Timeline Index > Roles in TWO ROWS (design 2026-11-20):
//   row 1 (FCP's own):  [ Edit Roles… ] [ Collapse/Show Subroles ]
//   row 2 (ours):       [ Show/Hide Role Mixes ] [ Hide/Show Clips ]   (Hide Clips is disabled while the role mixes are off)
// FCP's bar (FFDataListPaneCapView, height constraint 29, content bottom constraint 26 in its parent) is made 27 pt taller; our row is a second NSStackView pinned under FCP's stack.
// The same class / bezel style / control size / font as "Edit Roles…" so the buttons look native. Everything is undone when the plugin is switched off. ----
static id gMnBtnTarget; static const NSInteger kMnBtnTag = 0x52424d58, kMnBtn2Tag = 0x52424d59, kMnRowTag = 0x52424d5a;
static const void *kMnBarKey = &kMnBarKey;
static NSString *doToggle(void);
static NSString *doToggleUser(void);
// 2026-11-30 (Brian): the title follows the Option key at once (flagsChanged monitor, FCP in front) and the view (role / subrole mixes)
static __weak NSButton *gMnMixBtn;
static void rbmn_mixTitleFor(BOOL opt) { NSButton *m = gMnMixBtn; if (!m || !gEnabled) return; NSString *t = rbui_mixTitle(opt && rbExtrasOn()); if (![m.title isEqual:t]) m.title = t; }
static void rbmn_mixTitleNow(void) { rbmn_mixTitleFor(NSApp.isActive && ([NSEvent modifierFlags] & NSEventModifierFlagOption) != 0); }
static void rbmn_watchOption(void) {
    static id mon; if (mon) return;
    mon = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskFlagsChanged handler:^NSEvent *(NSEvent *e) { @try { rbmn_mixTitleFor((e.modifierFlags & NSEventModifierFlagOption) != 0); } @catch (id x) {} return e; }];
    for (NSString *n in @[NSApplicationDidBecomeActiveNotification, NSApplicationDidResignActiveNotification]) [[NSNotificationCenter defaultCenter] addObserverForName:n object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *x) { rbmn_mixTitleNow(); }];
}
static void rbmn_btnAction(id self, SEL c, id sender) { BOOL opt = rbExtrasOn() && ([NSEvent modifierFlags] & NSEventModifierFlagOption) != 0; dispatch_async(dispatch_get_main_queue(), ^{ onMain(opt ? doShowSubsOnlyUser : doToggleUser); gRBGen++; rbmn_mixTitleNow(); }); }      // v554: Option-click = subrole mixes + clips only      // outside the click event: FCP runs the delete of Hide only then
static void rbmn_btn2Action(id self, SEL c, id sender) { dispatch_async(dispatch_get_main_queue(), ^{ rbui_setHideClips(!rbui_hideClipsRaw()); }); }
static NSLayoutConstraint *rbmn_findC(NSView *v, BOOL (^pred)(NSLayoutConstraint *)) { for (NSLayoutConstraint *k in v.constraints) if (k.isActive && pred(k)) return k; return nil; }
// make the bar taller and add our row; returns the row (or nil when FCP's constraints are not what we expect)
static NSStackView *rbmn_patchBar(NSView *cap, NSView *par, NSStackView *stack) {
    NSMutableDictionary *st = objc_getAssociatedObject(cap, kMnBarKey); if (st) return st[@"row"];
    NSLayoutConstraint *hc = rbmn_findC(cap, ^BOOL(NSLayoutConstraint *k) { return k.firstItem == cap && k.secondItem == nil && k.firstAttribute == NSLayoutAttributeHeight && fabs(k.constant - 29) < 1.5; });
    NSLayoutConstraint *sb = rbmn_findC(cap, ^BOOL(NSLayoutConstraint *k) { return ((k.firstItem == cap && k.secondItem == stack) || (k.firstItem == stack && k.secondItem == cap)) && (k.firstAttribute == NSLayoutAttributeTop && k.secondAttribute == NSLayoutAttributeTop) && fabs(fabs(k.constant) - 4) < 0.5; });      // v477: the stack's TOP pin (our row goes on top, FCP's row below)
    NSLayoutConstraint *bc = rbmn_findC(par, ^BOOL(NSLayoutConstraint *k) { id a = k.firstItem, b = k.secondItem; return ((a == par && b != cap && b != nil) || (b == par && a != cap && a != nil)) && k.firstAttribute == NSLayoutAttributeBottom && k.secondAttribute == NSLayoutAttributeBottom && fabs(fabs(k.constant) - 26) < 1.5; });
    if (!hc || !sb || !bc) { rb_log(@"bar: constraints not found (height=%d stackBottom=%d contentBottom=%d); two-row bar skipped", hc != nil, sb != nil, bc != nil); return nil; }
    NSButton *edit = nil; for (NSView *v in stack.arrangedSubviews) if ([v isKindOfClass:[NSButton class]] && [[(NSButton *)v title] hasPrefix:@"Edit Roles"]) edit = (NSButton *)v; if (!edit) return nil;
    const CGFloat delta = 27;
    NSStackView *row = [[NSStackView alloc] initWithFrame:NSMakeRect(0, 0, 238, 21)]; row.identifier = @"RBRoleBusRow"; row.orientation = NSUserInterfaceLayoutOrientationHorizontal; row.spacing = stack.spacing; row.distribution = NSStackViewDistributionFill; row.alignment = NSLayoutAttributeCenterY; row.translatesAutoresizingMaskIntoConstraints = NO;
    NSMutableDictionary *d = [@{ @"row": row, @"hc": hc, @"hcOrig": @(hc.constant), @"sb": sb, @"bc": bc, @"bcOrig": @(bc.constant) } mutableCopy];
    sb.active = NO; hc.constant += delta; bc.constant += (bc.constant >= 0 ? delta : -delta);
    [cap addSubview:row];
    NSLayoutConstraint *bot = [row.topAnchor constraintEqualToAnchor:cap.topAnchor constant:4]; bot.priority = NSLayoutPriorityDefaultHigh;      // not required: a different button height must never break FCP's own constraints
    NSArray *cs = @[ [stack.topAnchor constraintEqualToAnchor:row.bottomAnchor constant:6], bot, [row.centerXAnchor constraintEqualToAnchor:cap.centerXAnchor], [row.widthAnchor constraintEqualToAnchor:stack.widthAnchor] ];
    [NSLayoutConstraint activateConstraints:cs]; d[@"cs"] = cs; objc_setAssociatedObject(cap, kMnBarKey, d, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    rb_log(@"bar: two-row bar installed (cap height %.0f, content bottom %.0f)", hc.constant, bc.constant);
    [par setNeedsLayout:YES]; return row;
}
static void rbmn_unpatchBar(NSView *cap) {
    NSMutableDictionary *d = objc_getAssociatedObject(cap, kMnBarKey); if (!d) return;
    NSStackView *row = d[@"row"]; [NSLayoutConstraint deactivateConstraints:d[@"cs"]]; [row removeFromSuperview];
    ((NSLayoutConstraint *)d[@"hc"]).constant = [d[@"hcOrig"] doubleValue]; ((NSLayoutConstraint *)d[@"bc"]).constant = [d[@"bcOrig"] doubleValue]; ((NSLayoutConstraint *)d[@"sb"]).active = YES;
    objc_setAssociatedObject(cap, kMnBarKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC); [cap.superview setNeedsLayout:YES]; rb_log(@"bar: restored FCP's one-row bar");
}
static NSButton *rbmn_newBtn(NSButton *like, NSInteger tag) {
    NSButton *b = [[[like class] alloc] initWithFrame:NSMakeRect(0, 0, 100, 21)]; b.tag = tag; b.bezelStyle = like.bezelStyle; b.controlSize = like.controlSize; b.font = like.font; b.translatesAutoresizingMaskIntoConstraints = NO; return b;
}
// the mix button is as wide as its longest title, so nothing moves when Option is pressed or the view changes; Hide Clips takes the rest of the row
static void rbmn_fitMix(NSButton *m) {
    CGFloat w = 0; for (NSString *t in @[@"Show Role Mixes", @"Hide Role Mixes", @"Show Subrole Mixes", @"Hide Subrole Mixes"]) { m.title = t; w = MAX(w, m.intrinsicContentSize.width); }
    NSLayoutConstraint *k = [m.widthAnchor constraintEqualToConstant:ceil(w) + 12]; k.priority = NSLayoutPriorityDefaultHigh; k.active = YES;      // never required: must not push FCP's own bar
    rb_log(@"bar: mix button width %.0f", w);
}
static void rbmn_syncButton(void) {
    rbmn_installTabSync();      // late install if FFDataListModule did not exist at load
    NSMutableArray *b = [NSMutableArray array]; for (NSWindow *w in NSApp.windows) rbmn_findBtns(w.contentView, b);
    if (!gMnBtnTarget) { NSString *cn = rb_uniq(@"RBBtnTarget"); Class tc = objc_allocateClassPair([NSObject class], cn.UTF8String, 0); class_addMethod(tc, SEL_("rbBtn:"), (IMP)rbmn_btnAction, "v@:@"); class_addMethod(tc, SEL_("rbBtn2:"), (IMP)rbmn_btn2Action, "v@:@"); objc_registerClassPair(tc); gMnBtnTarget = [tc new]; }
    NSButton *edit = nil; for (NSButton *x in b) if ([x.title hasPrefix:@"Edit Roles"]) edit = x;
    NSStackView *stack = [edit.superview isKindOfClass:[NSStackView class]] ? (NSStackView *)edit.superview : nil;
    if (!stack) return; NSView *cap = stack.superview, *par = cap.superview;
    for (NSView *v in [stack.arrangedSubviews copy]) if (v.tag == kMnBtnTag) { [stack removeArrangedSubview:v]; [v removeFromSuperview]; }      // a third button left by an earlier build (one-row layout)
    NSStackView *row = nil; for (NSView *v in cap.subviews) if ([v.identifier isEqual:@"RBRoleBusRow"] && [v isKindOfClass:[NSStackView class]]) row = (NSStackView *)v;
    NSButton *mix = nil, *clips = nil; for (NSView *v in row.arrangedSubviews) { if (v.tag == kMnBtnTag) mix = (NSButton *)v; if (v.tag == kMnBtn2Tag) clips = (NSButton *)v; }
    BOOL stale = row && (mix.target != gMnBtnTarget || clips.target != gMnBtnTarget);      // also replaces the buttons of an older plugin build (their target is another build's object)
    if (!gEnabled) { rbmn_unpatchBar(cap); return; }
    if (stale) { rbmn_unpatchBar(cap); row = nil; }
    if (!par) return;
    row = rbmn_patchBar(cap, par, stack);
    if (!row) {      // fallback: FCP's bar is not what we expect: one extra button in FCP's own stack (old layout)
        NSButton *ours = nil; for (NSView *v in stack.arrangedSubviews) if (v.tag == kMnBtnTag) ours = (NSButton *)v;
        if (!ours) { ours = rbmn_newBtn(edit, kMnBtnTag); ours.target = gMnBtnTarget; ours.action = SEL_("rbBtn:"); [stack addArrangedSubview:ours]; }
        id root0 = rbm_root(); gMnMixBtn = ours; rbmn_watchOption(); rbmn_mixTitleNow(); rbby_badge(ours); ours.enabled = root0 != nil; return;
    }
    mix = nil; clips = nil; for (NSView *v in row.arrangedSubviews) { if (v.tag == kMnBtnTag) mix = (NSButton *)v; if (v.tag == kMnBtn2Tag) clips = (NSButton *)v; }
    if (!mix) { mix = rbmn_newBtn(edit, kMnBtnTag); mix.target = gMnBtnTarget; mix.action = SEL_("rbBtn:"); [row addArrangedSubview:mix]; rbmn_fitMix(mix); }
    if (!clips) { clips = rbmn_newBtn(edit, kMnBtn2Tag); clips.target = gMnBtnTarget; clips.action = SEL_("rbBtn2:"); [row addArrangedSubview:clips]; }
    id root = rbm_root(); BOOL on = rbui_mixesOn();
    gMnMixBtn = mix; rbmn_watchOption(); rbmn_mixTitleNow(); rbby_badge(mix); mix.enabled = root != nil;
    NSString *w2 = rbui_hideClips() ? @"Show Clips" : @"Hide Clips"; if (![clips.title isEqual:w2]) clips.title = w2; clips.enabled = root != nil && on; clips.toolTip = @"Show only the role and subrole mixes";
}

#ifdef ROLEBUS_TEST_ACCESSORS
static NSString *rbmn_stackProbe(id s, SEL c) { return rbmn_main(^NSString *{ NSMutableArray *b = [NSMutableArray array]; for (NSWindow *w in NSApp.windows) rbmn_findBtns(w.contentView, b); NSMutableString *o = [NSMutableString stringWithFormat:@"gEnabled=%d target=%@\n", gEnabled, gMnBtnTarget]; for (NSButton *x in b) { NSView *st = x.superview; if (![st isKindOfClass:[NSStackView class]]) continue; for (NSView *v in [(NSStackView *)st arrangedSubviews]) [o appendFormat:@"%@ %@ tag=%ld frame=%@ hidden=%d target=%@\n", NSStringFromClass(v.class), [v respondsToSelector:@selector(title)] ? [(id)v title] : @"", (long)v.tag, NSStringFromRect(v.frame), v.hidden, [v respondsToSelector:@selector(target)] ? [(id)v target] : nil]; break; } return o; }); }
static NSString *rbmn_syncNow(id s, SEL c) { return rbmn_main(^NSString *{ @try { rbmn_syncButton(); return @"synced"; } @catch (id e) { return [NSString stringWithFormat:@"exception %@", e]; } }); }
static NSString *rbmn_optProbe(id s, SEL c, BOOL down) { return rbmn_main(^NSString *{ rbmn_mixTitleFor(down); return [NSString stringWithFormat:@"updated, title now '%@'", gMnMixBtn.title]; }); }
static NSString *rbmn_titleProbe(id s, SEL c) { return rbmn_main(^NSString *{ NSButton *m = gMnMixBtn; id root = rbm_root(); NSMutableString *o = [NSMutableString stringWithFormat:@"title='%@' plain='%@' option='%@' subsView=%d active=%d", m.title, rbui_mixTitle(NO), rbui_mixTitle(YES), root ? rbui_inSubsView(root) : -1, NSApp.isActive]; for (NSView *v in m.superview.subviews) [o appendFormat:@" | %@ %@", NSStringFromRect(v.frame), [v respondsToSelector:@selector(title)] ? [(id)v title] : @""]; return o; }); }
static void rbmn_register6(Class meta) { class_replaceMethod(meta, SEL_("rb_mn_opt:"), (IMP)rbmn_optProbe, "@@:B"); class_replaceMethod(meta, SEL_("rb_mn_title"), (IMP)rbmn_titleProbe, "@@:"); class_replaceMethod(meta, SEL_("rb_mn_sync"), (IMP)rbmn_syncNow, "@@:"); }

static NSString *rbmn_btnClick(id s, SEL c) { return rbmn_main(^NSString *{ NSMutableArray *b = [NSMutableArray array]; for (NSWindow *w in NSApp.windows) rbmn_findBtns(w.contentView, b); NSButton *edit = nil; for (NSButton *x in b) if ([x.title hasPrefix:@"Edit Roles"]) edit = x;
    NSView *cap = edit.superview.superview; for (NSView *v in cap.subviews) if ([v.identifier isEqual:@"RBRoleBusRow"]) for (NSView *x in [(NSStackView *)v arrangedSubviews]) if (x.tag == kMnBtnTag) { [(NSButton *)x performClick:nil]; return [NSString stringWithFormat:@"clicked '%@'", [(NSButton *)x title]]; }
    for (NSView *v in [(NSStackView *)edit.superview arrangedSubviews]) if (v.tag == kMnBtnTag) { [(NSButton *)v performClick:nil]; return [NSString stringWithFormat:@"clicked '%@'", [(NSButton *)v title]]; } return @"no button"; }); }
static NSString *rbmn_btn2Click(id s, SEL c) { return rbmn_main(^NSString *{ NSMutableArray *b = [NSMutableArray array]; for (NSWindow *w in NSApp.windows) rbmn_findBtns(w.contentView, b); NSButton *edit = nil; for (NSButton *x in b) if ([x.title hasPrefix:@"Edit Roles"]) edit = x;
    NSView *cap = edit.superview.superview; for (NSView *v in cap.subviews) if ([v.identifier isEqual:@"RBRoleBusRow"]) for (NSView *x in [(NSStackView *)v arrangedSubviews]) if (x.tag == kMnBtn2Tag) { [(NSButton *)x performClick:nil]; return [NSString stringWithFormat:@"clicked '%@' enabled=%d", [(NSButton *)x title], [(NSButton *)x isEnabled]]; } return @"no button"; }); }
static NSString *rbmn_lanesClick(id s, SEL c) { return rbmn_main(^NSString *{ NSMutableArray *b = [NSMutableArray array]; for (NSWindow *w in NSApp.windows) rbmn_findBtns(w.contentView, b);
    for (NSButton *x in b) if ([x.title hasSuffix:@"Audio Lanes"] || [x.title hasSuffix:@"Subroles"]) { NSString *t = x.title; [x performClick:nil]; return [NSString stringWithFormat:@"clicked '%@' -> '%@'", t, x.title]; } return @"no lanes button"; }); }
static void rbmn_register7(Class meta) { class_replaceMethod(meta, SEL_("rb_mn_btnClick"), (IMP)rbmn_btnClick, "@@:"); class_replaceMethod(meta, SEL_("rb_mn_btn2Click"), (IMP)rbmn_btn2Click, "@@:"); class_replaceMethod(meta, SEL_("rb_mn_lanesClick"), (IMP)rbmn_lanesClick, "@@:"); }
#endif /* ROLEBUS_TEST_ACCESSORS */
