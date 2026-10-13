//
//  MCIUbiquityQuery.h
//  MasteriCloud
//
//  Serves an NSMetadataQuery whose search scopes are ubiquitous (or point into an emulated container, or
//  whose search items do) from the local container folders. The state hangs off the query object, so
//  queries that never touch a ubiquitous scope never see any of this.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface MCIMetadataQueryState : NSObject

/// The state serving `query`, created on demand. nil when `query` does not search a ubiquitous scope (any
/// stale state is stopped and dropped), in which case the system implementation must handle it.
+ (nullable instancetype)stateToServeQuery:(NSMetadataQuery *)query;
/// The state already attached to `query`, if any. Cheap; used by every accessor hook.
+ (nullable instancetype)existingStateForQuery:(NSMetadataQuery *)query;

- (BOOL)start;
- (void)stop;
@property (nonatomic, readonly, getter=isStarted) BOOL started;
@property (nonatomic, readonly, getter=isGathering) BOOL gathering;
@property (nonatomic, readonly, getter=isStopped) BOOL stopped;

- (void)disableUpdates;
- (void)enableUpdates;

/// The results as the query hands them out: the delegate's replacement objects when it provides them.
@property (nonatomic, readonly) NSArray *results;
@property (nonatomic, readonly) NSUInteger resultCount;
/// Like the system, out-of-range indexes raise NSInvalidArgumentException.
- (id)resultAtIndex:(NSUInteger)index;
- (NSUInteger)indexOfResult:(id)result;
- (nullable id)valueOfAttribute:(NSString *)attribute forResultAtIndex:(NSUInteger)index;
- (void)enumerateResultsWithOptions:(NSEnumerationOptions)options usingBlock:(void (NS_NOESCAPE ^)(id result, NSUInteger idx, BOOL *stop))block;
/// Computed from the current results and the query's valueListAttributes / groupingAttributes.
@property (nonatomic, readonly) NSDictionary *valueLists;
@property (nonatomic, readonly) NSArray *groupedResults;

/// Call after the predicate, scopes or search items of a running query changed: the query restarts (as the system's does).
- (void)queryConfigurationChanged;
/// Call after the sort descriptors changed: the current results are re-sorted in place.
- (void)sortDescriptorsChanged;
/// Call after the delegate changed: replacement objects are asked for again.
- (void)delegateChanged;

@end

NS_ASSUME_NONNULL_END
