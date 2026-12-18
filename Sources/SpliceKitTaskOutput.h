#pragma once

#import <Foundation/Foundation.h>
#include <errno.h>
#include <poll.h>
#include <unistd.h>

// Synchronous helpers run on a worker queue. Both pipes must be drained
// before waiting for exit, even when the child writes all its stderr first.
// Omit diagnostics for commands that use one combined log (swift build).
static inline NSData *SpliceKit_captureTask(NSTask *task, NSData **diagnostics, NSError **error) {
    NSPipe *output = [NSPipe pipe];
    NSPipe *errors = diagnostics ? [NSPipe pipe] : output;
    task.standardOutput = output;
    task.standardError = errors;
    if (![task launchAndReturnError:error]) return nil;

    // Poll on the calling thread so concurrent requests cannot starve a
    // second pipe reader on the same queue. POLLHUP can still carry bytes.
    struct pollfd streams[] = {
        { output.fileHandleForReading.fileDescriptor, POLLIN, 0 },
        { errors.fileHandleForReading.fileDescriptor, POLLIN, 0 }
    };
    NSMutableData *out = [NSMutableData data];
    NSMutableData *err = diagnostics ? [NSMutableData data] : nil;
    nfds_t count = diagnostics ? 2 : 1;
    nfds_t remaining = count;
    int failure = 0;
    while (remaining && !failure) {
        if (poll(streams, count, -1) < 0) {
            if (errno == EINTR) continue;
            failure = errno;
            break;
        }
        for (nfds_t i = 0; i < count; ++i) {
            if (streams[i].fd < 0 || !streams[i].revents) continue;
            unsigned char bytes[16384];
            ssize_t size = read(streams[i].fd, bytes, sizeof(bytes));
            if (size > 0) {
                [(i == 0 ? out : err) appendBytes:bytes length:(NSUInteger)size];
            } else if (size == 0) {
                streams[i].fd = -1;
                remaining--;
            } else if (errno != EINTR && errno != EAGAIN) {
                failure = errno;
                break;
            }
        }
    }
    [output.fileHandleForReading closeAndReturnError:nil];
    if (diagnostics) [errors.fileHandleForReading closeAndReturnError:nil];
    [task waitUntilExit];
    if (failure) {
        if (error) *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:failure userInfo:nil];
        return nil;
    }
    if (diagnostics) *diagnostics = err;
    // Nonzero exits still have useful output. Callers check terminationStatus.
    return out;
}

// Keep the query and generated source private to this invocation, including
// overlapping calls to the same engine. Remove them even if launch fails.
static inline NSData *SpliceKit_runPaletteScript(NSTask *task, NSString *source,
                                                 NSData **diagnostics, NSError **error) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *directory = [fm.temporaryDirectory URLByAppendingPathComponent:NSUUID.UUID.UUIDString
                                                             isDirectory:YES];
    if (![fm createDirectoryAtURL:directory withIntermediateDirectories:NO
                        attributes:@{NSFilePosixPermissions: @0700} error:error]) return nil;
    @try {
        NSURL *file = [directory URLByAppendingPathComponent:@"splicekit_ai.swift"];
        if (![source writeToURL:file atomically:YES encoding:NSUTF8StringEncoding error:error]) return nil;
        task.arguments = @[file.path];
        return SpliceKit_captureTask(task, diagnostics, error);
    } @finally {
        [fm removeItemAtURL:directory error:nil];
    }
}
