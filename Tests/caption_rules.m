// The rules that keep caption tools away from the user's own work.
#import "../Sources/SpliceKitCaptionPanel.m"
#include <stdio.h>
#define CHECK(condition) do { if (!(condition)) { fprintf(stderr, "FAIL %s:%d %s\n", __FILE__, __LINE__, #condition); return 1; } } while (0)

@interface TestStoryItem : NSObject
@property (copy) NSString *displayName;
@property (strong) NSMutableSet *anchoredItems;
@property (strong) NSMutableArray *containedItems;
@property (strong) id primaryObject;
@end
@implementation TestStoryItem
- (void)removeAnchoredItemsObject:(id)object { [self.anchoredItems removeObject:object]; }
@end
@interface TestCollection : TestStoryItem @end
@implementation TestCollection @end

@implementation SpliceKitTranscriptWord @end

// Two or more open projects, with saved state held in memory.
@interface TestTimeline : NSObject
@property (strong) id sequence;
@end
@implementation TestTimeline @end
static TestTimeline *timeline;
static NSMutableDictionary *savedStates;
id SpliceKit_getActiveTimelineModule(void) { return timeline; }
void SpliceKit_executeOnMainThread(dispatch_block_t block) { block(); }
void SpliceKit_log(NSString *format, ...) {}
NSDictionary *SpliceKit_sequenceIdentity(id sequence) { return sequence ? @{@"cacheKey": [sequence displayName]} : nil; }
NSDictionary *SpliceKit_loadSequenceState(id sequence) { return savedStates[[sequence displayName]]; }
BOOL SpliceKit_saveSequenceState(id sequence, NSDictionary *state, NSError **error) {
    NSMutableDictionary *saved = [state mutableCopy];
    saved[@"sequenceIdentity"] = SpliceKit_sequenceIdentity(sequence);
    savedStates[[sequence displayName]] = saved;
    return YES;
}
static NSString *savedText(NSString *project) { return [savedStates[project][@"captionTranscript"][@"words"] firstObject][@"text"]; }

static int checkWordOwnership(void) {
    TestStoryItem *a = [TestStoryItem new], *b = [TestStoryItem new], *c = [TestStoryItem new];
    a.displayName = @"A"; b.displayName = @"B"; c.displayName = @"C";
    timeline = [TestTimeline new];
    savedStates = [NSMutableDictionary dictionary];
    SpliceKitCaptionPanel *panel = [SpliceKitCaptionPanel new];
    NSArray *(^words)(NSString *) = ^(NSString *text) { return @[@{@"text": text, @"startTime": @0, @"endTime": @1}]; };

    timeline.sequence = b;
    [panel setWordsManually:words(@"corrected")];
    CHECK([savedText(@"B") isEqual:@"corrected"]);
    timeline.sequence = a;
    [panel setWordsManually:words(@"first")];
    timeline.sequence = b;
    CHECK(![panel wordsFitOpenProject]);
    [panel ensurePersistedStateLoaded];
    CHECK([panel wordsFitOpenProject] && [panel.words.firstObject.text isEqual:@"corrected"]);
    CHECK([savedText(@"B") isEqual:@"corrected"] && [savedText(@"A") isEqual:@"first"]);

    // Transcription of A finishes while B is open.
    SpliceKitTranscriptWord *word = [SpliceKitTranscriptWord new];
    word.text = @"transcribed"; word.endTime = word.duration = 1;
    savedStates[@"A"][@"captions"] = @{@"draftStyle": @{@"font": @"A's font"}};
    [panel transcriptionFinishedWithWords:@[word] sequence:a key:@"A"];
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
    CHECK([savedStates[@"A"][@"captions"][@"draftStyle"] isEqual:@{@"font": @"A's font"}]);
    CHECK([savedText(@"A") isEqual:@"transcribed"] && [savedText(@"B") isEqual:@"corrected"]);

    // C has nothing saved, so another project's words are neither exported nor saved there.
    timeline.sequence = c;
    [panel ensurePersistedStateLoaded];
    CHECK(![panel wordsFitOpenProject] && [panel exportSRT:@"/dev/null"][@"error"] && !savedText(@"C"));
    [panel transcriptionFinishedWithWords:@[word] sequence:nil key:@""];
    CHECK(![panel wordsFitOpenProject]);
    [panel transcriptionFinishedWithWords:@[word] sequence:nil key:nil];
    CHECK([panel wordsFitOpenProject] && !savedText(@"C"));

    // Each project keeps its own grouping, and the transcript panel its own words.
    timeline.sequence = a;
    [panel setWordsManually:words(@"first")];
    panel.maxWordsPerSegment = 7;
    [panel persistCaptionDraftStateForCurrentSequence];
    timeline.sequence = c;
    savedStates[@"C"] = [@{@"captions": @{@"draftGrouping": @{@"maxWords": @2}}} mutableCopy];
    [panel ensurePersistedStateLoaded];
    CHECK(panel.maxWordsPerSegment == 2);
    timeline.sequence = a;
    savedStates[@"A"][@"transcript"] = @{@"words": @[@{@"text": @"raw"}]};
    [panel ensurePersistedStateLoaded];
    CHECK(panel.maxWordsPerSegment == 7 && [panel.words.firstObject.text isEqual:@"first"]);
    CHECK([[savedStates[@"A"][@"transcript"][@"words"] firstObject][@"text"] isEqual:@"raw"]);

    // Options set before a first transcription survive it.
    TestStoryItem *d = [TestStoryItem new];
    d.displayName = @"D";
    timeline.sequence = d;
    [panel ensurePersistedStateLoaded];
    [panel persistCaptionDraftStateForCurrentSequence];
    panel.maxWordsPerSegment = 4;
    [panel ensurePersistedStateLoaded];
    CHECK(panel.maxWordsPerSegment == 4);

    // A failed request must not leave an earlier success on show.
    timeline.sequence = nil;
    CHECK([panel generateCaptions][@"error"] && panel.status == SpliceKitCaptionStatusError);
    CHECK([panel.lastGenerateResult[@"status"] isEqual:@"error"]);

    // A client waiting on the next job must not read this failure as its result.
    CHECK([[panel getState][@"status"] isEqual:@"error"] && [panel getState][@"error"]);
    __block NSDictionary *during = nil;
    [panel generateExclusively:^NSDictionary *{ during = [panel getState]; return @{@"status": @"ok"}; }];
    CHECK([during[@"status"] isEqual:@"generating"] && !during[@"error"]);
    panel.status = SpliceKitCaptionStatusTranscribing;
    CHECK([[panel getState][@"status"] isEqual:@"transcribing"] && ![panel getState][@"error"]);
    CHECK([panel generateExclusively:^NSDictionary *{ return @{@"status": @"ok"}; }][@"error"]);
    [panel transcriptionFinishedWithWords:@[word] sequence:nil key:nil];
    CHECK([[panel getState][@"status"] isEqual:@"ready"] && ![panel getState][@"error"]);
    puts("PASS caption words stay with the project they came from");
    return 0;
}

int main(void) {
    @autoreleasepool {
        CHECK(SpliceKitCaption_mayRestoreText(nil, @"Hello there"));
        CHECK(SpliceKitCaption_mayRestoreText(@"Title", @"Hello there"));
        CHECK(SpliceKitCaption_mayRestoreText(@"HELLO THERE\n", @"HELLO THERE"));
        CHECK(!SpliceKitCaption_mayRestoreText(@"Tell US", @"Tell us"));
        CHECK(!SpliceKitCaption_mayRestoreText(@"Hello their", @"Hello there"));
        puts("PASS caption repair leaves wording the user changed");

        TestStoryItem *sequence = [TestStoryItem new], *spine = [TestStoryItem new], *clip = [TestStoryItem new];
        TestStoryItem *ownTitle = [TestStoryItem new];
        TestCollection *old = [TestCollection new], *fresh = [TestCollection new];
        ownTitle.displayName = kSpliceKitCaptionStorylineName;
        old.displayName = fresh.displayName = kSpliceKitCaptionStorylineName;
        clip.anchoredItems = [NSMutableSet setWithObjects:ownTitle, old, nil];
        spine.containedItems = [@[clip] mutableCopy];
        sequence.primaryObject = spine;
        NSArray *before = SpliceKitCaption_connectedObjects(sequence);
        CHECK(before.count == 2 && SpliceKitCaption_isCaptionStoryline(old) && !SpliceKitCaption_isCaptionStoryline(ownTitle));
        [clip.anchoredItems addObject:fresh];
        CHECK([SpliceKitCaption_objectsAdded(before, SpliceKitCaption_connectedObjects(sequence)) isEqual:@[fresh]]);
        CHECK(SpliceKitCaption_removeConnectedObjects(sequence, @[old]) == 1);
        CHECK([clip.anchoredItems isEqual:([NSSet setWithObjects:ownTitle, fresh, nil])]);
        puts("PASS regenerating replaces only the earlier captions");

        SpliceKitCaptionPanel *panel = [SpliceKitCaptionPanel alloc];
        __block NSDictionary *nested = nil;
        NSDictionary *first = [panel generateExclusively:^NSDictionary *{
            nested = [panel generateExclusively:^NSDictionary *{ return @{@"status": @"ok"}; }];
            return @{@"status": @"ok"};
        }];
        CHECK([first[@"status"] isEqual:@"ok"] && nested[@"error"] && !panel.isGenerating);
        CHECK([panel generateExclusively:^NSDictionary *{ [NSException raise:@"x" format:@"broke"]; return nil; }][@"error"]);
        CHECK(!panel.isGenerating);
        puts("PASS one caption generation at a time, released after a failure");
        if (checkWordOwnership()) return 1;
    }
    return 0;
}
