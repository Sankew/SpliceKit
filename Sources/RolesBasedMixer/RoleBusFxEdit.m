// RoleBusFxEdit: "Edit..." for bus effects. #included LAST in RoleBus.m (uses rbm_*, rbx_fxList, RBBusModel).
// +[RBBusModel openEffectAt:forRole:]   bridge: rb_f_open:role: rb_f_info:role: rb_f_fxId: (see end of file)
// Facts are recorded in rolebus-plugin/WORK-NOTES.md.
static id rbf_timelineContext(void) {
    Class sm = objc_getClass("PESelectionManager"); id mgr = sm ? msg0((id)sm, "defaultSelectionManager") : nil;
    return msg0(mgr, "timelineContext");
}
static id rbf_effectAt(NSString *roleArg, NSUInteger i, NSString **err) {
    id root = rbm_root(); NSString *u = root ? rbm_resolve(root, roleArg) : nil; if (!u) { if (err) *err = @"no such role"; return nil; }
    id st = rbm_stack(root, u, NO, NULL); NSArray *fx = [msg0(st, "effects") copy];
    if (i >= fx.count) { if (err) *err = @"no effect at that index"; return nil; }
    return fx[i];
}

// ---------- parameters of an effect (generic rows) ----------
// -> @[ @{ch, name, kind:"d"|"b"|"e", min, max, value, strings} ]  (flattened channel folder; display-only channels skipped)
static void rbf_collect(id ch, NSMutableArray *out, int depth) {
    if (depth > 6 || !ch) return;
    if ([ch respondsToSelector:SEL_("children")]) { for (id k in [msg0(ch, "children") copy]) rbf_collect(k, out, depth + 1); return; }
    NSString *nm = str(msg0(ch, "name")); if (!nm.length) return;
    if ([nm isEqualToString:@"Display Select"] || [nm isEqualToString:@"View Select"] || [nm isEqualToString:@"Preset"]) return;      // Preset: setting the enum alone does not apply the preset values (measured), so it is not offered
    CMTime z = kCMTimeZero;
    if ([ch respondsToSelector:SEL_("curveDoubleValueAtTime:")]) {
        double mn = NAN, mx = NAN;
        if ([ch respondsToSelector:SEL_("minUIDoubleValue")] && [ch respondsToSelector:SEL_("maxUIDoubleValue")]) {
            mn = ((double(*)(id,SEL))objc_msgSend)(ch, SEL_("minUIDoubleValue"));
            mx = ((double(*)(id,SEL))objc_msgSend)(ch, SEL_("maxUIDoubleValue"));
        }
        if (!isfinite(mn) || !isfinite(mx) || !(mx > mn)) {
            mn = [ch respondsToSelector:SEL_("minCurveDoubleValue")] ? ((double(*)(id,SEL))objc_msgSend)(ch, SEL_("minCurveDoubleValue")) : NAN;
            mx = [ch respondsToSelector:SEL_("maxCurveDoubleValue")] ? ((double(*)(id,SEL))objc_msgSend)(ch, SEL_("maxCurveDoubleValue")) : NAN;
        }
        if (isfinite(mn) && isfinite(mx) && mx > mn) [out addObject:@{ @"ch": ch, @"name": nm, @"kind": @"d", @"min": @(mn), @"max": @(mx), @"value": @(((double(*)(id,SEL,CMTime))objc_msgSend)(ch, SEL_("curveDoubleValueAtTime:"), z)) }];
    } else if ([ch respondsToSelector:SEL_("curveBoolValueAtTime:")]) {
        [out addObject:@{ @"ch": ch, @"name": nm, @"kind": @"b", @"min": @0, @"max": @1, @"value": @(((BOOL(*)(id,SEL,CMTime))objc_msgSend)(ch, SEL_("curveBoolValueAtTime:"), z)) }];
    } else if ([ch respondsToSelector:SEL_("intValueAtTime:")]) {
        id strs = msg0(ch, "strings"); NSArray *sa = [strs isKindOfClass:[NSArray class]] ? strs : @[];
        if (sa.count > 1) [out addObject:@{ @"ch": ch, @"name": nm, @"kind": @"e", @"min": @0, @"max": @(sa.count - 1), @"value": @(((int(*)(id,SEL,CMTime))objc_msgSend)(ch, SEL_("intValueAtTime:"), z)), @"strings": sa }];
    }
}
static NSArray *rbf_params(id fx) { NSMutableArray *o = [NSMutableArray array]; rbf_collect(msg0(fx, "channelFolder"), o, 0); return o; }

// ---------- change tracking: one undo step + save + rebuild per editing burst ----------
static uint64_t rbf_fnv(NSData *d) { uint64_t h = 1469598103934665603ULL; const uint8_t *b = d.bytes; for (NSUInteger i = 0; i < d.length; i++) { h ^= b[i]; h *= 1099511628211ULL; } return h; }
static NSMutableDictionary *gFxSnap;       // uuid -> archive before the current burst
static NSMutableDictionary *gFxHash;       // uuid -> NSNumber hash of the last seen archive (only for roles with an open editor window)
static NSMutableDictionary *gFxLast;       // uuid -> CFAbsoluteTime of the last change
static BOOL rb_editingStore(NSString *key) {
    return [gUndoEditingKey isEqual:key] || (gEditDepth && [gEditKey isEqual:key]) ||
        (gFxLast.count && [seqKeyOf(rbm_root()) isEqual:key]);
}
static NSMutableSet *gFxWindowRoles;       // uuids with an effect window opened by us
static NSMutableSet *gFxCustomRoles;       // uuids edited via custom mixer controls (need plugin undo even on shown clips)
static long gFxCommits, gFxPolls; static NSString *gFxNote = @"-";
static void rbf_closeEffectWindow(id fx);
// A role UUID can exist in many projects. Drop delayed UI bookkeeping on a
// switch so an old editor can never register an undo on the new project.
static void rbf_bindProject(void) {
    static __weak id owner;
    id root = rbm_root();
    if (owner && owner == root) return;
    owner = root;
    [gFxSnap removeAllObjects]; [gFxHash removeAllObjects]; [gFxLast removeAllObjects];
    [gFxWindowRoles removeAllObjects]; [gFxCustomRoles removeAllObjects];
}

@interface RBFxWatch : NSObject { NSTimer *_t; }
+ (instancetype)shared; - (void)start; - (void)tick:(NSTimer *)t;
@end
static void rbw_tintForEffect(id fx);
static void rbf_noteChanged(NSString *uuid) { if (!gFxLast) gFxLast = [NSMutableDictionary dictionary]; gFxLast[uuid] = @(CFAbsoluteTimeGetCurrent()); [[RBFxWatch shared] start]; }
static void rbf_snapIfNone(NSString *uuid) {
    rbf_bindProject();
    if (!gFxSnap) gFxSnap = [NSMutableDictionary dictionary];
    if (gFxSnap[uuid]) return; id root = rbm_root(); id st = rbm_stack(root, uuid, NO, NULL); NSData *d = archive(st); if (d) gFxSnap[uuid] = d;
}
static BOOL rbf_windowOpenFor(id st) {
    Class ec = objc_getClass("FFAudioEffectEditorWindowController"); if (!ec) return NO;
    for (id fx in [msg0(st, "effects") copy]) if (((id(*)(id,SEL,id))objc_msgSend)((id)ec, SEL_("windowControllerForEffect:"), fx)) return YES;
    return NO;
}
static BOOL rbf_fxOn(id fx) { return [fx respondsToSelector:SEL_("enabled")] ? bool0(fx, "enabled") : bool0(fx, "isEnabled"); }
static void rbf_commit(NSString *uuid) {
    rbf_bindProject();
    id root = rbm_root(); id st = rbm_stack(root, uuid, NO, NULL); NSData *before = gFxSnap[uuid]; NSData *now = archive(st);
    [gFxLast removeObjectForKey:uuid];
    if (!st || !before || !now) return;
    if (rbf_fnv(before) == rbf_fnv(now)) { gFxNote = @"commit skipped: no net change"; return; }
    NSString *failure = nil;
    BOOL isClip = NO; rbm_stack(root, uuid, NO, &isClip);
    // v604 (2026-11-23): an edit in the effect window changes the RUNNING audio unit directly, so a parameter-only change needs no
    // stream rebuild. The rebuild (seek +0.05 s while playing) made FCP build two root streams in a big project (a long test project) and, with a
    // soloed subrole and busses hidden, playback went silent and all meters stopped (Brian). Rebuild only when the effect list,
    // an effect's on/off or the bus level changed.
    BOOL paramOnly = NO;
    @try {
        id old = unarchive(before);
        NSArray *a = [msg0(old, "effects") copy], *b = [msg0(st, "effects") copy]; paramOnly = old && a.count == b.count;
        for (NSUInteger i = 0; paramOnly && i < a.count; i++)
            paramOnly = [str(msg0(a[i], "effectID")) isEqual:str(msg0(b[i], "effectID"))] && rbf_fxOn(a[i]) == rbf_fxOn(b[i]);   // 2026-12-06: audio unit effects answer "enabled", not "isEnabled" (bypass in the window counted as parameter-only, no rebuild)
        if (paramOnly) { NSData *la = archive(msg0(rbm_levelCh(old), "channelState")), *lb = archive(msg0(rbm_levelCh(st), "channelState")); paramOnly = la && lb && [la isEqual:lb]; }
    } @catch (id e) { paramOnly = NO; }
    if (!isClip) paramOnly = NO; // Hidden playback uses a private stack for the life of the graph.
    gRBSkipRebuild = paramOnly;
    if (paramOnly) rb_log(@"fx commit: parameter-only change on %@, no stream rebuild", rbm_nameOf(root, uuid));
    BOOL customEdit = [gFxCustomRoles containsObject:uuid];
    [gFxCustomRoles removeObject:uuid];
    @try {
    if (isClip && !customEdit) rbm_afterChange(@[uuid], @"effects (clip, FCP's own undo)");   // v587: a shown mix clip's stack is FCP's model; FCP records the native AU editor's undo itself
    else failure = rbm_commit(@{ uuid: before }, @"Edit Bus Effect", @"effects");            // undo step + save + rebuild + notification
    } @finally { gRBSkipRebuild = NO; }
    if (failure) { gFxNote = failure; rbf_rebaseline(uuid); return; }
    gFxCommits++; gFxNote = [NSString stringWithFormat:@"committed %@", rbm_nameOf(root, uuid)];
    if (rbf_windowOpenFor(st)) { gFxSnap[uuid] = now; gFxHash[uuid] = @(rbf_fnv(now)); } else { [gFxSnap removeObjectForKey:uuid]; [gFxHash removeObjectForKey:uuid]; [gFxWindowRoles removeObject:uuid]; }
}
static BOOL gFxWatchOff;   // v624 test switch: pause the effect-window watcher (rb_f_watchOff:)
@implementation RBFxWatch
+ (instancetype)shared { static RBFxWatch *s; static dispatch_once_t o; dispatch_once(&o, ^{ s = [RBFxWatch new]; }); return s; }
- (void)start { if (!_t) { _t = [NSTimer timerWithTimeInterval:0.2 target:self selector:@selector(tick:) userInfo:nil repeats:YES]; [[NSRunLoop mainRunLoop] addTimer:_t forMode:NSRunLoopCommonModes]; } }
- (void)tick:(NSTimer *)t {
    @try {
        if (!gEnabled || gFxWatchOff) return;
        rbf_bindProject();
        id root = rbm_root(); gFxPolls++;
        for (NSString *u in [gFxWindowRoles copy]) {                                    // window open: parameters change through the AU view, watch the archive
            id st = rbm_stack(root, u, NO, NULL); if (!st) { [gFxWindowRoles removeObject:u]; continue; }
            if (!rbf_windowOpenFor(st)) { if (!gFxLast[u]) { [gFxWindowRoles removeObject:u]; [gFxSnap removeObjectForKey:u]; [gFxHash removeObjectForKey:u]; } continue; }
            NSData *d = archive(st); if (!d) continue; NSNumber *h = @(rbf_fnv(d));
            if (gFxHash[u] && ![gFxHash[u] isEqual:h]) rbf_noteChanged(u);
            gFxHash[u] = h;
        }
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        for (NSString *u in [gFxLast allKeys]) if (now - [gFxLast[u] doubleValue] >= 0.3) rbf_commit(u);
        if (!gFxWindowRoles.count && !gFxLast.count) { [_t invalidate]; _t = nil; }
    } @catch (id e) { rb_log(@"fx watch exception %@", e); }
}
@end
// v632: called from rbm_restore after an in-place undo/redo: the restored state is the new baseline, not a user edit
static void rbf_rebaseline(NSString *uuid) {
    @try { if (!uuid || ![gFxWindowRoles containsObject:uuid]) return; id root = rbm_root(); id st = rbm_stack(root, uuid, NO, NULL); NSData *d = archive(st);
        [gFxLast removeObjectForKey:uuid]; if (d) { gFxSnap[uuid] = d; gFxHash[uuid] = @(rbf_fnv(d)); } } @catch (id e) {}
}
// called from rbm_restore (undo/redo replaces the stack object): editor windows still hold the old effects
static void rbf_closeEditorsFor(NSString *uuid) {
    @try { id root = rbm_root(); id st = rbm_stack(root, uuid, NO, NULL); for (id fx in [msg0(st, "effects") copy]) rbf_closeEffectWindow(fx); [gFxWindowRoles removeObject:uuid]; [gFxSnap removeObjectForKey:uuid]; [gFxHash removeObjectForKey:uuid]; [gFxLast removeObjectForKey:uuid]; } @catch (id e) {}
}
static void rbf_closeEffectWindow(id fx) {
    Class ec = objc_getClass("FFAudioEffectEditorWindowController"); if (!ec || !fx) return;
    id wc = ((id(*)(id,SEL,id))objc_msgSend)((id)ec, SEL_("windowControllerForEffect:"), fx);
    if (wc) @try { ((void(*)(id,SEL))objc_msgSend)(wc, SEL_("closeWindow")); } @catch (id e) {}
}
@implementation RBBusModel (FxEdit)
+ (NSString *)openEffectAt:(NSUInteger)i forRole:(NSString *)role {
    return RBM_ON_MAIN(({
        NSString *err = nil; id fx = rbf_effectAt(role, i, &err); NSString *r;
        if (!fx) r = [@"ERR " stringByAppendingString:err ?: @"?"];
        else {
            Class ec = objc_getClass("FFAudioEffectEditorWindowController"); id ctx = rbf_timelineContext();
            if (!ec || !ctx) r = [NSString stringWithFormat:@"ERR editor class=%d context=%d", ec != nil, ctx != nil];
            else { @try {
                ((void(*)(id,SEL,id,id))objc_msgSend)((id)ec, SEL_("showWindowControllerForEffect:context:"), fx, ctx);
                id wc = ((id(*)(id,SEL,id))objc_msgSend)((id)ec, SEL_("windowControllerForEffect:"), fx);
                if (wc) {
                    id root = rbm_root(); NSString *u = rbm_resolve(root, role);
                    if (!gFxWindowRoles) gFxWindowRoles = [NSMutableSet set]; if (!gFxHash) gFxHash = [NSMutableDictionary dictionary];
                    if (u) { rbf_snapIfNone(u); [gFxWindowRoles addObject:u]; id st = rbm_stack(root, u, NO, NULL); NSData *d = archive(st); if (d) gFxHash[u] = @(rbf_fnv(d)); [[RBFxWatch shared] start]; }
                    rbw_tintForEffect(fx);   // v222: role-coloured title bar + "<Role> Role Mix — <Effect>"
                    r = [NSString stringWithFormat:@"opened wc=%@ window=%@ generic=%d", [wc class], msg0(msg0(wc, "window"), "title"), (int)bool0(wc, "isGeneric")];
                } else r = @"no-window: this effect has no editor window";
            } @catch (id e) { r = [NSString stringWithFormat:@"ERR exception %@", e]; } }
        }
        r; }));
}
@end
static NSString *f_watchOff(id s, SEL c, BOOL off) { gFxWatchOff = off; rb_log(@"fx watch %@", off ? @"PAUSED" : @"on"); return off ? @"paused" : @"on"; }
static NSString *f_open(id s, SEL c, int i, NSString *role) { return [RBBusModel openEffectAt:(NSUInteger)i forRole:role]; }
static NSString *f_fxId(id s, SEL c, NSString *sub) {
    return RBM_ON_MAIN(({ NSMutableString *o = [NSMutableString string];
        for (NSDictionary *e in rbx_fxList()) if ([[e[@"name"] lowercaseString] containsString:[sub lowercaseString]]) [o appendFormat:@"%@ | %@ | %@ (%@)\n", e[@"name"], e[@"cat"], e[@"id"], [e[@"id"] class]];
        o.length ? o : @"none"; }));
}
static NSString *f_info(id s, SEL c, int i, NSString *role) {
    return RBM_ON_MAIN(({ NSString *err = nil; id fx = rbf_effectAt(role, (NSUInteger)i, &err); NSMutableString *o = [NSMutableString string];
        if (!fx) [o appendString:err ?: @"?"];
        else {
            id st = msg0(fx, "effectStack");
            [o appendFormat:@"effect %@ id=%@ name=%@ owner(effectStack)=%@ delegate=%@\n", [fx class], msg0(fx, "effectID"), msg0(fx, "displayName"), st ? [st class] : nil, [msg0(fx, "channelChangeDelegate") class]];
            id folder = msg0(fx, "channelFolder"); [o appendFormat:@"folder=%@ loaded=%d\n", [folder class], (int)bool0(fx, "channelFolderIsLoaded")];
        }
        o; }));
}
static void rbf_dump(id ch, int d, NSMutableString *o) {
    if (d > 6) return;
    NSString *cn = NSStringFromClass([ch class]);
    [o appendFormat:@"%*s%@ '%@' id=%u", d * 2, "", cn, msg0(ch, "name"), (unsigned)((unsigned(*)(id,SEL))objc_msgSend)(ch, SEL_("channelID"))];
    if ([ch respondsToSelector:SEL_("curveDoubleValueAtTime:")]) [o appendFormat:@" v=%.4f min=%.3f max=%.3f minUI=%.3f maxUI=%.3f def=%.3f", ((double(*)(id,SEL,CMTime))objc_msgSend)(ch, SEL_("curveDoubleValueAtTime:"), kCMTimeZero),
        [ch respondsToSelector:SEL_("minCurveDoubleValue")] ? ((double(*)(id,SEL))objc_msgSend)(ch, SEL_("minCurveDoubleValue")) : NAN, [ch respondsToSelector:SEL_("maxCurveDoubleValue")] ? ((double(*)(id,SEL))objc_msgSend)(ch, SEL_("maxCurveDoubleValue")) : NAN,
        [ch respondsToSelector:SEL_("minUIDoubleValue")] ? ((double(*)(id,SEL))objc_msgSend)(ch, SEL_("minUIDoubleValue")) : NAN, [ch respondsToSelector:SEL_("maxUIDoubleValue")] ? ((double(*)(id,SEL))objc_msgSend)(ch, SEL_("maxUIDoubleValue")) : NAN, [ch respondsToSelector:SEL_("defaultCurveDoubleValue")] ? ((double(*)(id,SEL))objc_msgSend)(ch, SEL_("defaultCurveDoubleValue")) : NAN];
    [o appendString:@"\n"];
    if ([ch respondsToSelector:SEL_("children")]) for (id k in [msg0(ch, "children") copy]) rbf_dump(k, d + 1, o);
}
static NSString *f_chans(id s, SEL c, int i, NSString *role) {
    return RBM_ON_MAIN(({ NSString *err = nil; id fx = rbf_effectAt(role, (NSUInteger)i, &err); NSMutableString *o = [NSMutableString string];
        if (!fx) [o appendString:err ?: @"?"]; else rbf_dump(msg0(fx, "channelFolder"), 0, o);
        o; }));
}
// v636 probe (2026-11-28, a speaker: window edits never reach playback): compare the window's AudioUnit with the effect's
// active master unit. rebind: make the window drop and reload its unit (it then binds to the effect's current master unit).
static NSString *f_auCheck(id s, SEL c, int i, NSString *role) {
    return RBM_ON_MAIN(({ NSString *err = nil; id fx = rbf_effectAt(role, (NSUInteger)i, &err); NSMutableString *o = [NSMutableString string];
        Class ec = objc_getClass("FFAudioEffectEditorWindowController"); id wc = fx ? ((id(*)(id,SEL,id))objc_msgSend)((id)ec, SEL_("windowControllerForEffect:"), fx) : nil;
        AudioUnit wau = wc ? ((AudioUnit(*)(id,SEL))objc_msgSend)(wc, SEL_("audioUnit")) : NULL;
        id mu = fx && [fx respondsToSelector:SEL_("activeMasterUnit")] ? msg0(fx, "activeMasterUnit") : nil;
        AudioUnit mau = mu && [mu respondsToSelector:SEL_("audioUnit")] ? ((AudioUnit(*)(id,SEL))objc_msgSend)(mu, SEL_("audioUnit")) : NULL;
        [o appendFormat:@"fx=%p window=%p windowAU=%p masterUnit=%@ masterAU=%p same=%d", fx, wc, wau, mu, mau, wau && wau == mau];
        o; }));
}
static NSString *f_rebind(id s, SEL c, int i, NSString *role) {
    return RBM_ON_MAIN(({ NSString *err = nil; id fx = rbf_effectAt(role, (NSUInteger)i, &err); NSString *r = @"no window";
        Class ec = objc_getClass("FFAudioEffectEditorWindowController"); id wc = fx ? ((id(*)(id,SEL,id))objc_msgSend)((id)ec, SEL_("windowControllerForEffect:"), fx) : nil;
        if (wc) { @try { ((void(*)(id,SEL))objc_msgSend)(wc, SEL_("unloadAudioUnit")); ((void(*)(id,SEL))objc_msgSend)(wc, SEL_("loadAudioUnit")); r = @"reloaded"; } @catch (id e) { r = [NSString stringWithFormat:@"exception %@", e]; } }
        r; }));
}
// v638 helper: save a bus's whole stack (effects + settings + level) and put it back later (used to re-create a speaker' mix 2026-11-28)
static NSMutableDictionary *gStackKeep;
static NSString *f_keepSave(id s, SEL c, NSString *role, NSString *path) {
    return RBM_ON_MAIN(({ id root = rbm_root(); NSString *u = rbm_resolve(root, role); BOOL isClip = NO; id st = u ? rbm_stack(root, u, NO, &isClip) : nil; NSData *d = st ? archive(st) : nil; NSString *r = @"no stack";
        if (d) { if (!gStackKeep) gStackKeep = [NSMutableDictionary dictionary]; gStackKeep[u] = d; BOOL w = path.length ? [d writeToFile:path atomically:YES] : NO; r = [NSString stringWithFormat:@"kept %lu bytes uid=%@ clip=%d effects=%lu file=%d", (unsigned long)d.length, u, isClip, (unsigned long)[msg0(st, "effects") count], w]; }
        r; }));
}
static NSString *f_keepApply(id s, SEL c, NSString *role) {
    return RBM_ON_MAIN(({ id root = rbm_root(); NSString *u = rbm_resolve(root, role); NSData *d = u ? gStackKeep[u] : nil; NSString *r = @"nothing kept";
        if (d) { BOOL isClip = NO; id cur = rbm_stack(root, u, NO, &isClip); NSData *before = cur ? archive(cur) : nil;
            if (before) { rbm_restore(root, u, d); rbm_commit(@{ u: before }, @"Restore Bus", @"effects"); }
            id st = rbm_stack(root, u, NO, &isClip); r = [NSString stringWithFormat:@"applied to uid=%@ clip=%d effects=%lu", u, isClip, (unsigned long)[msg0(st, "effects") count]]; }
        r; }));
}
// test helper: set an AU parameter through the window's own AudioUnit with listener notification (what a UI move does)
static NSString *f_auSet(id s, SEL c, int pidx, double v, int i, NSString *role) {
    return RBM_ON_MAIN(({ NSString *err = nil; id fx = rbf_effectAt(role, (NSUInteger)i, &err); NSString *r;
        Class ec = objc_getClass("FFAudioEffectEditorWindowController"); id wc = fx ? ((id(*)(id,SEL,id))objc_msgSend)((id)ec, SEL_("windowControllerForEffect:"), fx) : nil;
        AudioUnit au = wc ? ((AudioUnit(*)(id,SEL))objc_msgSend)(wc, SEL_("audioUnit")) : NULL;
        if (!au) r = @"no AudioUnit (window not open?)";
        else {
            UInt32 sz = 0; OSStatus stInfo = AudioUnitGetPropertyInfo(au, kAudioUnitProperty_ParameterList, kAudioUnitScope_Global, 0, &sz, NULL);
            UInt32 n = (stInfo == noErr) ? (sz / sizeof(AudioUnitParameterID)) : 0; AudioUnitParameterID ids[256]; if (n > 256) n = 256; sz = n * sizeof(AudioUnitParameterID);
            OSStatus stGet = n ? AudioUnitGetProperty(au, kAudioUnitProperty_ParameterList, kAudioUnitScope_Global, 0, ids, &sz) : noErr;
            if (stGet != noErr) n = 0; else { n = sz / sizeof(AudioUnitParameterID); if (n > 256) n = 256; }
            if (pidx < 0) { NSMutableString *m = [NSMutableString stringWithFormat:@"%u params:", n]; for (UInt32 k = 0; k < n; k++) { AudioUnitParameterInfo inf; UInt32 isz = sizeof(inf); AudioUnitGetProperty(au, kAudioUnitProperty_ParameterInfo, kAudioUnitScope_Global, ids[k], &inf, &isz); [m appendFormat:@" [%u]%u=%s(%.1f..%.1f)", k, ids[k], inf.name, inf.minValue, inf.maxValue]; } r = m; }
            else if ((UInt32)pidx >= n) { r = [NSString stringWithFormat:@"ERR parameter index %d out of range (0..%u)", pidx, n]; }
            else { AudioUnitParameter p = { au, ids[pidx], kAudioUnitScope_Global, 0 }; OSStatus e = AUParameterSet(NULL, NULL, &p, (AudioUnitParameterValue)v, 0); r = [NSString stringWithFormat:@"AUParameterSet id=%u v=%g err=%d", ids[pidx], v, (int)e]; }
        }
        r; }));
}
static NSString *f_hash(id s, SEL c, NSString *role) {
    return RBM_ON_MAIN(({ id root = rbm_root(); NSString *u = rbm_resolve(root, role); id st = u ? rbm_stack(root, u, NO, NULL) : nil; NSData *d = archive(st);
        [NSString stringWithFormat:@"archive len=%lu hash=%lx", (unsigned long)d.length, (unsigned long)d.hash]; }));
}
static int gRBPresetMode = 0;   // v184: 0 = presetChannel + presetChanged: (the only variant that changes the sound; 1/2 = _setActivePart, wrong)
static NSString *f_presetMode(id s, SEL c, int m) { gRBPresetMode = m; return @"ok"; }
@implementation RBBusModel (FxParams)
+ (NSArray *)paramsOfEffectAt:(NSUInteger)i forRole:(NSString *)role {      // @[ @{name, kind, min, max, value, strings} ] (no channel objects)
    __block NSArray *out = @[]; void (^b)(void) = ^{ NSString *err = nil; id fx = rbf_effectAt(role, i, &err); if (!fx) return;
        NSMutableArray *a = [NSMutableArray array]; for (NSDictionary *d in rbf_params(fx)) { NSMutableDictionary *m = [d mutableCopy]; [m removeObjectForKey:@"ch"]; [a addObject:m]; } out = a; };
    if ([NSThread isMainThread]) b(); else dispatch_sync(dispatch_get_main_queue(), b); return out;
}
+ (NSDictionary *)presetsOfEffectAt:(NSUInteger)i forRole:(NSString *)role {      // FFEffectBundleInternalBundle presetNames / activePresetIndex
    __block NSDictionary *out = nil; void (^b)(void) = ^{ NSString *err = nil; id fx = rbf_effectAt(role, i, &err); if (!fx || ![fx respondsToSelector:SEL_("presetNames")]) return;
        @try { id nm = msg0(fx, "presetNames"); if (![nm isKindOfClass:[NSArray class]] || [nm count] < 2) return; id pch = [fx respondsToSelector:SEL_("presetChannel")] ? msg0(fx, "presetChannel") : nil; int a = pch ? ((int(*)(id,SEL))objc_msgSend)(pch, SEL_("intValue")) : ([fx respondsToSelector:SEL_("activePresetIndex")] ? ((int(*)(id,SEL))objc_msgSend)(fx, SEL_("activePresetIndex")) : 0); out = @{ @"names": nm, @"active": @(a) }; } @catch (id e) {} };
    if ([NSThread isMainThread]) b(); else dispatch_sync(dispatch_get_main_queue(), b); return out;
}
+ (NSString *)setPreset:(NSInteger)idx effectAt:(NSUInteger)i forRole:(NSString *)role {
    return RBM_ON_MAIN(({ NSString *err = nil; id fx = rbf_effectAt(role, i, &err); id root = rbm_root(); NSString *u = rbm_resolve(root, role); NSString *r;
        if (!fx || !u || ![fx respondsToSelector:SEL_("setActivePresetIndex:")]) r = @"ERR no presets";
        else { rbf_snapIfNone(u); @try { id pc = [fx respondsToSelector:SEL_("presetChannel")] ? msg0(fx, "presetChannel") : nil;     // v182: the preset popup of the inspector = the bundle's preset channel + active part
            if (pc && [fx respondsToSelector:SEL_("_setActivePart:initialize:notify:")]) { NSArray *parts = msg0(fx, "availableBundleParts"); ((void(*)(id,SEL,int))objc_msgSend)(pc, SEL_("setIntValue:"), (int)idx); if (gRBPresetMode == 0) ((void(*)(id,SEL,id))objc_msgSend)(fx, SEL_("presetChanged:"), pc); else if (idx >= 0 && (NSUInteger)idx < parts.count) ((void(*)(id,SEL,id,BOOL,BOOL))objc_msgSend)(fx, SEL_("_setActivePart:initialize:notify:"), parts[idx], gRBPresetMode == 2, YES); }
            else ((void(*)(id,SEL,int))objc_msgSend)(fx, SEL_("setActivePresetIndex:"), (int)idx);
            if (!gFxCustomRoles) gFxCustomRoles = [NSMutableSet set];
            [gFxCustomRoles addObject:u];
            rbf_noteChanged(u); r = @"ok"; } @catch (id e) { r = [NSString stringWithFormat:@"ERR exception %@", e]; } }
        r; }));
}
+ (NSString *)setParam:(NSString *)name toValue:(double)v0 effectAt:(NSUInteger)i forRole:(NSString *)role {
    if (!isfinite(v0)) { rb_log(@"setParam: non-finite value skipped (%@)", name); return @"ERR non-finite value skipped"; }
    return RBM_ON_MAIN(({ NSString *err = nil; id fx = rbf_effectAt(role, i, &err); id root = rbm_root(); NSString *u = rbm_resolve(root, role); NSString *r = nil; double v = v0;
        if (!fx || !u) r = [@"ERR " stringByAppendingString:err ?: @"no role"];
        else { id ch = nil; NSString *kind = nil; for (NSDictionary *d in rbf_params(fx)) if ([d[@"name"] isEqualToString:name]) { ch = d[@"ch"]; kind = d[@"kind"]; }
            if (!ch) r = @"ERR no such parameter";
            else { rbf_snapIfNone(u); CMTime z = kCMTimeZero;
                @try {
                    if ([kind isEqual:@"d"]) { double mn = ((double(*)(id,SEL))objc_msgSend)(ch, SEL_("minCurveDoubleValue")), mx = ((double(*)(id,SEL))objc_msgSend)(ch, SEL_("maxCurveDoubleValue")); if (mx > mn) v = MAX(mn, MIN(mx, v));
                        ((void(*)(id,SEL,double))objc_msgSend)(ch, SEL_("setInitialCurveDoubleValue:"), v);
                        if (fabs(((double(*)(id,SEL,CMTime))objc_msgSend)(ch, SEL_("curveDoubleValueAtTime:"), z) - v) > 1e-6) ((void(*)(id,SEL,double,CMTime,unsigned))objc_msgSend)(ch, SEL_("setCurveDoubleValue:atTime:options:"), v, z, 0u); }
                    else if ([kind isEqual:@"b"]) ((void(*)(id,SEL,BOOL,CMTime,unsigned))objc_msgSend)(ch, SEL_("setCurveBoolValue:atTime:options:"), v > 0.5, z, 0u);
                    else ((void(*)(id,SEL,int))objc_msgSend)(ch, SEL_("setIntValue:"), (int)lround(v));
                    if (!gFxCustomRoles) gFxCustomRoles = [NSMutableSet set];
                    [gFxCustomRoles addObject:u];
                    rbf_noteChanged(u); r = @"ok";
                } @catch (id e) { r = [NSString stringWithFormat:@"ERR exception %@", e]; } } }
        r; }));
}
@end
static NSString *f_presets(id s, SEL c, int i, NSString *role) { return [[RBBusModel presetsOfEffectAt:(NSUInteger)i forRole:role] description] ?: @"none"; }
static NSString *f_setPreset(id s, SEL c, int idx, int i, NSString *role) { return [RBBusModel setPreset:idx effectAt:(NSUInteger)i forRole:role]; }
static NSString *f_setParam(id s, SEL c, NSString *name, double v, int i, NSString *role) { return [RBBusModel setParam:name toValue:v effectAt:(NSUInteger)i forRole:role]; }
static NSString *f_status(id s, SEL c) { return RBM_ON_MAIN(([NSString stringWithFormat:@"windowRoles=%@ pending=%@ commits=%ld polls=%ld snaps=%lu note=%@", gFxWindowRoles, gFxLast, gFxCommits, gFxPolls, (unsigned long)gFxSnap.count, gFxNote])); }
static NSString *f_fileChans(id s, SEL c, int i, NSString *role) {          // read the store file fresh from disk, unarchive, dump the effect's channels
    return RBM_ON_MAIN(({ id root = rbm_root(); NSString *u = rbm_resolve(root, role); NSMutableDictionary *m = loadStoreFile(seqKeyOf(root)); NSMutableString *o = [NSMutableString string];
        id st = m[u][@"stack"]; NSArray *fx = [msg0(st, "effects") copy];
        if ((NSUInteger)i >= fx.count) [o appendString:@"not in file"]; else for (NSDictionary *d in rbf_params(fx[i])) [o appendFormat:@"%@=%.3f\n", d[@"name"], [d[@"value"] doubleValue]];
        o; }));
}
static NSString *f_keyParam(id s, SEL c, NSString *name, double v, double t, int i, NSString *role) {      // test: one keyframe on an effect parameter at project time t (seconds)
    if (!isfinite(v) || !isfinite(t)) return @"ERR non-finite";
    return RBM_ON_MAIN(({ NSString *err = nil; id fx = rbf_effectAt(role, (NSUInteger)i, &err); id root = rbm_root(); NSString *u = rbm_resolve(root, role); NSString *r = nil;
        if (!fx || !u) r = [@"ERR " stringByAppendingString:err ?: @"no role"];
        else { id ch = nil; for (NSDictionary *d in rbf_params(fx)) if ([d[@"name"] isEqualToString:name] && [d[@"kind"] isEqual:@"d"]) ch = d[@"ch"];
            if (!ch) r = @"ERR no such numeric parameter";
            else { rbf_snapIfNone(u); @try { ((void(*)(id,SEL,double,CMTime,unsigned))objc_msgSend)(ch, SEL_("setCurveDoubleValue:atTime:options:"), v, CMTimeMakeWithSeconds(t, 24000), 1u);
                if (!gFxCustomRoles) gFxCustomRoles = [NSMutableSet set];
                [gFxCustomRoles addObject:u];
                rbf_noteChanged(u); r = [NSString stringWithFormat:@"ok %@=%.3f at %.3f s", name, ((double(*)(id,SEL,CMTime))objc_msgSend)(ch, SEL_("curveDoubleValueAtTime:"), CMTimeMakeWithSeconds(t, 24000)), t]; }
                @catch (id e) { r = [NSString stringWithFormat:@"ERR exception %@", e]; } } }
        r; }));
}
#ifdef ROLEBUS_TEST_ACCESSORS
static void rbf_install(Class meta) {
#define M(sel, fn, enc) class_replaceMethod(meta, SEL_(sel), (IMP)fn, enc)
    M("rb_f_presetMode:", f_presetMode, "@@:i"); M("rb_f_keyParam:value:at:index:role:", f_keyParam, "@@:@ddi@"); M("rb_f_presets:role:", f_presets, "@@:i@"); M("rb_f_setPreset:index:role:", f_setPreset, "@@:ii@");
    M("rb_f_open:role:", f_open, "@@:i@"); M("rb_f_watchOff:", f_watchOff, "@@:B"); M("rb_f_fxId:", f_fxId, "@@:@"); M("rb_f_info:role:", f_info, "@@:i@"); M("rb_f_chans:role:", f_chans, "@@:i@"); M("rb_f_hash:", f_hash, "@@:@"); M("rb_f_setParam:value:index:role:", f_setParam, "@@:@di@"); M("rb_f_status", f_status, "@@:"); M("rb_f_fileChans:role:", f_fileChans, "@@:i@"); M("rb_f_auSet:value:index:role:", f_auSet, "@@:idi@"); M("rb_f_auCheck:role:", f_auCheck, "@@:i@"); M("rb_f_keepSave:path:", f_keepSave, "@@:@@"); M("rb_f_keepApply:", f_keepApply, "@@:@"); M("rb_f_rebind:role:", f_rebind, "@@:i@");
#undef M
}
#else
static void rbf_install(Class meta) { (void)meta; }
#endif
