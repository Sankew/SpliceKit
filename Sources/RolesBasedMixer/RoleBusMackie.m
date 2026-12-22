// Adapted from InnerParakeet's Roles Based Mixer 1.2.2 (MIT).
// CommandPost 3 presents a single Mackie Control surface through its DAW Bridge.
// Faders 1–8 follow the mixer order, fader 9 always controls Master.
#import <CoreMIDI/CoreMIDI.h>
extern NSDictionary *SpliceKit_handlePlayback(NSDictionary *params);

static NSString *const kMCKey = @"RBSurfaceName", *const kMCPort = @"CommandPost Mackie Control";
static MIDIClientRef gMCClient;
static MIDIPortRef gMCIn, gMCOut;
static MIDIEndpointRef gMCSrc, gMCDst;
static BOOL gMCOnline, gMCHasTouch, gMCShift;
static uint8_t gMCDev = 0x14;
static CFAbsoluteTime gMCAt, gMCQueryT, gMCMeterT, gMCMsgT;
static int gMCOffset, gMCCount;
static NSString *gMCMsg, *gMCSelection;

typedef struct {
    int sent, raw, ring, overload, meter;
    BOOL touch, block;
    CFAbsoluteTime sentT, moveT, panT;
    double pan;
} MCSlot;
static MCSlot gMC[9];
static NSString *gMCUid[9], *gMCSel;
static int gMCLed[128];
static BOOL gMCDigits;
static char gMCLcd[112];

static void mc_send(const uint8_t *b, NSUInteger n) {
    if (!gMCDst || !gMCOut || n > 400) return;
    Byte buf[600]; MIDIPacketList *pl = (MIDIPacketList *)buf; MIDIPacket *p = MIDIPacketListInit(pl);
    p = MIDIPacketListAdd(pl, sizeof buf, p, 0, n, b); if (p) MIDISend(gMCOut, gMCDst, pl);
}
static void mc_3(int a, int b, int c) { uint8_t m[3] = { a, b & 0x7F, c & 0x7F }; mc_send(m, 3); }
static void mc_sysex(const uint8_t *body, NSUInteger n) {
    uint8_t m[300] = { 0xF0, 0, 0, 0x66, gMCDev }; if (n > 280) return; memcpy(m + 5, body, n); m[5 + n] = 0xF7; mc_send(m, n + 6);
}
static void mc_forget(void) {
    for (int i = 0; i < 9; i++)
        gMC[i].sent = gMC[i].ring = gMC[i].meter = gMC[i].overload = -1;
    for (int i = 0; i < 128; i++) gMCLed[i] = -1;
    memset(gMCLcd, 0, sizeof gMCLcd);
    gMCDigits = NO;
}
static void mc_led(int note, int v) { if (gMCLed[note] != v) { gMCLed[note] = v; mc_3(0x90, note, v); } }
static void mc_query(void) {
    // CommandPost 3.2.3 uses Mackie Control. Later versions also offer Logic
    // Control on the same port. Only the selected model answers its query.
    uint8_t query = 0;
    mc_sysex(&query, 1);
    gMCQueryT = CFAbsoluteTimeGetCurrent();
}

static void mc_online(NSString *how) {
    if (gMCOnline) return;
    gMCOnline = YES;
    rb_log(@"surface: online (%@)", how);
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if ([how isEqual:@"first message"] && now - gMCAt > 2) return;
    gMCAt = now;
    mc_forget();
}

// ---------- to the surface ----------
static void mc_lcd(const char want[112]) {      // only the changed run of each row
    for (int r = 0; r < 2; r++) {
        int a = -1, z = -1; for (int i = r * 56; i < r * 56 + 56; i++) if (want[i] != gMCLcd[i]) { if (a < 0) a = i; z = i; }
        if (a < 0) continue; uint8_t m[60] = { 0x12, a }; memcpy(m + 2, want + a, z - a + 1); mc_sysex(m, z - a + 3);
    }
    memcpy(gMCLcd, want, 112);
}
static void mc_put(char *l, int at, int width, NSString *s) {
    NSData *d = [s ?: @"" dataUsingEncoding:NSASCIIStringEncoding allowLossyConversion:YES]; const char *c = d.bytes;
    for (int i = 0; i < width && i < (int)d.length; i++) l[at + i] = c[i] >= 32 && c[i] < 127 ? c[i] : '?';
}
static NSString *mc_short(NSString *n) {        // "Dialogue" -> "Dialog", "Dialogue-1" -> "Dilg-1"
    NSMutableString *s = [n mutableCopy]; [s replaceOccurrencesOfString:@" " withString:@"" options:0 range:NSMakeRange(0, s.length)];
    NSCharacterSet *v = [NSCharacterSet characterSetWithCharactersInString:@"aeiou"];
    for (NSInteger i = (NSInteger)s.length - 1; i > 0 && s.length > 6; i--) if ([v characterIsMember:[s characterAtIndex:i]]) [s deleteCharactersInRange:NSMakeRange(i, 1)];
    if (s.length > 6) { NSRange d = [s rangeOfString:@"-" options:NSBackwardsSearch]; NSString *t = d.location != NSNotFound && s.length - d.location <= 3 ? [s substringFromIndex:d.location] : @""; return [[s substringToIndex:6 - t.length] stringByAppendingString:t]; }
    return s;
}

static void mc_error(NSString *message) {
    if (!message) return;
    gMCMsg = message;
    gMCMsgT = CFAbsoluteTimeGetCurrent();
    rb_log(@"surface: %@", message);
}

static void mc_endTouch(int i) {
    NSMutableDictionary *move = gMCUid[i] ? gRRMoves[gMCUid[i]] : nil;
    if (move[@"dB"]) {
        move[@"held"] = @NO;
        rr_checkMoves();
    }
}

static void mc_finishTouches(void) {
    if (!gMCOn) return;
    for (int i = 0; i < 9; ++i) if (gMC[i].touch) gMC[i].block = YES;
    rr_closeGroup();
}

static void mc_discardInput(BOOL disconnect);

static void mc_clearMapping(void) {
    mc_finishTouches();
    if (gRRKey) mc_discardInput(NO);
    for (int i = 0; i < 9; ++i) {
        gMCUid[i] = nil;
        gMC[i].touch = gMC[i].block = NO;
    }
    gMCCount = gMCOffset = 0;
    gMCSel = gMCSelection = nil;
    gMCShift = NO;
    mc_forget();
}

static void mc_bank(int to) {
    // The bridge invalidates every strip on each bank or channel tap, even
    // at an edge. Refresh all Select lamps before it accepts more controls.
    mc_forget();
    if (to < 0) to = 0;
    if (to >= gMCCount || to == gMCOffset) return;
    for (int i = 0; i < 8; i++) {
        if (gMC[i].touch) { mc_endTouch(i); gMC[i].block = YES; }
        gMCUid[i] = nil;
    }
    gMCOffset = to;
}

static int mc_meter(double peak) {
    double dB = peak > 0 ? 20 * log10(peak) : -200;
    if (dB >= 0) return 12;
    if (dB < -60) return 0;
    return dB >= -20 ? (int)(12 + floor(dB / 2.5) * 0.75) : (int)(6 - floor((-20 - dB) / 8));
}

static void mc_meterFeedback(int i, double peak) {
    MCSlot *slot = &gMC[i];
    int level = mc_meter(peak), overload = peak > 1;
    // MCU 0xE and 0xF latch and clear overload independently of the level.
    if (slot->overload != overload) {
        slot->overload = overload;
        uint8_t msg[] = {0xD0, i << 4 | (overload ? 0xE : 0xF)};
        mc_send(msg, sizeof msg);
    }
    if (level || slot->meter != level) {
        slot->meter = level;
        uint8_t msg[] = {0xD0, i << 4 | level};
        mc_send(msg, sizeof msg);
    }
}

static void mc_select(NSString *uid) {
    if (!gMCOn || !uid || [uid isEqual:kMasterUID] || [uid isEqual:gMCSel]) return;
    // The mixer and timeline can select strips outside the current bank.
    NSUInteger index = [[gRROrder valueForKey:@"uid"] indexOfObject:uid];
    if (index == NSNotFound || !index) return;
    int strip = (int)index - 1;
    if (strip < gMCOffset || strip >= gMCOffset + 8) mc_bank((strip / 8) * 8);
    gMCSel = [uid copy];
    for (int n = 0x4A; n <= 0x4F; n++) gMCLed[n] = -1;
    // A single-fader surface needs a fresh position and label for its new target.
    int slot = strip - gMCOffset;
    if (slot < 0 || slot >= 8) return;
    gMC[slot].sent = -1;
    memset(gMCLcd + slot * 7, 0, 7);
    memset(gMCLcd + 56 + slot * 7, 0, 7);
}

static void mc_followTimeline(void) {
    id timeline = activeTimeline();
    id items = bool0(timeline, "hasSelection") ? msg0(timeline, "selectedItems") : nil;
    NSArray *selection = [items isKindOfClass:NSArray.class] ? items : msg0(items, "allObjects");
    NSString *signature = [NSString stringWithFormat:@"%lu %p", (unsigned long)selection.count, selection.firstObject];
    if ([signature isEqual:gMCSelection]) return;
    gMCSelection = signature;
    if (!selection.count || selection.count > 50) return;
    NSSet *have = [NSSet setWithArray:[gRROrder valueForKey:@"uid"]];
    for (id item in selection) {
        NSString *uid = nil;
        if (isBusClip(item)) uid = isMasterClip(item) ? nil : busKeyOfClip(item);
        else for (id role in rb_children(item, "roles")) {
            if (rbIsMixSubrole(role)) continue;
            NSString *sub = uidOfRole(role), *parent = mainUUIDOfRole(role);
            if (sub && [have containsObject:sub]) { uid = sub; break; }
            if (!uid && parent && [have containsObject:parent]) uid = parent;
        }
        if (uid && [have containsObject:uid]) { mc_select(uid); return; }
    }
}
static void mc_refresh(NSArray *order) {
    if (!gMCOn) return;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (!gMCOnline) {
        if (now - gMCQueryT > 5) {
            gMCDev = gMCDev == 0x14 ? 0x10 : 0x14;
            mc_query();
        }
        if (now - gMCAt < 1.5) return;
    }
    char lcd[112];
    memset(lcd, ' ', sizeof lcd);
    gMCCount = order.count ? (int)order.count - 1 : 0; // Master is always first in order.
    if (gMCOffset >= gMCCount) gMCOffset = 0;
    if (gMCCount) {
        static unsigned tick;
        if (tick++ % 4 == 0) mc_followTimeline();
        BOOL visible = NO;
        for (int j = gMCOffset; j < MIN(gMCOffset + 8, gMCCount); j++)
            if ([order[j + 1][@"uid"] isEqual:gMCSel]) visible = YES;
        if (!visible) mc_select(order[gMCOffset + 1][@"uid"]);
    }
    // CommandPost ignores motor positions until all six assignment lamps
    // establish Pan mode and Flip is known off.
    for (int n = 0x28; n <= 0x2D; n++) mc_led(n, n == 0x2A ? 0x7F : 0);
    mc_led(0x32, 0);
    mc_led(0x33, 0);
    if (!gMCDigits) {
        gMCDigits = YES;
        mc_3(0xB0, 0x4B, 'P' & 0x3F);
        mc_3(0xB0, 0x4A, 'N' & 0x3F);
    }
    BOOL playing = order && rbg_playing(), meters = playing && now - gMCMeterT >= 0.1;
    if (meters) gMCMeterT = now;
    double t = order ? rbx_now() : 0;
    NSSet *solo = order ? rbx_soloed() : nil;
    // Read just the current bank and Master on each motor tick.
    for (int i = 0; i < 9; i++) {
        int index = i == 8 ? 0 : gMCOffset + i + 1;
        NSDictionary *strip = index <= gMCCount ? order[index] : nil;
        NSString *uid = strip[@"uid"];
        NSDictionary *v = uid ? rr_values(gRRRoot, uid, t, solo) : nil;
        MCSlot *m = &gMC[i];
        if (uid != gMCUid[i] && ![uid isEqual:gMCUid[i]]) {
            if (m->touch) { mc_endTouch(i); m->block = YES; }
            gMCUid[i] = uid;
            m->sent = m->meter = m->overload = -1;
            m->pan = [v[@"pan"] doubleValue];
            m->panT = 0;
        }
        int want = (int)lround([v[@"position"] doubleValue] * 16383);
        if (order && !m->touch && ![v[@"moving"] boolValue] && now - m->moveT > 0.5 &&
            (m->sent < 0 || abs(want - m->sent) >= 16)) {
            m->sent = want;
            if (abs(want - m->raw) > 48) m->sentT = now;
            mc_3(0xE0 | i, want & 0x7F, want >> 7);
        }
        if (i == 8) continue;
        // A blinking lamp indicates a mute or solo inherited from another bus.
        mc_led(i, [v[@"arm"] boolValue] ? 0x7F : 0);
        mc_led(8 + i, [v[@"solo"] boolValue] ? 0x7F : [v[@"soloImplied"] boolValue] ? 1 : 0);
        mc_led(16 + i, [v[@"mute"] boolValue] ? 0x7F : [v[@"muteImplied"] boolValue] ? 1 : 0);
        mc_led(24 + i, [uid isEqual:gMCSel] ? 0x7F : 0);
        double pan = [v[@"pan"] doubleValue];
        if (v && fabs(pan - m->pan) > 0.05) { m->pan = pan; m->panT = now; }
        int ring = v ? (6 + (int)lround(pan / 20)) | (fabs(pan) < 0.05 ? 0x40 : 0) : 0;
        if (ring != m->ring) { m->ring = ring; mc_3(0xB0, 0x30 + i, ring); }
        if (!v || !playing) mc_meterFeedback(i, 0);
        else if (meters) mc_meterFeedback(i, [RBBus busForUID:uid].meterPeak);
        if (!v) continue;
        mc_put(lcd, i * 7, 6, mc_short(strip[@"name"]));
        double dB = [v[@"levelDB"] doubleValue];
        NSString *label = dB <= -99 ? @"-inf" : [NSString stringWithFormat:@"%.1f", fabs(dB) < 0.05 ? 0.0 : dB];
        if (m->panT && now - m->panT < 1.5)
            label = fabs(pan) < 0.5 ? @"C" : [NSString stringWithFormat:@"%@%.0f", pan < 0 ? @"L" : @"R", fabs(pan)];
        mc_put(lcd, 56 + i * 7, 6, label);
    }
    mc_led(0x5B, 0); mc_led(0x5C, 0); mc_led(0x5F, 0);
    mc_led(0x5E, playing ? 0x7F : 0); mc_led(0x5D, playing ? 0 : 0x7F);
    BOOL armed = gMCSel && [rbg_armedRoles(gRRRoot) containsObject:gMCSel];
    for (int n = 0x4A; n <= 0x4F; n++) mc_led(n, n == 0x4D && armed ? 0x7F : 0);
    if (!order) {
        mc_put(lcd, 0, 55, @"Roles Based Mixer");
        mc_put(lcd, 56, 55, rr_blocked() ?: @"No project location");
    } else if (gMCMsg && now - gMCMsgT < 2) {
        memset(lcd + 56, ' ', 56);
        mc_put(lcd, 56, 55, gMCMsg);
    }
    mc_lcd(lcd);
}

// ---------- from the surface (main thread) ----------
static void mc_fader(int i, int raw) {
    MCSlot *m = &gMC[i];
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    NSString *uid = gMCUid[i];
    m->raw = raw;
    if (!uid || m->block) return;
    // Ignore motor echoes. A surface that never sends a touch can still be
    // used after its motors have settled following connection or feedback.
    if (!m->touch && (gMCHasTouch || now - gMCAt < 2 || now - m->sentT < 0.4 ||
                      abs(raw - m->sent) <= 16)) return;
    double pos = raw / 16383.0;
    double dB = fabs(pos - rr_dbToPos(0)) < 0.004 ? 0 : rbx_adb(1 - pos);
    m->moveT = now;
    m->sent = -1;
    mc_error(rr_move(uid, YES, dB < -59.95 ? -100 : dB, m->touch));
}

static void mc_play(BOOL play) {
    id timeline = activeTimeline();
    if (![timeline respondsToSelector:SEL_("isPlaying")] || bool0(timeline, "isPlaying") == play) return;
    NSDictionary *result = SpliceKit_handlePlayback(@{@"action": play ? @"playRate1X" : @"stopPlaying"});
    mc_error(result[@"error"]);
}

static void mc_note(int n, BOOL on) {
    if (n >= 0x68 && n <= 0x70) {
        int i = n - 0x68;
        MCSlot *m = &gMC[i];
        gMCHasTouch = YES;
        if (on) {
            if (!m->touch) m->block = !gMCUid[i] || !rr_current() || rr_blocked();
            m->touch = YES;
        } else {
            m->touch = m->block = NO;
            m->sent = -1;
            m->moveT = 0;
            mc_endTouch(i);
        }
        return;
    }
    if (n == 0x46) { gMCShift = on; return; }
    // Shift + Rec is Input Monitor in CommandPost, not automation arm.
    if (!on || gMCShift || !rr_current() || rr_blocked()) return;
    NSString *uid = gMCUid[n & 7];
    if (n < 0x18) {
        if (uid) mc_error(rr_toggle(uid, n / 8));
    } else if (n < 0x20) {
        if (uid && ![uid isEqual:gMCSel]) {
            mc_select(uid);
            [(RBMixerView *)gRBXMixView pinSel:uid];
        }
    } else if (n < 0x28) {
        if (uid) mc_error(rr_move(uid, NO, 0, NO));
    } else if ((n >= 0x28 && n <= 0x2D) || n == 0x32) mc_forget();
    else if (n == 0x2E) mc_bank(gMCOffset - 8);
    else if (n == 0x2F) mc_bank(gMCOffset + 8);
    else if (n == 0x30) mc_bank(gMCOffset - 1);
    else if (n == 0x31) mc_bank(gMCOffset + 1);
    else if (n == 0x5E) mc_play(YES);
    else if (n == 0x5D) mc_play(NO);
    else if (n == 0x51) {
        mc_finishTouches();
        if (!gEditDepth && rr_current() && seqUndoManager().canUndo) [RBBusModel undo];
    }
}
static void mc_sys(NSData *d) {
    const uint8_t *b = d.bytes; if (d.length < 7 || b[1] || b[2] || b[3] != 0x66) return;
    if (b[4] != 0x10 && b[4] != 0x14) return;
    int cmd = b[5]; rb_log(@"surface: sysex %02x from device %02x, %lu bytes", cmd, b[4], (unsigned long)d.length); gMCDev = b[4];
    if (cmd == 0x01 && d.length >= 18) {       // Host Connection Query: serial (7) + challenge (4) -> reply, as in the Logic Control MIDI specification
        const uint8_t *l = b + 13; uint8_t r[12] = { 0x02 }; memcpy(r + 1, b + 6, 7);
        r[8] = 0x7F & (l[0] + (l[1] ^ 0x0A) - l[3]); r[9] = 0x7F & ((l[2] >> 4) ^ (l[0] + l[3])); r[10] = 0x7F & ((l[3] - (l[2] << 2)) ^ (l[0] | l[1])); r[11] = 0x7F & (l[1] - l[2] + (0xF0 ^ (l[3] << 4)));
        mc_sysex(r, 12); gMCOnline = NO; mc_online(@"challenge answered");
    } else if (cmd == 0x03) { gMCOnline = NO; mc_online(@"confirmed"); }
}

// The CoreMIDI callback only assembles packets. Protect running status, split
// SysEx messages and the bounded queue with the same lock. A connection token
// prevents packets from an old port reaching the next project or connection.
static os_unfair_lock gMCLock = OS_UNFAIR_LOCK_INIT;
static uintptr_t gMCConnection;
static NSMutableArray<NSData *> *gMCQ;
static NSMutableData *gMCSx;
static uint8_t gMCMessage[3];
static int gMCHave, gMCNeed;

static void mc_discardInput(BOOL disconnect) {
    os_unfair_lock_lock(&gMCLock);
    if (disconnect) ++gMCConnection;
    gMCHave = gMCNeed = 0;
    gMCQ = nil; gMCSx = nil;
    os_unfair_lock_unlock(&gMCLock);
}

static void mc_drain(void) {
    os_unfair_lock_lock(&gMCLock);
    NSArray *messages = gMCQ;
    gMCQ = nil;
    os_unfair_lock_unlock(&gMCLock);
    if (!gMCOn) return;
    for (NSData *message in messages) @try {
        const uint8_t *b = message.bytes;
        if (b[0] == 0xF0) { mc_sys(message); continue; }
        mc_online(@"first message");
        int type = b[0] & 0xF0, channel = b[0] & 0x0F;
        if (type == 0x90 || type == 0x80) {
            mc_note(b[1], type == 0x90 && b[2] > 0);
        } else if (rr_current() && !rr_blocked()) {
            if (type == 0xE0 && channel < 9) mc_fader(channel, b[1] | b[2] << 7);
            else if (type == 0xB0 && b[1] >= 0x10 && b[1] < 0x18) {
                NSString *uid = gMCUid[b[1] & 7];
                int ticks = b[2] & 0x3F;
                if (uid && ticks) mc_error(rr_move(uid, NO, (b[2] & 0x40 ? -2 : 2) * ticks, NO));
            }
        }
    } @catch (id e) { rb_log(@"surface: input exception %@", e); }
}

static void mc_push(NSData *message) {
    if (!gMCQ) {
        gMCQ = [NSMutableArray array];
        dispatch_async(dispatch_get_main_queue(), ^{ mc_drain(); });
    }
    // Coalesce consecutive positions of the same fader only.
    uint8_t status = *(const uint8_t *)message.bytes;
    NSData *last = gMCQ.lastObject;
    if ((status & 0xF0) == 0xE0 && last && *(const uint8_t *)last.bytes == status) [gMCQ removeLastObject];
    if (gMCQ.count < 2000) [gMCQ addObject:message];
}

static void mc_bytes(const uint8_t *bytes, NSUInteger count) {
    for (NSUInteger i = 0; i < count; ++i) {
        uint8_t x = bytes[i];
        if (x >= 0xF8) continue; // Realtime bytes can occur inside any message.
        if (x == 0xF0) {
            gMCSx = [NSMutableData dataWithBytes:&x length:1];
            gMCHave = 0;
            continue;
        }
        if (gMCSx) {
            if (x < 0x80 || x == 0xF7) {
                [gMCSx appendBytes:&x length:1];
                if (x == 0xF7) { mc_push(gMCSx); gMCSx = nil; }
                else if (gMCSx.length > 1024) gMCSx = nil;
                continue;
            }
            gMCSx = nil;
        }
        if (x & 0x80) {
            gMCMessage[0] = x;
            gMCHave = 1;
            gMCNeed = (x & 0xE0) == 0xC0 ? 2 : x >= 0xF0 ? 0 : 3;
        } else if (gMCHave && gMCNeed) {
            gMCMessage[gMCHave++] = x;
            if (gMCHave == gMCNeed) {
                if (gMCNeed == 3) mc_push([NSData dataWithBytes:gMCMessage length:3]);
                gMCHave = 1;
            }
        }
    }
}

static void mc_receive(const MIDIPacketList *list, void *connection) {
    @autoreleasepool {
        os_unfair_lock_lock(&gMCLock);
        if ((uintptr_t)connection == gMCConnection) {
            const MIDIPacket *packet = list->packet;
            for (UInt32 i = 0; i < list->numPackets; i++) {
                mc_bytes(packet->data, packet->length);
                packet = MIDIPacketNext(packet);
            }
        }
        os_unfair_lock_unlock(&gMCLock);
    }
}

// ---------- ports ----------
static MIDIEndpointRef mc_find(BOOL source) {
    ItemCount count = source ? MIDIGetNumberOfSources() : MIDIGetNumberOfDestinations();
    for (ItemCount i = 0; i < count; ++i) {
        MIDIEndpointRef port = source ? MIDIGetSource(i) : MIDIGetDestination(i);
        CFStringRef name = NULL;
        MIDIObjectGetStringProperty(port, kMIDIPropertyDisplayName, &name);
        if ([CFBridgingRelease(name) isEqual:kMCPort]) return port;
    }
    return 0;
}

static BOOL mc_haveCP(void) {
    return [[NSWorkspace sharedWorkspace] URLForApplicationWithBundleIdentifier:@"com.latenitefilms.CommandPost"] != nil;
}

static NSString *mc_chosen(void) {
    NSString *name = [[NSUserDefaults standardUserDefaults] stringForKey:kMCKey];
    return [name isEqual:kMCPort] && mc_haveCP() ? kMCPort : nil;
}

static void mc_drop(BOOL tell) {
    if (gRRTimer) { dispatch_source_cancel(gRRTimer); gRRTimer = nil; }
    if (tell && gMCDst) {
        for (int i = 0; i < 128; i++) if (gMCLed[i] > 0) mc_led(i, 0);
        for (int i = 0; i < 8; i++) mc_meterFeedback(i, 0);
        char lcd[112]; memset(lcd, ' ', sizeof lcd); mc_lcd(lcd);
    }
    mc_clearMapping();
    gRRRoot = nil; gRRKey = nil; gRROrder = nil; gRRMutes = nil;
    if (gMCSrc) MIDIPortDisconnectSource(gMCIn, gMCSrc);
    mc_discardInput(YES);
    gMCSrc = gMCDst = 0;
    gMCOn = gMCOnline = gMCHasTouch = NO;
    gMCMsg = nil;
    memset(gMC, 0, sizeof gMC);
}

static void mc_dispose(void) {
    if (gMCClient) MIDIClientDispose(gMCClient); // also disposes its ports
    gMCClient = gMCIn = gMCOut = 0;
}

static void mc_connect(void) {
    if (!gEnabled || !mc_chosen()) {
        if (gMCOn) mc_drop(YES);
        mc_dispose();
        return;
    }
    if (!gMCClient) {
        OSStatus status = MIDIClientCreateWithBlock(CFSTR("SpliceKit Roles Based Mixer"), &gMCClient, ^(const MIDINotification *n) {
            if (n->messageID == kMIDIMsgSetupChanged)
                dispatch_async(dispatch_get_main_queue(), ^{ if (gMCClient) mc_connect(); });
        });
        if (!status) status = MIDIInputPortCreateWithBlock(gMCClient, CFSTR("In"), &gMCIn,
            ^(const MIDIPacketList *list, void *connection) { mc_receive(list, connection); });
        if (!status) status = MIDIOutputPortCreate(gMCClient, CFSTR("Out"), &gMCOut);
        if (status) {
            rb_log(@"surface: CoreMIDI unavailable (%d)", (int)status);
            mc_dispose();
            return;
        }
    }
    MIDIEndpointRef source = mc_find(YES), destination = mc_find(NO);
    if (gMCOn && source == gMCSrc && destination == gMCDst) return;
    mc_drop(NO);
    if (!source) return; // The client watches for CommandPost starting later.
    OSStatus status = MIDIPortConnectSource(gMCIn, source, (void *)gMCConnection);
    if (status) { rb_log(@"surface: CommandPost connection failed (%d)", (int)status); return; }
    gMCSrc = source;
    gMCDst = destination;
    gMCOn = YES;
    gMCDev = 0x14;
    gMCAt = CFAbsoluteTimeGetCurrent();
    mc_forget();
    mc_query();
    rr_startTimer();
}

// ---------- Splices > Roles Based Mixer > Control Surface ----------
@interface SKRoleBusSurfaceMenu : NSObject <NSMenuDelegate>
@end
@implementation SKRoleBusSurfaceMenu
- (void)choose:(NSMenuItem *)sender {
    if (sender.representedObject) [[NSUserDefaults standardUserDefaults] setObject:kMCPort forKey:kMCKey];
    else [[NSUserDefaults standardUserDefaults] removeObjectForKey:kMCKey];
    mc_connect();
}
- (void)menuNeedsUpdate:(NSMenu *)menu {
    [menu removeAllItems];
    BOOL have = mc_haveCP(), selected = mc_chosen() != nil;
    NSMenuItem *off = [menu addItemWithTitle:@"Off" action:@selector(choose:) keyEquivalent:@""];
    off.target = self;
    off.state = selected ? NSControlStateValueOff : NSControlStateValueOn;
    NSMenuItem *cp = [menu addItemWithTitle:@"CommandPost" action:@selector(choose:) keyEquivalent:@""];
    cp.target = self;
    cp.enabled = have && gEnabled;
    cp.representedObject = kMCPort;
    cp.state = selected ? NSControlStateValueOn : NSControlStateValueOff;
    NSString *hint = !have ? @"Needs CommandPost 3" : !gEnabled ? @"Enable Roles Based Mixer first" :
                     selected && !gMCOn ? @"Turn on the DAW Bridge in CommandPost" : nil;
    if (hint) {
        [menu addItem:NSMenuItem.separatorItem];
        [menu addItemWithTitle:hint action:nil keyEquivalent:@""].enabled = NO;
    }
}
@end

static NSMenuItem *mc_menuItem(void) {
    static SKRoleBusSurfaceMenu *delegate;
    if (!delegate) delegate = [SKRoleBusSurfaceMenu new];
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Control Surface"];
    menu.autoenablesItems = NO;
    menu.delegate = delegate;
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:menu.title action:nil keyEquivalent:@""];
    item.submenu = menu;
    item.toolTip = @"Connect hardware faders through the DAW Bridge in CommandPost 3.";
    return item;
}
