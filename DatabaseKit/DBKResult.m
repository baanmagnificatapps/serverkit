#import "DBKResult.h"

@implementation DBKResult

- (instancetype)initWithRows:(NSArray *)rows
                rowsAffected:(NSInteger)rowsAffected {
    self = [super init];
    if (self) {
        _rows = [rows copy] ?: @[];
        _rowsAffected = rowsAffected;
    }
    return self;
}

@end
