// The recording clock draws a new full-canvas image every second. The renderer
// must reuse it within that second and let go of the earlier ones.
#import "../Sources/SpliceKitLiveCam.m"
void SpliceKit_log(NSString *format, ...) {}
#define CHECK(c) do { if (!(c)) { fprintf(stderr, "%s:%d failed: %s\n", __FILE__, __LINE__, #c); return 1; } } while (0)

int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        SpliceKitLiveCamRenderer *renderer = [[SpliceKitLiveCamRenderer alloc] init];
        CGRect preview = CGRectMake(0, 0, 64, 36), recording = CGRectMake(0, 0, 96, 54);
        NSColor *tint = NSColor.whiteColor;
        for (int second = 0; second < 60; second++) {
            NSString *clock = [NSString stringWithFormat:@"10:00:%02d", second];
            CHECK([renderer recordingOverlayForExtent:preview timestamp:clock]);
            CHECK([renderer recordingOverlayForExtent:recording timestamp:clock]);
            CHECK([renderer timestampOverlayForExtent:preview timestamp:clock tint:tint prefix:@""]);
            CHECK([renderer timestampOverlayForExtent:recording timestamp:clock tint:tint prefix:@""]);
            NSArray *keys = [renderer.overlayKeys copy];
            CHECK(keys.count == 4 && renderer.overlayCache.count == 4);
            // The rest of the second draws nothing new.
            CHECK([renderer recordingOverlayForExtent:preview timestamp:clock]);
            CHECK([renderer.overlayKeys isEqual:keys]);
        }
        puts("PASS LiveCam keeps only the current clock images");
    }
}
