// NSFileVersion for items inside the emulated containers.
//
// The system implementation already behaves for local files: currentVersionOfItemAtURL:, otherVersions...,
// unresolvedConflictVersions... (empty: conflicts need a second device), versionOfItemAtURL:forPersistentIdentifier:
// and removeOtherVersionsOfItemAtURL: all work. Only the lookup of versions that live on the server fails
// (NSFeatureUnsupportedError), because the item is not known to iCloud.

#import <Foundation/Foundation.h>
#import "MCIUbiquityInternal.h"

%group FileVersion

%hook NSFileVersion

+ (void)getNonlocalVersionsOfItemAtURL:(NSURL *)url completionHandler:(void (^)(NSArray *versions, NSError *error))completionHandler {
    if (!MCIUbiquityURLIsInsideContainer(url)) { %orig; return; }
    // There is no server: no version of the item exists outside this device.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        if ([NSFileManager.defaultManager fileExistsAtPath:url.path]) {
            completionHandler(@[], nil);
        } else {
            completionHandler(nil, MCIUbiquityMissingItemError(url));
        }
    });
}

%end

%end

void MCIInstallUbiquityFileVersionHooks(void) {
    %init(FileVersion);
}
