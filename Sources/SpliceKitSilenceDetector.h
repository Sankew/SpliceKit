#pragma once

#import <Foundation/Foundation.h>
#include <math.h>

// Run on the analysis queue. A long clip can produce many pipe buffers of
// JSON. Drain the output while the detector runs and never mix diagnostic
// text into the JSON. The caller distinguishes a failed analysis from [].
static NSArray<NSDictionary *> *SpliceKit_detectSilentRanges(NSTask *task, NSString *path,
                                                           double trim, double duration, double fileDuration) {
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
    NSDictionary *analysis = result[@"analysisRange"];
    if (![analysis isKindOfClass:NSDictionary.class] || ![result[@"filePath"] isEqual:path] ||
        ![result[@"channelAnalysisVersion"] isEqual:@2] || ![result[@"audioTrackCount"] isEqual:@1] ||
        CFGetTypeID((__bridge CFTypeRef)result[@"audioTrackCount"]) == CFBooleanGetTypeID()) return nil;
    for (id number in @[result[@"totalDuration"] ?: NSNull.null, analysis[@"start"] ?: NSNull.null,
                        analysis[@"end"] ?: NSNull.null]) {
        if (![number isKindOfClass:NSNumber.class] || !isfinite([number doubleValue]) ||
            CFGetTypeID((__bridge CFTypeRef)number) == CFBooleanGetTypeID()) return nil;
    }
    if (fabs([result[@"totalDuration"] doubleValue] - fileDuration) >= 0.001 ||
        fabs([analysis[@"start"] doubleValue] - trim) > 1e-7 ||
        fabs([analysis[@"end"] doubleValue] - trim - duration) > 1.5 / 44100) return nil;
    double previousEnd = trim - 1e-7;
    for (NSDictionary *range in ranges) {
        if (![range isKindOfClass:NSDictionary.class]) return nil;
        NSNumber *start = range[@"start"], *end = range[@"end"];
        if (![start isKindOfClass:NSNumber.class] || ![end isKindOfClass:NSNumber.class] ||
            CFGetTypeID((__bridge CFTypeRef)start) == CFBooleanGetTypeID() ||
            CFGetTypeID((__bridge CFTypeRef)end) == CFBooleanGetTypeID() ||
            !isfinite(start.doubleValue) || !isfinite(end.doubleValue) ||
            start.doubleValue < previousEnd || end.doubleValue <= start.doubleValue ||
            end.doubleValue > trim + duration + 1e-7) return nil;
        previousEnd = end.doubleValue;
    }
    return ranges;
}
