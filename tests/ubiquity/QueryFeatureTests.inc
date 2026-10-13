// NSMetadataQuery features beyond plain gathering: delegate callbacks, search items, value lists, grouping,
// batching interval, and the exceptions of the public API. Included by tests.m (uses its helpers).

#pragma mark - Delegate

/// What a delegate may hand out instead of the NSMetadataItem.
@interface ResultWrapper : NSObject
@property (nonatomic, strong) NSMetadataItem *item;
@end
@implementation ResultWrapper
@end

@interface QueryDelegate : NSObject <NSMetadataQueryDelegate>
@property (nonatomic) NSUInteger objectCalls, valueCalls;
@property (nonatomic) BOOL returnNil;
@property (nonatomic, strong) NSMutableArray<NSString *> *objectThreads;   // "main" or the queue name
@property (nonatomic, strong) NSMutableSet<NSString *> *attributesAskedAbout;
@end
@implementation QueryDelegate
- (instancetype)init {
    if ((self = [super init])) { _objectThreads = [NSMutableArray array]; _attributesAskedAbout = [NSMutableSet set]; }
    return self;
}
- (id)metadataQuery:(NSMetadataQuery *)query replacementObjectForResultObject:(NSMetadataItem *)result {
    @synchronized (self) {
        self.objectCalls++;
        [self.objectThreads addObject:NSThread.isMainThread ? @"main" : (NSOperationQueue.currentQueue.name ?: @"other")];
    }
    if (self.returnNil) return nil;
    ResultWrapper *wrapper = [ResultWrapper new];
    wrapper.item = result;
    return wrapper;
}
- (id)metadataQuery:(NSMetadataQuery *)query replacementValueForAttribute:(NSString *)attribute value:(id)value {
    @synchronized (self) { self.valueCalls++; [self.attributesAskedAbout addObject:attribute]; }
    if ([attribute isEqualToString:NSMetadataItemFSNameKey] && [value isKindOfClass:NSString.class]) return [value uppercaseString];
    return value;
}
@end

static NSString *NameOf(id result) {
    NSMetadataItem *item = [result isKindOfClass:ResultWrapper.class] ? [(ResultWrapper *)result item] : result;
    return [item valueForAttribute:NSMetadataItemFSNameKey];
}

static void TestQueryDelegate(void) {
    MCI_SECTION("NSMetadataQuery: delegate callbacks");
    ResetContainers();
    NSURL *container = RequireContainer();
    if (!container) return;
    NSURL *docs = BuildTree(container);

    QueryDelegate *delegate = [QueryDelegate new];
    NSMetadataQuery *query = MakeQuery(@[NSMetadataQueryUbiquitousDocumentsScope], AllFiles());
    query.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:NSMetadataItemFSNameKey ascending:YES selector:@selector(caseInsensitiveCompare:)]];
    query.delegate = delegate;
    QueryEvents *events = [[QueryEvents alloc] initWithQuery:query];
    MCI_CHECK(StartAndGather(query, events), "query with a delegate gathers");

    NSArray *results = query.results;
    BOOL allWrapped = results.count == 6;
    for (id result in results) allWrapped = allWrapped && [result isKindOfClass:ResultWrapper.class];
    MCI_CHECK(allWrapped, "results are the delegate's replacement objects (%s)", class_getName([results.firstObject class]));
    MCI_CHECK([NameOf(results.firstObject) isEqualToString:@"a.txt"] && [[(ResultWrapper *)results.firstObject item] isKindOfClass:NSMetadataItem.class], "...each standing for its NSMetadataItem");
    MCI_CHECK([query resultAtIndex:2] == results[2] && query.results[2] == results[2], "resultAtIndex: and results hand out the same objects");
    MCI_CHECK([query indexOfResult:results[3]] == 3 && [query indexOfResult:[(ResultWrapper *)results[3] item]] == 3, "indexOfResult: finds a replacement and the item it stands for");
    __block NSUInteger wrappedInEnumeration = 0;
    [query enumerateResultsUsingBlock:^(id result, NSUInteger idx, BOOL *stop) { if ([result isKindOfClass:ResultWrapper.class]) wrappedInEnumeration++; }];
    MCI_CHECK(wrappedInEnumeration == 6, "enumeration hands out replacements too");
    MCI_CHECK(delegate.objectCalls == 6, "the delegate is asked once per result, not per access (%lu)", (unsigned long)delegate.objectCalls);
    MCI_CHECK([[NSSet setWithArray:delegate.objectThreads] isEqualToSet:[NSSet setWithObject:@"main"]], "...on the main thread when no operationQueue is set");

    // Attribute values.
    id value = [query valueOfAttribute:NSMetadataItemFSNameKey forResultAtIndex:1];
    MCI_CHECK([value isEqualToString:@"B.MD"], "valueOfAttribute:forResultAtIndex: returns the delegate's replacement value (%s)", [value UTF8String]);
    MCI_CHECK([[query valueOfAttribute:NSMetadataItemFSSizeKey forResultAtIndex:0] isEqual:@5] && [delegate.attributesAskedAbout containsObject:NSMetadataItemFSSizeKey], "...for every attribute the delegate is asked about");
    MCI_CHECK([[(ResultWrapper *)results[1] item] valueForAttribute:NSMetadataItemFSNameKey] != nil && [[[(ResultWrapper *)results[1] item] valueForAttribute:NSMetadataItemFSNameKey] isEqual:@"b.md"],
              "an item itself still reports its real attributes");

    // A change shows up as replacement objects in the notification, and a removed result is the same wrapper as before.
    [events reset];
    id wrapperOfB = results[1];
    Write([docs URLByAppendingPathComponent:@"added.txt"], @"fresh");
    [FM() removeItemAtURL:[docs URLByAppendingPathComponent:@"b.md"] error:nil];
    MCI_CHECK([events waitForName:NSMetadataQueryDidUpdateNotification count:1 timeout:kWait], "DidUpdate arrives");
    NSDictionary *info = [events lastUserInfoForName:NSMetadataQueryDidUpdateNotification];
    NSArray *added = info[NSMetadataQueryUpdateAddedItemsKey], *removed = info[NSMetadataQueryUpdateRemovedItemsKey];
    MCI_CHECK(added.count == 1 && [added.firstObject isKindOfClass:ResultWrapper.class] && [NameOf(added.firstObject) isEqualToString:@"added.txt"], "added items are replacement objects");
    MCI_CHECK(removed.count == 1 && removed.firstObject == wrapperOfB, "the removed item is reported as the same replacement object as before");
    MCI_CHECK([query.results containsObject:added.firstObject], "results contain the added replacement");

    // A delegate that is set later is used from then on; one that returns nil falls back to the item.
    StopQuery(query);
    [events invalidate];
    NSMetadataQuery *late = MakeQuery(@[NSMetadataQueryUbiquitousDocumentsScope], AllFiles());
    QueryEvents *lateEvents = [[QueryEvents alloc] initWithQuery:late];
    MCI_CHECK(StartAndGather(late, lateEvents) && [late.results.firstObject isKindOfClass:NSMetadataItem.class], "without a delegate the results are plain items");
    QueryDelegate *nilDelegate = [QueryDelegate new];
    nilDelegate.returnNil = YES;
    late.delegate = nilDelegate;
    MCI_CHECK([late.results.firstObject isKindOfClass:NSMetadataItem.class] && nilDelegate.objectCalls > 0, "a delegate returning nil keeps the item");
    late.delegate = delegate;
    MCI_CHECK([late.results.firstObject isKindOfClass:ResultWrapper.class], "a delegate set on a running query takes effect for the next access");
    StopQuery(late);
    [lateEvents invalidate];

    // With an operation queue the delegate is called there.
    NSOperationQueue *opQueue = [NSOperationQueue new];
    opQueue.name = @"mci.test.delegate";
    QueryDelegate *queued = [QueryDelegate new];
    NSMetadataQuery *onQueue = MakeQuery(@[NSMetadataQueryUbiquitousDocumentsScope], AllFiles());
    onQueue.operationQueue = opQueue;
    onQueue.delegate = queued;
    QueryEvents *queueEvents = [[QueryEvents alloc] initWithQuery:onQueue];
    MCI_CHECK(StartAndGather(onQueue, queueEvents), "query with delegate and operationQueue gathers");
    MCI_CHECK(queued.objectCalls > 0 && [[NSSet setWithArray:queued.objectThreads] isEqualToSet:[NSSet setWithObject:@"mci.test.delegate"]], "the delegate is called on the operationQueue (%s)", [[queued.objectThreads.firstObject description] UTF8String]);
    StopQuery(onQueue);
    [queueEvents invalidate];
}

#pragma mark - Search items

static void TestQuerySearchItems(void) {
    MCI_SECTION("NSMetadataQuery: searchItems / searchItemURLs");
    ResetContainers();
    NSURL *container = RequireContainer();
    if (!container) return;
    NSURL *docs = BuildTree(container);
    NSURL *a = [docs URLByAppendingPathComponent:@"a.txt"], *c = [docs URLByAppendingPathComponent:@"sub/c.txt"];
    NSMetadataItem *bItem = [Gather(@[NSMetadataQueryUbiquitousDocumentsScope], [NSPredicate predicateWithFormat:@"%K == 'b.md'", NSMetadataItemFSNameKey]) firstObject];

    NSMetadataQuery *query = [NSMetadataQuery new];
    query.predicate = [NSPredicate predicateWithFormat:@"TRUEPREDICATE"];
    query.searchItems = @[a, c.path, bItem ?: NSNull.null];
    QueryEvents *events = [[QueryEvents alloc] initWithQuery:query];
    MCI_CHECK(StartAndGather(query, events), "a query with searchItems and no scope gathers");
    MCI_CHECK([Names(query.results) isEqualToSet:SetOf(@[@"a.txt", @"c.txt", @"b.md"])], "it searches exactly the URL, the path string and the NSMetadataItem: %s", [[[Names(query.results) allObjects] componentsJoinedByString:@","] UTF8String]);
    MCI_CHECK([query.searchItems count] == 3 && [query.searchItems[1] isEqual:c.path], "searchItems returns what was set");
    StopQuery(query);
    [events invalidate];

    // The predicate still applies to the items.
    NSMetadataQuery *filtered = [NSMetadataQuery new];
    filtered.searchItems = @[a, [docs URLByAppendingPathComponent:@"b.md"]];
    filtered.predicate = [NSPredicate predicateWithFormat:@"%K LIKE '*.txt'", NSMetadataItemFSNameKey];
    QueryEvents *filteredEvents = [[QueryEvents alloc] initWithQuery:filtered];
    MCI_CHECK(StartAndGather(filtered, filteredEvents) && [Names(filtered.results) isEqualToSet:SetOf(@[@"a.txt"])], "the predicate filters the search items");

    // Hidden files and files inside packages, which scans skip, are reachable as items.
    OnMain(^{ filtered.searchItems = @[[docs URLByAppendingPathComponent:@".hidden"], [docs URLByAppendingPathComponent:@"Pack.rtfd/inner.rtf"], [docs URLByAppendingPathComponent:@"sub"]]; filtered.predicate = [NSPredicate predicateWithFormat:@"TRUEPREDICATE"]; });
    MCI_CHECK([filteredEvents waitForName:NSMetadataQueryDidFinishGatheringNotification count:2 timeout:kWait], "changing searchItems of a running query restarts it");
    MCI_CHECK([Names(filtered.results) isEqualToSet:SetOf(@[@".hidden", @"inner.rtf", @"sub"])], "hidden files, files in packages and a folder (itself, not its content) are items: %s", [[[Names(filtered.results) allObjects] componentsJoinedByString:@","] UTF8String]);

    StopQuery(filtered);
    [filteredEvents invalidate];

    // searchItemURLs, the URL-only twin on the system class.
    SEL setURLs = NSSelectorFromString(@"setSearchItemURLs:");
    if ([NSMetadataQuery instancesRespondToSelector:setURLs]) {
        NSMetadataQuery *byURLs = [NSMetadataQuery new];
        byURLs.predicate = AllFiles();
        ((void (*)(id, SEL, id))objc_msgSend)(byURLs, setURLs, @[[docs URLByAppendingPathComponent:@"Zed.TXT"]]);
        QueryEvents *urlEvents = [[QueryEvents alloc] initWithQuery:byURLs];
        MCI_CHECK(StartAndGather(byURLs, urlEvents) && [Names(byURLs.results) isEqualToSet:SetOf(@[@"Zed.TXT"])], "searchItemURLs limits the search the same way");
        StopQuery(byURLs);
        [urlEvents invalidate];
    }

    // Live updates concern the searched items only.
    NSMetadataQuery *live = [NSMetadataQuery new];
    live.searchItems = @[a];
    live.predicate = AllFiles();
    QueryEvents *liveEvents = [[QueryEvents alloc] initWithQuery:live];
    MCI_CHECK(StartAndGather(live, liveEvents), "live query over one item gathers");
    Write([docs URLByAppendingPathComponent:@"unrelated.txt"], @"not searched");
    Write(a, @"hello, changed");
    MCI_CHECK([liveEvents waitForName:NSMetadataQueryDidUpdateNotification count:1 timeout:kWait], "a change of the item posts DidUpdate");
    NSDictionary *info = [liveEvents lastUserInfoForName:NSMetadataQueryDidUpdateNotification];
    MCI_CHECK([Names(info[NSMetadataQueryUpdateChangedItemsKey]) isEqualToSet:SetOf(@[@"a.txt"])] && info[NSMetadataQueryUpdateAddedItemsKey] == nil && live.resultCount == 1, "...and the file that is not an item is not reported");
    StopQuery(live);
    [liveEvents invalidate];

    // Items outside the containers are the system's business.
    NSUInteger watchedBefore = WatchedQueryCount ? WatchedQueryCount() : 0;
    NSURL *outside = OutsideURL(@"outside-item.txt");
    Write(outside, @"x");
    NSMetadataQuery *foreign = [NSMetadataQuery new];
    foreign.searchItems = @[outside];
    foreign.predicate = AllFiles();
    __block BOOL started = NO;
    OnMain(^{ started = [foreign startQuery]; });
    MCI_CHECK(started && (!WatchedQueryCount || WatchedQueryCount() == watchedBefore), "searchItems outside every container are not taken over");
    StopQuery(foreign);
    NSMetadataQuery *mixed = [NSMetadataQuery new];
    mixed.searchItems = @[outside, a];
    mixed.predicate = AllFiles();
    QueryEvents *mixedEvents = [[QueryEvents alloc] initWithQuery:mixed];
    MCI_CHECK(StartAndGather(mixed, mixedEvents) && [Names(mixed.results) isEqualToSet:SetOf(@[@"a.txt"])], "inside and outside items mixed: the inside one is served");
    StopQuery(mixed);
    [mixedEvents invalidate];
    [FM() removeItemAtURL:outside error:nil];
}

#pragma mark - Value lists and groups

static void TestQueryValueListsAndGroups(void) {
    MCI_SECTION("NSMetadataQuery: valueLists / groupedResults");
    ResetContainers();
    NSURL *container = RequireContainer();
    if (!container) return;
    NSURL *docs = BuildTree(container);

    NSMetadataQuery *query = MakeQuery(@[NSMetadataQueryUbiquitousDocumentsScope], AllFiles());
    query.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:NSMetadataItemFSNameKey ascending:YES selector:@selector(caseInsensitiveCompare:)]];
    MCI_CHECK(query.valueLists.count == 0 && query.groupedResults.count == 0, "without valueListAttributes / groupingAttributes both are empty");
    query.valueListAttributes = @[NSMetadataItemContentTypeKey, NSMetadataItemContentTypeTreeKey, @"kMDItemNotThere"];
    query.groupingAttributes = @[NSMetadataItemContentTypeKey, NSMetadataItemFSNameKey];
    QueryEvents *events = [[QueryEvents alloc] initWithQuery:query];
    MCI_CHECK(StartAndGather(query, events), "query with value list and grouping attributes gathers");

    NSDictionary *lists = query.valueLists;
    NSArray<NSMetadataQueryAttributeValueTuple *> *types = lists[NSMetadataItemContentTypeKey];
    MCI_CHECK([lists.allKeys containsObject:@"kMDItemNotThere"] && [lists[@"kMDItemNotThere"] count] == 0, "every requested attribute has an entry, unknown ones empty");
    MCI_CHECK(types.count == 4 && [types.firstObject.value isEqual:@"public.plain-text"] && types.firstObject.count == 3, "content types, most frequent first: %s x%lu", [[types.firstObject.value description] UTF8String], (unsigned long)types.firstObject.count);
    NSMutableArray *typeNames = [NSMutableArray array];
    for (NSMetadataQueryAttributeValueTuple *tuple in types) [typeNames addObject:tuple.value];
    NSString *markdown = [[query resultAtIndex:1] valueForAttribute:NSMetadataItemContentTypeKey];   // b.md: the type database decides its name
    MCI_CHECK([typeNames isEqualToArray:(@[@"public.plain-text", markdown, @"com.apple.rtfd", @"public.folder"])], "ties keep their order of appearance: %s", [[typeNames componentsJoinedByString:@","] UTF8String]);
    MCI_CHECK([types.firstObject.attribute isEqualToString:NSMetadataItemContentTypeKey] && [types.firstObject isKindOfClass:NSMetadataQueryAttributeValueTuple.class], "tuples know their attribute and are NSMetadataQueryAttributeValueTuple");
    NSUInteger total = 0;
    for (NSMetadataQueryAttributeValueTuple *tuple in types) total += tuple.count;
    MCI_CHECK(total == query.resultCount, "the counts add up to the number of results (%lu)", (unsigned long)total);
    NSArray<NSMetadataQueryAttributeValueTuple *> *tree = lists[NSMetadataItemContentTypeTreeKey];
    NSMetadataQueryAttributeValueTuple *itemTuple = nil;
    for (NSMetadataQueryAttributeValueTuple *tuple in tree) if ([tuple.value isEqual:@"public.item"]) itemTuple = tuple;
    MCI_CHECK(itemTuple.count == query.resultCount, "an array-valued attribute counts each element (public.item in all %lu)", (unsigned long)itemTuple.count);

    // Groups.
    NSArray<NSMetadataQueryResultGroup *> *groups = query.groupedResults;
    MCI_CHECK(groups.count == 4 && [groups.firstObject.attribute isEqualToString:NSMetadataItemContentTypeKey], "grouped by the first attribute: %lu groups", (unsigned long)groups.count);
    NSMetadataQueryResultGroup *plain = groups.firstObject;
    MCI_CHECK([plain.value isEqual:@"public.plain-text"] && plain.resultCount == 3 && plain.results.count == 3, "first group: plain text, 3 results");
    MCI_CHECK([[plain resultAtIndex:0] isKindOfClass:NSMetadataItem.class] && [[plain.results valueForKey:NSMetadataItemFSNameKey] isEqualToArray:(@[@"a.txt", @"c.txt", @"Zed.TXT"])], "its results keep the query's sort order: %s", [[[plain.results valueForKey:NSMetadataItemFSNameKey] componentsJoinedByString:@","] UTF8String]);
    MCI_CHECK([query.results containsObject:[plain resultAtIndex:1]], "group results are the query's own result objects");
    MCI_CHECK(plain.subgroups.count == 3 && [plain.subgroups.firstObject.attribute isEqualToString:NSMetadataItemFSNameKey] && [plain.subgroups.firstObject.value isEqual:@"a.txt"], "second grouping attribute splits it into subgroups");
    NSMetadataQueryResultGroup *leaf = plain.subgroups.firstObject;
    MCI_CHECK(leaf.subgroups == nil && leaf.resultCount == 1 && [leaf resultAtIndex:0] == plain.results.firstObject, "a leaf group has no subgroups");
    NSException *raised = nil;
    @try { (void)[plain resultAtIndex:9]; } @catch (NSException *exception) { raised = exception; }
    MCI_CHECK([raised.name isEqualToString:NSInvalidArgumentException] && [raised.reason isEqualToString:@"*** -[NSMetadataQueryResultGroup resultAtIndex:]: index (9) out of bounds (3)"], "an index past a group raises like the system: %s", raised.reason.UTF8String);

    // Multi-valued and missing attributes.
    OnMain(^{ query.groupingAttributes = @[NSMetadataItemContentTypeTreeKey]; });
    NSMetadataQueryResultGroup *itemGroup = nil;
    for (NSMetadataQueryResultGroup *group in query.groupedResults) if ([group.value isEqual:@"public.item"]) itemGroup = group;
    MCI_CHECK(itemGroup.resultCount == query.resultCount, "an item belongs to the group of each of its tree entries (public.item holds all)");
    OnMain(^{ query.groupingAttributes = @[NSMetadataUbiquitousItemDownloadingErrorKey]; });
    groups = query.groupedResults;
    MCI_CHECK(groups.count == 1 && groups.firstObject.value == NSNull.null && groups.firstObject.resultCount == query.resultCount, "items without the attribute form one group with an NSNull value");
    OnMain(^{ query.groupingAttributes = nil; });
    MCI_CHECK(query.groupedResults.count == 0, "no grouping attributes, no groups");

    // Lists follow the live results.
    [events reset];
    Write([docs URLByAppendingPathComponent:@"more.txt"], @"another text file");
    MCI_CHECK([events waitForName:NSMetadataQueryDidUpdateNotification count:1 timeout:kWait], "DidUpdate arrives");
    types = query.valueLists[NSMetadataItemContentTypeKey];
    MCI_CHECK(types.firstObject.count == 4, "the value list reflects the new result (plain text x%lu)", (unsigned long)types.firstObject.count);

    // Delegate replacement values reach lists and groups.
    QueryDelegate *delegate = [QueryDelegate new];
    OnMain(^{ query.delegate = delegate; query.valueListAttributes = @[NSMetadataItemFSNameKey]; query.groupingAttributes = @[NSMetadataItemFSNameKey]; });
    NSMetadataQueryAttributeValueTuple *first = [query.valueLists[NSMetadataItemFSNameKey] firstObject];
    MCI_CHECK([first.value isEqualToString:[first.value uppercaseString]], "value list values come from replacementValueForAttribute (%s)", [first.value UTF8String]);
    MCI_CHECK([[query.groupedResults.firstObject value] isEqualToString:[[query.groupedResults.firstObject value] uppercaseString]] && [query.groupedResults.firstObject.results.firstObject isKindOfClass:ResultWrapper.class],
              "group values are replaced and group results are the delegate's objects");
    StopQuery(query);
    [events invalidate];
}

#pragma mark - Batching interval

/// Seconds from writing a file until the running query reports it.
static double UpdateLatency(NSMetadataQuery *query, QueryEvents *events, NSURL *file) {
    [events reset];
    CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
    Write(file, @"x");
    BOOL arrived = [events waitForName:NSMetadataQueryDidUpdateNotification count:1 timeout:kWait];
    return arrived ? CFAbsoluteTimeGetCurrent() - start : -1;
}

static void TestQueryBatchingInterval(void) {
    MCI_SECTION("NSMetadataQuery: notificationBatchingInterval");
    ResetContainers();
    NSURL *container = RequireContainer();
    if (!container) return;
    NSURL *docs = BuildTree(container);

    NSMetadataQuery *query = MakeQuery(@[NSMetadataQueryUbiquitousDocumentsScope], AllFiles());
    MCI_CHECK(query.notificationBatchingInterval == 1.0, "the default interval is 1.0 seconds");
    query.notificationBatchingInterval = 3.0;
    QueryEvents *events = [[QueryEvents alloc] initWithQuery:query];
    MCI_CHECK(StartAndGather(query, events), "query with a 3 second interval gathers");

    // Two files written 0.4s apart arrive together, and not before the interval is over.
    [events reset];
    CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
    Write([docs URLByAppendingPathComponent:@"batch1.txt"], @"1");
    Spin(0.4);
    Write([docs URLByAppendingPathComponent:@"batch2.txt"], @"2");
    MCI_CHECK([events waitForName:NSMetadataQueryDidUpdateNotification count:1 timeout:kWait], "the batch arrives");
    double elapsed = CFAbsoluteTimeGetCurrent() - start;
    NSDictionary *info = [events lastUserInfoForName:NSMetadataQueryDidUpdateNotification];
    MCI_CHECK([Names(info[NSMetadataQueryUpdateAddedItemsKey]) isEqualToSet:SetOf(@[@"batch1.txt", @"batch2.txt"])], "one notification carries both files: %s", [[[Names(info[NSMetadataQueryUpdateAddedItemsKey]) allObjects] componentsJoinedByString:@","] UTF8String]);
    MCI_CHECK(elapsed > 1.8, "it was held back for the interval (%.1fs after the first write)", elapsed);
    double slow = UpdateLatency(query, events, [docs URLByAppendingPathComponent:@"slow.txt"]);
    MCI_CHECK(slow > 0, "a later change still arrives (%.1fs)", slow);

    // The interval of a running query can be changed.
    query.notificationBatchingInterval = 0.1;
    Spin(0.5);
    double fast = UpdateLatency(query, events, [docs URLByAppendingPathComponent:@"fast.txt"]);
    MCI_CHECK(fast > 0 && fast < slow - 0.8, "with 0.1s the same kind of change is reported clearly sooner (%.2fs against %.2fs)", fast, slow);
    double fastAgain = UpdateLatency(query, events, [docs URLByAppendingPathComponent:@"fast2.txt"]);
    MCI_CHECK(fastAgain > 0 && fastAgain < 2.5, "and so is the next one (%.2fs)", fastAgain);
    StopQuery(query);
    [events invalidate];
}

#pragma mark - Public API exceptions

static void TestQueryExceptions(void) {
    MCI_SECTION("NSMetadataQuery: out-of-range access");
    ResetContainers();
    NSURL *container = RequireContainer();
    if (!container) return;
    BuildTree(container);
    NSMetadataQuery *query = MakeQuery(@[NSMetadataQueryUbiquitousDocumentsScope], AllFiles());
    QueryEvents *events = [[QueryEvents alloc] initWithQuery:query];
    MCI_CHECK(StartAndGather(query, events), "query gathers");
    NSException *raised = nil;
    @try { (void)[query resultAtIndex:99]; } @catch (NSException *exception) { raised = exception; }
    MCI_CHECK([raised.name isEqualToString:NSInvalidArgumentException] && [raised.reason isEqualToString:@"*** -[NSMetadataQuery resultAtIndex:]: index (99) out of bounds (6)"], "resultAtIndex: past the end raises like the system: %s", raised.reason.UTF8String);
    raised = nil;
    @try { (void)[query valueOfAttribute:NSMetadataItemFSNameKey forResultAtIndex:6]; } @catch (NSException *exception) { raised = exception; }
    MCI_CHECK([raised.name isEqualToString:NSInvalidArgumentException] && [raised.reason isEqualToString:@"*** -[NSMetadataQuery valueOfAttribute:forResultAtIndex:]: index (6) out of bounds (6)"], "valueOfAttribute:forResultAtIndex: too: %s", raised.reason.UTF8String);
    MCI_CHECK([query indexOfResult:@"not a result"] == NSNotFound, "indexOfResult: of a stranger is NSNotFound");
    StopQuery(query);
    [events invalidate];
}

#pragma mark - Scale and concurrency

static void TestQueryScale(void) {
    MCI_SECTION("NSMetadataQuery: many files, many queries");
    ResetContainers();
    NSURL *container = RequireContainer();
    if (!container) return;
    NSURL *docs = [container URLByAppendingPathComponent:@"Documents" isDirectory:YES];
    const int folders = 20, perFolder = 100;
    for (int f = 0; f < folders; f++) {
        for (int i = 0; i < perFolder; i++) {
            [FM() createDirectoryAtURL:[docs URLByAppendingPathComponent:[NSString stringWithFormat:@"dir%02d", f]] withIntermediateDirectories:YES attributes:nil error:nil];
            [[NSData dataWithBytes:"x" length:1] writeToURL:[docs URLByAppendingPathComponent:[NSString stringWithFormat:@"dir%02d/file%03d.txt", f, i]] atomically:NO];
        }
    }
    NSMetadataQuery *query = MakeQuery(@[NSMetadataQueryUbiquitousDocumentsScope], [NSPredicate predicateWithFormat:@"%K LIKE '*.txt'", NSMetadataItemFSNameKey]);
    query.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:NSMetadataItemFSNameKey ascending:NO]];
    query.valueListAttributes = @[NSMetadataItemContentTypeKey];
    query.groupingAttributes = @[NSMetadataItemContentTypeKey];
    QueryEvents *events = [[QueryEvents alloc] initWithQuery:query];
    CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
    MCI_CHECK(StartAndGather(query, events) && query.resultCount == folders * perFolder, "%d files are gathered (%lu)", folders * perFolder, (unsigned long)query.resultCount);
    printf("  INFO  gathering %d files took %.2fs\n", folders * perFolder, CFAbsoluteTimeGetCurrent() - start);
    MCI_CHECK([[query valueOfAttribute:NSMetadataItemFSNameKey forResultAtIndex:0] isEqualToString:@"file099.txt"], "sorted descending by name");
    MCI_CHECK([[query.valueLists[NSMetadataItemContentTypeKey] firstObject] count] == folders * perFolder && [[query.groupedResults.firstObject results] count] == folders * perFolder, "value list and group cover all of them");

    // Eight queries on different threads while the tree keeps changing.
    dispatch_group_t group = dispatch_group_create();
    NSMutableArray<NSMetadataQuery *> *queries = [NSMutableArray array];
    for (int q = 0; q < 8; q++) {
        NSMetadataQuery *other = MakeQuery(@[NSMetadataQueryUbiquitousDocumentsScope], [NSPredicate predicateWithFormat:@"%K BEGINSWITH %@", NSMetadataItemFSNameKey, [NSString stringWithFormat:@"file0%d", q]]);
        other.notificationBatchingInterval = 0.1;
        [queries addObject:other];
        dispatch_group_enter(group);
        dispatch_async(dispatch_get_main_queue(), ^{ [other startQuery]; dispatch_group_leave(group); });
    }
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    for (int i = 0; i < 40; i++) {
        [[NSData data] writeToURL:[docs URLByAppendingPathComponent:[NSString stringWithFormat:@"dir00/churn%02d.txt", i]] atomically:NO];
        if (i % 10 == 9) Spin(0.15);
    }
    for (int i = 0; i < 40; i++) [FM() removeItemAtURL:[docs URLByAppendingPathComponent:[NSString stringWithFormat:@"dir00/churn%02d.txt", i]] error:nil];
    MCI_CHECK(WaitUntil(kWait, ^BOOL{ return query.resultCount == folders * perFolder && query.isStarted; }), "the first query settles back at the real number of files");
    for (NSMetadataQuery *other in queries) StopQuery(other);
    MCI_CHECK(WaitUntil(kWait, ^BOOL{ return !WatchedQueryCount || WatchedQueryCount() == 1; }), "stopped queries are no longer watched (only the first one is)");
    StopQuery(query);
    [events invalidate];
}
