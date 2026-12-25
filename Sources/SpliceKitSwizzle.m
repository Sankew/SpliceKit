//
//  SpliceKitSwizzle.m
//  Method swizzling with rollback support.
//
//  We patch a bunch of FCP methods to add features (freeze-extend transitions,
//  adjustment clip drag, pinch-to-zoom, etc). This file provides the low-level
//  swap-and-stash machinery so each feature module doesn't reinvent it.
//
//  The key idea: every swizzle saves the original IMP keyed by "ClassName.selectorName",
//  so we can restore it later if the user toggles a feature off at runtime.
//

#import "SpliceKit.h"
#import <dlfcn.h>

// One entry per class (or metaclass) and selector. Keep both implementations
// so a rollback cannot silently overwrite another plugin's later replacement.
static NSMutableDictionary<NSString *, NSArray<NSValue *> *> *sOriginalImplementations;

static NSString *swizzleKey(Class cls, SEL selector) {
    return [NSString stringWithFormat:@"%p.%@", cls, NSStringFromSelector(selector)];
}

static void ensureStorage(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sOriginalImplementations = [NSMutableDictionary dictionary];
    });
}

static IMP installSwizzle(Class cls, SEL selector, IMP newImpl) {
    NSString *key = swizzleKey(cls, selector);
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) {
        NSLog(@"[SpliceKit] Swizzle FAIL: -%@ not found on %@",
              NSStringFromSelector(selector), NSStringFromClass(cls));
        return NULL;
    }

    // Validate the current IMP resolves to a loaded Mach-O image.
    // If dladdr fails, the implementation pointer may be a trampoline, stub,
    // or point into freed memory — swizzling it would leave the method in a
    // broken state and likely crash when called.
    IMP currentImp = method_getImplementation(method);
    NSArray *installed = sOriginalImplementations[key];
    if (installed) {
        if (currentImp == newImpl && (IMP)[installed[1] pointerValue] == newImpl) {
            return (IMP)[installed[0] pointerValue];
        }
        NSLog(@"[SpliceKit] Swizzle SKIP: already replaced %@", key);
        return NULL;
    }
    if (currentImp) {
        Dl_info dlInfo;
        if (dladdr((void *)currentImp, &dlInfo) == 0) {
            NSLog(@"[SpliceKit] Swizzle SKIP: -%@ on %@ — IMP %p does not resolve to any loaded image",
                  NSStringFromSelector(selector), NSStringFromClass(cls), (void *)currentImp);
            return NULL;
        }
    }

    // class_getInstanceMethod also finds inherited methods. Editing that Method
    // would affect every sibling class. Install an override on the target only.
    IMP original = class_replaceMethod(cls, selector, newImpl, method_getTypeEncoding(method)) ?: currentImp;
    sOriginalImplementations[key] = @[[NSValue valueWithPointer:original], [NSValue valueWithPointer:newImpl]];

    NSLog(@"[SpliceKit] Swizzled: -[%@ %@]",
          NSStringFromClass(cls), NSStringFromSelector(selector));
    return original;
}

IMP SpliceKit_swizzleMethod(Class cls, SEL selector, IMP newImpl) {
    if (!cls || !selector || !newImpl) return NULL;
    ensureStorage();
    @synchronized (sOriginalImplementations) {
        return installSwizzle(cls, selector, newImpl);
    }
}

BOOL SpliceKit_unswizzleMethod(Class cls, SEL selector) {
    if (!cls || !selector) return NO;
    ensureStorage();
    @synchronized (sOriginalImplementations) {
        NSString *key = swizzleKey(cls, selector);
        NSArray *installed = sOriginalImplementations[key];
        Method method = class_getInstanceMethod(cls, selector);
        if (!installed || !method || method_getImplementation(method) != (IMP)[installed[1] pointerValue]) {
            NSLog(@"[SpliceKit] Unswizzle SKIP: no matching implementation for %@", key);
            return NO;
        }
        method_setImplementation(method, [installed[0] pointerValue]);
        [sOriginalImplementations removeObjectForKey:key];
    }

    NSLog(@"[SpliceKit] Unswizzled: -[%@ %@]",
          NSStringFromClass(cls), NSStringFromSelector(selector));
    return YES;
}

void SpliceKit_visitAppClasses(BOOL (^matches)(const char *name), void (^visit)(Class cls)) {
    unsigned int images = 0;
    const char **paths = objc_copyImageNames(&images);
    for (unsigned int i = 0; i < images; i++) {
        const char *image = paths[i];
        if (!image || !strncmp(image, "/System/", 8) || !strncmp(image, "/usr/lib/", 9)) continue;
        unsigned int count = 0;
        const char **names = objc_copyClassNamesForImage(image, &count);
        for (unsigned int j = 0; j < count; j++) {
            Class cls = matches(names[j]) ? objc_getClass(names[j]) : Nil;
            if (cls) visit(cls);
        }
        free(names);
    }
    free(paths);
    objc_enumerateClasses(OBJC_DYNAMIC_CLASSES, NULL, NULL, Nil, ^(Class cls, BOOL *stop) {
        if (matches(class_getName(cls))) visit(cls);
    });
}
