#import <Foundation/Foundation.h>

@class DBKRow;

NS_ASSUME_NONNULL_BEGIN

/// Result returned by SQL execution.
@interface DBKResult : NSObject

@property (nonatomic, copy, readonly) NSArray<DBKRow *> *rows;
@property (nonatomic, assign, readonly) NSInteger rowsAffected;

- (instancetype)initWithRows:(NSArray<DBKRow *> *)rows
                rowsAffected:(NSInteger)rowsAffected;

@end

NS_ASSUME_NONNULL_END
