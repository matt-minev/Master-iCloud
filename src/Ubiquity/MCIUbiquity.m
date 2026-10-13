#import "MCIUbiquity.h"
#import "MCIUbiquityInternal.h"
#import "MCICommon.h"

#pragma mark - Container layout

NSURL *MCIUbiquityRootURL(void) {
    static NSURL *root;
    static dispatch_once_t once;
    // Not created here: read-only checks on arbitrary URLs must not leave directories behind in apps that never use iCloud.
    dispatch_once(&once, ^{ root = MCISubdirectoryURL(@"Ubiquity", NO); });
    return root;
}

static NSString *MCINormalizedPath(NSString *path) {
    // Callers hand us URLs built with and without symlink resolution; "/private/var/x" and "/var/x" are the same place.
    if ([path containsString:@"/."]) path = [path stringByStandardizingPath];
    if ([path hasPrefix:@"/private/var/"] || [path hasPrefix:@"/private/tmp/"]) path = [path substringFromIndex:8];
    while (path.length > 1 && [path hasSuffix:@"/"]) path = [path substringToIndex:path.length - 1];
    return path;
}

NSString *MCIUbiquityRelativePath(NSString *path) {
    static NSString *rootPath;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ rootPath = MCINormalizedPath(MCIUbiquityRootURL().path); });
    path = MCINormalizedPath(path);
    if (![path hasPrefix:rootPath]) return nil;
    if (path.length == rootPath.length) return @"";
    if ([path characterAtIndex:rootPath.length] != '/') return nil;
    return [path substringFromIndex:rootPath.length + 1];
}

BOOL MCIUbiquityURLIsInsideContainer(NSURL *url) {
    if (!url.isFileURL) return NO;
    NSString *relative = MCIUbiquityRelativePath(url.path);
    return relative.length > 0;
}

/// Directory name of a container. Identifiers are escaped, which can push a long one past the 255 bytes a
/// file name may have; those keep their start for readability plus a hash for uniqueness.
static NSString *MCIContainerDirectoryName(NSString *identifier) {
    NSString *escaped = MCIEscapedPathComponent(identifier);
    if (escaped.length <= 200) return escaped;
    uint64_t hash = 1469598103934665603ULL;
    for (NSUInteger i = 0; i < identifier.length; i++) hash = (hash ^ [identifier characterAtIndex:i]) * 1099511628211ULL;
    return [NSString stringWithFormat:@"%@~%016llx", [escaped substringToIndex:150], hash];
}

NSURL *MCIUbiquityContainerURL(NSString *identifier) {
    if (identifier.length == 0) identifier = MCIDefaultContainerIdentifier();
    NSURL *container = [MCIUbiquityRootURL() URLByAppendingPathComponent:MCIContainerDirectoryName(identifier) isDirectory:YES];
    // Apps expect <container>/Documents to exist (the system creates it for containers that declare it).
    NSURL *documents = [container URLByAppendingPathComponent:@"Documents" isDirectory:YES];
    NSError *error = nil;
    if (![[NSFileManager defaultManager] createDirectoryAtURL:documents withIntermediateDirectories:YES attributes:nil error:&error]) {
        MCILog(@"could not create ubiquity container %@: %@", container.path, error);
    }
    return container;
}

NSString *MCIUbiquityContainerDisplayName(void) {
    NSBundle *bundle = NSBundle.mainBundle;
    NSString *name = [bundle objectForInfoDictionaryKey:@"CFBundleDisplayName"] ?: [bundle objectForInfoDictionaryKey:@"CFBundleName"];
    return [name isKindOfClass:NSString.class] && name.length ? name : (bundle.bundleIdentifier ?: @"iCloud");
}

#pragma mark - Identity token

/// Opaque, stable "signed in" identity. Archivable because apps persist the token to notice account changes.
@interface MCIUbiquityToken : NSObject <NSSecureCoding, NSCopying>
@end

@implementation MCIUbiquityToken

+ (BOOL)supportsSecureCoding { return YES; }
- (instancetype)initWithCoder:(NSCoder *)coder { return [super init]; }
- (void)encodeWithCoder:(NSCoder *)coder { [coder encodeObject:MCILocalUserName forKey:@"identity"]; }
- (id)copyWithZone:(NSZone *)zone { return self; }
- (BOOL)isEqual:(id)object { return [object isKindOfClass:MCIUbiquityToken.class]; }
- (NSUInteger)hash { return MCILocalUserName.hash; }
- (NSString *)description { return [NSString stringWithFormat:@"<MCIUbiquityToken %@>", MCILocalUserName]; }

@end

id MCIUbiquityCurrentIdentityToken(void) {
    static MCIUbiquityToken *token;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ token = [MCIUbiquityToken new]; });
    return token;
}

#pragma mark - Errors

NSError *MCIUbiquityMissingItemError(NSURL *url) {
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    if (url) info[NSURLErrorKey] = url;
    if (url.path) info[NSFilePathErrorKey] = url.path;
    return [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileNoSuchFileError userInfo:info];
}

NSError *MCIUbiquityOutsideContainerError(NSURL *url, NSInteger cocoaCode) {
    NSString *reason = @"Path is outside of any CloudDocs app library, will never sync";
    NSMutableDictionary *underlyingInfo = [NSMutableDictionary dictionaryWithObject:reason forKey:NSLocalizedDescriptionKey];
    if (url.path) underlyingInfo[NSFilePathErrorKey] = url.path;
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    info[NSUnderlyingErrorKey] = [NSError errorWithDomain:@"BRCloudDocsErrorDomain" code:6 userInfo:underlyingInfo];
    if (url) info[NSURLErrorKey] = url;
    return [NSError errorWithDomain:NSCocoaErrorDomain code:cocoaCode userInfo:info];
}

#pragma mark - Installation

void MCIInstallUbiquityHooks(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        MCIInstallUbiquityFileManagerHooks();
        MCIInstallUbiquityURLHooks();
        MCIInstallUbiquityFileVersionHooks();
        MCIInstallUbiquityQueryHooks();
        MCILogVerbose(@"Ubiquity: hooks installed");
    });
}
