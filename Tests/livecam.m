// Run the shipping LiveCam renderer and recording settings without a camera.
#import "../Sources/SpliceKitLiveCam.m"
#include <stdio.h>
#define CHECK(condition) do { if (!(condition)) { fprintf(stderr, "FAIL %s:%d %s\n", __FILE__, __LINE__, #condition); exit(1); } } while (0)

void SpliceKit_log(NSString *format, ...) {}

@interface SpliceKitLiveCamRenderer (Tests)
- (CIImage *)refinedMaskFor:(CIImage *)rawMask guide:(CIImage *)guide background:(CIImage *)background
                     params:(SpliceKitLiveCamMaskParams *)params extent:(CGRect)extent;
@end

@interface SpliceKitLiveCamPanel (Tests)
- (NSDictionary *)audioWriterSettingsForCurrentSession;
- (void)setAudioOutput:(id)output;
@end

@interface FixtureAudioOutput : NSObject
@property (copy) NSDictionary *settings;
@end
@implementation FixtureAudioOutput
- (NSDictionary *)recommendedAudioSettingsForAssetWriterWithOutputFileType:(AVFileType)type { return self.settings; }
@end

// A mono microphone recorded as 48 kHz stereo crackled.
static void checkRecordingFormat(void) {
    SpliceKitLiveCamPanel *panel = [SpliceKitLiveCamPanel alloc];
    FixtureAudioOutput *output = [FixtureAudioOutput new];
    output.settings = @{AVSampleRateKey:@44100, AVNumberOfChannelsKey:@1};
    [panel setAudioOutput:output];
    CHECK([[panel audioWriterSettingsForCurrentSession] isEqual:output.settings]);
    output.settings = nil;
    CHECK([[panel audioWriterSettingsForCurrentSession][AVNumberOfChannelsKey] isEqual:@1]);
    puts("PASS recordings keep the microphone's own format");
}

static void checkMaskHistory(void) {
    SpliceKitLiveCamRenderer *renderer = [SpliceKitLiveCamRenderer new];
    // Without this kernel a frame never reads the previous mask, so nothing below would prove anything.
    CHECK(renderer.kernels[@"maskTemporalBlend"]);
    CGRect extent = CGRectMake(0, 0, 160, 90);
    SpliceKitLiveCamMaskParams *params = [SpliceKitLiveCamMaskParams new];
    params.temporalSmoothing = 0.45;
    params.refinement = params.edgeSoftness = 0.25;
    uint8_t pixel[4];
    // A lazy history overflowed the capture queue's stack after about 420 frames.
    for (NSUInteger frame = 1; frame <= 1000; frame++) {
        @autoreleasepool {
            CGFloat level = 0.25 + 0.5 * ((frame % 31) / 30.0);
            CIImage *raw = [[CIImage imageWithColor:[CIColor colorWithRed:level green:level blue:level]]
                            imageByCroppingToRect:extent];
            params.sourceGeneration = frame;
            CIImage *mask = [renderer refinedMaskFor:raw guide:nil background:nil params:params extent:extent];
            [renderer.ciContext render:mask toBitmap:pixel rowBytes:4 bounds:CGRectMake(80, 45, 1, 1)
                                format:kCIFormatRGBA8 colorSpace:nil];
            // A leaked pool buffer reaches the allocation limit and drops the history.
            CHECK(mask && renderer.previousMaskForBlend == mask && renderer.maskHistoryFrames == frame);
            // The camera delivers two frames for each new mask. The second reuses it.
            CHECK([renderer refinedMaskFor:raw guide:nil background:nil params:params extent:extent] == mask);
            CHECK(renderer.maskHistoryFrames == frame);
        }
    }
    CIImage *last = renderer.previousMaskForBlend;
    params.choke = 0.5;
    CHECK([renderer refinedMaskFor:last guide:nil background:nil params:params extent:extent] != last);

    // A mask that jumps from black to white is still between them on the next frame.
    renderer = [SpliceKitLiveCamRenderer new];
    params.choke = 0;
    for (CIColor *color in @[CIColor.blackColor, CIColor.whiteColor]) {
        params.sourceGeneration++;
        CIImage *raw = [[CIImage imageWithColor:color] imageByCroppingToRect:extent];
        [renderer.ciContext render:[renderer refinedMaskFor:raw guide:nil background:nil params:params extent:extent]
                          toBitmap:pixel rowBytes:4 bounds:CGRectMake(80, 45, 1, 1) format:kCIFormatRGBA8 colorSpace:nil];
    }
    CHECK(pixel[0] > 25 && pixel[0] < 230);
    puts("PASS mask feedback stays bounded on a capture-sized stack and repeats are reused");
}

int main(void) {
    @autoreleasepool {
        NSThread *thread = [[NSThread alloc] initWithBlock:^{ checkRecordingFormat(); checkMaskHistory(); exit(0); }];
        thread.stackSize = 544 * 1024; // the size of a capture queue's stack
        [thread start];
        sleep(60);
        fprintf(stderr, "FAIL mask history did not finish\n");
        return 1;
    }
}
