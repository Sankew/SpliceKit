// RoleBusRoleMix: "Role Component view" helpers (v188+). #included in RoleBus.m after RoleBusStart.m.
// Master Mix clip needs its own dedicated main audio role ("Master Mix") so its silent audio never counts as a mixable role.
static id rb_masterRole(id seq) {
    id lib = msg0(seq, "library"); if (!lib) return nil;
    @try {
        id found = nil;
        for (id r in [msg0(lib, "mainRoles") copy]) if ([nameOfRole(r) isEqual:kMasterMixName] && isAudioRole(r)) {
            NSDictionary *used = rb_usage(msg0(seq, "primaryObject"));
            if (found || !used || !uidOfRole(r).length || used[uidOfRole(r)] || seq != activeSequence()) return nil;
            found = r;
        }
        if (!found) {
            // create it like the role editor does (copy type from an existing audio main role)
            id music = nil; for (id r in [msg0(lib, "mainRoles") copy]) if ([[r description] rangeOfString:@">: A: "].location != NSNotFound) { music = r; break; }
            if (!music) return nil;
            int ty = [[music valueForKey:@"_roleType"] intValue];
            id r = ((id(*)(id,SEL))objc_msgSend)(objc_getClass("FFRole"), SEL_("alloc"));
            r = ((id(*)(id,SEL,id,int,int,id,long,BOOL,id,id))objc_msgSend)(r, SEL_("initWithName:type:kind:uuid:colorIndex:isSubRole:languageIdentifier:attributesByName:"), kMasterMixName, ty, 0, [[NSUUID UUID] UUIDString], 9L, NO, nil, nil);
            ((void(*)(id,SEL,id,id,id,id,id,id))objc_msgSend)(lib, SEL_("actionAddNewMainRoles:addNewSubRoles:reassignRoles:renameExistingRoles:changeColorOfExistingRoles:removeExistingRoles:"), [NSSet setWithObject:r], nil, nil, nil, nil, nil);
            for (id x in [msg0(lib, "mainRoles") copy]) if ([uidOfRole(x) isEqual:uidOfRole(r)] &&
                [nameOfRole(x) isEqual:kMasterMixName] && isAudioRole(x)) { found = x; break; }
            rb_log(@"rolemix: created main role '%@' uid=%@ found=%d", kMasterMixName, uidOfRole(r), found != nil);
        }
        if (!found) return nil;
        // prefer its first subrole (actionAddRole wants a concrete role)
        id subs = nil; @try { subs = ((id(*)(id,SEL,id))objc_msgSend)(lib, SEL_("orderedSubRoleUIDsForMainRoleUID:"), uidOfRole(found)); } @catch (id e) {}
        for (NSString *u in subs) { id sr = ((id(*)(id,SEL,id))objc_msgSend)(lib, SEL_("findRoleWithUID:"), u); if (sr) { rb_log(@"rolemix: master role sub %@", nameOfRole(sr)); return sr; } }
        return found;
    } @catch (id e) { rb_log(@"rolemix: masterRole exception %@", e); return nil; }
}
static NSString *rbrm_probe(id s, SEL c) {
    return RBM_ON_MAIN(({ id seq = activeSequence(); id r = rb_masterRole(seq); [NSString stringWithFormat:@"master role %@ | %@", nameOfRole(r), r]; }));
}
static void rbrm_setLane(id s, SEL c, int m) { gMixLaneMode = m; rb_log(@"lane mode %d", m); }
static NSString *rbrm_lanes(id s, SEL c) {
    return RBM_ON_MAIN(({ id root = rbm_root(); NSMutableString *o = [NSMutableString string];
        for (id a in [msg0(root, "containedItems") copy]) for (id b in [msg0(a, "anchoredItems") copy]) [o appendFormat:@"%@ lane=%ld actual=%ld idx=%ld\n", msg0(b, "displayName"), ((long(*)(id,SEL))objc_msgSend)(b, SEL_("anchoredLane")), ((long(*)(id,SEL))objc_msgSend)(b, SEL_("actualAnchoredLane")), ((long(*)(id,SEL))objc_msgSend)(b, SEL_("audioLaneIndex"))];
        for (id b in [msg0(root, "anchoredItems") copy]) [o appendFormat:@"(root) %@ lane=%ld\n", msg0(b, "displayName"), ((long(*)(id,SEL))objc_msgSend)(b, SEL_("anchoredLane"))];
        o; }));
}
static NSString *rbrm_scrollY(id s, SEL c, double yy) {
    __block double y = yy;
    return RBM_ON_MAIN(({ NSView *tv = rbl2_tv(); NSScrollView *sv = tv.enclosingScrollView; NSString *r = @"no scrollview";
        if (sv) { NSClipView *cv = sv.contentView; { double mx = MAX(0, tv.bounds.size.height - cv.bounds.size.height); if (!(y == y) || y < 0) y = 0; if (y > 1e5 || y > mx) y = mx; } [cv scrollToPoint:NSMakePoint(cv.bounds.origin.x, y)]; [sv reflectScrolledClipView:cv]; r = [NSString stringWithFormat:@"visible=%@ doc=%@", NSStringFromRect(tv.visibleRect), NSStringFromRect(tv.bounds)]; }
        r; }));
}
// v472: safe vertical scroll of FCP's own timeline NSScrollView: target clamped to [0, documentView height - visible height], NaN/Inf -> no-op; NaN -> info only
static NSString *rbrm_vscroll(id s, SEL c, double yy) {
    return RBM_ON_MAIN(({ NSView *tv = rbl2_tv(); NSScrollView *sv = tv.enclosingScrollView; NSString *r = @"no scrollview";
        if (sv && sv.documentView) { NSClipView *cv = sv.contentView; double dh = sv.documentView.frame.size.height, vh = cv.bounds.size.height, cur = cv.bounds.origin.y, mx = dh - vh;
            if (!isfinite(dh) || !isfinite(vh) || !isfinite(cur)) r = @"non-finite geometry, not scrolled";
            else { if (mx < 0) mx = 0; double y = yy; BOOL did = NO;
                if (isfinite(y)) { if (y < 0) y = 0; if (y > mx) y = mx; [cv scrollToPoint:NSMakePoint(cv.bounds.origin.x, y)]; [sv reflectScrolledClipView:cv]; did = YES; }
                r = [NSString stringWithFormat:@"doc h=%.1f visible h=%.1f max=%.1f before=%.1f after=%.1f scrolled=%d", dh, vh, mx, cur, cv.bounds.origin.y, did]; } }
        r; }));
}
static NSString *rbrm_select(id s, SEL c, NSString *name) {
    return RBM_ON_MAIN(({ id root = rbm_root(); NSMutableArray *sel = [NSMutableArray array];
        for (NSDictionary *d in findBusClips(root)) if ([name isEqual:@"*"] || [str(msg0(d[@"clip"], "displayName")) isEqual:name]) [sel addObject:d[@"clip"]];
        ((void(*)(id,SEL,id))objc_msgSend)(activeTimeline(), SEL_("setSelectedItems:"), sel);
        [NSString stringWithFormat:@"selected %lu", (unsigned long)sel.count]; }));
}
static void rbrm_register(Class meta) {
#ifdef ROLEBUS_TEST_ACCESSORS
    class_replaceMethod(meta, SEL_("rb_c_select:"), (IMP)rbrm_select, "@@:@");
    class_replaceMethod(meta, SEL_("rb_c_scrollY:"), (IMP)rbrm_scrollY, "@@:d");
    class_replaceMethod(meta, SEL_("rb_v_scroll:"), (IMP)rbrm_vscroll, "@@:d");
    class_replaceMethod(meta, SEL_("rb_c_lanes"), (IMP)rbrm_lanes, "@@:");
    class_replaceMethod(meta, SEL_("rb_c_setLaneMode:"), (IMP)rbrm_setLane, "v@:i");
    class_replaceMethod(meta, SEL_("rb_c_probeRole"), (IMP)rbrm_probe, "@@:");
#else
    (void)meta;
#endif
}
