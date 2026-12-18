// Included by native_bridge.m after the editor stand-ins. The production
// writers run normally except for the final call to the editor or AV exporter.
static NSString *testExportFolder(void) {
    NSString *folder = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    CHECK([NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:NO
                                                attributes:nil error:nil]);
    return folder;
}

static NSString *readExport(NSString *path) {
    return [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
}

static NSString *const projectXML = @"<fcpxml version='1.14'><project name='Edit'><sequence>"
                                     "<spine><gap duration='1s'/></spine></sequence></project></fcpxml>";

static void checkXMLExports(void) {
    NSFileManager *files = NSFileManager.defaultManager;
    NSString *folder = testExportFolder();
    NSString *package = [folder stringByAppendingPathComponent:@"Edit.fcpxmld"];
    NSString *info = [package stringByAppendingPathComponent:@"Info.fcpxml"];
    NSString *sidecar = [package stringByAppendingPathComponent:@"keep"];
    CHECK([files createDirectoryAtPath:package withIntermediateDirectories:NO attributes:nil error:nil]);
    CHECK([@"previous" writeToFile:info atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    CHECK([@"untouched" writeToFile:sidecar atomically:YES encoding:NSUTF8StringEncoding error:nil]);

    for (NSString *payload in @[@"false", @"no write", @"", @"<fcpxml>", @"<other/>", @"<fcpxml/>",
                                @"<fcpxml><project><sequence/></project></fcpxml>"]) {
        xmlWriter = ^BOOL(NSURL *url) {
            CHECK(![url.path isEqual:info] && ![files fileExistsAtPath:url.path]);
            if ([payload isEqual:@"no write"]) return YES;
            CHECK([payload writeToURL:url atomically:NO encoding:NSUTF8StringEncoding error:nil]);
            return ![payload isEqual:@"false"];
        };
        CHECK(SpliceKit_handleFCPXMLExport(@{@"path": info})[@"error"]);
        CHECK([readExport(info) isEqual:@"previous"] && [readExport(sidecar) isEqual:@"untouched"]);
        CHECK([files contentsOfDirectoryAtPath:package error:nil].count == 2);
    }
    CHECK(SpliceKit_handleFCPXMLExport(@{@"path": folder})[@"error"]);
    CHECK(SpliceKit_handleFCPXMLExport(@{@"path": info, @"replaceExisting": @NO})[@"error"]);
    NSString *linkPath = [folder stringByAppendingPathComponent:@"link.fcpxml"];
    CHECK([files createSymbolicLinkAtPath:linkPath withDestinationPath:info error:nil]);
    CHECK(SpliceKit_handleFCPXMLExport(@{@"path": linkPath})[@"error"]);
    xmlWriter = ^BOOL(NSURL *url) {
        return [projectXML writeToURL:url atomically:NO encoding:NSUTF8StringEncoding error:nil];
    };
    timeoutMain = YES;
    CHECK(SpliceKit_handleFCPXMLExport(@{@"path": info})[@"error"]);
    timeoutMain = NO;
    CHECK(deferredMain);
    deferredMain();
    deferredMain = nil;
    CHECK([readExport(info) isEqual:@"previous"]);
    NSDictionary *published = SpliceKit_handleFCPXMLExport(@{@"path": info});
    CHECK([published[@"status"] isEqual:@"ok"] && [published[@"bytes"] unsignedIntegerValue] == projectXML.length);
    CHECK([readExport(info) isEqual:projectXML]);
    CHECK(SpliceKit_publishFCPXMLCopy(sidecar, package)[@"error"]);
    CHECK([readExport(info) isEqual:projectXML] && [readExport(sidecar) isEqual:@"untouched"]);
    CHECK([SpliceKit_publishFCPXMLCopy(info, package)[@"status"] isEqual:@"ok"]);
    CHECK([files contentsOfDirectoryAtPath:package error:nil].count == 2);
    puts("PASS XML rejects stale, partial, empty and late writes and preserves bundle contents");

    // Force both writers inside the handler at once, including on a serial test runner.
    dispatch_group_t jobs = dispatch_group_create();
    dispatch_semaphore_t started = dispatch_semaphore_create(0), proceed = dispatch_semaphore_create(0);
    NSMutableSet *stages = [NSMutableSet set];
    NSMutableArray *exports = [NSMutableArray array];
    xmlWriter = ^BOOL(NSURL *url) {
        @synchronized (stages) { [stages addObject:url.path]; }
        dispatch_semaphore_signal(started);
        CHECK(!dispatch_semaphore_wait(proceed, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)));
        return [projectXML writeToURL:url atomically:NO encoding:NSUTF8StringEncoding error:nil];
    };
    for (int i = 0; i < 2; i++) {
        dispatch_group_async(jobs, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            NSDictionary *reply = SpliceKit_handleFCPXMLExport(@{});
            CHECK([reply[@"status"] isEqual:@"ok"]);
            @synchronized (exports) { [exports addObject:reply[@"path"]]; }
        });
    }
    for (int i = 0; i < 2; i++)
        CHECK(!dispatch_semaphore_wait(started, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)));
    dispatch_semaphore_signal(proceed);
    dispatch_semaphore_signal(proceed);
    CHECK(!dispatch_group_wait(jobs, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)));
    CHECK(stages.count == 2 && exports.count == 2 && ![exports[0] isEqual:exports[1]]);
    for (NSString *path in stages) CHECK(![files fileExistsAtPath:path.stringByDeletingLastPathComponent]);
    for (NSString *path in exports) {
        CHECK([readExport(path) isEqual:projectXML]);
        CHECK([files removeItemAtPath:path error:nil]);
    }
    xmlWriter = nil;
    CHECK([files removeItemAtPath:folder error:nil]);
    puts("PASS concurrent pathless XML exports have independent staging and published files");
}
