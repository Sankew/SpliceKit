// Turning Smooth Scroll off mid-playback or mid-gesture must hand the timeline back to Final Cut Pro.
#import "../Sources/SpliceKitTimelinePlayheadOverlay.m"
#import "../Sources/SpliceKitTimelineInteractionSuspend.m"
#include <stdio.h>
#define CHECK(condition) do { if (!(condition)) { fprintf(stderr, "FAIL %s:%d %s\n", __FILE__, __LINE__, #condition); return 1; } } while (0)

void SpliceKit_log(NSString *format, ...) {}
id SpliceKit_getActiveTimelineModule(void) { return nil; }

@interface FixtureScroller : NSObject
@property BOOL paused;
@end
@implementation FixtureScroller @end

@interface FixtureScrollView : NSView
@property (strong) FixtureScroller *scrollingTimeline;
@property BOOL disableFilmstripLayerUpdates, suspendLayerUpdatesForAnchoredClips;
@property double minThumbnailCount;
@end
@implementation FixtureScrollView @end

int main(void) {
    @autoreleasepool {
        FixtureScrollView *view = [FixtureScrollView new];
        view.scrollingTimeline = [FixtureScroller new];
        sOverlayInstalled = sIsPlaying = sPendingCenteredScrollTakeover = YES;
        sPlaybackTimelineViewWeak = view;
        PO_activateCenteredScrollTakeover(view);
        CHECK(view.scrollingTimeline.paused);
        // The browser's player stopping is not the timeline's.
        id source = [NSObject new], browser = [NSObject new];
        sPlaybackSourceWeak = source;
        PO_onPlaybackEnded(browser);
        CHECK(sIsPlaying && view.scrollingTimeline.paused);
        SpliceKit_removeTimelinePlayheadOverlay();
        CHECK(!view.scrollingTimeline.paused && !sIsPlaying);

        view.minThumbnailCount = 3;
        sInteractionSuspendInstalled = YES;
        IS_beginSuspend(view);
        IS_beginSuspend(view); // a gesture inside a scroll
        CHECK(view.disableFilmstripLayerUpdates && view.suspendLayerUpdatesForAnchoredClips && !view.minThumbnailCount);
        SpliceKit_removeTimelineInteractionSuspend();
        CHECK(!view.disableFilmstripLayerUpdates && !view.suspendLayerUpdatesForAnchoredClips && view.minThumbnailCount == 3);
        puts("PASS turning Smooth Scroll off restores scrolling and timeline updates");
    }
    return 0;
}
