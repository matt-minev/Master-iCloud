// SwiftData with a CloudKit database: how many modern apps ask for iCloud. Must not crash a sideloaded app.
#import "MCITest.h"
extern void MCIRunSwiftTests(void) __attribute__((weak_import));
void MCIRunTests(void) {
    if (MCIRunSwiftTests) MCIRunSwiftTests();
}
