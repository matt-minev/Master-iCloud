// NSFileManager ubiquity API on top of the local container folders.
// Plain Objective-C method replacement (Logos "internal" generator); nothing here patches code.

#import <Foundation/Foundation.h>
#import "MCIUbiquity.h"
#import "MCIUbiquityInternal.h"
#import "MCIUbiquitySync.h"

/// Real iCloud reports missing items before anything else; YES when `url` exists, otherwise fills `error`.
static BOOL MCIRequireExistingItem(NSFileManager *fileManager, NSURL *url, NSError **error) {
    if ([fileManager fileExistsAtPath:url.path]) return YES;
    if (error) *error = MCIUbiquityMissingItemError(url);
    return NO;
}

%group FileManager

%hook NSFileManager

- (id)ubiquityIdentityToken {
    return MCIUbiquityCurrentIdentityToken();
}

- (NSURL *)URLForUbiquityContainerIdentifier:(NSString *)identifier {
    return MCIUbiquityContainerURL(identifier);
}

- (BOOL)isUbiquitousItemAtURL:(NSURL *)url {
    if (!MCIUbiquityURLIsInsideContainer(url)) return %orig;
    return [self fileExistsAtPath:url.path];
}

- (BOOL)setUbiquitous:(BOOL)flag itemAtURL:(NSURL *)url destinationURL:(NSURL *)destinationURL error:(NSError **)error {
    // Without the iCloud entitlement the system implementation can only misbehave, so this is never forwarded.
    if (!url.isFileURL || !destinationURL.isFileURL) {
        if (error) *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadUnsupportedSchemeError userInfo:nil];
        return NO;
    }
    if (!MCIRequireExistingItem(self, url, error)) return NO;
    // Moving into iCloud needs a destination inside a container; moving out needs a source that is inside one.
    if (flag && !MCIUbiquityURLIsInsideContainer(destinationURL)) {
        if (error) *error = MCIUbiquityOutsideContainerError(destinationURL, NSFileWriteUnknownError);
        return NO;
    }
    if (!flag && !MCIUbiquityURLIsInsideContainer(url)) {
        if (error) *error = MCIUbiquityOutsideContainerError(url, NSFileReadUnknownError);
        return NO;
    }
    if ([url.path isEqualToString:destinationURL.path]) return YES;
    NSURL *parent = [destinationURL URLByDeletingLastPathComponent];
    if (![self createDirectoryAtURL:parent withIntermediateDirectories:YES attributes:nil error:error]) return NO;
    if (![self moveItemAtURL:url toURL:destinationURL error:error]) return NO;
    MCIUbiquityForgetItem(url);
    MCIUbiquityNotifyChanged();
    return YES;
}

- (BOOL)startDownloadingUbiquitousItemAtURL:(NSURL *)url error:(NSError **)error {
    if (!MCIUbiquityURLIsInsideContainer(url)) return %orig;
    return MCIUbiquityStartDownloadingItem(url, error);
}

- (BOOL)evictUbiquitousItemAtURL:(NSURL *)url error:(NSError **)error {
    if (!MCIUbiquityURLIsInsideContainer(url)) return %orig;
    return MCIUbiquityEvictItem(url, error);
}

- (NSURL *)URLForPublishingUbiquitousItemAtURL:(NSURL *)url expirationDate:(NSDate **)outDate error:(NSError **)error {
    if (!MCIUbiquityURLIsInsideContainer(url)) return %orig;
    if (!MCIRequireExistingItem(self, url, error)) return nil;
    // There is no server to publish to; the file URL is the closest thing to a shareable link.
    if (outDate) *outDate = [NSDate dateWithTimeIntervalSinceNow:24 * 60 * 60];
    return url;
}

// iOS 26 sync controls. The methods do not exist before iOS 26, where the hooks below are simply not installed.

- (void)pauseSyncForUbiquitousItemAtURL:(NSURL *)url completionHandler:(void (^)(NSError *error))completionHandler {
    if (!MCIUbiquityURLIsInsideContainer(url)) { %orig; return; }
    MCIUbiquityPauseSync(url, completionHandler ?: ^(NSError *error) {});
}

- (void)resumeSyncForUbiquitousItemAtURL:(NSURL *)url withBehavior:(NSInteger)behavior completionHandler:(void (^)(NSError *error))completionHandler {
    if (!MCIUbiquityURLIsInsideContainer(url)) { %orig; return; }
    MCIUbiquityResumeSync(url, completionHandler ?: ^(NSError *error) {});
}

- (void)fetchLatestRemoteVersionOfItemAtURL:(NSURL *)url completionHandler:(void (^)(id version, NSError *error))completionHandler {
    if (!MCIUbiquityURLIsInsideContainer(url)) { %orig; return; }
    MCIUbiquityFetchLatestRemoteVersion(url, completionHandler ?: ^(id version, NSError *error) {});
}

- (void)uploadLocalVersionOfUbiquitousItemAtURL:(NSURL *)url withConflictResolutionPolicy:(NSInteger)policy completionHandler:(void (^)(id version, NSError *error))completionHandler {
    if (!MCIUbiquityURLIsInsideContainer(url)) { %orig; return; }
    MCIUbiquityUploadLocalVersion(url, completionHandler ?: ^(id version, NSError *error) {});
}

%end

%end

void MCIInstallUbiquityFileManagerHooks(void) {
    %init(FileManager);
}
