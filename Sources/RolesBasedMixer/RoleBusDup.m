// RoleBusDup.m — duplicated projects keep their role busses (2026-11-24).
// Saved busses live in <library>/__RoleBus/<project id>.plist. A duplicate (Duplicate Project, Duplicate Project As,
// Snapshot Project, copy to another library) gets a NEW project id, so it had no busses while the mixes were hidden.
// Every FCP duplicate path goes through +[FFLibraryTask prepareMove:to:options:copy:isSnapshot:moveLibrary:error:]
// (the 6-arg variant forwards to it). With copy:YES the task maps each old object's persistentID to its new clip.
// After FCP made the copy we copy the whole store file (every bus stack with its volume/pan keys and effects,
// enabled state, lanes, focus, view settings) from the old project id to the new one. Existing files are never
// replaced wholesale. Only completed, mapped transfers qualify. Included from RoleBus.m.

static id (*gRBDupOrig)(id, SEL, id, id, id, BOOL, BOOL, BOOL, id *);

// best effort: the FFAnchoredSequence behind a project object (sequence, project clip or event project)
static id rbdup_seqOf(id o) {
    if (!o) return nil;
    Class sc = objc_getClass("FFAnchoredSequence");
    @try {
        if ((sc && [o isKindOfClass:sc]) || ([o respondsToSelector:SEL_("primaryObject")] &&
            [o respondsToSelector:SEL_("mediaIdentifier")] && bool0(o, "isProject"))) return o;
        static const char *sels[] = { "sequence", "project", "media", "targetSequenceRecord" };
        for (int i = 0; i < 4; i++) { const char *s = sels[i];
            if (![o respondsToSelector:SEL_(s)]) continue;
            id v = msg0(o, s);
            if (!v || v == o) continue;
            if (sc && [v isKindOfClass:sc]) return v;
            if ([v respondsToSelector:SEL_("sequence")]) { id q = msg0(v, "sequence"); if (sc && [q isKindOfClass:sc]) return q; }
        }
    } @catch (id e) {}
    return nil;
}
static NSString *rbdup_storeFile(id seq) {
    NSString *sid = str(msg0(seq, "mediaIdentifier")); NSString *lib = libPathOfSeq(seq);
    if (!sid.length || !lib.length) return nil;
    NSString *safe = [[sid stringByReplacingOccurrencesOfString:@"/" withString:@"_"] stringByReplacingOccurrencesOfString:@":" withString:@"_"];
    return [[[lib stringByAppendingPathComponent:@"__RoleBus"] stringByAppendingPathComponent:safe] stringByAppendingPathExtension:@"plist"];
}
static void rbdup_collect(id o, NSMutableArray *out, int depth) {
    if (!o || depth > 3) return;
    if ([o isKindOfClass:[NSArray class]] || [o isKindOfClass:[NSSet class]] || [o isKindOfClass:[NSOrderedSet class]]) { for (id x in o) rbdup_collect(x, out, depth + 1); return; }
    if ([o isKindOfClass:[NSDictionary class]]) { for (id x in [(NSDictionary *)o allValues]) rbdup_collect(x, out, depth + 1); return; }
    [out addObject:o];
}
// copies the store file of oldSeq to newSeq (same or another library). Returns a log string.
static NSString *rbdup_copyFile(NSString *src, NSString *dst, id newSeq);
static NSString *rbdup_copyStore(id oldSeq, id newSeq) { return rbdup_copyFile(rbdup_storeFile(oldSeq), rbdup_storeFile(newSeq), newSeq); }
static BOOL rbdup_hasPopulatedBusses(NSString *path) {
    if (!path || ![[NSFileManager defaultManager] fileExistsAtPath:path]) return NO;
    NSDictionary *o = [NSDictionary dictionaryWithContentsOfFile:path];
    return [o isKindOfClass:[NSDictionary class]] && [o[@"busses"] isKindOfClass:[NSDictionary class]] && [o[@"busses"] count] > 0;
}
static BOOL rbdup_isNativeFile(NSString *path) {
    if (!path) return NO;
    if (gRBNNativeFiles && [gRBNNativeFiles containsObject:path]) return YES;
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) return NO;
    NSDictionary *o = [NSDictionary dictionaryWithContentsOfFile:path];
    return rb_validStore(o, path) && [o[@"native"] boolValue];
}
static NSString *rbdup_transferFile(NSString *src, NSDictionary *snapshot, NSString *dst, id newSeq, BOOL move, BOOL *copied) {
    if (copied) *copied = NO;
    if (!src || !dst) return [NSString stringWithFormat:@"no path (src=%@ dst=%@)", src, dst];
    if ([src isEqual:dst]) return @"same project id";
    NSFileManager *fm = [NSFileManager defaultManager];
    if (!snapshot) return [NSString stringWithFormat:@"source had no verified mix at copy time (%@)", src.lastPathComponent];
    if (!rb_validStore(snapshot, src)) return @"source mix or project identity unverified";
    if (rbdup_isNativeFile(dst)) return @"target is a Native Mix copy, kept without busses";
    if ([fm fileExistsAtPath:dst] && ![NSDictionary dictionaryWithContentsOfFile:dst]) return @"target unreadable, kept";
    if (rbdup_hasPopulatedBusses(dst)) {       // only a file that already holds populated busses is kept (view-state-only or empty files are filled)
        return [NSString stringWithFormat:@"target already has busses, kept (%@)", dst.lastPathComponent];
    }
    NSMutableDictionary *d = [snapshot mutableCopy];
    if (![d isKindOfClass:[NSDictionary class]]) return @"source unreadable";
    d[@"id"] = dst;
    if (![d[@"busses"] isKindOfClass:NSDictionary.class]) return @"source has no mixer settings";
    // The Off action belongs to the original project. The host can copy
    // an unconfirmed live clip too, so its saved mute must still win on
    // the duplicate until that specific bus is verified or rebuilt.
    if (!move) [d removeObjectForKey:kOffRecovery];
    NSDictionary *existing = [NSDictionary dictionaryWithContentsOfFile:dst];
    if (existing) {
        // Older presentation-only files omitted the bus dictionary.
        // Reject contradictory recovery even if the target has no buses.
        NSMutableDictionary *view = [existing mutableCopy];
        if (!view[@"busses"]) view[@"busses"] = @{};
        if (!rb_validStore(view, dst) || [view[@"busses"] count] || view[kOffRecovery] || [view[@"native"] boolValue])
            return @"target occupied or inconsistent, kept";
        // Only presentation belongs to the destination. Verification,
        // effect masks and the timebase travel with the captured audio.
        if (view[@"focus"]) d[@"focus"] = view[@"focus"];
        if (view[@"ui"]) {
            if (![view[@"ui"] isKindOfClass:NSDictionary.class] ||
                (d[@"ui"] && ![d[@"ui"] isKindOfClass:NSDictionary.class])) return @"unreadable view preferences";
            NSMutableDictionary *ui = [view[@"ui"] mutableCopy];
            if (d[@"ui"][@"bypass"]) ui[@"bypass"] = d[@"ui"][@"bypass"];
            else [ui removeObjectForKey:@"bypass"];
            d[@"ui"] = ui;
        }
    }
    NSString *nm = str(msg0(newSeq, "displayName")); if (nm.length) d[@"project"] = nm;
    d[@"copiedFrom"] = src;
    if (![rbdup_storeFile(newSeq) isEqual:dst] ||
        ![fm fileExistsAtPath:libPathOfSeq(newSeq)] ||
        (![fm fileExistsAtPath:dst.stringByDeletingLastPathComponent] &&
         ![fm createDirectoryAtPath:dst.stringByDeletingLastPathComponent withIntermediateDirectories:NO attributes:nil error:nil]))
        return @"destination unavailable";
    BOOL ok = rb_publishStore(dst, d, existing);
    if (ok) {
        if (copied) *copied = YES;
        @synchronized (gStore) { [gStore removeObjectForKey:dst]; }
        @synchronized (gStartRec) { [gStartRec removeObjectForKey:dst]; }
        [gUIState removeObjectForKey:dst];
        rbNativeForget(dst);
        gRBGen++;
        if ([rbdup_storeFile(activeSequence()) isEqual:dst]) rbm_rebuild();      // the duplicate is already open
    }
    return [NSString stringWithFormat:@"copied %lu bus(ses) %@ -> %@ ok=%d", (unsigned long)[d[@"busses"] count], src.lastPathComponent, dst.lastPathComponent, ok];
}
static NSString *rbdup_copyFile(NSString *src, NSString *dst, id newSeq) {
    return rbdup_transferFile(src, src ? [NSDictionary dictionaryWithContentsOfFile:src] : nil, dst, newSeq, NO, NULL);
}
// Capture the destination BEFORE invoking the host. Neither an ID reset,
// an elapsed delay nor a matching display name proves a completed transfer.
static id rbdup_library(id dest) {
    for (int i = 0; dest && i < 3; i++) {
        id lib = msg0(dest, "library") ?: dest;
        if ([lib respondsToSelector:SEL_("events")] && [msg0(lib, "URL") isFileURL]) return lib;
        NSURL *url = [lib isKindOfClass:NSURL.class] ? lib : msg0(lib, "URL");
        if ([url isKindOfClass:NSURL.class] && url.isFileURL) {
            id found = nil;
            for (id doc in msg0(objc_getClass("FFLibraryDocument"), "copyActiveLibraries")) {
                id candidate = msg0(doc, "library") ?: doc;
                if (![url isEqual:msg0(candidate, "URL")]) continue;
                if (found) return nil;
                found = candidate;
            }
            return found;
        }
        dest = msg0(dest, "libraryItem");
    }
    return nil;
}
static NSDictionary *rbdup_projects(id lib) {
    id events = msg0(lib, "events");
    if (!events) return nil;
    NSMutableDictionary *projects = [NSMutableDictionary dictionary];
    for (id ev in events) {
        id items = msg0(ev, "projects");
        if (!items) return nil;
        for (id pr in items) {
            id seq = msg0(pr, "sequence");
            NSString *path = rbdup_storeFile(seq);
            if (!path || projects[path] || !bool0(seq, "isProject") ||
                ![libPathOfSeq(seq) isEqual:[msg0(lib, "URL") path]]) return nil;
            projects[path] = pr;
        }
    }
    return [projects copy];
}
// FCP hands Duplicate, and its result map, a browser stand-in: an
// FFAnchoredSequence with a dummy media ID that is the same for every
// project. Its targetSequenceRecord names the project it stands for.
static id rbdup_projectOf(id item) {
    id seq = rbdup_seqOf(item);
    id record = [seq respondsToSelector:SEL_("targetSequenceRecord")] ? msg0(seq, "targetSequenceRecord") : nil;
    id real = [record respondsToSelector:SEL_("sequence")] ? msg0(record, "sequence") : nil;
    return real && bool0(real, "isProject") ? real : seq;
}
static NSDictionary *rbdup_capture(id move, id to, BOOL copy) {
    id lib = rbdup_library(to);
    NSString *path = [msg0(lib, "URL") path];
    if (![path hasSuffix:@".fcpbundle"] || [path.lastPathComponent hasPrefix:@"com.apple.flexo-tmp"]) return nil;
    NSDictionary *before = rbdup_projects(lib);
    if (!before) return nil;
    NSMutableArray *old = [NSMutableArray array], *seqs = [NSMutableArray array];
    for (id pr in before.allValues) [seqs addObject:msg0(pr, "sequence")];
    rbdup_collect(move, old, 0);
    NSMutableDictionary *sources = [NSMutableDictionary dictionary], *pids = [NSMutableDictionary dictionary];
    NSMutableDictionary *snapshots = [NSMutableDictionary dictionary];
    for (id item in old) {
        id seq = rbdup_projectOf(item);
        if (!bool0(seq, "isProject")) continue;
        NSString *src = rbdup_storeFile(seq);
        if (!src || [libPathOfSeq(seq).lastPathComponent hasPrefix:@"com.apple.flexo-tmp"] ||
            (sources[src] && sources[src] != seq)) return nil;
        if (!sources[src]) {
            // Capture the immutable plist before invoking the host command,
            // including the keyframe timebase. A late task map must never
            // cause a second read of a source that the editor has changed.
            NSDictionary *snapshot = [NSDictionary dictionaryWithContentsOfFile:src];
            if (snapshot) {
                if (!rb_validStore(snapshot, src)) return nil;
                if (![snapshot[@"startTime"] isKindOfClass:NSDictionary.class] && !snapshot[@"startTC"]) {
                    NSDictionary *time = msg0(seq, "startTimeDict");
                    CMTime base = rbs_time(time);
                    if (!CMTIME_IS_NUMERIC(base)) return nil;
                    NSMutableDictionary *withTime = [snapshot mutableCopy];
                    withTime[@"startTime"] = [time copy]; withTime[@"startTC"] = @(CMTimeGetSeconds(base));
                    snapshot = [withTime copy];
                }
                snapshots[src] = snapshot;
            } else if ([NSFileManager.defaultManager fileExistsAtPath:src]) return nil;
        }
        sources[src] = seq;
        for (id obj in @[item,seq]) {
            id pid = msg0(obj, "persistentID");
            if (!pid || ![pid conformsToProtocol:@protocol(NSCopying)]) continue;
            if (pids[pid] && ![pids[pid] isEqual:src]) return nil;
            pids[pid] = src;
        }
    }
    if (!pids.count || !sources.count) return nil;
    return @{@"lib":lib, @"path":path, @"before":before, @"seqs":seqs, @"sources":sources, @"pids":pids, @"copy":@(copy), @"snapshots":[snapshots copy]};
}
// Map a request to actual newly resident project objects. The task map may
// contain unrelated media. Every project being transferred must match exactly.
// FFLibraryTask itself reports neither state. Honour them where they exist.
// Otherwise a complete map to projects resident in the library is the proof.
static BOOL rbdup_cancelled(id task) { return [task respondsToSelector:SEL_("isCancelled")] && bool0(task, "isCancelled"); }
static NSDictionary *rbdup_completed(NSDictionary *ticket) {
    id task = ticket[@"task"], lib = ticket[@"lib"];
    if (!task || ([task respondsToSelector:SEL_("isFinished")] && !bool0(task, "isFinished")) ||
        rbdup_cancelled(task) || msg0(task, "error") ||
        ![ticket[@"path"] isEqual:[msg0(lib, "URL") path]]) return nil;
    id map = msg0(task, "oldMediaPersistentIDToNewClipMap");
    if (![map isKindOfClass:NSMapTable.class] && ![map isKindOfClass:NSDictionary.class]) return nil;
    NSDictionary *projects = rbdup_projects(lib);
    if (!projects) return nil;
    NSMutableDictionary *result = [NSMutableDictionary dictionary], *used = [NSMutableDictionary dictionary];
    for (id pid in ticket[@"pids"]) {
        id item = [map objectForKey:pid];
        if (!item) continue;
        NSString *src = ticket[@"pids"][pid];
        id seq = rbdup_projectOf(item);
        NSString *dst = rbdup_storeFile(seq);
        if (!dst || !projects[dst] || [dst isEqual:src] || ticket[@"before"][dst] || ticket[@"sources"][dst] ||
            [ticket[@"seqs"] indexOfObjectIdenticalTo:seq] != NSNotFound ||
            [[ticket[@"before"] allValues] indexOfObjectIdenticalTo:projects[dst]] != NSNotFound ||
            msg0(projects[dst], "sequence") != seq ||
            (used[dst] && ![used[dst] isEqual:src]) ||
            (result[src] && result[src] != projects[dst])) return nil;
        if ([ticket[@"copy"] boolValue] && (seq == ticket[@"sources"][src] ||
            ![src isEqual:rbdup_storeFile(ticket[@"sources"][src])])) return nil;
        used[dst] = src;
        result[src] = projects[dst];
    }
    return result.count == [ticket[@"sources"] count] ? result : nil;
}
static void rbdup_finishTransfer(NSDictionary *ticket, NSUInteger attempt) {
    @try {
        NSDictionary *pairs = rbdup_completed(ticket);
        id task = ticket[@"task"];
        if (!pairs) {
            static const int delays[] = {1, 2, 4, 8, 16, 32, 64};
            if (attempt < sizeof delays / sizeof delays[0] && task && !rbdup_cancelled(task)) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delays[attempt] * (int64_t)NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                    rbdup_finishTransfer(ticket, attempt + 1);
                });
            } else rb_log(@"dup: no confirmed completed project mapping, stores untouched");
            return;
        }
        for (NSString *src in pairs) {
            id seq = msg0(pairs[src], "sequence");
            if (rbdup_completed(ticket)[src] != pairs[src]) break;
            rb_log(@"dup: %@", rbdup_transferFile(src, ticket[@"snapshots"][src], rbdup_storeFile(seq), seq, ![ticket[@"copy"] boolValue], NULL));
        }
        // Keep the source file, including on moves. An incomplete event list
        // cannot authorize retiring a project's only durable mix.
    } @catch (id e) { rb_log(@"dup: could not confirm transfer %@", e); }
}
static id rbdup_prepareMove(id cls, SEL sel, id move, id to, id options, BOOL copy, BOOL isSnapshot, BOOL moveLibrary, id *err) {
    NSDictionary *capture = nil;
    BOOL native = tRBNCommand;
    if (native) ++tRBNTaskCount;
    @try { capture = rbdup_capture(move, to, copy); }
    @catch (id e) { rb_log(@"dup: could not establish transfer identity %@", e); }
    id task = gRBDupOrig(cls, sel, move, to, options, copy, isSnapshot, moveLibrary, err);
    @try {
        if (!task || !capture) { rb_log(@"dup: no task or unambiguous source and destination"); return task; }
        NSMutableDictionary *ticket = [capture mutableCopy]; ticket[@"task"] = task;
        if (native) {
            if (copy && !isSnapshot && !moveLibrary && tRBNTaskCount == 1 && [capture[@"sources"] count] == 1 &&
                capture[@"sources"][rbdup_storeFile(gRBN2Orig)] == gRBN2Orig) gRBNTransfer = [ticket copy];
        } else dispatch_async(dispatch_get_main_queue(), ^{ rbdup_finishTransfer(ticket, 0); });
    } @catch (id e) { rb_log(@"dup: transfer skipped %@", e); }
    return task;
}
// bridge: copy the saved busses of project <from> to project <to> by display name (for duplicates made before this fix)
static id rbdup_c_copy(id self, SEL _cmd, NSString *from, NSString *to) {
    id fromSeq = nil, toSeq = nil;
    @try {
        id libs = ((id(*)(id,SEL))objc_msgSend)(objc_getClass("FFLibraryDocument"), SEL_("copyActiveLibraries"));
        for (id doc in libs) {
            id lib = [doc respondsToSelector:SEL_("library")] ? msg0(doc, "library") : doc;
            for (id s in [msg0(lib, "_deepLoadedSequences") allObjects]) {
                NSString *n = str(msg0(s, "displayName"));
                if (!((BOOL(*)(id,SEL))objc_msgSend)(s, SEL_("isProject")) && ![s respondsToSelector:SEL_("hasContainedItems")]) continue;
                if ([n isEqual:from] && !fromSeq) fromSeq = s;
                if ([n isEqual:to] && !toSeq) toSeq = s;
            }
        }
    } @catch (id e) { return [NSString stringWithFormat:@"exception %@", e]; }
    if (!fromSeq || !toSeq) return [NSString stringWithFormat:@"not found from=%@ to=%@", fromSeq ? @"ok" : @"-", toSeq ? @"ok" : @"-"];
    NSString *r = rbdup_copyStore(fromSeq, toSeq); rb_log(@"dup (by hand): '%@' -> '%@': %@", from, to, r); return r;
}
// bridge: read-only, mix clips and store file of a project by display name
static id rbdup_c_info(id self, SEL _cmd, NSString *name) {
    NSMutableString *o = [NSMutableString string];
    @try {
        id libs = ((id(*)(id,SEL))objc_msgSend)(objc_getClass("FFLibraryDocument"), SEL_("copyActiveLibraries"));
        for (id doc in libs) {
            id lib = [doc respondsToSelector:SEL_("library")] ? msg0(doc, "library") : doc;
            for (id s in [msg0(lib, "_deepLoadedSequences") allObjects]) {
                if (![str(msg0(s, "displayName")) isEqual:name]) continue;
                NSArray *mc = findBusClips(msg0(s, "primaryObject")); NSString *f = rbdup_storeFile(s);
                [o appendFormat:@"%@ id=%@ mixClips=%lu file=%@ exists=%d\n", name, msg0(s, "mediaIdentifier"), (unsigned long)mc.count, f.lastPathComponent, f ? [[NSFileManager defaultManager] fileExistsAtPath:f] : 0];
            }
        }
    } @catch (id e) { [o appendFormat:@"exception %@", e]; }
    return o.length ? o : @"not found";
}
// bridge: put the busses saved in a store FILE onto the ACTIVE project's shown mix clips (one undo step).
// For a duplicate whose mixes were shown fresh before its bus file existed. Roles without a shown clip use the file as saved busses.
static id rbdup_c_apply(id self, SEL _cmd, NSString *path) {
    id seq = activeSequence(); id root = rbm_root();
    if (!seq || !root) return @"no open project";
    NSDictionary *file = [NSDictionary dictionaryWithContentsOfFile:path];
    NSDictionary *busses = [file[@"busses"] isKindOfClass:[NSDictionary class]] ? file[@"busses"] : nil;
    if (!busses) return [NSString stringWithFormat:@"no busses in %@", path];
    NSMutableString *o = [NSMutableString stringWithFormat:@"'%@': ", str(msg0(seq, "displayName"))]; int n = 0, off = 0, stored = 0;
    NSString *key = seqKeyOf(root);
    if (key) {
        NSMutableDictionary *ents = rbm_entries(root, YES);
        for (NSString *u in busses) {
            NSDictionary *se = busses[u]; if (![se isKindOfClass:[NSDictionary class]]) continue;
            NSData *sd = [se[@"stackData"] isKindOfClass:[NSData class]] ? se[@"stackData"] : nil;
            id st = sd ? unarchive(sd) : nil;
            if (!st) continue;
            NSMutableDictionary *e = [ents[u] isKindOfClass:[NSMutableDictionary class]] ? ents[u] : [NSMutableDictionary dictionary];
            e[@"stack"] = st; e[@"stackData"] = sd;
            if ([se[@"name"] isKindOfClass:[NSString class]]) e[@"name"] = se[@"name"];
            if ([se[@"clipData"] isKindOfClass:[NSData class]]) e[@"clipData"] = se[@"clipData"];
            if ([se[@"enabled"] isKindOfClass:[NSNumber class]]) e[@"enabled"] = se[@"enabled"];
            ents[u] = e; stored++;
        }
        @synchronized (gStore) { gStore[key] = ents; }
        writeStore(key, seqNameOf(root), ents);
    }
    NSString *act = @"Apply Copied Busses"; BOOL grouped = NO;
    @try { ((void(*)(id,SEL,id))objc_msgSend)(seq, SEL_("actionBegin:"), act); grouped = YES; } @catch (id e) { rb_log(@"dup apply: begin exception %@", e); }
    @try {
        for (NSDictionary *cd in findBusClips(root)) {
            id clip = cd[@"clip"]; NSString *ck = isMasterClip(clip) ? kMasterUID : busKeyOfClip(clip);
            NSDictionary *e = ck ? busses[ck] : nil; if (!e) continue;
            id src = unarchive(e[@"stackData"]); id dst = msg0(clip, "localAudioEffects");
            if (!src || !dst) { [o appendFormat:@"[%@ failed] ", str(msg0(clip, "displayName"))]; continue; }
            @try { rbm_syncStack(dst, src); rbm_markDirty(dst); n++; } @catch (id ex) { [o appendFormat:@"[%@ exception] ", str(msg0(clip, "displayName"))]; continue; }
            if ([e[@"enabled"] isKindOfClass:[NSNumber class]] && ![e[@"enabled"] boolValue] && clipOn(clip)) { rbsm_setClipOn(seq, clip, NO); off++; }
        }
    } @finally {
        if (grouped) { NSError *ge = nil; @try { ((BOOL(*)(id,SEL,id,BOOL,NSError **))objc_msgSend)(seq, SEL_("actionEnd:save:error:"), act, YES, &ge); } @catch (id e) { rb_log(@"dup apply: end exception %@", e); } }
    }
    rbm_rebuild();
    [o appendFormat:@"%d saved, %d mix clip(s) given their saved bus, %d disabled", stored, n, off];
    rb_log(@"dup apply from %@: %@", path.lastPathComponent, o);
    return o;
}
static void rbdup_install(Class meta) {
#ifdef ROLEBUS_TEST_ACCESSORS
    class_replaceMethod(meta, SEL_("rb_d_copy:to:"), (IMP)rbdup_c_copy, "@@:@@");
    class_replaceMethod(meta, SEL_("rb_dup_info:"), (IMP)rbdup_c_info, "@@:@");
    class_replaceMethod(meta, SEL_("rb_d_apply:"), (IMP)rbdup_c_apply, "@@:@");
#else
    (void)meta;
#endif
    Class c = objc_getClass("FFLibraryTask");
    Method m = c ? class_getClassMethod(c, SEL_("prepareMove:to:options:copy:isSnapshot:moveLibrary:error:")) : NULL;
    if (!m) { rb_log(@"dup: prepareMove hook NOT installed"); return; }
    gRBDupOrig = (id(*)(id,SEL,id,id,id,BOOL,BOOL,BOOL,id*))method_getImplementation(m);
    SpliceKit_setImplementation(object_getClass(c), m, (IMP)rbdup_prepareMove);
    rb_log(@"dup: prepareMove hook installed (duplicated projects keep their busses)");
}
