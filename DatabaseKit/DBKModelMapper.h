#import <Foundation/Foundation.h>

@class DBKRow;

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString * const DBKModelMapperErrorDomain;

typedef NS_ENUM(NSInteger, DBKModelMapperErrorCode) {
    DBKModelMapperErrorInvalidModelClass = 1,
    DBKModelMapperErrorMappingFailed = 2
};

/// Protocol for plain Objective-C objects backed by database rows.
@protocol DBKModel <NSObject>

/// Maps database column names to Objective-C property names.
+ (NSDictionary<NSString *, NSString *> *)columnMappings;

@optional
+ (NSString *)tableName;

@end

/// Small KVC-based mapper from database rows to model objects.
@interface DBKModelMapper : NSObject

+ (nullable id)modelOfClass:(Class)modelClass
                    fromRow:(DBKRow *)row
                      error:(NSError **)error;

+ (nullable NSArray *)modelsOfClass:(Class)modelClass
                            fromRows:(NSArray<DBKRow *> *)rows
                              error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
