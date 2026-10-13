// Test-only entry point: installs just the KeyValue + Ubiquity modules (no CloudKit, no Tweak.xm).
#import "MCIKeyValueStore.h"
#import "MCIUbiquity.h"
#import "MCICommon.h"
__attribute__((constructor)) static void MCITestEntry(void) {
    if (!MCIIsEnabled()) return;
    MCIInstallKeyValueStoreHooks();
    MCIInstallUbiquityHooks();
}
