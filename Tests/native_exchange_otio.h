// Golden positions for the real native converter. Compare rational seconds
// so canonical SMPTE denominators and equivalent media times both work.
static NSDictionary *testRT(double count, double rate) {
    return @{@"OTIO_SCHEMA": @"RationalTime.1", @"value": @(count), @"rate": @(rate)};
}

static NSDictionary *testRange(double start, double duration, double rate) {
    return @{@"OTIO_SCHEMA": @"TimeRange.1", @"start_time": testRT(start, rate),
             @"duration": testRT(duration, rate)};
}

static NSDictionary *testGap(double duration, double rate) {
    return @{@"OTIO_SCHEMA": @"Gap.1", @"source_range": testRange(0, duration, rate)};
}

static NSDictionary *testClip(NSString *file, double start, double duration, double rate) {
    NSDictionary *ref = @{@"OTIO_SCHEMA": @"ExternalReference.1", @"target_url": file,
                          @"available_range": NSNull.null};
    return @{@"OTIO_SCHEMA": @"Clip.2", @"name": file.lastPathComponent,
             @"source_range": testRange(start, duration, rate), @"active_media_reference_key": @"A",
             @"media_references": @{@"A": ref}};
}

static NSDictionary *testTrack(NSString *kind, NSArray *items) {
    return @{@"OTIO_SCHEMA": @"Track.1", @"kind": kind, @"source_range": NSNull.null, @"children": items};
}

static NSString *testTimelineJSON(NSArray *tracks) {
    NSDictionary *root = @{@"OTIO_SCHEMA": @"Timeline.1", @"name": @"A & B", @"global_start_time": NSNull.null,
                           @"tracks": @{@"OTIO_SCHEMA": @"Stack.1", @"children": tracks}};
    return [[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:root options:0 error:nil]
                                encoding:NSUTF8StringEncoding];
}

static NSXMLElement *onlyElement(NSXMLNode *parent, NSString *query) {
    NSArray *matches = [parent nodesForXPath:query error:nil];
    CHECK(matches.count == 1 && [matches.firstObject isKindOfClass:NSXMLElement.class]);
    return matches.firstObject;
}

static void checkXMLTime(NSXMLElement *node, NSString *attribute, int64_t value, int32_t scale) {
    NSString *time = [node attributeForName:attribute].stringValue;
    CHECK([time hasSuffix:@"s"]);
    NSArray *parts = [[time substringToIndex:time.length - 1] componentsSeparatedByString:@"/"];
    int64_t denominator = parts.count == 2 ? [parts[1] longLongValue] : 1;
    CHECK(parts.count <= 2 && denominator > 0 && [parts[0] longLongValue] * scale == value * denominator);
}

// Keep the document alive while a case follows absolute resource paths from
// the sequence. The returned node need not retain its parent under ARC.
static NSXMLDocument *convertedDocument;
static NSXMLElement *convertedSequence(NSArray *tracks) {
    NSString *previous = lastOTIOPath;
    NSDictionary *reply = SpliceKit_handleOTIOToFCPXML(@{@"otio_json": testTimelineJSON(tracks)});
    CHECK([reply[@"status"] isEqual:@"ok"] && !reply[@"error"]);
    CHECK(lastOTIOPath && ![previous isEqual:lastOTIOPath] &&
          ![NSFileManager.defaultManager fileExistsAtPath:lastOTIOPath]);
    NSXMLDocument *doc = convertedDocument = [[NSXMLDocument alloc] initWithXMLString:reply[@"fcpxml"]
        options:NSXMLNodeLoadExternalEntitiesNever error:nil];
    CHECK([onlyElement(doc, @"/fcpxml/event/project") attributeForName:@"name"].stringValue.length);
    return onlyElement(doc, @"/fcpxml/event/project/sequence");
}

static NSMutableDictionary *trimmedClip(NSString *file, double trim, double length, double available) {
    return [@{@"OTIO_SCHEMA": @"Clip.1", @"name": file.lastPathComponent,
              @"source_range": testRange((100 + trim) * 24, length * 24, 24),
              @"media_reference": @{@"OTIO_SCHEMA": @"ExternalReference.1", @"target_url": file,
                  @"available_range": testRange(2400, available * 24, 24)}} mutableCopy];
}

static void expectConversionError(NSArray *tracks) {
    NSUInteger projects = imports, clips = clipImports;
    NSDictionary *reply = SpliceKit_handleOTIOToFCPXML(@{@"otio_json": testTimelineJSON(tracks)});
    CHECK(reply[@"error"] && !reply[@"fcpxml"] && imports == projects && clipImports == clips);
    CHECK(![NSFileManager.defaultManager fileExistsAtPath:lastOTIOPath]);
}

static void checkTimeMaps(void) {
    for (NSNumber *scalar in @[@2, @(-2), @0, @0.5]) {
        NSMutableDictionary *clip = trimmedClip(@"/retime.mov", 2, 3, 8);
        clip[@"effects"] = @[scalar.doubleValue ?
            @{@"OTIO_SCHEMA": @"LinearTimeWarp.1", @"time_scalar": scalar} :
            @{@"OTIO_SCHEMA": @"FreezeFrame.1"}];
        NSXMLElement *sequence = convertedSequence(@[testTrack(@"Video", @[clip])]);
        NSXMLElement *in = onlyElement(sequence, @"spine/clip/timeMap/timept[1]");
        NSXMLElement *out = onlyElement(sequence, @"spine/clip/timeMap/timept[2]");
        checkXMLTime(in, @"time", 2, 1);
        checkXMLTime(out, @"time", 5, 1);
        checkXMLTime(in, @"value", scalar.doubleValue < 0 ? 8 : 2, 1);
        checkXMLTime(out, @"value", scalar.doubleValue > 0 ? 4 + 6 * scalar.doubleValue : 4, 2);
        checkXMLTime(sequence, @"duration", 3, 1);
        checkXMLTime(onlyElement(sequence, @"spine/clip/video"), @"duration", fabs(scalar.doubleValue) == 2 ? 6 : 3, 1);
    }
    for (NSArray *args in @[@[@0,@1,@1,@2], @[@0,@5,@10,@3], @[@2,@3,@7,@2], @[@2,@3,@7,@(-2)],
                            @[@2,@3,@8,@0], @[@2,@3,@8,@YES], @[@2,@3,@8,@"2"]]) {
        NSMutableDictionary *clip = trimmedClip(@"/retime.mov", [args[0] doubleValue],
                                                  [args[1] doubleValue], [args[2] doubleValue]);
        clip[@"effects"] = @[@{@"OTIO_SCHEMA": @"LinearTimeWarp.1", @"time_scalar": args[3]}];
        expectConversionError(@[testTrack(@"Video", @[clip])]);
    }
    NSMutableDictionary *clip = trimmedClip(@"/retime.mov", 2, 3, 8);
    NSString *valid = @"<timeMap><timept time='2s' value='2s' interp='linear'/>"
                       "<timept time='5s' value='8s' interp='linear'/></timeMap>";
    for (NSString *raw in @[valid, [valid stringByReplacingOccurrencesOfString:@"8s" withString:@"9s"],
                            [valid stringByReplacingOccurrencesOfString:@"5s" withString:@"4s"],
                            [valid stringByReplacingOccurrencesOfString:@"linear" withString:@"smooth2"],
                            [valid stringByReplacingOccurrencesOfString:@"2s" withString:@"0s"]]) {
        NSDictionary *effect = @{@"OTIO_SCHEMA": @"TimeEffect.1", @"metadata": @{@"fcpx": @{@"time_map": @[raw]}}};
        clip[@"effects"] = @[effect];
        if ([raw isEqual:valid]) {
            NSXMLElement *sequence = convertedSequence(@[testTrack(@"Video", @[clip])]);
            checkXMLTime(onlyElement(sequence, @"spine/clip/timeMap/timept[2]"), @"value", 8, 1);
            clip[@"effects"] = @[effect, effect];
        }
        expectConversionError(@[testTrack(@"Video", @[clip])]);
    }
    puts("PASS trimmed forward, reverse, freeze and preserved maps stay within the referenced occurrence");
}

static void checkReferencedMedia(void) {
    for (NSString *old in @[@"file:///takes/Camera%20A.mov", @"file:///takes/Camera%20B.mov"]) {
        NSDictionary *meta = @{@"asset": @{@"attrs": @{@"uid": @"oldUID", @"audioChannels": @"4"},
            @"media_reps": @[@{@"kind": @"original-media", @"src": old, @"sig": @"oldSig"}]}};
        NSDictionary *ref = @{@"OTIO_SCHEMA": @"ExternalReference.1", @"target_url": @"/takes/Camera B.mov",
                              @"metadata": @{@"fcpx": meta}};
        NSDictionary *clip = @{@"OTIO_SCHEMA": @"Clip.2", @"source_range": testRange(0, 24, 24),
            @"active_media_reference_key": @"B", @"media_references": @{@"B": ref}};
        NSXMLElement *sequence = convertedSequence(@[testTrack(@"Video", @[clip])]);
        NSXMLElement *asset = onlyElement(sequence, @"/fcpxml/resources/asset");
        NSXMLElement *rep = onlyElement(asset, @"media-rep");
        NSString *active = @"file:///takes/Camera%20B.mov";
        CHECK([[rep attributeForName:@"src"].stringValue isEqual:active]);
        BOOL same = [old isEqual:active];
        CHECK(([asset attributeForName:@"uid"] != nil) == same);
        CHECK(([asset attributeForName:@"audioChannels"] != nil) == same);
        CHECK(([rep attributeForName:@"sig"] != nil) == same);
    }
    NSDictionary *(^filter)(NSString *, NSString *, NSString *) = ^NSDictionary *(NSString *kind, NSString *ref, NSString *uid) {
        return @{@"OTIO_SCHEMA": @"Effect.1", @"name": @"FX", @"effect_name": @"",
            @"metadata": @{@"fcpx": @{@"element": kind, @"ref": ref, @"resource": @{@"uid": uid},
                                       @"params": @{@"mix": @"0.5"}}}};
    };
    NSDictionary *first = testClip(@"/repeat.mov", 0, 24, 24);
    NSMutableDictionary *second = [first mutableCopy], *third = [first mutableCopy];
    second[@"effects"] = @[filter(@"filter-video", @"r2", @"Picture One"), filter(@"filter-audio", @"r99", @"Sound")];
    third[@"effects"] = @[filter(@"filter-video", @"r2", @"Picture Two"), filter(@"filter-audio", @"r99", @"Sound")];
    NSXMLElement *sequence = convertedSequence(@[testTrack(@"Video", @[first, second, third])]);
    CHECK([sequence nodesForXPath:@"/fcpxml/resources/asset" error:nil].count == 1);
    CHECK([sequence nodesForXPath:@"/fcpxml/resources/effect[@name='FX']" error:nil].count == 3);
    CHECK([sequence nodesForXPath:@"spine/clip[1]/video/*" error:nil].count == 0);
    for (NSUInteger i = 2; i <= 3; i++) {
        for (NSString *type in @[@"filter-video", @"filter-audio"]) {
            NSXMLElement *applied = onlyElement(sequence, [NSString stringWithFormat:@"spine/clip[%lu]/video/%@", (unsigned long)i, type]);
            CHECK([[onlyElement(applied, @"param") attributeForName:@"value"].stringValue isEqual:@"0.5"]);
            NSString *key = [applied attributeForName:@"ref"].stringValue;
            NSXMLElement *effect = onlyElement(sequence, [NSString stringWithFormat:@"/fcpxml/resources/effect[@id='%@']", key]);
            NSString *uid = [type isEqual:@"filter-audio"] ? @"Sound" : (i == 2 ? @"Picture One" : @"Picture Two");
            CHECK([[effect attributeForName:@"uid"].stringValue isEqual:uid]);
        }
    }
    second[@"effects"] = @[filter(@"filter-video", @"r2", @"")];
    expectConversionError(@[testTrack(@"Video", @[first, second])]);
    puts("PASS active relinks and repeated video and audio filters keep their own resources");
}

static void checkEffectOccurrences(void) {
    // All these names refer to the same filter on different cuts. Neither
    // bypass nor the media domain may leak from one occurrence to the next.
    NSArray *aliases = @[@{@"element": @"audio"}, @{@"type": @"audio"},
        @{@"element": @"filter-audio", @"type": @"audio"},
        @{@"effect": @{@"element": @"audio"}}, @{@"effect": @{@"type": @"filter-audio"}},
        @{@"element": @"video"}, @{@"type": @"filter-video"}];
    for (NSDictionary *alias in aliases) {
        BOOL audio = ![alias[@"element"] isEqual:@"video"] && ![alias[@"type"] isEqual:@"filter-video"];
        NSString *uid = audio ? @"Sound" : @"Picture";
        NSMutableDictionary *meta = [alias mutableCopy];
        meta[@"resource"] = @{@"uid": uid};
        NSMutableDictionary *(^cut)(NSNumber *, NSDictionary *) = ^NSMutableDictionary *(NSNumber *enabled, NSDictionary *fields) {
            NSMutableDictionary *clip = [testClip(@"/repeat.mov", 0, 24, 24) mutableCopy];
            clip[@"effects"] = @[@{@"OTIO_SCHEMA": @"Effect.1", @"name": @"FX", @"enabled": enabled,
                                   @"metadata": @{@"fcpx": [fields copy]}}];
            return clip;
        };
        NSDictionary *active = cut(@YES, meta), *off = cut(@NO, meta);
        meta[@"attrs"] = @{@"enabled": @"0"};
        NSArray *cuts = @[active, off, cut(@YES, meta), cut(@NO, meta)];
        NSXMLElement *sequence = convertedSequence(@[testTrack(@"Video", cuts)]);
        NSXMLElement *resource = onlyElement(sequence, @"/fcpxml/resources/effect[@name='FX']");
        CHECK([[resource attributeForName:@"uid"].stringValue isEqual:uid]);
        NSArray *nodes = [sequence nodesForXPath:@"spine/clip/video/*" error:nil];
        CHECK(nodes.count == cuts.count);
        for (NSUInteger i = 0; i < nodes.count; i++) {
            NSXMLElement *filter = nodes[i];
            CHECK([filter.name isEqual:(audio ? @"filter-audio" : @"filter-video")]);
            CHECK([[filter attributeForName:@"ref"].stringValue isEqual:[resource attributeForName:@"id"].stringValue]);
            NSString *enabled = [filter attributeForName:@"enabled"].stringValue;
            CHECK(i ? [enabled isEqual:@"0"] : !enabled);
        }
    }
    NSMutableDictionary *clip = trimmedClip(@"/repeat.mov", 2, 3, 8);
    for (NSDictionary *conflict in @[@{@"element": @"audio", @"type": @"video"},
            @{@"type": @"video", @"effect": @{@"element": @"filter-audio"}},
            @{@"element": @"other"}, @{@"element": @"video", @"attrs": @{@"enabled": @"unknown"}}]) {
        NSMutableDictionary *meta = [conflict mutableCopy];
        meta[@"uid"] = @"Sound";
        clip[@"effects"] = @[@{@"OTIO_SCHEMA": @"Effect.1", @"name": @"FX", @"metadata": @{@"fcpx": meta}}];
        expectConversionError(@[testTrack(@"Video", @[clip])]);
    }
    puts("PASS short, full and nested filter aliases retain domain, UID and per-cut bypass or reject conflicts");

    for (NSDictionary *disabled in @[@{@"OTIO_SCHEMA": @"LinearTimeWarp.1", @"time_scalar": @2, @"enabled": @NO},
            @{@"OTIO_SCHEMA": @"FreezeFrame.1", @"enabled": @NO},
            @{@"OTIO_SCHEMA": @"TimeEffect.1", @"metadata": @{@"fcpx": @{@"attrs": @{@"enabled": @"0"},
                @"time_map": @"<timeMap><timept time='2s' value='2s'/><timept time='5s' value='8s'/></timeMap>"}}}]) {
        clip[@"effects"] = @[disabled];
        NSDictionary *normal = [clip copy];
        clip[@"effects"] = @[@{@"OTIO_SCHEMA": @"LinearTimeWarp.1", @"time_scalar": @2, @"enabled": @YES}];
        NSXMLElement *sequence = convertedSequence(@[testTrack(@"Video", @[normal, clip])]);
        CHECK(![sequence nodesForXPath:@"spine/clip[1]/timeMap" error:nil].count);
        checkXMLTime(onlyElement(sequence, @"spine/clip[1]/video"), @"duration", 3, 1);
        checkXMLTime(onlyElement(sequence, @"spine/clip[2]/timeMap/timept[2]"), @"value", 8, 1);
        checkXMLTime(onlyElement(sequence, @"spine/clip[2]/video"), @"duration", 6, 1);
    }
    puts("PASS disabled linear, freeze and preserved maps leave the source span unchanged");
}

static void checkContainerMarkers(void) {
    NSDictionary *note = @{@"name": @"Review", @"marked_range": testRange(12, 1, 24)};
    NSMutableDictionary *track = [testTrack(@"Video", @[testClip(@"/cut.mov", 0, 24, 24)]) mutableCopy];
    NSMutableDictionary *stack = [@{@"OTIO_SCHEMA": @"Stack.1", @"children": @[track]} mutableCopy];
    NSDictionary *root = @{@"OTIO_SCHEMA": @"Timeline.1", @"name": @"Notes", @"tracks": stack,
                           @"global_start_time": testRT(86400, 24)};
    NSUInteger projects = imports, clips = clipImports;
    for (NSString *owner in @[@"Track", @"Stack", @"both", @"empty"]) {
        track[@"markers"] = [@[@"Track", @"both"] containsObject:owner] ? @[note] : @[];
        stack[@"markers"] = [@[@"Stack", @"both"] containsObject:owner] ? @[note] : @[];
        NSData *data = [NSJSONSerialization dataWithJSONObject:root options:0 error:nil];
        NSString *json = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        NSDictionary *reply = SpliceKit_handleOTIOToFCPXML(@{@"otio_json": json});
        if ([owner isEqual:@"empty"]) {
            CHECK([reply[@"status"] isEqual:@"ok"]);
            NSXMLDocument *doc = [[NSXMLDocument alloc] initWithXMLString:reply[@"fcpxml"]
                options:NSXMLNodeLoadExternalEntitiesNever error:nil];
            checkXMLTime(onlyElement(doc, @"//sequence"), @"tcStart", 3600, 1);
        } else {
            CHECK([reply[@"error"] containsString:@"markers"] && !reply[@"fcpxml"]);
        }
        CHECK(projects == imports && clips == clipImports && ![NSFileManager.defaultManager fileExistsAtPath:lastOTIOPath]);
    }
    puts("PASS nonzero-origin Track and Stack notes cannot silently disappear during conversion");
}

static void checkConnectedMarkers(void) {
    NSMutableDictionary *sound = trimmedClip(@"/Score.wav", 2, 1, 10);
    NSMutableDictionary *picture = trimmedClip(@"/detail.mov", 2, 1, 10);
    NSDictionary *note = @{@"name": @"Cue & go", @"color": @"RED", @"marked_range": testRange(2460, 1, 24)};
    NSDictionary *chapter = @{@"name": @"Chapter", @"marked_range": testRange(2454, 2, 24),
        @"metadata": @{@"fcpx": @{@"marker_type": @"chapter-marker", @"posterOffset": @"1/24s"}}};
    NSDictionary *unmarked = [sound copy];
    sound[@"markers"] = @[note];
    picture[@"markers"] = @[chapter];
    NSArray *tracks = @[testTrack(@"Video", @[testGap(48,24)]),
                        testTrack(@"Audio", @[unmarked, sound]), testTrack(@"Video", @[picture])];
    NSXMLElement *sequence = convertedSequence(tracks);
    NSXMLElement *cue = onlyElement(sequence, @"spine/gap/audio[2]/marker[@completed='0']");
    CHECK([[cue attributeForName:@"value"].stringValue isEqual:@"Cue & go"]);
    CHECK(![sequence nodesForXPath:@"spine/gap/audio[1]/marker" error:nil].count);
    checkXMLTime(cue, @"start", 5, 2);
    checkXMLTime(cue, @"duration", 1, 24);
    NSXMLElement *mark = onlyElement(sequence, @"spine/gap/asset-clip[@lane='1']/chapter-marker");
    checkXMLTime(mark, @"start", 9, 4);
    checkXMLTime(mark, @"posterOffset", 1, 24);
    sequence = convertedSequence(@[testTrack(@"Video", @[picture])]);
    checkXMLTime(onlyElement(sequence, @"spine/clip/chapter-marker"), @"start", 9, 4);
    sound[@"markers"] = @[@{@"marked_range": testRange(2400, 1, 24)}];
    expectConversionError(tracks);
    puts("PASS connected markers keep their source occurrence, type, time, duration and text");
}

static void checkMenuGenerators(void) {
    NSString *folder = testExportFolder();
    NSString *path = [folder stringByAppendingPathComponent:@"Generators.otio"];
    NSDictionary *capture = SpliceKit_captureTimelineImport(path);
    NSDictionary *video = testClip(@"/camera.mov", 0, 24, 24);
    NSDictionary *reference = @{@"OTIO_SCHEMA": @"GeneratorReference.1", @"generator_kind": @"fcpx.generator",
                                @"parameters": @{@"text_xml": @[]}};
    NSMutableDictionary *generator = [@{@"OTIO_SCHEMA": @"Clip.1", @"name": @"Intro",
        @"source_range": testRange(0, 24, 24), @"media_reference": reference,
        @"markers": @[@{@"OTIO_SCHEMA": @"Marker.2", @"name": @"Keep me", @"marked_range": testRange(6, 1, 24)}]} mutableCopy];
    NSUInteger submitted = imports, clips = clipImports;
    __block NSUInteger fallbacks = 0;
    // Model a legacy adapter which silently replaces the generator by a gap.
    // Use the real converter to produce a valid project that would be accepted.
    NSString *(^adapter)(NSString *, NSString *, NSString **) = ^NSString *(NSString *source, NSString *stage, NSString **xml) {
        fallbacks++;
        *xml = SpliceKit_handleOTIOToFCPXML(@{@"otio_json": testTimelineJSON(@[
            testTrack(@"Video", @[video, testGap(24, 24)])])})[@"fcpxml"];
        CHECK([*xml length]);
        return nil;
    };
    for (NSNumber *nested in @[@NO, @YES]) {
        if (nested.boolValue) {
            generator[@"OTIO_SCHEMA"] = @"Clip.2";
            generator[@"media_references"] = @{@"A": reference, @"B": @{@"OTIO_SCHEMA": @"ExternalReference.1"}};
            generator[@"active_media_reference_key"] = @"A";
            [generator removeObjectForKey:@"media_reference"];
        }
        NSDictionary *track = testTrack(@"Video", @[video, generator]);
        NSArray *tracks = nested.boolValue ? @[testTrack(@"Video", @[track])] : @[track];
        CHECK([testTimelineJSON(tracks) writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        NSDictionary *reply = SpliceKit_importTimelineFile(path, capture, adapter);
        CHECK([reply[@"error"] containsString:@"marker"] && !fallbacks && imports == submitted && clipImports == clips);
    }
    generator[@"markers"] = @[];
    NSArray *tracks = @[testTrack(@"Video", @[video, generator])];
    CHECK([testTimelineJSON(tracks) writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    CHECK([SpliceKit_importTimelineFile(path, capture, adapter)[@"status"] isEqual:@"accepted"]);
    NSXMLDocument *gap = [[NSXMLDocument alloc] initWithXMLString:importedXML options:0 error:nil];
    checkXMLTime(onlyElement(gap, @"//spine/gap"), @"duration", 1, 1);
    CHECK(fallbacks == 1 && imports == ++submitted);
    generator[@"media_references"] = @{@"A": @{@"OTIO_SCHEMA": @"GeneratorReference.1", @"generator_kind": @"fcpx.title"}};
    CHECK([testTimelineJSON(tracks) writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    CHECK([SpliceKit_importTimelineFile(path, capture, adapter)[@"status"] isEqual:@"accepted"]);
    NSXMLDocument *title = [[NSXMLDocument alloc] initWithXMLString:importedXML options:0 error:nil];
    checkXMLTime(onlyElement(title, @"//spine/title[@name='Intro']"), @"offset", 1, 1);
    CHECK(fallbacks == 1 && imports == ++submitted && clipImports == clips && !lastImportURL);
    CHECK([NSFileManager.defaultManager removeItemAtPath:folder error:nil]);
    puts("PASS a marked generator cannot reach a lossy menu adapter while an unmarked gap and a native title import once");
}

static void checkMenuInputSnapshot(void) {
    NSFileManager *files = NSFileManager.defaultManager;
    NSString *folder = testExportFolder();
    NSString *parent = [folder stringByAppendingPathComponent:@"Episode One"];
    NSString *selected = [parent stringByAppendingPathComponent:@"Cut A.otio"];
    NSString *camera = [parent stringByAppendingPathComponent:@"Camera Originals/Take A.mov"];
    CHECK([files createDirectoryAtPath:camera.stringByDeletingLastPathComponent
          withIntermediateDirectories:YES attributes:nil error:nil]);
    CHECK([@"footage" writeToFile:camera atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    NSDictionary *media = existingOutput(camera);
    NSDictionary *capture = SpliceKit_captureTimelineImport(selected);
    NSUInteger submitted = imports, clips = clipImports;
    for (NSNumber *legacyFile in @[@NO, @YES]) {
        NSString *target = legacyFile.boolValue ? @"Camera%20Originals/Take%20A.mov" : @"Camera Originals/Take A.mov";
        NSDictionary *shot = testClip(target, 0, 24, 24);
        NSMutableDictionary *generator = [@{@"OTIO_SCHEMA": @"Clip.1", @"source_range": testRange(0, 24, 24),
            @"media_reference": @{@"OTIO_SCHEMA": @"GeneratorReference.1", @"generator_kind": @"color"}} mutableCopy];
        NSString *clean = [NSString stringWithFormat:@" \n%@\n", testTimelineJSON(@[testTrack(@"Video", @[shot, generator])])];
        generator[@"markers"] = @[@{@"name": @"Keep my edit", @"marked_range": testRange(6, 1, 24)}];
        generator[@"source_range"] = testRange(0, 48, 24);
        NSString *changed = testTimelineJSON(@[testTrack(@"Video", @[testClip(@"Other.mov", 0, 24, 24), generator])]);
        CHECK([clean writeToFile:selected atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        NSDictionary *initial = existingOutput(selected);
        __block NSString *input = nil, *output = nil;
        __block NSDictionary *newEdit = nil;
        __block NSUInteger calls = 0;
        NSDictionary *reply = SpliceKit_importTimelineFile(selected, capture,
            ^NSString *(NSString *source, NSString *destination, NSString **xml) {
                calls++;
                input = source;
                output = destination;
                // Save between the native refusal and the positional reader's actual open.
                CHECK([changed writeToFile:selected atomically:legacyFile.boolValue encoding:NSUTF8StringEncoding error:nil]);
                newEdit = existingOutput(selected);
                NSData *actual = [NSData dataWithContentsOfFile:source];
                CHECK([actual isEqual:[clean dataUsingEncoding:NSUTF8StringEncoding]]);
                CHECK(![source isEqual:selected] && [source.pathExtension isEqual:@"otio"]);
                CHECK([source.stringByDeletingLastPathComponent.stringByResolvingSymlinksInPath
                       isEqual:parent.stringByResolvingSymlinksInPath]);
                struct stat snapshot;
                CHECK(!lstat(source.fileSystemRepresentation, &snapshot) && S_ISREG(snapshot.st_mode));
                CHECK((snapshot.st_mode & 0777) == 0400 && snapshot.st_nlink == 1);
                CHECK(![initial[@"inode"] isEqual:@(snapshot.st_ino)]);
                NSDictionary *root = [NSJSONSerialization JSONObjectWithData:actual options:0 error:nil];
                NSArray *children = root[@"tracks"][@"children"][0][@"children"];
                NSString *relative = children[0][@"media_references"][@"A"][@"target_url"];
                CHECK([readExport([source.stringByDeletingLastPathComponent
                    stringByAppendingPathComponent:relative.stringByRemovingPercentEncoding]) isEqual:@"footage"]);
                // Model the legacy substitution using only what the adapter read.
                NSDictionary *gap = @{@"OTIO_SCHEMA": @"Gap.1", @"source_range": children[1][@"source_range"]};
                NSString *json = testTimelineJSON(@[testTrack(@"Video", @[children[0], gap])]);
                NSString *converted = SpliceKit_handleOTIOToFCPXML(@{@"otio_json": json})[@"fcpxml"];
                CHECK(converted.length);
                if (legacyFile.boolValue)
                    CHECK([converted writeToFile:destination atomically:YES encoding:NSUTF8StringEncoding error:nil]);
                else *xml = converted;
                return nil;
            });
        CHECK(calls == 1 && imports == ++submitted && clipImports == clips && !lastImportURL);
        CHECK([reply[@"status"] isEqual:@"accepted"] && [reply[@"destinationToken"] isEqual:capture[@"destinationToken"]]);
        NSXMLDocument *doc = [[NSXMLDocument alloc] initWithXMLString:importedXML options:0 error:nil];
        checkXMLTime(onlyElement(doc, @"//sequence"), @"duration", 2, 1);
        checkXMLTime(onlyElement(doc, @"//spine/gap"), @"duration", 1, 1);
        NSString *src = [onlyElement(doc, @"//asset/media-rep") attributeForName:@"src"].stringValue;
        CHECK([src containsString:@"%20"] && [[NSURL URLWithString:src].path.stringByResolvingSymlinksInPath
              isEqual:camera.stringByResolvingSymlinksInPath]);
        CHECK([readExport(selected) isEqual:changed] && [newEdit isEqual:existingOutput(selected)]);
        CHECK([media isEqual:existingOutput(camera)] && ![files fileExistsAtPath:input]);
        if (legacyFile.boolValue) {
            CHECK([readExport(output) containsString:target]);
            CHECK([files removeItemAtPath:output.stringByDeletingLastPathComponent error:nil]);
        } else CHECK(![files fileExistsAtPath:output.stringByDeletingLastPathComponent]);
    }
    puts("PASS positional and stdout fallback consume checked OTIO bytes across atomic and in-place saves with relative media");

    // A foreign entry at the private name may never be submitted or erased.
    CHECK([@"{}" writeToFile:selected atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    for (NSNumber *replace in @[@NO, @YES]) {
        __block NSString *privateInput = nil;
        __block NSString *unrelated = nil;
        NSDictionary *failure = SpliceKit_importTimelineFile(selected, capture,
            ^NSString *(NSString *source, NSString *destination, NSString **xml) {
                privateInput = source;
                CHECK(![source isEqual:selected] && [readExport(source) isEqual:@"{}"]);
                unrelated = [source.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"Keep me"];
                CHECK([@"untouched" writeToFile:unrelated atomically:YES encoding:NSUTF8StringEncoding error:nil]);
                *xml = projectXML;
                if (!replace.boolValue) return @"Conversion cancelled";
                NSString *replacement = [source.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"other.otio"];
                CHECK([@"independent" writeToFile:replacement atomically:NO encoding:NSUTF8StringEncoding error:nil]);
                CHECK(!rename(replacement.fileSystemRepresentation, source.fileSystemRepresentation));
                return nil;
            });
        CHECK(failure[@"error"] && imports == submitted && clipImports == clips && !lastImportURL);
        CHECK([readExport(selected) isEqual:@"{}"] && [readExport(unrelated) isEqual:@"untouched"]);
        if (replace.boolValue) CHECK([readExport(privateInput) isEqual:@"independent"]);
        else CHECK(![files fileExistsAtPath:privateInput]);
        CHECK([files removeItemAtPath:unrelated.stringByDeletingLastPathComponent error:nil]);
    }
    CHECK([files removeItemAtPath:folder error:nil]);
    puts("PASS cancelled or changed adapter inputs stop before submission and preserve competing entries");
}

static void checkFreshMenuExports(NSDictionary *capture, NSString *folder, NSString *(^writer)(NSString *, NSString *)) {
    NSFileManager *files = NSFileManager.defaultManager;
    for (NSString *name in @[@"New.otio", @"New.edl", @"New.aaf", @"New.otioz"]) {
        NSString *path = [folder stringByAppendingPathComponent:name];
        refuseExportLink = ENOTSUP;
        NSUInteger count = refusedLinks;
        NSDictionary *fresh = SpliceKit_publishAdapterExport(capture, path, nil, writer);
        refuseExportLink = 0;
        CHECK([fresh[@"status"] isEqual:@"ok"] && refusedLinks == count && !fresh[@"recoveryPath"]);
        CHECK([fresh[@"fileIdentity"] isEqual:existingOutput(path)] && [readExport(path) isEqual:@"converted"]);
        if ([name hasSuffix:@".otioz"]) {
            CHECK(SpliceKit_publishAdapterExport(capture, path, fresh[@"fileIdentity"], writer)[@"error"]);
            CHECK([fresh[@"fileIdentity"] isEqual:existingOutput(path)]);
        }
    }
    puts("PASS fresh menu OTIO, EDL, AAF and OTIOZ files publish by exclusive rename without hard links");

    NSString *path = [folder stringByAppendingPathComponent:@"Fallback.edl"];
    refuseExportExclusive = YES;
    for (NSNumber *code in @[@(ENOTSUP), @(EPERM)]) {
        refuseExportLink = code.intValue;
        NSUInteger count = refusedLinks;
        NSDictionary *failure = SpliceKit_publishAdapterExport(capture, path, nil, writer);
        CHECK([failure[@"error"] containsString:@"volume"] && refusedLinks == count + 1);
        CHECK(![files fileExistsAtPath:path]);
    }
    refuseExportLink = 0;
    NSDictionary *fallback = SpliceKit_publishAdapterExport(capture, path, nil, writer);
    CHECK([fallback[@"status"] isEqual:@"ok"] && [fallback[@"fileIdentity"] isEqual:existingOutput(path)]);
    CHECK([readExport(path) isEqual:@"converted"]);
    refuseExportExclusive = NO;
    for (NSNumber *linkOnly in @[@NO, @YES]) {
        CHECK([files removeItemAtPath:path error:nil]);
        refuseExportExclusive = linkOnly.boolValue;
        __block BOOL saved = NO;
        beforeExportRename = ^(unsigned int flags) {
            CHECK(flags == RENAME_EXCL);
            if (saved) return; // An owned stage can later be withdrawn for cleanup.
            saved = YES;
            CHECK([@"late file" writeToFile:path atomically:NO encoding:NSUTF8StringEncoding error:nil]);
        };
        CHECK(SpliceKit_publishAdapterExport(capture, path, nil, writer)[@"error"]);
        beforeExportRename = nil;
        CHECK([readExport(path) isEqual:@"late file"]);
    }
    refuseExportExclusive = NO;
    puts("PASS fresh menu saves preserve late files with either primitive and explain unsupported volumes");

    // Keep even the inode, size and recorded timestamps identical. Only the
    // digest distinguishes the competing write made after publication.
    for (NSNumber *linkOnly in @[@NO, @YES]) {
        NSString *target = [folder stringByAppendingPathComponent:linkOnly.boolValue ? @"Link.otio" : @"Rename.otio"];
        refuseExportExclusive = linkOnly.boolValue;
        dispatch_block_t edit = ^{
            CHECK(!lstat(target.fileSystemRepresentation, &fixedExportStamp));
            freezeExportClock = YES;
            CHECK([readExport(target) isEqual:@"converted"]);
            changeExportBytes(target, [@"late edit" dataUsingEncoding:NSUTF8StringEncoding], existingOutput(target));
        };
        if (linkOnly.boolValue) afterExportLink = edit;
        else afterExportRename = edit;
        NSDictionary *changed = SpliceKit_publishAdapterExport(capture, target, nil, writer);
        afterExportRename = afterExportLink = nil;
        refuseExportExclusive = freezeExportClock = NO;
        CHECK([changed[@"uncertain"] isEqual:@YES] && changed[@"error"] && !changed[@"fileIdentity"]);
        CHECK([changed[@"path"] isEqual:target] && [readExport(target) isEqual:@"late edit"]);
        if (linkOnly.boolValue) CHECK([readExport(changed[@"stagingPath"]) isEqual:@"late edit"]);
        else CHECK(!changed[@"stagingPath"]);
    }
    puts("PASS fresh menu files reject a same-inode edit after exclusive rename or link without removing it");

    NSString *bundle = [folder stringByAppendingPathComponent:@"New.otiod"];
    __block NSString *unowned = nil;
    __block BOOL failing = YES;
    NSString *(^bundleWriter)(NSString *, NSString *) = ^NSString *(NSString *source, NSString *stage) {
        CHECK([files createDirectoryAtPath:stage withIntermediateDirectories:NO attributes:nil error:nil]);
        NSString *member = [stage stringByAppendingPathComponent:@"content.otio"];
        CHECK([@"converted" writeToFile:member atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        if (!failing) return nil;
        unowned = [stage.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"another writer"];
        CHECK([@"untouched" writeToFile:unowned atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        return @"adapter stopped";
    };
    NSDictionary *failedBundle = SpliceKit_publishAdapterExport(capture, bundle, nil, bundleWriter);
    NSString *retained = failedBundle[@"stagingPath"];
    CHECK(retained.length && [failedBundle[@"error"] containsString:retained]);
    CHECK([readExport([retained stringByAppendingPathComponent:@"content.otio"]) isEqual:@"converted"]);
    CHECK([readExport(unowned) isEqual:@"untouched"] && ![files fileExistsAtPath:bundle]);
    NSDictionary *missing = SpliceKit_publishAdapterExport(capture, bundle, nil,
        ^NSString *(NSString *source, NSString *stage) { return @"cancelled"; });
    CHECK([missing[@"error"] isEqual:@"cancelled"] && !missing[@"stagingPath"]);
    failing = NO;
    CHECK([SpliceKit_publishAdapterExport(capture, bundle, nil, bundleWriter)[@"status"] isEqual:@"ok"]);
    CHECK(SpliceKit_publishAdapterExport(capture, bundle, nil, bundleWriter)[@"error"]);
    CHECK([readExport([bundle stringByAppendingPathComponent:@"content.otio"]) isEqual:@"converted"]);
    puts("PASS menu bundles remain exclusive and a failed adapter cannot erase unowned files");
    for (NSString *mode in @[@"empty", @"unrelated", @"replaced"]) {
        NSString *target = [folder stringByAppendingPathComponent:[mode stringByAppendingPathExtension:@"otiod"]];
        NSString *member = [target stringByAppendingPathComponent:@"content.otio"];
        NSString *aside = [folder stringByAppendingPathComponent:@"moved.otiod"];
        NSString *other = [target stringByAppendingPathComponent:@"other"];
        afterBundleRename = ^{
            CHECK([readExport(member) isEqual:@"converted"]);
            if ([mode isEqual:@"replaced"]) {
                CHECK([files moveItemAtPath:target toPath:aside error:nil]);
                CHECK([files createDirectoryAtPath:target withIntermediateDirectories:NO attributes:nil error:nil]);
                CHECK([@"another save" writeToFile:member atomically:NO encoding:NSUTF8StringEncoding error:nil]);
            } else {
                CHECK([files removeItemAtPath:member error:nil]);
                if ([mode isEqual:@"unrelated"])
                    CHECK([@"keep me" writeToFile:other atomically:NO encoding:NSUTF8StringEncoding error:nil]);
            }
        };
        NSDictionary *reply = SpliceKit_publishAdapterExport(capture, target, nil, bundleWriter);
        afterBundleRename = nil;
        CHECK([reply[@"uncertain"] isEqual:@YES] && [reply[@"path"] isEqual:target] && reply[@"error"]);
        CHECK([files fileExistsAtPath:target] && !reply[@"stagingPath"]);
        if ([mode isEqual:@"replaced"]) {
            CHECK([readExport(member) isEqual:@"another save"]);
            CHECK([readExport([aside stringByAppendingPathComponent:@"content.otio"]) isEqual:@"converted"]);
        } else if ([mode isEqual:@"unrelated"]) CHECK([readExport(other) isEqual:@"keep me"]);
        else CHECK(![files contentsOfDirectoryAtPath:target error:nil].count);
    }
    puts("PASS menu bundles must still own the published root and contain the staged members after rename");
}

static void checkNativeOTIO(void) {
    checkTimeMaps();
    checkReferencedMedia();
    checkEffectOccurrences();
    checkContainerMarkers();
    checkConnectedMarkers();
    checkMenuGenerators();
    checkMenuInputSnapshot();
    convertedDocument = nil;
    NSXMLElement *sequence = convertedSequence(@[testTrack(@"Video", @[testGap(24,24), testGap(30,30)])]);
    checkXMLTime(sequence, @"duration", 2, 1);
    checkXMLTime(onlyElement(sequence, @"spine/gap[2]"), @"offset", 1, 1);
    sequence = convertedSequence(@[testTrack(@"Video", @[testGap(24,24000.0/1001), testGap(30,29.97)])]);
    checkXMLTime(sequence, @"duration", 2002, 1000);
    checkXMLTime(onlyElement(sequence, @"spine/gap[2]"), @"offset", 1001, 1000);
    puts("PASS inline OTIO stages are unique and mixed-rate gaps preserve exact NTSC durations");

    NSString *movie = @"/Volumes/Media/Camera A.mov";
    NSDictionary *picture = testTrack(@"Video", @[testClip(movie, 48, 24, 24), testClip(movie, 90, 30, 30)]);
    NSDictionary *sound = testTrack(@"Audio", @[testClip(movie, 6, 24, 24), testClip(movie, 45, 30, 30)]);
    NSDictionary *score = testTrack(@"Audio", @[testGap(24000,48000), testClip(@"/Score.wav", 4801, 96000, 48000)]);
    NSDictionary *broll = testTrack(@"Video", @[testGap(30,30), testClip(@"/B.mov", 50, 25, 25)]);
    sequence = convertedSequence(@[sound, picture, score, broll]);
    checkXMLTime(sequence, @"duration", 5, 2);
    CHECK([sequence nodesForXPath:@"spine/clip" error:nil].count == 2);
    CHECK([sequence nodesForXPath:@"spine//audio" error:nil].count == 3);
    NSXMLElement *first = onlyElement(sequence, @"spine/clip[1]");
    NSXMLElement *second = onlyElement(sequence, @"spine/clip[2]");
    checkXMLTime(first, @"duration", 1, 1);
    checkXMLTime(second, @"offset", 1, 1);
    checkXMLTime(second, @"duration", 1, 1);
    checkXMLTime(onlyElement(second, @"video"), @"start", 3, 1);
    NSXMLElement *take1 = onlyElement(first, @"audio[@lane='-1']");
    NSXMLElement *take2 = onlyElement(second, @"audio[@lane='-1']");
    CHECK([[take1 attributeForName:@"ref"].stringValue isEqual:[take2 attributeForName:@"ref"].stringValue]);
    checkXMLTime(take1, @"offset", 2, 1);
    checkXMLTime(take1, @"start", 1, 4);
    checkXMLTime(take2, @"offset", 3, 1);
    checkXMLTime(take2, @"start", 3, 2);
    NSXMLElement *wav = onlyElement(first, @"audio[@lane='-2']");
    CHECK(![[wav attributeForName:@"ref"].stringValue isEqual:[take1 attributeForName:@"ref"].stringValue]);
    checkXMLTime(wav, @"offset", 5, 2);
    checkXMLTime(wav, @"start", 4801, 48000);
    checkXMLTime(wav, @"duration", 2, 1);
    checkXMLTime(onlyElement(second, @"asset-clip[@lane='1']"), @"offset", 3, 1);
    checkXMLTime(onlyElement(sequence, @"spine/gap"), @"duration", 1, 2);
    puts("PASS repeated URL, independent WAV, shifted takes, exact cut anchoring, B-roll and extended audio");

    NSDictionary *recorder = @{@"OTIO_SCHEMA": @"Clip.1", @"source_range": testRange(24120, 24, 24),
        @"media_reference": @{@"OTIO_SCHEMA": @"ExternalReference.1", @"target_url": @"/solo.wav",
                              @"available_range": testRange(24000, 240, 24)}};
    sequence = convertedSequence(@[testTrack(@"Audio", @[testGap(12,24), recorder])]);
    checkXMLTime(sequence, @"duration", 3, 2);
    checkXMLTime(onlyElement(sequence, @"spine/gap"), @"duration", 3, 2);
    NSXMLElement *solo = onlyElement(sequence, @"spine/gap/audio[@lane='-1']");
    checkXMLTime(solo, @"offset", 1, 2);
    checkXMLTime(solo, @"start", 5, 1);
    checkXMLTime(solo, @"duration", 1, 1);
    puts("PASS audio-only spine and trim relative to nonzero available range");

    NSDictionary *title = @{@"OTIO_SCHEMA": @"Clip.1", @"name": @"Title & Intro",
        @"source_range": testRange(0, 24, 24),
        @"media_reference": @{@"OTIO_SCHEMA": @"GeneratorReference.1", @"generator_kind": @"Title"}};
    sequence = convertedSequence(@[testTrack(@"Video", @[title]), testTrack(@"Audio", @[
        testGap(1, 48000), testClip(@"/preroll.wav", 0.5, 24000, 48000)])]);
    NSXMLElement *underTitle = onlyElement(sequence, @"spine/title/audio");
    checkXMLTime(underTitle, @"offset", 3600 * 48000 + 1, 48000);
    checkXMLTime(underTitle, @"start", 1, 96000);
    checkXMLTime(underTitle, @"duration", 1, 2);
    puts("PASS title anchors retain connected audio and subframe positions");

    // Reference edit: three 10s clips and two one-second dissolves centered
    // on cuts at 10s and 20s. In/out halves deliberately use different rates.
    NSDictionary *transition = @{@"OTIO_SCHEMA": @"Transition.1", @"transition_type": @"SMPTE_Dissolve",
                                  @"in_offset": testRT(15,30), @"out_offset": testRT(12,24)};
    NSArray *cut = @[testClip(@"/a.mov", 30, 300, 30), transition, testClip(@"/b.mov", 60, 300, 30),
                     transition, testClip(@"/c.mov", 90, 300, 30)];
    sequence = convertedSequence(@[testTrack(@"Video", cut)]);
    checkXMLTime(sequence, @"duration", 30, 1);
    checkXMLTime(onlyElement(sequence, @"spine/transition[1]"), @"offset", 19, 2);
    checkXMLTime(onlyElement(sequence, @"spine/transition[2]"), @"offset", 39, 2);
    checkXMLTime(onlyElement(sequence, @"spine/transition[2]"), @"duration", 1, 1);
    checkXMLTime(onlyElement(sequence, @"spine/clip[2]"), @"offset", 10, 1);
    checkXMLTime(onlyElement(sequence, @"spine/clip[2]"), @"duration", 10, 1);
    checkXMLTime(onlyElement(sequence, @"spine/clip[2]"), @"start", 2, 1);
    checkXMLTime(onlyElement(sequence, @"spine/clip[3]"), @"offset", 20, 1);
    puts("PASS two dissolves preserve 30s timeline, cut offsets and full source trims");

    NSMutableDictionary *global = [[NSJSONSerialization JSONObjectWithData:
        [testTimelineJSON(@[picture, sound]) dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil] mutableCopy];
    global[@"global_start_time"] = testRT(86400, 24);
    NSString *json = [[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:global options:0 error:nil]
                                          encoding:NSUTF8StringEncoding];
    NSString *xml = SpliceKit_handleOTIOToFCPXML(@{@"otio_json": json})[@"fcpxml"];
    CHECK(xml.length);
    NSXMLDocument *doc = [[NSXMLDocument alloc] initWithXMLString:xml options:NSXMLNodeLoadExternalEntitiesNever error:nil];
    sequence = onlyElement(doc, @"//sequence");
    checkXMLTime(sequence, @"tcStart", 3600, 1);
    checkXMLTime(onlyElement(sequence, @"spine/clip[2]"), @"offset", 3601, 1);
    checkXMLTime(onlyElement(sequence, @"spine/clip[2]/audio"), @"offset", 3, 1);
    puts("PASS project timecode is separate from source and connected offsets");

    NSUInteger before = imports, beforeClips = clipImports;
    NSString *unsupported = testTimelineJSON(@[picture, testTrack(@"Audio", @[transition])]);
    timeoutMain = YES;
    NSDictionary *preflight = SpliceKit_handleRequest(@{@"method": @"otio.toFCPXML",
        @"params": @{@"otio_json": unsupported}});
    timeoutMain = NO;
    CHECK(preflight[@"error"] && !deferredMain);
    for (NSString *json in @[unsupported, @"{}", testTimelineJSON(@[testTrack(@"Video", @[testGap(1,0)])]),
            testTimelineJSON(@[testTrack(@"Audio", @[@{@"OTIO_SCHEMA": @"Clip.2",
                                                       @"source_range": testRange(0,24,24)}])])]) {
        NSDictionary *reply = SpliceKit_handleOTIOToFCPXML(@{@"otio_json": json});
        CHECK(reply[@"error"] && !reply[@"fcpxml"] && imports == before && clipImports == beforeClips);
        CHECK(![NSFileManager.defaultManager fileExistsAtPath:lastOTIOPath]);
    }
    NSString *folder = testExportFolder();
    NSString *input = [folder stringByAppendingPathComponent:@"cut.otio"];
    __block NSUInteger fallback = 0;
    NSString *(^adapter)(NSString *, NSString *, NSString **) = ^NSString *(NSString *source, NSString *dest, NSString **xml) {
        CHECK(imports == before && clipImports == beforeClips && ![source isEqual:input]);
        CHECK([source.lastPathComponent isEqual:input.lastPathComponent] && [readExport(source) isEqual:unsupported]);
        fallback++;
        *xml = projectXML;
        return nil;
    };
    CHECK([unsupported writeToFile:input atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    CHECK([SpliceKit_importTimelineFile(input, SpliceKit_captureTimelineImport(input), adapter)[@"status"] isEqual:@"accepted"]);
    CHECK(fallback == 1 && imports == before + 1 && [importedXML isEqual:projectXML]);
    CHECK([testTimelineJSON(@[picture, sound]) writeToFile:input atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    acceptImport = NO;
    CHECK(SpliceKit_importTimelineFile(input, SpliceKit_captureTimelineImport(input), adapter)[@"error"]);
    CHECK(imports == before + 2 && clipImports == beforeClips && fallback == 1);
    acceptImport = YES;
    CHECK([NSFileManager.defaultManager removeItemAtPath:folder error:nil]);
    puts("PASS unsupported conversions fail without mutation and fallback is available only before import");

    TestTimeline *original = timeline;
    TestExportTimeline *editor = [TestExportTimeline new];
    editor.displayName = @"Edit";
    editor.duration = (SpliceKit_CMTime){1, 1, 1, 0};
    timeline = editor;
    xmlWriter = ^BOOL(NSURL *url) {
        return [projectXML writeToURL:url atomically:NO encoding:NSUTF8StringEncoding error:nil];
    };
    NSString *xmlFolder = testExportFolder();
    NSUInteger submittedXML = imports;
    for (NSString *name in @[@"Edit.xml", @"Edit.fcpxml", @"Edit.fcpxmld"]) {
        NSString *path = [xmlFolder stringByAppendingPathComponent:name];
        NSDictionary *exported = SpliceKit_handleFCPXMLExport(@{@"path": path});
        CHECK(!exported[@"error"] && [readExport(exported[@"path"]) isEqual:projectXML]);
        NSDictionary *opened = SpliceKit_importTimelineFile(path, SpliceKit_captureTimelineImport(path), adapter);
        CHECK([opened[@"status"] isEqual:@"accepted"] && [opened[@"importKind"] isEqual:@"project"]);
        CHECK(imports == ++submittedXML && [importedXML isEqual:projectXML]);
    }
    NSString *other = [xmlFolder stringByAppendingPathComponent:@"Other.XML"];
    for (NSString *body in @[@"<other/>", @"<project/>", @"<fcpxml>", @"<fcpxml><unknown/></fcpxml>"]) {
        CHECK([body writeToFile:other atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        CHECK(SpliceKit_importTimelineFile(other, SpliceKit_captureTimelineImport(other), adapter)[@"error"]);
        CHECK(imports == submittedXML && clipImports == beforeClips && !lastImportURL && fallback == 1);
    }
    xmlWriter = nil;
    timeline = original;
    CHECK([NSFileManager.defaultManager removeItemAtPath:xmlFolder error:nil]);
    puts("PASS menu opens exported xml, fcpxml and packages once and refuses unrelated XML before submission");

    NSString *saveFolder = testExportFolder();
    NSString *captured = [saveFolder stringByAppendingPathComponent:@"Source.fcpxml"];
    NSString *output = [saveFolder stringByAppendingPathComponent:@"Edit.otio"];
    CHECK([projectXML writeToFile:captured atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    NSDictionary *capture = @{@"path": captured, @"fileIdentity": SpliceKit_XMLApprovedDestination(captured)};
    __block BOOL competing = YES;
    __block NSUInteger conversions = 0;
    __block NSDictionary *winner = nil;
    NSString *(^writer)(NSString *, NSString *) = ^NSString *(NSString *source, NSString *stage) {
        CHECK([source isEqual:captured] && ![stage isEqual:output] && ![NSFileManager.defaultManager fileExistsAtPath:stage]);
        conversions++;
        CHECK([@"converted" writeToFile:stage atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        if (competing) {
            CHECK([@"new edit" writeToFile:output atomically:YES encoding:NSUTF8StringEncoding error:nil]);
            winner = SpliceKit_XMLApprovedDestination(output);
        }
        return nil;
    };
    CHECK(SpliceKit_publishAdapterExport(capture, output, nil, writer)[@"error"]);
    CHECK([readExport(output) isEqual:@"new edit"] && [winner isEqual:SpliceKit_XMLApprovedDestination(output)]);
    CHECK(SpliceKit_publishAdapterExport(capture, output, nil, writer)[@"error"] && conversions == 1);
    CHECK(SpliceKit_publishAdapterExport(capture, output, winner, writer)[@"error"] && conversions == 2);
    CHECK([readExport(output) isEqual:@"new edit"] && [winner isEqual:SpliceKit_XMLApprovedDestination(output)]);
    competing = NO;
    NSDictionary *replaced = SpliceKit_publishAdapterExport(capture, output, winner, writer);
    CHECK([replaced[@"status"] isEqual:@"ok"] && [replaced[@"fileExchangeVerified"] isEqual:@YES]);
    CHECK([readExport(replaced[@"recoveryPath"]) isEqual:@"new edit"]);
    CHECK([replaced[@"fileIdentity"] isEqual:existingOutput(output)]);
    CHECK([readExport(output) isEqual:@"converted"] && [readExport(captured) isEqual:projectXML]);
    CHECK([NSFileManager.defaultManager removeItemAtPath:output error:nil]);
    CHECK([SpliceKit_publishAdapterExport(capture, output, nil, writer)[@"status"] isEqual:@"ok"]);
    CHECK([readExport(output) isEqual:@"converted"] && conversions == 4);
    CHECK([NSFileManager.defaultManager contentsOfDirectoryAtPath:saveFolder error:nil].count == 3);
    puts("PASS adapter save panel protects competing edits and publishes fresh and approved files");

    beforeExportRename = ^(unsigned int flags) {
        CHECK(flags == RENAME_SWAP);
        CHECK([@"last save" writeToFile:output atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        winner = existingOutput(output);
    };
    NSDictionary *race = SpliceKit_publishAdapterExport(capture, output, existingOutput(output), writer);
    beforeExportRename = nil;
    NSString *displaced = checkExchangeConflict(race, output);
    CHECK([readExport(displaced) isEqual:@"last save"] && [existingOutput(displaced)[@"inode"] isEqual:winner[@"inode"]]);
    CHECK([readExport(output) isEqual:@"converted"] && [readExport(captured) isEqual:projectXML]);
    refuseExportSwap = YES;
    NSDictionary *unchanged = existingOutput(output);
    CHECK([SpliceKit_publishAdapterExport(capture, output, unchanged, writer)[@"error"] containsString:@"fresh filename"]);
    refuseExportSwap = NO;
    CHECK([existingOutput(output) isEqual:unchanged] && [readExport(displaced) isEqual:@"last save"]);
    puts("PASS a menu OTIO save between comparison and exchange remains recoverable without unsafe replacement fallback");
    checkFreshMenuExports(capture, saveFolder, writer);
    CHECK([NSFileManager.defaultManager removeItemAtPath:saveFolder error:nil]);

    NSString *importFolder = testExportFolder();
    NSString *adapterInput = [importFolder stringByAppendingPathComponent:@"unsupported.otio"];
    CHECK([unsupported writeToFile:adapterInput atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    for (NSNumber *success in @[@NO, @YES]) {
        __block NSString *late = nil;
        __block NSDictionary *identity = nil;
        NSUInteger submitted = imports;
        NSDictionary *response = SpliceKit_importTimelineFile(adapterInput, SpliceKit_captureTimelineImport(adapterInput),
            ^NSString *(NSString *source, NSString *destination, NSString **converted) {
                late = destination;
                if (success.boolValue) CHECK([projectXML writeToFile:late atomically:YES encoding:NSUTF8StringEncoding error:nil]);
                CHECK([@"independent edit" writeToFile:late atomically:YES encoding:NSUTF8StringEncoding error:nil]);
                identity = SpliceKit_XMLApprovedDestination(late);
                if (!success.boolValue) return @"conversion refused";
                *converted = projectXML;
                return nil;
            });
        CHECK([response[@"status"] isEqual:@"accepted"] == success.boolValue && imports == submitted + success.boolValue);
        CHECK(success.boolValue ? [importedXML isEqual:projectXML] : response[@"error"] != nil);
        CHECK([identity isEqual:SpliceKit_XMLApprovedDestination(late)] && [readExport(late) isEqual:@"independent edit"]);
        CHECK([NSFileManager.defaultManager removeItemAtPath:late.stringByDeletingLastPathComponent error:nil]);
    }
    __block NSString *legacyPath = nil;
    NSDictionary *legacyReply = SpliceKit_importTimelineFile(adapterInput, SpliceKit_captureTimelineImport(adapterInput),
        ^NSString *(NSString *source, NSString *destination, NSString **converted) {
            legacyPath = destination;
            CHECK([projectXML writeToFile:destination atomically:YES encoding:NSUTF8StringEncoding error:nil]);
            return nil;
        });
    CHECK([legacyReply[@"status"] isEqual:@"accepted"] && [importedXML isEqual:projectXML]);
    CHECK([readExport(legacyPath) isEqual:projectXML] && [readExport(adapterInput) isEqual:unsupported]);
    CHECK([NSFileManager.defaultManager removeItemAtPath:legacyPath.stringByDeletingLastPathComponent error:nil]);
    CHECK([NSFileManager.defaultManager removeItemAtPath:importFolder error:nil]);
    puts("PASS adapter import never removes an unowned output on failure or success");
}
