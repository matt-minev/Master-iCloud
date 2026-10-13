#import "MCIMetadataItem.h"
#import "MCICommon.h"
#import <objc/message.h>

@implementation MCIMetadataItem {
    NSDictionary<NSString *, id> *_values;
}

+ (instancetype)itemWithAttributes:(NSDictionary<NSString *, id> *)attributes {
    // NSMetadataItem's own initialisers need a Spotlight record, so the instance is allocated bare.
    MCIMetadataItem *item = MCIAllocRaw(self);
    item->_values = [attributes copy];
    return item;
}

- (NSDictionary<NSString *, id> *)values { return _values; }

- (id)valueForAttribute:(NSString *)attribute {
    return attribute ? _values[attribute] : nil;
}

- (NSDictionary<NSString *, id> *)valuesForAttributes:(NSArray<NSString *> *)attributes {
    NSMutableDictionary<NSString *, id> *result = [NSMutableDictionary dictionaryWithCapacity:attributes.count];
    for (NSString *attribute in attributes) {
        id value = _values[attribute];
        if (value) result[attribute] = value;
    }
    return result;
}

- (NSArray<NSString *> *)attributes { return _values.allKeys; }

// Sort descriptors and key-value coding address result items by attribute name; unknown attributes are nil
// like on a real item, while genuine properties (class, description, ...) keep working.
- (id)valueForKey:(NSString *)key {
    id value = _values[key];
    if (value) return value;
    if (!key.length || ![self respondsToSelector:NSSelectorFromString(key)]) return nil;
    static IMP objectValueForKey;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ objectValueForKey = class_getMethodImplementation(NSObject.class, @selector(valueForKey:)); });
    return ((id (*)(id, SEL, id))objectValueForKey)(self, _cmd, key);
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<%@: %@>", NSStringFromClass(NSMetadataItem.class), _values[NSMetadataItemPathKey]];
}

@end
