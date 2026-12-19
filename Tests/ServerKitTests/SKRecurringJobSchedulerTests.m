#import <XCTest/XCTest.h>
#import <ServerKit/ServerKit.h>

@interface SKFakeRecurringJobStore : NSObject <SKRecurringJobStore>
@property (nonatomic, assign) BOOL schemaEnsured;
@property (nonatomic, strong) NSMutableDictionary<NSString *, SKRecurringJobDefinition *> *definitions;
@property (nonatomic, strong) NSMutableSet<NSString *> *executionKeys;
@property (nonatomic, strong) NSMutableArray<NSDictionary<NSString *, id> *> *executions;
@end

@implementation SKFakeRecurringJobStore

- (instancetype)init {
    self = [super init];
    if (self) {
        _definitions = [NSMutableDictionary dictionary];
        _executionKeys = [NSMutableSet set];
        _executions = [NSMutableArray array];
    }
    return self;
}

- (BOOL)ensureRecurringSchemaWithError:(NSError **)error {
    self.schemaEnsured = YES;
    return YES;
}

- (BOOL)upsertRecurringJobDefinition:(SKRecurringJobDefinition *)definition error:(NSError **)error {
    self.definitions[definition.key] = definition;
    return YES;
}

- (BOOL)scheduleRecurringJobExecutionForDefinition:(SKRecurringJobDefinition *)definition
                                             runAt:(NSDate *)runAt
                                             error:(NSError **)error {
    NSString *executionKey = [NSString stringWithFormat:@"%@:%0.f",
                              definition.key,
                              [runAt timeIntervalSinceReferenceDate]];
    if ([self.executionKeys containsObject:executionKey]) {
        return YES;
    }

    [self.executionKeys addObject:executionKey];
    [self.executions addObject:@{
        @"key": definition.key,
        @"job": definition.jobName,
        @"runAt": runAt,
        @"arguments": definition.arguments
    }];
    return YES;
}

@end

@interface SKRecurringJobSchedulerTests : XCTestCase
@end

@implementation SKRecurringJobSchedulerTests

- (void)testCronScheduleMatchesWithSecondsPrecision {
    NSError *error = nil;
    SKCronSchedule *schedule = [SKCronSchedule scheduleWithExpression:@"1,12 0 12 * * *"
                                                                error:&error];
    XCTAssertNotNil(schedule);
    XCTAssertNil(error);

    NSDate *start = [self dateWithHour:12 minute:0 second:0];
    NSDate *end = [self dateWithHour:12 minute:0 second:12];
    NSArray<NSDate *> *occurrences = [schedule occurrencesAfterDate:start throughDate:end];

    XCTAssertEqual(occurrences.count, (NSUInteger)2);
    XCTAssertTrue([schedule matchesDate:[self dateWithHour:12 minute:0 second:1]]);
    XCTAssertTrue([schedule matchesDate:[self dateWithHour:12 minute:0 second:12]]);
    XCTAssertFalse([schedule matchesDate:[self dateWithHour:12 minute:0 second:2]]);
}

- (void)testLoadsRecurringJobsFromEnvironmentJSON {
    NSString *path = [self writeRecurringJSON:
        @"{"
         "\"development\": {"
           "\"heartbeat\": {"
             "\"job_name\": \"demo.log\","
             "\"schedule\": \"1,12 0 12 * * *\","
             "\"queue\": \"default\","
             "\"priority\": 5,"
             "\"max_attempts\": 3,"
             "\"arguments\": {"
               "\"message\": \"hello\","
               "\"count\": 2"
             "}"
           "}"
         "},"
         "\"production\": {"
           "\"ignored\": {"
             "\"job_name\": \"demo.other\","
             "\"schedule\": \"0 * * * * *\""
           "}"
         "}"
        "}"];

    SKFakeRecurringJobStore *store = [[SKFakeRecurringJobStore alloc] init];
    SKRecurringJobScheduler *scheduler =
        [[SKRecurringJobScheduler alloc] initWithStore:store
                                     configurationPath:path
                                       environmentName:@"development"];

    NSError *error = nil;
    NSArray<SKRecurringJobDefinition *> *definitions = [scheduler loadDefinitionsWithError:&error];

    XCTAssertNil(error);
    XCTAssertEqual(definitions.count, (NSUInteger)1);
    SKRecurringJobDefinition *definition = definitions.firstObject;
    XCTAssertEqualObjects(definition.key, @"heartbeat");
    XCTAssertEqualObjects(definition.jobName, @"demo.log");
    XCTAssertEqualObjects(definition.schedule, @"1,12 0 12 * * *");
    XCTAssertEqualObjects(definition.queueName, @"default");
    XCTAssertEqual(definition.priority, 5);
    XCTAssertEqual(definition.maxAttempts, (NSUInteger)3);
    XCTAssertEqualObjects(definition.arguments[@"message"], @"hello");
    XCTAssertEqualObjects(definition.arguments[@"count"], @2);
}

- (void)testSchedulerSyncsDefinitionsAndSchedulesDueOccurrencesOnce {
    NSString *path = [self writeRecurringJSON:
        @"{"
         "\"development\": {"
           "\"heartbeat\": {"
             "\"job_name\": \"demo.log\","
             "\"schedule\": \"1,12 0 12 * * *\","
             "\"arguments\": {"
               "\"message\": \"hello\""
             "}"
           "}"
         "}"
        "}"];

    SKFakeRecurringJobStore *store = [[SKFakeRecurringJobStore alloc] init];
    SKRecurringJobScheduler *scheduler =
        [[SKRecurringJobScheduler alloc] initWithStore:store
                                     configurationPath:path
                                       environmentName:@"development"];
    scheduler.logScheduling = NO;

    NSDate *start = [self dateWithHour:12 minute:0 second:0];
    NSDate *end = [self dateWithHour:12 minute:0 second:12];

    NSError *error = nil;
    NSUInteger scheduled = 0;
    XCTAssertTrue([scheduler scheduleDueJobsFromDate:start
                                        throughDate:end
                                     scheduledCount:&scheduled
                                              error:&error]);
    XCTAssertNil(error);
    XCTAssertTrue(store.schemaEnsured);
    XCTAssertEqual(store.definitions.count, (NSUInteger)1);
    XCTAssertEqual(scheduled, (NSUInteger)2);
    XCTAssertEqual(store.executions.count, (NSUInteger)2);

    XCTAssertTrue([scheduler scheduleDueJobsFromDate:start
                                        throughDate:end
                                     scheduledCount:&scheduled
                                              error:&error]);
    XCTAssertEqual(scheduled, (NSUInteger)2);
    XCTAssertEqual(store.executions.count, (NSUInteger)2);
}

- (void)testRejectsFiveFieldCronBecauseSecondsAreRequired {
    NSError *error = nil;
    SKCronSchedule *schedule = [SKCronSchedule scheduleWithExpression:@"0 12 * * *"
                                                                error:&error];

    XCTAssertNil(schedule);
    XCTAssertNotNil(error);
    XCTAssertEqualObjects(error.domain, SKRecurringJobErrorDomain);
}

- (void)testRejectsInvalidRecurringJobJSON {
    NSString *path = [self writeRecurringJSON:@"{\"development\": ["];
    SKFakeRecurringJobStore *store = [[SKFakeRecurringJobStore alloc] init];
    SKRecurringJobScheduler *scheduler =
        [[SKRecurringJobScheduler alloc] initWithStore:store
                                     configurationPath:path
                                       environmentName:@"development"];

    NSError *error = nil;
    NSArray<SKRecurringJobDefinition *> *definitions = [scheduler loadDefinitionsWithError:&error];

    XCTAssertNil(definitions);
    XCTAssertNotNil(error);
}

- (NSDate *)dateWithHour:(NSInteger)hour minute:(NSInteger)minute second:(NSInteger)second {
    NSCalendar *calendar = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
    calendar.timeZone = [NSTimeZone localTimeZone];
    NSDateComponents *components = [[NSDateComponents alloc] init];
    components.year = 2026;
    components.month = 1;
    components.day = 1;
    components.hour = hour;
    components.minute = minute;
    components.second = second;
    return [calendar dateFromComponents:components];
}

- (NSString *)writeRecurringJSON:(NSString *)contents {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:
                      [NSString stringWithFormat:@"serverkit-recurring-%@.json",
                       [[NSUUID UUID] UUIDString]]];
    XCTAssertTrue([contents writeToFile:path
                             atomically:YES
                               encoding:NSUTF8StringEncoding
                                  error:NULL]);
    return path;
}

@end
