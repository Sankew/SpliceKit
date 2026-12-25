// RoleBusTrace (v260): READ-ONLY, NARROW call logger for the trim / slip / slide / roll / drag paths. OFF by default.
// Safe design (v259 hung FCP by wrapping the event dispatcher through _objc_msgForward):
//  - direct IMP replacement with ONE register-forwarding trampoline (arm64: ids, ints, BOOLs, pointers and >16-byte structs
//    travel in x0..x7, so up to 6 arguments are forwarded unchanged); methods with float/double args, small structs,
//    struct/float returns, unions, bitfields or more than 6 arguments are skipped;
//  - no _objc_msgForward, no forwardInvocation, no backtrace: the caller is ONE dladdr lookup of the return address;
//  - thread-local re-entrancy guard, global cap of 3000 lines, first 15 calls per class|selector then every 30th;
//  - never wraps a class that implements methodSignatureForSelector:/forwardInvocation: itself.
// Switch: +rb_g_traceTrim:(BOOL) (does not block, no dispatch to main); status: +rb_g_traceStatus.
#include <pthread.h>
#ifdef ROLEBUS_TEST_ACCESSORS
static BOOL gTrOn, gTrInstalled; static NSMutableDictionary *gTrCount; static long gTrLines, gTrWrapped; static NSMutableArray *gTrReport;
static pthread_key_t gTrKey; static pthread_once_t gTrKeyOnce = PTHREAD_ONCE_INIT; static void rbt_mkKey(void) { pthread_key_create(&gTrKey, NULL); }
static NSString *rbt_argInfo(id x) {
    if (!x) return @"nil";
    if ([x isKindOfClass:[NSArray class]] || [x isKindOfClass:[NSSet class]] || [x isKindOfClass:[NSOrderedSet class]]) {
        int m = 0, n = 0; for (id k in x) { if (rbg_mixElem(k)) m++; else n++; }
        return [NSString stringWithFormat:@"%@[%d mix,%d other]", NSStringFromClass([x class]), m, n]; }
    NSString *nm = @""; if ([x respondsToSelector:SEL_("displayName")]) nm = str(msg0(x, "displayName")) ?: @"";
    return [NSString stringWithFormat:@"%@%@%@", NSStringFromClass([x class]), rbg_mixElem(x) ? @" MIX" : @"", nm.length ? [NSString stringWithFormat:@" '%@'", nm] : @""];
}
static NSString *rbt_where(void *addr) {
    Dl_info di; if (!dladdr(addr, &di)) return @"?"; const char *img = di.dli_fname ? strrchr(di.dli_fname, '/') : NULL; img = img ? img + 1 : (di.dli_fname ?: "?");
    return di.dli_sname ? [NSString stringWithFormat:@"%s+%ld (%s)", di.dli_sname, (long)((char *)addr - (char *)di.dli_saddr), img] : [NSString stringWithFormat:@"%s+0x%lx", img, (unsigned long)((char *)addr - (char *)di.dli_fbase)];
}
static void rbt_log(id self, SEL s, const char *enc, uintptr_t *a, void *ret) {
    NSString *key = [NSString stringWithFormat:@"%s|%@", class_getName(object_getClass(self)), NSStringFromSelector(s)]; long n;
    @synchronized (gTrCount) { n = [gTrCount[key] longValue] + 1; gTrCount[key] = @(n); if (gTrLines >= 3000) return; if (n > 15 && n % 30) return; gTrLines++; }
    NSMutableString *o = [NSMutableString string]; NSMethodSignature *sig = nil; @try { sig = [NSMethodSignature signatureWithObjCTypes:enc]; } @catch (id e) {}
    for (NSUInteger i = 2; sig && i < sig.numberOfArguments && i < 8; i++) { const char *t = [sig getArgumentTypeAtIndex:i]; uintptr_t v = a[i - 2];
        if (t[0] == '@') [o appendFormat:@"%lu:%@ ", (unsigned long)i - 2, rbt_argInfo((__bridge id)(void *)v)];
        else if (t[0] == 'B' || t[0] == 'c') [o appendFormat:@"%lu=%d ", (unsigned long)i - 2, (int)(v & 0xff)];
        else if (t[0] == 'i' || t[0] == 'I') [o appendFormat:@"%lu=%d ", (unsigned long)i - 2, (int)(v & 0xffffffff)];
        else if (t[0] == 'q' || t[0] == 'Q' || t[0] == 'l') [o appendFormat:@"%lu=%ld ", (unsigned long)i - 2, (long)v];
        else if (t[0] == '{') [o appendFormat:@"%lu:struct ", (unsigned long)i - 2]; }
    rb_log(@"TRACE %@ on %s%@ (n=%ld) args(%@) by %@", NSStringFromSelector(s), class_getName(object_getClass(self)), rbg_mixElem(self) ? @"[MIX]" : @"", n, o, rbt_where(ret));
}
static BOOL rbt_skipName(NSString *n) {
    static NSSet *bad; static dispatch_once_t o; dispatch_once(&o, ^{ bad = [NSSet setWithArray:@[@"dealloc", @".cxx_destruct", @"retain", @"release", @"autorelease", @"retainCount", @"description", @"debugDescription", @"hash", @"isEqual:", @"class", @"superclass", @"self", @"zone", @"respondsToSelector:", @"conformsToProtocol:", @"forwardInvocation:", @"methodSignatureForSelector:", @"isKindOfClass:", @"isMemberOfClass:", @"forwardingTargetForSelector:", @"doesNotRecognizeSelector:"]]; });
    if ([bad containsObject:n]) return YES;
    for (NSString *p in @[@"init", @"new", @"copy", @"alloc", @"mutableCopy", @"performSelector", @"valueFor", @"setValue", @"observe", @"_dealloc", @"_tryRetain", @"_isDeallocating", @"_cxx"]) if ([n hasPrefix:p]) return YES;
    return NO;
}
// YES if the encoding is safe for the register-forwarding trampoline
static BOOL rbt_encOK(const char *enc) {
    if (!enc) return NO; NSMethodSignature *sig = nil; @try { sig = [NSMethodSignature signatureWithObjCTypes:enc]; } @catch (id e) { return NO; }
    if (!sig || sig.numberOfArguments > 8) return NO;
    const char *r = sig.methodReturnType; if (r[0] == '{' || r[0] == '(' || r[0] == 'd' || r[0] == 'f' || r[0] == 'D' || r[0] == 'b') return NO;
    for (NSUInteger i = 2; i < sig.numberOfArguments; i++) { const char *t = [sig getArgumentTypeAtIndex:i];
        if (t[0] == 'd' || t[0] == 'f' || t[0] == 'D' || t[0] == '(' || t[0] == 'b' || t[0] == 'T' || strchr(t, 'T')) return NO;
        if (t[0] == '{') { NSUInteger sz = 0, al = 0; @try { NSGetSizeAndAlignment(t, &sz, &al); } @catch (id e) { return NO; } if (sz <= 16) return NO; if (strchr(t, 'd') || strchr(t, 'f')) return NO; } }
    return YES;
}
static BOOL rbt_classSafe(Class c) {   // never touch a class that implements message forwarding itself
    unsigned n = 0; Method *ms = class_copyMethodList(c, &n); BOOL bad = NO;
    for (unsigned i = 0; i < n; i++) { const char *nm = sel_getName(method_getName(ms[i])); if (!strcmp(nm, "methodSignatureForSelector:") || !strcmp(nm, "forwardInvocation:") || !strcmp(nm, "forwardingTargetForSelector:")) bad = YES; }
    free(ms); return !bad;
}
static int rbt_wrap(Class cls, BOOL (^want)(NSString *n)) {
    if (!cls) return 0; NSString *cn = NSStringFromClass(cls);
    if (!rbt_classSafe(cls)) { [gTrReport addObject:[NSString stringWithFormat:@"%@: SKIPPED (implements forwarding)", cn]]; return 0; }
    int added = 0; unsigned cnt = 0; Method *ms = class_copyMethodList(cls, &cnt); NSMutableArray *names = [NSMutableArray array];
    for (unsigned i = 0; i < cnt; i++) {
        Method m = ms[i]; SEL s = method_getName(m); NSString *n = NSStringFromSelector(s); const char *enc = method_getTypeEncoding(m);
        if (rbt_skipName(n) || !want(n) || !rbt_encOK(enc)) continue;
        IMP orig = method_getImplementation(m); const char *encc = strdup(enc);
        uintptr_t (^blk)(id, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t) = ^uintptr_t(id self, uintptr_t a1, uintptr_t a2, uintptr_t a3, uintptr_t a4, uintptr_t a5, uintptr_t a6) {
            if (gTrOn && !pthread_getspecific(gTrKey)) { pthread_setspecific(gTrKey, (void *)1); uintptr_t a[6] = { a1, a2, a3, a4, a5, a6 };
                @try { rbt_log(self, s, encc, a, __builtin_return_address(0)); } @catch (id e) {} pthread_setspecific(gTrKey, NULL); }
            return ((uintptr_t(*)(id, SEL, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t))orig)(self, s, a1, a2, a3, a4, a5, a6); };
        SpliceKit_setImplementation(cls, m, imp_implementationWithBlock(blk)); added++; [names addObject:n];
    }
    free(ms); gTrWrapped += added; [gTrReport addObject:[NSString stringWithFormat:@"%@ (%d): %@", cn, added, [names componentsJoinedByString:@" "]]]; return added;
}
static BOOL rbt_nameHit(NSString *n) {
    NSString *l = n.lowercaseString; for (NSString *x in @[@"scroll", @"controller", @"enroll", @"slider", @"drawrect", @"slideshow", @"dragon"]) if ([l containsString:x]) return NO;
    for (NSString *x in @[@"trim", @"slip", @"slide", @"roll", @"ripple", @"edge", @"drag"]) if ([l containsString:x]) return YES; return NO;
}
static void rbt_installAll(void) {
    pthread_once(&gTrKeyOnce, rbt_mkKey);
    gTrCount = [NSMutableDictionary dictionary]; gTrReport = [NSMutableArray array];
    rbt_wrap(objc_getClass("FFAnchoredSequence"), ^BOOL(NSString *n) { return rbt_nameHit(n) || (([n hasPrefix:@"action"] || [n hasPrefix:@"operation"]) && [n containsString:@"Range"]); });
    rbt_wrap(objc_getClass("FFAnchoredTimelineModule"), ^BOOL(NSString *n) { return rbt_nameHit(n); });
    for (NSString *c in @[@"FFAnchoredObject", @"FFAnchoredCollection"])
        rbt_wrap(objc_getClass(c.UTF8String), ^BOOL(NSString *n) { return [n hasPrefix:@"set"] && [n containsString:@"Range"]; });
    for (NSString *c in @[@"TLKTrimHandler", @"TLKSlipSlideHandler", @"TLKDragEdgesHandler", @"TLKRollRangeItemsHandler", @"FFTrimOperation", @"FFTrimStartOperation", @"FFTrimEndOperation", @"FFTrimAdapter", @"FFTrimAVAdapter"])
        rbt_wrap(objc_getClass(c.UTF8String), ^BOOL(NSString *n) { return YES; });
    gTrInstalled = YES; rb_log(@"trace: wrapped %ld methods on %lu classes", gTrWrapped, (unsigned long)gTrReport.count);
    for (NSString *r in gTrReport) rb_log(@"trace wrapped: %@", r);
}
static void rbt_setOn(id s, SEL c, BOOL on) {
    if (on && !gTrInstalled) rbt_installAll();
    if (on) { @synchronized (gTrCount) { [gTrCount removeAllObjects]; gTrLines = 0; } }
    gTrOn = on; rb_log(@"trace %s", on ? "ON" : "OFF");
}
static NSString *rbt_status(id s, SEL c) { return [NSString stringWithFormat:@"trace on=%d installed=%d wrapped=%ld lines=%ld\n%@", gTrOn, gTrInstalled, gTrWrapped, gTrLines, [gTrReport componentsJoinedByString:@"\n"]]; }
static void rbt_register(Class meta) { class_replaceMethod(meta, SEL_("rb_g_traceTrim:"), (IMP)rbt_setOn, "v@:B"); class_replaceMethod(meta, SEL_("rb_g_traceStatus"), (IMP)rbt_status, "@@:"); }
#else
static void rbt_register(Class meta) { (void)meta; }
#endif
