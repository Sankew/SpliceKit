// RoleBus v1: per-role summed effect busses on a plain Final Cut project, with show/hide bus clips.
//
// Engine (from RoleBusMix.m): -[FFAnchoredSequenceAudioSource newStream:options:] for a project root returns
// our own mixer stream: one child root stream per bus (playRoles = the bus's roles, audioEffects = its stack,
// flags |= 0x7c so FCP builds an FFAudioEffectsBuss) plus one child for the remaining roles.
//
// Where the busses come from:
//   SHOWN  : clips named "BUS · <role>" connected in the timeline. Their own (live) audio effect stack is the bus.
//   HIDDEN : the clips are removed from the timeline; clip + stack are archived per project in
//            <library>.fcpbundle/__RoleBus/<project id>.plist and the saved stack is the bus.
// Bus clips are made from a silent file without ever being added to an event (not in the browser).
//
// Control (class methods on FFAnchoredSequenceAudioSource): rb_show, rb_hide, rb_toggle, rb_status,
//   rb_setEnabled:(BOOL), rb_setMeter:(BOOL), rb_setLogAll:(BOOL).  Menu: View > Role Busses (ctrl-opt-B).
// Log: ~/Library/Logs/RolesBasedMixer/rb.log
#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <CoreMedia/CoreMedia.h>
#import <AudioToolbox/AudioToolbox.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <objc/objc-exception.h>
#import <os/lock.h>
#import <CommonCrypto/CommonDigest.h>
#include <errno.h>
#include <dlfcn.h>
#include <execinfo.h>
#include <fcntl.h>
#include <string.h>
#include <sys/stat.h>
#include <stdatomic.h>
#include <unistd.h>

// 2026-12-17: class names get a suffix even when the build passes no -D renames (e.g. a plain clang build inside SpliceKit's
// Plugins folder), so this copy never shares ObjC class names with another installed copy (tools/install.sh uses _rel).
#ifndef RBBus
#define RBBus RBBus_sk
#endif
#ifndef RBBusModel
#define RBBusModel RBBusModel_sk
#endif
#ifndef RBLane
#define RBLane RBLane_sk
#endif
#ifndef RBLaneView
#define RBLaneView RBLaneView_sk
#endif
#ifndef RBLaneTip
#define RBLaneTip RBLaneTip_sk
#endif
#ifndef RBMixerView
#define RBMixerView RBMixerView_sk
#endif
#ifndef RBMixerListView
#define RBMixerListView RBMixerListView_sk
#endif
#ifndef RBMixerStrip
#define RBMixerStrip RBMixerStrip_sk
#endif
#ifndef RBMixerFxVC
#define RBMixerFxVC RBMixerFxVC_sk
#endif
#ifndef RBMixerCtl
#define RBMixerCtl RBMixerCtl_sk
#endif
#ifndef RBMixerDoc
#define RBMixerDoc RBMixerDoc_sk
#endif
#ifndef RBFxWatch
#define RBFxWatch RBFxWatch_sk
#endif
#ifndef RBRoleAcc
#define RBRoleAcc RBRoleAcc_sk
#endif
#ifndef RBRoleCtl
#define RBRoleCtl RBRoleCtl_sk
#endif
#ifndef RBRoleTip
#define RBRoleTip RBRoleTip_sk
#endif
#ifndef RBPassView
#define RBPassView RBPassView_sk
#endif

static NSString *const kRBPluginVersion = @"1.1"; // plugin-release.json
static NSString *const kBusPrefix = @"BUS · ";
static NSString *const kMasterUID = @"__master__";
static NSString *const kRoleMixSuffix = @" Role Mix";      // v188: "<Role> Role Mix" clips (the old "BUS · " prefix is still recognised)
static NSString *const kMasterMixName = @"Master Mix";     // v188: the Master Mix clip = the __master__ bus; also the name of its dedicated main role
static NSString *const kSubMixPrefix = @"Subrole Mix - ";      // v536 (Brian 2026-11-21): Dialogue subrole mixes are named "Subrole Mix - <Subrole>"
static NSString *const kMixPrefix = @"Mix - ";                  // v283: mix clips are named "Mix - <Role|Subrole|Master>"; the old names ("<Role> Role Mix", "<Subrole> Mix", "Master Mix", "BUS · ") are still recognised
static NSString *const kMasterMixClipName = @"Master Mix";            // v312: the Master clip is called "Master Mix" again (same as its role)
static NSString *const kMasterMixLegacyClipName = @"Mix - Master";     // v303-v311 name, still recognised (heal renames it)
static NSString *const kRoleMixName = @"Mix";            // 2026-11-30 (Brian): the clip title is only "Mix" / "Subrole Mix"; FCP's own Clip Roles option shows the role. "Mix - <Role>" / "Subrole Mix - <Subrole>" are recognised and renamed by the heal;
static NSString *const kSubMixName = @"Subrole Mix";     // the long form stays as the title of effect windows and tooltips (kMixPrefix / kSubMixPrefix)
static const BOOL kMasterDefault = YES;       // default of NSUserDefaults RBMasterBus (set after the tests)
static BOOL rbMasterOn(void) { id v = [[NSUserDefaults standardUserDefaults] objectForKey:@"RBMasterBus"]; return v ? [v boolValue] : kMasterDefault; }
static BOOL gOwnEdit;
static _Atomic(BOOL) gEnabled = YES, gLogAll, gMeterOn; static int gRBXFlags;   // bit1 no lane, 2 no mixer, 4 no menu, 8 no module hooks, 16 no button, 32 no timer, 64 no workspace hooks
static _Thread_local int tBuildDepth;      // v535

static NSString *rb_logDir(void) {
    static NSString *dir; static dispatch_once_t once;
    dispatch_once(&once, ^{ dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/RolesBasedMixer"]; });
    return dir;
}
static NSString *rb_logPath(void) {
    static NSString *path; static dispatch_once_t once;
    dispatch_once(&once, ^{ path = [rb_logDir() stringByAppendingPathComponent:@"rb.log"]; });
    return path;
}
static void rb_log(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    s = [NSString stringWithFormat:@"%.3f %@\n", CFAbsoluteTimeGetCurrent(), s];
    static dispatch_queue_t q; static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("rb.log", DISPATCH_QUEUE_SERIAL); });
    dispatch_async(q, ^{
        NSString *dir = rb_logDir(), *path = rb_logPath();
        const char *dirC = dir.fileSystemRepresentation, *pathC = path.fileSystemRepresentation;
        if (!dirC || !pathC) return;
        struct stat dst;
        if (lstat(dirC, &dst) != 0) {
            NSError *err = nil;
            [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:@{ NSFilePosixPermissions: @0700 } error:&err];
            if (lstat(dirC, &dst) != 0) return;
            chmod(dirC, 0700);
        }
        if (!S_ISDIR(dst.st_mode)) return;
        int fd = open(pathC, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, 0600);
        if (fd < 0) return;
        struct stat st;
        if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode)) {
            const char *buf = s.UTF8String;
            if (buf) {
                size_t len = strlen(buf);
                while (len > 0) {
                    ssize_t w = write(fd, buf, len);
                    if (w <= 0) break;
                    buf += w; len -= (size_t)w;
                }
            }
        }
        close(fd);
    });
}

#define SEL_(x) sel_registerName(x)
// v324: every runtime-registered class gets a name unique per loaded build (stacked test builds in one process must never collide in objc_registerClassPair)
static NSString *rb_uniq(NSString *prefix) { static NSString *tag; static int n; static dispatch_once_t o; dispatch_once(&o, ^{ tag = [[[NSUUID UUID] UUIDString] substringToIndex:8]; }); return [NSString stringWithFormat:@"%@_%@_%d", prefix, tag, ++n]; }
static id msg0(id o, const char *sel) {
    SEL s = SEL_(sel);
    if (!o || ![o respondsToSelector:s]) return nil;
    return ((id(*)(id,SEL))objc_msgSend)(o, s);
}
// Final Cut returns nil, not an empty list, for an item without children,
// roles or sublanes. A nil result here means unreadable: there is no such
// getter, or it answered with something that is not a list.
static id rb_children(id item, const char *name) {
    if (![item respondsToSelector:SEL_(name)]) return nil;
    id list = [msg0(item, name) copy];
    if (!list) return @[];
    return [list isKindOfClass:NSArray.class] || [list isKindOfClass:NSSet.class] ||
        [list isKindOfClass:NSOrderedSet.class] ? list : nil;
}
static void *ptr0(id o, const char *sel) { return ((void *(*)(id,SEL))objc_msgSend)(o, SEL_(sel)); }
static BOOL bool0(id o, const char *sel) {
    SEL s = SEL_(sel);
    return o && [o respondsToSelector:s] && ((BOOL(*)(id,SEL))objc_msgSend)(o, s);
}
static NSString *str(id v) { return [v isKindOfClass:[NSString class]] ? v : nil; }

// ---- exported Flexo C++ (resolved with dlsym) ----
static AudioComponentDescription (*STDescribe)(unsigned);
static int (*G_AddConnectedNode)(void *g, const AudioComponentDescription *, void **outNode, void *dest, unsigned, unsigned);
static AudioUnit (*G_GetAU)(void *g, void *node);
static unsigned (*G_UnitChannels)(AudioUnit, unsigned, unsigned);
static double (*G_UnitSampleRate)(AudioUnit, unsigned, unsigned);
static void (*G_BeginFmt)(void *g);
static void (*G_EndFmt)(void *g);
static int (*G_ChangeInFmt)(void *g, void *node, double sr, unsigned ch, unsigned idx);
static int (*G_ConnectExt)(void *g, void *myNode, void *extGraph, void *extNode, unsigned myIn, unsigned extElem);
static BOOL resolveSyms(void) {
#define R(v, n) v = dlsym(RTLD_DEFAULT, n); if (!v) { rb_log(@"missing symbol %s", n); return NO; }
    R(STDescribe, "_ZN19STBuiltinAudioUnits8DescribeEj")
    R(G_AddConnectedNode, "_ZN12FFAudioGraph16AddConnectedNodeERK25AudioComponentDescriptionPP11FFAudioNodeS4_jj")
    R(G_GetAU, "_ZNK12FFAudioGraph27GetAudioUnitInstanceForNodeEP11FFAudioNode")
    R(G_UnitChannels, "_ZN12FFAudioGraph15GetUnitChannelsEP23ComponentInstanceRecordjj")
    R(G_UnitSampleRate, "_ZN12FFAudioGraph17GetUnitSampleRateEP23ComponentInstanceRecordjj")
    R(G_BeginFmt, "_ZN12FFAudioGraph18BeginFormatChangesEv")
    R(G_EndFmt, "_ZN12FFAudioGraph16EndFormatChangesEv")
    R(G_ChangeInFmt, "_ZN12FFAudioGraph21ChangeNodeInputFormatEP11FFAudioNodedjj")
    R(G_ConnectExt, "_ZN12FFAudioGraph25ConnectNodeToExternalNodeEP11FFAudioNodePS_S1_jj")
#undef R
    return YES;
}

// ---- roles ----
static NSString *mainUUIDOfRole(id role) {
    id m = msg0(role, "mainRole") ?: role;
    return str(msg0(m, "uuid"));
}
static NSString *mainNameOfRole(id role) {
    id m = msg0(role, "mainRole") ?: role;
    return str(msg0(m, "displayName")) ?: @"?";
}
static NSString *uidOfRole(id role) { return str(msg0(role, "uuid")); }          // main role: its own uid; subrole: the subrole's uid
static BOOL isSubRoleObj(id role) { return bool0(role, "isSubRole"); }
static NSString *nameOfRole(id role) { return str(msg0(role, "displayName")) ?: @"?"; }
static BOOL isAudioRole(id role) {      // FFRole description starts "<FFRole: 0x…>: A: Music-1 (music) …"
    return role && [[role description] rangeOfString:@">: A: "].location != NSNotFound;
}

// ---- bus clips in the timeline ----
static BOOL rbIsNameMatch(NSString *n) { return n && ([n isEqual:kRoleMixName] || [n hasPrefix:kBusPrefix] || [n hasPrefix:kMixPrefix] || [n hasPrefix:kSubMixPrefix] || [n hasSuffix:@" Mix"]); }      // v278: also "<Subrole> Mix" (subrole mixes); the silent-media test still decides
static BOOL rbsm_expanded(NSString *mainUID);      // RoleBusSubMix.m
static void rbc_paintCurves(void); static void rbl_poll(void);
static void rbst_poll(void); static void rbst_register(Class meta);      // RoleBusStyle.m (v393) static void rbl_register(Class meta);
static NSArray *gFakeSel; static int gSelFreeze, gSelAllow;      // v337 virtual selection / selection freeze (RoleBusFocus.m)
static BOOL rbsm_isDialogueMain(id role); static BOOL rbsm_subMixMain(id role); static void rbsm_raise(id clip, NSString *key, BOOL main); static void rbsm_setClipOn(id seq, id clip, BOOL on);
static void rbsm_reconcile(void); static void rbrm_reconcile(void); static NSString *rbsel_keep(NSString *(^op)(void));
static void rbg_lateInstall(void); static void rbg_pollMixes(void); static void rbmn_syncButton(void); static NSMutableDictionary *rbui_state(NSString *key); static BOOL rbui_inSubsView(id root); static NSString *rbui_mixTitle(BOOL opt); static BOOL gRBFNoFocus;
static BOOL rbsw_on(void); static void rbsw_tile(NSString *uid, int mode); static void rbsw_poll(void); static void rbsw_setStyle(BOOL single); static void rbsw_prepareShow(id root); static NSSet *rbsw_hiddenSet(id root); static BOOL rbsw_subVisible(id root, NSString *uid); static BOOL rbsw_anySub(id root); static NSString *rbsw_optSwitch(id root); static NSString *rbsw_optShow(id root); static int rbsw_focusMaster(void); static BOOL rbsw_preMinimize(void); static void rbsw_preMinimizeUndo(void); static NSDictionary *gSWPreSaved; static NSSet *gUIExpandOnly; static BOOL rbfm_beforeShow(void); static void rbfm_onShow(id root); static BOOL rbfm_onHide(id root); static void rbmn_mixTitleNow(void);      // RoleBusSingle.m
static int gODOn = -1; static BOOL gODTx, gODFull; static BOOL gODUseFull; static BOOL rbod_on(void);      /* 2026-12-12 one redraw per click, RoleBusFocus.m */ static void rbui_resetOnHide(void);
static long gUIVer; static void rbRefreshLiveMix(void); static void rbui_isolateSub(NSString *uid); static void rbui_toggleAllSubs(void); static BOOL rbui_applyFilter(NSString *why); static BOOL gEnforcing; static BOOL rbui_mixesOn(void); static BOOL rbui_hideClips(void); static BOOL rbui_hideClipsRaw(void); static BOOL rbui_hasMixClip(NSString *key); static BOOL rbExtrasOn(void); static NSString *doShowSubsOnlyUser(void); static void rbui_prepareShow(BOOL subsOnly); static BOOL gUIForceHC; static int gUIHold; static void rbui_reloadKeepingAnchor(NSSet *leaving); static BOOL rbui_showClipsOnShow(void); static void rbui_setHideClips(BOOL on); static BOOL rbui_subHidden(NSString *uid); static void rbui_toggleSub(NSString *uid); static BOOL rbui_fxMarked(NSString *uid); static int rbby_tag(NSString *uid); static NSString *rbby_tip(NSString *uid, int tag); static NSString *rbby_click(NSString *uid, BOOL group); static void rbby_badge(NSButton *b); static NSMutableDictionary *gBYTags; static void rbby_register(Class meta); static void rbui_resetOnHide(void); static BOOL rbui_audioOnly(id x); static NSSet *rbui_hiddenSubSet(void); static void rbui_register(Class meta); static void rbui_reloadTimeline(void); static BOOL rbRowFaderOn(void);
static BOOL rbMediaIsSilence(id item);
static BOOL rb_verifiedSilence(BOOL bytes);
static BOOL rb_busTemplate(id item, BOOL removing);
static _Atomic(long) gRBGen;
static BOOL gPerfOff;
static inline long rbFastKey(void) { return (gRBGen << 24) + (long)(CACurrentMediaTime() / 2.0) + 1; }
// Names and IDs are hints only. A relink or an attachment need not change
// either the title or the sequence generation.
static BOOL isBusClip(id item) {
    return item && rbIsNameMatch(str(msg0(item, "displayName"))) && rb_busTemplate(item, NO);
}
static BOOL rbIsMixSubrole(id r);
static id rbFirstRole(id clip) { for (id r in [msg0(clip, "roles") copy]) return r; return nil; }
// Master Mix clip: old name "Master Mix" or new "Mix - Master" (the latter unless the clip carries a real user subrole called "Master")
static BOOL isMasterClip(id item) {
    NSString *n = str(msg0(item, "displayName")); if (!n) return NO;
    if ([n isEqual:kMasterMixName]) return isBusClip(item);
    if (![n isEqual:kMasterMixLegacyClipName] || !isBusClip(item)) return NO;
    id r = rbFirstRole(item); if (r && bool0(r, "isSubRole") && !rbIsMixSubrole(r) && [nameOfRole(r) isEqual:@"Master"] && ![mainNameOfRole(r) isEqual:kMasterMixName]) return NO;
    return YES;
}
static NSString *mainUUIDOfClip(id clip) {
    if (isMasterClip(clip)) return kMasterUID;
    for (id r in [msg0(clip, "roles") copy]) { NSString *u = mainUUIDOfRole(r); if (u) return u; }
    return nil;
}
// v278: subrole mix clips ("<Subrole> Mix", on the subrole itself) are keyed by the SUBROLE uid; role / master mixes by main uuid / kMasterUID
// Role mix vs subrole mix is decided by the ROLE the clip carries, not by parsing the name: a role mix carries the "<Role> Mix" subrole (or, before migration,
// still the default subrole while named "Mix - <MainRole>" / "<Role> Role Mix" / "BUS · ..."); a subrole mix carries a real subrole.
static BOOL isSubMixClip(id c) {
    NSString *n = str(msg0(c, "displayName")); if (!n || !isBusClip(c) || isMasterClip(c)) return NO;
    if ([n isEqual:kRoleMixName] || [n hasPrefix:kBusPrefix] || [n hasSuffix:kRoleMixSuffix]) return NO;
    id r = rbFirstRole(c); if (!r) return NO;
    if (rbIsMixSubrole(r)) return NO;
    if ([n hasPrefix:kMixPrefix] && [[n substringFromIndex:kMixPrefix.length] isEqual:mainNameOfRole(r)]) return NO;
    return YES;
}
static NSString *busKeyOfClip(id clip) {
    if (isSubMixClip(clip)) { for (id r in [msg0(clip, "roles") copy]) { NSString *u = uidOfRole(r); if (u) return u; } return nil; }
    return mainUUIDOfClip(clip);
}
static BOOL rbIsMixSubrole(id r) { @try { if (!r || ![[r valueForKey:@"isSubRole"] boolValue]) return NO; NSString *mn = mainNameOfRole(r); return [nameOfRole(r) isEqual:[mn stringByAppendingString:@" Mix"]]; } @catch (id e) { return NO; } }
static BOOL rbRoleInBus(id r, NSString *key, BOOL sub) { return sub ? [uidOfRole(r) isEqual:key] : [mainUUIDOfRole(r) isEqual:key]; }
static BOOL rb_sourceConflict(id clip);
// A modified candidate still occupies its slot. Keep it out of visual
// helpers but never let a writer treat it as an absent, hidden bus.
static NSArray *scanBusClips(id root) {
    NSMutableArray *out = [NSMutableArray array];
    if (!root) return out;      // v359: no open project (arrayWithObject:nil used to throw "attempt to insert nil object", a caught exception that makes FCP abort at quit)
    @try {
        NSMutableArray *parents = [NSMutableArray arrayWithObject:root];
        id items = rb_children(root, "containedItems");
        if (![items isKindOfClass:NSArray.class]) return nil;
        [parents addObjectsFromArray:items];
        for (id p in parents) {
            id anch = rb_children(p, "anchoredItems");
            if (!anch) return nil;
            for (id a in anch) {
                if (isBusClip(a)) [out addObject:@{ @"clip": a, @"parent": p }];
                else if (rb_sourceConflict(a)) [out addObject:@{ @"clip":a, @"parent":p, @"conflict":@YES }];
            }
        }
    } @catch (id e) { rb_log(@"findBusClips exception %@", e); return nil; }
    return out;
}
static NSArray *findBusClips(id root) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *record in scanBusClips(root)) if (!record[@"conflict"]) [out addObject:record];
    return out;
}

static NSDictionary *rbm_stackState(id stack);
static BOOL rbm_channelsMatch(id dst, id src);
static NSNumber *rb_playback(id clip) {
    @try {
        return [clip respondsToSelector:SEL_("isPlaybackEnabled")] ? @(bool0(clip, "isPlaybackEnabled")) : nil;
    } @catch (id e) { return nil; }
}
static BOOL rb_busRoleMatchesTitle(id clip);
// A partial read, two clips for one bus, or a missing role is unsafe for a
// destructive edit. Never choose one of two live stacks to overwrite the other.
static NSDictionary *rb_liveByKey(NSArray *clips) {
    if (!clips) return nil;
    NSMutableDictionary *byKey = [NSMutableDictionary dictionary];
    for (NSDictionary *record in clips) {
        if (record[@"conflict"]) return nil;
        id clip = record[@"clip"];
        NSString *uid = busKeyOfClip(clip);
        if (!uid.length || byKey[uid] || !rb_busRoleMatchesTitle(clip) || !rb_playback(clip) ||
            !rbm_stackState(msg0(clip, "localAudioEffects"))) return nil;
        byKey[uid] = clip;
    }
    return byKey;
}

// ---- saved busses (hidden state) ----
// gStore[seqID] = NSMutableDictionary { mainRoleUUID : @{ clipData, stackData, stack (unarchived), name } }, or NSNull
static NSMutableDictionary *gStore;
// v13: saved busses live INSIDE the library bundle (<library>.fcpbundle/__RoleBus/<project id>.plist), so a duplicated
// library carries its own copy and can never change the original's busses. The "key" used everywhere is that file path.
static id activeSequence(void);
static NSString *libPathOfSeq(id seq) {
    id url = msg0(msg0(seq, "library"), "URL");
    return [url isKindOfClass:[NSURL class]] ? [(NSURL *)url path] : nil;
}
static void rbs_fixPresets(id stack);
static NSMutableDictionary *gStartRec;          // v162: store key -> NSNumber start TC (s) recorded in the file, NSNull = legacy file
static BOOL rbs_sync(NSString *key, id seq);
static NSString *rbdup_storeFile(id seq);
// Pure lookup. A detached export can have the same ID as an unrelated
// active project. It may use its own clips but cannot borrow another store.
static NSString *seqKeyOf(id obj) { return rbdup_storeFile(msg0(obj, "sequence")); }
static NSString *storePath(NSString *key) { return key; }
static id unarchive(NSData *d) {
    if (!d) return nil;
    @try {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        id ur = [NSKeyedUnarchiver unarchiveObjectWithData:d];
        rbs_fixPresets(ur);        // v186: a restored bundle effect keeps its preset NUMBER but not its active preset chain
        return ur;
#pragma clang diagnostic pop
    } @catch (id e) { rb_log(@"unarchive exception %@", e); return nil; }
}
static NSData *archive(id o) {
    if (!o) return nil;
    @try {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        return [NSKeyedArchiver archivedDataWithRootObject:o];
#pragma clang diagnostic pop
    } @catch (id e) { rb_log(@"archive exception %@", e); return nil; }
}

// ---- v470: NaN/Inf guards. Never write a non-finite number into a level, pan or gain; clamp to FCP's range (-inf..+12 dB). ----
#define RB_MAX_LIN 3.98107170553497      // +12 dB
#define RB_MIN_DB (-120.0)
// dB -> clamped dB; NAN in -> NAN out (caller must skip the write)
static double rb_clampDB(double dB) { if (isnan(dB)) return NAN; return dB > 12.0 ? 12.0 : (dB < RB_MIN_DB ? RB_MIN_DB : dB); }
static double rb_clampLin(double lin) { if (isnan(lin)) return NAN; return lin > RB_MAX_LIN ? RB_MAX_LIN : (lin < 0 ? 0 : lin); }
static double rb_clampPan(double p) { if (isnan(p)) return NAN; return p > 100 ? 100 : (p < -100 ? -100 : p); }
static id rbn_panCh(id stack);
// YES when the channel carries NaN/Inf (initial value, value at 0, or any key value)
static BOOL rb_chBad(id ch) {
    if (!ch) return NO;
    @try {
        if ([ch respondsToSelector:SEL_("curveDoubleValueAtTime:")] && !isfinite(((double(*)(id,SEL,CMTime))objc_msgSend)(ch, SEL_("curveDoubleValueAtTime:"), kCMTimeZero))) return YES;
        if ([ch respondsToSelector:SEL_("initialCurveDoubleValue")] && !isfinite(((double(*)(id,SEL))objc_msgSend)(ch, SEL_("initialCurveDoubleValue")))) return YES;
        if ([ch respondsToSelector:SEL_("getFirstKeyframeTime:curveDoubleValue:")]) {
            CMTime t = kCMTimeZero; double v = 0;
            BOOL ok = ((BOOL(*)(id,SEL,CMTime*,double*))objc_msgSend)(ch, SEL_("getFirstKeyframeTime:curveDoubleValue:"), &t, &v); int n = 0;
            while (ok && n++ < 2000) { if (!isfinite(v)) return YES; CMTime a = t; ok = ((BOOL(*)(id,SEL,CMTime,CMTime*,double*))objc_msgSend)(ch, SEL_("getKeyframeAfterTime:time:curveDoubleValue:"), a, &t, &v); }
        }
    } @catch (id e) {}
    return NO;
}
static void rb_chReset(id ch, double to) {
    @try {
        int g = 0;
        while (g++ < 2000 && [ch respondsToSelector:SEL_("keyframeCount")] && ((long(*)(id,SEL))objc_msgSend)(ch, SEL_("keyframeCount")) > 0) {
            CMTime t = kCMTimeZero; double v = 0;
            if (!((BOOL(*)(id,SEL,CMTime*,double*))objc_msgSend)(ch, SEL_("getFirstKeyframeTime:curveDoubleValue:"), &t, &v)) break;
            ((BOOL(*)(id,SEL,CMTime))objc_msgSend)(ch, SEL_("removeKeyframeAtTime:"), t);
        }
        ((void(*)(id,SEL,double))objc_msgSend)(ch, SEL_("setInitialCurveDoubleValue:"), to);
    } @catch (id e) { rb_log(@"chReset exception %@", e); }
}
static BOOL rb_stackBad(id st) { if (!st) return NO; @try { return rb_chBad(msg0(st, "audioLevelChannel")) || rb_chBad(rbn_panCh(st)); } @catch (id e) { return NO; } }
// replaces a NaN/Inf level with 0 dB (no keys) and a NaN/Inf pan with centre; returns YES when something was repaired
static BOOL rb_sanitizeStack(id st, NSString *why) {
    if (!st) return NO; BOOL fixed = NO;
    @try {
        id lc = msg0(st, "audioLevelChannel"); if (rb_chBad(lc)) { rb_chReset(lc, 1.0); fixed = YES; rb_log(@"SANITIZE: level of %@ was NaN/Inf -> 0 dB", why); }
        id pc = rbn_panCh(st); if (rb_chBad(pc)) { rb_chReset(pc, 0.0); fixed = YES; rb_log(@"SANITIZE: pan of %@ was NaN/Inf -> centre", why); }
    } @catch (id e) { rb_log(@"sanitize exception %@", e); }
    return fixed;
}
// The library can be moved or renamed. The project-specific filename
// must still match. Older files did not record a path at all.
static BOOL rb_storeIdentity(NSDictionary *file, NSString *key) {
    if (![file isKindOfClass:NSDictionary.class] || !key.length) return NO;
    NSString *stored = file[@"id"];
    return !stored || ([stored isKindOfClass:NSString.class] && [stored.lastPathComponent isEqual:key.lastPathComponent]);
}
static BOOL rb_validStore(NSDictionary *file, NSString *key);
static NSMutableDictionary *rb_decodeStore(NSString *path, NSDictionary *file) {
    if (!rb_validStore(file, path)) return nil;
    NSMutableDictionary *m = [NSMutableDictionary dictionary];
    [file[@"busses"] enumerateKeysAndObjectsUsingBlock:^(NSString *uuid, NSDictionary *e, BOOL *stop) {
        if (![e isKindOfClass:[NSDictionary class]] || ![e[@"stackData"] isKindOfClass:[NSData class]]) return;
        id stack = unarchive(e[@"stackData"]);
        if (!stack) { rb_log(@"saved bus %@ could not be restored", e[@"name"]); return; }
        if (!rbm_stackState(stack) || (e[@"enabled"] && ![e[@"enabled"] isKindOfClass:[NSNumber class]]) ||
            (e[@"subMix"] && ![e[@"subMix"] isKindOfClass:[NSNumber class]])) return;
        NSMutableDictionary *me = [e mutableCopy]; me[@"stack"] = stack; m[uuid] = me;
    }];
    if (m.count != [file[@"busses"] count]) return nil; // never cache or re-save a partial decode
    if ([NSThread isMainThread]) @synchronized (gStartRec) { gStartRec[path] = [file[@"startTC"] isKindOfClass:[NSNumber class]] ? file[@"startTC"] : (id)[NSNull null]; }
    rb_log(@"loaded %lu saved busses from %@", (unsigned long)m.count, path.lastPathComponent);
    return m;
}
static NSMutableDictionary *loadStoreFile(NSString *path) {
    return rb_decodeStore(path, [NSDictionary dictionaryWithContentsOfFile:path]);
}
static NSArray *rb_fileStamp(NSString *key);
static BOOL rb_flagged(NSString *key);
// 2026-12-05: a project made by Convert to Native Mix carries its mix in compound clips. Its store file says native=YES:
// no saved busses, no Show, no bus engine there (with the plugin installed it would otherwise play the mix twice).
static NSMutableDictionary *gNativeCache;
static BOOL rbIsNative(NSString *key) {
    if (!key) return NO;
    @synchronized ([NSValue class]) {
        if (!gNativeCache) gNativeCache = [NSMutableDictionary dictionary];
        NSArray *c = gNativeCache[key]; CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        NSArray *stamp = rb_fileStamp(key) ?: @[];
        if (c && now - [c[1] doubleValue] < 2.0 && [stamp isEqual:c[2]]) return [c[0] boolValue];
        id d = [NSDictionary dictionaryWithContentsOfFile:key];
        BOOL n = rb_validStore(d, key) && [d[@"native"] boolValue];
        gNativeCache[key] = @[@(n), @(now), stamp];
        return n;
    }
}
// 2026-12-16: the plugin keeps its hands off (no polls, no lane/focus upkeep, no filter reloads) while the timeline shows something that is not a
// plain project of ours: a Native Mix project, or the inside of a compound / opened clip (activeSequence is then not a project). Brian's crash: drilling in
// and out of the compounds of a Native Mix copy made the Marcus Mode check rewrite the lane focus at every step, then Final Cut threw and hung on quit.
// Only the proven Duplicate result can bypass processing during compound edits.
// A delayed task or a second root sharing a project name is never permission.
static char rbConversion;
static BOOL rb_converting(id seq) {
    NSString *path = seq ? objc_getAssociatedObject(seq, &rbConversion) : nil;
    return path && [path isEqual:rbdup_storeFile(seq)];
}
static BOOL rb_idleHere(void) {
    id seq = activeSequence(); if (!seq) return YES;
    if (rb_converting(seq)) return YES;
    if ([seq respondsToSelector:SEL_("isProject")] && !((BOOL(*)(id,SEL))objc_msgSend)(seq, SEL_("isProject"))) return YES;
    return rbIsNative(seqKeyOf(msg0(seq, "primaryObject")));
}
static void rbNativeForget(NSString *key) { @synchronized ([NSValue class]) { if (key) [gNativeCache removeObjectForKey:key]; } }
// A file can be restored at the same path without changing its project ID
// or start time. Keep the immutable bus preimage separately from editable
// decoded stacks. Metadata-only writes need not close an active AU editor.
static char rbStoreRevisions, rbStoreToken, rbStorePreimage;
static NSMutableDictionary *rb_revisions(void) {
    NSMutableDictionary *map = objc_getAssociatedObject(gStore, &rbStoreRevisions);
    if (!map && gStore) {
        map = [NSMutableDictionary dictionary];
        objc_setAssociatedObject(gStore, &rbStoreRevisions, map, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return map;
}
static id rb_ownerToken(id object) {
    if (!object) return nil;
    id token = objc_getAssociatedObject(object, &rbStoreToken);
    if (!token) {
        token = [NSObject new];
        objc_setAssociatedObject(object, &rbStoreToken, token, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return token;
}
static NSArray *rb_fileStamp(NSString *key) {
    struct stat s;
    if (!key || lstat(key.fileSystemRepresentation, &s) || !S_ISREG(s.st_mode)) return nil;
    return @[@(s.st_dev), @(s.st_ino), @(s.st_size), @(s.st_mtimespec.tv_sec), @(s.st_mtimespec.tv_nsec),
             @(s.st_ctimespec.tv_sec), @(s.st_ctimespec.tv_nsec)];
}
// The graph must not consult the mutable editor cache. Remember existence
// separately so that a lost file cannot turn a known project into a new one.
static NSMutableSet *gExpectedStores;
static BOOL rb_expectedStore(NSString *key, BOOL remember) {
    @synchronized ([NSValue class]) {
        if (remember) {
            if (!gExpectedStores) gExpectedStores = [NSMutableSet set];
            [gExpectedStores addObject:key];
        }
        return [gExpectedStores containsObject:key];
    }
}
static BOOL rb_verifiedAbsent(NSString *key) {
    struct stat s;
    if (!key.length || !lstat(key.fileSystemRepresentation, &s) || errno != ENOENT ||
        rb_expectedStore(key, NO) || rb_flagged(key)) return NO;
    NSString *dir = key.stringByDeletingLastPathComponent;
    if (lstat(dir.fileSystemRepresentation, &s)) {
        if (errno != ENOENT || lstat(dir.stringByDeletingLastPathComponent.fileSystemRepresentation, &s)) return NO;
    }
    return S_ISDIR(s.st_mode);
}
static BOOL rb_optionalFlag(id value) {
    return !value || ([value isKindOfClass:NSNumber.class] && ([value isEqual:@YES] || [value isEqual:@NO]));
}
static NSString *const kVerifyAnchors = @"verifyAnchors";
static NSString *const kPendingNative = @"pendingNativeConversion";
static BOOL rb_validStore(NSDictionary *file, NSString *key) {
    if (!rb_storeIdentity(file, key) || file[kPendingNative] || ![file[@"busses"] isKindOfClass:NSDictionary.class] ||
        !rb_optionalFlag(file[@"native"]) || ([file[@"native"] boolValue] && [file[@"busses"] count])) return NO;
    id verify = file[kVerifyAnchors];
    if (verify && ![verify isKindOfClass:NSArray.class]) return NO;
    for (NSString *uid in verify)
        if (![uid isKindOfClass:NSString.class] || !file[@"busses"][uid]) return NO;
    for (NSString *uid in file[@"busses"]) {
        NSDictionary *e = file[@"busses"][uid];
        if (![uid isKindOfClass:NSString.class] || !uid.length || ![e isKindOfClass:NSDictionary.class] ||
            !rb_optionalFlag(e[@"enabled"]) || !rb_optionalFlag(e[@"subMix"]) ||
            (e[@"main"] && (![e[@"main"] isKindOfClass:NSString.class] || ![e[@"main"] length])) ||
            ![e[@"stackData"] isKindOfClass:NSData.class] || ![e[@"stackData"] length]) return NO;
    }
    return YES;
}
static NSArray *rb_mixImage(NSDictionary *file) {
    return @[file[@"busses"] ?: @{}, file[@"startTC"] ?: NSNull.null,
             file[@"startTime"] ?: NSNull.null, @([file[@"native"] boolValue])];
}
static NSArray *rb_storeOwner(NSString *key) {
    id seq = activeSequence();
    if (!seq || ![key isEqual:rbdup_storeFile(seq)]) return nil;
    return @[rb_ownerToken(seq), rb_ownerToken(msg0(seq, "library")) ?: NSNull.null];
}
static void rb_rememberStore(NSString *key, NSDictionary *file, NSArray *owner, NSArray *stamp) {
    if (file) rb_expectedStore(key, YES);
    rb_revisions()[key] = @{@"image":rb_mixImage(file), @"owner":owner ?: @[], @"stamp":stamp ?: @[]};
}
static BOOL rb_cacheMatches(NSString *key, NSDictionary *file) {
    if (file && !rb_validStore(file, key)) return NO;
    NSDictionary *record = key ? rb_revisions()[key] : nil;
    NSArray *owner = key ? rb_storeOwner(key) : nil;
    if (!record) return !file || ![file[@"busses"] count];
    return (!owner || [record[@"owner"] isEqual:owner]) && [record[@"image"] isEqual:rb_mixImage(file)];
}
static BOOL rb_editingStore(NSString *key);
static NSDictionary *savedBusses(NSString *seqID, NSString *seqName) {
    if (!seqID || rbIsNative(seqID)) return nil;
    if (![NSThread isMainThread]) return loadStoreFile(seqID);
    @synchronized (gStore) {
        NSDictionary *record = rb_revisions()[seqID];
        NSArray *owner = rb_storeOwner(seqID) ?: record[@"owner"];
        NSArray *stamp = rb_fileStamp(seqID);
        id cached = gStore[seqID];
        BOOL same = [record[@"owner"] isEqual:owner];
        if (cached && same && (!stamp || [record[@"stamp"] isEqual:stamp])) return [cached copy];
        NSDictionary *file = [NSDictionary dictionaryWithContentsOfFile:seqID];
        if ((file ? !rb_validStore(file, seqID) : !rb_verifiedAbsent(seqID)) ||
            (stamp && ![stamp isEqual:rb_fileStamp(seqID)])) return nil;
        if (cached && same && [record[@"image"] isEqual:rb_mixImage(file)]) {
            rb_rememberStore(seqID, file, owner, stamp);
            return [cached copy];
        }
        if (!cached && !file && same && ![record[@"stamp"] count]) return nil;
        if (cached && rb_editingStore(seqID)) return nil;
        [gStartRec removeObjectForKey:seqID];
        [gStore removeObjectForKey:seqID];
        rb_rememberStore(seqID, file, owner, stamp);
        if (cached) gRBGen++;
        if (!file || [file[@"native"] boolValue]) return nil;
        NSMutableDictionary *entries = rb_decodeStore(seqID, file);
        if (entries) gStore[seqID] = entries;
        return [entries copy];
    }
}
// Check the whole preimage inside the coordinated write, including when
// the only intended change is to a presentation or recovery field.
static BOOL rb_publishStore(NSString *key, NSDictionary *file, NSDictionary *before) {
    if (!rb_validStore(file, key) || (before && !rb_storeIdentity(before, key))) return NO;
    NSFileCoordinator *coordinator = [[NSFileCoordinator alloc] initWithFilePresenter:nil];
    __block BOOL written = NO;
    NSError *error = nil;
    [coordinator coordinateWritingItemAtURL:[NSURL fileURLWithPath:key] options:NSFileCoordinatorWritingForReplacing
        error:&error byAccessor:^(NSURL *url) {
        if (![url.path isEqual:key]) return;
        NSDictionary *current = [NSDictionary dictionaryWithContentsOfFile:key];
        if (before) {
            if (![before isEqual:current]) return;
            written = [file writeToFile:key atomically:YES];
        } else {
            if (current || [NSFileManager.defaultManager fileExistsAtPath:key]) return;
            NSData *data = [NSPropertyListSerialization dataWithPropertyList:file format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
            written = [data writeToFile:key options:NSDataWritingWithoutOverwriting error:nil];
        }
    }];
    if (!written || error) return NO;
    rb_expectedStore(key, YES);
    rbNativeForget(key);
    return YES;
}
static BOOL rb_saveUpdate(NSString *key, NSDictionary *file) {
    return rb_publishStore(key, file, objc_getAssociatedObject(file, &rbStorePreimage));
}
// Read-modify-write also preserves pending recovery, lane, focus and UI state.
// An unreadable existing file is never equivalent to a new, empty one.
static NSMutableDictionary *rb_storeForUpdate(NSString *key, NSString *name) {
    if (!key.length) return nil;
    NSDictionary *file = [NSDictionary dictionaryWithContentsOfFile:key];
    if (file) {
        rb_expectedStore(key, YES);
        if (!rb_validStore(file, key)) return nil;
        NSMutableDictionary *edit = [file mutableCopy];
        objc_setAssociatedObject(edit, &rbStorePreimage, file, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return edit;
    }
    if (!rb_verifiedAbsent(key)) return nil;
    return [@{ @"project": name ?: @"", @"id": key, @"busses": @{}, @"version": @2 } mutableCopy];
}
static NSString *const kOffRecovery = @"offRecovery";
typedef BOOL (^RBStoreEdit)(NSMutableDictionary *file);
static BOOL rb_writeStoreEdited(NSString *seqID, NSString *seqName, NSDictionary *entries, NSArray *offKeys, CMTime start, RBStoreEdit edit) {
    if (rbIsNative(seqID)) { rb_log(@"NOT saved: '%@' is a Native Mix project (its mix is in compound clips)", seqName); return NO; }
    // v14: never save outside an existing library (e.g. right after the library was renamed, or no library known)
    NSString *libDir = [[seqID stringByDeletingLastPathComponent] stringByDeletingLastPathComponent];
    BOOL isDir = NO;
    if (!seqID || ![[NSFileManager defaultManager] fileExistsAtPath:libDir isDirectory:&isDir] || !isDir) {
        rb_log(@"NOT saved: library folder missing for '%@' (%@)", seqName, libDir); return NO;
    }
    NSMutableDictionary *outFile = rb_storeForUpdate(seqID, seqName);
    if (!outFile || !rb_cacheMatches(seqID, objc_getAssociatedObject(outFile, &rbStorePreimage)) || [outFile[@"native"] boolValue] || ![outFile[@"busses"] isKindOfClass:[NSDictionary class]]) return NO;
    NSMutableDictionary *b = [NSMutableDictionary dictionary];
    [entries enumerateKeysAndObjectsUsingBlock:^(NSString *uuid, NSDictionary *e, BOOL *stop) {
        NSMutableDictionary *pe = [NSMutableDictionary dictionary];
        for (NSString *k in @[@"clipData", @"stackData", @"name", @"enabled", @"subMix", @"main"]) if (e[k]) pe[k] = e[k];
        b[uuid] = pe;
    }];
    for (NSDictionary *entry in b.allValues) if (![entry[@"stackData"] isKindOfClass:[NSData class]]) return NO;
    NSString *dir = [seqID stringByDeletingLastPathComponent];
    if (![[NSFileManager defaultManager] fileExistsAtPath:dir] &&
        ![[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:NO attributes:nil error:nil]) return NO;
    if (seqName.length) outFile[@"project"] = seqName;
    outFile[@"id"] = seqID;
    outFile[@"busses"] = b;
    outFile[@"version"] = @2;
    if (offKeys) {
        // Write the retry list in the *same atomic save* as all stacks, before
        // removing anything. It survives partial removal and a process restart.
        NSArray *pending = outFile[kOffRecovery] ?: @[];
        if (![pending isKindOfClass:[NSArray class]]) return NO;
        NSMutableOrderedSet *keys = [NSMutableOrderedSet orderedSetWithArray:pending];
        [keys addObjectsFromArray:offKeys];
        for (NSString *uid in keys) if (!b[uid]) return NO;
        outFile[kOffRecovery] = keys.array;
    }
    if (CMTIME_IS_NUMERIC(start)) {
        outFile[@"startTC"] = @(CMTimeGetSeconds(start));
        outFile[@"startTime"] = CFBridgingRelease(CMTimeCopyAsDictionary(start, kCFAllocatorDefault));
    }
    NSArray *owner = rb_storeOwner(seqID) ?: rb_revisions()[seqID][@"owner"];
    if (edit && !edit(outFile)) return NO;
    BOOL ok = rb_saveUpdate(seqID, outFile);
    if (ok) {
        NSArray *stamp = rb_fileStamp(seqID);
        ok = stamp && [outFile isEqual:[NSDictionary dictionaryWithContentsOfFile:seqID]];
        if (ok) rb_rememberStore(seqID, outFile, owner, stamp);
    }
    rb_log(@"saved %lu busses for '%@' ok=%d", (unsigned long)b.count, seqName, ok);
    return ok;
}
static BOOL rb_writeStoreAt(NSString *seqID, NSString *seqName, NSDictionary *entries, NSArray *offKeys, CMTime start) {
    return rb_writeStoreEdited(seqID, seqName, entries, offKeys, start, nil);
}
static BOOL rb_writeCurrent(NSString *seqID, NSString *seqName, NSDictionary *entries, NSArray *offKeys, RBStoreEdit edit) {
    id seq = activeSequence();
    CMTime start = kCMTimeInvalid;
    if ([NSThread isMainThread] && [seqID isEqual:rbdup_storeFile(seq)] && bool0(seq, "isProject")) {
        NSDictionary *time = msg0(seq, "startTimeDict");
        if ([time isKindOfClass:[NSDictionary class]]) start = CMTimeMakeFromDictionary((__bridge CFDictionaryRef)time);
        NSNumber *record = gStartRec[seqID];
        if (!CMTIME_IS_NUMERIC(start) || ![record isKindOfClass:[NSNumber class]] ||
            fabs(CMTimeGetSeconds(start) - record.doubleValue) > 1e-9) return NO;
    }
    return rb_writeStoreEdited(seqID, seqName, entries, offKeys, start, edit);
}
static BOOL rb_writeStore(NSString *seqID, NSString *seqName, NSDictionary *entries, NSArray *offKeys) {
    return rb_writeCurrent(seqID, seqName, entries, offKeys, nil);
}
static BOOL writeStore(NSString *seqID, NSString *seqName, NSDictionary *entries) {
    return rb_writeStore(seqID, seqName, entries, nil);
}

// ---- which busses apply to a root object right now ----
static double stackVolume(id stack) {
    id ch = msg0(stack, "audioLevelChannel");
    SEL s = SEL_("curveDoubleValueAtTime:");
    if (!ch || ![ch respondsToSelector:s]) return 1;
    double v = ((double(*)(id,SEL,CMTime))objc_msgSend)(ch, s, kCMTimeZero);
    return isfinite(v) ? v : 1;
}
static NSArray *rbf_params(id fx);
// pan = the stack's intrinsic surround-panner effect, parameter "Amount" (-100 left .. 100 right); nil when the bus has no panner
static id rbn_panCh(id stack) {
    @try { id fx = msg0(stack, "surroundPannerEffect"); if (!fx) return nil; for (NSDictionary *d in rbf_params(fx)) if ([d[@"name"] isEqualToString:@"Amount"]) return d[@"ch"]; } @catch (id e) {}
    return nil;
}
static double rbn_panOf(id stack) { id ch = rbn_panCh(stack); double v = ch ? ((double(*)(id,SEL,CMTime))objc_msgSend)(ch, SEL_("curveDoubleValueAtTime:"), kCMTimeZero) : 0; return isfinite(v) ? v : 0; }
static double rbn_panAtT(id stack, double t) { id ch = rbn_panCh(stack); double v = ch ? ((double(*)(id,SEL,CMTime))objc_msgSend)(ch, SEL_("curveDoubleValueAtTime:"), CMTimeMakeWithSeconds(t, 24000)) : 0; return isfinite(v) ? v : 0; }   // v158: keyframed pan
static long rbn_panKeyCount(id stack) { id ch = rbn_panCh(stack); return (ch && [ch respondsToSelector:SEL_("keyframeCount")]) ? ((long(*)(id,SEL))objc_msgSend)(ch, SEL_("keyframeCount")) : 0; }
static BOOL stackActive(id stack) {
    if (!stack) return NO;
    @try {
        if (fabs(rbn_panOf(stack)) > 0.001 || rbn_panKeyCount(stack) > 0) return YES;
        if ([msg0(stack, "effects") count] > 0) return YES;
        id ch = msg0(stack, "audioLevelChannel");     // a level curve with keyframes counts even if its value at 0 s is 0 dB
        if (ch && [ch respondsToSelector:SEL_("keyframeCount")] && ((long(*)(id,SEL))objc_msgSend)(ch, SEL_("keyframeCount")) > 0) return YES;
        return fabs(stackVolume(stack) - 1.0) > 0.001;
    } @catch (id e) { return YES; }
}
// subrole uid -> @{main, name, role} for the audio subroles used by the project
static _Atomic(long) gRBGen;        // v156: bumped on every sequence edit / project switch; invalidates the role caches below
static NSDictionary *subRoleMapRaw(id root);
static NSDictionary *subRoleMap(id root) {     // cached per (root, generation, 2 s): was recomputed per item per role on every slow refresh
    static __weak id cRoot; static long cGen = -1; static CFAbsoluteTime cAt; static NSDictionary *cMap; static NSObject *lock; static dispatch_once_t once; dispatch_once(&once, ^{ lock = [NSObject new]; });
    @synchronized (lock) {
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (cMap && cRoot == root && cGen == gRBGen && now - cAt < 2.0) return cMap;
    }
    long generation = gRBGen;
    NSDictionary *m = subRoleMapRaw(root);
    @synchronized (lock) {
        if (!m || generation != gRBGen) return nil;
        cRoot = root; cGen = generation; cAt = CFAbsoluteTimeGetCurrent(); cMap = m;
    }
    return m;
}
// Use real assignments to check the advertised role partition. A parent
// can remain advertised while a connected or nested subrole is missing.
static BOOL rbn2_content(id root, int depth, NSMutableDictionary *roles);
static BOOL rbn2_membership(id root, int depth, NSMutableDictionary *roles, NSMutableDictionary *assigned);
static NSDictionary *rb_usageWithAssignments(id root, NSMutableDictionary *assigned) {
    long generation = gRBGen;
    NSMutableDictionary *used = [NSMutableDictionary dictionary];
    @try {
        if (!root || !rbn2_membership(root, 0, used, assigned) || generation != gRBGen) return nil;
        return [used copy];
    } @catch (id e) { return nil; }
}
static NSDictionary *rb_usage(id root) { return rb_usageWithAssignments(root, nil); }
static NSDictionary *rb_audioParents(id root) {
    id roles = rb_children(root, "roles");
    if (!roles) return nil;
    NSMutableDictionary *parents = [NSMutableDictionary dictionary];
    for (id r in roles) {
        if (!isAudioRole(r)) continue;
        NSString *uid = uidOfRole(r), *main = mainUUIDOfRole(r);
        if (!uid.length || !main.length || (isSubRoleObj(r) == [uid isEqual:main]) ||
            (parents[uid] && ![parents[uid] isEqual:main])) return nil;
        parents[uid] = main;
    }
    return parents;
}
static NSDictionary *subRoleMapRaw(id root) {
    NSDictionary *used = rb_usage(root);
    id advertised = rb_children(root, "roles");
    if (!used || !advertised) return nil;
    NSMutableDictionary *m = [NSMutableDictionary dictionary];
    for (id r in advertised) {
        if (!isSubRoleObj(r) || !isAudioRole(r) || rbIsMixSubrole(r) || !rbsm_subMixMain(r)) continue;
        NSString *u = uidOfRole(r), *mu = mainUUIDOfRole(r);
        if (!u || !mu || [u isEqual:mu] || (used[u] && ![used[u] isEqual:mu])) return nil;
        if (used[u]) m[u] = @{ @"main": mu, @"name": nameOfRole(r), @"role": r };
    }
    return [m copy];
}
// v593 (Brian 2026-11-22, compound-clip model): a DISABLED mix clip (FCP's Disable, V, or the mixer's M) SILENCES its role / subrole (Master Mix: the whole mix),
// like disabling a compound clip's role component. (v379-v592 it bypassed the bus.) The saved entry carries the same flag while the clip is hidden.
static BOOL clipOn(id clip) { @try { return bool0(clip, "isPlaybackEnabled"); } @catch (id e) { return YES; } }
static BOOL entryOn(NSDictionary *e) { id v = [e isKindOfClass:[NSDictionary class]] ? e[@"enabled"] : nil; return ![v isKindOfClass:[NSNumber class]] || [v boolValue]; }
static NSString *seqNameOf(id obj);
// Only the editor owns gStore and its mutable nested entries. Its atomic
// on-disk plist is the publication point for hidden stacks. A shown mix
// needs a second snapshot for exports, which can have stale clip copies.
// Publish only immutable values, scoped to the full library/project path.
static os_unfair_lock gLiveMixLock = OS_UNFAIR_LOCK_INIT;
static NSDictionary *gLiveMix;
static NSString *gLiveMixKey;
static __weak id gLiveRoot;
static long gLiveGen;
// Set before anchoring, including during reentrant actionEnd calls. Graph
// readers never touch the main thread's mutable Show or recovery objects.
static char rbPendingBusUID;
// Routing needs a confirmed playback bit even when a stack is unavailable.
// Destructive edits still require rb_liveByKey and a complete readable stack.
static NSDictionary *rb_routingClips(id root) {
    NSArray *records = scanBusClips(root);
    if (!records) return nil;
    NSMutableDictionary *live = [NSMutableDictionary dictionary];
    for (NSDictionary *record in records) {
        id clip = record[@"clip"];
        NSString *uid = busKeyOfClip(clip);
        if (record[@"conflict"] || !uid.length || live[uid] || !rb_busRoleMatchesTitle(clip) || !rb_playback(clip)) return nil;
        NSString *pending = objc_getAssociatedObject(clip, &rbPendingBusUID);
        if (pending && ![pending isEqual:uid]) return nil;
        live[uid] = clip;
    }
    return live;
}
// Both the graph and strip resolve each UID independently. An
// unconfirmed live object may add a mute, never undo a saved one.
static NSNumber *rb_effectiveOn(NSDictionary *saved, NSNumber *visible, BOOL pending) {
    if (pending && !saved) return nil;
    if (pending && !entryOn(saved)) return @NO;
    return visible ?: @(entryOn(saved));
}
// Read once per strip refresh. An unavailable file or a conflicting
// timeline is a distinct display state, never a guessed live setting.
static NSDictionary *rb_muteSnapshot(id root) {
    NSString *key = seqKeyOf(root);
    if (!key || root != msg0(activeSequence(), "primaryObject")) return nil;
    NSArray *stamp = rb_fileStamp(key);
    if (stamp) rb_expectedStore(key, YES);
    NSDictionary *file = stamp ? [NSDictionary dictionaryWithContentsOfFile:key] : nil;
    if (stamp ? !rb_validStore(file, key) : !rb_verifiedAbsent(key)) return nil;
    NSDictionary *live = rb_routingClips(root), *saved = file[@"busses"];
    if (!live || [file[@"native"] boolValue]) return nil;
    NSMutableSet *pending = [NSMutableSet setWithArray:file[kVerifyAnchors] ?: @[]];
    NSMutableSet *uids = [NSMutableSet setWithArray:saved.allKeys ?: @[]];
    [uids addObjectsFromArray:live.allKeys];
    NSMutableSet *muted = [NSMutableSet set];
    for (NSString *uid in uids) {
        id clip = live[uid];
        NSNumber *on = clip ? rb_playback(clip) : nil;
        if (clip && !on) return nil;
        if (clip && objc_getAssociatedObject(clip, &rbPendingBusUID)) [pending addObject:uid];
        NSNumber *effective = rb_effectiveOn(saved[uid], on, [pending containsObject:uid]);
        if (!effective) return nil;
        if (!effective.boolValue) [muted addObject:uid];
    }
    if (root != msg0(activeSequence(), "primaryObject") || ![key isEqual:seqKeyOf(root)] ||
        (stamp ? ![stamp isEqual:rb_fileStamp(key)] : !rb_verifiedAbsent(key))) return nil;
    return @{@"muted":[muted copy], @"pending":[pending copy]};
}
static void rbRefreshLiveMix(void) {
    if (![NSThread isMainThread]) return;
    id root = msg0(activeSequence(), "primaryObject");
    NSString *key = gEnabled && !rb_idleHere() ? seqKeyOf(root) : nil;
    long gen = gRBGen;
    // Invalidate first. A failed archive or a reentrant project switch
    // must not leave the preceding owner's mix available under this key.
    os_unfair_lock_lock(&gLiveMixLock);
    gLiveMix = nil; gLiveRoot = root; gLiveMixKey = key; gLiveGen = gen;
    os_unfair_lock_unlock(&gLiveMixLock);
    NSMutableDictionary *next = [NSMutableDictionary dictionary];
    if (key) {
        if (rb_editingStore(key)) return;
        NSDictionary *live = rb_routingClips(root);
        if (!live) return;
        for (NSString *uid in live) {
            id clip = live[uid];
            NSNumber *on = rb_playback(clip); NSString *main = mainUUIDOfClip(clip);
            if (!on || !main.length) return;
            if (objc_getAssociatedObject(clip, &rbPendingBusUID)) {
                next[[uid copy]] = @{@"pendingRestore":@YES, @"enabled":on};
                continue;
            }
            if (!on.boolValue) {
                next[[uid copy]] = @{@"enabled":@NO, @"main":[main copy], @"subMix":@(isSubMixClip(clip))};
                continue;
            }
            NSData *stack = archive(msg0(clip, "localAudioEffects"));
            NSData *owner = archive(clip);
            if (!stack || !owner || !rbm_channelsMatch(unarchive(stack), msg0(clip, "localAudioEffects"))) return;
            next[[uid copy]] = @{@"stackData":[stack copy], @"clipData":[owner copy], @"enabled":on,
                                 @"main":[main copy], @"subMix":@(isSubMixClip(clip))};
        }
        if (gen != gRBGen || root != msg0(activeSequence(), "primaryObject") || ![key isEqual:seqKeyOf(root)]) return;
    }
    NSDictionary *snapshot = [next copy];
    os_unfair_lock_lock(&gLiveMixLock);
    if (root == gLiveRoot && key == gLiveMixKey && gen == gRBGen && gen == gLiveGen) gLiveMix = snapshot;
    os_unfair_lock_unlock(&gLiveMixLock);
}
static void rbRefreshChangedMix(id root) {
    NSString *key = gEnabled && !rb_idleHere() ? seqKeyOf(root) : nil;
    os_unfair_lock_lock(&gLiveMixLock);
    BOOL changed = root != gLiveRoot || gLiveGen != gRBGen || !gLiveMix ||
        (key != gLiveMixKey && ![key isEqual:gLiveMixKey]);
    os_unfair_lock_unlock(&gLiveMixLock);
    if (changed) rbRefreshLiveMix();
}
static NSDictionary *rbExportMix(id root, NSString *key, BOOL exporting, BOOL *blocked) {
    if ([NSThread isMainThread]) {
        id active = msg0(activeSequence(), "primaryObject");
        if ((active != root || exporting) && [key isEqual:seqKeyOf(active)]) rbRefreshLiveMix();
        else rbRefreshChangedMix(active);
    }
    os_unfair_lock_lock(&gLiveMixLock);
    NSDictionary *live = gLiveMix;
    NSString *path = gLiveMixKey;
    id owner = gLiveRoot;
    long generation = gLiveGen;
    os_unfair_lock_unlock(&gLiveMixLock);
    if ((!exporting && owner == root) || ![key isEqual:path]) return nil;
    if (!owner || !live || generation != gRBGen) {
        *blocked = YES;
        rb_log(@"Export paused. No current snapshot for %@.", key.lastPathComponent);
        return nil;
    }
    return live;
}
static BOOL rb_stillPublished(NSDictionary *snapshot) {
    os_unfair_lock_lock(&gLiveMixLock);
    BOOL current = snapshot == gLiveMix && gLiveRoot && gLiveGen == gRBGen;
    os_unfair_lock_unlock(&gLiveMixLock);
    return current;
}
static _Atomic(BOOL) gRBNoOwnerFix;
static void rbEnsureOwner(id stack, NSDictionary *entry) {
    static char ownerTag;
    if (!stack || gRBNoOwnerFix || ![stack respondsToSelector:SEL_("resetAnchoredObject:persist:")]) return;
    @synchronized (stack) {
        if (msg0(stack, "anchoredObject") || objc_getAssociatedObject(stack, &ownerTag)) return;
        NSData *data = entry[@"clipData"];
        id clip = [data isKindOfClass:NSData.class] ? unarchive(data) : nil;
        if (!clip || ![clip isKindOfClass:objc_getClass("FFAnchoredObject")]) return;
        ((void(*)(id,SEL,id,BOOL))objc_msgSend)(stack, SEL_("resetAnchoredObject:persist:"), clip, NO);
        objc_setAssociatedObject(stack, &ownerTag, clip, OBJC_ASSOCIATION_RETAIN);
    }
}
static BOOL rbStackHasEditor(id st) {
    Class ec = objc_getClass("FFAudioEffectEditorWindowController"); if (!ec || !st) return NO;
    @try { for (id fx in [msg0(st, "effects") copy]) if (((id(*)(id,SEL,id))objc_msgSend)((id)ec, SEL_("windowControllerForEffect:"), fx)) return YES; } @catch (id e) {}
    return NO;
}
static NSString *seqNameOf(id obj) { return str(msg0(msg0(obj, "sequence"), "displayName")); }
static NSString *seqIDOf(id obj) { return str(msg0(msg0(obj, "sequence"), "mediaIdentifier")); }
// One immutable input per graph, including Master. The host still owns
// the local shown clips and their running native AU editors. Hidden and
// export stacks are always decoded privately for this graph.
static CMTime rbs_time(id dictionary);
static BOOL rb_matchingStart(NSDictionary *disk, id seq) {
    if (!disk[@"startTime"] && !disk[@"startTC"]) return YES; // legacy absolute keys
    CMTime start = rbs_time(msg0(seq, "startTimeDict"));
    if (!CMTIME_IS_NUMERIC(start)) return NO;
    if (disk[@"startTime"]) {
        CMTime stored = rbs_time(disk[@"startTime"]);
        if (!CMTIME_IS_NUMERIC(stored) || CMTimeCompare(start, stored)) return NO;
    }
    NSNumber *tc = disk[@"startTC"];
    return !tc || ([tc isKindOfClass:NSNumber.class] && fabs(CMTimeGetSeconds(start) - tc.doubleValue) < 1e-9);
}
static NSDictionary *rb_planSnapshot(id root, BOOL exporting, NSString *key, NSDictionary *disk) {
    NSDictionary *saved = disk[@"busses"] ?: @{};
    BOOL blocked = NO;
    NSDictionary *published = rbExportMix(root, key, exporting, &blocked);
    if (blocked) return nil;
    NSDictionary *local = published ? @{} : rb_routingClips(root);
    if (!local) return nil;
    NSMutableSet *uids = [NSMutableSet setWithArray:saved.allKeys];
    if (published) [uids addObjectsFromArray:published.allKeys];
    [uids addObjectsFromArray:local.allKeys];
    NSMutableArray *busses = [NSMutableArray array];
    NSDictionary *parents = uids.count ? rb_audioParents(root) : @{};
    NSDictionary *used = nil;
    NSMutableDictionary *assigned = [NSMutableDictionary dictionary];
    NSMutableDictionary *plan = [@{@"shown":@(published.count || local.count)} mutableCopy];
    NSSet *verify = disk[kVerifyAnchors] ? [NSSet setWithArray:disk[kVerifyAnchors]] : nil;
    for (NSString *uid in uids) {
        id clip = local[uid];
        NSDictionary *visible = published[uid];
        BOOL pending = [verify containsObject:uid] || [visible[@"pendingRestore"] boolValue] ||
            (clip && objc_getAssociatedObject(clip, &rbPendingBusUID));
        NSNumber *liveOn = clip ? rb_playback(clip) : visible[@"enabled"];
        if ((clip || visible) && !liveOn) return nil;
        NSNumber *on = rb_effectiveOn(saved[uid], liveOn, pending);
        if (!on) return nil;
        // Only these UIDs await confirmation. A genuine survivor or a
        // confirmed sibling can carry independent edits during recovery.
        // Prefer the durable stack and honor a mute from either source.
        if (pending) {
            clip = nil;
            visible = nil;
        }
        NSDictionary *entry = visible ?: saved[uid];
        BOOL silent = !on.boolValue;
        id stack = nil;
        if (!silent) {
            if (clip) stack = msg0(clip, "localAudioEffects");
            if (clip && !rbm_stackState(stack)) {
                // A surviving enabled anchor can still use its committed
                // stack. Unknown playback and unknown archives never imply unity.
                if (!entry || !entryOn(entry) || exporting) return nil;
                stack = nil;
            }
            if (!stack && [entry[@"stackData"] isKindOfClass:NSData.class]) {
                if (!visible && !rb_matchingStart(disk, msg0(root, "sequence"))) return nil;
                stack = unarchive(entry[@"stackData"]);
            }
            if (!rbm_stackState(stack)) return nil;
            if (clip && exporting) {
                id copy = unarchive(archive(stack));
                if (!rbm_channelsMatch(copy, stack)) return nil;
                stack = copy;
            }
            if (!stackActive(stack)) continue;
            if (!clip) rbEnsureOwner(stack, entry);
        }
        if ([uid isEqual:kMasterUID]) {
            if (silent) plan[@"silent"] = @YES;
            else plan[@"master"] = stack;
            continue;
        }
        if (!used) used = rb_usageWithAssignments(root, assigned);
        if (!parents || !used || (parents[uid] && used[uid] && ![parents[uid] isEqual:used[uid]])) return nil;
        NSString *current = parents[uid] ?: used[uid];
        BOOL sub = clip ? isSubMixClip(clip) : ([entry[@"subMix"] boolValue] || (current && ![current isEqual:uid]));
        NSString *main = sub ? (clip ? mainUUIDOfClip(clip) : (current ?: entry[@"main"])) : uid;
        if (sub && !current && !main && !clip && !visible && !pending) continue; // dormant legacy role
        if (!main.length || (sub && [main isEqual:uid]) ||
            (current && ![current isEqual:main]) || (entry[@"main"] && ![entry[@"main"] isEqual:main])) return nil;
        NSMutableDictionary *bus = [@{@"main":main} mutableCopy];
        if (used[uid]) bus[@"assigned"] = @YES;
        if (sub) bus[@"sub"] = uid;
        if (silent) bus[@"silent"] = @YES;
        else bus[@"stack"] = stack;
        [busses addObject:[bus copy]];
    }
    // A Master can wrap a full set without any active role buses.
    // Do not invent an assignment for each subrole's implicit parent.
    if (!used && plan[@"master"]) used = rb_usageWithAssignments(root, assigned);
    if (used) plan[@"assigned"] = [assigned copy];
    plan[@"busses"] = [busses copy];
    if (published && !rb_stillPublished(published)) return nil;
    return [plan copy];
}
static NSDictionary *rbPlanForRequest(id root, BOOL exporting) {
    if (rb_converting(msg0(root, "sequence"))) return @{};
    NSString *key = seqKeyOf(root);
    if (!key) return rb_planSnapshot(root, exporting, nil, nil);
    // A writer publishes with atomic replacement. Retry the whole snapshot
    // on a racing revision, without ever using the editor's mutable stacks.
    // An edit that bumps the role generation mid-snapshot is a racing
    // revision too. Its refusal is retried rather than returned.
    for (int i = 0; i < 4; i++) {
        long generation = gRBGen;
        NSArray *stamp = rb_fileStamp(key);
        if (stamp) rb_expectedStore(key, YES);
        else if (!rb_verifiedAbsent(key)) return nil;
        NSDictionary *disk = stamp ? [NSDictionary dictionaryWithContentsOfFile:key] : nil;
        if (stamp && !rb_validStore(disk, key)) return nil;
        NSDictionary *plan = [disk[@"native"] boolValue] ? @{} : rb_planSnapshot(root, exporting, key, disk);
        if (![key isEqual:seqKeyOf(root)]) return nil;
        if (!plan && generation != gRBGen) continue;
        if (stamp ? [stamp isEqual:rb_fileStamp(key)] : rb_verifiedAbsent(key)) return plan;
    }
    return nil;
}
static NSDictionary *rbPlaybackPlan(id root) { return rbPlanForRequest(root, NO); }
static NSArray *bussesFor(id root, BOOL *fromClips) {
    NSDictionary *plan = rbPlaybackPlan(root);
    if (fromClips) *fromClips = [plan[@"shown"] boolValue];
    return plan[@"busses"] ?: @[];
}

// ---- output meter (self-check) ----
static struct { _Atomic(double) tot, lo, hi; _Atomic(long) frames; _Atomic(float) lpL, hpPrevX, hpPrevY; } gMeter;
static OSStatus meterNotify(void *ref, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, UInt32 bus, UInt32 n, AudioBufferList *io) {
    if (!gMeterOn || !flags || !n || (*flags & kAudioUnitRenderAction_PostRenderError) || !(*flags & kAudioUnitRenderAction_PostRender) || !io || io->mNumberBuffers < 1) return noErr;
    const float *x = (const float *)io->mBuffers[0].mData;
    if (!x || io->mBuffers[0].mDataByteSize < n * sizeof(float)) return noErr;
    float lp = gMeter.lpL, px = gMeter.hpPrevX, py = gMeter.hpPrevY;
    const float aL = 0.0194f, aH = 0.56f;      // ~150 Hz low-pass, ~6 kHz high-pass at 48 kHz
    double t = 0, l = 0, h = 0;
    for (UInt32 i = 0; i < n; i++) {
        float v = x[i];
        lp += aL * (v - lp);
        float hp = aH * (py + v - px); px = v; py = hp;
        t += v * v; l += lp * lp; h += hp * hp;
    }
    gMeter.lpL = lp; gMeter.hpPrevX = px; gMeter.hpPrevY = py;
    gMeter.tot += t; gMeter.lo += l; gMeter.hi += h; gMeter.frames += n;
    return noErr;
}
static void startMeterTimer(void) {
    static dispatch_source_t timer; if (timer) return;
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(0, 0));
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, NSEC_PER_SEC / 2, NSEC_PER_MSEC * 20);
    dispatch_source_set_event_handler(timer, ^{
        if (!gMeterOn || gMeter.frames < 4800) return;
        double t = gMeter.tot, l = gMeter.lo, h = gMeter.hi; long f = gMeter.frames;
        gMeter.tot = gMeter.lo = gMeter.hi = 0; gMeter.frames = 0;
        rb_log(@"METER rms=%.4f low=%.4f high=%.5f frames=%ld", sqrt(t / f), sqrt(l / f), sqrt(h / f), f);
    });
    dispatch_resume(timer);
}

// ---- hooks ----
static void *(*gOrigAdjust)(id, SEL, id);
static void *(*gOrigNew)(id, SEL, void *, id);
static _Thread_local int tInner;                 // inside an effects bus's request for its dry inner stream
static _Thread_local int tChild;                 // we are creating one of our child streams
static _Thread_local void *tCfg;                 // (__bridge) NSDictionary to apply to the next root adjust
static _Thread_local void *tCfgSrc;              // the source that config is meant for
// The effects bus copies its options and may request its dry stream later
// on a different thread. Bind an answer to a distinct immutable playRoles
// instance. Equal membership, the source address and arrival order are
// insufficient. If the host rebuilds the set, never guess another answer.
static char rbSourceTag, rbRequestTag, rbRequestFailed, rbHandoff;
// A synchronous inner failure must also invalidate the outer stream,
// even if the host returns a non-nil stream after seeing a nil child.
static _Thread_local void *tExpectedRoles, *tExpectedSource;
static void *rbCreateOuter(id src, SEL cmd, void *ctx, id opts, NSSet *handoff) {
    void *oldRoles = tExpectedRoles, *oldSource = tExpectedSource;
    tExpectedRoles = (__bridge void *)handoff;
    tExpectedSource = (__bridge void *)src;
    @try {
        void *r = gOrigNew(src, cmd, ctx, opts);
        if (handoff && objc_getAssociatedObject(handoff, &rbRequestFailed) && r) {
            (void)CFBridgingRelease(r);
            return NULL;
        }
        return r;
    } @finally { tExpectedRoles = oldRoles; tExpectedSource = oldSource; }
}
static _Atomic(unsigned long) gStreamEpoch = 1;
static void rbSetEngineEnabled(BOOL enabled) {
    gEnabled = NO;
    ++gStreamEpoch;
    ++gRBGen;
    gEnabled = enabled;
}
static NSObject *rbSourceToken(id src) {
    @synchronized (src) {
        NSObject *token = objc_getAssociatedObject(src, &rbSourceTag);
        if (!token) {
            token = [NSObject new];
            objc_setAssociatedObject(src, &rbSourceTag, token, OBJC_ASSOCIATION_RETAIN);
        }
        return token;
    }
}
static NSSet *rbRequestRoles(id src, NSSet *roles, NSDictionary *answer, unsigned long epoch) {
    if (![roles isKindOfClass:NSSet.class] || !roles.count || !src || !answer || !gEnabled || epoch != gStreamEpoch) return nil;
    NSSet *request = [[NSSet alloc] initWithArray:roles.allObjects];
    if (request == roles || objc_getAssociatedObject(request, &rbRequestTag)) return nil;
    NSDictionary *ticket = @{@"source":rbSourceToken(src), @"epoch":@(epoch), @"answer":answer};
    // Keep the provenance bit after consumption or cancellation. A second
    // callback for that request must never be treated as an ordinary root.
    objc_setAssociatedObject(request, &rbHandoff, @YES, OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject(request, &rbRequestTag, ticket, OBJC_ASSOCIATION_RETAIN);
    return request;
}
static void rbCancelRequests(NSArray *requests) {
    for (NSSet *request in requests) @synchronized (request) {
        objc_setAssociatedObject(request, &rbRequestTag, nil, OBJC_ASSOCIATION_RETAIN);
    }
}
static NSDictionary *rbTakeAnswer(id src, NSSet *request, unsigned long epoch) {
    if (!request || !src) return nil;
    NSObject *token = rbSourceToken(src);
    @synchronized (request) {
        NSDictionary *ticket = objc_getAssociatedObject(request, &rbRequestTag);
        if (!ticket || ticket[@"source"] != token) return nil;
        objc_setAssociatedObject(request, &rbRequestTag, nil, OBJC_ASSOCIATION_RETAIN);
        if (!gEnabled || epoch != gStreamEpoch || epoch != [ticket[@"epoch"] unsignedLongValue]) return nil;
        return ticket[@"answer"];
    }
}
static _Thread_local int tNoMasterMeter;
static _Thread_local int tMasterOuter;           // inside the outer request of a master effects bus
static _Thread_local void *tMasterRequest;         // (__bridge) master stack to put on the NEXT root adjust of tMasterSrc
static _Thread_local void *tMasterSrc;
static const void *kChildrenKey = &kChildrenKey;
static Class gMixClass;
static _Atomic(BOOL) gWantMeters, gMeterForce, gIgnoreStacks;   // gWantMeters: a view shows meters -> build a child for every audio role

static void *rb_adjust(id self, SEL _cmd, id opts) {
    void *raw = gOrigAdjust(self, _cmd, opts);
    BOOL master = tMasterRequest && !tCfg && !tInner && (__bridge void *)self == tMasterSrc;
    if (!master && (!tCfg || tInner || (__bridge void *)self != tCfgSrc)) return raw;
    id res = (__bridge id)raw;
    if (!res) return raw;
    NSDictionary *cfg = (__bridge NSDictionary *)(master ? tMasterRequest : tCfg);
    if (master) tMasterRequest = NULL; else tCfg = NULL;
    @try {
        NSSet *roles = cfg[@"roles"];
        if (roles) {
            ((void(*)(id,SEL,id))objc_msgSend)(res, SEL_("setPlayRoles:"), roles);
            id actual = msg0(res, "playRoles");
            if (![actual isEqual:roles] || (cfg[@"handoff"] && actual != roles)) {
                rb_log(@"adjust: Final Cut did not preserve the mix request");
                return raw;
            }
        }
        if (cfg[@"stack"]) {
            ((void(*)(id,SEL,int))objc_msgSend)(res, SEL_("addStreamAudioFlags:"), 0x7c);
            ((void(*)(id,SEL,id))objc_msgSend)(res, SEL_("setAudioEffects:"), cfg[@"stack"]);
            if ([res respondsToSelector:SEL_("audioEffects")]) {
                id stack = msg0(res, "audioEffects");
                if (stack != cfg[@"stack"] && !rbm_channelsMatch(stack, cfg[@"stack"])) return raw;
            }
        }
        if ([cfg isKindOfClass:NSMutableDictionary.class]) [(NSMutableDictionary *)cfg setObject:@YES forKey:@"applied"];
    } @catch (id e) { rb_log(@"exception in adjust %@", e); }
    return raw;
}

static NSString *rbm_meterKey(id root, NSString *uuid);
static NSString *rb_meterForPlayback(id root, id opts, NSString *uid) {
    return bool0(opts, "isForPlayback") ? rbm_meterKey(root, uid) : nil;
}
static void rbm_attachMeter(id child, NSString *uuid, unsigned long epoch);     // RoleBusModel.m
static void rbm_attachMeterAU(AudioUnit au, NSString *uuid, id stream, unsigned long epoch);
static void *buildSubMix(id src, SEL _cmd, void *ctx, id opts, NSDictionary *roleCfg, unsigned long epoch);
static void *rbConnectChildren(id src, SEL _cmd, void *ctx, id opts, NSArray *cfgs, NSString *tag, unsigned long epoch,
                               id mix, void *graph, void *mixNode, unsigned ch, double sr) {
    NSMutableArray *children = [NSMutableArray array];
    unsigned idx = 0;
    NSMutableArray *requests = [NSMutableArray array];
    BOOL complete = NO;
    @try {
        for (NSDictionary *cfg in cfgs) {
            if (!gEnabled || gStreamEpoch != epoch) return NULL;
            id child = nil;
            if ([cfg[@"silent"] boolValue]) continue;      // v593: a disabled mix -> no child = its roles are not played
            if (cfg[@"subs"] && !cfg[@"stack"]) {
                // main role without an own bus but with subrole busses: its child IS the subrole mix
                tChild++;
                @try { child = (__bridge_transfer id)buildSubMix(src, _cmd, ctx, opts, cfg, epoch); }
                @finally { tChild--; }
            } else {
                __attribute__((objc_precise_lifetime)) NSMutableDictionary *request = [cfg mutableCopy];
                if (cfg[@"subs"]) {
                    NSSet *roles = rbRequestRoles(src, cfg[@"roles"], @{@"sub":cfg}, epoch);
                    if (!roles) return NULL;
                    [requests addObject:roles];
                    request[@"roles"] = roles;
                    request[@"handoff"] = @YES;
                }
                tCfg = (__bridge void *)request; tCfgSrc = (__bridge void *)src; tChild++;
                @try { child = (__bridge_transfer id)rbCreateOuter(src, _cmd, ctx, opts, cfg[@"subs"] ? request[@"roles"] : nil); }
                @finally { tChild--; tCfg = NULL; tCfgSrc = NULL; }
                if (!request[@"applied"]) return NULL;
            }
            if (!child) { rb_log(@"child %u is nil", idx); return NULL; }
            int err = G_ConnectExt(graph, mixNode, ptr0(child, "graph"), ptr0(child, "pullNode"), idx,
                               ((unsigned(*)(id,SEL))objc_msgSend)(child, SEL_("pullElem")));
            if (err) { rb_log(@"child %u connect err=%d", idx, err); return NULL; }
            if (cfg[@"meter"] && cfg[@"roles"]) rbm_attachMeter(child, rb_meterForPlayback(msg0(src, "anchoredObject"), opts, cfg[@"uuid"] ?: mainUUIDOfRole([cfg[@"roles"] anyObject])), epoch);
            [children addObject:child]; idx++;
        }
        rb_log(@"  %@ %u ch %.0f Hz, %u children connected", tag, ch, sr, idx);
        objc_setAssociatedObject(mix, kChildrenKey, children, OBJC_ASSOCIATION_RETAIN);
        if (!gEnabled || epoch != gStreamEpoch) return NULL;
        complete = YES;
        return (__bridge_retained void *)mix;
    } @finally {
        if (!complete) rbCancelRequests(requests); // failed connection, later child, switch or exception
    }
}

// cfgs: @[ @{roles, stack?, meter?, uuid?, subs?, subRest?} ]. top = the project-level mix (feeds the master meter)
static void *assembleMix(id src, SEL _cmd, void *ctx, id opts, id plain, NSArray *cfgs, NSString *tag, BOOL top, unsigned long epoch) {
    if (!plain) return NULL;
#ifdef RB_GRAPH_FIXTURE
    // A nested submix is connected like any other child stream.
    id mix = [NSClassFromString(@"FixtureMix") new] ?: [NSObject new];
    return rbConnectChildren(src, _cmd, ctx, opts, cfgs, tag, epoch, mix, NULL, NULL, 2, 48000);
#else
    id mix = ((id(*)(id,SEL,id,void *,id))objc_msgSend)([gMixClass alloc], SEL_("initWithSourceAudio:context:options:"), src, ctx, plain);
    if (!mix) { rb_log(@"mix init failed"); return NULL; }
    void *graph = ptr0(mix, "graph"), *outNode = ptr0(mix, "pullNode");
    AudioComponentDescription d = STDescribe(0x756e6954 /* 'uniT', FCP's built-in mixer unit */);
    void *mixNode = NULL;
    int err = G_AddConnectedNode(graph, &d, &mixNode, outNode, 0, 0);
    if (err || !mixNode) { rb_log(@"AddConnectedNode err=%d", err); return NULL; }
    AudioUnit au = G_GetAU(graph, mixNode);
    if (!au) return NULL;
    UInt32 zero = 0, count = 0, sz = sizeof(count);
    AudioUnitSetProperty(au, 0xfa46, 0, 0, &zero, 4);
    AudioUnitGetProperty(au, kAudioUnitProperty_ElementCount, kAudioUnitScope_Input, 0, &count, &sz);
    unsigned ch = G_UnitChannels(au, kAudioUnitScope_Output, 0);
    double sr = G_UnitSampleRate(au, kAudioUnitScope_Output, 0);
    if (count < cfgs.count) { rb_log(@"not enough mixer inputs"); return NULL; }
    if (top) {
#ifdef ROLEBUS_TEST_ACCESSORS
        AudioUnitAddRenderNotify(au, meterNotify, NULL);
#endif
        if (!tMasterOuter && !tNoMasterMeter) rbm_attachMeterAU(au, rb_meterForPlayback(msg0(src, "anchoredObject"), opts, kMasterUID), mix, epoch);        // no master bus: master meter = the mix itself
    }
    if (!ch || !isfinite(sr) || sr <= 0) return NULL;
    G_BeginFmt(graph);
    @try {
        for (unsigned i = 0; i < count; i++)
            if (G_ChangeInFmt(graph, mixNode, sr, ch, i)) return NULL;
    } @finally { G_EndFmt(graph); }

    return rbConnectChildren(src, _cmd, ctx, opts, cfgs, tag, epoch, mix, graph, mixNode, ch, sr);
#endif
}
// the subrole mix of one main role: one child per subrole bus (own stack) + the unbussed subroles
static void *buildSubMix(id src, SEL _cmd, void *ctx, id opts, NSDictionary *roleCfg, unsigned long epoch) {
    id plain = (__bridge id)gOrigAdjust(src, SEL_("_adjustAudioStreamOptions:"), opts);
    NSMutableArray *cfgs = [NSMutableArray array];
    NSMutableString *desc = [NSMutableString string];
    for (NSDictionary *s in roleCfg[@"subs"]) {
        if ([s[@"silent"] boolValue]) { [cfgs addObject:@{ @"roles": s[@"roles"], @"silent": @YES }]; [desc appendFormat:@"[%@ SILENT] ", nameOfRole([s[@"roles"] anyObject])]; continue; }
        [cfgs addObject:@{ @"roles": s[@"roles"], @"stack": s[@"stack"], @"meter": @YES, @"uuid": s[@"uuid"] }];
        [desc appendFormat:@"[%@ fx=%lu vol=%.1f] ", nameOfRole([s[@"roles"] anyObject]), (unsigned long)[msg0(s[@"stack"], "effects") count], stackVolume(s[@"stack"])];
    }
    NSSet *rest = roleCfg[@"subRest"];
    if (rest.count) {
        if (gWantMeters || gMeterForce) {       // one plain child per remaining subrole so each can be metered
            NSMutableDictionary *byU = [NSMutableDictionary dictionary];
            for (id r in rest) { NSString *u = uidOfRole(r) ?: @"?"; if (!byU[u]) byU[u] = [NSMutableSet set]; [byU[u] addObject:r]; }
            for (NSString *u in byU) { BOOL isSub = NO; for (id r in byU[u]) if (isSubRoleObj(r)) isSub = YES;
                if (!isSub) { [cfgs addObject:@{ @"roles": byU[u] }]; [desc appendFormat:@"[%@ plain, no meter] ", nameOfRole([byU[u] anyObject])]; continue; }      // v377: the main role itself must not write the ROLE meter slot (same uuid as the role child -> the slot alternated with a silent writer, reading ~3 dB low)
                [cfgs addObject:@{ @"roles": byU[u], @"meter": @YES, @"uuid": u }]; [desc appendFormat:@"[%@ plain] ", nameOfRole([byU[u] anyObject])]; }
        } else { [cfgs addObject:@{ @"roles": rest }]; [desc appendFormat:@"[rest=%lu roles] ", (unsigned long)rest.count]; }
    }
    NSString *tag = [NSString stringWithFormat:@"submix of '%@' %@ -", mainNameOfRole([roleCfg[@"roles"] anyObject]), desc];
    rb_log(@"subMix src=%p %@", src, tag);
    return assembleMix(src, _cmd, ctx, opts, plain, cfgs, @"subMixer", NO, epoch);
}
static NSUInteger distinctSubs(NSSet *roles) { NSMutableSet *u = [NSMutableSet set]; for (id r in roles) if (isSubRoleObj(r)) { NSString *x = uidOfRole(r); if (x) [u addObject:x]; } return u.count; }
static BOOL rb_mixCoverage(NSDictionary *plan, NSSet *roles, BOOL full) {
    NSMutableDictionary *inputs = [NSMutableDictionary dictionary];
    NSMutableSet *families = [NSMutableSet set];
    for (id role in roles) {
        if (!isAudioRole(role)) continue;
        NSString *uid = uidOfRole(role), *main = mainUUIDOfRole(role);
        if (!uid.length || !main.length || inputs[uid] || (isSubRoleObj(role) == [uid isEqual:main])) return NO;
        inputs[uid] = main; [families addObject:main];
    }
    NSDictionary *assigned = plan[@"assigned"];
    if (full && !assigned) return NO;
    for (NSString *uid in assigned)
        if ((full || inputs[uid]) && ![inputs[uid] isEqual:assigned[uid]]) return NO;
    for (NSDictionary *bus in plan[@"busses"]) {
        if (![bus[@"assigned"] boolValue]) continue;
        NSString *main = bus[@"main"], *sub = bus[@"sub"];
        if (full && ![families containsObject:main]) return NO;
        // A request for an unrelated stem may omit this bus. A parent
        // filter cannot split a missing subrole from the rest of its family.
        if (sub && (full || inputs[main] || inputs[sub]) && ![inputs[sub] isEqual:main]) return NO;
    }
    return YES;
}
static void *buildMix(id src, SEL _cmd, void *ctx, id opts, id rootObj, NSDictionary *plan, unsigned long epoch, BOOL *required) {
    NSArray *busses = plan[@"busses"];
    BOOL masterSilent = [plan[@"silent"] boolValue];
    *required = busses.count || masterSilent;
    id plain = (__bridge id)gOrigAdjust(src, SEL_("_adjustAudioStreamOptions:"), opts);
    if (!plain) return NULL;
    // If the request is already limited to some roles (role stems on export), stay inside that set.
    NSSet *incoming = msg0(plain, "playRoles");
    NSSet *all0 = incoming.count ? incoming : msg0(rootObj, "roles");
    // A dedicated subrole can also carry ordinary audio. Its silent
    // template contributes zero, but no role may disappear by name.
    if (![all0 isKindOfClass:NSSet.class]) return NULL;
    NSSet *all = all0;
    NSMutableArray *cfgs = [NSMutableArray array];
    NSMutableSet *used = [NSMutableSet set];
    NSMutableString *desc = [NSMutableString string];
    NSMutableSet *bussed = [NSMutableSet set];
    // role busses and subrole busses, grouped by main role (subrole bus entries carry @"sub" = subrole uid)
    NSMutableArray *mains = [NSMutableArray array]; NSMutableDictionary *mainStack = [NSMutableDictionary dictionary], *subsBy = [NSMutableDictionary dictionary]; NSMutableSet *mainSilent = [NSMutableSet set];
    for (NSDictionary *b in busses) {
        NSString *m = b[@"main"]; if (![mains containsObject:m]) [mains addObject:m];
        if (b[@"sub"]) { if (!subsBy[m]) subsBy[m] = [NSMutableArray array]; [subsBy[m] addObject:b]; }
        else if ([b[@"silent"] boolValue]) [mainSilent addObject:m];
        else mainStack[m] = b[@"stack"];
    }
    BOOL fullMix = !incoming.count || bool0(plain, "isForPlayback");
    if (fullMix && masterSilent) { rb_log(@"buildMix '%@': Master Mix disabled -> silent", seqNameOf(rootObj)); return assembleMix(src, _cmd, ctx, opts, plain, @[], @"mixer (master silent)", YES, epoch); }
    if (!incoming.count && !plan[@"assigned"] && !*required) {
        // A meter-only request may use the unmodified source when the
        // full split is uncertain. Never silently omit part of the edit.
        NSMutableDictionary *assigned = [NSMutableDictionary dictionary];
        if (!rb_usageWithAssignments(rootObj, assigned)) return NULL;
        plan = @{@"assigned":[assigned copy]};
    }
    if (!rb_mixCoverage(plan, all, !incoming.count)) return NULL;
    for (NSString *m in mains) {
        NSMutableSet *r = [NSMutableSet set];
        for (id role in all) if (![used containsObject:role] && [mainUUIDOfRole(role) isEqual:m]) [r addObject:role];
        if (!r.count) continue;
        if ([mainSilent containsObject:m]) { [used unionSet:r]; [bussed addObject:m]; [cfgs addObject:@{ @"roles": r, @"silent": @YES }]; [desc appendFormat:@"[%@ SILENT] ", mainNameOfRole([r anyObject])]; continue; }
        NSMutableArray *subCfgs = [NSMutableArray array]; NSMutableSet *rest = [NSMutableSet setWithSet:r];
        for (NSDictionary *sb in subsBy[m]) {
            NSMutableSet *sr = [NSMutableSet set];
            for (id role in r) if ([uidOfRole(role) isEqual:sb[@"sub"]]) [sr addObject:role];
            if (!sr.count) continue;
            [rest minusSet:sr];
            if ([sb[@"silent"] boolValue]) [subCfgs addObject:@{ @"roles": sr, @"silent": @YES, @"uuid": sb[@"sub"] }];
            else [subCfgs addObject:@{ @"roles": sr, @"stack": sb[@"stack"], @"uuid": sb[@"sub"] }];
        }
        if (!mainStack[m] && !subCfgs.count) continue;
        [used unionSet:r]; [bussed addObject:m];
        NSMutableDictionary *cfg = [@{ @"roles": r, @"meter": @YES, @"uuid": m } mutableCopy];
        if (mainStack[m]) cfg[@"stack"] = mainStack[m];
        if (subCfgs.count) { cfg[@"subs"] = subCfgs; cfg[@"subRest"] = rest; }
        else if ((gWantMeters || gMeterForce) && distinctSubs(r) >= 2) { cfg[@"subs"] = @[]; cfg[@"subRest"] = rest; }   // only so every subrole can be metered
        [cfgs addObject:cfg];
        [desc appendFormat:@"[%@ fx=%lu vol=%.1f subs=%lu] ", mainNameOfRole([r anyObject]), (unsigned long)[msg0(mainStack[m], "effects") count], mainStack[m] ? stackVolume(mainStack[m]) : 0.0, (unsigned long)subCfgs.count];
    }
    // A role stem outside the mix and a meter-only request may still
    // use the original source. A failed mute or effect may never do so.
    *required = cfgs.count > 0;
    if (gWantMeters || gMeterForce) {     // plain (effect-less) child per remaining audio main role, only so each role can be metered
        NSMutableDictionary *byMain = [NSMutableDictionary dictionary];
        for (id role in all) if (![used containsObject:role] && isAudioRole(role)) {
            NSString *u = mainUUIDOfRole(role); if (!u || [bussed containsObject:u]) continue;
            if (!byMain[u]) byMain[u] = [NSMutableSet set];
            [byMain[u] addObject:role];
        }
        for (NSString *u in byMain) { [used unionSet:byMain[u]];
            if (distinctSubs(byMain[u]) >= 2) [cfgs addObject:@{ @"roles": byMain[u], @"meter": @YES, @"uuid": u, @"subs": @[], @"subRest": byMain[u] }];
            else [cfgs addObject:@{ @"roles": byMain[u], @"meter": @YES, @"uuid": u }]; [desc appendFormat:@"[%@ plain] ", mainNameOfRole([byMain[u] anyObject])]; }
    }
    if (!cfgs.count) return NULL;                     // no bus applies to this request: normal stream
    NSMutableSet *rest = [NSMutableSet setWithSet:all];
    [rest minusSet:used];
    if (rest.count) [cfgs addObject:@{ @"roles": rest }];
    rb_log(@"buildMix '%@' src=%p busses: %@rest=%lu roles, incoming=%lu", seqNameOf(rootObj), src, desc, (unsigned long)rest.count, (unsigned long)incoming.count);
    return assembleMix(src, _cmd, ctx, opts, plain, cfgs, @"mixer", YES, epoch);
}

static void *rbInnerStream(id src, SEL cmd, void *ctx, id opts, NSSet *incoming, NSSet *expected, unsigned long epoch) {
    void *r = NULL;
    NSSet *request = expected ?: incoming;
    void *old = tExpectedRoles;
    tExpectedRoles = NULL;
    tNoMasterMeter++;
    @try {
        if (incoming != request || tBuildDepth >= 6) return NULL;
        NSDictionary *answer = rbTakeAnswer(src, incoming, epoch);
        if (!answer) return NULL;
        id plain = (__bridge id)gOrigAdjust(src, SEL_("_adjustAudioStreamOptions:"), opts);
        if (![msg0(plain, "playRoles") isEqual:incoming]) return NULL;
        NSDictionary *plan = answer[@"master"];
        tBuildDepth++;
        @try {
            if (plan) {
                BOOL required = YES;
                r = buildMix(src, cmd, ctx, opts, msg0(src, "anchoredObject"), plan, epoch, &required);
                // A Master with no affected roles needs its original input.
                if (!r && !required) {
                    tInner++;
                    @try { r = gOrigNew(src, cmd, ctx, opts); }
                    @finally { tInner--; }
                }
            } else if (answer[@"sub"]) r = buildSubMix(src, cmd, ctx, opts, answer[@"sub"], epoch);
        } @finally { tBuildDepth--; }
        return r;
    } @catch (id e) { rb_log(@"exception in inner stream %@", e); return NULL; }
    @finally {
        tNoMasterMeter--;
        tExpectedRoles = old;
        if (!r && request) objc_setAssociatedObject(request, &rbRequestFailed, @YES, OBJC_ASSOCIATION_RETAIN);
    }
}

static void *rb_newStream(id self, SEL _cmd, void *ctx, id opts) {
    unsigned long epoch = gStreamEpoch;
    Dl_info di = {0}; int inner = 0;
    if (dladdr(__builtin_return_address(0), &di) && di.dli_sname && strstr(di.dli_sname, "ConnectBuss")) inner = 1;
    if (tMasterOuter > 0 && gLogAll) rb_log(@"  [master outer active] request inner=%d tChild=%d src=%p masterSrc=%p caller=%s", inner, tChild, self, tMasterSrc, di.dli_sname ?: "?");
    NSSet *expected = tExpectedSource == (__bridge void *)self ? (__bridge id)tExpectedRoles : nil;
    @try {
        NSSet *incoming = msg0(opts, "playRoles");
        if (expected || (incoming && objc_getAssociatedObject(incoming, &rbHandoff)))
            return rbInnerStream(self, _cmd, ctx, opts, incoming, expected, epoch);
    } @catch (id e) {
        if (expected) objc_setAssociatedObject(expected, &rbRequestFailed, @YES, OBJC_ASSOCIATION_RETAIN);
        return NULL;
    }
    if (gEnabled && !tChild && !inner) {
        BOOL required = YES;
        @try {
            id obj = msg0(self, "anchoredObject");
            if (bool0(obj, "isPrimaryObjectForSequence")) {
                NSDictionary *plan = gIgnoreStacks ? @{} : rbPlanForRequest(obj, !bool0(opts, "isForPlayback"));
                if (!plan) {
                    static CFAbsoluteTime said;
                    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
                    if (now - said > 5) { said = now; rb_log(@"stream refused: cannot read the mixes of this project"); }
                    return NULL;
                }
                BOOL fromClips = [plan[@"shown"] boolValue];
                NSArray *busses = plan[@"busses"] ?: @[];
                id master = nil; NSSet *masterRoles = nil;
                if (!gIgnoreStacks && rbMasterOn()) {
                    id plain = (__bridge id)gOrigAdjust(self, SEL_("_adjustAudioStreamOptions:"), opts);
                    NSSet *incoming = msg0(plain, "playRoles");
                    if (!incoming.count || bool0(plain, "isForPlayback")) {
                        master = plan[@"master"];
                        // A full mix contains the root's roles. A solo/mute
                        // playback filter must keep exactly its own subset.
                        if (incoming.count) masterRoles = incoming;
                        else {
                            NSMutableSet *allRoles = [NSMutableSet set];
                            for (id role in [msg0(obj, "roles") copy]) [allRoles addObject:role];
                            masterRoles = allRoles;
                        }
                        if (master && !rb_mixCoverage(plan, masterRoles, !incoming.count)) return NULL;
                    }
                }
                if (gLogAll) rb_log(@"root request seq='%@' id=%@ obj=%p playback=%d busses=%lu master=%d fromClips=%d caller=%s", seqNameOf(obj), seqIDOf(obj), obj,
                                    bool0(opts, "isForPlayback"), (unsigned long)busses.count, master != nil, fromClips, di.dli_sname ? di.dli_sname : "?");
                if (busses.count || gWantMeters || gMeterForce || master || [plan[@"silent"] boolValue]) {
                    required = master || busses.count || [plan[@"silent"] boolValue];
                    if (tBuildDepth >= 6) {
                        rb_log(@"SAFETY: nested build depth %d", tBuildDepth);
                        if (required) return NULL;
                    } else if (master) {
                        NSSet *roles = rbRequestRoles(self, masterRoles, @{@"master":plan}, epoch);
                        if (!roles) { rb_log(@"Cannot identify Master request roles"); return NULL; }
                        __attribute__((objc_precise_lifetime)) NSMutableDictionary *request = [@{@"stack":master, @"roles":roles, @"handoff":@YES} mutableCopy];
                        tMasterRequest = (__bridge void *)request; tMasterSrc = (__bridge void *)self; tMasterOuter++;
                        void *r = NULL;
                        tBuildDepth++;
                        @try { r = rbCreateOuter(self, _cmd, ctx, opts, roles); }
                        @finally {
                            tBuildDepth--; tMasterOuter--; tMasterRequest = NULL; tMasterSrc = NULL;
                            if (!r || !request[@"applied"] || !gEnabled || gStreamEpoch != epoch) {
                                rbCancelRequests(@[roles]);
                                if (r) { (void)CFBridgingRelease(r); r = NULL; }
                            }
                        }
                        rb_log(@"master bus built: outer stream %p", r);
                        if (r && bool0(opts, "isForPlayback")) { id os = (__bridge id)r; @try { AudioUnit au = G_GetAU(ptr0(os, "graph"), ptr0(os, "pullNode")); if (au) rbm_attachMeterAU(au, rb_meterForPlayback(obj, opts, kMasterUID), os, epoch); else rb_log(@"master meter: no AU"); } @catch (id e) {} }
                        return r;
                    } else {
                        tBuildDepth++;
                        void *r = NULL;
                        @try { r = buildMix(self, _cmd, ctx, opts, obj, plan, epoch, &required); }
                        @finally { tBuildDepth--; }
                        if (r || required) return r;
                    }
                }
            }
        } @catch (id e) {
            rb_log(@"exception in newStream %@", e);
            if (required) return NULL;
        }
    }
    tInner += inner;
    @try { return gOrigNew(self, _cmd, ctx, opts); }
    @finally { tInner -= inner; }
}

// ---- mixer stream class: forwards the stream lifecycle to all children ----
static const char *kForwarded[] = {
    "prerollBegin:prerollDuration:maxDuration:rate:sync:", "prerollEnd", "preRenderBegin:sync:", "preRenderEnd",
    "setRate:", "advanceScopingWindow:sync:", "findAssociatedMixBussScopingWindows:",
    "calculateScopingWindowTimeRange:prerollRange:", "setMaximumBufferSize:", NULL };

static void mix_forwardInvocation(id self, SEL _cmd, NSInvocation *inv) {
    NSArray *children = objc_getAssociatedObject(self, kChildrenKey);
    for (id c in children) if ([c respondsToSelector:inv.selector]) [inv invokeWithTarget:c];
    if (inv.selector == SEL_("setMaximumBufferSize:")) {            // also our own graph
        Method m = class_getInstanceMethod(objc_getClass("FFStreamAudio"), inv.selector);
        unsigned v = 0; [inv getArgument:&v atIndex:2];
        ((void(*)(id,SEL,unsigned))method_getImplementation(m))(self, inv.selector, v);
    }
}
static BOOL mix_conformsToProtocol(id self, SEL _cmd, Protocol *p) {
    if (p == objc_getProtocol("FFStreamAudioScopingWindowProtocol")) return YES;
    struct objc_super sup = { self, class_getSuperclass(gMixClass) };
    return ((BOOL(*)(struct objc_super *, SEL, Protocol *))objc_msgSendSuper)(&sup, _cmd, p);
}
static BOOL makeMixClass(void) {
    Class base = objc_getClass("FFStreamAudio"), model = objc_getClass("FFAnchoredSequenceAudioStream");
    if (!base || !model) return NO;
    NSString *name = rb_uniq(@"RBRoleBusMixStream");
    gMixClass = objc_allocateClassPair(base, name.UTF8String, 0);
    if (!gMixClass) return NO;
    for (int i = 0; kForwarded[i]; i++) {
        Method m = class_getInstanceMethod(model, SEL_(kForwarded[i]));
        if (!m) { rb_log(@"model lacks %s", kForwarded[i]); continue; }
        class_addMethod(gMixClass, SEL_(kForwarded[i]), _objc_msgForward, method_getTypeEncoding(m));
    }
    class_addMethod(gMixClass, @selector(forwardInvocation:), (IMP)mix_forwardInvocation, "v@:@");
    class_addMethod(gMixClass, @selector(conformsToProtocol:), (IMP)mix_conformsToProtocol, "B@:@");
    Protocol *p = objc_getProtocol("FFStreamAudioScopingWindowProtocol");
    if (p) class_addProtocol(gMixClass, p);
    objc_registerClassPair(gMixClass);
    return YES;
}

// ---- waveform: when Final Cut renders a bus clip's audio to draw its waveform, give it the role's bus output ----
// FFPeaks::peaksForSkimmableWithRange asks the clip's audio source for a render stream (newStreamForRenderWithOptions:).
// For a bus clip we answer with the PROJECT's stream limited to that role, with the bus stack applied.
static BOOL gWave;
static _Thread_local int tWave;
static NSSet *rb_peakRoles(id root, NSString *bus, BOOL sub) {
    NSMutableSet *roles = [NSMutableSet set];
    NSDictionary *used = nil;
    for (id role in [msg0(root, "roles") copy]) {
        if (!isAudioRole(role) || (![bus isEqual:kMasterUID] && !rbRoleInBus(role, bus, sub))) continue;
        if (rbIsMixSubrole(role) || [mainNameOfRole(role) isEqual:kMasterMixName]) {
            if (!used) used = rb_usage(root);
            // Omit only confirmed silent-only assignments. A user may
            // also put real audio under a dedicated role's spelling.
            NSString *uid = uidOfRole(role);
            if (used && uid && !used[uid]) continue;
        }
        [roles addObject:role];
    }
    return [roles copy];
}
static void *(*gOrigRender)(id, SEL, id);
static void *rb_render(id self, SEL _cmd, id opts) {
    if (gWave && gEnabled && !tWave && !tChild) {
        @try {
            Dl_info di;
            if (dladdr(__builtin_return_address(0), &di) && di.dli_sname && strstr(di.dli_sname, "FFPeaks")) {
                id clip = msg0(self, "anchoredObject");
                if (isBusClip(clip)) {
                    id top = clip; for (int i = 0; i < 8 && msg0(top, "parentItem"); i++) top = msg0(top, "parentItem");
                    id root = msg0(msg0(top, "sequence"), "primaryObject") ?: top;
                    BOOL isSub = isSubMixClip(clip); NSString *u = busKeyOfClip(clip);
                    NSSet *roles = rb_peakRoles(root, u, isSub);
                    id stack = msg0(clip, "localAudioEffects");
                    if (root != clip && roles.count) {
                        id popts = ((id(*)(id,SEL,long))objc_msgSend)(objc_getClass("FFAnchoredProviderOptions"), SEL_("optionsWithEffectCount:"), 0);
                        id prov = (__bridge_transfer id)((void *(*)(id,SEL,id))objc_msgSend)(root, SEL_("newSkimmableProviderWithOptions:"), popts);
                        id src = msg0(prov, "firstAudioSource");
                        if (src) {
                            NSDictionary *cfg = stackActive(stack) ? @{ @"roles": roles, @"stack": stack } : @{ @"roles": roles };
                            tCfg = (__bridge void *)cfg; tCfgSrc = (__bridge void *)src; tChild++; tWave++;
                            void *r = NULL;
                            @try { r = ((void *(*)(id,SEL,id))objc_msgSend)(src, _cmd, opts); } @catch (id e) { rb_log(@"wave stream exception %@", e); }
                            BOOL applied = (tCfg == NULL);
                            tWave--; tChild--; tCfg = NULL; tCfgSrc = NULL;
                            rb_log(@"wave: %@ -> role stream %p (src %@, %lu roles, stack=%d, options applied=%d)", msg0(clip, "displayName"), r, [src class],
                                   (unsigned long)roles.count, cfg[@"stack"] != nil, applied);
                            if (r) return r;
                        } else rb_log(@"wave: no root audio source (provider %@)", [prov class]);
                    }
                }
            }
        } @catch (id e) { rb_log(@"wave exception %@", e); }
    }
    return gOrigRender(self, _cmd, opts);
}
// 2026-12-06: with View > Show Reference Waveforms on (defaults DrawGhostWaveform), Final Cut normalises every waveform image by the
// peak of the WHOLE clip (FFAudioWaveformGetReferenceScaleValue -> peaksDataForSkimmable:synchronously:hiRes:isFullyValid:). For a mix
// clip that is a full-length render of the role mix through all its effects (Dialogue mix in a long test project: 90 s of CPU) after every change of
// its hash. Only the faint reference ghost uses that scale, so mix clips answer it with a fixed peak of 1.0 (ghost at true level).
// defaults RBWaveFullRefScale = YES restores Final Cut's full render.
static id (*gOrigPkWhole)(id, SEL, id, BOOL, BOOL, BOOL *);
static long gRefScaleSkips;
static BOOL rb_callerIsRefScale(void) {
    void *bt[6]; int n = backtrace(bt, 6);
    for (int i = 2; i < n; i++) { Dl_info di; if (dladdr(bt[i], &di) && di.dli_sname && strstr(di.dli_sname, "GetReferenceScaleValue")) return YES; }
    return NO;
}
static id rb_pkWhole(id self, SEL c, id sk, BOOL sync, BOOL hi, BOOL *valid) {
    if (gWave && gEnabled) {
        @try {
            static int full = -1; if (full < 0) full = [[NSUserDefaults standardUserDefaults] boolForKey:@"RBWaveFullRefScale"];
            if (!full && isBusClip(sk) && rb_callerIsRefScale()) {
                float one = 1.0f; if (valid) *valid = YES;
                if (gRefScaleSkips++ < 3) rb_log(@"wave: reference scale of %@ answered without a full render", msg0(sk, "displayName"));
                return [NSData dataWithBytes:&one length:sizeof one];
            }
        } @catch (id e) {}
    }
    return gOrigPkWhole(self, c, sk, sync, hi, valid);
}
static void c_setWave(id s, SEL c, BOOL v) { gWave = v; rb_log(@"wave=%d", v); }
static void invalidateBusClipsNow(void);
static void c_refreshWave(id s, SEL c) { dispatch_async(dispatch_get_main_queue(), ^{ invalidateBusClipsNow(); }); }

// Final Cut caches waveform peaks under the clip's audio hash. A bus clip's own hash never changes when the role's
// clips or the bus effects change, so its hash is replaced by: project audio hash + bus stack state.
typedef struct { unsigned char b[16]; } RBMD5;
static RBMD5 (*gOrigMD5)(id, SEL, int);
static _Thread_local int tMD5;
static void mixMD5(RBMD5 *acc, RBMD5 v, unsigned rot) { for (int i = 0; i < 16; i++) acc->b[(i + rot) & 15] ^= (unsigned char)(v.b[i] * 31 + rot); }
static const void *kMD5CacheKey = &kMD5CacheKey;
static RBMD5 rb_audioMD5(id self, SEL _cmd, int opts) {
    RBMD5 own = gOrigMD5(self, _cmd, opts);
    if (!gWave || !gEnabled || tMD5 || !isBusClip(self)) return own;
    // v458: the hash walks every item of the project and is asked per waveform tile request: memoised per mix clip + opts for one generation / 0.3 s
    long ck = (gRBGen << 24) + (long)(CACurrentMediaTime() / 10.0);      // 2026-12-06: was 0.3 s; gRBGen now moves at once on every project edit (rangeNote), so the memo can live until the next edit (10 s safety)
    if (!gPerfOff) { @synchronized (self) { NSMutableDictionary *d = objc_getAssociatedObject(self, kMD5CacheKey); NSData *hit = d[@(opts)]; if (d && [d[@"k"] longValue] == ck && hit.length == sizeof(RBMD5)) { RBMD5 r; memcpy(&r, hit.bytes, sizeof r); return r; } } }
    tMD5++;
    @try {
        // 2026-11-23: do not start from FCP's own hash of the mix clip: it folds in the clip's effect stack with FCP's effect hash, which changes on every
        // Hide/Show (restored copies get new internal ids), so the peaks cache never hit for mixes with effects. Seed: bus key + clip range + options (+ the old
        // hash only with defaults RBWaveOldFxHash).
        if (![[NSUserDefaults standardUserDefaults] boolForKey:@"RBWaveOldFxHash"]) {
            NSString *bk = busKeyOfClip(self) ?: str(msg0(self, "displayName")) ?: @"?"; CMTimeRange cr = kCMTimeRangeZero;
            if ([self respondsToSelector:SEL_("clippedRange")]) cr = ((CMTimeRange(*)(id,SEL))objc_msgSend)(self, SEL_("clippedRange"));
            NSMutableData *sd = [[bk dataUsingEncoding:NSUTF8StringEncoding] mutableCopy]; int64_t v[5] = { cr.start.value, cr.start.timescale, cr.duration.value, cr.duration.timescale, opts }; [sd appendBytes:v length:sizeof v];
            uint64_t h1 = 1469598103934665603ULL, h2 = 0x9E3779B97F4A7C15ULL; const unsigned char *bp = sd.bytes;
            for (NSUInteger i = 0; i < sd.length; i++) { h1 = (h1 ^ bp[i]) * 1099511628211ULL; h2 = (h2 + bp[i]) * 0xff51afd7ed558ccdULL; h2 ^= h2 >> 29; }
            memcpy(own.b, &h1, 8); memcpy(own.b + 8, &h2, 8);
        }
        id top = self; for (int i = 0; i < 8 && msg0(top, "parentItem"); i++) top = msg0(top, "parentItem");
        id root = msg0(msg0(top, "sequence"), "primaryObject") ?: top;
        SEL ms = SEL_("audioMD5:");
        // v12: only the clips of THIS bus's role (hash + position), not the whole project, so a change in one role
        // or on one bus re-renders one bus waveform.
        if (root != self) {
            BOOL isSub = isSubMixClip(self); NSString *u = busKeyOfClip(self);
            uint64_t s1 = 0, s2 = 0; long n = 0;                    // 2026-12-06: order-independent sum of per-item hashes (anchoredItems are NSSets: order changes every launch, so the old sequential hash never matched FCP's disk cache after a relaunch)
            NSMutableArray *items = [NSMutableArray array];
            id spine = msg0(root, "containedItems");
            if ([spine isKindOfClass:[NSArray class]]) [items addObjectsFromArray:[spine copy]];
            NSArray *parents = [@[root] arrayByAddingObjectsFromArray:items];
            for (id p in parents) { id an = msg0(p, "anchoredItems"); for (id a in [an copy]) [items addObject:a]; }
            SEL rs = SEL_("clippedRangeInGlobalSpace");
            for (id it in items) {
                if (isBusClip(it) || ![it respondsToSelector:ms]) continue;
                BOOL match = NO;
                if ([u isEqual:kMasterUID]) match = YES;
                else for (id r in [msg0(it, "roles") copy]) if (rbRoleInBus(r, u, isSub)) { match = YES; break; }
                if (!match) continue;
                struct { RBMD5 a, b; int64_t v[4]; } rec; memset(&rec, 0, sizeof rec);
                rec.a = ((RBMD5(*)(id,SEL,int))objc_msgSend)(it, ms, opts);
                rec.b = ((RBMD5(*)(id,SEL,int))objc_msgSend)(it, ms, 0);
                if ([it respondsToSelector:rs]) {
                    CMTimeRange tr = ((CMTimeRange(*)(id,SEL))objc_msgSend)(it, rs);
                    rec.v[0] = tr.start.value; rec.v[1] = tr.start.timescale; rec.v[2] = tr.duration.value; rec.v[3] = tr.duration.timescale;
                }
                const unsigned char *bp = (const unsigned char *)&rec;
                uint64_t h1 = 1469598103934665603ULL, h2 = 0x9E3779B97F4A7C15ULL;
                for (size_t i = 0; i < sizeof rec; i++) { h1 = (h1 ^ bp[i]) * 1099511628211ULL; h2 = (h2 + bp[i]) * 0xff51afd7ed558ccdULL; h2 ^= h2 >> 29; }
                s1 += h1; s2 += h2 ^ (h1 >> 17);
                n++;
            }
            s1 ^= (uint64_t)n * 0x9E3779B97F4A7C15ULL;
            RBMD5 rh; memcpy(rh.b, &s1, 8); memcpy(rh.b + 8, &s2, 8);
            mixMD5(&own, rh, 1);
            if (gLogAll) rb_log(@"md5: %@ role items=%ld of %lu", msg0(self, "displayName"), n, (unsigned long)items.count);
        }
        id stack = msg0(self, "localAudioEffects");
        static int sOldFx = -1; if (sOldFx < 0) sOldFx = [[NSUserDefaults standardUserDefaults] boolForKey:@"RBWaveOldFxHash"];
        if (sOldFx && [stack respondsToSelector:ms]) {
            mixMD5(&own, ((RBMD5(*)(id,SEL,int))objc_msgSend)(stack, ms, opts), 3);
            mixMD5(&own, ((RBMD5(*)(id,SEL,int))objc_msgSend)(stack, ms, 0), 4);
        }
        unsigned bit = 5;
        for (id fx in [msg0(stack, "effects") copy]) {            // enabled state of each effect
            RBMD5 e = {{0}}; e.b[0] = ([fx respondsToSelector:SEL_("enabled")] ? bool0(fx, "enabled") : bool0(fx, "isEnabled")) ? 0xA5 : 0x5A; e.b[1] = (unsigned char)bit;   // 2026-12-06: audio unit effects answer "enabled", not "isEnabled"
            // 2026-11-23: FCP's own effect audioMD5 changes on every Hide/Show (the restored copy gets new internal ids), so the peaks cache never hit and every
            // subrole view re-rendered all effect mixes (a long test project: 23 s). Stable instead: effect ID + the parameter folder's channelState (measured in HC Test: same bytes
            // across Hide/Show, different after a parameter change, back to the same bytes when the value is restored). FCP's hash only as a fallback.
            id cs = nil; @try { cs = msg0(msg0(fx, "channelFolder"), "channelState"); } @catch (id x) {}
            if (!sOldFx && [cs isKindOfClass:[NSData class]]) {
                NSData *idd = [str(msg0(fx, "effectID")) ?: @"" dataUsingEncoding:NSUTF8StringEncoding];
                uint64_t h1 = 1469598103934665603ULL, h2 = 0x9E3779B97F4A7C15ULL;
                for (NSData *dd in @[idd, cs]) { const unsigned char *bp = dd.bytes; for (NSUInteger i = 0; i < dd.length; i++) { h1 = (h1 ^ bp[i]) * 1099511628211ULL; h2 = (h2 + bp[i]) * 0xff51afd7ed558ccdULL; h2 ^= h2 >> 29; } }
                RBMD5 fh; memcpy(fh.b, &h1, 8); memcpy(fh.b + 8, &h2, 8); mixMD5(&own, fh, bit);
            } else if ([fx respondsToSelector:ms]) mixMD5(&own, ((RBMD5(*)(id,SEL,int))objc_msgSend)(fx, ms, 0), bit);
            mixMD5(&own, e, bit++);
        }
        own.b[15] ^= 0x42;                                         // never equal to the silent clip's own hash
    } @catch (id e) { rb_log(@"md5 exception %@", e); }
    tMD5--;
    if (!gPerfOff) { @synchronized (self) { NSMutableDictionary *d = objc_getAssociatedObject(self, kMD5CacheKey); if (!d || [d[@"k"] longValue] != ck) { d = [NSMutableDictionary dictionary]; d[@"k"] = @(ck); objc_setAssociatedObject(self, kMD5CacheKey, d, OBJC_ASSOCIATION_RETAIN); } d[@(opts)] = [NSData dataWithBytes:&own length:sizeof own]; } }
    return own;
}

// ---- keep Final Cut from treating the silent bus media as orphaned ----
// Deleting a bus clip removes the last reference to the silent file; Final Cut then shows "Media Moving to Trash"
// and drops the asset, which leaves saved bus clips offline. We answer "still referenced" for that media.
static NSMutableSet *gSilenceIDs;
static NSString *silenceFile(void);
static os_unfair_lock gSilenceLock = OS_UNFAIR_LOCK_INIT;
static NSArray *gSilenceProof;
static BOOL rb_decodeSilence(NSString *path);
// Final Cut stores imported media in the library, often behind a link to an
// external media folder. A copy qualifies by content: the same bytes as our
// verified file, or (a library from another Mac) the template's format and
// length with every sample zero. Decoding takes seconds, so ask only once
// per file version.
static BOOL rb_silentCopy(NSString *path) {
    struct stat s;
    if (!path.length || stat(path.fileSystemRepresentation, &s) || !S_ISREG(s.st_mode) ||
        s.st_size <= 0 || s.st_size > 32 * 1024 * 1024) return NO;
    NSArray *version = @[@(s.st_dev), @(s.st_ino), @(s.st_size), @(s.st_mtimespec.tv_sec),
        @(s.st_mtimespec.tv_nsec), @(s.st_ctimespec.tv_sec), @(s.st_ctimespec.tv_nsec)];
    static NSMutableDictionary *seen;
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    os_unfair_lock_lock(&lock);
    if (!seen) seen = [NSMutableDictionary dictionary];
    NSNumber *known = seen[version];
    os_unfair_lock_unlock(&lock);
    if (known) return known.boolValue;
    os_unfair_lock_lock(&gSilenceLock);
    NSArray *proof = gSilenceProof;
    os_unfair_lock_unlock(&gSilenceLock);
    NSData *bytes = proof ? [NSData dataWithContentsOfFile:path] : nil;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    BOOL silent = (bytes.length && CC_SHA256(bytes.bytes, (CC_LONG)bytes.length, digest) &&
        [[NSData dataWithBytes:digest length:sizeof digest] isEqual:proof.lastObject]) || rb_decodeSilence(path);
    os_unfair_lock_lock(&lock);
    seen[version] = @(silent);
    os_unfair_lock_unlock(&lock);
    return silent;
}
static BOOL rb_silentURL(NSURL *url) {
    return [url isKindOfClass:[NSURL class]] && url.isFileURL &&
        (!url.host.length || [url.host isEqual:@"localhost"]) &&
        ([url.path isEqual:silenceFile()] || rb_silentCopy(url.path));
}
// The old silence.ids included all references in any matching collection.
// Never import that list. Only a single resolved reference to our own file
// can qualify, even if the library has already seen this media identifier.
static NSString *rb_silentSource(id item) {
    id refs = [msg0(item, "assetRefs") copy], assets = [msg0(item, "assets") copy];
    if ([refs count] != 1 || [assets count] != 1) return nil;
    id ref = [[refs objectEnumerator] nextObject], asset = [[assets objectEnumerator] nextObject];
    if (!ref || !asset || bool0(asset, "hasVideo")) return nil;
    NSString *mid = str(msg0(ref, "mediaIdentifier"));
    if (!mid.length) return nil;
    NSString *aid = str(msg0(asset, "mediaIdentifier"));
    if (aid && ![aid isEqual:mid]) return nil;
    id linked = msg0(ref, "asset");
    if (linked && linked != asset) return nil;
    BOOL resolved = NO, refResolved = NO;
    for (id object in @[asset, ref]) {
        for (NSString *selector in @[@"originalMediaURL", @"fileURL", @"URL"]) {
            id url = msg0(object, selector.UTF8String);
            if (!url) continue;
            if (!rb_silentURL(url)) return nil;
            if (object == asset) resolved = YES;
            if (object == ref) refResolved = YES;
        }
    }
    // A distinct unresolved reference must at least be tied to this
    // specific asset. Two unrelated one-element lists are not proof.
    return resolved && (aid || linked == asset || refResolved) ? mid : nil;
}
static char rbSourceID;
static BOOL rb_sourceConflict(id clip) {
    if (objc_getAssociatedObject(clip, &rbSourceID)) return YES;
    if (!rbIsNameMatch(str(msg0(clip, "displayName")))) return NO;
    for (NSString *field in @[@"assets", @"assetRefs"]) {
        for (id obj in [msg0(clip, field.UTF8String) copy])
            for (NSString *key in @[@"originalMediaURL", @"fileURL", @"URL"])
                if (rb_silentURL(msg0(obj, key.UTF8String))) return YES;
    }
    return NO;
}
static BOOL rb_emptyIfPresent(id item, const char *name) {
    if (![item respondsToSelector:SEL_(name)]) return YES;
    id list = rb_children(item, name);
    return list && ![list count];
}
// Final Cut can also enumerate an annotation as a lane-zero anchor.
// Ignore it for routing only when the marker list identifies that exact
// object. A zero lane by itself never identifies an annotation.
static BOOL rb_routingMarker(id parent, id child) {
    // Final Cut has no separate marker list. Its markers and keyword ranges
    // are FFAnchoredMarker objects among the anchored items.
    if ([child isKindOfClass:objc_getClass("FFAnchoredMarker")])
        return ((long(*)(id,SEL))objc_msgSend)(child, SEL_("actualAnchoredLane")) == 0;
    for (id marker in [msg0(parent, "markers") copy]) {
        if (marker != child) continue;
        return [marker respondsToSelector:SEL_("actualAnchoredLane")] &&
            ((long(*)(id,SEL))objc_msgSend)(marker, SEL_("actualAnchoredLane")) == 0 &&
            rb_emptyIfPresent(marker, "assetRefs") && rb_emptyIfPresent(marker, "assets") &&
            rb_emptyIfPresent(marker, "anchoredItems") && rb_emptyIfPresent(marker, "containedItems");
    }
    return NO;
}
static BOOL rb_componentAnchorsSafe(id component, BOOL removing) {
    id anchors = rb_children(component, "anchoredItems");
    if (!anchors) return NO;
    for (id child in anchors) if (removing || !rb_routingMarker(component, child)) return NO;
    return YES;
}
// A marker does not change a bus's audio identity. It does forbid
// deletion, as does a missing collection on either object.
static BOOL rb_busTemplate(id item, BOOL removing) {
    @try {
        NSString *cn = NSStringFromClass([item class]);
        if (![cn isEqual:@"FFAnchoredCollection"] && ![cn isEqual:@"FFAnchoredClip"]) return NO;
        NSString *mid = rb_silentSource(item);
        if (!mid) return NO;
        // The only possible child of our single-file template is its own
        // lane-zero audio component. Preserve markers and connected edits,
        // including silent ones and anything we cannot inspect.
        id anchors = rb_children(item, "anchoredItems"), children = rb_children(item, "containedItems");
        if (!anchors || !children || (removing && !rb_emptyIfPresent(item, "markers"))) return NO;
        NSUInteger components = 0;
        for (id list in @[anchors, children]) for (id child in list) {
            if (!removing && list == anchors && rb_routingMarker(item, child)) continue;
            if (++components > 1 || ![NSStringFromClass([child class]) isEqual:@"FFAnchoredMediaComponent"] ||
                ![child respondsToSelector:SEL_("actualAnchoredLane")] ||
                ((long(*)(id,SEL))objc_msgSend)(child, SEL_("actualAnchoredLane")) != 0 ||
                ![rb_silentSource(child) isEqual:mid] || !rb_componentAnchorsSafe(child, removing) ||
                !rb_emptyIfPresent(child, "containedItems") ||
                (removing && !rb_emptyIfPresent(child, "markers"))) return NO;
        }
        @synchronized (item) {
            NSString *original = objc_getAssociatedObject(item, &rbSourceID);
            if (original && ![original isEqual:mid]) return NO;
            if (!original) objc_setAssociatedObject(item, &rbSourceID, mid, OBJC_ASSOCIATION_COPY);
        }
        return YES;
    } @catch (id e) { return NO; }
}
static BOOL rbMediaIsSilence(id item) {
    return rb_busTemplate(item, YES) && rb_verifiedSilence(NO);
}
static void noteMedia(id clip) {
    // Reference protection only, never a classification or deletion permit.
    if (!rbMediaIsSilence(clip)) return;
    NSString *mid = objc_getAssociatedObject(clip, &rbSourceID);
    if (mid) @synchronized (gSilenceIDs) { [gSilenceIDs addObject:mid]; }
}
static BOOL isOffline(id clip) {
    @try { return [msg0(clip, "assetRefs") count] > 0 && [msg0(clip, "assets") count] == 0; } @catch (id e) { return NO; }
}
static BOOL (*gOrigRefsExist)(id, SEL, id, id);
static BOOL rb_refsExist(id self, SEL _cmd, id mediaID, id item) {
    BOOL ours = NO;
    if (mediaID) @synchronized (gSilenceIDs) { ours = [gSilenceIDs containsObject:mediaID]; }
    if (ours) { rb_log(@"kept silent media %@ referenced", mediaID); return YES; }
    return gOrigRefsExist(self, _cmd, mediaID, item);
}

// ---- show / hide ----
static id activeTimeline(void) {
    id (*getTL)(void) = dlsym(RTLD_DEFAULT, "SpliceKit_getActiveTimelineModule");
    return getTL ? getTL() : nil;
}
static id activeSequence(void) { return msg0(activeTimeline(), "sequence"); }

// ---- waveform refresh: when any clip's range is invalidated, tell Final Cut the bus clips changed too ----
static BOOL gInvalidating, gInvalPending; static long gInvalSeen, gInvalDone;
static void invalidateBusClipsNow(void) {
    gRBGen++;      // v458: the waveform hash cache below must not answer a stale hash after an explicit invalidation
    gInvalPending = NO;
    if (!gWave || !gEnabled) return;
    @try {
        id root = msg0(activeSequence(), "primaryObject");
        NSArray *clips = root ? findBusClips(root) : nil;
        if (!clips.count) return;
        CMTimeRange *inf = dlsym(RTLD_DEFAULT, "kPC_CMTimeRangeInfinite");
        CMTimeRange r = inf ? *inf : CMTimeRangeMake(kCMTimeZero, kCMTimePositiveInfinity);
        gInvalidating = YES;
        for (NSDictionary *c in clips)
            ((void(*)(id,SEL,CMTimeRange,id,id))objc_msgSend)(c[@"clip"], SEL_("invalidateSourceRange:forType:withUserInfo:"), r, @"audio", nil);
        gInvalidating = NO; gInvalDone++;
    } @catch (id e) { gInvalidating = NO; rb_log(@"invalidate exception %@", e); }
}
static void rangeNote(id self, SEL _cmd, id n) {
    if (!gEnabled || gInvalidating) return;
    gRBGen++;
    if (!gWave) return;
    gInvalSeen++;      // 2026-12-06: drop per-generation caches (mix hash memo) immediately, not only after the 0.4 s debounce
    id obj = [n respondsToSelector:@selector(object)] ? [n object] : nil;
    if (isBusClip(obj) || gInvalPending) return;
    gInvalPending = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ invalidateBusClipsNow(); });
}
// 2026-12-06: only the PROJECT's undo manager counts as an edit. Final Cut opens and undoes a group on a temporary undo manager during
// every timeline reload; reacting to that re-invalidated all mix clips and bumped gRBGen (dropping every per-generation cache) on each reload.
static BOOL rbIsProjectUndo(NSNotification *n) {
    NSUndoManager *u = n.object;
    if (![u isKindOfClass:[NSUndoManager class]] || ![NSThread isMainThread]) return YES;
    @try { id pu = msg0(msg0(activeSequence(), "undoHandler"), "undoManager"); return !pu || u == pu; } @catch (id e) { return YES; }
}
static void installWaveObserver(void) {
    NSString * __unsafe_unretained *name = (NSString * __unsafe_unretained *)dlsym(RTLD_DEFAULT, "FFRangeInvalidationNotification");
    if (!name || !*name) { rb_log(@"range invalidation notification name not found"); return; }
    static id target;
    NSString *cn = rb_uniq(@"RBWaveObserver");
    Class tc = objc_allocateClassPair([NSObject class], cn.UTF8String, 0);
    class_addMethod(tc, SEL_("rbRange:"), (IMP)rangeNote, "v@:@");
    objc_registerClassPair(tc);
    target = [tc new];
    Class fc = objc_getClass("FFNotificationCenter");
    SEL as = SEL_("addObserver:selector:name:object:");
    if (!fc || ![fc respondsToSelector:as]) { rb_log(@"FFNotificationCenter not usable"); return; }
    ((void(*)(id,SEL,id,SEL,id,id))objc_msgSend)(fc, as, target, SEL_("rbRange:"), *name, nil);
    // Most edits (volume, trims, moves) post no range invalidation, so also refresh after every undoable change.
    for (NSString *un in @[NSUndoManagerDidCloseUndoGroupNotification, NSUndoManagerDidUndoChangeNotification, NSUndoManagerDidRedoChangeNotification])
        [[NSNotificationCenter defaultCenter] addObserverForName:un object:nil queue:nil usingBlock:^(NSNotification *n) { if (rbIsProjectUndo(n)) rangeNote(nil, NULL, nil); }];
    rb_log(@"wave observer installed for %@", *name);
}
// 2026-12-17: the silent file is made here on first run (2 h stereo ALAC, 48 kHz; ~6 s of work, ~3 MB): written to a temp
// file and moved into place, on a background queue at launch; a Show that comes first waits for it.
// The URL, file name and identities archived by Final Cut survive a
// replacement. Authorize destructive use only for this verified regular
// file. A first upgrade has no receipt, so decode every sample before
// enrolling an existing template. Never write to an existing media file.
#ifndef RB_SILENCE_CHUNKS
#define RB_SILENCE_CHUNKS 720
static const UInt32 kRBSilenceChunk = 48000 * 10;
static const SInt64 kRBTemplateFrames = (SInt64)kRBSilenceChunk * RB_SILENCE_CHUNKS;
#else
static const UInt32 kRBSilenceChunk = 8192; // short, packet-aligned ALAC fixtures
// The model fixture simulates the production source independently of the tiny codec fixture.
static const SInt64 kRBTemplateFrames = 7200LL * 48000;
#endif
static dispatch_queue_t gSilQ;
static NSString *silenceFile(void) { return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/RoleBus/BusSilence.m4a"]; }
static NSString *rb_receiptPath(void) { return [silenceFile() stringByAppendingString:@".identity"]; }
static NSArray *rb_silenceIdentity(struct stat s) {
    if (!S_ISREG(s.st_mode) || s.st_nlink != 1 || s.st_size <= 0 || s.st_size > 32 * 1024 * 1024) return nil;
    return @[@(s.st_ino), @(s.st_birthtimespec.tv_sec), @(s.st_birthtimespec.tv_nsec), @(s.st_size),
        @(s.st_mtimespec.tv_sec), @(s.st_mtimespec.tv_nsec)];
}
static NSArray *rb_silenceProof(BOOL includeBytes) {
    NSString *path = silenceFile();
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return nil;
    @try {
        struct stat s, end, current;
        if (fstat(fd, &s)) return nil;
        NSArray *identity = rb_silenceIdentity(s);
        if (!identity || !includeBytes) return identity;
        NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)s.st_size];
        if (!data || pread(fd, data.mutableBytes, data.length, 0) != s.st_size) return nil;
        unsigned char digest[CC_SHA256_DIGEST_LENGTH];
        if (!CC_SHA256(data.bytes, (CC_LONG)data.length, digest) || fstat(fd, &end) ||
            lstat(path.fileSystemRepresentation, &current) || s.st_dev != current.st_dev ||
            ![identity isEqual:rb_silenceIdentity(end)] || ![identity isEqual:rb_silenceIdentity(current)] ||
            s.st_ctimespec.tv_sec != current.st_ctimespec.tv_sec ||
            s.st_ctimespec.tv_nsec != current.st_ctimespec.tv_nsec) return nil;
        return @[identity, [NSData dataWithBytes:digest length:sizeof digest]];
    } @finally { close(fd); }
}
static BOOL rb_verifiedSilence(BOOL bytes) {
    os_unfair_lock_lock(&gSilenceLock);
    NSArray *proof = gSilenceProof;
    os_unfair_lock_unlock(&gSilenceLock);
    return proof && [(bytes ? proof : proof.firstObject) isEqual:rb_silenceProof(bytes)];
}
static BOOL rb_decodeSilence(NSString *path) {
    ExtAudioFileRef f = NULL;
    if (ExtAudioFileOpenURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], &f)) return NO;
    void *samples = NULL;
    @try {
        AudioStreamBasicDescription src = {0};
        UInt32 size = sizeof src;
        if (ExtAudioFileGetProperty(f, kExtAudioFileProperty_FileDataFormat, &size, &src) ||
            src.mFormatID != kAudioFormatAppleLossless || src.mSampleRate != 48000 || src.mChannelsPerFrame != 2 ||
            src.mFramesPerPacket != 4096) return NO;
        SInt64 frames = 0;
        size = sizeof frames;
        if (ExtAudioFileGetProperty(f, kExtAudioFileProperty_FileLengthFrames, &size, &frames) ||
            frames != (SInt64)kRBSilenceChunk * RB_SILENCE_CHUNKS) return NO;
        AudioStreamBasicDescription pcm = { .mSampleRate=48000, .mFormatID=kAudioFormatLinearPCM,
            .mFormatFlags=kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            .mBytesPerPacket=8, .mFramesPerPacket=1, .mBytesPerFrame=8, .mChannelsPerFrame=2, .mBitsPerChannel=32 };
        if (ExtAudioFileSetProperty(f, kExtAudioFileProperty_ClientDataFormat, sizeof pcm, &pcm)) return NO;
        const UInt32 block = 32768;
        samples = malloc(block * 8);
        if (!samples) return NO;
        for (;;) {
            UInt32 count = block;
            AudioBufferList out = { .mNumberBuffers=1, .mBuffers={{2, block * 8, samples}} };
            if (ExtAudioFileRead(f, &count, &out) || count > block || count > frames ||
                out.mBuffers[0].mDataByteSize < count * 8) return NO;
            if (!count) return frames == 0;
            for (UInt32 i = 0; i < count * 2; i++) if (((int32_t *)samples)[i]) return NO;
            frames -= count;
        }
    } @finally { free(samples); ExtAudioFileDispose(f); }
}
static BOOL rb_enrollSilence(void) {
    NSArray *proof = rb_silenceProof(YES);
    if (!proof) return NO;
    NSString *receipt = rb_receiptPath();
    struct stat s;
    if (!lstat(receipt.fileSystemRepresentation, &s)) {
        if (!S_ISREG(s.st_mode) || s.st_nlink != 1 || s.st_size > 4096 ||
            ![proof isEqual:[NSArray arrayWithContentsOfFile:receipt]]) return NO;
    } else {
        if (errno != ENOENT || !rb_decodeSilence(silenceFile()) || ![proof isEqual:rb_silenceProof(YES)]) return NO;
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:proof format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
        if (![data writeToFile:receipt options:NSDataWritingWithoutOverwriting error:nil]) return NO;
    }
    os_unfair_lock_lock(&gSilenceLock);
    gSilenceProof = proof;
    os_unfair_lock_unlock(&gSilenceLock);
    return YES;
}
static void rb_makeSilence(void) {
    NSString *p = silenceFile(); NSFileManager *fm = [NSFileManager defaultManager];
    struct stat s;
    if (!lstat(p.fileSystemRepresentation, &s)) {
        if (!rb_enrollSilence()) rb_log(@"Silent media could not be verified. Kept the file and all mix clips.");
        return;
    }
    // A missing file with a surviving receipt is an offline source.
    if (errno != ENOENT || !lstat(rb_receiptPath().fileSystemRepresentation, &s) || errno != ENOENT) return;
    NSString *dir = p.stringByDeletingLastPathComponent;
    if (![fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil]) return;
    int dfd = open(dir.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC);
    if (dfd < 0) return;
    close(dfd);
    NSString *tmp = [dir stringByAppendingPathComponent:[NSUUID.UUID.UUIDString stringByAppendingPathExtension:@"m4a"]];
    double t0 = CFAbsoluteTimeGetCurrent();
    AudioStreamBasicDescription alac = {0}; alac.mSampleRate = 48000; alac.mFormatID = kAudioFormatAppleLossless; alac.mFormatFlags = kAppleLosslessFormatFlag_16BitSourceData; alac.mFramesPerPacket = 4096; alac.mChannelsPerFrame = 2;
    AudioStreamBasicDescription pcm = {0}; pcm.mSampleRate = 48000; pcm.mFormatID = kAudioFormatLinearPCM; pcm.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked; pcm.mBitsPerChannel = 16; pcm.mChannelsPerFrame = 2; pcm.mBytesPerFrame = 4; pcm.mFramesPerPacket = 1; pcm.mBytesPerPacket = 4;
    ExtAudioFileRef f = NULL;
    OSStatus e = ExtAudioFileCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:tmp], kAudioFileM4AType, &alac, NULL, 0, &f);
    if (!e) e = ExtAudioFileSetProperty(f, kExtAudioFileProperty_ClientDataFormat, sizeof pcm, &pcm);
    const UInt32 chunk = kRBSilenceChunk; void *buf = calloc(chunk, 4);
    if (!buf && !e) e = memFullErr;
    for (int i = 0; !e && i < RB_SILENCE_CHUNKS; i++) { AudioBufferList bl; bl.mNumberBuffers = 1; bl.mBuffers[0].mNumberChannels = 2; bl.mBuffers[0].mDataByteSize = chunk * 4; bl.mBuffers[0].mData = buf; e = ExtAudioFileWrite(f, chunk, &bl); }
    free(buf); if (f) { OSStatus finish = ExtAudioFileDispose(f); if (!e) e = finish; }
    if (e || ![fm moveItemAtPath:tmp toPath:p error:nil]) { [fm removeItemAtPath:tmp error:nil]; rb_log(@"silent file: could not make it (status %d)", (int)e); return; }
    if (!rb_enrollSilence()) { rb_log(@"Could not verify the new silent file."); return; }
    rb_log(@"silent file made in %.1f s: %@", CFAbsoluteTimeGetCurrent() - t0, p);
}
static NSString *silencePath(void) {
    if (!rb_verifiedSilence(NO) && gSilQ) dispatch_sync(gSilQ, ^{ rb_makeSilence(); });
    return rb_verifiedSilence(YES) ? silenceFile() : nil;
}
static const char *kAnchorSel = "actionAnchorItem:withAnchorInLocalTime:atTime:inContainer:inContainerAnchorLane:error:";

// A bus clip that never enters the browser: clip from the silent file, not added to any event.
static id newBusClip(id seq, id subRole, NSString *clipName) {
    NSString *path = silencePath();
    if (!path) { rb_log(@"silent file missing"); return nil; }
    id ep = msg0(seq, "mediaEventProject") ?: msg0(seq, "project");
    SEL mk = SEL_("newClipFromURL:manageFileType:");
    if (!ep || ![ep respondsToSelector:mk]) { rb_log(@"no event project for the sequence (%@)", [ep class]); return nil; }
    id clipSeq = ((id(*)(id,SEL,id,int))objc_msgSend)(ep, mk, [NSURL fileURLWithPath:path], 0);
    id clip = [msg0(clipSeq, "primaryObject") copy];
    if (!clip) { rb_log(@"could not make a clip from the silent file"); return nil; }
    if (!rbMediaIsSilence(clip)) { rb_log(@"Show stopped. Cannot verify the silent clip template."); return nil; }
    noteMedia(clip);
    ((void(*)(id,SEL,id))objc_msgSend)(clip, SEL_("setDisplayName:"), clipName);
    ((void(*)(id,SEL,id))objc_msgSend)(clip, SEL_("setAudioRoleIdentifier:"), msg0(subRole, "uuid"));
    return clip;
}
// Use global timeline ranges. Source components and lane-zero attachments
// (including markers) can report source time and do not extend a project.
static BOOL rb_extendEnd(id parent, BOOL spine, unsigned depth, CMTime *end) {
    if (depth > 64) return NO;
    for (NSString *key in @[@"containedItems", @"anchoredItems"]) {
        BOOL connected = [key isEqual:@"anchoredItems"];
        if (!connected && !spine) continue;
        if (![parent respondsToSelector:SEL_(key.UTF8String)]) {
            if (!depth) return NO;
            continue;
        }
        id children = rb_children(parent, key.UTF8String);
        if (!children) return NO;
        for (id child in children) {
            if (connected) {
                if (isBusClip(child)) continue;
                if (![child respondsToSelector:SEL_("actualAnchoredLane")]) return NO;
                if (!((long(*)(id,SEL))objc_msgSend)(child, SEL_("actualAnchoredLane"))) continue;
            }
            if (![child respondsToSelector:SEL_("clippedRangeInGlobalSpace")]) return NO;
            CMTimeRange range = ((CMTimeRange(*)(id,SEL))objc_msgSend)(child, SEL_("clippedRangeInGlobalSpace"));
            if (!CMTIMERANGE_IS_VALID(range) || !CMTIME_IS_NUMERIC(range.start) || !CMTIME_IS_NUMERIC(range.duration) ||
                range.start.epoch || range.duration.epoch || range.duration.value <= 0) return NO;
            CMTime last = CMTimeRangeGetEnd(range);
            if (!CMTIME_IS_NUMERIC(last)) return NO;
            if (CMTimeCompare(last, *end) > 0) *end = last;
            // What a clip or storyline contains is within its own range, and
            // can report its whole source. Only connected edits reach further.
            if (!rb_extendEnd(child, NO, depth + 1, end)) return NO;
        }
    }
    return YES;
}
static CMTime rb_projectEnd(id root) {
    @try {
        long generation = gRBGen;
        if (![root respondsToSelector:SEL_("clippedRangeInGlobalSpace")]) return kCMTimeInvalid;
        CMTimeRange rr = ((CMTimeRange(*)(id,SEL))objc_msgSend)(root, SEL_("clippedRangeInGlobalSpace"));
        CMTime end = rr.start;
        // The root duration may include our own stale, overlong templates.
        if (!CMTIME_IS_NUMERIC(end) || end.epoch || !rb_extendEnd(root, YES, 0, &end) ||
            generation != gRBGen || CMTimeCompare(end, rr.start) <= 0) return kCMTimeInvalid;
        return CMTimeSubtract(end, rr.start);
    } @catch (id e) { return kCMTimeInvalid; }
}
static BOOL rb_supportedDuration(CMTime duration) {
    return CMTIME_IS_NUMERIC(duration) && duration.epoch == 0 && duration.value > 0 &&
        CMTimeCompare(duration, CMTimeMake(kRBTemplateFrames, 48000)) <= 0;
}
static BOOL rb_clipFits(id clip, id root, CMTime duration) {
    @try {
        if (!clip || !rb_supportedDuration(duration)) return NO;
        CMTimeRange local = ((CMTimeRange(*)(id,SEL))objc_msgSend)(clip, SEL_("clippedRange"));
        if (!CMTIMERANGE_IS_VALID(local) || CMTimeCompare(local.start, kCMTimeZero) ||
            CMTimeCompare(local.duration, duration)) return NO;
        if (!root) return YES;
        CMTimeRange range = ((CMTimeRange(*)(id,SEL))objc_msgSend)(clip, SEL_("clippedRangeInGlobalSpace"));
        CMTimeRange sequence = ((CMTimeRange(*)(id,SEL))objc_msgSend)(root, SEL_("clippedRangeInGlobalSpace"));
        return CMTIME_IS_NUMERIC(sequence.start) && CMTIMERANGE_IS_VALID(range) &&
            !CMTimeCompare(range.start, sequence.start) && !CMTimeCompare(range.duration, duration);
    } @catch (id e) { return NO; }
}
static BOOL fitClipToSequence(id clip, id seq) {
    @try {
        CMTime duration = rb_projectEnd(msg0(seq, "primaryObject"));
        if (!clip || !rb_supportedDuration(duration)) return NO;
        if (!rb_clipFits(clip, nil, duration))
            ((void(*)(id,SEL,CMTimeRange))objc_msgSend)(clip, SEL_("setClippedRange:"), CMTimeRangeMake(kCMTimeZero, duration));
        return seq == activeSequence() && rb_clipFits(clip, nil, duration);
    } @catch (id e) { rb_log(@"fit exception %@", e); return NO; }
}

static BOOL rbm_syncStack(id dst, id src);     // RoleBusModel.m
static void rbm_markDirty(id stack);
static long gMixLaneMode = 11;      // v303 ("Roles Redux" layout): every mix is anchored at lane -1 so FCP puts it ABOVE its role's clips (parent above children)
// (older note:)     // 11 = anchor at lane -1: FCP pushes the role's own clips down, so each Role Mix sits on top of its role
static long rb_nextLane(long *lane, NSString *u) {      // lane mode 0 = below everything (v187 behaviour), 1 = above the spine (positive lanes)
    NSInteger mode = gMixLaneMode;
    static long up; if ([u isEqual:kMasterUID]) up = 0;
    if (mode == 1) return ++up;
    if (mode == 21) return [u isEqual:kMasterUID] ? 1 : -1;
    if (mode == 22) return [u isEqual:kMasterUID] ? 0 : -1;
    if (mode == 3) return -1;
    if (mode >= 10) return -(mode - 10);
    if (mode == 4) return -100 - ++up;
    return --*lane;
}
static id rb_masterRole(id seq);               // RoleBusRoleMix.m
static NSString *mixClipNameFor(NSString *u, id role) { return [u isEqual:kMasterUID] ? kMasterMixClipName : kRoleMixName; }
// 2026-12-06 speed: give a new mix clip its role BEFORE it is anchored (FCP's own low-level setter), so FCP places it once.
// actionAddRole:toItems: after anchoring ran a full lane-conflict pass per clip (16 subrole mixes = 16 passes, ~1/3 of Show).
// Falls back to actionAddRole when the role did not stick. Switch: rb_setPreRole: (default ON).
static BOOL gPreRoleOff;
static void rbPreRole(id clip, id role) { if (gPreRoleOff || !clip || !role) return;
    @try { Class c = NSClassFromString(@"FFAnchoredObjectOperations"); if ([c respondsToSelector:SEL_("setRole:forObject:")]) ((void(*)(id,SEL,id,id))objc_msgSend)(c, SEL_("setRole:forObject:"), role, clip); } @catch (id e) { rb_log(@"prerole exception %@", e); } }
static BOOL rbHasRole(id clip, id role) { if (gPreRoleOff || !clip || !role) return NO; @try { id rs = msg0(clip, "roles"); if (![rs respondsToSelector:@selector(containsObject:)]) return NO; if ([rs containsObject:role]) return YES;
    id u = [role respondsToSelector:SEL_("uuid")] ? msg0(role, "uuid") : nil; if (u) for (id r in rs) if ([r respondsToSelector:SEL_("uuid")] && [msg0(r, "uuid") isEqual:u]) return YES; } @catch (id e) {} return NO; }
static int gPreRoleHits, gPreRoleMiss;
static NSString *doShowCore(void); static NSString *rbsm_addInShow(id root); static NSUInteger rbl_repair(id root); static void rbfm_onShow(id root); static BOOL gShowFocusIn, gShowFocusDone, gShowFocusSync = NO;
static NSString *doShow(void) { if (rbIsNative(seqKeyOf(msg0(activeSequence(), "primaryObject")))) { rb_log(@"show refused: Native Mix project"); return @"This is a Native Mix project: its mix lives in its compound clips, so it gets no role mixes."; } BOOL was = gOwnEdit; gOwnEdit = YES; @try { return doShowCore(); } @finally { gOwnEdit = was; } }
static NSString *rbrg_heal(void);
static BOOL rb_removeClips(id seq, id root, NSArray *items);
static BOOL rb_restorePending(id root);
// Host versions expose a void begin or an explicit success flag. Never
// mutate after a refused begin, or if the matching end is unavailable.
static BOOL rb_beginAction(id seq, NSString *name) {
    SEL begin = SEL_("actionBegin:");
    if (![seq respondsToSelector:begin] || ![seq respondsToSelector:SEL_("actionEnd:save:error:")]) return NO;
    NSMethodSignature *sig = [seq methodSignatureForSelector:begin];
    if (!sig || sig.numberOfArguments != 3) return NO;
    const char *type = sig.methodReturnType;
    if (!strcmp(type, @encode(void))) {
        ((void(*)(id,SEL,id))objc_msgSend)(seq, begin, name);
        return YES;
    }
    if (!strcmp(type, @encode(BOOL))) return ((BOOL(*)(id,SEL,id))objc_msgSend)(seq, begin, name);
    if (!strcmp(type, @encode(char))) return ((char(*)(id,SEL,id))objc_msgSend)(seq, begin, name) != 0;
    return NO;
}
static __weak id gAnchorRollback;
// Track the exact new objects and their expected state through actionEnd.
// An old, still-live role may contain legitimate edits made while switched off.
static char rbNewAnchors, rbRefusedAnchors, rbShowBaseline;
static NSDictionary *rb_showBaseline(NSString *key, NSDictionary *file) {
    return @{@"key":key, @"owner":rb_storeOwner(key) ?: @[], @"image":rb_mixImage(file)};
}
static BOOL rb_sameShow(id root, NSDictionary *baseline, NSDictionary *file) {
    NSString *key = baseline[@"key"];
    return root == msg0(activeSequence(), "primaryObject") && [key isEqual:seqKeyOf(root)] &&
        [baseline[@"owner"] isEqual:rb_storeOwner(key)] && [baseline[@"image"] isEqual:rb_mixImage(file)];
}
static BOOL rb_trackAnchor(id root, id clip, id role, NSString *uid, NSDictionary *entry) {
    NSDictionary *state = rbm_stackState(msg0(clip, "localAudioEffects"));
    NSMutableDictionary *attempt = objc_getAssociatedObject(root, &rbNewAnchors);
    if (!state || !uidOfRole(role) || !attempt || attempt[uid] || !rbMediaIsSilence(clip) ||
        (entry && ![state isEqual:rbm_stackState(entry[@"stack"])])) return NO;
    CMTime duration = rb_projectEnd(root);
    if (!rb_clipFits(clip, nil, duration)) return NO;
    // Automatic On has already journalled its missing owners. Manual
    // Show and Show Subroles must leave the same evidence across reopen.
    NSDictionary *baseline = objc_getAssociatedObject(root, &rbShowBaseline);
    NSString *key = baseline[@"key"];
    NSMutableDictionary *file = rb_storeForUpdate(key, nil);
    if (!file || !rb_sameShow(root, baseline, file) || !rb_cacheMatches(key, file)) return NO;
    NSDictionary *stored = file[@"busses"][uid];
    if (entry) {
        if (!stored || entryOn(stored) != entryOn(entry) ||
            ![state isEqual:rbm_stackState(unarchive(stored[@"stackData"]))]) return NO;
        NSArray *pending = file[kVerifyAnchors] ?: @[];
        if (![pending containsObject:uid]) {
            file[kVerifyAnchors] = [pending arrayByAddingObject:uid];
            if (!rb_saveUpdate(key, file)) return NO;
        }
    } else if (stored) return NO;
    attempt[uid] = @{@"clip": clip, @"role": uidOfRole(role), @"on": @(entryOn(entry)), @"state": state,
                     @"journalled":@(stored != nil),
                     @"duration":CFBridgingRelease(CMTimeCopyAsDictionary(duration, kCFAllocatorDefault))};
    objc_setAssociatedObject(clip, &rbPendingBusUID, uid, OBJC_ASSOCIATION_COPY);
    return YES;
}
// A main role created a moment ago has no subrole to ask for. FCP then puts
// its own default subrole of that main role on the clip.
static BOOL rb_roleTaken(id clip, NSString *wanted) {
    id role = rbFirstRole(clip);
    return wanted.length && ([uidOfRole(role) isEqual:wanted] || [mainUUIDOfRole(role) isEqual:wanted]);
}
static BOOL rb_finishAnchor(id seq, id root, id clip, id role, NSString *uid, NSDictionary *entry) {
    BOOL ok = rbHasRole(clip, role);
    @try {
        if (ok) gPreRoleHits++;
        else {
            if (!gPreRoleOff) gPreRoleMiss++;
            NSError *err = nil;
            ok = ((BOOL(*)(id,SEL,id,id,NSError **))objc_msgSend)(seq, SEL_("actionAddRole:toItems:error:"), role, @[clip], &err);
        }
        NSNumber *on = rb_playback(clip);
        if (ok && on && on.boolValue != entryOn(entry)) rbsm_setClipOn(seq, clip, entryOn(entry));
        if (ok && rb_clipFits(clip, root, rb_projectEnd(root)) && rb_busRoleMatchesTitle(clip) && [busKeyOfClip(clip) isEqual:uid] && [rb_playback(clip) isEqual:@(entryOn(entry))] &&
            rb_roleTaken(clip, uidOfRole(role)) &&
            (!entry || rbm_channelsMatch(msg0(clip, "localAudioEffects"), entry[@"stack"]))) return YES;
    } @catch (id e) { rb_log(@"anchor setup exception %@", e); }
    // Only roll back the object created by this attempt. Leaving it on the
    // default role can mask another bus and duplicate it on every retry.
    gAnchorRollback = clip;
    @try { rb_removeClips(seq, root, @[clip]); }
    @finally { gAnchorRollback = nil; }
    return NO;
}
static id rbrg_mixSubrole(id lib, id mainRole, BOOL create);      // RoleBusRoleGuard.m
// Failed actionEnd can leave the edit visible until Final Cut rolls it
// back. Keep recovery until a successful edit or a fresh project load.
static NSHashTable *gUnconfirmedShows;
static char rbConfirmedAnchors;
// A second anchor can fail before it reaches rb_trackAnchor. Retire each
// successful sibling independently. If the file cannot be updated, retain
// the exact confirmed objects on their original root and retry the save.
static BOOL rb_recordProgress(id root) {
    NSDictionary *progress = objc_getAssociatedObject(root, &rbConfirmedAnchors);
    if (!progress) return YES;
    NSDictionary *baseline = progress[@"baseline"];
    NSString *key = baseline[@"key"];
    if (![key isEqual:seqKeyOf(root)] || root != msg0(activeSequence(), "primaryObject")) return NO;
    NSMutableDictionary *file = rb_storeForUpdate(key, nil);
    if (!file) return NO; // a temporary outage can still recover the same revision
    if (!rb_sameShow(root, baseline, file) || ![file[kVerifyAnchors] isKindOfClass:NSArray.class]) {
        // A new saved mix requires a fresh confirmation. Never discard
        // its journal or promote our older, visible objects to live input.
        objc_setAssociatedObject(root, &rbConfirmedAnchors, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return NO;
    }
    NSDictionary *live = rb_liveByKey(scanBusClips(root));
    if (!live) return NO;
    NSMutableArray *left = [file[kVerifyAnchors] mutableCopy];
    for (NSString *uid in progress[@"confirmed"]) {
        NSDictionary *want = progress[@"confirmed"][uid];
        if (live[uid] == want[@"clip"]) {
            if (![left containsObject:uid] || !rb_roleTaken(live[uid], want[@"role"]) ||
                !rb_clipFits(live[uid], root, rb_projectEnd(root))) return NO;
            [left removeObject:uid];
        }
    }
    if (left.count) file[kVerifyAnchors] = left;
    else [file removeObjectForKey:kVerifyAnchors];
    if (!rb_sameShow(root, baseline, file) || !rb_saveUpdate(key, file)) return NO;
    for (NSString *uid in progress[@"confirmed"]) {
        id clip = progress[@"confirmed"][uid][@"clip"];
        if (live[uid] == clip) objc_setAssociatedObject(clip, &rbPendingBusUID, nil, OBJC_ASSOCIATION_COPY);
    }
    objc_setAssociatedObject(root, &rbConfirmedAnchors, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return YES;
}
static BOOL rb_showBlocked(id root) {
    if (!rb_recordProgress(root)) return YES;
    if (![gUnconfirmedShows containsObject:root]) return NO;
    NSArray *records = scanBusClips(root);
    if (!records) return YES;
    for (NSDictionary *refused in objc_getAssociatedObject(root, &rbRefusedAnchors)) {
        id clip = refused[@"clip"];
        for (NSDictionary *record in records) if (record[@"clip"] == clip) return YES;
    }
    // Final Cut rolled back every affected object. A fresh attempt is safe.
    objc_setAssociatedObject(root, &rbRefusedAnchors, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [gUnconfirmedShows removeObject:root];
    return NO;
}
static void rb_beginShow(id root, NSString *key, NSDictionary *disk) {
    // Preserve the exact audio preimage across host callbacks. Appending
    // verification UIDs or changing view settings does not alter it.
    objc_setAssociatedObject(root, &rbShowBaseline, rb_showBaseline(key, disk), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(root, &rbNewAnchors, [NSMutableDictionary dictionary], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
static BOOL rb_endShow(id seq, id root, NSString *title) {
    NSDictionary *attempt = objc_getAssociatedObject(root, &rbNewAnchors);
    NSDictionary *baseline = objc_getAssociatedObject(root, &rbShowBaseline);
    objc_setAssociatedObject(root, &rbShowBaseline, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(root, &rbNewAnchors, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSError *err = nil;
    BOOL saved = NO;
    BOOL commit = NO;
    @try {
        NSDictionary *pending = rb_liveByKey(scanBusClips(root));
        CMTime duration = rb_projectEnd(root);
        commit = seq == activeSequence() && msg0(seq, "primaryObject") == root && rb_supportedDuration(duration);
        for (NSString *uid in attempt) if (pending[uid] == attempt[uid][@"clip"] &&
            (CMTimeCompare(CMTimeMakeFromDictionary((__bridge CFDictionaryRef)attempt[uid][@"duration"]), duration) ||
             !rb_clipFits(pending[uid], root, duration))) commit = NO;
    } @catch (id e) { commit = NO; }
    @try { saved = ((BOOL(*)(id,SEL,id,BOOL,NSError **))objc_msgSend)(seq, SEL_("actionEnd:save:error:"), title, commit, &err) && commit; }
    @catch (id e) { rb_log(@"group end exception %@", e); }
    NSDictionary *after = nil;
    CMTime actual = kCMTimeInvalid;
    @try { if (activeSequence() == seq && msg0(seq, "primaryObject") == root) {
        after = rb_liveByKey(scanBusClips(root)); actual = rb_projectEnd(root);
    } }
    @catch (id e) { rb_log(@"post-save inspection failed %@", e); }
    NSMutableArray *bad = [NSMutableArray array], *confirmed = [NSMutableArray array];
    for (NSString *uid in attempt) {
        NSDictionary *want = attempt[uid];
        id clip = after[uid];
        if (!saved || err || clip != want[@"clip"] || !rb_roleTaken(clip, want[@"role"]) ||
            CMTimeCompare(CMTimeMakeFromDictionary((__bridge CFDictionaryRef)want[@"duration"]), actual) ||
            !rb_clipFits(clip, root, actual) ||
            ![rb_playback(clip) isEqual:want[@"on"]] ||
            ![rbm_stackState(msg0(clip, "localAudioEffects")) isEqual:want[@"state"]]) [bad addObject:want];
        else [confirmed addObject:uid];
    }
    if (confirmed.count) {
        NSMutableDictionary *verified = [NSMutableDictionary dictionary];
        for (NSString *uid in confirmed) {
            if ([attempt[uid][@"journalled"] boolValue]) verified[uid] = attempt[uid];
            else objc_setAssociatedObject(after[uid], &rbPendingBusUID, nil, OBJC_ASSOCIATION_COPY);
        }
        if (verified.count) {
            objc_setAssociatedObject(root, &rbConfirmedAnchors,
                @{@"baseline":baseline, @"confirmed":[verified copy]}, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            if (!rb_recordProgress(root)) { rb_log(@"Show: could not record progress"); saved = NO; }
        }
    }
    gRBGen++;
    if (!bad.count && saved && !err && after) { rbRefreshLiveMix(); return YES; }
    if (!gUnconfirmedShows) gUnconfirmedShows = [NSHashTable weakObjectsHashTable];
    [gUnconfirmedShows addObject:root];
    objc_setAssociatedObject(root, &rbRefusedAnchors, bad, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    rb_log(@"Show incomplete. Preserving the saved mix (%@)", err);
    return NO;
}
static BOOL rb_verifyRestored(NSDictionary *file, NSDictionary *live, NSDictionary *saved) {
    id verify = file[kVerifyAnchors];
    if (verify && ![verify isKindOfClass:[NSArray class]]) return NO;
    for (NSString *uid in verify) {
        id clip = live[uid];
        id root = msg0(activeSequence(), "primaryObject");
        if (clip && (!root || !rb_clipFits(clip, root, rb_projectEnd(root)) ||
            ![rb_playback(clip) isEqual:@(entryOn(saved[uid]))] ||
            !rbm_channelsMatch(msg0(clip, "localAudioEffects"), saved[uid][@"stack"]))) return NO;
    }
    return YES;
}
static NSString *doShowCore(void) {
    id seq = activeSequence(), root = msg0(seq, "primaryObject");
    if (!root) return @"no open project";
    if (!rb_supportedDuration(rb_projectEnd(root))) return @"Cannot confirm a positive project length within the two-hour mix source.";
    if (!silencePath()) return @"Cannot verify the generated silent media. Check BusSilence.m4a before trying Show again.";
    if (rb_showBlocked(root)) return @"Previous Show is still unconfirmed. Reopen the project and check the mix.";
    if (!rb_usage(root) || !rb_liveByKey(scanBusClips(root))) return @"Cannot verify the project roles or existing mixes.";
    (void)rbrg_heal();       // v266: a deleted Master Mix role is recreated and given back to the Master Mix clip
    NSDictionary *shownNow = rb_liveByKey(scanBusClips(root));
    if (!shownNow) return @"mix clips unavailable";
    NSString *seqID = seqKeyOf(root), *seqName = seqNameOf(root);
    if (!rbs_sync(seqID, seq)) return @"Could not verify project start time. Kept the saved mix.";
    NSDictionary *saved = savedBusses(seqID, seqName);
    NSDictionary *disk = seqID ? [NSDictionary dictionaryWithContentsOfFile:seqID] : nil;
    if (!seqID || (!saved && [[NSFileManager defaultManager] fileExistsAtPath:seqID]) ||
        !rb_cacheMatches(seqID, disk)) return @"saved busses unavailable";
    if (!rb_verifyRestored(disk, shownNow, saved))
        return @"An unconfirmed mix differs from its saved settings. Check the project before retrying Show.";
    // one bus per main audio role used in the project, plus any saved bus whose role is no longer used
    NSMutableDictionary *subRoleFor = [NSMutableDictionary dictionary];
    for (id r in [msg0(root, "roles") copy]) {
        NSString *u = mainUUIDOfRole(r);
        if ([mainNameOfRole(r) isEqual:kMasterMixName]) {
            if (u && rb_usage(root)[u]) return @"Master Mix already contains project audio. Rename the user role before Show.";
            continue;
        }
        if (u && isAudioRole(r) && !subRoleFor[u]) subRoleFor[u] = r;
    }
    NSMutableArray *missingRoles = [NSMutableArray array];
    for (NSString *u0 in subRoleFor.allKeys) {
        id role = subRoleFor[u0], main = msg0(role, "mainRole") ?: role;
        id mix = rbrg_mixSubrole(msg0(seq, "library"), main, YES);
        if (activeSequence() != seq || ![seqID isEqual:seqKeyOf(root)]) return @"The project changed before Show.";
        if (!rbIsMixSubrole(mix) || ![mainUUIDOfRole(mix) isEqual:u0] || !uidOfRole(mix).length || !isAudioRole(mix)) {
            [subRoleFor removeObjectForKey:u0];
            [missingRoles addObject:mainNameOfRole(main)];
        } else subRoleFor[u0] = mix;
    }
    id mrole = rb_masterRole(seq); if (mrole) subRoleFor[kMasterUID] = mrole; else rb_log(@"show: no Master Mix role, master clip skipped");
    if (!mrole) [missingRoles addObject:kMasterMixName];
    NSMutableOrderedSet *uuids = [NSMutableOrderedSet orderedSet];
    if (mrole) [uuids addObject:kMasterUID];
    NSArray *sorted = [subRoleFor.allKeys sortedArrayUsingComparator:^NSComparisonResult(id a, id b) {
        return [mainNameOfRole(subRoleFor[a]) compare:mainNameOfRole(subRoleFor[b])]; }];
    [uuids addObjectsFromArray:sorted]; // unused roles stay saved
    // lowest lane in use
    long lane = 0;
    NSMutableArray *parents = [NSMutableArray arrayWithObject:root];
    id items = msg0(root, "containedItems");
    if ([items isKindOfClass:[NSArray class]]) [parents addObjectsFromArray:items];
    for (id p in parents) for (id a in [msg0(p, "anchoredItems") copy]) {
        SEL ls = SEL_("anchoredLane");
        if ([a respondsToSelector:ls]) { long l = ((long(*)(id,SEL))objc_msgSend)(a, ls); if (l < lane) lane = l; }
    }
    int made = 0, restored = 0, failed = 0;
    id container = root;
    NSString *actName = gRBFNoFocus ? @"Show Subrole Mixes" : @"Show Role Mixes"; BOOL grouped = NO;
    @try { grouped = rb_beginAction(seq, actName); } @catch (id e) { rb_log(@"group begin exception %@", e); }
    if (!grouped) return @"could not start mix edit";
    rb_beginShow(root, seqID, disk);
    @try {
    // A retry may retain matching siblings of an unconfirmed bus.
    // Recheck them against this attempt before retiring their UIDs.
    for (NSString *u in disk[kVerifyAnchors]) if (shownNow[u] &&
        !rb_trackAnchor(root, shownNow[u], rbFirstRole(shownNow[u]), u, saved[u])) failed++;
    for (NSString *u in uuids) {
        if (activeSequence() != seq) break;
        if (shownNow[u]) continue;
        if (subRoleMap(root)[u]) continue;      // saved SUBROLE busses: shown by the subrole-mix layer (RoleBusSubMix.m), not here
        id clip = nil; BOOL wasSaved = NO;
        if (saved[u][@"clipData"]) { clip = unarchive(saved[u][@"clipData"]); wasSaved = clip != nil; }
        if (clip && (isOffline(clip) || !rbMediaIsSilence(clip))) { rb_log(@"saved clip for %@ is offline, rebuilding it", saved[u][@"name"]); clip = nil; wasSaved = NO; }
        if (!clip && subRoleFor[u]) {
            clip = newBusClip(seq, subRoleFor[u], mixClipNameFor(u, subRoleFor[u]));
            id savedStack = unarchive(saved[u][@"stackData"]);      // a private copy to move the effects from
            if (clip && savedStack) {
                @try {
                    id dst = msg0(clip, "localAudioEffects"); int n = 0;
                    for (id fx in [msg0(savedStack, "effects") copy]) { ((void(*)(id,SEL,id))objc_msgSend)(dst, SEL_("addEffect:"), [fx copy]); n++; }
                    double v = stackVolume(savedStack);
                    rb_log(@"  rebuilt %@ with %d effects (now %lu)%@", saved[u][@"name"], n, (unsigned long)[msg0(dst, "effects") count],
                           fabs(v - 1.0) > 0.001 ? @"; its bus volume was NOT carried over" : @"");
                } @catch (id e) { rb_log(@"rebuild exception %@", e); }
            }
        }
        if (!clip) { failed++; continue; }
        // The archived clip holds the stack as of Hide time; the saved stack is the current one (edited while hidden).
        if (saved[u][@"stack"]) {
            if (!rbm_syncStack(msg0(clip, "localAudioEffects"), saved[u][@"stack"])) { failed++; continue; }
            rbm_markDirty(msg0(clip, "localAudioEffects"));
        }
        if (!subRoleFor[u]) { rb_log(@"show: role of saved bus %@ is not used in this project; kept saved, not shown", saved[u][@"name"]); continue; }
        ((void(*)(id,SEL,id))objc_msgSend)(clip, SEL_("setDisplayName:"), mixClipNameFor(u, subRoleFor[u]));
        if (!fitClipToSequence(clip, seq)) { failed++; continue; }
        rbPreRole(clip, subRoleFor[u]);
        if (!rb_trackAnchor(root, clip, subRoleFor[u], u, saved[u])) { failed++; continue; }
        NSError *err = nil; BOOL ok = NO;
        @try {
            ok = ((BOOL(*)(id,SEL,id,CMTime,CMTime,id,long,NSError **))objc_msgSend)
                (seq, SEL_(kAnchorSel), clip, kCMTimeZero, kCMTimeZero, container, rb_nextLane(&lane, u), &err);
        } @catch (id e) { rb_log(@"anchor exception %@", e); }
        if (ok) ok = rb_finishAnchor(seq, root, clip, subRoleFor[u], u, saved[u]);
        rb_log(@"show: %@ lane %ld saved=%d ok=%d err=%@", msg0(clip, "displayName"), lane, wasSaved, ok, err);
        if (ok) noteMedia(clip);
        if (!ok) failed++; else if (wasSaved) restored++; else made++;
    }
    if (activeSequence() == seq && (made || restored || shownNow.count)) { @try { NSString *sr = rbsm_addInShow(root); if (sr.length) rb_log(@"show (same edit): %@", sr); } @catch (id e) { rb_log(@"show: sub mixes exception %@", e); } }      // v512
    } @finally {
        rb_endShow(seq, root, actName);
    }
    if ([gUnconfirmedShows containsObject:root] || activeSequence() != seq || msg0(seq, "primaryObject") != root ||
        ![seqID isEqual:seqKeyOf(root)]) return @"could not confirm the mix edit was saved";
    if (missingRoles.count) return [NSString stringWithFormat:@"Show incomplete. Could not verify dedicated mix roles for %@. Retry Show.", [missingRoles componentsJoinedByString:@", "]];
    NSDictionary *committed = rb_liveByKey(scanBusClips(root));
    NSDictionary *wantedSubs = subRoleMap(root);
    if (failed || !committed || !wantedSubs || ![[NSSet setWithArray:uuids.array] isSubsetOfSet:[NSSet setWithArray:committed.allKeys]] ||
        ![[NSSet setWithArray:wantedSubs.allKeys] isSubsetOfSet:[NSSet setWithArray:committed.allKeys]])
        return @"Show incomplete. Check the role mixes and retry Show.";
    CMTime duration = rb_projectEnd(root);
    for (id clip in committed.allValues) if (!rb_clipFits(clip, root, duration))
        return @"Show incomplete. A mix does not cover the project range.";
    if ((made || restored) && !failed && activeSequence() == seq && msg0(seq, "primaryObject") == root) {
        @try { rbl_repair(root); } @catch (id e) { rb_log(@"show: lane repair deferred %@", e); }
    }
    if (!made && !restored && !failed) return @"busses are already shown";
    return [NSString stringWithFormat:@"shown: %d restored, %d new, %d failed", restored, made, failed];
}

// v383: a clip removed with undo registration OFF has no other owner; FCP's timeline change log (posted a moment later, FFClippedRangesHandler timelineChanged:) still points at it, so it must not be freed
// (crash 2026-11-19 02:19: usedRangesMediaIdentifierForObject: sent to a freed object). Removed clips stay alive in this bounded list.
static NSMutableArray *gGraveyard;
static void rbGrave(NSArray *objs) { @synchronized ([NSNull null]) { if (!gGraveyard) gGraveyard = [NSMutableArray array]; for (id o in objs) { if (!o) continue; [gGraveyard addObject:o]; id c = msg0(o, "containedItems"); if ([c isKindOfClass:[NSArray class]]) [gGraveyard addObjectsFromArray:c]; } while (gGraveyard.count > 400) [gGraveyard removeObjectAtIndex:0]; } }
static NSSet *gHideAllow;      // v321: the clips Hide is removing right now (the delete guard lets exactly these through even if gOwnEdit gets reset by a nested run loop)
// Only remove the exact anchored objects we inspected. A failed model edit must
// never fall back to Delete on a selection that Final Cut might have changed.
static BOOL rb_busRoleMatchesTitle(id clip) {
    if ([msg0(clip, "roles") count] != 1) return NO;
    id role = rbFirstRole(clip);
    NSString *title = str(msg0(clip, "displayName")), *main = mainNameOfRole(role);
    if (!uidOfRole(role).length || !mainUUIDOfRole(role).length) return NO;
    if ([main isEqual:kMasterMixName]) return isMasterClip(clip) &&
        [[role description] rangeOfString:@">: A: "].location != NSNotFound;
    if (!isAudioRole(role)) return NO;
    if (isSubMixClip(clip)) {
        if (!isSubRoleObj(role)) return NO;
        NSString *name = nameOfRole(role);
        return [title isEqual:kSubMixName] || [title isEqual:[kSubMixPrefix stringByAppendingString:name]] ||
            [title isEqual:[kMixPrefix stringByAppendingString:name]] || [title isEqual:[name stringByAppendingString:@" Mix"]];
    }
    return ([title isEqual:kRoleMixName] && rbIsMixSubrole(role)) ||
        [title isEqual:[kBusPrefix stringByAppendingString:main]] ||
        [title isEqual:[kMixPrefix stringByAppendingString:main]] ||
        [title isEqual:[main stringByAppendingString:kRoleMixSuffix]];
}
static BOOL rb_removable(id clip, id seq) {
    if (!isBusClip(clip) || (clip != gAnchorRollback && (!rb_busRoleMatchesTitle(clip) ||
        !rb_playback(clip) || !rbm_stackState(msg0(clip, "localAudioEffects")))) ||
        msg0(clip, "sequence") != seq ||
        ![seq respondsToSelector:SEL_("actionRemoveEdits:replaceWithGap:removeOperation:rootItem:error:")]) return NO;
    id root = msg0(seq, "primaryObject");
    NSUInteger hits = 0;
    for (NSDictionary *record in scanBusClips(root)) if (record[@"clip"] == clip) hits++;
    return hits == 1 && rbMediaIsSilence(clip);
}
static BOOL rbn2_editableCopy(id seq, id root);
static BOOL rb_removeChecked(id seq, id root, NSArray *items, NSDictionary *saved) {
    if (!items.count || activeSequence() != seq || msg0(seq, "primaryObject") != root) return NO;
    for (id item in items) if (!rb_removable(item, seq)) return NO;
    BOOL prevOwn = gOwnEdit; NSSet *prevAllow = gHideAllow;
    @try {
        gOwnEdit = YES;
        gHideAllow = [NSSet setWithArray:items];
        rbGrave(items);
        for (id item in items) {
            if (saved) {
                NSDictionary *entry = saved[busKeyOfClip(item)];
                if (!entry || ![rb_playback(item) isEqual:entry[@"enabled"]] ||
                    !rbm_channelsMatch(msg0(item, "localAudioEffects"), entry[@"stack"])) return NO;
            }
            if (!rb_removable(item, seq)) return NO;
        }
        // Archiving and even reading a live effect can call back into the
        // editor. Check uniqueness and the saved revision again at removal.
        if (items.count != 1 || items.firstObject != gAnchorRollback) {
            NSDictionary *live = rb_liveByKey(scanBusClips(root));
            if (!live) return NO;
            for (id item in items) if (live[busKeyOfClip(item)] != item || !rbMediaIsSilence(item)) return NO;
            if (saved) {
                NSString *key = seqKeyOf(root);
                NSDictionary *disk = key ? [NSDictionary dictionaryWithContentsOfFile:key] : nil;
                if (!disk || !rb_cacheMatches(key, disk)) return NO;
                for (id item in items) {
                    NSString *uid = busKeyOfClip(item);
                    NSDictionary *entry = disk[@"busses"][uid];
                    if (![saved[uid][@"stackData"] isEqual:entry[@"stackData"]] ||
                        ![saved[uid][@"clipData"] isEqual:entry[@"clipData"]] ||
                        ![saved[uid][@"enabled"] isEqual:entry[@"enabled"]]) return NO;
                }
            }
        }
        if (activeSequence() != seq || msg0(seq, "primaryObject") != root || !rb_verifiedSilence(YES)) return NO;
        if (objc_getAssociatedObject(seq, &rbConversion) && !rbn2_editableCopy(seq, root)) return NO;
        NSError *error = nil;
        BOOL ok = ((BOOL(*)(id,SEL,id,BOOL,int,id,NSError **))objc_msgSend)
            (seq, SEL_("actionRemoveEdits:replaceWithGap:removeOperation:rootItem:error:"), items, NO, 0, root, &error);
        if (!ok || error) rb_log(@"model removal failed: %@", error);
        return ok && !error;
    } @catch (id e) { rb_log(@"model removal exception %@", e); return NO; }
    @finally { gOwnEdit = prevOwn; gHideAllow = prevAllow; gRBGen++; }
}
static BOOL rb_removeClips(id seq, id root, NSArray *items) {
    return rb_removeChecked(seq, root, items, nil);
}
static NSString *rb_hideClips(NSArray *clips, BOOL switchingOff) {
    id seq = activeSequence(), root = msg0(seq, "primaryObject");
    if (!root) return @"no open project";
    if (!clips.count) return @"no busses shown";
    if (!rb_verifiedSilence(YES)) return @"Cannot verify the generated silent media. Kept every mix clip.";
    NSString *seqID = seqKeyOf(root), *seqName = seqNameOf(root);
    if (!seqID || msg0(root, "sequence") != seq || rbIsNative(seqID)) return @"project unavailable";
    if (!rbs_sync(seqID, seq)) return @"Could not verify project start time. Nothing was hidden.";
    NSDictionary *requested = rb_liveByKey(clips);
    NSDictionary *live = rb_liveByKey(scanBusClips(root));
    if (!requested || !live || rb_showBlocked(root)) return @"Missing, unreadable or unconfirmed mix. Kept the saved settings.";
    NSDictionary *saved = savedBusses(seqID, seqName);
    if (!saved && [[NSFileManager defaultManager] fileExistsAtPath:seqID]) return @"saved busses unreadable";
    if (!rb_verifyRestored([NSDictionary dictionaryWithContentsOfFile:seqID], live, saved))
        return @"The restored clips differ from the saved mix. Kept both versions.";
    NSMutableDictionary *entries = [saved mutableCopy] ?: [NSMutableDictionary dictionary];
    for (NSString *u in requested) {
        id clip = requested[u];
        if (live[u] != clip || !rb_removable(clip, seq) || ![clip respondsToSelector:SEL_("isPlaybackEnabled")])
            return @"A mix clip has annotations, attachments or unverified media. Nothing was hidden.";
        id stack = msg0(clip, "localAudioEffects");
        NSData *sd = archive(stack), *cd = archive([clip copy]);
        id restored = unarchive(sd);
        NSNumber *on = rb_playback(clip);
        // Final Cut omits the clip's level from its archive. Show puts the
        // saved stack back on the reopened clip, so check that result.
        if (!on || !rbm_channelsMatch(restored, stack) ||
            !rbm_syncStack(msg0(unarchive(cd), "localAudioEffects"), restored))
            return [NSString stringWithFormat:@"could not save the bus '%@'", msg0(clip, "displayName")];
        NSMutableDictionary *e = [@{ @"stackData": sd, @"clipData": cd, @"stack": restored,
                                     @"name": str(msg0(clip, "displayName")) ?: @"", @"enabled": on } mutableCopy];
        if (isSubMixClip(clip)) { e[@"subMix"] = @YES; e[@"main"] = mainUUIDOfClip(clip); }
        entries[u] = e;
        noteMedia(clip);
    }
    if (activeSequence() != seq || ![seqID isEqual:seqKeyOf(root)] ||
        !rb_writeStore(seqID, seqName, entries, switchingOff ? requested.allKeys : nil))
        return @"could not save the busses into the library. Nothing was hidden.";
    @synchronized (gStore) { gStore[seqID] = entries; }
    if (!rb_removeChecked(seq, root, [clips valueForKey:@"clip"], entries)) return @"busses saved, removal incomplete";
    NSDictionary *remaining = rb_liveByKey(scanBusClips(root));
    if (!remaining || (switchingOff && remaining.count)) return @"busses saved, removal unconfirmed";
    for (NSString *u in requested) if (remaining[u]) return @"busses saved, removal incomplete";
    rbRefreshLiveMix();
    return [NSString stringWithFormat:@"hidden: %lu busses saved", (unsigned long)entries.count];
}
static NSString *hideClips(NSArray *clips) { return rb_hideClips(clips, NO); }

static NSString *doHide(void) { id root = msg0(activeSequence(), "primaryObject"); if (!gEnforcing) rbui_resetOnHide(); return hideClips(root ? findBusClips(root) : @[]); }

static NSString *onMain(NSString *(*fn)(void)) {
    __block NSString *r = nil;
    if ([NSThread isMainThread]) r = fn(); else dispatch_sync(dispatch_get_main_queue(), ^{ r = fn(); });
    rb_log(@"-> %@", r);
    return r;
}
static void rbm_ensureAudioLanes(void);
static NSString *doShowWithLanes(void) { rbm_ensureAudioLanes(); return doShow(); }      // v303: Show Role Mixes also turns Audio Lanes on
static NSString *doToggle(void) {
    id root = msg0(activeSequence(), "primaryObject");
    return findBusClips(root).count ? doHide() : doShowWithLanes();
}
static NSString *doStatus(void) {
    id root = msg0(activeSequence(), "primaryObject");
    BOOL fromClips = NO; NSArray *b = root ? bussesFor(root, &fromClips) : nil;
    NSMutableString *s = [NSMutableString stringWithFormat:@"wave=%d inval seen=%ld done=%ld enabled=%d project='%@' id=%@ shown=%d clips=%lu saved=%lu active=%lu:", gWave, gInvalSeen, gInvalDone, gEnabled, seqNameOf(root), seqIDOf(root),
                          fromClips, (unsigned long)findBusClips(root).count, (unsigned long)[savedBusses(seqKeyOf(root), seqNameOf(root)) count], (unsigned long)b.count];
    for (NSDictionary *e in b) [s appendFormat:@" [%@ fx=%lu vol=%.1f]", e[@"main"], (unsigned long)[msg0(e[@"stack"], "effects") count], stackVolume(e[@"stack"])];
    return s;
}
// probe: roles of the open project root
static NSString *c_roles(id s, SEL c) {
    id root = msg0(activeSequence(), "primaryObject"); NSMutableString *o = [NSMutableString string];
    for (id r in [msg0(root, "roles") copy]) {
        id m = msg0(r, "mainRole");
        [o appendFormat:@"uid=%@ name='%@' internal='%@' isSub=%d sysGen=%d | main uid=%@ name='%@' | audio=%d | %@\n", uidOfRole(r), nameOfRole(r), str(msg0(r, "internalName")), isSubRoleObj(r), bool0(r, "isSystemGeneratedSubRole"), uidOfRole(m ?: r), nameOfRole(m ?: r), isAudioRole(r), [r description]];
    }
    return o;
}
// test helper: open the project with this name whose primary object is ~dur seconds long (open_project cannot tell same-named projects apart)
static NSString *openProjImpl(NSString *name, double dur) {
    id libs = ((id(*)(id,SEL))objc_msgSend)(objc_getClass("FFLibraryDocument"), SEL_("copyActiveLibraries"));
    for (id lib in libs) {
        id seqs = [lib valueForKey:@"_deepLoadedSequences"]; NSArray *all = [seqs respondsToSelector:@selector(allObjects)] ? [seqs allObjects] : seqs;
        for (id q in all) {
            if (![str(msg0(q, "displayName")) isEqual:name]) continue;
            id po = msg0(q, "primaryObject"); if (!po) continue;
            CMTime d = ((CMTime(*)(id,SEL))objc_msgSend)(po, SEL_("duration"));
            if (dur < 0) { rb_log(@"openProj list: %@ dur=%.2f id=%@ lib=%@", name, CMTimeGetSeconds(d), str(msg0(q, "mediaIdentifier")), str(msg0(lib, "displayName"))); continue; }
            if (fabs(CMTimeGetSeconds(d) - dur) > 0.5) continue;
            id ec = msg0([NSApp delegate], "activeEditorContainer");
            ((void(*)(id,SEL,id))objc_msgSend)(ec, SEL_("loadEditorForSequence:"), q);
            return [NSString stringWithFormat:@"opened %@ dur=%.2f id=%@", name, CMTimeGetSeconds(d), str(msg0(q, "mediaIdentifier"))];
        }
    }
    return @"not found";
}
static NSString *c_openProj(id s, SEL c, NSString *name, double dur) {
    __block NSString *rr = nil; void (^blk)(void) = ^{ rr = openProjImpl(name, dur); };
    if ([NSThread isMainThread]) blk(); else dispatch_sync(dispatch_get_main_queue(), blk);
    return rr;
}
// test helper: list all items (spine + anchored) with roles; or give item `name` the system-generated subrole #idx (1-based) of its current main audio role
static NSString *subItemsImpl(NSString *name, int idx) {
    id seq = activeSequence(), root = msg0(seq, "primaryObject"); NSMutableString *o = [NSMutableString string];
    NSMutableArray *items = [NSMutableArray array];
    for (id it in [msg0(root, "containedItems") copy]) { [items addObject:it]; for (id a in [msg0(it, "anchoredItems") copy]) [items addObject:a]; }
    for (id a in [msg0(root, "anchoredItems") copy]) [items addObject:a];
    for (id it in items) {
        NSMutableString *rs = [NSMutableString string]; for (id r in [msg0(it, "roles") copy]) [rs appendFormat:@"%@(%@) ", nameOfRole(r), uidOfRole(r)];
        [o appendFormat:@"item %@ [%@] roles: %@\n", str(msg0(it, "displayName")), NSStringFromClass([it class]), rs];
        if (name.length && [str(msg0(it, "displayName")) isEqual:name]) {
            id main = nil; for (id r in [msg0(it, "roles") copy]) if (isAudioRole(r)) { main = msg0(r, "mainRole") ?: r; break; }
            id target = main ? ((id(*)(id,SEL,int))objc_msgSend)(main, SEL_("findSystemGeneratedSubRoleWithIndex:"), idx - 1) : nil;
            [o appendFormat:@"   main=%@ target=%@\n", nameOfRole(main), target];
            if (target) {
                NSError *e = nil; BOOL ok = ((BOOL(*)(id,SEL,id,id,NSError **))objc_msgSend)(seq, SEL_("actionAddRole:toItems:error:"), target, @[it], &e);
                [o appendFormat:@"   assign ok=%d err=%@ now=%@\n", ok, e, [msg0(it, "roles") allObjects]];
            }
        }
    }
    return o;
}
static NSString *c_subItems(id s, SEL c, NSString *name, int idx) {
    __block NSString *rr = nil; void (^blk)(void) = ^{ rr = subItemsImpl(name, idx); };
    if ([NSThread isMainThread]) blk(); else dispatch_sync(dispatch_get_main_queue(), blk);
    return rr;
}
static NSString *c_fxids(id s, SEL c, NSString *filter) {
    NSMutableString *o = [NSMutableString string]; Class ek = objc_getClass("FFEffect");
    for (NSString *eid in ((id(*)(id,SEL))objc_msgSend)((id)ek, SEL_("userVisibleEffectIDs"))) {
        id nm = ((id(*)(id,SEL,id))objc_msgSend)((id)ek, SEL_("displayNameForEffectID:"), eid);
        if (![nm isKindOfClass:[NSString class]]) continue;
        if (!filter.length || [nm rangeOfString:filter options:NSCaseInsensitiveSearch].location != NSNotFound || [eid rangeOfString:filter options:NSCaseInsensitiveSearch].location != NSNotFound) [o appendFormat:@"%@ = %@\n", nm, eid];
    }
    return o;
}
static void updMenu(NSMenu *m) { [m update]; for (NSMenuItem *i in m.itemArray) if (i.submenu) updMenu(i.submenu); }
static NSString *c_updMenus(id s, SEL c) {
    __block NSString *rr = nil; void (^blk)(void) = ^{
        updMenu([NSApp mainMenu]);
        NSMenu *f = [[[NSApp mainMenu] itemWithTitle:@"File"] submenu]; NSMenuItem *sh = [f itemWithTitle:@"Share"];
        NSMenuItem *ex = [sh.submenu itemWithTitle:@"Export File…"];
        rr = [NSString stringWithFormat:@"Share enabled=%d Export File enabled=%d", sh.enabled, ex.enabled];
    };
    if ([NSThread isMainThread]) blk(); else dispatch_sync(dispatch_get_main_queue(), blk);
    return rr;
}
// test helper for the Share dialog: "dump" | "tab:N" | "click:i.j.k" (performClick on the NSControl at that subview path from the dialog content view)
static void dumpV(NSView *v, NSString *path, int depth, NSMutableString *o) {
    NSString *t = @"";
    if ([v isKindOfClass:[NSControl class]]) { id tt = [(NSControl *)v respondsToSelector:@selector(title)] ? [(NSButton *)v title] : nil; t = [NSString stringWithFormat:@" title='%@' val='%@' en=%d", tt ?: @"", [(NSControl *)v stringValue] ?: @"", [(NSControl *)v isEnabled]]; }
    else if ([v isKindOfClass:[NSTextField class]]) t = [NSString stringWithFormat:@" '%@'", [(NSTextField *)v stringValue]];
    [o appendFormat:@"%*s%@ %@%@ hidden=%d\n", depth * 2, "", path, NSStringFromClass([v class]), t, v.hidden];
    int i = 0; for (NSView *s in v.subviews) dumpV(s, [path stringByAppendingFormat:@".%d", i++], depth + 1, o);
}
static NSString *c_dlg(id s, SEL c, NSString *cmd) {
    __block NSString *rr = @"?"; void (^blk)(void) = ^{
        NSWindow *w = [NSApp modalWindow]; if (!w) { rr = @"no modal window"; return; }
        NSView *cv = w.contentView;
        if ([cmd hasPrefix:@"tab:"]) {
            for (NSView *v in cv.subviews) if ([NSStringFromClass([v class]) isEqual:@"LKTabView"]) {
                ((void(*)(id,SEL,long))objc_msgSend)(v, SEL_("selectTabViewItemAtIndex:"), [[cmd substringFromIndex:4] integerValue]); rr = @"tab selected"; return; }
            rr = @"no tab view";
        } else if ([cmd hasPrefix:@"cls:"]) {
            NSView *v = cv; NSMutableString *o = [NSMutableString stringWithFormat:@"%@(%lu)", NSStringFromClass([v class]), (unsigned long)v.subviews.count]; for (NSString *p in [[cmd substringFromIndex:4] componentsSeparatedByString:@"."]) { NSInteger k = p.integerValue; if (k < 0 || k >= (NSInteger)v.subviews.count) { [o appendString:@" -> bad"]; break; } v = v.subviews[k]; [o appendFormat:@" > %@(%lu)", NSStringFromClass([v class]), (unsigned long)v.subviews.count]; } rr = o;
        } else if ([cmd hasPrefix:@"ta:"]) {      // target/action of the control at a path
            NSView *v = cv; for (NSString *p in [[cmd substringFromIndex:3] componentsSeparatedByString:@"."]) { NSInteger k = p.integerValue; if (k < 0 || k >= (NSInteger)v.subviews.count) { rr = @"bad path"; return; } v = v.subviews[k]; }
            rr = [v isKindOfClass:[NSControl class]] ? [NSString stringWithFormat:@"target=%@ action=%@ enabled=%d tag=%ld", NSStringFromClass([[(NSControl *)v target] class]), NSStringFromSelector([(NSControl *)v action]), [(NSControl *)v isEnabled], (long)[(NSControl *)v tag]] : @"not a control";
        } else if ([cmd hasPrefix:@"uclick:"]) {      // like click, but unhides the (hover-only) control first
            NSView *v = cv; for (NSString *p in [[cmd substringFromIndex:7] componentsSeparatedByString:@"."]) { NSInteger k = p.integerValue; if (k < 0 || k >= (NSInteger)v.subviews.count) { rr = @"bad path"; return; } v = v.subviews[k]; }
            if ([v isKindOfClass:[NSControl class]]) { v.hidden = NO; [(NSControl *)v performClick:nil]; rr = [NSString stringWithFormat:@"uclicked %@", NSStringFromClass([v class])]; } else rr = @"not a control";
        } else if ([cmd hasPrefix:@"click:"]) {
            NSView *v = cv; for (NSString *p in [[cmd substringFromIndex:6] componentsSeparatedByString:@"."]) { NSInteger k = p.integerValue; if (k < 0 || k >= (NSInteger)v.subviews.count) { rr = @"bad path"; return; } v = v.subviews[k]; }
            if ([v isKindOfClass:[NSControl class]]) { [(NSControl *)v performClick:nil]; rr = [NSString stringWithFormat:@"clicked %@", NSStringFromClass([v class])]; } else rr = @"not a control";
        } else { NSMutableString *o = [NSMutableString string]; dumpV(cv, @"0", 0, o); [o writeToFile:@"/tmp/rb-dlg.txt" atomically:YES encoding:NSUTF8StringEncoding error:nil]; rr = [NSString stringWithFormat:@"%lu chars -> /tmp/rb-dlg.txt", (unsigned long)o.length]; }
    };
    if ([NSThread isMainThread]) blk(); else dispatch_sync(dispatch_get_main_queue(), blk);
    return rr;
}
static NSString *doShowUser(void); static NSString *doHideUser(void); static NSString *doToggleUser(void);      // RoleBusFocus.m
static NSString *c_show(id s, SEL c) { return onMain(doShowUser); }
static NSString *c_hide(id s, SEL c) { return onMain(doHideUser); }
static NSString *c_toggle(id s, SEL c) { return onMain(doToggleUser); }
static NSString *c_status(id s, SEL c) { return onMain(doStatus); }
static void rbl2_enabledChanged(BOOL on);     // RoleBusLaneView.m
static void rbx_enabledChanged(BOOL on);      // RoleBusMixerView.m
static void c_setEnabled(id s, SEL c, BOOL v) { rbSetEngineEnabled(v); rb_log(@"enabled=%d", v); rbl2_enabledChanged(v); rbx_enabledChanged(v); }
static void c_setMeter(id s, SEL c, BOOL v) { gMeterOn = v; if (v) startMeterTimer(); rb_log(@"meter=%d", v); }
static void c_setMasterBus(id s, SEL c, BOOL v) { [[NSUserDefaults standardUserDefaults] setBool:v forKey:@"RBMasterBus"]; rb_log(@"RBMasterBus=%d", v); }
static void c_setAllMeters(id s, SEL c, BOOL v) { gMeterForce = v; rb_log(@"allMeters force=%d", v); }
static void c_setIgnoreStacks(id s, SEL c, BOOL v) { gIgnoreStacks = v; rb_log(@"ignoreStacks=%d", v); }
static void c_setLogAll(id s, SEL c, BOOL v) { gLogAll = v; rb_log(@"logAll=%d", v); }
// v637 probe: which stack object each bus gives playback, and the matching mix clip's own stack
static NSString *c_busSrc(id s, SEL c) {
    __block NSMutableString *o = [NSMutableString string];
    void (^b)(void) = ^{ id root = msg0(activeSequence(), "primaryObject"); BOOL fc = NO; NSArray *bs = bussesFor(root, &fc);
        NSMutableDictionary *clipStack = [NSMutableDictionary dictionary]; NSMutableDictionary *clipName = [NSMutableDictionary dictionary];
        for (NSDictionary *cd in findBusClips(root)) { NSString *k = busKeyOfClip(cd[@"clip"]); if (!k) continue; id st = msg0(cd[@"clip"], "localAudioEffects"); clipStack[k] = [NSString stringWithFormat:@"%p", st]; clipName[k] = str(msg0(cd[@"clip"], "displayName")) ?: @"?"; }
        [o appendFormat:@"fromClips=%d busses=%lu\n", fc, (unsigned long)bs.count];
        for (NSDictionary *e in bs) { NSString *k = e[@"sub"] ?: e[@"main"]; NSString *ps = [NSString stringWithFormat:@"%p", e[@"stack"]];
            [o appendFormat:@"%@ %@ playStack=%@ clipStack=%@ %@%@\n", k, clipName[k] ?: @"(no clip)", ps, clipStack[k] ?: @"-", [clipStack[k] isEqual:ps] ? @"SAME" : @"DIFFERENT", e[@"silent"] ? @" silent" : @""]; } };
    if ([NSThread isMainThread]) b(); else dispatch_sync(dispatch_get_main_queue(), b);
    return o;
}
static void c_setNoPlayCopy(id s, SEL c, BOOL v) { rb_log(@"private saved playback copies are required"); }
static void c_setNoOwnerFix(id s, SEL c, BOOL v) { gRBNoOwnerFix = v; rb_log(@"noOwnerFix=%d", v); }

static void installMenu(void);     // RoleBusMenu.m

#define MAINRET(expr) { __block NSString *rr = nil; void (^blk)(void) = ^{ rr = (expr); }; if ([NSThread isMainThread]) blk(); else dispatch_sync(dispatch_get_main_queue(), blk); return rr; }
// ---- v16 test accessors: bus level channel (keyframes), notifications, undo, save ----
static id busStackForRole(NSString *role) {
    id root = msg0(activeSequence(), "primaryObject"); if (!root) return nil;
    for (NSDictionary *c in findBusClips(root)) {
        id clip = c[@"clip"];
        if (!isMasterClip(clip) && !isSubMixClip(clip) && [mainNameOfRole(rbFirstRole(clip)) isEqual:role]) return msg0(clip, "localAudioEffects");
    }
    NSDictionary *saved = savedBusses(seqKeyOf(root), seqNameOf(root));
    for (NSString *u in saved) if ([saved[u][@"name"] hasSuffix:role]) return saved[u][@"stack"];
    return nil;
}
static id busChannel(NSString *role) { return msg0(busStackForRole(role), "audioLevelChannel"); }
static NSString *c_enc(id s, SEL c, NSString *sel) {
    Class k = objc_getClass("CHChannelDouble"); Method m = class_getInstanceMethod(k, NSSelectorFromString(sel));
    if (!m) { k = objc_getClass("CHChannelBase"); m = class_getInstanceMethod(k, NSSelectorFromString(sel)); }
    return m ? [NSString stringWithUTF8String:method_getTypeEncoding(m)] : @"(none)";
}
static NSString *c_chinfo(id s, SEL c, NSString *role) {
    id ch = busChannel(role); if (!ch) return @"no bus/channel";
    return [NSString stringWithFormat:@"%@ %p keyframeCount=%ld", [ch class], ch, ((long(*)(id,SEL))objc_msgSend)(ch, SEL_("keyframeCount"))];
}
// keyframe walk: getFirstKeyframeTime:curveDoubleValue: then getKeyframeAfterTime:time:curveDoubleValue:
static NSString *dumpKeys(id ch) {
    if (!ch) return @"no channel";
    NSMutableString *o = [NSMutableString string]; CMTime t = kCMTimeZero; double v = 0;
    BOOL (*first)(id,SEL,CMTime*,double*) = (BOOL(*)(id,SEL,CMTime*,double*))objc_msgSend;
    BOOL ok = first(ch, SEL_("getFirstKeyframeTime:curveDoubleValue:"), &t, &v);
    int n = 0;
    while (ok && n < 200) {
        [o appendFormat:@"%.3f=%.4f ", CMTimeGetSeconds(t), v];
        CMTime a = t;
        ok = ((BOOL(*)(id,SEL,CMTime,CMTime*,double*))objc_msgSend)(ch, SEL_("getKeyframeAfterTime:time:curveDoubleValue:"), a, &t, &v);
        n++;
    }
    return [NSString stringWithFormat:@"n=%ld [ %@]", ((long(*)(id,SEL))objc_msgSend)(ch, SEL_("keyframeCount")), o];
}
static NSString *c_keys(id s, SEL c, NSString *role) { return dumpKeys(busChannel(role)); }
static NSString *c_val(id s, SEL c, double t, NSString *role) {
    id ch = busChannel(role); if (!ch) return @"no channel";
    return [NSString stringWithFormat:@"%.5f", ((double(*)(id,SEL,CMTime))objc_msgSend)(ch, SEL_("curveDoubleValueAtTime:"), CMTimeMakeWithSeconds(t, 24000))];
}
static NSString *c_setLevel_impl(id s, SEL c, double lin, double t, NSString *role, int opts) {
    id ch = busChannel(role); if (!ch) return @"no channel";
    lin = rb_clampLin(lin); if (isnan(lin) || !isfinite(t)) { rb_log(@"c_setLevel: non-finite input skipped"); return @"ERR non-finite level skipped"; }
    ((void(*)(id,SEL,double,CMTime,unsigned))objc_msgSend)(ch, SEL_("setCurveDoubleValue:atTime:options:"), lin, CMTimeMakeWithSeconds(t, 24000), (unsigned)opts);
    return dumpKeys(ch);
}
static NSString *c_rmKey_impl(id s, SEL c, double t, NSString *role) {
    id ch = busChannel(role); if (!ch) return @"no channel";
    BOOL r = ((BOOL(*)(id,SEL,CMTime))objc_msgSend)(ch, SEL_("removeKeyframeAtTime:"), CMTimeMakeWithSeconds(t, 24000));
    return [NSString stringWithFormat:@"ret=%d %@", r, dumpKeys(ch)];
}
static NSMutableDictionary *gSnaps;
static NSString *c_snap(id s, SEL c, NSString *role) {
    id ch = busChannel(role); if (!ch) return @"no channel";
    id st = msg0(ch, "channelState"); if (!gSnaps) gSnaps = [NSMutableDictionary dictionary];
    gSnaps[role] = st;
    return [NSString stringWithFormat:@"snap %@ %@", [st class], dumpKeys(ch)];
}
static NSString *c_restore_impl(id s, SEL c, NSString *role) {
    id ch = busChannel(role), st = gSnaps[role]; if (!ch || !st) return @"no channel/snapshot";
    ((void(*)(id,SEL,id))objc_msgSend)(ch, SEL_("configureWithChannelState:"), st);
    return dumpKeys(ch);
}
// notification variants: 0 none, 1 FFPostChannelChangedNotification(ch, kind), 2 FFRangeInvalidation on FFNotificationCenter
// (via invalidateSourceRange on the primary object), 3 both
static NSString *c_notify(id s, SEL c, NSString *role, int mode, int kind) {
    id ch = busChannel(role); if (!ch) return @"no channel";
    NSMutableString *r = [NSMutableString string];
    if (mode & 1) {
        void (*post)(id, int) = dlsym(RTLD_DEFAULT, "FFPostChannelChangedNotification");
        if (post) { post(ch, kind); [r appendString:@"posted channelChanged "]; } else [r appendString:@"no FFPostChannelChangedNotification "];
    }
    if (mode & 2) {
        id root = msg0(activeSequence(), "primaryObject");
        CMTimeRange *inf = dlsym(RTLD_DEFAULT, "kPC_CMTimeRangeInfinite");
        CMTimeRange rg = inf ? *inf : CMTimeRangeMake(kCMTimeZero, kCMTimePositiveInfinity);
        ((void(*)(id,SEL,CMTimeRange,id,id))objc_msgSend)(root, SEL_("invalidateSourceRange:forType:withUserInfo:"), rg, @"audio", nil);
        [r appendString:@"invalidated primary "];
    }
    return r;
}
// Q4: undoable level set. Registers an undo on the sequence's NSUndoManager that restores the snapshot (and re-registers redo).
static NSString *c_save(id s, SEL c);
static void registerUndoRestore(NSUndoManager *um, NSString *role, id state, NSString *name);
static void doRestoreAndRegister(NSUndoManager *um, NSString *role, id toState, NSString *name) {
    id ch = busChannel(role); if (!ch) return;
    id cur = msg0(ch, "channelState");
    ((void(*)(id,SEL,id))objc_msgSend)(ch, SEL_("configureWithChannelState:"), toState);
    registerUndoRestore(um, role, cur, name);          // the inverse action: undo <-> redo
    rb_log(@"undo-restore %@ -> %@", role, dumpKeys(ch));
}
static void registerUndoRestore(NSUndoManager *um, NSString *role, id state, NSString *name) {
    [um registerUndoWithTarget:[NSBlockOperation class] handler:^(id t) { doRestoreAndRegister(um, role, state, name); }];
    [um setActionName:name];
}
static NSUndoManager *seqUndoManager(void) {
    id seq = activeSequence();
    id um = msg0(msg0(seq, "undoHandler"), "undoManager") ?: msg0(seq, "undoManager");
    return [um isKindOfClass:[NSUndoManager class]] ? um : nil;
}
static NSString *c_undoPath(id s, SEL c) {
    id seq = activeSequence(); NSUndoManager *um = seqUndoManager();
    id tl = activeTimeline();
    return [NSString stringWithFormat:@"seq.undoHandler=%@ um=%@ tl.undoManager=%@ window.um=%@ canUndo=%d title=%@", [msg0(seq, "undoHandler") class], um, msg0(tl, "undoManager"), [[NSApp keyWindow] undoManager], um.canUndo, um.undoMenuItemTitle];
}
static NSString *c_undoableSet_impl(id s, SEL c, double lin, double t, NSString *role, int opts) {
    NSUndoManager *um = seqUndoManager(); id ch = busChannel(role);
    if (!um || !ch) return @"no undo manager or channel";
    id before = msg0(ch, "channelState");
    lin = rb_clampLin(lin); if (isnan(lin) || !isfinite(t)) { rb_log(@"c_undoableSet: non-finite input skipped"); return @"ERR non-finite level skipped"; }
    [um beginUndoGrouping];
    registerUndoRestore(um, role, before, @"Set Bus Level");
    ((void(*)(id,SEL,double,CMTime,unsigned))objc_msgSend)(ch, SEL_("setCurveDoubleValue:atTime:options:"), lin, CMTimeMakeWithSeconds(t, 24000), (unsigned)opts);
    [um endUndoGrouping];
    return [NSString stringWithFormat:@"%@ canUndo=%d title=%@", dumpKeys(ch), um.canUndo, um.undoMenuItemTitle];
}
static NSString *c_umState(id s, SEL c, NSString *role) {
    NSUndoManager *um = seqUndoManager();
    return [NSString stringWithFormat:@"canUndo=%d '%@' canRedo=%d '%@' %@", um.canUndo, um.undoMenuItemTitle, um.canRedo, um.redoMenuItemTitle, dumpKeys(busChannel(role))];
}
static NSString *c_umUndo(id s, SEL c) { NSUndoManager *um = seqUndoManager(); [um undo]; return @"undo done"; }
static NSString *c_umRedo(id s, SEL c) { NSUndoManager *um = seqUndoManager(); [um redo]; return @"redo done"; }
// Q5: save hidden stacks (re-archive the live stacks into the library store)
static NSString *rbm_saveRoot(id root);
static NSString *doSave(void) {
    id root = msg0(activeSequence(), "primaryObject");
    NSString *key = seqKeyOf(root);
    if (!key || !rbs_sync(key, activeSequence())) return @"ERR Cannot verify project start time";
    BOOL ok = [rbm_saveRoot(root) isEqual:@"saved"];
    return [NSString stringWithFormat:@"saved ok=%d %@", ok, key];
}
static NSString *c_save(id s, SEL c) { return onMain(doSave); }
static NSString *c_fileKeys(id s, SEL c, NSString *role) {      // read the plist fresh from disk and unarchive the stack
    id root = msg0(activeSequence(), "primaryObject");
    NSMutableDictionary *m = loadStoreFile(seqKeyOf(root));
    for (NSString *u in m) if ([m[u][@"name"] hasSuffix:role]) return dumpKeys(msg0(m[u][@"stack"], "audioLevelChannel"));
    return @"not in file";
}
// Q3 helpers: force the root stream to be rebuilt in place by re-requesting; (e) listed for experiments
static NSString *c_invalAll(id s, SEL c) {
    __block NSString *r = nil;
    dispatch_sync(dispatch_get_main_queue(), ^{
        id root = msg0(activeSequence(), "primaryObject");
        CMTimeRange *inf = dlsym(RTLD_DEFAULT, "kPC_CMTimeRangeInfinite");
        CMTimeRange rg = inf ? *inf : CMTimeRangeMake(kCMTimeZero, kCMTimePositiveInfinity);
        for (NSString *ty in @[@"audio"]) ((void(*)(id,SEL,CMTimeRange,id,id))objc_msgSend)(root, SEL_("invalidateSourceRange:forType:withUserInfo:"), rg, ty, nil);
        r = @"ok";
    });
    return r;
}

static NSString *c_setLevel(id s, SEL c, double lin, double t, NSString *role, int opts) MAINRET(c_setLevel_impl(s, c, lin, t, role, opts))
static NSString *c_rmKey(id s, SEL c, double t, NSString *role) MAINRET(c_rmKey_impl(s, c, t, role))
static NSString *c_restore(id s, SEL c, NSString *role) MAINRET(c_restore_impl(s, c, role))
static NSString *c_undoableSet(id s, SEL c, double lin, double t, NSString *role, int opts) MAINRET(c_undoableSet_impl(s, c, lin, t, role, opts))
static NSString *c_notify2(id s, SEL c, NSString *role, int mode, int kind) MAINRET(c_notify(s, c, role, mode, kind))
// edit-then-rebuild variants for Q3: set a key and in the same main-thread block post a notification
static NSString *c_setLevelN(id s, SEL c, double lin, double t, NSString *role, int opts, int mode) MAINRET((c_setLevel_impl(s, c, lin, t, role, opts), c_notify(s, c, role, mode, 0)))
static void installTestAccessors(Class meta) {
    class_replaceMethod(meta, SEL_("rb_enc:"), (IMP)c_enc, "@@:@");
    class_replaceMethod(meta, SEL_("rb_chinfo:"), (IMP)c_chinfo, "@@:@");
    class_replaceMethod(meta, SEL_("rb_keys:"), (IMP)c_keys, "@@:@");
    class_replaceMethod(meta, SEL_("rb_valAt:role:"), (IMP)c_val, "@@:d@");
    class_replaceMethod(meta, SEL_("rb_setLevel:atSeconds:role:options:"), (IMP)c_setLevel, "@@:dd@i");
    class_replaceMethod(meta, SEL_("rb_removeKeyAtSeconds:role:"), (IMP)c_rmKey, "@@:d@");
    class_replaceMethod(meta, SEL_("rb_snapshot:"), (IMP)c_snap, "@@:@");
    class_replaceMethod(meta, SEL_("rb_restore:"), (IMP)c_restore, "@@:@");
    class_replaceMethod(meta, SEL_("rb_notify:mode:kind:"), (IMP)c_notify2, "@@:@ii");
    class_replaceMethod(meta, SEL_("rb_setLevel:atSeconds:role:options:notify:"), (IMP)c_setLevelN, "@@:dd@ii");
    class_replaceMethod(meta, SEL_("rb_undoPath"), (IMP)c_undoPath, "@@:");
    class_replaceMethod(meta, SEL_("rb_undoableSetLevel:atSeconds:role:options:"), (IMP)c_undoableSet, "@@:dd@i");
    class_replaceMethod(meta, SEL_("rb_umState:"), (IMP)c_umState, "@@:@");
    class_replaceMethod(meta, SEL_("rb_umUndo"), (IMP)c_umUndo, "@@:");
    class_replaceMethod(meta, SEL_("rb_umRedo"), (IMP)c_umRedo, "@@:");
    class_replaceMethod(meta, SEL_("rb_save"), (IMP)c_save, "@@:");
    class_replaceMethod(meta, SEL_("rb_fileKeys:"), (IMP)c_fileKeys, "@@:@");
    class_replaceMethod(meta, SEL_("rb_invalAudio"), (IMP)c_invalAll, "@@:");
}

#include "RoleBusModel.m"
#include "RoleBusLaneView.m"
#include "RoleBusMixerView.m"
#include "RoleBusRolesIndex.m"
#include "RoleBusFxEdit.m"
#include "RoleBusPan.m"
#include "RoleBusAudit.m"
static BOOL gPollLog; static int gPollIdx; static long gPollN; static double gPollAcc[10], gPollMax[10];
static NSString *rbw_pollStat(id s, SEL c) { NSString *r = [NSString stringWithFormat:@"n=%ld heal/restore/subLane/reconcile/pollMixes/rblPoll/paintCurves/stPoll avg ms: %.2f %.2f %.2f %.2f %.2f %.2f %.2f %.2f | max: %.1f %.1f %.1f %.1f %.1f %.1f %.1f %.1f", gPollN, gPollAcc[0]/MAX(gPollN,1), gPollAcc[1]/MAX(gPollN,1), gPollAcc[2]/MAX(gPollN,1), gPollAcc[3]/MAX(gPollN,1), gPollAcc[4]/MAX(gPollN,1), gPollAcc[5]/MAX(gPollN,1), gPollAcc[6]/MAX(gPollN,1), gPollAcc[7]/MAX(gPollN,1), gPollMax[0], gPollMax[1], gPollMax[2], gPollMax[3], gPollMax[4], gPollMax[5], gPollMax[6], gPollMax[7]]; gPollN = 0; memset(gPollAcc, 0, sizeof gPollAcc); memset(gPollMax, 0, sizeof gPollMax); return r; }
static void rbw_pollLog(id s, SEL c, BOOL on) { gPollLog = on; }
#include "RoleBusPerf.m"
#include "RoleBusStart.m"
#include "RoleBusRoleMix.m"
#include "RoleBusGuard.m"
#include "RoleBusTrace.m"
#include "RoleBusTint.m"
#include "RoleBusOrder.m"
#include "RoleBusNative.m"
#include "RoleBusMenu.m"
#include "RoleBusRoleGuard.m"
#include "RoleBusSubMix.m"
#include "RoleBusOrderFix.m"
#include "RoleBusColor.m"
#include "RoleBusMinimize.m"
#include "RoleBusFocus.m"
#include "RoleBusStyle.m"
#include "RoleBusUI.m"
#include "RoleBusSingle.m"
#include "RoleBusBypass.m"
#include "RoleBusDup.m"
#include "RoleBusDrop.m"
#include "RoleBusOverlay.m"
#include "RoleBusGraphGuard.m"
#include "RoleBusHover.m"

// gWantMeters: true while a view that shows meters is on screen (mixer pane, a Roles-index accessory, a role lane) -> engine builds a child per audio role
static void rb_restoreMixerSoon(void) {     // restore the mixer pane the way the user left it (NSUserDefaults RBMixerWanted, default ON)
    if (![[NSUserDefaults standardUserDefaults] boolForKey:@"RBMixerRestore"]) return;      // v562 (Brian): the pane starts CLOSED at launch; open it from Splices > Role Bus > Show Role Mixer. Defaults RBMixerRestore = YES brings back "reopen as left".
    id w = [[NSUserDefaults standardUserDefaults] objectForKey:@"RBMixerWanted"]; if (w && ![w boolValue]) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ if (gEnabled) @try { [[RBMixerCtl shared] setMixerOn:YES]; rb_log(@"mixer pane restored"); } @catch (id e) {} });
}
static void rb_sweepWhileOff(void); static void rb_restoreOnOpen(void);
static void rb_startWantPoll(void) {
    static NSTimer *t; if (t) return;
    t = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *tm) {
        if (gRBNBusy || gSwitchBusy || gOwnEdit) return; // no re-entry from a nested host run loop
        @try {
            BOOL want = gEnabled && ([[RBMixerCtl shared] mixerOn] || (rbRowFaderOn() && [[RBRoleCtl shared] all].count > 0) || [RBLane shownRoles].count > 0);
            if (want != gWantMeters) { gWantMeters = want; rb_log(@"wantMeters=%d", want); if (rbm_root()) rbm_rebuild(); }
            static BOOL idleWas; BOOL idle = gEnabled && rb_idleHere(); if (idle != idleWas) { idleWas = idle; rb_log(@"poll: %@", idle ? @"idle (Native Mix project or inside a compound clip)" : @"active again"); }
            if (idle) rbRefreshChangedMix(rbm_root());
            if (gEnabled && !idle) { id r0 = rbm_root(); if (r0) (void)rbs_sync(seqKeyOf(r0), activeSequence()); rbRefreshChangedMix(r0);
#define RBT(call) { double t0_ = CACurrentMediaTime(); call; if (gPollLog) { double d_ = (CACurrentMediaTime() - t0_) * 1000; gPollAcc[gPollIdx] += d_; if (d_ > gPollMax[gPollIdx]) gPollMax[gPollIdx] = d_; } gPollIdx++; }
                gPollIdx = 0; RBT(rbrg_healIfNeeded()) RBT(rb_restoreOnOpen()) RBT(rbo_subLanePoll()) RBT(rbrm_reconcile()) RBT(rbsm_reconcile()) RBT(rbg_pollMixes()) RBT(rbl_poll()) RBT(rbc_paintCurves()) RBT(rbst_poll()) rbsw_poll(); gPollN++; } else if (!gEnabled) rb_sweepWhileOff(); rbmn_syncButton(); rbg_lateInstall();   // v162: notices a changed start timecode
        } @catch (id e) {}
    }];
}
static void rb_boot(void);
// Entry for SpliceKit's plugin loader. The constructor below boots as soon as the dylib is mapped (hand-loaded test builds only call dlopen); rb_boot runs once whichever comes first.
__attribute__((visibility("default"))) void SpliceKitPlugin_init(void *api) { rb_boot(); }
__attribute__((constructor)) static void rb_init(void) { rb_boot(); }
// v628 (2026-11-28): log thrown Objective-C exceptions (name, reason, top of stack) to ~/Library/Logs/RolesBasedMixer/rb.log, at most 50 per session.
// FCP aborts on some caught exceptions (FFApplicationHandleExceptionThatShouldNotBeIgnored) without saying why; this records it.
static objc_exception_preprocessor gRBPrevExPre; static int gRBExLogged;
static id rb_exPre(id ex) {
    @try {
        if (gRBExLogged < 200 && [ex isKindOfClass:[NSException class]] && ![[(NSException *)ex reason] hasPrefix:@"layout constraints are not satisfiable"]) { gRBExLogged++;
            NSArray *cs = [NSThread callStackSymbols]; NSMutableString *st = [NSMutableString string];
            for (NSUInteger i = 1; i < cs.count && i < 22; i++) [st appendFormat:@"\n      %@", cs[i]];
            rb_log(@"EXCEPTION %@: %@ (main=%d)%@", [(NSException *)ex name], [(NSException *)ex reason], [NSThread isMainThread], st); }
    } @catch (id x) {}
    return gRBPrevExPre ? gRBPrevExPre(ex) : ex;
}
static void rb_boot(void) {
    static BOOL booted; if (booted) return;
    // 2026-12-17: only one copy may run (e.g. the standalone plugin AND the copy built with SpliceKit). Process-wide marker:
    // the first copy to boot wins, a later copy logs and stays off (no hooks, no menu).
    { Dl_info di; const char *me = dladdr((const void *)&rb_boot, &di) && di.dli_fname ? di.dli_fname : "?";
      const char *other = getenv("ROLEBUS_LOADED_FROM");
      if (other && strcmp(other, me) != 0) { booted = YES; rb_log(@"another copy is already running (%s); this copy (%s) stays off", other, me); return; }
      setenv("ROLEBUS_LOADED_FROM", me, 1); }
    if (!gSilQ) { gSilQ = dispatch_queue_create("rb.silence", DISPATCH_QUEUE_SERIAL); dispatch_async(gSilQ, ^{ rb_makeSilence(); }); }
    { static BOOL exInst; if (!exInst) { exInst = YES; gRBPrevExPre = objc_setExceptionPreprocessor(rb_exPre); } }      // set only after the hooks are in: an early return (Flexo not ready) lets SpliceKitPlugin_init retry
    { id e = [[NSUserDefaults standardUserDefaults] objectForKey:@"RBEnabled"]; gEnabled = e ? [e boolValue] : YES; }   // "Role Bus Enabled" menu item
    gWave = YES;       // role mix clips draw their role waveform (was set by hand after every load)
    Class c = objc_getClass("FFAnchoredSequenceAudioSource");
    Method ma = c ? class_getInstanceMethod(c, SEL_("_adjustAudioStreamOptions:")) : NULL;
    Method mn = c ? class_getInstanceMethod(c, SEL_("newStream:options:")) : NULL;
    if (!ma || !mn) { rb_log(@"class or methods missing"); return; }
    if (!resolveSyms() || !makeMixClass()) { rb_log(@"setup failed, not hooking"); return; }
    gStore = [NSMutableDictionary dictionary]; gStartRec = [NSMutableDictionary dictionary];
    gSilenceIDs = [NSMutableSet set];
    Method mr = class_getInstanceMethod(objc_getClass("FFLibrary"), SEL_("referencesExistForMediaIdentifier:excludingThisLibraryItem:"));
    if (mr) { gOrigRefsExist = (BOOL(*)(id,SEL,id,id))method_getImplementation(mr); method_setImplementation(mr, (IMP)rb_refsExist); rb_log(@"media hook installed (%s)", method_getTypeEncoding(mr)); }
    else rb_log(@"media hook NOT installed: the trash alert can appear on Hide");
    Class meta = object_getClass(c);
#ifdef ROLEBUS_TEST_ACCESSORS
    installTestAccessors(meta);
#endif
    rbm_install(meta);
    int rbxFlags = 0;
#ifdef ROLEBUS_TEST_ACCESSORS
    if ([[NSUserDefaults standardUserDefaults] boolForKey:@"RBAllowTestFlags"]) { NSString *fs = [NSString stringWithContentsOfFile:@"/tmp/rbx.flags" encoding:NSUTF8StringEncoding error:nil]; rbxFlags = fs.intValue; }
#endif
    gRBXFlags = rbxFlags; rb_log(@"install flags=%d", rbxFlags);
    if (!(rbxFlags & 1)) rbl2_install(meta);
    if (!(rbxFlags & 2)) rbx_install(meta);
    rbs_install(meta); rbf_install(meta); rbn_install(meta); rbq_install(meta); rbw_install(meta);
    rbrm_register(meta); rbo_installSub(meta); rbo_installTestHelpers(meta); rbsm_register(meta); rbl_register(meta); rbc_register(meta); rbmn_register(meta); rbui_register(meta); rbby_register(meta); rbst_register(meta); rbrg_register(meta); rbrg_install(); rbg_install(meta); rbtint_install(); rbo_install(meta); rbdup_install(meta); rbn_register(meta);
    rbov_installC(); gg_install();
#ifdef ROLEBUS_TEST_ACCESSORS
    class_replaceMethod(meta, SEL_("rb_s_roles"), (IMP)c_roles, "@@:");
    class_replaceMethod(meta, SEL_("rb_s_items:sub:"), (IMP)c_subItems, "@@:@i");
    class_replaceMethod(meta, SEL_("rb_s_fxids:"), (IMP)c_fxids, "@@:@");
    class_replaceMethod(meta, SEL_("rb_s_updMenus"), (IMP)c_updMenus, "@@:");
    class_replaceMethod(meta, SEL_("rb_s_dlg:"), (IMP)c_dlg, "@@:@");
    class_replaceMethod(meta, SEL_("rb_s_open:duration:"), (IMP)c_openProj, "@@:@d");
    class_replaceMethod(meta, SEL_("rb_c_show"), (IMP)c_show, "@@:");
    class_replaceMethod(meta, SEL_("rb_c_hide"), (IMP)c_hide, "@@:");
    class_replaceMethod(meta, SEL_("rb_c_status"), (IMP)c_status, "@@:");
    class_replaceMethod(meta, SEL_("rb_show"), (IMP)c_show, "@@:");
    class_replaceMethod(meta, SEL_("rb_hide"), (IMP)c_hide, "@@:");
    class_replaceMethod(meta, SEL_("rb_toggle"), (IMP)c_toggle, "@@:");
    class_replaceMethod(meta, SEL_("rb_status"), (IMP)c_status, "@@:");
    class_replaceMethod(meta, SEL_("rb_setEnabled:"), (IMP)c_setEnabled, "v@:B");
    class_replaceMethod(meta, SEL_("rb_setMeter:"), (IMP)c_setMeter, "v@:B");
    class_replaceMethod(meta, SEL_("rb_setLogAll:"), (IMP)c_setLogAll, "v@:B");
    class_replaceMethod(meta, SEL_("rb_setNoPlayCopy:"), (IMP)c_setNoPlayCopy, "v@:B");
    class_replaceMethod(meta, SEL_("rb_busSrc"), (IMP)c_busSrc, "@@:");
    class_replaceMethod(meta, SEL_("rb_setNoOwnerFix:"), (IMP)c_setNoOwnerFix, "v@:B");
    class_replaceMethod(meta, SEL_("rb_setMasterBus:"), (IMP)c_setMasterBus, "v@:B");
    class_replaceMethod(meta, SEL_("rb_setAllMeters:"), (IMP)c_setAllMeters, "v@:B");
    class_replaceMethod(meta, SEL_("rb_setIgnoreStacks:"), (IMP)c_setIgnoreStacks, "v@:B");
    rbd_registerTestAccessors(meta); ov_registerTestAccessors(meta); gg_registerTestAccessors(meta); rbh_registerTestAccessors(meta); rbst_registerTestAccessors(meta); rbsw_registerTestAccessors(meta);
#endif
    gOrigAdjust = (void *(*)(id, SEL, id))method_getImplementation(ma);
    method_setImplementation(ma, (IMP)rb_adjust);
    Method mw = class_getInstanceMethod(c, SEL_("newStreamForRenderWithOptions:"));
    if (mw) { gOrigRender = (void *(*)(id, SEL, id))method_getImplementation(mw); method_setImplementation(mw, (IMP)rb_render); }
    Method mpw = class_getInstanceMethod(objc_getClass("FFAudioWaveformGenerator"), SEL_("peaksDataForSkimmable:synchronously:hiRes:isFullyValid:"));
    if (mpw && !gOrigPkWhole) { gOrigPkWhole = (id(*)(id,SEL,id,BOOL,BOOL,BOOL *))method_getImplementation(mpw); method_setImplementation(mpw, (IMP)rb_pkWhole); }
#ifdef ROLEBUS_TEST_ACCESSORS
    class_replaceMethod(meta, SEL_("rb_setWave:"), (IMP)c_setWave, "v@:B");
    class_replaceMethod(meta, SEL_("rb_refreshWave"), (IMP)c_refreshWave, "v@:");
#endif
    Method mm = class_getInstanceMethod(objc_getClass("FFAnchoredCollection"), SEL_("audioMD5:"));
    if (mm) { gOrigMD5 = (RBMD5(*)(id,SEL,int))method_getImplementation(mm); method_setImplementation(mm, (IMP)rb_audioMD5); }
    gOrigNew = (void *(*)(id, SEL, void *, id))method_getImplementation(mn);
    method_setImplementation(mn, (IMP)rb_newStream);
    dispatch_async(dispatch_get_main_queue(), ^{ installMenu(); installWaveObserver(); rb_startWantPoll(); rb_restoreMixerSoon(); });
    booted = YES;
    rb_log(@"RoleBus loaded: hooks installed, mix class %@, Role Bus %@ (SpliceKit 4.1.0-build-3)", gMixClass, kRBPluginVersion);
}
