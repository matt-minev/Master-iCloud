// Three real launches of the same installed app, driven by tests/keyvalue/relaunch.sh (which installs once):
//   1. writes values and exits, 2. must read what launch 1 wrote,
//   3. keeps running while a second process (the script, on the host) edits default.plist, and must notice.
#import "MCITest.h"

static NSURL *Documents(void) {
    return [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
}

void MCIRunTests(void) {
    NSURL *marker = [Documents() URLByAppendingPathComponent:@"relaunch.marker"];
    NSURL *secondMarker = [Documents() URLByAppendingPathComponent:@"relaunch2.marker"];
    NSURL *editDone = [Documents() URLByAppendingPathComponent:@"external-edit.done"];
    NSURL *file = [Documents() URLByAppendingPathComponent:@"MasteriCloud/KeyValueStore/default.plist"];
    NSUbiquitousKeyValueStore *store = NSUbiquitousKeyValueStore.defaultStore;
    NSData *bytes = [NSData dataWithBytes:"\x00\xff\x10" length:3];
    NSDate *date = [NSDate dateWithTimeIntervalSinceReferenceDate:777];

    if (![NSFileManager.defaultManager fileExistsAtPath:marker.path]) {
        MCI_SECTION("launch 1: write");
        MCI_CHECK([store stringForKey:@"r.string"] == nil, "store starts empty on the first launch");
        [store setString:@"survivor" forKey:@"r.string"];
        [store setBool:YES forKey:@"r.bool"];
        [store setLongLong:-42 forKey:@"r.long"];
        [store setDictionary:@{@"a": @[@1, @2]} forKey:@"r.dict"];
        [store setData:bytes forKey:@"r.data"];
        [store setObject:date forKey:@"r.date"];
        // No synchronize: the process is about to exit like a crash would end it, so only the debounced write can save these.
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:10];
        while ([NSDictionary dictionaryWithContentsOfURL:file][@"r.date"] == nil && deadline.timeIntervalSinceNow > 0) [NSThread sleepForTimeInterval:0.02];
        MCI_CHECK([NSDictionary dictionaryWithContentsOfURL:file][@"r.date"] != nil, "debounced write reached the disk without synchronize");
        [@"1" writeToURL:marker atomically:YES encoding:NSUTF8StringEncoding error:nil];
    } else if ([NSFileManager.defaultManager fileExistsAtPath:secondMarker.path]) {
        MCI_SECTION("launch 3: another process edits default.plist");
        __block NSNotification *received = nil;
        dispatch_semaphore_t seen = dispatch_semaphore_create(0);
        id token = [NSNotificationCenter.defaultCenter addObserverForName:NSUbiquitousKeyValueStoreDidChangeExternallyNotification object:store queue:nil usingBlock:^(NSNotification *note) {
            received = note;
            dispatch_semaphore_signal(seen);
        }];
        MCI_CHECK([[store stringForKey:@"r.string"] isEqualToString:@"survivor"], "the store is loaded before the other process edits the file");
        printf("EXTERNAL_READY\n");
        fflush(stdout);
        // The script edits the plist from outside the app, then drops the marker file.
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:90];
        while (![NSFileManager.defaultManager fileExistsAtPath:editDone.path] && deadline.timeIntervalSinceNow > 0) [NSThread sleepForTimeInterval:0.1];
        MCI_CHECK(MCIWait(seen, 20), "DidChangeExternally arrives after the other process edited the file");
        MCI_CHECK(received.userInfo[NSUbiquitousKeyValueStoreChangeReasonKey] != nil && [received.userInfo[NSUbiquitousKeyValueStoreChangeReasonKey] integerValue] == NSUbiquitousKeyValueStoreServerChange, "reason is ServerChange");
        NSArray *expectedKeys = @[@"r.added", @"r.long", @"r.string"];
        MCI_CHECK([received.userInfo[NSUbiquitousKeyValueStoreChangedKeysKey] isEqualToArray:expectedKeys], "changed keys are exactly the edited ones: %s", [[received.userInfo[NSUbiquitousKeyValueStoreChangedKeysKey] componentsJoinedByString:@","] UTF8String]);
        MCI_CHECK([[store stringForKey:@"r.string"] isEqualToString:@"edited by python"] && [store longLongForKey:@"r.added"] == 7 && [store objectForKey:@"r.long"] == nil && [store boolForKey:@"r.bool"],
                  "the in-memory state follows the edit and untouched keys stay");
        [NSNotificationCenter.defaultCenter removeObserver:token];
    } else {
        MCI_SECTION("launch 2: read");
        MCI_CHECK([[store stringForKey:@"r.string"] isEqualToString:@"survivor"], "string survived the relaunch");
        MCI_CHECK([store boolForKey:@"r.bool"], "bool survived");
        MCI_CHECK([store longLongForKey:@"r.long"] == -42, "long survived");
        MCI_CHECK(([[store dictionaryForKey:@"r.dict"] isEqualToDictionary:@{@"a": @[@1, @2]}]), "dictionary survived");
        MCI_CHECK([[store dataForKey:@"r.data"] isEqualToData:bytes], "data survived");
        MCI_CHECK([[store objectForKey:@"r.date"] isEqualToDate:date], "date survived");
        MCI_CHECK(store.dictionaryRepresentation.count == 6, "exactly the six keys of launch 1 (%lu)", (unsigned long)store.dictionaryRepresentation.count);
        MCI_CHECK(![NSFileManager.defaultManager fileExistsAtPath:[Documents().path stringByAppendingPathComponent:@"NSUbiquitousKeyValueStore"]], "nothing leaked into NSUserDefaults-style locations");
        MCI_CHECK([NSUserDefaults.standardUserDefaults objectForKey:@"r.string"] == nil, "NSUserDefaults is not polluted");
        [@"2" writeToURL:secondMarker atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
}
