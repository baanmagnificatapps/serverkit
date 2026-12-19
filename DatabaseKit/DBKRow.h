#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Immutable database row keyed by column name.
@interface DBKRow : NSObject

@property (nonatomic, copy, readonly) NSDictionary<NSString *, id> *values;

- (instancetype)initWithValues:(NSDictionary<NSString *, id> *)values;

- (nullable id)valueForColumn:(NSString *)column;
- (NSString *)stringForColumn:(NSString *)column;

@end

NS_ASSUME_NONNULL_END
