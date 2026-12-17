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
    NSString *file = [app localizedStringForKey:@"81.title" value:@"File" table:@"MainMenu"];
    NSString *share = [app localizedStringForKey:@"2601343.title" value:@"Share" table:@"MainMenu"];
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
    NSMenuItem *xml = add(f, [app localizedStringForKey:@"2601242.title" value:@"Export XML…" table:@"MainMenu"]);
    CHECK(SKResolveMenuItem(f, @"Export XML...", root, catalog, NULL) == xml);

    NSMenu *window = child(root, [app localizedStringForKey:@"19.title" value:@"Window" table:@"MainMenu"]);
    NSMenu *workspaces = child(window, [app localizedStringForKey:@"8500396.title"
                                                         value:@"Workspaces" table:@"MainMenu"]);
    NSMenuItem *workspace = add(workspaces, [app localizedStringForKey:@"plu-dU-j7L.title"
                                                                value:@"Default" table:@"MainMenu"]);
    CHECK(SKResolveMenuItem(workspaces, @"Default", root, catalog, NULL) == workspace);
    NSMenu *view = child(root, [app localizedStringForKey:@"279.title" value:@"View" table:@"MainMenu"]);
    NSMenu *viewer = child(view, [app localizedStringForKey:@"2601388.title"
                                                     value:@"Show in Viewer" table:@"MainMenu"]);
    NSMenuItem *scopes = add(viewer, [app localizedStringForKey:@"2601394.title"
                                                         value:@"Video Scopes" table:@"MainMenu"]);
    CHECK(SKResolveMenuItem(view, @"Show in Viewer", root, catalog, NULL).submenu == viewer);
    CHECK(SKResolveMenuItem(viewer, @"Video Scopes", root, catalog, NULL) == scopes);
    CHECK(SKResolveMenuItem(view, @"Video Scopes", root, catalog, NULL) == nil);
    NSMenu *playback = child(view, [app localizedStringForKey:@"2600991.title"
                                                       value:@"Playback" table:@"MainMenu"]);
    NSMenuItem *loop = add(playback, [app localizedStringForKey:@"700726.title"
                                                         value:@"Loop Playback" table:@"MainMenu"]);
    CHECK(SKResolveMenuItem(playback, @"Loop", root, catalog, NULL) == loop);
    CHECK(SKResolveMenuItem(playback, @"Loop Playback", root, catalog, NULL) == loop);
    NSMenu *modify = child(root, [app localizedStringForKey:@"2600890.title" value:@"Modify" table:@"MainMenu"]);
    NSMenu *roles = child(modify, [app localizedStringForKey:@"2601254.title"
                                                      value:@"Assign Audio Roles" table:@"MainMenu"]);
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
