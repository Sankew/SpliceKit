// RoleBusLaneView: the drawn role volume lane. #included into RoleBus.m after RoleBusModel.m (uses its statics: msg0, str, rb_log,
// gEnabled, activeTimeline, rbm_*, seqKeyOf ...). Class names are renamed per build with -DRBLane=RBLane_vNN -DRBLaneView=... -DRBLaneTip=...
//
// What it does: for every role in the "shown" set of the open project, adds an empty band (H px) at the bottom of that role's audio
// lane (hook on -[PETimelineLayoutMetrics boxMetricsForLane:] + reloadData) and puts one NSView (RBLaneView) into the band. The view
// draws the bus's volume curve and edits it through RBBusModel (beginEdit/moveKeyFrom/endEdit = one undo step).
//
// Bridge-callable (class methods on FFAnchoredSequenceAudioSource):
//   rb_l_show: rb_l_hide: rb_l_toggle: rb_l_status rb_l_snap: rb_l_relayout rb_l_hit:atSeconds:dB:
//   rb_l_simClick:role:atSeconds:dB:   (mods "", "opt", "shift")
//   rb_l_simDrag:role:fromSeconds:fromDB:toSeconds:toDB:steps:   rb_l_dragBegin:role:atSeconds:dB: rb_l_dragMove:atSeconds:dB: rb_l_dragEnd
//   rb_l_simKey: ("delete" "space" "cmd-z" "cmd-shift-z")   rb_l_levelAt:role:   rb_l_probe: rb_l_zoom: rb_l_scroll:
#import <QuartzCore/QuartzCore.h>

static const double kRBLaneH = 64;           // band height in points
static const double kRBLaneMaxDB = 12;

typedef struct { double a, b; } RBLocRange;

// ---------- state ----------
static NSMutableDictionary *gLShown;         // projectKey -> NSMutableSet of lowercased role names (intent, in memory)
static NSMutableSet *gLApplied;              // lowercased role names whose lane is currently padded by the hook
static NSString *gLKey;                      // project key the views belong to
static BOOL gLBusy, gLScheduled, gLLanesProbeDone;
static long gLRelayouts, gLReloads, gLKeys;
static NSString *gLLast = @"-"; static double gLTPP = -2; static CFAbsoluteTime gLSettleAt = 0; static BOOL gLReloadOnZoom = YES;

static NSMutableSet *gLLoadedKeys;           // project keys whose persisted lane state was read from the store
static NSMutableSet *gLNeedEnsure;           // lowercased roles restored from the store: Audio Lane arrangement still to do
static CFAbsoluteTime gLCheckAt = 0; static NSString *gLCorrSig; static long gLChecks, gLCorrections, gLMissingLast; static NSString *gLCheckNote = @"-";
static void rbl2_requestCheck(void) { gLCheckAt = CFAbsoluteTimeGetCurrent() + 0.7; }

// ---------- small helpers ----------
static id rbl2_findView(NSView *v, const char *cls) {
    if ([NSStringFromClass([v class]) isEqualToString:@(cls)]) return v;
    for (NSView *s in v.subviews) { id r = rbl2_findView(s, cls); if (r) return r; }
    return nil;
}
static NSView *rbl2_tv(void) {
    static __weak NSView *cachedTV;      // v156: no full view-tree walk per call; re-found when the view left its window
    NSView *c = cachedTV; if (c && c.window && c.window.visible && !c.isHiddenOrHasHiddenAncestor) return c;
    for (NSWindow *w in NSApp.windows) { id r = rbl2_findView(w.contentView, "FFProTimelineView"); if (r) { cachedTV = r; return r; } }
    return nil;
}
static BOOL rbRowFxOn(void) { return [[NSUserDefaults standardUserDefaults] boolForKey:@"RBRowFx"]; }   // v325: fx button on Roles-index rows, off by default
static BOOL rbCustomLaneOn(void) { return [[NSUserDefaults standardUserDefaults] boolForKey:@"RBCustomLane"]; }   // v215: the drawn role lane and its keyframe buttons are hidden unless this defaults key is YES
static NSString *rbl2_pkey(void) { id root = rbm_root(); return seqKeyOf(root) ?: @"?"; }
// persisted lane state: key "lanes" (array of lowercased role names) in the project's bus store plist (<library>/__RoleBus/<id>.plist)
static NSArray *rbl2_readLanes(NSString *key) {
    if (!key.length) return nil;
    id f = [NSDictionary dictionaryWithContentsOfFile:key]; id a = [f isKindOfClass:[NSDictionary class]] ? f[@"lanes"] : nil;
    return [a isKindOfClass:[NSArray class]] ? a : nil;
}
static void rbl2_writeLanes(NSString *key, NSSet *lanes) {
    if (!key.length) return;
    NSString *libDir = [[key stringByDeletingLastPathComponent] stringByDeletingLastPathComponent]; BOOL isDir = NO;
    if (![[NSFileManager defaultManager] fileExistsAtPath:libDir isDirectory:&isDir] || !isDir) { rb_log(@"lane state NOT saved: library folder missing (%@)", libDir); return; }
    NSDictionary *old = [NSDictionary dictionaryWithContentsOfFile:key];
    NSArray *arr = [[lanes allObjects] sortedArrayUsingSelector:@selector(compare:)];
    if (!old && !arr.count) return;
    NSMutableDictionary *f = old ? [old mutableCopy] : [@{ @"project": str(msg0(msg0(rbm_root(), "sequence"), "displayName")) ?: @"", @"id": key, @"busses": @{} } mutableCopy];
    if (arr.count) f[@"lanes"] = arr; else [f removeObjectForKey:@"lanes"];
    [[NSFileManager defaultManager] createDirectoryAtPath:[key stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
    BOOL ok = [f writeToFile:key atomically:YES]; rb_log(@"lane state saved %@ ok=%d (%@)", arr, ok, key.lastPathComponent);
}
static NSMutableSet *rbl2_shownSet(BOOL create) {
    if (!gLShown) gLShown = [NSMutableDictionary dictionary];
    NSString *k = rbl2_pkey(); NSMutableSet *s = gLShown[k];
    if (!gLLoadedKeys) gLLoadedKeys = [NSMutableSet set];
    if (!gLNeedEnsure) gLNeedEnsure = [NSMutableSet set];
    if (!s && ![k isEqualToString:@"?"] && ![gLLoadedKeys containsObject:k]) {         // first look at this project: restore what was saved
        [gLLoadedKeys addObject:k]; NSArray *a = [[NSUserDefaults standardUserDefaults] boolForKey:@"RBCustomLane"] ? rbl2_readLanes(k) : nil;   // v188: custom drawn lane OFF by default (defaults key RBCustomLane = YES restores the old behaviour)
        if (a.count) { s = [NSMutableSet setWithArray:a]; gLShown[k] = s; [gLNeedEnsure addObjectsFromArray:a]; rb_log(@"lane state restored from store: %@", a); }
    }
    if (!s && create) { s = [NSMutableSet set]; gLShown[k] = s; }
    return s;
}
static NSString *rbl2_lc(NSString *s) { return [s lowercaseString]; }

static double rbl2_tpp(NSView *tv) { id v = [tv valueForKey:@"timePerPixel"]; if ([v isKindOfClass:[NSNumber class]]) return [v doubleValue]; NSValue *nv = v; if (strstr(nv.objCType, "qiIq")) { CMTime t; [nv getValue:&t size:sizeof(t)]; return CMTimeGetSeconds(t); } return -1; }
// time <-> x in the timeline view's own coordinates (verified against clip edges, see CLAUDE.md)
static double rbl2_t2x(NSView *tv, double t) {
    RBLocRange r = ((RBLocRange(*)(id,SEL,CMTime))objc_msgSend)(tv, SEL_("locationRangeForTime:"), rbm_t(t));
    NSPoint p = ((NSPoint(*)(id,SEL,double))objc_msgSend)(tv, SEL_("pointForLocation:"), r.a);
    return p.x;
}
static double rbl2_x2t(NSView *tv, double x) {
    CMTime t = ((CMTime(*)(id,SEL,NSPoint))objc_msgSend)(tv, SEL_("timeForPoint:"), NSMakePoint(x, 0));
    return CMTimeGetSeconds(t);
}

// dB <-> vertical fraction (0 bottom .. 1 top): frac = 0.7 * gain^p, +12 dB at 1.0, 0 dB at 0.7, -inf at 0. Smooth, monotonic.
static double rbl2_p(void) { return log(1.0 / 0.7) / log(pow(10.0, kRBLaneMaxDB / 20.0)); }
static double rbl2_dB2f(double dB) { if (dB <= -100) return 0; return 0.7 * pow(10.0, rbl2_p() * dB / 20.0); }
static double rbl2_f2dB(double f) { if (f <= 0.0005) return -100; return 20.0 / rbl2_p() * log10(f / 0.7); }

// lane layer search (stop at lane layers; do not descend into clips)
static id rbl2_laneLayer(CALayer *l, NSString *lcName) {
    if ([NSStringFromClass([l class]) isEqualToString:@"FFTimelineLaneLayer"]) {
        @try {
            id info = msg0(msg0(l, "itemLaneFragment"), "itemLaneInfo");
            if ([[[msg0(info, "name") description] lowercaseString] isEqualToString:lcName]) return l;
        } @catch (id e) {}
        return nil;
    }
    for (CALayer *s in l.sublayers) { id r = rbl2_laneLayer(s, lcName); if (r) return r; }
    return nil;
}

// self-check: every item component the lane fragments expect must have a live layer in the tree. Returns a report; *missing = number of absent ones.
static void rbl2_collectLanes(CALayer *l, NSMutableArray *out) {
    if ([NSStringFromClass([l class]) isEqualToString:@"FFTimelineLaneLayer"]) { [out addObject:l]; return; }
    for (CALayer *x in l.sublayers) rbl2_collectLanes(x, out);
}
static NSString *rbl2_selfcheck(long *missing) {
    NSMutableString *o = [NSMutableString string]; long miss = 0, exp = 0;
    NSView *tv = rbl2_tv(); if (!tv) { if (missing) *missing = 0; return @"no timeline view"; }
    NSMutableArray *lanes = [NSMutableArray array]; rbl2_collectLanes(tv.layer, lanes);
    for (CALayer *l in lanes) {
        @try {
            id frag = msg0(l, "itemLaneFragment"); id info = msg0(frag, "itemLaneInfo"); id fs = msg0(frag, "itemComponentFragments");
            NSArray *cfs = [fs respondsToSelector:@selector(allObjects)] ? [fs allObjects] : ([fs isKindOfClass:[NSArray class]] ? fs : @[]);
            long lm = 0;
            for (id cf in cfs) { CALayer *fl = msg0(cf, "layer"); if (!fl || !fl.superlayer || fl.bounds.size.width < 1 || fl.bounds.size.height < 1) lm++; }
            exp += cfs.count; miss += lm;
            [o appendFormat:@"%@ exp=%lu missing=%ld; ", [str(msg0(info, "name")) lowercaseString], (unsigned long)cfs.count, lm];
        } @catch (id e) { [o appendFormat:@"exc %@; ", e]; }
    }
    if (missing) *missing = miss;
    return [NSString stringWithFormat:@"lanes=%lu expected=%ld missing=%ld [%@]", (unsigned long)lanes.count, exp, miss, o];
}

// ---------- the metrics hook ----------
static id (*gLOrigBM)(id, SEL, id);
static id rbl2_boxMetrics(id self, SEL _cmd, id lane) {
    id orig = gLOrigBM(self, _cmd, lane);
    @try {
        if (!gEnabled || !gLApplied.count) return orig;
        NSString *n = rbl2_lc(str(msg0(lane, "name")) ?: @"");
        if (!n.length || ![gLApplied containsObject:n]) return orig;
        id m = nil;
        if (orig && [orig respondsToSelector:@selector(mutableCopy)]) m = [orig mutableCopy];
        if (!m) m = [[NSClassFromString(@"TLKMutableBoxMetrics") alloc] init];
        if (!m) return orig;
        double cur = [m respondsToSelector:SEL_("bottomPadding")] ? ((double(*)(id,SEL))objc_msgSend)(m, SEL_("bottomPadding")) : 0;
        ((void(*)(id,SEL,double))objc_msgSend)(m, SEL_("setBottomPadding:"), cur + kRBLaneH);
        return m;
    } @catch (id e) { rb_log(@"lane hook exception %@", e); return orig; }
}

// ---------- tooltip ----------
@interface RBLaneTip : NSView @property (copy) NSString *text; @end
@implementation RBLaneTip
- (BOOL)isFlipped { return NO; }
- (NSView *)hitTest:(NSPoint)p { return nil; }
- (void)drawRect:(NSRect)r {
    NSBezierPath *b = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 0.5, 0.5) xRadius:4 yRadius:4];
    [[NSColor colorWithWhite:0.1 alpha:0.92] setFill]; [b fill];
    [[NSColor colorWithWhite:0.75 alpha:0.9] setStroke]; [b stroke];
    NSDictionary *a = @{ NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightMedium], NSForegroundColorAttributeName: [NSColor whiteColor] };
    NSSize sz = [_text sizeWithAttributes:a];
    [_text drawAtPoint:NSMakePoint(NSMidX(self.bounds) - sz.width / 2, NSMidY(self.bounds) - sz.height / 2) withAttributes:a];
}
@end

// ---------- the lane view ----------
@interface RBLaneView : NSView
@property (copy) NSString *role;
@property (weak) NSView *tv;
@property double timeFrom;                 // placeholder kept for debugging
- (double)sx:(double)t;                    // time -> x in this view
- (double)tAtX:(double)x;
- (double)yFor:(double)dB;
- (double)dBAtY:(double)y;
- (void)syncAndRedraw;
- (BOOL)hasSelection;
- (BOOL)deleteSelected;
- (void)deselect;
@end


@implementation RBLaneView {
    BOOL _dragging, _constDrag, _haveSel; double _selT, _curT, _grabDY, _origT; BOOL _shiftLock;
    NSResponder *_prevResp; RBLaneTip *_tip; NSPoint _tipAt; NSString *_tipText; BOOL _editOpen;
}
- (BOOL)isFlipped { return NO; }
- (BOOL)isOpaque { return NO; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (BOOL)acceptsFirstResponder { return NO; }
- (BOOL)mouseDownCanMoveWindow { return NO; }

- (double)sx:(double)t { return rbl2_t2x(_tv, t) - self.frame.origin.x; }
- (double)tAtX:(double)x { return rbl2_x2t(_tv, x + self.frame.origin.x); }
- (double)yFor:(double)dB { double pad = 3; return pad + (self.bounds.size.height - 2 * pad) * rbl2_dB2f(dB); }
- (double)dBAtY:(double)y { double pad = 3; if (self.bounds.size.height - 2 * pad <= 1 || !isfinite(y)) return 0; double f = (y - pad) / (self.bounds.size.height - 2 * pad); f = MAX(0, MIN(1, f)); return MIN(kRBLaneMaxDB, rbl2_f2dB(f)); }

- (id)stack { id root = rbm_root(); NSString *u = rbm_resolve(root, _role); return u ? rbm_stack(root, u, NO, NULL) : nil; }
- (NSArray *)keys { id st = [self stack]; return st ? rbm_keys(st) : @[]; }
- (void)syncAndRedraw {
    if (_haveSel) { BOOL ok = NO; for (NSDictionary *k in [self keys]) if (fabs([k[@"seconds"] doubleValue] - _selT) < 0.02) ok = YES; if (!ok) { _haveSel = NO; [self releaseFocus]; } }
    self.needsDisplay = YES;
}
- (void)releaseFocus {}      // key handling goes through RBLane's local event monitor (FCP's PEWindow owns the responder chain)
- (BOOL)hasSelection { return _haveSel && !self.hidden; }
- (void)deselect { if (_haveSel) { _haveSel = NO; self.needsDisplay = YES; } }
- (BOOL)deleteSelected {
    if (!_haveSel) return NO;
    @try {
        double t = _selT; _haveSel = NO;
        NSString *r = [RBBusModel removeKeyAt:t forRole:_role];
        gLLast = [NSString stringWithFormat:@"delete key %.3f -> %@", t, r]; rb_log(@"lane %@", gLLast);
        self.needsDisplay = YES;
    } @catch (id x) { rb_log(@"lane delete exception %@", x); }
    return YES;
}

- (void)drawRect:(NSRect)dirty {
    @try {
    NSRect b = self.bounds; CGFloat w = b.size.width;
    [[NSColor colorWithRed:120/255.0 green:60/255.0 blue:50/255.0 alpha:0.55] setFill]; NSRectFillUsingOperation(b, NSCompositingOperationSourceOver);
    // guide lines
    [[NSColor colorWithWhite:1 alpha:0.10] setFill];
    for (NSNumber *g in @[@6, @0, @-12]) { double y = floor([self yFor:g.doubleValue]) + 0.5; NSRectFillUsingOperation(NSMakeRect(0, y, w, 1), NSCompositingOperationSourceOver); }
    id st = [self stack];
    // curve: sampled every 3 px (follows whatever interpolation FCP uses)
    NSBezierPath *p = [NSBezierPath bezierPath]; p.lineWidth = 1.25; p.lineJoinStyle = NSLineJoinStyleRound;
    for (double x = 0; x <= w + 3; x += 3) {
        double t = [self tAtX:x]; double dB = st ? rbm_dB(rbm_levelAt(st, MAX(0, t))) : 0;
        NSPoint pt = NSMakePoint(x, [self yFor:MAX(-80, dB)]);
        if (x == 0) [p moveToPoint:pt]; else [p lineToPoint:pt];
    }
    [[NSColor colorWithWhite:0.93 alpha:0.95] setStroke]; [p stroke];
    // keyframes
    for (NSDictionary *k in (st ? rbm_keys(st) : @[])) {
        double kx = [self sx:[k[@"seconds"] doubleValue]], ky = [self yFor:MAX(-80, [k[@"dB"] doubleValue])];
        if (kx < -10 || kx > w + 10) continue;
        NSRect r = NSMakeRect(round(kx) - 3.5, round(ky) - 3.5, 7, 7);
        BOOL sel = _haveSel && fabs([k[@"seconds"] doubleValue] - _selT) < 0.02;
        if (sel) { [[NSColor whiteColor] setFill]; NSRectFill(r); }
        else { [[NSColor colorWithRed:90/255.0 green:48/255.0 blue:42/255.0 alpha:1] setFill]; NSRectFill(r); [[NSColor colorWithWhite:0.95 alpha:1] setStroke]; NSBezierPath *q = [NSBezierPath bezierPathWithRect:NSInsetRect(r, 0.5, 0.5)]; q.lineWidth = 1; [q stroke]; }
    }
    // label stays at the visible left of the timeline (FCP's own lane title lives further left, outside the lane)
    NSRect vis = [_tv visibleRect]; double lx = MAX(8, vis.origin.x - self.frame.origin.x + 10);
    NSDictionary *a = @{ NSFontAttributeName: [NSFont systemFontOfSize:10 weight:NSFontWeightSemibold], NSForegroundColorAttributeName: [NSColor colorWithWhite:1 alpha:0.62] };
    [[NSString stringWithFormat:@"%@  Volume", _role] drawAtPoint:NSMakePoint(lx, b.size.height - 14) withAttributes:a];
    } @catch (id e) { rb_log(@"lane draw exception %@", e); }
}

// ---- mouse ----
- (BOOL)nearKey:(NSPoint)p keyT:(double *)kt {
    for (NSDictionary *k in [self keys]) {
        double kx = [self sx:[k[@"seconds"] doubleValue]], ky = [self yFor:MAX(-80, [k[@"dB"] doubleValue])];
        if (fabs(p.x - kx) <= 6 && fabs(p.y - ky) <= 6) { *kt = [k[@"seconds"] doubleValue]; return YES; }
    }
    return NO;
}
- (void)takeFocus {}
- (void)showTip:(NSPoint)p text:(NSString *)txt {
    if (!_tip) { _tip = [[RBLaneTip alloc] initWithFrame:NSMakeRect(0, 0, 60, 20)]; _tip.wantsLayer = YES; [self.superview addSubview:_tip]; }
    _tip.text = txt;
    NSPoint q = [self convertPoint:p toView:self.superview];
    _tip.frame = NSMakeRect(q.x - 30, q.y + 12, 60, 20); _tip.needsDisplay = YES;
}
- (void)hideTip { [_tip removeFromSuperview]; _tip = nil; }
- (NSString *)dbText:(double)dB { return dB <= -99 ? @"-inf" : [NSString stringWithFormat:@"%.1f", dB]; }

- (void)mouseDown:(NSEvent *)e {
    @try {
        NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
        double t = MAX(0, [self tAtX:p.x]), dB = [self dBAtY:p.y];
        BOOL opt = (e.modifierFlags & NSEventModifierFlagOption) != 0;
        id st = [self stack]; long nk = st ? rbm_keyCount(st) : 0;
        double kt = 0; _dragging = NO; _constDrag = NO; _shiftLock = NO; _editOpen = NO;
        gLKeys++;
        if ([self nearKey:p keyT:&kt]) {
            [self takeFocus]; _haveSel = YES; _selT = kt; _curT = kt; _origT = kt; _dragging = YES;
            [RBBusModel beginEdit:@"Move Bus Keyframe"]; _editOpen = YES;
            id ch = rbm_levelCh(st); (void)ch;
            _grabDY = 0; [self showTip:p text:[self dbText:rbm_dB(rbm_levelAt(st, kt))]];
        } else if (opt) {
            [self takeFocus];
            [RBBusModel beginEdit:@"Add Bus Keyframe"]; _editOpen = YES;
            [RBBusModel setLevelDB:dB atSeconds:t forRole:_role];
            _haveSel = YES; _selT = t; _curT = t; _origT = t; _dragging = YES; [self showTip:p text:[self dbText:dB]];
        } else {
            double curDB = st ? rbm_dB(rbm_levelAt(st, t)) : 0;
            BOOL nearLine = fabs(p.y - [self yFor:MAX(-80, curDB)]) <= 5;
            if (nearLine && nk > 0) {
                [self takeFocus];
                [RBBusModel beginEdit:@"Add Bus Keyframe"]; _editOpen = YES;
                [RBBusModel setLevelDB:curDB atSeconds:t forRole:_role];
                _haveSel = YES; _selT = t; _curT = t; _origT = t; _dragging = YES; [self showTip:p text:[self dbText:curDB]];
            } else if (nearLine && nk == 0) {
                [self takeFocus];
                _constDrag = YES; _haveSel = NO; [RBBusModel beginEdit:@"Set Bus Level"]; _editOpen = YES; [self showTip:p text:[self dbText:curDB]];
            } else { _haveSel = NO; [self releaseFocus]; }       // empty band: select nothing
        }
        self.needsDisplay = YES;
        gLLast = [NSString stringWithFormat:@"down %@ t=%.3f dB=%.1f nk=%ld dragging=%d const=%d sel=%d", _role, t, dB, nk, _dragging, _constDrag, _haveSel];
        rb_log(@"lane %@", gLLast);
    } @catch (id x) { rb_log(@"lane mouseDown exception %@", x); [self closeEdit]; }
}
- (void)mouseDragged:(NSEvent *)e {
    if (!_dragging && !_constDrag) return;
    @try {
        NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
        double dB = [self dBAtY:p.y];
        if (_constDrag) {
            [RBBusModel setLevelDB:dB forRole:_role];
        } else {
            double t = MAX(0, [self tAtX:p.x]);
            if (e.modifierFlags & NSEventModifierFlagShift) t = _origT;
            // keep strictly between the neighbours so a move never overwrites another key
            double lo = 0, hi = 1e9;
            for (NSDictionary *k in [self keys]) { double s = [k[@"seconds"] doubleValue]; if (fabs(s - _curT) < 0.0005) continue; if (s < _curT) lo = MAX(lo, s + 0.05); else hi = MIN(hi, s - 0.05); }
            t = MAX(lo, MIN(hi, t));
            if (fabs(t - _curT) > 1e-6 || YES) { [RBBusModel moveKeyFrom:_curT to:t toDB:dB forRole:_role]; _curT = t; _selT = t; }
        }
        [self showTip:p text:[self dbText:dB]];
        self.needsDisplay = YES;
    } @catch (id x) { rb_log(@"lane mouseDragged exception %@", x); [self closeEdit]; }
}
- (void)closeEdit { if (_editOpen) { _editOpen = NO; [RBBusModel endEdit]; } }
- (void)mouseUp:(NSEvent *)e {
    @try { [self closeEdit]; _dragging = NO; _constDrag = NO; [self hideTip]; self.needsDisplay = YES; gLLast = @"up"; }
    @catch (id x) { rb_log(@"lane mouseUp exception %@", x); }
}
- (void)rightMouseDown:(NSEvent *)e {}
- (void)otherMouseDown:(NSEvent *)e {}
- (void)mouseMoved:(NSEvent *)e {}
- (BOOL)performKeyEquivalent:(NSEvent *)e { return NO; }
- (BOOL)resignFirstResponder { return YES; }
@end

// ---------- audio lanes (turn the role's lane on) ----------
static NSString *gLLaneNote = @"-";
static id rbl2_laneMgr(void) { return msg0(msg0(activeTimeline(), "storyPresentation"), "laneManager"); }
static BOOL rbl2_organized(void) { return bool0(msg0(activeTimeline(), "storyPresentation"), "organizedMode"); }
static NSString *rbl2_roleState(NSString *roleName) {      // "arranged=Y/N organized=Y/N"
    id root = rbm_root(); NSString *u = rbm_resolve(root, roleName); id mgr = rbl2_laneMgr(); if (!u || !mgr) return @"n/a";
    id lane = ((id(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("findLaneByID:"), u);
    BOOL arr = lane ? ((BOOL(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("arrangedStateForOrganizedLane:"), lane) : NO;
    return [NSString stringWithFormat:@"lane=%@ arranged=%d organized=%d", lane ? @"found" : @"missing", arr, rbl2_organized()];
}
// per role first (FFOrganizedLaneManager arranged state); caller falls back to toggleAllAudioLanes if the lane layer still does not appear
static void rbl2_arrangeRole(NSString *roleName) {
    @try {
        id root = rbm_root(); NSString *u = rbm_resolve(root, roleName); id mgr = rbl2_laneMgr(); if (!u || !mgr) return;
        id lane = ((id(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("findLaneByID:"), u); if (!lane) return;
        BOOL arr = ((BOOL(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("arrangedStateForOrganizedLane:"), lane);
        if (!arr) { ((void(*)(id,SEL,BOOL,id))objc_msgSend)(mgr, SEL_("setArrangedState:forOrganizedLane:"), YES, lane); gLLaneNote = [NSString stringWithFormat:@"%@: setArrangedState:YES", roleName]; }
    } @catch (id e) { rb_log(@"lane arrangeRole exception %@", e); }
}

static void rbm_ensureAudioLanes(void);
static BOOL rbl2_roleArranged(NSString *roleName) {
    @try {
        id root = rbm_root(); NSString *u = roleName ? rbm_resolve(root, roleName) : nil; id mgr = rbl2_laneMgr(); if (!u || !mgr) return NO;
        id lane = ((id(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("findLaneByID:"), u);
        return lane ? ((BOOL(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("arrangedStateForOrganizedLane:"), lane) : NO;
    } @catch (id e) { return NO; }
}
// turn the role's Audio Lane on (per role first, then rbm_ensureAudioLanes as fallback). Used by Show and when lane state is restored.
static void rbl2_ensureLane(NSString *roleName, NSString *lc) {
    NSView *tv0 = rbl2_tv(); if (!tv0 || ((rbl2_organized() || rbl2_roleArranged(roleName)) && rbl2_laneLayer(tv0.layer, lc))) return;
    rbl2_arrangeRole(roleName);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{      // fallback: ensure audio lanes on (never toggle them off)
        NSView *tv1 = rbl2_tv(); NSSet *w = rbl2_shownSet(NO);
        if (tv1 && [w containsObject:lc] && !rbl2_roleArranged(roleName) && !rbl2_laneLayer(tv1.layer, lc)) {
            @try { rbm_ensureAudioLanes(); gLLaneNote = [NSString stringWithFormat:@"%@: per-role arrange not enough, ensureAudioLanes", roleName]; } @catch (id e) {}
        } });
}

// ---------- controller ----------
@interface RBLane : NSObject
+ (instancetype)shared;
+ (void)setShown:(BOOL)on forRole:(NSString *)role;
+ (NSArray *)shownRoles;
- (void)schedule;
- (void)relayoutNow;
- (void)teardown;
- (NSDictionary *)views;
@end

@implementation RBLane {
    NSMutableDictionary *_views; __weak NSView *_obsTV; __weak NSClipView *_obsCV; NSTimer *_timer; BOOL _observing; id _monitor;
}
+ (instancetype)shared { static RBLane *s; static dispatch_once_t o; dispatch_once(&o, ^{ s = [RBLane new]; s->_views = [NSMutableDictionary dictionary]; }); return s; }
- (NSDictionary *)views { return _views; }

+ (NSArray *)shownRoles { return [[rbl2_shownSet(NO) allObjects] sortedArrayUsingSelector:@selector(compare:)] ?: @[]; }
+ (void)setShown:(BOOL)on forRole:(NSString *)role {
    id root = rbm_root(); NSString *u = rbm_resolve(root, role); if (!u) return;
    NSString *lc = rbl2_lc(rbm_nameOf(root, u));
    NSMutableSet *s = rbl2_shownSet(YES);
    if (on) { [s addObject:lc]; rbl2_ensureLane(rbm_nameOf(root, u), lc); }
    else { [s removeObject:lc]; [gLNeedEnsure removeObject:lc]; }
    rbl2_writeLanes(rbl2_pkey(), s);
    [[RBLane shared] startIfNeeded];
    [[RBLane shared] relayoutNow];
    [[NSNotificationCenter defaultCenter] postNotificationName:@"RBLaneDidChangeNotification" object:nil userInfo:@{ @"role": lc }];
}

- (void)startIfNeeded {
    if (!gEnabled) return;
    if (!gLApplied) gLApplied = [NSMutableSet set];
    if (!_timer) { _timer = [NSTimer timerWithTimeInterval:0.4 target:self selector:@selector(tick:) userInfo:nil repeats:YES]; [[NSRunLoop mainRunLoop] addTimer:_timer forMode:NSRunLoopCommonModes]; }
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    if (!_observing) {
        _observing = YES;
        for (NSString *n in @[@"activeRootItemDidChange", @"PEActivePlayerModuleDidChangeNotification", @"FFTimelineIndexDidReloadArrangedItemsNotification", @"FFSequenceEditedNotification", kRBNote])
            [nc addObserver:self selector:@selector(note:) name:n object:nil];
    }
    [self hookViews];
    if (!_monitor) {
        __weak RBLane *me = self;
        _monitor = [NSEvent addLocalMonitorForEventsMatchingMask:(NSEventMaskKeyDown | NSEventMaskLeftMouseDown) handler:^NSEvent *(NSEvent *e) {
            @try { return [me filterEvent:e]; } @catch (id x) { return e; }
        }];
    }
}
- (NSEvent *)filterEvent:(NSEvent *)e {
    if (!gEnabled || !_views.count) return e;
    NSView *tv = rbl2_tv(); if (!tv || e.window != tv.window) return e;
    if (e.type == NSEventTypeLeftMouseDown) {
        NSView *top = tv.window.contentView.superview ?: tv.window.contentView;
        NSView *h = [top hitTest:[top convertPoint:e.locationInWindow fromView:nil]];
        for (RBLaneView *v in _views.allValues) if (v != h) [v deselect];
        return e;
    }
    if ((e.keyCode == 51 || e.keyCode == 117) && !(e.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagControl | NSEventModifierFlagOption))) {
        if ([tv.window.firstResponder isKindOfClass:[NSText class]]) return e;       // typing in a text field
        for (RBLaneView *v in _views.allValues) if ([v hasSelection]) { [v deleteSelected]; return nil; }
    }
    return e;
}
- (void)hookViews {
    NSView *tv = rbl2_tv(); if (!tv) return;
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    if (tv != _obsTV) {
        if (_obsTV) [nc removeObserver:self name:NSViewFrameDidChangeNotification object:_obsTV];
        if (_obsCV) [nc removeObserver:self name:NSViewBoundsDidChangeNotification object:_obsCV];
        _obsTV = tv; tv.postsFrameChangedNotifications = YES;
        NSClipView *cv = tv.enclosingScrollView.contentView; _obsCV = cv; cv.postsBoundsChangedNotifications = YES;
        [nc addObserver:self selector:@selector(note:) name:NSViewFrameDidChangeNotification object:tv];
        if (cv) [nc addObserver:self selector:@selector(note:) name:NSViewBoundsDidChangeNotification object:cv];
    }
}
- (void)note:(NSNotification *)n {
    if ([n.name isEqualToString:kRBNote]) { for (RBLaneView *v in _views.allValues) [v syncAndRedraw]; return; }
    [self schedule];
}
- (void)tick:(NSTimer *)t { [self relayoutNow]; }
- (void)schedule {
    if (gLScheduled) return; gLScheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.02 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ gLScheduled = NO; [self relayoutNow]; });
}
- (void)removeViews { for (RBLaneView *v in _views.allValues) { [v closeEdit]; [v hideTip]; [v removeFromSuperview]; } [_views removeAllObjects]; }

- (void)teardown {
    [self removeViews];
    BOOL hadPad = gLApplied.count > 0; [gLApplied removeAllObjects];
    [_timer invalidate]; _timer = nil;
    if (_monitor) { [NSEvent removeMonitor:_monitor]; _monitor = nil; }
    [[NSNotificationCenter defaultCenter] removeObserver:self]; _observing = NO; _obsTV = nil; _obsCV = nil;
    if (hadPad) { NSView *tv = rbl2_tv(); if (tv) @try { ((void(*)(id,SEL))objc_msgSend)(tv, SEL_("reloadData")); gLReloads++; } @catch (id e) {} }
}

static NSView *tvForCheck(void) { return rbl2_tv(); }
// One corrective reload at most per (project, zoom, lane set) signature, so a persistent mismatch can never loop.
- (void)selfCheckIfDue:(NSView *)tv {
    if (gLCheckAt <= 0 || CFAbsoluteTimeGetCurrent() < gLCheckAt || !tv) return;
    gLCheckAt = 0; gLChecks++;
    long miss = 0; NSString *rep = rbl2_selfcheck(&miss); gLMissingLast = miss; gLCheckNote = rep;
    if (miss <= 0) { gLCorrSig = nil; return; }
    NSString *sig = [NSString stringWithFormat:@"%@|%g|%@", gLKey, rbl2_tpp(tv), [[gLApplied allObjects] sortedArrayUsingSelector:@selector(compare:)]];
    if ([sig isEqualToString:gLCorrSig]) { rb_log(@"lane selfcheck: still missing after corrective reload, giving up (%@)", rep); return; }
    gLCorrSig = sig; gLCorrections++; gLReloads++;
    rb_log(@"lane selfcheck: %@ -> corrective reload", rep);
    @try { ((void(*)(id,SEL))objc_msgSend)(tv, SEL_("reloadData")); } @catch (id e) { rb_log(@"lane corrective reload exception %@", e); }
    gLCheckAt = CFAbsoluteTimeGetCurrent() + 0.7;
}
- (void)relayoutNow {
    if (gLBusy) return; gLBusy = YES; gLRelayouts++;
    @try { [self relayoutInner]; } @catch (id e) { rb_log(@"lane relayout exception %@", e); }
    gLBusy = NO;
}
- (void)relayoutInner {
    if (!gEnabled) { [self teardown]; return; }
    NSString *key = rbl2_pkey();
    if (gLKey && ![gLKey isEqualToString:key]) { [self removeViews]; gLSettleAt = CFAbsoluteTimeGetCurrent() + 1.5; }      // project/sequence changed: FCP is still laying out; reload once more after it settled
    if (![gLKey isEqualToString:key]) { rbl2_requestCheck(); gLCorrSig = nil; }
    gLKey = key;
    NSMutableSet *want = rbl2_shownSet(NO);
    if (!gLApplied) gLApplied = [NSMutableSet set];
    [self selfCheckIfDue:tvForCheck()];
    if (!want.count && !gLApplied.count && !_views.count) return;
    NSView *tv = rbl2_tv();
    if (!tv) { [self removeViews]; return; }
    [self hookViews];
    CALayer *vl = tv.layer; BOOL flipped = tv.isFlipped; BOOL needReload = NO; BOOL organized = rbl2_organized();
    if (gLNeedEnsure.count) { id r0 = rbm_root(); for (NSString *lc in [gLNeedEnsure copy]) for (NSDictionary *r in rbm_roleList(r0)) if ([rbl2_lc(r[@"name"]) isEqualToString:lc]) { [gLNeedEnsure removeObject:lc]; rbl2_ensureLane(r[@"name"], lc); } }
    id root = rbm_root(); NSMutableSet *seenNow = [NSMutableSet set];
    // roles no longer wanted: drop padding + view
    for (NSString *lc in [gLApplied copy]) if (![want containsObject:lc]) { [gLApplied removeObject:lc]; needReload = YES; }
    for (NSString *lc in [_views.allKeys copy]) if (![want containsObject:lc]) { [_views[lc] removeFromSuperview]; [_views removeObjectForKey:lc]; }
    for (NSString *lc in want) {
        NSString *roleName = nil; for (NSDictionary *r in rbm_roleList(root)) if ([rbl2_lc(r[@"name"]) isEqualToString:lc]) roleName = r[@"name"];
        if (!roleName) { RBLaneView *v = _views[lc]; v.hidden = YES; continue; }       // role left the project: keep intent
        id lane = (organized || rbl2_roleArranged(roleName)) ? rbl2_laneLayer(vl, lc) : nil;      // organizedMode can be NO while individual role lanes are arranged
        if (!lane) {                                                                   // no lane layer: Audio Lanes off / recycled / no clips
            if ([gLApplied containsObject:lc]) { [gLApplied removeObject:lc]; needReload = YES; }
            ((RBLaneView *)_views[lc]).hidden = YES; continue;
        }
        [seenNow addObject:lc];
        if (![gLApplied containsObject:lc]) { [gLApplied addObject:lc]; needReload = YES; ((RBLaneView *)_views[lc]).hidden = YES; continue; }   // pad first, place after the reload
        CALayer *ll = lane; NSRect lr = [vl convertRect:ll.bounds fromLayer:ll];
        NSRect band = flipped ? NSMakeRect(lr.origin.x, NSMaxY(lr) - kRBLaneH, lr.size.width, kRBLaneH) : NSMakeRect(lr.origin.x, NSMinY(lr), lr.size.width, kRBLaneH);
        if (lr.size.height < kRBLaneH + 8) { ((RBLaneView *)_views[lc]).hidden = YES; continue; }       // padding not in effect yet
        NSRect vis = tv.visibleRect; double x0 = MAX(band.origin.x, vis.origin.x - 120), x1 = MIN(NSMaxX(band), NSMaxX(vis) + 120);
        if (x1 <= x0) { ((RBLaneView *)_views[lc]).hidden = YES; continue; }
        band.origin.x = x0; band.size.width = x1 - x0;
        RBLaneView *v = _views[lc];
        if (!v) { v = [[RBLaneView alloc] initWithFrame:band]; v.wantsLayer = YES; v.role = roleName; v.tv = tv; _views[lc] = v; [tv addSubview:v]; }
        else { if (v.superview != tv) { v.tv = tv; [tv addSubview:v]; } else if (tv.subviews.lastObject != v) { [v removeFromSuperview]; [tv addSubview:v]; } }
        v.hidden = NO;
        if (!NSEqualRects(v.frame, band)) v.frame = band;
        v.needsDisplay = YES;
    }
    if (gLSettleAt > 0 && gLApplied.count && CFAbsoluteTimeGetCurrent() >= gLSettleAt) { gLSettleAt = 0; needReload = YES; }
    // zoom: FCP keeps item layers of padded lanes stale after a zoom unless the timeline is reloaded (seen 2026-11-16)
    if (gLReloadOnZoom && gLApplied.count) { double tpp = rbl2_tpp(tv); if (gLTPP > -2 && fabs(tpp - gLTPP) > 1e-9) needReload = YES; gLTPP = tpp; } else gLTPP = -2;
    if (needReload) {
        rbl2_requestCheck();
        gLReloads++;
        @try { ((void(*)(id,SEL))objc_msgSend)(tv, SEL_("reloadData")); } @catch (id e) { rb_log(@"lane reloadData exception %@", e); }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self relayoutNow]; });
    }
}
@end

static void rbl2_enabledChanged(BOOL on) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!on) { [[RBLane shared] teardown]; }
        else { [[RBLane shared] startIfNeeded]; rbl2_requestCheck(); [[RBLane shared] relayoutNow]; }       // always run: restores persisted lanes and self-checks
    });
}

// ---------- bridge methods ----------
#define RBL_MAIN(expr) ({ __block id rr = nil; void (^blk)(void) = ^{ rr = (expr); }; if ([NSThread isMainThread]) blk(); else dispatch_sync(dispatch_get_main_queue(), blk); rr; })

#ifdef ROLEBUS_TEST_ACCESSORS
static NSString *l_status(id s, SEL c) {
    return RBL_MAIN(({
        NSMutableString *o = [NSMutableString stringWithFormat:@"enabled=%d key=%@ shown=%@ applied=%@ relayouts=%ld reloads=%ld keys(mouseDowns)=%ld last=[%@]\nsaved lanes=%@ checks=%ld corrections=%ld lastMissing=%ld\n", gEnabled, gLKey, [RBLane shownRoles], [gLApplied allObjects], gLRelayouts, gLReloads, gLKeys, gLLast, rbl2_readLanes(gLKey), gLChecks, gLCorrections, gLMissingLast];
        NSView *tv = rbl2_tv(); [o appendFormat:@"tv=%@ frame=%@ visible=%@ flipped=%d\n", tv ? @"yes" : @"no", tv ? NSStringFromRect(tv.frame) : @"-", tv ? NSStringFromRect(tv.visibleRect) : @"-", tv.isFlipped];
        for (NSString *k in [RBLane shared].views) { RBLaneView *v = [RBLane shared].views[k]; [o appendFormat:@"view %@ frame=%@ hidden=%d superview=%@ z=%lu/%lu\n", k, NSStringFromRect(v.frame), v.hidden, NSStringFromClass([v.superview class]), (unsigned long)[v.superview.subviews indexOfObject:v], (unsigned long)v.superview.subviews.count]; }
        o; }));
}
static NSString *l_selfcheck(id s, SEL c) { return RBL_MAIN(({ long m = 0; NSString *r = rbl2_selfcheck(&m); NSView *tv = rbl2_tv(); long items = 0; { NSMutableArray *st = [NSMutableArray array]; if (tv) [st addObject:tv.layer]; while (st.count) { CALayer *l = st.lastObject; [st removeLastObject]; if ([NSStringFromClass([l class]) isEqualToString:@"PETimelineItemLayer"]) items++; for (CALayer *x in l.sublayers) [st addObject:x]; } } [NSString stringWithFormat:@"%@ itemLayers=%ld checks=%ld corrections=%ld", r, items, gLChecks, gLCorrections]; })); }
static NSString *l_show(id s, SEL c, NSString *r) { RBL_MAIN(({ [RBLane setShown:YES forRole:r]; @"ok"; })); return l_status(s, c); }
static NSString *l_hide(id s, SEL c, NSString *r) { RBL_MAIN(({ [RBLane setShown:NO forRole:r]; @"ok"; })); return l_status(s, c); }
static NSString *l_toggle(id s, SEL c, NSString *r) {
    RBL_MAIN(({ id root = rbm_root(); NSString *u = rbm_resolve(root, r); NSString *lc = u ? rbl2_lc(rbm_nameOf(root, u)) : @""; [RBLane setShown:![rbl2_shownSet(NO) containsObject:lc] forRole:r]; @"ok"; }));
    return l_status(s, c);
}
static NSString *l_audioLanes(id s, SEL c, NSString *what) {
    return RBL_MAIN(({ NSString *before = rbl2_organized() ? @"on" : @"off";
        if ([what isEqualToString:@"toggle"]) ((void(*)(id,SEL,id))objc_msgSend)(activeTimeline(), SEL_("toggleAllAudioLanes:"), nil);
        else if ([what hasPrefix:@"role:"]) { NSString *r = [what substringFromIndex:5]; rbl2_arrangeRole(r); }
        [NSString stringWithFormat:@"audio lanes were %@, now %@; note=%@; Dialogue[%@] Music[%@]", before, rbl2_organized() ? @"on" : @"off", gLLaneNote, rbl2_roleState(@"Dialogue"), rbl2_roleState(@"Music")]; }));
}
static NSString *l_relayout(id s, SEL c) { RBL_MAIN(({ [[RBLane shared] relayoutNow]; @"ok"; })); return l_status(s, c); }
static NSString *l_snap(id s, SEL c, NSString *path) {
    return RBL_MAIN(({
        NSView *tv = rbl2_tv(); NSString *r = @"no view";
        if (tv) { NSView *t = tv.enclosingScrollView ?: tv; NSBitmapImageRep *rep = [t bitmapImageRepForCachingDisplayInRect:t.bounds]; [t cacheDisplayInRect:t.bounds toBitmapImageRep:rep];
            NSData *d = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}]; [d writeToFile:path atomically:YES]; r = [NSString stringWithFormat:@"wrote %lu bytes %@", (unsigned long)d.length, NSStringFromRect(t.bounds)]; }
        r; }));
}
static RBLaneView *rbl2_viewFor(NSString *role) {
    id root = rbm_root(); NSString *u = rbm_resolve(root, role); if (!u) return nil;
    return [RBLane shared].views[rbl2_lc(rbm_nameOf(root, u))];
}
static NSString *l_levelAt(id s, SEL c, double t, NSString *role) {
    return RBL_MAIN(({ id root = rbm_root(); NSString *u = rbm_resolve(root, role); id st = u ? rbm_stack(root, u, NO, NULL) : nil;
        [NSString stringWithFormat:@"%.4f dB (lin %.5f)", st ? rbm_dB(rbm_levelAt(st, t)) : 0, st ? rbm_levelAt(st, t) : 1]; }));
}
// ---- synthesized events through the real window dispatch ----
static NSInteger gLEvNo = 5000;
static NSPoint rbl2_winPoint(RBLaneView *v, double t, double dB) { return [v convertPoint:NSMakePoint([v sx:t], [v yFor:dB]) toView:nil]; }
static NSEvent *rbl2_mouse(NSEventType ty, NSPoint wp, NSWindow *w, NSString *mods, NSInteger clicks) {
    NSEventModifierFlags f = 0; if ([mods containsString:@"opt"]) f |= NSEventModifierFlagOption; if ([mods containsString:@"shift"]) f |= NSEventModifierFlagShift;
    return [NSEvent mouseEventWithType:ty location:wp modifierFlags:f timestamp:[NSProcessInfo processInfo].systemUptime windowNumber:w.windowNumber context:nil eventNumber:gLEvNo++ clickCount:clicks pressure:(ty == NSEventTypeLeftMouseUp ? 0 : 1)];
}
static NSString *l_hit(id s, SEL c, NSString *role, double t, double dB) {
    return RBL_MAIN(({ RBLaneView *v = rbl2_viewFor(role); NSString *r = @"no view";
        if (v && v.window) { NSPoint wp = rbl2_winPoint(v, t, dB); NSView *h = [v.window.contentView hitTest:[v.window.contentView.superview ? v.window.contentView.superview : v.window.contentView convertPoint:wp fromView:nil]];
            r = [NSString stringWithFormat:@"%@ (winpoint %@) isOurs=%d", NSStringFromClass([h class]), NSStringFromPoint(wp), h == v]; }
        r; }));
}
static NSString *l_simClick(id s, SEL c, NSString *mods, NSString *role, double t, double dB) {
    return RBL_MAIN(({ RBLaneView *v = rbl2_viewFor(role); NSString *r = @"no view";
        if (v && v.window) { NSWindow *w = v.window; NSPoint wp = rbl2_winPoint(v, t, dB);
            [w sendEvent:rbl2_mouse(NSEventTypeLeftMouseDown, wp, w, mods, 1)]; [w sendEvent:rbl2_mouse(NSEventTypeLeftMouseUp, wp, w, mods, 1)]; r = gLLast; }
        r; }));
}
static NSString *l_dragBegin(id s, SEL c, NSString *mods, NSString *role, double t, double dB) {
    return RBL_MAIN(({ RBLaneView *v = rbl2_viewFor(role); NSString *r = @"no view";
        if (v && v.window) { NSWindow *w = v.window; [w sendEvent:rbl2_mouse(NSEventTypeLeftMouseDown, rbl2_winPoint(v, t, dB), w, mods, 1)]; r = gLLast; }
        r; }));
}
static NSString *l_dragMove(id s, SEL c, NSString *mods, NSString *role, double t, double dB) {
    return RBL_MAIN(({ RBLaneView *v = rbl2_viewFor(role); NSString *r = @"no view";
        if (v && v.window) { NSWindow *w = v.window; [w sendEvent:rbl2_mouse(NSEventTypeLeftMouseDragged, rbl2_winPoint(v, t, dB), w, mods, 1)]; r = @"moved"; }
        r; }));
}
static NSString *l_dragEnd(id s, SEL c, NSString *mods, NSString *role, double t, double dB) {
    return RBL_MAIN(({ RBLaneView *v = rbl2_viewFor(role); NSString *r = @"no view";
        if (v && v.window) { NSWindow *w = v.window; NSEvent *ev = rbl2_mouse(NSEventTypeLeftMouseUp, rbl2_winPoint(v, t, dB), w, mods, 1); [v mouseUp:ev]; r = gLLast; }   // direct: AppKit drops a synthesized up that arrives in a later run-loop turn than its down
        r; }));
}
static NSString *l_simDrag(id s, SEL c, NSString *mods, NSString *role, double t0, double d0, double t1, double d1, int steps) {
    return RBL_MAIN(({ RBLaneView *v = rbl2_viewFor(role); NSString *r = @"no view";
        if (v && v.window) { NSWindow *w = v.window;
            [w sendEvent:rbl2_mouse(NSEventTypeLeftMouseDown, rbl2_winPoint(v, t0, d0), w, mods, 1)];
            for (int i = 1; i <= steps; i++) { double f = (double)i / steps; [w sendEvent:rbl2_mouse(NSEventTypeLeftMouseDragged, rbl2_winPoint(v, t0 + (t1 - t0) * f, d0 + (d1 - d0) * f), w, mods, 1)]; }
            [w sendEvent:rbl2_mouse(NSEventTypeLeftMouseUp, rbl2_winPoint(v, t1, d1), w, mods, 1)]; r = gLLast; }
        r; }));
}
static NSString *l_simKey(id s, SEL c, NSString *name) {
    return RBL_MAIN(({
        NSString *res = nil;
        if ([name isEqualToString:@"delete"]) {
            BOOL handled = NO;
            for (RBLaneView *v in [RBLane shared].views.allValues) if ([v hasSelection]) { [v deleteSelected]; handled = YES; break; }
            if (!handled) handled = [NSApp sendAction:@selector(deleteBackward:) to:nil from:nil];
            res = [NSString stringWithFormat:@"action delete -> handled=%d last=[%@]", handled, gLLast];
        } else if ([name isEqualToString:@"space"]) {
            BOOL handled = [NSApp sendAction:SEL_("playPause:") to:nil from:nil];
            res = [NSString stringWithFormat:@"action space -> handled=%d", handled];
        } else if ([name hasPrefix:@"cmd-"] || [name hasPrefix:@"action-"]) {
            BOOL isRedo = [name containsString:@"shift"] || [name hasSuffix:@"redo"];
            SEL act = isRedo ? SEL_("redo:") : SEL_("undo:");
            [NSApp.mainMenu update];
            BOOL ok = [NSApp sendAction:act to:nil from:nil];
            res = [NSString stringWithFormat:@"sendAction %@ -> handled=%d target=%@", name, ok, NSStringFromClass([[NSApp targetForAction:act] class])];
        } else {
            res = [NSString stringWithFormat:@"unsupported test action: %@", name];
        }
        res; }));
}
// zoom / scroll through TLK's own API (no menu bridge)
static NSString *l_zoom(id s, SEL c, NSString *what) {
    return RBL_MAIN(({ NSView *tv = rbl2_tv(); NSString *r = @"no view";
        if (tv) { SEL sel = [what isEqualToString:@"in"] ? SEL_("zoomIn:") : [what isEqualToString:@"out"] ? SEL_("zoomOut:") : SEL_("zoomToFit:");
            ((void(*)(id,SEL,id))objc_msgSend)(tv, sel, nil); r = [NSString stringWithFormat:@"%@ -> timePerPixel=%g frame=%@", what, rbl2_tpp(tv), NSStringFromRect(tv.frame)]; }
        r; }));
}
static NSString *l_scroll(id s, SEL c, double x) {
    return RBL_MAIN(({ NSView *tv = rbl2_tv(); NSScrollView *sv = tv.enclosingScrollView; NSString *r = @"no scrollview";
        if (sv) { NSClipView *cv = sv.contentView; [cv scrollToPoint:NSMakePoint(x, cv.bounds.origin.y)]; [sv reflectScrolledClipView:cv]; r = [NSString stringWithFormat:@"visible=%@", NSStringFromRect(tv.visibleRect)]; }
        r; }));
}
static NSString *l_probe(id s, SEL c, NSString *what) {
    return RBL_MAIN(({
        NSView *tv = rbl2_tv(); NSMutableString *o = [NSMutableString string];
        if (!tv) { [o appendString:@"no view"]; }
        else if ([what isEqualToString:@"time"]) {
            for (NSString *sn in @[@"locationRangeForTime:", @"pointForLocation:", @"timeFromLocation:", @"timeForPoint:", @"timePerPixel", @"zoomIn:", @"zoomOut:", @"zoomToFit:"]) {
                Method m = class_getInstanceMethod(object_getClass(tv), SEL_(sn.UTF8String)); [o appendFormat:@"%@ enc=%s\n", sn, m ? method_getTypeEncoding(m) : "MISSING"]; }
            [o appendFormat:@"timePerPixel=%g frame=%@ visible=%@\n", rbl2_tpp(tv), NSStringFromRect(tv.frame), NSStringFromRect(tv.visibleRect)];
            for (NSNumber *t in @[@0, @5, @10, @20]) {
                RBLocRange r = ((RBLocRange(*)(id,SEL,CMTime))objc_msgSend)(tv, SEL_("locationRangeForTime:"), rbm_t(t.doubleValue));
                NSPoint p = ((NSPoint(*)(id,SEL,double))objc_msgSend)(tv, SEL_("pointForLocation:"), r.a);
                CMTime back = ((CMTime(*)(id,SEL,double))objc_msgSend)(tv, SEL_("timeFromLocation:"), r.a);
                CMTime back2 = ((CMTime(*)(id,SEL,NSPoint))objc_msgSend)(tv, SEL_("timeForPoint:"), NSMakePoint(p.x, 0));
                [o appendFormat:@"t=%g loc=(%.2f,%.2f) pointForLocation=(%.2f,%.2f) timeFromLocation=%.4f timeForPoint=%.4f\n", t.doubleValue, r.a, r.b, p.x, p.y, CMTimeGetSeconds(back), CMTimeGetSeconds(back2)];
            }
        } else if ([what isEqualToString:@"editmenu"]) {
            for (NSMenuItem *top in NSApp.mainMenu.itemArray) if ([top.title isEqualToString:@"Edit"]) {
                for (NSMenuItem *it in top.submenu.itemArray) { if ([it.title hasPrefix:@"Undo"] || [it.title hasPrefix:@"Redo"]) {
                    SEL a = it.action; id tgt = it.target ?: [NSApp targetForAction:a to:nil from:it];
                    [o appendFormat:@"'%@' action=%@ target=%@ enabled=%d validates=%d\n", it.title, a ? NSStringFromSelector(a) : @"nil", tgt, it.enabled, tgt && [tgt respondsToSelector:@selector(validateMenuItem:)] ? [tgt validateMenuItem:it] : -1]; } } }
        } else if ([what isEqualToString:@"reload"]) { ((void(*)(id,SEL))objc_msgSend)(tv, SEL_("reloadData")); [o appendString:@"reloaded"];
        } else if ([what isEqualToString:@"nozoomreload"]) { gLReloadOnZoom = NO; [o appendString:@"off"];
        } else if ([what hasPrefix:@"layers:"]) {
            id ll = rbl2_laneLayer(tv.layer, rbl2_lc([what substringFromIndex:7]));
            if (!ll) [o appendString:@"lane layer not found"]; else {
                CALayer *L = ll; [o appendFormat:@"lane layer %@ frame=%@ bounds=%@ hidden=%d sublayers=%lu mask=%@\n", NSStringFromClass([L class]), NSStringFromRect(L.frame), NSStringFromRect(L.bounds), L.hidden, (unsigned long)L.sublayers.count, L.mask];
                for (CALayer *c in L.sublayers) [o appendFormat:@"  %@ frame=%@ hidden=%d opacity=%.2f subs=%lu\n", NSStringFromClass([c class]), NSStringFromRect(c.frame), c.hidden, c.opacity, (unsigned long)c.sublayers.count]; }
        } else if ([what isEqualToString:@"lanes"]) {
            __block void (^w2)(CALayer *, int) = nil; __weak __block void (^weakW2)(CALayer *, int) = nil;
            w2 = ^(CALayer *l, int d) {
                if ([NSStringFromClass([l class]) isEqualToString:@"FFTimelineLaneLayer"]) { id info = msg0(msg0(l, "itemLaneFragment"), "itemLaneInfo");
                    [o appendFormat:@"lane '%@' rectInView=%@ info.bm=%@\n", msg0(info, "name"), NSStringFromRect([tv.layer convertRect:l.bounds fromLayer:l]), msg0(info, "boxMetrics")]; return; }
                void (^strongW2)(CALayer *, int) = weakW2;
                for (CALayer *sl in l.sublayers) if (strongW2) strongW2(sl, d + 1); };
            weakW2 = w2;
            w2(tv.layer, 0); w2 = nil;
            id tl = activeTimeline(); id pres = msg0(tl, "storyPresentation");
            [o appendFormat:@"presentation=%@ organizedMode=%d laneManager=%@\n", [pres class], bool0(pres, "organizedMode"), msg0(pres, "laneManager")];
        }
        [o writeToFile:@"/tmp/rbl2-probe.txt" atomically:YES encoding:NSUTF8StringEncoding error:nil];
        o; }));
}
#endif /* ROLEBUS_TEST_ACCESSORS */

static void rbl2_install(Class meta) {
    Class c = NSClassFromString(@"PETimelineLayoutMetrics");
    Method m = c ? class_getInstanceMethod(c, SEL_("boxMetricsForLane:")) : NULL;
    if (m) { gLOrigBM = (void *)method_getImplementation(m); method_setImplementation(m, (IMP)rbl2_boxMetrics); }
    else rb_log(@"lane: boxMetricsForLane: not found");
    gLApplied = [NSMutableSet set];
#ifdef ROLEBUS_TEST_ACCESSORS
#define M(sel, fn, enc) class_replaceMethod(meta, SEL_(sel), (IMP)fn, enc)
    M("rb_l_selfcheck", l_selfcheck, "@@:"); M("rb_l_show:", l_show, "@@:@"); M("rb_l_hide:", l_hide, "@@:@"); M("rb_l_toggle:", l_toggle, "@@:@"); M("rb_l_status", l_status, "@@:");
    M("rb_l_snap:", l_snap, "@@:@"); M("rb_l_relayout", l_relayout, "@@:"); M("rb_l_hit:atSeconds:dB:", l_hit, "@@:@dd");
    M("rb_l_simClick:role:atSeconds:dB:", l_simClick, "@@:@@dd");
    M("rb_l_simDrag:role:fromSeconds:fromDB:toSeconds:toDB:steps:", l_simDrag, "@@:@@ddddi");
    M("rb_l_dragBegin:role:atSeconds:dB:", l_dragBegin, "@@:@@dd");
    M("rb_l_dragMove:role:atSeconds:dB:", l_dragMove, "@@:@@dd");
    M("rb_l_dragEnd:role:atSeconds:dB:", l_dragEnd, "@@:@@dd");
    M("rb_l_simKey:", l_simKey, "@@:@"); M("rb_l_levelAt:role:", l_levelAt, "@@:d@");
    M("rb_l_probe:", l_probe, "@@:@"); M("rb_l_audioLanes:", l_audioLanes, "@@:@"); M("rb_l_zoom:", l_zoom, "@@:@"); M("rb_l_scroll:", l_scroll, "@@:d");
#undef M
#else
    (void)meta;
#endif
    rb_log(@"lane view installed (hook=%d)", m != NULL);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ if (gEnabled) { [[RBLane shared] startIfNeeded]; rbl2_requestCheck(); [[RBLane shared] relayoutNow]; } });
}
