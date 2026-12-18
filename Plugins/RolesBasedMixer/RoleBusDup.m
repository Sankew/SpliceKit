// RoleBusDup.m — duplicated projects keep their role busses (2026-11-24).
// Saved busses live in <library>/__RoleBus/<project id>.plist. A duplicate (Duplicate Project, Duplicate Project As,
// Snapshot Project, copy to another library) gets a NEW project id, so it had no busses while the mixes were hidden.
// Every FCP duplicate path goes through +[FFLibraryTask prepareMove:to:options:copy:isSnapshot:moveLibrary:error:]
// (the 6-arg variant forwards to it). With copy:YES the task maps each old object's persistentID to its new clip.
// After FCP made the copy we copy the whole store file (every bus stack with its volume/pan keys and effects,
// enabled state, lanes, focus, view settings) from the old project id to the new one. Existing files are never
// overwritten. Included from RoleBus.m.

static id (*gRBDupOrig)(id, SEL, id, id, id, BOOL, BOOL, BOOL, id *);

// best effort: the FFAnchoredSequence behind a project object (sequence, project clip or event project)
static id rbdup_seqOf(id o) {
    if (!o) return nil;
    Class sc = objc_getClass("FFAnchoredSequence");
    @try {
        if (sc && [o isKindOfClass:sc]) return o;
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
    return [o isKindOfClass:[NSDictionary class]] && [o[@"native"] boolValue];
}
static NSString *rbdup_copyFile(NSString *src, NSString *dst, id newSeq) {
    if (!src || !dst) return [NSString stringWithFormat:@"no path (src=%@ dst=%@)", src, dst];
    if ([src isEqual:dst]) return @"same project id";
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:src]) return [NSString stringWithFormat:@"source has no saved busses (%@)", src.lastPathComponent];
    if (rbdup_isNativeFile(dst)) return @"target is a Native Mix copy, kept without busses";
    if (rbdup_hasPopulatedBusses(dst)) {       // only a file that already holds populated busses is kept (view-state-only or empty files are filled)
        return [NSString stringWithFormat:@"target already has busses, kept (%@)", dst.lastPathComponent];
    }
    NSMutableDictionary *d = [[NSDictionary dictionaryWithContentsOfFile:src] mutableCopy];
    if (![d isKindOfClass:[NSDictionary class]]) return @"source unreadable";
    d[@"id"] = dst;
    [d removeObjectForKey:kOffRecovery]; // the source project's off/on transaction stays there
    NSString *nm = str(msg0(newSeq, "displayName")); if (nm.length) d[@"project"] = nm;
    d[@"copiedFrom"] = src;
    [fm createDirectoryAtPath:[dst stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
    BOOL ok = [d writeToFile:dst atomically:YES];
    if (ok) {
        @synchronized (gStore) { [gStore removeObjectForKey:dst]; }
        @synchronized (gStartRec) { [gStartRec removeObjectForKey:dst]; }
        gRBGen++;
        if ([rbdup_storeFile(activeSequence()) isEqual:dst]) rbm_rebuild();      // the duplicate is already open
    }
    return [NSString stringWithFormat:@"copied %lu bus(ses) %@ -> %@ ok=%d", (unsigned long)[d[@"busses"] count], src.lastPathComponent, dst.lastPathComponent, ok];
}
// 2026-11-30: the copy starts with the ORIGINAL's project id and gets its own later, always through
// -[FFAnchoredSequence resetMediaIdentifier:] (Duplicate, Duplicate As, Snapshot, copy to another library). That moment is the trigger.
static void (*gRBResetOrig)(id, SEL, id);
static NSMutableDictionary *gDupOrigin;        // new project id -> id it had before
static NSString *gDupSrcLib;                   // library of the last copied project (for copies into another library)
static NSString *rbdup_path(NSString *lib, NSString *sid) {
    if (!lib.length || !sid.length) return nil;
    NSString *safe = [[sid stringByReplacingOccurrencesOfString:@"/" withString:@"_"] stringByReplacingOccurrencesOfString:@":" withString:@"_"];
    return [[[lib stringByAppendingPathComponent:@"__RoleBus"] stringByAppendingPathComponent:safe] stringByAppendingPathExtension:@"plist"];
}
static NSString *gDupDstLib;                   // library the last copy went to (the reset runs on a temporary object in a throwaway library)
static BOOL rbdup_isTmp(NSString *path) { return [path.lastPathComponent hasPrefix:@"com.apple.flexo-tmp"]; }      // FCP copies through a temporary library
static NSArray *rbdup_openLibs(void) {
    NSMutableArray *libs = [NSMutableArray array];
    @try { for (id doc in ((id(*)(id,SEL))objc_msgSend)(objc_getClass("FFLibraryDocument"), SEL_("copyActiveLibraries"))) {
        id lib = [doc respondsToSelector:SEL_("library")] ? msg0(doc, "library") : doc; id u = msg0(lib, "URL"); if ([u isKindOfClass:[NSURL class]] && !rbdup_isTmp([(NSURL *)u path])) [libs addObject:[[(NSURL *)u path] stringByStandardizingPath]]; } } @catch (id e) {}
    return libs;
}
static NSString *rbdup_findSrc(NSString *firstLib, NSString *oldID) {
    NSMutableArray *libs = [NSMutableArray array];
    if (gDupSrcLib) [libs addObject:gDupSrcLib];
    if (firstLib) [libs addObject:firstLib];
    [libs addObjectsFromArray:rbdup_openLibs()];
    NSString *sid = oldID; int n = 0;
    while (sid && n++ < 4) {                    // an id that was reset twice: walk back
        for (NSString *l in libs) { NSString *f = rbdup_path(l, sid); if (f && [[NSFileManager defaultManager] fileExistsAtPath:f]) return f; }
        @synchronized (gDupOrigin) { sid = gDupOrigin[sid]; }
    }
    return nil;
}
static void rbdup_process(id seq, NSString *oldID, int tries) {
    static const double waits[] = { 0.3, 1.0, 2.0, 5.0, 10.0 };
    @try {
        NSString *lib = libPathOfSeq(seq), *sid = str(msg0(seq, "mediaIdentifier"));
        BOOL proj = [seq respondsToSelector:SEL_("isProject")] && bool0(seq, "isProject");
        if (lib && sid && proj && ![sid isEqual:oldID]) {
            NSString *real = lib;
            if (![rbdup_openLibs() containsObject:[lib stringByStandardizingPath]]) real = gDupDstLib ?: gDupSrcLib;      // throwaway library
            NSString *src = rbdup_findSrc(lib, oldID), *dst = rbdup_path(real, sid);
            rb_log(@"dup (new id): '%@' %@ -> %@ (library %@ -> %@): %@", str(msg0(seq, "displayName")), oldID, sid, lib.lastPathComponent, real.lastPathComponent, !src ? @"original has no saved busses" : !dst ? @"no library" : rbdup_copyFile(src, dst, seq));
            return;
        }
        if (tries < 5) { dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(waits[tries] * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ rbdup_process(seq, oldID, tries + 1); }); return; }
        if (proj) rb_log(@"dup (new id): '%@' gave up (lib=%@ id=%@ old=%@)", str(msg0(seq, "displayName")), lib, sid, oldID);
    } @catch (id e) { rb_log(@"dup: process exception %@", e); }
}
// poll: the open project is a copy made in this session whose file is not there yet (fallback for the eager copy above)
static void rbdup_poll(void) {
    static NSString *done;
    @try {
        id seq = activeSequence(); NSString *sid = str(msg0(seq, "mediaIdentifier"));
        if (!sid || !gDupOrigin.count || [sid isEqual:done]) return;
        NSString *old; @synchronized (gDupOrigin) { old = gDupOrigin[sid]; }
        if (!old) { done = [sid copy]; return; }
        NSString *dst = rbdup_storeFile(seq); if (!dst) return;
        if (rbdup_hasPopulatedBusses(dst) || rbdup_isNativeFile(dst)) { done = [sid copy]; return; }
        NSString *src = rbdup_findSrc(libPathOfSeq(seq), old); if (!src) return;
        NSString *res = rbdup_copyFile(src, dst, seq);
        if ([res containsString:@"ok=1"] || rbdup_hasPopulatedBusses(dst) || rbdup_isNativeFile(dst)) done = [sid copy];
        rb_log(@"dup (opened): '%@' %@ -> %@: %@", str(msg0(seq, "displayName")), old, sid, res);
    } @catch (id e) { rb_log(@"dup: poll exception %@", e); }
}
// 2026-12-16: a project copied or moved into ANOTHER library keeps its project id (Copy/Move Project to Library, drag between libraries;
// FCP goes through a temporary copy with a throwaway id, which the pairing above cannot match). Rule: a project whose library has no
// plugin file, while another open library has one under the same id, gets that file (busses, Native Mix mark, view state). Never overwrites.
static NSArray *rbdup_libObjs(void) {
    NSMutableArray *a = [NSMutableArray array];
    @try { for (id doc in ((id(*)(id,SEL))objc_msgSend)(objc_getClass("FFLibraryDocument"), SEL_("copyActiveLibraries"))) {
        id lib = [doc respondsToSelector:SEL_("library")] ? msg0(doc, "library") : doc; id u = msg0(lib, "URL");
        if ([u isKindOfClass:[NSURL class]] && !rbdup_isTmp([(NSURL *)u path])) [a addObject:lib]; } } @catch (id e) {}
    return a;
}
static BOOL rbdup_libHasProject(NSString *libPath, NSString *sid) {
    @try { for (id lib in rbdup_libObjs()) {
        if (![[[(NSURL *)msg0(lib, "URL") path] stringByStandardizingPath] isEqual:[libPath stringByStandardizingPath]]) continue;
        for (id ev in msg0(lib, "events")) for (id pr in msg0(ev, "projects")) if ([str(msg0(msg0(pr, "sequence"), "mediaIdentifier")) isEqual:sid]) return YES;
        return NO; } } @catch (id e) {}
    return YES;      // library not open or unreadable: assume it still has it (never retire on doubt)
}
static NSString *rbdup_fillFromOthers(id seq, NSString *why) {
    NSString *lib = [libPathOfSeq(seq) stringByStandardizingPath], *sid = str(msg0(seq, "mediaIdentifier"));
    if (!lib || !sid || rbdup_isTmp(lib)) return nil;
    NSString *dst = rbdup_path(lib, sid); NSFileManager *fm = [NSFileManager defaultManager]; if (!dst) return nil;
    BOOL moved = [why hasPrefix:@"moved"]; NSString *r = nil;
    for (NSString *other in rbdup_openLibs()) {
        if ([other isEqual:lib]) continue;
        NSString *src = rbdup_path(other, sid); if (![fm fileExistsAtPath:src]) continue;
        if (!rbdup_hasPopulatedBusses(dst) && !rbdup_isNativeFile(dst)) {
            r = rbdup_copyFile(src, dst, seq); rbNativeForget(dst);
            rb_log(@"dup (%@): '%@' %@ -> %@: %@", why, str(msg0(seq, "displayName")), other.lastPathComponent, lib.lastPathComponent, r);
        }
        // after a MOVE the source library no longer holds the project: retire its file there (renamed, never deleted), so a later
        // move back takes the current file instead of this old one
        if (moved && [fm fileExistsAtPath:dst] && !rbdup_libHasProject(other, sid)) {
            NSString *bak = [src stringByAppendingFormat:@".moved-%ld", (long)time(NULL)]; NSError *me = nil;
            BOOL ok = [fm moveItemAtPath:src toPath:bak error:&me];
            @synchronized (gStore) { [gStore removeObjectForKey:src]; } rbNativeForget(src);
            rb_log(@"dup: '%@' moved, its old file in %@ retired as %@ ok=%d %@", str(msg0(seq, "displayName")), other.lastPathComponent, bak.lastPathComponent, ok, me ?: @"");
            if (!r) r = @"retired";
        }
        if (r) return r;
    }
    return r;
}
static void rbdup_sweepLib(NSString *libPath, NSString *why) {
    int n = 0;
    @try { for (id lib in rbdup_libObjs()) {
        NSString *p = [[(NSURL *)msg0(lib, "URL") path] stringByStandardizingPath]; if (libPath && ![p isEqual:[libPath stringByStandardizingPath]]) continue;
        for (id ev in msg0(lib, "events")) for (id pr in msg0(ev, "projects")) { id seq = msg0(pr, "sequence"); if (seq && rbdup_fillFromOthers(seq, why)) n++; } } }
    @catch (id e) { rb_log(@"dup: sweep exception %@", e); }
    if (n) rb_log(@"dup: %@ sweep of %@ filled %d project(s)", why, libPath.lastPathComponent ?: @"all libraries", n);
}
// poll: the open project's library lacks its file but another open library has it (copies made before this fix, drag and drop)
static void rbdup_samePoll(void) {
    static NSMutableSet *done; if (!done) done = [NSMutableSet set];
    @try { id seq = activeSequence(); NSString *k = [NSString stringWithFormat:@"%@|%@", libPathOfSeq(seq), str(msg0(seq, "mediaIdentifier"))];
        if (!seq || [done containsObject:k]) return; [done addObject:k]; rbdup_fillFromOthers(seq, @"opened, same id"); } @catch (id e) {}
}
static void rbdup_reset(id self, SEL _cmd, id newID) {
    NSString *oldID = nil;
    @try { oldID = [str(msg0(self, "mediaIdentifier")) copy]; } @catch (id e) {}
    gRBResetOrig(self, _cmd, newID);
    @try {
        NSString *nid = [str(msg0(self, "mediaIdentifier")) copy];
        if (!oldID || !nid || [oldID isEqual:nid]) return;
        @synchronized (gDupOrigin) { gDupOrigin[nid] = oldID; }
        if (!rbdup_findSrc(libPathOfSeq(self), oldID)) return;      // nothing saved under the old id: not one of ours
        id seq = self; dispatch_async(dispatch_get_main_queue(), ^{ rbdup_process(seq, oldID, 0); });
    } @catch (id e) { rb_log(@"dup: reset exception %@", e); }
}
static id rbdup_prepareMove(id cls, SEL sel, id move, id to, id options, BOOL copy, BOOL isSnapshot, BOOL moveLibrary, id *err) {
    NSMutableArray *olds = [NSMutableArray array]; NSMutableDictionary *byPID = [NSMutableDictionary dictionary];
    if (copy) @try {
        rbdup_collect(move, olds, 0);
        { id t = to; for (int i = 0; i < 2 && t && ![t respondsToSelector:SEL_("library")]; i++) t = msg0(t, "libraryItem");
          id u = t ? msg0([t respondsToSelector:SEL_("library")] ? msg0(t, "library") : t, "URL") : nil; if (![u isKindOfClass:[NSURL class]] && [to isKindOfClass:[NSURL class]]) u = to;
          NSString *up = [u isKindOfClass:[NSURL class]] ? [(NSURL *)u path] : nil;
          if ([up hasSuffix:@".fcpbundle"] && !rbdup_isTmp(up)) gDupDstLib = [up copy];
          rb_log(@"dup: copy starts, %lu object(s) -> %@ (%@), source library %@", (unsigned long)olds.count, up.lastPathComponent, [to class], gDupSrcLib.lastPathComponent); }
        for (id o in olds) {
            id seq = rbdup_seqOf(o); if (!seq) continue;
            { NSString *l = libPathOfSeq(seq); if (l && !rbdup_isTmp(l)) gDupSrcLib = [l copy]; }
            id pid = [o respondsToSelector:SEL_("persistentID")] ? msg0(o, "persistentID") : nil;
            if (pid) byPID[pid] = seq;
            id spid = [seq respondsToSelector:SEL_("persistentID")] ? msg0(seq, "persistentID") : nil;
            if (spid) byPID[spid] = seq;
        }
    } @catch (id e) { rb_log(@"dup: collect exception %@", e); }
    id task = gRBDupOrig(cls, sel, move, to, options, copy, isSnapshot, moveLibrary, err);
    @try {      // 2026-12-16: same-id copies/moves into another library: fill missing plugin files once the copy has landed (the copy runs after FCP's dialog)
        id t = to; for (int i = 0; i < 2 && t && ![t respondsToSelector:SEL_("library")] && ![t respondsToSelector:SEL_("URL")]; i++) t = msg0(t, "libraryItem");
        id u = t ? msg0([t respondsToSelector:SEL_("library")] ? msg0(t, "library") : t, "URL") : nil;
        NSString *dl = [u isKindOfClass:[NSURL class]] ? [(NSURL *)u path] : nil;
        if ([dl hasSuffix:@".fcpbundle"] && !rbdup_isTmp(dl)) { NSString *dlc = [dl copy];
            static const double waits[] = { 2, 6, 15, 40, 120 };
            for (int i = 0; i < 5; i++) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(waits[i] * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ rbdup_sweepLib(dlc, copy ? @"copied to library" : @"moved to library"); }); }
    } @catch (id e) { rb_log(@"dup: sweep schedule exception %@", e); }
    if (!copy || !task || !byPID.count) return task;
    @try {
        // 2026-11-30: FCP's map is an NSMapTable, not an NSDictionary (the old class check made this hook do nothing)
        id raw = [task respondsToSelector:SEL_("oldMediaPersistentIDToNewClipMap")] ? msg0(task, "oldMediaPersistentIDToNewClipMap") : nil;
        NSMutableDictionary *map = [NSMutableDictionary dictionary]; NSMutableArray *vals = [NSMutableArray array];
        if ([raw isKindOfClass:[NSMapTable class]]) { for (id k in [raw keyEnumerator]) { id v = [(NSMapTable *)raw objectForKey:k]; if (!v) continue; [vals addObject:v]; if ([k conformsToProtocol:@protocol(NSCopying)]) map[k] = v; } }
        else if ([raw isKindOfClass:[NSDictionary class]]) { [map addEntriesFromDictionary:raw]; [vals addObjectsFromArray:[map allValues]]; }
        else { rb_log(@"dup: no clip map (%@)", [raw class]); return task; }
        NSMutableArray *pairs = [NSMutableArray array];
        [byPID enumerateKeysAndObjectsUsingBlock:^(id pid, id oldSeq, BOOL *stop) {
            id nc = map[pid]; if (!nc) return;
            id ns = rbdup_seqOf(nc); if (!ns || ns == oldSeq) return;
            for (NSArray *p in pairs) if (p[1] == ns) return;
            [pairs addObject:@[oldSeq, ns]];
        }];
        if (!pairs.count) {      // keys did not match: pair by being the only project on both sides, else by the original's name
            NSArray *oldSeqs = [[NSSet setWithArray:[byPID allValues]] allObjects]; NSMutableArray *news = [NSMutableArray array];
            for (id v in vals) { id ns = rbdup_seqOf(v); if (ns && ![oldSeqs containsObject:ns] && ![news containsObject:ns] && [ns respondsToSelector:SEL_("isProject")] && bool0(ns, "isProject")) [news addObject:ns]; }
            rb_log(@"dup: keys did not match (%lu old, %lu new project(s)); old keys %@, map keys %@", (unsigned long)oldSeqs.count, (unsigned long)news.count, [byPID allKeys], [map allKeys]);
            if (oldSeqs.count == 1 && news.count == 1) [pairs addObject:@[oldSeqs[0], news[0]]];
            else {
                NSMutableDictionary *oldCounts = [NSMutableDictionary dictionary], *newCounts = [NSMutableDictionary dictionary];
                for (id os in oldSeqs) { NSString *nm = str(msg0(os, "displayName")); if (nm.length) oldCounts[nm] = @([oldCounts[nm] intValue] + 1); }
                for (id ns in news) { NSString *nm = str(msg0(ns, "displayName")); if (nm.length) newCounts[nm] = @([newCounts[nm] intValue] + 1); }
                NSMutableSet *usedNews = [NSMutableSet set];
                for (id os in oldSeqs) {
                    NSString *nm = str(msg0(os, "displayName"));
                    if (!nm.length || [oldCounts[nm] intValue] != 1 || [newCounts[nm] intValue] != 1) continue;
                    for (id ns in news) if (![usedNews containsObject:ns] && [str(msg0(ns, "displayName")) isEqual:nm]) { [usedNews addObject:ns]; [pairs addObject:@[os, ns]]; break; }
                }
            }
        }
        if (!pairs.count) { rb_log(@"dup: %lu project(s) copied, no new sequence found in the map (%lu entries)", (unsigned long)byPID.count, (unsigned long)map.count); return task; }
        // the new sequence may get its library/id set a moment later: copy on the main queue, retry once
        void (^doCopy)(int) = ^(int attempt) {
            for (NSArray *p in pairs) {
                NSString *r = rbdup_copyStore(p[0], p[1]);
                rb_log(@"dup (%@%@): '%@' -> '%@': %@", isSnapshot ? @"snapshot" : @"duplicate", attempt ? @", retry" : @"", str(msg0(p[0], "displayName")), str(msg0(p[1], "displayName")), r);
            }
        };
        dispatch_async(dispatch_get_main_queue(), ^{ doCopy(0); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ doCopy(1); });
    } @catch (id e) { rb_log(@"dup: exception %@", e); }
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
    gDupOrigin = [NSMutableDictionary dictionary];
    Method rm = class_getInstanceMethod(objc_getClass("FFAnchoredSequence"), SEL_("resetMediaIdentifier:"));
    if (rm) { gRBResetOrig = (void(*)(id,SEL,id))method_getImplementation(rm); method_setImplementation(rm, (IMP)rbdup_reset); }
    rb_log(@"dup: new-id hook installed=%d", rm != NULL);
    Class c = objc_getClass("FFLibraryTask");
    Method m = c ? class_getClassMethod(c, SEL_("prepareMove:to:options:copy:isSnapshot:moveLibrary:error:")) : NULL;
    if (!m) { rb_log(@"dup: prepareMove hook NOT installed"); return; }
    gRBDupOrig = (id(*)(id,SEL,id,id,id,BOOL,BOOL,BOOL,id*))method_getImplementation(m);
    method_setImplementation(m, (IMP)rbdup_prepareMove);
    rb_log(@"dup: prepareMove hook installed (duplicated projects keep their busses)");
}
