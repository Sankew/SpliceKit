//
//  SpliceKitEditGuard.m
//  Keeps bridge edits out of Final Cut Pro's modal loops.
//
//  Main-thread RPC blocks run in kCFRunLoopCommonModes, so they also run while a
//  dialog is open. Editing there leaves FFUndoManager half finished and can crash
//  Final Cut Pro. Handlers that edit run inside SpliceKit_guardEdit, and every
//  main-thread block they queue checks for a dialog in the same turn as the edit.
//

#import "SpliceKit.h"
#import <AppKit/AppKit.h>

@interface SKEditGuard : NSObject
@property (atomic) BOOL refused, ran;
@end
@implementation SKEditGuard
@end

// The guard belongs to the thread that runs the handler. guardEdit owns it.
static _Thread_local __unsafe_unretained SKEditGuard *sEditGuard;

NSDictionary *SpliceKit_openDialogError(void) {
    BOOL open = NSApp.modalWindow != nil;
    for (NSWindow *window in NSApp.windows) {
        if (open) break;
        open = window.attachedSheet != nil;
    }
    return open ? @{@"error": @"A dialog is open in Final Cut Pro. Close it before editing (see dialog.detect)."} : nil;
}

BOOL SpliceKit_isGuardingEdit(void) {
    return sEditGuard != nil;
}

dispatch_block_t SpliceKit_guardedBlock(dispatch_block_t block) {
    SKEditGuard *guard = sEditGuard;
    if (!guard) return block;
    return ^{
        // Once one step is refused, later steps must not edit around the gap.
        if (guard.refused || SpliceKit_openDialogError()) {
            guard.refused = YES;
            return;
        }
        guard.ran = YES;
        block();
    };
}

NSDictionary *SpliceKit_guardEdit(NSDictionary *(^edit)(void)) {
    if (sEditGuard) return edit();
    SKEditGuard *guard = [SKEditGuard new];
    NSDictionary *reply = nil;
    sEditGuard = guard;
    @try {
        reply = edit();
    } @finally {
        sEditGuard = nil;
    }
    if (!guard.refused) return reply;
    if (!guard.ran) return @{@"error": @"A dialog is open in Final Cut Pro. Close it before editing (see dialog.detect)."};
    return @{@"error": @"A dialog opened in Final Cut Pro partway through. Some changes may already be made. "
                       @"Close it, then check the timeline before retrying.",
             @"partial": @YES, @"uncertain": @YES};
}
