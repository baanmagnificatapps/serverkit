#import <Foundation/Foundation.h>

@class DBKResult;

NS_ASSUME_NONNULL_BEGIN

/// Minimal SQL-first database protocol.
///
/// SQL text is intentionally caller-owned. Values that come from users should be
/// passed through `parameters`, not interpolated into the SQL string.
@protocol DBKDatabase <NSObject>

- (nullable DBKResult *)execute:(NSString *)sql
                     parameters:(NSArray *)parameters
                          error:(NSError **)error;

@end

/// Optional database capability for query execution with a hard deadline.
///
/// Implementations should cancel in-flight work when the deadline expires and
/// return a timeout/cancellation error instead of allowing checked-out
/// database work to run indefinitely.
@protocol DBKDeadlineDatabase <DBKDatabase>

- (nullable DBKResult *)execute:(NSString *)sql
                     parameters:(NSArray *)parameters
                       deadline:(NSDate *)deadline
                          error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
