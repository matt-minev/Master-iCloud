// NSMetadataQuery: queries that search a ubiquitous scope are answered by MCIMetadataQueryState.
// Every other query - and every call on a query we do not serve - goes to the original implementation.
// Accessors only pay for one associated-object lookup before deciding.

#import <Foundation/Foundation.h>
#import "MCIUbiquityInternal.h"
#import "MCIUbiquityQuery.h"

#define MCI_STATE [MCIMetadataQueryState existingStateForQuery:self]

%group MetadataQuery

%hook NSMetadataQuery

- (BOOL)startQuery {
    MCIMetadataQueryState *state = [MCIMetadataQueryState stateToServeQuery:self];
    return state ? [state start] : %orig;
}

- (void)stopQuery {
    MCIMetadataQueryState *state = MCI_STATE;
    if (state) [state stop]; else %orig;
}

- (BOOL)isStarted {
    MCIMetadataQueryState *state = MCI_STATE;
    return state ? state.started : %orig;
}

- (BOOL)isGathering {
    MCIMetadataQueryState *state = MCI_STATE;
    return state ? state.gathering : %orig;
}

- (BOOL)isStopped {
    MCIMetadataQueryState *state = MCI_STATE;
    return state ? state.stopped : %orig;
}

- (void)disableUpdates {
    MCIMetadataQueryState *state = MCI_STATE;
    if (state) [state disableUpdates]; else %orig;
}

- (void)enableUpdates {
    MCIMetadataQueryState *state = MCI_STATE;
    if (state) [state enableUpdates]; else %orig;
}

- (NSArray *)results {
    MCIMetadataQueryState *state = MCI_STATE;
    return state ? state.results : %orig;
}

- (NSUInteger)resultCount {
    MCIMetadataQueryState *state = MCI_STATE;
    return state ? state.resultCount : %orig;
}

- (id)resultAtIndex:(NSUInteger)index {
    MCIMetadataQueryState *state = MCI_STATE;
    return state ? [state resultAtIndex:index] : %orig;
}

- (NSUInteger)indexOfResult:(id)result {
    MCIMetadataQueryState *state = MCI_STATE;
    return state ? [state indexOfResult:result] : %orig;
}

- (void)enumerateResultsUsingBlock:(void (^)(id result, NSUInteger idx, BOOL *stop))block {
    MCIMetadataQueryState *state = MCI_STATE;
    if (state) [state enumerateResultsWithOptions:0 usingBlock:block]; else %orig;
}

- (void)enumerateResultsWithOptions:(NSEnumerationOptions)options usingBlock:(void (^)(id result, NSUInteger idx, BOOL *stop))block {
    MCIMetadataQueryState *state = MCI_STATE;
    if (state) [state enumerateResultsWithOptions:options usingBlock:block]; else %orig;
}

- (id)valueOfAttribute:(NSString *)attribute forResultAtIndex:(NSUInteger)index {
    MCIMetadataQueryState *state = MCI_STATE;
    return state ? [state valueOfAttribute:attribute forResultAtIndex:index] : %orig;
}

- (NSDictionary *)valueLists {
    MCIMetadataQueryState *state = MCI_STATE;
    return state ? state.valueLists : %orig;
}

- (NSArray *)groupedResults {
    MCIMetadataQueryState *state = MCI_STATE;
    return state ? state.groupedResults : %orig;
}

- (void)setPredicate:(NSPredicate *)predicate {
    %orig;
    [MCI_STATE queryConfigurationChanged];
}

- (void)setSearchScopes:(NSArray *)scopes {
    %orig;
    [MCI_STATE queryConfigurationChanged];
}

- (void)setSearchItems:(NSArray *)items {
    %orig;
    [MCI_STATE queryConfigurationChanged];
}

// The URL-only twin of searchItems; a method of the system class that the public header does not show.
- (void)setSearchItemURLs:(NSArray *)urls {
    %orig;
    [MCI_STATE queryConfigurationChanged];
}

- (void)setDelegate:(id)delegate {
    %orig;
    [MCI_STATE delegateChanged];
}

- (void)setSortDescriptors:(NSArray *)sortDescriptors {
    %orig;
    [MCI_STATE sortDescriptorsChanged];
}

%end

%end

void MCIInstallUbiquityQueryHooks(void) {
    %init(MetadataQuery);
}
