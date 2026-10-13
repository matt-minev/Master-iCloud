//
//  Tweak.xm - MasteriCloud
//
//  Replaces iCloud with local storage in the app's Documents folder, for sideloaded development builds
//  that have no iCloud entitlement:
//
//    CloudKit                 CKContainer / CKDatabase / every CKOperation run against an on-disk store
//    iCloud key-value store   NSUbiquitousKeyValueStore persists to a plist
//    iCloud Drive             ubiquity containers are folders; NSMetadataQuery lists them
//
//  Every module installs its own hooks. They are Logos "internal generator" hooks (plain Objective-C
//  runtime method replacement) - no Substrate, nothing that writes to executable memory, so the dylib
//  works when injected into a non-jailbroken app.
//

#import <Foundation/Foundation.h>
#import "MCICommon.h"
#import "MCICloudKit.h"
#import "MCIKeyValueStore.h"
#import "MCIUbiquity.h"

%ctor {
    if (!MCIIsEnabled()) {
        MCILog(@"disabled (MASTERICLOUD_DISABLE / MasteriCloudDisabled)");
        return;
    }
    MCILog(@"loaded in %@, storing in %@", NSBundle.mainBundle.bundleIdentifier, MCIRootDirectoryURL().path);

    MCIInstallCloudKitHooks();
    MCIInstallKeyValueStoreHooks();
    MCIInstallUbiquityHooks();
}
