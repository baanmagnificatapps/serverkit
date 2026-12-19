#import <Foundation/Foundation.h>

#import <ServerKit/SKDurableJob.h>
#import <ServerKit/SKRecurringJob.h>

NS_ASSUME_NONNULL_BEGIN

/// PostgreSQL durable job store backed by libpq. libpq is loaded at runtime so
/// ServerKit can still compile on machines without PostgreSQL installed.
@interface SKPostgresJobStore : NSObject <SKDurableJobStore, SKRecurringJobStore>

@property (nonatomic, copy, readonly) NSString *connectionString;
@property (nonatomic, copy, readonly) NSString *queueName;
/// Duration of each durable-job claim. Runners renew before this expires.
@property (nonatomic, assign) NSTimeInterval leaseDuration;

- (instancetype)initWithConnectionString:(NSString *)connectionString;
- (instancetype)initWithConnectionString:(NSString *)connectionString
                               queueName:(NSString *)queueName;

@end

NS_ASSUME_NONNULL_END
