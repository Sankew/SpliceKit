#import <AppKit/AppKit.h>
// Shorten just the RPC wait so we can hold the main run loop until timeout.
#define dispatch_time(base, delta) dispatch_time(base, 50LL * NSEC_PER_MSEC)
#import "../Sources/SpliceKitEditGuard.m"
// Keep saved state out of the real Application Support folder.
#define NSHomeDirectory() [NSTemporaryDirectory() stringByAppendingPathComponent:@"splicekit-runtime-test"]
#import "../Sources/SpliceKitRuntime.m"
#undef NSHomeDirectory
#undef dispatch_time

void SpliceKit_log(NSString *format, ...) {}
#define CHECK(c) do { if (!(c)) { fprintf(stderr, "%s:%d failed: %s\n", __FILE__, __LINE__, #c); exit(1); } } while (0)

@interface TestParent : NSObject
- (NSInteger)value;
+ (NSInteger)value;
@end
@implementation TestParent
- (NSInteger)value { return 1; }
+ (NSInteger)value { return 2; }
@end
@interface TestChild : TestParent @end
@implementation TestChild @end
@interface TestSibling : TestParent @end
@implementation TestSibling @end
static NSInteger replacement(id self, SEL cmd) { return 3; }
static NSInteger laterReplacement(id self, SEL cmd) { return 4; }

static void checkReplacements(void) {
    SEL selector = @selector(value);
    Class cls = TestChild.class, meta = object_getClass(cls);
    IMP original = SpliceKit_swizzleMethod(cls, selector, (IMP)replacement);
    CHECK(original && [TestChild new].value == 3);
    CHECK([TestParent new].value == 1);
    CHECK(SpliceKit_swizzleMethod(cls, selector, (IMP)replacement) == original);
    CHECK(SpliceKit_swizzleMethod(meta, selector, (IMP)replacement));
    CHECK(TestChild.value == 3 && TestParent.value == 2);
    CHECK(SpliceKit_unswizzleMethod(meta, selector));
    CHECK(TestChild.value == 2 && [TestChild new].value == 3);
    Method method = class_getInstanceMethod(cls, selector);
    method_setImplementation(method, (IMP)laterReplacement);
    CHECK(!SpliceKit_unswizzleMethod(cls, selector));
    CHECK([TestChild new].value == 4);
    method_setImplementation(method, (IMP)replacement);
    CHECK(SpliceKit_unswizzleMethod(cls, selector));
    CHECK([TestChild new].value == 1);
    puts("PASS isolated method replacements and rollback");
}

static void checkSetImplementation(void) {
    SEL selector = @selector(value);
    Method inherited = class_getInstanceMethod(TestChild.class, @selector(description));
    Method method = class_getInstanceMethod(TestParent.class, selector);
    IMP original = method_getImplementation(method);
    CHECK([TestParent new].value == 1);   // fill the cache which must be flushed

    // The owner's own Method changes, whether it is named directly, reached
    // through a subclass or paired with a class that does not have it.
    for (Class cls in @[TestParent.class, TestSibling.class, NSString.class]) {
        CHECK(SpliceKit_setImplementation(cls, method, (IMP)replacement) == original);
        CHECK([TestParent new].value == 3 && [TestSibling new].value == 3);
        CHECK(class_getInstanceMethod(TestSibling.class, selector) == method);
        CHECK(SpliceKit_setImplementation(cls, method, original) == (IMP)replacement);
        CHECK([TestParent new].value == 1 && [TestSibling new].value == 1);
    }
    Class meta = object_getClass(TestSibling.class);
    method = class_getClassMethod(TestSibling.class, selector);
    original = SpliceKit_setImplementation(meta, method, (IMP)replacement);
    CHECK(TestParent.value == 3 && TestSibling.value == 3 && [TestSibling new].value == 1);
    SpliceKit_setImplementation(meta, method, original);
    CHECK(TestParent.value == 2 && TestSibling.value == 2);
    CHECK(class_getInstanceMethod(TestChild.class, @selector(description)) == inherited);
    puts("PASS hooks replace the owning class's method");
}

static void checkDispatch(void) {
    @try {
        SpliceKit_executeOnMainThread(^{
            CHECK(SpliceKit_isMainThreadInRPCDispatch());
            [NSException raise:@"fixture" format:@"action aborted"];
        });
    } @catch (NSException *exception) {
        CHECK([exception.name isEqual:@"fixture"]);
    }
    CHECK(!SpliceKit_isMainThreadInRPCDispatch());
    puts("PASS exception preserves RPC depth");

    __block BOOL edited = NO;
    __block BOOL drained = NO;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        SpliceKit_executeOnMainThread(^{ edited = YES; });
        dispatch_semaphore_signal(done);
    });
    CHECK(!dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 3LL * NSEC_PER_SEC)));
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{ drained = YES; });
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
    CHECK(drained && !edited);
    puts("PASS pending edit cancelled after timeout");
}

static NSWindow *modalWindow;
static id fixtureModalWindow(id self, SEL cmd) { return modalWindow; }

static void checkEditGuard(void) {
    [NSApplication sharedApplication];
    method_setImplementation(class_getInstanceMethod(NSApplication.class, @selector(modalWindow)), (IMP)fixtureModalWindow);
    __block int edits = 0;
    dispatch_block_t edit = ^{ ++edits; };
    NSDictionary *(^twoSteps)(void) = ^NSDictionary *{
        SpliceKit_executeOnMainThread(^{ ++edits; modalWindow = [NSWindow new]; });
        SpliceKit_executeOnMainThread(edit);
        modalWindow = nil;
        SpliceKit_executeOnMainThread(edit);
        return @{@"status": @"ok"};
    };
    NSDictionary *reply = SpliceKit_guardEdit(twoSteps);
    CHECK(edits == 1 && [reply[@"partial"] isEqual:@YES] && [reply[@"error"] containsString:@"partway"]);
    modalWindow = [NSWindow new];
    reply = SpliceKit_guardEdit(^NSDictionary *{ SpliceKit_executeOnMainThread(edit); return @{@"status": @"ok"}; });
    CHECK(edits == 1 && [reply[@"error"] hasPrefix:@"A dialog is open"] && !reply[@"partial"]);
    // Reads and dialog controls are not guarded, and a guard never outlives its handler.
    SpliceKit_executeOnMainThread(edit);
    CHECK(edits == 2 && !SpliceKit_isGuardingEdit());
    @try { SpliceKit_guardEdit(^NSDictionary *{ [NSException raise:@"fixture" format:@"x"]; return nil; }); }
    @catch (NSException *exception) {}
    CHECK(!SpliceKit_isGuardingEdit());
    modalWindow = nil;
    reply = SpliceKit_guardEdit(^NSDictionary *{ SpliceKit_executeOnMainThread(edit); return @{@"status": @"ok"}; });
    CHECK(edits == 3 && [reply[@"status"] isEqual:@"ok"]);
    puts("PASS guarded edits stop at an open dialog and report earlier changes");
}

@interface TestSequence : NSObject
@property (copy) NSString *displayName, *mediaIdentifier;
@end
@implementation TestSequence @end

static void checkSequenceState(void) {
    TestSequence *one = [TestSequence new], *two = [TestSequence new];
    one.displayName = two.displayName = [@"State test " stringByAppendingString:NSUUID.UUID.UUIDString];
    one.mediaIdentifier = @"first"; two.mediaIdentifier = @"second";
    NSString *onePath = SpliceKit_statePath(SpliceKit_sequenceIdentity(one)[@"cacheKey"]);
    NSString *oldPath = SpliceKit_statePath(SpliceKit_sequenceIdentity(one)[@"legacyCacheKey"]);
    CHECK(![onePath isEqual:oldPath] && [NSFileManager.defaultManager fileExistsAtPath:onePath] == NO);
    // State from an older version, filed under the name both projects share.
    NSDictionary *old = @{@"captions": @{@"n": @1}, @"sequenceIdentity": @{@"cacheKey": @"old", @"mediaIdentifier": @"first"}};
    CHECK([[NSJSONSerialization dataWithJSONObject:old options:0 error:nil] writeToFile:oldPath atomically:YES]);
    CHECK([SpliceKit_loadSequenceState(one)[@"captions"] isEqual:old[@"captions"]]);
    CHECK([SpliceKit_loadSequenceState(one)[@"sequenceIdentity"] isEqual:SpliceKit_sequenceIdentity(one)]);
    CHECK(!SpliceKit_loadSequenceState(two) && [NSFileManager.defaultManager fileExistsAtPath:onePath]);
    CHECK(SpliceKit_saveSequenceState(one, @{@"captions": @{@"n": @2}}, nil));
    CHECK([SpliceKit_loadSequenceState(one)[@"captions"][@"n"] isEqual:@2] && !SpliceKit_loadSequenceState(two));
    one.displayName = @"Renamed";
    CHECK([SpliceKit_loadSequenceState(one)[@"captions"][@"n"] isEqual:@2]);
    [NSFileManager.defaultManager removeItemAtPath:onePath error:nil];
    [NSFileManager.defaultManager removeItemAtPath:oldPath error:nil];
    puts("PASS saved state follows the project, not its name");
}

int main(void) {
    @autoreleasepool {
        checkReplacements();
        checkSetImplementation();
        checkDispatch();
        checkEditGuard();
        checkSequenceState();
    }
}
