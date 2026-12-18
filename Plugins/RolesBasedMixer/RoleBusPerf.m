// Perf probe (2026-11-17): main-thread drift timer. rb_w_driftStart / rb_w_driftStop / rb_w_driftReport (bridge only, read-only).
static NSTimer *gDriftT; static double gDriftLast, gDriftMax; static long gDriftN, gDrift100, gDrift250, gDrift500; static double gDriftT0;
static double rbw_now(void) { return CACurrentMediaTime(); }
static NSString *rbw_start(id s, SEL c) {
    return RBX_MAIN(({ [gDriftT invalidate]; gDriftN = gDrift100 = gDrift250 = gDrift500 = 0; gDriftMax = 0; gDriftLast = rbw_now(); gDriftT0 = gDriftLast;
        gDriftT = [NSTimer timerWithTimeInterval:0.02 repeats:YES block:^(NSTimer *t) { double n = rbw_now(), g = n - gDriftLast; gDriftLast = n; gDriftN++; if (g > gDriftMax) gDriftMax = g; if (g > 0.1) gDrift100++; if (g > 0.25) gDrift250++; if (g > 0.5) gDrift500++; }];
        [[NSRunLoop mainRunLoop] addTimer:gDriftT forMode:NSRunLoopCommonModes]; @"drift started"; }));
}
static NSString *rbw_report(id s, SEL c) {
    return RBX_MAIN(([NSString stringWithFormat:@"%.1fs ticks=%ld maxGap=%.3f s  >100ms=%ld >250ms=%ld >500ms=%ld", rbw_now() - gDriftT0, gDriftN, gDriftMax, gDrift100, gDrift250, gDrift500]));
}
static NSString *rbw_stop(id s, SEL c) { NSString *r = rbw_report(s, c); RBX_MAIN(({ [gDriftT invalidate]; gDriftT = nil; @"x"; })); return r; }
static void rbw_perfOff(id s, SEL c, BOOL on) { gPerfOff = on; gRBGen++; }
static void rbw_install(Class meta) {
    static id gGenObs; if (!gGenObs) { NSMutableArray *obs = [NSMutableArray array];       // generation bump for the role caches (any build's observer only bumps its own counter)
        for (NSString *n in @[@"activeRootItemDidChange", @"PEActivePlayerModuleDidChangeNotification", @"FFSequenceEditedNotification", @"NSUndoManagerDidUndoChangeNotification", @"NSUndoManagerDidRedoChangeNotification"])
            [obs addObject:[[NSNotificationCenter defaultCenter] addObserverForName:n object:nil queue:nil usingBlock:^(NSNotification *x) { gRBGen++; }]];
        gGenObs = obs; }
#ifdef ROLEBUS_TEST_ACCESSORS
    class_replaceMethod(meta, SEL_("rb_pf_poll:"), (IMP)rbw_pollLog, "v@:B"); class_replaceMethod(meta, SEL_("rb_pf_pollStat"), (IMP)rbw_pollStat, "@@:");
    class_replaceMethod(meta, SEL_("rb_pf_off:"), (IMP)rbw_perfOff, "v@:B");
    class_replaceMethod(meta, SEL_("rb_w_driftStart"), (IMP)rbw_start, "@@:"); class_replaceMethod(meta, SEL_("rb_w_driftReport"), (IMP)rbw_report, "@@:"); class_replaceMethod(meta, SEL_("rb_w_driftStop"), (IMP)rbw_stop, "@@:");
#else
    (void)meta;
#endif
}
