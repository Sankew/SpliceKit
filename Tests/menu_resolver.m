// Exercise the same NSMenu code as the bridge without launching Final Cut Pro.
#import "../Sources/SpliceKitMenuResolver.h"

#define CHECK(condition) do { if (!(condition)) { \
    fprintf(stderr, "menu_resolver.m:%d failed: %s\n", __LINE__, #condition); exit(1); \
} } while (0)

static NSMenuItem *add(NSMenu *menu, NSString *title) {
    return [menu addItemWithTitle:title action:NULL keyEquivalent:@""];
}

static NSMenu *child(NSMenu *parent, NSString *title) {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:title];
    add(parent, title).submenu = menu;
    return menu;
}

static void testMatching(void) {
    NSDictionary *catalog = @{
        @"groups": @{@"Share": @{@"export file": @"Local export"}},
        @"children": @{@"": @{@"Files": @"File"}, @"File": @{@"Publish": @"Share"}},
        @"suffix": @" (preferred)",
    };
    NSMenu *root = [NSMenu new];
    NSMenu *share = child(child(root, @"Files"), @"Publish");
    NSString *error = nil;
    NSMenuItem *builtIn = add(share, @"Local export (preferred)…");
    builtIn.action = NSSelectorFromString(@"shareToDefaultDestination:");
    CHECK(SKResolveMenuItem(share, @"export file...", root, catalog, NULL) == builtIn);
    CHECK(SKResolveMenuItem(share, @"Local export", root, catalog, NULL) == builtIn);
    NSMenuItem *ordinary = add(share, @"Custom (preferred)…");
    ordinary.action = NSSelectorFromString(@"shareToDestination:");
    CHECK(!SKResolveMenuItem(share, @"Custom", root, catalog, NULL));
    CHECK(SKResolveMenuItem(share, @"Custom (preferred)", root, catalog, NULL) == ordinary);
    NSMenuItem *custom = add(share, @"Export File…");
    CHECK(SKResolveMenuItem(share, @"Export File", root, catalog, NULL) == custom);
    custom.enabled = NO;
    CHECK(SKResolveMenuItem(share, @"Export File", root, catalog, NULL) == custom);
    CHECK(!custom.enabled);
    add(share, @"Export File…");
    CHECK(!SKResolveMenuItem(share, @"Export File", root, catalog, &error));
    CHECK([error containsString:@"ambiguous"] && [error containsString:@"Export File…"]);
    CHECK(!SKResolveMenuItem(share, @"Missing", root, catalog, &error));
    CHECK([error containsString:@"not found"]);
    NSMenu *other = child(child(root, @"Other"), @"Publish");
    add(other, builtIn.title);
    CHECK(!SKResolveMenuItem(other, @"Local export", root, catalog, NULL));
    CHECK(!SKResolveMenuItem(other, @"Export File", root, catalog, NULL));
    NSMenuItem *literal = add(other, @"A…B\u00a0⋯");
    CHECK(SKResolveMenuItem(other, @"a…b...", root, catalog, NULL) == literal);
    CHECK(!SKResolveMenuItem(other, @"AB", root, catalog, NULL));
    CHECK(!SKResolveMenuItem(other, @"", root, catalog, NULL));
    CHECK(SKResolveMenuItem(other, literal.title, nil, nil, NULL) == literal);
}

// Optional integration check. Read locally installed resources; never copy
// FCP's translations into the repository. Open specific .lproj directories
// because a command-line host can override a framework's preferred language.
static NSBundle *resources(NSBundle *bundle, NSString *locale) {
    NSURL *url = [bundle URLForResource:locale withExtension:@"lproj"];
    CHECK(url);
    return [NSBundle bundleWithURL:url];
}

static void testResources(NSString *path, NSString *locale) {
    NSBundle *application = [NSBundle bundleWithPath:path];
    NSBundle *framework = [NSBundle bundleWithPath:[application.privateFrameworksPath
                                                    stringByAppendingPathComponent:@"Flexo.framework"]];
    NSBundle *app = resources(application, locale);
    NSBundle *flexo = resources(framework, locale);
    NSBundle *english = resources(framework, @"en");
    CHECK(app && flexo && english);
    NSDictionary *catalog = SKMenuCatalog(app, flexo, english);
    // English titles live in Base.lproj/MainMenu.nib. Every other locale must
    // supply its own strings, even when a translation matches the English title.
    NSString *(^menuTitle)(NSString *, NSString *) = ^NSString *(NSString *key, NSString *baseTitle) {
        if ([locale isEqualToString:@"en"]) return baseTitle;
        NSString *title = [app localizedStringForKey:key value:nil table:@"MainMenu"];
        if (!title.length || [title isEqualToString:key]) {
            fprintf(stderr, "Missing %s MainMenu title for %s\n", locale.UTF8String, key.UTF8String);
            exit(1);
        }
        return title;
    };
    NSString *file = menuTitle(@"81.title", @"File");
    NSString *share = menuTitle(@"2601343.title", @"Share");
    NSString *export = [flexo localizedStringForKey:@"FFShareExportMediaDestinationName"
                                             value:nil table:@"FFLocalizable"];
    NSString *suffix = [flexo localizedStringForKey:@"FFShareDefaultDestinationSuffix"
                                             value:nil table:@"FFLocalizable"];
    if (![locale isEqualToString:@"en"]) {
        CHECK(![share isEqualToString:@"Share"]);
        CHECK(![export isEqualToString:@"Export File"]);
    }
    CHECK(![export hasPrefix:@"FFShare"] && ![suffix hasPrefix:@"FFShare"]);
    NSMenu *root = [NSMenu new];
    NSMenu *f = child(root, file);
    NSMenu *s = child(f, share);
    NSMenuItem *destination = add(s, [NSString stringWithFormat:@"%@%@…", export, suffix]);
    destination.action = NSSelectorFromString(@"shareToDefaultDestination:");
    CHECK(SKResolveMenuItem(root, @"File", root, catalog, NULL).submenu == f);
    CHECK(SKResolveMenuItem(f, @"Share", root, catalog, NULL).submenu == s);
    CHECK(SKResolveMenuItem(s, @"Export File", root, catalog, NULL) == destination);
    CHECK(SKResolveMenuItem(s, export, root, catalog, NULL) == destination);
    CHECK(SKResolveMenuItem(s, destination.title, root, catalog, NULL) == destination);
    CHECK(SKResolveMenuItem(f, @"Export XML...", root, catalog, NULL) == nil);
    NSMenuItem *xml = add(f, menuTitle(@"2601242.title", @"Export XML…"));
    CHECK(SKResolveMenuItem(f, @"Export XML...", root, catalog, NULL) == xml);

    NSMenu *window = child(root, menuTitle(@"19.title", @"Window"));
    NSMenu *workspaces = child(window, menuTitle(@"8500396.title", @"Workspaces"));
    NSMenuItem *workspace = add(workspaces, menuTitle(@"plu-dU-j7L.title", @"Default"));
    CHECK(SKResolveMenuItem(workspaces, @"Default", root, catalog, NULL) == workspace);
    NSMenu *view = child(root, menuTitle(@"279.title", @"View"));
    NSMenu *viewer = child(view, menuTitle(@"2601388.title", @"Show in Viewer"));
    NSMenuItem *scopes = add(viewer, menuTitle(@"2601394.title", @"Video Scopes"));
    CHECK(SKResolveMenuItem(view, @"Show in Viewer", root, catalog, NULL).submenu == viewer);
    CHECK(SKResolveMenuItem(viewer, @"Video Scopes", root, catalog, NULL) == scopes);
    CHECK(SKResolveMenuItem(view, @"Video Scopes", root, catalog, NULL) == nil);
    NSMenu *playback = child(view, menuTitle(@"2600991.title", @"Playback"));
    NSMenuItem *loop = add(playback, menuTitle(@"700726.title", @"Loop Playback"));
    CHECK(SKResolveMenuItem(playback, @"Loop", root, catalog, NULL) == loop);
    CHECK(SKResolveMenuItem(playback, @"Loop Playback", root, catalog, NULL) == loop);
    NSMenu *modify = child(root, menuTitle(@"2600890.title", @"Modify"));
    NSMenu *roles = child(modify, menuTitle(@"2601254.title", @"Assign Audio Roles"));
    NSMenuItem *music = add(roles, [flexo localizedStringForKey:@"a.music" value:nil table:@"FFLocalizable"]);
    CHECK(SKResolveMenuItem(roles, @"Music", root, catalog, NULL) == music);
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        testMatching();
        if (argc > 2) testResources(@(argv[1]), @(argv[2]));
    }
    return 0;
}
