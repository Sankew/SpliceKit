// RoleBusPan: pan for role/subrole busses. #included in RoleBus.m after RoleBusFxEdit.m.
static NSString *rbn_probe(id s, SEL c, NSString *role) {
    return RBM_ON_MAIN(({ id root = rbm_root(); NSString *u = rbm_resolve(root, role); NSMutableString *o = [NSMutableString string];
        id st = u ? rbm_stack(root, u, NO, NULL) : nil;
        if (!st) [o appendString:@"no stack"];
        else { @try {
            id pc = msg0(st, "audioPropertyChannels"); [o appendFormat:@"audioPropertyChannels=%@ %@\n", [pc class], pc];
            id sp = msg0(st, "surroundPannerEffect"); [o appendFormat:@"surroundPannerEffect=%@\n", sp];
            id cd = msg0(st, "audioChannelsData"); [o appendFormat:@"audioChannelsData=%@\n", [cd class]];
            id lv = msg0(st, "audioLevelChannel"); [o appendFormat:@"level=%@ parent=%@\n", [lv class], msg0(lv, "parent")];
            id pcc = msg0((id)objc_getClass("FFEffectStack"), "inspectorAudioPanChannel"); [o appendFormat:@"inspectorAudioPanChannel=%@\n", pcc];
        } @catch (id e) { [o appendFormat:@"exc %@", e]; } }
        o; }));
}
static NSString *rbn_add(id s, SEL c, NSString *role, int kind, NSString *str1, int num) {
    return RBM_ON_MAIN(({ id root = rbm_root(); NSString *u = rbm_resolve(root, role); NSMutableString *o = [NSMutableString string];
        id st = u ? rbm_stack(root, u, NO, NULL) : nil;
        if (!st) [o appendString:@"no stack"];
        else { @try {
            id mode = kind == 0 ? (id)str1 : kind == 1 ? (id)@(num) : nil;
            id fx = ((id(*)(id,SEL,id))objc_msgSend)(st, SEL_("addSurroundPannerEffectWithPanMode:"), mode);
            [o appendFormat:@"added %@ ; effects now %lu\n", fx, (unsigned long)[[msg0(st, "effects") copy] count]];
            for (NSDictionary *d in rbf_params(fx)) [o appendFormat:@"  %@ kind=%@ min=%@ max=%@ val=%@ strs=%@\n", d[@"name"], d[@"kind"], d[@"min"], d[@"max"], d[@"value"], d[@"strings"]];
        } @catch (id e) { [o appendFormat:@"exc %@", e]; } }
        o; }));
}
// v158: keyframed pan. Same rules as level keys: key add = options 1; the first key on a constant pan keeps the old value only through the key itself.
static NSArray *rbn_panKeys(id st) {
    id ch = rbn_panCh(st); NSMutableArray *out = [NSMutableArray array]; if (!ch) return out;
    long total = [ch respondsToSelector:SEL_("keyframeCount")] ? ((long(*)(id,SEL))objc_msgSend)(ch, SEL_("keyframeCount")) : 0;
    long limit = total > 0 ? total + 16 : 500;
    CMTime t = kCMTimeZero; double v = 0;
    BOOL ok = ((BOOL(*)(id,SEL,CMTime*,double*))objc_msgSend)(ch, SEL_("getFirstKeyframeTime:curveDoubleValue:"), &t, &v); long n = 0;
    while (ok && n++ < limit) {
        [out addObject:@{ @"seconds": @(CMTimeGetSeconds(t)), @"pan": @(v), @"t": [NSValue valueWithBytes:&t objCType:@encode(CMTime)] }];
        CMTime a = t;
        ok = ((BOOL(*)(id,SEL,CMTime,CMTime*,double*))objc_msgSend)(ch, SEL_("getKeyframeAfterTime:time:curveDoubleValue:"), a, &t, &v);
        if (ok && CMTimeCompare(t, a) <= 0) break;
    }
    return out;
}
@implementation RBBusModel (RBPanKeys)
+ (NSString *)setPan:(double)pan0 atSeconds:(double)t forRole:(NSString *)role {
    if (isnan(pan0) || !isfinite(t)) { rb_log(@"setPan:atSeconds: NaN skipped"); return @"NaN pan skipped"; }      // adds or replaces a pan key at t (absolute timeline seconds)
    return RBM_ON_MAIN(rbm_mutate(role, @"Set Bus Pan Keyframe", @"pan", ^NSString *(id st) {
        double pan = MAX(-100, MIN(100, pan0));
        if (!msg0(st, "surroundPannerEffect")) ((id(*)(id,SEL,id))objc_msgSend)(st, SEL_("addSurroundPannerEffectWithPanMode:"), @1);
        id ch = rbn_panCh(st); if (!ch) return @"no pan channel";
        for (NSDictionary *k in rbn_panKeys(st)) if (fabs([k[@"seconds"] doubleValue] - t) <= 0.02) { CMTime ex; [k[@"t"] getValue:&ex size:sizeof(CMTime)]; ((BOOL(*)(id,SEL,CMTime))objc_msgSend)(ch, SEL_("removeKeyframeAtTime:"), ex); }
        ((void(*)(id,SEL,double,CMTime,unsigned))objc_msgSend)(ch, SEL_("setCurveDoubleValue:atTime:options:"), pan, CMTimeMakeWithSeconds(t, 24000), 1u);
        return fabs(rbn_panAtT(st, t) - pan) > 0.5 ? @"pan key did not stick" : nil; }));
}
+ (NSString *)clearPanKeysForRole:(NSString *)role {      // removes every pan key; the pan keeps the value it had at time 0 as a constant
    return RBM_ON_MAIN(rbm_mutate(role, @"Clear Pan Keyframes", @"pan", ^NSString *(id st) {
        id ch = rbn_panCh(st); if (!ch) return nil;
        double keep = rbn_panAtT(st, 0);
        NSArray *ks = rbn_panKeys(st);
        for (NSDictionary *k in ks) { CMTime ex; [k[@"t"] getValue:&ex size:sizeof(CMTime)]; ((BOOL(*)(id,SEL,CMTime))objc_msgSend)(ch, SEL_("removeKeyframeAtTime:"), ex); }
        ((void(*)(id,SEL,double))objc_msgSend)(ch, SEL_("setInitialCurveDoubleValue:"), keep);
        return rbn_panKeyCount(st) > 0 ? @"could not remove all pan keys" : nil; }));
}
+ (double)panAtSeconds:(double)t forRole:(NSString *)role { id root = rbm_root(); NSString *u = root ? rbm_resolve(root, role) : nil; id st = u ? rbm_stack(root, u, NO, NULL) : nil; return rbn_panAtT(st, t); }
+ (BOOL)hasPanKeysForRole:(NSString *)role { id root = rbm_root(); NSString *u = root ? rbm_resolve(root, role) : nil; id st = u ? rbm_stack(root, u, NO, NULL) : nil; return rbn_panKeyCount(st) > 0; }
@end
static NSString *rbn_setPanAt(id s, SEL c, double p, double t, NSString *role) { return [RBBusModel setPan:p atSeconds:t forRole:role]; }
static NSString *rbn_panAt(id s, SEL c, double t, NSString *role) { return RBM_ON_MAIN(({ id root = rbm_root(); NSString *u = root ? rbm_resolve(root, role) : nil; id st = u ? rbm_stack(root, u, NO, NULL) : nil; NSMutableString *o = [NSMutableString stringWithFormat:@"pan@%.3f=%.2f keys:", t, rbn_panAtT(st, t)]; for (NSDictionary *k in rbn_panKeys(st)) [o appendFormat:@" %.3f=%.1f", [k[@"seconds"] doubleValue], [k[@"pan"] doubleValue]]; o; })); }
static NSString *rbn_clearPanKeys(id s, SEL c, NSString *role) { return [RBBusModel clearPanKeysForRole:role]; }
@implementation RBBusModel (RBPan)
+ (NSString *)setPan:(double)pan0 forRole:(NSString *)role {      // -100 (left) .. 100 (right), 0 = centre (panner removed)
    if (isnan(pan0)) { rb_log(@"setPan: NaN skipped"); return @"NaN pan skipped"; }
    return RBM_ON_MAIN(rbm_mutate(role, @"Set Bus Pan", @"pan", ^NSString *(id st) {
        double pan = MAX(-100, MIN(100, pan0));
        if (fabs(pan) < 0.001) {
            id c0 = rbn_panCh(st); if (c0) { ((void(*)(id,SEL,double))objc_msgSend)(c0, SEL_("setInitialCurveDoubleValue:"), 0.0); ((void(*)(id,SEL,double,CMTime,unsigned))objc_msgSend)(c0, SEL_("setCurveDoubleValue:atTime:options:"), 0.0, kCMTimeZero, 0u); }
            if (msg0(st, "surroundPannerEffect")) ((void(*)(id,SEL))objc_msgSend)(st, SEL_("removeSurroundPannerEffect"));
            return fabs(rbn_panOf(st)) > 0.01 ? @"pan did not reset" : nil; }
        if (!msg0(st, "surroundPannerEffect")) ((id(*)(id,SEL,id))objc_msgSend)(st, SEL_("addSurroundPannerEffectWithPanMode:"), @1);
        id ch = rbn_panCh(st); if (!ch) return @"no pan channel";
        ((void(*)(id,SEL,double))objc_msgSend)(ch, SEL_("setInitialCurveDoubleValue:"), pan);
        if (fabs(rbn_panOf(st) - pan) > 0.01) ((void(*)(id,SEL,double,CMTime,unsigned))objc_msgSend)(ch, SEL_("setCurveDoubleValue:atTime:options:"), pan, kCMTimeZero, 0u);
        return fabs(rbn_panOf(st) - pan) > 0.01 ? @"pan did not stick" : nil; }));
}
+ (double)panForRole:(NSString *)role { id root = rbm_root(); NSString *u = root ? rbm_resolve(root, role) : nil; id st = u ? rbm_stack(root, u, NO, NULL) : nil; return rbn_panOf(st); }
@end
static NSString *rbn_setPan(id s, SEL c, double p, NSString *role) { return [RBBusModel setPan:p forRole:role]; }
static NSString *rbn_getPan(id s, SEL c, NSString *role) { return [NSString stringWithFormat:@"%.2f", [RBBusModel panForRole:role]]; }
static NSString *rbn_filePan(id s, SEL c, NSString *role) {      // pan read from the store FILE (fresh unarchive)
    return RBM_ON_MAIN(({ id root = rbm_root(); NSString *u = rbm_resolve(root, role); NSMutableDictionary *m = loadStoreFile(seqKeyOf(root)); id st = m[u][@"stack"];
        st ? [NSString stringWithFormat:@"file pan=%.2f level0=%.3f", rbn_panOf(st), rbm_levelAt(st, 0)] : @"not in file"; }));
}
static void rbn_install(Class meta) {
#ifdef ROLEBUS_TEST_ACCESSORS
    class_replaceMethod(meta, SEL_("rb_n_setPan:atSeconds:role:"), (IMP)rbn_setPanAt, "@@:dd@"); class_replaceMethod(meta, SEL_("rb_n_panAt:role:"), (IMP)rbn_panAt, "@@:d@"); class_replaceMethod(meta, SEL_("rb_n_clearPanKeys:"), (IMP)rbn_clearPanKeys, "@@:@");
    class_replaceMethod(meta, SEL_("rb_n_filePan:"), (IMP)rbn_filePan, "@@:@");
    class_replaceMethod(meta, SEL_("rb_n_setPan:role:"), (IMP)rbn_setPan, "@@:d@"); class_replaceMethod(meta, SEL_("rb_n_pan:"), (IMP)rbn_getPan, "@@:@"); class_replaceMethod(meta, SEL_("rb_n_add:kind:str:num:"), (IMP)rbn_add, "@@:@i@i"); class_replaceMethod(meta, SEL_("rb_n_probe:"), (IMP)rbn_probe, "@@:@");
#else
    (void)meta;
#endif
}
