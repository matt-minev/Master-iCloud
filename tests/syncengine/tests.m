// CKSyncEngine: a Swift-only class apps use for sync. The goal here is not "sync works" but
// "an app that uses it does not crash or hang when sideloaded".
#import "MCITest.h"
extern void MCIRunSwiftTests(void) __attribute__((weak_import));
void MCIRunTests(void) {
    if (MCIRunSwiftTests) MCIRunSwiftTests();
}
