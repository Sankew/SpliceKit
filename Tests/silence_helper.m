// Re-enter this process as a stand-in for the detector. No media or host required.
#import "../Sources/SpliceKitSilenceDetector.h"
#include <unistd.h>

#define CHECK(c) do { if (!(c)) { fprintf(stderr, "%s:%d failed: %s\n", __FILE__, __LINE__, #c); exit(1); } } while (0)

static int emitFixture(NSString *mode) {
    // A regression that waits before draining must fail instead of hanging CI.
    alarm(15);
    if ([mode isEqual:@"large"]) {
        char bytes[8192] = {0};
        for (int i = 0; i < 128; i++) fwrite(bytes, 1, sizeof(bytes), stderr);
        printf("{\"silentRanges\":[");
        for (int i = 0; i < 20000; i++)
            printf("%s{\"start\":%d,\"end\":%d}", i ? "," : "", 2*i, 2*i+1);
        puts("]}");
    } else if ([mode isEqual:@"malformed"]) {
        puts("{\"silentRanges\":[{\"start\":false,\"end\":1}]}");
    } else if ([mode isEqual:@"overlap"]) {
        puts("{\"silentRanges\":[{\"start\":0,\"end\":2},{\"start\":1,\"end\":3}]}");
    } else {
        puts("{\"silentRanges\":[]}");
    }
    return [mode isEqual:@"failed"] ? 3 : 0;
}

static NSArray<NSDictionary *> *detect(NSString *mode) {
    NSTask *task = [NSTask new];
    task.executableURL = NSBundle.mainBundle.executableURL;
    task.arguments = @[mode];
    return SpliceKit_detectSilentRanges(task);
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc > 1) return emitFixture(@(argv[1]));
        NSArray<NSDictionary *> *large = detect(@"large");
        CHECK(large.count == 20000 && [large.lastObject[@"end"] isEqual:@39999]);
        puts("PASS detector drains output and ignores large diagnostics without blocking");
        CHECK([detect(@"empty") isEqual:@[]]);
        CHECK(!detect(@"failed") && !detect(@"malformed") && !detect(@"overlap"));
        puts("PASS empty, failed and malformed analysis results are distinct");
        NSDictionary *item = @{@"selected":@YES, @"lane":@0, @"startTime":@{@"seconds":@3601},
                               @"endTime":@{@"seconds":@3603}};
        NSDictionary *state = @{@"selectedCount":@1, @"items":@[item]};
        CHECK(SpliceKit_silenceSelectionMatches(state, 3601, 3603, 24));
        CHECK(!SpliceKit_silenceSelectionMatches(state, 3601, 3602, 24));
        CHECK(!SpliceKit_silenceSelectionMatches(state, 3601 + 1.0 / 24, 3603, 24));
        CHECK(!SpliceKit_silenceSelectionMatches(@{@"selectedCount":@2, @"items":@[item]}, 3601, 3603, 24));
        CHECK(!SpliceKit_silenceSelectionMatches(@{}, 3601, 3603, 24));
        puts("PASS ripple deletion requires one selected segment with the expected timeline boundaries");
    }
}
