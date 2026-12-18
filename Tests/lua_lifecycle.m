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

        CHECK([SpliceKitLua_execute(@"sk.register('gain', function(p) return p.value end)")[@"ok"] boolValue]);
        SpliceKitMethodHandler handler = methods[@"gain"];
        CHECK(handler && (__bridge CFTypeRef)handler(@{@"value": @YES})[@"result"] == kCFBooleanTrue);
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
