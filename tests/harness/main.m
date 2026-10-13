#import <UIKit/UIKit.h>
#import "MCITest.h"

int MCITestFailures = 0;
int MCITestChecks = 0;
NSMutableArray<NSDictionary *> *MCIReceivedPushes = nil;

@interface MCIHarnessDelegate : UIResponder <UIApplicationDelegate>
@property (strong, nonatomic) UIWindow *window;
@end

@implementation MCIHarnessDelegate
/// Remote notifications as an app receives them (the tests inspect what was delivered).
- (void)application:(UIApplication *)application didReceiveRemoteNotification:(NSDictionary *)userInfo fetchCompletionHandler:(void (^)(UIBackgroundFetchResult))completionHandler {
    @synchronized (MCIReceivedPushes) { [MCIReceivedPushes addObject:userInfo]; }
    completionHandler(UIBackgroundFetchResultNewData);
}

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    MCIReceivedPushes = [NSMutableArray array];
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.rootViewController = [UIViewController new];
    [self.window makeKeyAndVisible];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        MCIRunTests();
        printf("\nMCI_TEST_RESULT: %s (%d checks, %d failures)\n", MCITestFailures == 0 ? "PASS" : "FAIL", MCITestChecks, MCITestFailures);
        fflush(stdout);
        exit(MCITestFailures == 0 ? 0 : 1);
    });
    return YES;
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([MCIHarnessDelegate class]));
    }
}
