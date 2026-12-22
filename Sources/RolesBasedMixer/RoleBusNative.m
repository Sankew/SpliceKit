static int rbfm_put(NSDictionary *m);
static BOOL rbn2_copyActive(id seq, id root);
// RoleBusNative.m — Splices > Role Bus > "Convert to Native Mix…" (2026-12-05)
// Makes a NEW project that plays the role mix with no plugin: the edit inside compound clips, the busses on the compounds' audio components.
//   project -> ref-clip "Mix" (roles view: role busses on its role components, Master bus on the clip itself)
//              -> [only with subrole busses] ref-clip "Subrole Mix" (subrole view: subrole busses on its components)
//                 -> the original sequence, unchanged except that the plugin's mix clips are taken out.
// Route: FCP's own FCPXML exporter (newest version) -> move each mix clip's adjust-volume / adjust-panner / filter-audio onto
// an audio-role-source (keyframe times shifted into the compound's time) -> import -> export the new project again and compare
// its inner sequence with the original, element by element (resource ids mapped to uids), so a changed cut is reported.
// Bridge: rb_n_convert (no alert), rb_n_last, rb_n_exportTest:version: (path), rb_n_transformFile: (path, writes <path>.native.fcpxml)

typedef struct { long long n, d; } RBNTime;
static long long rbn_gcd(long long a, long long b) { if (a < 0) a = -a; if (b < 0) b = -b; while (b) { long long t = a % b; a = b; b = t; } return a ? a : 1; }
static RBNTime rbn_norm(RBNTime t) { if (t.d < 0) { t.n = -t.n; t.d = -t.d; } long long g = rbn_gcd(t.n, t.d); t.n /= g; t.d /= g; return t; }
static RBNTime rbn_parse(NSString *s) {
    RBNTime z = {0, 1}; if (!s.length) return z;
    if ([s hasSuffix:@"s"]) s = [s substringToIndex:s.length - 1];
    NSRange r = [s rangeOfString:@"/"];
    if (r.location != NSNotFound) { z.n = [[s substringToIndex:r.location] longLongValue]; z.d = [[s substringFromIndex:r.location + 1] longLongValue]; if (!z.d) z.d = 1; return rbn_norm(z); }
    NSRange dot = [s rangeOfString:@"."];
    if (dot.location == NSNotFound) { z.n = [s longLongValue]; return z; }
    NSString *frac = [s substringFromIndex:dot.location + 1]; long long den = 1; for (NSUInteger i = 0; i < frac.length && i < 12; i++) den *= 10;
    z.n = [[[s substringToIndex:dot.location] stringByAppendingString:[frac substringToIndex:MIN(frac.length, (NSUInteger)12)]] longLongValue]; z.d = den; return rbn_norm(z);
}
static RBNTime rbn_tadd(RBNTime a, RBNTime b) { long long g = rbn_gcd(a.d, b.d); RBNTime r = { a.n * (b.d / g) + b.n * (a.d / g), a.d / g * b.d }; return rbn_norm(r); }
static RBNTime rbn_tneg(RBNTime a) { a.n = -a.n; return a; }
static NSString *rbn_fmt(RBNTime t) { t = rbn_norm(t); return t.d == 1 ? [NSString stringWithFormat:@"%llds", t.n] : [NSString stringWithFormat:@"%lld/%llds", t.n, t.d]; }
static NSString *rbn_attr(NSXMLElement *e, NSString *a) { return [[e attributeForName:a] stringValue]; }
static RBNTime rbn_attrT(NSXMLElement *e, NSString *a) { return rbn_parse(rbn_attr(e, a)); }
static void rbn_set(NSXMLElement *e, NSString *a, NSString *v) { [e removeAttributeForName:a]; if (v) [e addAttribute:[NSXMLNode attributeWithName:a stringValue:v]]; }
static NSXMLElement *rbn_child(NSXMLElement *e, NSString *name) { return [[e elementsForName:name] firstObject]; }
// macOS 27 NSXML can return nodes outside the context element for the
// descendant axis (".//" and "descendant::"). Walk the children instead.
static void rbn_walk(NSXMLElement *e, NSMutableArray *out) {
    for (NSXMLNode *c in e.children)
        if (c.kind == NSXMLElementKind) { [out addObject:c]; rbn_walk((NSXMLElement *)c, out); }
}
static NSArray<NSXMLElement *> *rbn_descendants(NSXMLElement *e, NSString *name, NSString *attr) {
    NSMutableArray *all = [NSMutableArray array], *out = [NSMutableArray array];
    rbn_walk(e, all);
    for (NSXMLElement *c in all)
        if ((!name || [c.name isEqual:name]) && (!attr || [c attributeForName:attr])) [out addObject:c];
    return out;
}
// The element's own and its descendants' resource references, in document order.
static NSArray<NSXMLNode *> *rbn_resourceRefs(NSXMLElement *e) {
    NSMutableArray *nodes = [NSMutableArray arrayWithObject:e], *out = [NSMutableArray array];
    rbn_walk(e, nodes);
    for (NSXMLElement *c in nodes)
        for (NSXMLNode *a in c.attributes)
            if ([@[@"ref", @"format", @"dataLocator"] containsObject:a.name]) [out addObject:a];
    return out;
}
static NSXMLElement *rbn_el(NSString *name, NSDictionary *attrs) {
    NSXMLElement *e = [NSXMLElement elementWithName:name];
    for (NSString *k in attrs) rbn_set(e, k, attrs[k]);
    return e;
}

static NSString *gRBNLast = @"(not run)";
static BOOL gRBNBusy;

// ---- export through FCP's own FCPXML exporter (same path as File > Export XML) ----
static long long rbn_latestVersionEnum(NSString **verStr) {
    // newest FCPXMLv1_N.dtd shipped in Interchange.framework; FFXMLExportOptions numbers versions as 16 + N (29 = 1.13, checked live)
    NSString *res = [[NSBundle bundleWithIdentifier:@"com.apple.Interchange"] resourcePath];
    if (!res) { for (NSBundle *b in [NSBundle allFrameworks]) if ([b.bundlePath.lastPathComponent isEqualToString:@"Interchange.framework"]) { res = b.resourcePath; break; } }
    int best = 0;
    for (NSString *f in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:res ?: @"" error:nil]) {
        if (![f hasPrefix:@"FCPXMLv1_"] || ![f hasSuffix:@".dtd"]) continue;
        int n = [[f substringWithRange:NSMakeRange(9, f.length - 13)] intValue]; if (n > best) best = n;
    }
    if (verStr) *verStr = best ? [NSString stringWithFormat:@"1.%d", best] : nil;
    return best ? 16 + best : 0;
}
static BOOL rbn_export(id seq, NSString *path, long long version, NSString **err) {
    @try {
        id clip = nil;
        @try { clip = ((id(*)(id, SEL, id))objc_msgSend)((id)objc_getClass("FFLibrary"), SEL_("eventClipForSequence:"), seq); } @catch (id e) {}
        if (!clip) clip = seq;
        id task = ((id(*)(id, SEL, id))objc_msgSend)((id)objc_getClass("FFXMLTranslationTask"), SEL_("translationTaskForClips:"), @[clip]);
        if (!task) { if (err) *err = @"no export task"; return NO; }
        id opt = ((id(*)(id, SEL))objc_msgSend)([objc_getClass("FFXMLExportOptions") alloc], SEL_("initWithUserDefaults"));
        if (version > 0 && opt) ((void(*)(id, SEL, long long))objc_msgSend)(opt, SEL_("setVersion:"), version);
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        BOOL ok = ((BOOL(*)(id, SEL, id, id))objc_msgSend)(task, SEL_("exportToFile:withOptions:"), [NSURL fileURLWithPath:path], opt);
        id te = msg0(task, "error");
        if (!ok || te) { if (err) *err = [NSString stringWithFormat:@"export failed: %@", te ?: @"returned NO"]; return NO; }
        return [[NSFileManager defaultManager] fileExistsAtPath:path];
    } @catch (NSException *e) { if (err) *err = [NSString stringWithFormat:@"export exception: %@", e.reason]; return NO; }
}
// export at the newest version; falls back to FCP's saved choice if that version is refused
static NSXMLDocument *rbn_exportDoc(id seq, NSString *path, NSString **err, NSString **gotVersion) {
    NSString *want = nil; long long v = rbn_latestVersionEnum(&want);
    BOOL ok = rbn_export(seq, path, v, err);
    if (!ok && v) ok = rbn_export(seq, path, 0, err);
    if (!ok) return nil;
    NSError *pe = nil;
    BOOL isDir = NO; [[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&isDir];
    NSString *xmlPath = isDir ? [path stringByAppendingPathComponent:@"Info.fcpxml"] : path;      // .fcpxmld bundle: XML + Contents/ (object-tracking data etc.)
    NSXMLDocument *doc = [[NSXMLDocument alloc] initWithData:[NSData dataWithContentsOfFile:xmlPath] options:NSXMLNodePreserveAll error:&pe];
    if (!doc) { if (err) *err = [NSString stringWithFormat:@"could not read the export: %@", pe.localizedDescription]; return nil; }
    NSString *got = rbn_attr(doc.rootElement, @"version");
    if (gotVersion) *gotVersion = got;
    if (want && ![got isEqualToString:want]) rb_log(@"native: asked for FCPXML %@ (enum %lld), got %@", want, v, got);
    return doc;
}

// ---- canonical text of an element, for comparing two exports (ids replaced by what they point at, modDate ignored) ----
static NSString *rbn_canonOf(NSXMLElement *e, NSDictionary *sig, int *count);
// Resolve dependencies bottom up. A stable UID can point at different
// media or a changed nested sequence. Export-local IDs may legitimately move.
static BOOL rbn_resolveResource(NSString *uid, NSDictionary *resources, NSMutableDictionary *sig, NSMutableSet *path) {
    if (sig[uid]) return YES;
    NSXMLElement *resource = resources[uid];
    if (!resource || path.count >= 64 || [path containsObject:uid]) return NO;
    [path addObject:uid];
    NSArray *refs = rbn_resourceRefs(resource);
    for (NSXMLNode *ref in refs) if (!ref.stringValue.length ||
        !rbn_resolveResource(ref.stringValue, resources, sig, path)) return NO;
    NSXMLElement *copy = [resource copy];
    [copy removeAttributeForName:@"id"];
    NSData *data = [rbn_canonOf(copy, sig, NULL) dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    if (!data.length || data.length > UINT32_MAX || !CC_SHA256(data.bytes, (CC_LONG)data.length, digest)) return NO;
    sig[uid] = [[NSData dataWithBytes:digest length:sizeof digest] base64EncodedStringWithOptions:0];
    [path removeObject:uid];
    return YES;
}
static NSDictionary *rbn_idsig(NSXMLElement *resources) {
    NSMutableDictionary *index = [NSMutableDictionary dictionary], *sig = [NSMutableDictionary dictionary];
    for (NSXMLElement *resource in resources.children) {
        if (![resource isKindOfClass:NSXMLElement.class]) continue;
        NSString *uid = rbn_attr(resource, @"id");
        if (!uid.length || index[uid]) return nil;
        index[uid] = resource;
    }
    for (NSString *uid in index) if (!rbn_resolveResource(uid, index, sig, [NSMutableSet set])) return nil;
    return sig;
}
// FCP writes an effect's saved state as an archived dictionary whose key order
// changes from one export to the next. Compare its contents, not its bytes.
static NSString *rbn_plainText(id v, int depth) {
    if (depth > 16) return nil;
    if ([v isKindOfClass:NSDictionary.class]) {
        NSMutableArray *rows = [NSMutableArray array];
        for (id k in v) {
            NSString *key = rbn_plainText(k, depth + 1), *value = rbn_plainText(v[k], depth + 1);
            if (!key || !value) return nil;
            [rows addObject:[NSString stringWithFormat:@"%@:%@", key, value]];
        }
        [rows sortUsingSelector:@selector(compare:)];
        return [NSString stringWithFormat:@"{%@}", [rows componentsJoinedByString:@","]];
    }
    if ([v isKindOfClass:NSArray.class]) {
        NSMutableArray *rows = [NSMutableArray array];
        for (id x in v) { NSString *value = rbn_plainText(x, depth + 1); if (!value) return nil; [rows addObject:value]; }
        return [NSString stringWithFormat:@"[%@]", [rows componentsJoinedByString:@","]];
    }
    if ([v isKindOfClass:NSData.class]) return [@"d" stringByAppendingString:[v base64EncodedStringWithOptions:0]];
    // Preserve switches independently of numeric parameters. Integer storage
    // widths can change between exports without changing the value.
    if (v == (__bridge id)kCFBooleanTrue) return @"b1";
    if (v == (__bridge id)kCFBooleanFalse) return @"b0";
    if ([v isKindOfClass:NSNumber.class]) return [@"n" stringByAppendingString:[v stringValue]];
    if ([v isKindOfClass:NSString.class]) return [NSString stringWithFormat:@"s%lu.%@", (unsigned long)[v length], v];
    return nil;
}
static NSString *rbn_effectText(NSXMLElement *e) {
    if (![e.name isEqualToString:@"data"] || ![rbn_attr(e, @"key") isEqualToString:@"effectState"]) return nil;
    NSData *raw = [[NSData alloc] initWithBase64EncodedString:e.stringValue options:NSDataBase64DecodingIgnoreUnknownCharacters];
    if (!raw.length) return nil;
    @try {
        NSKeyedUnarchiver *u = [[NSKeyedUnarchiver alloc] initForReadingFromData:raw error:nil];
        id state = [u decodeObjectOfClasses:[NSSet setWithObjects:NSDictionary.class, NSArray.class, NSString.class,
            NSNumber.class, NSData.class, nil] forKey:@"effectState"];
        [u finishDecoding];
        return state ? rbn_plainText(state, 0) : nil;   // unreadable: the raw text is compared
    } @catch (id x) { return nil; }
}
static void rbn_canon(NSXMLNode *n, NSDictionary *sig, NSMutableString *out, int *count) {
    if (n.kind == NSXMLTextKind) { NSString *t = [n.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]; if (t.length) [out appendFormat:@"\"%@\"", t]; return; }
    if (![n isKindOfClass:[NSXMLElement class]]) return;
    NSXMLElement *e = (NSXMLElement *)n;
    if ([e.name isEqualToString:@"bookmark"]) return;
    (*count)++;
    [out appendString:e.name]; [out appendString:@"("];
    NSMutableArray *at = [NSMutableArray array];
    for (NSXMLNode *a in e.attributes) {
        if ([a.name isEqualToString:@"modDate"]) continue;
        NSString *v = a.stringValue;
        if (([a.name isEqualToString:@"ref"] || [a.name isEqualToString:@"format"] ||
             [a.name isEqualToString:@"dataLocator"]) && sig[v]) v = sig[v];
        [at addObject:[NSString stringWithFormat:@"%@=%@", a.name, v]];
    }
    [at sortUsingSelector:@selector(compare:)];
    [out appendString:[at componentsJoinedByString:@","]]; [out appendString:@"){"];
    NSString *state = rbn_effectText(e);
    if (state) [out appendString:state];
    else for (NSXMLNode *c in e.children) rbn_canon(c, sig, out, count);
    [out appendString:@"}"];
}
static NSString *rbn_canonOf(NSXMLElement *e, NSDictionary *sig, int *count) { NSMutableString *s = [NSMutableString string]; int c = 0; rbn_canon(e, sig, s, &c); if (count) *count = c; return s; }
static NSString *rbn_diffAt(NSString *a, NSString *b) {
    NSUInteger n = MIN(a.length, b.length), i = 0; while (i < n && [a characterAtIndex:i] == [b characterAtIndex:i]) i++;
    NSUInteger s = i > 80 ? i - 80 : 0;
    return [NSString stringWithFormat:@"original …%@…\nnew      …%@…", [a substringWithRange:NSMakeRange(s, MIN((NSUInteger)200, a.length - s))], [b substringWithRange:NSMakeRange(s, MIN((NSUInteger)200, b.length - s))]];
}


// ---- per-clip check: every placed item (clip, gap, title, transition…) by place in the timeline, and its own settings ----
static NSArray *rbn_notItems(void) { return @[@"param", @"keyframe", @"marker", @"chapter-marker", @"keyword", @"note", @"rating", @"analysis-marker", @"conform-rate", @"timeMap", @"timept"]; }
static BOOL rbn_isItem(NSXMLElement *c) { return rbn_attr(c, @"offset") != nil && ![rbn_notItems() containsObject:c.name]; }
static BOOL rbn_isTimeValue(NSString *v) {
    if (v.length < 2 || ![v hasSuffix:@"s"]) return NO;
    static NSRegularExpression *re; static dispatch_once_t o; dispatch_once(&o, ^{ re = [NSRegularExpression regularExpressionWithPattern:@"^-?[0-9]+(/[0-9]+|\\.[0-9]+)?s$" options:0 error:nil]; });
    return [re numberOfMatchesInString:v options:0 range:NSMakeRange(0, v.length)] == 1;
}
// Sort attributes only. Effect chains and other ordered child elements are significant.
static void rbn_canonSorted(NSXMLElement *e, NSDictionary *sig, NSMutableString *out, BOOL skipItems) {
    [out appendString:e.name]; [out appendString:@"("];
    NSMutableArray *at = [NSMutableArray array];
    for (NSXMLNode *a in e.attributes) {
        if ([a.name isEqualToString:@"modDate"]) continue;
        NSString *v = a.stringValue;
        if (([a.name isEqualToString:@"ref"] || [a.name isEqualToString:@"format"] || [a.name isEqualToString:@"dataLocator"]) && sig[v]) v = sig[v];
        // XML spelling that Final Cut changes on a round trip without changing the edit:
        if ([a.name isEqualToString:@"lane"] && rbn_isItem(e)) continue;      // the lane is part of the placement key (checked there)
        if ([e.name isEqualToString:@"param"] && [a.name isEqualToString:@"key"] && rbn_attr(e, @"name").length) continue;      // internal parameter number (renumbered on import; the name identifies it)
        if ([a.name hasSuffix:@"ole"]) { NSRange d = [v rangeOfString:@"."]; if (d.location != NSNotFound && [[v substringFromIndex:d.location + 1] caseInsensitiveCompare:[[v substringToIndex:d.location] stringByAppendingString:@"-1"]] == NSOrderedSame) v = [v substringToIndex:d.location]; }      // "x.x-1" = role x (its default subrole)
        if (rbn_isTimeValue(v)) { RBNTime t = rbn_parse(v); v = [NSString stringWithFormat:@"%.6fs", (double)t.n / (double)t.d]; }      // rational spelling / rounding below a microsecond
        [at addObject:[NSString stringWithFormat:@"%@=%@", a.name, v]];
    }
    [at sortUsingSelector:@selector(compare:)];
    [out appendString:[at componentsJoinedByString:@","]]; [out appendString:@"){"];
    NSMutableArray *kids = [NSMutableArray array];
    NSString *state = rbn_effectText(e);
    if (state) [kids addObject:state];
    else for (NSXMLNode *c in e.children) {
        if (c.kind == NSXMLTextKind) { NSString *t = [c.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]; if (t.length) [kids addObject:[NSString stringWithFormat:@"\"%@\"", t]]; continue; }
        if (![c isKindOfClass:[NSXMLElement class]] || [c.name isEqualToString:@"bookmark"]) continue;
        if (skipItems && ([c.name isEqualToString:@"spine"] || rbn_isItem((NSXMLElement *)c))) continue;
        NSMutableString *k = [NSMutableString string]; rbn_canonSorted((NSXMLElement *)c, sig, k, NO); [kids addObject:k];
    }

    [out appendString:[kids componentsJoinedByString:@""]]; [out appendString:@"}"];
}
typedef RBNTime (^RBNMap)(RBNTime);
static NSSet *gRBNAudioOnlyRefs;      // in-app route: audio-only sources (their lane number is not part of the check, only above/below)
static void rbn_walkItems(NSXMLElement *e, RBNMap f, NSDictionary *sig, NSMutableDictionary *items) {
    for (NSXMLNode *n in e.children) {
        if (![n isKindOfClass:[NSXMLElement class]]) continue;
        NSXMLElement *c = (NSXMLElement *)n;
        if ([c.name isEqualToString:@"spine"]) {
            NSString *o = rbn_attr(c, @"offset");
            if (!o) { rbn_walkItems(c, f, sig, items); continue; }
            RBNTime g = f(rbn_parse(o));
            rbn_walkItems(c, ^RBNTime(RBNTime x) { return rbn_tadd(g, x); }, sig, items);
            continue;
        }
        if (!rbn_isItem(c)) continue;
        RBNTime gs = f(rbn_attrT(c, @"offset")), st = rbn_attrT(c, @"start");
        NSString *ref = rbn_attr(c, @"ref"); if (ref && sig[ref]) ref = sig[ref];
        NSString *lane = rbn_attr(c, @"lane") ?: @"0";
        if (ref && [gRBNAudioOnlyRefs containsObject:ref] && lane.intValue != 0) lane = lane.intValue < 0 ? @"below" : @"above";
        NSString *key = [NSString stringWithFormat:@"%@ \"%@\" at %@ lane %@ length %@ source %@ ref %@ roles %@/%@ enabled %@ src %@", c.name, rbn_attr(c, @"name") ?: @"",
            rbn_fmt(gs), lane, rbn_attr(c, @"duration") ?: @"-", rbn_attr(c, @"start") ?: @"-", ref ?: @"-", rbn_attr(c, @"audioRole") ?: @"", rbn_attr(c, @"videoRole") ?: @"", rbn_attr(c, @"enabled") ?: @"1", rbn_attr(c, @"srcEnable") ?: @"all"];
        NSMutableString *content = [NSMutableString string]; rbn_canonSorted(c, sig, content, YES);
        NSMutableArray *list = items[key]; if (!list) { list = [NSMutableArray array]; items[key] = list; }
        [list addObject:content];
        rbn_walkItems(c, ^RBNTime(RBNTime x) { return rbn_tadd(gs, rbn_tadd(x, rbn_tneg(st))); }, sig, items);
    }
}
static NSMutableDictionary *rbn_itemsOf(NSXMLElement *seq, NSDictionary *sig) {
    NSMutableDictionary *items = [NSMutableDictionary dictionary];
    rbn_walkItems(seq, ^RBNTime(RBNTime x) { return x; }, sig, items);
    return items;
}
static NSXMLElement *gRBNOrigSeq; static NSDictionary *gRBNOrigSig;
// A match requires both the cut list and the settings on each clip.
static NSString *rbn_compare(NSXMLElement *seqA, NSDictionary *sigA, NSXMLElement *seqB, NSDictionary *sigB, BOOL *matches) {
    *matches = NO;
    if (!sigA || !sigB) return @"Could not verify every referenced resource in both exports.";
    for (NSXMLElement *sequence in @[seqA, seqB]) {
        NSDictionary *sig = sequence == seqA ? sigA : sigB;
        for (NSXMLNode *ref in rbn_resourceRefs(sequence))
            if (!sig[ref.stringValue]) return @"The edit references an unavailable resource.";
    }
    NSMutableDictionary *a = rbn_itemsOf(seqA, sigA), *b = rbn_itemsOf(seqB, sigB);
    NSUInteger na = 0, nb = 0; for (NSArray *l in a.allValues) na += l.count; for (NSArray *l in b.allValues) nb += l.count;
    NSMutableArray *missing = [NSMutableArray array], *extra = [NSMutableArray array], *changed = [NSMutableArray array];
    NSMutableSet *keys = [NSMutableSet setWithArray:a.allKeys]; [keys addObjectsFromArray:b.allKeys];
    for (NSString *k in keys) {
        NSArray *la = a[k] ?: @[], *lb = b[k] ?: @[];
        for (NSUInteger i = lb.count; i < la.count; i++) [missing addObject:k];
        for (NSUInteger i = la.count; i < lb.count; i++) [extra addObject:k];
        NSArray *sa = [la sortedArrayUsingSelector:@selector(compare:)], *sb = [lb sortedArrayUsingSelector:@selector(compare:)];
        for (NSUInteger i = 0; i < MIN(sa.count, sb.count); i++) if (![sa[i] isEqualToString:sb[i]]) { [changed addObject:k]; rb_log(@"native: settings differ: %@\n%@", k, rbn_diffAt(sa[i], sb[i])); }
    }
    for (NSString *k in missing) rb_log(@"native: MISSING in the copy: %@", k);
    for (NSString *k in extra) rb_log(@"native: EXTRA in the copy: %@", k);
    BOOL cutsOK = !missing.count && !extra.count;
    *matches = na > 0 && cutsOK && !changed.count;
    NSMutableString *r = [NSMutableString string];
    if (!na) [r appendString:@"No original edits were available for comparison."];
    else if (cutsOK) [r appendFormat:@"Cuts: identical. All %lu clips are in the same place, with the same length, lane, source and role.", (unsigned long)na];
    else [r appendFormat:@"Cuts: DIFFERENT. %lu clip(s) of the original are not in the same place in the copy, %lu are new. Do not send it; see ~/Library/Logs/RolesBasedMixer/rb.log.", (unsigned long)missing.count, (unsigned long)extra.count];
    if (!changed.count) [r appendString:@"\nClip settings (effects, masks, titles): identical."];
    else {
        NSMutableArray *names = [NSMutableArray array];
        for (NSString *k in changed) { NSRange q = [k rangeOfString:@"\""]; NSRange q2 = q.location == NSNotFound ? q : [k rangeOfString:@"\"" options:0 range:NSMakeRange(q.location + 1, k.length - q.location - 1)];
            NSString *nm = (q.location != NSNotFound && q2.location != NSNotFound) ? [k substringWithRange:NSMakeRange(q.location + 1, q2.location - q.location - 1)] : k;
            if (![names containsObject:nm]) [names addObject:nm]; }
        [r appendFormat:@"\nClip settings: %lu clip(s) differ (%@%@). Check them before sending; details in ~/Library/Logs/RolesBasedMixer/rb.log.", (unsigned long)changed.count, [[names subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)6, names.count))] componentsJoinedByString:@", "], names.count > 6 ? @", …" : @""];
    }
    rb_log(@"native: compared %lu vs %lu clips: missing %lu, extra %lu, settings differ %lu", (unsigned long)na, (unsigned long)nb, (unsigned long)missing.count, (unsigned long)extra.count, (unsigned long)changed.count);
    return r;
}

// ---- the transform ----
static NSArray *rbn_payloadOrder(void) { return @[@"adjust-loudness", @"adjust-noiseReduction", @"adjust-humReduction", @"adjust-EQ", @"adjust-matchEQ", @"adjust-voiceIsolation", @"adjust-volume", @"adjust-panner", @"filter-audio", @"mute"]; }
static void rbn_shiftKeys(NSXMLElement *e, RBNTime delta) {
    if (!delta.n) return;
    for (NSXMLElement *k in rbn_descendants(e, @"keyframe", nil)) { NSString *t = rbn_attr(k, @"time"); if (t) rbn_set(k, @"time", rbn_fmt(rbn_tadd(rbn_parse(t), delta))); }
}
static BOOL rbn_isSilentAsset(NSXMLElement *r) {
    if (![r.name isEqualToString:@"asset"]) return NO;
    NSArray *reps = [r elementsForName:@"media-rep"];
    if (reps.count != 1 || [rbn_attr(r, @"hasVideo") boolValue]) return NO;
    return rb_silentURL([NSURL URLWithString:rbn_attr(reps.firstObject, @"src") ?: @""]);
}
static BOOL rbn_mixElement(NSXMLElement *e) {
    if (![e.name isEqual:@"asset-clip"] || !rbIsNameMatch(rbn_attr(e, @"name")) ||
        ![rbn_attr(e, @"lane") integerValue]) return NO;
    for (NSXMLNode *child in e.children) if ([child isKindOfClass:[NSXMLElement class]] &&
        ![rbn_payloadOrder() containsObject:child.name] && ![child.name isEqual:@"audio-channel-source"]) return NO;
    return YES;
}
// returns nil on success (out params filled), else a reason
static NSString *rbn_transform(NSXMLDocument *doc, NSString *newName, NSXMLDocument **outDoc, NSString **canonOrig, int *origCount, NSMutableArray *notes, NSString **innerName) {
    NSXMLElement *root = doc.rootElement, *resources = rbn_child(root, @"resources"), *library = rbn_child(root, @"library");
    NSXMLElement *event = rbn_child(library, @"event"), *project = rbn_child(event, @"project"), *seq = rbn_child(project, @"sequence");
    if (!resources || !seq || !rbn_child(seq, @"spine")) return @"the export has no project sequence";
    NSMutableSet *silent = [NSMutableSet set]; NSMutableSet *usedIDs = [NSMutableSet set];
    for (NSXMLElement *r in resources.children) { if (![r isKindOfClass:[NSXMLElement class]]) continue; NSString *rid = rbn_attr(r, @"id"); if (rid) [usedIDs addObject:rid]; if (rbn_isSilentAsset(r) && rid) [silent addObject:rid]; }

    // 1. collect the mix clips
    NSMutableArray *mixes = [NSMutableArray array];
    for (NSXMLElement *e in rbn_descendants(seq, nil, @"ref")) if ([silent containsObject:rbn_attr(e, @"ref")] && rbn_mixElement(e)) [mixes addObject:e];
    NSXMLElement *masterKids = nil; BOOL masterOff = NO;
    NSMutableArray *roleSrc = [NSMutableArray array], *subSrc = [NSMutableArray array];
    NSMutableSet *seenRoles = [NSMutableSet set];
    for (NSXMLElement *m in mixes) {
        if (![m.name isEqualToString:@"asset-clip"]) return [NSString stringWithFormat:@"a mix clip came out as <%@>, not handled", m.name];
        NSXMLElement *parent = (NSXMLElement *)m.parent, *spine = (NSXMLElement *)parent.parent;
        if (![spine.name isEqualToString:@"spine"] || ![spine.parent.name isEqualToString:@"sequence"]) return [NSString stringWithFormat:@"mix clip \"%@\" is not connected to a primary-storyline clip", rbn_attr(m, @"name")];
        // mix local time -> project time (the compound's local time: its offset and start are both the sequence's tcStart)
        RBNTime delta = rbn_tadd(rbn_tadd(rbn_attrT(parent, @"offset"), rbn_tneg(rbn_attrT(parent, @"start"))), rbn_tadd(rbn_attrT(m, @"offset"), rbn_tneg(rbn_attrT(m, @"start"))));
        NSString *role = rbn_attr(rbn_child(m, @"audio-channel-source"), @"role") ?: rbn_attr(m, @"audioRole") ?: @"";
        NSRange dot = [role rangeOfString:@"."];
        NSString *mainR = dot.location == NSNotFound ? role : [role substringToIndex:dot.location];
        NSString *subR = dot.location == NSNotFound ? nil : [role substringFromIndex:dot.location + 1];
        BOOL isMaster = [mainR caseInsensitiveCompare:@"Master Mix"] == NSOrderedSame || [rbn_attr(m, @"name") isEqualToString:@"Master Mix"];
        BOOL isRole = !isMaster && (!subR || [subR caseInsensitiveCompare:[mainR stringByAppendingString:@" Mix"]] == NSOrderedSame);
        BOOL on = ![rbn_attr(m, @"enabled") isEqualToString:@"0"];
        NSMutableArray *kids = [NSMutableArray array];
        for (NSString *nm in rbn_payloadOrder()) for (NSXMLElement *c in [m elementsForName:nm]) { NSXMLElement *cc = [c copy]; rbn_shiftKeys(cc, delta); [kids addObject:cc]; }
        for (NSXMLNode *c in m.children) if ([c isKindOfClass:[NSXMLElement class]] && ![rbn_payloadOrder() containsObject:c.name] && ![@[@"audio-channel-source", @"marker", @"chapter-marker", @"keyword", @"note", @"metadata"] containsObject:c.name]) [notes addObject:[NSString stringWithFormat:@"%@: <%@> left out", rbn_attr(m, @"name"), c.name]];
        if (isMaster) { masterKids = [NSXMLElement elementWithName:@"k"]; for (NSXMLElement *k in kids) [masterKids addChild:k]; masterOff = !on; continue; }
        NSString *srcRole = isRole ? mainR : role;
        if ([seenRoles containsObject:srcRole.lowercaseString]) { [notes addObject:[NSString stringWithFormat:@"two mix clips for %@, the second was skipped", srcRole]]; continue; }
        [seenRoles addObject:srcRole.lowercaseString];
        if (!kids.count && on) continue;      // a bus that does nothing
        NSXMLElement *src = rbn_el(@"audio-role-source", @{@"role": srcRole});
        if (!on) rbn_set(src, @"enabled", @"0");
        for (NSXMLElement *k in kids) [src addChild:k];
        [(isRole ? roleSrc : subSrc) addObject:src];
    }
    if (!mixes.count) return @"no role mixes found in the export";

    // 2. the edit without the mix clips, and its canonical text
    for (NSXMLElement *m in mixes) [m detach];
    for (NSString *rid in silent) {
        BOOL referenced = NO;
        for (NSXMLElement *e in rbn_descendants(seq, nil, @"ref")) if ([rbn_attr(e, @"ref") isEqualToString:rid]) { referenced = YES; break; }
        if (referenced) continue;
        for (NSXMLElement *r in [resources.children copy]) if ([r isKindOfClass:[NSXMLElement class]] && [rbn_attr(r, @"id") isEqualToString:rid]) [r detach];
    }
    if (canonOrig) *canonOrig = rbn_canonOf(seq, rbn_idsig(resources), origCount);
    gRBNOrigSeq = [seq copy]; gRBNOrigSig = rbn_idsig(resources);

    // 3. the new structure
    NSString *tc = rbn_attr(seq, @"tcStart") ?: @"0s", *dur = rbn_attr(seq, @"duration") ?: @"0s";
    NSString *(^newID)(NSString *) = ^NSString *(NSString *base) { int i = 1; NSString *s; do { s = [NSString stringWithFormat:@"%@%d", base, i++]; } while ([usedIDs containsObject:s]); [usedIDs addObject:s]; return s; };
    NSXMLElement *(^seqShell)(void) = ^NSXMLElement *{ NSXMLElement *s = [NSXMLElement elementWithName:@"sequence"]; for (NSXMLNode *a in seq.attributes) [s addAttribute:[a copy]]; return s; };
    NSString *edName = [newName stringByAppendingString:@" Edit"];
    if (innerName) *innerName = edName;
    NSString *innerID = newID(@"rbn");
    NSXMLElement *inner = rbn_el(@"media", @{@"id": innerID, @"name": edName, @"uid": [[NSUUID UUID] UUIDString]});
    [seq detach]; [inner addChild:seq];
    [resources addChild:inner];
    NSString *topRef = innerID;
    if (subSrc.count) {
        NSString *outerID = newID(@"rbn");
        NSXMLElement *outer = rbn_el(@"media", @{@"id": outerID, @"name": [newName stringByAppendingString:@" Subrole Mix"], @"uid": [[NSUUID UUID] UUIDString]});
        NSXMLElement *os = seqShell(), *ospine = [NSXMLElement elementWithName:@"spine"];
        NSXMLElement *ref = rbn_el(@"ref-clip", @{@"ref": innerID, @"offset": tc, @"start": tc, @"duration": dur, @"name": edName, @"useAudioSubroles": @"1"});
        for (NSXMLElement *s in subSrc) [ref addChild:s];
        [ospine addChild:ref]; [os addChild:ospine]; [outer addChild:os]; [resources addChild:outer];
        topRef = outerID;
    }
    BOOL hasMaster = masterKids.childCount > 0 || masterOff;
    NSXMLElement *top = rbn_el(@"ref-clip", @{@"ref": topRef, @"offset": tc, @"start": tc, @"duration": dur, @"name": [newName stringByAppendingString:@" Mix"]});
    if (masterOff) rbn_set(top, @"srcEnable", @"video");
    for (NSXMLElement *k in masterKids.children) if (![k.name isEqualToString:@"filter-audio"] && ![k.name isEqualToString:@"mute"] && ![k.name hasPrefix:@"adjust-"] ) [notes addObject:[NSString stringWithFormat:@"Master: <%@> left out", k.name]];
    for (NSXMLElement *k in [masterKids.children copy]) if ([@[@"adjust-volume", @"adjust-panner"] containsObject:k.name]) { [k detach]; [top addChild:k]; }
    for (NSXMLElement *s in roleSrc) [top addChild:s];
    for (NSXMLElement *k in [masterKids.children copy]) if ([k.name isEqualToString:@"filter-audio"]) { [k detach]; [top addChild:k]; }
    for (NSXMLElement *k in masterKids.children) if (![@[@"adjust-volume", @"adjust-panner", @"filter-audio"] containsObject:k.name]) [notes addObject:[NSString stringWithFormat:@"Master: <%@> not supported on a compound clip, left out", k.name]];

    NSXMLElement *nroot = [NSXMLElement elementWithName:@"fcpxml"]; rbn_set(nroot, @"version", rbn_attr(root, @"version"));
    NSString *libLoc = rbn_attr(library, @"location");
    if (libLoc) {      // names the target library (without it Final Cut asks which library when more than one is open)
        NSXMLElement *io = [NSXMLElement elementWithName:@"import-options"];
        [io addChild:rbn_el(@"option", @{@"key": @"library location", @"value": libLoc})];
        [io addChild:rbn_el(@"option", @{@"key": @"suppress warnings", @"value": @"1"})];
        [nroot addChild:io];
    }
    [resources detach]; [nroot addChild:resources];
    NSMutableDictionary *ea = [NSMutableDictionary dictionaryWithObject:rbn_attr(event, @"name") ?: @"Native Mix" forKey:@"name"]; if (rbn_attr(event, @"uid")) ea[@"uid"] = rbn_attr(event, @"uid");
    NSXMLElement *nev = rbn_el(@"event", ea), *nproj = rbn_el(@"project", @{@"name": newName}), *nseq = seqShell(), *nspine = [NSXMLElement elementWithName:@"spine"];
    [nspine addChild:top]; [nseq addChild:nspine]; [nproj addChild:nseq]; [nev addChild:nproj]; [nroot addChild:nev];      // no <library> element: it makes Final Cut ask which library; the import options name it
    NSXMLDocument *nd = [[NSXMLDocument alloc] initWithRootElement:nroot]; nd.version = @"1.0"; nd.characterEncoding = @"UTF-8";
    [nd setDTD:[[NSXMLDTD alloc] init]]; nd.DTD.name = @"fcpxml";
    *outDoc = nd;
    [notes addObject:[NSString stringWithFormat:@"%lu role bus(ses), %lu subrole bus(ses)%@", (unsigned long)roleSrc.count, (unsigned long)subSrc.count, hasMaster ? @", Master" : @""]];
    return nil;
}

// ---- after the import: find the new project, export it, compare its edit with the original ----
static id rbn_findProject(id lib, NSString *name) {
    for (id ev in msg0(lib, "events")) for (id pr in msg0(ev, "projects")) {
        NSString *n = str(msg0(pr, "displayName")); if (!n) n = str(msg0(msg0(pr, "sequence"), "displayName"));
        if ([n isEqualToString:name]) return pr;
    }
    return nil;
}
static id gRBNConvertingSequence;
static NSString *gRBNConvertingFile;
static NSMutableSet *gRBNNativeFiles;
static id gRBN2Orig, gRBN2Event;
static _Thread_local BOOL tRBNCommand;
static _Thread_local int tRBNTaskCount;
static NSDictionary *gRBNTransfer, *gRBNPlan;
static NSDictionary *rbdup_completed(NSDictionary *ticket);
static NSDictionary *rbdup_projects(id lib);
static NSDictionary *gRBNCopy;
static NSString *rbn2_closeCopy(NSString *text);
static void rbn_beginCopy(id seq, NSString *key) {
    gRBNConvertingSequence = seq;
    gRBNConvertingFile = key;
    objc_setAssociatedObject(seq, &rbConversion, key, OBJC_ASSOCIATION_COPY);
}
static void rbn_finish(NSString *text, BOOL alert) {
    if (gRBNCopy) {
        @try { text = rbn2_closeCopy(text); }
        @catch (id e) { text = [text stringByAppendingString:@"\nCould not check the duplicate. Open the original before continuing."]; }
        gRBNCopy = nil;
    }
    if (gRBNConvertingFile) {
        objc_setAssociatedObject(gRBNConvertingSequence, &rbConversion, nil, OBJC_ASSOCIATION_COPY);
        gRBNConvertingSequence = nil;
        [gRBNNativeFiles removeObject:gRBNConvertingFile];
        rbNativeForget(gRBNConvertingFile);
        gRBNConvertingFile = nil;
    }
    gRBN2Orig = nil; gRBN2Event = nil; gRBNTransfer = nil; gRBNPlan = nil;
    gRBNLast = text; gRBNBusy = NO; rb_log(@"native: %@", [text stringByReplacingOccurrencesOfString:@"\n" withString:@" | "]);
    if (!alert) return;
    NSAlert *a = [[NSAlert alloc] init]; a.messageText = @"Convert to Native Mix"; a.informativeText = text; [a addButtonWithTitle:@"OK"]; [a runModal];
}
static void rbn_verify(id lib, NSString *newName, NSString *innerName, NSString *canonOrig, int origCount, NSString *summary, BOOL alert, int tries) {
    id pr = rbn_findProject(lib, newName);
    if (!pr) {
        if (tries < 120) { dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ rbn_verify(lib, newName, innerName, canonOrig, origCount, summary, alert, tries + 1); }); return; }
        rbn_finish([NSString stringWithFormat:@"%@\n\nThe new project \"%@\" did not appear within 60 s, so the edit could not be checked.", summary, newName], alert); return;
    }
    id seq = msg0(pr, "sequence"); NSString *err = nil, *ver = nil;
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"rolebus-native-check.fcpxmld"];
    NSXMLDocument *d = seq ? rbn_exportDoc(seq, path, &err, &ver) : nil;
    if (!d) { rbn_finish([NSString stringWithFormat:@"%@\n\nCreated \"%@\", but it could not be exported again for the check (%@).", summary, newName, err], alert); return; }
    NSXMLElement *res = rbn_child(d.rootElement, @"resources");
    NSMutableDictionary *media = [NSMutableDictionary dictionary];
    for (NSXMLElement *r in [res elementsForName:@"media"]) if (rbn_attr(r, @"id")) media[rbn_attr(r, @"id")] = r;
    NSXMLElement *cur = [[d nodesForXPath:@"/fcpxml/library/event/project/sequence" error:nil] firstObject];
    NSXMLElement *innerSeq = nil;
    for (int hop = 0; hop < 4 && cur && !innerSeq; hop++) {
        NSXMLElement *ref = [[cur nodesForXPath:@"spine/ref-clip" error:nil] firstObject];
        NSXMLElement *m = media[rbn_attr(ref, @"ref") ?: @""];
        if (!m) break;
        cur = rbn_child(m, @"sequence");
        if ([rbn_attr(m, @"name") isEqualToString:innerName]) innerSeq = cur;
    }
    if (!innerSeq) { rbn_finish([NSString stringWithFormat:@"%@\n\nCreated \"%@\", but its compound with the edit was not found in the check.", summary, newName], alert); return; }
    BOOL cutsOK = NO;
    NSString *report = rbn_compare(gRBNOrigSeq, gRBNOrigSig, innerSeq, rbn_idsig(res), &cutsOK);
    rbn_finish([NSString stringWithFormat:@"Created \"%@\" (FCPXML %@).\n%@\n\n%@", newName, ver, summary, report], alert);
}


// ---- import into the given library and the project's own event (Final Cut's import task, no library question) ----
static NSString *rbn_import(NSString *path, id lib, id seq) {
    @try {
        // file route with the .fcpxmld bundle (relative locators resolve against it); the XML's import-options name the library
        NSURL *bundle = [NSURL fileURLWithPath:path];
        id task = ((id(*)(id, SEL, id, id, id))objc_msgSend)([objc_getClass("FFXMLTranslationTask") alloc], SEL_("initForFile:bundleURL:origin:"), [bundle URLByAppendingPathComponent:@"Info.fcpxml"], bundle, nil);
        void (^restorePB)(void) = ^{};
        if (!task) { restorePB(); return @"no import task"; }
        id perr = msg0(task, "error"); if (perr) { restorePB(); return [NSString stringWithFormat:@"FCPXML not accepted: %@", msg0(perr, "localizedDescription")]; }
        id opt = [[objc_getClass("FFXMLImportOptions") alloc] init];
        if ([opt respondsToSelector:SEL_("setConflictResolutionType:")]) ((void(*)(id, SEL, long long))objc_msgSend)(opt, SEL_("setConflictResolutionType:"), 3);
        if ([opt respondsToSelector:SEL_("setLibrary:")]) ((void(*)(id, SEL, id))objc_msgSend)(opt, SEL_("setLibrary:"), lib);
        id url = msg0(lib, "url") ?: msg0(lib, "URL");
        if (url && [opt respondsToSelector:SEL_("setLibraryURL:")]) ((void(*)(id, SEL, id))objc_msgSend)(opt, SEL_("setLibraryURL:"), url);
        id ev = msg0(seq, "event") ?: msg0(seq, "containerEvent");
        if (ev) {
            if ([opt respondsToSelector:SEL_("setEvent:")]) ((void(*)(id, SEL, id))objc_msgSend)(opt, SEL_("setEvent:"), ev);
            if ([opt respondsToSelector:SEL_("setTarget:")]) ((void(*)(id, SEL, id))objc_msgSend)(opt, SEL_("setTarget:"), ev);
        }
        id r = ((id(*)(id, SEL, id))objc_msgSend)(task, SEL_("importWithOptions:"), opt);
        restorePB();
        id ierr = msg0(task, "error");
        if (ierr) return [NSString stringWithFormat:@"%@", msg0(ierr, "localizedDescription") ?: ierr];
        if (!r) return @"Final Cut returned nothing";
        return nil;
    } @catch (NSException *e) { return [NSString stringWithFormat:@"exception: %@", e.reason]; }
}

// ======================================================================================================
// 2026-12-05 (later): the IN-APP route (Brian's own method, no FCPXML round trip of the edit).
// Duplicate the project with Final Cut's own Duplicate (keeps tracking and everything else) -> in the copy: take the mix clips
// out, make a compound of the whole edit (subroles view: subrole busses on its components), compound that again (roles view:
// role busses on its components, Master bus on the outer clip itself). The original is never edited.
// Check: the original (mix clips left out) and the copy's innermost compound are both exported (no import) and compared clip by clip.
// ======================================================================================================
static NSString *rbdup_storeFile(id seq);
static id rbn2_send(id o, const char *s, id a) { return [o respondsToSelector:SEL_(s)] ? ((id(*)(id,SEL,id))objc_msgSend)(o, SEL_(s), a) : nil; }
static CMTimeRange rbn2_range(id o, const char *s) { CMTimeRange r = kCMTimeRangeInvalid; @try { if ([o respondsToSelector:SEL_(s)]) r = ((CMTimeRange(*)(id,SEL))objc_msgSend)(o, SEL_(s)); } @catch (id e) {} return r; }
static NSString *rbn2_primaryKey(void) { static NSString *k; if (!k) { NSString *__strong *p = (NSString *__strong *)dlsym(RTLD_DEFAULT, "kFFAudioClipPrimaryComponentsLayoutKey"); k = p ? *p : nil; } return k; }
// the sequence inside a compound clip (FFAnchoredClip -> media ref -> clip ref -> sequence)
static id rbn2_innerSeq(id clip) {
    Class sc = objc_getClass("FFAnchoredSequence"); id o = clip;
    for (int i = 0; i < 5 && o; i++) {
        if (i > 0 && [o isKindOfClass:sc]) return o;
        id n = nil; static const char *sels[] = { "media", "clipRef", "sequence", "primaryMedia" };
        for (int j = 0; j < 4; j++) { const char *s = sels[j]; if ([o respondsToSelector:SEL_(s)]) { n = msg0(o, s); if (n && n != o) break; n = nil; } }
        o = n;
    }
    return [o isKindOfClass:sc] ? o : nil;
}
// Final Cut's audio-component layout change info dictionary (the same flags the FCPXML importer passes). The key is
// FCP's FFAudioComponentsChange_FlagsKey constant, written out as text so no binary offset is needed.
static NSDictionary *rbn2_changeInfo(void) { return @{ @"FFAudioComponentsChange_FlagsKey": @4 }; }
// copy a bus stack onto a component / clip stack: effects (copies), parameters, level curve, pan
static NSString *rbn2_copyStack(id dst, id src, BOOL *panned, BOOL *okOut) {
    if (okOut) *okOut = NO;
    if (!dst || !src || dst == src) return @"invalid destination stack";
    @try {
        if (!rbm_syncStack(dst, src)) return @"could not copy the complete level, pan and effects";
        rbm_markDirty(dst);
        if (!rbm_channelsMatch(dst, src)) return @"the applied bus changed";
        BOOL pan = msg0(src, "surroundPannerEffect") != nil;
        if (panned) *panned = pan;
        if (okOut) *okOut = YES;
        double g = stackVolume(dst);
        return [NSString stringWithFormat:@"%lu effect(s), level %+.1f dB%@", (unsigned long)[msg0(dst, "effects") count],
                g > 0 ? 20.0 * log10(g) : -INFINITY, pan ? @", pan" : @""];
    } @catch (NSException *e) { return [NSString stringWithFormat:@"exception %@", e.reason]; }
}
// the stack of one role component (layout item) of a compound clip
static id rbn2_componentStack(id map, id item) {
    NSString *k = rbn2_primaryKey(); if (!k) return nil;
    id st = nil;
    @try {
        id cs = ((id(*)(id,SEL,id,id))objc_msgSend)(map, SEL_("audioComponentSourceForKey:layoutItemKey:"), k, item);
        if (cs && [cs respondsToSelector:SEL_("audioEffectsForIdentifier:")]) st = ((id(*)(id,SEL,id))objc_msgSend)(cs, SEL_("audioEffectsForIdentifier:"), nil);
        if (!st) st = ((id(*)(id,SEL,id,id))objc_msgSend)(map, SEL_("effectStackForKey:layoutItemKey:"), k, item);
        if (!st) { id mi = ((id(*)(id,SEL,id,id))objc_msgSend)(map, SEL_("demandMutableLayoutItemForKey:layoutItemKey:"), k, item); st = msg0(mi, "effectStack"); }
    } @catch (NSException *e) { rb_log(@"native2: component stack exception %@", e.reason); }
    return st;
}
static NSArray *rbn2_items(id map) { id pl = rbn2_send(map, "audioComponentsLayoutForKey:", rbn2_primaryKey()) ?: msg0(map, "primaryLayout"); id it = msg0(pl, "layoutItems"); return [it isKindOfClass:[NSArray class]] ? it : ([it respondsToSelector:@selector(allObjects)] ? [it allObjects] : @[]); }
static NSString *rbn2_itemUID(id item) {
    NSString *u = str(msg0(item, "roleUID")); if (u.length) return u;
    NSString *r = str(msg0(item, "role")); NSRange x = [r rangeOfString:@"._" options:NSBackwardsSearch];
    NSString *t = x.location == NSNotFound ? r : [r substringFromIndex:x.location + 2];
    return [t stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"<>"]];
}
// Connected items of the spine and root, in order. Only an observed zero
// lane is an annotation that stays with its clip. A missing or throwing
// lane getter, or a connection without a usable global range, is unknown.
// Items connected to a connected clip follow their parent.
static NSArray *rbn2_connected(NSArray *spine, id root, NSUInteger *annotations) {
    NSMutableArray *out = [NSMutableArray array];
    NSUInteger zero = 0;
    @try {
        for (id it in (root ? [spine ?: @[] arrayByAddingObject:root] : spine)) {
            id an = [msg0(it, "anchoredItems") copy];
            if (!an) continue;
            if (![an conformsToProtocol:@protocol(NSFastEnumeration)]) return nil;
            for (id a in ([an respondsToSelector:@selector(allObjects)] ? [an allObjects] : an)) {
                if (![a respondsToSelector:SEL_("actualAnchoredLane")]) return nil;
                if (!((long(*)(id,SEL))objc_msgSend)(a, SEL_("actualAnchoredLane"))) { zero++; continue; }
                if (![a respondsToSelector:SEL_("clippedRangeInGlobalSpace")]) return nil;
                CMTimeRange r = ((CMTimeRange(*)(id,SEL))objc_msgSend)(a, SEL_("clippedRangeInGlobalSpace"));
                if (!CMTIMERANGE_IS_VALID(r) || !CMTIME_IS_NUMERIC(r.start) || !CMTIME_IS_NUMERIC(r.duration) ||
                    r.start.epoch || r.duration.epoch || r.duration.value <= 0) return nil;
                if ([out indexOfObjectIdenticalTo:a] == NSNotFound) [out addObject:a];
            }
        }
    } @catch (id e) { return nil; }
    if (annotations) *annotations = zero;
    return out;
}
static BOOL rbn2_sameItems(NSArray *a, NSArray *b) {
    if (!a || !b || a.count != b.count) return NO;
    for (NSUInteger i = 0; i < a.count; i++) if (a[i] != b[i]) return NO;
    return YES;
}
// make the whole primary storyline of root one compound clip, with Final Cut's own New Compound Clip command
// (FFStory makeCompoundClipWithName:clips:targetEvent:playheadTime:error:, run the way the timeline runs it: inside the story's write block).
// The project must be the one open in the timeline.
static id rbn2_compound(id seq, id root, NSString *name, NSString **why) {
    NSArray *spine = [msg0(root, "containedItems") copy];
    if (!spine.count) { *why = @"the timeline is empty"; return nil; }
    // 2026-12-05: only connected clips (lane != 0). Lane-0 anchored items are markers / keyword ranges attached to their clip; keyword ranges
    // can report 10-day source ranges, and handing them to the compound command shifted the whole a long test project edit by ~82 days inside the compound.
    NSUInteger skipped = 0;
    NSArray *connected = rbn2_connected(spine, root, &skipped);
    if (!connected) { *why = @"a connected item has an unreadable lane or range. Nothing was put in a compound clip"; return nil; }
    NSArray *all = [spine arrayByAddingObjectsFromArray:connected];
    rb_log(@"native2: compound '%@': %lu lane-0 item(s) (markers, keywords) left to their clips", name, (unsigned long)skipped);
    if (!rbn2_editableCopy(seq, root)) { *why = @"cannot verify the duplicate and its Audio Lanes"; return nil; }
    id tl = activeTimeline();
    id story = msg0(msg0(msg0(tl, "timelineEditor"), "storyPresentation"), "story");
    if (!story) { *why = @"Final Cut's story object was not found"; return nil; }
    __block id res = nil; __block NSError *err = nil; __block NSString *exc = nil;
    id ev = gRBN2Event; NSArray *clips = all; NSString *nm = name;
    void (^blk)(void) = ^{
        @try { NSError *e = nil; res = ((id(*)(id,SEL,id,id,id,CMTime,NSError **))objc_msgSend)(story, SEL_("makeCompoundClipWithName:clips:targetEvent:playheadTime:error:"), nm, clips, ev, kCMTimeZero, &e); err = e; }
        @catch (NSException *x) { exc = x.reason; }
    };
    if (!rbn2_editableCopy(seq, root) || !rbn2_sameItems([msg0(root, "containedItems") copy], spine) ||
        !rbn2_sameItems(rbn2_connected(spine, root, NULL), connected)) {
        *why = @"the duplicate changed before the compound edit"; return nil;
    }
    @try { ((void(*)(id,SEL,id))objc_msgSend)(story, SEL_("writeAndWaitUsingBlock:"), blk); }
    @catch (NSException *x) { exc = x.reason; }
    NSArray *after = [msg0(root, "containedItems") copy];
    rb_log(@"native2: compound '%@' result=%@ err=%@ exc=%@ items %lu (spine %lu) -> %@", name, res, err, exc, (unsigned long)all.count, (unsigned long)spine.count, [after valueForKey:@"className"]);
    if (exc) { *why = [NSString stringWithFormat:@"compound exception %@", exc]; return nil; }
    id compoundSequence = rbn2_innerSeq(after.firstObject);
    if (err || !rbn2_copyActive(seq, root) || after.count != 1 || [spine containsObject:after.firstObject] ||
        !compoundSequence || compoundSequence == seq || compoundSequence == gRBN2Orig) {
        *why = [NSString stringWithFormat:@"Final Cut did not make one new compound clip (%@)", err.localizedDescription ?: @"no error given"];
        return nil;
    }
    // A connection left outside would bypass the compound's processing.
    NSArray *outside = rbn2_connected(after, root, NULL);
    if (!outside || outside.count) {
        rb_log(@"native2: %@ connected item(s) outside the compound", outside ? @(outside.count) : @"unreadable");
        *why = @"connected audio remained outside the compound clip"; return nil;
    }
    id cmp = after[0];
    // Final Cut's command takes "automatic" settings from the first clip (audio or a gap gives no video format at all):
    // give the compound's timeline the project's own video settings, like the project it came from
    @try {
        id inner = rbn2_innerSeq(cmp), vp = msg0(seq, "videoProps");
        if (inner && vp && [inner respondsToSelector:SEL_("actionSetVideoProps:error:")]) {
            NSError *ve = nil; BOOL vok = ((BOOL(*)(id,SEL,id,NSError **))objc_msgSend)(inner, SEL_("actionSetVideoProps:error:"), vp, &ve);
            if (!vok || ve) { *why = @"Final Cut refused the compound video settings"; return nil; }
        } else if (!inner || !vp || ![vp isEqual:msg0(inner, "videoProps")]) {
            *why = @"the compound video settings are unavailable"; return nil;
        }
    } @catch (NSException *e) { *why = @"could not set the compound video settings"; return nil; }
    rb_log(@"native2: compound '%@' = %@ name '%@' inner %@ map %@", name, NSStringFromClass([cmp class]), str(msg0(cmp, "displayName")), rbn2_innerSeq(cmp), msg0(cmp, "audioComponentsLayoutMap"));
    return cmp;
}
// Both the layout switch and writes to mutable layout items use the named
// change flags. Always close a begun change, including on host exceptions.
static void rbn2_change(id map, void (^edit)(void)) {
    id info = ((id(*)(id,SEL,id))objc_msgSend)(map, SEL_("willChangeAudioComponentsLayout:"), rbn2_changeInfo());
    @try { edit(); }
    @finally { ((void(*)(id,SEL,id))objc_msgSend)(map, SEL_("didChangeAudioComponentsLayout:"), info); }
}
static id rbn2_committedItem(id map, NSString *uid) {
    id found = nil;
    for (id candidate in rbn2_items(map)) if ([uid isEqual:rbn2_itemUID(candidate)]) {
        if (found) return nil;
        found = candidate;
    }
    return found;
}
static BOOL rbn2_flat(id stack, double gain) {
    NSDictionary *state = rbm_stackState(stack), *level = state[@"level"];
    return level && ![state[@"effects"] count] && ![state[@"panner"] count] && ![level[@"points"] count] &&
        [level[@"zero"] doubleValue] == gain && [level[@"initial"] doubleValue] == gain;
}
static BOOL rbn2_verifyItem(id map, NSString *uid, NSDictionary *bus) {
    id item = rbn2_committedItem(map, uid);
    const char *getter = [item respondsToSelector:SEL_("isEnabled")] ? "isEnabled" : "enabled";
    BOOL silent = [bus[@"silent"] boolValue];
    if (![item respondsToSelector:SEL_(getter)] || bool0(item, getter) == silent) return NO;
    if (!rbn2_primaryKey() || ![map respondsToSelector:SEL_("effectStackForKey:layoutItemKey:")]) return NO;
    id stack = ((id(*)(id,SEL,id,id))objc_msgSend)(map, SEL_("effectStackForKey:layoutItemKey:"), rbn2_primaryKey(), item);
    if (!bus || silent) {
        if (stack) return rbn2_flat(stack, 1);
        // A pristine component may have no materialized effect stack.
        // Require explicit absence from both the item and its source.
        if (![item respondsToSelector:SEL_("effectStack")] || msg0(item, "effectStack") ||
            ![map respondsToSelector:SEL_("audioComponentSourceForKey:layoutItemKey:")]) return NO;
        id source = ((id(*)(id,SEL,id,id))objc_msgSend)(map, SEL_("audioComponentSourceForKey:layoutItemKey:"), rbn2_primaryKey(), item);
        if (![source respondsToSelector:SEL_("audioEffectsForIdentifier:")]) return NO;
        // FCP answers with a neutral working stack that playback never reads.
        id working = rbn2_send(source, "audioEffectsForIdentifier:", nil);
        return !working || rbn2_flat(working, 1);
    }
    return rbm_channelsMatch(stack, bus[@"stack"]);
}
static BOOL rbn2_verifyComponents(id clip, long long mode, NSDictionary *busses) {
    id map = msg0(clip, "audioComponentsLayoutMap");
    if (!map || ((long long(*)(id,SEL))objc_msgSend)(map, SEL_("layoutMode")) != mode) return NO;
    NSMutableSet *seen = [NSMutableSet set];
    for (id item in rbn2_items(map)) {
        NSString *uid = rbn2_itemUID(item);
        const char *getter = [item respondsToSelector:SEL_("isEnabled")] ? "isEnabled" : "enabled";
        if (!uid.length || [seen containsObject:uid] || ![item respondsToSelector:SEL_(getter)] ||
            bool0(item, getter) == [busses[uid][@"silent"] boolValue] || !rbn2_verifyItem(map, uid, busses[uid])) return NO;
        [seen addObject:uid];
    }
    if (!seen.count) return NO;
    // Role mode must also carry the untouched main roles. In subrole
    // mode the map may use a default subrole for a main-only source.
    for (NSString *uid in gRBNPlan[@"used"]) {
        BOOL main = [uid isEqual:gRBNPlan[@"used"][uid]];
        if ((mode == 2 ? main : !main) && ![seen containsObject:uid]) return NO;
    }
    for (NSString *uid in busses) if (![seen containsObject:uid]) return NO;
    return YES;
}
static id rbn2_onlyClip(id root) {
    NSArray *items = [msg0(root, "containedItems") copy];
    return items.count == 1 ? items.firstObject : nil;
}
static BOOL rbn2_localStack(id clip, id planned, BOOL silent) {
    id stack = msg0(clip, "localAudioEffects") ?: rbn2_send(clip, "audioEffectsForIdentifier:", nil);
    return planned && !silent ? rbm_channelsMatch(stack, planned) : rbn2_flat(stack, silent ? 0 : 1);
}
static BOOL rbn2_verifyMix(id root, NSDictionary *roles, NSDictionary *subs, id master, BOOL silent) {
    id outer = rbn2_onlyClip(root);
    if (![rb_playback(outer) boolValue] || !rbn2_verifyComponents(outer, 2, roles)) return NO;
    if (subs.count) {
        id inner = rbn2_onlyClip(msg0(rbn2_innerSeq(outer), "primaryObject"));
        if (![rb_playback(inner) boolValue] || !rbn2_verifyComponents(inner, 1, subs) ||
            !rbn2_localStack(inner, nil, NO)) return NO;
    }
    return rbn2_localStack(outer, master, silent);
}
static NSString *rbn2_applyItem(id map, id item, NSDictionary *bus, NSString *name, NSMutableArray *notes) {
    NSString *key = rbn2_primaryKey();
    if (!key) return @"Final Cut's primary audio layout is unavailable";
    NSString *uid = [rbn2_itemUID(item) copy];
    if (!uid || !rbn2_committedItem(map, uid)) return @"missing or ambiguous component";
    __block id mutable = nil;
    BOOL silent = [bus[@"silent"] boolValue];
    rbn2_change(map, ^{
        mutable = ((id(*)(id,SEL,id,id))objc_msgSend)(map, SEL_("demandMutableLayoutItemForKey:layoutItemKey:"), key, item);
        if (silent) {
            if ([mutable respondsToSelector:SEL_("setEnabled:")])
                ((void(*)(id,SEL,BOOL))objc_msgSend)(mutable, SEL_("setEnabled:"), NO);
        } else if (mutable && !msg0(mutable, "effectStack")) {
            id stack = rbn2_componentStack(map, item);
            if (stack) ((void(*)(id,SEL,id))objc_msgSend)(mutable, SEL_("setEffectStack:"), stack);
        }
    });
    if (!mutable) return @"component is unavailable";
    if (silent) {
        if (!rbn2_verifyItem(map, uid, bus)) return @"could not confirm the component was muted";
        [notes addObject:[NSString stringWithFormat:@"%@ is muted", name]];
        return nil;
    }
    // Playback reads the map's effect stack. A disconnected working copy can
    // accept edits without changing the mix.
    id committed = rbn2_committedItem(map, uid);
    if (!committed) return @"component disappeared";
    id dst = ((id(*)(id,SEL,id,id))objc_msgSend)(map, SEL_("effectStackForKey:layoutItemKey:"), key, committed);
    BOOL ok = NO;
    NSString *result = rbn2_copyStack(dst, bus[@"stack"], NULL, &ok);
    if (!ok) return result;
    if (!rbn2_verifyItem(map, uid, bus)) return @"the committed component does not match";
    [notes addObject:[NSString stringWithFormat:@"%@: %@", name, result]];
    return nil;
}
// Inner = subroles (1), outer = roles (2). A bus is done only after the
// requested view and the bus operation succeed.
static void rbn2_applyComponents(id cmp, long long mode, NSDictionary *busses, double shift, NSMutableArray *notes, NSMutableSet *done, NSString **errOut) {
    id map = msg0(cmp, "audioComponentsLayoutMap");
    NSString *error = nil;
    @try {
        if (!map) error = @"no audio components on the compound";
        else if (((long long(*)(id,SEL))objc_msgSend)(map, SEL_("layoutMode")) != mode) {
            rbn2_change(map, ^{ ((void(*)(id,SEL,long long))objc_msgSend)(map, SEL_("setLayoutMode:"), mode); });
            if (((long long(*)(id,SEL))objc_msgSend)(map, SEL_("layoutMode")) != mode)
                error = mode == 1 ? @"Final Cut did not switch to subroles" : @"Final Cut did not switch to roles";
        }
        if (!error) for (id item in rbn2_items(map)) {
            NSString *uid = rbn2_itemUID(item);
            NSDictionary *bus = uid.length ? busses[uid] : nil;
            if (!bus) continue;
            NSString *name = bus[@"name"] ?: uid;
            NSString *failure = rbn2_applyItem(map, item, bus, name, notes);
            if (failure) { error = [NSString stringWithFormat:@"could not apply %@ (%@)", name, failure]; break; }
            [done addObject:uid];
        }
    } @catch (NSException *e) { error = [NSString stringWithFormat:@"audio layout change failed (%@)", e.reason]; }
    if (error) { [notes addObject:error]; if (errOut && !*errOut) *errOut = error; }
}
static NSString *rbn2_busName(id root, NSString *u, BOOL sub) {
    NSString *nm = rbm_nameOf(root, u); if (nm.length && ![nm isEqual:u]) return nm;
    for (id r in [msg0(root, "roles") copy]) {
        NSString *k = sub ? str(msg0(r, "uid")) : str(msg0(msg0(r, "mainRole"), "uuid"));
        if ([k isEqual:u]) return str(msg0(sub ? r : msg0(r, "mainRole"), "name"));
    }
    return u;
}
// root.roles alone can include silent anchors or dormant roles. Follow
// real edits through collections, including those assigned only picture
// or captions. An explicit clip assignment may override an internal
// default audio component, never an independent connected edit.
// An ordinary clip is a collection. The media components inside it, extra
// camera channels included, keep their import defaults after the clip gets
// another role. Final Cut plays and lists only the clip's own roles.
// @YES: the clip has audio roles, nothing else inside it counts.
// @NO: it has none, so count only what the project itself lists.
static NSString *const kRBNClipRoles = @"clip roles win";
static BOOL rbn2_collect(id item, int depth, NSMutableDictionary *roles, NSSet *audible, NSDictionary *cover, NSHashTable *path, NSMutableDictionary *leaves) {
    if (!item || depth > 64 || [path containsObject:item]) return NO;
    if (depth && isBusClip(item)) return YES;
    [path addObject:item];
    NSMutableDictionary *own = [NSMutableDictionary dictionary];
    // A gap is a media component without any role. It makes no sound, but
    // edits can be connected to it.
    NSNumber *inClip = cover[kRBNClipRoles];
    BOOL gap = [item isKindOfClass:objc_getClass("FFAnchoredGapGeneratorComponent")];
    if (depth && !gap && [item respondsToSelector:SEL_("roles")]) {
        id assigned = rb_children(item, "roles");
        if (!assigned ||
            (![assigned count] && !inClip && [msg0(item, "assetRefs") count] && ![msg0(item, "containedItems") count])) return NO;
        for (id role in assigned) {
            NSString *uid = uidOfRole(role);
            if (!uid.length) return NO;
            if (!isAudioRole(role)) {
                if ([[role description] rangeOfString:@">: V: "].location == NSNotFound &&
                    [[role description] rangeOfString:@">: C: "].location == NSNotFound) return NO;
                continue;
            }
            NSString *main = mainUUIDOfRole(role);
            if (!main.length || (isSubRoleObj(role) && [uid isEqual:main]) ||
                (roles[main] && ![roles[main] isEqual:main]) || (roles[uid] && ![roles[uid] isEqual:main])) return NO;
            if (inClip && (inClip.boolValue ? ![cover[uid] isEqual:main] : ![audible containsObject:uid])) continue;
            if (!inClip && cover && ![cover[uid] isEqual:main]) {
                // A second advertised subrole can be audible. Decline
                // ambiguous component routing before requesting Duplicate.
                if (!cover[main] || !bool0(role, "isSystemGeneratedSubRole") || [audible containsObject:uid]) return NO;
                continue;
            }
            own[main] = main; own[uid] = main;
            roles[main] = main; roles[uid] = main;
            if (leaves) leaves[uid] = main;
        }
    } else if (depth && !gap && !inClip && [msg0(item, "assetRefs") count] && ![msg0(item, "containedItems") count]) return NO;
    for (NSString *field in @[@"containedItems", @"anchoredItems"]) {
        if (![item respondsToSelector:SEL_(field.UTF8String)]) continue;
        id children = rb_children(item, field.UTF8String);
        if (!children) return NO;
        for (id child in children) {
            // An audio-only camera clip holds a gap with its channels attached.
            BOOL media = [child isKindOfClass:objc_getClass("FFAnchoredMediaComponent")] ||
                [child isKindOfClass:objc_getClass("FFAnchoredGapGeneratorComponent")];
            NSDictionary *covered = nil;
            if (media && inClip) covered = cover;
            else if (media && [field isEqual:@"containedItems"]) {
                if (depth && !own[kRBNClipRoles] && [item isKindOfClass:objc_getClass("FFAnchoredCollection")])
                    own[kRBNClipRoles] = @(own.count > 0);
                if (own.count) covered = own;
            }
            if (!rbn2_collect(child, depth + 1, roles, audible, covered, path, leaves)) return NO;
        }
    }
    [path removeObject:item];
    return YES;
}
static BOOL rbn2_membership(id root, int depth, NSMutableDictionary *roles, NSMutableDictionary *assigned) {
    id advertised = rb_children(root, "roles");
    if (!advertised) return NO;
    NSMutableSet *audible = [NSMutableSet set];
    for (id role in advertised) {
        if (!isAudioRole(role)) continue;
        NSString *uid = uidOfRole(role);
        if (!uid.length) return NO;
        [audible addObject:uid];
    }
    return rbn2_collect(root, depth, roles, audible, nil,
                         [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality], assigned);
}
static BOOL rbn2_content(id root, int depth, NSMutableDictionary *roles) { return rbn2_membership(root, depth, roles, nil); }
static NSDictionary *rbn2_liveState(NSDictionary *live) {
    if (!live) return nil;
    NSMutableDictionary *state = [NSMutableDictionary dictionary];
    for (NSString *uid in live) {
        id clip = live[uid];
        NSDictionary *stack = rbm_stackState(msg0(clip, "localAudioEffects"));
        NSNumber *on = rb_playback(clip);
        NSString *main = mainUUIDOfClip(clip);
        if (!stack || !on || !main.length) return nil;
        state[uid] = @[main, on, stack];
    }
    return [state copy];
}
static BOOL rb_restorePending(id root);
static NSDictionary *rbn2_plan(id root, NSString **failure) {
    NSString *key = seqKeyOf(root);
    if (!key || rb_restorePending(root) || !rbs_sync(key, msg0(root, "sequence"))) {
        *failure = @"The project has pending recovery or an unconfirmed start time"; return nil;
    }
    NSDictionary *live = rb_liveByKey(scanBusClips(root));
    if (live.count && !rb_verifiedSilence(YES)) { *failure = @"The generated silent media changed or is unavailable"; return nil; }
    for (id clip in live.allValues) if (!rbMediaIsSilence(clip)) {
        *failure = @"A mix has a marker, an attached edit or an unreadable component. Resolve it before conversion";
        return nil;
    }
    NSDictionary *anchors = rbn2_liveState(live);
    NSDictionary *saved = savedBusses(key, nil);
    NSDictionary *disk = [NSDictionary dictionaryWithContentsOfFile:key];
    if (([[NSFileManager defaultManager] fileExistsAtPath:key] && !rb_validStore(disk, key)) ||
        [disk[kVerifyAnchors] count] ||
        [disk[@"busses"] count] != saved.count) {
        *failure = @"The saved mix is unavailable or changed"; return nil;
    }
    for (NSString *uid in saved) {
        NSDictionary *entry = disk[@"busses"][uid];
        if (![entry isKindOfClass:NSDictionary.class] || ![entry[@"stackData"] isEqual:saved[uid][@"stackData"]] ||
            entryOn(entry) != entryOn(saved[uid]) || !rbm_channelsMatch(unarchive(entry[@"stackData"]), saved[uid][@"stack"])) {
            *failure = @"Finish or retry the pending mixer edits before duplicating"; return nil;
        }
    }
    NSMutableDictionary *used = [NSMutableDictionary dictionary];
    if (!anchors || (!saved && [[NSFileManager defaultManager] fileExistsAtPath:key]) || !rbn2_content(root, 0, used)) {
        *failure = @"Could not read every mix, audio role, effect stack and mute state"; return nil;
    }
    NSMutableDictionary *roles = [NSMutableDictionary dictionary], *subs = [NSMutableDictionary dictionary];
    NSMutableArray *notes = [NSMutableArray array];
    NSMutableSet *keys = [NSMutableSet setWithArray:live.allKeys];
    if (saved) [keys addObjectsFromArray:saved.allKeys];
    NSDictionary *master = @{};
    // Resolve parents as playback and Share do. Advertised and assigned
    // parents must agree, and an explicit saved parent must match both.
    NSDictionary *parents = keys.count ? rb_audioParents(root) : @{};
    if (!parents) { *failure = @"Could not read every mix, audio role, effect stack and mute state"; return nil; }
    for (NSString *uid in keys) {
        id clip = live[uid], entry = saved[uid];
        id st = clip ? msg0(clip, "localAudioEffects") : entry[@"stack"];
        NSNumber *enabled = clip ? rb_playback(clip) : (entry[@"enabled"] ?: @YES);
        id copy = unarchive(archive(st));
        if (![enabled isKindOfClass:NSNumber.class] || !rbm_channelsMatch(copy, st)) {
            *failure = [NSString stringWithFormat:@"Could not verify the complete bus %@", uid]; return nil;
        }
        BOOL isMaster = [uid isEqual:kMasterUID];
        NSString *main = used[uid];
        BOOL sub = clip ? isSubMixClip(clip) : (entry[@"subMix"] ? [entry[@"subMix"] boolValue] : (main && ![main isEqual:uid]));
        NSString *name = rbn2_busName(root, uid, sub) ?: uid;
        if (!isMaster && !main) {
            [notes addObject:[NSString stringWithFormat:@"Skipped unused bus %@. Its settings remain in the original.", name]];
            continue;
        }
        if (!isMaster && (sub == [main isEqual:uid] || (clip && ![main isEqual:mainUUIDOfClip(clip)]))) {
            *failure = [NSString stringWithFormat:@"Cannot resolve the role for %@", name]; return nil;
        }
        NSString *savedMain = entry[@"main"], *diskMain = disk[@"busses"][uid][@"main"];
        if (!isMaster && ((parents[uid] && ![parents[uid] isEqual:main]) ||
                          (savedMain && ![savedMain isEqual:main]) || (diskMain && ![diskMain isEqual:main]))) {
            *failure = [NSString stringWithFormat:@"The saved parent role of %@ differs from its current assignment. "
                        "Restore the role layout that matches the saved mix, then check playback before converting", name];
            return nil;
        }
        // The playback fast path has a small display tolerance. For a
        // permanent conversion omit only a proven flat, unity bus.
        NSDictionary *state = rbm_stackState(copy);
        if (!state) { *failure = @"Could not inspect the copied bus"; return nil; }
        if (enabled.boolValue && ![state[@"effects"] count] && ![state[@"panner"] count] &&
            ![state[@"level"][@"points"] count] && [state[@"level"][@"zero"] doubleValue] == 1 &&
            [state[@"level"][@"initial"] doubleValue] == 1) continue;
        NSDictionary *config = enabled.boolValue ? @{@"name":name, @"stack":copy} : @{@"name":name, @"silent":@YES};
        if (isMaster) master = config;
        else (sub ? subs : roles)[uid] = config;
    }
    NSMutableDictionary *paths = [NSMutableDictionary dictionary];
    for (NSString *uid in used) {
        NSString *main = used[uid], *name = rbn2_busName(root, main, NO);
        if (name.length) paths[uid] = [uid isEqual:main] ? name :
            [name stringByAppendingFormat:@".%@", rbn2_busName(root, uid, YES)];
    }
    return @{@"roles":roles, @"subs":subs, @"master":master, @"notes":notes, @"anchors":anchors,
             @"used":used, @"paths":[paths copy]};
}
// lanes by order, not number: under each parent, connected lanes become -1, -2, … (below) and 1, 2, … (above) in their order.
// Taking the mix clips out renumbers lanes in Final Cut too (lane -5 becomes -2), without changing which clip is above which.
static void rbn2_normLanes(NSXMLElement *e) {
    NSMutableSet *neg = [NSMutableSet set], *pos = [NSMutableSet set];
    for (NSXMLNode *n in e.children) { if (![n isKindOfClass:[NSXMLElement class]]) continue; NSString *l = rbn_attr((NSXMLElement *)n, @"lane"); if (!l) continue; int v = l.intValue; if (v < 0) [neg addObject:@(v)]; else if (v > 0) [pos addObject:@(v)]; }
    NSArray *ns = [[neg allObjects] sortedArrayUsingSelector:@selector(compare:)], *ps = [[pos allObjects] sortedArrayUsingSelector:@selector(compare:)];
    NSMutableDictionary *m = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < ns.count; i++) m[ns[ns.count - 1 - i]] = @(-(int)(i + 1));
    for (NSUInteger i = 0; i < ps.count; i++) m[ps[i]] = @((int)(i + 1));
    for (NSXMLNode *n in e.children) {
        if (![n isKindOfClass:[NSXMLElement class]]) continue;
        NSXMLElement *c = (NSXMLElement *)n; NSString *l = rbn_attr(c, @"lane");
        if (l && m[@(l.intValue)]) rbn_set(c, @"lane", [m[@(l.intValue)] stringValue]);
        rbn2_normLanes(c);
    }
}
// the original's edit for the check: exported as it is, mix clips left out
static NSXMLElement *gRBN2OrigSeq; static NSDictionary *gRBN2OrigSig;
static NSDictionary *gRBN2Format;
static NSDictionary *rbn2_format(NSXMLElement *seq, NSXMLElement *res) {
    NSString *key = rbn_attr(seq, @"format");
    if (!key.length) return nil;
    NSMutableDictionary *attributes = nil;
    for (NSXMLElement *format in [res elementsForName:@"format"]) {
        if (![key isEqual:rbn_attr(format, @"id")]) continue;
        if (attributes) return nil;
        attributes = [NSMutableDictionary dictionary];
        for (NSXMLNode *a in format.attributes) if (![a.name isEqual:@"id"]) attributes[a.name] = a.stringValue;
    }
    // Compare effective sequence settings at every hop. An omitted
    // setting has the FCPXML default even inside a media resource.
    NSString *layout = rbn_attr(seq, @"audioLayout") ?: @"stereo";
    NSString *rate = rbn_attr(seq, @"audioRate") ?: @"48k";
    if (!attributes.count || ![@[@"mono", @"stereo", @"surround"] containsObject:layout] ||
        ![@[@"32k", @"44.1k", @"48k", @"88.2k", @"96k", @"176.4k", @"192k"] containsObject:rate]) return nil;
    return @{@"video":[attributes copy], @"layout":layout, @"rate":rate};
}
static BOOL rbn2_validTime(NSString *value) {
    if (!rbn_isTimeValue(value)) return NO;
    NSArray *parts = [value componentsSeparatedByString:@"/"];
    if (parts.count == 2 && [parts.lastObject longLongValue] <= 0) return NO;
    return value.length <= 32 && [parts.firstObject length] <= 18 &&
        (parts.count < 2 || [parts.lastObject length] <= 11);
}
static BOOL rbn2_equalTime(NSString *a, NSString *b) {
    if (!rbn2_validTime(a) || !rbn2_validTime(b)) return NO;
    RBNTime x = rbn_norm(rbn_parse(a)), y = rbn_norm(rbn_parse(b));
    return x.n == y.n && x.d == y.d;
}
// Generated wrappers contain only component sources and settings. An edit
// attached here is outside the inner sequence compared by rbn_compare.
static NSArray *rbn2_audioXML(NSXMLElement *node, NSDictionary *sig, RBNTime shift) {
    NSMutableArray *payload = [NSMutableArray array];
    for (NSXMLElement *element in [node nodesForXPath:@"./*" error:nil]) {
        if (![rbn_payloadOrder() containsObject:element.name]) continue;
        NSXMLElement *copy = [element copy];
        rbn_shiftKeys(copy, shift);
        [payload addObject:rbn_canonOf(copy, sig, NULL)];
    }
    return [payload copy];
}
// Resolve a unique exported path, including the parent of a same-named
// subrole. Never use a suffix alone to assign processing or a mute.
static NSString *rbn2_xmlRole(NSString *path, NSDictionary *busses, BOOL sub) {
    if (!path.length) return nil;
    NSMutableSet *keys = [NSMutableSet setWithArray:busses.allKeys ?: @[]];
    NSDictionary *paths = gRBNPlan[@"paths"], *used = gRBNPlan[@"used"];
    for (NSString *uid in paths) if (sub != [uid isEqual:used[uid]]) [keys addObject:uid];
    NSString *match = nil;
    for (NSString *uid in keys) {
        NSString *name = paths[uid] ?: busses[uid][@"name"];
        if (![uid isEqual:path] && !(name.length && [name caseInsensitiveCompare:path] == NSOrderedSame)) continue;
        if (match) return nil;
        match = uid;
    }
    return match;
}
static BOOL rbn2_payloadMatches(NSXMLElement *node, NSDictionary *bus, NSString *uid, BOOL master, NSDictionary *sig) {
    id stack = bus[@"stack"];
    BOOL mute = [bus[@"silent"] boolValue];
    NSArray *payload = rbn2_audioXML(node, sig, (RBNTime){0, 1});
    double gain = mute && master ? 0 : (stack ? stackVolume(stack) : 1);
    if (stack && !rbn2_flat(stack, gain)) {
        // Ordered payload and resolved resource identities from the
        // original shown bus, plus exact independent host stack readback.
        // No XML reference means the conversion remains unverified.
        return payload.count && [payload isEqual:gRBNPlan[@"audioXML"][uid]];
    }
    if (!payload.count) return gain == 1;
    if (payload.count != 1) return NO;
    NSXMLElement *level = rbn_child(node, @"adjust-volume");
    NSString *amount = rbn_attr(level, @"amount");
    if (!level || level.attributes.count != 1 || [level nodesForXPath:@"./*" error:nil].count ||
        ![amount hasSuffix:@"dB"]) return NO;
    if (!gain) return [amount.lowercaseString isEqual:@"-infdb"];
    NSScanner *scanner = [NSScanner scannerWithString:[amount substringToIndex:amount.length - 2]];
    double actual = 0;
    return gain > 0 && [scanner scanDouble:&actual] && scanner.isAtEnd && isfinite(actual) &&
        fabs(actual - 20 * log10(gain)) <= 0.005;
}
static BOOL rbn2_wrapper(NSXMLElement *ref, NSDictionary *busses, BOOL sub, NSDictionary *sig) {
    if (![(rbn_attr(ref, @"enabled") ?: @"1") isEqual:@"1"] ||
        ![(rbn_attr(ref, @"srcEnable") ?: @"all") isEqual:@"all"] ||
        rbn_attr(ref, @"audioRole") || rbn_attr(ref, @"audioStart") || rbn_attr(ref, @"audioDuration") ||
        !rbn2_payloadMatches(ref, sub ? nil : gRBNPlan[@"master"], kMasterUID, YES, sig)) return NO;
    NSMutableSet *seen = [NSMutableSet set];
    for (NSXMLElement *child in [ref nodesForXPath:@"./*" error:nil]) {
        if ([rbn_payloadOrder() containsObject:child.name]) continue;
        if ([@[@"metadata", @"note", @"adjust-transform", @"adjust-conform", @"adjust-blend"] containsObject:child.name]) continue;
        if (![child.name isEqual:@"audio-role-source"]) return NO;
        for (NSXMLNode *a in child.attributes) if (![@[@"active", @"role"] containsObject:a.name]) return NO;
        for (NSXMLElement *e in [child nodesForXPath:@"./*" error:nil])
            if (![rbn_payloadOrder() containsObject:e.name]) return NO;
        NSString *flag = rbn_attr(child, @"active") ?: @"1";
        NSString *uid = rbn2_xmlRole(rbn_attr(child, @"role"), busses, sub);
        if (!uid || [seen containsObject:uid] || ![@[@"0", @"1"] containsObject:flag] ||
            [flag isEqual:@"0"] != [busses[uid][@"silent"] boolValue] ||
            !rbn2_payloadMatches(child, busses[uid], uid, NO, sig)) return NO;
        [seen addObject:uid];
    }
    for (NSString *uid in busses) if (![seen containsObject:uid]) return NO;
    for (NSXMLElement *child in rbn_descendants(ref, nil, nil)) {
        if (rbn_isItem(child) || [@[@"spine", @"audio", @"video", @"clip", @"asset-clip", @"ref-clip",
            @"sync-clip", @"mc-clip", @"gap", @"title", @"audition", @"timeMap"] containsObject:child.name]) return NO;
    }
    return YES;
}
static NSString *rbn2_placement(NSXMLElement *original, NSDictionary *format, NSXMLElement *outer,
                                 NSXMLElement *res, NSXMLElement *ref, NSXMLElement *inner) {
    NSString *duration = rbn_attr(original, @"duration");
    if (!rbn2_equalTime(duration, rbn_attr(outer, @"duration")) || rbn_parse(duration).n <= 0)
        return @"The outer duration changed or could not be verified.";
    NSString *start = rbn_attr(outer, @"tcStart") ?: @"0s";
    if (!rbn2_equalTime(rbn_attr(original, @"tcStart") ?: @"0s", start) ||
        ![(rbn_attr(original, @"tcFormat") ?: @"NDF") isEqual:(rbn_attr(outer, @"tcFormat") ?: @"NDF")])
        return @"The outer start or timecode format changed.";
    if (![format isEqual:rbn2_format(outer, res)] || ![format isEqual:rbn2_format(inner, res)])
        return @"The video format, audio layout or sample rate changed or could not be verified.";
    if (!rbn2_equalTime(duration, rbn_attr(ref, @"duration")) ||
        !rbn2_equalTime(start, rbn_attr(ref, @"offset") ?: @"0s") ||
        !rbn2_equalTime(rbn_attr(ref, @"start") ?: @"0s", rbn_attr(inner, @"tcStart") ?: @"0s") ||
        !rbn2_equalTime(duration, rbn_attr(inner, @"duration")) ||
        rbn_child(ref, @"timeMap") || [rbn_attr(ref, @"lane") intValue] ||
        ![(rbn_attr(ref, @"enabled") ?: @"1") isEqual:@"1"] ||
        ![(rbn_attr(ref, @"srcEnable") ?: @"all") isEqual:@"all"]) return @"The compound range, enablement or placement differs.";
    return nil;
}
// Only plain padding at the verified end of the edit can be excluded.
static BOOL rbn2_padding(NSXMLElement *gap, NSXMLElement *previous, NSXMLElement *inner) {
    if (!previous || ![gap.name isEqual:@"gap"] || [gap elementsForName:@"*"].count || [gap children].count) return NO;
    for (NSXMLElement *item in @[gap, previous]) {
        if (!rbn2_validTime(rbn_attr(item, @"offset")) || !rbn2_validTime(rbn_attr(item, @"duration")) ||
            rbn_attrT(item, @"duration").n <= 0) return NO;
    }
    NSString *end = rbn_fmt(rbn_tadd(rbn_attrT(inner, @"tcStart"), rbn_attrT(inner, @"duration")));
    NSString *cut = rbn_fmt(rbn_tadd(rbn_attrT(previous, @"offset"), rbn_attrT(previous, @"duration")));
    return rbn2_equalTime(cut, rbn_attr(gap, @"offset")) &&
        rbn2_equalTime(end, rbn_fmt(rbn_tadd(rbn_attrT(gap, @"offset"), rbn_attrT(gap, @"duration"))));
}
static NSXMLDocument *rbn2_exportForCheck(id seq, NSString **err) {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:
                      [NSUUID.UUID.UUIDString stringByAppendingPathExtension:@"fcpxmld"]];
    @try { return rbn_exportDoc(seq, path, err, NULL); }
    @finally { [[NSFileManager defaultManager] removeItemAtPath:path error:nil]; }
}
static NSXMLElement *rbn2_projectSequence(NSXMLDocument *doc) {
    NSArray *sequences = [doc nodesForXPath:@"/fcpxml/library/event/project/sequence" error:nil];
    if (sequences.count != 1 || [[doc.rootElement elementsForName:@"resources"] count] != 1) return nil;
    NSXMLElement *sequence = sequences.firstObject;
    if ([[sequence elementsForName:@"spine"] count] != 1) return nil;
    NSMutableSet *ids = [NSMutableSet set];
    for (NSXMLElement *resource in [doc nodesForXPath:@"/fcpxml/resources/*[@id]" error:nil]) {
        NSString *uid = rbn_attr(resource, @"id");
        if (!uid.length || [ids containsObject:uid]) return nil;
        [ids addObject:uid];
    }
    return sequence;
}
static NSString *rbn2_captureOriginal(id seq) {
    NSString *err = nil;
    NSXMLDocument *d = rbn2_exportForCheck(seq, &err);
    if (!d) return [NSString stringWithFormat:@"export of the original failed (%@)", err];
    NSXMLElement *res = rbn_child(d.rootElement, @"resources");
    NSXMLElement *sq = rbn2_projectSequence(d);
    if (!res || !sq) return @"the original export has no unique project sequence or resource map";
    gRBN2Format = rbn2_format(sq, res);
    if (!gRBN2Format || !rbn2_validTime(rbn_attr(sq, @"duration")) ||
        !rbn2_validTime(rbn_attr(sq, @"tcStart") ?: @"0s")) return @"could not verify the original duration, start or format";
    NSMutableSet *silent = [NSMutableSet set];
    for (NSXMLElement *r in res.children) if ([r isKindOfClass:[NSXMLElement class]] && rbn_isSilentAsset(r) && rbn_attr(r, @"id")) [silent addObject:rbn_attr(r, @"id")];
    // Exclude only the exact multiset of currently verified anchors. A
    // shared resource, by itself, says nothing about an individual edit.
    NSCountedSet *names = [NSCountedSet set];
    NSMutableDictionary *payloads = [NSMutableDictionary dictionary];
    NSDictionary *signatures = rbn_idsig(res);
    if (!signatures) return @"could not resolve the original audio effects";
    NSArray *live = scanBusClips(msg0(seq, "primaryObject"));
    if (!live) return @"could not inspect the original";
    for (NSDictionary *record in live) [names addObject:msg0(record[@"clip"], "displayName")];
    for (NSXMLElement *e in rbn_descendants(sq, nil, @"ref")) {
        if (![silent containsObject:rbn_attr(e, @"ref")] || !rbn_mixElement(e)) continue;
        NSString *name = rbn_attr(e, @"name");
        if (![names countForObject:name]) return @"ambiguous silent edit in the original";
        [names removeObject:name];
        NSString *path = rbn_attr(rbn_child(e, @"audio-channel-source"), @"role") ?: rbn_attr(e, @"audioRole");
        NSString *uid = nil;
        if ([name isEqual:kMasterMixClipName]) uid = kMasterUID;
        else if ([name isEqual:kRoleMixName]) uid = rbn2_xmlRole([path componentsSeparatedByString:@"."].firstObject, gRBNPlan[@"roles"], NO);
        else uid = rbn2_xmlRole(path, gRBNPlan[@"subs"], YES);
        if (uid && gRBNPlan[@"anchors"][uid]) {
            if (payloads[uid]) return @"ambiguous exported mix processing";
            NSXMLElement *parent = (NSXMLElement *)e.parent;
            RBNTime shift = rbn_tadd(rbn_tadd(rbn_attrT(parent, @"offset"), rbn_tneg(rbn_attrT(parent, @"start"))),
                                    rbn_tadd(rbn_attrT(e, @"offset"), rbn_tneg(rbn_attrT(e, @"start"))));
            payloads[uid] = rbn2_audioXML(e, signatures, shift);
        }
        [e detach];
    }
    if (names.count) return @"could not match every mix clip in the original export";
    NSMutableDictionary *plan = [gRBNPlan mutableCopy]; plan[@"audioXML"] = [payloads copy]; gRBNPlan = [plan copy];
    rbn2_normLanes(sq);
    gRBN2OrigSeq = sq; gRBN2OrigSig = rbn_idsig(res);
    if (!gRBN2OrigSig) return @"the original has ambiguous or unresolved media resources";
    // audio-only sources: Final Cut re-sorts audio lanes when the mix clips are taken out (sound unchanged), so only above/below counts for them
    NSMutableSet *ao = [NSMutableSet set];
    for (NSXMLElement *r in [res elementsForName:@"asset"]) if (![rbn_attr(r, @"hasVideo") isEqualToString:@"1"] && rbn_attr(r, @"id") && gRBN2OrigSig[rbn_attr(r, @"id")]) [ao addObject:gRBN2OrigSig[rbn_attr(r, @"id")]];
    gRBNAudioOnlyRefs = ao;
    return nil;
}
static NSString *rbn2_checkDocument(NSXMLDocument *d, NSString *innerName, BOOL *verified) {
    *verified = NO;
    NSXMLElement *cur = rbn2_projectSequence(d), *inner = nil;
    if (!cur || !innerName.length || !gRBN2OrigSeq || !gRBN2Format)
        return @"A unique project sequence, resource map or original edit is unavailable.";
    NSXMLElement *res = rbn_child(d.rootElement, @"resources");
    NSDictionary *signatures = rbn_idsig(res);
    if (!signatures) return @"Could not resolve the copy's audio effects and media.";
    NSMutableDictionary *media = [NSMutableDictionary dictionary];
    for (NSXMLElement *r in [res elementsForName:@"media"]) if (rbn_attr(r, @"id")) media[rbn_attr(r, @"id")] = r;
    for (int hop = 0; hop < 4 && cur && !inner; hop++) {
        NSArray *spine = [cur nodesForXPath:@"spine/*" error:nil];
        NSXMLElement *ref = spine.firstObject;
        if (spine.count != 1 || ![ref.name isEqual:@"ref-clip"]) return @"The outer edit is not one compound. Check the copy before delivery.";
        if (!rbn2_wrapper(ref, gRBNPlan[hop ? @"subs" : @"roles"], hop != 0, signatures))
            return @"Could not confirm the compound's audio processing, routing, enablement or connected edits.";
        NSXMLElement *m = media[rbn_attr(ref, @"ref") ?: @""]; if (!m) break;
        if ([[m elementsForName:@"sequence"] count] != 1) return @"The compound has no unique sequence.";
        NSXMLElement *next = rbn_child(m, @"sequence");
        if ([[next elementsForName:@"spine"] count] != 1) return @"The compound has no unique storyline.";
        NSString *failure = rbn2_placement(hop ? cur : gRBN2OrigSeq, gRBN2Format, cur, res, ref, next);
        if (failure) return [failure stringByAppendingString:@" Check the copy before delivery."];
        cur = next;
        if ([rbn_attr(m, @"name") isEqualToString:innerName]) {
            if (gRBNPlan && hop != ([gRBNPlan[@"subs"] count] ? 1 : 0))
                return @"The exported compound nesting does not match the conversion.";
            inner = cur;
        }
    }
    if (!inner) return @"The compound with the edit was not found in the check export.";
    rbn2_normLanes(inner);
    // a connected clip hanging past the end of the storyline makes Final Cut pad the compound's storyline with a short gap
    // (the outer compound keeps the project's length): leave that padding out of the comparison
    NSString *pad = @"";
    NSXMLElement *isp = rbn_child(inner, @"spine"), *osp = rbn_child(gRBN2OrigSeq, @"spine");
    NSArray *ik = [isp.children filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(id x, id b) { return [x isKindOfClass:[NSXMLElement class]]; }]];
    NSArray *ok0 = [osp.children filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(id x, id b) { return [x isKindOfClass:[NSXMLElement class]]; }]];
    if (ok0.count && ik.count == ok0.count + 1 && rbn2_padding(ik.lastObject, ok0.lastObject, inner)) {
        NSXMLElement *g = ik.lastObject;
        pad = [NSString stringWithFormat:@"\nThe comparison excludes %@ of trailing padding inside the verified compound range.", rbn_attr(g, @"duration")];
        [g detach];
    }
    NSString *report = rbn_compare(gRBN2OrigSeq, gRBN2OrigSig, inner, rbn_idsig(res), verified);
    return [NSString stringWithFormat:@"Outer duration, start, video format, audio layout, sample rate and compound placement match.\n%@%@", report, pad];
}
static NSString *rbn2_check(id copySeq, NSString *innerName, BOOL *verified) {
    *verified = NO;
    NSString *err = nil;
    NSXMLDocument *doc = rbn2_exportForCheck(copySeq, &err);
    if (!doc) return [NSString stringWithFormat:@"Could not export the copy for comparison (%@).", err ?: @"no export"];
    return rbn2_checkDocument(doc, innerName, verified);
}
static NSString *rbn2_result(NSString *name, NSString *original, NSString *summary, NSString *check, BOOL verified) {
    if (!verified || !check.length)
        return [NSString stringWithFormat:@"UNVERIFIED Native Mix “%@”. Do not use this copy for delivery.\n%@\n\n%@",
                name, check ?: @"The comparison did not finish.", summary];
    return [NSString stringWithFormat:@"Created “%@” from “%@”. The exported edit and audio format passed the checks.\n%@\n\n%@\nAudition the copy before delivery.",
            name, original, summary, check];
}
static id rbn2_editorContainer(void) { return msg0([NSApp delegate], "activeEditorContainer"); }
static NSSet *rbn2_projectSet(id lib) {
    NSMutableSet *ids = [NSMutableSet set];
    for (id ev in msg0(lib, "events")) for (id pr in msg0(ev, "projects")) {
        NSString *uid = str(msg0(msg0(pr, "sequence"), "mediaIdentifier"));
        if (uid.length) [ids addObject:uid];
    }
    return ids;
}
static id rbn2_copyCandidate(id lib, NSSet *before, id original) {
    NSString *src = rbdup_storeFile(original);
    if (!src || gRBNTransfer[@"lib"] != lib || gRBNTransfer[@"sources"][src] != original ||
        ![before containsObject:msg0(original, "mediaIdentifier")]) return nil;
    id pr = rbdup_completed(gRBNTransfer)[src];
    id seq = msg0(pr, "sequence");
    if (!seq || [before containsObject:msg0(seq, "mediaIdentifier")] ||
        ![libPathOfSeq(original) isEqual:libPathOfSeq(seq)]) return nil;
    return pr;
}
// 2026-12-05 (crash 11:15/11:28 in TLKReloadLayoutGraphOperation insertItemComponent: during the compound command): the timeline view still held the plugin's
// filtered layout (hidden subrole mixes, Hide Clips). With gRBNBusy set every filter passes through; one synchronous full reload makes the view match the model again.
static NSDictionary *rbfm_lanes(id mgr);
static NSDictionary *rbfm_requiredLanes(id mgr, NSDictionary *used);
static int rbfm_mode(id mgr, id lane);
static int rbln_allLanes(void);
static BOOL rbn2_fullReload(NSString *why) {
    @try {
        NSView *tv = rbl2_tv();
        if (![tv respondsToSelector:SEL_("reloadData")]) return NO;
        ((void(*)(id,SEL))objc_msgSend)(tv, SEL_("reloadData"));
        [CATransaction flush];
        return tv == rbl2_tv();
    } @catch (id e) { rb_log(@"native2: reload (%@) threw %@", why, e); return NO; }
}
// Duplicate suppresses the ordinary mix transfer. Reserve its proven,
// previously absent store before opening it. Until the final marker wins
// this exact preimage, a cold read must refuse playback and Share too.
static BOOL rbn2_reserved(id seq) {
    NSDictionary *pending = gRBNCopy[@"pending"];
    NSString *key = pending[@"id"];
    return seq && seq == gRBNCopy[@"sequence"] && [key isEqual:rbdup_storeFile(seq)] &&
        [pending isEqual:[NSDictionary dictionaryWithContentsOfFile:key]];
}
static BOOL rbn2_reserveCopy(id project, id editor) {
    NSString *src = rbdup_storeFile(gRBN2Orig);
    id seq = msg0(project, "sequence");
    NSString *key = rbdup_storeFile(seq);
    if (!gRBNBusy || gRBNCopy || !src || !key || !gRBN2Orig || seq == gRBN2Orig ||
        gRBNTransfer[@"sources"][src] != gRBN2Orig || rbdup_completed(gRBNTransfer)[src] != project ||
        [src isEqual:key] || ![libPathOfSeq(seq) isEqual:libPathOfSeq(gRBN2Orig)]) return NO;
    NSDictionary *pending = @{@"id":key, kPendingNative:NSUUID.UUID.UUIDString, @"busses":@{},
        @"project":str(msg0(project, "displayName")) ?: @"Duplicate", @"copiedFrom":src};
    gRBNCopy = @{@"pending":pending, @"sequence":seq, @"project":project, @"editor":editor ?: NSNull.null};
    if (!rb_verifiedAbsent(key)) return NO;
    rb_expectedStore(key, YES);
    NSString *dir = key.stringByDeletingLastPathComponent;
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:dir] && ![fm createDirectoryAtPath:dir withIntermediateDirectories:NO attributes:nil error:nil]) return NO;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:pending format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
    return rbdup_completed(gRBNTransfer)[src] == project && [key isEqual:rbdup_storeFile(seq)] &&
        [data writeToFile:key options:NSDataWritingWithoutOverwriting error:nil] && rbn2_reserved(seq);
}
static BOOL rbn2_returnOriginal(void) {
    id seq = gRBNCopy[@"sequence"], lib = gRBNTransfer[@"lib"], editor = gRBNCopy[@"editor"];
    if (activeSequence() != seq) return YES; // respect a subsequent navigation
    NSString *src = gRBNCopy[@"pending"][@"copiedFrom"], *dst = gRBNCopy[@"pending"][@"id"];
    NSDictionary *projects = rbdup_projects(lib);
    if (!gRBN2Orig || ![src isEqual:rbdup_storeFile(gRBN2Orig)] || ![dst isEqual:rbdup_storeFile(seq)] ||
        gRBNTransfer[@"sources"][src] != gRBN2Orig || projects[src] != gRBNTransfer[@"before"][src] ||
        msg0(projects[src], "sequence") != gRBN2Orig || projects[dst] != gRBNCopy[@"project"] ||
        msg0(projects[dst], "sequence") != seq || ![editor respondsToSelector:SEL_("loadEditorForSequence:")] ||
        activeSequence() != seq) return NO;
    ((void(*)(id,SEL,id))objc_msgSend)(editor, SEL_("loadEditorForSequence:"), gRBN2Orig);
    return activeSequence() == gRBN2Orig;
}
static NSString *rbn2_closeCopy(NSString *text) {
    NSDictionary *pending = gRBNCopy[@"pending"];
    id seq = gRBNCopy[@"sequence"];
    BOOL returned = rbn2_returnOriginal();
    NSString *name = str(msg0(gRBNCopy[@"project"], "displayName")) ?: pending[@"project"];
    NSString *detail = rbn2_reserved(seq) ? @"The mixer has blocked this incomplete conversion." :
        @"Its mixer settings could not be confirmed.";
    return [NSString stringWithFormat:@"%@\nUNVERIFIED copy “%@” (%@). %@ Do not use it for delivery.%@", text, name,
        [pending[@"id"] lastPathComponent], detail, returned ? @"" : @" Reopen the original before continuing."];
}
// Returns the committed marker. The delayed result must find exactly it.
static NSDictionary *rbn2_markCopy(id seq, NSString *name) {
    NSString *key = rbdup_storeFile(seq), *src = rbdup_storeFile(gRBN2Orig);
    if (!src || !rbn2_reserved(seq) || rbdup_completed(gRBNTransfer)[src] != gRBNCopy[@"project"]) return nil;
    NSDictionary *marker = @{@"id":key, @"project":name, @"native":@YES, @"busses":@{}};
    return rb_publishStore(key, marker, gRBNCopy[@"pending"]) &&
        [marker isEqual:[NSDictionary dictionaryWithContentsOfFile:key]] ? marker : nil;
}
// Success needs the same complete marker on the same mapped project after
// the delay. A restored reservation or later buses would refuse the next
// mix request, so either leaves the copy UNVERIFIED and the file untouched.
static BOOL rbn2_markerHolds(id pr, id seq, id lib, NSString *key, NSDictionary *committed) {
    NSDictionary *marker = [NSDictionary dictionaryWithContentsOfFile:key];
    return committed && marker && msg0(pr, "sequence") == seq && [key isEqual:rbdup_storeFile(seq)] &&
        rbdup_projects(lib)[key] == pr && [marker isEqual:committed] &&
        rb_validStore(marker, key) && [marker[@"native"] isEqual:@YES] && ![marker[@"busses"] count];
}
static BOOL rbn2_copyActive(id seq, id root) {
    NSString *src = rbdup_storeFile(gRBN2Orig);
    if (!gRBNBusy || !src || !seq || seq == gRBN2Orig || seq != gRBNConvertingSequence ||
        gRBNTransfer[@"sources"][src] != gRBN2Orig || !root || seq != activeSequence() ||
        ![gRBNConvertingFile isEqual:rbdup_storeFile(seq)] || [src isEqual:gRBNConvertingFile] ||
        ![libPathOfSeq(seq) isEqual:libPathOfSeq(gRBN2Orig)]) return NO;
    id pr = rbdup_completed(gRBNTransfer)[src];
    return (!gRBNCopy || rbn2_reserved(seq)) && msg0(pr, "sequence") == seq &&
        msg0(seq, "primaryObject") == root && activeSequence() == seq;
}
// -1 is unknown, 0 is a complete off state, 1 requires a toggle. A single
// unarranged lane says nothing about another role or an expanded child.
static int rbn2_laneState(id root, BOOL checkFocus) {
    id mgr = rbl2_laneMgr();
    NSDictionary *lanes = rbfm_lanes(mgr);
    int all = rbln_allLanes();
    if (!lanes.count || all < 0 || root != rbm_root()) return -1;
    for (NSDictionary *role in rbm_roleList(root)) if (!lanes[role[@"uuid"]]) return -1;
    NSDictionary *required = gRBNPlan[@"used"] ?: rb_usage(root);
    if (![lanes isEqual:rbfm_requiredLanes(mgr, required)]) return -1;
    BOOL on = all != 0;
    for (id lane in lanes.allValues) {
        if (checkFocus && rbfm_mode(mgr, lane) != 0) return -1;
        if (((BOOL(*)(id,SEL,id))objc_msgSend)(mgr, SEL_("arrangedStateForOrganizedLane:"), lane)) on = YES;
    }
    return mgr == rbl2_laneMgr() && root == rbm_root() && all == rbln_allLanes() &&
        [lanes isEqual:rbfm_requiredLanes(mgr, required)] ? (int)on : -1;
}
static BOOL rbn2_editableCopy(id seq, id root) {
    @try {
        return rbn2_copyActive(seq, root) && rbn2_laneState(root, YES) == 0 && rbn2_copyActive(seq, root);
    } @catch (id e) { return NO; }
}
static BOOL rbn2_prepareLanes(id seq, id root, BOOL (^reload)(NSString *)) {
    @try {
        for (int attempts = 0; attempts <= 2; attempts++) {
            if (!rbn2_copyActive(seq, root) || !reload(attempts ? @"after Audio Lanes" : @"copy opened") ||
                !rbn2_copyActive(seq, root)) return NO;
            int state = rbn2_laneState(root, NO);
            if (state < 0 || !rbn2_copyActive(seq, root)) return NO;
            if (!state) {
                rbfm_put(@{});
                return rbn2_editableCopy(seq, root);
            }
            if (attempts == 2) return NO;
            ((void(*)(id,SEL,id))objc_msgSend)(activeTimeline(), SEL_("toggleAllAudioLanes:"), nil);
        }
    } @catch (id e) { rb_log(@"native2: cannot confirm Audio Lanes %@", e); }
    return NO;
}
static void rbn2_convertCopy(id pr, id lib, NSString *origName, NSString *newName, NSDictionary *roleB, NSDictionary *subB, id masterStack, BOOL masterSilent, BOOL alert, BOOL (^reload)(NSString *));
static void rbn2_waitCopy(id lib, NSSet *before, NSString *origName, NSString *newName, NSDictionary *roleB, NSDictionary *subB, id masterStack, BOOL masterSilent, BOOL alert, int tries) {
    @try {
        id found = rbn2_copyCandidate(lib, before, gRBN2Orig);
        if (!found) {
            if (tries < 120) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 4), dispatch_get_main_queue(), ^{
                    rbn2_waitCopy(lib, before, origName, newName, roleB, subB, masterStack, masterSilent, alert, tries + 1);
                });
                return;
            }
            rbn_finish(@"Could not identify a unique duplicate within 30 seconds. Nothing was converted.", alert);
            return;
        }
        id mapped = msg0(found, "sequence");
        NSString *key = rbdup_storeFile(mapped);
        if (!rbn2_reserveCopy(found, rbn2_editorContainer())) {
            rbn_finish(@"Could not reserve the duplicate's separate mix file. Nothing was converted.", alert); return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            @try {
                id copy = rbn2_copyCandidate(lib, before, gRBN2Orig);
                if (copy != found || msg0(copy, "sequence") != mapped || ![key isEqual:rbdup_storeFile(mapped)]) {
                    rbn_finish(@"The duplicate changed. Nothing was converted.", alert); return;
                }
                rbn2_convertCopy(copy, lib, origName, newName, roleB, subB, masterStack, masterSilent, alert,
                    ^BOOL(NSString *stage) { return rbn2_fullReload(stage); });
            } @catch (NSException *e) { rbn_finish([NSString stringWithFormat:@"Conversion stopped (%@). Check the copy.", e.reason], alert); }
        });
    } @catch (NSException *e) { rbn_finish([NSString stringWithFormat:@"Could not verify the duplicate (%@).", e.reason], alert); }
}
static void rbn2_convertCopy(id pr, id lib, NSString *origName, NSString *newName, NSDictionary *roleB, NSDictionary *subB, id masterStack, BOOL masterSilent, BOOL alert, BOOL (^reload)(NSString *)) {
    id seq = msg0(pr, "sequence"), root = msg0(seq, "primaryObject");
    if (!seq || !root) { rbn_finish(@"The copy has no sequence. Nothing was converted.", alert); return; }
    NSMutableArray *notes = [gRBNPlan[@"notes"] mutableCopy];
    rb_log(@"native2: copy '%@' %@", str(msg0(seq, "displayName")), str(msg0(seq, "mediaIdentifier")));
    // The mapped project must still own its exact on-disk reservation.
    NSString *sf = rbdup_storeFile(seq);
    if (!sf || !rbn2_reserved(seq) || gRBNCopy[@"project"] != pr ||
        seq == gRBN2Orig || [sf isEqual:rbdup_storeFile(gRBN2Orig)] ||
        ![libPathOfSeq(seq) isEqual:libPathOfSeq(gRBN2Orig)] ||
        (activeSequence() != gRBN2Orig && activeSequence() != seq)) {
        rbn_finish(@"The active project changed or the copy has no separate store. Nothing was converted.", alert);
        return;
    }
    rbn_beginCopy(seq, sf);
    {
        if (!gRBNNativeFiles) gRBNNativeFiles = [NSMutableSet set];
        [gRBNNativeFiles addObject:sf];
        @synchronized (gStore) { [gStore removeObjectForKey:sf]; }
        rbNativeForget(sf); gRBGen++;
    }
    gRBN2Event = nil;
    for (id ev in msg0(lib, "events")) for (id p2 in msg0(ev, "projects")) if (p2 == pr) gRBN2Event = ev;
    if (!gRBN2Event) gRBN2Event = msg0(seq, "event") ?: msg0(seq, "containerEvent");
    if (gRBN2Event && [gRBN2Event respondsToSelector:SEL_("project")] && ![gRBN2Event respondsToSelector:SEL_("projectData")]) { id ep = msg0(gRBN2Event, "project"); if (ep) gRBN2Event = ep; }
    rb_log(@"native2: target event %@ (%@)", str(msg0(gRBN2Event, "displayName")), NSStringFromClass([gRBN2Event class]));
    NSString *why = nil; id outer = nil, inner = nil; NSString *innerName = nil;
    NSString *begun = nil;
    if (activeSequence() == gRBN2Orig && rbn2_reserved(seq) &&
        rbdup_completed(gRBNTransfer)[rbdup_storeFile(gRBN2Orig)] == pr) {
        id ec0 = gRBNCopy[@"editor"];
        if ([ec0 respondsToSelector:SEL_("loadEditorForSequence:")])
            ((void(*)(id,SEL,id))objc_msgSend)(ec0, SEL_("loadEditorForSequence:"), seq);
    }
    if (activeSequence() != seq || msg0(seq, "primaryObject") != root ||
        rbdup_completed(gRBNTransfer)[rbdup_storeFile(gRBN2Orig)] != pr || msg0(pr, "sequence") != seq ||
        ![sf isEqual:rbdup_storeFile(seq)]) {
        rbn_finish(@"Final Cut could not open the duplicate. Nothing was converted.", alert);
        return;
    }
    NSMutableDictionary *used = [NSMutableDictionary dictionary];
    if (!rbn2_content(root, 0, used) || ![gRBNPlan[@"used"] isEqual:used] ||
        ![gRBNPlan[@"anchors"] isEqual:rbn2_liveState(rb_liveByKey(scanBusClips(root)))]) {
        rbn_finish(@"The duplicate's roles or mix changed. Nothing was converted.", alert); return;
    }
    if (!rbn2_prepareLanes(seq, root, reload)) {
        rbn_finish(@"Could not confirm the duplicate with Audio Lanes off. No mix clips were removed. Check the copy and retry from the original.", alert);
        return;
    }
    @try {
        NSArray *mix = [scanBusClips(root) valueForKey:@"clip"];
        [used removeAllObjects];
        // Removal must not start while a connection's lane or range is unknown.
        if (!mix || !rbn2_editableCopy(seq, root) || !rbn2_connected([msg0(root, "containedItems") copy], root, NULL) ||
            !rbn2_content(root, 0, used) || ![gRBNPlan[@"used"] isEqual:used] ||
            ![gRBNPlan[@"anchors"] isEqual:rbn2_liveState(rb_liveByKey(scanBusClips(root)))])
            why = @"could not inspect the duplicate";
        else if (mix.count) {
            BOOL removed = rb_removeClips(seq, root, mix);
            NSArray *left = scanBusClips(root);
            if (!removed || !left || left.count) why = @"the mix clips could not be taken out of the copy";
            if (!why && (!reload(@"mix clips removed") || !rbn2_editableCopy(seq, root)))
                why = @"could not recheck the duplicate and its Audio Lanes after removal";
        }
        // 2. inner compound (subrole busses) and outer compound (role busses + Master)
        if (!why && subB.count) {
            innerName = [newName stringByAppendingString:@" Edit"];
            inner = rbn2_compound(seq, root, innerName, &why);
            if (inner) {
                CMTimeRange cr = rbn2_range(inner, "clippedRange"), gr = rbn2_range(inner, "clippedRangeInGlobalSpace");
                rb_log(@"native2: inner clipped %.3f global %.3f", CMTimeGetSeconds(cr.start), CMTimeGetSeconds(gr.start));
                NSMutableSet *done = [NSMutableSet set];
                if (!rb_beginAction(seq, @"Subrole Busses")) why = @"Final Cut refused the subrole edit";
                else {
                    begun = @"Subrole Busses";
                    rbn2_applyComponents(inner, 1, subB, 0, notes, done, &why);
                    NSError *ge = nil; begun = nil;
                    BOOL saved = ((BOOL(*)(id,SEL,id,BOOL,NSError **))objc_msgSend)(seq, SEL_("actionEnd:save:error:"), @"Subrole Busses", !why, &ge);
                    if ((!saved || ge) && !why) why = @"Final Cut could not save the subrole busses";
                }
                if (!why && !rbn2_verifyComponents(rbn2_onlyClip(root), 1, subB))
                    why = @"the saved subrole layout, mute or effects differ";
                for (NSString *u in subB) if (![done containsObject:u]) { NSString *nm = subB[u][@"name"] ?: u; [notes addObject:[NSString stringWithFormat:@"%@: no subrole component found, NOT converted", nm]]; if (!why) why = [NSString stringWithFormat:@"subrole component \"%@\" was not found", nm]; }
            }
        }
        if (!why) {
            NSString *outerName = subB.count ? newName : [newName stringByAppendingString:@" Edit"];
            if (!innerName) innerName = outerName;
            outer = rbn2_compound(seq, root, outerName, &why);
            if (outer && !rb_beginAction(seq, @"Role Busses")) why = @"Final Cut refused the role edit";
            else if (outer) {
                NSMutableSet *done = [NSMutableSet set];
                begun = @"Role Busses";
                rbn2_applyComponents(outer, 2, roleB, 0, notes, done, &why);
                for (NSString *u in roleB) if (![done containsObject:u]) { NSString *nm = roleB[u][@"name"] ?: u; [notes addObject:[NSString stringWithFormat:@"%@: no role component found, NOT converted", nm]]; if (!why) why = [NSString stringWithFormat:@"role component \"%@\" was not found", nm]; }
                if (!why && masterSilent) {
                    id ms = msg0(outer, "localAudioEffects"); id lc = rbm_levelCh(ms);
                    if (lc) {
                        ((void(*)(id,SEL,double))objc_msgSend)(lc, SEL_("setInitialCurveDoubleValue:"), 0.0);
                        rbm_markDirty(ms);
                        if (stackVolume(ms) != 0 || rbm_keyCount(ms)) why = @"could not confirm the Master bus was muted";
                    }
                    else why = @"Master audio stack was not found";
                    [notes addObject:@"Master: silent (its mix was disabled)"];
                } else if (!why && masterStack) {
                    id ms = msg0(outer, "localAudioEffects");
                    if (!ms) ms = rbn2_send(outer, "audioEffectsForIdentifier:", nil);
                    BOOL mok = NO;
                    NSString *mr = rbn2_copyStack(ms, masterStack, NULL, &mok);
                    [notes addObject:[NSString stringWithFormat:@"Master: %@", mr]];
                    if (!mok) why = [NSString stringWithFormat:@"could not apply Master bus (%@)", mr];
                }
            }
        }
        NSError *gerr = nil;
        if (begun) { begun = nil;
            BOOL saved = ((BOOL(*)(id,SEL,id,BOOL,NSError **))objc_msgSend)(seq, SEL_("actionEnd:save:error:"), @"Role Busses", !why, &gerr);
            if ((!saved || gerr) && !why) why = @"Final Cut could not save the role busses"; }
        if (gerr) rb_log(@"native2: actionEnd error %@", gerr);
        if (!why && (activeSequence() != seq || msg0(seq, "primaryObject") != root ||
            ![sf isEqual:rbdup_storeFile(seq)] || !rbn2_verifyMix(root, roleB, subB, masterStack, masterSilent)))
            why = @"the saved Master, component layout, mute or effects differ";
    } @catch (NSException *e) { gOwnEdit = NO; why = [NSString stringWithFormat:@"exception %@", e.reason]; }
    if (begun) { @try { NSError *ge = nil; ((BOOL(*)(id,SEL,id,BOOL,NSError **))objc_msgSend)(seq, SEL_("actionEnd:save:error:"), begun, NO, &ge); } @catch (id e) { rb_log(@"native2: late actionEnd exception %@", e); } }
    // the duplicate opened the copy: rename it, then put the original back in the timeline
    if (!why && [seq respondsToSelector:SEL_("actionRenameBinObject:error:")]) { NSError *re = nil; BOOL rok = ((BOOL(*)(id,SEL,id,NSError **))objc_msgSend)(seq, SEL_("actionRenameBinObject:error:"), newName, &re); if (!rok) rb_log(@"native2: rename failed %@", re); }
    rb_log(@"native2: names now project '%@' sequence '%@' (%@)", str(msg0(pr, "displayName")), str(msg0(seq, "displayName")), NSStringFromClass([pr class]));
    { NSString *real = str(msg0(pr, "displayName")); if (real.length) newName = real; }      // Final Cut makes the name unique (e.g. adds " 1")
    if (why) {
        rbn_finish([NSString stringWithFormat:@"Stopped: %@.\nThe copy \"%@\" was left as it is (you can delete it); the original was not changed.", why, newName], alert); return;
    }
    NSDictionary *committed = rbn2_markCopy(seq, newName);
    if (!committed) {
        rbn_finish(@"Could not confirm the Native Mix marker after the compound edit.", alert); return;
    }
    @synchronized (gStore) { [gStore removeObjectForKey:sf]; }
    rbNativeForget(sf); gRBGen++;
    if (!rbn2_returnOriginal()) [notes addObject:@"Reopen the original project before continuing."];
    gRBNCopy = nil; // never navigate again during delayed verification
    NSString *summary = [notes componentsJoinedByString:@"\n"];
    // 2026-12-05: export the copy for the check 2 s later. Exported right away (a long test project), 12 clips showed disabled video effects as enabled / missing;
    // the same copy exported afterwards matched the original exactly (a transient state while Final Cut settles the compound edit).
    NSString *nn = newName;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        NSString *check = nil;
        BOOL verified = NO;
        @try {
            // Keep native=YES even on an inconclusive export. It protects
            // the copy from having the compound effects applied twice.
            check = rbn2_check(seq, innerName, &verified);
            if (!rbn2_markerHolds(pr, seq, lib, sf, committed) ||
                !rbn2_verifyMix(msg0(seq, "primaryObject"), roleB, subB, masterStack, masterSilent)) {
                verified = NO;
                check = @"The copy, its Native Mix marker or its committed mix could not be confirmed.";
            }
        } @catch (NSException *e) {
            verified = NO;
            check = [NSString stringWithFormat:@"Could not verify the edit (%@).", e.reason];
        }
        rbn_finish(rbn2_result(nn, origName, summary, check, verified), alert);
    });
}
static NSString *rbn2_run(BOOL alert) {
    if (gRBNBusy) return @"busy";
    if (!gEnabled) { rbn_finish(@"Roles Based Mixer is switched off.", alert); return gRBNLast; }
    id seq = activeSequence(), root = msg0(seq, "primaryObject"), lib = msg0(seq, "library");
    if (!seq || !root || !lib || !bool0(seq, "isProject") || !rbdup_storeFile(seq) || ![msg0(root, "containedItems") count]) { rbn_finish(@"Open a project with clips to convert first.", alert); return gRBNLast; }
    gRBNBusy = YES;
    NSString *name = str(msg0(seq, "displayName")) ?: @"Project";
    if (rbIsNative(seqKeyOf(root))) { rbn_finish([NSString stringWithFormat:@"\"%@\" (the project open in the timeline) is already a Native Mix: its mix is in its compound clips.\nOpen the project you want to convert in the timeline, then run this again.", name], alert); return gRBNLast; }
    NSString *newName = [name stringByAppendingString:@" Native Mix"];
    for (int i = 2; rbn_findProject(lib, newName) && i < 100; i++) newName = [NSString stringWithFormat:@"%@ Native Mix %d", name, i];
    NSString *failure = nil;
    gRBNPlan = rbn2_plan(root, &failure);
    if (!gRBNPlan) {
        rbn_finish([NSString stringWithFormat:@"%@. Nothing was converted.", failure], alert); return gRBNLast;
    }
    NSDictionary *roleB = gRBNPlan[@"roles"], *subB = gRBNPlan[@"subs"];
    id masterStack = gRBNPlan[@"master"][@"stack"];
    BOOL masterSilent = [gRBNPlan[@"master"][@"silent"] boolValue];
    if (!roleB.count && !subB.count && !masterStack && !masterSilent) { rbn_finish([NSString stringWithFormat:@"\"%@\" has no active mixes to convert.\n%@", name, [gRBNPlan[@"notes"] componentsJoinedByString:@"\n"]], alert); return gRBNLast; }
    rb_log(@"native2: '%@' -> '%@': role busses %@, subrole busses %@, master %@", name, newName, [roleB.allValues valueForKey:@"name"], [subB.allValues valueForKey:@"name"], masterStack ? @"yes" : masterSilent ? @"silent" : @"no");
    NSString *cw = rbn2_captureOriginal(seq);
    if (cw) { rbn_finish([NSString stringWithFormat:@"Not converted: %@.", cw], alert); return gRBNLast; }
    id ec = rbn2_editorContainer();
    if (![ec respondsToSelector:SEL_("timelineHeaderMenuItemDuplicateProject:")]) { rbn_finish(@"Final Cut's Duplicate command was not found. Nothing was converted.", alert); return gRBNLast; }
    NSSet *before = rbn2_projectSet(lib);
    if (activeSequence() != seq || ![before containsObject:msg0(seq, "mediaIdentifier")]) {
        rbn_finish(@"The original project changed. Nothing was converted.", alert); return gRBNLast;
    }
    gRBN2Orig = seq;
    tRBNTaskCount = 0; tRBNCommand = YES; gRBNTransfer = nil;
    @try {
        ((void(*)(id,SEL,id))objc_msgSend)(ec, SEL_("timelineHeaderMenuItemDuplicateProject:"), nil);
    } @catch (id ex) {
        rb_log(@"native2: duplicate threw %@", ex);
        rbn_finish([NSString stringWithFormat:@"Final Cut's Duplicate command failed (%@). Nothing was converted.", ex], alert);
        return gRBNLast;
    } @finally { tRBNCommand = NO; }
    if (tRBNTaskCount != 1 || !gRBNTransfer[@"task"] || gRBNTransfer[@"lib"] != lib) {
        rbn_finish(@"Final Cut did not identify this Duplicate task and its completion. No project was converted. Check the browser for a copy.", alert);
        return gRBNLast;
    }
    gRBNLast = @"duplicating…";
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ rbn2_waitCopy(lib, before, name, newName, roleB, subB, masterStack, masterSilent, alert, 0); });
    return gRBNLast;
}

static NSString *rbn_runXML(BOOL alert) {
    if (gRBNBusy) return @"busy";
    if (!gEnabled) { rbn_finish(@"Roles Based Mixer is switched off.", alert); return gRBNLast; }
    id seq = activeSequence(), root = msg0(seq, "primaryObject"), lib = msg0(seq, "library");
    if (!seq || !root || !lib) { rbn_finish(@"Open the project to convert first.", alert); return gRBNLast; }
    gRBNBusy = YES;
    NSString *name = str(msg0(seq, "displayName")) ?: @"Project";
    NSString *newName = [name stringByAppendingString:@" Native Mix"];
    for (int i = 2; rbn_findProject(lib, newName) && i < 100; i++) newName = [NSString stringWithFormat:@"%@ Native Mix %d", name, i];
    // the busses must be in the timeline to be exported: show the mixes for the export, hide them again afterwards
    BOOL shownBefore = findBusClips(root).count > 0;
    if (!shownBefore) { doShowUser(); if (!findBusClips(msg0(seq, "primaryObject")).count) { rbn_finish(@"This project has no role mixes to convert.", alert); return gRBNLast; } }
    NSString *err = nil, *ver = nil;
    NSString *p1 = [NSTemporaryDirectory() stringByAppendingPathComponent:@"rolebus-native-source.fcpxmld"];
    NSXMLDocument *doc = rbn_exportDoc(seq, p1, &err, &ver);
    if (!shownBefore) doHideUser();
    if (!doc) { rbn_finish([NSString stringWithFormat:@"Export failed: %@", err], alert); return gRBNLast; }
    NSXMLDocument *nd = nil; NSString *canon = nil, *innerName = nil; int count = 0; NSMutableArray *notes = [NSMutableArray array];
    NSString *why = rbn_transform(doc, newName, &nd, &canon, &count, notes, &innerName);
    if (why) { rbn_finish([NSString stringWithFormat:@"Not converted: %@.", why], alert); return gRBNLast; }
    // write a .fcpxmld bundle: Info.fcpxml + the export's Contents/ (object-tracking data etc., referenced by relative locators)
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *p2 = [NSTemporaryDirectory() stringByAppendingPathComponent:@"rolebus-native.fcpxmld"];
    [fm removeItemAtPath:p2 error:nil]; [fm createDirectoryAtPath:p2 withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *srcContents = [p1 stringByAppendingPathComponent:@"Contents"];
    if ([fm fileExistsAtPath:srcContents]) [fm copyItemAtPath:srcContents toPath:[p2 stringByAppendingPathComponent:@"Contents"] error:nil];
    if (![[nd XMLDataWithOptions:NSXMLNodePrettyPrint] writeToFile:[p2 stringByAppendingPathComponent:@"Info.fcpxml"] atomically:YES]) { rbn_finish(@"Could not write the FCPXML.", alert); return gRBNLast; }
    rb_log(@"native: wrote %@ (source %@, FCPXML %@)", p2, p1, ver);
    NSString *ierr = rbn_import(p2, lib, seq);
    if (ierr) { rbn_finish([NSString stringWithFormat:@"Import failed: %@", ierr], alert); return gRBNLast; }
    NSString *summary = [notes componentsJoinedByString:@"\n"];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ rbn_verify(lib, newName, innerName, canon, count, summary, alert, 0); });
    gRBNLast = [NSString stringWithFormat:@"importing \"%@\"…", newName];
    return gRBNLast;
}

static NSString *rbn_run(BOOL alert) {
    @try {
        mc_finishTouches();
#ifdef ROLEBUS_TEST_ACCESSORS
        if ([[NSUserDefaults standardUserDefaults] boolForKey:@"RBNativeXML"]) return rbn_runXML(alert);
#endif
        return rbn2_run(alert);
    } @catch (NSException *e) {
        rbn_finish([NSString stringWithFormat:@"Conversion stopped (%@).", e.reason], alert);
        return gRBNLast;
    }
}
static void rbn_menuAction(void) {
    id root = rbm_root();
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gEnabled && root && root == rbm_root() && !rb_idleHere()) rbn_run(YES);
    });
}
static NSString *rbn_c_convert(id s, SEL c) { __block NSString *r; if ([NSThread isMainThread]) r = rbn_run(NO); else dispatch_sync(dispatch_get_main_queue(), ^{ r = rbn_run(NO); }); return r; }
static NSString *rbn_c_last(id s, SEL c) { return gRBNLast; }
static NSString *rbn_c_exportTest(id s, SEL c, NSString *path, NSNumber *version) {
    __block NSString *r;
    void (^b)(void) = ^{ NSString *err = nil; BOOL ok = rbn_export(activeSequence(), path, version.longLongValue, &err); NSXMLDocument *d = ok ? [[NSXMLDocument alloc] initWithData:[NSData dataWithContentsOfFile:path] options:0 error:nil] : nil; r = ok ? [NSString stringWithFormat:@"ok version=%@", rbn_attr(d.rootElement, @"version")] : err; };
    if ([NSThread isMainThread]) b(); else dispatch_sync(dispatch_get_main_queue(), b);
    return r;
}
static NSString *rbn_c_transformFile(id s, SEL c, NSString *path) {
    NSXMLDocument *doc = [[NSXMLDocument alloc] initWithData:[NSData dataWithContentsOfFile:path] options:NSXMLNodePreserveAll error:nil];
    if (!doc) return @"cannot read";
    NSXMLDocument *nd = nil; NSString *canon = nil, *inner = nil; int count = 0; NSMutableArray *notes = [NSMutableArray array];
    NSString *why = rbn_transform(doc, @"Test", &nd, &canon, &count, notes, &inner);
    if (why) return why;
    NSString *out = [path stringByAppendingString:@".native.fcpxml"];
    [[nd XMLDataWithOptions:NSXMLNodePrettyPrint] writeToFile:out atomically:YES];
    return [NSString stringWithFormat:@"%@ -> %@ (%d elements)", [notes componentsJoinedByString:@"; "], out, count];
}
static NSString *rbn_c_projects(id s, SEL c) {
    NSMutableString *o = [NSMutableString string]; id lib = msg0(activeSequence(), "library");
    for (id ev in msg0(lib, "events")) for (id pr in msg0(ev, "projects")) [o appendFormat:@"%@ | %@ | %@ | %@\n", str(msg0(ev, "displayName")), str(msg0(pr, "displayName")), str(msg0(msg0(pr, "sequence"), "displayName")), NSStringFromClass([pr class])];
    return o;
}
static NSString *rbn_c_probe(id s, SEL c, NSString *name) {
    NSMutableString *o = [NSMutableString string];
    @try {
        id lib = msg0(activeSequence(), "library"); id pr = rbn_findProject(lib, name); id seq = msg0(pr, "sequence"), root = msg0(seq, "primaryObject");
        NSArray *sp = msg0(root, "containedItems"); [o appendFormat:@"seq %@ respondsRename=%d spine %@\n", seq, [seq respondsToSelector:SEL_("actionRenameBinObject:error:")], [sp valueForKey:@"className"]];
        id cmp = sp.firstObject; id map = msg0(cmp, "audioComponentsLayoutMap");
        [o appendFormat:@"cmp %@ anchored %@\nmap %@ mode %lld keys %@\n", cmp, [msg0(cmp, "anchoredItems") valueForKey:@"displayName"], map, map ? ((long long(*)(id,SEL))objc_msgSend)(map, SEL_("layoutMode")) : -1, msg0(map, "allKeys")];
        id pl = msg0(map, "primaryLayout"); [o appendFormat:@"primaryLayout %@ items %@\n", pl, msg0(pl, "layoutItems")];
        NSString *k = rbn2_primaryKey(); id l2 = rbn2_send(map, "audioComponentsLayoutForKey:", k); [o appendFormat:@"key %@ layout %@ items %@\n", k, l2, msg0(l2, "layoutItems")];
        for (int depth = 0; depth < 2 && cmp; depth++) {
            id mp = msg0(cmp, "audioComponentsLayoutMap"); NSString *k = rbn2_primaryKey();
            [o appendFormat:@"== %@ '%@' mode %lld clipfx level %.3f fx %lu\n", NSStringFromClass([cmp class]), str(msg0(cmp, "displayName")), ((long long(*)(id,SEL))objc_msgSend)(mp, SEL_("layoutMode")), stackVolume(msg0(cmp, "localAudioEffects")), (unsigned long)[msg0(msg0(cmp, "localAudioEffects"), "effects") count]];
            for (id it in rbn2_items(mp)) {
                id st1 = ((id(*)(id,SEL,id,id))objc_msgSend)(mp, SEL_("effectStackForKey:layoutItemKey:"), k, it);
                id cs = ((id(*)(id,SEL,id,id))objc_msgSend)(mp, SEL_("audioComponentSourceForKey:layoutItemKey:"), k, it);
                id st2 = [cs respondsToSelector:SEL_("audioEffectsForIdentifier:")] ? ((id(*)(id,SEL,id))objc_msgSend)(cs, SEL_("audioEffectsForIdentifier:"), nil) : nil;
                [o appendFormat:@"  item %@ (%@) item.effectStack %p lvl %.3f | map stack %p lvl %.3f | compsrc %@ stack %p lvl %.3f\n", rbn2_itemUID(it), NSStringFromClass([it class]), msg0(it, "effectStack"), stackVolume(msg0(it, "effectStack")), st1, stackVolume(st1), NSStringFromClass([cs class]), st2, stackVolume(st2)];
            }
            id in2 = rbn2_innerSeq(cmp); cmp = [msg0(msg0(in2, "primaryObject"), "containedItems") firstObject];
            if (![cmp isKindOfClass:objc_getClass("FFAnchoredClip")]) cmp = nil;
        }
        [o appendFormat:@"activeRoles %@\n", msg0(map, "activeRoles")];
        id inner = rbn2_innerSeq(cmp); id ir = msg0(inner, "primaryObject"); [o appendFormat:@"inner %@ spine %@ roles %@\n", inner, [msg0(ir, "containedItems") valueForKey:@"displayName"], [msg0(ir, "roles") valueForKey:@"name"]];
    } @catch (NSException *e) { [o appendFormat:@"EXC %@", e.reason]; }
    return o;
}
static NSString *rbn_c_markNative(id s, SEL c) {
    id seq = activeSequence(), root = msg0(seq, "primaryObject"); NSString *sf = rbdup_storeFile(seq);
    if (!seq || !sf) return @"no project";
    NSDictionary *marker = @{ @"id": sf, @"project": str(msg0(seq, "displayName")) ?: @"", @"native": @YES, @"busses": @{} };
    if (!rb_publishStore(sf, marker, [NSDictionary dictionaryWithContentsOfFile:sf])) return @"could not save native marker";
    @synchronized (gStore) { [gStore removeObjectForKey:sf]; } rbNativeForget(sf); gRBGen++;
    NSArray *mix = [findBusClips(root) valueForKey:@"clip"]; BOOL ok = YES; NSError *e = nil;
    if (mix.count) ok = rb_removeClips(seq, root, mix);
    return [NSString stringWithFormat:@"marked native %@, removed %lu mix clip(s) ok=%d err=%@ left=%lu", sf.lastPathComponent, (unsigned long)mix.count, ok, e, (unsigned long)findBusClips(root).count];
}
static void rbn_register(Class meta) {
#ifdef ROLEBUS_TEST_ACCESSORS
    class_replaceMethod(meta, SEL_("rb_n_markNative"), (IMP)rbn_c_markNative, "@@:");
    class_replaceMethod(meta, SEL_("rb_n_probe:"), (IMP)rbn_c_probe, "@@:@");
    class_replaceMethod(meta, SEL_("rb_n_projects"), (IMP)rbn_c_projects, "@@:");
    class_replaceMethod(meta, SEL_("rb_n_convert"), (IMP)rbn_c_convert, "@@:");
    class_replaceMethod(meta, SEL_("rb_n_last"), (IMP)rbn_c_last, "@@:");
    class_replaceMethod(meta, SEL_("rb_n_exportTest:version:"), (IMP)rbn_c_exportTest, "@@:@@");
    class_replaceMethod(meta, SEL_("rb_n_transformFile:"), (IMP)rbn_c_transformFile, "@@:@");
#else
    (void)meta;
#endif
}
