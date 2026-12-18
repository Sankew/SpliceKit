#import <AppKit/AppKit.h>
// Shorten just the RPC wait so we can hold the main run loop until timeout.
#define dispatch_time(base, delta) dispatch_time(base, 50LL * NSEC_PER_MSEC)
#import "../Sources/SpliceKitRuntime.m"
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

int main(void) {
    @autoreleasepool {
        checkReplacements();
        checkDispatch();
    }
}
