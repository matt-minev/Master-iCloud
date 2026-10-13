#import "MCICommon.h"

NSString *const MCILocalUserName = @"_mastericloud-local-user";

static BOOL MCIBoolSetting(const char *envName, NSString *plistKey) {
    const char *env = getenv(envName);
    if (env && (env[0] == '1' || env[0] == 'Y' || env[0] == 'y' || env[0] == 't' || env[0] == 'T')) return YES;
    id plistValue = [[NSBundle mainBundle] objectForInfoDictionaryKey:plistKey];
    return [plistValue respondsToSelector:@selector(boolValue)] && [plistValue boolValue];
}

BOOL MCIIsEnabled(void) {
    static BOOL enabled;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ enabled = !MCIBoolSetting("MASTERICLOUD_DISABLE", @"MasteriCloudDisabled"); });
    return enabled;
}

BOOL MCIIsVerbose(void) {
    static BOOL verbose;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ verbose = MCIBoolSetting("MASTERICLOUD_VERBOSE", @"MasteriCloudVerbose"); });
    return verbose;
}

static BOOL MCIQuiet(void) {
    static BOOL quiet;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ quiet = MCIBoolSetting("MASTERICLOUD_QUIET", @"MasteriCloudQuiet"); });
    return quiet;
}

void MCILog(NSString *format, ...) {
    if (MCIQuiet()) return;
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSLog(@"[MasteriCloud] %@", message);
}

void MCILogVerbose(NSString *format, ...) {
    if (!MCIIsVerbose()) return;
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSLog(@"[MasteriCloud:v] %@", message);
}

NSURL *MCIRootDirectoryURL(void) {
    static NSURL *root;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *override = getenv("MASTERICLOUD_ROOT");
        if (override && override[0]) {
            root = [NSURL fileURLWithPath:[NSString stringWithUTF8String:override] isDirectory:YES];
        } else {
            NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
            root = [[NSURL fileURLWithPath:documents isDirectory:YES] URLByAppendingPathComponent:@"MasteriCloud" isDirectory:YES];
        }
        NSError *error = nil;
        if (![[NSFileManager defaultManager] createDirectoryAtURL:root withIntermediateDirectories:YES attributes:nil error:&error]) {
            MCILog(@"could not create %@: %@", root.path, error);
        }
    });
    return root;
}

NSURL *MCISubdirectoryURL(NSString *name, BOOL create) {
    NSURL *url = [MCIRootDirectoryURL() URLByAppendingPathComponent:name isDirectory:YES];
    if (create) {
        [[NSFileManager defaultManager] createDirectoryAtURL:url withIntermediateDirectories:YES attributes:nil error:NULL];
    }
    return url;
}

NSString *MCIEscapedPathComponent(NSString *string) {
    if (string.length == 0) return @"%00";
    static NSCharacterSet *allowed;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        allowed = [NSCharacterSet characterSetWithCharactersInString:
                   @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_@=+,~ ()"];
    });
    NSString *escaped = [string stringByAddingPercentEncodingWithAllowedCharacters:allowed];
    // "." is not in the allowed set above, so ".", ".." and dot-files are always escaped.
    return escaped ?: @"%00";
}

NSString *MCIUnescapedPathComponent(NSString *string) {
    if ([string isEqualToString:@"%00"]) return @"";
    return string.stringByRemovingPercentEncoding ?: string;
}

NSString *MCIDefaultContainerIdentifier(void) {
    NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier] ?: @"unknown";
    return [@"iCloud." stringByAppendingString:bundleID];
}

IMP MCIReplaceInstanceMethod(Class cls, SEL sel, IMP imp, const char *typesIfMissing) {
    if (!cls) return NULL;
    Method method = class_getInstanceMethod(cls, sel);
    if (method) {
        IMP previous = method_getImplementation(method);
        class_replaceMethod(cls, sel, imp, method_getTypeEncoding(method));
        return previous;
    }
    if (typesIfMissing) class_addMethod(cls, sel, imp, typesIfMissing);
    return NULL;
}

IMP MCIReplaceClassMethod(Class cls, SEL sel, IMP imp, const char *typesIfMissing) {
    if (!cls) return NULL;
    Class meta = object_getClass(cls);
    Method method = class_getClassMethod(cls, sel);
    if (method) {
        IMP previous = method_getImplementation(method);
        class_replaceMethod(meta, sel, imp, method_getTypeEncoding(method));
        return previous;
    }
    if (typesIfMissing) class_addMethod(meta, sel, imp, typesIfMissing);
    return NULL;
}

Class MCIEnsureSubclass(Class superclass, const char *name) {
    Class existing = objc_getClass(name);
    if (existing) return existing;
    if (!superclass) return Nil;
    Class created = objc_allocateClassPair(superclass, name, 0);
    if (!created) return Nil;
    objc_registerClassPair(created);
    return created;
}

id MCIAllocRaw(Class cls) {
    return class_createInstance(cls, 0);
}
