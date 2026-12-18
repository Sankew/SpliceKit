// Native plugin fixture. A real plugin may keep the API pointer after init.
#import "../Sources/SpliceKitPluginAPI.h"
#import <pthread.h>

void SpliceKitPlugin_init(SpliceKitPluginAPI *api) {
    uintptr_t top = (uintptr_t)pthread_get_stackaddr_np(pthread_self());
    uintptr_t bottom = top - pthread_get_stacksize_np(pthread_self());
    BOOL onStack = (uintptr_t)api >= bottom && (uintptr_t)api < top;
    api->registerMethod(@"probe", ^NSDictionary *(NSDictionary *params) {
        // Report the lifetime error without dereferencing an expired pointer.
        if (onStack) return @{@"error": @"API points into the loader stack"};
        return @{@"id": @(api->pluginId), @"path": @(api->dataPath), @"api": @(api->apiVersion)};
    }, nil);
}
