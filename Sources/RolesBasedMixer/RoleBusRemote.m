// Hardware gestures adapted from InnerParakeet's Roles Based Mixer 1.2.2 (MIT).
// Included by RoleBus.m. Only the CommandPost MCU input calls these helpers.
// Like the on-screen mixer, all interaction with Final Cut runs on the main thread.

static BOOL gMCOn;
static void mc_refresh(NSArray *order);
static void mc_clearMapping(void);
static void mc_error(NSString *message);
static dispatch_source_t gRRTimer;
static __weak id gRRRoot;
static NSString *gRRKey;
static NSArray *gRROrder;
static NSDictionary *gRRMutes;
static NSMutableDictionary<NSString *, NSMutableDictionary *> *gRRMoves;

static NSString *rr_blocked(void) {
    if (!gEnabled) return @"Roles Based Mixer is switched off";
    if (gRBNBusy || gSwitchBusy || gOwnEdit || gEnforcing) return @"Mixer busy";
    if (!rbm_root()) return @"No open project";
    if (rb_idleHere()) return @"Unavailable inside clips and Native Mix projects";
    return nil;
}

// A newly loaded project can have the very same role IDs, even the same file path.
static BOOL rr_current(void) {
    id root = gRRRoot;
    return root && root == rbm_root() && [gRRKey isEqual:seqKeyOf(root)];
}

static double rr_dbToPos(double dB) { return 1 - rbx_afrac(dB); }

static NSArray *rr_order(void) {
    NSMutableArray *order = [NSMutableArray arrayWithObject:@{@"uid": kMasterUID, @"name": @"Master"}];
    NSDictionary *groups = rbx_subGroups(NO);
    for (NSDictionary *role in rbx_roles()) {
        [order addObject:role];
        for (NSDictionary *sub in groups[role[@"uid"]])
            [order addObject:@{@"uid": sub[@"uuid"], @"name": sub[@"name"]}];
    }
    return order;
}

static NSDictionary *rr_values(id root, NSString *uid, double t, NSSet *solo) {
    NSDictionary *move = gRRMoves[uid];
    double dB = move[@"dB"] ? [move[@"dB"] doubleValue] : [[RBBus busForUID:uid] levelDBAtSeconds:t];
    double pan = [RBBusModel panAtSeconds:t forRole:uid];
    if (!isfinite(dB)) dB = 0;
    if (!isfinite(pan)) pan = 0;
    BOOL pending;
    NSInteger m = rbx_muteState(root, uid, gRRMutes, &pending);
    NSInteger s = [uid isEqual:kMasterUID] ? 0 : rbx_soloState(root, uid, solo);
    return @{@"levelDB": @(dB), @"position": @(rr_dbToPos(dB)), @"pan": @(pan),
             @"mute": @(m == 1), @"muteImplied": @(m == 2), @"solo": @(s == 1), @"soloImplied": @(s == 2),
             @"arm": @([rbg_armedRoles(root) containsObject:uid]), @"moving": @([move[@"held"] boolValue])};
}

// Overlapping moves share one undo step. Keep each starting level until the
// last fader is released, since playback is rebuilt when the group commits.
static void rr_closeGroup(void) {
    if (!gRRMoves) return;
    NSDictionary *moves = gRRMoves;
    gRRMoves = nil;
    // rbm_end also handles rollback when the original project lost focus.
    NSString *result = rbm_end();
    BOOL saved = [result hasPrefix:@"edit ended:"];
    if (!saved || !rr_current() || !rbg_playing())
        for (NSDictionary *move in moves.allValues) rbm_trimClearKey(move[@"trimKey"]);
    if (!saved) mc_error(result);
}

static void rr_checkMoves(void) {
    if (!gRRMoves) return;
    if (!rr_current()) { mc_finishTouches(); return; }
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    BOOL any = NO;
    for (NSMutableDictionary *move in gRRMoves.allValues) {
        if (![move[@"held"] boolValue]) continue;
        // Knobs and touchless surfaces stop sending messages when idle.
        // Also recover from a lost touch release on a motorised fader.
        double timeout = [move[@"touch"] boolValue] ? 30.0 : 0.4;
        if (now - [move[@"t"] doubleValue] > timeout) move[@"held"] = @NO;
        else any = YES;
    }
    if (!any) rr_closeGroup();
}

static NSString *rr_prepare(NSString *uid) {
    if (!uid || !rr_current() || rr_blocked()) return @"Mixer unavailable";
    if (gEditDepth != (gRRMoves ? 1 : 0)) return @"Another edit is in progress";
    if (![rbm_resolve(gRRRoot, uid) isEqual:uid]) return @"Strip no longer available";
    if (!rbx_reveal(gRRRoot, gRRKey, uid, @"control surface")) return @"Could not show or verify this mix";
    return nil;
}

// A touch alone never opens a project edit or reveals hidden mixes. A zero
// encoder delta is the MCU knob press (centre).
static NSString *rr_move(NSString *uid, BOOL level, double value, BOOL touch) {
    NSMutableDictionary *move = gRRMoves[uid];
    if (move && (move[@"dB"] != nil) != level) { rr_closeGroup(); move = nil; }
    if (!move) {
        NSString *error = rr_prepare(uid);
        if (error) return error;
        id clip = rbx_levelOwner(gRRRoot, gRRKey, uid);
        if (!clip) return @"Mix no longer available";
        double t = rbx_now();
        double initial = level ? [[RBBus busForUID:uid] levelDBAtSeconds:t] : [RBBusModel panAtSeconds:t forRole:uid];
        if (!isfinite(initial) || !rr_current()) return @"Cannot read mix";
        if (!gRRMoves) {
            rbm_begin(level ? @"Set Bus Level" : @"Set Bus Pan");
            gRRMoves = [NSMutableDictionary dictionary];
        }
        move = gRRMoves[uid] = [NSMutableDictionary dictionary];
        move[@"clip"] = clip;
        if (level) {
            move[@"dB0"] = move[@"dB"] = @(initial);
            if (rbg_playing() && initial > -95 && rbm_trimBegin(uid)) move[@"trimKey"] = rbm_meterKey(gRRRoot, uid);
        } else move[@"pan"] = @(initial);
    }
    move[@"t"] = @(CFAbsoluteTimeGetCurrent());
    move[@"held"] = @YES;
    move[@"touch"] = @(touch);
    if (level) {
        if (rbx_liveLevel(gRRRoot, gRRKey, uid, move[@"clip"], value, [move[@"dB"] doubleValue],
                          [move[@"dB0"] doubleValue], move[@"trimKey"])) {
            move[@"dB"] = @(value);
            return nil;
        }
    } else if (move[@"clip"] == rbx_levelOwner(gRRRoot, gRRKey, uid)) {
        double current = [move[@"pan"] doubleValue];
        double pan = value ? MAX(-100, MIN(100, current + value)) : 0;
        if (pan == current) return nil;
        if ([[RBBusModel panDragTo:pan currentPan:current forRole:uid] isEqual:@"edit pending"]) {
            move[@"pan"] = @(pan);
            return nil;
        }
    }
    mc_finishTouches();
    return @"Mix edit refused";
}

static NSString *rr_toggle(NSString *uid, int button) {
    rr_closeGroup();
    NSString *error = rr_prepare(uid);
    if (error) return error;
    if (button == 0) {
        [RBBusModel setArmed:![RBBusModel isArmedForRole:uid] forRole:uid];
    } else if (button == 1) {
        BOOL on = rbx_soloState(gRRRoot, uid, rbx_soloed()) != 1;
        rbx_setSolo(uid, on);
        if ((rbx_soloState(gRRRoot, uid, rbx_soloed()) == 1) != on) return @"Solo did not change";
    } else {
        BOOL pending;
        NSInteger state = rbx_muteState(gRRRoot, uid, rb_muteSnapshot(gRRRoot), &pending);
        if (state < 0 || pending || !rbx_setMuted(uid, state != 1)) return @"Mute unavailable";
        gRRMutes = rb_muteSnapshot(gRRRoot);
    }
    gRBGen++;
    [(RBMixerView *)gRBXMixView noteChanged];
    return nil;
}

static void rr_poll(void) {
    if (!gMCOn || gOwnEdit || gEnforcing || gSwitchBusy || gRBNBusy) return;
    @try {
        rr_checkMoves();
        id root = rr_blocked() ? nil : rbm_root();
        if (root ? !rr_current() : gRRKey != nil) {
            mc_clearMapping();
            gRRRoot = root;
            gRRKey = root ? seqKeyOf(root) : nil;
            gRROrder = nil;
            gRRMutes = nil;
        }
        if (!gRRKey) { mc_refresh(nil); return; }
        // Share a single verified mute snapshot. Keep disk reads and lane
        // enumeration at 2 Hz while updating motors and meters at 20 Hz.
        static int ticks;
        if (!gRROrder || ++ticks >= 10) {
            ticks = 0;
            gRROrder = rr_order();
            gRRMutes = rb_muteSnapshot(root);
        }
        if (rr_current()) mc_refresh(gRROrder);
    } @catch (id e) { rb_log(@"surface: poll exception %@", e); }
}

static void rr_startTimer(void) {
    if (gRRTimer) return;
    gRRTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(gRRTimer, DISPATCH_TIME_NOW, NSEC_PER_SEC / 20, NSEC_PER_SEC / 100);
    dispatch_source_set_event_handler(gRRTimer, ^{ rr_poll(); });
    dispatch_resume(gRRTimer);
}
