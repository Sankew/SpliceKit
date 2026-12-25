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
- (void)startPlayheadTimer {}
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
    NSString *revision = SpliceKit_handleTranscriptSearch(@{@"query":@"pauses"})[@"revision"];
    CHECK(revision.length);
    return SpliceKit_handleTranscriptDeleteSilences(@{@"minDuration":@0.3, @"expectedRevision":revision});
}

// Model the private result objects, including actual struct-return getters.
// Exercise the production decoder and completion without starting a recognizer.
@interface FixtureNativeEntry : NSObject
@property (copy) NSArray *phrases;
@property (strong) id words;
@property (copy) NSString *text;
@property CMTimeRange timeRange;
@end
@implementation FixtureNativeEntry @end

@interface FixtureWrongTime : NSObject @end
@implementation FixtureWrongTime
- (NSString *)text { return @"hidden"; }
- (double)timeRange { return 1; }
@end

@interface FixtureThrowingTime : FixtureNativeEntry @end
@implementation FixtureThrowingTime
- (CMTimeRange)timeRange { [NSException raise:@"Unreadable" format:@"missing timestamp"]; return kCMTimeRangeInvalid; }
@end

static FixtureNativeEntry *nativePhrase(id words) {
    FixtureNativeEntry *phrase = [FixtureNativeEntry new];
    phrase.words = words;
    return phrase;
}

static FixtureNativeEntry *nativeWord(NSString *text, double start, double duration) {
    FixtureNativeEntry *word = [FixtureNativeEntry new];
    word.text = text;
    word.timeRange = CMTimeRangeMake(CMTimeMakeWithSeconds(start, 25), CMTimeMakeWithSeconds(duration, 25));
    return word;
}

static FixtureTimeline *decodeNativeFixture(id middle, NSUInteger missing, BOOL repeat) {
    FixtureTimeline *host = transcriptHost();
    host.clips = repeat ? @[piece(0, 12, 0), piece(12, 0.4, 0)] : @[piece(0, 12, 0)];
    for (FixtureAnchoredClip *clip in host.clips) clip.originalMediaURL = clip.fileURL;
    host.selectedItems = @[];
    fixturePanel.editSession = [FixtureEdit capture];
    fixturePanel.editRevision = fixturePanel.editSession.sourceRevision;
    fixturePanel.engine = SpliceKitTranscriptEngineFCPNative;
    fixturePanel.silenceThreshold = 0.3;
    NSArray *infos = [fixturePanel collectClipInfosForSequence:host primaryObject:host errorMessage:NULL];
    CHECK(infos.count == host.clips.count);
    FixtureNativeEntry *transcript = [FixtureNativeEntry new];
    id left = nativePhrase(@[nativeWord(@"left", 100, 2)]), right = nativePhrase(@[nativeWord(@"right", 103, 9)]);
    transcript.phrases = middle ? @[left, middle, right] : @[left, right];
    id asset = [NSObject new];
    NSMapTable *results = [NSMapTable strongToStrongObjectsMapTable];
    [results setObject:transcript forKey:asset];
    NSArray *submissions = @[@{@"keys":@[asset], @"clipInfo":infos.firstObject,
                               @"start":@(missing ? 101 : 100), @"end":@(missing == 2 ? 111 : 112)}];
    __block NSUInteger completions = 0;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    id observation = [center addObserverForName:@"SpliceKitTranscriptDidComplete" object:fixturePanel
        queue:nil usingBlock:^(NSNotification *note) { ++completions; }];
    [fixturePanel processNativeResults:results occurrences:infos submissions:submissions
        wholeSequence:NO started:[NSDate date]];
    [center removeObserver:observation];
    CHECK(completions == 1 && fixturePanel.status == SpliceKitTranscriptStatusReady);
    CHECK([fixturePanel.words.firstObject.text isEqual:@"left"] && [fixturePanel.words[1].text isEqual:@"right"]);
    CHECK(fixturePanel.words[1].wordIndex == 1 && fixturePanel.words[1].startTime == 3);
    return host;
}

@interface FixtureLibraryIdentity : NSObject
@property (copy) NSURL *URL;
@end
@implementation FixtureLibraryIdentity @end

// The private result map is enumerated through keyEnumerator/objectForKey:.
// A fixed key order exercises both arrival orders and an omitted result.
@interface FixtureOrderedResults : NSObject
@property (copy) NSArray *keys;
@property (strong) NSMapTable *values;
@end
@implementation FixtureOrderedResults
- (NSEnumerator *)keyEnumerator { return self.keys.objectEnumerator; }
- (id)objectForKey:(id)key { return [self.values objectForKey:key]; }
@end

static FixtureNativeEntry *nativeTranscript(NSArray *words) {
    FixtureNativeEntry *transcript = [FixtureNativeEntry new];
    transcript.phrases = @[nativePhrase(words)];
    return transcript;
}

// Clip i is submitted with its own key and transcripts[i] for i < transcripts.count.
// Later clips are deduplicated occurrences. Each returned entry is a clip index,
// or a key object that can be matched by its media path only.
static FixtureTimeline *decodeNativeResults(NSArray *clips, NSArray *transcripts, NSArray *returned) {
    FixtureTimeline *host = transcriptHost();
    host.clips = clips;
    for (FixtureAnchoredClip *clip in host.clips) clip.originalMediaURL = clip.fileURL;
    host.selectedItems = @[];
    fixturePanel.editSession = [FixtureEdit capture];
    fixturePanel.editRevision = fixturePanel.editSession.sourceRevision;
    fixturePanel.engine = SpliceKitTranscriptEngineFCPNative;
    fixturePanel.silenceThreshold = 0.3;
    NSArray *infos = [fixturePanel collectClipInfosForSequence:host primaryObject:host errorMessage:NULL];
    CHECK(infos.count == clips.count);
    NSMutableArray *keys = [NSMutableArray array], *submissions = [NSMutableArray array], *order = [NSMutableArray array];
    FixtureOrderedResults *results = [FixtureOrderedResults new];
    results.values = [NSMapTable strongToStrongObjectsMapTable];
    for (NSUInteger i = 0; i < transcripts.count; ++i) {
        id key = [NSObject new];
        double trim = [infos[i][@"trimStart"] doubleValue];
        [keys addObject:key];
        [submissions addObject:@{@"keys":@[key], @"clipInfo":infos[i], @"start":@(trim),
                                 @"end":@(trim + [infos[i][@"duration"] doubleValue])}];
        [results.values setObject:transcripts[i] forKey:key];
    }
    for (id entry in returned) {
        if ([entry isKindOfClass:NSNumber.class]) {
            [order addObject:keys[[entry unsignedIntegerValue]]];
            continue;
        }
        [order addObject:entry];
        [results.values setObject:transcripts.firstObject forKey:entry];
    }
    results.keys = order;
    [fixturePanel processNativeResults:(NSMapTable *)results occurrences:infos submissions:submissions
        wholeSequence:NO started:[NSDate date]];
    CHECK(fixturePanel.status == SpliceKitTranscriptStatusReady);
    return host;
}

// A (source 100-104) and B (103-109) are distinct imports of one file. A's
// result is trim-specific. B's later phrase lies in its unshared tail and C
// speaks on its first frame, immediately after B.
static FixtureTimeline *decodeSharedPath(NSArray *returned) {
    return decodeNativeResults(@[piece(0, 4, 0), piece(4, 6, 3), piece(10, 2, 9)],
        @[nativeTranscript(@[nativeWord(@"early", 100, 3), nativeWord(@"shared", 103, 1)]),
          nativeTranscript(@[nativeWord(@"shared", 103, 1), nativeWord(@"later", 106, 1)]),
          nativeTranscript(@[nativeWord(@"next", 109, 1)])], returned);
}

static NSArray *transcriptTexts(void) {
    return [fixturePanel.words valueForKey:@"text"];
}

static void checkSharedPathCoverage(void) {
    FixtureLibraryIdentity *pathOnly = [FixtureLibraryIdentity new];
    pathOnly.URL = timelineMedia;
    for (NSNumber *selected in @[@NO, @YES]) {
        for (NSArray *returned in @[@[@0, @1, @2], @[@2, @1, @0], @[@1, @0, @2]]) {
            FixtureTimeline *host = decodeSharedPath(returned);
            CHECK([transcriptTexts() isEqual:(@[@"early", @"shared", @"shared", @"later", @"next"])]);
            CHECK(fixturePanel.words[3].startTime == 7 && fixturePanel.words[4].startTime == 10);
            CHECK(!fixturePanel.untranscribedRanges.count && fixturePanel.silences.count == 2);
            // Ordinary control: both genuine pauses inside B are removable.
            CHECK([runPauseEdit(selected.boolValue)[@"deletedCount"] isEqual:@2]);
            CHECK([[NSSet setWithArray:host.deletions] isEqual:[NSSet setWithArray:@[@[@5, @7], @[@8, @10]]]]);
        }
        for (NSArray *returned in @[@[@0, @2], @[@2, @0]]) {
            // A's shared interval still projects into B. B's unreturned tail stays unknown.
            FixtureTimeline *host = decodeSharedPath(returned);
            CHECK([transcriptTexts() isEqual:(@[@"early", @"shared", @"shared", @"next"])]);
            CHECK([fixturePanel.untranscribedRanges isEqual:@[@[@5, @10]]] && !fixturePanel.silences.count);
            CHECK([runPauseEdit(selected.boolValue)[@"deletedCount"] isEqual:@0]);
            SpliceKitTranscriptSilence *gap = [SpliceKitTranscriptSilence new];
            gap.startTime = 5;
            gap.endTime = 10;
            gap.duration = 5;
            gap.afterWordIndex = 2;
            [fixturePanel.mutableSilences addObject:gap];
            CHECK(runPauseEdit(selected.boolValue)[@"error"] && !host.blades && !host.deletions.count);
        }
    }
    // A key known only by path cannot be attributed to either submission.
    decodeSharedPath(@[pathOnly]);
    CHECK(!fixturePanel.words.count && fixturePanel.untranscribedRanges.count == 3);
    // A truly shared occurrence of the same interval projects from one result,
    // whether the key is the submitted asset or the file's only submission.
    for (id returned in @[@0, pathOnly]) {
        decodeNativeResults(@[piece(0, 4, 0), piece(4, 4, 0)],
            @[nativeTranscript(@[nativeWord(@"early", 100, 3), nativeWord(@"shared", 103, 1)])], @[returned]);
        CHECK([transcriptTexts() isEqual:(@[@"early", @"shared", @"early", @"shared"])]);
        CHECK(!fixturePanel.untranscribedRanges.count && fixturePanel.words[2].startTime == 4);
    }
    puts("PASS native results bound to their submitting asset, both orders, omitted and path-only keys");
}

static void checkNativeCoverage(void) {
    for (NSUInteger missing = 0; missing <= 2; ++missing) {
        decodeNativeFixture(nil, missing, NO);
        CHECK(fixturePanel.untranscribedRanges.count == missing && fixturePanel.silences.count == 1);
    }
    FixtureNativeEntry *invalid = nativeWord(@"hidden", 102, 1);
    invalid.timeRange = CMTimeRangeMake(kCMTimeInvalid, CMTimeMake(1, 1));
    FixtureThrowingTime *throwing = [FixtureThrowingTime new];
    throwing.text = @"hidden";
    for (NSNumber *selected in @[@NO, @YES]) {
        for (id bad in @[NSNull.null, nativePhrase(nil), nativePhrase(@"unexpected"), nativePhrase(@[]),
                         nativePhrase(@[[FixtureWrongTime new]]), nativePhrase(@[throwing]),
                         nativePhrase(@[invalid]), nativePhrase(@[nativeWord(@"hidden", 102, 0)]),
                         nativePhrase(@[nativeWord(nil, 102, 1)])]) {
            FixtureTimeline *host = decodeNativeFixture(bad, 0, NO);
            CHECK(fixturePanel.words.count == 2 && !fixturePanel.silences.count);
            CHECK([fixturePanel.untranscribedRanges isEqual:@[@[@0, @12]]]);
            CHECK([runPauseEdit(selected.boolValue)[@"deletedCount"] isEqual:@0]);
            // The command must independently reject a stale proposal in the unknown interval.
            SpliceKitTranscriptSilence *gap = [SpliceKitTranscriptSilence new];
            gap.startTime = 2;
            gap.endTime = 3;
            gap.duration = 1;
            gap.afterWordIndex = 0;
            [fixturePanel.mutableSilences addObject:gap];
            CHECK(runPauseEdit(selected.boolValue)[@"error"] && !host.blades && !host.deletions.count);
        }
        FixtureTimeline *host = decodeNativeFixture(nativePhrase(nil), 0, YES);
        CHECK(fixturePanel.words.count == 3 && fixturePanel.untranscribedRanges.count == 2);
        CHECK([runPauseEdit(selected.boolValue)[@"deletedCount"] isEqual:@0] && !host.blades);
        host = decodeNativeFixture(nil, 0, NO);
        CHECK([runPauseEdit(selected.boolValue)[@"deletedCount"] isEqual:@1]);
        CHECK([host.deletions isEqual:@[@[@2, @3]]] && fixturePanel.words[1].startTime == 2);
    }
    FixtureTimeline *host = decodeNativeFixture(nativePhrase(nil), 0, NO);
    FixtureLibraryIdentity *library = [FixtureLibraryIdentity new];
    library.URL = timelineMedia.URLByDeletingLastPathComponent;
    host.library = library;
    fixturePanel.editSession = [FixtureEdit capture];
    fixturePanel.editRevision = fixturePanel.editSession.sourceRevision;
    NSMutableDictionary *section = [[fixturePanel transcriptPersistenceSection] mutableCopy];
    transcriptCache = @{@"sequenceIdentity":SpliceKit_sequenceIdentity(host), @"transcript":section};
    fixturePanel = [FixtureTranscriptPanel new];
    [fixturePanel restorePersistedStateForCurrentSequenceIfNeeded];
    CHECK([fixturePanel revisionForRead] && fixturePanel.words.count == 2 && !fixturePanel.silences.count);
    section[@"formatVersion"] = @4;
    [section removeObjectForKey:@"untranscribedRanges"];
    [section removeObjectForKey:@"untranscribedClips"];
    fixturePanel = [FixtureTranscriptPanel new];
    [fixturePanel restorePersistedStateForCurrentSequenceIfNeeded];
    CHECK(fixturePanel.words.count == 2 && ![fixturePanel revisionForRead]);
    CHECK([fixturePanel deleteAllSilences][@"error"] && !host.blades);
    puts("PASS native completion, malformed phrases and word timing, repeated short media and both pause commands");
}

// Simulate a volume returning identical whole-second fields for two writes.
// Keep all normal clip, selection and revision checks in the production path.
@interface FixtureCoarseEdit : FixtureEdit @end
@implementation FixtureCoarseEdit
- (NSArray *)stampForPath:(NSString *)path { return @[@1, @2, @6, @12345, @0, @12345, @0, @NO]; }
- (NSArray *)readRows {
    NSMutableArray *rows = [NSMutableArray array];
    for (NSDictionary *row in [super readRows]) {
        NSMutableDictionary *copy = [row mutableCopy], *source = [row[@"source"] mutableCopy];
        source[@"file"] = [self stampForPath:source[@"path"]];
        copy[@"source"] = source;
        [rows addObject:copy];
    }
    return rows;
}
@end

#import "timeline_analysis.h"

static void checkOriginalMedia(void) {
    checkAnalysisScope();
    FixtureTimeline *coarseHost = transcriptHost();
    CHECK([@"quiet!" writeToURL:timelineMedia atomically:NO encoding:NSUTF8StringEncoding error:nil]);
    FixtureCoarseEdit *coarse = [FixtureCoarseEdit capture];
    fixturePanel.editSession = coarse;
    fixturePanel.editRevision = coarse.sourceRevision;
    addSpokenWord(0, 2);
    addSpokenWord(3, 1);
    [fixturePanel detectSilences];
    CHECK([@"speech" writeToURL:timelineMedia atomically:NO encoding:NSUTF8StringEncoding error:nil]);
    CHECK([coarse matches] && [coarse.sourceRevision isEqual:fixturePanel.editRevision]);
    CHECK(runPauseEdit(NO)[@"error"] && runPauseEdit(YES)[@"error"]);
    CHECK([coarse applySilenceScan:@[@{@"start":@2, @"end":@3}] inventory:coarse.rows
        revision:coarse.sourceRevision analyzed:2 skipped:0][@"lastError"]);
    CHECK(SpliceKit_applyScenes(coarse, coarse.sourceRevision, coarse.rows.firstObject,
        @[@{@"time":@2, @"score":@1}], @"blade")[@"error"]);
    FixtureEdit *ordinary = [FixtureEdit capture];
    CHECK(!coarseHost.blades && !coarseHost.deletions.count && ![ordinary analysisIssueForRow:ordinary.rows.firstObject]);
    CHECK([coarse seek:1] && ![coarse bladeAt:2] && [coarseHost.splits isEqual:@[@2]]);
    struct stat original = {0};
    original.st_size = 7;
    original.st_mtimespec.tv_sec = 12345;
    struct stat restored = original;
    restored.st_ctimespec.tv_nsec = 1;
    CHECK(![SKEditStatStamp(original) isEqual:SKEditStatStamp(restored)]);
    restored = original;
    restored.st_dev = 1;
    CHECK(![SKEditStatStamp(original) isEqual:SKEditStatStamp(restored)]);
    NSFileManager *files = NSFileManager.defaultManager;
    NSURL *alias = [timelineMedia URLByAppendingPathExtension:@"link"];
    NSURL *second = [timelineMedia URLByAppendingPathExtension:@"copy"];
    CHECK([files copyItemAtURL:timelineMedia toURL:second error:nil]);
    CHECK([files createSymbolicLinkAtURL:alias withDestinationURL:timelineMedia error:nil]);
    FixtureTimeline *host = editFixture();
    FixtureAnchoredClip *clip = host.clips.firstObject;
    clip.originalMediaURL = alias;
    FixtureEdit *session = [FixtureEdit capture];
    CHECK([session matches] && session.sourceRevision && [session.rows.firstObject[@"source"][@"path"] isEqual:timelineMedia.path]);
    CHECK([files removeItemAtURL:alias error:nil]);
    CHECK([files createSymbolicLinkAtURL:alias withDestinationURL:second error:nil]);
    CHECK(![session matches] && ![FixtureEdit capture].sourceRevision);
    clip.originalMediaURL = nil;
    clip.fileURL = alias;
    session = [FixtureEdit capture];
    CHECK([files removeItemAtURL:alias error:nil]);
    CHECK(![session matches] && ![FixtureEdit capture].sourceRevision);
    CHECK([files removeItemAtURL:second error:nil]);

    host = editFixture();
    host.replaceOnSelect = YES;
    NSDictionary *receipt = [[FixtureEdit capture] removePauses:@[@{@"start":@2, @"end":@3}]];
    CHECK([receipt[@"status"] isEqual:@"partial"] && host.blades == 2 && !host.deletions.count);
    host = editFixture();
    FixtureLibraryIdentity *lib = [FixtureLibraryIdentity new];
    lib.URL = timelineMedia.URLByDeletingLastPathComponent;
    host.library = lib;
    session = [FixtureEdit capture];
    CHECK(session.libraryIdentity && [session matches]);
    host.library = [FixtureLibraryIdentity new];
    CHECK(![session matches] && [session bladeAt:2] && !host.blades);
    puts("PASS conflicting URLs, relink, missing file, replacement during selection and library switch");
}

static void checkScanScopeAndProgress(void) {
    for (NSNumber *count in @[@1, @2, @501]) {
        FixtureTimeline *host = editFixture();
        NSMutableArray *items = [NSMutableArray array];
        for (NSUInteger i = 0; i < count.unsignedIntegerValue; ++i) [items addObject:piece(4*i, 4, 0)];
        host.clips = items;
        host.selectedItems = @[];
        if (items.count == 2) [items.lastObject setFileURL:nil];
        FixtureEdit *edit = [FixtureEdit capture];
        double start = items.count == 501 ? 2001 : 1;
        NSArray *ranges = @[@{@"start":@(start), @"end":@(start + 1)}];
        BOOL skipped = items.count == 2;
        NSDictionary *report = [edit applySilenceScan:ranges inventory:edit.rows revision:edit.sourceRevision
                                             analyzed:items.count - skipped skipped:skipped];
        CHECK([report[@"originalCount"] isEqual:count] && [report[@"skippedCount"] boolValue] == skipped);
        if (skipped) CHECK(report[@"lastError"] && !host.blades && !host.deletions.count);
        else CHECK([report[@"deletedCount"] isEqual:@1] && edit.rows.count == items.count + 1 &&
                   [host.deletions.firstObject[0] isEqual:@(start)]);
    }
    FixtureTimeline *host = editFixture();
    host.clips = @[piece(0, 4, 0)];
    host.selectedItems = @[];
    FixtureEdit *edit = [FixtureEdit capture];
    NSDictionary *whole = [edit applySilenceScan:@[@{@"start":@0, @"end":@4}] inventory:edit.rows
                                      revision:edit.sourceRevision analyzed:1 skipped:0];
    CHECK([whole[@"originalCount"] isEqual:@1] && [whole[@"deletedCount"] isEqual:@1] && !edit.rows.count);

    for (NSString *mode in @[@"ignoreSelection", @"ignoreBlade", @"ignoreDeleteNumber", @"ignoreRestore"]) {
        host = transcriptHost();
        [host setValue:@YES forKey:mode];
        addSpokenWord(0, 2);
        addSpokenWord(3, 1);
        [fixturePanel detectSilences];
        NSDictionary *failure = runPauseEdit(NO);
        CHECK([failure[@"status"] isEqual:@"partial"] && [failure[@"deletedCount"] isEqual:@0]);
        CHECK([failure[@"failedRange"] isEqual:@{@"start":@2, @"end":@3}]);
        CHECK(!fixturePanel.editRevision && [fixturePanel.notice isEqual:failure[@"lastError"]]);
        if (host.ignoreSelection) {
            CHECK(![failure[@"uncertain"] boolValue] && [failure[@"lastVerifiedStage"] isEqual:@"split"]);
            CHECK([failure[@"verifiedChanges"] count] == 2 && !host.deletions.count);
        } else if (host.ignoreRestore) {
            CHECK(failure[@"selectionWarning"] && [failure[@"verifiedChanges"] count] == 1);
        } else {
            CHECK([failure[@"uncertain"] boolValue] &&
                  [failure[@"attemptedChange"][@"stage"] isEqual:(host.ignoreBlade ? @"split" : @"delete")]);
        }
    }
    host = transcriptHost();
    host.ignoreSelection = YES;
    addSpokenWord(2, 1);
    NSDictionary *word = [fixturePanel deleteWordsFromIndex:0 count:1];
    CHECK([word[@"status"] isEqual:@"partial"] && [word[@"verifiedChanges"] count] == 2);
    CHECK([fixturePanel.notice isEqual:word[@"lastError"]] && !host.deletions.count);
    puts("PASS fixed scan scope, item 501, skipped media, whole clip, split-only and uncertain edits");
}

static void checkTranscriptRevisions(void) {
    FixtureTimeline *host = transcriptHost();
    addSpokenWord(1, 1);
    addSpokenWord(3, 1);
    addSpokenWord(5, 1);
    [fixturePanel detectSilences];
    NSString *revision = SpliceKit_handleTranscriptGetState(@{})[@"revision"];
    CHECK(revision.length && [revision isEqual:SpliceKit_handleTranscriptSearch(@{@"query":@"pauses"})[@"revision"]]);
    SKTimelineRequest *expired = [SKTimelineRequest new];
    expired.parent = [SKTimelineRequest new];
    expired.parent.cancelled = YES;
    CHECK(SKDeleteTranscriptSilences(@{@"expectedRevision":revision}, expired)[@"error"] && !host.blades);
    NSDictionary *params = @{@"startIndex":@0, @"count":@1, @"expectedRevision":revision};
    CHECK(SpliceKit_handleTranscriptDeleteWords(@{@"startIndex":@0, @"count":@1})[@"error"]);
    CHECK([SpliceKit_handleTranscriptDeleteWords(params)[@"deletedWords"] isEqual:@1]);
    CHECK(SpliceKit_handleTranscriptDeleteWords(params)[@"error"] && host.deletions.count == 1);
    CHECK([fixturePanel.words.firstObject.text isEqual:@"word1"]);
    CHECK(SpliceKit_handleTranscriptMoveWords(@{@"startIndex":@0, @"count":@1, @"destIndex":@2,
        @"expectedRevision":revision})[@"error"]);
    CHECK(SpliceKit_handleTranscriptDeleteSilences(@{@"expectedRevision":revision})[@"error"]);
    NSString *next = SpliceKit_handleTranscriptGetState(@{})[@"revision"];
    CHECK(next.length && ![next isEqual:revision]);
    NSDictionary *speaker = @{@"startIndex":@0, @"count":@1, @"speaker":@"Host", @"expectedRevision":next};
    CHECK([SpliceKit_handleTranscriptSetSpeaker(speaker)[@"status"] isEqual:@"ok"]);
    CHECK(SpliceKit_handleTranscriptSetSpeaker(speaker)[@"error"] && [fixturePanel.words.firstObject.speaker isEqual:@"Host"]);
    next = SpliceKit_handleTranscriptGetState(@{})[@"revision"];
    CHECK(SpliceKit_handleTranscriptSetSilenceThreshold(@{@"threshold":@0.5})[@"status"]);
    CHECK(SpliceKit_handleTranscriptDeleteSilences(@{@"expectedRevision":next})[@"error"]);
    next = SpliceKit_handleTranscriptGetState(@{})[@"revision"];
    host.otherSequence = [NSObject new];
    CHECK(SpliceKit_handleTranscriptDeleteWords(@{@"startIndex":@0, @"count":@1, @"expectedRevision":next})[@"error"]);
    CHECK(!SpliceKit_handleTranscriptGetState(@{})[@"revision"] && host.deletions.count == 1);
    host = transcriptHost();
    addSpokenWord(1, 1);
    addSpokenWord(3, 1);
    addSpokenWord(5, 1);
    next = SpliceKit_handleTranscriptGetState(@{})[@"revision"];
    CHECK([SpliceKit_handleTranscriptMoveWords(@{@"startIndex":@0, @"count":@1, @"destIndex":@2,
        @"expectedRevision":next})[@"movedWords"] isEqual:@1]);
    CHECK(host.deletions.count == 1 && [fixturePanel.words[1].text isEqual:@"word0"]);
    puts("PASS read generation, search, delete, move, speaker, threshold, retry and project replacement");
}

static void checkOccurrenceProjection(void) {
    NSURL *lastURL = [timelineMedia URLByAppendingPathExtension:@"next"];
    NSURL *shortURL = [timelineMedia URLByAppendingPathExtension:@"short"];
    CHECK([@"final source" writeToURL:lastURL atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    CHECK([@"short source" writeToURL:shortURL atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    for (NSNumber *ui in @[@NO, @YES]) {
        for (NSString *scenario in @[@"repeat", @"short", @"rangeOnly", @"unknown", @"crossing", @"gap"]) {
            BOOL rangeOnly = [scenario isEqual:@"rangeOnly"];
            BOOL shortClip = rangeOnly || [scenario isEqual:@"short"] || [scenario isEqual:@"unknown"];
            BOOL crossing = [scenario isEqual:@"crossing"], gap = [scenario isEqual:@"gap"];
            double length = shortClip ? 0.4 : 2;
            FixtureTimeline *host = transcriptHost();
            host.clips = @[piece(0, 2, 0), piece(2, length, crossing || gap ? 10 : 0),
                           piece(2 + length, 2, 16)];
            FixtureAnchoredClip *middle = host.clips[1], *last = host.clips.lastObject;
            last.fileURL = lastURL;
            if (shortClip) middle.fileURL = shortURL;
            if (rangeOnly) middle.missingMetadata = @"duration";
            for (FixtureAnchoredClip *c in host.clips) c.originalMediaURL = c.fileURL;
            host.selectedItems = @[];
            fixturePanel.editSession = [FixtureEdit capture];
            fixturePanel.editRevision = fixturePanel.editSession.sourceRevision;
            fixturePanel.silenceThreshold = 0.3;
            NSArray *infos = [fixturePanel collectClipInfosForSequence:host primaryObject:host errorMessage:NULL];
            CHECK(infos.count == 3 && [infos[2][@"mediaURL"] isEqual:lastURL]);
            CHECK([infos[1][@"mediaURL"] isEqual:(shortClip ? shortURL : timelineMedia)]);
            NSMutableArray *unknown = [NSMutableArray array];
            NSArray *clips = SKTranscriptOccurrences([infos arrayByAddingObject:infos[1]], unknown);
            CHECK(clips.count == 3 && !unknown.count);
            NSArray *raw = @[@{@"word":@"hello", @"startTime":@0, @"endTime":@2},
                             @{@"word":@"edge", @"startTime":@9.8, @"endTime":crossing ? @10.6 : @10},
                             @{@"word":@"next", @"startTime":@10.8, @"endTime":@12.5},
                             @{@"word":@"end", @"startTime":@16, @"endTime":@18}];
            for (NSDictionary *clip in clips) {
                BOOL missing = [scenario isEqual:@"unknown"] && clip == clips[1];
                SKProjectParakeetWords(missing ? @[] : raw, clip, fixturePanel.mutableWords, unknown);
            }
            [fixturePanel applyUntranscribedClips:unknown];
            [fixturePanel detectSilences];
            if (crossing) {
                SpliceKitTranscriptWord *edge = fixturePanel.words[1];
                CHECK(edge.startTime == 2 && fabs(edge.endTime - 2.6) < 1e-6 && edge.sourceMediaTime == 110);
                CHECK(fabs(fixturePanel.words[2].endTime - 4) < 1e-6);
            }
            CHECK(unknown.count == ([scenario isEqual:@"unknown"] ? 1 : 0));
            CHECK(fixturePanel.silences.count == (gap ? 1 : 0));
            CHECK([runPauseEdit(ui.boolValue)[@"deletedCount"] isEqual:@(gap ? 1 : 0)]);
            if (gap) {
                CHECK(host.deletions.count == 1 && [host.deletions[0][0] isEqual:@2]);
                CHECK(fabs([host.deletions[0][1] doubleValue] - 2.8) < 1e-6);
            } else CHECK(!host.blades && !host.deletions.count && host.clips.count == 3);
        }
    }
    CHECK([NSFileManager.defaultManager removeItemAtURL:shortURL error:nil]);
    CHECK([NSFileManager.defaultManager removeItemAtURL:lastURL error:nil]);
    // Native transcript timecode and Apple file-relative segments use the same intersection.
    for (NSNumber *offset in @[@0, @100]) {
        double o = offset.doubleValue;
        SpliceKitTranscriptWord *edge = SKTranscriptWordInRange(o + 9.8, o + 10.6, o + 10, 2, 3602);
        CHECK(edge.startTime == 3602 && edge.sourceMediaTime == o + 10 && fabs(edge.duration - 0.6) < 1e-6);
        CHECK(!SKTranscriptWordInRange(o + 9, o + 10, o + 10, 2, 3602));
        CHECK(!SKTranscriptWordInRange(o + 12, o + 13, o + 10, 2, 3602));
    }
    puts("PASS occurrence collection, repeated and short media, unknown spans and both trim edges");
}

@interface FixtureTranscriptSelection : NSObject
@property NSRange selectedRange;
@end
@implementation FixtureTranscriptSelection @end

static NSString *editTranscriptSelection(BOOL panel, NSUInteger start, NSUInteger count, NSNumber *destination) {
    if (panel) {
        if (destination) {
            [fixturePanel handleDropOfWordStart:start count:count atCharIndex:destination.unsignedIntegerValue * 4];
        } else {
            FixtureTranscriptSelection *view = [FixtureTranscriptSelection new];
            view.selectedRange = NSMakeRange(start * 4, count * 4);
            fixturePanel.textView = (id)view;
            [fixturePanel handleDeleteKeyInTextView];
        }
        return fixturePanel.notice;
    }
    NSString *revision = SpliceKit_handleTranscriptGetState(@{})[@"revision"];
    CHECK(revision.length);
    NSMutableDictionary *params = [@{@"startIndex":@(start), @"count":@(count), @"expectedRevision":revision} mutableCopy];
    if (destination) params[@"destIndex"] = destination;
    NSDictionary *result = destination ? SpliceKit_handleTranscriptMoveWords(params) :
        SpliceKit_handleTranscriptDeleteWords(params);
    return result[@"error"] ?: result[@"lastError"];
}

static FixtureTimeline *wordCoverageMedia(NSString *kind, NSURL *link) {
    FixtureTimeline *host = transcriptHost();
    host.clips = @[piece(0, 6, 0), piece(6, 6, 6)];
    host.selectedItems = @[];
    if (link) {
        FixtureAnchoredClip *first = host.clips.firstObject;
        first.fileURL = first.originalMediaURL = link;
        FixtureLibraryIdentity *library = [FixtureLibraryIdentity new];
        library.URL = timelineMedia.URLByDeletingLastPathComponent;
        host.library = library;
        fixturePanel.silenceThreshold = 2;
    }
    fixturePanel.editSession = [FixtureEdit capture];
    fixturePanel.editRevision = fixturePanel.editSession.sourceRevision;
    NSDictionary *clip = @{@"mediaURL":timelineMedia, @"timelineStart":@0, @"trimStart":@100,
                           @"mediaOrigin":@100, @"duration":@6};
    if (link) {
        CHECK([[fixturePanel getMediaURLForClip:host.clips.firstObject] isEqual:link]);
        clip = [fixturePanel collectClipInfosForSequence:host primaryObject:host errorMessage:NULL].firstObject;
        CHECK([[clip[@"mediaURL"] path] isEqual:timelineMedia.path]);
    }
    BOOL edge = [kind isEqual:@"edge"], anchor = [kind isEqual:@"anchor"];
    NSMutableArray *raw = [NSMutableArray arrayWithObject:
        @{@"word":@"before", @"startTime":edge ? @1.02 : @1, @"endTime":@1.5}];
    if ([kind isEqual:@"missing"]) [raw addObject:@{@"word":@"unreadable", @"startTime":@2}];
    [raw addObject:@{@"word":@"after", @"startTime":anchor ? @4.02 : @4, @"endTime":@4.5}];
    NSMutableArray *unknown = [NSMutableArray array];
    CHECK(SKProjectParakeetWords(raw, clip, fixturePanel.mutableWords, unknown) == 2);
    if (edge || anchor || [kind isEqual:@"between"]) {
        double left = edge ? 101.001 : anchor ? 104 : 102;
        [unknown addObject:SpliceKitTranscript_untranscribedEntryForSourceRange(clip, left, left + 0.01)];
    }
    if (link) addSpokenWord(6, 1);
    addSpokenWord(7, 0.4);
    addSpokenWord(link ? 7.4 : 9, 0.4);
    NSUInteger index = 0;
    for (SpliceKitTranscriptWord *word in fixturePanel.mutableWords) {
        word.wordIndex = index;
        word.textRange = NSMakeRange(4 * index++, 2);
    }
    [fixturePanel applyUntranscribedClips:unknown];
    [fixturePanel detectSilences];
    return host;
}

static FixtureTimeline *wordCoverageHost(NSString *kind) {
    return wordCoverageMedia(kind, nil);
}

#import "timeline_coverage.h"

static void checkUnknownWordEdits(void) {
    for (NSNumber *panel in @[@YES, @NO]) {
        for (NSString *kind in @[@"missing", @"between", @"edge", @"anchor"]) {
            FixtureTimeline *host = wordCoverageHost(kind);
            if (![kind isEqual:@"anchor"]) {
                NSUInteger count = [kind isEqual:@"edge"] ? 1 : 2;
                CHECK([editTranscriptSelection(panel.boolValue, 0, count, nil) containsString:@"untranscribed"]);
                CHECK([editTranscriptSelection(panel.boolValue, 0, count, @3) containsString:@"untranscribed"]);
            }
            if ([kind isEqual:@"anchor"] || [kind isEqual:@"missing"])
                CHECK([editTranscriptSelection(panel.boolValue, 2, 1, @1) containsString:@"untranscribed"]);
            CHECK(!host.seeks && !host.blades && !host.copied && !host.deletions.count && host.clips.count == 2);
            CHECK(fixturePanel.words.count == 4 && [fixturePanel.words[1].text isEqual:@"after"]);
        }
        FixtureTimeline *host = wordCoverageHost(@"known");
        editTranscriptSelection(panel.boolValue, 0, 2, nil);
        CHECK(host.deletions.count == 1 && fixturePanel.words.count == 2);
        host = wordCoverageHost(@"missing");
        [fixturePanel.searchResultRanges addObjectsFromArray:@[[NSValue valueWithRange:NSMakeRange(0, 2)],
                                                               [NSValue valueWithRange:NSMakeRange(8, 2)]]];
        [fixturePanel deleteResultsClicked:nil];
        CHECK([fixturePanel.notice containsString:@"untranscribed"] && !host.seeks && !host.deletions.count);
        editTranscriptSelection(panel.boolValue, 2, 1, nil);
        CHECK(host.deletions.count == 1 && fixturePanel.words.count == 3);
        CHECK([editTranscriptSelection(panel.boolValue, 0, 2, nil) containsString:@"untranscribed"]);
        CHECK(host.deletions.count == 1);
    }
    puts("PASS panel and RPC honor undecoded speech, aligned word and drop edges, search and independent known rows");
}

// Two distinct, precise files. Keep the production asset track-count and
// duration checks, including a change that becomes visible after one edit.
@interface FixtureTrackEdit : FixtureCoarseEdit
@property BOOL multipleTracks, changeAfterDelete;
@end
@implementation FixtureTrackEdit
- (NSArray *)stampForPath:(NSString *)path {
    return @[@1, @([path isEqual:timelineMedia.path] ? 2 : 3), @6, @12345, @0, @12345, @1, @YES];
}
- (AVAsset *)assetForPath:(NSString *)path {
    FixtureTimeline *host = self.timeline;
    if (![path isEqual:timelineMedia.path]) return (id)host;
    FixtureTimeline *asset = [FixtureTimeline new];
    asset.audioTracks = self.multipleTracks || (self.changeAfterDelete && host.deletions.count) ? 2 : 1;
    return (id)asset;
}
@end

// Every edit to a text view's storage lays it out again. A search over a long
// transcript must not make one for each hit.
static void checkTranscriptSearch(void) {
    fixturePanel = [FixtureTranscriptPanel new];
    NSTextView *view = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 200, 200)];
    fixturePanel.textView = (id)view;
    view.string = [@"" stringByPaddingToLength:300 withString:@"ab " startingAtIndex:0];
    __block NSUInteger passes = 0;
    id observer = [NSNotificationCenter.defaultCenter addObserverForName:NSTextStorageDidProcessEditingNotification
        object:view.textStorage queue:nil usingBlock:^(NSNotification *note) { passes++; }];
    fixturePanel.currentSearchQuery = @"AB";
    [fixturePanel performSearchHighlighting];
    CHECK(fixturePanel.searchResultRanges.count == 100 && fixturePanel.currentSearchIndex == 0 && passes == 2);
    NSColor *(^color)(NSUInteger) = ^(NSUInteger at) {
        return [view.textStorage attribute:NSBackgroundColorAttributeName atIndex:at effectiveRange:NULL];
    };
    NSColor *current = color(0), *other = color(3);
    CHECK(current && other && ![current isEqual:other] && !color(2) && [color(297) isEqual:other]);
    [fixturePanel nextResultClicked:nil];
    CHECK(passes == 3 && [color(0) isEqual:other] && [color(3) isEqual:current]);
    fixturePanel.currentSearchQuery = @"missing";
    [fixturePanel performSearchHighlighting];
    CHECK(passes == 4 && !fixturePanel.searchResultRanges.count && !color(0) && !color(3));
    [NSNotificationCenter.defaultCenter removeObserver:observer];
    puts("PASS transcript search edits the text once per pass");
}

static void checkTranscriptBatchPreflight(void) {
    NSURL *other = [timelineMedia URLByAppendingPathExtension:@"second"];
    CHECK([@"second" writeToURL:other atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    for (NSString *command in @[@"selected", @"filtered", @"search"]) {
        for (NSString *mode in @[@"multiple", @"changed", @"ignored", @"ordinary"]) {
            FixtureTimeline *host = transcriptHost();
            host.clips = @[piece(0, 6, 0), piece(6, 6, 6)];
            [(FixtureAnchoredClip *)host.clips.lastObject setFileURL:other];
            host.selectedItems = @[host.clips.firstObject];
            id selected = host.selectedItems.firstObject;
            FixtureTrackEdit *edit = [FixtureTrackEdit capture];
            edit.multipleTracks = [mode isEqual:@"multiple"];
            edit.changeAfterDelete = [mode isEqual:@"changed"];
            host.ignoreDeleteNumber = [mode isEqual:@"ignored"] ? 2 : 0;
            fixturePanel.editSession = edit;
            fixturePanel.editRevision = edit.sourceRevision;
            mixedWord(0, 2);
            mixedWord(3, 3).textRange = NSMakeRange(4, 2);
            mixedWord(6, 2);
            mixedWord(9, 3).textRange = NSMakeRange(12, 2);
            [fixturePanel detectSilences];
            CHECK(fixturePanel.silences.count == 2 && !edit.analysisIssue);
            BOOL search = [command isEqual:@"search"], ordinary = [mode isEqual:@"ordinary"];
            if (search) {
                [fixturePanel.searchResultRanges addObjectsFromArray:@[[NSValue valueWithRange:NSMakeRange(4, 2)],
                                                                       [NSValue valueWithRange:NSMakeRange(12, 2)]]];
                [fixturePanel deleteResultsClicked:nil];
                if (edit.multipleTracks) CHECK([fixturePanel.notice containsString:@"one aligned audio track"]);
                else CHECK([fixturePanel.notice containsString:ordinary ? @"2 of 2 search results" : @"1 of 2 search results"]);
                if (host.ignoreDeleteNumber) CHECK([fixturePanel.notice containsString:@"delete unconfirmed"]);
            } else {
                NSDictionary *response = runPauseEdit([command isEqual:@"selected"]);
                if (edit.multipleTracks) CHECK([response[@"error"] containsString:@"one aligned audio track"]);
                else if (ordinary) CHECK([response[@"deletedCount"] isEqual:@2]);
                else {
                    CHECK([response[@"status"] isEqual:@"partial"] && [response[@"deletedCount"] isEqual:@1]);
                    CHECK([response[@"lastError"] containsString:@"1 of 2 pauses"]);
                    CHECK([response[@"uncertain"] boolValue] == (host.ignoreDeleteNumber != 0));
                }
            }
            if (edit.multipleTracks) {
                CHECK(!host.blades && !host.seeks && !host.deletions.count && host.clips.count == 2);
                CHECK(host.selectedItems.firstObject == selected && fixturePanel.words.count == 4);
            } else if (ordinary) {
                CHECK([host.deletions isEqual:search ? @[@[@9,@12], @[@3,@6]] : @[@[@8,@9], @[@2,@3]]]);
            } else if (edit.changeAfterDelete) {
                CHECK(host.deletions.count == 1 && [host.deletions.firstObject[0] isEqual:search ? @9 : @8]);
                CHECK(host.blades == (search ? 1 : 2));
            }
        }
    }
    CHECK([NSFileManager.defaultManager removeItemAtURL:other error:nil]);
    puts("PASS preflight two-track pauses and search, live track changes, partial deletes and eligible batches");
}

static void checkTranscriptPauses(void) {
    checkLinkedCoverage();
    checkConnectedUnknownCoverage();
    checkTranscriptBatchPreflight();
    checkTranscriptSearch();
    checkUnknownWordEdits();
    checkNativeCoverage();
    checkSharedPathCoverage();
    checkOccurrenceProjection();
    checkTranscriptRevisions();
    checkScanScopeAndProgress();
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
