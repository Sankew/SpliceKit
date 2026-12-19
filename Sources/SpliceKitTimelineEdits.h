#pragma once
#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>

// All host calls are synchronous on the main thread. Only frozen values from
// rows (paths, times, flags) may be used on an analysis queue.
id SKEditObject(id obj, NSString *key);
CMTime SKEditTime(id obj, NSString *key);
CMTimeRange SKEditRange(id obj, NSString *key);
BOOL SKEditActive(id timeline, id sequence);
NSArray *SKEditSelection(id timeline);
BOOL SKEditSameItems(NSArray *a, NSArray *b);
BOOL SKEditSeek(id timeline, id sequence, CMTime target, CMTime *actual);
NSDictionary *SKBatchSummary(NSArray *entries, NSUInteger count, NSString *successStatus);

@interface SpliceKitEditSession : NSObject
@property (nonatomic, readonly, strong) id timeline, sequence, primary, library;
@property (nonatomic, readonly, copy) NSArray *libraryIdentity;
@property (nonatomic, readonly) CMTime frame;
@property (nonatomic, readonly, copy) NSArray<NSDictionary *> *rows;
@property (nonatomic, readonly) double origin;
@property (nonatomic, readonly, copy) NSString *selectionWarning;
+ (instancetype)capture;
- (BOOL)matches;
- (BOOL)active;
// Optional operation lifetime, checked again at the native write boundary.
@property (nonatomic, copy) BOOL (^mayEdit)(void);
- (BOOL)seek:(double)time;
- (BOOL)selectionIsItems:(NSArray *)items;
// selectedRangesOrItems without the implicit playhead item, or nil if unavailable.
- (NSArray *)selectedRanges;
- (void)restoreItems:(NSArray *)previous affected:(id)affected;
- (double)align:(double)seconds direction:(NSInteger)direction;
- (NSDictionary *)rowAt:(double)time;
- (NSString *)bladeAt:(double)time;
- (NSString *)bladeAt:(double)time willDispatch:(void (^)(NSDictionary *change))progress;
- (NSString *)selectAt:(double)time;
- (NSString *)deleteItems:(NSArray *)selected attempted:(BOOL *)attempted;
- (NSArray *)sourceRevision;
- (NSString *)analysisIssue; // Whole-storyline scans only.
- (NSString *)analysisIssueForRow:(NSDictionary *)row;
- (NSString *)analysisIssueFrom:(double)start to:(double)end moveTo:(NSNumber *)destination;
- (double)timelineTimeForFileTime:(double)time inRow:(NSDictionary *)row;
- (BOOL)hasSingleAudioSource:(NSDictionary *)row;
// Read-only eligibility for each original interval, repeated live in editFrom:.
- (NSString *)preflightFrom:(double)start to:(double)end moveTo:(NSNumber *)destination;
- (NSDictionary *)applySilenceScan:(NSArray *)ranges inventory:(NSArray *)inventory
                         revision:(NSArray *)revision analyzed:(NSUInteger)analyzed skipped:(NSUInteger)skipped;
- (NSDictionary *)removePauses:(NSArray<NSDictionary *> *)ranges;
- (NSDictionary *)mutationFailure:(NSString *)failure;
- (NSString *)editFrom:(double)start to:(double)end moveTo:(NSNumber *)destination;
@end

// Map an absolute timestamp through verified, non-overlapping deletions.
double SKEditRippleTime(double time, NSArray<NSDictionary *> *removed);
NSArray *SKEditPausePlan(NSArray<NSDictionary *> *ranges);

// Shared entry points for native command palette batches and the bridge.
NSDictionary *SpliceKit_handleBatchActions(NSDictionary *params);
NSString *SKActionFailureSummary(NSDictionary *result);
NSArray *SKParseStandardPlan(NSData *output, NSString *query, NSString **failure);
id SKParseActionJSON(NSData *output);
NSDictionary *SpliceKit_gemmaToolBridgeMap(void);
NSArray *SKPreflightToolArguments(NSArray *calls, NSDictionary *methods);
NSString *SKValidateStandardPlan(NSArray *actions);
NSDictionary *SKIntervalRequest(NSString *query);
NSDictionary *SKPalettePreview(NSString *query, BOOL agent, NSInteger engine);
void SKDiscardPalettePreview(NSDictionary *preview);
NSString *SKConfirmPalettePreview(NSDictionary *preview, NSString *query, NSInteger engine, BOOL visible);
NSDictionary *SKConfirmedInterval(NSString *token, NSDictionary *interval, BOOL (^current)(void));
NSString *SpliceKit_beginAgentActions(void);
NSString *SpliceKit_endAgentActions(NSString *token);
NSString *SpliceKit_capturePalettePlan(void);
NSDictionary *SpliceKit_executePalettePlan(NSString *token, NSArray *actions);
NSDictionary *SpliceKit_repeatOnTimeline(SpliceKitEditSession *edit, NSString *action, double interval);
