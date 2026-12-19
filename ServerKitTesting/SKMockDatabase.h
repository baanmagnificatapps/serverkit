#import <Foundation/Foundation.h>
#import <DatabaseKit/DBKDatabase.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSErrorDomain const SKMockDatabaseErrorDomain;

@interface SKMockDatabaseQuery : NSObject
@property (nonatomic, copy, readonly) NSString *SQL;
@property (nonatomic, copy, readonly) NSArray *parameters;
- (instancetype)init NS_UNAVAILABLE;
@end

/// A deterministic DatabaseKit test double. The short `whenQuery:returnRows:`
/// form matches any parameters for that SQL text. Parameter-aware stubs match
/// both SQL and parameters exactly. An unstubbed query returns an explanatory
/// error.
@interface SKMockDatabase : NSObject <DBKDeadlineDatabase>

@property (nonatomic, copy, readonly) NSArray<SKMockDatabaseQuery *> *executedQueries;

- (void)whenQuery:(NSString *)SQL
        returnRows:(NSArray<NSDictionary<NSString *, id> *> *)rows;

- (void)whenQuery:(NSString *)SQL
        parameters:(NSArray *)parameters
        returnRows:(NSArray<NSDictionary<NSString *, id> *> *)rows;

- (void)whenQuery:(NSString *)SQL
        parameters:(NSArray *)parameters
        returnRows:(NSArray<NSDictionary<NSString *, id> *> *)rows
      rowsAffected:(NSInteger)rowsAffected;

- (NSUInteger)executionCountForQuery:(NSString *)SQL;

@end

NS_ASSUME_NONNULL_END
