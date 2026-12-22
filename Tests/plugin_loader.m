// Exercise discovery and dlopen against a disposable Application Support tree.
#import <Foundation/Foundation.h>
static NSString *support;
#define NSSearchPathForDirectoriesInDomains(...) @[support]
#import "../Sources/SpliceKitPlugins.m"
#undef NSSearchPathForDirectoriesInDomains

#define CHECK(c) do { if (!(c)) { fprintf(stderr, "%s:%d failed: %s\n", __FILE__, __LINE__, #c); exit(1); } } while (0)
static NSMutableArray *loaded;
static SpliceKitMethodHandler probe;

void SpliceKit_registerPluginManifest(NSString *pluginId, NSDictionary *manifest) {
    CHECK(!manifest[@"_dir"]);
    [loaded addObject:pluginId];
}
void SpliceKit_registerPluginMethod(NSString *name, SpliceKitMethodHandler handler, NSDictionary *metadata) {
    probe = handler;
}
void SpliceKit_unregisterPluginMethod(NSString *name) {}
void SpliceKit_log(NSString *format, ...) {}
void SpliceKit_executeOnMainThread(dispatch_block_t block) { block(); }
void SpliceKit_executeOnMainThreadAsync(dispatch_block_t block) { block(); }
void SpliceKit_broadcastEvent(NSDictionary *event) {}
NSString *SpliceKit_storeHandle(id object) { return nil; }
id SpliceKit_resolveHandle(NSString *handle) { return nil; }
void SpliceKit_releaseHandle(NSString *handle) {}
IMP SpliceKit_swizzleMethod(Class cls, SEL selector, IMP newImpl) { return NULL; }
BOOL SpliceKit_unswizzleMethod(Class cls, SEL selector) { return NO; }
NSDictionary *SpliceKit_handleRequest(NSDictionary *request) { return @{}; }
NSDictionary *SpliceKitLua_execute(NSString *code) { return @{}; }
NSDictionary *SpliceKitLua_executeFile(NSString *path) { return @{}; }

static NSString *fixture(NSString *folder, NSDictionary *fields) {
    NSString *dir = [[support stringByAppendingPathComponent:@"SpliceKit/plugins"] stringByAppendingPathComponent:folder];
    CHECK([NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil]);
    NSMutableDictionary *manifest = [@{@"id": folder, @"version": @"1", @"name": folder,
                                       @"entry": @{@"native": @"probe.dylib"}} mutableCopy];
    [manifest addEntriesFromDictionary:fields];
    NSData *data = [NSJSONSerialization dataWithJSONObject:manifest options:0 error:nil];
    CHECK([data writeToFile:[dir stringByAppendingPathComponent:@"plugin.json"] atomically:YES]);
    return dir;
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        CHECK(argc == 2);
        support = @(argv[1]);
        loaded = [NSMutableArray array];
        NSString *folder = fixture(@"working-ü", @{@"apiVersion": @1});
        NSString *dylib = [support stringByAppendingPathComponent:@"probe.dylib"];
        CHECK([NSFileManager.defaultManager copyItemAtPath:dylib
            toPath:[folder stringByAppendingPathComponent:@"probe.dylib"] error:nil]);
        @autoreleasepool { SpliceKitPlugins_loadAll(); }
        CHECK(probe);
        NSDictionary *result = probe(@{});
        CHECK(!result[@"error"]);
        CHECK([result[@"id"] isEqual:@"working-ü"] && [result[@"api"] isEqual:@1]);
        // Directory enumeration can return decomposed Unicode on macOS.
        CHECK([[result[@"path"] precomposedStringWithCanonicalMapping]
            isEqual:[[folder stringByAppendingPathComponent:@"data"] precomposedStringWithCanonicalMapping]]);
        CHECK([NSFileManager.defaultManager fileExistsAtPath:result[@"path"]]);
        puts("PASS native plugin API after init");

        support = [support stringByAppendingPathComponent:@"second"];
        [loaded removeAllObjects];
        NSString *oldMixer = fixture(@"renamed-mixer", @{@"id": @"com.innerparakeet.rolebus",
            @"entry": @{@"native": @"RoleBus.dylib", @"lua": @"init.lua"}});
        NSString *oldBinary = [oldMixer stringByAppendingPathComponent:@"RoleBus.dylib"];
        CHECK([NSFileManager.defaultManager copyItemAtPath:dylib toPath:oldBinary error:nil]);
        fixture(@"bad-api", @{@"apiVersion": NSNull.null});
        fixture(@"bad-entry", @{@"entry": @[]});
        fixture(@"bad-path", @{@"entry": @{@"native": @1}});
        fixture(@"bad-deps", @{@"dependencies": @[@1]});
        fixture(@"missing", @{});
        NSString *dependent = fixture(@"dependent", @{@"dependencies": @[@"missing"]});
        CHECK([NSFileManager.defaultManager copyItemAtPath:dylib
            toPath:[dependent stringByAppendingPathComponent:@"probe.dylib"] error:nil]);
        NSString *good = fixture(@"valid", @{});
        CHECK([NSFileManager.defaultManager copyItemAtPath:dylib
            toPath:[good stringByAppendingPathComponent:@"probe.dylib"] error:nil]);
        SpliceKitPlugins_loadAll();
        CHECK([loaded isEqual:@[@"valid"]]);
        CHECK(![NSFileManager.defaultManager fileExistsAtPath:[oldMixer stringByAppendingPathComponent:@"data"]]);
        CHECK([NSFileManager.defaultManager fileExistsAtPath:oldBinary]);
        CHECK(SpliceKitPlugins_reloadPlugin(@"com.innerparakeet.rolebus")[@"error"]);
        puts("PASS legacy mixer skipped before loading without touching installed files");
        CHECK(![NSFileManager.defaultManager fileExistsAtPath:[dependent stringByAppendingPathComponent:@"data"]]);
        puts("PASS malformed manifests and failed dependencies");
    }
}
