#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// A job claimed from durable storage by a job runner.
@interface SKDurableJob : NSObject

@property (nonatomic, copy, readonly) NSString *jobID;
@property (nonatomic, copy, readonly) NSString *claimToken;
@property (nonatomic, copy, readonly) NSString *name;
@property (nonatomic, copy, readonly) NSDictionary<NSString *, id> *arguments;
@property (nonatomic, assign, readonly) NSUInteger attempts;
@property (nonatomic, assign, readonly) NSUInteger maxAttempts;

- (instancetype)initWithJobID:(NSString *)jobID
                   claimToken:(NSString *)claimToken
                         name:(NSString *)name
                    arguments:(NSDictionary<NSString *, id> *)arguments
                     attempts:(NSUInteger)attempts
                  maxAttempts:(NSUInteger)maxAttempts;

- (instancetype)initWithJobID:(NSString *)jobID
                         name:(NSString *)name
                    arguments:(NSDictionary<NSString *, id> *)arguments
                     attempts:(NSUInteger)attempts
                  maxAttempts:(NSUInteger)maxAttempts;

@end

/// Storage boundary for durable jobs. Implementations must claim jobs
/// atomically so multiple runner processes can safely work from the same queue.
@protocol SKDurableJobStore <NSObject>

- (BOOL)ensureSchemaWithError:(NSError **)error;

- (BOOL)enqueueJobNamed:(NSString *)jobName
              arguments:(NSDictionary<NSString *, id> *)arguments
            maxAttempts:(NSUInteger)maxAttempts
                  runAt:(NSDate *)runAt
               priority:(NSInteger)priority
                  error:(NSError **)error;

- (nullable SKDurableJob *)claimNextJobWithWorkerID:(NSString *)workerID
                                              error:(NSError **)error;

/// Extends an active claim's lease. Returns NO when the claim has expired,
/// has been reclaimed, or storage could not be reached.
- (BOOL)renewLeaseForJobID:(NSString *)jobID
                claimToken:(NSString *)claimToken
                     error:(NSError **)error;

- (BOOL)markJobCompletedWithID:(NSString *)jobID
                     claimToken:(NSString *)claimToken
                          error:(NSError **)error;

- (BOOL)retryJobWithID:(NSString *)jobID
            claimToken:(NSString *)claimToken
                 runAt:(NSDate *)runAt
          errorMessage:(NSString *)errorMessage
                 error:(NSError **)error;

- (BOOL)markJobFailedWithID:(NSString *)jobID
                 claimToken:(NSString *)claimToken
               errorMessage:(NSString *)errorMessage
                      error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
