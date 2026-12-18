// RoleBusStart: bus keyframes follow the project's START TIMECODE. #included in RoleBus.m after RoleBusPerf.m.
// Runtime keys stay in absolute timeline time (what the engine evaluates). The store file records the project start
// (`startTC`, `version` 2); when the start differs from the recorded one, every keyframe of every saved bus stack is shifted by the delta.
static NSString *rbs_probe(id s, SEL c) {
    return RBM_ON_MAIN(({ id seq = activeSequence(), root = msg0(seq, "primaryObject"); NSMutableString *o = [NSMutableString string];
        const char *sels[] = {"globalStart","editStartRange","timecodeFrameDuration", NULL};
        for (int i = 0; sels[i]; i++) { SEL sl = sel_registerName(sels[i]); if ([seq respondsToSelector:sl]) { if (i==1) { typedef struct { CMTimeRange r; } W; CMTimeRange r = ((CMTimeRange(*)(id,SEL))objc_msgSend)(seq, sl); [o appendFormat:@"seq %s start=%.4f dur=%.4f\n", sels[i], CMTimeGetSeconds(r.start), CMTimeGetSeconds(r.duration)]; } else { CMTime t = ((CMTime(*)(id,SEL))objc_msgSend)(seq, sl); [o appendFormat:@"seq %s = %.4f\n", sels[i], CMTimeGetSeconds(t)]; } } }
        const char *rs[] = {"globalStartTime","startTime","clippedRange","timelineStart","containerStart", NULL};
        for (int i = 0; rs[i]; i++) { SEL sl = sel_registerName(rs[i]); if ([root respondsToSelector:sl]) { @try { NSMethodSignature *ms = [root methodSignatureForSelector:sl]; [o appendFormat:@"root %s enc=%s\n", rs[i], ms.methodReturnType]; } @catch (id e) {} } }
        [o appendFormat:@"startTimeDict=%@\n", msg0(seq, "startTimeDict")];
        o; }));
}
static void rbs_fixPresets(id stack) {
    @try { if (![stack isKindOfClass:objc_getClass("FFEffectStack")]) return;
        for (id fx in [msg0(stack, "effects") copy]) { if (![fx respondsToSelector:SEL_("presetChannel")]) continue; id pc = msg0(fx, "presetChannel"); if (!pc) continue;
            int a = ((int(*)(id,SEL))objc_msgSend)(pc, SEL_("intValue")); if (a > 0) { ((void(*)(id,SEL,id))objc_msgSend)(fx, SEL_("presetChanged:"), pc); rb_log(@"preset %d re-applied after restore on %@", a, msg0(fx, "displayName")); } } } @catch (id e) { rb_log(@"fixPresets exception %@", e); }
}
static double rbs_startOf(id seq) {
    @try { id d = msg0(seq, "startTimeDict"); if (![d isKindOfClass:[NSDictionary class]]) return 0;
        CMTime t = CMTimeMakeFromDictionary((__bridge CFDictionaryRef)d); return CMTIME_IS_NUMERIC(t) ? CMTimeGetSeconds(t) : 0; } @catch (id e) { return 0; }
}
// shift every level and pan key (and keep the constant value) of one stack by delta seconds. Main thread.
static NSUInteger rbs_shiftChannel(id ch, double delta) {
    if (!ch || ![ch respondsToSelector:SEL_("keyframeCount")]) return 0;
    NSMutableArray *ks = [NSMutableArray array]; CMTime t = kCMTimeZero; double v = 0;
    BOOL ok = ((BOOL(*)(id,SEL,CMTime*,double*))objc_msgSend)(ch, SEL_("getFirstKeyframeTime:curveDoubleValue:"), &t, &v); int n = 0;
    while (ok && n++ < 2000) { [ks addObject:@[[NSValue valueWithBytes:&t objCType:@encode(CMTime)], @(v)]]; CMTime a = t; ok = ((BOOL(*)(id,SEL,CMTime,CMTime*,double*))objc_msgSend)(ch, SEL_("getKeyframeAfterTime:time:curveDoubleValue:"), a, &t, &v); }
    if (!ks.count) return 0;
    double init = ((double(*)(id,SEL))objc_msgSend)(ch, SEL_("initialCurveDoubleValue"));
    for (NSArray *k in ks) { CMTime ex; [k[0] getValue:&ex size:sizeof(CMTime)]; ((BOOL(*)(id,SEL,CMTime))objc_msgSend)(ch, SEL_("removeKeyframeAtTime:"), ex); }
    ((void(*)(id,SEL,double))objc_msgSend)(ch, SEL_("setInitialCurveDoubleValue:"), init);
    for (NSArray *k in ks) { CMTime ex; [k[0] getValue:&ex size:sizeof(CMTime)];
        ((void(*)(id,SEL,double,CMTime,unsigned))objc_msgSend)(ch, SEL_("setCurveDoubleValue:atTime:options:"), [k[1] doubleValue], CMTimeMakeWithSeconds(CMTimeGetSeconds(ex) + delta, 24000), 1u); }
    return ks.count;
}
static BOOL gRBSBusy;
static void rbs_sync(NSString *key, id seq) {
    if (!key || !seq || !gStartRec) return;
    double cur = rbs_startOf(seq); NSNumber *rec;
    @synchronized (gStartRec) { rec = gStartRec[key]; }
    if (!rec) { (void)savedBusses(key, nil); @synchronized (gStartRec) { rec = gStartRec[key]; } }   // loads the file -> records its startTC
    if (!rec) { @synchronized (gStartRec) { gStartRec[key] = @(cur); } return; }                    // no file yet: the first save records the current start
    if (![rec isKindOfClass:[NSNumber class]]) {                                                    // legacy file (no startTC): its keys are absolute = valid for the current start
        if (![NSThread isMainThread]) { dispatch_async(dispatch_get_main_queue(), ^{ rbs_sync(key, seq); }); return; }
        if (gRBSBusy) return; gRBSBusy = YES;
        @try {
            NSMutableDictionary *e; @synchronized (gStore) { e = gStore[key]; }
            if ([e isKindOfClass:[NSMutableDictionary class]] && e.count) {
                NSMutableDictionary *prevData = [NSMutableDictionary dictionary];
                BOOL allArchived = YES;
                for (NSString *u in e.allKeys) {
                    NSMutableDictionary *x = e[u]; if (!x[@"stack"]) continue;
                    if (x[@"stackData"]) prevData[u] = x[@"stackData"];
                    NSData *d = archive(x[@"stack"]);
                    if (!d) { allArchived = NO; break; }
                    x[@"stackData"] = d;
                }
                if (!allArchived) {
                    for (NSString *u in prevData) e[u][@"stackData"] = prevData[u];
                    rb_log(@"startTC: legacy store %@ archive failed, keeping legacy record", key.lastPathComponent);
                    return;
                }
                @synchronized (gStartRec) { gStartRec[key] = @(cur); }
                if (!writeStore(key, nil, e)) {
                    for (NSString *u in prevData) e[u][@"stackData"] = prevData[u];
                    @synchronized (gStartRec) { gStartRec[key] = rec; }
                    rb_log(@"startTC: legacy store %@ write failed, rolled back startTC", key.lastPathComponent);
                    return;
                }
            } else {
                @synchronized (gStartRec) { gStartRec[key] = @(cur); }
            }
            rb_log(@"startTC: legacy store %@ adopted at start %.3f s (no shift)", key.lastPathComponent, cur);
        } @catch (id ex) {
            @synchronized (gStartRec) { gStartRec[key] = rec; }
            rb_log(@"startTC legacy adopt exception %@", ex);
        } @finally { gRBSBusy = NO; }
        return;
    }
    double delta = cur - rec.doubleValue; if (fabs(delta) < 1e-4) return;
    if (![NSThread isMainThread]) { dispatch_async(dispatch_get_main_queue(), ^{ rbs_sync(key, seq); }); return; }
    if (gRBSBusy) return; gRBSBusy = YES;
    NSMutableArray *shiftedStacks = [NSMutableArray array];
    NSMutableDictionary *prevData = [NSMutableDictionary dictionary];
    NSMutableDictionary *e = nil;
    BOOL committed = NO;
    @try {
        @synchronized (gStore) { e = gStore[key]; }
        NSUInteger moved = 0, stacks = 0;
        BOOL allArchived = YES;
        if ([e isKindOfClass:[NSMutableDictionary class]]) for (NSString *u in e.allKeys) {
            NSMutableDictionary *x = e[u]; id st = x[@"stack"]; if (!st) continue; stacks++;
            if (x[@"stackData"]) prevData[u] = x[@"stackData"];
            moved += rbs_shiftChannel(msg0(st, "audioLevelChannel"), delta);
            moved += rbs_shiftChannel(rbn_panCh(st), delta);
            [shiftedStacks addObject:st];
            NSData *d = archive(st);
            if (!d) { allArchived = NO; break; }
            x[@"stackData"] = d;
        }
        if (allArchived) {
            @synchronized (gStartRec) { gStartRec[key] = @(cur); }
            BOOL wrote = !([e isKindOfClass:[NSMutableDictionary class]] && e.count) || writeStore(key, nil, e);
            if (wrote) {
                committed = YES;
                gRBGen++;
                rb_log(@"startTC: project start %.3f -> %.3f s, shifted %lu keys in %lu stacks by %+.3f s", rec.doubleValue, cur, (unsigned long)moved, (unsigned long)stacks, delta);
                rbm_rebuild();
                NSMutableArray *uu = [NSMutableArray array]; for (NSString *u in e.allKeys) if (![u hasPrefix:@"__"]) [uu addObject:u];
                rbm_notify(@"start timecode", uu);
            }
        }
        if (!committed) {
            for (id st in shiftedStacks) {
                rbs_shiftChannel(msg0(st, "audioLevelChannel"), -delta);
                rbs_shiftChannel(rbn_panCh(st), -delta);
            }
            if ([e isKindOfClass:[NSMutableDictionary class]]) for (NSString *u in prevData) e[u][@"stackData"] = prevData[u];
            @synchronized (gStartRec) { gStartRec[key] = rec; }
            rb_log(@"startTC: shift %.3f -> %.3f s failed to persist; rolled back %lu stack(s)", rec.doubleValue, cur, (unsigned long)shiftedStacks.count);
        }
    } @catch (id ex) {
        if (!committed) {
            for (id st in shiftedStacks) {
                @try { rbs_shiftChannel(msg0(st, "audioLevelChannel"), -delta); rbs_shiftChannel(rbn_panCh(st), -delta); } @catch (id e2) {}
            }
            if ([e isKindOfClass:[NSMutableDictionary class]]) for (NSString *u in prevData) e[u][@"stackData"] = prevData[u];
            @synchronized (gStartRec) { gStartRec[key] = rec; }
        }
        rb_log(@"startTC shift exception %@", ex);
    } @finally {
        gRBSBusy = NO;
    }
}
static NSString *rbs_info(id s, SEL c) { return RBM_ON_MAIN(({ id seq = activeSequence(); NSString *k = seqKeyOf(msg0(seq, "primaryObject")); NSNumber *r; @synchronized (gStartRec) { r = k ? gStartRec[k] : nil; } [NSString stringWithFormat:@"start=%.3f recorded=%@", rbs_startOf(seq), r]; })); }
static NSString *rbs_setStart(id s, SEL c, double seconds) {      // test: set the project's starting timecode via the primary object
    return RBM_ON_MAIN(({ id seq = activeSequence(), root = msg0(seq, "primaryObject");
        ((void(*)(id,SEL,CMTime))objc_msgSend)(root, SEL_("setStartingTimecode:"), CMTimeMakeWithSeconds(seconds, 24000));
        [NSString stringWithFormat:@"setStartingTimecode %.3f -> start now=%.3f", seconds, rbs_startOf(seq)]; }));
}
// ---- test helpers for role rename / colour (simulate the role editor on the shared FFRole object) ----
static id rbs_findRole(NSString *name) {
    id root = rbm_root(); NSMutableArray *items = [NSMutableArray array];
    for (id it in [msg0(root, "containedItems") copy]) { [items addObject:it]; for (id a in [msg0(it, "anchoredItems") copy]) [items addObject:a]; }
    for (id a in [msg0(root, "anchoredItems") copy]) [items addObject:a];
    for (id it in items) for (id r in [msg0(it, "roles") copy]) { id m = msg0(r, "mainRole") ?: r; if ([nameOfRole(m) isEqual:name]) return m; }
    return nil;
}
static NSString *rbs_roleName(id s, SEL c, NSString *from, NSString *to) {
    return RBM_ON_MAIN(({ id r = rbs_findRole(from); NSString *o;
        if (!r) o = @"role not found"; else { id ctx = ((id(*)(id,SEL,id))objc_msgSend)(((id(*)(id,SEL))objc_msgSend)(objc_getClass("FFRoleChangeContext"), SEL_("alloc")), SEL_("initWithLibrary:"), msg0(activeSequence(), "library"));
            ((void(*)(id,SEL))objc_msgSend)(ctx, SEL_("beginRoleChanges"));
            [r setValue:to forKey:@"_internalName"];
            ((void(*)(id,SEL))objc_msgSend)(ctx, SEL_("endRoleChanges"));
            o = [NSString stringWithFormat:@"renamed %@ -> displayName %@ uid %@", from, nameOfRole(r), uidOfRole(r)]; }
        o; }));
}
static NSString *rbs_roleColor(id s, SEL c, NSString *name, int idx) {
    return RBM_ON_MAIN(({ id r = rbs_findRole(name); NSString *o;
        if (!r) o = @"role not found"; else { id ctx = ((id(*)(id,SEL,id))objc_msgSend)(((id(*)(id,SEL))objc_msgSend)(objc_getClass("FFRoleChangeContext"), SEL_("alloc")), SEL_("initWithLibrary:"), msg0(activeSequence(), "library"));
            long old = ((long(*)(id,SEL))objc_msgSend)(r, SEL_("colorIndex"));
            ((void(*)(id,SEL))objc_msgSend)(ctx, SEL_("beginRoleChanges"));
            ((void(*)(id,SEL,long))objc_msgSend)(r, SEL_("setColorIndex:"), (long)idx);
            ((void(*)(id,SEL))objc_msgSend)(ctx, SEL_("endRoleChanges"));
            ((void(*)(id,SEL,id))objc_msgSend)((id)objc_getClass("FFColorForRole"), SEL_("clearRoleUIDColorIndexCacheForLibrary:"), msg0(activeSequence(), "library"));
            o = [NSString stringWithFormat:@"colorIndex %ld -> %d", old, idx]; }
        o; }));
}
static NSString *rbs_roleInfo(id s, SEL c) {
    return RBM_ON_MAIN(({ NSMutableString *o = [NSMutableString string]; id root = rbm_root(); NSMutableSet *seen = [NSMutableSet set];
        NSMutableArray *items = [NSMutableArray array];
        for (id it in [msg0(root, "containedItems") copy]) { [items addObject:it]; for (id a in [msg0(it, "anchoredItems") copy]) [items addObject:a]; }
        for (id a in [msg0(root, "anchoredItems") copy]) [items addObject:a];
        for (id it in items) for (id r in [msg0(it, "roles") copy]) { id m = msg0(r, "mainRole") ?: r; for (id x in @[m, r]) { if ([seen containsObject:uidOfRole(x)]) continue; [seen addObject:uidOfRole(x)];
            [o appendFormat:@"%@ internal=%@ display=%@ uid=%@ color=%ld canRename=%d\n", x == m ? @"main" : @"sub ", msg0(x, "internalName"), nameOfRole(x), uidOfRole(x), ((long(*)(id,SEL))objc_msgSend)(x, SEL_("colorIndex")), bool0(x, "canRename")]; } }
        o; }));
}
static NSString *rbs_sig(id s, SEL c) { return RBM_ON_MAIN(({ id mv = [[RBMixerCtl shared] mixerView]; mv ? msg0(mv, "signature") : @"no mixer view"; })); }
// real library role actions (what the role editor does): newRole:@name creates a custom audio main role; renameRole:to:; assigns via item role.
static id rbs_libOf(void) { return msg0(activeSequence(), "library"); }
static NSString *rbs_newRole(id s, SEL c, NSString *name) {
    return RBM_ON_MAIN(({ id lib = rbs_libOf(); id music = rbs_findRole(@"Music"); NSString *o;
        @try {
            int ty = [[music valueForKey:@"_roleType"] intValue], kd = [[music valueForKey:@"_roleKind"] intValue];
            id r = ((id(*)(id,SEL))objc_msgSend)(objc_getClass("FFRole"), SEL_("alloc"));
            r = ((id(*)(id,SEL,id,int,int,id,long,BOOL,id,id))objc_msgSend)(r, SEL_("initWithName:type:kind:uuid:colorIndex:isSubRole:languageIdentifier:attributesByName:"), name, ty, 0, [[NSUUID UUID] UUIDString], 4L, NO, nil, nil);
            ((void(*)(id,SEL,id,id,id,id,id,id))objc_msgSend)(lib, SEL_("actionAddNewMainRoles:addNewSubRoles:reassignRoles:renameExistingRoles:changeColorOfExistingRoles:removeExistingRoles:"), [NSSet setWithObject:r], nil, nil, nil, nil, nil);
            o = [NSString stringWithFormat:@"added %@ type=%d kind=%d (music kind=%d) uid=%@", nameOfRole(r), ty, kd, kd, uidOfRole(r)];
        } @catch (id e) { o = [NSString stringWithFormat:@"exc %@", e]; }
        o; }));
}
static void rbs_collect(id obj, NSMutableArray *out, int depth) {
    if (depth > 6) return;
    for (id it in [msg0(obj, "containedItems") copy]) { [out addObject:it]; rbs_collect(it, out, depth + 1); }
    for (id a in [msg0(obj, "anchoredItems") copy]) { [out addObject:a]; rbs_collect(a, out, depth + 1); }
}
static NSString *rbs_setRole(id s, SEL c, NSString *item, NSString *role) {      // give a spine/anchored item an audio main role by name (library roles)
    return RBM_ON_MAIN(({ id seq = activeSequence(), root = rbm_root(), lib = rbs_libOf(); NSString *o = @"item not found"; id target = nil;
        for (id r in [msg0(lib, "mainRoles") copy]) if ([nameOfRole(r) isEqual:role]) target = r;
        NSMutableArray *items = [NSMutableArray array]; rbs_collect(root, items, 0);
        for (id it in items) if ([str(msg0(it, "displayName")) isEqual:item]) { NSError *e = nil;
            if (!target) { o = @"role not in library"; break; }
            BOOL ok = ((BOOL(*)(id,SEL,id,id,NSError **))objc_msgSend)(seq, SEL_("actionAddRole:toItems:error:"), target, @[it], &e); o = [NSString stringWithFormat:@"assign ok=%d err=%@ roles now %@", ok, e, [[msg0(it, "roles") allObjects] valueForKey:@"displayName"]]; break; }
        o; }));
}
static NSString *rbs_libRoles(id s, SEL c) { return RBM_ON_MAIN(({ NSMutableString *o = [NSMutableString string]; for (id r in [msg0(rbs_libOf(), "mainRoles") copy]) [o appendFormat:@"%@ uid=%@ type=%@ canRename=%d\n", nameOfRole(r), uidOfRole(r), [r valueForKey:@"_roleType"], bool0(r, "canRename")]; o; })); }
static NSString *rbs_actRename(id s, SEL c, NSString *from, NSString *to, int mode) {   // library-level rename (role editor action). mode: 0 dict{role:name} 1 dict{uid:name} 2 set of FFRoleEditorAction-less
    return RBM_ON_MAIN(({ id lib = rbs_libOf(), r = nil; NSString *o; for (id x in [msg0(lib, "mainRoles") copy]) if ([nameOfRole(x) isEqual:from]) r = x;
        if (!r) o = @"role not found"; else { @try {
            id arg = mode == 0 ? (id)@{ (id)r: to } : (id)@{ uidOfRole(r): to };
            ((void(*)(id,SEL,id,id,id,id,id,id))objc_msgSend)(lib, SEL_("actionAddNewMainRoles:addNewSubRoles:reassignRoles:renameExistingRoles:changeColorOfExistingRoles:removeExistingRoles:"), nil, nil, nil, arg, nil, nil);
            o = [NSString stringWithFormat:@"now %@ uid %@", nameOfRole(r), uidOfRole(r)]; } @catch (id e) { o = [NSString stringWithFormat:@"exc %@", e]; } }
        o; }));
}
static NSString *rbs_actColor(id s, SEL c, NSString *name, int idx) {
    return RBM_ON_MAIN(({ id lib = rbs_libOf(), r = nil; NSString *o; for (id x in [msg0(lib, "mainRoles") copy]) if ([nameOfRole(x) isEqual:name]) r = x;
        if (!r) o = @"role not found"; else { @try { long old = ((long(*)(id,SEL))objc_msgSend)(r, SEL_("colorIndex"));
            ((void(*)(id,SEL,id,id,id,id,id,id))objc_msgSend)(lib, SEL_("actionAddNewMainRoles:addNewSubRoles:reassignRoles:renameExistingRoles:changeColorOfExistingRoles:removeExistingRoles:"), nil, nil, nil, nil, @{ uidOfRole(r): @(idx) }, nil);
            o = [NSString stringWithFormat:@"color %ld -> %ld", old, ((long(*)(id,SEL))objc_msgSend)(r, SEL_("colorIndex"))]; } @catch (id e) { o = [NSString stringWithFormat:@"exc %@", e]; } }
        o; }));
}
static NSString *rbs_actRemove(id s, SEL c, NSString *name) {
    return RBM_ON_MAIN(({ id lib = rbs_libOf(), r = nil; NSString *o; for (id x in [msg0(lib, "mainRoles") copy]) if ([nameOfRole(x) isEqual:name]) r = x;
        if (!r) o = @"role not found"; else { @try {
            ((void(*)(id,SEL,id,id,id,id,id,id))objc_msgSend)(lib, SEL_("actionAddNewMainRoles:addNewSubRoles:reassignRoles:renameExistingRoles:changeColorOfExistingRoles:removeExistingRoles:"), nil, nil, nil, nil, nil, [NSSet setWithObject:uidOfRole(r)]);
            o = @"remove requested"; } @catch (id e) { o = [NSString stringWithFormat:@"exc %@", e]; } }
        o; }));
}
static NSString *rbs_fxPreset(id s, SEL c, NSString *role, int idx) {      // test: how a bundle effect switches presets (idx<0: just report)
    return RBM_ON_MAIN(({ NSString *err = nil; id fx = rbf_effectAt(role, 0, &err); NSMutableString *o = [NSMutableString string];
        if (!fx) [o appendFormat:@"no effect: %@", err]; else { @try {
            [o appendFormat:@"class=%@ presetNames=%@\n", [fx class], [fx respondsToSelector:SEL_("presetNames")] ? msg0(fx, "presetNames") : nil];
            id pc = [fx respondsToSelector:SEL_("presetChannel")] ? msg0(fx, "presetChannel") : nil; [o appendFormat:@"presetChannel=%@ int=%d\n", [pc class], pc ? ((int(*)(id,SEL))objc_msgSend)(pc, SEL_("intValue")) : -1];
            [o appendFormat:@"activePartIndex=%lu parts=%lu presetDirty=%d\n", [fx respondsToSelector:SEL_("activePartIndex")] ? ((unsigned long(*)(id,SEL))objc_msgSend)(fx, SEL_("activePartIndex")) : 999, (unsigned long)[msg0(fx, "availableBundleParts") count], [fx respondsToSelector:SEL_("presetDirty")] ? bool0(fx, "presetDirty") : -1];
            if (idx >= 0 && pc) { ((void(*)(id,SEL,int))objc_msgSend)(pc, SEL_("setIntValue:"), idx >= 100 ? idx - 100 : idx); if (idx >= 100) { id parts = msg0(fx, "availableBundleParts"); id part = [parts objectAtIndex:idx - 100]; ((void(*)(id,SEL,id,BOOL,BOOL))objc_msgSend)(fx, SEL_("_setActivePart:initialize:notify:"), part, YES, YES); [o appendFormat:@"part %@ effects=%@\n", part, msg0(part, "effects")]; } else ((void(*)(id,SEL,id))objc_msgSend)(fx, SEL_("presetChanged:"), pc); [o appendFormat:@"set presetChannel=%d + presetChanged -> int=%d activePartIndex=%lu\n", idx, ((int(*)(id,SEL))objc_msgSend)(pc, SEL_("intValue")), ((unsigned long(*)(id,SEL))objc_msgSend)(fx, SEL_("activePartIndex"))]; }
            for (NSDictionary *d in rbf_params(fx)) [o appendFormat:@"  %@ kind=%@ val=%@\n", d[@"name"], d[@"kind"], d[@"value"]];
        } @catch (id e) { [o appendFormat:@"exc %@", e]; } }
        o; }));
}
static void rbs_install(Class meta) {
#ifdef ROLEBUS_TEST_ACCESSORS
    class_replaceMethod(meta, SEL_("rb_t_fxPreset:idx:"), (IMP)rbs_fxPreset, "@@:@i");
    class_replaceMethod(meta, SEL_("rb_t_actColor:idx:"), (IMP)rbs_actColor, "@@:@i");
    class_replaceMethod(meta, SEL_("rb_t_actRemove:"), (IMP)rbs_actRemove, "@@:@");
    class_replaceMethod(meta, SEL_("rb_t_actRename:to:mode:"), (IMP)rbs_actRename, "@@:@@i");
    class_replaceMethod(meta, SEL_("rb_t_newRole:"), (IMP)rbs_newRole, "@@:@");
    class_replaceMethod(meta, SEL_("rb_t_setRole:role:"), (IMP)rbs_setRole, "@@:@@");
    class_replaceMethod(meta, SEL_("rb_t_libRoles"), (IMP)rbs_libRoles, "@@:");
    class_replaceMethod(meta, SEL_("rb_t_sig"), (IMP)rbs_sig, "@@:");
    class_replaceMethod(meta, SEL_("rb_t_roleInfo"), (IMP)rbs_roleInfo, "@@:");
    class_replaceMethod(meta, SEL_("rb_t_roleName:to:"), (IMP)rbs_roleName, "@@:@@");
    class_replaceMethod(meta, SEL_("rb_t_roleColor:idx:"), (IMP)rbs_roleColor, "@@:@i");
    class_replaceMethod(meta, SEL_("rb_t_info"), (IMP)rbs_info, "@@:");
    class_replaceMethod(meta, SEL_("rb_t_setStart:"), (IMP)rbs_setStart, "@@:d");
    class_replaceMethod(meta, SEL_("rb_t_probe"), (IMP)rbs_probe, "@@:");
#else
    (void)meta;
#endif
}
