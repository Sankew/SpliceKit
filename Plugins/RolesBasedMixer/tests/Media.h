// Real short stereo ALAC files. The suite and all media stay in RB_TEST_HOME.
static BOOL fixtureRecording(NSString *path) {
    AudioStreamBasicDescription alac = {.mSampleRate=48000, .mFormatID=kAudioFormatAppleLossless,
        .mFormatFlags=kAppleLosslessFormatFlag_16BitSourceData, .mFramesPerPacket=4096, .mChannelsPerFrame=2};
    AudioStreamBasicDescription pcm = {.mSampleRate=48000, .mFormatID=kAudioFormatLinearPCM,
        .mFormatFlags=kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
        .mBytesPerPacket=4, .mFramesPerPacket=1, .mBytesPerFrame=4, .mChannelsPerFrame=2, .mBitsPerChannel=16};
    ExtAudioFileRef f = NULL;
    if (ExtAudioFileCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path],
        kAudioFileM4AType, &alac, NULL, 0, &f)) return NO;
    NSMutableData *data = [NSMutableData dataWithLength:kRBSilenceChunk * 4];
    ((int16_t *)data.mutableBytes)[2 * kRBSilenceChunk - 1] = 16000;
    AudioBufferList buf = {.mNumberBuffers=1, .mBuffers={{2, kRBSilenceChunk * 4, data.mutableBytes}}};
    BOOL ok = !ExtAudioFileSetProperty(f, kExtAudioFileProperty_ClientDataFormat, sizeof pcm, &pcm) &&
        !ExtAudioFileWrite(f, kRBSilenceChunk, &buf);
    return !ExtAudioFileDispose(f) && ok;
}
static void mediaTest(const char *name, BOOL (^body)(NSFileManager *, NSString *)) {
    test(name, ^BOOL{
        fixtureHome = [NSProcessInfo.processInfo.environment[@"RB_TEST_HOME"] stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        NSArray *old = gSilenceProof; gSilenceProof = nil;
        @try {
            rb_makeSilence();
            if (!rb_verifiedSilence(YES)) return FAILED;
            project(YES);
            return body(NSFileManager.defaultManager, silenceFile());
        } @finally { fixtureHome = nil; gSilenceProof = old; }
    });
}
@interface FixtureMarker : NSObject
@property long actualAnchoredLane;
@end
@implementation FixtureMarker
@end
@interface FFAnchoredMarker : FixtureMarker
@end
@implementation FFAnchoredMarker
@end

static void mediaTests(void) {
    mediaTest("a genuine generated template reopens and survives another Off and On", ^BOOL(NSFileManager *fm, NSString *p){
        gSilenceProof = nil; rb_makeSilence();
        if (!rb_verifiedSilence(YES)) return FAILED;
        toggle(); if (countMixes() || !host.sawSnapshot) return FAILED;
        toggle(); return intact(0.5);
    });
    mediaTest("an audible last sample prevents legacy enrollment and quiet cleanup", ^BOOL(NSFileManager *fm, NSString *p){
        if (![fm removeItemAtPath:rb_receiptPath() error:nil] || ![fm removeItemAtPath:p error:nil] || !fixtureRecording(p)) return FAILED;
        NSData *recording = [NSData dataWithContentsOfFile:p];
        gSilenceProof = nil; rb_makeSilence(); toggle(); rb_sweepWhileOff();
        return !host.removeCalls && !file() && !silencePath() && ![fm fileExistsAtPath:rb_receiptPath()] &&
            [recording isEqual:[NSData dataWithContentsOfFile:p]] && host.primaryObject.anchoredItems.count == 3;
    });
    mediaTest("same-path replacement during archive and on reopen never authorizes removal", ^BOOL(NSFileManager *fm, NSString *p){
        NSString *other = [p stringByAppendingString:@".take.m4a"];
        if (!fixtureRecording(other)) return FAILED;
        NSData *bytes = [NSData dataWithContentsOfFile:other];
        host.primaryObject.anchoredItems[1].onCopy = ^{ [bytes writeToFile:p atomically:YES]; };
        toggle(); gSilenceProof = nil; rb_makeSilence(); rb_sweepWhileOff();
        return !host.removeCalls && !rb_verifiedSilence(YES) && [bytes isEqual:[NSData dataWithContentsOfFile:p]] &&
            host.primaryObject.anchoredItems.count == 3;
    });
    mediaTest("missing, hard-linked, symbolic and byte-identical replaced sources stay protected", ^BOOL(NSFileManager *fm, NSString *p){
        NSString *other = [p stringByAppendingString:@".original"];
        if (![fm linkItemAtPath:p toPath:other error:nil]) return FAILED;
        toggle();
        if (![fm removeItemAtPath:p error:nil]) return FAILED;
        rb_makeSilence(); rb_sweepWhileOff();
        if ([fm fileExistsAtPath:p] || ![fm createSymbolicLinkAtPath:p withDestinationPath:other error:nil]) return FAILED;
        rb_sweepWhileOff();
        if (![fm removeItemAtPath:p error:nil] || ![fm copyItemAtPath:other toPath:p error:nil]) return FAILED;
        gSilenceProof = nil; rb_makeSilence(); rb_sweepWhileOff();
        return !host.removeCalls && !file() && !rb_verifiedSilence(YES);
    });
    test("nil children are empty, as in Final Cut, but unreadable ones protect the mix", ^BOOL{
        project(YES);
        FFAnchoredClip *mix = host.primaryObject.anchoredItems[1];
        FFAnchoredMediaComponent *child = [FFAnchoredMediaComponent new];
        child.mediaIdentifier = mix.mediaIdentifier; child.fileURL = mix.fileURL; child.anchoredItems = @[];
        mix.containedItems = @[child]; child.containedItems = (id)@"unreadable"; toggle();
        child.containedItems = nil; child.markers = (id)@"unreadable"; rb_sweepWhileOff();
        child.markers = nil; mix.markers = (id)@"unreadable"; rb_sweepWhileOff();
        if (host.removeCalls) return FAILED;
        mix.markers = nil; rb_sweepWhileOff();
        return host.removeCalls == 1 && !countMixes() && host.sawSnapshot;
    });
    test("a project with nothing anchored at its top level still routes, extends and enumerates", ^BOOL{
        project(NO); host.primaryObject.nilWhenEmpty = YES; gRBGen++;
        NSArray *records = scanBusClips(rbm_root());
        return !host.primaryObject.anchoredItems && records && !records.count && rb_routingClips(rbm_root()) &&
            rbPlaybackPlan(rbm_root()) && CMTIME_IS_NUMERIC(rb_projectEnd(rbm_root()));
    });
    test("a clip's unused source media never extends the project", ^BOOL{
        project(NO);
        FFAnchoredMediaComponent *source = [FFAnchoredMediaComponent new];
        source.clippedRange = CMTimeRangeMake(kCMTimeZero, CMTimeMake(4000, 1));
        FFAnchoredCollection *clip = [FFAnchoredCollection new], *storyline = [FFAnchoredCollection new];
        clip.clippedRange = CMTimeRangeMake(kCMTimeZero, CMTimeMake(10, 1)); clip.containedItems = @[source];
        storyline.clippedRange = CMTimeRangeMake(CMTimeMake(8, 1), CMTimeMake(6, 1));
        storyline.containedItems = @[clip]; storyline.actualAnchoredLane = 1;
        host.primaryObject.containedItems = @[clip]; gRBGen++;
        if (CMTimeCompare(rb_projectEnd(rbm_root()), CMTimeMake(10, 1))) return FAILED;
        [host.primaryObject.anchoredItems addObject:storyline]; gRBGen++;
        return CMTimeCompare(rb_projectEnd(rbm_root()), CMTimeMake(14, 1)) == 0;
    });
    mediaTest("a mix that uses the library's own linked copy of the silent file is recognised by content", ^BOOL(NSFileManager *fm, NSString *p){
        NSString *media = [host.URL.path stringByAppendingPathComponent:@"Original Media"], *store = [host.URL.path stringByAppendingPathComponent:@"External"];
        for (NSString *dir in @[media, store]) if (![fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil]) return FAILED;
        NSString *copy = [store stringByAppendingPathComponent:@"BusSilence.m4a"], *link = [media stringByAppendingPathComponent:@"BusSilence.m4a"];
        if (![fm copyItemAtPath:p toPath:copy error:nil] || ![fm createSymbolicLinkAtPath:link withDestinationPath:copy error:nil]) return FAILED;
        for (FFAnchoredClip *mix in host.primaryObject.anchoredItems) mix.fileURL = [NSURL fileURLWithPath:link];
        gRBGen++;
        if (countMixes() != 3 || playDialogue(rbPlaybackPlan(rbm_root())).gain != 0.5) return FAILED;
        toggle(); if (countMixes() || !host.sawSnapshot) return FAILED;
        // Someone else's recording under the same name is never ours.
        project(YES);
        if (![fm removeItemAtPath:copy error:nil] || !fixtureRecording(copy)) return FAILED;
        for (FFAnchoredClip *mix in host.primaryObject.anchoredItems) mix.fileURL = [NSURL fileURLWithPath:link];
        gRBGen++;
        return !countMixes();
    });
    test("a Final Cut marker on a mix keeps it audible and prevents removal", ^BOOL{
        project(YES);
        FFAnchoredClip *mix = host.primaryObject.anchoredItems[1];
        FFAnchoredMarker *marker = [FFAnchoredMarker new];
        mix.markers = nil; mix.anchoredItems = @[marker];
        if (playDialogue(rbPlaybackPlan(rbm_root())).gain != 0.5 || rb_removable(mix, host)) return FAILED;
        marker.actualAnchoredLane = 1; gRBGen++;
        return !isBusClip(mix);
    });
    test("a marker exposed as a lane-zero anchor remains audible and cannot be removed", ^BOOL{
        project(YES);
        FFAnchoredClip *mix = host.primaryObject.anchoredItems[1];
        FixtureMarker *marker = [FixtureMarker new];
        mix.markers = mix.anchoredItems = @[marker];
        if (playDialogue(rbPlaybackPlan(rbm_root())).gain != 0.5 || rbMediaIsSilence(mix)) return FAILED;
        toggle();
        if (host.removeCalls || ![host.primaryObject.anchoredItems containsObject:mix]) return FAILED;
        mix.markers = @[[FixtureMarker new]];
        if (isBusClip(mix) || rb_removable(mix, host)) return FAILED;
        FFAnchoredMediaComponent *component = [FFAnchoredMediaComponent new];
        component.mediaIdentifier = mix.mediaIdentifier; component.fileURL = mix.fileURL;
        component.containedItems = @[]; component.anchoredItems = component.markers = @[marker];
        mix.anchoredItems = mix.markers = @[]; mix.containedItems = @[component];
        return isBusClip(mix) && !rb_removable(mix, host);
    });
    test("a duplicate UID appearing during archival blocks the final removal call", ^BOOL{
        project(YES);
        FFAnchoredClip *mix = host.primaryObject.anchoredItems[1];
        mix.onCopy = ^{
            [host.primaryObject.anchoredItems addObject:makeClip(kRoleMixName, @"mix", 0.7)];
        };
        toggle();
        return !host.removeCalls && host.primaryObject.anchoredItems.count == 4 &&
            [host.primaryObject.anchoredItems containsObject:mix] && !rb_flagged(storeFile());
    });
    test("a marked bus stays audible, unique and protected even with a different saved mute", ^BOOL{
        project(YES); doHideUser(); doShowUser();
        FFAnchoredClip *mix = rbm_clipFor(rbm_root(), @"dialogue");
        mix.markers = @[@"note"]; mix.localAudioEffects.gain = 0.67;
        if (playDialogue(rbPlaybackPlan(rbm_root())).gain != 0.67) return FAILED;
        mix.isPlaybackEnabled = NO; gRBGen++;
        if (playDialogue(rbPlaybackPlan(rbm_root()))) return FAILED;
        BOOL silent = NO;
        for (NSDictionary *bus in rbPlaybackPlan(rbm_root())[@"busses"])
            if ([bus[@"main"] isEqual:@"dialogue"] && !bus[@"sub"]) silent = [bus[@"silent"] boolValue];
        NSString *error = nil;
        if (!silent || rbn2_plan(rbm_root(), &error) || ![error containsString:@"marker"]) return FAILED;
        rbrm_reconcile(); rbrm_reconcile(); rbsm_reconcile(); toggle(); rb_sweepWhileOff();
        if (host.removeCalls != 1 || countMixes() != 3 || ![host.primaryObject.anchoredItems containsObject:mix]) return FAILED;
        mix.markers = @[]; rb_sweepWhileOff();
        return !countMixes() && ![file()[@"busses"][@"dialogue"][@"enabled"] boolValue];
    });
}
