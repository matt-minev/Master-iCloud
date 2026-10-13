#import "MCIQueryResults.h"
#import "MCICommon.h"

@implementation MCIAttributeValueTuple {
    NSString *_tupleAttribute;
    id _tupleValue;
    NSUInteger _tupleCount;
}

+ (instancetype)tupleWithAttribute:(NSString *)attribute value:(id)value count:(NSUInteger)count {
    // The system initialiser (-_init:attribute:value:count:) is private and needs a Spotlight result set.
    MCIAttributeValueTuple *tuple = MCIAllocRaw(self);
    tuple->_tupleAttribute = [attribute copy];
    tuple->_tupleValue = value;
    tuple->_tupleCount = count;
    return tuple;
}

- (NSString *)attribute { return _tupleAttribute; }
- (id)value { return _tupleValue; }
- (NSUInteger)count { return _tupleCount; }

- (NSString *)description {
    return [NSString stringWithFormat:@"<%@: %@ = %@ (%lu)>", NSStringFromClass(NSMetadataQueryAttributeValueTuple.class), _tupleAttribute, _tupleValue, (unsigned long)_tupleCount];
}

@end

@implementation MCIResultGroup {
    NSString *_attribute;
    id _value;
    NSArray<NSMetadataQueryResultGroup *> *_subgroups;
    NSArray *_results;
}

+ (instancetype)groupWithAttribute:(NSString *)attribute value:(id)value subgroups:(NSArray *)subgroups results:(NSArray *)results {
    MCIResultGroup *group = MCIAllocRaw(self);
    group->_attribute = [attribute copy];
    group->_value = value;
    group->_subgroups = subgroups;
    group->_results = results;
    return group;
}

- (NSString *)attribute { return _attribute; }
- (id)value { return _value; }
- (NSArray<NSMetadataQueryResultGroup *> *)subgroups { return _subgroups; }
- (NSUInteger)resultCount { return _results.count; }
- (NSArray *)results { return _results; }

- (id)resultAtIndex:(NSUInteger)index {
    if (index >= _results.count) {
        [NSException raise:NSInvalidArgumentException format:@"*** -[NSMetadataQueryResultGroup resultAtIndex:]: index (%lu) out of bounds (%lu)",
         (unsigned long)index, (unsigned long)_results.count];
    }
    return _results[index];
}

@end

/// The values an item has for an attribute; the elements of an array value count one by one.
static NSArray *MCIAttributeValues(NSMetadataItem *item, NSString *attribute) {
    id value = [item valueForAttribute:attribute];
    if (!value) return @[];
    return [value isKindOfClass:NSArray.class] ? value : @[value];
}

NSDictionary<NSString *, NSArray<NSMetadataQueryAttributeValueTuple *> *> *
MCIBuildValueLists(NSArray<NSMetadataItem *> *items, NSArray<NSString *> *attributes, MCIValueReplacer replacer) {
    NSMutableDictionary<NSString *, NSArray<NSMetadataQueryAttributeValueTuple *> *> *lists = [NSMutableDictionary dictionaryWithCapacity:attributes.count];
    for (NSString *attribute in attributes) {
        NSMutableArray *order = [NSMutableArray array];
        NSMutableDictionary<id, NSNumber *> *counts = [NSMutableDictionary dictionary];
        for (NSMetadataItem *item in items) {
            for (id value in MCIAttributeValues(item, attribute)) {
                NSNumber *seen = counts[value];
                if (!seen) [order addObject:value];
                counts[value] = @(seen.unsignedIntegerValue + 1);
            }
        }
        // sortedArrayWithOptions:NSSortStable keeps first-seen order among equally frequent values.
        NSArray *byFrequency = [order sortedArrayWithOptions:NSSortStable usingComparator:^NSComparisonResult(id a, id b) {
            return [counts[b] compare:counts[a]];
        }];
        NSMutableArray<NSMetadataQueryAttributeValueTuple *> *tuples = [NSMutableArray arrayWithCapacity:byFrequency.count];
        for (id value in byFrequency) {
            [tuples addObject:[MCIAttributeValueTuple tupleWithAttribute:attribute value:replacer(attribute, value) count:counts[value].unsignedIntegerValue]];
        }
        lists[attribute] = tuples;
    }
    return lists;
}

static NSArray<NSMetadataQueryResultGroup *> *MCIGroupLevel(NSArray<NSMetadataItem *> *items, NSArray<NSString *> *attributes, NSUInteger level,
                                                            MCIResultMapper mapper, MCIValueReplacer replacer) {
    NSString *attribute = attributes[level];
    NSMutableArray *order = [NSMutableArray array];
    NSMutableDictionary<id, NSMutableArray<NSMetadataItem *> *> *members = [NSMutableDictionary dictionary];
    void (^add)(id, NSMetadataItem *) = ^(id key, NSMetadataItem *item) {
        NSMutableArray *bucket = members[key];
        if (!bucket) { bucket = [NSMutableArray array]; members[key] = bucket; [order addObject:key]; }
        [bucket addObject:item];
    };
    for (NSMetadataItem *item in items) {
        NSArray *values = MCIAttributeValues(item, attribute);
        if (!values.count) add(NSNull.null, item);
        for (id value in values) add(value, item);
    }
    NSMutableArray<NSMetadataQueryResultGroup *> *groups = [NSMutableArray arrayWithCapacity:order.count];
    for (id key in order) {
        NSArray<NSMetadataItem *> *bucket = members[key];
        NSMutableArray *results = [NSMutableArray arrayWithCapacity:bucket.count];
        for (NSMetadataItem *item in bucket) [results addObject:mapper(item)];
        NSArray *subgroups = level + 1 < attributes.count ? MCIGroupLevel(bucket, attributes, level + 1, mapper, replacer) : nil;
        id value = key == NSNull.null ? key : replacer(attribute, key);
        [groups addObject:[MCIResultGroup groupWithAttribute:attribute value:value subgroups:subgroups results:results]];
    }
    return groups;
}

NSArray<NSMetadataQueryResultGroup *> *MCIBuildResultGroups(NSArray<NSMetadataItem *> *items, NSArray<NSString *> *attributes,
                                                            MCIResultMapper mapper, MCIValueReplacer replacer) {
    return attributes.count ? MCIGroupLevel(items, attributes, 0, mapper, replacer) : @[];
}
