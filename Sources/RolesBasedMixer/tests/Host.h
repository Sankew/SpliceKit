// Minimal, in-memory implementations of the Final Cut selectors used in these
// tests. RoleBus.m itself is compiled into the test executable. No swizzling.
#import <AppKit/AppKit.h>
#import <CoreMedia/CoreMedia.h>
#import <AudioToolbox/AudioToolbox.h>

static NSMutableDictionary *prefs;
@interface RBDefaults : NSObject
@end
@implementation RBDefaults
+ (instancetype)standardUserDefaults { return [self new]; }
- (void)setObject:(id)v forKey:(NSString *)k { prefs[k] = v; }
- (id)objectForKey:(NSString *)k { return prefs[k]; }
- (void)removeObjectForKey:(NSString *)k { [prefs removeObjectForKey:k]; }
- (void)setBool:(BOOL)v forKey:(NSString *)k { prefs[k] = @(v); }
- (BOOL)boolForKey:(NSString *)k { return [prefs[k] boolValue]; }
- (void)setInteger:(NSInteger)v forKey:(NSString *)k { prefs[k] = @(v); }
- (NSInteger)integerForKey:(NSString *)k { return [prefs[k] integerValue]; }
- (void)setDouble:(double)v forKey:(NSString *)k { prefs[k] = @(v); }
- (double)doubleForKey:(NSString *)k { return [prefs[k] doubleValue]; }
- (NSString *)stringForKey:(NSString *)k { return prefs[k]; }
- (NSArray *)arrayForKey:(NSString *)k { return prefs[k]; }
@end

#define NSUserDefaults RBDefaults
static NSString *fixtureHome;
#define NSHomeDirectory() (fixtureHome ?: [NSProcessInfo processInfo].environment[@"RB_TEST_HOME"])
#define RB_SILENCE_CHUNKS 1
#define RB_GRAPH_FIXTURE 1
#include "RoleBus.m"

@interface FixtureRole : NSObject
@property NSString *displayName, *uuid;
@property FixtureRole *mainRole;
@property NSString *kind;
@property BOOL isSystemGeneratedSubRole;
@end
@implementation FixtureRole
- (NSString *)description { return [NSString stringWithFormat:@">: %@: %@", self.kind ?: @"A", self.displayName]; }
- (BOOL)isSubRole { return self.mainRole != nil; }
@end

static FixtureRole *role(NSString *uid, NSString *name, FixtureRole *parent) {
    FixtureRole *r = [FixtureRole new];
    r.uuid = uid; r.displayName = name; r.mainRole = parent;
    return r;
}

@interface FixtureEffect : NSObject <NSCoding, NSCopying>
@property NSString *effectID;
@property NSNumber *parameter;
@property (nonatomic) BOOL enabled, reject;
@property (nonatomic, copy) void (^onChange)(void);
@end
@implementation FixtureEffect
- (void)setEnabled:(BOOL)on {
    if (self.reject) return;
    _enabled = on;
    if (_onChange) _onChange();
}
- (id)channelFolder { return self; }
// Final Cut keeps on/off inside the channel state too.
- (id)channelState { return self.parameter ? @[self.parameter, @(self.enabled)] : nil; }
- (void)configureWithChannelState:(NSArray *)v {
    if (!self.reject) { self.parameter = v.firstObject; _enabled = [v.lastObject boolValue]; }
}
- (id)copyWithZone:(NSZone *)zone { return unarchive(archive(self)); }
- (void)encodeWithCoder:(NSCoder *)c {
    [c encodeObject:self.parameter forKey:@"value"]; [c encodeObject:self.effectID forKey:@"id"];
    [c encodeBool:self.enabled forKey:@"on"];
}
- (instancetype)initWithCoder:(NSCoder *)c {
    if ((self = [super init])) {
        self.parameter = [c decodeObjectForKey:@"value"]; self.effectID = [c decodeObjectForKey:@"id"];
        self.enabled = [c decodeBoolForKey:@"on"];
    }
    return self;
}
@end

// Audio units get their parameters from the stack they join.
@interface FFAudioUnitEffect : FixtureEffect
@end
@implementation FFAudioUnitEffect
@end

@interface FixtureStack : NSObject <NSCoding>
@property double gain;
@property BOOL fillsParameters, dirty, refuseGain, refuseRemoval, throwOnInsert, noState, truncate;
@property NSInteger dropInsert;
@property NSArray *effects;
@property NSMutableArray<NSArray<NSNumber *> *> *points;
@property FixtureStack *surroundPannerEffect;
@end
@implementation FixtureStack
- (instancetype)init {
    if ((self = [super init])) { self.effects = @[]; self.points = [NSMutableArray array]; }
    return self;
}
- (void)encodeWithCoder:(NSCoder *)c {
    [c encodeDouble:self.gain forKey:@"gain"]; [c encodeObject:self.effects forKey:@"fx"];
    [c encodeObject:self.points forKey:@"keys"]; [c encodeObject:self.surroundPannerEffect forKey:@"pan"];
    [c encodeBool:self.refuseRemoval forKey:@"refuseRemoval"]; [c encodeBool:self.throwOnInsert forKey:@"throw"];
    [c encodeInteger:self.dropInsert forKey:@"drop"];
}
- (instancetype)initWithCoder:(NSCoder *)c {
    if ((self = [super init])) {
        self.gain = [c decodeDoubleForKey:@"gain"]; self.effects = [c decodeObjectForKey:@"fx"];
        self.points = [[c decodeObjectForKey:@"keys"] mutableCopy]; self.surroundPannerEffect = [c decodeObjectForKey:@"pan"];
        self.refuseRemoval = [c decodeBoolForKey:@"refuseRemoval"]; self.throwOnInsert = [c decodeBoolForKey:@"throw"];
        self.dropInsert = [c decodeIntegerForKey:@"drop"];
    }
    return self;
}
- (NSString *)effectID { return @"Pan"; }
- (BOOL)enabled { return YES; }
- (id)channelFolder { return self; }
- (NSString *)name { return @"Amount"; }
- (double)minUIDoubleValue { return -100; }
- (double)maxUIDoubleValue { return 100; }
- (id)audioLevelChannel { return self; }
- (double)curveDoubleValueAtTime:(CMTime)t { return self.gain; }
- (double)initialCurveDoubleValue { return self.gain; }
- (void)setInitialCurveDoubleValue:(double)v { if (!self.refuseGain) self.gain = v; }
- (id)channelState { return self.noState ? nil : @[@(self.gain), [self.points copy]]; }
- (void)configureWithChannelState:(NSArray *)state {
    if (!self.refuseGain) { self.gain = [state[0] doubleValue]; self.points = [state[1] mutableCopy]; }
}
- (long)keyframeCount { return self.points.count; }
- (BOOL)getKeyframeAfterTime:(CMTime)a time:(CMTime *)t curveDoubleValue:(double *)v {
    if (self.truncate && CMTIME_IS_VALID(a)) return NO;
    for (NSArray *p in self.points) {
        CMTime time = CMTimeMake([p[0] longLongValue], [p[1] intValue]);
        if (CMTIME_IS_VALID(a) && CMTimeCompare(time, a) <= 0) continue;
        *t = time; *v = [p[2] doubleValue]; return YES;
    }
    return NO;
}
- (BOOL)getFirstKeyframeTime:(CMTime *)t curveDoubleValue:(double *)v {
    return [self getKeyframeAfterTime:kCMTimeInvalid time:t curveDoubleValue:v];
}
- (BOOL)removeKeyframeAtTime:(CMTime)t {
    if (self.refuseRemoval) return NO;
    for (NSUInteger i = 0; i < self.points.count; i++) {
        NSArray *p = self.points[i];
        if (CMTimeCompare(CMTimeMake([p[0] longLongValue], [p[1] intValue]), t) == 0) {
            [self.points removeObjectAtIndex:i]; return YES;
        }
    }
    return NO;
}
- (void)setCurveDoubleValue:(double)v atTime:(CMTime)t options:(unsigned)options {
    if (self.throwOnInsert) [NSException raise:@"Fixture" format:@"rejected insertion"];
    if (self.dropInsert == (NSInteger)self.points.count + 1) return;
    NSUInteger index = self.points.count;
    while (index) {
        NSArray *prior = self.points[index - 1];
        if (CMTimeCompare(CMTimeMake([prior[0] longLongValue], [prior[1] intValue]), t) < 0) break;
        --index;
    }
    [self.points insertObject:@[@(t.value), @(t.timescale), @(v)] atIndex:index];
}
- (void)removeAllEffects { self.effects = @[]; }
- (void)addEffect:(id)effect {
    if (self.fillsParameters) [effect setParameter:@99];
    self.effects = [self.effects arrayByAddingObject:effect];
}
- (void)markAsDirty:(id)sender { self.dirty = YES; }
@end

// The effect library: one new effect per ID, or a saved preset file.
static id (^libraryEffect)(void);
static NSURL *libraryPreset;
@interface FFEffect : NSObject
@property NSURL *presetURL;
@end
@implementation FFEffect
+ (BOOL)isEffectPreset:(NSString *)uid { return libraryPreset != nil; }
+ (id)newEffectWithID:(NSString *)uid {
    if (!libraryPreset) return libraryEffect();
    FFEffect *e = [self new]; e.presetURL = libraryPreset; return e;
}
@end
@interface FixturePreset : NSObject <NSCoding>
@property FixtureStack *userEffects;
@end
@implementation FixturePreset
- (void)encodeWithCoder:(NSCoder *)c { [c encodeObject:self.userEffects forKey:@"fx"]; }
- (instancetype)initWithCoder:(NSCoder *)c {
    if ((self = [super init])) self.userEffects = [c decodeObjectForKey:@"fx"];
    return self;
}
@end

// A lane-zero annotation carries source time, without media or audio roles.
@interface FixtureAnnotation : NSObject
@property CMTimeRange clippedRange;
@end
@implementation FixtureAnnotation
- (NSString *)displayName { return @"Marker"; }
- (long)actualAnchoredLane { return 0; }
- (NSArray *)assetRefs { return @[]; }
- (CMTimeRange)clippedRangeInGlobalSpace { return self.clippedRange; }
@end

@interface FFAnchoredClip : NSObject <NSCoding, NSCopying>
@property (weak) id sequence;
@property NSString *displayName;
@property NSSet *roles;
@property FixtureStack *localAudioEffects;
@property (nonatomic) BOOL isPlaybackEnabled;
@property BOOL badCopy, throwPlayback;
@property NSString *mediaIdentifier;
@property NSURL *fileURL;
@property NSArray *refs, *sources, *markers;
@property (nonatomic) NSArray *anchoredItems, *containedItems;
@property (copy) void (^onCopy)(void);
@property BOOL relinkOnCopy, changeLevelOnCopy;
@property (nonatomic) long actualAnchoredLane;
@property BOOL throwLane;
@property (nonatomic) CMTimeRange clippedRange;
@property BOOL refuseRange;
@end
@implementation FFAnchoredClip
- (long)actualAnchoredLane {
    if (self.throwLane) [NSException raise:@"Fixture" format:@"unknown connection"];
    return _actualAnchoredLane;
}
- (void)setClippedRange:(CMTimeRange)range { if (!self.refuseRange) _clippedRange = range; }
- (instancetype)init {
    if ((self = [super init])) self.markers = @[];
    return self;
}
- (BOOL)isPlaybackEnabled {
    if (self.throwPlayback) [NSException raise:@"Fixture" format:@"playback unavailable"];
    return _isPlaybackEnabled;
}
- (void)setAnchoredLane:(long)lane { self.actualAnchoredLane = lane; }
// Final Cut returns nil, not an empty list, without children.
- (NSArray *)anchoredItems { return [_anchoredItems isKindOfClass:NSArray.class] && !_anchoredItems.count ? nil : _anchoredItems; }
- (NSArray *)containedItems { return [_containedItems isKindOfClass:NSArray.class] && !_containedItems.count ? nil : _containedItems; }
- (NSArray *)assetRefs { return self.refs ?: (self.mediaIdentifier ? @[self] : @[]); }
- (NSArray *)assets { return self.sources ?: @[self]; }
- (CMTimeRange)clippedRangeInGlobalSpace {
    CMTimeRange range = self.clippedRange;
    if (self.sequence) range.start = CMTimeAdd(range.start, rbs_time(msg0(self.sequence, "startTimeDict")));
    return range;
}
- (id)copyWithZone:(NSZone *)zone {
    if (self.onCopy) self.onCopy();
    if (self.relinkOnCopy) self.fileURL = [NSURL fileURLWithPath:@"/Rushes/recording.wav"];
    if (self.changeLevelOnCopy) self.localAudioEffects.gain += 0.25;
    return self.badCopy ? nil : self;
}
- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:self.fileURL forKey:@"url"];
    [coder encodeObject:self.mediaIdentifier forKey:@"media"];
    [coder encodeObject:self.localAudioEffects forKey:@"stack"];
    [coder encodeBool:self.isPlaybackEnabled forKey:@"enabled"];
    [coder encodeBool:self.refuseRange forKey:@"refuseRange"];
}
- (instancetype)initWithCoder:(NSCoder *)coder {
    if ((self = [super init])) {
        self.markers = @[];
        self.fileURL = [coder decodeObjectForKey:@"url"];
        self.anchoredItems = @[]; self.containedItems = @[];
        self.mediaIdentifier = [coder decodeObjectForKey:@"media"];
        self.localAudioEffects = [coder decodeObjectForKey:@"stack"];
        // Final Cut omits a clip's own level and keyframes from its archive.
        self.localAudioEffects.gain = 1; [self.localAudioEffects.points removeAllObjects];
        self.isPlaybackEnabled = [coder decodeBoolForKey:@"enabled"];
        self.clippedRange = CMTimeRangeMake(kCMTimeZero, CMTimeMake(10, 1));
        self.refuseRange = [coder decodeBoolForKey:@"refuseRange"];
    }
    return self;
}
@end

@interface FFAnchoredCollection : FFAnchoredClip
@end
@implementation FFAnchoredCollection
@end
@interface FFAnchoredMediaComponent : FFAnchoredClip
@end
@implementation FFAnchoredMediaComponent
@end

@interface FFAnchoredGapGeneratorComponent : FFAnchoredClip
@end
@implementation FFAnchoredGapGeneratorComponent
@end

@interface FixtureRoot : NSObject
@property (copy) void (^onRoles)(void);
@property (weak) id sequence;
@property NSArray *containedItems;
@property (nonatomic) NSMutableArray<FFAnchoredClip *> *anchoredItems;
@property BOOL nilWhenEmpty; // what Final Cut does. Off lets tests add to an empty list.
@property (nonatomic, strong) NSSet *roles;
@end
@implementation FixtureRoot
@synthesize roles = _roles;
- (NSSet *)roles { if (self.onRoles) self.onRoles(); return _roles; }
- (NSMutableArray *)anchoredItems { return self.nilWhenEmpty && !_anchoredItems.count ? nil : _anchoredItems; }
- (BOOL)isPrimaryObjectForSequence { return YES; }
- (CMTimeRange)clippedRangeInGlobalSpace { return CMTimeRangeMake(rbs_time(msg0(self.sequence, "startTimeDict")), CMTimeMake(10, 1)); }
@end

@interface FixtureProject : NSObject
@property NSURL *URL;
@property NSString *mediaIdentifier;
@property NSString *persistentID;
@property FixtureRoot *primaryObject;
@property NSDictionary<NSString *, FixtureRole *> *roleMap;
@property NSUndoManager *undoManager;
@property NSArray *selectedItems;
@property NSSet *soloedObjects;
@property NSInteger playbackCalls;
@property CMTime start, playheadTime;
@property BOOL isProject, allAudioLanes, expanded, throwOnRemove, isPlaying;
@property NSInteger removalLimit, editsWithUndo, selectionDeletes, openEdits, focus, removeCalls;
@property NSString *rejectAnchor, *rejectRole;
@property BOOL sawSnapshot;
@property BOOL rejectSave, rejectToggle, loseLevelOnSave;
@property BOOL delayLanes, rejectComponents, rejectFocus, throwFocus;
@property (copy) void (^afterSave)(void);
@property (copy) void (^readingFocus)(void);
@property BOOL missingManager;
// Given to a clip in place of its bare main role, as FCP does.
@property FixtureRole *defaultSubrole;
@property BOOL ignoreLaneToggle, throwLaneToggle;
@property NSInteger laneToggles;
@property FixtureProject *extraLane;
@property FixtureProject *childLane;
@property BOOL delayChild;
@property NSString *laneUID;
@property BOOL hideDedicatedRole, nilForNoSubroles;
@property BOOL rejectBegin, rejectSort, throwSort, changeRoleOnSort, lastSave;
@property NSInteger sortCalls, anchorCalls;
@property NSArray *previousRoles, *previousLanes;
@end
static FixtureProject *host;
id SpliceKit_getActiveTimelineModule(void) { return host; }
NSDictionary *SpliceKit_handlePlayback(NSDictionary *params) {
    host.playbackCalls++;
    NSString *action = params[@"action"];
    if ([action isEqual:@"stopPlaying"]) host.isPlaying = NO;
    else if ([action isEqual:@"playRate1X"]) host.isPlaying = YES;
    else return @{@"error": @"Unknown playback action"};
    return @{@"success": @YES};
}
@implementation FixtureProject
- (NSDictionary *)startTimeDict {
    return CMTIME_IS_NUMERIC(self.start) ? CFBridgingRelease(CMTimeCopyAsDictionary(self.start, kCFAllocatorDefault)) : nil;
}
- (id)sequence { return self; }
- (id)undoHandler { return self; }
- (id)library { return self; }
- (NSString *)displayName { return @"Same project name"; }
- (NSArray *)mainRoles { return @[self.roleMap[@"dialogue"], self.roleMap[@"master"]]; }
- (NSArray *)orderedSubRoleUIDsForMainRoleUID:(NSString *)uid {
    return [uid isEqual:@"dialogue"] ? @[@"mix", @"alice"] :
        self.nilForNoSubroles ? nil : @[];
}
- (id)findRoleWithUID:(NSString *)uid { return self.hideDedicatedRole && [uid isEqual:@"mix"] ? nil : self.roleMap[uid]; }
- (void)recordEdit {
    if (!self.undoManager || self.undoManager.undoRegistrationEnabled) self.editsWithUndo++;
}
- (void)delete:(id)sender { self.selectionDeletes++; }
- (BOOL)actionRemoveEdits:(NSArray *)items replaceWithGap:(BOOL)gap removeOperation:(int)op
                 rootItem:(id)root error:(NSError **)error {
    self.removeCalls++;
    [self recordEdit];
    NSDictionary *disk = [NSDictionary dictionaryWithContentsOfFile:rbdup_storeFile(self)];
    self.sawSnapshot = YES;
    for (id item in items) {
        NSString *key = busKeyOfClip(item);
        if (!key || !disk[@"busses"][key][@"stackData"] || !disk[@"busses"][key][@"clipData"]) self.sawSnapshot = NO;
    }
    if (self.throwOnRemove) [NSException raise:@"Fixture" format:@"remove unavailable"];
    NSInteger n = 0;
    for (id clip in items) {
        if (n++ >= self.removalLimit) return NO;
        [self.primaryObject.anchoredItems removeObjectIdenticalTo:clip];
    }
    return YES;
}
- (BOOL)actionBegin:(id)title {
    if (self.rejectBegin) return NO;
    self.openEdits++;
    if ([title isEqual:@"Order Role Mixes"]) {
        self.previousRoles = [self.primaryObject.anchoredItems valueForKey:@"roles"];
        self.previousLanes = [self.primaryObject.anchoredItems valueForKey:@"actualAnchoredLane"];
    }
    return YES;
}
- (BOOL)actionResolveLaneConflictsInContainer:(id)parent excludedItems:(NSArray *)clips error:(NSError **)error {
    self.sortCalls++;
    if (self.throwSort) [NSException raise:@"Fixture" format:@"sort unavailable"];
    if (self.changeRoleOnSort) [(FFAnchoredClip *)clips.firstObject setRoles:[NSSet setWithObject:self.roleMap[@"alice"]]];
    return !self.rejectSort;
}
- (BOOL)actionEnd:(id)title save:(BOOL)save error:(NSError **)error {
    self.openEdits--; self.lastSave = save;
    if ((!save || self.rejectSave) && [title isEqual:@"Order Role Mixes"]) {
        for (NSUInteger i = 0; i < self.previousLanes.count; i++) {
            self.primaryObject.anchoredItems[i].roles = self.previousRoles[i];
            self.primaryObject.anchoredItems[i].actualAnchoredLane = [self.previousLanes[i] longValue];
        }
    }
    if (self.loseLevelOnSave) self.primaryObject.anchoredItems.lastObject.localAudioEffects.gain = 0.98;
    if (self.afterSave) self.afterSave();
    return !self.rejectSave;
}
- (BOOL)actionAnchorItem:(FFAnchoredClip *)clip withAnchorInLocalTime:(CMTime)a atTime:(CMTime)b
             inContainer:(id)root inContainerAnchorLane:(long)lane error:(NSError **)err {
    [self recordEdit];
    self.anchorCalls++;
    if ([self.rejectAnchor isEqual:clip.displayName]) return NO;
    clip.sequence = self; clip.actualAnchoredLane = lane;
    [self.primaryObject.anchoredItems addObject:clip];
    return YES;
}
- (BOOL)actionAddRole:(FixtureRole *)role toItems:(NSArray *)items error:(NSError **)err {
    if (role && role == self.defaultSubrole.mainRole) role = self.defaultSubrole;
    [self recordEdit];
    if ([role.uuid isEqual:self.rejectRole]) return NO;
    for (FFAnchoredClip *clip in items) clip.roles = [NSSet setWithObject:role];
    return YES;
}
- (BOOL)actionToggleEnabled:(NSArray *)items error:(NSError **)err {
    if (self.rejectToggle) return NO;
    for (FFAnchoredClip *clip in items) clip.isPlaybackEnabled = !clip.isPlaybackEnabled;
    return YES;
}
// One lane, with actual mutable state for the Show/Hide paths.
- (id)storyPresentation { return self; }
- (id)timelineItemAppearanceTable { return self; }
- (id)laneManager { return self.missingManager ? nil : self; }
- (id)storylineLaneFolderAudio { return @"folder"; }
// nil, as in Final Cut, for a lane without sublanes.
- (NSArray *)childLanesForOrganizedLane:(id)lane {
    if (self.delayLanes || lane == self.extraLane) return nil;
    if (lane == self) {
        if (self.delayChild) return nil;
        if (!self.childLane && self.expanded) {
            self.childLane = [FixtureProject new]; self.childLane.laneUID = @"alice";
            self.childLane.focus = self.focus; self.childLane.expanded = YES;
            self.childLane.allAudioLanes = self.allAudioLanes;
        }
        return self.childLane ? @[self.childLane] : nil;
    }
    return self.extraLane ? @[self, self.extraLane] : @[self];
}
- (NSString *)laneID { return self.laneUID ?: @"dialogue"; }
- (id)findLaneByID:(NSString *)uid { return [uid isEqual:self.laneID] ? self : nil; }
- (void)beginTransaction {}
- (void)endTransaction {}
- (void)persistLaneStatesToSequence {}
- (void)_storyPresentationChanged:(id)note {}
- (BOOL)arrangedStateForOrganizedLane:(id)lane { return [(FixtureProject *)lane allAudioLanes]; }
- (void)setArrangedState:(BOOL)v forOrganizedLane:(id)lane { [(FixtureProject *)lane setAllAudioLanes:v]; }
- (BOOL)showsComponentsForOrganizedLane:(id)lane { return [(FixtureProject *)lane expanded]; }
- (void)setShowsComponents:(BOOL)v forOrganizedLane:(id)lane { if (!self.rejectComponents) [(FixtureProject *)lane setExpanded:v]; }
- (int)focusedStateForOrganizedLane:(id)lane { if (self.readingFocus) self.readingFocus(); return (int)[(FixtureProject *)lane focus]; }
- (void)setFocusedState:(int)v forOrganizedLane:(id)lane {
    if (self.throwFocus) [NSException raise:@"Fixture" format:@"lane unavailable"];
    if (!self.rejectFocus) [(FixtureProject *)lane setFocus:v];
}
- (void)toggleAllAudioLanes:(id)sender {
    self.laneToggles++;
    if (self.throwLaneToggle) [NSException raise:@"Fixture" format:@"lane toggle unavailable"];
    if (self.ignoreLaneToggle) return;
    self.allAudioLanes = !self.allAudioLanes;
    self.extraLane.allAudioLanes = self.allAudioLanes;
    self.childLane.allAudioLanes = self.allAudioLanes;
}
@end

static FFAnchoredClip *makeClip(NSString *title, NSString *uid, double gain) {
    FFAnchoredClip *clip = [FFAnchoredClip new];
    clip.displayName = title;
    clip.roles = uid ? [NSSet setWithObject:host.roleMap[uid]] : [NSSet set];
    clip.isPlaybackEnabled = YES;
    clip.mediaIdentifier = @"silence";
    clip.fileURL = [NSURL fileURLWithPath:silenceFile()];
    clip.anchoredItems = @[]; clip.containedItems = @[];
    clip.sequence = host; clip.localAudioEffects = [FixtureStack new]; clip.localAudioEffects.gain = gain;
    clip.clippedRange = CMTimeRangeMake(kCMTimeZero, CMTimeMake(10, 1));
    return clip;
}
static void showFixture(double gain) {
    FFAnchoredClip *sub = makeClip(kSubMixName, @"alice", gain / 2);
    sub.isPlaybackEnabled = NO;
    [host.primaryObject.anchoredItems addObjectsFromArray:@[
        makeClip(kMasterMixName, @"master", 0.8), makeClip(kRoleMixName, @"mix", gain), sub]];
}
static FixtureProject *project(BOOL shown) {
    host = [FixtureProject new];
    host.URL = [NSURL fileURLWithPath:[NSHomeDirectory() stringByAppendingPathComponent:
        [NSUUID.UUID.UUIDString stringByAppendingPathExtension:@"fcpbundle"]]];
    [NSFileManager.defaultManager createDirectoryAtURL:host.URL withIntermediateDirectories:YES attributes:nil error:nil];
    host.start = CMTimeMake(0, 24);
    host.persistentID = NSUUID.UUID.UUIDString; host.mediaIdentifier = @"same-id"; host.isProject = YES;
    host.removalLimit = NSIntegerMax; host.undoManager = [NSUndoManager new];
    host.selectedItems = @[];
    FixtureRole *main = role(@"dialogue", @"Dialogue", nil);
    host.roleMap = @{@"master": role(@"master", kMasterMixName, nil), @"dialogue": main,
                     @"mix": role(@"mix", @"Dialogue Mix", main), @"alice": role(@"alice", @"Alice", main)};
    FixtureRoot *root = host.primaryObject = [FixtureRoot new];
    root.sequence = host; root.anchoredItems = [NSMutableArray array];
    FFAnchoredClip *real = makeClip(@"User Mix", @"alice", 1); real.mediaIdentifier = @"recording";
    real.fileURL = [NSURL fileURLWithPath:@"/Rushes/Dialogue.wav"];
    root.containedItems = @[real]; root.roles = real.roles;
    if (shown) showFixture(0.5);
    gRBGen++;
    return host;
}
static NSUInteger countMixes(void) { return findBusClips(rbm_root()).count; }
static NSString *storeFile(void) { return rbdup_storeFile(host); }
static NSDictionary *file(void) { return [NSDictionary dictionaryWithContentsOfFile:storeFile()]; }
static void toggle(void) { menuEnable(nil, NULL, nil); }
static BOOL intactLevels(double gain, double subGain) {
    return countMixes() == 3 && stackVolume(msg0(rbm_clipFor(rbm_root(), @"dialogue"), "localAudioEffects")) == gain &&
        stackVolume(msg0(rbm_clipFor(rbm_root(), @"alice"), "localAudioEffects")) == subGain &&
        !clipOn(rbm_clipFor(rbm_root(), @"alice")) && stackVolume(msg0(rbm_clipFor(rbm_root(), kMasterUID), "localAudioEffects")) == 0.8;
}
static BOOL intact(double gain) { return intactLevels(gain, 0.25); }
