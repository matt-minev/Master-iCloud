//
//  MCIQueryResults.h
//  MasteriCloud
//
//  NSMetadataQuery's aggregate results - value lists and result groups - for the queries we serve.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// NSMetadataQueryAttributeValueTuple that is just three values (the system class needs a Spotlight query).
@interface MCIAttributeValueTuple : NSMetadataQueryAttributeValueTuple
@end

/// NSMetadataQueryResultGroup over a fixed list of results.
@interface MCIResultGroup : NSMetadataQueryResultGroup
@end

/// The delegate's chance to swap an attribute value (metadataQuery:replacementValueForAttribute:value:).
typedef id _Nonnull (^MCIValueReplacer)(NSString *attribute, id value);
/// Maps a result item to the object the query hands out (metadataQuery:replacementObjectForResultObject:).
typedef id _Nonnull (^MCIResultMapper)(NSMetadataItem *item);

/// The distinct values of each attribute among `items` with the number of items having each, most frequent
/// first (ties keep their first-seen order). Multi-valued attributes count every element; items without the
/// attribute are skipped. Keyed by attribute name - every requested attribute has an entry.
FOUNDATION_EXPORT NSDictionary<NSString *, NSArray<NSMetadataQueryAttributeValueTuple *> *> *
MCIBuildValueLists(NSArray<NSMetadataItem *> *items, NSArray<NSString *> *attributes, MCIValueReplacer replacer);

/// Groups `items` by the first attribute; each group is split by the next attribute and so on (the last
/// level has no subgroups). Groups appear in the order their value first occurs in `items`, which is the
/// query's sort order. A multi-valued attribute puts the item in the group of every element; items without
/// the attribute form a group whose value is NSNull.
FOUNDATION_EXPORT NSArray<NSMetadataQueryResultGroup *> *
MCIBuildResultGroups(NSArray<NSMetadataItem *> *items, NSArray<NSString *> *attributes, MCIResultMapper mapper, MCIValueReplacer replacer);

NS_ASSUME_NONNULL_END
