#pragma once

#import <Foundation/Foundation.h>
#include <math.h>

// Run on the analysis queue. A long clip can produce many pipe buffers of
// JSON. Drain the output while the detector runs and never mix diagnostic
// text into the JSON. The caller distinguishes a failed analysis from [].
static NSArray<NSDictionary *> *SpliceKit_detectSilentRanges(NSTask *task) {
    NSPipe *output = [NSPipe pipe];
    task.standardOutput = output;
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    if (![task launchAndReturnError:nil]) return nil;

    NSFileHandle *reader = output.fileHandleForReading;
    NSError *error = nil;
    NSData *data = [reader readDataToEndOfFileAndReturnError:&error];
    [reader closeAndReturnError:nil];
    [task waitUntilExit];
    if (error || !data.length || task.terminationStatus != 0) return nil;

    id result = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    NSArray *ranges = [result isKindOfClass:NSDictionary.class] ? result[@"silentRanges"] : nil;
    if (![ranges isKindOfClass:NSArray.class]) return nil;
    double previousEnd = 0;
    for (NSDictionary *range in ranges) {
        if (![range isKindOfClass:NSDictionary.class]) return nil;
        NSNumber *start = range[@"start"], *end = range[@"end"];
        if (![start isKindOfClass:NSNumber.class] || ![end isKindOfClass:NSNumber.class] ||
            CFGetTypeID((__bridge CFTypeRef)start) == CFBooleanGetTypeID() ||
            CFGetTypeID((__bridge CFTypeRef)end) == CFBooleanGetTypeID() ||
            !isfinite(start.doubleValue) || !isfinite(end.doubleValue) ||
            start.doubleValue < previousEnd || end.doubleValue <= start.doubleValue) return nil;
        previousEnd = end.doubleValue;
    }
    return ranges;
}

// A successful action dispatch is not proof that FCP split and selected
// the intended segment. Check both boundaries before issuing a ripple delete.
static BOOL SpliceKit_silenceSelectionMatches(NSDictionary *state, double start, double end, double fps) {
    if (![state[@"selectedCount"] isEqual:@1] || !isfinite(fps) || fps <= 0 || end <= start) return NO;
    for (NSDictionary *item in state[@"items"]) {
        if (![item[@"selected"] boolValue]) continue;
        NSNumber *left = item[@"startTime"][@"seconds"], *right = item[@"endTime"][@"seconds"];
        return left && right && [item[@"lane"] integerValue] == 0 &&
               fabs(left.doubleValue - start) < 0.5 / fps &&
               fabs(right.doubleValue - end) < 0.5 / fps;
    }
    return NO;
}
