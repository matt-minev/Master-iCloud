//
//  MCICloudKitHooks.xm
//  MasteriCloud
//
//  Logos (internal generator) hooks of the CloudKit module: plain Objective-C method replacement.
//

#import <Foundation/Foundation.h>
#import "MCICommon.h"
#import "MCICloudKit.h"
#import "MCICloudKitInternal.h"
#import "MCINotifications.h"

%group CloudKitFactories

// The real factories build a CKContainer whose initialiser throws a C++ exception without the
// com.apple.developer.icloud-services entitlement. Hand out the local container instead.
%hook CKContainer
+ (instancetype)defaultContainer {
    return (id)MCIContainerForIdentifier(nil);
}
+ (instancetype)containerWithIdentifier:(NSString *)containerIdentifier {
    return (id)MCIContainerForIdentifier(containerIdentifier);
}
%end

%end

void MCIInstallCloudKitHooks(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        MCIInstallOperationEngine();
        %init(CloudKitFactories);
        MCIInstallNotifications();
    });
}
