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
#define NSHomeDirectory() ([NSProcessInfo processInfo].environment[@"RB_TEST_HOME"])
#include "RoleBus.m"

@interface FixtureRole : NSObject
@property NSString *displayName, *uuid;
@property FixtureRole *mainRole;
@end
@implementation FixtureRole
- (NSString *)description { return [@">: A: " stringByAppendingString:self.displayName]; }
- (BOOL)isSubRole { return self.mainRole != nil; }
@end

static FixtureRole *role(NSString *uid, NSString *name, FixtureRole *parent) {
    FixtureRole *r = [FixtureRole new];
    r.uuid = uid; r.displayName = name; r.mainRole = parent;
    return r;
}

@interface FixtureStack : NSObject <NSCoding>
@property double gain;
@property BOOL dirty;
@property BOOL refuseGain;
@property NSArray *effects;
@end
@implementation FixtureStack
- (void)encodeWithCoder:(NSCoder *)coder { [coder encodeDouble:self.gain forKey:@"gain"]; }
- (instancetype)initWithCoder:(NSCoder *)coder {
    if ((self = [super init])) self.gain = [coder decodeDoubleForKey:@"gain"];
    return self;
}
- (id)audioLevelChannel { return self; }
- (double)curveDoubleValueAtTime:(CMTime)t { return self.gain; }
- (id)channelState { return @(self.gain); }
- (void)configureWithChannelState:(NSNumber *)n { if (!self.refuseGain) self.gain = n.doubleValue; }
- (BOOL)getFirstKeyframeTime:(CMTime *)t curveDoubleValue:(double *)v { return NO; }
- (void)removeAllEffects { self.effects = @[]; }
- (void)markAsDirty:(id)sender { self.dirty = YES; }
@end

@interface FFAnchoredClip : NSObject <NSCoding, NSCopying>
@property (weak) id sequence;
@property NSString *displayName;
@property NSSet *roles;
@property FixtureStack *localAudioEffects;
@property BOOL isPlaybackEnabled, badCopy;
@property NSString *mediaIdentifier;
@property NSURL *fileURL;
@property NSArray *refs, *sources, *anchoredItems, *containedItems;
@property BOOL relinkOnCopy;
@property long actualAnchoredLane;
@property CMTimeRange clippedRange;
@end
@implementation FFAnchoredClip
- (NSArray *)assetRefs { return self.refs ?: (self.mediaIdentifier ? @[self] : @[]); }
- (NSArray *)assets { return self.sources ?: @[self]; }
- (CMTimeRange)clippedRangeInGlobalSpace { return self.clippedRange; }
- (id)copyWithZone:(NSZone *)zone {
    if (self.relinkOnCopy) self.fileURL = [NSURL fileURLWithPath:@"/Rushes/recording.wav"];
    return self.badCopy ? nil : self;
}
- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:self.fileURL forKey:@"url"];
    [coder encodeObject:self.mediaIdentifier forKey:@"media"];
    [coder encodeObject:self.localAudioEffects forKey:@"stack"];
    [coder encodeBool:self.isPlaybackEnabled forKey:@"enabled"];
}
- (instancetype)initWithCoder:(NSCoder *)coder {
    if ((self = [super init])) {
        self.fileURL = [coder decodeObjectForKey:@"url"];
        self.anchoredItems = @[]; self.containedItems = @[];
        self.mediaIdentifier = [coder decodeObjectForKey:@"media"];
        self.localAudioEffects = [coder decodeObjectForKey:@"stack"];
        self.isPlaybackEnabled = [coder decodeBoolForKey:@"enabled"];
        self.clippedRange = CMTimeRangeMake(kCMTimeZero, CMTimeMake(10, 1));
    }
    return self;
}
@end

@interface FixtureRoot : NSObject
@property (weak) id sequence;
@property NSArray *containedItems;
@property NSMutableArray<FFAnchoredClip *> *anchoredItems;
@property NSSet *roles;
@end
@implementation FixtureRoot
- (CMTimeRange)clippedRangeInGlobalSpace { return CMTimeRangeMake(kCMTimeZero, CMTimeMake(10, 1)); }
@end

@interface FixtureProject : NSObject
@property NSURL *URL;
@property NSString *mediaIdentifier;
@property FixtureRoot *primaryObject;
@property NSDictionary<NSString *, FixtureRole *> *roleMap;
@property NSUndoManager *undoManager;
@property NSArray *selectedItems;
@property BOOL isProject, allAudioLanes, expanded, throwOnRemove, isPlaying;
@property NSInteger removalLimit, editsWithUndo, selectionDeletes, openEdits, focus, removeCalls;
@property NSString *rejectAnchor, *rejectRole;
@property BOOL sawSnapshot;
@property BOOL rejectSave;
@end
static FixtureProject *host;
id SpliceKit_getActiveTimelineModule(void) { return host; }
@implementation FixtureProject
- (id)sequence { return self; }
- (id)undoHandler { return self; }
- (id)library { return self; }
- (NSString *)displayName { return @"Same project name"; }
- (NSArray *)mainRoles { return @[self.roleMap[@"dialogue"], self.roleMap[@"master"]]; }
- (NSArray *)orderedSubRoleUIDsForMainRoleUID:(NSString *)uid {
    return [uid isEqual:@"dialogue"] ? @[@"mix", @"alice"] : @[];
}
- (id)findRoleWithUID:(NSString *)uid { return self.roleMap[uid]; }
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
- (void)actionBegin:(id)title { self.openEdits++; }
- (BOOL)actionEnd:(id)title save:(BOOL)save error:(NSError **)error { self.openEdits--; return !self.rejectSave; }
- (BOOL)actionAnchorItem:(FFAnchoredClip *)clip withAnchorInLocalTime:(CMTime)a atTime:(CMTime)b
             inContainer:(id)root inContainerAnchorLane:(long)lane error:(NSError **)err {
    [self recordEdit];
    if ([self.rejectAnchor isEqual:clip.displayName]) return NO;
    clip.sequence = self; clip.actualAnchoredLane = lane;
    [self.primaryObject.anchoredItems addObject:clip];
    return YES;
}
- (BOOL)actionAddRole:(FixtureRole *)role toItems:(NSArray *)items error:(NSError **)err {
    [self recordEdit];
    if ([role.uuid isEqual:self.rejectRole]) return NO;
    for (FFAnchoredClip *clip in items) clip.roles = [NSSet setWithObject:role];
    return YES;
}
- (BOOL)actionToggleEnabled:(NSArray *)items error:(NSError **)err {
    for (FFAnchoredClip *clip in items) clip.isPlaybackEnabled = !clip.isPlaybackEnabled;
    return YES;
}
// One lane, with actual mutable state for the Show/Hide paths.
- (id)storyPresentation { return self; }
- (id)timelineItemAppearanceTable { return self; }
- (id)laneManager { return self; }
- (id)storylineLaneFolderAudio { return @"folder"; }
- (NSArray *)childLanesForOrganizedLane:(id)lane { return lane == self ? @[] : @[self]; }
- (NSString *)laneID { return @"dialogue"; }
- (void)beginTransaction {}
- (void)endTransaction {}
- (void)persistLaneStatesToSequence {}
- (void)_storyPresentationChanged:(id)note {}
- (BOOL)arrangedStateForOrganizedLane:(id)lane { return self.allAudioLanes; }
- (void)setArrangedState:(BOOL)v forOrganizedLane:(id)lane { self.allAudioLanes = v; }
- (BOOL)showsComponentsForOrganizedLane:(id)lane { return self.expanded; }
- (void)setShowsComponents:(BOOL)v forOrganizedLane:(id)lane { self.expanded = v; }
- (int)focusedStateForOrganizedLane:(id)lane { return (int)self.focus; }
- (void)setFocusedState:(int)v forOrganizedLane:(id)lane { self.focus = v; }
- (void)toggleAllAudioLanes:(id)sender { self.allAudioLanes = !self.allAudioLanes; }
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
    host.mediaIdentifier = @"same-id"; host.isProject = YES;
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
