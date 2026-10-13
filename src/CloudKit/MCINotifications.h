//
//  MCINotifications.h
//  MasteriCloud
//
//  Push notifications and "other devices".
//
//  A real device hears about changes other devices made through CloudKit push notifications that match the
//  subscriptions it saved. There are no other devices here, so changes are made by a simulated one:
//
//      - drop a JSON file in <Documents>/MasteriCloud/Inbox/
//      - post the notification "MasteriCloudRemoteCommand" with the command as userInfo
//      - call MasteriCloudSimulateRemoteChange(command) (exported C function)
//
//  The change is applied to the local store and every matching subscription produces a notification in the form
//  the CloudKit servers send, delivered to the same places a push would reach: the app delegate's
//  application:didReceiveRemoteNotification:fetchCompletionHandler:, CloudKit's own notification listeners (what
//  CKSyncEngine uses), CKFetchNotificationChangesOperation, and the notification center for alerts.
//

#import <Foundation/Foundation.h>
#import "MCICloudStore.h"

NS_ASSUME_NONNULL_BEGIN

/// Tracks the live CKNotificationListeners, starts watching the inbox and the command notification.
FOUNDATION_EXPORT void MCIInstallNotifications(void);

/// Runs one remote command (see the README) and returns @{ @"ok": @(BOOL), @"error": NSString?, @"notifications": @(n) }.
FOUNDATION_EXPORT NSDictionary *MCIRunRemoteCommand(NSDictionary *command);

/// Delivers a push-shaped `userInfo` ({ck, aps}) to everything a device would deliver it to.
FOUNDATION_EXPORT void MCIDeliverNotification(MCICloudStore *store, NSDictionary *userInfo);

/// The container's notification log, for CKFetchNotificationChangesOperation / CKMarkNotificationsReadOperation.
/// Each entry is @{ @"serial": NSNumber, @"userInfo": NSDictionary, @"read": NSNumber }.
FOUNDATION_EXPORT NSArray<NSDictionary *> *MCINotificationsSince(MCICloudStore *store, int64_t serial, BOOL includeRead);
FOUNDATION_EXPORT int64_t MCILatestNotificationSerial(MCICloudStore *store);
FOUNDATION_EXPORT void MCIMarkNotificationsRead(MCICloudStore *store, NSArray<NSString *> *notificationUUIDs);
FOUNDATION_EXPORT void MCISetBadgeValue(MCICloudStore *store, NSUInteger value);

/// Exported for apps that want to drive it from code: dlsym(RTLD_DEFAULT, "MasteriCloudSimulateRemoteChange").
FOUNDATION_EXPORT NSDictionary *MasteriCloudSimulateRemoteChange(NSDictionary *command);

NS_ASSUME_NONNULL_END
