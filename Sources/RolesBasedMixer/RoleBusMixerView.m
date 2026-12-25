// RoleBusMixerView: the role mixer pane (RBMixerView) and its docking in the Event Browser (4th sidebar button).
// #included into RoleBus.m after RoleBusLaneView.m (uses its statics: msg0, str, bool0, rb_log, gEnabled, activeTimeline, activeSequence,
// rbm_*, rbl2_* (fader mapping, lane state), RBBusModel/RBBus, RBLane, kRBNote, mainUUIDOfRole/mainNameOfRole).
// Class names are renamed per build: -DRBMixerView=RBMixerView_vNN -DRBMixerListView=... -DRBMixerStrip=... -DRBMixerFxVC=... -DRBMixerCtl=... -DRBMixerDoc=...
//
// Bridge-callable (class methods on FFAnchoredSequenceAudioSource, strings in/out):
//   rb_x_show rb_x_hide rb_x_toggle rb_x_status rb_x_snap: rb_x_snapBrowser: rb_x_snapPopover:
//   rb_x_click:role:   (control: fx mute solo arm kf lanes fader db pan tab-subroles ...)   rb_x_dblclick:role:
//   rb_x_drag:fromDB:toDB:steps:role:   rb_x_pickFx:role: (pick an effect by name from the Add Effect menu)
//   rb_x_closePopover rb_x_probe: rb_x_nativeClick:
#import <QuartzCore/QuartzCore.h>

// ---------- small helpers ----------
static NSColor *rbx_rgb(int r, int g, int b, CGFloat a) { return [NSColor colorWithSRGBRed:r / 255.0 green:g / 255.0 blue:b / 255.0 alpha:a]; }
static NSColor *rbx_scale(NSColor *c, CGFloat k) {
    NSColor *s = [c colorUsingColorSpace:[NSColorSpace sRGBColorSpace]] ?: c; CGFloat r = 0, g = 0, b = 0, a = 1; [s getRed:&r green:&g blue:&b alpha:&a];
    return [NSColor colorWithSRGBRed:MIN(1, r * k) green:MIN(1, g * k) blue:MIN(1, b * k) alpha:a];
}
static NSImage *rbx_sym2(NSString *name, CGFloat pt, NSColor *c);
static NSImage *rbx_sym(NSString *name, CGFloat pt, NSColor *c) {    // v156: cached (was rebuilt on every draw)
    static NSMutableDictionary *cache; if (!cache) cache = [NSMutableDictionary dictionary];
    NSColor *rgb = [c colorUsingColorSpace:[NSColorSpace sRGBColorSpace]] ?: c;
    NSString *k = [NSString stringWithFormat:@"%@|%.1f|%.3f,%.3f,%.3f,%.3f", name, pt, rgb.redComponent, rgb.greenComponent, rgb.blueComponent, rgb.alphaComponent];
    id hit = cache[k]; if (hit) return hit == [NSNull null] ? nil : hit;
    NSImage *im = rbx_sym2(name, pt, c); cache[k] = im ?: (id)[NSNull null]; return im;
}
static NSImage *rbx_sym2(NSString *name, CGFloat pt, NSColor *c) {
    NSImage *i = [NSImage imageWithSystemSymbolName:name accessibilityDescription:nil]; if (!i) return nil;
    NSImageSymbolConfiguration *cfg = [[NSImageSymbolConfiguration configurationWithPointSize:pt weight:NSFontWeightRegular] configurationByApplyingConfiguration:[NSImageSymbolConfiguration configurationWithPaletteColors:@[c]]];
    return [i imageWithSymbolConfiguration:cfg];
}
static void rbx_drawImg(NSImage *img, NSRect r) { if (img) [img drawInRect:r fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil]; }
static double rbx_now(void) {
    id tl = activeTimeline(); if (!tl) return 0;
    CMTime t = ((CMTime(*)(id,SEL))objc_msgSend)(tl, SEL_("playheadTime")); return CMTimeGetSeconds(t);
}
static NSString *rbx_dbText(double dB) { return dB <= -99 ? @"-∞" : [NSString stringWithFormat:@"%.1f", dB]; }
// v563: pane style. NSUserDefaults RBMixerStyle: "A" (default: Logic A, mixer-ui-spec.md top section), "B" (spec'd, NOT built yet: draws as A;
// its three colour differences are marked "style B:" below), "compact" (the v541-v562 look). Cached 0.5 s (read in every draw).
static NSString *rbx_style(void) {
    static NSString *c; static CFAbsoluteTime at;
    if (c && CFAbsoluteTimeGetCurrent() - at < 0.5) return c;
    NSString *s = [[NSUserDefaults standardUserDefaults] stringForKey:@"RBMixerStyle"];
    c = [s isEqualToString:@"compact"] ? @"compact" : [s isEqualToString:@"B"] ? @"B" : @"A"; at = CFAbsoluteTimeGetCurrent(); return c;
}
static BOOL rbx_A(void) { return ![rbx_style() isEqualToString:@"compact"]; }      // A (and B until it is built)
// Logic A meter / fader scale (board LogicMixer.dc.html): fraction from the top; -200 = the very bottom (-inf)
static const double kRBXScaleA[9][2] = { {6, 0}, {0, .148}, {-6, .345}, {-12, .502}, {-20, .661}, {-30, .797}, {-40, .882}, {-60, .963}, {-200, 1} };
static double rbx_linDB(double lin);
static double rbx_afrac(double d) {
    if (!isfinite(d) || d <= -99) return 1; if (d >= 6) return 0;      // -inf (-100) sits at the very bottom
    for (int i = 0; i < 8; i++) { double a0 = kRBXScaleA[i][0], a1 = kRBXScaleA[i][1], b0 = kRBXScaleA[i + 1][0], b1 = kRBXScaleA[i + 1][1]; if (d <= a0 && d >= b0) return a1 + (a0 - d) / (a0 - b0) * (b1 - a1); }
    return 1;
}
static double rbx_adb(double f) {
    if (!isfinite(f)) return 0; if (f <= 0) return 6; if (f >= 0.995) return -100;
    for (int i = 0; i < 8; i++) { double a0 = kRBXScaleA[i][0], a1 = kRBXScaleA[i][1], b0 = kRBXScaleA[i + 1][0], b1 = kRBXScaleA[i + 1][1]; if (f >= a1 && f <= b1) return a0 + (f - a1) / (b1 - a1) * (b0 - a0); }
    return -100;
}
static NSString *rbx_minus(double v, NSString *body) { return v < -0.049 ? [@"−" stringByAppendingString:body] : v > 0.049 ? [@"+" stringByAppendingString:body] : body; }
static NSString *rbx_dbTextA(double dB) { if (dB <= -99) return @"−∞"; return rbx_minus(dB, [NSString stringWithFormat:@"%.1f", fabs(dB)]); }
static NSString *rbx_pkTextA(double lin) {       // board: "−8.2", "−11", "−∞"
    if (!(lin > 0.0000316)) return @"−∞"; double d = 20 * log10(lin);
    return rbx_minus(d, fabs(d) >= 9.95 ? [NSString stringWithFormat:@"%.0f", fabs(d)] : [NSString stringWithFormat:@"%.1f", fabs(d)]);
}
static NSColor *rbx_plateText(NSColor *c) {      // white on dark plates, a very dark shade of the colour on light ones (green, teal, grey)
    NSColor *s = [c colorUsingColorSpace:[NSColorSpace sRGBColorSpace]] ?: c; CGFloat r = 0, g = 0, b = 0, a = 1; [s getRed:&r green:&g blue:&b alpha:&a];
    double (^lin)(double) = ^double(double v) { return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4); };
    double L = 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b);
    return L > 0.18 ? [NSColor colorWithSRGBRed:r * 0.17 green:g * 0.17 blue:b * 0.17 alpha:1] : [NSColor whiteColor];
}
static NSString *rbx_slotName(NSString *n) {     // short slot labels: drop vendor prefixes, the slot truncates the rest
    if (!n) return @"?";
    for (NSString *p in @[@"Logic ", @"Apple ", @"AU"]) if ([n hasPrefix:p] && n.length > p.length + 2 && ([p hasSuffix:@" "] || [[NSCharacterSet uppercaseLetterCharacterSet] characterIsMember:[n characterAtIndex:p.length]])) return [n substringFromIndex:p.length];
    return n;
}

// ---------- roles, colours, mute, solo ----------
static NSColor *rbx_fallbackColor(NSString *name) {
    NSString *n = [name lowercaseString];
    if ([n hasPrefix:@"dial"]) return rbx_rgb(40, 90, 200, 1);
    if ([n hasPrefix:@"eff"]) return rbx_rgb(20, 150, 160, 1);
    if ([n hasPrefix:@"mus"]) return rbx_rgb(25, 140, 80, 1);
    NSUInteger h = n.hash % 5; NSArray *c = @[rbx_rgb(200, 100, 30, 1), rbx_rgb(190, 150, 30, 1), rbx_rgb(130, 70, 170, 1), rbx_rgb(170, 60, 60, 1), rbx_rgb(90, 130, 190, 1)];
    return c[h];
}
static id rbc_greyScheme(void);
static NSColor *rbx_roleColor(NSString *uuid, NSString *name) {
    @try {
        id mgr = rbl2_laneMgr(); id lane = mgr ? ((id(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("findLaneByID:"), uuid) : nil;
        id sch = nil;
        { id lib = msg0(activeSequence(), "library"); Class fc = objc_getClass("FFColorForRole");     // v172: FCP's own role colour (follows a role colour change; the lane manager keeps its scheme)
          if (lib && fc && [fc respondsToSelector:SEL_("colorSchemeForRoleUID:inLibrary:")]) sch = ((id(*)(id,SEL,id,id))objc_msgSend)((id)fc, SEL_("colorSchemeForRoleUID:inLibrary:"), uuid, lib); }
        if (!sch) sch = lane ? ((id(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("colorSchemeForOrganizedLane:"), lane) : nil;
        if (sch && sch == rbc_greyScheme()) return rbx_rgb(150, 152, 158, 1);      // v361: Master Mix = compound grey
        id c = msg0(sch, "baseColor") ?: msg0(sch, "itemBackgroundColor");
        if ([c isKindOfClass:[NSColor class]]) {          // FCP's base colour is very dark: keep the hue, lift saturation/brightness to the mock-up's strip frames
            NSColor *s = [c colorUsingColorSpace:[NSColorSpace sRGBColorSpace]]; CGFloat h = 0, sa = 0, br = 0, al = 1; [s getHue:&h saturation:&sa brightness:&br alpha:&al];
            return [NSColor colorWithSRGBRed:0 green:0 blue:0 alpha:1].class ? [NSColor colorWithHue:h saturation:(sa < 0.1 ? sa : MAX(sa, 0.78)) brightness:0.80 alpha:1] : c;
        }
    } @catch (id e) {}
    return rbx_fallbackColor(name);
}
// audio main roles in FCP's own lane order (lane indexPath); fallback Dialogue, Effects, Music, then A-Z
static NSDictionary *rbo_positions(void);
static BOOL rbo_reorder(NSString *uid, NSString *beforeUID);        // RoleBusOrder.m: role uid -> position among the audio folder's child lanes (FCP's own order; indexPath is cached and goes stale)
static NSArray *rbx_roles(void) {
    id root = rbm_root(); if (!root) return @[];
    NSArray *l = rbm_roleList(root); id mgr = rbl2_laneMgr();
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *r in l) {
        id lane = mgr ? ((id(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("findLaneByID:"), r[@"uuid"]) : nil;
        id ip = msg0(lane, "indexPath");
        NSUInteger pri = [[r[@"name"] lowercaseString] hasPrefix:@"dial"] ? 0 : [[r[@"name"] lowercaseString] hasPrefix:@"eff"] ? 1 : [[r[@"name"] lowercaseString] hasPrefix:@"mus"] ? 2 : 3;
        [out addObject:@{ @"uid": r[@"uuid"], @"name": r[@"name"], @"ip": ip ?: [NSNull null], @"pri": @(pri), @"indent": @0 }];
    }
    BOOL allIP = YES; for (NSDictionary *d in out) if (![d[@"ip"] isKindOfClass:[NSIndexPath class]]) allIP = NO;
    NSDictionary *pos = rbo_positions(); BOOL allPos = pos.count > 0; for (NSDictionary *d in out) if (!pos[d[@"uid"]]) allPos = NO;
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        if (allPos) return [pos[a[@"uid"]] compare:pos[b[@"uid"]]];
        if (allIP) return [a[@"ip"] compare:b[@"ip"]];
        if ([a[@"pri"] integerValue] != [b[@"pri"] integerValue]) return [a[@"pri"] compare:b[@"pri"]];
        return [a[@"name"] compare:b[@"name"]];
    }];
    return out;
}
// subrole groups: main uid -> @[ @{uuid, name} ]. Shown for mains with >= 2 used audio subroles, a stored subrole bus, or any used USER-DEFINED subrole (not the default "<Role>-1"); all=YES (Subroles tab): every main with >= 1 used subrole
// subrole order = FCP's child lanes of the role lane (Roles index / timeline order); unknown ones go last, A-Z
static NSArray *rbo_childLanes(id folder); static NSString *rbo_laneID(id lane);
static NSArray *rbx_subsInLaneOrder(NSString *mainUID, NSArray *subs) {
    NSMutableDictionary *pos = [NSMutableDictionary dictionary];
    @try { id mgr = rbl2_laneMgr(); id lane = mgr ? ((id(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("findLaneByID:"), mainUID) : nil;
        NSUInteger i = 0; for (id l in rbo_childLanes(lane)) { NSString *u = rbo_laneID(l); if (u) pos[u] = @(i); i++; } } @catch (id e) {}
    if (!pos.count) return subs;
    return [subs sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *x, NSDictionary *y) {
        NSNumber *a = pos[x[@"uuid"]], *b = pos[y[@"uuid"]];
        if (a && b) return [a compare:b]; if (a) return NSOrderedAscending; if (b) return NSOrderedDescending;
        return [x[@"name"] compare:y[@"name"]]; }];
}
static NSDictionary *rbx_subGroups(BOOL all) {
    id root = rbm_root(); NSMutableDictionary *g = [NSMutableDictionary dictionary]; if (!root) return g;
    for (NSDictionary *m in rbm_roleList(root)) {
        NSArray *subs = rbx_subsInLaneOrder(m[@"uuid"], rbm_subList(root, m[@"uuid"])); BOOL anyBus = NO;
        for (NSDictionary *sb in subs) if ([RBBus busForUID:sb[@"uuid"]].exists) anyBus = YES;
        BOOL userSub = NO; for (NSDictionary *sb in subs) if (!(bool0(sb[@"role"], "isSystemGeneratedSubRole") && [sb[@"name"] hasSuffix:@"-1"])) userSub = YES;      // anything but the default "<Role>-1"
        if (subs.count >= 2 || anyBus || userSub || (all && subs.count >= 1)) g[m[@"uuid"]] = subs;
    }
    return g;
}
static void rbx_collect(id it, NSMutableArray *out, int depth) {
    if (!it || depth > 6) return;
    [out addObject:it];
    for (NSString *k in @[@"containedItems", @"anchoredItems"]) {
        id c = msg0(it, k.UTF8String);
        if ([c respondsToSelector:@selector(countByEnumeratingWithState:objects:count:)]) for (id x in [c copy]) rbx_collect(x, out, depth + 1);      // NSArray or NSSet
    }
}
static NSArray *rbx_items(id root) {      // v156: cached per (root, generation, 2 s)
    static __weak id cRoot; static long cGen = -1; static CFAbsoluteTime cAt; static NSArray *cItems;
    if (cItems && cRoot == root && cGen == gRBGen && CFAbsoluteTimeGetCurrent() - cAt < 2.0) return cItems;
    NSMutableArray *o = [NSMutableArray array]; rbx_collect(root, o, 0); [o removeObjectAtIndex:0];
    cRoot = root; cGen = gRBGen; cAt = CFAbsoluteTimeGetCurrent(); cItems = o; return o;
}
static NSArray *rbx_roleItems(id root, NSString *uuid) {      // items carrying audio with a role of this main role (cached per uuid like rbx_items)
    static __weak id cRoot; static long cGen = -1; static CFAbsoluteTime cAt; static NSMutableDictionary *cBy;
    if (!cBy || cRoot != root || cGen != gRBGen || CFAbsoluteTimeGetCurrent() - cAt > 2.0) { cBy = [NSMutableDictionary dictionary]; cRoot = root; cGen = gRBGen; cAt = CFAbsoluteTimeGetCurrent(); }
    NSArray *hit = cBy[uuid ?: @""]; if (hit) return hit;
    NSMutableArray *o = [NSMutableArray array]; cBy[uuid ?: @""] = o;
    BOOL sub = rbm_parentOf(root, uuid) != nil;
    for (id it in rbx_items(root)) {
        NSString *cn = NSStringFromClass([it class]); if ([cn containsString:@"Gap"] || [cn containsString:@"Transition"]) continue;
        if (!bool0(it, "hasAudio")) continue;
        for (id r in [msg0(it, "roles") copy]) if (sub ? [str(msg0(r, "uuid")) isEqual:uuid] : [mainUUIDOfRole(r) isEqual:uuid]) { [o addObject:it]; break; }
    }
    return o;
}
static NSSet *rbx_roleUIDs(id root, NSString *uuid) {         // every role UID (main, sub) the role's clips use
    NSMutableSet *s = [NSMutableSet set];
    if (rbm_parentOf(root, uuid)) return rbx_roleItems(root, uuid).count ? [NSSet setWithObject:uuid] : s;      // a subrole: just itself
    for (id it in rbx_roleItems(root, uuid)) {
        for (id r in [msg0(it, "roles") copy]) if ([mainUUIDOfRole(r) isEqual:uuid]) { NSString *u = str(msg0(r, "uuid")); if (u) [s addObject:u]; }
        if ([mainUUIDOfClip(it) isEqual:uuid]) { NSString *a = str(msg0(it, "audioRoleIdentifier")); if (a.length) [s addObject:a]; }
    }
    return s;
}
static NSSet *rbx_disabledUIDs(id root) {
    @try {
        Class pr = objc_getClass("FFTimelinePlaybackRoles");
        if (pr && root && [pr respondsToSelector:SEL_("disabledRoleUIDsMapForRootItem:")]) {
            id map = ((id(*)(id,SEL,id))objc_msgSend)(pr, SEL_("disabledRoleUIDsMapForRootItem:"), root);
            if ([map respondsToSelector:@selector(objectForKey:)]) { id d = ((id(*)(id,SEL,id))objc_msgSend)(map, @selector(objectForKey:), @0); if ([d isKindOfClass:[NSSet class]]) return d; }
        }
    } @catch (id e) {}
    id seq = activeSequence();
    if ([seq respondsToSelector:SEL_("roleUIDsForDisabledAVRolesOfType:")]) { id d = ((id(*)(id,SEL,int))objc_msgSend)(seq, SEL_("roleUIDsForDisabledAVRolesOfType:"), 0); if ([d isKindOfClass:[NSSet class]]) return d; }
    return [NSSet set];
}
// v593 (Brian 2026-11-22): M and S work like a compound clip's role components. They act on the strip's ONE mix clip, never on the clips inside:
//   M = FCP's Disable on that mix clip (same as V, one undo step "Disable Clip"); the engine then plays that role / subrole / (Master) the whole mix silent.
//   S = that mix clip in FCP's solo set; rbx_hookSolo below brings the clips it stands for.
// With the mixes hidden, M flips the saved bus's "enabled" flag (saved with the library, no undo step); S falls back to the role's real clips (never mix clips).
// State per strip: 1 = pressed here, 2 = implied (its role or the Master is muted / its role is soloed), shown dimmed.
static void rbsm_setClipOn(id seq, id clip, BOOL on); static BOOL rbsm_busEnabled(id root, NSString *uid);      // RoleBusSubMix.m
static BOOL rbx_setMuted(NSString *uuid, BOOL muted) {
    id root = rbm_root(), seq = activeSequence(); if (!root || !seq || !uuid) return NO;
    id clip = nil;
    NSString *key = seqKeyOf(root);
    if (!rb_muteSnapshot(root) || !rbm_controlTarget(root, uuid, &clip)) return NO;
    if (clip) {
        if (!rb_playback(clip)) return NO;
        rbsm_setClipOn(seq, clip, !muted);
        id current = nil;
        gRBGen++;
        rbRefreshLiveMix();
        return [key isEqual:seqKeyOf(root)] && rbm_controlTarget(root, uuid, &current) && current == clip &&
            [rb_playback(clip) isEqual:@(!muted)];
    }
    if (gEditDepth || !rbs_sync(seqKeyOf(root), seq)) return NO;
    NSMutableDictionary *entry = rbm_entries(root, NO)[uuid];
    if (![entry isKindOfClass:[NSMutableDictionary class]]) return NO;
    NSNumber *old = entry[@"enabled"];
    entry[@"enabled"] = @(!muted);
    if (![rbm_saveRoot(root) isEqual:@"saved"]) {
        entry[@"enabled"] = old;
        rb_log(@"Mute not saved for %@. Previous state retained.", uuid);
        return NO;
    }
    rbm_rebuild();
    return YES;
}
static NSInteger rbx_muteState(id root, NSString *uuid, NSDictionary *snapshot, BOOL *pending) {
    *pending = NO;
    if (!snapshot) return -1;
    NSString *par = rbm_parentOf(root, uuid);
    NSSet *muted = snapshot[@"muted"], *waiting = snapshot[@"pending"];
    *pending = [waiting containsObject:uuid] || [waiting containsObject:kMasterUID] ||
               (par && [waiting containsObject:par]);
    if ([muted containsObject:uuid]) return 1;
    if ([muted containsObject:kMasterUID] || (par && [muted containsObject:par])) return 2;
    return 0;
}
static NSSet *rbx_soloed(void) { id seq = activeSequence(); id s = msg0(seq, "soloedObjects"); return [s isKindOfClass:[NSSet class]] ? s : nil; }
static NSArray *rbx_realItems(id root, NSString *uuid) { NSMutableArray *o = [NSMutableArray array]; for (id it in rbx_roleItems(root, uuid)) if (!isBusClip(it)) [o addObject:it]; return o; }
static NSInteger rbx_soloState(id root, NSString *uuid, NSSet *soloed) {
    if (!soloed.count) return 0;
    id clip = rbm_clipFor(root, uuid);
    if (clip) { if ([soloed containsObject:clip]) return 1; }
    else { NSArray *it = rbx_realItems(root, uuid); if (it.count) { BOOL all = YES; for (id x in it) if (![soloed containsObject:x]) { all = NO; break; } if (all) return 1; } }
    NSString *par = rbm_parentOf(root, uuid); if (par) { id pc = rbm_clipFor(root, par); if (pc && [soloed containsObject:pc]) return 2; }
    return 0;
}
static void rbx_setSolo(NSString *uuid, BOOL on) {
    id root = rbm_root(), seq = activeSequence(); if (!root || !seq) return;
    NSMutableSet *cur = [NSMutableSet setWithSet:rbx_soloed() ?: [NSSet set]];
    id clip = nil;
    if (!rbm_controlTarget(root, uuid, &clip)) return;
    if (clip) { if (on) [cur addObject:clip]; else [cur removeObject:clip]; }      // the solo hook adds / removes the clips this mix stands for
    else { NSArray *items = rbx_realItems(root, uuid); if (!items.count) return; if (on) [cur addObjectsFromArray:items]; else [cur minusSet:[NSSet setWithArray:items]]; }
    ((void(*)(id,SEL,id))objc_msgSend)(seq, SEL_("setSoloedObjects:"), cur.count ? [NSSet setWithSet:cur] : nil);
}
static BOOL rbx_isSoloed(id root, NSString *uuid, NSSet *soloed) { return rbx_soloState(root, uuid, soloed) == 1; }
static BOOL rbx_isMuted(id root, NSSet *uids, NSSet *disabled) { return NO; }      // v593: unused (kept for the probe)

// ---------- effect list ----------
static NSArray *rbx_fxList(void) {      // @[ @{id, name, cat} ] sorted
    static NSArray *cache;
    if (cache) return cache;
    NSMutableArray *o = [NSMutableArray array];
    @try {
        Class ek = objc_getClass("FFEffect"); id ids = ((id(*)(id,SEL))objc_msgSend)((id)ek, SEL_("userVisibleEffectIDs"));
        for (NSString *eid in ids) {
            id ty = ((id(*)(id,SEL,id))objc_msgSend)((id)ek, SEL_("effectTypeForEffectID:"), eid);
            if (![ty isKindOfClass:[NSString class]] || ![ty isEqualToString:@"effect.audio.effect"]) continue;
            id nm = ((id(*)(id,SEL,id))objc_msgSend)((id)ek, SEL_("displayNameForEffectID:"), eid); if (![nm isKindOfClass:[NSString class]]) continue;
            id cat = ((id(*)(id,SEL,id))objc_msgSend)((id)ek, SEL_("categoryForEffectID:"), eid);
            NSString *cs = [cat isKindOfClass:[NSString class]] ? cat : (cat ? [cat description] : @"");
            [o addObject:@{ @"id": eid, @"name": nm, @"cat": cs.length ? cs : @"Other" }];
        }
    } @catch (id e) { rb_log(@"mixer: fx list exception %@", e); }
    [o sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { NSComparisonResult c = [a[@"cat"] compare:b[@"cat"]]; return c ? c : [a[@"name"] compare:b[@"name"]]; }];
    if (o.count) cache = o;
    return o;
}

// ---------- forward decls ----------
@class RBMixerView;
@interface RBMixerCtl : NSObject
+ (instancetype)shared;
- (void)start;
- (void)shutdown;
- (BOOL)mixerOn;
- (void)setMixerOn:(BOOL)on;
- (RBMixerView *)mixerView;
- (void)ensureButtons;
- (void)leaveBeforeNative;
- (void)leaveForWorkspace;
- (void)afterNativeSync:(id)module;
- (void)slowSoon;
- (BOOL)paneAttached;
- (BOOL)wanted;
- (NSString *)host;
- (NSString *)setHost:(NSString *)h;
- (id)paneModule;
- (void)setVertical:(BOOL)v;      // v650: mixer under the viewer (Vertical Layout)
- (BOOL)vertHosted;
@end

// ---------- effects popover ----------
@interface RBMixerFxVC : NSViewController
@property (copy) NSString *uid, *roleName; @property (weak) NSPopover *pop;
- (void)reloadRows;
- (NSPopUpButton *)addPopup;
- (void)expand:(NSUInteger)i;
@end
// ---- v159: friendly units for the generic parameter rows (heuristic from the channel name and range; the channels carry no unit) ----
static NSString *rbx_unitFor(NSString *name, double mn, double mx) {
    NSString *n = [name lowercaseString];
    NSRange b = [n rangeOfString:@"["]; if (b.location != NSNotFound) { NSRange e = [n rangeOfString:@"]" options:0 range:NSMakeRange(b.location, n.length - b.location)]; if (e.location != NSNotFound) { NSString *u = [n substringWithRange:NSMakeRange(b.location + 1, e.location - b.location - 1)]; if ([u isEqual:@"db"]) return @"dB"; if ([u isEqual:@"hz"]) return @"Hz"; if ([u isEqual:@"khz"]) return @"kHz"; if ([u isEqual:@"ms"]) return @"ms"; if ([u isEqual:@"s"]) return @"s"; if ([u isEqual:@"%"]) return @"%"; } }
    if ([n containsString:@"(db)"] || [n hasSuffix:@" db"] || [n containsString:@"gain"] || [n containsString:@"threshold"] || [n containsString:@"make up"] || [n containsString:@"makeup"] || [n containsString:@"ceiling"] || [n containsString:@"output level"] || [n containsString:@"input level"]) return @"dB";
    if ([n containsString:@"freq"] || [n containsString:@"cutoff"] || [n hasSuffix:@" hz"]) return @"Hz";
    if ([n containsString:@"attack"] || [n containsString:@"release"] || [n containsString:@"delay"] || [n containsString:@"decay"] || [n containsString:@"hold"] || [n containsString:@"lookahead"] || [n isEqual:@"time"] || [n hasSuffix:@" time"]) return mx > 10 ? @"ms" : @"s";
    if ([n containsString:@"amount"] || [n containsString:@"mix"] || [n containsString:@"depth"] || [n containsString:@"intensity"] || [n containsString:@"feedback"] || [n containsString:@"wet"] || [n containsString:@"dry"] || [n containsString:@"width"] || [n containsString:@"resonance"] || [n containsString:@"drive"] || [n containsString:@"spread"] || [n containsString:@"balance"]) return (mx <= 1.001 || mx <= 100.001) ? @"%" : @"";
    return @"";
}
static NSString *rbx_fmtParam(double v, NSString *unit, double mx) {
    if ([unit isEqual:@"dB"]) return [NSString stringWithFormat:@"%.1f dB", v];
    if ([unit isEqual:@"Hz"]) return v >= 1000 ? [NSString stringWithFormat:@"%.2f kHz", v / 1000] : [NSString stringWithFormat:@"%.0f Hz", v];
    if ([unit isEqual:@"ms"]) return v < 10 ? [NSString stringWithFormat:@"%.1f ms", v] : [NSString stringWithFormat:@"%.0f ms", v];
    if ([unit isEqual:@"s"]) return [NSString stringWithFormat:@"%.2f s", v];
    if ([unit isEqual:@"%"]) return [NSString stringWithFormat:@"%.0f %%", mx <= 1.001 ? v * 100 : v];
    return [NSString stringWithFormat:@"%.1f", v];
}
// v563: the categorised Add Effect menu (popover pull-down and the fx slot box "+"); title nil = no title item
static NSMenu *rbx_addMenu(NSString *title, id target, SEL action) {
    NSMenu *m = [[NSMenu alloc] init]; if (title) [m addItemWithTitle:title action:nil keyEquivalent:@""];
    NSMutableDictionary *subs = [NSMutableDictionary dictionary]; NSMutableArray *order = [NSMutableArray array];
    for (NSDictionary *e in rbx_fxList()) {
        NSString *c = e[@"cat"]; NSMenu *sm = subs[c];
        if (!sm) { sm = [[NSMenu alloc] initWithTitle:c]; subs[c] = sm; [order addObject:c]; }
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:e[@"name"] action:action keyEquivalent:@""]; it.target = target; it.representedObject = e[@"id"]; [sm addItem:it];
    }
    for (NSString *c in order) { NSMenuItem *p = [[NSMenuItem alloc] initWithTitle:c action:nil keyEquivalent:@""]; p.submenu = subs[c]; [m addItem:p]; }
    return m;
}
@implementation RBMixerFxVC {
    NSView *_rows; NSPopUpButton *_add; NSTextField *_title;
    NSMutableIndexSet *_open; NSMutableDictionary *_pinfo;        // effects whose generic parameter rows are expanded; their parameter lists (for tags)
}
@synthesize pop = _pop;
- (void)loadView {
    NSView *v = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 300, 120)];
    _title = [NSTextField labelWithString:@""]; _title.font = [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold]; [v addSubview:_title];
    _rows = [[NSView alloc] initWithFrame:NSZeroRect]; [v addSubview:_rows];
    _add = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(12, 8, 180, 24) pullsDown:YES]; _add.controlSize = NSControlSizeSmall; _add.font = [NSFont systemFontOfSize:11];
    [self buildAddMenu]; [v addSubview:_add];
    self.view = v;
}
- (NSPopUpButton *)addPopup { return _add; }
- (void)buildAddMenu { _add.menu = rbx_addMenu(@"Add Effect…", self, @selector(addPicked:)); }
- (void)expand:(NSUInteger)i { if (!_open) _open = [NSMutableIndexSet indexSet]; [_open addIndex:i]; [self reloadRows]; }      // v563: open one effect's parameter rows (slot click, effect without its own window)
- (void)addPicked:(NSMenuItem *)it {
    NSString *r = [RBBusModel addEffectID:it.representedObject forRole:_uid]; rb_log(@"mixer: add effect %@ on %@ -> %@", it.representedObject, _roleName, r);
    [self reloadRows];
}
- (void)reloadRows {
    [self view]; _title.stringValue = [NSString stringWithFormat:@"%@ — bus effects", _roleName ?: @""];
    if (!_open) _open = [NSMutableIndexSet indexSet]; _pinfo = [NSMutableDictionary dictionary];
    for (NSView *s in [_rows.subviews copy]) [s removeFromSuperview];
    RBBus *bus = [RBBus busForUID:_uid]; NSArray *fx = bus.effects ?: @[];
    CGFloat rowH = 26, prH = 22, W = 340, y = 0; NSUInteger i = 0;
    if (!fx.count) { NSTextField *e = [NSTextField labelWithString:@"No effects on this bus"]; e.font = [NSFont systemFontOfSize:11]; e.textColor = [NSColor secondaryLabelColor]; e.frame = NSMakeRect(12, 4, 270, 16); [_rows addSubview:e]; y = rowH; }
    for (NSDictionary *d in fx) {
        NSButton *cb = [NSButton checkboxWithTitle:@"" target:self action:@selector(toggled:)]; cb.state = [d[@"enabled"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff; cb.tag = (NSInteger)i;
        cb.frame = NSMakeRect(10, y + 4, 20, 18); [_rows addSubview:cb];
        NSTextField *nm = [NSTextField labelWithString:d[@"name"]]; nm.font = [NSFont systemFontOfSize:12]; nm.frame = NSMakeRect(32, y + 4, W - 32 - 40 - 58, 18); nm.lineBreakMode = NSLineBreakByTruncatingTail; [_rows addSubview:nm];
        NSButton *ed = [NSButton buttonWithTitle:@"Edit…" target:self action:@selector(editPressed:)]; ed.bezelStyle = NSBezelStyleInline; ed.tag = (NSInteger)i; ed.frame = NSMakeRect(W - 36 - 56, y + 3, 52, 20); ed.toolTip = @"Open the effect's controls"; ed.identifier = @"edit"; [_rows addSubview:ed];
        NSButton *rm = [NSButton buttonWithTitle:@"−" target:self action:@selector(removed:)]; rm.bezelStyle = NSBezelStyleInline; rm.tag = (NSInteger)i; rm.frame = NSMakeRect(W - 36, y + 3, 24, 20); rm.toolTip = @"Remove effect"; rm.identifier = @"rm"; [_rows addSubview:rm];
        y += rowH;
        if ([_open containsIndex:i]) {                                           // generic parameter rows (effects without an editor window)
            NSArray *ps = [RBBusModel paramsOfEffectAt:i forRole:_uid] ?: @[]; _pinfo[@(i)] = ps; NSUInteger k = 0;
            { NSDictionary *pr = [RBBusModel presetsOfEffectAt:i forRole:_uid];        // v185: Preset popup (bundle effects): presetChannel + presetChanged: = FCP's inspector path
              if (pr) { NSTextField *lb = [NSTextField labelWithString:@"Preset"]; lb.font = [NSFont systemFontOfSize:11]; lb.textColor = [NSColor secondaryLabelColor]; lb.frame = NSMakeRect(32, y + 3, 104, 16); [_rows addSubview:lb];
                NSPopUpButton *pu = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(138, y, W - 138 - 12, 22) pullsDown:NO]; pu.controlSize = NSControlSizeSmall; pu.font = [NSFont systemFontOfSize:11];
                for (id st in pr[@"names"]) [pu addItemWithTitle:[st description]];
                NSInteger sel = [pr[@"active"] integerValue]; if (sel >= 0 && sel < pu.numberOfItems) [pu selectItemAtIndex:sel];
                pu.tag = (NSInteger)i; pu.target = self; pu.action = @selector(presetPicked:); pu.identifier = @"preset"; [_rows addSubview:pu]; y += prH; } }
            if (!ps.count) { NSTextField *e = [NSTextField labelWithString:@"No adjustable parameters"]; e.font = [NSFont systemFontOfSize:11]; e.textColor = [NSColor secondaryLabelColor]; e.frame = NSMakeRect(32, y + 2, 270, 16); [_rows addSubview:e]; y += prH; }
            for (NSDictionary *p in ps) {
                NSInteger tag = (NSInteger)((i << 8) | k); NSString *kind = p[@"kind"];
                NSTextField *lb = [NSTextField labelWithString:p[@"name"]]; lb.font = [NSFont systemFontOfSize:11]; lb.textColor = [NSColor secondaryLabelColor]; lb.lineBreakMode = NSLineBreakByTruncatingTail;
                if ([kind isEqual:@"d"]) {
                    lb.frame = NSMakeRect(32, y + 3, 104, 16); [_rows addSubview:lb];
                    NSSlider *sl = [NSSlider sliderWithValue:[p[@"value"] doubleValue] minValue:[p[@"min"] doubleValue] maxValue:[p[@"max"] doubleValue] target:self action:@selector(paramMoved:)]; sl.controlSize = NSControlSizeSmall; sl.continuous = YES; sl.tag = tag; sl.frame = NSMakeRect(138, y + 2, W - 138 - 82, 18); [_rows addSubview:sl];
                    NSString *un = rbx_unitFor(p[@"name"], [p[@"min"] doubleValue], [p[@"max"] doubleValue]); NSTextField *vl = [NSTextField labelWithString:rbx_fmtParam([p[@"value"] doubleValue], un, [p[@"max"] doubleValue])]; vl.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular]; vl.alignment = NSTextAlignmentRight; vl.tag = tag + 0x100000; vl.frame = NSMakeRect(W - 78, y + 3, 66, 16); [_rows addSubview:vl];
                } else if ([kind isEqual:@"b"]) {
                    NSButton *c2 = [NSButton checkboxWithTitle:p[@"name"] target:self action:@selector(paramMoved:)]; c2.font = [NSFont systemFontOfSize:11]; c2.state = [p[@"value"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff; c2.tag = tag; c2.frame = NSMakeRect(32, y + 2, W - 44, 18); [_rows addSubview:c2];
                } else {
                    lb.frame = NSMakeRect(32, y + 3, 104, 16); [_rows addSubview:lb];
                    NSPopUpButton *pu = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(138, y, W - 138 - 12, 22) pullsDown:NO]; pu.controlSize = NSControlSizeSmall; pu.font = [NSFont systemFontOfSize:11];
                    for (id st in p[@"strings"]) [pu addItemWithTitle:[st description]];
                    NSInteger sel = (NSInteger)[p[@"value"] intValue]; if (sel >= 0 && sel < pu.numberOfItems) [pu selectItemAtIndex:sel];
                    pu.tag = tag; pu.target = self; pu.action = @selector(paramMoved:); [_rows addSubview:pu];
                }
                y += prH; k++;
            }
            y += 4;
        }
        i++;
    }
    // PAD: extra inset on every side; the macOS 26 popover's large rounded corners clipped content laid out at x=10 (Brian, 2026-11-17)
    const CGFloat PAD = 14, VW = W + 2 * PAD;
    CGFloat H = PAD + 12 + 18 + 6 + y + 8 + 24 + 10 + PAD;
    self.view.frame = NSMakeRect(0, 0, VW, H);
    // non-flipped: bottom-up. add popup at the bottom, rows above it, title on top
    _add.frame = NSMakeRect(PAD + 12, PAD + 10, 180, 24);
    _rows.frame = NSMakeRect(PAD, PAD + 10 + 24 + 8, W, y);
    for (NSView *s in _rows.subviews) { NSRect f = s.frame; f.origin.y = y - f.origin.y - f.size.height - 0; s.frame = f; }   // flip row layout (built top-down)
    _title.frame = NSMakeRect(PAD + 12, H - PAD - 12 - 16, W - 24, 16);
    self.preferredContentSize = NSMakeSize(VW, H); if (_pop) _pop.contentSize = NSMakeSize(VW, H);
}
- (void)editPressed:(NSButton *)b {
    NSUInteger i = (NSUInteger)b.tag; NSString *r = [RBBusModel openEffectAt:i forRole:_uid]; rb_log(@"mixer: edit effect %lu on %@ -> %@", (unsigned long)i, _roleName, r);
    if ([r hasPrefix:@"no-window"]) { if ([_open containsIndex:i]) [_open removeIndex:i]; else [_open addIndex:i]; [self reloadRows]; }
}
- (void)paramMoved:(NSControl *)c {
    NSInteger tag = c.tag; NSUInteger i = (NSUInteger)(tag >> 8), k = (NSUInteger)(tag & 0xff); NSArray *ps = _pinfo[@(i)]; if (k >= ps.count) return;
    NSDictionary *p = ps[k]; double v = 0;
    if ([c isKindOfClass:[NSPopUpButton class]]) v = (double)[(NSPopUpButton *)c indexOfSelectedItem];
    else if ([c isKindOfClass:[NSButton class]]) v = [(NSButton *)c state] == NSControlStateValueOn ? 1 : 0;
    else v = c.doubleValue;
    [RBBusModel setParam:p[@"name"] toValue:v effectAt:i forRole:_uid];
    NSTextField *vl = [self.view viewWithTag:tag + 0x100000]; if ([vl isKindOfClass:[NSTextField class]]) vl.stringValue = rbx_fmtParam(v, rbx_unitFor(p[@"name"], [p[@"min"] doubleValue], [p[@"max"] doubleValue]), [p[@"max"] doubleValue]);
}
- (void)presetPicked:(NSPopUpButton *)b { NSString *r = [RBBusModel setPreset:b.indexOfSelectedItem effectAt:(NSUInteger)b.tag forRole:_uid]; rb_log(@"mixer: preset %ld on effect %ld of %@ -> %@", (long)b.indexOfSelectedItem, (long)b.tag, _roleName, r); [self reloadRows]; }
- (void)toggled:(NSButton *)b { [RBBusModel setEffectAt:(NSUInteger)b.tag enabled:b.state == NSControlStateValueOn forRole:_uid]; [self reloadRows]; }
- (void)removed:(NSButton *)b { [RBBusModel removeEffectAt:(NSUInteger)b.tag forRole:_uid]; [self reloadRows]; }
@end

// ---------- one strip (v537: "Compact" design, mixer-ui-spec.md) ----------
// A strip view is only the dark CONTENT (48 px wide). The thick role-colour frames, the role's top bar over its subroles and
// the thin group outline are drawn by RBMixerDoc around the strip views.
static const CGFloat kRBXStripW = 48, kRBXBorder = 9, kRBXKidGap = 4, kRBXKidTop = 6, kRBXGroupGap = 10;
typedef struct { NSRect frame, header, disc, fxPanel, fx, panPanel, knob, dbPanel, clip, fpanel, track, lr, btnPanel, mute, solo, arm, name, tri, peak, plate; } RBXGeom;
static const double kRBXMeterTop = 6, kRBXMeterBot = 4;
// v563 Logic A strip (72 wide): fx slot box 64x92, pan knob 30, readouts (dB | peak), fader + meter (rest of the height), M S rec, name plate 26
static const CGFloat kRBXStripWA = 72, kRBXGapA = 3, kRBXBarHA = 18, kRBXFixedA = 246, kRBXMinMeterA = 100;      // v617: +12 for the L / R row under the meter
// v650 vertical layout (mixer under the viewer): tier 0 full, 1 medium, 2 short, 3 horizontal, 4 collapsed. Tier is chosen from the mixer height by RBMixerView layoutAll.
static BOOL gRBXVert; static int gRBXTier; static CGFloat gRBXVSy, gRBXVH; static double gRBXMixHOverride;      // gRBXMixHOverride: bridge test override of the mixer height (0 = FCP's rule)
static NSString *const kRBXVertKey = @"RBMixerVertical";
static BOOL rbx_vertWanted(void) { return [[NSUserDefaults standardUserDefaults] boolForKey:kRBXVertKey]; }
static __weak NSView *gVPcv; static NSRect gVFull, gVApplied; static NSSize gVParentSz; static BOOL gVBusy; static id gVObs1, gVObs2; static __weak id gVModule;
static double rbx_vThick(NSView *pcv); static void rbx_vApply(void);
// v652: Final Cut's own Scopes limits (PEPlayerContainerModule splitView:constrainMin/Max…, measured 2026-12-06): picture >= 200 px, Scopes pane >= 50 - divider = 48 px.
// The mixer uses the same: >= 48 px; the viewer above it keeps 200 px, plus 50 px when Scopes are open in it too.
static const double kRBXVMixMin = 48, kRBXVPicMin = 200, kRBXVScopesMin = 50;
static double rbx_vPicMin(NSView *pcv) { return kRBXVPicMin + (pcv.subviews.count > 1 ? kRBXVScopesMin : 0); }
static NSString *const kRBXVPropKey = @"RBMixerVertProp";      // v651: own lower-pane proportion, set by dragging the mixer's top edge (none = FCP's Scopes proportion)
static int rbx_vtier(void) { return gRBXVert && rbx_A() ? gRBXTier : 0; }
// v617: Master strip side (Splices > Role Bus > Master Strip on Right) and width (drag its inner edge, double-click = 72), both remembered
static NSString *const kRBXMasterWKey = @"RBMixerMasterWidth", *const kRBXMasterRightKey = @"RBMixerMasterRight";
static CGFloat rbx_masterW(void) { double w = [[NSUserDefaults standardUserDefaults] doubleForKey:kRBXMasterWKey]; if (!isfinite(w) || w < 72) w = 72; return round(MIN(300, w)); }
static const CGFloat kRBXDivGap = 5;      // Master | strips: gap on each side of the divider line
static BOOL rbx_masterRight(void) { return [[NSUserDefaults standardUserDefaults] boolForKey:kRBXMasterRightKey]; }
// v617: meter layout inside a strip's meter panel (inner width). 64 = today's narrow meter; a wider Master moves toward Final Cut's wide meter:
// bigger labels, wide channel wells, an open gap between them and a right margin
typedef struct { CGFloat t, labX, labW, labF, wx0, wx1, ww, gap; } RBXMeterLay;
static RBXMeterLay rbx_meterLay(CGFloat inner) {
    RBXMeterLay L; L.t = MAX(0, MIN(1, (inner - 64) / 160)); L.labX = 21; L.labW = 17 + round(9 * L.t); L.labF = 9 + 3 * L.t;
    L.wx0 = L.labX + L.labW + 2; CGFloat avail = inner - L.wx0, rightM = round(avail * 0.09 * L.t);
    L.gap = MAX(2, round(avail * 0.16 * L.t)); L.ww = floor((avail - L.gap - rightM) / 2); L.wx1 = L.wx0 + L.ww + L.gap; return L;
}
static RBXGeom rbx_geomT(NSRect b, BOOL master, int tier) {      // v650: strips of the under-the-viewer layout (board BelowViewer-board.dc.html); missing parts stay NSZeroRect
    RBXGeom g; memset(&g, 0, sizeof g); CGFloat W = b.size.width, H = b.size.height, in = W - 8; g.frame = b;
    if (tier >= 3) { g.plate = b; return g; }      // horizontal row: the whole strip is the name plate with level bars under the name
    if (tier == 1) {
        CGFloat bw = floor((in - 4) / 3), by = H - 22 - 4 - 18;
        g.fx = NSMakeRect(4, 5, in, 18); g.fxPanel = g.fx;
        g.knob = NSMakeRect(round((W - 26) / 2), 26, 26, 26); g.panPanel = g.knob;
        g.dbPanel = NSMakeRect(4, 55, in, 16);
        g.fpanel = NSMakeRect(4, 75, in, MAX(60, by - 4 - 75)); g.track = g.fpanel;
        g.mute = NSMakeRect(4, by, bw, 18); g.solo = NSMakeRect(4 + bw + 2, by, bw, 18); g.arm = NSMakeRect(4 + 2 * (bw + 2), by, bw, 18);
        if (master) g.solo = NSZeroRect;
        g.btnPanel = NSMakeRect(0, by, W, 18); g.plate = NSMakeRect(0, H - 22, W, 22);
    } else {
        g.fpanel = NSMakeRect(4, 4, in, MAX(60, H - 25)); g.track = g.fpanel; g.plate = NSMakeRect(0, H - 18, W, 18);
    }
    return g;
}
static RBXGeom rbx_geomA(NSRect b, BOOL master) {
    if (rbx_vtier() >= 1) return rbx_geomT(b, master, rbx_vtier());
    RBXGeom g; memset(&g, 0, sizeof g); CGFloat W = b.size.width, H = b.size.height;
    g.frame = b;
    CGFloat in = W - 8, bw = floor((in - 4) / 3);      // v617: everything follows the strip width (the Master can be widened)
    g.fx = NSMakeRect(4, 5, in, 92); g.fxPanel = g.fx;
    g.knob = NSMakeRect(round((W - 30) / 2), 102, 30, 30); g.panPanel = g.knob;
    g.dbPanel = NSMakeRect(4, 137, in, 16); g.peak = NSMakeRect(4, 157, in, 14);      // v611: dB across the strip, FCP's two peak boxes (L, R) in their own row
    g.plate = NSMakeRect(0, H - 26, W, 26);
    CGFloat by = H - 26 - 5 - 22;
    g.mute = NSMakeRect(4, by, bw, 22); g.solo = NSMakeRect(4 + bw + 2, by, bw, 22); g.arm = NSMakeRect(4 + 2 * (bw + 2), by, bw, 22);
    if (master) g.solo = NSZeroRect;
    g.btnPanel = NSMakeRect(0, by, W, 22);
    g.fpanel = NSMakeRect(4, 176, in, MAX(gRBXVert ? 80 : kRBXMinMeterA, by - 5 - 176 - 12)); g.track = g.fpanel;
    g.lr = NSMakeRect(4, NSMaxY(g.fpanel) + 1, in, 11);      // v617: L / R under the meter, like Final Cut
    return g;
}
static RBXGeom rbx_geom(NSRect b, BOOL master, BOOL header) {
    RBXGeom g; memset(&g, 0, sizeof g); CGFloat W = b.size.width, H = b.size.height, gap = 5, y = 4;
    g.frame = b;
    if (header) { g.header = NSMakeRect(0, 0, W, 18); g.disc = NSMakeRect(W - 22, 0, 22, 18); y = 18 + gap; }      // v542: role-colour band with the subrole disclosure triangle
    if (!master) g.fx = NSMakeRect(round((W - 40) / 2), y, 40, 26);
    g.fxPanel = g.fx; y += (master ? 30 : 26) + gap;
    g.knob = NSMakeRect(round((W - 34) / 2), y, 34, 32); g.panPanel = g.knob; y += 32 + gap;
    g.dbPanel = NSMakeRect(round((W - 44) / 2), y, 44, 14); y += 14 + gap;
    if (master) { g.clip = NSMakeRect(round((W - 44) / 2), y, 44, 4); y += 4 + gap; }
    CGFloat yb = H - 2;
    g.name = NSMakeRect(0, yb - 11, W, 11); yb -= 11 + gap;
    g.arm = NSMakeRect(round((W - 40) / 2), yb - 24, 40, 24); yb -= 24 + gap;
    if (!master) { g.solo = NSMakeRect(g.arm.origin.x, yb - 24, 40, 24); yb -= 24 + gap; }
    g.mute = NSMakeRect(g.arm.origin.x, yb - 24, 40, 24); yb -= 24 + gap;
    g.lr = NSMakeRect(0, yb - 9, W, 9);
    g.btnPanel = NSMakeRect(0, g.mute.origin.y, W, NSMaxY(g.arm) - g.mute.origin.y);
    CGFloat mb = g.lr.origin.y - 1;
    g.fpanel = NSMakeRect(0, y, W, MAX(30, mb - y));
    g.track = NSMakeRect(0, y + kRBXMeterTop, W, MAX(10, g.fpanel.size.height - kRBXMeterTop - kRBXMeterBot));
    return g;
}
// meter / fader scale of the design board: piecewise linear, +6 dB at the top, -60 dB at the bottom (fraction from the top)
static const double kRBXScale[8][2] = { {6, 0}, {0, 0.15}, {-6, 0.29}, {-12, 0.43}, {-20, 0.57}, {-30, 0.71}, {-40, 0.84}, {-60, 1} };
static double rbx_bfrac(double d) {
    if (!isfinite(d) || d <= -60) return 1; if (d >= 6) return 0;
    for (int i = 0; i < 7; i++) { double a0 = kRBXScale[i][0], a1 = kRBXScale[i][1], b0 = kRBXScale[i + 1][0], b1 = kRBXScale[i + 1][1]; if (d <= a0 && d >= b0) return a1 + (a0 - d) / (a0 - b0) * (b1 - a1); }
    return 1;
}
static double rbx_bdb(double f) {
    if (!isfinite(f)) return 0; if (f <= 0) return 6; if (f >= 1) return -60;
    for (int i = 0; i < 7; i++) { double a0 = kRBXScale[i][0], a1 = kRBXScale[i][1], b0 = kRBXScale[i + 1][0], b1 = kRBXScale[i + 1][1]; if (f >= a1 && f <= b1) return a0 + (f - a1) / (b1 - a1) * (b0 - a0); }
    return -60;
}
static NSColor *rbx_lit(NSColor *c) {       // bright version of a role colour (lit buttons): #2a52c4 -> about #4a9bff
    NSColor *s = [c colorUsingColorSpace:[NSColorSpace sRGBColorSpace]] ?: c; CGFloat h = 0, sa = 0, br = 0, al = 1; [s getHue:&h saturation:&sa brightness:&br alpha:&al];
    if (sa < 0.12) return rbx_rgb(158, 163, 173, 1);
    return [NSColor colorWithHue:h saturation:MIN(sa, 0.72) brightness:1.0 alpha:1];
}

static __weak id gRBXMixView;      // v611: the mixer view (plate clicks pin the selection highlight)
// v641 (Brian 2026-11-29): the mixer and the role mixes are decoupled. Command-8 only opens / closes the mixer. With the mixes hidden the mixer
// shows live meters and the settings; faders, pan, dB, effect slots and M/S/rec are dimmed. Clicking one shows the mixes first (Show Role Mixes) and
// then does what was clicked, so a hidden, plugin-owned bus copy is never edited. A "Show Role Mixes to edit" line sits at the top.
static double gRBXHoldT;      // > 0: a click just showed the mixes; keep the strip layout (line at the top, strips) until that gesture / popover / menu is over
static BOOL rbx_hiddenNow(void) { id root = rbm_root(); return root && !findBusClips(root).count; }
static BOOL rbx_reveal(id root, NSString *key, NSString *uid, NSString *what) {
    if (!gEnabled || !root || root != rbm_root() || ![key isEqual:seqKeyOf(root)]) return NO;
    BOOL hidden = rbx_hiddenNow();
    if ((hidden || !uid) && rb_showBlocked(root)) return NO;
    if (hidden) {
        gRBXHoldT = CFAbsoluteTimeGetCurrent();
        NSString *result = doShowUser();
        gRBGen++; gRBXHoldT = CFAbsoluteTimeGetCurrent();
        rb_log(@"dim: %@ -> %@", what, result);
        if (![result hasPrefix:@"shown:"] || root != rbm_root() || ![key isEqual:seqKeyOf(root)] ||
            rb_showBlocked(root) || rb_restorePending(root)) return NO;
        if (gRBXMixView) ((void(*)(id,SEL))objc_msgSend)(gRBXMixView, @selector(refreshSlow));
    }
    id clip = nil;
    if (uid && (!rbm_controlTarget(root, uid, &clip) || !clip)) return NO;
    return gEnabled && root == rbm_root() && [key isEqual:seqKeyOf(root)] && !rbx_hiddenNow();
}
static id rbx_levelOwner(id root, NSString *key, NSString *uid) {
    id clip = nil;
    if (!gEnabled || !root || root != rbm_root() || ![key isEqual:seqKeyOf(root)] ||
        !rbm_controlTarget(root, uid, &clip) || ![key isEqual:seqKeyOf(root)]) return nil;
    return clip;
}
// A marked clip can still supply the strip's reading after rejecting a gesture.
// Resolve it from the current routing scan, never the display cache or another project.
static NSNumber *rbx_currentLevel(id root, NSString *key, NSString *uid, id expected) {
    @try {
        if (!root || root != rbm_root() || ![key isEqual:seqKeyOf(root)] || !uid.length) return nil;
        id clip = rb_routingClips(root)[uid];
        if (!clip || (expected && clip != expected) || msg0(clip, "sequence") != activeSequence()) return nil;
        id channel = rbm_levelCh(msg0(clip, "localAudioEffects"));
        SEL read = SEL_("curveDoubleValueAtTime:");
        if (![channel respondsToSelector:read]) return nil;
        double gain = ((double(*)(id,SEL,CMTime))objc_msgSend)(channel, read, rbm_t(rbx_now()));
        if (!isfinite(gain) || root != rbm_root() || ![key isEqual:seqKeyOf(root)]) return nil;
        return @(rbm_dB(gain));
    } @catch (id e) { return nil; }
}
// Called inside the gesture group. A refusal must never reach the render callback.
static BOOL rbx_liveLevel(id root, NSString *key, NSString *uid, id clip, double dB,
                          double current, double initial, NSString *trimKey) {
    if (clip && isfinite(dB) && gEditDepth && clip == rbx_levelOwner(root, key, uid) &&
        [[RBBusModel faderSetDB:dB currentDB:current forRole:uid] isEqual:@"edit pending"] &&
        clip == rbx_levelOwner(root, key, uid)) {
        if (trimKey) rbm_trimSet(uid, pow(10, (dB - initial) / 20.0));
        return YES;
    }
    rbm_trimClearKey(trimKey);
    return NO;
}
static BOOL rbx_ensureShown(NSString *uid, NSString *what) {
    id root = rbm_root();
    return rbx_reveal(root, seqKeyOf(root), uid, what);
}
@interface RBMixerStrip : NSView <NSViewToolTipOwner>
@property (nonatomic) BOOL dim;      // v641: role mixes hidden
- (BOOL)busy; - (void)finishEdits;
@property (copy) NSString *uid, *roleName; @property (strong) NSColor *color;
@property (strong) RBBus *bus;
@property double levelDB, pan; @property (readonly) BOOL panDragging; @property BOOL muted, soloed, fxActive, hover, isMaster, isSub, playing, muteImp, soloImp;
@property BOOL mutePending, muteUnknown, muteNative;
@property BOOL hasKids, kidsOpen;      // v542: role with subrole strips: header band + disclosure triangle
@property (copy) void (^onDisclose)(NSString *uid);
@property NSInteger fxState;      // 0 no effects, 1 at least one effect on, 2 effects present but all bypassed
@property (copy) NSString *fxTip;
@property (copy) NSString *parentUID, *shortName;
@property (nonatomic, copy) NSArray *fxList;      // v563: @[ @{n, on} ] in stack order (fx slot box)
@property NSRect barRect;              // v563: the role's "▾ Dialogue" bar in the doc's coordinates (A, roles with subroles)
@property (nonatomic) NSInteger selState;   // v611: 1 = bus of the selected timeline clip (or a clicked name plate), 2 = its parent role
- (void)tickMeter;
- (void)refreshValues:(double)t;
- (NSRect)rectFor:(NSString *)control;       // in this view's coordinates
- (RBXGeom)geom;
- (double)yForDB:(double)dB geom:(RBXGeom)g;
- (double)thumbAlpha;
- (void)setMeterHover:(BOOL)h; - (void)dropStaleHover;
- (void)closePopover;
- (NSPopover *)popover;
- (NSArray *)slotItems;
- (double)heldPeak;
- (void)resetPeak;
- (NSMenu *)openAddMenu;
- (void)addFxPicked:(NSMenuItem *)it;
- (void)toggleSlot:(NSInteger)k;
@end

@implementation RBMixerStrip {
    RBBall _bl, _br; BOOL _dragging, _panDrag, _meterHover; NSTimeInterval _lastDownT; NSPoint _lastDownP; double _grab, _panY0, _pan0; NSTextField *_field; NSPopover *_pop;
    double _lastL, _lastR; double _thumbA; id _fade; CFAbsoluteTime _fadeT; CFAbsoluteTime _clipT; BOOL _wasPlaying;
    double _dB0, _virtY, _lastPY; BOOL _trim, _pendJump, _scrollEdit, _handPushed; NSPoint _pendP;      // v551 fader feel
    __weak id _levelRoot, _fieldRoot, _levelClip, _fieldClip;
    NSString *_levelKey, *_levelUID, *_trimKey, *_fieldKey, *_fieldUID;
    BOOL _levelEditing;
    double _pk; NSString *_pkShown; NSMenu *_addMenu;      // v563: held peak (linear, click resets), the open "+" menu
    double _pkL, _pkR, _vL, _vR, _hL, _hR; CFAbsoluteTime _htL, _htR, _lastTick;      // v611 (style A, FCP meters): per-channel held peaks (linear), shown level + peak-hold line (dB)
}
- (void)setDim:(BOOL)d { if (d == _dim) return; _dim = d; self.needsDisplay = YES; [self.window invalidateCursorRectsForView:self]; }
- (BOOL)busy { return _dragging || _panDrag || _pendJump || _scrollEdit || _field || _addMenu || _pop.shown; }
- (void)finishEdits { [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(applyPendingJump) object:nil]; _pendJump = NO; [self endScrollEdit]; [self endLevelEdit]; [self cancelField]; [self closePopover]; }
- (void)drawDim {      // everything but the meter and the peak boxes fades toward the strip colour (values stay readable)
    if (!_dim) return; RBXGeom g = [self geom]; BOOL A = rbx_A(); CGFloat bg = A ? 30 : 31;
    [rbx_rgb(bg, bg, A ? 30 : 31, 0.62) setFill];
    NSRectFillUsingOperation(NSInsetRect(g.fx, -1, -1), NSCompositingOperationSourceOver); NSRectFillUsingOperation(NSInsetRect(g.knob, -1, -1), NSCompositingOperationSourceOver);
    NSRectFillUsingOperation(NSInsetRect(g.btnPanel, A ? 3 : 0, -1), NSCompositingOperationSourceOver);
    if (!A) return;
    [rbx_rgb(30, 30, 30, 0.45) setFill]; NSRectFillUsingOperation(g.dbPanel, NSCompositingOperationSourceOver);
    double fy = round([self yForDB:MAX(-200, MIN(6, _levelDB)) geom:g]); [rbx_rgb(31, 31, 31, 0.62) setFill]; NSRectFillUsingOperation(NSMakeRect(g.fpanel.origin.x - 1, fy - 18, 22, 38), NSCompositingOperationSourceOver);
}
- (void)setSelState:(NSInteger)s { if (s == _selState) return; _selState = s; self.needsDisplay = YES; }
- (instancetype)initWithFrame:(NSRect)f { if ((self = [super initWithFrame:f])) { _vL = _vR = _hL = _hR = -200; } return self; }      // v611: a new strip starts silent (not at 0 dB)
- (BOOL)isFlipped { return YES; }
- (BOOL)isOpaque { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (BOOL)mouseDownCanMoveWindow { return NO; }
- (NSPopover *)popover { return _pop; }
- (RBXGeom)geom { return rbx_A() ? rbx_geomA(self.bounds, _isMaster) : rbx_geom(self.bounds, _isMaster, NO); }
- (double)heldPeak { return _pk; }
- (void)resetPeak { _pk = 0; _pkL = 0; _pkR = 0; _pkShown = nil; [self setNeedsDisplayInRect:[self geom].peak]; }      // v546: no header band (the triangle sits in the frame, drawn by RBMixerDoc)
- (double)thumbAlpha { return _thumbA; }
- (double)yForDB:(double)dB geom:(RBXGeom)g { return g.track.origin.y + (rbx_A() ? rbx_afrac(dB) : rbx_bfrac(dB)) * g.track.size.height; }
- (double)dBForY:(double)y geom:(RBXGeom)g {
    if (g.track.size.height <= 1 || !isfinite(y)) return _levelDB;
    double f = (y - g.track.origin.y) / g.track.size.height; if (f >= 0.999) return -100;      // the very bottom = -inf
    return rbx_A() ? rbx_adb(MAX(0, f)) : rbx_bdb(MAX(0, f));
}
- (NSRect)rectFor:(NSString *)c {
    RBXGeom g = [self geom];
    if ([c isEqual:@"fx"]) return g.fx; if ([c isEqual:@"pan"]) return g.knob; if ([c isEqual:@"db"]) return g.dbPanel;
    if ([c isEqual:@"mute"]) return g.mute; if ([c isEqual:@"solo"]) return g.solo; if ([c isEqual:@"arm"]) return g.arm;
    if ([c isEqual:@"meter"]) return g.fpanel;
    if ([c isEqual:@"peak"]) return g.peak; if ([c isEqual:@"plate"]) return g.plate;
    if (rbx_A() && [c hasPrefix:@"slot"]) { NSInteger want = [c isEqual:@"slotadd"] ? -2 : [c isEqual:@"slotmore"] ? -3 : [[c substringFromIndex:4] integerValue]; for (NSDictionary *d in [self slotItems]) if ([d[@"k"] integerValue] == want) return [d[@"r"] rectValue]; return NSZeroRect; }
    if (rbx_A() && [c isEqual:@"disc"]) return self.superview && !NSIsEmptyRect(_barRect) ? [self convertRect:_barRect fromView:self.superview] : NSZeroRect;
    if ([c isEqual:@"disc"] && self.superview) { NSRect rb = NSInsetRect(self.frame, -kRBXBorder, -kRBXBorder); return [self convertRect:NSMakeRect(NSMaxX(rb) - kRBXBorder / 2 - 9, NSMinY(rb), 18, kRBXBorder) fromView:self.superview]; }
    if ([c isEqual:@"fader"]) { double y = [self yForDB:_levelDB geom:g]; return NSMakeRect(g.track.origin.x, y - 3, g.track.size.width, 6); }
    return NSZeroRect;
}
- (void)tickMeter {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (_playing != _wasPlaying) { _wasPlaying = _playing; self.needsDisplay = YES; }
    if (rbx_A()) {      // v611: Final Cut's meter: bars jump up at once and fall ~26 dB/s, peak-hold line waits 1.5 s then falls ~18 dB/s; stopped = frozen
        if (!_playing) { _lastTick = 0; return; }
        double dt = _lastTick > 0 ? MIN(0.1, MAX(0, now - _lastTick)) : 0; _lastTick = now;
        double pl = _bus.meterPeakL, pr = _bus.meterPeakR; if (!isfinite(pl)) pl = 0; if (!isfinite(pr)) pr = 0;
        double in[2] = { rbx_linDB(pl), rbx_linDB(pr) }, *v[2] = { &_vL, &_vR }, *h[2] = { &_hL, &_hR }; CFAbsoluteTime *ht[2] = { &_htL, &_htR };
        BOOL moved = NO;
        for (int ch = 0; ch < 2; ch++) {
            double o = *v[ch], oh = *h[ch];
            *v[ch] = in[ch] >= *v[ch] ? in[ch] : MAX(in[ch], MAX(-200, *v[ch] - 26 * dt));
            if (*v[ch] >= *h[ch]) { *h[ch] = *v[ch]; *ht[ch] = now; }
            else if (now - *ht[ch] > 1.5) *h[ch] = MAX(*v[ch], *h[ch] - 18 * dt);
            if (fabs(*v[ch] - o) > 0.05 || fabs(*h[ch] - oh) > 0.05) moved = YES;
        }
        if (moved) { NSRect fp = [self geom].fpanel; [self setNeedsDisplayInRect:NSIsEmptyRect(fp) ? self.bounds : NSInsetRect(fp, 0, -2)]; }
        if (pl > _pkL) _pkL = pl; if (pr > _pkR) _pkR = pr; _pk = MAX(_pkL, _pkR);
        NSString *t = [NSString stringWithFormat:@"%@|%@", rbx_pkTextA(_pkL), rbx_pkTextA(_pkR)]; if (![t isEqualToString:_pkShown]) { _pkShown = t; [self setNeedsDisplayInRect:[self geom].peak]; }
        return;
    }
    if (!_playing) return;      // stopped: Master (and the compact style) freeze at the last level = FCP's stopped look
    double pl = _playing ? _bus.meterPeakL : 0, pr = _playing ? _bus.meterPeakR : 0;      // v585: role/subrole strips fall like Logic when stopped; peak readout keeps its value
    if (!_playing && _bl.v <= 0.0005 && _br.v <= 0.0005) return;
    rbBallUpdate(&_bl, pl, now); rbBallUpdate(&_br, pr, now);
    if (_isMaster && MAX(pl, pr) >= 0.999) _clipT = now;
    if (fabs(_bl.v - _lastL) > 0.002 || fabs(_br.v - _lastR) > 0.002 || (_isMaster && _clipT > 0)) { _lastL = _bl.v; _lastR = _br.v; [self setNeedsDisplayInRect:NSInsetRect([self geom].fpanel, 0, -20)]; }
    if (rbx_A()) {      // held peak readout (Logic: holds until clicked)
        double pk = MAX(pl, pr); if (isfinite(pk) && pk > _pk) _pk = pk;
        NSString *t = rbx_pkTextA(_pk); if (![t isEqualToString:_pkShown]) { _pkShown = t; [self setNeedsDisplayInRect:[self geom].peak]; }
    }
}
- (void)refreshValues:(double)t {
    double l = [_bus levelDBAtSeconds:t];
    if (fabs(l - _levelDB) > 0.001 && !_dragging && !_scrollEdit) { _levelDB = l; self.needsDisplay = YES; [self levelMoved]; }
}
static double rbx_meterFrac(double lin) { if (lin <= 0.0005) return 0; double dB = 20 * log10(lin); if (dB < -70) return 0; return MIN(1, rbl2_dB2f(MIN(dB, 12))); }      // roles-index rows
static double rbx_linDB(double lin) { return lin <= 0.0005 ? -200 : 20 * log10(lin); }

// v563: fx slot box content: up to 3 slots, more than 3 effects = 2 slots + "N more"; the "+" row follows the last slot
- (NSArray *)slotItems {
    int vt = rbx_vtier(); if (vt >= 2) return @[];
    if (vt == 1) {      // v650 medium: one row of effect chiclets in the 64 x 18 box, "+" at the end
        RBXGeom g = [self geom]; NSUInteger n = MIN(_fxList.count, 8); NSMutableArray *o = [NSMutableArray array];
        CGFloat x0 = g.fx.origin.x + 3, y0 = g.fx.origin.y + 3, cw = n ? MAX(3, MIN(14, floor((g.fx.size.width - 6 - 12 - 2.0 * n) / n))) : 0;
        for (NSUInteger i = 0; i < n; i++) [o addObject:@{ @"r": [NSValue valueWithRect:NSMakeRect(x0 + i * (cw + 2), y0, cw, 12)], @"k": @(i) }];
        [o addObject:@{ @"r": [NSValue valueWithRect:NSMakeRect(MIN(x0 + n * (cw + 2), NSMaxX(g.fx) - 13), y0, 10, 12)], @"k": @(-2) }];
        return o;
    }
    RBXGeom g = [self geom]; NSRect in = NSInsetRect(g.fx, 4, 4); CGFloat y = in.origin.y; NSUInteger n = _fxList.count, show = n <= 3 ? n : 2;
    NSMutableArray *o = [NSMutableArray array];
    for (NSUInteger i = 0; i < show; i++) { [o addObject:@{ @"r": [NSValue valueWithRect:NSMakeRect(in.origin.x, y, in.size.width, 18)], @"k": @(i) }]; y += 20; }
    if (n > 3) { [o addObject:@{ @"r": [NSValue valueWithRect:NSMakeRect(in.origin.x, y, in.size.width, 18)], @"k": @(-3) }]; y += 20; }
    [o addObject:@{ @"r": [NSValue valueWithRect:NSMakeRect(in.origin.x, y, in.size.width, 16)], @"k": @(-2) }];
    return o;
}
- (NSInteger)slotAt:(NSPoint)p { for (NSDictionary *d in [self slotItems]) if (NSPointInRect(p, NSInsetRect([d[@"r"] rectValue], 0, -1))) return [d[@"k"] integerValue]; return -1; }
static void rbx_btn(NSRect r, BOOL on, NSColor *lit, CGFloat bw, NSColor *offFill, NSColor *offEdge) {
    NSBezierPath *bp = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(r, bw / 2, bw / 2) xRadius:4 yRadius:4];
    [(on ? lit : offFill) setFill]; [bp fill]; [(on ? lit : offEdge) setStroke]; bp.lineWidth = bw; [bp stroke];
}
// ---- v563: Logic A strip (board LogicMixer.dc.html, variant A) ----
static void rbx_txt(NSString *t, NSRect r, NSFont *f, NSColor *c) {      // centred, truncated
    NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new]; ps.alignment = NSTextAlignmentCenter; ps.lineBreakMode = NSLineBreakByTruncatingTail;
    NSDictionary *a = @{ NSFontAttributeName: f, NSForegroundColorAttributeName: c, NSParagraphStyleAttributeName: ps };
    CGFloat h = [t sizeWithAttributes:a].height; [t drawInRect:NSMakeRect(r.origin.x, NSMidY(r) - h / 2, r.size.width, h) withAttributes:a];
}
static void rbx_meterZones(NSRect col, NSRect m, CGFloat alpha) {      // red above 0 dB, yellow 0..-6, green below (board gradient)
    CGFloat y0 = m.origin.y + rbx_afrac(0) * m.size.height, y6 = m.origin.y + rbx_afrac(-6) * m.size.height;
    [rbx_rgb(255, 69, 58, alpha) setFill]; NSRectFillUsingOperation(NSIntersectionRect(col, NSMakeRect(col.origin.x, m.origin.y, col.size.width, y0 - m.origin.y)), NSCompositingOperationSourceOver);
    [rbx_rgb(255, 214, 10, alpha) setFill]; NSRectFillUsingOperation(NSIntersectionRect(col, NSMakeRect(col.origin.x, y0, col.size.width, y6 - y0)), NSCompositingOperationSourceOver);
    NSRect gr = NSIntersectionRect(col, NSMakeRect(col.origin.x, y6, col.size.width, NSMaxY(m) - y6));
    if (gr.size.height > 0) { NSGradient *gd = [[NSGradient alloc] initWithStartingColor:rbx_rgb(76, 217, 100, alpha) endingColor:rbx_rgb(52, 199, 89, alpha)]; [gd drawInRect:gr angle:90]; }
}
- (void)drawChips:(RBXGeom)g {      // v650 medium tier: blue = effect on, grey = bypassed (the tooltip names it)
    NSBezierPath *box = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(g.fx, 0.5, 0.5) xRadius:4 yRadius:4]; box.lineWidth = 1; [rbx_rgb(10, 132, 255, 1) setStroke]; [box stroke];
    for (NSDictionary *d in [self slotItems]) {
        NSRect r = [d[@"r"] rectValue]; NSInteger k = [d[@"k"] integerValue];
        if (k == -2) { rbx_txt(@"+", NSOffsetRect(r, 0, -0.5), [NSFont systemFontOfSize:12], rbx_rgb(174, 174, 178, 1)); continue; }
        BOOL on = k >= 0 && k < (NSInteger)_fxList.count && [_fxList[k][@"on"] boolValue];
        [(on ? rbx_rgb(10, 132, 255, 1) : rbx_rgb(72, 72, 74, 1)) setFill]; [[NSBezierPath bezierPathWithRoundedRect:r xRadius:2 yRadius:2] fill];
    }
}
// v650 tiers 1-2: meter with the FADER DRAWN OVER THE LEVELS (white 2 px line; the cap shows on hover / drag); wells from x 26 (15 px each on a 72 px strip, wider on a widened Master), labels left
- (void)drawMeterOver:(RBXGeom)g {
    NSRect m = g.fpanel; CGFloat MH = m.size.height; int vt = rbx_vtier();
    [rbx_rgb(31, 31, 31, 1) setFill]; NSRectFill(m);
    CGFloat ww = MAX(15, floor((m.size.width - 34) / 2)), wx[2] = { m.origin.x + 26, m.origin.x + 26 + ww + 2 }, gx0 = wx[0], gx1 = wx[1] + ww;
    for (int ch = 0; ch < 2; ch++) { [rbx_rgb(22, 22, 22, 1) setFill]; NSRectFill(NSMakeRect(wx[ch], m.origin.y, ww, MH)); }
    static const double pri[9] = { 0, -200, -20, 6, -12, -40, -6, -30, -60 }; double ch_[9]; int nc = 0; CGFloat gap = vt == 2 ? 10 : 11;
    for (int i = 0; i < 9; i++) { CGFloat y = rbx_afrac(pri[i]) * MH; BOOL ok = YES; for (int j = 0; j < nc; j++) if (fabs(rbx_afrac(ch_[j]) * MH - y) < gap) ok = NO; if (ok) ch_[nc++] = pri[i]; }
    NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new]; ps.alignment = NSTextAlignmentRight; CGFloat fs = vt == 2 ? 8 : 9;
    NSDictionary *la = @{ NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:fs weight:NSFontWeightRegular], NSForegroundColorAttributeName: rbx_rgb(142, 142, 147, 1), NSParagraphStyleAttributeName: ps };
    for (int i = 0; i < nc; i++) { double d = ch_[i]; CGFloat y = m.origin.y + rbx_afrac(d) * MH, ly = MIN(NSMaxY(m) - 10, MAX(m.origin.y, y - 5));
        NSString *t = d <= -199 ? @"−∞" : d > 0 ? [NSString stringWithFormat:@"+%d", (int)d] : d == 0 ? @"0" : [NSString stringWithFormat:@"−%d", (int)fabs(d)];
        [t drawInRect:NSMakeRect(m.origin.x + 4, ly, 18, 10) withAttributes:la]; }
    double lv[2] = { _vL, _vR }, hv[2] = { _hL, _hR }; CGFloat al = _muted ? 0.3 : 1;
    for (int ch = 0; ch < 2; ch++) {
        double dB = lv[ch]; if (dB < -150) continue; CGFloat h = round((1 - rbx_afrac(MIN(6, dB))) * MH); if (h < 0.5) continue; NSRect lit = NSMakeRect(wx[ch], NSMaxY(m) - h, ww, h);
        if (!_playing) { [rbx_rgb(34, 56, 27, _muted ? 0.4 : 1) setFill]; NSRectFill(lit); [rbx_rgb(138, 138, 138, 1) setFill]; NSRectFillUsingOperation(NSMakeRect(lit.origin.x, lit.origin.y, ww, 1), NSCompositingOperationSourceOver); continue; }
        [rbx_rgb(55, 118, 31, al) setFill]; NSRectFillUsingOperation(lit, NSCompositingOperationSourceOver);
    }
    [[NSColor colorWithWhite:1 alpha:0.1] setFill];
    for (int i = 0; i < nc; i++) { if (ch_[i] <= -199) continue; CGFloat y = round(m.origin.y + rbx_afrac(ch_[i]) * MH); NSRectFillUsingOperation(NSMakeRect(gx0, MIN(NSMaxY(m) - 1, y), gx1 - gx0, 1), NSCompositingOperationSourceOver); }
    if (_playing) for (int ch = 0; ch < 2; ch++) { double dB = MAX(hv[ch], lv[ch]); if (dB < -150) continue; CGFloat y = round(m.origin.y + rbx_afrac(MIN(6, dB)) * MH);      // v656: FCP's peak line (1 px grey 138)
        [rbx_rgb(138, 138, 138, _muted ? 0.4 : 1) setFill]; NSRectFillUsingOperation(NSMakeRect(wx[ch], y - 1, ww, 1), NSCompositingOperationSourceOver); }
    double fy = round([self yForDB:MAX(-200, MIN(6, _levelDB)) geom:g]);      // the fader: white 2 px line over both wells, dark edge under it; cap on hover / drag
    [rbx_rgb(0, 0, 0, 0.45) setFill]; NSRectFillUsingOperation(NSMakeRect(gx0, fy - 2, gx1 - gx0, 4), NSCompositingOperationSourceOver);
    [[NSColor whiteColor] setFill]; NSRectFill(NSMakeRect(gx0, fy - 1, gx1 - gx0, 2));
    if (_thumbA > 0.01) { NSRect cap = NSMakeRect(gx0 - 1, fy - 5, gx1 - gx0 + 2, 10); NSBezierPath *cp = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(cap, 0.75, 0.75) xRadius:5 yRadius:5];
        [rbx_rgb(28, 28, 30, 0.85 * _thumbA) setFill]; [cp fill]; [rbx_rgb(255, 255, 255, _thumbA) setStroke]; cp.lineWidth = 1.5; [cp stroke];
        [rbx_rgb(255, 255, 255, _thumbA) setFill]; NSRectFill(NSMakeRect(cap.origin.x + 4, fy - 0.5, cap.size.width - 8, 1)); }
}
// v650 tiers 3-4: one row of name plates, L / R level bars under the name (thickness grows with the room, 2 px at the smallest)
- (void)drawHoriz:(NSRect)dirty {
    NSRect b = self.bounds; NSColor *rc = _color ?: rbx_fallbackColor(_roleName); CGFloat W = b.size.width, H = b.size.height;
    [rbx_rgb(30, 30, 30, 1) setFill]; NSRectFill(dirty);
    CGFloat th = H >= 27 ? MAX(2, MIN(22, floor((H - 21) / 2))) : 2, hName = H >= 27 ? H - 3 - 2 * th : MAX(12, H - 7);
    NSBezierPath *bg = [NSBezierPath bezierPathWithRoundedRect:b xRadius:4 yRadius:4]; [rc setFill]; [bg fill];
    NSString *nm = _shortName ?: _roleName ?: @""; rbx_txt(nm, NSMakeRect(4, 0, W - 8, hName), [NSFont systemFontOfSize:10 weight:_isSub ? NSFontWeightMedium : NSFontWeightSemibold], rbx_plateText(rc));
    double lv[2] = { _vL, _vR };
    for (int ch = 0; ch < 2; ch++) {
        NSRect tr = NSMakeRect(3, hName + ch * (th + 1), W - 6, th);
        [(th > 4 ? rbx_rgb(22, 22, 22, 1) : [NSColor colorWithWhite:0 alpha:0.45]) setFill]; [[NSBezierPath bezierPathWithRoundedRect:tr xRadius:th > 4 ? 2 : 0 yRadius:th > 4 ? 2 : 0] fill];
        double dB = lv[ch]; if (dB < -150) continue; CGFloat w = round((1 - rbx_afrac(MIN(6, dB))) * tr.size.width); if (w < 0.5) continue;
        [(_playing ? rbx_rgb(55, 118, 31, _muted ? 0.4 : 1) : rbx_rgb(34, 56, 27, _muted ? 0.4 : 1)) setFill]; NSRectFill(NSMakeRect(tr.origin.x, tr.origin.y, w, th));
    }
    if (_selState == 1) { NSBezierPath *o = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(b, 1, 1) xRadius:3 yRadius:3]; o.lineWidth = 2; [[NSColor whiteColor] setStroke]; [o stroke]; }
    else if (_selState == 2) { NSBezierPath *o = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(b, 0.5, 0.5) xRadius:4 yRadius:4]; o.lineWidth = 1; [[NSColor colorWithWhite:1 alpha:0.45] setStroke]; [o stroke]; }
}
- (void)drawA:(NSRect)dirty {
    if (rbx_vtier() >= 3) { [self drawHoriz:dirty]; return; }
    RBXGeom g = [self geom]; NSRect b = self.bounds; NSColor *rc = _color ?: rbx_fallbackColor(_roleName);
    [rbx_rgb(30, 30, 30, 1) setFill]; NSRectFill(dirty);      // pane colour in the rounded corners (the view stays opaque)
    NSBezierPath *bg = [NSBezierPath bezierPathWithRoundedRect:b xRadius:6 yRadius:6];
    [rbx_rgb(30, 30, 30, 1) setFill]; [bg fill];      // style B: role-colour tint at the top fading to #252527 over ~140 px
    NSColor *blue = rbx_rgb(10, 132, 255, 1);
    // 1. fx slot box
    if (rbx_vtier() == 1 && NSIntersectsRect(dirty, g.fx)) [self drawChips:g];
    else if (NSIntersectsRect(dirty, g.fx)) {
        NSBezierPath *box = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(g.fx, 0.5, 0.5) xRadius:6 yRadius:6]; box.lineWidth = 1; [rbx_rgb(45, 45, 45, 1) setFill]; [box fill]; [blue setStroke]; [box stroke];      // fill = Final Cut's Roles-index row grey (sampled 45,45,45). style B: role colour
        NSFont *sf = [NSFont systemFontOfSize:10 weight:NSFontWeightMedium];
        for (NSDictionary *d in [self slotItems]) {
            NSRect r = [d[@"r"] rectValue]; NSInteger k = [d[@"k"] integerValue];
            if (k == -2) { rbx_txt(@"+", NSOffsetRect(r, 0, -0.5), [NSFont systemFontOfSize:14], rbx_rgb(174, 174, 178, 1)); continue; }
            BOOL on = k >= 0 && k < (NSInteger)_fxList.count && [_fxList[k][@"on"] boolValue];
            NSBezierPath *sp = [NSBezierPath bezierPathWithRoundedRect:r xRadius:4 yRadius:4];
            [(on ? blue : rbx_rgb(58, 58, 60, 1)) setFill]; [sp fill];      // style B: "on" = darker clip colour + 1 px role-colour inner edge
            NSString *t = k == -3 ? [NSString stringWithFormat:@"%lu more", (unsigned long)(_fxList.count - 2)] : rbx_slotName(_fxList[k][@"n"]);
            rbx_txt(t, NSInsetRect(r, 3, 0), sf, on ? [NSColor whiteColor] : k == -3 ? rbx_rgb(174, 174, 178, 1) : rbx_rgb(110, 110, 115, 1));
        }
    }
    // 2. pan knob: dark ring, green arc from the centre position to the value, inner disc, white pointer
    if (NSIntersectsRect(dirty, g.knob)) {
        NSPoint c = NSMakePoint(NSMidX(g.knob), NSMidY(g.knob)); double p = MAX(-100, MIN(100, _pan)), ang = p * 1.35;
        NSPoint (^pt)(double, double) = ^NSPoint(double a, double rr) { double t = (a - 90) * M_PI / 180; return NSMakePoint(c.x + rr * cos(t), c.y + rr * sin(t)); };
        NSBezierPath *ring = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(c.x - 12, c.y - 12, 24, 24)]; ring.lineWidth = 2.5; [rbx_rgb(61, 61, 64, 1) setStroke]; [ring stroke];
        if (fabs(p) > 0.5) { NSBezierPath *arc = [NSBezierPath bezierPath]; int n = 24; [arc moveToPoint:pt(0, 12)]; for (int i = 1; i <= n; i++) [arc lineToPoint:pt(ang * i / n, 12)];
            arc.lineWidth = 2.5; arc.lineCapStyle = NSLineCapStyleRound; arc.lineJoinStyle = NSLineJoinStyleRound; [rbx_rgb(48, 209, 88, 1) setStroke]; [arc stroke]; }
        [rbx_rgb(74, 74, 78, 1) setFill]; [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(c.x - 9, c.y - 9, 18, 18)] fill];
        NSBezierPath *ptr = [NSBezierPath bezierPath]; [ptr moveToPoint:pt(ang, 3)]; [ptr lineToPoint:pt(ang, 8)]; ptr.lineWidth = 1.8; ptr.lineCapStyle = NSLineCapStyleRound; [rbx_rgb(242, 242, 247, 1) setStroke]; [ptr stroke];
    }
    // 3. readouts: fader dB (pan value while the knob is dragged) | held peak (green, yellow >= -6, red fill >= 0 dBFS)
    NSFont *rf = [NSFont monospacedDigitSystemFontOfSize:10 weight:NSFontWeightRegular];
    if (NSIntersectsRect(dirty, g.dbPanel)) {
        [rbx_rgb(20, 20, 22, 1) setFill]; [[NSBezierPath bezierPathWithRoundedRect:g.dbPanel xRadius:3 yRadius:3] fill];
        NSString *t = _panDrag ? (fabs(_pan) < 0.5 ? @"C" : [NSString stringWithFormat:@"%@%.0f", _pan < 0 ? @"L" : @"R", fabs(_pan)]) : rbx_dbTextA(_levelDB);
        rbx_txt(t, g.dbPanel, rf, rbx_rgb(242, 242, 247, 1));
    }
    if (NSIntersectsRect(dirty, g.peak)) {      // v611: Final Cut's peak boxes, one per channel (red at 0 dBFS; click resets)
        CGFloat bw = floor((g.peak.size.width - 4) / 2); double pv[2] = { _pkL, _pkR }; RBXMeterLay PL = rbx_meterLay(g.fpanel.size.width);
        for (int ch = 0; ch < 2; ch++) {
            NSRect r = NSMakeRect(g.peak.origin.x + ch * (bw + 4), g.peak.origin.y, bw, g.peak.size.height);
            if (PL.t > 0) r = NSMakeRect(g.fpanel.origin.x + (ch ? PL.wx1 : PL.wx0), g.peak.origin.y, PL.ww, g.peak.size.height);      // v617: wide Master: each box over its well
            double pd = pv[ch] > 0 ? 20 * log10(pv[ch]) : -200; BOOL hi = pd >= -0.0001;
            [(hi ? rbx_rgb(200, 50, 42, 1) : rbx_rgb(22, 22, 22, 1)) setFill]; [[NSBezierPath bezierPathWithRoundedRect:r xRadius:3 yRadius:3] fill];
            rbx_txt(rbx_pkTextA(pv[ch]), r, [NSFont monospacedDigitSystemFontOfSize:9 weight:hi ? NSFontWeightSemibold : NSFontWeightRegular], hi ? [NSColor whiteColor] : rbx_rgb(126, 126, 126, 1));
        }
    }
    // 4. fader + meter (v611: Final Cut's meter look): FCP grey panel, two dark channel wells, grid lines, grey signed labels;
    //    only the lit bar is coloured (green, yellow above -6, red above 0); white peak-hold line; stopped = frozen dim green with a light top line
    if (rbx_vtier() >= 1) { if (NSIntersectsRect(dirty, NSInsetRect(g.fpanel, 0, -20))) [self drawMeterOver:g]; }
    else if (NSIntersectsRect(dirty, NSInsetRect(g.fpanel, 0, -20))) {
        NSRect m = g.fpanel; CGFloat MH = m.size.height;
        [rbx_rgb(31, 31, 31, 1) setFill]; NSRectFill(m);
        RBXMeterLay L = rbx_meterLay(m.size.width);      // v617: narrow = as before; a widened Master = Final Cut's wide meter
        CGFloat wx[2] = { m.origin.x + L.wx0, m.origin.x + L.wx1 }, ww = L.ww, gx0 = wx[0], gx1 = wx[1] + ww;
        for (int ch = 0; ch < 2; ch++) { [rbx_rgb(22, 22, 22, 1) setFill]; NSRectFill(NSMakeRect(wx[ch], m.origin.y, ww, MH)); }
        NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new]; ps.alignment = NSTextAlignmentRight;
        NSDictionary *la = @{ NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:L.labF weight:NSFontWeightRegular], NSForegroundColorAttributeName: rbx_rgb(119, 119, 119, 1), NSParagraphStyleAttributeName: ps };
        CGFloat lh = ceil(L.labF + 2);
        for (int i = 0; i < 9; i++) {
            double d = kRBXScaleA[i][0]; CGFloat y = m.origin.y + kRBXScaleA[i][1] * MH, ly = MIN(NSMaxY(m) - lh + 1, MAX(m.origin.y, y - lh / 2));
            if (i == 7 && (kRBXScaleA[8][1] - kRBXScaleA[7][1]) * MH < lh + 3) continue;      // -60 and -inf too close: keep -inf
            NSString *t = d <= -199 ? @"−∞" : d > 0 ? [NSString stringWithFormat:@"%d", (int)d] : d == 0 ? @"0" : [NSString stringWithFormat:@"−%d", (int)fabs(d)];
            [t drawInRect:NSMakeRect(m.origin.x + L.labX - 2, ly - 1, L.labW + 2, lh) withAttributes:la];
        }
        [rbx_rgb(90, 90, 90, 1) setFill];      // v617: Final Cut's 1 dB dots between +6 and -6, right edge of the label column
        for (int d = 5; d >= -5; d--) { if (!d) continue; CGFloat y = round(m.origin.y + rbx_afrac(d) * MH); NSRectFill(NSMakeRect(m.origin.x + L.labX + L.labW - 2, y, 2, 1)); }
        [rbx_rgb(17, 17, 17, 1) setFill]; [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(m.origin.x + 9, m.origin.y, 2, MH) xRadius:1 yRadius:1] fill];
        double lv[2] = { _vL, _vR }, hv[2] = { _hL, _hR };
        CGFloat y0 = m.origin.y + rbx_afrac(0) * MH, y6 = m.origin.y + rbx_afrac(-6) * MH, al = _muted ? 0.3 : 1;
        for (int ch = 0; ch < 2; ch++) {
            double dB = lv[ch]; if (dB < -150) continue;
            CGFloat h = round((1 - rbx_afrac(MIN(6, dB))) * MH); if (h < 0.5) continue;
            NSRect lit = NSMakeRect(wx[ch], NSMaxY(m) - h, ww, h);
            if (!_playing) {
                [rbx_rgb(34, 56, 27, _muted ? 0.4 : 1) setFill]; NSRectFill(lit);
                [rbx_rgb(138, 138, 138, 1) setFill]; NSRectFillUsingOperation(NSMakeRect(lit.origin.x, lit.origin.y, ww, 1), NSCompositingOperationSourceOver);
                continue;
            }
            [rbx_rgb(55, 118, 31, al) setFill]; NSRectFillUsingOperation(lit, NSCompositingOperationSourceOver);      // v618: Final Cut's live meter green (sampled on screen 59,116,42; ours showed 98,201,54 as 102,199,65). v617: one level colour all the way up (no yellow / red bands)
        }
        (void)y0; (void)y6;
        [[NSColor colorWithWhite:1 alpha:0.1] setFill];      // v617: Final Cut's grid lines: 10 % white, drawn OVER the bars (sampled: 22 -> 46 on the wells)
        for (int i = 0; i < 9; i++) { CGFloat y = round(m.origin.y + kRBXScaleA[i][1] * MH); NSRectFillUsingOperation(NSMakeRect(gx0, MIN(NSMaxY(m) - 1, y), gx1 - gx0, 1), NSCompositingOperationSourceOver); }
        if (_playing) for (int ch = 0; ch < 2; ch++) {
            double dB = MAX(hv[ch], lv[ch]); if (dB < -150) continue;      // v656 (Brian): Final Cut's peak line, measured live: 1 px solid grey 138, right on top of the bar (also when the bar is at its peak)
            CGFloat y = round(m.origin.y + rbx_afrac(MIN(6, dB)) * MH);
            [rbx_rgb(138, 138, 138, _muted ? 0.4 : 1) setFill]; NSRectFillUsingOperation(NSMakeRect(wx[ch], y - 1, ww, 1), NSCompositingOperationSourceOver);
        }
        // fader cap beside the meter: Final Cut greys (20x34), dark centre line
        double fy = round([self yForDB:MAX(-200, MIN(6, _levelDB)) geom:g]); NSRect cap = NSMakeRect(m.origin.x, fy - 17, 20, 34);
        [NSGraphicsContext saveGraphicsState];
        NSShadow *sh = [NSShadow new]; sh.shadowBlurRadius = 4; sh.shadowOffset = NSMakeSize(0, -2); sh.shadowColor = [NSColor colorWithWhite:0 alpha:0.6]; [sh set];
        NSBezierPath *cp = [NSBezierPath bezierPathWithRoundedRect:cap xRadius:4 yRadius:4]; [rbx_rgb(74, 74, 76, 1) setFill]; [cp fill];
        [NSGraphicsContext restoreGraphicsState];
        NSGradient *cg = [[NSGradient alloc] initWithColors:@[rbx_rgb(106, 106, 108, 1), rbx_rgb(74, 74, 76, 1), rbx_rgb(60, 60, 62, 1), rbx_rgb(74, 74, 76, 1)] atLocations:(CGFloat[]){0, 0.48, 0.52, 1} colorSpace:[NSColorSpace sRGBColorSpace]];
        [cg drawInBezierPath:cp angle:90];
        [rbx_rgb(17, 17, 17, 1) setStroke]; cp.lineWidth = 1; [cp stroke];
        [rbx_rgb(255, 255, 255, 0.18) setFill]; NSRectFillUsingOperation(NSMakeRect(cap.origin.x + 3, cap.origin.y + 1, 14, 1), NSCompositingOperationSourceOver);
        [rbx_rgb(18, 18, 18, 1) setFill]; NSRectFill(NSMakeRect(cap.origin.x + 3, fy - 0.5, 14, 1));
    }
    if (NSIntersectsRect(dirty, g.lr)) {      // v617: L / R centred under their wells
        RBXMeterLay L = rbx_meterLay(g.fpanel.size.width); NSDictionary *a = @{ NSFontAttributeName: [NSFont systemFontOfSize:L.labF], NSForegroundColorAttributeName: rbx_rgb(119, 119, 119, 1) };
        NSString *lr[2] = { @"L", @"R" }; CGFloat cx[2] = { g.fpanel.origin.x + L.wx0 + L.ww / 2, g.fpanel.origin.x + L.wx1 + L.ww / 2 };
        for (int ch = 0; ch < 2; ch++) { NSSize z = [lr[ch] sizeWithAttributes:a]; [lr[ch] drawAtPoint:NSMakePoint(round(cx[ch] - z.width / 2), g.lr.origin.y + (g.lr.size.height - z.height) / 2) withAttributes:a]; }
    }
    // 5. M / S / record (Master: no S; its M is drawn but inert)
    if (NSIntersectsRect(dirty, g.btnPanel)) {
        NSColor *off = rbx_rgb(58, 58, 60, 1), *offT = rbx_rgb(229, 229, 234, 1); NSFont *bf = [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold];
        CGContextRef cgc = [[NSGraphicsContext currentContext] CGContext];
        if ((_muteImp && !_muted) || _muteNative) CGContextSetAlpha(cgc, 0.45);
        [(_muted ? blue : _muteImp ? [blue colorWithAlphaComponent:0.35] : off) setFill]; [[NSBezierPath bezierPathWithRoundedRect:g.mute xRadius:5 yRadius:5] fill];
        rbx_txt(_muteUnknown ? @"?" : _mutePending ? @"M!" : @"M", g.mute, bf, (_muted || _muteImp) ? [NSColor whiteColor] : offT);
        CGContextSetAlpha(cgc, 1);
        if (!_isMaster) { [(_soloed ? rbx_rgb(255, 214, 10, 1) : _soloImp ? rbx_rgb(255, 214, 10, 0.35) : off) setFill]; [[NSBezierPath bezierPathWithRoundedRect:g.solo xRadius:5 yRadius:5] fill]; rbx_txt(@"S", g.solo, bf, _soloed ? rbx_rgb(28, 28, 30, 1) : offT); }
        BOOL armed = [RBBusModel isArmedForRole:_uid];
        [(armed ? rbx_rgb(255, 59, 48, 1) : off) setFill]; [[NSBezierPath bezierPathWithRoundedRect:g.arm xRadius:5 yRadius:5] fill];
        NSBezierPath *dot = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(NSMidX(g.arm) - 3.8, NSMidY(g.arm) - 3.8, 7.6, 7.6)]; dot.lineWidth = 1.3;
        if (armed) { [[NSColor whiteColor] setFill]; [dot fill]; [[NSColor whiteColor] setStroke]; [dot stroke]; } else { [rbx_rgb(255, 69, 58, 1) setStroke]; [dot stroke]; }
    }
    // 6. name plate, flush with the strip bottom: role colour (subroles: the darker clip colour)
    if (NSIntersectsRect(dirty, g.plate)) {
        [NSGraphicsContext saveGraphicsState]; [bg addClip]; [rc setFill]; NSRectFill(g.plate); [NSGraphicsContext restoreGraphicsState];
        NSString *nm = _shortName ?: _roleName ?: @""; CGFloat fs = 11; NSFontWeight w = _isSub ? NSFontWeightMedium : NSFontWeightSemibold;
        while (fs > 8 && [nm sizeWithAttributes:@{ NSFontAttributeName: [NSFont systemFontOfSize:fs weight:w] }].width > g.plate.size.width - 8) fs -= 0.5;
        rbx_txt(nm, NSInsetRect(g.plate, 4, 0), [NSFont systemFontOfSize:fs weight:w], rbx_plateText(rc));
    }
    [self drawDim];
    // v611: bus of the selected timeline clip (white outline) / its parent role (soft outline)
    if (_selState == 1) { NSBezierPath *o = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(b, 1, 1) xRadius:5 yRadius:5]; o.lineWidth = 2; [[NSColor whiteColor] setStroke]; [o stroke]; }
    else if (_selState == 2) { NSBezierPath *o = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(b, 0.5, 0.5) xRadius:6 yRadius:6]; o.lineWidth = 1; [[NSColor colorWithWhite:1 alpha:0.45] setStroke]; [o stroke]; }
}
- (void)drawRect:(NSRect)dirty {
    if (rbx_A()) { @try { [self drawA:dirty]; } @catch (id e) { rb_log(@"mixer strip drawA exception %@", e); } return; }
    @try {
    RBXGeom g = [self geom]; NSColor *rc = _color ?: rbx_fallbackColor(_roleName), *lit = rbx_lit(rc);
    [rbx_rgb(31, 31, 31, 1) setFill]; NSRectFill(self.bounds);
    if (NO) {      // (v542 header band, replaced in v546) in the role colour, grey triangle at its right end (down = subroles shown, right = hidden)
        [rc setFill]; NSRectFill(g.header);
        NSBezierPath *t = [NSBezierPath bezierPath]; CGFloat tx = NSMaxX(g.disc) - 3 - 13, ty = NSMidY(g.disc) - 5.5;
        if (_kidsOpen) { [t moveToPoint:NSMakePoint(tx, ty + 0.5)]; [t lineToPoint:NSMakePoint(tx + 13, ty + 0.5)]; [t lineToPoint:NSMakePoint(tx + 6.5, ty + 10.5)]; }
        else { [t moveToPoint:NSMakePoint(tx + 2, ty)]; [t lineToPoint:NSMakePoint(tx + 2, ty + 11)]; [t lineToPoint:NSMakePoint(tx + 11, ty + 5.5)]; }
        [t closePath]; [rbx_rgb(143, 144, 150, 1) setFill]; [t fill];
    }
    NSColor *offFill = rbx_rgb(58, 60, 65, 1), *offEdge = rbx_rgb(75, 78, 84, 1), *offGlyph = rbx_rgb(163, 166, 173, 1);
    // fx button: 3 states, no badge
    if (!_isMaster && NSIntersectsRect(dirty, g.fx)) {
        NSRect r = g.fx; NSColor *glyph;
        if (_fxState == 1) { NSBezierPath *bp = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(r, 1, 1) xRadius:4 yRadius:4]; [lit setFill]; [bp fill]; [rbx_rgb(207, 226, 255, 1) setStroke]; bp.lineWidth = 2; [bp stroke]; glyph = rbx_rgb(233, 242, 255, 1); }
        else if (_fxState == 2) { NSBezierPath *bp = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(r, 1, 1) xRadius:4 yRadius:4]; [rbx_rgb(31, 31, 31, 1) setFill]; [bp fill]; [lit setStroke]; bp.lineWidth = 2; [bp stroke]; glyph = lit; }
        else { NSBezierPath *bp = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(r, 1, 1) xRadius:4 yRadius:4]; [offFill setFill]; [bp fill]; [rbx_rgb(90, 93, 99, 1) setStroke]; bp.lineWidth = 2; [bp stroke]; glyph = offGlyph; }
        NSBezierPath *gl = [NSBezierPath bezierPath]; CGFloat ox = NSMidX(r) - 9, oy = NSMidY(r) - 7;
        for (int i = 0; i < 3; i++) { [gl moveToPoint:NSMakePoint(ox + 3 + i * 6, oy + 1.5)]; [gl lineToPoint:NSMakePoint(ox + 3 + i * 6, oy + 12.5)]; }
        gl.lineWidth = 2.4; gl.lineCapStyle = NSLineCapStyleRound; [glyph setStroke]; [gl stroke];
    }
    // pan knob (design board: ticks, dark knob, teal wedge when panned, pointer)
    if (NSIntersectsRect(dirty, g.knob)) {
        CGFloat ox = g.knob.origin.x, oy = g.knob.origin.y; NSPoint c = NSMakePoint(ox + 17, oy + 17);
        NSBezierPath *tk = [NSBezierPath bezierPath];
        [tk moveToPoint:NSMakePoint(ox + 17, oy + 1)]; [tk lineToPoint:NSMakePoint(ox + 17, oy + 5)];
        [tk moveToPoint:NSMakePoint(ox + 5.5, oy + 27)]; [tk lineToPoint:NSMakePoint(ox + 8.5, oy + 24)];
        [tk moveToPoint:NSMakePoint(ox + 28.5, oy + 27)]; [tk lineToPoint:NSMakePoint(ox + 25.5, oy + 24)];
        tk.lineWidth = 1.6; tk.lineCapStyle = NSLineCapStyleRound; [rbx_rgb(154, 158, 166, 1) setStroke]; [tk stroke];
        NSBezierPath *o = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(c.x - 11, c.y - 11, 22, 22)]; [rbx_rgb(58, 62, 69, 1) setFill]; [o fill]; [rbx_rgb(141, 145, 153, 1) setStroke]; o.lineWidth = 1.6; [o stroke];
        double p = MAX(-100, MIN(100, _pan)), a1 = (-90 + p * 1.35) * M_PI / 180;
        if (fabs(p) > 0.5) {
            NSBezierPath *w = [NSBezierPath bezierPath]; [w moveToPoint:c]; int n = 16;
            for (int i = 0; i <= n; i++) { double a = (-90 + p * 1.35 * i / n) * M_PI / 180; [w lineToPoint:NSMakePoint(c.x + 11 * cos(a), c.y + 11 * sin(a))]; }
            [w closePath]; [rbx_rgb(26, 163, 184, 1) setFill]; [w fill];
        }
        NSBezierPath *ptr = [NSBezierPath bezierPath]; [ptr moveToPoint:c]; [ptr lineToPoint:NSMakePoint(c.x + 9 * cos(a1), c.y + 9 * sin(a1))];
        ptr.lineWidth = 2.2; ptr.lineCapStyle = NSLineCapStyleRound; [rbx_rgb(196, 198, 203, 1) setStroke]; [ptr stroke];
    }
    // dB box (shows the pan value while the knob is dragged)
    if (NSIntersectsRect(dirty, g.dbPanel)) {
        [rbx_rgb(22, 22, 22, 1) setFill]; NSRectFill(g.dbPanel); [rc setFill]; NSRectFill(NSMakeRect(g.dbPanel.origin.x, NSMaxY(g.dbPanel) - 1, g.dbPanel.size.width, 1));
        NSString *t = _panDrag ? (fabs(_pan) < 0.5 ? @"C" : [NSString stringWithFormat:@"%@%.0f", _pan < 0 ? @"L" : @"R", fabs(_pan)]) : (_levelDB <= -99 ? @"-∞" : [NSString stringWithFormat:@"%@%.1f", _levelDB < -0.04 ? @"-" : @"", fabs(_levelDB)]);
        NSDictionary *a = @{ NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:10 weight:NSFontWeightRegular], NSForegroundColorAttributeName: rbx_rgb(201, 201, 205, 1) };
        NSSize s = [t sizeWithAttributes:a]; [t drawAtPoint:NSMakePoint(NSMidX(g.dbPanel) - s.width / 2, NSMidY(g.dbPanel) - s.height / 2 - 0.5) withAttributes:a];
    }
    // master: clip lights (orange for 2 s after a peak at or above 0 dBFS, dim otherwise)
    if (_isMaster) {
        BOOL clip = _clipT > 0 && CFAbsoluteTimeGetCurrent() - _clipT < 2.0; if (!clip) _clipT = 0;
        NSColor *cc = clip ? rbx_rgb(255, 106, 26, 1) : rbx_rgb(74, 42, 24, 1);
        CGFloat w = (g.clip.size.width - 2) / 2; [cc setFill]; NSRectFill(NSMakeRect(g.clip.origin.x, g.clip.origin.y, w, 4)); NSRectFill(NSMakeRect(g.clip.origin.x + w + 2, g.clip.origin.y, w, 4));
    }
    // meter: scale lines behind the bars, numbers flush right, two wide bars, fader line / cap
    if (NSIntersectsRect(dirty, NSInsetRect(g.fpanel, 0, -20))) {
        NSRect m = g.fpanel; [rbx_rgb(22, 22, 22, 1) setFill]; NSRectFill(m);
        NSDictionary *la = nil; { NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new]; ps.alignment = NSTextAlignmentRight; la = @{ NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:7 weight:NSFontWeightRegular], NSForegroundColorAttributeName: [NSColor colorWithWhite:1 alpha:0.42], NSParagraphStyleAttributeName: ps, NSKernAttributeName: @(-0.3) }; }
        for (int i = 0; i < 8; i++) {
            double d = kRBXScale[i][0], y = floor([self yForDB:d geom:g]);
            [[NSColor colorWithWhite:1 alpha:0.5] setFill]; NSRectFill(NSMakeRect(m.origin.x, y, m.size.width, 1));      // v546: edge to edge
            NSString *t = [NSString stringWithFormat:@"%d", (int)fabs(d)];      // v542: flush right, behind the bars (covered where the level is)
            CGFloat ly = y + 9.5 > NSMaxY(m) ? y - 9 : y + 0.5; [t drawInRect:NSMakeRect(m.origin.x + m.size.width - 14, ly, 12, 9) withAttributes:la];      // last mark: above its line (stay inside the meter)      // v546: just below its line
        }
        RBBall *balls[2] = { &_bl, &_br };
        for (int ch = 0; ch < 2; ch++) {
            double dB = rbx_linDB(balls[ch]->v); if (dB < -60) continue;
            CGFloat bw = (m.size.width - 3) / 2;      // v542: the two bars fill the whole meter width (1 px sides, 1 px gap)
            double y = [self yForDB:MIN(6, dB) geom:g]; CGFloat x = m.origin.x + 1 + ch * (bw + 1), bot = NSMaxY(m) - kRBXMeterBot;
            NSRect bar = NSMakeRect(x, y, bw, MAX(0, bot - y));
            [(_playing ? rbx_rgb(98, 201, 54, 1) : rbx_rgb(51, 82, 31, 1)) setFill]; NSRectFill(bar);
            if (!_playing && bar.size.height >= 1) { [rbx_rgb(211, 220, 203, 1) setFill]; NSRectFill(NSMakeRect(x, y, bw, 1)); }
        }
        // fader: thin white line; the cap fades in while the meter is pointed at or dragged
        double fy = [self yForDB:MAX(-60, MIN(6, _levelDB)) geom:g], a = _thumbA * _thumbA * (3 - 2 * _thumbA);      // v551: eased (smoothstep) fade
        if (a < 0.999) {
            [NSGraphicsContext saveGraphicsState];
            NSShadow *sh = [NSShadow new]; sh.shadowBlurRadius = 2; sh.shadowOffset = NSZeroSize; sh.shadowColor = [NSColor colorWithWhite:0 alpha:0.9]; [sh set];
            [[NSColor colorWithWhite:0.902 alpha:1 - a] setFill]; NSRectFill(NSMakeRect(m.origin.x, round(fy) - 1, m.size.width, 2));      // v546: edge to edge
            [NSGraphicsContext restoreGraphicsState];
        }
        if (a > 0.001) {
            double k = 0.9 + 0.1 * a, w = 44 * k, h = 34 * k; NSRect th = NSMakeRect(NSMidX(m) - w / 2, fy - h / 2, w, h);
            NSBezierPath *tb = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(th, 1, 1) xRadius:8 * k yRadius:8 * k];
            [[NSColor colorWithSRGBRed:28 / 255.0 green:28 / 255.0 blue:30 / 255.0 alpha:0.55 * a] setFill]; [tb fill];
            [[NSColor colorWithWhite:0.93 alpha:a] setStroke]; tb.lineWidth = 2; [tb stroke];
            [[NSColor colorWithWhite:0.95 alpha:a] setFill]; NSRectFill(NSMakeRect(th.origin.x + 2, round(fy) - 1, w - 4, 2));
        }
    }
    // L / R
    if (NSIntersectsRect(dirty, g.lr)) {
        NSDictionary *a = @{ NSFontAttributeName: [NSFont systemFontOfSize:7], NSForegroundColorAttributeName: rbx_rgb(142, 142, 147, 1) };
        NSSize s = [@"L" sizeWithAttributes:a]; [@"L" drawAtPoint:NSMakePoint(12.25 - s.width / 2 + 0.5, g.lr.origin.y) withAttributes:a];
        s = [@"R" sizeWithAttributes:a]; [@"R" drawAtPoint:NSMakePoint(35.75 - s.width / 2 + 0.5, g.lr.origin.y) withAttributes:a];
    }
    // mute / solo / arm
    if (NSIntersectsRect(dirty, g.btnPanel)) {
        CGContextRef cg = [[NSGraphicsContext currentContext] CGContext];
        if ((_muteImp && !_muted) || _muteNative) CGContextSetAlpha(cg, 0.45);
        rbx_btn(g.mute, _muted || _muteImp, lit, 1, offFill, offEdge);
        if (_muteUnknown || _mutePending) rbx_txt(_muteUnknown ? @"?" : @"M!", g.mute,
            [NSFont boldSystemFontOfSize:11], (_muted || _muteImp) ? NSColor.whiteColor : offGlyph);
        else rbx_drawImg(rbx_sym(@"speaker.fill", 11, _muted ? [NSColor whiteColor] : offGlyph), NSMakeRect(NSMidX(g.mute) - 7, NSMidY(g.mute) - 7, 14, 14));
        CGContextSetAlpha(cg, 1.0);
        if (!_isMaster) { CGContextSetAlpha(cg, _soloImp && !_soloed ? 0.45 : 1.0); rbx_btn(g.solo, _soloed || _soloImp, lit, 1, offFill, offEdge); CGContextSetAlpha(cg, 1.0); rbx_drawImg(rbx_sym(@"headphones", 11, _soloed ? [NSColor whiteColor] : offGlyph), NSMakeRect(NSMidX(g.solo) - 7, NSMidY(g.solo) - 7, 14, 14)); }
        BOOL armed = [RBBusModel isArmedForRole:_uid];
        rbx_btn(g.arm, NO, lit, 1, offFill, offEdge);
        NSPoint c = NSMakePoint(NSMidX(g.arm), NSMidY(g.arm));
        NSBezierPath *ring = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(c.x - 5.5, c.y - 5.5, 11, 11)]; ring.lineWidth = 1.5; [rbx_rgb(217, 71, 61, 1) setStroke]; [ring stroke];
        if (armed) { [rbx_rgb(224, 69, 58, 1) setFill]; [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(c.x - 3, c.y - 3, 6, 6)] fill]; }
    }
    // name
    if (NSIntersectsRect(dirty, g.name)) {
        NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new]; ps.alignment = NSTextAlignmentCenter; ps.lineBreakMode = NSLineBreakByTruncatingTail;
        NSString *nm = _shortName ?: _roleName ?: @""; CGFloat fs = 9;
        while (fs > 7 && [nm sizeWithAttributes:@{ NSFontAttributeName: [NSFont systemFontOfSize:fs] }].width > g.name.size.width - 2) fs -= 0.5;      // shrink to fit before truncating
        NSDictionary *a = @{ NSFontAttributeName: [NSFont systemFontOfSize:fs], NSForegroundColorAttributeName: rbx_rgb(214, 214, 218, 1), NSParagraphStyleAttributeName: ps };
        [nm drawInRect:NSMakeRect(1, g.name.origin.y - 1, g.name.size.width - 2, 12) withAttributes:a];
    }
    [self drawDim];
    } @catch (id e) { rb_log(@"mixer strip draw exception %@", e); }
}

// ---- mouse ----
- (void)updateTrackingAreas {
    for (NSTrackingArea *t in [self.trackingAreas copy]) [self removeTrackingArea:t];
    [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:[self geom].fpanel options:NSTrackingMouseEnteredAndExited | NSTrackingActiveInActiveApp owner:self userInfo:nil]];
    [self removeAllToolTips];
    [self addToolTipRect:[self geom].mute owner:self userData:(void *)(intptr_t)51];
    if (rbx_A()) { for (NSDictionary *d in [self slotItems]) [self addToolTipRect:[d[@"r"] rectValue] owner:self userData:(void *)(intptr_t)([d[@"k"] integerValue] + 100)]; if (!NSIsEmptyRect([self geom].peak)) [self addToolTipRect:[self geom].peak owner:self userData:(void *)(intptr_t)50]; }
    else if (!_isMaster) [self addToolTipRect:[self geom].fx owner:self userData:NULL];
    [super updateTrackingAreas];
}
- (void)setFrame:(NSRect)f { [super setFrame:f]; [self updateTrackingAreas]; }
- (NSString *)view:(NSView *)v stringForToolTip:(NSToolTipTag)tag point:(NSPoint)p userData:(void *)d {
    intptr_t u = (intptr_t)d;
    if (u == 50) return @"Peak level since the last reset. Click to reset.";
    if (u == 51) {
        if (_muteNative) return @"Native Mix copy. Its mix is in the compound clips, so mute is unavailable here.";
        if (_muteUnknown) return @"Mute state unavailable. Check the project and its saved mix.";
        if (_mutePending) return @"Restore pending for this bus or its parent. The button shows the effective mute. Check the mix before sharing.";
        return _muteImp ? @"Muted by the parent role or Master." : _muted ? @"Unmute this bus" : @"Mute this bus";
    }
    if (_dim) { NSInteger k = u - 100; NSString *n = k >= 0 && k < (NSInteger)_fxList.count ? [NSString stringWithFormat:@"%@%@\n", _fxList[k][@"n"], [_fxList[k][@"on"] boolValue] ? @"" : @" (bypassed)"] : _fxTip.length ? [_fxTip stringByAppendingString:@"\n"] : @""; return [n stringByAppendingString:@"The role mixes are hidden. Click to show them and edit."]; }
    if (u >= 98) { NSInteger k = u - 100;
        if (k == -2) return @"Add an effect to this bus";
        if (k == -3) return _fxTip.length ? [_fxTip stringByAppendingString:@"\nClick to see all effects."] : @"Show all effects";
        if (k >= 0 && k < (NSInteger)_fxList.count) return [NSString stringWithFormat:@"%@%@\nClick: controls · Option-click: bypass · Control-click: more", _fxList[k][@"n"], [_fxList[k][@"on"] boolValue] ? @"" : @" (bypassed)"]; }
    return _fxTip.length ? _fxTip : @"No effects. Click to add one."; }
- (void)setFxList:(NSArray *)l { _fxList = [l copy]; [self updateTrackingAreas]; [self setNeedsDisplayInRect:[self geom].fx]; }
- (BOOL)panDragging { return _panDrag; }
- (void)fadeStep:(id)t {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent(); double dt = MIN(1.0 / 30, MAX(0, now - _fadeT)); _fadeT = now;      // time based: the fade takes 0.12 s whatever the tick rate
    double target = (_meterHover || _dragging || _scrollEdit) ? 1 : 0, step = dt / 0.12;
    _thumbA = target > _thumbA ? MIN(target, _thumbA + step) : MAX(target, _thumbA - step);
    [self setNeedsDisplayInRect:NSInsetRect([self geom].fpanel, 0, -20)];
    if (fabs(_thumbA - target) < 1e-6) { [_fade invalidate]; _fade = nil; }
}
- (void)updateThumb {
    if (_fade) return;
    _fadeT = CFAbsoluteTimeGetCurrent();
    if (@available(macOS 14.0, *)) { if (self.window) { CADisplayLink *l = [self displayLinkWithTarget:self selector:@selector(fadeStep:)]; [l addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes]; _fade = l; return; } }      // v551: in step with the display
    NSTimer *tm = [NSTimer timerWithTimeInterval:1.0 / 60 target:self selector:@selector(fadeStep:) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:tm forMode:NSRunLoopCommonModes]; _fade = tm;
}
- (void)setMeterHover:(BOOL)h { _meterHover = h; _hover = h; [self updateThumb]; }
// strips slide sideways (Master width, scrolling): the tracking area goes away without a mouseExited, so a lit cap is checked against the real mouse (10x/s)
- (void)dropStaleHover { if (!_meterHover || !self.window) return; NSPoint p = [self convertPoint:self.window.mouseLocationOutsideOfEventStream fromView:nil];
    if (!NSPointInRect(p, NSIntersectionRect([self geom].fpanel, self.visibleRect))) [self setMeterHover:NO]; }
- (void)mouseEntered:(NSEvent *)e { [self setMeterHover:YES]; }
- (void)mouseExited:(NSEvent *)e { [self setMeterHover:NO]; }
- (void)viewDidMoveToWindow { [super viewDidMoveToWindow]; if (!self.window) { [_fade invalidate]; _fade = nil; [self endScrollEdit]; [self endLevelEdit]; [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(applyPendingJump) object:nil]; } }
// v551: open hand over the fader cap, closed hand while dragging
- (NSRect)capZone { RBXGeom g = [self geom]; double fy = [self yForDB:MAX(rbx_A() ? -200 : -60, MIN(6, _levelDB)) geom:g];
    if (rbx_vtier() >= 1) return g.fpanel;      // v650: the fader is over the levels, drag anywhere on the meter
    if (rbx_A()) return NSMakeRect(g.fpanel.origin.x + 1, fy - 19, 24, 38);
    return NSIntersectionRect(NSMakeRect(g.fpanel.origin.x, fy - 17, g.fpanel.size.width, 34), g.fpanel); }
- (void)resetCursorRects { if (!_dragging && !_dim) [self addCursorRect:[self capZone] cursor:[NSCursor openHandCursor]]; }
- (void)levelMoved { [self.window invalidateCursorRectsForView:self]; }
- (void)refusedLevel {
    rbm_trimClearKey(_trimKey); _trimKey = nil; _trim = NO;
    if ([_levelUID isEqual:_uid]) {
        NSNumber *value = rbx_currentLevel(_levelRoot, _levelKey, _uid, _levelClip);
        if (value) _levelDB = value.doubleValue;
    }
    self.needsDisplay = YES; [self levelMoved];
}
- (void)beginLevelEdit {
    if (_levelEditing) return;
    _levelRoot = rbm_root(); _levelKey = seqKeyOf(_levelRoot); _levelUID = [_uid copy];
    _levelClip = rbx_levelOwner(_levelRoot, _levelKey, _levelUID);
    if (!_levelClip || gEditDepth) { [self refusedLevel]; return; }
    rbm_begin(@"Set Bus Level"); _levelEditing = YES; _dB0 = _levelDB;
    BOOL playing = NO; @try { playing = bool0(activeTimeline(), "isPlaying"); } @catch (id x) {}
    _trim = playing && isfinite(_dB0) && _dB0 > -95 && rbm_trimBegin(_levelUID);
    _trimKey = _trim ? rbm_meterKey(_levelRoot, _levelUID) : nil;
}
- (void)setLiveDB:(double)dB {
    if (!_levelEditing) return;
    if (dB < -59.95) dB = -100;
    if (![_levelUID isEqual:_uid] || !rbx_liveLevel(_levelRoot, _levelKey, _levelUID, _levelClip,
                                                      dB, _levelDB, _dB0, _trimKey)) {
        [self refusedLevel]; return;
    }
    _levelDB = dB; self.needsDisplay = YES; [self levelMoved];
}
- (void)endLevelEdit {
    if (!_levelEditing) return;
    _levelEditing = NO;
    NSString *result = rbm_end();
    BOOL playing = NO; @try { playing = bool0(activeTimeline(), "isPlaying"); } @catch (id x) {}
    if (![result hasPrefix:@"edit ended:"] || !_levelClip ||
        _levelClip != rbx_levelOwner(_levelRoot, _levelKey, _levelUID)) [self refusedLevel];
    if (_trim && !playing) rbm_trimClearKey(_trimKey);
    _trim = NO; _trimKey = nil;
}
// soft stop at 0 dB: 3 px of travel hold the fader at unity in each direction
- (double)detentY:(double)raw geom:(RBXGeom)g { double y0 = [self yForDB:0 geom:g], d = raw - y0; return fabs(d) <= 3 ? y0 : raw - copysign(3, d); }
- (double)rawForY:(double)y geom:(RBXGeom)g { double y0 = [self yForDB:0 geom:g], d = y - y0; return fabs(d) < 0.5 ? y0 : y + copysign(3, d); }
- (void)applyPendingJump {
    if (!_pendJump) return; _pendJump = NO;
    if (!_levelClip || ![_levelUID isEqual:_uid] ||
        _levelClip != rbx_levelOwner(_levelRoot, _levelKey, _levelUID)) { [self refusedLevel]; return; }
    RBXGeom g = [self geom]; double y0 = [self yForDB:0 geom:g], y = fabs(_pendP.y - y0) <= 3 ? y0 : _pendP.y;      // a jump lands where clicked (snaps only within 3 px of 0 dB)
    [self beginLevelEdit]; [self setLiveDB:[self dBForY:y geom:g]]; [self endLevelEdit];
}
- (void)mouseDown:(NSEvent *)e {
    @try {
        NSPoint p = [self convertPoint:e.locationInWindow fromView:nil]; RBXGeom g = [self geom];
        id clickRoot = rbm_root();
        NSString *clickKey = seqKeyOf(clickRoot), *clickUID = [_uid copy];
        if (_field) [self cancelField];
        [self endScrollEdit];
        BOOL dbl = e.clickCount >= 2 || (_lastDownT > 0 && e.timestamp - _lastDownT < [NSEvent doubleClickInterval] && hypot(p.x - _lastDownP.x, p.y - _lastDownP.y) < 6);   // own timing too: the first click after a window activation can come with clickCount 1
        _lastDownT = dbl ? 0 : e.timestamp; _lastDownP = p;
        {   // v641: mixes hidden = show them first, then go on with this same click
            BOOL menu = rbx_A() && NSPointInRect(p, g.fx) && (e.modifierFlags & NSEventModifierFlagControl);      // the context menu's items check for themselves
            BOOL edit = (NSPointInRect(p, g.fx) && !menu) || NSPointInRect(p, g.arm) || NSPointInRect(p, g.mute) || (!_isMaster && NSPointInRect(p, g.solo)) || NSPointInRect(p, NSInsetRect(g.panPanel, -2, -2)) || NSPointInRect(p, g.dbPanel) || (NSPointInRect(p, g.fpanel) && !(rbx_A() && NSPointInRect(p, g.peak)));
            if (edit && (!clickUID || ![clickUID isEqual:_uid] ||
                !rbx_reveal(clickRoot, clickKey, clickUID, [NSString stringWithFormat:@"click on %@", _roleName]) ||
                ![clickUID isEqual:_uid])) { NSBeep(); return; }
        }
        if (rbx_A() && NSPointInRect(p, g.fx)) {      // v563 slot box: slot = controls (option: bypass), "+" = add menu, "N more" / empty = popover
            NSInteger k = [self slotAt:p];
            if (k >= 0) { if (e.modifierFlags & NSEventModifierFlagControl) { [self popSlotMenu:k event:e]; return; } if (e.modifierFlags & NSEventModifierFlagOption) [self toggleSlot:k]; else [self openSlot:k]; }
            else if (k == -2) [self showAddMenu];
            else [self showFx];
            return;
        }
        if (rbx_A() && NSPointInRect(p, g.peak)) { [self resetPeak]; return; }
        if (rbx_A() && NSPointInRect(p, g.plate)) { if (gRBXMixView) ((void(*)(id,SEL,id))objc_msgSend)(gRBXMixView, @selector(pinSel:), _uid); return; }      // v611: name plate = highlight this strip (mixer only)
        if (!rbx_A() && !_isMaster && NSPointInRect(p, g.fx)) { [self showFx]; return; }
        if (NSPointInRect(p, g.arm)) { [RBBusModel setArmed:![RBBusModel isArmedForRole:_uid] forRole:_uid]; self.needsDisplay = YES; return; }
        if (NSPointInRect(p, g.mute)) { if (rbx_setMuted(_uid, !_muted)) _muted = !_muted; else NSBeep(); self.needsDisplay = YES; [[RBMixerCtl shared] performSelector:@selector(slowSoon) withObject:nil afterDelay:0.1]; return; }
        if (!_isMaster && NSPointInRect(p, g.solo)) { rbx_setSolo(_uid, !_soloed); _soloed = !_soloed; self.needsDisplay = YES; [[RBMixerCtl shared] performSelector:@selector(slowSoon) withObject:nil afterDelay:0.1]; return; }
        if (NSPointInRect(p, NSInsetRect(g.panPanel, -2, -2))) {      // master too: a balance control on the stereo sum
            if (dbl) { [RBBusModel beginEdit:@"Set Bus Pan"]; if ([RBBusModel hasPanKeysForRole:_uid]) [RBBusModel clearPanKeysForRole:_uid]; NSString *pr = [RBBusModel setPan:0 forRole:_uid]; rb_log(@"pan reset %@ -> %@", _uid, pr); [RBBusModel endEdit]; _pan = 0; self.needsDisplay = YES; return; }
            if (e.modifierFlags & NSEventModifierFlagOption) { [RBBusModel beginEdit:@"Set Bus Pan Keyframe"]; [RBBusModel setPan:_pan atSeconds:rbx_now() forRole:_uid]; [RBBusModel endEdit]; self.needsDisplay = YES; return; }      // option-click = pan key at the playhead
            _panDrag = YES; _panY0 = p.x; _pan0 = _pan; [RBBusModel beginEdit:@"Set Bus Pan"]; self.needsDisplay = YES; return;
        }
        if (NSPointInRect(p, g.dbPanel)) { [self beginField:g.dbPanel]; return; }
        if (NSPointInRect(p, g.fpanel)) {
            [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(applyPendingJump) object:nil]; _pendJump = NO;
            if (dbl) { [self beginLevelEdit]; [self setLiveDB:0]; [self endLevelEdit]; return; }      // one undo step: the first click of a double-click moved nothing
            double fy = [self yForDB:MAX(rbx_A() ? -200 : -60, MIN(6, _levelDB)) geom:g];
            _dragging = YES; [self updateThumb]; [self beginLevelEdit];
            if (!_handPushed) { [[NSCursor closedHandCursor] push]; _handPushed = YES; } [self.window invalidateCursorRectsForView:self];
            if (fabs(p.y - fy) <= (rbx_A() ? 19 : 17) || rbx_vtier() >= 1) { _virtY = [self rawForY:fy geom:g]; _lastPY = p.y; }      // grabbed the cap: keep the offset
            else { _pendJump = YES; _pendP = p; }      // click on the track: jump on the first drag, or after the double-click time
            self.needsDisplay = YES; return;
        }
    } @catch (id x) { rb_log(@"mixer strip mouseDown exception %@", x); [self endDrag]; }
}
- (void)mouseDragged:(NSEvent *)e {
    if (_panDrag) { @try { NSPoint p = [self convertPoint:e.locationInWindow fromView:nil]; double v = MAX(-100, MIN(100, _pan0 + (p.x - _panY0) * 2.0)); if (fabs(v) < 3) v = 0; [RBBusModel panDragTo:v currentPan:_pan forRole:_uid]; _pan = v; self.needsDisplay = YES; } @catch (id x) { rb_log(@"pan drag exception %@", x); } return; }
    if (!_dragging) return;
    @try {
        NSPoint p = [self convertPoint:e.locationInWindow fromView:nil]; RBXGeom g = [self geom];
        if (_pendJump) { _pendJump = NO; _virtY = [self rawForY:p.y geom:g]; _lastPY = p.y; }      // jump to the pointer, then track it
        else {
            BOOL fine = (e.modifierFlags & (NSEventModifierFlagShift | NSEventModifierFlagOption)) != 0;      // shift or option: quarter speed
            _virtY += (p.y - _lastPY) * (fine ? 0.25 : 1.0); _lastPY = p.y;
        }
        _virtY = MAX(NSMinY(g.track) - 3, MIN(NSMaxY(g.track) + 3, _virtY));
        [self setLiveDB:[self dBForY:[self detentY:_virtY geom:g] geom:g]];
    }
    @catch (id x) { rb_log(@"mixer strip drag exception %@", x); [self endDrag]; }
}
- (void)endDrag { if (_panDrag) { _panDrag = NO; [RBBusModel endEdit]; self.needsDisplay = YES; }
    if (_handPushed) { [NSCursor pop]; _handPushed = NO; }
    if (_dragging) {
        _dragging = NO; [self endLevelEdit]; [self updateThumb]; self.needsDisplay = YES; [self.window invalidateCursorRectsForView:self];
        if (_pendJump) [self performSelector:@selector(applyPendingJump) withObject:nil afterDelay:[NSEvent doubleClickInterval]];      // a plain click on the track: jump unless a second click follows
    } }
- (void)mouseUp:(NSEvent *)e { @try { [self endDrag]; } @catch (id x) { rb_log(@"mixer strip mouseUp exception %@", x); } }
// v551: scroll wheel / trackpad over the meter: 0.5 dB per wheel notch, 20 pt per dB on a trackpad; shift/option = quarter
- (void)scrollWheel:(NSEvent *)e {
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil]; RBXGeom g = [self geom];
    double dy = e.scrollingDeltaY, dx = e.scrollingDeltaX;
    if (_dim || rbx_hiddenNow() || !NSPointInRect(p, g.fpanel) || _dragging || _panDrag || fabs(dx) > fabs(dy) || dy == 0) { [super scrollWheel:e]; return; }
    @try {
        if (e.isDirectionInvertedFromDevice) dy = -dy;      // natural scrolling: swipe up = louder
        double d = e.hasPreciseScrollingDeltas ? dy / 20.0 : dy * 0.5;
        if (e.modifierFlags & (NSEventModifierFlagShift | NSEventModifierFlagOption)) d *= 0.25;
        double cur = _levelDB < -59.9 ? -60 : _levelDB, nv = MAX(-60, MIN(6, cur + d));
        if ((cur < -0.001 && nv > 0.001) || (cur > 0.001 && nv < -0.001)) nv = 0;      // soft stop at 0 dB
        if (!_scrollEdit) { _scrollEdit = YES; [self beginLevelEdit]; [self updateThumb]; }
        [self setLiveDB:nv];
        [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(endScrollEdit) object:nil];
        [self performSelector:@selector(endScrollEdit) withObject:nil afterDelay:0.4];      // one undo step per scroll gesture
    } @catch (id x) { rb_log(@"mixer strip scroll exception %@", x); [self endScrollEdit]; }
}
- (void)endScrollEdit {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(endScrollEdit) object:nil];
    if (!_scrollEdit) return; _scrollEdit = NO; [self endLevelEdit]; [self updateThumb];
}

// ---- dB field ----
- (void)beginField:(NSRect)r {
    _fieldRoot = rbm_root(); _fieldKey = seqKeyOf(_fieldRoot); _fieldUID = [_uid copy];
    _fieldClip = rbx_levelOwner(_fieldRoot, _fieldKey, _fieldUID);
    if (!_fieldClip) return;
    _field = [[NSTextField alloc] initWithFrame:r]; _field.font = [NSFont monospacedDigitSystemFontOfSize:10 weight:NSFontWeightRegular]; _field.alignment = NSTextAlignmentCenter;
    _field.bezeled = NO; _field.drawsBackground = YES; _field.backgroundColor = rbx_rgb(12, 12, 14, 1); _field.textColor = [NSColor whiteColor]; _field.focusRingType = NSFocusRingTypeNone;
    _field.stringValue = rbx_dbText(_levelDB); _field.target = self; _field.action = @selector(commitField:); _field.delegate = (id)self;
    [self addSubview:_field]; [self.window makeFirstResponder:_field]; [_field selectText:nil];
}
- (void)cancelField { if (_field) { NSTextField *f = _field; _field = nil; [f removeFromSuperview]; [self.window makeFirstResponder:nil]; self.needsDisplay = YES; } }
- (void)commitField:(NSTextField *)f {
    if (!gEnabled || !_fieldRoot || _fieldRoot != rbm_root()) { [self cancelField]; return; }
    NSString *s = [f.stringValue lowercaseString]; double dB = [s doubleValue]; BOOL inf = [s containsString:@"inf"] || [s containsString:@"∞"];
    [self cancelField];
    if (!inf && s.length == 0) return;
    if (!_fieldClip || ![_fieldUID isEqual:_uid] ||
        _fieldClip != rbx_levelOwner(_fieldRoot, _fieldKey, _fieldUID)) return;
    [self beginLevelEdit]; [self setLiveDB:inf ? -100 : MAX(-96, MIN(kRBLaneMaxDB, dB))]; [self endLevelEdit];
}
- (void)controlTextDidEndEditing:(NSNotification *)n { if (_field && n.object == _field) { NSInteger mv = [n.userInfo[@"NSTextMovement"] integerValue]; if (mv == NSReturnTextMovement) return; [self cancelField]; } }
- (BOOL)control:(NSControl *)c textView:(NSTextView *)tv doCommandBySelector:(SEL)sel { if (sel == @selector(cancelOperation:)) { [self cancelField]; return YES; } return NO; }

// ---- effects popover ----
- (void)closePopover { if (_pop) { [_pop close]; _pop = nil; } }
- (void)showFx { [self showFxExpanding:-1]; }
- (void)showFxExpanding:(NSInteger)i {
    if (_pop.shown) { [self closePopover]; if (i < 0) return; }
    RBMixerFxVC *vc = [RBMixerFxVC new]; vc.uid = _uid; vc.roleName = _roleName; [vc view]; [vc reloadRows];
    _pop = [[NSPopover alloc] init]; _pop.behavior = NSPopoverBehaviorTransient; _pop.contentViewController = vc; _pop.animates = NO; vc.pop = _pop; [vc reloadRows];
    if (i >= 0) [vc expand:(NSUInteger)i];
    [_pop showRelativeToRect:[self geom].fx ofView:self preferredEdge:NSRectEdgeMaxY];
}
// ---- v563: fx slot box actions ----
- (void)fxChanged { [[RBMixerCtl shared] performSelector:@selector(slowSoon) withObject:nil afterDelay:0.05]; }
- (void)openSlot:(NSInteger)k {      // the effect's own window (Edit…), or its parameter rows in the popover when it has none
    if (!rbx_ensureShown(_uid, @"effect slot")) return;
    NSString *r = [RBBusModel openEffectAt:(NSUInteger)k forRole:_uid]; rb_log(@"mixer: slot %ld of %@ -> %@", (long)k, _roleName, r);
    if ([r hasPrefix:@"no-window"]) [self showFxExpanding:k];
}
- (void)toggleSlot:(NSInteger)k {
    if (!rbx_ensureShown(_uid, @"effect slot")) return;
    if (k < 0 || k >= (NSInteger)_fxList.count) return; BOOL on = [_fxList[k][@"on"] boolValue];
    NSString *r = [RBBusModel setEffectAt:(NSUInteger)k enabled:!on forRole:_uid]; rb_log(@"mixer: slot %ld bypass -> %@", (long)k, r);
    NSMutableArray *l = [_fxList mutableCopy]; NSMutableDictionary *d = [l[k] mutableCopy]; d[@"on"] = @(!on); l[k] = d; self.fxList = l; [self fxChanged];
}
- (NSMenu *)slotMenu:(NSInteger)k {
    NSMenu *m = [[NSMenu alloc] initWithTitle:@"Effect"];
    if (k >= 0 && k < (NSInteger)_fxList.count) {
        BOOL on = [_fxList[k][@"on"] boolValue];
        NSMenuItem *a = [m addItemWithTitle:@"Show Controls" action:@selector(slotMenuOpen:) keyEquivalent:@""]; a.target = self; a.tag = k;
        a = [m addItemWithTitle:on ? @"Bypass" : @"Turn On" action:@selector(slotMenuToggle:) keyEquivalent:@""]; a.target = self; a.tag = k;
        a = [m addItemWithTitle:@"Remove" action:@selector(slotMenuRemove:) keyEquivalent:@""]; a.target = self; a.tag = k;
        [m addItem:[NSMenuItem separatorItem]];
    }
    NSMenuItem *add = [m addItemWithTitle:@"Add Effect" action:nil keyEquivalent:@""]; add.submenu = rbx_addMenu(nil, self, @selector(addFxPicked:));
    return m;
}
- (void)slotMenuOpen:(NSMenuItem *)it { [self openSlot:it.tag]; }
- (void)slotMenuToggle:(NSMenuItem *)it { [self toggleSlot:it.tag]; }
- (void)slotMenuRemove:(NSMenuItem *)it { if (!rbx_ensureShown(_uid, @"remove effect")) return; NSString *r = [RBBusModel removeEffectAt:(NSUInteger)it.tag forRole:_uid]; rb_log(@"mixer: slot %ld removed -> %@", (long)it.tag, r); [self fxChanged]; }
- (void)popSlotMenu:(NSInteger)k event:(NSEvent *)e { NSMenu *m = [self slotMenu:k]; dispatch_async(dispatch_get_main_queue(), ^{ [NSMenu popUpContextMenu:m withEvent:e forView:self]; }); }
- (NSMenu *)menuForEvent:(NSEvent *)e {
    if (!rbx_A()) return [super menuForEvent:e];
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil]; if (!NSPointInRect(p, [self geom].fx)) return nil;
    NSInteger k = [self slotAt:p]; return [self slotMenu:k >= 0 ? k : -1];
}
- (NSMenu *)openAddMenu { return _addMenu; }
- (void)showAddMenu {      // popped up on the next turn so the click (and a bridge call) returns first
    NSMenu *m = rbx_addMenu(nil, self, @selector(addFxPicked:)); _addMenu = m;
    NSRect r = [self rectFor:@"slotadd"];
    dispatch_async(dispatch_get_main_queue(), ^{ [m popUpMenuPositioningItem:nil atLocation:NSMakePoint(r.origin.x, NSMaxY(r) + 2) inView:self]; if (self->_addMenu == m) self->_addMenu = nil; });
}
- (void)addFxPicked:(NSMenuItem *)it { if (!rbx_ensureShown(_uid, @"add effect")) return; NSString *r = [RBBusModel addEffectID:it.representedObject forRole:_uid]; rb_log(@"mixer: add effect %@ on %@ -> %@", it.representedObject, _roleName, r); [self fxChanged]; }
@end

// ---------- the left column (roles list, styled like the Roles index) ----------
@interface RBMixerListView : NSView
@property (copy) NSArray *rows;           // @{ name, uid, color, kind: master|main|sub }
@property (copy) NSSet *shown;            // lowercase role names with their timeline lane on
@property (copy) void (^onKeyframe)(NSDictionary *row);
@property (copy) void (^onReorder)(NSString *uid, NSString *beforeUID);      // v230: drag a role row; beforeUID nil = to the end
- (NSInteger)dropIndexForPoint:(NSPoint)p;
- (void)dragRow:(NSInteger)from to:(NSInteger)to;       // test hook: same path as the mouse
- (NSRect)rectOfRow:(NSUInteger)i glyph:(NSString *)g;
@end
static const CGFloat kRBXRowH = 28;      // 26 row + 2 gap
@implementation RBMixerListView { NSInteger _dragRow, _dropAt; NSPoint _downP; BOOL _dragging; }
- (BOOL)isFlipped { return YES; }
- (NSInteger)dropIndexForPoint:(NSPoint)p {
    NSInteger i = (NSInteger)floor((p.y + kRBXRowH / 2) / kRBXRowH); i = MAX(0, MIN((NSInteger)_rows.count, i));
    while (i < (NSInteger)_rows.count && ![_rows[i][@"kind"] isEqual:@"main"]) i++;      // drop only between role rows (never inside a role's subroles or above Master)
    return i;
}
- (void)dragRow:(NSInteger)from to:(NSInteger)to {
    if (from < 0 || from >= (NSInteger)_rows.count || to < 0 || to > (NSInteger)_rows.count || ![_rows[from][@"kind"] isEqual:@"main"]) return;
    NSInteger nx = from + 1; while (nx < (NSInteger)_rows.count && ![_rows[nx][@"kind"] isEqual:@"main"]) nx++;
    if (to == from || to == nx) return;
    while (to < (NSInteger)_rows.count && ![_rows[to][@"kind"] isEqual:@"main"]) to++;
    NSString *uid = _rows[from][@"uid"]; NSString *before = to < (NSInteger)_rows.count ? _rows[to][@"uid"] : nil;
    if (_onReorder) _onReorder(uid, before);
}
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (NSRect)rectOfRow:(NSUInteger)i glyph:(NSString *)g {
    CGFloat W = self.bounds.size.width, y = i * kRBXRowH;
    if ([g isEqual:@"lanes"]) return NSMakeRect(W - 8 - 11, y + 7, 11, 12);
    if ([g isEqual:@"kf"]) return NSZeroRect;          // the lane keyframe button is gone (custom drawn lane is off)
    return NSMakeRect(0, y, W, kRBXRowH - 2);
}
- (void)drawRect:(NSRect)dirty {
    @try {
    NSUInteger i = 0;
    for (NSDictionary *r in _rows) {
        NSRect row = [self rectOfRow:i glyph:@"row"]; BOOL sub = [r[@"kind"] isEqual:@"sub"];
        [(sub ? rbx_rgb(37, 37, 39, 1) : rbx_rgb(46, 46, 49, 1)) setFill]; [[NSBezierPath bezierPathWithRoundedRect:row xRadius:3 yRadius:3] fill];
        NSColor *c = r[@"color"]; [c setFill];
        CGFloat tx;
        if (sub) { [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(row.origin.x + 12, row.origin.y + 4, 4, 18) xRadius:2 yRadius:2] fill]; tx = row.origin.x + 12 + 4 + 7; }
        else { [NSGraphicsContext saveGraphicsState]; NSRectClip(NSMakeRect(row.origin.x, row.origin.y, 4, row.size.height)); [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(row.origin.x, row.origin.y, 10, row.size.height) xRadius:3 yRadius:3] fill]; [NSGraphicsContext restoreGraphicsState]; tx = row.origin.x + 4 + 7; }
        NSRect lg = [self rectOfRow:i glyph:@"lanes"];
        NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new]; ps.lineBreakMode = NSLineBreakByTruncatingTail;
        NSDictionary *a = @{ NSFontAttributeName: [NSFont systemFontOfSize:12], NSForegroundColorAttributeName: rbx_rgb(224, 224, 226, 1), NSParagraphStyleAttributeName: ps };
        [r[@"name"] drawInRect:NSMakeRect(tx, NSMidY(row) - 8, NSMinX(lg) - 7 - tx, 16) withAttributes:a];
        NSBezierPath *gl = [NSBezierPath bezierPath]; for (int k = 0; k < 3; k++) { [gl moveToPoint:NSMakePoint(lg.origin.x + 1.5 + k * 4, lg.origin.y + 1)]; [gl lineToPoint:NSMakePoint(lg.origin.x + 1.5 + k * 4, lg.origin.y + 11)]; }
        gl.lineWidth = 1.8; [rbx_rgb(176, 176, 180, 1) setStroke]; [gl stroke];
        i++;
    }
    if (_dragging) { CGFloat y = _dropAt * kRBXRowH - 2; [rbx_rgb(235, 236, 240, 1) setFill]; NSRectFill(NSMakeRect(0, MAX(0, y), self.bounds.size.width, 2)); NSRect rr = [self rectOfRow:_dragRow glyph:@"row"]; [rbx_rgb(255, 255, 255, 0.12) setFill]; NSRectFill(rr); }
    } @catch (id e) { rb_log(@"mixer list draw exception %@", e); }
}
- (void)mouseDown:(NSEvent *)e {
    @try {
        NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
        _dragRow = -1; _dragging = NO; _downP = p;
        for (NSUInteger i = 0; i < _rows.count; i++) if (NSPointInRect(p, [self rectOfRow:i glyph:@"row"]) && [_rows[i][@"kind"] isEqual:@"main"]) _dragRow = i;
    } @catch (id x) { rb_log(@"mixer list mouseDown exception %@", x); }
}
- (void)mouseDragged:(NSEvent *)e {
    if (_dragRow < 0) return; NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    if (!_dragging && fabs(p.y - _downP.y) < 5) return;
    _dragging = YES; _dropAt = [self dropIndexForPoint:p]; self.needsDisplay = YES;
}
- (void)mouseUp:(NSEvent *)e {
    if (!_dragging) return; _dragging = NO; NSInteger from = _dragRow, to = _dropAt; _dragRow = -1; self.needsDisplay = YES; [self dragRow:from to:to];
}
@end

// ---------- strip area: frames, role top bars, group outlines ----------
@interface RBMixerDoc : NSView
@property (readonly) CGFloat contentWidth;
- (CGFloat)minHeightA;
@end
@implementation RBMixerDoc { NSMutableArray *_shapes; CGFloat _cw; }
- (BOOL)isFlipped { return YES; }
- (CGFloat)contentWidth { return _cw; }
- (NSRect)discRectFor:(NSRect)rb { return NSMakeRect(NSMaxX(rb) - kRBXBorder / 2 - 9, NSMinY(rb), 18, kRBXBorder); }      // v549: centred over the role strip's right border, in its top border (top-right corner)
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (RBMixerStrip *)discStripAt:(NSPoint)p {
    if (rbx_A()) { for (NSDictionary *s in _shapes) if ([s[@"k"] isEqual:@"bar"] && NSPointInRect(p, [s[@"r"] rectValue])) return s[@"strip"]; return nil; }
    for (NSDictionary *s in _shapes) if ([s[@"k"] isEqual:@"group"] && NSPointInRect(p, NSInsetRect([self discRectFor:[s[@"role"] rectValue]], -6, -5))) return s[@"strip"];
    return nil;
}
- (void)mouseDown:(NSEvent *)e { RBMixerStrip *st = [self discStripAt:[self convertPoint:e.locationInWindow fromView:nil]]; if (st.onDisclose) st.onDisclose(st.uid); }
// v596 (Brian 2026-11-23): a plain mouse wheel / vertical swipe scrolls the strips sideways (strips over a meter keep the wheel for the fader;
// horizontal swipes and Shift-wheel go to the scroll view as usual). Only when nothing needs vertical scrolling. The overlay scroller flashes.
- (void)scrollWheel:(NSEvent *)e {
    NSScrollView *sv = self.enclosingScrollView; NSClipView *cv = sv.contentView;
    double dx = e.scrollingDeltaX, dy = e.scrollingDeltaY;
    if (!rbx_A() || !sv || !cv || fabs(dy) <= fabs(dx) || self.frame.size.height > cv.bounds.size.height + 1) { [super scrollWheel:e]; return; }
    @try {
        double d = e.hasPreciseScrollingDeltas ? dy : dy * 24.0;      // a wheel notch = one "line" = 24 pt
        double maxX = MAX(0, self.frame.size.width - cv.bounds.size.width);
        NSPoint o = cv.bounds.origin; double nx = MAX(0, MIN(maxX, o.x - d));
        if (fabs(nx - o.x) < 0.01) return;
        [cv scrollToPoint:NSMakePoint(nx, o.y)]; [sv reflectScrolledClipView:cv]; [sv flashScrollers];
    } @catch (id x) { rb_log(@"mixer doc wheel exception %@", x); }
}
// v563 Logic A: columns of 72 px strips, 3 px apart; a role with subroles gets an 18 px "▾ Role" bar over its strips (A: no bar otherwise, the row is kept)
- (void)layoutA {
    const CGFloat W = kRBXStripWA, G = kRBXGapA, top = 6, sy = gRBXVert ? gRBXVSy : top;      // v650/v653: no role bars in either layout
    const CGFloat pl = rbx_masterRight() ? 8 : kRBXDivGap, pr = rbx_masterRight() ? kRBXDivGap : 8;      // small gap on the divider side
    CGFloat x = pl, H = gRBXVert ? gRBXVH : MAX(kRBXFixedA + kRBXMinMeterA, self.bounds.size.height - sy - 8); _shapes = [NSMutableArray array];
    NSArray *subs = [self.subviews copy]; NSUInteger n = subs.count;
    for (NSUInteger i = 0; i < n; i++) {
        if (![subs[i] isKindOfClass:[RBMixerStrip class]]) continue; RBMixerStrip *st = subs[i]; if (st.isSub) continue;
        st.frame = NSMakeRect(x, sy, W, H); CGFloat cx = x + W;
        for (NSUInteger j = i + 1; j < n && [subs[j] isKindOfClass:[RBMixerStrip class]] && ((RBMixerStrip *)subs[j]).isSub && [((RBMixerStrip *)subs[j]).parentUID isEqual:st.uid]; j++) { cx += G; ((NSView *)subs[j]).frame = NSMakeRect(cx, sy, W, H); cx += W; }
        if (NO) { NSRect bar = NSMakeRect(x, top, cx - x, kRBXBarHA); st.barRect = bar; [_shapes addObject:@{ @"k": @"bar", @"r": [NSValue valueWithRect:bar], @"c": st.color ?: rbx_rgb(138, 141, 147, 1), @"strip": st }]; }
        else st.barRect = NSZeroRect;      // style B: every strip gets the bar with its name
        x = cx + G;
    }
    _cw = x - G + pr; self.needsDisplay = YES;
}
- (CGFloat)minHeightA { if (gRBXVert) return 20; return 6 + kRBXFixedA + kRBXMinMeterA + 8; }
- (void)resizeSubviewsWithOldSize:(NSSize)o {
    if (rbx_A()) { [self layoutA]; return; }
    const CGFloat B = kRBXBorder, W = kRBXStripW, pad = 8, top = pad;
    CGFloat x = pad, H = MAX(330, self.bounds.size.height - 2 * pad); _shapes = [NSMutableArray array];
    NSArray *subs = [self.subviews copy]; NSUInteger n = subs.count;
    for (NSUInteger i = 0; i < n; i++) {
        if (![subs[i] isKindOfClass:[RBMixerStrip class]]) continue; RBMixerStrip *st = subs[i];
        NSMutableArray *kids = [NSMutableArray array];
        for (NSUInteger j = i + 1; j < n && [subs[j] isKindOfClass:[RBMixerStrip class]] && ((RBMixerStrip *)subs[j]).isSub && [((RBMixerStrip *)subs[j]).parentUID isEqual:st.uid]; j++) [kids addObject:subs[j]];
        if (st.isSub) continue;      // placed with its role
        NSRect box = NSMakeRect(x, top, W + 2 * B, H);
        st.frame = NSInsetRect(box, B, B);
        if (!kids.count && !st.hasKids) { [_shapes addObject:@{ @"k": @"full", @"r": [NSValue valueWithRect:box], @"c": st.color }]; x = NSMaxX(box) + kRBXGroupGap; continue; }
        CGFloat kx = NSMaxX(box) + kRBXKidGap; NSMutableArray *kr = [NSMutableArray array];
        if (!st.kidsOpen) { [_shapes addObject:@{ @"k": @"group", @"r": [NSValue valueWithRect:box], @"role": [NSValue valueWithRect:box], @"kids": @[], @"c": st.color, @"strip": st }]; x = NSMaxX(box) + kRBXGroupGap; continue; }
        for (RBMixerStrip *k in kids) {
            NSRect kb = NSMakeRect(kx, top + B + kRBXKidTop, W + 2 * B, H - B - kRBXKidTop);
            k.frame = NSInsetRect(kb, B, B); [kr addObject:@{ @"r": [NSValue valueWithRect:kb], @"c": k.color ?: st.color }]; kx = NSMaxX(kb) + kRBXKidGap;
        }
        NSRect grp = NSMakeRect(x, top, kx - kRBXKidGap - x, H);
        [_shapes addObject:@{ @"k": @"group", @"r": [NSValue valueWithRect:grp], @"role": [NSValue valueWithRect:box], @"kids": kr, @"c": st.color, @"strip": st }];
        x = NSMaxX(grp) + kRBXGroupGap;
    }
    _cw = x - kRBXGroupGap + pad; self.needsDisplay = YES;
}
- (void)drawRect:(NSRect)dirty {
    if (rbx_A()) { @try {
        [rbx_rgb(30, 30, 30, 1) setFill]; NSRectFill(dirty);
        for (NSDictionary *s in _shapes) { if (![s[@"k"] isEqual:@"bar"]) continue;
            NSRect r = [s[@"r"] rectValue]; NSColor *c = s[@"c"]; RBMixerStrip *st = s[@"strip"]; NSColor *tc = rbx_plateText(c);
            [c setFill]; [[NSBezierPath bezierPathWithRoundedRect:r xRadius:5 yRadius:5] fill];
            NSBezierPath *t = [NSBezierPath bezierPath]; CGFloat tx = r.origin.x + 6, cy = NSMidY(r);      // white triangle: down = subroles shown, right = folded
            if (st.kidsOpen) { [t moveToPoint:NSMakePoint(tx + 0.5, cy - 3)]; [t lineToPoint:NSMakePoint(tx + 8.5, cy - 3)]; [t lineToPoint:NSMakePoint(tx + 4.5, cy + 3)]; }
            else { [t moveToPoint:NSMakePoint(tx + 2, cy - 4)]; [t lineToPoint:NSMakePoint(tx + 2, cy + 4)]; [t lineToPoint:NSMakePoint(tx + 8, cy)]; }
            [t closePath]; [[NSColor whiteColor] setFill]; [t fill];
            NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new]; ps.lineBreakMode = NSLineBreakByTruncatingTail;
            NSDictionary *a = @{ NSFontAttributeName: [NSFont systemFontOfSize:10 weight:NSFontWeightBold], NSForegroundColorAttributeName: tc, NSParagraphStyleAttributeName: ps };
            CGFloat lx = tx + 9 + 4; [st.roleName ?: @"" drawInRect:NSMakeRect(lx, cy - 7, NSMaxX(r) - 6 - lx, 14) withAttributes:a];
        }
    } @catch (id e) { rb_log(@"mixer doc drawA exception %@", e); } return; }
    @try {
    [rbx_rgb(27, 27, 28, 1) setFill]; NSRectFill(dirty);
    for (NSDictionary *s in _shapes) {
        NSRect r = [s[@"r"] rectValue]; NSColor *c = s[@"c"] ?: rbx_rgb(138, 141, 147, 1);
        if ([s[@"k"] isEqual:@"full"]) { [c setFill]; [[NSBezierPath bezierPathWithRoundedRect:r xRadius:6 yRadius:6] fill]; continue; }
        NSRect rb = [s[@"role"] rectValue]; const CGFloat B = kRBXBorder;
        // v546: every strip has the same 9 px rounded frame; a 9 px bar from inside the role's top border runs over the subroles (rounded right end); thin outline round the group
        { NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(r, -3.75, -3.75) xRadius:8 yRadius:8]; p.lineWidth = 1.5; [c setStroke]; [p stroke]; }
        [c setFill]; [[NSBezierPath bezierPathWithRoundedRect:rb xRadius:5 yRadius:5] fill];
        if (NSMaxX(r) > NSMaxX(rb) + 1) { NSRect bar = NSMakeRect(NSMinX(rb) + 30, NSMinY(r), NSMaxX(r) - NSMinX(rb) - 30, B);
            NSBezierPath *bp = [NSBezierPath bezierPath]; CGFloat br = 5;
            [bp moveToPoint:NSMakePoint(NSMinX(bar), NSMinY(bar))]; [bp lineToPoint:NSMakePoint(NSMaxX(bar) - br, NSMinY(bar))];
            [bp appendBezierPathWithArcFromPoint:NSMakePoint(NSMaxX(bar), NSMinY(bar)) toPoint:NSMakePoint(NSMaxX(bar), NSMaxY(bar)) radius:br];
            [bp appendBezierPathWithArcFromPoint:NSMakePoint(NSMaxX(bar), NSMaxY(bar)) toPoint:NSMakePoint(NSMaxX(bar) - br, NSMaxY(bar)) radius:br];
            [bp lineToPoint:NSMakePoint(NSMinX(bar), NSMaxY(bar))]; [bp closePath]; [bp fill]; }
        { RBMixerStrip *st = s[@"strip"]; NSRect d = [self discRectFor:rb]; NSBezierPath *t = [NSBezierPath bezierPath]; CGFloat cx = NSMidX(d), cy = NSMidY(d);      // disclosure triangle in the role's top border: down = subroles shown, right = folded
          if (st.kidsOpen) { [t moveToPoint:NSMakePoint(cx - 4.5, cy - 3)]; [t lineToPoint:NSMakePoint(cx + 4.5, cy - 3)]; [t lineToPoint:NSMakePoint(cx, cy + 3.5)]; }
          else { [t moveToPoint:NSMakePoint(cx - 2.5, cy - 4.5)]; [t lineToPoint:NSMakePoint(cx - 2.5, cy + 4.5)]; [t lineToPoint:NSMakePoint(cx + 3.5, cy)]; }
          [t closePath]; [rbx_rgb(201, 203, 209, 1) setFill]; [t fill]; }
        for (NSDictionary *kd in s[@"kids"]) { [(NSColor *)kd[@"c"] setFill]; [[NSBezierPath bezierPathWithRoundedRect:[kd[@"r"] rectValue] xRadius:5 yRadius:5] fill]; }
    }
    } @catch (id e) { rb_log(@"mixer doc draw exception %@", e); }
}
@end

// ---------- the mixer view ----------
@interface RBMixerView : NSView
- (void)setTab:(NSInteger)t; - (NSInteger)tab; - (NSInteger)tabAtPoint:(NSPoint)p; - (NSRect)tabRect:(NSInteger)i;
- (void)reload;                // rebuild strips and list from the open project
- (void)refreshFast;           // meters, levels (called by the controller timer)
- (void)refreshSlow;           // mute/solo/fx/lane states, role signature
- (NSArray<RBMixerStrip *> *)strips;
- (RBMixerStrip *)stripForRole:(NSString *)roleOrUID;
@property CGFloat topGap;      // v650: FCP's divider thickness between picture and mixer (drawn as a 1 px line only when > 0)
- (void)layoutAll; - (CGFloat)effMasterW;      // v617
- (void)syncHidden; - (CGFloat)bannerH; - (void)finishEdits; - (void)closePopovers;      // v641
- (RBMixerListView *)listView;
@end
static const CGFloat kRBXListW = 150, kRBXPad = 8;
static NSString *rbx_tierName(void) { static NSString *const n[5] = { @"full", @"medium", @"short", @"horizontal", @"collapsed" }; return n[MAX(0, MIN(4, gRBXTier))]; }
// v655 (Brian 2026-12-13): subroles = their role's palette colour, 10 % darker (NSUserDefaults RBSubDarken = factor, default 0.9). Used by the mixer's subrole tags AND the subrole mix clips in the timeline.
static CGFloat rb_subDarkFactor(void) { double f = [[NSUserDefaults standardUserDefaults] doubleForKey:@"RBSubDarken"]; return (f > 0.3 && f <= 1.0) ? f : 0.7; }      // 2026-12-14 Brian: keep 30 % darker
static NSColor *rb_subDarker(NSColor *c) { NSColor *q = [c colorUsingColorSpace:[NSColorSpace sRGBColorSpace]]; if (!q) return c; CGFloat f = rb_subDarkFactor();
    return [NSColor colorWithSRGBRed:q.redComponent * f green:q.greenComponent * f blue:q.blueComponent * f alpha:q.alphaComponent]; }
// v543: which colour the pane uses for a role. NSUserDefaults RBMixerColorSource: "boosted" (old: FCP hue, lifted), "clip" (FCP's clip body colour, itemBackgroundLighterColor), "checkbox" (FCP's Roles-index checkbox colour, roleOnOffCheckboxColor)
// v653 (2026-12-13, Brian): tags = EXACTLY the colour Final Cut gives the mix clip (= the role's colour in Edit Roles): scheme itemBackgroundColor, source "mix".
// New keys (the old RBMixerColorSource / RBMixerSubColorSource were written into Brian's prefs by earlier runtime switches): RBMixerTagSource / RBMixerSubTagSource.
static NSString *rbx_colorSource(void) { NSString *s = [[NSUserDefaults standardUserDefaults] stringForKey:@"RBMixerTagSource"]; return s.length ? s : @"mix"; }      // v655: back to the palette colour itself (v654 "wave" kept as an option)
static NSColor *rbx_paneColorFrom(NSString *src, NSString *uuid, NSString *name);
static NSColor *rbx_paneColor(NSString *uuid, NSString *name) { return rbx_paneColorFrom(rbx_colorSource(), uuid, name); }
// v544: subrole strips may use another source (NSUserDefaults RBMixerSubColorSource, e.g. "clip" = darker); empty = same as the roles
static NSString *rbx_subColorSource(void) { NSString *s = [[NSUserDefaults standardUserDefaults] stringForKey:@"RBMixerSubTagSource"]; return s.length ? s : @"mixsub"; }      // v655 (Brian): subroles = the palette colour, darker by RBSubDarken (default 10 %), same as subrole mix clips      // v545 default: subroles darker (clip colour)
static NSColor *rbx_paneColorFrom(NSString *src, NSString *uuid, NSString *name) { if ([src isEqual:@"boosted"]) return rbx_roleColor(uuid, name);
    @try {
        id lib = msg0(activeSequence(), "library"); Class fc = objc_getClass("FFColorForRole"); id sch = nil;
        if (lib && fc && [fc respondsToSelector:SEL_("colorSchemeForRoleUID:inLibrary:")]) sch = ((id(*)(id,SEL,id,id))objc_msgSend)((id)fc, SEL_("colorSchemeForRoleUID:inLibrary:"), uuid, lib);
        id c = msg0(sch, [src isEqual:@"clip"] ? "itemBackgroundLighterColor" : ([src isEqual:@"mix"] || [src isEqual:@"mixsub"]) ? "baseColor" : [src isEqual:@"wave"] ? "audioWaveformColor" : "roleOnOffCheckboxColor");
        if ([c isKindOfClass:[NSColor class]]) { NSColor *q = [c colorUsingColorSpace:[NSColorSpace sRGBColorSpace]] ?: c; return [src isEqual:@"mixsub"] ? rb_subDarker(q) : q; }
    } @catch (id e) {}
    return rbx_roleColor(uuid, name);
}
// v653: Master tag = the Master Mix clip's body (compound grey scheme, itemBackgroundColor) when the source is "mix"; otherwise the old fixed grey
static NSColor *rbx_masterTag(void) {
    if ([rbx_colorSource() isEqual:@"mix"] || [rbx_colorSource() isEqual:@"wave"]) @try { static id sch; if (!sch) { Class K = objc_getClass("FFRoleColorScheme"); if (K) sch = ((id(*)(id,SEL,id))objc_msgSend)([K alloc], SEL_("initWithBaseColor:"), [NSColor colorWithSRGBRed:0.408 green:0.435 blue:0.482 alpha:1]); }
        id c = msg0(sch, "baseColor"); if ([c isKindOfClass:[NSColor class]]) return [c colorUsingColorSpace:[NSColorSpace sRGBColorSpace]] ?: c; } @catch (id e) {}
    return rbx_rgb(138, 141, 147, 1);
}
static NSString *const kRBXSubsHiddenKey = @"RBMixerSubsHidden";      // v542: role uids whose subrole strips are folded in the pane (pane only, never FCP lanes)
static BOOL rbx_subsHidden(NSString *uid) { NSArray *a = [[NSUserDefaults standardUserDefaults] arrayForKey:kRBXSubsHiddenKey]; return uid && [a containsObject:uid]; }
static void rbx_setSubsHidden(NSString *uid, BOOL h) {
    if (!uid) return; NSMutableArray *a = [[[NSUserDefaults standardUserDefaults] arrayForKey:kRBXSubsHiddenKey] mutableCopy] ?: [NSMutableArray array];
    [a removeObject:uid]; if (h) [a addObject:uid]; [[NSUserDefaults standardUserDefaults] setObject:a forKey:kRBXSubsHiddenKey];
}
@implementation RBMixerView {
    NSScrollView *_listScroll, *_stripScroll; RBMixerListView *_list; RBMixerDoc *_doc; NSMutableArray *_strips; NSString *_sig; double _lastT; BOOL _dirty; NSInteger _tab;
    NSString *_selSig, *_pinUID; CFAbsoluteTime _selT;      // v611: selection -> bus highlight
    NSView *_masterBox;      // v596 (style A): Master pinned at the left, outside the scrolling strips, divider line after it
    CGFloat _divX, _outX, _gripX0, _gripW0; int _gripDrag; CGFloat _cwA;      // _gripDrag: 1 = divider, 2 = Master's outer edge; _outX = that edge (-100 = not draggable); _cwA = width of the strips
           // v617: divider x, Master width drag
    CGFloat _banner, _hdr; BOOL _hiddenUI;
    NSRect _viewRect; BOOL _edgeDrag; CGFloat _edgeY0, _edgeH0;      // v651: "View" menu in the header, top-edge resize (under the viewer)      // v650: _hdr = 24 px title row of the under-the-viewer layout
         // v641: height of the "Show Role Mixes to edit" line (0 = mixes shown), strips dimmed
}
- (CGFloat)bannerH { return _banner; }
- (BOOL)holding { if (gRBXHoldT <= 0) return NO; if (CFAbsoluteTimeGetCurrent() - gRBXHoldT < 0.6) return YES; for (RBMixerStrip *s in _strips) if ([s busy]) return YES; gRBXHoldT = 0; return NO; }
- (void)finishEdits { for (RBMixerStrip *s in _strips) [s finishEdits]; }
- (void)syncHidden {
    if (gOwnEdit || gEnforcing) return;      // our own Show / Hide is half way through
    BOOL h = rbx_hiddenNow();
    if (h && !_hiddenUI) [self finishEdits];
    if (h != _hiddenUI) { _hiddenUI = h; self.needsDisplay = YES; rb_log(@"dim: role mixes %@ -> mixer %@", h ? @"hidden" : @"shown", h ? @"dimmed (meters only)" : @"live"); }
    for (RBMixerStrip *s in _strips) s.dim = h;
    CGFloat bh = h && _strips.count ? 24 : 0; if (bh != _banner && ![self holding]) { _banner = bh; [self layoutAll]; }
}
static const CGFloat kRBXMasterBoxW = 8 + 72 + kRBXDivGap;
// Master, divider and strips are ONE block (Brian 2026-12-12): justified right beside the viewer, centred below it; when they don't fit, the strips scroll against the pinned Master.
- (CGFloat)blockX:(CGFloat)w { CGFloat fr = MAX(0, self.bounds.size.width - (8 + w + kRBXDivGap + 1 + _cwA)); return gRBXVert ? floor(fr / 2) : fr; }
- (CGFloat)stripsW:(CGFloat)w { return MAX(50, MIN(_cwA, self.bounds.size.width - (8 + w + kRBXDivGap + 1))); }
- (CGFloat)divAt:(CGFloat)w { return [self blockX:w] + (rbx_masterRight() ? [self stripsW:w] : 8 + w + kRBXDivGap); }
- (CGFloat)outAt:(CGFloat)w { return rbx_masterRight() ? [self divAt:w] + 1 + kRBXDivGap + w : [self blockX:w] + 8; }
- (CGFloat)maxMasterW { return MAX(72, MIN(300, self.bounds.size.width - 8 - kRBXDivGap - 1 - 140)); }
- (CGFloat)effMasterW { return MIN(rbx_masterW(), [self maxMasterW]); }      // v617: leave room for the other strips
- (BOOL)isFlipped { return YES; }
- (BOOL)isOpaque { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (NSArray *)strips { return _strips; }
- (RBMixerListView *)listView { return _list; }
- (instancetype)initWithFrame:(NSRect)f {
    if (!(self = [super initWithFrame:f])) return nil;
    gRBXMixView = self;
    _strips = [NSMutableArray array]; _tab = MAX(0, MIN(1, [[NSUserDefaults standardUserDefaults] integerForKey:@"RBMixerTab"]));
    _list = [[RBMixerListView alloc] initWithFrame:NSMakeRect(0, 0, kRBXListW, 100)];
    _listScroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(kRBXPad, kRBXPad, kRBXListW, 100)]; _listScroll.hasVerticalScroller = YES; _listScroll.autohidesScrollers = YES; _listScroll.drawsBackground = NO; _listScroll.documentView = _list; _listScroll.scrollerStyle = NSScrollerStyleOverlay;
    _doc = [[RBMixerDoc alloc] initWithFrame:NSMakeRect(0, 0, 400, 100)];
    _stripScroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(170, 0, 400, 100)]; _stripScroll.hasHorizontalScroller = YES; _stripScroll.autohidesScrollers = YES; _stripScroll.drawsBackground = NO; _stripScroll.documentView = _doc; _stripScroll.scrollerStyle = NSScrollerStyleOverlay;
    [self addSubview:_listScroll]; [self addSubview:_stripScroll];
    _masterBox = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, kRBXMasterBoxW, 100)]; _masterBox.hidden = YES; [self addSubview:_masterBox];
    self.autoresizesSubviews = NO;
    __weak RBMixerView *me = self;
    _list.onKeyframe = ^(NSDictionary *row) {
        NSString *nm = row[@"name"]; BOOL on = [[RBLane shownRoles] containsObject:[nm lowercaseString]];
        [RBLane setShown:!on forRole:nm]; [me refreshSlow];
    };
    _list.onReorder = ^(NSString *uid, NSString *before) { rbo_reorder(uid, before); [me reload]; };
    [self layoutAll];
    return self;
}
- (void)resizeSubviewsWithOldSize:(NSSize)o { [self layoutAll]; }
- (void)setFrame:(NSRect)f { [super setFrame:f]; [self layoutAll]; }
- (void)layoutAll {
    _hdr = rbx_A() ? (gRBXVert ? 24 : 22) : 0;      // v651: header row in both layouts (title only under the viewer; FCP's cap names the pane beside it)
    NSRect b = self.bounds; CGFloat tabsH = 22 + 6, top = _banner + _hdr, bodyH = MAX(50, b.size.height - top);
    if (rbx_A()) {
        if (gRBXVert) [self computeTier:bodyH];      // v563: no roles list, no tabs: the strips fill the pane (vertical scroll below the minimum height)
        RBMixerStrip *ms = nil; for (RBMixerStrip *s in _strips) if (s.isMaster) ms = s;
        CGFloat mw = [self effMasterW], mbw = 8 + mw + kRBXDivGap; BOOL right = rbx_masterRight();      // v617: Master width + side
        _listScroll.hidden = YES; _stripScroll.hasVerticalScroller = YES; if (_stripScroll.scrollerStyle != NSScrollerStyleOverlay) _stripScroll.scrollerStyle = NSScrollerStyleOverlay;
        CGFloat dh = MAX(bodyH, [_doc minHeightA]);
        _doc.frame = NSMakeRect(0, 0, MAX(400, _doc.frame.size.width), dh); [_doc resizeSubviewsWithOldSize:NSZeroSize]; _cwA = _doc.contentWidth;
        CGFloat sw = ms ? [self stripsW:mw] : b.size.width, dvx = [self divAt:mw];
        _divX = ms ? dvx : -100; _outX = ms && ((right && gRBXVert) || !right) && [self blockX:mw] > 1 ? [self outAt:mw] : -100;
        _stripScroll.frame = NSMakeRect(!ms ? 0 : right ? dvx - sw : dvx + 1, top, sw, bodyH);
        _doc.frame = NSMakeRect(0, 0, MAX(_cwA, sw), dh);
        { NSClipView *cv = _stripScroll.contentView; NSPoint o = cv.bounds.origin; CGFloat mxo = MAX(0, _doc.frame.size.width - cv.bounds.size.width);      // never left scrolled past the end
          if (o.x > mxo) { [cv scrollToPoint:NSMakePoint(mxo, o.y)]; [_stripScroll reflectScrolledClipView:cv]; } }
        _masterBox.hidden = !ms;
        if (ms) { const CGFloat sy = 6, bx = right ? kRBXDivGap : 8;
            _masterBox.frame = NSMakeRect(right ? dvx + 1 : dvx - mbw, top, mbw, bodyH);
            NSRect old = ms.frame;
            if (gRBXVert) ms.frame = NSMakeRect(bx, bodyH - gRBXVSy - gRBXVH, mw, gRBXVH); else
            ms.frame = NSMakeRect(bx, bodyH - sy - MAX(kRBXFixedA + kRBXMinMeterA, dh - sy - 8), mw, MAX(kRBXFixedA + kRBXMinMeterA, dh - sy - 8));      // _masterBox is not flipped: place from the top
            if (!NSEqualSizes(old.size, ms.frame.size)) { [ms updateTrackingAreas]; ms.needsDisplay = YES; } }
        [self.window invalidateCursorRectsForView:self];
        self.needsDisplay = YES; return;
    }
    _masterBox.hidden = YES;
    _listScroll.hidden = NO; _stripScroll.hasVerticalScroller = NO;
    _listScroll.frame = NSMakeRect(kRBXPad, kRBXPad + top, kRBXListW, MAX(40, bodyH - 2 * kRBXPad - tabsH));
    _list.frame = NSMakeRect(0, 0, kRBXListW, MAX(_list.rows.count * kRBXRowH, _listScroll.frame.size.height));
    CGFloat sx = kRBXPad + kRBXListW + 2 + kRBXGroupGap - kRBXPad;      // the doc has its own 8 px padding
    _stripScroll.frame = NSMakeRect(sx, top, MAX(50, b.size.width - sx), bodyH);
    CGFloat dh = _stripScroll.contentSize.height; _doc.frame = NSMakeRect(0, 0, MAX(400, _stripScroll.contentSize.width), dh); [_doc resizeSubviewsWithOldSize:NSZeroSize];
    _doc.frame = NSMakeRect(0, 0, MAX(_doc.contentWidth, _stripScroll.contentSize.width), dh);
    self.needsDisplay = YES;
}
// v650: tier from the available height (board BelowViewer-board.dc.html): the biggest tier whose meter still fits; below Short the strips become one row of name plates with level bars
- (void)computeTier:(CGFloat)content {
    static const double T[3][2] = { { 246, 90 }, { 123, 60 }, { 25, 60 } }; int t = 4; CGFloat sy = 6, sh = content - 12;
    for (int i = 0; i < 3; i++) if (content - 12 - T[i][0] >= T[i][1]) { t = i; break; }
    if (t >= 3) { CGFloat avail = MAX(10, content - 2); t = (avail >= 27 && floor((avail - 21) / 2) > 2) ? 3 : 4; sy = 1; sh = avail; }
    gRBXVSy = sy; gRBXVH = MAX(10, sh);
    if (t != gRBXTier) { gRBXTier = t; for (RBMixerStrip *st in _strips) { [st updateTrackingAreas]; st.needsDisplay = YES; [st.window invalidateCursorRectsForView:st]; } rb_log(@"vertical: tier -> %@ (content %.0f px)", rbx_tierName(), content); }
}
- (NSRect)tabRect:(NSInteger)i { NSRect b = self.bounds; CGFloat w = (kRBXListW - 3) / 2; return NSMakeRect(kRBXPad + i * (w + 3), b.size.height - kRBXPad - 22, w, 22); }
- (void)drawBanner {
    if (_banner < 1 || !_hiddenUI) return; NSRect r = NSMakeRect(0, _hdr, self.bounds.size.width, _banner);
    [rbx_rgb(44, 44, 46, 1) setFill]; NSRectFill(r); [rbx_rgb(58, 58, 60, 1) setFill]; NSRectFill(NSMakeRect(0, _hdr + _banner - 1, r.size.width, 1));
    rbx_txt(@"Show Role Mixes to edit", NSMakeRect(4, _hdr, r.size.width - 8, _banner - 1), [NSFont systemFontOfSize:11 weight:NSFontWeightMedium], rbx_rgb(210, 210, 215, 1));
}
- (void)drawRect:(NSRect)dirty {
    if (rbx_A()) {
        [rbx_rgb(30, 30, 30, 1) setFill]; NSRectFill(self.bounds); [self drawBanner];
        if (_hdr > 0 && _topGap > 0) { [rbx_rgb(15, 15, 16, 1) setFill]; NSRectFill(NSMakeRect(0, 0, self.bounds.size.width, 1)); }
        if (_hdr > 0) { [rbx_rgb(38, 38, 40, 1) setFill]; NSRectFill(NSMakeRect(0, 0, self.bounds.size.width, _hdr)); [rbx_rgb(15, 15, 16, 1) setFill]; NSRectFill(NSMakeRect(0, _hdr - 1, self.bounds.size.width, 1));
            NSMutableParagraphStyle *hp = [NSMutableParagraphStyle new]; hp.lineBreakMode = NSLineBreakByTruncatingTail;
            NSDictionary *va = @{ NSFontAttributeName: [NSFont systemFontOfSize:11], NSForegroundColorAttributeName: rbx_rgb(190, 190, 195, 1) }; NSString *vt = @"View \u2304"; NSSize vs = [vt sizeWithAttributes:va];
            _viewRect = NSMakeRect(self.bounds.size.width - vs.width - 14, 0, vs.width + 8, _hdr - 1);      // v651: like the Scopes "View" menu
            [vt drawAtPoint:NSMakePoint(NSMinX(_viewRect) + 4, round((_hdr - 1 - vs.height) / 2)) withAttributes:va];
            if (gRBXVert) [@"Role Mixer" drawInRect:NSMakeRect(10, 5, MAX(0, NSMinX(_viewRect) - 20), 14) withAttributes:@{ NSFontAttributeName: [NSFont systemFontOfSize:11 weight:NSFontWeightSemibold], NSForegroundColorAttributeName: rbx_rgb(190, 190, 195, 1), NSParagraphStyleAttributeName: hp }]; }
        if (!_masterBox.hidden) { [[NSColor blackColor] setFill]; NSRectFill(NSMakeRect(_divX, _hdr + _banner, 1, MAX(0, self.bounds.size.height - _hdr - _banner))); }      // = the line left of Final Cut's own audio meter (measured 2026-12-12): pure black, 1 px, full height      // divider between Master and the strips (drag = Master width, double-click = 72)
        if (!_strips.count) { NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new]; ps.alignment = NSTextAlignmentCenter; NSRect b = self.bounds;
            [(rbm_root() ? @"No audio roles in this project" : @"Open a project to see the role mixer") drawInRect:NSMakeRect(0, b.size.height / 2 - 10, b.size.width, 20) withAttributes:@{ NSFontAttributeName: [NSFont systemFontOfSize:13], NSForegroundColorAttributeName: rbx_rgb(120, 122, 128, 1), NSParagraphStyleAttributeName: ps }]; }
        return;
    }
    [rbx_rgb(27, 27, 28, 1) setFill]; NSRectFill(self.bounds); [self drawBanner];
    NSRect b = self.bounds; NSArray *tabs = @[@"Roles", @"Subroles"];
    for (int i = 0; i < 2; i++) {
        NSRect r = [self tabRect:i]; NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(r, 0.5, 0.5) xRadius:4 yRadius:4]; BOOL on = i == _tab;
        [(on ? rbx_rgb(75, 75, 79, 1) : rbx_rgb(48, 48, 51, 1)) setFill]; [p fill]; [(on ? rbx_rgb(85, 85, 90, 1) : rbx_rgb(60, 60, 63, 1)) setStroke]; p.lineWidth = 1; [p stroke];
        NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new]; ps.alignment = NSTextAlignmentCenter;
        [tabs[i] drawInRect:NSMakeRect(r.origin.x, r.origin.y + 4, r.size.width, 14) withAttributes:@{ NSFontAttributeName: [NSFont systemFontOfSize:11], NSForegroundColorAttributeName: on ? rbx_rgb(240, 240, 242, 1) : rbx_rgb(198, 198, 201, 1), NSParagraphStyleAttributeName: ps }];
    }
    if (!_strips.count) {
        NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new]; ps.alignment = NSTextAlignmentCenter; CGFloat sx = kRBXPad + kRBXListW + 2 + kRBXGroupGap;
        NSString *t = rbm_root() ? @"No audio roles in this project" : @"Open a project to see the role mixer";
        [t drawInRect:NSMakeRect(sx, b.size.height / 2 - 10, b.size.width - sx, 20) withAttributes:@{ NSFontAttributeName: [NSFont systemFontOfSize:13], NSForegroundColorAttributeName: rbx_rgb(120, 122, 128, 1), NSParagraphStyleAttributeName: ps }];
    }
}
- (NSInteger)tab { return _tab; }
- (NSInteger)effTab { return rbx_A() ? 0 : _tab; }      // A has no Subroles tab: subroles come from the Roles rule (fold with the bar)
- (void)setTab:(NSInteger)t {      // 0 Roles (main strips + master), 1 Subroles (grouped under their role). Persisted in NSUserDefaults (never in FCP workspace state)
    if (t < 0 || t > 1 || t == _tab) return; _tab = t;
    [[NSUserDefaults standardUserDefaults] setInteger:t forKey:@"RBMixerTab"]; [self reload]; self.needsDisplay = YES;
}
- (NSInteger)tabAtPoint:(NSPoint)p { for (int i = 0; i < 2; i++) if (NSPointInRect(p, [self tabRect:i])) return i; return -1; }
// v617: Master width grip on the divider (5 px each side); the strips keep the rest of the clicks
- (int)gripAt:(NSPoint)q {      // 1 = divider, 2 = Master's outer edge (only where that edge moves)
    if (!rbx_A() || _masterBox.hidden || q.y <= _hdr + _banner || q.y >= self.bounds.size.height) return 0;
    if (fabs(q.x - (_divX + 0.5)) <= 5) return 1;
    CGFloat d = rbx_masterRight() ? q.x - _outX : _outX - q.x; return _outX > -50 && d >= -2 && d <= 6 ? 2 : 0; }
- (BOOL)onGrip:(NSPoint)q { return [self gripAt:q] != 0; }
// the grabbed edge follows the mouse: the width that puts it closest to x. Master left + justified right: the divider stands still, so there the drag distance is the change.
- (CGFloat)widthForX:(CGFloat)x {
    if (_gripDrag == 1 && !gRBXVert && !rbx_masterRight()) return MIN([self maxMasterW], _gripW0 + (x - _gripX0));
    BOOL div = _gripDrag == 1; CGFloat e0 = div ? [self divAt:_gripW0] : [self outAt:_gripW0], t = e0 + (x - _gripX0), best = _gripW0, bd = fabs(e0 - t);
    for (CGFloat w = 72; w <= [self maxMasterW]; w += 1) { CGFloat d = fabs((div ? [self divAt:w] : [self outAt:w]) - t); if (d < bd - 0.01) { bd = d; best = w; } }
    return best; }
- (BOOL)onEdge:(NSPoint)q { return gRBXVert && rbx_A() && q.y >= 0 && q.y < 5; }      // v651: top edge = divider between the picture and the mixer
- (NSView *)hitTest:(NSPoint)p { NSPoint q = [self convertPoint:p fromView:self.superview]; if ([self onGrip:q] || [self onEdge:q] || (_hdr > 0 && NSPointInRect(q, _viewRect))) return self; return [super hitTest:p]; }
- (void)resetCursorRects { [super resetCursorRects]; if (_banner > 0) [self addCursorRect:NSMakeRect(0, _hdr, self.bounds.size.width, _banner) cursor:[NSCursor pointingHandCursor]]; if (rbx_A() && !_masterBox.hidden) [self addCursorRect:NSMakeRect(_divX - 5, _hdr + _banner, 11, MAX(0, self.bounds.size.height - _hdr - _banner)) cursor:[NSCursor resizeLeftRightCursor]]; if (rbx_A() && !_masterBox.hidden && _outX > -50) [self addCursorRect:NSMakeRect(rbx_masterRight() ? _outX - 2 : _outX - 6, _hdr + _banner + 6, 8, MAX(0, self.bounds.size.height - _hdr - _banner - 12)) cursor:[NSCursor resizeLeftRightCursor]]; if (gRBXVert && rbx_A()) [self addCursorRect:NSMakeRect(0, 0, self.bounds.size.width, 5) cursor:[NSCursor resizeUpDownCursor]]; }
- (void)setMasterWidth:(CGFloat)w { w = round(MAX(72, MIN(300, w))); [[NSUserDefaults standardUserDefaults] setDouble:w forKey:kRBXMasterWKey]; [self layoutAll]; }
- (void)mouseDragged:(NSEvent *)e {
    if (_edgeDrag) { NSView *pcv = gVPcv; double H = gVFull.size.height, th = pcv ? rbx_vThick(pcv) : 0; if (H < 140) return;
        double h = MAX(kRBXVMixMin, MIN(H - rbx_vPicMin(pcv) - th, _edgeH0 + (e.locationInWindow.y - _edgeY0)));      // mouse up = taller mixer
        [[NSUserDefaults standardUserDefaults] setDouble:(h + th) / H forKey:kRBXVPropKey]; rbx_vApply(); return; }
    if (!_gripDrag) return; [self setMasterWidth:[self widthForX:[self convertPoint:e.locationInWindow fromView:nil].x]]; }
- (void)mouseUp:(NSEvent *)e { if (_edgeDrag) { _edgeDrag = NO; rb_log(@"vertical: mixer height %.0f (proportion %.3f)", self.frame.size.height, [[NSUserDefaults standardUserDefaults] doubleForKey:kRBXVPropKey]); return; } if (!_gripDrag) return; _gripDrag = 0; self.needsDisplay = YES; rb_log(@"mixer: Master width %.0f", rbx_masterW()); }
- (void)mouseDown:(NSEvent *)e {
    NSPoint q = [self convertPoint:e.locationInWindow fromView:nil];
    if ([self onEdge:q]) { if (e.clickCount >= 2) { [[NSUserDefaults standardUserDefaults] removeObjectForKey:kRBXVPropKey]; rbx_vApply(); rb_log(@"vertical: mixer height back to the Scopes proportion"); return; }
        _edgeDrag = YES; _edgeY0 = e.locationInWindow.y; _edgeH0 = self.frame.size.height - _topGap; return; }
    if (_hdr > 0 && NSPointInRect(q, _viewRect)) { [self showViewMenu]; return; }
    if (_banner > 0 && q.y >= _hdr && q.y < _hdr + _banner) { rbx_ensureShown(nil, @"the line at the top"); gRBXHoldT = 0; [self refreshSlow]; return; }
    if ([self onGrip:q]) { if (e.clickCount >= 2) { _gripDrag = 0; [self setMasterWidth:72]; rb_log(@"mixer: Master width reset to 72"); return; }
        _gripDrag = [self gripAt:q]; _gripX0 = q.x; _gripW0 = [self effMasterW]; self.needsDisplay = YES; return; }
    if (rbx_A()) return; NSInteger t = [self tabAtPoint:[self convertPoint:e.locationInWindow fromView:nil]]; if (t >= 0) [self setTab:t]; }
// v651: header "View" menu (Brian 2026-12-06): place of the mixer (beside / below the viewer) and side of the Master strip
- (void)showViewMenu {
    NSMenu *m = [[NSMenu alloc] initWithTitle:@"View"]; m.autoenablesItems = NO; BOOL below = rbx_vertWanted(), right = rbx_masterRight();
    NSArray *its = @[ @[@"Beside the Viewer", @"rbvBeside:", @(!below)], @[@"Below the Viewer", @"rbvBelow:", @(below)], @[], @[@"Master Strip on Left", @"rbvMasterLeft:", @(!right)], @[@"Master Strip on Right", @"rbvMasterRight:", @(right)] ];
    for (NSArray *a in its) { if (!a.count) { [m addItem:[NSMenuItem separatorItem]]; continue; }
        NSMenuItem *i = [[NSMenuItem alloc] initWithTitle:a[0] action:NSSelectorFromString(a[1]) keyEquivalent:@""]; i.target = self; i.state = [a[2] boolValue] ? NSControlStateValueOn : NSControlStateValueOff; [m addItem:i]; }
    [m popUpMenuPositioningItem:nil atLocation:NSMakePoint(NSMinX(_viewRect), NSMaxY(_viewRect) + 2) inView:self];
}
- (void)rbvPlace:(BOOL)below { if (below == rbx_vertWanted()) return; dispatch_async(dispatch_get_main_queue(), ^{ [[RBMixerCtl shared] setVertical:below]; }); }
- (void)rbvBeside:(id)s { [self rbvPlace:NO]; }
- (void)rbvBelow:(id)s { [self rbvPlace:YES]; }
- (void)rbvSide:(BOOL)right { [[NSUserDefaults standardUserDefaults] setBool:right forKey:kRBXMasterRightKey]; rb_log(@"mixer View menu: Master Strip on Right=%d", right); [self layoutAll]; self.needsDisplay = YES; }
- (void)rbvMasterLeft:(id)s { [self rbvSide:NO]; }
- (void)rbvMasterRight:(id)s { [self rbvSide:YES]; }
- (NSString *)signature {
    id root = rbm_root(); if (!root) return @"";
    NSMutableString *s = [NSMutableString stringWithFormat:@"%@|t%ld|%@|%@|v%d|", rbx_style(), (long)[self effTab], rbx_colorSource(), rbx_subColorSource(), gRBXVert]; [s appendString:seqKeyOf(root) ?: @"?"];
    for (NSDictionary *r in rbx_roles()) {      // v167: name + colour are part of the signature, so a renamed / recoloured role rebuilds the strips (matched by uid)
        NSColor *rc = [rbx_paneColor(r[@"uid"], r[@"name"]) colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
        [s appendFormat:@"|%@:%@:%02x%02x%02x", r[@"uid"], r[@"name"], (int)(rc.redComponent * 255), (int)(rc.greenComponent * 255), (int)(rc.blueComponent * 255)];
        for (NSDictionary *sb in rbx_subGroups([self effTab] == 1)[r[@"uid"]]) [s appendFormat:@"/%@:%@", sb[@"uuid"], sb[@"name"]];
        if (rbx_subsHidden(r[@"uid"])) [s appendString:@"/folded"]; }
    return s;
}
- (void)reload {
    _sig = [self signature];
    _selSig = nil;
    for (RBMixerStrip *s in _strips) { [s closePopover]; [s removeFromSuperview]; } [_strips removeAllObjects];
    NSMutableArray *rows = [NSMutableArray array]; id root = rbm_root();
    NSColor *grey = rbx_masterTag();
    if (root) {      // master strip, far left, grey frame
        RBMixerStrip *ms = [[RBMixerStrip alloc] initWithFrame:NSMakeRect(0, 0, kRBXStripW, 300)]; ms.uid = kMasterUID; ms.roleName = @"Master"; ms.color = grey; ms.isMaster = YES; ms.bus = [RBBusModel master];
        [(rbx_A() ? _masterBox : _doc) addSubview:ms]; [_strips addObject:ms];      // v596: A = pinned outside the scroll view
        [rows addObject:@{ @"name": @"Master", @"uid": kMasterUID, @"color": grey, @"kind": @"master" }];
    }
    for (NSDictionary *r in rbx_roles()) {
        NSColor *c = rbx_paneColor(r[@"uid"], r[@"name"]);
        [rows addObject:@{ @"name": r[@"name"], @"uid": r[@"uid"], @"color": c, @"kind": @"main" }];
        RBMixerStrip *s = [[RBMixerStrip alloc] initWithFrame:NSMakeRect(0, 0, kRBXStripW, 300)]; s.uid = r[@"uid"]; s.roleName = r[@"name"]; s.color = c; s.bus = [RBBus busForUID:r[@"uid"]];
        [_doc addSubview:s]; [_strips addObject:s];
        NSArray *subs = rbx_subGroups([self effTab] == 1)[r[@"uid"]]; BOOL folded = !gRBXVert && !rbx_A() && rbx_subsHidden(r[@"uid"]);      // v653: style A beside the viewer has no fold either      // v650: vertical layout: every role and subrole has its own strip, no fold
        s.hasKids = subs.count > 0 && !gRBXVert && !rbx_A(); s.kidsOpen = !folded;
        __weak RBMixerView *me = self; s.onDisclose = ^(NSString *uid) { rbx_setSubsHidden(uid, !rbx_subsHidden(uid)); [me reload]; };
        for (NSDictionary *sb in subs) {
            if (folded) { [rows addObject:@{ @"name": sb[@"name"], @"uid": sb[@"uuid"], @"color": rbx_paneColorFrom(rbx_subColorSource(), r[@"uid"], r[@"name"]), @"kind": @"sub" }]; continue; }         // subrole strips: nested under the role (its top bar runs over them)
            NSColor *sc = rbx_paneColorFrom(rbx_subColorSource(), r[@"uid"], r[@"name"]);      // subroles share the role's colour scheme
            RBMixerStrip *ss = [[RBMixerStrip alloc] initWithFrame:NSMakeRect(0, 0, kRBXStripW, 300)]; ss.uid = sb[@"uuid"]; ss.roleName = sb[@"name"]; ss.color = sc; ss.isSub = YES; ss.parentUID = r[@"uid"];
            ss.bus = [RBBus busForUID:sb[@"uuid"]]; [_doc addSubview:ss]; [_strips addObject:ss];
            [rows addObject:@{ @"name": sb[@"name"], @"uid": sb[@"uuid"], @"color": sc, @"kind": @"sub" }];
        }
    }
    _list.rows = rows; _list.shown = [NSSet setWithArray:[RBLane shownRoles]];
    [self layoutAll]; [self refreshSlow]; [self refreshLevels:rbx_now() force:YES];
    [self syncHidden];
    _list.needsDisplay = YES; self.needsDisplay = YES;
}
- (void)refreshLevels:(double)t force:(BOOL)f { for (RBMixerStrip *s in _strips) [s refreshValues:t]; }
- (void)refreshFast {
    double t = rbx_now(); CFAbsoluteTime now = CFAbsoluteTimeGetCurrent(); static CFAbsoluteTime lastLv; BOOL playing = bool0(activeTimeline(), "isPlaying");
    for (RBMixerStrip *s in _strips) { s.playing = playing; [s tickMeter]; }
    if (rbx_A() && now - _selT > 0.1) { _selT = now; for (RBMixerStrip *s in _strips) [s dropStaleHover]; @try { [self refreshSelection]; } @catch (id e) { rb_log(@"mixer: selection exception %@", e); } }
    if (_dirty || fabs(t - _lastT) > 1e-4 || (playing && now - lastLv > 0.06)) { lastLv = now; _lastT = t; _dirty = NO; [self refreshLevels:t force:NO]; }
}
- (void)noteChanged { _dirty = YES; for (RBMixerStrip *s in _strips) { [s refreshValues:rbx_now()]; } [self refreshSlow]; }
- (void)refreshSlow {
    id root = rbm_root();
    if (!root) { if (_strips.count) { _sig = @""; [self reload]; } return; }
    NSString *sg = [self signature]; if (![sg isEqualToString:_sig] && ![self holding]) { [self reload]; return; }
    [self syncHidden];
    NSSet *solo = rbx_soloed();
    NSDictionary *muteSnapshot = rb_muteSnapshot(root);
    // A valid Native Mix marker has no saved buses. Mute stays unavailable, but it is not an unreadable mix.
    BOOL native = !muteSnapshot && rbIsNative(seqKeyOf(root));
    for (RBMixerStrip *s in _strips) {
        BOOL pending = NO;
        NSInteger ms = rbx_muteState(root, s.uid, muteSnapshot, &pending), ss = s.isMaster ? 0 : rbx_soloState(root, s.uid, solo);
        BOOL unknown = ms < 0 && !native;
        if (s.muteUnknown != unknown || s.mutePending != pending || s.muteNative != native) {
            s.muteUnknown = unknown; s.mutePending = pending; s.muteNative = native; s.needsDisplay = YES;
        }
        BOOL m = ms == 1, so = ss == 1, mi = ms == 2, si = ss == 2;
        if (mi != s.muteImp || si != s.soloImp) { s.muteImp = mi; s.soloImp = si; s.needsDisplay = YES; }
        id pst = rbm_stack(root, s.uid, NO, NULL); double pn = rbn_panKeyCount(pst) > 0 ? rbn_panAtT(pst, rbx_now()) : rbn_panOf(pst); if (!s.panDragging && fabs(pn - s.pan) > 0.01) { s.pan = pn; s.needsDisplay = YES; }
        NSArray *fxl = s.bus.effects; NSUInteger on = 0; NSMutableString *tip = [NSMutableString string]; NSUInteger k = 0;
        for (NSDictionary *d in fxl) { BOOL en = [d[@"enabled"] boolValue]; if (en) on++; [tip appendFormat:@"%@%lu. %@%@", k ? @"\n" : @"", (unsigned long)(k + 1), d[@"name"] ?: @"?", en ? @"" : @" (bypassed)"]; k++; }
        NSInteger st = !fxl.count ? 0 : on ? 1 : 2;
        NSString *tp = fxl.count ? [NSString stringWithFormat:@"%@ effects:\n%@", s.roleName, tip] : nil;
        if (m != s.muted || so != s.soloed || st != s.fxState) { s.muted = m; s.soloed = so; s.fxState = st; s.fxActive = st == 1; s.needsDisplay = YES; }
        if (!(tp == s.fxTip || [tp isEqualToString:s.fxTip])) s.fxTip = tp;
        { NSMutableArray *fl = [NSMutableArray array]; for (NSDictionary *d in fxl) [fl addObject:@{ @"n": d[@"name"] ?: @"?", @"on": @([d[@"enabled"] boolValue]) }];
          if (![fl isEqualToArray:s.fxList ?: @[]]) s.fxList = fl; }
        RBMixerFxVC *vc = (RBMixerFxVC *)s.popover.contentViewController; if (s.popover.shown && vc) [vc reloadRows];
    }
    NSSet *sh = [NSSet setWithArray:[RBLane shownRoles]]; if (![sh isEqualToSet:_list.shown]) { _list.shown = sh; _list.needsDisplay = YES; }
}
// v611: the bus of each selected timeline clip gets a white outline (its parent role a soft one); the mixer scrolls to it.
// A clip on a subrole lights that subrole's strip (its role strip when the subrole strips are folded); a mix clip lights its own bus.
// A click on a strip's name plate pins that strip until the timeline selection changes (click it again to unpin).
static void mc_select(NSString *uid);
- (void)pinSel:(NSString *)uid { mc_select(uid); _pinUID = [_pinUID isEqual:uid] ? nil : uid; _selSig = nil; [self refreshSelection]; }
- (void)refreshSelection {
    id tl = activeTimeline(); NSArray *sel = nil;
    @try { if (!bool0(tl, "hasSelection")) sel = @[]; else { id x = msg0(tl, "selectedItems"); if ([x isKindOfClass:[NSArray class]]) sel = [x copy]; else if ([x respondsToSelector:@selector(allObjects)]) sel = [x allObjects]; } } @catch (id e) {}      // hasSelection NO = nothing picked (FCP then reports the clip under the playhead; not a selection)
    NSMutableString *sg = [NSMutableString stringWithFormat:@"%lu:", (unsigned long)sel.count];
    NSUInteger n = 0; for (id it in sel) { if (n++ >= 64) break; [sg appendFormat:@"%p,", it]; }
    NSString *full = [NSString stringWithFormat:@"%@|%@", sg, _pinUID ?: @""];
    if ([full isEqualToString:_selSig]) return;
    BOOL selChanged = _selSig && ![[_selSig componentsSeparatedByString:@"|"].firstObject isEqualToString:sg];
    if (selChanged && _pinUID) { _pinUID = nil; full = [NSString stringWithFormat:@"%@|", sg]; }
    _selSig = full;
    NSMutableDictionary *by = [NSMutableDictionary dictionary]; for (RBMixerStrip *st in _strips) if (st.uid) by[st.uid] = st;
    NSMutableSet *own = [NSMutableSet set], *par = [NSMutableSet set];
    if (_pinUID) { RBMixerStrip *ps = by[_pinUID]; if (ps) { [own addObject:_pinUID]; if (ps.parentUID) [par addObject:ps.parentUID]; } }
    else {
        n = 0;
        for (id it in sel) {
            if (n++ >= 200) break;
            if (isBusClip(it)) { NSString *k = isMasterClip(it) ? kMasterUID : busKeyOfClip(it); RBMixerStrip *ks = k ? by[k] : nil; if (ks) { [own addObject:k]; if (ks.parentUID) [par addObject:ks.parentUID]; } continue; }
            for (id r in [msg0(it, "roles") copy]) {
                if (rbIsMixSubrole(r)) continue;
                NSString *u = uidOfRole(r), *mu = mainUUIDOfRole(r);
                if (u && isSubRoleObj(r) && by[u]) { [own addObject:u]; if (mu && by[mu]) [par addObject:mu]; }
                else if (mu && by[mu]) [own addObject:mu];
            }
        }
    }
    [par minusSet:own];
    RBMixerStrip *first = nil;
    for (RBMixerStrip *st in _strips) {
        NSInteger v = [own containsObject:st.uid] ? 1 : [par containsObject:st.uid] ? 2 : 0;
        st.selState = v;
        if (v == 1 && !st.isMaster && !first) first = st;
    }
    if (first && !_pinUID) { @try { [first scrollRectToVisible:NSInsetRect(first.bounds, -12, 0)]; } @catch (id e) {} }
}
- (RBMixerStrip *)stripForRole:(NSString *)r { for (RBMixerStrip *s in _strips) if ([s.uid isEqual:r] || [s.roleName caseInsensitiveCompare:r] == NSOrderedSame) return s; return nil; }
- (void)closePopovers { for (RBMixerStrip *s in _strips) [s closePopover]; }
@end

// ---------- controller + docking ----------
static const NSInteger kRBXBtnTag = 0x52425842;
static IMP gXVDL, gXSync, gXAct[6];
static NSString *const kRBXActSel[6] = { @"librarySidebarButtonAction:", @"mediaSidebarButtonAction:", @"contentSidebarButtonAction:", @"showLibrarySidebarAction:", @"showMediaSidebarAction:", @"showContentSidebarAction:" };

static NSImage *rbx_metersImage(void) {
    NSImage *im = [NSImage imageWithSize:NSMakeSize(18, 18) flipped:NO drawingHandler:^BOOL(NSRect r) {
        [[NSColor blackColor] setFill];
        double hs[4] = { 8, 14, 11, 5 };
        for (int i = 0; i < 4; i++) { NSRect b = NSMakeRect(2 + i * 4.1, 2, 2.6, hs[i]); [[NSBezierPath bezierPathWithRoundedRect:b xRadius:1.2 yRadius:1.2] fill]; }
        return YES; }];
    im.template = YES; return im;
}
static NSView *rbx_find(NSView *v, const char *cls) {
    if ([NSStringFromClass([v class]) isEqualToString:@(cls)]) return v;
    for (NSView *s in v.subviews) { NSView *r = rbx_find(s, cls); if (r) return r; }
    return nil;
}
static NSArray<NSView *> *rbx_sidebars(void) {
    static NSArray *cached; static CFAbsoluteTime at;      // v156: tree walk at most every 3 s (was every 0.5 s)
    if (cached && CFAbsoluteTimeGetCurrent() - at < 3.0) { BOOL ok = YES; for (NSView *v in cached) if (!v.window) ok = NO; if (ok) return cached; }
    NSMutableArray *o = [NSMutableArray array];
    for (NSWindow *w in NSApp.windows) { NSView *s = rbx_find(w.contentView, "FFEventLibrarySidebarButtonView"); if (s) [o addObject:s]; }
    cached = [o copy]; at = CFAbsoluteTimeGetCurrent();
    return o;
}
static NSView *rbx_moduleView(NSView *sb) { return sb.superview; }
static NSView *rbx_splitOf(NSView *mv) { for (NSView *s in mv.subviews) if ([NSStringFromClass([s class]) isEqualToString:@"FFEventLibraryModuleSplitView"]) return s; return nil; }
static id rbx_moduleOf(NSView *sb) { id m = sb.superview.nextResponder; return [m isKindOfClass:NSClassFromString(@"FFEventLibraryModule")] ? m : nil; }

// ---------- host setting + pane host (own LKViewModule in the upper deck) ----------
// NSUserDefaults key RBMixerHost: "pane" (default: own pane between browser and viewer) or "browser" (4th icon swaps the browser content, as v59).
static NSString *const kRBXHostKey = @"RBMixerHost", *const kRBXWidthKey = @"RBMixerPaneWidth", *const kRBXPaneId = @"RBMixerPane";
static BOOL rbx_hostIsPane(void) { NSString *h = [[NSUserDefaults standardUserDefaults] stringForKey:kRBXHostKey]; return !h || ![h isEqualToString:@"browser"]; }
static id rbx_deckModule(void) {
    for (NSView *sb in rbx_sidebars()) { id mod = rbx_moduleOf(sb); for (id m = mod; m; m = msg0(m, "supermodule")) if ([str(msg0(m, "identifier")) isEqual:@"PEUpperDeckContainer"]) return m; }
    id m = ((id(*)(id,SEL,id))objc_msgSend)(NSClassFromString(@"LKViewModule"), SEL_("installedModuleWithIdentifier:"), @"PEUpperDeckContainer"); return m;
}
static id rbx_browserModule(id deck) { return ((id(*)(id,SEL,id))objc_msgSend)(deck, SEL_("moduleForIdentifier:"), @"PEMediaEventOrganizerContainerModule"); }
static NSArray *rbx_deckNodes(id deck) { @try { id root = [[deck view] valueForKey:@"_rootNode"]; id n = msg0(root, "subnodes"); return [n isKindOfClass:[NSArray class]] ? n : @[]; } @catch (id e) { return @[]; } }
static id rbx_nodeFor(id deck, NSString *ident) { for (id n in rbx_deckNodes(deck)) if ([str(msg0(n, "identifier")) isEqual:ident]) return n; return nil; }
static double rbx_prop(id n) { return ((double(*)(id,SEL))objc_msgSend)(n, SEL_("proportion")); }
static void rbx_setProp(id n, double p) { ((void(*)(id,SEL,double))objc_msgSend)(n, SEL_("setProportion:"), p); }
static NSView *rbx_itemOf(NSView *v) { while (v && ![NSStringFromClass([v class]) isEqualToString:@"LKContainerItemView"]) v = v.superview; return v; }
static Class rbx_paneClass(void) {
    static Class c;
    if (!c) {
        NSString *cn = rb_uniq(@"RBXPaneModule");
        c = objc_allocateClassPair(NSClassFromString(@"LKViewModule"), cn.UTF8String, 0);
        class_addMethod(c, SEL_("viewMinSize"), imp_implementationWithBlock(^NSSize(id s) { return NSMakeSize(220, 240); }), "{CGSize=dd}16@0:8");
        class_addMethod(c, SEL_("viewMaxSize"), imp_implementationWithBlock(^NSSize(id s) { return NSMakeSize(100000, 100000); }), "{CGSize=dd}16@0:8");
        class_addMethod(c, SEL_("moduleEnforcesViewMinSize"), imp_implementationWithBlock(^BOOL(id s) { return YES; }), "B16@0:8");
        class_addMethod(c, SEL_("label"), imp_implementationWithBlock(^id(id s) { return @"Role Mixer"; }), "@16@0:8");
        objc_registerClassPair(c);
    }
    return c;
}

// ---------- v650: Vertical Layout (mixer UNDER the viewer, like Scopes in vertical layout) ----------
// FCP: the viewer's PEPlayerContainerView is an LKSplitView (subclass of NSSplitView) holding the canvas FFPlayerModuleView and, below it, the PEScopesContainerView.
// -[PEPlayerContainerModule _layoutPlayersForMode:] (checked with llvm-objdump): vertical = YES -> setPosition:ofDividerAtIndex:0 = floor(H * (1 - p)), where p is the saved
// splitter proportion for the mode (ivar _splitterPositions, key "PEDisplayAreaModeCanvasWithScopes" in the canvas+scopes mode; a value > 1 or none = 0.5). The scopes pane = H - position - dividerThickness.
// We do NOT add a third split item (the NSSplitView would arrange it and draw dividers). Our view is a SIBLING of the PEPlayerContainerView in its parent (between the viewer's title cap and
// transport cap) and the PEPlayerContainerView is shortened by the mixer height. Height = the Scopes rule above, so it follows FCP's own divider between the upper deck and the timeline.
static NSView *rbx_pcvIn(NSView *v, NSView *best) {
    if ([NSStringFromClass([v class]) isEqualToString:@"PEPlayerContainerView"] && !v.hidden && !v.isHiddenOrHasHiddenAncestor && (!best || v.frame.size.width * v.frame.size.height > best.frame.size.width * best.frame.size.height)) best = v;
    for (NSView *s in v.subviews) best = rbx_pcvIn(s, best);
    return best;
}
static NSView *rbx_findPCV(void) {      // the main viewer: the largest visible PEPlayerContainerView of the display area (fallback: of any window)
    @try { id deck = rbx_deckModule(); id vm = deck ? ((id(*)(id,SEL,id))objc_msgSend)(deck, SEL_("moduleForIdentifier:"), @"PEMainDisplayArea") : nil; NSView *r = vm ? rbx_pcvIn([vm view], nil) : nil; if (r) return r; } @catch (id e) {}
    NSView *best = nil; for (NSWindow *w in NSApp.windows) best = rbx_pcvIn(w.contentView, best); return best;
}
static double rbx_vProp(NSView *pcv) {      // FCP's proportion for the lower pane (scopes) in vertical layout; > 1 or missing = 0.5
    double p = 0.5;
    @try { id mod = [pcv valueForKey:@"playerContainerModule"]; gVModule = mod; id d = [mod valueForKey:@"splitterPositions"];
        id n = [d isKindOfClass:[NSDictionary class]] ? d[@"PEDisplayAreaModeCanvasWithScopes"] : nil; if ([n respondsToSelector:@selector(doubleValue)]) { double v = [n doubleValue]; if (v > 0 && v <= 1) p = v; } } @catch (id e) {}
    return p;
}
static double rbx_vThick(NSView *pcv) { double t = 0; @try { if ([pcv respondsToSelector:@selector(dividerThickness)]) t = ((CGFloat(*)(id,SEL))objc_msgSend)(pcv, @selector(dividerThickness)); } @catch (id e) {} return (isfinite(t) && t > 0 && t < 30) ? t : 0; }
static double rbx_vMixProp(NSView *pcv) { double p = [[NSUserDefaults standardUserDefaults] doubleForKey:kRBXVPropKey]; return (isfinite(p) && p > 0.02 && p < 0.98) ? p : rbx_vProp(pcv); }
static double rbx_vMixH(NSView *pcv, double H, double thick) {
    if (gRBXMixHOverride > 1 && isfinite(gRBXMixHOverride)) return MIN(gRBXMixHOverride, MAX(0, H - rbx_vPicMin(pcv) - thick));
    double p = rbx_vMixProp(pcv), h = H - floor(H * (1 - p)) - thick;
    return MAX(0, MIN(MAX(h, kRBXVMixMin), H - rbx_vPicMin(pcv) - thick));      // v652: Scopes limits
}
static void rbx_vApply(void) {
    if (gVBusy) return; NSView *pcv = gVPcv; RBMixerView *mv = [[RBMixerCtl shared] mixerView]; NSView *par = pcv.superview; if (!pcv || !mv || !par || mv.superview != par) return;
    gVBusy = YES;
    @try {
        NSRect cur = pcv.frame;
        if (!NSEqualRects(cur, gVApplied)) {      // FCP laid the player container out again (or the parent resized it by autoresizing)
            double need0 = NSIsEmptyRect(gVApplied) ? 0 : gVFull.size.height - gVApplied.size.height;
            if (!NSEqualSizes(par.frame.size, gVParentSz) && need0 > 0) gVFull = NSMakeRect(cur.origin.x, par.isFlipped ? cur.origin.y : cur.origin.y - need0, cur.size.width, cur.size.height + need0);
            else gVFull = cur;
        }
        NSRect F = gVFull; double H = F.size.height, thick = rbx_vThick(pcv), mixH = rbx_vMixH(pcv, H, thick);
        if (H < rbx_vPicMin(pcv) + thick + kRBXVMixMin || mixH < kRBXVMixMin - 0.5) { mv.hidden = YES; pcv.frame = F; gVApplied = F; gVParentSz = par.frame.size; }
        else {
            mv.hidden = NO; double need = mixH + thick; NSRect pf = F, mf = F; pf.size.height = H - need; mf.size.height = need;
            if (!par.isFlipped) { pf.origin.y = F.origin.y + need; mf.origin.y = F.origin.y; } else mf.origin.y = F.origin.y + H - need;
            pcv.frame = pf; mv.frame = mf; gVApplied = pf; gVParentSz = par.frame.size; mv.topGap = thick;
        }
    } @catch (id e) { rb_log(@"vertical: apply exception %@", e); }
    gVBusy = NO;
}
static void rbx_vUnobserve(void) { if (gVObs1) { [[NSNotificationCenter defaultCenter] removeObserver:gVObs1]; gVObs1 = nil; } if (gVObs2) { [[NSNotificationCenter defaultCenter] removeObserver:gVObs2]; gVObs2 = nil; } }
// our module must never reach FCP's saved layout: filter it out of the deck's layout dictionaries
static IMP gXLD[9]; static NSString *const kRBXLDSel[9] = { @"layoutDictionary", @"contentLayoutDictionary", @"geometryLayoutDictionary", @"layoutDictionary", @"contentLayoutDictionary", @"geometryLayoutDictionary", @"layoutDictionary", @"contentLayoutDictionary", @"geometryLayoutDictionary" };   // 6-8 PECaplessContainerModule (class_replaceMethod: outermost for the deck)   // 0-2 LKContainerModule, 3-5 LKViewModule (own overrides only)
static id rbx_stripDict(id d) {
    if ([d isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *m = [NSMutableDictionary dictionary];
        for (id k in d) { id v = d[k]; if ([k isEqual:@"Identifier"] && [v isEqual:kRBXPaneId]) return nil; id nv = rbx_stripDict(v); if (nv) m[k] = nv; }
        if (!m[@"Identifier"] && [d[@"Identifier"] isEqual:kRBXPaneId]) return nil;
        return m;
    }
    if ([d isKindOfClass:[NSArray class]]) { NSMutableArray *a = [NSMutableArray array]; for (id v in d) { id nv = rbx_stripDict(v); if (nv) [a addObject:nv]; } return a; }
    return d;
}
static id rbx_ldHook(int i, id self, SEL _cmd) {
    id r = ((id(*)(id,SEL))gXLD[i])(self, _cmd);
    @try { static int lg, lg2; if (lg < 40 && [str(msg0(self, "identifier")) isEqual:@"PEUpperDeckContainer"]) { lg++; rb_log(@"ldHook %d en=%d attached=%d", i, gEnabled, [[RBMixerCtl shared] paneAttached]); }
        if (gEnabled && r && [str(msg0(self, "identifier")) isEqual:@"PEUpperDeckContainer"] && [[RBMixerCtl shared] paneModule] != nil) { id f = rbx_stripDict(r); if (lg2 < 40) { lg2++; rb_log(@"strip slot %d: in has=%d out has=%d outclass=%@", i, [[r description] containsString:kRBXPaneId], [[f description] containsString:kRBXPaneId], [f class]); } if (f) return f; } } @catch (id e) {}
    return r;
}
static id rbx_ld0(id self, SEL _cmd) { return rbx_ldHook(0, self, _cmd); }
static id rbx_ld1(id self, SEL _cmd) { return rbx_ldHook(1, self, _cmd); }
static id rbx_ld2(id self, SEL _cmd) { return rbx_ldHook(2, self, _cmd); }
static id rbx_ld3(id self, SEL _cmd) { return rbx_ldHook(3, self, _cmd); }
static id rbx_ld4(id self, SEL _cmd) { return rbx_ldHook(4, self, _cmd); }
static id rbx_ld5(id self, SEL _cmd) { return rbx_ldHook(5, self, _cmd); }
static id rbx_ld6(id self, SEL _cmd) { return rbx_ldHook(6, self, _cmd); }
static id rbx_ld7(id self, SEL _cmd) { return rbx_ldHook(7, self, _cmd); }
static id rbx_ld8(id self, SEL _cmd) { return rbx_ldHook(8, self, _cmd); }
static IMP gXLDHooks[9] = { (IMP)rbx_ld0, (IMP)rbx_ld1, (IMP)rbx_ld2, (IMP)rbx_ld3, (IMP)rbx_ld4, (IMP)rbx_ld5, (IMP)rbx_ld6, (IMP)rbx_ld7, (IMP)rbx_ld8 };

// v597: pane width that leaves the viewer exactly as wide as the picture at its current height (what Scopes does). 0 = unknown.
static NSView *rbx_bigVideoView(NSView *v, NSView **best) {
    NSString *cn = NSStringFromClass([v class]);
    if (!v.hidden && ([cn rangeOfString:@"Canvas" options:NSCaseInsensitiveSearch].location != NSNotFound || [cn rangeOfString:@"PlayerView" options:NSCaseInsensitiveSearch].location != NSNotFound || [cn rangeOfString:@"VideoView" options:NSCaseInsensitiveSearch].location != NSNotFound))
        if (!*best || v.frame.size.width * v.frame.size.height > (*best).frame.size.width * (*best).frame.size.height) *best = v;
    for (NSView *s in v.subviews) rbx_bigVideoView(s, best);
    return *best;
}
static double rbx_fitPaneWidth(id deck, double vw) {
    @try {
        id vm = ((id(*)(id,SEL,id))objc_msgSend)(deck, SEL_("moduleForIdentifier:"), @"PEMainDisplayArea"); NSView *item = rbx_itemOf([vm view]); if (!item) return 0;
        double aspect = 16.0 / 9.0;
        NSString *d = [msg0(activeSequence(), "videoProps") description] ?: @"";
        NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"bounds = (\\d+)x(\\d+)" options:0 error:nil];
        NSTextCheckingResult *m = [re firstMatchInString:d options:0 range:NSMakeRange(0, d.length)];
        if (m) { double w = [[d substringWithRange:[m rangeAtIndex:1]] doubleValue], h = [[d substringWithRange:[m rangeAtIndex:2]] doubleValue]; if (w > 0 && h > 0) aspect = w / h; }
        NSView *best = nil; rbx_bigVideoView(item, &best);
        double ch = best ? best.frame.size.height : item.frame.size.height - 56;      // picture area height (fallback: minus title + transport bars)
        if (best && best.frame.size.height > item.frame.size.height - 20) ch = item.frame.size.height - 56;
        double fitW = ch * aspect + 16;      // the picture plus a small margin each side
        double want = vw - fitW;
        rb_log(@"pane: fit: viewer %.0fx%.0f, picture view %@ h=%.0f, aspect %.3f -> picture %.0f wide, pane %.0f", vw, item.frame.size.height, best ? NSStringFromClass([best class]) : @"(none, estimated)", ch, aspect, fitW, want);
        return want;
    } @catch (id e) { rb_log(@"pane: fit exception %@", e); }
    return 0;
}
// v614: close the pane before Final Cut quits. Quitting with the pane open made FCP save the viewer at its squeezed width;
// at the next launch the browser got the pane's share (browser 985 + viewer 370 -> 1433 + 537) and the pane could only open 220 px wide.
static IMP gXTerm; static double gRBXOpenW; static BOOL gRBXQuitting;      // quitting: never reopen the pane      // v614: pane width right after opening
static void rbx_terminate(id app, SEL c, id sender) {
    @try { RBMixerCtl *x = [RBMixerCtl shared]; if ([x mixerOn] && rbx_hostIsPane()) { gRBXQuitting = YES; rb_log(@"pane: closed before quit (layout saved without it)"); ((void(*)(id,SEL,BOOL))objc_msgSend)(x, SEL_("paneClose:"), NO); } } @catch (id e) { rb_log(@"pane: quit close exception %@", e); }
    if (gXTerm) ((void(*)(id,SEL,id))gXTerm)(app, c, sender);
}
static void rbx_hookTerminate(void) {
    static BOOL done; if (done || !NSApp) return; done = YES;
    Method m = class_getInstanceMethod([NSApp class], @selector(terminate:)); if (!m) return;
    gXTerm = SpliceKit_setImplementation([NSApp class], m, (IMP)rbx_terminate);
}
// (v633-v640, replaced by v641: see rbx_ensureShown) The Role Mixer and the role mixes go together. Opening the mixer (Command-8, toolbar, menu) shows the
// mixes first when they are hidden (= Show Role Mixes); hiding the mixes (button, menu, undo of Show, switching to a project whose
// mixes are hidden, Role Bus off) closes the mixer and every bus effect window. So faders, effect slots and effect windows only ever
// edit real mix clips (FCP's own model) and never a hidden, plugin-owned bus copy (the source of the 2026-11-28 freeze/preset/undo bugs).
static NSString *rbw_busFor(id fx, NSString **name, NSColor **color);      // RoleBusTint.m
static void rbx_closeBusFxWindows(void) {
    int n = 0;
    for (NSWindow *w in [NSApp.windows copy]) {
        if (![NSStringFromClass([w class]) hasPrefix:@"FFAudioEffectEditorWindow"]) continue;
        id wc = w.windowController; if (!wc) continue; id fx = nil;
        BOOL tinted = NO; { NSView *tb = [[w standardWindowButton:NSWindowCloseButton] superview], *host = tb.superview ?: tb; for (NSView *v in host.subviews) if ([v.identifier isEqual:@"rbtint"]) tinted = YES; }      // v641: after an undo of Show the effect is in no bus any more, the tint still says it was one
        @try { id dl = [wc respondsToSelector:SEL_("effectDelegate")] ? msg0(wc, "effectDelegate") : nil; fx = [dl respondsToSelector:SEL_("effect")] ? msg0(dl, "effect") : nil;
               if (!fx && [wc respondsToSelector:SEL_("effect")]) fx = msg0(wc, "effect"); } @catch (id e) {}
        NSString *bn = nil; NSColor *bc = nil; if (!tinted && (!fx || !rbw_busFor(fx, &bn, &bc))) continue;
        @try { ((void(*)(id,SEL))objc_msgSend)(wc, SEL_("closeWindow")); n++; } @catch (id e) {}
    }
    if (n) rb_log(@"link: closed %d bus effect window(s)", n);
}
static void rbx_linkClose(NSString *why);      // Role Bus switched off
static void rbx_beforeHide(void) {
    mc_finishTouches();
    if (gRBXMixView) [(RBMixerView *)gRBXMixView finishEdits];
    rbx_closeBusFxWindows();
}
@implementation RBMixerCtl {
    id _paneMod; BOOL _wanted, _wsDetached, _slowPending, _vertHost; NSMutableDictionary *_savedProps;
    RBMixerView *_mv; BOOL _mode; NSTimer *_timer; int _ticks; __weak NSView *_splitHidden; __weak NSView *_modView; BOOL _observing; NSMenuItem *_menuItem; id _menuTarget;
}
+ (instancetype)shared { static RBMixerCtl *s; static dispatch_once_t o; dispatch_once(&o, ^{ s = [RBMixerCtl new]; }); return s; }
- (BOOL)mixerOn { return _mode; }
- (RBMixerView *)mixerView { return _mv; }
- (void)start {
    if (!gEnabled) return;
    if (!_timer && !(gRBXFlags & 32)) { _timer = [NSTimer timerWithTimeInterval:1.0 / 60 target:self selector:@selector(tick:) userInfo:nil repeats:YES]; [[NSRunLoop mainRunLoop] addTimer:_timer forMode:NSRunLoopCommonModes]; }      // v611: 60 Hz for smooth meters (was 20 Hz = staccato)
    if (!_observing) {
        _observing = YES; NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserver:self selector:@selector(note:) name:kRBNote object:nil];
        for (NSString *n in @[@"activeRootItemDidChange", @"PEActivePlayerModuleDidChangeNotification", @"FFSequenceEditedNotification", @"RBLaneDidChangeNotification"]) [nc addObserver:self selector:@selector(slowSoon) name:n object:nil];
    }
    [self ensureButtons];
    rbx_hookTerminate();
}
- (void)note:(NSNotification *)n { if (_mode) [_mv noteChanged]; }
- (void)slowSoon { gRBGen++; if (!_mode || _slowPending) return; _slowPending = YES; dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ _slowPending = NO; if (_mode) [_mv refreshSlow]; }); }   // v156: coalesced
- (void)tick:(NSTimer *)t {
    if (!gEnabled) { [self shutdown]; return; }
    @try {
        _ticks++;
        if (_ticks % 30 == 0) [self ensureButtons];
        if (_vertHost && _ticks % 30 == 15) rbx_vApply();      // v650: safety net if a layout pass slipped by the frame observers
        if (_ticks % 30 == 0 && !gOwnEdit && !gEnforcing) {      // v641: mixes gone (undo of Show, other project) -> close the bus effect windows; the mixer stays (dimmed)
            static int miss; if (rbx_hiddenNow()) { if (++miss == 2) rbx_closeBusFxWindows(); } else miss = 0;
        }
        if (_mode || (_wanted && rbx_hostIsPane())) {
            if (rbx_hostIsPane()) { if (!_mv.window && _wanted && !_wsDetached && _ticks % 30 == 0) [self paneOpen]; }
            else if (!_mv.window || !_modView.window) { [self leaveMixer:NO]; return; }
            if (_mv.window.isVisible && !_mv.isHiddenOrHasHiddenAncestor) { [_mv refreshFast]; if (_ticks % 24 == 0) [_mv refreshSlow]; }
        }
    } @catch (id e) { rb_log(@"mixer tick exception %@", e); }
}
- (RBMixerView *)ensureMixer { if (!_mv) _mv = [[RBMixerView alloc] initWithFrame:NSMakeRect(0, 0, 800, 400)]; return _mv; }

// ---- button ----
- (NSButton *)ourButtonIn:(NSView *)sb { for (NSView *v in sb.subviews) if (v.tag == kRBXBtnTag && [v isKindOfClass:[NSButton class]]) return (NSButton *)v; return nil; }
- (void)ensureButtons {
    if (!gEnabled) return;
    if (gRBXFlags & 16) return;
    if (![[NSUserDefaults standardUserDefaults] boolForKey:@"RBMixerSidebarButton"] && rbx_hostIsPane()) { [self removeButtons]; return; }      // v554 (Brian): no button in the browser sidebar; Splices > Role Bus > Show Role Mixer (defaults RBMixerSidebarButton = YES brings it back)
    for (NSView *sb in rbx_sidebars()) {
        if ([self ourButtonIn:sb]) continue;
        NSButton *sib = nil; for (NSView *v in sb.subviews) if ([NSStringFromClass([v class]) isEqualToString:@"LKButton"] && fabs(v.frame.origin.x - 84) < 1) sib = (NSButton *)v;
        if (!sib) for (NSView *v in sb.subviews) if ([v isKindOfClass:[NSButton class]]) sib = (NSButton *)v;
        Class lk = NSClassFromString(@"LKButton") ?: [NSButton class];
        NSButton *b = [[lk alloc] initWithFrame:NSMakeRect(126, 0, 42, 30)];
        @try { id cell = [[sib cell] copy]; if (cell) [b setCell:cell]; } @catch (id e) { rb_log(@"mixer: cell copy failed %@", e); }
        b.image = rbx_metersImage(); b.imagePosition = NSImageOnly; b.title = @""; b.toolTip = @"Show or hide the Role Mixer";
        b.target = self; b.action = @selector(buttonClicked:); b.tag = kRBXBtnTag; b.autoresizingMask = sib.autoresizingMask;
        [sb addSubview:b];
        id mod = rbx_moduleOf(sb); if (mod) [self afterNativeSync:mod];
        rb_log(@"mixer: sidebar button added (module=%@)", mod ? @"yes" : @"no");
    }
    [self ensureMenu];
}
- (void)removeButtons { for (NSView *sb in rbx_sidebars()) { NSButton *b = [self ourButtonIn:sb]; if (b) [b removeFromSuperview]; } }
- (void)buttonClicked:(id)sender { [self setMixerOn:!_mode]; }

// ---- mode ----
- (NSView *)activeModuleView {
    if (_modView.window) return _modView;
    for (NSView *sb in rbx_sidebars()) if (sb.window.isVisible || !_modView) return rbx_moduleView(sb);
    return nil;
}
- (BOOL)wanted { return _wanted; }
- (BOOL)paneAttached { return _paneMod != nil && _mv.window != nil; }
- (id)paneModule { return _paneMod; }
- (NSString *)host { return rbx_hostIsPane() ? @"pane" : @"browser"; }
- (NSString *)setHost:(NSString *)h {
    NSString *nh = [h isEqualToString:@"browser"] ? @"browser" : @"pane"; if ([nh isEqualToString:[self host]]) return [self host];
    BOOL was = _mode || _wanted;
    if (_mode) [self leaveMixer:YES]; _wanted = NO;
    [[NSUserDefaults standardUserDefaults] setObject:nh forKey:kRBXHostKey];
    [self syncAllButtons];
    if (was) [self setMixerOn:YES];
    rb_log(@"mixer: host -> %@ (reopen=%d)", nh, was);
    return nh;
}
// ---- pane host ----
- (BOOL)vertHosted { return _vertHost; }
- (void)setVertical:(BOOL)v {      // menu: reopen in the other place
    BOOL was = _mode; if (was) [self paneClose:NO];
    [[NSUserDefaults standardUserDefaults] setBool:v forKey:kRBXVertKey]; rb_log(@"mixer: Vertical Layout=%d (reopen=%d)", v, was);
    if (was) { _wsDetached = NO; [self paneOpen]; }
}
- (void)vertTeardown:(BOOL)restore {
    rbx_vUnobserve(); NSView *pcv = gVPcv;
    if (restore && pcv.window && !NSIsEmptyRect(gVFull) && NSEqualRects(pcv.frame, gVApplied)) { gVBusy = YES; pcv.frame = gVFull; gVBusy = NO; }
    gVPcv = nil; gVApplied = NSZeroRect; gVFull = NSZeroRect; gRBXVert = NO; gRBXTier = 0; _vertHost = NO;
    if (restore) { @try { id m = gVModule; if ([m respondsToSelector:SEL_("layoutPlayers")]) ((void(*)(id,SEL))objc_msgSend)(m, SEL_("layoutPlayers")); } @catch (id e) { rb_log(@"vertical: layoutPlayers exception %@", e); } [pcv setNeedsLayout:YES]; }
}
- (BOOL)vertOpen {
    if (_vertHost) { [_mv removeFromSuperview]; [self vertTeardown:YES]; _mv = nil; }
    NSView *pcv = rbx_findPCV(); if (!pcv || !pcv.superview) { rb_log(@"vertical: no PEPlayerContainerView found -> beside the viewer instead"); return NO; }
    RBMixerView *x = [self ensureMixer]; [x removeFromSuperview];
    gRBXVert = YES; gRBXTier = 0; x.autoresizingMask = NSViewNotSizable; x.frame = NSMakeRect(0, 0, MAX(100, pcv.frame.size.width), 300);
    gVPcv = pcv; gVFull = pcv.frame; gVApplied = NSZeroRect; gVParentSz = pcv.superview.frame.size;
    [pcv.superview addSubview:x positioned:NSWindowAbove relativeTo:nil];
    pcv.postsFrameChangedNotifications = YES; pcv.superview.postsFrameChangedNotifications = YES;
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    gVObs1 = [nc addObserverForName:NSViewFrameDidChangeNotification object:pcv queue:nil usingBlock:^(NSNotification *n) { if (gEnabled) rbx_vApply(); }];
    gVObs2 = [nc addObserverForName:NSViewFrameDidChangeNotification object:pcv.superview queue:nil usingBlock:^(NSNotification *n) { if (gEnabled) rbx_vApply(); }];
    _vertHost = YES; _mode = YES; _wanted = YES;
    rbx_vApply(); [x layoutAll]; [x reload]; [self syncAllButtons];
    rb_log(@"vertical: mixer under the viewer (container %@, mixer %@, tier %@, lower-pane proportion %.3f)", NSStringFromRect(pcv.frame), NSStringFromRect(x.frame), rbx_tierName(), rbx_vProp(pcv));
    rbl2_requestCheck(); return YES;
}
- (void)vertClose:(BOOL)forget {
    [_mv closePopovers]; [_mv removeFromSuperview]; [self vertTeardown:YES]; _mv = nil; _paneMod = nil; _mode = NO; if (forget) _wanted = NO;
    [self syncAllButtons]; rb_log(@"vertical: closed (forget=%d)", forget); rbl2_requestCheck();
}
- (void)paneOpen {
    if (gRBXQuitting) return;
    if (_vertHost || rbx_vertWanted()) { if ([self vertOpen]) return; }      // v650: under the viewer; any failure falls back to the pane beside it      // v615: the 0.5 s poll reopened it right after the quit guard closed it, before FCP saved the layout
    id deck = rbx_deckModule(); if (!deck) { rb_log(@"pane: no deck"); return; }
    RBMixerView *x = [self ensureMixer];
    if (_paneMod && [(NSArray *)msg0(deck, "submodules") containsObject:_paneMod]) { _mode = YES; return; }
    _paneMod = nil;
    _savedProps = [NSMutableDictionary dictionary]; for (id n in rbx_deckNodes(deck)) _savedProps[str(msg0(n, "identifier"))] = @(rbx_prop(n));
    double bw = [rbx_itemOf([[rbx_browserModule(deck) view] self]) frame].size.width, vw = 0; { id vm = ((id(*)(id,SEL,id))objc_msgSend)(deck, SEL_("moduleForIdentifier:"), @"PEMainDisplayArea"); vw = [rbx_itemOf([vm view]) frame].size.width; }
    id m = [[rbx_paneClass() alloc] init];
    ((void(*)(id,SEL,id))objc_msgSend)(m, SEL_("setIdentifier:"), kRBXPaneId);
    x.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable; x.frame = NSMakeRect(0, 0, 420, 400);
    ((void(*)(id,SEL,id))objc_msgSend)(m, SEL_("setView:"), x);
    _paneMod = m;
    NSArray *subs = msg0(deck, "submodules"); id br = rbx_browserModule(deck); NSUInteger at = br ? [subs indexOfObject:br] + 1 : 1;
    @try { ((void(*)(id,SEL,id,NSUInteger))objc_msgSend)(deck, SEL_("insertSubmodule:atIndex:"), m, at); } @catch (id e) { rb_log(@"pane insert exception %@", e); _paneMod = nil; return; }
    _mode = YES; _wanted = YES;
    @try {      // v596 (Brian 2026-11-23): like Scopes / Angles, the pane's width comes out of the VIEWER only; the browser keeps its width
        id pn = rbx_nodeFor(deck, kRBXPaneId), bn = rbx_nodeFor(deck, @"PEMediaEventOrganizerContainerModule"), vn = rbx_nodeFor(deck, @"PEMainDisplayArea");
        id bm = rbx_browserModule(deck); BOOL brVis = bm && bn && ((BOOL(*)(id,SEL))objc_msgSend)(bm, SEL_("isVisible"));
        if (!brVis) bw = 0;
        double pb = brVis ? [_savedProps[@"PEMediaEventOrganizerContainerModule"] doubleValue] : 0, pv = [_savedProps[@"PEMainDisplayArea"] doubleValue], tot = bw + vw;
        if (pn && vn && vw > 400 && pb + pv > 0) {
            // v597 (Brian 2026-11-23): like Scopes, the viewer shrinks to the width the picture needs at its height; the pane gets the empty space beside it
            double want = rbx_fitPaneWidth(deck, vw);
            if (want < 100) { want = [[NSUserDefaults standardUserDefaults] doubleForKey:kRBXWidthKey]; if (want < 100) want = 560; }
            want = MAX(220, MIN(want, vw - 320));      // the viewer keeps at least 320 px
            double P = pb + pv, share = P * want / tot; rbx_setProp(pn, share);
            if (brVis) rbx_setProp(bn, P * bw / tot);      // browser unchanged
            rbx_setProp(vn, P * (vw - want) / tot);
            ((void(*)(id,SEL))objc_msgSend)(deck, SEL_("layout")); [[deck view] layoutSubtreeIfNeeded];
            rb_log(@"pane: width %.0f taken from the viewer (viewer %.0f -> %.0f, browser %.0f %@)", want, vw, vw - want, bw, brVis ? @"kept" : @"hidden");
            gRBXOpenW = x.superview ? x.superview.frame.size.width : 0;
        }
    } @catch (id e) { rb_log(@"pane proportions exception %@", e); }
    [x reload]; [self syncAllButtons];
    rb_log(@"pane: inserted at %lu, submodules=%lu view frame %@", (unsigned long)at, (unsigned long)[(NSArray *)msg0(deck, "submodules") count], NSStringFromRect(x.frame));
    rbl2_requestCheck();
}
- (void)paneClose:(BOOL)forget {
    if (_vertHost) { [self vertClose:forget]; return; }
    id deck = rbx_deckModule();
    if (_mv.window) { double w = _mv.superview.frame.size.width; if (w > 100 && fabs(w - gRBXOpenW) > 4) { [[NSUserDefaults standardUserDefaults] setDouble:w forKey:kRBXWidthKey]; rb_log(@"pane: width %.0f remembered (resized by hand)", w); } }      // v614: only a width the user dragged is remembered (each close used to save the opened width minus the divider, so it shrank every time, and a squeezed 220 px open overwrote it)
    [_mv closePopovers];
    if (_paneMod && deck) { @try { ((void(*)(id,SEL,id))objc_msgSend)(deck, SEL_("removeSubmodule:"), _paneMod); } @catch (id e) { rb_log(@"pane remove exception %@", e); } }
    [_mv removeFromSuperview]; _mv = nil; _paneMod = nil; _mode = NO; if (forget) _wanted = NO;      // fresh view per open: LK removes the module view from its superview lazily, which would pull a re-used view out of its next host
    if (deck && _savedProps) { @try { for (NSString *k in _savedProps) { id n = rbx_nodeFor(deck, k); if (n) rbx_setProp(n, [_savedProps[k] doubleValue]); } ((void(*)(id,SEL))objc_msgSend)(deck, SEL_("layout")); [[deck view] layoutSubtreeIfNeeded]; } @catch (id e) { rb_log(@"pane restore exception %@", e); } }
    [self syncAllButtons];
    rb_log(@"pane: closed (forget=%d)", forget); rbl2_requestCheck();
}
- (void)setMixerOn:(BOOL)on {
    [[NSUserDefaults standardUserDefaults] setBool:on forKey:@"RBMixerWanted"];
    if (rbx_hostIsPane()) { if (on == _mode && on == _wanted) return; if (on) [self paneOpen]; else [self paneClose:YES]; return; }
    if (on == _mode) return;
    if (!on) { [self leaveMixer:YES]; return; }
    NSView *mv = [self activeModuleView]; NSView *split = mv ? rbx_splitOf(mv) : nil;
    if (!mv || !split) { rb_log(@"mixer: no browser module view"); return; }
    RBMixerView *x = [self ensureMixer]; x.frame = split.frame; x.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [mv addSubview:x positioned:NSWindowAbove relativeTo:split]; split.hidden = YES; _splitHidden = split; _modView = mv; _mode = YES;
    [x reload]; [self syncAllButtons];
    rb_log(@"mixer: entered (split frame %@)", NSStringFromRect(split.frame));
}
- (void)leaveMixer:(BOOL)resync {
    if (!_mode) return;
    if (rbx_hostIsPane()) { [self paneClose:YES]; return; }
    _mode = NO;
    [_mv closePopovers]; [_mv removeFromSuperview]; _splitHidden.hidden = NO; _splitHidden = nil;
    NSView *mv = _modView; _modView = nil;
    if (resync) { id mod = nil; for (NSView *sb in rbx_sidebars()) if (rbx_moduleView(sb) == mv) mod = rbx_moduleOf(sb); if (mod) { @try { ((void(*)(id,SEL))gXSync)(mod, SEL_("_syncSidebarButtonsToVisibleState")); } @catch (id e) {} } }
    [self syncAllButtons];
    rb_log(@"mixer: left");
}
- (void)leaveBeforeNative { if (_mode && !rbx_hostIsPane()) [self leaveMixer:NO]; }
- (void)leaveForWorkspace {
    if (rbx_hostIsPane()) { if (_mode) { _wsDetached = YES; [self paneClose:NO]; dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ _wsDetached = NO; }); } return; }
    if (_mode) [self leaveMixer:YES];
}
- (void)afterNativeSync:(id)module {
    @try {
        NSView *mv = [module respondsToSelector:@selector(view)] ? [module view] : nil;
        BOOL paneHost = rbx_hostIsPane();
        for (NSView *sb in rbx_sidebars()) {
            if (paneHost) { NSButton *o2 = [self ourButtonIn:sb]; o2.state = (_mode || _wanted) ? NSControlStateValueOn : NSControlStateValueOff; continue; }
            if (mv && rbx_moduleView(sb) != mv) continue;
            NSButton *ours = [self ourButtonIn:sb]; BOOL mine = _mode && _modView == rbx_moduleView(sb);
            if (mine) {
                for (NSString *g in @[@"librarySidebarButton", @"mediaSidebarButton", @"contentSidebarButton"]) { id b = msg0(module, g.UTF8String); if ([b respondsToSelector:@selector(setState:)]) ((void(*)(id,SEL,NSInteger))objc_msgSend)(b, @selector(setState:), 0); }
                NSView *split = rbx_splitOf(rbx_moduleView(sb)); if (split && !split.hidden) split.hidden = YES;
            }
            ours.state = mine ? NSControlStateValueOn : NSControlStateValueOff;
        }
    } @catch (id e) { rb_log(@"mixer afterNativeSync exception %@", e); }
}
- (void)syncAllButtons { for (NSView *sb in rbx_sidebars()) { id m = rbx_moduleOf(sb); if (m) [self afterNativeSync:m]; } }

// ---- menu ----
- (void)ensureMenu {
    return;      // v264: the menu items live in Splices > Role Bus (RoleBus.m)
    if (gRBXFlags & 4) return;
    if (_menuItem && _menuItem.menu) return;
    NSMenu *view = [[[NSApp mainMenu] itemWithTitle:@"View"] submenu]; if (!view) return;
    for (NSMenuItem *it in [view.itemArray copy]) if (it.tag == 0x52425853) [view removeItem:it];
    NSString *cn = rb_uniq(@"RBXMenuTarget");
    Class tc = objc_allocateClassPair([NSObject class], cn.UTF8String, 0);
    class_addMethod(tc, SEL_("rbxToggle:"), imp_implementationWithBlock(^(id s, id sender) { [[RBMixerCtl shared] setMixerOn:![[RBMixerCtl shared] mixerOn]]; }), "v@:@");
    class_addMethod(tc, @selector(validateMenuItem:), imp_implementationWithBlock(^BOOL(id s, NSMenuItem *it) { it.title = [[RBMixerCtl shared] mixerOn] || [[RBMixerCtl shared] wanted] ? @"Hide Role Mixer" : @"Show Role Mixer"; return gEnabled && (rbx_hostIsPane() || [rbx_sidebars() count] > 0); }), "B@:@");
    objc_registerClassPair(tc); _menuTarget = [tc new];
    NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:@"Show Role Mixer" action:SEL_("rbxToggle:") keyEquivalent:@""]; it.target = _menuTarget; it.tag = 0x52425853;
    NSInteger idx = -1; for (NSUInteger i = 0; i < view.itemArray.count; i++) if (view.itemArray[i].tag == 0x52427573 && view.itemArray[i].action) idx = (NSInteger)i;
    if (idx >= 0) [view insertItem:it atIndex:idx + 1]; else [view addItem:it];
    _menuItem = it;
}
- (void)shutdown {
    [_timer invalidate]; _timer = nil;
    if (_mode) [self leaveMixer:YES];
    _wanted = NO;
    [_mv closePopovers]; [_mv removeFromSuperview]; _mv = nil;
    [self removeButtons];
    if (_menuItem.menu) [_menuItem.menu removeItem:_menuItem]; _menuItem = nil;
    [[NSNotificationCenter defaultCenter] removeObserver:self]; _observing = NO;
    for (NSView *sb in rbx_sidebars()) { id m = rbx_moduleOf(sb); if (m && gXSync) { @try { ((void(*)(id,SEL))gXSync)(m, SEL_("_syncSidebarButtonsToVisibleState")); } @catch (id e) {} } }
}
@end

// ---------- swizzles on FFEventLibraryModule ----------
static void rbx_hookVDL(id self, SEL _cmd) {
    ((void(*)(id,SEL))gXVDL)(self, _cmd);
    @try { if (gEnabled) dispatch_async(dispatch_get_main_queue(), ^{ [[RBMixerCtl shared] ensureButtons]; }); } @catch (id e) {}
}
static void rbx_hookSync(id self, SEL _cmd) {
    ((void(*)(id,SEL))gXSync)(self, _cmd);
    @try { if (gEnabled) [[RBMixerCtl shared] afterNativeSync:self]; } @catch (id e) { rb_log(@"mixer sync hook exception %@", e); }
}
#define RBX_ACT(i) static void rbx_hookAct##i(id self, SEL _cmd, id sender) { @try { if (gEnabled) [[RBMixerCtl shared] leaveBeforeNative]; } @catch (id e) {} ((void(*)(id,SEL,id))gXAct[i])(self, _cmd, sender); }
RBX_ACT(0) RBX_ACT(1) RBX_ACT(2) RBX_ACT(3) RBX_ACT(4) RBX_ACT(5)
static IMP gXActHooks[6] = { (IMP)rbx_hookAct0, (IMP)rbx_hookAct1, (IMP)rbx_hookAct2, (IMP)rbx_hookAct3, (IMP)rbx_hookAct4, (IMP)rbx_hookAct5 };

// workspace switches rebuild the window layout (crashed FCP once with the mixer overlay inside the old browser module): leave mixer mode first
static IMP gXWs[4];
static NSString *const kRBXWsSel[4] = { @"chooseWorkspaceDefault:", @"chooseWorkspaceOrganize:", @"chooseWorkspaceColorEffects:", @"chooseWorkspaceDualDisplays:" };
#define RBX_WS(i) static void rbx_hookWs##i(id self, SEL _cmd, id sender) { @try { if (gEnabled) [[RBMixerCtl shared] leaveForWorkspace]; } @catch (id e) {} ((void(*)(id,SEL,id))gXWs[i])(self, _cmd, sender); }
RBX_WS(0) RBX_WS(1) RBX_WS(2) RBX_WS(3)
static IMP gXWsHooks[4] = { (IMP)rbx_hookWs0, (IMP)rbx_hookWs1, (IMP)rbx_hookWs2, (IMP)rbx_hookWs3 };

static void rbr_enabledChanged(BOOL on);      // RoleBusRolesIndex.m
static void rbr_install(Class meta);
static void rbx_linkClose(NSString *why) {
    RBMixerCtl *c = [RBMixerCtl shared]; BOOL open = [c mixerOn] || [c wanted];
    rbx_closeBusFxWindows();
    if (open) { [c setMixerOn:NO]; rb_log(@"link: mixer closed (%@)", why); }
}
static void rbx_enabledChanged(BOOL on) {
    rbr_enabledChanged(on);
    dispatch_async(dispatch_get_main_queue(), ^{ if (!on) [[RBMixerCtl shared] shutdown]; else [[RBMixerCtl shared] start]; });
}

// ---------- bridge / test methods ----------
#define RBX_MAIN(expr) ({ __block id rr = nil; void (^blk)(void) = ^{ rr = (expr); }; if ([NSThread isMainThread]) blk(); else dispatch_sync(dispatch_get_main_queue(), blk); rr; })
#ifdef ROLEBUS_TEST_ACCESSORS
static NSString *x_status(id s, SEL c) {
    return RBX_MAIN(({
        RBMixerCtl *ctl = [RBMixerCtl shared]; RBMixerView *mv = [ctl mixerView];
        NSMutableString *o = [NSMutableString stringWithFormat:@"host=%@ paneAttached=%d wanted=%d enabled=%d mixesHidden=%d banner=%.0f hold=%.0f mixerOn=%d view=%@ frame=%@ window=%d buttons=%lu\n", [ctl host], [ctl paneAttached], [ctl wanted], gEnabled, rbx_hiddenNow(), [mv bannerH], gRBXHoldT, [ctl mixerOn], mv ? @"yes" : @"no", mv ? NSStringFromRect(mv.frame) : @"-", mv.window != nil, (unsigned long)[rbx_sidebars() count]];
        for (NSView *sb in rbx_sidebars()) { NSButton *b = nil; for (NSView *v in sb.subviews) if (v.tag == kRBXBtnTag) b = (NSButton *)v;
            [o appendFormat:@"sidebar %@ ours=%@ state=%ld", NSStringFromRect(sb.frame), b ? NSStringFromRect(b.frame) : @"none", b ? (long)b.state : -1L];
            id m = rbx_moduleOf(sb); for (NSString *g in @[@"librarySidebarButton", @"mediaSidebarButton", @"contentSidebarButton"]) { id bb = msg0(m, g.UTF8String); [o appendFormat:@" %@=%ld", [g substringToIndex:3], [bb respondsToSelector:@selector(state)] ? (long)((NSInteger(*)(id,SEL))objc_msgSend)(bb, @selector(state)) : -9L]; }
            NSView *split = rbx_splitOf(sb.superview); [o appendFormat:@" splitHidden=%d\n", split.hidden]; }
        for (RBMixerStrip *st in [mv strips]) [o appendFormat:@"strip %@ dim=%d lvl=%.2f dB muted=%d soloed=%d fx=%d meterPeak=%.4f frame=%@\n", st.roleName, st.dim, st.levelDB, st.muted, st.soloed, st.fxActive, st.bus.meterPeak, NSStringFromRect(st.frame)];
        o; }));
}
static NSString *x_setHost(id s, SEL c, NSString *h) { RBX_MAIN(({ [[RBMixerCtl shared] setHost:h]; @"ok"; })); return x_status(s, c); }
static NSString *x_show(id s, SEL c) { RBX_MAIN(({ [[RBMixerCtl shared] setMixerOn:YES]; @"ok"; })); return x_status(s, c); }
static NSString *x_hide(id s, SEL c) { RBX_MAIN(({ [[RBMixerCtl shared] setMixerOn:NO]; @"ok"; })); return x_status(s, c); }
static NSString *x_toggle(id s, SEL c) { RBX_MAIN(({ [[RBMixerCtl shared] setMixerOn:![[RBMixerCtl shared] mixerOn]]; @"ok"; })); return x_status(s, c); }
static NSString *rbx_snapView(NSView *v, NSString *path) {
    if (!v) return @"no view";
    NSBitmapImageRep *rep = [v bitmapImageRepForCachingDisplayInRect:v.bounds]; [v cacheDisplayInRect:v.bounds toBitmapImageRep:rep];
    NSData *d = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}]; [d writeToFile:path atomically:YES];
    return [NSString stringWithFormat:@"wrote %lu bytes %@", (unsigned long)d.length, NSStringFromRect(v.bounds)];
}
static NSString *x_snap(id s, SEL c, NSString *path) { return RBX_MAIN(({ RBMixerView *mv = [[RBMixerCtl shared] mixerView]; [mv layoutSubtreeIfNeeded]; rbx_snapView(mv.window ? mv : nil, path); })); }
static NSString *x_viewsAt(id s, SEL c, NSString *xy) { return RBX_MAIN(({ NSMutableString *o = [NSMutableString string];
    NSWindow *w = nil; for (NSWindow *x in [NSApp windows]) if (x.visible && (!w || x.frame.size.width * x.frame.size.height > w.frame.size.width * w.frame.size.height)) w = x; NSArray *pp = [xy componentsSeparatedByString:@","];
    NSView *cv = w.contentView.superview ?: w.contentView; NSPoint p = NSMakePoint([pp[0] doubleValue], w.frame.size.height - [pp[1] doubleValue]);
    NSView *h = [cv hitTest:p]; [o appendFormat:@"win %@ hit %@\n", NSStringFromRect(w.frame), h];
    for (NSView *v = h; v; v = v.superview) [o appendFormat:@"  %@ %@\n", NSStringFromClass([v class]), NSStringFromRect(v.frame)];
    for (NSView *v in h.subviews) { [o appendFormat:@"  child %@ %@ %@\n", NSStringFromClass([v class]), NSStringFromRect(v.frame), v.subviews.count ? @"+" : @""]; for (NSView *x in v.subviews) [o appendFormat:@"     %@ %@ tip=%@\n", NSStringFromClass([x class]), NSStringFromRect(x.frame), x.toolTip]; }
    NSView *par = h.superview; for (int k = 0; k < 2 && par; k++, par = par.superview) { [o appendFormat:@"subviews of %@:\n", NSStringFromClass([par class])];
        for (NSView *v in par.subviews) [o appendFormat:@"    %@ %@ hidden=%d %@\n", NSStringFromClass([v class]), NSStringFromRect(v.frame), v.hidden, [v respondsToSelector:@selector(toolTip)] ? v.toolTip : @""]; }
    o; })); }
static NSString *x_snapBrowser(id s, SEL c, NSString *path) {
    return RBX_MAIN(({ NSView *mv = nil, *sbv = nil; for (NSView *sb in rbx_sidebars()) { mv = rbx_moduleView(sb); sbv = sb; } NSString *r = @"no module view";
        if (mv.window) {
            // cacheDisplayInRect of the module leaves the icon strip blank (separate layer-backed views): render module, then the strip's buttons on top
            NSBitmapImageRep *rep = [mv bitmapImageRepForCachingDisplayInRect:mv.bounds]; [mv cacheDisplayInRect:mv.bounds toBitmapImageRep:rep];
            NSImage *img = [[NSImage alloc] initWithSize:mv.bounds.size]; [img addRepresentation:rep];
            NSBitmapImageRep *srep = [sbv bitmapImageRepForCachingDisplayInRect:sbv.bounds]; [sbv cacheDisplayInRect:sbv.bounds toBitmapImageRep:srep];
            NSImage *out = [[NSImage alloc] initWithSize:mv.bounds.size];
            [out lockFocus]; [[NSColor colorWithWhite:0.12 alpha:1] setFill]; NSRectFill(NSMakeRect(0, 0, mv.bounds.size.width, mv.bounds.size.height));
            [img drawAtPoint:NSZeroPoint fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1];
            NSRect sf = sbv.frame; [rbx_rgb(40, 40, 42, 1) setFill]; NSRectFill(sf);
            for (NSView *b in sbv.subviews) { if (b.hidden || ![b isKindOfClass:[NSButton class]]) continue;
                NSButton *bt = (NSButton *)b; NSRect br = NSOffsetRect(b.frame, sf.origin.x, sf.origin.y);
                if (bt.state == NSControlStateValueOn) { [rbx_rgb(70, 76, 90, 1) setFill]; [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(br, 2, 2) xRadius:4 yRadius:4] fill]; }
                NSImage *bi = bt.image; if (bi) { NSImage *tint = [bi copy]; if (bi.isTemplate) { [tint lockFocus]; [(bt.state == NSControlStateValueOn ? rbx_rgb(120, 170, 255, 1) : rbx_rgb(200, 200, 205, 1)) set]; NSRectFillUsingOperation(NSMakeRect(0, 0, tint.size.width, tint.size.height), NSCompositingOperationSourceIn); [tint unlockFocus]; }
                    [tint drawInRect:NSMakeRect(NSMidX(br) - 9, NSMidY(br) - 9, 18, 18)]; } }
            [out unlockFocus];
            NSData *tiff = [out TIFFRepresentation]; NSBitmapImageRep *orep = [NSBitmapImageRep imageRepWithData:tiff]; NSData *d = [orep representationUsingType:NSBitmapImageFileTypePNG properties:@{}]; [d writeToFile:path atomically:YES];
            (void)srep; r = [NSString stringWithFormat:@"composite wrote %lu bytes %@", (unsigned long)d.length, NSStringFromRect(mv.bounds)];
        }
        r; }));
}
static NSString *x_snapPopover(id s, SEL c, NSString *path) {     // vibrant popover windows render blank in cacheDisplay: render an identical copy of the content in an offscreen dark window
    return RBX_MAIN(({ NSString *r = @"no popover";
        for (RBMixerStrip *st in [[[RBMixerCtl shared] mixerView] strips]) if (st.popover.shown) {
            RBMixerFxVC *vc = [RBMixerFxVC new]; vc.uid = st.uid; vc.roleName = st.roleName; [vc view]; @try { id live = [(id)st.popover.contentViewController valueForKey:@"_open"]; if (live) [vc setValue:[live mutableCopy] forKey:@"_open"]; } @catch (id e) {} [vc reloadRows];
            NSRect fr = vc.view.frame; NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(-5000, -5000, fr.size.width, fr.size.height) styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
            w.releasedWhenClosed = NO; w.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua]; w.backgroundColor = rbx_rgb(40, 40, 43, 1);
            NSView *host = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, fr.size.width, fr.size.height)]; w.contentView = host; NSBox *bg = [[NSBox alloc] initWithFrame:host.bounds]; bg.boxType = NSBoxCustom; bg.borderWidth = 0; bg.fillColor = rbx_rgb(44, 44, 47, 1); [host addSubview:bg]; [host addSubview:vc.view]; vc.view.frame = host.bounds; [w displayIfNeeded];
            r = rbx_snapView(host, path); [w close]; }
        r; }));
}
static NSString *x_closePopover(id s, SEL c) { return RBX_MAIN(({ for (RBMixerStrip *st in [[[RBMixerCtl shared] mixerView] strips]) [st closePopover]; @"closed"; })); }
static NSInteger gXEv = 9000;
static NSEvent *rbx_mouse(NSEventType ty, NSPoint wp, NSWindow *w, NSInteger clicks) {
    return [NSEvent mouseEventWithType:ty location:wp modifierFlags:0 timestamp:[NSProcessInfo processInfo].systemUptime windowNumber:w.windowNumber context:nil eventNumber:gXEv++ clickCount:clicks pressure:(ty == NSEventTypeLeftMouseUp ? 0 : 1)];
}
// control -> window point
static BOOL rbx_target(NSString *control, NSString *role, NSView **outView, NSPoint *outWin) {
    RBMixerView *mv = [[RBMixerCtl shared] mixerView]; if (!mv.window) return NO;
    if ([control isEqual:@"banner"]) { if ([mv bannerH] < 1) return NO; *outView = mv; *outWin = [mv convertPoint:NSMakePoint(NSMidX(mv.bounds), [mv bannerH] / 2) toView:nil]; return YES; }
    if ([control isEqual:@"kf"] || [control isEqual:@"lanes"]) {
        RBMixerListView *l = [mv listView];
        for (NSUInteger i = 0; i < l.rows.count; i++) if ([l.rows[i][@"name"] caseInsensitiveCompare:role] == NSOrderedSame || [l.rows[i][@"uid"] isEqual:role]) {
            NSRect r = [l rectOfRow:i glyph:control]; *outView = l; *outWin = [l convertPoint:NSMakePoint(NSMidX(r), NSMidY(r)) toView:nil]; return YES; }
        return NO;
    }
    RBMixerStrip *st = [mv stripForRole:role]; if (!st) return NO;
    NSRect r = [st rectFor:control]; if (NSIsEmptyRect(r)) return NO;
    *outView = st; *outWin = [st convertPoint:NSMakePoint(NSMidX(r), NSMidY(r)) toView:nil]; return YES;
}
static NSString *x_click(id s, SEL c, NSString *control, NSString *role) {
    return RBX_MAIN(({ NSView *v = nil; NSPoint wp; NSString *r = @"target not found";
        if (rbx_target(control, role, &v, &wp)) { NSWindow *w = v.window; [w sendEvent:rbx_mouse(NSEventTypeLeftMouseDown, wp, w, 1)]; [w sendEvent:rbx_mouse(NSEventTypeLeftMouseUp, wp, w, 1)]; r = @"clicked"; }
        r; }));
}
static NSString *x_dblclick(id s, SEL c, NSString *control, NSString *role) {
    return RBX_MAIN(({ NSView *v = nil; NSPoint wp; NSString *r = @"target not found";
        if (rbx_target(control, role, &v, &wp)) { NSWindow *w = v.window;
            [w sendEvent:rbx_mouse(NSEventTypeLeftMouseDown, wp, w, 1)]; [w sendEvent:rbx_mouse(NSEventTypeLeftMouseUp, wp, w, 1)];
            [w sendEvent:rbx_mouse(NSEventTypeLeftMouseDown, wp, w, 2)]; [w sendEvent:rbx_mouse(NSEventTypeLeftMouseUp, wp, w, 2)]; r = @"double-clicked"; }
        r; }));
}
// v551 test helpers: hold a fader drag open (no mouse-up), move it, release; scroll; and read strip state
static NSEvent *rbx_mouseF(NSEventType ty, NSPoint wp, NSWindow *w, NSInteger clicks, NSEventModifierFlags f) {
    return [NSEvent mouseEventWithType:ty location:wp modifierFlags:f timestamp:[NSProcessInfo processInfo].systemUptime windowNumber:w.windowNumber context:nil eventNumber:gXEv++ clickCount:clicks pressure:(ty == NSEventTypeLeftMouseUp ? 0 : 1)];
}
static NSPoint gXLast;
// v614: one-time repair: give the browser and the viewer equal widths again (pane closed), e.g. after a quit with the pane open squeezed the viewer
static NSString *x_evenDeck(id s, SEL c) {
    if ([[RBMixerCtl shared] mixerOn]) return @"close the mixer pane first";
    id deck = rbx_deckModule(); if (!deck) return @"no deck";
    id bn = rbx_nodeFor(deck, @"PEMediaEventOrganizerContainerModule"), vn = rbx_nodeFor(deck, @"PEMainDisplayArea"); if (!bn || !vn) return @"no nodes";
    double pb = rbx_prop(bn), pv = rbx_prop(vn), P = pb + pv; if (P <= 0) return @"no proportions";
    rbx_setProp(bn, P / 2); rbx_setProp(vn, P / 2); ((void(*)(id,SEL))objc_msgSend)(deck, SEL_("layout")); [[deck view] layoutSubtreeIfNeeded];
    NSString *r = [NSString stringWithFormat:@"browser:viewer %.3f:%.3f -> %.3f:%.3f", pb, pv, P / 2, P / 2]; rb_log(@"pane: even deck %@", r); return r;
}
static NSString *x_hold(id s, SEL c, double d0, NSString *role) {      // mouse-down on the fader at d0 dB (cap or track)
    return RBX_MAIN(({ RBMixerStrip *st = [[[RBMixerCtl shared] mixerView] stripForRole:role]; NSString *r = @"no strip";
        if (st.window) { RBXGeom g = [st geom]; NSPoint p = [st convertPoint:NSMakePoint(NSMidX(g.fpanel), [st yForDB:d0 geom:g]) toView:nil];
            gXLast = p; [st.window sendEvent:rbx_mouseF(NSEventTypeLeftMouseDown, p, st.window, 1, 0)]; r = [NSString stringWithFormat:@"down at %.2f; shows %.2f", d0, st.levelDB]; } r; }));
}
static NSString *x_move(id s, SEL c, double dy, int steps, int fine, NSString *role) {      // drag by dy points from the last pointer position (fine: 1 shift, 2 option)
    return RBX_MAIN(({ RBMixerStrip *st = [[[RBMixerCtl shared] mixerView] stripForRole:role]; NSString *r = @"no strip";
        if (st.window) { NSEventModifierFlags f = fine == 1 ? NSEventModifierFlagShift : fine == 2 ? NSEventModifierFlagOption : 0;
            NSPoint last = gXLast;
            for (int i = 1; i <= MAX(1, steps); i++) { NSPoint p = NSMakePoint(last.x, last.y - dy / MAX(1, steps)); last = p; gXLast = p; [st.window sendEvent:rbx_mouseF(NSEventTypeLeftMouseDragged, p, st.window, 1, f)]; }      // window y is up; dy > 0 = down the strip
            r = [NSString stringWithFormat:@"moved %.1f pt; shows %.3f", dy, st.levelDB]; } r; }));
}
static NSString *x_release(id s, SEL c, NSString *role) {
    return RBX_MAIN(({ RBMixerStrip *st = [[[RBMixerCtl shared] mixerView] stripForRole:role]; NSString *r = @"no strip";
        if (st.window) { NSPoint p = gXLast;
            [st.window sendEvent:rbx_mouseF(NSEventTypeLeftMouseUp, p, st.window, 1, 0)]; r = [NSString stringWithFormat:@"up; shows %.3f", st.levelDB]; } r; }));
}
static NSString *x_wheelOff(id s, SEL c, double dy, int precise, NSString *role) {      // v596: one vertical wheel event over the strip's fx box (not the meter): should scroll the strips sideways
    return RBX_MAIN(({ RBMixerStrip *st = [[[RBMixerCtl shared] mixerView] stripForRole:role]; NSString *r = @"no strip";
        if (st.window) { RBXGeom g = [st geom]; NSPoint wp = [st convertPoint:NSMakePoint(NSMidX(g.fx), NSMidY(g.fx)) toView:nil];
            NSPoint sp = [st.window convertPointToScreen:wp]; CGFloat H = NSMaxY([NSScreen screens].firstObject.frame);
            CGEventRef ce = CGEventCreateScrollWheelEvent(NULL, precise ? kCGScrollEventUnitPixel : kCGScrollEventUnitLine, 1, (int32_t)dy);
            CGEventSetLocation(ce, CGPointMake(sp.x, H - sp.y)); NSEvent *ev = [NSEvent eventWithCGEvent:ce]; CFRelease(ce);
            NSScrollView *sv = st.enclosingScrollView; double x0 = sv.contentView.bounds.origin.x;
            [st scrollWheel:ev];
            r = [NSString stringWithFormat:@"wheel %.0f precise=%d: scroll x %.0f -> %.0f (doc %.0f, clip %.0f, inScroll=%d) level %.2f", dy, precise, x0, sv.contentView.bounds.origin.x, sv.documentView.frame.size.width, sv.contentView.bounds.size.width, sv != nil, st.levelDB]; } r; }));
}
static NSString *x_scroll(id s, SEL c, double dy, int precise, NSString *role) {      // one scroll event over the meter, sent straight to the strip
    return RBX_MAIN(({ RBMixerStrip *st = [[[RBMixerCtl shared] mixerView] stripForRole:role]; NSString *r = @"no strip";
        if (st.window) { RBXGeom g = [st geom]; NSPoint wp = [st convertPoint:NSMakePoint(NSMidX(g.fpanel), NSMidY(g.fpanel)) toView:nil];
            NSPoint sp = [st.window convertPointToScreen:wp]; CGFloat H = NSMaxY([NSScreen screens].firstObject.frame);
            CGEventRef ce = CGEventCreateScrollWheelEvent(NULL, precise ? kCGScrollEventUnitPixel : kCGScrollEventUnitLine, 1, (int32_t)dy);
            CGEventSetLocation(ce, CGPointMake(sp.x, H - sp.y)); NSEvent *ev = [NSEvent eventWithCGEvent:ce]; CFRelease(ce);
            [st scrollWheel:ev]; r = [NSString stringWithFormat:@"scrolled %.0f (inv=%d precise=%d dY=%.2f); shows %.3f", dy, ev.isDirectionInvertedFromDevice, ev.hasPreciseScrollingDeltas, ev.scrollingDeltaY, st.levelDB]; } r; }));
}
static NSString *x_stripInfo(id s, SEL c, NSString *role) {
    return RBX_MAIN(({ RBMixerStrip *st = [[[RBMixerCtl shared] mixerView] stripForRole:role]; NSString *r = @"no strip";
        if (st) { NSString *key = rbm_meterKey(rbm_root(), st.bus.roleUID ?: st.uid); os_unfair_lock_lock(&gSlotRolesLock); NSUInteger i = key && gSlotRoles ? [gSlotRoles indexOfObject:key] : NSNotFound; os_unfair_lock_unlock(&gSlotRolesLock); r = [NSString stringWithFormat:@"lvl=%.3f thumbA=%.2f slot=%ld trim=%.4f trimGen=%ld gen=%ld undo=%@", st.levelDB, st.thumbAlpha, (long)(i == NSNotFound ? -1 : (long)i), i == NSNotFound ? -1.0 : gSlots[i].trim, i == NSNotFound ? -1L : gSlots[i].trimGen, i == NSNotFound ? -1L : gSlots[i].gen, [seqUndoManager() undoActionName] ?: @"-"]; } r; }));
}
static NSString *x_drag(id s, SEL c, double d0, double d1, int steps, NSString *role) {
    return RBX_MAIN(({ RBMixerStrip *st = [[[RBMixerCtl shared] mixerView] stripForRole:role]; NSString *r = @"no strip";
        if (st.window) { NSWindow *w = st.window; RBXGeom g = [st geom];
            NSPoint p0 = [st convertPoint:NSMakePoint(NSMidX(g.fpanel), [st yForDB:d0 geom:g]) toView:nil];
            [w sendEvent:rbx_mouse(NSEventTypeLeftMouseDown, p0, w, 1)];
            for (int i = 1; i <= steps; i++) { double dB = d0 + (d1 - d0) * i / steps; NSPoint p = [st convertPoint:NSMakePoint(NSMidX(g.fpanel), [st yForDB:dB geom:g]) toView:nil]; [w sendEvent:rbx_mouse(NSEventTypeLeftMouseDragged, p, w, 1)]; }
            NSPoint p1 = [st convertPoint:NSMakePoint(NSMidX(g.fpanel), [st yForDB:d1 geom:g]) toView:nil];
            [w sendEvent:rbx_mouse(NSEventTypeLeftMouseUp, p1, w, 1)];
            r = [NSString stringWithFormat:@"dragged to %.2f dB; strip shows %.2f", d1, st.levelDB]; }
        r; }));
}
static NSString *x_panDrag(id s, SEL c, double dx, int steps, NSString *role) {      // synthesized mouse drag on the pan knob (dx px; 0 dx = double-click reset)
    return RBX_MAIN(({ RBMixerStrip *st = [[[RBMixerCtl shared] mixerView] stripForRole:role]; NSString *r = @"no strip";
        if (st.window) { NSWindow *w = st.window; RBXGeom g = [st geom]; NSPoint m = NSMakePoint(NSMidX(g.knob), NSMidY(g.knob));
            NSPoint p0 = [st convertPoint:m toView:nil];
            if (dx == 0) { [w sendEvent:rbx_mouse(NSEventTypeLeftMouseDown, p0, w, 2)]; [w sendEvent:rbx_mouse(NSEventTypeLeftMouseUp, p0, w, 2)]; }
            else { [w sendEvent:rbx_mouse(NSEventTypeLeftMouseDown, p0, w, 1)];
                for (int i = 1; i <= steps; i++) [w sendEvent:rbx_mouse(NSEventTypeLeftMouseDragged, [st convertPoint:NSMakePoint(m.x + dx * i / steps, m.y) toView:nil], w, 1)];
                [w sendEvent:rbx_mouse(NSEventTypeLeftMouseUp, [st convertPoint:NSMakePoint(m.x + dx, m.y) toView:nil], w, 1)]; }
            r = [NSString stringWithFormat:@"pan now %.1f (strip %.1f)", [RBBusModel panForRole:role], st.pan]; }
        r; }));
}
static NSString *x_tab(id s, SEL c, int t) {      // click the tab (synthesized mouse down/up on the tab rect)
    return RBX_MAIN(({ RBMixerView *mv = [[RBMixerCtl shared] mixerView]; NSString *r = @"no view";
        if (mv.window) { NSWindow *w = mv.window; NSRect tr = [mv tabRect:t];
            NSPoint p = [mv convertPoint:NSMakePoint(NSMidX(tr), NSMidY(tr)) toView:nil];
            [w sendEvent:rbx_mouse(NSEventTypeLeftMouseDown, p, w, 1)]; [w sendEvent:rbx_mouse(NSEventTypeLeftMouseUp, p, w, 1)];
            r = [NSString stringWithFormat:@"tab=%ld strips=%lu", (long)mv.tab, (unsigned long)mv.strips.count]; }
        r; }));
}
static NSString *x_pickFx(id s, SEL c, NSString *name, NSString *role) {
    return RBX_MAIN(({ RBMixerStrip *st = [[[RBMixerCtl shared] mixerView] stripForRole:role]; NSString *r = @"no strip / no popover";
        RBMixerFxVC *vc = (RBMixerFxVC *)st.popover.contentViewController;
        if (vc) { r = @"effect not in the menu";
            for (NSMenuItem *cat in [vc addPopup].menu.itemArray) for (NSMenuItem *it in cat.submenu.itemArray) if ([it.title caseInsensitiveCompare:name] == NSOrderedSame) { [vc addPicked:it]; r = [NSString stringWithFormat:@"picked %@ in %@", it.title, cat.title]; goto done; } }
        done: r; }));
}
static NSString *x_fxAct(id s, SEL c, NSString *act, int idx, NSString *role) {      // click the popover's checkbox / remove / edit button; "slider:<value>" moves the first slider of effect idx
    return RBX_MAIN(({ RBMixerStrip *st = [[[RBMixerCtl shared] mixerView] stripForRole:role]; NSString *r = @"no popover"; NSView *pv = st.popover.contentViewController.view;
        if ([act hasPrefix:@"slider:"]) { double v = [[act substringFromIndex:7] doubleValue]; r = @"no slider";
            __block NSSlider *found = nil; __block void (^walk)(NSView *) = nil; __weak __block void (^weakWalk)(NSView *) = nil;
            walk = ^(NSView *x) { if (!found && [x isKindOfClass:[NSSlider class]] && (((NSControl *)x).tag >> 8) == idx) found = (NSSlider *)x; void (^sw)(NSView *) = weakWalk; for (NSView *k in x.subviews) if (sw) sw(k); };
            weakWalk = walk; walk(pv); walk = nil;
            if (found) { found.doubleValue = v; [found sendAction:found.action to:found.target]; r = [NSString stringWithFormat:@"slider -> %g", v]; } }
        else
        for (NSView *v in pv.subviews) for (NSView *b in v.subviews) if ([b isKindOfClass:[NSButton class]] && ((NSButton *)b).tag == idx) {
            NSString *bid = ((NSButton *)b).identifier; BOOL isCheck = ![bid isEqual:@"rm"] && ![bid isEqual:@"edit"];
            if (([act isEqual:@"toggle"] && isCheck) || ([act isEqual:@"remove"] && [bid isEqual:@"rm"]) || ([act isEqual:@"edit"] && [bid isEqual:@"edit"])) { [(NSButton *)b performClick:nil]; r = [NSString stringWithFormat:@"%@ clicked", act]; } }
        r; }));
}
static NSString *x_hover(id s, SEL c, NSString *role, BOOL on) {      // v537: meter hover (fader cap fade) without a real mouse; also reports the fx tooltip
    return RBX_MAIN(({ RBMixerStrip *st = [[[RBMixerCtl shared] mixerView] stripForRole:role]; NSString *r = @"no strip";
        if (st) { [st setMeterHover:on]; r = [NSString stringWithFormat:@"hover=%d thumbA=%.2f fxState=%ld tip=%@", on, st.thumbAlpha, (long)st.fxState, st.fxTip ?: @"-"]; } r; }));
}
// v563 test helpers
static NSString *x_master(id s, SEL c, NSString *arg) {      // v617: "" = report; "left" | "right" | "<width>" | "grip:<dx>" (drag the grip by dx points) | "gripReset"
    return RBX_MAIN(({ NSString *out = nil;
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults]; RBMixerView *v = gRBXMixView;
        if ([arg isEqual:@"left"] || [arg isEqual:@"right"]) [ud setBool:[arg isEqual:@"right"] forKey:kRBXMasterRightKey];
        else if (([arg hasPrefix:@"grip:"] || [arg hasPrefix:@"oute:"]) && v.window) { NSPoint p0 = [v convertPoint:NSMakePoint([arg hasPrefix:@"oute:"] ? [[v valueForKey:@"_outX"] doubleValue] : [[v valueForKey:@"_divX"] doubleValue] + 0.5, v.bounds.size.height / 2) toView:nil]; double dx = [[arg substringFromIndex:5] doubleValue];
            [v mouseDown:rbx_mouse(NSEventTypeLeftMouseDown, p0, v.window, 1)]; for (int i = 1; i <= 10; i++) [v mouseDragged:rbx_mouse(NSEventTypeLeftMouseDragged, NSMakePoint(p0.x + dx * i / 10, p0.y), v.window, 1)];
            [v mouseUp:rbx_mouse(NSEventTypeLeftMouseUp, NSMakePoint(p0.x + dx, p0.y), v.window, 1)]; }
        else if ([arg hasPrefix:@"edge:"] && v.window) { NSPoint p0 = [v convertPoint:NSMakePoint(v.bounds.size.width / 2, 2) toView:nil]; double dy = [[arg substringFromIndex:5] doubleValue];      // v651 test: drag the top edge (dy > 0 = up)
            NSView *hit = [v.window.contentView hitTest:[v.window.contentView convertPoint:p0 fromView:nil]]; rb_log(@"edge test: hit %@ (mixer=%d)", [hit class], hit == v);
            [v mouseDown:rbx_mouse(NSEventTypeLeftMouseDown, p0, v.window, 1)]; for (int i = 1; i <= 10; i++) [v mouseDragged:rbx_mouse(NSEventTypeLeftMouseDragged, NSMakePoint(p0.x, p0.y + dy * i / 10), v.window, 1)];
            [v mouseUp:rbx_mouse(NSEventTypeLeftMouseUp, NSMakePoint(p0.x, p0.y + dy), v.window, 1)]; }
        else if ([arg isEqual:@"edgeReset"] && v.window) { NSPoint p0 = [v convertPoint:NSMakePoint(v.bounds.size.width / 2, 2) toView:nil]; [v mouseDown:rbx_mouse(NSEventTypeLeftMouseDown, p0, v.window, 2)]; }
        else if ([arg hasPrefix:@"view:"]) { SEL sl = NSSelectorFromString([arg substringFromIndex:5]); if ([v respondsToSelector:sl]) ((void(*)(id,SEL,id))objc_msgSend)(v, sl, nil); }      // v651 test: a View menu item
        else if ([arg hasPrefix:@"pane:"]) [v setFrameSize:NSMakeSize(MAX(100, [[arg substringFromIndex:5] doubleValue]), v.frame.size.height)];      // test: pretend the pane is this wide (until the next layout by the host)
        else if ([arg isEqual:@"gripReset"] && v.window) { NSPoint p0 = [v convertPoint:NSMakePoint([[v valueForKey:@"_divX"] doubleValue] + 0.5, v.bounds.size.height / 2) toView:nil]; [v mouseDown:rbx_mouse(NSEventTypeLeftMouseDown, p0, v.window, 2)]; }
        else if (arg.doubleValue >= 1) [ud setDouble:arg.doubleValue forKey:kRBXMasterWKey];
        [v layoutAll];
        RBMixerStrip *ms = nil; for (RBMixerStrip *st in v.strips) if (st.isMaster) ms = st;
        NSRect mf = ms && ms.superview ? [v convertRect:ms.frame fromView:ms.superview] : NSZeroRect;
        out = [NSString stringWithFormat:@"outX=%@ strips=%@ right=%d width=%.0f eff=%.0f divX=%@ masterFrame=%@ pane=%.0f", v ? [v valueForKey:@"_outX"] : @"-", v ? NSStringFromRect([(NSView *)[v valueForKey:@"_stripScroll"] frame]) : @"-", rbx_masterRight(), rbx_masterW(), v ? [v effMasterW] : 0, v ? [v valueForKey:@"_divX"] : @"-", NSStringFromRect(mf), v.bounds.size.width]; out; }));
}
static NSString *x_vertical(id s, SEL c, NSString *arg) {      // "" = report; "1"/"yes"/"0"/"no" set Vertical Layout (reopens the mixer if open)
    return RBX_MAIN(({ if (arg.length) [[RBMixerCtl shared] setVertical:[@[@"1", @"yes", @"true", @"on"] containsObject:[arg lowercaseString]]];
        [NSString stringWithFormat:@"vertical wanted=%d hosted=%d tier=%@ H=%.0f", rbx_vertWanted(), [[RBMixerCtl shared] vertHosted], gRBXVert ? rbx_tierName() : @"-", [[RBMixerCtl shared] mixerView].frame.size.height]; }));
}
static NSString *x_mixH(id s, SEL c, double h) {      // test override of the mixer height (0 = FCP's Scopes rule); re-applies the layout
    return RBX_MAIN(({ gRBXMixHOverride = isfinite(h) ? h : 0; if ([[RBMixerCtl shared] vertHosted]) rbx_vApply(); [NSString stringWithFormat:@"override=%.0f mixer height=%.0f tier=%@", gRBXMixHOverride, [[RBMixerCtl shared] mixerView].frame.size.height, gRBXVert ? rbx_tierName() : @"-"]; }));
}
static NSString *x_tier(id s, SEL c) {
    return RBX_MAIN(({ NSView *pcv = gVPcv; RBMixerView *mv = [[RBMixerCtl shared] mixerView];
        [NSString stringWithFormat:@"tier=%@ vertical=%d mixer=%@ container=%@ full=%@ lowerProp=%.3f thick=%.0f strips=%.0fx%.0f", gRBXVert ? rbx_tierName() : @"-", gRBXVert, mv ? NSStringFromRect(mv.frame) : @"-", pcv ? NSStringFromRect(pcv.frame) : @"-", NSStringFromRect(gVFull), pcv ? rbx_vProp(pcv) : 0.0, pcv ? rbx_vThick(pcv) : 0.0, 72.0, gRBXVH]; }));
}
static NSString *x_style(id s, SEL c, NSString *st) {      // "A" | "B" | "compact"; "" = report only
    return RBX_MAIN(({ if (st.length) { [[NSUserDefaults standardUserDefaults] setObject:st forKey:@"RBMixerStyle"]; usleep(600000); RBMixerView *mv = [[RBMixerCtl shared] mixerView]; [mv reload]; }
        [NSString stringWithFormat:@"style=%@ A=%d", rbx_style(), rbx_A()]; }));
}
static NSString *x_slotInfo(id s, SEL c, NSString *role) {
    return RBX_MAIN(({ RBMixerStrip *st = [[[RBMixerCtl shared] mixerView] stripForRole:role]; NSMutableString *o = [NSMutableString string];
        if (!st) [o appendString:@"no strip"]; else {
            [o appendFormat:@"%@ frame=%@ fx=%@ peak=%@ (%.4f) addMenu=%d pop=%d\n", st.roleName, NSStringFromRect(st.frame), st.fxList, rbx_pkTextA(st.heldPeak), st.heldPeak, st.openAddMenu != nil, st.popover.shown];
            for (NSDictionary *d in [st slotItems]) [o appendFormat:@"slot k=%@ %@\n", d[@"k"], NSStringFromRect([d[@"r"] rectValue])];
            [o appendFormat:@"bar=%@ undo=%@", NSStringFromRect(st.barRect), [seqUndoManager() undoActionName] ?: @"-"]; }
        o; }));
}
static NSString *x_pickAdd(id s, SEL c, NSString *name, NSString *role) {      // pick an effect in the open "+" menu (closes the menu first)
    return RBX_MAIN(({ RBMixerStrip *st = [[[RBMixerCtl shared] mixerView] stripForRole:role]; NSMenu *m = st.openAddMenu; NSString *r = m ? @"not in the menu" : @"no open + menu";
        if (m) { [m cancelTrackingWithoutAnimation];
            for (NSMenuItem *cat in m.itemArray) for (NSMenuItem *it in cat.submenu.itemArray) if ([it.title caseInsensitiveCompare:name] == NSOrderedSame) { [st addFxPicked:it]; r = [NSString stringWithFormat:@"picked %@ (%@)", it.title, cat.title]; goto done2; } }
        done2: r; }));
}
static NSString *x_cancelAdd(id s, SEL c, NSString *role) { return RBX_MAIN(({ RBMixerStrip *st = [[[RBMixerCtl shared] mixerView] stripForRole:role]; [st.openAddMenu cancelTrackingWithoutAnimation]; @"cancelled"; })); }
static NSString *x_optClick(id s, SEL c, NSString *control, NSString *role) {      // option-click (slot = bypass toggle)
    return RBX_MAIN(({ NSView *v = nil; NSPoint wp; NSString *r = @"target not found";
        if (rbx_target(control, role, &v, &wp)) { NSWindow *w = v.window; [w sendEvent:rbx_mouseF(NSEventTypeLeftMouseDown, wp, w, 1, NSEventModifierFlagOption)]; [w sendEvent:rbx_mouseF(NSEventTypeLeftMouseUp, wp, w, 1, NSEventModifierFlagOption)]; r = @"option-clicked"; }
        r; }));
}
static NSString *x_closeFxWindows(id s, SEL c) {      // close the effect editor windows of the busses (titles "Mix - …" / "Master Mix …" / "Subrole Mix - …")
    return RBX_MAIN(({ int n = 0; for (NSWindow *w in [NSApp.windows copy]) if (w.isVisible && ([w.title hasPrefix:@"Mix - "] || [w.title hasPrefix:@"Master Mix"] || [w.title hasPrefix:@"Subrole Mix"])) { [w performClose:nil]; if (w.isVisible) [w close]; n++; } [NSString stringWithFormat:@"closed %d", n]; }));
}
static NSString *x_scrollX(id s, SEL c, double x) {      // scroll the strip area horizontally (test captures)
    return RBX_MAIN(({ RBMixerView *mv = [[RBMixerCtl shared] mixerView]; NSScrollView *sv = nil; for (NSView *v in mv.subviews) if ([v isKindOfClass:[NSScrollView class]] && !v.hidden && [((NSScrollView *)v).documentView isKindOfClass:[RBMixerDoc class]]) sv = (NSScrollView *)v;
        [sv.contentView scrollToPoint:NSMakePoint(x, 0)]; [sv reflectScrolledClipView:sv.contentView]; [NSString stringWithFormat:@"doc %@ visible %@", NSStringFromRect(sv.documentView.frame), NSStringFromRect(sv.documentVisibleRect)]; }));
}
static NSString *x_subColorSource(id s, SEL c, NSString *src) {      // v544: "" = same as roles
    return RBX_MAIN(({ [[NSUserDefaults standardUserDefaults] setObject:src forKey:@"RBMixerSubTagSource"]; [[[RBMixerCtl shared] mixerView] refreshSlow]; [NSString stringWithFormat:@"roles=%@ subroles=%@", rbx_colorSource(), rbx_subColorSource()]; }));
}
static NSString *x_colorSource(id s, SEL c, NSString *src) {      // v543: switch the pane's role colours ("boosted" | "clip" | "checkbox") and report the RGB of each
    return RBX_MAIN(({ [[NSUserDefaults standardUserDefaults] setObject:src forKey:@"RBMixerTagSource"]; [[[RBMixerCtl shared] mixerView] refreshSlow];
        NSMutableString *o = [NSMutableString stringWithFormat:@"source=%@", rbx_colorSource()];
        for (NSDictionary *r in rbx_roles()) { NSColor *k = [rbx_paneColor(r[@"uid"], r[@"name"]) colorUsingColorSpace:[NSColorSpace sRGBColorSpace]]; [o appendFormat:@"\n%@ %d,%d,%d", r[@"name"], (int)round(k.redComponent * 255), (int)round(k.greenComponent * 255), (int)round(k.blueComponent * 255)]; }
        o; }));
}
// v653: read-only. Per audio role: Edit Roles palette slot (FFRole colorIndex) and the sRGB of every shade FCP derives from it
static NSString *x_tagProbe(id s, SEL c) {
    return RBX_MAIN(({ NSMutableString *o = [NSMutableString stringWithFormat:@"source=%@ sub=%@", rbx_colorSource(), rbx_subColorSource()];
        id lib = msg0(activeSequence(), "library"); Class fc = objc_getClass("FFColorForRole");
        for (NSDictionary *r in rbx_roles()) { id sch = nil; long idx = -1;
            @try { sch = ((id(*)(id,SEL,id,id))objc_msgSend)((id)fc, SEL_("colorSchemeForRoleUID:inLibrary:"), r[@"uid"], lib);
                   if ([(id)fc respondsToSelector:SEL_("_roleColorIndexForRoleUID:inLibrary:")]) idx = ((long(*)(id,SEL,id,id))objc_msgSend)((id)fc, SEL_("_roleColorIndexForRoleUID:inLibrary:"), r[@"uid"], lib); } @catch (id e) {}
            [o appendFormat:@"\n%@ idx=%ld", r[@"name"], idx];
            for (NSString *k in @[@"baseColor", @"audioWaveformColor", @"itemBackgroundColor", @"itemBackgroundLighterColor", @"itemBackgroundDarkerColor", @"roleOnOffCheckboxColor", @"backgroundColor"]) { id col = nil; @try { col = msg0(sch, k.UTF8String); } @catch (id e) {}
                NSColor *q = [col isKindOfClass:[NSColor class]] ? [col colorUsingColorSpace:[NSColorSpace sRGBColorSpace]] : nil;
                if (q) [o appendFormat:@" %@=%d,%d,%d", k, (int)round(q.redComponent * 255), (int)round(q.greenComponent * 255), (int)round(q.blueComponent * 255)]; } }
        NSColor *m = [rbx_masterTag() colorUsingColorSpace:[NSColorSpace sRGBColorSpace]]; [o appendFormat:@"\nmasterTag=%d,%d,%d", (int)round(m.redComponent * 255), (int)round(m.greenComponent * 255), (int)round(m.blueComponent * 255)];
        o; }));
}
static NSString *x_probe(id s, SEL c, NSString *what) {
    return RBX_MAIN(({
        NSMutableString *o = [NSMutableString string]; id root = rbm_root();
        if ([what isEqualToString:@"roles"]) {
            for (NSDictionary *r in rbx_roles()) { NSColor *col = rbx_roleColor(r[@"uid"], r[@"name"]); NSColor *s2 = [col colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
                CGFloat rr = 0, gg = 0, bb = 0, aa = 0; [s2 getRed:&rr green:&gg blue:&bb alpha:&aa];
                NSSet *uids = rbx_roleUIDs(root, r[@"uid"]); NSSet *dis = rbx_disabledUIDs(root);
                [o appendFormat:@"%@ uid=%@ ip=%@ rgb=(%.2f %.2f %.2f) roleUIDs=%@ disabledAll=%@ muted=%d items=%lu soloed=%d\n", r[@"name"], r[@"uid"], r[@"ip"], rr, gg, bb, uids, dis, rbx_isMuted(root, uids, dis), (unsigned long)rbx_roleItems(root, r[@"uid"]).count, rbx_isSoloed(root, r[@"uid"], rbx_soloed())]; }
        } else if ([what hasPrefix:@"mute:"] || [what hasPrefix:@"solo:"]) {      // mute:<role>:<0|1>  -- same FCP call a change made elsewhere would use, bypassing the strip
            NSArray *p = [what componentsSeparatedByString:@":"]; NSString *u = rbm_resolve(root, p[1]); BOOL on = [p[2] boolValue];
            if (u) { if ([p[0] isEqual:@"mute"]) [o appendString:rbx_setMuted(u, on) ? @"done" : @"ERR mute not saved"]; else { rbx_setSolo(u, on); [o appendString:@"done"]; } }
        } else if ([what hasPrefix:@"menu:"]) {      // menu:Window/Show in Workspace/Browser[:list]  (item.action sent through NSApp, no bridge menu executor)
            NSArray *p = [[what substringFromIndex:5] componentsSeparatedByString:@"/"]; NSMenu *m = NSApp.mainMenu; NSMenuItem *it = nil; BOOL list = [[p lastObject] hasSuffix:@":list"];
            for (NSString *part0 in p) { NSString *part = [part0 hasSuffix:@":list"] ? [part0 substringToIndex:part0.length - 5] : part0; it = nil;
                for (NSMenuItem *c in m.itemArray) if ([c.title isEqualToString:part]) it = c;
                if (!it) { [o appendFormat:@"no item '%@' in %@\n", part, m.title]; break; } m = it.submenu; }
            if (it && list) { for (NSMenuItem *c in m.itemArray) [o appendFormat:@"'%@' action=%@ state=%ld enabled=%d\n", c.title, NSStringFromSelector(c.action), (long)c.state, c.enabled]; }
            else if (it) { [it.menu update]; BOOL ok = [NSApp sendAction:it.action to:it.target from:it]; [o appendFormat:@"sent %@ -> %d target=%@\n", NSStringFromSelector(it.action), ok, it.target]; }
        } else if ([what hasPrefix:@"resize:"]) {
            NSArray *p = [what componentsSeparatedByString:@":"]; NSWindow *w = nil; for (NSView *sb in rbx_sidebars()) w = sb.window;
            NSRect f = w.frame; f.size.width += [p[1] doubleValue]; f.size.height += [p[2] doubleValue]; [w setFrame:f display:YES]; [o appendFormat:@"window frame %@", NSStringFromRect(w.frame)];
        } else if ([what isEqualToString:@"pop"]) {
            for (RBMixerStrip *st in [[[RBMixerCtl shared] mixerView] strips]) if (st.popover.shown) { NSView *pv = st.popover.contentViewController.view; NSWindow *pw = pv.window;
                [o appendFormat:@"popover view %@ window=%@ frame=%@ appearance=%@\n", NSStringFromRect(pv.frame), pw, pw ? NSStringFromRect(pw.frame) : @"-", pv.effectiveAppearance.name];
                for (NSView *v in pv.subviews) { [o appendFormat:@"  %@ %@\n", NSStringFromClass([v class]), NSStringFromRect(v.frame)]; for (NSView *b in v.subviews) [o appendFormat:@"    %@ %@ %@\n", NSStringFromClass([b class]), NSStringFromRect(b.frame), [b isKindOfClass:[NSTextField class]] ? [(NSTextField *)b stringValue] : @""]; } }
        } else if ([what hasPrefix:@"btnsnap"]) {
            int i = 0; for (NSView *sb in rbx_sidebars()) for (NSView *b in sb.subviews) { if (![b isKindOfClass:[NSButton class]]) continue;
                [o appendFormat:@"%@ -> %@\n", NSStringFromRect(b.frame), rbx_snapView(b, [NSString stringWithFormat:@"/tmp/btn%d.png", i++])]; }
        } else if ([what isEqualToString:@"items"]) {
            for (id it in rbx_items(root)) { NSMutableString *rs = [NSMutableString string]; for (id r in [msg0(it, "roles") copy]) [rs appendFormat:@"%@/%@ ", mainNameOfRole(r), str(msg0(r, "uuid"))];
                [o appendFormat:@"%@ '%@' hasAudio=%d roles=[%@] ari=%@\n", NSStringFromClass([it class]), str(msg0(it, "displayName")), bool0(it, "hasAudio"), rs, msg0(it, "audioRoleIdentifier")]; }
        } else if ([what isEqualToString:@"fx"]) {
            NSArray *l = rbx_fxList(); [o appendFormat:@"%lu audio effects\n", (unsigned long)l.count]; for (NSDictionary *e in l) [o appendFormat:@"%@ | %@ | %@\n", e[@"cat"], e[@"name"], e[@"id"]];
        } else if ([what isEqualToString:@"hier"]) {
            for (NSView *sb in rbx_sidebars()) { NSView *mv = rbx_moduleView(sb); __block void (^dump)(NSView *, int) = nil; __weak __block void (^weakDump)(NSView *, int) = nil;
                dump = ^(NSView *v, int d) { [o appendFormat:@"%*s%@ %@ hid=%d ar=%lu tag=%ld\n", d * 2, "", NSStringFromClass([v class]), NSStringFromRect(v.frame), v.hidden, (unsigned long)v.autoresizingMask, (long)v.tag]; void (^sd)(NSView *, int) = weakDump; if (d < 3 && sd) for (NSView *sv in v.subviews) sd(sv, d + 1); };
                weakDump = dump; dump(mv, 0); dump = nil; }
        } else if ([what isEqualToString:@"btn"]) {      // click our sidebar button
            for (NSView *sb in rbx_sidebars()) { NSButton *b = [[RBMixerCtl shared] ourButtonIn:sb]; if (b) { [b performClick:nil]; [o appendString:@"button clicked"]; } }
        } else if ([what isEqualToString:@"menunil"]) {      // View > Show Role Mixer: call the item's target selector with a NIL sender (never a menu item sender)
            NSMenu *view = [[[NSApp mainMenu] itemWithTitle:@"View"] submenu]; for (NSMenuItem *it in view.itemArray) if (it.tag == 0x52425853) { if (it.target && it.action) ((void(*)(id,SEL,id))objc_msgSend)(it.target, it.action, nil); [o appendFormat:@"menu target called, title now '%@'", it.title]; }
        } else if ([what hasPrefix:@"wsnap:"]) {      // whole main window content view -> png
            NSWindow *w = nil; for (NSView *sb in rbx_sidebars()) w = sb.window; [o appendString:rbx_snapView(w.contentView, [what substringFromIndex:6])];
        } else if ([what hasPrefix:@"act:"]) {      // act:<selector:> sent to the responder chain / app delegate with a NIL sender
            SEL a = NSSelectorFromString([what substringFromIndex:4]); BOOL ok = [NSApp sendAction:a to:nil from:nil]; [o appendFormat:@"sendAction %@ -> %d", NSStringFromSelector(a), ok];
        } else if ([what hasPrefix:@"frames"]) {      // frames of the deck item views
            id deck = rbx_deckModule(); for (id m in msg0(deck, "submodules")) { NSView *v = [m view]; NSView *it = v.superview; while (it && ![NSStringFromClass([it class]) isEqualToString:@"LKContainerItemView"]) it = it.superview;
                [o appendFormat:@"%@ vis=%d view=%@ item=%@ hidden=%d\n", str(msg0(m, "identifier")), ((BOOL(*)(id,SEL))objc_msgSend)(m, SEL_("isVisible")), NSStringFromRect(v.frame), it ? NSStringFromRect(it.frame) : @"-", it.hidden]; }
        } else if ([what hasPrefix:@"kv:"]) {      // kv:<deck|main|win|browser>:<keyPath> -> description to file
            NSArray *p = [[what substringFromIndex:3] componentsSeparatedByString:@":"]; id base = nil; id mod = nil; for (NSView *sb in rbx_sidebars()) mod = rbx_moduleOf(sb);
            for (id m = mod; m; m = msg0(m, "supermodule")) { NSString *i = str(msg0(m, "identifier")); if ([p[0] isEqual:@"browser"] && [i isEqual:@"PEMediaEventOrganizerContainerModule"]) base = m; if ([p[0] isEqual:@"deck"] && [i isEqual:@"PEUpperDeckContainer"]) base = m; if ([p[0] isEqual:@"main"] && [i isEqual:@"PEMainContainerModule"]) base = m; if ([p[0] isEqual:@"win"] && [i isEqual:@"PEMainWindowModule"]) base = m; }
            @try { id v = [p[1] containsString:@"."] ? [base valueForKeyPath:p[1]] : msg0(base, [p[1] UTF8String]); [o appendFormat:@"%@", v]; } @catch (id e) { [o appendFormat:@"exception %@", e]; }
        } else if ([what isEqualToString:@"deck"]) {      // view tree of the main window top row + module chain
            NSWindow *w = nil; for (NSView *sb in rbx_sidebars()) w = sb.window;
            id mod = nil; for (NSView *sb in rbx_sidebars()) mod = rbx_moduleOf(sb);
            for (id m = mod; m; m = msg0(m, "supermodule")) { [o appendFormat:@"module %@ id=%@ view=%@ subs=%lu\n", NSStringFromClass([m class]), msg0(m, "moduleIdentifier") ?: msg0(m, "identifier"), NSStringFromClass([[m view] class]), (unsigned long)[msg0(m, "submodules") count]]; if ([NSStringFromClass([m class]) hasSuffix:@"MainContainerModule"]) break; }
            __block void (^dump)(NSView *, int) = nil; __weak __block void (^weakDump)(NSView *, int) = nil;
            dump = ^(NSView *v, int d) { [o appendFormat:@"%*s%@ %@ hid=%d ar=%lu\n", d, "", NSStringFromClass([v class]), NSStringFromRect(v.frame), v.hidden, (unsigned long)v.autoresizingMask]; void (^sd)(NSView *, int) = weakDump; if (d < 14 && sd) for (NSView *sv in v.subviews) sd(sv, d + 1); };
            weakDump = dump; dump(w.contentView, 0); dump = nil;
        } else if ([what isEqualToString:@"lanemgr"]) {
            id mgr = rbl2_laneMgr(); id lane = mgr ? ((id(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("findLaneByID:"), rbx_roles().count ? rbx_roles()[0][@"uid"] : @"") : nil;
            [o appendFormat:@"mgr=%@ lane=%@ ip=%@ enabledState=%d\n", mgr, lane, msg0(lane, "indexPath"), lane ? (int)((BOOL(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("enabledStateForOrganizedLane:"), lane) : -1];
        }
        [o writeToFile:@"/tmp/rbx-probe.txt" atomically:YES encoding:NSUTF8StringEncoding error:nil];
        o.length > 1500 ? [o substringToIndex:1500] : o; }));
}
// native sidebar button click (for the lifecycle test): which = library, media, content
static NSString *x_nativeClick(id s, SEL c, NSString *which) {
    return RBX_MAIN(({ NSString *r = @"no module";
        for (NSView *sb in rbx_sidebars()) { id m = rbx_moduleOf(sb); id b = msg0(m, [[which stringByAppendingString:@"SidebarButton"] UTF8String]);
            if ([b respondsToSelector:@selector(performClick:)]) { [b performClick:nil]; r = @"clicked"; } }
        r; }));
}
#endif /* ROLEBUS_TEST_ACCESSORS */

// 2026-11-22 (Brian): soloing a MIX clip played silence (a mix clip has no audio of its own; FCP muted every real clip). FCP's Solo (and anything else) ends in
// -[FFAnchoredSequence setSoloedObjects:]; a mix clip in that set brings the clips it stands for: its role / subrole's audio items (incl. storyline clips), Master Mix = every audio item.
// What was added per mix is remembered, so un-soloing the mix takes those clips out again. The mix clip stays in the set (FCP shows it as soloed).
static void (*gSoloOrig)(id, SEL, id); static NSMutableArray *gSoloAdds; static int gSoloN;      // entries @{ mix (strong), add }
static void rbx_hookSolo(id self, SEL c, id objs) {
    @try { if (gEnabled && (!objs || [objs isKindOfClass:[NSSet class]])) { id root = msg0(self, "primaryObject");
        if (!gSoloAdds) gSoloAdds = [NSMutableArray array];
        NSMutableSet *S = objs ? [(NSSet *)objs mutableCopy] : [NSMutableSet set]; BOOL changed = NO;
        for (NSDictionary *e in [gSoloAdds copy]) if (![S containsObject:e[@"mix"]]) { [S minusSet:e[@"add"]]; [gSoloAdds removeObject:e]; changed = YES; }
        for (id m in [S copy]) { if (!isBusClip(m)) continue; NSDictionary *have = nil; for (NSDictionary *e in gSoloAdds) if (e[@"mix"] == m) have = e; if (have) { [S unionSet:have[@"add"]]; continue; }
            NSMutableSet *add = [NSMutableSet set];
            if (isMasterClip(m)) { for (id it in rbx_items(root)) if (!isBusClip(it) && bool0(it, "hasAudio")) [add addObject:it]; }
            else { NSString *key = busKeyOfClip(m); for (id it in (key ? rbx_roleItems(root, key) : @[])) if (!isBusClip(it)) [add addObject:it]; }
            [gSoloAdds addObject:@{ @"mix": m, @"add": add }]; [S unionSet:add]; changed = YES; gSoloN++; rb_log(@"solo: %@ -> %lu clip(s) of its role soloed with it", str(msg0(m, "displayName")), (unsigned long)add.count); }
        if (changed) { gSoloOrig(self, c, S.count ? [NSSet setWithSet:S] : nil); return; } } } @catch (id e) { rb_log(@"solo hook exception %@", e); }
    gSoloOrig(self, c, objs); }
static void rbx_installSolo(void) { Class q = objc_getClass("FFAnchoredSequence"); Method m = q ? class_getInstanceMethod(q, SEL_("setSoloedObjects:")) : NULL; if (!m || gSoloOrig) return;
    gSoloOrig = (void *)method_getImplementation(m); SpliceKit_setImplementation(q, m, (IMP)rbx_hookSolo); rb_log(@"solo: mix clips solo their role's clips"); }
static void rbx_install(Class meta) {
    rbx_installSolo();
    Class mc = (gRBXFlags & 8) ? nil : objc_getClass("FFEventLibraryModule");
    if (mc) {
        Method m = class_getInstanceMethod(mc, SEL_("viewDidLoad")); if (m) { gXVDL = method_getImplementation(m); SpliceKit_setImplementation(mc, m, (IMP)rbx_hookVDL); }
        m = class_getInstanceMethod(mc, SEL_("_syncSidebarButtonsToVisibleState")); if (m) { gXSync = method_getImplementation(m); SpliceKit_setImplementation(mc, m, (IMP)rbx_hookSync); }
        for (int i = 0; i < 6; i++) { m = class_getInstanceMethod(mc, NSSelectorFromString(kRBXActSel[i])); if (m) { gXAct[i] = method_getImplementation(m); SpliceKit_setImplementation(mc, m, gXActHooks[i]); } else rb_log(@"mixer: %@ not found", kRBXActSel[i]); }
    } else rb_log(@"mixer: module hooks skipped/not found");
    { Class k = objc_getClass("PECaplessContainerModule");
      for (int i = 6; i < 9 && k; i++) { SEL sl = NSSelectorFromString(kRBXLDSel[i]); IMP inh = class_getMethodImplementation(class_getSuperclass(k), sl); const char *enc = "@16@0:8";
        IMP prev = class_replaceMethod(k, sl, gXLDHooks[i], enc); gXLD[i] = prev ?: inh; rb_log(@"layout filter on PECaplessContainerModule %@ (own prev=%d)", kRBXLDSel[i], prev != NULL); } }
    for (int i = 0; i < 6; i++) {      // own methods only (an inherited Method would be hooked twice)
        Class k = objc_getClass(i < 3 ? "LKContainerModule" : "LKViewModule"); if (!k) continue; unsigned n = 0; Method *ml = class_copyMethodList(k, &n); SEL sl = NSSelectorFromString(kRBXLDSel[i]);
        for (unsigned j = 0; j < n; j++) if (method_getName(ml[j]) == sl && !gXLD[i]) { gXLD[i] = method_getImplementation(ml[j]); SpliceKit_setImplementation(k, ml[j], gXLDHooks[i]); rb_log(@"layout filter on %s %@", class_getName(k), kRBXLDSel[i]); }
        free(ml);
    }
    Class ac = (gRBXFlags & 64) ? nil : objc_getClass("PEAppController");
    for (int i = 0; i < 4 && ac; i++) { Method m = class_getInstanceMethod(ac, NSSelectorFromString(kRBXWsSel[i])); if (m) { gXWs[i] = method_getImplementation(m); SpliceKit_setImplementation(ac, m, gXWsHooks[i]); } else rb_log(@"mixer: %@ not found", kRBXWsSel[i]); }
#ifdef ROLEBUS_TEST_ACCESSORS
#define M(sel, fn, enc) class_replaceMethod(meta, SEL_(sel), (IMP)fn, enc)
    M("rb_x_setHost:", x_setHost, "@@:@"); M("rb_x_show", x_show, "@@:"); M("rb_x_hide", x_hide, "@@:"); M("rb_x_toggle", x_toggle, "@@:"); M("rb_x_status", x_status, "@@:");
    M("rb_x_snap:", x_snap, "@@:@"); M("rb_x_snapBrowser:", x_snapBrowser, "@@:@"); M("rb_x_viewsAt:", x_viewsAt, "@@:@"); M("rb_x_snapPopover:", x_snapPopover, "@@:@"); M("rb_x_closePopover", x_closePopover, "@@:"); M("rb_x_hover:on:", x_hover, "@@:@c"); M("rb_x_colorSource:", x_colorSource, "@@:@"); M("rb_x_tagProbe", x_tagProbe, "@@:"); M("rb_x_subColorSource:", x_subColorSource, "@@:@");
    M("rb_x_click:role:", x_click, "@@:@@"); M("rb_x_dblclick:role:", x_dblclick, "@@:@@");
    M("rb_x_evenDeck", x_evenDeck, "@@:");
    M("rb_x_drag:toDB:steps:role:", x_drag, "@@:ddi@"); M("rb_x_hold:role:", x_hold, "@@:d@"); M("rb_x_move:steps:fine:role:", x_move, "@@:dii@"); M("rb_x_release:", x_release, "@@:@"); M("rb_x_scroll:precise:role:", x_scroll, "@@:di@"); M("rb_x_stripInfo:", x_stripInfo, "@@:@"); M("rb_x_pickFx:role:", x_pickFx, "@@:@@"); M("rb_x_tab:", x_tab, "@@:i"); M("rb_x_panDrag:steps:role:", x_panDrag, "@@:di@");
    M("rb_x_master:", x_master, "@@:@"); M("rb_x_style:", x_style, "@@:@"); M("rb_x_vertical:", x_vertical, "@@:@"); M("rb_x_mixH:", x_mixH, "@@:d"); M("rb_x_tier", x_tier, "@@:"); M("rb_x_slotInfo:", x_slotInfo, "@@:@"); M("rb_x_pickAdd:role:", x_pickAdd, "@@:@@"); M("rb_x_cancelAdd:", x_cancelAdd, "@@:@"); M("rb_x_optClick:role:", x_optClick, "@@:@@"); M("rb_x_closeFxWindows", x_closeFxWindows, "@@:"); M("rb_x_scrollX:", x_scrollX, "@@:d");
    M("rb_x_probe:", x_probe, "@@:@"); M("rb_x_wheelOff:precise:role:", x_wheelOff, "@@:di@"); M("rb_x_fxAct:index:role:", x_fxAct, "@@:@i@"); M("rb_x_nativeClick:", x_nativeClick, "@@:@");
#undef M
#endif
    rbr_install(meta);
    dispatch_async(dispatch_get_main_queue(), ^{ [[RBMixerCtl shared] start]; });
    rb_log(@"mixer installed (vdl=%d sync=%d)", gXVDL != NULL, gXSync != NULL);
}
