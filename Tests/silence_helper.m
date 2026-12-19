// Re-enter this process as a stand-in for the detector. No media or host required.
#import "../Sources/SpliceKitSilenceDetector.h"
#include <unistd.h>

#define CHECK(c) do { if (!(c)) { fprintf(stderr, "%s:%d failed: %s\n", __FILE__, __LINE__, #c); exit(1); } } while (0)

static int emitFixture(NSString *mode) {
    // A regression that waits before draining must fail instead of hanging CI.
    alarm(15);
    if ([mode isEqual:@"legacy"]) { puts("{\"silentRanges\":[]}"); return 0; }
    printf("{\"filePath\":\"media\",\"totalDuration\":40000,\"analysisRange\":{\"start\":0,\"end\":%d},"
           "\"audioTrackCount\":%d,\"channelAnalysisVersion\":%d,\"silentRanges\":",
           [mode isEqual:@"short"] ? 10 : 40000, [mode isEqual:@"multi"] ? 2 : 1,
           [mode isEqual:@"oldAuto"] ? 1 : 2);
    if ([mode isEqual:@"large"]) {
        char bytes[8192] = {0};
        for (int i = 0; i < 128; i++) fwrite(bytes, 1, sizeof(bytes), stderr);
        printf("[");
        for (int i = 0; i < 20000; i++)
            printf("%s{\"start\":%d,\"end\":%d}", i ? "," : "", 2*i, 2*i+1);
        puts("]}");
    } else if ([mode isEqual:@"malformed"]) {
        puts("[{\"start\":false,\"end\":1}]}");
    } else if ([mode isEqual:@"overlap"]) {
        puts("[{\"start\":0,\"end\":2},{\"start\":1,\"end\":3}]}");
    } else {
        puts("[]}");
    }
    return [mode isEqual:@"failed"] ? 3 : 0;
}

static NSArray<NSDictionary *> *detect(NSString *mode) {
    NSTask *task = [NSTask new];
    task.executableURL = NSBundle.mainBundle.executableURL;
    task.arguments = @[mode];
    return SpliceKit_detectSilentRanges(task, @"media", 0, 40000, 40000);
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
        CHECK(!detect(@"short") && !detect(@"multi") && !detect(@"legacy") && !detect(@"oldAuto"));
        puts("PASS incomplete, multitrack and unverified analyses are rejected");
    }
}
