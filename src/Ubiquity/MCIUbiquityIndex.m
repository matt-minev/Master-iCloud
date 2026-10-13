#import "MCIUbiquityIndex.h"
#import "MCIUbiquityInternal.h"
#import "MCIUbiquitySync.h"
#import <dirent.h>
#import <dlfcn.h>
#import <limits.h>
#import <objc/message.h>
#import <sys/stat.h>

#pragma mark - Content types (UniformTypeIdentifiers, reached through the runtime)

// The module is linked against Foundation only, so UTType is looked up dynamically; it exists on iOS 14+.

static id MCIUTTypeClass(void) {
    static Class utType;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dlopen("/System/Library/Frameworks/UniformTypeIdentifiers.framework/UniformTypeIdentifiers", RTLD_LAZY);
        utType = NSClassFromString(@"UTType");
    });
    return utType;
}

static id MCISend(id target, const char *selector) {
    return ((id (*)(id, SEL))objc_msgSend)(target, sel_registerName(selector));
}

static id MCISendObject(id target, const char *selector, id argument) {
    return ((id (*)(id, SEL, id))objc_msgSend)(target, sel_registerName(selector), argument);
}

/// "identifier" followed by everything it conforms to, most specific first (the order kMDItemContentTypeTree has).
static NSArray<NSString *> *MCITypeTree(id type) {
    NSString *identifier = MCISend(type, "identifier");
    NSMutableArray<id> *supertypes = [MCISend(type, "supertypes") allObjects].mutableCopy;
    // A type with more ancestors of its own is more specific.
    [supertypes sortUsingComparator:^NSComparisonResult(id a, id b) {
        NSUInteger countA = [MCISend(a, "supertypes") count], countB = [MCISend(b, "supertypes") count];
        if (countA != countB) return countA > countB ? NSOrderedAscending : NSOrderedDescending;
        return [MCISend(a, "identifier") compare:MCISend(b, "identifier")];
    }];
    NSMutableArray<NSString *> *tree = [NSMutableArray arrayWithObject:identifier];
    for (id supertype in supertypes) [tree addObject:MCISend(supertype, "identifier")];
    return tree;
}

/// Identifier of the package type registered for `extension` (e.g. com.apple.rtfd), nil for ordinary folders.
/// The type database is consulted once per extension.
static NSString *MCIPackageTypeForExtension(NSString *extension) {
    static NSMutableDictionary<NSString *, id> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });
    @synchronized (cache) {
        id cached = cache[extension];
        if (cached) return cached == NSNull.null ? nil : cached;
    }
    NSString *package = nil;
    id utType = MCIUTTypeClass();
    if (utType) {
        id packageType = MCISendObject(utType, "typeWithIdentifier:", @"com.apple.package");
        NSArray *types = ((id (*)(id, SEL, id, id, id))objc_msgSend)(utType, sel_registerName("typesWithTag:tagClass:conformingToType:"),
                                                                    extension, @"public.filename-extension", packageType);
        for (id type in types) {
            NSString *identifier = MCISend(type, "identifier");
            // Unknown extensions come back as a dynamic type that trivially "conforms"; only declared types count.
            if (![identifier hasPrefix:@"dyn."]) { package = identifier; break; }
        }
    }
    @synchronized (cache) { cache[extension] = package ?: NSNull.null; }
    return package;
}

/// {contentType, contentTypeTree} for an entry, cached per extension+kind.
static NSArray *MCIContentTypeInfo(MCIUbiquityEntry *entry, NSString *name) {
    static NSMutableDictionary<NSString *, NSArray *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });
    NSString *extension = name.pathExtension.lowercaseString;
    NSString *cacheKey = [NSString stringWithFormat:@"%c.%@", entry.isPackage ? 'p' : entry.isDirectory ? 'd' : 'f', extension];
    @synchronized (cache) {
        NSArray *cached = cache[cacheKey];
        if (cached) return cached;
    }
    NSString *identifier = nil;
    NSArray<NSString *> *tree = nil;
    id utType = MCIUTTypeClass();
    if (entry.isPackage) {
        identifier = MCIPackageTypeForExtension(extension);
        id type = identifier ? MCISendObject(utType, "typeWithIdentifier:", identifier) : nil;
        if (type) tree = MCITypeTree(type);
    } else if (entry.isDirectory) {
        identifier = @"public.folder";
        tree = @[@"public.folder", @"public.directory", @"public.item"];
    } else if (utType && extension.length) {
        id type = MCISendObject(utType, "typeWithFilenameExtension:", extension);
        if (type) tree = MCITypeTree(type);
    }
    if (!tree) tree = @[@"public.data", @"public.item"];
    NSArray *info = @[tree.firstObject, tree];
    @synchronized (cache) { cache[cacheKey] = info; }
    return info;
}

#pragma mark - Entries

@implementation MCIUbiquityEntry {
    unsigned long long _size;
    struct timespec _modified, _created;
    NSUInteger _syncFlags;
}

- (instancetype)initWithPath:(NSString *)path relativePath:(NSString *)relativePath innerPath:(NSString *)innerPath
                   directory:(BOOL)isDirectory package:(BOOL)isPackage size:(unsigned long long)size
                    modified:(struct timespec)modified created:(struct timespec)created {
    if ((self = [super init])) {
        _path = path;
        _relativePath = relativePath;
        _innerPath = innerPath;
        _isDirectory = isDirectory;
        _isPackage = isPackage;
        _size = size;
        _modified = modified;
        _created = created;
        _syncFlags = MCIUbiquitySyncFlagsForItem(relativePath, modified, size);
    }
    return self;
}

- (NSUInteger)syncFlags { return _syncFlags; }
- (unsigned long long)size { return _size; }
- (struct timespec)modified { return _modified; }
- (struct timespec)created { return _created; }

- (BOOL)hasSameStateAs:(MCIUbiquityEntry *)other {
    return _size == other->_size && _isDirectory == other->_isDirectory && _isPackage == other->_isPackage && _syncFlags == other->_syncFlags &&
           _modified.tv_sec == other->_modified.tv_sec && _modified.tv_nsec == other->_modified.tv_nsec &&
           _created.tv_sec == other->_created.tv_sec && _created.tv_nsec == other->_created.tv_nsec;
}

@end

#pragma mark - Scanning

enum { kMCIMaxScanDepth = 32 };

typedef struct {
    __unsafe_unretained NSMutableArray<MCIUbiquityEntry *> *entries;   // NULL: only compute the signature
    uint64_t signature;
    size_t rootLength;
} MCIScan;

static inline struct timespec MCILaterOf(struct timespec a, struct timespec b) {
    return (a.tv_sec > b.tv_sec || (a.tv_sec == b.tv_sec && a.tv_nsec >= b.tv_nsec)) ? a : b;
}

/// Commutative per-entry hash: the directory listing order is not stable, the signature must be.
static uint64_t MCIEntryHash(const char *relativePath, unsigned long long size, struct timespec modified, BOOL isDirectory) {
    const uint64_t prime = 1099511628211ULL;
    uint64_t hash = 1469598103934665603ULL;
    for (const unsigned char *c = (const unsigned char *)relativePath; *c; c++) hash = (hash ^ *c) * prime;
    hash = (hash ^ size) * prime;
    hash = (hash ^ (uint64_t)modified.tv_sec) * prime;
    hash = (hash ^ (uint64_t)modified.tv_nsec) * prime;
    return (hash ^ (isDirectory ? 1 : 0)) * prime;
}

static BOOL MCIAppendComponent(char *path, size_t *length, const char *name) {
    size_t nameLength = strlen(name);
    if (*length + 1 + nameLength >= PATH_MAX) return NO;
    path[*length] = '/';
    memcpy(path + *length + 1, name, nameLength + 1);
    *length += 1 + nameLength;
    return YES;
}

/// stat() that follows a final symlink (documents may be symlinks) but reports whether the entry itself was one.
static BOOL MCIStat(const char *path, struct stat *info, BOOL *isSymlink) {
    struct stat link;
    if (lstat(path, &link) != 0) return NO;
    *isSymlink = S_ISLNK(link.st_mode);
    if (!*isSymlink) { *info = link; return YES; }
    return stat(path, info) == 0;
}

static NSString *MCIExtensionOfName(const char *name) {
    const char *dot = strrchr(name, '.');
    if (!dot || dot == name || !dot[1]) return nil;
    return [NSString stringWithUTF8String:dot + 1].lowercaseString;
}

/// Folder where atomic saves (NSData, NSFileCoordinator, UIDocument) stage their data; the system never lists it.
static BOOL MCIIsTemporaryName(const char *name) {
    return strncmp(name, "(A Document Being Saved By", 26) == 0;
}

/// Total size and newest modification time below a package directory (the package is a single result).
static void MCIAggregate(char *path, size_t length, int depth, unsigned long long *size, struct timespec *newest) {
    DIR *dir = opendir(path);
    if (!dir) return;
    struct dirent *item;
    while ((item = readdir(dir))) {
        if (item->d_name[0] == '.' && (!item->d_name[1] || (item->d_name[1] == '.' && !item->d_name[2]))) continue;
        size_t childLength = length;
        if (!MCIAppendComponent(path, &childLength, item->d_name)) continue;
        struct stat info;
        BOOL isSymlink;
        if (MCIStat(path, &info, &isSymlink)) {
            *newest = MCILaterOf(*newest, info.st_mtimespec);
            if (S_ISDIR(info.st_mode)) {
                if (!isSymlink && depth < kMCIMaxScanDepth) MCIAggregate(path, childLength, depth + 1, size, newest);
            } else {
                *size += (unsigned long long)info.st_size;
            }
        }
        path[length] = '\0';
    }
    closedir(dir);
}

/// `path` (length `length`, NUL terminated) is a directory inside a container; `containerLength` is the
/// length of the container's own path within the same buffer.
static void MCIScanDirectory(MCIScan *scan, char *path, size_t length, size_t containerLength, int depth) {
    DIR *dir = opendir(path);
    if (!dir) return;
    struct dirent *item;
    while ((item = readdir(dir))) {
        if (item->d_name[0] == '.') continue;   // also skips "." and ".."; hidden files are not Spotlight results
        if (MCIIsTemporaryName(item->d_name)) continue;
        size_t childLength = length;
        if (!MCIAppendComponent(path, &childLength, item->d_name)) continue;
        struct stat info;
        BOOL isSymlink;
        if (MCIStat(path, &info, &isSymlink)) {
            BOOL isDirectory = S_ISDIR(info.st_mode);
            NSString *packageExtension = isDirectory ? MCIExtensionOfName(item->d_name) : nil;
            BOOL isPackage = packageExtension && MCIPackageTypeForExtension(packageExtension);
            unsigned long long size = (unsigned long long)info.st_size;
            struct timespec modified = info.st_mtimespec;
            if (isPackage) {
                size = 0;
                MCIAggregate(path, childLength, depth + 1, &size, &modified);
            }
            scan->signature += MCIEntryHash(path + scan->rootLength + 1, size, modified, isDirectory);
            if (scan->entries) {
                NSString *entryPath = [NSString stringWithUTF8String:path];
                NSString *relativePath = [NSString stringWithUTF8String:path + scan->rootLength + 1];
                NSString *innerPath = [NSString stringWithUTF8String:path + containerLength + 1];
                if (entryPath && relativePath && innerPath) {
                    [scan->entries addObject:[[MCIUbiquityEntry alloc] initWithPath:entryPath relativePath:relativePath innerPath:innerPath
                                                                           directory:isDirectory package:isPackage size:size
                                                                            modified:modified created:info.st_birthtimespec]];
                }
            }
            if (isDirectory && !isPackage && !isSymlink && depth < kMCIMaxScanDepth) {
                MCIScanDirectory(scan, path, childLength, containerLength, depth + 1);
            }
        }
        path[length] = '\0';
    }
    closedir(dir);
}

static uint64_t MCIScanTree(NSMutableArray<MCIUbiquityEntry *> *entries) {
    char path[PATH_MAX];
    if (![MCIUbiquityRootURL().path getFileSystemRepresentation:path maxLength:sizeof(path)]) return 0;
    size_t rootLength = strlen(path);
    MCIScan scan = { entries, 0, rootLength };
    DIR *root = opendir(path);
    if (!root) return 0;
    struct dirent *item;
    while ((item = readdir(root))) {
        if (item->d_name[0] == '.') continue;
        size_t containerLength = rootLength;
        if (!MCIAppendComponent(path, &containerLength, item->d_name)) continue;
        struct stat info;
        BOOL isSymlink;
        if (MCIStat(path, &info, &isSymlink) && S_ISDIR(info.st_mode)) MCIScanDirectory(&scan, path, containerLength, containerLength, 1);
        path[rootLength] = '\0';
    }
    closedir(root);
    // Eviction / pause changes alter what the entries report without touching the files.
    return scan.signature + MCIUbiquitySyncVersion() * 0x9E3779B97F4A7C15ULL;
}

MCIUbiquityEntry *MCIUbiquityEntryForPath(NSString *path) {
    NSString *relative = MCIUbiquityRelativePath(path);
    NSRange slash = [relative rangeOfString:@"/"];
    if (!relative.length || slash.location == NSNotFound) return nil;   // a container itself is no item
    NSString *absolute = [MCIUbiquityRootURL().path stringByAppendingPathComponent:relative];
    char buffer[PATH_MAX];
    if (![absolute getFileSystemRepresentation:buffer maxLength:sizeof(buffer)]) return nil;
    struct stat info;
    BOOL isSymlink;
    if (!MCIStat(buffer, &info, &isSymlink)) return nil;
    BOOL isDirectory = S_ISDIR(info.st_mode);
    NSString *extension = isDirectory ? MCIExtensionOfName(absolute.lastPathComponent.UTF8String) : nil;
    BOOL isPackage = extension && MCIPackageTypeForExtension(extension);
    unsigned long long size = (unsigned long long)info.st_size;
    struct timespec modified = info.st_mtimespec;
    if (isPackage) {
        size = 0;
        MCIAggregate(buffer, strlen(buffer), 1, &size, &modified);
    }
    return [[MCIUbiquityEntry alloc] initWithPath:absolute relativePath:relative innerPath:[relative substringFromIndex:slash.location + 1]
                                        directory:isDirectory package:isPackage size:size modified:modified created:info.st_birthtimespec];
}

NSArray<MCIUbiquityEntry *> *MCIUbiquityScanEntries(uint64_t *signature) {
    NSMutableArray<MCIUbiquityEntry *> *entries = [NSMutableArray array];
    uint64_t hash = MCIScanTree(entries);
    if (signature) *signature = hash;
    return entries;
}

uint64_t MCIUbiquityScanSignature(void) {
    return MCIScanTree(nil);
}

#pragma mark - Attributes

static NSDate *MCIDateFromTimespec(struct timespec time) {
    return [NSDate dateWithTimeIntervalSince1970:time.tv_sec + time.tv_nsec / 1e9];
}

NSDictionary<NSString *, id> *MCIUbiquityMetadataAttributes(MCIUbiquityEntry *entry) {
    NSString *name = entry.path.lastPathComponent;
    NSURL *url = [NSURL fileURLWithPath:entry.path isDirectory:entry.isDirectory];
    NSArray *contentType = MCIContentTypeInfo(entry, name);
    NSString *container = MCIUbiquityContainerDisplayName();
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    BOOL evicted = entry.syncFlags & MCIUbiquitySyncEvicted, downloading = entry.syncFlags & MCIUbiquitySyncDownloading;
    BOOL uploading = entry.syncFlags & MCIUbiquitySyncUploading, pendingUpload = entry.syncFlags & MCIUbiquitySyncPendingUpload;
    NSString *status = evicted ? NSMetadataUbiquitousItemDownloadingStatusNotDownloaded : NSMetadataUbiquitousItemDownloadingStatusCurrent;
    return @{
        NSMetadataItemFSNameKey: name,
        NSMetadataItemDisplayNameKey: name,
        NSMetadataItemURLKey: url,
        NSMetadataItemPathKey: entry.path,
        NSMetadataItemFSSizeKey: @(entry.size),
        NSMetadataItemFSCreationDateKey: MCIDateFromTimespec(entry.created),
        NSMetadataItemFSContentChangeDateKey: MCIDateFromTimespec(entry.modified),
        NSMetadataItemContentTypeKey: contentType[0],
        NSMetadataItemContentTypeTreeKey: contentType[1],
        NSMetadataItemIsUbiquitousKey: @YES,
        NSMetadataUbiquitousItemIsUploadedKey: @(!uploading && !pendingUpload),
        NSMetadataUbiquitousItemIsUploadingKey: @(uploading),
        NSMetadataUbiquitousItemIsDownloadedKey: @(!evicted),
        NSMetadataUbiquitousItemIsDownloadingKey: @(downloading),
        NSMetadataUbiquitousItemDownloadingStatusKey: status,
        NSMetadataUbiquitousItemPercentDownloadedKey: @(evicted ? (downloading ? 50.0 : 0.0) : 100.0),
        NSMetadataUbiquitousItemPercentUploadedKey: @(pendingUpload ? 0.0 : (uploading ? 50.0 : 100.0)),
        NSMetadataUbiquitousItemHasUnresolvedConflictsKey: @NO,
        NSMetadataUbiquitousItemContainerDisplayNameKey: container,
        NSMetadataUbiquitousItemDownloadRequestedKey: @(downloading),
        NSMetadataUbiquitousItemIsExternalDocumentKey: @NO,
        NSMetadataUbiquitousItemURLInLocalContainerKey: url,
        NSMetadataUbiquitousItemIsSharedKey: @NO,
    };
#pragma clang diagnostic pop
}
