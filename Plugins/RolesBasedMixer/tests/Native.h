// Resolve the same public-by-name constant as the production dlsym call.
NSString *kFFAudioClipPrimaryComponentsLayoutKey = @"primary";

@interface FixtureLayout : NSObject
@property (nonatomic) long long layoutMode;
@property NSString *roleUID;
@property FixtureStack *effectStack;
@property (nonatomic) BOOL enabled, refuseMode, refuseMute, throwOnChange;
@property NSInteger begins, ends;
@property BOOL invalidFlags;
@end
@implementation FixtureLayout
- (id)audioComponentsLayoutMap { return self; }
- (id)primaryLayout { return self; }
- (NSArray *)layoutItems { return @[self]; }
- (NSString *)role { return [@"role._" stringByAppendingString:self.roleUID]; }
- (id)willChangeAudioComponentsLayout:(id)flags {
    self.begins++;
    if (![flags isEqual:@{@"FFAudioComponentsChange_FlagsKey": @4}]) self.invalidFlags = YES;
    return self;
}
- (void)didChangeAudioComponentsLayout:(id)token {
    self.ends++;
    if (token != self) self.invalidFlags = YES;
}
- (void)setLayoutMode:(long long)v {
    if (self.throwOnChange) [NSException raise:@"Fixture" format:@"unavailable"];
    if (!self.refuseMode) _layoutMode = v;
}
- (void)setEnabled:(BOOL)v { if (!self.refuseMute) _enabled = v; }
- (id)demandMutableLayoutItemForKey:(NSString *)key layoutItemKey:(id)item {
    return [key isEqual:@"primary"] && item == self ? self : nil;
}
- (id)effectStackForKey:(id)key layoutItemKey:(id)item { return self.effectStack; }
@end

static FixtureLayout *layout(NSString *uid) {
    FixtureLayout *map = [FixtureLayout new];
    map.roleUID = uid; map.enabled = YES;
    map.effectStack = [FixtureStack new]; map.effectStack.gain = 1;
    return map;
}
static BOOL apply(FixtureLayout *map, long long mode, NSString *uid, BOOL mute) {
    FixtureStack *src = [FixtureStack new]; src.gain = 0.6;
    NSDictionary *config = mute ? @{@"silent": @YES} : @{@"stack": src};
    NSString *error = nil;
    NSMutableSet *done = [NSMutableSet set];
    rbn2_applyComponents(map, mode, @{uid: config}, 0, [NSMutableArray array], done, &error);
    return !error && [done containsObject:uid];
}

@interface FixtureLibrary : NSObject
@property NSArray *projects;
@property NSURL *URL;
@end
@implementation FixtureLibrary
- (NSArray *)events { return @[self]; }
@end

@interface FixtureCopyTask : NSObject
@property BOOL isFinished, isCancelled;
@property NSMapTable *oldMediaPersistentIDToNewClipMap;
@end
@implementation FixtureCopyTask
@end
static FixtureCopyTask *fixtureTask;
static id fixturePrepare(id cls, SEL sel, id move, id to, id options, BOOL copy, BOOL snap, BOOL ml, id *err) {
    return fixtureTask;
}
static void nativeTests(void) {
    test("a finished copy fills only its new mapped project and keeps destination settings", ^BOOL{
        FixtureProject *src = project(YES); toggle();
        NSDictionary *saved = file()[@"busses"];
        FixtureProject *existing = project(NO);
        FixtureLibrary *lib = [FixtureLibrary new]; lib.URL = existing.URL; lib.projects = @[existing];
        NSString *existingKey = storeFile();
        NSDictionary *view = @{@"focus":@"mine", @"busses":@{}};
        [NSFileManager.defaultManager createDirectoryAtPath:existingKey.stringByDeletingLastPathComponent
            withIntermediateDirectories:YES attributes:nil error:nil];
        [view writeToFile:existingKey atomically:YES];
        NSMutableDictionary *ticket = [rbdup_capture(src, lib, YES) mutableCopy];
        FixtureCopyTask *task = [FixtureCopyTask new]; ticket[@"task"] = task;
        task.oldMediaPersistentIDToNewClipMap = NSMapTable.strongToStrongObjectsMapTable;
        [task.oldMediaPersistentIDToNewClipMap setObject:existing forKey:src.persistentID];
        task.isFinished = YES;
        if (!ticket || rbdup_completed(ticket)) return NO;
        FixtureProject *copy = project(NO); copy.URL = lib.URL; copy.mediaIdentifier = @"new-id";
        [view writeToFile:storeFile() atomically:YES];
        lib.projects = @[existing,copy];
        [task.oldMediaPersistentIDToNewClipMap setObject:copy forKey:src.persistentID];
        task.isFinished = NO;
        if (rbdup_completed(ticket)) return NO;
        task.isFinished = YES; task.isCancelled = YES;
        rbdup_finishTransfer(ticket, 7);
        if (![view isEqual:file()]) return NO;
        task.isCancelled = NO; rbdup_finishTransfer(ticket, 7);
        return saved.count == 3 && [saved isEqual:file()[@"busses"]] && [file()[@"focus"] isEqual:@"mine"] &&
            [view isEqual:[NSDictionary dictionaryWithContentsOfFile:existingKey]];
    });
    test("a same-ID move requires a new project in the destination and keeps its source", ^BOOL{
        FixtureProject *src = project(YES); toggle();
        NSString *sourceKey = storeFile(); NSDictionary *saved = file();
        FixtureProject *copy = project(NO);
        FixtureLibrary *lib = [FixtureLibrary new]; lib.URL = copy.URL; lib.projects = @[];
        NSMutableDictionary *ticket = [rbdup_capture(src, lib, NO) mutableCopy];
        FixtureCopyTask *task = [FixtureCopyTask new]; ticket[@"task"] = task;
        task.oldMediaPersistentIDToNewClipMap = NSMapTable.strongToStrongObjectsMapTable;
        [task.oldMediaPersistentIDToNewClipMap setObject:copy forKey:src.persistentID];
        task.isFinished = YES; lib.projects = nil;
        if (rbdup_completed(ticket)) return NO;
        lib.projects = @[copy]; rbdup_finishTransfer(ticket, 7);
        return [saved isEqual:[NSDictionary dictionaryWithContentsOfFile:sourceKey]] &&
            [saved[@"busses"] isEqual:file()[@"busses"]] && file()[kOffRecovery];
    });
    test("a second duplicate of the very same original cannot stand in for the cancelled command", ^BOOL{
        FixtureProject *orig = project(YES);
        FixtureLibrary *lib = [FixtureLibrary new]; lib.URL = orig.URL; lib.projects = @[orig];
        NSSet *before = rbn2_projectSet(lib);
        gRBN2Orig = orig; tRBNTaskCount = 0; tRBNCommand = YES;
        gRBDupOrig = fixturePrepare; fixtureTask = [FixtureCopyTask new];
        fixtureTask.oldMediaPersistentIDToNewClipMap = NSMapTable.strongToStrongObjectsMapTable;
        rbdup_prepareMove(nil, NULL, orig, lib, nil, YES, NO, NO, NULL);
        tRBNCommand = NO;
        FixtureProject *backup = project(YES); backup.URL = orig.URL; backup.mediaIdentifier = @"backup";
        FixtureProject *copy = project(YES); copy.URL = orig.URL; copy.mediaIdentifier = @"requested";
        host = orig; lib.projects = @[orig,backup];
        [fixtureTask.oldMediaPersistentIDToNewClipMap setObject:copy forKey:orig.persistentID];
        fixtureTask.isFinished = YES; fixtureTask.isCancelled = YES;
        BOOL safe = !rbn2_copyCandidate(lib, before, orig);
        fixtureTask.isCancelled = NO;
        safe = safe && !rbn2_copyCandidate(lib, before, orig);
        lib.projects = @[orig,backup,copy];
        safe = safe && rbn2_copyCandidate(lib, before, orig) == copy;
        gRBNTransfer = nil; gRBN2Orig = nil; fixtureTask = nil;
        return safe && !backup.removeCalls && !copy.removeCalls;
    });
    test("Native Mix requests subroles inside and roles outside by named flags", ^BOOL{
        FixtureLayout *inner = layout(@"alice"), *outer = layout(@"dialogue");
        if (!apply(inner, 1, @"alice", NO) || !apply(outer, 2, @"dialogue", NO)) return NO;
        for (FixtureLayout *map in @[inner, outer]) {
            if (map.invalidFlags || map.begins != 2 || map.ends != 2 || map.effectStack.gain != 0.6) return NO;
        }
        return inner.layoutMode == 1 && outer.layoutMode == 2;
    });
    test("mute-only layout change is bracketed and verified", ^BOOL{
        FixtureLayout *map = layout(@"alice");
        map.layoutMode = 1;
        return apply(map, 1, @"alice", YES) && !map.enabled && map.begins == 1 && map.ends == 1 && !map.invalidFlags;
    });
    test("refused layout switch cannot report success", ^BOOL{
        FixtureLayout *map = layout(@"alice"); map.refuseMode = YES;
        return !apply(map, 1, @"alice", NO) && map.effectStack.gain == 1;
    });
    test("throwing layout switch closes the change", ^BOOL{
        FixtureLayout *map = layout(@"alice"); map.throwOnChange = YES;
        return !apply(map, 1, @"alice", NO) && map.begins == 1 && map.ends == 1;
    });
    test("refused mute cannot report success", ^BOOL{
        FixtureLayout *map = layout(@"alice"); map.refuseMute = YES;
        return !apply(map, 1, @"alice", YES);
    });
    test("a refused level copy cannot report success", ^BOOL{
        FixtureLayout *map = layout(@"alice"); map.effectStack.refuseGain = YES;
        return !apply(map, 1, @"alice", NO) && map.effectStack.gain == 1;
    });
    test("a partial UID cannot receive another role's effects", ^BOOL{
        FixtureLayout *map = layout(@"alice-two");
        return !apply(map, 1, @"alice", NO) && map.effectStack.gain == 1;
    });
    test("the edit check retains real media whose filename contains BusSilence", ^BOOL{
        NSXMLElement *asset = rbn_el(@"asset", @{@"name": @"BusSilence"});
        [asset addChild:rbn_el(@"media-rep", @{@"src": @"file:///MyBusSilenceRecording.mov"})];
        return !rbn_isSilentAsset(asset);
    });
    test("a learned ID cannot exclude real media, another representation or a marker", ^BOOL{
        NSXMLElement *asset = rbn_el(@"asset", @{@"uid": @"silence"});
        [asset addChild:rbn_el(@"media-rep", @{@"src": @"file:///Rushes/BusSilence.m4a"})];
        if (rbn_isSilentAsset(asset)) return NO;
        [asset addChild:rbn_el(@"media-rep", @{@"src": [NSURL fileURLWithPath:silenceFile()].absoluteString})];
        NSXMLElement *item = rbn_el(@"asset-clip", @{@"name": @"Mix", @"lane": @"-1"});
        if (rbn_isSilentAsset(asset) || !rbn_mixElement(item)) return NO;
        [item addChild:rbn_el(@"marker", @{})];
        return !rbn_mixElement(item);
    });
    test("an unrelated new project is not the Duplicate result", ^BOOL{
        FixtureProject *orig = project(YES);
        FixtureLibrary *lib = [FixtureLibrary new]; lib.projects = @[orig];
        NSSet *before = rbn2_projectSet(lib);
        FixtureProject *other = project(NO); other.mediaIdentifier = @"unrelated";
        host = orig; lib.projects = @[orig, other];
        gRBNTransfer = nil;
        gRBN2Orig = orig; gRBNBusy = YES; gRBNPlugOff = YES; gEnabled = NO;
        rbn2_waitCopy(lib, before, @"original", @"copy", @{}, @{}, nil, NO, NO, 120);
        return !gRBNBusy && gEnabled && !other.removeCalls && !orig.removeCalls;
    });
    test("unavailable host does not stay busy or disable the mixer", ^BOOL{
        rbn_run(NO);
        return !gRBNBusy && gEnabled;
    });
}
