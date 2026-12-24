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
    }
    return 0;
}
