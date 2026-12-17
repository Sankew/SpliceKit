// Shared by the bridge and independently built Editor Toolkit plugins.
// Keep this header self-contained: those dylibs don't link against SpliceKit.
#pragma once
#import <AppKit/AppKit.h>

// English commands are aliases, not translations. Resolve them in the owning
// menu only. FCP ships the English main menu in Base.lproj/MainMenu.nib and
// localized titles under Interface Builder keys in MainMenu.strings.
static inline NSDictionary *SKMenuCatalog(NSBundle *app, NSBundle *flexo, NSBundle *english) {
    NSDictionary *menus = @{
        @"": @{
            @"File": @"81", @"Edit": @"163", @"Trim": @"2601539", @"Mark": @"594",
            @"Clip": @"434", @"Modify": @"2600890", @"View": @"279", @"Window": @"19",
            @"Help": @"103",
        },
        @"File": @{
            @"New": @"2601527", @"Import": @"679", @"Export XML": @"2601242",
            @"Export Closed Captions": @"NHI-dF-G0r", @"Share": @"2601343",
            @"Close Library": @"2601443", @"Transcode Media": @"800486",
        },
        @"New": @{
            @"Project": @"350", @"Event": @"700332", @"Library": @"2601530",
            @"Compound Clip": @"700827",
        },
        @"Import": @{@"Media": @"2601365", @"XML": @"2601225", @"Closed Captions": @"wYB-48-TtY"},
        @"Edit": @{
            @"Undo": @"158", @"Redo": @"173", @"Cut": @"160", @"Copy": @"157",
            @"Paste": @"171", @"Delete": @"164", @"Select All": @"172",
            @"Deselect All": @"700593", @"Paste as Connected Clip": @"2601100",
            @"Paste Attributes": @"1601061", @"Paste Effects": @"2601359",
        },
        @"Trim": @{@"Blade": @"2601582", @"Blade All": @"2601557"},
        @"Mark": @{@"Markers": @"601", @"Set Range Start": @"596", @"Set Range End": @"597"},
        @"Markers": @{@"Add Marker": @"603", @"Delete Marker": @"700527"},
        @"Clip": @{
            @"Synchronize Clips": @"700836", @"Show Video Animation": @"800437",
            @"Show Audio Animation": @"800438",
        },
        @"Modify": @{
            @"Assign Audio Roles": @"2601254", @"Assign Video Roles": @"tZQ-2H-eBT",
            @"Assign Caption Roles": @"d9u-TQ-fla", @"Edit Roles": @"2601233",
            @"Render All": @"700661", @"Render Selection": @"700662", @"Balance Color": @"oN0-Fw-DPF",
        },
        @"View": @{
            @"Timeline Scrolling": @"idT-8p-2tT", @"Snapping": @"700594",
            @"Zoom In": @"700948", @"Zoom Out": @"700946", @"Zoom to Fit": @"700944",
            @"Show in Viewer": @"2601388", @"Playback": @"2600991",
        },
        @"Show in Viewer": @{@"Video Scopes": @"2601394"},
        @"Playback": @{
            @"Play": @"700723", @"Play Selection": @"700724",
            @"Loop Playback": @"700726",
        },
        @"Window": @{
            @"Workspaces": @"8500396", @"Background Tasks": @"309",
            @"Show in Workspace": @"8zG-yf-DDM",
        },
        @"Workspaces": @{
            @"Default": @"plu-dU-j7L", @"Organize": @"N9i-AM-1gE",
            @"Color & Effects": @"V9J-2l-sxL", @"Dual Displays": @"S4j-IQ-PlO",
        },
    };

    // Dynamic items have no MainMenu entry. Read both names from Flexo,
    // leaving user-created destinations, roles and workspaces untouched.
    NSDictionary *dynamic = @{
        @"Share": @[
            @"FFShareExportMediaDestinationName", @"FFApple Devices 720p",
            @"FFApple Devices 1080p", @"FFApple Devices 4K", @"FFShareFacebookDestinationName",
            @"FFComputerHEVC8k", @"FFSharePixelmatorDestinationName", @"FFShareAddDestinationName",
            @"FFShareImageDestinationName", @"FFShareImageSequenceDestinationName",
            @"FFShareHTTPStreamingDestinationName", @"FFShareDVDDestinationName",
            @"FFShareEMailDestinationName", @"FFShareCompressorDestinationName",
        ],
        @"Assign Audio Roles": @[@"a.dialogue", @"a.effects", @"a.music", @"a.descriptions"],
        @"Assign Video Roles": @[@"v.video", @"v.titles", @"v.adjustments"],
        @"Assign Caption Roles": @[@"v.subtitles"],
    };
    NSMutableDictionary *groups = [NSMutableDictionary dictionary];
    NSMutableDictionary *children = [NSMutableDictionary dictionary];
    for (NSString *group in menus) {
        NSMutableDictionary *aliases = [NSMutableDictionary dictionary];
        for (NSString *name in menus[group]) {
            NSString *key = [menus[group][name] stringByAppendingString:@".title"];
            NSString *title = [app localizedStringForKey:key value:name table:@"MainMenu"];
            aliases[name.lowercaseString] = title;
            if (menus[name] || dynamic[name]) {
                if (!children[group]) children[group] = [NSMutableDictionary dictionary];
                children[group][title] = name;
            }
        }
        groups[group] = aliases;
    }
    // AGENTS.md also documents the short form of View > Playback > Loop Playback.
    groups[@"Playback"][@"loop"] = groups[@"Playback"][@"loop playback"];
    for (NSString *group in dynamic) {
        NSMutableDictionary *aliases = [NSMutableDictionary dictionary];
        for (NSString *key in dynamic[group]) {
            NSString *name = [english localizedStringForKey:key value:nil table:@"FFLocalizable"];
            if (!name.length || [name isEqualToString:key]) continue;
            aliases[name.lowercaseString] = [flexo localizedStringForKey:key value:name table:@"FFLocalizable"];
        }
        groups[group] = aliases;
    }
    NSString *suffix = [flexo localizedStringForKey:@"FFShareDefaultDestinationSuffix"
                                             value:@" (default)" table:@"FFLocalizable"];
    return @{@"groups": groups, @"children": children, @"suffix": suffix ?: @" (default)"};
}

static inline NSDictionary *SKCurrentMenuCatalog(void) {
    static NSDictionary *catalog;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class sequence = NSClassFromString(@"FFAnchoredSequence");
        NSBundle *flexo = sequence ? [NSBundle bundleForClass:sequence] : nil;
        NSURL *url = [flexo URLForResource:@"en" withExtension:@"lproj"];
        catalog = SKMenuCatalog(NSBundle.mainBundle, flexo, url ? [NSBundle bundleWithURL:url] : nil);
    });
    return catalog;
}

static inline NSString *SKMenuTitle(NSString *title) {
    NSUInteger length = title.length;
    if ([title hasSuffix:@"..."]) length -= 3;
    else if ([title hasSuffix:@"…"] || [title hasSuffix:@"⋯"]) length--;
    // A space (sometimes non-breaking) precedes the ellipsis in some locales.
    if (length == title.length) return title;
    while (length && [NSCharacterSet.whitespaceCharacterSet characterIsMember:[title characterAtIndex:length - 1]]) {
        length--;
    }
    return [title substringToIndex:length];
}

// Walk the actual hierarchy. A custom submenu named "Share" outside File
// must not acquire destination aliases or default-suffix handling.
static inline NSString *SKMenuGroup(NSMenu *menu, NSMenu *root, NSDictionary *catalog) {
    if (menu == root) return @"";
    NSMenu *parent = menu.supermenu;
    if (!parent) return nil;
    NSInteger index = [parent indexOfItemWithSubmenu:menu];
    if (index < 0 || index == NSNotFound) return nil;
    NSString *title = [parent itemAtIndex:index].title;
    NSString *group = SKMenuGroup(parent, root, catalog);
    return group ? catalog[@"children"][group][title] : nil;
}

// Return a unique match at the best rank. A literal user-supplied name
// wins over an English alias. Never pick the first of several equal matches.
static inline NSMenuItem *SKResolveMenuItem(NSMenu *menu, NSString *name, NSMenu *root,
                                            NSDictionary *catalog, NSString **error) {
    NSString *wanted = [name isKindOfClass:NSString.class] ? SKMenuTitle(name) : nil;
    if (!wanted.length) {
        if (error) *error = @"Menu item name required";
        return nil;
    }
    NSString *group = root ? SKMenuGroup(menu, root, catalog) : nil;
    NSString *alias = group ? catalog[@"groups"][group][wanted.lowercaseString] : nil;
    NSString *localized = SKMenuTitle(alias);
    NSString *suffix = [group isEqualToString:@"Share"] ? catalog[@"suffix"] : nil;
    NSMenuItem *best = nil;
    NSInteger bestRank = NSIntegerMax;
    BOOL ambiguous = NO;
    for (NSMenuItem *item in menu.itemArray) {
        if (item.isSeparatorItem || !item.title.length) continue;
        NSString *title = SKMenuTitle(item.title);
        NSString *base = title;
        // Ordinary presets can have a literal "(default)" in their name.
        if (suffix.length && item.action == NSSelectorFromString(@"shareToDefaultDestination:")
            && [title hasSuffix:suffix]) {
            base = [title substringToIndex:title.length - suffix.length];
        }

        NSInteger rank;
        if ([item.title isEqualToString:name]) rank = 0;
        else if ([title isEqualToString:wanted]) rank = 1;
        else if ([title caseInsensitiveCompare:wanted] == NSOrderedSame) rank = 2;
        else if ([base caseInsensitiveCompare:wanted] == NSOrderedSame) rank = 3;
        else if (localized.length && [base caseInsensitiveCompare:localized] == NSOrderedSame) rank = 4;
        else continue;

        if (rank < bestRank) {
            bestRank = rank;
            best = item;
            ambiguous = NO;
        } else if (rank == bestRank) {
            ambiguous = YES;
        }
    }
    if (best && !ambiguous) return best;
    if (error) {
        NSMutableArray *available = [NSMutableArray array];
        for (NSMenuItem *item in menu.itemArray)
            if (!item.isSeparatorItem && item.title.length) [available addObject:item.title];
        *error = [NSString stringWithFormat:@"Menu item '%@' %@. Available: %@", name,
                  ambiguous ? @"is ambiguous" : @"not found", [available componentsJoinedByString:@", "]];
    }
    return nil;
}

static inline NSMenuItem *SKMenuItem(NSMenu *menu, NSString *name, NSString **error) {
    return SKResolveMenuItem(menu, name, NSApp.mainMenu, SKCurrentMenuCatalog(), error);
}

static inline NSInteger SKMenuIndex(NSMenu *menu, NSString *name) {
    NSMenuItem *item = SKMenuItem(menu, name, NULL);
    return item ? [menu indexOfItem:item] : -1;
}
