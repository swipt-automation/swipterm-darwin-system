#import "metadata.h"

static metadata_condition parse_any(NSScanner *scanner);

static BOOL (^value_test(NSString *value, NSString *modifiers))(id) {
    NSStringCompareOptions options = 0;
    if ([modifiers containsString:@"c"]) {
        options |= NSCaseInsensitiveSearch;
    }
    if ([modifiers containsString:@"d"]) {
        options |= NSDiacriticInsensitiveSearch;
    }
    NSPredicate *pattern = nil;
    if ([value containsString:@"*"]) {
        NSString *like = [value stringByReplacingOccurrencesOfString:@"?" withString:@"\\?"];
        pattern = [NSComparisonPredicate
            predicateWithLeftExpression:NSExpression.expressionForEvaluatedObject
                        rightExpression:[NSExpression expressionForConstantValue:like]
                               modifier:NSDirectPredicateModifier
                                   type:NSLikePredicateOperatorType
                                options:((options & NSCaseInsensitiveSearch) ? NSCaseInsensitivePredicateOption : 0) |
                                        ((options & NSDiacriticInsensitiveSearch) ? NSDiacriticInsensitivePredicateOption
                                                                                  : 0)];
    }
    return ^BOOL(id actual) {
        if ([actual isKindOfClass:NSNumber.class]) {
            return [actual doubleValue] == value.doubleValue;
        }
        if (![actual isKindOfClass:NSString.class]) {
            return NO;
        }
        return pattern != nil ? [pattern evaluateWithObject:actual]
                              : [actual compare:value options:options] == NSOrderedSame;
    };
}

static double number_of(id value) {
    return [value isKindOfClass:NSDate.class] ? [value timeIntervalSinceReferenceDate] : [value doubleValue];
}

static NSString *parse_name(NSScanner *scanner) {
    static NSCharacterSet *characters;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        characters = [NSCharacterSet
            characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_:.*"];
    });
    NSString *name = nil;
    [scanner scanCharactersFromSet:characters intoString:&name];
    return name;
}

static NSString *parse_value(NSScanner *scanner, NSString **modifiers) {
    NSString *quote = [scanner scanString:@"\"" intoString:nil] ? @"\"" : [scanner scanString:@"'" intoString:nil] ? @"'"
                                                                                                                  : nil;
    NSString *part = nil;
    if (quote == nil) {
        NSCharacterSet *end = [NSCharacterSet characterSetWithCharactersInString:@" \t\r\n()&|,"];
        return [scanner scanUpToCharactersFromSet:end intoString:&part] ? part : nil;
    }
    NSCharacterSet *skipped = scanner.charactersToBeSkipped;
    scanner.charactersToBeSkipped = nil;
    NSMutableString *value = [NSMutableString string];
    NSCharacterSet *special = [NSCharacterSet characterSetWithCharactersInString:[quote stringByAppendingString:@"\\"]];
    while (YES) {
        if ([scanner scanUpToCharactersFromSet:special intoString:&part]) {
            [value appendString:part];
        }
        if (scanner.isAtEnd) {
            return nil;
        }
        if ([scanner scanString:quote intoString:nil]) {
            break;
        }
        scanner.scanLocation++;
        if (!scanner.isAtEnd) {
            [value appendString:[scanner.string substringWithRange:NSMakeRange(scanner.scanLocation++, 1)]];
        }
    }
    [scanner scanCharactersFromSet:[NSCharacterSet characterSetWithCharactersInString:@"cdwt"] intoString:modifiers];
    scanner.charactersToBeSkipped = skipped;
    return value;
}

static metadata_condition parse_range(NSScanner *scanner) {
    NSString *name = nil, *low = nil, *high = nil;
    if (![scanner scanString:@"(" intoString:nil] || (name = parse_name(scanner)) == nil ||
        ![scanner scanString:@"," intoString:nil] || (low = parse_value(scanner, nil)) == nil ||
        ![scanner scanString:@"," intoString:nil] || (high = parse_value(scanner, nil)) == nil ||
        ![scanner scanString:@")" intoString:nil]) {
        return nil;
    }
    return ^BOOL(NSMutableDictionary *item) {
        id actual = metadata_attribute(item, name);
        return actual != nil && number_of(actual) >= low.doubleValue && number_of(actual) <= high.doubleValue;
    };
}

static metadata_condition parse_comparison(NSScanner *scanner) {
    if ([scanner scanString:@"InRange" intoString:nil]) {
        return parse_range(scanner);
    }
    NSString *name = parse_name(scanner);
    if (name == nil) {
        return nil;
    }
    NSString *operator= nil;
    for (NSString *candidate in @[ @"==", @"!=", @"<=", @">=", @"=", @"<", @">" ]) {
        if ([scanner scanString:candidate intoString:&operator]) {
            break;
        }
    }
    if (operator== nil) {
        return [name isEqual:@"*"] ? ^BOOL(NSMutableDictionary *) { return YES; } : nil;
    }
    NSString *modifiers = @"";
    NSString *value = parse_value(scanner, &modifiers);
    if (value == nil) {
        return nil;
    }
    if ([name isEqual:@"*"]) {
        name = @"kMDItemFSName";
    }
    if ([operator hasPrefix:@"<"] || [operator hasPrefix:@">"]) {
        NSComparisonResult order = [operator hasPrefix:@"<"] ? NSOrderedAscending : NSOrderedDescending;
        BOOL inclusive = operator.length == 2;
        return ^BOOL(NSMutableDictionary *item) {
            id actual = metadata_attribute(item, name);
            NSComparisonResult result = [@(number_of(actual)) compare:@(value.doubleValue)];
            return actual != nil && (result == order || (inclusive && result == NSOrderedSame));
        };
    }
    BOOL (^test)(id) = value_test(value, modifiers);
    BOOL negated = [operator isEqual:@"!="];
    return ^BOOL(NSMutableDictionary *item) {
        id actual = metadata_attribute(item, name);
        for (id element in [actual isKindOfClass:NSArray.class] ? actual : actual != nil ? @[ actual ] : @[]) {
            if (test(element)) {
                return !negated;
            }
        }
        return negated;
    };
}

static metadata_condition parse_one(NSScanner *scanner) {
    if ([scanner scanString:@"!" intoString:nil]) {
        metadata_condition condition = parse_one(scanner);
        return condition == nil ? nil : ^BOOL(NSMutableDictionary *item) { return !condition(item); };
    }
    if (![scanner scanString:@"(" intoString:nil]) {
        return parse_comparison(scanner);
    }
    metadata_condition condition = parse_any(scanner);
    return [scanner scanString:@")" intoString:nil] ? condition : nil;
}

static metadata_condition parse_all(NSScanner *scanner) {
    metadata_condition first = parse_one(scanner);
    if (first == nil || ![scanner scanString:@"&&" intoString:nil]) {
        return first;
    }
    metadata_condition rest = parse_all(scanner);
    return rest == nil ? nil : ^BOOL(NSMutableDictionary *item) { return first(item) && rest(item); };
}

static metadata_condition parse_any(NSScanner *scanner) {
    metadata_condition first = parse_all(scanner);
    if (first == nil || ![scanner scanString:@"||" intoString:nil]) {
        return first;
    }
    metadata_condition rest = parse_any(scanner);
    return rest == nil ? nil : ^BOOL(NSMutableDictionary *item) { return first(item) || rest(item); };
}

metadata_condition metadata_parse(NSString *query) {
    NSScanner *scanner = [NSScanner scannerWithString:query];
    scanner.caseSensitive = YES;
    metadata_condition condition = parse_any(scanner);
    return scanner.isAtEnd ? condition : nil;
}
