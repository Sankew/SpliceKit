// Capture the mixer's actual packet lists without touching any system ports.
#import <CoreMIDI/CoreMIDI.h>
static NSMutableArray<NSData *> *surfaceOutput;
static OSStatus captureMIDISend(MIDIPortRef port, MIDIEndpointRef dest, const MIDIPacketList *list) {
    const MIDIPacket *packet = list->packet;
    for (UInt32 i = 0; i < list->numPackets; i++) {
        [surfaceOutput addObject:[NSData dataWithBytes:packet->data length:packet->length]];
        packet = MIDIPacketNext(packet);
    }
    return noErr;
}
#define MIDISend captureMIDISend
#include "Host.h"
#undef MIDISend

// Each failing case names the checks that refused it, innermost first.
#define RB_TEST_STR2(x) #x
#define RB_TEST_STR(x) RB_TEST_STR2(x)
static const char *gFailedAt[4];
static int gFailedCount;
#undef FAILED // CFPlugInCOM.h, pulled in by CoreMIDI
#define FAILED ({ if (gFailedCount < 4) gFailedAt[gFailedCount] = __FILE_NAME__ ":" RB_TEST_STR(__LINE__); gFailedCount++; NO; })

static int total, failures;
static void test(const char *name, BOOL (^body)(void)) {
    @autoreleasepool {
        total++;
        prefs = [NSMutableDictionary dictionary];
        gEnabled = YES; gOwnEdit = NO; gRBNBusy = NO; gEnforcing = NO;
        gStore = [NSMutableDictionary dictionary]; gStartRec = [NSMutableDictionary dictionary];
        gSilenceIDs = [NSMutableSet setWithObject:@"silence"];
        gSMExpandedAt = 0; gSWOn = 0;
        host = nil;
        BOOL ok = NO;
        NSString *thrown = nil;
        gFailedCount = 0;
        @try { ok = body(); }
        @catch (NSException *e) { thrown = e.reason ?: e.name; fprintf(stderr, "%s: %s\n", name, thrown.UTF8String); }
        if (!ok) failures++;
        printf("%s %d - %s\n", ok ? "ok" : "not ok", total, name);
        if (ok) return;
        if (thrown) printf("# threw: %s\n", thrown.UTF8String);
        else if (!gFailedCount) printf("# the final check was false\n");
        else {
            printf("# refused at");
            for (int i = 0; i < gFailedCount && i < 4; i++) printf("%s %s", i ? "," : "", gFailedAt[i]);
            printf("%s\n", gFailedCount > 4 ? ", ..." : "");
        }
    }
}

static void switchTests(void) {
    test("Single Window Option-switch reports a refused write and leaves the shown layout alone", ^BOOL{
        gSWOn = 1; project(YES); host.focus = 2;
        if (![NSFileManager.defaultManager createDirectoryAtPath:storeFile() withIntermediateDirectories:YES attributes:nil error:nil]) return FAILED;
        NSString *result = doShowSubsOnlyUser();
        BOOL directory = NO;
        return [result hasPrefix:@"Layout switch refused"] && !host.expanded && !host.allAudioLanes &&
            host.focus == 2 && intact(0.5) && [NSFileManager.defaultManager fileExistsAtPath:storeFile() isDirectory:&directory] && directory;
    });
    test("Single Window Option-switch distinguishes a saved partial layout from both successful directions", ^BOOL{
        gSWOn = 1; project(YES); host.focus = 2;
        rbui_state(storeFile())[@"swHidden"] = @[@"dialogue"];
        if (!rbui_save(storeFile())) return FAILED;
        host.rejectComponents = YES;
        if (![doShowSubsOnlyUser() hasPrefix:@"Settings saved"] || host.expanded ||
            ![file()[@"ui"][@"swShown"] containsObject:@"alice"]) return FAILED;
        host.rejectComponents = NO;
        if (![doShowSubsOnlyUser() isEqual:@"subrole mixes on"] || !host.expanded || !host.allAudioLanes ||
            ![file()[@"ui"][@"swShown"] containsObject:@"alice"] || !rbsw_subVisible(rbm_root(), @"alice")) return FAILED;
        return [doShowSubsOnlyUser() isEqual:@"subrole mixes off"] && !host.expanded &&
            !file()[@"ui"][@"swShown"] && [file()[@"ui"][@"swHidden"] containsObject:@"dialogue"] &&
            host.focus == 2 && intact(0.5);
    });
    test("two incomplete expanded lane reads cannot capture Show and the arrived child restores exactly", ^BOOL{
        project(YES); doHideUser();
        host.expanded = YES; host.focus = 2; host.delayChild = YES;
        for (int i = 0; i < 2; ++i)
            if ([doShowUser() hasPrefix:@"shown:"] || countMixes() || host.anchorCalls || host.focus != 2) return FAILED;
        host.delayChild = NO;
        host.childLane = [FixtureProject new]; host.childLane.laneUID = @"alice";
        host.childLane.allAudioLanes = YES; host.childLane.focus = 1;
        if (![doShowUser() hasPrefix:@"shown:"] || !intact(0.5) ||
            ![file()[@"focus"][@"focusBefore"][@"alice"] isEqual:@1]) return FAILED;
        host.childLane.allAudioLanes = NO; host.childLane.focus = 0;
        doHideUser();
        return !countMixes() && host.expanded && host.focus == 2 && host.childLane.allAudioLanes &&
            host.childLane.focus == 1 && !file()[@"focus"][@"restorePending"];
    });
    test("a genuinely collapsed Dialogue lane can still Show and Hide with no child rows", ^BOOL{
        project(YES); doHideUser();
        host.expanded = NO; host.delayChild = YES;
        if (![doShowUser() hasPrefix:@"shown:"] || !intact(0.5)) return FAILED;
        doHideUser();
        return !countMixes() && !host.expanded && !file()[@"focus"][@"restorePending"];
    });
    test("a nested connection sets the full fitted duration and start through extension and shortening", ^BOOL{
        project(YES); host.start = CMTimeMake(3600, 1);
        if (![doHideUser() hasPrefix:@"hidden"]) return FAILED;
        FFAnchoredClip *spine = host.primaryObject.containedItems.firstObject;
        FFAnchoredClip *parent = makeClip(@"Connected", @"alice", 1), *tail = makeClip(@"Tail", @"alice", 1);
        FixtureAnnotation *marker = [FixtureAnnotation new];
        parent.actualAnchoredLane = 1; tail.actualAnchoredLane = -1;
        parent.clippedRange = CMTimeRangeMake(CMTimeMake(9, 1), CMTimeMake(3, 1));
        tail.clippedRange = CMTimeRangeMake(CMTimeMake(11, 1), CMTimeMake(4, 1));
        marker.clippedRange = CMTimeRangeMake(CMTimeMake(90000, 1), CMTimeMake(1, 1));
        spine.anchoredItems = @[parent, marker]; parent.anchoredItems = @[tail];
        if (marker.assetRefs.count || ![rb_usage(rbm_root())[@"alice"] isEqual:@"dialogue"]) return FAILED;
        if (![doShowUser() hasPrefix:@"shown:"] || !intact(0.5)) return FAILED;
        for (int length = 15; length >= 10; length -= 5) {
            if (length == 10) { spine.anchoredItems = @[]; if (!rbg_extendInPlace(rbm_root())) return FAILED; }
            if (host.primaryObject.anchoredItems.count != 3 || !intact(0.5)) return FAILED;
            for (FFAnchoredClip *clip in host.primaryObject.anchoredItems)
                if (!rb_clipFits(clip, rbm_root(), CMTimeMake(length, 1)) ||
                    CMTimeCompare(clip.clippedRangeInGlobalSpace.start, host.start)) return FAILED;
        }
        return YES;
    });
    test("a role-less media leaf on lane zero still blocks Show even when the duration is clear", ^BOOL{
        project(YES);
        if (![doHideUser() hasPrefix:@"hidden"]) return FAILED;
        FFAnchoredClip *spine = host.primaryObject.containedItems.firstObject;
        FFAnchoredClip *unknown = makeClip(@"Marker", nil, 1);
        unknown.mediaIdentifier = @"recording";
        unknown.fileURL = [NSURL fileURLWithPath:@"/Rushes/unassigned.wav"];
        spine.anchoredItems = @[unknown];
        NSDictionary *saved = file()[@"busses"];
        if (!unknown.assetRefs.count || rb_usage(rbm_root()) || CMTimeCompare(rb_projectEnd(rbm_root()), CMTimeMake(10, 1)) ||
            [doShowUser() hasPrefix:@"shown:"] || host.anchorCalls || ![saved isEqual:file()[@"busses"]]) return FAILED;
        spine.anchoredItems = @[[FixtureAnnotation new]]; ++gRBGen;
        return [doShowUser() hasPrefix:@"shown:"] && intact(0.5);
    });
    test("a throwing lane, invalid connected extent or nested tail beyond two hours refuses Show", ^BOOL{
        project(YES); doHideUser();
        FFAnchoredClip *spine = host.primaryObject.containedItems.firstObject;
        FFAnchoredClip *child = makeClip(@"Child", @"alice", 1), *tail = makeClip(@"Tail", @"alice", 1);
        spine.clippedRange = CMTimeRangeMake(kCMTimeZero, CMTimeMake(7199, 1));
        child.actualAnchoredLane = -1; tail.actualAnchoredLane = 1;
        child.clippedRange = CMTimeRangeMake(CMTimeMake(7197, 1), CMTimeMake(2, 1));
        spine.anchoredItems = @[child]; child.anchoredItems = @[tail];
        NSDictionary *saved = file()[@"busses"];
        for (int i = 0; i < 3; ++i) {
            tail.throwLane = i == 0;
            tail.clippedRange = i == 1 ? kCMTimeRangeInvalid :
                CMTimeRangeMake(CMTimeMake(7198, 1), CMTimeMake(i == 0 ? 1 : 3, 1));
            if ([doShowUser() hasPrefix:@"shown:"] || host.anchorCalls || ![saved isEqual:file()[@"busses"]]) return FAILED;
        }
        tail.clippedRange = CMTimeRangeMake(CMTimeMake(7198, 1), CMTimeMake(2, 1));
        return [doShowUser() hasPrefix:@"shown:"] && intact(0.5) && rb_clipFits(host.primaryObject.anchoredItems[0], rbm_root(), CMTimeMake(7200, 1));
    });
    test("Show fits the actual two hour source, shorter edits and the automatic in-place repair", ^BOOL{
        project(YES); doHideUser();
        FFAnchoredClip *content = host.primaryObject.containedItems.firstObject;
        content.clippedRange = CMTimeRangeMake(kCMTimeZero, CMTimeMake(7050, 1));
        if (![doShowUser() hasPrefix:@"shown:"] || !intact(0.5)) return FAILED;
        for (id clip in host.primaryObject.anchoredItems)
            if (!rb_clipFits(clip, rbm_root(), CMTimeMake(7050, 1))) return FAILED;
        content.clippedRange = CMTimeRangeMake(kCMTimeZero, CMTimeMake(7200, 1));
        if (!rbg_extendInPlace(rbm_root())) return FAILED;
        doHideUser();
        content.clippedRange = CMTimeRangeMake(kCMTimeZero, CMTimeMake(181, 60));
        if (![doShowUser() hasPrefix:@"shown:"] || !intact(0.5)) return FAILED;
        for (id clip in host.primaryObject.anchoredItems)
            if (!rb_clipFits(clip, rbm_root(), CMTimeMake(181, 60))) return FAILED;
        return YES;
    });
    test("an overlong project and an ignored range setter never anchor a wrong-length template", ^BOOL{
        project(YES);
        for (FFAnchoredClip *clip in host.primaryObject.anchoredItems) clip.refuseRange = YES;
        doHideUser();
        NSDictionary *saved = file()[@"busses"];
        FFAnchoredClip *content = host.primaryObject.containedItems.firstObject;
        for (NSNumber *length in @[@7201, @5]) {
            content.clippedRange = CMTimeRangeMake(kCMTimeZero, CMTimeMake(length.intValue, 1));
            if ([doShowUser() hasPrefix:@"shown:"] || host.anchorCalls || countMixes() ||
                ![saved isEqual:file()[@"busses"]]) return FAILED;
        }
        return saved.count == 3;
    });
    test("actionEnd changing only a mix range blocks confirmation after Show", ^BOOL{
        project(YES); doHideUser();
        host.afterSave = ^{
            host.primaryObject.anchoredItems.lastObject.clippedRange = CMTimeRangeMake(kCMTimeZero, CMTimeMake(9, 1));
        };
        NSString *r = doShowUser(); host.afterSave = nil;
        return ![r hasPrefix:@"shown:"] && countMixes() == 3 && rb_showBlocked(rbm_root()) &&
            [file()[@"busses"] count] == 3;
    });
    test("Show needs a complete persisted baseline before touching focused expanded lanes", ^BOOL{
        project(YES); doHideUser();
        host.focus = 2; host.expanded = YES; host.allAudioLanes = NO;
        host.missingManager = YES;
        if ([doShowUser() hasPrefix:@"shown"] || countMixes() || !host.expanded || host.allAudioLanes) return FAILED;
        host.missingManager = NO;
        __block BOOL conflicted = NO;
        host.readingFocus = ^{
            if (conflicted) return;
            NSMutableDictionary *next = [file() mutableCopy];
            next[@"focus"] = @{@"newer":@YES};
            conflicted = [next writeToFile:storeFile() atomically:YES];
        };
        NSString *r = doShowUser(); host.readingFocus = nil;
        if (!conflicted || [r hasPrefix:@"shown"] || countMixes() || !host.expanded ||
            host.focus != 2 || host.allAudioLanes || ![file()[@"focus"][@"newer"] boolValue]) return FAILED;
        if (![doShowUser() hasPrefix:@"shown:"] || !intact(0.5)) return FAILED;
        host.focus = 0; host.expanded = NO; doHideUser();
        return host.expanded && host.focus == 2 && !host.allAudioLanes && !countMixes();
    });
    test("a late UID blocks recovery while a confirmed deleted role can retire", ^BOOL{
        project(NO);
        NSDictionary *pending = @{@"restorePending":@YES, @"lanesBefore":@{@"alice":@3}, @"focusBefore":@{@"alice":@2}};
        if (!rbfm_write(rbm_root(), @{}, pending) || rbfm_finishPending(rbm_root(), YES)) return FAILED;
        NSDictionary *removed = @{@"restorePending":@YES, @"lanesBefore":@{@"gone":@3}, @"focusBefore":@{@"gone":@2}};
        if (!rbfm_write(rbm_root(), pending, removed)) return FAILED;
        return rbfm_finishPending(rbm_root(), YES) && !file()[@"focus"][@"restorePending"] &&
               !file()[@"focus"][@"lanesBefore"] && !file()[@"focus"][@"focusBefore"];
    });
    test("a deleted role retires while another main role has no subroles at all", ^BOOL{
        project(NO); host.nilForNoSubroles = YES;
        NSDictionary *removed = @{@"restorePending":@YES, @"focusBefore":@{@"gone":@2}};
        return rbfm_write(rbm_root(), @{}, removed) && rbfm_finishPending(rbm_root(), YES) &&
            !file()[@"focus"][@"restorePending"] && !file()[@"focus"][@"focusBefore"];
    });
    test("Single Window Option-Show follows the original project and requires a committed edit", ^BOOL{
        gSWOn = 1;
        FixtureProject *other = project(YES);
        other.expanded = NO; other.focus = 2;
        rbui_state(storeFile())[@"swHidden"] = @[@"dialogue"];
        if (!rbui_save(storeFile())) return FAILED;
        NSDictionary *otherState = file();
        FixtureProject *source = project(YES); doHideUser();
        source.afterSave = ^{ host = other; };
        NSString *switched = doShowSubsOnlyUser();
        if (host != other || [switched hasPrefix:@"shown"] || ![otherState isEqual:file()] ||
            other.expanded || other.focus != 2 || !intact(0.5)) return FAILED;
        project(YES); doHideUser();
        rbui_state(storeFile())[@"swHidden"] = @[@"dialogue"];
        if (!rbui_save(storeFile())) return FAILED;
        NSDictionary *before = file()[@"ui"];
        host.rejectSave = YES;
        if ([doShowSubsOnlyUser() hasPrefix:@"shown"] || ![before isEqual:file()[@"ui"]] || host.expanded) return FAILED;
        project(YES); doHideUser();
        return [doShowSubsOnlyUser() hasPrefix:@"shown:"] && intact(0.5) &&
            [file()[@"ui"][@"swShown"] containsObject:@"alice"];
    });
    test("Splices and the toolbar share the same mixer switch", ^BOOL{
        NSMenu *splices = [[NSMenu alloc] initWithTitle:@"Splices"];
        rb_buildMenu(splices);
        NSMenu *mixer = [splices itemWithTitle:@"Roles Based Mixer"].submenu;
        NSMenuItem *enabled = [mixer itemWithTitle:@"Roles Based Mixer Enabled"];
        NSToolbarItem *item = SpliceKit_rolesBasedMixerToolbarItem();
        NSButton *button = (NSButton *)item.view;
        if (!enabled.target || button.target != enabled.target || button.action != enabled.action ||
            ![item.itemIdentifier isEqual:@"RoleBusMixerItemID"] || button.state != NSControlStateValueOn ||
            ![mixer itemWithTitle:@"Show Role Mixes"] || ![mixer itemWithTitle:@"Show Role Mixer"] ||
            ![mixer itemWithTitle:@"Roles Based Mixer Help"] || ![mixer itemWithTitle:@"Control Surface"].submenu ||
            [mixer itemWithTitle:@"CommandPost Setup Help"].tag != 1) return FAILED;
        toggle();
        return button.state == NSControlStateValueOff && !rb_enabledAtLaunch();
    });
    test("the built-in mixer defaults on and respects an earlier toolbar choice", ^BOOL{
        if (!rb_enabledAtLaunch()) return FAILED;
        prefs[@"RBEnabled"] = @NO;
        return !rb_enabledAtLaunch();
    });
    test("a disabled standalone mixer stays off until the user turns it on", ^BOOL{
        prefs[@"SpliceKitPlugin.com.innerparakeet.rolebus.disabled"] = @YES;
        prefs[@"RBEnabled"] = @YES;
        if (rb_enabledAtLaunch()) return FAILED;
        prefs[@"RBEnabled"] = @YES;
        return rb_enabledAtLaunch();
    });
    test("toolbar/menu off persists every bus before removal and restores without undo", ^BOOL{
        project(YES);
        toggle();
        if (gEnabled || !host.sawSnapshot || countMixes() || !rb_flagged(storeFile())) return FAILED;
        toggle();
        return gEnabled && intact(0.5) && !rb_flagged(storeFile()) && !file()[@"offRecovery"] &&
               !host.editsWithUndo && host.undoManager.undoRegistrationEnabled && !host.openEdits;
    });
    test("repeated toggles preserve gain, mute and the user's other clips", ^BOOL{
        project(YES);
        NSArray *spine = host.primaryObject.containedItems;
        for (int i = 0; i < 4; i++) {
            toggle(); rb_sweepWhileOff();
            if (countMixes()) return FAILED;
            toggle(); rb_restoreOnOpen();
            if (!intact(0.5)) return FAILED;
        }
        return host.primaryObject.containedItems == spine && !host.editsWithUndo && !host.selectionDeletes;
    });
    test("opening while off retries after a premature empty scan", ^BOOL{
        project(NO); gEnabled = NO; rb_sweepWhileOff();
        showFixture(0.5); rb_sweepWhileOff();
        return !countMixes() && rb_flagged(storeFile()) && !gEnabled;
    });
    test("an undo that returns clips to the same disabled project is swept again", ^BOOL{
        project(YES); gEnabled = NO; rb_sweepWhileOff();
        showFixture(0.7); rb_sweepWhileOff();
        gEnabled = YES; rb_restoreOnOpen();
        return host.removeCalls == 2 && intactLevels(0.7, 0.35);
    });
    test("failed save does not remove clips, flag completion or change focus", ^BOOL{
        project(YES);
        host.URL = [host.URL URLByAppendingPathComponent:@"missing"];
        host.focus = 2; toggle();
        return countMixes() == 3 && !rb_flagged(storeFile()) && !host.removeCalls && host.focus == 2;
    });
    test("a library becoming writable is retried without switching projects", ^BOOL{
        project(YES);
        host.URL = [host.URL URLByAppendingPathComponent:@"library"];
        toggle();
        [NSFileManager.defaultManager createDirectoryAtURL:host.URL withIntermediateDirectories:YES attributes:nil error:nil];
        rb_sweepWhileOff();
        return countMixes() == 0 && host.sawSnapshot && rb_flagged(storeFile());
    });
    test("archive failure leaves every clip untouched", ^BOOL{
        project(YES); host.primaryObject.anchoredItems.lastObject.badCopy = YES;
        toggle();
        return countMixes() == 3 && !host.removeCalls && !rb_flagged(storeFile());
    });
    test("unreadable store survives Hide and view-state writes", ^BOOL{
        project(YES);
        [NSFileManager.defaultManager createDirectoryAtPath:storeFile().stringByDeletingLastPathComponent
                               withIntermediateDirectories:YES attributes:nil error:nil];
        NSData *bytes = [@"broken plist" dataUsingEncoding:NSUTF8StringEncoding];
        [bytes writeToFile:storeFile() atomically:YES]; toggle(); rbui_save(storeFile());
        return countMixes() == 3 && !host.removeCalls && [[NSData dataWithContentsOfFile:storeFile()] isEqual:bytes];
    });
    test("missing role or duplicate identity cannot discard a bus", ^BOOL{
        project(YES);
        FFAnchoredClip *bad = makeClip(@"Mix", nil, 0.1);
        [host.primaryObject.anchoredItems addObject:bad]; toggle();
        if (countMixes() != 4) return FAILED;
        bad.roles = [NSSet setWithObject:host.roleMap[@"mix"]]; gRBGen++; rb_sweepWhileOff();
        return countMixes() == 4 && !host.removeCalls;
    });
    test("partial hide keeps retry data, never invokes selection Delete", ^BOOL{
        project(YES); host.removalLimit = 1; host.selectedItems = host.primaryObject.containedItems;
        toggle();
        return countMixes() == 2 && [file()[@"busses"] count] == 3 && [file()[@"offRecovery"] count] == 3 &&
               !rb_flagged(storeFile()) && !host.selectionDeletes && host.selectedItems == host.primaryObject.containedItems;
    });
    test("on after partial hide restores only missing clips and keeps live edits", ^BOOL{
        project(YES); host.removalLimit = 1; toggle();
        host.primaryObject.anchoredItems.firstObject.localAudioEffects.gain = 0.7;
        toggle();
        return intact(0.7) && !host.editsWithUndo && !file()[@"offRecovery"];
    });
    test("partial hide recovers after restart with no defaults or memory cache", ^BOOL{
        project(YES); host.removalLimit = 1; toggle();
        [gStore removeAllObjects]; [gStartRec removeAllObjects]; [prefs removeAllObjects];
        gEnabled = YES; rb_restoreOnOpen();
        return intact(0.5) && !file()[@"offRecovery"];
    });
    test("failed removal retries with edit and undo guards balanced", ^BOOL{
        project(YES); host.throwOnRemove = YES; toggle();
        if (gEnabled || gOwnEdit || !host.undoManager.undoRegistrationEnabled || rb_flagged(storeFile())) return FAILED;
        host.throwOnRemove = NO; rb_sweepWhileOff();
        return countMixes() == 0 && rb_flagged(storeFile()) && !host.editsWithUndo;
    });
    test("restore retries failed main anchors without duplicating existing clips", ^BOOL{
        project(YES); toggle(); host.rejectAnchor = kRoleMixName; toggle();
        if (countMixes() != 2 || !rb_flagged(storeFile())) return FAILED;
        host.rejectAnchor = nil; rb_restoreOnOpen(); rb_restoreOnOpen();
        return intact(0.5) && !rb_flagged(storeFile()) && !host.editsWithUndo;
    });
    test("a refused restore save keeps recovery through a delayed rollback", ^BOOL{
        project(YES); toggle(); host.rejectSave = YES; toggle();
        rb_restoreOnOpen();
        if (!rb_flagged(storeFile()) || !file()[@"offRecovery"] || host.openEdits) return FAILED;
        [host.primaryObject.anchoredItems removeAllObjects]; gRBGen++; host.rejectSave = NO;
        rb_restoreOnOpen();
        return intact(0.5) && !rb_flagged(storeFile()) && !host.editsWithUndo;
    });
    test("restore retries a missing subrole even when all mains succeeded", ^BOOL{
        project(YES); toggle(); host.rejectAnchor = kSubMixName; toggle();
        if (countMixes() != 2 || !rb_flagged(storeFile())) return FAILED;
        host.rejectAnchor = nil; rb_restoreOnOpen();
        return intact(0.5) && !rb_flagged(storeFile());
    });
    test("a confirmed main can be edited while its subrole waits for a retry", ^BOOL{
        project(YES); toggle(); host.rejectAnchor = kSubMixName; toggle();
        FFAnchoredClip *main = rbm_clipFor(rbm_root(), @"dialogue");
        if (!main || countMixes() != 2 || !file()[kOffRecovery]) return FAILED;
        main.localAudioEffects.gain = 0.7;
        host.rejectAnchor = nil; rb_restoreOnOpen();
        return intact(0.7) && !file()[kOffRecovery];
    });
    test("a missing dedicated role defers before tracking and lets confirmed siblings be edited", ^BOOL{
        project(YES); toggle(); host.hideDedicatedRole = YES; toggle();
        FFAnchoredClip *master = rbm_clipFor(rbm_root(), kMasterUID);
        if (!master || rbm_clipFor(rbm_root(), @"dialogue") || !file()[kOffRecovery] ||
            [file()[kVerifyAnchors] containsObject:kMasterUID] || ![file()[kVerifyAnchors] containsObject:@"dialogue"]) return FAILED;
        for (FFAnchoredClip *clip in host.primaryObject.anchoredItems) if ([clip.displayName isEqual:kRoleMixName]) return FAILED;
        master.localAudioEffects.gain = 0.65;
        host.hideDedicatedRole = NO; rb_restoreOnOpen(); rb_restoreOnOpen();
        if (file()[kOffRecovery] || master != rbm_clipFor(rbm_root(), kMasterUID) || countMixes() != 3) return FAILED;
        doHideUser();
        return !countMixes() && stackVolume(unarchive(file()[@"busses"][kMasterUID][@"stackData"])) == 0.65;
    });
    test("a journal outage at actionEnd keeps proof of a restored sibling through later edits", ^BOOL{
        project(YES); toggle();
        NSString *key = storeFile(), *backup = [key stringByAppendingString:@".offline"];
        NSFileManager *fm = NSFileManager.defaultManager;
        host.hideDedicatedRole = YES;
        __block BOOL unavailable = NO;
        host.afterSave = ^{
            if (!unavailable) unavailable = [fm moveItemAtPath:key toPath:backup error:nil] &&
                [fm createDirectoryAtPath:key withIntermediateDirectories:NO attributes:nil error:nil];
        };
        toggle(); host.afterSave = nil;
        FFAnchoredClip *master = rbm_clipFor(rbm_root(), kMasterUID);
        if (!unavailable || !master || !objc_getAssociatedObject(rbm_root(), &rbConfirmedAnchors) ||
            objc_getAssociatedObject(rbm_root(), &rbShowBaseline)) return FAILED;
        master.localAudioEffects.gain = 0.62;
        if (![fm removeItemAtPath:key error:nil] || ![fm moveItemAtPath:backup toPath:key error:nil]) return FAILED;
        host.hideDedicatedRole = NO;
        rb_restoreOnOpen(); rb_restoreOnOpen();
        return countMixes() == 3 && rbm_clipFor(rbm_root(), kMasterUID) == master &&
            master.localAudioEffects.gain == 0.62 && !file()[kOffRecovery] && !rb_flagged(key);
    });
    test("refused, incomplete and misdirected Show cannot authorize a dimmed control", ^BOOL{
        project(YES); doHideUser(); host.rejectSave = YES;
        if (rbx_ensureShown(@"dialogue", @"mute") || !countMixes() || rbx_setMuted(@"dialogue", YES)) return FAILED;
        project(YES); doHideUser(); host.rejectAnchor = kSubMixName;
        if (rbx_ensureShown(@"dialogue", @"mute") || countMixes() != 2) return FAILED;
        FixtureProject *other = project(YES);
        FixtureProject *source = project(YES); doHideUser();
        source.afterSave = ^{ host = other; };
        if (rbx_ensureShown(@"dialogue", @"mute") || host != other || !intact(0.5)) return FAILED;
        project(YES); doHideUser();
        return rbx_ensureShown(@"dialogue", @"mute") && rbx_setMuted(@"dialogue", YES) &&
            !clipOn(rbm_clipFor(rbm_root(), @"dialogue")) && !rbx_ensureShown(@"missing", @"mute");
    });
    test("controls reject ambiguous roles, marked clips and duplicate UIDs even with a warm lookup", ^BOOL{
        project(YES); doHideUser(); doShowUser();
        FFAnchoredClip *mix = rbm_clipFor(rbm_root(), @"dialogue");
        NSDictionary *saved = file()[@"busses"];
        if (!mix) return FAILED;
        mix.roles = [NSSet setWithObject:host.roleMap[@"alice"]];
        if (rbx_setMuted(@"dialogue", YES) || ![[RBBusModel setLevelDB:-12 forRole:@"dialogue"] hasPrefix:@"ERR"]) return FAILED;
        mix.roles = [NSSet setWithObject:host.roleMap[@"mix"]];
        mix.markers = @[@"note"];
        if (rbx_setMuted(@"dialogue", YES) || ![[RBBusModel setLevelDB:-12 forRole:@"dialogue"] hasPrefix:@"ERR"]) return FAILED;
        mix.markers = @[];
        FFAnchoredClip *other = makeClip(kRoleMixName, @"mix", 0.9);
        [host.primaryObject.anchoredItems addObject:other];
        if (rbx_setMuted(@"dialogue", YES) || ![[RBBusModel setLevelDB:-12 forRole:@"dialogue"] hasPrefix:@"ERR"] ||
            ![saved isEqual:file()[@"busses"]] || !clipOn(mix) || !clipOn(other) ||
            mix.localAudioEffects.gain != 0.5 || other.localAudioEffects.gain != 0.9) return FAILED;
        [host.primaryObject.anchoredItems removeObjectIdenticalTo:other];
        return rbx_setMuted(@"dialogue", YES) && !clipOn(mix);
    });
    test("failed role assignment rolls back only its own new clip", ^BOOL{
        project(YES); toggle(); host.rejectRole = @"mix"; toggle();
        if (countMixes() != 2 || !rb_flagged(storeFile())) return FAILED;
        host.rejectRole = nil; rb_restoreOnOpen();
        return intact(0.5) && !rb_flagged(storeFile());
    });
    test("missing undo manager keeps recovery pending for another attempt", ^BOOL{
        project(YES); toggle(); host.undoManager = nil; toggle();
        if (countMixes() || !rb_flagged(storeFile())) return FAILED;
        host.undoManager = [NSUndoManager new]; rb_restoreOnOpen();
        return intact(0.5) && !host.editsWithUndo;
    });
    test("rejected mute plus failed removal preserves the muted archive across retries", ^BOOL{
        project(YES); toggle();
        // Restore a hidden mute added after the enabled clip was archived.
        NSMutableDictionary *entry = rbm_entries(rbm_root(), NO)[@"dialogue"];
        entry[@"enabled"] = @NO;
        if (![rbm_saveNow() isEqual:@"saved"]) return FAILED;
        host.rejectToggle = YES; host.removalLimit = 0; toggle();
        if (!file()[@"offRecovery"] || countMixes() != 3 || !rb_flagged(storeFile())) return FAILED;
        [gUnconfirmedShows removeAllObjects]; [gStore removeAllObjects];
        rb_restoreOnOpen(); toggle();
        return file()[@"offRecovery"] && ![file()[@"busses"][@"dialogue"][@"enabled"] boolValue] &&
            host.primaryObject.anchoredItems.count == 3;
    });
    test("the group save must preserve the actual new stack", ^BOOL{
        project(YES); toggle(); host.loseLevelOnSave = YES; toggle();
        return countMixes() == 3 && file()[@"offRecovery"] && rb_flagged(storeFile());
    });
    test("a rejected subrole save has one recovery owner until delayed rollback", ^BOOL{
        project(YES); toggle(); host.rejectAnchor = kSubMixName; toggle();
        host.rejectAnchor = nil; host.rejectSave = YES;
        rbsm_reconcile();
        if (countMixes() != 2) return FAILED;
        rb_restoreOnOpen(); rb_restoreOnOpen();
        if (!file()[@"offRecovery"] || countMixes() != 3 || host.openEdits) return FAILED;
        [host.primaryObject.anchoredItems removeLastObject]; gRBGen++; host.rejectSave = NO;
        rb_restoreOnOpen();
        return !file()[@"offRecovery"] && intact(0.5);
    });
    test("unreadable mute or live stack never consumes the journal", ^BOOL{
        project(YES);
        FFAnchoredClip *sub = host.primaryObject.anchoredItems.lastObject;
        sub.throwPlayback = YES; toggle();
        if (host.removeCalls || !countMixes()) return FAILED;
        sub.throwPlayback = NO; host.removalLimit = 0; rb_sweepWhileOff();
        FixtureStack *stack = sub.localAudioEffects; sub.localAudioEffects = nil;
        toggle(); if (!file()[@"offRecovery"]) return FAILED;
        sub.localAudioEffects = stack; rb_restoreOnOpen();
        return !file()[@"offRecovery"] && intact(0.5);
    });
    test("explicit Hide during interrupted restore overrides the retry", ^BOOL{
        project(YES); toggle(); host.rejectAnchor = kRoleMixName; toggle();
        doHideUser(); host.rejectAnchor = nil; rb_restoreOnOpen();
        return !countMixes() && !rb_flagged(storeFile()) && !file()[@"offRecovery"];
    });
    test("already hidden projects and empty timelines stay hidden", ^BOOL{
        project(YES); doHideUser(); toggle(); toggle();
        if (countMixes() || rb_flagged(storeFile())) return FAILED;
        project(NO); host.primaryObject.containedItems = @[]; toggle(); toggle();
        return !countMixes() && !host.removeCalls && !file();
    });
    test("project switches keep same-name and same-ID libraries independent", ^BOOL{
        FixtureProject *a = project(YES); toggle();
        FixtureProject *b = project(NO); showFixture(0.75); rb_sweepWhileOff();
        if (countMixes()) return FAILED;
        toggle();
        if (!intactLevels(0.75, 0.375)) return FAILED;
        host = a; rb_restoreOnOpen(); if (!intact(0.5)) return FAILED;
        host = b; rb_restoreOnOpen(); return intactLevels(0.75, 0.375);
    });
    test("an explicit copy keeps the mix but leaves the source recovery journal behind", ^BOOL{
        project(YES); toggle();
        NSString *source = storeFile();
        NSDictionary *saved = file()[@"busses"];
        project(NO);
        if (file()) return FAILED;
        rbdup_copyFile(source, storeFile(), host);
        return saved.count == 3 && [saved isEqual:file()[@"busses"]] && !file()[@"offRecovery"];
    });
    test("copy retries never overwrite an edited destination or an unreadable file", ^BOOL{
        project(YES); toggle();
        NSString *source = storeFile();
        project(NO); showFixture(0.75); rb_sweepWhileOff();
        NSDictionary *saved = file();
        rbdup_copyFile(source, storeFile(), host);
        if (![saved isEqual:file()]) return FAILED;
        NSData *invalid = [@"invalid" dataUsingEncoding:NSUTF8StringEncoding];
        [invalid writeToFile:storeFile() atomically:YES];
        rbdup_copyFile(source, storeFile(), host);
        return [invalid isEqual:[NSData dataWithContentsOfFile:storeFile()]];
    });
    test("no host or undo manager defers cleanup", ^BOOL{
        toggle(); rb_sweepWhileOff(); project(YES); host.undoManager = nil; rb_sweepWhileOff();
        if (!intact(0.5) || host.removeCalls) return FAILED;
        host.undoManager = [NSUndoManager new]; rb_sweepWhileOff();
        return !countMixes() && !host.editsWithUndo;
    });
    test("a nested undo suppression survives off and on", ^BOOL{
        project(YES); [host.undoManager disableUndoRegistration]; toggle(); toggle();
        BOOL ok = !host.undoManager.undoRegistrationEnabled && !host.editsWithUndo && intact(0.5);
        [host.undoManager enableUndoRegistration]; return ok;
    });
    test("a compound, Native Mix or busy conversion is never swept", ^BOOL{
        project(YES); host.isProject = NO; gEnabled = NO; rb_sweepWhileOff();
        if (!intact(0.5)) return FAILED;
        host.isProject = YES; gRBNBusy = YES; rb_sweepWhileOff(); gRBNBusy = NO;
        if (!intact(0.5)) return FAILED;
        project(YES);
        [NSFileManager.defaultManager createDirectoryAtPath:storeFile().stringByDeletingLastPathComponent
                               withIntermediateDirectories:YES attributes:nil error:nil];
        [@{@"native": @YES, @"busses": @{}} writeToFile:storeFile() atomically:YES];
        rb_sweepWhileOff();
        return intact(0.5) && !rb_flagged(storeFile()) && !host.removeCalls;
    });
    test("off restores pre-Show lanes and extended focus, on remembers them again", ^BOOL{
        project(NO); host.focus = 2; host.expanded = YES;
        if (!rbfm_beforeShow()) return FAILED;
        showFixture(0.5); rbfm_onShow(rbm_root());
        host.focus = 0; host.expanded = NO; host.allAudioLanes = YES;
        toggle();
        if (host.allAudioLanes || !host.expanded || host.focus != 2) return FAILED;
        toggle();
        if (!host.allAudioLanes || host.expanded || !intact(0.5)) return FAILED;
        toggle();
        return !host.allAudioLanes && host.expanded && host.focus == 2;
    });
    test("empty lanes, ignored settings and thrown focus keep only pending fields", ^BOOL{
        project(NO); host.focus = 2; host.expanded = YES;
        if (!rbfm_beforeShow()) return FAILED;
        showFixture(0.5); rbfm_onShow(rbm_root());
        host.focus = 0; host.expanded = NO; host.allAudioLanes = YES; host.delayLanes = YES;
        toggle();
        if (!file()[@"focus"][@"focusBefore"] || !file()[@"focus"][@"lanesBefore"] || rb_flagged(storeFile())) return FAILED;
        host.delayLanes = NO; host.rejectComponents = YES; rb_sweepWhileOff();
        if (host.allAudioLanes || !file()[@"focus"][@"lanesBefore"] || rb_flagged(storeFile())) return FAILED;
        host.allAudioLanes = YES; // user changed a confirmed field
        host.rejectComponents = NO; host.throwFocus = YES; rb_sweepWhileOff();
        if (!host.allAudioLanes || !host.expanded || !file()[@"focus"][@"focusBefore"]) return FAILED;
        host.throwFocus = NO; host.rejectFocus = YES; rb_sweepWhileOff();
        if (rb_flagged(storeFile()) || !file()[@"focus"][@"focusBefore"]) return FAILED;
        host.rejectFocus = NO; rb_sweepWhileOff();
        return rb_flagged(storeFile()) && host.focus == 2 && host.allAudioLanes && host.expanded;
    });
    test("lane repair keeps the same edited object even if all re-anchors are refused", ^BOOL{
        project(YES); host.rejectAnchor = kRoleMixName;
        FFAnchoredClip *mix = host.primaryObject.anchoredItems[1];
        mix.actualAnchoredLane = -3; mix.localAudioEffects.gain = 0.81;
        NSArray *moves = @[@{@"clip":mix, @"key":@"dialogue", @"role":rbFirstRole(mix), @"top":@(-1)}];
        return rbl_moveInPlace(rbm_root(), moves) == 1 && mix.actualAnchoredLane == -1 &&
            host.sortCalls == 1 && !host.removeCalls && !host.anchorCalls && !host.openEdits &&
            host.primaryObject.anchoredItems[1] == mix && intactLevels(0.81, 0.25) && host.undoManager.undoRegistrationEnabled;
    });
    test("refused group, failed resolve, role drift and refused save leave the live lane and undo state intact", ^BOOL{
        project(YES);
        FFAnchoredClip *mix = host.primaryObject.anchoredItems[1]; mix.actualAnchoredLane = -3;
        mix.localAudioEffects.gain = 0.91;
        NSArray *moves = @[@{@"clip":mix, @"key":@"dialogue", @"role":rbFirstRole(mix), @"top":@(-1)}];
        [host.undoManager disableUndoRegistration];
        for (NSString *key in @[@"rejectBegin", @"rejectSort", @"throwSort", @"changeRoleOnSort", @"rejectSave"]) {
            [host setValue:@YES forKey:key];
            if (rbl_moveInPlace(rbm_root(), moves) || !intactLevels(0.91, 0.25) || host.openEdits ||
                host.anchorCalls || host.removeCalls || host.undoManager.undoRegistrationEnabled || gOFBusy || gOwnEdit ||
                mix.actualAnchoredLane != -3 || (host.lastSave && !host.rejectSave)) return FAILED;
            [host setValue:@NO forKey:key];
        }
        [host.undoManager enableUndoRegistration];
        host.undoManager = nil;
        return !rbl_moveInPlace(rbm_root(), moves) && host.sortCalls == 4 && !host.removeCalls;
    });
    test("manual Hide retries only refused fields before Show and the second Hide restores every field", ^BOOL{
        project(NO); host.focus = 2; host.expanded = YES;
        if (!rbfm_beforeShow()) return FAILED;
        showFixture(0.5); rbfm_onShow(rbm_root());
        host.focus = 0; host.expanded = NO; host.allAudioLanes = YES; host.rejectComponents = YES;
        doHideUser();
        NSDictionary *d = file()[@"focus"];
        if (countMixes() || host.allAudioLanes || ![d[@"restorePending"] boolValue] ||
            ![d[@"laneRetry"][@"dialogue"] isEqual:@1] || rb_flagged(storeFile())) return FAILED;
        host.allAudioLanes = YES; // a new user choice on a field that already succeeded
        if (![doShowUser() isEqual:kRBLayoutWaiting] || countMixes() || !host.allAudioLanes) return FAILED;
        host.rejectComponents = NO;
        doShowUser();
        d = file()[@"focus"];
        if (!intact(0.5) || d[@"laneRetry"] || d[@"restorePending"] ||
            ![d[@"lanesBefore"][@"dialogue"] isEqual:@3] || ![d[@"focusBefore"][@"dialogue"] isEqual:@2]) return FAILED;
        host.focus = 0; host.expanded = NO; host.allAudioLanes = NO;
        doHideUser();
        return !countMixes() && host.focus == 2 && host.expanded && host.allAudioLanes &&
            !file()[@"focus"][@"lanesBefore"] && !file()[@"focus"][@"restorePending"];
    });
    test("a delayed manual Hide survives Option-Show and retries focus without showing clips on reopen", ^BOOL{
        project(NO); host.focus = 2; host.expanded = YES;
        if (!rbfm_beforeShow()) return FAILED;
        showFixture(0.5); rbfm_onShow(rbm_root());
        rb_restoreOnOpen(); // prime the normal no-work cache
        host.focus = 0; host.expanded = NO; host.delayLanes = YES;
        doHideUser();
        if (![doShowSubsOnlyUser() isEqual:kRBLayoutWaiting] || countMixes()) return FAILED;
        host.delayLanes = NO; host.rejectFocus = YES;
        rb_restoreOnOpen();
        if (!host.expanded || file()[@"focus"][@"lanesBefore"] || !file()[@"focus"][@"focusBefore"]) return FAILED;
        host.expanded = NO; host.rejectFocus = NO; rb_restoreOnOpen(); rb_restoreOnOpen();
        if (host.focus != 2 || host.expanded || countMixes() || file()[@"focus"][@"restorePending"]) return FAILED;
        doShowUser(); if (!intact(0.5)) return FAILED;
        host.focus = 0; host.expanded = YES; doHideUser();
        return !countMixes() && host.focus == 2 && !host.expanded;
    });
    test("Undo that brings back second copies leaves the set that was already there", ^BOOL{
        project(YES); gSettledMixes = nil; showFixture(0.5);
        if (countMixes() != 6 || rb_routingClips(rbm_root())) return FAILED;
        rbg_enforceNow();
        if (!intact(0.5) || !rb_routingClips(rbm_root()) || host.undoManager.canUndo) return FAILED;
        showFixture(0.6); rbg_enforceNow();
        if (countMixes() != 6) return FAILED; // no evidence which one is current
        project(YES); rbg_noteSettled(rbm_root()); showFixture(0.6); rbg_enforceNow();
        return intact(0.5) && rb_routingClips(rbm_root());
    });
    test("a mix with an unreadable effect stack is no evidence for removing a second copy", ^BOOL{
        project(YES); gSettledMixes = nil;
        FFAnchoredClip *old = rb_routingClips(rbm_root())[@"alice"];
        [(FixtureStack *)old.localAudioEffects setNoState:YES];
        rbg_noteSettled(rbm_root());
        if (gSettledMixes.count) return FAILED;
        showFixture(0.6); rbg_enforceNow();
        return countMixes() == 6 && !host.removeCalls;
    });
    test("a settled mix that becomes unreadable preserves both copies until it recovers", ^BOOL{
        project(YES); rbg_noteSettled(rbm_root());
        FFAnchoredClip *old = rb_routingClips(rbm_root())[@"alice"];
        [(FixtureStack *)old.localAudioEffects setNoState:YES];
        showFixture(0.6); rbg_enforceNow();
        if (countMixes() != 6 || host.removeCalls) return FAILED;
        [(FixtureStack *)old.localAudioEffects setNoState:NO];
        rbg_enforceNow();
        return intact(0.5) && host.removeCalls == 1;
    });
    test("duplicate removal waits for the project undo manager and for undo and redo to finish", ^BOOL{
        project(YES); rbg_noteSettled(rbm_root()); showFixture(0.6);
        NSUndoManager *manager = host.undoManager;
        host.undoManager = nil;
        if (rbg_dropTwins(rbm_root()) || host.removeCalls) return FAILED;
        host.undoManager = manager;
        manager.groupsByEvent = NO;
        [manager beginUndoGrouping];
        [manager registerUndoWithTarget:host handler:^(id p) {
            rbg_dropTwins([p primaryObject]);
            [[p undoManager] registerUndoWithTarget:p handler:^(id q) {
                rbg_dropTwins([q primaryObject]);
            }];
        }];
        [manager endUndoGrouping];
        [manager undo];
        [manager redo];
        if (countMixes() != 6 || host.removeCalls) return FAILED;
        return rbg_dropTwins(rbm_root()) && intact(0.5) && !host.editsWithUndo && manager.undoRegistrationEnabled;
    });
    test("a missing child getter is unreadable while a nil answer is an empty list", ^BOOL{
        return !rb_children([NSObject new], "anchoredItems") && !rb_componentAnchorsSafe([NSObject new], NO) &&
            [rb_children([FFAnchoredClip new], "anchoredItems") isEqual:@[]];
    });
    test("an added audio unit may gain parameters, any other effect must arrive unchanged", ^BOOL{
        for (Class kind in @[FFAudioUnitEffect.class, FixtureEffect.class]) {
            BOOL unit = kind == FFAudioUnitEffect.class;
            FixtureEffect *(^make)(NSNumber *) = ^(NSNumber *value) {
                FixtureEffect *e = [kind new]; e.effectID = @"fx"; e.parameter = value; e.enabled = YES; return e;
            };
            libraryEffect = ^{ return make(@1); };
            for (NSNumber *preset in @[@NO, @YES]) for (NSNumber *fills in @[@NO, @YES]) {
                libraryPreset = nil;
                if (preset.boolValue) {
                    FixturePreset *bundle = [FixturePreset new];
                    bundle.userEffects = [FixtureStack new]; bundle.userEffects.effects = @[make(@2), make(@3)];
                    NSKeyedArchiver *a = [[NSKeyedArchiver alloc] initRequiringSecureCoding:NO];
                    [a encodeObject:bundle forKey:@"audioEffectsObjectBundle"];
                    libraryPreset = [NSURL fileURLWithPath:[NSHomeDirectory() stringByAppendingPathComponent:@"fx.effectsPreset"]];
                    [a.encodedData writeToURL:libraryPreset atomically:YES];
                }
                FixtureStack *stack = [FixtureStack new];
                stack.effects = @[make(@7)]; stack.fillsParameters = fills.boolValue;
                NSString *error = rbm_addEffect(stack, @"fx");
                libraryPreset = nil;
                if (stack.effects.count != (preset.boolValue ? 3 : 2) || !error != (unit || !fills.boolValue)) return FAILED;
            }
        }
        return YES;
    });
    test("same filename and Mix title cannot classify user media as silence", ^BOOL{
        project(NO);
        FFAnchoredClip *clip = makeClip(@"Mix", @"alice", 1);
        clip.mediaIdentifier = @"user-file";
        clip.fileURL = [host.URL URLByAppendingPathComponent:@"BusSilence.m4a"];
        [host.primaryObject.anchoredItems addObject:clip];
        toggle();
        return host.primaryObject.anchoredItems.count == 1 && !host.removeCalls;
    });
    test("legacy or reused silence IDs cannot hide a conflicting or unresolved source", ^BOOL{
        project(NO);
        FFAnchoredClip *clip = makeClip(@"Mix", @"mix", 1);
        clip.fileURL = [NSURL fileURLWithPath:@"/Rushes/BusSilence.m4a"];
        [host.primaryObject.anchoredItems addObject:clip];
        toggle();
        clip.fileURL = nil; rb_sweepWhileOff();
        if (host.removeCalls || file()) return FAILED;
        clip.fileURL = [NSURL fileURLWithPath:silenceFile()]; rb_sweepWhileOff();
        return host.removeCalls == 1 && host.primaryObject.anchoredItems.count == 0;
    });
    test("mixed assets, unresolved references and connected user edits survive off", ^BOOL{
        project(NO);
        FFAnchoredClip *mix = makeClip(@"Mix", @"mix", 1);
        FFAnchoredClip *real = host.primaryObject.containedItems.firstObject;
        [host.primaryObject.anchoredItems addObject:mix];
        mix.sources = @[mix, real]; mix.refs = @[mix, real];
        toggle(); noteMedia(mix);
        if ([gSilenceIDs containsObject:real.mediaIdentifier]) return FAILED;
        mix.sources = nil; rb_sweepWhileOff();
        mix.refs = nil; mix.anchoredItems = @[real]; rb_sweepWhileOff();
        mix.anchoredItems = @[]; mix.containedItems = @[real]; rb_sweepWhileOff();
        mix.containedItems = @[]; mix.roles = real.roles; rb_sweepWhileOff();
        return !host.removeCalls && host.primaryObject.anchoredItems.firstObject == mix;
    });
    test("a collection must contain only the template component with no independent attachments", ^BOOL{
        project(NO);
        FFAnchoredCollection *mix = [FFAnchoredCollection new];
        FFAnchoredClip *silent = makeClip(@"Mix", @"mix", 1);
        FFAnchoredClip *real = host.primaryObject.containedItems.firstObject;
        mix.sequence = host; mix.displayName = @"Mix"; mix.roles = silent.roles; mix.localAudioEffects = silent.localAudioEffects;
        mix.mediaIdentifier = silent.mediaIdentifier; mix.fileURL = silent.fileURL; mix.isPlaybackEnabled = YES;
        mix.anchoredItems = @[]; mix.containedItems = @[real]; mix.refs = @[silent, real]; mix.sources = @[silent, real];
        [host.primaryObject.anchoredItems addObject:mix]; toggle();
        if (host.removeCalls || [gSilenceIDs containsObject:@"recording"]) return FAILED;
        mix.refs = @[real]; mix.sources = @[silent]; rb_sweepWhileOff();
        mix.refs = @[silent]; rb_sweepWhileOff();
        FFAnchoredMediaComponent *component = [FFAnchoredMediaComponent new];
        component.mediaIdentifier = silent.mediaIdentifier; component.fileURL = silent.fileURL;
        component.anchoredItems = @[real]; component.containedItems = @[];
        mix.containedItems = @[component]; rb_sweepWhileOff();
        component.anchoredItems = @[]; component.actualAnchoredLane = -1; rb_sweepWhileOff();
        if (host.removeCalls || file()) return FAILED;
        component.actualAnchoredLane = 0; rb_sweepWhileOff();
        return host.removeCalls == 1 && !host.primaryObject.anchoredItems.count && host.sawSnapshot;
    });
    test("legacy migration waits for an editable clip and a confirmed dedicated role", ^BOOL{
        project(NO);
        NSString *name = [kBusPrefix stringByAppendingString:@"Dialogue"];
        FFAnchoredClip *clip = makeClip(name, @"alice", 0.73);
        [host.primaryObject.anchoredItems addObject:clip];
        clip.markers = @[@"keep"];
        rbrg_heal();
        if (![clip.displayName isEqual:name] || rbFirstRole(clip) != host.roleMap[@"alice"]) return FAILED;
        clip.markers = @[]; host.rejectRole = @"mix";
        rbrg_heal();
        if (![clip.displayName isEqual:name] || !rb_busRoleMatchesTitle(clip)) return FAILED;
        host.rejectRole = nil;
        rbrg_heal();
        return [clip.displayName isEqual:kRoleMixName] && rbFirstRole(clip) == host.roleMap[@"mix"] &&
            clip.localAudioEffects.gain == 0.73 && !host.removeCalls && !host.editsWithUndo;
    });
    test("role healing cannot turn an ambiguous edit into a removable bus", ^BOOL{
        project(NO);
        FFAnchoredClip *clip = makeClip(@"Mix", @"alice", 1);
        [host.primaryObject.anchoredItems addObject:clip];
        rbrg_heal(); toggle();
        return !host.removeCalls && [clip.roles containsObject:host.roleMap[@"alice"]];
    });
    test("a changed reference or stack during the save invalidates the removal", ^BOOL{
        project(NO);
        FFAnchoredClip *mix = makeClip(@"Mix", @"mix", 1);
        [host.primaryObject.anchoredItems addObject:mix];
        if (!isBusClip(mix)) return FAILED;
        mix.mediaIdentifier = @"replacement"; toggle();
        if (host.removeCalls || file()) return FAILED;
        mix.mediaIdentifier = @"silence"; mix.changeLevelOnCopy = YES;
        rb_sweepWhileOff();
        if (host.removeCalls || file()) return FAILED;
        mix.changeLevelOnCopy = NO; rb_sweepWhileOff();
        return host.removeCalls == 1 && stackVolume(unarchive(file()[@"busses"][@"dialogue"][@"stackData"])) == 1.25;
    });
    test("a media replacement after discovery and during archival blocks removal", ^BOOL{
        project(NO);
        FFAnchoredClip *mix = makeClip(@"Mix", @"mix", 1);
        [host.primaryObject.anchoredItems addObject:mix];
        if (rbm_clipFor(rbm_root(), @"dialogue") != mix) return FAILED;
        mix.fileURL = [NSURL fileURLWithPath:@"/Rushes/live.wav"];
        if (isBusClip(mix) || rbm_clipFor(rbm_root(), @"dialogue")) return FAILED;
        mix.fileURL = [NSURL fileURLWithPath:silenceFile()];
        mix.relinkOnCopy = YES; toggle();
        return !host.removeCalls && host.primaryObject.anchoredItems.firstObject == mix;
    });
    test("edit guard protects only mixer clips in a mixed selection", ^BOOL{
        project(YES);
        id real = host.primaryObject.containedItems.firstObject;
        NSArray *both = @[real, host.primaryObject.anchoredItems.firstObject];
        BOOL removed = NO;
        id filtered = rbg_filterItems(both, &removed);
        if (!removed || ![filtered isEqual:@[real]]) return FAILED;
        gOwnEdit = YES; BOOL ok = rbg_filterItems(both, &removed) == both; gOwnEdit = NO;
        return ok;
    });
}

#include "Native.h"
#include "Audio.h"
#include "Media.h"
#include "Hardware.h"

int main(void) {
    @autoreleasepool {
        if (!getenv("RB_TEST_HOME")) return 2;
        rb_makeSilence();
        if (!rb_verifiedSilence(YES)) { fprintf(stderr, "Could not verify fixture media\n"); return 2; }
        switchTests();
        nativeTests();
        audioTests();
        mediaTests();
        hardwareTests();
        printf("%d tests, %d failures\n", total, failures);
        return failures ? 1 : 0;
    }
}
