#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString * const SKRecurringJobErrorDomain;

typedef NS_ENUM(NSInteger, SKRecurringJobErrorCode) {
    SKRecurringJobErrorInvalidDefinition = 1,
    SKRecurringJobErrorInvalidCronExpression = 2,
    SKRecurringJobErrorInvalidConfigurationFile = 3
};

/// Six-field cron schedule with seconds precision:
/// second minute hour day-of-month month day-of-week.
@interface SKCronSchedule : NSObject

@property (nonatomic, copy, readonly) NSString *expression;

+ (nullable instancetype)scheduleWithExpression:(NSString *)expression error:(NSError **)error;
- (BOOL)matchesDate:(NSDate *)date;
- (NSArray<NSDate *> *)occurrencesAfterDate:(NSDate *)fromDate throughDate:(NSDate *)throughDate;

@end

/// A recurring job definition loaded from configuration and stored for audit.
@interface SKRecurringJobDefinition : NSObject

@property (nonatomic, copy, readonly) NSString *key;
@property (nonatomic, copy, readonly) NSString *jobName;
@property (nonatomic, copy, readonly) NSString *schedule;
@property (nonatomic, copy, readonly) NSDictionary<NSString *, id> *arguments;
@property (nonatomic, copy, readonly) NSString *queueName;
@property (nonatomic, assign, readonly) NSInteger priority;
@property (nonatomic, assign, readonly) NSUInteger maxAttempts;
@property (nonatomic, assign, readonly, getter=isActive) BOOL active;

- (instancetype)initWithKey:(NSString *)key
                    jobName:(NSString *)jobName
                   schedule:(NSString *)schedule
                  arguments:(NSDictionary<NSString *, id> *)arguments
                  queueName:(NSString *)queueName
                   priority:(NSInteger)priority
                maxAttempts:(NSUInteger)maxAttempts
                     active:(BOOL)active;

@end

/// Storage boundary for recurring job definitions and concrete scheduled runs.
@protocol SKRecurringJobStore <NSObject>

- (BOOL)ensureRecurringSchemaWithError:(NSError **)error;
- (BOOL)upsertRecurringJobDefinition:(SKRecurringJobDefinition *)definition error:(NSError **)error;
- (BOOL)scheduleRecurringJobExecutionForDefinition:(SKRecurringJobDefinition *)definition
                                             runAt:(NSDate *)runAt
                                             error:(NSError **)error;

@end

/// Loads recurring jobs from JSON configuration and enqueues due executions.
@interface SKRecurringJobScheduler : NSObject

@property (nonatomic, strong, readonly) id<SKRecurringJobStore> store;
@property (nonatomic, copy, readonly) NSString *configurationPath;
@property (nonatomic, copy, readonly) NSString *environmentName;
@property (nonatomic, assign) NSTimeInterval maximumCatchUpInterval;
@property (nonatomic, assign) BOOL logScheduling;

- (instancetype)initWithStore:(id<SKRecurringJobStore>)store
            configurationPath:(NSString *)configurationPath
              environmentName:(NSString *)environmentName;

- (nullable NSArray<SKRecurringJobDefinition *> *)loadDefinitionsWithError:(NSError **)error;
- (BOOL)syncDefinitionsWithError:(NSError **)error;
- (BOOL)scheduleDueJobsFromDate:(NSDate *)fromDate
                    throughDate:(NSDate *)throughDate
                 scheduledCount:(nullable NSUInteger *)scheduledCount
                          error:(NSError **)error;
- (void)runUntilStopped:(BOOL (^)(void))shouldStop
           pollInterval:(NSTimeInterval)pollInterval;

@end

NS_ASSUME_NONNULL_END
