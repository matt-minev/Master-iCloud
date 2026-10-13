//
//  MCIPredicate.h
//  MasteriCloud
//
//  CKQuery predicates are NSPredicates with a few server-side extras that plain NSPredicate cannot evaluate:
//
//    distanceToLocation:fromLocation:(field, %@) < meters      radius search on a CLLocation field
//    self contains 'bob smith'                                 tokenized full-text search over all string fields
//    tokenize:using:(field, 'Cn')                              word tokens of a string
//
//  and string comparisons are case-insensitive (BEGINSWITH excepted). MCIPreparePredicate rewrites a query
//  predicate into an equivalent one that NSPredicate can evaluate against a record's field dictionary.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Field-dictionary keys that describe the record rather than hold user data (never searched by full-text).
FOUNDATION_EXPORT NSSet<NSString *> *MCISystemFieldKeys(void);

/// Returns a predicate equivalent to `predicate` that can be evaluated with -evaluateWithObject: on a dictionary
/// of record fields.
FOUNDATION_EXPORT NSPredicate *MCIPreparePredicate(NSPredicate *predicate);

NS_ASSUME_NONNULL_END
