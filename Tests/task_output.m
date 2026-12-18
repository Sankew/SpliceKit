// Re-enter this executable as a local helper. Never invoke Swift, FCP or a network tool.
#import "../Sources/SpliceKitTaskOutput.h"

#define CHECK(c) do { if (!(c)) { fprintf(stderr, "%s:%d failed: %s\n", __FILE__, __LINE__, #c); exit(1); } } while (0)

static int fixture(NSString *mode) {
    alarm(15); // A blocked pipe must fail the test, not hang the runner.
    if ([mode hasSuffix:@".swift"]) {
        // Wait for both helpers to start before reading either script. A
        // shared filename would now yield the same input or a missing file.
        NSDictionary *env = NSProcessInfo.processInfo.environment;
        CHECK([NSFileManager.defaultManager createFileAtPath:env[@"READY"] contents:nil attributes:nil]);
        while (![NSFileManager.defaultManager fileExistsAtPath:env[@"PEER"]]) usleep(10000);
        NSData *source = [NSData dataWithContentsOfFile:mode];
        CHECK(source.length);
        fwrite(source.bytes, 1, source.length, stdout);
        return 0;
    }
    if ([mode isEqual:@"failed"]) {
        fputs("not metadata", stdout);
        fputs("diagnostic", stderr);
        return 7;
    }
    char bytes[8192] = {0};
    for (int i = 0; i < 128; ++i) fwrite(bytes, 1, sizeof(bytes), stderr);
    for (int i = 0; i < 128; ++i) fwrite(bytes, 1, sizeof(bytes), stdout);
    fputs("out", stdout);
    fputs("err", stderr);
    return 0;
}

static NSTask *helper(NSString *mode) {
    NSTask *task = [NSTask new];
    task.executableURL = NSBundle.mainBundle.executableURL;
    task.arguments = @[mode];
    return task;
}

static NSString *text(NSData *data) {
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

static void checkOverlappingScripts(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *root = [fm.temporaryDirectory.path stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    CHECK([fm createDirectoryAtPath:root withIntermediateDirectories:NO attributes:nil error:nil]);
    NSArray *markers = @[[root stringByAppendingPathComponent:@"a"], [root stringByAppendingPathComponent:@"b"]];
    dispatch_group_t group = dispatch_group_create();
    for (int i = 0; i < 2; ++i) {
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            @autoreleasepool {
                NSTask *task = helper(@"ignored");
                task.environment = @{@"READY": markers[i], @"PEER": markers[1-i]};
                NSString *source = i ? @"first request" : @"second request";
                NSData *diagnostics = nil;
                NSData *data = SpliceKit_runPaletteScript(task, source, &diagnostics, nil);
                CHECK(data && !task.terminationStatus && [text(data) isEqual:source]);
                CHECK(![fm fileExistsAtPath:[task.arguments.firstObject stringByDeletingLastPathComponent]]);
            }
        });
    }
    CHECK(!dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC)));
    [fm removeItemAtPath:root error:nil];
    puts("PASS overlapping palette requests see only their own source and clean up");
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc > 1) return fixture(@(argv[1]));
        NSData *err = nil;
        NSTask *task = helper(@"large");
        NSData *out = SpliceKit_captureTask(task, &err, nil);
        CHECK(!task.terminationStatus && out.length == 1048579 && err.length == out.length);
        CHECK([text(out) hasSuffix:@"out"] && [text(err) hasSuffix:@"err"]);
        puts("PASS large simultaneous stdout and stderr remain separate");

        task = helper(@"large");
        out = SpliceKit_captureTask(task, nil, nil);
        CHECK(!task.terminationStatus && out.length == 2097158);
        puts("PASS merged transcript build log drains before exit");

        task = helper(@"failed");
        out = SpliceKit_captureTask(task, &err, nil);
        CHECK(task.terminationStatus == 7 && [text(err) isEqual:@"diagnostic"] && [text(out) isEqual:@"not metadata"]);
        puts("PASS nonzero helper exit preserves diagnostics apart from metadata");

        checkOverlappingScripts();
        task = [NSTask new];
        task.executableURL = [NSFileManager.defaultManager.temporaryDirectory URLByAppendingPathComponent:NSUUID.UUID.UUIDString];
        NSError *error = nil;
        CHECK(!SpliceKit_runPaletteScript(task, @"unused", &err, &error) && error);
        CHECK(task.arguments.count == 1 && ![NSFileManager.defaultManager
            fileExistsAtPath:[task.arguments.firstObject stringByDeletingLastPathComponent]]);
        puts("PASS failed launch removes the private script directory");
    }
}
