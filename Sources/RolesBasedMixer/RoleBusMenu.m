// Splices > Roles Based Mixer
// Items: Show/Hide Role Mixes (ctrl-opt-B), Show/Hide Role Mixer, [x] Role Bus Enabled (NSUserDefaults RBEnabled, default ON).
static NSString *doToggleUser(void);
static BOOL rbfm_masterOnly(void); static int rbfm_put(NSDictionary *m);
static void menuAction(id self, SEL _cmd, id sender) { onMain(doToggleUser); }
static void menuClips(id self, SEL _cmd, id sender) {
    id root = rbm_root();
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gEnabled && root && root == rbm_root() && !rb_idleHere() && rbui_mixesOn()) rbui_setHideClips(!rbui_hideClipsRaw());
    });
}
static void menuShowClipsPref(id self, SEL _cmd, id sender) { BOOL v = !rbui_showClipsOnShow(); [[NSUserDefaults standardUserDefaults] setBool:v forKey:@"RBShowClipsOnShow"]; rb_log(@"menu: Show Clips with Role Mixes=%d", v); }
static void menuMasterRight(id self, SEL _cmd, id sender) {      // v617: Master strip on the right of the role strips (remembered)
    BOOL v = !rbx_masterRight(); [[NSUserDefaults standardUserDefaults] setBool:v forKey:kRBXMasterRightKey]; rb_log(@"menu: Master Strip on Right=%d", v);
    RBMixerView *mv = gRBXMixView; [mv layoutAll]; mv.needsDisplay = YES; }
// 2026-12-13: Vertical Layout menu item removed (Brian); the mixer header's View menu still switches Beside / Below the Viewer.
// Resolve Help relative to the loaded framework, even when Final Cut was renamed.
static void menuHelp(id self, SEL _cmd, NSMenuItem *sender) {
    BOOL hardware = sender.tag == 1;
    NSBundle *framework = [NSBundle bundleForClass:RBMixerCtl.class];
    NSURL *manual = [framework URLForResource:hardware ? @"hardware" : @"index" withExtension:@"html"
                                 subdirectory:@"RolesBasedMixer/manual"];
    if (manual && [[NSWorkspace sharedWorkspace] openURL:manual]) return;
    rb_log(@"Roles Based Mixer manual unavailable at %@", framework.resourceURL);
    NSString *url = [@"https://github.com/latenitefilms/SpliceKit/tree/main/Sources/RolesBasedMixer#"
                     stringByAppendingString:hardware ? @"hardware-faders" : @"readme"];
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:url]];
}
static void menuStyle(id self, SEL _cmd, NSMenuItem *sender) { BOOL single = sender.tag == 1; dispatch_async(dispatch_get_main_queue(), ^{ rbsw_setStyle(single); }); }      // 2026-11-30: Mixing Style (RoleBusSingle.m)
static void menuNative(id self, SEL _cmd, id sender) { rbn_menuAction(); }
static BOOL menuValidate(id self, SEL _cmd, NSMenuItem *item) {
    SEL a = item.action;
    if (a == SEL_("rbNative:")) return gEnabled && !gRBNBusy && !rb_idleHere() && rbm_root() != nil;
    if (a == SEL_("rbStyle:")) { item.state = (item.tag == 1) == rbsw_on() ? NSControlStateValueOn : NSControlStateValueOff; return YES; }
    if (a == SEL_("rbHelp:")) return YES;
    if (a == SEL_("rbMasterRight:")) { item.state = rbx_masterRight() ? NSControlStateValueOn : NSControlStateValueOff; return YES; }
    if (a == SEL_("rbShowClipsPref:") && rbsw_on()) { item.state = NSControlStateValueOn; return NO; }      // Marcus Mode never hides the clips on Show
    if (a == SEL_("rbShowClipsPref:")) { item.state = rbui_showClipsOnShow() ? NSControlStateValueOn : NSControlStateValueOff; return YES; }
    if (a == SEL_("rbClips:")) { item.title = rbui_hideClips() ? @"Show Clips" : @"Hide Clips"; return gEnabled && rbui_mixesOn(); }
    if (a == SEL_("rbEnable:")) { item.state = gEnabled ? NSControlStateValueOn : NSControlStateValueOff; return YES; }
    if (a == SEL_("rbxToggle:")) { item.title = [[RBMixerCtl shared] mixerOn] || [[RBMixerCtl shared] wanted] ? @"Hide Role Mixer" : @"Show Role Mixer"; return gEnabled; }
    if (!gEnabled) { item.title = @"Show Role Mixes"; return NO; }
    id root = msg0(activeSequence(), "primaryObject");
    item.title = rbui_mixTitle(NO);      // 2026-11-30: "Hide Subrole Mixes" in the subrole view, like the Roles-index button
    return root && !gRBNBusy && !rb_idleHere();
}
// ---- Role Bus Enabled (v268): OFF = mixes leave the timeline (like Hide, undo registration off), playback and export dry at once; ON = they come back ----
static NSString *const kShownWhenOff = @"RBShownWhenOff";        // NSUserDefaults array of project keys whose mixes were shown when the switch went off
static void rb_quiet(void (^blk)(void)) {
    NSUndoManager *um = seqUndoManager();
    // An opening project may not have an undo manager yet. Defer bookkeeping
    // instead of inserting it into a user's next undo group.
    if (!um || um.isUndoing || um.isRedoing) return;
    BOOL was = gOwnEdit, disable = um.isUndoRegistrationEnabled;
    if (disable) [um disableUndoRegistration];
    gOwnEdit = YES;
    @try { blk(); }
    @catch (id e) { rb_log(@"quiet exception %@", e); }
    @finally { gOwnEdit = was; if (disable) [um enableUndoRegistration]; }
}
static void rb_flagShown(NSString *key, BOOL on) {
    if (!key) return; NSMutableArray *a = [[[NSUserDefaults standardUserDefaults] arrayForKey:kShownWhenOff] mutableCopy] ?: [NSMutableArray array];
    if (on && ![a containsObject:key]) [a addObject:key]; if (!on) [a removeObject:key];
    [[NSUserDefaults standardUserDefaults] setObject:a forKey:kShownWhenOff];
}
static BOOL rb_flagged(NSString *key) { return key && [[[NSUserDefaults standardUserDefaults] arrayForKey:kShownWhenOff] containsObject:key]; }
static BOOL rbln_restore(void);
static BOOL gSwitchBusy;
static __weak id gRestoredRoot;
static NSString *gRestoreKey;
static NSString *rb_switchKey(id root) {
    if (!root || ![NSThread isMainThread] || gRBNBusy || gEnforcing || gOwnEdit || gSwitchBusy) return nil;
    id seq = activeSequence();
    if (root != msg0(seq, "primaryObject") || msg0(root, "sequence") != seq || !bool0(seq, "isProject")) return nil;
    NSString *key = rbdup_storeFile(seq); // no export-copy fallback or timecode edits
    return key.length && !rbIsNative(key) ? key : nil;
}
static BOOL rb_clearRecovery(NSString *key, BOOL manualHide, NSDictionary *baseline) {
    if (!key.length) return NO;
    NSMutableDictionary *file = rb_storeForUpdate(key, nil);
    if (!file || ![NSFileManager.defaultManager fileExistsAtPath:key]) return NO;
    if (!manualHide && !rb_sameShow(rbm_root(), baseline, file)) return NO;
    if (file[kOffRecovery] || manualHide) {
        if (manualHide) {
            gRestoreKey = nil;
            NSMutableDictionary *focus = [file[@"focus"] mutableCopy] ?: [NSMutableDictionary dictionary];
            focus[@"restorePending"] = @YES;
            file[@"focus"] = focus;
        }
        [file removeObjectForKey:kOffRecovery];
        [file removeObjectForKey:kVerifyAnchors];
        if (!rb_saveUpdate(key, file)) return NO;
    }
    if (rb_flagged(key)) rb_flagShown(key, NO);
    return YES;
}
// A manual Hide never requests that the switch show the clips again.
// It can still leave work for a lane manager that was loading at Hide.
static BOOL rbfm_finishPending(id root, BOOL beforeShow);
static void rb_retryPresentation(id root) {
    gSwitchBusy = YES;
    @try { rb_quiet(^{ rbfm_finishPending(root, NO); }); }
    @finally { gSwitchBusy = NO; }
}
static void rb_hideIfShown(id root) {
    NSString *key = rb_switchKey(root);
    if (!key || gEnabled) return;
    gRestoreKey = nil;
    NSArray *clips = scanBusClips(root);
    if (!clips) return;
    if (!clips.count) {
        // The previous removal may have finished asynchronously, or thrown
        // after removing the last clip. Finish that transaction only.
        NSDictionary *file = [NSDictionary dictionaryWithContentsOfFile:key];
        if ([file[@"focus"][@"restorePending"] boolValue]) { rb_retryPresentation(root); return; }
        if (rb_flagged(key) || !file[kOffRecovery]) return;
    }
    gSwitchBusy = YES;
    @try {
        rb_quiet(^{
            if (rbm_root() != root || ![rbdup_storeFile(activeSequence()) isEqual:key]) return;
            if (clips.count) {
                NSString *result = rb_hideClips(clips, YES);
                rb_log(@"off: %@", result);
            }
            NSArray *left = scanBusClips(root);
            if (!left || left.count || rbm_root() != root || ![rbdup_storeFile(activeSequence()) isEqual:key]) return;
            NSDictionary *file = [NSDictionary dictionaryWithContentsOfFile:key];
            if (!file[kOffRecovery]) return;
            NSDictionary *focus = file[@"focus"];
            if ((focus[@"lanesBefore"] || focus[@"focusBefore"] || focus[@"before"]) &&
                (!rbl2_laneMgr() || !rbo_audioFolder())) return; // presentation still loading
            rbui_resetOnHide();
            if (!rbln_restore() || !rbfm_onHide(root) || rbm_root() != root ||
                ![rbdup_storeFile(activeSequence()) isEqual:key]) return;
            rb_flagShown(key, YES);
        });
    } @finally { gSwitchBusy = NO; }
}
static void rb_sweepWhileOff(void) {
    // Never latch the first scan. Media and anchored items may arrive after
    // the project ID, and a later edit or undo may bring clips back.
    if (!gEnabled) rb_hideIfShown(rbm_root());
}
static BOOL rb_restorePending(id root) {
    NSString *key = rbdup_storeFile(msg0(root, "sequence"));
    return !key || rb_showBlocked(root) || rb_flagged(key) || [NSDictionary dictionaryWithContentsOfFile:key][kOffRecovery];
}
static void rb_restoreIfFlagged(id root) {
    NSString *key = rb_switchKey(root);
    if (!gEnabled || !key || (root == gRestoredRoot && [gRestoreKey isEqual:key])) return;
    NSDictionary *file = [NSDictionary dictionaryWithContentsOfFile:key];
    NSArray *pending = file[kOffRecovery];
    if (!pending && !rb_flagged(key)) {
        if ([file[@"focus"][@"restorePending"] boolValue]) { rb_retryPresentation(root); return; }
        if (file || ![[NSFileManager defaultManager] fileExistsAtPath:key]) { gRestoreKey = key; gRestoredRoot = root; }
        return;
    }
    if (!file || [file[@"native"] boolValue] || (pending && ![pending isKindOfClass:[NSArray class]])) return;
    if (![msg0(root, "containedItems") count] || ![msg0(msg0(activeSequence(), "library"), "mainRoles") count]) return;
    if (!rbs_sync(key, activeSequence())) return;
    NSDictionary *saved = savedBusses(seqKeyOf(root), seqNameOf(root));
    if (!saved.count) return;
    NSDictionary *current = [NSDictionary dictionaryWithContentsOfFile:key];
    if (!current || !rb_cacheMatches(key, current)) return;
    NSDictionary *baseline = rb_showBaseline(key, current);
    for (NSString *uid in pending) if (!saved[uid][@"stack"]) return;
    NSDictionary *live = rb_liveByKey(scanBusClips(root));
    if (!live || rb_showBlocked(root) || !rb_verifyRestored([NSDictionary dictionaryWithContentsOfFile:key], live, saved)) return;
    // User edits while off can change the role set. Keep dormant busses saved.
    // Check every currently applicable role and subrole, even on a partial retry.
    NSMutableSet *expected = [NSMutableSet setWithObject:kMasterUID];
    for (NSDictionary *role in rbm_roleList(root)) [expected addObject:role[@"uuid"]];
    NSDictionary *subs = subRoleMap(root);
    if (!subs) return;
    [expected addObjectsFromArray:subs.allKeys];
    if (![msg0(root, "roles") count]) return;
    gSwitchBusy = YES;
    @try {
        rb_quiet(^{
            if (rbm_root() != root || ![rbdup_storeFile(activeSequence()) isEqual:key]) return;
            if (!live.count && !rb_flagged(key) && file[@"focus"] && (!rbln_restore() || !rbfm_onHide(root))) return;
            if (![expected isSubsetOfSet:[NSSet setWithArray:live.allKeys]]) {
                // Persist the difference between an independent survivor and a
                // newly restored anchor before the host can partially commit.
                NSMutableDictionary *journal = rb_storeForUpdate(key, nil);
                if (!journal || !rb_cacheMatches(key, journal) || !rb_sameShow(root, baseline, journal)) return;
                NSMutableSet *verify = [NSMutableSet setWithArray:journal[kVerifyAnchors] ?: @[]];
                for (NSString *uid in expected) if (!live[uid] && saved[uid]) [verify addObject:uid];
                journal[kVerifyAnchors] = verify.allObjects;
                if (!journal[kOffRecovery]) journal[kOffRecovery] = verify.allObjects;
                if (!rb_saveUpdate(key, journal)) return;
                NSString *result = live.count ? doShow() : doShowUser();
                rb_log(@"on: %@", result);
                gRBGen++;
                rbRefreshLiveMix();
            }
            if (rbm_root() != root || ![rbdup_storeFile(activeSequence()) isEqual:key]) return;
            NSDictionary *after = rb_liveByKey(scanBusClips(root));
            if (!after || [gUnconfirmedShows containsObject:root] || objc_getAssociatedObject(root, &rbConfirmedAnchors) ||
                !rb_verifyRestored([NSDictionary dictionaryWithContentsOfFile:key], after, saved) ||
                ![expected isSubsetOfSet:[NSSet setWithArray:after.allKeys]]) return;
            if (rb_clearRecovery(key, NO, baseline)) { gRestoreKey = key; gRestoredRoot = root; }
        });
    } @finally { gSwitchBusy = NO; }
}
static void rb_restoreOnOpen(void) { rb_restoreIfFlagged(rbm_root()); }
static void rb_forceRebuild(void) {            // known rebuild: seek +0.05 s while playing; stopped: nudge the playhead so the next play builds a fresh root stream
    @try { if (rbm_root() && !rbm_rebuild()) rb_log(@"rebuild: stopped, next play builds a fresh stream"); } @catch (id e) {}
}
static void rbui_onEnabledChanged(BOOL on); static void rbmn_syncButton(void);
static __weak NSButton *gRBTBButton;
static id gRBMenuTarget;
static NSMenuItem *mc_menuItem(void);
static void mc_connect(void);
static void menuEnable(id self, SEL _cmd, id sender) {
    if (gRBNBusy || gSwitchBusy || gOwnEdit) {
        gRBTBButton.state = gEnabled ? NSControlStateValueOn : NSControlStateValueOff;
        NSBeep();
        return;
    }
    BOOL v = !gEnabled; [[NSUserDefaults standardUserDefaults] setBool:v forKey:@"RBEnabled"];
    rb_log(@"menu: Role Bus Enabled=%d", v);
    if (!v) @try { rbx_beforeHide(); rbx_linkClose(@"Role Bus off"); }
        @catch (id e) { rb_log(@"off: editor cleanup exception %@", e); }
    rbSetEngineEnabled(v);
    mc_connect();
    gRBTBButton.state = v ? NSControlStateValueOn : NSControlStateValueOff;
    gRBGen++;
    gRestoreKey = nil;
    rbl2_enabledChanged(v); rbx_enabledChanged(v);
    @try {
        if (v) rb_restoreOnOpen(); else rb_sweepWhileOff();
        rbRefreshLiveMix();
    } @catch (id e) { rb_log(@"switch: project not ready, will retry: %@", e); }
    rbui_onEnabledChanged(v);
    @try { rbmn_syncButton(); } @catch (id e) {}
    rb_forceRebuild();
}
static void menuMixer(id self, SEL _cmd, id sender) {
    if (!gEnabled) return;
    [[RBMixerCtl shared] setMixerOn:![[RBMixerCtl shared] mixerOn] && ![[RBMixerCtl shared] wanted]];
}
static NSString *const kRBTBTip = @"Turn off to bypass the mixer and save and hide shown mixes. Turn on to restore them as projects open.";
static void rb_buildMenu(NSMenu *host) {
    static id target; static Class tc;
    if (!tc) { NSString *cn = rb_uniq(@"RBMenuTarget");
        tc = objc_allocateClassPair([NSObject class], cn.UTF8String, 0);
        class_addMethod(tc, SEL_("rbToggle:"), (IMP)menuAction, "v@:@"); class_addMethod(tc, SEL_("rbClips:"), (IMP)menuClips, "v@:@"); class_addMethod(tc, SEL_("rbxToggle:"), (IMP)menuMixer, "v@:@"); class_addMethod(tc, SEL_("rbEnable:"), (IMP)menuEnable, "v@:@"); class_addMethod(tc, SEL_("rbShowClipsPref:"), (IMP)menuShowClipsPref, "v@:@"); class_addMethod(tc, SEL_("rbMasterRight:"), (IMP)menuMasterRight, "v@:@"); class_addMethod(tc, SEL_("rbHelp:"), (IMP)menuHelp, "v@:@"); class_addMethod(tc, SEL_("rbStyle:"), (IMP)menuStyle, "v@:@"); class_addMethod(tc, SEL_("rbNative:"), (IMP)menuNative, "v@:@");
        class_addMethod(tc, @selector(validateMenuItem:), (IMP)menuValidate, "B@:@"); objc_registerClassPair(tc); target = [tc new]; }
    gRBMenuTarget = target;
    NSMenu *sub = [[NSMenu alloc] initWithTitle:@"Roles Based Mixer"]; sub.autoenablesItems = YES;
    NSMenuItem *i1 = [[NSMenuItem alloc] initWithTitle:@"Show Role Mixes" action:SEL_("rbToggle:") keyEquivalent:@"b"]; i1.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagOption; i1.target = target; [sub addItem:i1];
    NSMenuItem *i1b = [[NSMenuItem alloc] initWithTitle:@"Hide Clips" action:SEL_("rbClips:") keyEquivalent:@""]; i1b.target = target; [sub addItem:i1b];
    NSMenuItem *i2 = [[NSMenuItem alloc] initWithTitle:@"Show Role Mixer" action:SEL_("rbxToggle:") keyEquivalent:@"8"]; i2.keyEquivalentModifierMask = NSEventModifierFlagCommand; i2.target = target; [sub addItem:i2];
    // 2026-12-13 (Brian): "Master Strip on Right" removed from the Splices menu; the mixer header's View menu still has Master left/right.
    static id sRBCmd8;      /* 2026-11-22 (Brian): Command-8 opens/closes the Role Mixer pane when enabled. Caught before FCP's own Command-8 (Audio Enhancements). */
    if (!sRBCmd8) sRBCmd8 = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *ev) {
        if (!gEnabled) return ev;
        @try { NSEventModifierFlags m = ev.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagShift | NSEventModifierFlagOption | NSEventModifierFlagControl);
            if (m == NSEventModifierFlagCommand && !ev.isARepeat && [ev.charactersIgnoringModifiers isEqualToString:@"8"]) { rb_log(@"menu: Command-8 -> Role Mixer"); dispatch_async(dispatch_get_main_queue(), ^{ menuMixer(nil, NULL, nil); }); return nil; } } @catch (id e) {}
        return ev; }];
    { NSMenu *sm = [[NSMenu alloc] initWithTitle:@"Mixing Style"]; sm.autoenablesItems = YES;
        NSMenuItem *s0 = [[NSMenuItem alloc] initWithTitle:@"Parakeet Mode" action:SEL_("rbStyle:") keyEquivalent:@""]; s0.tag = 0; s0.target = target; s0.toolTip = @"Role mixes follow Focus like any clip. Option-click on Show Role Mixes switches between the role mixes and the subrole mixes."; [sm addItem:s0];
        NSMenuItem *s1 = [[NSMenuItem alloc] initWithTitle:@"Marcus Mode" action:SEL_("rbStyle:") keyEquivalent:@""]; s1.tag = 1; s1.target = target; s1.toolTip = @"Role mixes always stay full height above their clips; Focus opens a role's clips. Subrole mixes are turned on per subrole in the Roles list, or all at once with Option-click."; [sm addItem:s1];
        NSMenuItem *st = [[NSMenuItem alloc] initWithTitle:@"Mixing Style" action:nil keyEquivalent:@""]; st.submenu = sm; [sub addItem:[NSMenuItem separatorItem]]; [sub addItem:st]; }
    [sub addItem:mc_menuItem()];
    if (rbExtrasOn()) { [sub addItem:[NSMenuItem separatorItem]];
    NSMenuItem *p1 = [[NSMenuItem alloc] initWithTitle:@"Show Clips with Role Mixes" action:SEL_("rbShowClipsPref:") keyEquivalent:@""]; p1.target = target; p1.toolTip = @"On: Show Role Mixes keeps the clips in the timeline. Off: it shows the mixes only."; [sub addItem:p1]; }
    [sub addItem:[NSMenuItem separatorItem]];
    NSMenuItem *i3 = [[NSMenuItem alloc] initWithTitle:@"Roles Based Mixer Enabled" action:SEL_("rbEnable:") keyEquivalent:@""]; i3.target = target; i3.toolTip = kRBTBTip; [sub addItem:i3];
    { NSMenuItem *nv = [[NSMenuItem alloc] initWithTitle:@"Convert to Native Mix…" action:SEL_("rbNative:") keyEquivalent:@""]; nv.target = target; nv.toolTip = @"Transfers the mix to compound clip components in a duplicate project. Check the conversion report and listen to the copy before sharing."; [sub addItem:[NSMenuItem separatorItem]]; [sub addItem:nv]; }
    [sub addItem:[NSMenuItem separatorItem]];
    NSMenuItem *ih = [[NSMenuItem alloc] initWithTitle:@"Roles Based Mixer Help" action:SEL_("rbHelp:") keyEquivalent:@""]; ih.target = target; ih.toolTip = @"Opens the Roles Based Mixer manual."; [sub addItem:ih];
    NSMenuItem *setup = [[NSMenuItem alloc] initWithTitle:@"CommandPost Setup Help" action:SEL_("rbHelp:") keyEquivalent:@""];
    setup.tag = 1; setup.target = target; [sub addItem:setup];
    NSMenuItem *top = [[NSMenuItem alloc] initWithTitle:sub.title action:nil keyEquivalent:@""];
    top.submenu = sub;
    [host addItem:top];
}

// Share SpliceKit's toolbar delegate and insertion pass. Keep the existing
// identifier so saved workspaces can reuse their button after an upgrade.
NSToolbarItemIdentifier const SpliceKitRolesBasedMixerToolbarID = @"RoleBusMixerItemID";

static void rbtb_wire(NSButton *button) {
    button.target = gRBMenuTarget;
    button.action = SEL_("rbEnable:");
    button.toolTip = kRBTBTip;
    button.state = gEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    gRBTBButton = button;
}

NSToolbarItem *SpliceKit_rolesBasedMixerToolbarItem(void) {
    if (!gRBMenuTarget) return nil;
    NSImage *icon = [NSImage imageWithSystemSymbolName:@"slider.vertical.3" accessibilityDescription:@"Roles Based Mixer"];
    icon = [icon imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPointSize:13 weight:NSFontWeightMedium]];
    NSButton *button = [[NSButton alloc] initWithFrame:NSMakeRect(0, 0, 32, 25)];
    [button setButtonType:NSButtonTypePushOnPushOff];
    button.bezelStyle = NSBezelStyleTexturedRounded;
    button.image = icon;
    button.alternateImage = icon;
    button.imagePosition = NSImageOnly;
    rbtb_wire(button);
    NSToolbarItem *item = [[NSToolbarItem alloc] initWithItemIdentifier:SpliceKitRolesBasedMixerToolbarID];
    item.label = item.paletteLabel = @"Roles Based Mixer";
    item.toolTip = kRBTBTip;
    item.view = button;
    return item;
}

void SpliceKit_updateRolesBasedMixerToolbar(NSToolbar *toolbar, NSToolbarItemIdentifier afterItem) {
    id pref = [[NSUserDefaults standardUserDefaults] objectForKey:@"RBMixerToolbarButton"];
    BOOL insert = gRBMenuTarget && (!pref || [pref boolValue]);
    for (NSInteger i = (NSInteger)toolbar.items.count - 1; i >= 0; i--) {
        NSToolbarItem *item = toolbar.items[i];
        if (![item.itemIdentifier isEqual:SpliceKitRolesBasedMixerToolbarID]) continue;
        if (insert && [item.view isKindOfClass:NSButton.class]) {
            rbtb_wire((NSButton *)item.view);
            insert = NO;
        } else {
            [toolbar removeItemAtIndex:i];
        }
    }
    if (!insert) return;
    for (NSUInteger i = 0; i < toolbar.items.count; i++) {
        if ([toolbar.items[i].itemIdentifier isEqual:afterItem]) {
            [toolbar insertItemWithItemIdentifier:SpliceKitRolesBasedMixerToolbarID atIndex:i + 1];
            break;
        }
    }
}
