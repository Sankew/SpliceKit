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

static NSDictionary *existingOutput(NSString *path) {
    struct stat s;
    CHECK(lstat(path.fileSystemRepresentation, &s) == 0);
    return @{@"device": @(s.st_dev), @"inode": @(s.st_ino), @"size": @(s.st_size),
        @"mtimeNS": @(s.st_mtimespec.tv_sec * 1000000000LL + s.st_mtimespec.tv_nsec),
        @"ctimeNS": @(s.st_ctimespec.tv_sec * 1000000000LL + s.st_ctimespec.tv_nsec)};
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
    CHECK(SpliceKit_handleFCPXMLExport(@{@"path": info, @"replaceExisting": @1})[@"error"]);
    CHECK([readExport(info) isEqual:@"previous"]);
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
    puts("PASS concurrent pathless XML exports have independent staging and published files");

    // Let a second request publish to the same path after the first captured
    // the previous destination but before that first writer returns.
    dispatch_group_async(jobs, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        CHECK(SpliceKit_handleFCPXMLExport(@{@"path": info})[@"error"]);
    });
    CHECK(!dispatch_semaphore_wait(started, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)));
    NSString *winner = [projectXML stringByReplacingOccurrencesOfString:@"Edit" withString:@"Latest"];
    NSDictionary *second = SpliceKit_exportXMLFile(info, @YES, ^NSString *(NSString *stage) {
        CHECK([winner writeToFile:stage atomically:NO encoding:NSUTF8StringEncoding error:nil]);
        return nil;
    });
    CHECK([second[@"status"] isEqual:@"ok"]);
    dispatch_semaphore_signal(proceed);
    CHECK(!dispatch_group_wait(jobs, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)));
    CHECK([readExport(info) isEqual:winner] && [readExport(sidecar) isEqual:@"untouched"]);
    CHECK([files contentsOfDirectoryAtPath:package error:nil].count == 2);
    xmlWriter = nil;
    CHECK([files removeItemAtPath:folder error:nil]);
    puts("PASS a late XML writer cannot overwrite a concurrently published package entry");
}

@interface TestMusicSource : NSObject
@property (strong) NSURL *sourceURL;
@property BOOL directAsset;
@property int64_t fittedMilliseconds;
@property (copy) dispatch_block_t onPrepare;
@end
@implementation TestMusicSource
- (id)renditionForDuration:(SpliceKit_CMTime)time {
    if (self.onPrepare) self.onPrepare();
    return self;
}
- (id)avComposition {
    if (self.directAsset) return [AVURLAsset URLAssetWithURL:self.sourceURL options:nil];
    return self;
}
- (CMTime)duration { return CMTimeMake(self.fittedMilliseconds ?: 1000, 1000); }
- (NSArray *)tracks { return @[self]; }
- (NSArray *)segments {
    if (self.sourceURL) {
        NSString *parent = self.sourceURL.path.stringByDeletingLastPathComponent;
        for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:parent error:nil])
            CHECK(![name hasPrefix:@".splicekit-"]);
    }
    return @[self];
}
@end

static NSString *musicMode;
static dispatch_block_t lateCompletion;
static BOOL cancelledMusic;
static NSUInteger musicSessions;
@interface TestMusicSession : NSObject
@property (copy) NSURL *outputURL;
@property (copy) AVFileType outputFileType;
@end
@implementation TestMusicSession
+ (instancetype)exportSessionWithAsset:(AVAsset *)asset presetName:(NSString *)preset {
    musicSessions++;
    return [musicMode isEqual:@"no session"] ? nil : [self new];
}
- (NSArray *)supportedFileTypes { return @[AVFileTypeWAVE]; }
- (NSError *)error { return nil; }
- (AVAssetExportSessionStatus)status {
    return [musicMode isEqual:@"failed"] ? AVAssetExportSessionStatusFailed : AVAssetExportSessionStatusCompleted;
}
- (void)cancelExport { cancelledMusic = YES; }
- (void)exportAsynchronouslyWithCompletionHandler:(dispatch_block_t)completion {
    CHECK(![NSFileManager.defaultManager fileExistsAtPath:self.outputURL.path]);
    if ([musicMode isEqual:@"valid"]) {
        // One second of unsigned PCM at 8000 Hz. Exercise the real decoder.
        const uint8_t header[] = {
            'R','I','F','F', 0x64,0x1f,0,0, 'W','A','V','E', 'f','m','t',' ', 16,0,0,0,
            1,0,1,0, 0x40,0x1f,0,0, 0x40,0x1f,0,0, 1,0,8,0, 'd','a','t','a', 0x40,0x1f,0,0
        };
        NSMutableData *wav = [NSMutableData dataWithLength:sizeof(header) + 8000];
        memcpy(wav.mutableBytes, header, sizeof(header));
        memset((uint8_t *)wav.mutableBytes + sizeof(header), 128, 8000);
        CHECK([wav writeToURL:self.outputURL atomically:NO]);
    } else if (![musicMode isEqual:@"missing"]) {
        CHECK([@"partial" writeToURL:self.outputURL atomically:NO encoding:NSUTF8StringEncoding error:nil]);
    }
    if ([musicMode isEqual:@"late"]) lateCompletion = completion;
    else completion();
}
@end

static void checkMusicExports(void) {
    NSFileManager *files = NSFileManager.defaultManager;
    NSString *folder = testExportFolder();
    NSString *path = [folder stringByAppendingPathComponent:@"render.wav"];
    TestMusicSource *song = [TestMusicSource new];
    NSString *handle = SpliceKit_storeHandle(song);
    NSMutableDictionary *params = [@{@"handle": handle, @"durationSeconds": @1, @"outputPath": path,
                                     @"format": @"wav"} mutableCopy];
    CHECK([@"old" writeToFile:path atomically:NO encoding:NSUTF8StringEncoding error:nil]);
    musicMode = @"valid";
    CHECK(SpliceKit_renderMusic(params, TestMusicSession.class, 5)[@"error"]);
    for (id flag in @[@"true", @1, @NO]) {
        params[@"replaceExisting"] = flag;
        CHECK(SpliceKit_renderMusic(params, TestMusicSession.class, 5)[@"error"]);
    }
    params[@"replaceExisting"] = @YES;
    params[@"outputPath"] = folder;
    CHECK(SpliceKit_renderMusic(params, TestMusicSession.class, 5)[@"error"]);
    params[@"outputPath"] = path;
    song.sourceURL = [NSURL fileURLWithPath:path];
    for (NSNumber *direct in @[@YES, @NO]) {
        song.directAsset = direct.boolValue;
        CHECK([SpliceKit_renderMusic(params, TestMusicSession.class, 5)[@"error"] containsString:@"over source media"]);
    }
    NSString *alias = [folder stringByAppendingPathComponent:@"source.wav"];
    CHECK([files linkItemAtPath:path toPath:alias error:nil]);
    song.sourceURL = [NSURL fileURLWithPath:alias];
    CHECK([SpliceKit_renderMusic(params, TestMusicSession.class, 5)[@"error"] containsString:@"over source media"]);
    CHECK([files removeItemAtPath:alias error:nil]);
    CHECK([SpliceKit_renderMusic(params, TestMusicSession.class, 5)[@"error"] containsString:@"verify source media"]);
    song.sourceURL = nil;
    CHECK([SpliceKit_renderMusic(params, TestMusicSession.class, 5)[@"error"] containsString:@"verify source media"]);
    CHECK([files createSymbolicLinkAtPath:alias withDestinationPath:path error:nil]);
    song.sourceURL = [NSURL fileURLWithPath:alias];
    CHECK([SpliceKit_renderMusic(params, TestMusicSession.class, 5)[@"error"] containsString:@"over source media"]);
    CHECK([files removeItemAtPath:alias error:nil]);
    CHECK([@"original" writeToFile:alias atomically:NO encoding:NSUTF8StringEncoding error:nil]);
    CHECK(!musicSessions && [readExport(path) isEqual:@"old"]);
    for (NSNumber *request in @[@10, @30, @0.75]) {
        params[@"durationSeconds"] = request;
        CHECK(SpliceKit_renderMusic(params, TestMusicSession.class, 5)[@"error"]);
        CHECK(!musicSessions && [readExport(path) isEqual:@"old"]);
    }
    params[@"durationSeconds"] = @1;
    NSMutableDictionary *changed = [existingOutput(path) mutableCopy];
    changed[@"mtimeNS"] = @([changed[@"mtimeNS"] longLongValue] + 1);
    params[@"expectedDestination"] = changed;
    CHECK(SpliceKit_renderMusic(params, TestMusicSession.class, 5)[@"error"] && !musicSessions);
    params[@"expectedDestination"] = existingOutput(path);
    for (NSString *mode in @[@"no session", @"failed", @"missing", @"invalid", @"late"]) {
        musicMode = mode;
        CHECK(SpliceKit_renderMusic(params, TestMusicSession.class, 0.25)[@"error"]);
        CHECK([readExport(path) isEqual:@"old"] && [files contentsOfDirectoryAtPath:folder error:nil].count == 2);
    }
    CHECK(cancelledMusic && lateCompletion);
    lateCompletion();
    lateCompletion = nil;
    CHECK([readExport(path) isEqual:@"old"]);
    musicMode = @"valid";
    for (NSArray *pair in @[@[@1.16, @1080], @[@1.08, @1160]]) {
        params[@"durationSeconds"] = pair[0];
        song.fittedMilliseconds = [pair[1] longLongValue];
        NSUInteger before = musicSessions;
        CHECK(SpliceKit_renderMusic(params, TestMusicSession.class, 5)[@"error"]);
        CHECK(musicSessions == before + 1 && [readExport(path) isEqual:@"old"]);
    }
    params[@"durationSeconds"] = @1.05;
    song.fittedMilliseconds = 1030;
    song.onPrepare = ^{
        CHECK([@"newer" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    };
    CHECK(SpliceKit_renderMusic(params, TestMusicSession.class, 5)[@"error"]);
    CHECK([readExport(path) isEqual:@"newer"]);
    song.onPrepare = nil;
    params[@"expectedDestination"] = existingOutput(path);
    NSDictionary *result = SpliceKit_renderMusic(params, TestMusicSession.class, 5);
    CHECK([result[@"status"] isEqual:@"ok"] && [result[@"fileSizeBytes"] isEqual:@8044]);
    CHECK([result[@"durationSeconds"] isEqual:@1.05] && [result[@"requestedDurationSeconds"] isEqual:@1.05]);
    CHECK([result[@"fittedDurationSeconds"] isEqual:@1.03] && [result[@"actualDurationSeconds"] isEqual:@1]);
    CHECK([result[@"durationToleranceSeconds"] isEqual:@0.1] && [readExport(alias) isEqual:@"original"]);
    CHECK([[NSData dataWithContentsOfFile:path] length] == 8044);
    [params removeObjectForKey:@"expectedDestination"];
    [params removeObjectForKey:@"replaceExisting"];
    [params removeObjectForKey:@"outputPath"];
    params[@"durationSeconds"] = @1;
    song.fittedMilliseconds = 1000;
    result = SpliceKit_renderMusic(params, TestMusicSession.class, 5);
    CHECK([result[@"status"] isEqual:@"ok"] && [result[@"actualDurationSeconds"] isEqual:@1]);
    CHECK([files removeItemAtPath:result[@"path"] error:nil]);
    SpliceKit_releaseHandle(handle);
    CHECK([files removeItemAtPath:folder error:nil]);
    puts("PASS FlexMusic protects existing files, rejects source media, cancels timeout and publishes valid WAV");
}
