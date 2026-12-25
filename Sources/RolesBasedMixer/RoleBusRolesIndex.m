// RoleBusRolesIndex: mini mixer in Timeline Index > Roles. Per AUDIO MAIN ROLE row one accessory view (RBRoleAcc) with
// keyframe button (role lane on/off), effects button (same popover as the mixer strip) and a horizontal fader with the live meter.
// #included into RoleBus.m after RoleBusMixerView.m (uses rbx_* helpers, RBBus/RBBusModel, RBLane, RBMixerFxVC).
// Class names renamed per build: -DRBRoleAcc=... -DRBRoleCtl=... -DRBRoleTip=...
//
// Binding: swizzles -[FFDataListLanesOutlineCellView setObjectValue:] (post) and the controller's outlineView:viewForTableColumn:item: (post)
// and timelineIndexOutlineViewDidReloadData: (post: rebinds visible rows). ONE accessory per cell (associated object, never duplicated).
//
// Bridge (class methods on FFAnchoredSequenceAudioSource): rb_r_status rb_r_open rb_r_snap: rb_r_click:role:control: rb_r_drag:role:toDB:
//   rb_r_rebind (walk all rows again) rb_r_count (live accessory count) rb_r_native:role: (call FCP's own row control: enable|arrange|focus|expand)
#import <QuartzCore/QuartzCore.h>

static char kRRAccKey, kRRSavedKey;
static NSString *const kRBLaneNoteName = @"RBLaneDidChangeNotification";

#define RBR_MAIN(...) ({ __block id rr = nil; void (^blk)(void) = ^{ rr = (__VA_ARGS__); }; if ([NSThread isMainThread]) blk(); else dispatch_sync(dispatch_get_main_queue(), blk); rr; })
// ---------- helpers ----------
static NSView *rbr_findView(NSView *v, const char *cls, int depth) {
    if (!v || depth > 40) return nil;
    if ([NSStringFromClass([v class]) isEqualToString:[NSString stringWithUTF8String:cls]]) return v;
    for (NSView *s in v.subviews) { NSView *r = rbr_findView(s, cls, depth + 1); if (r) return r; }
    return nil;
}
static NSView *rbr_outline(void) {
    for (NSWindow *w in [NSApp windows]) { NSView *v = rbr_findView(w.contentView, "FFDataListLanesOutlineView", 0); if (v && !v.isHiddenOrHasHiddenAncestor && v.window) return v; }
    return nil;
}
static id rbr_dataListModule(void) {
    for (NSWindow *w in [NSApp windows]) {
        NSMutableArray *q = [NSMutableArray arrayWithObject:w.contentView];
        while (q.count) { NSView *v = q[0]; [q removeObjectAtIndex:0]; id n = v.nextResponder; if (n && [NSStringFromClass([n class]) isEqualToString:@"FFDataListModule"]) return n; [q addObjectsFromArray:v.subviews]; }
    }
    return nil;
}
// uid of the library's "Master Mix" main role (never creates it), cached 0.5 s
static NSString *rbr_masterRoleUID(void) {
    static NSString *cU; static CFAbsoluteTime cT; static __weak id cSeq; id seq = activeSequence(); CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (cSeq == seq && now - cT < 0.5) return cU; cU = nil;
    @try { id lib = msg0(seq, "library"); for (id r in [msg0(lib, "mainRoles") copy]) if ([nameOfRole(r) isEqual:kMasterMixName]) { cU = uidOfRole(r); break; } } @catch (id e) {}
    cSeq = seq; cT = now; return cU;
}
// main audio role info by lane uid (cached 0.3 s)
static NSDictionary *rbr_roleInfo(NSString *uid) {
    static NSArray *cache; static CFAbsoluteTime t0; static NSString *seq;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent(); id root = rbm_root(); NSString *k = root ? seqKeyOf(root) : @"";
    if (!cache || now - t0 > 0.3 || ![k isEqual:seq]) { cache = rbx_roles(); t0 = now; seq = k; }
    for (NSDictionary *d in cache) if ([d[@"uid"] isEqual:uid]) return d;
    { NSString *mu = root ? rbr_masterRoleUID() : nil; if (mu && [mu isEqual:uid]) return @{ @"uid": kMasterUID, @"name": @"Master Mix", @"master": @YES }; }      // v475: the Master Mix row gets the "fx" tag too
    NSDictionary *sd = root ? subRoleMap(root)[uid] : nil;        // a subrole row: same mini mixer (no lane button)
    if (sd) { NSString *mn = nil; for (NSDictionary *d in cache) if ([d[@"uid"] isEqual:sd[@"main"]]) mn = d[@"name"]; return @{ @"uid": uid, @"name": sd[@"name"], @"sub": @YES, @"main": sd[@"main"], @"mainName": mn ?: sd[@"name"] }; }
    return nil;
}
static NSString *rbr_uidOfCell(NSView *cell) {
    id ov = msg0(cell, "objectValue"); if (!ov) return nil;
    id lane = [ov respondsToSelector:NSSelectorFromString(@"representedObject")] ? msg0(ov, "representedObject") : ov;
    if (!lane) return nil;
    if ([lane respondsToSelector:NSSelectorFromString(@"uid")]) { id u = msg0(lane, "uid"); if ([u isKindOfClass:[NSString class]]) return u; }
    return nil;
}

// ---------- tooltip while dragging ----------
@interface RBRoleTip : NSView @property (copy) NSString *text; @end
@implementation RBRoleTip
- (BOOL)isFlipped { return YES; }
- (void)drawRect:(NSRect)d {
    NSRect b = NSMakeRect(0.5, 0.5, self.bounds.size.width - 1, self.bounds.size.height - 6.5);
    NSBezierPath *p = [NSBezierPath bezierPathWithRect:b];
    [p moveToPoint:NSMakePoint(NSMidX(b) - 3, NSMaxY(b))]; [p lineToPoint:NSMakePoint(NSMidX(b), NSMaxY(b) + 5)]; [p lineToPoint:NSMakePoint(NSMidX(b) + 3, NSMaxY(b))];
    [rbx_rgb(74, 74, 77, 1) setFill]; [p fill]; [rbx_rgb(150, 152, 158, 1) setStroke]; p.lineWidth = 1; [p stroke];
    NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new]; ps.alignment = NSTextAlignmentCenter;
    NSDictionary *a = @{ NSFontAttributeName: [NSFont systemFontOfSize:11 weight:NSFontWeightLight], NSForegroundColorAttributeName: rbx_rgb(235, 236, 240, 1), NSParagraphStyleAttributeName: ps };
    [_text drawInRect:NSMakeRect(0, 2, b.size.width, 14) withAttributes:a];
}
@end

static BOOL rbsm_isDialogueMain(id role); static BOOL rbsm_subMixMain(id role); static BOOL rbsm_flagged(id root, NSString *uid); static void rbsm_toggleFlag(NSString *uid); static BOOL rbsm_tileLit(id root, NSString *uid); static void rbsm_tileClick(NSString *uid);      // RoleBusSubMix.m
// ---------- the accessory ----------
@interface RBRoleAcc : NSView
@property (copy) NSString *uid, *roleName; @property (strong) NSColor *color; @property (strong) RBBus *bus;
@property double levelDB; @property BOOL fxActive, laneOn, isSub, showSm, smOn, smBase, showTag, isMaster; @property int tagState;      // v475: smBase = Dialogue subrole row; showSm = smBase && role mixes on; smOn = that subrole's mix is shown; showTag = "fx" tag
@property (weak) NSLayoutConstraint *widthC;
@property (weak) NSView *cellRef;
- (NSRect)rectFor:(NSString *)c;
- (void)tickMeter; - (void)refreshValues:(double)t; - (void)refreshSlow; - (void)closePopover; - (NSPopover *)popover;
- (void)endDragHard;
- (double)shownPeak;
- (CGFloat)desiredWidth;
@end
static void rbr_widthFor(RBRoleAcc *acc, NSView *container); static NSView *rbr_container(NSView *cell); static NSTextField *rbr_nameLabel(NSView *cell); static void rbr_walk(BOOL unbind);
static NSWindow *gRRTipWin; static RBRoleTip *gRRTipView;
static void rbr_tipHide(void) { if (gRRTipWin) { [gRRTipWin orderOut:nil]; } }

@implementation RBRoleAcc {
    double _dPeak, _hold; CFAbsoluteTime _holdT; double _lastShown; RBBall _bl, _br; BOOL _dragging; double _grab; NSPopover *_pop; BOOL _hover;
}
- (BOOL)isFlipped { return YES; }
- (BOOL)isOpaque { return NO; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (BOOL)mouseDownCanMoveWindow { return NO; }
- (NSPopover *)popover { return _pop; }
- (double)shownPeak { return _dPeak; }
- (NSRect)rectFor:(NSString *)c {
    CGFloat W = self.bounds.size.width, H = self.bounds.size.height;
    BOOL fxOn = rbRowFxOn(), faderOn = rbRowFaderOn();
    // v475 default layout (fader off): [ fx tag ][ sub-mix tile ] right-aligned (tile 22x15, tag 17x14, 3 pt gap)
    if (!faderOn) {
        if ([c isEqual:@"sm"]) return _showSm ? NSMakeRect(W - 22, (H - 15) / 2, 22, 15) : NSZeroRect;
        if ([c isEqual:@"tag"]) return _showTag ? NSMakeRect(W - (_showSm ? 25 : 0) - 18, (H - 15) / 2, 18, 15) : NSZeroRect;
        return NSZeroRect;
    }
    // legacy layout (defaults RBRowFader = YES): [kf][fx button][fader]; the sub-mix tile takes the slot of the keyframe button
    CGFloat o = (rbCustomLaneOn() || _showSm) ? 0 : 21; CGFloat fxw = fxOn ? 0 : 23;
    if ([c isEqual:@"tag"]) return NSZeroRect;
    if ([c isEqual:@"kf"]) return rbCustomLaneOn() ? NSMakeRect(0, 0, 20, H) : NSZeroRect;
    if ([c isEqual:@"sm"]) return _showSm ? NSMakeRect(0, (H - 15) / 2, 22, 15) : NSZeroRect;
    if ([c isEqual:@"fx"]) return fxOn ? NSMakeRect(21 - o, 0, 20, H) : NSZeroRect;
    if ([c isEqual:@"fader"]) return NSMakeRect(44 - o - fxw, 2, MAX(30, W - (44 - o - fxw)), H - 4);
    return NSZeroRect;
}
- (CGFloat)desiredWidth { return (_showSm ? 22 : 0) + (_showTag ? 18 : 0) + ((_showSm && _showTag) ? 3 : 0); }
- (NSView *)hitTest:(NSPoint)p {
    if (self.isHidden) return nil;
    NSPoint q = [self convertPoint:p fromView:self.superview];
    for (NSString *c in @[@"kf", @"sm", @"tag", @"fx", @"fader"]) { NSRect rc = [c isEqual:@"sm"] ? [self smHit] : [self rectFor:c]; if (NSIsEmptyRect(rc)) continue; if (!([c isEqual:@"kf"] && (_isSub || !rbCustomLaneOn())) && !([c isEqual:@"sm"] && !_showSm) && NSPointInRect(q, NSInsetRect(rc, c.length == 5 ? -3 : 0, 0))) return self; }
    return nil;
}
- (double)xForDB:(double)dB { NSRect f = [self rectFor:@"fader"]; return NSMinX(f) + 1 + (f.size.width - 2) * rbl2_dB2f(MIN(dB, kRBLaneMaxDB)); }
- (double)dBForX:(double)x { NSRect f = [self rectFor:@"fader"]; if (f.size.width <= 2.5 || !isfinite(x)) return _levelDB; double fr = (x - NSMinX(f) - 1) / (f.size.width - 2); fr = MAX(0, MIN(1, fr)); return MIN(kRBLaneMaxDB, rbl2_f2dB(fr)); }
- (void)tickMeter {
    if (!rbRowFaderOn()) return;      // v475: no fader / meter on the rows by default
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    rbBallUpdate(&_bl, _bus.meterPeakL, now); rbBallUpdate(&_br, _bus.meterPeakR, now);
    _dPeak = MAX(_bl.v, _br.v); _hold = MAX(_bl.hold, _br.hold);
    BOOL ch = fabs(_dPeak - _lastShown) > 0.002 || fabs(_bl.v - _br.v) > 0.002;
    if (ch || _hold > 0) { _lastShown = _dPeak; self.needsDisplay = YES; }
}
- (void)refreshValues:(double)t { if (_dragging) return; double l = [_bus levelDBAtSeconds:t]; if (fabs(l - _levelDB) > 0.001) { _levelDB = l; self.needsDisplay = YES; } }
- (void)refreshSlow {
    BOOL on = rbui_mixesOn();
    BOOL fx = NO; for (NSDictionary *d in _bus.effects) if ([d[@"enabled"] boolValue]) fx = YES;
    BOOL ln = [[RBLane shownRoles] containsObject:[_roleName lowercaseString]];
    BOOL sm = _smBase && on && (_isSub || rbui_hasMixClip(_uid)), smo = sm && (rbsw_on() && _isSub ? rbsw_subVisible(rbm_root(), _uid) : !rbui_subHidden(_uid));      // v554: role / Master rows only when that mix clip exists
    int ts = (!rbRowFaderOn() && on) ? rbby_tag(_uid) : 0; BOOL tag = ts != 0; if (ts != _tagState) { _tagState = ts; self.needsDisplay = YES; }
    BOOL layoutCh = (sm != _showSm) || (tag != _showTag), smCh = (smo != _smOn);
    if (fx != _fxActive || ln != _laneOn || smCh || layoutCh) { _fxActive = fx; _laneOn = ln; _smOn = smo; _showSm = sm; _showTag = tag; self.needsDisplay = YES; }
    if (layoutCh) { [self updateTips]; NSView *cell = _cellRef; if (cell) rbr_widthFor(self, rbr_container(cell)); }
    else if (smCh) [self updateTips];
    BOOL vis = rbRowFaderOn() || _showSm || _showTag; if (self.hidden == vis) self.hidden = !vis;
    RBMixerFxVC *vc = (RBMixerFxVC *)_pop.contentViewController; if (_pop.shown && vc) [vc reloadRows];
}
- (void)updateTips {
    [self removeAllToolTips];
    if (_showSm) [self addToolTipRect:[self rectFor:@"sm"] owner:self userData:(void *)1];
    if (_showTag) [self addToolTipRect:[self rectFor:@"tag"] owner:self userData:(void *)2];
}
- (NSString *)view:(NSView *)v stringForToolTip:(NSToolTipTag)tag point:(NSPoint)pt userData:(void *)d {
    if ((intptr_t)d == 2) return rbby_tip(_uid, _tagState);
    if ((intptr_t)d == 1) return [NSString stringWithFormat:@"%@ %@", _smOn ? @"Hide" : @"Show", _isMaster ? @"Master Mix" : [(_isSub ? kSubMixPrefix : kMixPrefix) stringByAppendingString:_roleName ?: @""]];
    return nil;
}
- (void)setFrameSize:(NSSize)sz { [super setFrameSize:sz]; if (_showSm || _showTag) [self updateTips]; }
// 2026-11-30 (Brian, option 3 "Mix clip"; replaces the three diamonds, which read as keyframes): shown = role-colour tile with a small clip and its waveform;
// hidden = no tile, the clip's rounded outline in dashes, same outer edge. 22 x 15, y down (flipped view). Geometry: rolemix-probe/visibility-button-gen.py, k == 'clip'.
static void rbr_drawMixClip(NSRect t, NSColor *rc, BOOL lit) {
    CGFloat X = t.origin.x, Y = t.origin.y;
    if (lit) {
        [[rc colorWithAlphaComponent:0.30] setFill]; [[NSBezierPath bezierPathWithRoundedRect:t xRadius:3 yRadius:3] fill];
        NSColor *li = [[rc colorUsingColorSpace:NSColorSpace.sRGBColorSpace] blendedColorWithFraction:0.42 ofColor:[NSColor colorWithSRGBRed:1 green:1 blue:1 alpha:1]] ?: rc;
        [li setFill]; [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(X + 4, Y + 4, 14, 8) xRadius:1.5 yRadius:1.5] fill];
        [rbx_rgb(8, 14, 24, 0.72) setFill]; static const int hs[6] = { 2, 4, 6, 4, 6, 2 };
        for (int i = 0; i < 6; i++) NSRectFillUsingOperation(NSMakeRect(X + 6 + 2 * i, Y + 8 - hs[i] / 2, 1, hs[i]), NSCompositingOperationSourceOver);
        return;
    }
    NSBezierPath *b = [NSBezierPath bezierPath]; CGFloat x0 = X + 4.5, x1 = X + 17.5, y0 = Y + 4.5, y1 = Y + 11.5, r = 1.5, k = r * 0.45;
#define P(x, y) NSMakePoint((x), (y))
    [b moveToPoint:P(x0, Y + 6.5)]; [b lineToPoint:P(x0, y0 + r)]; [b curveToPoint:P(x0 + r, y0) controlPoint1:P(x0, y0 + k) controlPoint2:P(x0 + k, y0)]; [b lineToPoint:P(X + 7, y0)];
    [b moveToPoint:P(X + 9, y0)]; [b lineToPoint:P(X + 13, y0)];
    [b moveToPoint:P(X + 15, y0)]; [b lineToPoint:P(x1 - r, y0)]; [b curveToPoint:P(x1, y0 + r) controlPoint1:P(x1 - k, y0) controlPoint2:P(x1, y0 + k)]; [b lineToPoint:P(x1, Y + 6.5)];
    [b moveToPoint:P(x1, Y + 9.5)]; [b lineToPoint:P(x1, y1 - r)]; [b curveToPoint:P(x1 - r, y1) controlPoint1:P(x1, y1 - k) controlPoint2:P(x1 - k, y1)]; [b lineToPoint:P(X + 15, y1)];
    [b moveToPoint:P(X + 13, y1)]; [b lineToPoint:P(X + 9, y1)];
    [b moveToPoint:P(X + 7, y1)]; [b lineToPoint:P(x0 + r, y1)]; [b curveToPoint:P(x0, y1 - r) controlPoint1:P(x0 + k, y1) controlPoint2:P(x0, y1 - k)]; [b lineToPoint:P(x0, Y + 9.5)];
#undef P
    b.lineWidth = 1; [rbx_rgb(138, 138, 138, 1) setStroke]; [b stroke];
}
- (NSRect)smHit { NSRect r = [self rectFor:@"sm"]; if (!NSIsEmptyRect(r)) { r.origin.y = 0; r.size.height = self.bounds.size.height; } return r; }      // the whole row height is clickable
- (void)drawRect:(NSRect)dirty {
    @try {
        NSColor *rc = _color ?: rbx_fallbackColor(_roleName); CGFloat H = self.bounds.size.height;
        NSColor *ink = rbx_rgb(160, 162, 170, 1);
        // keyframe button: three diamonds, lit (blue tile like the mock-up's lane buttons) when the role lane is shown
        NSRect kg = [self rectFor:@"kf"];
        if (!_isSub && rbCustomLaneOn()) {
        if (_laneOn) { [rbx_rgb(60, 110, 200, 0.55) setFill]; [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(kg, 1, 1) xRadius:4 yRadius:4] fill]; }
        for (int k = 0; k < 3; k++) {
            NSPoint c0 = NSMakePoint(NSMidX(kg) - 5 + k * 5, NSMidY(kg)); NSBezierPath *d = [NSBezierPath bezierPath];
            [d moveToPoint:NSMakePoint(c0.x, c0.y - 3.8)]; [d lineToPoint:NSMakePoint(c0.x + 3, c0.y)]; [d lineToPoint:NSMakePoint(c0.x, c0.y + 3.8)]; [d lineToPoint:NSMakePoint(c0.x - 3, c0.y)]; [d closePath];
            [(_laneOn ? [NSColor whiteColor] : ink) setStroke]; d.lineWidth = 1; [d stroke];
        }
        }
        if (_showSm) { NSRect t = [self backingAlignedRect:[self rectFor:@"sm"] options:NSAlignAllEdgesNearest];      // whole pixels: the dashes must stay sharp on a 1x display
            rbr_drawMixClip(t, rc, _smOn); }
        if (_showTag) { NSRect t = [self rectFor:@"tag"];      // 2026-11-30 (Brian): neutral like FCP's own row icons. No tile (Brian). On = the role name colour; bypassed = dim and struck through; 3 = only a level / pan change (or effects further down): dim
            NSTextField *nl = rbr_nameLabel(_cellRef); NSColor *tc = nl.textColor ?: [NSColor labelColor]; if (_tagState != 1) tc = [tc colorWithAlphaComponent:tc.alphaComponent * 0.5];
            NSDictionary *at = @{ NSFontAttributeName: [NSFont systemFontOfSize:10.5 weight:NSFontWeightSemibold], NSForegroundColorAttributeName: tc, NSObliquenessAttributeName: @0.22 };
            NSSize sz = [@"fx" sizeWithAttributes:at]; [@"fx" drawAtPoint:NSMakePoint(NSMidX(t) - sz.width / 2, NSMidY(t) - sz.height / 2 - 0.5) withAttributes:at];
            if (_tagState == 2) { NSBezierPath *ln = [NSBezierPath bezierPath]; [ln moveToPoint:NSMakePoint(NSMidX(t) - 7, NSMidY(t) + 4.5)]; [ln lineToPoint:NSMakePoint(NSMidX(t) + 7, NSMidY(t) - 4.5)]; ln.lineWidth = 1.2; [(nl.textColor ?: [NSColor labelColor]) setStroke]; [ln stroke]; } }
        // effects button: three slider lines with knobs; lit tile when the bus has an enabled effect
        NSRect fg = [self rectFor:@"fx"]; if (rbRowFxOn()) {
        if (_fxActive) { [rbx_rgb(42, 90, 100, 1) setFill]; [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(fg, 1, 1) xRadius:4 yRadius:4] fill]; }
        NSColor *lc = _fxActive ? rbx_rgb(220, 240, 244, 1) : ink; double knobs[3] = { 0.2, 0.7, 0.45 };
        [lc setFill];
        for (int i = 0; i < 3; i++) {
            double y = fg.origin.y + 4.5 + i * ((H - 9) / 2.0); NSRectFill(NSMakeRect(fg.origin.x + 4, y - 0.6, fg.size.width - 8, 1.2));
            double kx = fg.origin.x + 4 + (fg.size.width - 8) * knobs[i]; [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(kx - 2.2, y - 2.2, 4.4, 4.4)] fill];
        }
        }
        if (rbRowFaderOn()) {
        // fader with meter
        NSRect f = [self rectFor:@"fader"]; NSRect in = NSInsetRect(f, 1, 1);
        [rbx_rgb(17, 17, 18, 1) setFill]; NSRectFill(in);
        {
            double hh = (in.size.height - 1) / 2.0; RBBall *balls[2] = { &_bl, &_br };
            for (int ch = 0; ch < 2; ch++) {
                double frac = rbx_meterFrac(balls[ch]->v); NSRect row = NSMakeRect(in.origin.x, in.origin.y + ch * (hh + 1), in.size.width, hh);
                if (frac > 0) {
                    NSRect bar = NSMakeRect(row.origin.x, row.origin.y, in.size.width * frac, hh); [rbx_rgb(64, 160, 52, 1) setFill]; NSRectFill(bar);
                    double hotX = in.origin.x + in.size.width * rbl2_dB2f(-3);
                    if (NSMaxX(bar) > hotX) { [rbx_rgb(235, 130, 30, 1) setFill]; NSRectFill(NSMakeRect(hotX, bar.origin.y, NSMaxX(bar) - hotX, hh)); }
                }
                if (balls[ch]->hold > 0.0005) { double hx = in.origin.x + in.size.width * rbx_meterFrac(balls[ch]->hold); [rbx_rgb(210, 232, 200, 0.9) setFill]; NSRectFill(NSMakeRect(hx - 0.5, row.origin.y, 1.2, hh)); }
            }
        }
        NSBezierPath *ol = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(f, 0.5, 0.5) xRadius:2 yRadius:2]; [rc setStroke]; ol.lineWidth = 1; [ol stroke];
        double fx = [self xForDB:_levelDB];
        if (_dragging || _hover) {
            NSBezierPath *tb = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(fx - 4.5, f.origin.y - 1.5, 9, f.size.height + 3) xRadius:3 yRadius:3];
            [rbx_rgb(34, 34, 36, 0.55) setFill]; [tb fill]; [rbx_rgb(165, 167, 172, 1) setStroke]; tb.lineWidth = 1.2; [tb stroke];
        }
        [rbx_rgb(200, 202, 208, 1) setFill]; NSRectFill(NSMakeRect(fx - 1, f.origin.y, 2, f.size.height));
        }
    } @catch (id e) { rb_log(@"roles acc draw exception %@", e); }
}
- (void)updateTrackingAreas {
    for (NSTrackingArea *t in [self.trackingAreas copy]) [self removeTrackingArea:t];
    [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:self.bounds options:NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect owner:self userInfo:nil]];
    [super updateTrackingAreas];
}
- (void)mouseEntered:(NSEvent *)e { _hover = YES; self.needsDisplay = YES; }
- (void)mouseExited:(NSEvent *)e { _hover = NO; self.needsDisplay = YES; }
- (void)applyDB:(double)dB {
    if (!isfinite(dB)) { rb_log(@"roles fader: non-finite dB ignored"); return; }
    if (dB < -99) dB = -100;
    if (![[RBBusModel faderSetDB:dB currentDB:_levelDB forRole:_uid] isEqual:@"edit pending"]) return;
    _levelDB = dB; self.needsDisplay = YES; [self showTip];
}
- (void)showTip {
    if (!self.window) return;
    if (!gRRTipWin) {
        gRRTipView = [[RBRoleTip alloc] initWithFrame:NSMakeRect(0, 0, 52, 26)];
        gRRTipWin = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 52, 26) styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel backing:NSBackingStoreBuffered defer:NO];
        gRRTipWin.opaque = NO; gRRTipWin.backgroundColor = [NSColor clearColor]; gRRTipWin.hasShadow = NO; gRRTipWin.level = NSFloatingWindowLevel; gRRTipWin.ignoresMouseEvents = YES; gRRTipWin.releasedWhenClosed = NO;
        gRRTipWin.contentView = gRRTipView;
    }
    gRRTipView.text = rbx_dbText(_levelDB); [gRRTipView setNeedsDisplay:YES];
    NSRect f = [self rectFor:@"fader"]; NSPoint p = [self convertPoint:NSMakePoint([self xForDB:_levelDB], f.origin.y) toView:nil];
    NSPoint sp = [self.window convertPointToScreen:p];
    [gRRTipWin setFrameOrigin:NSMakePoint(sp.x - 26, sp.y + 3)]; [gRRTipWin orderFront:nil];
}
- (void)mouseDown:(NSEvent *)e {
    @try {
        NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
        if (!_isSub && rbCustomLaneOn() && NSPointInRect(p, [self rectFor:@"kf"])) {
            [RBLane setShown:!_laneOn forRole:_roleName]; [self refreshSlow]; return;
        }
        if (_showSm && NSPointInRect(p, [self smHit])) { NSEventModifierFlags mf = e.modifierFlags; if (rbsw_on()) rbsw_tile(_uid, (mf & NSEventModifierFlagCommand) ? 2 : (mf & NSEventModifierFlagOption) ? 1 : 0); else if (mf & NSEventModifierFlagCommand) rbui_toggleAllSubs(); else if (mf & NSEventModifierFlagOption) rbui_isolateSub(_uid); else rbui_toggleSub(_uid); [self refreshSlow]; return; }      // v634: Option = only this, Command = all off / on (like FCP's role checkbox)      // v475: show / hide this subrole's mix clip (view filter)
        if (_showTag && NSPointInRect(p, [self rectFor:@"tag"])) { BOOL opt = (e.modifierFlags & NSEventModifierFlagOption) != 0; NSString *result = rbby_click(_uid, opt); if ([result hasPrefix:@"ERR"]) { rb_log(@"%@", result); NSBeep(); } rbr_walk(NO); return; }      // 2026-11-30: bypass (RoleBusBypass.m)
        if (!rbRowFaderOn()) return;
        if (!rbui_hasMixClip(_uid)) { NSBeep(); return; }      // v633: row fader / fx only edit this row's shown mix
        if (NSPointInRect(p, [self rectFor:@"fx"])) { [self showFx]; return; }
        NSRect f = [self rectFor:@"fader"];
        if (NSPointInRect(p, NSInsetRect(f, -3, 0))) {
            static NSTimeInterval lastT; static NSPoint lastP; BOOL dbl = e.clickCount >= 2 || (lastT > 0 && e.timestamp - lastT < [NSEvent doubleClickInterval] && hypot(p.x - lastP.x, p.y - lastP.y) < 6); lastT = dbl ? 0 : e.timestamp; lastP = p;
            if (dbl) { [RBBusModel beginEdit:@"Set Bus Level"]; [self applyDB:0]; [RBBusModel endEdit]; rbr_tipHide(); return; }
            double hx = [self xForDB:_levelDB]; _grab = fabs(p.x - hx) <= 6 ? (p.x - hx) : 0;
            _dragging = YES; [RBBusModel beginEdit:@"Set Bus Level"];
            if (fabs(p.x - hx) > 6) [self applyDB:[self dBForX:p.x]]; else [self showTip];
            self.needsDisplay = YES;
        }
    } @catch (id x) { rb_log(@"roles acc mouseDown exception %@", x); [self endDragHard]; }
}
- (void)mouseDragged:(NSEvent *)e {
    if (!_dragging) return;
    @try { NSPoint p = [self convertPoint:e.locationInWindow fromView:nil]; [self applyDB:[self dBForX:p.x - _grab]]; }
    @catch (id x) { rb_log(@"roles acc drag exception %@", x); [self endDragHard]; }
}
- (void)endDragHard { if (_dragging) { _dragging = NO; [RBBusModel endEdit]; self.needsDisplay = YES; } rbr_tipHide(); }
- (void)mouseUp:(NSEvent *)e { @try { [self endDragHard]; } @catch (id x) { rb_log(@"roles acc mouseUp exception %@", x); } }
- (void)viewWillMoveToWindow:(NSWindow *)w { if (!w) { [self endDragHard]; [self closePopover]; } }
- (void)closePopover { if (_pop) { [_pop close]; _pop = nil; } }
- (void)showFx {
    if (_pop.shown) { [self closePopover]; return; }
    RBMixerFxVC *vc = [RBMixerFxVC new]; vc.uid = _uid; vc.roleName = _roleName; [vc view]; [vc reloadRows];
    _pop = [[NSPopover alloc] init]; _pop.behavior = NSPopoverBehaviorTransient; _pop.contentViewController = vc; _pop.animates = NO; vc.pop = _pop; [vc reloadRows];
    [_pop showRelativeToRect:[self rectFor:@"fx"] ofView:self preferredEdge:NSRectEdgeMaxY];
}
@end

// ---------- controller ----------
@interface RBRoleCtl : NSObject
+ (instancetype)shared;
- (void)start; - (void)stop;
- (void)register:(RBRoleAcc *)a;
- (NSArray *)all;
@end
static void rbr_bind(NSView *cell);
static void rbr_unbind(NSView *cell);
static void rbr_walk(BOOL unbind);
static NSString *gRRLastBind = @"";

@implementation RBRoleCtl {
    NSHashTable *_accs; NSTimer *_timer; BOOL _obs; int _ticks; double _lastT;
}
+ (instancetype)shared { static RBRoleCtl *s; static dispatch_once_t o; dispatch_once(&o, ^{ s = [RBRoleCtl new]; s->_accs = [NSHashTable weakObjectsHashTable]; }); return s; }
- (void)register:(RBRoleAcc *)a { [_accs addObject:a]; }
- (NSArray *)all { return _accs.allObjects; }
- (void)start {
    if (!gEnabled) return;
    if (!_timer) { _timer = [NSTimer timerWithTimeInterval:0.06 target:self selector:@selector(tick:) userInfo:nil repeats:YES]; [[NSRunLoop mainRunLoop] addTimer:_timer forMode:NSRunLoopCommonModes]; }
    if (!_obs) {
        _obs = YES; NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserver:self selector:@selector(modelNote:) name:kRBNote object:nil];
        [nc addObserver:self selector:@selector(slowNote:) name:kRBLaneNoteName object:nil];
        for (NSString *n in @[@"activeRootItemDidChange", @"PEActivePlayerModuleDidChangeNotification", @"FFSequenceEditedNotification", @"FFTimelineIndexDidReloadArrangedItemsNotification"]) [nc addObserver:self selector:@selector(slowNote:) name:n object:nil];
    }
}
- (void)stop {
    [_timer invalidate]; _timer = nil;
    if (_obs) { _obs = NO; [[NSNotificationCenter defaultCenter] removeObserver:self]; }
}
- (void)modelNote:(NSNotification *)n { for (RBRoleAcc *a in _accs.allObjects) { [a refreshValues:rbx_now()]; [a refreshSlow]; } }
- (void)slowNote:(NSNotification *)n { if (!gEnabled) return; dispatch_async(dispatch_get_main_queue(), ^{ rbr_walk(NO); }); }
- (void)tick:(NSTimer *)t {
    if (!gEnabled) { [self stop]; return; }
    @try {
        _ticks++; NSArray *all = _accs.allObjects; if (!all.count) return;
        double now = rbx_now(); BOOL playing = bool0(activeTimeline(), "isPlaying"); BOOL moved = fabs(now - _lastT) > 1e-4; _lastT = now;
        BOOL slow = (_ticks % 8 == 0);
        for (RBRoleAcc *a in all) {
            if (!a.window || a.isHiddenOrHasHiddenAncestor) continue;
            [a tickMeter]; if (rbRowFaderOn() && (moved || playing)) [a refreshValues:now]; if (slow) [a refreshSlow];
        }
        if (_ticks % 16 == 0) rbr_walk(NO);       // cheap: widths, stray cells
    } @catch (id e) { rb_log(@"roles tick exception %@", e); }
}
@end

// ---------- binding ----------
typedef struct { __unsafe_unretained NSLayoutConstraint *nameC, *trailC; } RBRSaved;
static NSTextField *rbr_nameLabel(NSView *cell) {
    id c = msg0(cell, "containerView"); if (![c isKindOfClass:[NSView class]]) return nil;
    for (NSView *v in ((NSView *)c).subviews) if ([NSStringFromClass([v class]) isEqualToString:@"NSTextField"]) return (NSTextField *)v;
    return nil;
}
static NSView *rbr_container(NSView *cell) { id c = msg0(cell, "containerView"); return [c isKindOfClass:[NSView class]] ? c : cell; }
static void rbr_deactivateConstraints(NSView *cell) {
    NSMutableDictionary *sv = objc_getAssociatedObject(cell, &kRRSavedKey);
    for (NSLayoutConstraint *c in sv[@"constraints"]) c.active = NO;
    [sv removeObjectForKey:@"constraints"];
    NSTextField *nm = rbr_nameLabel(cell); if (nm && sv[@"lb"]) nm.lineBreakMode = (NSLineBreakMode)[sv[@"lb"] integerValue];
}
static void rbr_unbind(NSView *cell) {
    RBRoleAcc *acc = objc_getAssociatedObject(cell, &kRRAccKey);
    rbr_deactivateConstraints(cell);
    if (acc) { [acc endDragHard]; [acc closePopover]; [acc removeFromSuperview]; objc_setAssociatedObject(cell, &kRRAccKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
}
static void rbr_widthFor(RBRoleAcc *acc, NSView *container) {
    CGFloat w;
    if (!rbRowFaderOn()) w = [acc desiredWidth];      // v475: fx tag + sub-mix tile only
    else { CGFloat cw = container.bounds.size.width; CGFloat fw = MAX(50, MIN(90, 70 + (cw - 290))); w = ((rbCustomLaneOn() || acc.showSm) ? 44 : 23) - (rbRowFxOn() ? 0 : 23) + fw; }
    if (acc.widthC && fabs(acc.widthC.constant - w) > 0.5) acc.widthC.constant = w;
}
static void rbr_bind(NSView *cell) {
    @try {
        if (!cell || ![cell respondsToSelector:NSSelectorFromString(@"containerView")]) return;
        RBRoleAcc *acc = objc_getAssociatedObject(cell, &kRRAccKey);
        NSString *uid = gEnabled ? rbr_uidOfCell(cell) : nil; NSDictionary *info = uid ? rbr_roleInfo(uid) : nil;
        if (!info) {                                       // non-audio row, subrole, caption row, plugin off: nothing of ours
            if (acc) { acc.hidden = YES; rbr_deactivateConstraints(cell); }
            return;
        }
        NSView *cont = rbr_container(cell); NSTextField *nm = rbr_nameLabel(cell); NSView *arr = msg0(cell, "arrangeButton");
        if (!acc) {
            acc = [[RBRoleAcc alloc] initWithFrame:NSMakeRect(100, 5, 114, 18)]; acc.translatesAutoresizingMaskIntoConstraints = NO;
            [cont addSubview:acc]; objc_setAssociatedObject(cell, &kRRAccKey, acc, OBJC_ASSOCIATION_RETAIN_NONATOMIC); [[RBRoleCtl shared] register:acc];
            acc.cellRef = cell;
        }
        NSString *busUID = info[@"uid"];      // v475: the Master Mix row reports kMasterUID here
        if (![acc.uid isEqual:busUID]) { [acc closePopover]; acc.uid = busUID; acc.roleName = info[@"name"]; acc.isMaster = [info[@"master"] boolValue]; acc.color = acc.isMaster ? rbx_rgb(154, 160, 170, 1) : ([info[@"sub"] boolValue] ? rbx_roleColor(info[@"main"], info[@"mainName"]) : rbx_roleColor(uid, info[@"name"])); acc.bus = [RBBus busForUID:busUID]; [acc updateTips]; }
        acc.isSub = [info[@"sub"] boolValue];
        { id rt = rbm_root(); id srole = (acc.isSub && rt) ? subRoleMap(rt)[busUID][@"role"] : nil; BOOL sm = (srole && rbsm_subMixMain(srole)) || (!acc.isSub && !acc.isMaster);      /* v558 (Brian): no tile on the Master Mix row */ if (sm != acc.smBase) { acc.smBase = sm; acc.needsDisplay = YES; } }
        acc.cellRef = cell;
        NSMutableDictionary *sv = objc_getAssociatedObject(cell, &kRRSavedKey); if (!sv) { sv = [NSMutableDictionary dictionary]; objc_setAssociatedObject(cell, &kRRSavedKey, sv, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
        if (!sv[@"constraints"]) {
            NSMutableArray *cs = [NSMutableArray array];
            NSLayoutConstraint *w = [acc.widthAnchor constraintEqualToConstant:(rbRowFaderOn() ? (((rbCustomLaneOn() || acc.showSm) ? 114 : 93) - (rbRowFxOn() ? 0 : 23)) : 0)]; acc.widthC = w; [cs addObject:w];
            [cs addObject:[acc.heightAnchor constraintEqualToConstant:(rbRowFaderOn() ? 18 : 25)]];
            [cs addObject:[acc.centerYAnchor constraintEqualToAnchor:cont.centerYAnchor constant:1]];
            if (arr && arr.superview == cont) [cs addObject:[acc.trailingAnchor constraintEqualToAnchor:arr.leadingAnchor constant:-4]];
            else [cs addObject:[acc.trailingAnchor constraintEqualToAnchor:cont.trailingAnchor constant:-86]];
            if (nm && nm.superview == cont) {
                if (!sv[@"lb"]) sv[@"lb"] = @(nm.lineBreakMode);
                nm.lineBreakMode = NSLineBreakByTruncatingTail;
                NSLayoutConstraint *nc = [nm.trailingAnchor constraintLessThanOrEqualToAnchor:acc.leadingAnchor constant:-4]; [cs addObject:nc];
            }
            [NSLayoutConstraint activateConstraints:cs]; sv[@"constraints"] = cs;
        }
        acc.levelDB = [acc.bus levelDBAtSeconds:rbx_now()]; [acc refreshSlow]; rbr_widthFor(acc, cont); acc.needsDisplay = YES;
    } @catch (id e) { rb_log(@"roles bind exception %@", e); }
}
static void rbr_walk(BOOL unbind) {
    @try {
        NSView *ov = rbr_outline(); if (!ov) return;
        NSInteger n = ((NSInteger(*)(id,SEL))objc_msgSend)(ov, SEL_("numberOfRows"));
        for (NSInteger r = 0; r < n; r++) {
            NSView *cell = ((id(*)(id,SEL,NSInteger,NSInteger,BOOL))objc_msgSend)(ov, SEL_("viewAtColumn:row:makeIfNecessary:"), 0, r, NO);
            if (!cell) continue; if (unbind) rbr_unbind(cell); else { rbr_bind(cell); if (objc_getAssociatedObject(cell, &kRRAccKey)) [cell layoutSubtreeIfNeeded]; }
        }
        // cells outside the visible rows that still carry an accessory (reused/offscreen): handled when they are rebound
        if (unbind) for (RBRoleAcc *a in [[RBRoleCtl shared] all]) { if (a.cellRef) rbr_unbind(a.cellRef); }
    } @catch (id e) { rb_log(@"roles walk exception %@", e); }
}
static IMP gRRSetOV, gRRViewFor, gRRReload;
static void rbr_hookSetOV(id self, SEL _cmd, id v) { ((void(*)(id,SEL,id))gRRSetOV)(self, _cmd, v); @try { if (gEnabled) rbr_bind(self); } @catch (id e) {} }
static id rbr_hookViewFor(id self, SEL _cmd, id ov, id col, id item) {
    id r = ((id(*)(id,SEL,id,id,id))gRRViewFor)(self, _cmd, ov, col, item);
    @try { if (gEnabled && [r isKindOfClass:[NSView class]]) rbr_bind(r); } @catch (id e) {}
    return r;
}
static void rbr_hookReload(id self, SEL _cmd, id n) {
    ((void(*)(id,SEL,id))gRRReload)(self, _cmd, n);
    @try { if (gEnabled) dispatch_async(dispatch_get_main_queue(), ^{ rbr_walk(NO); }); } @catch (id e) {}
}
static void rbr_enabledChanged(BOOL on) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (on) { [[RBRoleCtl shared] start]; rbr_walk(NO); }
        else { rbr_walk(YES); [[RBRoleCtl shared] stop]; rbr_tipHide(); }
    });
}

// ---------- bridge ----------
#ifdef ROLEBUS_TEST_ACCESSORS
static NSString *r_status(id s, SEL c) {
    return RBR_MAIN(({
        NSView *ov = rbr_outline(); NSMutableString *o = [NSMutableString string];
        id mod = rbr_dataListModule();
        [o appendFormat:@"enabled=%d outline=%@ frame=%@ module=%@ curMode=%ld accs(live)=%lu\n", gEnabled, ov ? @"yes" : @"no", ov ? NSStringFromRect(ov.frame) : @"-", mod ? @"yes" : @"no", mod ? (long)((NSInteger(*)(id,SEL))objc_msgSend)(mod, SEL_("curMode")) : -1L, (unsigned long)[[RBRoleCtl shared] all].count];
        if (ov) {
            NSInteger n = ((NSInteger(*)(id,SEL))objc_msgSend)(ov, SEL_("numberOfRows")); NSInteger bound = 0, dup = 0;
            for (NSInteger r = 0; r < n; r++) {
                NSView *cell = ((id(*)(id,SEL,NSInteger,NSInteger,BOOL))objc_msgSend)(ov, SEL_("viewAtColumn:row:makeIfNecessary:"), 0, r, NO);
                if (!cell) { [o appendFormat:@"row %ld: (no cell)\n", (long)r]; continue; }
                int cnt = 0; for (NSView *v in rbr_container(cell).subviews) if ([v isKindOfClass:[RBRoleAcc class]]) cnt++;
                RBRoleAcc *a = objc_getAssociatedObject(cell, &kRRAccKey); NSTextField *nm = rbr_nameLabel(cell); NSView *arr = msg0(cell, "arrangeButton");
                if (a && !a.hidden) bound++; if (cnt > 1) dup++;
                [o appendFormat:@"row %ld: %@ cell=%@ uid=%@ acc=%@ hidden=%d frame=%@ name=%@ nameFrame=%@ arrange=%@ lane=%d fx=%d lvl=%.2f peakShown=%.4f accsInCell=%d\n", (long)r, nm.stringValue, NSStringFromRect(cell.frame), rbr_uidOfCell(cell) ?: @"-", a ? @"yes" : @"no", a.hidden, a ? NSStringFromRect(a.frame) : @"-", nm ? @"" : @"-", nm ? NSStringFromRect(nm.frame) : @"-", arr ? NSStringFromRect(arr.frame) : @"-", a.laneOn, a.fxActive, a.levelDB, a.shownPeak, cnt];
            }
            [o appendFormat:@"bound=%ld duplicates=%ld\n", (long)bound, (long)dup];
        }
        o; }));
}
static NSString *r_open(id s, SEL c) {
    return RBR_MAIN(({
        NSString *r = @"";
        if (!rbr_dataListModule()) { @try { id ec = msg0([NSApp delegate], "activeEditorContainer"); ((void(*)(id,SEL,id))objc_msgSend)(ec, SEL_("toggleTimelineIndex:"), nil); r = @"toggled index; "; } @catch (id e) { r = [NSString stringWithFormat:@"toggle exc %@; ", e]; } }
        id mod = rbr_dataListModule();
        if (mod) { @try { ((void(*)(id,SEL,NSInteger))objc_msgSend)(mod, SEL_("setCurMode:"), 2); r = [r stringByAppendingFormat:@"setCurMode:2 -> curMode=%ld", (long)((NSInteger(*)(id,SEL))objc_msgSend)(mod, SEL_("curMode"))]; } @catch (id e) { r = [r stringByAppendingFormat:@"mode exc %@", e]; } }
        else r = [r stringByAppendingString:@"no FFDataListModule (index not shown yet, retry)"];
        r; }));
}
static NSString *r_rebind(id s, SEL c) { return RBR_MAIN(({ rbr_walk(NO); @"rebound"; })); }
static NSString *r_count(id s, SEL c) {
    return RBR_MAIN(({ NSView *ov = rbr_outline(); NSUInteger n = 0; NSMutableArray *st = ov ? [NSMutableArray arrayWithObject:ov] : [NSMutableArray array];
        while (st.count) { NSView *v = st[0]; [st removeObjectAtIndex:0]; if ([v isKindOfClass:[RBRoleAcc class]]) n++; [st addObjectsFromArray:v.subviews]; }
        [NSString stringWithFormat:@"accessories in outline view tree=%lu; registered=%lu", (unsigned long)n, (unsigned long)[[RBRoleCtl shared] all].count]; }));
}
static NSString *r_snap(id s, SEL c, NSString *path) {
    return RBR_MAIN(({
        NSView *ov = rbr_outline(); NSString *r = @"no outline";
        if (ov) {
            NSScrollView *sv = ov.enclosingScrollView; NSView *src = sv ?: ov; NSRect b = src.bounds;
            NSBitmapImageRep *rep = [src bitmapImageRepForCachingDisplayInRect:b]; [src cacheDisplayInRect:b toBitmapImageRep:rep];
            if (gRRTipWin.isVisible && src.window) {       // composite the tooltip window
                NSRect wf = [src convertRect:b toView:nil]; NSRect sf = [src.window convertRectToScreen:wf]; NSRect tf = gRRTipWin.frame;
                NSBitmapImageRep *tr = [gRRTipView bitmapImageRepForCachingDisplayInRect:gRRTipView.bounds]; [gRRTipView cacheDisplayInRect:gRRTipView.bounds toBitmapImageRep:tr];
                NSGraphicsContext *g = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep]; [NSGraphicsContext saveGraphicsState]; [NSGraphicsContext setCurrentContext:g];
                double x = tf.origin.x - sf.origin.x, y = tf.origin.y - sf.origin.y;   // bitmap is unflipped (origin bottom-left) like the screen
                NSImage *ti = [[NSImage alloc] initWithSize:tf.size]; [ti addRepresentation:tr]; [ti drawInRect:NSMakeRect(x, y, tf.size.width, tf.size.height)];
                [NSGraphicsContext restoreGraphicsState];
            }
            NSData *d = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}]; [d writeToFile:path atomically:YES];
            r = [NSString stringWithFormat:@"wrote %lu bytes %@", (unsigned long)d.length, NSStringFromRect(b)];
        }
        r; }));
}
static RBRoleAcc *rbr_accForRole(NSString *role, NSView **cellOut) {
    NSView *ov = rbr_outline(); if (!ov) return nil;
    NSInteger n = ((NSInteger(*)(id,SEL))objc_msgSend)(ov, SEL_("numberOfRows"));
    for (NSInteger r = 0; r < n; r++) {
        NSView *cell = ((id(*)(id,SEL,NSInteger,NSInteger,BOOL))objc_msgSend)(ov, SEL_("viewAtColumn:row:makeIfNecessary:"), 0, r, YES);
        RBRoleAcc *a = objc_getAssociatedObject(cell, &kRRAccKey);
        if (a && !a.hidden && ([a.roleName caseInsensitiveCompare:role] == NSOrderedSame || [a.uid isEqual:role])) { ((void(*)(id,SEL,NSInteger))objc_msgSend)(ov, SEL_("scrollRowToVisible:"), r); if (cellOut) *cellOut = cell; return a; }
    }
    return nil;
}
static NSString *r_click(id s, SEL c, NSString *role, NSString *control) {
    return RBR_MAIN(({ NSString *r = @"no accessory"; RBRoleAcc *a = rbr_accForRole(role, NULL);
        if (a && a.window) { [a.window layoutIfNeeded]; NSRect rc = [a rectFor:control]; NSPoint wp = [a convertPoint:NSMakePoint(NSMidX(rc), NSMidY(rc)) toView:nil]; NSWindow *w = a.window;
            NSView *hit = [w.contentView hitTest:[w.contentView convertPoint:wp fromView:nil]];
            [w sendEvent:rbx_mouse(NSEventTypeLeftMouseDown, wp, w, 1)]; [w sendEvent:rbx_mouse(NSEventTypeLeftMouseUp, wp, w, 1)];
            r = [NSString stringWithFormat:@"clicked %@ (hit=%@)", control, hit == (NSView *)a ? @"ours" : NSStringFromClass([hit class])]; }
        r; }));
}
static NSString *r_dblclick(id s, SEL c, NSString *role) {
    return RBR_MAIN(({ NSString *r = @"no accessory"; RBRoleAcc *a = rbr_accForRole(role, NULL);
        if (a && a.window) { NSRect rc = [a rectFor:@"fader"]; NSPoint wp = [a convertPoint:NSMakePoint(NSMidX(rc), NSMidY(rc)) toView:nil]; NSWindow *w = a.window;
            [w sendEvent:rbx_mouse(NSEventTypeLeftMouseDown, wp, w, 1)]; [w sendEvent:rbx_mouse(NSEventTypeLeftMouseUp, wp, w, 1)];
            [w sendEvent:rbx_mouse(NSEventTypeLeftMouseDown, wp, w, 2)]; [w sendEvent:rbx_mouse(NSEventTypeLeftMouseUp, wp, w, 2)]; r = @"double-clicked fader"; }
        r; }));
}
static NSString *r_drag(id s, SEL c, NSString *role, double toDB, BOOL release) {
    return RBR_MAIN(({ NSString *r = @"no accessory"; RBRoleAcc *a = rbr_accForRole(role, NULL);
        if (a && a.window) { NSWindow *w = a.window; double d0 = a.levelDB; NSRect f = [a rectFor:@"fader"]; double y = NSMidY(f); int steps = 8;
            NSPoint p0 = [a convertPoint:NSMakePoint([a xForDB:d0], y) toView:nil];
            [w sendEvent:rbx_mouse(NSEventTypeLeftMouseDown, p0, w, 1)];
            for (int i = 1; i <= steps; i++) { double dB = d0 + (toDB - d0) * i / steps; NSPoint p = [a convertPoint:NSMakePoint([a xForDB:dB], y) toView:nil]; [w sendEvent:rbx_mouse(NSEventTypeLeftMouseDragged, p, w, 1)]; }
            if (release) { NSPoint p1 = [a convertPoint:NSMakePoint([a xForDB:toDB], y) toView:nil]; [w sendEvent:rbx_mouse(NSEventTypeLeftMouseUp, p1, w, 1)]; }
            r = [NSString stringWithFormat:@"dragged %.2f -> %.2f; acc shows %.2f; released=%d", d0, toDB, a.levelDB, release]; }
        r; }));
}
static NSString *r_dragHold(id s, SEL c, NSString *role, double toDB) { return r_drag(s, c, role, toDB, NO); }
static NSString *r_dragDo(id s, SEL c, NSString *role, double toDB) { return r_drag(s, c, role, toDB, YES); }
static NSString *r_release(id s, SEL c, NSString *role) {
    return RBR_MAIN(({ NSString *r = @"no accessory"; RBRoleAcc *a = rbr_accForRole(role, NULL);
        if (a && a.window) { NSWindow *w = a.window; NSRect f = [a rectFor:@"fader"]; NSPoint p = [a convertPoint:NSMakePoint([a xForDB:a.levelDB], NSMidY(f)) toView:nil]; [w sendEvent:rbx_mouse(NSEventTypeLeftMouseUp, p, w, 1)]; r = @"released"; }
        r; }));
}
// FCP's own row controls: enable | arrange | focus | expand
static NSString *r_native(id s, SEL c, NSString *which, NSString *role) {
    return RBR_MAIN(({ NSString *r = @"no cell"; NSView *cell = nil; RBRoleAcc *a = rbr_accForRole(role, &cell);
        if (cell) { NSString *sel = [which isEqual:@"enable"] ? @"enableButton" : [which isEqual:@"arrange"] ? @"arrangeButton" : [which isEqual:@"focus"] ? @"focusButton" : @"glyphExpandCollapseButton";
            NSButton *b = msg0(cell, sel.UTF8String);
            if (b) { NSString *st0 = [NSString stringWithFormat:@"state=%ld", (long)b.state]; [b performClick:nil]; r = [NSString stringWithFormat:@"%@ before %@ after state=%ld hidden=%d frame=%@", which, st0, (long)b.state, b.hidden, NSStringFromRect(b.frame)]; }
            else r = @"no such button"; }
        (void)a; r; }));
}
static NSString *r_snapPopover(id s, SEL c, NSString *path) {
    return RBR_MAIN(({ NSString *r = @"no popover";
        for (RBRoleAcc *a in [[RBRoleCtl shared] all]) if (a.popover.shown) {
            RBMixerFxVC *vc = [RBMixerFxVC new]; vc.uid = a.uid; vc.roleName = a.roleName; [vc view]; @try { id live = [(id)a.popover.contentViewController valueForKey:@"_open"]; if (live) [vc setValue:[live mutableCopy] forKey:@"_open"]; } @catch (id e) {} [vc reloadRows];
            NSRect fr = vc.view.frame; NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(-5000, -5000, fr.size.width, fr.size.height) styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
            w.releasedWhenClosed = NO; w.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua]; w.backgroundColor = rbx_rgb(40, 40, 43, 1);
            NSView *host = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, fr.size.width, fr.size.height)]; w.contentView = host; NSBox *bg = [[NSBox alloc] initWithFrame:host.bounds]; bg.boxType = NSBoxCustom; bg.borderWidth = 0; bg.fillColor = rbx_rgb(44, 44, 47, 1); [host addSubview:bg]; [host addSubview:vc.view]; vc.view.frame = host.bounds; [w displayIfNeeded];
            r = rbx_snapView(host, path); [w close];
            NSRect pf = a.popover.contentViewController.view.window.frame; NSRect rowS = [a.window convertRectToScreen:[a convertRect:a.bounds toView:nil]];
            r = [r stringByAppendingFormat:@"; popover window %@ anchor row (screen) %@ shown=%d", NSStringFromRect(pf), NSStringFromRect(rowS), a.popover.shown]; }
        r; }));
}
static NSString *r_closePopover(id s, SEL c) { return RBR_MAIN(({ for (RBRoleAcc *a in [[RBRoleCtl shared] all]) [a closePopover]; @"closed"; })); }
static NSString *r_fxToggle(id s, SEL c, NSString *role) {      // click the effect on/off checkbox (tag 0) in the role's open popover
    return RBR_MAIN(({ NSString *r = @"no popover"; for (RBRoleAcc *a in [[RBRoleCtl shared] all]) if (a.popover.shown && [a.roleName caseInsensitiveCompare:role] == NSOrderedSame) {
        r = @"no checkbox"; for (NSView *v in a.popover.contentViewController.view.subviews) for (NSView *b in v.subviews) if ([b isKindOfClass:[NSButton class]] && ((NSButton *)b).tag == 0) {
            NSString *bid = ((NSButton *)b).identifier; if (![bid isEqual:@"rm"] && ![bid isEqual:@"edit"]) { [(NSButton *)b performClick:nil]; r = @"toggle clicked"; } }
    } r; }));
}
static NSString *r_reload(id s, SEL c, int n) {
    return RBR_MAIN(({ NSView *ov = rbr_outline(); NSString *r = @"no outline"; if (ov) { for (int i = 0; i < n; i++) ((void(*)(id,SEL))objc_msgSend)(ov, SEL_("reloadData")); r = [NSString stringWithFormat:@"reloaded %d times", n]; } r; }));
}
static NSString *r_mode(id s, SEL c, int m) {
    return RBR_MAIN(({ id mod = rbr_dataListModule(); NSString *r = @"no module"; if (mod) { ((void(*)(id,SEL,NSInteger))objc_msgSend)(mod, SEL_("setCurMode:"), m); r = [NSString stringWithFormat:@"curMode=%ld", (long)((NSInteger(*)(id,SEL))objc_msgSend)(mod, SEL_("curMode"))]; } r; }));
}
static NSString *r_testName(id s, SEL c, NSString *name, NSString *role) {      // collision test: set a long name text on the row's label, lay out, report frames
    return RBR_MAIN(({ NSString *r = @"no accessory"; NSView *cell = nil; RBRoleAcc *a = rbr_accForRole(role, &cell);
        if (a && cell) { NSTextField *nm = rbr_nameLabel(cell); nm.stringValue = name; [cell layoutSubtreeIfNeeded]; r = [NSString stringWithFormat:@"name %@ acc %@ (gap %.1f)", NSStringFromRect(nm.frame), NSStringFromRect(a.frame), a.frame.origin.x - NSMaxX(nm.frame)]; } r; }));
}
static NSString *r_workspace(id s, SEL c, NSString *w) {      // nil-sender workspace switch (never a menu item sender)
    return RBR_MAIN(({ NSString *r = @"no delegate"; id d = [NSApp delegate]; SEL sl = NSSelectorFromString([NSString stringWithFormat:@"chooseWorkspace%@:", w]);
        if ([d respondsToSelector:sl]) { ((void(*)(id,SEL,id))objc_msgSend)(d, sl, nil); r = @"switched"; } else r = @"selector missing"; r; }));
}
static NSString *r_audioLanes(id s, SEL c) {
    return RBR_MAIN(({ id mod = rbr_dataListModule(); id vc = mod ? msg0(mod, "curModeViewController") : nil; NSString *r = @"no mode vc";
        if (vc && [vc respondsToSelector:NSSelectorFromString(@"allAudioLanesButtonClicked:")]) { ((void(*)(id,SEL,id))objc_msgSend)(vc, SEL_("allAudioLanesButtonClicked:"), nil); r = [NSString stringWithFormat:@"clicked on %@", NSStringFromClass([vc class])]; }
        else if (vc) r = [NSString stringWithFormat:@"vc %@ lacks allAudioLanesButtonClicked:", NSStringFromClass([vc class])]; r; }));
}
static NSString *r_toggleIndex(id s, SEL c) {
    return RBR_MAIN(({ NSString *r = @"ok"; @try { id ec = msg0([NSApp delegate], "activeEditorContainer"); ((void(*)(id,SEL,id))objc_msgSend)(ec, SEL_("toggleTimelineIndex:"), nil); } @catch (id e) { r = [NSString stringWithFormat:@"exc %@", e]; } r; }));
}
static void rbr_dumpView(NSView *v, int d, NSMutableString *o) {
    NSString *extra = @""; if ([v isKindOfClass:[NSTextField class]]) extra = [NSString stringWithFormat:@" text='%@' font=%.0f lb=%ld", ((NSTextField *)v).stringValue, ((NSTextField *)v).font.pointSize, (long)((NSTextField *)v).lineBreakMode];
    if ([v isKindOfClass:[NSButton class]]) extra = [NSString stringWithFormat:@" title='%@' state=%ld", ((NSButton *)v).title, (long)((NSButton *)v).state];
    [o appendFormat:@"%*s%@ %@ hid=%d%@ constraints=%lu\n", d * 2, "", NSStringFromClass([v class]), NSStringFromRect(v.frame), v.hidden, extra, (unsigned long)v.constraints.count];
    for (NSView *s in v.subviews) rbr_dumpView(s, d + 1, o);
}
static NSString *r_dump(id s, SEL c, int row) {
    return RBR_MAIN(({ NSView *ov = rbr_outline(); NSMutableString *o = [NSMutableString string];
        NSView *cell = ov ? ((id(*)(id,SEL,NSInteger,NSInteger,BOOL))objc_msgSend)(ov, SEL_("viewAtColumn:row:makeIfNecessary:"), 0, row, YES) : nil;
        if (cell) { rbr_dumpView(cell, 0, o); id nm = msg0(cell, "roleNameLabel"); [o appendFormat:@"roleNameLabel=%@ parentNameLabel=%@ container=%@ arrange=%@\n", nm, msg0(cell, "parentNameLabel"), msg0(cell, "containerView"), msg0(cell, "arrangeButton")]; }
        o; }));
}
#endif /* ROLEBUS_TEST_ACCESSORS */
static void rbr_install(Class meta) {
    Class cc = objc_getClass("FFDataListLanesOutlineCellView"), vc = objc_getClass("FFDataListLanesOutlineViewController");
    if (cc && !(gRBXFlags & 128)) { Method m = class_getInstanceMethod(cc, SEL_("setObjectValue:")); if (m) { gRRSetOV = method_getImplementation(m); SpliceKit_setImplementation(cc, m, (IMP)rbr_hookSetOV); } else rb_log(@"roles: setObjectValue: not found"); }
    if (vc && !(gRBXFlags & 128)) {
        Method m = class_getInstanceMethod(vc, SEL_("outlineView:viewForTableColumn:item:")); if (m) { gRRViewFor = method_getImplementation(m); SpliceKit_setImplementation(vc, m, (IMP)rbr_hookViewFor); }
        m = class_getInstanceMethod(vc, SEL_("timelineIndexOutlineViewDidReloadData:")); if (m) { gRRReload = method_getImplementation(m); SpliceKit_setImplementation(vc, m, (IMP)rbr_hookReload); }
    }
#ifdef ROLEBUS_TEST_ACCESSORS
#define M(sel, fn, enc) class_replaceMethod(meta, SEL_(sel), (IMP)fn, enc)
    M("rb_r_status", r_status, "@@:"); M("rb_r_open", r_open, "@@:"); M("rb_r_rebind", r_rebind, "@@:"); M("rb_r_count", r_count, "@@:"); M("rb_r_snap:", r_snap, "@@:@");
    M("rb_r_click:control:", r_click, "@@:@@"); M("rb_r_dblclick:", r_dblclick, "@@:@"); M("rb_r_dragHold:toDB:", r_dragHold, "@@:@d"); M("rb_r_drag:toDB:", r_dragDo, "@@:@d"); M("rb_r_release:", r_release, "@@:@");
    M("rb_r_native:role:", r_native, "@@:@@"); M("rb_r_dump:", r_dump, "@@:i"); M("rb_r_snapPopover:", r_snapPopover, "@@:@"); M("rb_r_closePopover", r_closePopover, "@@:"); M("rb_r_toggleIndex", r_toggleIndex, "@@:"); M("rb_r_workspace:", r_workspace, "@@:@"); M("rb_r_audioLanes", r_audioLanes, "@@:"); M("rb_r_reload:", r_reload, "@@:i"); M("rb_r_mode:", r_mode, "@@:i"); M("rb_r_testName:role:", r_testName, "@@:@@"); M("rb_r_fxToggle:", r_fxToggle, "@@:@");
#undef M
#else
    (void)meta;
#endif
    dispatch_async(dispatch_get_main_queue(), ^{ [[RBRoleCtl shared] start]; rbr_walk(NO); });
    rb_log(@"roles index installed (cell=%d vc=%d)", cc != nil, vc != nil);
}
