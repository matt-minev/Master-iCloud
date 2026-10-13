//
//  MCIUbiquitySync.h
//  MasteriCloud
//
//  The sync state iCloud Drive keeps per item, kept locally: whether the content was evicted (and is being
//  downloaded again), whether sync is paused (iOS 26 pauseSync / resumeSync) and so has local changes that
//  are not uploaded, or is uploading them after a resume. The files themselves are
//  always present - an "evicted" item is reported as not downloaded but stays readable, like a dataless file
//  that is downloaded the moment it is read.
//

#import <Foundation/Foundation.h>
#import <sys/time.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_OPTIONS(NSUInteger, MCIUbiquitySyncFlags) {
    MCIUbiquitySyncEvicted = 1 << 0,       // NSURLUbiquitousItemDownloadingStatus is NotDownloaded
    MCIUbiquitySyncDownloading = 1 << 1,   // startDownloadingUbiquitousItemAtURL: ran, the download is under way
    MCIUbiquitySyncPaused = 1 << 2,        // pauseSyncForUbiquitousItemAtURL: ran
    MCIUbiquitySyncPendingUpload = 1 << 3, // paused, and the content changed since (nothing is uploaded while paused)
    MCIUbiquitySyncUploading = 1 << 4,     // sync was resumed with local changes, which are being uploaded
};

/// The state of the item at `relativePath` (below the Ubiquity root) whose content currently has this
/// modification date and size. An eviction ends as soon as the content is written again.
FOUNDATION_EXPORT MCIUbiquitySyncFlags MCIUbiquitySyncFlagsForItem(NSString *relativePath, struct timespec modified, unsigned long long size);
/// Same for a URL (stats the item); 0 for anything outside the containers.
FOUNDATION_EXPORT MCIUbiquitySyncFlags MCIUbiquitySyncFlagsForURL(NSURL *url);
/// Changes whenever any item's state changes; folded into the tree signature so queries notice.
FOUNDATION_EXPORT uint64_t MCIUbiquitySyncVersion(void);

/// -evictUbiquitousItemAtURL: / -startDownloadingUbiquitousItemAtURL: for an item inside a container.
FOUNDATION_EXPORT BOOL MCIUbiquityEvictItem(NSURL *url, NSError **error);
FOUNDATION_EXPORT BOOL MCIUbiquityStartDownloadingItem(NSURL *url, NSError **error);

/// Drops what is known about an item (and everything below it) that was moved out of its place.
FOUNDATION_EXPORT void MCIUbiquityForgetItem(NSURL *url);

/// The iOS 26 NSFileManager sync controls. `completion` runs asynchronously on a background queue. Resuming
/// and uploading do not depend on the NSFileManagerResumeSyncBehavior / ...ConflictPolicy: with no server the
/// local version is always the latest, so uploading, failing on conflict and dropping local changes all end alike.
FOUNDATION_EXPORT void MCIUbiquityPauseSync(NSURL *url, void (^completion)(NSError * _Nullable error));
FOUNDATION_EXPORT void MCIUbiquityResumeSync(NSURL *url, void (^completion)(NSError * _Nullable error));
FOUNDATION_EXPORT void MCIUbiquityFetchLatestRemoteVersion(NSURL *url, void (^completion)(id _Nullable version, NSError * _Nullable error));
FOUNDATION_EXPORT void MCIUbiquityUploadLocalVersion(NSURL *url, void (^completion)(id _Nullable version, NSError * _Nullable error));

/// NSFileManagerSupportedSyncControls of the item: pause and fail-on-conflict for files and packages,
/// nothing for plain directories.
FOUNDATION_EXPORT NSUInteger MCIUbiquitySupportedSyncControls(NSURL *url);

NS_ASSUME_NONNULL_END
