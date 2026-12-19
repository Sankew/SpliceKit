// Use deterministic stamps on two distinct source files. Local APFS with
// integral change time and nonlocal storage with fractional change time
// both lack the precision evidence required for an analysis-driven edit.
@interface FixtureMixedEdit : FixtureCoarseEdit
@property BOOL observedChange;
@end
@implementation FixtureMixedEdit
- (NSArray *)stampForPath:(NSString *)path {
    if ([path isEqual:timelineMedia.path])
        return @[@1, @2, @6, @12345, @0, @12345, @(self.observedChange ? 2 : 1), @YES];
    return @[@2, @3, @6, @12345, @0, @12345, @([path.pathExtension isEqual:@"integral"] ? 0 : 42), @NO];
}
@end

static FixtureTimeline *mixedMediaHost(NSURL *other, NSUInteger index) {
    FixtureTimeline *host = transcriptHost();
    host.clips = @[piece(0, 6, 0), piece(6, 6, 6)];
    [(FixtureAnchoredClip *)host.clips[index] setFileURL:other];
    host.selectedItems = @[host.clips[index]];
    fixturePanel.editSession = [FixtureMixedEdit capture];
    fixturePanel.editRevision = fixturePanel.editSession.sourceRevision;
    fixturePanel.silenceThreshold = 0.3;
    return host;
}

static SpliceKitTranscriptWord *mixedWord(double start, double length) {
    SpliceKitTranscriptWord *word = addSpokenWord(start, length);
    word.sourceMediaPath = [fixturePanel.editSession rowAt:start][@"source"][@"path"];
    return word;
}

static void checkAnalysisScope(void) {
    NSArray *early = @[@{@"start":@2, @"end":@3}];
    NSArray *changes = @[@{@"time":@2, @"score":@1}];
    for (NSString *kind in @[@"integral", @"external"]) {
        NSURL *other = [timelineMedia URLByAppendingPathExtension:kind];
        CHECK([@"quiet!" writeToURL:timelineMedia atomically:NO encoding:NSUTF8StringEncoding error:nil]);
        CHECK([@"quiet!" writeToURL:other atomically:NO encoding:NSUTF8StringEncoding error:nil]);
        for (NSNumber *ui in @[@YES, @NO]) {
            FixtureTimeline *host = mixedMediaHost(other, 1);
            id selected = host.selectedItems.firstObject;
            mixedWord(0, 2);
            mixedWord(3, 3);
            mixedWord(6, 2);
            [fixturePanel detectSilences];
            CHECK(fixturePanel.silences.count == 1 && [runPauseEdit(ui.boolValue)[@"deletedCount"] isEqual:@1]);
            CHECK([host.deletions isEqual:@[@[@2,@3]]] && host.selectedItems.firstObject == selected);
            CHECK(fixturePanel.words.lastObject.startTime == 5 && [fixturePanel.editSession matches]);
            // A ripple must not convert the unrelated file into a trusted source.
            CHECK([fixturePanel deleteWordsFromIndex:2 count:1][@"error"] && host.deletions.count == 1);
        }

        FixtureTimeline *host = mixedMediaHost(other, 1);
        mixedWord(1, 1);
        mixedWord(3, 1);
        mixedWord(5, 1);
        mixedWord(6, 2);
        CHECK([fixturePanel moveWordsFromIndex:0 count:1 toIndex:3][@"error"] && !host.seeks);
        CHECK([fixturePanel moveWordsFromIndex:0 count:1 toIndex:2][@"movedWords"] && host.deletions.count == 1);
        CHECK([fixturePanel deleteWordsFromIndex:0 count:1][@"deletedWords"] && host.deletions.count == 2);

        // Even an otherwise trusted gap depends on the word at its far edge.
        host = mixedMediaHost(other, 1);
        mixedWord(4, 1);
        mixedWord(6, 1);
        [fixturePanel detectSilences];
        CHECK(runPauseEdit(YES)[@"error"] && !host.blades && !host.deletions.count);
        FixtureMixedEdit *edit = (id)fixturePanel.editSession;
        NSDictionary *target = SpliceKit_sceneTarget(edit, timelineMedia.path);
        NSDictionary *ambiguous = SpliceKit_sceneTarget(edit, other.path);
        NSArray *revision = edit.sourceRevision;
        CHECK(target && ambiguous && ![edit analysisIssueForRow:target] && [edit analysisIssueForRow:ambiguous]);
        CHECK([edit applySilenceScan:early inventory:edit.rows revision:revision analyzed:2 skipped:0][@"lastError"]);
        CHECK([SpliceKit_detectScenes(@{@"fileURL":other.path, @"action":@"blade"}, edit)[@"error"]
               containsString:other.lastPathComponent]);
        CHECK(!host.blades && !host.targets.count && !host.deletions.count);
        CHECK([@"speech" writeToURL:other atomically:NO encoding:NSUTF8StringEncoding error:nil]);
        CHECK([edit matches] && [revision isEqual:edit.sourceRevision]);
        CHECK(runPauseEdit(NO)[@"error"] && [fixturePanel deleteWordsFromIndex:1 count:1][@"error"]);
        for (NSString *action in @[@"markers", @"blade"])
            CHECK(SpliceKit_applyScenes(edit, revision, ambiguous, @[@{@"time":@8, @"score":@1}], action)[@"error"]);
        CHECK(!host.blades && !host.targets.count && !host.deletions.count);
        CHECK([SpliceKit_applyScenes(edit, revision, target, changes, @"markers")[@"applied"] isEqual:@1]);
        CHECK([SpliceKit_applyScenes(edit, revision, target, changes, @"blade")[@"applied"] isEqual:@1]);
        CHECK([host.splits isEqual:@[@2]] && host.targets.firstObject == host.clips.firstObject);

        // The descending order would touch the verified second clip first.
        host = mixedMediaHost(other, 0);
        mixedWord(0, 2).textRange = NSMakeRange(0, 1);
        mixedWord(3, 3);
        mixedWord(6, 2).textRange = NSMakeRange(4, 1);
        mixedWord(9, 3);
        [fixturePanel detectSilences];
        CHECK(fixturePanel.silences.count == 2 && runPauseEdit(NO)[@"error"]);
        CHECK([fixturePanel.editSession removePauses:[early arrayByAddingObject:@{@"start":@8, @"end":@9}]][@"error"]);
        [fixturePanel.searchResultRanges addObjectsFromArray:@[[NSValue valueWithRange:NSMakeRange(0, 1)],
                                                               [NSValue valueWithRange:NSMakeRange(4, 1)]]];
        [fixturePanel deleteResultsClicked:nil];
        CHECK(!host.blades && !host.deletions.count && !host.seeks && [fixturePanel.notice containsString:kind]);
        CHECK(host.selectedItems.firstObject == host.clips.firstObject);
        CHECK([[fixturePanel deleteSelectedPauses:@[fixturePanel.silences.lastObject]][@"deletedCount"] isEqual:@1]);
        CHECK([host.deletions isEqual:@[@[@8,@9]]]);

        // A gap with two trusted anchors still cannot remove an unknown
        // middle source. A move to a boundary also needs its outgoing word.
        host = mixedMediaHost(other, 1);
        host.clips = [host.clips arrayByAddingObject:piece(12, 6, 12)];
        fixturePanel.editSession = [FixtureMixedEdit capture];
        fixturePanel.editRevision = fixturePanel.editSession.sourceRevision;
        mixedWord(0, 6);
        mixedWord(12, 2);
        [fixturePanel detectSilences];
        CHECK(fixturePanel.silences.count == 1 && runPauseEdit(NO)[@"error"]);
        CHECK(!host.blades && !host.deletions.count);
        [fixturePanel.mutableWords removeAllObjects];
        mixedWord(1, 1);
        mixedWord(11, 1);
        CHECK([fixturePanel moveWordsFromIndex:0 count:1 toIndex:2][@"error"]);
        CHECK(!host.seeks && !host.blades && !host.deletions.count);

        // Change one nanosecond on an equal-size rewrite after analysis.
        host = mixedMediaHost(other, 1);
        mixedWord(0, 2);
        mixedWord(3, 1);
        [fixturePanel detectSilences];
        edit = (id)fixturePanel.editSession;
        revision = edit.sourceRevision;
        target = edit.rows.firstObject;
        CHECK([@"speech" writeToURL:timelineMedia atomically:NO encoding:NSUTF8StringEncoding error:nil]);
        edit.observedChange = YES;
        CHECK(![edit matches] && runPauseEdit(YES)[@"error"] && [fixturePanel deleteWordsFromIndex:0 count:1][@"error"]);
        CHECK(SpliceKit_applyScenes(edit, revision, target, changes, @"blade")[@"error"]);
        CHECK(!host.blades && !host.deletions.count && !host.seeks);
        CHECK([NSFileManager.defaultManager removeItemAtURL:other error:nil]);
    }
    // The whole-project scanner can apply when every analyzed source
    // has a stable, precise stamp. Simulate a change even on the last row.
    for (NSNumber *changed in @[@NO, @YES]) {
        FixtureTimeline *host = transcriptHost();
        FixtureMixedEdit *edit = [FixtureMixedEdit capture];
        NSArray *revision = edit.sourceRevision;
        if (changed.boolValue) [(FixtureAnchoredClip *)host.clips.lastObject setTrim:21];
        NSDictionary *report = [edit applySilenceScan:early inventory:edit.rows revision:revision analyzed:2 skipped:0];
        if (changed.boolValue) CHECK(report[@"lastError"] && !host.blades && !host.deletions.count);
        else CHECK([report[@"deletedCount"] isEqual:@1] && [host.deletions isEqual:@[@[@2,@3]]]);
    }
    puts("PASS mixed media, integral change times, unrelated sources and equal-size changes");
}
