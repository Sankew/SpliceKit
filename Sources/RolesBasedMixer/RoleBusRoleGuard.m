// RoleBusRoleGuard (v266): the library role "Master Mix" (the dedicated main audio role of the Master Mix clip) cannot be deleted or renamed,
// and is recreated + re-applied to the Master Mix clip when it went missing (self-heal). Normal roles stay deletable/renamable.
// A vacant role can be reused by Show. Restricting the role editor
// requires additional evidence of a current, exclusive mixer assignment.
static BOOL rbrg_ownsRole(id r, BOOL master) {
    @try {
        if (!r || [r isKindOfClass:NSString.class] || !isAudioRole(r) ||
            !(master ? [mainNameOfRole(r) isEqual:kMasterMixName] : rbIsMixSubrole(r))) return NO;
        id root = rbm_root(), lib = msg0(activeSequence(), "library");
        NSString *uid = master ? mainUUIDOfRole(r) : uidOfRole(r);
        NSDictionary *used = rb_usage(root);
        if (!uid.length || !used || used[uid] || !mainUUIDOfRole(r).length ||
            ((id(*)(id,SEL,id))objc_msgSend)(lib, SEL_("findRoleWithUID:"), uidOfRole(r)) != r) return NO;
        id clip = rb_liveByKey(scanBusClips(root))[master ? kMasterUID : mainUUIDOfRole(r)];
        id assigned = rbFirstRole(clip);
        return clip && root == rbm_root() && msg0(clip, "sequence") == activeSequence() &&
            [(master ? mainUUIDOfRole(assigned) : uidOfRole(assigned)) isEqual:uid];
    } @catch (id e) { return NO; }
}
static BOOL rbrg_isActualMasterRole(id r) { return rbrg_ownsRole(r, YES); }
static BOOL rbrg_reservedSubrole(id r) { return rbrg_ownsRole(r, NO); }
static BOOL rbrg_isMasterRole(id r) {
    if (!r) return NO;
    @try { if ([r isKindOfClass:[NSString class]]) return NO; if (rbrg_reservedSubrole(r)) return YES;
        return rbrg_isActualMasterRole(r); } @catch (id e) { return NO; }
}
static BOOL rbrg_canRename(id role, id parent) {
    return !gEnabled || (!rbrg_isMasterRole(role) && !rbrg_isMasterRole(parent));
}
static NSSet *rbrg_masterUIDs(id lib) {      // uids of the Master Mix role + its subroles + every "<Role> Mix" subrole
    NSMutableSet *s = [NSMutableSet set];
    @try { for (id r in [msg0(lib, "mainRoles") copy]) { NSString *u = uidOfRole(r); if (!u) continue; BOOL master = rbrg_isMasterRole(r);
            if (master) [s addObject:u];
            id subs = ((id(*)(id,SEL,id))objc_msgSend)(lib, SEL_("orderedSubRoleUIDsForMainRoleUID:"), u);
            for (NSString *x in subs) { if (master) { [s addObject:x]; continue; } id sr = ((id(*)(id,SEL,id))objc_msgSend)(lib, SEL_("findRoleWithUID:"), x); if (rbrg_reservedSubrole(sr)) [s addObject:x]; } } } @catch (id e) {}
    return s;
}
static int gRGBlocked; static void rbrg_installEditorButtons(void); static NSString *rbrg_trySub(id s, SEL c, NSString *pid, NSString *main, NSString *name, int shape);
static IMP gO_roleAction, gO_canDel, gO_rmMain, gO_rmSub, gO_beginEdit, gO_renameRole;
static void rbrg_install(void) {
    Class lib = objc_getClass("FFLibrary"); const char *as = "actionAddNewMainRoles:addNewSubRoles:reassignRoles:renameExistingRoles:changeColorOfExistingRoles:removeExistingRoles:";
    Method m = lib ? class_getInstanceMethod(lib, SEL_(as)) : NULL;
    if (m && !gO_roleAction) { gO_roleAction = method_getImplementation(m);
        SpliceKit_setImplementation(lib, m, imp_implementationWithBlock(^(id me, id add, id addSub, id reassign, id rename, id color, id remove) {
            if (gEnabled && !gOwnEdit) {
                NSSet *mu = rbrg_masterUIDs(me); BOOL hit = NO;
                if (mu.count || YES) {
                    if ([remove isKindOfClass:[NSSet class]] || [remove isKindOfClass:[NSArray class]]) { NSMutableSet *k = [NSMutableSet set]; for (id x in remove) { NSString *u = [x isKindOfClass:[NSString class]] ? x : uidOfRole(x); if ((u && [mu containsObject:u]) || rbrg_isMasterRole(x)) hit = YES; else [k addObject:x]; } if (hit) remove = k.count ? k : nil; }
                    if ([rename isKindOfClass:[NSDictionary class]]) { NSMutableDictionary *k = [NSMutableDictionary dictionary]; BOOL h2 = NO; for (id key in rename) { NSString *u = [key isKindOfClass:[NSString class]] ? key : uidOfRole(key); if ((u && [mu containsObject:u]) || rbrg_isMasterRole(key)) h2 = YES; else k[key] = rename[key]; } if (h2) { hit = YES; rename = k.count ? k : nil; } }
                    if ([reassign isKindOfClass:[NSDictionary class]]) { NSMutableDictionary *k = [NSMutableDictionary dictionary]; BOOL h3 = NO; for (id key in reassign) { NSString *u = [key isKindOfClass:[NSString class]] ? key : uidOfRole(key); if ((u && [mu containsObject:u]) || rbrg_isMasterRole(key)) h3 = YES; else k[key] = reassign[key]; } if (h3) reassign = k.count ? k : nil; }
                }
                if (hit) { gRGBlocked++; NSBeep(); rb_log(@"guard: the Master Mix role cannot be removed or renamed (blocked)"); if (!add && !addSub && !reassign && !rename && !color && !remove) return; }
            }
            ((void(*)(id,SEL,id,id,id,id,id,id))gO_roleAction)(me, SEL_("actionAddNewMainRoles:addNewSubRoles:reassignRoles:renameExistingRoles:changeColorOfExistingRoles:removeExistingRoles:"), add, addSub, reassign, rename, color, remove); })); }
    Class ed = objc_getClass("FFRoleEditorController");
    if (ed) {
        Method a = class_getInstanceMethod(ed, SEL_("_canDeleteRole:")); if (a && !gO_canDel) { gO_canDel = method_getImplementation(a);
            SpliceKit_setImplementation(ed, a, imp_implementationWithBlock(^BOOL(id me, id r) { if (gEnabled && rbrg_isMasterRole(r)) return NO; return ((BOOL(*)(id,SEL,id))gO_canDel)(me, SEL_("_canDeleteRole:"), r); })); }
        Method b = class_getInstanceMethod(ed, SEL_("_removeMainRole:")); if (b && !gO_rmMain) { gO_rmMain = method_getImplementation(b);
            SpliceKit_setImplementation(ed, b, imp_implementationWithBlock(^(id me, id r) { if (gEnabled && rbrg_isMasterRole(r)) { gRGBlocked++; NSBeep(); return; } ((void(*)(id,SEL,id))gO_rmMain)(me, SEL_("_removeMainRole:"), r); })); }
        Method c = class_getInstanceMethod(ed, SEL_("_removeSubRole:fromMainRole:")); if (c && !gO_rmSub) { gO_rmSub = method_getImplementation(c);
            SpliceKit_setImplementation(ed, c, imp_implementationWithBlock(^(id me, id r, id mr) { if (gEnabled && (rbrg_isMasterRole(r) || rbrg_isMasterRole(mr))) { gRGBlocked++; NSBeep(); return; } ((void(*)(id,SEL,id,id))gO_rmSub)(me, SEL_("_removeSubRole:fromMainRole:"), r, mr); })); }
        Method d = class_getInstanceMethod(ed, SEL_("_beginEditingOfNameForRole:")); if (d && !gO_beginEdit) { gO_beginEdit = method_getImplementation(d);
            SpliceKit_setImplementation(ed, d, imp_implementationWithBlock(^(id me, id r) { if (gEnabled && rbrg_isMasterRole(r)) { gRGBlocked++; NSBeep(); return; } ((void(*)(id,SEL,id))gO_beginEdit)(me, SEL_("_beginEditingOfNameForRole:"), r); })); }
        Method e = class_getInstanceMethod(ed, SEL_("_renameRole:parentRole:toName:")); if (e && !gO_renameRole) { gO_renameRole = method_getImplementation(e);
            SpliceKit_setImplementation(ed, e, imp_implementationWithBlock(^(id me, id r, id p, id n) { if (!rbrg_canRename(r, p)) { gRGBlocked++; NSBeep(); return; } ((void(*)(id,SEL,id,id,id))gO_renameRole)(me, SEL_("_renameRole:parentRole:toName:"), r, p, n); })); }
    }
    rbrg_installEditorButtons();
    rb_log(@"guard: Master Mix role guards installed (library action %d, editor %d)", m != NULL, ed != nil);
}
// the library subrole "<Role> Mix" under a main audio role (created once through the library role action, undo registration off)
static void rbsm_afterCreate(id mainRole, id sub);      // RoleBusSubMix.m
static id rbrg_mixSubrole(id lib, id mainRole, BOOL create) {
    if (!lib || !mainRole) return nil; NSString *want = [nameOfRole(mainRole) stringByAppendingString:@" Mix"];
    @try { id subs = ((id(*)(id,SEL,id))objc_msgSend)(lib, SEL_("orderedSubRoleUIDsForMainRoleUID:"), uidOfRole(mainRole));
        if ((subs && ![subs conformsToProtocol:@protocol(NSFastEnumeration)]) || lib != msg0(activeSequence(), "library")) return nil;
        id match = nil;
        for (NSString *x in subs) {
            id sr = ((id(*)(id,SEL,id))objc_msgSend)(lib, SEL_("findRoleWithUID:"), x);
            if (!sr || ![x isEqual:uidOfRole(sr)]) return nil;
            if (![nameOfRole(sr) isEqual:want]) continue;
            NSDictionary *used = rb_usage(rbm_root());
            if (match || !rbIsMixSubrole(sr) || !used || used[x] || lib != msg0(activeSequence(), "library")) return nil;
            match = sr;
        }
        if (match) return match;
        if (!create) return nil;
        __block id made = nil;
        rb_quiet(^{ int ty = [[mainRole valueForKey:@"_roleType"] intValue]; id sub = ((id(*)(id,SEL))objc_msgSend)(objc_getClass("FFRole"), SEL_("alloc"));
            sub = ((id(*)(id,SEL,id,int,int,id,long,BOOL,id,id))objc_msgSend)(sub, SEL_("initWithName:type:kind:uuid:colorIndex:isSubRole:languageIdentifier:attributesByName:"), want, ty, 0, [[NSUUID UUID] UUIDString], 0L, YES, nil, nil);
            [sub setValue:mainRole forKey:@"_parentRole"];
            ((void(*)(id,SEL,id,id,id,id,id,id))objc_msgSend)(lib, SEL_("actionAddNewMainRoles:addNewSubRoles:reassignRoles:renameExistingRoles:changeColorOfExistingRoles:removeExistingRoles:"), nil, [NSSet setWithObject:sub], nil, nil, nil, nil);
            made = ((id(*)(id,SEL,id))objc_msgSend)(lib, SEL_("findRoleWithUID:"), uidOfRole(sub)); });
        if (made) { rb_log(@"role guard: created subrole '%@' under %@", want, nameOfRole(mainRole)); rbsm_afterCreate(mainRole, made); }
        return made;
    } @catch (id e) { rb_log(@"mixSubrole exception %@", e); return nil; }
}
// A recognized bus may be playing while a marker, duplicate or pending
// host save protects it. Revalidate just before a migration writes.
static BOOL rbrg_canUpdate(id root, id clip) {
    id target = nil;
    return clip && rbm_controlTarget(root, busKeyOfClip(clip), &target) && target == clip;
}
// self-heal: recreate the role if missing, give it back to the Master Mix clip(s) of the project
static NSString *rbrg_healMaster(void) {
    id seq = activeSequence(), root = msg0(seq, "primaryObject"); if (!root || !gEnabled) return @"nothing to do";
    NSArray *mix = findBusClips(root); id mc = nil; for (NSDictionary *d in mix) if (isMasterClip(d[@"clip"])) mc = d[@"clip"];
    if (!mc || !rb_busRoleMatchesTitle(mc)) return @"no verified Master Mix clip";
    id lib = msg0(seq, "library"); BOOL had = NO; for (id r in [msg0(lib, "mainRoles") copy]) if (rbrg_isActualMasterRole(r)) had = YES;
    BOOL wrong = YES; for (id r in [msg0(mc, "roles") copy]) if (rbrg_isActualMasterRole(r)) wrong = NO;
    if (had && !wrong) return @"ok";
    if (!rbrg_canUpdate(root, mc)) return @"Master Mix is protected";
    BOOL was = gOwnEdit; gOwnEdit = YES; id um = nil; @try { um = msg0(msg0(seq, "undoHandler"), "undoManager"); } @catch (id e) {}
    BOOL dis = [um isKindOfClass:[NSUndoManager class]]; if (dis) [(NSUndoManager *)um disableUndoRegistration];
    NSString *res = @"?";
    @try { id role = rb_masterRole(seq);       // recreates the main role (purple) when missing
        if (!role || seq != activeSequence() || !rbrg_canUpdate(root, mc)) res = @"could not verify the Master Mix role";
        else { NSError *err = nil; BOOL ok = ((BOOL(*)(id,SEL,id,id,NSError **))objc_msgSend)(seq, SEL_("actionAddRole:toItems:error:"), role, @[mc], &err);
            res = [NSString stringWithFormat:@"role %@ created=%d reassigned=%d err=%@", nameOfRole(role), !had, ok, err]; } } @catch (id e) { res = [NSString stringWithFormat:@"exception %@", e]; }
    if (dis) [(NSUndoManager *)um enableUndoRegistration]; gOwnEdit = was;
    rb_log(@"heal: %@", res); return res;
}
static NSString *gHealKey;
static void rbrg_healIfNeeded(void) {      // called from the 1 s poll: once per project (and again after a Show)
    @try { id root = rbm_root(); if (!root || !gEnabled) return; NSString *k = seqKeyOf(root); if (!k || [k isEqual:gHealKey]) return; gHealKey = k; if (findBusClips(root).count) (void)rbrg_heal(); } @catch (id e) {}
}
// Role Mix clips belong on their own "<Role> Mix" subrole: create it if missing and migrate clips that still sit on "<Role>-1" (undo registration off)
static NSString *rbrg_healRoleMixes(void) {
    id seq = activeSequence(), root = msg0(seq, "primaryObject"); if (!root || !gEnabled) return @"";
    id lib = msg0(seq, "library"); NSMutableArray *todo = [NSMutableArray array];
    for (NSDictionary *d in findBusClips(root)) { id c = d[@"clip"]; if (!rb_busRoleMatchesTitle(c) || isMasterClip(c) || isSubMixClip(c)) continue; NSString *u = mainUUIDOfClip(c); if (!u) continue;
        id mr = nil; for (id r in [msg0(lib, "mainRoles") copy]) if ([uidOfRole(r) isEqual:u]) mr = r; if (!mr) continue;
        id ms = rbrg_mixSubrole(lib, mr, NO); BOOL onIt = NO; if (ms) for (id r in [msg0(c, "roles") copy]) if ([uidOfRole(r) isEqual:uidOfRole(ms)]) onIt = YES;
        if (!onIt && rbrg_canUpdate(root, c)) [todo addObject:@{ @"clip": c, @"main": mr }]; }
    if (!todo.count) return @"";
    __block NSString *res = @"";
    rb_quiet(^{ for (NSDictionary *t in todo) {
        if (seq != activeSequence() || !rbrg_canUpdate(root, t[@"clip"])) continue;
        id ms = rbrg_mixSubrole(lib, t[@"main"], YES);
        if (!rbIsMixSubrole(ms) || ![mainUUIDOfRole(ms) isEqual:uidOfRole(t[@"main"])] ||
            seq != activeSequence() || !rbrg_canUpdate(root, t[@"clip"])) continue;
        NSError *err = nil;
        BOOL ok = ((BOOL(*)(id,SEL,id,id,NSError **))objc_msgSend)(seq, SEL_("actionAddRole:toItems:error:"), ms, @[t[@"clip"]], &err); res = [res stringByAppendingFormat:@"%@->%@ ok=%d; ", msg0(t[@"clip"], "displayName"), nameOfRole(ms), ok]; } });
    rb_log(@"heal: role mixes migrated: %@", res); return res;
}
// rename mix clips from older names (undo registration off): role mix = "Mix", subrole mix = "Subrole Mix", master = "Master Mix"
static NSString *rbrg_healNames(void) {
    id seq = activeSequence(), root = msg0(seq, "primaryObject"); if (!root || !gEnabled) return @"";
    NSMutableArray *todo = [NSMutableArray array];
    for (NSDictionary *d in findBusClips(root)) { id c = d[@"clip"]; if (!rb_busRoleMatchesTitle(c)) continue; NSString *cur = str(msg0(c, "displayName")), *exp = nil; id r = rbFirstRole(c);
        if (isMasterClip(c)) exp = kMasterMixClipName; else if (!r) continue; else if (isSubMixClip(c)) exp = kSubMixName;
        else if (rbIsMixSubrole(r)) exp = kRoleMixName; // preserve the verified legacy title until role migration succeeds
        if (exp && ![exp isEqual:cur]) [todo addObject:@[c, exp]]; }
    if (!todo.count) return @"";
    rb_quiet(^{ for (NSArray *t in todo) {
        if (seq != activeSequence() || !rbrg_canUpdate(root, t[0])) continue;
        if ([t[1] isEqual:kRoleMixName] && !rbIsMixSubrole(rbFirstRole(t[0]))) continue;
        ((void(*)(id,SEL,id))objc_msgSend)(t[0], SEL_("setDisplayName:"), t[1]);
    } });
    rb_log(@"heal: renamed %lu mix clip(s)", (unsigned long)todo.count); return [NSString stringWithFormat:@"renamed %lu", (unsigned long)todo.count];
}
static NSString *rbrg_heal(void) { NSString *a = rbrg_healMaster(); NSString *b = rbrg_healRoleMixes(); NSString *n = rbrg_healNames(); NSString *o = a; if (b.length) o = [o stringByAppendingFormat:@" | %@", b]; if (n.length) o = [o stringByAppendingFormat:@" | %@", n]; return o; }
static NSString *rbrg_healProbe(id s, SEL c, NSString *pid) { return RBM_ON_MAIN(({ NSString *r; if (![str(msg0(activeSequence(), "mediaIdentifier")) isEqual:pid]) r = @"REFUSED: wrong project"; else r = rbrg_heal(); r; })); }
static NSString *rbrg_probe(id s, SEL c) {   // roles of the Master Mix clip + whether the library role exists + blocked counter
    return RBM_ON_MAIN(({ id seq = activeSequence(), root = rbm_root(); NSMutableString *o = [NSMutableString stringWithFormat:@"blocked=%d ", gRGBlocked]; id lib = msg0(seq, "library"); BOOL had = NO; for (id r in [msg0(lib, "mainRoles") copy]) if (rbrg_isMasterRole(r)) had = YES;
        [o appendFormat:@"libraryRole=%d ", had]; for (NSDictionary *d in findBusClips(root)) if (isMasterClip(d[@"clip"])) [o appendFormat:@"clipRoles=%@", [[msg0(d[@"clip"], "roles") allObjects] valueForKey:@"displayName"]]; o; })); }
// test: attempt a library role action by role name (remove / rename) - goes through the guarded action
static NSString *rbrg_try(id s, SEL c, NSString *pid, NSString *what, NSString *name, NSString *to) { return RBM_ON_MAIN(({ NSString *r; id seq = activeSequence();
    if (![str(msg0(seq, "mediaIdentifier")) isEqual:pid]) r = @"REFUSED: wrong project"; else { id lib = msg0(seq, "library"), role = nil; for (id x in [msg0(lib, "mainRoles") copy]) if ([nameOfRole(x) isEqual:name]) role = x;
        if (!role) r = @"role not found"; else @try { id rem = [what isEqual:@"remove"] ? [NSSet setWithObject:uidOfRole(role)] : nil; id ren = [what isEqual:@"rename"] ? @{ uidOfRole(role): to } : nil;
            ((void(*)(id,SEL,id,id,id,id,id,id))objc_msgSend)(lib, SEL_("actionAddNewMainRoles:addNewSubRoles:reassignRoles:renameExistingRoles:changeColorOfExistingRoles:removeExistingRoles:"), nil, nil, nil, ren, nil, rem);
            BOOL still = NO; for (id x in [msg0(lib, "mainRoles") copy]) if ([uidOfRole(x) isEqual:uidOfRole(role)]) still = YES; r = [NSString stringWithFormat:@"%@ %@: role exists now=%d name=%@", what, name, still, nameOfRole(role)]; } @catch (id e) { r = [NSString stringWithFormat:@"exception %@", e]; } }
    r; })); }
static NSString *rbrg_ui(id s, SEL c) { return RBM_ON_MAIN(({ id lib = msg0(activeSequence(), "library"), mr = nil, dr = nil; for (id x in [msg0(lib, "mainRoles") copy]) { if (rbrg_isMasterRole(x)) mr = x; if ([nameOfRole(x) isEqual:@"Dialogue"]) dr = x; }
    id ed = [objc_getClass("FFRoleEditorController") alloc];      // bare object, no init: only the guarded early-outs are exercised
    NSString *o = [NSString stringWithFormat:@"canDelete(master)=%d", ((BOOL(*)(id,SEL,id))objc_msgSend)(ed, SEL_("_canDeleteRole:"), mr)];
    ((void(*)(id,SEL,id))objc_msgSend)(ed, SEL_("_removeMainRole:"), mr); ((void(*)(id,SEL,id))objc_msgSend)(ed, SEL_("_beginEditingOfNameForRole:"), mr);
    ((void(*)(id,SEL,id,id,id))objc_msgSend)(ed, SEL_("_renameRole:parentRole:toName:"), mr, nil, @"Foo"); [o stringByAppendingFormat:@" removeMain/beginEdit/rename called (blocked=%d)", gRGBlocked]; })); }

// ---- Roles editor: no hover delete (x/minus) button on the Master Mix row or its subroles (v269) ----
static int gRGHidden;
static char kRBRGOrigHidden, kRBRGOrigEnabled;
static void rbrg_applyButtonGuard(NSView *cell, id item) {
    id b = msg0(cell, "removeButton");
    if (![b isKindOfClass:[NSView class]]) return;
    NSView *bv = (NSView *)b;
    BOOL hide = gEnabled && rbrg_isMasterRole(item);
    if (hide) {
        if (!objc_getAssociatedObject(bv, &kRBRGOrigHidden)) {
            objc_setAssociatedObject(bv, &kRBRGOrigHidden, @(bv.hidden), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            if ([b respondsToSelector:@selector(isEnabled)])
                objc_setAssociatedObject(bv, &kRBRGOrigEnabled, @([(NSControl *)b isEnabled]), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (!bv.hidden) gRGHidden++;
        bv.hidden = YES;
        if ([b respondsToSelector:@selector(setEnabled:)]) [(NSControl *)b setEnabled:NO];
    } else {
        NSNumber *oh = objc_getAssociatedObject(bv, &kRBRGOrigHidden);
        if (oh) {
            bv.hidden = oh.boolValue;
            objc_setAssociatedObject(bv, &kRBRGOrigHidden, nil, OBJC_ASSOCIATION_ASSIGN);
        }
        NSNumber *oe = objc_getAssociatedObject(bv, &kRBRGOrigEnabled);
        if (oe) {
            if ([b respondsToSelector:@selector(setEnabled:)]) [(NSControl *)b setEnabled:oe.boolValue];
            objc_setAssociatedObject(bv, &kRBRGOrigEnabled, nil, OBJC_ASSOCIATION_ASSIGN);
        }
    }
}
static void rbrg_hideButtonsIn(NSOutlineView *ov) {
    if (![ov isKindOfClass:[NSOutlineView class]]) return;
    @try {
        for (NSInteger r = 0; r < ov.numberOfRows; r++) {
            id item = [ov itemAtRow:r];
            NSView *cell = [ov viewAtColumn:0 row:r makeIfNecessary:NO];
            if (cell) rbrg_applyButtonGuard(cell, item);
        }
    } @catch (id e) {}
}
static IMP gO_viewFor, gO_mouseOver, gO_hoverChanged, gO_didAddRow;
static void rbrg_installEditorButtons(void) {
    Class ed = objc_getClass("FFRoleEditorController"); if (!ed) return;
    Method m1 = class_getInstanceMethod(ed, SEL_("outlineView:viewForTableColumn:item:")); if (m1 && !gO_viewFor) { gO_viewFor = method_getImplementation(m1);
        SpliceKit_setImplementation(ed, m1, imp_implementationWithBlock(^id(id me, id ov, id col, id item) { id v = ((id(*)(id,SEL,id,id,id))gO_viewFor)(me, SEL_("outlineView:viewForTableColumn:item:"), ov, col, item);
            if ([v isKindOfClass:[NSView class]]) rbrg_applyButtonGuard((NSView *)v, item);
            return v; })); }
    Method m2 = class_getInstanceMethod(ed, SEL_("mouseOverRole:forOutlineView:")); if (m2 && !gO_mouseOver) { gO_mouseOver = method_getImplementation(m2);
        SpliceKit_setImplementation(ed, m2, imp_implementationWithBlock(^(id me, id role, id ov) { ((void(*)(id,SEL,id,id))gO_mouseOver)(me, SEL_("mouseOverRole:forOutlineView:"), role, ov); rbrg_hideButtonsIn(ov); })); }
    Method m3 = class_getInstanceMethod(ed, SEL_("_hoverRoleHasChangedForOutlineView:")); if (m3 && !gO_hoverChanged) { gO_hoverChanged = method_getImplementation(m3);
        SpliceKit_setImplementation(ed, m3, imp_implementationWithBlock(^(id me, id ov) { ((void(*)(id,SEL,id))gO_hoverChanged)(me, SEL_("_hoverRoleHasChangedForOutlineView:"), ov); rbrg_hideButtonsIn(ov); })); }
    Method m4 = class_getInstanceMethod(ed, SEL_("outlineView:didAddRowView:forRow:")); if (m4 && !gO_didAddRow) { gO_didAddRow = method_getImplementation(m4);
        SpliceKit_setImplementation(ed, m4, imp_implementationWithBlock(^(id me, id ov, id rv, long row) { ((void(*)(id,SEL,id,id,long))gO_didAddRow)(me, SEL_("outlineView:didAddRowView:forRow:"), ov, rv, row); rbrg_hideButtonsIn(ov); })); }
    rb_log(@"guard: role editor hover-button guards installed %d%d%d%d", m1 != 0, m2 != 0, m3 != 0, m4 != 0);
}
static NSString *rbrg_editorProbe(id s, SEL c) {   // after opening Edit Roles: report the remove-button state of every master row (and others)
    return RBM_ON_MAIN(({ NSMutableString *o = [NSMutableString stringWithFormat:@"hidden-count=%d\n", gRGHidden];
        for (NSWindow *w in [NSApp windows]) { NSMutableArray *st = [NSMutableArray arrayWithObject:w.contentView]; while (st.count) { NSView *v = st.lastObject; [st removeLastObject]; [st addObjectsFromArray:v.subviews];
            if ([v isKindOfClass:[NSOutlineView class]] && [NSStringFromClass([v class]) containsString:@"RoleEditor"]) { NSOutlineView *ov = (NSOutlineView *)v;
                for (NSInteger r = 0; r < ov.numberOfRows; r++) { id item = [ov itemAtRow:r]; NSView *cell = [ov viewAtColumn:0 row:r makeIfNecessary:NO]; id b = msg0(cell, "removeButton");
                    [o appendFormat:@"row %ld %@ master=%d cell=%@ removeHidden=%d enabled=%d\n", (long)r, nameOfRole(item), rbrg_isMasterRole(item), NSStringFromClass([cell class]), [b isKindOfClass:[NSView class]] ? [(NSView *)b isHidden] : -1, [b respondsToSelector:@selector(isEnabled)] ? [(NSControl *)b isEnabled] : -1]; } } } }
        o; })); }
static NSString *rbrg_hover(id s, SEL c, NSString *name, BOOL cancel) { return RBM_ON_MAIN(({ NSMutableString *o = [NSMutableString string];
    for (NSWindow *w in [NSApp windows]) { NSMutableArray *st = [NSMutableArray arrayWithObject:w.contentView]; while (st.count) { NSView *v = st.lastObject; [st removeLastObject]; [st addObjectsFromArray:v.subviews];
        if ([v isKindOfClass:[NSOutlineView class]] && [NSStringFromClass([v class]) containsString:@"RoleEditor"]) { NSOutlineView *ov = (NSOutlineView *)v; id ctl = ov.delegate;
            if (cancel) { ((void(*)(id,SEL,id))objc_msgSend)(ctl, SEL_("cancelEditorWindow:"), nil); [o appendString:@"cancelled"]; continue; }
            for (NSInteger r = 0; r < ov.numberOfRows; r++) { id item = [ov itemAtRow:r]; if (![nameOfRole(item) isEqual:name]) continue;
                ((void(*)(id,SEL,id,id))objc_msgSend)(ctl, SEL_("mouseOverRole:forOutlineView:"), item, ov);
                NSView *cell = [ov viewAtColumn:0 row:r makeIfNecessary:NO]; id b = msg0(cell, "removeButton"); [o appendFormat:@"hover %@ -> removeHidden=%d enabled=%d\n", name, [(NSView *)b isHidden], [(NSControl *)b isEnabled]]; } } } }
    o; })); }
static void rbrg_register(Class meta) {
#ifdef ROLEBUS_TEST_ACCESSORS
    class_replaceMethod(meta, SEL_("rb_h_hover:cancel:"), (IMP)rbrg_hover, "@@:@B");
    class_replaceMethod(meta, SEL_("rb_h_editor"), (IMP)rbrg_editorProbe, "@@:"); class_replaceMethod(meta, SEL_("rb_h_trySub:main:name:shape:"), (IMP)rbrg_trySub, "@@:@@@i");
    class_replaceMethod(meta, SEL_("rb_h_ui"), (IMP)rbrg_ui, "@@:");
    class_replaceMethod(meta, SEL_("rb_h_heal:"), (IMP)rbrg_healProbe, "@@:@"); class_replaceMethod(meta, SEL_("rb_h_probe"), (IMP)rbrg_probe, "@@:");
    class_replaceMethod(meta, SEL_("rb_h_try:what:name:to:"), (IMP)rbrg_try, "@@:@@@@");
#else
    (void)meta;
#endif
}
// v274 probe: try to create a library subrole under main role `main` with argument shape 0 (NSSet of roles) / 1 (dict mainUID -> set) / 2 (dict mainRole -> set) / 3 (dict mainUID -> array)
static NSString *rbrg_trySub(id s, SEL c, NSString *pid, NSString *main, NSString *name, int shape) { return RBM_ON_MAIN(({ NSString *r; id seq = activeSequence();
    if (![str(msg0(seq, "mediaIdentifier")) isEqual:pid]) r = @"REFUSED: wrong project"; else @try { id lib = msg0(seq, "library"), mr = nil; for (id x in [msg0(lib, "mainRoles") copy]) if ([nameOfRole(x) isEqual:main]) mr = x;
        if (!mr) r = @"main role not found"; else { NSArray *before = ((id(*)(id,SEL,id))objc_msgSend)(lib, SEL_("orderedSubRoleUIDsForMainRoleUID:"), uidOfRole(mr)); int ty = [[mr valueForKey:@"_roleType"] intValue];
            id sub = ((id(*)(id,SEL))objc_msgSend)(objc_getClass("FFRole"), SEL_("alloc"));
            sub = ((id(*)(id,SEL,id,int,int,id,long,BOOL,id,id))objc_msgSend)(sub, SEL_("initWithName:type:kind:uuid:colorIndex:isSubRole:languageIdentifier:attributesByName:"), name, ty, 0, [[NSUUID UUID] UUIDString], 0L, YES, nil, nil);
            [sub setValue:mr forKey:@"_parentRole"];
            id arg = shape == 0 ? (id)[NSSet setWithObject:sub] : shape == 1 ? (id)@{ uidOfRole(mr): [NSSet setWithObject:sub] } : shape == 2 ? (id)@{ mr: [NSSet setWithObject:sub] } : (id)@{ uidOfRole(mr): @[sub] };
            ((void(*)(id,SEL,id,id,id,id,id,id))objc_msgSend)(lib, SEL_("actionAddNewMainRoles:addNewSubRoles:reassignRoles:renameExistingRoles:changeColorOfExistingRoles:removeExistingRoles:"), nil, arg, nil, nil, nil, nil);
            NSArray *after = ((id(*)(id,SEL,id))objc_msgSend)(lib, SEL_("orderedSubRoleUIDsForMainRoleUID:"), uidOfRole(mr));
            r = [NSString stringWithFormat:@"shape %d: subroles %lu -> %lu; sub uid %@ found=%@", shape, (unsigned long)before.count, (unsigned long)after.count, uidOfRole(sub), ((id(*)(id,SEL,id))objc_msgSend)(lib, SEL_("findRoleWithUID:"), uidOfRole(sub))]; } } @catch (id e) { r = [NSString stringWithFormat:@"exception %@", e]; }
    r; })); }
