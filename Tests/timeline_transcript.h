#import "../Sources/SpliceKitTranscriptDiagnostics.m"
#import "../Sources/SpliceKitTranscriptPanel.m"

static NSDictionary *transcriptCache;
NSDictionary *SpliceKit_sequenceIdentity(id sequence) {
    return @{@"cacheKey":@"timeline", @"mediaIdentifier":@"project"};
}
NSDictionary *SpliceKit_loadSequenceState(id sequence) { return transcriptCache; }
BOOL SpliceKit_saveSequenceState(id sequence, NSDictionary *state, NSError **error) {
    transcriptCache = state;
    return YES;
}

static FixtureTranscriptPanel *fixturePanel;
@implementation FixtureTranscriptPanel
+ (instancetype)sharedPanel { return fixturePanel; }
- (void)rebuildTextView {}
- (void)updateStatusUI:(NSString *)message { self.notice = message; }
@end

static SpliceKitTranscriptWord *addSpokenWord(double start, double duration) {
    SpliceKitTranscriptWord *word = [SpliceKitTranscriptWord new];
    word.startTime = start;
    word.duration = duration;
    word.sourceMediaTime = start + 100;
    word.sourceMediaPath = fixturePanel.editSession.rows.firstObject[@"source"][@"path"];
    word.wordIndex = fixturePanel.mutableWords.count;
    word.text = [NSString stringWithFormat:@"word%lu", (unsigned long)word.wordIndex];
    [fixturePanel.mutableWords addObject:word];
    return word;
}

static FixtureTimeline *transcriptHost(void) {
    FixtureTimeline *host = editFixture();
    host.fps = 25;
    transcriptCache = nil;
    fixturePanel = [FixtureTranscriptPanel new];
    fixturePanel.status = SpliceKitTranscriptStatusReady;
    fixturePanel.lastRestoredSequenceKey = @"timeline";
    fixturePanel.editSession = [FixtureEdit capture];
    fixturePanel.editRevision = fixturePanel.editSession.sourceRevision;
    return host;
}

static NSDictionary *runPauseEdit(BOOL selected) {
    if (selected) return [fixturePanel deleteSelectedPauses:fixturePanel.silences];
    return SpliceKit_handleTranscriptDeleteSilences(@{@"minDuration":@0.3});
}

static void checkTranscriptPauses(void) {
    for (NSNumber *ui in @[@NO, @YES]) {
        for (NSNumber *final in @[@NO, @YES]) {
            FixtureTimeline *host = transcriptHost();
            for (NSUInteger i = 0; i < 7; ++i) addSpokenWord(i / 5.0, 0.2);
            SpliceKitTranscriptWord *sustained = addSpokenWord(1.4, 1.2);
            if (!final.boolValue) addSpokenWord(2.6, 0.2);
            [fixturePanel detectSilences];
            CHECK(!fixturePanel.silences.count && [runPauseEdit(ui.boolValue)[@"deletedCount"] isEqual:@0]);
            // Even a stale proposal with the former originating-word exemption must fail.
            SpliceKitTranscriptSilence *tail = [SpliceKitTranscriptSilence new];
            tail.startTime = 1.6;
            tail.endTime = 2.6;
            tail.duration = 1;
            tail.afterWordIndex = 7;
            [fixturePanel.mutableSilences addObject:tail];
            CHECK(runPauseEdit(ui.boolValue)[@"error"] && sustained.duration == 1.2);
            CHECK(!host.blades && !host.deletions.count);
        }
        FixtureTimeline *host = transcriptHost();
        host.fps = 24;
        fixturePanel.editSession = [FixtureEdit capture];
        fixturePanel.editRevision = fixturePanel.editSession.sourceRevision;
        fixturePanel.silenceThreshold = 0.5;
        for (NSUInteger i = 0; i < 8; ++i) addSpokenWord(i / 4.0, 0.25);
        SpliceKitTranscriptWord *sentinel = addSpokenWord(2, 1.5);
        [fixturePanel detectSilences];
        CHECK(!fixturePanel.silences.count && [runPauseEdit(ui.boolValue)[@"deletedCount"] isEqual:@0]);
        CHECK(sentinel.duration == 1.5 && !host.blades && !host.deletions.count);
        host = transcriptHost();
        addSpokenWord(0, 2);
        addSpokenWord(3, 5);
        SpliceKitTranscriptWord *last = addSpokenWord(10, 1.2);
        [fixturePanel detectSilences];
        CHECK(fixturePanel.silences.count == 2);
        CHECK([runPauseEdit(ui.boolValue)[@"deletedCount"] isEqual:@2]);
        CHECK([host.deletions isEqual:@[@[@8,@10],@[@2,@3]]] && last.startTime == 7);
        CHECK(fabs(last.duration - 1.2) < 1e-6 && fixturePanel.words.firstObject.duration == 2);
        host = transcriptHost();
        addSpokenWord(0, 2);
        addSpokenWord(0.5, 0.2);
        addSpokenWord(1.5, 0.2);
        [fixturePanel detectSilences];
        CHECK(!fixturePanel.silences.count && [runPauseEdit(ui.boolValue)[@"deletedCount"] isEqual:@0]);
        CHECK(!host.blades);
    }
    puts("PASS actual gap proposals and both pause paths protect sustained, overlapping and final words");
}
