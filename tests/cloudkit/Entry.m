// Test-only entry point: installs just the CloudKit module (no Tweak.xm), for isolated builds.
#import "MCICloudKit.h"
#import "MCICommon.h"
__attribute__((constructor)) static void MCITestEntry(void) {
    if (!MCIIsEnabled()) return;
    MCIInstallCloudKitHooks();
}
