// Use the real, embedded Lua VM without installing a watcher or loading scripts.
#import "../Sources/SpliceKitLua.m"

#define CHECK(c) do { if (!(c)) { fprintf(stderr, "%s:%d failed: %s\n", __FILE__, __LINE__, #c); exit(1); } } while (0)
static NSMutableDictionary<NSString *, SpliceKitMethodHandler> *methods;
static NSDictionary *lastRequest;
void SpliceKit_log(NSString *format, ...) {}
void SpliceKit_registerPluginMethod(NSString *method, SpliceKitMethodHandler handler, NSDictionary *metadata) {
    methods[method] = handler;
}
void SpliceKit_unregisterPluginMethod(NSString *method) { [methods removeObjectForKey:method]; }
NSDictionary *SpliceKit_handleRequest(NSDictionary *request) {
    lastRequest = request;
    return @{@"result": @{@"atPlayhead": @YES}};
}

int main(void) {
    @autoreleasepool {
        void *ptr = SpliceKitLua_alloc(NULL, NULL, LUA_TSTRING, 8);
        CHECK(ptr && sLuaMemoryUsed == 8);
        CHECK(!SpliceKitLua_alloc(NULL, ptr, 8, SIZE_MAX) && sLuaMemoryUsed == 8);
        SpliceKitLua_alloc(NULL, ptr, 8, 0);
        CHECK(sLuaMemoryUsed == 0);
        puts("PASS Lua allocator accounts for first allocations and failed resizes");

        methods = [NSMutableDictionary dictionary];
        sLuaQueue = dispatch_queue_create("test.lua", DISPATCH_QUEUE_SERIAL);
        dispatch_sync(sLuaQueue, ^{ SpliceKitLua_createVM(); });
        NSDictionary *response = SpliceKitLua_execute(@"sk.rpc('inspector.set', {property='volume', "
            "atPlayhead=true, value=0.25, flag=false}).atPlayhead");
        CHECK([response[@"result"] isEqual:@"true"]);
        CHECK((__bridge CFTypeRef)lastRequest[@"params"][@"atPlayhead"] == kCFBooleanTrue &&
              (__bridge CFTypeRef)lastRequest[@"params"][@"flag"] == kCFBooleanFalse);
        CHECK([lastRequest[@"params"][@"value"] isEqual:@0.25]);
        puts("PASS Lua RPC preserves Boolean flags and linear gain");

        // Keep the 4.0.1 calling pattern, including a customized level. The
        // first timeline query must stop before the script can select or edit.
        NSString *legacy = @"local DUCK_AMOUNT = -9\nlocal pt = {volume=0}\n"
            "sk.rpc('timeline.getDetailedState', {})\nsk.timeline('addKeyframe')\n"
            "sk.rpc('inspector.set', {property='volume', value = pt.volume})";
        NSString *folder = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        NSFileManager *files = NSFileManager.defaultManager;
        CHECK([files createDirectoryAtPath:folder withIntermediateDirectories:NO attributes:nil error:nil]);
        NSString *script = [folder stringByAppendingPathComponent:@"01_My_Ducking.lua"];
        CHECK([legacy writeToFile:script atomically:NO encoding:NSUTF8StringEncoding error:nil]);
        dispatch_sync(sLuaQueue, ^{
            lua_pushstring(sLuaState, script.UTF8String);
            lua_setglobal(sLuaState, "fixturePath");
        });
        lastRequest = nil;
        CHECK([SpliceKitLua_execute(legacy)[@"error"] containsString:@"audio_ducking_4_1.lua"]);
        CHECK([SpliceKitLua_executeFile(script)[@"error"] containsString:@"audio_ducking_4_1.lua"]);
        CHECK([SpliceKitLua_execute(@"dofile(fixturePath)")[@"error"] containsString:@"audio_ducking_4_1.lua"]);
        CHECK(!lastRequest && [[NSString stringWithContentsOfFile:script encoding:NSUTF8StringEncoding error:nil] isEqual:legacy]);
        CHECK([files removeItemAtPath:folder error:nil]);
        CHECK([SpliceKitLua_execute(@"sk.rpc('inspector.set', {property='volume', value=0})")[@"ok"] boolValue]);
        CHECK([lastRequest[@"params"][@"value"] isEqual:@0] && !lastRequest[@"params"][@"atPlayhead"]);
        puts("PASS legacy ducking stops in pasted code, renamed files and dofile while deliberate silence remains available");

        // Lua strings are bytes. Half a character must not end the app.
        CHECK([SpliceKitLua_execute(@"string.char(255)")[@"result"] length] == 1);
        CHECK([SpliceKitLua_execute(@"error(string.char(255))")[@"error"] length] > 0);
        CHECK([SpliceKitLua_execute(@"return setmetatable({}, {__tostring = function() error('no') end})")[@"error"] length] > 0);
        CHECK([SpliceKitLua_execute(@"return 1, nil, 'two'")[@"result"] isEqual:@"1\tnil\ttwo"]);
        CHECK([SpliceKitLua_execute(@"sk.rpc(string.char(255), {})")[@"ok"] boolValue]);
        CHECK([SpliceKitLua_execute(@"print(('é'):sub(1,1))")[@"ok"] boolValue]);
        CHECK([SpliceKitLua_execute(@"sk.register('gain', function(p) return p.value end)")[@"ok"] boolValue]);
        SpliceKitMethodHandler handler = methods[@"gain"];
        CHECK(handler && (__bridge CFTypeRef)handler(@{@"value": @YES})[@"result"] == kCFBooleanTrue);
        CHECK([SpliceKitLua_execute(@"sk.register('odd', function() local t = {1, nested = setmetatable({}, "
            "{__len = function() error('no') end})}; t.nested.x = t.nested; return {inner = t.nested} end)")[@"ok"] boolValue]);
        CHECK([methods[@"odd"](@{})[@"inner"] isKindOfClass:NSDictionary.class]);
        CHECK([SpliceKitLua_execute(@"sk.register('twice', function() local t = {}; t.a = t; t.b = t; return t end)")[@"ok"] boolValue]);
        CHECK(methods[@"twice"](@{}).count == 2 && sTableCount <= 100200 && sTableDepth == 0);
        // Linked items share one limit, however many the outer list holds.
        CHECK([SpliceKitLua_execute(@"sk.register('linked', function() local t = {}; for i = 1, 60 do t[i] = {} end "
            "for i = 1, 60 do t[i].n = t[i % 60 + 1]; t[i].p = t[(i - 2) % 60 + 1] end return t end)")[@"ok"] boolValue]);
        CHECK(methods[@"linked"](@{}).count == 60 && sTableCount <= 100200 && sTableDepth == 0);
        CHECK([handler(@{@"value": @0.25})[@"result"] isEqual:@0.25]);
        CHECK(lua_gethook(sLuaState) == SpliceKitLua_timeoutHook);
        dispatch_sync(sLuaQueue, ^{ CHECK(handler(@{})[@"error"]); });
        puts("PASS Lua method types, timeout hook and nested dispatch guard");

        SpliceKitLua_reset();
        CHECK(!methods.count);
        CHECK([SpliceKitLua_execute(@"sk.register('gain', function() return 9 end)")[@"ok"] boolValue]);
        CHECK(handler(@{})[@"error"] && [methods[@"gain"](@{})[@"result"] isEqual:@9]);
        lua_close(sLuaState);
        CHECK(!sLuaMemoryUsed);
        puts("PASS reset invalidates old callbacks even with a reused registry slot");
    }
}
