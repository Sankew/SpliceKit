// Keep both the model and the independent last-moment edit checks exercised.
// Restoring uses the real captured edit session. Only the audio track provider
// is replaced after the revision has been verified against the live fixture.
static void reopenLinkedTranscript(NSDictionary *section, BOOL bound) {
    transcriptCache = @{@"sequenceIdentity":SpliceKit_sequenceIdentity(timeline), @"transcript":section};
    fixturePanel = [FixtureTranscriptPanel new];
    [fixturePanel restorePersistedStateForCurrentSequenceIfNeeded];
    CHECK(fixturePanel.words.count == 4 && [fixturePanel.words[0].text isEqual:@"before"] &&
          [fixturePanel.words[1].text isEqual:@"after"]);
    CHECK(([fixturePanel revisionForRead] != nil) == bound);
    if (bound) {
        fixturePanel.editSession = [FixtureEdit capture];
        CHECK([fixturePanel.editRevision isEqual:fixturePanel.editSession.sourceRevision]);
    }
}

static void checkLinkedRefusals(FixtureTimeline *host, BOOL panel) {
    CHECK([fixturePanel.untranscribedRanges isEqual:@[@[@0, @6]]] && !fixturePanel.silences.count);
    CHECK([fixturePanel.untranscribedClips.firstObject[@"path"] isEqual:timelineMedia.path] &&
          [fixturePanel.words.firstObject.sourceMediaPath isEqual:timelineMedia.path]);
    NSUInteger seeks = host.seeks, blades = host.blades;
    for (SpliceKitTranscriptWord *word in fixturePanel.words)
        word.textRange = NSMakeRange(4 * word.wordIndex, 2);
    CHECK([editTranscriptSelection(panel, 0, 2, nil) containsString:@"untranscribed"]);
    CHECK([editTranscriptSelection(panel, 0, 2, @3) containsString:@"untranscribed"]);
    CHECK([editTranscriptSelection(panel, 2, 1, @1) containsString:@"untranscribed"]);
    [fixturePanel.searchResultRanges setArray:@[[NSValue valueWithRange:NSMakeRange(0, 6)]]];
    fixturePanel.notice = nil;
    [fixturePanel deleteResultsClicked:nil];
    CHECK([fixturePanel.notice containsString:@"untranscribed"]);
    CHECK([runPauseEdit(panel)[@"deletedCount"] isEqual:@0]);
    SpliceKitTranscriptSilence *gap = [SpliceKitTranscriptSilence new];
    gap.startTime = 1.5;
    gap.endTime = 4;
    gap.duration = 2.5;
    gap.afterWordIndex = 0;
    [fixturePanel.mutableSilences addObject:gap];
    CHECK([runPauseEdit(panel)[@"error"] containsString:@"untranscribed"]);
    [fixturePanel detectSilences];
    CHECK(host.seeks == seeks && host.blades == blades && !host.copied && host.deletions.count == 1);
}

static void checkLinkedCoverage(void) {
    NSFileManager *files = NSFileManager.defaultManager;
    NSURL *link = [timelineMedia URLByAppendingPathExtension:@"link"];
    CHECK([files createSymbolicLinkAtURL:link withDestinationURL:timelineMedia error:nil]);
    for (NSNumber *panel in @[@NO, @YES]) {
        FixtureTimeline *host = wordCoverageMedia(@"missing", link);
        CHECK([editTranscriptSelection(panel.boolValue, 0, 2, nil) containsString:@"untranscribed"]);
        CHECK(!host.deletions.count && !host.blades);
        editTranscriptSelection(panel.boolValue, 3, 1, nil);
        CHECK([host.deletions isEqual:@[@[@7, @7.4]]] && fixturePanel.words.count == 4);
        checkLinkedRefusals(host, panel.boolValue);
        [fixturePanel persistTranscriptStateForCurrentSequence];
        NSDictionary *saved = transcriptCache[@"transcript"];
        CHECK([saved[@"formatVersion"] isEqual:@5] && [saved[@"untranscribedRanges"] isEqual:@[@[@0,@6]]]);
        reopenLinkedTranscript(saved, YES);
        checkLinkedRefusals(host, panel.boolValue);

        // A format-5 cache written by the previous resync can have a link
        // spelling in both record types and no derived ranges at all.
        NSMutableDictionary *legacy = [saved mutableCopy];
        NSMutableDictionary *unknown = [saved[@"untranscribedClips"][0] mutableCopy];
        unknown[@"path"] = link.path;
        legacy[@"untranscribedClips"] = @[unknown];
        [legacy removeObjectForKey:@"untranscribedRanges"];
        NSMutableArray *words = [NSMutableArray array];
        for (NSDictionary *word in saved[@"words"]) {
            NSMutableDictionary *copy = [word mutableCopy];
            if ([word[@"startTime"] doubleValue] < 6) copy[@"sourceMediaPath"] = link.path;
            [words addObject:copy];
        }
        legacy[@"words"] = words;
        reopenLinkedTranscript(legacy, YES);
        checkLinkedRefusals(host, panel.boolValue);
        unknown[@"sourceEnd"] = @107;
        reopenLinkedTranscript(legacy, NO);
        CHECK([fixturePanel deleteAllSilences][@"error"] && host.deletions.count == 1);
        unknown[@"sourceEnd"] = @106;
        legacy[@"untranscribedRanges"] = @[@[@6, @7]];
        reopenLinkedTranscript(legacy, NO);
        CHECK([fixturePanel deleteWordsFromIndex:0 count:2][@"error"] && host.deletions.count == 1);

        host = wordCoverageMedia(@"known", link);
        editTranscriptSelection(panel.boolValue, 3, 1, nil);
        CHECK(fixturePanel.silences.count == 1 && host.deletions.count == 1);
        [fixturePanel persistTranscriptStateForCurrentSequence];
        reopenLinkedTranscript(transcriptCache[@"transcript"], YES);
        CHECK([runPauseEdit(panel.boolValue)[@"deletedCount"] isEqual:@1] && host.deletions.count == 2);
        CHECK([host.deletions.lastObject[0] doubleValue] >= 1.5 && [host.deletions.lastObject[1] isEqual:@4]);
    }

    FixtureTimeline *host = wordCoverageMedia(@"missing", link);
    editTranscriptSelection(NO, 3, 1, nil);
    [fixturePanel persistTranscriptStateForCurrentSequence];
    NSMutableDictionary *legacy = [transcriptCache[@"transcript"] mutableCopy];
    NSMutableDictionary *entry = [legacy[@"untranscribedClips"][0] mutableCopy];
    entry[@"path"] = link.path;
    legacy[@"untranscribedClips"] = @[entry];
    NSURL *other = [timelineMedia URLByAppendingPathExtension:@"another"];
    CHECK([files copyItemAtURL:timelineMedia toURL:other error:nil]);
    CHECK([files removeItemAtURL:link error:nil] && [files createSymbolicLinkAtURL:link withDestinationURL:other error:nil]);
    CHECK(![fixturePanel revisionForRead]);
    reopenLinkedTranscript(transcriptCache[@"transcript"], NO);
    CHECK([fixturePanel deleteWordsFromIndex:0 count:2][@"error"] && host.deletions.count == 1);
    // Even when the live project uses the canonical original again, a
    // redirected cache entry must not be accepted as new source evidence.
    FixtureAnchoredClip *first = host.clips.firstObject;
    first.fileURL = first.originalMediaURL = timelineMedia;
    CHECK([legacy[@"sourceRevision"] isEqual:[FixtureEdit capture].sourceRevision]);
    reopenLinkedTranscript(legacy, NO);
    CHECK([fixturePanel deleteAllSilences][@"error"] && host.deletions.count == 1);
    CHECK([files removeItemAtURL:link error:nil] && [files removeItemAtURL:other error:nil]);
    puts("PASS linked media preserves missing speech across unrelated edits and format-5 reopen, genuine gaps and retarget");
}

// A connected still or a path-less clip that the engine could not read is
// protected by position only. An unrelated edit ripples it and keeps the
// transcript bound, including after a format-5 reopen.
static BOOL unknownRangesNear(NSArray *ranges, NSArray *expected) {
    if (ranges.count != expected.count) return NO;
    for (NSUInteger i = 0; i < ranges.count; i++)
        for (NSUInteger j = 0; j < 2; j++)
            if (fabs([ranges[i][j] doubleValue] - [expected[i][j] doubleValue]) > 1e-6) return NO;
    return YES;
}

static void checkConnectedUnknownCoverage(void) {
    for (NSNumber *panel in @[@NO, @YES]) {
        FixtureTimeline *host = wordCoverageMedia(@"known", nil);
        // A saved transcript binds only to its library, as in the linked case.
        FixtureLibraryIdentity *library = [FixtureLibraryIdentity new];
        library.URL = timelineMedia.URLByDeletingLastPathComponent;
        host.library = library;
        fixturePanel.editSession = [FixtureEdit capture];
        fixturePanel.editRevision = fixturePanel.editSession.sourceRevision;
        NSDictionary *still = @{@"path":@"/Volumes/Fixture/still.png", @"name":@"still.png", @"sourceStart":@0,
                                @"sourceEnd":@1, @"timelineStart":@10, @"timelineEnd":@11};
        NSDictionary *pathless = @{@"path":@"", @"name":@"", @"sourceStart":@0, @"sourceEnd":@0.5,
                                   @"timelineStart":@10.2, @"timelineEnd":@10.7};
        [fixturePanel applyUntranscribedClips:@[still, pathless]];
        CHECK([fixturePanel.untranscribedClips[0][@"primary"] isEqual:@NO] &&
              [fixturePanel.untranscribedClips[1][@"primary"] isEqual:@NO]);
        NSString *result = editTranscriptSelection(panel.boolValue, 2, 1, nil);
        CHECK(panel.boolValue || !result);
        CHECK([host.deletions isEqual:@[@[@7, @7.4]]] && fixturePanel.words.count == 3 && [fixturePanel revisionForRead]);
        CHECK(unknownRangesNear(fixturePanel.untranscribedRanges, @[@[@9.6, @10.6], @[@9.8, @10.3]]));
        [fixturePanel persistTranscriptStateForCurrentSequence];
        transcriptCache = @{@"sequenceIdentity":SpliceKit_sequenceIdentity(timeline),
                            @"transcript":transcriptCache[@"transcript"]};
        fixturePanel = [FixtureTranscriptPanel new];
        [fixturePanel restorePersistedStateForCurrentSequenceIfNeeded];
        CHECK([fixturePanel revisionForRead] && fixturePanel.untranscribedClips.count == 2);
        CHECK(unknownRangesNear(fixturePanel.untranscribedRanges, @[@[@9.6, @10.6], @[@9.8, @10.3]]));
        // The primary proof still applies to an entry captured on a primary row.
        host = wordCoverageMedia(@"missing", nil);
        CHECK([fixturePanel.untranscribedClips.firstObject[@"primary"] isEqual:@YES]);
    }
    puts("PASS connected and path-less unknown clips ripple through unrelated edits and stay bound on reopen");
}
