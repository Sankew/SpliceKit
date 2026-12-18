// RoleBusBypass (2026-11-30, Brian): the "fx" tag on the Roles-index rows is a button.
//   click         = bypass / turn on all effects of THAT mix (role, subrole, Master). Level, pan and keyframes are untouched.
//   Option-click  = the same for the role and all its subrole mixes; on Master Mix: every mix in the project (before / after of the whole mix).
// Bypass = FCP's own per-effect on/off (saved with the stack, so playback and export follow). What was on is remembered per bus in the store's
// "ui" dict (bypass = { uid: { by, fx: [{id, on}] } }), so an effect that was already off stays off when the bypass ends.
// by = the click that bypassed it (uid, or "g:<uid>" for an Option-click): an Option-click restore only brings back what that Option-click took off.
static NSMutableDictionary *rbby_mem(NSString *key) {
    NSMutableDictionary *s = rbui_state(key); id m = s[@"bypass"];
    if (![m isKindOfClass:[NSMutableDictionary class]]) { m = [m isKindOfClass:[NSDictionary class]] ? [m mutableCopy] : [NSMutableDictionary dictionary]; s[@"bypass"] = m; }
    return m;
}
// 0 = no effects, 1 = at least one on, 2 = all off
static int rbby_stateOf(id root, NSString *uid) {
    NSArray *fx = rbm_effects(rbm_stack(root, uid, NO, NULL)); if (!fx.count) return 0;
    for (NSDictionary *d in fx) if ([d[@"enabled"] boolValue]) return 1;
    return 2;
}
static NSArray *rbby_family(id root, NSString *uid) {
    NSMutableArray *a = [NSMutableArray arrayWithObject:uid];
    if ([uid isEqual:kMasterUID]) { for (NSDictionary *r in rbm_roleList(root)) [a addObject:r[@"uuid"]]; for (NSDictionary *r in rbm_subList(root, nil)) [a addObject:r[@"uuid"]]; }
    else if (!rbm_parentOf(root, uid)) for (NSDictionary *r in rbm_subList(root, uid)) [a addObject:r[@"uuid"]];
    return a;
}
static BOOL rbby_familyHasFx(id root, NSString *uid) { for (NSString *u in rbby_family(root, uid)) if (rbby_stateOf(root, u)) return YES; return NO; }
static NSString *rbby_set(NSString *uid, BOOL (^want)(NSUInteger i, NSDictionary *d), NSString *name) {
    return rbm_mutate(uid, name, @"effects", ^NSString *(id st) {
        NSArray *l = rbm_effects(st); for (NSUInteger i = 0; i < l.count; i++) { BOOL w = want(i, l[i]); if (w != [l[i][@"enabled"] boolValue]) { NSString *e = rbm_enableEffect(st, i, w); if (e) return e; } }
        return nil; });
}
static NSString *rbby_off(id root, NSString *uid, NSString *by, NSMutableDictionary *mem, NSString *name) {
    NSMutableArray *fx = [NSMutableArray array]; for (NSDictionary *d in rbm_effects(rbm_stack(root, uid, NO, NULL))) [fx addObject:@{ @"id": d[@"effectID"], @"on": d[@"enabled"] }];
    mem[uid] = @{ @"by": by, @"fx": fx };
    return rbby_set(uid, ^BOOL(NSUInteger i, NSDictionary *d) { return NO; }, name);
}
static NSString *rbby_on(id root, NSString *uid, NSMutableDictionary *mem, NSString *name) {
    NSMutableArray *old = [mem[uid][@"fx"] isKindOfClass:[NSArray class]] ? [mem[uid][@"fx"] mutableCopy] : [NSMutableArray array];
    NSMutableArray *w = [NSMutableArray array]; BOOL any = NO;      // match by effect ID in order; an effect not remembered comes on
    for (NSDictionary *d in rbm_effects(rbm_stack(root, uid, NO, NULL))) {
        NSUInteger hit = NSNotFound; for (NSUInteger j = 0; j < old.count; j++) if ([old[j][@"id"] isEqual:d[@"effectID"]]) { hit = j; break; }
        BOOL on = YES; if (hit != NSNotFound) { on = [old[hit][@"on"] boolValue]; [old removeObjectAtIndex:hit]; }
        any |= on; [w addObject:@(on)];
    }
    return rbby_set(uid, ^BOOL(NSUInteger i, NSDictionary *d) { return !any || (i < w.count && [w[i] boolValue]); }, name);
}
static NSString *rbby_click(NSString *uid, BOOL group) {
    id root = rbm_root(); NSString *k = root ? seqKeyOf(root) : nil; if (!k || !uid) return @"ERR no project";
    NSArray *set = group ? rbby_family(root, uid) : @[uid]; NSString *by = group ? [@"g:" stringByAppendingString:uid] : uid;
    NSMutableArray *on = [NSMutableArray array], *off = [NSMutableArray array];
    for (NSString *u in set) { int s = rbby_stateOf(root, u); if (s == 1) [on addObject:u]; else if (s == 2) [off addObject:u]; }
    if (!on.count && !off.count) { NSBeep(); return @"no effects"; }
    NSMutableDictionary *mem = rbby_mem(k); NSMutableArray *res = [NSMutableArray array]; NSArray *did; NSString *name;
    if (on.count) {
        name = @"Bypass Effects"; rbm_begin(name);
        for (NSString *u in on) [res addObject:rbby_off(root, u, by, mem, name) ?: @"?"];
        for (NSString *u in off) if (group && [mem[u][@"by"] isEqual:by]) { NSMutableDictionary *d = [mem[u] mutableCopy]; d[@"by"] = @""; mem[u] = d; }      // was off before this click: this group's restore leaves it alone
        did = on;
    } else {
        NSMutableArray *l = [NSMutableArray array]; for (NSString *u in off) if (!group || [mem[u][@"by"] isEqual:by]) [l addObject:u];
        if (!l.count) [l addObjectsFromArray:off];
        name = @"Turn On Effects"; rbm_begin(name);
        for (NSString *u in l) [res addObject:rbby_on(root, u, mem, name) ?: @"?"];
        did = l;
    }
    rbui_save(k); NSString *e = rbm_end(); gRBGen++;
    NSMutableArray *nm = [NSMutableArray array]; for (NSString *u in did) [nm addObject:rbm_nameOf(root, u) ?: u];
    rb_log(@"bypass: %@ %@%@ -> %@ (%@)", name, rbm_nameOf(root, uid), group ? @" +option" : @"", [nm componentsJoinedByString:@", "], e);
    for (NSString *r in res) if ([r hasPrefix:@"ERR"]) rb_log(@"bypass: %@", r);
    @try { rbmn_syncButton(); } @catch (id x) {}
    return [NSString stringWithFormat:@"%@: %@", name, [nm componentsJoinedByString:@", "]];
}
// what the row's tag shows: 0 nothing, 1 effects on, 2 bypassed (all off), 3 no effects of its own, but a level / pan change or effects further down (Option-click)
static int rbby_tagNow(NSString *uid) {
    @try {
        id root = rbm_root(); int s = rbby_stateOf(root, uid); if (s) return s;
        if (rbui_fxMarked(uid) || rbby_familyHasFx(root, uid)) return 3;
    } @catch (id e) {}
    return 0;
}
// asked for every row twice a second: kept for 5 s per edit generation (cleared on every bus change, rbm_notify)
static int rbby_tag(NSString *uid) {
    if (!uid || !rbui_mixesOn()) return 0;
    static __weak id cRoot; static long cGen = -1; id root = rbm_root(); CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (!gBYTags || cRoot != root || cGen != gRBGen) { gBYTags = [NSMutableDictionary dictionary]; cRoot = root; cGen = gRBGen; }
    NSArray *c = gBYTags[uid]; if (c && now - [c[1] doubleValue] < 5) return [c[0] intValue];
    int v = rbby_tagNow(uid); gBYTags[uid] = @[@(v), @(now)]; return v;
}
static NSString *rbby_tip(NSString *uid, int tag) {
    id root = rbm_root(); if (!root || !uid) return nil; BOOL master = [uid isEqual:kMasterUID], sub = !master && rbm_parentOf(root, uid);
    NSMutableArray *n = [NSMutableArray array]; for (NSDictionary *d in rbm_effects(rbm_stack(root, uid, NO, NULL))) [n addObject:[d[@"enabled"] boolValue] || tag == 2 ? d[@"name"] : [d[@"name"] stringByAppendingString:@" (off)"]];
    NSString *l = [n componentsJoinedByString:@", "], *opt = sub ? @"" : master ? @"\nOption-click: every mix in the project" : @"\nOption-click: this role and all its subroles";
    if (tag == 1) return [NSString stringWithFormat:@"Bypass effects: %@%@", l, opt];
    if (tag == 2) return [NSString stringWithFormat:@"Effects are bypassed (also on export). Click to turn on: %@%@", l, opt];
    return [(rbui_fxMarked(uid) ? @"This mix has a volume or pan change, no effects" : @"This mix has no effects of its own") stringByAppendingString:rbby_familyHasFx(root, uid) ? opt : @""];
}
// busses that an fx click bypassed and that are still off (drives the warning on the Role Mixes button, also while the mixes are hidden)
static NSArray *rbby_bypassed(void) {
    id root = rbm_root(); NSString *k = root ? seqKeyOf(root) : nil; if (!k) return @[];
    NSDictionary *mem = rbui_state(k)[@"bypass"]; NSMutableArray *a = [NSMutableArray array]; if (![mem isKindOfClass:[NSDictionary class]] || !mem.count) return a;
    @try { for (NSString *u in mem.allKeys) { NSString *n = rbm_nameOf(root, u); if (n && rbby_stateOf(root, u) == 2) [a addObject:n]; } } @catch (id e) {}
    return [a sortedArrayUsingSelector:@selector(compare:)];
}
@interface RBPassView : NSImageView
@end
@implementation RBPassView
- (NSView *)hitTest:(NSPoint)p { return nil; }
@end
static void rbby_badge(NSButton *b) {
    if (!b) return; RBPassView *iv = nil; for (NSView *v in b.subviews) if ([v.identifier isEqual:@"RBBypassBadge"]) iv = (RBPassView *)v;
    NSArray *l = gEnabled ? rbby_bypassed() : @[];
    if (!l.count) { if (iv && !iv.hidden) { iv.hidden = YES; b.toolTip = nil; } return; }
    if (!iv) {
        iv = [[RBPassView alloc] initWithFrame:NSZeroRect]; iv.identifier = @"RBBypassBadge"; iv.translatesAutoresizingMaskIntoConstraints = NO;
        NSImage *im = [NSImage imageWithSystemSymbolName:@"exclamationmark.triangle.fill" accessibilityDescription:@"Effects bypassed"];
        iv.image = [im imageWithSymbolConfiguration:[[NSImageSymbolConfiguration configurationWithPointSize:10 weight:NSFontWeightMedium scale:NSImageSymbolScaleSmall] configurationByApplyingConfiguration:[NSImageSymbolConfiguration configurationWithPaletteColors:@[[NSColor colorWithWhite:0.2 alpha:1], [NSColor systemYellowColor]]]]]; iv.image.template = NO;
        [b addSubview:iv]; [NSLayoutConstraint activateConstraints:@[ [iv.trailingAnchor constraintEqualToAnchor:b.trailingAnchor constant:-5], [iv.centerYAnchor constraintEqualToAnchor:b.centerYAnchor] ]];
    }
    iv.hidden = NO; NSString *t = [NSString stringWithFormat:@"Effects bypassed in playback and export: %@", [l componentsJoinedByString:@", "]]; if (![b.toolTip isEqual:t]) b.toolTip = t;
}
static NSString *rbby_pClick(id s, SEL c, NSString *role, BOOL group) { return RBM_ON_MAIN(({ NSString *u = rbm_resolve(rbm_root(), role); u ? rbby_click(u, group) : @"no such role"; })); }
static NSString *rbby_pState(id s, SEL c) {
    return RBM_ON_MAIN(({ id root = rbm_root(); NSString *k = seqKeyOf(root); NSMutableString *o = [NSMutableString string];
        for (NSString *u in rbby_family(root, kMasterUID)) { [o appendFormat:@"%@ tag=%d", rbm_nameOf(root, u), rbby_tag(u)]; for (NSDictionary *d in rbm_effects(rbm_stack(root, u, NO, NULL))) [o appendFormat:@" %@=%@", d[@"name"], [d[@"enabled"] boolValue] ? @"on" : @"OFF"]; [o appendFormat:@" by=%@\n", rbui_state(k)[@"bypass"][u][@"by"] ?: @"-"]; }
        [o appendFormat:@"warning: %@", [rbby_bypassed() componentsJoinedByString:@", "]]; o; }));
}
static void rbby_register(Class meta) {
#ifdef ROLEBUS_TEST_ACCESSORS
    class_replaceMethod(meta, SEL_("rb_by_click:option:"), (IMP)rbby_pClick, "@@:@B"); class_replaceMethod(meta, SEL_("rb_by_state"), (IMP)rbby_pState, "@@:");
#else
    (void)meta;
#endif
}
