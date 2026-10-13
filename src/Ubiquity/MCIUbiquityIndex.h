//
//  MCIUbiquityIndex.h
//  MasteriCloud
//
//  Cheap directory scanner for the emulated containers and the mapping from a scanned file to the
//  Spotlight-style attributes an NSMetadataItem exposes.
//

#import <Foundation/Foundation.h>
#import <sys/time.h>

NS_ASSUME_NONNULL_BEGIN

/// One file or directory inside a container as seen by a single scan (immutable).
@interface MCIUbiquityEntry : NSObject
/// Absolute path, built from the Ubiquity root URL so it matches the container URLs handed to the app.
@property (nonatomic, readonly, copy) NSString *path;
/// Path below the Ubiquity root: "<container>/Documents/a.txt".
@property (nonatomic, readonly, copy) NSString *relativePath;
/// Path below the container: "Documents/a.txt".
@property (nonatomic, readonly, copy) NSString *innerPath;
@property (nonatomic, readonly) BOOL isDirectory;
/// Directory that behaves as a single document (e.g. .rtfd); its size/date aggregate the contents.
@property (nonatomic, readonly) BOOL isPackage;
@property (nonatomic, readonly) unsigned long long size;
@property (nonatomic, readonly) struct timespec modified;
@property (nonatomic, readonly) struct timespec created;
/// MCIUbiquitySyncFlags of the item when it was scanned (evicted / downloading / paused).
@property (nonatomic, readonly) NSUInteger syncFlags;
/// YES when size, dates and kind match, i.e. attributes computed from `other` are still valid.
- (BOOL)hasSameStateAs:(MCIUbiquityEntry *)other;
@end

/// Lists every non-hidden file/directory inside every container (the containers themselves are not
/// entries). Packages are reported as one entry. `signature` receives a hash of the whole tree.
FOUNDATION_EXPORT NSArray<MCIUbiquityEntry *> *MCIUbiquityScanEntries(uint64_t * _Nullable signature);

/// The entry for one path inside a container, without scanning: also reaches hidden items and items inside
/// packages, which scans skip. nil when the path is outside the containers or does not exist.
FOUNDATION_EXPORT MCIUbiquityEntry * _Nullable MCIUbiquityEntryForPath(NSString *path);

/// Same hash as MCIUbiquityScanEntries produces, without allocating entries (used for polling).
FOUNDATION_EXPORT uint64_t MCIUbiquityScanSignature(void);

/// NSMetadataItem attribute dictionary for an entry (NSMetadataItem*Key / NSMetadataUbiquitousItem*Key).
FOUNDATION_EXPORT NSDictionary<NSString *, id> *MCIUbiquityMetadataAttributes(MCIUbiquityEntry *entry);

NS_ASSUME_NONNULL_END
