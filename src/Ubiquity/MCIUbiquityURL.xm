// NSURL resource values: answer the NSURLUbiquitousItem* keys for files inside the emulated containers.
// NSURL is touched constantly by the system, so every hook first rejects on the (cheap) key check and only
// then looks at the URL. Anything that is not ours goes straight to the original implementation.

#import <Foundation/Foundation.h>
#import "MCIUbiquityInternal.h"
#import "MCIUbiquitySync.h"

// NSURLUbiquitousItemIsDownloadedKey and the percent keys are deprecated but still answered.
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

/// key -> value for every ubiquity resource key we answer; NSNull stands for "no value" (nil).
static NSDictionary<NSString *, id> *gUbiquityValues;

// Spelled out because these constants are iOS 14.5 / iOS 26+ (a NULL weak symbol on the 14.0 deployment target).
static NSString *const kExcludedFromSyncKey = @"NSURLUbiquitousItemIsExcludedFromSyncKey";
static NSString *const kIsSyncPausedKey = @"NSURLUbiquitousItemIsSyncPausedKey";
static NSString *const kSupportedSyncControlsKey = @"NSURLUbiquitousItemSupportedSyncControlsKey";

/// Keys whose answer depends on the item (the rest of gUbiquityValues is constant).
static NSSet<NSString *> *gItemDependentKeys;

static void MCIBuildUbiquityValues(void) {
    gUbiquityValues = @{
        NSURLIsUbiquitousItemKey: @YES,
        NSURLUbiquitousItemHasUnresolvedConflictsKey: @NO,
        NSURLUbiquitousItemIsDownloadedKey: @YES,
        NSURLUbiquitousItemIsDownloadingKey: @NO,
        NSURLUbiquitousItemIsUploadedKey: @YES,
        NSURLUbiquitousItemIsUploadingKey: @NO,
        NSURLUbiquitousItemPercentDownloadedKey: @100.0,
        NSURLUbiquitousItemPercentUploadedKey: @100.0,
        NSURLUbiquitousItemDownloadingStatusKey: NSURLUbiquitousItemDownloadingStatusCurrent,
        NSURLUbiquitousItemDownloadingErrorKey: NSNull.null,
        NSURLUbiquitousItemUploadingErrorKey: NSNull.null,
        NSURLUbiquitousItemDownloadRequestedKey: @NO,
        NSURLUbiquitousItemContainerDisplayNameKey: MCIUbiquityContainerDisplayName(),
        kExcludedFromSyncKey: @NO,
        kIsSyncPausedKey: @NO,
        kSupportedSyncControlsKey: @3,
        NSURLUbiquitousItemIsSharedKey: @NO,
        NSURLUbiquitousSharedItemCurrentUserRoleKey: NSNull.null,
        NSURLUbiquitousSharedItemCurrentUserPermissionsKey: NSNull.null,
        NSURLUbiquitousSharedItemOwnerNameComponentsKey: NSNull.null,
        NSURLUbiquitousSharedItemMostRecentEditorNameComponentsKey: NSNull.null,
    };
    gItemDependentKeys = [NSSet setWithObjects:NSURLUbiquitousItemDownloadingStatusKey, NSURLUbiquitousItemIsDownloadedKey,
                          NSURLUbiquitousItemIsDownloadingKey, NSURLUbiquitousItemDownloadRequestedKey, NSURLUbiquitousItemPercentDownloadedKey,
                          NSURLUbiquitousItemIsUploadedKey, NSURLUbiquitousItemIsUploadingKey, NSURLUbiquitousItemPercentUploadedKey,
                          kIsSyncPausedKey, kSupportedSyncControlsKey, nil];
}

static inline BOOL MCIIsUbiquityKey(NSString *key) {
    return key && gUbiquityValues[key] != nil;
}

static BOOL MCIContainsUbiquityKey(NSArray<NSString *> *keys) {
    for (NSString *key in keys) {
        if (MCIIsUbiquityKey(key)) return YES;
    }
    return NO;
}

/// Ubiquity answers only exist for items that exist; for missing files the system reports its usual error.
static BOOL MCIServesUbiquityValues(NSURL *url) {
    return MCIUbiquityURLIsInsideContainer(url) && [NSFileManager.defaultManager fileExistsAtPath:url.path];
}

/// The answer for `key` on `url`: the constant from gUbiquityValues, or for the keys that follow the item's
/// sync state (evicted / downloading / paused) the state-dependent one. `flags` caches the item's state (-1: not looked up yet).
static id MCIAnswerForKey(NSURL *url, NSString *key, NSInteger *flags) {
    id constant = gUbiquityValues[key];
    if (!constant || ![gItemDependentKeys containsObject:key]) return constant;
    if (*flags < 0) *flags = (NSInteger)MCIUbiquitySyncFlagsForURL(url);
    BOOL evicted = *flags & MCIUbiquitySyncEvicted, downloading = *flags & MCIUbiquitySyncDownloading;
    if ([key isEqualToString:NSURLUbiquitousItemDownloadingStatusKey]) {
        return evicted ? NSURLUbiquitousItemDownloadingStatusNotDownloaded : NSURLUbiquitousItemDownloadingStatusCurrent;
    }
    if ([key isEqualToString:NSURLUbiquitousItemIsDownloadedKey]) return @(!evicted);
    if ([key isEqualToString:NSURLUbiquitousItemIsDownloadingKey] || [key isEqualToString:NSURLUbiquitousItemDownloadRequestedKey]) return @(downloading);
    if ([key isEqualToString:NSURLUbiquitousItemPercentDownloadedKey]) return @(evicted ? (downloading ? 50.0 : 0.0) : 100.0);
    BOOL uploading = *flags & MCIUbiquitySyncUploading, pendingUpload = *flags & MCIUbiquitySyncPendingUpload;
    if ([key isEqualToString:NSURLUbiquitousItemIsUploadedKey]) return @(!uploading && !pendingUpload);
    if ([key isEqualToString:NSURLUbiquitousItemIsUploadingKey]) return @(uploading);
    if ([key isEqualToString:NSURLUbiquitousItemPercentUploadedKey]) return @(pendingUpload ? 0.0 : (uploading ? 50.0 : 100.0));
    if ([key isEqualToString:kIsSyncPausedKey]) return @((BOOL)(*flags & MCIUbiquitySyncPaused));
    return @(MCIUbiquitySupportedSyncControls(url));
}

/// The values we answer for `keys` on `url`; the keys we do not know are collected in `remaining` for the system.
static NSMutableDictionary<NSString *, id> *MCIAnswerKeys(NSURL *url, NSArray<NSString *> *keys, NSArray<NSString *> **remaining) {
    NSMutableArray<NSString *> *others = [NSMutableArray arrayWithCapacity:keys.count];
    NSMutableDictionary<NSString *, id> *values = [NSMutableDictionary dictionary];
    NSInteger flags = -1;
    for (NSString *key in keys) {
        id value = MCIAnswerForKey(url, key, &flags);
        if (!value) {
            [others addObject:key];
        } else if (value != NSNull.null) {
            values[key] = value;
        }
    }
    *remaining = others;
    return values;
}

/// Stores our answer for `key` (nil for "no value") the way getResourceValue:forKey:error: reports it.
static BOOL MCIReportValue(id *value, NSURL *url, NSString *key) {
    NSInteger flags = -1;
    id answer = MCIAnswerForKey(url, key, &flags);
    *value = answer == NSNull.null ? nil : answer;
    return YES;
}

%group URLResources

%hook NSURL

- (BOOL)getResourceValue:(id *)value forKey:(NSURLResourceKey)key error:(NSError **)error {
    if (!value || !MCIIsUbiquityKey(key) || !MCIServesUbiquityValues(self)) return %orig;
    return MCIReportValue(value, self, key);
}

- (NSDictionary<NSURLResourceKey, id> *)resourceValuesForKeys:(NSArray<NSURLResourceKey> *)keys error:(NSError **)error {
    if (!MCIContainsUbiquityKey(keys) || !MCIServesUbiquityValues(self)) return %orig;
    NSArray<NSString *> *remaining;
    NSMutableDictionary<NSString *, id> *values = MCIAnswerKeys(self, keys, &remaining);
    if (!remaining.count) return values;
    NSDictionary *others = %orig(remaining, error);
    if (!others) return nil;
    [values addEntriesFromDictionary:others];
    return values;
}

// "Promised" items are iCloud placeholders; UIDocument/NSFileCoordinator style code asks for their values this way.
- (BOOL)getPromisedItemResourceValue:(id *)value forKey:(NSURLResourceKey)key error:(NSError **)error {
    if (!value || !MCIIsUbiquityKey(key) || !MCIServesUbiquityValues(self)) return %orig;
    return MCIReportValue(value, self, key);
}

- (NSDictionary<NSURLResourceKey, id> *)promisedItemResourceValuesForKeys:(NSArray<NSURLResourceKey> *)keys error:(NSError **)error {
    if (!MCIContainsUbiquityKey(keys) || !MCIServesUbiquityValues(self)) return %orig;
    NSArray<NSString *> *remaining;
    NSMutableDictionary<NSString *, id> *values = MCIAnswerKeys(self, keys, &remaining);
    if (!remaining.count) return values;
    NSDictionary *others = %orig(remaining, error);
    if (!others) return nil;
    [values addEntriesFromDictionary:others];
    return values;
}

// The one writable ubiquity key. Everything is already local, so "exclude from sync" has nothing to do;
// it is accepted so apps that set it on caches do not fail.
- (BOOL)setResourceValue:(id)value forKey:(NSURLResourceKey)key error:(NSError **)error {
    if (![key isEqualToString:kExcludedFromSyncKey] || !MCIServesUbiquityValues(self)) return %orig;
    return YES;
}

- (BOOL)setResourceValues:(NSDictionary<NSURLResourceKey, id> *)values error:(NSError **)error {
    if (!values[kExcludedFromSyncKey] || !MCIServesUbiquityValues(self)) return %orig;
    NSMutableDictionary *others = [values mutableCopy];
    [others removeObjectForKey:kExcludedFromSyncKey];
    return others.count ? %orig(others, error) : YES;
}

%end

%end

void MCIInstallUbiquityURLHooks(void) {
    MCIBuildUbiquityValues();
    %init(URLResources);
}
