// Tiny test macros shared by the simulator test apps.
#import <Foundation/Foundation.h>

extern int MCITestFailures;
extern int MCITestChecks;
/// Remote notifications delivered to the app delegate (see tests/harness/main.m).
extern NSMutableArray<NSDictionary *> *MCIReceivedPushes;

#define MCI_CHECK(cond, ...) do { \
    MCITestChecks++; \
    if (cond) { printf("  PASS  %s\n", [[NSString stringWithFormat:@"" __VA_ARGS__] UTF8String]); } \
    else { MCITestFailures++; printf("  FAIL  %s   [%s:%d  %s]\n", [[NSString stringWithFormat:@"" __VA_ARGS__] UTF8String], __FILE__, __LINE__, #cond); } \
    fflush(stdout); } while (0)

#define MCI_SECTION(name) do { printf("\n== %s\n", name); fflush(stdout); } while (0)

/// Waits for a dispatch semaphore up to `seconds`; returns YES when signalled.
static inline BOOL MCIWait(dispatch_semaphore_t sem, double seconds) {
    return dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC))) == 0;
}

/// Implemented by each test app. Called on a background thread. Return value is ignored; use MCI_CHECK.
extern void MCIRunTests(void);
