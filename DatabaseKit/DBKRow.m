#import "DBKRow.h"

@implementation DBKRow

- (instancetype)initWithValues:(NSDictionary<NSString *,id> *)values {
    self = [super init];
    if (self) {
        _values = [values copy] ?: @{};
    }
    return self;
}

- (id)valueForColumn:(NSString *)column {
    id value = self.values[column];
    return value == [NSNull null] ? nil : value;
}

- (NSString *)stringForColumn:(NSString *)column {
    id value = [self valueForColumn:column];
    return value == nil ? @"" : [value description];
}

@end
