// Direct render callbacks and the main-thread edit/undo paths, without a
// running audio device, run loop, plugin installation or Final Cut process.
static void render(RBMeterSlot *slot, float *samples, UInt32 count, UInt32 channels,
                   UInt32 frames, long gen, AudioUnitRenderActionFlags extra) {
    AudioBufferList list = { .mNumberBuffers = 1, .mBuffers = {{channels, count * sizeof(float), samples}} };
    RBMeterRef ref = {slot, gen, 1};
    AudioUnitRenderActionFlags flags = kAudioUnitRenderAction_PostRender | extra;
    rbm_meterNotify(&ref, &flags, NULL, 0, frames, &list);
}
static FixtureStack *dialogue(void) { return rbm_stack(rbm_root(), @"dialogue", NO, NULL); }
static void audioTests(void) {
    test("a zero-frame render never changes spare buffer capacity", ^BOOL{
        RBMeterSlot slot = {0}; slot.trimGen = 1;
        float data[] = {1, -1};
        render(&slot, data, 2, 1, 0, 1, 0);
        return data[0] == 1 && data[1] == -1 && !slot.blocks;
    });
    test("failed and silent renders are never trimmed or metered", ^BOOL{
        RBMeterSlot slot = {0}; slot.trimGen = 1;
        float data[] = {1, -1};
        render(&slot, data, 2, 1, 2, 1, kAudioUnitRenderAction_PostRenderError);
        render(&slot, data, 2, 1, 2, 1, kAudioUnitRenderAction_OutputIsSilence);
        return data[0] == 1 && data[1] == -1 && !slot.blocks;
    });
    test("interleaved trim uses the same gain per frame and stops at the frame limit", ^BOOL{
        RBMeterSlot slot = {0}; slot.trimGen = 1;
        float data[] = {1, -1, 1, -1, 2, -2};
        render(&slot, data, 6, 2, 2, 1, 0);
        return data[0] < 1 && data[0] == -data[1] && data[2] < data[0] && data[2] == -data[3] &&
               data[4] == 2 && data[5] == -2 && slot.blocks == 1 && slot.pkL == slot.pkR && slot.pkL < 1;
    });
    test("a rebuilt stream ignores old live trim and meters mono on both sides", ^BOOL{
        RBMeterSlot slot = {0}; slot.trimGen = 1;
        float data[] = {0.5, -0.5, -1};
        render(&slot, data, 3, 1, 2, 2, 0);
        return slot.pkL == 0.5 && slot.pkR == 0.5 && slot.rmsL == 0.25 && data[1] == -0.5;
    });
    test("nonfinite input cannot poison subsequent meter reads", ^BOOL{
        RBMeterSlot slot = {0};
        float data[] = {INFINITY, NAN, 0.5, -0.5};
        render(&slot, data, 4, 2, 2, 1, 0);
        return slot.pkL == 0.5 && slot.pkR == 0.5 && slot.rmsL == 0.25 && slot.rmsR == 0.25;
    });
    test("disabling bypasses live trim and drops pending master and subrole answers", ^BOOL{
        RBMeterSlot slot = {0}; slot.trimGen = 1;
        float data[] = {1};
        rbSPAdd(@"sub", @{@"stale": @YES}); rbMPAdd(@1, @"main");
        toggle();
        render(&slot, data, 1, 1, 1, 1, 0);
        toggle();
        return data[0] == 1 && !slot.blocks && !rbSPTake(@"sub", NULL) && !rbMPTake(@1, @"main");
    });
    test("pending handoff matches the exact source and role set once", ^BOOL{
        FixtureProject *a = project(YES), *b = project(YES);
        NSSet *roles = [NSSet setWithObject:a.roleMap[@"alice"]];
        NSDictionary *cfg = @{@"gain": @0.5};
        rbSPAdd(subKey(a, roles), cfg);
        return !rbSPTake(subKey(b, roles), NULL) && !rbSPTake(subKey(a, [NSSet set]), NULL) &&
               rbSPTake(subKey(a, roles), NULL) == cfg && !rbSPTake(subKey(a, roles), NULL);
    });
    test("deferred saving marks the edited stack after switching projects", ^BOOL{
        project(YES); host.isPlaying = YES;
        FixtureStack *edited = dialogue();
        gRBSkipRebuild = YES;
        @try { rbm_afterChange(@[@"dialogue"], @"effects"); }
        @finally { gRBSkipRebuild = NO; }
        if (!edited || edited.dirty) return NO;
        project(YES); rbm_flushDeferredDirty();
        return edited.dirty && !dialogue().dirty;
    });
    test("a delayed fader mutation cannot enter a different project", ^BOOL{
        project(YES); rbm_begin(@"Level"); project(YES);
        __block BOOL wrote = NO;
        @try { rbm_mutate(kMasterUID, @"Level", @"level", ^NSString *(id stack) {
            wrote = YES; return @"cancel";
        }); } @finally { rbm_end(); }
        return !wrote && !host.undoManager.canUndo && intact(0.5);
    });
    test("effect edit snapshots cannot commit against another project", ^BOOL{
        project(YES); rbf_snapIfNone(@"dialogue");
        if (!gFxSnap[@"dialogue"]) return NO;
        project(YES); dialogue().gain = 0.7;
        long before = gFxCommits; rbf_commit(@"dialogue");
        return gFxCommits == before && !gFxSnap[@"dialogue"] && !host.undoManager.canUndo && dialogue().gain == 0.7;
    });
    test("undo and redo restore the edited level on the originating project", ^BOOL{
        project(YES);
        NSUndoManager *um = host.undoManager;
        um.groupsByEvent = NO;
        NSData *d = archive(dialogue()); dialogue().gain = 0.6;
        rbm_commit(@{@"dialogue": d}, @"Level", @"level");
        [um undo]; if (dialogue().gain != 0.5) return NO;
        [um redo]; return dialogue().gain == 0.6;
    });
    test("a stale undo callback never changes another project's stack", ^BOOL{
        FixtureProject *a = project(YES);
        NSUndoManager *um = a.undoManager;
        um.groupsByEvent = NO;
        NSData *d = archive(dialogue()); dialogue().gain = 0.6;
        rbm_commit(@{@"dialogue": d}, @"Level", @"level");
        project(YES); dialogue().gain = 0.9;
        [um undo];
        return dialogue().gain == 0.9 && !host.undoManager.canUndo && !dialogue().dirty;
    });
}
