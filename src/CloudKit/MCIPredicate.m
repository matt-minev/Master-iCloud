#import "MCIPredicate.h"
#import <objc/message.h>

NSSet<NSString *> *MCISystemFieldKeys(void) {
    static NSSet *keys;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keys = [NSSet setWithObjects:@"recordID", @"recordName", @"recordType", @"creationDate", @"modificationDate",
                @"creatorUserRecordID", @"lastModifiedUserRecordID", nil];
    });
    return keys;
}

#pragma mark - Functions the server provides

/// Target of the rewritten function expressions (NSExpression calls these class methods).
@interface MCIPredicateFunctions : NSObject
@end

/// Words of `string`: runs of letters and digits, folded for case and diacritics the way CloudKit's tokenizer
/// compares them.
static NSArray<NSString *> *MCIWords(NSString *string, BOOL fold) {
    NSString *text = fold ? [string stringByFoldingWithOptions:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch | NSWidthInsensitiveSearch locale:nil] : string;
    NSMutableArray *words = [NSMutableArray array];
    for (NSString *word in [text componentsSeparatedByCharactersInSet:[[NSCharacterSet alphanumericCharacterSet] invertedSet]]) {
        if (word.length) [words addObject:word];
    }
    return words;
}

static void MCICollectStrings(id value, NSMutableArray<NSString *> *out) {
    if ([value isKindOfClass:[NSString class]]) {
        [out addObject:value];
    } else if ([value isKindOfClass:[NSArray class]]) {
        for (id element in value) MCICollectStrings(element, out);
    }
}

@implementation MCIPredicateFunctions

/// distanceToLocation:fromLocation:  Meters between two locations; a missing location is infinitely far away.
+ (NSNumber *)distanceFrom:(id)location to:(id)other {
    Class locationClass = NSClassFromString(@"CLLocation");   // looked up, not linked: CoreLocation is already loaded if a location exists
    if (!locationClass || ![location isKindOfClass:locationClass] || ![other isKindOfClass:locationClass]) return @(INFINITY);
    return @(((double (*)(id, SEL, id))objc_msgSend)(location, sel_registerName("distanceFromLocation:"), other));
}

/// tokenize:using:  The words of a string. Any option letter (c, d, n ...) turns on case/diacritic folding.
+ (NSArray<NSString *> *)tokenize:(id)string using:(id)options {
    if (![string isKindOfClass:[NSString class]]) return @[];
    return MCIWords(string, [options isKindOfClass:[NSString class]] && [options length] > 0);
}

/// `self contains 'a b'`: true when any word of the query is a word of any user string field.
+ (NSNumber *)record:(id)fields matchesTokens:(id)query {
    if (![fields isKindOfClass:[NSDictionary class]] || ![query isKindOfClass:[NSString class]]) return @NO;
    NSMutableArray *strings = [NSMutableArray array];
    for (NSString *key in fields) {
        if (![MCISystemFieldKeys() containsObject:key]) MCICollectStrings(fields[key], strings);
    }
    NSMutableSet *vocabulary = [NSMutableSet set];
    for (NSString *string in strings) [vocabulary addObjectsFromArray:MCIWords(string, YES)];
    for (NSString *token in MCIWords(query, YES)) {
        if ([vocabulary containsObject:token]) return @YES;
    }
    return @NO;
}

@end

#pragma mark - Rewriting

static NSExpression *MCIFunctionCall(NSString *selectorName, NSArray<NSExpression *> *arguments) {
    return [NSExpression expressionForFunction:[NSExpression expressionForConstantValue:[MCIPredicateFunctions class]]
                                  selectorName:selectorName arguments:arguments];
}

static NSExpression *MCIRewriteExpression(NSExpression *expression) {
    switch (expression.expressionType) {
        case NSFunctionExpressionType: {
            NSMutableArray *arguments = [NSMutableArray array];
            for (NSExpression *argument in expression.arguments) [arguments addObject:MCIRewriteExpression(argument)];
            // NSPredicate parses "name:other:(a, b)" as function "name:" on its private utilities class.
            if ([expression.function isEqualToString:@"distanceToLocation:"] && arguments.count == 2) {
                return MCIFunctionCall(@"distanceFrom:to:", arguments);
            }
            if ([expression.function isEqualToString:@"tokenize:"] && arguments.count == 2) {
                return MCIFunctionCall(@"tokenize:using:", arguments);
            }
            return [NSExpression expressionForFunction:MCIRewriteExpression(expression.operand) selectorName:expression.function arguments:arguments];
        }
        case NSAggregateExpressionType: {
            NSMutableArray *elements = [NSMutableArray array];
            for (NSExpression *element in expression.collection) [elements addObject:MCIRewriteExpression(element)];
            return [NSExpression expressionForAggregate:elements];
        }
        default:
            return expression;
    }
}

NSPredicate *MCIPreparePredicate(NSPredicate *predicate) {
    if ([predicate isKindOfClass:[NSCompoundPredicate class]]) {
        NSCompoundPredicate *compound = (NSCompoundPredicate *)predicate;
        NSMutableArray *subpredicates = [NSMutableArray array];
        for (NSPredicate *sub in compound.subpredicates) [subpredicates addObject:MCIPreparePredicate(sub)];
        return [[NSCompoundPredicate alloc] initWithType:compound.compoundPredicateType subpredicates:subpredicates];
    }
    if (![predicate isKindOfClass:[NSComparisonPredicate class]]) return predicate;

    NSComparisonPredicate *comparison = (NSComparisonPredicate *)predicate;
    NSExpression *left = comparison.leftExpression, *right = comparison.rightExpression;

    // Tokenized full-text search: SELF CONTAINS "words".
    if (left.expressionType == NSEvaluatedObjectExpressionType && comparison.predicateOperatorType == NSContainsPredicateOperatorType) {
        NSExpression *call = MCIFunctionCall(@"record:matchesTokens:", @[left, MCIRewriteExpression(right)]);
        return [NSComparisonPredicate predicateWithLeftExpression:call rightExpression:[NSExpression expressionForConstantValue:@YES]
                                                         modifier:NSDirectPredicateModifier type:NSEqualToPredicateOperatorType options:0];
    }

    // x IN {a, b} and list CONTAINS x compare elements for equality; NSPredicate ignores the case option there,
    // so spell them out as equalities (any-of).
    NSPredicateOperatorType type = comparison.predicateOperatorType;
    BOOL listOnRight = type == NSInPredicateOperatorType && right.expressionType == NSAggregateExpressionType;
    BOOL listOnLeft = type == NSContainsPredicateOperatorType && left.expressionType != NSEvaluatedObjectExpressionType;
    if (listOnRight || listOnLeft) {
        NSExpression *item = listOnRight ? left : right;
        NSExpression *list = listOnRight ? right : left;
        NSComparisonPredicateOptions equalityOptions = comparison.options | NSCaseInsensitivePredicateOption;
        if (list.expressionType == NSAggregateExpressionType) {
            NSMutableArray *alternatives = [NSMutableArray array];
            for (NSExpression *element in list.collection) {
                [alternatives addObject:[NSComparisonPredicate predicateWithLeftExpression:MCIRewriteExpression(item) rightExpression:MCIRewriteExpression(element)
                                                                                  modifier:NSDirectPredicateModifier type:NSEqualToPredicateOperatorType options:equalityOptions]];
            }
            return [NSCompoundPredicate orPredicateWithSubpredicates:alternatives];
        }
        if (listOnLeft) {   // field-holding-a-list CONTAINS value  ==  ANY field == value
            return [NSComparisonPredicate predicateWithLeftExpression:MCIRewriteExpression(list) rightExpression:MCIRewriteExpression(item)
                                                             modifier:NSAnyPredicateModifier type:NSEqualToPredicateOperatorType options:equalityOptions];
        }
    }

    // String comparisons are case-insensitive on the server, except BEGINSWITH, which is case-sensitive.
    NSComparisonPredicateOptions options = comparison.options;
    if (comparison.predicateOperatorType != NSBeginsWithPredicateOperatorType) options |= NSCaseInsensitivePredicateOption;

    return [NSComparisonPredicate predicateWithLeftExpression:MCIRewriteExpression(left) rightExpression:MCIRewriteExpression(right)
                                                     modifier:comparison.comparisonPredicateModifier type:comparison.predicateOperatorType options:options];
}
