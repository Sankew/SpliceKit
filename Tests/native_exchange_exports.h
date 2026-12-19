// Interpose only the final filesystem calls, after the production comparisons.
// Run real exchanges where supported. On a fixture volume without SWAP, model
// its two resulting entries in our isolated test directory for receipt checks.
// This substitution cannot test kernel atomicity and is never in the dylib.
static void (^beforeExportRename)(unsigned int flags);
static dispatch_block_t afterExportRename;
static dispatch_block_t afterExportLink;
static BOOL refuseExportSwap, refuseExportExclusive;
static int refuseExportLink;
static NSUInteger refusedLinks;
static int fixtureExportRename(int fromFD, const char *from, int toFD, const char *to, unsigned int flags) {
    if (beforeExportRename) beforeExportRename(flags);
    if ((flags == RENAME_SWAP && refuseExportSwap) || (flags == RENAME_EXCL && refuseExportExclusive)) {
        errno = ENOTSUP;
        return -1;
    }
    int result = renameatx_np(fromFD, from, toFD, to, flags);
    if (result && flags == RENAME_SWAP && (errno == ENOTSUP || errno == EINVAL)) {
        NSString *unused = NSUUID.UUID.UUIDString;
        const char *temporary = unused.fileSystemRepresentation;
        struct stat check;
        CHECK(fstatat(fromFD, temporary, &check, AT_SYMLINK_NOFOLLOW) && errno == ENOENT);
        CHECK(!renameat(toFD, to, fromFD, temporary));
        CHECK(!renameat(fromFD, from, toFD, to));
        CHECK(!renameat(fromFD, temporary, fromFD, from));
        result = 0;
    }
    if (!result && afterExportRename) afterExportRename();
    return result;
}

static int fixtureExportLink(int fromFD, const char *from, int toFD, const char *to, int flags) {
    if (refuseExportLink) {
        refusedLinks++;
        errno = refuseExportLink;
        return -1;
    }
    int result = linkat(fromFD, from, toFD, to, flags);
    if (!result && afterExportLink) afterExportLink();
    return result;
}

static NSString *testExportFolder(void) {
    NSString *folder = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    CHECK([NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:NO
                                                attributes:nil error:nil]);
    return folder;
}

static NSString *readExport(NSString *path) {
    return [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
}

static NSString *checkExchangeConflict(NSDictionary *reply, NSString *path) {
    NSString *recovery = reply[@"recoveryPath"];
    CHECK([reply[@"status"] isEqual:@"error"] && [reply[@"path"] isEqual:path]);
    CHECK([reply[@"uncertain"] isEqual:@YES] && [reply[@"fileExchangeVerified"] isEqual:@NO]);
    CHECK(recovery.length && ![recovery isEqual:path] && !reply[@"fileIdentity"] && !reply[@"stagingPath"]);
    CHECK([reply[@"error"] containsString:path] && [reply[@"error"] containsString:recovery]);
    return recovery;
}

static NSDictionary *existingOutput(NSString *path) {
    struct stat s;
    CHECK(exportLstat(path.fileSystemRepresentation, &s) == 0);
    // Independent one-shot digest over the exact output bytes.
    NSData *data = [NSData dataWithContentsOfFile:path];
    unsigned char bytes[CC_SHA256_DIGEST_LENGTH];
    CHECK(data && data.length <= UINT32_MAX && CC_SHA256(data.bytes, (CC_LONG)data.length, bytes));
    NSMutableString *digest = [NSMutableString string];
    for (size_t i = 0; i < sizeof(bytes); i++) [digest appendFormat:@"%02x", (unsigned)bytes[i]];
    return @{@"device": @(s.st_dev), @"inode": @(s.st_ino), @"size": @(s.st_size),
        @"mtimeNS": @(s.st_mtimespec.tv_sec * 1000000000LL + s.st_mtimespec.tv_nsec),
        @"ctimeNS": @(s.st_ctimespec.tv_sec * 1000000000LL + s.st_ctimespec.tv_nsec), @"sha256": [digest copy]};
}

static void changeExportBytes(NSString *path, NSData *replacement, NSDictionary *approval) {
    CHECK(freezeExportClock && replacement.length == [approval[@"size"] unsignedIntegerValue]);
    NSFileHandle *writer = [NSFileHandle fileHandleForWritingAtPath:path];
    CHECK(writer);
    [writer writeData:replacement];
    [writer closeFile];
    NSDictionary *changed = existingOutput(path);
    for (NSString *key in @[@"device", @"inode", @"size", @"mtimeNS", @"ctimeNS"])
        CHECK([approval[key] isEqual:changed[key]]);
    CHECK(![approval[@"sha256"] isEqual:changed[@"sha256"]]);
    CHECK([changed isEqual:SpliceKit_XMLApprovedDestination(path)]);
}

static NSDictionary *decodedExport(NSString *path, id expected) {
    NSDictionary *params = @{@"path": path, @"replaceExisting": @YES, @"expectedDestination": expected};
    NSDictionary *request = @{@"jsonrpc": @"2.0", @"id": @1, @"method": @"fcpxml.export", @"params": params};
    NSMutableData *line = [[NSJSONSerialization dataWithJSONObject:request options:0 error:nil] mutableCopy];
    CHECK(line.length);
    [line appendBytes:"\n" length:1];
    FILE *stream = fmemopen(line.mutableBytes, line.length, "r");
    CHECK(stream);
    NSDictionary *error = nil;
    NSDictionary *decoded = SpliceKit_readRequest(stream, &error);
    fclose(stream);
    CHECK(!error && [decoded[@"method"] isEqual:@"fcpxml.export"] && [decoded[@"params"][@"path"] isEqual:path]);
    return decoded;
}

static void checkDestinationIntegers(NSString *path) {
    // Adjacent nanoseconds collapse to the same double. Compare the decoded
    // request to a known stat without asking the test volume to store them.
    struct stat sample = {0};
    sample.st_dev = 1;
    sample.st_ino = 9007199254740993ULL;
    sample.st_size = 9007199254740995LL;
    sample.st_mtimespec = (struct timespec){1700000000, 123456789};
    sample.st_ctimespec = (struct timespec){1700000000, 123456790};
    NSDictionary *stamp = @{@"device": @1, @"inode": @9007199254740993LL, @"size": @9007199254740995LL,
                            @"mtimeNS": @1700000000123456789LL, @"ctimeNS": @1700000000123456790LL};
    NSDictionary *decoded = decodedExport(path, stamp)[@"params"][@"expectedDestination"];
    CHECK(SpliceKit_fileMatches(&sample, decoded));
    for (NSString *key in stamp) {
        CHECK([[decoded[key] stringValue] isEqual:[stamp[key] stringValue]]);
        NSMutableDictionary *changed = [stamp mutableCopy];
        changed[key] = @([stamp[key] longLongValue] + 1);
        CHECK(!SpliceKit_fileMatches(&sample, decodedExport(path, changed)[@"params"][@"expectedDestination"]));
    }
    // A JSON boolean would numerically equal the device number.
    NSMutableDictionary *boolean = [stamp mutableCopy];
    boolean[@"device"] = @YES;
    CHECK(!SpliceKit_fileMatches(&sample, decodedExport(path, boolean)[@"params"][@"expectedDestination"]));
}

static NSString *const projectXML = @"<fcpxml version='1.14'><project name='Edit'><sequence duration='24/24s'>"
                                     "<spine><gap duration='1s'/></spine></sequence></project></fcpxml>";

@interface TestExportTimeline : TestTimeline
@property (copy) NSString *displayName, *projectUID;
@property (strong) NSURL *originalMediaURL;
@property SpliceKit_CMTime duration;
@property (strong) id anchoredSequence;
@end
@implementation TestExportTimeline
- (id)sequence { return self.anchoredSequence ?: self; }
@end

// Like FFAnchoredSequence in Final Cut Pro 12.4 and 13: a named project with
// no -duration of its own. Only its primary storyline reports one.
@interface TestAnchoredSequence : NSObject
@property (copy) NSString *displayName, *projectUID;
@property (strong) id primaryObject;
@end
@implementation TestAnchoredSequence @end

static NSString *fixtureProject(NSString *resources, NSString *spine) {
    return [NSString stringWithFormat:@"<fcpxml version='1.14'><resources>%@</resources>"
        "<project name='Edit'><sequence duration='1s'><spine>%@</spine></sequence></project></fcpxml>", resources, spine];
}

static void checkXMLStructure(NSString *info, NSString *sidecar) {
    NSString *root = @"<ref-clip ref='m' duration='1s'/>";
    NSString *selfReference = @"<media id='m'><sequence duration='1s'><spine><ref-clip ref='m' duration='1s'/>"
                               "</spine></sequence></media>";
    NSString *cycle = @"<media id='m'><sequence duration='1s'><spine><ref-clip ref='n' duration='1s'/>"
                       "</spine></sequence></media><media id='n'><sequence duration='1s'><spine>"
                       "<ref-clip ref='m' duration='1s'/></spine></sequence></media>";
    NSString *finite = [cycle stringByReplacingOccurrencesOfString:root withString:@"<gap duration='1s'/>"];
    NSString *previous = readExport(info);
    NSDictionary *identity = existingOutput(info);
    NSUInteger projects = imports, clips = clipImports;
    __block NSUInteger writes = 0;
    NSArray *invalid = @[
        fixtureProject(@"", @"<gap offset='0s' duration='1/0s'/>"),
        fixtureProject(@"", @"<gap duration='-1s'/>"),
        fixtureProject(@"", @"<gap offset='0s'/>"),
        fixtureProject(@"", @"<gap duration='1s' offset='1s...'/>"),
        fixtureProject(@"", @"<gap duration='1s'><marker start='1/2147483648s'/></gap>"),
        fixtureProject(@"", @"<gap duration='1s'><clip audioDuration='-1/24s' duration='1s'/></gap>"),
        fixtureProject(@"", @"<transition offset='0s'/>"),
        fixtureProject(@"", @"<clip duration='1s'><timeMap><timept time='0s' value='2/0s'/></timeMap></clip>"),
        fixtureProject(@"", @"<clip duration='1s'><timeMap><timept time='0s'/></timeMap></clip>"),
        fixtureProject(@"", @"<clip duration='1s'><adjust-volume><param><keyframeAnimation>"
                            "<keyframe time='1/0s' value='1dB'/></keyframeAnimation></param></adjust-volume></clip>"),
        fixtureProject(@"<format id='fmt' frameDuration='0s'/>", @"<gap duration='1s'/>"),
        fixtureProject(selfReference, root), fixtureProject(cycle, root),
        fixtureProject([finite stringByReplacingOccurrencesOfString:@"<gap duration='1s'/>"
                                                        withString:@"<gap duration='1/0s'/>"], root)
    ];
    for (NSString *payload in invalid) {
        xmlWriter = ^BOOL(NSURL *url) {
            writes++;
            return [payload writeToURL:url atomically:NO encoding:NSUTF8StringEncoding error:nil];
        };
        CHECK(SpliceKit_handleFCPXMLExport(@{@"path": info, @"replaceExisting": @YES,
                                              @"expectedDestination": identity})[@"error"]);
        CHECK([existingOutput(info) isEqual:identity] && [readExport(info) isEqual:previous]);
        CHECK([readExport(sidecar) isEqual:@"untouched"]);
        CHECK(SpliceKit_handleFCPXMLImport(@{@"xml": payload, @"internal": @YES, @"requireProject": @YES,
                                              @"allowFileFallback": @YES})[@"error"]);
        CHECK(imports == projects && clipImports == clips && !lastImportURL);
    }
    CHECK(writes == invalid.count);
    puts("PASS invalid child times and reachable self or mutual compound cycles preserve the package and skip import");

    NSString *siblings = @"<ref-clip ref='m' duration='1/2s'/><ref-clip ref='m' offset='1/2s' duration='1/2s'/>";
    NSString *overlap = @"<gap offset='0s' duration='1s'><asset-clip ref='a' lane='1' offset='0s' duration='1s'/>"
                         "<asset-clip ref='a' lane='2' offset='1/4s' duration='1/2s'/></gap>";
    for (NSString *payload in @[projectXML, fixtureProject(finite, siblings),
            fixtureProject(@"<asset id='a' start='-1/24s' duration='2s'/>", overlap)]) {
        xmlWriter = ^BOOL(NSURL *url) {
            return [payload writeToURL:url atomically:NO encoding:NSUTF8StringEncoding error:nil];
        };
        NSDictionary *result = SpliceKit_handleFCPXMLExport(@{@"path": info, @"replaceExisting": @YES,
                                                                @"expectedDestination": existingOutput(info)});
        CHECK([result[@"status"] isEqual:@"ok"] && [readExport(info) isEqual:payload]);
        CHECK([readExport(sidecar) isEqual:@"untouched"]);
    }
    xmlWriter = nil;
    CHECK([previous writeToFile:info atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    puts("PASS gap-only, reused finite compounds and overlapping connected clips publish in a package");
}

static void checkXMLRevision(NSString *info, NSString *sidecar) {
    NSString *previous = readExport(info);
    NSString *first = [projectXML stringByReplacingOccurrencesOfString:@"<gap " withString:@"<gap name='京都' "];
    NSString *second = [first stringByReplacingOccurrencesOfString:@"京都" withString:@"東京"];
    CHECK([first writeToFile:info atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    CHECK(!lstat(info.fileSystemRepresentation, &fixedExportStamp));
    freezeExportClock = YES;
    NSDictionary *approval = existingOutput(info);
    CHECK([SpliceKit_XMLApprovedDestination(info.stringByDeletingLastPathComponent) isEqual:approval]);
    __block NSUInteger writes = 0;
    xmlWriter = ^BOOL(NSURL *url) {
        writes++;
        changeExportBytes(info, [second dataUsingEncoding:NSUTF8StringEncoding], approval);
        return [projectXML writeToURL:url atomically:NO encoding:NSUTF8StringEncoding error:nil];
    };
    NSDictionary *replace = @{@"path": info, @"replaceExisting": @YES, @"expectedDestination": approval};
    CHECK([SpliceKit_handleFCPXMLExport(replace)[@"error"] containsString:@"changed during export"]);
    CHECK([SpliceKit_handleFCPXMLExport(replace)[@"error"] containsString:@"changed before export"]);
    CHECK(writes == 1 && [readExport(info) isEqual:second] && [readExport(sidecar) isEqual:@"untouched"]);
    freezeExportClock = NO;
    xmlWriter = ^BOOL(NSURL *url) {
        return [first writeToURL:url atomically:NO encoding:NSUTF8StringEncoding error:nil];
    };
    NSDictionary *result = SpliceKit_handleFCPXMLExport(@{@"path": info, @"replaceExisting": @YES,
                                                            @"expectedDestination": existingOutput(info)});
    CHECK([result[@"fileIdentity"] isEqual:existingOutput(info)] && [readExport(info) isEqual:first]);
    CHECK(!lstat(info.fileSystemRepresentation, &fixedExportStamp));
    freezeExportClock = YES;
    changeExportBytes(info, [second dataUsingEncoding:NSUTF8StringEncoding], result[@"fileIdentity"]);
    NSString *copy = [info.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent
                         stringByAppendingPathComponent:@"changed.fcpxml"];
    CHECK(SpliceKit_publishFCPXMLCopy(result, copy, nil)[@"error"] && ![NSFileManager.defaultManager fileExistsAtPath:copy]);
    SpliceKit_removeXMLCapture(result);
    CHECK([readExport(info) isEqual:second] && [readExport(sidecar) isEqual:@"untouched"]);
    freezeExportClock = NO;
    // A validator must not certify bytes that changed while it was reading.
    // Cross the production digest buffer boundary and alter only the last cut.
    NSString *padding = [@"" stringByPaddingToLength:40000 withString:@" " startingAtIndex:0];
    NSString *large = [padding stringByAppendingString:first];
    NSData *different = [[padding stringByAppendingString:second] dataUsingEncoding:NSUTF8StringEncoding];
    __block NSString *changedStage = nil;
    NSDictionary *tampered = SpliceKit_exportFile(info, @"fcpxml", @YES, existingOutput(info),
        NSProcessInfo.processInfo.systemUptime + 5, nil, ^NSString *(NSString *stage) {
            CHECK([large writeToFile:stage atomically:NO encoding:NSUTF8StringEncoding error:nil]);
            return nil;
        }, ^NSString *(NSString *stage, NSDictionary *candidate) {
            changedStage = stage;
            CHECK(!lstat(stage.fileSystemRepresentation, &fixedExportStamp));
            freezeExportClock = YES;
            changeExportBytes(stage, different, candidate);
            return nil;
        });
    freezeExportClock = NO;
    CHECK([tampered[@"error"] containsString:@"staged output changed"]);
    CHECK([tampered[@"stagingPath"] isEqual:changedStage] && [tampered[@"error"] containsString:changedStage]);
    CHECK([[NSData dataWithContentsOfFile:changedStage] isEqual:different]);
    CHECK([readExport(info) isEqual:second] && [readExport(sidecar) isEqual:@"untouched"]);
    xmlWriter = nil;
    CHECK([previous writeToFile:info atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    puts("PASS equal-stamp XML saves survive stale approval, mid-export edits and stale menu capture cleanup");
}

static void checkXMLExchange(NSString *info, NSString *sidecar) {
    NSString *package = info.stringByDeletingLastPathComponent;
    NSString *plain = [package.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"Approved.xml"];
    NSString *original = readExport(info);
    NSString *latest = [original stringByReplacingOccurrencesOfString:@"Previous" withString:@"New Edit"];
    CHECK([original writeToFile:plain atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    xmlWriter = ^BOOL(NSURL *url) {
        return [projectXML writeToURL:url atomically:NO encoding:NSUTF8StringEncoding error:nil];
    };
    for (NSString *target in @[plain, info]) {
        NSDictionary *approval = existingOutput(target);
        CHECK(!lstat(target.fileSystemRepresentation, &fixedExportStamp));
        freezeExportClock = YES;
        beforeExportRename = ^(unsigned int flags) {
            CHECK(flags == RENAME_SWAP);
            if ([target isEqual:plain])
                CHECK([latest writeToFile:target atomically:YES encoding:NSUTF8StringEncoding error:nil]);
            else
                changeExportBytes(target, [latest dataUsingEncoding:NSUTF8StringEncoding], approval);
        };
        NSDictionary *response = SpliceKit_handleRequest(decodedExport([target isEqual:plain] ? target : package, approval));
        beforeExportRename = nil;
        freezeExportClock = NO;
        CHECK(!response[@"result"] && [response[@"error"][@"code"] isEqual:@(-32000)]);
        NSDictionary *failure = response[@"error"][@"data"];
        NSString *recovery = checkExchangeConflict(failure, target);
        CHECK([response[@"error"][@"message"] isEqual:failure[@"error"]]);
        CHECK([readExport(target) isEqual:projectXML] && [readExport(recovery) isEqual:latest]);
        CHECK(![recovery.stringByResolvingSymlinksInPath hasPrefix:package.stringByResolvingSymlinksInPath]);
        CHECK([readExport(sidecar) isEqual:@"untouched"]);
        CHECK([NSFileManager.defaultManager contentsOfDirectoryAtPath:package error:nil].count == 2);
    }
    puts("PASS XML and package exchanges retain a racing save after comparison including equal-stamp in-place edits");

    // A second independent save after the exchange must survive too. Restoring
    // the original path from the private entry would clobber this version.
    NSDictionary *capture = SpliceKit_handleFCPXMLExport(@{});
    CHECK([capture[@"status"] isEqual:@"ok"]);
    beforeExportRename = ^(unsigned int flags) {
        CHECK(flags == RENAME_SWAP);
        CHECK([latest writeToFile:info atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    };
    afterExportRename = ^{
        CHECK([original writeToFile:info atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    };
    NSDictionary *conflict = SpliceKit_publishFCPXMLCopy(capture, package, existingOutput(info));
    beforeExportRename = nil;
    afterExportRename = nil;
    CHECK([readExport(checkExchangeConflict(conflict, info)) isEqual:latest]);
    CHECK([readExport(info) isEqual:original] && [readExport(sidecar) isEqual:@"untouched"]);
    __block NSUInteger withdrawals = 0;
    beforeExportRename = ^(unsigned int flags) {
        CHECK(flags == RENAME_EXCL);
        if (withdrawals++ == 0)
            CHECK([latest writeToFile:capture[@"path"] atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    };
    SpliceKit_removeXMLCapture(capture);
    beforeExportRename = nil;
    CHECK([readExport(capture[@"path"]) isEqual:latest]);
    CHECK([NSFileManager.defaultManager removeItemAtPath:capture[@"path"] error:nil]);
    puts("PASS menu XML conflict leaves the displaced save and subsequent destination edit intact");

    NSDictionary *approved = existingOutput(plain);
    refuseExportSwap = YES;
    NSDictionary *refusal = SpliceKit_handleRequest(decodedExport(plain, approved));
    refuseExportSwap = NO;
    CHECK([refusal[@"error"][@"message"] containsString:@"fresh filename"] && !refusal[@"result"]);
    CHECK([existingOutput(plain) isEqual:approved]);
    NSFileHandle *writer = [NSFileHandle fileHandleForWritingAtPath:plain];
    CHECK(writer);
    NSDictionary *success = SpliceKit_handleRequest(decodedExport(plain, approved))[@"result"];
    NSString *recovery = success[@"recoveryPath"];
    CHECK([success[@"fileExchangeVerified"] isEqual:@YES] && !success[@"stagingPath"]);
    CHECK([success[@"fileIdentity"] isEqual:existingOutput(plain)]);
    CHECK([existingOutput(recovery)[@"inode"] isEqual:approved[@"inode"]]);
    [writer truncateFileAtOffset:0];
    [writer writeData:[latest dataUsingEncoding:NSUTF8StringEncoding]];
    [writer closeFile];
    CHECK([readExport(recovery) isEqual:latest] && [readExport(plain) isEqual:projectXML]);
    xmlWriter = nil;
    puts("PASS unavailable swaps require a fresh name and successful replacements keep a late descriptor write");
}

static NSString *checkRetainedStage(NSDictionary *response) {
    NSDictionary *error = response[@"error"];
    NSDictionary *failure = error[@"data"];
    NSString *stage = failure[@"stagingPath"];
    CHECK(!response[@"result"] && [error[@"code"] isEqual:@(-32000)]);
    CHECK(stage.length && [error[@"message"] isEqual:failure[@"error"]] && [failure[@"error"] containsString:stage]);
    CHECK(!failure[@"recoveryPath"] && !failure[@"fileExchangeVerified"] && !failure[@"fileIdentity"]);
    return stage;
}

static void checkRetainedXML(NSString *info, NSString *sidecar) {
    NSFileManager *files = NSFileManager.defaultManager;
    NSString *package = info.stringByDeletingLastPathComponent;
    NSDictionary *previous = existingOutput(info);
    for (NSString *mode in @[@"empty", @"expired", @"invalid", @"changed", @"occupied", @"moved"]) {
        __block NSString *stage = nil, *moved = nil;
        __block NSUInteger writes = 0, withdrawals = 0;
        NSString *payload = [mode isEqual:@"empty"] ? @"" : [mode isEqual:@"expired"] ? projectXML : @"<other/>";
        xmlWriter = ^BOOL(NSURL *url) {
            writes++;
            stage = url.path;
            CHECK([payload writeToURL:url atomically:NO encoding:NSUTF8StringEncoding error:nil]);
            if ([mode isEqual:@"moved"]) {
                NSString *folder = stage.stringByDeletingLastPathComponent;
                NSString *other = [folder stringByAppendingString:@"-moved"];
                CHECK([files moveItemAtPath:folder toPath:other error:nil]);
                moved = [other stringByAppendingPathComponent:stage.lastPathComponent];
                CHECK([files createDirectoryAtPath:folder withIntermediateDirectories:NO attributes:nil error:nil]);
                CHECK([@"unrelated" writeToFile:stage atomically:NO encoding:NSUTF8StringEncoding error:nil]);
            }
            expireExportVerification = [mode isEqual:@"expired"];
            return YES;
        };
        BOOL race = [mode isEqual:@"changed"] || [mode isEqual:@"occupied"];
        if (race) {
            beforeExportRename = ^(unsigned int flags) {
                CHECK(flags == RENAME_EXCL);
                if (withdrawals++ == 0)
                    CHECK([@"first save" writeToFile:stage atomically:YES encoding:NSUTF8StringEncoding error:nil]);
            };
            afterExportRename = ^{
                if (withdrawals == 1 && [mode isEqual:@"occupied"])
                    CHECK([@"second save" writeToFile:stage atomically:NO encoding:NSUTF8StringEncoding error:nil]);
            };
        }
        NSDictionary *response = SpliceKit_handleRequest(decodedExport(package, previous));
        expireExportVerification = NO;
        beforeExportRename = nil;
        afterExportRename = nil;
        CHECK(writes == 1 && stage && !response[@"result"] && response[@"error"]);
        CHECK([existingOutput(info) isEqual:previous] && [readExport(sidecar) isEqual:@"untouched"]);
        CHECK([files contentsOfDirectoryAtPath:package error:nil].count == 2);
        if ([mode isEqual:@"invalid"]) {
            CHECK(!response[@"error"][@"data"] && ![response[@"error"][@"message"] containsString:stage]);
            CHECK(![files fileExistsAtPath:stage.stringByDeletingLastPathComponent]);
            continue;
        }
        NSString *retained = checkRetainedStage(response);
        CHECK(![retained.stringByResolvingSymlinksInPath hasPrefix:package.stringByResolvingSymlinksInPath]);
        if (moved) {
            CHECK([retained.stringByResolvingSymlinksInPath isEqual:moved.stringByResolvingSymlinksInPath]);
            CHECK([readExport(retained) isEqual:payload] && [readExport(stage) isEqual:@"unrelated"]);
            continue;
        }
        CHECK([readExport(retained) isEqual:(race ? @"first save" : payload)]);
        if (race) CHECK(withdrawals == 2);
        else CHECK([response[@"error"][@"message"] containsString:
                    [mode isEqual:@"empty"] ? @"nonempty regular file" : @"Cannot verify the staged output"]);
        if ([mode isEqual:@"occupied"]) {
            CHECK(![retained isEqual:stage] && [readExport(stage) isEqual:@"second save"]);
        } else CHECK([retained isEqual:stage]);
    }
    xmlWriter = nil;
    puts("PASS XML RPC locates empty and expired stages, removes only verified output and preserves saves racing cleanup");
}

static void checkXMLExports(void) {
    TestTimeline *previousTimeline = timeline;
    TestExportTimeline *editor = [TestExportTimeline new];
    editor.displayName = @"Edit";
    editor.duration = (SpliceKit_CMTime){1, 1, 1, 0};
    timeline = editor;
    NSFileManager *files = NSFileManager.defaultManager;
    NSString *folder = testExportFolder();
    NSString *package = [folder stringByAppendingPathComponent:@"Edit.fcpxmld"];
    NSString *info = [package stringByAppendingPathComponent:@"Info.fcpxml"];
    NSString *sidecar = [package stringByAppendingPathComponent:@"keep.xml"];
    NSString *previous = [projectXML stringByReplacingOccurrencesOfString:@"Edit" withString:@"Previous"];
    CHECK([files createDirectoryAtPath:package withIntermediateDirectories:NO attributes:nil error:nil]);
    CHECK([previous writeToFile:info atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    CHECK([@"untouched" writeToFile:sidecar atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    checkXMLStructure(info, sidecar);
    checkXMLRevision(info, sidecar);
    checkXMLExchange(info, sidecar);
    checkRetainedXML(info, sidecar);
    NSDictionary *identity = existingOutput(info);
    NSDictionary *replace = @{@"path": info, @"replaceExisting": @YES, @"expectedDestination": identity};
    NSString *dangling = [projectXML stringByReplacingOccurrencesOfString:@"<gap duration='1s'/>"
                                                             withString:@"<asset-clip ref='r42' duration='1s'/>"];
    NSString *wrongType = [dangling stringByReplacingOccurrencesOfString:@"<project"
        withString:@"<resources><format id='r42'/></resources><project"];
    NSString *aliasSource = [dangling stringByReplacingOccurrencesOfString:@"<project"
        withString:@"<resources><asset id='r42' src='Info.fcpxml'/></resources><project"];
    __block NSUInteger writes = 0;
    for (NSString *payload in @[@"false", @"no write", @"", @"<fcpxml>", @"<other/>", @"<fcpxml/>",
            @"<fcpxml><project><sequence/></project></fcpxml>", dangling, wrongType, aliasSource, previous,
            [projectXML stringByReplacingOccurrencesOfString:@"24/24s" withString:@"23/24s"],
            [projectXML stringByReplacingOccurrencesOfString:@"24/24s" withString:@"1/0s"],
            [projectXML stringByReplacingOccurrencesOfString:@"<gap duration='1s'/>" withString:@""],
            [projectXML stringByReplacingOccurrencesOfString:@"</fcpxml>" withString:
                @"<project name='Extra'><sequence><spine/></sequence></project></fcpxml>"]]) {
        xmlWriter = ^BOOL(NSURL *url) {
            writes++;
            CHECK(![url.path isEqual:info] && ![files fileExistsAtPath:url.path]);
            if ([payload isEqual:@"no write"]) return YES;
            CHECK([payload writeToURL:url atomically:NO encoding:NSUTF8StringEncoding error:nil]);
            return ![payload isEqual:@"false"];
        };
        NSUInteger before = writes;
        CHECK(SpliceKit_handleFCPXMLExport(replace)[@"error"] && writes == before + 1);
        CHECK([existingOutput(info) isEqual:identity] && [readExport(info) isEqual:previous]);
        CHECK([readExport(sidecar) isEqual:@"untouched"] && [files contentsOfDirectoryAtPath:package error:nil].count == 2);
    }
    puts("PASS partial, dangling, mistyped, stale and wrong-duration XML leave the previous project intact");

    xmlWriter = ^BOOL(NSURL *url) {
        writes++;
        return [projectXML writeToURL:url atomically:NO encoding:NSUTF8StringEncoding error:nil];
    };
    NSUInteger before = writes;
    NSString *movie = [folder stringByAppendingPathComponent:@"interview.mov"];
    NSString *disguised = [folder stringByAppendingPathComponent:@"movie.xml"];
    for (NSString *path in @[movie, disguised]) {
        CHECK([@"footage" writeToFile:path atomically:NO encoding:NSUTF8StringEncoding error:nil]);
        NSDictionary *original = existingOutput(path);
        CHECK(SpliceKit_handleFCPXMLExport(@{@"path": path})[@"error"]);
        CHECK(SpliceKit_handleFCPXMLExport(@{@"path": path, @"replaceExisting": @YES,
                                            @"expectedDestination": original})[@"error"]);
        CHECK([existingOutput(path) isEqual:original] && [readExport(path) isEqual:@"footage"]);
    }
    CHECK(SpliceKit_handleFCPXMLExport(@{@"path": folder})[@"error"]);
    CHECK(SpliceKit_handleFCPXMLExport(@{@"path": info})[@"error"]);
    CHECK(SpliceKit_handleFCPXMLExport(@{@"path": info, @"replaceExisting": @NO})[@"error"]);
    CHECK(SpliceKit_handleFCPXMLExport(@{@"path": sidecar, @"replaceExisting": @YES})[@"error"]);
    CHECK(SpliceKit_handleFCPXMLExport(@{@"path": info, @"replaceExisting": @1})[@"error"]);
    checkDestinationIntegers(info);
    void (^rejectDestination)(id) = ^(id expected) {
        NSDictionary *reply = SpliceKit_handleRequest(decodedExport(info, expected));
        CHECK(!reply[@"result"] && [reply[@"error"][@"code"] isEqual:@(-32000)]);
        CHECK([reply[@"error"][@"message"] hasPrefix:@"Destination changed before export"]);
        CHECK(writes == before && [existingOutput(info) isEqual:identity] && [readExport(info) isEqual:previous]);
        CHECK([readExport(sidecar) isEqual:@"untouched"] && [files contentsOfDirectoryAtPath:package error:nil].count == 2);
    };
    rejectDestination(@[]);
    CHECK(SpliceKit_handleFCPXMLExport(@{@"path": info, @"replaceExisting": @YES})[@"error"] && writes == before);
    NSMutableDictionary *legacy = [identity mutableCopy];
    [legacy removeObjectForKey:@"sha256"];
    rejectDestination(legacy);
    for (id invalid in @[[identity[@"sha256"] uppercaseString], @"", @"xyz", @YES, NSNull.null]) {
        legacy[@"sha256"] = invalid;
        rejectDestination(legacy);
    }
    for (NSString *key in @[@"device", @"inode", @"size", @"mtimeNS", @"ctimeNS"]) {
        NSMutableDictionary *changed = [identity mutableCopy];
        [changed removeObjectForKey:key];
        rejectDestination(changed);
        for (id invalid in @[@([identity[key] longLongValue] + 1), [identity[key] stringValue], @YES, NSNull.null, @1.5]) {
            changed[key] = invalid;
            rejectDestination(changed);
        }
    }
    NSString *linkPath = [folder stringByAppendingPathComponent:@"link.fcpxml"];
    CHECK([files createSymbolicLinkAtPath:linkPath withDestinationPath:info error:nil]);
    CHECK(SpliceKit_handleFCPXMLExport(@{@"path": linkPath, @"replaceExisting": @YES})[@"error"]);
    editor.originalMediaURL = [NSURL fileURLWithPath:linkPath];
    CHECK(SpliceKit_handleFCPXMLExport(replace)[@"error"]);
    editor.originalMediaURL = nil;
    CHECK(writes == before && [existingOutput(info) isEqual:identity]);
    timeoutMain = YES;
    CHECK(SpliceKit_handleFCPXMLExport(replace)[@"error"]);
    timeoutMain = NO;
    CHECK(deferredMain);
    deferredMain();
    deferredMain = nil;
    CHECK(writes == before && [readExport(info) isEqual:previous]);
    editor.projectUID = @"Expected";
    CHECK(SpliceKit_handleFCPXMLExport(replace)[@"error"] && [existingOutput(info) isEqual:identity]);
    editor.projectUID = nil;
    // The positive case uses the actual file's recorded precision, including
    // whole-second timestamps on a coarse volume.
    NSUInteger beforePublish = writes;
    NSDictionary *published = SpliceKit_handleRequest(decodedExport(info, identity))[@"result"];
    CHECK(writes == beforePublish + 1 && [readExport(sidecar) isEqual:@"untouched"]);
    CHECK([published[@"status"] isEqual:@"ok"] && [published[@"bytes"] unsignedIntegerValue] == projectXML.length);
    CHECK([published[@"projectName"] isEqual:@"Edit"] && [published[@"durationSeconds"] isEqual:@1]);
    CHECK([published[@"path"] isEqual:info] && [readExport(info) isEqual:projectXML]);
    CHECK([published[@"fileIdentity"] isEqual:existingOutput(info)]);
    CHECK([published[@"fileExchangeVerified"] isEqual:@YES] && [readExport(published[@"recoveryPath"]) isEqual:previous]);
    puts("PASS fcpxml.export decodes exact destination integers and rejects invalid stamps before writing");
    CHECK(SpliceKit_handleFCPXMLExport(replace)[@"error"]);
    NSString *plain = [folder stringByAppendingPathComponent:@"Cut.xml"];
    NSDictionary *capture = SpliceKit_handleFCPXMLExport(@{@"path": plain});
    CHECK([capture[@"status"] isEqual:@"ok"]);
    CHECK([capture[@"fileIdentity"] isEqual:existingOutput(plain)]);
    NSDictionary *approval = SpliceKit_XMLApprovedDestination(package);
    CHECK([SpliceKit_publishFCPXMLCopy(capture, package, approval)[@"status"] isEqual:@"ok"]);
    CHECK(SpliceKit_publishFCPXMLCopy(capture, package, approval)[@"error"]);
    CHECK([dangling writeToFile:plain atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    CHECK(SpliceKit_publishFCPXMLCopy(capture, package, SpliceKit_XMLApprovedDestination(package))[@"error"]);
    SpliceKit_removeXMLCapture(capture);
    CHECK([readExport(plain) isEqual:dangling]);
    CHECK([readExport(info) isEqual:projectXML] && [readExport(sidecar) isEqual:@"untouched"]);
    CHECK([files contentsOfDirectoryAtPath:package error:nil].count == 2);
    puts("PASS footage, source aliases, changed captures, package siblings and initial file identities are protected");

    NSString *initiallyAbsent = [folder stringByAppendingPathComponent:@"Created.fcpxml"];
    xmlWriter = ^BOOL(NSURL *url) {
        CHECK([previous writeToFile:initiallyAbsent atomically:NO encoding:NSUTF8StringEncoding error:nil]);
        return [projectXML writeToURL:url atomically:NO encoding:NSUTF8StringEncoding error:nil];
    };
    CHECK(SpliceKit_handleFCPXMLExport(@{@"path": initiallyAbsent, @"replaceExisting": @YES})[@"error"]);
    CHECK([readExport(initiallyAbsent) isEqual:previous]);
    CHECK([files removeItemAtPath:initiallyAbsent error:nil]);
    xmlWriter = ^BOOL(NSURL *url) {
        editor.displayName = @"Another edit";
        return [projectXML writeToURL:url atomically:NO encoding:NSUTF8StringEncoding error:nil];
    };
    CHECK(SpliceKit_handleFCPXMLExport(@{@"path": initiallyAbsent})[@"error"] && ![files fileExistsAtPath:initiallyAbsent]);
    editor.displayName = @"Edit";
    editor.duration = (SpliceKit_CMTime){0, 1, 1, 0};
    xmlWriter = ^BOOL(NSURL *url) {
        NSString *empty = @"<fcpxml><project name='Edit'><sequence duration='0s'><spine/></sequence></project></fcpxml>";
        return [empty writeToURL:url atomically:NO encoding:NSUTF8StringEncoding error:nil];
    };
    NSDictionary *empty = SpliceKit_handleFCPXMLExport(@{@"path": initiallyAbsent});
    CHECK([empty[@"status"] isEqual:@"ok"] && [empty[@"durationSeconds"] isEqual:@0]);
    editor.duration = (SpliceKit_CMTime){1, 1, 1, 0};
    puts("PASS new files publish exclusively, project changes abort and empty projects remain exportable");

    TestAnchoredSequence *anchored = [TestAnchoredSequence new];
    anchored.displayName = @"Edit";
    CHECK(![anchored respondsToSelector:@selector(duration)]);
    editor.anchoredSequence = anchored;
    __typeof__(xmlWriter) priorWriter = xmlWriter;
    xmlWriter = ^BOOL(NSURL *url) {
        return [projectXML writeToURL:url atomically:NO encoding:NSUTF8StringEncoding error:nil];
    };
    NSString *storyline = [folder stringByAppendingPathComponent:@"Storyline.fcpxml"];
    CHECK([SpliceKit_handleFCPXMLExport(@{@"path": storyline})[@"error"] containsString:@"verifiable duration"]);
    CHECK(![files fileExistsAtPath:storyline]);
    anchored.primaryObject = editor;
    NSDictionary *fromStoryline = SpliceKit_handleFCPXMLExport(@{@"path": storyline});
    CHECK([fromStoryline[@"status"] isEqual:@"ok"] && [fromStoryline[@"durationSeconds"] isEqual:@1]);
    CHECK([fromStoryline[@"projectName"] isEqual:@"Edit"] && [readExport(storyline) isEqual:projectXML]);
    NSString *longer = [folder stringByAppendingPathComponent:@"Longer.fcpxml"];
    editor.duration = (SpliceKit_CMTime){2, 1, 1, 0};
    CHECK([SpliceKit_handleFCPXMLExport(@{@"path": longer})[@"error"] containsString:@"duration"]);
    CHECK(![files fileExistsAtPath:longer]);
    editor.duration = (SpliceKit_CMTime){1, 1, 1, 0};
    editor.anchoredSequence = nil;
    xmlWriter = priorWriter;
    puts("PASS a sequence without -duration exports with its primary storyline duration and still checks it");

    NSString *newPackage = [folder stringByAppendingPathComponent:@"New.fcpxmld"];
    CHECK(SpliceKit_handleFCPXMLExport(@{@"path": newPackage})[@"error"] && ![files fileExistsAtPath:newPackage]);
    NSString *winner = [projectXML stringByReplacingOccurrencesOfString:@"1.14" withString:@"1.13"];
    xmlWriter = ^BOOL(NSURL *url) {
        return [winner writeToURL:url atomically:NO encoding:NSUTF8StringEncoding error:nil];
    };
    NSDictionary *newCapture = SpliceKit_handleFCPXMLExport(@{@"path": newPackage});
    CHECK([newCapture[@"status"] isEqual:@"ok"]);
    CHECK([newCapture[@"path"] isEqual:[newPackage stringByAppendingPathComponent:@"Info.fcpxml"]]);
    CHECK([readExport(newCapture[@"path"]) isEqual:winner]);
    puts("PASS direct package creation returns the exact verified XML file path");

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
    NSDictionary *approved = existingOutput(info);
    dispatch_group_async(jobs, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        CHECK(SpliceKit_handleFCPXMLExport(@{@"path": info, @"replaceExisting": @YES,
                                            @"expectedDestination": approved})[@"error"]);
    });
    CHECK(!dispatch_semaphore_wait(started, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)));
    NSDictionary *second = SpliceKit_publishFCPXMLCopy(newCapture, package, SpliceKit_XMLApprovedDestination(package));
    CHECK([second[@"status"] isEqual:@"ok"]);
    dispatch_semaphore_signal(proceed);
    CHECK(!dispatch_group_wait(jobs, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)));
    CHECK([readExport(info) isEqual:winner] && [readExport(sidecar) isEqual:@"untouched"]);
    CHECK([files contentsOfDirectoryAtPath:package error:nil].count == 2);
    NSString *nested = [package stringByAppendingPathComponent:@"Other"];
    CHECK([files createDirectoryAtPath:nested withIntermediateDirectories:NO attributes:nil error:nil]);
    CHECK(SpliceKit_handleFCPXMLExport(@{@"path": [nested stringByAppendingPathComponent:@"Info.fcpxml"]})[@"error"]);
    CHECK(![files contentsOfDirectoryAtPath:nested error:nil].count);
    xmlWriter = nil;
    timeline = previousTimeline;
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
static NSString *expiredMusicPath;
static NSData *expiredMusicBytes;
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
    if ([musicMode isEqual:@"valid"] || [musicMode isEqual:@"expired"]) {
        // One second of unsigned PCM at 8000 Hz. Exercise the real decoder.
        const uint8_t header[] = {
            'R','I','F','F', 0x64,0x1f,0,0, 'W','A','V','E', 'f','m','t',' ', 16,0,0,0,
            1,0,1,0, 0x40,0x1f,0,0, 0x40,0x1f,0,0, 1,0,8,0, 'd','a','t','a', 0x40,0x1f,0,0
        };
        NSMutableData *wav = [NSMutableData dataWithLength:sizeof(header) + 8000];
        memcpy(wav.mutableBytes, header, sizeof(header));
        memset((uint8_t *)wav.mutableBytes + sizeof(header), 128, 8000);
        CHECK([wav writeToURL:self.outputURL atomically:NO]);
        if ([musicMode isEqual:@"expired"]) {
            expiredMusicPath = self.outputURL.path;
            expiredMusicBytes = wav;
            expireExportVerification = YES;
        }
    } else if (![musicMode isEqual:@"missing"]) {
        CHECK([@"partial" writeToURL:self.outputURL atomically:NO encoding:NSUTF8StringEncoding error:nil]);
    }
    if ([musicMode isEqual:@"late"]) lateCompletion = completion;
    else completion();
}
@end

// Remove only entries deliberately created and identified by this fixture so
// the next preparation can still check that it precedes creation of a stage.
static void removeMusicFixture(NSString *folder, NSString *entry, NSData *expected) {
    NSString *privateFolder = entry.stringByDeletingLastPathComponent;
    CHECK([privateFolder.stringByDeletingLastPathComponent.stringByResolvingSymlinksInPath
        isEqual:folder.stringByResolvingSymlinksInPath] && [privateFolder.lastPathComponent hasPrefix:@".splicekit-"]);
    CHECK([[NSData dataWithContentsOfFile:entry] isEqual:expected]);
    CHECK([NSFileManager.defaultManager removeItemAtPath:entry error:nil] && !rmdir(privateFolder.fileSystemRepresentation));
}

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
    __block BOOL prepared = NO;
    song.onPrepare = ^{ prepared = YES; };
    CHECK(SpliceKit_renderMusic(params, TestMusicSession.class, 5)[@"error"] && !prepared);
    NSMutableDictionary *legacy = [existingOutput(path) mutableCopy];
    [legacy removeObjectForKey:@"sha256"];
    params[@"expectedDestination"] = legacy;
    CHECK(SpliceKit_renderMusic(params, TestMusicSession.class, 5)[@"error"] && !prepared);
    params[@"expectedDestination"] = existingOutput(path);
    song.onPrepare = nil;
    for (NSNumber *direct in @[@YES, @NO]) {
        song.directAsset = direct.boolValue;
        CHECK([SpliceKit_renderMusic(params, TestMusicSession.class, 5)[@"error"] containsString:@"over source media"]);
    }
    NSString *alias = [folder stringByAppendingPathComponent:@"source.wav"];
    CHECK([files linkItemAtPath:path toPath:alias error:nil]);
    params[@"expectedDestination"] = existingOutput(path);
    song.sourceURL = [NSURL fileURLWithPath:alias];
    CHECK([SpliceKit_renderMusic(params, TestMusicSession.class, 5)[@"error"] containsString:@"over source media"]);
    CHECK([files removeItemAtPath:alias error:nil]);
    params[@"expectedDestination"] = existingOutput(path);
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
        NSDictionary *failure = SpliceKit_renderMusic(params, TestMusicSession.class, [mode isEqual:@"late"] ? 0.25 : 5);
        CHECK(failure[@"error"] && [readExport(path) isEqual:@"old"]);
        if ([mode isEqual:@"late"]) {
            CHECK(cancelledMusic && lateCompletion);
            lateCompletion();
            lateCompletion = nil;
        }
        if ([mode isEqual:@"failed"] || [mode isEqual:@"late"]) {
            CHECK([failure[@"error"] containsString:failure[@"stagingPath"]]);
            removeMusicFixture(folder, failure[@"stagingPath"], [@"partial" dataUsingEncoding:NSUTF8StringEncoding]);
        } else CHECK(!failure[@"stagingPath"]);
        CHECK([readExport(path) isEqual:@"old"] && [files contentsOfDirectoryAtPath:folder error:nil].count == 2);
    }
    musicMode = @"expired";
    cancelledMusic = NO;
    NSUInteger previousSessions = musicSessions;
    NSDictionary *expired = SpliceKit_handleRequest(@{@"method": @"flexmusic.renderToFile", @"params": params});
    expireExportVerification = NO;
    NSString *retained = checkRetainedStage(expired);
    CHECK(musicSessions == previousSessions + 1 && !cancelledMusic);
    CHECK([expired[@"error"][@"message"] containsString:@"Cannot verify the staged output"]);
    CHECK([retained isEqual:expiredMusicPath] && expiredMusicBytes.length == 8044);
    CHECK([existingOutput(path) isEqual:params[@"expectedDestination"]] && [readExport(path) isEqual:@"old"]);
    CHECK([readExport(alias) isEqual:@"original"]);
    removeMusicFixture(folder, retained, expiredMusicBytes);
    expiredMusicBytes = nil;
    expiredMusicPath = nil;
    puts("PASS music RPC reports a completed WAV whose verification expired and keeps destination and source intact");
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
    CHECK([result[@"fileIdentity"] isEqual:existingOutput(path)]);
    CHECK([result[@"fileExchangeVerified"] isEqual:@YES]);
    removeMusicFixture(folder, result[@"recoveryPath"], [@"newer" dataUsingEncoding:NSUTF8StringEncoding]);
    NSDictionary *approval = result[@"fileIdentity"];
    CHECK(!lstat(path.fileSystemRepresentation, &fixedExportStamp));
    freezeExportClock = YES;
    NSMutableData *newPCM = [NSMutableData dataWithContentsOfFile:path];
    memset((uint8_t *)newPCM.mutableBytes + 44, 196, 4000);
    params[@"expectedDestination"] = approval;
    song.onPrepare = ^{ changeExportBytes(path, newPCM, approval); };
    NSUInteger sessions = musicSessions;
    CHECK([SpliceKit_renderMusic(params, TestMusicSession.class, 5)[@"error"] containsString:@"changed during export"]);
    CHECK([SpliceKit_renderMusic(params, TestMusicSession.class, 5)[@"error"] containsString:@"changed before export"]);
    CHECK(musicSessions == sessions + 1 && [[NSData dataWithContentsOfFile:path] isEqual:newPCM]);
    CHECK([readExport(alias) isEqual:@"original"] && [files contentsOfDirectoryAtPath:folder error:nil].count == 2);
    song.onPrepare = nil;
    freezeExportClock = NO;
    puts("PASS rendered audio reports committed bytes and preserves equal-stamp PCM changes");
    NSData *approvedPCM = [newPCM copy];
    NSDictionary *approvedWAV = existingOutput(path);
    params[@"expectedDestination"] = approvedWAV;
    CHECK(!lstat(path.fileSystemRepresentation, &fixedExportStamp));
    freezeExportClock = YES;
    memset((uint8_t *)newPCM.mutableBytes + 44, 96, 4000);
    beforeExportRename = ^(unsigned int flags) {
        CHECK(flags == RENAME_SWAP);
        changeExportBytes(path, newPCM, approvedWAV);
    };
    NSDictionary *conflict = SpliceKit_renderMusic(params, TestMusicSession.class, 5);
    beforeExportRename = nil;
    freezeExportClock = NO;
    NSString *recovery = checkExchangeConflict(conflict, path);
    CHECK(![newPCM isEqual:approvedPCM] && [existingOutput(path)[@"sha256"] isEqual:approval[@"sha256"]]);
    CHECK([existingOutput(recovery)[@"inode"] isEqual:approvedWAV[@"inode"]]);
    removeMusicFixture(folder, recovery, newPCM);
    CHECK([readExport(alias) isEqual:@"original"]);
    puts("PASS WAV exchange checks actual displaced PCM after final comparison and retains conflicting bytes");
    [params removeObjectForKey:@"expectedDestination"];
    [params removeObjectForKey:@"replaceExisting"];
    [params removeObjectForKey:@"outputPath"];
    params[@"durationSeconds"] = @1;
    song.fittedMilliseconds = 1000;
    result = SpliceKit_renderMusic(params, TestMusicSession.class, 5);
    CHECK([result[@"status"] isEqual:@"ok"] && [result[@"actualDurationSeconds"] isEqual:@1]);
    CHECK(!result[@"recoveryPath"] && !result[@"fileExchangeVerified"]);
    CHECK([result[@"fileIdentity"] isEqual:existingOutput(result[@"path"])]);
    CHECK([newPCM writeToFile:result[@"path"] atomically:YES]);
    NSDictionary *competitor = existingOutput(result[@"path"]);
    CHECK([result[@"fileSizeBytes"] isEqual:competitor[@"size"]] && ![result[@"fileIdentity"] isEqual:competitor]);
    CHECK([files removeItemAtPath:result[@"path"] error:nil]);
    SpliceKit_releaseHandle(handle);
    CHECK([files removeItemAtPath:folder error:nil]);
    puts("PASS FlexMusic protects existing files, rejects source media, cancels timeout and publishes valid WAV");
}
