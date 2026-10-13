//
//  MCIMetadataItem.h
//  MasteriCloud
//
//  NSMetadataItem that serves its attributes from a dictionary instead of a Spotlight record.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface MCIMetadataItem : NSMetadataItem

/// `attributes` maps NSMetadataItem*Key / NSMetadataUbiquitousItem*Key constants to values.
+ (instancetype)itemWithAttributes:(NSDictionary<NSString *, id> *)attributes;

/// The dictionary the item serves; predicates are evaluated against it.
@property (nonatomic, readonly, copy) NSDictionary<NSString *, id> *values;

@end

NS_ASSUME_NONNULL_END
