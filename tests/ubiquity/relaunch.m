// Three real launches of one installation: iCloud Drive state that must outlive the process.
//   1. creates items, evicts one, pauses one,  2. finds the state as left, resumes / downloads,  3. finds it cleaned up.
// Driven by tests/ubiquity/relaunch.sh.
#import "MCITest.h"

static NSFileManager *FM(void) { return NSFileManager.defaultManager; }

static NSURL *Documents(void) {
    return [FM() URLForUbiquityContainerIdentifier:nil];
}

static id ValueOf(NSURL *url, NSString *key) {
    id value = nil;
    [url getResourceValue:&value forKey:key error:NULL];
    return value;
}

static BOOL IsEvicted(NSURL *url) { return [ValueOf(url, NSURLUbiquitousItemDownloadingStatusKey) isEqual:NSURLUbiquitousItemDownloadingStatusNotDownloaded]; }

static void AwaitCompletion(void (^call)(void (^done)(NSError *)), NSError **error) {
    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    __block NSError *result = nil;
    call(^(NSError *e) { result = e; dispatch_semaphore_signal(semaphore); });
    MCIWait(semaphore, 30);
    if (error) *error = result;
}

void MCIRunTests(void) {
    NSURL *container = Documents();
    MCI_CHECK(container != nil, "a ubiquity container exists");
    if (!container) return;
    NSURL *docs = [container URLByAppendingPathComponent:@"Documents" isDirectory:YES];
    NSURL *evicted = [docs URLByAppendingPathComponent:@"evicted.txt"], *paused = [docs URLByAppendingPathComponent:@"paused.txt"], *normal = [docs URLByAppendingPathComponent:@"normal.txt"];
    NSURL *marker = [docs.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"ubiquity-relaunch.marker"];
    NSURL *secondMarker = [marker URLByAppendingPathExtension:@"2"];

    if (![FM() fileExistsAtPath:marker.path]) {
        MCI_SECTION("launch 1: create state");
        for (NSURL *url in @[evicted, paused, normal]) [@"content" writeToURL:url atomically:YES encoding:NSUTF8StringEncoding error:nil];
        NSError *error = nil;
        MCI_CHECK([FM() evictUbiquitousItemAtURL:evicted error:&error], "evict one item (%s)", error.description.UTF8String);
        if (@available(iOS 26.0, *)) {
            AwaitCompletion(^(void (^done)(NSError *)) { [FM() pauseSyncForUbiquitousItemAtURL:paused completionHandler:done]; }, &error);
            MCI_CHECK(!error && [ValueOf(paused, NSURLUbiquitousItemIsSyncPausedKey) isEqual:@YES], "pause another one (%s)", error.description.UTF8String);
        }
        MCI_CHECK(IsEvicted(evicted) && !IsEvicted(normal), "states are as set");
        [@"1" writeToURL:marker atomically:YES encoding:NSUTF8StringEncoding error:nil];
    } else if (![FM() fileExistsAtPath:secondMarker.path]) {
        MCI_SECTION("launch 2: the state survived");
        MCI_CHECK(IsEvicted(evicted), "the evicted item is still not downloaded");
        MCI_CHECK([[NSString stringWithContentsOfURL:evicted encoding:NSUTF8StringEncoding error:nil] isEqualToString:@"content"], "...and its data is intact");
        MCI_CHECK(!IsEvicted(normal) && !IsEvicted(paused), "other items are current");
        NSError *error = nil;
        if (@available(iOS 26.0, *)) {
            MCI_CHECK([ValueOf(paused, NSURLUbiquitousItemIsSyncPausedKey) isEqual:@YES], "the paused item is still paused");
            AwaitCompletion(^(void (^done)(NSError *)) { [FM() resumeSyncForUbiquitousItemAtURL:paused withBehavior:NSFileManagerResumeSyncBehaviorPreserveLocalChanges completionHandler:done]; }, &error);
            MCI_CHECK(!error && [ValueOf(paused, NSURLUbiquitousItemIsSyncPausedKey) isEqual:@NO], "...and can be resumed after the relaunch (%s)", error.description.UTF8String);
        }
        MCI_CHECK([FM() startDownloadingUbiquitousItemAtURL:evicted error:&error], "start downloading the evicted item");
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:30];
        while (IsEvicted(evicted) && deadline.timeIntervalSinceNow > 0) [NSThread sleepForTimeInterval:0.1];
        MCI_CHECK(!IsEvicted(evicted), "...and it becomes current");
        [@"2" writeToURL:secondMarker atomically:YES encoding:NSUTF8StringEncoding error:nil];
    } else {
        MCI_SECTION("launch 3: the state is gone again");
        MCI_CHECK(!IsEvicted(evicted) && !IsEvicted(paused) && !IsEvicted(normal), "all items are current");
        if (@available(iOS 26.0, *)) MCI_CHECK([ValueOf(paused, NSURLUbiquitousItemIsSyncPausedKey) isEqual:@NO], "nothing is paused");
    }
}
